package tests

import "core:fmt"
import "core:mem/virtual"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

@(private = "file")
Creature_Test_Bone :: struct {
	name:     string,
	parent:   int,
	position: [3]f32,
}

@(private = "file")
build_test_skeleton :: proc(nodes: []Creature_Test_Bone) -> domain.Skeleton {
	bones := make([]domain.Bone, len(nodes))
	for n, i in nodes {
		local := n.position
		if n.parent >= 0 {
			local -= nodes[n.parent].position
		}
		bones[i] = {
			name   = n.name,
			parent = n.parent,
			rest   = {translation = local, rotation = 1, scale = {1, 1, 1}},
		}
	}
	return {bones = bones, up_axis = .Y, unit_meters = 0.01}
}

@(private = "file")
add_test_chain :: proc(nodes: ^[dynamic]Creature_Test_Bone, parent: int, names: []string, pts: [][3]f32) {
	p := parent
	for i in 0 ..< len(names) {
		append(nodes, Creature_Test_Bone{names[i], p, pts[i]})
		p = len(nodes^) - 1
	}
}

@(private = "file")
count_roles :: proc(profile: domain.Body_Profile, role: domain.Limb_Role) -> (n: int) {
	for limb in profile.limbs {
		if limb.role == role {
			n += 1
		}
	}
	return
}

@(private = "file")
has_role_slot :: proc(profile: domain.Body_Profile, role: domain.Limb_Role, slot: string) -> bool {
	for limb in profile.limbs {
		if limb.role == role && limb.slot == slot {
			return true
		}
	}
	return false
}

@(private = "file")
make_quadruped_skeleton :: proc(front_left_names, front_right_names, back_left_names, back_right_names, tail_names: []string) -> domain.Skeleton {
	nodes := make([dynamic]Creature_Test_Bone)
	append(&nodes, Creature_Test_Bone{"pelvis", -1, {0, 60, -25}})
	append(&nodes, Creature_Test_Bone{"spine", 0, {0, 62, 0}})
	append(&nodes, Creature_Test_Bone{"chest", 1, {0, 64, 25}})
	append(&nodes, Creature_Test_Bone{"neck", 2, {0, 74, 38}})
	append(&nodes, Creature_Test_Bone{"head", 3, {0, 82, 52}})

	leg_pts :: proc(x, z: f32, count: int) -> [][3]f32 {
		pts := make([][3]f32, count)
		for i in 0 ..< count {
			t := count == 1 ? f32(1) : f32(i) / f32(count - 1)
			pts[i] = {x, 58 * (1 - t), z + (i == count - 1 ? 6 : 0)}
		}
		return pts
	}
	add_test_chain(&nodes, 2, front_left_names, leg_pts(15, 25, len(front_left_names)))
	add_test_chain(&nodes, 2, front_right_names, leg_pts(-15, 25, len(front_right_names)))
	add_test_chain(&nodes, 0, back_left_names, leg_pts(15, -25, len(back_left_names)))
	add_test_chain(&nodes, 0, back_right_names, leg_pts(-15, -25, len(back_right_names)))

	if len(tail_names) > 0 {
		tpts := make([][3]f32, len(tail_names))
		for i in 0 ..< len(tail_names) {
			tpts[i] = {0, 60 - f32(i) * 4, -38 - f32(i) * 12}
		}
		add_test_chain(&nodes, 0, tail_names, tpts)
	}
	return build_test_skeleton(nodes[:])
}

@(test)
quadruped_in_mid_stride_keeps_all_four_leg_chains :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := make_quadruped_skeleton({"front_upper_leg_L", "front_lower_leg_L", "front_paw_L"}, {"front_upper_leg_R", "front_lower_leg_R", "front_paw_R"}, {"hind_upper_leg_L", "hind_lower_leg_L", "hind_hock_L", "hind_paw_L"}, {"hind_upper_leg_R", "hind_lower_leg_R", "hind_hock_R", "hind_paw_R"}, nil)
	s.bones[domain.find_bone(s,"hind_upper_leg_L")].rest.translation.z += 24
	s.bones[domain.find_bone(s,"hind_upper_leg_R")].rest.translation.z -= 24
	mapping, _ := domain.detect_mapping(s,nil)
	p := domain.build_profile(s,mapping)
	testing.expect_value(t,p.creature,domain.Creature_Kind.Quadruped)
	for slot in ([4]string{"front-left","front-right","back-left","back-right"}) {
		testing.expect(t,has_role_slot(p,.Leg,slot),slot)
	}
}

@(test)
creature_terminal_paws_plant_at_the_joint_even_when_the_paw_turns :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := make_quadruped_skeleton({"front_thigh_L", "front_shin_L", "front_paw_L"}, {"front_thigh_R", "front_shin_R", "front_paw_R"}, {"hind_thigh_L", "hind_shin_L", "hind_hoof_L"}, {"hind_thigh_R", "hind_shin_R", "hind_hoof_R"}, nil)
	profile := domain.build_profile(s, domain.mapping_empty())
	clip := domain.clip_for(s, {frames = 15, fps = 30})
	paw := domain.find_bone(s, "front_paw_L")
	for f in 0 ..< clip.frames {
		if f%2 == 1 {
			clip.rotations[f*clip.bone_count+paw] = quaternion(x = .6, y = 0, z = 0, w = .8)
		}
	}
	contacts := domain.detect_foot_contacts(s, clip, profile, domain.DEFAULT_FOOT_CONTACTS)
	testing.expect_value(t, len(contacts.legs), 4)
	for leg in contacts.legs {
		testing.expect_value(t, len(leg.ball), 0)
		if testing.expect_value(t, len(leg.heel), 1) {
			testing.expect_value(t, leg.heel[0].first, 0)
			testing.expect_value(t, leg.heel[0].last, clip.frames-1)
		}
	}
}

