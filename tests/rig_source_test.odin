package tests

import "base:runtime"
import "core:fmt"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/model"
import "../src/usecases"

// Tall ears are part of the body mesh, not tagged accessories. A height-
// based head estimate lands above the skull. Both skeletons below are in
// the same space, but use different names for their joints.
@(private)
long_eared_character :: proc(mixamo := false) -> ^domain.Rig_Character {
	character := new(domain.Rig_Character)
	character.has_existing_skin = true
	parts := make([dynamic]domain.Rig_Mesh_Part)
	append(&parts, box_mesh({0, 88, 0}, {12, 22, 7}), box_mesh({0, 122, 0}, {11, 12, 9}))
	bones := make([dynamic]domain.Rig_Source_Bone)
	add :: proc(bones: ^[dynamic]domain.Rig_Source_Bone, mixamo: bool, valve, other: string, parent: int, position: [3]f32) -> int {
		name := mixamo ? fmt.aprintf("mixamorig:%s", other) : fmt.aprintf("ValveBiped.Bip01_%s", valve)
		append(bones, domain.Rig_Source_Bone{name, parent, position, 1})
		return len(bones) - 1
	}
	add(&bones, mixamo, "Pelvis", "Hips", -1, {0, 71, 0})
	add(&bones, mixamo, "Spine", "Spine", 0, {0, 80, 0})
	add(&bones, mixamo, "Spine1", "Spine1", 1, {0, 87, 1})
	add(&bones, mixamo, "Spine4", "Spine2", 2, {0, 95, 1})
	add(&bones, mixamo, "Neck1", "Neck", 3, {0, 111, 1})
	add(&bones, mixamo, "Head1", "Head", 4, {0, 117, 2})
	for side in domain.Rig_Side {
		sign: f32 = side == .L ? 1 : -1
		prefix := side == .L ? "L_" : "R_"
		other := side == .L ? "Left" : "Right"
		append(&parts, box_mesh({sign * 7, 150, 0}, {3, 16, 3}))
		append(&parts, box_mesh({sign * 9, 38, 0}, {5, 36, 5}), box_mesh({sign * 9, 5, 5}, {5, 5, 10}))
		append(&parts, box_mesh({sign * 19, 107, 1}, {9, 5, 5}), box_mesh({sign * 36, 106, 1}, {9, 4, 4}))
		append(&parts, box_mesh({sign * 50, 105, 2}, {7, 3, 6}))
		append(&bones, domain.Rig_Source_Bone{fmt.aprintf("ear_%v", side), 5, {sign * 7, 148, 0}, 1})
		chain :: proc(bones: ^[dynamic]domain.Rig_Source_Bone, mixamo: bool, left, right: string, parent: int, valve, other: [4]string, positions: [4][3]f32) -> int {
			b := parent
			for p, i in positions {
				b = add(bones, mixamo, fmt.aprintf("%s%s", left, valve[i]), fmt.aprintf("%s%s", right, other[i]), b, p)
			}
			return b
		}
		chain(&bones, mixamo, prefix, other, 0, {"Thigh", "Calf", "Foot", "Toe0"}, {"UpLeg", "Leg", "Foot", "ToeBase"}, {{sign * 9, 72, 0}, {sign * 9, 43, 1}, {sign * 9, 9, 0}, {sign * 9, 3, 10}})
		hand := chain(&bones, mixamo, prefix, other, 3, {"Clavicle", "UpperArm", "Forearm", "Hand"}, {"Shoulder", "Arm", "ForeArm", "Hand"}, {{sign * 3, 108, 0}, {sign * 11, 108, 0}, {sign * 27, 106, 1}, {sign * 44, 105, 2}})
		for f in 0 ..< 4 {
			parent := hand
			for suffix, j in ([3]string{"", "1", "2"}) {
				valve := fmt.aprintf("%sFinger%d%s", prefix, f, suffix)
				finger := fmt.aprintf("%sHand%s%d", other, domain.RIG_FINGERS[f], j + 1)
				parent = add(&bones, mixamo, valve, finger, parent, {sign * f32(48 + 2 * j), 105, f32(5 - f * 2)})
			}
		}
	}
	character.meshes = parts[:]
	character.existing_bones = bones[:]
	return character
}

@(private)
source_services :: proc() -> usecases.Services {
	s: usecases.Services
	s.env.config_directory = proc(allocator: runtime.Allocator) -> string {return ""}
	return s
}

@(test)
rig_imported_joints_follow_the_skeleton_not_the_ears :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for mixamo in ([2]bool{false, true}) {
		character := long_eared_character(mixamo)
		w := domain.rig_wizard_make(nil)
		if e := usecases.rig_load_landmarks(source_services(), w, character); !testing.expectf(t, e == "", "%s", e) {
			continue
		}
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Head"), [3]f32{0, 117, 2})
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Neck"), [3]f32{0, 111, 1})
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "LowerLeg.R"), [3]f32{-9, 43, 1})
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Hand.L"), [3]f32{44, 105, 2})
		testing.expect_value(t, w.anatomy.pose, domain.Rig_Character_Pose.T_Pose)
		testing.expect_value(t, domain.rig_wizard_reset(w, .A_Pose_1), "")
		testing.expect_value(t, w.anatomy.pose, domain.Rig_Character_Pose.A_Pose_1)
		testing.expect_value(t, domain.rig_wizard_correct_centerline(w, 1), "")
		testing.expect_value(t, domain.rig_wizard_continue(w), "")
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Pelvis"), [3]f32{1, 71, 0})
		testing.expect_value(t, domain.rig_wizard_correct(w, "Head", {1, 118, 2}), "")
		testing.expect_value(t, domain.rig_wizard_continue(w), "")
		index, ok := domain.rig_anatomy_find(w.anatomy, "Index2.L")
		if !testing.expect(t, ok && !index.corrected && index.position == {50, 105, 3}, "source finger was not mapped") {
			continue
		}
		testing.expect(t, domain.rig_anatomy_has(w.anatomy, "RingTip.L") && !domain.rig_anatomy_has(w.anatomy, "Pinky1.L"))
		testing.expect_value(t, domain.rig_wizard_correct(w, "Index2.L", {50, 104, 3}), "")
		testing.expect_value(t, domain.rig_wizard_back(w), "")
		testing.expect_value(t, domain.rig_wizard_back(w), "")
		testing.expect_value(t, domain.rig_wizard_correct_centerline(w, .5), "")
		testing.expect_value(t, domain.rig_wizard_set_finger_counts(w, 3, 0), "")
		for _ in 0 ..< 3 {
			testing.expect_value(t, domain.rig_wizard_continue(w), "")
		}
		testing.expect(t, !domain.rig_anatomy_has(w.anatomy, "Ring1.L") && !domain.rig_anatomy_has(w.anatomy, "Thumb1.R"))
		profile := domain.Rig_Profile{version = 1, maximum_influences = 4, bones = domain.rig_canonical_bones()}
		rig, error := domain.rig_skeleton_solver_create(w.anatomy, &profile)
		if testing.expectf(t, error == "", "%s", error) {
			testing.expect_value(t, rig.bones[domain.rig_bone_index(rig, "Head")].position, [3]f32{1, 118, 2})
			testing.expect_value(t, rig.bones[domain.rig_bone_index(rig, "Index2.L")].position, [3]f32{50, 104, 3})
		}
	}
}

