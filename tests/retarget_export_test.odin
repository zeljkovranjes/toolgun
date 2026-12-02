package tests

import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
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
// point at the replacement; others stay.
@(test)
graph_references_are_repointed :: proc(t: ^testing.T) {
	graph := `{"nodes": [{"AnimationName": "models/x/walk.anim"}, {"AnimationName": {"Id": "1", "Path": "models/x/Walk.anim"}}, {"AnimationName": "models/x/run.anim"}]}`
	result, count := vmdl.repoint_graph(graph, "walk", "new/walk_2.anim", context.temp_allocator)
	testing.expect_value(t, count, 2)
	testing.expect_value(t, result, `{"nodes": [{"AnimationName": "new/walk_2.anim"}, {"AnimationName": "new/walk_2.anim"}, {"AnimationName": "models/x/run.anim"}]}`)
}

// Clip names ModelDoc takes, never one already there, and frames kept or cut.
@(test)
clip_names_and_trims :: proc(t: ^testing.T) {
	testing.expect_value(t, domain.sanitize_clip_name("mixamo.com", context.temp_allocator), "mixamo_com")
	testing.expect_value(t, domain.sanitize_clip_name("..", context.temp_allocator), "clip")
	testing.expect_value(t, domain.clip_name_for("mixamo.com", "Reload", 1), "Reload")
	testing.expect_value(t, domain.clip_name_for("Take 001", "Wave", 1), "Wave")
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

