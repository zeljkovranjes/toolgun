package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun engine [--engine DIR] [--choose] [--use DIR]: the install toolgun uses.
// --choose lists every install again and asks which to use; --use saves a folder
// as the install after checking it is one.
engine_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine", "use"}, 0, {"choose"})
	if !ok {
		return usage_error(error)
	}
	_, choose := parsed.flags["choose"]
	_, use := parsed.flags["use"]
	_, explicit := parsed.flags["engine"]
	if choose && (use || explicit) || use && explicit {
		return usage_error("choose just one of --choose, --use or --engine")
	}
	engine: domain.Engine
	lookup: usecases.Engine_Lookup
	found: bool
	if use {
		folder := parsed.flags["use"]
		use_error: string
		engine, use_error, found = usecases.use_engine(s, folder, context.temp_allocator)
		if !found {
			return failure(use_error)
		}
		fmt.eprintfln("toolgun: saved %s; toolgun engine --choose picks another", engine.path)
	} else {
		engine, lookup, found = resolve_engine(s, parsed.flags["engine"], choose)
		if !found {
			return EXIT_FAILURE
		}
	}
	if len(lookup.looked) > 0 {
		fmt.eprintln("toolgun: passed over")
		fmt.eprint(presenters.format_table(looked_rows(lookup.looked), "  "))
	}

	executable := presenters.executable_text(engine)
	templates := usecases.list_templates(s, engine.path, context.temp_allocator)

	fmt.println(engine.path)
	fmt.print(
		presenters.format_table(
			{
				{"found through", domain.engine_source_name(engine.source)},
				{"version", presenters.version_text(engine)},
				{"executable", executable},
				{"sbox-cli", domain.engine_cli_path(engine, context.temp_allocator)},
				{"templates", fmt.tprint(len(templates))},
			},
			"  ",
		),
	)
	return EXIT_OK
}

// The install to use. A single install found is the one. With several, a
// terminal lists them and asks; the answer is saved, so later runs neither
// look nor ask again. Without a terminal the first is used. A search's only
// result is saved too, so the disk is searched once. With no install, prints
// every place looked (unless report_missing is off) and returns false.
resolve_engine :: proc(s: usecases.Services, explicit: string, choose := false, interactive := true, report_missing := true, persist := true) -> (engine: domain.Engine, lookup: usecases.Engine_Lookup, found: bool) {
	lookup = usecases.find_engines(s, explicit, !choose, true, nil, context.temp_allocator)
	installs := lookup.installs

	switch len(installs) {
	case 0:
		if report_missing {
			fmt.eprintln("toolgun: no s&box install found")
			fmt.eprint(presenters.format_table(looked_rows(lookup.looked), "  "))
			fmt.eprintfln("Install s&box from Steam, or name the folder holding sbox or sbox.exe with --engine or %s.", domain.ENGINE_VARIABLE)
			fmt.eprintln("toolgun setup sets s&box up for you; toolgun setup --dry-run shows how.")
		}
		return {}, lookup, false
	case 1:
		engine = installs[0]
		if persist && explicit == "" && (lookup.searched || choose) {
			remember(s, engine)
		}
		return engine, lookup, true
	}

	rows := make([dynamic][]string, context.temp_allocator)
	for install, i in installs {
		append(&rows, presenters.row(fmt.tprint(i + 1), install.path, domain.engine_source_name(install.source), presenters.version_text(install)))
	}
	fmt.eprintfln("toolgun: found %d s&box installs", len(installs))
	fmt.eprint(presenters.format_table(rows[:], "  "))

	if !interactive || !os.is_tty(os.stdin) || !os.is_tty(os.stderr) {
		fmt.eprintfln("toolgun: using 1; toolgun engine --choose picks another")
		return installs[0], lookup, true
	}
	choice, answered := ask_choice(len(installs))
	if !answered {
		return {}, lookup, false
	}
	engine = installs[choice - 1]
	if persist {
		remember(s, engine)
	}
	return engine, lookup, true
}

// Asks for a number from 1 to count until one is given; Enter takes 1.
@(private = "file")
ask_choice :: proc(count: int) -> (choice: int, ok: bool) {
	buffer: [256]u8
	for {
		fmt.eprintf("Use which install? [1-%d, Enter for 1]: ", count)
		n, err := os.read(os.stdin, buffer[:])
		if err != nil || n == 0 {
			fmt.eprintln()
			return 0, false
		}
		answer := strings.trim_space(string(buffer[:n]))
		if answer == "" {
			return 1, true
		}
		if value, parsed := strconv.parse_int(answer, 10); parsed && value >= 1 && value <= count {
			return value, true
		}
	}
}

@(private = "file")
remember :: proc(s: usecases.Services, engine: domain.Engine) {
	if usecases.save_engine(s, engine.path) {
		fmt.eprintfln("toolgun: saved %s; toolgun engine --choose picks another", engine.path)
	}
}

looked_rows :: proc(looked: []domain.Engine_Candidate) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	for candidate in looked {
		append(&rows, presenters.row(domain.engine_source_name(candidate.source), candidate.path, candidate.problem))
	}
	return rows[:]
}
