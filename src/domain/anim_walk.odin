package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

import "../formats/model"

// A walk for any body with legs: which foot stands when, how long a step is
// and how the trunk goes with it, all worked out from the legs' length and the
// speed. Animals of every size move alike at the same Froude number
// (v*v / (g * leg length); Alexander 1983), so nothing here is set in metres.
//
// A foot that stands is fixed to the ground, and the trunk is carried over the
// feet that stand as a weight on them is: where their push is known, its
// second derivative is, and a walk repeats, so each of its waves is that push
// divided by the square of its rate. A slow walk then leans over every
// support, a fast one hardly has the time to, and a run flies as far as its
// feet threw it.
//
// Places are measured ahead, left and up of the model's origin, the axes s&box
// has too; up is from the ground.

Walk_Gait :: enum u8 {
	// Whatever suits the speed.
	Auto,
	// Three feet down at least with four legs or more; one with two.
	Walk,
	// One foot after another along each side, from the back to the front.
	Wave,
	// Each side has one foot in the air.
	Ripple,
	// Every second foot together: a run on two legs, a trot on four, the
	// tripod of six.
	Alternate,
	// Each side's legs together, as a camel goes.
	Pace,
	// The hind legs, then the front ones.
	Gallop,
}

Walk_Settings :: struct {
	// Metres a second; 0 for the speed its legs are made for.
	speed:       f32,
	gait:        Walk_Gait,
	// Times what it would do by itself.
	step_height: f32,
	stride:      f32,
	bob:         f32,
	lean:        f32,
	// Degrees a second, to the left.
	turn:        f32,
}

WALK_SETTINGS :: Walk_Settings {
	step_height = 1,
	stride      = 1,
	bob         = 1,
	lean        = 1,
}

Walk_Leg :: struct {
	// In Anim_Body.feet.
	foot:       int,
	// From where it joins the body to the bone that is held over the ground.
	chain:      []int,
	left:       bool,
	// Counted from the back along its side.
	row:        int,
	// It hangs from the trunk's far end, not from the hips.
	front:      bool,
	// The middle of its sole on the ground, as it stands.
	home:       [3]f32,
	// The sole's back end, where it rolls in front (the toe's joint, or its
	// front end) and the bone held, from there.
	heel, ball: [3]f32,
	held:       [3]f32,
	socket:     [3]f32,
	length:     f32,
	// The bone past the one held, which stays flat while the heel rises; -1
	// for none.
	toe:        int,
	// Its share of the weight.
	load:       f32,
	// How much the foot rolls from heel to ball: all of it where the sole is
	// long for the leg, none on a hoof.
	roll:       f32,
	// How far it can be tipped forward and back before its own toes or heel
	// go into the ground, radians.
	push:       f32,
	strike:     f32,
	// Which way it folds when it is straight, in model space.
	pole:       [3]f32,
}

// A bone of the trunk: how far along it from the hips to the chest, and how
// much of their turns it takes back, as the head does.
Walk_Trunk :: struct {
	bone:   int,
	along:  f32,
	steady: f32,
}

Walk_Arm :: struct {
	upper, lower: int,
	left:         bool,
}

Walk_Body :: struct {
	body:    Anim_Body,
	// The bone that carries all of it: one above the hips where more than the
	// legs and the trunk hangs there.
	hips:    int,
	// Ahead, left and up in model space.
	axes:    [3][3]f32,
	// The pose it walks from: its rest, the arms let down.
	base:    []Transform,
	world:   []Transform,
	legs:    []Walk_Leg,
	// Legs on the longer side.
	rows:    int,
	// The length speeds are measured by, and gravity, in the skeleton's units.
	height:  f32,
	gravity: f32,
	// The middle of its weight.
	center:  [3]f32,
	// From the hind feet to the front ones, and the least between two
	// neighbours of a side; 0 without.
	apart:   f32,
	beside:  f32,
	trunk:   []Walk_Trunk,
	arms:    []Walk_Arm,
	tails:   [][]int,
	// What the neck keeps as high as it is when the body goes lower, from
	// where the neck begins: the head of a level neck, or the lowest skin of
	// one that hangs to the ground, which the head then turns with too. None
	// for an upright one.
	neck:    [][3]f32,
	hangs:   bool,
	// It is turned up to the back, not to the front.
	back:    bool,
	// How far the belly is from the ground.
	clear:   f32,
}

WALK_WAVES :: 4

// A movement that repeats with every cycle: the cosine and the sine of each
// of its waves.
Walk_Wave :: [WALK_WAVES][2][3]f32

// How a body walks at one speed: all that the clip and ToolgunWalk.cs need to
// know, so the two look alike.
Walk_Pace :: struct {
	gait:    Walk_Gait,
	// Units a second, seconds, and the share of them a foot stands.
	speed:   f32,
	cycle:   f32,
	duty:    f32,
	// Radians a second, to the left.
	turn:    f32,
	// When in the cycle each leg comes down.
	offsets: []f32,
	lift:    f32,
	// How far a foot is tipped up as it lands, rolls off its ball as it
	// leaves, and hangs in the air; radians.
	strike, push, hang: f32,
	// How much lower than at rest the body goes so that its legs reach.
	crouch:  f32,
	lean:    f32,
	bank:    f32,
	// How far the arms swing, and how far the elbows are bent.
	swing:   f32,
	elbow:   f32,
	tail:    f32,
	// Where its weight has to be over its feet all the time.
	shift:   [3]f32,
	// Where it goes from there, and how the hips and the chest turn: about
	// ahead (left side up), left (nose down) and up (to the left).
	move:    Walk_Wave,
	hips:    Walk_Wave,
	chest:   Walk_Wave,
}

@(private = "file")
GRAVITY :: f32(9.81)

// Of a leg's length, how far it is stretched at most: a straight knee snaps.
@(private = "file")
WALK_REACH :: f32(.985)

// The same in the air: a leg goes straight before its foot comes down.
@(private = "file")
WALK_SWING_REACH :: f32(.997)

// Of the leg height, how much lower than at rest a body may walk.
@(private = "file")
WALK_CROUCH :: f32(.12)

@(private = "file")
WALK_SAMPLES :: 64

