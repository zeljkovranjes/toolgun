package tests

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/model"
import "../src/jsondoc"
import "../src/usecases"

// A model file with many clips, each the sway of a body.
@(private = "file")
many_clips :: proc(t: ^testing.T, s: usecases.Services, folder, name: string, count: int) -> string {
	skeleton, meshes := made_body(1)
	mesh := &meshes[0]
	mesh.normals, mesh.uvs = make([][3]f32, len(mesh.positions)), make([][2]f32, len(mesh.positions))
	body := made_anim_body(1)
	clips := make([]domain.Clip, count)
	for &clip, i in clips {
		clip = made_sway(body)
		clip.name = fmt.aprintf("sway_%d", i)
	}
	conversion := usecases.Conversion{source = {skeleton = skeleton, meshes = meshes, materials = make([]domain.Material, 1), model_scale = 1, kind = .GLTF}, materials = make([]model.Source_Material, 1), clips = clips}
	conversion.source.materials[0].name, conversion.source.materials[0].texture = "skin", -1
	conversion.materials[0] = model.SOURCE_MATERIAL_DEFAULT
	path := join(folder, name)
	_, error := usecases.convert_write(s, &conversion, {to = path})
	testing.expect_value(t, error, "")
	return path
}

@(private = "file")
watched: string
@(private = "file")
times_read: int

@(private = "file")
watched_read :: proc(path: string, allocator: runtime.Allocator) -> (data: []byte, ok: bool) {
	if path == watched {
		times_read += 1
	}
	return adapters.os_services().files.read_file(path, allocator)
}

// A file is read once for all its clips, and a clip gives back the room it took:
// forty need hardly more than four.
@(test)
anim_reads_each_file_once_in_one_clips_room :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s := adapters.os_services()
	folder := temp_folder(t)
	defer os.remove_all(folder)
	took: [2]int
	room: [2]uint
	poses: int
	for count, k in ([2]int{4, 40}) {
		path := many_clips(t, s, folder, fmt.aprintf("many_%d.glb", count), count)
		session, error := usecases.anim_open(s, path, nil, "", "")
		if !testing.expect_value(t, error, "") {
			return
		}
		testing.expect_value(t, len(session.source.clips), count)
		clips, _ := usecases.anim_chosen(session, nil)
		quiet := s
		quiet.files.read_file = watched_read
		watched, times_read = path, 0
		tracker: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracker, runtime.heap_allocator())
		defer mem.tracking_allocator_destroy(&tracker)
		{
			context.allocator = mem.tracking_allocator(&tracker)
			context.temp_allocator = context.allocator
			reader: usecases.Anim_Reader
			usecases.anim_reader_start(&reader, quiet, session, clips)
			checked, _ := usecases.anim_check_clips(&reader, false)
			testing.expect_value(t, len(checked), count)
			testing.expect_value(t, len(reader.unread), 0)
			room[k] = reader.arena.total_reserved
			usecases.anim_reader_end(&reader)
		}
		testing.expect_value(t, times_read, 1)
		took[k] = int(tracker.peak_memory_allocated)
		n := len(session.body.skeleton.bones)
		poses = 61 * (n * size_of(domain.Transform) + len(session.body.outline) * size_of([3]f32))
		for _, entry in tracker.allocation_map {
			_ = runtime.mem_free(entry.memory, runtime.heap_allocator())
		}
	}
	testing.expectf(t, room[1] <= room[0] + 2 << 20, "the last of 4 clips has %d KB of room, that of 40 has %d", room[0] >> 10, room[1] >> 10)
	// What stays of 36 more clips is less than the poses and skin of four.
	testing.expectf(t, took[1] - took[0] < 4 * poses, "4 clips leave %d KB, 40 leave %d; one has %d KB of poses and skin", took[0] >> 10, took[1] >> 10, poses >> 10)
}

