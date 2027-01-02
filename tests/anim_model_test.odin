package tests

import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/model"
import "../src/formats/texture"
import "../src/formats/vmdl"
import "../src/usecases"

// A clip of a made body whose hips go by to(s), its feet held where they stand,
// and whose neck turns by nod(s) radians, forward and down when over 0.
@(private = "file")
acted :: proc(body: domain.Anim_Body, name: string, frames: int, to: proc(s: f32) -> [3]f32, nod: proc(s: f32) -> f32) -> domain.Clip {
	n := len(body.skeleton.bones)
	clip := domain.clip_for(body.skeleton, {name = name, fps = 30, frames = frames})
	rest, world, local := make([]domain.Transform, n), make([]domain.Transform, n), make([]domain.Transform, n)
	model.rest_world(body.skeleton, rest)
	for f in 0 ..< frames {
		s := f32(f) / 30
		for b, i in body.skeleton.bones {
			local[i] = b.rest
		}
		local[0].translation += to(s)
		local[domain.find_bone(body.skeleton, "neck")].rotation = linalg.quaternion_angle_axis_f32(nod(s), {0, 1, 0})
		goals := make([dynamic]domain.Anim_Goal)
		for foot in body.feet {
			append(&goals, domain.Anim_Goal{chain = foot.chain, at = rest[foot.bone].translation, rotation = rest[foot.bone].rotation, pole = {1, 0, 0}})
		}
		domain.anim_hold(body.skeleton, local, world, goals[:])
		for t, i in local {
			at := f * n + i
			clip.translations[at], clip.rotations[at], clip.scales[at] = t.translation, t.rotation, t.scale
		}
	}
	return clip
}

@(private = "file")
still :: proc(s: f32) -> [3]f32 {return 0}
@(private = "file")
level :: proc(s: f32) -> f32 {return 0}

// A nod that comes faster and faster for .2 s from half a second on and stops.
@(private = "file")
strikes :: proc(s: f32) -> f32 {
	x := clamp((s - .5) / .2, 0, 1)
	return s < .7 ? 1.3 * x * x : 1.3 * clamp(1 - (s - .8) / .8, 0, 1)
}

@(private = "file")
kinds_of :: proc(body: domain.Anim_Body, clip: domain.Clip) -> (count: [domain.Anim_Event_Kind]int, at: int) {
	for e in domain.anim_events(body, domain.anim_take(body, clip, false)) {
		count[e.kind] += 1
		at = e.frame
	}
	return
}

// A body whose legs give way lands though its feet stay on the ground; one that
// lies down slowly is not heard.
@(test)
anim_events_hear_a_body_come_down_on_itself :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	body := made_anim_body(2)
	drops, at := kinds_of(body, acted(body, "drops", 50, proc(s: f32) -> [3]f32 {return {0, 0, -min(.5 * 981 * max(s - .5, 0) * max(s - .5, 0), 50)}}, level))
	testing.expectf(t, drops[.Land] == 1, "%v", drops)
	testing.expectf(t, at >= 20 && at <= 26, "it lands on frame %d", at)
	lies, _ := kinds_of(body, acted(body, "lies down", 150, proc(s: f32) -> [3]f32 {return {0, 0, -50 * clamp(s / 4, 0, 1)}}, level))
	testing.expectf(t, lies[.Land] == 0, "%v", lies)
}

// A head that strikes is a hit, also while the body leans back against it; one
// that whips back as the body is thrown back strikes nothing.
@(test)
anim_events_hear_no_hit_in_a_stagger :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	body := made_anim_body(2)
	back :: proc(s: f32) -> [3]f32 {return {-8 * clamp((s - .5) / .2, 0, 1), 0, -6}}
	away :: proc(s: f32) -> f32 {return -strikes(s)}
	for c in ([]struct {
		what: string,
		to:   proc(s: f32) -> [3]f32,
		nod:  proc(s: f32) -> f32,
		hits: int,
	}{{"strikes", still, strikes, 1}, {"strikes and leans back", back, strikes, 1}, {"is thrown back", back, away, 0}}) {
		count, _ := kinds_of(body, acted(body, c.what, 60, c.to, c.nod))
		testing.expectf(t, count[.Hit] == c.hits, "%s: %d hits", c.what, count[.Hit])
	}
}

