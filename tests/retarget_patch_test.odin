package tests

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/adapters"
import "../src/domain"
import "../src/formats/model"
import "../src/usecases"

// A small body, Y up, facing +Z: hips, a spine, a neck and two three-bone legs.
@(private = "file")
walker :: proc() -> (skeleton: domain.Skeleton, profile: domain.Body_Profile) {
	Bone :: struct {
		name:   string,
		parent: int,
		offset: [3]f32,
	}
	bones := []Bone {
		{"hips", -1, {0, 1, 0}},
		{"spine", 0, {0, 0.3, 0}},
		{"neck", 1, {0, 0.3, 0}},
		{"thigh_l", 0, {0.1, 0, 0}},
		{"calf_l", 3, {0, -0.45, 0}},
		{"foot_l", 4, {0, -0.45, 0}},
		{"thigh_r", 0, {-0.1, 0, 0}},
		{"calf_r", 6, {0, -0.45, 0}},
		{"foot_r", 7, {0, -0.45, 0}},
	}
	skeleton.bones = make([]domain.Bone, len(bones))
	for b, i in bones {
		skeleton.bones[i] = {name = b.name, parent = b.parent, rest = {translation = b.offset, rotation = 1, scale = {1, 1, 1}}}
	}
	trunk := make([]domain.Chain, 1)
	trunk[0].bones = slice.clone([]int{0, 1, 2})
	profile = {
		kind    = .Humanoid,
		up      = {0, 1, 0},
		forward = {0, 0, 1},
		left    = {1, 0, 0},
		height  = 1.6,
		trunk   = trunk,
	}
	return
}

// A walk on walker(): legs swinging in opposition, hips bobbing and moving
// forward while turning slowly; phase and speed vary it.
@(private = "file")
walk :: proc(skeleton: domain.Skeleton, frames: int, phase, speed: f32) -> domain.Clip {
	n := len(skeleton.bones)
	clip := domain.Clip {
		fps          = 30,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}
	for f in 0 ..< frames {
		t := f32(f) / 30 * speed * math.TAU + phase
		for bone, b in skeleton.bones {
			clip.translations[f * n + b], clip.rotations[f * n + b], clip.scales[f * n + b] = bone.rest.translation, 1, {1, 1, 1}
		}
		x := [3]f32{1, 0, 0}
		clip.rotations[f * n + 0] = linalg.quaternion_angle_axis_f32(f32(f) * 0.01, {0, 1, 0}) * linalg.quaternion_angle_axis_f32(0.05 * math.sin(2 * t), {0, 0, 1})
		clip.translations[f * n + 0] = {0.3 * math.sin(f32(f) * 0.01), 1 + 0.03 * math.cos(2 * t), f32(f) * 0.04}
		clip.rotations[f * n + 1] = linalg.quaternion_angle_axis_f32(0.1 * math.sin(t), {0, 1, 0})
		clip.rotations[f * n + 3] = linalg.quaternion_angle_axis_f32(0.5 * math.sin(t), x)
		clip.rotations[f * n + 4] = linalg.quaternion_angle_axis_f32(0.4 + 0.4 * math.sin(t + 1), x)
		clip.rotations[f * n + 6] = linalg.quaternion_angle_axis_f32(-0.5 * math.sin(t), x)
		clip.rotations[f * n + 7] = linalg.quaternion_angle_axis_f32(0.4 - 0.4 * math.sin(t + 1), x)
	}
	return clip
}

@(private = "file")
identity_pairs :: proc(n: int) -> []domain.Bone_Pair {
	pairs := make([]domain.Bone_Pair, n)
	for &p, i in pairs {
		p = {i, i}
	}
	return pairs
}

// With the source as its own example on the same skeleton, every window's
// nearest example window is itself: the clip comes back.
@(test)
patch_matching_a_clip_against_itself_gives_it_back :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	skeleton, profile := walker()
	clip := walk(skeleton, 90, 0, 1)
	input := domain.Patch_Input {
		source         = skeleton,
		source_profile = profile,
		clip           = clip,
		target         = skeleton,
		target_profile = profile,
		examples       = {clip},
		pairs          = identity_pairs(len(skeleton.bones)),
	}
	options := domain.PATCH_DEFAULTS
	options.threads = 2
	result, _, error := domain.patch_match(input, options)
	if !testing.expect_value(t, error, "") {
		return
	}
	n := len(skeleton.bones)
	want, got := make([]domain.Transform, n), make([]domain.Transform, n)
	worst: f32 = 0
	for f in 0 ..< clip.frames {
		domain.global_pose(skeleton, clip, f, want)
		domain.global_pose(skeleton, result, f, got)
		for b in 0 ..< n {
			worst = max(worst, linalg.length(want[b].translation - got[b].translation))
		}
	}
	testing.expectf(t, worst < 1e-3, "bones land up to %v away from the source", worst)
}

