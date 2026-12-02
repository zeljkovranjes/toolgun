package tests

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

@(private = "file")
MIXAMO_WALK :: "/tmp/toolgun-fixtures/mixamo/mixamo_walk.fbx"

@(private = "file")
reach_options :: proc(passes: bit_set[domain.Retarget_Pass]) -> domain.Retarget_Options {
	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes = passes
	return options
}

@(private = "file")
reach_rig :: proc(t: ^testing.T, s: usecases.Services, path, engine: string) -> (rig: usecases.Retarget_Rig, ok: bool) {
	source, error := usecases.retarget_open(s, path, context.allocator, engine, images = false)
	if !testing.expectf(t, error == "", "%s: %s", path, error) {
		return
	}
	map_error: string
	rig, map_error = usecases.retarget_rig(source, usecases.retarget_presets(s))
	return rig, testing.expectf(t, map_error == "", "%s: %s", path, map_error)
}

// The s&box Human, from an install with the Citizen addon; "" for none.
@(private = "file")
human_path :: proc(s: usecases.Services) -> (path, engine: string) {
	for e in usecases.every_engine(s) {
		p := join(e.path, "addons/citizen/Assets/models/citizen_human/human.vmdl")
		if os.exists(p) {
			return p, e.path
		}
	}
	return
}

// The hips' travel along the ground from the first frame to the last, in metres.
@(private = "file")
ground_travel :: proc(rig: usecases.Retarget_Rig, clip: domain.Clip) -> f32 {
	skeleton := rig.source.skeleton
	hips := rig.mapping.bones[.Hips]
	world := make([]domain.Transform, len(skeleton.bones), context.temp_allocator)
	domain.global_pose(skeleton, clip, 0, world)
	start := world[hips].translation
	domain.global_pose(skeleton, clip, clip.frames - 1, world)
	d := world[hips].translation - start
	up := linalg.normalize(rig.profile.up)
	d -= up * linalg.dot(d, up)
	unit := skeleton.unit_meters > 0 ? skeleton.unit_meters : 1
	return linalg.length(d) * unit
}

