package tests

import "core:fmt"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/model"
import "../src/usecases"

// A standing humanoid, Y up, facing +Z (left is +X): each bone's role, parent
// and model-space position in centimetres.
@(private = "file")
Template_Bone :: struct {
	role:     domain.Role,
	parent:   int,
	position: [3]f32,
}

@(private = "file")
humanoid_template :: proc() -> []Template_Bone {
	bones := make([dynamic]Template_Bone)
	append(&bones, Template_Bone{.Hips, -1, {0, 100, 0}})
	append(&bones, Template_Bone{.Spine_1, 0, {0, 110, 0}})
	append(&bones, Template_Bone{.Spine_2, 1, {0, 120, 0}})
	append(&bones, Template_Bone{.Spine_3, 2, {0, 130, 0}})
	append(&bones, Template_Bone{.Neck, 3, {0, 145, 0}})
	append(&bones, Template_Bone{.Head, 4, {0, 155, 0}})
	for side in ([2]f32{1, -1}) {
		left := side > 0
		clavicle := len(bones)
		append(&bones, Template_Bone{left ? .Clavicle_L : .Clavicle_R, 3, {side * 3, 140, 0}})
		append(&bones, Template_Bone{left ? .Upper_Arm_L : .Upper_Arm_R, clavicle, {side * 15, 140, 0}})
		append(&bones, Template_Bone{left ? .Forearm_L : .Forearm_R, clavicle + 1, {side * 40, 120, 0}})
		append(&bones, Template_Bone{left ? .Hand_L : .Hand_R, clavicle + 2, {side * 60, 100, 0}})
		thigh := len(bones)
		append(&bones, Template_Bone{left ? .Thigh_L : .Thigh_R, 0, {side * 10, 95, 0}})
		append(&bones, Template_Bone{left ? .Calf_L : .Calf_R, thigh, {side * 10, 50, 0}})
		append(&bones, Template_Bone{left ? .Foot_L : .Foot_R, thigh + 1, {side * 10, 8, 0}})
		append(&bones, Template_Bone{left ? .Toe_L : .Toe_R, thigh + 2, {side * 10, 0, 12}})
	}
	return bones[:]
}

// The template as a skeleton, each bone named by name_of.
@(private = "file")
template_skeleton :: proc(template: []Template_Bone, name_of: proc(role: domain.Role, data: rawptr) -> string, data: rawptr) -> domain.Skeleton {
	bones := make([]domain.Bone, len(template))
	for t, i in template {
		local := t.position
		if t.parent >= 0 {
			local -= template[t.parent].position
		}
		bones[i] = {
			name   = name_of(t.role, data),
			parent = t.parent,
			rest   = {translation = local, rotation = 1, scale = {1, 1, 1}},
		}
	}
	return {bones = bones, up_axis = .Y, unit_meters = 0.01}
}

@(test)
each_shipped_preset_rig_maps_every_core_role :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	presets := usecases.retarget_presets(adapters.os_services())
	template := humanoid_template()
	for name in ([]string{"sbox_citizen", "sbox_human", "valvebiped", "ue_mannequin", "mixamo"}) {
		preset: ^domain.Preset
		for &p in presets {
			if p.name == name {
				preset = &p
			}
		}
		if !testing.expectf(t, preset != nil, "no shipped preset %s", name) {
			continue
		}
		// The rig a preset describes: each role's first name, behind the preset's first prefix.
		name_of :: proc(role: domain.Role, data: rawptr) -> string {
			p := (^domain.Preset)(data)
			prefix := len(p.prefixes) > 0 ? p.prefixes[0] : ""
			prefix, _ = strings_replace(prefix)
			for b in p.bones {
				if b.role == role {
					return fmt.aprintf("%s%s", prefix, b.name)
				}
			}
			return fmt.aprintf("extra_%v", role)
		}
		skeleton := template_skeleton(template, name_of, preset)
		// Rigs sharing body names (s&box Citizen and Human, Mixamo and Rokoko)
		// can take either preset; every core role must come from one.
		mapping, used := domain.detect_mapping(skeleton, presets)
		testing.expectf(t, used != "", "%s: no preset detected", name)
		for role in domain.Role.Hips ..= domain.LAST_CORE_ROLE {
			bone := mapping.bones[role]
			testing.expectf(t, bone >= 0 && template[bone].role == role, "%s: %v went to %d", name, role, bone)
		}
	}
}

