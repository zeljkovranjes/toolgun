package tests

import "base:runtime"
import "core:encoding/endian"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/keyvalues"
import "../src/usecases"

// Helpers to build synthetic binary appinfo.vdf files (v28 and v29).
@(private = "file")
append_u32_le :: proc(buf: ^[dynamic]byte, v: u32) {
	b: [4]byte
	endian.put_u32(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
append_i64_le :: proc(buf: ^[dynamic]byte, v: i64) {
	b: [8]byte
	endian.put_i64(b[:], .Little, v)
	append(buf, ..b[:])
}

@(private = "file")
append_cstr :: proc(buf: ^[dynamic]byte, s: string) {
	append(buf, ..transmute([]byte)s)
	append(buf, 0)
}

@(private = "file")
build_v29_appinfo :: proc(allocator := context.allocator) -> []byte {
	strings_list := []string {
		"appinfo",       // 0
		"depots",        // 1
		"branches",      // 2
		"public",        // 3
		"staging",       // 4
		"secret_beta",   // 5
		"buildid",       // 6
		"description",   // 7
		"timeupdated",   // 8
		"pwdrequired",   // 9
		"26.10.02",      // 10
	}

	make_app_vdf :: proc(is_editor: bool, allocator := context.temp_allocator) -> []byte {
		v := make([dynamic]byte, allocator)
		append(&v, keyvalues.BVDF_MAP); append_u32_le(&v, 0) // appinfo
		append(&v, keyvalues.BVDF_MAP); append_u32_le(&v, 1) // depots
		append(&v, keyvalues.BVDF_MAP); append_u32_le(&v, 2) // branches

		if is_editor {
			append(&v, keyvalues.BVDF_MAP); append_u32_le(&v, 3) // public
			append(&v, keyvalues.BVDF_INT32); append_u32_le(&v, 6); append_u32_le(&v, 22976601)
			append(&v, keyvalues.BVDF_INT32); append_u32_le(&v, 8); append_u32_le(&v, 1777300959)
			append(&v, keyvalues.BVDF_END)
		} else {
			// Put branches intentionally unsorted to test sort order.
			append(&v, keyvalues.BVDF_MAP); append_u32_le(&v, 10) // 26.10.02
			append(&v, keyvalues.BVDF_INT32); append_u32_le(&v, 6); append_u32_le(&v, 25681412)
			append(&v, keyvalues.BVDF_STRING); append_u32_le(&v, 7); append_cstr(&v, "26.10.02 release")
			append(&v, keyvalues.BVDF_INT32); append_u32_le(&v, 8); append_u32_le(&v, 1790958186)
			append(&v, keyvalues.BVDF_END)

			append(&v, keyvalues.BVDF_MAP); append_u32_le(&v, 5) // secret_beta
			append(&v, keyvalues.BVDF_STRING); append_u32_le(&v, 6); append_cstr(&v, "27199999")
			append(&v, keyvalues.BVDF_STRING); append_u32_le(&v, 7); append_cstr(&v, "Private test")
			append(&v, keyvalues.BVDF_INT32); append_u32_le(&v, 8); append_u32_le(&v, 1796500000)
			append(&v, keyvalues.BVDF_INT32); append_u32_le(&v, 9); append_u32_le(&v, 1)
			append(&v, keyvalues.BVDF_END)

			append(&v, keyvalues.BVDF_MAP); append_u32_le(&v, 4) // staging
			append(&v, keyvalues.BVDF_INT32); append_u32_le(&v, 6); append_u32_le(&v, 27125055)
			append(&v, keyvalues.BVDF_STRING); append_u32_le(&v, 7); append_cstr(&v, "Bleeding edge builds")
			append(&v, keyvalues.BVDF_INT32); append_u32_le(&v, 8); append_u32_le(&v, 1796325887)
			append(&v, keyvalues.BVDF_END)

			append(&v, keyvalues.BVDF_MAP); append_u32_le(&v, 3) // public
			append(&v, keyvalues.BVDF_INT32); append_u32_le(&v, 6); append_u32_le(&v, 27072947)
			append(&v, keyvalues.BVDF_INT32); append_u32_le(&v, 8); append_u32_le(&v, 1796165825)
			append(&v, keyvalues.BVDF_END)
		}

		append(&v, keyvalues.BVDF_END) // end branches
		append(&v, keyvalues.BVDF_END) // end depots
		append(&v, keyvalues.BVDF_END) // end appinfo
		append(&v, keyvalues.BVDF_END) // end root
		return v[:]
	}

	buf := make([dynamic]byte, allocator)
	append_u32_le(&buf, keyvalues.APPINFO_MAGIC_V29)
	append_u32_le(&buf, 1) // universe
	table_offset_pos := len(buf)
	append_i64_le(&buf, 0) // patched below

	// Unrelated app 440 to verify O(1) skipping.
	append_u32_le(&buf, 440)
	append_u32_le(&buf, 64)
	for _ in 0 ..< 64 {
		append(&buf, 0)
	}

	// App 590830.
	vdf590 := make_app_vdf(false)
	append_u32_le(&buf, 590830)
	append_u32_le(&buf, u32(60 + len(vdf590)))
	for _ in 0 ..< 60 {
		append(&buf, 0)
	}
	append(&buf, ..vdf590)

	// App 2129370.
	vdf212 := make_app_vdf(true)
	append_u32_le(&buf, 2129370)
	append_u32_le(&buf, u32(60 + len(vdf212)))
	for _ in 0 ..< 60 {
		append(&buf, 0)
	}
	append(&buf, ..vdf212)

	// Terminator appid = 0.
	append_u32_le(&buf, 0)

	// Patch string table offset and append string table.
	table_offset := i64(len(buf))
	endian.put_i64(buf[table_offset_pos:table_offset_pos + 8], .Little, table_offset)
	append_u32_le(&buf, u32(len(strings_list)))
	for s in strings_list {
		append_cstr(&buf, s)
	}
	return buf[:]
}

@(private = "file")
build_v28_appinfo :: proc(header_bytes: int, allocator := context.allocator) -> []byte {
	v := make([dynamic]byte, context.temp_allocator)
	append(&v, keyvalues.BVDF_MAP); append_cstr(&v, "appinfo")
	append(&v, keyvalues.BVDF_MAP); append_cstr(&v, "depots")
	append(&v, keyvalues.BVDF_MAP); append_cstr(&v, "branches")
	append(&v, keyvalues.BVDF_MAP); append_cstr(&v, "public")
	append(&v, keyvalues.BVDF_STRING); append_cstr(&v, "buildid"); append_cstr(&v, "1001")
	append(&v, keyvalues.BVDF_END)
	append(&v, keyvalues.BVDF_MAP); append_cstr(&v, "staging")
	append(&v, keyvalues.BVDF_INT32); append_cstr(&v, "buildid"); append_u32_le(&v, 1002)
	append(&v, keyvalues.BVDF_STRING); append_cstr(&v, "description"); append_cstr(&v, "Bleeding edge")
	append(&v, keyvalues.BVDF_END)
	append(&v, keyvalues.BVDF_END)
	append(&v, keyvalues.BVDF_END)
	append(&v, keyvalues.BVDF_END)
	append(&v, keyvalues.BVDF_END)

	buf := make([dynamic]byte, allocator)
	append_u32_le(&buf, keyvalues.APPINFO_MAGIC_V28)
	append_u32_le(&buf, 1)
	append_u32_le(&buf, 590830)
	append_u32_le(&buf, u32(header_bytes + len(v)))
	for _ in 0 ..< header_bytes {
		append(&buf, 0xAA) // non-zero header bytes so v28 40-vs-60 check is exercised
	}
	append(&buf, ..v[:])
	append_u32_le(&buf, 0)
	return buf[:]
}

@(test)
appinfo_v28_and_v29_branches_parse :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// v29 with string table.
	v29 := build_v29_appinfo()
	root590, ok590 := keyvalues.parse_appinfo_app(v29, 590830)
	testing.expect(t, ok590)
	branches := domain.steam_branches_from_appinfo(root590)
	testing.expect_value(t, len(branches), 4)
	// Sorted: public first, staging second, then newest by timeupdated.
	testing.expect_value(t, branches[0].name, "public")
	testing.expect_value(t, branches[0].build_id, "27072947")
	testing.expect_value(t, branches[0].password_required, false)
	testing.expect_value(t, branches[1].name, "staging")
	testing.expect_value(t, branches[1].build_id, "27125055")
	testing.expect_value(t, branches[1].description, "Bleeding edge builds")
	testing.expect_value(t, branches[2].name, "secret_beta")
	testing.expect_value(t, branches[2].build_id, "27199999")
	testing.expect_value(t, branches[2].password_required, true)
	testing.expect_value(t, branches[3].name, "26.10.02")

	root212, ok212 := keyvalues.parse_appinfo_app(v29, 2129370)
	testing.expect(t, ok212)
	ed_branches := domain.steam_branches_from_appinfo(root212)
	testing.expect_value(t, len(ed_branches), 1)
	testing.expect_value(t, ed_branches[0].name, "public")
	testing.expect_value(t, ed_branches[0].build_id, "22976601")

	_, missing_ok := keyvalues.parse_appinfo_app(v29, 999999)
	testing.expect(t, !missing_ok)

	// v28 with 60-byte header and 40-byte header.
	for hdr in ([?]int{60, 40}) {
		v28 := build_v28_appinfo(hdr)
		r, ok := keyvalues.parse_appinfo_app(v28, 590830)
		testing.expect(t, ok)
		bs := domain.steam_branches_from_appinfo(r)
		testing.expect_value(t, len(bs), 2)
		testing.expect_value(t, bs[0].name, "public")
		testing.expect_value(t, bs[0].build_id, "1001")
		testing.expect_value(t, bs[1].name, "staging")
		testing.expect_value(t, bs[1].build_id, "1002")
		testing.expect_value(t, bs[1].description, "Bleeding edge")
	}

	// If the VM's real Steam appinfo.vdf is present, verify it parses cleanly too.
	real_path := "/mnt/sbox/home/.local/share/Steam/appcache/appinfo.vdf"
	if real_data, err := os.read_entire_file(real_path, context.allocator); err == nil {
		real_root, real_ok := keyvalues.parse_appinfo_app(real_data, 590830)
		testing.expect(t, real_ok)
		real_branches := domain.steam_branches_from_appinfo(real_root)
		testing.expect(t, len(real_branches) >= 2)
		_, has_public := domain.find_branch(real_branches, "public")
		_, has_staging := domain.find_branch(real_branches, "staging")
		testing.expect(t, has_public)
		testing.expect(t, has_staging)
	}
}

@(test)
user_app_config_hex_binary_vdf_patches_cleanly :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// Exact real hex from Steam's localconfig.vdf for app 590830:
	// 00 "UserConfig"\0 01 "language"\0 "english"\0 01 "BetaKey"\0 "public"\0 08 08
	REAL_590 :: "0055736572436f6e66696700016c616e677561676500656e676c6973680001426574614b6579007075626c6963000808"
	same, ok := keyvalues.patch_user_app_config_hex(REAL_590, "public")
	testing.expect(t, ok)
	testing.expect_value(t, same, REAL_590)

	// Switch to staging: language=english preserved, BetaKey becomes staging.
	staging, ok2 := keyvalues.patch_user_app_config_hex(REAL_590, "staging")
	testing.expect(t, ok2)
	expected_staging := "0055736572436f6e66696700016c616e677561676500656e676c6973680001426574614b65790073746167696e67000808"
	testing.expect_value(t, staging, expected_staging)

	// Real 2129370 "internal" block is promoted to "UserConfig" preserving language.
	REAL_212 :: "00696e7465726e616c00016c616e677561676500656e676c697368000808"
	patched_212, ok3 := keyvalues.patch_user_app_config_hex(REAL_212, "public")
	testing.expect(t, ok3)
	testing.expect_value(t, patched_212, REAL_590)

	// Empty creates a fresh UserConfig block.
	fresh, ok4 := keyvalues.patch_user_app_config_hex("", "staging")
	testing.expect(t, ok4)
	testing.expect_value(t, fresh, "0055736572436f6e6669670001426574614b65790073746167696e67000808")

	// In-place localconfig.vdf patching preserves other apps.
	lc := `"UserLocalConfigStore"
{
	"UserAppConfig"
	{
		"590830"		"` + REAL_590 + `"
		"220"		"` + REAL_212 + `"
	}
}
`
	edited, lc_ok := domain.patch_localconfig_branch(lc, "590830", "staging")
	testing.expect(t, lc_ok)
	got_590, _ := keyvalues.get_value(edited, domain.user_app_config_path("590830"))
	got_220, _ := keyvalues.get_value(edited, domain.user_app_config_path("220"))
	testing.expect_value(t, got_590, expected_staging)
	testing.expect_value(t, got_220, REAL_212)
}

