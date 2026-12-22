package tests

import "base:runtime"
import "core:bytes"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/gma"
import "../src/usecases"

@(test)
gmod_extract_filters_preserves_bytes_and_handles_case_aliases :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()

	dest := join(root, "out")
	_ = os.make_directory_all(dest)

	mdl_bytes := []byte{1, 2, 3, 4, 5}
	vvd_bytes := []byte{10, 20, 30, 40}
	vtx_bytes := []byte{50, 60, 70, 80}
	ani_bytes := []byte{9, 8, 7}
	phy_bytes := []byte{6, 5, 4}
	vta_bytes := []byte{3, 2, 1}
	vmt_bytes := transmute([]byte)string("\"VertexLitGeneric\" { \"$basetexture\" \"models/player/hero\" }")
	vtf_bytes := []byte{'V', 'T', 'F', 0, 7, 0, 0, 0}
	png_bytes := []byte{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a}
	dds_bytes := []byte{'D', 'D', 'S', ' '}

	entries := []gma.Entry{
		{path = "models/Player/Hero.mdl", data = mdl_bytes},
		{path = "models/player/hero.vvd", data = vvd_bytes},
		{path = "models/Player/Hero.dx90.vtx", data = vtx_bytes},
		{path = "models/Player/Hero.ani", data = ani_bytes},
		{path = "models/Player/Hero.phy", data = phy_bytes},
		{path = "models/Player/Hero.vta", data = vta_bytes},
		{path = "models/props/Crate.mdl", data = mdl_bytes},
		{path = "models/props/crate.vvd", data = vvd_bytes},
		{path = "models/props/crate.vtx", data = vtx_bytes},
		{path = "models/anims_only.mdl", data = mdl_bytes},
		{path = "materials/models/player/Hero.vmt", data = vmt_bytes},
		{path = "materials/models/player/Hero.vtf", data = vtf_bytes},
		{path = "materials/models/player/Hero.png", data = png_bytes},
		{path = "materials/models/player/Hero.dds", data = dds_bytes},
		// Scripts and addon code must be excluded.
		{path = "lua/autorun/evil.lua", data = transmute([]byte)string("RunString('')")},
		{path = "scripts/weapons/gun.txt", data = transmute([]byte)string("WeaponData{}")},
		{path = "gamemodes/base/init.lua", data = transmute([]byte)string("-- code")},
		{path = "addon.json", data = transmute([]byte)string("{}")},
		{path = "models/Player/evil.lua", data = transmute([]byte)string("-- bad")},
		{path = "models/Player/compile.qc", data = transmute([]byte)string("$modelname foo")},
		{path = "materials/models/player/icon.svg", data = transmute([]byte)string("<svg/>")},
		{path = "sound/ambient/wind.wav", data = {1, 2, 3}},
	}

	gma_path := join(root, "My Addon (v2).gma")
	archive := build_synthetic_gma(3, nil, entries, true)
	testing.expect_value(t, os.write_entire_file(gma_path, archive), nil)

	res, err := usecases.gmod_extract(s, gma_path, dest, {}, "")
	testing.expect_value(t, err, "")
	expected_dir := join(dest, "my_addon__v2__extracted")
	testing.expect_value(t, res.directory, expected_dir)
	testing.expect_value(t, res.files, 14)
	testing.expect_value(t, res.models, 2)
	testing.expect_value(t, res.converted, 0)
	testing.expect_value(t, res.warnings, "")
	testing.expect_value(t, len(res.model_paths), 2)
	if len(res.model_paths) == 2 {
		testing.expect(t, filepath.is_abs(res.model_paths[0]))
		testing.expect(t, filepath.is_abs(res.model_paths[1]))
		testing.expect_value(t, res.model_paths[0], join(expected_dir, "models", "Player", "Hero.mdl"))
		testing.expect_value(t, res.model_paths[1], join(expected_dir, "models", "props", "Crate.mdl"))
	}

	// Byte-for-byte preservation and sidecar/material presence.
	read_bytes :: proc(p: string) -> []byte {
		d, _ := os.read_entire_file(p, context.allocator)
		return d
	}
	testing.expect(t, bytes.equal(read_bytes(join(expected_dir, "models", "Player", "Hero.mdl")), mdl_bytes))
	testing.expect(t, bytes.equal(read_bytes(join(expected_dir, "models", "Player", "hero.vvd")), vvd_bytes))
	testing.expect(t, bytes.equal(read_bytes(join(expected_dir, "models", "Player", "Hero.dx90.vtx")), vtx_bytes))
	testing.expect(t, bytes.equal(read_bytes(join(expected_dir, "models", "Player", "Hero.ani")), ani_bytes))
	testing.expect(t, bytes.equal(read_bytes(join(expected_dir, "models", "Player", "Hero.phy")), phy_bytes))
	testing.expect(t, bytes.equal(read_bytes(join(expected_dir, "models", "Player", "Hero.vta")), vta_bytes))
	testing.expect(t, bytes.equal(read_bytes(join(expected_dir, "materials", "models", "player", "Hero.vmt")), vmt_bytes))
	testing.expect(t, bytes.equal(read_bytes(join(expected_dir, "materials", "models", "player", "Hero.vtf")), vtf_bytes))
	testing.expect(t, bytes.equal(read_bytes(join(expected_dir, "materials", "models", "player", "Hero.png")), png_bytes))
	testing.expect(t, bytes.equal(read_bytes(join(expected_dir, "materials", "models", "player", "Hero.dds")), dds_bytes))

	// Excluded files and converted/ folder must not exist.
	testing.expect(t, !os.exists(join(expected_dir, "lua")))
	testing.expect(t, !os.exists(join(expected_dir, "scripts")))
	testing.expect(t, !os.exists(join(expected_dir, "gamemodes")))
	testing.expect(t, !os.exists(join(expected_dir, "addon.json")))
	testing.expect(t, !os.exists(join(expected_dir, "sound")))
	testing.expect(t, !os.exists(join(expected_dir, "models", "Player", "evil.lua")))
	testing.expect(t, !os.exists(join(expected_dir, "models", "Player", "compile.qc")))
	testing.expect(t, !os.exists(join(expected_dir, "materials", "models", "player", "icon.svg")))
	testing.expect(t, !os.exists(join(expected_dir, "converted")))
}

