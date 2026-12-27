package tests

import "core:math/linalg"
import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/formats/vmdl"
import "../src/presenters"
import "../src/usecases"

// A model with a ragdoll's shape and no joint list.
@(private = "file")
SWAY_MODEL :: `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->
{
	rootNode = 
	{
		_class = "RootNode"
		children = 
		[
			{
				_class = "PhysicsShapeList"
				children = 
				[
					{
						_class = "PhysicsShapeSphere"
						parent_bone = "pelvis"
						surface_prop = "default"
						radius = 3.0
						center = [ 0.0, 0.0, 0.0 ]
					},
				]
			},
		]
		model_archetype = ""
	}
}
`

@(private = "file")
RAGDOLL_SHAPE :: `					{
						_class = "PhysicsShapeSphere"
						parent_bone = "pelvis"
						surface_prop = "default"
						radius = 3.0
						center = [ 0.0, 0.0, 0.0 ]
					},`

// pelvis > spine > head, a three-bone tail on the pelvis and a two-bone
// strand of hair on the head, a unit apart.
@(private = "file")
sway_skeleton :: proc() -> domain.Skeleton {
	at :: proc(x, y, z: f32) -> domain.Transform {
		return {translation = {x, y, z}, rotation = 1, scale = {1, 1, 1}}
	}
	bones := make([]domain.Bone, 8, context.temp_allocator)
	bones[0] = {name = "pelvis", parent = -1, rest = at(0, 0, 40)}
	bones[1] = {name = "spine", parent = 0, rest = at(0, 0, 10)}
	bones[2] = {name = "head", parent = 1, rest = at(0, 0, 20)}
	bones[3] = {name = "tail_0", parent = 0, rest = at(-4, 0, 0)}
	bones[4] = {name = "tail_1", parent = 3, rest = at(-6, 0, 0)}
	bones[5] = {name = "tail_2", parent = 4, rest = at(-6, 0, 0)}
	bones[6] = {name = "hair_0", parent = 2, rest = at(-3, 0, 4)}
	bones[7] = {name = "hair_1", parent = 6, rest = at(-3, 0, -2)}
	return {bones = bones}
}

@(private = "file")
sway_test_chains :: proc(skeleton: domain.Skeleton) -> [dynamic]domain.Sway_Chain {
	chains := make([dynamic]domain.Sway_Chain, context.temp_allocator)
	for preset, bone in ([?]domain.Sway_Preset{3 = .Tail, 6 = .Hair}) {
		if preset == .Off {
			continue
		}
		chain, ok := domain.sway_chain_from(skeleton, chains[:], bone, context.temp_allocator)
		if ok {
			domain.sway_set_preset(&chain, preset, 70)
			append(&chains, chain)
		}
	}
	return chains
}

@(test)
sway_nodes_hang_from_the_nearest_body :: proc(t: ^testing.T) {
	skeleton := sway_skeleton()
	chains := sway_test_chains(skeleton)
	testing.expect_value(t, len(chains), 2)
	testing.expect_value(t, len(chains[0].bones), 3)
	sway := domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator)
	testing.expect_value(t, len(sway.groups), 2)
	// The tail hangs from the ragdoll's pelvis; the hair's head has no body,
	// so it gets one of the tool's own, welded stiff to the pelvis.
	tail := sway.groups[0]
	testing.expect_value(t, tail.name, "tail_0")
	testing.expect_value(t, len(tail.shapes), 3)
	testing.expect_value(t, tail.joints[0].parent, "pelvis")
	testing.expect_value(t, tail.joints[1].parent, "tail_0")
	testing.expect(t, tail.joints[0].soft)
	// Softer towards the end.
	testing.expect(t, tail.joints[2].angular_frequency < tail.joints[0].angular_frequency)
	testing.expect_value(t, len(sway.anchors), 1)
	testing.expect_value(t, sway.anchors[0].bone, "head")
	testing.expect_value(t, sway.groups[1].joints[0].parent, "head")
	testing.expect_value(t, len(sway.anchor_joints), 1)
	testing.expect_value(t, sway.anchor_joints[0].parent, "pelvis")
	testing.expect_value(t, sway.anchor_joints[0].child, "head")
	testing.expect_value(t, sway.anchor_joints[0].angular_frequency, vmdl.SWAY_STIFF_FREQUENCY)
}

@(test)
sway_one_bone_switched_off_is_bridged :: proc(t: ^testing.T) {
	skeleton := sway_skeleton()
	chains := sway_test_chains(skeleton)
	at := domain.sway_isolate(&chains, skeleton, 0, 1)
	testing.expect_value(t, at, 1)
	testing.expect_value(t, len(chains), 4)
	testing.expect_value(t, chains[at].name, "tail_1")
	domain.sway_set_preset(&chains[at], .Off, 70)
	sway := domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator)
	swayed := make(map[string]string, context.temp_allocator)
	for g in sway.groups {
		for j in g.joints {
			swayed[j.child] = j.parent
		}
	}
	testing.expect(t, "tail_1" not_in swayed, "the bone switched off has no soft joint")
	// The stiff bone is welded to the part before it, and the end of the
	// tail hangs from it.
	testing.expect_value(t, swayed["tail_2"], "tail_1")
	testing.expect_value(t, swayed["tail_0"], "pelvis")
	held := ""
	for j in sway.anchor_joints {
		if j.child == "tail_1" {
			held = j.parent
			testing.expect_value(t, j.angular_frequency, vmdl.SWAY_STIFF_FREQUENCY)
		}
	}
	testing.expect_value(t, held, "tail_0")

	// Read back onto freshly found chains: the same three parts.
	fresh := sway_test_chains(skeleton)
	domain.sway_apply_existing(&fresh, sway, skeleton, 70, 1, context.temp_allocator)
	on, off := 0, 0
	for c in fresh {
		if strings.has_prefix(c.name, "tail") {
			testing.expect_value(t, len(c.bones), 1)
			on += int(c.settings.on)
			off += int(!c.settings.on)
		}
	}
	testing.expect_value(t, on, 2)
	testing.expect_value(t, off, 1)
}

