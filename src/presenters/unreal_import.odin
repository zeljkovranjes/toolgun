package presenters

import "core:fmt"
import "core:strings"

import "../domain/importer"
import "../usecases"

// The Unreal import's summary rows: what was written and where.
unreal_result_rows :: proc(r: ^usecases.Unreal_Import_Result) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, row("Models", fmt.tprint(r.models)))
	append(&rows, row("Materials", fmt.tprint(r.materials)))
	append(&rows, row("Textures", fmt.tprint(r.textures)))
	append(&rows, row("Animations", fmt.tprint(r.animations)))
	append(&rows, row("Scenes", fmt.tprint(r.scenes)))
	append(&rows, row("LOD groups", fmt.tprint(r.lod_groups)))
	append(&rows, row("Collision shapes", fmt.tprint(r.colliders)))
	append(&rows, row("Folder", r.folder))
	if r.report != "" {
		append(&rows, row("Report", r.report))
	}
	return rows[:]
}

// The `toolgun import unreal` command an import is: the source and how it
// is opened, the filter's flags when every asset it shows is chosen, else
// --only with the chosen ids, and where to.
unreal_import_command :: proc(source: string, open: usecases.Unreal_Open_Options, ids: []string, filter: importer.Filter, all_shown: bool, to: string) -> string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "import", "unreal", source != "" ? source : "SOURCE")
	if open.engine != "" {
		append(&args, "--engine", open.engine)
	}
	if open.engine_dir != "" {
		append(&args, "--engine-dir", open.engine_dir)
	}
	if open.mappings != "" {
		append(&args, "--mappings", open.mappings)
	}
	if len(open.keys) > 0 {
		append(&args, "--aes", strings.join(open.keys, ",", context.temp_allocator))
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
	append(&args, "--to", to != "" ? to : "PROJECT")
	return toolgun_command(..args[:])
}
