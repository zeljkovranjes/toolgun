package tests

import "core:fmt"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/model"
import "../src/formats/vmdl"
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

// A short, steep foot is not a hoof. Its named toe is the contact point,
// not an extra IK joint with another segment below the actual ground.
@(test)
retarget_high_ankles_keep_toe_animation :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	template := humanoid_template()
	mapping := domain.mapping_empty()
	for &b, i in template {
		mapping.bones[b.role] = i
		if b.role == .Foot_L || b.role == .Foot_R {
			b.position.y = 16
		}
		if b.role == .Toe_L || b.role == .Toe_R {
			b.position.z = 2
		}
	}
	skeleton := template_skeleton(template, proc(role: domain.Role, _: rawptr) -> string {return fmt.aprintf("%v", role)}, nil)
	profile := domain.build_profile(skeleton, mapping)
	clip := domain.clip_for(skeleton, {fps = 30, frames = 12})
	contacts := domain.Foot_Contacts{legs = {{slot = "left", heel = {{0, 11}}, ball = {{0, 11}}}}}
	toe := mapping.bones[.Toe_L]
	for f in 0 ..< clip.frames {
		clip.rotations[f * clip.bone_count + toe] = linalg.quaternion_angle_axis_f32(f32(f) * .04, {1, 0, 0})
	}
	report := domain.foot_contacts(skeleton, profile, contacts, clip.frames, &clip, domain.DEFAULT_FOOT_CONTACTS)
	testing.expect_value(t, report.legs_with_contact, 1)
	for f in 0 ..< clip.frames {
		want := linalg.quaternion_angle_axis_f32(f32(f) * .04, {1, 0, 0})
		testing.expectf(t, domain.rotation_degrees(clip.rotations[f * clip.bone_count + toe], want) < .1, "toe motion lost on frame %d", f)
	}
}

// A body control above the first spine joint, and an ankle animated as
// a detached IK goal (as in the Quaternius goblin). The shin already
// carries the swing to the ankle. The other foot has a real local offset.
@(test)
retarget_detached_ankle_does_not_fold_the_leg_into_the_trunk :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	template := humanoid_template()
	mapping := domain.mapping_empty()
	for b, i in template {
		mapping.bones[b.role], mapping.confidence[b.role] = i, 1
	}
	name :: proc(role: domain.Role, _: rawptr) -> string {return domain.ROLE_NAMES[role]}
	target := template_skeleton(template, name, nil)
	knee, ankle, other := mapping.bones[.Calf_L], mapping.bones[.Foot_L], mapping.bones[.Foot_R]
	template[mapping.bones[.Spine_1]].position = {0, 95, -4}
	template[ankle].parent = -1
	source := template_skeleton(template, name, nil)
	clip := domain.clip_for(source, {frames = 2, fps = 30})
	n := clip.bone_count
	clip.rotations[n + knee] = linalg.quaternion_angle_axis_f32(1.4, {1, 0, 0})
	clip.translations[n + ankle] = template[knee].position + model.rotate(clip.rotations[n + knee], template[ankle].position - template[knee].position)
	clip.translations[n + other].y -= 1
	job := domain.Retarget_Job {
		source = source, target = target, source_mapping = mapping, target_mapping = mapping,
		source_profile = domain.build_profile(source, mapping), target_profile = domain.build_profile(target, mapping),
		source_clip = clip, options = domain.DEFAULT_RETARGET_OPTIONS,
	}
	// Check the swing before foot planting can adjust it.
	job.options.passes = {.Baseline}
	out, _ := domain.retarget_run(&job)
	world := make([]domain.Transform, n)
	domain.global_pose(target, out, 1, world)
	testing.expect(t, world[mapping.bones[.Spine_1]].translation.y > world[mapping.bones[.Hips]].translation.y)
	testing.expectf(t, linalg.length(world[ankle].translation - clip.translations[n + ankle]) < 1e-3,
		"ankle at %v; expected the swing to put it at %v", world[ankle].translation, clip.translations[n + ankle])
	testing.expect(t, linalg.length(out.translations[n + other] - clip.translations[n + other]) < 1e-3)
}

