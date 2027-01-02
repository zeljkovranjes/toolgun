package usecases

import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../domain/hold"
import "../domain/weapon"
import "../jsondoc"

// Hold item: an item prepared once (NAME.hold_item.json), a motion as Movie
// Maker hands it over (motion.json with motion.f32 beside it), what is set for
// it (hold.json) and the result (result.json with result.f32). They lie in one
// folder, which the window and Movie Maker both watch.

HOLD_ITEM_EXTENSION :: ".hold_item.json"
HOLD_VERSION :: 1
// Written once something is set that Toolgun before 0.1.49 would leave out.
@(private = "file")
HOLD_VERSION_MORE :: 2
// Raised when the hands on an item are found in a better way: one prepared
// before is prepared again when it is used.
HOLD_GRIP :: 2

Hold_Item :: struct {
	name:    string,
	// The file or model it was made from, and the one its shape is read from:
	// the same, or a GLB made of it that lies beside the item's file.
	source:  string,
	mesh:    string,
	kind:    string,
	grip:    int,
	// Its hands were corrected by someone.
	kept:    bool,
	// From the model's own space to the space the hands are in.
	placed:  weapon.XForm,
	held:    [weapon.Character_Kind]hold.Item,
	has:     bit_set[weapon.Character_Kind],
	// What is done with it, and whether it is taken the other way round.
	what:    hold.What,
	round:   bool,
	notes:   []string,
	// What s&box says of it can move by itself.
	parts:   []Hold_Part,
}

Hold_Part :: struct {
	name: string,
	// Where it is fixed, in the space the hands are in.
	at:   weapon.Vec3,
}

// ---- preparing an item ----

// A thing at least this thick, in, is carried between two flat hands.
@(private = "file")
BOX_THICKNESS :: f32(6.5)

// to is the item's file; what has to be made of the model is written beside it.
hold_item_prepare :: proc(s: Services, path, to: string, use: Maybe(hold.Use_Kind) = nil, type: Maybe(weapon.Weapon_Type) = nil, allocator := context.allocator, engine := "", what := hold.What.None, round := false) -> (item: Hold_Item, error: string) {
	context.allocator = allocator
	item.what, item.round = what, round
	item.name = strings.clone(filepath.stem(path))
	item.grip = HOLD_GRIP
	item.source = s.files.absolute_path(path, allocator)
	item.mesh = item.source
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".fbx", ".glb", ".gltf":
	case:
		conversion: Conversion
		lower := strings.to_lower(path, context.temp_allocator)
		if compiled := strings.has_suffix(lower, ".vmdl_c"); compiled {
			// s&box's own things come without their sources.
			found: bool
			conversion.source, found, error = compiled_model_reading(s, path[:len(path) - 2], context.temp_allocator)
			if error == "" && !found {
				error = fmt.tprintf("Cannot read %s.", filepath.base(path))
			}
		} else {
			conversion.source, error = retarget_open(s, path, context.temp_allocator, engine, static_meshes = true)
		}
		if error != "" {
			return item, strings.clone(error)
		}
		if strings.has_suffix(lower, ".vmdl") || strings.has_suffix(lower, ".vmdl_c") {
			// Whatever its mesh files say, a model is in inches.
			conversion.source.skeleton.unit_meters = .0254
		}
		conversion.textures_from = path
		conversion.materials = convert_source_materials(conversion.source, nil, &conversion.embedded)
		item.mesh = strings.concatenate({strings.trim_suffix(s.files.absolute_path(to, context.temp_allocator), HOLD_ITEM_EXTENSION), "_held.glb"})
		if _, write_error := convert_write(s, &conversion, {to = item.mesh, no_clips = true, overwrite = true}, context.temp_allocator); write_error != "" {
			return item, strings.clone(write_error)
		}
	}
	notes := make([dynamic]string)
	for kind in weapon.Character_Kind {
		session, open_error := weapon_open(s, {path = item.mesh, character = kind, scale = 1, type = type}, context.temp_allocator)
		if open_error != "" {
			return item, strings.clone(open_error)
		}
		a := session.analysis
		if !session.has_rig || !session.rig.has_left {
			return item, "The character has no hands to hold with."
		}
		if session.setup.type == .Melee {
			weapon_solve_both(session)
		}
		item.placed = {a.canonical_offset, a.model_to_canonical}
		out := &item.held[kind]
		out.low, out.high = a.weapon_bounds.min, a.weapon_bounds.max
		size := out.high - out.low
		t := session.setup.type
		firearm := weapon.is_firearm(t)
		item.kind = strings.clone(weapon.weapon_type_name(t))
		right, left := &session.rig.right, &session.rig.left
		if !firearm && t != .Melee && min(size.x, size.y, size.z) > BOX_THICKNESS {
			item.kind = "Box"
			between_palms(out, right, left)
			out.use, out.heavy = .Chest, true
			out.use_at = {out.low.x, 0, (out.low.z + out.high.z) / 2}
		} else if session.has_grip {
			main := session.grip.right
			if session.grip.right_request.weapon != nil && (firearm || t == .Melee) {
				along, known := weapon.rewrap(&session.grip.right_request, session.analysis, &main)
				if known {
					out.has_trigger = true
					out.along = {.Right = along, .Left = mirrored(&along, right, left)}
				}
			}
			out.hands[.Main][.Right] = main
			out.hands[.Main][.Left] = mirrored(&main, right, left)
			out.has[.Main] = true
			if support, ok := session.grip.left.?; ok {
				out.hands[.Support][.Left] = support
				out.hands[.Support][.Right] = mirrored(&support, left, right)
				out.has[.Support] = true
				if t != .Pistol && t != .Revolver {
					slide_range(out, left, right, firearm)
				}
			}
			out.sight = {0, 0, out.high.z}
			if firearm {
				eye, _, _ := weapon_eye(session)
				out.sight = {eye.pos.x, eye.pos.y, eye.pos.z}
				#partial switch t {
				case .Pistol, .Revolver:
					out.use = .Eyes
				case .Rifle, .Smg, .Shotgun, .Sniper:
					out.use = .Shoulder
				}
				out.use_at = {out.low.x, 0, a.bore_start.z - 1.5}
			}
		}
		if k, chosen := use.?; chosen && k != out.use {
			out.use = k
			if k != .Shoulder && k != .Chest {
				// A rim, a mouthpiece, an earpiece: its top, on the near side.
				out.use_at = {out.low.x * .5, 0, out.high.z}
			}
		}
		if what == .Carry_Both {
			between_palms(out, right, left)
			out.heavy, out.has_trigger = true, false
		}
		if what != .None {
			bvh := weapon.weapon_bvh(a)
			hold.take_up(out, what, &bvh, &session.rig, weapon.rotate(item.placed.rot, {0, 0, 1}), weapon.rotate(item.placed.rot, {0, -1, 0}), round)
			if what == .Carry_Both {
				out.heavy = true
			}
		}
		if !out.has[.Main] {
			append(&notes, fmt.aprintf("No place for a hand was found for the %s.", weapon.CHARACTER_NAMES[kind]))
			continue
		}
		item.has += {kind}
	}
	item.notes = notes[:]
	if item.has == {} {
		return item, "No place for a hand was found on this item."
	}
	return item, ""
}

// Sets the item that lies at path up for what is done with it, as a tile of the
// window or --action does. The motion then says when: what was set by hand for
// one that is done otherwise goes.
hold_item_take_up :: proc(s: Services, path: string, what: hold.What, round := false, allocator := context.allocator, engine := "") -> (item: Hold_Item, error: string) {
	old: Hold_Item
	if old, error = hold_item_read(s, path, allocator); error != "" {
		return
	}
	// Of what it was made of, it is made again; a model made of it is enough.
	from := s.files.kind(old.source) == .File ? old.source : old.mesh
	if item, error = hold_item_prepare(s, from, path, allocator = allocator, engine = engine, what = what, round = round); error != "" {
		return
	}
	item.name, item.source, item.parts = old.name, old.source, old.parts
	if !s.files.write_file(path, transmute([]byte)hold_item_text(&item, context.temp_allocator)) {
		error = fmt.aprintf("Cannot write %s.", path, allocator = allocator)
	}
	return
}