@(test)
sway_name_and_colour_survive_the_model :: proc(t: ^testing.T) {
	skeleton := sway_skeleton()
	chains := sway_test_chains(skeleton)
	chains[0].label = "Big tail"
	chains[0].tint, chains[0].tinted = {0xE0, 0x94, 0x3A}, true
	chains[0].settings.stiffness, chains[0].settings.damping, chains[0].custom = 4.5, 0.7, true
	sway := domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator)
	testing.expect_value(t, sway.groups[0].name, "Big tail [#E0943A]")

	text, error := vmdl.splice_sway(SWAY_MODEL, sway, context.temp_allocator)
	testing.expect_value(t, error, "")
	testing.expect(t, strings.contains(text, RAGDOLL_SHAPE), "the ragdoll's shape stays byte for byte")
	testing.expect(t, strings.contains(text, `_class = "PhysicsJointList"`), "the missing joint list is added")
	testing.expect_value(t, strings.count(text, `name = "Loose_bones"`), 2)

	read, read_error := vmdl.read_sway(text, context.temp_allocator)
	testing.expect_value(t, read_error, "")
	testing.expect_value(t, len(read.groups), 2)
	testing.expect_value(t, len(read.anchors), 1)
	fresh := sway_test_chains(skeleton)
	domain.sway_apply_existing(&fresh, read, skeleton, 70, 1, context.temp_allocator)
	tail := fresh[0]
	testing.expect_value(t, tail.label, "Big tail")
	testing.expect(t, tail.tinted)
	testing.expect_value(t, tail.tint, [3]u8{0xE0, 0x94, 0x3A})
	testing.expect(t, abs(tail.settings.stiffness - 4.5) < 0.02 && abs(tail.settings.damping - 0.7) < 0.02, "the settings come back")
	testing.expect_value(t, fresh[1].label, "")

	// Written again it does not grow, and nothing swayed takes the folders out.
	again, _ := vmdl.splice_sway(text, read, context.temp_allocator)
	testing.expect_value(t, again, text)
	testing.expect_value(t, strings.count(again, `_class = "PhysicsJointWeld"`), strings.count(text, `_class = "PhysicsJointWeld"`))
	cleared, clear_error := vmdl.splice_sway(text, {}, context.temp_allocator)
	testing.expect_value(t, clear_error, "")
	testing.expect(t, !strings.contains(cleared, "Loose_bones") && !strings.contains(cleared, "Loose bones"))
	testing.expect(t, strings.contains(cleared, RAGDOLL_SHAPE))
	none, _ := vmdl.read_sway(cleared, context.temp_allocator)
	testing.expect(t, vmdl.sway_empty(none))

	// Windows line ends stay Windows line ends.
	crlf, _ := strings.replace_all(SWAY_MODEL, "\n", "\r\n", context.temp_allocator)
	spliced, crlf_error := vmdl.splice_sway(crlf, sway, context.temp_allocator)
	testing.expect_value(t, crlf_error, "")
	testing.expect_value(t, strings.count(spliced, "\n"), strings.count(spliced, "\r\n"))
}

// A long chain cut in two, both parts under one name: read back, each part
// is whole and has the stiffness it was given, though its bones were written
// softer towards its end.
@(test)
sway_cut_chains_come_back_whole :: proc(t: ^testing.T) {
	bones := make([]domain.Bone, 10, context.temp_allocator)
	bones[0] = {name = "pelvis", parent = -1, rest = {translation = {0, 0, 40}, rotation = 1, scale = {1, 1, 1}}}
	names := [?]string{"t0", "t1", "t2", "t3", "t4", "t5", "t6", "t7", "t8"}
	for name, i in names {
		bones[i + 1] = {name = name, parent = i, rest = {translation = {-5, 0, 0}, rotation = 1, scale = {1, 1, 1}}}
	}
	skeleton := domain.Skeleton{bones = bones}
	whole :: proc(skeleton: domain.Skeleton) -> [dynamic]domain.Sway_Chain {
		chains := make([dynamic]domain.Sway_Chain, context.temp_allocator)
		chain, _ := domain.sway_chain_from(skeleton, chains[:], 1, context.temp_allocator)
		domain.sway_set_preset(&chain, .Tail, 70)
		append(&chains, chain)
		return chains
	}
	chains := whole(skeleton)
	testing.expect_value(t, len(chains[0].bones), 9)
	testing.expect(t, domain.sway_split(&chains, skeleton, 0, 5))
	testing.expect_value(t, chains[1].attach, 5)
	chains[0].label, chains[1].label = "Tail", "Tail"
	chains[0].settings.stiffness, chains[0].custom = 6, true
	chains[1].settings.stiffness, chains[1].custom = 2.5, true
	sway := domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator)
	text, error := vmdl.splice_sway(SWAY_MODEL, sway, context.temp_allocator)
	testing.expect_value(t, error, "")
	read, _ := vmdl.read_sway(text, context.temp_allocator)
	testing.expect_value(t, len(read.groups), 2)

	fresh := whole(skeleton)
	domain.sway_apply_existing(&fresh, read, skeleton, 70, 1, context.temp_allocator)
	testing.expect_value(t, len(fresh), 2)
	if len(fresh) == 2 {
		testing.expect_value(t, len(fresh[0].bones), 5)
		testing.expect_value(t, len(fresh[1].bones), 4)
		testing.expect_value(t, fresh[0].settings.stiffness, 6)
		testing.expect_value(t, fresh[1].settings.stiffness, 2.5)
		testing.expect_value(t, fresh[0].label, "Tail")
		testing.expect_value(t, fresh[1].label, "Tail")
		testing.expect_value(t, fresh[1].attach, 5)
	}
}

