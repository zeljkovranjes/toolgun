package presenters

import "core:fmt"
import "core:math/linalg"
import "core:strconv"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../usecases"

// Ragdoll and hitboxes in the words the CLI and the window share.

ragdoll_shape_name :: proc(shape: domain.Ragdoll_Shape) -> string {
	switch shape {
	case .Capsule:
		return "capsule"
	case .Box:
		return "box"
	case .Sphere:
		return "sphere"
	}
	return ""
}

ragdoll_side_name :: proc(side: domain.Side) -> string {
	switch side {
	case .Left:
		return "left"
	case .Right:
		return "right"
	case .None:
	}
	return ""
}

// A body's size: a capsule's radius and length end to end, a box's sides.
ragdoll_size_text :: proc(b: domain.Ragdoll_Body, unit_meters: f32, allocator := context.temp_allocator) -> string {
	cm := unit_meters * 100
	switch b.shape {
	case .Box:
		return fmt.aprintf("%.1f x %.1f x %.1f cm", b.half.x * 2 * cm, b.half.y * 2 * cm, b.half.z * 2 * cm, allocator = allocator)
	case .Capsule:
		return fmt.aprintf("radius %.1f cm, %.1f cm long", b.radius * cm, (linalg.length(b.b - b.a) + 2 * b.radius) * cm, allocator = allocator)
	case .Sphere:
		return fmt.aprintf("radius %.1f cm", b.radius * cm, allocator = allocator)
	}
	return ""
}

ragdoll_joint_text :: proc(j: domain.Ragdoll_Joint, allocator := context.temp_allocator) -> string {
	switch j.kind {
	case .Cone:
		return fmt.aprintf("cone %.0f, twist %.0f..%.0f", j.swing, j.twist_min, j.twist_max, allocator = allocator)
	case .Hinge:
		return fmt.aprintf("hinge %.0f..%.0f", j.min_angle + j.rest_bend, j.max_angle + j.rest_bend, allocator = allocator)
	}
	return ""
}

// "humanoid (s&box Human preset)" or "chains".
ragdoll_mode_text :: proc(r: domain.Ragdoll, preset: string, allocator := context.temp_allocator) -> string {
	if !r.humanoid {
		return "chains (no upright humanoid found)"
	}
	if preset != "" {
		return fmt.aprintf("humanoid (%s preset)", preset, allocator = allocator)
	}
	return "humanoid"
}

// Bone, part, shape, size, mass and the share of its skin the shape holds.
ragdoll_body_rows :: proc(r: domain.Ragdoll, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("bone", "part", "shape", "size", "mass", "surface", "skin held"))
	for b in r.bodies {
		part := domain.RAGDOLL_PART_NAMES[b.part]
		if side := ragdoll_side_name(b.side); side != "" {
			part = fmt.aprintf("%s %s", side, part)
		}
		append(&rows, row(b.name, part, ragdoll_shape_name(b.shape), ragdoll_size_text(b, r.unit_meters, allocator), fmt.aprintf("%.1f kg", b.mass), b.surface, fmt.aprintf("%.0f%%", b.covered * 100)))
	}
	return rows[:]
}

ragdoll_joint_rows :: proc(r: domain.Ragdoll, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("parent", "child", "limits", "friction"))
	for j in r.joints {
		append(&rows, row(r.bodies[j.parent].name, r.bodies[j.child].name, ragdoll_joint_text(j, allocator), fmt.aprintf("%.1f", j.friction)))
	}
	return rows[:]
}

ragdoll_hitbox_rows :: proc(r: domain.Ragdoll, skeleton: domain.Skeleton, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("hitbox", "bone", "tags", "size", "surface"))
	for h in r.hitboxes {
		append(&rows, row(h.key, skeleton.bones[h.bone].name, h.tags, ragdoll_hitbox_size(h, r.unit_meters, allocator), h.surface))
	}
	return rows[:]
}

