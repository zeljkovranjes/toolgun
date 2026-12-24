package weapon

import "core:slice"
import "core:strings"

// What a thrown weapon does.
Throw_Kind :: enum u8 {
	// Bounces and goes off when its fuse runs out.
	Explode,
	// Breaks where it lands and burns there.
	Burn,
	// Hurts what it hits and stays in it, to be picked up again.
	Stick,
}

THROW_KINDS := [Throw_Kind][2]string {
	.Explode = {"explode", "Explodes"},
	.Burn    = {"burn", "Burns"},
	.Stick   = {"stick", "Sticks"},
}

throw_kind_from_key :: proc(key: string) -> (Throw_Kind, bool) {
	for names, kind in THROW_KINDS {
		if strings.equal_fold(names[0], key) {
			return kind, true
		}
	}
	return .Explode, false
}

// What a weapon of this name does when it is thrown.
throw_kind_of :: proc(name: string, type: Weapon_Type) -> Throw_Kind {
	tokens := split_tokens(name)
	joined := joined_tokens(tokens)
	if has_token(tokens, "molotov", "cocktail", "incendiary", "firebomb", "bottle", "napalm") || strings.contains(joined, "molotov") {
		return .Burn
	}
	if has_token(tokens, "grenade", "frag", "bomb", "dynamite", "c4", "mine", "explosive") || strings.contains(joined, "grenade") {
		return .Explode
	}
	if type == .Melee || has_token(tokens, "knife", "knives", "axe", "hatchet", "tomahawk", "dagger", "shuriken", "kunai", "star", "spear", "javelin", "dart", "blade") {
		return .Stick
	}
	return .Explode
}

// When in its clip the weapon leaves the hand, seconds.
THROW_LEAVES :: f32(0.14)

// The hand's ways with a throwable, seen from the eye: brought up, drawn back
// and held there, and thrown.
@(private)
throw_moves :: proc(out: ^[dynamic]Melee_Move) {
	back := Melee_Key{0, {-3.5, 1, 6}, {-0.35, -0.1, 0.93}, {0.93, 0, 0.35}}
	draw := slice.clone([]Melee_Key{
		{0, {-5, -3, -13}, {0.7, 0.35, -0.62}, {0.62, 0, 0.78}},
		{0.24, {0.6, 0.5, 0.8}, {0.12, 0.05, 0.99}, {0.99, 0, -0.12}},
		{time = 0.45},
	}, context.temp_allocator)
	append(out, Melee_Move{name = "draw", seconds = 0.45, fps = 60, keys = draw})
	append(out, Melee_Move{name = "ready", seconds = 2, fps = 30, keys = slice.clone([]Melee_Key{back}, context.temp_allocator), holds = true})
	throw := slice.clone([]Melee_Key{
		back,
		{0.05, {-4.5, 1, 7}, {-0.5, -0.1, 0.86}, {0.86, 0, 0.5}},
		{THROW_LEAVES, {6, 3, 6}, {0.75, 0.1, 0.65}, {0.65, 0, -0.75}},
		{0.24, {4, 6, -4}, {0.8, 0.35, -0.49}, {-0.45, 0, -0.89}},
		{0.4, {-3, 5, -14}, {0.6, 0.4, -0.69}, {-0.69, 0, -0.72}},
		{0.55, {-5, 1, -16}, {0.5, 0.3, -0.81}, {-0.8, 0, -0.6}},
	}, context.temp_allocator)
	append(out, Melee_Move{name = "throw", seconds = 0.55, fps = 60, keys = throw, holds = true})
}

// Whether the shape is held by its handle with the blade or head up, as a
// melee weapon is: one, or a knife named as something to throw.
analysis_bladed :: proc(a: ^Weapon_Analysis) -> bool {
	return a.type.type == .Melee || a.type.type == .Throwable && throw_kind_of(stock_name_of(&a.asset), .Throwable) == .Stick
}

