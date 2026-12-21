package tests

import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:testing"

import "../src/formats/gltf"

@(private = "file")
morph_surface_glb :: proc(weights: [4]f32) -> []byte {
	doc :: `{
		"asset":{"version":"2.0"},"buffers":[{"byteLength":132}],
		"bufferViews":[{"buffer":0,"byteLength":132}],
		"accessors":[
			{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"},
			{"bufferView":0,"byteOffset":36,"componentType":5126,"count":3,"type":"VEC3"},
			{"bufferView":0,"byteOffset":72,"componentType":5126,"count":3,"type":"VEC3"},
			{"bufferView":0,"byteOffset":108,"componentType":5126,"count":2,"type":"SCALAR"},
			{"bufferView":0,"byteOffset":116,"componentType":5126,"count":4,"type":"SCALAR"}
		],
		"materials":[{"name":"Cloth"}],
		"meshes":[{"weights":[1,0],"primitives":[
			{"attributes":{"POSITION":0},"material":0,"targets":[{"POSITION":1},{"POSITION":2}]},
			{"attributes":{"POSITION":0},"targets":[{"POSITION":2},{"POSITION":1}]}
		]}],
		"nodes":[{"mesh":0,"translation":[1,0,0],"scale":[2,3,1]}],
		"animations":[{"samplers":[{"input":3,"output":4}],
			"channels":[{"sampler":0,"target":{"node":0,"path":"weights"}}]}]
	}`
	data: [33]f32
	data[3], data[7], data[28] = 1, 1, .08
	for i in 0 ..< 3 {
		data[10 + 3*i], data[18 + 3*i] = .25, .5
	}
	for weight, i in weights {data[29+i] = weight}
	return gltf.write_glb(transmute([]byte)string(doc), mem.slice_to_bytes(data[:]), context.allocator)
}

@(test)
actionmesh_surface_morph_order_and_bind :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	// Reverse the activation order. The first frame is not the bind mesh,
	// and the mesh's default weight must not be baked into either frame.
	s, err := gltf.read_actionmesh_surface(morph_surface_glb({0, 1, 1, 0}), "animated.glb")
	if err != "" {testing.expect_value(t, err, ""); return}
	testing.expect_value(t, s.frames, 2)
	testing.expect(t, math.abs(s.fps - 12.5) < .001)
	testing.expect_value(t, s.character.materials[0].name, "Cloth")
	testing.expect_value(t, s.character.meshes[0].triangle_materials[0], i32(0))
	points: [6][3]f32
	testing.expect_value(t, gltf.actionmesh_surface_frame(&s, 0, points[:]), "")
	testing.expect(t, points[0] == [3]f32{200, 0, 0} && points[1] == [3]f32{400, 0, 0})
	testing.expect(t, points[3] == [3]f32{100, 75, 0} && points[5] == [3]f32{100, 375, 0})
	testing.expect_value(t, gltf.actionmesh_surface_frame(&s, 1, points[:]), "")
	testing.expect(t, points[0] == [3]f32{100, 75, 0} && points[3] == [3]f32{200, 0, 0})
	for mesh in s.character.meshes {
		testing.expect(t, mesh.vertices[0] == [3]f32{100, 0, 0} && len(mesh.morphs) == 0)
	}
	testing.expect(t, gltf.actionmesh_surface_frame(&s, 1, points[:5]) != "")
	testing.expect(t, gltf.actionmesh_surface_frame(&s, 2, points[:]) != "")
}

@(test)
actionmesh_surface_rejects_blended_or_missing_targets :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for weights in ([3][4]f32{{1, 0, .5, .5}, {0, 0, 0, 1}, {1, 1, 0, 1}}) {
		_, err := gltf.read_actionmesh_surface(morph_surface_glb(weights), "animated.glb")
		testing.expect(t, err != "", "A blended or missing target must not be silently played as target N.")
	}
}

