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

// What would be a hit if it were a little faster, and how to have it all the same.
anim_almost_text :: proc(e: domain.Anim_Event, clip, bone: string, fps: f32, allocator := context.temp_allocator) -> string {
	at := f32(e.frame) / fps
	return fmt.aprintf("%6.2f s  frame %-4d almost a hit: %s stops from %.1f body sizes a second, and %.1f is one. To have it: --add \"%s:%.2f=PATH.sound\"", at, e.frame, bone, e.speed, e.least, clip, at, allocator = allocator)
}

anim_event_json :: proc(e: domain.Anim_Event, bone: string, fps: f32) -> jsondoc.Object {
	doc: jsondoc.Object
	jsondoc.set(&doc, "kind", ANIM_EVENT_NAMES[e.kind])
	jsondoc.set(&doc, "time_s", jsondoc.Number(fmt.tprintf("%.3f", f32(e.frame) / fps)))
	jsondoc.set(&doc, "frame", jsondoc.Number(fmt.tprint(e.frame)))
	jsondoc.set(&doc, "bone", bone)
	jsondoc.set(&doc, "strength", jsondoc.Number(fmt.tprintf("%.2f", e.strength)))
	if e.least > 0 {
		jsondoc.set(&doc, "speed", jsondoc.Number(fmt.tprintf("%.2f", e.speed)))
		jsondoc.set(&doc, "speed_of_a_hit", jsondoc.Number(fmt.tprintf("%.2f", e.least)))
	}
	if e.slot != "" {
		jsondoc.set(&doc, "leg", e.slot)
	}
	return doc
}
