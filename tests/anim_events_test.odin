package tests

import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/formats/model"
import "../src/formats/vmdl"

// A body of one box on a bone, at the end of an arm a metre long that turns
// at its other end, above the ground by rest. drawn skins it to the base more
// than to the arm, as the flank over a leg is.
@(private = "file")
made_body :: proc(rest: f32, drawn := false) -> domain.Anim_Body {
	context.allocator = context.temp_allocator
	bones := make([]model.Bone, 2)
	bones[0] = {name = "base", parent = -1, rest = {{0, rest, 0}, 1, {1, 1, 1}}}
	bones[1] = {name = "head", parent = 0, rest = model.TRANSFORM_IDENTITY}
	mesh: model.Mesh
	mesh.positions, mesh.joints, mesh.weights = make([][3]f32, 8), make([][4]u16, 8), make([][4]f32, 8)
	for &p, i in mesh.positions {
		p = {f32(i & 1) * .2 + .9, rest + f32(i >> 1 & 1) * .2, f32(i >> 2 & 1) * .2}
		mesh.joints[i], mesh.weights[i] = {1, 0, 0, 0}, drawn ? {.45, .55, 0, 0} : {1, 0, 0, 0}
	}
	meshes := make([]model.Mesh, 1)
	meshes[0] = mesh
	skeleton := model.Skeleton{bones = bones, unit_meters = 1}
	profile := domain.Body_Profile{up = {0, 1, 0}, forward = {0, 0, 1}, left = {1, 0, 0}, height = 2}
	return domain.anim_body(skeleton, {}, meshes, profile, 0, {}, {})
}

// A clip at 30 frames a second: where the base is and how far the head has
// turned, frame after frame.
@(private = "file")
made_take :: proc(body: domain.Anim_Body, frames: int, pose: proc(f: int) -> (height, degrees: f32)) -> domain.Anim_Take {
	context.allocator = context.temp_allocator
	clip := model.Clip{name = "made", fps = 30, frames = frames, bone_count = 2}
	clip.translations, clip.rotations, clip.scales = make([][3]f32, frames * 2), make([]quaternion128, frames * 2), make([][3]f32, frames * 2)
	for f in 0 ..< frames {
		height, degrees := pose(f)
		clip.translations[f * 2] = {0, height, 0}
		clip.rotations[f * 2] = 1
		clip.rotations[f * 2 + 1] = linalg.quaternion_angle_axis_f32(math.to_radians(degrees), {0, 0, 1})
		clip.scales[f * 2], clip.scales[f * 2 + 1] = {1, 1, 1}, {1, 1, 1}
	}
	return domain.anim_take(body, clip, false)
}

// A hammer that comes down faster and faster and is stopped is a hit on the
// frame it is stopped; one that slows down by itself is none, nor one that swings
// to and fro.
@(test)
anim_events_hear_a_hammer_that_is_stopped :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	body := made_body(1)
	struck := domain.anim_events(body, made_take(body, 30, proc(f: int) -> (height, degrees: f32) {
		s := f32(min(f, 12)) / 12
		return 1, 80 - 80 * s * s
	}), context.temp_allocator)
	testing.expect_value(t, len(struck), 1)
	if len(struck) == 1 {
		testing.expect_value(t, struck[0].kind, domain.Anim_Event_Kind.Hit)
		testing.expect_value(t, struck[0].frame, 12)
		testing.expect_value(t, struck[0].bone, 1)
		testing.expect(t, struck[0].strength > .3 && struck[0].strength < 1)
	}
	// Skin drawn along by the arm is no blow of the trunk it lies on.
	near := make([dynamic]domain.Anim_Event, context.temp_allocator)
	trunk := made_body(1, drawn = true)
	drawn := domain.anim_events(trunk, made_take(trunk, 30, proc(f: int) -> (height, degrees: f32) {
		s := f32(min(f, 12)) / 12
		return 1, 80 - 80 * s * s
	}), context.temp_allocator, &near)
	testing.expectf(t, len(drawn) == 0 && len(near) == 0, "%v, %v", drawn, near)
	// Too slow for a hit by a little, it is told of and no more.
	slower := domain.anim_events(body, made_take(body, 60, proc(f: int) -> (height, degrees: f32) {
		s := f32(min(f, 38)) / 38
		return 1, 80 - 80 * s * s
	}), context.temp_allocator, &near)
	testing.expect_value(t, len(slower), 0)
	testing.expectf(t, len(near) == 1 && near[0].frame == 38 && near[0].speed < near[0].least, "%v", near)
	eased := domain.anim_events(body, made_take(body, 30, proc(f: int) -> (height, degrees: f32) {
		s := f32(min(f, 20)) / 20
		return 1, 80 - 80 * s * s * (3 - 2 * s)
	}), context.temp_allocator)
	testing.expect_value(t, len(eased), 0)
	swung := domain.anim_events(body, made_take(body, 60, proc(f: int) -> (height, degrees: f32) {
		return 1, 60 * math.sin(f32(f) / 30 / .6 * math.TAU)
	}), context.temp_allocator)
	testing.expect_value(t, len(swung), 0)
}

