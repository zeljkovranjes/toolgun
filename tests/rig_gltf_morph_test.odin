package tests

import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/formats/gltf"
import "../src/formats/model"

@(private = "file")
morph_glb :: proc(t: ^testing.T, character: ^domain.Rig_Character) -> []byte {
	rig := domain.Rig_Generated {
		bones   = {{name = "root", parent = -1, rotation = 1, deform = true}},
		weights = make(domain.Rig_Weights, len(character.meshes)),
	}
	root := []domain.Rig_Influence{{0, 1}}
	for mesh, i in character.meshes {
		rig.weights[i] = make([][]domain.Rig_Influence, len(mesh.vertices))
		slice.fill(rig.weights[i], root)
	}
	glb, _, error := domain.rig_export_gltf(character, &rig, "", character.materials, true, {})
	testing.expect_value(t, error, "")
	return glb
}

@(test)
rig_gltf_rest_pose_repairs_surface_and_carries_rigid_child :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	// Wrist saved at x=5, bound at x=1. The last vertex has no skin,
	// and the rigid attachment comes before the skinned mesh in the file.
	doc :: `{
		"asset":{"version":"2.0"},
		"buffers":[{"byteLength":188}],
		"bufferViews":[{"buffer":0,"byteLength":188}],
		"accessors":[
			{"bufferView":0,"componentType":5126,"count":2,"type":"MAT4"},
			{"bufferView":0,"byteOffset":128,"componentType":5126,"count":3,"type":"VEC3"},
			{"bufferView":0,"byteOffset":164,"componentType":5121,"count":3,"type":"VEC4"},
			{"bufferView":0,"byteOffset":176,"componentType":5121,"normalized":true,"count":3,"type":"VEC4"}
		],
		"meshes":[{"primitives":[{"attributes":{"POSITION":1,"JOINTS_0":2,"WEIGHTS_0":3}}]},
		          {"primitives":[{"attributes":{"POSITION":1}}]}],
		"skins":[{"joints":[1,2],"inverseBindMatrices":0}],
		"nodes":[{"mesh":1},{"name":"root","children":[2]},{"name":"wrist","translation":[5,0,0],"children":[0]},{"mesh":0,"skin":0}]
	}`
	data: [47]f32
	for k in 0 ..< 4 {
		data[k * 5], data[16 + k * 5] = 1, 1
	}
	data[28], data[35], data[39] = -1, 1, 1
	bytes := mem.slice_to_bytes(data[:])
	bytes[164], bytes[168], bytes[176], bytes[180] = 1, 1, 255, 255
	glb := gltf.write_glb(transmute([]byte)string(doc), bytes, context.allocator)
	for bind in ([2]bool{true, false}) {
		c, error := gltf.read_character(glb, "wrist", "", {}, bind_pose = bind)
		if !testing.expect_value(t, error, "") || !testing.expect_value(t, len(c.existing_skin), 2) {
			return
		}
		x: f32 = bind ? 100 : 500
		testing.expect_value(t, c.existing_bones[1].position.x, x)
		testing.expect_value(t, c.meshes[0].vertices[0].x, x)
		testing.expect_value(t, c.meshes[1].vertices[2].x, x - 100)
		for part in c.existing_skin {
			if testing.expect_value(t, len(part), 3) {
				testing.expect_value(t, part[2].joints[0], 1)
				testing.expect_value(t, part[2].weights[0], 1)
			}
		}
	}
	bytes[176], bytes[180] = 0, 0
	empty := gltf.write_glb(transmute([]byte)string(doc), bytes, context.allocator)
	_, problem := gltf.read_character(empty, "empty", "", {})
	testing.expect(t, problem != "", "a disconnected unweighted island cannot borrow a joint")
}