// A paw-only bend stays on that paw when the target has an extra hock.
// The extra segment must neither absorb that motion nor rotate its mirror.
@(test)
creature_retarget_keeps_paw_rotation_below_extra_hock :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	a := make_quadruped_skeleton({"front_thigh_L", "front_shin_L", "front_paw_L"}, {"front_thigh_R", "front_shin_R", "front_paw_R"}, {"hind_thigh_L", "hind_shin_L", "hind_paw_L"}, {"hind_thigh_R", "hind_shin_R", "hind_paw_R"}, nil)
	b := make_quadruped_skeleton({"FL_hip", "FL_shin", "FL_hock", "FL_paw"}, {"FR_hip", "FR_shin", "FR_hock", "FR_paw"}, {"BL_hip", "BL_shin", "BL_paw"}, {"BR_hip", "BR_shin", "BR_paw"}, nil)
	from := usecases.retarget_rig_mapped({skeleton = a}, domain.mapping_empty(), "", nil)
	onto := usecases.retarget_rig_mapped({skeleton = b}, domain.mapping_empty(), "", nil)
	n := len(a.bones)
	clip := domain.Clip{
		fps = 30, frames = 2, bone_count = n,
		translations = make([][3]f32, 2*n), rotations = make([]quaternion128, 2*n), scales = make([][3]f32, 2*n),
	}
	for i in 0 ..< 2*n {
		clip.translations[i], clip.rotations[i], clip.scales[i] = a.bones[i%n].rest.translation, 1, {1, 1, 1}
	}
	clip.rotations[n+domain.find_bone(a, "front_paw_L")] = quaternion(x = .6, y = 0, z = 0, w = .8)
	out, report := usecases.retarget_clip(from, onto, clip, {passes = {.Baseline}, baseline = domain.DEFAULT_BASELINE})
	testing.expect_value(t, report.baseline.limb_chains, 4)
	for bone, i in b.bones {
		q := conj(out.rotations[i])*out.rotations[len(b.bones)+i]
		expected := bone.name == "FL_paw" ? f32(.6) : f32(0)
		testing.expectf(t, abs(abs(q.x)-expected) < 1e-4, "Unexpected bend on %s: %v", bone.name, q)
	}
}

@(private = "file")
make_bird_skeleton :: proc(upright_neck: bool, bat_digits: bool, left_wing_names, right_wing_names, tail_names: []string) -> domain.Skeleton {
	nodes := make([dynamic]Creature_Test_Bone)
	append(&nodes, Creature_Test_Bone{"pelvis", -1, {0, 50, 0}})
	append(&nodes, Creature_Test_Bone{"chest", 0, {0, 54, 14}})
	if upright_neck {
		append(&nodes, Creature_Test_Bone{"neck_01", 1, {0, 74, 16}})
		append(&nodes, Creature_Test_Bone{"neck_02", 2, {0, 94, 18}})
		append(&nodes, Creature_Test_Bone{"head", 3, {0, 108, 26}})
	} else {
		append(&nodes, Creature_Test_Bone{"neck", 1, {0, 62, 24}})
		append(&nodes, Creature_Test_Bone{"head", 2, {0, 68, 34}})
	}
	for side in ([2]f32{1, -1}) {
		s := side > 0 ? "L" : "R"
		add_test_chain(&nodes, 0, {fmt.aprintf("thigh_%s", s), fmt.aprintf("calf_%s", s), fmt.aprintf("foot_%s", s)}, {{side * 8, 44, -2}, {side * 8, 22, -4}, {side * 8, 0, 2}})
	}
	wing_pts :: proc(side: f32, count: int) -> [][3]f32 {
		pts := make([][3]f32, count)
		for i in 0 ..< count {
			pts[i] = {side * (16 + f32(i) * 24), 56 + f32(i) * 3, 12}
		}
		return pts
	}
	add_test_chain(&nodes, 1, left_wing_names, wing_pts(1, len(left_wing_names)))
	l_hand := len(nodes) - 1
	add_test_chain(&nodes, 1, right_wing_names, wing_pts(-1, len(right_wing_names)))
	r_hand := len(nodes) - 1
	if bat_digits {
		for d in 0 ..< 3 {
			add_test_chain(&nodes, l_hand, {fmt.aprintf("WingDigit%d_01_L", d + 1), fmt.aprintf("WingDigit%d_02_L", d + 1)}, {{80, 64 + f32(d) * 3, 10 + f32(d) * 5}, {100, 66 + f32(d) * 4, 8 + f32(d) * 8}})
			add_test_chain(&nodes, r_hand, {fmt.aprintf("WingDigit%d_01_R", d + 1), fmt.aprintf("WingDigit%d_02_R", d + 1)}, {{-80, 64 + f32(d) * 3, 10 + f32(d) * 5}, {-100, 66 + f32(d) * 4, 8 + f32(d) * 8}})
		}
	}
	if len(tail_names) > 0 {
		tpts := make([][3]f32, len(tail_names))
		for i in 0 ..< len(tail_names) {
			tpts[i] = {0, 48 - f32(i) * 2, -16 - f32(i) * 14}
		}
		add_test_chain(&nodes, 0, tail_names, tpts)
	}
	return build_test_skeleton(nodes[:])
}

