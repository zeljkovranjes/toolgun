package tests

import "core:encoding/endian"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/formats/mdl"
import "../src/formats/model"

@(private = "file")
VTX_Test_Strip :: struct {
	indices:     []u16,
	vert_offset: int,
	num_verts:   int,
	num_bones:   i16,
	flags:       u8,
	bone_states: [][2]i32,
	num_topo:    i32,
	topo_off:    i32,
}

@(private = "file")
VTX_Test_Group :: struct {
	orig_verts: []u16,
	indices:    []u16,
	flags:      u8,
	strips:     []VTX_Test_Strip,
	num_topo:   i32,
	topo_off:   i32,
}

@(private = "file")
VTX_Test_Mesh :: struct {
	flags:  u8,
	groups: []VTX_Test_Group,
}

@(private = "file")
VTX_Test_Spec :: struct {
	extended:          bool,
	checksum:          u32,
	lod_meshes:        [][]VTX_Test_Mesh,
	group_pad_bytes:   int,
	strip_pad_bytes:   int,
	with_mat_rep_list: bool,
	mat_replacements:  int,
}

@(private = "file")
put_u32_le :: proc(buf: []byte, at: int, v: u32) {
	endian.put_u32(buf[at:], .Little, v)
}

@(private = "file")
put_i32_le :: proc(buf: []byte, at: int, v: i32) {
	endian.put_i32(buf[at:], .Little, v)
}

@(private = "file")
put_i16_le :: proc(buf: []byte, at: int, v: i16) {
	endian.put_i16(buf[at:], .Little, v)
}

@(private = "file")
put_u16_le :: proc(buf: []byte, at: int, v: u16) {
	endian.put_u16(buf[at:], .Little, v)
}

@(private = "file")
append_zeros :: proc(buf: ^[dynamic]byte, n: int) -> int {
	at := len(buf)
	for _ in 0 ..< n {
		append(buf, 0)
	}
	return at
}