// A clip put on its own rig through limb reach comes back as the baseline
// made it (the source's ankles are the goals), and strength 0 is the baseline.
@(test)
limb_reach_onto_the_same_rig_keeps_the_baseline :: proc(t: ^testing.T) {
	if !os.exists(MIXAMO_WALK) {
		log.info("skipped: no Mixamo walk fixture")
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	rig, ok := reach_rig(t, s, MIXAMO_WALK, "")
	if !ok {
		return
	}
	clip, clip_error := usecases.retarget_load_clip(s, rig.source, 0)
	if !testing.expect(t, clip_error == "", clip_error) {
		return
	}
	base, _ := usecases.retarget_clip(rig, rig, clip, reach_options({.Baseline}))

	options := reach_options({.Baseline, .Reach})
	options.reach.floor_contact = false
	reached, report := usecases.retarget_clip(rig, rig, clip, options)
	testing.expectf(t, report.reach.skipped == "", "skipped: %s", report.reach.skipped)
	testing.expectf(t, abs(report.reach.gain - 1) < 1e-4, "gain %f onto its own rig", report.reach.gain)

	options.reach.floor_contact = true
	options.reach.strength = 0
	unchanged, _ := usecases.retarget_clip(rig, rig, clip, options)

	worst_angle, worst_move, worst_zero: f64
	height := f64(rig.profile.height)
	for i in 0 ..< len(base.rotations) {
		worst_angle = max(worst_angle, rotation_gap(base.rotations[i], reached.rotations[i]))
		worst_move = max(worst_move, f64(linalg.length(base.translations[i] - reached.translations[i])) / height)
		worst_zero = max(worst_zero, rotation_gap(base.rotations[i], unchanged.rotations[i]), f64(linalg.length(base.translations[i] - unchanged.translations[i])) / height)
	}
	log.infof("own rig: worst %.2e rad, %.2e of the height; strength 0: %.2e", worst_angle, worst_move, worst_zero)
	testing.expectf(t, worst_angle < 2e-3, "a bone turned %f rad", worst_angle)
	testing.expectf(t, worst_move < 1e-3, "a bone moved %f of the height", worst_move)
	testing.expectf(t, worst_zero < 1e-5, "strength 0 changed the baseline by %f", worst_zero)
}

@(private = "file")
rotation_gap :: proc(a, b: quaternion128) -> f64 {
	d := conj(a) * b
	return 2 * math.asin(min(f64(linalg.length([3]f32{d.x, d.y, d.z})), 1))
}

// A Mixamo walk onto the s&box Human: the ankles follow the source's path
// scaled to the Human, no heel or ball goes under the floor, the hips travel
// as the travel mode says, and reaching wrists come closer to the source's.
@(test)
limb_reach_carries_a_mixamo_walk_onto_the_human :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	human, engine := human_path(s)
	if human == "" || !os.exists(MIXAMO_WALK) {
		log.info("skipped: no Mixamo walk fixture or s&box install")
		return
	}
	from, from_ok := reach_rig(t, s, MIXAMO_WALK, engine)
	onto, onto_ok := reach_rig(t, s, human, engine)
	if !from_ok || !onto_ok {
		return
	}
	clip, clip_error := usecases.retarget_load_clip(s, from.source, 0)
	if !testing.expect(t, clip_error == "", clip_error) {
		return
	}
	source_travel := ground_travel(from, clip)

	options := reach_options({.Baseline, .Reach})
	out, report := usecases.retarget_clip(from, onto, clip, options)
	r := report.reach
	log.infof("reach: gain %.3f, ankles %.1f -> %.1f mm from the scaled path, below the floor %.1f -> %.2f mm", r.gain, r.ankle_before, r.ankle_after, r.below_before, r.below_after)
	testing.expectf(t, r.skipped == "", "skipped: %s", r.skipped)
	testing.expectf(t, r.frames == clip.frames, "%d of %d frames", r.frames, clip.frames)
	// Knee damping keeps some FK bend, so the defaults stop short of the path.
	testing.expectf(t, r.ankle_after < r.ankle_before, "ankles %f mm from their goals, %f before", r.ankle_after, r.ankle_before)
	testing.expectf(t, r.below_after < 2, "a foot marker is %f mm under the floor", r.below_after)

	// The two-bone fit without knee damping lands the ankles on the path.
	exact := options
	exact.reach.staged = false
	exact.reach.knee_extension = 0
	exact.reach.knee_bend = 0
	_, report = usecases.retarget_clip(from, onto, clip, exact)
	log.infof("two-bone fit, no knee damping: ankles %.1f -> %.1f mm", report.reach.ankle_before, report.reach.ankle_after)
	testing.expectf(t, report.reach.ankle_after < report.reach.ankle_before * 0.25, "no knee damping: ankles %f mm from their goals, %f before", report.reach.ankle_after, report.reach.ankle_before)

	// A floor raised 3 cm: the feet are lifted onto it.
	raised := options
	raised.reach.target_floor_offset = 0.03
	_, report = usecases.retarget_clip(from, onto, clip, raised)
	log.infof("floor raised 3 cm: below the floor %.1f -> %.2f mm", report.reach.below_before, report.reach.below_after)
	testing.expectf(t, report.reach.below_before > 10, "raised floor: the baseline is only %f mm under it", report.reach.below_before)
	testing.expectf(t, report.reach.below_after < 2, "raised floor: a foot marker is %f mm under it", report.reach.below_after)
	travel := ground_travel(onto, out)
	log.infof("travel: source %.3f m, target %.3f m (x%.3f, planar %.3f)", source_travel, travel, travel / source_travel, r.planar)
	testing.expectf(t, abs(travel / source_travel - r.planar) < 0.03 * r.planar, "travel x%f, expected x%f", travel / source_travel, r.planar)

	options.reach.travel = .Source_Distance
	options.reach.travel_multiplier = 0.5
	out, report = usecases.retarget_clip(from, onto, clip, options)
	travel = ground_travel(onto, out)
	testing.expectf(t, abs(travel / source_travel - 0.5) < 0.03, "half the source's distance: x%f", travel / source_travel)

	for mode in domain.Hand_Reach_Mode {
		options = reach_options({.Baseline, .Reach})
		options.reach.hand_mode = mode
		options.reach.hands = {{1, 1}, {1, 1}}
		_, report = usecases.retarget_clip(from, onto, clip, options)
		r = report.reach
		log.infof("wrists (%v): %.1f -> %.1f mm from their goals", mode, r.wrist_before, r.wrist_after)
		testing.expectf(t, r.arms == 2, "%v: %d arms reached", mode, r.arms)
		testing.expectf(t, r.wrist_after < r.wrist_before, "%v: wrists %f mm from their goals, %f before", mode, r.wrist_after, r.wrist_before)
	}

	// The two-bone fit and a softer foot reach the floor too.
	options = reach_options({.Baseline, .Reach})
	options.reach.staged = false
	options.reach.foot_stiffness = 0.3
	_, report = usecases.retarget_clip(from, onto, clip, options)
	r = report.reach
	log.infof("guided: ankles %.1f -> %.1f mm, below the floor %.2f mm", r.ankle_before, r.ankle_after, r.below_after)
	testing.expectf(t, r.ankle_after < r.ankle_before * 0.5, "guided: ankles %f mm from their goals, %f before", r.ankle_after, r.ankle_before)
	testing.expectf(t, r.below_after < 2, "guided: a foot marker is %f mm under the floor", r.below_after)
}
