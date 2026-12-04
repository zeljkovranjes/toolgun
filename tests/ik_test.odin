package tests

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:testing"
import "core:time"

import "../src/domain/ik"
import "../src/formats/model"

// Model-space positions in centimetres: 1 mm is 0.1.
@(private = "file")
MM :: f32(0.1)

@(private = "file")
Builder :: struct {
	bones: [dynamic]model.Bone,
	world: [dynamic][3]f32,
}

// Adds a bone at a model-space position; rest rotations are identity.
@(private = "file")
add :: proc(b: ^Builder, name: string, parent: int, position: [3]f32) -> int {
	local := position
	if parent >= 0 {
		local -= b.world[parent]
	}
	append(&b.bones, model.Bone{name = name, parent = parent, rest = {translation = local, rotation = 1, scale = {1, 1, 1}}})
	append(&b.world, position)
	return len(b.bones) - 1
}

// A root (pinned in the tests) holding a shoulder, elbow and wrist: two bones
// with a slight bend.
@(private = "file")
arm :: proc() -> model.Skeleton {
	b: Builder
	defer delete(b.world)
	root := add(&b, "root", -1, {0, 0, 0})
	shoulder := add(&b, "shoulder", root, {0, 0, 0})
	elbow := add(&b, "elbow", shoulder, {30, 0, 0})
	add(&b, "wrist", elbow, {58, 0, -7})
	return {bones = b.bones[:], unit_meters = 0.01}
}

@(private = "file")
WRIST :: 3

@(private = "file")
Humanoid :: struct {
	skeleton:                            model.Skeleton,
	pelvis, spine, hand_l, hand_r, foot_l, foot_r: int,
}

// A 60-bone humanoid, Z up, facing -Y, in centimetres.
@(private = "file")
humanoid :: proc() -> (h: Humanoid) {
	b: Builder
	defer delete(b.world)
	root := add(&b, "root", -1, {0, 0, 0})
	h.pelvis = add(&b, "pelvis", root, {0, 0, 95})
	s1 := add(&b, "spine_01", h.pelvis, {0, 0, 105})
	s2 := add(&b, "spine_02", s1, {0, 0, 117})
	s3 := add(&b, "spine_03", s2, {0, 0, 130})
	h.spine = s2
	neck := add(&b, "neck", s3, {0, 0, 148})
	head := add(&b, "head", neck, {0, 0, 158})
	add(&b, "head_end", head, {0, 0, 178})
	for side in ([]f32{1, -1}) {
		clavicle := add(&b, "clavicle", s3, {side * 3, 0, 143})
		upper := add(&b, "upperarm", clavicle, {side * 17, 0, 142})
		add(&b, "upperarm_twist", upper, {side * 30, 0, 140})
		lower := add(&b, "lowerarm", upper, {side * 45, 0, 138})
		add(&b, "lowerarm_twist", lower, {side * 58, 0, 137})
		hand := add(&b, "hand", lower, {side * 71, -2, 136})
		for finger in 0 ..< 5 {
			y := f32(finger - 2) * 2
			knuckle := add(&b, "finger_1", hand, {side * 80, y - 2, 136})
			middle := add(&b, "finger_2", knuckle, {side * 84, y - 2, 136})
			add(&b, "finger_3", middle, {side * 87, y - 2, 136})
		}
		thigh := add(&b, "thigh", h.pelvis, {side * 10, 0, 92})
		add(&b, "thigh_twist", thigh, {side * 10, 0, 70})
		calf := add(&b, "calf", thigh, {side * 10, -1, 50})
		foot := add(&b, "foot", calf, {side * 10, 0, 8})
		add(&b, "ball", foot, {side * 10, -14, 1})
		if side > 0 {
			h.hand_l, h.foot_l = hand, foot
		} else {
			h.hand_r, h.foot_r = hand, foot
		}
	}
	h.skeleton = {bones = b.bones[:], unit_meters = 0.01}
	return
}

@(private = "file")
rest_pose :: proc(skeleton: model.Skeleton) -> []model.Transform {
	pose := make([]model.Transform, len(skeleton.bones))
	model.rest_world(skeleton, pose)
	return pose
}

// The largest change in any bone's length below the solver root.
@(private = "file")
max_length_error :: proc(skeleton: model.Skeleton, root: int, before, after: []model.Transform) -> (worst: f32) {
	for bone, i in skeleton.bones {
		if bone.parent < 0 || i <= root {
			continue
		}
		was := linalg.length(before[i].translation - before[bone.parent].translation)
		now := linalg.length(after[i].translation - after[bone.parent].translation)
		worst = max(worst, abs(now - was))
	}
	return
}