@(test)
gmod_extract_coexists_in_different_parents_and_rejects_conflicts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()

	parent_a := join(root, "pack_a")
	parent_b := join(root, "pack_b")
	_ = os.make_directory_all(parent_a)
	_ = os.make_directory_all(parent_b)

	gma_a := join(root, "src_a", "gmpublisher.gma")
	gma_b := join(root, "src_b", "gmpublisher.gma")
	_ = os.make_directory_all(filepath.dir(gma_a))
	_ = os.make_directory_all(filepath.dir(gma_b))

	_ = os.write_entire_file(gma_a, build_synthetic_gma(3, nil, {{path = "models/a.mdl", data = {1}}}, true))
	_ = os.write_entire_file(gma_b, build_synthetic_gma(3, nil, {{path = "models/b.mdl", data = {2}}}, true))

	res_a, err_a := usecases.gmod_extract(s, gma_a, parent_a, {}, "")
	testing.expect_value(t, err_a, "")
	testing.expect_value(t, res_a.directory, join(parent_a, "gmpublisher_extracted"))

	res_b, err_b := usecases.gmod_extract(s, gma_b, parent_b, {}, "")
	testing.expect_value(t, err_b, "")
	testing.expect_value(t, res_b.directory, join(parent_b, "gmpublisher_extracted"))

	// Extracting again into parent_a must reject the existing directory conflict.
	_, conflict_err := usecases.gmod_extract(s, gma_b, parent_a, {}, "")
	testing.expect(t, conflict_err != "")
	testing.expect(t, !os.exists(join(res_a.directory, "models", "b.mdl")))

	// Pre-existing file or symlink at target _extracted path must also be rejected.
	parent_c := join(root, "pack_c")
	_ = os.make_directory_all(parent_c)
	put_file(t, join(parent_c, "gmpublisher_extracted"), "occupied")
	_, file_conflict := usecases.gmod_extract(s, gma_a, parent_c, {}, "")
	testing.expect(t, file_conflict != "")

	parent_d := join(root, "pack_d")
	outside := join(root, "outside")
	_ = os.make_directory_all(parent_d)
	_ = os.make_directory_all(outside)
	// Windows needs an elevated user or Developer Mode to create links.
	linked := s.files.make_link(outside, join(parent_d, "gmpublisher_extracted"))
	when ODIN_OS != .Windows {testing.expect(t, linked)}
	if linked {
		_, link_conflict := usecases.gmod_extract(s, gma_a, parent_d, {}, "")
		testing.expect(t, link_conflict != "")
		testing.expect(t, !os.exists(join(outside, "models")))
	}
}

