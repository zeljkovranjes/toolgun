package weapon

import "core:math"
import "core:slice"
import "core:strconv"

import "../../jsondoc"

// First-person arms on a melee weapon. Held in one hand it follows the hand
// of s&box's own first-person crowbar: its idle, draw, three swings that
// miss and three that hit. In two hands, and for the heavy attack, the block
// and the look at the weapon, which the crowbar has none of, the weapon is
// taken through poses of its own. Each hand stays where it holds the weapon.

// How many swings the added arms take in turn.
MELEE_SWINGS :: 3

@(private = "file")
SWINGS_DATA := #load("data/swings_first_person.json", string)

// A hand's way through a stock clip, seen from the eye, and its shoulder's.
@(private = "file")
Hand_Track :: struct {
	fps:            f32,
	hand, clavicle: []XForm,
}

// The weapon at a moment of a move: how far its hand is from where it rests,
// where the tip points and the side that cuts, seen from the eye (X ahead,
// Y left, Z up).
@(private)
Melee_Key :: struct {
	time:      f32,
	by:        Vec3,
	tip, edge: Vec3,
}

@(private)
Melee_Move :: struct {
	name:         string,
	seconds, fps: f32,
	track:        Maybe(Hand_Track),
	// The first and last are at rest unless the move holds its pose.
	keys:         []Melee_Key,
	// When the weapon meets something and springs back; 0 for never.
	contact:      f32,
	holds:        bool,
	// The crowbar's hand and shoulder at rest, which its tracks move from.
	rest, rest_clavicle: XForm,
}

// A pose between moves: the hand's way from rest and the weapon's turn.
@(private = "file")
Melee_State :: struct {
	by, turn: Vec3,
}

@(private = "file")
track_read :: proc(root: jsondoc.Object, name: string) -> (track: Hand_Track) {
	value, _ := jsondoc.get(root, name)
	o, _ := value.(jsondoc.Object)
	number :: proc(v: jsondoc.Value) -> f32 {
		n, _ := strconv.parse_f32(string(v.(jsondoc.Number) or_else "0"))
		return n
	}
	fps, _ := jsondoc.get(o, "fps")
	track.fps = number(fps)
	for key, i in ([2]string{"hand", "clavicle"}) {
		list, _ := jsondoc.get(o, key)
		rows, _ := list.(jsondoc.Array)
		out := make([]XForm, len(rows), context.temp_allocator)
		for row, k in rows {
			v, _ := row.(jsondoc.Array)
			out[k] = {{number(v[0]), number(v[1]), number(v[2])}, q_normalize(quat(number(v[3]), number(v[4]), number(v[5]), number(v[6])))}
		}
		if i == 0 {
			track.hand = out
		} else {
			track.clavicle = out
		}
	}
	return
}

// The left arm of another stock pose, for a weapon held in both hands: the
// crowbar's hangs below the screen.
@(private)
melee_left_up :: proc(pose: ^Character_Pose, other: []XForm) {
	s := pose.skeleton
	left := index_of(s^, "clavicle_L")
	for b, i in s.bones {
		for p := i; p >= 0; p = s.bones[p].parent {
			if p == left {
				pose.locals[i] = other[i]
				break
			}
		}
		_ = b
	}
	pose.dirty = true
}

// The side of the weapon that leads a swing: the blade's edge when the
// knuckles are on it, else the side the knuckles face.
@(private)
melee_edge :: proc(a: ^Weapon_Analysis, c: ^Character_Rig, right: ^Hand_Pose) -> Vec3 {
	knuckles := rotate(right.wrist.rot, c.right.finger_direction)
	knuckles.x = 0
	if blade := blade_of(a); blade.has_edge && dot(blade.edge, knuckles) > 0 {
		return blade.edge
	}
	return length(knuckles) > 0.1 ? normalize(knuckles) : -UNIT_Z
}

@(private = "file")
melee_turn :: proc(tip, edge, own_edge: Vec3) -> Quat {
	return q_normalize(q_mul(from_axes(tip, edge), conj(from_axes(UNIT_X, own_edge))))
}