@(private = "file")
build_vtx_fixture :: proc(spec: VTX_Test_Spec) -> []byte {
	buf := make([dynamic]byte, 0, 512)
	lods := len(spec.lod_meshes)
	group_stride := spec.extended ? 33 : 25
	strip_stride := spec.extended ? 35 : 27

	// FileHeader (36), BodyPart (8), Model (8), ModelLODs (12*lods)
	hdr_at := append_zeros(&buf, 36)
	bp_at := append_zeros(&buf, 8)
	mod_at := append_zeros(&buf, 8)
	lods_at := append_zeros(&buf, 12 * lods)

	put_i32_le(buf[:], hdr_at + 0, 7)
	put_i32_le(buf[:], hdr_at + 4, 24)
	put_i32_le(buf[:], hdr_at + 12, 3)
	put_u32_le(buf[:], hdr_at + 16, spec.checksum)
	put_i32_le(buf[:], hdr_at + 20, i32(lods))
	put_i32_le(buf[:], hdr_at + 28, 1)
	put_i32_le(buf[:], hdr_at + 32, i32(bp_at))

	if spec.with_mat_rep_list {
		mat_rep_at := append_zeros(&buf, 8 * lods)
		put_i32_le(buf[:], hdr_at + 24, i32(mat_rep_at))
		if spec.mat_replacements > 0 {
			for l in 0 ..< lods {
				rep_at := append_zeros(&buf, 6 * spec.mat_replacements)
				entry_at := mat_rep_at + 8*l
				put_i32_le(buf[:], entry_at + 0, i32(spec.mat_replacements))
				put_i32_le(buf[:], entry_at + 4, i32(rep_at - entry_at))
			}
		}
	}

	put_i32_le(buf[:], bp_at + 0, 1)
	put_i32_le(buf[:], bp_at + 4, i32(mod_at - bp_at))

	put_i32_le(buf[:], mod_at + 0, i32(lods))
	put_i32_le(buf[:], mod_at + 4, i32(lods_at - mod_at))

	for meshes, l in spec.lod_meshes {
		lod_at := lods_at + 12*l
		put_i32_le(buf[:], lod_at + 0, i32(len(meshes)))
		if len(meshes) == 0 {
			continue
		}
		meshes_at := append_zeros(&buf, 9 * len(meshes))
		put_i32_le(buf[:], lod_at + 4, i32(meshes_at - lod_at))

		for mesh, mi in meshes {
			mesh_at := meshes_at + 9*mi
			buf[mesh_at + 8] = mesh.flags
			put_i32_le(buf[:], mesh_at + 0, i32(len(mesh.groups)))
			if len(mesh.groups) == 0 {
				continue
			}
			groups_at := append_zeros(&buf, group_stride*len(mesh.groups) + spec.group_pad_bytes)
			put_i32_le(buf[:], mesh_at + 4, i32(groups_at - mesh_at))

			for group, g in mesh.groups {
				group_at := groups_at + group_stride*g
				strips_at := append_zeros(&buf, strip_stride*len(group.strips) + spec.strip_pad_bytes)
				verts_at := append_zeros(&buf, 9 * len(group.orig_verts))
				ids_at := append_zeros(&buf, 2 * len(group.indices))

				put_i32_le(buf[:], group_at + 0, i32(len(group.orig_verts)))
				put_i32_le(buf[:], group_at + 4, i32(verts_at - group_at))
				put_i32_le(buf[:], group_at + 8, i32(len(group.indices)))
				put_i32_le(buf[:], group_at + 12, i32(ids_at - group_at))
				put_i32_le(buf[:], group_at + 16, i32(len(group.strips)))
				put_i32_le(buf[:], group_at + 20, i32(strips_at - group_at))
				buf[group_at + 24] = group.flags
				if spec.extended {
					put_i32_le(buf[:], group_at + 25, group.num_topo)
					put_i32_le(buf[:], group_at + 29, group.topo_off)
				}

				for orig, vi in group.orig_verts {
					put_u16_le(buf[:], verts_at + 9*vi + 4, orig)
				}
				for idx, ii in group.indices {
					put_u16_le(buf[:], ids_at + 2*ii, idx)
				}

				idx_cursor := 0
				for strip, s in group.strips {
					strip_at := strips_at + strip_stride*s
					put_i32_le(buf[:], strip_at + 0, i32(len(strip.indices)))
					put_i32_le(buf[:], strip_at + 4, i32(idx_cursor))
					put_i32_le(buf[:], strip_at + 8, i32(strip.num_verts))
					put_i32_le(buf[:], strip_at + 12, i32(strip.vert_offset))
					put_i16_le(buf[:], strip_at + 16, strip.num_bones)
					buf[strip_at + 18] = strip.flags
					put_i32_le(buf[:], strip_at + 19, i32(len(strip.bone_states)))
					if len(strip.bone_states) > 0 {
						bsc_at := append_zeros(&buf, 8 * len(strip.bone_states))
						put_i32_le(buf[:], strip_at + 23, i32(bsc_at - strip_at))
						for bs, bi in strip.bone_states {
							put_i32_le(buf[:], bsc_at + 8*bi + 0, bs[0])
							put_i32_le(buf[:], bsc_at + 8*bi + 4, bs[1])
						}
					}
					if spec.extended {
						put_i32_le(buf[:], strip_at + 27, strip.num_topo)
						put_i32_le(buf[:], strip_at + 31, strip.topo_off)
					}
					idx_cursor += len(strip.indices)
				}
			}
		}
	}
	return buf[:]
}

