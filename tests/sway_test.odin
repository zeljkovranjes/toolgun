package tests

import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/formats/vmdl"
import "../src/presenters"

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
	testing.expect_value(t, strings.count(text, `name = "Loose bones"`), 2)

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
	testing.expect_value(t, strings.count(again, `name = "Loose bones"`), 2)
	testing.expect_value(t, strings.count(again, `_class = "PhysicsJointWeld"`), strings.count(text, `_class = "PhysicsJointWeld"`))
	cleared, clear_error := vmdl.splice_sway(text, {}, context.temp_allocator)
	testing.expect_value(t, clear_error, "")
	testing.expect(t, !strings.contains(cleared, "Loose bones"))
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
