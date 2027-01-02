package tests

import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:testing"

import "../src/domain"
import "../src/formats/dmx"

// A walker: hips (the root, a metre up, travelling 1 m/s along +z with a
// sway along x), a thigh and a foot that swing at 1 Hz, Y up, 30 fps.
@(private = "file")
walker :: proc(frames: int, cycles: f32) -> (skeleton: domain.Skeleton, profile: domain.Body_Profile, clip: domain.Clip) {
	skeleton.bones = make([]domain.Bone, 3)
	skeleton.bones[0] = {name = "hips", parent = -1, rest = {translation = {0, 1, 0}, rotation = 1, scale = 1}}
	skeleton.bones[1] = {name = "thigh", parent = 0, rest = {translation = {0, -0.1, 0}, rotation = 1, scale = 1}}
	skeleton.bones[2] = {name = "foot", parent = 1, rest = {translation = {0, -0.9, 0}, rotation = 1, scale = 1}}
	skeleton.up_axis = .Y
	skeleton.unit_meters = 1
	profile = {up = {0, 1, 0}, forward = {0, 0, 1}, left = {1, 0, 0}, height = 1}
	profile.limbs = make([]domain.Limb, 1)
	leg := make([]int, 2)
	leg[0], leg[1] = 1, 2
	profile.limbs[0] = {role = .Leg, slot = "left", chain = {bones = leg}, contact_bone = 2, contact = domain.DEFAULT_CONTACT}
	clip = {name = "walk", fps = 30, frames = frames, bone_count = 3}
	clip.translations = make([][3]f32, frames * 3)
	clip.rotations = make([]quaternion128, frames * 3)
	clip.scales = make([][3]f32, frames * 3)
	for f in 0 ..< frames {
		t := f32(f) / 30
		phase := 2 * math.PI * cycles * f32(f) / f32(frames - 1)
		clip.translations[f * 3 + 0] = {0.05 * math.sin(phase), 1, t}
		clip.translations[f * 3 + 1] = {0, -0.1, 0}
		clip.translations[f * 3 + 2] = {0, -0.9, 0}
		clip.rotations[f * 3 + 0] = 1
		clip.rotations[f * 3 + 1] = linalg.quaternion_angle_axis_f32(0.5 * math.sin(phase), {1, 0, 0})
		clip.rotations[f * 3 + 2] = 1
		for b in 0 ..< 3 {
			clip.scales[f * 3 + b] = 1
		}
	}
	return
}

// The playback threshold is model-space distance per second. A planted
// foot sweeping backwards must give the same answer as a travelling root.
@(test)
stride_speed_tracks_scale_on_moving_and_in_place_rigs :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for k in ([?]f32{0.5, 1, 2}) {
		skeleton, profile, clip := walker(31, 1)
		profile.height *= k
		for &b in skeleton.bones {
			b.rest.translation *= k
		}
		for treadmill in ([?]bool{false, true}) {
			for f in 0 ..< clip.frames {
				for b in 0 ..< 3 {
					clip.rotations[f * 3 + b] = 1
					clip.translations[f * 3 + b] = skeleton.bones[b].rest.translation
				}
				travel := k * f32(f) / clip.fps
				if treadmill {
					clip.translations[f * 3 + 1].z = -travel
				} else {
					clip.translations[f * 3].z = travel
					clip.translations[f * 3 + 1].z = travel * 0.75
				}
			}
			m := domain.classify_motion(skeleton, profile, 0, clip, domain.DEFAULT_FOOT_CONTACTS)
			testing.expectf(t, abs(m.speed - k) < 1e-4, "scale %v, in place %v: measured %v m/s", k, treadmill, m.speed)
			testing.expect_value(t, m.kind, domain.Motion_Kind.Walk)
		}
	}
}

// A loop made seamless ends in the pose it starts with, and its root
// carries on travelling: the travel is not blended back to the start.
@(test)
a_looped_clip_ends_where_it_starts_and_keeps_travelling :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	skeleton, profile, clip := walker(31, 0.95)
	options := domain.DEFAULT_FINISH
	options.root_motion, options.ground = .Keep, false
	out, report := domain.finish_clip(skeleton, profile, 0, clip, options)
	testing.expect(t, report.loopable, "a clip 0.95 of a cycle long loops")
	testing.expect(t, report.looping)
	testing.expect(t, report.seam_degrees_before > 1, "its ends differ before")
	testing.expectf(t, domain.rotation_degrees(out.rotations[1], out.rotations[30 * 3 + 1]) < 0.05, "the thigh ends as it starts, %v", domain.rotation_degrees(out.rotations[1], out.rotations[30 * 3 + 1]))
	travel := out.translations[30 * 3].z - out.translations[0].z
	testing.expectf(t, abs(travel - 1) < 1e-4, "the hips still travel 1 m, not %v", travel)
	// Frames before the blend are untouched.
	testing.expect(t, out.rotations[3 + 1] == clip.rotations[3 + 1])
}