@(private = "file")
build_mdl_and_vvd_pair :: proc() -> (data, vvd: []byte) {
	words :: proc(dst: []byte, at: int, values: ..u32) {
		for v, i in values {
			endian.put_u32(dst[at + 4*i:], .Little, v)
		}
	}
	data = make([]byte, 1280)
	copy(data, "IDST")
	words(data, 4, 48, 777)
	words(data, 76, 1280)
	words(data, 156, 2, 240)
	words(data, 240, 1260 - 240, 0xffffffff)
	words(data, 456, 1265 - 456, 0)
	copy(data[1260:], "root\x00arm")
	words(data, 204, 2, 672, 1, 800, 2, 1, 804, 1, 808)
	words(data, 672, 1204 - 672)
	words(data, 736, 1210 - 736)
	words(data, 800, 1220, 1)
	copy(data[1204:], "shirt\x00boots")
	copy(data[1220:], "models\\hero\\")
	words(data, 808, 0, 1, 1, 16)
	copy(data[824:], "hero.smd")
	// 2 meshes, 7 vertices total. Mesh 0: material 0, 4 verts @ 0. Mesh 1: material 1, 3 verts @ 4.
	words(data, 824 + 72, 2, 148, 7, 0)
	words(data, 972, 0, 0, 4, 0)
	words(data, 1088, 1, 0, 3, 4)

	vvd = make([]byte, 88 + 7*48)
	copy(vvd, "IDSV")
	words(vvd, 4, 4, 777, 2, 7, 3)
	words(vvd, 48, 2, 64, 88)
	words(vvd, 64, 1, 4, 3, 0, 0, 4)
	for p, i in ([][2]f32{{4, 0}, {5, 0}, {4, 1}, {0, 0}, {0, 1}, {1, 0}, {1, 1}}) {
		at := 88 + 48*i
		words(vvd, at, 0x3f800000, 0, 0, 0x01000000, transmute(u32)p.x, transmute(u32)p.y)
		words(vvd, at + 36, 0, 0, 0x3f800000)
	}
	return
}

@(test)
mdl_compat_legacy_and_ambiguous_unchanged :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// Legacy multi-group, multi-strip, multi-LOD, flags 0/1/2 and bone states.
	legacy := build_vtx_fixture({
		extended = false,
		checksum = 777,
		lod_meshes = {
			{
				{groups = {
					{
						orig_verts = {0, 1, 2},
						indices = {0, 1, 2},
						strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 0, bone_states = {{0, 1}}}},
					},
					{
						orig_verts = {0, 1, 2, 3, 4, 5, 6},
						indices = {0, 1, 2, 3, 4, 5, 6},
						strips = {
							{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1},
							{indices = {3, 4, 5, 6}, vert_offset = 3, num_verts = 4, num_bones = 2, flags = 2, bone_states = {{0, 0}, {1, 1}}},
						},
					},
				}},
			},
			{
				{groups = {
					{
						orig_verts = {0, 1, 2},
						indices = {0, 1, 2},
						strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}},
					},
				}},
			},
		},
	})
	converted, err := mdl.gmod_vtx(legacy)
	testing.expect_value(t, err, "")
	testing.expect(t, converted == nil)

	// Ambiguous legacy-compatible: single group per mesh, single strip per group,
	// 8 zero bytes of slack after group and strip so both 25/27 and 33/35 validate.
	ambiguous := build_vtx_fixture({
		extended = false,
		checksum = 777,
		group_pad_bytes = 8,
		strip_pad_bytes = 8,
		lod_meshes = {
			{
				{groups = {
					{
						orig_verts = {0, 1, 2},
						indices = {0, 1, 2},
						strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 0}},
					},
				}},
			},
		},
	})
	converted2, err2 := mdl.gmod_vtx(ambiguous)
	testing.expect_value(t, err2, "")
	testing.expect(t, converted2 == nil)
}