@(test)
gmod_extract_rejects_unsafe_paths_and_bad_inputs :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()

	dest := join(root, "dest")
	_ = os.make_directory_all(dest)

	unsafe_entries := [][]gma.Entry{
		{{path = "models/../evil.mdl", data = {1}}},
		{{path = "../evil.mdl", data = {1}}},
		{{path = "models/./evil.mdl", data = {1}}},
		{{path = "models\\evil.mdl", data = {1}}},
		{{path = "models/CON.mdl", data = {1}}},
		{{path = "models/aux/hero.mdl", data = {1}}},
		{{path = "models/lpt1.dx90.vtx", data = {1}}},
		{{path = "materials/NUL.vtf", data = {1}}},
		{{path = "materials/com9/tex.png", data = {1}}},
		{{path = "models/bad?.mdl", data = {1}}},
		{{path = "models/trail /hero.mdl", data = {1}}},
		{{path = "models/trail./hero.mdl", data = {1}}},
		{{path = "models/.mdl", data = {1}}},
		{{path = "models/Hero.mdl", data = {1}}, {path = "models/hero.mdl", data = {2}}},
		{{path = "materials/Mat.vmt", data = {1}}, {path = "materials/mat.vmt", data = {2}}},
	}

	for entries, i in unsafe_entries {
		gma_path := join(root, strings.concatenate({"unsafe_", string([]byte{byte('a' + i)}), ".gma"}))
		_ = os.write_entire_file(gma_path, build_synthetic_gma(3, nil, entries, true))
		_, err := usecases.gmod_extract(s, gma_path, dest, {}, "")
		testing.expect(t, err != "", entries[0].path)
		expected_dir := join(dest, strings.concatenate({"unsafe_", string([]byte{byte('a' + i)}), "_extracted"}))
		testing.expect(t, !os.exists(expected_dir))
	}

	// Non-GMA input and missing destination must be rejected.
	mdl_src := join(root, "loose.mdl")
	put_file(t, mdl_src, "IDST")
	_, non_gma_err := usecases.gmod_extract(s, mdl_src, dest, {}, "")
	testing.expect(t, non_gma_err != "")

	valid_gma := join(root, "valid.gma")
	_ = os.write_entire_file(valid_gma, build_synthetic_gma(3, nil, {{path = "models/a.mdl", data = {1}}}, true))
	_, missing_dest_err := usecases.gmod_extract(s, valid_gma, join(root, "missing_dest"), {}, "")
	testing.expect(t, missing_dest_err != "")

	// Script-only GMA must fail cleanly without creating an empty folder.
	script_gma := join(root, "scripts_only.gma")
	_ = os.write_entire_file(script_gma, build_synthetic_gma(3, nil, {{path = "lua/init.lua", data = {1}}}, true))
	_, script_err := usecases.gmod_extract(s, script_gma, dest, {}, "")
	testing.expect(t, script_err != "")
	testing.expect(t, !os.exists(join(dest, "scripts_only_extracted")))

	// Over 512 MB bounded read check via Services mock.
	bounded := s
	bounded.files.read_from = proc(path: string, offset: i64, limit: int, allocator: runtime.Allocator) -> (data: []byte, size: i64, ok: bool) {
		_ = path
		_ = offset
		_ = limit
		_ = allocator
		return nil, i64(domain.RIG_MAXIMUM_IMPORT_BYTES) + 1, true
	}
	_, limit_err := usecases.gmod_extract(bounded, valid_gma, dest, {}, "")
	testing.expect(t, limit_err != "")
	testing.expect(t, !os.exists(join(dest, "valid_extracted")))
}