// Both hands spread along the handle for the first person, where they are
// seen up close: the right one nearer the guard, or up a long handle, and
// the left one back from it. A hand placed by hand stays.
@(private)
melee_spread :: proc(a: ^Weapon_Analysis, setup: ^Weapon_Setup, primary, support: Grip_Candidate) -> (right, left: Grip_Candidate) {
	right, left = primary, support
	handle := melee_handle(a)
	placed, has := setup.support.?
	if setup.primary.manual || !has || placed.manual || handle.length < 2 * MELEE_FIST {
		return
	}
	apart := clamp(handle.length - MELEE_FIST * 1.1, MELEE_FIST * 1.15, 8)
	top := min(handle.length - MELEE_FIST * 0.55, MELEE_FIST * 0.5 + apart)
	low := max(top - apart, MELEE_FIST * 0.45)
	if s, ok := melee_grip_at(a, handle, top, false); ok {
		right.surface = s
	}
	if s, ok := melee_grip_at(a, handle, low, true); ok {
		left.surface = s
	}
	return
}

// The weapon at rest: up in the fist a little above the crowbar's, whose
// hand is below the screen, or in both hands before the chest. A long one
// leans away from the eye.
@(private)
melee_held :: proc(a: ^Weapon_Analysis, right: ^Hand_Pose, edge, wrist: Vec3, two_handed: bool) -> XForm {
	reach := a.weapon_bounds.max.x - right.wrist.pos.x
	lean := rad(clamp((reach - 16) * 1.1, 0, 26))
	at, tip := wrist + {0, 1.2, 3.2}, Vec3{math.sin(lean), -0.13, math.cos(lean)}
	if two_handed {
		at, tip = {17.5, -4.5, -8.5}, {math.sin(lean + 0.25), 0.16, math.cos(lean + 0.25)}
	}
	turn := melee_turn(tip, UNIT_X - UNIT_Z * tip.x, edge)
	return {at - rotate(turn, right.wrist.pos), turn}
}

@(private = "file")
rotation_vector :: proc(q: Quat, near: Vec3) -> Vec3 {
	n := q
	if n.w < 0 {
		n = -n
	}
	axis := Vec3{n.x, n.y, n.z}
	s := length(axis)
	if s < 1e-6 {
		return {}
	}
	v := axis * (2 * math.atan2(s, n.w) / s)
	// The same turn the other way round, when that is nearer the last one's.
	other := v * (1 - 2 * math.PI / length(v))
	return distance(other, near) < distance(v, near) ? other : v
}

// Where a keyed move is at t, through its keys without a corner.
@(private = "file")
keys_at :: proc(m: ^Clip_Maker, keys: []Melee_Key, t: f32) -> Melee_State {
	gun := m.arms.gun.rot
	rest := conj(from_axes(rotate(gun, m.tip), rotate(gun, m.edge)))
	states := make([]Melee_State, len(keys), context.temp_allocator)
	for k, i in keys {
		states[i].by = k.by
		if k.tip != {} {
			states[i].turn = rotation_vector(q_normalize(q_mul(from_axes(k.tip, k.edge), rest)), i > 0 ? states[i - 1].turn : {})
		}
	}
	n := len(keys)
	if t <= keys[0].time {
		return states[0]
	}
	if t >= keys[n - 1].time {
		return states[n - 1]
	}
	i := 0
	for keys[i + 1].time < t {
		i += 1
	}
	// Still at both ends, else on its way from the key before to the one after.
	slope :: proc(keys: []Melee_Key, s: []Melee_State, i: int) -> Melee_State {
		if i == 0 || i == len(keys) - 1 {
			return {}
		}
		d := keys[i + 1].time - keys[i - 1].time
		return {(s[i + 1].by - s[i - 1].by) / d, (s[i + 1].turn - s[i - 1].turn) / d}
	}
	d := keys[i + 1].time - keys[i].time
	u := (t - keys[i].time) / d
	a, b := states[i], states[i + 1]
	va, vb := slope(keys, states, i), slope(keys, states, i + 1)
	h00, h10 := (1 + 2 * u) * (1 - u) * (1 - u), u * (1 - u) * (1 - u) * d
	h01, h11 := u * u * (3 - 2 * u), u * u * (u - 1) * d
	return {a.by * h00 + va.by * h10 + b.by * h01 + vb.by * h11, a.turn * h00 + va.turn * h10 + b.turn * h01 + vb.turn * h11}
}