@(test)
mdl_compat_extended_multi_group_multi_strip_and_bone_states :: proc(t: ^testing.T) {
	// Exercise context.allocator (default tracking allocator) to prove no leaks.
	data, vvd := build_mdl_and_vvd_pair()
	defer delete(data)
	defer delete(vvd)

	ext := build_vtx_fixture({
		extended = true,
		checksum = 777,
		lod_meshes = {
			{
				// Mesh 0: 2 strip groups; group 1 has 2 strips + bone state changes.
				{groups = {
					{
						orig_verts = {0, 1, 2},
						indices = {0, 1, 2},
						flags = 2,
						strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 0, bone_states = {{0, 1}}}},
					},
					{
						orig_verts = {0, 1, 2, 0, 1, 2, 3},
						indices = {0, 1, 2, 3, 4, 5, 6},
						flags = 2,
						strips = {
							{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1, bone_states = {{0, 0}}},
							{indices = {3, 4, 5, 6}, vert_offset = 3, num_verts = 4, num_bones = 2, flags = 2, bone_states = {{0, 1}, {1, 0}}},
						},
					},
				}},
				// Mesh 1: 1 strip group, 1 strip.
				{groups = {
					{
						orig_verts = {2, 1, 0},
						indices = {2, 1, 0},
						strips = {{indices = {2, 1, 0}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}},
					},
				}},
			},
			// LOD 1: empty mesh 0 + 1 group mesh 1.
			{
				{},
				{groups = {
					{
						orig_verts = {0, 1, 2},
						indices = {0, 1, 2},
						strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 2}},
					},
				}},
			},
		},
	})
	defer delete(ext)
	snapshot := slice.clone(ext)
	defer delete(snapshot)

	converted, err := mdl.gmod_vtx(ext)
	defer delete(converted)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, converted != nil && len(converted) == len(ext))
	testing.expect(t, raw_data(converted) != raw_data(ext))
	testing.expect(t, slice.equal(ext, snapshot))

	// Re-running on converted output must detect legacy layout and return nil, "".
	again, err_again := mdl.gmod_vtx(converted)
	testing.expect_value(t, err_again, "")
	testing.expect(t, again == nil)

	// Verify rebased bone state payloads on LOD 0 Mesh 0 Group 1 Strip 1.
	bp_at := int(endian.get_i32(converted[32:], .Little) or_else 0)
	mod_at := bp_at + int(endian.get_i32(converted[bp_at+4:], .Little) or_else 0)
	lod0_at := mod_at + int(endian.get_i32(converted[mod_at+4:], .Little) or_else 0)
	meshes0_at := lod0_at + int(endian.get_i32(converted[lod0_at+4:], .Little) or_else 0)
	groups_at := meshes0_at + int(endian.get_i32(converted[meshes0_at+4:], .Little) or_else 0)
	group1_at := groups_at + 25
	strips1_at := group1_at + int(endian.get_i32(converted[group1_at+20:], .Little) or_else 0)
	strip1_at := strips1_at + 27
	bsc_count := endian.get_i32(converted[strip1_at+19:], .Little) or_else 0
	bsc_off := int(endian.get_i32(converted[strip1_at+23:], .Little) or_else 0)
	testing.expect_value(t, bsc_count, i32(2))
	bsc_at := strip1_at + bsc_off
	testing.expect_value(t, endian.get_i32(converted[bsc_at+0:], .Little) or_else -1, i32(0))
	testing.expect_value(t, endian.get_i32(converted[bsc_at+4:], .Little) or_else -1, i32(1))
	testing.expect_value(t, endian.get_i32(converted[bsc_at+8:], .Little) or_else -1, i32(1))
	testing.expect_value(t, endian.get_i32(converted[bsc_at+12:], .Little) or_else -1, i32(0))

	// Converted VTX must parse cleanly with mdl.read + mdl.read_meshes.
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	scene, mdl_err := mdl.read(data)
	if !testing.expect_value(t, mdl_err, "") {return}
	folders, mesh_err := mdl.read_meshes(data, vvd, converted, &scene)
	if !testing.expect_value(t, mesh_err, "") {return}
	testing.expect_value(t, folders[0], "models\\hero\\")
	mesh := scene.meshes[0]
	testing.expect_value(t, mesh.parts[0], model.Mesh_Part{first = 0, count = 12, material = 1})
	testing.expect_value(t, mesh.parts[1], model.Mesh_Part{first = 12, count = 3, material = 0})
	testing.expect(t, slice.equal(mesh.indices, []u32{0, 2, 1, 0, 2, 1, 0, 2, 1, 2, 3, 1, 4, 6, 5}))
}