// Resting hands on a narrow rig carried onto wider hips. The target binds
// with the left palm inside the waist and the right fingers half a cm into
// the thigh (less than the usual soft-tissue allowance).
@(test)
retarget_hands_rest_on_wider_hips_without_sinking_in :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	rig :: proc(width, shoulder, palm, finger: f32) -> (skeleton: domain.Skeleton, mapping: domain.Bone_Mapping, meshes: []domain.Mesh) {
		template := humanoid_template()
		mapping = domain.mapping_empty()
		for &b, i in template {
			mapping.bones[b.role], mapping.confidence[b.role] = i, 1
			#partial switch b.role {
			case .Upper_Arm_L, .Forearm_L, .Hand_L:
				b.position.x = shoulder
			case .Upper_Arm_R, .Forearm_R, .Hand_R:
				b.position.x = -shoulder
			}
			if b.role == .Hand_L || b.role == .Hand_R {
				b.position.y = 105
			}
		}
		skeleton = template_skeleton(template, proc(role: domain.Role, _: rawptr) -> string {
			return domain.ROLE_NAMES[role]
		}, nil)
		meshes = make([]domain.Mesh, 1)
		m := &meshes[0]
		m.positions = slice.clone([][3]f32{{width, 103, 0}, {-width, 103, 0}, {width, 88, 0}, {-width, 88, 0}, {palm, 103, 0}, {-finger, 88, 0}, {10, 0, 12}})
		m.joints = make([][4]u16, len(m.positions))
		m.weights = make([][4]f32, len(m.positions))
		for role, i in ([?]domain.Role{.Hips, .Hips, .Thigh_L, .Thigh_R, .Hand_L, .Hand_R, .Toe_L}) {
			m.joints[i][0], m.weights[i][0] = u16(mapping.bones[role]), 1
		}
		return
	}
	job := domain.Retarget_Job{options = domain.DEFAULT_RETARGET_OPTIONS}
	job.source, job.source_mapping, job.source_meshes = rig(14, 17, 14.25, 14.25)
	job.target, job.target_mapping, job.target_meshes = rig(18, 18, 15, 17.5)
	job.source_profile = domain.build_profile(job.source, job.source_mapping)
	job.target_profile = domain.build_profile(job.target, job.target_mapping)
	job.source_clip = domain.clip_for(job.source, {fps = 30, frames = 12})
	out, report := domain.retarget_run(&job)
	testing.expect_value(t, report.check.penetrating, 0)
	testing.expect(t, report.contacts.contacts > 0 && report.contacts.lost == 0)
	world := make([]domain.Transform, len(job.target.bones))
	for f in 0 ..< out.frames {
		domain.global_pose(job.target, out, f, world)
		left := model.transform_point(world[job.target_mapping.bones[.Hand_L]], {-3, -2, 0})
		right := model.transform_point(world[job.target_mapping.bones[.Hand_R]], {0.5, -17, 0})
		for gap, i in ([2]f32{left.x - 18, -right.x - 18}) {
			testing.expectf(t, gap >= -1e-4 && gap < 1, "frame %d, hand %d: gap %.3f cm", f, i, gap)
		}
	}
}

