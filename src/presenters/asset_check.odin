package presenters

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time/datetime"
import "core:time/timezone"

import ac "../domain/assetcheck"
import "../jsondoc"
import "../usecases"

// What `toolgun check` was asked, for the line a window shows and copies.
Asset_Check_Command :: struct {
	project: string,
	contract: string,
	engine:  string,
	only:    bit_set[ac.Kind],
	compile: usecases.Asset_Check_Compile,
	fix:     bit_set[ac.Kind],
	fix_all: bool,
	yes:     bool,
	quarantine_shared: bool,
}

asset_check_command :: proc(c: Asset_Check_Command) -> string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "check", c.project != "" ? c.project : ".")
	if c.contract != "" {
		append(&args, "--contract", c.contract)
	}
	if c.only != {} {
		append(&args, "--only", kinds_text(c.only))
	}
	switch c.compile {
	case .Off:
	case .Changed:
		append(&args, "--compile")
	case .All:
		append(&args, "--compile-all")
	}
	if c.fix_all {
		append(&args, "--fix", "all")
	} else if c.fix != {} {
		append(&args, "--fix", kinds_text(c.fix))
	}
	if c.quarantine_shared {
		append(&args, "--quarantine-shared")
	}
	if c.yes {
		append(&args, "--yes")
	}
	if c.engine != "" {
		append(&args, "--engine", c.engine)
	}
	return toolgun_command(..args[:])
}

@(private = "file")
kinds_text :: proc(kinds: bit_set[ac.Kind]) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for k in ac.Kind {
		if k in kinds {
			append(&names, ac.KINDS[k].name)
		}
	}
	return strings.join(names[:], ",", context.temp_allocator)
}

// "2 errors, 5 warnings, 31 info" or "No problems found".
asset_check_summary :: proc(findings: []ac.Finding) -> string {
	counts: [ac.Severity]int
	for f in findings {
		counts[f.severity] += 1
	}
	if len(findings) == 0 {
		return "No problems found"
	}
	return fmt.tprintf("%s, %s, %d info", plural(counts[.Error], "error", "errors"), plural(counts[.Warning], "warning", "warnings"), counts[.Info])
}

// What fixes do to files, over the list of them: "3 files change, 2 files go to
// .toolgun/asset-check."
asset_fix_files_text :: proc(n: usecases.Asset_Fix_Files) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	if n.changed > 0 {
		append(&parts, fmt.tprintf("%s", plural(n.changed, "file changes", "files change")))
	}
	if n.compiled > 0 {
		append(&parts, fmt.tprintf("%s compiled", plural(n.compiled, "file is", "files are")))
	}
	if n.away > 0 {
		append(&parts, fmt.tprintf("%s put away in the project's .toolgun/asset-check", plural(n.away, "file is", "files are")))
	}
	return fmt.tprintf("%s.", strings.join(parts[:], ", ", context.temp_allocator))
}

// Asks before a fix run from before is undone, by its time: the folder of the
// run is called by that in UTC (20270102-130346).
asset_fix_question :: proc(run: string, region: ^datetime.TZ_Region, changes: int) -> string {
	@(static, rodata) MONTHS := [12]string{"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"}
	when_ := run
	part :: proc(s: string, from, to: int) -> int {
		n, ok := strconv.parse_int(s[from:to], 10)
		return ok ? n : 0
	}
	if len(run) >= 15 {
		at, problem := datetime.components_to_datetime(part(run, 0, 4), part(run, 4, 6), part(run, 6, 8), part(run, 9, 11), part(run, 11, 13), part(run, 13, 15))
		if problem == .None {
			if region != nil {
				at = timezone.datetime_to_tz(at, region)
			}
			when_ = fmt.tprintf("%d %s %d, %02d:%02d", at.day, MONTHS[at.month - 1], at.year, at.hour, at.minute)
		}
	}
	return fmt.tprintf("Undo the fix of %s? It is from before this window was opened, and made %s to files.", when_, plural(changes, "change", "changes"))
}

// One finding as the CLI prints it: severity, file and line, reason.
asset_finding_line :: proc(f: ac.Finding) -> string {
	place := f.file
	if f.line > 0 {
		place = fmt.tprintf("%s:%d", f.file, f.line)
	}
	return fmt.tprintf("%-7s  %s  %s", ac.SEVERITY_NAMES[f.severity], place, f.reason)
}

