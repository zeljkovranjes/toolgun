package presenters

import "core:fmt"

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
