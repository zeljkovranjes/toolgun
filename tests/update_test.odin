package tests

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

// Steam writes the manifest in several passes; the update is done only when the
// build, the flags and the result agree, and a failed one says why.
@(test)
a_steam_update_is_followed_through_its_manifest :: proc(t: ^testing.T) {
	app := domain.Steam_App{build_id = "100", target_build_id = "200", state_flags = 6}
	phase, _ := domain.steam_phase(app, "200")
	testing.expect_value(t, phase, domain.Steam_Phase.Waiting)

	app.state_flags = 6 | domain.APP_STATE_UPDATE_STARTED
	app.bytes_to_download, app.bytes_downloaded = 1000, 250
	fraction: f32
	phase, fraction = domain.steam_phase(app, "200")
	testing.expect_value(t, phase, domain.Steam_Phase.Downloading)
	testing.expect_value(t, fraction, 0.25)

	// The new build is written before Steam clears its update flags.
	app.build_id = "200"
	phase, _ = domain.steam_phase(app, "200")
	testing.expect_value(t, phase, domain.Steam_Phase.Downloading)
	app.state_flags = 4
	phase, _ = domain.steam_phase(app, "200")
	testing.expect_value(t, phase, domain.Steam_Phase.Done)

	app = {build_id = "100", target_build_id = "200", state_flags = 6, update_result = 12}
	phase, _ = domain.steam_phase(app, "200")
	testing.expect_value(t, phase, domain.Steam_Phase.Failed)
	testing.expect_value(t, domain.steam_update_error(app.update_result), "not enough disk space")
}

// The editor launcher in its own Steam folder keeps s&box from updating too; a
// folder that only starts with the install's name does not.
@(test)
running_s_and_box_programs_block_an_update :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	running := []string {
		"/steam/steamapps/common/sbox/sbox-dev.exe",
		"/steam/steamapps/common/sbox-editor/sbox-editor.exe",
		"/steam/steamapps/common/sboxes/other.exe",
		"/usr/bin/bash",
	}
	folder := "/steam/steamapps/common/sbox"
	if ODIN_OS == .Windows {
		for &path in running {
			path, _ = strings.replace_all(path, "/", "\\")
		}
		folder, _ = strings.replace_all(folder, "/", "\\")
	}
	blockers := domain.update_blockers(running, folder)
	testing.expect_value(t, len(blockers), 2)
}

@(test)
steam_update_does_not_ignore_an_editor_branch_mismatch :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	engine := domain.Engine{path = join(root, "steamapps", "common", "sbox"), executable = "sbox"}
	put_file(t, domain.editor_program(engine), "")
	manifest := domain.steam_manifest_path(engine.path)
	editor := domain.steam_manifest_path_for_app(engine.path, domain.STEAM_EDITOR_APP_ID)
	put_file(t, manifest, `"AppState" { "appid" "590830" "buildid" "5" "installdir" "sbox" }`)
	put_file(t, editor, `"AppState" { "appid" "2129370" "buildid" "8" "UserConfig" { "BetaKey" "staging" } }`)
	s := adapters.os_services()
	s.env.steam_roots = proc(allocator: runtime.Allocator) -> []string {return nil}
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {
		env := make([]string, 1, allocator)
		env[0] = "steam"
		return env
	}
	s.processes.start = proc(command: []string, working_directory: string, env: []string) -> string {
		panic("update must refuse before starting Steam")
	}
	target := usecases.update_targets(s, {engine})[0]
	testing.expect(t, target.pending)
	testing.expect_value(t, target.editor_sync.state, domain.Editor_Sync_State.Branch_Mismatch)
	progress: usecases.Update_Progress
	ok, problem := usecases.update_install(s, target, {}, &progress)
	testing.expect(t, !ok && strings.contains(problem, "owns"))
	target.steam_root = root
	ok, problem = usecases.update_install(s, target, {}, &progress)
	testing.expect(t, !ok && strings.contains(problem, "--restart-steam"))
}