// A hitbox's size in the words of a body's.
ragdoll_hitbox_size :: proc(h: domain.Ragdoll_Hitbox, unit_meters: f32, allocator := context.temp_allocator) -> string {
	return ragdoll_size_text({shape = h.shape, a = h.a, b = h.b, radius = h.radius, half = (h.b - h.a) / 2}, unit_meters, allocator)
}

ragdoll_compare_rows :: proc(c: []domain.Ragdoll_Compare, allocator := context.temp_allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	append(&rows, row("bone", "radius ours/own", "length ours/own", "centres apart", "limits ours", "limits own"))
	for x in c {
		append(&rows, row(x.bone, fmt.aprintf("%.3g / %.3g", x.ours_radius, x.own_radius), fmt.aprintf("%.3g / %.3g", x.ours_length, x.own_length), fmt.aprintf("%.3g", x.center_offset), x.ours_limit, x.own_limit))
	}
	return rows[:]
}

// One "--edit BONE:radius=1.2,length=0.9,mass=8,swing=40,twist=20,flex=120";
// the bone ends at the last ":" before the first "=", so a Mixamo bone
// ("mixamorig:LeftUpLeg:radius=0.8") keeps its own.
parse_ragdoll_edit :: proc(text: string) -> (edit: usecases.Ragdoll_Body_Edit, error: string) {
	bone, values := split_edit(text)
	if bone == "" || values == "" {
		return {}, fmt.tprintf("--edit %s: write BONE:KEY=VALUE,... (keys radius, length, mass, swing, twist, flex, surface)", text)
	}
	edit.bone = bone
	rest := values
	for pair in strings.split_iterator(&rest, ",") {
		key, _, value := strings.partition(strings.trim_space(pair), "=")
		if key == "surface" {
			if edit.edit.surface = strings.trim_space(value); edit.edit.surface == "" {
				return {}, fmt.tprintf("--edit %s: surface needs a name", text)
			}
			continue
		}
		v, ok := strconv.parse_f32(value)
		if !ok || v <= 0 {
			return {}, fmt.tprintf("--edit %s: %s needs a number over 0", text, key)
		}
		switch key {
		case "radius":
			edit.edit.radius_scale = v
		case "length":
			edit.edit.length_scale = v
		case "mass":
			edit.edit.mass = v
		case "swing":
			edit.edit.swing = v
		case "twist":
			edit.edit.twist = v
		case "flex":
			edit.edit.flex_max = v
		case:
			return {}, fmt.tprintf("--edit %s: unknown key %s (radius, length, mass, swing, twist, flex or surface)", text, key)
		}
	}
	return edit, ""
}

// "NAME:KEY=VALUE,..." at the last ":" before the first "=".
@(private = "file")
split_edit :: proc(text: string) -> (name, values: string) {
	eq := strings.index_byte(text, '=')
	colon := strings.last_index_byte(text[:max(eq, 0)], ':')
	return text[:max(colon, 0)], colon >= 0 ? text[colon + 1:] : ""
}