// Shared joints can occupy different skin slots on different instances.
// The strongest influence here is in the second set, not JOINTS_0.
@(test)
rig_gltf_preserves_skin_across_palettes_and_strip :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	doc :: `{
		"asset":{"version":"2.0"},
		"buffers":[{"byteLength":84}],
		"bufferViews":[{"buffer":0,"byteLength":84}],
		"accessors":[
			{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]},
			{"bufferView":0,"byteOffset":36,"componentType":5121,"count":3,"type":"VEC4"},
			{"bufferView":0,"byteOffset":48,"componentType":5121,"normalized":true,"count":3,"type":"VEC4"},
			{"bufferView":0,"byteOffset":60,"componentType":5121,"count":3,"type":"VEC4"},
			{"bufferView":0,"byteOffset":72,"componentType":5121,"normalized":true,"count":3,"type":"VEC4"}
		],
		"meshes":[{"primitives":[{"attributes":{"POSITION":0,"JOINTS_0":1,"WEIGHTS_0":2,"JOINTS_1":3,"WEIGHTS_1":4}}]}],
		"skins":[{"joints":[0,1,2,3,4]},{"joints":[4,1,2,3,0]}],
		"nodes":[{"name":"tip","translation":[0,1,0]},{"name":"root","children":[2,3,4]},{"name":"arm","children":[0]},
		         {"name":"leg"},{"name":"head"},{"mesh":0,"skin":0},{"mesh":0},{"mesh":0,"skin":1}]
	}`
	data: [21]f32
	data[3], data[7] = 1, 1
	bytes := mem.slice_to_bytes(data[:])
	for set, i in ([4][4]u8{{0, 1, 2, 3}, {75, 50, 25, 5}, {4, 0, 0, 0}, {100, 0, 0, 0}}) {
		for v in 0 ..< 3 {
			for value, j in set {
				bytes[36 + i * 12 + v * 4 + j] = value
			}
		}
	}
	glb := gltf.write_glb(transmute([]byte)string(doc), bytes, context.allocator)
	c, error := gltf.read_character(glb, "rig", "", {})
	if !testing.expect_value(t, error, "") || !testing.expect_value(t, len(c.existing_skin), 3) {
		return
	}
	testing.expect_value(t, len(c.existing_skin[1]), 0)
	for p in ([2]int{0, 2}) {
		if !testing.expect_value(t, len(c.existing_skin[p]), 3) {
			return
		}
		row := c.existing_skin[p][0]
		for weight, i in ([4]f32{.4, .3, .2, .1}) {
			testing.expect(t, abs(row.weights[i] - weight) < 1e-6)
			want := [4]string{"head", "tip", "root", "arm"}
			testing.expect_value(t, c.existing_bones[row.joints[i]].name, want[p == 2 && i < 2 ? 1 - i : i])
		}
	}
	stripped, problem := gltf.read_character(glb, "rig", "", {}, strip_rig = true)
	if testing.expect_value(t, problem, "") {
		testing.expect(t, !stripped.has_existing_skin && stripped.existing_skin == nil && stripped.existing_bones == nil)
		for mesh, i in stripped.meshes {
			testing.expect_value(t, mesh.vertices[0], c.meshes[i].vertices[0])
		}
	}
}

// The same mesh is instanced twice. Only the first node overrides its weight,
// and each of its two primitives moves a different point. VRM 1 targets one
// node; VRM 0 targets every instance of the mesh.
@(test)
rig_gltf_morphs_transform_and_bake_defaults_once :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	data := [][3]f32{
		{}, {1, 0, 0}, {0, 1, 0},
		{}, {.25, 0, .125}, {},
		{}, {}, {0, 0, -.25},
	}
	base :: `{
		"asset":{"version":"2.0"},
		"buffers":[{"byteLength":108}],
		"bufferViews":[{"buffer":0,"byteLength":108}],
		"accessors":[
			{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[1,1,0]},
			{"bufferView":0,"byteOffset":36,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[0.25,0,0.125]},
			{"bufferView":0,"byteOffset":72,"componentType":5126,"count":3,"type":"VEC3","min":[0,0,-0.25],"max":[0,0,0]},
			{"componentType":5126,"count":3,"type":"VEC3","min":[0,0,0],"max":[0,0,0]}
		],
		"meshes":[{"extras":{"targetNames":["Blink","Smile.L"]},"weights":[0,0.25],"primitives":[
			{"attributes":{"POSITION":0},"targets":[{"POSITION":3},{"POSITION":1}]},
			{"attributes":{"POSITION":0},"targets":[{"POSITION":1},{"POSITION":2}]}
		]}],
		"nodes":[{"mesh":0,"weights":[0,0.5],"matrix":[0,2,0,0,-3,0,0,0,0,0,4,0,3,4,5,1]},{"mesh":0}],
		"extensions":`
	vrm0 :: `{"VRM":{"blendShapeMaster":{"blendShapeGroups":[{"presetName":"joy","binds":[{"mesh":0,"index":1,"weight":75}]}]}}}}`
	vrm1 :: `{"VRMC_vrm":{"expressions":{"preset":{"happy":{"morphTargetBinds":[{"node":0,"index":1,"weight":0.75}]}}}}}}`
	for extension, version in ([2]string{vrm0, vrm1}) {
		text := strings.concatenate({base, extension})
		glb := gltf.write_glb(transmute([]byte)text, mem.slice_to_bytes(data), context.allocator)
		character, error := gltf.read_character(glb, "face", "", {})
		if !testing.expect_value(t, error, "") || !testing.expect_value(t, len(character.meshes), 4) {
			return
		}
		if !testing.expect_value(t, len(character.expressions), 1) {
			return
		}
		pose := character.expressions[0]
		testing.expect_value(t, pose.name, version == 0 ? "joy" : "happy")
		testing.expect_value(t, len(pose.binds), version == 0 ? 4 : 2)
		for bind, i in pose.binds {
			testing.expect_value(t, bind, model.Expression_Bind{i, 1, .75})
		}
		if version == 0 {
			continue
		}
		back, read_error := gltf.read_character(morph_glb(t, &character), "face", "", {})
		if !testing.expect_value(t, read_error, "") || !testing.expect_value(t, len(back.meshes), 4) {
			return
		}
		for c in ([2]^domain.Rig_Character{&character, &back}) {
			for mesh in c.meshes {
				if !testing.expect_value(t, len(mesh.morphs), 2) {
					return
				}
				testing.expect_value(t, mesh.morphs[0].name, "Blink")
				testing.expect_value(t, mesh.morphs[1].name, "Smile.L")
			}
			testing.expect_value(t, c.meshes[0].vertices[1], [3]f32{300, 625, 525})
			testing.expect_value(t, c.meshes[0].morphs[0].deltas[1], [3]f32{})
			testing.expect_value(t, c.meshes[1].morphs[0].deltas[1], [3]f32{0, 50, 50})
			testing.expect_value(t, c.meshes[0].morphs[1].deltas[1], [3]f32{0, 50, 50})
			testing.expect_value(t, c.meshes[1].morphs[1].deltas[1], [3]f32{})
			testing.expect_value(t, c.meshes[1].morphs[1].deltas[2], [3]f32{0, 0, -100})
			testing.expect_value(t, c.meshes[2].vertices[1], [3]f32{106.25, 0, 3.125})
		}
	}
}

