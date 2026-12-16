package usecases

import "base:runtime"
import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import "../domain"
import "../keyvalues"

// Where the hook lives once turned on: toolgun's settings folder, so Steam's
// launch options keep working when the toolgun build moves.
hook_path :: proc(s: Services, allocator := context.allocator) -> string {
	return join({s.env.config_directory(context.temp_allocator), "hook", domain.HOOK_FILE}, allocator)
}

// The hook built beside the running toolgun.
@(private = "file")
built_hook_path :: proc(s: Services, allocator := context.allocator) -> string {
	return join({filepath.dir(s.env.executable_path(context.temp_allocator)), domain.HOOK_FILE}, allocator)
}

// One app's launch options in one Steam user's localconfig.vdf.
Hook_Launch :: struct {
	config:     string,
	app_id:     string,
	options:    string,
	hooked:     bool,
	up_to_date: bool,
}

Hook_Status :: struct {
	// On or off, the hook in toolgun's folder, and whether it is there.
	enabled:       bool,
	path:          string,
	installed:     bool,
	// The launch options of s&box and its editor for each Steam user of each
	// Steam client that has s&box.
	launches:      []Hook_Launch,
	steam_running: bool,
	// The hook's log: what it did in the programs it was loaded into.
	log:           string,
}

hook_status :: proc(s: Services, allocator := context.allocator) -> (status: Hook_Status) {
	context.allocator = allocator
	status.enabled = hook_enabled(s)
	status.path = hook_path(s)
	status.installed = s.files.kind(status.path) == .File
	status.steam_running = steam_running(s)
	toolgun := domain.toolgun_cli_path(s.env.executable_path(context.temp_allocator), ODIN_OS, context.temp_allocator)
	launches: [dynamic]Hook_Launch
	for config in steam_user_configs(s, steam_roots_with_users(s)) {
		data, ok := s.files.read_file(config, context.temp_allocator)
		if !ok {
			continue
		}
		for app_id in domain.HOOK_APPS {
			options, _ := keyvalues.get_value(string(data), domain.launch_options_path(app_id, context.temp_allocator), context.temp_allocator)
			wanted := domain.hooked_launch_options(options, toolgun, context.temp_allocator)
			append(&launches, Hook_Launch{
				config     = config,
				app_id     = app_id,
				options    = strings.clone(options),
				hooked     = domain.launch_options_hooked(options),
				up_to_date = options == wanted,
			})
		}
	}
	status.launches = launches[:]
	// The end of the hook's log, where the latest launches are.
	log := join({filepath.dir(status.path), "hook.log"}, context.temp_allocator)
	if _, size, ok := s.files.read_from(log, -1, 0, context.temp_allocator); ok {
		data, _, _ := s.files.read_from(log, max(0, size - (1 << 16)), 1 << 16, context.temp_allocator)
		status.log = strings.clone(string(data))
	}
	return
}

// Turns the hook on or off: copies it into toolgun's folder, remembers the
// choice for the programs toolgun starts, and puts toolgun's run in front of
// s&box's and the editor's launch options in every Steam user's
// localconfig.vdf, or takes it out again (the hook file stays, unused). Steam
// rewrites that file when it exits, so it must not be running while it is
// changed; restart_steam closes it first and starts it again after.
hook_set :: proc(s: Services, on: bool, restart_steam: bool, allocator := context.allocator) -> (error: string, ok: bool) {
	context.allocator = allocator
	transform: Launch_Transform = on ? domain.hooked_launch_options : unhooked
	unhooked :: proc(options, toolgun: string, allocator: runtime.Allocator) -> string {
		return domain.unhooked_launch_options(options, allocator)
	}

	// Steam is closed only when a launch option has to change.
	roots := steam_roots_with_users(s)
	configs := steam_user_configs(s, roots)
	edits := launch_option_edits(s, configs, transform)
	for edit in edits {
		if edit.error != "" {
			return edit.error, false
		}
	}
	// A refused operation must not flip the saved choice or replace the DLL.
	restart := len(edits) > 0 && steam_running(s)
	if restart && !restart_steam {
		return "Steam is running and would undo the change when it exits: close Steam first, or pass --restart-steam", false
	}
	if restart {
		if on && !hook_built(s) {
			return fmt.aprintf("there is no %s beside toolgun: build it with ./build.sh hook", domain.HOOK_FILE), false
		}
		steam_close(s, roots) or_return
	}
	defer if restart {
		for root in roots {
			steam_start(s, root)
		}
	}
	if on {
		hook_install(s) or_return
	} else if !save_hook_enabled(s, false) {
		return "could not save the choice in toolgun's settings", false
	}
	if len(edits) == 0 {
		return "", true
	}
	// Read again: Steam wrote its files as it closed.
	problem := write_launch_options(s, configs, transform)
	return problem, problem == ""
}