// The same seed gives the same clip, whatever the number of threads, with
// half the bones left to the noise.
@(test)
patch_matching_is_deterministic_for_a_seed :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	skeleton, profile := walker()
	input := domain.Patch_Input {
		source         = skeleton,
		source_profile = profile,
		clip           = walk(skeleton, 70, 0.3, 1.2),
		target         = skeleton,
		target_profile = profile,
		examples       = {walk(skeleton, 60, 0, 1), walk(skeleton, 45, 1, 0.8)},
		pairs          = {{0, 0}, {3, 3}, {4, 4}},
	}
	options := domain.PATCH_DEFAULTS
	options.seed = 7
	a, _, error := domain.patch_match(input, options)
	options.threads = 3
	b, _, _ := domain.patch_match(input, options)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect(t, slice.equal(a.rotations, b.rotations) && slice.equal(a.translations, b.translations), "one seed gave two clips")
}

// A humanoid walk onto the Quaternius dog, matched against the dog's own
// walk: a clip with no NaNs, every bone at its rest length, and the feet
// stepping in turn. Skipped without the fixtures.
@(test)
patch_matching_walks_a_humanoid_onto_a_dog :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	source_path, target_path := "/tmp/toolgun-fixtures/quaternius/ual/UAL1_Standard.fbx", "/tmp/toolgun-fixtures/quaternius/Dog.glb"
	if !os.exists(source_path) || !os.exists(target_path) {
		return
	}
	s := adapters.os_services()
	job, ok := dog_job(t, s, source_path, "Armature|Walk_Loop", target_path, {"Walking"})
	if !ok {
		return
	}
	job.options.patch_match.threads = 4
	compatibility := usecases.retarget_compatibility(job.source_profile, job.target_profile, job.source_mapping, job.target_mapping)
	testing.expect_value(t, compatibility.verdict, domain.Verdict.Incompatible)

	clip := domain.clip_for(job.target, job.source_clip)
	report: domain.Retarget_Report
	domain.patch_match_pass(&job, &clip, &report)
	if !testing.expect_value(t, report.patch_match.error, "") {
		return
	}
	testing.expect_value(t, clip.frames, job.source_clip.frames)
	log.infof("dog walk: %d of %d dimensions driven by %d pairs, mean window distance %.4f", report.patch_match.mapped, report.patch_match.dimensions, report.patch_match.pairs, report.patch_match.distance)

	n := len(job.target.bones)
	rest := make([]domain.Transform, n)
	model.rest_world(job.target, rest)
	world := make([]domain.Transform, n)
	up := job.target_profile.up
	feet := make([dynamic]int)
	for limb in job.target_profile.limbs {
		if limb.role == .Leg && limb.contact_bone >= 0 {
			append(&feet, limb.contact_bone)
		}
	}
	testing.expect_value(t, len(feet), 4)
	// The hips carry the root motion, and the dog's own walk sways its leg
	// roots and IK targets; every other bone keeps its length.
	moves := make([]bool, n)
	for b := job.target_profile.trunk[0].bones[0]; b >= 0; b = job.target.bones[b].parent {
		moves[b] = true
	}
	for e in job.examples {
		for f in 0 ..< e.frames {
			for b in 0 ..< n {
				moves[b] ||= linalg.length(e.translations[f * e.bone_count + b] - job.target.bones[b].rest.translation) > 1e-4 * job.target_profile.height
			}
		}
	}
	heights := make([]f32, len(feet) * clip.frames)
	finite, stretch := true, f32(0)
	for f in 0 ..< clip.frames {
		domain.global_pose(job.target, clip, f, world)
		for b in 0 ..< n {
			p := world[b].translation
			q := world[b].rotation
			finite &&= !math.is_nan(p.x + p.y + p.z) && !math.is_nan(q.x + q.y + q.z + q.w)
			if parent := job.target.bones[b].parent; parent >= 0 && !moves[b] {
				stretch = max(stretch, abs(linalg.length(p - world[parent].translation) - linalg.length(rest[b].translation - rest[parent].translation)))
			}
		}
		for foot, k in feet {
			heights[k * clip.frames + f] = linalg.dot(world[foot].translation, up)
		}
	}
	testing.expect(t, finite, "the clip has NaNs")
	testing.expectf(t, stretch < 1e-3 * job.target_profile.height, "a bone stretches by %v", stretch)
	// Each foot lifts at least half as high as in the dog's own walk and
	// plants again; the feet of a pair plant at different times.
	example := job.examples[0]
	planted := make([]bool, len(feet) * clip.frames)
	for foot, k in feet {
		low_example, high_example := math.INF_F32, -math.INF_F32
		for f in 0 ..< example.frames {
			domain.global_pose(job.target, example, f, world)
			h := linalg.dot(world[foot].translation, up)
			low_example, high_example = min(low_example, h), max(high_example, h)
		}
		h := heights[k * clip.frames:][:clip.frames]
		low, high := slice.min(h), slice.max(h)
		log.infof("foot %s lifts %.3f (%.3f in the dog's walk)", job.target.bones[foot].name, high - low, high_example - low_example)
		testing.expectf(t, high - low > 0.5 * (high_example - low_example), "foot %d lifts %v, %v in the example", k, high - low, high_example - low_example)
		for f in 0 ..< clip.frames {
			planted[k * clip.frames + f] = h[f] < low + 0.25 * (high - low)
		}
	}
	for pair in ([][2]int{{0, 1}, {2, 3}}) {
		one_only, other_only := false, false
		for f in 0 ..< clip.frames {
			a, b := planted[pair[0] * clip.frames + f], planted[pair[1] * clip.frames + f]
			one_only ||= a && !b
			other_only ||= b && !a
		}
		testing.expectf(t, one_only && other_only, "feet %v do not take turns", pair)
	}
}