@(test)
gmod_extract_vmdl_preflight_and_conversion_failure_keeps_raw :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()

	gma_path := join(root, "broken_model.gma")
	entries := []gma.Entry{
		{path = "models/broken.mdl", data = transmute([]byte)string("not-a-valid-mdl")},
		{path = "models/broken.vvd", data = transmute([]byte)string("not-vvd")},
		{path = "models/broken.dx90.vtx", data = transmute([]byte)string("not-vtx")},
		{path = "materials/models/broken.vmt", data = transmute([]byte)string("\"VertexLitGeneric\"{}")},
	}
	_ = os.write_entire_file(gma_path, build_synthetic_gma(3, nil, entries, true))

	// Outside any s&box project's Assets: VMDL must fail preflight before creating _extracted.
	plain_dest := join(root, "plain")
	_ = os.make_directory_all(plain_dest)
	_, vmdl_err := usecases.gmod_extract(s, gma_path, plain_dest, {.Vmdl}, "")
	testing.expect(t, vmdl_err != "")
	testing.expect(t, !os.exists(join(plain_dest, "broken_model_extracted")))

	// Project root outside Assets must also fail VMDL preflight.
	proj := join(root, "proj")
	put_file(t, join(proj, "proj.sbproj"), `{"Title":"Proj"}`)
	assets := join(proj, "Assets")
	_ = os.make_directory_all(assets)
	_, proj_root_err := usecases.gmod_extract(s, gma_path, proj, {.Fbx, .Vmdl}, "")
	testing.expect(t, proj_root_err != "")
	testing.expect(t, !os.exists(join(proj, "broken_model_extracted")))

	// Unsupported format rejected before creating _extracted.
	_, bad_fmt_err := usecases.gmod_extract(s, gma_path, plain_dest, {.Obj}, "")
	testing.expect(t, bad_fmt_err != "")
	testing.expect(t, !os.exists(join(plain_dest, "broken_model_extracted")))

	// FBX conversion requested on invalid MDL bytes: raw extraction stays intact,
	// converted == 0, and warnings report the model path, count, and reason.
	res, err := usecases.gmod_extract(s, gma_path, plain_dest, {.Fbx}, "")
	testing.expect_value(t, err, "")
	testing.expect_value(t, res.files, 4)
	testing.expect_value(t, res.models, 1)
	testing.expect_value(t, res.converted, 0)
	testing.expect(t, res.warnings != "")
	testing.expect(t, strings.contains(res.warnings, "models/broken.mdl"))
	testing.expect(t, strings.contains(res.warnings, "1 of 1"))
	testing.expect(t, os.exists(join(res.directory, "models", "broken.mdl")))
	testing.expect(t, os.exists(join(res.directory, "materials", "models", "broken.vmt")))

	// Colliding model stems across subfolders and incomplete companion models.
	colliding_gma := join(root, "colliding.gma")
	colliding_entries := []gma.Entry{
		{path = "models/a/hero.mdl", data = transmute([]byte)string("bad-mdl-a")},
		{path = "models/a/hero.vvd", data = transmute([]byte)string("bad-vvd-a")},
		{path = "models/a/hero.dx90.vtx", data = transmute([]byte)string("bad-vtx-a")},
		{path = "models/b/hero.mdl", data = transmute([]byte)string("bad-mdl-b")},
		{path = "models/b/hero.vvd", data = transmute([]byte)string("bad-vvd-b")},
		{path = "models/b/hero.dx90.vtx", data = transmute([]byte)string("bad-vtx-b")},
		{path = "models/c/half.mdl", data = transmute([]byte)string("half-mdl")},
		{path = "models/c/half.vvd", data = transmute([]byte)string("half-vvd")},
	}
	_ = os.write_entire_file(colliding_gma, build_synthetic_gma(3, nil, colliding_entries, true))
	col_res, col_err := usecases.gmod_extract(s, colliding_gma, assets, {.Fbx, .Vmdl}, "")
	testing.expect_value(t, col_err, "")
	testing.expect_value(t, col_res.files, 8)
	testing.expect_value(t, col_res.models, 2)
	testing.expect_value(t, col_res.converted, 0)
	testing.expect(t, strings.contains(col_res.warnings, "2 of 2"))
	testing.expect(t, strings.contains(col_res.warnings, "models/a/hero.mdl"))
	testing.expect(t, strings.contains(col_res.warnings, "models/b/hero.mdl"))
	testing.expect(t, strings.contains(col_res.warnings, "models/c/half.mdl"))
}