@(test)
sway_folder_names :: proc(t: ^testing.T) {
	title, tint, tinted := domain.sway_folder_parse("Left ear [#3DB8A8]")
	testing.expect_value(t, title, "Left ear")
	testing.expect(t, tinted)
	testing.expect_value(t, tint, [3]u8{0x3D, 0xB8, 0xA8})
	// Brackets of the user's own are a name, not a colour.
	title, _, tinted = domain.sway_folder_parse("Tail [long]")
	testing.expect_value(t, title, "Tail [long]")
	testing.expect(t, !tinted)
	title, _, tinted = domain.sway_folder_parse("Hair_Back_1")
	testing.expect_value(t, title, "Hair_Back_1")
	testing.expect(t, !tinted)
}

@(test)
sway_set_values :: proc(t: ^testing.T) {
	e, error := presenters.parse_sway_edit("ButtTail:tail,name=Big tail,color=#E0943A,stiffness=4")
	testing.expect_value(t, error, "")
	testing.expect_value(t, e.bone, "ButtTail")
	testing.expect(t, e.has_preset && e.preset == .Tail)
	testing.expect(t, e.has_label && e.label == "Big tail")
	testing.expect(t, e.has_tint && e.tinted && e.tint == [3]u8{0xE0, 0x94, 0x3A})
	testing.expect_value(t, e.stiffness, 4)
	testing.expect_value(t, e.damping, -1)

	// A bone's own colon stays in its name.
	e, error = presenters.parse_sway_edit("mixamorig:Tail:off")
	testing.expect_value(t, error, "")
	testing.expect_value(t, e.bone, "mixamorig:Tail")
	testing.expect(t, e.has_preset && e.preset == .Off)

	e, error = presenters.parse_sway_edit("Tail:color=auto")
	testing.expect_value(t, error, "")
	testing.expect(t, e.has_tint && !e.tinted)

	_, error = presenters.parse_sway_edit("Tail:color=orange")
	testing.expect(t, error != "", "a colour is #RRGGBB or auto")
	_, error = presenters.parse_sway_edit("Tail:floppy")
	testing.expect(t, error != "", "an unknown preset is refused")
	_, error = presenters.parse_sway_edit("Tail")
	testing.expect(t, error != "")
}

// A flat, parent-first rig: no human axes or roles, and no height.
@(private = "file")
sway_tree :: proc(names: []string, parents: []int) -> domain.Skeleton {
	bones := make([]domain.Bone, len(names), context.temp_allocator)
	for name, i in names {
		bones[i] = {name = name, parent = parents[i], rest = {translation = {2, 0, 0}, rotation = 1, scale = {1, 1, 1}}}
	}
	return {bones = bones}
}

@(test)
sway_unmapped_strands_follow_the_tree :: proc(t: ^testing.T) {
	skeleton := sway_tree(
		{"Root", "Chassis", "DEF-tail.001", "link", "Tail_A", "Tail_B", "Ear.L", "Tuft_R", "collar_charm",
		 "Wing_L", "WingTip_L", "whisker.01", "Antennae_R", "Tentacle1", "headFluff", "Ribbon", "EarEnd"},
		{-1, 0, 1, 2, 3, 3, 1, 1, 1, 1, 9, 1, 1, 1, 1, 1, 6},
	)
	chains, size := domain.sway_detect(skeleton, nil, domain.mapping_empty(), context.temp_allocator)
	testing.expect_value(t, size, 8)
	expect := [?]domain.Sway_Preset{2 = .Tail, 4 = .Tail, 5 = .Tail, 6 = .Ears, 7 = .Fluff, 8 = .Charm, 10 = .Wingtip, 11 = .Whisker, 12 = .Antenna, 13 = .Tentacle, 14 = .Fluff, 15 = .Ribbon}
	testing.expect_value(t, len(chains), 12)
	for c in chains {
		first := c.bones[0]
		testing.expect(t, c.settings.on && first < len(expect) && c.preset == expect[first], c.name)
		testing.expect_value(t, c.attach, skeleton.bones[first].parent)
		testing.expect_value(t, len(c.bones), first == 2 || first == 6 ? 2 : 1)
	}
	nodes := domain.sway_modeldoc(chains[:], skeleton, size, 1, nil, context.temp_allocator)
	testing.expect_value(t, len(nodes.anchors), 2)
	testing.expect_value(t, nodes.groups[1].joints[0].parent, "link")
	testing.expect_value(t, nodes.groups[2].joints[0].parent, "link")
	testing.expect_value(t, nodes.groups[6].joints[0].parent, "Wing_L")
}

@(test)
sway_locomotion_and_controls_are_not_strands :: proc(t: ^testing.T) {
	skeleton := sway_tree(
		{"Root", "Spine", "Chest", "Thorax", "Wing.R", "Wing_Flap", "Foreleg", "Paw", "IK_Tail", "Tail.01",
		 "Antenna.Ctrl", "MCH-Ribbon", "Ear_Helper", "TailTwist", "Tail_Rotor", "Tailgate", "Chair", "Rear",
		 "Hair:wheel", "Jiggle", "Coxa", "Tibia", "Leg.L", "Segment", "Segment2", "Tail.IK", "Eye", "Foot"},
		{-1, 0, 1, 2, 3, 4, 3, 6, 0, 8, 3, 3, 3, 3, 0, 0, 0, 0, 0, 3, 19, 20, 3, 0, 23, 0, 3, 22},
	)
	// A partial mapping that calls the thorax a head must not turn the
	// wing into hair or the unknown two-bone branch into a skirt.
	mapping := domain.mapping_empty()
	mapping.bones[.Hips], mapping.bones[.Head] = 0, 3
	for m in ([2]domain.Bone_Mapping{domain.mapping_empty(), mapping}) {
		chains, _ := domain.sway_detect(skeleton, nil, m, context.temp_allocator)
		for c in chains {
			testing.expect(t, !c.settings.on, c.name)
		}
	}
}

