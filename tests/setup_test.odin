package tests

import "base:runtime"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/keyvalues"
import "../src/usecases"

// Where DOTNET_ROOT is set must be found in every shell's own syntax, and the
// launch options that keep it from Proton must keep the user's own options.
@(test)
dotnet_variables_are_found_and_kept_from_proton :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	shell := "# export DOTNET_ROOT=/old\nexport DOTNET_ROOT_X64=/x\nexport DOTNET_ROOT=\"$HOME/.dotnet\"\n"
	lines, values := domain.variable_assignments(shell, "DOTNET_ROOT")
	testing.expect_value(t, len(lines), 1)
	testing.expect_value(t, lines[0], 3)
	testing.expect_value(t, values[0], "$HOME/.dotnet")
	fish := "set -gx DOTNET_ROOT /home/me/.dotnet\n"
	_, values = domain.variable_assignments(fish, "DOTNET_ROOT")
	testing.expect_value(t, values[0], "/home/me/.dotnet")
	universal := "SETUVAR --export DOTNET_ROOT:/home/me/.dotnet\n"
	_, values = domain.variable_assignments(universal, "DOTNET_ROOT")
	testing.expect_value(t, values[0], "/home/me/.dotnet")
	pam := "DOTNET_ROOT DEFAULT=/opt/dotnet\n"
	_, values = domain.variable_assignments(pam, "DOTNET_ROOT")
	testing.expect_value(t, values[0], "/opt/dotnet")

	toolgun := "/opt/toolgun"
	testing.expect_value(t, domain.dotnet_cleared_launch_options("", toolgun), "env -u DOTNET_ROOT -u DOTNET_ROOT_X64 %command%")
	cleared := domain.dotnet_cleared_launch_options("PROTON_LOG=1 %command% -dev", toolgun)
	testing.expect_value(t, cleared, "PROTON_LOG=1 env -u DOTNET_ROOT -u DOTNET_ROOT_X64 %command% -dev")
	testing.expect_value(t, domain.dotnet_cleared_launch_options(cleared, toolgun), cleared)
	testing.expect_value(t, domain.dotnet_cleared_launch_options("-dev", toolgun), "env -u DOTNET_ROOT -u DOTNET_ROOT_X64 %command% -dev")
	hooked := domain.hooked_launch_options("", toolgun)
	testing.expect(t, domain.launch_options_clear_dotnet(hooked))
	testing.expect(t, !domain.launch_options_clear_dotnet("env -u DOTNET_ROOT %command%"))
	testing.expect_value(t, slashed(domain.toolgun_cli_path("/opt/tg/toolgun-gui", .Linux)), "/opt/tg/toolgun")
}

// Only a Proton from 9 on runs s&box; a Proton-CachyOS installed is preferred.
@(test)
compat_tools_are_rated_by_their_proton :: proc(t: ^testing.T) {
	cases := [?]struct {
		name:   string,
		rating: domain.Compat_Rating,
	}{{"", .None}, {"proton_8", .Fails}, {"proton_63", .Fails}, {"proton_9", .Works}, {"proton_10", .Works}, {"proton_experimental", .Works}, {"GE-Proton9-20", .Works}, {"GE-Proton8-32", .Fails}, {"Proton-CachyOS Latest", .Works}, {"steamlinuxruntime_sniper", .Fails}, {"luxtorpeda", .Unknown}}
	for c in cases {
		testing.expectf(t, domain.compat_tool_rating(c.name) == c.rating, "%s: %v, not %v", c.name, domain.compat_tool_rating(c.name), c.rating)
	}
	testing.expect_value(t, domain.recommended_compat_tool({"GE-Proton9-20", "proton-cachyos-slr"}), "proton-cachyos-slr")
	testing.expect_value(t, domain.recommended_compat_tool({"GE-Proton9-20"}), domain.PROTON_EXPERIMENTAL)
}

