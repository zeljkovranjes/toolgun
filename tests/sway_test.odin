package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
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
		chain, ok := domain.sway_chain_from(skeleton, nil, chains[:], bone, 70, context.temp_allocator)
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
	testing.expect(t, !sway.anchor_joints[0].soft, "it is held stiff")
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
			testing.expect(t, !j.soft, "it is held stiff")
		}
	}
	testing.expect_value(t, held, "tail_0")

	// Read back onto freshly found chains: the same three parts.
	fresh := sway_test_chains(skeleton)
	domain.sway_apply_existing(&fresh, sway, skeleton, nil, 70, 1, context.temp_allocator)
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
	testing.expect_value(t, strings.count(text, `name = "Loose_bones"`), 3)

	read, read_error := vmdl.read_sway(text, context.temp_allocator)
	testing.expect_value(t, read_error, "")
	testing.expect_value(t, len(read.groups), 2)
	testing.expect_value(t, len(read.anchors), 1)
	fresh := sway_test_chains(skeleton)
	domain.sway_apply_existing(&fresh, read, skeleton, nil, 70, 1, context.temp_allocator)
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
		chain, _ := domain.sway_chain_from(skeleton, nil, chains[:], 1, 70, context.temp_allocator)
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
	domain.sway_apply_existing(&fresh, read, skeleton, nil, 70, 1, context.temp_allocator)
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
	kept := domain.sway_redetect(chains[:], fresh, session.source.skeleton)
	testing.expect_value(t, kept[0].label, "Streamers")
	testing.expect(t, kept[0].tinted)
	e, _ = presenters.parse_sway_edit("End:off")
	testing.expect_value(t, usecases.sway_edit(session, &kept, size, {e}), "")
	testing.expect(t, kept[0].settings.on && !kept[1].settings.on)
}

