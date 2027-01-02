package tests

import "core:fmt"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/model"
import "../src/usecases"

// How far short of the stride a retarget whose root motion is off travels.
@(private = "file")
STRIDE_ERROR :: 0.92

// A walk put on a copy of its own rig scaled by k: every bone k times longer
// but the hips' travel scaled by STRIDE_ERROR k, so the feet slide. The scaled
// rig, its profile, the sliding clip, and the source's contacts.
@(private = "file")
Scaled_Walk :: struct {
	target:   domain.Skeleton,
	profile:  domain.Body_Profile,
	clip:     domain.Clip,
	contacts: domain.Foot_Contacts,
	frames:   int,
}

@(private = "file")
scaled_walk :: proc(t: ^testing.T, file, clip_name: string, k: f32) -> (walk: Scaled_Walk, ok: bool) {
	path := fmt.aprintf("/tmp/toolgun-fixtures/%s", file)
	if !os.exists(path) {
		return
	}
	s := adapters.os_services()
	source, error := usecases.retarget_open(s, path, images = false)
	if !testing.expectf(t, error == "", "%s: %s", file, error) {
		return
	}
	index := -1
	for c, i in source.clips {
		if c.name == clip_name {
			index = i
		}
	}
	if !testing.expectf(t, index >= 0, "%s: no clip %s", file, clip_name) {
		return
	}
	clip, clip_error := usecases.retarget_load_clip(s, source, index)
	if !testing.expectf(t, clip_error == "", "%s", clip_error) {
		return
	}
	mapping, _ := usecases.retarget_detect(s, source.skeleton, nil)
	source_profile := usecases.retarget_profile(source, mapping)
	walk.contacts = domain.detect_foot_contacts(source.skeleton, clip, source_profile, domain.DEFAULT_FOOT_CONTACTS)
	walk.frames = clip.frames

	target := source.skeleton
	target.bones = make([]domain.Bone, len(target.bones))
	copy(target.bones, source.skeleton.bones)
	if target.unit_meters == 0 {
		target.unit_meters = 1
	}
	for &b in target.bones {
		b.rest.translation *= k
	}
	walk.target = target
	walk.profile = domain.build_profile(target, mapping)

	// Bone lengths scaled; the hips travel 8% short.
	out := clip
	out.translations = make([][3]f32, len(clip.translations))
	for v, i in clip.translations {
		out.translations[i] = v * k
	}
	out.rotations = clip.rotations
	hips := mapping.bones[.Hips]
	if hips < 0 {
		hips = walk.profile.trunk[0].bones[0]
	}
	world := make([]domain.Transform, len(target.bones))
	domain.global_pose(target, out, 0, world)
	start := world[hips].translation
	up := walk.profile.up
	for f in 0 ..< out.frames {
		domain.global_pose(target, out, f, world)
		travel := world[hips].translation - start
		travel -= up * (travel.x * up.x + travel.y * up.y + travel.z * up.z)
		shift := travel * (STRIDE_ERROR - 1)
		if parent := target.bones[hips].parent; parent >= 0 {
			inverse := model.transform_inverse(world[parent])
			shift = model.rotate(inverse.rotation, inverse.scale * shift)
		}
		out.translations[f * out.bone_count + hips] += shift
	}
	walk.clip = out
	return walk, true
}

@(private = "file")
expect_pinned :: proc(t: ^testing.T, name: string, walk: ^Scaled_Walk, legs: int) {
	report := domain.foot_contacts(walk.target, walk.profile, walk.contacts, walk.frames, &walk.clip, domain.DEFAULT_FOOT_CONTACTS)
	log.infof("%s: %d contacts on %d legs, slide %.1f -> %.2f mm per contact, pin error %.2f mm, below ground %.1f -> %.2f mm, hips drop %.4f", name, report.contacts, report.legs_with_contact, report.slide_before, report.slide_after, report.pin_error, report.below_before, report.below_after, report.hips_drop)
	testing.expectf(t, report.legs_with_contact == legs, "%s: %d of %d legs planted", name, report.legs_with_contact, legs)
	testing.expectf(t, report.pin_error < 5, "%s: a planted foot is %.2f mm from its pin", name, report.pin_error)
	testing.expectf(t, report.below_after < 5, "%s: a foot is %.2f mm below the ground", name, report.below_after)
	testing.expectf(t, report.slide_after < report.slide_before, "%s: slide %.2f mm, was %.2f", name, report.slide_after, report.slide_before)
}

// A walk on a taller and a shorter copy of its rig keeps planted feet on
// their pins and above the ground.
@(test)
a_walk_on_a_taller_or_shorter_rig_keeps_its_feet_planted :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	for k in ([]f32{1.25, 0.8}) {
		walk, ok := scaled_walk(t, "quaternius/ual/UAL1_Standard.fbx", "Armature|Walk_Loop", k)
		if !ok {
			return
		}
		expect_pinned(t, fmt.tprintf("walk x%.2f", k), &walk, 2)
	}
}

// An animal walking in place plants all four feet, moving with the ground.
@(test)
a_quadruped_walk_pins_four_feet :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	walk, ok := scaled_walk(t, "quaternius/Wolf.glb", "Walking", 1.2)
	if !ok {
		return
	}
	for leg in walk.contacts.legs {
		testing.expectf(t, len(leg.heel) + len(leg.ball) > 0, "wolf: no contact on %s", leg.slot)
	}
	expect_pinned(t, "wolf x1.20", &walk, 4)
}