@(test)
rig_head_skin_keeps_ear_weights_and_neck_blends :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
	rows := make([]model.Source_Influence, len(c.meshes[2].vertices))
	c.existing_skin[2] = rows
	rows[0] = {joints = {6, 0, 0, 0}, weights = {1, 0, 0, 0}}
	rows[1] = {joints = {5, 4, 0, 0}, weights = {.75, .25, 0, 0}}
	rows[2] = {joints = {5, 11, 0, 0}, weights = {.02, .98, 0, 0}}
	w := domain.rig_wizard_make(nil)
	if !testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {
		return
	}
	if testing.expect(t, w.anatomy.source != nil && w.anatomy.source.head_share != nil, "no confirmed head surface") {
		shares := w.anatomy.source.head_share[2]
		testing.expect_value(t, shares[0], f32(1))
		testing.expect_value(t, shares[1], f32(.75))
		testing.expect_value(t, shares[2], f32(0))
	}
}

// Some GMod ports keep the original toe names on a ValveBiped skeleton.
// Losing either toe makes the rigger estimate the knees from the armor.
@(test)
rig_valve_armor_preserves_authored_knees_and_toes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	defer usecases.rig_close_character(c)
	for &b in c.existing_bones {
		switch {
		case strings.has_suffix(b.name, "L_Toe0"):
			b.name = "LLeg_Toe1"
		case strings.has_suffix(b.name, "R_Toe0"):
			b.name = "RLeg_Toe1"
		case strings.has_suffix(b.name, "_Calf"):
			b.position.y = 51
		}
	}
	w := domain.rig_wizard_make(nil)
	if !testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {
		return
	}
	testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "LowerLeg.L"), [3]f32{9, 51, 1})
	testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "LowerLeg.R"), [3]f32{-9, 51, 1})
	testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Toe.L"), [3]f32{9, 3, 10})
	testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Toe.R"), [3]f32{-9, 3, 10})
}

// A toe control may be a separate root. Don't lose the artist's ear
// weights because of it, or accept a detached control on the wrong side.
@(test)
rig_root_toes_keep_local_skin_but_reject_crossed_feet :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for crossed in ([2]bool{false, true}) {
		c := long_eared_character()
		defer usecases.rig_close_character(c)
		for &bone in c.existing_bones {
			if strings.has_suffix(bone.name, "_Toe0") {
				bone.parent = -1
				if crossed {
					bone.position.x = -bone.position.x
				}
			}
		}
		c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
		c.existing_skin[2] = make([]model.Source_Influence, len(c.meshes[2].vertices))
		for &row in c.existing_skin[2] {
			row = {joints = {6, 0, 0, 0}, weights = {1, 0, 0, 0}}
		}
		w := domain.rig_wizard_make(nil)
		testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "")
		extras := domain.rig_extras_of(c)
		if crossed {
			testing.expect(t, extras == nil && w.anatomy.source == nil)
		} else {
			testing.expect(t, extras != nil && len(extras.bones) == 1 && extras.bones[0].name == "ear_L")
			testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Toe.L"), [3]f32{9, 3, 10})
		}
	}
}

@(test)
rig_coincident_root_toes_follow_the_weighted_foot :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	defer usecases.rig_close_character(c)
	c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
	for &b in c.existing_bones {
		if !strings.has_suffix(b.name, "_Toe0") {
			continue
		}
		foot := b.parent
		b.parent, b.position = -1, c.existing_bones[foot].position
		p := b.position.x > 0 ? 4 : 10
		c.existing_skin[p] = make([]model.Source_Influence, len(c.meshes[p].vertices))
		for &row in c.existing_skin[p] {
			row = {joints = {u16(foot), 0, 0, 0}, weights = {1, 0, 0, 0}}
		}
	}
	w := domain.rig_wizard_make(nil)
	if testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {
		testing.expect(t, w.anatomy.source != nil)
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Toe.L"), [3]f32{9, 5, 5})
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Toe.R"), [3]f32{-9, 5, 5})
	}
}

