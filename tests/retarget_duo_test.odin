package tests

import "core:fmt"
import "core:log"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

// Two-person mocap from CMU (subjects 20 and 21 high-five while walking past
// each other; 22 and 23 hold hands as they walk), two BVH files that play in
// sync in one capture volume. Kept out of git; the tests skip without them.
@(private = "file")
DUO_FIXTURES :: "/tmp/toolgun-fixtures/two/cmu"

@(private = "file")
duo_paths :: proc(a, b: string) -> (pa, pb: string, ok: bool) {
	pa = fmt.aprintf("%s/%s.bvh", DUO_FIXTURES, a)
	pb = fmt.aprintf("%s/%s.bvh", DUO_FIXTURES, b)
	return pa, pb, os.exists(pa) && os.exists(pb)
}

// Both slots set up onto themselves (the source as target).
@(private = "file")
duo_self_setup :: proc(t: ^testing.T, a, b: string, options: domain.Retarget_Options) -> (setup: usecases.Duo_Setup, ok: bool) {
	pa, pb, found := duo_paths(a, b)
	if !found {
		return
	}
	request := usecases.Duo_Request {
		options = options,
		duo     = domain.DEFAULT_DUO,
	}
	request.slots[.A] = {source = pa, target = pa}
	request.slots[.B] = {source = pb, target = pb}
	error: string
	setup, error = usecases.retarget_duo_setup(adapters.os_services(), request)
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	return setup, true
}

// Slot side's target replaced by a copy of its source rig, every bone k
// times longer.
@(private = "file")
duo_scale_target :: proc(setup: ^usecases.Duo_Setup, side: domain.Duo_Side, k: f32) {
	slot := &setup.slots[side]
	scaled := slot.from.source
	scaled.skeleton.bones = make([]domain.Bone, len(slot.from.source.skeleton.bones))
	copy(scaled.skeleton.bones, slot.from.source.skeleton.bones)
	for &b in scaled.skeleton.bones {
		b.rest.translation *= k
	}
	scaled.standing = {}
	slot.onto = usecases.retarget_rig_mapped(scaled, slot.from.mapping, slot.from.preset, setup.presets)
	slot.identity = false
}

// Every joint's model-space position at every frame of clip on skeleton.
@(private = "file")
joint_paths :: proc(skeleton: domain.Skeleton, clip: domain.Clip) -> [][3]f32 {
	n := len(skeleton.bones)
	out := make([][3]f32, clip.frames * n)
	world := make([]domain.Transform, n)
	for f in 0 ..< clip.frames {
		domain.global_pose(skeleton, clip, f, world)
		for w, i in world {
			out[f * n + i] = w.translation
		}
	}
	return out
}

@(private = "file")
largest_gap :: proc(a, b: [][3]f32) -> (largest: f32) {
	for p, i in a {
		largest = max(largest, linalg.length(p - b[i]))
	}
	return
}

// Test 1: two characters retargeted onto themselves come back unchanged.
@(test)
two_characters_onto_themselves_come_back_unchanged :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	setup, ok := duo_self_setup(t, "20_11", "21_11", domain.DEFAULT_RETARGET_OPTIONS)
	if !ok {
		return
	}
	job := usecases.retarget_duo_job(&setup, domain.DEFAULT_DUO)
	clips, report := domain.duo_run(&job)
	for side in domain.Duo_Side {
		slot := &job.slots[side]
		testing.expectf(t, slot.identity, "slot %v is its own target", side)
		before := joint_paths(slot.job.source, slot.job.source_clip)
		after := joint_paths(slot.job.target, clips[side])
		gap := largest_gap(before, after)
		log.infof("slot %v onto itself: largest joint move %.6f units over %d frames", side, gap, clips[side].frames)
		testing.expectf(t, gap < 1e-3, "slot %v: a joint moved %.6f units", side, gap)
	}
	testing.expect_value(t, report.world.scale, 1)
}

// Part A: both characters on copies of their rigs 1.25 times bigger stand
// 1.25 times as far apart, every frame, and walk 1.25 times as far.
@(test)
two_bigger_characters_keep_the_shared_world :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes = {.Baseline}
	setup, ok := duo_self_setup(t, "20_11", "21_11", options)
	if !ok {
		return
	}
	k: f32 = 1.25
	for side in domain.Duo_Side {
		duo_scale_target(&setup, side, k)
	}
	job := usecases.retarget_duo_job(&setup, domain.DEFAULT_DUO)
	clips, report := domain.duo_run(&job)
	testing.expectf(t, abs(report.world.scale - k) < 1e-3, "shared scale %.4f, want %.2f", report.world.scale, k)
	hips: [domain.Duo_Side][2]int
	for side in domain.Duo_Side {
		hips[side] = {domain.duo_hips(job.slots[side].job.source_mapping, job.slots[side].job.source_profile), domain.duo_hips(job.slots[side].job.target_mapping, job.slots[side].job.target_profile)}
	}
	worst: f32
	frames := clips[.A].frames
	sources, targets: [domain.Duo_Side][][3]f32
	for side in domain.Duo_Side {
		sources[side] = joint_paths(job.slots[side].job.source, job.slots[side].job.source_clip)
		targets[side] = joint_paths(job.slots[side].job.target, clips[side])
	}
	for f in 0 ..< frames {
		ns, nt := len(job.slots[.A].job.source.bones), len(job.slots[.A].job.target.bones)
		apart_s := sources[.B][f * len(job.slots[.B].job.source.bones) + hips[.B][0]] - sources[.A][f * ns + hips[.A][0]]
		apart_t := targets[.B][f * len(job.slots[.B].job.target.bones) + hips[.B][1]] - targets[.A][f * nt + hips[.A][1]]
		worst = max(worst, linalg.length(apart_t - apart_s * k) / max(linalg.length(apart_s * k), 1e-6))
	}
	log.infof("bigger pair: worst error of the hips' offset %.4f%%", worst * 100)
	testing.expectf(t, worst < 0.01, "the hips' offset is off by %.2f%%", worst * 100)
}