@(test)
steam_manifest_and_editor_sync_detection :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	manifest := `"AppState"
{
	"appid"		"590830"
	"StateFlags"		"4"
	"buildid"		"27072947"
	"TargetBuildID"		"0"
	"UpdateResult"		"0"
	"UserConfig"
	{
		"language"		"english"
		"BetaKey"		"public"
	}
	"MountedConfig"
	{
		"language"		"english"
		"BetaKey"		"public"
	}
}
`
	patched, ok := domain.patch_steam_manifest_branch(manifest, "staging", "27125055")
	testing.expect(t, ok)
	root, parsed := keyvalues.parse(patched)
	testing.expect(t, parsed)
	app, has_app := domain.steam_app_from_manifest(root)
	testing.expect(t, has_app)
	testing.expect_value(t, app.branch, "staging")
	testing.expect_value(t, app.state_flags, u32(6))
	testing.expect_value(t, app.target_build_id, "27125055")
	fv, _ := keyvalues.get_value(patched, {"AppState", "FullValidateAfterNextUpdate"})
	testing.expect_value(t, fv, "1")
	mc, _ := keyvalues.get_value(patched, {"AppState", "MountedConfig", "BetaKey"})
	testing.expect_value(t, mc, "staging")

	// While StateFlags=6 (UpdateRequired) and TargetBuildID="0" (validation on same build),
	// steam_phase must wait rather than falsely returning Up_To_Date.
	validated, vok := domain.patch_steam_manifest_validate(manifest, "0")
	testing.expect(t, vok)
	vroot, _ := keyvalues.parse(validated)
	vapp, _ := domain.steam_app_from_manifest(vroot)
	phase, _ := domain.steam_phase(vapp, "")
	testing.expect_value(t, phase, domain.Steam_Phase.Waiting)

	// Editor sync status checks (including appinfo buildid > manifest buildid when TargetBuildID=0).
	engine_branches := []domain.Branch{{name = "public", build_id = "27072947"}, {name = "staging", build_id = "27125055"}}
	editor_branches := []domain.Branch{{name = "public", build_id = "22976601"}}

	engine_cur := domain.Steam_App{app_id = "590830", build_id = "27072947", target_build_id = "0", branch = "public"}
	editor_cur := domain.Steam_App{app_id = "2129370", build_id = "22976601", target_build_id = "0", branch = "public"}
	st := domain.steam_editor_sync_status(engine_cur, true, true, editor_cur, engine_branches, editor_branches)
	testing.expect_value(t, st.state, domain.Editor_Sync_State.Up_To_Date)
	testing.expect(t, !st.engine_behind && !st.editor_behind)

	// Engine behind appinfo even with TargetBuildID=0.
	engine_old := domain.Steam_App{app_id = "590830", build_id = "27000000", target_build_id = "0", branch = "public"}
	st_eng_old := domain.steam_editor_sync_status(engine_old, true, true, editor_cur, engine_branches, editor_branches)
	testing.expect_value(t, st_eng_old.state, domain.Editor_Sync_State.Behind)
	testing.expect(t, st_eng_old.engine_behind)

	// Editor 2129370 behind appinfo.
	editor_old := domain.Steam_App{app_id = "2129370", build_id = "22000000", target_build_id = "0", branch = "public"}
	st_ed_old := domain.steam_editor_sync_status(engine_cur, true, true, editor_old, engine_branches, editor_branches)
	testing.expect_value(t, st_ed_old.state, domain.Editor_Sync_State.Behind)
	testing.expect(t, st_ed_old.editor_behind)

	// Native Linux Steam install without 2129370 manifest -> Bundled_Only.
	st_bundled := domain.steam_editor_sync_status(engine_cur, true, false, {}, engine_branches, editor_branches)
	testing.expect_value(t, st_bundled.state, domain.Editor_Sync_State.Bundled_Only)

	// Missing sbox-dev -> Missing.
	st_missing := domain.steam_editor_sync_status(engine_cur, false, false, {}, engine_branches, editor_branches)
	testing.expect_value(t, st_missing.state, domain.Editor_Sync_State.Missing)
}
@(private = "file")
steam_mock: struct {
	root:        string,
	running:     []string,
	started:     [dynamic]string,
	manifest590: string,
	manifest212: string,
}