// What was written into NAME.anim.json by hand stays when it is saved again,
// what toolgun does not know and the order too; clips it had no word on come in.
@(test)
anim_contract_is_added_to :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := many_clips(t, s, folder, "beast.glb", 2)
	contract := join(folder, "beast.anim.json")
	OWN :: `{"comment": "mine", "clips": {"Run": {"ignore": ["slide"], "why": "ice"}, "Sway_0": {"ignore": ["jolt"]}}, "x_tool": [1, 2.50], "feet": ["foot_1_L", "typo_bone"], "limits": {"slide_mm": 40}}`
	put_file(t, contract, OWN)
	session, error := usecases.anim_open(s, path, nil, "", "")
	testing.expect_value(t, error, "")
	notes := strings.join(session.notes, "\n")
	for word in ([?]string{"typo_bone", "x_tool", "why", "Run"}) {
		testing.expectf(t, strings.contains(notes, word), "%s is not noted: %s", word, notes)
	}
	testing.expectf(t, !strings.contains(notes, "comment"), "%s", notes)
	reader: usecases.Anim_Reader
	clips, _ := usecases.anim_chosen(session, {"sway_1", "sway_0"})
	usecases.anim_reader_start(&reader, s, session, clips)
	defer usecases.anim_reader_end(&reader)
	checked, _ := usecases.anim_check_clips(&reader, false)
	contract_kept(t, usecases.anim_contract_save(s, session, checked, ""))
	value, parse_error, _ := jsondoc.parse(read_text(contract))
	testing.expect_value(t, parse_error, "")
	own, _, _ := jsondoc.parse(OWN)
	now := value.(jsondoc.Object)
	for m, i in own.(jsondoc.Object) {
		testing.expect_value(t, now[i].key, m.key)
		if m.key != "clips" {
			testing.expect_value(t, jsondoc.to_line(now[i].value), jsondoc.to_line(m.value))
		}
	}
	rules, _ := jsondoc.get(now, "clips")
	list := rules.(jsondoc.Object)
	testing.expect_value(t, len(list), 3)
	testing.expect_value(t, jsondoc.to_line(list[0].value), `{"ignore":["slide"],"why":"ice"}`)
	testing.expect_value(t, jsondoc.to_line(list[1].value), `{"ignore":["jolt"]}`)
	testing.expect_value(t, list[2].key, "sway_1")
	// Once more changes nothing.
	before := read_text(contract)
	contract_kept(t, usecases.anim_contract_save(s, session, checked, ""))
	testing.expect_value(t, read_text(contract), before)
}

// A clip file with a clip called as one of the model's: the file's is meant, and
// two of one name made in one run get two files.
@(test)
anim_tells_clips_of_one_name_apart :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := many_clips(t, s, folder, "beast.glb", 1)
	skeleton, _ := made_body(1)
	longer := made_sway(made_anim_body(1), 20)
	file := join(folder, "more", "sway_0.dmx")
	put_file(t, file, string(dmx.write_animation(skeleton, longer, "anything")))
	session, error := usecases.anim_open(s, path, {file}, "", "")
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, len(session.source.clips), 2)
	testing.expect_value(t, session.source.clips[1].name, "sway_0")
	clips, _ := usecases.anim_chosen(session, {"sway_0"})
	testing.expect(t, len(clips) == 1 && clips[0] == 1)
	_, error = usecases.anim_chosen(session, {"Wolk"})
	testing.expectf(t, strings.contains(error, "sway_0"), "%s", error)

	takes, _, _ := usecases.anim_takes(s, session, nil)
	if !testing.expect_value(t, len(takes), 2) {
		return
	}
	testing.expect(t, takes[0].clip.frames != takes[1].clip.frames)
	made := []domain.Clip{takes[0].clip, takes[1].clip}
	files, _, write_error := usecases.anim_write_clips(s, session, made, join(folder, "out.dmx"), "_fitted", false, "")
	testing.expect_value(t, write_error, "")
	testing.expect_value(t, len(files), 2)
	for made_file, i in files {
		back, _, _ := dmx.read_clip(transmute([]byte)read_text(made_file), 0)
		testing.expect_value(t, back.frames, made[i].frames)
	}
	_, _, write_error = usecases.anim_write_clips(s, session, made, join(folder, "out.dmx"), "_fitted", false, "")
	testing.expectf(t, strings.contains(write_error, "--overwrite"), "%s", write_error)

	// A file for another skeleton is no clip of this model.
	stranger := skeleton
	stranger.bones = make([]domain.Bone, len(skeleton.bones))
	for bone, i in skeleton.bones {
		stranger.bones[i] = bone
		stranger.bones[i].name = fmt.aprintf("other:%d", i)
	}
	put_file(t, file, string(dmx.write_animation(stranger, longer, "anything")))
	_, error = usecases.anim_open(s, path, {file}, "", "")
	testing.expectf(t, strings.contains(error, "none of"), "%s", error)
}

