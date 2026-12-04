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
	if program := domain.editor_program(engine, context.temp_allocator); command[0] != "steam" && s.files.kind(program) != .File {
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
	env := hook_env(s, under_wine, context.temp_allocator)
	if command[0] == "steam" {
		// A Steam that is not running yet starts from this command, and would
		// keep toolgun's environment for every game after: the terminal's
		// variables (CI, XDG_CONFIG_HOME, DOTNET_ROOT) rather than the desktop's.
		desktop := domain.DESKTOP_PROGRAMS
		if session, name := s.processes.environment(desktop[:], context.temp_allocator); name != "" {
			command = domain.with_environment(session, command)
		}
		env = nil
	}
	if reason := s.processes.start(command, engine.path, env); reason != "" {
		return command, fmt.aprintf("could not start %s: %s", command[0], reason), false
	}
	remember_project(s, sbproj)
	return command, "", true
}