@(test)
sway_only_trusts_an_upright_human :: proc(t: ^testing.T) {
	skeleton := sway_tree(
		{"Hips", "Head", "UpperArm_L", "Forearm_L", "Hand_L", "UpperArm_R", "Forearm_R", "Hand_R",
		 "Thigh_L", "Calf_L", "Foot_L", "Thigh_R", "Calf_R", "Foot_R", "Loose01", "Loose02", "Ear_L"},
		{-1, 0, 0, 2, 3, 0, 5, 6, 0, 8, 9, 0, 11, 12, 1, 14, 1},
	)
	skeleton.bones[1].rest.translation = {0, 15, 0}
	m := domain.mapping_empty()
	for role, i in ([?]domain.Role{.Hips, .Head, .Upper_Arm_L, .Forearm_L, .Hand_L, .Upper_Arm_R, .Forearm_R, .Hand_R,
	                              .Thigh_L, .Calf_L, .Foot_L, .Thigh_R, .Calf_R, .Foot_R}) {
		m.bones[role], m.confidence[role] = i, 1
	}
	human, _ := domain.sway_detect(skeleton, nil, m, context.temp_allocator)
	testing.expect_value(t, len(human), 2)
	testing.expect_value(t, human[0].preset, domain.Sway_Preset.Hair)
	testing.expect_value(t, len(human[0].bones), 2)

	// A bird's wings mistaken for fully confident arms. Even a wrong
	// assignment of a named loose bone must not hide that strand.
	skeleton.bones[2].name = "Wing.L"
	skeleton.bones[5].name = "Wing.R"
	m.bones[.Hand_R] = 16
	bird, _ := domain.sway_detect(skeleton, nil, m, context.temp_allocator)
	testing.expect_value(t, len(bird), 1)
	testing.expect_value(t, bird[0].name, "Ear_L")
	m.bones[.Hand_R] = 7
	bird, _ = domain.sway_detect(skeleton, nil, m, context.temp_allocator)
	testing.expect_value(t, len(bird), 1)
	testing.expect_value(t, bird[0].name, "Ear_L")
}

@(test)
sway_skin_filters_unweighted_branches :: proc(t: ^testing.T) {
	skeleton := sway_tree({"Body", "Tail", "joint", "Ear", "Fluff"}, {-1, 0, 1, 0, 0})
	mesh := domain.Mesh{
		positions = {{7, 1, 0}, {2, 1, 0}},
		joints = {{2, 4, 0, 0}, {0, 0, 0, 0}},
		weights = {{0.995, 0.005, 0, 0}, {1, 0, 0, 0}},
	}
	chains, _ := domain.sway_detect(skeleton, {mesh}, domain.mapping_empty(), context.temp_allocator)
	testing.expect_value(t, len(chains), 1)
	testing.expect_value(t, chains[0].name, "Tail")
	testing.expect_value(t, len(chains[0].bones), 2)
	testing.expect_value(t, chains[0].bones[1], 2)
}

@(test)
sway_manual_chain_without_detections :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	session: usecases.Sway_Session
	session.source.skeleton = sway_tree({"Root", "Boom", "End", "End_IK", "Boom_ctrl"}, {-1, 0, 1, 2, 1})
	chains, size := usecases.sway_chains(session)
	testing.expect_value(t, len(chains), 0)
	for text in ([?]string{"Root:tail", "End_IK:antenna", "Missing:charm"}) {
		e, _ := presenters.parse_sway_edit(text)
		testing.expect(t, usecases.sway_edit(session, &chains, size, {e}) != "")
	}
	e, _ := presenters.parse_sway_edit("Boom:ribbon,name=Streamers,color=#3DB8A8")
	testing.expect_value(t, usecases.sway_edit(session, &chains, size, {e}), "")
	testing.expect_value(t, len(chains), 1)
	testing.expect_value(t, len(chains[0].bones), 2)
	testing.expect_value(t, chains[0].bones[1], 2)
	testing.expect_value(t, chains[0].preset, domain.Sway_Preset.Ribbon)
	fresh, _ := usecases.sway_chains(session)
	kept := domain.sway_redetect(chains[:], fresh, len(session.source.skeleton.bones))
	testing.expect_value(t, kept[0].label, "Streamers")
	testing.expect(t, kept[0].tinted)
	e, _ = presenters.parse_sway_edit("End:off")
	testing.expect_value(t, usecases.sway_edit(session, &kept, size, {e}), "")
	testing.expect(t, kept[0].settings.on && !kept[1].settings.on)
}

@(test)
sway_explicit_wing_and_tip_round_trip :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	session: usecases.Sway_Session
	skeleton := sway_tree({"Root", "Rig:Wing.L", "Wing_Mid.L", "Wing_Tip.L", "Ear_R"}, {-1, 0, 1, 2, 0})
	session.source.skeleton, session.node_scale = skeleton, 2
	chains, size := usecases.sway_chains(session)
	testing.expect_value(t, len(chains), 2)
	testing.expect_value(t, chains[0].name, "Wing_Tip.L")
	for text in ([?]string{"Ear_R:off", "Rig:Wing.L:tentacle,stiffness=4.375,damping=0.25,name=Left sail,color=#0840AA"}) {
		e, parse_error := presenters.parse_sway_edit(text)
		testing.expect_value(t, parse_error, "")
		testing.expect_value(t, usecases.sway_edit(session, &chains, size, {e}), "")
	}
	// The same join as the GUI: one folder spanning the hand-made
	// wing and the separately detected tip. Don't re-split it on open.
	testing.expect(t, domain.sway_merge(&chains, skeleton, 2))
	nodes := domain.sway_modeldoc(chains[:], skeleton, size, session.node_scale, nil)
	text, err := vmdl.splice_sway(SWAY_MODEL, nodes)
	testing.expect_value(t, err, "")
	session.existing, err = vmdl.read_sway(text)
	testing.expect_value(t, err, "")
	restored, _ := usecases.sway_chains(session)
	testing.expect_value(t, len(restored), 2)
	c := restored[0]
	testing.expect_value(t, c.name, "Rig:Wing.L")
	testing.expect_value(t, c.preset, domain.Sway_Preset.Tentacle)
	testing.expect(t, c.custom && c.tinted && c.edited)
	testing.expect_value(t, c.label, "Left sail")
	testing.expect_value(t, c.tint, [3]u8{0x08, 0x40, 0xAA})
	testing.expect_value(t, c.settings.stiffness, 4.375)
	testing.expect_value(t, len(c.bones), 3)
	testing.expect_value(t, c.bones[2], 3)
	testing.expect(t, !restored[1].settings.on && restored[1].name == "Ear_R")
	again := domain.sway_modeldoc(restored[:], skeleton, size, session.node_scale, nil)
	testing.expect_value(t, len(again.groups), 1)
	testing.expect_value(t, again.groups[0].joints[2].parent, "Wing_Mid_L")
	testing.expect_value(t, again.groups[0].joints[2].angular_frequency, nodes.groups[0].joints[2].angular_frequency)
	testing.expect(t, abs(again.groups[0].shapes[2].point1.x - nodes.groups[0].shapes[2].point1.x) < 1e-5)
}