// What a document keeps when its item is used for something else: the pieces
// are found again and the hands are where the new grip has them.
hold_document_renew :: proc(d: ^hold.Document) {
	d.blocks, d.moments = nil, nil
	d.adjust = {}
	d.front, d.upright = 0, nil
}

// The same hold by the other hand: everything mirrored across the item's
// middle, left for right.
@(private = "file")
mirrored :: proc(pose: ^weapon.Hand_Pose, from, to: ^weapon.Hand_Rig) -> weapon.Hand_Pose {
	flip :: proc(v: weapon.Vec3) -> weapon.Vec3 {return {v.x, -v.y, v.z}}
	out := pose^
	fingers := flip(weapon.rotate(pose.wrist.rot, from.finger_direction))
	palm := flip(weapon.rotate(pose.wrist.rot, from.palm_normal))
	out.wrist.rot = weapon.q_normalize(weapon.q_mul(weapon.from_axes(fingers, palm), weapon.conj(weapon.from_axes(to.finger_direction, to.palm_normal))))
	out.wrist.pos = flip(weapon.transform_point(pose.wrist, from.palm_center)) - weapon.rotate(out.wrist.rot, to.palm_center)
	for &s in out.spread {
		s = -s
	}
	// The thumb's twist towards the palm turns the same way on both hands in a
	// pose; mirrored it turns the other way, and its spread makes up for that.
	out.thumb_opposition = -pose.thumb_opposition
	out.spread[.Thumb] += from.side == .Right ? pose.thumb_opposition : -pose.thumb_opposition
	return out
}

// Flat palms on its two sides, fingers forward and a little under it.
@(private = "file")
between_palms :: proc(item: ^hold.Item, right, left: ^weapon.Hand_Rig) {
	place :: proc(item: ^hold.Item, rig: ^weapon.Hand_Rig) -> weapon.Hand_Pose {
		side: f32 = rig.side == .Left ? 1 : -1
		edge := side > 0 ? item.high.y : item.low.y
		palm := weapon.Vec3{item.low.x + (item.high.x - item.low.x) * .45, edge + side * rig.hand_length * .07, item.low.z + (item.high.z - item.low.z) * .35}
		p := weapon.hand_pose_open(rig, {})
		p.wrist.rot = weapon.q_normalize(weapon.q_mul(weapon.from_axes(weapon.normalize(weapon.Vec3{1, 0, -.35}), {0, -side, 0}), weapon.conj(weapon.from_axes(rig.finger_direction, rig.palm_normal))))
		p.wrist.pos = palm - weapon.rotate(p.wrist.rot, rig.palm_center)
		for kind in p.has {
			for &f in p.flex[kind] {
				f = kind == .Thumb ? .05 : .12
			}
		}
		return p
	}
	item.hands[.Main][.Right], item.hands[.Main][.Left] = place(item, right), place(item, left)
	item.hands[.Support] = item.hands[.Main]
	item.has = {.Main = true, .Support = true}
}

// How far the support hand may go along a barrel or a handle.
@(private = "file")
slide_range :: proc(item: ^hold.Item, left, right: ^weapon.Hand_Rig, firearm: bool) {
	main := weapon.transform_point(item.hands[.Main][.Right].wrist, right.palm_center).x
	support := weapon.transform_point(item.hands[.Support][.Left].wrist, left.palm_center).x
	length := item.high.x - item.low.x
	width := left.palm_width
	low, high := support - 3, support + 3
	if firearm {
		low, high = max(low, main + width * 1.6), min(high, item.high.x - length * .2)
	} else {
		// Hands next to each other on a handle do not overlap.
		if support < main {
			high = min(high, main - width)
			low = max(low, item.low.x + width / 2)
		} else {
			low = max(low, main + width)
		}
	}
	item.slide = {min(low - support, 0), max(high - support, 0)}
}

// ---- files ----

@(private = "file")
put :: proc(b: ^strings.Builder, values: ..f32) {
	strings.write_byte(b, '[')
	for v, i in values {
		if i > 0 {
			strings.write_string(b, ", ")
		}
		fmt.sbprintf(b, "%v", abs(v) < 1e-7 ? 0 : v)
	}
	strings.write_byte(b, ']')
}

@(private)
put_json_text :: proc(b: ^strings.Builder, text: string) {
	strings.write_string(b, jsondoc.to_string(text, context.temp_allocator))
}

@(private = "file")
put_xform :: proc(b: ^strings.Builder, x: weapon.XForm) {
	put(b, x.pos.x, x.pos.y, x.pos.z, x.rot.x, x.rot.y, x.rot.z, x.rot.w)
}

hold_item_text :: proc(item: ^Hold_Item, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "{{\n  \"Version\": %d,\n  \"Grip\": %d,\n  \"Kept\": %d,\n", HOLD_VERSION, item.grip, item.kept ? 1 : 0)
	if item.what != .None {
		fmt.sbprintf(&b, "  \"Action\": \"%s\",\n  \"Round\": %d,\n", hold.WHATS[item.what].id, item.round ? 1 : 0)
	}
	strings.write_string(&b, "  \"Name\": ")
	put_json_text(&b, item.name)
	strings.write_string(&b, ",\n  \"Source\": ")
	put_json_text(&b, item.source)
	strings.write_string(&b, ",\n  \"Mesh\": ")
	put_json_text(&b, item.mesh)
	strings.write_string(&b, ",\n  \"Kind\": ")
	put_json_text(&b, item.kind)
	strings.write_string(&b, ",\n  \"Placed\": ")
	put_xform(&b, item.placed)
	strings.write_string(&b, ",\n  \"Held\": {")
	first := true
	for kind in item.has {
		h := &item.held[kind]
		fmt.sbprintf(&b, "%s\n    \"%s\": {{\n      \"Slide\": ", first ? "" : ",", weapon.CHARACTER_NAMES[kind])
		first = false
		put(&b, h.slide[0], h.slide[1])
		fmt.sbprintf(&b, ",\n      \"Hands\": %d,\n      \"Use\": \"%s\",\n      \"UseAt\": ", h.heavy ? 2 : 1, hold.USE_IDS[h.use])
		put(&b, h.use_at.x, h.use_at.y, h.use_at.z)
		if h.what != .None {
			for side in weapon.Side {
				q := h.use_turn[side]
				strings.write_string(&b, side == .Left ? ",\n      \"UseTurnLeft\": " : ",\n      \"UseTurnRight\": ")
				put(&b, q.x, q.y, q.z, q.w)
			}
			strings.write_string(&b, ",\n      \"UseOff\": ")
			put(&b, h.use_off.x, h.use_off.y, h.use_off.z)
		}
		strings.write_string(&b, ",\n      \"Sight\": ")
		put(&b, h.sight.x, h.sight.y, h.sight.z)
		strings.write_string(&b, ",\n      \"Low\": ")
		put(&b, h.low.x, h.low.y, h.low.z)
		strings.write_string(&b, ",\n      \"High\": ")
		put(&b, h.high.x, h.high.y, h.high.z)
		for side in weapon.Side {
			name := side == .Left ? "Left" : "Right"
			if h.has[.Main] {
				hand_put(&b, "Main", name, &h.hands[.Main][side])
			}
			if h.has[.Support] {
				hand_put(&b, "Support", name, &h.hands[.Support][side])
			}
			if h.has_trigger {
				hand_put(&b, "Along", name, &h.along[side])
			}
		}
		strings.write_string(&b, "\n    }")
	}
	strings.write_string(&b, "\n  }\n}\n")
	return strings.to_string(b)
}

