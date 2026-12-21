package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import ac "../domain/assetcheck"
import "../jsondoc"
import "../presenters"
import "../usecases"

// The project could not be read at all (asset check's own exit code, apart
// from finding problems).
EXIT_CHECK_FAILED :: 3

// toolgun check MODEL.vmdl --contract FILE.json [--engine DIR] [--json] [--all] [--fail-on LEVEL]
// toolgun check [PATH] [--only KINDS] [--compile] [--compile-all]
// [--fix KINDS|all] [--dry-run] [--yes] [--undo] [--quarantine-shared] [--json] [--all]
// [--fail-on error|warning|info|never] [--no-cache] [--threads N]
// [--engine DIR]: finds missing, unused, broken, stale and wasteful assets
// in a project, and fixes them.
check_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"only", "fix", "fail-on", "threads", "engine", "contract"}, 1, {"compile", "compile-all", "dry-run", "yes", "undo", "json", "all", "no-cache", "quarantine-shared"})
	if !ok {
		return usage_error(error)
	}
	path := len(parsed.positional) > 0 ? parsed.positional[0] : ""
	contract := parsed.flags["contract"]
	if contract != "" {
		if !strings.equal_fold(filepath.ext(path), ".vmdl") {
			return usage_error("check --contract needs a .vmdl model path")
		}
		for flag, _ in parsed.flags {
			switch flag {
			case "contract", "json", "all", "engine", "fail-on":
			case:
				return usage_error(fmt.tprintf("check --contract cannot be combined with --%s", flag))
			}
		}
	}
	if _, undo := parsed.flags["undo"]; undo {
		if len(parsed.flags) != 1 {
			return usage_error("check --undo takes only a project path, not scan, fix or dry-run options")
		}
		result, undo_error := usecases.asset_check_undo(s, path)
		if undo_error != "" {
			return failure(undo_error)
		}
		fmt.printfln("Undid %s: %d %s put back.", result.journal, result.restored, result.restored == 1 ? "change" : "changes")
		for e in result.errors {
			fmt.eprintfln("toolgun: %s", e)
		}
		return len(result.errors) > 0 ? EXIT_FAILURE : EXIT_OK
	}
	kinds :: proc(text, flag: string) -> (set: bit_set[ac.Kind], all: bool, error: string) {
		for word in strings.split(text, ",", context.temp_allocator) {
			w := strings.trim_space(word)
			if w == "all" {
				all = true
				continue
			}
			kind, known := ac.kind_from_name(w)
			if !known {
				names := make([dynamic]string, context.temp_allocator)
				for info, k in ac.KINDS {
					if k < .Contract_Parameter {
						append(&names, info.name)
					}
				}
				return {}, false, fmt.tprintf("--%s: unknown kind '%s': choose all or %s", flag, w, strings.join(names[:], ", ", context.temp_allocator))
			}
			set += {kind}
		}
		return
	}
	_, dry_run := parsed.flags["dry-run"]
	if dry_run && ("compile" in parsed.flags || "compile-all" in parsed.flags) {
		return usage_error("check --dry-run cannot compile assets")
	}
	request: usecases.Asset_Check_Request
	request.path = path
	request.contract = contract
	request.engine = engine_for(s, parsed)
	if text, has := parsed.flags["only"]; has {
		only, _, kind_error := kinds(text, "only")
		if kind_error != "" {
			return usage_error(kind_error)
		}
		request.options.only = only
	}
	_, compile := parsed.flags["compile"]
	_, compile_all := parsed.flags["compile-all"]
	request.compile = compile_all ? .All : compile ? .Changed : .Off
	_, request.no_cache = parsed.flags["no-cache"]
	request.no_cache ||= dry_run
	_, request.options.quarantine_shared = parsed.flags["quarantine-shared"]
	if text, has := parsed.flags["threads"]; has {
		n, number_ok := strconv.parse_int(text)
		if !number_ok || n < 1 || n > 256 {
			return usage_error("--threads takes a number from 1 to 256")
		}
		request.threads = n
	}
	fail_on := ac.Severity.Error
	never := false
	if text, has := parsed.flags["fail-on"]; has {
		switch text {
		case "error":
			fail_on = .Error
		case "warning":
			fail_on = .Warning
		case "info":
			fail_on = .Info
		case "never":
			never = true
		case:
			return usage_error("--fail-on takes error, warning, info or never")
		}
	}
	_, as_json := parsed.flags["json"]
	_, every := parsed.flags["all"]

	report, check_error := usecases.asset_check(s, request)
	defer usecases.asset_check_free(&report)
	if check_error != "" {
		if as_json && contract != "" {
			root := make(jsondoc.Object, context.temp_allocator)
			jsondoc.set(&root, "model", path)
			jsondoc.set(&root, "contract", contract)
			jsondoc.set(&root, "error", check_error)
			fmt.println(jsondoc.to_string(root, context.temp_allocator))
		} else {
			fmt.eprintfln("toolgun: %s", check_error)
		}
		return EXIT_CHECK_FAILED
	}

	if text, has := parsed.flags["fix"]; has {
		fix, fix_all, kind_error := kinds(text, "fix")
		if kind_error != "" {
			return usage_error(kind_error)
		}
		chosen := make([dynamic]int, context.temp_allocator)
		for f, i in report.findings {
			if f.fix.kind != .None && (fix_all || f.kind in fix) {
				append(&chosen, i)
			}
		}
		if len(chosen) == 0 {
			fmt.println(presenters.asset_check_summary(report.findings))
			fmt.println("Nothing to fix: no finding of those kinds has a fix.")
			return exit_for(report.findings, fail_on, never)
		}
		plan := usecases.asset_fix_plan(&report, chosen[:], context.temp_allocator)
		_, yes := parsed.flags["yes"]
		fmt.printfln("%s %d %s:", dry_run ? "Would make" : "Makes", len(plan), len(plan) == 1 ? "change" : "changes")
		for line in plan {
			fmt.printfln("  %s", line)
		}
		switch {
		case dry_run:
			return EXIT_OK
		case !yes && !(os.is_tty(os.stdin) && os.is_tty(os.stderr)):
			return failure("not a terminal to ask in: run with --yes to go ahead")
		case !yes && !confirm("Go ahead?"):
			return EXIT_OK
		}
		result, fix_error := usecases.asset_check_fix(s, &report, {findings = chosen[:], engine = request.engine, threads = request.threads})
		if fix_error != "" {
			return failure(fix_error)
		}
		for d in result.done {
			fmt.printfln("done: %s", d)
		}
		for e in result.errors {
			fmt.eprintfln("toolgun: %s", e)
		}
		fmt.printfln("Journal: %s (toolgun check %s --undo puts it back)", result.journal, path != "" ? path : ".")
		fmt.println()
		// The project as it is now.
		after, after_error := usecases.asset_check(s, {path = request.path, engine = request.engine, options = request.options, threads = request.threads})
		defer usecases.asset_check_free(&after)
		if after_error != "" {
			fmt.eprintfln("toolgun: %s", after_error)
			return EXIT_CHECK_FAILED
		}
		print_report(&after, as_json, every)
		return exit_for(after.findings, fail_on, never)
	}
	print_report(&report, as_json, every)
	return exit_for(report.findings, fail_on, never)
}

@(private = "file")
print_report :: proc(report: ^usecases.Asset_Check_Report, as_json, every: bool) {
	if as_json {
		fmt.println(presenters.asset_check_json(report))
		return
	}
	fmt.print(presenters.asset_check_text(report, every ? 0 : 20))
}

// 0 when nothing is at least as serious as fail_on, 1 otherwise.
@(private = "file")
exit_for :: proc(findings: []ac.Finding, fail_on: ac.Severity, never: bool) -> int {
	if never {
		return EXIT_OK
	}
	for f in findings {
		if f.severity <= fail_on {
			return EXIT_FAILURE
		}
	}
	return EXIT_OK
}
