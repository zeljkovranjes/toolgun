package tests

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "../src/adapters"
import "../src/domain"
import "../src/keyvalues"
import "../src/usecases"
// turning the hook off must give back the user's launch options as they were.
@(test)
launch_options_are_hooked_in_place_and_given_back :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	config := `"UserLocalConfigStore"
{
	"Software"
	{
		"Valve"
		{
			"Steam"
			{
				"apps"
				{
					"590830"
					{
						"LastPlayed"		"1"
						"LaunchOptions"		"env -u DOTNET_ROOT %command%"
					}
					"220"
					{
						"LaunchOptions"		"-novid"
					}
				}
			}
		}
	}
	"friends"		"x"
}
`
	toolgun := `C:\tools\toolgun.exe`
	path := domain.launch_options_path("590830")
	options, _ := keyvalues.get_value(config, path)
	hooked := domain.hooked_launch_options(options, toolgun)
	testing.expect_value(t, hooked, `env -u DOTNET_ROOT "C:\tools\toolgun.exe" run -- %command%`)

	edited, ok := keyvalues.set_value(config, path, hooked)
	testing.expect(t, ok)
	read, _ := keyvalues.get_value(edited, path)
	testing.expect_value(t, read, hooked)
	other, _ := keyvalues.get_value(edited, domain.launch_options_path("220"))
	testing.expect_value(t, other, "-novid")

	// The editor's app has no block yet: it is made inside apps.
	editor := domain.launch_options_path(domain.STEAM_EDITOR_APP_ID)
	edited, ok = keyvalues.set_value(edited, editor, domain.hooked_launch_options("", toolgun))
	testing.expect(t, ok)
	read, _ = keyvalues.get_value(edited, editor)
	testing.expect_value(t, read, `"C:\tools\toolgun.exe" run -- %command%`)

	testing.expect_value(t, domain.unhooked_launch_options(hooked), "env -u DOTNET_ROOT %command%")
	testing.expect_value(t, domain.unhooked_launch_options(read), "")
	testing.expect_value(t, domain.hooked_launch_options("-dev", toolgun), `"C:\tools\toolgun.exe" run -- %command% -dev`)

	wrapper := `"/opt/custom wrapper" run -- %command% -dev`
	testing.expect(t, !domain.launch_options_hooked(wrapper))
	testing.expect_value(t, domain.unhooked_launch_options(domain.hooked_launch_options(wrapper, toolgun)), wrapper)
}

// The environment file beside the hook is how settings reach s&box under Steam:
// its last word on a variable wins over what toolgun set, and a bare name unsets.
@(test)
run_environment_file_overrides_in_order :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	text := "# s&box under Proton\r\nDOTNET_GCgen0size=0x4000000\n\n  WINEDEBUG=-all  \nbad name=1\n=x\nDOTNET_TieredPGO=1\nDOTNET_ROOT\nDOTNET_TieredPGO=0\n"
	entries := domain.parse_run_environment(text)
	testing.expect_value(t, len(entries), 5)
	testing.expect_value(t, entries[1], "WINEDEBUG=-all")

	env := make([dynamic]string)
	append(&env, `DOTNET_STARTUP_HOOKS=Z:\hook.dll`, "DOTNET_ROOT")
	for entry in entries {
		domain.set_run_variable(&env, entry)
	}
	testing.expect_value(t, len(env), 5)
	testing.expect_value(t, env[0], `DOTNET_STARTUP_HOOKS=Z:\hook.dll`)
	testing.expect_value(t, env[1], "DOTNET_GCgen0size=0x4000000")
	testing.expect_value(t, env[3], "DOTNET_ROOT")
	testing.expect_value(t, env[4], "DOTNET_TieredPGO=0")
}

@(private = "file")
@(thread_local)
routing_fake: struct {
	config_dir:    string,
	exe_path:      string,
	steam_root:    string,
	steam_running: bool,
}

@(private = "file")
routing_fake_services :: proc() -> usecases.Services {
	s := adapters.os_services()
	s.env.get = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {return "", false}
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {
		return strings.clone(routing_fake.config_dir, allocator)
	}
	s.env.executable_path = proc(allocator: runtime.Allocator) -> string {
		return strings.clone(routing_fake.exe_path, allocator)
	}
	s.env.steam_roots = proc(allocator: runtime.Allocator) -> []string {
		out := make([]string, 1, allocator)
		out[0] = strings.clone(routing_fake.steam_root, allocator)
		return out
	}
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {
		if !routing_fake.steam_running {
			return nil
		}
		out := make([]string, 1, allocator)
		out[0] = strings.clone("/usr/bin/steam", allocator)
		return out
	}
	return s
}

