// The report is built from object literals; they allocate on the temporary allocator.
#+feature dynamic-literals
package presenters

import "core:fmt"
import "core:strings"
import "core:time"

import "../domain"
import "../jsondoc"

VERSION :: "0.1.0"

// A titled block of label and value rows of the doctor report.
Section :: struct {
	title: string,
	rows:  [][]string,
}

// The report's sections in the order toolgun doctor prints them. Sections with
// nothing to show are left out.
report_sections :: proc(report: domain.Report) -> []Section {
	context.allocator = context.temp_allocator
	sections: [dynamic]Section

	system := report.system
	rows: [dynamic][]string
	append(&rows, row("os", system.os))
	append(&rows, row("kernel", system.kernel))
	append(&rows, row("arch", system.arch))
	append(&rows, row("cpu", fmt.tprintf("%s, %d cores, %d threads", system.cpu, system.cores, system.threads)))
	append(&rows, row("ram", system.ram_free > 0 ? fmt.tprintf("%s, %s free", format_bytes(system.ram), format_bytes(system.ram_free)) : format_bytes(system.ram)))
	for gpu in system.gpus {
		append(&rows, row("gpu", gpu))
	}
	append(&sections, Section{"System", rows[:]})

	rows = nil
	if engine, found := report.engine.?; found {
		append(&rows, row("install", engine.path))
		append(&rows, row("found through", domain.engine_source_name(engine.source)))
		append(&rows, row("executable", executable_text(engine)))
	}
	if version, ok := report.version.?; ok {
		append(&rows, row("version", fmt.tprintf("%s, build %s from %s by %s", version.version, version.build, version.branch, version.builder)))
		append(&rows, row("released", version.built))
	}
	if checkout, ok := report.checkout.?; ok {
		append(&rows, row("checkout", fmt.tprintf("%s at %s in %s", checkout.branch != "" ? checkout.branch : "detached", short_commit(checkout.commit), checkout.path)))
	}
	if app, ok := report.steam.?; ok {
		append(&rows, row("steam", fmt.tprintf("build %s on %s, %s", app.build_id, app.branch, format_bytes(app.size_on_disk))))
		append(&rows, row("updated", format_unix(app.last_updated)))
	}
	if report.built != 0 {
		append(&rows, row("engine built", format_unix(report.built)))
	}
	if len(rows) > 0 {
		append(&sections, Section{"s&box", rows[:]})
	}

	if upstream, ok := report.upstream.?; ok {
		rows = nil
		if len(upstream.releases) > 0 {
			append(&rows, row("release", upstream.releases[0]))
		}
		if upstream.master_commit != "" {
			append(&rows, row(domain.UPSTREAM_BRANCH, fmt.tprintf("%s, %s", short_commit(upstream.master_commit), format_iso(upstream.master_date))))
			append(&rows, row("", upstream.master_subject))
		}
		append(&sections, Section{"Upstream, " + domain.UPSTREAM_REPOSITORY, rows[:]})
	}
	return sections[:]
}

// What toolgun doctor prints.
report_text :: proc(report: domain.Report, problems: []domain.Problem) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "toolgun %s, Odin %s\n", VERSION, ODIN_VERSION)
	for section in report_sections(report) {
		fmt.sbprintln(&b, section.title)
		strings.write_string(&b, format_table(section.rows, "  "))
		strings.write_byte(&b, '\n')
	}
	if len(problems) == 0 {
		strings.write_string(&b, "No problems found.\n")
		return strings.to_string(b)
	}
	strings.write_string(&b, "Problems\n")
	for problem in problems {
		fmt.sbprintfln(&b, "  %s", problem.message)
	}
	return strings.to_string(b)
}