@(test)
rig_chibi_shoulders_follow_the_low_arm_span :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for scale in ([2]f32{.25, 3}) {
		c := long_eared_character()
		defer usecases.rig_close_character(c)
		c.meshes[1] = box_mesh({0, 180, 0}, {43, 70, 39})
		c.meshes[2] = box_mesh({7, 140, 0}, {3, 12, 3})
		c.meshes[8] = box_mesh({-7, 140, 0}, {3, 12, 3})
		for m in c.meshes {
			for &v in m.vertices {v *= scale}
		}
		for &b in c.existing_bones {b.position *= scale}
		c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
		c.existing_skin[1] = make([]model.Source_Influence, len(c.meshes[1].vertices))
		for &row in c.existing_skin[1] {row = {joints = {5, 0, 0, 0}, weights = {1, 0, 0, 0}}}
		w := domain.rig_wizard_make(nil)
		if testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {
			testing.expect(t, w.anatomy.source != nil)
			testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Clavicle.R"), [3]f32{-3, 108, 0} * scale)
		}
		// The same silhouette must place both arms even without bones.
		a, err := domain.rig_body_detector_detect(c)
		if !testing.expect_value(t, err, "") {continue}
		for role in ([4]string{"UpperArm.L", "UpperArm.R", "Clavicle.L", "Clavicle.R"}) {
			q := domain.rig_anatomy_get(a, role) / scale
			testing.expectf(t, abs(q.y - 106) < 10 && q.x * (strings.has_suffix(role, ".L") ? 1 : -1) > 0, "%s at %v", role, q)
		}
	}
}

// On a rounded boot the ankle and weighted centroid coincide. Rejecting
// the whole skeleton here loses both arms on short, big-headed characters.
@(test)
rig_centered_feet_keep_both_authored_arm_chains :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for sparse in ([2]bool{false, true}) {
		c := long_eared_character()
		defer usecases.rig_close_character(c)
		c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
		for &b in c.existing_bones {
			if !strings.has_suffix(b.name, "_Toe0") {continue}
			b.name = "unused"
			foot := &c.existing_bones[b.parent]
			foot.position.y = 5
			i := foot.position.x > 0 ? 4 : 10
			c.existing_skin[i] = make([]model.Source_Influence, len(c.meshes[i].vertices))
			for &q, v in c.meshes[i].vertices {
				q.z -= 5
				if !sparse || q.z < 0 {
					c.existing_skin[i][v] = {joints = {u16(b.parent), 0, 0, 0}, weights = {1, 0, 0, 0}}
				}
			}
		}
		w := domain.rig_wizard_make(nil)
		if !testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {continue}
		if sparse {
			testing.expect(t, w.anatomy.source == nil, "heel-only weights fitted a forefoot")
			continue
		}
		testing.expect(t, w.anatomy.source != nil)
		for side in domain.Rig_Side {
			suffix := side == .L ? ".L" : ".R"
			first := side == .L ? 11 : 32
			for name, j in ([4]string{"Clavicle", "UpperArm", "LowerArm", "Hand"}) {
				testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, fmt.tprintf("%s%s", name, suffix)), c.existing_bones[first + j].position)
			}
			testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, fmt.tprintf("Toe%s", suffix)).z, f32(10))
		}
	}
}

// The artist's weights and the bones the humanoid has no role for survive
// the change of skeleton; dropped, what an ear carried follows the head.
@(test)
rig_skinned_import_keeps_its_skin_and_extra_bones :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	defer usecases.rig_close_character(c)
	// The torso and head, then per side: ear, leg, foot, upper arm, forearm, hand.
	owners := [?]string{"Spine1", "Head1", "ear_L", "L_Thigh", "L_Foot", "L_UpperArm", "L_Forearm", "L_Hand", "ear_R", "R_Thigh", "R_Foot", "R_UpperArm", "R_Forearm", "R_Hand"}
	c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
	for owner, p in owners {
		joint: u16
		for b, i in c.existing_bones {
			if strings.has_suffix(b.name, owner) {
				joint = u16(i)
			}
		}
		c.existing_skin[p] = make([]model.Source_Influence, len(c.meshes[p].vertices))
		for &row in c.existing_skin[p] {
			row = {joints = {joint, 0, 0, 0}, weights = {1, 0, 0, 0}}
		}
	}
	profile := domain.Rig_Profile{version = 1, maximum_influences = 4, bones = domain.rig_canonical_bones()}
	w := domain.rig_wizard_make(&profile)
	if !testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {
		return
	}
	for drop in ([2]bool{false, true}) {
		w.drop_extras = drop
		if drop {
			testing.expect_value(t, domain.rig_wizard_back(w), "")
		}
		for w.rig == nil {
			if !testing.expect_value(t, domain.rig_wizard_continue(w), "") {
				return
			}
		}
		rig := w.rig
		testing.expect(t, rig.authored && domain.rig_report_passed(rig.report), "the file's skin was solved again")
		head, ear := domain.rig_bone_index(rig, "Head"), domain.rig_bone_index(rig, "Extra:ear_L")
		testing.expect_value(t, ear >= 0, !drop)
		if !drop && ear >= 0 {
			testing.expect_value(t, rig.bones[ear].parent, head)
			testing.expect_value(t, rig.bones[ear].position, [3]f32{7, 148, 0})
		}
		testing.expect_value(t, rig.weights[2][0][0], domain.Rig_Influence{i32(drop ? head : ear), 1})
		testing.expect_value(t, rig.weights[5][0][0], domain.Rig_Influence{i32(domain.rig_bone_index(rig, "UpperArm.L")), 1})
		testing.expect_value(t, rig.weights[10][0][0], domain.Rig_Influence{i32(domain.rig_bone_index(rig, "Foot.R")), 1})
	}
}

