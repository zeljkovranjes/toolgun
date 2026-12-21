package domain

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

import "../jsondoc"

// Names before and after export, the exported .anim, and the clip's measured
// ground speed in model units (inches) per second. Zero means unknown.
Preset_Graph_Clip :: struct {
	name, from, id, path: string,
	kind: Motion_Kind,
	speed: f32,
}

// A preset is data, including its parameter names, units, clip vocabulary,
// blend axes and state conditions. A built-in and a file take the same path.
@(private)
PG_Parameter :: struct {
	name, kind, id: string,
	initial: jsondoc.Value,
	low, high: f32,
	optional, used: bool,
}

@(private)
PG_Slot :: struct {
	name: string,
	keys: [dynamic]string,
	kind: Motion_Kind,
	required, regular, additive: bool,
	clip: ^Preset_Graph_Clip,
}

@(private)
PG_Point :: struct {
	slot: ^PG_Slot,
	x, y: f32,
	measured: bool,
}

@(private)
PG_Pose :: struct {
	x, y: ^PG_Parameter,
	points: []PG_Point,
}

@(private)
PG_State :: struct {
	name: string,
	parameter, pulse: ^PG_Parameter,
	value: jsondoc.Value,
	once: bool,
	enter, next, exit: ^PG_Slot,
	pose: PG_Pose,
}

@(private)
PG_Layer :: struct {
	parameter: ^PG_Parameter,
	negative, positive: ^PG_Slot,
}

@(private)
PG_Preset :: struct {
	parameters: []PG_Parameter,
	slots: []PG_Slot,
	base: PG_Pose,
	states: []PG_State,
	layers: []PG_Layer,
	notes: [dynamic]string,
}

@(private = "file")
PG_Reader :: struct {
	at, error: string,
	parameters: map[string]^PG_Parameter,
	slots: map[string]^PG_Slot,
}

@(private = "file")
pg_fail :: proc(r: ^PG_Reader, format: string, args: ..any) {
	if r.error == "" {
		r.error = fmt.aprintf("Graph preset %s: %s", r.at, fmt.tprintf(format, ..args))
	}
}

@(private = "file")
pg_object :: proc(r: ^PG_Reader, v: jsondoc.Value, allowed: ..string) -> jsondoc.Object {
	o, ok := v.(jsondoc.Object)
	if !ok {
		pg_fail(r, "expected an object.")
	}
	for m, i in o {
		known := false
		for key in allowed {
			known ||= m.key == key
		}
		if !known {
			pg_fail(r, "unknown field '%s'.", m.key)
		}
		for prev in o[:i] {
			if prev.key == m.key {
				pg_fail(r, "duplicate field '%s'.", m.key)
			}
		}
	}
	return o
}

@(private = "file")
pg_field :: proc(r: ^PG_Reader, o: jsondoc.Object, key: string, $T: typeid, optional := false) -> T {
	v, found := jsondoc.get(o, key)
	if !found && optional {
		empty: T
		return empty
	}
	x, ok := v.(T)
	if !ok {
		pg_fail(r, "missing or invalid '%s' (expected %v).", key, typeid_of(T))
	}
	when T == string {
		if strings.trim_space(x) == "" {
			pg_fail(r, "'%s' cannot be empty.", key)
		}
	}
	return x
}

@(private = "file")
pg_number :: proc(r: ^PG_Reader, v: jsondoc.Value, key: string, integral := false) -> f32 {
	n, numeric := v.(jsondoc.Number)
	if !numeric {
		pg_fail(r, "'%s' must be a number.", key)
		return 0
	}
	x, ok := strconv.parse_f64(string(n))
	if !ok || !(abs(x) <= f64(max(f32))) {
		pg_fail(r, "'%s' must be a finite number.", key)
	} else if integral && (math.floor(x) != x || f64(f32(x)) != x) {
		pg_fail(r, "'%s' must be an integer representable by an AnimGraph2 Float.", key)
	}
	return f32(x)
}

@(private = "file")
pg_checked_value :: proc(r: ^PG_Reader, o: jsondoc.Object, key: string, p: ^PG_Parameter) -> jsondoc.Value {
	if p == nil {
		return nil
	}
	if p.kind == "bool" {
		return pg_field(r, o, key, bool)
	}
	v, _ := jsondoc.get(o, key)
	x := pg_number(r, v, key, p.kind == "int")
	if x < p.low || x > p.high {
		pg_fail(r, "'%s' is outside the range of '%s'.", key, p.name)
	}
	return v
}

@(private = "file")
pg_parameter :: proc(r: ^PG_Reader, o: jsondoc.Object, key: string, kind := "", optional := false) -> ^PG_Parameter {
	name := pg_field(r, o, key, string, optional)
	if optional && name == "" {
		return nil
	}
	p := r.parameters[name]
	if p == nil {
		pg_fail(r, "unknown parameter '%s' for '%s'.", name, key)
	} else if kind != "" && kind != p.kind {
		pg_fail(r, "parameter '%s' must be a %s.", name, kind)
	}
	return p
}

