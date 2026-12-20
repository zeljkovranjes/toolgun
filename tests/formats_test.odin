package tests

import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/model"
import "../src/usecases"

@(private = "file")
FIXTURES :: "/tmp/toolgun-fixtures/"

@(private = "file")
HR :: FIXTURES + "humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/"

@(private = "file")
world_of :: proc(skeleton: model.Skeleton, name: string) -> [3]f32 {
	world := make([]model.Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, world)
	return world[model.find_bone(skeleton, name)].translation
}

// A VMD with no model plays on the standard MMD humanoid; its leg IK must
// pull each ankle onto its foot IK bone as MMD does.
@(test)
mmd_motion_solves_leg_ik_on_the_standard_humanoid :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	path := FIXTURES + "mmd/vmd/walk.vmd"
	if !os.exists(path) {
		return
	}
	s := adapters.os_services()
	source, error := usecases.retarget_open(s, path)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, source.kind, domain.Model_Format.MMD)
	testing.expect_value(t, source.clips[0].frames, 1146)
	clip, clip_error := usecases.retarget_load_clip(s, source, 0)
	if !testing.expect_value(t, clip_error, "") {
		return
	}
	reached := 0
	for frame := 0; frame < clip.frames; frame += 50 {
		posed := domain.posed_skeleton(source.skeleton, clip, frame)
		for side in ([]string{"左", "右"}) {
			ankle := world_of(posed, strings.concatenate({side, "足首"}))
			goal := world_of(posed, strings.concatenate({side, "足ＩＫ"}))
			thigh := world_of(posed, strings.concatenate({side, "足"}))
			knee := world_of(posed, strings.concatenate({side, "ひざ"}))
			if linalg.length(goal - thigh) > 0.99 * (linalg.length(knee - thigh) + linalg.length(ankle - knee)) {
				continue // out of the leg's reach: MMD stretches toward it too
			}
			// MMD units: 0.1 is 8 mm.
			testing.expectf(t, linalg.length(ankle - goal) < 0.1, "frame %d %s ankle %v, IK goal %v", frame, side, ankle, goal)
			reached += 1
		}
	}
	testing.expect(t, reached > 10)
}

// A PMX with its textures in a subfolder: skinned mesh, one part per
// material, every texture found.
@(test)
pmx_reads_mesh_materials_and_textures :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	path := FIXTURES + "mmd/YumemiNemu/YumemiNemu_mmd.pmx"
	if !os.exists(path) {
		return
	}
	source, error := usecases.retarget_open(adapters.os_services(), path)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, len(source.skeleton.bones), 307)
	testing.expect_value(t, len(source.meshes), 1)
	mesh := source.meshes[0]
	testing.expect_value(t, len(mesh.parts), 13)
	for i in mesh.indices {
		if !testing.expect(t, int(i) < len(mesh.positions)) {
			break
		}
	}
	for j, v in mesh.joints {
		for k in 0 ..< 4 {
			testing.expect(t, mesh.weights[v][k] == 0 || int(j[k]) < len(source.skeleton.bones))
		}
	}
	for m in source.materials {
		testing.expectf(t, m.texture >= 0, "%s has no texture", m.name)
	}
}

// RenderWare animations find their .dff beside them; an .an5 bank is one clip
// per take, and the FreeStyle 2 pelvis stands about a metre up.
@(test)
renderware_animations_play_on_their_model :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	path := HR + "renderware/7FEA6AEBBEB5C5F3.an5"
	if !os.exists(path) {
		return
	}
	s := adapters.os_services()
	source, error := usecases.retarget_open(s, path)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, len(source.skeleton.bones), 71)
	testing.expect_value(t, len(source.clips), 3)
	pelvis := world_of(source.skeleton, "Bip01 Pelvis")
	testing.expectf(t, pelvis.y > 90 && pelvis.y < 110, "pelvis at %v", pelvis)
	clip, clip_error := usecases.retarget_load_clip(s, source, 1)
	testing.expect_value(t, clip_error, "")
	testing.expect_value(t, clip.frames, source.clips[1].frames)
	for q in clip.rotations {
		if !testing.expect(t, abs(linalg.length(q) - 1) < 1e-3) {
			break
		}
	}
}

// An ANT package takes its joint names from the table beside it.
@(test)
ant_package_names_joints_from_its_table :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	path := HR + "ant/package_proxy_punch_ali.cba"
	if !os.exists(path) {
		return
	}
	s := adapters.os_services()
	source, error := usecases.retarget_open(s, path)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, len(source.clips), 24)
	testing.expect(t, model.find_bone(source.skeleton, "Hips") >= 0)
	clip, clip_error := usecases.retarget_load_clip(s, source, 2)
	testing.expect_value(t, clip_error, "")
	testing.expect_value(t, clip.frames, 101)
}

// three.js's Kira compresses every mesh with Draco; the first decodes to the
// points and triangles Google's decoder gives.
@(test)
draco_meshes_decode :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	path := FIXTURES + "threejs/gltf/kira.glb"
	if !os.exists(path) {
		return
	}
	character, problem := usecases.rig_open_character(adapters.os_services(), path)
	if !testing.expect_value(t, problem, "") {
		return
	}
	defer usecases.rig_close_character(character)
	skinned, loose := 0, 0
	for part in character.existing_skin {
		if len(part) > 0 {
			skinned += 1
			for row in part {
				if row.weights == {} {
					loose += 1
					continue
				}
				w := row.weights
				if !testing.expect(t, abs(w[0] + w[1] + w[2] + w[3] - 1) < 1e-5 && int(row.joints[0]) < len(character.existing_bones)) {
					break
				}
			}
		}
	}
	testing.expect_value(t, skinned, 3)
	// The shirt has disconnected triangles whose nominal weights are
	// just Draco residuals. They must not become rigid to palette slot 0.
	testing.expect(t, loose > 0 && loose <= 19)
	source, error := usecases.retarget_open(adapters.os_services(), path)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect_value(t, len(source.meshes), 32)
	feet: ^model.Mesh
	for &m in source.meshes {
		if m.name == "Kira_Feet.002" {
			feet = &m
		}
	}
	if !testing.expect(t, feet != nil) {
		return
	}
	testing.expect_value(t, len(feet.positions), 424)
	testing.expect_value(t, len(feet.indices), 204 * 3)
	for p in feet.positions {
		if !testing.expect(t, !math.is_nan(p.x + p.y + p.z)) {
			break
		}
	}
}

// An FBX that animates a mesh whole has that mesh as its one bone; one with
// meshes, a lamp and a camera but no animation has no skeleton.
@(test)
fbx_animated_objects_are_bones_and_lamps_are_not :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	if path := FIXTURES + "assimp/multiple_animations_test.fbx"; os.exists(path) {
		source, error := usecases.retarget_open(s, path)
		testing.expect_value(t, error, "")
		testing.expect_value(t, len(source.skeleton.bones), 1)
		testing.expect_value(t, len(source.clips), 3)
	}
	if path := FIXTURES + "assimp/spider.fbx"; os.exists(path) {
		_, error := usecases.retarget_open(s, path)
		testing.expect_value(t, error, "FBX: the file has no skeleton")
	}
}
