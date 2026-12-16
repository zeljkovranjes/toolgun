package main

import "core:fmt"
import "core:strings"

import "../domain/importer"
import "../presenters"
import "../usecases"

// toolgun import godot SOURCE [--to PROJECT] ...: a Godot project (3 or 4)
// or an exported game (.pck, or an executable with its pack inside).
import_godot_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "kind", "search", "folder", "sort", "only", "size", "normal", "threads", "key"}, 1, {"json", "tris", "no-presets", "dry-run", "timing"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("import godot needs a SOURCE: a Godot project (its folder or project.godot), or a game's .pck or executable")
	}
	filter, options, threads, flag_error := import_flags(parsed)
	if flag_error != "" {
		return usage_error(flag_error)
	}
	_, timing := parsed.flags["timing"]
	_, json := parsed.flags["json"]

	src, open_error := usecases.godot_open(s, parsed.positional[0], {key = parsed.flags["key"]})
	defer usecases.godot_close(&src)
	if open_error != "" {
		return failure(open_error)
	}
	filter.folder = strings.trim_prefix(filter.folder, "res://")
	if _, tris := parsed.flags["tris"]; tris || filter.sort == .Triangles {
		candidates := importer.filter_assets(&src.catalog, filter, context.temp_allocator)
		if measure_error := usecases.godot_measure(s, &src, candidates); measure_error != "" {
			return failure(measure_error)
		}
	}
	shown := importer.filter_assets(&src.catalog, filter)
	to, importing := parsed.flags["to"]
	if !importing {
		if json {
			fmt.println(presenters.importer_json(&src.catalog, shown))
			return EXIT_OK
		}
		fmt.printfln("%s (%s)", src.path, src.catalog.kind)
		fmt.printfln("%s", presenters.importer_counts(&src.catalog))
		fmt.print(presenters.format_table(presenters.importer_rows(&src.catalog, shown)))
		if timing {
			for t in src.timings {
				fmt.printfln("timing %-22s %.2f s", t.stage, t.seconds)
			}
		}
		return EXIT_OK
	}
	ids, ids_error := import_ids(parsed, &src.catalog, filter, shown)
	if ids_error != "" {
		return failure(ids_error)
	}
	_, no_presets := parsed.flags["no-presets"]
	_, dry_run := parsed.flags["dry-run"]
	request := usecases.Godot_Import_Request {
		to      = to,
		assets  = ids,
		options = options,
		presets = !no_presets,
		threads = threads,
		dry_run = dry_run,
	}
	result, import_error := usecases.godot_import(s, &src, request)
	if import_error != "" {
		return failure(import_error)
	}
	fmt.print(presenters.format_table(presenters.godot_result_rows(&result)))
	if rows := presenters.godot_unsupported_rows(&result); len(rows) > 0 {
		fmt.println("Left out (no s&box counterpart):")
		fmt.print(presenters.format_table(rows, "  "))
	}
	for e in result.errors {
		fmt.eprintfln("toolgun: %s", e)
	}
	if timing {
		for t in src.timings {
			fmt.printfln("timing %-22s %.2f s", t.stage, t.seconds)
		}
		for t in result.timings {
			fmt.printfln("timing %-22s %.2f s", t.stage, t.seconds)
		}
		fmt.printfln("timing %-22s %.2f s", "import total", result.seconds)
	}
	if len(result.errors) > 0 {
		return EXIT_FAILURE
	}
	return EXIT_OK
}
