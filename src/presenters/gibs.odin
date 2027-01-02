package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../usecases"

// Gibs in the words the CLI and the window share.

gibs_inches :: proc(v: f32, allocator := context.temp_allocator) -> string {
	return v >= 10 ? fmt.aprintf("%.1f in", v, allocator = allocator) : fmt.aprintf("%.2f in", v, allocator = allocator)
}

gibs_kilograms :: proc(v: f32, allocator := context.temp_allocator) -> string {
	switch {
	case v >= 100:
		return fmt.aprintf("%.0f kg", v, allocator = allocator)
	case v >= 1:
		return fmt.aprintf("%.1f kg", v, allocator = allocator)
	}
	return fmt.aprintf("%.0f g", v * 1000, allocator = allocator)
}

// "16 pieces", with those they break into.
gibs_count_text :: proc(r: usecases.Gibs_Result) -> string {
	text := plural(len(r.bodies), "piece", "pieces")
	if r.breaking > 0 {
		return fmt.tprintf("%s, %d of them break again into %d", text, r.breaking, r.second)
	}
	return text
}

// Piece, style, size, mass, triangles, collision, surface.
gibs_rows :: proc(r: usecases.Gibs_Result, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("piece", "cut as", "size", "mass", "triangles", "collision", "surface", "made on"))
	for b, i in r.bodies {
		p := r.cut.pieces[i]
		again := len(b.pieces) > 0 ? fmt.aprintf(" (breaks into %d)", len(b.pieces)) : ""
		append(&rows, row(fmt.aprintf("%d%s", i + 1, again), domain.FRACTURE_STYLE_NAMES[p.style], gibs_inches(domain.fracture_size(p), allocator), gibs_kilograms(b.mass, allocator), fmt.aprintf("%d", len(p.mesh.indices) / 3), strings.clone(lod_shapes_text(b.shapes)), b.surface, b.local ? "each player's machine" : "the host"))
	}
	return rows[:]
}

