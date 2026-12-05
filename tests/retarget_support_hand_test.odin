package tests

import "core:math"
import "core:math/linalg"
import "core:testing"

import "../src/domain"
import "../src/formats/model"

// A two-handed swing that lets go of the handle: the left hand is held on its
// place on the right hand while the left arm reaches it, and left to the clip
// (never stretched or folded) where the right hand swings out of its reach.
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
	// 15 frames held in front, then 15 with the right arm straight out to
	// the side, the handle 1.4 arm lengths from the left shoulder.
	FRAMES :: 30
	clip := domain.Clip {
		fps          = 30,
		frames       = FRAMES,
		bone_count   = n,
		translations = make([][3]f32, FRAMES * n),
		rotations    = make([]quaternion128, FRAMES * n),
		scales       = make([][3]f32, FRAMES * n),
	}
	out := linalg.quaternion_between_two_vector3([3]f32{0, -25, 10}, [3]f32{-1, 0, 0})
	for f in 0 ..< FRAMES {
		for b, i in bones {
			clip.translations[f * n + i], clip.rotations[f * n + i], clip.scales[f * n + i] = b.rest.translation, 1, {1, 1, 1}
		}
		if f >= FRAMES / 2 {
			clip.rotations[f * n + 5] = out
		}
	}
	before := make([]domain.Transform, FRAMES * n)
	for f in 0 ..< FRAMES {
		domain.global_pose(skeleton, clip, f, before[f * n:][:n])
	}
	// The place measured on an arm twice as long (in other units): it scales.
	offset := domain.Transform{translation = {20, 20, 0}, rotation = 1, scale = {1, 1, 1}}
	arm := linalg.length([3]f32{0, -25, 10}) + linalg.length([3]f32{0, -23, 10})
	report := domain.hold_support_hand(skeleton, mapping, profile, &clip, {enabled = true, anchor = "hand_R", offset = offset, arm_length = 2 * arm})

	world := make([]domain.Transform, n)
	for f in 0 ..< FRAMES {
		domain.global_pose(skeleton, clip, f, world)
		r := world[7]
		goal := r.translation + model.rotate(r.rotation, [3]f32{10, 10, 0})
		elbow := world[3].translation
		inside := math.to_degrees(math.acos(linalg.dot(linalg.normalize(world[2].translation - elbow), linalg.normalize(world[4].translation - elbow))))
		testing.expectf(t, inside > 30, "frame %d: the elbow folds to %.0f degrees", f, inside)
		switch {
		case f < 7:
			testing.expectf(t, linalg.length(world[4].translation - goal) < 0.5, "frame %d: the left hand is %.2f cm off the handle", f, linalg.length(world[4].translation - goal))
		case f >= FRAMES - 8:
			testing.expectf(t, linalg.length(world[4].translation - before[f * n + 4].translation) < 1e-3, "frame %d: the left hand reaches for a handle out of reach", f)
		}
	}
	testing.expect_value(t, report.frames, FRAMES)
	// The let-go eases over the 8 frames before the swing out.
	testing.expectf(t, report.held >= 7 && report.let_go >= 8, "held %d, let go %d", report.held, report.let_go)
	testing.expectf(t, report.worst_held_gap < 0.01, "worst held gap %.3f of the arm", report.worst_held_gap)
}