// A model read again for another install: what was set by hand stays, and
// nothing of it is left in the memory of the model read before.
@(test)
sway_set_by_hand_outlives_the_model_it_was_set_on :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	names := [?]string{"Root", "Boom", "End", "Hook"}
	parents := [?]int{-1, 0, 1, 0}
	before, after: usecases.Sway_Session
	before.source.skeleton = sway_tree(names[:], parents[:])
	after.source.skeleton = sway_tree(names[:], parents[:])
	for &bone in before.source.skeleton.bones {
		bone.name = strings.clone(bone.name)
	}
	chains, size := usecases.sway_chains(before)
	e, _ := presenters.parse_sway_edit("Boom:ribbon,name=Streamers")
	testing.expect_value(t, usecases.sway_edit(before, &chains, size, {e}), "")
	chains[0].end = {3, before.source.skeleton.bones[3].name}
	testing.expect(t, domain.same_bones(before.source.skeleton, after.source.skeleton))
	testing.expect(t, !domain.same_bones(before.source.skeleton, sway_tree(names[:], {-1, 0, 0, 0})))
	fresh, _ := usecases.sway_chains(after)
	for bone in before.source.skeleton.bones {
		bytes := transmute([]u8)bone.name
		for &b in bytes {
			b = '?'
		}
	}
	kept := domain.sway_redetect(chains[:], fresh, after.source.skeleton)
	testing.expect_value(t, len(kept), 1)
	testing.expect_value(t, kept[0].name, "Boom")
	testing.expect_value(t, kept[0].end.name, "Hook")
	testing.expect_value(t, kept[0].label, "Streamers")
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
	testing.expect(t, abs(again.groups[0].joints[2].angular_frequency - nodes.groups[0].joints[2].angular_frequency) < 1e-3)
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
		domain.sway_apply_existing(&fresh, read, skeleton, nil, 70, 39.37, context.temp_allocator)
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
	for up, axis in (#partial [domain.Sway_Axis][3]f32{.Side = rig.left, .Front = rig.up}) {
		if axis == .Bone || axis == .Width {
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
		domain.sway_apply_existing(&fresh, read, skeleton, nil, 70, 1, context.temp_allocator)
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
	for axis in ([3]domain.Sway_Axis{.Side, .Front, .Bone}) {
		chains := sway_test_chains(skeleton)
		chains[0].hold = {joint = .Revolute, axis = axis, low = -80, high = 10}
		sway := domain.sway_modeldoc(chains[:], skeleton, 70, 1, {"pelvis"}, context.temp_allocator)
		fresh := sway_test_chains(skeleton)
		domain.sway_apply_existing(&fresh, sway, skeleton, nil, 70, 1, context.temp_allocator)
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
	domain.sway_apply_existing(&fresh, sway, skeleton, nil, 70, 1, context.temp_allocator)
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
	testing.expect_value(t, strings.count(both, `name = "Loose`), 6)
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

// A strip of skin along a chain's bones, 0.2 thick: wide across it, each
// quarter stretch on the bone it lies beside.
@(private = "file")
sway_strip :: proc(skeleton: domain.Skeleton, bones: []int, along, across: [3]f32, stretch, width: f32) -> domain.Mesh {
	context.allocator = context.temp_allocator
	world := make([]domain.Transform, len(skeleton.bones))
	for b, i in skeleton.bones {
		world[i] = b.rest
		if b.parent >= 0 {
			world[i].translation += world[b.parent].translation
		}
	}
	positions := make([dynamic][3]f32)
	joints := make([dynamic][4]u16)
	thin := linalg.cross(along, across)
	for b in bones {
		for part in 0 ..< 4 {
			for side in ([5]f32{-1, -0.5, 0, 0.5, 1}) {
				for face in ([2]f32{-0.1, 0.1}) {
					append(&positions, world[b].translation + along * stretch * (f32(part) + 0.5) / 4 + across * side * width / 2 + thin * face)
					append(&joints, [4]u16{u16(b), 0, 0, 0})
				}
			}
		}
	}
	weights := make([][4]f32, len(positions))
	for &w in weights {
		w = {1, 0, 0, 0}
	}
	return {positions = positions[:], joints = joints[:], weights = weights}
}

// A body with a cover on the left of each of its thighs, a cloth of three
// bones in front and a cable of four behind; X is the front, Y the left.
@(private = "file")
sway_flapped :: proc() -> (skeleton: domain.Skeleton, meshes: []domain.Mesh) {
	context.allocator = context.temp_allocator
	names := [?]string{"pelvis", "thigh_a", "thigh_b", "pocket_a", "pocket_b", "cloth_0", "cloth_1", "cloth_2", "cable_0", "cable_1", "cable_2", "cable_3"}
	parents := [?]int{-1, 0, 0, 1, 2, 0, 5, 6, 0, 8, 9, 10}
	at := [?][3]f32{{0, 0, 40}, {0, 5, -2}, {0, -5, -2}, {0, 4, -4}, {0, -4, -4}, {5, 0, 0}, {0, 0, -5}, {0, 0, -5}, {-6, 0, 0}, {0, 0, -3}, {0, 0, -3}, {0, 0, -3}}
	bones := make([]domain.Bone, len(names))
	for name, i in names {
		bones[i] = {name = name, parent = parents[i], rest = {translation = at[i], rotation = 1, scale = {1, 1, 1}}}
	}
	skeleton = {bones = bones, up_axis = .Z}
	down := [3]f32{0, 0, -1}
	list := make([]domain.Mesh, 4)
	list[0] = sway_strip(skeleton, {3}, down, {1, 0, 0}, 4, 6)
	list[1] = sway_strip(skeleton, {4}, down, {1, 0, 0}, 4, 6)
	list[2] = sway_strip(skeleton, {5, 6, 7}, down, {0, 1, 0}, 5, 9)
	list[3] = sway_strip(skeleton, {8, 9, 10, 11}, down, {0, 1, 0}, 3, 0.2)
	return skeleton, list
}

@(private = "file")
sway_flapped_chain :: proc(t: ^testing.T, bone: int, preset: domain.Sway_Preset) -> domain.Sway_Chain {
	skeleton, meshes := sway_flapped()
	chain, ok := domain.sway_chain_from(skeleton, meshes, nil, bone, 72, context.temp_allocator)
	testing.expect(t, ok)
	domain.sway_set_preset(&chain, preset, 72)
	return chain
}

// The way a chain's hinge opens furthest, in the model.
@(private = "file")
sway_opens :: proc(skeleton: domain.Skeleton, c: domain.Sway_Chain) -> [3]f32 {
	rig := domain.analyze(skeleton, context.temp_allocator)
	_, way := domain.sway_way(rig, domain.sway_along(c, rig.position), c.hold.axis)
	return c.hold.high > -c.hold.low ? way : -way
}

// A chain made by hand lies along its own skin, not on the line from the bone
// it hangs from, and its flap opens away from the body on whichever side.
@(test)
sway_flap_opens_away_from_the_body :: proc(t: ^testing.T) {
	skeleton, _ := sway_flapped()
	left := sway_flapped_chain(t, 3, .Flap)
	testing.expect(t, linalg.dot(left.tip_way, [3]f32{0, 0, -1}) > 0.99, "a cover's body runs down the cover")
	testing.expect(t, abs(left.length - 4) < 0.8, "and is as long as it")
	right := sway_flapped_chain(t, 4, .Flap)
	front := sway_flapped_chain(t, 5, .Flap)
	for c in ([?]domain.Sway_Chain{left, right, front}) {
		testing.expect_value(t, c.hold.joint, domain.Sway_Joint.Revolute)
		testing.expect(t, !c.hold.loose && min(-c.hold.low, c.hold.high) == 5)
	}
	testing.expect(t, sway_opens(skeleton, left).y > 0.99 && sway_opens(skeleton, right).y < -0.99 && sway_opens(skeleton, front).x > 0.99)
	// The turns of a longer flap's bones add up.
	testing.expect(t, max(-left.hold.low, left.hold.high) == 90 && max(-front.hold.low, front.hold.high) == 45)
}

// Flap and Wire bring a joint, and take it along when another preset is
// chosen; one set by hand stays whatever is chosen, Off as well.
@(test)
sway_presets_keep_a_joint_set_by_hand :: proc(t: ^testing.T) {
	c := sway_flapped_chain(t, 5, .Tail)
	testing.expect_value(t, c.hold, domain.Sway_Hold{})
	domain.sway_set_preset(&c, .Flap, 72)
	flap := c.hold
	testing.expect_value(t, flap.joint, domain.Sway_Joint.Revolute)
	for preset in ([?]domain.Sway_Preset{.Wire, .Off, .Hair}) {
		domain.sway_set_preset(&c, preset, 72)
		testing.expect_value(t, c.hold.joint, preset == .Wire ? domain.Sway_Joint.Conical : .Weld)
	}
	domain.sway_set_preset(&c, .Off, 72)
	domain.sway_set_preset(&c, .Flap, 72)
	testing.expect_value(t, c.hold, flap)

	c.hold.high = 20
	for preset in ([?]domain.Sway_Preset{.Wire, .Off, .Tail, .Flap}) {
		own := c.hold
		domain.sway_set_preset(&c, preset, 72)
		testing.expect_value(t, c.hold, own)
	}
	// A flap's hinge chosen again from the list is the flap's own.
	testing.expect_value(t, domain.sway_joint_hold(c, .Revolute), flap)
	testing.expect_value(t, domain.sway_joint_hold(c, .Conical), domain.SWAY_HOLDS[.Conical])
	c.hold = {}
	testing.expect_value(t, domain.sway_joint_hold(c, .Weld), domain.Sway_Hold{})

	// Cut to single bones and joined again, a flap keeps the preset's joint,
	// so another preset still takes it along.
	skeleton, _ := sway_flapped()
	parts := make([dynamic]domain.Sway_Chain, context.temp_allocator)
	append(&parts, sway_flapped_chain(t, 5, .Flap))
	testing.expect(t, domain.sway_split(&parts, skeleton, 0, 1))
	testing.expect_value(t, max(-parts[0].hold.low, parts[0].hold.high), 90)
	alone := parts[0]
	domain.sway_set_preset(&alone, .Tail, 72)
	testing.expect_value(t, alone.hold, domain.Sway_Hold{})
	testing.expect(t, domain.sway_merge(&parts, skeleton, 0, context.temp_allocator))
	testing.expect_value(t, parts[0].hold, flap)
}

@(test)
sway_names_flaps_and_wires :: proc(t: ^testing.T) {
	Named :: struct {
		name:   string,
		preset: domain.Sway_Preset,
	}
	named := [?]Named {
		{"Flap_L", .Flap}, {"PocketFlap", .Flap}, {"coat_flap_01", .Flap}, {"mudflap.R", .Flap},
		{"wire_01", .Wire}, {"PowerCable", .Wire}, {"hose.L", .Wire}, {"hood_cord_R", .Wire}, {"Rope1", .Wire},
		// These are what they were.
		{"ear_flap", .Ears}, {"coat_back", .Skirt}, {"hood", .Skirt}, {"ribbon_cord", .Ribbon}, {"antenna_wire", .Antenna},
		{"flapper", .Off}, {"wireframe", .Off}, {"Cordelia", .Off}, {"accordion", .Off}, {"hosel", .Off}, {"cable_ctrl", .Off}, {"wire_socket", .Off},
	}
	names := make([]string, len(named) + 3, context.temp_allocator)
	parents := make([]int, len(names), context.temp_allocator)
	names[0], parents[0] = "Root", -1
	for n, i in named {
		names[i + 1] = n.name
	}
	// An aircraft's flap hangs from its wing.
	names[len(names) - 2], names[len(names) - 1], parents[len(names) - 1] = "Wing_L", "Flap_Outer", len(names) - 2
	chains, _ := domain.sway_detect(sway_tree(names, parents), nil, domain.mapping_empty(), context.temp_allocator)
	got := make([]domain.Sway_Preset, len(names), context.temp_allocator)
	for c in chains {
		got[c.bones[0]] = c.preset
		testing.expect(t, c.preset != .Wire || c.hold.joint == .Conical && c.hold.loose, c.name)
		testing.expect(t, c.preset != .Flap || c.hold.joint == .Revolute, c.name)
		testing.expect(t, c.preset == .Wire || c.preset == .Flap || c.hold == {}, c.name)
	}
	for n, i in named {
		testing.expectf(t, got[i + 1] == n.preset, "%s: %v", n.name, got[i + 1])
	}
	testing.expect_value(t, got[len(names) - 1], domain.Sway_Preset.Off)
}

// Written, read back and written again, a flap and a wire are what they were,
// and another preset still takes their joint away.
@(test)
sway_flap_and_wire_come_back_from_the_model :: proc(t: ^testing.T) {
	skeleton, meshes := sway_flapped()
	chains := make([dynamic]domain.Sway_Chain, context.temp_allocator)
	append(&chains, sway_flapped_chain(t, 5, .Flap), sway_flapped_chain(t, 8, .Wire))
	text, error := vmdl.splice_sway(SWAY_MODEL, domain.sway_modeldoc(chains[:], skeleton, 72, 1, nil, context.temp_allocator), context.temp_allocator)
	testing.expect_value(t, error, "")
	read, _ := vmdl.read_sway(text, context.temp_allocator)
	again, _ := vmdl.splice_sway(text, read, context.temp_allocator)
	testing.expect_value(t, again, text)
	fresh := make([dynamic]domain.Sway_Chain, context.temp_allocator)
	domain.sway_apply_existing(&fresh, read, skeleton, meshes, 72, 1, context.temp_allocator)
	testing.expect_value(t, len(fresh), 2)
	for &c, i in fresh {
		testing.expect_value(t, c.preset, chains[i].preset)
		testing.expect_value(t, c.hold.joint, chains[i].hold.joint)
		testing.expect_value(t, c.hold.loose, chains[i].hold.loose)
		testing.expectf(t, !c.custom, "%s has its preset's settings: %v, not %v", c.name, c.settings, chains[i].settings)
		domain.sway_set_preset(&c, .Tail, 72)
		testing.expect_value(t, c.hold, domain.Sway_Hold{})
	}
	cleared, _ := vmdl.splice_sway(text, {}, context.temp_allocator)
	testing.expect(t, !strings.contains(cleared, "Loose_bones") && !strings.contains(cleared, "linear_damping"))
}

// What keeps a long chain together and brings it to rest in s&box: each bone
// is held in its place once, by nothing that breaks or springs, the air slows
// it, and bodies that share no joint do not touch.
@(test)
sway_chains_hold_and_come_to_rest :: proc(t: ^testing.T) {
	skeleton, meshes := sway_flapped()
	for joint in domain.Sway_Joint {
		c := sway_flapped_chain(t, 5, .Skirt)
		c.hold = domain.SWAY_HOLDS[joint]
		sway := domain.sway_modeldoc({c}, skeleton, 72, 1, nil, context.temp_allocator)
		testing.expect_value(t, len(sway.groups[0].markups), 3)
		for m in sway.groups[0].markups {
			testing.expect(t, m.drag > 1 && m.mass > 0)
		}
		for j in sway.groups[0].joints {
			if j.class == .Weld && joint != .Prismatic {
				testing.expectf(t, joint == .Weld ? j.linear_frequency == 0 : j.linear_frequency > 0 && j.linear_frequency < 5, "%v: %v", joint, j.linear_frequency)
			}
		}
		text, _ := vmdl.splice_sway(SWAY_MODEL, sway, context.temp_allocator)
		testing.expect(t, !strings.contains(text, "strength = 10"), "a ragdoll breaks a weld that has a strength")
		read, _ := vmdl.read_sway(text, context.temp_allocator)
		testing.expect_value(t, len(read.groups[0].markups), 3)
		for m in read.groups[0].markups {
			testing.expect(t, m.drag > 1 && m.mass > 0)
		}
	}
	// Nine wide and five long: as thick as its skin is wide, the first bone's
	// body would reach the third's.
	wide := meshes[2]
	for &p in wide.positions {
		p.y *= 3
	}
	c, _ := domain.sway_chain_from(skeleton, meshes, nil, 5, 72, context.temp_allocator)
	testing.expect(t, min(c.radii[0], c.radii[2]) > 1 && c.radii[0] + c.radii[2] < 5)
	// Two bones in one place, or nearly, leave every body its thickness; a
	// short stretch thins only the two beside it, and never to nothing.
	for gap in ([?]f32{0, 0.01, 0.5}) {
		tail := sway_skeleton()
		tail.bones[5].rest.translation = {-gap, 0, 0}
		chain, _ := domain.sway_chain_from(tail, nil, nil, 3, 70, context.temp_allocator)
		domain.sway_set_preset(&chain, .Tail, 70)
		testing.expect_value(t, len(chain.bones), 3)
		sway := domain.sway_modeldoc({chain}, tail, 70, 1, nil, context.temp_allocator)
		for s in sway.groups[0].shapes {
			testing.expectf(t, s.radius >= 0.27, "a gap of %v leaves %s %v thick", gap, s.bone, s.radius)
		}
		testing.expect(t, gap > 0.1 || sway.groups[0].shapes[0].radius > 0.4)
		testing.expect_value(t, sway.groups[0].shapes[1].class, gap == 0 ? vmdl.Physics_Shape_Class.Sphere : .Capsule)
	}
}

// The swings a second of a chain's lowest mode, out of the nodes written for
// it, as s&box takes them: a weld's spring has the strength that swings the
// body it holds, against the one before it, about their middles.
@(private = "file")
sway_swings :: proc(g: vmdl.Sway_Group) -> f32 {
	count := len(g.shapes)
	mass := make([]f32, count, context.temp_allocator)
	turn := make([]f32, count, context.temp_allocator)
	spring := make([]f32, count, context.temp_allocator)
	start := make([]f32, count, context.temp_allocator)
	middle := make([]f32, count, context.temp_allocator)
	at: f32
	for s, i in g.shapes {
		length, r := linalg.length(s.point1 - s.point0), s.radius
		tube, ball := r * r * length, r * r * r * 4 / 3
		mass[i] = g.markups[i].mass
		turn[i] = mass[i] * (tube * (length * length / 12 + r * r / 4) + ball * (r * r * 2 / 5 + length * length / 4 + length * r * 3 / 8)) / (tube + ball)
		start[i], middle[i] = at, at + length / 2
		at += length
		own := i == 0 ? turn[0] : turn[i] * turn[i - 1] / (turn[i] + turn[i - 1])
		w := g.joints[i].angular_frequency * 2 * linalg.PI
		spring[i] = own * w * w
	}
	lean := make([]f32, count, context.temp_allocator)
	for &a in lean {
		a = 1
	}
	swings: f32
	for _ in 0 ..< 60 {
		next := make([]f32, count, context.temp_allocator)
		above, below: f32
		for i in 0 ..< count {
			load: f32
			for k in i ..< count {
				off, turned: f32
				for h in 0 ..= k {
					off += lean[h] * (middle[k] - start[h])
					turned += lean[h]
				}
				load += mass[k] * off * (middle[k] - start[i]) + turn[k] * turned
			}
			next[i] = load / spring[i]
			above += lean[i] * load
			below += next[i] * load
		}
		swings = linalg.sqrt(above / below) / (2 * linalg.PI)
		most := next[count - 1]
		for a, i in next {
			most = max(most, a)
			lean[i] = a
		}
		for &a in lean {
			a /= most
		}
	}
	return swings
}

@(private = "file")
sway_line :: proc(count: int, length: f32) -> domain.Sway_Chain {
	names := make([]string, count + 1, context.temp_allocator)
	parents := make([]int, count + 1, context.temp_allocator)
	for i in 0 ..= count {
		names[i], parents[i] = i == 0 ? "Root" : "loose", i - 1
	}
	skeleton := sway_tree(names, parents)
	for &b in skeleton.bones {
		b.rest.translation.x = length / f32(count)
	}
	chain, _ := domain.sway_chain_from(skeleton, nil, nil, 1, 72, context.temp_allocator)
	domain.sway_set_preset(&chain, .Tail, 72)
	return chain
}

@(private = "file")
sway_line_nodes :: proc(chain: domain.Sway_Chain, length: f32) -> vmdl.Sway {
	count := len(chain.bones)
	names := make([]string, count + 1, context.temp_allocator)
	parents := make([]int, count + 1, context.temp_allocator)
	for i in 0 ..= count {
		names[i], parents[i] = i == 0 ? "Root" : "loose", i - 1
	}
	skeleton := sway_tree(names, parents)
	for &b in skeleton.bones {
		b.rest.translation.x = length / f32(count)
	}
	return domain.sway_modeldoc({chain}, skeleton, 72, 1, nil, context.temp_allocator)
}

// However many bones a chain has, it swings as often as its stiffness says, and
// no spring is stronger than s&box can step.
@(test)
sway_stiffness_is_swings_a_second :: proc(t: ^testing.T) {
	for count in ([?]int{1, 2, 3, 6, 12, 20}) {
		chain := sway_line(count, 24)
		for want in ([?]f32{1, 3}) {
			if count == 20 && want == 3 {
				continue
			}
			chain.settings.stiffness = want
			swings := sway_swings(sway_line_nodes(chain, 24).groups[0])
			testing.expectf(t, abs(swings - want) < want * 0.05, "%d bones: %v swings a second, not %v", count, swings, want)
		}
		chain.settings.stiffness = 40
		g := sway_line_nodes(chain, 24).groups[0]
		for j in g.joints {
			testing.expect(t, j.angular_frequency <= 70.01)
		}
		// Twelve bones still hold a pose; twenty swing more slowly than that.
		testing.expectf(t, sway_swings(g) > (count > 12 ? 1 : 3), "%d bones: %v at most", count, sway_swings(g))
	}
}

// A stiffness comes back as it was typed, one no spring reaches too, and one
// an older Toolgun wrote; and writing again changes nothing.
@(test)
sway_stiffness_comes_back :: proc(t: ^testing.T) {
	skeleton := sway_skeleton()
	for want in ([?]f32{0.5, 3, 4.375, 12, 40}) {
		for joint in ([?]domain.Sway_Joint{.Weld, .Conical, .Revolute, .Prismatic}) {
			chains := sway_test_chains(skeleton)
			chains[0].hold = domain.SWAY_HOLDS[joint]
			chains[0].settings = {true, want, 0.35}
			text, _ := vmdl.splice_sway(SWAY_MODEL, domain.sway_modeldoc(chains[:], skeleton, 70, 2, {"pelvis"}, context.temp_allocator), context.temp_allocator)
			first := ""
			for pass in 0 ..< 3 {
				read, _ := vmdl.read_sway(text, context.temp_allocator)
				fresh := sway_test_chains(skeleton)
				domain.sway_apply_existing(&fresh, read, skeleton, nil, 70, 2, context.temp_allocator)
				testing.expectf(t, fresh[0].settings == {true, want, 0.35}, "%v: %v, not %v", joint, fresh[0].settings, want)
				testing.expect_value(t, fresh[0].preset, domain.Sway_Preset.Tail)
				text, _ = vmdl.splice_sway(text, domain.sway_modeldoc(fresh[:], skeleton, 70, 2, {"pelvis"}, context.temp_allocator), context.temp_allocator)
				// The first pass takes the file's six decimals for the sizes.
				testing.expect(t, pass == 0 || text == first, "written again, it changed")
				first = text
			}
		}
	}
}

// Opening a model an older Toolgun wrote and writing it once repairs it: a chain
// at its preset's old numbers takes today's, one tuned by hand keeps its feel
// beside them, a joint set by hand stays, and it is not taken for old again.
@(test)
sway_old_models_are_repaired_by_a_write :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton := sway_skeleton()
	// As 0.1.40 to 0.1.53 had them.
	old := #partial [domain.Sway_Preset][2]f32{.Tail = {5, 0.6}, .Hair = {8, 0.8}, .Ears = {18, 1}, .Bounce = {12, 0.5}, .Skirt = {4, 0.9}, .Fluff = {14, 0.7}, .Ribbon = {6, 0.75}, .Charm = {7, 0.45}, .Whisker = {24, 0.95}, .Antenna = {10, 0.55}, .Wingtip = {16, 0.9}, .Tentacle = {3, 0.85}}
	for was, preset in old {
		if was == {} {
			continue
		}
		for tuned in ([?]f32{1, 0.5, 1.4}) {
			for tagged in ([?]bool{true, false}) {
				if !tagged && tuned != 1 {
					continue
				}
				chains := sway_test_chains(skeleton)
				chain := &chains[0]
				domain.sway_set_preset(chain, preset, 70)
				fresh := chain.settings
				size := clamp(math.sqrt(70 * 0.15 / chain.length), 0.6, 1.5)
				stiffness := math.round(was[0] * size * 2) / 2 * tuned
				nodes := domain.sway_modeldoc(chains[:1], skeleton, 70, 1, {"pelvis"})
				g := &nodes.groups[0]
				g.markups = nil
				if !tagged {
					g.preset = ""
				}
				for &j, k in g.joints {
					j.linear_frequency, j.linear_damping = 2500, 1.098
					j.angular_frequency = stiffness * (1 - domain.SWAY_TAPER * f32(k) / f32(len(g.joints) - 1))
					j.angular_damping = was[1]
				}
				text, _ := vmdl.splice_sway(SWAY_MODEL, nodes)
				for pass in 0 ..< 2 {
					read, _ := vmdl.read_sway(text)
					testing.expect(t, domain.sway_outdated(read) == (pass == 0))
					testing.expect(t, strings.contains(usecases.sway_outdated({existing = read, node_scale = 1}), "Click") == (pass == 0))
					testing.expect(t, !strings.contains(usecases.sway_outdated({existing = read, node_scale = 1}, dry = true), "Click"))
					again := sway_test_chains(skeleton)
					domain.sway_apply_existing(&again, read, skeleton, nil, 70, 1)
					c := again[0]
					if tuned == 1 {
						testing.expectf(t, c.preset == preset && c.settings == fresh && !c.custom, "%v: %v %v, not %v", preset, c.preset, c.settings, fresh)
					} else {
						want := clamp(stiffness * domain.SWAY_PRESETS[preset].stiffness / was[0], domain.SWAY_STIFFNESS_RANGE[0], domain.SWAY_STIFFNESS_RANGE[1])
						testing.expectf(t, c.preset == preset && abs(c.settings.stiffness - want) < 0.006 && abs(c.settings.damping - was[1]) < 0.002, "%v tuned: %v, not %v", preset, c.settings, want)
					}
					testing.expect_value(t, c.hold.joint, domain.Sway_Joint.Weld)
					text, _ = vmdl.splice_sway(text, domain.sway_modeldoc(again[:1], skeleton, 70, 1, {"pelvis"}))
				}
			}
		}
	}
}

// A body with legs and, in front of the left one, a cloth of three bones.
@(private = "file")
sway_legged :: proc() -> (skeleton: domain.Skeleton, meshes: []domain.Mesh) {
	context.allocator = context.temp_allocator
	names := [?]string{"pelvis", "thigh_L", "calf_L", "foot_L", "thigh_R", "calf_R", "foot_R", "cloth_0", "cloth_1", "cloth_2", "cover"}
	parents := [?]int{-1, 0, 1, 2, 0, 4, 5, 0, 7, 8, 1}
	at := [?][3]f32{{0, 0, 37}, {0, 4, -2}, {0, 0, -16}, {0, 0, -16}, {0, -4, -2}, {0, 0, -16}, {0, 0, -16}, {5.4, 4, -1}, {0, 0, -5}, {0, 0, -5}, {0, 4.5, -4}}
	bones := make([]domain.Bone, len(names))
	for name, i in names {
		bones[i] = {name = name, parent = parents[i], rest = {translation = at[i], rotation = 1, scale = {1, 1, 1}}}
	}
	skeleton = {bones = bones, up_axis = .Z}
	list := make([]domain.Mesh, 2)
	list[0] = sway_strip(skeleton, {7, 8, 9}, {0, 0, -1}, {0, 1, 0}, 5, 6)
	list[1] = sway_strip(skeleton, {10}, {0, 0, -1}, {1, 0, 0}, 4, 5)
	return skeleton, list
}

@(private = "file")
sway_legged_chains :: proc(bone: int, preset: domain.Sway_Preset) -> [dynamic]domain.Sway_Chain {
	skeleton, meshes := sway_legged()
	chains := make([dynamic]domain.Sway_Chain, context.temp_allocator)
	chain, _ := domain.sway_chain_from(skeleton, meshes, nil, bone, 72, context.temp_allocator)
	domain.sway_set_preset(&chain, preset, 72)
	append(&chains, chain)
	return chains
}

// Without a ragdoll the tool's own bodies are what falls: they have to outweigh
// the chains on them, each body once.
@(private = "file")
sway_weighs_enough :: proc(t: ^testing.T, sway: vmdl.Sway) {
	own, chains: f32
	for m, i in sway.anchor_markups {
		own += m.mass
		for other in sway.anchor_markups[i + 1:] {
			testing.expect(t, other.body != m.body)
		}
	}
	for g in sway.groups {
		for m in g.markups {
			chains += m.mass
		}
	}
	testing.expectf(t, own >= chains * 5, "%v beside chains of %v", own, chains)
}

// A flap or a skirt beside legs that have no body gets them small, weightless
// ones, held to the body; nothing else does, and they come and go with it.
@(test)
sway_flaps_lie_on_legs :: proc(t: ^testing.T) {
	skeleton, meshes := sway_legged()
	legs := domain.sway_parts(skeleton, nil, nil, domain.mapping_empty(), context.temp_allocator)
	testing.expect_value(t, len(legs), 4)
	on_legs :: proc(sway: vmdl.Sway) -> (count: int) {
		for s in sway.anchors {
			count += int(s.class == .Capsule)
		}
		return
	}
	write :: proc(chains: []domain.Sway_Chain, bodies: []string) -> vmdl.Sway {
		skeleton, _ := sway_legged()
		return domain.sway_modeldoc(chains, skeleton, 72, 1, bodies, context.temp_allocator, domain.sway_parts(skeleton, nil, nil, domain.mapping_empty(), context.temp_allocator))
	}
	chains := sway_legged_chains(7, .Flap)
	for preset in ([?]domain.Sway_Preset{.Skirt, .Flap}) {
		domain.sway_set_preset(&chains[0], preset, 72)
		sway := write(chains[:], nil)
		testing.expect(t, on_legs(sway) >= 1)
		for s in sway.anchors {
			if s.class == .Capsule {
				// It leaves the cloth room to hang, and the cloth's own
				// body reaches no deeper than the leg's skin.
				testing.expectf(t, s.radius > 0.5 && s.radius + chains[0].radii[0] < 5.4, "%s: %v", s.bone, s.radius)
				testing.expect(t, s.radius + chains[0].radii[0] > 3)
				testing.expect(t, strings.has_prefix(s.bone, "thigh") || strings.has_prefix(s.bone, "calf"))
			}
		}
		sway_weighs_enough(t, sway)
		for m in write(chains[:], {"pelvis"}).anchor_markups {
			testing.expect(t, m.mass > 0 && m.mass <= 0.1)
		}
		held := 0
		for j in sway.anchor_joints {
			held += int(strings.has_prefix(j.child, "thigh") || strings.has_prefix(j.child, "calf"))
			testing.expect(t, !j.soft)
		}
		testing.expect_value(t, held, on_legs(sway))

		text, error := vmdl.splice_sway(SWAY_MODEL, sway, context.temp_allocator)
		testing.expect_value(t, error, "")
		read, _ := vmdl.read_sway(text, context.temp_allocator)
		kept, _ := vmdl.splice_sway(text, read, context.temp_allocator)
		testing.expect_value(t, kept, text)
		fresh := make([dynamic]domain.Sway_Chain, context.temp_allocator)
		domain.sway_apply_existing(&fresh, read, skeleton, meshes, 72, 1, context.temp_allocator)
		again := write(fresh[:], nil)
		testing.expect_value(t, len(again.anchors), len(sway.anchors))
		for s, i in again.anchors {
			testing.expect(t, s.bone == sway.anchors[i].bone && abs(s.radius - sway.anchors[i].radius) < 1e-4)
		}
		// Another preset needs no legs, nor does --clear.
		domain.sway_set_preset(&fresh[0], .Tail, 72)
		bare, _ := vmdl.splice_sway(text, write(fresh[:], nil), context.temp_allocator)
		testing.expect(t, !strings.contains(bare, `"thigh_L"`) && !strings.contains(bare, `"calf_L"`))
		cleared, _ := vmdl.splice_sway(text, {}, context.temp_allocator)
		testing.expect(t, !strings.contains(cleared, `"thigh_L"`) && strings.contains(cleared, RAGDOLL_SHAPE))
	}
	// With no body above the leg's, it is held to the one there is.
	other := sway_legged_chains(7, .Flap)
	other[0].attach = 4
	lone := write(other[:], nil)
	testing.expect(t, on_legs(lone) >= 1)
	testing.expect_value(t, len(lone.anchor_joints), on_legs(lone))
	// The model's own leg bodies do.
	testing.expect_value(t, on_legs(write(chains[:], {"pelvis", "thigh_L", "calf_L", "thigh_R", "calf_R"})), 0)
	// A cover on the thigh itself swings clear of it by its hinge.
	cover := write(sway_legged_chains(10, .Flap)[:], nil)
	testing.expect_value(t, on_legs(cover), 0)
	testing.expect_value(t, len(cover.anchors), 1)
}

@(private = "file")
SWAY_BACK_TORSO := [?]string{"pelvis", "spine_0", "spine_1", "spine_2"}

// The s&box Human's spine, with a chain down its back; skin is how thick a torso
// of the model's own is (0 for none), as a tube around the spine.
@(private = "file")
sway_backed :: proc(chain_x: f32, skin: f32 = 0) -> (skeleton: domain.Skeleton, meshes: []domain.Mesh, chains: [dynamic]domain.Sway_Chain) {
	context.allocator = context.temp_allocator
	names := [?]string{"pelvis", "spine_0", "spine_1", "spine_2", "neck_0", "head", "strand_0", "strand_1", "strand_2", "strand_3", "thigh_L", "calf_L", "foot_L", "thigh_R", "calf_R", "foot_R"}
	parents := [?]int{-1, 0, 1, 2, 3, 4, 3, 6, 7, 8, 0, 10, 11, 0, 13, 14}
	at := [?][3]f32{{0, 0, 36.6}, {0, 0, 3.2}, {0, 0, 4.4}, {0, 0, 4.4}, {0, 0, 8.6}, {0, 0, 3.2}, {chain_x, 0, 4}, {0, 0, -4}, {0, 0, -4}, {0, 0, -4}, {0, 4, -2}, {0, 0, -17}, {0, 0, -17}, {0, -4, -2}, {0, 0, -17}, {0, 0, -17}}
	bones := make([]domain.Bone, len(names))
	for name, i in names {
		bones[i] = {name = name, parent = parents[i], rest = {translation = at[i], rotation = 1, scale = {1, 1, 1}}}
	}
	skeleton = {bones = bones, up_axis = .Z}
	list := make([dynamic]domain.Mesh)
	append(&list, sway_strip(skeleton, {6, 7, 8, 9}, {0, 0, -1}, {0, 1, 0}, 4, 1))
	if skin > 0 {
		body: domain.Mesh
		body.positions = make([][3]f32, 4 * 9 * 24)
		body.joints = make([][4]u16, len(body.positions))
		body.weights = make([][4]f32, len(body.positions))
		z := f32(36.6)
		for bone in 0 ..< 4 {
			z += bone > 0 ? at[bone].z : 0
			for v in 0 ..< 9 * 24 {
				turn := f32(v % 24) * math.TAU / 24
				i := bone * 9 * 24 + v
				body.positions[i] = {skin * math.cos(turn), skin * math.sin(turn), z + at[bone + 1].z * f32(v / 24) / 9}
				body.joints[i][0], body.weights[i][0] = u16(bone), 1
			}
		}
		append(&list, body)
	}
	meshes = list[:]
	chain, _ := domain.sway_chain_from(skeleton, meshes, nil, 6, 72)
	chains = make([dynamic]domain.Sway_Chain)
	append(&chains, chain)
	return
}

// What hangs on the back lies on it: the torso gets small bodies inside its skin
// for a wire, hair, a ribbon, a charm or a flap there, and for nothing else.
@(test)
sway_wires_lie_on_the_back :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	write :: proc(chains: []domain.Sway_Chain, skeleton: domain.Skeleton, meshes: []domain.Mesh, bodies: []string = nil) -> vmdl.Sway {
		return domain.sway_modeldoc(chains, skeleton, 72, 1, bodies, parts = domain.sway_parts(skeleton, meshes, chains, domain.mapping_empty()))
	}
	on_torso :: proc(sway: vmdl.Sway) -> (count: int) {
		for s in sway.anchors {
			count += int(s.class == .Capsule && slice.contains(SWAY_BACK_TORSO[:], s.bone))
		}
		return
	}
	// How far behind the spine a body reaches: the bones are not turned.
	behind :: proc(s: vmdl.Physics_Shape) -> f32 {
		return s.radius - min(s.point0.x, s.point1.x)
	}
	skeleton, meshes, chains := sway_backed(-6.5)
	for preset in ([?]domain.Sway_Preset{.Wire, .Hair, .Ribbon, .Charm, .Flap}) {
		domain.sway_set_preset(&chains[0], preset, 72)
		sway := write(chains[:], skeleton, meshes)
		testing.expectf(t, on_torso(sway) == 8, "%v: %d", preset, on_torso(sway))
		for s in sway.anchors {
			if s.class == .Capsule {
				testing.expectf(t, s.radius > 2.5 && behind(s) < 5.4, "%v %s: %v", preset, s.bone, behind(s))
			}
		}
		// Overlapping bodies push each other away unless a joint links them:
		// the chest's and the first spine bone's do, without being neighbours.
		linked := false
		for j in sway.anchor_joints {
			linked ||= j.parent == "spine_2" && j.child == "spine_0" || j.parent == "spine_0" && j.child == "spine_2"
			testing.expect(t, !j.soft && j.parent != j.child)
		}
		testing.expectf(t, linked || preset == .Flap || preset == .Ribbon, "%v", preset)
		sway_weighs_enough(t, sway)
		for m, i in sway.anchor_markups {
			testing.expect(t, i == 0 || sway.anchor_markups[i - 1].body != m.body)
		}
	}
	for preset in ([?]domain.Sway_Preset{.Tail, .Skirt, .Tentacle, .Antenna}) {
		domain.sway_set_preset(&chains[0], preset, 72)
		testing.expectf(t, on_torso(write(chains[:], skeleton, meshes)) == 0, "%v", preset)
	}
	domain.sway_set_preset(&chains[0], .Wire, 72)
	testing.expect_value(t, on_torso(write(chains[:], skeleton, meshes, {"pelvis", "spine_1"})), 0)

	// Read back and written again it is the same; cleared, it is gone.
	text, _ := vmdl.splice_sway(SWAY_MODEL, write(chains[:], skeleton, meshes))
	read, _ := vmdl.read_sway(text)
	fresh := make([dynamic]domain.Sway_Chain)
	domain.sway_apply_existing(&fresh, read, skeleton, meshes, 72, 1)
	again, _ := vmdl.splice_sway(text, write(fresh[:], skeleton, meshes))
	testing.expect_value(t, again, text)
	cleared, _ := vmdl.splice_sway(text, {})
	testing.expect(t, !strings.contains(cleared, `"spine_1"`) && strings.contains(cleared, RAGDOLL_SHAPE))

	// A chain that starts out closer is not pushed off.
	near_skeleton, near_meshes, near := sway_backed(-4)
	domain.sway_set_preset(&near[0], .Wire, 72)
	for s in write(near[:], near_skeleton, near_meshes).anchors {
		if s.class == .Capsule && s.bone != "spine_2" {
			off := linalg.length([2]f32{-4 - s.point0.x, s.point0.y})
			testing.expectf(t, s.radius + near[0].radii[1] <= off, "%s: %v and %v at %v", s.bone, s.radius, near[0].radii[1], off)
		}
	}

	// A model with a torso of its own has bodies as thick as that.
	for skin in ([?]f32{3.5, 6.5}) {
		skinned, body, wire := sway_backed(-skin - 1.5, skin)
		domain.sway_set_preset(&wire[0], .Wire, 72)
		sway := write(wire[:], skinned, body)
		testing.expect(t, on_torso(sway) >= 4)
		for s in sway.anchors {
			if s.class == .Capsule {
				testing.expectf(t, behind(s) < skin + 0.05 && behind(s) > skin * 0.8, "%v: %s reaches %v", skin, s.bone, behind(s))
			}
		}
	}
}

// One that hangs from the hips or a leg, or on the head, needs no torso.
@(test)
sway_other_flaps_need_no_torso :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton, meshes, chains := sway_backed(-6.5)
	domain.sway_set_preset(&chains[0], .Flap, 72)
	for attach, i in ([?]int{0, 5, 10}) {
		chains[0].attach = attach
		sway := domain.sway_modeldoc(chains[:], skeleton, 72, 1, nil, parts = domain.sway_parts(skeleton, meshes, chains[:], domain.mapping_empty()))
		for s in sway.anchors {
			testing.expectf(t, s.class != .Capsule || !slice.contains(SWAY_BACK_TORSO[:], s.bone), "%d: %s", i, s.bone)
		}
	}
}