// One "--hitbox HB_head:radius=1.2,length=0.9,move=1/0/-2,surface=metal,tags=head
// helmet", or with add the "--add-hitbox BONE" of a new one, with or without
// changes. move, start and end are centimetres forward, left and up.
parse_ragdoll_hitbox :: proc(text: string, add := false) -> (change: usecases.Ragdoll_Hitbox_Change, error: string) {
	flag := add ? "--add-hitbox" : "--hitbox"
	name, values := split_edit(text)
	if add && !strings.contains(text, "=") {
		name, values = text, ""
	}
	if name == "" || values == "" && !add {
		return {}, fmt.tprintf("%s %s: write %s:KEY=VALUE,... (keys radius, length, move, start, end, surface, tags)", flag, text, add ? "BONE" : "NAME")
	}
	if add {
		change.add_on = name
	} else {
		change.hitbox = name
	}
	e := &change.edit
	rest := values
	for pair in strings.split_iterator(&rest, ",") {
		key, _, value := strings.partition(strings.trim_space(pair), "=")
		value = strings.trim_space(value)
		switch key {
		case "radius", "length":
			v, ok := strconv.parse_f32(value)
			if !ok || !(v > 0) {
				return {}, fmt.tprintf("%s %s: %s needs a number over 0", flag, text, key)
			}
			if key == "radius" {
				e.radius_scale = v
			} else {
				e.length_scale = v
			}
		case "move", "start", "end":
			parts := strings.split(value, "/", context.temp_allocator)
			by: [3]f32
			ok := len(parts) == 3
			for part, i in parts {
				if ok {
					by[i], ok = strconv.parse_f32(strings.trim_space(part))
					ok &&= abs(by[i]) <= 100000
				}
			}
			if !ok {
				return {}, fmt.tprintf("%s %s: %s takes FORWARD/LEFT/UP in centimetres, such as 2/0/-1.5", flag, text, key)
			}
			if key != "end" {
				e.start += by
			}
			if key != "start" {
				e.end += by
			}
		case "surface":
			if e.surface = value; value == "" {
				return {}, fmt.tprintf("%s %s: surface needs a name", flag, text)
			}
		case "tags":
			e.tags = value
		case "name":
			if !add || value == "" {
				return {}, fmt.tprintf("%s %s: only a new hitbox gets a name", flag, text)
			}
			change.hitbox = value
		case:
			return {}, fmt.tprintf("%s %s: unknown key %s (radius, length, move, start, end, surface or tags)", flag, text, key)
		}
	}
	return change, ""
}

// What --hitbox or --add-hitbox takes for a change; the changes after the
// name, "" for none.
@(private = "file")
hitbox_words :: proc(c: usecases.Ragdoll_Hitbox_Change) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	e := c.edit
	if c.add_on != "" && c.hitbox != "" {
		append(&parts, fmt.tprintf("name=%s", c.hitbox))
	}
	if e.radius_scale > 0 {
		append(&parts, fmt.tprintf("radius=%g", e.radius_scale))
	}
	if e.length_scale > 0 {
		append(&parts, fmt.tprintf("length=%g", e.length_scale))
	}
	if e.start == e.end {
		if e.start != {} {
			append(&parts, fmt.tprintf("move=%g/%g/%g", e.start.x, e.start.y, e.start.z))
		}
	} else {
		if e.start != {} {
			append(&parts, fmt.tprintf("start=%g/%g/%g", e.start.x, e.start.y, e.start.z))
		}
		if e.end != {} {
			append(&parts, fmt.tprintf("end=%g/%g/%g", e.end.x, e.end.y, e.end.z))
		}
	}
	if e.surface != "" {
		append(&parts, fmt.tprintf("surface=%s", e.surface))
	}
	if tags, given := e.tags.?; given {
		append(&parts, fmt.tprintf("tags=%s", tags))
	}
	return strings.join(parts[:], ",", context.temp_allocator)
}