// What the contract says of a loop goes before what the clip looks like, and
// what the user says now before both. A mended clip takes the drawn one's place
// with all that is set on it. Sounds are put in by hand and found, a step once.
@(test)
anim_model_keeps_what_is_said_of_its_clips :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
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

	// A model without clips has a contract all the same.
	bare, bare_error := usecases.anim_open(s, source, nil, "", "")
	testing.expect_value(t, bare_error, "")
	testing.expect_value(t, usecases.anim_contract_save(s, bare, nil, ""), "")
	testing.expect(t, strings.contains(read_text(join(folder, "beast.anim.json")), "foot_2_R"))

	path := join(folder, "Assets", "beast.vmdl")
	_, walk_error := usecases.walk_run(s, source, {settings = domain.WALK_SETTINGS, forms = {.Clip}, to = path, name = "walk"}, "")
	testing.expect_value(t, walk_error, "")
	peck := join(folder, "peck.dmx")
	put_file(t, peck, string(dmx.write_animation(skeleton, acted(made_anim_body(2), "peck", 60, still, strikes), "peck")))
	put_file(t, join(folder, "Assets", "beast.anim.json"), `{"clips": {"nod": {"loops": true}, "peck": {"loops": true}}}`)
	put :: proc(t: ^testing.T, s: usecases.Services, path, file, name: string, loop: Maybe(bool)) {
		_, error := usecases.retarget_append(s, path, {file = file, clips = {{as_name = name}}, loop = loop}, "")
		testing.expect_value(t, error, "")
	}
	put(t, s, path, peck, "tap", nil)
	put(t, s, path, peck, "nod", nil)
	put(t, s, path, peck, "peck", false)
	loops :: proc(s: usecases.Services, path: string) -> map[string]bool {
		opened, _ := usecases.retarget_open(s, path, images = false)
		out := make(map[string]bool)
		for c, i in opened.clips {
			out[c.name] = opened.clip_sources[i].looping
		}
		return out
	}
	now := loops(s, path)
	testing.expectf(t, len(now) == 4 && now["walk"] && !now["tap"] && now["nod"] && !now["peck"], "%v", now)

	// That one of them is not as the contract has it is told.
	session, open_error := usecases.anim_open(s, path, nil, "", "")
	testing.expect_value(t, open_error, "")
	{
		reader: usecases.Anim_Reader
		clips, _ := usecases.anim_chosen(session, nil)
		usecases.anim_reader_start(&reader, s, session, clips)
		defer usecases.anim_reader_end(&reader)
		checked, _ := usecases.anim_check_clips(&reader, false)
		for c in checked {
			told := 0
			for f in c.found {
				told += int(f.kind == .Seam && f.part == "")
			}
			testing.expectf(t, told == int(c.name == "peck"), "%s: told %d times", c.name, told)
		}
	}

	// In place of the drawn one.
	own, _ := strings.replace_all(read_text(path), `activity_name = ""`, `activity_name = "ACT_MINE"`)
	put_file(t, path, own)
	takes, _, _ := usecases.anim_takes(s, session, {"walk"})
	testing.expect_value(t, len(takes), 1)
	files, _, write_error := usecases.anim_write_clips(s, session, {takes[0].clip}, path, "_balanced", false, "", replace = true)
	testing.expect_value(t, write_error, "")
	after := read_text(path)
	for word in ([?]string{"AE_FOOTSTEP", "ACT_MINE", "AnimFile", "looping = true"}) {
		testing.expectf(t, strings.count(after, word) == strings.count(own, word), "%s: %d times, not %d", word, strings.count(after, word), strings.count(own, word))
	}
	testing.expect(t, strings.contains(after, "walk_balanced.dmx") && !strings.contains(after, "/walk.dmx"), "walk plays its old file")
	testing.expect(t, os.exists(join(folder, "Assets", "beast_animations", "walk.dmx")), "the drawn frames are gone")
	kept := false
	for f in files {
		kept ||= strings.has_suffix(f, ".bak") && read_text(f) == own
	}
	testing.expect(t, kept, "the model as it was is kept")
	_, _, write_error = usecases.anim_write_clips(s, session, {{name = "none", frames = 1, bone_count = takes[0].clip.bone_count, fps = 30}}, path, "_balanced", false, "", replace = true)
	testing.expectf(t, strings.contains(write_error, "none"), "%s", write_error)

	// A sound by hand, from a .wav.
	put_file(t, join(folder, "Assets", "sounds", "fall.wav"), "RIFF")
	session, _ = usecases.anim_open(s, path, nil, "", "")
	heard, _, _ := usecases.anim_events_find(s, session, nil)
	adds := []usecases.Event_Add{{"peck", .5, "sounds/fall.wav", "head"}}
	wrote, events_error := usecases.anim_events_write(s, session, heard, {}, "", adds, true)
	testing.expect_value(t, events_error, "")
	testing.expect_value(t, wrote.events, 1)
	testing.expect(t, strings.contains(read_text(join(folder, "Assets", "sounds", "fall.sound")), "sounds/fall.vsnd"))
	once := read_text(path)
	testing.expect_value(t, strings.count(once, vmdl.SOUND_EVENT), 1)
	testing.expect_value(t, strings.count(once, "AE_FOOTSTEP"), strings.count(own, "AE_FOOTSTEP"))
	wrote, _ = usecases.anim_events_write(s, session, heard, {}, "", adds, true)
	testing.expect(t, wrote.backup == "" && read_text(path) == once, "put in twice")

	// Each step by the sound given, and by that alone; the one put in by hand
	// stays.
	_, events_error = usecases.anim_events_write(s, session, heard, {.Step = "sounds/step.sound", .Land = "", .Hit = ""}, "")
	testing.expect_value(t, events_error, "")
	all := read_text(path)
	testing.expect_value(t, strings.count(all, "AE_FOOTSTEP"), 0)
	testing.expectf(t, strings.count(all, "sounds/step.sound") >= 4, "%d steps", strings.count(all, "sounds/step.sound"))
	testing.expect_value(t, strings.count(all, "sounds/fall.sound"), 1)
	_, events_error = usecases.anim_events_write(s, session, heard, {}, "", {{"peck", 9, "sounds/fall.sound", ""}}, true)
	testing.expectf(t, strings.contains(events_error, "9.00 s"), "%s", events_error)
}

// Blender writes its remarks once more behind the pixels.
@(test)
a_png_with_remarks_behind_its_pixels_is_read :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	context.allocator = context.temp_allocator
	pixels := make([]u8, 4 * 4 * 4)
	for &p, i in pixels {
		p = i % 4 == 3 ? 255 : u8(i * 3)
	}
	whole := string(texture.encode_png({width = 4, height = 4, pixels = pixels}))
	end := strings.last_index(whole, "IEND") - 4
	remark := "\x00\x00\x00\x04eXIfMM\x00*\x00\x00\x00\x00"
	data := strings.concatenate({whole[:end], remark, whole[end:]})
	image, ok := texture.decode(transmute([]byte)data, "remarks")
	testing.expect(t, ok && image.width == 4 && string(image.pixels) == string(pixels), fmt.tprint(ok))
}
