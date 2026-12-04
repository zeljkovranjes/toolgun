package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:slice"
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

// A clavicle's direction (its joint to the upper arm's) in its chest's rest
// frame: degrees above the horizontal and towards the front.
@(private = "file")
clavicle_angles :: proc(world, rest: []model.Transform, skeleton: model.Skeleton, clavicle, upper: int, profile: domain.Body_Profile) -> [2]f64 {
	chest := skeleton.bones[clavicle].parent
	undo := rest[chest].rotation * conj(world[chest].rotation)
	d := linalg.normalize(model.rotate(undo, world[upper].translation - world[clavicle].translation))
	up := linalg.normalize(profile.up)
	left := linalg.normalize(profile.left - up * linalg.dot(profile.left, up))
	forward := linalg.cross(up, left)
	return {f64(math.asin(linalg.dot(d, up))), f64(math.asin(linalg.dot(d, forward)))} * math.DEG_PER_RAD
}

// Each clavicle turns from its rest, relative to the chest, as the source's
// does from its own (the proportion trick keeps the target's shoulder
// posture), up and forward in every frame: within 4 degrees through steps
// 1-4, and 10 with step 5, which turns a clavicle when an arm alone cannot
// leave the body.
@(test)
clavicles_turn_from_their_rest_as_the_sources :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := citizen_engine(s)
	if engine == "" {
		return
	}
	human := join(engine, "addons/citizen/Assets/models/citizen_human/human.vmdl")
	Case :: struct {
		source, target: string,
	}
	cases := [?]Case {
		{"/tmp/toolgun-fixtures/threejs/gltf/Soldier.glb", human},
		{"/tmp/toolgun-fixtures/threejs/gltf/Soldier.glb", join(engine, "addons/citizen/Assets/models/citizen/citizen.vmdl")},
		{"/tmp/toolgun-fixtures/kimodo/ue5-anims/manny_cmu_02_08_walk.glb", human},
		{"/tmp/toolgun-fixtures/vm/datasets/cmu/02_01.bvh", human},
	}
	Run :: struct {
		passes: bit_set[domain.Retarget_Pass],
		bound:  f64,
	}
	runs := [2]Run{{{.Baseline, .Foot_Contacts, .Contacts}, 4}, {domain.DEFAULT_RETARGET_OPTIONS.passes - {.Patch_Match}, 10}}
	for c in cases {
		if !os.exists(c.source) {
			continue
		}
		from, from_ok := open_rig(t, s, c.source, engine)
		onto, onto_ok := open_rig(t, s, c.target, engine)
		if !from_ok || !onto_ok {
			continue
		}
		ns, nt := len(from.source.skeleton.bones), len(onto.source.skeleton.bones)
		rest_s := make([]model.Transform, ns)
		rest_t := make([]model.Transform, nt)
		model.rest_world(from.source.skeleton, rest_s)
		model.rest_world(onto.source.skeleton, rest_t)
		world_s := make([]model.Transform, ns)
		world_t := make([]model.Transform, nt)
		sides := [2][2]domain.Role{{.Clavicle_L, .Upper_Arm_L}, {.Clavicle_R, .Upper_Arm_R}}
		for info, index in from.source.clips {
			clip, clip_error := usecases.retarget_load_clip(s, from.source, index)
			if !testing.expectf(t, clip_error == "", "%s: %s", c.source, clip_error) {
				continue
			}
			for run in runs {
				options := domain.DEFAULT_RETARGET_OPTIONS
				options.passes = run.passes
				out, _ := usecases.retarget_clip(from, onto, clip, options)
				worst: f64
				worst_frame := -1
				for f in 0 ..< out.frames {
					domain.global_pose(from.source.skeleton, clip, f, world_s)
					domain.global_pose(onto.source.skeleton, out, f, world_t)
					for side in sides {
						cs, us := from.mapping.bones[side[0]], from.mapping.bones[side[1]]
						ct, ut := onto.mapping.bones[side[0]], onto.mapping.bones[side[1]]
						if cs < 0 || us < 0 || ct < 0 || ut < 0 {
							continue
						}
						turn_s := clavicle_angles(world_s, rest_s, from.source.skeleton, cs, us, from.profile) - clavicle_angles(rest_s, rest_s, from.source.skeleton, cs, us, from.profile)
						turn_t := clavicle_angles(world_t, rest_t, onto.source.skeleton, ct, ut, onto.profile) - clavicle_angles(rest_t, rest_t, onto.source.skeleton, ct, ut, onto.profile)
						if off := max(abs(turn_t.x - turn_s.x), abs(turn_t.y - turn_s.y)); off > worst {
							worst, worst_frame = off, f
						}
					}
				}
				testing.expectf(t, worst <= run.bound, "%s on %s, %s, %v: a clavicle turns %.1f degrees off the source's at frame %d", c.source, c.target, info.name, run.passes, worst, worst_frame)
			}
		}
	}
}

