package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/model"
import "../src/formats/vmdl"
import "../src/jsondoc"
import "../src/usecases"

@(private = "file")
Made :: struct {
	walk: domain.Walk_Body,
	clip: domain.Walk_Clip,
	gait: domain.Walk_Gait,
}

// A walk as the command makes one, at a share of the body's own speed.
@(private = "file")
made_walk :: proc(t: ^testing.T, body: domain.Anim_Body, times: f32, settings := domain.WALK_SETTINGS, loc := #caller_location) -> (made: Made) {
	ok: bool
	made.walk, ok = domain.walk_body(body)
	testing.expect(t, ok, "it has legs", loc = loc)
	ranges := domain.walk_ranges(made.walk, settings)
	if !testing.expect(t, len(ranges) > 0, "it has a gait", loc = loc) {
		return
	}
	speed := min(domain.walk_own_speed(made.walk) * times, ranges[len(ranges) - 1].to * .9)
	for range in ranges {
		if speed <= range.to {
			made.gait = range.gait
			break
		}
	}
	pace, fits := domain.walk_pace(made.walk, made.gait, speed, settings)
	testing.expectf(t, fits, "%v at %v fits", made.gait, speed, loc = loc)
	made.clip, ok = domain.walk_clip(made.walk, pace, settings, settings.turn != 0, "walk")
	testing.expect(t, ok, "the legs reach", loc = loc)
	return
}

// A foot that is down stays where it is, the clip comes round and nothing is
// wrong with it, for any number of legs, a mouse and a giant, slow and fast.
@(test)
walk_feet_stay_where_they_are_put :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for pairs in ([?]int{1, 2, 3, 4}) {
		for scale in ([?]f32{.05, 1, 20}) {
			for times in ([?]f32{.5, 1, 2.5}) {
				body := made_anim_body(pairs, scale)
				made := made_walk(t, body, times)
				m := domain.walk_measure(made.walk, made.clip)
				length := domain.anim_mm(body, made.walk.legs[0].length)
				testing.expectf(t, m.slide < .01 * length, "%d pairs at %v, %v times: slides %v of %v mm", pairs, scale, times, m.slide, length)
				testing.expectf(t, m.seam < .0001 * length, "%d pairs at %v, %v times: the loop is open by %v mm", pairs, scale, times, m.seam)
				for f in domain.anim_check(body, domain.anim_take(body, made.clip.clip, true)) {
					own := f.kind == .Slide || f.kind == .Float || f.kind == .Floor || f.kind == .Seam
					testing.expectf(t, f.severity != .Fault && !own, "%d pairs at %v, %v times: %v of %s by %v mm (most %v)", pairs, scale, times, f.kind, f.part, f.value, f.limit)
				}
			}
		}
	}
}

// Enough feet stand: one of two, three of four and more, also where a leg is
// missing.
@(test)
walk_keeps_enough_feet_down :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	settings := domain.WALK_SETTINGS
	settings.gait = .Walk
	for legs in ([?]int{2, 3, 4, 5, 6, 7, 8}) {
		body := made_anim_body((legs + 1) / 2)
		body.feet = body.feet[len(body.feet) - legs:]
		for times in ([?]f32{.4, 1, 3}) {
			made := made_walk(t, body, times, settings)
			m := domain.walk_measure(made.walk, made.clip)
			least := legs == 2 ? 1 : legs == 3 ? 2 : 3
			testing.expectf(t, m.down >= least, "%d legs at %v times, %v: %d down", legs, times, made.gait, m.down)
		}
	}
}

// How long after leg a leg b comes down, as a share of a cycle.
// A person goes over a nearly straight leg, and does not walk crouched.
@(test)
walk_goes_over_a_straight_leg :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	body := made_anim_body(1, 1)
	for times in ([?]f32{.6, 1}) {
		made := made_walk(t, body, times)
		p, frames := made.clip.pace, made.clip.clip.frames - 1
		for leg, l in made.walk.legs {
			phase := p.offsets[l] + p.duty * .5 - made.clip.from
			at := int(math.round((phase - math.floor(phase)) * f32(frames)))
			world := made_world(body, made.clip.clip, at)
			hip, foot := world[leg.chain[0]].translation, world[leg.chain[len(leg.chain) - 1]].translation
			stretched := linalg.distance(hip, foot) / leg.length
			testing.expectf(t, stretched > .955, "at %v of its speed leg %d is stretched %v in the middle of its stand", times, l, stretched)
		}
	}
}