// Copies the hook built beside toolgun into toolgun's folder and turns it on.
@(private)
hook_install :: proc(s: Services) -> (error: string, ok: bool) {
	built := built_hook_path(s, context.temp_allocator)
	data, found := s.files.read_file(built, context.temp_allocator)
	if !found {
		return fmt.aprintf("there is no %s beside toolgun (%s): build it with ./build.sh hook", domain.HOOK_FILE, built), false
	}
	target := hook_path(s, context.temp_allocator)
	if !s.files.make_directory(filepath.dir(target)) || !s.files.write_file(target, data) {
		return fmt.aprintf("could not write %s", target), false
	}
	if !save_hook_enabled(s, true) {
		return "could not save the choice in toolgun's settings", false
	}
	return "", true
}

// Whether the hook is built beside toolgun, so it can be turned on.
hook_built :: proc(s: Services) -> bool {
	return s.files.kind(built_hook_path(s, context.temp_allocator)) == .File
}

// Copies the hook DLL beside the running toolgun into toolgun's config folder
// whenever it is missing or changed. Returns true when the file was updated.
hook_sync_dll :: proc(s: Services) -> (updated: bool) {
	if s.env.executable_path == nil || s.env.config_directory == nil || s.files.kind == nil || s.files.read_file == nil || s.files.write_file == nil || s.files.make_directory == nil {
		return false
	}
	built := built_hook_path(s, context.temp_allocator)
	if s.files.kind(built) != .File {
		return false
	}
	src, ok := s.files.read_file(built, context.temp_allocator)
	if !ok {
		return false
	}
	target := hook_path(s, context.temp_allocator)
	if dst, dst_ok := s.files.read_file(target, context.temp_allocator); dst_ok && slice.equal(src, dst) {
		return false
	}
	if !s.files.make_directory(filepath.dir(target)) || !s.files.write_file(target, src) {
		return false
	}
	return true
}

// Automatically keeps project launches routed through this toolgun unless the
// user explicitly turned the hook off: refreshes the hook DLL beside toolgun,
// enables the hook if unset, and updates Steam's LaunchOptions when Steam is
// not running (Steam overwrites localconfig.vdf on exit).
ensure_project_routing :: proc(s: Services) -> (updated: bool) {
	if s.env.get != nil {
		if skip, ok := s.env.get("TOOLGUN_NO_DESKTOP", context.temp_allocator); ok && skip != "" && skip != "0" {
			return false
		}
	}
	if s.env.executable_path == nil || s.env.config_directory == nil || s.files.kind == nil || s.files.read_file == nil || s.files.write_file == nil {
		return false
	}
	enabled, explicit := hook_setting(s)
	if explicit && !enabled {
		return false
	}
	if hook_built(s) {
		if hook_sync_dll(s) {
			updated = true
		}
		if !explicit {
			_ = save_hook_enabled(s, true)
			updated = true
		}
	}
	if s.files.kind(hook_path(s, context.temp_allocator)) != .File {
		return updated
	}
	if s.processes.executables == nil || steam_running(s) {
		return updated
	}
	configs := steam_user_configs(s, steam_roots_with_users(s), context.temp_allocator)
	edits := launch_option_edits(s, configs, domain.hooked_launch_options)
	if len(edits) == 0 {
		return updated
	}
	for edit in edits {
		if edit.error != "" {
			return updated
		}
	}
	for edit in edits {
		if s.files.write_file(edit.config, transmute([]byte)edit.text) {
			updated = true
		}
	}
	return updated
}

// What launch options become, given toolgun's CLI for its run.
Launch_Transform :: #type proc(options, toolgun: string, allocator: runtime.Allocator) -> string

// A localconfig.vdf with its launch options changed, or why they cannot be.
@(private = "file")
Launch_Edit :: struct {
	config: string,
	text:   string,
	error:  string,
}

