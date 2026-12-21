package tests

import "core:fmt"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/fbx"
import "../src/formats/gltf"
import "../src/usecases"

// Same structure as upstream skin_glb: one static root and a deform joint,
// one clock shared by rotation and translation. At 12.5 fps, sampling at the
// Retargeter's normal 30 fps would change both the keys and the duration.
@(private = "file")
deformation_glb :: proc() -> []byte {
	doc :: `{
		"asset":{"version":"2.0"}, "buffers":[{"byteLength":284}],
		"bufferViews":[{"buffer":0,"byteLength":284}],
		"accessors":[
			{"bufferView":0,"componentType":5126,"count":2,"type":"MAT4"},
			{"bufferView":0,"byteOffset":128,"componentType":5126,"count":3,"type":"VEC3"},
			{"bufferView":0,"byteOffset":164,"componentType":5121,"count":3,"type":"VEC4"},
			{"bufferView":0,"byteOffset":176,"componentType":5121,"normalized":true,"count":3,"type":"VEC4"},
			{"bufferView":0,"byteOffset":188,"componentType":5126,"count":3,"type":"SCALAR","min":[0],"max":[0.16]},
			{"bufferView":0,"byteOffset":200,"componentType":5126,"count":3,"type":"VEC3"},
			{"bufferView":0,"byteOffset":236,"componentType":5126,"count":3,"type":"VEC4"}
		],
		"meshes":[{"primitives":[{"attributes":{"POSITION":1,"JOINTS_0":2,"WEIGHTS_0":3}}]}],
		"skins":[{"joints":[1,2],"inverseBindMatrices":0,"skeleton":1}],
		"nodes":[{"mesh":0,"skin":0},{"name":"joints","children":[2]},{"name":"joint_0","translation":[1,0,0]}],
		"animations":[{"name":"deformation","samplers":[{"input":4,"output":5},{"input":4,"output":6}],
		"channels":[{"sampler":0,"target":{"node":2,"path":"translation"}},{"sampler":1,"target":{"node":2,"path":"rotation"}}]}]
	}`
	data: [71]f32
	for k in 0 ..< 4 {data[k * 5], data[16 + k * 5] = 1, 1}
	data[28], data[35], data[39] = -1, 1, 1
	bytes := mem.slice_to_bytes(data[:])
	bytes[164], bytes[168], bytes[172] = 1, 1, 1
	bytes[176], bytes[180], bytes[184] = 255, 255, 255
	data[48], data[49] = .08, .16
	data[50], data[53], data[56] = 1, 1.25, 1.5
	data[62], data[65], data[66], data[69] = 1, .70710678, .70710678, 1
	return gltf.write_glb(transmute([]byte)string(doc), bytes, context.allocator)
}

@(test)
actionmesh_split_preserves_deformation :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	r := usecases.Actionmesh_Request{input = join(folder, "action mesh.glb"), output = join(folder, "split"), stride = 1, motion = true, mesh = true, static_mesh = true}
	put_file(t, r.input, string(deformation_glb()))
	if err := usecases.actionmesh_run(s, r, {}); err != "" {
		testing.expect_value(t, err, "")
		return
	}
	motion := transmute([]byte)read_text(join(r.output, "animation.fbx"))
	scene, err := fbx.read(motion)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(scene.meshes), 0)
	clip, skeleton, err2 := fbx.read_clip(motion, 0)
	testing.expect_value(t, err2, "")
	testing.expect_value(t, clip.frames, 3)
	testing.expect(t, math.abs(clip.fps - 12.5) < .001)
	mesh, err3 := fbx.read(transmute([]byte)read_text(join(r.output, "mesh.fbx")))
	testing.expect_value(t, err3, "")
	testing.expect_value(t, len(mesh.clips), 0)
	testing.expect_value(t, len(mesh.meshes), 1)
	testing.expect_value(t, len(mesh.skeleton.bones), len(skeleton.bones))
	found := false
	for bone, i in skeleton.bones {
		if i >= len(mesh.skeleton.bones) || clip.frames != 3 {break}
		testing.expect_value(t, mesh.skeleton.bones[i].name, bone.name)
		testing.expect_value(t, mesh.skeleton.bones[i].parent, bone.parent)
		if bone.name == "joint_0" {
			found = true
			testing.expect(t, math.abs(mesh.skeleton.bones[i].rest.translation.x - 100) < .001)
			testing.expect(t, math.abs(clip.translations[clip.bone_count+i].x - 125) < .001)
			testing.expect(t, math.abs(math.abs(clip.rotations[clip.bone_count+i].z) - .70710678) < .001)
			if len(mesh.meshes) == 1 && len(mesh.meshes[0].weights) > 0 {
				testing.expect_value(t, int(mesh.meshes[0].joints[0][0]), i)
				testing.expect_value(t, mesh.meshes[0].weights[0][0], f32(1))
			} else {testing.expect(t, false, "skinned mesh lost its weights")}
		}
	}
	testing.expect(t, found)
	static, err4 := fbx.read(transmute([]byte)read_text(join(r.output, "static.fbx")), allow_static = true)
	testing.expect_value(t, err4, "")
	testing.expect_value(t, len(static.meshes), 1)
	if len(static.meshes) == 1 {testing.expect_value(t, len(static.meshes[0].weights), 0)}
}