// Reads what walking needs from a body; ok is false when nothing stands.
walk_body :: proc(body: Anim_Body, allocator := context.allocator) -> (w: Walk_Body, ok: bool) {
	context.allocator = allocator
	if len(body.feet) == 0 {
		return
	}
	w.body = body
	up := body.profile.up
	ahead := linalg.normalize(body.profile.forward - up * linalg.dot(body.profile.forward, up))
	w.axes = {ahead, linalg.cross(up, ahead), up}
	n := len(body.skeleton.bones)
	rest := len(body.standing.bones) == n && !walk_rest_stands(body) ? body.standing : body.skeleton
	w.hips = walk_hips(body)
	w.base, w.world = make([]Transform, n), make([]Transform, n)
	for bone, i in rest.bones {
		w.base[i] = bone.rest
	}
	anim_world(body.skeleton, w.base, w.world)
	w.trunk = walk_trunk(w)
	if len(body.feet) <= 2 {
		w.arms = walk_arms(&w)
	}
	tails := make([dynamic][]int)
	for limb in body.profile.limbs {
		if limb.role == .Tail {
			append(&tails, limb.chain.bones)
		}
	}
	w.tails = tails[:]

	// The skin in that pose.
	pose := Clip {
		frames       = 1,
		bone_count   = n,
		translations = make([][3]f32, n, context.temp_allocator),
		rotations    = make([]quaternion128, n, context.temp_allocator),
		scales       = make([][3]f32, n, context.temp_allocator),
	}
	anim_set_frame(&pose, 0, w.base)
	take := anim_take(body, pose, false, context.temp_allocator)

	w.gravity = GRAVITY / body.meters
	kilos: f32
	for m in body.masses {
		w.center += m.kilos * walk_place(w, model.transform_point(w.world[m.bone], m.at))
		kilos += m.kilos
	}
	w.center = kilos > 0 ? w.center / kilos : walk_place(w, w.world[w.hips].translation)

	w.legs = make([]Walk_Leg, len(body.feet))
	for foot, i in body.feet {
		leg := &w.legs[i]
		leg.foot, leg.toe, leg.chain = i, -1, foot.chain
		whole := body.profile.limbs[foot.limb].chain.bones
		long :: proc(w: Walk_Body, chain: []int) -> (length: f32) {
			for b, k in chain[1:] {
				length += linalg.length(w.world[b].translation - w.world[chain[k]].translation)
			}
			return
		}
		height :: proc(w: Walk_Body, bone: int) -> f32 {
			return walk_place(w, w.world[bone].translation).z
		}
		// On its toes, as an elephant or a cat, the heel is a joint of the leg.
		for k := len(leg.chain); k < len(whole) && height(w, leg.chain[k - 1]) > .4 * long(w, leg.chain); k += 1 {
			leg.chain = whole[:k + 1]
		}
		if len(body.feet) <= 4 && len(whole) > 4 && len(leg.chain) > 3 {
			// A shoulder blade lies in the body and is no part that steps.
			leg.chain = leg.chain[len(whole) - 4:]
		}
		leg.length = long(w, leg.chain)
		held := walk_place(w, w.world[leg.chain[len(leg.chain) - 1]].translation)
		leg.socket = walk_place(w, w.world[leg.chain[0]].translation)
		if k := len(leg.chain); k < len(whole) {
			leg.toe = whole[k]
		}
		lo, hi := held, held
		if len(foot.soles) > 0 {
			lo, hi = max(f32), min(f32)
			for s in foot.soles {
				p := walk_place(w, take.skin[s])
				for axis in 0 ..< 3 {
					lo[axis], hi[axis] = min(lo[axis], p[axis]), max(hi[axis], p[axis])
				}
			}
		}
		middle := (lo + hi) * .5
		ball := [3]f32{hi.x, 0, 0}
		if leg.toe >= 0 {
			// The heel rises about the toe's joint, with the toe left flat.
			joint := walk_place(w, w.world[leg.toe].translation)
			ball = {clamp(joint.x, middle.x, max(hi.x, middle.x)), 0, max(joint.z - lo.z, 0)}
		}
		leg.home = {middle.x, middle.y, 0}
		leg.heel, leg.ball = {lo.x - middle.x, 0, 0}, ball - {middle.x, 0, 0}
		// Without skin the bone itself stands at the height it has.
		leg.held = held - {middle.x, middle.y, len(foot.soles) > 0 ? lo.z : 0}
		leg.roll = clamp((leg.ball.x - leg.heel.x) / (.16 * leg.length), 0, 1)
		leg.push, leg.strike = 1, 1
		for p, s in body.outline {
			if !anim_below(body.skeleton, p.bone, leg.chain[len(leg.chain) - 1]) || (leg.toe >= 0 && anim_below(body.skeleton, p.bone, leg.toe)) {
				continue
			}
			at := walk_place(w, take.skin[s]) - {middle.x, middle.y, lo.z}
			spare := at.z + .008 * leg.length
			if ahead := at.x - leg.ball.x; ahead > 0 {
				leg.push = min(leg.push, math.atan2(spare, ahead))
			}
			if behind := leg.heel.x - at.x; behind > 0 {
				leg.strike = min(leg.strike, math.atan2(spare, behind))
			}
		}
		leg.pole = walk_pole(w, leg.chain)
	}
	walk_rows(&w)
	walk_loads(&w)
	walk_low(&w, take)
	for leg in w.legs {
		w.height += max(leg.socket.z - leg.held.z, .45 * leg.length) / f32(len(w.legs))
	}
	if len(w.legs) == 2 {
		// On two legs the feet go close to one line, as far as they pass.
		for &leg in w.legs {
			wide: f32
			for p, s in body.outline {
				if anim_below(body.skeleton, p.bone, leg.chain[len(leg.chain) - 1]) {
					wide = max(wide, abs(walk_place(w, take.skin[s]).y - leg.home.y))
				}
			}
			y := min(abs(leg.home.y), max(.07 * w.height, 1.2 * wide + .02 * w.height))
			leg.home.y = leg.left ? y : -y
		}
	}
	return w, true
}

// A place of model space ahead, left and up, and back.
walk_place :: proc(w: Walk_Body, p: [3]f32) -> [3]f32 {
	return {linalg.dot(p, w.axes.x), linalg.dot(p, w.axes.y), linalg.dot(p, w.axes.z) - w.body.ground}
}

walk_point :: proc(w: Walk_Body, p: [3]f32) -> [3]f32 {
	return w.axes.x * p.x + w.axes.y * p.y + w.axes.z * (p.z + w.body.ground)
}

// A turn about ahead, then left, then up, in model space.
@(private = "file")
walk_rotation :: proc(w: Walk_Body, turn: [3]f32) -> quaternion128 {
	return linalg.quaternion_angle_axis_f32(turn.z, w.axes.z) * linalg.quaternion_angle_axis_f32(turn.y, w.axes.y) * linalg.quaternion_angle_axis_f32(turn.x, w.axes.x)
}

// The same turn of a place.
@(private = "file")
walk_turned :: proc(p, turn: [3]f32) -> [3]f32 {
	q := linalg.quaternion_angle_axis_f32(turn.z, [3]f32{0, 0, 1}) * linalg.quaternion_angle_axis_f32(turn.y, [3]f32{0, 1, 0}) * linalg.quaternion_angle_axis_f32(turn.x, [3]f32{1, 0, 0})
	return model.rotate(q, p)
}

// The way a limb is bent at rest, or would be if it were not straight: a knee
// goes ahead, a leg spread to the side goes up.
@(private = "file")
walk_pole :: proc(w: Walk_Body, chain: []int) -> [3]f32 {
	a, b := w.world[chain[0]].translation, w.world[chain[len(chain) - 1]].translation
	along := linalg.normalize0(b - a)
	bend: [3]f32
	for c in chain[1:] {
		d := w.world[c].translation - a
		if d -= along * linalg.dot(d, along); linalg.length2(d) > linalg.length2(bend) {
			bend = d
		}
	}
	if linalg.length(bend) > .02 * linalg.length(b - a) {
		return linalg.normalize(bend)
	}
	return abs(linalg.dot(along, w.axes.z)) > .7 ? w.axes.x : w.axes.z
}

// Whether the model's own pose has all its feet on the ground. One taken from
// a clip may lean into a blow.
@(private = "file")
walk_rest_stands :: proc(body: Anim_Body) -> bool {
	for foot in body.feet {
		low := max(f32)
		for s in foot.soles {
			low = min(low, linalg.dot(body.outline[s].rest, body.profile.up) - body.ground)
		}
		if low > .08 * body.size {
			return false
		}
	}
	return true
}

@(private = "file")
walk_hips :: proc(body: Anim_Body) -> int {
	bones := body.skeleton.bones
	hips := body.hips
	for bones[hips].parent >= 0 {
		above := bones[hips].parent
		more := false
		for p in body.outline {
			more ||= !anim_below(body.skeleton, p.bone, hips) && anim_below(body.skeleton, p.bone, above)
		}
		if !more {
			break
		}
		hips = above
	}
	return hips
}