@(private = "file")
hand_put :: proc(b: ^strings.Builder, spot, side: string, p: ^weapon.Hand_Pose) {
	fmt.sbprintf(b, ",\n      \"%s%s\": {{\"Wrist\": ", spot, side)
	put_xform(b, p.wrist)
	strings.write_string(b, ", \"Fingers\": [")
	for kind, i in weapon.Finger_Kind {
		if i > 0 {
			strings.write_string(b, ", ")
		}
		put(b, kind in p.has ? f32(p.flex_count[kind]) : 0, p.flex[kind][0], p.flex[kind][1], p.flex[kind][2], p.spread[kind])
	}
	fmt.sbprintf(b, "], \"Thumb\": %v}}", p.thumb_opposition)
}

// Whether it is there, and whether it can be read.
@(private = "file")
hand_read :: proc(h: jsondoc.Object, spot: string, side: weapon.Side) -> (pose: weapon.Hand_Pose, has, ok: bool) {
	p_value, _ := jsondoc.get(h, fmt.tprintf("%s%s", spot, side == .Left ? "Left" : "Right"))
	p, is := p_value.(jsondoc.Object)
	if !is {
		return pose, false, true
	}
	pose.wrist = xform_of(p, "Wrist") or_return
	fingers_value, _ := jsondoc.get(p, "Fingers")
	fingers, _ := fingers_value.(jsondoc.Array)
	if len(fingers) != len(weapon.Finger_Kind) {
		return
	}
	for finger, i in weapon.Finger_Kind {
		f: [5]f32
		if !floats_of(fingers[i], f[:]) {
			return
		}
		if count := int(f[0]); count >= 1 && count <= 3 {
			pose.has += {finger}
			pose.flex_count[finger] = count
			pose.flex[finger] = {f[1], f[2], f[3]}
			pose.spread[finger] = f[4]
		}
	}
	pose.thumb_opposition = number(p, "Thumb", 0)
	return pose, true, true
}

@(private = "file")
floats :: proc(o: jsondoc.Object, key: string, out: []f32) -> bool {
	v, _ := jsondoc.get(o, key)
	return floats_of(v, out)
}

@(private = "file")
floats_of :: proc(v: jsondoc.Value, out: []f32) -> bool {
	a, ok := v.(jsondoc.Array)
	if !ok || len(a) != len(out) {
		return false
	}
	for x, i in a {
		n := x.(jsondoc.Number) or_return
		out[i] = strconv.parse_f32(string(n)) or_return
		if math.is_nan(out[i]) || math.is_inf(out[i]) {
			return false
		}
	}
	return true
}

@(private)
number :: proc(o: jsondoc.Object, key: string, fallback: f32) -> f32 {
	v, _ := jsondoc.get(o, key)
	n, ok := v.(jsondoc.Number)
	if !ok {
		return fallback
	}
	x, parsed := strconv.parse_f32(string(n))
	return parsed && !math.is_nan(x) && !math.is_inf(x) ? x : fallback
}

@(private)
text_of :: proc(o: jsondoc.Object, key: string) -> string {
	v, _ := jsondoc.get(o, key)
	return v.(string) or_else ""
}

@(private)
xform_of :: proc(o: jsondoc.Object, key: string) -> (x: weapon.XForm, ok: bool) {
	f: [7]f32
	floats(o, key, f[:]) or_return
	return {{f[0], f[1], f[2]}, weapon.q_normalize(weapon.quat(f[3], f[4], f[5], f[6]))}, true
}

@(private)
read_object :: proc(s: Services, path: string) -> (o: jsondoc.Object, error: string) {
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return nil, fmt.tprintf("Cannot read %s.", path)
	}
	value, parse_error, parsed := jsondoc.parse(string(data), context.temp_allocator)
	if !parsed {
		return nil, fmt.tprintf("%s: %s", filepath.base(path), parse_error)
	}
	object, is := value.(jsondoc.Object)
	if !is {
		return nil, fmt.tprintf("%s is not a Hold item file.", filepath.base(path))
	}
	if number(object, "Version", 0) > HOLD_VERSION_MORE {
		return nil, fmt.tprintf("%s was made by a newer Toolgun. Update Toolgun.", filepath.base(path))
	}
	return object, ""
}

// Written by s&box beside the item. Nothing is wrong without it.
@(private = "file")
hold_parts_read :: proc(s: Services, path: string, placed: weapon.XForm) -> []Hold_Part {
	beside := fmt.tprintf("%s.parts.json", strings.trim_suffix(path, ".hold_item.json"))
	if s.files.kind(beside) != .File {
		return nil
	}
	o, error := read_object(s, beside)
	list, _ := jsondoc.get(o, "Parts")
	if error != "" {
		return nil
	}
	parts := make([dynamic]Hold_Part)
	for value in list.(jsondoc.Array) or_else nil {
		at: [3]f32
		if part, is := value.(jsondoc.Object); is && text_of(part, "Name") != "" && floats(part, "At", at[:]) {
			append(&parts, Hold_Part{strings.clone(text_of(part, "Name")), weapon.transform_point(placed, at)})
		}
	}
	return parts[:]
}

hold_item_read :: proc(s: Services, path: string, allocator := context.allocator) -> (item: Hold_Item, error: string) {
	o, read_error := read_object(s, path)
	if read_error != "" {
		return item, strings.clone(read_error, allocator)
	}
	context.allocator = allocator
	broken := fmt.aprintf("%s is damaged. Prepare the item again.", filepath.base(path))
	item.name, item.source, item.kind = strings.clone(text_of(o, "Name")), strings.clone(text_of(o, "Source")), strings.clone(text_of(o, "Kind"))
	item.mesh = strings.clone(text_of(o, "Mesh"))
	item.grip = int(number(o, "Grip", 1))
	item.kept = number(o, "Kept", 0) > 0
	item.what, _ = hold.what_from(text_of(o, "Action"))
	item.round = number(o, "Round", 0) > 0
	// Moved with its project.
	if s.files.kind(item.mesh) != .File {
		if beside := join({filepath.dir(path), filepath.base(item.mesh)}, context.temp_allocator); s.files.kind(beside) == .File {
			item.mesh = strings.clone(beside)
		}
	}
	ok: bool
	if item.placed, ok = xform_of(o, "Placed"); !ok {
		return item, broken
	}
	item.parts = hold_parts_read(s, path, item.placed)
	held_value, _ := jsondoc.get(o, "Held")
	for m in held_value.(jsondoc.Object) or_else nil {
		kind, known := weapon.character_kind_from(m.key)
		h, is := m.value.(jsondoc.Object)
		if !known || !is {
			continue
		}
		out := &item.held[kind]
		v: [3]f32
		out.heavy = number(h, "Hands", 1) >= 2
		if !floats(h, "Slide", out.slide[:]) {
			return item, broken
		}
		for part in ([?]struct {
				key: string,
				to:  ^weapon.Vec3,
			}{{"UseAt", &out.use_at}, {"Sight", &out.sight}, {"Low", &out.low}, {"High", &out.high}}) {
			if !floats(h, part.key, v[:]) {
				return item, broken
			}
			part.to^ = v
		}
		for id, use in hold.USE_IDS {
			if id == text_of(h, "Use") {
				out.use = use
			}
		}
		if item.what != .None {
			turns: [weapon.Side][4]f32
			if floats(h, "UseTurnLeft", turns[.Left][:]) && floats(h, "UseTurnRight", turns[.Right][:]) && floats(h, "UseOff", v[:]) {
				out.what, out.use_off = item.what, v
				for q, side in turns {
					out.use_turn[side] = weapon.q_normalize(weapon.quat(q[0], q[1], q[2], q[3]))
				}
			}
		}
		for side in weapon.Side {
			main, has_main, main_ok := hand_read(h, "Main", side)
			support, has_support, support_ok := hand_read(h, "Support", side)
			along, has_along, along_ok := hand_read(h, "Along", side)
			if !main_ok || !support_ok || !along_ok {
				return item, broken
			}
			out.hands[.Main][side], out.hands[.Support][side], out.along[side] = main, support, along
			// Both hands or none.
			out.has[.Main] = has_main && (side == .Right || out.has[.Main])
			out.has[.Support] = has_support && (side == .Right || out.has[.Support])
			out.has_trigger = has_along && (side == .Right || out.has_trigger)
		}
		if out.has[.Main] {
			item.has += {kind}
		}
	}
	if item.has == {} {
		return item, broken
	}
	return item, ""
}

