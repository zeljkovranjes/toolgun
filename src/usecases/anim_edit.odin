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

// The file's text with one thing changed; "" is a file that is not there yet.
anim_contract_change :: proc(text: string, change: Anim_Change, allocator := context.allocator) -> (out: string, error: string) {
	context.allocator = context.temp_allocator
	doc: jsondoc.Object
	if strings.trim_space(text) != "" {
		root, parse_error, ok := jsondoc.parse(text)
		if !ok {
			return "", strings.clone(parse_error, allocator)
		}
		doc, _ = root.(jsondoc.Object)
	}
	number :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%v", math.round(v * 100) / 100))
	}
	// An object or a list that holds nothing is not kept.
	put :: proc(into: ^jsondoc.Object, key: string, value: jsondoc.Value) {
		empty := false
		#partial switch v in value {
		case jsondoc.Object:
			empty = len(v) == 0
		case jsondoc.Array:
			empty = len(v) == 0
		}
		if empty {
			jsondoc.remove(into, key)
		} else {
			jsondoc.set(into, key, value)
		}
	}
	switch c in change {
	case Anim_Meant:
		value, _ := jsondoc.get(doc, "clips")
		clips, _ := value.(jsondoc.Object)
		name := c.clip
		about: jsondoc.Object
		for m in clips {
			if strings.equal_fold(m.key, c.clip) {
				name = m.key
				about, _ = m.value.(jsondoc.Object)
			}
		}
		word := strings.to_lower(fmt.tprint(c.kind))
		kept: jsondoc.Array
		value, _ = jsondoc.get(about, "ignore")
		had, _ := value.(jsondoc.Array)
		for v in had {
			if s, is_text := v.(string); !is_text || !strings.equal_fold(s, word) {
				append(&kept, v)
			}
		}
		if c.on {
			append(&kept, word)
		}
		put(&about, "ignore", kept)
		put(&clips, name, about)
		put(&doc, "clips", clips)
	case Anim_Limb_Use:
		for key, use in ([Anim_Use]string{.Stands = "feet", .Holds = "hands", .Neither = "neither"}) {
			value, _ := jsondoc.get(doc, key)
			had, _ := value.(jsondoc.Array)
			kept: jsondoc.Array
			for v in had {
				name, is_text := v.(string)
				of_limb := false
				for bone in c.bones {
					of_limb ||= is_text && strings.equal_fold(name, bone)
				}
				if !of_limb {
					append(&kept, v)
				}
			}
			if use == c.use {
				append(&kept, c.bone)
			}
			put(&doc, key, kept)
		}
	case Anim_Kilos:
		if c > 0 {
			jsondoc.set(&doc, "weight_kg", number(f32(c)))
		} else {
			jsondoc.remove(&doc, "weight_kg")
		}
	case Anim_Limit:
		value, _ := jsondoc.get(doc, "limits")
		limits, _ := value.(jsondoc.Object)
		if c.value > 0 {
			jsondoc.set(&limits, LIMIT_KEYS[int(c.kind)], number(c.value))
		} else {
			jsondoc.remove(&limits, LIMIT_KEYS[int(c.kind)])
		}
		put(&doc, "limits", limits)
	}
	return jsondoc.to_string(doc, allocator), ""
}

// Writes the file, or takes it away when nothing is said in it.
anim_contract_write :: proc(s: Services, path, text: string) -> (error: string) {
	said := strings.trim_space(text)
	if said == "" || said == "{}" {
		if s.files.kind(path) == .File && !s.files.remove_all(path) {
			return fmt.aprintf("cannot remove %s", path)
		}
		return ""
	}
	if !s.files.write_file(path, transmute([]byte)text) {
		return fmt.aprintf("cannot write %s", path)
	}
	return ""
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
