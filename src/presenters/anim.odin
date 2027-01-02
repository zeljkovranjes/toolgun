package presenters

import "core:fmt"
import "core:math"
import "core:strings"

import "../domain"
import "../jsondoc"

ANIM_KIND_NAMES := [domain.Anim_Kind]string {
	.Shake   = "trembles",
	.Jolt    = "jolts",
	.Flip    = "turns over",
	.Slide   = "slides",
	.Float   = "floats",
	.Twist   = "twists",
	.Floor   = "under the floor",
	.Through = "inside",
	.Seam    = "loop does not meet",
	.Join    = "join",
	.Balance = "out of balance",
	.Fall    = "falls wrong",
}

// The same over a list of them.
ANIM_KIND_HEADS := [domain.Anim_Kind]string {
	.Shake   = "Trembles",
	.Jolt    = "Jumps from one frame to the next",
	.Flip    = "Bones turn over",
	.Slide   = "Feet slide",
	.Float   = "Feet float",
	.Twist   = "Feet twist",
	.Floor   = "Under the floor",
	.Through = "Parts in each other",
	.Seam    = "Loop does not meet",
	.Join    = "Does not fit the next clip",
	.Balance = "Out of balance",
	.Fall    = "Falls wrong",
}

// A distance in the unit a person would say it in.
distance_text :: proc(mm: f32) -> string {
	switch {
	case abs(mm) >= 1000:
		return fmt.tprintf("%.2f m", mm / 1000)
	case abs(mm) >= 100:
		return fmt.tprintf("%.1f cm", mm / 10)
	case abs(mm) >= 10:
		return fmt.tprintf("%.0f mm", mm)
	}
	return fmt.tprintf("%v mm", math.round(mm * 10) / 10)
}

// A finding under the head of its kind: how much first, then where and when.
anim_finding_short :: proc(f: domain.Anim_Finding, fps: f32) -> string {
	amount := ""
	switch f.kind {
	case .Shake, .Jolt, .Slide, .Float, .Floor, .Through, .Seam:
		amount = distance_text(f.value)
	case .Flip, .Twist:
		amount = fmt.tprintf("%.0f°", f.value)
	case .Join, .Balance, .Fall:
		return anim_finding_text(f, fps)
	}
	return fmt.tprintf("%s, %.2f s, %s", amount, f.frame / max(fps, 1), f.part)
}

// One finding in a line, without its clip.
anim_finding_text :: proc(f: domain.Anim_Finding, fps: f32, allocator := context.temp_allocator) -> string {
	at := f.frame / max(fps, 1)
	switch f.kind {
	case .Shake:
		return fmt.aprintf("%s trembles by %s, %.2f to %.2f s", f.part, distance_text(f.value), f32(f.first) / fps, f32(f.last) / fps, allocator = allocator)
	case .Jolt:
		return fmt.aprintf("%s jolts by %s at %.2f s", f.part, distance_text(f.value), at, allocator = allocator)
	case .Flip:
		return fmt.aprintf("%s turns over: %.0f degrees between %.2f and %.2f s (most %.0f)", f.part, f.value, f32(f.first) / fps, f32(f.last) / fps, f.limit, allocator = allocator)
	case .Slide:
		return fmt.aprintf("foot %s slides %s while it stands, %.2f to %.2f s (%s is allowed)", f.part, distance_text(f.value), f32(f.first) / fps, f32(f.last) / fps, distance_text(f.limit), allocator = allocator)
	case .Float:
		return fmt.aprintf("foot %s stands %s above the ground at %.2f s (%s is allowed)", f.part, distance_text(f.value), at, distance_text(f.limit), allocator = allocator)
	case .Twist:
		return fmt.aprintf("foot %s twists %.0f degrees while it stands, %.2f to %.2f s (%.0f is allowed)", f.part, f.value, f32(f.first) / fps, f32(f.last) / fps, f.limit, allocator = allocator)
	case .Floor:
		return fmt.aprintf("%s is %s under the floor at %.2f s (%s is allowed)", f.part, distance_text(f.value), at, distance_text(f.limit), allocator = allocator)
	case .Through:
		into := strings.index(f.part, " in ")
		if into < 0 {
			return fmt.aprintf("%s by %s at %.2f s (%s is allowed)", f.part, distance_text(f.value), at, distance_text(f.limit), allocator = allocator)
		}
		return fmt.aprintf("%s is %s inside %s at %.2f s (%s is allowed)", f.part[:into], distance_text(f.value), f.part[into + 4:], at, distance_text(f.limit), allocator = allocator)
	case .Seam:
		if f.part == "" {
			if f.other == "loops" {
				return strings.clone("loops in the model, but the contract says it plays once: add it again with --loop off, or correct the contract", allocator)
			}
			return strings.clone("plays once in the model, but the contract says it loops: add it again with --loop on, or correct the contract", allocator)
		}
		return fmt.aprintf("the loop's end is %s from its beginning at %s", distance_text(f.value), f.part, allocator = allocator)
	case .Join:
		end := f.first == 0 ? "begins" : "ends"
		if f.part == "" {
			return fmt.aprintf("%s with no clip to join%s%s", end, f.other != "" ? ": there is no " : "", f.other, allocator = allocator)
		}
		if f.severity == .Note {
			return fmt.aprintf("%s %s from %s, the nearest clip, at %s: name the clip it joins, or free", end, distance_text(f.value), f.other, f.part, allocator = allocator)
		}
		return fmt.aprintf("%s %s from %s at %s (%s is allowed)", end, distance_text(f.value), f.other, f.part, distance_text(f.limit), allocator = allocator)
	case .Balance:
		return anim_balance_text(f, fps, allocator)
	case .Fall:
		if f.other == "spin" {
			return fmt.aprintf("in the air its spin changes by itself at %.2f s: %.1f m/s2 off (most %.1f)", at, f.value, f.limit, allocator = allocator)
		}
		return fmt.aprintf("in the air it does not fall as a body does at %.2f s: %.1f m/s2 off (most %.1f)", at, f.value, f.limit, allocator = allocator)
	}
	return ""
}