@(private = "file")
after :: proc(p: domain.Walk_Pace, a, b: int) -> f32 {
	d := p.offsets[b] - p.offsets[a]
	return d - math.floor(d)
}

@(private = "file")
leg_at :: proc(w: domain.Walk_Body, left: bool, row: int) -> int {
	for leg, i in w.legs {
		if leg.left == left && leg.row == row {
			return i
		}
	}
	return -1
}

// Two legs take turns; four go hind left, front left, hind right, front right;
// six and eight go from the back to the front along a side when slow, and by
// every second foot when fast.
@(test)
walk_legs_go_in_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	near :: proc(t: ^testing.T, got, want: f32, what: string, loc := #caller_location) {
		testing.expectf(t, abs(got - want) < .001, "%s: %v, not %v", what, got, want, loc = loc)
	}
	pace :: proc(t: ^testing.T, pairs: int, gait: domain.Walk_Gait) -> (w: domain.Walk_Body, p: domain.Walk_Pace) {
		w, _ = domain.walk_body(made_anim_body(pairs))
		ok: bool
		p, ok = domain.walk_pace(w, gait, domain.walk_fastest(w, gait, domain.WALK_SETTINGS) * .5, domain.WALK_SETTINGS)
		testing.expectf(t, ok, "%d pairs in a %v", pairs, gait)
		return
	}
	for pairs in 1 ..= 4 {
		w, p := pace(t, pairs, .Walk)
		for row in 0 ..< pairs {
			near(t, after(p, leg_at(w, true, row), leg_at(w, false, row)), .5, "left and right")
			if row > 0 {
				near(t, after(p, leg_at(w, true, row - 1), leg_at(w, true, row)), 1 / f32(2 * pairs), "the next one forward")
				testing.expect(t, w.legs[leg_at(w, true, row)].home.x > w.legs[leg_at(w, true, row - 1)].home.x, "rows count from the back")
			}
		}
	}
	for pairs in 1 ..= 4 {
		w, p := pace(t, pairs, .Alternate)
		for row in 0 ..< pairs {
			near(t, after(p, leg_at(w, true, row), leg_at(w, false, row)), .5, "left and right")
			if row > 0 {
				near(t, after(p, leg_at(w, true, row - 1), leg_at(w, true, row)), .5, "neighbours")
			}
		}
	}
}

// Bodies of one shape move alike: four times the size goes twice as fast with
// steps that take twice as long.
@(test)
walk_scales_with_size :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	small, _ := domain.walk_body(made_anim_body(2, 1))
	large, _ := domain.walk_body(made_anim_body(2, 4))
	a, b := domain.walk_own_speed(small), domain.walk_own_speed(large)
	testing.expectf(t, abs(b / a - 2) < .01, "speeds %v and %v", a, b)
	p, _ := domain.walk_pace(small, .Walk, a * .8, domain.WALK_SETTINGS)
	q, _ := domain.walk_pace(large, .Walk, b * .8, domain.WALK_SETTINGS)
	testing.expectf(t, abs(q.cycle / p.cycle - 2) < .02, "cycles %v and %v", p.cycle, q.cycle)
	// Past its fastest there is no walk, and a run leaves the ground.
	top := domain.walk_fastest(small, .Alternate, domain.WALK_SETTINGS)
	_, ok := domain.walk_pace(small, .Alternate, top * 1.05, domain.WALK_SETTINGS)
	testing.expect(t, !ok, "no pace is faster than the fastest")
	fast, _ := domain.walk_pace(small, .Alternate, top * .95, domain.WALK_SETTINGS)
	testing.expectf(t, fast.duty < .5, "at a fast trot a foot stands %v of the time", fast.duty)
}

// A curve turns the body by what was asked for and the feet stay down in it.
@(test)
walk_turns :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	settings := domain.WALK_SETTINGS
	settings.turn = -40
	for pairs in 1 ..= 3 {
		body := made_anim_body(pairs)
		made := made_walk(t, body, 1, settings)
		m := domain.walk_measure(made.walk, made.clip)
		testing.expectf(t, m.slide < .01 * domain.anim_mm(body, made.walk.legs[0].length), "%d pairs slide %v mm in a curve", pairs, m.slide)
		c := made.clip.clip
		first, last := made_world(body, c, 0), made_world(body, c, c.frames - 1)
		turned := domain.heading_turn(first[body.hips].rotation, last[body.hips].rotation, body.profile)
		want := settings.turn * f32(c.frames - 1) / c.fps
		testing.expectf(t, abs(turned - want) < .1, "turned %v degrees, not %v", turned, want)
	}
}

