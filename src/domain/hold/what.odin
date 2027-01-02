package hold

import "core:strings"

import "core:math"

import "../weapon"

// What someone does with an item, as people say it. One of these sets how it is
// held, where it goes, which way round it is there and when.
What :: enum u8 {
	None,
	Drink,
	Eat,
	Call,
	Look,
	Smoke,
	Read,
	Aim,
	Carry,
	Carry_Both,
}

What_Info :: struct {
	id, name: string,
	// The piece of the motion in which they do it.
	doing:    string,
	use:      Use_Kind,
	// Held level in front of them in between, not at a hanging arm.
	level:    bool,
	// The head turns to it.
	watched:  bool,
	// How long it takes where the motion does not say, and whether it then
	// goes on until nearly the end.
	seconds:  f32,
	lasts:    bool,
}

WHATS := [What]What_Info {
	.None       = {id = ""},
	.Drink      = {id = "drink", name = "Drink", doing = "Drinks", use = .Mouth, level = true, seconds = 2.5},
	.Eat        = {id = "eat", name = "Eat", doing = "Eats", use = .Mouth, level = true, seconds = 1.5},
	.Call       = {id = "call", name = "Phone call", doing = "On the phone", use = .Ear, lasts = true},
	.Look       = {id = "look", name = "Look at it", doing = "Looks at it", use = .Eyes, watched = true, lasts = true},
	.Smoke      = {id = "smoke", name = "Smoke", doing = "Smokes", use = .Mouth, seconds = 1.8},
	.Read       = {id = "read", name = "Read", doing = "Reads", use = .Eyes, watched = true, lasts = true},
	.Aim        = {id = "aim", name = "Aim", doing = "Aims", use = .Eyes, lasts = true},
	.Carry      = {id = "carry", name = "Just carry", doing = "Uses it"},
	.Carry_Both = {id = "carry-both", name = "Carry with both", doing = "Carries it", use = .Chest},
}

what_from :: proc(id: string) -> (what: What, ok: bool) {
	for info, w in WHATS {
		if w != .None && info.id == id {
			return w, true
		}
	}
	return
}

// Degrees a hand may have it off the way it goes round where it is used.
@(private)
WHAT_FREE :: f32(28)

// An item's box by its own sides, longest first. up is the way up it was made,
// front the side that is to be seen.
@(private = "file")
Shape :: struct {
	middle:           Vec3,
	long, wide, thin: Vec3,
	// Half of each.
	size:             Vec3,
	up, front:        Vec3,
}

@(private = "file")
shape_of :: proc(low, high: Vec3, up, front: Vec3) -> (s: Shape) {
	s.middle = (low + high) / 2
	half := (high - low) / 2
	order := [3]int{0, 1, 2}
	for i in 0 ..< 2 {
		for k in i + 1 ..< 3 {
			if half[order[k]] > half[order[i]] {
				order[i], order[k] = order[k], order[i]
			}
		}
	}
	axis :: proc(i: int) -> (v: Vec3) {
		v[i] = 1
		return
	}
	s.long, s.wide, s.thin = axis(order[0]), axis(order[1]), axis(order[2])
	s.size = {half[order[0]], half[order[1]], half[order[2]]}
	nearest :: proc(v: Vec3) -> Vec3 {
		best := 0
		for k in 1 ..< 3 {
			if abs(v[k]) > abs(v[best]) {
				best = k
			}
		}
		out: Vec3
		out[best] = v[best] < 0 ? -1 : 1
		return out
	}
	s.up, s.front = nearest(up), nearest(front)
	return
}

@(private = "file")
half_along :: proc(s: ^Shape, way: Vec3) -> f32 {
	return abs(weapon.dot(s.long, way)) * s.size.x + abs(weapon.dot(s.wide, way)) * s.size.y + abs(weapon.dot(s.thin, way)) * s.size.z
}

// A long thing: a bottle on its side, a cigarette, a carrot.
@(private = "file")
is_stick :: proc(s: ^Shape) -> bool {
	return s.size.x > 2.2 * s.size.y && s.size.y < 2.2 * s.size.z
}

