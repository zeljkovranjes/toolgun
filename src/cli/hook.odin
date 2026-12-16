package main

import "core:fmt"
import "core:strings"

import "../presenters"
import "../usecases"

// toolgun hook [on|off] [--restart-steam]: toolgun's hook in s&box's programs,
// on, off, or how it stands. On puts toolgun's run in front of s&box's and the
// editor's launch options in Steam; Steam must be closed for that, which
// --restart-steam does.
hook_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, nil, 1, {"restart-steam"})
	if !ok {
		return usage_error(error)
	}
	_, restart := parsed.flags["restart-steam"]
	action := len(parsed.positional) > 0 ? parsed.positional[0] : "status"
	switch action {
	case "on", "off":
		if problem, done := usecases.hook_set(s, action == "on", restart, context.temp_allocator); !done {
			return failure(problem)
		}
	case "status":
		if restart {
			return usage_error("--restart-steam requires hook on or hook off")
		}
	case:
		return usage_error(fmt.tprintf("hook takes on, off or nothing, not '%s'", action))
	}

	status := usecases.hook_status(s, context.temp_allocator)
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, presenters.row("hook", status.enabled ? "on" : "off"))
	append(&rows, presenters.row("file", status.installed ? status.path : fmt.tprintf("%s (not there)", status.path)))
	for launch in status.launches {
		options := launch.options != "" ? launch.options : "(none)"
		append(&rows, presenters.row(presenters.hook_launch_name(launch), options))
	}
	fmt.print(presenters.format_table(rows[:], ""))
	if lines := strings.split_lines(strings.trim_space(status.log), context.temp_allocator); len(lines) > 0 && lines[0] != "" {
		fmt.println("\nLatest from the hook:")
		for line in lines[max(0, len(lines) - 8):] {
			fmt.println(" ", line)
		}
	}
	return EXIT_OK
}

// toolgun run -- COMMAND…: what Steam's launch options call when the hook is
// on. Runs the command with the hook and exits as it does.
run_command :: proc(s: usecases.Services, args: []string) -> int {
	command := args
	if len(command) > 0 && command[0] == "--" {
		command = command[1:]
	}
	if len(command) == 0 {
		return usage_error("run needs a command after --")
	}
	// Steam starts toolgun for the game: its console window would stay open
	// beside s&box for as long as it runs.
	detach_console()
	code, problem := usecases.hook_run(s, command)
	if problem != "" {
		return failure(fmt.tprintf("could not run %s: %s", command[0], problem))
	}
	return code
}