gibs_json :: proc(session: usecases.Gibs_Session, settings: usecases.Gibs_Settings, r: usecases.Gibs_Result, w: usecases.Gibs_Written, total: f64, pieces_only := false, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	num :: proc(v: f64) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.6g", v))
	}
	root := make(jsondoc.Object)
	jsondoc.set(&root, "model", session.source.path)
	jsondoc.set(&root, "triangles", num(f64(session.triangles)))
	jsondoc.set(&root, "style", domain.FRACTURE_STYLE_NAMES[r.cut.style])
	jsondoc.set(&root, "reason", r.cut.reason)
	jsondoc.set(&root, "parts", num(f64(r.cut.parts)))
	jsondoc.set(&root, "by_parts", r.cut.by_parts)
	saved := make(jsondoc.Object)
	for key in usecases.GIBS_KEYS {
		jsondoc.set(&saved, key, usecases.gibs_get(settings, key))
	}
	jsondoc.set(&root, "settings", saved)
	sections := make(jsondoc.Array)
	for s in r.cut.sections {
		append(&sections, s.name != "" ? s.name : "rest")
	}
	jsondoc.set(&root, "sections", sections)
	cut := make(jsondoc.Array)
	for s in r.cut.sliced {
		append(&cut, s.cut)
	}
	jsondoc.set(&root, "slices_cut", cut)
	jsondoc.set(&root, "volume", num(r.cut.volume))
	jsondoc.set(&root, "volume_error", num(r.volume_error))
	jsondoc.set(&root, "smallest", num(f64(r.cut.smallest)))
	jsondoc.set(&root, "mass", num(f64(r.mass)))
	jsondoc.set(&root, "hulls", num(f64(r.hulls)))
	list :: proc(pieces: []domain.Fracture_Piece, bodies: []usecases.Gibs_Body) -> jsondoc.Array {
		out := make(jsondoc.Array)
		for b, i in bodies {
			p := pieces[i]
			o := make(jsondoc.Object)
			jsondoc.set(&o, "style", domain.FRACTURE_STYLE_NAMES[p.style])
			jsondoc.set(&o, "part", num(f64(p.section)))
			jsondoc.set(&o, "size", num(f64(domain.fracture_size(p))))
			jsondoc.set(&o, "volume", num(p.volume))
			jsondoc.set(&o, "mass", num(f64(b.mass)))
			jsondoc.set(&o, "surface", b.surface)
			jsondoc.set(&o, "triangles", num(f64(len(p.mesh.indices) / 3)))
			jsondoc.set(&o, "hulls", num(f64(len(b.shapes))))
			jsondoc.set(&o, "local", b.local)
			if len(b.pieces) > 0 {
				jsondoc.set(&o, "pieces", list(p.pieces, b.pieces))
			}
			append(&out, o)
		}
		return out
	}
	jsondoc.set(&root, "pieces", list(r.cut.pieces, r.bodies))
	strings_of :: proc(lists: ..[]string) -> jsondoc.Array {
		out := make(jsondoc.Array)
		for l in lists {
			for s in l {
				append(&out, s)
			}
		}
		return out
	}
	files := make(jsondoc.Array)
	for f in w.files {
		append(&files, f.path)
	}
	jsondoc.set(&root, "files", files)
	jsondoc.set(&root, "pieces_only", pieces_only)
	jsondoc.set(&root, "piece_models", strings_of(w.pieces))
	jsondoc.set(&root, "removed", strings_of(w.removed))
	jsondoc.set(&root, "written", w.written)
	jsondoc.set(&root, "notes", strings_of(session.notes, r.notes, w.notes))
	t := make(jsondoc.Object)
	jsondoc.set(&t, "open", num(session.open_seconds))
	jsondoc.set(&t, "cut", num(r.cut_seconds))
	jsondoc.set(&t, "collision", num(r.seconds - r.cut_seconds))
	jsondoc.set(&t, "write", num(w.seconds))
	jsondoc.set(&t, "total", num(total))
	jsondoc.set(&root, "seconds", t)
	return jsondoc.to_string(root, allocator)
}

// The command that writes what the window would: the settings that are not
// the ones the command starts from.
gibs_command :: proc(model, to: string, settings, start: usecases.Gibs_Settings, reset: bool, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	b := strings.builder_make()
	strings.write_string(&b, "toolgun gibs ")
	strings.write_string(&b, shell_word(model != "" ? model : "MODEL"))
	if to != "" {
		fmt.sbprintf(&b, " --to %s", shell_word(to))
	}
	if reset {
		strings.write_string(&b, " --reset")
	}
	for key in usecases.GIBS_KEYS {
		value := usecases.gibs_get(settings, key)
		if value != usecases.gibs_get(start, key) {
			if strings.has_prefix(value, "-") {
				// A point may start with a minus; as --impact=-1,0,0 it reads.
				fmt.sbprintf(&b, " --%s=%s", key, shell_word(value))
			} else {
				fmt.sbprintf(&b, " --%s %s", key, shell_word(value))
			}
		}
	}
	return strings.to_string(b)
}

// A part's name as a person says it: "Left arm" for arm_l. Other names stay
// as the model has them.
gibs_part_name :: proc(name: string) -> string {
	names := [?][2]string{{"head", "Head"}, {"chest", "Chest"}, {"arm", "arm"}, {"forearm", "forearm"}, {"hand", "hand"}, {"leg", "leg"}, {"shin", "shin"}, {"foot", "foot"}}
	side := ""
	stem := name
	switch {
	case strings.has_suffix(name, "_l"):
		side, stem = "Left ", name[:len(name) - 2]
	case strings.has_suffix(name, "_r"):
		side, stem = "Right ", name[:len(name) - 2]
	}
	for n, i in names {
		if n[0] == stem && (side != "") == (i > 1) {
			return strings.concatenate({side, n[1]}, context.temp_allocator)
		}
	}
	return name
}
