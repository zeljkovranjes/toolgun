package main

import "core:fmt"
import "core:strings"

import "../domain/importer"
import "../presenters"
import "../usecases"

// toolgun import unreal SOURCE [--to PROJECT] ...: the Unreal importer.
@(private = "file")
UNREAL_FLAGS := []string{"to", "kind", "search", "folder", "sort", "only", "size", "normal", "threads", "engine", "engine-dir", "aes", "mappings"}

import_unreal_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, UNREAL_FLAGS, 1, {"json", "dry-run", "timing"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("import unreal needs a SOURCE: an Unreal project or a folder of its content, or a cooked game's folder, .pak or .utoc")
	}
	filter, options, threads, flag_error := import_flags(parsed)
	if flag_error != "" {
		return usage_error(flag_error)
	}
	filter.folder = strings.trim_prefix(filter.folder, "/")
	open := usecases.Unreal_Open_Options {
		engine     = parsed.flags["engine"],
		engine_dir = parsed.flags["engine-dir"],
		mappings   = parsed.flags["mappings"],
	}
	if v, has := parsed.flags["aes"]; has {
		open.keys = strings.split(v, ",", context.temp_allocator)
	}
	_, timing := parsed.flags["timing"]
	_, json := parsed.flags["json"]

	log := usecases.Line_Handler {
		procedure = proc(data: rawptr, line: string) {
			fmt.eprintfln("  %s", line)
		},
	}
	src, open_error := usecases.unreal_open(s, parsed.positional[0], open, log)
	if open_error != "" {
		return failure(open_error)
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
		for n in src.catalog.notes {
			fmt.printfln("note: %s", n)
		}
		fmt.print(presenters.format_table(presenters.importer_rows(&src.catalog, shown)))
		if timing {
			for t in src.timings {
				fmt.printfln("timing %-22s %.2f s", t.stage, t.seconds)
			}
		}
		return EXIT_OK
	}
	ids, ids_error := import_ids(parsed, &src.catalog, filter, shown, unreal = true)
	if ids_error != "" {
		return failure(ids_error)
	}
	_, dry_run := parsed.flags["dry-run"]
	request := usecases.Unreal_Import_Request {
		to      = to,
		assets  = ids,
		options = options,
		threads = threads,
		dry_run = dry_run,
	}
	result, import_error := usecases.unreal_import(s, &src, request, log)
	if import_error != "" {
		return failure(import_error)
	}
	fmt.print(presenters.format_table(presenters.unreal_result_rows(&result)))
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