// The localconfig.vdf files whose launch options of HOOK_APPS differ from
// what transform makes of them.
@(private = "file")
launch_option_edits :: proc(s: Services, configs: []string, transform: Launch_Transform) -> []Launch_Edit {
	toolgun := domain.toolgun_cli_path(s.env.executable_path(context.temp_allocator), ODIN_OS, context.temp_allocator)
	edits: [dynamic]Launch_Edit
	for config in configs {
		data, read := s.files.read_file(config, context.temp_allocator)
		if !read {
			continue
		}
		text := string(data)
		changed := false
		for app_id in domain.HOOK_APPS {
			path := domain.launch_options_path(app_id, context.temp_allocator)
			options, _ := keyvalues.get_value(text, path, context.temp_allocator)
			wanted := transform(options, toolgun, context.temp_allocator)
			if wanted == options {
				continue
			}
			edited, set := keyvalues.set_value(text, path, wanted, context.temp_allocator)
			if !set {
				append(&edits, Launch_Edit{config = config, error = fmt.aprintf("could not set the launch options of app %s in %s", app_id, config)})
				break
			}
			text, changed = edited, true
		}
		if changed {
			append(&edits, Launch_Edit{config = config, text = text})
		}
	}
	return edits[:]
}

// Writes the launch options transform makes into each config. Steam must be
// closed. Returns why not, or "".
@(private)
write_launch_options :: proc(s: Services, configs: []string, transform: Launch_Transform) -> (error: string) {
	for edit in launch_option_edits(s, configs, transform) {
		if edit.error != "" {
			return edit.error
		}
		if !s.files.write_file(edit.config, transmute([]byte)edit.text) {
			return fmt.aprintf("could not write %s", edit.config)
		}
	}
	return ""
}

// Closes the Steam clients of roots, unless s&box runs (closing Steam would
// end it), and waits for them to exit.
@(private)
steam_close :: proc(s: Services, roots: []string) -> (error: string, ok: bool) {
	if sbox_running(s) {
		return "s&box is running, and Steam has to close for this: close s&box first", false
	}
	for root in roots {
		_ = s.processes.start(domain.steam_client_command(root, ODIN_OS, "-shutdown"), "", nil)
	}
	if !wait_for_steam_exit(s) {
		return "Steam did not close; close it and try again", false
	}
	return "", true
}

// Starts a Steam client with the desktop session's environment where it can be
// read (Linux), so a toolgun run from a terminal passes neither that shell's
// variables (CI, LC_ALL, DOTNET_ROOT) to games nor a display without its
// XAUTHORITY.
@(private)
steam_start :: proc(s: Services, root: string) -> (error: string) {
	command := domain.steam_client_command(root, ODIN_OS)
	desktop := domain.DESKTOP_PROGRAMS
	if session, name := s.processes.environment(desktop[:], context.temp_allocator); name != "" {
		command = domain.with_environment(session, command, context.temp_allocator)
	}
	return s.processes.start(command, "", nil)
}

// toolgun run -- COMMAND: what Steam's launch options call. Runs the game's
// command with the hook, when it is there; without it the command runs as it
// would have, so a missing hook never stops s&box.
hook_run :: proc(s: Services, command: []string) -> (exit_code: int, error: string) {
	path := hook_path(s, context.temp_allocator)
	enabled, explicit := hook_setting(s)
	// Turning the hook off deliberately leaves its DLL in place. A lingering
	// Steam launch option must not turn it back on.
	load_hook := enabled || !explicit && s.files.kind(path) == .File
	if load_hook {
		_ = hook_sync_dll(s)
		load_hook = s.files.kind(path) == .File
	}
	proton := domain.runs_under_proton(command)
	env := make([dynamic]string, context.temp_allocator)
	if load_hook {
		existing, _ := s.env.get(domain.HOOK_VARIABLE, context.temp_allocator)
		if proton && domain.is_host_path(existing) {
			existing = ""
		}
		append(&env, domain.hook_variable(path, existing, proton, ODIN_OS, context.temp_allocator))
	}
	if proton {
		for name in domain.PROTON_CLEARED_VARIABLES {
			if value, found := s.env.get(name, context.temp_allocator); found && domain.is_host_path(value) {
				append(&env, name)
			}
		}
	}
	if load_hook {
		domain.set_run_variable(&env, domain.RUN_GC_VARIABLE)
		domain.set_run_variable(&env, toolgun_variable(s, context.temp_allocator))
	}
	for entry in run_environment(s) {
		domain.set_run_variable(&env, entry)
	}
	return s.processes.exec(command, env[:])
}

// TOOLGUN_EXE=the toolgun command line beside this program (the CLI, or the GUI's
// toolgun), for the hook to run.
@(private = "file")
toolgun_variable :: proc(s: Services, allocator := context.allocator) -> string {
	toolgun := domain.toolgun_cli_path(s.env.executable_path(context.temp_allocator), ODIN_OS, context.temp_allocator)
	return strings.concatenate({domain.RUN_TOOLGUN_VARIABLE, "=", toolgun}, allocator)
}

