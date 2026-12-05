package domain

import "core:math"
import "core:math/linalg"

import "../formats/model"

// The left hand held at a place on another bone (a two-handed weapon's
// support hand on the handle, the place on the firing hand) wherever the
// clip's arm gets there without stretching or folding: a stock swing that
// lets go of the handle keeps both hands on it while the left arm can reach,
// and lets go, faded over a few frames, where it cannot (the handle past the
// arm's reach, behind the back, or so close the elbow would fold shut).
Support_Hand_Options :: struct {
	enabled:    bool,
	// The bone the place is on, and the place in its space, measured on a
	// rig whose left arm (upper arm plus forearm) is arm_length long: it
	// scales with the target's arm, whatever units the target is in.
	anchor:     string,
	offset:     Transform,
	arm_length: f32,
}

// What the hold did: frames held whole, frames let go (the clip's own left
// hand), and the worst gap where held, as a share of the arm's length.
Support_Hand_Report :: struct {
	frames, held, let_go: int,
	worst_held_gap:       f32,
}

// The distance from the shoulder to the place, as a share of the arm's
// length, at which the hold starts to fade and is gone.
@(private = "file")
SUPPORT_REACH_FULL :: 0.97
@(private = "file")
SUPPORT_REACH_NONE :: 1.06
// The elbow's inside angle (degrees) under which the hold fades, and is gone.
@(private = "file")
SUPPORT_FOLD_FULL :: 55
@(private = "file")
SUPPORT_FOLD_NONE :: 35
// How far behind the shoulder (along the chest's facing, as a share of the
// arm's length) the place may be before the hold fades, and is gone.
@(private = "file")
SUPPORT_BEHIND_FULL :: 0.15
@(private = "file")
SUPPORT_BEHIND_NONE :: 0.35
// Frames a let-go spreads over on each side.
@(private = "file")
SUPPORT_BLEND :: 4

// Holds clip's left hand on options' place (see Support_Hand_Options):
// rotations of the left upper arm, forearm and hand only.
hold_support_hand :: proc(target: Skeleton, mapping: Bone_Mapping, profile: Body_Profile, clip: ^Clip, options: Support_Hand_Options) -> (report: Support_Hand_Report) {
	upper, fore, hand := mapping.bones[.Upper_Arm_L], mapping.bones[.Forearm_L], mapping.bones[.Hand_L]
	chest := mapping.bones[.Spine_3]
	if chest < 0 {
		chest = mapping.bones[.Spine_2]
	}
	anchor := model.find_bone(target, options.anchor)
	n := len(target.bones)
	if !options.enabled || anchor < 0 || upper < 0 || fore < 0 || hand < 0 || clip.frames <= 0 || clip.bone_count < n {
		return
	}
	temp := context.temp_allocator
	world := make([]Transform, n, temp)
	rest := make([]Transform, n, temp)
	global_pose(target, {}, 0, rest)
	arm := linalg.length(rest[fore].translation - rest[upper].translation) + linalg.length(rest[hand].translation - rest[fore].translation)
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

	// How much of the hold each frame can take.
	frames := clip.frames
	fade := make([]f32, frames, temp)
	for f in 0 ..< frames {
		global_pose(target, clip^, f, world)
		goal := place(world, anchor, offset).translation
		s, e := world[upper].translation, world[fore].translation
		l1, l2 := linalg.length(e - s), linalg.length(world[hand].translation - e)
		total := l1 + l2
		reach := ease(linalg.length(goal - s) / total, SUPPORT_REACH_NONE, SUPPORT_REACH_FULL)
		elbow, end := two_bone_soft(s, goal, e - s, l1, l2, 0.02)
		inside := math.to_degrees(math.acos(clamp(linalg.dot(linalg.normalize(s - elbow), linalg.normalize(end - elbow)), -1, 1)))
		fold := ease(inside, SUPPORT_FOLD_NONE, SUPPORT_FOLD_FULL)
		behind: f32 = 1
		if chest >= 0 {
			facing := linalg.normalize(model.rotate(world[chest].rotation * conj(rest[chest].rotation), profile.forward))
			behind = ease(linalg.dot(goal - s, facing) / total, -SUPPORT_BEHIND_NONE, -SUPPORT_BEHIND_FULL)
		}
		fade[f] = 1 - min(reach, fold, behind)
	}
	// A let-go spreads to the frames around it, eased (never a pop).
	peak_ease(fade, SUPPORT_BLEND, temp)

	report.frames = frames
	local :: proc(target: Skeleton, world: []Transform, clip: ^Clip, f, bone: int) {
		parent := target.bones[bone].parent
		l := parent < 0 ? world[bone] : model.transform_mul(model.transform_inverse(world[parent]), world[bone])
		clip.rotations[f * clip.bone_count + bone] = linalg.normalize(l.rotation)
	}
	for f in 0 ..< frames {
		weight := 1 - fade[f]
		if weight < 0.01 {
			report.let_go += 1
			continue
		}
		global_pose(target, clip^, f, world)
		goal := place(world, anchor, offset)
		s, e, h := world[upper].translation, world[fore].translation, world[hand].translation
		l1, l2 := linalg.length(e - s), linalg.length(h - e)
		elbow, end := two_bone_soft(s, h + (goal.translation - h) * weight, e - s, l1, l2, 0.02)
		// The upper arm, then the forearm (bones between them follow).
		world[upper].rotation = linalg.normalize(rotation_between(e - s, elbow - s) * world[upper].rotation)
		local(target, world, clip, f, upper)
		global_pose(target, clip^, f, world)
		e, h = world[fore].translation, world[hand].translation
		world[fore].rotation = linalg.normalize(rotation_between(h - e, end - e) * world[fore].rotation)
		local(target, world, clip, f, fore)
		global_pose(target, clip^, f, world)
		world[hand].rotation = linalg.normalize(linalg.quaternion_slerp(world[hand].rotation, goal.rotation, weight))
		local(target, world, clip, f, hand)
		if weight >= 0.99 {
			report.held += 1
			global_pose(target, clip^, f, world)
			report.worst_held_gap = max(report.worst_held_gap, linalg.length(world[hand].translation - goal.translation) / arm)
		}
	}
	return
}