// A Steam started from a shell is told apart from the desktop session's.
@(test)
a_steam_started_from_a_shell_is_noticed :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	session := []string{"DISPLAY=:0", "XAUTHORITY=/run/user/1000/xauth", "LANG=en_US.UTF-8"}
	testing.expect_value(t, len(domain.steam_environment_problems(session, session)), 0)
	shell := []string{"DISPLAY=:0", "CI=true", "LC_ALL=C", "LANG=en_US.UTF-8"}
	problems := domain.steam_environment_problems(shell, session)
	testing.expect_value(t, len(problems), 3)
	testing.expect(t, slice.contains(problems, "CI=true"))
	testing.expect(t, slice.contains(problems, "no XAUTHORITY"))

	testing.expect(t, domain.sdk_satisfies({"10.0.403"}, "10.0"))
	testing.expect(t, domain.sdk_satisfies({"9.0.100", "10.0.403"}, "10.0.100"))
	testing.expect(t, !domain.sdk_satisfies({"10.0.403"}, "10.0.500"))
	testing.expect(t, !domain.sdk_satisfies({"9.0.300"}, "10.0"))
	_, hardware := domain.parse_vulkan_summary("\tdeviceType = PHYSICAL_DEVICE_TYPE_CPU\n\tdeviceName = llvmpipe (LLVM 19.1.7, 256 bits)\n")
	testing.expect(t, !hardware)
}

@(private = "file")
fake: struct {
	home:    string,
	root:    string,
	running: []string,
}

// The setup changes Steam's files only while Steam is closed, puts Proton and
// the launch options in place in Steam's own format, and a second run finds
// nothing to do.
@(test)
setup_edits_steam_files_once_and_only_while_steam_is_closed :: proc(t: ^testing.T) {
	// Proton and Steam's launch options for it are the Linux route; a Mac sets up
	// Wine instead.
	when ODIN_OS != .Linux {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	fake.home = temp_folder(t)
	defer os.remove_all(fake.home)
	fake.root = join(fake.home, ".local", "share", "Steam")
	put_file(t, join(fake.root, "config", "config.vdf"), "\"InstallConfigStore\"\n{\n\t\"Software\"\n\t{\n\t}\n}\n")
	config := join(fake.root, "userdata", "1", "config", "localconfig.vdf")
	put_file(t, config, "\"UserLocalConfigStore\"\n{\n\t\"Software\"\n\t{\n\t\t\"Valve\"\n\t\t{\n\t\t\t\"Steam\"\n\t\t\t{\n\t\t\t\t\"apps\"\n\t\t\t\t{\n\t\t\t\t\t\"590830\"\n\t\t\t\t\t{\n\t\t\t\t\t\t\"LaunchOptions\"\t\t\"-dev\"\n\t\t\t\t\t}\n\t\t\t\t}\n\t\t\t}\n\t\t}\n\t}\n}\n")
	put_file(t, join(fake.home, ".profile"), "export DOTNET_ROOT=$HOME/.dotnet\n")
	// s&box runs from the library: Steam must not be closed under it.
	put_file(t, join(fake.root, "steamapps", "common", "sbox", "sbox.exe"), "")
	_ = os.make_directory_all(join(fake.root, "steamapps", "common", "sbox", "bin"))
	fake.running = {"/usr/bin/steam", join(fake.root, "steamapps", "common", "sbox", "sbox-dev.exe")}

	s := adapters.os_services()
	s.env.get = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {
		if key == "HOME" {
			return strings.clone(fake.home, allocator), true
		}
		return "", false
	}
	s.env.get_saved = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {return "", false}
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return join(fake.home, "config")}
	s.env.steam_roots = proc(allocator: runtime.Allocator) -> []string {return slice.clone([]string{fake.root}, allocator)}
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {return slice.clone(fake.running, allocator)}
	s.processes.environment = proc(names: []string, allocator: runtime.Allocator) -> ([]string, string) {return nil, ""}
	s.processes.start = proc(command: []string, working_directory: string, env: []string) -> string {
		panic("the setup started a program")
	}

	options := usecases.Setup_Options{route = .Steam}
	plan := usecases.setup_plan(s, options)
	steps := make([dynamic]domain.Setup_Step)
	for step in plan.steps {
		if step.kind == .Proton || step.kind == .Dotnet_Variables {
			testing.expect_value(t, step.check, domain.Setup_Check.Fail)
			append(&steps, step)
		}
	}
	plan.steps = steps[:]
	before := read_text(config)

	progress: usecases.Setup_Progress
	ok, error := usecases.setup_run(s, plan, options, {}, &progress)
	testing.expect(t, !ok)
	testing.expect(t, strings.contains(error, "s&box is running"))
	testing.expect_value(t, read_text(config), before)

	fake.running = nil
	progress = {}
	ok, error = usecases.setup_run(s, plan, options, {}, &progress)
	testing.expectf(t, ok, "setup failed: %s", error)
	options_text, _ := keyvalues.get_value(read_text(config), domain.launch_options_path(domain.STEAM_APP_ID))
	testing.expect_value(t, options_text, "env -u DOTNET_ROOT -u DOTNET_ROOT_X64 %command% -dev")
	editor_text, _ := keyvalues.get_value(read_text(config), domain.launch_options_path(domain.STEAM_EDITOR_APP_ID))
	testing.expect_value(t, editor_text, "env -u DOTNET_ROOT -u DOTNET_ROOT_X64 %command%")
	tool, _ := keyvalues.get_value(read_text(join(fake.root, "config", "config.vdf")), domain.compat_tool_path(domain.STEAM_EDITOR_APP_ID))
	testing.expect(t, domain.compat_tool_rating(tool) == .Works)

	again := usecases.setup_plan(s, options)
	for step in again.steps {
		if step.kind == .Proton || step.kind == .Dotnet_Variables {
			testing.expectf(t, step.check == .Pass, "%v: %s", step.kind, step.finding)
		}
	}
}

