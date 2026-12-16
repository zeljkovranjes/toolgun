package tests

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

@(test)
toyxyz_round_trip_preserves_unmapped_spine_roles :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := join(folder, "spine.json")
	s := adapters.os_services()
	skeleton := domain.Skeleton{bones = {{name = "hips"}, {name = "lower"}, {name = "chest"}}}
	from := domain.mapping_empty()
	from.bones[.Hips], from.bones[.Spine_1], from.bones[.Spine_3] = 0, 1, 2
	onto := domain.mapping_empty()
	onto.bones[.Hips], onto.bones[.Spine_2] = 0, 1
	if !testing.expect_value(t, usecases.retarget_write_toyxyz(s, path, skeleton, from, skeleton, onto), "") {
		return
	}
	file, err := usecases.retarget_read_toyxyz(s, path)
	if !testing.expect_value(t, err, "") {
		return
	}
	source, missing_source := domain.mapping_from_toyxyz(skeleton, file.source)
	target, missing_target := domain.mapping_from_toyxyz(skeleton, file.target)
	testing.expect(t, source.bones == from.bones && target.bones == onto.bones, "a bone changed roles")
	testing.expect(t, len(missing_source) + len(missing_target) == 0, "an unmapped role was reported as a missing bone")
}

// A mapping written as a Toyxyz Blender Retargeter bone mapping file and read
// back onto the same rigs gives the same bone for every role it can hold, and
// the file lists every role the add-on's Import demands.
@(test)
a_toyxyz_mapping_file_round_trips :: proc(t: ^testing.T) {
	walk := "/tmp/toolgun-fixtures/mixamo/mixamo_walk.fbx"
	if !os.exists(walk) {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	source, error := usecases.retarget_open(s, walk, images = false)
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	rig, rig_error := usecases.retarget_rig(source, usecases.retarget_presets(s))
	if !testing.expectf(t, rig_error == "", "%s", rig_error) {
		return
	}
	skeleton := source.skeleton
	text := usecases.retarget_toyxyz_text(skeleton, rig.mapping, skeleton, rig.mapping)
	names, _, _ := domain.toyxyz_roles()
	testing.expectf(t, len(names) == 2 + 16 + 40 + 30, "%d Toyxyz roles", len(names))
	for name in names {
		testing.expectf(t, strings.contains(text, strings.concatenate({"\"", name, "\""})), "the file has no %s", name)
	}

	folder := temp_folder(t)
	defer os.remove_all(folder)
	path := join(folder, "roundtrip.json")
	if write_error := usecases.retarget_write_toyxyz(s, path, skeleton, rig.mapping, skeleton, rig.mapping); !testing.expectf(t, write_error == "", "%s", write_error) {
		return
	}
	testing.expect(t, usecases.retarget_write_toyxyz(s, path, skeleton, rig.mapping, skeleton, rig.mapping) != "", "an existing file was overwritten")
	file, read_error := usecases.retarget_read_toyxyz(s, path)
	if !testing.expectf(t, read_error == "", "%s", read_error) {
		return
	}
	for side in ([2]domain.Toyxyz_Side{file.source, file.target}) {
		back, missing := domain.mapping_from_toyxyz(skeleton, side)
		testing.expectf(t, len(missing) == 0, "names the rig lacks: %v", missing)
		for role in domain.Role {
			testing.expectf(t, back.bones[role] == rig.mapping.bones[role], "%s: %d, was %d", domain.ROLE_NAMES[role], back.bones[role], rig.mapping.bones[role])
		}
	}
}