@(private = "file")
make_dragon_skeleton :: proc(quadruped_legs: bool, tail_count: int) -> domain.Skeleton {
	nodes := make([dynamic]Creature_Test_Bone)
	append(&nodes, Creature_Test_Bone{"pelvis", -1, {0, 80, -35}})
	append(&nodes, Creature_Test_Bone{"spine_01", 0, {0, 82, -10}})
	append(&nodes, Creature_Test_Bone{"chest", 1, {0, 85, 20}})
	append(&nodes, Creature_Test_Bone{"neck_01", 2, {0, 98, 40}})
	append(&nodes, Creature_Test_Bone{"head", 3, {0, 112, 58}})

	for side in ([2]f32{1, -1}) {
		s := side > 0 ? "L" : "R"
		add_test_chain(&nodes, 0, {fmt.aprintf("hind_thigh_%s", s), fmt.aprintf("hind_shin_%s", s), fmt.aprintf("hind_foot_%s", s)}, {{side * 18, 72, -35}, {side * 18, 36, -38}, {side * 18, 0, -28}})
		if quadruped_legs {
			add_test_chain(&nodes, 2, {fmt.aprintf("front_thigh_%s", s), fmt.aprintf("front_shin_%s", s), fmt.aprintf("front_foot_%s", s)}, {{side * 18, 74, 22}, {side * 18, 36, 22}, {side * 18, 0, 30}})
		}
		add_test_chain(&nodes, 2, {fmt.aprintf("wing_shoulder_%s", s), fmt.aprintf("wing_elbow_%s", s), fmt.aprintf("wing_tip_%s", s)}, {{side * 16, 94, 18}, {side * 55, 128, 12}, {side * 105, 145, 0}})
	}
	if tail_count > 0 {
		names := make([]string, tail_count)
		tpts := make([][3]f32, tail_count)
		for i in 0 ..< tail_count {
			names[i] = fmt.aprintf("tail_%02d", i + 1)
			tpts[i] = {0, 78 - f32(i) * 4, -50 - f32(i) * 16}
		}
		add_test_chain(&nodes, 0, names, tpts)
	}
	return build_test_skeleton(nodes[:])
}

@(private = "file")
make_arthropod_skeleton :: proc(pair_count: int, with_wings, with_antennae, asymmetric_legs: bool) -> domain.Skeleton {
	nodes := make([dynamic]Creature_Test_Bone)
	append(&nodes, Creature_Test_Bone{"root", -1, {0, 28, 0}})
	append(&nodes, Creature_Test_Bone{"thorax", 0, {0, 28, 8}})
	append(&nodes, Creature_Test_Bone{"head", 1, {0, 28, 22}})
	add_test_chain(&nodes, 0, {"abdomen", "abdomen_end"}, {{0, 30, -14}, {0, 30, -34}})

	for p in 0 ..< pair_count {
		z := 16 - f32(p) * 10
		for side in ([2]f32{1, -1}) {
			s := side > 0 ? "L" : "R"
			if asymmetric_legs && side > 0 && p == 0 {
				add_test_chain(&nodes, 1, {fmt.aprintf("leg_%02d_%s", p + 1, s), fmt.aprintf("leg_%02d_knee_%s", p + 1, s)}, {{side * 10, 28, z}, {side * 24, 0, z}})
			} else {
				add_test_chain(&nodes, 1, {
					fmt.aprintf("leg_%02d_coxa_%s", p + 1, s),
					fmt.aprintf("leg_%02d_knee_%s", p + 1, s),
					fmt.aprintf("leg_%02d_tibia_%s", p + 1, s),
					fmt.aprintf("leg_%02d_tarsus_%s", p + 1, s),
				}, {{side * 8, 28, z}, {side * 18, 34, z}, {side * 24, 16, z}, {side * 28, 0, z}})
			}
		}
	}
	if with_antennae {
		for side in ([2]f32{1, -1}) {
			s := side > 0 ? "L" : "R"
			add_test_chain(&nodes, 2, {fmt.aprintf("antenna_%s", s), fmt.aprintf("antenna_tip_%s", s)}, {{side * 4, 34, 28}, {side * 10, 44, 38}})
		}
	}
	if with_wings {
		for side in ([2]f32{1, -1}) {
			s := side > 0 ? "L" : "R"
			add_test_chain(&nodes, 1, {fmt.aprintf("wing_%s", s), fmt.aprintf("wing_tip_%s", s)}, {{side * 8, 34, 6}, {side * 30, 42, -10}})
		}
	}
	return build_test_skeleton(nodes[:])
}

@(private = "file")
make_snake_skeleton :: proc(count: int) -> domain.Skeleton {
	nodes := make([dynamic]Creature_Test_Bone)
	append(&nodes, Creature_Test_Bone{"head", -1, {0, 8, 40}})
	if count <= 2 {
		append(&nodes, Creature_Test_Bone{"tail", 0, {0, 8, -20}})
		return build_test_skeleton(nodes[:])
	}
	for i in 1 ..< count {
		name := i >= count - 2 ? fmt.aprintf("tail_%02d", i - (count - 3)) : fmt.aprintf("spine_%02d", i)
		append(&nodes, Creature_Test_Bone{name, i - 1, {0, 8, 40 - f32(i) * 14}})
	}
	return build_test_skeleton(nodes[:])
}