// A ragdoll written after Sway takes the place of the bodies Sway had made: no
// bone has two, no stiff hold is left beside its joints, and Sway written again
// (also from a window that was open all along) makes none.
@(test)
sway_makes_way_for_a_ragdoll :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	path := join(root, "Assets", "models", "body.vmdl")
	empty, _ := strings.remove(SWAY_MODEL, RAGDOLL_SHAPE, 1)
	put_file(t, path, empty)
	skeleton, meshes, chains := sway_backed(-6.5)
	domain.sway_set_preset(&chains[0], .Wire, 72)
	source := usecases.Retarget_Source{kind = .VMDL, path = path, skeleton = skeleton, meshes = meshes}
	session := usecases.Sway_Session{source = source, mapping = domain.mapping_empty(), node_scale = 1, unit_meters = 0.0254}
	write :: proc(t: ^testing.T, s: usecases.Services, session: usecases.Sway_Session, chains: []domain.Sway_Chain) -> vmdl.Sway {
		_, error := usecases.sway_write(s, session, chains, 72, {no_backup = true}, "")
		testing.expect_value(t, error, "")
		sway, _ := vmdl.read_sway(read_text(session.source.path))
		return sway
	}
	before := write(t, s, session, chains[:])
	testing.expect(t, len(before.anchors) >= 8 && len(before.anchor_joints) >= 3)

	body :: proc(skeleton: domain.Skeleton, bone: int) -> domain.Ragdoll_Body {
		return {bone = bone, name = skeleton.bones[bone].name, shape = .Sphere, radius = 3, mass = 5}
	}
	whole := domain.Ragdoll{bodies = {body(skeleton, 0), body(skeleton, 1), body(skeleton, 2), body(skeleton, 3)}}
	_, error := usecases.ragdoll_write(s, {source = source, node_scale = 1}, whole, {no_backup = true}, "")
	testing.expect_value(t, error, "")
	kept, _ := vmdl.read_sway(read_text(path))
	testing.expect(t, len(kept.anchors) == 0 && len(kept.anchor_joints) == 0 && len(kept.anchor_markups) == 0)
	testing.expect(t, len(kept.groups) == 1 && len(kept.groups[0].joints) == len(before.groups[0].joints))
	again := write(t, s, session, chains[:])
	testing.expect(t, len(again.anchors) == 0 && len(again.anchor_joints) == 0)

	// A file that has both already, as before this was so, is put right too.
	both, _ := vmdl.splice_sway(read_text(path), before)
	put_file(t, path, both)
	again = write(t, s, session, chains[:])
	testing.expect(t, len(again.anchors) == 0 && len(again.anchor_joints) == 0)
}