@(test)
retarget_wrist_crosses_half_turn_without_twist_pop :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	job := domain.Retarget_Job{options = domain.DEFAULT_RETARGET_OPTIONS}
	job.options.passes = {.Baseline}
	job.options.baseline.reference = .Own_Rest
	template := humanoid_template()
	job.source_mapping = domain.mapping_empty()
	for b, i in template {
		job.source_mapping.bones[b.role] = i
	}
	job.source = template_skeleton(template, proc(role: domain.Role, _: rawptr) -> string {return fmt.aprintf("%v", role)}, nil)
	job.target_mapping = job.source_mapping
	job.target = job.source
	n := len(template)
	job.target.bones = make([]domain.Bone, n + 1)
	copy(job.target.bones, job.source.bones)
	arm, wrist := job.source_mapping.bones[.Forearm_L], job.source_mapping.bones[.Hand_L]
	d := job.source.bones[wrist].rest.translation
	job.target.bones[n] = {name = "roll", parent = arm, rest = {translation = d * .5, rotation = 1, scale = {1, 1, 1}}}
	job.target_twists = {{bone = n, role = .Forearm_L}}
	job.source_profile = domain.build_profile(job.source, job.source_mapping)
	job.target_profile = domain.build_profile(job.target, job.target_mapping)
	job.source_clip = domain.clip_for(job.source, {fps = 30, frames = 5})
	axis := linalg.normalize(d)
	for f in 0 ..< 5 {
		q := linalg.quaternion_angle_axis_f32(3.10 + .02 * f32(f), axis)
		job.source_clip.rotations[f * n + wrist] = f % 2 == 0 ? q : -q
	}
	out, _ := domain.retarget_run(&job)
	for f in 0 ..< 5 {
		q := out.rotations[f * (n + 1) + n]
		want := linalg.quaternion_angle_axis_f32(1.55 + .01 * f32(f), axis)
		testing.expectf(t, abs((conj(want) * q).w) > .99999, "helper rolled backwards on frame %d", f)
	}
}

// A tiny editable model. Its first take's sanitized alias collides with
// the second take's actual name; their different lengths identify them.
@(private = "file")
take_fixture :: proc(t: ^testing.T, folder: string) -> string {
	skeleton := template_skeleton(humanoid_template(), proc(role: domain.Role, _: rawptr) -> string {
		return fmt.aprintf("%v", role)
	}, nil)
	path := join(folder, "actor.vmdl")
	put_file(t, join(folder, "body.dmx"), string(dmx.write_model(skeleton, nil, nil, "actor")))
	for name, i in ([2]string{"short", "long"}) {
		clip := domain.clip_for(skeleton, {name = name, fps = 30, frames = 3 + i * 3})
		put_file(t, join(folder, fmt.tprintf("%s.dmx", name)), string(dmx.write_animation(skeleton, clip, name)))
	}
	put_file(t, path, vmdl.write_model({
		mesh_file = "body.dmx", mesh_name = "actor", scale = 1, root_bone = "Hips",
		animations = {{name = "Weight Shift", source = "short.dmx"}, {name = "Weight_Shift", source = "long.dmx"}},
	}))
	return path
}

// A constant turn must preserve motion, including on a rig whose two
// clavicles have different rolls. Neither hand may move down on Raise.
@(test)
adjustments_follow_rolled_shoulders_without_overwriting_motion :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	skel := template_skeleton(humanoid_template(), proc(role: domain.Role, _: rawptr) -> string {return fmt.aprintf("%v", role)}, nil)
	left := domain.find_bone(skel, "Upper_Arm_L")
	right := domain.find_bone(skel, "Upper_Arm_R")
	skel.bones[skel.bones[right].parent].rest.rotation = linalg.quaternion_angle_axis_f32(1.2, {1, 0, 0})
	clip := domain.clip_for(skel, {frames = 4, fps = 30})
	for f in 0 ..< clip.frames {
		clip.rotations[f * clip.bone_count + left] = linalg.quaternion_angle_axis_f32(0.1 * f32(f), {0, 1, 0})
	}
	angles := [3]f32{0, 0, 12}
	finish := domain.DEFAULT_FINISH
	finish.adjustments = make([]domain.Bone_Adjustment, 2)
	for bone, k in ([2]int{left, right}) {
		axes := domain.adjustment_axes(skel, bone, {0, 1, 0}, {0, 0, 1})
		turn := domain.adjustment_rotation(axes, k == 0 ? angles : domain.mirror_adjustment(angles))
		finish.adjustments[k] = {skel.bones[bone].name, turn}
	}
	out, _ := domain.finish_clip(skel, {}, -1, clip, finish)
	before, after := make([]domain.Transform, clip.bone_count), make([]domain.Transform, clip.bone_count)
	for f in 0 ..< clip.frames {
		domain.global_pose(skel, clip, f, before)
		domain.global_pose(skel, out, f, after)
		for arm in ([2]int{left, right}) {
			testing.expect(t, after[arm + 2].translation.y > before[arm + 2].translation.y + 5)
		}
		idx := f * clip.bone_count + left
		want := linalg.quaternion_angle_axis_f32(0.1 * f32(f), {0, 1, 0})
		testing.expect(t, domain.rotation_degrees(clip.rotations[idx], want) < 0.1)
		testing.expect(t, domain.rotation_degrees(out.rotations[idx], finish.adjustments[0].rotation * want) < 0.1)
	}
	testing.expect(t, slice.equal(out.translations, clip.translations) && slice.equal(out.scales, clip.scales))
}

