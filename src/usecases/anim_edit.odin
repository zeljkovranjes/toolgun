package usecases

import "core:fmt"
import "core:math"
import "core:strings"

import "../domain"
import "../jsondoc"

// One change at a time to NAME.anim.json, as a window makes them: the rest of
// the file stays as the user has it.

// What a limb does.
Anim_Use :: enum {
	Stands,
	Holds,
	Neither,
}

// What is meant in one clip, or is a fault again.
Anim_Meant :: struct {
	clip: string,
	kind: domain.Anim_Kind,
	on:   bool,
}

// What a limb does: one bone names it, and no other of its bones may.
Anim_Limb_Use :: struct {
	bone:  string,
	bones: []string,
	use:   Anim_Use,
}

// The whole body's weight, 0 for what was found.
Anim_Kilos :: distinct f32

// A limit of the user's own in the file's unit, 0 for the default.
Anim_Limit :: struct {
	kind:  domain.Anim_Kind,
	value: f32,
}

Anim_Change :: union {
	Anim_Meant,
	Anim_Limb_Use,
	Anim_Kilos,
	Anim_Limit,
}

// The file's text with one thing changed and every other byte as it was, the
// user's comments too; "" is a file that is not there yet.
anim_contract_change :: proc(text: string, change: Anim_Change, allocator := context.allocator) -> (out: string, error: string) {
	context.allocator = context.temp_allocator
	out = strings.trim_space(text) == "" ? "{}" : text
	root, parse_error, ok := jsondoc.parse(out)
	if !ok {
		return "", strings.clone(parse_error, allocator)
	}
	doc, _ := root.(jsondoc.Object)
	// A list or an object that holds nothing is not kept.
	without :: proc(text: string, list: jsondoc.Value, keys: []string, gone: []string) -> string {
		out := text
		items, _ := list.(jsondoc.Array)
		#reverse for v, i in items {
			if name, is_text := v.(string); is_text && anim_has_name(gone, name) {
				out = jsondoc.text_remove_item(out, keys, i)
			}
		}
		return out
	}
	fits := true
	switch c in change {
	case Anim_Meant:
		value, _ := jsondoc.get(doc, "clips")
		clips, _ := value.(jsondoc.Object)
		value, _ = jsondoc.get(clips, c.clip)
		about, _ := value.(jsondoc.Object)
		ignore, _ := jsondoc.get(about, "ignore")
		had, _ := ignore.(jsondoc.Array)
		word := strings.to_lower(fmt.tprint(c.kind))
		keys := []string{"clips", c.clip, "ignore"}
		if !c.on {
			out = without(out, ignore, keys, {word})
			break
		}
		there := false
		for v in had {
			name, is_text := v.(string)
			there ||= is_text && strings.equal_fold(name, word)
		}
		if !there {
			out, fits = jsondoc.text_append(out, keys, word)
		}
	case Anim_Limb_Use:
		for key, use in ([Anim_Use]string{.Stands = "feet", .Holds = "hands", .Neither = "neither"}) {
			list, _ := jsondoc.get(doc, key)
			out = without(out, list, {key}, c.bones)
			if use == c.use && fits {
				out, fits = jsondoc.text_append(out, {key}, c.bone)
			}
		}
	case Anim_Kilos:
		if c > 0 {
			out, fits = jsondoc.text_set(out, {"weight_kg"}, anim_number(f32(c)))
		} else {
			out = jsondoc.text_remove(out, {"weight_kg"})
		}
	case Anim_Limit:
		keys := []string{"limits", LIMIT_KEYS[int(c.kind)]}
		if c.value > 0 {
			out, fits = jsondoc.text_set(out, keys, anim_number(c.value))
		} else {
			out = jsondoc.text_remove(out, keys)
		}
	}
	if !fits {
		return "", strings.clone(ANIM_CONTRACT_SHAPE, allocator)
	}
	return strings.clone(out, allocator), ""
}

// What is said of a file that has something else where a list or a group goes.
@(private)
ANIM_CONTRACT_SHAPE :: "feet, hands and neither are lists, and limits, clips and limbs are groups: { }"

@(private)
anim_number :: proc(v: f32) -> jsondoc.Value {
	return jsondoc.Number(fmt.tprintf("%v", math.round(v * 100) / 100))
}

// Writes the file, or takes it away when nothing is said in it. keep puts a copy
// of the one that is there beside it first: leave it out only for one written by
// whoever writes again.
anim_contract_write :: proc(s: Services, path, text: string, keep := true) -> (backup: string, error: string) {
	// White space between its brackets says nothing either.
	said := strings.trim_space(text)
	empty := said == "" || said[0] == '{' && strings.trim_space(said[1:]) == "}"
	old, there := s.files.read_file(path, context.temp_allocator)
	if there && string(old) == text {
		return
	}
	if there && keep {
		backup = backup_path(s, path, backup_stamp())
		if !s.files.copy_file(path, backup) {
			return "", fmt.aprintf("cannot back %s up to %s; it is unchanged", path, backup)
		}
	}
	if empty {
		if there && !s.files.remove_all(path) {
			return backup, fmt.aprintf("cannot remove %s", path)
		}
		return
	}
	if !s.files.write_file(path, transmute([]byte)text) {
		return backup, fmt.aprintf("cannot write %s", path)
	}
	return
}

// The limits a contract sets, as its file has them; 0 for one it does not.
anim_contract_limits :: proc(contract: domain.Anim_Contract) -> (values: [domain.Anim_Kind]f32) {
	limits := contract.limits
	for value, k in limit_values(&limits) {
		values[domain.Anim_Kind(k)] = value^
	}
	return
}

// The defaults for a model in the file's units: lengths are shares of its size.
anim_usual_limits :: proc(body: domain.Anim_Body) -> (values: [domain.Anim_Kind]f32) {
	values = anim_contract_limits({limits = domain.ANIM_LIMITS})
	size := domain.anim_mm(body, body.size)
	for &value, kind in values {
		#partial switch kind {
		case .Flip, .Twist, .Balance, .Fall:
		case:
			value *= size
		}
	}
	return
}