// In place takes the travel out and keeps the sway of each stride.
@(test)
in_place_keeps_the_sway_and_drops_the_travel :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	skeleton, profile, clip := walker(91, 3)
	options := domain.DEFAULT_FINISH
	options.root_motion, options.ground, options.loop = .In_Place, false, .Off
	options.in_place_window = 1
	out, report := domain.finish_clip(skeleton, profile, 0, clip, options)
	testing.expect(t, report.root_motion == .In_Place)
	lo, hi: [3]f32 = max(f32), min(f32)
	for f in 0 ..< out.frames {
		lo = linalg.min(lo, out.translations[f * 3])
		hi = linalg.max(hi, out.translations[f * 3])
	}
	testing.expectf(t, hi.z - lo.z < 0.02, "3 m of travel is gone, %v m left", hi.z - lo.z)
	testing.expectf(t, hi.x - lo.x > 0.09, "the 10 cm sway stays, %v", hi.x - lo.x)
}

// Keys reduced and written to a DMX read back as the clip, within the
// tolerance, with far fewer keys where the motion is a straight line.
@(test)
reduced_keys_read_back_within_tolerance :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	skeleton, _, clip := walker(121, 2)
	// No sway: the hips' path is a straight line.
	for f in 0 ..< clip.frames {
		clip.translations[f * 3].x = 0
	}
	keys, kept, total := domain.reduce_keys(clip, 0.1, 0.0005)
	testing.expect_value(t, len(keys[0]), 2)
	testing.expect_value(t, len(keys[4]), 2)
	testing.expect(t, kept < total / 2)
	data := dmx.write_animation(skeleton, clip, "walk", keys = keys)
	full := dmx.write_animation(skeleton, clip, "walk")
	testing.expect(t, len(data) < len(full))
	back, _, error := dmx.read_clip(data, 0)
	testing.expect_value(t, error, "")
	testing.expect_value(t, back.frames, clip.frames)
	for f in 0 ..< clip.frames {
		for b in 0 ..< 3 {
			o := f * 3 + b
			testing.expectf(t, linalg.length(back.translations[o] - clip.translations[o]) < 0.0006, "frame %d bone %d moved", f, b)
			testing.expectf(t, domain.rotation_degrees(back.rotations[o], clip.rotations[o]) < 0.12, "frame %d bone %d turned", f, b)
		}
	}
}

// Cuts named on the clip as it is all land on the frames named, however
// they overlap.
@(test)
several_cuts_remove_the_frames_they_name :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	_, _, clip := walker(60, 1)
	// Each frame's number in its hips' height.
	for f in 0 ..< clip.frames {
		clip.translations[f * 3].y = f32(f)
	}
	ordered := domain.ordered_cuts({{first = 15, last = 30, cut = true}, {first = 40, last = 50, cut = true}, {first = 10, last = 20, cut = true}})
	testing.expect_value(t, len(ordered), 2)
	for range in ordered {
		ok: bool
		clip, ok = domain.trim_clip(clip, range)
		testing.expect(t, ok)
	}
	testing.expect_value(t, clip.frames, 60 - 21 - 11)
	for f in 0 ..< clip.frames {
		frame := int(clip.translations[f * 3].y)
		testing.expectf(t, (frame < 10 || frame > 30) && (frame < 40 || frame > 50), "frame %d was cut", frame)
	}
	pieces := domain.pieces_at_markers(100, {60, 30}, {"Walk_N", "", "Run_N"}, "take")
	testing.expect_value(t, len(pieces), 3)
	testing.expect(t, pieces[0] == {0, 29, "Walk_N"} && pieces[1] == {30, 59, "take_2"} && pieces[2] == {60, 99, "Run_N"})
}