@(private = "file")
make_generic_branch_skeleton :: proc(branch_pairs: int) -> domain.Skeleton {
	nodes := make([dynamic]Creature_Test_Bone)
	append(&nodes, Creature_Test_Bone{"root", -1, {0, 40, 0}})
	append(&nodes, Creature_Test_Bone{"trunk_mid", 0, {0, 50, 0}})
	for p in 0 ..< branch_pairs {
		z := 12 - f32(p) * 16
		tags := [4]string{"a", "b", "c", "d"}
		for side in ([2]f32{1, -1}) {
			s := side > 0 ? "L" : "R"
			tag := tags[p]
			add_test_chain(&nodes, 1, {fmt.aprintf("branch_%s_0_%s", tag, s), fmt.aprintf("branch_%s_1_%s", tag, s), fmt.aprintf("branch_%s_2_%s", tag, s)}, {
				{side * 12, 50, z},
				{side * 28, 52, z},
				{side * 44, 48, z},
			})
		}
	}
	return build_test_skeleton(nodes[:])
}

@(private = "file")
make_winged_humanoid_skeleton :: proc(with_wings: bool, wing_prefix := "Wing") -> domain.Skeleton {
	nodes := make([dynamic]Creature_Test_Bone)
	append(&nodes, Creature_Test_Bone{"Hips", -1, {0, 100, 0}})
	append(&nodes, Creature_Test_Bone{"Spine", 0, {0, 112, 0}})
	append(&nodes, Creature_Test_Bone{"Chest", 1, {0, 130, 0}})
	append(&nodes, Creature_Test_Bone{"Neck", 2, {0, 146, 0}})
	append(&nodes, Creature_Test_Bone{"Head", 3, {0, 158, 0}})
	for side in ([2]f32{1, -1}) {
		s := side > 0 ? "L" : "R"
		add_test_chain(&nodes, 2, {fmt.aprintf("UpperArm_%s", s), fmt.aprintf("LowerArm_%s", s), fmt.aprintf("Hand_%s", s)}, {{side * 16, 140, 0}, {side * 40, 120, 0}, {side * 60, 100, 0}})
		add_test_chain(&nodes, 0, {fmt.aprintf("Thigh_%s", s), fmt.aprintf("Calf_%s", s), fmt.aprintf("Foot_%s", s)}, {{side * 10, 95, 0}, {side * 10, 50, 0}, {side * 10, 0, 8}})
		if with_wings {
			add_test_chain(&nodes, 2, {fmt.aprintf("%sRoot_%s", wing_prefix, s), fmt.aprintf("%sMid_%s", wing_prefix, s), fmt.aprintf("%sTip_%s", wing_prefix, s)}, {{side * 12, 136, -10}, {side * 46, 152, -22}, {side * 84, 166, -30}})
		}
	}
	return build_test_skeleton(nodes[:])
}

