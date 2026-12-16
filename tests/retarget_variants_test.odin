package tests

import "core:mem/virtual"
import "core:strings"
import "core:testing"

import "../src/domain"
import "../src/formats/vmdl"
import "../src/usecases"

// The Source proportion trick's layer goes onto every sequence that is not
// a delta (nor disabled) of a list, its prefabs repointed, every other byte
// kept; and a delta clip is written as stock ones are.
@(test)
proportions_layer_reaches_every_plain_sequence :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	list := strings.join({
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
		"\t\t\t\t\t\tname = \"Walk\"",
		"\t\t\t\t\t\tsource_filename = \"a/walk.fbx\"",
		"\t\t\t\t\t},",
		"\t\t\t\t\t{",
		"\t\t\t\t\t\t_class = \"AnimFile\"",
		"\t\t\t\t\t\tname = \"Run\"",
		"\t\t\t\t\t\tchildren = ",
		"\t\t\t\t\t\t[",
		"\t\t\t\t\t\t\t{",
		"\t\t\t\t\t\t\t\t_class = \"AnimEvent\"",
		"\t\t\t\t\t\t\t},",
		"\t\t\t\t\t\t]",
		"\t\t\t\t\t\tsource_filename = \"a/run.fbx\"",
		"\t\t\t\t\t},",
		"\t\t\t\t\t{",
		"\t\t\t\t\t\t_class = \"AnimFile\"",
		"\t\t\t\t\t\tname = \"Run_delta\"",
		"\t\t\t\t\t\tchildren = ",
		"\t\t\t\t\t\t[",
		"\t\t\t\t\t\t\t{",
		"\t\t\t\t\t\t\t\t_class = \"AnimSubtract\"",
		"\t\t\t\t\t\t\t\tanim_name = \"Run\"",
		"\t\t\t\t\t\t\t\tframe = 0",
		"\t\t\t\t\t\t\t},",
		"\t\t\t\t\t\t]",
		"\t\t\t\t\t},",
		"\t\t\t\t\t{",
		"\t\t\t\t\t\t_class = \"Prefab\"",
		"\t\t\t\t\t\ttarget_file = \"models/x/more.vmdl_prefab\"",
		"\t\t\t\t\t},",
		"\t\t\t\t]",
		"\t\t\t},",
		"\t\t]",
		"\t}",
		"}",
		"",
	}, "\n")
	prefabs := make(map[string]string)
	prefabs["models/x/more.vmdl_prefab"] = "copy/more.vmdl_prefab"
	layered, count, error := vmdl.layer_animations(list, "proportions", prefabs)
	testing.expect_value(t, error, "")
	testing.expect_value(t, count, 2)
	files, _ := vmdl.prefab_files(layered)
	testing.expect(t, len(files) == 1 && files[0] == "copy/more.vmdl_prefab", "the prefab was not repointed")
	// Read back, each plain sequence has the layer, the delta has none.
	model, read_error := vmdl.read(layered, {})
	testing.expect_value(t, read_error, "")
	testing.expect_value(t, len(model.animations), 3)
	testing.expect_value(t, strings.count(layered, "AnimAddLayer"), 2)
	testing.expect(t, strings.index(layered, "AnimAddLayer") < strings.index(layered, "\"Run\"") && strings.last_index(layered, "AnimAddLayer") < strings.index(layered, "Run_delta"), "a layer went onto the delta")
	// Nothing else moved: every line of the list is there, in order, the
	// prefab's path aside.
	at := 0
	for line in strings.split_lines(list) {
		if strings.contains(line, "target_file") {
			continue
		}
		found := strings.index(layered[at:], line)
		if !testing.expectf(t, found >= 0, "line %q is gone", line) {
			break
		}
		at += found + len(line)
	}

	// A delta and a rest pose, as stock models write them.
	text := vmdl.write_model({mesh_file = "m.dmx", mesh_name = "m", scale = 1, root_bone = "root", animations = {
		{name = "Walk", source = "walk.dmx"},
		{name = "bindPose", bind_pose = true},
		{name = "Walk_delta", source = "walk.dmx", subtract = "bindPose"},
	}})
	back, back_error := vmdl.read(text, {})
	testing.expect_value(t, back_error, "")
	if testing.expect_value(t, len(back.animations), 2) {
		testing.expect(t, !back.animations[0].additive && back.animations[1].additive, "only the sequence subtracting bindPose is additive")
	}
	testing.expect(t, len(back.poses) == 1 && back.poses[0] == "bindPose", "no bind pose")
	testing.expect(t, strings.contains(text, "_class = \"AnimSubtract\"\n") && strings.contains(text, "anim_name = \"bindPose\""), "no subtraction")
}

// The proportions pose is the source's rest with the target's offsets where
// they point the same way, the source's direction at the target's length
// where they do not; the reference is the source's rest.
@(test)
proportions_pose_takes_the_target_offsets :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	source := domain.Skeleton {
		bones = {
			{name = "pelvis", parent = -1, rest = {{0, 0, 40}, 1, 1}},
			{name = "leg", parent = 0, rest = {{0, 0, -20}, 1, 1}},
			{name = "arm", parent = 0, rest = {{10, 0, 0}, 1, 1}},
		},
	}
	target := domain.Skeleton {
		bones = {
			{name = "pelvis", parent = -1, rest = {{0, 0, 50}, 1, 1}},
			{name = "leg", parent = 0, rest = {{0, 0, -30}, 1, 1}},
			// Pointing another way: only its length is taken.
			{name = "arm", parent = 0, rest = {{0, 12, 0}, 1, 1}},
		},
	}
	reference, proportions := usecases.proportions_poses(target, source)
	testing.expect_value(t, reference.frames, 1)
	testing.expect_value(t, reference.translations[1], [3]f32{0, 0, -20})
	testing.expect_value(t, proportions.translations[0], [3]f32{0, 0, 40})
	testing.expect_value(t, proportions.translations[1], [3]f32{0, 0, -30})
	testing.expect_value(t, proportions.translations[2], [3]f32{12, 0, 0})
}