@(test)
mdl_compat_zero_topology_offsets_and_lod1_only_extended :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// Non-zero valid topologyOffset when numTopologyIndices == 0, plus MaterialReplacementList,
	// AND LOD 0 has 1 group/1 strip while LOD 1 is extended with 2 strips.
	vtx := build_vtx_fixture({
		extended = true,
		checksum = 777,
		with_mat_rep_list = true,
		mat_replacements = 1,
		lod_meshes = {
			{
				{groups = {
					{
						orig_verts = {0, 1, 2},
						indices = {0, 1, 2},
						num_topo = 0,
						topo_off = 33,
						strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1, num_topo = 0, topo_off = 35}},
					},
				}},
			},
			{
				{groups = {
					{
						orig_verts = {0, 1, 2, 3, 4, 5},
						indices = {0, 1, 2, 3, 4, 5},
						num_topo = 0,
						topo_off = 33,
						strips = {
							{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1, num_topo = 0, topo_off = 35},
							{indices = {3, 4, 5}, vert_offset = 3, num_verts = 3, num_bones = 1, flags = 0, num_topo = 0, topo_off = 35},
						},
					},
				}},
			},
		},
	})

	converted, err := mdl.gmod_vtx(vtx)
	if !testing.expect_value(t, err, "") {return}
	testing.expect(t, converted != nil && len(converted) == len(vtx))

	again, err_again := mdl.gmod_vtx(converted)
	testing.expect_value(t, err_again, "")
	testing.expect(t, again == nil)
}

