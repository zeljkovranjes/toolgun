package tests

import "core:encoding/endian"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:slice"
import "core:testing"

import "../src/adapters"
import "../src/usecases"
import "../src/formats/mdl"
import "../src/formats/model"

// Two material slots (skin 0 swaps them), a triangle list and a strip.
// The VVD stores the second mesh first; VTX vertex IDs are mesh-local.
@(private = "file")
mdl_mesh_files :: proc() -> (data, vvd, vtx: []byte) {
	words :: proc(dst: []byte, at: int, values: ..u32) {
		for v, i in values {
			endian.put_u32(dst[at + 4*i:], .Little, v)
		}
	}
	data = make([]byte, 1280)
	copy(data, "IDST")
	words(data, 4, 48, 123)
	words(data, 76, 1280)
	words(data, 156, 2, 240)
	words(data, 240, 1260-240, 0xffffffff)
	words(data, 456, 1265-456, 0)
	copy(data[1260:], "root\x00arm")
	words(data, 204, 2, 672, 1, 800, 2, 1, 804, 1, 808)
	words(data, 672, 1204-672)
	words(data, 736, 1210-736)
	words(data, 800, 1220, 1)
	copy(data[1204:], "shirt\x00boots")
	copy(data[1220:], "models\\hero\\")
	words(data, 808, 0, 1, 1, 16)
	copy(data[824:], "hero.smd")
	words(data, 824+72, 2, 148, 7, 0)
	words(data, 972, 0, 0, 3, 0)
	words(data, 1088, 1, 0, 4, 3)

	vvd = make([]byte, 88 + 7*48)
	copy(vvd, "IDSV")
	words(vvd, 4, 4, 123, 2, 7, 3)
	words(vvd, 48, 2, 64, 88)
	words(vvd, 64, 1, 4, 3, 0, 0, 4)
	for p, i in ([][2]f32{{0, 0}, {0, 1}, {1, 0}, {1, 1}, {4, 0}, {5, 0}, {4, 1}}) {
		at := 88 + 48*i
		words(vvd, at, 0x3f000000, 0x3e800000, 0, 0x02000001, transmute(u32)p.x, transmute(u32)p.y)
		words(vvd, at + 36, 0x3f800000, 0x3f000000, 0x3e800000)
	}

	vtx = make([]byte, 275)
	words(vtx, 0, 7, 24, 0, 3, 123, 2, 0, 1, 36)
	words(vtx, 36, 1, 8, 2, 8, 2, 24)
	words(vtx, 76, 1, 94-76)
	words(vtx, 85, 1, 119-85)
	words(vtx, 94, 3, 198-94, 3, 261-94, 1, 144-94)
	words(vtx, 119, 4, 225-119, 4, 267-119, 1, 171-119)
	words(vtx, 144, 3, 0, 3, 0)
	words(vtx, 171, 4, 0, 4, 0)
	vtx[144 + 18], vtx[171 + 18] = 1, 2
	for id, i in ([]byte{2, 1, 0, 0, 1, 2, 3}) {
		vtx[198 + 9*i + 4] = id
	}
	for id, i in ([]byte{2, 0, 1, 0, 1, 2, 3}) {
		vtx[261 + 2*i] = id
	}
	return
}

@(test)
mdl_character_and_retarget_resolve_matching_sidecars :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	data, vvd, vtx := mdl_mesh_files()
	// Lift the last corner of the horizontal strip in Source's Z-up space.
	endian.put_u32(vvd[88 + 3*48 + 24:], .Little, transmute(u32)f32(1))
	s := adapters.os_services()
	file := join(root, "models", "hero.mdl")
	put_file(t, file, string(data))
	skeleton, problem := usecases.retarget_open(s, file)
	testing.expect_value(t, problem, "")
	testing.expect(t, len(skeleton.skeleton.bones) == 2 && len(skeleton.meshes) == 0)
	put_file(t, join(root, "models", "HERO.VVD"), string(vvd))
	_, incomplete := usecases.rig_open_character(s, file)
	testing.expect(t, strings.contains(incomplete, ".dx90.vtx"))
	put_file(t, join(root, "models", "Hero.DX90.VTX"), string(vtx))
	source, err := usecases.retarget_open(s, file, images = false)
	if !testing.expect_value(t, err, "") {return}
	testing.expect_value(t, source.meshes[0].positions[0], [3]f32{4, 0, 0})
	for strip in ([2]bool{false, true}) {
		c, e := usecases.rig_open_character(s, file, strip_rig = strip)
		if !testing.expect_value(t, e, "") {continue}
		defer usecases.rig_close_character(c)
		mesh := c.meshes[0]
		// Import may recenter the mesh; the separation stays four inches.
		testing.expect_value(t, mesh.vertices[0] - mesh.vertices[3], [3]f32{10.16, 0, 0})
		testing.expect_value(t, mesh.uv_sets[0].values[0], [2]f32{.5, .75})
		testing.expect(t, slice.equal(mesh.triangle_materials, []i32{1, 0, 0}))
		if strip {
			testing.expect(t, len(c.existing_bones) == 0 && len(c.existing_skin) == 0)
		} else {
			testing.expect_value(t, c.existing_bones[1].name, "arm")
			testing.expect_value(t, c.existing_skin[0][0].joints[0], u16(1))
		}
	}
}

@(test)
mdl_mesh_fixups_skin_and_strip_winding :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	data, vvd, vtx := mdl_mesh_files()
	scene, error := mdl.read(data)
	if !testing.expect_value(t, error, "") {return}
	folders, problem := mdl.read_meshes(data, vvd, vtx, &scene)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(t, folders[0], "models\\hero\\")
	mesh := scene.meshes[0]
	testing.expect_value(t, scene.materials[mesh.parts[0].material].name, "boots")
	testing.expect_value(t, mesh.parts[1], model.Mesh_Part{first = 3, count = 6, material = 0})
	testing.expect(t, slice.equal(mesh.indices, []u32{0, 1, 2, 3, 5, 4, 5, 6, 4}))
	testing.expect_value(t, mesh.positions[0].x, 4)
	testing.expect_value(t, mesh.positions[3].x, 0)
	testing.expect_value(t, mesh.normals[0], [3]f32{0, 0, 1})
	testing.expect_value(t, mesh.uvs[0], [2]f32{0.5, 0.25})
	testing.expect_value(t, mesh.joints[0], [4]u16{1, 0, 0, 0})
	testing.expect_value(t, mesh.weights[0], [4]f32{2.0/3.0, 1.0/3.0, 0, 0})
}

@(test)
mdl_mesh_rejects_foreign_and_corrupt_sidecars :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	data, vvd, vtx := mdl_mesh_files()
	scene, error := mdl.read(data)
	if !testing.expect_value(t, error, "") {return}
	for at in ([]int{8, 68, 88+12}) { // Checksum, source run, joint.
		old := vvd[at]
		vvd[at] = 255
		_, problem := mdl.read_meshes(data, vvd, vtx, &scene)
		testing.expectf(t, problem != "", "accepted corrupt VVD field at %d", at)
		vvd[at] = old
	}
	for at in ([]int{16, 94+4, 198+4, 261}) { // Checksum, table offset, original and hardware vertex IDs.
		old := vtx[at]
		vtx[at] = 255
		_, problem := mdl.read_meshes(data, vvd, vtx, &scene)
		testing.expectf(t, problem != "", "accepted corrupt VTX field at %d", at)
		vtx[at] = old
	}
	_, problem := mdl.read_meshes(data, vvd, vtx[:274], &scene)
	testing.expect(t, problem != "" && len(scene.meshes) == 0 && len(scene.materials) == 0)
}