@(private = "file")
source_fake: struct {
	home:    string,
	steam:   string,
	running: []string,
}

// setup --source sets up the checkout of a source build toolgun finds (running,
// or given with --engine) rather than cloning a second copy; Steam's Windows
// build has no checkout.
@(test)
setup_from_source_uses_the_checkout_of_a_source_build_found :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source_fake.home = temp_folder(t)
	defer os.remove_all(source_fake.home)
	source_fake.steam = join(source_fake.home, ".local", "share", "Steam")
	windows := join(source_fake.steam, "steamapps", "common", "sbox")
	put_file(t, join(windows, "sbox.exe"), "")
	_ = os.make_directory_all(join(windows, "bin"))
	checkout := join(source_fake.home, "src", "sbox-public")
	put_file(t, join(checkout, "Setup.sh"), "")
	put_file(t, join(checkout, ".git", "HEAD"), "ref: refs/heads/master\n")
	put_file(t, join(checkout, "game", "sbox"), "")
	_ = os.make_directory_all(join(checkout, "game", "bin"))

	s := adapters.os_services()
	s.env.get = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {
		if key == "HOME" {
			return strings.clone(source_fake.home, allocator), true
		}
		return "", false
	}
	s.env.get_saved = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {return "", false}
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return join(source_fake.home, "config")}
	s.env.steam_roots = proc(allocator: runtime.Allocator) -> []string {return slice.clone([]string{source_fake.steam}, allocator)}
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {return slice.clone(source_fake.running, allocator)}

	testing.expect_value(t, usecases.known_checkout(s, ""), "")
	testing.expect_value(t, usecases.known_checkout(s, windows), "")
	testing.expect_value(t, usecases.known_checkout(s, join(checkout, "game")), checkout)
	source_fake.running = slice.clone([]string{join(checkout, "game", "sbox-dev")})
	testing.expect_value(t, usecases.known_checkout(s, ""), checkout)
}