@(private = "file")
made_world :: proc(body: domain.Anim_Body, clip: domain.Clip, frame: int) -> []domain.Transform {
	local := make([]domain.Transform, len(body.skeleton.bones))
	world := make([]domain.Transform, len(body.skeleton.bones))
	domain.anim_frame(clip, frame, local)
	domain.anim_world(body.skeleton, local, world)
	return world
}

// Nothing to stand on is said, not walked on.
@(test)
walk_needs_legs :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	body := made_anim_body(2)
	body.feet = nil
	_, ok := domain.walk_body(body)
	testing.expect(t, !ok)
}

// Feet that hang on the model's root and not on their legs are put on them,
// and the clip that comes back moves the model's own bones to the same places.
@(test)
walk_joins_feet_that_are_apart :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton, meshes := made_body(2)
	rest := make([]domain.Transform, len(skeleton.bones))
	model.rest_world(skeleton, rest)
	for &bone, i in skeleton.bones {
		if strings.has_prefix(bone.name, "foot") {
			bone.parent = 0
			bone.rest.translation = rest[i].translation - rest[0].translation
		}
	}
	mapping, _ := domain.detect_mapping(skeleton, nil)
	body := domain.anim_body(skeleton, {}, meshes, domain.build_profile(skeleton, mapping), 0, {}, {})
	testing.expect_value(t, len(body.feet), 4)
	for foot in body.feet {
		testing.expectf(t, foot.loose >= 0 && strings.has_prefix(skeleton.bones[foot.loose].name, "foot"), "%s has its foot", foot.slot)
	}
	join, apart := domain.anim_join_feet(body)
	if !testing.expect(t, apart) {
		return
	}
	on := domain.anim_body(join.skeleton, {}, domain.anim_join_meshes(join, meshes), domain.build_profile(join.skeleton, mapping), join.to[0], {}, {})
	made := made_walk(t, on, 1)
	back := domain.anim_unjoin(join, skeleton, made.clip.clip)
	for f in 0 ..< back.frames {
		own, joined := made_world(body, back, f), made_world(on, made.clip.clip, f)
		for i in 0 ..< len(skeleton.bones) {
			off := linalg.length(own[i].translation - joined[join.to[i]].translation)
			testing.expectf(t, off < .001 * body.size, "%s is %v off on frame %d", skeleton.bones[i].name, off, f)
		}
	}
}