@(test)
creature_profiles_classify_all_eight_kinds_and_preserve_slots :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	empty := domain.mapping_empty()

	// 1. Quadruped (generated + external FL/FR/BL/BR naming)
	quad := make_quadruped_skeleton({"front_thigh_L", "front_shin_L", "front_paw_L"}, {"front_thigh_R", "front_shin_R", "front_paw_R"}, {"hind_thigh_L", "hind_shin_L", "hind_paw_L"}, {"hind_thigh_R", "hind_shin_R", "hind_paw_R"}, {"tail_01", "tail_02", "tail_tip"})
	qp := domain.build_profile(quad, empty)
	testing.expect_value(t, qp.kind, domain.Rig_Kind.Quadruped)
	testing.expect_value(t, qp.creature, domain.Creature_Kind.Quadruped)
	testing.expect_value(t, domain.retarget_creature_kind(quad, qp), domain.Creature_Kind.Quadruped)
	testing.expect_value(t, count_roles(qp, .Leg), 4)
	testing.expect_value(t, count_roles(qp, .Tail), 1)
	testing.expect(t, has_role_slot(qp, .Leg, "front-left"), "quad front-left")
	testing.expect(t, has_role_slot(qp, .Leg, "front-right"), "quad front-right")
	testing.expect(t, has_role_slot(qp, .Leg, "back-left"), "quad back-left")
	testing.expect(t, has_role_slot(qp, .Leg, "back-right"), "quad back-right")
	testing.expect(t, has_role_slot(qp, .Tail, "tail"), "quad tail")

	// 2. Winged humanoid (preset-mapped and unmapped)
	presets := usecases.retarget_presets(adapters.os_services())
	winged_human := make_winged_humanoid_skeleton(true, "Pinion")
	wh_map, _ := domain.detect_mapping(winged_human, presets)
	whp := domain.build_profile(winged_human, wh_map)
	testing.expect_value(t, whp.kind, domain.Rig_Kind.Humanoid)
	testing.expect_value(t, whp.creature, domain.Creature_Kind.Winged_Humanoid)
	testing.expect_value(t, count_roles(whp, .Wing), 2)
	testing.expect_value(t, count_roles(whp, .Arm), 2)
	testing.expect_value(t, count_roles(whp, .Leg), 2)
	testing.expect(t, has_role_slot(whp, .Wing, "left"), "winged humanoid left wing")
	testing.expect(t, has_role_slot(whp, .Wing, "right"), "winged humanoid right wing")

	// 3. Bird (including upright-neck flamingo) & Bat (with wing digits)
	bird := make_bird_skeleton(true, false, {"wing_upper_L", "wing_fore_L", "wing_tip_L"}, {"wing_upper_R", "wing_fore_R", "wing_tip_R"}, {"tail_01", "tail_02"})
	bp := domain.build_profile(bird, empty)
	testing.expect_value(t, bp.kind, domain.Rig_Kind.Other)
	testing.expect_value(t, bp.creature, domain.Creature_Kind.Bird)
	testing.expect_value(t, count_roles(bp, .Leg), 2)
	testing.expect_value(t, count_roles(bp, .Wing), 2)
	testing.expect_value(t, count_roles(bp, .Arm), 0)

	bat := make_bird_skeleton(false, true, {"WingShoulder_L", "WingElbow_L", "WingHand_L"}, {"WingShoulder_R", "WingElbow_R", "WingHand_R"}, nil)
	batp := domain.build_profile(bat, empty)
	testing.expect_value(t, batp.kind, domain.Rig_Kind.Other)
	testing.expect_value(t, batp.creature, domain.Creature_Kind.Bird)
	testing.expect_value(t, count_roles(batp, .Wing), 2)

	// 4. Dragon (4-leg winged & 2-leg wyvern)
	dragon := make_dragon_skeleton(true, 4)
	dp := domain.build_profile(dragon, empty)
	testing.expect_value(t, dp.kind, domain.Rig_Kind.Quadruped)
	testing.expect_value(t, dp.creature, domain.Creature_Kind.Dragon)
	testing.expect_value(t, count_roles(dp, .Leg), 4)
	testing.expect_value(t, count_roles(dp, .Wing), 2)

	wyvern := make_dragon_skeleton(false, 6)
	wp := domain.build_profile(wyvern, empty)
	testing.expect_value(t, wp.kind, domain.Rig_Kind.Other)
	testing.expect_value(t, wp.creature, domain.Creature_Kind.Dragon)
	testing.expect_value(t, count_roles(wp, .Leg), 2)
	testing.expect_value(t, count_roles(wp, .Wing), 2)

	// 5. Spider (8 legs + abdomen_end)
	spider := make_arthropod_skeleton(4, false, false, false)
	sp := domain.build_profile(spider, empty)
	testing.expect_value(t, sp.kind, domain.Rig_Kind.Multiped)
	testing.expect_value(t, sp.creature, domain.Creature_Kind.Spider)
	testing.expect_value(t, count_roles(sp, .Leg), 8)
	testing.expect_value(t, count_roles(sp, .Tail), 1)
	testing.expect(t, has_role_slot(sp, .Leg, "leg-1-left"), "spider leg-1-left")
	testing.expect(t, has_role_slot(sp, .Leg, "leg-4-right"), "spider leg-4-right")

	// 6. Insect (6 legs + antennae + wings)
	insect := make_arthropod_skeleton(3, true, true, false)
	ip := domain.build_profile(insect, empty)
	testing.expect_value(t, ip.kind, domain.Rig_Kind.Multiped)
	testing.expect_value(t, ip.creature, domain.Creature_Kind.Insect)
	testing.expect_value(t, count_roles(ip, .Leg), 6)
	testing.expect_value(t, count_roles(ip, .Antenna), 2)
	testing.expect_value(t, count_roles(ip, .Wing), 2)
	testing.expect(t, has_role_slot(ip, .Leg, "leg-3-left"), "insect leg-3-left")

	// 7. Snake (2-bone and 10-bone)
	snake2 := make_snake_skeleton(2)
	s2p := domain.build_profile(snake2, empty)
	testing.expect_value(t, s2p.kind, domain.Rig_Kind.Other)
	testing.expect_value(t, s2p.creature, domain.Creature_Kind.Snake)

	snake10 := make_snake_skeleton(10)
	s10p := domain.build_profile(snake10, empty)
	testing.expect_value(t, s10p.kind, domain.Rig_Kind.Other)
	testing.expect_value(t, s10p.creature, domain.Creature_Kind.Snake)

	// 8. Generic arbitrary branching rig
	gen := make_generic_branch_skeleton(2)
	gp := domain.build_profile(gen, empty)
	testing.expect_value(t, gp.kind, domain.Rig_Kind.Other)
	testing.expect_value(t, gp.creature, domain.Creature_Kind.Generic)
	testing.expect(t, has_role_slot(gp, .Other, "front-left"), "generic branch front-left")
	testing.expect(t, has_role_slot(gp, .Other, "back-right"), "generic branch back-right")
}

