package tests

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/presenters"
import "../src/usecases"

@(test)
rig_saved_fixes_restore_joint_and_part_after_reopening :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := join(folder, "fixes.json")
	s := adapters.os_services()
	c := long_eared_character()
	defer usecases.rig_close_character(c)
	key := usecases.rig_fixes_path(s, c)
	c.meshes[0].vertices[0].x += 1
	testing.expect(t, key != usecases.rig_fixes_path(s, c))
	c.meshes[0].vertices[0].x -= 1
	w := domain.rig_wizard_make(nil)
	testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "")
	testing.expect_value(t, domain.rig_wizard_correct_centerline(w, .5), "")
	testing.expect_value(t, domain.rig_wizard_continue(w), "")
	testing.expect_value(t, domain.rig_wizard_correct(w, "Head", {1, 118, 2}), "")
	testing.expect_value(t, domain.rig_wizard_continue(w), "")
	testing.expect_value(t, domain.rig_wizard_correct(w, "Index2.L", {50, 104, 3}), "")
	pin := domain.Rig_Attachment{{2, -1}, "Head", {.125, 0, -1}}
	testing.expect(t, usecases.rig_save_fixes(s, path, w, nil))
	testing.expect(t, usecases.rig_save_fixes(s, path, w, {pin}))
	fixes, error := usecases.rig_load_fixes(s, path)
	if !testing.expect(t, error == "" && len(fixes.attachments) == 1) {
		return
	}
	testing.expect_value(t, fixes.attachments[0], pin)
	fresh := domain.rig_wizard_make(nil)
	testing.expect_value(t, usecases.rig_load_landmarks(source_services(), fresh, c), "")
	testing.expect(t, usecases.rig_restore_points(fresh, fixes))
	testing.expect_value(t, fresh.anatomy.symmetry_plane_x, f32(.5))
	testing.expect_value(t, domain.rig_wizard_continue(fresh), "")
	testing.expect_value(t, domain.rig_anatomy_get(fresh.anatomy, "Head"), [3]f32{1, 118, 2})
	testing.expect_value(t, domain.rig_wizard_continue(fresh), "")
	testing.expect(t, usecases.rig_restore_points(fresh, fixes))
	testing.expect_value(t, domain.rig_anatomy_get(fresh.anatomy, "Index2.L"), [3]f32{50, 104, 3})
	cmd := presenters.rig_command({path = "model.fbx", attachments = fixes.attachments})
	testing.expect(t, strings.contains(cmd, "--attach") && strings.contains(cmd, "3@") && strings.contains(cmd, "=Head"))
	put_file(t, path, "{")
	bad, warning := usecases.rig_load_fixes(s, path)
	testing.expect(t, warning != "" && bad.version == 0)
}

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
		up = .Keep,
		facing = .Neg_Z,
		z_up = true,
		joint_volume = true,
	})
	testing.expect_value(t, command, "toolgun rig '/m/my hero.fbx' --profile human-female --up keep --facing -z --fingers auto,4 --centerline 0.50 --point Hand.L=41.50,120.00,-2.25 --hand-prior --to /m/out/hero.fbx --to /m/out/hero.vmdl --allow-deformation-errors --meshopt --z-up --strip-rig --joint-volume")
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