// What is near the ground besides the feet: the belly, which says how low the
// body may go, and a head or a trunk that hangs.
@(private = "file")
walk_low :: proc(w: ^Walk_Body, take: Anim_Take) {
	body := w.body
	first, last := -1, w.trunk[len(w.trunk) - 1].bone
	for t in w.trunk {
		if first < 0 && t.steady > 0 {
			first = t.bone
		}
	}
	w.clear = max(f32)
	low := max(f32)
	hanging := make([dynamic][3]f32, context.temp_allocator)
	next: for p, i in body.outline {
		at := walk_place(w^, take.skin[i])
		if first >= 0 && anim_below(body.skeleton, p.bone, first) {
			append(&hanging, at)
			low = min(low, at.z)
			continue
		}
		for leg in w.legs {
			if anim_below(body.skeleton, p.bone, leg.chain[0]) {
				continue next
			}
		}
		for tail in w.tails {
			if anim_below(body.skeleton, p.bone, tail[0]) {
				continue next
			}
		}
		for hand in body.hands {
			if anim_below(body.skeleton, p.bone, hand.chain[0]) {
				continue next
			}
		}
		if anim_below(body.skeleton, p.bone, w.hips) {
			w.clear = min(w.clear, at.z)
		}
	}
	if first < 0 || len(w.legs) <= 2 {
		return
	}
	joint := walk_place(w^, w.world[first].translation)
	if low < .12 * w.body.profile.height {
		// The way that lifts it with the smaller turn.
		w.hangs = true
		front, back := make([][3]f32, len(hanging), context.temp_allocator), make([][3]f32, len(hanging), context.temp_allocator)
		for p, i in hanging {
			front[i] = p - joint
			back[i] = {-front[i].x, 0, front[i].z}
		}
		lift := .1 * w.height
		w.back = walk_raise(back, true, lift) < walk_raise(front, true, lift)
		points := w.back ? back : front
		// Those that are the lowest at some turn.
		kept := make([dynamic][3]f32)
		for k in 0 ..= 18 {
			turn := .05 * f32(k)
			best := points[0]
			for p in points {
				if p.x * math.sin(turn) + p.z * math.cos(turn) < best.x * math.sin(turn) + best.z * math.cos(turn) {
					best = p
				}
			}
			if !slice.contains(kept[:], best) {
				append(&kept, best)
			}
		}
		w.neck = kept[:]
	} else if head := walk_place(w^, w.world[last].translation) - joint; head.x > .15 * body.size && head.x > .7 * abs(head.z) {
		w.neck = slice.clone([][3]f32{head})
	}
}

// How far a neck has to turn up for what it carries to be so much higher. A
// level one turns down as well; one that hangs has no need to.
walk_raise :: proc(neck: [][3]f32, hangs: bool, by: f32) -> f32 {
	if hangs && by <= 0 {
		return 0
	}
	higher :: proc(neck: [][3]f32, turn: f32) -> f32 {
		was, is := max(f32), max(f32)
		for p in neck {
			was = min(was, p.z)
			is = min(is, p.x * math.sin(turn) + p.z * math.cos(turn))
		}
		return is - was
	}
	STEP :: f32(.1)
	lo := hangs ? f32(0) : -.9
	for lo < .9 && higher(neck, lo + STEP) < by {
		lo += STEP
	}
	hi := lo + STEP
	for _ in 0 ..< 12 {
		a := (lo + hi) * .5
		if higher(neck, a) < by {
			lo = a
		} else {
			hi = a
		}
	}
	return hi
}

@(private = "file")
walk_trunk :: proc(w: Walk_Body) -> []Walk_Trunk {
	body := w.body
	list := make([dynamic]Walk_Trunk)
	append(&list, Walk_Trunk{bone = w.hips})
	for segment, s in body.profile.trunk {
		for bone, i in segment.bones {
			known := bone == w.hips || !anim_below(body.skeleton, bone, w.hips)
			for t in list {
				known ||= t.bone == bone
			}
			if known {
				continue
			}
			share := f32(i + 1) / f32(len(segment.bones))
			append(&list, s == 0 ? Walk_Trunk{bone, share, 0} : Walk_Trunk{bone, 1, share})
		}
	}
	return list[:]
}

// Lets the arms of an upright body down to its sides, as far out as clears
// them, and says which bones swing.
@(private = "file")
walk_arms :: proc(w: ^Walk_Body) -> []Walk_Arm {
	body := w.body
	arms := make([dynamic]Walk_Arm)
	rest := make([]Transform, len(body.skeleton.bones), context.temp_allocator)
	model.rest_world(body.skeleton, rest)
	for hand in body.hands {
		chain := hand.chain
		if len(chain) < 3 {
			continue
		}
		long :: proc(w: ^Walk_Body, a, b: int) -> f32 {
			return linalg.length(w.world[b].translation - w.world[a].translation)
		}
		// A collar bone is short beside the arm it carries.
		first := 0
		if len(chain) >= 4 && long(w, chain[0], chain[1]) < .7 * long(w, chain[1], chain[2]) {
			first = 1
		}
		arm := Walk_Arm{upper = chain[first], lower = chain[first + 1]}
		shoulder := walk_place(w^, w.world[arm.upper].translation)
		end := walk_place(w^, w.world[hand.bone].translation)
		arm.left = shoulder.y > 0
		side := f32(arm.left ? 1 : -1)
		length := long(w, arm.upper, arm.lower) + linalg.length(w.world[hand.bone].translation - w.world[arm.lower].translation)
		// How thick the lower arm is, and how wide the body is beside it when
		// it hangs.
		wide, thick: f32
		elbow := walk_place(w^, w.world[arm.lower].translation)
		along := linalg.normalize0(end - elbow)
		skin := body.volumes
		for p, i in skin.sample_rest {
			at := walk_place(w^, p)
			if int(skin.sample_bone[i]) == arm.lower {
				off := at - elbow
				thick = max(thick, linalg.length(off - along * linalg.dot(off, along)))
			} else if part := skin.sample_part[i]; part >= 0 && skin.parts[part].role != .Arm && at.z < shoulder.z - .5 * length && at.z > shoulder.z - 1.1 * length {
				wide = max(wide, side * at.y)
			}
		}
		out := math.asin(clamp((wide + thick + .03 * length - side * shoulder.y) / max(.8 * length, 1e-6), .07, .5))
		if away := linalg.normalize0(end - shoulder); math.acos(clamp(-away.z, -1, 1)) > out + .1 {
			to := w.axes.y * (side * math.sin(out)) - w.axes.z * math.cos(out)
			turn := rotation_between(w.world[hand.bone].translation - w.world[arm.upper].translation, to)
			above := w.world[body.skeleton.bones[arm.upper].parent]
			w.base[arm.upper].rotation = linalg.normalize(conj(above.rotation) * turn * w.world[arm.upper].rotation)
			anim_world(body.skeleton, w.base, w.world)
		}
		// One as long as the body is high is carried bent, or its fingers would
		// go through the ground.
		far := linalg.length(rest[hand.bone].translation - rest[arm.lower].translation)
		for p in body.outline {
			if anim_below(body.skeleton, p.bone, arm.lower) {
				far = max(far, linalg.length(p.rest - rest[arm.lower].translation))
			}
		}
		elbow = walk_place(w^, w.world[arm.lower].translation)
		hangs := linalg.normalize0(w.world[hand.bone].translation - w.world[arm.lower].translation)
		if room := elbow.z - .2 * shoulder.z; -linalg.dot(hangs, w.axes.z) * far > room {
			down := clamp(room / far, .1, 1)
			to := w.axes.x * math.sqrt(1 - down * down) - w.axes.z * down
			above := w.world[body.skeleton.bones[arm.lower].parent]
			w.base[arm.lower].rotation = linalg.normalize(conj(above.rotation) * rotation_between(hangs, to) * w.world[arm.lower].rotation)
			anim_world(body.skeleton, w.base, w.world)
		}
		append(&arms, arm)
	}
	return arms[:]
}