@(test)
rig_stacked_spine_keeps_face_and_attachment_weights :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	defer usecases.rig_close_character(c)
	c.existing_bones[2].position = c.existing_bones[1].position
	parts := make([dynamic]domain.Rig_Mesh_Part)
	append(&parts, ..c.meshes)
	lashes := box_mesh({0, 123, 9}, {6, .2, .2})
	lashes.name = "lashes"
	ring := box_mesh({48, 105, 3}, {.3, .3, .3})
	ring.name, ring.hidden = "ring", true
	append(&parts, lashes, ring)
	c.meshes = parts[:]
	c.existing_skin = make([][]model.Source_Influence, len(parts))
	for joint, i in ([16]u16{1, 5, 6, 7, 9, 12, 13, 14, 27, 28, 30, 33, 34, 35, 5, 18}) {
		c.existing_skin[i] = make([]model.Source_Influence, len(parts[i].vertices))
		for &row in c.existing_skin[i] {
			row = {joints = {joint, 0, 0, 0}, weights = {1, 0, 0, 0}}
		}
	}
	profile := domain.Rig_Profile{version = 1, maximum_influences = 4, bones = domain.rig_canonical_bones()}
	w := domain.rig_wizard_make(&profile)
	if !testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") || !testing.expect(t, w.anatomy.source != nil) {
		return
	}
	testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "SpineMid"), [3]f32{0, 87.5, .5})
	for w.rig == nil {
		if !testing.expect_value(t, domain.rig_wizard_continue(w), "") {
			return
		}
	}
	testing.expect(t, w.rig.authored)
	for role, i in ([2]string{"Head", "Index1.L"}) {
		bone := domain.rig_bone_index(w.rig, role)
		for row in w.rig.weights[14 + i] {
			testing.expect_value(t, len(row), 1)
			testing.expect_value(t, row[0], domain.Rig_Influence{i32(bone), 1})
		}
	}
}

@(test)
rig_sfm_clothing_and_body_follow_one_skeleton :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	defer usecases.rig_close_character(c)
	// A partial clothing armature comes first in the FBX. It shares the
	// torso and arms but has neither a head nor knees.
	bones := make([dynamic]domain.Rig_Source_Bone)
	clothing_joints := [7]int{0, 1, 2, 3, 11, 12, 13}
	for name, i in ([7]string{"Waist", "Spine 1", "Spine 2", "Spine 4", "Collar L", "Arm L", "Elbow L"}) {
		source := c.existing_bones[clothing_joints[i]]
		append(&bones, domain.Rig_Source_Bone{name, i - 1, source.position, source.rotation})
	}
	clothing := len(bones)
	for name, i in ([6]string{"Waist", "Spine 1", "Spine 2", "Spine 4", "Neck 1", "Head"}) {
		b := c.existing_bones[i]
		b.name = name
		if b.parent >= 0 {
			b.parent += clothing
		}
		append(&bones, b)
	}
	for side, index in ([2]string{"L", "R"}) {
		start := len(bones)
		for name, j in ([8]string{"Leg", "Knee", "Foot", "Toes", "Collar", "Arm", "Elbow", "Hand"}) {
			b := c.existing_bones[7 + index * 21 + j]
			b.name = fmt.aprintf("%s %s", name, side)
			b.parent = j == 0 ? clothing : j == 4 ? clothing + 3 : start + j - 1
			append(&bones, b)
		}
	}
	append(&bones, domain.Rig_Source_Bone{"Hair", clothing + 5, {7, 148, 0}, 1}, domain.Rig_Source_Bone{"Belt", clothing, {0, 74, 3}, 1})
	c.existing_bones = bones[:]
	c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
	owners := [?]int{2, clothing + 5, len(bones) - 2, clothing + 6, clothing + 8, 5, 6, clothing + 13, len(bones) - 1, clothing + 14, clothing + 16, clothing + 19, clothing + 20, clothing + 21}
	for owner, p in owners {
		c.existing_skin[p] = make([]model.Source_Influence, len(c.meshes[p].vertices))
		for &row in c.existing_skin[p] {
			row = {joints = {u16(owner), 0, 0, 0}, weights = {1, 0, 0, 0}}
		}
	}
	presets := usecases.retarget_presets(source_services())
	skeleton := domain.Skeleton{bones = make([]domain.Bone, len(bones))}
	for b, i in bones {
		skeleton.bones[i] = {name = b.name, parent = b.parent}
	}
	mapping, preset := domain.detect_mapping(skeleton, presets)
	testing.expect_value(t, preset, "sfm_waist")
	testing.expect_value(t, mapping.bones[.Hips], clothing)
	testing.expect_value(t, mapping.bones[.Clavicle_L], clothing + 10)
	testing.expect_value(t, mapping.bones[.Forearm_L], clothing + 12)
	testing.expect_value(t, mapping.bones[.Calf_R], clothing + 15)
	profile := domain.Rig_Profile{version = 1, maximum_influences = 4, bones = domain.rig_canonical_bones()}
	w := domain.rig_wizard_make(&profile)
	if !testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") || !testing.expect(t, w.anatomy.source != nil) {
		return
	}
	for w.rig == nil {
		if !testing.expect_value(t, domain.rig_wizard_continue(w), "") {
			return
		}
	}
	rig := w.rig
	testing.expect(t, rig.authored)
	for role, p in ([9]string{"SpineMid", "Head", "Extra:Hair", "UpperLeg.L", "Foot.L", "UpperArm.L", "LowerArm.L", "Hand.L", "Extra:Belt"}) {
		want := domain.Rig_Influence{i32(domain.rig_bone_index(rig, role)), 1}
		for row in rig.weights[p] {
			testing.expect_value(t, row[0], want)
		}
	}
	for pair in ([2][2]string{{"Extra:Hair", "Head"}, {"Extra:Belt", "Pelvis"}}) {
		joint := domain.rig_bone_index(rig, pair[0])
		if testing.expect(t, joint >= 0) {
			testing.expect_value(t, rig.bones[joint].parent, domain.rig_bone_index(rig, pair[1]))
		}
	}
}