// Written into a project: the clip loops with a footstep for each foot, one of
// the same name stays, and the component finds in the file all it reads.
@(test)
walk_writes_clip_and_component :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	folder := temp_folder(t)
	defer os.remove_all(folder)
	put_file(t, join(folder, "game.sbproj"), `{"Title": "game", "Type": "game", "Org": "local", "Ident": "game", "Schema": 1}`)
	skeleton, meshes := made_body(2)
	mesh := meshes[0]
	mesh.normals, mesh.uvs = make([][3]f32, len(mesh.positions)), make([][2]f32, len(mesh.positions))
	source := join(folder, "beast.dmx")
	put_file(t, source, string(dmx.write_model(skeleton, {mesh}, {"skin"}, "beast")))
	path := join(folder, "Assets", "beast.vmdl")
	request := usecases.Walk_Request{settings = domain.WALK_SETTINGS, forms = {.Clip, .Live}, to = path, name = "walk"}
	result, error := usecases.walk_run(s, source, request, "")
	testing.expect_value(t, error, "")
	testing.expect(t, result.written && result.legs == 4 && result.clip == "walk")

	text, _ := os.read_entire_file(path, context.allocator)
	listed, _ := vmdl.listed_animations(string(text))
	testing.expect_value(t, len(listed), 1)
	testing.expect_value(t, strings.count(string(text), "AE_FOOTSTEP"), 4)
	testing.expect(t, strings.contains(string(text), "looping = true"))

	component, _ := os.read_entire_file(join(folder, "Code", "Toolgun", "ToolgunWalk.cs"), context.allocator)
	testing.expect(t, string(component) == string(usecases.WALK_COMPONENT), "the component is in the project")
	live, _ := os.read_entire_file(join(folder, "Assets", "beast.walk"), context.allocator)
	value, parse_error, parsed := jsondoc.parse(string(live))
	testing.expect_value(t, parse_error, "")
	if testing.expect(t, parsed) {
		every_key :: proc(t: ^testing.T, value: jsondoc.Value, component: string) {
			#partial switch v in value {
			case jsondoc.Object:
				for m in v {
					testing.expectf(t, strings.has_prefix(m.key, "__") || strings.contains(component, fmt.tprintf(" %s {{ get; set; }}", m.key)), "the component has no %s", m.key)
					every_key(t, m.value, component)
				}
			case jsondoc.Array:
				for item in v {
					every_key(t, item, component)
				}
			}
		}
		every_key(t, value, string(component))
	}

	// Again, into the model itself: the walk it made before makes way, and what
	// the user did to it there stays.
	own, _ := strings.replace_all(string(text), `activity_name = ""`, `activity_name = "ACT_WALK"`)
	put_file(t, path, own)
	text = transmute([]byte)own
	request.to, request.forms = "", {.Clip}
	request.settings.speed = result.speed * .8
	old_keys := read_text(join(folder, "Assets", "beast_animations", "walk.dmx"))
	result, error = usecases.walk_run(s, path, request, "")
	testing.expect_value(t, error, "")
	testing.expect_value(t, result.clip, "walk")
	again, _ := os.read_entire_file(path, context.allocator)
	listed, _ = vmdl.listed_animations(string(again))
	testing.expect_value(t, len(listed), 1)
	testing.expect_value(t, strings.count(string(again), "AE_FOOTSTEP"), 4)
	testing.expect(t, strings.contains(string(again), "ACT_WALK"))
	testing.expect(t, read_text(join(folder, "Assets", "beast_animations", "walk.dmx")) != old_keys, "the walk has other keys")
	backed := false
	for f in result.files {
		if f.kind == .Backup {
			old, _ := os.read_entire_file(f.path, context.allocator)
			backed = string(old) == string(text)
		}
	}
	testing.expect(t, backed, "the model as it was is kept")

	// A clip without the note is the user's, whatever its name: it stays, and the
	// one made beside it is the one that makes way after that.
	mine, _ := strings.replace_all(string(again), usecases.anim_made_note("walk"), "mine")
	put_file(t, path, mine)
	for _ in 0 ..< 2 {
		result, error = usecases.walk_run(s, path, request, "")
		testing.expect_value(t, error, "")
		testing.expect_value(t, result.clip, "walk_2")
	}
	listed, _ = vmdl.listed_animations(read_text(path))
	testing.expect_value(t, len(listed), 2)
	testing.expect(t, strings.contains(read_text(path), `note = "mine"`))
}

// What a walk began is taken away again when it cannot be finished, and nothing
// else is.
@(test)
walk_leaves_nothing_half_made :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	folder := temp_folder(t)
	defer os.remove_all(folder)
	skeleton, meshes := made_body(2)
	source := join(folder, "one", "Assets", "models", "beast.dmx")
	put_file(t, source, string(dmx.write_model(skeleton, meshes, {"skin"}, "beast")))
	path := join(folder, "one", "Assets", "models", "beast.vmdl")
	request := usecases.Walk_Request{settings = domain.WALK_SETTINGS, forms = {.Clip}, to = path, name = "walk"}
	_, error := usecases.walk_run(s, source, request, "")
	testing.expect_value(t, error, "")

	// Another project does not have the files the model is made of.
	there := join(folder, "two", "Assets", "models")
	put_file(t, join(there, "mine.txt"), "mine")
	request.to = join(there, "beast.vmdl")
	for _ in 0 ..< 2 {
		_, error = usecases.walk_run(s, path, request, "")
		testing.expectf(t, strings.contains(error, "no skeleton found"), "%s", error)
		entries, _ := s.files.list_directory(there, context.allocator)
		testing.expect_value(t, len(entries), 1)
	}
	testing.expect(t, os.exists(path))

	_, error = usecases.walk_run(s, join(folder, "nothere.fbx"), {settings = domain.WALK_SETTINGS, forms = {.Clip}, name = "walk"}, "")
	testing.expectf(t, strings.contains(error, "no file"), "%s", error)
}