// Step 1 adds no snaps: on the Soldier's clips onto the Human, no role's
// world rotation steps further between frames than the source's does, give
// or take 3 degrees.
@(test)
baseline_steps_no_further_than_the_source :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := citizen_engine(s)
	soldier := "/tmp/toolgun-fixtures/threejs/gltf/Soldier.glb"
	if engine == "" || !os.exists(soldier) {
		return
	}
	from, from_ok := open_rig(t, s, soldier, engine)
	onto, onto_ok := open_rig(t, s, join(engine, "addons/citizen/Assets/models/citizen_human/human.vmdl"), engine)
	if !from_ok || !onto_ok {
		return
	}
	ns, nt := len(from.source.skeleton.bones), len(onto.source.skeleton.bones)
	world_s := [2][]model.Transform{make([]model.Transform, ns), make([]model.Transform, ns)}
	world_t := [2][]model.Transform{make([]model.Transform, nt), make([]model.Transform, nt)}
	for info, index in from.source.clips {
		clip, clip_error := usecases.retarget_load_clip(s, from.source, index)
		if !testing.expectf(t, clip_error == "", "%s: %s", info.name, clip_error) {
			continue
		}
		out, _ := usecases.retarget_clip(from, onto, clip, BASELINE_ONLY)
		largest_s, largest_t: [domain.Role]f64
		at: [domain.Role]int
		for f in 0 ..< out.frames {
			domain.global_pose(from.source.skeleton, clip, f, world_s[f % 2])
			domain.global_pose(onto.source.skeleton, out, f, world_t[f % 2])
			if f == 0 {
				continue
			}
			for role in domain.Role {
				bs, bt := from.mapping.bones[role], onto.mapping.bones[role]
				if bs < 0 || bt < 0 {
					continue
				}
				largest_s[role] = max(largest_s[role], angle_between(world_s[0][bs].rotation, world_s[1][bs].rotation))
				if step := angle_between(world_t[0][bt].rotation, world_t[1][bt].rotation); step > largest_t[role] {
					largest_t[role], at[role] = step, f
				}
			}
		}
		for role in domain.Role {
			testing.expectf(t, largest_t[role] <= largest_s[role] + 3 * math.RAD_PER_DEG, "%s, %v: steps %.1f degrees at frame %d, the source at most %.1f", info.name, role, largest_t[role] * math.DEG_PER_RAD, at[role], largest_s[role] * math.DEG_PER_RAD)
		}
	}
}

// A hand's palm at rest: its way (the wrist to the middle knuckle), across it
// (the index knuckle to the pinky's, else the ring's) and out of it.
@(private = "file")
Palm :: struct {
	along, across, normal: [3]f32,
	ok:                    bool,
}

@(private = "file")
palm_at_rest :: proc(rest: []model.Transform, mapping: domain.Bone_Mapping, right: bool) -> (palm: Palm) {
	o := right ? 15 : 0
	finger :: proc(m: domain.Bone_Mapping, o, k: int) -> int {
		return m.bones[domain.Role(int(domain.Role.Thumb_1_L) + o + 3 * k)]
	}
	hand := mapping.bones[right ? domain.Role.Hand_R : .Hand_L]
	middle, index, pinky := finger(mapping, o, 2), finger(mapping, o, 1), finger(mapping, o, 4)
	if pinky < 0 {
		pinky = finger(mapping, o, 3)
	}
	if hand < 0 || middle < 0 || index < 0 || pinky < 0 {
		return
	}
	palm.along = linalg.normalize(rest[middle].translation - rest[hand].translation)
	across := rest[index].translation - rest[pinky].translation
	palm.across = linalg.normalize(across - palm.along * linalg.dot(across, palm.along))
	palm.normal = linalg.cross(palm.along, palm.across)
	palm.ok = true
	return
}