// Which side each leg is on and how many are behind it there. Where a side
// lacks a leg, its others keep the rows of those they stand beside, so the
// missing one is a gap in the steps.
@(private = "file")
walk_rows :: proc(w: ^Walk_Body) {
	wide: f32
	for leg in w.legs {
		wide = max(wide, abs(leg.home.y))
	}
	sides: [2][dynamic]int
	for &side in sides {
		side.allocator = context.temp_allocator
	}
	middle := make([dynamic]int, context.temp_allocator)
	for leg, i in w.legs {
		if abs(leg.home.y) < .2 * wide || wide == 0 {
			append(&middle, i)
		} else {
			append(&sides[leg.home.y > 0 ? 0 : 1], i)
		}
	}
	for i in middle {
		append(&sides[len(sides[0]) <= len(sides[1]) ? 0 : 1], i)
	}
	for &side in sides {
		for i in 1 ..< len(side) {
			for k := i; k > 0 && w.legs[side[k]].home.x < w.legs[side[k - 1]].home.x; k -= 1 {
				side[k], side[k - 1] = side[k - 1], side[k]
			}
		}
	}
	long := len(sides[0]) >= len(sides[1]) ? 0 : 1
	w.rows = len(sides[long])
	for i, row in sides[long] {
		w.legs[i].row = row
	}
	free := 0
	for i, k in sides[1 - long] {
		best := free
		// As many rows have to be left as legs still come.
		for row in free ..= w.rows - (len(sides[1 - long]) - k) {
			if abs(w.legs[sides[long][row]].home.x - w.legs[i].home.x) < abs(w.legs[sides[long][best]].home.x - w.legs[i].home.x) {
				best = row
			}
		}
		w.legs[i].row, free = best, best + 1
	}
	for side, s in sides {
		for i, k in side {
			w.legs[i].left = s == 0
			if k > 0 {
				// Those that step beside each other are in each other's way less.
				d := w.legs[i].home - w.legs[side[k - 1]].home
				gap := math.sqrt(d.x * d.x + 4 * d.y * d.y)
				w.beside = w.beside == 0 ? gap : min(w.beside, gap)
			}
		}
	}
	back, front := max(f32), min(f32)
	for leg in w.legs {
		back, front = min(back, leg.home.x), max(front, leg.home.x)
	}
	w.apart = w.rows > 1 ? front - back : 0
	for &leg in w.legs {
		leg.front = w.rows > 1 && leg.home.x > (back + front) * .5
	}
}

// How the weight is shared when all the feet stand: evenly, but for what it
// takes to have the middle of them under the middle of the body.
@(private = "file")
walk_loads :: proc(w: ^Walk_Body) {
	count := f32(len(w.legs))
	mean, size: [2]f32
	for leg in w.legs {
		mean += leg.home.xy / count
	}
	xx, xy, yy: f32
	for leg in w.legs {
		d := leg.home.xy - mean
		xx, xy, yy = xx + d.x * d.x, xy + d.x * d.y, yy + d.y * d.y
		size.x = max(size.x, leg.length)
	}
	xx, yy = xx + .01 * size.x * size.x, yy + .01 * size.x * size.x
	off := w.center.xy - mean
	det := xx * yy - xy * xy
	a, b := (off.x * yy - off.y * xy) / det, (off.y * xx - off.x * xy) / det
	sum: f32
	for &leg in w.legs {
		d := leg.home.xy - mean
		leg.load = max(1 / count + a * d.x + b * d.y, .1 / count)
		sum += leg.load
	}
	for &leg in w.legs {
		leg.load /= sum
	}
}

// The gaits a body has by itself, slowest first.
@(private = "file")
walk_gaits :: proc(w: Walk_Body) -> []Walk_Gait {
	switch {
	case len(w.legs) == 1:
		return slice.clone([]Walk_Gait{.Alternate}, context.temp_allocator)
	case w.rows == 1, len(w.legs) == 3:
		return slice.clone([]Walk_Gait{.Walk, .Alternate}, context.temp_allocator)
	case w.rows == 2:
		return slice.clone([]Walk_Gait{.Walk, .Alternate, .Gallop}, context.temp_allocator)
	}
	return slice.clone([]Walk_Gait{.Wave, .Ripple, .Alternate}, context.temp_allocator)
}

// Why a body cannot go a gait, "" when it can.
walk_gait_problem :: proc(w: Walk_Body, gait: Walk_Gait) -> string {
	legs := len(w.legs)
	#partial switch gait {
	case .Walk:
		return legs == 1 ? "one leg can only hop: leave --gait out" : ""
	case .Wave:
		return w.rows < 2 ? "a wave needs two legs on a side" : ""
	case .Ripple:
		return w.rows < 3 ? "a ripple needs three legs on a side" : ""
	case .Pace:
		return w.rows < 2 || legs < 4 ? "a pace needs four legs" : ""
	case .Gallop:
		return w.rows != 2 || legs != 4 ? "a gallop needs four legs" : ""
	}
	return ""
}

// What a gait is called on so many legs.
walk_gait_name :: proc(gait: Walk_Gait, legs: int) -> string {
	switch gait {
	case .Auto:
		return "auto"
	case .Walk:
		return "walk"
	case .Wave:
		return "wave"
	case .Ripple:
		return "ripple"
	case .Alternate:
		return legs == 1 ? "hop" : legs <= 3 ? "run" : legs == 4 ? "trot" : legs <= 6 ? "tripod" : "alternate"
	case .Pace:
		return "pace"
	case .Gallop:
		return "gallop"
	}
	return ""
}

walk_gait_from :: proc(name: string) -> (gait: Walk_Gait, ok: bool) {
	switch name {
	case "auto":
		return .Auto, true
	case "walk":
		return .Walk, true
	case "wave":
		return .Wave, true
	case "ripple":
		return .Ripple, true
	case "run", "trot", "tripod", "alternate", "hop":
		return .Alternate, true
	case "pace":
		return .Pace, true
	case "gallop":
		return .Gallop, true
	}
	return
}

// The speed its legs are made for, in units a second.
walk_own_speed :: proc(w: Walk_Body) -> f32 {
	froude := f32(len(w.legs) <= 2 ? .2 : w.rows <= 2 ? .07 : .05)
	return math.sqrt(froude * w.gravity * w.height)
}

// The fastest each gait goes, in units a second.
walk_fastest :: proc(w: Walk_Body, gait: Walk_Gait, settings: Walk_Settings) -> f32 {
	lo, hi := f32(0), 6 * math.sqrt(w.gravity * w.height)
	for _ in 0 ..< 14 {
		v := (lo + hi) * .5
		if _, ok := walk_pace(w, gait, v, settings, context.temp_allocator); ok {
			lo = v
		} else {
			hi = v
		}
	}
	return lo
}

// A stretch of speeds a body goes in one gait.
Walk_Range :: struct {
	gait:     Walk_Gait,
	from, to: f32,
}

// The gaits for every speed up to the fastest, as settings choose.
walk_ranges :: proc(w: Walk_Body, settings: Walk_Settings, allocator := context.allocator) -> []Walk_Range {
	list := make([dynamic]Walk_Range, allocator)
	gaits := walk_gaits(w)
	if settings.gait == .Walk && w.rows > 2 {
		// Five legs in two groups stand on two.
		gaits = len(w.legs) >= 2 * w.rows ? gaits : gaits[:2]
	} else if settings.gait != .Auto {
		gaits = {settings.gait}
	}
	from: f32
	for gait, i in gaits {
		to := walk_fastest(w, gait, settings)
		// A gait is left before its end: there its legs go as fast as they can.
		if i < len(gaits) - 1 {
			to *= .93
			limit := f32(gait == .Walk && len(w.legs) <= 2 ? .5 : gait == .Alternate ? 2.5 : 1)
			to = min(to, math.sqrt(limit * w.gravity * w.height))
		}
		if to > from * 1.02 {
			append(&list, Walk_Range{gait, from, to})
			from = to
		}
	}
	return list[:]
}