@(private = "file")
stood_in: string

// As the system gives a bare name in the folder worked in.
@(private = "file")
from_folder :: proc(path: string, allocator: runtime.Allocator) -> string {
	return strings.contains(path, "/") || strings.contains(path, "\\") ? adapters.os_services().files.absolute_path(path, allocator) : strings.concatenate({stood_in, "/", path}, allocator)
}

// A model named alone, in its own folder, has the contract beside it; what is
// added to that leaves the user's comments, and the file as it was is kept.
@(test)
anim_contract_of_a_bare_name_keeps_its_comments :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := many_clips(t, s, folder, "beast.glb", 2)
	OWN :: `{
  // the paws, measured by hand
  "feet": ["foot_1_L", "foot_1_R"],
  "weight_kg": 30.0, // with fur
  "clips": {"sway_0": {"loops": false}}
}
`
	contract := join(folder, "beast.anim.json")
	put_file(t, contract, OWN)
	stood_in = folder
	s.files.absolute_path = from_folder
	_ = path
	session, error := usecases.anim_open(s, "beast.glb", nil, "", "")
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, session.body.kilos, 30)
	testing.expect(t, session.found && slashed(session.contract) == slashed(contract), session.contract)
	reader: usecases.Anim_Reader
	clips, _ := usecases.anim_chosen(session, nil)
	usecases.anim_reader_start(&reader, s, session, clips)
	defer usecases.anim_reader_end(&reader)
	checked, _ := usecases.anim_check_clips(&reader, false)
	testing.expect(t, len(checked) == 2 && !checked[0].loops, "the contract says it does not loop")

	backup := contract_kept(t, usecases.anim_contract_save(s, session, checked, ""))
	now := read_text(contract)
	for line in ([?]string{"  // the paws, measured by hand\n  \"feet\": [\"foot_1_L\", \"foot_1_R\"],\n", "\"weight_kg\": 30.0, // with fur\n", "\"sway_0\": {\"loops\": false}", "\"sway_1\""}) {
		testing.expectf(t, strings.contains(now, line), "%s is not in\n%s", line, now)
	}
	_, parse_error, _ := jsondoc.parse(now)
	testing.expect_value(t, parse_error, "")
	testing.expect(t, strings.has_suffix(backup, ".bak") && read_text(backup) == OWN, "no copy of the file as it was")
	testing.expect_value(t, contract_kept(t, usecases.anim_contract_save(s, session, checked, "")), "")

	// A window's change, and the last thing said taken out again.
	marked, _ := usecases.anim_contract_change(OWN, usecases.Anim_Meant{"Sway_0", .Slide, true})
	testing.expect(t, strings.contains(marked, "// with fur") && strings.contains(marked, `{"loops": false, "ignore": ["slide"]}`), marked)
	back, _ := usecases.anim_contract_change(marked, usecases.Anim_Meant{"sway_0", .Slide, false})
	testing.expect_value(t, back, OWN)
}
