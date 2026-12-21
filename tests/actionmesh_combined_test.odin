package tests

import "core:mem/virtual"
import "core:slice"
import "core:testing"

import "../src/domain"
import "../src/formats/fbx"
import "../src/formats/model"

@(private = "file")
check_combined_fbx :: proc(t: ^testing.T, mismatch: bool) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	// The parent's local +X points up, and the child's local +Y points
	// forward. The second vertex is two centimetres along that child axis.
	z90 := domain.rig_quat(0, 0, .70710678, .70710678)
	x90 := domain.rig_quat(.70710678, 0, 0, .70710678)
	x180 := domain.rig_quat(1, 0, 0, 0)
	character := domain.Rig_Character{
		name = "creature",
		meshes = {{
			name = "body",
			vertices = {{10, 20, 30}, {10, 30, 32}, {8, 30, 30}},
			triangles = {0, 1, 2},
			triangle_materials = {0},
			uv_sets = {{values = {{0, 0}, {1, 0}, {0, 1}}}},
		}},
		materials = {{name = "coat", color_texture = "coat.png", normal_texture = "fur.png"}},
		embedded_textures = {{name = "coat.png", data = {1, 0, 2}}, {name = "fur.png", data = {3, 4, 5}}},
	}
	rig := domain.Rig_Generated{
		bones = {
			{name = "spine", parent = -1, position = {10, 20, 30}, rotation = z90, deform = true},
			{name = "tail", parent = 0, position = {10, 30, 30}, rotation = z90 * x90, deform = true},
		},
		weights = {{{{0, 1}}, {{1, 1}}, {{0, .25}, {1, .75}}}},
	}
	skeleton := model.Skeleton{
		unit_meters = .01, up_axis = .Y,
		bones = {
			{name = "spine", parent = -1, rest = {{10, 20, 30}, z90, {1, 1, 1}}},
			{name = "tail", parent = 0, rest = {{10, 0, 0}, x90, {1, 1, 1}}},
		},
	}
	clip := model.Clip{
		name = "swing", fps = 12.5, frames = 2, bone_count = 2,
		translations = {{10, 20, 30}, {10, 0, 0}, {10, 20, 30}, {12, -1, 0}},
		rotations = {z90, x90, z90, x180},
	}
	if mismatch {
		skeleton.bones[1].rest.translation = rig.bones[1].position
	}
	data, error := domain.rig_animated_fbx(&character, &rig, skeleton, clip)
	if mismatch {
		testing.expect(t, error != "" && len(data) == 0)
		return
	}
	if !testing.expect(t, error == "", error) {return}
	scene, scene_error := fbx.read(data)
	if !testing.expect(t, scene_error == "", scene_error) || !testing.expect(t, len(scene.meshes) == 1 && len(scene.clips) == 1) {return}
	motion, bones, clip_error := fbx.read_clip(data, 0)
	if !testing.expect(t, clip_error == "", clip_error) {return}
	testing.expect_value(t, motion.name, "swing")
	testing.expect_value(t, motion.fps, f32(12.5))
	testing.expect_value(t, motion.frames, 2)
	testing.expect_value(t, bones.unit_meters, f32(.01))
	// A single Armature node wraps the two named limbs.
	testing.expect_value(t, len(bones.bones), 3)
	parent := model.find_bone(bones, "spine")
	child := model.find_bone(bones, "tail")
	if !testing.expect(t, parent >= 0 && child >= 0 && bones.bones[child].parent == parent) {return}
	mesh := scene.meshes[0]
	if !testing.expect(t, len(mesh.positions) == 3 && len(mesh.joints) == 3 && len(mesh.weights) == 3) {return}
	for p, i in mesh.positions {
		testing.expect(t, domain.rig_distance(p, character.meshes[0].vertices[i]) < .001)
	}
	testing.expect_value(t, int(mesh.joints[1][0]), child)
	testing.expect_value(t, mesh.weights[1][0], f32(1))
	testing.expect_value(t, int(mesh.joints[2][0]), child)
	testing.expect_value(t, mesh.weights[2][0], f32(.75))

	world := make([]model.Transform, len(bones.bones))
	model.rest_world(bones, world)
	local := model.transform_point(model.transform_inverse(world[child]), mesh.positions[1])
	testing.expect(t, domain.rig_distance(local, {0, 2, 0}) < .001)
	model.clip_pose(motion, .08, world)
	for b, i in bones.bones {
		if b.parent >= 0 {world[i] = model.transform_mul(world[b.parent], world[i])}
	}
	moved := model.transform_point(world[child], local)
	testing.expect(t, domain.rig_distance(moved, {13, 32, 30}) < .001)

	doc, material_error := fbx.read_materials(data)
	if !testing.expect(t, material_error == "", material_error) || !testing.expect(t, len(doc.materials) == 1) {return}
	coat := doc.materials[0]
	testing.expect_value(t, coat.name, "coat")
	if !testing.expect(t, coat.used && len(coat.textures) == 2) {return}
	for slot, i in ([2]string{"DiffuseColor", "NormalMap"}) {
		texture := coat.textures[i]
		testing.expect_value(t, texture.property, slot)
		testing.expect_value(t, texture.relative, character.embedded_textures[i].name)
		testing.expect(t, slice.equal(texture.content, character.embedded_textures[i].data))
	}
}

@(test)
actionmesh_combined_fbx_moves_bound_vertex :: proc(t: ^testing.T) {
	check_combined_fbx(t, false)
}

@(test)
actionmesh_combined_fbx_rejects_mismatched_bind :: proc(t: ^testing.T) {
	check_combined_fbx(t, true)
}