// What a chain hangs from beside a ragdoll without a body there: the bone's own
// small one, held once, to the nearest of the ragdoll's above it.
@(test)
sway_holds_on_to_the_ragdoll_above :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	empty, _ := strings.remove(SWAY_MODEL, RAGDOLL_SHAPE, 1)
	body :: proc(skeleton: domain.Skeleton, bone: int) -> domain.Ragdoll_Body {
		return {bone = bone, name = skeleton.bones[bone].name, shape = .Sphere, radius = 2, mass = 5}
	}
	NECK, COLLAR :: 4, 5
	Case :: struct {
		name:         string,
		on:           int,
		skirt, chain: bool,
	}
	for c, at in ([?]Case{{"scarf", NECK, false, false}, {"skirt and scarf", NECK, true, false}, {"strap on a collarbone", COLLAR, true, false}, {"chain mode, then humanoid", NECK, false, true}}) {
		path := join(root, "Assets", "models", fmt.tprintf("body%d.vmdl", at))
		put_file(t, path, empty)
		skeleton, meshes, _ := sway_backed(-6.5)
		skeleton.bones[COLLAR].name, skeleton.bones[COLLAR].parent = "clavicle_L", 3
		skeleton.bones[6].parent = c.on
		chains := make([dynamic]domain.Sway_Chain)
		if c.skirt {
			skeleton.bones[8].parent, skeleton.bones[8].rest.translation = 0, {-7, 0, -1}
			skirt, _ := domain.sway_chain_from(skeleton, meshes, nil, 8, 72)
			domain.sway_set_preset(&skirt, .Skirt, 72)
			append(&chains, skirt)
		}
		scarf, _ := domain.sway_chain_from(skeleton, meshes, chains[:], 6, 72)
		domain.sway_set_preset(&scarf, .Skirt, 72)
		append(&chains, scarf)
		source := usecases.Retarget_Source{kind = .VMDL, path = path, skeleton = skeleton, meshes = meshes}
		session := usecases.Sway_Session{source = source, mapping = domain.mapping_empty(), node_scale = 1, unit_meters = 0.0254}
		_, error := usecases.sway_write(s, session, chains[:], 72, {no_backup = true}, "")
		testing.expect_value(t, error, "")
		ragdolls := make([dynamic]domain.Ragdoll)
		if c.chain {
			append(&ragdolls, domain.Ragdoll{bodies = {body(skeleton, 0), body(skeleton, 3), body(skeleton, NECK)}})
		}
		append(&ragdolls, domain.Ragdoll{bodies = {body(skeleton, 0), body(skeleton, 3)}})
		for ragdoll, pass in ragdolls {
			_, error = usecases.ragdoll_write(s, {source = source, mapping = domain.mapping_empty(), node_scale = 1}, ragdoll, {no_backup = true}, "")
			testing.expect_value(t, error, "")
			kept, _ := vmdl.read_sway(read_text(path))
			testing.expect_value(t, len(kept.groups), len(chains))
			if pass + 1 < len(ragdolls) {
				testing.expectf(t, len(kept.anchors) == 0, "%s", c.name)
				continue
			}
			name := skeleton.bones[c.on].name
			bodies, holds := 0, 0
			for a in kept.anchors {
				bodies += int(a.bone == name)
				testing.expectf(t, a.bone != "pelvis" && a.bone != "spine_2", "%s: %s has two bodies", c.name, a.bone)
			}
			for j in kept.anchor_joints {
				holds += int(j.child == name || j.parent == name)
				testing.expectf(t, j.child != name || j.parent == "spine_2", "%s: held to %s", c.name, j.parent)
				testing.expectf(t, !(j.parent == "pelvis" && j.child == "spine_2") && !(j.parent == "spine_2" && j.child == "pelvis"), "%s: hips and chest are held stiff", c.name)
			}
			testing.expectf(t, bodies == 1 && holds == 1, "%s: %d bodies, %d holds", c.name, bodies, holds)
		}
	}
}