// A long tail and detached clothes can make the silhouette look upright
// along the wrong axis. Use the bip joints even in a rotated FBX.
@(test)
rig_sfm_bip_orients_from_the_spine_not_the_tail :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	defer usecases.rig_close_character(c)
	for name, i in ([6]string{"bip_pelvis", "bip_spine_0", "bip_spine_1", "bip_spine_3", "bip_neck", "bip_head"}) {
		c.existing_bones[i].name = name
	}
	for side in domain.Rig_Side {
		first := side == .L ? 7 : 28
		for name, i in ([8]string{"hip", "knee", "foot", "toe", "collar", "upperArm", "lowerArm", "hand"}) {
			c.existing_bones[first + i].name = fmt.aprintf("bip_%s_%v", name, side)
		}
		for digit, f in ([4]string{"thumb", "index", "middle", "ring"}) {
			for j in 0 ..< 3 {
				c.existing_bones[first + 8 + f * 3 + j].name = fmt.aprintf("bip_%s_%d_%v", digit, j, side)
			}
		}
	}
	parts := make([]domain.Rig_Mesh_Part, len(c.meshes) + 1)
	copy(parts, c.meshes)
	parts[len(c.meshes)] = box_mesh({0, 75, -100}, {2, 2, 100})
	c.meshes = parts
	for &b in c.existing_bones {
		b.position = {b.position.x, b.position.z, -b.position.y}
	}
	for m in c.meshes {
		for &p in m.vertices {
			p = {p.x, p.z, -p.y}
		}
	}
	s := source_services()
	domain.rig_humanoid_normalize(c, usecases.retarget_presets(s), false)
	w := domain.rig_wizard_make(nil)
	if !testing.expect_value(t, usecases.rig_load_landmarks(s, w, c), "") {
		return
	}
	testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Head"), [3]f32{0, 117, 2})
	testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "LowerLeg.R"), [3]f32{-9, 43, 1})
	testing.expect_value(t, domain.rig_wizard_continue(w), "")
	testing.expect_value(t, domain.rig_wizard_continue(w), "")
	testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Index2.L"), [3]f32{50, 105, 3})
}

// Original Source reference meshes exported from MDL through Blender.
// The private fixture library isn't required to run the synthetic case.
@(test)
rig_source_model_axes :: proc(t: ^testing.T) {
	folder :: "/tmp/toolgun-fixtures/rigger/source/"
	if !os.exists(folder) {
		return
	}
	s := adapters.os_services()
	for name in ([?]string{
		"scout", "soldier", "pyro", "demo", "heavy", "engineer", "medic", "sniper", "spy",
		"alyx", "barney", "kleiner", "monk", "combine_soldier", "police",
		"survivor_coach", "survivor_gambler", "survivor_mechanic", "survivor_producer",
	}) {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		c, problem := usecases.rig_open_character(s, fmt.aprintf("%s%s.fbx", folder, name))
		if !testing.expectf(t, problem == "", "%s: %s", name, problem) {
			continue
		}
		defer usecases.rig_close_character(c)
		w := domain.rig_wizard_make(nil)
		if e := usecases.rig_load_landmarks(s, w, c); !testing.expectf(t, e == "", "%s: %s", name, e) {
			continue
		}
		head := domain.rig_anatomy_get(w.anatomy, "Head")
		pelvis := domain.rig_anatomy_get(w.anatomy, "Pelvis")
		left := domain.rig_anatomy_get(w.anatomy, "Foot.L")
		right := domain.rig_anatomy_get(w.anatomy, "Foot.R")
		testing.expectf(t, head.y > pelvis.y && pelvis.y > max(left.y, right.y) && left.x > right.x, "%s: wrong body axes", name)
		testing.expectf(t, w.anatomy.source != nil, "%s: lost the source rig", name)
	}
}

// The tail must not pull either the root or the whole character backwards.
@(test)
rig_origin_follows_pelvis_not_tail :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	presets := usecases.retarget_presets(source_services())
	for depth in ([2]f32{70, 160}) {
		c := long_eared_character()
		defer usecases.rig_close_character(c)
		parts := make([]domain.Rig_Mesh_Part, len(c.meshes) + 1)
		copy(parts, c.meshes)
		parts[len(c.meshes)] = box_mesh({0, 75, -depth}, {3, 5, 5})
		c.meshes = parts
		offset := [3]f32{4, 0, 7}
		for &b in c.existing_bones {
			b.position += offset
		}
		for part in c.meshes {
			for &p in part.vertices {
				p += offset
			}
		}
		domain.rig_humanoid_normalize(c, presets, false)
		testing.expect_value(t, c.existing_bones[0].position, [3]f32{0, 71, 0})
		testing.expect_value(t, c.meshes[0].vertices[0], [3]f32{-12, 66, -7})
		testing.expect_value(t, parts[len(parts) - 1].vertices[0], [3]f32{-3, 70, -depth - 5})
		w := domain.rig_wizard_make(nil)
		if testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {
			testing.expect(t, w.anatomy.source != nil)
			testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Pelvis"), [3]f32{0, 71, 0})
			testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Root"), [3]f32{})
		}
	}
}

@(test)
rig_long_tail_does_not_move_an_unskinned_body_off_origin :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for depth in ([2]f32{0, 300}) {
		c := long_eared_character()
		c.existing_bones, c.has_existing_skin = nil, false
		parts := make([]domain.Rig_Mesh_Part, len(c.meshes) + 1)
		copy(parts, c.meshes)
		parts[len(c.meshes)] = box_mesh({0, 75, -160}, {3, 5, 5})
		c.meshes = parts
		for part in parts {
			for &p in part.vertices {
				p.z += depth
			}
		}
		domain.rig_humanoid_normalize(c, nil, false)
		testing.expect(t, abs(c.meshes[0].vertices[0].z + 7) < .01, "the torso moved away from the origin")
	}
}

