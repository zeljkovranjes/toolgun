package tests

import "core:fmt"
import "core:log"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/domain"
import "../src/formats/gltf"
import "../src/formats/model"

// Z up, in centimetres. The root travels under a planted toe, then the
// other foot (no toe joint) lands before the first wave has faded.
@(test)
foot_pulses_follow_touchdown_not_stance_or_playback_history :: proc(t: ^testing.T) {
	bones := [4]domain.Bone{{parent = -1}, {parent = 0}, {parent = 1}, {parent = 0}}
	skeleton := domain.Skeleton{bones = bones[:], up_axis = .Z}
	profile := domain.Body_Profile{height = 180, up = {0, 0, 1}}
	mapping := domain.mapping_empty()
	mapping.bones[.Foot_L], mapping.bones[.Toe_L], mapping.bones[.Foot_R] = 1, 2, 3
	rest := [4][3]f32{{}, {0, 9, 8}, {12, 9, 2}, {0, -9, 8}}
	FRAMES :: 32
	positions: [FRAMES * 4][3]f32
	rotations: [FRAMES * 4]quaternion128
	scales: [FRAMES * 4][3]f32
	for i in 0 ..< len(positions) {
		rotations[i], scales[i] = 1, {1, 1, 1}
	}
	clip := domain.Clip{fps = 32, frames = FRAMES, bone_count = 4, translations = positions[:], rotations = rotations[:], scales = scales[:]}
	plants: [dynamic]domain.Foot_Plant
	defer delete(plants)
	for f in 0 ..< FRAMES {
		// A rolling heel with its toe still down, then a real swing. One
		// bad key during the swing and one during stance are not steps.
		heel: f32 = f >= 2 && f < 12 ? 20 : 8
		toe: f32 = f >= 5 && f < 7 ? 14 : 2
		right: f32 = f == 2 || f >= 8 && f < 16 && f != 11 ? 20 : 8
		positions[4 * f] = {f32(f), 0, 0}
		positions[4 * f + 1] = {0, 9, heel}
		positions[4 * f + 2] = {12, 0, toe - heel}
		positions[4 * f + 3] = {0, -9, right}
	}
	domain.foot_plants(skeleton, clip, mapping, profile, rest[:], 0, &plants)
	if !testing.expect_value(t, len(plants), 2) {
		return
	}
	testing.expect_value(t, plants[0], domain.Foot_Plant{7.0 / 32, {19, 9, 2}, 0})
	testing.expect_value(t, plants[1], domain.Foot_Plant{0.5, {16, -9, 8}, 1})
	testing.expect_value(t, len(domain.recent_foot_plants(plants[:], 0.50, 0.48)), 2)
	testing.expect_value(t, len(domain.recent_foot_plants(plants[:], 0.75, 0.48)), 1)
	testing.expect_value(t, len(domain.recent_foot_plants(plants[:], 0, 0.48)), 0)
	testing.expect_value(t, len(domain.recent_foot_plants(plants[:], 0.25, 0.48)), 1)

	// A static clip after a clip switch cannot inherit the last impacts.
	for f in 1 ..< FRAMES {
		copy(positions[f * 4:][:4], positions[:4])
	}
	domain.foot_plants(skeleton, clip, mapping, profile, rest[:], 0, &plants)
	testing.expect_value(t, len(plants), 0)
}

// An in-place walk is still a series of impacts despite the horizontal
// travel of the supporting foot. Use the same optional rigs as the IK tests.
@(test)
foot_pulses_find_the_feet_of_in_place_walks :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	Sample :: struct {
		file, clip: string,
		per_side:   int,
	}
	for sample in ([]Sample{{"threejs/gltf/Soldier.glb", "Walk", 1}, {"quaternius/Wolf.glb", "Walking", 2}}) {
		path := fmt.tprintf("/tmp/toolgun-fixtures/%s", sample.file)
		if !os.exists(path) {
			continue
		}
		data, read_error := os.read_entire_file(path, context.allocator)
		if !testing.expect(t, read_error == nil) {
			continue
		}
		source, err := gltf.read(data, {})
		if !testing.expect_value(t, err, "") {
			continue
		}
		mapping, _ := domain.detect_mapping(source.skeleton, nil)
		profile := domain.build_profile(source.skeleton, mapping)
		world := make([]domain.Transform, len(source.skeleton.bones))
		rest := make([][3]f32, len(world))
		model.rest_world(source.skeleton, world)
		for p, i in world {
			rest[i] = p.translation
		}
		index := -1
		for info, ci in source.clips {
			if info.name == sample.clip {
				index = ci
				break
			}
		}
		clip, _, error := gltf.read_clip(data, {}, index)
		if !testing.expect_value(t, error, "") {
			continue
		}
		lowest := max(f32)
		for f in 0 ..< clip.frames {
			domain.global_pose(source.skeleton, clip, f, world)
			for p in world {
				lowest = min(lowest, linalg.dot(p.translation, profile.up))
			}
		}
		plants: [dynamic]domain.Foot_Plant
		domain.foot_plants(source.skeleton, clip, mapping, profile, rest, lowest, &plants)
		log.infof("%s: %d frames, plants %v", sample.file, clip.frames, plants[:])
		count: [2]int
		for plant in plants {
			count[plant.side] += 1
		}
		testing.expect_value(t, count, [2]int{sample.per_side, sample.per_side})
	}
}