// Two small bodies that overlap but ride on different bodies of the ragdoll
// leave the joint between those free.
@(test)
sway_leaves_the_ragdolls_joints_free :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	names := []string{"pelvis", "thigh_L", "pouch", "holster", "pouch_flap", "holster_flap"}
	skeleton := sway_tree(names, {-1, 0, 0, 1, 2, 3})
	at := [?][3]f32{{0, 0, 37}, {0, 4, -3}, {0, 7, 0}, {0, 4, 1}, {0, 0, -4}, {0, 0, -4}}
	for &b, i in skeleton.bones {
		b.rest.translation = at[i]
	}
	chains := make([dynamic]domain.Sway_Chain)
	for bone in ([?]int{4, 5}) {
		chain, _ := domain.sway_chain_from(skeleton, nil, nil, bone, 72)
		domain.sway_set_preset(&chain, .Charm, 72)
		append(&chains, chain)
	}
	sway := domain.sway_modeldoc(chains[:], skeleton, 72, 1, {"pelvis", "thigh_L"})
	testing.expect_value(t, len(sway.anchors), 2)
	testing.expect_value(t, len(sway.anchor_joints), 2)
	for j in sway.anchor_joints {
		testing.expect(t, j.child == "pouch" && j.parent == "pelvis" || j.child == "holster" && j.parent == "thigh_L")
	}
	// However thin, each weighs what hangs from it.
	testing.expect_value(t, len(sway.anchor_markups), 2)
	for m in sway.anchor_markups {
		hangs := sway.groups[m.body == "pouch" ? 0 : 1].markups[0].mass
		testing.expectf(t, m.mass >= hangs * 0.99 && m.mass < hangs * 1.2, "%s: %v under %v", m.body, m.mass, hangs)
	}
	apart := linalg.length([3]f32{0, 8, -2} - {0, 7, 0})
	testing.expect(t, sway.anchors[0].radius > 0 && sway.anchors[0].radius + sway.anchors[1].radius < apart)
	// Without a ragdoll the two move as one, and are held together.
	free := domain.sway_modeldoc(chains[:], skeleton, 72, 1, nil)
	linked := false
	for j in free.anchor_joints {
		linked ||= (j.child == "pouch" || j.parent == "pouch") && (j.child == "holster" || j.parent == "holster")
	}
	testing.expect(t, linked)
}