@(private = "file")
git_mock: struct {
	dirty:    bool,
	git_cmds: [dynamic]string,
}

@(test)
steam_branch_switch_refuses_while_steam_runs_and_switches_when_closed :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	dir := temp_folder(t)
	defer os.remove_all(dir)
	root := join(dir, "Steam")
	engine_dir := join(root, "steamapps", "common", "sbox")
	put_file(t, join(engine_dir, "sbox"), "")
	put_file(t, join(engine_dir, "sbox-dev"), "")
	_ = os.make_directory_all(join(engine_dir, "bin"))

	m590 := join(root, "steamapps", "appmanifest_590830.acf")
	m212 := join(root, "steamapps", "appmanifest_2129370.acf")
	lc := join(root, "userdata", "1", "config", "localconfig.vdf")
	put_file(t, m590, `"AppState"
{
	"appid"		"590830"
	"StateFlags"		"4"
	"installdir"		"sbox"
	"buildid"		"27072947"
	"TargetBuildID"		"0"
	"UpdateResult"		"0"
	"UserConfig"
	{
		"language"		"english"
		"BetaKey"		"public"
	}
	"MountedConfig"
	{
		"language"		"english"
		"BetaKey"		"public"
	}
}
`)
	put_file(t, m212, `"AppState"
{
	"appid"		"2129370"
	"StateFlags"		"4"
	"installdir"		"sbox-editor"
	"buildid"		"22000000"
	"TargetBuildID"		"0"
	"UpdateResult"		"0"
	"UserConfig"
	{
		"language"		"english"
	}
	"MountedConfig"
	{
		"language"		"english"
	}
}
`)
	put_file(t, lc, `"UserLocalConfigStore"
{
	"UserAppConfig"
	{
		"590830"		"0055736572436f6e66696700016c616e677561676500656e676c6973680001426574614b6579007075626c6963000808"
	}
}
`)
	appinfo_path := join(root, "appcache", "appinfo.vdf")
	_ = os.make_directory_all(join(root, "appcache"))
	testing.expect(t, os.write_entire_file(appinfo_path, build_v29_appinfo()) == nil)
	steam_mock = {
		root        = root,
		running     = {"/usr/bin/steam"},
		manifest590 = m590,
		manifest212 = m212,
	}
	steam_mock.started.allocator = context.allocator

	s := adapters.os_services()
	s.env.steam_roots = proc(allocator: runtime.Allocator) -> []string {
		return slice.clone([]string{steam_mock.root}, allocator)
	}
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {
		return slice.clone(steam_mock.running, allocator)
	}
	s.processes.environment = proc(names: []string, allocator: runtime.Allocator) -> ([]string, string) {
		return nil, ""
	}
	s.processes.start = proc(command: []string, working_directory: string, env: []string) -> string {
		joined := strings.join(command, " ", context.allocator)
		append(&steam_mock.started, joined)
		// Simulate Steam finishing validation on 590830 or 2129370 when validate URI is sent.
		if strings.contains(joined, "steam://validate/590830") {
			data, _ := os.read_entire_file(steam_mock.manifest590, context.temp_allocator)
			done, _ := keyvalues.set_value(string(data), {"AppState", "StateFlags"}, "4", context.temp_allocator)
			done, _ = keyvalues.set_value(done, {"AppState", "buildid"}, "27125055", context.temp_allocator)
			done, _ = keyvalues.set_value(done, {"AppState", "TargetBuildID"}, "0", context.temp_allocator)
			_ = os.write_entire_file(steam_mock.manifest590, transmute([]byte)done)
		} else if strings.contains(joined, "steam://validate/2129370") {
			data, _ := os.read_entire_file(steam_mock.manifest212, context.temp_allocator)
			done, _ := keyvalues.set_value(string(data), {"AppState", "StateFlags"}, "4", context.temp_allocator)
			done, _ = keyvalues.set_value(done, {"AppState", "buildid"}, "22976601", context.temp_allocator)
			done, _ = keyvalues.set_value(done, {"AppState", "TargetBuildID"}, "0", context.temp_allocator)
			_ = os.write_entire_file(steam_mock.manifest212, transmute([]byte)done)
		}
		return ""
	}

	engine := domain.Engine{path = engine_dir, source = .Steam, executable = "sbox"}
	targets := usecases.update_targets(s, {engine})
	testing.expect_value(t, len(targets), 1)
	testing.expect_value(t, targets[0].kind, domain.Update_Kind.Steam)
	testing.expect_value(t, targets[0].has_editor_app, true)
	testing.expect_value(t, targets[0].editor_sync.editor_behind, true)
	testing.expect_value(t, targets[0].pending, true)

	// The manifest belongs only to its installdir, not another copy beside it.
	copy_dir := join(root, "steamapps", "common", "sbox-backup")
	put_file(t, join(copy_dir, "sbox"), "")
	copy_targets := usecases.update_targets(s, {domain.Engine{path = copy_dir, executable = "sbox"}})
	testing.expect_value(t, copy_targets[0].kind, domain.Update_Kind.Copy)
	_, copy_error := usecases.switch_branch_plan(s, copy_targets[0], "staging", .Linux)
	testing.expect(t, copy_error != "")

	// Listing branches works and detects editor behind.
	report := usecases.install_branches(s, targets[0])
	testing.expect_value(t, report.current, "public")
	testing.expect_value(t, len(report.branches), 4)
	testing.expect_value(t, report.steam_running, true)

	// Refuses while Steam is running and restart_steam == false.
	progress: usecases.Update_Progress
	ok, err := usecases.switch_branch(s, targets[0], "staging", false, {}, &progress)
	testing.expect(t, !ok)
	testing.expect(t, strings.contains(err, "--restart-steam"))

	// Now with Steam closed, switch_branch updates manifests, localconfig.vdf, and validates both apps.
	steam_mock.running = nil
	progress = {}
	ok, err = usecases.switch_branch(s, targets[0], "staging", false, {}, &progress)
	testing.expectf(t, ok, "switch_branch failed: %s", err)

	final_app, _ := usecases.read_steam_app(s, m590)
	testing.expect_value(t, final_app.branch, "staging")
	testing.expect_value(t, final_app.build_id, "27125055")

	final_ed, _ := usecases.read_steam_app(s, m212)
	testing.expect_value(t, final_ed.build_id, "22976601")

	lc_after := read_text(lc)
	hex_after, _ := keyvalues.get_value(lc_after, domain.user_app_config_path("590830"))
	testing.expect_value(t, hex_after, "0055736572436f6e66696700016c616e677561676500656e676c6973680001426574614b65790073746167696e67000808")

	saw_590, saw_212 := false, false
	for cmd in steam_mock.started {
		saw_590 ||= strings.contains(cmd, "steam://validate/590830")
		saw_212 ||= strings.contains(cmd, "steam://validate/2129370")
	}
	testing.expect(t, saw_590)
	testing.expect(t, saw_212)
}