// A prefix with its wildcards filled in: digits for #, letters for *.
@(private = "file")
strings_replace :: proc(prefix: string) -> (string, bool) {
	out := make([]byte, len(prefix))
	for c, i in transmute([]byte)prefix {
		switch c {
		case '#':
			out[i] = '1'
		case '*':
			out[i] = 'A'
		case:
			out[i] = c
		}
	}
	return string(out), true
}

@(test)
a_rig_with_meaningless_names_maps_by_structure :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	template := humanoid_template()
	counter := 0
	name_of :: proc(role: domain.Role, data: rawptr) -> string {
		n := (^int)(data)
		n^ += 1
		return fmt.aprintf("node%02d", n^)
	}
	skeleton := template_skeleton(template, name_of, &counter)
	mapping, preset := domain.detect_mapping(skeleton, nil)
	testing.expect_value(t, preset, "")
	for role in ([]domain.Role{.Hips, .Spine_1, .Spine_3, .Head, .Upper_Arm_L, .Forearm_L, .Hand_L, .Hand_R, .Thigh_L, .Calf_R, .Foot_L, .Foot_R, .Toe_L}) {
		bone := mapping.bones[role]
		testing.expectf(t, bone >= 0 && template[bone].role == role, "%v went to %d", role, bone)
	}
	profile := domain.build_profile(skeleton, mapping)
	testing.expect_value(t, profile.kind, domain.Rig_Kind.Humanoid)
}

// Legs a few centimetres either side of the middle (Unity-Chan's, 7 cm on a
// 154 cm body) are a mirrored pair, not part of the trunk: the structure maps
// them without names.
@(test)
slim_legs_map_by_structure :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	template := humanoid_template()
	for &b in template {
		#partial switch b.role {
		case .Thigh_L ..= .Toe_R:
			b.position.x = b.position.x > 0 ? 5 : -5
		}
	}
	counter := 0
	name_of :: proc(role: domain.Role, data: rawptr) -> string {
		n := (^int)(data)
		n^ += 1
		return fmt.aprintf("node%02d", n^)
	}
	skeleton := template_skeleton(template, name_of, &counter)
	mapping, _ := domain.detect_mapping(skeleton, nil)
	for role in domain.Role.Thigh_L ..= domain.Role.Toe_R {
		bone := mapping.bones[role]
		testing.expectf(t, bone >= 0 && template[bone].role == role, "%v went to %d", role, bone)
	}
	testing.expect_value(t, domain.build_profile(skeleton, mapping).kind, domain.Rig_Kind.Humanoid)
}

// Animals with names (Fox, Horse, Pug) and without (Quaternius's Dog, Cat and
// Wolf: Bone, Bone.001, ...), and the Rat whose hind legs fold at rest with
// their feet on IK targets: each is a quadruped with four leg slots.
@(test)
quadrupeds_get_four_leg_slots :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	files := []string{"khronos/Fox.glb", "quaternius/Dog.glb", "quaternius/Cat.glb", "quaternius/Wolf.glb", "quaternius/Horse.glb", "quaternius/Pug.glb", "quaternius/Rat.glb"}
	for file in files {
		path := fmt.aprintf("/tmp/toolgun-fixtures/%s", file)
		if !os.exists(path) {
			continue
		}
		source, error := usecases.retarget_open(s, path)
		if !testing.expectf(t, error == "", "%s: %s", file, error) {
			continue
		}
		mapping, _ := usecases.retarget_detect(s, source.skeleton, nil)
		profile := usecases.retarget_profile(source, mapping)
		testing.expectf(t, profile.kind == .Quadruped, "%s is %v", file, profile.kind)
		slots := make(map[string]bool)
		for limb in profile.limbs {
			if limb.role == .Leg {
				slots[limb.slot] = true
			}
		}
		for slot in ([]string{"front-left", "front-right", "back-left", "back-right"}) {
			testing.expectf(t, slots[slot], "%s: no %s leg", file, slot)
		}
	}
}

