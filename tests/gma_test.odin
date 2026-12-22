package tests

import "base:intrinsics"
import "core:bytes"
import "core:hash"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

import "../src/formats/gma"

@(private)
build_synthetic_gma :: proc(version: byte, required: []string, entries: []gma.Entry, zero_overall_crc := false) -> []byte {
	buf := make([dynamic]byte)
	append_bytes :: proc(b: ^[dynamic]byte, s: string) {
		append(b, ..transmute([]byte)s)
		append(b, 0)
	}
	append_u32 :: proc(b: ^[dynamic]byte, v: u32) {
		raw: [4]byte
		intrinsics.unaligned_store((^u32le)(&raw[0]), u32le(v))
		append(b, ..raw[:])
	}
	append_i64 :: proc(b: ^[dynamic]byte, v: i64) {
		raw: [8]byte
		intrinsics.unaligned_store((^i64le)(&raw[0]), i64le(v))
		append(b, ..raw[:])
	}

	append(&buf, 'G', 'M', 'A', 'D', version)
	append_i64(&buf, 0) // steamid
	append_i64(&buf, 0) // timestamp
	if version > 1 {
		for req in required {
			append_bytes(&buf, req)
		}
		append(&buf, 0)
	}
	append_bytes(&buf, "synthetic")
	append_bytes(&buf, "{}")
	append_bytes(&buf, "author")
	append_u32(&buf, 1)

	for e, i in entries {
		append_u32(&buf, u32(i + 1))
		append_bytes(&buf, e.path)
		append_i64(&buf, i64(len(e.data)))
		append_u32(&buf, hash.crc32(e.data))
	}
	append_u32(&buf, 0)

	for e in entries {
		append(&buf, ..e.data)
	}

	overall := u32(0)
	if !zero_overall_crc {
		overall = hash.crc32(buf[:])
	}
	append_u32(&buf, overall)
	return buf[:]
}

@(test)
gma_roundtrip_and_v3_layout :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	entries := []gma.Entry{
		{path = "models/cube.dx90.vtx", data = {7, 0, 0, 0, 1, 2, 3, 4}},
		{path = "models/props/nested/crate.dx90.vtx", data = {9, 8, 7, 6, 5}},
		{path = "models/empty/placeholder.dx90.vtx", data = {}},
	}

	archive, err := gma.write(entries)
	testing.expect_value(t, err, "")
	if !testing.expect(t, len(archive) >= 37) {
		return
	}
	testing.expect_value(t, string(archive[:4]), "GMAD")
	testing.expect_value(t, archive[4], byte(3))
	overall := u32(intrinsics.unaligned_load((^u32le)(&archive[len(archive) - 4])))
	testing.expect(t, overall != 0)
	testing.expect_value(t, overall, hash.crc32(archive[:len(archive) - 4]))

	got, read_err := gma.read(archive)
	testing.expect_value(t, read_err, "")
	if !testing.expect_value(t, len(got), len(entries)) {
		return
	}

	base := uintptr(raw_data(archive))
	end := base + uintptr(len(archive))
	for expected, i in entries {
		testing.expect_value(t, got[i].path, expected.path)
		testing.expect(t, bytes.equal(got[i].data, expected.data))
		p_ptr := uintptr(raw_data(got[i].path))
		testing.expect(t, p_ptr >= base && p_ptr + uintptr(len(got[i].path)) <= end)
		if len(got[i].data) > 0 {
			d_ptr := uintptr(raw_data(got[i].data))
			testing.expect(t, d_ptr >= base && d_ptr + uintptr(len(got[i].data)) <= end)
		}
	}

	empty_archive, empty_err := gma.write(nil)
	testing.expect_value(t, empty_err, "")
	empty_got, empty_read_err := gma.read(empty_archive)
	testing.expect_value(t, empty_read_err, "")
	testing.expect_value(t, len(empty_got), 0)

	// Workshop GMAD v3 can have four trailing zero bytes for overall CRC while per-entry CRCs are valid.
	workshop_style := build_synthetic_gma(3, {"123456"}, entries, true)
	workshop_got, workshop_err := gma.read(workshop_style)
	testing.expect_value(t, workshop_err, "")
	testing.expect_value(t, len(workshop_got), len(entries))

	// GMAD v1 omits the required-content list.
	v1_archive := build_synthetic_gma(1, nil, entries[:1], false)
	v1_got, v1_err := gma.read(v1_archive)
	testing.expect_value(t, v1_err, "")
	testing.expect_value(t, len(v1_got), 1)
}