@(test)
creature_paired_limbs_survive_asymmetric_chain_lengths :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	empty := domain.mapping_empty()

	// Quadruped with 2-bone FL vs 4-bone FR and 3-bone BL vs 5-bone BR.
	quad := make_quadruped_skeleton(
		{"FL_hip", "FL_paw"},
		{"FR_scapula", "FR_humerus", "FR_radius", "FR_paw"},
		{"BL_thigh", "BL_shin", "BL_paw"},
		{"BR_hip", "BR_femur", "BR_tibia", "BR_metatarsal", "BR_paw"},
		{"tail_01", "tail_end"},
	)
	qp := domain.build_profile(quad, empty)
	testing.expect_value(t, qp.kind, domain.Rig_Kind.Quadruped)
	testing.expect_value(t, qp.creature, domain.Creature_Kind.Quadruped)
	testing.expect_value(t, count_roles(qp, .Leg), 4)
	testing.expect(t, has_role_slot(qp, .Leg, "front-left"), "asymmetric FL")
	testing.expect(t, has_role_slot(qp, .Leg, "front-right"), "asymmetric FR")
	testing.expect(t, has_role_slot(qp, .Leg, "back-left"), "asymmetric BL")
	testing.expect(t, has_role_slot(qp, .Leg, "back-right"), "asymmetric BR")

	// Bird with 2-bone left wing vs 4-bone right wing.
	bird := make_bird_skeleton(false, false, {"lWing", "lWingTip"}, {"rWing_shoulder", "rWing_elbow", "rWing_wrist", "rWing_pinion"}, nil)
	bp := domain.build_profile(bird, empty)
	testing.expect_value(t, bp.creature, domain.Creature_Kind.Bird)
	testing.expect_value(t, count_roles(bp, .Wing), 2)
	testing.expect(t, has_role_slot(bp, .Wing, "left"), "asymmetric wing left")
	testing.expect(t, has_role_slot(bp, .Wing, "right"), "asymmetric wing right")

	// Spider with 2-bone leg_01_L vs 4-bone leg_01_R.
	spider := make_arthropod_skeleton(4, false, false, true)
	sp := domain.build_profile(spider, empty)
	testing.expect_value(t, sp.kind, domain.Rig_Kind.Multiped)
	testing.expect_value(t, sp.creature, domain.Creature_Kind.Spider)
	testing.expect_value(t, count_roles(sp, .Leg), 8)
	testing.expect(t, has_role_slot(sp, .Leg, "leg-1-left"), "asymmetric spider leg-1-left")
	testing.expect(t, has_role_slot(sp, .Leg, "leg-1-right"), "asymmetric spider leg-1-right")
}

