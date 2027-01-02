package tests

import "core:fmt"
import "core:log"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:testing"
import "core:time"

import "../src/adapters"
import "../src/domain"
import "../src/formats/model"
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
// times longer (arms times arms more), standing on the floor.
@(private = "file")
duo_scale_target :: proc(setup: ^usecases.Duo_Setup, side: domain.Duo_Side, k: f32, arms: f32 = 1) {
	slot := &setup.slots[side]
	scaled := slot.from.source
	scaled.skeleton.bones = make([]domain.Bone, len(slot.from.source.skeleton.bones))
	copy(scaled.skeleton.bones, slot.from.source.skeleton.bones)
	for &b in scaled.skeleton.bones {
		b.rest.translation *= k
	}
	for role in ([]domain.Role{.Forearm_L, .Hand_L, .Forearm_R, .Hand_R}) {
		if b := slot.from.mapping.bones[role]; b >= 0 {
			scaled.skeleton.bones[b].rest.translation *= arms
		}
	}
	// Standing on the floor at rest, as an s&box armature does (a BVH rests
	// with its hips at the origin).
	rest := make([]domain.Transform, len(scaled.skeleton.bones))
	model.rest_world(scaled.skeleton, rest)
	up := slot.from.profile.up
	floor := max(f32)
	for w in rest {
		floor = min(floor, linalg.dot(w.translation, up))
	}
	scaled.skeleton.bones[0].rest.translation -= up * floor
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
	for mode in domain.Duo_Mode {
		options := domain.DEFAULT_DUO
		options.mode = mode
		job := usecases.retarget_duo_job(&setup, options)
		clips, report := domain.duo_run(&job)
		identity_unchanged(t, &job, clips, report, mode)
	}
}

@(private = "file")
identity_unchanged :: proc(t: ^testing.T, job: ^domain.Duo_Job, clips: [domain.Duo_Side]domain.Clip, report: domain.Duo_Report, mode: domain.Duo_Mode) {
	for side in domain.Duo_Side {
		slot := &job.slots[side]
		testing.expectf(t, slot.identity, "slot %v is its own target", side)
		before := joint_paths(slot.job.source, slot.job.source_clip)
		after := joint_paths(slot.job.target, clips[side])
		gap := largest_gap(before, after)
		log.infof("%v mode, slot %v onto itself: largest joint move %.6f units over %d frames", mode, side, gap, clips[side].frames)
		testing.expectf(t, gap < 1e-3, "slot %v: a joint moved %.6f units", side, gap)
	}
	testing.expect_value(t, report.world.scale, 1)
	log.infof("onto themselves: %v", report.point)
}

// Part A: both characters on copies of their rigs 1.25 times bigger stand
// 1.25 times as far apart along the ground, every frame.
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
		// Along the ground: each character stands on its own feet.
		up := job.slots[.A].job.source_profile.up
		apart_s -= up * linalg.dot(apart_s, up)
		apart_t -= up * linalg.dot(apart_t, up)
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

// Arms with all their fingers are big, but they are not two characters.
@(test)
retarget_duo_fingers_are_one_character :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	bones := make([dynamic]domain.Bone)
	chain :: proc(bones: ^[dynamic]domain.Bone, parent, count: int) -> int {
		at := parent
		for _ in 0 ..< count {
			append(bones, domain.Bone{name = fmt.tprintf("bone_%d", len(bones)), parent = at, rest = domain.TRANSFORM_IDENTITY})
			at = len(bones) - 1
		}
		return at
	}
	hips := chain(&bones, -1, 1)
	_ = chain(&bones, hips, 4)
	_ = chain(&bones, hips, 4)
	chest := chain(&bones, hips, 3)
	_ = chain(&bones, chest, 3)
	for _ in 0 ..< 2 {
		hand := chain(&bones, chest, 4)
		for _ in 0 ..< 5 {
			_ = chain(&bones, hand, 4)
		}
	}
	testing.expect_value(t, len(domain.skeleton_tracks({bones = bones[:]})), 1)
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

