package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../domain/importer"
import mat "../domain/material"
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
	filter := importer.Filter{}
	if v, has := parsed.flags["kind"]; has {
		kinds, known := presenters.parse_asset_kinds(v)
		if !known {
			return usage_error(fmt.tprintf("unknown kind in '%s': choose model, prefab, scene, material, texture, animation, audio or other", v))
		}
		filter.kinds = kinds
	}
	filter.search = parsed.flags["search"]
	filter.folder = strings.trim_suffix(strings.trim_prefix(parsed.flags["folder"], "/"), "/")
	if v, has := parsed.flags["sort"]; has {
		key, known := presenters.parse_sort_key(v)
		if !known {
			return usage_error(fmt.tprintf("unknown sort '%s': choose name, type, tris, size or path", v))
		}
		filter.sort = key
	}
	options: mat.Options
	if v, has := parsed.flags["size"]; has {
		size, known := presenters.parse_material_size(v)
		if !known {
			return usage_error(fmt.tprintf("unknown size '%s': choose original, 4k, 2k, 1k or 512", v))
		}
		options.size = size
	}
	if v, has := parsed.flags["normal"]; has {
		n, known := presenters.parse_material_normal(v)
		if !known {
			return usage_error(fmt.tprintf("unknown normal mode '%s': choose auto, opengl, directx, keep or flip", v))
		}
		options.normal = n
	}
	threads := 0
	if v, has := parsed.flags["threads"]; has {
		n, parsed_ok := strconv.parse_int(v)
		if !parsed_ok || n < 1 {
			return usage_error("--threads needs a number of 1 or more")
		}
		threads = n
	}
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
	ids := make([dynamic]string, context.temp_allocator)
	if only, has := parsed.flags["only"]; has {
		// Package paths are case-insensitive in Unreal: each id is taken as
		// the catalog spells it, and one the source does not have fails.
		for id in strings.split(only, ",", context.temp_allocator) {
			t := strings.trim_space(id)
			if t == "" {
				continue
			}
			found := ""
			for a in src.catalog.assets {
				if strings.equal_fold(a.id, t) {
					found = a.id
					break
				}
			}
			if found == "" {
				return failure(fmt.tprintf("--only: the source has no %s", t))
			}
			append(&ids, found)
		}
	} else if filter.kinds != {} || filter.search != "" || filter.folder != "" {
		for i in shown {
			append(&ids, src.catalog.assets[i].id)
		}
		if len(ids) == 0 {
			return failure("nothing matches the filter")
		}
	}
	_, dry_run := parsed.flags["dry-run"]
	request := usecases.Unreal_Import_Request {
		to      = to,
		assets  = ids[:],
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
