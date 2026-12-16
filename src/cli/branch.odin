package main

import "core:fmt"

import "../jsondoc"
import "../presenters"
import "../usecases"

// toolgun branch [--engine DIR] [--json]
// toolgun branch NAME [--engine DIR] [--restart-steam] [--dry-run]
branch_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, 1, {"json", "restart-steam", "dry-run"})
	if !ok {
		return usage_error(error)
	}
	_, want_json := parsed.flags["json"]
	_, restart_steam := parsed.flags["restart-steam"]
	_, dry_run := parsed.flags["dry-run"]
	if len(parsed.positional) == 0 && (restart_steam || dry_run) {
		return usage_error("--restart-steam and --dry-run require a branch name")
	}
	if len(parsed.positional) != 0 && want_json {
		return usage_error("--json is for listing branches, not switching")
	}
	explicit := parsed.flags["engine"] or_else ""

	lookup := usecases.find_engines(s, explicit, true, true, nil, context.temp_allocator)
	if len(lookup.installs) == 0 {
		fmt.eprintln("toolgun: no s&box install found")
		fmt.eprint(presenters.format_table(looked_rows(lookup.looked), "  "))
		return EXIT_FAILURE
	}
	targets := usecases.update_targets(s, lookup.installs[:1], context.temp_allocator)
	target := targets[0]

	// Switch to named branch.
	if len(parsed.positional) == 1 {
		branch := parsed.positional[0]
		if dry_run {
			plan, plan_err := usecases.switch_branch_plan(s, target, branch, ODIN_OS, context.temp_allocator)
			if plan_err != "" {
				return failure(plan_err)
			}
			fmt.printfln("%s: %s", target.engine.path, plan)
			return EXIT_OK
		}
		progress: usecases.Update_Progress
		if done, problem := usecases.switch_branch(s, target, branch, restart_steam, console_log(), &progress); !done {
			return failure(fmt.tprintf("%s: %s", target.engine.path, problem))
		}
		return EXIT_OK
	}

	// List branches and sbox-editor status.
	report := usecases.install_branches(s, target, false, context.temp_allocator)
	if want_json {
		fmt.println(jsondoc.to_string(presenters.branch_json(report), context.temp_allocator))
		return EXIT_OK
	}

	branch_val := report.current
	if branch_val == "" {
		branch_val = target.kind == .Copy ? "(none)" : "(detached)"
	}
	info_rows := [][]string {
		presenters.row("install", target.engine.path),
		presenters.row("kind", presenters.update_kind_text(target)),
		presenters.row("branch", branch_val),
		presenters.row("sbox-editor", fmt.tprintf("%s (%s)", presenters.editor_sync_label(report.editor_sync.state), report.editor_sync.summary)),
	}
	fmt.print(presenters.format_table(info_rows, ""))
	if len(report.branches) > 0 {
		fmt.println()
		fmt.print(presenters.format_table(presenters.branch_rows(report), "  "))
	}
	if report.note != "" {
		fmt.printfln("\nNote: %s", report.note)
	}
	return EXIT_OK
}