// ensure_project_routing copies the sibling hook DLL, enables the hook when
// unset, hooks Steam LaunchOptions while Steam is closed, skips Steam edits
// while Steam is running, and respects an explicit hook=false setting.
@(test)
ensure_project_routing_syncs_hook_and_steam :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	root := temp_folder(t)
	defer os.remove_all(root)

	bin_v1 := join(root, "v1")
	bin_v2 := join(root, "v2")
	cfg := join(root, "cfg")
	steam := join(root, "steam")
	put_file(t, join(bin_v1, "toolgun-hook.dll"), "hook-v1")
	put_file(t, join(bin_v2, "toolgun-hook.dll"), "hook-v2-newer")
	put_file(t, join(steam, "steamapps/libraryfolders.vdf"), fmt.tprintf("\"libraryfolders\"\n{\n\t\"0\"\n\t{\n\t\t\"path\"\t\t\"%s\"\n\t}\n}\n", steam))
	put_file(t, join(steam, "steamapps/appmanifest_590830.acf"), "\"AppState\"\n{\n\t\"appid\"\t\t\"590830\"\n\t\"installdir\"\t\t\"sbox\"\n\t\"buildid\"\t\t\"1\"\n}\n")
	put_file(t, join(steam, "steamapps/common/sbox/sbox"), "")
	localconfig := join(steam, "userdata/12345/config/localconfig.vdf")
	put_file(t, localconfig, `"UserLocalConfigStore"
{
	"Software"
	{
		"Valve"
		{
			"Steam"
			{
				"apps"
				{
					"590830"
					{
						"LastPlayed"		"1"
					}
				}
			}
		}
	}
}
`)

	routing_fake = {
		config_dir    = cfg,
		exe_path      = join(bin_v1, "toolgun-gui"),
		steam_root    = steam,
		steam_running = false,
	}
	s := routing_fake_services()

	// First run with Steam closed: installs hook DLL, enables hook, and hooks Steam LaunchOptions.
	testing.expect(t, usecases.ensure_project_routing(s))
	testing.expect(t, usecases.hook_enabled(s))
	hook_dst := join(cfg, "hook/toolgun-hook.dll")
	testing.expect_value(t, read_text(hook_dst), "hook-v1")
	lc1 := read_text(localconfig)
	opt590, _ := keyvalues.get_value(lc1, domain.launch_options_path("590830"))
	testing.expect(t, domain.launch_options_hooked(opt590))
	testing.expect(t, strings.contains(opt590, join(bin_v1, "toolgun")))

	// Second run: already up to date.
	testing.expect(t, !usecases.ensure_project_routing(s))

	// Upgrading to v2 while Steam is running: syncs hook DLL immediately, leaves localconfig.vdf alone.
	routing_fake.exe_path = join(bin_v2, "toolgun-gui")
	routing_fake.steam_running = true
	testing.expect(t, usecases.ensure_project_routing(s))
	testing.expect_value(t, read_text(hook_dst), "hook-v2-newer")
	opt_running, _ := keyvalues.get_value(read_text(localconfig), domain.launch_options_path("590830"))
	testing.expect(t, strings.contains(opt_running, join(bin_v1, "toolgun")))

	// Refusal while Steam runs must not leave the GUI's choice changed.
	problem, disabled := usecases.hook_set(s, false, false)
	testing.expect(t, !disabled && strings.contains(problem, "--restart-steam"))
	testing.expect(t, usecases.hook_enabled(s))
	testing.expect_value(t, read_text(localconfig), lc1)

	// hook_status marks the stale Steam launch option as not up_to_date.
	st := usecases.hook_status(s)
	testing.expect(t, len(st.launches) > 0)
	testing.expect(t, st.launches[0].hooked)
	testing.expect(t, !st.launches[0].up_to_date)

	// Once Steam closes, ensure_project_routing updates LaunchOptions to v2.
	routing_fake.steam_running = false
	testing.expect(t, usecases.ensure_project_routing(s))
	opt_v2, _ := keyvalues.get_value(read_text(localconfig), domain.launch_options_path("590830"))
	testing.expect(t, strings.contains(opt_v2, join(bin_v2, "toolgun")))

	// Explicit hook=false opt-out is respected.
	put_file(t, join(cfg, "settings.json"), "{\n  \"hook\": false\n}\n")
	put_file(t, join(bin_v2, "toolgun-hook.dll"), "hook-v3-ignored")
	testing.expect(t, !usecases.ensure_project_routing(s))
	testing.expect_value(t, read_text(hook_dst), "hook-v2-newer")
}

@(test)
run_respects_hook_off_and_passes_arguments_and_exit_status :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	routing_fake = {config_dir = join(root, "config"), exe_path = join(root, "bin", "toolgun")}
	s := routing_fake_services()
	put_file(t, join(root, "bin", domain.HOOK_FILE), "new")
	put_file(t, usecases.hook_path(s), "old")
	put_file(t, join(routing_fake.config_dir, "settings.json"), `{"hook":false}`)
	put_file(t, join(routing_fake.config_dir, "hook", "environment"), "MODE=1\nMODE=2\n")
	s.env.get = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {
		if key == "DOTNET_ROOT" {
			return "/usr/share/dotnet", true
		}
		return "", false
	}
	s.processes.exec = proc(command, env: []string) -> (int, string) {
		if len(command) != 3 || command[0] != "proton" || command[1] != "--flag" || command[2] != "two words" {
			return 1, "command changed"
		}
		if len(env) != 2 || env[0] != "DOTNET_ROOT" || env[1] != "MODE=2" {
			return 1, "unexpected environment"
		}
		return 42, ""
	}
	code, problem := usecases.hook_run(s, {"proton", "--flag", "two words"})
	testing.expect_value(t, problem, "")
	testing.expect_value(t, code, 42)
	testing.expect_value(t, read_text(usecases.hook_path(s)), "old")
}