// A file holding two skeletons splits into two tracks, each a character of its own.
@(test)
a_file_with_two_skeletons_splits_into_two_characters :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	bones := []domain.Bone {
		{name = "scene", parent = -1, rest = domain.TRANSFORM_IDENTITY},
	}
	all := make([dynamic]domain.Bone)
	append(&all, ..bones)
	for c in 0 ..< 2 {
		top := len(all)
		append(&all, domain.Bone{name = c == 0 ? "a_hips" : "b_hips", parent = 0, rest = domain.TRANSFORM_IDENTITY})
		for i in 0 ..< 20 {
			append(&all, domain.Bone{name = fmt.aprintf("%d_%d", c, i), parent = i == 0 ? top : len(all) - 1, rest = domain.TRANSFORM_IDENTITY})
		}
	}
	skeleton := domain.Skeleton {
		bones = all[:],
	}
	tracks := domain.skeleton_tracks(skeleton)
	if !testing.expect_value(t, len(tracks), 2) {
		return
	}
	testing.expect_value(t, tracks[0].name, "a_hips")
	testing.expect_value(t, tracks[1].name, "b_hips")
	b := domain.track_skeleton(skeleton, tracks[1])
	testing.expect_value(t, len(b.bones), 22)
	testing.expect_value(t, b.bones[0].name, "scene")
	testing.expect_value(t, b.bones[1].parent, 0)
	testing.expect_value(t, b.bones[2].parent, 1)
	one := domain.track_skeleton(skeleton, tracks[0])
	testing.expect_value(t, len(domain.skeleton_tracks(one)), 1)
}

// Part B: the contacts found on the source.
@(private = "file")
duo_contacts_of :: proc(t: ^testing.T, a, b: string) -> (contacts: []domain.Duo_Contact, frames: int, ok: bool) {
	setup, found := duo_self_setup(t, a, b, domain.DEFAULT_RETARGET_OPTIONS)
	if !found {
		return
	}
	job := usecases.retarget_duo_job(&setup, domain.DEFAULT_DUO)
	return domain.detect_duo_contacts(&job, domain.DEFAULT_DUO_CONTACTS), job.slots[.A].job.source_clip.frames, true
}

// A high-five in passing is one brief touch of the right hands; two people
// walking hand in hand hold hands nearly all the way.
@(test)
contacts_between_two_characters_are_found_on_the_source :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	five, _, ok := duo_contacts_of(t, "20_11", "21_11")
	if !ok {
		return
	}
	hands := 0
	for c in five {
		log.infof("high-five: A %s - B %s, frames %d-%d", domain.DUO_PART_NAMES[c.a], domain.DUO_PART_NAMES[c.b], c.first, c.last)
		if c.a == .Hand_R && c.b == .Hand_R {
			hands += 1
			testing.expectf(t, c.last - c.first + 1 <= 30, "the high-five lasts %d frames", c.last - c.first + 1)
		}
	}
	testing.expect_value(t, hands, 1)

	held, frames, held_ok := duo_contacts_of(t, "22_08", "23_08")
	if !held_ok {
		return
	}
	longest := 0
	for c in held {
		if c.a == .Hand_R && c.b == .Hand_L {
			longest = max(longest, c.last - c.first + 1)
		}
	}
	log.infof("hand in hand: right hand on left hand for %d of %d frames", longest, frames)
	testing.expectf(t, longest > frames * 9 / 10, "hands held %d of %d frames", longest, frames)
}

// Two characters far apart never touch.
@(test)
characters_far_apart_have_no_contact :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	setup, ok := duo_self_setup(t, "20_11", "21_11", domain.DEFAULT_RETARGET_OPTIONS)
	if !ok {
		return
	}
	// B walks 100 heights to the side.
	b := &setup.slots[.B]
	hips := domain.duo_hips(b.from.mapping, b.from.profile)
	moved := b.clip
	moved.translations = make([][3]f32, len(b.clip.translations))
	copy(moved.translations, b.clip.translations)
	for f in 0 ..< moved.frames {
		moved.translations[f * moved.bone_count + hips] += b.from.profile.left * b.from.profile.height * 100
	}
	b.clip = moved
	job := usecases.retarget_duo_job(&setup, domain.DEFAULT_DUO)
	testing.expect_value(t, len(domain.detect_duo_contacts(&job, domain.DEFAULT_DUO_CONTACTS)), 0)
}