// Test 2: a high-five between two same-size characters still connects when
// one target is 20% shorter: over the contact the hands keep the source's
// gap, surface to surface, to within a hundredth of an inch-sized unit.
@(test)
a_high_five_connects_when_one_target_is_shorter :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	setup, ok := duo_self_setup(t, "20_11", "21_11", domain.DEFAULT_RETARGET_OPTIONS)
	if !ok {
		return
	}
	duo_scale_target(&setup, .B, 0.8)
	job := usecases.retarget_duo_job(&setup, domain.DEFAULT_DUO)
	_, report := domain.duo_run(&job)
	p := report.point
	h := job.slots[.B].job.target_profile.height
	log.infof("high-five, B 20%% shorter: %d contacts, miss %.4f -> %.4f (worst %.4f) units, height %.2f; lean %d, crouch %d, shift %d frames", p.contacts, p.miss_before, p.miss_after, p.worst_after, h, p.leaned, p.crouched, p.shifted)
	hands := false
	for c in report.contacts {
		hands ||= c.a == .Hand_R && c.b == .Hand_R
	}
	testing.expect(t, hands, "the high-five is found")
	testing.expectf(t, p.miss_before > 0.02 * h, "the shorter B already met A's hand (miss %.4f)", p.miss_before)
	testing.expectf(t, p.worst_after < 0.005 * h, "the hands miss by %.4f units", p.worst_after)
}

// Test 3: no hand passes through the other character's body, holding hands
// as they walk and with both hands on the other's shoulders, one target 20%
// shorter.
@(test)
no_hand_passes_through_the_other_character :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	for pair in ([][2]string{{"22_08", "23_08"}, {"22_06", "23_06"}, {"20_11", "21_11"}}) {
		setup, ok := duo_self_setup(t, pair[0], pair[1], domain.DEFAULT_RETARGET_OPTIONS)
		if !ok {
			return
		}
		duo_scale_target(&setup, .B, 0.8)
		job := usecases.retarget_duo_job(&setup, domain.DEFAULT_DUO)
		_, report := domain.duo_run(&job)
		c := report.check
		log.infof("%s/%s, B 20%% shorter: hands inside the other on %d -> %d of %d frames, deepest %.4f units", pair[0], pair[1], report.check_before.penetrating, c.penetrating, c.frames, c.worst_depth)
		testing.expectf(t, c.penetrating == 0, "%s/%s: a hand is inside the other character on %d frames (%.4f deep at frame %d)", pair[0], pair[1], c.penetrating, c.worst_depth, c.worst_frame)
	}
}

// Part C's reach order: a goal just past the arm's reach is met by leaning
// the spine; one far past it shifts the hips too; the feet stay put.
@(test)
a_far_goal_leans_then_shifts_the_hips :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	setup, ok := duo_self_setup(t, "20_11", "21_11", domain.DEFAULT_RETARGET_OPTIONS)
	if !ok {
		return
	}
	slot := &setup.slots[.A]
	skeleton := slot.from.source.skeleton
	rig := domain.duo_rig(skeleton, slot.from.mapping, slot.from.profile)
	h := slot.from.profile.height
	up := slot.from.profile.up
	for far, i in ([]f32{1.4, 2.2}) {
		pose := domain.duo_pose_make(&skeleton)
		domain.duo_pose_load(&pose, slot.clip, 0)
		feet := [2][3]f32{pose.world[rig.foot[0]].translation, pose.world[rig.foot[1]].translation}
		shoulder := pose.world[rig.upper[1]].translation
		hand := pose.world[rig.hand[1]]
		ahead := slot.from.profile.forward - up * linalg.dot(slot.from.profile.forward, up)
		goal := shoulder + linalg.normalize(ahead) * rig.arm_length[1] * far
		track := domain.Goal_Track {
			bone     = rig.hand[1],
			kind     = .Hand,
			arm      = 1,
			weight   = []f32{1},
			position = [][3]f32{goal},
			rotation = []quaternion128{hand.rotation},
		}
		report: domain.Point_Report
		_ = domain.duo_reach(&pose, rig, {track}, 0, h, up, domain.DEFAULT_POINT, &report)
		miss := linalg.length(pose.world[rig.hand[1]].translation - goal)
		slid := max(linalg.length(pose.world[rig.foot[0]].translation - feet[0]), linalg.length(pose.world[rig.foot[1]].translation - feet[1]))
		log.infof("goal at %.2f arm lengths: miss %.4f units (height %.1f), leaned %d, shifted %d, feet moved %.4f", far, miss, h, report.leaned, report.shifted, slid)
		testing.expectf(t, report.leaned == 1, "%.2f: the spine did not lean", far)
		testing.expectf(t, slid < 0.01 * h, "%.2f: a foot moved %.4f", far, slid)
		if i == 0 {
			testing.expectf(t, report.shifted == 0, "%.2f: the hips moved for a goal the lean reaches", far)
			testing.expectf(t, miss < 0.005 * h, "%.2f: missed by %.4f", far, miss)
		} else {
			testing.expectf(t, report.shifted == 1, "%.2f: the hips did not shift", far)
		}
	}
}