@(private = "file")
pinned :: proc() -> ik.Pbik_Settings {
	settings := ik.PBIK_SETTINGS_DEFAULT
	settings.root_behavior = .Pin_To_Input
	return settings
}

@(test)
pbik_reaches_a_reachable_target_on_two_bones :: proc(t: ^testing.T) {
	skeleton := arm()
	defer delete(skeleton.bones)
	before := rest_pose(skeleton)
	defer delete(before)
	pose := make([]model.Transform, len(before))
	defer delete(pose)
	copy(pose, before)
	scratch: ik.Pbik_Scratch
	ik.pbik_scratch_init(&scratch, len(skeleton.bones))
	defer ik.pbik_scratch_destroy(&scratch)

	target := [3]f32{30, 25, 15}
	effectors := []ik.Effector{ik.effector(WRIST, target, 1)}
	testing.expect(t, ik.pbik_solve(&skeleton, pose, effectors, pinned(), &scratch))
	miss := linalg.length(pose[WRIST].translation - target)
	testing.expectf(t, miss < MM, "wrist misses the target by %v cm", miss)
	testing.expectf(t, linalg.length(pose[0].translation) < 1e-5, "the pinned root moved to %v", pose[0].translation)
	stretch := max_length_error(skeleton, 0, before, pose)
	testing.expectf(t, stretch < 1e-4, "a bone length changed by %v", stretch)
}

@(test)
pbik_reaches_targets_on_a_humanoid :: proc(t: ^testing.T) {
	h := humanoid()
	defer delete(h.skeleton.bones)
	before := rest_pose(h.skeleton)
	defer delete(before)
	pose := make([]model.Transform, len(before))
	defer delete(pose)
	copy(pose, before)
	scratch: ik.Pbik_Scratch
	ik.pbik_scratch_init(&scratch, len(h.skeleton.bones))
	defer ik.pbik_scratch_destroy(&scratch)

	// Reach forward and down with the left hand; keep the feet planted and the right hand still.
	effectors := []ik.Effector {
		ik.effector(h.hand_l, {35, -30, 110}, 1),
		ik.effector(h.hand_r, before[h.hand_r].translation, 1),
		ik.effector(h.foot_l, before[h.foot_l].translation, 1),
		ik.effector(h.foot_r, before[h.foot_r].translation, 1),
	}
	// Pre_Pull is left out: it drags the pelvis with the one moving hand, and
	// Unreal's 20 iterations leave it about a millimetre too far for a foot to
	// reach its goal.
	for behavior in ([]ik.Root_Behavior{.Pin_To_Input, .Free}) {
		copy(pose, before)
		settings := ik.PBIK_SETTINGS_DEFAULT
		settings.root = h.pelvis
		settings.root_behavior = behavior
		testing.expect(t, ik.pbik_solve(&h.skeleton, pose, effectors, settings, &scratch))
		for e in effectors {
			miss := linalg.length(pose[e.bone].translation - e.position)
			testing.expectf(t, miss < MM, "%v: %s misses its target by %v cm", behavior, h.skeleton.bones[e.bone].name, miss)
		}
		stretch := max_length_error(h.skeleton, h.pelvis, before, pose)
		testing.expectf(t, stretch < 1e-4, "%v: a bone length changed by %v", behavior, stretch)
	}
}

@(test)
pbik_points_the_chain_at_an_unreachable_target :: proc(t: ^testing.T) {
	skeleton := arm()
	defer delete(skeleton.bones)
	before := rest_pose(skeleton)
	defer delete(before)
	pose := make([]model.Transform, len(before))
	defer delete(pose)
	copy(pose, before)
	scratch: ik.Pbik_Scratch
	ik.pbik_scratch_init(&scratch, len(skeleton.bones))
	defer ik.pbik_scratch_destroy(&scratch)

	target := [3]f32{150, 120, -60}
	testing.expect(t, ik.pbik_solve(&skeleton, pose, []ik.Effector{ik.effector(WRIST, target, 1)}, pinned(), &scratch))
	toward := linalg.normalize(target - pose[0].translation)
	for i in 2 ..= WRIST {
		along := linalg.normalize(pose[i].translation - pose[i - 1].translation)
		degrees := math.to_degrees(math.acos(clamp(linalg.dot(along, toward), -1, 1)))
		testing.expectf(t, degrees < 1, "bone %d is %v degrees off the line to the target", i, degrees)
	}
	stretch := max_length_error(skeleton, 0, before, pose)
	testing.expectf(t, stretch < 1e-4, "a bone length changed by %v", stretch)
}