// What toolgun doctor --json prints.
report_json :: proc(report: domain.Report, problems: []domain.Problem) -> jsondoc.Object {
	context.allocator = context.temp_allocator
	text :: proc(s: string) -> jsondoc.Value {return s}
	number :: proc(n: i64) -> jsondoc.Value {return jsondoc.Number(fmt.tprint(n))}
	strings_value :: proc(list: []string) -> jsondoc.Value {
		array := make(jsondoc.Array, 0, len(list))
		for s in list {
			append(&array, s)
		}
		return array
	}

	system := report.system
	root := jsondoc.Object{{"toolgun", text(VERSION)}, {"odin", text(ODIN_VERSION)}}
	append(
		&root,
		jsondoc.Member {
			"system",
			jsondoc.Object {
				{"os", text(system.os)},
				{"os_release", text(system.os_release)},
				{"kernel", text(system.kernel)},
				{"arch", text(system.arch)},
				{"cpu", text(system.cpu)},
				{"cores", number(i64(system.cores))},
				{"threads", number(i64(system.threads))},
				{"ram", number(system.ram)},
				{"ram_free", number(system.ram_free)},
				{"gpus", strings_value(system.gpus)},
			},
		},
	)

	sbox: jsondoc.Value
	if engine, found := report.engine.?; found {
		object := jsondoc.Object {
			{"path", text(engine.path)},
			{"found_through", text(domain.engine_source_name(engine.source))},
			{"executable", text(engine.executable)},
			{"engine_built", number(report.built)},
		}
		if version, ok := report.version.?; ok {
			append(&object, jsondoc.Member{"version", jsondoc.Object{{"version", text(version.version)}, {"release", text(domain.release_of(version.version))}, {"build", text(version.build)}, {"branch", text(version.branch)}, {"builder", text(version.builder)}, {"built", text(version.built)}}})
		}
		if app, ok := report.steam.?; ok {
			append(&object, jsondoc.Member{"steam", jsondoc.Object{{"build", text(app.build_id)}, {"target_build", text(app.target_build_id)}, {"branch", text(app.branch)}, {"last_updated", number(app.last_updated)}, {"size_on_disk", number(app.size_on_disk)}}})
		}
		if checkout, ok := report.checkout.?; ok {
			append(&object, jsondoc.Member{"checkout", jsondoc.Object{{"path", text(checkout.path)}, {"branch", text(checkout.branch)}, {"commit", text(checkout.commit)}}})
		}
		sbox = object
	}
	append(&root, jsondoc.Member{"sbox", sbox})

	upstream_value: jsondoc.Value
	if upstream, ok := report.upstream.?; ok {
		object := jsondoc.Object {
			{"repository", text(domain.UPSTREAM_REPOSITORY)},
			{"latest_release", text(len(upstream.releases) > 0 ? upstream.releases[0] : "")},
			{"master", jsondoc.Object{{"commit", text(upstream.master_commit)}, {"date", text(upstream.master_date)}, {"subject", text(upstream.master_subject)}}},
		}
		if behind, has_behind := upstream.behind_by.?; has_behind {
			append(&object, jsondoc.Member{"behind_by", number(i64(behind))})
		}
		upstream_value = object
	}
	append(&root, jsondoc.Member{"upstream", upstream_value})
	append(&root, jsondoc.Member{"upstream_error", text(report.upstream_error)})

	problem_values := make(jsondoc.Array, 0, len(problems))
	for problem in problems {
		append(&problem_values, jsondoc.Object{{"kind", text(fmt.tprint(problem.kind))}, {"severity", text(severity_word(problem.severity))}, {"message", text(problem.message)}, {"hint", text(problem.hint)}})
	}
	append(&root, jsondoc.Member{"problems", problem_values})
	return root
}

// The word for a severity, as project check prints it.
severity_word :: proc(severity: domain.Severity) -> string {
	return severity == .Error ? "error" : "warning"
}

executable_text :: proc(engine: domain.Engine) -> string {
	return fmt.tprintf("%s (%s)", engine.executable, domain.engine_build_name(domain.engine_build(engine)))
}

version_text :: proc(engine: domain.Engine) -> string {
	return engine.version != "" ? engine.version : "source build"
}

short_commit :: proc(commit: string) -> string {
	return commit[:min(len(commit), 7)]
}

// Whether the install is up to date, in a few words; empty when that is not
// known. update_rows has the details.
update_text :: proc(status: domain.Update_Status) -> string {
	if status.steam_pending {
		return "Update ready"
	}
	switch status.state {
	case .Unknown:
	case .Up_To_Date:
		return "Up to date"
	case .Behind:
		return status.commits ? "Behind master" : "Update available"
	case .Not_Released:
		return "Not a public release"
	}
	return ""
}

// The install against upstream in full: label and value rows.
update_rows :: proc(report: domain.Report, status: domain.Update_Status) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	if engine, ok := report.engine.?; ok {
		append(&rows, row("installed", fmt.tprintf("%s, %s", version_text(engine), domain.engine_source_name(engine.source))))
	}
	if status.latest != "" {
		if status.commits {
			append(&rows, row("master", short_commit(status.latest)))
		} else {
			append(&rows, row("latest", status.latest))
		}
	}
	switch status.state {
	case .Unknown, .Up_To_Date:
	case .Behind:
		append(&rows, row("behind", status.commits ? plural(status.behind, "commit", "commits") : plural(status.behind, "release", "releases")))
	case .Not_Released:
		append(&rows, row("release", fmt.tprintf("not one of %s's", domain.UPSTREAM_REPOSITORY)))
	}
	if app, ok := report.steam.?; ok && status.steam_pending {
		append(&rows, row("steam", fmt.tprintf("build %s ready to install over %s", app.target_build_id, app.build_id)))
	}
	return rows[:]
}

format_unix :: proc(seconds: i64) -> string {
	if seconds == 0 {
		return "unknown"
	}
	t := time.unix(seconds, 0)
	year, month, day := time.date(t)
	hour, minute, _ := time.clock(t)
	return fmt.tprintf("%04d-%02d-%02d %02d:%02d UTC", year, int(month), day, hour, minute)
}

// 2026-11-27T00:57:47Z as 2026-11-27 00:57 UTC.
format_iso :: proc(date: string) -> string {
	if len(date) < 16 {
		return date
	}
	return strings.concatenate({date[:10], " ", date[11:16], " UTC"}, context.temp_allocator)
}

format_bytes :: proc(bytes: i64) -> string {
	return fmt.tprintf("%.1f GiB", f64(bytes) / (1 << 30))
}
