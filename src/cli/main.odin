// The toolgun command line: wires the use cases to the operating system and
// prints what they return.
package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"

import "../adapters"
import "../usecases"

EXIT_OK :: 0
EXIT_FAILURE :: 1
EXIT_USAGE :: 2

USAGE :: `toolgun, a toolkit for s&box developers

Usage:
  toolgun doctor [--engine DIR] [--offline] [--json]
  toolgun engine [--engine DIR]
  toolgun project info [PATH]
  toolgun project check [PATH]
  toolgun project list [DIR]
  toolgun project templates [--engine DIR]
  toolgun project new TITLE [--template NAME] [--folder DIR] [--engine DIR]

PATH is a .sbproj file or a folder in a project; the working directory when left out.
The s&box install is the folder given with --engine, else FACEPUNCH_ENGINE, else
s&box in a Steam library.
`

main :: proc() {
	// A command runs once and exits, so everything it allocates goes in one arena
	// that the exit frees.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) == nil {
		context.allocator = virtual.arena_allocator(&arena)
	}
	os.exit(run(adapters.os_services(), os.args[1:]))
}

run :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		fmt.eprint(USAGE)
		return EXIT_USAGE
	}
	switch args[0] {
	case "help", "-h", "--help":
		fmt.print(USAGE)
		return EXIT_OK
	case "doctor":
		return doctor_command(s, args[1:])
	case "engine":
		return engine_command(s, args[1:])
	case "project":
		if len(args) < 2 {
			return usage_error("project needs a command: info, check, list, templates or new")
		}
		switch args[1] {
		case "info":
			return project_info_command(s, args[2:])
		case "check":
			return project_check_command(s, args[2:])
		case "list":
			return project_list_command(s, args[2:])
		case "templates":
			return project_templates_command(s, args[2:])
		case "new":
			return project_new_command(s, args[2:])
		}
		return usage_error(fmt.tprintf("unknown project command '%s'", args[1]))
	}
	return usage_error(fmt.tprintf("unknown command '%s'", args[0]))
}

usage_error :: proc(message: string) -> int {
	fmt.eprintfln("toolgun: %s\n", message)
	fmt.eprint(USAGE)
	return EXIT_USAGE
}

failure :: proc(message: string) -> int {
	fmt.eprintfln("toolgun: %s", message)
	return EXIT_FAILURE
}

// A command's arguments: positionals in order and --name flags.
Arguments :: struct {
	positional: [dynamic]string,
	flags:      map[string]string,
}

// Splits arguments, accepting the flags in allowed and at most max_positional
// positionals. Flags take a value, as --name value or --name=value; switches
// take none.
parse_arguments :: proc(args: []string, allowed: []string, max_positional: int, switches: []string = nil) -> (parsed: Arguments, error: string, ok: bool) {
	parsed.positional.allocator = context.temp_allocator
	parsed.flags.allocator = context.temp_allocator
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !strings.has_prefix(arg, "--") {
			append(&parsed.positional, arg)
			continue
		}
		name, separator, value := strings.partition(arg[2:], "=")
		is_switch, is_allowed := false, false
		for a in switches {
			is_switch ||= a == name
		}
		for a in allowed {
			is_allowed ||= a == name
		}
		if !is_switch && !is_allowed {
			return parsed, fmt.tprintf("unknown option --%s", name), false
		}
		if is_allowed && separator == "" {
			if i + 1 >= len(args) {
				return parsed, fmt.tprintf("--%s needs a value", name), false
			}
			i += 1
			value = args[i]
		}
		parsed.flags[name] = value
	}
	if len(parsed.positional) > max_positional {
		return parsed, fmt.tprintf("unexpected argument '%s'", parsed.positional[max_positional]), false
	}
	return parsed, "", true
}

// A table row that outlives the call making it.
row :: proc(cells: ..string) -> []string {
	return slice.clone(cells, context.temp_allocator)
}

// Lines of rows with each column but the last padded to its widest cell.
format_table :: proc(rows: [][]string, indent := "") -> string {
	widths: [8]int
	for row in rows {
		for cell, i in row[:len(row) - 1] {
			widths[i] = max(widths[i], strings.rune_count(cell))
		}
	}
	out := strings.builder_make(context.temp_allocator)
	for row in rows {
		line := strings.builder_make(context.temp_allocator)
		strings.write_string(&line, indent)
		for cell, i in row {
			strings.write_string(&line, cell)
			if i < len(row) - 1 {
				for _ in 0 ..< widths[i] - strings.rune_count(cell) + 2 {
					strings.write_byte(&line, ' ')
				}
			}
		}
		strings.write_string(&out, strings.trim_right_space(strings.to_string(line)))
		strings.write_byte(&out, '\n')
	}
	return strings.to_string(out)
}

plural :: proc(count: int, one, many: string) -> string {
	return fmt.tprintf("%d %s", count, count == 1 ? one : many)
}