// A body that falls lands on the frame it touches the ground, and its foot
// steps when it begins to stand: not for standing from the first frame, and not
// for a stand that goes on through a loop's end.
@(test)
anim_events_hear_a_foot_that_lands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	body := made_body(0)
	feet := make([]domain.Anim_Foot, 1, context.temp_allocator)
	feet[0] = {slot = "right", chain = []int{1, 1}, bone = 1}
	body.feet = feet
	take := made_take(body, 30, proc(f: int) -> (height, degrees: f32) {
		s := f32(f) / 30
		return max(1 - .5 * 9.81 * s * s, 0), 0
	})
	// It falls for .45 s: frame 14 is the first on the ground.
	stands := make([][]domain.Contact_Interval, 1, context.temp_allocator)
	stands[0] = []domain.Contact_Interval{{14, 29}}
	take.stands = stands
	events := domain.anim_events(body, take, context.temp_allocator)
	testing.expect_value(t, len(events), 2)
	kinds: bit_set[domain.Anim_Event_Kind]
	for e in events {
		kinds += {e.kind}
		testing.expect_value(t, e.frame, 14)
		testing.expect(t, e.strength > .3)
		testing.expect_value(t, e.slot, e.kind == .Step ? "right" : "")
	}
	testing.expect_value(t, kinds, bit_set[domain.Anim_Event_Kind]{.Step, .Land})

	// Up between its stands.
	lifted := made_take(body, 30, proc(f: int) -> (height, degrees: f32) {return f > 9 && f < 20 ? .3 : 0, 0})
	stands[0] = []domain.Contact_Interval{{0, 9}, {20, 29}}
	lifted.stands = stands
	testing.expect_value(t, steps_of(body, lifted), 20)
	lifted.loops = true
	testing.expect_value(t, steps_of(body, lifted), 20)
	// A loop whose foot comes down as it begins again.
	again := made_take(body, 30, proc(f: int) -> (height, degrees: f32) {return f > 9 && f < 29 ? .3 : 0, 0})
	stands[0] = []domain.Contact_Interval{{0, 9}}
	again.stands, again.loops = stands, true
	testing.expect_value(t, steps_of(body, again), 0)
	// Still on the spot, whatever stands are seen in it.
	still := made_take(body, 30, proc(f: int) -> (height, degrees: f32) {return 0, 0})
	stands[0] = []domain.Contact_Interval{{5, 9}, {20, 29}}
	still.stands = stands
	testing.expect_value(t, steps_of(body, still), -1)
}

// The frame of a clip's only step; -1 for none and -2 for more.
@(private = "file")
steps_of :: proc(body: domain.Anim_Body, take: domain.Anim_Take) -> (frame: int) {
	frame = -1
	for e in domain.anim_events(body, take, context.temp_allocator) {
		if e.kind == .Step {
			frame = frame == -1 ? e.frame : -2
		}
	}
	return
}