// Which way a body falls, how far its weight is from what should carry it, for
// how long, and what would hold it.
@(private = "file")
anim_balance_text :: proc(f: domain.Anim_Finding, fps: f32, allocator := context.allocator) -> string {
	at, lasts := f.frame / max(fps, 1), f32(f.last - f.first + 1) / max(fps, 1)
	on := "what it stands on"
	switch {
	case f.part == "body":
		on = "the part of it that lies on the ground"
	case f.part != "" && !strings.contains(f.part, "body"):
		names := strings.split(f.part, ", ", context.temp_allocator)
		on = fmt.tprintf("its %s", names[0])
		if len(names) > 1 {
			on = fmt.tprintf("its %s and %s", strings.join(names[:len(names) - 1], ", ", context.temp_allocator), names[len(names) - 1])
		}
	}
	lack := fmt.tprintf("%.0f%% of its weight is not carried, most %.0f%%", f.value * 100, f.limit * 100)
	tips := f.tips
	if tips.ahead == 0 && tips.left == 0 {
		return fmt.aprintf("it turns or stops at %.2f s harder than %s can push, for %.2f s (%s): a slower move there needs less", at, on, lasts, lack, allocator = allocator)
	}
	// The way it goes most, and the other where that is near as much.
	ahead, left := abs(tips.ahead), abs(tips.left)
	along, across := tips.ahead > 0 ? "forward" : "backward", tips.left > 0 ? "left" : "right"
	way, back := along, tips.ahead > 0 ? "back" : "forward"
	if left > 2 * ahead {
		way, back = fmt.tprintf("to its %s", across), fmt.tprintf("to its %s", tips.left > 0 ? "right" : "left")
	} else if left > .5 * ahead {
		way, back = fmt.tprintf("%s and to its %s", along, across), fmt.tprintf("%s and to its %s", back, tips.left > 0 ? "right" : "left")
	}
	off := math.sqrt(ahead * ahead + left * left) / 10
	needs := fmt.tprintf("its weight %.0f cm further %s there", max(off, 1), back)
	if tips.slower > 0 && tips.slower < 10 {
		needs = fmt.tprintf("%s, or the move %.1f times slower", needs, max(tips.slower, 1.1))
	}
	return fmt.aprintf("it falls %s at %.2f s: its weight is %.0f cm outside %s, for %.2f s (%s); to stand it needs %s", way, f32(tips.frame) / max(fps, 1), max(off, 1), on, lasts, lack, needs, allocator = allocator)
}

anim_finding_json :: proc(f: domain.Anim_Finding, fps: f32) -> jsondoc.Object {
	number :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.3f", v))
	}
	doc: jsondoc.Object
	jsondoc.set(&doc, "clip", f.clip)
	jsondoc.set(&doc, "kind", strings.to_lower(fmt.tprint(f.kind), context.temp_allocator))
	jsondoc.set(&doc, "severity", strings.to_lower(fmt.tprint(f.severity), context.temp_allocator))
	jsondoc.set(&doc, "part", f.part)
	jsondoc.set(&doc, "from_s", number(f32(f.first) / fps))
	jsondoc.set(&doc, "to_s", number(f32(f.last) / fps))
	jsondoc.set(&doc, "worst_s", number(f.frame / fps))
	jsondoc.set(&doc, "worst_frame", number(f.frame))
	jsondoc.set(&doc, "value", number(f.value))
	jsondoc.set(&doc, "limit", number(f.limit))
	if f.other != "" {
		jsondoc.set(&doc, "other", f.other)
	}
	if f.kind == .Balance {
		jsondoc.set(&doc, "outside_ahead_mm", number(f.tips.ahead))
		jsondoc.set(&doc, "outside_left_mm", number(f.tips.left))
		jsondoc.set(&doc, "times_slower", number(f.tips.slower))
		jsondoc.set(&doc, "outside_s", number(f32(f.tips.frame) / fps))
	}
	jsondoc.set(&doc, "text", anim_finding_text(f, fps))
	return doc
}