// A finger segment's way in its hand's rest frame, in degrees: curled out of
// the palm and spread across it.
@(private = "file")
finger_angles :: proc(skeleton: model.Skeleton, world, rest: []model.Transform, mapping: domain.Bone_Mapping, role: domain.Role, palm: Palm, right: bool) -> (curl, spread: f64, ok: bool) {
	bone := mapping.bones[role]
	hand := mapping.bones[right ? domain.Role.Hand_R : .Hand_L]
	next := -1
	if (int(role) - int(domain.Role.Thumb_1_L)) % 3 < 2 {
		next = mapping.bones[domain.Role(int(role) + 1)]
	}
	if bone < 0 || next < 0 || hand < 0 || !palm.ok {
		return
	}
	undo := rest[hand].rotation * conj(world[hand].rotation)
	d := linalg.normalize(model.rotate(undo, world[next].translation - world[bone].translation))
	curl = f64(math.atan2(-linalg.dot(d, palm.normal), linalg.dot(d, palm.along))) * math.DEG_PER_RAD
	spread = f64(math.asin(clamp(linalg.dot(d, palm.across), -1, 1))) * math.DEG_PER_RAD
	return curl, spread, true
}

// Every pass on, every frame: each finger joint mapped on both rigs curls and
// spreads from its hand as the source's does, within 4 degrees, and from one
// frame to the next within 1 degree of the source's change. Rests whose
// fingers curl (the s&box Human's) or whose palms roll differ from Mixamo's
// straight, flat hands.
@(test)
fingers_curl_and_spread_as_the_sources :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := citizen_engine(s)
	if engine == "" {
		return
	}
	human := join(engine, "addons/citizen/Assets/models/citizen_human/human.vmdl")
	Case :: struct {
		source, target, clip: string,
	}
	soldier := "/tmp/toolgun-fixtures/threejs/gltf/Soldier.glb"
	cases := [?]Case {
		{soldier, human, "Walk"},
		{soldier, human, "Run"},
		{soldier, human, "Idle"},
		{soldier, human, "TPose"},
		{"/tmp/toolgun-fixtures/kimodo/ue5-anims/manny_cmu_02_08_walk.glb", human, ""},
		{"/tmp/toolgun-fixtures/mixamo/mixamo_walk.fbx", join(engine, "addons/citizen/Assets/models/citizen/citizen.vmdl"), ""},
	}
	options := domain.DEFAULT_RETARGET_OPTIONS
	options.passes -= {.Patch_Match}
	for c in cases {
		if !os.exists(c.source) {
			continue
		}
		from, from_ok := open_rig(t, s, c.source, engine)
		onto, onto_ok := open_rig(t, s, c.target, engine)
		if !from_ok || !onto_ok {
			continue
		}
		index := c.clip == "" ? 0 : clip_named(from.source, c.clip)
		if !testing.expectf(t, index >= 0, "%s has no clip %s", c.source, c.clip) {
			continue
		}
		clip, clip_error := usecases.retarget_load_clip(s, from.source, index)
		if !testing.expectf(t, clip_error == "", "%s: %s", c.source, clip_error) {
			continue
		}
		out, _ := usecases.retarget_clip(from, onto, clip, options)
		ns, nt := len(from.source.skeleton.bones), len(onto.source.skeleton.bones)
		rest_s := make([]model.Transform, ns)
		rest_t := make([]model.Transform, nt)
		model.rest_world(from.source.skeleton, rest_s)
		model.rest_world(onto.source.skeleton, rest_t)
		world_s := make([]model.Transform, ns)
		world_t := make([]model.Transform, nt)
		palms_s := [2]Palm{palm_at_rest(rest_s, from.mapping, false), palm_at_rest(rest_s, from.mapping, true)}
		palms_t := [2]Palm{palm_at_rest(rest_t, onto.mapping, false), palm_at_rest(rest_t, onto.mapping, true)}
		previous_s, previous_t: [domain.Role][2]f64
		worst_pose, worst_step: f64
		worst_role: domain.Role
		worst_frame, measured := -1, 0
		for f in 0 ..< out.frames {
			domain.global_pose(from.source.skeleton, clip, f, world_s)
			domain.global_pose(onto.source.skeleton, out, f, world_t)
			for role in domain.Role.Thumb_1_L ..= domain.Role.Pinky_3_R {
				right := role >= .Thumb_1_R
				cs, ss, ok_s := finger_angles(from.source.skeleton, world_s, rest_s, from.mapping, role, palms_s[int(right)], right)
				ct, st, ok_t := finger_angles(onto.source.skeleton, world_t, rest_t, onto.mapping, role, palms_t[int(right)], right)
				if !ok_s || !ok_t {
					continue
				}
				measured += 1
				if off := max(abs(ct - cs), abs(st - ss)); off > worst_pose {
					worst_pose, worst_role, worst_frame = off, role, f
				}
				if f > 0 {
					step := max(abs((ct - previous_t[role].x) - (cs - previous_s[role].x)), abs((st - previous_t[role].y) - (ss - previous_s[role].y)))
					worst_step = max(worst_step, step)
				}
				previous_s[role], previous_t[role] = {cs, ss}, {ct, st}
			}
		}
		testing.expectf(t, measured > 0, "%s on %s: no finger joint mapped on both", c.source, c.target)
		testing.expectf(t, worst_pose <= 4, "%s %s on %s: %v off the source's by %.1f degrees at frame %d", c.source, c.clip, c.target, worst_role, worst_pose, worst_frame)
		testing.expectf(t, worst_step <= 1, "%s %s on %s: a finger joint moves %.1f degrees off the source's between frames", c.source, c.clip, c.target, worst_step)
	}
}

