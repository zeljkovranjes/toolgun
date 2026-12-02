package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/model"
import "../src/usecases"

@(private = "file")
BASELINE_ONLY :: domain.Retarget_Options {
	passes   = {.Baseline},
	baseline = domain.DEFAULT_BASELINE,
}

// The s&box install with the Citizen addon, or "".
@(private = "file")
citizen_engine :: proc(s: usecases.Services) -> string {
	for e in usecases.every_engine(s) {
		if os.exists(join(e.path, "addons/citizen/Assets/models/citizen_human/human.vmdl")) {
			return e.path
		}
	}
	return ""
}

// A rig opened and mapped as convert maps it.
@(private = "file")
open_rig :: proc(t: ^testing.T, s: usecases.Services, path, engine: string) -> (rig: usecases.Retarget_Rig, ok: bool) {
	source, error := usecases.retarget_open(s, path, context.allocator, engine, images = false)
	if !testing.expectf(t, error == "", "%s: %s", path, error) {
		return
	}
	map_error: string
	rig, map_error = usecases.retarget_rig(source, usecases.retarget_presets(s))
	return rig, testing.expectf(t, map_error == "", "%s: %s", path, map_error)
}

@(private = "file")
clip_named :: proc(source: usecases.Retarget_Source, name: string) -> int {
	for c, i in source.clips {
		if c.name == name {
			return i
		}
	}
	return -1
}

// The angle between two rotations, in radians, kept precise near zero.
@(private = "file")
angle_between :: proc(a, b: quaternion128) -> f64 {
	d := conj(a) * b
	v := linalg.length([3]f64{f64(d.x), f64(d.y), f64(d.z)})
	return 2 * math.asin(min(v, 1))
}

// Each fixture's clip retargeted onto its own skeleton comes back as it was:
// every bone within 1e-4 rad and 1e-4 units in every frame.
@(test)
retargeting_onto_the_same_skeleton_keeps_the_clip :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := citizen_engine(s)

	Case :: struct {
		path, clip: string,
	}
	cases := [?]Case {
		{join(engine, "addons/citizen/Assets/models/citizen/citizen.vmdl"), "WalkFast_N"},
		{"/tmp/toolgun-fixtures/vm/state/library/b75ae0dd37955d0b/mixamo_Reload.fbx", "mixamo.com"},
		{"/tmp/toolgun-fixtures/vm/datasets/cmu/02_01.bvh", ""},
		{"/tmp/toolgun-fixtures/khronos/Fox.glb", "Walk"},
	}
	for c in cases {
		if !os.exists(c.path) || (engine == "" && c.clip == "WalkFast_N") {
			continue
		}
		rig, ok := open_rig(t, s, c.path, engine)
		if !ok {
			continue
		}
		index := c.clip == "" ? 0 : clip_named(rig.source, c.clip)
		if !testing.expectf(t, index >= 0, "%s has no clip %s", c.path, c.clip) {
			continue
		}
		clip, clip_error := usecases.retarget_load_clip(s, rig.source, index)
		if !testing.expectf(t, clip_error == "", "%s: %s", c.path, clip_error) {
			continue
		}
		out, report := usecases.retarget_clip(rig, rig, clip, BASELINE_ONLY)
		testing.expectf(t, report.baseline.by_role > 0, "%s: no bone posed by role", c.path)
		worst_angle, worst_move: f64
		worst_bone := -1
		for i in 0 ..< clip.frames * clip.bone_count {
			angle := angle_between(clip.rotations[i], out.rotations[i])
			move := f64(linalg.length(clip.translations[i] - out.translations[i]))
			if angle > worst_angle || move > worst_move {
				worst_bone = i % clip.bone_count
			}
			worst_angle, worst_move = max(worst_angle, angle), max(worst_move, move)
		}
		name := worst_bone >= 0 ? rig.source.skeleton.bones[worst_bone].name : ""
		testing.expectf(t, worst_angle <= 1e-4 && worst_move <= 1e-4, "%s: off by %g rad, %g units (worst %s)", c.path, worst_angle, worst_move, name)
	}
}

