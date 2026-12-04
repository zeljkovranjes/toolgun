package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun project info [PATH]
project_info_command :: proc(s: usecases.Services, args: []string) -> int {
	project, exit, ok := load_project_argument(s, args)
	if !ok {
		return exit
	}
	settings := domain.project_settings(project, context.temp_allocator)

	rows := make([dynamic][]string, context.temp_allocator)
	add :: proc(rows: ^[dynamic][]string, name, value: string) {
		if value != "" {
			append(rows, presenters.row(name, value))
		}
	}
	add(&rows, "ident", domain.full_ident(settings, context.temp_allocator))
	add(&rows, "type", settings.type)
	add(&rows, "file", project.path)
	add(&rows, "startup", settings.startup_scene)
	add(&rows, "parent", settings.parent_package)
	add(&rows, "references", strings.join(settings.package_references, ", ", context.temp_allocator))
	add(&rows, "summary", settings.summary)

	fmt.println(settings.title != "" ? settings.title : "(no title)")
	fmt.print(presenters.format_table(rows[:], "  "))
	return EXIT_OK
}

// toolgun project check [PATH]: fails when the project has an error.
project_check_command :: proc(s: usecases.Services, args: []string) -> int {
	project, exit, ok := load_project_argument(s, args)
	if !ok {
		return exit
	}
	findings := usecases.check_project(s, project, context.temp_allocator)
	if len(findings) == 0 {
		fmt.printfln("%s: no problems found", project.path)
		return EXIT_OK
	}

	errors := 0
	rows := make([dynamic][]string, context.temp_allocator)
	for severity in domain.Severity {
		for finding in findings {
			if finding.severity == severity {
				append(&rows, presenters.row(severity == .Error ? "error" : "warning", finding.message))
				errors += severity == .Error ? 1 : 0
			}
		}
	}
	fmt.println(project.path)
	fmt.print(presenters.format_table(rows[:], "  "))
	fmt.printfln("%s, %s", presenters.plural(errors, "error", "errors"), presenters.plural(len(findings) - errors, "warning", "warnings"))
	return errors > 0 ? EXIT_FAILURE : EXIT_OK
}

// toolgun project list [DIR]
project_list_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {}, 1)
	if !ok {
		return usage_error(error)
	}
	root := len(parsed.positional) > 0 ? parsed.positional[0] : "."
	if s.files.kind(root) != .Directory {
		return failure(fmt.tprintf("%s is not a folder", root))
	}

	listed := usecases.list_projects(s, root, nil, context.temp_allocator)
	if len(listed) == 0 {
		fmt.printfln("no projects in %s", root)
		return EXIT_OK
	}
	base := s.files.absolute_path(root, context.temp_allocator)
	rows := make([dynamic][]string, context.temp_allocator)
	for entry in listed {
		path, rel_error := filepath.rel(base, entry.path, context.temp_allocator)
		if rel_error != nil {
			path = entry.path
		}
		if entry.error != "" {
			append(&rows, presenters.row("?", "", path, entry.error))
			continue
		}
		settings := domain.project_settings(entry.project, context.temp_allocator)
		append(&rows, presenters.row(domain.full_ident(settings, context.temp_allocator), settings.type, path, settings.title))
	}
	fmt.print(presenters.format_table(rows[:]))
	return EXIT_OK
}

// toolgun project open [PATH] [--engine DIR] [--dry-run]: opens the project in
// the install's s&box editor and prints the command; --dry-run only prints it.
project_open_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, 1, {"dry-run"})
	if !ok {
		return usage_error(error)
	}
	path := len(parsed.positional) > 0 ? parsed.positional[0] : ""
	sbproj, find_error, found := usecases.find_project(s, path, context.temp_allocator)
	if !found {
		return failure(find_error)
	}
	engine, _, has_engine := resolve_engine(s, parsed.flags["engine"])
	if !has_engine {
		return EXIT_FAILURE
	}
	_, dry_run := parsed.flags["dry-run"]
	command, open_error, opened := usecases.open_in_editor(s, engine, sbproj, dry_run, context.temp_allocator)
	if command != nil {
		fmt.println(presenters.command_line(command))
	}
	if !opened {
		return failure(open_error)
	}
	return EXIT_OK
}