// A character that lies in its file is stood up, unless it is said to be right
// as it is, or which way is up.
@(test)
rig_up_direction_can_be_chosen :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	presets := usecases.retarget_presets(source_services())
	// The way from the hips to the head after the file was read.
	spine :: proc(up: domain.Rig_Up, presets: []domain.Preset) -> ([3]f32, int) {
		c := long_eared_character()
		lay :: proc(p: [3]f32) -> [3]f32 {
			return {p.x, -p.z, p.y}
		}
		for part in c.meshes {
			for &p in part.vertices {
				p = lay(p)
			}
		}
		for &bone in c.existing_bones {
			bone.position = lay(bone.position)
		}
		domain.rig_humanoid_normalize(c, presets, false, up)
		HIPS, HEAD :: 0, 5
		return linalg.normalize(c.existing_bones[HEAD].position - c.existing_bones[HIPS].position), len(c.import_warnings)
	}
	found, said := spine(.Auto, presets)
	testing.expect(t, found.y > .9 && said > 0, "a lying character was not stood up")
	kept, _ := spine(.Keep, presets)
	testing.expect(t, abs(kept.y) < .2, "a character to leave alone was turned")
	chosen, _ := spine(.Pos_Z, presets)
	testing.expect(t, chosen.y > .9)
	// The body alone, without a skeleton that is known, says the same.
	bare, _ := spine(.Keep, nil)
	testing.expect(t, abs(bare.y) < .2)
	over, _ := spine(.Neg_Z, presets)
	testing.expect(t, over.y < -.9)
	// The origin of a lying file is not where the feet are.
	c := long_eared_character()
	for part in c.meshes {
		for &p in part.vertices {
			p = {p.x, -p.z, p.y - 80}
		}
	}
	for &bone in c.existing_bones {
		p := bone.position
		bone.position = {p.x, -p.z, p.y - 80}
	}
	domain.rig_humanoid_normalize(c, presets, false, .Pos_Z)
	testing.expect(t, abs(domain.rig_character_minimum(c).y) < .01)
	testing.expect(t, domain.rig_distance(c.existing_bones[5].position, {0, 117, 2}) < .01)
}

// Source names on the limbs, Blender's on the trunk, and a tail as long as the
// body is tall: the hips and the head are those the limbs and ears hang from.
@(test)
rig_trunk_without_names_is_found_from_the_limbs :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	mixed :: proc() -> ^domain.Rig_Character {
		c := long_eared_character()
		for name, i in ([6]string{"ValveBiped.Bip01_Spine", "spine.001", "spine.002", "spine.003", "spine.004", "spine.006"}) {
			c.existing_bones[i].name = name
		}
		parts := make([dynamic]domain.Rig_Mesh_Part)
		append(&parts, ..c.meshes)
		append(&parts, box_mesh({0, 80, -80}, {8, 8, 72}))
		c.meshes = parts[:]
		return c
	}
	presets := usecases.retarget_presets(source_services())
	c := mixed()
	domain.rig_humanoid_normalize(c, presets, false)
	testing.expect_value(t, c.existing_bones[5].position, [3]f32{0, 117, 2})
	testing.expect_value(t, len(c.import_warnings), 0)
	w := domain.rig_wizard_make(nil)
	if e := usecases.rig_load_landmarks(source_services(), w, mixed()); testing.expectf(t, e == "", "%s", e) {
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Head"), [3]f32{0, 117, 2})
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Neck"), [3]f32{0, 111, 1})
	}
	// A pony tail alone on the last bone is no head: the names stay unknown.
	c = mixed()
	c.existing_bones[5].name = "hair"
	for &b in c.existing_bones {
		if b.parent == 5 {
			b.parent = 3
		}
	}
	w = domain.rig_wizard_make(nil)
	_ = usecases.rig_load_landmarks(source_services(), w, c)
	testing.expect(t, w.anatomy.source == nil)
}

// Whichever way a character lies in its file, a click on its head and one on
// its front stand it up and turn it round.
@(test)
rig_clicks_on_head_and_front_turn_any_character_right :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	lying :: proc(m: matrix[3, 3]f32, up: domain.Rig_Up, front: domain.Creature_Facing) -> ^domain.Rig_Character {
		c := long_eared_character()
		for part in c.meshes {
			for &p in part.vertices {
				p = m * p
			}
		}
		for &b in c.existing_bones {
			b.position = m * b.position
		}
		// Two bones no skeleton has say where the face is and looks.
		bones := make([dynamic]domain.Rig_Source_Bone)
		append(&bones, ..c.existing_bones)
		append(&bones, domain.Rig_Source_Bone{"face", 5, m * [3]f32{0, 122, 9}, 1}, domain.Rig_Source_Bone{"looks", 5, m * [3]f32{0, 122, 19}, 1})
		c.existing_bones = bones[:]
		domain.rig_humanoid_normalize(c, nil, false, up, front)
		return c
	}
	face :: proc(c: ^domain.Rig_Character) -> (at, toward: [3]f32) {
		n := len(c.existing_bones)
		at = c.existing_bones[n - 2].position
		return at, linalg.normalize(c.existing_bones[n - 1].position - at)
	}
	axes := [6][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}
	for u in axes {
		for f in axes {
			if linalg.dot(u, f) != 0 {
				continue
			}
			x := linalg.cross(u, f)
			m := matrix[3, 3]f32{
				x.x, u.x, f.x,
				x.y, u.y, f.y,
				x.z, u.z, f.z,
			}
			c := lying(m, .Keep, .Pos_Z)
			at, _ := face(c)
			up := domain.rig_up_with_head_at(c, at)
			c = lying(m, up, .Pos_Z)
			testing.expect_value(t, domain.rig_up_now(c), up)
			toward: [3]f32
			at, toward = face(c)
			front := domain.rig_front_with_face_at(c, at, toward)
			c = lying(m, up, front)
			testing.expect_value(t, domain.rig_front_now(c), front)
			_, toward = face(c)
			spine := linalg.normalize(c.existing_bones[5].position - c.existing_bones[0].position)
			testing.expectf(t, spine.y > .9 && toward.z > .9, "up %v front %v: %v %v, spine %v, looks %v", u, f, up, front, spine, toward)
		}
	}
}

// A silhouette cannot tell a character's front from its back. Its named
// joints can: the toes point forward and the left hand is on its left.
@(test)
rig_named_skeleton_turns_a_backward_file :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	for &b in c.existing_bones {
		b.position.x, b.position.z = -b.position.x, -b.position.z
	}
	for m in c.meshes {
		for &p in m.vertices {
			p.x, p.z = -p.x, -p.z
		}
	}
	domain.rig_humanoid_normalize(c, usecases.retarget_presets(source_services()), false)
	testing.expect_value(t, len(c.import_warnings), 1)
	for b in c.existing_bones {
		switch {
		case strings.has_suffix(b.name, "L_Toe0"):
			testing.expect_value(t, b.position, [3]f32{9, 3, 10})
		case strings.has_suffix(b.name, "R_Hand"):
			testing.expect_value(t, b.position, [3]f32{-44, 105, 2})
		}
	}
	testing.expect_value(t, c.meshes[1].vertices[7], [3]f32{11, 134, 9})
	// Already facing the front: left alone.
	domain.rig_humanoid_normalize(c, usecases.retarget_presets(source_services()), false)
	testing.expect_value(t, len(c.import_warnings), 1)
}