// How long a 300-frame clip takes against 1000 example frames on the dog
// (its walk and idle, repeated), logged. Skipped without the fixtures.
@(test)
patch_matching_time_for_300_frames_against_1000 :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	source_path, target_path := "/tmp/toolgun-fixtures/quaternius/ual/UAL1_Standard.fbx", "/tmp/toolgun-fixtures/quaternius/Dog.glb"
	if !os.exists(source_path) || !os.exists(target_path) {
		return
	}
	s := adapters.os_services()
	job, ok := dog_job(t, s, source_path, "Armature|Walk_Loop", target_path, {"Walking", "Idle"})
	if !ok {
		return
	}
	// At the examples' rate, so 1000 example frames stay 1000.
	job.source_clip = looped(job.source_clip, 300)
	job.source_clip.fps = job.examples[0].fps
	examples := make([dynamic]domain.Clip)
	for total := 0; total < 1000; {
		for e in job.examples {
			take := min(e.frames, 1000 - total)
			if take > 0 {
				append(&examples, looped(e, take))
				total += take
			}
		}
	}
	job.examples = examples[:]
	clip := domain.clip_for(job.target, job.source_clip)
	report: domain.Retarget_Report
	for threads in ([]int{0, usecases.retarget_patch_threads(s)}) {
		job.options.patch_match.threads = threads
		start := time.tick_now()
		domain.patch_match_pass(&job, &clip, &report)
		took := time.tick_since(start)
		testing.expect_value(t, report.patch_match.error, "")
		testing.expect_value(t, report.patch_match.example_frames, 1000)
		log.infof("patch matching 300 frames against %d: %.1f ms on %d threads", report.patch_match.example_frames, time.duration_milliseconds(took), threads + 1)
	}
}

// A retarget job from a humanoid clip onto the dog with its named clips as
// examples.
@(private = "file")
dog_job :: proc(t: ^testing.T, s: usecases.Services, source_path, clip_name, target_path: string, examples: []string) -> (job: domain.Retarget_Job, ok: bool) {
	presets := usecases.retarget_presets(s)
	source, error := usecases.retarget_open(s, source_path, images = false)
	target, target_error := usecases.retarget_open(s, target_path, images = false)
	if !testing.expectf(t, error == "" && target_error == "", "%s %s", error, target_error) {
		return
	}
	index := -1
	for c, i in source.clips {
		if c.name == clip_name {
			index = i
		}
	}
	if !testing.expectf(t, index >= 0, "no clip %s", clip_name) {
		return
	}
	clip, clip_error := usecases.retarget_load_clip(s, source, index)
	specs := make([]string, len(examples))
	for e, i in examples {
		specs[i] = strings.concatenate({target_path, ":", e})
	}
	example_clips, example_error := usecases.retarget_load_examples(s, target, specs)
	if !testing.expectf(t, clip_error == "" && example_error == "", "%s %s", clip_error, example_error) {
		return
	}
	job.source, job.target = source.skeleton, target.skeleton
	job.source_mapping, _ = usecases.retarget_detect(s, source.skeleton, presets)
	job.target_mapping, _ = usecases.retarget_detect(s, target.skeleton, presets)
	job.source_profile = usecases.retarget_profile(source, job.source_mapping)
	job.target_profile = usecases.retarget_profile(target, job.target_mapping)
	job.source_clip = clip
	job.examples = example_clips
	job.options = domain.DEFAULT_RETARGET_OPTIONS
	return job, true
}

// A clip played round to frames long.
@(private = "file")
looped :: proc(clip: domain.Clip, frames: int) -> domain.Clip {
	n := clip.bone_count
	out := clip
	out.frames = frames
	out.translations = make([][3]f32, frames * n)
	out.rotations = make([]quaternion128, frames * n)
	out.scales = make([][3]f32, frames * n)
	for f in 0 ..< frames {
		from := f % clip.frames
		copy(out.translations[f * n:][:n], clip.translations[from * n:][:n])
		copy(out.rotations[f * n:][:n], clip.rotations[from * n:][:n])
		copy(out.scales[f * n:][:n], clip.scales[from * n:][:n])
	}
	return out
}