@(test)
actionmesh_surface_skin_palette_and_asset_space :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	// Palette is child then root; the two joints even have the same name.
	// The second influence set contributes a third of each point's motion.
	// Scene scale and camera have a different clock from the deformation.
	doc :: `{
		"asset":{"version":"2.0"},"buffers":[{"byteLength":332}],
		"bufferViews":[{"buffer":0,"byteLength":332}],
		"accessors":[
			{"bufferView":0,"componentType":5126,"count":2,"type":"MAT4"},
			{"bufferView":0,"byteOffset":128,"componentType":5126,"count":3,"type":"VEC3"},
			{"bufferView":0,"byteOffset":164,"componentType":5121,"count":3,"type":"VEC4"},
			{"bufferView":0,"byteOffset":176,"componentType":5121,"normalized":true,"count":3,"type":"VEC4"},
			{"bufferView":0,"byteOffset":188,"componentType":5121,"count":3,"type":"VEC4"},
			{"bufferView":0,"byteOffset":200,"componentType":5121,"normalized":true,"count":3,"type":"VEC4"},
			{"bufferView":0,"byteOffset":212,"componentType":5126,"count":2,"type":"SCALAR"},
			{"bufferView":0,"byteOffset":220,"componentType":5126,"count":2,"type":"VEC3"},
			{"bufferView":0,"byteOffset":244,"componentType":5126,"count":2,"type":"VEC4"},
			{"bufferView":0,"byteOffset":276,"componentType":5126,"count":2,"type":"VEC3"},
			{"bufferView":0,"byteOffset":300,"componentType":5126,"count":2,"type":"VEC3"},
			{"bufferView":0,"byteOffset":324,"componentType":5126,"count":2,"type":"SCALAR"}
		],
		"meshes":[{"primitives":[{"attributes":{"POSITION":1,"JOINTS_0":2,"WEIGHTS_0":3,"JOINTS_1":4,"WEIGHTS_1":5}}]}],
		"skins":[{"joints":[2,1],"inverseBindMatrices":0,"skeleton":1}],
		"scenes":[{"nodes":[0,3,4]}],"nodes":[{"mesh":0,"skin":0},{"name":"joint","children":[2]},
			{"name":"joint","translation":[1,0,0]},{"name":"asset","scale":[2,2,2],"children":[1]},{"name":"input_camera"}],
		"animations":[{"samplers":[{"input":11,"output":9},{"input":11,"output":10},{"input":6,"output":7},{"input":6,"output":8}],
			"channels":[{"sampler":0,"target":{"node":3,"path":"scale"}},{"sampler":1,"target":{"node":4,"path":"translation"}},
			{"sampler":2,"target":{"node":2,"path":"translation"}},{"sampler":3,"target":{"node":2,"path":"rotation"}}]}]
	}`
	data: [83]f32
	for k in 0 ..< 4 {data[k*5], data[16+k*5] = 1, 1}
	data[12] = -1
	data[32], data[35], data[38], data[39] = 1, 2, 1, 1
	bytes := mem.slice_to_bytes(data[:])
	for v in 0 ..< 3 {bytes[176+4*v], bytes[188+4*v], bytes[200+4*v] = 170, 1, 85}
	data[54], data[55], data[58] = .04, 1, 1.5
	data[64], data[67], data[68] = 1, .70710678, .70710678
	for k in 0 ..< 3 {data[69+k], data[72+k] = 2, 3}
	data[78], data[82] = 42, .1
	glb := gltf.write_glb(transmute([]byte)string(doc), bytes, context.allocator)
	s, err := gltf.read_actionmesh_surface(glb, "animated.glb")
	if err != "" {testing.expect_value(t, err, ""); return}
	testing.expect(t, math.abs(s.fps - 25) < .001)
	testing.expect(t, !s.character.has_existing_skin && len(s.character.existing_skin) == 0 && len(s.character.existing_bones) == 0)
	points: [3][3]f32
	testing.expect_value(t, gltf.actionmesh_surface_frame(&s, 1, points[:]), "")
	testing.expect(t, math.abs(points[1].x - 500.0/3) < .001 && math.abs(points[1].y - 200.0/3) < .001)
	testing.expect(t, math.abs(points[2].x - 200.0/3) < .001 && math.abs(points[2].y - 100.0/3) < .001)
	testing.expect(t, s.character.meshes[0].vertices[1] == [3]f32{200, 0, 0})
	testing.expect_value(t, gltf.actionmesh_surface_frame(&s, 0, points[:]), "")
	testing.expect(t, math.abs(points[1].x - 200) < .001 && math.abs(points[1].y) < .001)
}