// The turn that brings two of an item's own directions to two of the head's (X
// where it looks, Y its left, Z up). The first exactly.
@(private = "file")
turned_to :: proc(a, b, to_a, to_b: Vec3) -> Quat {
	square :: proc(a, b: Vec3) -> Vec3 {
		return weapon.safe_normalize(b - a * weapon.dot(a, b), weapon.UNIT_Y)
	}
	x, want := weapon.normalize(a), weapon.normalize(to_a)
	return weapon.q_normalize(weapon.q_mul(weapon.from_axes(want, square(want, to_b)), weapon.conj(weapon.from_axes(x, square(x, b)))))
}

// Sets an item up for what is done with it. up and front are the model's own in
// the item's space; round takes it the other way round. Without a body of its
// own to hold (Carry, and Aim with a weapon) the hands stay as they were found.
take_up :: proc(item: ^Item, what: What, bvh: ^weapon.Mesh_Bvh, rig: ^weapon.Character_Rig, up, front: Vec3, round: bool) {
	info := WHATS[what]
	item.what = what
	item.use_turn, item.use_off = {}, {}
	s := shape_of(item.low, item.high, up, front)
	if what == .None || what == .Carry {
		item.use = .None
		item.heavy = item.heavy && what == .None
		return
	}
	if what == .Aim && item.has_trigger {
		return
	}
	item.use = info.use
	item.heavy, item.has_trigger = false, false
	flip: f32 = round ? -1 : 1
	// A thing that is flat has its front there; else what it was made to show.
	face := abs(weapon.dot(s.thin, s.up)) > .9 ? s.thin * (weapon.dot(s.thin, s.up) < 0 ? -1 : 1) : s.thin * (weapon.dot(s.thin, s.front) < 0 ? -1 : 1)
	face *= flip
	tall := s.long * (weapon.dot(s.long, abs(weapon.dot(s.long, s.up)) > .9 ? s.up : abs(weapon.dot(s.long, s.front)) > .9 ? -s.front : s.long) < 0 ? -1 : 1)
	switch what {
	case .None, .Carry:
	case .Carry_Both:
		item.use_at = {item.low.x, 0, (item.low.z + item.high.z) / 2}
	case .Aim:
		item.use_turn = both(round ? weapon.axis_angle(weapon.UNIT_Z, math.PI) : weapon.QUAT_IDENTITY)
		item.use_off = {9, 0, -5}
		item.use_at = weapon.transform_point(item.hands[.Main][.Right].wrist, rig.right.palm_center)
		item.has[.Support] = false
	case .Drink:
		// The top comes to the mouth, a bottle's further over.
		top := round ? -s.up : s.up
		high := half_along(&s, top)
		bottle := high > 1.8 * max(half_along(&s, weapon.cross(top, s.front)), half_along(&s, s.front))
		tip: f32 = weapon.rad(bottle ? 78 : 28)
		item.use_turn = both(turned_to(top, s.front == top || s.front == -top ? s.long : s.front, {-math.sin(tip), 0, math.cos(tip)}, {-1, 0, 0}))
		back := weapon.rotate(weapon.conj(item.use_turn[.Right]), {-math.cos(tip), 0, -math.sin(tip)})
		item.use_at = s.middle + top * high + (bottle ? {} : back * (half_along(&s, back) * .92))
		hold_side(item, &s, bvh, rig, around = top)
	case .Eat, .Smoke:
		if what == .Eat && !is_stick(&s) {
			item.use_turn = both(turned_to(s.up, s.front == s.up || s.front == -s.up ? s.long : s.front, {0, 0, 1}, {-1, 0, 0}))
			back := weapon.rotate(weapon.conj(item.use_turn[.Right]), {-1, 0, 0})
			item.use_at = s.middle + back * half_along(&s, back)
			hold_front(item, &s, bvh, rig)
			break
		}
		// One end at the mouth, the other ahead and a little down.
		ahead := s.long * (weapon.dot(s.long, weapon.UNIT_X) < 0 ? -flip : flip)
		item.use_turn = both(turned_to(ahead, s.thin, {.97, 0, -.24}, {0, 0, 1}))
		item.use_at = s.middle - ahead * s.size.x
		if what == .Smoke || s.size.y < .3 {
			hold_between(item, &s, bvh, rig, ahead)
		} else {
			hold_side(item, &s, bvh, rig, around = -ahead, along = .35)
		}
	case .Call:
		// Its top at the ear, its other end to the mouth.
		lean := [3]f32{-.57, 0, .82}
		for side in Side {
			inward: f32 = side == .Left ? -1 : 1
			turn := turned_to(tall, face, lean, {0, inward, 0})
			item.hands[.Main][side] = flat_hand(item, &s, bvh, rig, side, turn, {-.1, 0, 1}, {0, inward, 0}, tall, face)
			item.use_turn[side] = turn
		}
		item.use_at = s.middle + tall * s.size.x * .7 + face * s.size.z
		item.has = {.Main = true, .Support = false}
	case .Look, .Read:
		wide := what == .Read && s.size.x > 2.6
		toward := [3]f32{-.86, 0, .5}
		item.use_off = wide ? {3, 0, -7} : {2, 0, -6}
		upward := [3]f32{.5, 0, .86}
		// What is read stands on its shorter side unless it was made wide.
		stands := abs(weapon.dot(tall, s.up)) > .9 || abs(weapon.dot(tall, s.front)) > .9 || abs(weapon.dot(s.thin, s.up)) > .9 ? tall : s.wide * (weapon.dot(s.wide, s.up) < 0 ? -1 : 1)
		item.use_turn = both(turned_to(face, stands, toward, upward))
		item.use_at = s.middle
		if wide {
			hold_sides(item, &s, bvh, rig, stands, face)
			break
		}
		for side in Side {
			inward: f32 = side == .Left ? -1 : 1
			item.hands[.Main][side] = flat_hand(item, &s, bvh, rig, side, item.use_turn[.Right], upward * .8 + {0, inward * .6, 0}, toward, stands, face)
		}
		item.has = {.Main = true, .Support = false}
	}
}