// ---- a motion and what is set for it ----

Hold_Session :: struct {
	folder:    string,
	title:     string,
	motion:    hold.Motion,
	rig:       weapon.Character_Rig,
	character: weapon.Character_Kind,
	// Movie Maker's bone order to the skeleton's.
	order:     []int,
	// What the character wears and is, as the engine names the models.
	models:    []string,
	// The character's body groups that show, 0 for its own.
	groups:    u64,
	item_path: string,
	item:      Hold_Item,
	document:  hold.Document,
	// A second item, for the hand the first one leaves free; no path is none.
	other:     Hold_Other,
	// Where the two are in the scene when nothing carries them, as models.
	lies:      [2]Maybe(weapon.XForm),
	// The hand the item hangs from in the scene.
	fallback:  hold.Side,
	// The name of the folder of who carries the item too, "" for nobody.
	with:      string,
	// Raised with every change, by whoever makes it.
	revision:  int,
	// How often hands were kept with an item.
	kept:      int,
}

Hold_Other :: struct {
	item_path: string,
	item:      Hold_Item,
	document:  hold.Document,
}

// Both items in one motion: motion and changed are of the two together.
Hold_Result :: struct {
	using first: hold.Result,
	other:       hold.Result,
	has_other:   bool,
	// The motion of who carries it too, for their folder.
	with:        Hold_Session,
}

hold_session_read :: proc(s: Services, folder: string, allocator := context.allocator) -> (session: Hold_Session, error: string) {
	o, read_error := read_object(s, join({folder, "motion.json"}, context.temp_allocator))
	if read_error != "" {
		return session, strings.clone(read_error, allocator)
	}
	context.allocator = allocator
	session.folder = strings.clone(folder)
	session.title = strings.clone(text_of(o, "Title"))
	damaged := "The motion from Movie Maker is damaged. Send it again."
	bones_value, _ := jsondoc.get(o, "Bones")
	bones, _ := bones_value.(jsondoc.Array)
	frames := int(number(o, "Frames", 0))
	session.motion.fps = number(o, "Fps", 0)
	if len(bones) == 0 || frames < 1 || frames > 200_000 || session.motion.fps < 1 {
		return session, damaged
	}
	defs := make([]weapon.Bone_Def, len(bones), context.temp_allocator)
	for v, i in bones {
		b, _ := v.(jsondoc.Object)
		rest, ok := xform_of(b, "Rest")
		if !ok {
			return session, damaged
		}
		defs[i] = {strings.clone(text_of(b, "Name")), strings.clone(text_of(b, "Parent")), rest}
	}
	session.motion.skeleton = new(weapon.Skeleton)
	if session.motion.skeleton^, error = weapon.skeleton_create(defs); error != "" {
		return
	}
	session.order = make([]int, len(defs))
	for d, i in defs {
		session.order[i] = weapon.index_of(session.motion.skeleton^, d.name)
	}
	data, read := s.files.read_file(join({folder, "motion.f32"}, context.temp_allocator), context.temp_allocator)
	if !read || len(data) != frames * len(defs) * 28 {
		return session, damaged
	}
	session.motion.frames = frames
	session.motion.locals = make([]weapon.XForm, frames * len(defs))
	for i in 0 ..< frames {
		for d in 0 ..< len(defs) {
			x := xform_from(data[(i * len(defs) + d) * 28:])
			if !weapon.finite3(x.pos) {
				return session, damaged
			}
			session.motion.locals[i * len(defs) + session.order[d]] = x
		}
	}
	session.character = .Human
	if kind, known := weapon.character_kind_from(text_of(o, "Character")); known {
		session.character = kind
	}
	ok: bool
	if session.rig, ok = weapon.character_rig_from(session.motion.skeleton, session.character == .Citizen); !ok || !session.rig.has_left {
		return session, "Toolgun finds no two hands with fingers on this character, so it cannot hold an item."
	}
	session.motion.wide = session.character == .Citizen ? 1.45 : 1
	session.fallback = text_of(o, "HangsFrom") == "left" ? .Left : .Right
	models_value, _ := jsondoc.get(o, "Models")
	models := make([dynamic]string)
	for m in models_value.(jsondoc.Array) or_else nil {
		if name, is := m.(string); is {
			append(&models, strings.clone(name))
		}
	}
	session.models = models[:]
	session.groups, _ = strconv.parse_u64(text_of(o, "BodyGroups"))
	session.item_path = strings.clone(text_of(o, "Item"))
	session.document, session.other.document = hold.DOCUMENT_DEFAULT, hold.DOCUMENT_DEFAULT
	error = hold_document_load(s, &session)
	return
}

@(private)
xform_from :: proc(data: []byte) -> weapon.XForm {
	f: [7]f32
	for &v, i in f {
		v, _ = endian.get_f32(data[i * 4:], .Little)
	}
	return {{f[0], f[1], f[2]}, weapon.q_normalize(weapon.quat(f[3], f[4], f[5], f[6]))}
}

@(private = "file")
adjust_read :: proc(v: jsondoc.Value) -> (a: hold.Adjust) {
	o, ok := v.(jsondoc.Object)
	if !ok {
		return
	}
	three :: proc(o: jsondoc.Object, key: string) -> weapon.Vec3 {
		f: [3]f32
		return floats(o, key, f[:]) ? f : {}
	}
	a.move, a.turn = three(o, "Move"), three(o, "Turn")
	a.trigger, _ = id_of(hold.TRIGGER_IDS, text_of(o, "Trigger"))
	for side in hold.Side {
		name := side == .Left ? "Left" : "Right"
		h_value, _ := jsondoc.get(o, name)
		h, _ := h_value.(jsondoc.Object)
		a.hands[side] = {move = three(h, "Move"), turn = three(h, "Turn"), close = number(h, "Close", 0)}
		each: [len(weapon.Finger_Kind)]f32
		if floats(h, "Fingers", each[:]) {
			for kind, i in weapon.Finger_Kind {
				a.hands[side].fingers[kind] = each[i]
			}
		}
		a.elbows[side] = number(h, "Elbow", 0)
	}
	return
}

@(private = "file")
adjust_put :: proc(b: ^strings.Builder, a: hold.Adjust) {
	strings.write_string(b, "{\"Move\": ")
	put(b, a.move.x, a.move.y, a.move.z)
	strings.write_string(b, ", \"Turn\": ")
	put(b, a.turn.x, a.turn.y, a.turn.z)
	for side in hold.Side {
		h := a.hands[side]
		fmt.sbprintf(b, ", \"%s\": {{\"Move\": ", side == .Left ? "Left" : "Right")
		put(b, h.move.x, h.move.y, h.move.z)
		strings.write_string(b, ", \"Turn\": ")
		put(b, h.turn.x, h.turn.y, h.turn.z)
		fmt.sbprintf(b, ", \"Close\": %v, \"Elbow\": %v, \"Fingers\": ", h.close, a.elbows[side])
		put(b, h.fingers[.Thumb], h.fingers[.Index], h.fingers[.Middle], h.fingers[.Ring], h.fingers[.Pinky])
		strings.write_string(b, "}")
	}
	fmt.sbprintf(b, ", \"Trigger\": \"%s\"", hold.TRIGGER_IDS[a.trigger])
	strings.write_string(b, "}")
}

// hold.json into the session; without one the automatic result is used.
hold_document_load :: proc(s: Services, session: ^Hold_Session, allocator := context.allocator) -> (error: string) {
	path := join({session.folder, "hold.json"}, context.temp_allocator)
	if s.files.kind(path) != .File {
		return ""
	}
	o, read_error := read_object(s, path)
	if read_error != "" {
		return strings.clone(read_error, allocator)
	}
	context.allocator = allocator
	if session.document, error = document_read(o); error != "" {
		return
	}
	session.revision, session.kept = int(number(o, "Revision", 0)), int(number(o, "Kept", 0))
	if item := text_of(o, "Item"); item != "" {
		session.item_path = item_beside(s, session.folder, item)
	}
	session.with = strings.clone(text_of(o, "With"))
	session.lies = {}
	if x, known := xform_of(o, "Lies"); known {
		session.lies[0] = x
	}
	session.other.item_path = ""
	other_value, _ := jsondoc.get(o, "Other")
	if other, is := other_value.(jsondoc.Object); is {
		if session.other.document, error = document_read(other); error != "" {
			return
		}
		session.other.item_path = item_beside(s, session.folder, text_of(other, "Item"))
		if x, known := xform_of(other, "Lies"); known {
			session.lies[1] = x
		}
	}
	return ""
}