// The Citizen's binary DMX face clip: its length is known before loading, and
// once loaded its pelvis and head stand where the model's do (the Z-up DMX
// turned onto the Y-up body). Skipped without an s&box install.
@(test)
citizen_dmx_clip_has_length_and_lands_on_the_body :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	engines := usecases.every_engine(s)
	if len(engines) == 0 {
		return
	}
	path := fmt.aprintf("%s/addons/citizen/Assets/models/citizen/citizen.vmdl", engines[0].path)
	if !os.exists(path) {
		return
	}
	source, error := usecases.retarget_open(s, path)
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	index := -1
	for c, i in source.clips {
		if c.name == "FacialFidget_01" {
			index = i
		}
	}
	if !testing.expect(t, index >= 0, "no FacialFidget_01 clip") {
		return
	}
	testing.expect_value(t, source.clips[index].frames, 54)
	clip, clip_error := usecases.retarget_load_clip(s, source, index)
	if !testing.expectf(t, clip_error == "", "%s", clip_error) {
		return
	}
	testing.expect_value(t, clip.frames, 54)
	n := len(source.skeleton.bones)
	rest := make([]domain.Transform, n)
	model.rest_world(source.skeleton, rest)
	posed := domain.Skeleton{bones = make([]domain.Bone, n)}
	copy(posed.bones, source.skeleton.bones)
	for &b, i in posed.bones {
		b.rest = {clip.translations[i], clip.rotations[i], clip.scales[i]}
	}
	world := make([]domain.Transform, n)
	model.rest_world(posed, world)
	for name in ([]string{"pelvis", "head"}) {
		b := model.find_bone(source.skeleton, name)
		if !testing.expectf(t, b >= 0, "no %s", name) {
			return
		}
		gap := linalg.length(world[b].translation - rest[b].translation)
		testing.expectf(t, gap < 5, "%s is %.1f units from its rest in frame 0", name, gap)
	}
}

// Legs of a many-legged body in its profile, by slot.
@(private = "file")
leg_slots :: proc(profile: domain.Body_Profile) -> map[string]bool {
	slots := make(map[string]bool)
	for limb in profile.limbs {
		if limb.role == .Leg {
			slots[limb.slot] = true
		}
	}
	return slots
}

// A procedural crawler, Y up, head towards +Z: a trunk of n+1 segments, a
// pair of legs reaching the ground off each of the first n, and one unpaired
// leg straight down under the second. Bone names say nothing.
@(private = "file")
crawler :: proc(pairs: int) -> domain.Skeleton {
	bones := make([dynamic]domain.Bone)
	world := make([dynamic][3]f32)
	add :: proc(bones: ^[dynamic]domain.Bone, world: ^[dynamic][3]f32, parent: int, at: [3]f32) -> int {
		local := at
		if parent >= 0 {
			local -= world[parent]
		}
		append(bones, domain.Bone{name = fmt.aprintf("n%d", len(bones)), parent = parent, rest = {translation = local, rotation = 1, scale = {1, 1, 1}}})
		append(world, at)
		return len(bones) - 1
	}
	segment := -1
	segments := make([dynamic]int)
	for k in 0 ..= pairs {
		segment = add(&bones, &world, segment, {0, 2, f32(k)})
		append(&segments, segment)
	}
	add(&bones, &world, segment, {0, 2.5, f32(pairs) + 0.5})
	for k in 0 ..< pairs {
		for side in ([2]f32{1, -1}) {
			hip := add(&bones, &world, segments[k], {side * 0.5, 2, f32(k)})
			knee := add(&bones, &world, hip, {side * 1.5, 1.2, f32(k)})
			add(&bones, &world, knee, {side * 2, 0, f32(k)})
		}
	}
	middle := add(&bones, &world, segments[1], {0, 1.2, 1})
	add(&bones, &world, middle, {0, 0, 1})
	return {bones = bones[:], up_axis = .Y}
}

// Any number of legs: n pairs off a trunk and an odd one under it give n
// numbered pairs front to back and a middle leg; the body is many-legged.
@(test)
any_number_of_legs_gets_numbered_pairs :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	for pairs in 3 ..= 8 {
		skeleton := crawler(pairs)
		mapping, _ := domain.detect_mapping(skeleton, nil)
		profile := domain.build_profile(skeleton, mapping)
		testing.expectf(t, profile.kind == .Multiped, "%d pairs: %v", pairs, profile.kind)
		slots := leg_slots(profile)
		testing.expectf(t, len(slots) == 2 * pairs + 1, "%d pairs: %d leg slots", pairs, len(slots))
		for k in 1 ..= pairs {
			for side in ([]string{"left", "right"}) {
				testing.expectf(t, slots[fmt.aprintf("leg-%d-%s", k, side)], "%d pairs: no leg-%d-%s", pairs, k, side)
			}
		}
		testing.expectf(t, slots["middle"], "%d pairs: no middle leg", pairs)
		// Front to back: the first pair is the one nearest the head (+Z).
		for limb in profile.limbs {
			if limb.slot == "leg-1-left" {
				testing.expectf(t, skeleton_z(skeleton, limb.chain.bones[0]) == f32(pairs - 1), "%d pairs: leg-1 is not the front pair", pairs)
			}
		}
	}
}

