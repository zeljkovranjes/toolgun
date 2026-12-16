package usecases

import "core:fmt"
import "core:strings"

import "../domain"

// Opens a project in the install's s&box editor and puts it first among the
// recent projects. The command is returned so it can be shown; dry_run returns it
// without starting anything.
open_in_editor :: proc(s: Services, engine: domain.Engine, sbproj: string, dry_run := false, allocator := context.allocator) -> (command: []string, error: string, ok: bool) {
	context.allocator = allocator
	wine := toolgun_wine(s, context.temp_allocator)
	problem: string
	command, problem = domain.editor_command(engine, sbproj, ODIN_OS, wine)
	if problem != "" {
		return nil, strings.clone(problem), false
	}
	through_steam := command[0] == "steam"
	if through_steam {
		root := steam_root_for_engine(s, engine.path, context.temp_allocator)
		if root == "" {
			return nil, fmt.aprintf("no Steam client owns %s; start this Windows build through Proton yourself", engine.path), false
		}
		command = domain.steam_client_command(root, ODIN_OS, ..command[1:])
	} else if program := domain.editor_program(engine, context.temp_allocator); s.files.kind(program) != .File {
		return command, fmt.aprintf("%s has no %s", engine.path, program[len(engine.path) + 1:]), false
	}
	if dry_run {
		return command, "", true
	}
	// On a Mac the editor runs under toolgun's Wine, beside its Windows Steam.
	under_wine := ODIN_OS == .Darwin && domain.in_wine_prefix(wine, engine.path)
	if under_wine {
		if reason := wine_steam_ready(s, wine); reason != "" {
			return command, reason, false
		}
	}
	// The hook goes into the editor toolgun starts itself; a Steam launch gets it
	// from Steam's launch options.
	// Only return the user-facing command. A desktop session can contain
	// credentials and must not be printed to the terminal or copied by the GUI.
	launch := command
	env: []string
	if through_steam {
		// A Steam that is not running yet starts from this command, and would
		// keep toolgun's environment for every game after: the terminal's
		// variables (CI, XDG_CONFIG_HOME, DOTNET_ROOT) rather than the desktop's.
		desktop := domain.DESKTOP_PROGRAMS
		if session, name := s.processes.environment(desktop[:], context.temp_allocator); name != "" {
			launch = domain.with_environment(session, command, context.temp_allocator)
		}
	} else {
		env = hook_env(s, under_wine, context.temp_allocator)
	}
	if reason := s.processes.start(launch, engine.path, env); reason != "" {
		return command, fmt.aprintf("could not start %s: %s", command[0], reason), false
	}
	remember_project(s, sbproj)
	return command, "", true
}
