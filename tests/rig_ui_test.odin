package tests

import "core:testing"

import "../src/domain"
import "../src/presenters"

// The command the Rigger window shows runs as `toolgun rig` does: only the
// points moved by hand go on it, paths with spaces are quoted, counts left
// to detection say auto.
@(test)
rig_command_carries_the_windows_adjustments :: proc(t: ^testing.T) {
	points := []domain.Rig_Landmark {
		{role = "Hand.L", position = {41.5, 120, -2.25}, confidence = 1, corrected = true},
		{role = "Head", position = {0, 160, 0}, confidence = 0.9},
	}
	command := presenters.rig_command({
		path = "/m/my hero.fbx",
		profile = .Human_Female,
		fingers = {.L = -1, .R = 4},
		centerline = f32(0.5),
		points = points,
		outputs = {"/m/out/hero.fbx", "/m/out/hero.vmdl"},
		hand_prior = true,
		allow_deformation_errors = true,
		meshopt = true,
		strip_rig = true,
		joint_volume = true,
	})
	testing.expect_value(t, command, "toolgun rig '/m/my hero.fbx' --profile human-female --fingers auto,4 --centerline 0.50 --point Hand.L=41.50,120.00,-2.25 --hand-prior --to /m/out/hero.fbx --to /m/out/hero.vmdl --allow-deformation-errors --meshopt --strip-rig --joint-volume")
}

@(test)
rig_command_leaves_out_detected_values :: proc(t: ^testing.T) {
	command := presenters.rig_command({path = "/m/hero.glb", profile = .Citizen, fingers = {.L = -1, .R = -1}})
	testing.expect_value(t, command, "toolgun rig /m/hero.glb --profile citizen")
}

@(test)
rig_profiles_round_trip_through_their_cli_names :: proc(t: ^testing.T) {
	for info, kind in presenters.RIG_PROFILES {
		got, ok := presenters.rig_profile_from_cli(info.cli)
		testing.expect(t, ok)
		testing.expect_value(t, got, kind)
	}
	_, ok := presenters.rig_profile_from_cli("mixamo")
	testing.expect(t, !ok)
}

@(test)
rig_roles_read_as_words :: proc(t: ^testing.T) {
	testing.expect_value(t, presenters.rig_role_label("UpperArm.L"), "Left upper arm")
	testing.expect_value(t, presenters.rig_role_label("Index2.R"), "Right index 2")
	testing.expect_value(t, presenters.rig_role_label("ThumbTip.L"), "Left thumb tip")
	testing.expect_value(t, presenters.rig_role_label("SpineLower"), "Lower spine")
	testing.expect_value(t, presenters.rig_role_label("Reference:arm_upper_L_twist0"), "arm_upper_L_twist0")
	testing.expect_value(t, presenters.rig_role_group("Reference:arm_upper_L_twist0"), presenters.Role_Group.Left_Arm)
	testing.expect_value(t, presenters.rig_role_group("Reference:leg_knee_helper_R"), presenters.Role_Group.Right_Leg)
	testing.expect_value(t, presenters.rig_role_group("Reference:neck_1"), presenters.Role_Group.Trunk)
	testing.expect(t, presenters.rig_role_is_hand_point("Pinky3.R"))
	testing.expect(t, !presenters.rig_role_is_hand_point("Hand.R"))
}

@(test)
rig_stages_read_with_their_counts :: proc(t: ^testing.T) {
	testing.expect_value(t, presenters.rig_stage_text(.Skinning, 14, 58), "Skinning: 14 of 58 bones")
	testing.expect_value(t, presenters.rig_stage_text(.Validation, 1, 1), "Bending the joints through stress poses: 1 of 1 pose")
	testing.expect_value(t, presenters.rig_stage_text(.Repair, 0, 0), "Repairing the weights…")
	testing.expect_value(t, presenters.rig_stage_text(.Idle, 0, 0), "")
}
