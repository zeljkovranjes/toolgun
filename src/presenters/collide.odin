package presenters

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../usecases"

// How far collision is off what is drawn, in the words the CLI and the window
// share.

// A length in a model's units in centimetres.
@(private = "file")
cm_text :: proc(length, unit_meters: f64) -> string {
	return fmt.tprintf("%.1f cm", length * unit_meters * 100)
}

// "12.4 cm into open air, 3% bare", or that it fits. The window says metres, as
// for all its other lengths.
collide_measure_text :: proc(m: domain.Collision_Measure, within, unit_meters: f64, allocator := context.temp_allocator, meters := false) -> string {
	bare := m.bare > domain.COLLISION_BARE ? fmt.tprintf(", %.0f%% of the surface bare", max(m.bare * 100, 1)) : ""
	reach := meters ? fmt.tprintf("%.3f m", m.reach * unit_meters) : cm_text(m.reach, unit_meters)
	return fmt.aprintf("%s into open air%s", reach, bare, allocator = allocator)
}

// The collision before and after a fit, and what was kept; "" when it was not
// measured.
collide_fit_text :: proc(session: usecases.Lod_Session, result: usecases.Lod_Result, allocator := context.temp_allocator) -> string {
	m := result.measures
	unit := f64(session.unit_meters)
	b := strings.builder_make(allocator)
	if m.has_before {
		fmt.sbprintfln(&b, "before     %s, %s", plural(len(session.collision.shapes), "shape", "shapes"), collide_measure_text(m.before, m.within, unit))
	}
	if m.has_after {
		kept := result.kept > 0 ? fmt.tprintf(" and %d kept", result.kept) : ""
		fmt.sbprintfln(&b, "after      %s%s, %s (%s allowed)", plural(len(result.shapes), "shape", "shapes"), kept, collide_measure_text(m.after, m.within, unit), cm_text(m.within, unit))
	}
	return strings.to_string(b)
}

// That a model's collision is within the limit as it is, and was left alone.
collide_fits_text :: proc(session: usecases.Lod_Session, now: domain.Collision_Measures, allocator := context.temp_allocator) -> string {
	unit := f64(session.unit_meters)
	return fmt.aprintf("%s follows the mesh already: %s, %s (%s allowed). Nothing was written; --force makes new hulls all the same.", filepath.base(session.source.path), plural(len(session.collision.shapes), "shape", "shapes"), collide_measure_text(now.before, now.within, unit), cm_text(now.within, unit), allocator = allocator)
}

collide_fits_json :: proc(session: usecases.Lod_Session, now: domain.Collision_Measures, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	cm := f64(session.unit_meters) * 100
	o := make(jsondoc.Object)
	jsondoc.set(&o, "model", session.source.path)
	jsondoc.set(&o, "written", false)
	jsondoc.set(&o, "unchanged", true)
	jsondoc.set(&o, "within_cm", jsondoc.Number(fmt.tprintf("%.6g", now.within * cm)))
	jsondoc.set(&o, "before", collide_measure_json(now.before, now.within, cm))
	return jsondoc.to_string(o, allocator)
}

// Model, shapes, how far off, the limit and the worst place, in the order the
// check gives them. Paths are shown from root.
collide_rows :: proc(report: usecases.Collide_Report, root: string, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("model", "shapes", "into air", "bare", "limit", "worst at"))
	for r in report.rows {
		name := collide_name(r.path, root)
		switch r.state {
		case .Measured:
			at := r.over ? fmt.aprintf("%.1f %.1f %.1f", r.at.x, r.at.y, r.at.z) : ""
			if len(r.unread) > 0 {
				at = strings.trim_space(fmt.aprintf("%s (%d not read: %s)", at, len(r.unread), r.unread[0]))
			}
			append(&rows, row(name, fmt.aprintf("%d", r.shapes), fmt.aprintf("%.1f cm", r.measure.reach * r.unit * 100), fmt.aprintf("%.1f%%", r.measure.bare * 100), fmt.aprintf("%.1f cm%s", r.within * r.unit * 100, r.over ? ", over" : ""), at))
		case .Ragdoll:
			append(&rows, row(name, fmt.aprintf("%d", r.shapes), "", "", "", "ragdoll, not measured"))
		case .No_Collision:
			append(&rows, row(name, "0", "", "", "", "no collision"))
		case .Unread:
			append(&rows, row(name, "", "", "", "", fmt.aprintf("not read: %s", r.error)))
		}
	}
	return rows[:]
}

