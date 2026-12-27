package usecases

import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:path/filepath"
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

Hold_Item :: struct {
	name:    string,
	// The file or model it was made from, and the one its shape is read from:
	// the same, or a GLB made of it that lies beside the item's file.
	source:  string,
	mesh:    string,
	kind:    string,
	// From the model's own space to the space the hands are in.
	placed:  weapon.XForm,
	held:    [weapon.Character_Kind]hold.Item,
	has:     bit_set[weapon.Character_Kind],
	notes:   []string,
}

// ---- preparing an item ----

// A thing at least this thick, in, is carried between two flat hands.
@(private = "file")
BOX_THICKNESS :: f32(6.5)

// to is the item's file; what has to be made of the model is written beside it.
hold_item_prepare :: proc(s: Services, path, to: string, use: Maybe(hold.Use_Kind) = nil, type: Maybe(weapon.Weapon_Type) = nil, allocator := context.allocator, engine := "") -> (item: Hold_Item, error: string) {
	context.allocator = allocator
	item.name = strings.clone(filepath.stem(path))
	item.source = s.files.absolute_path(path, allocator)
	item.mesh = item.source
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".fbx", ".glb", ".gltf":
	case:
		conversion: Conversion
		conversion.source, error = retarget_open(s, path, context.temp_allocator, engine, static_meshes = true)
		if error != "" {
			return item, strings.clone(error)
		}
		if strings.equal_fold(filepath.ext(path), ".vmdl") {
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
		if k, chosen := use.?; chosen {
			out.use = k
			if k != .Shoulder && k != .Chest {
				// A rim, a mouthpiece, an earpiece: its top, on the near side.
				out.use_at = {out.low.x * .5, 0, out.high.z}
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

@(private = "file")
put_text :: proc(b: ^strings.Builder, text: string) {
	strings.write_string(b, jsondoc.to_string(text, context.temp_allocator))
}

@(private = "file")
put_xform :: proc(b: ^strings.Builder, x: weapon.XForm) {
	put(b, x.pos.x, x.pos.y, x.pos.z, x.rot.x, x.rot.y, x.rot.z, x.rot.w)
}

hold_item_text :: proc(item: ^Hold_Item, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "{{\n  \"Version\": %d,\n  \"Name\": ", HOLD_VERSION)
	put_text(&b, item.name)
	strings.write_string(&b, ",\n  \"Source\": ")
	put_text(&b, item.source)
	strings.write_string(&b, ",\n  \"Mesh\": ")
	put_text(&b, item.mesh)
	strings.write_string(&b, ",\n  \"Kind\": ")
	put_text(&b, item.kind)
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
		strings.write_string(&b, ",\n      \"Sight\": ")
		put(&b, h.sight.x, h.sight.y, h.sight.z)
		strings.write_string(&b, ",\n      \"Low\": ")
		put(&b, h.low.x, h.low.y, h.low.z)
		strings.write_string(&b, ",\n      \"High\": ")
		put(&b, h.high.x, h.high.y, h.high.z)
		for spot in hold.Spot {
			if !h.has[spot] {
				continue
			}
			for side in weapon.Side {
				p := &h.hands[spot][side]
				fmt.sbprintf(&b, ",\n      \"%s%s\": {{\"Wrist\": ", spot == .Main ? "Main" : "Support", side == .Left ? "Left" : "Right")
				put_xform(&b, p.wrist)
				strings.write_string(&b, ", \"Fingers\": [")
				for kind, i in weapon.Finger_Kind {
					if i > 0 {
						strings.write_string(&b, ", ")
					}
					put(&b, kind in p.has ? f32(p.flex_count[kind]) : 0, p.flex[kind][0], p.flex[kind][1], p.flex[kind][2], p.spread[kind])
				}
				fmt.sbprintf(&b, "], \"Thumb\": %v}}", p.thumb_opposition)
			}
		}
		strings.write_string(&b, "\n    }")
	}
	strings.write_string(&b, "\n  }\n}\n")
	return strings.to_string(b)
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

@(private = "file")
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

@(private = "file")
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
	if number(object, "Version", 0) > HOLD_VERSION {
		return nil, fmt.tprintf("%s was made by a newer Toolgun. Update Toolgun.", filepath.base(path))
	}
	return object, ""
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
		for spot in hold.Spot {
			got := 0
			for side in weapon.Side {
				p_value, _ := jsondoc.get(h, fmt.tprintf("%s%s", spot == .Main ? "Main" : "Support", side == .Left ? "Left" : "Right"))
				p, has := p_value.(jsondoc.Object)
				if !has {
					continue
				}
				pose := &out.hands[spot][side]
				if pose.wrist, ok = xform_of(p, "Wrist"); !ok {
					return item, broken
				}
				fingers_value, _ := jsondoc.get(p, "Fingers")
				fingers, _ := fingers_value.(jsondoc.Array)
				if len(fingers) != len(weapon.Finger_Kind) {
					return item, broken
				}
				for finger, i in weapon.Finger_Kind {
					f: [5]f32
					if !floats_of(fingers[i], f[:]) {
						return item, broken
					}
					if count := int(f[0]); count >= 1 && count <= 3 {
						pose.has += {finger}
						pose.flex_count[finger] = count
						pose.flex[finger] = {f[1], f[2], f[3]}
						pose.spread[finger] = f[4]
					}
				}
				pose.thumb_opposition = number(p, "Thumb", 0)
				got += 1
			}
			out.has[spot] = got == 2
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
	// The hand the item hangs from in the scene.
	fallback:  hold.Side,
	// Raised with every change, by whoever makes it.
	revision:  int,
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
		return session, "This character has no two arms with hands that Toolgun recognises."
	}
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
	session.document = hold.DOCUMENT_DEFAULT
	error = hold_document_load(s, &session)
	return
}

@(private = "file")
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
	for side in hold.Side {
		name := side == .Left ? "Left" : "Right"
		h_value, _ := jsondoc.get(o, name)
		h, _ := h_value.(jsondoc.Object)
		a.hands[side] = {three(h, "Move"), three(h, "Turn"), number(h, "Close", 0)}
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
		fmt.sbprintf(b, ", \"Close\": %v, \"Elbow\": %v}}", h.close, a.elbows[side])
	}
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
	d := hold.DOCUMENT_DEFAULT
	switch text_of(o, "Main") {
	case "left":
		d.main = .Left
	case "right":
		d.main = .Right
	}
	d.calm, d.weight, d.head = clamp(number(o, "Calm", d.calm), 0, 1), clamp(number(o, "Weight", d.weight), 0, 1), clamp(number(o, "Head", d.head), 0, 1)
	d.front = clamp(number(o, "Front", 0), -20, 20)
	adjust, _ := jsondoc.get(o, "Adjust")
	d.adjust = adjust_read(adjust)
	blocks_value, _ := jsondoc.get(o, "Blocks")
	blocks := make([dynamic]hold.Block)
	end: f32
	for v in blocks_value.(jsondoc.Array) or_else nil {
		b, _ := v.(jsondoc.Object)
		block := hold.Block{from = end, to = number(b, "To", 0), ease = clamp(number(b, "Ease", .35), 0, 5), sure = number(b, "Sure", 1)}
		known := false
		for id, kind in hold.BLOCK_KIND_IDS {
			if id == text_of(b, "Kind") {
				block.kind, known = kind, true
			}
		}
		if !known || block.to <= end {
			return "hold.json has a block that makes no sense."
		}
		own, _ := jsondoc.get(b, "Adjust")
		block.adjust = adjust_read(own)
		append(&blocks, block)
		end = block.to
	}
	d.blocks = blocks[:]
	moments_value, _ := jsondoc.get(o, "Moments")
	moments := make([dynamic]hold.Moment)
	for v in moments_value.(jsondoc.Array) or_else nil {
		m, _ := v.(jsondoc.Object)
		own, _ := jsondoc.get(m, "Adjust")
		append(&moments, hold.Moment{number(m, "At", 0), max(number(m, "Width", .3), 0), adjust_read(own)})
	}
	d.moments = moments[:]
	session.document = d
	session.revision = int(number(o, "Revision", 0))
	if item := text_of(o, "Item"); item != "" {
		session.item_path = strings.clone(item)
		// Moved with its project.
		if s.files.kind(item) != .File {
			if beside := join({filepath.dir(session.folder), "items", filepath.base(item)}, context.temp_allocator); s.files.kind(beside) == .File {
				session.item_path = strings.clone(beside)
			}
		}
	}
	return ""
}

hold_document_text :: proc(session: ^Hold_Session, allocator := context.allocator) -> string {
	d := &session.document
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "{{\n  \"Version\": %d,\n  \"Revision\": %d,\n  \"Item\": ", HOLD_VERSION, session.revision)
	put_text(&b, session.item_path)
	if main, set := d.main.?; set {
		fmt.sbprintf(&b, ",\n  \"Main\": \"%s\"", main == .Left ? "left" : "right")
	}
	fmt.sbprintf(&b, ",\n  \"Calm\": %v,\n  \"Weight\": %v,\n  \"Head\": %v,\n  \"Front\": %v,\n  \"Adjust\": ", d.calm, d.weight, d.head, d.front)
	adjust_put(&b, d.adjust)
	strings.write_string(&b, ",\n  \"Blocks\": [")
	for block, i in d.blocks {
		fmt.sbprintf(&b, "%s\n    {{\"To\": %v, \"Kind\": \"%s\", \"Ease\": %v, \"Sure\": %v, \"Adjust\": ", i > 0 ? "," : "", block.to, hold.BLOCK_KIND_IDS[block.kind], block.ease, block.sure)
		adjust_put(&b, block.adjust)
		strings.write_string(&b, "}")
	}
	strings.write_string(&b, len(d.blocks) > 0 ? "\n  ],\n  \"Moments\": [" : "],\n  \"Moments\": [")
	for m, i in d.moments {
		fmt.sbprintf(&b, "%s\n    {{\"At\": %v, \"Width\": %v, \"Adjust\": ", i > 0 ? "," : "", m.at, m.width)
		adjust_put(&b, m.adjust)
		strings.write_string(&b, "}")
	}
	strings.write_string(&b, len(d.moments) > 0 ? "\n  ]\n}\n" : "]\n}\n")
	return strings.to_string(b)
}

