package tests

import "core:log"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/vmdl"
import "../src/usecases"

// A footstep is a foot coming down: the heel's and ball's contacts that
// touch make one stance, and one standing from the first frame was down
// already.
@(test)
footsteps_are_where_feet_come_down :: proc(t: ^testing.T) {
	contacts := domain.Foot_Contacts {
		legs = {
			{slot = "left", heel = {{0, 5}, {20, 26}}, ball = {{3, 9}, {24, 30}}},
			{slot = "right", heel = {{11, 17}}, ball = {{16, 21}}},
		},
	}
	events := domain.footstep_events(contacts, context.temp_allocator)
	if !testing.expect_value(t, len(events), 2) {
		return
	}
	testing.expect_value(t, events[0], domain.Footstep_Event{11, "right", 1})
	testing.expect_value(t, events[1], domain.Footstep_Event{20, "left", 0})
}

// Footsteps and motion extraction written into a model's AnimFile and an
// AnimGraph2 clip read back as written; the rest of the model, another
// clip's events included, keeps every byte, and a replaced clip gets its new
// events in place of its old ones.
@(test)
footsteps_round_trip_and_append_keeps_the_rest :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	steps := []vmdl.Footstep{{frame = 6, foot = 0, attachment = "foot_L", volume = 0.75}, {frame = 21, foot = 1, attachment = "foot_R", volume = 0.75}}
	walk := vmdl.Anim_Entry {
		name           = "Walk",
		source         = "a/walk.dmx",
		looping        = true,
		footsteps      = steps,
		extract_motion = {bone = "pelvis", tx = true, ty = true},
	}
	model := vmdl.write_model({mesh_file = "a/a.dmx", mesh_name = "a", scale = 1, animations = {walk}, root_bone = "pelvis"})
	read_back := read_animations(t, model)
	if testing.expect_value(t, len(read_back), 1) {
		a := read_back[0]
		testing.expect(t, a.looping, "the loop was lost")
		testing.expect_value(t, a.extract_motion, walk.extract_motion)
		testing.expect_value(t, len(a.footsteps), 2)
		for f, i in a.footsteps {
			if i < len(steps) {
				testing.expect_value(t, f, steps[i])
			}
		}
	}

	// An animal's step carries its leg; an AnimGraph2 clip its foot phases.
	trot := vmdl.Anim_Entry {
		name        = "Trot",
		source      = "a/trot.dmx",
		footsteps   = {{frame = 3, foot = 1, volume = 0.5, leg = "back-right"}},
		foot_phases = {{3, .Right_Foot_Down}},
	}
	document := vmdl.write_clip_document({source = trot.source, skeleton = "a.skel", scale = 1, entry = trot})
	testing.expect(t, strings.contains(document, `m_eventClassName = "CFootEvent"`) && strings.contains(document, "m_phase = 2"), "no foot phase track")
	clip, skeleton, clip_error := vmdl.read_clip(document, "Trot")
	testing.expect_value(t, clip_error, "")
	testing.expect_value(t, skeleton, "a.skel")
	testing.expect(t, !clip.additive)
	relative := vmdl.write_clip_document({source = trot.source, skeleton = "a.skel", scale = 1, entry = trot, additive = "RelativeToFrame"})
	delta, _, delta_error := vmdl.read_clip(relative, "Turn")
	testing.expect_value(t, delta_error, "")
	testing.expect(t, delta.additive, "a clip relative to its first frame must be recognized without a _delta name")
	if testing.expect_value(t, len(clip.footsteps), 1) {
		testing.expect_value(t, clip.footsteps[0], trot.footsteps[0])
	}

	// Appending keeps Walk (and its events) byte for byte.
	added, error := vmdl.splice_animations(model, {trot}, "", "pelvis")
	testing.expect_value(t, error, "")
	start := 0
	for start < len(model) && model[start] == added[start] {
		start += 1
	}
	testing.expect(t, model[start:] == added[start + len(added) - len(model):], "the model's own text changed")
	testing.expect(t, strings.contains(added, model[strings.index(model, "AnimEvent"):strings.index(model, "activity_name")]), "Walk's events changed")

	// Replacing Walk writes its new events only.
	walk.footsteps = {{frame = 9, foot = 0, attachment = "foot_L", volume = 0.75}}
	replaced, replace_error := vmdl.splice_animations(added, {walk}, "Walk", "pelvis")
	testing.expect_value(t, replace_error, "")
	for a in read_animations(t, replaced) {
		switch a.name {
		case "Walk":
			testing.expect(t, len(a.footsteps) == 1 && a.footsteps[0].frame == 9, "Walk kept its old events")
		case "Trot":
			testing.expect(t, len(a.footsteps) == 1 && a.footsteps[0].leg == "back-right", "Trot's events changed")
		}
	}
}

@(private = "file")
read_animations :: proc(t: ^testing.T, text: string) -> []vmdl.Animation {
	doc, error := vmdl.read(text, {})
	testing.expect_value(t, error, "")
	return doc.animations
}