@(test)
setup_and_project_open_use_the_selected_steam_client :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	first := join(root, "Steam")
	second := join(root, ".var", "app", "com.valvesoftware.Steam", "Steam")
	for client in ([]string{first, second}) {
		put_file(t, join(client, "steamapps", "common", "sbox", "sbox.exe"), "")
		for name in ([]string{"engine2.dll", "tier0.dll", "SDL3.dll", "sentry.dll", "steam_api64.dll"}) {
			put_file(t, join(client, "steamapps", "common", "sbox", "bin", "win64", name), "")
		}
	}
	s := adapters.os_services()
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return ""}
	s.env.steam_roots = proc(allocator: runtime.Allocator) -> []string {
		return slice.clone(selected_steam_clients, allocator)
	}
	selected_steam_clients = {first, second}
	defer selected_steam_clients = nil
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {return nil}
	engine := domain.Engine{path = join(second, "steamapps", "common", "sbox"), executable = "sbox.exe"}
	facts := usecases.setup_facts(s, {.Install_Editor}, {route = .Fix, engine = engine})
	testing.expect_value(t, facts.steam_root, second)
	path := join(root, "A Game", "game.sbproj")
	s.processes.start = proc(command: []string, working_directory: string, env: []string) -> string {
		panic("dry run started a process")
	}
	command, problem, ok := usecases.open_in_editor(s, engine, path, true)
	testing.expect(t, ok, problem)
	testing.expect(t, slice.equal(command, []string{"flatpak", "run", "com.valvesoftware.Steam", "-applaunch", domain.STEAM_EDITOR_APP_ID, "-project", domain.wine_path(path)}))
	s.processes.environment = proc(names: []string, allocator: runtime.Allocator) -> ([]string, string) {
		return slice.clone([]string{"DISPLAY=:1"}, allocator), "plasmashell"
	}
	s.processes.start = proc(command: []string, working_directory: string, env: []string) -> string {
		return slice.contains(command, "DISPLAY=:1") ? "" : "desktop environment missing"
	}
	shown: []string
	shown, problem, ok = usecases.open_in_editor(s, engine, path)
	testing.expect(t, ok, problem)
	testing.expect(t, slice.equal(shown, command))
	engine.path = join(second, "steamapps", "common", "backup")
	_, _, ok = usecases.open_in_editor(s, engine, path, true)
	testing.expect(t, !ok)
}

@(private = "file")
@(thread_local)
selected_steam_clients: []string

@(private = "file")
native_fake: struct {
	home:  string,
	steam: string,
}

// Steam's native Linux build is set up and checked as itself: Proton, the .NET
// variables, an SDK and DOTNET_ROOT are for the Windows build and source builds,
// and would only break it (doctor once told it to set DOTNET_ROOT).
@(test)
steam_native_build_gets_no_proton_or_dotnet_steps :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	native_fake.home = temp_folder(t)
	defer os.remove_all(native_fake.home)
	native_fake.steam = join(native_fake.home, ".local", "share", "Steam")
	put_file(t, join(native_fake.steam, "config", "config.vdf"), "\"InstallConfigStore\"\n{\n}\n")
	install := join(native_fake.steam, "steamapps", "common", "sbox")
	put_file(t, join(install, "sbox"), "")
	put_file(t, join(install, ".version"), "26.12.01\n46757503301\nbuild-pr\nDevulTj\n01/12/2026 22:17:07\n")
	_ = os.make_directory_all(join(install, "bin"))

	s := adapters.os_services()
	s.env.get = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {
		if key == "HOME" {
			return strings.clone(native_fake.home, allocator), true
		}
		return "", false
	}
	s.env.get_saved = proc(key: string, allocator: runtime.Allocator) -> (string, bool) {return "", false}
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return join(native_fake.home, "config")}
	s.env.steam_roots = proc(allocator: runtime.Allocator) -> []string {return slice.clone([]string{native_fake.steam}, allocator)}
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {return nil}
	s.processes.environment = proc(names: []string, allocator: runtime.Allocator) -> ([]string, string) {return nil, ""}
	s.processes.start = proc(command: []string, working_directory: string, env: []string) -> string {
		panic("the plan started a program")
	}

	lookup := usecases.find_engines(s, install, false, false)
	testing.expect_value(t, len(lookup.installs), 1)
	engine := lookup.installs[0]
	testing.expect_value(t, domain.engine_build(engine), domain.Engine_Build.Native_Steam)
	testing.expect_value(t, domain.engine_cli_path(engine), join(install, "bin", "managed", "sbox-cli.dll"))

	unwanted := domain.Setup_Kinds{.Proton, .Dotnet_Variables, .Dotnet_Sdk, .Dotnet_Root, .Native_Runs, .Install_Editor}
	for route in ([]domain.Setup_Route{.Steam, .Fix}) {
		plan := usecases.setup_plan(s, {route = route, engine = engine})
		testing.expect(t, len(plan.steps) > 0)
		for step in plan.steps {
			testing.expectf(t, step.kind not_in unwanted, "the %v plan for Steam's native build has %v", route, step.kind)
		}
	}
}