@(test)
pbik_without_effectors_leaves_the_pose :: proc(t: ^testing.T) {
	h := humanoid()
	defer delete(h.skeleton.bones)
	before := rest_pose(h.skeleton)
	defer delete(before)
	pose := make([]model.Transform, len(before))
	defer delete(pose)
	copy(pose, before)
	scratch: ik.Pbik_Scratch
	ik.pbik_scratch_init(&scratch, len(h.skeleton.bones))
	defer ik.pbik_scratch_destroy(&scratch)

	testing.expect(t, ik.pbik_solve(&h.skeleton, pose, nil, ik.PBIK_SETTINGS_DEFAULT, &scratch))
	testing.expect(t, slice_equal(pose, before))
}

@(private = "file")
slice_equal :: proc(a, b: []model.Transform) -> bool {
	for x, i in a {
		if x != b[i] {
			return false
		}
	}
	return len(a) == len(b)
}

// The spine's rotation away from its input after reaching forward and in.
@(private = "file")
spine_turn :: proc(h: ^Humanoid, stiffness: f32, scratch: ^ik.Pbik_Scratch) -> (degrees: f32) {
	before := rest_pose(h.skeleton)
	defer delete(before)
	pose := make([]model.Transform, len(before))
	defer delete(pose)
	copy(pose, before)
	bones := make([]ik.Bone_Settings, len(before))
	defer delete(bones)
	for name, i in h.skeleton.bones {
		if name.name == "spine_01" || name.name == "spine_02" || name.name == "spine_03" {
			bones[i] = {rotation_stiffness = stiffness, position_stiffness = stiffness}
		}
	}
	settings := ik.PBIK_SETTINGS_DEFAULT
	settings.root = h.pelvis
	settings.root_behavior = .Pin_To_Input
	settings.bones = bones
	// Every limb held, so the spine is in no effector's pulled chain: only
	// the constraints turn it, and stiffness scales them down.
	effectors := []ik.Effector {
		ik.effector(h.hand_l, {45, -30, 120}, 1),
		ik.effector(h.hand_r, before[h.hand_r].translation, 1),
		ik.effector(h.foot_l, before[h.foot_l].translation, 1),
		ik.effector(h.foot_r, before[h.foot_r].translation, 1),
	}
	ik.pbik_solve(&h.skeleton, pose, effectors, settings, scratch)
	q := pose[h.spine].rotation * conj(before[h.spine].rotation)
	return math.to_degrees(2 * math.acos(clamp(abs(q.w), 0, 1)))
}

@(test)
pbik_stiff_bones_stay_near_their_input :: proc(t: ^testing.T) {
	h := humanoid()
	defer delete(h.skeleton.bones)
	scratch: ik.Pbik_Scratch
	ik.pbik_scratch_init(&scratch, len(h.skeleton.bones))
	defer ik.pbik_scratch_destroy(&scratch)

	loose := spine_turn(&h, 0, &scratch)
	stiff := spine_turn(&h, 0.95, &scratch)
	testing.expectf(t, loose > 5, "the loose spine only turned %v degrees", loose)
	testing.expectf(t, stiff < 0.25 * loose, "the stiff spine turned %v degrees against %v loose", stiff, loose)
}

// Not a check: logs the cost of one solve of a 60-bone humanoid with 4 effectors
// at Unreal's default 20 iterations.
@(test)
pbik_solve_benchmark :: proc(t: ^testing.T) {
	h := humanoid()
	defer delete(h.skeleton.bones)
	before := rest_pose(h.skeleton)
	defer delete(before)
	pose := make([]model.Transform, len(before))
	defer delete(pose)
	scratch: ik.Pbik_Scratch
	ik.pbik_scratch_init(&scratch, len(h.skeleton.bones))
	defer ik.pbik_scratch_destroy(&scratch)
	settings := ik.PBIK_SETTINGS_DEFAULT
	settings.root = h.pelvis

	SOLVES :: 2000
	effectors := []ik.Effector {
		ik.effector(h.hand_l, {}, 1),
		ik.effector(h.hand_r, {}, 1),
		ik.effector(h.foot_l, {}, 1),
		ik.effector(h.foot_r, {}, 1),
	}
	start := time.tick_now()
	for i in 0 ..< SOLVES {
		phase := f32(i) * 0.01
		copy(pose, before)
		for &e in effectors {
			e.position = before[e.bone].translation + {10 * math.sin(phase), 8 * math.cos(phase), 5 * math.sin(2 * phase)}
		}
		ik.pbik_solve(&h.skeleton, pose, effectors, settings, &scratch)
	}
	micros := time.duration_microseconds(time.tick_since(start)) / SOLVES
	testing.expect_value(t, len(h.skeleton.bones), 60)
	log.infof("PBIK: %.1f µs per solve (60 bones, 4 effectors, %d iterations)", micros, settings.iterations)
}