@(test)
retarget_rejects_shadowing_a_mounted_model :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	engine := join(folder, "sbox")
	assets := join(folder, "sbox-project/Assets")
	stock := join(engine, "addons/citizen/Assets/models/citizen_human/human.vmdl")
	put_file(t, stock, "original")
	s := adapters.os_services()
	testing.expect(t, usecases.retarget_write_problem(s, stock, engine) != "")
	copy := join(assets, "Models/Citizen_Human/Human.vmdl")
	testing.expect(t, strings.contains(usecases.retarget_write_problem(s, copy, engine), "already mounts"))
	put_file(t, copy, "duplicate")
	_, error := usecases.retarget_append(s, copy, {}, engine)
	testing.expect(t, strings.contains(error, "already mounts"))
	testing.expect_value(t, read_text(copy), "duplicate")
	testing.expect_value(t, read_text(stock), "original")
	testing.expect_value(t, usecases.retarget_write_problem(s, join(assets, "models/hero/human.vmdl"), engine), "")
	testing.expect_value(t, usecases.retarget_write_problem(s, join(assets, "models/citizen_human/hero.vmdl"), engine), "")
	put_file(t, join(engine, "addons/base/Assets/models/another.vmdl_c"), "compiled only")
	testing.expect(t, usecases.retarget_write_problem(s, join(assets, "models/another.vmdl"), engine) != "")
}

// A Mixamo walk (three.js's Soldier) converted onto a copy of the s&box
// Human with --append: the model and its AnimGraph2 clip carry a footstep at
// each frame a foot comes down in the clip as written, at the Human's foot
// attachments, left and right in turn, its motion extracted from the pelvis
// only if it travels; the model's own text keeps every byte. Skipped without the fixture
// or an s&box install.
@(test)
a_converted_walk_carries_its_footsteps :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	soldier := "/tmp/toolgun-fixtures/threejs/gltf/Soldier.glb"
	s := adapters.os_services()
	engine := ""
	for e in usecases.every_engine(s) {
		if os.exists(join(e.path, "addons/citizen/Assets/models/citizen_human/human.vmdl")) {
			engine = e.path
			break
		}
	}
	if engine == "" || !os.exists(soldier) {
		return
	}
	models := join(engine, "addons/citizen/Assets/models/citizen_human")
	folder := temp_folder(t)
	defer os.remove_all(folder)
	original := read_text(join(models, "human.vmdl"))
	// Only duplicate the VMDL. The skeleton and graph stay in the install.
	path := join(folder, "Assets/models/hero/player.vmdl")
	put_file(t, path, original)

	result, error := usecases.retarget_convert(s, {source = soldier, clips = {{clip = "Walk"}}, append_to = path, options = domain.DEFAULT_RETARGET_OPTIONS}, engine)
	if !testing.expect_value(t, error, "") || !testing.expect_value(t, len(result.written.clips), 1) {
		return
	}
	written := read_text(path)
	start := 0
	for start < len(original) && original[start] == written[start] {
		start += 1
	}
	testing.expect(t, original[start:] == written[start + len(written) - len(original):], "the model's own text changed")

	name := result.written.clips[0].name
	check, check_error := usecases.retarget_check_output(s, path, {name}, engine, images = false)
	testing.expect_value(t, check_error, "")
	if !testing.expect(t, len(check.checked) == 1 && check.checked[0].found, "the clip is not in the model") {
		return
	}
	read_steps := check.checked[0].footsteps

	// The footsteps are those found on the clip as it reads back.
	back, _ := usecases.retarget_open(s, path, context.allocator, engine, images = false)
	k := -1
	for c, i in back.clips {
		if c.name == name {
			k = i
		}
	}
	clip, _ := usecases.retarget_load_clip(s, back, k)
	markup := usecases.clip_markup_for(back, usecases.retarget_presets(s))
	want, _ := usecases.clip_events(&markup, clip, domain.DEFAULT_FOOT_CONTACTS)
	// The Soldier walks in place: its motion stays in it.
	travels := domain.clip_travels(back.skeleton, clip, usecases.clip_markup_hips(&markup), markup.profile)
	testing.expect_value(t, check.checked[0].extracted, travels ? "pelvis" : "")
	log.infof("%s: %d frames, footsteps %v, extracted %q", name, clip.frames, read_steps, check.checked[0].extracted)
	testing.expectf(t, len(read_steps) >= 2, "%d footsteps in a walk", len(read_steps))
	testing.expect_value(t, len(read_steps), len(want))
	for f, i in read_steps {
		testing.expect_value(t, f.attachment, f.foot == 0 ? "foot_L" : "foot_R")
		if i < len(want) {
			testing.expectf(t, abs(f.frame - want[i].frame) <= 1, "footstep %d at frame %g, found at %g", i, f.frame, want[i].frame)
		}
		if i > 0 {
			testing.expect(t, f.foot != read_steps[i - 1].foot, "two steps of one foot in a row")
		}
	}

	// The AnimGraph2 clip carries the same steps and the foot phases.
	found_anim := false
	for f in result.written.files {
		if f.kind != .Anim || !strings.has_suffix(f.path, ".anim") {
			continue
		}
		text := read_text(f.path)
		found_anim = true
		anim, skeleton, anim_error := vmdl.read_clip(text, name)
		testing.expect_value(t, anim_error, "")
		testing.expect(t, strings.has_suffix(skeleton, "/human.skel"))
		testing.expect(t, strings.has_prefix(anim.source, "models/hero/player_animations/"))
		testing.expect_value(t, len(anim.footsteps), len(read_steps))
		testing.expect_value(t, anim.extract_motion.bone, check.checked[0].extracted)
		testing.expect(t, strings.contains(text, "CFootEvent"), "no foot phases in the .anim")
	}
	testing.expect(t, found_anim, "a project copy lost the Human's AnimGraph2 skeleton")
}

