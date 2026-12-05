package domain

import "core:math"
import "core:math/linalg"

import "../formats/model"

// The left hand held at a place on the right hand's side (a two-handed
// weapon's support hand on the handle, the place on the firing hand) in a
// clip that lets go of it (a stock swing that ends one-handed). Where the
// place is a little past the left arm's reach, the right hand (and the
// weapon with it) is brought in towards the left shoulder until it is in
// reach; where it is further, behind the back, or so close the left elbow
// would fold shut, the left hand is the clip's own, eased over a few frames.
Support_Hand_Options :: struct {
	enabled:    bool,
	// The bone the place is on (the right hand or a bone under it), and the
	// place in its space, measured on a rig whose left arm (upper arm plus
	// forearm) is arm_length long: it scales with the target's arm, whatever
	// units the target is in.
	anchor:     string,
	offset:     Transform,
	arm_length: f32,
	// The weapon on the anchor kept out of the head and body (keep_held_clear),
	// whether or not a support hand is held: none without points.
	clear:      Held_Clear,
}

// What the hold did: frames held whole, frames let go (the clip's own left
// hand), how much of the hold the frames took on average (0 to 1), the worst
// gap where held and the furthest the right hand was brought in, both as a
// share of the left arm's length.
Support_Hand_Report :: struct {
	frames, held, let_go: int,
	mean_hold:            f32,
	worst_held_gap:       f32,
	most_brought_in:      f32,
	// The weapon kept clear (keep_held_clear): the frames judged, those whose
	// right hand was moved out, the furthest move, and the worst gap left
	// beyond the margin (negative: inside it), as shares of the arm's length.
	clear_frames, pushed_out: int,
	most_pushed:              f32,
	worst_clear:              f32,
}

// The distance from the left shoulder to the place, as a share of the arm's
// length, at which the hold starts to fade and is gone.
@(private = "file")
SUPPORT_REACH_FULL :: 0.97
@(private = "file")
SUPPORT_REACH_NONE :: 1.06
// How far the right hand may be brought in (a share of the left arm's
// length): wholly up to the first, not at all past the second.
@(private = "file")
SUPPORT_BRING_FULL :: 0.75
@(private = "file")
SUPPORT_BRING_NONE :: 0.95
// The elbow's inside angle (degrees) under which the hold fades, and is gone.
@(private = "file")
SUPPORT_FOLD_FULL :: 55
@(private = "file")
SUPPORT_FOLD_NONE :: 35
// How far behind the shoulder (along the chest's facing, as a share of the
// arm's length) the place may be before the hold fades, and is gone.
@(private = "file")
SUPPORT_BEHIND_FULL :: 0.25
@(private = "file")
SUPPORT_BEHIND_NONE :: 0.45
// Frames a change spreads over on each side.
@(private = "file")
SUPPORT_BLEND :: 4

