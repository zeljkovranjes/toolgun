package tests

import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:encoding/json"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/model"
import "../src/formats/vmdl"
import "../src/usecases"

// A clip spliced into a model keeps every byte of the model, CRLF line ends
// included; a replacement swaps that AnimFile alone.
@(test)
splicing_keeps_the_model_byte_for_byte :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	original := strings.join({
		vmdl.MODELDOC_HEADER,
		"{",
		"\trootNode = ",
		"\t{",
		"\t\t_class = \"RootNode\"",
		"\t\tchildren = ",
		"\t\t[",
		"\t\t\t{",
		"\t\t\t\t_class = \"AnimationList\"",
		"\t\t\t\tchildren = ",
		"\t\t\t\t[",
		"\t\t\t\t\t{",
		"\t\t\t\t\t\t_class = \"AnimFile\"",
		"\t\t\t\t\t\tname = \"Idle\" // the stock idle",
		"\t\t\t\t\t\tsource_filename = \"a/idle.dmx\"",
		"\t\t\t\t\t},",
		"\t\t\t\t]",
		"\t\t\t\tdefault_root_bone_name = \"pelvis\"",
		"\t\t\t},",
		"\t\t]",
		"\t}",
		"}",
		"",
	}, "\r\n")
	added, error := vmdl.splice_animations(original, {{name = "Wave", source = "a/wave.dmx"}}, "", "pelvis")
	testing.expect_value(t, error, "")
	// The original is the result with one run of lines taken out.
	start := 0
	for start < len(original) && original[start] == added[start] {
		start += 1
	}
	inserted := len(added) - len(original)
	testing.expect(t, original[start:] == added[start + inserted:], "text after the insertion changed")
	bare_lines, _ := strings.replace_all(added[start:start + inserted], "\r\n", "", context.temp_allocator)
	testing.expect(t, !strings.contains(bare_lines, "\n"), "inserted lines do not end in CRLF")
	listed, _ := vmdl.listed_animations(added)
	testing.expect_value(t, len(listed), 2)
	if len(listed) == 2 {
		testing.expect_value(t, listed[1].name, "Wave")
	}

	replaced, replace_error := vmdl.splice_animations(added, {{name = "Idle", source = "a/idle_2.dmx"}}, "Idle", "pelvis")
	testing.expect_value(t, replace_error, "")
	testing.expect(t, strings.contains(replaced, "a/idle_2.dmx") && !strings.contains(replaced, "\"a/idle.dmx\"") && strings.contains(replaced, "a/wave.dmx"), "replace swapped the wrong node")
	testing.expect(t, strings.count(replaced, "\"Idle\"") == 1, "replace left two Idles")

	// A model without an AnimationList gets one.
	bare := "{\n\trootNode = \n\t{\n\t\t_class = \"RootNode\"\n\t\tchildren = [  ]\n\t}\n}\n"
	with_list, list_error := vmdl.splice_animations(bare, {{name = "Run", source = "run.dmx"}}, "", "root")
	testing.expect_value(t, list_error, "")
	listed, _ = vmdl.listed_animations(with_list)
	testing.expect(t, len(listed) == 1 && listed[0].class == "AnimFile", "no AnimationList was made")
}

