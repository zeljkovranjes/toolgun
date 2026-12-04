package presenters

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../usecases"

output_kind_name :: proc(kind: usecases.Output_File_Kind) -> string {
	switch kind {
	case .Model:
		return "model"
	case .Mesh:
		return "mesh"
	case .Clip:
		return "clip"
	case .Anim:
		return "anim"
	case .Material:
		return "material"
	case .Texture:
		return "texture"
	case .Graph:
		return "graph"
	case .Backup:
		return "backup"
	case .Prefab:
		return "prefab"
	}
	return ""
}

// The files an export or append writes as table rows: kind, path from the
// model's folder, what it holds.
output_rows :: proc(result: usecases.Export_Result) -> [][]string {
	rows := make([dynamic][]string, 0, len(result.files) + 1, context.temp_allocator)
	append(&rows, row("file", "path", "holds"))
	folder := filepath.dir(result.vmdl)
	for f in result.files {
		append(&rows, row(output_kind_name(f.kind), relative_to(folder, f.path), f.note))
	}
	return rows[:]
}

// A written clip in a line: its name, what it came from and how long it is.
output_clip_text :: proc(c: usecases.Output_Clip) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, c.name)
	if c.from != c.name {
		fmt.sbprintf(&b, " (from %s)", c.from)
	}
	if c.frames > 0 {
		fmt.sbprintf(&b, ", %d frames at %g fps", c.frames, c.fps)
	}
	if c.looping {
		strings.write_string(&b, ", loops")
	}
	if c.footsteps > 0 {
		fmt.sbprintf(&b, ", %d footsteps", c.footsteps)
	}
	if c.extracted != "" {
		fmt.sbprintf(&b, ", motion extracted from %s", c.extracted)
	}
	if c.renamed {
		strings.write_string(&b, ", renamed: its name was taken")
	}
	if c.replaced {
		strings.write_string(&b, ", replaces the clip of that name")
	}
	return strings.to_string(b)
}

// What toolgun's reader found reading a written model back.
check_text :: proc(check: usecases.Output_Check) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d bones, %d meshes (%d triangles), %d materials (%d textured), %d clips", check.bones, check.meshes, check.triangles, check.materials, check.textured, check.clips)
	for c in check.checked {
		switch {
		case !c.found:
			fmt.sbprintf(&b, "\n  %s: missing", c.name)
		case c.error != "":
			fmt.sbprintf(&b, "\n  %s: does not load: %s", c.name, c.error)
		case:
			fmt.sbprintf(&b, "\n  %s: %d frames at %g fps", c.name, c.frames, c.fps)
			if len(c.footsteps) > 0 {
				strings.write_string(&b, ", footsteps at")
				for f in c.footsteps {
					side := f.foot == 0 ? "L" : "R"
					if f.leg != "" {
						fmt.sbprintf(&b, " %g (%s)", f.frame, f.leg)
					} else {
						fmt.sbprintf(&b, " %g%s", f.frame, side)
					}
				}
			}
			if c.extracted != "" {
				fmt.sbprintf(&b, ", motion extracted from %s", c.extracted)
			}
		}
	}
	return strings.to_string(b)
}

// Whether every expected clip was found and loads.
check_passed :: proc(check: usecases.Output_Check) -> bool {
	for c in check.checked {
		if !c.found || c.error != "" {
			return false
		}
	}
	return true
}

@(private = "file")
relative_to :: proc(folder, path: string) -> string {
	if strings.has_prefix(path, folder) && len(path) > len(folder) && (path[len(folder)] == '/' || path[len(folder)] == '\\') {
		return path[len(folder) + 1:]
	}
	return path
}

// A clip as an export or append will name it.
Planned_Name :: struct {
	name:    string,
	from:    string,
	renamed: bool,
}

// The names the picked clips of a file get in a model that has existing, as
// retarget_export and retarget_append give them: placeholder take names give
// way to the file's, then made fit for ModelDoc and unique.
planned_names :: proc(clips: []usecases.Clip_Info, picked: []int, file_path: string, existing: []usecases.Clip_Info) -> []Planned_Name {
	taken := make([dynamic]string, 0, len(existing) + len(picked), context.temp_allocator)
	for c in existing {
		append(&taken, c.name)
	}
	stem := filepath.stem(file_path)
	out := make([]Planned_Name, len(picked), context.temp_allocator)
	for i, k in picked {
		wanted := domain.sanitize_clip_name(domain.clip_name_for(clips[i].name, stem, len(clips)), context.temp_allocator)
		name, renamed := domain.unique_name(wanted, taken[:], context.temp_allocator)
		append(&taken, name)
		out[k] = {name = name, from = clips[i].name, renamed = renamed}
	}
	return out
}

// A clip's trims and cuts in a line: "frames 10-40 kept, 20-25 cut".
trims_text :: proc(edits: []domain.Frame_Range) -> string {
	b := strings.builder_make(context.temp_allocator)
	for e, i in edits {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, "%d-%d %s", e.first, e.last, e.cut ? "cut" : "kept")
	}
	return strings.to_string(b)
}

// A clip's trims, cuts and split as retarget convert's flags: --trim and
// --cut as FIRST-LAST lists, --split as FIRST-LAST:NAME pieces of the clip
// as trimmed (left out for one piece).
clip_edit_flags :: proc(edits: []domain.Frame_Range, pieces: []domain.Split_Piece) -> []string {
	out := make([dynamic]string, 0, 6, context.temp_allocator)
	for cut in ([?]bool{false, true}) {
		b := strings.builder_make(context.temp_allocator)
		for e in edits {
			if e.cut == cut {
				fmt.sbprintf(&b, "%s%d-%d", strings.builder_len(b) > 0 ? "," : "", e.first, e.last)
			}
		}
		if strings.builder_len(b) > 0 {
			append(&out, cut ? "--cut" : "--trim", strings.to_string(b))
		}
	}
	if len(pieces) > 1 {
		b := strings.builder_make(context.temp_allocator)
		for p, i in pieces {
			fmt.sbprintf(&b, "%s%d-%d:%s", i > 0 ? "," : "", p.first, p.last, p.name)
		}
		append(&out, "--split", strings.to_string(b))
	}
	return out[:]
}