@(private = "file")
both :: proc(turn: Quat) -> [Side]Quat {
	return {.Left = turn, .Right = turn}
}

@(private = "file")
rig_of :: proc(rig: ^weapon.Character_Rig, side: Side) -> ^weapon.Hand_Rig {
	return side == .Left ? &rig.left : &rig.right
}

// A hand whose palm is at a point and looks along normal, fingers straight.
@(private = "file")
hand_at :: proc(rig: ^weapon.Hand_Rig, palm, fingers, normal: Vec3) -> (pose: weapon.Hand_Pose) {
	pose = weapon.hand_pose_open(rig, {})
	n := weapon.normalize(normal)
	f := weapon.safe_normalize(fingers - n * weapon.dot(fingers, n), weapon.UNIT_X)
	pose.wrist.rot = weapon.q_normalize(weapon.q_mul(weapon.from_axes(f, n), weapon.conj(weapon.from_axes(rig.finger_direction, rig.palm_normal))))
	pose.wrist.pos = palm - weapon.rotate(pose.wrist.rot, rig.palm_center)
	return
}

// Closes every finger until it is on the item, or as far as it goes at rest.
@(private = "file")
close_on :: proc(rig: ^weapon.Hand_Rig, bvh: ^weapon.Mesh_Bvh, pose: ^weapon.Hand_Pose, most: f32 = .8) {
	r := weapon.Grasp_Request{hand = rig, weapon = bvh}
	for &finger in rig.fingers {
		if finger.kind == .Thumb {
			pose.thumb_opposition = .45
			weapon.close_finger(&r, pose, &finger, {.5, .8, .8}, .8)
			continue
		}
		weapon.close_finger(&r, pose, &finger, {1, 1.1, .8}, most)
	}
}