// Where it was, or beside the motion when it moved with its project.
@(private = "file")
item_beside :: proc(s: Services, folder, item: string) -> string {
	if item != "" && s.files.kind(item) != .File {
		if beside := join({filepath.dir(folder), "items", filepath.base(item)}, context.temp_allocator); s.files.kind(beside) == .File {
			return strings.clone(beside)
		}
	}
	return strings.clone(item)
}

@(private = "file")
side_of :: proc(o: jsondoc.Object, key: string) -> Maybe(hold.Side) {
	switch text_of(o, key) {
	case "left":
		return .Left
	case "right":
		return .Right
	}
	return nil
}

@(private = "file")
id_of :: proc(ids: [$E]string, id: string) -> (value: E, ok: bool) {
	for name, v in ids {
		if name == id {
			return v, true
		}
	}
	return
}

@(private = "file")
objects :: proc(o: jsondoc.Object, key: string) -> []jsondoc.Object {
	value, _ := jsondoc.get(o, key)
	out := make([dynamic]jsondoc.Object, context.temp_allocator)
	for v in value.(jsondoc.Array) or_else nil {
		if row, is := v.(jsondoc.Object); is {
			append(&out, row)
		}
	}
	return out[:]
}

@(private = "file")
document_read :: proc(o: jsondoc.Object) -> (d: hold.Document, error: string) {
	three :: proc(o: jsondoc.Object, key: string) -> weapon.Vec3 {
		f: [3]f32
		return floats(o, key, f[:]) ? f : {}
	}
	d = hold.DOCUMENT_DEFAULT
	d.main = side_of(o, "Main")
	d.calm, d.weight, d.head = clamp(number(o, "Calm", d.calm), 0, 1), clamp(number(o, "Weight", d.weight), 0, 1), clamp(number(o, "Head", d.head), 0, 1)
	d.front = clamp(number(o, "Front", 0), -20, 20)
	if upright := number(o, "Upright", -1); upright >= 0 {
		d.upright = min(upright, 1)
	}
	adjust, _ := jsondoc.get(o, "Adjust")
	d.adjust = adjust_read(adjust)
	blocks := make([dynamic]hold.Block)
	end: f32
	for b in objects(o, "Blocks") {
		block := hold.Block{from = end, to = number(b, "To", 0), ease = clamp(number(b, "Ease", hold.EASE_DEFAULT), 0, 5), sure = number(b, "Sure", 1)}
		known: bool
		block.kind, known = id_of(hold.BLOCK_KIND_IDS, text_of(b, "Kind"))
		if !known || block.to <= end {
			return d, "hold.json has a block that makes no sense."
		}
		block.rest, _ = id_of(hold.REST_IDS, text_of(b, "Rest"))
		own, _ := jsondoc.get(b, "Adjust")
		block.adjust = adjust_read(own)
		append(&blocks, block)
		end = block.to
	}
	d.blocks = blocks[:]
	moments := make([dynamic]hold.Moment)
	for m in objects(o, "Moments") {
		own, _ := jsondoc.get(m, "Adjust")
		append(&moments, hold.Moment{number(m, "At", 0), max(number(m, "Width", .3), 0), adjust_read(own)})
	}
	d.moments = moments[:]
	actions := make([dynamic]hold.Action)
	for a in objects(o, "Actions") {
		action := hold.Action{at = number(a, "At", 0), stay = clamp(number(a, "Stay", .2), 0, 60), ease = clamp(number(a, "Ease", .3), 0, 5), spot = three(a, "Spot"), out = three(a, "Out"), turn = three(a, "Turn"), close = number(a, "Close", 0), group = int(number(a, "Group", 0))}
		action.side = side_of(a, "Side").? or_else .Left
		action.place, _ = id_of(hold.PLACE_IDS, text_of(a, "Place"))
		append(&actions, action)
	}
	slice.stable_sort_by(actions[:], proc(a, b: hold.Action) -> bool {return a.at < b.at})
	d.actions = actions[:]
	parts := make([dynamic]hold.Part_Move)
	for m in objects(o, "Parts") {
		append(&parts, hold.Part_Move{strings.clone(text_of(m, "Part")), number(m, "At", 0), clamp(number(m, "Stay", .1), 0, 600), clamp(number(m, "Ease", .08), 0, 5), three(m, "Move"), three(m, "Turn"), side_of(m, "Hand"), int(number(m, "Group", 0))})
	}
	d.parts = parts[:]
	return d, ""
}

@(private = "file")
is_new :: proc(d: ^hold.Document) -> bool {
	fingers :: proc(a: ^hold.Adjust) -> bool {
		return a.trigger != .Auto || a.hands[.Left].fingers != {} || a.hands[.Right].fingers != {}
	}
	for &b in d.blocks {
		if b.rest != .Fall || fingers(&b.adjust) {
			return true
		}
	}
	for &m in d.moments {
		if fingers(&m.adjust) {
			return true
		}
	}
	return len(d.actions) + len(d.parts) > 0 || d.upright != nil || fingers(&d.adjust)
}

hold_document_text :: proc(session: ^Hold_Session, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "{{\n  \"Version\": %d,\n  \"Revision\": %d,\n  \"Kept\": %d,\n  \"Item\": ", session.with != "" || session.other.item_path != "" || is_new(&session.document) ? HOLD_VERSION_MORE : HOLD_VERSION, session.revision, session.kept)
	lies_put :: proc(b: ^strings.Builder, lies: Maybe(weapon.XForm)) {
		if x, known := lies.?; known {
			strings.write_string(b, ",\n  \"Lies\": ")
			put_xform(b, x)
		}
	}
	put_json_text(&b, session.item_path)
	lies_put(&b, session.lies[0])
	if session.with != "" {
		strings.write_string(&b, ",\n  \"With\": ")
		put_json_text(&b, session.with)
	}
	document_put(&b, &session.document)
	if session.other.item_path != "" {
		strings.write_string(&b, ",\n  \"Other\": {\n  \"Item\": ")
		put_json_text(&b, session.other.item_path)
		lies_put(&b, session.lies[1])
		document_put(&b, &session.other.document)
		strings.write_string(&b, "\n  }")
	}
	strings.write_string(&b, "\n}\n")
	return strings.to_string(b)
}

