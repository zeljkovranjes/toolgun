package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun update [--engine DIR] [--branch NAME] [--editor] [--restart-steam]
// [--all] [--dry-run]: brings s&box and sbox-editor up to date, or switches
// branch and syncs sbox-editor to match.
update_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine", "branch"}, 0, {"all", "dry-run", "editor", "restart-steam"})
	if !ok {
		return usage_error(error)
	}
	_, all := parsed.flags["all"]
	_, dry_run := parsed.flags["dry-run"]
	_, editor_only := parsed.flags["editor"]
	_, restart_steam := parsed.flags["restart-steam"]
	explicit := parsed.flags["engine"] or_else ""
	branch := parsed.flags["branch"] or_else ""
	if branch != "" && editor_only {
		return usage_error("--branch already syncs the editor; omit --editor to switch branches")
	}
	if all && explicit != "" {
		return usage_error("choose either --engine or --all")
	}
	// Every install, so copies and checkouts beside the one in use can be chosen;
	// with --engine only that one. A lookup that finds none says where it looked.
	installs: []domain.Engine
	if explicit == "" {
		installs = usecases.every_engine(s, context.temp_allocator)
	}
	if len(installs) == 0 {
		lookup := usecases.find_engines(s, explicit, true, true, nil, context.temp_allocator)
		if len(lookup.installs) == 0 {
			fmt.eprintln("toolgun: no s&box install found")
			fmt.eprint(presenters.format_table(looked_rows(lookup.looked), "  "))
			return EXIT_FAILURE
		}
		installs = lookup.installs
	}
	targets := usecases.update_targets(s, installs, context.temp_allocator)

	chosen := targets[:1]
	if len(targets) > 1 {
		fmt.eprintfln("toolgun: found %d s&box installs", len(targets))
		fmt.eprint(presenters.format_table(presenters.update_target_rows(targets), "  "))
		switch {
		case all:
		case os.is_tty(os.stdin) && os.is_tty(os.stderr):
			picks, answered := ask_choices(len(targets))
			if !answered {
				return EXIT_FAILURE
			}
			all = len(picks) == 0
			if !all {
				list := make([dynamic]usecases.Update_Target, context.temp_allocator)
				for pick in picks {
					append(&list, targets[pick - 1])
				}
				chosen = list[:]
			}
		case:
			fmt.eprintln("toolgun: updating 1; --all updates every one")
		}
	}

	if all {
		list := make([dynamic]usecases.Update_Target, context.temp_allocator)
		for target in targets {
			if target.kind != .Copy {
				append(&list, target)
			}
		}
		chosen = list[:]
	}
	if len(chosen) == 0 {
		return failure("no Steam install or git checkout to update")
	}
	if dry_run {
		failed := false
		for target in chosen {
			switch {
			case branch != "":
				plan, plan_err := usecases.switch_branch_plan(s, target, branch, ODIN_OS, context.temp_allocator)
				if plan_err != "" {
					fmt.eprintfln("toolgun: %s: %s", target.engine.path, plan_err)
					failed = true
				} else {
					fmt.printfln("%s: %s", target.engine.path, plan)
				}
			case editor_only || target.kind == .Steam && target.pending && !domain.steam_update_pending(target.app) && !domain.steam_update_pending(target.editor_app):
				plan, plan_err := usecases.sync_editor_plan(s, target, ODIN_OS, context.temp_allocator)
				if plan_err != "" {
					fmt.eprintfln("toolgun: %s: %s", target.engine.path, plan_err)
					failed = true
				} else {
					fmt.printfln("%s: %s", target.engine.path, plan)
				}
			case:
				fmt.printfln("%s: %s", target.engine.path, presenters.update_plan_text(target, ODIN_OS))
				failed ||= target.kind == .Copy
			}
		}
		return failed ? EXIT_FAILURE : EXIT_OK
	}

	log := console_log()
	failed := false
	for target in chosen {
		progress: usecases.Update_Progress
		done: bool
		problem: string
		switch {
		case branch != "":
			done, problem = usecases.switch_branch(s, target, branch, restart_steam, log, &progress)
		case editor_only:
			done, problem = usecases.sync_editor(s, target, restart_steam, log, &progress)
		case:
			done, problem = usecases.update_install_options(s, target, restart_steam, log, &progress)
		}
		if !done {
			fmt.eprintfln("toolgun: %s: %s", target.engine.path, problem)
			failed = true
		}
	}
	return failed ? EXIT_FAILURE : EXIT_OK
}

// Prints each line a long command says, stamped with the local time as the
// GUI's console does.
console_log :: proc() -> usecases.Line_Handler {
	region, _ := timezone.region_load("local", context.temp_allocator)
	return usecases.Line_Handler {
		procedure = proc(data: rawptr, line: string) {
			fmt.printfln("%s  %s", clock(time.now(), (^datetime.TZ_Region)(data)), line)
		},
		data = region,
	}
}

// The local time of day, as the console of the GUI shows it.
@(private = "file")
clock :: proc(t: time.Time, region: ^datetime.TZ_Region) -> string {
	moment, _ := time.time_to_datetime(t)
	if region != nil {
		moment = timezone.datetime_to_tz(moment, region)
	}
	return fmt.tprintf("%02d:%02d:%02d", moment.hour, moment.minute, moment.second)
}

// Asks which installs to update: numbers apart by commas or spaces, "a" for
// all (returned as no picks); Enter takes 1.
@(private = "file")
ask_choices :: proc(count: int) -> (picks: []int, ok: bool) {
	buffer: [256]u8
	ask: for {
		fmt.eprintf("Update which installs? [1-%d, a for all, Enter for 1]: ", count)
		n, err := os.read(os.stdin, buffer[:])
		if err != nil || n == 0 {
			fmt.eprintln()
			return nil, false
		}
		answer := strings.trim_space(string(buffer[:n]))
		list := make([dynamic]int, context.temp_allocator)
		switch answer {
		case "":
			append(&list, 1)
		case "a", "all":
			return nil, true
		case:
			for part in strings.fields(strings.join(strings.split(answer, ",", context.temp_allocator), " ", context.temp_allocator), context.temp_allocator) {
				value, parsed := strconv.parse_int(part, 10)
				if !parsed || value < 1 || value > count {
					continue ask
				}
				if !slice.contains(list[:], value) {
					append(&list, value)
				}
			}
		}
		if len(list) > 0 {
			return list[:], true
		}
	}
}