@(test)
deformation_anchors_are_not_character_limbs :: proc(t: ^testing.T) {
	bones: [1025]domain.Bone
	bones[0].parent = -1
	for &bone, i in bones {
		bone.rest.rotation = 1
		bone.rest.scale = {1, 1, 1}
		bone.rest.translation = {f32(i%32), f32(i/32), 0}
	}
	skeleton := domain.Skeleton{bones = bones[:], up_axis = .Y, unit_meters = 1}
	mapping, _ := domain.detect_mapping(skeleton, nil)
	profile := domain.build_profile(skeleton, mapping)
	testing.expect(t, mapping.bones[.Hips] < 0 && len(profile.limbs) == 0)
	testing.expect(t, profile.height == 32 && usecases.retarget_deformation_problem(skeleton, {}) != "")
	bones[3].parent = 2
	testing.expect_value(t, usecases.retarget_deformation_problem(skeleton, {}), "")
}

// Native conversion from a bare surface. All vertices move 25 cm, so even
// an arbitrary root pivot must reproduce that travel on the named rig.
@(test)
actionmesh_morph_to_named_quadruped :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	c := hoofed_character()
	m := c.meshes[0]
	n := len(m.vertices)
	data := make([dynamic]byte)
	for &p in m.vertices {p *= .01}
	append(&data, ..mem.slice_to_bytes(m.vertices))
	append(&data, ..mem.slice_to_bytes(make([][3]f32, n)))
	for &p in m.vertices {p = {.25, 0, 0}}
	append(&data, ..mem.slice_to_bytes(m.vertices))
	append(&data, ..mem.slice_to_bytes(m.triangles))
	offset := len(data)
	keys := [6]f32{0, .04, 1, 0, 0, 1}
	append(&data, ..mem.slice_to_bytes(keys[:]))
	doc := fmt.aprint(`{
		"asset":{"version":"2.0"},"buffers":[{"byteLength":`, len(data), `}],
		"bufferViews":[{"buffer":0,"byteLength":`, len(data), `}],
		"accessors":[
			{"bufferView":0,"componentType":5126,"count":`, n, `,"type":"VEC3"},
			{"bufferView":0,"byteOffset":`, 12*n, `,"componentType":5126,"count":`, n, `,"type":"VEC3"},
			{"bufferView":0,"byteOffset":`, 24*n, `,"componentType":5126,"count":`, n, `,"type":"VEC3"},
			{"bufferView":0,"byteOffset":`, 36*n, `,"componentType":5125,"count":`, len(m.triangles), `,"type":"SCALAR"},
			{"bufferView":0,"byteOffset":`, offset, `,"componentType":5126,"count":2,"type":"SCALAR"},
			{"bufferView":0,"byteOffset":`, offset+8, `,"componentType":5126,"count":4,"type":"SCALAR"}
		],
		"meshes":[{"weights":[1,0],"primitives":[{"attributes":{"POSITION":0},"indices":3,"targets":[{"POSITION":1},{"POSITION":2}]}]}],
		"nodes":[{"mesh":0}],
		"animations":[{"samplers":[{"input":4,"output":5}],"channels":[{"sampler":0,"target":{"node":0,"path":"weights"}}]}]
	}`)
	glb := gltf.write_glb(transmute([]byte)doc, data[:], context.allocator)
	r := usecases.Actionmesh_Request{input = join(folder, "walk.glb"), output = join(folder, "out"), stride = 1, standard = true, anatomy = .Auto}
	put_file(t, r.input, string(glb))
	if err := usecases.actionmesh_run(adapters.os_services(), r, {}); err != "" {
		testing.expect_value(t, err, "")
		return
	}
	testing.expect(t, read_text(r.input) == string(glb))
	fitted := transmute([]byte)read_text(join(r.output, "standard.fbx"))
	clip, skeleton, err := fbx.read_clip(fitted, 0)
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, clip.frames, 2) {return}
	testing.expect(t, math.abs(clip.fps-25) < .001)
	pelvis, paw := -1, -1
	for bone,i in skeleton.bones {
		if bone.name == "pelvis" {pelvis = i}
		if bone.name == "front_paw_L" {paw = i}
	}
	if !testing.expect(t, pelvis >= 0 && paw >= 0) {return}
	delta := clip.translations[pelvis+clip.bone_count] - clip.translations[pelvis]
	testing.expect(t, domain.rig_distance(delta, {25,0,0}) < .001)
	testing.expect(t, clip.translations[paw] == clip.translations[paw+clip.bone_count])
}

@(test)
actionmesh_preflight_protects_existing_files :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	r := usecases.Actionmesh_Request{input = join(folder, "animated.glb"), output = folder, stride = 1, motion = true, mesh = true}
	put_file(t, r.input, string(deformation_glb()))
	put_file(t, join(folder, "mesh.fbx"), "existing")
	testing.expect(t, strings.contains(usecases.actionmesh_run(s, r, {}), "already exists"))
	testing.expect_value(t, read_text(join(folder, "mesh.fbx")), "existing")
	testing.expect(t, s.files.kind(join(folder, "animation.fbx")) == .Missing)
	r.standard, r.motion, r.mesh = true, false, false
	put_file(t, join(folder, "standard.fbx"), "protected")
	testing.expect(t, strings.contains(usecases.actionmesh_run(s, r, {}), "already exists"))
	testing.expect_value(t, read_text(join(folder, "standard.fbx")), "protected")
	r.output = join(folder, "cancelled")
	progress: usecases.Progress
	usecases.progress_cancel(&progress)
	testing.expect_value(t, usecases.actionmesh_run(s, r, {}, &progress), "Cancelled")
	testing.expect(t, s.files.kind(r.output) == .Missing)
	r.standard, r.motion, r.mesh = false, true, true
	r.hosted = true
	testing.expect(t, usecases.actionmesh_problem(r) != "", "existing GLB must not be uploaded")
	r.input, r.python, r.morph = "video.mp4", "python3", true
	testing.expect(t, usecases.actionmesh_problem(r) != "", "cannot split morph animation from its vertices")
}