// ValveBiped rigs that put Spine1 on Spine: the middle spine role goes to
// the free joint between them and the chest instead of a bone of no length.
@(test)
spine_roles_avoid_joints_that_coincide :: proc(t: ^testing.T) {
	names := [?]string{"Pelvis", "Spine", "Spine1", "Spine2", "Spine4", "Neck1", "Head1"}
	heights := [?]f32{80, 94, 94, 102, 114, 134, 141}
	bones := make([]domain.Bone, len(names), context.temp_allocator)
	position := make([][3]f32, len(names), context.temp_allocator)
	for name, i in names {
		bones[i] = {name = name, parent = i - 1}
		position[i] = {0, 0, heights[i]}
	}
	skeleton := domain.Skeleton{bones = bones}
	mapping := domain.mapping_empty()
	mapping.bones[.Hips], mapping.bones[.Spine_1], mapping.bones[.Spine_2], mapping.bones[.Spine_3] = 0, 1, 2, 4
	mapping.bones[.Neck], mapping.bones[.Head] = 5, 6
	domain.spread_spine(&mapping, skeleton, position)
	testing.expect_value(t, mapping.bones[.Spine_2], 3)
	testing.expect_value(t, mapping.bones[.Spine_1], 1)
	testing.expect_value(t, mapping.bones[.Spine_3], 4)

	// Joints that are apart stay as the preset named them.
	position[2] = {0, 0, 98}
	mapping.bones[.Spine_2] = 2
	domain.spread_spine(&mapping, skeleton, position)
	testing.expect_value(t, mapping.bones[.Spine_2], 2)
}

// s&box leaves the model's scale out of everything in a folder whose name has
// more than letters, digits, "_" and "@": bodies 39 times too small, joints in
// the wrong place. Free text goes into the note. What an older Toolgun wrote
// is read, told apart and replaced whole.
@(test)
sway_folder_names_keep_the_scale :: proc(t: ^testing.T) {
	skeleton := sway_skeleton()
	skeleton.bones[3].name = "Rig:tail.0"
	chains := sway_test_chains(skeleton)
	chains[0].label, chains[0].tint, chains[0].tinted = "Long tail: left", {1, 2, 3}, true
	chains[1].hold = domain.SWAY_HOLDS[.Conical]
	sway := domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator)
	names_kept :: proc(t: ^testing.T, text: string, loc := #caller_location) {
		rest := text
		seen := 0
		for line in strings.split_lines_iterator(&rest) {
			if name := strings.trim_space(line); strings.has_prefix(name, `name = "`) {
				name = name[len(`name = "`):len(name) - 1]
				testing.expect_value(t, name, vmdl.bone_name(name, context.temp_allocator), loc)
				seen += 1
			}
		}
		testing.expect(t, seen >= 5, "the folders were looked at", loc = loc)
	}
	text, error := vmdl.splice_sway(SWAY_MODEL, sway, context.temp_allocator)
	testing.expect_value(t, error, "")
	names_kept(t, text)
	read, _ := vmdl.read_sway(text, context.temp_allocator)
	testing.expect(t, !read.unscaled)
	testing.expect_value(t, read.groups[0].name, "Long tail: left [#010203]")
	testing.expect_value(t, read.groups[0].preset, "tail")

	before, before_error := vmdl.read_sway(SWAY_OLD, context.temp_allocator)
	testing.expect_value(t, before_error, "")
	testing.expect(t, before.unscaled)
	testing.expect_value(t, len(before.groups), 2)
	testing.expect_value(t, before.groups[0].name, "tail_0")
	testing.expect_value(t, before.groups[0].preset, "tail")
	testing.expect_value(t, len(before.groups[0].joints), 1)
	fixed, fix_error := vmdl.splice_sway(SWAY_OLD, before, context.temp_allocator)
	testing.expect_value(t, fix_error, "")
	names_kept(t, fixed)
	after, _ := vmdl.read_sway(fixed, context.temp_allocator)
	testing.expect(t, !after.unscaled)
	testing.expect_value(t, len(after.groups), 2)
	testing.expect_value(t, after.groups[1].preset, "hair")
	testing.expect_value(t, len(after.groups[1].shapes), 1)
	testing.expect(t, strings.contains(fixed, RAGDOLL_SHAPE), "the ragdoll's shape stays byte for byte")
}