@(private = "file")
collide_name :: proc(path, root: string) -> string {
	if name, rel_error := filepath.rel(root, path, context.temp_allocator); rel_error == nil && name != "." && !strings.has_prefix(name, "..") {
		return name
	}
	return filepath.base(path)
}

// "3 of 14 models are over the limit. 2 have no collision."
collide_summary :: proc(report: usecases.Collide_Report, allocator := context.temp_allocator) -> string {
	measured := report.counts[.Measured]
	b := strings.builder_make(allocator)
	switch {
	case measured == 0:
		strings.write_string(&b, "No collision to measure.")
	case report.over == 0:
		fmt.sbprintf(&b, "%s within the limit.", measured == 1 ? "It is" : fmt.tprintf("All %d measured are", measured))
	case:
		fmt.sbprintf(&b, "%d of %s %s over the limit.", report.over, plural(measured, "model", "models"), report.over == 1 ? "is" : "are")
	}
	if n := report.counts[.No_Collision]; n > 0 {
		fmt.sbprintf(&b, " %s no collision.", plural(n, "model has", "models have"))
	}
	return strings.to_string(b)
}

@(private)
collide_measure_json :: proc(m: domain.Collision_Measure, within, cm: f64) -> jsondoc.Object {
	num :: proc(v: f64) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.6g", v))
	}
	place :: proc(p: [3]f64) -> jsondoc.Array {
		out := make(jsondoc.Array)
		append(&out, num(p.x), num(p.y), num(p.z))
		return out
	}
	o := make(jsondoc.Object)
	jsondoc.set(&o, "over", domain.collision_over(m, within))
	jsondoc.set(&o, "into_air_cm", num(m.reach * cm))
	jsondoc.set(&o, "into_air_at", place(m.reach_at))
	jsondoc.set(&o, "air_litres", num(m.air * cm * cm * cm / 1000))
	jsondoc.set(&o, "bare", num(m.bare))
	jsondoc.set(&o, "farthest_bare_cm", num(m.gap * cm))
	jsondoc.set(&o, "farthest_bare_at", place(m.gap_at))
	return o
}

COLLIDE_STATES := [usecases.Collide_State]string {
	.Measured     = "measured",
	.Ragdoll      = "ragdoll",
	.No_Collision = "no-collision",
	.Unread       = "unread",
}

// Places are in the model's units, lengths in centimetres.
collide_json :: proc(report: usecases.Collide_Report, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	num :: proc(v: f64) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.6g", v))
	}
	root := make(jsondoc.Object)
	models := make(jsondoc.Array)
	for r in report.rows {
		cm := r.unit * 100
		o := make(jsondoc.Object)
		if r.state == .Measured {
			o = collide_measure_json(r.measure, r.within, cm)
			jsondoc.set(&o, "within_cm", num(r.within * cm))
		}
		jsondoc.set(&o, "model", r.path)
		jsondoc.set(&o, "state", COLLIDE_STATES[r.state])
		jsondoc.set(&o, "shapes", num(f64(r.shapes)))
		if r.error != "" {
			jsondoc.set(&o, "error", r.error)
		}
		if len(r.unread) > 0 {
			unread := make(jsondoc.Array)
			for u in r.unread {
				append(&unread, u)
			}
			jsondoc.set(&o, "not_read", unread)
		}
		jsondoc.set(&o, "seconds", num(r.seconds))
		append(&models, o)
	}
	jsondoc.set(&root, "models", models)
	jsondoc.set(&root, "over", num(f64(report.over)))
	return jsondoc.to_string(root, allocator)
}