// The report as text: the summary, then each kind's findings under its
// title, errors first. A kind with more than limit findings shows limit
// and a count of the rest (0: all).
asset_check_text :: proc(report: ^usecases.Asset_Check_Report, limit := 20, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	b := strings.builder_make()
	if report.contract != "" {
		fmt.sbprintfln(&b, "model    %s", report.model)
		fmt.sbprintfln(&b, "contract %s", report.contract)
	} else {
		fmt.sbprintfln(&b, "project  %s", report.sbproj)
	}
	fmt.sbprintfln(&b, "files    %d (%s), %d read, %d from the cache, in %.2f s", report.files, ac.size_text(report.bytes), report.read, report.cached, report.seconds)
	if report.compiler != "" {
		fmt.sbprintfln(&b, "compiled %d with %s in %.1f s", report.compiled, report.compiler, report.compile_seconds)
	}
	if shared := report.index != nil ? report.index.shared : ""; shared != "" {
		if report.quarantine_shared {
			fmt.sbprintfln(&b, "note: %s; the quarantine is on as asked, so check that what it moves is no one else's", shared)
		} else {
			fmt.sbprintfln(&b, "note: no quarantine: %s, so a file it does not use itself may be theirs (--quarantine-shared offers it anyway)", shared)
		}
	}
	for n in report.notes {
		fmt.sbprintfln(&b, "note: %s", n)
	}
	fmt.sbprintln(&b)
	fmt.sbprintln(&b, asset_check_summary(report.findings))
	order := kind_order(report.findings)
	for kind in order {
		shown := 0
		total := 0
		for f in report.findings {
			total += f.kind == kind ? 1 : 0
		}
		fmt.sbprintfln(&b, "\n%s (%d)", ac.KINDS[kind].title, total)
		for f in report.findings {
			if f.kind != kind {
				continue
			}
			if limit > 0 && shown >= limit {
				continue
			}
			shown += 1
			fmt.sbprintfln(&b, "  %s", asset_finding_line(f))
			if f.fix.kind != .None {
				fmt.sbprintfln(&b, "           fix: %s", f.fix.description)
			} else if len(f.candidates) > 1 {
				fmt.sbprintfln(&b, "           also: %s", strings.join(f.candidates[1:min(len(f.candidates), 4)], ", "))
			}
		}
		if total > shown {
			fmt.sbprintfln(&b, "  … and %d more (--all lists them)", total - shown)
		}
	}
	return strings.to_string(b)
}

// The kinds present, in severity order, each once.
kind_order :: proc(findings: []ac.Finding) -> []ac.Kind {
	out := make([dynamic]ac.Kind, context.temp_allocator)
	for severity in ([3]ac.Severity{.Error, .Warning, .Info}) {
		for kind in ac.Kind {
			for f in findings {
				if f.kind == kind && f.severity == severity {
					found := false
					for k in out {
						found ||= k == kind
					}
					if !found {
						append(&out, kind)
					}
					break
				}
			}
		}
	}
	return out[:]
}

asset_check_json :: proc(report: ^usecases.Asset_Check_Report, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	num :: proc(v: f64) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.6g", v))
	}
	root := make(jsondoc.Object)
	if report.contract != "" {
		jsondoc.set(&root, "model", report.model)
		jsondoc.set(&root, "contract", report.contract)
	} else {
		jsondoc.set(&root, "project", report.sbproj)
	}
	jsondoc.set(&root, "files", num(f64(report.files)))
	jsondoc.set(&root, "bytes", num(f64(report.bytes)))
	jsondoc.set(&root, "read", num(f64(report.read)))
	jsondoc.set(&root, "cached", num(f64(report.cached)))
	jsondoc.set(&root, "seconds", num(report.seconds))
	if report.compiler != "" {
		jsondoc.set(&root, "compiler", report.compiler)
		jsondoc.set(&root, "compiled", num(f64(report.compiled)))
	}
	counts := make(jsondoc.Object)
	tally: [ac.Severity]int
	for f in report.findings {
		tally[f.severity] += 1
	}
	jsondoc.set(&counts, "error", num(f64(tally[.Error])))
	jsondoc.set(&counts, "warning", num(f64(tally[.Warning])))
	jsondoc.set(&counts, "info", num(f64(tally[.Info])))
	jsondoc.set(&root, "counts", counts)
	list := make(jsondoc.Array)
	for f in report.findings {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "kind", ac.KINDS[f.kind].name)
		jsondoc.set(&o, "severity", ac.SEVERITY_NAMES[f.severity])
		jsondoc.set(&o, "file", f.file)
		if f.line > 0 {
			jsondoc.set(&o, "line", num(f64(f.line)))
		}
		jsondoc.set(&o, "reason", f.reason)
		if f.ref != "" {
			jsondoc.set(&o, "reference", f.ref)
		}
		if len(f.candidates) > 0 {
			c := make(jsondoc.Array)
			for x in f.candidates {
				append(&c, x)
			}
			jsondoc.set(&o, "candidates", c)
		}
		if f.bytes > 0 {
			jsondoc.set(&o, "bytes", num(f64(f.bytes)))
		}
		if f.fix.kind != .None {
			jsondoc.set(&o, "fix", f.fix.description)
		}
		append(&list, o)
	}
	jsondoc.set(&root, "findings", list)
	notes := make(jsondoc.Array)
	for n in report.notes {
		append(&notes, n)
	}
	jsondoc.set(&root, "notes", notes)
	if report.index != nil && report.index.shared != "" {
		jsondoc.set(&root, "shared", report.index.shared)
	}
	return jsondoc.to_string(root)
}