// Part D: sustained contact (22 comforts 23, both hands on the shoulders) on
// a 300-frame window, B 20% shorter with longer arms, over the interaction mesh: the source
// contacts kept better than steps 1-2 left them, the feet on their pins, no
// hand inside the other, the same clips from two runs; the solve's time per
// frame logged.
@(test)
the_interaction_mesh_keeps_a_sustained_contact :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	setup, ok := duo_self_setup(t, "22_06", "23_06", domain.DEFAULT_RETARGET_OPTIONS)
	if !ok {
		return
	}
	// B 20% shorter with arms 1.3 times as long: proportions steps 1-2 do not
	// keep the two bodies' relations through.
	duo_scale_target(&setup, .B, 0.8, arms = 1.3)
	for side in domain.Duo_Side {
		c := &setup.slots[side].clip
		trimmed, _ := domain.trim_clip(c^, {first = 100, last = 399})
		c^ = trimmed
	}
	options := domain.DEFAULT_DUO
	options.mode = .Mesh
	options.mesh.threads = 4
	job := usecases.retarget_duo_job(&setup, options)
	clips, report := domain.duo_run(&job)
	m := report.mesh
	h := job.slots[.B].job.target_profile.height
	log.infof("mesh, %d frames: %d joints, %.1f tetrahedra a frame, %d keyframes, %d windows; Laplacian %.4f -> %.4f, bone length error %.4f, feet %.4f units (height %.2f); hands inside %d -> %d", m.frames, m.joints, m.tetrahedra, m.keyframes, m.windows, m.laplacian_before, m.laplacian_after, m.length_after, m.feet_after, h, report.check_before.penetrating, report.check.penetrating)
	testing.expect_value(t, m.frames, 300)
	p := report.point
	log.infof("mesh: contact miss %.4f -> %.4f (worst %.4f) units", p.miss_before, p.miss_after, p.worst_after)
	testing.expectf(t, p.miss_after < p.miss_before / 2, "the contacts miss by %.4f, %.4f before", p.miss_after, p.miss_before)
	testing.expectf(t, m.feet_after < 0.01 * h, "a foot is %.4f off its pin", m.feet_after)
	testing.expect_value(t, report.check.penetrating, 0)

	// The same again on the same threads: the same clips.
	again := usecases.retarget_duo_job(&setup, options)
	clips2, _ := domain.duo_run(&again)
	for side in domain.Duo_Side {
		testing.expectf(t, largest_gap(joint_paths(job.slots[side].job.target, clips[side]), joint_paths(again.slots[side].job.target, clips2[side])) == 0, "slot %v differs between two runs", side)
	}

	// The mesh solve alone, timed (logged, not asserted).
	scene_job := usecases.retarget_duo_job(&setup, options)
	scene_clips: [domain.Duo_Side]domain.Clip
	for side in domain.Duo_Side {
		scene_clips[side] = domain.clone_clip(clips[side])
	}
	world := domain.duo_world(&scene_job)
	scene := domain.duo_scene(&scene_job, &scene_clips, world, options.contacts.sizes)
	goals := domain.duo_point_goals(&scene, report.contacts, options.point, options.contacts.sizes)
	started := time.tick_now()
	_ = domain.duo_mesh_solve(&scene, &goals, options.mesh)
	took := time.duration_milliseconds(time.tick_since(started))
	log.infof("mesh solve: %.1f ms for %d frames, %.3f ms a frame (%d threads)", took, scene.frames, took / f64(scene.frames), options.mesh.threads)
}

