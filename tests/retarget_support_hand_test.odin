package tests

import "core:math"
import "core:math/linalg"
import "core:testing"

import "../src/domain"
import "../src/formats/model"

// A two-handed swing that lets go of the handle: the left hand is held on its
// place on the right hand while the left arm reaches it, the right hand is
// brought in where the place is a little out of reach, and the left hand is
// left to the clip (never stretched or folded) where the right hand swings
// behind the back.
@(test)
a_swing_holds_the_support_hand_only_where_the_arm_reaches :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	// Y up, facing +Z, left +X, centimetres; the arms bent forward.
	Spec :: struct {
		name:     string,
		parent:   int,
		position: [3]f32,
	}
	specs := []Spec {
		{"hips", -1, {0, 100, 0}},
		{"chest", 0, {0, 130, 0}},
		{"arm_upper_L", 1, {15, 140, 0}},
		{"arm_lower_L", 2, {15, 115, 10}},
		{"hand_L", 3, {15, 92, 20}},
		{"arm_upper_R", 1, {-15, 140, 0}},
		{"arm_lower_R", 5, {-15, 115, 10}},
		{"hand_R", 6, {-15, 92, 20}},
	}
	n := len(specs)
	bones := make([]domain.Bone, n)
	for s, i in specs {
		local := s.position
		if s.parent >= 0 {
			local -= specs[s.parent].position
		}
		bones[i] = {name = s.name, parent = s.parent, rest = {translation = local, rotation = 1, scale = {1, 1, 1}}}
	}
	skeleton := domain.Skeleton{bones = bones, up_axis = .Y, unit_meters = 0.01}
	mapping := domain.mapping_empty()
	mapping.bones[.Hips], mapping.bones[.Spine_3] = 0, 1
	mapping.bones[.Upper_Arm_L], mapping.bones[.Forearm_L], mapping.bones[.Hand_L] = 2, 3, 4
	mapping.bones[.Upper_Arm_R], mapping.bones[.Forearm_R], mapping.bones[.Hand_R] = 5, 6, 7
	profile := domain.Body_Profile {
		up      = {0, 1, 0},
		forward = {0, 0, 1},
	}
	// 12 frames held in front, 12 with the right arm half out to the side
	// (the handle about 1.3 arm lengths from the left shoulder), 12 with it
	// out and behind the back.
	FRAMES :: 36
	clip := domain.Clip {
		fps          = 30,
		frames       = FRAMES,
		bone_count   = n,
		translations = make([][3]f32, FRAMES * n),
		rotations    = make([]quaternion128, FRAMES * n),
		scales       = make([][3]f32, FRAMES * n),
	}
	down := [3]f32{0, -25, 10}
	half := linalg.quaternion_slerp(quaternion128(1), linalg.quaternion_between_two_vector3(down, [3]f32{-1, 0, 0}), 0.5)
	behind := linalg.quaternion_between_two_vector3(down, [3]f32{-0.5, -0.2, -0.85})
	for f in 0 ..< FRAMES {
		for b, i in bones {
			clip.translations[f * n + i], clip.rotations[f * n + i], clip.scales[f * n + i] = b.rest.translation, 1, {1, 1, 1}
		}
		if f >= 24 {
			clip.rotations[f * n + 5] = behind
		} else if f >= 12 {
			clip.rotations[f * n + 5] = half
		}
	}
	before := make([]domain.Transform, FRAMES * n)
	for f in 0 ..< FRAMES {
		domain.global_pose(skeleton, clip, f, before[f * n:][:n])
	}
	// The place measured on an arm twice as long (in other units): it scales.
	offset := domain.Transform{translation = {20, 20, 0}, rotation = 1, scale = {1, 1, 1}}
	arm := linalg.length(down) + linalg.length([3]f32{0, -23, 10})
	report := domain.hold_support_hand(skeleton, mapping, profile, &clip, {enabled = true, anchor = "hand_R", offset = offset, arm_length = 2 * arm})

	world := make([]domain.Transform, n)
	for f in 0 ..< FRAMES {
		domain.global_pose(skeleton, clip, f, world)
		r := world[7]
		goal := r.translation + model.rotate(r.rotation, [3]f32{10, 10, 0})
		elbow := world[3].translation
		inside := math.to_degrees(math.acos(linalg.dot(linalg.normalize(world[2].translation - elbow), linalg.normalize(world[4].translation - elbow))))
		testing.expectf(t, inside > 30, "frame %d: the elbow folds to %.0f degrees", f, inside)
		// The changes ease over the 8 frames around each change of pose.
		switch {
		case f < 4 || (f >= 12 && f < 16):
			testing.expectf(t, linalg.length(world[4].translation - goal) < 0.5, "frame %d: the left hand is %.2f cm off the handle", f, linalg.length(world[4].translation - goal))
		case f >= 32:
			testing.expectf(t, linalg.length(world[4].translation - before[f * n + 4].translation) < 1e-3, "frame %d: the left hand reaches for a handle behind the back", f)
			testing.expectf(t, linalg.length(world[7].translation - before[f * n + 7].translation) < 1e-3, "frame %d: the right hand is brought in from behind the back", f)
		}
		if f >= 12 && f < 16 {
			testing.expectf(t, linalg.length(world[7].translation - before[f * n + 7].translation) > 5, "frame %d: the right hand is not brought in", f)
		}
	}
	testing.expect_value(t, report.frames, FRAMES)
	testing.expectf(t, report.held >= 16 && report.let_go >= 4, "held %d, let go %d", report.held, report.let_go)
	testing.expectf(t, report.worst_held_gap < 0.01, "worst held gap %.3f of the arm", report.worst_held_gap)
	testing.expectf(t, report.most_brought_in > 0.1 && report.most_brought_in < 0.45, "brought in by %.2f of the arm", report.most_brought_in)
}