@(private = "file")
SWAY_OLD :: `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->
{
	rootNode = 
	{
		_class = "RootNode"
		children = 
		[
			{
				_class = "PhysicsShapeList"
				children = 
				[
					{
						_class = "Folder"
						name = "Loose bones"
						children = 
						[
							{
								_class = "Folder"
								name = "tail_0 [sway:tail]"
								children = 
								[
									{
										_class = "PhysicsShapeSphere"
										parent_bone = "tail_0"
										radius = 1.0
										center = [ 0.0, 0.0, 0.0 ]
									},
								]
							},
							{
								_class = "Folder"
								name = "hair_0 [sway:hair]"
								children = 
								[
									{
										_class = "PhysicsShapeSphere"
										parent_bone = "hair_0"
										radius = 1.0
										center = [ 0.0, 0.0, 0.0 ]
									},
								]
							},
						]
					},
					{
						_class = "PhysicsShapeSphere"
						parent_bone = "pelvis"
						surface_prop = "default"
						radius = 3.0
						center = [ 0.0, 0.0, 0.0 ]
					},
				]
			},
			{
				_class = "PhysicsJointList"
				children = 
				[
					{
						_class = "Folder"
						name = "Loose bones"
						children = 
						[
							{
								_class = "Folder"
								name = "tail_0 [sway:tail]"
								children = 
								[
									{
										_class = "PhysicsJointWeld"
										parent_body = "pelvis"
										child_body = "tail_0"
										anchor_origin = [ -4.0, 0.0, 0.0 ]
										anchor_angles = [ 0.0, 0.0, 0.0 ]
										linear_freqeuncy = 2500.0
										linear_damping_ratio = 1.098
										angular_frequency = 5.0
										angular_damping_ratio = 0.6
									},
								]
							},
							{
								_class = "Folder"
								name = "hair_0 [sway:hair]"
								children = 
								[
									{
										_class = "PhysicsJointWeld"
										parent_body = "head"
										child_body = "hair_0"
										anchor_origin = [ -3.0, 0.0, 4.0 ]
										anchor_angles = [ 0.0, 0.0, 0.0 ]
										linear_freqeuncy = 2500.0
										linear_damping_ratio = 1.098
										angular_frequency = 8.0
										angular_damping_ratio = 0.8
									},
								]
							},
						]
					},
				]
			},
		]
		model_archetype = ""
	}
}
`

// Every joint, with settings of its own, written into a model and read back;
// a cut chain behind a bone that turns its frame as well.
@(test)
sway_joints_come_back_from_the_model :: proc(t: ^testing.T) {
	skeleton := sway_skeleton()
	skeleton.bones[3].rest.rotation = linalg.quaternion_angle_axis_f32(0.7, linalg.normalize([3]f32{1, 2, -1}))
	holds := [?]domain.Sway_Hold {
		{},
		{joint = .Conical, swing = 25, twist = 5},
		{joint = .Conical, swing = 60, twist = 40, loose = true},
		{joint = .Revolute, axis = .Side, low = -20, high = 70},
		{joint = .Revolute, axis = .Front, low = -80, high = 10},
		{joint = .Revolute, axis = .Bone, low = -5, high = 15, loose = true},
		{joint = .Spherical, loose = true},
		{joint = .Prismatic, axis = .Side, low = -2, high = 6},
		{joint = .Prismatic, axis = .Front, low = -1, high = 4, loose = true},
		{joint = .Prismatic, axis = .Bone, low = -3, high = 5},
		{joint = .Null, loose = true},
	}
	for want in holds {
		word := presenters.sway_hold_text(want)
		chains := sway_test_chains(skeleton)
		chains[0].hold = want
		chains[0].settings.damping, chains[0].custom = 0.7, true
		sway := domain.sway_modeldoc(chains[:], skeleton, 70, 39.37, {"pelvis"}, context.temp_allocator)
		text, error := vmdl.splice_sway(SWAY_MODEL, sway, context.temp_allocator)
		testing.expect_value(t, error, "")
		// s&box cannot read a model's physics with one of these in it.
		testing.expect(t, !strings.contains(text, "PhysicsJointNull"), word)
		read, _ := vmdl.read_sway(text, context.temp_allocator)
		fresh := sway_test_chains(skeleton)
		domain.sway_apply_existing(&fresh, read, skeleton, 70, 39.37, context.temp_allocator)
		testing.expect_value(t, len(fresh), 2)
		got := fresh[0]
		testing.expect_value(t, got.name, "tail_0")
		testing.expect_value(t, len(got.bones), 3)
		testing.expect_value(t, got.attach, 0)
		testing.expect(t, got.settings.on, word)
		testing.expect_value(t, got.hold.joint, want.joint)
		testing.expect_value(t, got.hold.loose, want.loose)
		testing.expect_value(t, got.hold.axis, want.axis)
		for pair in ([4][2]f32{{got.hold.swing, want.swing}, {got.hold.twist, want.twist}, {got.hold.low, want.low}, {got.hold.high, want.high}}) {
			testing.expectf(t, abs(pair[0] - pair[1]) < 0.01, "%s: %v is not %v", word, pair[0], pair[1])
		}
		testing.expectf(t, abs(got.settings.stiffness - chains[0].settings.stiffness) < 0.01, "%s: stiffness %v", word, got.settings.stiffness)
		if want.joint != .Null {
			testing.expectf(t, abs(got.settings.damping - 0.7) < 0.01, "%s: damping %v", word, got.settings.damping)
		}
		testing.expect_value(t, fresh[1].hold, domain.Sway_Hold{})
	}
}