// The weapon in a move, seen from the eye, and what the move does to the
// right shoulder.
@(private)
melee_at :: proc(m: ^Clip_Maker, move: ^Melee_Move, t: f32) -> (gun: XForm, shoulder: Maybe(XForm)) {
	if track, has := move.track.?; has {
		f := clamp(int(math.round(t * track.fps)), 0, len(track.hand) - 1)
		return compose(compose(track.hand[f], inverse(move.rest)), m.arms.gun), compose(track.clavicle[f], inverse(move.rest_clavicle))
	}
	s: Melee_State
	if move.contact > 0 && t > move.contact {
		// It stops on what it met, springs back a little and comes home.
		STOP :: f32(0.05)
		met, before := keys_at(m, move.keys, move.contact), keys_at(m, move.keys, move.contact - 0.05)
		x := ease(t, move.contact + STOP, move.seconds)
		back := 0.7 * plateau(t, move.contact, move.contact + STOP, move.contact + STOP, move.seconds * 0.8)
		s.by = met.by * (1 - x) - (met.by - before.by) * back
		s.turn = met.turn * (1 - x) - (met.turn - before.turn) * back
	} else {
		s = keys_at(m, move.keys, t)
	}
	if move.holds {
		// Held as long as the button is: breathing, and the same at both ends.
		w := 2 * math.PI * t / move.seconds
		s.by.z += 0.06 * math.sin(w)
	}
	pivot := transform_point(m.arms.gun, m.arms.grip.right.wrist.pos)
	angle := length(s.turn)
	turn := angle > 1e-5 ? axis_angle(s.turn, angle) : QUAT_IDENTITY
	return compose({pivot + s.by - rotate(turn, pivot), turn}, m.arms.gun), nil
}

// ---- the moves ----------------------------------------------------------------------------------

@(private = "file")
REST :: Melee_Key{}

@(private = "file")
rest_at :: proc(time: f32) -> Melee_Key {
	return {time = time}
}

@(private = "file")
one_handed_moves :: proc(out: ^[dynamic]Melee_Move) {
	heavy := slice.clone([]Melee_Key{
		REST,
		{0.24, {-4, 1, 8}, {-0.72, -0.1, 0.68}, {0.68, 0.05, 0.72}},
		{0.36, {2.5, 6, 8}, {0.93, 0.12, 0.34}, {0.34, 0.1, -0.93}},
		{0.46, {1, 9, -1}, {0.62, 0.42, -0.66}, {-0.6, -0.1, -0.78}},
		{0.62, {-3, 8, -5}, {0.45, 0.5, -0.74}, {-0.7, -0.1, -0.7}},
		rest_at(1.05),
	}, context.temp_allocator)
	append(out, Melee_Move{name = "heavy", seconds = 1.05, fps = 60, keys = heavy})
	append(out, Melee_Move{name = "heavy_hit", seconds = 0.95, fps = 60, keys = heavy, contact = 0.37})
	block := slice.clone([]Melee_Key{{0, {2, 6, 7}, {0.08, 0.8, 0.6}, {0.97, -0.15, 0.15}}}, context.temp_allocator)
	append(out, Melee_Move{name = "block", seconds = 2, fps = 30, keys = block, holds = true})
	look := slice.clone([]Melee_Key{
		REST,
		{0.55, {0, 5, 6.5}, {0.2, 0.72, 0.66}, {0.75, -0.4, 0.2}},
		{1.15, {0, 5, 7}, {0.25, 0.75, 0.6}, {0.35, -0.6, 0.7}},
		{1.8, {1, 4, 7}, {0.42, 0.25, 0.87}, {0.6, 0.75, -0.3}},
		{2.3, {1, 4, 6.5}, {0.4, 0.3, 0.86}, {0.8, 0.5, -0.4}},
		rest_at(2.9),
	}, context.temp_allocator)
	append(out, Melee_Move{name = "inspect", seconds = 2.9, fps = 30, keys = look})
}