@(private = "file")
pg_slot :: proc(r: ^PG_Reader, o: jsondoc.Object, key: string, optional := false, additive := false) -> ^PG_Slot {
	name := pg_field(r, o, key, string, optional)
	if optional && name == "" {
		return nil
	}
	s := r.slots[name]
	if s == nil {
		pg_fail(r, "unknown slot '%s' for '%s'.", name, key)
	} else {
		s.additive ||= additive
		s.regular ||= !additive
		if s.regular && s.additive {
			pg_fail(r, "slot '%s' cannot be both regular and additive.", name)
		}
	}
	return s
}

@(private)
pg_area :: proc(points: []PG_Point) -> bool {
	if len(points) < 3 {
		return false
	}
	a, b := points[0], points[1]
	for c in points[2:] {
		if (b.x-a.x)*(c.y-a.y) != (b.y-a.y)*(c.x-a.x) {
			return true
		}
	}
	return false
}

@(private = "file")
pg_read_pose :: proc(r: ^PG_Reader, v: jsondoc.Value) -> (pose: PG_Pose) {
	if object, ok := v.(jsondoc.Object); ok {
		if _, single := jsondoc.get(object, "slot"); single {
			o := pg_object(r, v, "slot")
			pose.points = make([]PG_Point, 1)
			pose.points[0].slot = pg_slot(r, o, "slot")
			return
		}
	}
	o := pg_object(r, v, "x", "y", "points")
	pose.x = pg_parameter(r, o, "x", "float")
	pose.y = pg_parameter(r, o, "y", "float", true)
	if pose.x == pose.y {
		pg_fail(r, "the blend axes must be different parameters.")
	}
	points := pg_field(r, o, "points", jsondoc.Array)
	if len(points) < 2 || len(points) > 256 {
		pg_fail(r, "a blend needs between 2 and 256 points.")
		return
	}
	pose.points = make([]PG_Point, len(points))
	for item, i in points {
		point := pg_object(r, item, "slot", "x", "y", "measured")
		p := &pose.points[i]
		p.slot = pg_slot(r, point, "slot")
		p.measured = pg_field(r, point, "measured", bool, true)
		x, _ := jsondoc.get(point, "x")
		p.x = pg_number(r, x, "x")
		y, has_y := jsondoc.get(point, "y")
		if pose.y != nil {
			p.y = pg_number(r, y, "y")
		} else if has_y {
			pg_fail(r, "a 1D blend point cannot have a y coordinate.")
		}
		for other in pose.points[:i] {
			if p.x == other.x && p.y == other.y {
				pg_fail(r, "duplicate blend point (%v, %v).", p.x, p.y)
			}
		}
	}
	if pose.y != nil && !pg_area(pose.points) {
		pg_fail(r, "a 2D blend needs at least three non-collinear points.")
	}
	return
}