// A slider's range is in inches whatever the model's scale is, and a tail that
// points back swings up for a positive angle.
@(test)
sway_joint_frames :: proc(t: ^testing.T) {
	skeleton := sway_skeleton()
	rig := domain.analyze(skeleton, context.temp_allocator)
	// The tail runs along -X; only a body that faces +X makes that its back.
	rig.up, rig.forward, rig.left = {0, 0, 1}, {1, 0, 0}, {0, 1, 0}
	along := [3]f32{-1, 0, 0}
	way, _ := domain.sway_way(rig, along, .Front)
	testing.expect_value(t, way, domain.Sway_Way.Up_And_Down)
	for up, axis in ([domain.Sway_Axis][3]f32{.Side = rig.left, .Front = rig.up, .Bone = {}}) {
		if axis == .Bone {
			continue
		}
		line := domain.sway_joint_line(rig, {joint = .Revolute, axis = axis}, along, along)
		// A small positive turn about the line moves the end that way.
		testing.expect(t, linalg.dot(linalg.cross(line, along), up) > 0.99)
	}
	hanging, _ := domain.sway_way(rig, {0, 0, -1}, .Front)
	testing.expect_value(t, hanging, domain.Sway_Way.Forward_And_Back)
	ear, _ := domain.sway_way(rig, {0, 1, 0}, .Side)
	testing.expect_value(t, ear, domain.Sway_Way.Forward_And_Back)

	chains := sway_test_chains(skeleton)
	chains[0].hold = {joint = .Prismatic, axis = .Bone, low = -2.54, high = 5.08}
	sway := domain.sway_modeldoc(chains[:], skeleton, 70, 39.37, {"pelvis"}, context.temp_allocator)
	slider := sway.groups[0].joints[0]
	testing.expect_value(t, slider.class, vmdl.Physics_Joint_Class.Prismatic)
	testing.expect(t, abs(slider.min_offset + 1) < 1e-4 && abs(slider.max_offset - 2) < 1e-4)
}

@(test)
sway_joint_set_values :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	session: usecases.Sway_Session
	session.source.skeleton = sway_skeleton()
	chains := sway_test_chains(session.source.skeleton)
	set :: proc(session: usecases.Sway_Session, chains: ^[dynamic]domain.Sway_Chain, text: string) -> string {
		e, problem := presenters.parse_sway_edit(text)
		return problem != "" ? problem : usecases.sway_edit(session, chains, 70, {e})
	}
	testing.expect_value(t, set(session, &chains, "tail_0:joint=revolute,axis=front,min=-10,max=60,spring=off"), "")
	testing.expect_value(t, chains[0].hold, domain.Sway_Hold{joint = .Revolute, axis = .Front, low = -10, high = 60, loose = true})
	// A preset leaves the joint, and the text of a chain makes that chain again.
	testing.expect_value(t, set(session, &chains, "tail_0:hair"), "")
	testing.expect_value(t, chains[0].hold.joint, domain.Sway_Joint.Revolute)
	text := presenters.sway_edit_text(chains[0])
	again := sway_test_chains(session.source.skeleton)
	testing.expect_value(t, set(session, &again, text), "")
	testing.expect_value(t, again[0].hold, chains[0].hold)
	testing.expect_value(t, set(session, &again, "tail_0:joint=conical,swing=500"), "")
	testing.expect_value(t, again[0].hold.swing, domain.SWAY_SWING_RANGE[1])
	testing.expect_value(t, set(session, &again, "tail_0:joint=weld"), "")
	testing.expect_value(t, again[0].hold, domain.Sway_Hold{})
	for wrong in ([?]string{"tail_0:joint=rope", "tail_0:swing=20", "tail_0:axis=side", "tail_0:spring=off", "tail_0:joint=revolute,min=5", "tail_0:joint=revolute,max=-5", "tail_0:joint=revolute,axis=x", "tail_0:joint=conical,spring=maybe"}) {
		fresh := sway_test_chains(session.source.skeleton)
		testing.expect(t, set(session, &fresh, wrong) != "", wrong)
	}
}

// Two chains the user calls the same, one with no joint: each keeps its own.
// Nor does a folder renamed in one list only turn its chain into a free one.
@(test)
sway_halves_find_each_other_by_bone :: proc(t: ^testing.T) {
	skeleton := sway_skeleton()
	chains := sway_test_chains(skeleton)
	chains[0].label, chains[1].label = "Fur", "Fur"
	chains[0].hold = domain.SWAY_HOLDS[.Null]
	again :: proc(skeleton: domain.Skeleton, text: string) -> [dynamic]domain.Sway_Chain {
		read, _ := vmdl.read_sway(text, context.temp_allocator)
		fresh := sway_test_chains(skeleton)
		domain.sway_apply_existing(&fresh, read, skeleton, 70, 1, context.temp_allocator)
		return fresh
	}
	text, _ := vmdl.splice_sway(SWAY_MODEL, domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator), context.temp_allocator)
	got := again(skeleton, text)
	testing.expect_value(t, len(got), 2)
	for c, i in got {
		testing.expect(t, c.settings.on, c.name)
		testing.expect_value(t, c.label, "Fur")
		testing.expect_value(t, c.hold.joint, i == 0 ? domain.Sway_Joint.Null : .Weld)
	}

	chains = sway_test_chains(skeleton)
	text, _ = vmdl.splice_sway(SWAY_MODEL, domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator), context.temp_allocator)
	for change in ([2][2]string{{`note = "tail_0 [sway:tail]"`, `note = "My tail"`}, {`name = "tail_0"`, `name = "my_tail"`}}) {
		renamed, _ := strings.replace(text, change[0], change[1], 1, context.temp_allocator)
		testing.expect(t, renamed != text)
		for c in again(skeleton, renamed) {
			testing.expect_value(t, c.hold.joint, domain.Sway_Joint.Weld)
			testing.expect(t, c.settings.on, c.name)
		}
	}
}