@(private = "file")
skeleton_z :: proc(skeleton: domain.Skeleton, bone: int) -> f32 {
	world := make([]domain.Transform, len(skeleton.bones))
	model.rest_world(skeleton, world)
	return world[bone].translation.z
}

// Quaternius's Spider: eight legs in four numbered pairs.
@(test)
spider_gets_eight_legs_in_four_pairs :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	path := "/tmp/toolgun-fixtures/quaternius/Spider.glb"
	if !os.exists(path) {
		return
	}
	s := adapters.os_services()
	source, error := usecases.retarget_open(s, path)
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	mapping, _ := usecases.retarget_detect(s, source.skeleton, nil)
	profile := usecases.retarget_profile(source, mapping)
	testing.expect_value(t, profile.kind, domain.Rig_Kind.Multiped)
	slots := leg_slots(profile)
	testing.expect_value(t, len(slots), 8)
	for k in 1 ..= 4 {
		for side in ([]string{"left", "right"}) {
			testing.expectf(t, slots[fmt.aprintf("leg-%d-%s", k, side)], "no leg-%d-%s", k, side)
		}
	}
}

// Khronos's CesiumMan and RiggedFigure (no names for the hands or head, no
// clavicles, two spine bones): every core role is mapped surely by structure,
// or surely absent.
@(test)
unnamed_humanoids_settle_every_core_role :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	for file in ([]string{"khronos/CesiumMan.glb", "khronos/RiggedFigure.glb"}) {
		path := fmt.aprintf("/tmp/toolgun-fixtures/%s", file)
		if !os.exists(path) {
			continue
		}
		source, error := usecases.retarget_open(s, path)
		if !testing.expectf(t, error == "", "%s: %s", file, error) {
			continue
		}
		mapping, _ := usecases.retarget_detect(s, source.skeleton, nil)
		for role in domain.Role.Hips ..= domain.LAST_CORE_ROLE {
			testing.expectf(t, mapping.confidence[role] >= 0.8, "%s: %v at %.2f (bone %d)", file, role, mapping.confidence[role], mapping.bones[role])
		}
		for role in ([]domain.Role{.Hand_L, .Hand_R, .Head, .Foot_L, .Foot_R}) {
			testing.expectf(t, mapping.bones[role] >= 0, "%s: no %v", file, role)
		}
		testing.expect_value(t, usecases.retarget_profile(source, mapping).kind, domain.Rig_Kind.Humanoid)
	}
}

// Humanoids whose names or shapes once left core roles open: Unity-Chan's
// HumanIK names and slim legs, KayKit's and Kenney's IK controls beside the
// legs, Quaternius's legs that stop at the shin and mech with its shoulders on
// its neck, CMU's LowerBack, a BVH spine of two and MMD's split body. Every
// core role is mapped surely or surely absent, and the body is a humanoid.
@(test)
humanoid_fixtures_settle_every_core_role :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	presets := usecases.retarget_presets(s)
	files := []string {
		"unitychan/CandyRockStar.fbx",
		"unitychan/C86unitychan_001_SAK01_Final.fbx",
		"kaykit/knight.glb",
		"kenney/astroFemaleA.glb",
		"quaternius/ultimatedanimatedcharacter/base_character.glb",
		"quaternius/animatedmech/george.glb",
		"vm/datasets/cmu/02_01.bvh",
		"assimp/Boxing_Toes.bvh",
		"mmd/animasa/miku.pmx",
	}
	for file in files {
		path := fmt.aprintf("/tmp/toolgun-fixtures/%s", file)
		if !os.exists(path) {
			continue
		}
		source, error := usecases.retarget_open(s, path, images = false)
		if !testing.expectf(t, error == "", "%s: %s", file, error) {
			continue
		}
		mapping, _ := usecases.retarget_detect(s, source.skeleton, presets)
		for role in domain.Role.Hips ..= domain.LAST_CORE_ROLE {
			testing.expectf(t, mapping.confidence[role] >= 0.8, "%s: %v at %.2f (bone %d)", file, role, mapping.confidence[role], mapping.bones[role])
		}
		testing.expectf(t, usecases.retarget_profile(source, mapping).kind == .Humanoid, "%s is no humanoid", file)
	}
}

