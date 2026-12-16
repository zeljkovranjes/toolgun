package main

import "core:fmt"
import "core:os"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun setup [--source] [--folder DIR] [--no-hook] [--dry-run] [--yes]:
// sets s&box up when no install is found (through Steam, or from source with
// --source), or puts right what keeps the install found from running.
setup_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"folder", "engine"}, 0, {"source", "no-hook", "dry-run", "yes"})
	if !ok {
		return usage_error(error)
	}
	_, source := parsed.flags["source"]
	_, no_hook := parsed.flags["no-hook"]
	_, dry_run := parsed.flags["dry-run"]
	_, yes := parsed.flags["yes"]
	options := usecases.Setup_Options {
		route  = .Steam,
		hook   = !no_hook,
		folder = parsed.flags["folder"] or_else "",
	}
	explicit := parsed.flags["engine"] or_else ""
	if source {
		if ODIN_OS != .Linux {
			return failure("--source requires Linux")
		}
		if options.folder != "" && explicit != "" {
			return usage_error("--source takes either --folder or --engine, not both")
		}
		options.route = .Source
		if options.folder == "" {
			options.folder = usecases.known_checkout(s, explicit, context.temp_allocator)
			if explicit != "" && options.folder == "" {
				return failure(fmt.tprintf("%s is not a source build in an sbox-public checkout", explicit))
			}
		}
	} else {
		if options.folder != "" {
			return usage_error("--folder requires --source")
		}
		// An install found is fixed rather than set up again. No disk search: a
		// first run should not wait on one.
		lookup := usecases.find_engines(s, explicit, true, false, nil, context.temp_allocator)
		if len(lookup.installs) > 0 {
			options.route = .Fix
			options.engine = lookup.installs[0]
		} else if explicit != "" {
			return failure(fmt.tprintf("%s %s", explicit, lookup.looked[0].problem))
		}
	}
	return run_setup(s, options, dry_run, yes)
}

// Prints the plan, and unless dry_run carries it out after asking (yes skips
// the question; without a terminal it is needed).
run_setup :: proc(s: usecases.Services, options: usecases.Setup_Options, dry_run: bool, yes: bool) -> int {
	plan := usecases.setup_plan(s, options, context.temp_allocator)
	fmt.print(presenters.setup_plan_text(plan))
	switch {
	case dry_run:
		return EXIT_OK
	case !domain.setup_needed(plan):
		return EXIT_OK
	case !yes && !(os.is_tty(os.stdin) && os.is_tty(os.stderr)):
		return failure("not a terminal to ask in: run with --yes to go ahead")
	case !yes && !confirm("Go ahead?"):
		return EXIT_FAILURE
	}
	progress: usecases.Setup_Progress
	if done, problem := usecases.setup_run(s, plan, options, console_log(), &progress); !done {
		return failure(problem)
	}
	return EXIT_OK
}

// Asks a yes-or-no question; Enter is yes.
@(private)
confirm :: proc(question: string) -> bool {
	buffer: [64]u8
	for {
		fmt.eprintf("%s [Y/n]: ", question)
		n, err := os.read(os.stdin, buffer[:])
		if err != nil || n == 0 {
			fmt.eprintln()
			return false
		}
		switch strings.to_lower(strings.trim_space(string(buffer[:n])), context.temp_allocator) {
		case "", "y", "yes":
			return true
		case "n", "no":
			return false
		}
	}
}
