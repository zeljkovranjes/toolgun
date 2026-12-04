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
ragdoll_size_text :: proc(b: domain.Ragdoll_Body, allocator := context.temp_allocator) -> string {
	switch b.shape {
	case .Box:
		return fmt.aprintf("%.3g x %.3g x %.3g", b.half.x * 2, b.half.y * 2, b.half.z * 2, allocator = allocator)
	case .Capsule, .Sphere:
		return fmt.aprintf("r %.3g, %.3g long", b.radius, linalg.length(b.b - b.a) + 2 * b.radius, allocator = allocator)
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
	append(&rows, row("bone", "part", "shape", "size", "mass", "skin held"))
	for b in r.bodies {
		part := domain.RAGDOLL_PART_NAMES[b.part]
		if side := ragdoll_side_name(b.side); side != "" {
			part = fmt.aprintf("%s %s", side, part)
		}
		append(&rows, row(b.name, part, ragdoll_shape_name(b.shape), ragdoll_size_text(b, allocator), fmt.aprintf("%.1f kg", b.mass), fmt.aprintf("%.0f%%", b.covered * 100)))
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
	append(&rows, row("hitbox", "bone", "tags", "radius"))
	for h in r.hitboxes {
		append(&rows, row(h.name, skeleton.bones[h.bone].name, h.tags, fmt.aprintf("%.3g", h.radius)))
	}
	return rows[:]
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
	eq := strings.index_byte(text, '=')
	colon := strings.last_index_byte(text[:max(eq, 0)], ':')
	bone, values := text[:max(colon, 0)], colon >= 0 ? text[colon + 1:] : ""
	if bone == "" || values == "" {
		return {}, fmt.tprintf("--edit %s: write BONE:KEY=VALUE,... (keys radius, length, mass, swing, twist, flex)", text)
	}
	edit.bone = bone
	rest := values
	for pair in strings.split_iterator(&rest, ",") {
		key, _, value := strings.partition(strings.trim_space(pair), "=")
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
			return {}, fmt.tprintf("--edit %s: unknown key %s (radius, length, mass, swing, twist or flex)", text, key)
		}
	}
	return edit, ""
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
		jsondoc.set(&o, "name", h.name)
		jsondoc.set(&o, "bone", session.source.skeleton.bones[h.bone].name)
		jsondoc.set(&o, "tags", h.tags)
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
	edits:      []usecases.Ragdoll_Body_Edit,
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
		if len(parts) > 0 {
			fmt.sbprintf(&b, " --edit %s", shell_word(fmt.tprintf("%s:%s", e.bone, strings.join(parts[:], ",", context.temp_allocator))))
		}
	}
	return strings.to_string(b)
}

// A word as a POSIX shell reads it back: quoted when it holds anything but
// letters, digits and -_./:=,+.
@(private = "file")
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