// The palm beside the item, the fingers round its far side. around is the way
// its length goes there; along is how far from its middle towards that it is
// held, of half its length.
@(private = "file")
hold_side :: proc(item: ^Item, s: ^Shape, bvh: ^weapon.Mesh_Bvh, rig: ^weapon.Character_Rig, around: Vec3, along: f32 = 0) {
	for side in Side {
		hand := rig_of(rig, side)
		inward: Vec3 = {0, side == .Left ? -1 : 1, 0}
		stick := along != 0
		normal := weapon.rotate(weapon.conj(item.use_turn[.Right]), inward)
		// Across the item, away from the face; on a stick up over it.
		fingers := weapon.cross(around, normal) * (side == .Left ? -1 : 1)
		if weapon.dot(weapon.rotate(item.use_turn[.Right], fingers), stick ? weapon.UNIT_Z : weapon.UNIT_X) < 0 {
			fingers = -fingers
		}
		palm := s.middle - around * half_along(s, around) * along - normal * (half_along(s, normal) + hand.hand_length * .06)
		// Something small lies further out in the hand.
		reach := clamp(half_along(s, fingers), 0, hand.hand_length * .25)
		palm -= fingers * (hand.hand_length * .2 - reach * .5)
		pose := hand_at(hand, palm, fingers, normal)
		close_on(hand, bvh, &pose)
		item.hands[.Main][side] = pose
	}
	item.has = {.Main = true, .Support = false}
}

// Held up to the face: the palm behind it, the fingers up and round its side.
@(private = "file")
hold_front :: proc(item: ^Item, s: ^Shape, bvh: ^weapon.Mesh_Bvh, rig: ^weapon.Character_Rig) {
	back := weapon.conj(item.use_turn[.Right])
	for side in Side {
		hand := rig_of(rig, side)
		inward: f32 = side == .Left ? -1 : 1
		normal := weapon.rotate(back, weapon.normalize(Vec3{-.65, inward * .75, .1}))
		fingers := weapon.rotate(back, {.1, inward * .35, .93})
		palm := s.middle - normal * (half_along(s, normal) * .8 + hand.hand_length * .07) - fingers * (hand.hand_length * .1)
		pose := hand_at(hand, palm, fingers, normal)
		close_on(hand, bvh, &pose)
		item.hands[.Main][side] = pose
	}
	item.has = {.Main = true, .Support = false}
}

// Between the first two fingers, near their middle joints, the palm to the face.
@(private = "file")
hold_between :: proc(item: ^Item, s: ^Shape, bvh: ^weapon.Mesh_Bvh, rig: ^weapon.Character_Rig, ahead: Vec3) {
	REST := [weapon.Finger_Kind][3]f32{.Thumb = {.25, .3, .3}, .Index = {.12, .2, .12}, .Middle = {.2, .28, .15}, .Ring = {.55, .7, .45}, .Pinky = {.7, .8, .5}}
	for side in Side {
		hand := rig_of(rig, side)
		inward: f32 = side == .Left ? -1 : 1
		back := weapon.conj(item.use_turn[.Right])
		pose := hand_at(hand, {}, weapon.rotate(back, {0, inward * .5, .87}), weapon.rotate(back, {-.97, 0, .24}))
		for kind in pose.has {
			for j in 0 ..< pose.flex_count[kind] {
				pose.flex[kind][j] = REST[kind][j]
			}
		}
		index, middle := weapon.hand_finger(hand, .Index), weapon.hand_finger(hand, .Middle)
		if index == nil || middle == nil {
			continue
		}
		// Apart as far as the item is thick.
		best: f32
		best_spread: [2]f32
		for spread in ([5][2]f32{{}, {.1, -.1}, {-.1, .1}, {.18, -.06}, {-.18, .06}}) {
			pose.spread[.Index], pose.spread[.Middle] = spread[0], spread[1]
			a, b := weapon.finger_segments(hand, &pose, index)[1], weapon.finger_segments(hand, &pose, middle)[1]
			if gap := weapon.distance((a.a + a.b) / 2, (b.a + b.b) / 2); gap > best + .01 {
				best, best_spread = gap, spread
			}
			if best - a.radius - b.radius > 2 * s.size.y {
				break
			}
		}
		pose.spread[.Index], pose.spread[.Middle] = best_spread[0], best_spread[1]
		a, b := weapon.finger_segments(hand, &pose, index)[1], weapon.finger_segments(hand, &pose, middle)[1]
		between := ((a.a + a.b) + (b.a + b.b)) / 4
		// A third of the way from the mouth.
		pose.wrist.pos += s.middle - ahead * s.size.x * .3 - between
		item.hands[.Main][side] = pose
	}
	item.has = {.Main = true, .Support = false}
}

