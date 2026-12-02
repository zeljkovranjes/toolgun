package usecases

import "core:fmt"
import "core:strings"

import "../domain"

// Opens a project in the install's s&box editor and puts it first among the
// recent projects. The command is returned so it can be shown; dry_run returns it
// without starting anything.
open_in_editor :: proc(s: Services, engine: domain.Engine, sbproj: string, dry_run := false, allocator := context.allocator) -> (command: []string, error: string, ok: bool) {
	context.allocator = allocator
	problem: string
	command, problem = domain.editor_command(engine, sbproj, ODIN_OS == .Windows)
	if problem != "" {
		return nil, strings.clone(problem), false
	}
	if command[0] != "steam" && s.files.kind(command[0]) != .File {
		return command, fmt.aprintf("%s has no %s", engine.path, command[0][len(engine.path) + 1:]), false
	}
	if dry_run {
		return command, "", true
	}
	// The hook goes into the editor toolgun starts itself; a Steam launch gets it
	// from Steam's launch options.
	if reason := s.processes.start(command, engine.path, hook_env(s, context.temp_allocator)); reason != "" {
		return command, fmt.aprintf("could not start %s: %s", command[0], reason), false
	}
	remember_project(s, sbproj)
	return command, "", true
}