// The variables of the environment file beside the hook, if there is one.
@(private = "file")
run_environment :: proc(s: Services) -> []string {
	path := join({s.env.config_directory(context.temp_allocator), "hook", domain.RUN_ENVIRONMENT_FILE}, context.temp_allocator)
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return nil
	}
	return domain.parse_run_environment(string(data), context.temp_allocator)
}

// The environment that loads the hook into a program toolgun starts itself
// (toolgun project open on a native install, or under toolgun's Wine on a Mac),
// or none when it is off. Under Wine the program sees the hook on drive Z:, and
// host .NET paths, which it cannot use, are taken out as under Proton.
hook_env :: proc(s: Services, wine := false, allocator := context.allocator) -> []string {
	if !hook_enabled(s) {
		return nil
	}
	_ = hook_sync_dll(s)
	path := hook_path(s, context.temp_allocator)
	if s.files.kind(path) != .File {
		return nil
	}
	env := make([dynamic]string, 0, 1 + len(domain.PROTON_CLEARED_VARIABLES), allocator)
	existing, _ := s.env.get(domain.HOOK_VARIABLE, context.temp_allocator)
	if wine && domain.is_host_path(existing) {
		existing = ""
	}
	append(&env, domain.hook_variable(path, existing, wine, ODIN_OS, allocator))
	if wine {
		for name in domain.PROTON_CLEARED_VARIABLES {
			if value, found := s.env.get(name, context.temp_allocator); found && domain.is_host_path(value) {
				append(&env, name)
			}
		}
	}
	// Not on a Mac under Wine: unmeasured there, and an 8 GB Mac is already short
	// of the memory server GC adds.
	if !wine {
		domain.set_run_variable(&env, domain.RUN_GC_VARIABLE)
	}
	domain.set_run_variable(&env, toolgun_variable(s, allocator))
	for entry in run_environment(s) {
		domain.set_run_variable(&env, strings.clone(entry, allocator))
	}
	return env[:]
}

// Whether s&box or its editor runs from a Steam install: restarting Steam would
// end them.
@(private = "file")
sbox_running :: proc(s: Services) -> bool {
	executables := s.processes.executables(context.temp_allocator)
	for install in steam_installs(s) {
		if len(domain.update_blockers(executables, install, context.temp_allocator)) > 0 {
			return true
		}
	}
	return false
}

// Each Steam user's localconfig.vdf of the Steam clients at roots.
@(private)
steam_user_configs :: proc(s: Services, roots: []string, allocator := context.allocator) -> []string {
	configs := make([dynamic]string, allocator)
	for root in roots {
		userdata := join({root, "userdata"}, context.temp_allocator)
		entries, ok := s.files.list_directory(userdata, context.temp_allocator)
		if !ok {
			continue
		}
		for entry in entries {
			config := join({userdata, entry.name, "config", "localconfig.vdf"})
			if entry.kind == .Directory && s.files.kind(config) == .File {
				append(&configs, config)
			}
		}
	}
	return configs[:]
}

// The Steam clients with s&box in one of their libraries, each once. Not the
// Steam in toolgun's Wine: it cannot run toolgun, and toolgun starts the editor
// there itself, hook included.
@(private = "file")
steam_roots_with_users :: proc(s: Services) -> []string {
	roots: [dynamic]string
	for install in steam_installs(s) {
		library := filepath.dir(filepath.dir(filepath.dir(install)))
		root, found := steam_root_of(s, library)
		if _, wine := domain.wine_of_steam_root(root, context.temp_allocator); !found || wine {
			continue
		}
		known := false
		for r in roots {
			known ||= s.files.same(r, root)
		}
		if !known {
			append(&roots, root)
		}
	}
	return roots[:]
}

// Whether a Steam client runs: steam (Linux), steam.exe (Windows) or steam_osx (macOS).
steam_running :: proc(s: Services) -> bool {
	for executable in s.processes.executables(context.temp_allocator) {
		switch strings.to_lower(filepath.base(executable), context.temp_allocator) {
		case "steam", "steam.exe", "steam_osx":
			return true
		}
	}
	return false
}

// Waits up to 30 s for Steam to exit after -shutdown.
@(private = "file")
wait_for_steam_exit :: proc(s: Services) -> bool {
	progress: Progress
	for _ in 0 ..< 60 {
		if !steam_running(s) {
			return true
		}
		_ = pause(&progress, 500 * time.Millisecond)
	}
	return !steam_running(s)
}
