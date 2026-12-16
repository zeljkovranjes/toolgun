package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../domain/importer"
import mat "../domain/material"
import "../presenters"
import "../usecases"

// toolgun import unity|unreal|godot SOURCE [--to PROJECT] ...: the importers.
// Without --to they list what the source holds; with it, import.
import_command :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		return usage_error("import needs a source kind: unity, unreal or godot")
	}
	switch args[0] {
	case "unity":
		return import_unity_command(s, args[1:])
	case "unreal":
		return import_unreal_command(s, args[1:])
	case "godot":
		return import_godot_command(s, args[1:])
	}
	return usage_error(fmt.tprintf("unknown importer '%s': choose unity, unreal or godot", args[0]))
}

// The browser's filter and the import's options, the same for every importer.
import_flags :: proc(parsed: Arguments) -> (filter: importer.Filter, options: mat.Options, threads: int, error: string) {
	if v, has := parsed.flags["kind"]; has {
		kinds, known := presenters.parse_asset_kinds(v)
		if !known {
			return filter, options, threads, fmt.tprintf("unknown kind in '%s': choose model, prefab, scene, material, texture, animation, audio or other", v)
		}
		filter.kinds = kinds
	}
	filter.search = parsed.flags["search"]
	filter.folder = strings.trim_suffix(parsed.flags["folder"], "/")
	if v, has := parsed.flags["sort"]; has {
		key, known := presenters.parse_sort_key(v)
		if !known {
			return filter, options, threads, fmt.tprintf("unknown sort '%s': choose name, type, tris, size or path", v)
		}
		filter.sort = key
	}
	if v, has := parsed.flags["size"]; has {
		size, known := presenters.parse_material_size(v)
		if !known {
			return filter, options, threads, fmt.tprintf("unknown size '%s': choose original, 4k, 2k, 1k or 512", v)
		}
		options.size = size
	}
	if v, has := parsed.flags["normal"]; has {
		n, known := presenters.parse_material_normal(v)
		if !known {
			return filter, options, threads, fmt.tprintf("unknown normal mode '%s': choose auto, opengl, directx, keep or flip", v)
		}
		options.normal = n
	}
	if v, has := parsed.flags["threads"]; has {
		n, parsed_ok := strconv.parse_int(v)
		if !parsed_ok || n < 1 {
			return filter, options, threads, "--threads needs a number of 1 or more"
		}
		threads = n
	}
	return
}

// The ids to import: --only, else what the filter shows (none: every
// importable asset when there is no filter).
import_ids :: proc(parsed: Arguments, c: ^importer.Catalog, filter: importer.Filter, shown: []int, unreal := false) -> (ids: []string, error: string) {
	list := make([dynamic]string, context.temp_allocator)
	if only, has := parsed.flags["only"]; has {
		for id in strings.split(only, ",", context.temp_allocator) {
			t := strings.trim_space(id)
			if t == "" {
				return nil, "--only needs a comma-separated list of asset ids without empty entries"
			}
			// Unreal package paths are case-insensitive. Keep the catalog's
			// spelling, including on a case-sensitive export filesystem.
			found := -1
			for a, i in c.assets {
				if a.id == t || unreal && strings.equal_fold(a.id, t) {
					found = i
					break
				}
			}
			if found < 0 {
				return nil, fmt.tprintf("--only: the source has no %s", t)
			}
			append(&list, c.assets[found].id)
		}
		if len(list) == 0 {
			return nil, "--only needs at least one asset id"
		}
	} else if filter.kinds != {} || filter.search != "" || filter.folder != "" {
		for i in shown {
			append(&list, c.assets[i].id)
		}
		if len(list) == 0 {
			return nil, "nothing matches the filter"
		}
	}
	return list[:], ""
}

@(private = "file")
import_unity_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "kind", "search", "folder", "sort", "only", "size", "normal", "threads"}, 1, {"json", "tris", "no-presets", "dry-run", "timing", "list", "all"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("import unity needs a SOURCE: a .unitypackage, a Unity project or a folder in one, a game's _Data folder or asset bundles")
	}
	filter, options, threads, flag_error := import_flags(parsed)
	if flag_error != "" {
		return usage_error(flag_error)
	}
	_, timing := parsed.flags["timing"]
	_, json := parsed.flags["json"]

	log := usecases.Line_Handler {
		procedure = proc(data: rawptr, line: string) {
			fmt.eprintfln("  %s", line)
		},
	}
	src, open_error := usecases.unity_open(s, parsed.positional[0], ripper_log = log)
	if open_error != "" {
		return failure(open_error)
	}
	if _, tris := parsed.flags["tris"]; tris || filter.sort == .Triangles {
		// A meshless FBX becomes an animation, so measure before applying
		// either the final kind filter or the triangle sort.
		candidates := filter
		candidates.kinds = {.Model}
		for i in importer.filter_assets(&src.catalog, candidates, context.temp_allocator) {
			usecases.unity_measure(s, &src, i)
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
	request := usecases.Unity_Import_Request {
		to      = to,
		assets  = ids,
		options = options,
		presets = !no_presets,
		threads = threads,
		dry_run = dry_run,
	}
	result, import_error := usecases.unity_import(s, &src, request)
	if import_error != "" {
		return failure(import_error)
	}
	fmt.print(presenters.format_table(presenters.unity_result_rows(&result)))
	if rows := presenters.unity_unsupported_rows(&result); len(rows) > 0 {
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
