package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"

@(private = "file")
other_name :: proc(side: domain.Duo_Side) -> string {
	return DUO_SIDE_NAMES[side == .A ? .B : .A]
}

pair_finding_text :: proc(f: domain.Pair_Finding, fps: f32, allocator := context.temp_allocator) -> string {
	at := f.frame / max(fps, 1)
	from, to := f32(f.first) / fps, f32(f.last) / fps
	switch f.kind {
	case .Off:
		return fmt.aprintf("%s %s is %s off %s %s at %.2f s, %.2f to %.2f s (most %s)", DUO_SIDE_NAMES[f.side], f.part, distance_text(f.value), other_name(f.side), f.other, at, from, to, distance_text(f.limit), allocator = allocator)
	case .Slips:
		return fmt.aprintf("%s %s slips %s on %s %s, %.2f to %.2f s (most %s)", DUO_SIDE_NAMES[f.side], f.part, distance_text(f.value), other_name(f.side), f.other, from, to, distance_text(f.limit), allocator = allocator)
	case .Inside:
		return fmt.aprintf("%s %s is %s inside %s %s at %.2f s, %.2f to %.2f s (most %s)", DUO_SIDE_NAMES[f.side], f.part, distance_text(f.value), other_name(f.side), f.other, at, from, to, distance_text(f.limit), allocator = allocator)
	}
	return ""
}

// Which hands are on what, a line each.
pair_touches_text :: proc(pair: domain.Pair, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for touch in pair.touches {
		own, other := pair.sides[touch.side], pair.sides[touch.side == .A ? .B : .A]
		on := domain.pair_part_name(other, touch.part)
		if touch.mate >= 0 {
			on = other.limbs[touch.mate].name
		}
		fmt.sbprintfln(&b, "       %s %s on %s %s, %.2f to %.2f s", DUO_SIDE_NAMES[touch.side], own.limbs[touch.limb].name, other_name(touch.side), on, f32(touch.first) / pair.fps, f32(touch.last) / pair.fps)
	}
	return strings.to_string(b)
}

pair_findings_json :: proc(found: []domain.Pair_Finding, fps: f32) -> (list: jsondoc.Array) {
	number :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.3f", v))
	}
	for f in found {
		about: jsondoc.Object
		jsondoc.set(&about, "kind", strings.to_lower(fmt.tprint(f.kind), context.temp_allocator))
		jsondoc.set(&about, "who", DUO_SIDE_NAMES[f.side])
		jsondoc.set(&about, "part", f.part)
		jsondoc.set(&about, "other", f.other)
		jsondoc.set(&about, "from_s", number(f32(f.first) / fps))
		jsondoc.set(&about, "to_s", number(f32(f.last) / fps))
		jsondoc.set(&about, "worst_s", number(f.frame / fps))
		jsondoc.set(&about, "value_mm", number(f.value))
		jsondoc.set(&about, "limit_mm", number(f.limit))
		jsondoc.set(&about, "text", pair_finding_text(f, fps))
		append(&list, about)
	}
	return
}
