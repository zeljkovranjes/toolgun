package tests

import "core:encoding/endian"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:slice"
import "core:testing"

import "../src/adapters"
import "../src/usecases"
import "../src/formats/gma"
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
mdl_body_choices_preserve_blank_and_skin_order :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	data := make([]byte, 800)
	data[220], data[224], data[228] = 2, 2, 240
	data[232], data[236] = 1, 248
	data[240], data[246] = 1, 1
	data[248], data[252], data[260] = 16, 3, 32
	copy(data[264:], "hats")
	data[280+72], data[280+148*2+72] = 1, 1
	variants, issue := mdl.read_variants(data, 2, 2)
	if !testing.expect_value(t, issue, "") {return}
	testing.expect_value(t, variants.groups[0].name, "hats")
	testing.expect(t, slice.equal(variants.groups[0].choices, []int{0, -1, 1}))
	testing.expect(t, slice.equal(variants.skins[0], []int{1, 0}))
	testing.expect(t, slice.equal(variants.skins[1], []int{0, 1}))
	data[246] = 2
	_, issue = mdl.read_variants(data, 2, 2)
	testing.expect(t, issue != "")
}

// A legacy MDL version with extended VTX tables: the layout, not the
// studio version or filename, determines which models need an override.
@(test)
gmod_override_preserves_sources_and_skips_legacy :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	data, vvd, original := mdl_mesh_files()
	vtx := make([]byte, 296)
	copy(vtx, original[:85])
	endian.put_u32(vtx[20:], .Little, 1)
	endian.put_u32(vtx[24:], .Little, 64)
	endian.put_u32(vtx[44:], .Little, 1)
	endian.put_u32(vtx[76:], .Little, 2)
	endian.put_u32(vvd[12:], .Little, 1)
	endian.put_u32(vvd[64:], .Little, 0)
	for i in 0 ..< 2 {
		group, strip, verts, ids := 94 + 33*i, 160 + 35*i, 230 + 27*i, 284 + 6*i
		for value, k in ([6]int{3, verts-group, 3, ids-group, 1, strip-group}) {
			endian.put_u32(vtx[group+4*k:], .Little, u32(value))
		}
		vtx[strip], vtx[strip+8], vtx[strip+18] = 3, 3, 1
		vtx[verts+13], vtx[verts+22] = 1, 2
		vtx[ids+2], vtx[ids+4] = u8(1+i), u8(2-i)
	}
	files := []gma.Entry{
		{"models/nested/Robot.MDL", data}, {"models/nested/robot.vvd", vvd},
		{"models/nested/robot.dx90.vtx", vtx}, {"materials/unused.vmt", {1, 2}},
	}
	for entry in files {put_file(t, join(root, entry.path), string(entry.data))}
	source := join(root, files[0].path)
	out := join(root, "loose.gma")
	count, err := usecases.gmod_override(s, source, out)
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, count, 1) {return}
	raw, _ := s.files.read_file(out, context.allocator)
	patch, issue := gma.read(raw)
	if !testing.expect_value(t, issue, "") || !testing.expect_value(t, len(patch), 1) {return}
	testing.expect_value(t, patch[0].path, "models/nested/robot.dx90.vtx")
	scene, _ := mdl.read(data)
	_, problem := mdl.read_meshes(data, vvd, patch[0].data, &scene)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect(t, slice.equal(scene.meshes[0].indices, []u32{0, 2, 1, 0, 1, 2}))
	input, _ := s.files.read_file(join(root, files[2].path), context.allocator)
	testing.expect(t, slice.equal(input, vtx))

	legacy := gma.Entry{"models/old.dx90.vtx", patch[0].data}
	both := build_synthetic_gma(3, nil, {files[0], files[1], files[2], files[3], legacy}, true)
	archive, output := join(root, "addon.gma"), join(root, "new.gma")
	put_file(t, archive, string(both))
	for existing in ([2]string{archive, out}) {
		_, conflict := usecases.gmod_override(s, archive, existing)
		testing.expect(t, conflict != "")
	}
	count, err = usecases.gmod_override(s, archive, output)
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, count, 1) {return}
	kept, _ := s.files.read_file(archive, context.allocator)
	testing.expect(t, slice.equal(kept, both))
	overlay, _ := s.files.read_file(output, context.allocator)
	testing.expect(t, slice.equal(overlay, raw))
	unused := join(root, "unneeded.gma")
	count, err = usecases.gmod_override(s, output, unused)
	testing.expect(t, count == 0 && err == "" && !os.exists(unused))

	vvd[8] ~= 1
	put_file(t, join(root, files[1].path), string(vvd))
	_, err = usecases.gmod_override(s, source, unused)
	testing.expect(t, err != "" && !os.exists(unused))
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