// A level chain that points between two ways has two hinges across each other,
// and a hinge about the same line the other way round means the same.
@(test)
sway_hinge_limits_keep_their_side :: proc(t: ^testing.T) {
	// Whichever way a chain points, its two hinges are well across each other.
	{
		rig := domain.Rig{up = {0, 0, 1}, forward = {1, 0, 0}, left = {0, 1, 0}}
		for turn in 0 ..< 72 {
			for lean in -17 ..= 17 {
				yaw, pitch := f32(turn) * 5 * linalg.RAD_PER_DEG, f32(lean) * 5 * linalg.RAD_PER_DEG
				along := [3]f32{linalg.cos(yaw) * linalg.cos(pitch), linalg.sin(yaw) * linalg.cos(pitch), linalg.sin(pitch)}
				a := domain.sway_joint_line(rig, {joint = .Revolute, axis = .Side}, along, along)
				b := domain.sway_joint_line(rig, {joint = .Revolute, axis = .Front}, along, along)
				testing.expectf(t, abs(linalg.dot(a, b)) < 0.75, "yaw %d, pitch %d: %v", turn * 5, lean * 5, linalg.dot(a, b))
			}
		}
	}
	skeleton := sway_skeleton()
	skeleton.up_axis = .Z
	skeleton.bones[3].rest.translation, skeleton.bones[4].rest.translation = {-3, 3, 0}, {-4, 4, 0}
	for axis in domain.Sway_Axis {
		chains := sway_test_chains(skeleton)
		chains[0].hold = {joint = .Revolute, axis = axis, low = -80, high = 10}
		sway := domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator)
		fresh := sway_test_chains(skeleton)
		domain.sway_apply_existing(&fresh, sway, skeleton, 70, 1, context.temp_allocator)
		testing.expect_value(t, fresh[0].hold.axis, axis)
		testing.expect(t, abs(fresh[0].hold.low + 80) < 0.01 && abs(fresh[0].hold.high - 10) < 0.01)
	}
	// The up-and-down hinge's frame turned over by hand.
	chains := sway_test_chains(skeleton)
	chains[0].hold = {joint = .Revolute, axis = .Front, low = -80, high = 10}
	sway := domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator)
	j := &sway.groups[0].joints[0]
	j.angles = domain.qangle(linalg.quaternion_angle_axis_f32(linalg.PI, linalg.normalize([3]f32{-1, 1, 0})) * linalg.quaternion_between_two_vector3_f32({0, 0, 1}, linalg.normalize(linalg.cross([3]f32{-1, 1, 0}, [3]f32{0, 0, 1}))))
	fresh := sway_test_chains(skeleton)
	domain.sway_apply_existing(&fresh, sway, skeleton, 70, 1, context.temp_allocator)
	testing.expect_value(t, fresh[0].hold.axis, domain.Sway_Axis.Front)
	testing.expect(t, abs(fresh[0].hold.low + 10) < 0.01 && abs(fresh[0].hold.high - 80) < 0.01)
}

// An older Toolgun adds its folder beside the new one: one write leaves one.
@(test)
sway_old_and_new_folders_become_one :: proc(t: ^testing.T) {
	skeleton := sway_skeleton()
	sway := domain.sway_modeldoc(sway_test_chains(skeleton)[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator)
	newer, _ := vmdl.splice_sway(SWAY_MODEL, sway, context.temp_allocator)
	both, _ := strings.replace_all(newer, `name = "Loose_bones"`, `name = "Something"`, context.temp_allocator)
	both, _ = vmdl.splice_sway(both, sway, context.temp_allocator)
	both, _ = strings.replace_all(both, `name = "Loose_bones"`, `name = "Loose bones"`, context.temp_allocator)
	both, _ = strings.replace_all(both, `name = "Something"`, `name = "Loose_bones"`, context.temp_allocator)
	testing.expect_value(t, strings.count(both, `name = "Loose`), 4)
	written, error := vmdl.splice_sway(both, sway, context.temp_allocator)
	testing.expect_value(t, error, "")
	testing.expect_value(t, written, newer)
	cleared, _ := vmdl.splice_sway(both, {}, context.temp_allocator)
	testing.expect(t, !strings.contains(cleared, "Loose"))
	left, _ := vmdl.read_sway(cleared, context.temp_allocator)
	testing.expect(t, vmdl.sway_empty(left))
}

// A model whose lists are on one line, as a hand or another tool may write it:
// what stands beside the tool's folders stays.
@(test)
sway_one_line_lists_keep_what_is_beside :: proc(t: ^testing.T) {
	skeleton := sway_skeleton()
	chains := sway_test_chains(skeleton)
	sway := domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis", "head"}, context.temp_allocator)
	own :: `{ _class = "PhysicsJointConical" parent_body = "pelvis" child_body = "spine" swing_limit = 20.0 }`
	for order in ([?]string{"$own, $new", "$new, $own", "$old, $own, $new", "$new, $old, $own", "$own, $new, $old"}) {
		joints, _ := strings.replace_all(order, "$own", own, context.temp_allocator)
		joints, _ = strings.replace_all(joints, "$new", strings.concatenate({`{ _class = "Folder" name = "Loose_bones" children = [ { _class = "Folder" name = "tail_0" children = [ { _class = "PhysicsJointWeld" parent_body = "pelvis" child_body = "tail_0" angular_frequency = 5.0 } ] } ] }`}, context.temp_allocator), context.temp_allocator)
		joints, _ = strings.replace_all(joints, "$old", `{ _class = "Folder" name = "Loose bones" children = [ ] }`, context.temp_allocator)
		text, _ := strings.replace(SWAY_MODEL, "\t\t]\n\t\tmodel_archetype", strings.concatenate({"\t\t\t{ _class = \"PhysicsJointList\" children = [ ", joints, " ] },\n\t\t]\n\t\tmodel_archetype"}, context.temp_allocator), 1, context.temp_allocator)
		testing.expect(t, strings.contains(text, "PhysicsJointList"), order)
		free := sway
		free.groups = make([]vmdl.Sway_Group, len(sway.groups), context.temp_allocator)
		for g, i in sway.groups {
			free.groups[i] = g
			free.groups[i].joints = nil
		}
		// Swayed, with nothing held (every chain Null), and with none at all.
		for want in ([?]vmdl.Sway{sway, free, {}}) {
			written, error := vmdl.splice_sway(text, want, context.temp_allocator)
			testing.expect_value(t, error, "")
			testing.expect_value(t, strings.count(written, own), 1)
			testing.expect(t, strings.contains(written, RAGDOLL_SHAPE), order)
			read, read_error := vmdl.read_sway(written, context.temp_allocator)
			testing.expect_value(t, read_error, "")
			testing.expect_value(t, len(read.groups), len(want.groups))
			testing.expect(t, !strings.contains(written, "Loose bones"), order)
		}
	}
}