// The back of a flat thing in the palm, fingers on one edge, thumb on the other.
@(private = "file")
flat_hand :: proc(item: ^Item, s: ^Shape, bvh: ^weapon.Mesh_Bvh, rig: ^weapon.Character_Rig, side: Side, turn: Quat, fingers, toward, tall, face: Vec3) -> weapon.Hand_Pose {
	hand := rig_of(rig, side)
	back := weapon.conj(turn)
	palm := s.middle - tall * s.size.x * .2 - face * (s.size.z + hand.hand_length * .07)
	pose := hand_at(hand, palm, weapon.rotate(back, fingers), weapon.rotate(back, toward))
	close_on(hand, bvh, &pose, .75)
	return pose
}

// Both hands at the sides of something open or wide, thumbs to the reader.
@(private = "file")
hold_sides :: proc(item: ^Item, s: ^Shape, bvh: ^weapon.Mesh_Bvh, rig: ^weapon.Character_Rig, stands, face: Vec3) {
	across := weapon.cross(stands, face)
	// To the reader's left.
	if weapon.rotate(item.use_turn[.Right], across).y < 0 {
		across = -across
	}
	for side in Side {
		hand := rig_of(rig, side)
		out: f32 = side == .Left ? 1 : -1
		edge := s.middle + across * out * (half_along(s, across) + hand.hand_length * .1) - stands * half_along(s, stands) * .25
		palm := edge + face * hand.hand_length * .08
		pose := hand_at(hand, palm, -face * .8 + stands * .6, -across * out)
		close_on(hand, bvh, &pose, .7)
		item.hands[.Main][side], item.hands[.Support][side] = pose, pose
	}
	item.has = {.Main = true, .Support = true}
	item.slide = {}
}

// The pieces of a motion in which nobody does it: when it is done then.
@(private)
what_when :: proc(what: What, blocks: []Block, seconds: f32, allocator := context.allocator) -> []Block {
	info := WHATS[what]
	if info.use == .None || what == .Carry_Both || len(blocks) == 0 || seconds < .6 {
		return blocks
	}
	for b in blocks {
		if b.kind == .Use {
			return blocks
		}
	}
	from := min(seconds * .3, 1.2)
	to := info.lasts ? max(seconds - .8, seconds * .75) : min(from + info.seconds, seconds * .8)
	out := make([dynamic]Block, allocator)
	for b in blocks {
		// Not while nobody has it yet.
		if b.kind == .Free || b.to <= from || b.from >= to {
			append(&out, b)
			continue
		}
		start, end := max(b.from, from), min(b.to, to)
		if start - b.from > .05 {
			before := b
			before.to = start
			append(&out, before)
		}
		use := b
		use.from, use.to, use.kind, use.ease, use.sure = start, end, .Use, .6, 1
		append(&out, use)
		if b.to - end > .05 {
			after := b
			after.from, after.ease = end, .6
			append(&out, after)
		} else {
			out[len(out) - 1].to = b.to
		}
	}
	return out[:]
}

// The hand they do it with in this motion: the one that comes closer to where
// it is done, if one does.
@(private)
what_hand :: proc(item: ^Item, body: ^Body, fallback: Side) -> Side {
	#partial switch item.use {
	case .Mouth, .Ear:
	case:
		return fallback
	}
	near := [Side]f32{.Left = max(f32), .Right = max(f32)}
	for &f in body.frames {
		for side in Side {
			near[side] = min(near[side], weapon.distance(f.palm[side], use_place(&f, item.use, side)))
		}
	}
	if min(near[.Left], near[.Right]) > 11 || abs(near[.Left] - near[.Right]) < 2 {
		return fallback
	}
	return near[.Left] < near[.Right] ? .Left : .Right
}