// How a body goes at a speed (units a second) in a gait, which is not Auto.
// ok is false when its legs are too short or too slow for it. cycle sets the
// time of one cycle, for a clip of whole frames; 0 finds it.
walk_pace :: proc(w: Walk_Body, gait: Walk_Gait, speed: f32, settings: Walk_Settings, allocator := context.allocator, cycle: f32 = 0) -> (p: Walk_Pace, ok: bool) {
	legs := len(w.legs)
	beat := math.sqrt(w.height / w.gravity)
	froude := speed * speed / (w.gravity * w.height)
	p.gait, p.speed = gait, speed
	p.turn = settings.turn * math.RAD_PER_DEG
	p.offsets = make([]f32, legs, allocator)

	// How long a foot stands. A walk always has a foot on the ground; the
	// faster the run, the longer it has none.
	spacing: f32
	switch gait {
	case .Auto, .Walk, .Wave:
		if w.rows == 1 {
			p.duty = .66 - .08 * min(math.sqrt(froude / .5), 1)
		} else {
			spacing = 1 / f32(2 * w.rows)
			p.duty = 1 - spacing + .02
		}
	case .Ripple:
		spacing = 1 / f32(w.rows)
		p.duty = 1 - spacing + .015
	case .Alternate, .Pace:
		p.duty = w.rows > 2 ? clamp(.56 - .4 * froude, .51, .56) : clamp(.5 * math.pow(max(froude, 1e-4) / .5, -.24), .25, .62)
		if legs == 1 {
			p.duty = min(p.duty, .5)
		}
	case .Gallop:
		p.duty = clamp(.42 * math.pow(max(froude, 1e-4) / 2, -.2), .22, .42)
	}

	// Strides grow with speed, less than it does.
	stride := 2.3 * w.height * math.pow(max(froude, 1e-5), .3) * settings.stride
	quickest := beat * (gait == .Alternate || gait == .Gallop ? .85 : .75) / (1 - p.duty)
	p.cycle = cycle > 0 ? cycle : clamp(speed > 1e-6 ? stride / speed : max(f32), quickest, 9 * beat)
	if gait != .Gallop && legs > 1 {
		// Going slowly a foot waits longer, it is not carried slower.
		p.duty = max(p.duty, 1 - 2.2 * beat / p.cycle)
	}
	duty := p.duty
	for leg, i in w.legs {
		side := f32(leg.left ? 0 : .5)
		#partial switch gait {
		case .Alternate:
			p.offsets[i] = f32((leg.row + (leg.left ? 0 : 1)) % 2) * .5
		case .Pace:
			p.offsets[i] = side
		case .Gallop:
			p.offsets[i] = (leg.front ? .36 : 0) + (leg.left ? 0 : .1)
		case:
			p.offsets[i] = math.mod(side + f32(leg.row) * spacing, 1)
		}
	}

	quick := min(froude, 1)
	p.lift = w.height * settings.step_height * (legs <= 2 ? .07 + .06 * quick : w.rows <= 2 ? .1 + .08 * quick : .2)
	upright := legs <= 2
	run := upright ? clamp((.56 - duty) / .1, 0, 1) : 0
	p.lean = upright ? (.02 + .07 * math.sqrt(min(froude, 4))) * settings.lean : 0
	p.bank = math.atan(speed * p.turn / w.gravity) * (upright ? .7 : .35) * settings.lean
	most := min(w.height * (WALK_CROUCH + (w.rows > 2 ? .08 : 0)), max(.8 * w.clear, .03 * w.height))

	for _ in 0 ..< 40 {
		sweep := speed * duty * p.cycle
		part := min(sweep / (.75 * w.height), 1)
		p.push, p.strike = .6 * part, .3 * part * (1 - .6 * run)
		p.hang = w.rows <= 2 ? .35 * part : 0
		p.swing = linalg.lerp(.42 * part, .62, run)
		p.elbow = linalg.lerp(.22, 1.35, run)
		p.tail = .15 * part
		walk_carry(w, &p, settings, sweep)
		walk_vault(w, &p, settings)
		need, reached := walk_crouch(w, p)
		// Neighbours that step in turn must not step on each other.
		clear := w.rows < 3 || sweep <= .85 * w.beside
		if reached && need <= most && clear {
			p.crouch = need
			return p, true
		}
		if cycle > 0 || p.cycle <= quickest * 1.001 {
			break
		}
		p.cycle = max(p.cycle * .95, quickest)
	}
	return p, false
}

// Where a leg's foot is at a moment of its own cycle (0 as it comes down).
Walk_Step :: struct {
	// The sole's middle, as if it were flat; ahead, left, up.
	at:      [3]f32,
	// How far the toes point down and how far it is turned to the left.
	tip:     f32,
	heading: f32,
	// How much of the tip the toe takes back.
	flat:    f32,
	// Its share of what it carries.
	load:    f32,
	stands:  bool,
}

// The way of a foot through the air: its share of the step, still at both
// ends, and its height. A softer end would have it over its place well before
// the body is near, and the leg stretched after it.
walk_arc :: proc(s: f32) -> (along, high: f32) {
	along = s * s * (3 - 2 * s)
	// Up quicker than down: most things in the way are at the beginning.
	r := 1 - s
	high = s * s * r * r * r / .03456
	return
}

// How a foot is tipped at a share of its stand, or of its way through the
// air: of a pace's push, strike and hang, and of what the toe takes back.
walk_tips :: proc(s: f32, stands: bool) -> (push, strike, hang, flat: f32) {
	if stands {
		return walk_ease((s - .55) / .45), 1 - walk_ease(s / .25), 0, 1
	}
	return 1 - walk_ease(s), walk_ease(s), 6.75 * s * (1 - s) * (1 - s), 1 - walk_ease(s / .4)
}

walk_step :: proc(w: Walk_Body, p: Walk_Pace, leg: Walk_Leg, at: f32) -> (step: Walk_Step) {
	// Seconds since the middle of its stand, when it is where it is at rest.
	since := (at - p.duty * .5) * p.cycle
	place := leg.home
	step.stands = at < p.duty
	s := step.stands ? at / p.duty : (at - p.duty) / (1 - p.duty)
	push, strike, hang, flat := walk_tips(s, step.stands)
	step.tip = leg.roll * (min(p.push, leg.push) * push - min(p.strike, leg.strike) * strike) + (1 - leg.roll) * p.hang * hang
	step.flat = flat
	if step.stands {
		ramp := clamp(.5 - 2.5 * (p.duty - .5), .2, .5)
		step.load = walk_ease(s / ramp) * walk_ease((1 - s) / ramp)
	} else {
		along, high := walk_arc(s)
		// It comes down where the body will be half a stand later.
		turn := p.turn * p.cycle
		next := walk_way(p, p.cycle) + walk_turned(leg.home, {0, 0, turn})
		place = linalg.lerp(place, next, along)
		place.z = p.lift * high
		step.heading = turn * along
	}
	step.at = walk_turned(place - walk_way(p, since), {0, 0, -p.turn * since})
	step.heading -= p.turn * since
	return
}

@(private = "file")
walk_ease :: proc(x: f32) -> f32 {
	s := clamp(x, 0, 1)
	return s * s * (3 - 2 * s)
}

// Where the body gets to in so many seconds.
walk_way :: proc(p: Walk_Pace, seconds: f32) -> [3]f32 {
	a := p.turn * seconds
	if abs(a) < 1e-4 {
		return {p.speed * seconds, p.speed * seconds * a * .5, 0}
	}
	return {p.speed / p.turn * math.sin(a), p.speed / p.turn * (1 - math.cos(a)), 0}
}

// The held bone's place for a step: the foot tips about its ball, or its heel
// when the toes are up, so the sole that presses stays where it is.
walk_held :: proc(leg: Walk_Leg, step: Walk_Step) -> [3]f32 {
	pivot := step.tip > 0 ? leg.ball : leg.heel
	return step.at + walk_turned(pivot + walk_turned(leg.held - pivot, {0, step.tip, 0}), {0, 0, step.heading})
}

walk_wave_at :: proc(wave: Walk_Wave, phase: f32) -> (v: [3]f32) {
	for k in 0 ..< WALK_WAVES {
		a := 2 * math.PI * f32(k + 1) * phase
		v += wave[k][0] * math.cos(a) + wave[k][1] * math.sin(a)
	}
	return
}

@(private = "file")
walk_phase :: proc(x: f32) -> f32 {
	return x - math.floor(x)
}