@(test)
rig_glb_morphs_follow_uv_seams_and_material_splits :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	// Point zero appears twice in material zero (different UVs) and once in
	// material one. All three copies must move, and no neighbours should.
	part := domain.Rig_Mesh_Part {
		name               = "Face",
		vertices           = {{}, {100, 0, 0}, {0, 100, 0}, {-100, 0, 0}, {0, -100, 0}},
		triangles          = {0, 1, 2, 0, 2, 3, 0, 3, 4},
		triangle_materials = {0, 0, 1},
		uv_sets            = {{values = {{}, {}, {}, {1, 0}, {}, {}, {}, {}, {}}}},
		corner_normals     = make([][3]f32, 9),
		morphs             = {{name = "JawOpen", deltas = {{0, -25, 50}, {}, {}, {}, {}}, normal_deltas = {{0, 1, -1}, {}, {}, {}, {}}}},
	}
	slice.fill(part.corner_normals, [3]f32{0, 0, 1})
	character := domain.Rig_Character {
		meshes    = {part},
		materials = {domain.RIG_SOURCE_MATERIAL_DEFAULT, domain.RIG_SOURCE_MATERIAL_DEFAULT},
	}
	glb := morph_glb(t, &character)
	scene, error := gltf.read(glb, {})
	if !testing.expect_value(t, error, "") || !testing.expect_value(t, len(scene.meshes), 1) {
		return
	}
	face := scene.meshes[0]
	if !testing.expect_value(t, len(face.morphs), 1) {
		return
	}
	testing.expect_value(t, face.morphs[0].name, "JawOpen")
	moved := 0
	for p, v in face.positions {
		delta := face.morphs[0].deltas[v]
		if p == {} {
			moved += 1
			testing.expect_value(t, p + delta, [3]f32{0, -.25, .5})
		} else {
			testing.expect_value(t, delta, [3]f32{})
		}
	}
	testing.expect_value(t, moved, 3)
	back, read_error := gltf.read_character(glb, "face", "", {})
	if !testing.expect_value(t, read_error, "") || !testing.expect_value(t, len(back.meshes), 2) {
		return
	}
	for mesh in back.meshes {
		if !testing.expect_value(t, len(mesh.morphs), 1) {
			return
		}
		jaw := mesh.morphs[0]
		if !testing.expect_value(t, len(jaw.normal_deltas), len(mesh.vertices)) {
			return
		}
		for p, v in mesh.vertices {
			testing.expect_value(t, jaw.deltas[v], p == {} ? [3]f32{0, -25, 50} : [3]f32{})
			testing.expect_value(t, jaw.normal_deltas[v], p == {} ? [3]f32{0, 1, -1} : [3]f32{})
		}
	}
}