// An AnimGraph2 graph's references to a clip, plain or as resource objects,
// become the {Id, Path} object the editor writes, laid out as the graph's;
// others stay.
@(test)
graph_references_are_repointed :: proc(t: ^testing.T) {
	graph := "{\"nodes\": [\n  {\"AnimationName\": \"models/x/walk.anim\"},\n  {\"AnimationName\": {\"Id\": \"1\", \"Path\": \"models/x/Walk.anim\"}}, {\"AnimationName\": \"models/x/run.anim\"}]}"
	result, count := vmdl.repoint_graph(graph, "walk", "new/walk_2.anim", "0d3c5e4a-0000-4000-8000-000000000001", context.temp_allocator)
	testing.expect_value(t, count, 2)
	object := "{\n    \"Id\": \"0d3c5e4a-0000-4000-8000-000000000001\",\n    \"Path\": \"new/walk_2.anim\"\n  }"
	testing.expect_value(t, result, strings.concatenate({"{\"nodes\": [\n  {\"AnimationName\": ", object, "},\n  {\"AnimationName\": ", object, "}, {\"AnimationName\": \"models/x/run.anim\"}]}"}, context.temp_allocator))
	guid := vmdl.guid_text({0 ..< 16 = 0xff}, context.temp_allocator)
	testing.expect_value(t, guid, "ffffffff-ffff-4fff-bfff-ffffffffffff")
}

// Units files state are kept, and so is what the user says of a file that does
// not. A convention (glTF's metres) holds for everything something is as large as: a
// T-rex, a dragon, a mouse. Past that, and for a person the size of a mouse, it
// gives way.
@(test)
body_units_follow_the_body :: proc(t: ^testing.T) {
	METERS :: domain.Skeleton{unit_meters = 1}
	for size in ([?]f32{.005, .08, 1.8, 6.9, 12, 20, 30.87, 49}) {
		testing.expectf(t, domain.body_unit(METERS, size) == 1, "%g m is taken for %g m", size, size * domain.body_unit(METERS, size))
	}
	testing.expect_value(t, domain.body_unit(METERS, 154), .01)
	testing.expect_value(t, domain.body_unit(METERS, 1800, person = true), .01)
	testing.expect_value(t, domain.body_unit(METERS, 0.017, person = true), 100)
	testing.expect_value(t, domain.body_unit({}, 170), 0.01)
	testing.expect_value(t, domain.body_unit({}, 1200), 0.01)
	testing.expect_value(t, domain.body_unit({unit_meters = 0.01, unit_stated = true}, 690), 0.01)

	testing.expect_value(t, domain.body_unit(METERS, 154, {keep = true}), 1)
	inches, known := domain.unit_said("in")
	testing.expect(t, known)
	testing.expect_value(t, domain.body_unit(METERS, 70, inches), f32(domain.INCH_METERS))
	testing.expect_value(t, domain.body_unit({unit_meters = 0.01, unit_stated = true}, 690, inches), 0.01)
	_, known = domain.unit_said("feet")
	testing.expect(t, !known)

	// The rig takes the same, and says what it took and how to say otherwise.
	for said in ([3]domain.Unit_Said{{}, {keep = true}, {meters = .1}}) {
		points := [][3]f32{{0, 0, 0}, {998, 0, 0}, {0, 500, 100}}
		character := domain.Rig_Character{source_unit_cm = 100, meshes = {{vertices = points}}}
		domain.rig_settle_unit(&character, "wolf.glb", said)
		testing.expect_value(t, points[1].x, said.meters > 0 ? 99.8 : 998)
		testing.expect_value(t, len(character.import_warnings), said.keep ? 0 : 1)
		if len(character.import_warnings) > 0 {
			testing.expect(t, strings.contains(character.import_warnings[0], "--unit"), character.import_warnings[0])
			delete(character.import_warnings[0])
			delete(character.import_warnings)
		}
	}
}

// A clip named for what goes round is no single move, however its speed changes;
// a name that only has the letters of one, or has a blow in it too, is as it moves.
@(test)
clips_named_for_what_goes_round_loop :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	clip := domain.clip_for({bones = {{name = "root", parent = -1}}}, {name = "", fps = 30, frames = 31})
	for &r, f in clip.rotations {
		// Still, then there and back within four frames.
		r = linalg.quaternion_angle_axis_f32(f == 15 || f == 16 ? .8 : f == 14 || f == 17 ? .4 : 0, {0, 0, 1})
		clip.scales[f] = 1
	}
	for name in ([?]string{"Dance", "SambaDancing", "Eating", "HeadLow_Eat", "Swim_Fwd", "FastFlying", "Flap", "CrawlBack", "Walk"}) {
		clip.name = name
		testing.expectf(t, !domain.clip_plays_once(clip), "%s plays once", name)
	}
	for name in ([?]string{"Death", "Sweat", "Butterfly", "Flying_Kick", "Swim_Start", "Punch", "Take 001", ""}) {
		clip.name = name
		testing.expectf(t, domain.clip_plays_once(clip), "%s goes round", name)
	}
}

