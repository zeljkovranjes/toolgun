package presenters

import "core:fmt"

import "../domain"
import "../jsondoc"

ANIM_EVENT_NAMES := [domain.Anim_Event_Kind]string {
	.Step = "step",
	.Land = "land",
	.Hit  = "hit",
}

// One event in a line.
anim_event_text :: proc(e: domain.Anim_Event, bone: string, fps: f32, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%6.2f s  frame %-4d %-5s %.2f  %s%s", f32(e.frame) / fps, e.frame, ANIM_EVENT_NAMES[e.kind], e.strength, bone, e.slot != "" ? fmt.tprintf(" (%s)", e.slot) : "", allocator = allocator)
}

anim_event_json :: proc(e: domain.Anim_Event, bone: string, fps: f32) -> jsondoc.Object {
	doc: jsondoc.Object
	jsondoc.set(&doc, "kind", ANIM_EVENT_NAMES[e.kind])
	jsondoc.set(&doc, "time_s", jsondoc.Number(fmt.tprintf("%.3f", f32(e.frame) / fps)))
	jsondoc.set(&doc, "frame", jsondoc.Number(fmt.tprint(e.frame)))
	jsondoc.set(&doc, "bone", bone)
	jsondoc.set(&doc, "strength", jsondoc.Number(fmt.tprintf("%.2f", e.strength)))
	if e.slot != "" {
		jsondoc.set(&doc, "leg", e.slot)
	}
	return doc
}