@(test)
creature_external_naming_families_and_edge_cases :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	empty := domain.mapping_empty()

	// Test 400+ meaningful bone-name variants across quadruped legs, bird/bat wings,
	// arthropod legs/antennae, tails, and guard tokens (hair/face/helpers).
	prefixes := [?]string{"", "DEF-", "mixamorig:", "Bip01_", "J_Bip_", "rig_"}
	leg_roots := [?]string{
		"thigh", "femur", "calf", "shin", "tibia", "fibula", "foot", "paw", "hoof",
		"claw", "talon", "stifle", "hock", "cannon", "fetlock", "pastern", "coxa",
		"trochanter", "patella", "tarsus", "metatarsal", "leg", "hindleg", "backleg",
		"foreleg", "frontleg", "rearleg", "front_arm", "front_clavicle", "front_humerus",
		"hip", "bein", "jambe", "pata", "ashi", "knee",
	}
	wing_roots := [?]string{
		"wing", "wing_shoulder", "wing_elbow", "wing_wrist", "wing_hand", "wing_thumb",
		"wing_index", "wing_digit", "pinion", "alula", "patagium", "elytra", "elytron",
		"feather", "wingtip", "fluegel", "flugel", "aile", "ala", "tsubasa", "hane",
	}
	antenna_roots := [?]string{"antenna", "antennae", "feeler", "antenne", "fuhler", "shokaku"}
	guard_roots := [?]string{"hair", "ponytail", "bangs", "earring", "eyeball", "eyebrow", "cheek", "jaw", "horn", "antler", "ear", "haori"}

	tested := 0
	for pfx in prefixes {
		for root in leg_roots {
			lname := fmt.aprintf("%s%s_L", pfx, root)
			rname := fmt.aprintf("%s%s_R", pfx, root)
			quad := make_quadruped_skeleton(
				{lname, fmt.aprintf("%s_paw_L", lname)},
				{rname, fmt.aprintf("%s_paw_R", rname)},
				{fmt.aprintf("%sback_leg_L", pfx), fmt.aprintf("%sback_paw_L", pfx)},
				{fmt.aprintf("%sback_leg_R", pfx), fmt.aprintf("%sback_paw_R", pfx)},
				nil,
			)
			qp := domain.build_profile(quad, empty)
			testing.expectf(t, count_roles(qp, .Leg) == 4, "leg variant %s/%s got %d legs", lname, rname, count_roles(qp, .Leg))
			tested += 2
		}
		for root in wing_roots {
			lname := fmt.aprintf("%s%s_L", pfx, root)
			rname := fmt.aprintf("%s%s_R", pfx, root)
			bird := make_bird_skeleton(false, false, {lname, fmt.aprintf("%s_tip", lname)}, {rname, fmt.aprintf("%s_tip", rname)}, nil)
			bp := domain.build_profile(bird, empty)
			testing.expectf(t, count_roles(bp, .Wing) == 2 && bp.creature == .Bird, "wing variant %s/%s got wings=%d kind=%v", lname, rname, count_roles(bp, .Wing), bp.creature)
			tested += 2
		}
		for root in antenna_roots {
			lname := fmt.aprintf("%s%s_L", pfx, root)
			rname := fmt.aprintf("%s%s_R", pfx, root)
			nodes := make([dynamic]Creature_Test_Bone)
			append(&nodes, Creature_Test_Bone{"root", -1, {0, 30, 0}})
			append(&nodes, Creature_Test_Bone{"thorax", 0, {0, 30, 10}})
			append(&nodes, Creature_Test_Bone{"head", 1, {0, 32, 22}})
			add_test_chain(&nodes, 2, {lname, fmt.aprintf("%s_tip", lname)}, {{4, 38, 28}, {8, 46, 36}})
			add_test_chain(&nodes, 2, {rname, fmt.aprintf("%s_tip", rname)}, {{-4, 38, 28}, {-8, 46, 36}})
			for p in 0 ..< 3 {
				z := 16 - f32(p) * 10
				for side in ([2]f32{1, -1}) {
					s := side > 0 ? "L" : "R"
					add_test_chain(&nodes, 1, {fmt.aprintf("leg_%d_coxa_%s", p + 1, s), fmt.aprintf("leg_%d_tarsus_%s", p + 1, s)}, {{side * 10, 28, z}, {side * 22, 0, z}})
				}
			}
			skel := build_test_skeleton(nodes[:])
			ip := domain.build_profile(skel, empty)
			testing.expectf(t, count_roles(ip, .Antenna) == 2 && ip.creature == .Insect, "antenna variant %s/%s got ant=%d kind=%v", lname, rname, count_roles(ip, .Antenna), ip.creature)
			tested += 2
		}
		for root in guard_roots {
			lname := fmt.aprintf("%s%s_L", pfx, root)
			rname := fmt.aprintf("%s%s_R", pfx, root)
			nodes := make([dynamic]Creature_Test_Bone)
			append(&nodes, Creature_Test_Bone{"Hips", -1, {0, 100, 0}})
			append(&nodes, Creature_Test_Bone{"Spine", 0, {0, 120, 0}})
			append(&nodes, Creature_Test_Bone{"Head", 1, {0, 155, 0}})
			add_test_chain(&nodes, 2, {lname, fmt.aprintf("%s_end", lname)}, {{6, 155, 6}, {10, 150, 10}})
			add_test_chain(&nodes, 2, {rname, fmt.aprintf("%s_end", rname)}, {{-6, 155, 6}, {-10, 150, 10}})
			for side in ([2]f32{1, -1}) {
				s := side > 0 ? "L" : "R"
				add_test_chain(&nodes, 0, {fmt.aprintf("Thigh_%s", s), fmt.aprintf("Calf_%s", s), fmt.aprintf("Foot_%s", s)}, {{side * 10, 95, 0}, {side * 10, 50, 0}, {side * 10, 0, 8}})
				add_test_chain(&nodes, 1, {fmt.aprintf("UpperArm_%s", s), fmt.aprintf("ForeArm_%s", s), fmt.aprintf("Hand_%s", s)}, {{side * 16, 140, 0}, {side * 38, 120, 0}, {side * 56, 100, 0}})
			}
			skel := build_test_skeleton(nodes[:])
			hp := domain.build_profile(skel, empty)
			testing.expectf(t, count_roles(hp, .Leg) == 2 && count_roles(hp, .Wing) == 0 && hp.creature == .None, "guard %s/%s misclassified: legs=%d wings=%d kind=%v", lname, rname, count_roles(hp, .Leg), count_roles(hp, .Wing), hp.creature)
			tested += 2
		}
	}
	testing.expectf(t, tested >= 400, "expected >= 400 bone variants tested, got %d", tested)

	testing.expect_value(t, domain.creature_bone_key("IK_Foot_L"), "")
	testing.expect_value(t, domain.creature_bone_key("HeadTop_End"), "")
	testing.expect(t, domain.creature_bone_key("FL_thigh") != "", "FL_thigh canonical key")
	testing.expect(t, domain.creature_bone_key("wing_tip_L") != "", "wing_tip_L canonical key")

	// Dragonfly with 6 legs and wings must stay .Insect, not .Dragon.
	dragonfly_nodes := make([dynamic]Creature_Test_Bone)
	append(&dragonfly_nodes, Creature_Test_Bone{"dragonfly_root", -1, {0, 30, 0}})
	append(&dragonfly_nodes, Creature_Test_Bone{"dragonfly_thorax", 0, {0, 30, 10}})
	append(&dragonfly_nodes, Creature_Test_Bone{"dragonfly_head", 1, {0, 30, 22}})
	add_test_chain(&dragonfly_nodes, 0, {"dragonfly_abdomen", "dragonfly_abdomen_end"}, {{0, 30, -18}, {0, 30, -45}})
	for p in 0 ..< 3 {
		z := 14 - f32(p) * 8
		for side in ([2]f32{1, -1}) {
			s := side > 0 ? "L" : "R"
			add_test_chain(&dragonfly_nodes, 1, {fmt.aprintf("dragonfly_leg%d_%s", p + 1, s), fmt.aprintf("dragonfly_foot%d_%s", p + 1, s)}, {{side * 8, 28, z}, {side * 18, 0, z}})
		}
	}
	for side in ([2]f32{1, -1}) {
		s := side > 0 ? "L" : "R"
		add_test_chain(&dragonfly_nodes, 1, {fmt.aprintf("dragonfly_wing_%s", s), fmt.aprintf("dragonfly_wingtip_%s", s)}, {{side * 10, 34, 8}, {side * 42, 40, 0}})
	}
	dfp := domain.build_profile(build_test_skeleton(dragonfly_nodes[:]), empty)
	testing.expect_value(t, dfp.creature, domain.Creature_Kind.Insect)
}