// Trims and cuts made one after another (as the clip editor's undo history
// held them) become one trim and its cuts, as --trim and --cut give them,
// which leave the same frames and come back unchanged through ordered_cuts;
// split markers follow the frames kept.
@(test)
kept_frames_round_trip_through_trim_and_cuts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	// Keep 10-89, then cut 5-9 of that (15-19), then 50-59 of what is left (65-74).
	sequence := []domain.Frame_Range{{first = 10, last = 89}, {first = 5, last = 9, cut = true}, {first = 50, last = 59, cut = true}}
	kept := domain.kept_frames(100, sequence)
	for k, f in kept {
		testing.expectf(t, k == (f >= 10 && f <= 89 && (f < 15 || f > 19) && (f < 65 || f > 74)), "frame %d kept %v", f, k)
	}
	edits := domain.edits_for_kept(kept)
	testing.expect_value(t, len(edits), 3)
	testing.expect(t, edits[0] == {first = 10, last = 89})
	testing.expect(t, edits[1] == {first = 55, last = 64, cut = true} && edits[2] == {first = 5, last = 9, cut = true})
	// The CLI orders the cuts the same way.
	reordered := domain.ordered_cuts(edits[1:])
	testing.expect(t, len(reordered) == 2 && reordered[0] == edits[1] && reordered[1] == edits[2])

	_, _, clip := walker(100, 1)
	for f in 0 ..< clip.frames {
		clip.translations[f * 3].y = f32(f)
	}
	for range in edits {
		ok: bool
		clip, ok = domain.trim_clip(clip, range)
		testing.expect(t, ok)
	}
	at := 0
	for k, f in kept {
		if k {
			testing.expect_value(t, int(clip.translations[at * 3].y), f)
			at += 1
		}
	}
	testing.expect_value(t, clip.frames, at)

	// The whole clip needs no edit; a refused cut changes nothing.
	testing.expect_value(t, len(domain.edits_for_kept(domain.kept_frames(40, {{first = 0, last = 39, cut = true}}))), 0)
	testing.expect_value(t, domain.kept_frame(kept, 0), 10)
	testing.expect_value(t, domain.kept_frame(kept, 5), 20)
	testing.expect_value(t, domain.kept_frame(kept, 70), -1)

	// Markers at 5 (before the first kept frame), 17 (cut: the next kept is
	// 20), 20 (where 17 went), 40 and 95 (past the last kept).
	markers := domain.markers_on_kept(kept, {5, 17, 20, 40, 95})
	testing.expect(t, markers[0] == -1 && markers[1] == 5 && markers[2] == -1 && markers[3] == 25 && markers[4] == -1)
}

// Twice as fast is half as many frames; reversed starts where it ended.
@(test)
retimed_and_reversed_clips_keep_their_ends :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	_, _, clip := walker(31, 1)
	fast := domain.resample_clip(clip, 30, 2)
	testing.expect_value(t, fast.frames, 16)
	testing.expect(t, fast.translations[15 * 3] == clip.translations[30 * 3])
	smooth := domain.resample_clip(clip, 60, 1)
	testing.expect_value(t, smooth.frames, 61)
	testing.expect(t, linalg.length(smooth.translations[2 * 3] - clip.translations[1 * 3]) < 1e-6)
	back := domain.reverse_clip(clip)
	testing.expect(t, back.translations[0] == clip.translations[30 * 3])
}

// A punch ends in the stance it starts from, but it is one move: only a clip
// that keeps moving, or says so, loops.
@(test)
a_punch_back_to_its_stance_is_no_loop :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	skeleton, profile, clip := walker(31, 1)
	options := domain.DEFAULT_FINISH
	options.root_motion, options.ground = .Keep, false
	clip.name = "take"
	_, steps := domain.finish_clip(skeleton, profile, 0, clip, options)
	testing.expect(t, steps.looping, "a cycle of a walk loops")
	// A little sway all through it, and the punch in four frames.
	for f in 0 ..< clip.frames {
		clip.translations[f * 3] = clip.translations[0]
		out := f > 10 && f < 16 ? 1 - abs(f32(f) - 13) / 3 : 0
		sway := .01 * math.sin(f32(f) * math.TAU / 30)
		clip.rotations[f * 3 + 1] = linalg.quaternion_angle_axis_f32(sway + 1.4 * out, {1, 0, 0})
		clip.rotations[f * 3 + 2] = linalg.quaternion_angle_axis_f32(sway - out, {1, 0, 0})
	}
	_, punch := domain.finish_clip(skeleton, profile, 0, clip, options)
	testing.expect(t, !punch.looping && !domain.clip_loops(skeleton, clip), "a punch does not")
	options.loop = .On
	_, asked := domain.finish_clip(skeleton, profile, 0, clip, options)
	testing.expect(t, asked.looping, "unless it is asked for")
	clip.name = "Punch_Loop"
	testing.expect(t, domain.clip_loops(skeleton, clip), "or its name says so")
}