@(test)
adjusted_clavicles_survive_convert_and_append :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	path := take_fixture(t, folder)
	out := join(folder, "lifted.vmdl")
	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes = {.Baseline}
	options.baseline.reference = .Own_Rest
	finish := domain.DEFAULT_FINISH
	finish.reduce = true
	q := linalg.quaternion_angle_axis_f32(0.22, {0, 0, 1})
	finish.adjustments = {{name = "Clavicle_L", rotation = q}, {name = "Clavicle_R", rotation = conj(q)}}
	batch, err := usecases.retarget_convert_batch(s, {
		sources = {
			{path = path, clips = {{clip = "Weight Shift", as_name = "First"}}},
			{path = path, clips = {{clip = "Weight_Shift", as_name = "Second"}}},
		},
		convert = {target = path, to = out, options = options, finish = finish, source_proportions = true},
	})
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, batch.failed, 0) {
		return
	}
	back, open_error := usecases.retarget_open(s, out, images = false)
	if !testing.expect_value(t, open_error, "") || !testing.expect_value(t, len(back.clips), 4) {
		return
	}
	for index in 0 ..< 4 {
		clip, load_error := usecases.retarget_load_clip(s, back, index)
		if !testing.expect_value(t, load_error, "") || !testing.expect_value(t, clip.frames, index % 2 == 0 ? 3 : 6) {
			return
		}
		for change in finish.adjustments {
			i := domain.find_bone(back.skeleton, change.name)
			if !testing.expect(t, i >= 0) {
				return
			}
			for f in 0 ..< clip.frames {
				want := index < 2 ? quaternion128(1) : change.rotation
				testing.expectf(t, domain.rotation_degrees(clip.rotations[f * clip.bone_count + i], want) < 0.1, "%s, clip %d, frame %d", change.name, index, f)
			}
		}
	}
	finish.adjustments = {{name = "NotOnOutput", rotation = q}}
	_, mismatch := usecases.retarget_convert(s, {source = path, append_to = out, options = options, finish = finish})
	testing.expect(t, mismatch != "", "silently ignored a correction for a different model")
}

@(test)
retarget_batch_skips_bad_selections_and_preserves_the_target_pose :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	path := take_fixture(t, folder)
	out := join(folder, "converted.vmdl")
	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes = {.Baseline}
	options.baseline.reference = .Own_Rest
	finish := domain.DEFAULT_FINISH
	finish.root_motion, finish.ground = .Extract, false
	head := domain.TRANSFORM_IDENTITY
	head.translation = {0, 10, 0}
	head.rotation = linalg.quaternion_angle_axis_f32(0.4, {0, 1, 0})
	batch, err := usecases.retarget_convert_batch(s, {
		sources = {
			{path = path, clips = {{clip = "missing", as_name = "renamed"}}},
			{path = path, clips = {{clip = "Weight_Shift", as_name = "Outside", trims = {{first = 0, last = 2}, {first = 3, last = 4}}}}},
			{path = path, clips = {{clip = "Weight_Shift", as_name = "Selected"}}},
		},
		convert = {
			target = path, to = out, target_standing = {{name = "Head", local = head}},
			options = options, finish = finish, no_motion_extraction = true,
		},
	})
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, batch.failed, 2) {
		return
	}
	result := batch.items[2].result
	if !testing.expect_value(t, len(result.converted), 1) {
		return
	}
	testing.expect_value(t, result.converted[0].finish.root_motion, domain.Root_Motion.Keep)
	testing.expect_value(t, result.written.clips[0].extracted, "")
	back, open_error := usecases.retarget_open(s, out, images = false)
	if !testing.expect_value(t, open_error, "") || !testing.expect_value(t, len(back.clips), 3) {
		return
	}
	testing.expect_value(t, back.clips[2].name, "Selected")
	clip, load_error := usecases.retarget_load_clip(s, back, 2)
	if !testing.expect_value(t, load_error, "") || !testing.expect_value(t, clip.frames, 6) {
		return
	}
	i := domain.find_bone(back.skeleton, "Head")
	testing.expect(t, i >= 0 && domain.rotation_degrees(clip.rotations[i], head.rotation) < 0.1, "the target's standing head pose was lost")
}