// Holds clip's left hand on options' place (see Support_Hand_Options):
// rotations of both arms (upper arm, forearm, hand) only.
hold_support_hand :: proc(target: Skeleton, mapping: Bone_Mapping, profile: Body_Profile, clip: ^Clip, options: Support_Hand_Options) -> (report: Support_Hand_Report) {
	left := [3]int{mapping.bones[.Upper_Arm_L], mapping.bones[.Forearm_L], mapping.bones[.Hand_L]}
	right := [3]int{mapping.bones[.Upper_Arm_R], mapping.bones[.Forearm_R], mapping.bones[.Hand_R]}
	chest := mapping.bones[.Spine_3]
	if chest < 0 {
		chest = mapping.bones[.Spine_2]
	}
	anchor := model.find_bone(target, options.anchor)
	n := len(target.bones)
	if anchor < 0 || clip.frames <= 0 || clip.bone_count < n {
		return
	}
	clears := len(options.clear.points) > 0 && min(right[0], right[1], right[2]) >= 0
	if !options.enabled || min(left[0], left[1], left[2]) < 0 {
		if clears {
			keep_held_clear(target, clip, anchor, right, chest, profile, -1, options, &report)
		}
		return
	}
	temp := context.temp_allocator
	world := make([]Transform, n, temp)
	rest := make([]Transform, n, temp)
	global_pose(target, {}, 0, rest)
	arm := linalg.length(rest[left[1]].translation - rest[left[0]].translation) + linalg.length(rest[left[2]].translation - rest[left[1]].translation)
	if arm < 1e-6 {
		return
	}
	offset := options.offset
	if options.arm_length > 0 {
		offset.translation *= arm / options.arm_length
	}
	offset.scale = {1, 1, 1}
	place :: proc(world: []Transform, anchor: int, offset: Transform) -> Transform {
		a := world[anchor]
		return {a.translation + model.rotate(a.rotation, offset.translation), linalg.normalize(a.rotation * offset.rotation), {1, 1, 1}}
	}
	ease :: proc(value, none, full: f32) -> f32 {
		t := clamp((value - none) / (full - none), 0, 1)
		return t * t * (3 - 2 * t)
	}
	// 0 where the place is behind the back, 1 where it is in front.
	in_front :: proc(world, rest: []Transform, chest: int, profile: Body_Profile, shoulder, goal: [3]f32, arm: f32) -> f32 {
		if chest < 0 {
			return 1
		}
		facing := linalg.normalize(model.rotate(world[chest].rotation * conj(rest[chest].rotation), profile.forward))
		return ease(linalg.dot(goal - shoulder, facing) / arm, -SUPPORT_BEHIND_NONE, -SUPPORT_BEHIND_FULL)
	}
	frames := clip.frames
	report.frames = frames

	// The right hand brought in where the place is a little out of reach,
	// in front of the body.
	if min(right[0], right[1], right[2]) >= 0 {
		bring := make([]f32, frames, temp)
		toward := make([][3]f32, frames, temp)
		for f in 0 ..< frames {
			global_pose(target, clip^, f, world)
			goal := place(world, anchor, offset).translation
			s := world[left[0]].translation
			d := linalg.length(goal - s)
			past := d / arm - SUPPORT_REACH_FULL
			if past <= 0 || d < 1e-6 {
				continue
			}
			bring[f] = past * ease(past, SUPPORT_BRING_NONE, SUPPORT_BRING_FULL) * in_front(world, rest, chest, profile, s, goal, arm)
			toward[f] = (s - goal) / d
		}
		peak_ease(bring, SUPPORT_BLEND, temp)
		for f in 0 ..< frames {
			if bring[f] < 1e-3 {
				continue
			}
			report.most_brought_in = max(report.most_brought_in, bring[f])
			global_pose(target, clip^, f, world)
			// The latest direction to the shoulder, else the nearest frame's.
			dir := toward[f]
			for k := 1; dir == {} && k < frames; k += 1 {
				dir = toward[max(f - k, 0)] != {} ? toward[max(f - k, 0)] : toward[min(f + k, frames - 1)]
			}
			reach_to(target, clip, world, f, right, world[right[2]].translation + dir * (bring[f] * arm), nil)
		}
	}
	// The weapon out of the head after the right hand is brought in (which
	// takes it toward the left shoulder, the head between), before the
	// left hand takes its place on it.
	if clears {
		keep_held_clear(target, clip, anchor, right, chest, profile, left[0], options, &report)
	}

	// How much of the hold each frame can take.
	fade := make([]f32, frames, temp)
	for f in 0 ..< frames {
		global_pose(target, clip^, f, world)
		goal := place(world, anchor, offset).translation
		s, e := world[left[0]].translation, world[left[1]].translation
		l1, l2 := linalg.length(e - s), linalg.length(world[left[2]].translation - e)
		total := l1 + l2
		reach := ease(linalg.length(goal - s) / total, SUPPORT_REACH_NONE, SUPPORT_REACH_FULL)
		elbow, end := two_bone_soft(s, goal, e - s, l1, l2, 0.02)
		inside := math.to_degrees(math.acos(clamp(linalg.dot(linalg.normalize(s - elbow), linalg.normalize(end - elbow)), -1, 1)))
		fold := ease(inside, SUPPORT_FOLD_NONE, SUPPORT_FOLD_FULL)
		fade[f] = 1 - min(reach, fold, in_front(world, rest, chest, profile, s, goal, total))
	}
	// A let-go spreads to the frames around it, eased (never a pop).
	peak_ease(fade, SUPPORT_BLEND, temp)

	for f in 0 ..< frames {
		weight := 1 - fade[f]
		report.mean_hold += weight / f32(frames)
		if weight < 0.01 {
			report.let_go += 1
			continue
		}
		global_pose(target, clip^, f, world)
		goal := place(world, anchor, offset)
		h := world[left[2]].translation
		reach_to(target, clip, world, f, left, h + (goal.translation - h) * weight, linalg.normalize(linalg.quaternion_slerp(world[left[2]].rotation, goal.rotation, weight)))
		if weight >= 0.99 {
			report.held += 1
			report.worst_held_gap = max(report.worst_held_gap, linalg.length(world[left[2]].translation - goal.translation) / arm)
		}
	}
	return
}