// How the feet carry the trunk through a cycle.
@(private = "file")
walk_carry :: proc(w: Walk_Body, p: ^Walk_Pace, settings: Walk_Settings, sweep: f32) {
	// Each moment: the force of the feet, all of them, the front ones and the
	// hind ones; where it presses, by how much; which side is ahead, and loaded.
	force, front, hind, loaded: [WALK_SAMPLES]f32
	press: [WALK_SAMPLES][2]f32
	yaw: [WALK_SAMPLES][2]f32
	total, total_front, total_hind: f32
	where_: [2]f32
	for i in 0 ..< WALK_SAMPLES {
		phase := f32(i) / WALK_SAMPLES
		for leg, l in w.legs {
			at := walk_phase(phase - p.offsets[l])
			step := walk_step(w, p^, leg, at)
			load := step.load * leg.load
			force[i] += load
			if leg.front {
				front[i] += load
			} else {
				hind[i] += load
			}
			// The pressure goes from the heel to the ball.
			sole := linalg.lerp(leg.heel, leg.ball, min(at / p.duty, 1))
			press[i] += load * (step.at + sole).xy
			side := f32(leg.left ? 1 : -1)
			loaded[i] += side * step.load
			if sweep > 0 {
				yaw[i][leg.front ? 1 : 0] += side * (step.at.x - leg.home.x) / sweep
			}
		}
		total += force[i] / WALK_SAMPLES
		total_front += front[i] / WALK_SAMPLES
		total_hind += hind[i] / WALK_SAMPLES
		where_ += press[i] / WALK_SAMPLES
	}
	where_ /= total
	limit := .15 * w.height
	p.shift = {clamp(where_.x - w.center.x, -limit, limit), clamp(where_.y - w.center.y, -limit, limit), 0}

	p.move, p.hips, p.chest = {}, {}, {}
	rate := 2 * math.PI / p.cycle
	height := max(w.center.z, .5 * w.height)
	pairs := f32(0)
	for leg in w.legs {
		pairs += leg.front ? 0 : .5
	}
	twist := min(sweep / (.8 * w.height), 1) * (w.rows == 1 ? .09 : .05) / max(pairs, 1)
	for k in 0 ..< WALK_WAVES {
		omega := rate * f32(k + 1)
		for part in 0 ..< 2 {
			up, over, nose, ahead_hind, ahead_front, side: f32
			flat: [2]f32
			for i in 0 ..< WALK_SAMPLES {
				a := 2 * math.PI * f32((k + 1) * i) / WALK_SAMPLES
				c := (part == 0 ? math.cos(a) : math.sin(a)) * 2 / WALK_SAMPLES
				up += c * force[i] / total
				flat += c * (press[i] - force[i] * where_) / total
				if total_front > 0 && total_hind > 0 {
					nose += c * (front[i] / total_front - hind[i] / total_hind)
				}
				ahead_hind += c * yaw[i][0]
				ahead_front += c * yaw[i][1]
				side += c * loaded[i]
			}
			over = -w.gravity / (omega * omega)
			p.move[k][part] = {flat.x / (1 + height * omega * omega / w.gravity), flat.y / (1 + height * omega * omega / w.gravity), over * up}
			if k < 2 {
				// The hip of the leg ahead goes with it; the chest goes against
				// the hips, or with the front legs where there are some.
				p.hips[k][part].z = -twist * ahead_hind
				p.chest[k][part].z = w.rows == 1 ? .7 * twist * ahead_hind : -twist * ahead_front
				if w.rows == 1 && len(w.legs) == 2 {
					p.hips[k][part].x = .04 * side * min(sweep / (.6 * w.height), 1)
					p.chest[k][part].x = -.4 * p.hips[k][part].x
				}
			}
			if w.apart > 0 {
				p.hips[k][part].y = -.7 * over * nose / max(w.apart, w.height)
				p.chest[k][part].y = p.hips[k][part].y
			}
		}
	}

	// Feet that overlap could bounce a slow body as high as they liked. It
	// goes no higher than a stiff leg would carry it over its foot, unless it
	// flies: then nothing but its weight says how high.
	lo, hi := max(f32), min(f32)
	for i in 0 ..< WALK_SAMPLES {
		z := walk_wave_at(p.move, f32(i) / WALK_SAMPLES).z
		lo, hi = min(lo, z), max(hi, z)
	}
	bounce := settings.bob
	if flies := clamp((p.duty - .5) / .08, 0, 1); flies > 0 && hi > lo {
		stiff := .5 * sweep * sweep / (8 * w.height)
		bounce *= min(1, stiff / (flies * (hi - lo)))
	}
	for k in 0 ..< WALK_WAVES {
		for part in 0 ..< 2 {
			p.move[k][part].z *= bounce
			p.hips[k][part].y *= bounce
			p.chest[k][part].y *= bounce
		}
	}
}

// A person who walks goes over a nearly straight leg, highest in the middle of
// its stand and lowest between two steps. Lets the body rise and sink as the
// leg under it allows, and no quicker than its weight takes it down.
@(private = "file")
walk_vault :: proc(w: Walk_Body, p: ^Walk_Pace, settings: Walk_Settings) {
	slow := clamp((p.duty - .5) / .08, 0, 1)
	if len(w.legs) != 2 || w.rows != 1 || slow <= 0 {
		return
	}
	level := p^
	for &wave in level.move {
		wave[0].z, wave[1].z = 0, 0
	}
	needs, reached := walk_needs(w, level)
	if !reached {
		return
	}
	// One smooth rise a step: quicker waves would use up what gravity allows.
	vault: [2][2]f32
	rate := 2 * math.PI / p.cycle
	quickest: f32
	for &wave, k in vault {
		for need, i in needs {
			a := 2 * math.PI * f32((k + 1) * i) / WALK_SAMPLES
			wave -= need * 2 / WALK_SAMPLES * [2]f32{math.cos(a), math.sin(a)}
		}
	}
	for i in 0 ..< WALK_SAMPLES {
		falls: f32
		for wave, k in vault {
			a := 2 * math.PI * f32((k + 1) * i) / WALK_SAMPLES
			falls += (wave[0] * math.cos(a) + wave[1] * math.sin(a)) * (rate * f32(k + 1)) * (rate * f32(k + 1))
		}
		quickest = max(quickest, falls)
	}
	share := settings.bob * (quickest > 0 ? min(1, .6 * w.gravity / quickest) : 1)
	for &wave, k in p.move {
		for part in 0 ..< 2 {
			wave[part].z = linalg.lerp(wave[part].z, k < len(vault) ? share * vault[k][part] : 0, slow)
		}
	}
}

// Where the hips or the chest have a place of the trunk at a moment.
@(private = "file")
walk_trunk_place :: proc(w: Walk_Body, p: Walk_Pace, place: [3]f32, turn: [3]f32, move: [3]f32) -> [3]f32 {
	return w.center + p.shift + move - {0, 0, p.crouch} + walk_turned(place - w.center, turn)
}

@(private = "file")
walk_turns :: proc(p: Walk_Pace, phase: f32) -> (hips, chest: [3]f32) {
	hips = walk_wave_at(p.hips, phase) + {-p.bank, .4 * p.lean, 0}
	chest = walk_wave_at(p.chest, phase) + {-p.bank, p.lean, 0}
	return
}

// How much the body has to come down for every leg to reach its foot all the
// time; reached is false when none is enough.
@(private = "file")
walk_crouch :: proc(w: Walk_Body, p: Walk_Pace) -> (need: f32, reached: bool) {
	needs := walk_needs(w, p) or_return
	for n in needs {
		need = max(need, n)
	}
	return need, true
}

// The same for each moment of the cycle, below 0 where the body could be higher.
@(private = "file")
walk_needs :: proc(w: Walk_Body, p: Walk_Pace) -> (needs: [WALK_SAMPLES]f32, reached: bool) {
	p := p
	p.crouch = 0
	needs = min(f32)
	for i in 0 ..< WALK_SAMPLES {
		phase := f32(i) / WALK_SAMPLES
		hips, chest := walk_turns(p, phase)
		move := walk_wave_at(p.move, phase)
		for leg, l in w.legs {
			step := walk_step(w, p, leg, walk_phase(phase - p.offsets[l]))
			d := walk_trunk_place(w, p, leg.socket, leg.front ? chest : hips, move) - walk_held(leg, step)
			reach := (step.stands ? WALK_REACH : WALK_SWING_REACH) * leg.length
			level := d.x * d.x + d.y * d.y
			if level >= reach * reach * .98 {
				return {}, false
			}
			needs[i] = max(needs[i], d.z - math.sqrt(reach * reach - level))
		}
	}
	return needs, true
}