// A binary DMX reads back as its text twin does: the same joints, mesh and
// keys (times to the ten-thousandth of a second binary keeps).
@(test)
binary_dmx_reads_as_text :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	skeleton := model.Skeleton {
		bones   = {{name = "root", parent = -1, rest = {{0, 1, 0}, 1, 1}}, {name = "tip", parent = 0, rest = {{0, 2, 0.5}, quaternion(x = 0, y = 0.6, z = 0, w = 0.8), 1}}},
		up_axis = .Z,
	}
	mesh := model.Mesh {
		name      = "body",
		positions = {{0, 0, 0}, {1, 0, 0}, {0, 1, 2.5}},
		uvs       = {{0, 0}, {1, 0}, {0, 0.25}},
		joints    = {{0, 1, 0, 0}, {1, 0, 0, 0}, {0, 0, 0, 0}},
		weights   = {{0.25, 0.75, 0, 0}, {1, 0, 0, 0}, {1, 0, 0, 0}},
		indices   = {0, 1, 2},
		parts     = {{first = 0, count = 3, material = 0}},
	}
	clip := model.Clip {
		frames       = 3,
		fps          = 24,
		bone_count   = 2,
		translations = {{0, 1, 0}, {0, 2, 0.5}, {0.5, 1, 0}, {0, 2, 0.5}, {1, 1, 0}, {0, 2, 0.5}},
		rotations    = {1, 1, quaternion(x = 0, y = 0, z = 0.6, w = 0.8), 1, quaternion(x = 0, y = 0, z = -0.6, w = -0.8), 1},
		scales       = {{1, 1, 1}, {1, 1, 1}, {1, 1, 1}, {1, 1, 1}, {1, 1, 1}, {1, 1, 1}},
	}
	for kind in 0 ..< 2 {
		write :: proc(kind: int, skeleton: model.Skeleton, mesh: model.Mesh, clip: model.Clip, encoding: dmx.Encoding) -> []byte {
			return kind == 0 ? dmx.write_model(skeleton, {mesh}, {"skin"}, "probe", encoding) : dmx.write_animation(skeleton, clip, "probe", encoding)
		}
		text_bytes, binary_bytes := write(kind, skeleton, mesh, clip, .Text), write(kind, skeleton, mesh, clip, .Binary)
		testing.expect(t, strings.has_prefix(string(binary_bytes), "<!-- dmx encoding binary 9 "), "not binary")
		text, text_error := dmx.read(text_bytes)
		binary, binary_error := dmx.read(binary_bytes)
		testing.expect_value(t, text_error, "")
		testing.expect_value(t, binary_error, "")
		if !testing.expect_value(t, len(binary.skeleton.bones), len(text.skeleton.bones)) {
			continue
		}
		for b, i in text.skeleton.bones {
			testing.expect_value(t, binary.skeleton.bones[i], b)
		}
		testing.expect_value(t, binary.skeleton.up_axis, text.skeleton.up_axis)
		testing.expect_value(t, len(binary.meshes), len(text.meshes))
		for m, i in text.meshes {
			got := binary.meshes[i]
			testing.expect(t, slice_equal(got.positions, m.positions) && slice_equal(got.uvs, m.uvs) && slice_equal(got.indices, m.indices) && slice_equal(got.weights, m.weights) && slice_equal(got.joints, m.joints), "the binary mesh differs")
		}
		if kind == 1 {
			text_clip, _, _ := dmx.read_clip(text_bytes, 0)
			binary_clip, _, binary_clip_error := dmx.read_clip(binary_bytes, 0)
			testing.expect_value(t, binary_clip_error, "")
			testing.expect_value(t, binary_clip.frames, 3)
			worst: f32 = 0
			for p, i in text_clip.translations {
				worst = max(worst, linalg.length(p - binary_clip.translations[i]))
			}
			for q, i in text_clip.rotations {
				r := binary_clip.rotations[i]
				worst = max(worst, 1 - abs(real(q) * real(r) + imag(q) * imag(r) + jmag(q) * jmag(r) + kmag(q) * kmag(r)))
			}
			testing.expectf(t, len(binary_clip.translations) == len(text_clip.translations) && worst < 1e-3, "the binary keys differ by %f", worst)
		}
	}
}