@(private = "file")
two_handed_moves :: proc(out: ^[dynamic]Melee_Move) {
	// Down across from the right shoulder, back across level, and down from
	// above the head.
	swings := [3][]Melee_Key{
		slice.clone([]Melee_Key{
			REST,
			{0.12, {-3, -3, 4.5}, {-0.35, -0.5, 0.79}, {0.75, 0.3, 0.5}},
			{0.22, {1, 2, 0.5}, {0.95, -0.12, 0.28}, {0.2, 0.75, -0.62}},
			{0.31, {0, 8, -3}, {0.4, 0.82, -0.4}, {-0.6, 0.55, -0.55}},
			{0.45, {-3, 9, -5}, {0.1, 0.9, -0.42}, {-0.75, 0.3, -0.55}},
			rest_at(0.85),
		}, context.temp_allocator),
		slice.clone([]Melee_Key{
			REST,
			{0.13, {-2, 6, 2.5}, {-0.25, 0.86, 0.44}, {0.9, 0.2, 0.2}},
			{0.23, {1, 2.5, 1.5}, {0.98, 0.12, 0.14}, {0.1, -0.98, -0.1}},
			{0.32, {-0.5, -3, 2.5}, {0.4, -0.9, 0.12}, {-0.88, -0.42, -0.05}},
			{0.45, {-3, -4.5, 0.5}, {0.12, -0.97, 0.15}, {-0.95, -0.2, 0}},
			rest_at(0.85),
		}, context.temp_allocator),
		slice.clone([]Melee_Key{
			REST,
			{0.14, {-4, 1.5, 7.5}, {-0.6, 0.05, 0.8}, {0.8, 0, 0.6}},
			{0.24, {1, 1.5, 2}, {0.95, 0, 0.3}, {0.3, 0, -0.95}},
			{0.33, {1.5, 2, -5}, {0.72, 0.05, -0.69}, {-0.69, 0, -0.72}},
			{0.46, {-1, 2, -7}, {0.62, 0.05, -0.78}, {-0.78, 0, -0.62}},
			rest_at(0.88),
		}, context.temp_allocator),
	}
	names := [3][2]string{{"swing_1", "hit_1"}, {"swing_2", "hit_2"}, {"swing_3", "hit_3"}}
	for hit in 0 ..< 2 {
		for keys, i in swings {
			append(out, Melee_Move{name = names[i][hit], seconds = hit == 1 ? 0.75 : keys[len(keys) - 1].time, fps = 60, keys = keys, contact = hit == 1 ? 0.24 : 0})
		}
	}
	draw := slice.clone([]Melee_Key{
		{0, {-6, -3, -16}, {0.75, 0.45, -0.48}, {0.6, 0, -0.8}},
		{0.22, {1, 1, 0.5}, {0.75, 0.22, 0.62}, {0.65, 0, -0.75}},
		rest_at(0.5),
	}, context.temp_allocator)
	append(out, Melee_Move{name = "draw", seconds = 0.5, fps = 60, keys = draw})
	heavy := slice.clone([]Melee_Key{
		REST,
		{0.26, {-4, 0, 8}, {-0.5, -0.12, 0.86}, {0.86, 0, 0.5}},
		{0.38, {1.5, 1.5, 2.5}, {0.92, 0, 0.38}, {0.38, 0, -0.92}},
		{0.48, {2, 2.5, -7}, {0.6, 0.1, -0.79}, {-0.79, 0, -0.6}},
		{0.66, {-1, 3, -9}, {0.5, 0.12, -0.86}, {-0.86, 0, -0.5}},
		rest_at(1.15),
	}, context.temp_allocator)
	append(out, Melee_Move{name = "heavy", seconds = 1.15, fps = 60, keys = heavy})
	append(out, Melee_Move{name = "heavy_hit", seconds = 1, fps = 60, keys = heavy, contact = 0.39})
	block := slice.clone([]Melee_Key{{0, {1.5, -1, 3.5}, {0.12, 0.88, 0.45}, {0.97, -0.1, -0.05}}}, context.temp_allocator)
	append(out, Melee_Move{name = "block", seconds = 2, fps = 30, keys = block, holds = true})
	look := slice.clone([]Melee_Key{
		REST,
		{0.55, {-1, 0.5, 2}, {0.25, 0.68, 0.69}, {0.7, -0.5, 0.3}},
		{1.2, {-1, 0.5, 2.5}, {0.3, 0.72, 0.62}, {0.35, -0.65, 0.65}},
		{1.9, {0, 1, 2}, {0.5, 0.1, 0.86}, {0.55, 0.75, -0.35}},
		{2.35, {0, 1, 1.5}, {0.48, 0.15, 0.86}, {0.75, 0.5, -0.45}},
		rest_at(2.9),
	}, context.temp_allocator)
	append(out, Melee_Move{name = "inspect", seconds = 2.9, fps = 30, keys = look})
}