// toolgun project move PATH [--to DIR] [--dry-run] [--remove-old] [--yes]:
// moves a project to a fast local disk (DIR, ~/sbox-projects by default) and
// leaves a link at its old path; --remove-old removes the old copy, kept until
// then. Asks first, as it renames the project's folder.
project_move_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to"}, 1, {"dry-run", "remove-old", "yes"})
	if !ok {
		return usage_error(error)
	}
	_, dry_run := parsed.flags["dry-run"]
	_, remove_old := parsed.flags["remove-old"]
	_, yes := parsed.flags["yes"]
	options := usecases.Move_Options {
		path       = len(parsed.positional) > 0 ? parsed.positional[0] : "",
		to         = parsed.flags["to"] or_else "",
		remove_old = remove_old,
	}
	plan := usecases.move_plan(s, options, context.temp_allocator)
	if plan.moved ? plan.problem == "" : plan.destination != "" && plan.bytes > 0 {
		for line in usecases.move_plan_lines(plan, options, context.temp_allocator) {
			fmt.println(line)
		}
	}
	if plan.problem != "" {
		return failure(plan.problem)
	}
	switch {
	case dry_run:
		return EXIT_OK
	case !yes && !(os.is_tty(os.stdin) && os.is_tty(os.stderr)):
		return failure("not a terminal to ask in: run with --yes to go ahead")
	case !yes && !confirm("Go ahead?"):
		return EXIT_FAILURE
	}
	if moved, problem := usecases.move_run(s, plan, options, console_log(), nil); !moved {
		return failure(problem)
	}
	return EXIT_OK
}

// toolgun project templates [--engine DIR]
project_templates_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, 0)
	if !ok {
		return usage_error(error)
	}
	engine, _, found := resolve_engine(s, parsed.flags["engine"])
	if !found {
		return EXIT_FAILURE
	}
	templates := usecases.list_templates(s, engine.path, context.temp_allocator)
	if len(templates) == 0 {
		return failure(fmt.tprintf("no project templates in %s", domain.engine_templates_path(engine.path, context.temp_allocator)))
	}
	rows := make([dynamic][]string, context.temp_allocator)
	for t in templates {
		append(&rows, presenters.row(t.name, t.type, t.title, t.description))
	}
	fmt.print(presenters.format_table(rows[:]))
	return EXIT_OK
}

// toolgun project new TITLE [--template NAME] [--folder DIR] [--engine DIR]:
// prints the new .sbproj.
project_new_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"template", "folder", "engine"}, 1)
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("project new needs a title")
	}
	engine, _, found := resolve_engine(s, parsed.flags["engine"])
	if !found {
		return EXIT_FAILURE
	}

	title := parsed.positional[0]
	sbproj, template, create_error, created := usecases.create_project(s, engine.path, title, parsed.flags["template"], parsed.flags["folder"], context.temp_allocator)
	if !created {
		return failure(create_error)
	}
	fmt.println(sbproj)
	fmt.eprintfln("toolgun: created %s from the %s template", strings.trim_space(title), template.name)
	return EXIT_OK
}

// The project named by a command's only argument, or the exit status after
// reporting why there is none.
@(private = "file")
load_project_argument :: proc(s: usecases.Services, args: []string) -> (project: domain.Project, exit: int, ok: bool) {
	parsed, error, parsed_ok := parse_arguments(args, {}, 1)
	if !parsed_ok {
		return {}, usage_error(error), false
	}
	path := len(parsed.positional) > 0 ? parsed.positional[0] : ""
	sbproj, find_error, found := usecases.find_project(s, path, context.temp_allocator)
	if !found {
		return {}, failure(find_error), false
	}
	load_error: string
	project, load_error, ok = usecases.load_project(s, sbproj, context.temp_allocator)
	if !ok {
		return {}, failure(load_error), false
	}
	return project, EXIT_OK, true
}