@(test)
git_branches_dirty_tree_refusal_and_switch_flow :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// Parse refs output including origin/HEAD and pipe in subject.
	refs_out := `* |refs/heads/master|253404f8f|1796564993|Main build | fix
 |refs/remotes/origin/HEAD|253404f8f|1796564993|Main build | fix
 |refs/remotes/origin/master|253404f8f|1796564993|Main build | fix
 |refs/remotes/origin/borealis|f2cc89d6b|1796259802|New renderer
 |refs/remotes/origin/winter-menu|596a150cf|1765465700|Winter menu
`
	branches := domain.git_branches_from_refs(refs_out, "master")
	testing.expect_value(t, len(branches), 3)
	testing.expect_value(t, branches[0].name, "master")
	testing.expect_value(t, branches[0].current, true)
	testing.expect_value(t, branches[0].local, true)
	testing.expect_value(t, branches[0].description, "Main build | fix")
	testing.expect_value(t, branches[1].name, "borealis")
	testing.expect_value(t, branches[1].local, false)
	testing.expect_value(t, branches[2].name, "winter-menu")

	// Set up a mock git checkout on disk.
	dir := temp_folder(t)
	defer os.remove_all(dir)
	repo := join(dir, "sbox-public")
	game := join(repo, "game")
	put_file(t, join(repo, ".git", "HEAD"), "ref: refs/heads/master\n")
	put_file(t, join(repo, ".git", "refs", "heads", "master"), "253404f8f1234567890abcdef\n")
	put_file(t, join(game, "sbox"), "")
	put_file(t, join(game, "sbox-dev"), "")
	_ = os.make_directory_all(join(game, "bin"))

	git_mock = {dirty = true}
	git_mock.git_cmds.allocator = context.allocator

	s := adapters.os_services()
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {return nil}
	s.processes.run = proc(command: []string, working_directory: string, on_line: usecases.Line_Handler, progress: ^usecases.Progress) -> (int, string) {
		joined := strings.join(command, " ", context.allocator)
		append(&git_mock.git_cmds, joined)
		if len(command) >= 3 && command[0] == "git" && command[1] == "status" && command[2] == "--porcelain" {
			if git_mock.dirty && on_line.procedure != nil {
				on_line.procedure(on_line.data, " M engine/Foo.cs")
			}
			return 0, ""
		}
		if len(command) >= 4 && command[0] == "git" && command[1] == "show-ref" {
			// Pretend borealis only exists on origin.
			if strings.has_prefix(command[len(command) - 1], "refs/heads/") {
				return 1, ""
			}
			return 0, ""
		}
		return 0, ""
	}

	engine := domain.Engine{path = game, source = .Search, executable = "sbox"}
	targets := usecases.update_targets(s, {engine})
	testing.expect_value(t, targets[0].kind, domain.Update_Kind.Git)

	// Dry-run plan works.
	plan, plan_err := usecases.switch_branch_plan(s, targets[0], "borealis", .Linux)
	testing.expect_value(t, plan_err, "")
	testing.expect(t, strings.contains(plan, "borealis"))
	testing.expect(t, strings.contains(plan, "Setup.sh"))

	// Dirty tree refuses branch switch.
	progress: usecases.Update_Progress
	ok, err := usecases.switch_branch(s, targets[0], "borealis", false, {}, &progress)
	testing.expect(t, !ok)
	testing.expect(t, strings.contains(err, "uncommitted changes"))

	// Clean tree fetches, checks out origin/borealis, pulls, and runs Setup.
	git_mock.dirty = false
	clear(&git_mock.git_cmds)
	progress = {}
	ok, err = usecases.switch_branch(s, targets[0], "borealis", false, {}, &progress)
	testing.expectf(t, ok, "git switch_branch failed: %s", err)

	saw_fetch, saw_checkout, saw_pull, saw_setup := false, false, false, false
	for c in git_mock.git_cmds {
		saw_fetch ||= strings.contains(c, "git fetch --prune origin")
		saw_checkout ||= strings.contains(c, "git checkout -B borealis origin/borealis")
		saw_pull ||= strings.contains(c, "git pull --ff-only")
		saw_setup ||= strings.contains(c, "Setup")
	}
	testing.expect(t, saw_fetch)
	testing.expect(t, saw_checkout)
	testing.expect(t, saw_pull)
	testing.expect(t, saw_setup)
}
