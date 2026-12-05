package presenters

import "core:fmt"
import "core:strings"

import "../domain/importer"
import "../usecases"

// The Godot import's summary rows: what was written and where.
godot_result_rows :: proc(r: ^usecases.Godot_Import_Result) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, row("Models", fmt.tprint(r.models)))
	append(&rows, row("Prefabs", fmt.tprint(r.prefabs)))
	append(&rows, row("Scenes", fmt.tprint(r.scenes)))
	append(&rows, row("Materials", fmt.tprint(r.materials)))
	append(&rows, row("Textures", fmt.tprint(r.textures)))
	append(&rows, row("Animations", fmt.tprint(r.animations)))
	append(&rows, row("Colliders", fmt.tprint(r.colliders)))
	append(&rows, row("Lights", fmt.tprint(r.lights)))
	if len(r.presets) > 0 {
		append(&rows, row("Presets", strings.join(r.presets[:], ", ", context.temp_allocator)))
	}
	append(&rows, row("Folder", r.folder))
	if r.report != "" {
		append(&rows, row("Report", r.report))
	}
	return rows[:]
}

// What was left out, counted by kind: "GDScript: 12", "GPUParticles3D: 2".
godot_unsupported_rows :: proc(r: ^usecases.Godot_Import_Result) -> [][]string {
	counts := make(map[string]int, 16, context.temp_allocator)
	order := make([dynamic]string, context.temp_allocator)
	for u in r.unsupported {
		kind := usecases.unsupported_kind(u.component)
		if kind not_in counts {
			append(&order, kind)
		}
		counts[kind] += 1
	}
	rows := make([dynamic][]string, context.temp_allocator)
	for name in order {
		append(&rows, row(name, fmt.tprint(counts[name])))
	}
	return rows[:]
}

// The `toolgun import godot` command an import is, as the Unity one.
godot_import_command :: proc(source: string, ids: []string, filter: importer.Filter, all_shown: bool, request: usecases.Godot_Import_Request, key := "") -> string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "import", "godot", source != "" ? source : "SOURCE")
	if key != "" {
		append(&args, "--key", key)
	}
	if all_shown {
		if filter.kinds != {} {
			words := make([dynamic]string, context.temp_allocator)
			for kind in filter.kinds {
				append(&words, importer.ASSET_KIND_NAMES[kind])
			}
			append(&args, "--kind", strings.join(words[:], ",", context.temp_allocator))
		}
		if filter.search != "" {
			append(&args, "--search", filter.search)
		}
		if filter.folder != "" {
			append(&args, "--folder", filter.folder)
		}
	} else if len(ids) > 0 {
		append(&args, "--only", strings.join(ids, ",", context.temp_allocator))
	}
	append(&args, "--to", request.to != "" ? request.to : "PROJECT")
	if !request.presets {
		append(&args, "--no-presets")
	}
	return toolgun_command(..args[:])
}