// The whole result as JSON.
ragdoll_json :: proc(session: usecases.Ragdoll_Session, r: domain.Ragdoll, written: usecases.Ragdoll_Write_Result, timings: [4]f64, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	num :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.4f", v))
	}
	vec :: proc(v: [3]f32) -> jsondoc.Value {
		a := make(jsondoc.Array)
		append(&a, num(v.x), num(v.y), num(v.z))
		return a
	}
	root := make(jsondoc.Object)
	jsondoc.set(&root, "model", session.source.path)
	jsondoc.set(&root, "humanoid", r.humanoid)
	jsondoc.set(&root, "preset", session.preset)
	jsondoc.set(&root, "reference", session.reference.source)
	jsondoc.set(&root, "total_mass_kg", num(r.total_mass))
	jsondoc.set(&root, "skin_held", num(r.coverage))
	bodies := make(jsondoc.Array)
	for b in r.bodies {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "bone", b.name)
		jsondoc.set(&o, "part", domain.RAGDOLL_PART_NAMES[b.part])
		jsondoc.set(&o, "side", ragdoll_side_name(b.side))
		jsondoc.set(&o, "parent", b.parent >= 0 ? jsondoc.Value(r.bodies[b.parent].name) : nil)
		jsondoc.set(&o, "shape", ragdoll_shape_name(b.shape))
		if b.shape == .Box {
			jsondoc.set(&o, "center", vec(b.center))
			jsondoc.set(&o, "half_size", vec(b.half))
		} else {
			jsondoc.set(&o, "point0", vec(b.a))
			jsondoc.set(&o, "point1", vec(b.b))
			jsondoc.set(&o, "radius", num(b.radius))
		}
		jsondoc.set(&o, "mass_kg", num(b.mass))
		jsondoc.set(&o, "surface", b.surface)
		jsondoc.set(&o, "skin_held", num(b.covered))
		jsondoc.set(&o, "vertices", jsondoc.Number(fmt.tprint(b.vertices)))
		append(&bodies, o)
	}
	jsondoc.set(&root, "bodies", bodies)
	joints := make(jsondoc.Array)
	for j in r.joints {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "parent", r.bodies[j.parent].name)
		jsondoc.set(&o, "child", r.bodies[j.child].name)
		kind: string = j.kind == .Cone ? "cone" : "hinge"
		jsondoc.set(&o, "kind", kind)
		jsondoc.set(&o, "limits", ragdoll_joint_text(j))
		jsondoc.set(&o, "origin", vec(j.origin))
		append(&joints, o)
	}
	jsondoc.set(&root, "joints", joints)
	hitboxes := make(jsondoc.Array)
	for h in r.hitboxes {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "name", h.key)
		jsondoc.set(&o, "bone", session.source.skeleton.bones[h.bone].name)
		jsondoc.set(&o, "tags", h.tags)
		jsondoc.set(&o, "surface", h.surface)
		jsondoc.set(&o, "shape", ragdoll_shape_name(h.shape))
		jsondoc.set(&o, "point0", vec(h.a))
		jsondoc.set(&o, "point1", vec(h.b))
		jsondoc.set(&o, "radius", num(h.radius))
		append(&hitboxes, o)
	}
	jsondoc.set(&root, "hitboxes", hitboxes)
	files := make(jsondoc.Array)
	for f in written.files {
		append(&files, f.path)
	}
	jsondoc.set(&root, "files", files)
	jsondoc.set(&root, "written", written.written)
	notes := make(jsondoc.Array)
	for n in session.notes {
		append(&notes, n)
	}
	for n in r.notes {
		append(&notes, n)
	}
	for n in written.notes {
		append(&notes, n)
	}
	jsondoc.set(&root, "notes", notes)
	t := make(jsondoc.Object)
	jsondoc.set(&t, "open", jsondoc.Number(fmt.tprintf("%.4f", timings[0])))
	jsondoc.set(&t, "map", jsondoc.Number(fmt.tprintf("%.4f", timings[1])))
	jsondoc.set(&t, "fit", jsondoc.Number(fmt.tprintf("%.4f", timings[2])))
	jsondoc.set(&t, "write", jsondoc.Number(fmt.tprintf("%.4f", timings[3])))
	jsondoc.set(&root, "seconds", t)
	return jsondoc.to_string(root, allocator)
}

// The colour group a body is drawn in: the trunk, or a limb by side.
ragdoll_group :: proc(part: domain.Ragdoll_Part, side: domain.Side) -> Role_Group {
	#partial switch part {
	case .Clavicle, .Upper_Arm, .Forearm, .Hand:
		return side == .Right ? .Right_Arm : .Left_Arm
	case .Thigh, .Calf, .Foot:
		return side == .Right ? .Right_Leg : .Left_Leg
	case .Limb, .Tail:
		switch side {
		case .Left:
			return .Left_Leg
		case .Right:
			return .Right_Leg
		case .None:
		}
	}
	return .Trunk
}