// The automatic retry can improve a neck found inside a wide collar, but
// must never move the neck a user deliberately placed there.
@(test)
rig_neck_retry_respects_a_reviewed_joint :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	meshes := [?]domain.Rig_Mesh_Part{
		box_mesh({0, 56, 0}, {6, 56, 6}),
		box_mesh({0, 118, 0}, {2, 6, 2}),
	}
	c := domain.Rig_Character{meshes = meshes[:]}
	a := domain.rig_anatomy_new()
	domain.rig_anatomy_set(a, "Neck", {0, 110, 0}, .7)
	domain.rig_anatomy_set(a, "Head", {0, 120, 0}, .7)
	_, rise, moved := domain.rig_neck_raised(&c, a)
	testing.expect(t, moved && rise >= 2, "automatic neck did not move above the collar")
	testing.expect(t, domain.rig_anatomy_correct(a, "Neck", {0, 111, 0}))
	_, _, moved = domain.rig_neck_raised(&c, a)
	testing.expect(t, !moved, "the retry replaced a reviewed neck position")
}

@(test)
rig_hidden_alternates_do_not_move_body_or_hand_nodes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	base := long_eared_character()
	base.existing_bones, base.has_existing_skin = nil, false
	c := base^
	c.meshes = make([]domain.Rig_Mesh_Part, len(base.meshes) + 2)
	n := copy(c.meshes, base.meshes)
	c.meshes[n] = box_mesh({-200, 100, 0}, {15, 30, 10})
	c.meshes[n + 1] = box_mesh({25, 210, 20}, {20, 20, 20})
	c.meshes[n].hidden, c.meshes[n + 1].hidden = true, true
	domain.rig_humanoid_normalize(base, nil, false)
	domain.rig_humanoid_normalize(&c, nil, false)
	want, err := domain.rig_body_detector_detect(base)
	if !testing.expect(t, err == "", err) {
		return
	}
	got, fit_error := domain.rig_body_detector_detect(&c)
	if !testing.expect(t, fit_error == "", fit_error) {
		return
	}
	testing.expect_value(t, got.height, want.height)
	for p in want.points {
		testing.expectf(t, domain.rig_anatomy_get(got, p.role) == p.position, "alternate moved %s", p.role)
	}
	testing.expect(t, len(c.meshes) == n + 2 && c.meshes[n].hidden && c.meshes[n + 1].hidden)
}

@(test)
rig_skinned_shoes_support_the_authored_ankles :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
	for &m, i in c.meshes {
		if m.vertices[0].y == 0 {
			m.kind = .Shoe
			c.existing_skin[i] = make([]model.Source_Influence, len(m.vertices))
			for &row in c.existing_skin[i] {
				row.weights[0] = 1
				row.joints[0] = m.vertices[0].x > 0 ? 9 : 30
			}
		}
	}
	w := domain.rig_wizard_make(nil)
	defer domain.rig_extras_release(c)
	if err := usecases.rig_load_landmarks(source_services(), w, c); testing.expect(t, err == "", err) {
		testing.expect(t, w.anatomy.source != nil)
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Root").y, f32(0))
		testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Toe.L"), [3]f32{9, 3, 10})
	}
}

@(test)
rig_mixed_joint_names_keep_landmarks_without_trusting_controls :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for problem in ([5]string{"valid", "tall", "crossed", "ambiguous", "control"}) {
		c := long_eared_character()
		defer usecases.rig_close_character(c)
		b := c.existing_bones
		b[0].name, b[1].name, b[2].name, b[3].name = "hips", "Spine_01", "unused", "chest"
		b[4].name, b[5].name, b[5].parent = "unused", "Head", 3
		for side in domain.Rig_Side {
			base := 7 + int(side) * 21
			for stem, i in ([8]string{"UpperLeg", "shin", "foot", "toes", "unused", "upper_arm", "lowerArm", "wrist"}) {
				b[base + i].name = fmt.aprintf("Armature|%s.%v", stem, side)
			}
			b[base + 5].parent = 3
			for digit in 0 ..< 4 {
				for joint in 0 ..< 3 {
					b[base + 8 + digit * 3 + joint].name = fmt.aprintf("f_%s.%02d.%v", domain.RIG_FINGERS[digit], joint + 1, side)
				}
			}
		}
		c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
		c.existing_skin[1] = make([]model.Source_Influence, len(c.meshes[1].vertices))
		for &row in c.existing_skin[1] {
			row = {joints = {5, 0, 0, 0}, weights = {1, 0, 0, 0}}
		}
		switch problem {
		case "tall":
			// The head sits just above half height; the short shins are
			// still well separated from the knees relative to the torso.
			for i in ([2]int{2, 8}) {
				for &v in c.meshes[i].vertices {
					if v.y > 150 {
						v.y = 225
					}
				}
			}
			b[8].position.y, b[29].position.y = 21, 21
		case "crossed":
			b[13].parent = 33
		case "ambiguous":
			b[6].name = "wrist.L"
		case "control":
			b[14].name = "wrist.IK.L"
		}
		w := domain.rig_wizard_make(nil)
		if !testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {
			continue
		}
		if problem != "valid" && problem != "tall" {
			testing.expectf(t, w.anatomy.source == nil, "%s: trusted an unsafe skeleton", problem)
		} else if testing.expect(t, w.anatomy.source != nil) {
			testing.expect(t, w.anatomy.source.head_share != nil)
			testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "Hand.L"), b[14].position)
			testing.expect_value(t, domain.rig_anatomy_get(w.anatomy, "LowerLeg.R"), b[29].position)
			testing.expect_value(t, w.anatomy.source.fingers[.R], 4)
			testing.expect_value(t, w.anatomy.source.position[.Index_2_L], b[19].position)
		}
	}
}