@(test)
humanoid_presets_and_non_creature_guards :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	presets := usecases.retarget_presets(adapters.os_services())
	human := make_winged_humanoid_skeleton(false)
	hm, _ := domain.detect_mapping(human, presets)
	hp := domain.build_profile(human, hm)
	testing.expect_value(t, hp.kind, domain.Rig_Kind.Humanoid)
	testing.expect_value(t, hp.creature, domain.Creature_Kind.None)

	// Empty skeleton -> .None
	empty_skel: domain.Skeleton
	ep := domain.build_profile(empty_skel, domain.mapping_empty())
	testing.expect_value(t, ep.creature, domain.Creature_Kind.None)

	// Abstract 2-bone and 4-bone generic node chains -> .None
	abstract2 := build_test_skeleton({{"bone0", -1, {0, 0, 0}}, {"bone1", 0, {0, 10, 0}}})
	a2p := domain.build_profile(abstract2, domain.mapping_empty())
	testing.expect_value(t, a2p.creature, domain.Creature_Kind.None)

	abstract4 := build_test_skeleton({{"bone0", -1, {0, 0, 0}}, {"bone1", 0, {0, 10, 0}}, {"bone2", 1, {0, 20, 0}}, {"bone3", 2, {0, 30, 0}}})
	a4p := domain.build_profile(abstract4, domain.mapping_empty())
	testing.expect_value(t, a4p.creature, domain.Creature_Kind.None)

	// Facial-only rig -> .None
	face := build_test_skeleton({
		{"head", -1, {0, 150, 0}},
		{"jaw", 0, {0, 142, 8}},
		{"eyeball_L", 0, {4, 156, 10}},
		{"eyeball_R", 0, {-4, 156, 10}},
		{"ear_L", 0, {8, 154, 0}},
		{"ear_R", 0, {-8, 154, 0}},
	})
	fp := domain.build_profile(face, domain.mapping_empty())
	testing.expect_value(t, fp.creature, domain.Creature_Kind.None)
}

@(test)
creature_compatibility_and_mismatch_safety :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	empty := domain.mapping_empty()
	presets := usecases.retarget_presets(adapters.os_services())

	human := make_winged_humanoid_skeleton(false)
	hm, _ := domain.detect_mapping(human, presets)
	hp := domain.build_profile(human, hm)

	winged := make_winged_humanoid_skeleton(true, "Wing")
	wm, _ := domain.detect_mapping(winged, presets)
	wp := domain.build_profile(winged, wm)

	quad_sym := domain.build_profile(make_quadruped_skeleton({"front_thigh_L", "front_shin_L", "front_paw_L"}, {"front_thigh_R", "front_shin_R", "front_paw_R"}, {"hind_thigh_L", "hind_shin_L", "hind_paw_L"}, {"hind_thigh_R", "hind_shin_R", "hind_paw_R"}, nil), empty)
	quad_asym := domain.build_profile(make_quadruped_skeleton({"FL_hip", "FL_paw"}, {"FR_scapula", "FR_humerus", "FR_radius", "FR_paw"}, {"BL_thigh", "BL_shin", "BL_paw"}, {"BR_hip", "BR_femur", "BR_tibia", "BR_paw"}, nil), empty)
	dragon := domain.build_profile(make_dragon_skeleton(true, 4), empty)
	bird := domain.build_profile(make_bird_skeleton(false, false, {"wing_upper_L", "wing_tip_L"}, {"wing_upper_R", "wing_tip_R"}, nil), empty)
	spider := domain.build_profile(make_arthropod_skeleton(4, false, false, false), empty)
	insect := domain.build_profile(make_arthropod_skeleton(3, false, true, false), empty)
	snake_tail := domain.build_profile(make_snake_skeleton(6), empty)
	snake_plain := domain.build_profile(build_test_skeleton({{"head", -1, {0, 8, 40}}, {"spine_01", 0, {0, 8, 25}}, {"spine_02", 1, {0, 8, 10}}, {"spine_03", 2, {0, 8, -5}}}), empty)
	gen4 := domain.build_profile(make_generic_branch_skeleton(2), empty)
	gen6 := domain.build_profile(make_generic_branch_skeleton(3), empty)

	testing.expect_value(t, domain.compatibility(wp, hp, wm, hm).verdict, domain.Verdict.Compatible_With_Losses)
	testing.expect_value(t, domain.compatibility(quad_asym, quad_sym, empty, empty).verdict, domain.Verdict.Compatible)
	testing.expect_value(t, domain.compatibility(dragon, quad_sym, empty, empty).verdict, domain.Verdict.Compatible_With_Losses)
	testing.expect_value(t, domain.compatibility(quad_sym, hp, empty, hm).verdict, domain.Verdict.Incompatible)
	testing.expect_value(t, domain.compatibility(spider, insect, empty, empty).verdict, domain.Verdict.Incompatible)
	testing.expect_value(t, domain.compatibility(snake_tail, gen4, empty, empty).verdict, domain.Verdict.Incompatible)
	testing.expect_value(t, domain.compatibility(snake_tail, snake_plain, empty, empty).verdict, domain.Verdict.Compatible_With_Losses)
	testing.expect_value(t, domain.compatibility(snake_plain, snake_plain, empty, empty).verdict, domain.Verdict.Compatible)
	testing.expect_value(t, domain.compatibility(gen4, gen4, empty, empty).verdict, domain.Verdict.Compatible)
	testing.expect_value(t, domain.compatibility(gen6, gen4, empty, empty).verdict, domain.Verdict.Compatible_With_Losses)
	testing.expect_value(t, domain.compatibility(gen4, bird, empty, empty).verdict, domain.Verdict.Incompatible)
}