// The arm's end onto goal by turning its upper arm and forearm (bones
// between them follow), the end keeping its turn in the world unless turn
// is given. Writes the clip's frame f; world is its pose after.
@(private = "file")
reach_to :: proc(target: Skeleton, clip: ^Clip, world: []Transform, f: int, chain: [3]int, goal: [3]f32, turn: Maybe(quaternion128)) {
	local :: proc(target: Skeleton, world: []Transform, clip: ^Clip, f, bone: int) {
		parent := target.bones[bone].parent
		l := parent < 0 ? world[bone] : model.transform_mul(model.transform_inverse(world[parent]), world[bone])
		clip.rotations[f * clip.bone_count + bone] = linalg.normalize(l.rotation)
	}
	upper, fore, end := chain[0], chain[1], chain[2]
	s, e, h := world[upper].translation, world[fore].translation, world[end].translation
	kept := turn.? or_else world[end].rotation
	elbow, at := two_bone_soft(s, goal, e - s, linalg.length(e - s), linalg.length(h - e), 0.02)
	world[upper].rotation = linalg.normalize(rotation_between(e - s, elbow - s) * world[upper].rotation)
	local(target, world, clip, f, upper)
	global_pose(target, clip^, f, world)
	e, h = world[fore].translation, world[end].translation
	world[fore].rotation = linalg.normalize(rotation_between(h - e, at - e) * world[fore].rotation)
	local(target, world, clip, f, fore)
	global_pose(target, clip^, f, world)
	world[end].rotation = kept
	local(target, world, clip, f, end)
	global_pose(target, clip^, f, world)
}

// A weapon in the right hand kept out of the head and neck (or any part)
// through a clip: its surface's points on the anchor, and capsules on
// bones with the margin each keeps, all measured on a rig whose arm is
// Support_Hand_Options.arm_length long. A swing made for another body
// brought the hands to the Citizen's face, which is far bigger, and the
// sledgehammer's head into it.
Held_Clear :: struct {
	points:   [][3]f32,
	capsules: []Held_Capsule,
}

Held_Capsule :: struct {
	bone:           string,
	a, b:           [3]f32,
	radius, margin: f32,
}

