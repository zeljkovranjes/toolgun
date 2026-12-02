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

// Animals with names (Fox, Horse, Pug) and without (Quaternius's Dog, Cat and
// Wolf: Bone, Bone.001, ...): each is a quadruped with four leg slots.
@(test)
quadrupeds_get_four_leg_slots :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	files := []string{"khronos/Fox.glb", "quaternius/Dog.glb", "quaternius/Cat.glb", "quaternius/Wolf.glb", "quaternius/Horse.glb", "quaternius/Pug.glb"}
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
		profile := usecases.retarget_profile(source.skeleton, mapping)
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