// The item where its model stands, for the scene.
hold_model_at :: proc(item: ^Hold_Item, x: weapon.XForm) -> weapon.XForm {
	return weapon.compose(x, item.placed)
}

hold_session_fit :: proc(s: Services, session: ^Hold_Session, allocator := context.allocator) -> (r: hold.Result, error: string) {
	if session.item_path == "" {
		return r, "Choose an item first."
	}
	if session.item.has == {} {
		if session.item, error = hold_item_read(s, session.item_path, allocator); error != "" {
			return
		}
	}
	kind := session.character
	if kind not_in session.item.has {
		return r, fmt.aprintf("The item has no hold for the %s yet. Prepare it again.", weapon.CHARACTER_NAMES[kind], allocator = allocator)
	}
	item := session.item.held[kind]
	if character, load_error := weapon.character_load(kind, context.temp_allocator); load_error == "" {
		if rig, ok := weapon.character_rig_from(&character.skeleton, kind == .Citizen, context.temp_allocator); ok && rig.has_left {
			hands_for(&item, &rig, &session.rig)
		}
	}
	return hold.fit(session.motion, &session.rig, &item, session.document, session.fallback, allocator)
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
		for spot in hold.Spot {
			wrist := &item.hands[spot][side].wrist
			palm := weapon.transform_point(wrist^, a.palm_center)
			wrist.rot = weapon.q_normalize(weapon.q_mul(wrist.rot, turn))
			wrist.pos = palm - weapon.rotate(wrist.rot, b.palm_center)
		}
	}
}