@(test)
retarget_starter_graph_uses_the_stillest_idle_and_keeps_turn_extraction :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	path := take_fixture(t, folder)
	target, open_error := usecases.retarget_open(s, path, images = false)
	if !testing.expect_value(t, open_error, "") {
		return
	}
	hips := domain.find_bone(target.skeleton, "Hips")
	if !testing.expect(t, hips >= 0) {
		return
	}
	// A slight drift (still an idle), a stationary idle and a turning walk.
	sources := make([]usecases.Batch_Source, 3)
	strides := [3]f32{0.1, 0, 3}
	for name, i in ([3]string{"Drift", "Still", "Stride"}) {
		file := join(folder, fmt.tprintf("%s.dmx", name))
		clip := domain.clip_for(target.skeleton, {name = name, frames = 31, fps = 30})
		for f in 0 ..< clip.frames {
			at := f * clip.bone_count + hips
			clip.translations[at].z += f32(f) * strides[i]
			if i == 2 {
				clip.rotations[at] = linalg.quaternion_angle_axis_f32(f32(f) * 0.024, {0, 1, 0})
			}
		}
		put_file(t, file, string(dmx.write_animation(target.skeleton, clip, name)))
		// Each source retains its selection after the loop iteration.
		sources[i] = {path = file, clips = make([]usecases.Append_Clip, 1)}
		sources[i].clips[0].as_name = name
	}
	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes = {.Baseline}
	options.baseline.reference = .Own_Rest
	finish := domain.DEFAULT_FINISH
	finish.root_motion, finish.ground, finish.loop = .Extract, false, .Off
	batch, err := usecases.retarget_convert_batch(s, {
		sources = sources, graph = true,
		convert = {target = path, to = join(folder, "locomotion.vmdl"), options = options, finish = finish},
	})
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, batch.graph_error, "") || !testing.expect_value(t, len(batch.graph.picks), 2) {
		return
	}
	testing.expect_value(t, batch.graph.picks[0].name, "Still")
	walk := batch.graph.picks[1]
	testing.expect_value(t, walk.name, "Stride")
	anim, _, anim_error := vmdl.read_clip(read_text(join(folder, walk.anim)), walk.name)
	testing.expect_value(t, anim_error, "")
	testing.expect(t, anim.extract_motion.rz, "starter clip lost the sequence's turn")
}

@(test)
retarget_examples_prefer_an_entire_take_name_to_a_suffix :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	path := take_fixture(t, folder)
	put_file(t, path, vmdl.write_model({
		mesh_file = "body.dmx", mesh_name = "actor", scale = 1, root_bone = "Hips",
		animations = {{name = "Armature|Shift", source = "short.dmx"}, {name = "Shift", source = "long.dmx"}},
	}))
	target, err := usecases.retarget_open(s, path, images = false)
	if !testing.expect_value(t, err, "") {
		return
	}
	examples, example_error := usecases.retarget_load_examples(s, target, {fmt.tprintf("%s:shift", path)})
	if testing.expect_value(t, example_error, "") && testing.expect_value(t, len(examples), 1) {
		testing.expect_value(t, examples[0].frames, 6)
	}
}