// The finish a convert is given is what it writes: Soldier's Walk at twice
// the speed, 15 frames a second, not looping and its motion extracted reads
// back that way from the model, and the convert reports the clip's quality.
// Skipped without the fixture or an s&box install.
@(test)
a_converts_finish_is_written :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	soldier := "/tmp/toolgun-fixtures/threejs/gltf/Soldier.glb"
	s := adapters.os_services()
	engine := ""
	for e in usecases.every_engine(s) {
		if os.exists(join(e.path, "addons/citizen/Assets/models/citizen_human/human.vmdl")) {
			engine = e.path
			break
		}
	}
	if engine == "" || !os.exists(soldier) {
		return
	}
	models := join(engine, "addons/citizen/Assets/models/citizen_human")
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := join(folder, "human.vmdl")
	put_file(t, path, read_text(join(models, "human.vmdl")))
	put_file(t, join(folder, "animgraphs/human.ag"), read_text(join(models, "animgraphs/human.ag")))

	finish := domain.DEFAULT_FINISH
	finish.speed, finish.fps, finish.loop, finish.root_motion = 2, 15, .Off, .Extract
	result, error := usecases.retarget_convert(s, {source = soldier, clips = {{clip = "Walk"}}, append_to = path, options = domain.DEFAULT_RETARGET_OPTIONS, finish = finish}, engine)
	if !testing.expect_value(t, error, "") || !testing.expect_value(t, len(result.written.clips), 1) || !testing.expect_value(t, len(result.converted), 1) {
		return
	}
	c := result.converted[0]
	testing.expect(t, c.finished, "the clip's finish and quality are not reported")
	written := result.written.clips[0]
	testing.expect_value(t, written.fps, 15)
	testing.expect(t, !written.looping, "a clip asked not to loop loops")
	testing.expect_value(t, written.extracted, "pelvis")
	want := int(math.round(f32(c.frames - 1) / c.fps / 2 * 15)) + 1
	testing.expectf(t, abs(written.frames - want) <= 1, "%d frames written, %d at twice the speed and 15 fps", written.frames, want)

	back, _ := usecases.retarget_open(s, path, context.allocator, engine, images = false)
	k := -1
	for clip, i in back.clips {
		if clip.name == written.name {
			k = i
		}
	}
	if !testing.expectf(t, k >= 0, "%s is not in the model", written.name) {
		return
	}
	clip, load_error := usecases.retarget_load_clip(s, back, k)
	testing.expect_value(t, load_error, "")
	testing.expect_value(t, clip.fps, 15)
	testing.expect_value(t, clip.frames, written.frames)
	for a in read_animations(t, read_text(path)) {
		if a.name == written.name {
			testing.expect(t, !a.looping, "the model loops the clip")
			testing.expect_value(t, a.extract_motion.bone, "pelvis")
		}
	}
}

// A clip travels when its hips move along the ground by more than a tenth
// of the body's height; moving up and down is no travel.
@(test)
a_clip_travels_along_the_ground :: proc(t: ^testing.T) {
	skeleton := domain.Skeleton {
		bones = {{name = "hips", parent = -1, rest = domain.TRANSFORM_IDENTITY}},
	}
	profile := domain.Body_Profile {
		up     = {0, 0, 1},
		height = 70,
	}
	clip := domain.Clip {
		frames       = 2,
		bone_count   = 1,
		fps          = 30,
		translations = {{0, 0, 40}, {0, 0, 60}},
		rotations    = {1, 1},
		scales       = {{1, 1, 1}, {1, 1, 1}},
	}
	testing.expect(t, !domain.clip_travels(skeleton, clip, 0, profile), "rising counts as travel")
	clip.translations[1] = {8, 0, 40}
	testing.expect(t, domain.clip_travels(skeleton, clip, 0, profile), "8 units of 70 along the ground is no travel")
	clip.translations[1] = {6, 0, 40}
	testing.expect(t, !domain.clip_travels(skeleton, clip, 0, profile), "6 units of 70 counts as travel")
}