@(private = "file")
slice_equal :: proc(a, b: []$T) -> bool {
	if len(a) != len(b) {
		return false
	}
	for v, i in a {
		if v != b[i] {
			return false
		}
	}
	return true
}

// Clip names ModelDoc takes, never one already there, and frames kept or cut.
@(test)
clip_names_and_trims :: proc(t: ^testing.T) {
	testing.expect_value(t, domain.sanitize_clip_name("mixamo.com", context.temp_allocator), "mixamo_com")
	testing.expect_value(t, domain.sanitize_clip_name("..", context.temp_allocator), "clip")
	testing.expect_value(t, domain.clip_name_for("mixamo.com", "Reload", 1), "Reload")
	testing.expect_value(t, domain.clip_name_for("Take 001", "Wave", 1), "Wave")
	testing.expect_value(t, domain.clip_name_for("Scene", "walk", 1), "walk")
	testing.expect_value(t, domain.clip_name_for("Walk", "anims", 3), "Walk")
	name, renamed := domain.unique_name("Idle", {"idle", "Idle_2"}, context.temp_allocator)
	testing.expect(t, name == "Idle_3" && renamed, name)

	clip := model.Clip {
		frames       = 10,
		bone_count   = 1,
		translations = make([][3]f32, 10, context.temp_allocator),
		rotations    = make([]quaternion128, 10, context.temp_allocator),
		scales       = make([][3]f32, 10, context.temp_allocator),
	}
	for f in 0 ..< 10 {
		clip.translations[f] = {f32(f), 0, 0}
	}
	kept, ok := domain.trim_clip(clip, {first = 2, last = 4}, context.temp_allocator)
	testing.expect(t, ok && kept.frames == 3 && kept.translations[0].x == 2 && kept.translations[2].x == 4, "trim kept the wrong frames")
	cut, cut_ok := domain.trim_clip(clip, {first = 2, last = 4, cut = true}, context.temp_allocator)
	testing.expect(t, cut_ok && cut.frames == 7 && cut.translations[1].x == 1 && cut.translations[2].x == 5, "cut removed the wrong frames")
	_, none := domain.trim_clip(clip, {first = 0, last = 9, cut = true}, context.temp_allocator)
	testing.expect(t, !none, "cutting every frame left a clip")
}

@(test)
retarget_rejects_circular_base_models :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	file := join(folder, "a.vmdl")
	put_file(t, file, `{ rootNode = { _class = "RootNode" base_model_name = "b.vmdl" } }`)
	put_file(t, join(folder, "b.vmdl"), `{ rootNode = { _class = "RootNode" base_model_name = "a.vmdl" } }`)
	_, error := usecases.retarget_open(adapters.os_services(), file)
	testing.expectf(t, strings.contains(error, "Circular VMDL reference"), "unexpected model error: %s", error)
}