// Beside a ragdoll chains weigh what they do at the model's real size, by its
// cube, as the ragdoll does; the springs stay as they are.
@(test)
sway_chains_weigh_by_real_size :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton := sway_skeleton()
	chains := sway_test_chains(skeleton)
	weight :: proc(sway: vmdl.Sway) -> (whole: f32) {
		for m in sway.groups[0].markups {
			whole += m.mass
		}
		return
	}
	person := domain.sway_modeldoc(chains[:], skeleton, 72, 1, {"pelvis"}, unit_meters = 0.0254)
	free := domain.sway_modeldoc(chains[:], skeleton, 72, 1, nil, unit_meters = 0.0254)
	testing.expect(t, abs(weight(person) / weight(free) - 1) < 0.01)
	for inches in ([?]f32{18, 150}) {
		sized := domain.sway_modeldoc(chains[:], skeleton, 72, 1, {"pelvis"}, unit_meters = 0.0254 * inches / 72)
		want := math.pow(inches / 72, 3)
		testing.expectf(t, abs(weight(sized) / weight(person) / want - 1) < 0.02, "%v in: %v of a person's, not %v", inches, weight(sized) / weight(person), want)
		for j, i in sized.groups[0].joints {
			testing.expect_value(t, j.angular_frequency, person.groups[0].joints[i].angular_frequency)
		}
	}
}

// A strap is a wire only where it hangs down from the body; one round the chin or
// over a shoulder, a lone bone and a weapon's swivel stay off.
@(test)
sway_straps_hang_only_down :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	Case :: struct {
		name:   string,
		parent: int,
		bones:  int,
		way:    [3]f32,
		wire:   bool,
	}
	for c in ([?]Case{{"strap", 0, 3, {0, -4, 0}, true}, {"sling", 0, 2, {-1, -4, 0}, true}, {"helmet_strap", 1, 3, {0.5, -2, 0}, false}, {"strap_L", 0, 1, {0, -4, 0}, false}, {"strap_L", 0, 3, {3, 2, 0}, false}}) {
		names := []string{"Hips", "Head", "UpperArm_L", "Forearm_L", "Hand_L", "UpperArm_R", "Forearm_R", "Hand_R",
		                  "Thigh_L", "Calf_L", "Foot_L", "Thigh_R", "Calf_R", "Foot_R", c.name, "end", "end2"}
		parents := []int{-1, 0, 0, 2, 3, 0, 5, 6, 0, 8, 9, 0, 11, 12, c.parent, 14, 15}
		skeleton := sway_tree(names[:14 + c.bones], parents[:14 + c.bones])
		skeleton.bones[1].rest.translation = {0, 15, 0}
		for &b in skeleton.bones[14:] {
			b.rest.translation = c.way
		}
		m := domain.mapping_empty()
		for role, i in ([?]domain.Role{.Hips, .Head, .Upper_Arm_L, .Forearm_L, .Hand_L, .Upper_Arm_R, .Forearm_R, .Hand_R,
		                              .Thigh_L, .Calf_L, .Foot_L, .Thigh_R, .Calf_R, .Foot_R}) {
			m.bones[role], m.confidence[role] = i, 1
		}
		chains, _ := domain.sway_detect(skeleton, nil, m)
		if testing.expectf(t, len(chains) == 1 && len(chains[0].bones) == c.bones, "%s: %d chains", c.name, len(chains)) {
			testing.expectf(t, chains[0].preset == (c.wire ? domain.Sway_Preset.Wire : .Off), "%s of %d: %v", c.name, c.bones, chains[0].preset)
		}
	}
	// On a rig of its own too: a backpack's hanging strap, and one that lies.
	for way in ([?][3]f32{{0, -4, 0}, {4, 0, 0}}) {
		pack := sway_tree({"pack", "lid", "strap", "end"}, {-1, 0, 0, 2})
		pack.bones[2].rest.translation, pack.bones[3].rest.translation = way, way
		straps, _ := domain.sway_detect(pack, nil, domain.mapping_empty())
		if testing.expect_value(t, len(straps), 1) {
			testing.expect_value(t, straps[0].preset, way.y < 0 ? domain.Sway_Preset.Wire : .Off)
		}
	}
	weapon, _ := domain.sway_detect(sway_tree({"root", "barrel", "sling_swivel"}, {-1, 0, 0}), nil, domain.mapping_empty())
	for c in weapon {
		testing.expect(t, !c.settings.on, c.name)
	}
}

// A rig without a neck, or with its hips beside its spine, has a back too; and a
// leg's body leaves room for every chain by it at rest, not for a skirt alone.
@(test)
sway_backs_and_legs_of_other_rigs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for kind in 0 ..< 3 {
		skeleton, meshes, chains := sway_backed(-6.5)
		if kind == 1 {
			skeleton.bones[4].name = "head"
			skeleton.bones[5].name = "hat"
		}
		if kind == 2 {
			// root in the pelvis's place, and a pelvis for the legs alone.
			skeleton.bones[0].name = "root"
			skeleton.bones[5].name, skeleton.bones[5].parent, skeleton.bones[5].rest.translation = "pelvis", 0, {}
		}
		domain.sway_set_preset(&chains[0], .Wire, 72)
		torso := 0
		for p in domain.sway_parts(skeleton, meshes, chains[:], domain.mapping_empty()) {
			torso += int(p.torso)
			testing.expect(t, !p.torso || p.radius > 3 && p.radius < 6)
		}
		testing.expectf(t, torso >= 6, "rig %d: %d", kind, torso)
	}

	skeleton, meshes := sway_legged()
	write :: proc(chains: []domain.Sway_Chain, skeleton: domain.Skeleton, meshes: []domain.Mesh) -> (radius: f32) {
		for s in domain.sway_modeldoc(chains, skeleton, 72, 1, nil, parts = domain.sway_parts(skeleton, meshes, chains, domain.mapping_empty())).anchors {
			if s.class == .Capsule && s.bone == "thigh_L" {
				radius = s.radius
			}
		}
		return
	}
	chains := sway_legged_chains(7, .Skirt)
	alone := write(chains[:], skeleton, meshes)
	// A charm on the hip, three from the thigh's middle line.
	skeleton.bones[10].parent, skeleton.bones[10].rest.translation = 0, {0, 7.2, -4}
	charm, _ := domain.sway_chain_from(skeleton, meshes, chains[:], 10, 72)
	domain.sway_set_preset(&charm, .Charm, 72)
	charm.radii[0] = 0.5
	append(&chains, charm)
	beside := write(chains[:], skeleton, meshes)
	testing.expectf(t, alone > beside && beside > 0 && beside + 0.5 < 3.3, "%v alone, %v beside a charm", alone, beside)
}