// The right hand (and the weapon on it) moved out of every capsule's
// margin, frame by frame, the move eased over the frames around it; the
// hand keeps its turn. The worst gap left goes into the report.
@(private = "file")
keep_held_clear :: proc(target: Skeleton, clip: ^Clip, anchor: int, right: [3]int, chest: int, profile: Body_Profile, left_shoulder: int, options: Support_Hand_Options, report: ^Support_Hand_Report) {
	temp := context.temp_allocator
	n := len(target.bones)
	world := make([]Transform, n, temp)
	rest := make([]Transform, n, temp)
	global_pose(target, {}, 0, rest)
	arm := linalg.length(rest[right[1]].translation - rest[right[0]].translation) + linalg.length(rest[right[2]].translation - rest[right[1]].translation)
	if arm < 1e-6 {
		return
	}
	unit := options.arm_length > 0 ? arm / options.arm_length : 1
	Part :: struct {
		bone:           int,
		a, b:           [3]f32,
		radius, margin: f32,
	}
	parts := make([dynamic]Part, temp)
	for c in options.clear.capsules {
		if bone := model.find_bone(target, c.bone); bone >= 0 {
			append(&parts, Part{bone, c.a * unit, c.b * unit, c.radius * unit, c.margin * unit})
		}
	}
	if len(parts) == 0 {
		return
	}
	// The worst shortfall of the margin with the weapon moved by move, and
	// which way out of its part it is.
	worst :: proc(world: []Transform, parts: []Part, points: [][3]f32, anchor: int, unit: f32, move: [3]f32) -> (short: f32, out: [3]f32) {
		a := world[anchor]
		short = -max(f32)
		for p in parts {
			bone := world[p.bone]
			s := bone.translation + model.rotate(bone.rotation, p.a)
			e := bone.translation + model.rotate(bone.rotation, p.b)
			se := e - s
			for q in points {
				w := a.translation + model.rotate(a.rotation, q * unit) + move
				t := clamp(linalg.dot(w - s, se) / max(linalg.dot(se, se), 1e-12), 0, 1)
				away := w - (s + se * t)
				d := linalg.length(away)
				if k := p.radius + p.margin - d; k > short {
					short = k
					out = d > 1e-6 ? away / d : {}
				}
			}
		}
		return
	}
	frames := clip.frames
	push := make([][3]f32, frames, temp)
	size := make([]f32, frames, temp)
	// How far a move along dir must go to take the weapon out of every
	// part (false when 0.8 of the arm is not enough).
	along :: proc(world: []Transform, parts: []Part, points: [][3]f32, anchor: int, unit, arm: f32, dir: [3]f32) -> (f32, bool) {
		for m := f32(0.02); m <= 0.8; m += 0.02 {
			if short, _ := worst(world, parts, points, anchor, unit, dir * (m * arm)); short <= 0 {
				return m * arm, true
			}
		}
		return 0, false
	}
	for f in 0 ..< frames {
		global_pose(target, clip^, f, world)
		short, out := worst(world, parts[:], options.clear.points, anchor, unit, {})
		if short <= 0 || out == {} {
			continue
		}
		// Straight out of the part, or forward, or between: whichever moves
		// least and keeps the hand closest to the left shoulder, which holds
		// the weapon too (out alone took the sledgehammer 12 in from it).
		facing := out
		if chest >= 0 {
			facing = linalg.normalize0(model.rotate(world[chest].rotation * conj(rest[chest].rotation), profile.forward))
		}
		hand := world[right[2]].translation
		best: f32 = max(f32)
		for dir in ([3][3]f32{out, facing, linalg.normalize0(out + facing)}) {
			if dir == {} {
				continue
			}
			m, ok := along(world, parts[:], options.clear.points, anchor, unit, arm, dir)
			if !ok {
				continue
			}
			cost := m
			if left_shoulder >= 0 {
				l := world[left_shoulder].translation
				cost += 2 * max(0, linalg.length(hand + dir * m - l) - linalg.length(hand - l))
			}
			if cost < best {
				best, push[f] = cost, dir * m
			}
		}
		if best == max(f32) {
			// None is enough: out of the part as far as it takes.
			move: [3]f32
			for _ in 0 ..< 6 {
				s, o := worst(world, parts[:], options.clear.points, anchor, unit, move)
				if s <= 0 || o == {} {
					break
				}
				move += o * (s + 0.02 * arm)
			}
			push[f] = move
		}
		size[f] = linalg.length(push[f])
	}
	eased := make([]f32, frames, temp)
	copy(eased, size)
	peak_ease(eased, SUPPORT_BLEND, temp)
	report.worst_clear = max(f32)
	for f in 0 ..< frames {
		global_pose(target, clip^, f, world)
		if eased[f] > 1e-4 * arm {
			// The frame's own way out, else the nearest frame's.
			dir: [3]f32
			for k := 0; dir == {} && k < frames; k += 1 {
				for g in ([2]int{f - k, f + k}) {
					if g >= 0 && g < frames && size[g] > 0 && dir == {} {
						dir = push[g] / size[g]
					}
				}
			}
			reach_to(target, clip, world, f, right, world[right[2]].translation + dir * eased[f], nil)
			report.pushed_out += 1
			report.most_pushed = max(report.most_pushed, eased[f] / arm)
		}
		short, _ := worst(world, parts[:], options.clear.points, anchor, unit, {})
		report.worst_clear = min(report.worst_clear, -short / arm)
	}
	report.clear_frames = frames
}