@(private)
pg_read :: proc(preset: string) -> (p: PG_Preset, error: string) {
	text := strings.trim_space(preset)
	switch text {
	case "pet-locomotion": text = #load("preset_graph_pet_locomotion.json", string)
	case "npc-basic": text = #load("preset_graph_npc_basic.json", string)
	case "citizen": text = #load("preset_graph_citizen.json", string)
	case:
		if !strings.has_prefix(text, "{") {
			return {}, "Expected pet-locomotion, npc-basic, citizen or a graph preset JSON object."
		}
	}
	v, parse_error, ok := jsondoc.parse(text)
	if !ok {
		return {}, fmt.aprintf("Graph preset: %s", parse_error)
	}
	r := PG_Reader{at = "root", parameters = make(map[string]^PG_Parameter), slots = make(map[string]^PG_Slot)}
	root := pg_object(&r, v, "parameters", "slots", "base", "states", "layers")
	params := pg_field(&r, root, "parameters", jsondoc.Object)
	slots := pg_field(&r, root, "slots", jsondoc.Object)
	states := pg_field(&r, root, "states", jsondoc.Array, true)
	layers := pg_field(&r, root, "layers", jsondoc.Array, true)
	if len(slots) == 0 {
		pg_fail(&r, "declare at least one slot.")
	}
	p.parameters = make([]PG_Parameter, len(params))
	for m, i in params {
		r.at = fmt.aprintf("parameter '%s'", m.key)
		a := &p.parameters[i]
		a.name = m.key
		if strings.trim_space(m.key) == "" || strings.trim_space(m.key) != m.key {
			pg_fail(&r, "invalid name.")
		}
		for prev in p.parameters[:i] {
			if strings.equal_fold(prev.name, a.name) {
				pg_fail(&r, "duplicate parameter.")
			}
		}
		r.parameters[m.key] = a
		o := pg_object(&r, m.value, "type", "default", "min", "max", "optional")
		a.kind = pg_field(&r, o, "type", string)
		a.optional = pg_field(&r, o, "optional", bool, true)
		lo, has_lo := jsondoc.get(o, "min")
		hi, has_hi := jsondoc.get(o, "max")
		switch a.kind {
		case "float", "int":
			a.low, a.high = pg_number(&r, lo, "min", a.kind == "int"), pg_number(&r, hi, "max", a.kind == "int")
			if a.low >= a.high {
				pg_fail(&r, "min must be less than max.")
			}
		case "bool":
			if has_lo || has_hi {
				pg_fail(&r, "a bool cannot have a numeric range.")
			}
		case:
			pg_fail(&r, "expected float, int or bool.")
		}
		a.initial = pg_checked_value(&r, o, "default", a)
	}
	p.slots = make([]PG_Slot, len(slots))
	for m, i in slots {
		r.at = fmt.aprintf("slot '%s'", m.key)
		s := &p.slots[i]
		s.name = m.key
		key := arm_key(m.key)
		if key == "" || strings.trim_space(m.key) != m.key || strings.contains(m.key, "=") {
			pg_fail(&r, "invalid name.")
		}
		for prev in p.slots[:i] {
			if prev.keys[0] == key {
				pg_fail(&r, "duplicate slot name.")
			}
		}
		append(&s.keys, key)
		r.slots[m.key] = s
		o := pg_object(&r, m.value, "aliases", "kind", "required")
		s.required = pg_field(&r, o, "required", bool, true)
		kind := pg_field(&r, o, "kind", string, true)
		if kind != "" {
			for k in Motion_Kind {
				if MOTION_NAMES[k] == kind {
					s.kind = k
				}
			}
			if s.kind == .Other {
				pg_fail(&r, "unknown motion kind '%s'.", kind)
			}
		}
		for alias in pg_field(&r, o, "aliases", jsondoc.Array, true) {
			name, _ := alias.(string)
			if alias_key := arm_key(name); alias_key != "" {
				append(&s.keys, alias_key)
			} else {
				pg_fail(&r, "expected a nonempty clip name in aliases.")
			}
		}
	}
	r.at = "base"
	base, _ := jsondoc.get(root, "base")
	p.base = pg_read_pose(&r, base)
	p.states = make([]PG_State, len(states))
	for item, i in states {
		r.at = fmt.aprintf("states[%d]", i)
		o := pg_object(&r, item, "name", "parameter", "value", "once", "pulse", "enter", "next", "exit", "pose")
		s := &p.states[i]
		s.name = pg_field(&r, o, "name", string)
		for prev in p.states[:i] {
			if strings.equal_fold(prev.name, s.name) {
				pg_fail(&r, "duplicate state '%s'.", s.name)
			}
		}
		s.parameter = pg_parameter(&r, o, "parameter")
		s.value = pg_checked_value(&r, o, "value", s.parameter)
		if r.error != "" {
			return {}, r.error
		}
		for prev in p.states[:i] {
			if prev.parameter != s.parameter {
				continue
			}
			same := false
			if s.parameter.kind == "bool" {
				same = prev.value.(bool) == s.value.(bool)
			} else {
				same = pg_number(&r, prev.value, "value") == pg_number(&r, s.value, "value")
			}
			if same {
				pg_fail(&r, "state '%s' already handles this condition.", prev.name)
			}
		}
		s.once = pg_field(&r, o, "once", bool, true)
		s.pulse = pg_parameter(&r, o, "pulse", "bool", true)
		if s.pulse != nil && (s.pulse == s.parameter || (s.pulse.initial.(bool) or_else true)) {
			pg_fail(&r, "a pulse must be a separate bool with default false.")
		}
		s.enter = pg_slot(&r, o, "enter", true)
		s.next = pg_slot(&r, o, "next", true)
		s.exit = pg_slot(&r, o, "exit", true)
		if s.once && (s.enter != nil || s.next != nil || s.exit != nil || s.pulse != nil) {
			pg_fail(&r, "one-shot states use only their own pose and condition.")
		}
		pose, _ := jsondoc.get(o, "pose")
		s.pose = pg_read_pose(&r, pose)
	}
	p.layers = make([]PG_Layer, len(layers))
	for item, i in layers {
		r.at = fmt.aprintf("layers[%d]", i)
		o := pg_object(&r, item, "parameter", "negative", "positive")
		l := &p.layers[i]
		l.parameter = pg_parameter(&r, o, "parameter", "float")
		l.negative = pg_slot(&r, o, "negative", true, true)
		l.positive = pg_slot(&r, o, "positive", true, true)
		if l.negative == nil && l.positive == nil {
			pg_fail(&r, "expected a negative or positive slot.")
		}
		if l.parameter != nil && ((l.negative != nil && l.parameter.low >= 0) || (l.positive != nil && l.parameter.high <= 0)) {
			pg_fail(&r, "the parameter range must reach each declared side of zero.")
		}
	}
	for s in p.slots {
		if !s.regular && !s.additive {
			r.at = fmt.aprintf("slot '%s'", s.name)
			pg_fail(&r, "declared but not used by the preset.")
		}
	}
	return p, r.error
}

// Slot picker order is the order in the preset, not the order of a hash map.
preset_graph_slots :: proc(preset: string, allocator := context.allocator) -> (names: []string, error: string) {
	context.allocator = context.temp_allocator
	p, err := pg_read(preset)
	if err != "" {
		return nil, strings.clone(err, allocator)
	}
	names = make([]string, len(p.slots), allocator)
	for s, i in p.slots {
		names[i] = strings.clone(s.name, allocator)
	}
	return
}