@(test)
smart_port_dmx_moves_the_authored_bone :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := join(folder, "move.dmx")
	s := adapters.os_services()
	skel := model.Skeleton {
		bones = {{name = "root", parent = -1, rest = model.TRANSFORM_IDENTITY}, {name = "rig_hand", parent = 0, rest = {{0, 2, 0}, 1, 1}}},
		up_axis = .Z,
	}
	clip := model.Clip {
		frames = 2, fps = 24, bone_count = 2,
		translations = {{}, {0, 2, 0}, {}, {0, 2, 0}},
		rotations = {1, 1, 1, quaternion(x = 0, y = 0, z = 0.6, w = 0.8)},
		scales = {{1, 1, 1}, {1, 1, 1}, {1, 1, 1}, {1, 1, 1}},
	}
	if !testing.expect(t, s.files.write_file(path, dmx.write_animation(skel, clip, "move", .Binary))) {
		return
	}
	source := usecases.Retarget_Source {
		path = path, skeleton = skel, clips = {{name = "move"}},
		clip_sources = {{file = path, start = -1, end = -1, scale = 1}},
	}
	source.skeleton.bones[1].name = "rig.hand"
	moved, error := usecases.retarget_load_clip(s, source, 0)
	if !testing.expect_value(t, error, "") || !testing.expect_value(t, moved.frames, 2) {
		return
	}
	testing.expect(t, abs(real(moved.rotations[3])) < 0.9, "the hand stayed in its bind pose")
	hand := source.skeleton.bones[1]
	for name in ([2]string{"rig-hand", "rig_hand"}) {
		other := hand
		other.name = name
		source.skeleton.bones = []model.Bone{skel.bones[0], hand, other}
		result, err := usecases.retarget_load_clip(s, source, 0)
		if testing.expect_value(t, err, "") && testing.expect_value(t, result.frames, 2) {
			testing.expect(t, abs(real(result.rotations[4])) > 0.99, "ambiguous alias animated the wrong bone")
			testing.expect_value(t, abs(real(result.rotations[5])) < 0.9, name == "rig_hand")
		}
	}
}

// Quaternius's Dog (glTF, a scaled armature) exported and read back: its
// mesh, material and clips are there, and every bone of every frame stands
// where the source has it, in s&box's inches. Skipped without the fixture.
@(test)
exported_model_reads_back_as_its_source :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	path := "/tmp/toolgun-fixtures/quaternius/Dog.glb"
	if !os.exists(path) {
		return
	}
	s := adapters.os_services()
	folder := temp_folder(t)
	defer os.remove_all(folder)
	out := join(folder, "dog.vmdl")
	result, error := usecases.retarget_export(s, path, out, {trims = {{clip = "Walking", range = {first = 10, last = 20, cut = true}}}})
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect(t, result.written, "nothing was written")
	_, again := usecases.retarget_export(s, path, out, {})
	testing.expect(t, again != "", "export overwrote a model")

	source, _ := usecases.retarget_open(s, path)
	back, back_error := usecases.retarget_open(s, out)
	if !testing.expect_value(t, back_error, "") {
		return
	}
	testing.expect_value(t, len(back.skeleton.bones), len(source.skeleton.bones))
	testing.expect_value(t, len(back.meshes), len(source.meshes))
	testing.expect_value(t, len(back.clips), len(source.clips))
	inches := domain.inch_scale(source.skeleton.unit_meters)
	for c, i in source.clips {
		from, _ := usecases.retarget_load_clip(s, source, i)
		k := -1
		for b, j in back.clips {
			if b.name == c.name {
				k = j
			}
		}
		if !testing.expectf(t, k >= 0, "clip %s missing", c.name) {
			continue
		}
		to, _ := usecases.retarget_load_clip(s, back, k)
		if c.name == "Walking" {
			testing.expect_value(t, to.frames, from.frames - 11)
			continue
		}
		testing.expect_value(t, to.frames, from.frames)
		worst := compare_poses(source.skeleton, from, back.skeleton, to, inches)
		testing.expectf(t, worst < 1e-3, "%s: a bone stands %.4f of the body's size away", c.name, worst)
	}
}