// Level in front of them while the arm hangs: nobody lets a full cup hang.
@(private)
level_at :: proc(item: ^Item, f: ^Body_Frame, side: Side, x: XForm, palm: Vec3) -> XForm {
	if !WHATS[item.what].level || item.use_turn == {} {
		return x
	}
	arm := weapon.safe_normalize(f.hand[side].pos - f.elbow[side], f.forward)
	hangs := smoother((weapon.dot(arm, -f.up) - .2) / .5)
	left := weapon.cross(f.up, f.forward)
	out: f32 = side == .Left ? 1 : -1
	to := XForm{rot = weapon.q_normalize(weapon.q_mul(weapon.from_axes(f.forward, left), level_turn(item)))}
	at := f.shoulder[side] + f.forward * (11 * f.wide) - f.up * 12 - left * out * 1.5
	to.pos = at - weapon.rotate(to.rot, palm)
	// A bent arm keeps it where it is, and level as far as its wrist goes.
	stood := weapon.slerp(x.rot, weapon.q_normalize(weapon.q_mul(weapon.from_to(weapon.rotate(x.rot, level_up(item)), f.up), x.rot)), .6)
	here := XForm{weapon.transform_point(x, palm) - weapon.rotate(stood, palm), stood}
	return {weapon.lerp3(here.pos, to.pos, hangs), weapon.slerp(here.rot, to.rot, hangs)}
}

// As at the mouth, without the tip.
@(private = "file")
level_turn :: proc(item: ^Item) -> Quat {
	up := weapon.rotate(item.use_turn[.Right], level_up(item))
	return weapon.q_normalize(weapon.q_mul(weapon.from_to(up, weapon.UNIT_Z), item.use_turn[.Right]))
}

// What of it is up when it is level: what is up at the mouth, by the nearest of
// its own sides.
@(private = "file")
level_up :: proc(item: ^Item) -> (up: Vec3) {
	at := weapon.rotate(weapon.conj(item.use_turn[.Right]), weapon.UNIT_Z)
	toward := weapon.rotate(weapon.conj(item.use_turn[.Right]), -weapon.UNIT_X)
	// The top of a bottle is at the mouth, not above it.
	best := 0
	value: f32
	for k in 0 ..< 3 {
		if v := abs(at[k]) + (abs(toward[k]) > .9 && item.what == .Drink ? 1 : 0); v > value {
			best, value = k, v
		}
	}
	up[best] = (abs(at[best]) > .3 ? at[best] : toward[best]) < 0 ? -1 : 1
	return
}

@(private = "file")
GUESSES := [?]struct {
	what:  What,
	words: string,
} {
	{.Smoke, "cigar cigarette cig joint pipe vape"},
	{.Call, "phone smartphone telephone mobile handset iphone walkie"},
	{.Drink, "sodacan beercan cup mug glass bottle can soda beer tankard coffee tea drink juice flask wine water"},
	{.Eat, "food apple burger hotdog pizza bread sandwich chip chippacket icecreamcone cone cake cookie fruit banana donut"},
	{.Read, "book newspaper letter paper map magazine note clipboard"},
	{.Aim, "gun pistol rifle revolver camera flashlight torch binoculars"},
	{.Carry_Both, "box crate barrel keg bag basket"},
}

// What is most likely done with an item of this name; .None when it says
// nothing.
what_guess :: proc(name: string) -> What {
	lower := strings.to_lower(name, context.temp_allocator)
	for start := 0; start < len(lower); {
		if lower[start] < 'a' || lower[start] > 'z' {
			start += 1
			continue
		}
		end := start
		for end < len(lower) && lower[end] >= 'a' && lower[end] <= 'z' {
			end += 1
		}
		word := lower[start:end]
		start = end
		for g in GUESSES {
			for known in strings.fields(g.words, context.temp_allocator) {
				// A word of its own, or the last part of one: coffeemug.
				if word == known || len(known) > 3 && strings.has_suffix(word, known) || word == strings.concatenate({known, "s"}, context.temp_allocator) || len(word) > len(known) && len(known) == 3 && known != "can" && strings.has_suffix(word, known) {
					return g.what
				}
			}
		}
	}
	return .None
}