// Each frame's sole height on a skinned rig over its rest's: the lowest
// vertex bound mostly to a foot or toe bone, carried rigidly by that bone.
foot_sole_heights :: proc(skeleton: model.Skeleton, meshes: []domain.Mesh, mapping: domain.Bone_Mapping, up: [3]f32, clip: domain.Clip) -> []f32 {
	n := len(skeleton.bones)
	is_foot := make([]bool, n)
	for r in ([4]domain.Role{.Foot_L, .Toe_L, .Foot_R, .Toe_R}) {
		if b := mapping.bones[r]; b >= 0 {
			is_foot[b] = true
		}
	}
	rest := make([]model.Transform, n)
	model.rest_world(skeleton, rest)
	// The foot vertices in their bone's rest frame.
	Bound :: struct {
		bone:  int,
		local: [3]f32,
	}
	bound := make([dynamic]Bound)
	rest_sole := max(f32)
	for m in meshes {
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) {
			continue
		}
		for p, v in m.positions {
			k := 0
			for w, j in m.weights[v] {
				if w > m.weights[v][k] {
					k = j
				}
			}
			if b := int(m.joints[v][k]); b < n && is_foot[b] {
				append(&bound, Bound{b, model.transform_point(model.transform_inverse(rest[b]), p)})
				rest_sole = min(rest_sole, linalg.dot(p, up))
			}
		}
	}
	world := make([]model.Transform, n)
	soles := make([]f32, clip.frames)
	for f in 0 ..< clip.frames {
		domain.global_pose(skeleton, clip, f, world)
		low := max(f32)
		for b in bound {
			low = min(low, linalg.dot(model.transform_point(world[b.bone], b.local), up))
		}
		soles[f] = low - rest_sole
	}
	return soles
}

