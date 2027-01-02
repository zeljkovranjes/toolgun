package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"

// What a fit did to a clip, a line for each thing, without the clip's name.
anim_fit_text :: proc(r: domain.Fit_Result, fps: f32, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	if r.problem != "" {
		fmt.sbprintfln(&b, "       %s", r.problem)
		return strings.to_string(b)
	}
	if r.ladder != 0 {
		fmt.sbprintfln(&b, "       the ladder goes down at %.3f m/s, now %.3f", r.ladder, r.ladder_now)
	}
	for hold in r.holds {
		if hold.moved {
			fmt.sbprintfln(&b, "       %s holds at %.2f m, %.2f to %.2f s: now at %.2f m, %.1f mm off, %.0f mm slip (%.0f before)", hold.limb, hold.from, f32(hold.first) / fps, f32(hold.last) / fps, hold.to, hold.off, hold.slid, hold.slid_before)
		} else {
			fmt.sbprintfln(&b, "       %s stays at %.2f m, %.2f to %.2f s, %.1f mm off", hold.limb, hold.from, f32(hold.first) / fps, f32(hold.last) / fps, hold.off)
		}
	}
	fmt.sbprintfln(&b, "       the body goes %s from where it was at most", distance_text(r.body_moved))
	for s in r.short {
		fmt.sbprintfln(&b, "       %s cannot reach: %s short at %.2f s", s.limb, distance_text(s.by), f32(s.frame) / fps)
	}
	for f in r.worse {
		fmt.sbprintfln(&b, "       new %s%s", f.severity == .Fault ? "fault: " : "warning: ", anim_finding_text(f, fps))
	}
	return strings.to_string(b)
}

anim_fit_json :: proc(r: domain.Fit_Result, name: string, fps: f32) -> jsondoc.Object {
	number :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.4f", v))
	}
	doc: jsondoc.Object
	jsondoc.set(&doc, "name", name)
	jsondoc.set(&doc, "fps", number(fps))
	jsondoc.set(&doc, "good", domain.fit_good(r))
	if r.problem != "" {
		jsondoc.set(&doc, "problem", r.problem)
		return doc
	}
	holds: jsondoc.Array
	for hold in r.holds {
		about: jsondoc.Object
		jsondoc.set(&about, "limb", hold.limb)
		jsondoc.set(&about, "from_s", number(f32(hold.first) / fps))
		jsondoc.set(&about, "to_s", number(f32(hold.last) / fps))
		jsondoc.set(&about, "was_m", number(hold.from))
		jsondoc.set(&about, "now_m", number(hold.to))
		jsondoc.set(&about, "moved", hold.moved)
		jsondoc.set(&about, "off_mm", number(hold.off))
		jsondoc.set(&about, "slip_before_mm", number(hold.slid_before))
		jsondoc.set(&about, "slip_mm", number(hold.slid))
		append(&holds, about)
	}
	jsondoc.set(&doc, "holds", holds)
	short: jsondoc.Array
	for s in r.short {
		about: jsondoc.Object
		jsondoc.set(&about, "limb", s.limb)
		jsondoc.set(&about, "at_s", number(f32(s.frame) / fps))
		jsondoc.set(&about, "short_mm", number(s.by))
		append(&short, about)
	}
	jsondoc.set(&doc, "short", short)
	jsondoc.set(&doc, "body_moved_mm", number(r.body_moved))
	if r.ladder != 0 {
		jsondoc.set(&doc, "ladder_mps", number(r.ladder))
		jsondoc.set(&doc, "ladder_now_mps", number(r.ladder_now))
	}
	worse: jsondoc.Array
	for f in r.worse {
		append(&worse, anim_finding_json(f, fps))
	}
	jsondoc.set(&doc, "new_findings", worse)
	return doc
}