// The clips of a melee weapon in the arms: idle, draw, the swings that miss
// (Fire and its first variants) and hit (the rest), the heavy attack with
// its own hit, the block and the look at it. A file's own clips move the
// weapon alone, out of the hands, and are left to the third person.
@(private)
melee_clips :: proc(m: ^Clip_Maker) -> []Clip {
	arms := m.arms
	arms.animations = make(map[Animation_Role]Animation_Binding)
	arms.events = make([dynamic]Weapon_Event)
	arms.made = make([dynamic]string)
	moves := make([dynamic]Melee_Move, context.temp_allocator)
	if m.has_home {
		two_handed_moves(&moves)
	} else {
		value, _, _ := jsondoc.parse(SWINGS_DATA, context.temp_allocator)
		root, _ := value.(jsondoc.Object)
		first := track_read(root, "Attack_01")
		for pair in ([7][2]string{{"Attack_01", "swing_1"}, {"Attack_02", "swing_2"}, {"Attack_03", "swing_3"}, {"Attack_Hit_01", "hit_1"}, {"Attack_Hit_02", "hit_2"}, {"Attack_Hit_03", "hit_3"}, {"Deploy", "draw"}}) {
			track := track_read(root, pair[0])
			append(&moves, Melee_Move{name = pair[1], seconds = f32(len(track.hand) - 1) / track.fps, fps = track.fps, track = track, rest = first.hand[0], rest_clavicle = first.clavicle[0]})
		}
		one_handed_moves(&moves)
	}
	clips := make([dynamic]Clip)
	append(&clips, clip_make(m, "idle", .Idle, nil))
	arms.animations[.Idle] = {clip = "idle", confidence = 1, variants = make([dynamic]string)}
	fire := Animation_Binding{clip = "swing_1", confidence = 1, variants = make([dynamic]string)}
	heavy := Animation_Binding{clip = "heavy", confidence = 1, variants = make([dynamic]string)}
	for &move in moves {
		role: Animation_Role
		switch move.name {
		case "swing_1": role = .Fire
		case "swing_2", "swing_3", "hit_1", "hit_2", "hit_3":
			role = .Fire
			append(&fire.variants, move.name)
		case "heavy": role = .Attack2
		case "heavy_hit":
			role = .Attack2
			append(&heavy.variants, move.name)
		case "draw": role = .Draw
		case "block": role = .Block
		case "inspect": role = .Inspect
		}
		append(&clips, clip_make(m, move.name, role, nil, &move))
		if role != .Fire && role != .Attack2 {
			arms.animations[role] = {clip = move.name, confidence = 1, variants = make([dynamic]string)}
		}
	}
	arms.animations[.Fire], arms.animations[.Attack2] = fire, heavy
	for c in clips {
		append(&arms.made, c.name)
	}
	return clips[:]
}

// The clips of a throwable in the arms: idle, draw, held back ready to be
// thrown (Block, held as long as the button is) and the throw (Fire).
@(private)
throw_clips :: proc(m: ^Clip_Maker) -> []Clip {
	arms := m.arms
	arms.animations = make(map[Animation_Role]Animation_Binding)
	arms.events = make([dynamic]Weapon_Event)
	arms.made = make([dynamic]string)
	moves := make([dynamic]Melee_Move, context.temp_allocator)
	throw_moves(&moves)
	clips := make([dynamic]Clip)
	append(&clips, clip_make(m, "idle", .Idle, nil))
	arms.animations[.Idle] = {clip = "idle", confidence = 1, variants = make([dynamic]string)}
	for &move in moves {
		role: Animation_Role = move.name == "draw" ? .Draw : move.name == "ready" ? .Block : .Fire
		append(&clips, clip_make(m, move.name, role, nil, &move))
		arms.animations[role] = {clip = move.name, confidence = 1, variants = make([dynamic]string)}
	}
	for c in clips {
		append(&arms.made, c.name)
	}
	return clips[:]
}