// A Mixamo walk (three.js's Soldier) carried onto the s&box Human through the
// pipeline's baseline and foot contacts: planted feet hold their pins and
// stay above the ground. Skipped without the fixtures or an s&box install.
@(test)
a_mixamo_walk_on_the_sbox_human_keeps_its_feet_planted :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	source_path := "/tmp/toolgun-fixtures/threejs/gltf/Soldier.glb"
	human_path := "/tmp/toolgun-fixtures/humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/kv3/citizen_human_male.vmdl"
	s := adapters.os_services()
	engine := engine_with_citizen(s)
	if !os.exists(source_path) || !os.exists(human_path) || engine == "" {
		return
	}
	source, error := usecases.retarget_open(s, source_path, images = false)
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	human, human_error := usecases.retarget_open(s, human_path, images = false, engine_path = engine)
	if !testing.expectf(t, human_error == "", "%s", human_error) {
		return
	}
	index := -1
	for c, i in source.clips {
		if c.name == "Walk" {
			index = i
		}
	}
	if !testing.expect(t, index >= 0, "Soldier has no Walk") {
		return
	}
	clip, clip_error := usecases.retarget_load_clip(s, source, index)
	if !testing.expectf(t, clip_error == "", "%s", clip_error) {
		return
	}
	presets := usecases.retarget_presets(s)
	from, _ := usecases.retarget_rig(source, presets)
	onto, _ := usecases.retarget_rig(human, presets)
	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes = {.Baseline, .Foot_Contacts}
	_, report := usecases.retarget_clip(from, onto, clip, options)
	r := report.foot_contacts
	log.infof("Soldier Walk -> s&box Human: %d contacts on %d legs, slide %.2f -> %.2f mm per contact, pin error %.2f mm, below ground %.2f -> %.2f mm", r.contacts, r.legs_with_contact, r.slide_before, r.slide_after, r.pin_error, r.below_before, r.below_after)
	testing.expect_value(t, r.legs_with_contact, 2)
	testing.expectf(t, r.pin_error < 5, "a planted foot is %.2f mm from its pin", r.pin_error)
	testing.expectf(t, r.below_after < 5, "a foot is %.2f mm below the ground", r.below_after)
	testing.expectf(t, r.slide_after < r.slide_before, "slide %.2f mm, was %.2f", r.slide_after, r.slide_before)
}

// A walk that loops still loops: a foot planted across the clip's ends was
// pinned at each on its own, and the legs came out 60 degrees apart.
@(test)
a_looping_walk_still_loops_with_its_feet_pinned :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	source_path := "/tmp/toolgun-fixtures/quaternius/ual/UAL1_Standard.fbx"
	target_path := "/tmp/toolgun-fixtures/threejs/gltf/Soldier.glb"
	if !os.exists(source_path) || !os.exists(target_path) {
		return
	}
	s := adapters.os_services()
	source, error := usecases.retarget_open(s, source_path, images = false)
	testing.expect_value(t, error, "")
	target, target_error := usecases.retarget_open(s, target_path, images = false)
	testing.expect_value(t, target_error, "")
	index := -1
	for c, i in source.clips {
		if c.name == "Armature|Walk_Loop" {
			index = i
		}
	}
	if !testing.expect(t, index >= 0, "no Walk_Loop") {
		return
	}
	clip, clip_error := usecases.retarget_load_clip(s, source, index)
	testing.expect_value(t, clip_error, "")
	presets := usecases.retarget_presets(s)
	from, _ := usecases.retarget_rig(source, presets)
	onto, _ := usecases.retarget_rig(target, presets)
	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes = {.Baseline, .Foot_Contacts}
	out, report := usecases.retarget_clip(from, onto, clip, options)
	testing.expect_value(t, report.foot_contacts.legs_with_contact, 2)
	testing.expectf(t, report.foot_contacts.pin_error < 5, "a planted foot is %.2f mm from its pin", report.foot_contacts.pin_error)
	apart, _ := domain.loop_seam(target.skeleton, out, -1, {}, true)
	testing.expectf(t, apart < 3, "the ends are %.1f degrees apart", apart)
}

// A rig whose rest is off the clip's floor (a CMU BVH: hips at the origin,
// the clip standing on y = 0) retargeted onto itself keeps its height: the
// ground is where its planted feet stand, not its rest's feet. Skipped
// without the fixture.
@(test)
a_rest_off_the_floor_keeps_the_clip_on_its_floor :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	path := "/tmp/toolgun-fixtures/two/cmu/21_11.bvh"
	if !os.exists(path) {
		return
	}
	s := adapters.os_services()
	source, error := usecases.retarget_open(s, path, images = false)
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	clip, clip_error := usecases.retarget_load_clip(s, source, 0)
	if !testing.expectf(t, clip_error == "", "%s", clip_error) {
		return
	}
	presets := usecases.retarget_presets(s)
	rig, _ := usecases.retarget_rig(source, presets)
	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes = {.Baseline, .Foot_Contacts}
	options.mend_own = true
	_, report := usecases.retarget_clip(rig, rig, clip, options)
	r := report.foot_contacts
	log.infof("21_11 onto itself: %d contacts on %d legs, hips drop %.3f units, pin error %.2f mm, below ground %.2f -> %.2f mm", r.contacts, r.legs_with_contact, r.hips_drop, r.pin_error, r.below_before, r.below_after)
	testing.expectf(t, r.legs_with_contact == 2, "%d legs planted", r.legs_with_contact)
	testing.expectf(t, r.hips_drop < 0.05 * rig.profile.height, "the hips dropped %.2f units of %.1f", r.hips_drop, rig.profile.height)
	testing.expectf(t, r.pin_error < 5, "a planted foot is %.2f mm from its pin", r.pin_error)
}
