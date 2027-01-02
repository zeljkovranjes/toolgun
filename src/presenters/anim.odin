package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"

ANIM_KIND_NAMES := [domain.Anim_Kind]string {
	.Shake   = "trembles",
	.Jolt    = "jolts",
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

// One finding in a line, without its clip.
anim_finding_text :: proc(f: domain.Anim_Finding, fps: f32, allocator := context.temp_allocator) -> string {
	at := f.frame / max(fps, 1)
	switch f.kind {
	case .Shake:
		return fmt.aprintf("%s trembles by %.1f mm, %.2f to %.2f s", f.part, f.value, f32(f.first) / fps, f32(f.last) / fps, allocator = allocator)
	case .Jolt:
		return fmt.aprintf("%s jolts by %.0f mm at %.2f s", f.part, f.value, at, allocator = allocator)
	case .Slide:
		return fmt.aprintf("foot %s slides %.0f mm while it stands, %.2f to %.2f s (%.0f is allowed)", f.part, f.value, f32(f.first) / fps, f32(f.last) / fps, f.limit, allocator = allocator)
	case .Float:
		return fmt.aprintf("foot %s stands %.0f mm above the ground at %.2f s (%.0f is allowed)", f.part, f.value, at, f.limit, allocator = allocator)
	case .Twist:
		return fmt.aprintf("foot %s twists %.0f degrees while it stands, %.2f to %.2f s (%.0f is allowed)", f.part, f.value, f32(f.first) / fps, f32(f.last) / fps, f.limit, allocator = allocator)
	case .Floor:
		return fmt.aprintf("%s is %.0f mm under the floor at %.2f s (%.0f is allowed)", f.part, f.value, at, f.limit, allocator = allocator)
	case .Through:
		return fmt.aprintf("%s by %.0f mm at %.2f s (%.0f is allowed)", f.part, f.value, at, f.limit, allocator = allocator)
	case .Seam:
		return fmt.aprintf("the loop's end is %.0f mm from its beginning at %s", f.value, f.part, allocator = allocator)
	case .Join:
		end := f.first == 0 ? "begins" : "ends"
		if f.part == "" {
			return fmt.aprintf("%s with no clip to join%s%s", end, f.other != "" ? ": there is no " : "", f.other, allocator = allocator)
		}
		if f.severity == .Note {
			return fmt.aprintf("%s %.0f mm from %s, the nearest clip, at %s: name the clip it joins, or free", end, f.value, f.other, f.part, allocator = allocator)
		}
		return fmt.aprintf("%s %.0f mm from %s at %s (%.0f is allowed)", end, f.value, f.other, f.part, f.limit, allocator = allocator)
	case .Balance:
		return fmt.aprintf("%s cannot carry it at %.2f s, %.2f to %.2f s: %.0f%% of its weight is missing (most %.0f%%)", f.part == "" ? "its feet" : f.part, at, f32(f.first) / fps, f32(f.last) / fps, f.value * 100, f.limit * 100, allocator = allocator)
	case .Fall:
		if f.other == "spin" {
			return fmt.aprintf("in the air its spin changes by itself at %.2f s: %.1f m/s2 off (most %.1f)", at, f.value, f.limit, allocator = allocator)
		}
		return fmt.aprintf("in the air it does not fall as a body does at %.2f s: %.1f m/s2 off (most %.1f)", at, f.value, f.limit, allocator = allocator)
	}
	return ""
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
	jsondoc.set(&doc, "text", anim_finding_text(f, fps))
	return doc
}