// Whether a character stands on the floor: in every window of a step's
// length its sole comes within near of the floor, and it never goes further
// than that under it. The worst window's lowest and the lowest of all.
stands_on_the_floor :: proc(soles: []f32, fps: f32) -> (worst_window, lowest: f32) {
	window := max(int(fps * 0.6), 1)
	lowest = max(f32)
	for v in soles {
		lowest = min(lowest, v)
	}
	for a := 0; a + window <= len(soles); a += 1 {
		m := max(f32)
		for v in soles[a:][:window] {
			m = min(m, v)
		}
		worst_window = max(worst_window, m)
	}
	return
}

// A CMU walk onto the Human stands on the floor in every frame: its rest has
// the hips at the origin and the feet 17 units below, while the clip's feet
// walk on y = 0. Each frame's lowest foot joint on the target, above its rest
// ground, is the source's above where the clip's feet stand (the median of
// the lowest foot over the frames), scaled by the hip-height ratio, within
// 6 cm (the rest put it 94 cm up): the source's floor is not level, rising
// 1.7 units over the clip, and the feet differ in shape. Through every step
// the Human's soles meet the floor within 1.5 cm.
@(test)
bvh_walk_on_the_human_stands_on_the_floor :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := citizen_engine(s)
	walk := "/tmp/toolgun-fixtures/vm/datasets/cmu/02_01.bvh"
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
	lowest :: proc(world: []model.Transform, mapping: domain.Bone_Mapping, up: [3]f32) -> f32 {
		low := max(f32)
		for r in ([4]domain.Role{.Foot_L, .Toe_L, .Foot_R, .Toe_R}) {
			if b := mapping.bones[r]; b >= 0 {
				low = min(low, linalg.dot(world[b].translation, up))
			}
		}
		return low
	}
	up_s, up_t := linalg.normalize(from.profile.up), linalg.normalize(onto.profile.up)
	rest_t := make([]model.Transform, len(onto.source.skeleton.bones))
	model.rest_world(onto.source.skeleton, rest_t)
	ground_t := lowest(rest_t, onto.mapping, up_t)
	world_s := make([]model.Transform, len(from.source.skeleton.bones))
	world_t := make([]model.Transform, len(onto.source.skeleton.bones))
	source_low := make([]f32, clip.frames)
	for f in 0 ..< clip.frames {
		domain.global_pose(from.source.skeleton, clip, f, world_s)
		source_low[f] = lowest(world_s, from.mapping, up_s)
	}
	sorted := slice.clone(source_low)
	slice.sort(sorted)
	floor_s := sorted[len(sorted) / 2]
	unit := onto.source.skeleton.unit_meters > 0 ? onto.source.skeleton.unit_meters : 0.0254
	for passes in ([2]bit_set[domain.Retarget_Pass]{{.Baseline}, domain.DEFAULT_RETARGET_OPTIONS.passes - {.Patch_Match}}) {
		options := domain.DEFAULT_RETARGET_OPTIONS
		options.passes = passes
		out, report := usecases.retarget_clip(from, onto, clip, options)
		ratio := report.baseline.root_scale
		worst: f32
		worst_frame := -1
		for f in 0 ..< out.frames {
			domain.global_pose(onto.source.skeleton, out, f, world_t)
			// Steps 2-5 keep the feet above the ground the source's dip under.
			want := (source_low[f] - floor_s) * ratio
			if .Foot_Contacts in passes {
				want = max(want, 0)
			}
			off := abs((lowest(world_t, onto.mapping, up_t) - ground_t) - want)
			if off > worst {
				worst, worst_frame = off, f
			}
		}
		testing.expectf(t, worst * unit <= 0.06, "%v: the lowest foot is %.1f cm off the source's at frame %d", passes, worst * unit * 100, worst_frame)
		// Through every step, the soles: on the floor within 1.5 cm in every
		// step's length, never more than that under it.
		if .Foot_Contacts in passes {
			window, low := stands_on_the_floor(foot_sole_heights(onto.source.skeleton, onto.source.meshes, onto.mapping, up_t, out), out.fps)
			testing.expectf(t, window * unit <= 0.015 && -low * unit <= 0.015, "the soles stay %.1f cm off the floor for a step, and sink %.1f cm", window * unit * 100, -low * unit * 100)
		}
	}
}