// A foot of a run is heard each time its sole comes down to the ground, though
// it never stands; not where it only goes by above it.
@(test)
anim_events_hear_a_foot_that_never_stands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	body := made_body(0)
	feet := make([]domain.Anim_Foot, 1, context.temp_allocator)
	feet[0] = {slot = "left", chain = []int{1, 1}, bone = 1, soles = []int{0}}
	body.feet = feet
	take := made_take(body, 40, proc(f: int) -> (height, degrees: f32) {
		down, by, again := f32(abs(f - 10)) * .05, .1 + f32(abs(f - 20)) * .05, f32(abs(f - 30)) * .05
		return min(down, by, again, .3), 0
	})
	take.stands = make([][]domain.Contact_Interval, 1, context.temp_allocator)
	steps := make([dynamic]int, context.temp_allocator)
	for e in domain.anim_events(body, take, context.temp_allocator) {
		if e.kind == .Step {
			append(&steps, e.frame)
		}
	}
	testing.expectf(t, len(steps) == 2 && steps[0] == 10 && steps[1] == 30, "it steps at %v", steps)
}

@(private = "file")
MODEL :: `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc29:version{3cec427c-1b0e-4d48-a90a-0436f33a6041} -->
{
	rootNode = 
	{
		_class = "RootNode"
		children = 
		[
			{
				_class = "AnimationList"
				children = 
				[
					{
						_class = "Folder"
						name = "moves"
						children = 
						[
							{
								_class = "AnimFile"
								name = "slam"
								children = 
								[
									{
										_class = "AnimEvent"
										event_class = "AE_CL_PLAYSOUND"
										event_frame = 3
										event_keys = 
										{
											name = "sounds/mine.sound"
										}
									},
								]
								source_filename = "models/slam.dmx"
							},
						]
					},
					{
						_class = "AnimFile"
						name = "walk"
						children = [ { _class = "ExtractMotion" root_bone_name = "hips" } ]
						source_filename = "models/walk.dmx"
					},
				]
			},
		]
		model_archetype = ""
	}
}
`

// Events go into their clips, in a folder or not, and the attachment into a
// list of its own; written again they are the same, others take their place,
// and the user's event stays as it was.
@(test)
anim_events_are_written_and_written_again :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	windows, _ := strings.replace_all(MODEL, "\n", "\r\n")
	for text in ([2]string{MODEL, windows}) {
		clips := []vmdl.Clip_Events {
			{clip = "slam", sounds = {{12, "sounds/hit.sound", "hand_R"}}},
			{clip = "walk", steps = {{frame = 7, foot = 1, volume = .75, leg = "back-right"}}},
			{clip = "not there", sounds = {{1, "sounds/hit.sound", "hand_R"}}},
		}
		once, error := vmdl.splice_events(text, clips, {{"hand_R", "hand_R"}})
		testing.expect_value(t, error, "")
		for part in ([?]string{"sounds/mine.sound", `name = "sounds/hit.sound"`, `attachment = "hand_R"`, "event_frame = 12", `parent_bone = "hand_R"`, `Leg = "back-right"`}) {
			testing.expectf(t, strings.count(once, part) == 1, "%s is there %d times", part, strings.count(once, part))
		}
		testing.expect_value(t, strings.count(once, "\r\n"), text == windows ? strings.count(once, "\n") : 0)
		places, _ := vmdl.event_places(once, {"slam", "walk", "not there"})
		testing.expect(t, len(places.attachments) == 1 && places.attachments[0].bone == "hand_R")
		testing.expect(t, places.listed[0] && places.listed[1] && !places.listed[2])
		testing.expect(t, !places.stepped[1], "its own steps are taken for the user's")

		again, _ := vmdl.splice_events(once, clips, nil)
		testing.expect_value(t, again, once)

		clips[0].sounds = {{20, "sounds/other.sound", "hand_R"}}
		clips[1].steps = nil
		other, _ := vmdl.splice_events(once, clips, nil)
		testing.expect_value(t, strings.count(other, "sounds/hit.sound"), 0)
		testing.expect_value(t, strings.count(other, "AE_FOOTSTEP"), 0)
		testing.expect_value(t, strings.count(other, "event_frame = 20"), 1)
		mine := `event_frame = 3`
		testing.expect_value(t, strings.count(other, mine), 1)
		clips[0].sounds = nil
		bare, _ := vmdl.splice_events(once, clips, nil)
		user := strings.index(bare, "AnimEvent")
		testing.expect(t, user > 0 && strings.count(bare, "AnimEvent") == 1 && strings.contains(bare, "sounds/mine.sound"))
	}
}