@(test)
retarget_mirror_builds_a_model_from_a_motion_only_source :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	_ = take_fixture(t, folder)
	s := adapters.os_services()
	out := join(folder, "mirrored.vmdl")
	result, err := usecases.retarget_mirror(s, {file = join(folder, "long.dmx"), as_name = "Reflected", to = out})
	if !testing.expect_value(t, err, "") || !testing.expect(t, result.written) {
		return
	}
	back, open_error := usecases.retarget_open(s, out, images = false)
	if !testing.expect_value(t, open_error, "") || !testing.expect_value(t, len(back.clips), 1) {
		return
	}
	testing.expect_value(t, back.clips[0].name, "Reflected")
	clip, load_error := usecases.retarget_load_clip(s, back, 0)
	testing.expect_value(t, load_error, "")
	testing.expect_value(t, clip.frames, 6)
}

@(test)
retarget_duo_plans_both_shared_model_names :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := take_fixture(t, folder)
	request := usecases.Duo_Request{append = true, dry_run = true, name = "Shared pose", duo = domain.DEFAULT_DUO}
	request.duo.mode = .Point
	request.slots[.A] = {source = path, target = path, clip = "Weight_Shift"}
	request.slots[.B] = {source = path, target = path, clip = "Weight Shift"}
	original := read_text(path)
	plan, err := usecases.retarget_duo(adapters.os_services(), request)
	if !testing.expect_value(t, err, "") {
		return
	}
	testing.expect_value(t, plan.slots[.A].written.clips[0].name, "Shared_pose_a")
	testing.expect_value(t, plan.slots[.B].written.clips[0].name, "Shared_pose_b")
	testing.expect_value(t, plan.frames, 3)
	testing.expect_value(t, read_text(path), original)
}

@(test)
smartport_keeps_a_reverse_spine_link_upright :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	name_of :: proc(role: domain.Role, _: rawptr) -> string {
		return fmt.aprintf("%v", role)
	}
	source := template_skeleton(humanoid_template(), name_of, nil)
	target := template_skeleton(humanoid_template(), name_of, nil)
	// The extra vertebra points slightly down from Spine_2; the chest
	// still sits directly above the pelvis in bind.
	extra := model.Bone{name = "extra", parent = 2, rest = {{1, -2, 0}, 1, 1}}
	bones := make([]model.Bone, len(target.bones) + 1)
	copy(bones, target.bones[:3])
	bones[3] = extra
	copy(bones[4:], target.bones[3:])
	for &b in bones[4:] {
		if b.parent >= 2 {
			b.parent += 1
		}
	}
	bones[4].rest.translation -= extra.rest.translation
	target.bones = bones
	rig, err := domain.smartport_rig_make({source = source, target = target, presets = usecases.retarget_presets(adapters.os_services())})
	if !testing.expect_value(t, err, "") {
		return
	}
	clip := domain.clip_for(source, {name = "idle", fps = 30, frames = 1})
	out := domain.smartport_transfer(&rig, clip, false)
	pose := make([]model.Transform, len(rig.target.bones))
	model.clip_pose(out, 0, pose)
	for b, i in rig.target.bones {
		if b.parent >= 0 {
			pose[i] = model.transform_mul(pose[b.parent], pose[i])
		}
	}
	head := pose[rig.target_mapping.bones[.Head]].translation
	testing.expectf(t, head.y > 150 && abs(head.x) < 5, "idle folded the spine: head %v", head)
}

@(test)
each_shipped_preset_rig_maps_every_core_role :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	presets := usecases.retarget_presets(adapters.os_services())
	template := humanoid_template()
	for name in ([]string{"sbox_citizen", "sbox_human", "valvebiped", "ue_mannequin", "mixamo", "sfm_waist", "sfm_bip"}) {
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
	engine := engine_with_citizen(s)
	if engine == "" {
		return
	}
	path := fmt.aprintf("%s/addons/citizen/Assets/models/citizen/citizen.vmdl", engine)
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