@(private = "file")
document_put :: proc(b: ^strings.Builder, d: ^hold.Document) {
	hand :: proc(side: hold.Side) -> string {return side == .Left ? "left" : "right"}
	three :: proc(b: ^strings.Builder, key: string, v: weapon.Vec3) {
		fmt.sbprintf(b, ", \"%s\": ", key)
		put(b, v.x, v.y, v.z)
	}
	// One row a line.
	row :: proc(b: ^strings.Builder, i: int) {strings.write_string(b, i > 0 ? ",\n    " : "\n    ")}
	if main, set := d.main.?; set {
		fmt.sbprintf(b, ",\n  \"Main\": \"%s\"", hand(main))
	}
	if upright, set := d.upright.?; set {
		fmt.sbprintf(b, ",\n  \"Upright\": %v", upright)
	}
	fmt.sbprintf(b, ",\n  \"Calm\": %v,\n  \"Weight\": %v,\n  \"Head\": %v,\n  \"Front\": %v,\n  \"Adjust\": ", d.calm, d.weight, d.head, d.front)
	adjust_put(b, d.adjust)
	strings.write_string(b, ",\n  \"Blocks\": [")
	for block, i in d.blocks {
		row(b, i)
		fmt.sbprintf(b, "{{\"To\": %v, \"Kind\": \"%s\", \"Rest\": \"%s\", \"Ease\": %v, \"Sure\": %v, \"Adjust\": ", block.to, hold.BLOCK_KIND_IDS[block.kind], hold.REST_IDS[block.rest], block.ease, block.sure)
		adjust_put(b, block.adjust)
		strings.write_string(b, "}")
	}
	strings.write_string(b, "],\n  \"Moments\": [")
	for m, i in d.moments {
		row(b, i)
		fmt.sbprintf(b, "{{\"At\": %v, \"Width\": %v, \"Adjust\": ", m.at, m.width)
		adjust_put(b, m.adjust)
		strings.write_string(b, "}")
	}
	strings.write_string(b, "],\n  \"Actions\": [")
	for a, i in d.actions {
		row(b, i)
		fmt.sbprintf(b, "{{\"At\": %v, \"Stay\": %v, \"Ease\": %v, \"Side\": \"%s\", \"Place\": \"%s\", \"Close\": %v", a.at, a.stay, a.ease, hand(a.side), hold.PLACE_IDS[a.place], a.close)
		if a.group > 0 {
			fmt.sbprintf(b, ", \"Group\": %d", a.group)
		}
		three(b, "Spot", a.spot)
		three(b, "Out", a.out)
		three(b, "Turn", a.turn)
		strings.write_string(b, "}")
	}
	strings.write_string(b, "],\n  \"Parts\": [")
	for m, i in d.parts {
		row(b, i)
		strings.write_string(b, "{\"Part\": ")
		put_json_text(b, m.part)
		fmt.sbprintf(b, ", \"At\": %v, \"Stay\": %v, \"Ease\": %v", m.at, m.stay, m.ease)
		if m.group > 0 {
			fmt.sbprintf(b, ", \"Group\": %d", m.group)
		}
		if side, set := m.hand.?; set {
			fmt.sbprintf(b, ", \"Hand\": \"%s\"", hand(side))
		}
		three(b, "Move", m.move)
		three(b, "Turn", m.turn)
		strings.write_string(b, "}")
	}
	strings.write_string(b, "]")
}

// The item where its model stands, for the scene.
hold_model_at :: proc(item: ^Hold_Item, x: weapon.XForm) -> weapon.XForm {
	return weapon.compose(x, item.placed)
}

// The hand the first of two items is in. Unless one is chosen it is the hand the
// item hangs from, so nothing else that is set moves the two.
hold_main :: proc(session: ^Hold_Session) -> hold.Side {
	return hold_main_said(&session.document).? or_else session.fallback
}

// The main hand as it is chosen, or as the holds that were set have it; nil when
// neither says.
hold_main_said :: proc(d: ^hold.Document) -> Maybe(hold.Side) {
	if d.main != nil {
		return d.main
	}
	for b in d.blocks {
		if b.kind == .Left || b.kind == .Right {
			return b.kind == .Left ? hold.Side.Left : hold.Side.Right
		}
	}
	return nil
}

// Chooses the main hand, nil for automatic. Two items change hands together,
// with all that is set for them. False when it is chosen already.
hold_main_set :: proc(session: ^Hold_Session, main: Maybe(hold.Side)) -> (changed: bool) {
	if session.document.main == main {
		return false
	}
	before := hold_main(session)
	session.document.main = main
	if session.other.item_path != "" && session.with == "" && hold_main(session) != before {
		swap_hands(&session.document)
		swap_hands(&session.other.document)
	}
	return true
}

// All that is set for one hand is for the other from now on.
@(private = "file")
swap_hands :: proc(d: ^hold.Document) {
	turn :: proc(a: ^hold.Adjust) {
		a.hands[.Left], a.hands[.Right] = a.hands[.Right], a.hands[.Left]
		a.elbows[.Left], a.elbows[.Right] = a.elbows[.Right], a.elbows[.Left]
		for &hand in a.hands {
			// Outwards stays outwards.
			hand.move.y, hand.turn.x, hand.turn.z = -hand.move.y, -hand.turn.x, -hand.turn.z
		}
	}
	turn(&d.adjust)
	for &b in d.blocks {
		b.kind = b.kind == .Left ? .Right : b.kind == .Right ? .Left : b.kind
		turn(&b.adjust)
	}
	for &m in d.moments {
		turn(&m.adjust)
	}
	for &a in d.actions {
		a.side = a.side == .Left ? .Right : .Left
		a.spot.y, a.out.y, a.turn.x, a.turn.z = -a.spot.y, -a.out.y, -a.turn.x, -a.turn.z
	}
	for &p in d.parts {
		if hand, set := p.hand.?; set {
			p.hand = hand == .Left ? .Right : .Left
		}
	}
}

hold_session_fit :: proc(s: Services, session: ^Hold_Session, allocator := context.allocator) -> (r: Hold_Result, error: string) {
	if session.item_path == "" {
		return r, "Choose an item first."
	}
	item: hold.Item
	if item, error = item_held(s, session, session.item_path, &session.item, allocator); error != "" {
		return
	}
	motion, document := session.motion, session.document
	motion.lies = lying(session, 0, &session.item)
	r.has_other = session.other.item_path != ""
	if r.has_other {
		main := hold_main(session)
		if session.with == "" {
			document.main = main
		}
		if len(document.blocks) == 0 {
			// The other hand has the other item.
			document.hands = {main}
		}
	}
	partner: hold.Partner
	if session.with != "" {
		if partner, r.with, error = partner_read(s, session, allocator); error != "" {
			return
		}
		partner.rig = &r.with.rig
		// Both hands are taken.
		r.has_other = false
	}
	if r.first, error = hold.fit(motion, &session.rig, &item, document, session.fallback, session.with != "" ? &partner : nil, allocator); error != "" || !r.has_other {
		return
	}
	if item, error = item_held(s, session, session.other.item_path, &session.other.item, allocator); error != "" {
		return
	}
	// Onto what the first one made of the motion.
	motion.locals = r.motion.locals
	motion.lies = lying(session, 1, &session.other.item)
	document = session.other.document
	document.hands = {r.main == .Left ? .Right : .Left}
	if r.other, error = hold.fit(motion, &session.rig, &item, document, allocator = allocator); error != "" {
		return
	}
	r.motion = r.other.motion
	for changed, i in r.other.changed {
		r.changed[i] ||= changed
	}
	return
}

// Saves the hands as they are set for the whole motion with the item, for every
// character that holds it, and takes the setting back out of this one's document.
hold_item_keep :: proc(s: Services, session: ^Hold_Session, which: int, allocator := context.allocator) -> (error: string) {
	if session.with != "" {
		return strings.clone("Two carry it by its ends, not by its grips. In s&box, press Carried with and choose Nobody first.", allocator)
	}
	path := which == 0 ? session.item_path : session.other.item_path
	document := which == 0 ? &session.document : &session.other.document
	item, read_error := hold_item_read(s, path, context.temp_allocator)
	if read_error != "" {
		return strings.clone(read_error, allocator)
	}
	// Which hand has the main grip is what the fit found.
	fitted, fit_error := hold_session_fit(s, session, context.temp_allocator)
	if fit_error != "" {
		return strings.clone(fit_error, allocator)
	}
	main := which == 0 ? fitted.main : fitted.other.main
	// How far along a barrel the hand further out holds suits the motion, and
	// stays with it.
	along: [weapon.Side]f32
	if held := &item.held[session.character]; held.has[.Support] && held.slide[0] != held.slide[1] {
		support: weapon.Side = main == .Left ? .Right : .Left
		along[support] = document.adjust.hands[support].move.x
		document.adjust.hands[support].move.x = 0
	}
	for kind in item.has {
		character, load_error := weapon.character_load(kind, context.temp_allocator)
		if load_error != "" {
			continue
		}
		rig, ok := weapon.character_rig_from(&character.skeleton, kind == .Citizen, context.temp_allocator)
		if !ok || !rig.has_left {
			continue
		}
		held := &item.held[kind]
		for side in weapon.Side {
			adjust := document.adjust.hands[side]
			if adjust == {} {
				continue
			}
			own, across := side == .Left ? &rig.left : &rig.right, side == .Left ? &rig.right : &rig.left
			spots := side == main || !held.has[.Support] ? [2]^[weapon.Side]weapon.Hand_Pose{&held.hands[.Main], held.has_trigger ? &held.along : nil} : {&held.hands[.Support], nil}
			for spot in spots {
				if spot == nil {
					continue
				}
				spot[side] = hold.hand_adjusted(spot[side], own, adjust)
				// The other hand holds it the same way, unless both are at
				// this place and it is set by itself.
				if held.has[.Support] || document.adjust.hands[across.side] == {} {
					spot[across.side] = mirrored(&spot[side], own, across)
				}
			}
		}
	}
	item.kept = true
	if !s.files.write_file(path, transmute([]byte)hold_item_text(&item, context.temp_allocator)) {
		return fmt.aprintf("Cannot write %s.", path, allocator = allocator)
	}
	session.kept += 1
	document.adjust.hands = {}
	for x, side in along {
		document.adjust.hands[side].move.x = x
	}
	if which == 0 {
		session.item = {}
	} else {
		session.other.item = {}
	}
	return hold_document_save(s, session)
}