// A creature's tail that sways has one body: Sway's, whichever is written first.
@(test)
sway_tail_has_one_body :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	s := adapters.os_services()
	skeleton, meshes, chains := sway_backed(-6.5)
	domain.sway_set_preset(&chains[0], .Tail, 72)
	empty, _ := strings.remove(SWAY_MODEL, RAGDOLL_SHAPE, 1)

	// The ragdoll of a rig that is no human's leaves out what sways.
	reference := domain.ragdoll_reference_default()
	thick: domain.Mesh
	thick.positions = make([][3]f32, 4 * 60)
	thick.joints, thick.weights, thick.indices = make([][4]u16, 4 * 60), make([][4]f32, 4 * 60), make([]u32, 4 * 60)
	for &p, v in thick.positions {
		place := v / 60
		turn := f32(v % 12) * math.TAU / 12
		p = {-6.5 + 2 * math.cos(turn), 2 * math.sin(turn), 52.6 - 4 * f32(place) - f32(v % 60) / 15}
		thick.joints[v][0], thick.weights[v][0], thick.indices[v] = u16(6 + place), 1, u32(v)
	}
	body_skin := domain.Mesh{positions = make([][3]f32, 60), joints = make([][4]u16, 60), weights = make([][4]f32, 60), indices = make([]u32, 60)}
	for &at, v in body_skin.positions {
		turn := f32(v % 12) * math.TAU / 12
		at = {5 * math.cos(turn), 5 * math.sin(turn), 38 + f32(v) / 4}
		body_skin.weights[v][0], body_skin.indices[v] = 1, u32(v)
	}
	skinned := []domain.Mesh{thick, body_skin}
	whole, build_error := domain.ragdoll_build(skeleton, skinned, domain.mapping_empty(), reference, {mode = .Chain}, 0.0254)
	testing.expect_value(t, build_error, "")
	on_chain := 0
	for b in whole.bodies {
		on_chain += int(slice.contains(chains[0].bones, b.bone))
	}
	testing.expect(t, on_chain > 0)
	less, _ := domain.ragdoll_build(skeleton, skinned, domain.mapping_empty(), reference, {mode = .Chain, swayed = chains[0].bones}, 0.0254)
	for b in less.bodies {
		testing.expectf(t, !slice.contains(chains[0].bones, b.bone), "%s", b.name)
	}
	// Shots still hit it: the same hitboxes as without Sway, over the same skin.
	testing.expect_value(t, len(less.hitboxes), len(whole.hitboxes))
	for bone in chains[0].bones {
		found := false
		for h in less.hitboxes {
			found ||= h.bone == bone && h.radius > 1 && h.radius < 3
		}
		testing.expectf(t, found, "%s has no hitbox", skeleton.bones[bone].name)
	}
	// Skin too small for bodies keeps one as well, on the chain's first bone.
	for &at in thick.positions {
		at = {-6.5, 0, 50} + (at - {-6.5, 0, 50}) * 0.05
	}
	tiny, _ := domain.ragdoll_build(skeleton, skinned, domain.mapping_empty(), reference, {mode = .Chain, swayed = chains[0].bones}, 0.0254)
	on_first := 0
	for h in tiny.hitboxes {
		on_first += int(h.bone == chains[0].bones[0])
	}
	testing.expect_value(t, on_first, 1)

	body :: proc(skeleton: domain.Skeleton, bone: int) -> domain.Ragdoll_Body {
		return {bone = bone, name = skeleton.bones[bone].name, shape = .Sphere, radius = 2, mass = 5}
	}
	ragdoll := domain.Ragdoll{bodies = {body(skeleton, 3), body(skeleton, 6), body(skeleton, 7)}, joints = {{parent = 0, child = 1}, {parent = 1, child = 2}}}
	ragdoll.hitboxes = {{bone = 6, name = "HB_strand_0", radius = 2}, {bone = 7, name = "HB_strand_1", radius = 2}}
	weights: [2]f32
	for sway_first in ([?]bool{true, false}) {
		path := join(root, "Assets", "models", sway_first ? "first.vmdl" : "last.vmdl")
		put_file(t, path, empty)
		source := usecases.Retarget_Source{kind = .VMDL, path = path, skeleton = skeleton, meshes = meshes}
		for step in 0 ..< 2 {
			if (step == 0) == sway_first {
				_, error := usecases.sway_write(s, {source = source, mapping = domain.mapping_empty(), node_scale = 1, unit_meters = 0.0254 / 3}, chains[:], 72, {no_backup = true}, "")
				testing.expect_value(t, error, "")
			} else {
				_, error := usecases.ragdoll_write(s, {source = source, mapping = domain.mapping_empty(), node_scale = 1, unit_meters = 0.0254 / 3}, ragdoll, {no_backup = true}, "")
				testing.expect_value(t, error, "")
			}
		}
		doc, _ := vmdl.read(read_text(path), {})
		for bone in ([?]string{"spine_2", "strand_0", "strand_1", "strand_2", "strand_3"}) {
			shapes, held, masses := 0, 0, 0
			for shape in doc.physics.shapes {
				shapes += int(shape.bone == bone)
			}
			for j in doc.physics.joints {
				held += int(j.child == bone)
			}
			for m in doc.physics.markups {
				masses += int(m.body == bone)
			}
			testing.expectf(t, shapes == 1 && held == (bone == "spine_2" ? 0 : 1) && masses == 1, "sway first %v, %s: %d shapes, %d joints, %d masses", sway_first, bone, shapes, held, masses)
		}
		hit := 0
		for h in doc.physics.hitboxes {
			hit += int(h.bone == "strand_0" || h.bone == "strand_1")
		}
		testing.expectf(t, hit == 2, "sway first %v: %d hitboxes on the tail", sway_first, hit)
		written, _ := vmdl.read_sway(read_text(path))
		for m in written.groups[0].markups {
			weights[int(sway_first)] += m.mass
		}
		// A ragdoll window open all along reads again what sways, and once
		// Sway is cleared nothing does.
		session := usecases.Ragdoll_Session{source = source, node_scale = 1}
		testing.expect(t, usecases.ragdoll_read_swayed(s, &session) && len(session.swayed) == 4)
		testing.expect(t, !usecases.ragdoll_read_swayed(s, &session))
		swaying := read_text(path)
		without, _ := vmdl.splice_sway(swaying, {})
		put_file(t, path, without)
		testing.expect(t, usecases.ragdoll_read_swayed(s, &session) && len(session.swayed) == 0)
		put_file(t, path, swaying)
		_, dropped, _ := vmdl.drop_bodies(read_text(path), {"strand_0", "strand_1"})
		testing.expect_value(t, len(dropped), 0)
	}
	// A third as tall as a person, it weighs a twenty-seventh, either way.
	testing.expectf(t, abs(weights[0] / weights[1] - 1) < 0.01, "%v and %v", weights[0], weights[1])
}

// A mass left over without its body is Sway's too, for --clear to take out.
@(test)
sway_leftover_masses_are_cleared :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	left := vmdl.Sway{anchor_markups = {{body = "thigh_L", mass = 0.05}}}
	testing.expect(t, !vmdl.sway_empty(left))
	text, _ := vmdl.splice_sway(SWAY_MODEL, left)
	read, _ := vmdl.read_sway(text)
	testing.expect(t, !vmdl.sway_empty(read))
	cleared, _ := vmdl.splice_sway(text, {})
	gone, _ := vmdl.read_sway(cleared)
	testing.expect(t, vmdl.sway_empty(gone))
}

// Another way to swing keeps a hinge's limits on their sides: a flap on the
// body's right opens out as far as before, not into the body.
@(test)
sway_limits_turn_with_the_axis :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton := sway_skeleton()
	rig := domain.analyze(skeleton)
	chain := sway_test_chains(skeleton)[1]
	along := domain.sway_along(chain, rig.position)
	_, side := domain.sway_way(rig, along, .Side)
	for sign in ([?]f32{1, -1}) {
		chain.out = side * sign
		chain.hold = {joint = .Revolute, axis = .Side, low = -90, high = 5}
		domain.sway_turn_axis(&chain, skeleton, .Width)
		low, high := f32(-90), f32(5)
		if sign < 0 {
			low, high = -5, 90
		}
		testing.expect(t, chain.hold.low == low && chain.hold.high == high && chain.hold.way == chain.out)
		domain.sway_turn_axis(&chain, skeleton, .Side)
		testing.expect(t, chain.hold.low == -90 && chain.hold.high == 5)
		domain.sway_turn_axis(&chain, skeleton, .Front)
		testing.expect(t, chain.hold.low == -90 && chain.hold.high == 5)
	}
	// And as --set has it.
	chain.out = -side
	chain.hold = {joint = .Revolute, axis = .Side, low = -90, high = 5}
	chains := make([dynamic]domain.Sway_Chain)
	append(&chains, chain)
	e, _ := presenters.parse_sway_edit(strings.concatenate({chain.name, ":axis=width"}))
	testing.expect_value(t, usecases.sway_edit({source = {skeleton = skeleton}}, &chains, 70, {e}), "")
	testing.expect(t, chains[0].hold.low == -5 && chains[0].hold.high == 90)
}

// Leg bodies go on legs that hang together, never on a chain's bones.
@(test)
sway_legs_hang_together :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	tree :: proc(names: []string, parents: []int) -> domain.Skeleton {
		skeleton := sway_tree(names, parents)
		for &b in skeleton.bones {
			b.rest.translation = {f32(len(b.name) % 3), 1, -8}
		}
		return skeleton
	}
	// No shin below the thigh; one below another bone.
	apart := tree({"pelvis", "chest", "calf_L", "foot_L", "thigh_L"}, {-1, 0, 1, 2, 0})
	mapping := domain.mapping_empty()
	for with_mapping in ([?]bool{false, true}) {
		if with_mapping {
			mapping.bones[.Thigh_L], mapping.bones[.Calf_L], mapping.bones[.Foot_L] = 4, 2, 3
		}
		for p in domain.sway_parts(apart, nil, nil, mapping) {
			testing.expectf(t, p.torso, "%s is no leg", apart.bones[p.bone].name)
		}
	}
	// A skirt's bones taken for the leg.
	skirted := tree({"pelvis", "skirt_0", "skirt_1", "skirt_2", "thigh_L", "calf_L", "foot_L"}, {-1, 0, 1, 2, 0, 4, 5})
	mapping.bones[.Thigh_L], mapping.bones[.Calf_L], mapping.bones[.Foot_L] = 1, 2, 3
	chains := []domain.Sway_Chain{{bones = {1, 2, 3}}}
	legs := 0
	for p in domain.sway_parts(skirted, nil, chains, mapping) {
		if !p.torso {
			testing.expect(t, p.bone == 4 || p.bone == 5)
			legs += 1
		}
	}
	testing.expect_value(t, legs, 2)
}

