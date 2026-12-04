package main

import "core:fmt"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"

// toolgun doctor [--engine DIR] [--offline] [--json] [--fix [--no-hook] [--dry-run] [--yes]]:
// the machine, the s&box install, how it compares to upstream, and what needs
// attention. --fix puts right what the setup checks found, as toolgun setup
// does; with --dry-run it prints how.
doctor_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, 0, {"offline", "json", "fix", "no-hook", "dry-run", "yes"})
	if !ok {
		return usage_error(error)
	}
	_, offline := parsed.flags["offline"]
	_, as_json := parsed.flags["json"]
	_, fix := parsed.flags["fix"]
	_, no_hook := parsed.flags["no-hook"]
	_, dry_run := parsed.flags["dry-run"]
	_, yes := parsed.flags["yes"]
	if dry_run && !fix {
		return usage_error("--dry-run goes with --fix")
	}
	engine, lookup, found := resolve_engine(s, parsed.flags["engine"], interactive = !as_json, report_missing = false)
	if fix {
		options := usecases.Setup_Options{route = found ? .Fix : .Steam, hook = !no_hook, engine = found ? engine : nil}
		return run_setup(s, options, dry_run, yes)
	}
	report := usecases.doctor(s, found ? engine : nil, lookup.looked, offline, context.temp_allocator)
	problems := domain.report_problems(report, context.temp_allocator)

	if as_json {
		fmt.println(jsondoc.to_string(presenters.report_json(report, problems), context.temp_allocator))
		return EXIT_OK
	}
	fmt.print(presenters.report_text(report, problems))
	switch {
	case !found:
		fmt.println("\ntoolgun setup sets s&box up for you; toolgun setup --dry-run shows how.")
	case len(report.setup) > 0:
		fmt.println("\ntoolgun doctor --fix puts the setup right; toolgun setup --dry-run shows how.")
	}
	return EXIT_OK
}