@(test)
rig_untrusted_armatures_and_exact_mode_keep_geometry :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	expected, error := domain.rig_body_detector_detect(long_eared_character())
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	for problem in ([?]string{"unskinned", "missing", "cyclic", "mirrored", "sideways", "detached", "exact"}) {
		c := long_eared_character()
		w := domain.rig_wizard_make(nil)
		switch problem {
		case "unskinned":
			c.has_existing_skin = false
		case "missing":
			c.existing_bones[5].name = "EarBase"
		case "cyclic":
			c.existing_bones[0].parent = 5
		case "mirrored":
			for &b in c.existing_bones {
				b.position.x = -b.position.x
			}
		case "sideways":
			for &b in c.existing_bones {
				b.position.x, b.position.z = b.position.z, -b.position.x
			}
		case "detached":
			c.existing_bones[5].position.z += 35
		case "exact":
			w.exact = true
		}
		if e := usecases.rig_load_landmarks(source_services(), w, c); testing.expectf(t, e == "", "%s: %s", problem, e) {
			for point in expected.points {
				testing.expectf(t, domain.rig_anatomy_get(w.anatomy, point.role) == point.position, "%s: moved %s", problem, point.role)
			}
		}
	}
}

// A detached, unpainted face part and a hole on a sleeve must not trigger
// a new skin for the whole character. There are no extra bones to rescue
// this path: both the authored blend and the local fits must survive.
@(test)
rig_partial_skin_keeps_paint_and_fits_only_missing_vertices :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	defer usecases.rig_close_character(c)
	parts := make([dynamic]domain.Rig_Mesh_Part)
	append(&parts, ..c.meshes)
	lashes := box_mesh({0, 123, 9}, {6, .2, .2})
	lashes.kind, lashes.name = .Accessory, "lashes"
	append(&parts, lashes)
	c.meshes = parts[:]
	c.existing_skin = make([][]model.Source_Influence, len(parts))
	for joint, p in ([14]u16{1, 5, 5, 7, 9, 12, 13, 14, 5, 28, 30, 33, 34, 35}) {
		c.existing_skin[p] = make([]model.Source_Influence, len(parts[p].vertices))
		for &row in c.existing_skin[p] {
			row = {joints = {joint, 0, 0, 0}, weights = {1, 0, 0, 0}}
		}
	}
	c.existing_skin[6][0] = {joints = {13, 12, 0, 0}, weights = {.75, .25, 0, 0}}
	c.existing_skin[6][1] = {}
	c.meshes[6].vertices[1] = {36, 102, 1}
	profile := domain.Rig_Profile{version = 1, maximum_influences = 4, bones = domain.rig_canonical_bones()}
	w := domain.rig_wizard_make(&profile)
	if !testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {
		return
	}
	kept := domain.rig_extras_of(c)
	if !testing.expect(t, kept != nil && kept.skinned && len(kept.bones) == 0) {
		return
	}
	testing.expect_value(t, kept.bare, len(lashes.vertices) + 1)
	for w.rig == nil {
		if !testing.expect_value(t, domain.rig_wizard_continue(w), "") {
			return
		}
	}
	rig := w.rig
	testing.expect(t, rig.authored && domain.rig_report_passed(rig.report))
	upper := i32(domain.rig_bone_index(rig, "UpperArm.L"))
	lower := i32(domain.rig_bone_index(rig, "LowerArm.L"))
	head := i32(domain.rig_bone_index(rig, "Head"))
	blend := rig.weights[6][0]
	if testing.expect_value(t, len(blend), 2) {
		testing.expect_value(t, blend[0], domain.Rig_Influence{lower, .75})
		testing.expect_value(t, blend[1], domain.Rig_Influence{upper, .25})
	}
	testing.expect_value(t, rig.weights[6][1][0], domain.Rig_Influence{lower, 1})
	for row in rig.weights[len(parts) - 1] {
		testing.expect_value(t, row[0], domain.Rig_Influence{head, 1})
	}
	warned := false
	for issue in rig.report.issues {
		warned ||= !issue.error && issue.code == "source-skin-recovery"
	}
	testing.expect(t, warned, "missing review warning for locally fitted attachments")
}

// An accessory armature can leave its only joint at the file origin.
// Nothing is bare here: the painted surface identifies what should carry it.
@(test)
rig_detached_weighted_root_follows_its_surface :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := long_eared_character()
	defer usecases.rig_close_character(c)
	c.existing_bones[6].parent = -1
	c.existing_bones[6].position = {}
	c.existing_skin = make([][]model.Source_Influence, len(c.meshes))
	for joint, p in ([14]u16{1, 5, 6, 7, 9, 12, 13, 14, 27, 28, 30, 33, 34, 35}) {
		c.existing_skin[p] = make([]model.Source_Influence, len(c.meshes[p].vertices))
		for &row in c.existing_skin[p] {
			row = {joints = {joint, 0, 0, 0}, weights = {1, 0, 0, 0}}
		}
	}
	profile := domain.Rig_Profile{version = 1, maximum_influences = 4, bones = domain.rig_canonical_bones()}
	w := domain.rig_wizard_make(&profile)
	if !testing.expect_value(t, usecases.rig_load_landmarks(source_services(), w, c), "") {
		return
	}
	kept := domain.rig_extras_of(c)
	if !testing.expect(t, kept != nil && kept.skinned && kept.bare == 0 && kept.unmapped == 1) {
		return
	}
	for w.rig == nil {
		if !testing.expect_value(t, domain.rig_wizard_continue(w), "") {
			return
		}
	}
	head := i32(domain.rig_bone_index(w.rig, "Head"))
	ear := i32(domain.rig_bone_index(w.rig, "Extra:ear_R"))
	for row, i in w.rig.weights[2] {
		testing.expect_value(t, row[0], domain.Rig_Influence{head, 1})
		testing.expect_value(t, w.rig.weights[8][i][0], domain.Rig_Influence{ear, 1})
	}
}