// A bone left off at a flap's end starts out like a flap of its own: its hinge
// goes with the preset.
@(test)
sway_off_bone_takes_a_preset :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton, meshes := sway_legged()
	chains := sway_legged_chains(7, .Flap)
	sway := domain.sway_modeldoc(chains[:], skeleton, 72, 1, nil)
	group := &sway.groups[0]
	group.shapes = group.shapes[:2]
	group.joints = group.joints[:4]
	fresh := sway_legged_chains(7, .Flap)
	domain.sway_apply_existing(&fresh, sway, skeleton, meshes, 72, 1)
	found := false
	for &c in fresh {
		if len(c.bones) == 1 && c.bones[0] == 9 {
			found = true
			testing.expect(t, !c.settings.on)
			domain.sway_set_preset(&c, .Tail, 72)
			testing.expect_value(t, c.hold.joint, domain.Sway_Joint.Weld)
		}
	}
	testing.expect(t, found)
}

// However stiff and damped, the preview's spring comes to rest.
@(test)
sway_preview_spring_is_steady :: proc(t: ^testing.T) {
	for stiffness in ([?]f32{0.5, 3, 20, 40}) {
		for damping in ([?]f32{0.05, 0.6, 1, 2}) {
			at, speed := [3]f32{1, 0, 0}, [3]f32{}
			STEP :: f32(1) / 240
			most: f32
			for _ in 0 ..< 240 * 40 {
				speed = domain.sway_spring_speed(at, speed, {}, {}, 2 * math.PI * stiffness, damping, STEP)
				at += speed * STEP
				most = max(most, abs(at.x))
			}
			testing.expectf(t, most <= 1.001 && abs(at.x) < 0.01, "%v, %v: %v, at most %v", stiffness, damping, at.x, most)
		}
	}
}

// A chain's far end fastened to a second bone: written, read back, cut, joined
// and let go; and refused where it would tear.
@(test)
sway_ends_are_fastened :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	session: usecases.Sway_Session
	session.source.skeleton, session.source.meshes = sway_legged()
	session.node_scale, session.unit_meters = 1, 0.0254
	skeleton := session.source.skeleton
	chains := sway_legged_chains(7, .Wire)
	set :: proc(session: usecases.Sway_Session, chains: ^[dynamic]domain.Sway_Chain, text: string) -> string {
		e, problem := presenters.parse_sway_edit(text)
		return problem != "" ? problem : usecases.sway_edit(session, chains, 72, {e})
	}
	ties :: proc(sway: vmdl.Sway) -> (count: int, last: vmdl.Physics_Joint) {
		for g in sway.groups {
			for j in g.joints {
				if j.class == .Spherical {
					count, last = count + 1, j
				}
			}
		}
		return
	}
	testing.expect(t, strings.contains(set(session, &chains, "cloth_0:end=foot_R"), "too far"))
	testing.expect(t, set(session, &chains, "cloth_0:end=cloth_2") != "")
	testing.expect(t, set(session, &chains, "cloth_0:end=nobody") != "")
	testing.expect_value(t, chains[0].end.name, "")
	testing.expect_value(t, set(session, &chains, "cloth_0:end=Thigh_L"), "")
	// Nothing holds a chain by a null joint, its end neither.
	null := sway_legged_chains(7, .Wire)
	testing.expect(t, strings.contains(set(session, &null, "cloth_0:joint=null,end=thigh_L"), "needs a joint"))
	null[0].hold.joint, null[0].end = .Null, chains[0].end
	testing.expect(t, !strings.contains(presenters.sway_joint_text(null[0]), "thigh_L") && !strings.contains(presenters.sway_edit_text(null[0]), "thigh_L"))
	sway := domain.sway_modeldoc(chains[:], skeleton, 72, 1, nil)
	count, tie := ties(sway)
	testing.expect_value(t, count, 1)
	testing.expect_value(t, tie.parent, "thigh_L")
	testing.expect_value(t, tie.child, "cloth_2")
	// Held where the end lies at rest: 15 below its root, by the thigh.
	testing.expect(t, linalg.length(tie.origin - {5.4, 0, -14}) < 0.7)
	has_body := false
	for s in sway.anchors {
		has_body ||= s.bone == "thigh_L"
	}
	testing.expect(t, has_body)
	testing.expect_value(t, len(sway.anchor_joints), 1)
	testing.expect_value(t, sway.anchor_joints[0].child, "thigh_L")
	// From one leg to the other: neither's body is above the other's, and the
	// second is held to the first.
	across := sway_legged_chains(7, .Wire)
	across[0].attach, across[0].end = 4, chains[0].end
	apart := domain.sway_modeldoc(across[:], skeleton, 72, 1, nil)
	testing.expect_value(t, len(apart.anchors), 2)
	testing.expect(t, len(apart.anchor_joints) == 1 && apart.anchor_joints[0].parent == "thigh_R" && apart.anchor_joints[0].child == "thigh_L")

	text, _ := vmdl.splice_sway(SWAY_MODEL, sway)
	existing, _ := vmdl.read_sway(text)
	session.existing = existing
	for _ in 0 ..< 2 {
		// Twice: reading leaves what was read as it is.
		fresh, _ := usecases.sway_chains(session)
		testing.expect_value(t, len(fresh), 1)
		testing.expect_value(t, fresh[0].end, domain.Sway_End{1, "thigh_L"})
		testing.expect_value(t, len(fresh[0].bones), 3)
		testing.expect(t, fresh[0].hold == chains[0].hold && !fresh[0].custom)
		again, _ := vmdl.splice_sway(text, domain.sway_modeldoc(fresh[:], skeleton, 72, 1, nil))
		testing.expect_value(t, again, text)
	}
	testing.expect(t, strings.contains(presenters.sway_edit_text(chains[0]), "end=thigh_L"))
	// The end goes with the last part.
	testing.expect(t, domain.sway_split(&chains, skeleton, 0, 1))
	testing.expect(t, chains[0].end.name == "" && chains[1].end.name == "thigh_L")
	testing.expect(t, domain.sway_merge(&chains, skeleton, 0))
	testing.expect_value(t, chains[0].end.name, "thigh_L")
	testing.expect_value(t, set(session, &chains, "cloth_0:end=off"), "")
	count, _ = ties(domain.sway_modeldoc(chains[:], skeleton, 72, 1, nil))
	testing.expect_value(t, count, 0)
}

// A flap that faces between the body's front and its side turns about its own
// upper edge, opens outwards, and does so after reading back.
@(test)
sway_slanted_flap_has_its_own_hinge :: proc(t: ^testing.T) {
	skeleton, _ := sway_legged()
	for degrees in ([?]f32{0, 20, 45, 70, 90}) {
		turn := degrees * linalg.RAD_PER_DEG
		out := [3]f32{linalg.cos(turn), linalg.sin(turn), 0}
		edge := [3]f32{-out.y, out.x, 0}
		skeleton.bones[7].rest.translation = out * 6 + {0, 0, -1}
		mesh := sway_strip(skeleton, {7, 8, 9}, {0, 0, -1}, edge, 5, 6)
		chain, _ := domain.sway_chain_from(skeleton, {mesh}, nil, 7, 72, context.temp_allocator)
		domain.sway_set_preset(&chain, .Flap, 72)
		rig := domain.analyze(skeleton, context.temp_allocator)
		down := [3]f32{0, 0, -1}
		line := domain.sway_joint_line(rig, chain.hold, down, down)
		testing.expectf(t, abs(linalg.dot(line, edge)) > 0.999, "%v degrees: the hinge is %v, the edge %v", degrees, line, edge)
		opens := linalg.cross(line, down) * (chain.hold.high > -chain.hold.low ? 1 : -1)
		testing.expectf(t, linalg.dot(opens, out) > 0.999, "%v degrees: opens towards %v", degrees, opens)
		chains := make([dynamic]domain.Sway_Chain, context.temp_allocator)
		sway := domain.sway_modeldoc({chain}, skeleton, 72, 1, nil, context.temp_allocator)
		domain.sway_apply_existing(&chains, sway, skeleton, {mesh}, 72, 1, context.temp_allocator)
		testing.expectf(t, chains[0].hold.axis == chain.hold.axis && linalg.length(chains[0].hold.way - chain.hold.way) < 0.01, "%v degrees: %v, not %v", degrees, chains[0].hold, chain.hold)
		domain.sway_set_preset(&chains[0], .Tail, 72)
		testing.expect_value(t, chains[0].hold, domain.Sway_Hold{})
	}
}

// The bodies on either side of two bones in one place keep clear of each other,
// at their full thickness.
@(test)
sway_bones_in_one_place_keep_clear :: proc(t: ^testing.T) {
	skeleton, meshes := sway_flapped()
	skeleton.bones[6].rest.translation, skeleton.bones[7].rest.translation = {0, 0, -5}, {}
	chain, _ := domain.sway_chain_from(skeleton, meshes, nil, 5, 72, context.temp_allocator)
	domain.sway_set_preset(&chain, .Skirt, 72)
	for &r in chain.radii {
		r = 2
	}
	sway := domain.sway_modeldoc({chain}, skeleton, 72, 1, nil, context.temp_allocator)
	first, last := sway.groups[0].shapes[0], sway.groups[0].shapes[2]
	testing.expect(t, first.radius == 2 && last.radius == 2)
	below := skeleton.bones[6].rest.translation + skeleton.bones[7].rest.translation
	gap := linalg.length(first.point1 - (below + last.point0))
	testing.expectf(t, gap >= 3.5, "only %v between two bodies 2 thick", gap)
}