// The pose at a moment of the cycle, the body where it is at rest. local and
// world are made; miss is how far the worst foot is from where it has to be.
walk_pose :: proc(w: Walk_Body, p: Walk_Pace, phase: f32, local, world: []Transform) -> (miss: f32) {
	skeleton := w.body.skeleton
	copy(local, w.base)
	// What each bone is turned by: a part of the trunk from how it is at rest,
	// an arm or a tail from where what it hangs on has it.
	Turn :: struct {
		kind: enum u8 {
			None,
			Whole,
			Added,
		},
		by:   quaternion128,
	}
	turns := make([]Turn, len(local), context.temp_allocator)
	hips, chest := walk_turns(p, phase)
	neck := -1
	for t in w.trunk {
		turn := linalg.lerp(hips, chest, t.along) * (1 - t.steady)
		turns[t.bone] = {.Whole, walk_rotation(w, turn)}
		if neck < 0 && t.steady > 0 && len(w.neck) > 0 {
			neck = t.bone
		}
	}
	for arm in w.arms {
		// With the leg of the other side.
		ahead := f32(0)
		for leg, l in w.legs {
			if leg.left == arm.left {
				ahead = math.cos(2 * math.PI * (phase - p.offsets[l]))
			}
		}
		back := p.swing * ahead
		turns[arm.upper] = {.Added, walk_rotation(w, {0, back + .25 * (p.elbow - .22), 0})}
		turns[arm.lower] = {.Added, walk_rotation(w, {0, -p.elbow - .5 * max(-back, 0), 0})}
	}
	for tail in w.tails {
		for b, k in tail {
			// Each bone a little later than the one before it.
			late := 2 * math.PI * phase - .7 * f32(k)
			wag := [3]f32{0, .15 * p.tail * math.sin(2 * late), p.tail * math.sin(late)} * (f32(k + 1) / f32(len(tail)) / f32(min(len(tail), 4)))
			// It stays as high as it is when the hips nod.
			wag.y -= k == 0 ? hips.y : 0
			turns[b] = {.Added, walk_rotation(w, wag)}
		}
	}
	for bone, i in skeleton.bones {
		above := bone.parent < 0 ? TRANSFORM_IDENTITY : world[bone.parent]
		world[i] = model.transform_mul(above, local[i])
		if i == w.hips {
			at := walk_trunk_place(w, p, walk_place(w, w.world[i].translation), hips, walk_wave_at(p.move, phase))
			world[i].translation = walk_point(w, at)
			local[i].translation = model.transform_point(model.transform_inverse(above), world[i].translation)
		}
		if i == neck {
			// As much lower or higher as the body is, the neck is turned back.
			low := linalg.dot(w.world[i].translation - world[i].translation, w.axes.z)
			turn := walk_raise(w.neck, w.hangs, low)
			raise := walk_rotation(w, {0, w.back ? turn : -turn, 0})
			for t in w.trunk {
				if t.steady > 0 && (t.steady < 1 || w.hangs) {
					turns[t.bone].by = raise * turns[t.bone].by
				}
			}
		}
		switch turns[i].kind {
		case .None:
			continue
		case .Whole:
			world[i].rotation = linalg.normalize(turns[i].by * w.world[i].rotation)
		case .Added:
			world[i].rotation = linalg.normalize(turns[i].by * world[i].rotation)
		}
		local[i].rotation = linalg.normalize(conj(above.rotation) * world[i].rotation)
	}

	goals := make([]Anim_Goal, len(w.legs), context.temp_allocator)
	steps := make([]Walk_Step, len(w.legs), context.temp_allocator)
	for leg, l in w.legs {
		steps[l] = walk_step(w, p, leg, walk_phase(phase - p.offsets[l]))
		goals[l] = {
			chain    = leg.chain,
			at       = walk_point(w, walk_held(leg, steps[l])),
			rotation = linalg.normalize(walk_rotation(w, {0, steps[l].tip, steps[l].heading}) * w.world[leg.chain[len(leg.chain) - 1]].rotation),
			pole     = leg.pole,
		}
		walk_fold(skeleton, local, world, goals[l])
	}
	miss = anim_hold(skeleton, local, world, goals)
	for leg, l in w.legs {
		if step := steps[l]; leg.toe >= 0 && step.tip > 0 && step.flat > 0 {
			rotation := walk_rotation(w, {0, step.tip * (1 - step.flat), step.heading}) * w.world[leg.toe].rotation
			local[leg.toe].rotation = linalg.normalize(conj(world[skeleton.bones[leg.toe].parent].rotation) * rotation)
		}
	}
	anim_world(skeleton, local, world)
	return
}

// Folds or stretches a limb in the shape it has until it is as long as the way
// to its goal, and points it there: every joint does its share, so a leg of
// four joints folds the same way at every step, where a solver that starts
// anywhere jumps from one way to another.
@(private = "file")
walk_fold :: proc(skeleton: Skeleton, local, world: []Transform, goal: Anim_Goal) {
	WALK_JOINTS :: 16
	chain := goal.chain
	last := len(chain) - 1
	if last < 1 || last >= WALK_JOINTS {
		return
	}
	top := world[chain[0]].translation
	before, way: [WALK_JOINTS][3]f32
	long: [WALK_JOINTS]f32
	total: f32
	for i in 0 ..< last {
		before[i] = world[chain[i + 1]].translation - world[chain[i]].translation
		long[i] = linalg.length(before[i])
		total += long[i]
	}
	// A straight leg is given the bend it would have.
	gone: f32
	bulge: [3]f32
	for i in 0 ..< last {
		gone += long[i]
		next := goal.pole * (.06 * total * math.sin(math.PI * gone / total))
		way[i] = linalg.normalize0(before[i] + next - bulge)
		bulge = next
	}
	axis: [3]f32
	for i in 0 ..< last {
		axis += way[i] * long[i]
	}
	axis = linalg.normalize0(axis)
	// Every part turned from the line of the whole leg by so many times what
	// it is now.
	turned :: proc(axis, way: [3]f32, times: f32) -> [3]f32 {
		side := linalg.cross(axis, way)
		sine := linalg.length(side)
		if sine < 1e-6 {
			return way
		}
		return model.rotate(linalg.quaternion_angle_axis_f32(times * math.atan2(sine, linalg.dot(axis, way)), side / sine), axis)
	}
	span :: proc(axis: [3]f32, way: [][3]f32, long: []f32, times: f32) -> (end: [3]f32) {
		for d, i in way {
			end += turned(axis, d, times) * long[i]
		}
		return
	}
	far := linalg.length(goal.at - top)
	// Folded flat on itself it can get no shorter.
	widest := f32(1e-3)
	for a, i in way[:last] {
		for b in way[:i] {
			widest = max(widest, math.acos(clamp(linalg.dot(a, b), -1, 1)))
		}
	}
	lo, hi := f32(0), 3 / widest
	for _ in 0 ..< 26 {
		middle := (lo + hi) * .5
		if linalg.length(span(axis, way[:last], long[:last], middle)) > far {
			lo = middle
		} else {
			hi = middle
		}
	}
	swing := rotation_between(span(axis, way[:last], long[:last], lo), goal.at - top)
	parent := skeleton.bones[chain[0]].parent
	above := parent < 0 ? quaternion128(1) : world[parent].rotation
	for i in 0 ..< last {
		b := chain[i]
		rotation := linalg.normalize(swing * rotation_between(before[i], turned(axis, way[i], lo)) * world[b].rotation)
		local[b].rotation = linalg.normalize(conj(above) * rotation)
		above = rotation
	}
}