// A bad slot, dry run or pre-existing sidecar must never leave half an
// export behind. The graph and ModelDoc must agree after a real export.
@(test)
preset_export_keeps_the_original_rig_and_resolves_its_resources :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	input := "/tmp/toolgun-fixtures/quaternius/Dog.glb"
	if !os.exists(input) {
		return
	}
	s := adapters.os_services()
	folder := temp_folder(t)
	defer os.remove_all(folder)
	assets := join(folder, "Assets")
	out := join(assets, "models", "dog.vmdl")
	options := usecases.Export_Options{graph_preset = "pet-locomotion", graph_slots = {"walk=Absent"}, fit_collision = true}
	_, failed := usecases.retarget_export(s, input, out, options)
	testing.expect(t, failed != "" && !os.exists(assets), "a bad slot must fail before writing files")
	options.graph_slots = {"walk=Walking"}
	options.dry_run = true
	plan, problem := usecases.retarget_export(s, input, out, options)
	testing.expect_value(t, problem, "")
	testing.expect(t, !plan.written && !os.exists(assets))
	options.dry_run = false
	existing := join(assets, "models", "dog.ag.meta")
	put_file(t, existing, "owned")
	_, blocked := usecases.retarget_export(s, input, out, options)
	testing.expect(t, blocked != "" && read_text(existing) == "owned" && !os.exists(out))
	_ = os.remove(existing)
	result, error := usecases.retarget_export(s, input, out, options)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect(t, result.written)
	doc, problem_read := vmdl.read(read_text(out), {})
	testing.expect_value(t, problem_read, "")
	testing.expect_value(t, doc.animation_graph, "models/dog.ag")
	testing.expect_value(t, len(doc.physics.shapes), 1)
	graph, problem_graph := vmdl.read_graph(read_text(join(assets, doc.animation_graph)))
	testing.expect_value(t, problem_graph, "")
	testing.expect_value(t, graph.model, "models/dog.vmdl")
	testing.expect_value(t, graph.skeleton, "models/dog.skel")
	testing.expect_value(t, len(graph.clips), 2)
	for path in graph.clips {
		clip := join(assets, path)
		testing.expect(t, strings.contains(read_text(clip), graph.skeleton))
		testing.expect(t, os.exists(strings.concatenate({clip, ".meta"})))
	}
	before, _ := usecases.retarget_open(s, input, images = false)
	after, open_error := usecases.retarget_open(s, out, images = false)
	testing.expect_value(t, open_error, "")
	testing.expect_value(t, len(after.skeleton.bones), len(before.skeleton.bones))
}

