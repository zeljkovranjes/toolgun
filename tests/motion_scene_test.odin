package tests

import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:testing"

import "../src/domain/motion"
import "../src/jsondoc"

@(private = "file")
packed :: proc(values: []$T) -> string {
	text, _ := base64.encode(slice.to_bytes(values), allocator = context.temp_allocator)
	return text
}

@(private = "file")
parsed :: proc(t: ^testing.T, text: string) -> jsondoc.Object {
	value, error, ok := jsondoc.parse(text, context.temp_allocator)
	testing.expectf(t, ok, "%s", error)
	object, _ := value.(jsondoc.Object)
	return object
}

@(test)
motion_scene_reads_figures :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	pose := packed([]f32{1, 2, 3, 0, 0, 0, 1, 4, 5, 6, 0, 0, 1, 0})
	short := packed([]f32{1, 2, 3, 0, 0, 0, 1})
	figures := motion.figures_read(parsed(t, fmt.tprintf(`{{"revision":7,"model":"m.vmdl","bones":[{{"name":"pelvis","parent":-1}},{{"name":"spine","parent":0}}],"poses":[{{"node":5,"pose":"%s"}},{{"node":6,"pose":"%s"}}]}}`, pose, short)))
	testing.expect_value(t, figures.revision, 7)
	testing.expect_value(t, len(figures.bones), 2)
	testing.expect_value(t, figures.bones[0].parent, -1)
	// A pose that does not fit the skeleton is no figure.
	if testing.expect_value(t, len(figures.list), 1) {
		testing.expect_value(t, figures.list[0].node, 5)
		testing.expect_value(t, figures.list[0].bones[1].translation, [3]f32{4, 5, 6})
		testing.expect_value(t, figures.list[0].bones[1].rotation.z, 1)
	}
}

@(test)
motion_scene_reads_the_object :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	positions := packed([]f32{0, 0, 0, 1, 0, 0, 0, 1, 0})
	good := packed([]u32{0, 1, 2})
	bad := packed([]u32{0, 1, 3})
	mesh := `{{"name":"%s","own":%s,"transform":{{"position":[10,0,0],"rotation_xyzw":[0,0,0,1],"scale":[1,1,2]}},"tint":[1,0.5,0,1],"positions":"%s","indices":"%s"}}`
	text := fmt.tprintf(`{{"ground":-4.5,"truncated":true,"hash":"h","meshes":[%s,%s]}}`, fmt.tprintf(mesh, "Chair", "true", positions, good), fmt.tprintf(mesh, "Broken", "false", positions, bad))
	scene := motion.scene_read(parsed(t, text))
	testing.expect_value(t, scene.ground.? or_else 0, -4.5)
	testing.expect(t, scene.truncated)
	if testing.expect_value(t, len(scene.meshes), 1) {
		m := scene.meshes[0]
		testing.expect_value(t, m.name, "Chair")
		testing.expect(t, m.own)
		testing.expect_value(t, m.place.scale, [3]f32{1, 1, 2})
		testing.expect_value(t, m.tint, [4]f32{1, 0.5, 0, 1})
		testing.expect_value(t, m.triangles[0], [3]u32{0, 1, 2})
	}
	_, known := motion.scene_read(parsed(t, `{"ground":null}`)).ground.?
	testing.expect(t, !known)
}

@(test)
motion_scene_resizes_a_block_where_it_stands :: proc(t: ^testing.T) {
	corners: [8][3]f32
	for &p, i in corners {
		p = {i & 1 == 0 ? -25 : 25, i & 2 == 0 ? -25 : 25, i & 4 == 0 ? -25 : 25}
	}
	// Turned a quarter, and standing on z = 4.
	turn := linalg.quaternion_angle_axis_f32(math.PI / 2, {0, 0, 1})
	mesh := motion.Scene_Mesh{positions = corners[:], place = {translation = {10, 20, 29}, rotation = turn, scale = {1, 1, 1}}}
	_, _, block := motion.mesh_bounds(mesh)
	testing.expect(t, block)
	motion.mesh_resize(&mesh, {100, 25, 10})
	testing.expect_value(t, mesh.place.scale, [3]f32{2, 0.5, 0.2})
	testing.expect(t, linalg.length(mesh.place.translation - {10, 20, 9}) < 1e-3)

	// A prop with its origin at its foot stays on it.
	prop := [4][3]f32{{-1, -1, 0}, {1, 1, 0}, {0, 0, 5}, {1, 0, 8}}
	mesh = {positions = prop[:], place = {translation = {1, 2, 3}, rotation = 1, scale = {1, 1, 1}}}
	_, _, block = motion.mesh_bounds(mesh)
	testing.expect(t, !block)
	motion.mesh_resize(&mesh, {4, 4, 16})
	testing.expect(t, linalg.length(mesh.place.translation - {1, 2, 3}) < 1e-3)
}

@(test)
motion_scene_reads_a_recording_in_parts :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	frames := packed([]f32{0, 0, 1, 0, 0, 0, 1, 0, 0, 2, 0, 0, 0, 1})
	first := motion.recording_read(parsed(t, fmt.tprintf(`{{"fps":30,"bones":[{{"name":"pelvis","parent":-1}}],"anchor":{{"position":[1,2,3],"rotation_xyzw":[0,0,0,1],"scale":[1,1,1]}},"frames":"%s","next":2,"done":false}}`, frames)))
	testing.expect_value(t, len(first.frames), 2)
	testing.expect_value(t, first.anchor.translation, [3]f32{1, 2, 3})
	testing.expect_value(t, first.next, 2)
	testing.expect(t, !first.done)
	last := motion.recording_read(parsed(t, fmt.tprintf(`{{"fps":30,"frames":"%s","next":4,"done":true,"keys":[{{"node":5,"time":1.5}}],"held":[{{"effector":"left_hand","node":9,"from":1,"to":2}}]}}`, frames)), first.bones)
	testing.expect_value(t, len(last.frames), 2)
	testing.expect_value(t, last.frames[1][0].translation.z, 2)
	testing.expect(t, last.done)
	testing.expect_value(t, last.reached[0], motion.Reached{5, 1.5})
	testing.expect(t, motion.held_at(last.held, .Left_Hand, 1))
	testing.expect(t, !motion.held_at(last.held, .Left_Hand, 2))
	testing.expect(t, !motion.held_at(last.held, .Right_Hand, 1.5))
}