// When the feet come down in a made walk.
walk_footsteps :: proc(w: Walk_Body, made: Walk_Clip, allocator := context.allocator) -> []Footstep_Event {
	events := make([]Footstep_Event, len(w.legs), allocator)
	frames := f32(made.clip.frames - 1)
	for leg, l in w.legs {
		events[l] = {int(math.round(walk_phase(made.pace.offsets[l] - made.from) * frames)), w.body.feet[leg.foot].slot, leg.left ? 0 : 1}
	}
	slice.stable_sort_by(events, proc(a, b: Footstep_Event) -> bool {return a.frame < b.frame})
	return events
}

// A walk as a clip of one cycle, its last frame its first again.
Walk_Clip :: struct {
	clip: Clip,
	pace: Walk_Pace,
	// Where in the cycle it begins: between two footfalls.
	from: f32,
	// The body goes on in it, and is not walking in place.
	goes: bool,
}

// Makes the clip of a pace. ok is false when the legs do not reach after all.
walk_clip :: proc(w: Walk_Body, pace: Walk_Pace, settings: Walk_Settings, goes: bool, name: string, allocator := context.allocator) -> (made: Walk_Clip, ok: bool) {
	// A foot in the air needs some frames to go its way smoothly.
	fps := f32(30)
	for fps < 120 && (1 - pace.duty) * pace.cycle * fps < 13 {
		fps *= 2
	}
	frames := max(int(math.round(pace.cycle * fps)), 8)
	p := pace
	if fitted, fits := walk_pace(w, pace.gait, pace.speed, settings, allocator, f32(frames) / fps); fits {
		p = fitted
	} else {
		// Right at its fastest a longer step is one too long.
		frames -= 1
		p = walk_pace(w, pace.gait, pace.speed, settings, allocator, f32(frames) / fps) or_return
	}
	made = {pace = p, goes = goes, from = walk_quiet(p)}
	n := len(w.body.skeleton.bones)
	made.clip = {
		name         = name,
		fps          = fps,
		frames       = frames + 1,
		bone_count   = n,
		translations = make([][3]f32, (frames + 1) * n, allocator),
		rotations    = make([]quaternion128, (frames + 1) * n, allocator),
		scales       = make([][3]f32, (frames + 1) * n, allocator),
	}
	local, world := make([]Transform, n, context.temp_allocator), make([]Transform, n, context.temp_allocator)
	for _ in 0 ..< 6 {
		miss: f32
		for f in 0 ..= frames {
			// The same numbers for the last frame as for the first.
			miss = max(miss, walk_pose(w, made.pace, walk_phase(made.from + f32(f % frames) / f32(frames)), local, world))
			if goes {
				walk_carry_on(w, made.pace, f32(f) / fps, local, world)
			}
			anim_set_frame(&made.clip, f, local)
		}
		// The trunk was taken for one stiff piece: a spine that bends may
		// leave a leg a little short.
		if miss < .002 * w.height {
			return made, true
		}
		made.pace.crouch += 1.5 * miss
	}
	return made, false
}

// The middle of the longest time without a foot coming down or leaving.
@(private = "file")
walk_quiet :: proc(p: Walk_Pace) -> f32 {
	events := make([dynamic]f32, context.temp_allocator)
	for o in p.offsets {
		append(&events, walk_phase(o), walk_phase(o + p.duty))
	}
	slice.sort(events[:])
	best, at := f32(-1), f32(0)
	for e, i in events {
		next := i + 1 < len(events) ? events[i + 1] : events[0] + 1
		if next - e > best {
			best, at = next - e, walk_phase((e + next) * .5)
		}
	}
	return at
}

// Takes everything along, from the top: what hangs beside the body, as an IK
// target does, would else be left behind.
@(private = "file")
walk_carry_on :: proc(w: Walk_Body, p: Walk_Pace, seconds: f32, local, world: []Transform) {
	turn := [3]f32{0, 0, p.turn * seconds}
	for bone, i in w.body.skeleton.bones {
		if bone.parent < 0 {
			local[i].translation = walk_point(w, walk_way(p, seconds) + walk_turned(walk_place(w, local[i].translation), turn))
			local[i].rotation = linalg.normalize(walk_rotation(w, turn) * local[i].rotation)
		}
	}
	anim_world(w.body.skeleton, local, world)
}

// The bone whose motion is the whole body's in a clip that travels.
walk_root :: proc(w: Walk_Body) -> int {
	root := w.hips
	for w.body.skeleton.bones[root].parent >= 0 {
		root = w.body.skeleton.bones[root].parent
	}
	return root
}

// What a made walk measures, in millimetres.
Walk_Measure :: struct {
	// Feet on the ground at least.
	down:  int,
	// How far a sole that presses moves over the ground while it stands.
	slide: f32,
	// How far the last frame is from the first.
	seam:  f32,
	// How far the middle of the weight goes up and down, and to the sides.
	bob:   f32,
	sway:  f32,
}

walk_measure :: proc(w: Walk_Body, made: Walk_Clip) -> (m: Walk_Measure) {
	body, p := w.body, made.pace
	take := anim_take(body, made.clip, true, context.temp_allocator)
	frames := made.clip.frames - 1
	n := len(body.skeleton.bones)
	m.down = len(w.legs)
	lo, hi: [3]f32 = max(f32), min(f32)
	// Every place as it is over the ground.
	grounded :: proc(w: Walk_Body, made: Walk_Clip, f: int, place: [3]f32) -> [3]f32 {
		if made.goes {
			return place
		}
		seconds := f32(f) / made.clip.fps
		return walk_way(made.pace, seconds) + walk_turned(place, {0, 0, made.pace.turn * seconds})
	}
	for f in 0 ..= frames {
		phase := walk_phase(made.from + f32(f % frames) / f32(frames))
		down := 0
		for o in p.offsets {
			down += int(walk_phase(phase - o) < p.duty)
		}
		m.down = min(m.down, down)
		center: [3]f32
		for mass in body.masses {
			center += mass.kilos / max(body.kilos, 1e-6) * walk_place(w, model.transform_point(take.world[f * n + mass.bone], mass.at))
		}
		if made.goes {
			seconds := f32(f) / made.clip.fps
			center = walk_turned(center - walk_way(p, seconds), {0, 0, -p.turn * seconds})
		}
		for axis in 0 ..< 3 {
			lo[axis], hi[axis] = min(lo[axis], center[axis]), max(hi[axis], center[axis])
		}
	}
	m.sway, m.bob = anim_mm(body, hi.y - lo.y), anim_mm(body, hi.z - lo.z)
	for leg, l in w.legs {
		foot := body.feet[leg.foot]
		path, far, near: [3]f32
		first := true
		for f in 0 ..< frames {
			a := walk_phase(made.from + f32(f) / f32(frames) - p.offsets[l])
			if a >= p.duty || a + 1 / f32(frames) >= p.duty {
				first = true
				continue
			}
			if first {
				path, far, near, first = {}, {}, {}, false
			}
			sole, _ := anim_lowest_sole(body, take, foot, f)
			d := grounded(w, made, f + 1, walk_place(w, anim_sole(body, take, foot, f + 1, sole))) - grounded(w, made, f, walk_place(w, anim_sole(body, take, foot, f, sole)))
			path += {d.x, d.y, 0}
			for axis in 0 ..< 2 {
				near[axis], far[axis] = min(near[axis], path[axis]), max(far[axis], path[axis])
			}
			m.slide = max(m.slide, anim_mm(body, linalg.length(far - near)))
		}
	}
	first, last := take.world[:n], take.world[frames * n:][:n]
	back := walk_way(p, made.goes ? p.cycle : 0)
	for t, i in last {
		at := walk_turned(walk_place(w, t.translation) - back, {0, 0, made.goes ? -p.turn * p.cycle : 0})
		m.seam = max(m.seam, anim_mm(body, linalg.length(at - walk_place(w, first[i].translation))))
	}
	return
}