// Whether a throwable stands in the fingers, as a grenade or a bottle does,
// and is not held by a handle as a blade is.
throw_in_fingers :: proc(s: ^Weapon_Setup) -> bool {
	return s.type == .Throwable && s.throw_kind != .Stick
}

// Where the firing hand holds the weapon as the type it is set to.
primary_grip :: proc(a: ^Weapon_Analysis, s: ^Weapon_Setup) -> Maybe(Grip_Candidate) {
	if throw_in_fingers(s) && a.type.type != .Throwable {
		if grip, ok := throw_grip(a); ok {
			return grip
		}
	}
	return a.primary
}

// How far a hand stays below the top, in.
@(private = "file")
TOP_CLEAR :: f32(2.9)

// A hold round what is thrown, the fingers across it and its top toward the
// thumb. A grenade or a bottle is held where most of it is, with the slimmer
// end that carries the lever, the pin or the rag up; one with a handle for
// half its length is held there, its head up.
@(private)
throw_grip :: proc(a: ^Weapon_Analysis) -> (grip: Grip_Candidate, ok: bool) {
	p := a.profile
	wide :: proc(p: Shape_Profile, i: int) -> f32 {return p_has(p, i) ? max(p_height(p, i), p_width(p, i)) : 0}
	widest, volume, along: f32
	for i in 0 ..< p.count {
		w := wide(p, i)
		widest = max(widest, w)
		volume += w * w
		along += w * w * p_x(p, i)
	}
	if volume <= 0 {
		return
	}
	lo, hi := a.weapon_bounds.min.x, a.weapon_bounds.max.x
	x := along / volume
	top := x > (lo + hi) * 0.5 ? -UNIT_X : UNIT_X
	// Low enough on a short one for its top to stand clear of the fingers.
	under := top.x > 0 ? hi - TOP_CLEAR : lo + TOP_CLEAR
	if (x - under) * top.x > 0 {
		quarter := (hi - lo) * 0.25
		x = clamp(under, lo + quarter, hi - quarter)
	}
	slim: f32
	for i := top.x > 0 ? p.count - 1 : 0; i >= 0 && i < p.count && wide(p, i) < widest * 0.6; i -= int(top.x) {
		slim += p.bin_width
	}
	if slim >= MELEE_FIST && slim > (hi - lo) * 0.5 {
		x = top.x > 0 ? hi - slim * 0.5 : lo + slim * 0.5
		top = -top
	}
	butt := top.x > 0 ? lo : hi
	surface := melee_grip_at(a, {butt, hi - lo, top, true}, abs(x - butt), false) or_return
	return {surface = surface, style = .Handle, confidence = 0.75, reason = "round its body, its top up"}, true
}

// The way its top points: the contact's own axis leans with a round side.
@(private = "file")
held_up :: proc(held: Grip_Surface) -> Vec3 {
	return held.axis.x < 0 ? -UNIT_X : UNIT_X
}

// Where s&box's own grenade stands in the hold bone while a player holds a
// throwable: its top up, its side this far out against the fingertips.
@(private = "file")
SEAT_OUT :: f32(0.85)

throw_seat :: proc(held: Grip_Surface) -> XForm {
	turn := q_normalize(q_mul(from_axes(UNIT_Z, -UNIT_X), conj(from_axes(held_up(held), held.normal))))
	return {Vec3{SEAT_OUT + held.depth * 0.5, 0.16, -0.3} - rotate(turn, held.center), turn}
}

// A throwable at rest: where s&box's own grenade stands before the eye, its
// top up and leaning a little back, in a hand behind it.
@(private)
throw_held :: proc(held: Grip_Surface) -> XForm {
	turn := q_normalize(q_mul(from_axes({-0.25, -0.08, 0.96}, {0.84, -0.53, 0.17}), conj(from_axes(held_up(held), held.normal))))
	return {Vec3{12.4, -5.9, -4.2} - rotate(turn, held.center), turn}
}