// Picking a preset by name (--preset) settles the mapping as detection does:
// CMU's LowerBack, which HumanIK's names leave out, still takes a spine role,
// and the roles the rig has no bone for are still surely absent.
@(test)
a_named_preset_settles_as_detection_does :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	presets := usecases.retarget_presets(s)
	for file in ([]string{"vm/datasets/cmu/02_01.bvh", "assimp/Boxing_Toes.bvh", "mmd/animasa/miku.pmx"}) {
		path := fmt.aprintf("/tmp/toolgun-fixtures/%s", file)
		if !os.exists(path) {
			continue
		}
		source, error := usecases.retarget_open(s, path, images = false)
		if !testing.expectf(t, error == "", "%s: %s", file, error) {
			continue
		}
		detected, name := usecases.retarget_detect(s, source.skeleton, presets)
		for p in presets {
			if p.name != name {
				continue
			}
			applied := usecases.retarget_apply_preset(source.skeleton, p)
			for role in domain.Role {
				testing.expectf(t, applied.bones[role] == detected.bones[role] && applied.confidence[role] == detected.confidence[role], "%s with %s: %v is %d at %.2f, detected %d at %.2f", file, name, role, applied.bones[role], applied.confidence[role], detected.bones[role], detected.confidence[role])
			}
		}
	}
}

// Unity-Chan's HumanIK rig takes the HumanIK preset for all 22 core roles, and
// its hair tails cost nothing when its motion goes to a body without them.
@(test)
unity_chan_maps_every_core_role_and_keeps_its_motion :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	path, target_path := "/tmp/toolgun-fixtures/unitychan/CandyRockStar.fbx", "/tmp/toolgun-fixtures/kimodo/ue5-manny.glb"
	if !os.exists(path) || !os.exists(target_path) {
		return
	}
	s := adapters.os_services()
	presets := usecases.retarget_presets(s)
	source, error := usecases.retarget_open(s, path, images = false)
	target, target_error := usecases.retarget_open(s, target_path, images = false)
	if !testing.expectf(t, error == "" && target_error == "", "%s %s", error, target_error) {
		return
	}
	mapping, preset := usecases.retarget_detect(s, source.skeleton, presets)
	testing.expect_value(t, preset, "humanik")
	for role in domain.Role.Hips ..= domain.LAST_CORE_ROLE {
		testing.expectf(t, mapping.bones[role] >= 0, "%v unmapped", role)
	}
	target_mapping, _ := usecases.retarget_detect(s, target.skeleton, presets)
	result := usecases.retarget_compatibility(usecases.retarget_profile(source, mapping), usecases.retarget_profile(target, target_mapping), mapping, target_mapping)
	testing.expectf(t, result.verdict == .Compatible, "%v: %v", result.verdict, result.reasons)
}

// Hovering a bone on one rig picks the bone with its role on the other, both
// ways; a bone with no role, or a role the other rig lacks, picks none.
@(test)
partner_bone_maps_through_the_role :: proc(t: ^testing.T) {
	source, target := domain.mapping_empty(), domain.mapping_empty()
	// Bone indices that differ between the rigs, and one that each rig uses
	// for a different role (5: the source's calf, the target's upper arm).
	source.bones[.Upper_Arm_L], target.bones[.Upper_Arm_L] = 9, 5
	source.bones[.Calf_L], target.bones[.Calf_L] = 5, 30
	source.bones[.Clavicle_L] = 8
	testing.expect_value(t, domain.partner_bone(target, source, 5), 9)
	testing.expect_value(t, domain.partner_bone(source, target, 9), 5)
	testing.expect_value(t, domain.partner_bone(source, target, 5), 30)
	testing.expect_value(t, domain.partner_bone(target, source, 30), 5)
	testing.expect_value(t, domain.partner_bone(source, target, 8), -1)
	testing.expect_value(t, domain.partner_bone(source, target, 7), -1)
	testing.expect_value(t, domain.partner_bone(source, target, -1), -1)
}