// Who carries the item too: read from the folder beside this one, and where
// the two stand to each other.
@(private = "file")
partner_read :: proc(s: Services, session: ^Hold_Session, allocator := context.allocator) -> (partner: hold.Partner, with: Hold_Session, error: string) {
	if strings.contains_any(session.with, "/\\:") || session.with == ".." {
		return partner, with, "hold.json names a character that makes no sense."
	}
	folder := join({filepath.dir(session.folder), session.with}, context.temp_allocator)
	if with, error = hold_session_read(s, folder, allocator); error != "" {
		return
	}
	own, own_ok := places_read(s, session.folder, session.motion.frames)
	theirs, theirs_ok := places_read(s, folder, with.motion.frames)
	if !own_ok || !theirs_ok || with.motion.frames != session.motion.frames {
		return partner, with, strings.clone("The two are not from the same time of the movie. Load both again.", allocator)
	}
	partner.place = make([]weapon.XForm, len(own), allocator)
	for &x, i in partner.place {
		x = weapon.compose(weapon.inverse(own[i]), theirs[i])
	}
	partner.motion = with.motion
	return
}

// Where a character stands in the scene in every frame.
@(private = "file")
places_read :: proc(s: Services, folder: string, frames: int) -> (places: []weapon.XForm, ok: bool) {
	data := s.files.read_file(join({folder, "place.f32"}, context.temp_allocator), context.temp_allocator) or_return
	if len(data) != frames * 28 {
		return
	}
	places = make([]weapon.XForm, frames, context.temp_allocator)
	for &x, i in places {
		x = xform_from(data[i * 28:])
	}
	return places, true
}

@(private = "file")
lying :: proc(session: ^Hold_Session, which: int, item: ^Hold_Item) -> Maybe(weapon.XForm) {
	x, known := session.lies[which].?
	return known ? weapon.compose(x, weapon.inverse(item.placed)) : nil
}

@(private = "file")
item_held :: proc(s: Services, session: ^Hold_Session, path: string, item: ^Hold_Item, allocator := context.allocator) -> (held: hold.Item, error: string) {
	if item.has == {} {
		if item^, error = hold_item_read(s, path, allocator); error != "" {
			return
		}
		if item.grip < HOLD_GRIP && !item.kept && s.files.kind(item.mesh) == .File {
			// Prepared by an older Toolgun: the same item again, used as it was.
			// Without its model what is there goes on.
			fresh, again := hold_item_prepare(s, item.mesh, path, item.what == .None ? item.held[session.character].use : nil, allocator = allocator, what = item.what, round = item.round)
			if again == "" && item.has <= fresh.has {
				fresh.name, fresh.source, fresh.parts = item.name, item.source, item.parts
				item^ = fresh
				_ = s.files.write_file(path, transmute([]byte)hold_item_text(item, context.temp_allocator))
			}
		}
	}
	kind := session.character
	if kind not_in item.has {
		return held, fmt.aprintf("The item has no hold for the %s yet. Prepare it again.", weapon.CHARACTER_NAMES[kind], allocator = allocator)
	}
	held = item.held[kind]
	if character, load_error := weapon.character_load(kind, context.temp_allocator); load_error == "" {
		if rig, ok := weapon.character_rig_from(&character.skeleton, kind == .Citizen, context.temp_allocator); ok && rig.has_left {
			hands_for(&held, &rig, &session.rig)
		}
	}
	return
}

// The item's hands are the s&box character's. Another skeleton's hand bones
// point elsewhere and have another size: its palm goes to the same place, its
// fingers the same way.
@(private = "file")
hands_for :: proc(item: ^hold.Item, from, to: ^weapon.Character_Rig) {
	hands :: proc(rig: ^weapon.Character_Rig, side: weapon.Side) -> ^weapon.Hand_Rig {
		return side == .Left ? &rig.left : &rig.right
	}
	for side in weapon.Side {
		a, b := hands(from, side), hands(to, side)
		turn := weapon.q_mul(weapon.palm_frame(a), weapon.conj(weapon.palm_frame(b)))
		if abs(turn.w) > .9999 && weapon.distance(a.palm_center, b.palm_center) < .1 {
			continue
		}
		for wrist in ([3]^weapon.XForm{&item.hands[.Main][side].wrist, &item.hands[.Support][side].wrist, &item.along[side].wrist}) {
			palm := weapon.transform_point(wrist^, a.palm_center)
			wrist.rot = weapon.q_normalize(weapon.q_mul(wrist.rot, turn))
			wrist.pos = palm - weapon.rotate(wrist.rot, b.palm_center)
		}
	}
}

// result.json, and result.f32 with the item's model and the changed bones in
// every frame, in the order named. more.f32 has the other item's model, then
// how each moving part of the two is moved from its place in its model.
hold_result_write :: proc(s: Services, session: ^Hold_Session, r: ^Hold_Result) -> (error: string) {
	if session.with != "" {
		// Theirs first: whoever watches this one's finds it there.
		theirs: Hold_Result
		theirs.motion, theirs.changed, theirs.marks = r.partner.motion, r.partner.changed, r.partner.marks
		theirs.main, theirs.blocks = .Right, r.blocks
		theirs.item = make([]weapon.XForm, r.motion.frames, context.temp_allocator)
		for &x in theirs.item {
			x = weapon.XFORM_IDENTITY
		}
		with := r.with
		with.with, with.item, with.document, with.other = "", session.item, session.document, {}
		if error = result_write(s, &with, &theirs); error != "" {
			return
		}
	}
	return result_write(s, session, r)
}