// The CLI command that writes what the window would.
Ragdoll_Command :: struct {
	model:      string,
	to:         string,
	mode:       domain.Ragdoll_Mode,
	reference:  usecases.Ragdoll_Reference_Choice,
	density:    string,
	mass:       string,
	percentile: string,
	capsules:   bool,
	hitboxes:   bool,
	own:        bool,
	surface:    string,
	edits:      []usecases.Ragdoll_Body_Edit,
	changes:    []usecases.Ragdoll_Hitbox_Change,
}

ragdoll_command :: proc(c: Ragdoll_Command, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	b := strings.builder_make()
	strings.write_string(&b, "toolgun ragdoll ")
	strings.write_string(&b, shell_word(c.model != "" ? c.model : "MODEL"))
	if c.to != "" {
		fmt.sbprintf(&b, " --to %s", shell_word(c.to))
	}
	switch c.mode {
	case .Auto:
	case .Humanoid:
		strings.write_string(&b, " --mode humanoid")
	case .Chain:
		strings.write_string(&b, " --mode chain")
	}
	if c.reference == .Citizen {
		strings.write_string(&b, " --reference citizen")
	}
	if c.density != "" {
		fmt.sbprintf(&b, " --density %s", c.density)
	}
	if c.mass != "" {
		fmt.sbprintf(&b, " --mass %s", c.mass)
	}
	if c.percentile != "" {
		fmt.sbprintf(&b, " --percentile %s", c.percentile)
	}
	if c.capsules {
		strings.write_string(&b, " --capsules")
	}
	if !c.hitboxes {
		strings.write_string(&b, " --no-hitboxes")
	} else if c.own {
		strings.write_string(&b, " --keep-hitboxes")
	}
	if c.surface != "" {
		fmt.sbprintf(&b, " --surface %s", shell_word(c.surface))
	}
	for e in c.edits {
		parts := make([dynamic]string, context.temp_allocator)
		x := e.edit
		if x.radius_scale > 0 {
			append(&parts, fmt.tprintf("radius=%g", x.radius_scale))
		}
		if x.length_scale > 0 {
			append(&parts, fmt.tprintf("length=%g", x.length_scale))
		}
		if x.mass > 0 {
			append(&parts, fmt.tprintf("mass=%g", x.mass))
		}
		if x.swing > 0 {
			append(&parts, fmt.tprintf("swing=%g", x.swing))
		}
		if x.twist > 0 {
			append(&parts, fmt.tprintf("twist=%g", x.twist))
		}
		if x.flex_max > 0 {
			append(&parts, fmt.tprintf("flex=%g", x.flex_max))
		}
		if x.surface != "" {
			append(&parts, fmt.tprintf("surface=%s", x.surface))
		}
		if len(parts) > 0 {
			fmt.sbprintf(&b, " --edit %s", shell_word(fmt.tprintf("%s:%s", e.bone, strings.join(parts[:], ",", context.temp_allocator))))
		}
	}
	if !c.hitboxes {
		return strings.to_string(b)
	}
	for x in c.changes {
		words := hitbox_words(x)
		name := x.add_on != "" ? x.add_on : x.hitbox
		if x.edit.removed {
			// An added one that was taken out again is none.
			if x.add_on == "" {
				fmt.sbprintf(&b, " --remove-hitbox %s", shell_word(name))
			}
			continue
		}
		if words != "" {
			name = fmt.tprintf("%s:%s", name, words)
		} else if x.add_on == "" {
			continue
		}
		fmt.sbprintf(&b, " %s %s", x.add_on != "" ? "--add-hitbox" : "--hitbox", shell_word(name))
	}
	return strings.to_string(b)
}

// A word as a POSIX shell reads it back: quoted when it holds anything but
// letters, digits and -_./:=,+.
@(private)
shell_word :: proc(s: string) -> string {
	plain := len(s) > 0
	for c in transmute([]byte)s {
		plain &&= (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || strings.index_byte("-_./:=,+", c) >= 0
	}
	if plain {
		return s
	}
	quoted, _ := strings.replace_all(s, "'", `'\''`, context.temp_allocator)
	return fmt.tprintf("'%s'", quoted)
}