// A clip appended to a copy of the install's Human: the model keeps every byte
// and gains the clip, which reads back where the source file has its bones;
// AnimGraph2 gets an .anim on the graph's skeleton. Skipped without an install.
@(test)
appended_clip_reads_back_on_the_human :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	engine := ""
	for e in usecases.every_engine(s) {
		if os.exists(join(e.path, "addons/citizen/Assets/models/citizen_human/human.vmdl")) {
			engine = e.path
			break
		}
	}
	if engine == "" {
		return
	}
	models := join(engine, "addons/citizen/Assets/models/citizen_human")
	clip_file := join(models, "animations/rust@cust_wave.fbx")
	if !os.exists(clip_file) {
		return
	}
	folder := temp_folder(t)
	defer os.remove_all(folder)
	original := read_text(join(models, "human.vmdl"))
	path := join(folder, "human.vmdl")
	put_file(t, path, original)
	put_file(t, join(folder, "animgraphs/human.ag"), read_text(join(models, "animgraphs/human.ag")))

	result, error := usecases.retarget_append(s, path, {file = clip_file, clips = {{as_name = "Wave"}}}, engine)
	if !testing.expect_value(t, error, "") {
		return
	}
	written := read_text(path)
	start := 0
	for start < len(original) && original[start] == written[start] {
		start += 1
	}
	testing.expect(t, original[start:] == written[start + len(written) - len(original):], "the model's own text changed")
	backup_found, anim_found := false, false
	for f in result.files {
		backup_found ||= f.kind == .Backup && read_text(f.path) == original
		anim_found ||= f.kind == .Anim && strings.contains(read_text(f.path), "human.skel")
	}
	testing.expect(t, backup_found, "no backup of the original")
	testing.expect(t, anim_found, "no AnimGraph2 clip")

	back, back_error := usecases.retarget_open(s, path, context.allocator, engine)
	if !testing.expect_value(t, back_error, "") {
		return
	}
	k := -1
	for c, i in back.clips {
		if c.name == "Wave" {
			k = i
		}
	}
	if !testing.expect(t, k >= 0, "the clip is not in the model") {
		return
	}
	to, _ := usecases.retarget_load_clip(s, back, k)
	source, _ := usecases.retarget_open(s, clip_file)
	from, _ := usecases.retarget_load_clip(s, source, 0)
	testing.expect_value(t, to.frames, from.frames)
	// The model keeps its proportions: each shared bone turns as the source's
	// does, and the root goes where the source's goes.
	degrees, root := compare_turns(source.skeleton, from, back.skeleton, to, domain.inch_scale(source.skeleton.unit_meters))
	testing.expectf(t, degrees < 0.5, "a bone turns %.3f degrees off the source", degrees)
	testing.expectf(t, root < 0.05, "the root stands %.3f units off the source", root)

	_, refused := usecases.retarget_append(s, join(models, "human.vmdl"), {file = clip_file, clips = {{}}}, engine)
	testing.expect(t, refused != "", "append changed the install's model")

	// A clip the graph plays, replaced: every node's reference is an {Id,
	// Path} object, as the stock graph's, naming an .anim that exists; the
	// new one's Id is the GUID its .meta gives it.
	replaced, replace_error := usecases.retarget_append(s, path, {file = clip_file, clips = {{}}, replace = "airbornelean_n"}, engine)
	if !testing.expect_value(t, replace_error, "") {
		return
	}
	testing.expect(t, replaced.graph_references > 0, "no graph node plays the replacement")
	ids := make(map[string]string)
	for f in replaced.files {
		if f.kind == .Anim && strings.has_suffix(f.path, ".meta") {
			meta, _ := json.parse_string(read_text(f.path))
			ids[strings.to_lower(f.path[len(folder) + 1:len(f.path) - len(".meta")])] = meta.(json.Object)["guid"].(json.String) or_else ""
		}
	}
	graph_text := read_text(join(folder, "animgraphs/human.ag"))
	graph, graph_error := vmdl.read_graph(graph_text)
	testing.expect_value(t, graph_error, "")
	testing.expect(t, len(graph.clips) > 0, "the graph plays no clip")
	// Each clip the graph plays, resolved as the model's reader resolves it
	// (case aside, against the model's folders and the install).
	back_replaced, reopen_error := usecases.retarget_open(s, path, context.allocator, engine, images = false)
	testing.expect_value(t, reopen_error, "")
	for clip in graph.clips {
		stem := clip[strings.last_index_byte(clip, '/') + 1:]
		stem = stem[:max(strings.last_index_byte(stem, '.'), 0)]
		for c, i in back_replaced.clip_sources {
			// Graph clips the model does not also list itself.
			if c.file == "" && strings.equal_fold(back_replaced.clips[i].name, stem) {
				testing.expectf(t, strings.has_suffix(c.anim, ".anim") && os.exists(c.anim), "the graph's clip %s resolves to no .anim (%q)", clip, c.anim)
			}
		}
	}
	references := 0
	check_references :: proc(t: ^testing.T, v: json.Value, ids: map[string]string, references: ^int) {
		#partial switch n in v {
		case json.Object:
			if name, has := n["AnimationName"]; has {
				reference, is_object := name.(json.Object)
				testing.expect(t, is_object, "a clip reference is not an {Id, Path} object")
				clip := reference["Path"].(json.String) or_else ""
				if id, ours := ids[strings.to_lower(clip)]; ours {
					testing.expect_value(t, reference["Id"].(json.String) or_else "", id)
					references^ += 1
				}
			}
			for _, child in n {
				check_references(t, child, ids, references)
			}
		case json.Array:
			for child in n {
				check_references(t, child, ids, references)
			}
		}
	}
	parsed, _ := json.parse_string(graph_text, .JSON5, true)
	check_references(t, parsed, ids, &references)
	testing.expect_value(t, references, replaced.graph_references)
}

