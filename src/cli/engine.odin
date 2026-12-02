package main

import "core:fmt"

import "../domain"
import "../usecases"

// toolgun engine: the install toolgun uses, and the places passed over to find it.
engine_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, 0)
	if !ok {
		return usage_error(error)
	}
	engine, passed_over, found := find_engine_or_report(s, parsed.flags["engine"])
	if !found {
		return EXIT_FAILURE
	}
	if len(passed_over) > 0 {
		fmt.eprintln("toolgun: passed over")
		fmt.eprint(format_table(passed_over, "  "))
	}

	executable := engine.executable
	if domain.is_windows_build(engine) {
		executable = fmt.tprintf("%s (the Windows build)", executable)
	}
	templates := usecases.list_templates(s, engine.path, context.temp_allocator)

	fmt.println(engine.path)
	fmt.print(
		format_table(
			{
				{"found through", domain.engine_source_name(engine.source)},
				{"executable", executable},
				{"sbox-cli", domain.engine_cli_path(engine, context.temp_allocator)},
				{"templates", fmt.tprint(len(templates))},
			},
			"  ",
		),
	)
	return EXIT_OK
}

// The install the use case finds, and rows for the places it passed over. When
// there is none, prints every place it looked and returns false.
find_engine_or_report :: proc(s: usecases.Services, explicit: string) -> (engine: domain.Engine, passed_over: [][]string, found: bool) {
	looked: []domain.Engine_Candidate
	engine, looked, found = usecases.find_engine(s, explicit, context.temp_allocator)

	rows := make([dynamic][]string, context.temp_allocator)
	for candidate in looked {
		if candidate.problem != "" {
			append(&rows, row(domain.engine_source_name(candidate.source), candidate.path, candidate.problem))
		}
	}

	if !found {
		fmt.eprintln("toolgun: no s&box install found")
		if len(rows) == 0 {
			fmt.eprintfln("  %s is not set and no Steam library has s&box", domain.ENGINE_VARIABLE)
		}
		fmt.eprint(format_table(rows[:], "  "))
		fmt.eprintfln("Install s&box from Steam, or name the folder holding sbox or sbox.exe with --engine or %s.", domain.ENGINE_VARIABLE)
		return engine, rows[:], false
	}
	return engine, rows[:], true
}