// result.json and result.f32: the item's model and the changed bones in every
// frame, in the order named.
hold_result_write :: proc(s: Services, session: ^Hold_Session, r: ^hold.Result) -> (error: string) {
	bones := make([dynamic]int, context.temp_allocator)
	for changed, i in r.changed {
		if changed {
			append(&bones, i)
		}
	}
	n := len(session.motion.skeleton.bones)
	row := (1 + len(bones)) * 28
	data := make([]byte, r.motion.frames * row, context.temp_allocator)
	store :: proc(to: []byte, x: weapon.XForm) {
		for v, i in ([7]f32{x.pos.x, x.pos.y, x.pos.z, x.rot.x, x.rot.y, x.rot.z, x.rot.w}) {
			endian.unchecked_put_u32le(to[i * 4:], transmute(u32)v)
		}
	}
	for i in 0 ..< r.motion.frames {
		at := data[i * row:]
		store(at, hold_model_at(&session.item, r.item[i]))
		for b, k in bones {
			store(at[(k + 1) * 28:], r.motion.locals[i * n + b])
		}
	}
	if !s.files.write_file(join({session.folder, "result.f32"}, context.temp_allocator), data) {
		return fmt.aprintf("Cannot write into %s.", session.folder)
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "{{\n  \"Version\": %d,\n  \"Revision\": %d,\n  \"Frames\": %d,\n  \"Fps\": %v,\n  \"Main\": \"%s\",\n  \"WorstGap\": %v,\n  \"Bones\": [", HOLD_VERSION, session.revision, r.motion.frames, r.motion.fps, r.main == .Left ? "left" : "right", r.worst_gap)
	for k, i in bones {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		put_text(&b, session.motion.skeleton.bones[k].name)
	}
	strings.write_string(&b, "],\n  \"Placed\": ")
	put_xform(&b, session.item.placed)
	strings.write_string(&b, ",\n  \"Blocks\": [")
	for block, i in r.blocks {
		fmt.sbprintf(&b, "%s\n    {{\"From\": %v, \"To\": %v, \"Kind\": \"%s\", \"Ease\": %v, \"Sure\": %v}}", i > 0 ? "," : "", block.from, block.to, hold.BLOCK_KIND_IDS[block.kind], block.ease, block.sure)
	}
	strings.write_string(&b, "\n  ],\n  \"Marks\": [")
	for m, i in r.marks {
		fmt.sbprintf(&b, "%s\n    {{\"From\": %v, \"To\": %v, \"Kind\": \"%s\", \"Side\": \"%s\", \"Value\": %v}}", i > 0 ? "," : "", m.from, m.to, hold.MARK_IDS[m.kind], m.side == .Left ? "left" : "right", m.value)
	}
	strings.write_string(&b, len(r.marks) > 0 ? "\n  ]\n}\n" : "]\n}\n")
	// Last, so that whoever watches it finds the frames complete.
	if !s.files.write_file(join({session.folder, "result.json"}, context.temp_allocator), transmute([]byte)strings.to_string(b)) {
		return fmt.aprintf("Cannot write into %s.", session.folder)
	}
	return ""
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
	put_text(&b, source.clips[index].name)
	// The character is drawn from the file itself.
	strings.write_string(&b, ",\n  \"Models\": [")
	put_text(&b, s.files.absolute_path(path, context.temp_allocator))
	strings.write_string(&b, "]")
	fmt.sbprintf(&b, ",\n  \"Fps\": %v,\n  \"Frames\": %d,\n  \"Bones\": [", clip.fps, last - first)
	for bone, i in bones {
		fmt.sbprintf(&b, "%s\n    {{\"Name\": ", i > 0 ? "," : "")
		put_text(&b, bone.name)
		strings.write_string(&b, ", \"Parent\": ")
		put_text(&b, bone.parent >= 0 ? bones[bone.parent].name : "")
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
