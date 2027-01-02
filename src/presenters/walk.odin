package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../usecases"

// "4 legs, walk at 1.05 m/s, a step every 1.20 s, 1.26 m long".
walk_text :: proc(r: usecases.Walk_Result) -> string {
	return fmt.tprintf("%d leg%s, %s at %.2f m/s, a cycle of %.2f s, %.2f m long", r.legs, r.legs == 1 ? "" : "s", domain.walk_gait_name(r.gait, r.legs), r.speed, r.cycle, r.stride)
}

walk_lines :: proc(r: usecases.Walk_Result) -> []string {
	lines := make([dynamic]string, context.temp_allocator)
	m := r.measure
	append(&lines, fmt.tprintf("feet down at least %d, slide %.1f mm, loop seam %.2f mm, body up and down %.0f mm, side to side %.0f mm", m.down, m.slide, m.seam, m.bob, m.sway))
	b := strings.builder_make(context.temp_allocator)
	for range, i in r.ranges {
		fmt.sbprintf(&b, "%s%s to %.2f m/s", i > 0 ? ", " : "", domain.walk_gait_name(range.gait, r.legs), range.to * r.meters)
	}
	append(&lines, fmt.tprintf("its gaits: %s", strings.to_string(b)))
	return lines[:]
}

walk_json :: proc(r: usecases.Walk_Result) -> string {
	context.allocator = context.temp_allocator
	number :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.4f", v))
	}
	doc: jsondoc.Object
	jsondoc.set(&doc, "legs", jsondoc.Number(fmt.tprint(r.legs)))
	jsondoc.set(&doc, "gait", domain.walk_gait_name(r.gait, r.legs))
	jsondoc.set(&doc, "speed_mps", number(r.speed))
	jsondoc.set(&doc, "fastest_mps", number(r.fastest))
	jsondoc.set(&doc, "cycle_s", number(r.cycle))
	jsondoc.set(&doc, "stride_m", number(r.stride))
	jsondoc.set(&doc, "duty", number(r.duty))
	jsondoc.set(&doc, "feet_down", jsondoc.Number(fmt.tprint(r.measure.down)))
	jsondoc.set(&doc, "slide_mm", number(r.measure.slide))
	jsondoc.set(&doc, "seam_mm", number(r.measure.seam))
	jsondoc.set(&doc, "bob_mm", number(r.measure.bob))
	jsondoc.set(&doc, "sway_mm", number(r.measure.sway))
	gaits: jsondoc.Array
	for range in r.ranges {
		o: jsondoc.Object
		jsondoc.set(&o, "gait", domain.walk_gait_name(range.gait, r.legs))
		jsondoc.set(&o, "from_mps", number(range.from * r.meters))
		jsondoc.set(&o, "to_mps", number(range.to * r.meters))
		append(&gaits, o)
	}
	jsondoc.set(&doc, "gaits", gaits)
	found: jsondoc.Array
	for f in r.found {
		append(&found, anim_finding_json(f, r.fps))
	}
	jsondoc.set(&doc, "findings", found)
	jsondoc.set(&doc, "clip", r.clip)
	files: jsondoc.Array
	for f in r.files {
		append(&files, f.path)
	}
	jsondoc.set(&doc, "files", files)
	jsondoc.set(&doc, "written", r.written)
	notes: jsondoc.Array
	for n in r.notes {
		append(&notes, n)
	}
	jsondoc.set(&doc, "notes", notes)
	jsondoc.set(&doc, "seconds", number(f32(r.seconds)))
	return jsondoc.to_string(doc)
}