@(private = "file")
result_write :: proc(s: Services, session: ^Hold_Session, r: ^Hold_Result) -> (error: string) {
	bones := make([dynamic]int, context.temp_allocator)
	for changed, i in r.changed {
		if changed {
			append(&bones, i)
		}
	}
	n := len(session.motion.skeleton.bones)
	frames := r.motion.frames
	row := (1 + len(bones)) * 28
	data := make([]byte, frames * row, context.temp_allocator)
	store :: proc(to: []byte, x: weapon.XForm) {
		for v, i in ([7]f32{x.pos.x, x.pos.y, x.pos.z, x.rot.x, x.rot.y, x.rot.z, x.rot.w}) {
			endian.unchecked_put_u32le(to[i * 4:], transmute(u32)v)
		}
	}
	for i in 0 ..< frames {
		at := data[i * row:]
		store(at, hold_model_at(&session.item, r.item[i]))
		for b, k in bones {
			store(at[(k + 1) * 28:], r.motion.locals[i * n + b])
		}
	}
	others := r.has_other ? 1 : 0
	more_row := (others + len(r.parts) + len(r.other.parts)) * 28
	more := make([]byte, frames * more_row, context.temp_allocator)
	for i in 0 ..< frames {
		at := more[i * more_row:]
		if r.has_other {
			store(at, hold_model_at(&session.other.item, r.other.item[i]))
			at = at[28:]
		}
		for fitted, which in ([2]^hold.Result{&r.first, &r.other}) {
			for _, k in fitted.parts {
				store(at, part_in_model(which == 0 ? &session.item : &session.other.item, fitted.moved[k * frames + i]))
				at = at[28:]
			}
		}
	}
	if !s.files.write_file(join({session.folder, "result.f32"}, context.temp_allocator), data) || !s.files.write_file(join({session.folder, "more.f32"}, context.temp_allocator), more) {
		return fmt.aprintf("Cannot write into %s.", session.folder)
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "{{\n  \"Version\": %d,\n  \"Revision\": %d,\n  \"Frames\": %d,\n  \"Fps\": %v,\n  \"Apart\": %v,\n  \"Bones\": [", HOLD_VERSION, session.revision, frames, r.motion.fps, r.partner.apart)
	for k, i in bones {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		put_json_text(&b, session.motion.skeleton.bones[k].name)
	}
	strings.write_string(&b, "],")
	result_put(&b, &session.item, session.character, &r.first)
	if r.has_other {
		strings.write_string(&b, ",\n  \"Other\": {")
		result_put(&b, &session.other.item, session.character, &r.other)
		strings.write_string(&b, "\n  }")
	}
	strings.write_string(&b, "\n}\n")
	// Last, so that whoever watches it finds the frames complete.
	if !s.files.write_file(join({session.folder, "result.json"}, context.temp_allocator), transmute([]byte)strings.to_string(b)) {
		return fmt.aprintf("Cannot write into %s.", session.folder)
	}
	return ""
}

// From the space the hands are in to the model's own.
@(private = "file")
part_in_model :: proc(item: ^Hold_Item, moved: weapon.XForm) -> weapon.XForm {
	return weapon.compose(weapon.inverse(item.placed), weapon.compose(moved, item.placed))
}

@(private = "file")
result_put :: proc(b: ^strings.Builder, item: ^Hold_Item, character: weapon.Character_Kind, r: ^hold.Result) {
	fmt.sbprintf(b, "\n  \"Main\": \"%s\",\n  \"WorstGap\": %v,\n  \"HasTrigger\": %v,\n  \"Upright\": %v,\n  \"Placed\": ", r.main == .Left ? "left" : "right", r.worst_gap, item.held[character].has_trigger, r.upright)
	put_xform(b, item.placed)
	strings.write_string(b, ",\n  \"Parts\": [")
	for part, i in r.parts {
		if i > 0 {
			strings.write_string(b, ", ")
		}
		put_json_text(b, part)
	}
	strings.write_string(b, "],\n  \"Blocks\": [")
	for block, i in r.blocks {
		fmt.sbprintf(b, "%s\n    {{\"From\": %v, \"To\": %v, \"Kind\": \"%s\", \"Rest\": \"%s\", \"Ease\": %v, \"Sure\": %v}}", i > 0 ? "," : "", block.from, block.to, hold.BLOCK_KIND_IDS[block.kind], hold.REST_IDS[block.rest], block.ease, block.sure)
	}
	strings.write_string(b, "],\n  \"Marks\": [")
	for m, i in r.marks {
		fmt.sbprintf(b, "%s\n    {{\"From\": %v, \"To\": %v, \"Kind\": \"%s\", \"Side\": \"%s\", \"Value\": %v}}", i > 0 ? "," : "", m.from, m.to, hold.MARK_IDS[m.kind], m.side == .Left ? "left" : "right", m.value)
	}
	strings.write_string(b, "]")
}

// A clip of a file as Movie Maker would hand it over, for a motion that is not
// in a movie. from and to in seconds; to 0 is its end.
hold_session_start :: proc(s: Services, path, clip_name, folder: string, from: f32 = 0, to: f32 = 0, engine := "") -> (error: string) {
	source, open_error := retarget_open(s, path, context.temp_allocator, engine, images = false)
	if open_error != "" {
		return strings.clone(open_error)
	}
	if len(source.clips) == 0 {
		return fmt.aprintf("%s has no motion.", filepath.base(path))
	}
	index := 0
	if clip_name != "" {
		index = -1
		for c, i in source.clips {
			if strings.equal_fold(c.name, clip_name) {
				index = i
			}
		}
		if index < 0 {
			return fmt.aprintf("%s has no clip named %s.", filepath.base(path), clip_name)
		}
	}
	clip, clip_error := retarget_load_clip(s, source, index, context.temp_allocator)
	if clip_error != "" {
		return strings.clone(clip_error)
	}
	if clip.frames < 1 {
		return fmt.aprintf("%s has no motion.", filepath.base(path))
	}
	bones := source.skeleton.bones
	// Blender's armature is 100 times as large as its bones, for one.
	scales := parent_scales(source.skeleton)
	unit := source.skeleton.unit_meters > 0 ? source.skeleton.unit_meters / .0254 : 1
	first := clamp(int(from * clip.fps), 0, clip.frames - 1)
	last := to > from ? clamp(int(to * clip.fps), first + 1, clip.frames) : clip.frames
	x := proc(t: [3]f32, q: quaternion128, unit: f32) -> weapon.XForm {
		return {t * unit, q}
	}
	// Files differ in which way is up; the character says how it stands.
	defs := make([]weapon.Bone_Def, len(bones), context.temp_allocator)
	for bone, i in bones {
		defs[i] = {bone.name, bone.parent >= 0 ? bones[bone.parent].name : "", x(bone.rest.translation * scales[i], bone.rest.rotation, unit)}
	}
	turn := weapon.QUAT_IDENTITY
	if skeleton, skeleton_error := weapon.skeleton_create(defs, context.temp_allocator); skeleton_error == "" {
		if rig, ok := weapon.character_rig_from(&skeleton, allocator = context.temp_allocator); ok {
			turn = hold.upright(&skeleton, &rig)
		}
	}
	stand :: proc(p: weapon.XForm, root: bool, turn: weapon.Quat) -> weapon.XForm {
		return root ? weapon.compose({{}, turn}, p) : p
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "{{\n  \"Version\": %d,\n  \"Title\": ", HOLD_VERSION)
	put_json_text(&b, source.clips[index].name)
	// The character is drawn from the file itself.
	strings.write_string(&b, ",\n  \"Models\": [")
	put_json_text(&b, s.files.absolute_path(path, context.temp_allocator))
	strings.write_string(&b, "]")
	fmt.sbprintf(&b, ",\n  \"Fps\": %v,\n  \"Frames\": %d,\n  \"Bones\": [", clip.fps, last - first)
	for bone, i in bones {
		fmt.sbprintf(&b, "%s\n    {{\"Name\": ", i > 0 ? "," : "")
		put_json_text(&b, bone.name)
		strings.write_string(&b, ", \"Parent\": ")
		put_json_text(&b, bone.parent >= 0 ? bones[bone.parent].name : "")
		strings.write_string(&b, ", \"Rest\": ")
		put_xform(&b, stand(defs[i].rest, bone.parent < 0, turn))
		strings.write_string(&b, "}")
	}
	strings.write_string(&b, "\n  ]\n}\n")
	data := make([]byte, (last - first) * len(bones) * 28, context.temp_allocator)
	for f in first ..< last {
		for bone, i in bones {
			p := stand(x(clip.translations[f * clip.bone_count + i] * scales[i], clip.rotations[f * clip.bone_count + i], unit), bone.parent < 0, turn)
			for v, k in ([7]f32{p.pos.x, p.pos.y, p.pos.z, p.rot.x, p.rot.y, p.rot.z, p.rot.w}) {
				endian.unchecked_put_u32le(data[((f - first) * len(bones) + i) * 28 + k * 4:], transmute(u32)v)
			}
		}
	}
	if !s.files.make_directory(folder) || !s.files.write_file(join({folder, "motion.f32"}, context.temp_allocator), data) || !s.files.write_file(join({folder, "motion.json"}, context.temp_allocator), transmute([]byte)strings.to_string(b)) {
		return fmt.aprintf("Cannot write into %s.", folder)
	}
	return ""
}
