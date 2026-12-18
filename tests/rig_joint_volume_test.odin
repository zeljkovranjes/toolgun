package tests

import "core:mem/virtual"
import "core:testing"

import "../src/domain"

@(private = "file")
volume_share :: proc(row: []domain.Rig_Influence, bone: i32) -> f32 {
	for w in row {
		if w.bone == bone {
			return w.weight
		}
	}
	return 0
}

// A strip over a right elbow (the Citizen's twist-parented helper) and a
// left knee. Measure the actual skin at 120 degrees, not just the weights.
@(test)
rig_joint_volume_rounds_the_outer_bend :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	for arm in ([2]bool{false, true}) {
		axis, outer := [3]f32{0, -1, 0}, [3]f32{0, 0, 1}
		if arm {
			axis, outer = [3]f32{-1, 0, 0}, [3]f32{0, 0, -1}
		}
		reference: domain.Rig_Reference_Armature
		profile := domain.Rig_Profile{reference = &reference, maximum_influences = 4}
		rig := domain.Rig_Generated{profile = &profile, bones = {
			{role = arm ? "UpperArm.R" : "UpperLeg.L", parent = -1, position = axis * -30},
			{role = arm ? "LowerArm.R" : "LowerLeg.L", parent = 0},
			{role = arm ? "Hand.R" : "Foot.L", parent = 1, position = axis * 30},
			{role = arm ? "Reference:arm_upper_R_twist1" : "Reference:leg_upper_L_twist1", name = arm ? "arm_upper_R_twist1" : "leg_upper_L_twist1", parent = 0, deform = true},
			{role = arm ? "Reference:arm_lower_R_twist0" : "Reference:leg_lower_L_twist0", name = arm ? "arm_lower_R_twist0" : "leg_lower_L_twist0", parent = 1, deform = true},
			{role = arm ? "Reference:arm_elbow_helper_R" : "Reference:leg_knee_helper_L", name = arm ? "arm_elbow_helper_R" : "leg_knee_helper_L", parent = arm ? 4 : 1, deform = true},
			{role = "UpperLeg.R", parent = -1, deform = true},
		}}
		point := outer * 4
		character := domain.Rig_Character{meshes = {{vertices = {point, point + axis * 3, point + axis * 6, point + axis * 9, -point, point, point, point}}}}
		shared := []domain.Rig_Influence{{3, .5}, {4, .5}}
		rig.weights = domain.Rig_Weights{{
			shared, shared, shared, shared, shared,
			{{5, .8}, {3, .1}, {4, .1}},
			{{3, .6}, {4, .2}, {5, .1}, {6, .1}},
			{{3, .5}, {6, .5}},
		}}
		pose := domain.Rig_Stress_Pose{role = rig.bones[1].role, axis = domain.rig_cross(outer, axis), degrees = 120}
		transforms := domain.rig_deformation_pose_transforms(&rig, pose)
		motions := domain.rig_bone_motions(&rig, transforms.positions, transforms.rotations)
		before := domain.rig_length(domain.rig_skin_point(motions, point, shared))
		testing.expect(t, domain.rig_apply_joint_volume(&character, &rig))
		rows := rig.weights[0]
		after := domain.rig_length(domain.rig_skin_point(motions, point, rows[0]))
		testing.expectf(t, after > before + .8 && after <= 4, "outer radius %v -> %v cm", before, after)
		for row, i in rows {
			testing.expect(t, len(row) <= profile.maximum_influences)
			sum, previous := f32(0), f32(1)
			for w in row {
				testing.expect(t, w.weight > 0 && w.weight <= previous)
				previous = w.weight
				sum += w.weight
			}
			testing.expect(t, abs(sum - 1) < 1e-6)
			if i > 0 && i <= 3 {
				testing.expect(t, volume_share(row, 5) < volume_share(rows[i - 1], 5), "abrupt or missing taper along the limb")
			}
		}
		testing.expect(t, shared[0].weight == .5 && shared[1].weight == .5, "changed a shared input row")
		testing.expect(t, volume_share(rows[3], 5) == 0 && volume_share(rows[4], 5) == 0, "affected the shaft or inner crease")
		testing.expect(t, volume_share(rows[5], 5) == .8, "weakened a stock helper")
		testing.expect(t, volume_share(rows[6], 5) > .1 && volume_share(rows[6], 6) == .1, "borrowed from a different limb")
		testing.expect(t, abs(volume_share(rows[6], 3) - volume_share(rows[6], 4) - .4) < 1e-6, "shifted the bend toward one segment")
		testing.expect(t, volume_share(rows[7], 5) == 0, "joined two limbs")
		testing.expect(t, !domain.rig_apply_joint_volume(&character, &rig), "added the same correction twice")
	}
}

@(test)
rig_joint_volume_requires_an_eligible_helper_and_free_weight :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	character := domain.Rig_Character{meshes = {{vertices = {{0, 0, 4}}}}}
	reference: domain.Rig_Reference_Armature
	profile := domain.Rig_Profile{reference = &reference, maximum_influences = 4}
	rig := domain.Rig_Generated{profile = &profile, bones = {
		{role = "UpperLeg.R", parent = -1, position = {0, 30, 0}, deform = true},
		{role = "LowerLeg.R", parent = 0, deform = true},
		{role = "Foot.R", parent = 1, position = {0, -30, 0}},
		{role = "Reference:leg_knee_helper_R", name = "leg_knee_helper_R", parent = 1, deform = true},
		{role = "Reference:leg_lower_R_twist0", name = "leg_lower_R_twist0", parent = 1, deform = true},
	}, weights = {{{{0, .5}, {1, .5}}}}}
	rig.authored = true
	testing.expect(t, !domain.rig_apply_joint_volume(&character, &rig))
	rig.authored = false
	profile.reference = nil
	testing.expect(t, !domain.rig_apply_joint_volume(&character, &rig))
	profile.reference = &reference
	rig.bones[3].name = "leg_other_helper_R"
	testing.expect(t, !domain.rig_apply_joint_volume(&character, &rig))
	rig.bones[3].name = "leg_knee_helper_R"
	rig.bones[3].position.z = 1
	testing.expect(t, !domain.rig_apply_joint_volume(&character, &rig))
	rig.bones[3].position.z = 0
	profile.maximum_influences = 2
	testing.expect(t, !domain.rig_apply_joint_volume(&character, &rig))
	testing.expect(t, volume_share(rig.weights[0][0], 0) == .5 && volume_share(rig.weights[0][0], 1) == .5)

	// At capacity a redundant twist can give up its slot, but not at
	// the cost of disturbing the balance between thigh and shin.
	profile.maximum_influences = 3
	rig.weights[0][0] = []domain.Rig_Influence{{0, .5}, {1, .49}, {4, .01}}
	testing.expect(t, domain.rig_apply_joint_volume(&character, &rig))
	row := rig.weights[0][0]
	testing.expect(t, len(row) == 3 && volume_share(row, 3) > 0)
	testing.expect(t, abs(volume_share(row, 0) - volume_share(row, 1)) < 1e-6)
	testing.expect(t, abs(volume_share(row, 0) + volume_share(row, 1) + volume_share(row, 3) - 1) < 1e-6)
}