// The widest angle between a shared bone's turn in a and in b over every
// frame, and the farthest b's roots stand from a's (scaled by scale).
@(private = "file")
compare_turns :: proc(a_skeleton: model.Skeleton, a: model.Clip, b_skeleton: model.Skeleton, b: model.Clip, scale: f32) -> (degrees, root: f32) {
	for bone, i in a_skeleton.bones {
		j := model.find_bone(b_skeleton, bone.name)
		if j < 0 || (bone.parent >= 0) != (b_skeleton.bones[j].parent >= 0) {
			continue
		}
		for f in 0 ..< min(a.frames, b.frames) {
			qa, qb := a.rotations[f * a.bone_count + i], b.rotations[f * b.bone_count + j]
			dot := abs(real(qa) * real(qb) + imag(qa) * imag(qb) + jmag(qa) * jmag(qb) + kmag(qa) * kmag(qb))
			degrees = max(degrees, 2 * linalg.acos(min(dot, 1)) * linalg.DEG_PER_RAD)
			if bone.parent < 0 {
				root = max(root, linalg.length(a.translations[f * a.bone_count + i] * scale - b.translations[f * b.bone_count + j]))
			}
		}
	}
	return
}

// The farthest any shared bone of b's clip stands from a's (scaled by scale)
// in any frame, over a's height.
@(private = "file")
compare_poses :: proc(a_skeleton: model.Skeleton, a: model.Clip, b_skeleton: model.Skeleton, b: model.Clip, scale: f32) -> f32 {
	world_a := make([]model.Transform, a.bone_count, context.temp_allocator)
	world_b := make([]model.Transform, b.bone_count, context.temp_allocator)
	pairs := make([dynamic][2]int, context.temp_allocator)
	for bone, i in a_skeleton.bones {
		if j := model.find_bone(b_skeleton, bone.name); j >= 0 {
			append(&pairs, [2]int{i, j})
		}
	}
	rest := make([]model.Transform, len(a_skeleton.bones), context.temp_allocator)
	model.rest_world(a_skeleton, rest)
	low, high: f32 = max(f32), min(f32)
	for r in rest {
		low, high = min(low, r.translation.y), max(high, r.translation.y)
	}
	size := max(high - low, 1e-6) * scale
	worst: f32 = 0
	for f in 0 ..< min(a.frames, b.frames) {
		pose(a_skeleton, a, f, world_a)
		pose(b_skeleton, b, f, world_b)
		for p in pairs {
			worst = max(worst, linalg.length(world_a[p[0]].translation * scale - world_b[p[1]].translation) / size)
		}
	}
	return worst
}

@(private = "file")
pose :: proc(skeleton: model.Skeleton, clip: model.Clip, frame: int, world: []model.Transform) {
	for bone, i in skeleton.bones[:clip.bone_count] {
		o := frame * clip.bone_count + i
		local := model.Transform{clip.translations[o], clip.rotations[o], clip.scales[o]}
		world[i] = bone.parent >= 0 ? model.transform_mul(world[bone.parent], local) : local
	}
}