@(test)
mdl_compat_rejects_topology_subdivision_and_malformed :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// 1. Real topology on single-group, single-strip extended StripGroup.
	topo_group := build_vtx_fixture({
		extended = true,
		checksum = 777,
		lod_meshes = {
			{{groups = {{
				orig_verts = {0, 1, 2},
				indices = {0, 1, 2},
				num_topo = 4,
				topo_off = 33,
				strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}},
			}}}},
		},
	})
	conv, err := mdl.gmod_vtx(topo_group)
	testing.expect(t, conv == nil && strings.contains(err, "topology"))

	// 2. Real topology on LOD 1 StripHeader (LOD 0 has 0 topology).
	topo_lod1 := build_vtx_fixture({
		extended = true,
		checksum = 777,
		lod_meshes = {
			{{groups = {{
				orig_verts = {0, 1, 2},
				indices = {0, 1, 2},
				strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}},
			}}}},
			{{groups = {{
				orig_verts = {0, 1, 2},
				indices = {0, 1, 2},
				strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1, num_topo = 6, topo_off = 0}},
			}}}},
		},
	})
	conv, err = mdl.gmod_vtx(topo_lod1)
	testing.expect(t, conv == nil && strings.contains(err, "topology"))

	// 3. Subdivision quad strip flags (0x04, 0x08) and unsupported flag (0x03).
	for bad_flag in ([]u8{4, 8, 3}) {
		for ext_flag in ([2]bool{false, true}) {
			subd := build_vtx_fixture({
				extended = ext_flag,
				checksum = 777,
				lod_meshes = {
					{{groups = {{
						orig_verts = {0, 1, 2, 3},
						indices = {0, 1, 2, 3},
						strips = {{indices = {0, 1, 2, 3}, vert_offset = 0, num_verts = 4, num_bones = 1, flags = bad_flag}},
					}}}},
				},
			})
			conv, err = mdl.gmod_vtx(subd)
			testing.expectf(t, conv == nil && err != "", "expected error for flag %d ext=%v", bad_flag, ext_flag)
		}
	}

	// 4. Truncated / bad header / incomplete triangle list / bad index / bad zero-topo count or offset.
	conv, err = mdl.gmod_vtx(nil)
	testing.expect(t, conv == nil && err != "")

	base_ext := build_vtx_fixture({
		extended = true,
		checksum = 777,
		lod_meshes = {
			{{groups = {
				{
					orig_verts = {0, 1, 2},
					indices = {0, 1, 2},
					strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 0}},
				},
				{
					orig_verts = {0, 1, 2},
					indices = {0, 1, 2},
					strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}},
				},
			}}},
		},
	})
	conv, err = mdl.gmod_vtx(base_ext[:len(base_ext)-1])
	testing.expect(t, conv == nil && err != "")

	bad_ver := slice.clone(base_ext)
	put_i32_le(bad_ver, 0, 6)
	conv, err = mdl.gmod_vtx(bad_ver)
	testing.expect(t, conv == nil && err != "")

	bad_lods := slice.clone(base_ext)
	put_i32_le(bad_lods, 20, 0)
	conv, err = mdl.gmod_vtx(bad_lods)
	testing.expect(t, conv == nil && err != "")

	bad_tri := build_vtx_fixture({
		extended = true,
		checksum = 777,
		lod_meshes = {
			{{groups = {{
				orig_verts = {0, 1, 2, 3},
				indices = {0, 1, 2, 3},
				strips = {{indices = {0, 1, 2, 3}, vert_offset = 0, num_verts = 4, num_bones = 1, flags = 0}},
			}}}},
		},
	})
	conv, err = mdl.gmod_vtx(bad_tri)
	testing.expect(t, conv == nil && err != "")

	bad_idx := build_vtx_fixture({
		extended = true,
		checksum = 777,
		lod_meshes = {
			{{groups = {{
				orig_verts = {0, 1, 2},
				indices = {0, 1, 9},
				strips = {{indices = {0, 1, 9}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}},
			}}}},
		},
	})
	conv, err = mdl.gmod_vtx(bad_idx)
	testing.expect(t, conv == nil && err != "")

	bad_topo_off_multi := build_vtx_fixture({
		extended = true,
		checksum = 777,
		lod_meshes = {
			{{groups = {
				{
					orig_verts = {0, 1, 2},
					indices = {0, 1, 2},
					num_topo = 0,
					topo_off = 99999,
					strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}},
				},
				{
					orig_verts = {0, 1, 2},
					indices = {0, 1, 2},
					strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}},
				},
			}}},
		},
	})
	conv, err = mdl.gmod_vtx(bad_topo_off_multi)
	testing.expect(t, conv == nil && err != "")

	bad_neg_topo := build_vtx_fixture({
		extended = true,
		checksum = 777,
		lod_meshes = {
			{{groups = {
				{
					orig_verts = {0, 1, 2},
					indices = {0, 1, 2},
					num_topo = -1,
					strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}},
				},
				{
					orig_verts = {0, 1, 2},
					indices = {0, 1, 2},
					strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}},
				},
			}}},
		},
	})
	conv, err = mdl.gmod_vtx(bad_neg_topo)
	testing.expect(t, conv == nil && err != "")

	// 5. Overlapping / aliased critical ranges:
	// Case A: Negative backward offset rejected.
	neg_mesh := build_vtx_fixture({
		extended = true,
		checksum = 777,
		lod_meshes = {{
			{groups = {
				{orig_verts = {0, 1, 2}, indices = {0, 1, 2}, strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}}},
				{orig_verts = {0, 1, 2}, indices = {0, 1, 2}, strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}}},
			}},
			{groups = {
				{orig_verts = {0, 1, 2}, indices = {0, 1, 2}, strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}}},
			}},
		}},
	})
	mesh0_groups_abs := 64 + int(endian.get_i32(neg_mesh[64+4:], .Little) or_else 0)
	put_i32_le(neg_mesh, 73 + 0, 2)
	put_i32_le(neg_mesh, 73 + 4, i32(mesh0_groups_abs - 73))
	conv, err = mdl.gmod_vtx(neg_mesh)
	testing.expect(t, conv == nil && err != "")

	// Case B: Two meshes alias the exact same StripGroup table via forward offset.
	aliased_meshes := build_vtx_fixture({
		extended = true,
		checksum = 777,
		lod_meshes = {{
			{groups = {
				{orig_verts = {0, 1, 2}, indices = {0, 1, 2}, strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}}},
			}},
			{groups = {
				{orig_verts = {0, 1, 2}, indices = {0, 1, 2}, strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}}},
				{orig_verts = {0, 1, 2}, indices = {0, 1, 2}, strips = {{indices = {0, 1, 2}, vert_offset = 0, num_verts = 3, num_bones = 1, flags = 1}}},
			}},
		}},
	})
	mesh1_groups_abs := 73 + int(endian.get_i32(aliased_meshes[73+4:], .Little) or_else 0)
	put_i32_le(aliased_meshes, 64 + 0, 2)
	put_i32_le(aliased_meshes, 64 + 4, i32(mesh1_groups_abs - 64))
	conv, err = mdl.gmod_vtx(aliased_meshes)
	testing.expect(t, conv == nil && err != "")

	// Case C: BodyPart offset overlaps FileHeader (< 36).
	header_overlap := slice.clone(base_ext)
	put_i32_le(header_overlap, 32, 16)
	conv, err = mdl.gmod_vtx(header_overlap)
	testing.expect(t, conv == nil && err != "")
}