// Part E: Auto meets a high-five at points and holding hands or comforting
// over the mesh; a mode asked for is the one used.
@(test)
auto_mode_chooses_points_or_the_mesh_from_the_contacts :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	Case :: struct {
		a, b: string,
		want: domain.Duo_Mode,
	}
	for c in ([]Case{{"20_11", "21_11", .Point}, {"18_01", "19_01", .Point}, {"22_08", "23_08", .Mesh}, {"22_06", "23_06", .Mesh}}) {
		contacts, frames, ok := duo_contacts_of(t, c.a, c.b)
		if !ok {
			return
		}
		got := domain.duo_choose_mode(contacts, frames, 120, domain.DEFAULT_MODE)
		log.infof("%s/%s: %d contacts over %d frames -> %v", c.a, c.b, len(contacts), frames, got)
		testing.expectf(t, got == c.want, "%s/%s: %v, want %v", c.a, c.b, got, c.want)
	}
	setup, ok := duo_self_setup(t, "20_11", "21_11", domain.DEFAULT_RETARGET_OPTIONS)
	if !ok {
		return
	}
	options := domain.DEFAULT_DUO
	options.mode = .Mesh
	job := usecases.retarget_duo_job(&setup, options)
	_, report := domain.duo_run(&job)
	testing.expect_value(t, report.mode, domain.Duo_Mode.Mesh)
	testing.expect(t, !report.chosen, "a mode asked for was chosen")
}

// A CMU pair onto the Human, every step: both BVHs rest with their hips at the
// origin while their clips walk on y = 0. Each character's soles come within
// 1.5 cm of the floor in every step's length and never sink further.
@(test)
a_cmu_pair_on_the_human_stands_on_the_floor :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := ""
	for e in usecases.every_engine(s) {
		if os.exists(join(e.path, "addons/citizen/Assets/models/citizen_human/human.vmdl")) {
			engine = e.path
		}
	}
	pa, pb, found := duo_paths("20_11", "21_11")
	if engine == "" || !found {
		return
	}
	human := join(engine, "addons/citizen/Assets/models/citizen_human/human.vmdl")
	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes -= {.Patch_Match}
	request := usecases.Duo_Request {
		options = options,
		duo     = domain.DEFAULT_DUO,
	}
	request.slots[.A] = {source = pa, target = human}
	request.slots[.B] = {source = pb, target = human}
	setup, error := usecases.retarget_duo_setup(s, request, engine)
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	job := usecases.retarget_duo_job(&setup, domain.DEFAULT_DUO)
	clips, _ := domain.duo_run(&job)
	for side in domain.Duo_Side {
		slot := &setup.slots[side]
		up := linalg.normalize(slot.onto.profile.up)
		unit := slot.onto.source.skeleton.unit_meters > 0 ? slot.onto.source.skeleton.unit_meters : 0.0254
		soles := foot_sole_heights(slot.onto.source.skeleton, slot.onto.source.meshes, slot.onto.mapping, up, clips[side])
		window, low := stands_on_the_floor(soles, clips[side].fps)
		testing.expectf(t, window * unit <= 0.015 && -low * unit <= 0.015, "%v: the soles stay %.1f cm off the floor for a step, and sink %.1f cm", side, window * unit * 100, -low * unit * 100)
	}
}