// A Mixamo walk on the s&box Human: the feet stay on the floor (no foot more
// than 2 cm under where it stands at rest in over 95% of frames), and the hips'
// height follows the source's scaled by the ratio of hip heights.
@(test)
mixamo_walk_on_the_human_keeps_its_feet_on_the_ground :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := citizen_engine(s)
	walk := "/tmp/toolgun-fixtures/mixamo/mixamo_walk.fbx"
	if engine == "" || !os.exists(walk) {
		return
	}
	from, from_ok := open_rig(t, s, walk, engine)
	onto, onto_ok := open_rig(t, s, join(engine, "addons/citizen/Assets/models/citizen_human/human.vmdl"), engine)
	if !from_ok || !onto_ok {
		return
	}
	clip, clip_error := usecases.retarget_load_clip(s, from.source, 0)
	if !testing.expect(t, clip_error == "", clip_error) {
		return
	}
	out, report := usecases.retarget_clip(from, onto, clip, BASELINE_ONLY)
	ratio := report.baseline.root_scale

	up_s, up_t := from.profile.up, onto.profile.up
	feet :: [2][2]domain.Role{{.Foot_L, .Toe_L}, {.Foot_R, .Toe_R}}
	lowest :: proc(world: []model.Transform, mapping: domain.Bone_Mapping, roles: [2]domain.Role, up: [3]f32) -> f32 {
		low := max(f32)
		for r in roles {
			if b := mapping.bones[r]; b >= 0 {
				low = min(low, linalg.dot(world[b].translation, up))
			}
		}
		return low
	}
	rest_s := make([]model.Transform, len(from.source.skeleton.bones))
	rest_t := make([]model.Transform, len(onto.source.skeleton.bones))
	model.rest_world(from.source.skeleton, rest_s)
	model.rest_world(onto.source.skeleton, rest_t)
	floor_t: [2]f32
	for roles, k in feet {
		floor_t[k] = lowest(rest_t, onto.mapping, roles, up_t)
	}
	ground_s := min(lowest(rest_s, from.mapping, feet[0], up_s), lowest(rest_s, from.mapping, feet[1], up_s))
	ground_t := min(floor_t[0], floor_t[1])
	hips_s, hips_t := from.mapping.bones[.Hips], onto.mapping.bones[.Hips]
	// The ratio is the rests' hip heights over their feet.
	expected := (linalg.dot(rest_t[hips_t].translation, up_t) - ground_t) / (linalg.dot(rest_s[hips_s].translation, up_s) - ground_s)
	testing.expectf(t, abs(ratio - expected) <= 0.01 * expected, "root scale %v, hip heights give %v", ratio, expected)

	unit := onto.source.skeleton.unit_meters > 0 ? onto.source.skeleton.unit_meters : 0.0254
	tolerance := 0.02 / unit
	world_s := make([]model.Transform, len(from.source.skeleton.bones))
	world_t := make([]model.Transform, len(onto.source.skeleton.bones))
	sunk := 0
	worst_hips: f32
	for f in 0 ..< out.frames {
		domain.global_pose(from.source.skeleton, clip, f, world_s)
		domain.global_pose(onto.source.skeleton, out, f, world_t)
		under := false
		for roles, k in feet {
			under ||= lowest(world_t, onto.mapping, roles, up_t) < floor_t[k] - tolerance
		}
		sunk += under ? 1 : 0
		height_s := linalg.dot(world_s[hips_s].translation, up_s) - ground_s
		height_t := linalg.dot(world_t[hips_t].translation, up_t) - ground_t
		worst_hips = max(worst_hips, abs(height_t - height_s * ratio))
	}
	testing.expectf(t, f32(sunk) <= 0.05 * f32(out.frames), "a foot sinks over 2 cm in %d of %d frames", sunk, out.frames)
	hip_rest := linalg.dot(rest_t[hips_t].translation, up_t) - ground_t
	testing.expectf(t, worst_hips <= 0.01 * hip_rest, "hips height off the scaled source's by up to %v units (%v)", worst_hips, fmt.tprint(report.baseline))
}