@(test)
gma_rejects_traversal_duplicates_and_non_geometry_paths :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	long_path := strings.concatenate({"models/", strings.repeat("a", 520), ".dx90.vtx"})
	unsafe_paths := []string{
		"",
		"../cube.dx90.vtx",
		"models/../cube.dx90.vtx",
		"models/./cube.dx90.vtx",
		"/models/cube.dx90.vtx",
		"models/cube.dx90.vtx/",
		"models//cube.dx90.vtx",
		"models\\cube.dx90.vtx",
		"models\\..\\cube.dx90.vtx",
		"C:models/cube.dx90.vtx",
		"models/bad:name.dx90.vtx",
		"models/bad\nname.dx90.vtx",
		long_path,
	}

	for bad in unsafe_paths {
		_, w_err := gma.write({{path = bad, data = {1, 2, 3}}})
		testing.expect(t, w_err != "", bad)

		if strings.index_byte(bad, 0) < 0 {
			raw := build_synthetic_gma(3, nil, {{path = bad, data = {1, 2, 3}}})
			_, r_err := gma.read(raw)
			testing.expect(t, r_err != "", bad)
		}
	}

	non_geometry_paths := []string{
		"cube.dx90.vtx",
		"materials/cube.dx90.vtx",
		"models_extra/cube.dx90.vtx",
		"models/.dx90.vtx",
		"models/sub/.dx90.vtx",
		"models/cube.mdl",
		"models/cube.vvd",
		"models/cube.vtx",
		"models/cube.sw.vtx",
		"models/cube.dx80.vtx",
		"models/cube.dx90.vtx.bak",
		"models/bad\x00.dx90.vtx",
	}
	for bad in non_geometry_paths {
		_, w_err := gma.write({{path = bad, data = {1, 2, 3}}})
		testing.expect(t, w_err != "", bad)
	}

	// Duplicates: exact and case-insensitive.
	dup_cases := [][2]string{
		{"models/a.dx90.vtx", "models/a.dx90.vtx"},
		{"models/Props/Box.dx90.vtx", "models/props/box.dx90.vtx"},
	}
	for pair in dup_cases {
		pair_entries := []gma.Entry{
			{path = pair[0], data = {1}},
			{path = pair[1], data = {2}},
		}
		_, w_err := gma.write(pair_entries)
		testing.expect(t, w_err != "")

		raw := build_synthetic_gma(3, nil, pair_entries)
		_, r_err := gma.read(raw)
		testing.expect(t, r_err != "")
	}
}

@(test)
gma_rejects_corruption_and_bad_lengths :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	base_entries := []gma.Entry{
		{path = "models/cube.dx90.vtx", data = {10, 20, 30, 40}},
	}
	valid, err := gma.write(base_entries)
	testing.expect_value(t, err, "")

	clone :: proc(src: []byte) -> []byte {
		dst := make([]byte, len(src))
		copy(dst, src)
		return dst
	}

	// Bad magic / unsupported version.
	bad_magic := clone(valid)
	bad_magic[3] = 'X'
	_, e1 := gma.read(bad_magic)
	testing.expect(t, e1 != "")

	for v in ([?]byte{0, 4, 255}) {
		bad_ver := clone(valid)
		bad_ver[4] = v
		_, ev := gma.read(bad_ver)
		testing.expect(t, ev != "")
	}

	// Truncated at every prefix shorter than the full archive.
	for cut in ([?]int{0, 4, 20, 25, len(valid) - 8, len(valid) - 1}) {
		_, ec := gma.read(valid[:cut])
		testing.expect(t, ec != "")
	}

	// Trailing garbage past the 4-byte overall CRC.
	with_trailing := make([]byte, len(valid) + 1)
	copy(with_trailing, valid)
	_, et := gma.read(with_trailing)
	testing.expect(t, et != "")

	// Overall CRC mismatch (non-zero).
	bad_overall := clone(valid)
	bad_overall[len(bad_overall) - 1] ~= 0x01
	_, eo := gma.read(bad_overall)
	testing.expect(t, eo != "")

	// Entry payload corruption with recomputed overall CRC -> caught by per-entry CRC.
	bad_payload := clone(valid)
	bad_payload[len(bad_payload) - 6] ~= 0xff
	intrinsics.unaligned_store((^u32le)(&bad_payload[len(bad_payload) - 4]), u32le(hash.crc32(bad_payload[:len(bad_payload) - 4])))
	_, ep := gma.read(bad_payload)
	testing.expect(t, ep != "")

	// Negative and overflowing entry sizes in index.
	// Find "models/cube.dx90.vtx\x00" in valid; size (8 bytes) follows immediately.
	name_idx := strings.index(string(valid), "models/cube.dx90.vtx")
	testing.expect(t, name_idx > 0)
	size_at := name_idx + len("models/cube.dx90.vtx") + 1

	for bad_size in ([?]i64{-1, 100, max(i64)}) {
		mut := clone(valid)
		intrinsics.unaligned_store((^i64le)(&mut[size_at]), i64le(bad_size))
		intrinsics.unaligned_store((^u32le)(&mut[len(mut) - 4]), u32le(hash.crc32(mut[:len(mut) - 4])))
		_, es := gma.read(mut)
		testing.expect(t, es != "")
	}
}
