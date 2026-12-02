package domain

// Limb reach, after toyxyz-blender-retargeter's solver: an optional pass
// right after the baseline for two humanoids. It carries the hips by the
// ratio of leg spans (or the source's distance in metres), moves each ankle
// along the source's ankle path scaled to the target, with knee extension
// damping and bend preservation, keeps the feet above the floor on heel and
// ball markers, moves each wrist towards the source's, and blends the result
// with the baseline by a strength. It works in a calibrated frame per rig:
// metres, x left, y up, z forward, the origin on the floor under the hips,
// rotations as world-space changes from the rig's reference (its rest, or its
// standing pose).

import "core:math"
import "core:math/linalg"

import "../formats/model"

// How the hips' travel along the ground is carried.
Travel_Mode :: enum u8 {
	// Scaled by the ratio of leg spans (a leg's length plus the hip width).
	Proportional,
	// The source's distance in metres.
	Source_Distance,
}

// What a wrist follows.
Hand_Reach_Mode :: enum u8 {
	// The source's wrist relative to its chest.
	Chest,
	// The source's wrist path scaled to the target, the elbow guided by the
	// reference pose.
	Calibrated,
}

// Where a rig's floor is.
Floor_Mode :: enum u8 {
	// Under the lowest foot or toe joint at rest.
	Soles,
	// The model's origin plane.
	Origin,
}

// How much of a goal a limb takes: its end's position, and how much of the
// mapped orientation its end keeps after the position correction (0..1).
Reach_Weights :: struct {
	position: f32,
	rotation: f32,
}

Reach_Options :: struct {
	// 0 keeps the baseline, 1 is the full solve; between, each corrected
	// bone's rotation (and the hips' position) is blended, keeping lengths.
	strength:          f32,
	travel:            Travel_Mode,
	// Multiplies the travel along the ground.
	travel_multiplier: f32,
	// Metres the hips are raised (negative: lowered).
	hip_offset:        f32,
	// Left, right.
	feet:              [2]Reach_Weights,
	hands:             [2]Reach_Weights,
	hand_mode:         Hand_Reach_Mode,
	// The ankles reached by small damped joint steps that keep the FK
	// posture (on), or fitted by the two-bone geometry (off).
	staged:            bool,
	// Eases a leg into full extension, keeping some of the FK knee bend (0..1).
	knee_extension:    f32,
	// An airborne leg follows the source's bend (0..1).
	knee_bend:         f32,
	// No heel or ball marker below the target's floor.
	floor_contact:     bool,
	// 1 corrects the floor by position alone; lower values also turn the
	// ankle to lay the sole flat.
	foot_stiffness:    f32,
	source_floor:      Floor_Mode,
	target_floor:      Floor_Mode,
	// Metres each floor is raised.
	source_floor_offset: f32,
	target_floor_offset: f32,
	// Metres added to the automatic heel and ball markers of the target's
	// feet: outward, up, forward (mirrored for the right foot).
	heel_marker:       [3]f32,
	ball_marker:       [3]f32,
}

DEFAULT_REACH :: Reach_Options {
	strength          = 1,
	travel            = .Proportional,
	travel_multiplier = 1,
	feet              = {{1, 1}, {1, 1}},
	hands             = {{0, 1}, {0, 1}},
	hand_mode         = .Chest,
	staged            = true,
	knee_extension    = 0.7,
	knee_bend         = 0.6,
	floor_contact     = true,
	foot_stiffness    = 1,
}

// What the pass did.
Reach_Report :: struct {
	// Why it changed nothing; "" when it ran.
	skipped:      string,
	frames:       int,
	// The ratio of leg spans, and the travel's scale along the ground.
	gain:         f32,
	planar:       f32,
	legs:         int,
	arms:         int,
	// Mean distance of the ankles from the source's path scaled to the
	// target, in millimetres, before and after.
	ankle_before: f32,
	ankle_after:  f32,
	// Deepest a heel or ball marker goes below the target's floor, in mm.
	below_before: f32,
	below_after:  f32,
	// Mean distance of the reaching wrists from their goals, in mm.
	wrist_before: f32,
	wrist_after:  f32,
}

@(private = "file")
V3 :: [3]f64
@(private = "file")
M3 :: matrix[3, 3]f64
@(private = "file")
UP :: V3{0, 1, 0}
@(private = "file")
FORWARD :: V3{0, 0, 1}
@(private = "file")
LEFT :: V3{1, 0, 0}
@(private = "file")
IDENTITY :: M3(1)
@(private = "file")
M4 :: matrix[4, 4]f64
@(private = "file")
Jacobian :: matrix[3, 4]f64

@(private = "file")
Reach_Joint :: enum u8 {
	Hips,
	Chest,
	Head,
	Thigh_L,
	Calf_L,
	Foot_L,
	Toe_L,
	Thigh_R,
	Calf_R,
	Foot_R,
	Toe_R,
	Arm_L,
	Fore_L,
	Hand_L,
	Arm_R,
	Fore_R,
	Hand_R,
}

@(private = "file")
LEGS := [2][4]Reach_Joint{{.Thigh_L, .Calf_L, .Foot_L, .Toe_L}, {.Thigh_R, .Calf_R, .Foot_R, .Toe_R}}
@(private = "file")
ARMS := [2][3]Reach_Joint{{.Arm_L, .Fore_L, .Hand_L}, {.Arm_R, .Fore_R, .Hand_R}}

// The joints of one rig in its calibrated frame.
@(private = "file")
Reach_Rig :: struct {
	// Skeleton bone per joint; -1 for none (a toe made from the foot).
	bone:     [Reach_Joint]int,
	// calibrated = transpose(basis) (model - origin) * scale.
	basis:    M3,
	origin:   V3,
	scale:    f64,
	// The joints' reference rotations in model space.
	ref:      [Reach_Joint]quaternion256,
	rest:     [Reach_Joint]V3,
	legs:     bool,
	arms:     [2]bool,
	leg_len:  [2][2]f64,
	arm_len:  [2][2]f64,
	// Heel and ball markers relative to each ankle at rest.
	soles:    [2][2]V3,
}

@(private = "file")
Reach_Pose :: struct {
	p: [Reach_Joint]V3,
	g: [Reach_Joint]M3,
}

// The pass as the pipeline runs it.
reach_pass :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	report.reach = retarget_reach(job^, clip)
}

// Corrects clip (local poses on job.target, the baseline's) in place.
retarget_reach :: proc(job: Retarget_Job, clip: ^Clip) -> (report: Reach_Report) {
	options := job.options.reach
	ns, nt := len(job.source.bones), len(job.target.bones)
	src_clip := job.source_clip
	if job.source_profile.kind != .Humanoid || job.target_profile.kind != .Humanoid {
		report.skipped = "limb reach needs two humanoids"
		return
	}
	if nt == 0 || ns == 0 || clip.bone_count != nt || src_clip.bone_count != ns {
		report.skipped = "no clip"
		return
	}
	src, src_ok := reach_rig(job.source, job.source_standing, job.source_mapping, job.source_profile, options.source_floor, options.source_floor_offset, {}, {})
	tgt, tgt_ok := reach_rig(job.target, job.target_standing, job.target_mapping, job.target_profile, options.target_floor, options.target_floor_offset, options.heel_marker, options.ball_marker)
	if !src_ok || !tgt_ok || !src.legs || !tgt.legs {
		report.skipped = "limb reach needs the hips and both legs mapped on both rigs"
		return
	}
	legs := legs_make(src, tgt)
	planar := job.options.baseline.in_place ? 0 : (options.travel == .Proportional ? legs.gain : 1) * f64(options.travel_multiplier)
	report.gain = f32(legs.gain)
	report.planar = f32(planar)
	report.legs = 2
	arms: [2]bool
	poles: [2]V3
	for side in 0 ..< 2 {
		arms[side] = src.arms[side] && tgt.arms[side] && options.hands[side].position > 0
		if arms[side] {
			report.arms += 1
			poles[side] = rest_bend(tgt, ARMS[side], false)
		}
	}

	// The bones the pass turns, and the joint each plays.
	joint_of := make([]i8, nt, context.temp_allocator)
	for &j in joint_of {
		j = -1
	}
	for side in 0 ..< 2 {
		for j in LEGS[side][:3] {
			joint_of[tgt.bone[j]] = i8(j)
		}
		if arms[side] {
			for j in ARMS[side] {
				joint_of[tgt.bone[j]] = i8(j)
			}
		}
	}

	source_world := make([]Transform, ns, context.temp_allocator)
	target_world := make([]Transform, nt, context.temp_allocator)
	written := make([]Transform, nt, context.temp_allocator)
	strength := f32(clamp(options.strength, 0, 1))
	frames := min(src_clip.frames, clip.frames)
	ankle_before, ankle_after: f64
	below_before, below_after: f64
	wrist_before, wrist_after: f64
	wrist_goals: [2]V3
	for f in 0 ..< frames {
		global_pose(job.source, src_clip, f, source_world)
		global_pose(job.target, clip^, f, target_world)
		s := pose_of(src, source_world)
		raw := pose_of(tgt, target_world)
		root, goals := legs_targets(legs, s, planar, f64(options.hip_offset))

		pose := raw
		shift := root - raw.p[.Hips]
		for &p in pose.p {
			p += shift
		}
		for side in 0 ..< 2 {
			weights := options.feet[side]
			if options.staged {
				staged_ankle(legs, tgt, src, s, &pose, side, goals[side], weights, options)
			} else {
				guided_ankle(legs, tgt, src, s, &pose, side, goals[side], weights, options)
			}
		}
		if report.arms > 0 {
			wrist_goals = reach_wrists(legs, tgt, s, raw, &pose, planar, arms, poles, options)
		}

		// Down the target's tree: the turned bones' locals from their new
		// world rotations, blended with the baseline's by the strength.
		at := f * nt
		for bone, t in job.target.bones {
			parent := bone.parent
			local := Transform{clip.translations[at + t], clip.rotations[at + t], clip.scales[at + t]}
			if j := joint_of[t]; j >= 0 {
				w := rig_rotation(tgt, Reach_Joint(j), pose.g[Reach_Joint(j)])
				solved := parent >= 0 ? conj(written[parent].rotation) * w : w
				local.rotation = linalg.normalize(strength >= 1 ? solved : linalg.quaternion_slerp(local.rotation, solved, strength))
			}
			if t == tgt.bone[.Hips] {
				at_world := rig_point(tgt, pose.p[.Hips])
				solved := parent >= 0 ? model.transform_point(model.transform_inverse(written[parent]), at_world) : at_world
				local.translation = linalg.lerp(local.translation, solved, strength)
			}
			written[t] = parent >= 0 ? model.transform_mul(written[parent], local) : local
			clip.translations[at + t] = local.translation
			clip.rotations[at + t] = local.rotation
			clip.scales[at + t] = local.scale
		}

		out := pose_of(tgt, written)
		for side in 0 ..< 2 {
			ankle := LEGS[side][2]
			ankle_before += linalg.length(raw.p[ankle] - goals[side])
			ankle_after += linalg.length(out.p[ankle] - goals[side])
			below_before = max(below_before, -lowest_marker(tgt, raw, side))
			below_after = max(below_after, -lowest_marker(tgt, out, side))
		}
		for side in 0 ..< 2 {
			if arms[side] {
				wrist := ARMS[side][2]
				moved := options.hand_mode == .Chest ? shift : {}
				wrist_before += linalg.length(raw.p[wrist] + moved - wrist_goals[side])
				wrist_after += linalg.length(out.p[wrist] - wrist_goals[side])
			}
		}
	}
	report.frames = frames
	if frames > 0 {
		report.ankle_before = f32(ankle_before / f64(2 * frames) * 1000)
		report.ankle_after = f32(ankle_after / f64(2 * frames) * 1000)
		if report.arms > 0 {
			report.wrist_before = f32(wrist_before / f64(report.arms * frames) * 1000)
			report.wrist_after = f32(wrist_after / f64(report.arms * frames) * 1000)
		}
	}
	report.below_before = f32(below_before * 1000)
	report.below_after = f32(below_after * 1000)
	return
}

// ---- the rigs ----------------------------------------------------------------

@(private = "file")
reach_rig :: proc(skeleton, standing: Skeleton, mapping: Bone_Mapping, profile: Body_Profile, floor: Floor_Mode, floor_offset: f32, heel_marker, ball_marker: [3]f32) -> (rig: Reach_Rig, ok: bool) {
	reference := standing.bones != nil ? standing : skeleton
	b := mapping.bones
	rig.bone[.Hips] = b[.Hips]
	rig.bone[.Chest] = b[.Hips]
	for role in ([3]Role{.Spine_1, .Spine_2, .Spine_3}) {
		if b[role] >= 0 {
			rig.bone[.Chest] = b[role]
		}
	}
	rig.bone[.Head] = b[.Head] >= 0 ? b[.Head] : (b[.Neck] >= 0 ? b[.Neck] : rig.bone[.Chest])
	roles := [Reach_Joint]Role {
		.Hips    = .Hips,
		.Chest   = .Hips,
		.Head    = .Hips,
		.Thigh_L = .Thigh_L,
		.Calf_L  = .Calf_L,
		.Foot_L  = .Foot_L,
		.Toe_L   = .Toe_L,
		.Thigh_R = .Thigh_R,
		.Calf_R  = .Calf_R,
		.Foot_R  = .Foot_R,
		.Toe_R   = .Toe_R,
		.Arm_L   = .Upper_Arm_L,
		.Fore_L  = .Forearm_L,
		.Hand_L  = .Hand_L,
		.Arm_R   = .Upper_Arm_R,
		.Fore_R  = .Forearm_R,
		.Hand_R  = .Hand_R,
	}
	for role, j in roles {
		if j > .Head {
			rig.bone[j] = b[role]
		}
	}
	if rig.bone[.Hips] < 0 {
		return
	}
	up := linalg.normalize0(profile.up)
	left := profile.left - up * linalg.dot(profile.left, up)
	if linalg.length(up) < 0.5 || linalg.length(left) < 1e-6 {
		return
	}
	left = linalg.normalize(left)
	forward := linalg.cross(left, up)
	rig.basis = columns(v3(left), v3(up), v3(forward))
	rig.scale = 1
	switch {
	case skeleton.unit_meters > 0:
		rig.scale = f64(skeleton.unit_meters)
	case profile.height > 0:
		// No unit stated: taken as a person's height.
		rig.scale = 1.75 / f64(profile.height)
	}

	world := make([]Transform, len(reference.bones), context.temp_allocator)
	model.rest_world(reference, world)
	height :: proc(world: []Transform, bone: int, up: [3]f32) -> f32 {
		return linalg.dot(world[bone].translation, up)
	}
	rig.legs = true
	for side in 0 ..< 2 {
		for j in LEGS[side][:3] {
			rig.legs &&= rig.bone[j] >= 0
		}
		rig.arms[side] = true
		for j in ARMS[side] {
			rig.arms[side] &&= rig.bone[j] >= 0
		}
	}
	// The floor: the lowest foot or toe joint (or a toe's first child), or
	// the origin plane; raised by its offset.
	ground := f32(0)
	if floor == .Soles {
		ground = max(f32)
		for side in 0 ..< 2 {
			for j in LEGS[side][2:] {
				if bone := rig.bone[j]; bone >= 0 {
					ground = min(ground, height(world, bone, up))
					if child := first_child(reference, bone); child >= 0 {
						ground = min(ground, height(world, child, up))
					}
				}
			}
		}
		if ground == max(f32) {
			ground = 0
		}
	}
	hips := world[rig.bone[.Hips]].translation
	origin := hips - up * (linalg.dot(hips, up) - ground) + up * f32(f64(floor_offset) / rig.scale)
	rig.origin = v3(origin)
	for j in Reach_Joint {
		if bone := rig.bone[j]; bone >= 0 {
			rig.rest[j] = to_rig(rig, world[bone].translation)
			rig.ref[j] = q64(world[bone].rotation)
		} else {
			rig.ref[j] = 1
		}
	}
	if !rig.legs {
		return rig, true
	}
	heel_back: f64 = 0
	for side in 0 ..< 2 {
		foot, toe := LEGS[side][2], LEGS[side][3]
		if rig.bone[toe] < 0 {
			// No toe: a ball a sixth of the leg ahead of the ankle.
			leg := linalg.length(rig.rest[LEGS[side][1]] - rig.rest[LEGS[side][0]]) + linalg.length(rig.rest[foot] - rig.rest[LEGS[side][1]])
			rig.rest[toe] = rig.rest[foot] + FORWARD * leg / 6
			rig.ref[toe] = rig.ref[foot]
		}
		d := rig.rest[toe] - rig.rest[foot]
		heel_back += 0.35 * linalg.length(V3{d.x, 0, d.z}) / 2
		rig.leg_len[side] = {linalg.length(rig.rest[LEGS[side][1]] - rig.rest[LEGS[side][0]]), linalg.length(rig.rest[foot] - rig.rest[LEGS[side][1]])}
	}
	heel_back = max(heel_back, 0.012)
	for side in 0 ..< 2 {
		foot, toe := LEGS[side][2], LEGS[side][3]
		sole := min(rig.rest[foot].y, rig.rest[toe].y)
		if bone := rig.bone[toe]; bone >= 0 {
			if child := first_child(reference, bone); child >= 0 {
				sole = min(sole, to_rig(rig, world[child].translation).y)
			}
		}
		drop := sole - rig.rest[foot].y
		ball := rig.rest[toe] - rig.rest[foot]
		ball.y = drop
		mirror := side == 0 ? 1.0 : -1.0
		rig.soles[side] = {
			V3{0, drop, -heel_back} + V3{f64(heel_marker.x) * mirror, f64(heel_marker.y), f64(heel_marker.z)},
			ball + V3{f64(ball_marker.x) * mirror, f64(ball_marker.y), f64(ball_marker.z)},
		}
	}
	for side in 0 ..< 2 {
		if rig.arms[side] {
			a := ARMS[side]
			rig.arm_len[side] = {linalg.length(rig.rest[a[1]] - rig.rest[a[0]]), linalg.length(rig.rest[a[2]] - rig.rest[a[1]])}
			if min(rig.arm_len[side][0], rig.arm_len[side][1]) < 1e-5 {
				rig.arms[side] = false
			}
		}
	}
	if min(rig.leg_len[0][0], rig.leg_len[0][1], rig.leg_len[1][0], rig.leg_len[1][1]) < 1e-5 {
		rig.legs = false
	}
	return rig, true
}

@(private = "file")
first_child :: proc(skeleton: Skeleton, bone: int) -> int {
	for b, i in skeleton.bones {
		if b.parent == bone {
			return i
		}
	}
	return -1
}

@(private = "file")
columns :: proc(a, b, c: V3) -> M3 {
	return M3{
		a.x, b.x, c.x,
		a.y, b.y, c.y,
		a.z, b.z, c.z,
	}
}

@(private = "file")
column :: proc(m: M3, j: int) -> V3 {
	return {m[0, j], m[1, j], m[2, j]}
}

@(private = "file")
v3 :: proc(v: [3]f32) -> V3 {
	return {f64(v.x), f64(v.y), f64(v.z)}
}

@(private = "file")
q64 :: proc(q: quaternion128) -> quaternion256 {
	return quaternion(w = f64(q.w), x = f64(q.x), y = f64(q.y), z = f64(q.z))
}

@(private = "file")
to_rig :: proc(rig: Reach_Rig, p: [3]f32) -> V3 {
	return linalg.transpose(rig.basis) * (v3(p) - rig.origin) * rig.scale
}

@(private = "file")
rig_point :: proc(rig: Reach_Rig, c: V3) -> [3]f32 {
	p := rig.origin + rig.basis * (c / rig.scale)
	return {f32(p.x), f32(p.y), f32(p.z)}
}

// A joint's model-space rotation from its calibrated change.
@(private = "file")
rig_rotation :: proc(rig: Reach_Rig, j: Reach_Joint, g: M3) -> quaternion128 {
	q := linalg.normalize(linalg.quaternion_from_matrix3_f64(rig.basis * g * linalg.transpose(rig.basis)) * rig.ref[j])
	return quaternion(w = f32(q.w), x = f32(q.x), y = f32(q.y), z = f32(q.z))
}

// The joints of a model-space pose in the rig's calibrated frame.
@(private = "file")
pose_of :: proc(rig: Reach_Rig, world: []Transform) -> (pose: Reach_Pose) {
	for j in Reach_Joint {
		pose.g[j] = IDENTITY
		if bone := rig.bone[j]; bone >= 0 {
			pose.p[j] = to_rig(rig, world[bone].translation)
			delta := q64(world[bone].rotation) * conj(rig.ref[j])
			pose.g[j] = linalg.transpose(rig.basis) * linalg.matrix3_from_quaternion_f64(delta) * rig.basis
		}
	}
	for side in 0 ..< 2 {
		foot, toe := LEGS[side][2], LEGS[side][3]
		if rig.bone[toe] < 0 {
			pose.p[toe] = pose.p[foot] + pose.g[foot] * (rig.rest[toe] - rig.rest[foot])
			pose.g[toe] = pose.g[foot]
		}
	}
	return
}

// The height of a foot's lower marker above the floor.
@(private = "file")
lowest_marker :: proc(rig: Reach_Rig, pose: Reach_Pose, side: int) -> f64 {
	ankle := LEGS[side][2]
	low := max(f64)
	for m in rig.soles[side] {
		low = min(low, pose.p[ankle].y + (pose.g[ankle] * m).y)
	}
	return low
}

// ---- rotation math -------------------------------------------------------------

@(private = "file")
unit :: proc(v, fallback: V3) -> V3 {
	length := linalg.length(v)
	return length > 1e-9 ? v / length : fallback
}

@(private = "file")
skew :: proc(v: V3) -> M3 {
	return M3{
		0, -v.z, v.y,
		v.z, 0, -v.x,
		-v.y, v.x, 0,
	}
}

@(private = "file")
transpose_times :: proc(j: Jacobian, v: V3) -> (out: [4]f64) {
	for c in 0 ..< 4 {
		out[c] = j[0, c] * v.x + j[1, c] * v.y + j[2, c] * v.z
	}
	return
}

@(private = "file")
jacobian_times :: proc(j: Jacobian, x: [4]f64) -> (out: V3) {
	for r in 0 ..< 3 {
		out[r] = j[r, 0] * x[0] + j[r, 1] * x[1] + j[r, 2] * x[2] + j[r, 3] * x[3]
	}
	return
}

@(private = "file")
bone_frame :: proc(direction: V3) -> M3 {
	y := unit(direction, UP)
	hint := abs(linalg.dot(y, FORWARD)) < 0.9 ? FORWARD : UP
	x := unit(linalg.cross(y, hint), LEFT)
	return columns(x, y, linalg.cross(x, y))
}

// The shortest rotation taking one direction onto another.
@(private = "file")
swing :: proc(before, after: V3) -> M3 {
	u := unit(before, UP)
	v := unit(after, UP)
	cosine := clamp(linalg.dot(u, v), -1, 1)
	if cosine < -1 + 1e-8 {
		axis := column(bone_frame(u), 0)
		return 2 * linalg.outer_product(axis, axis) - IDENTITY
	}
	k := skew(linalg.cross(u, v))
	return IDENTITY + k + (1 / (1 + cosine)) * (k * k)
}

@(private = "file")
hinge_rotation :: proc(axis: V3, angle: f64) -> M3 {
	k := skew(axis)
	return IDENTITY + math.sin(angle) * k + (1 - math.cos(angle)) * (k * k)
}

// A fraction of a rotation about its own axis.
@(private = "file")
rotation_fraction :: proc(rotation: M3, weight: f64) -> M3 {
	vee := V3{rotation[2, 1] - rotation[1, 2], rotation[0, 2] - rotation[2, 0], rotation[1, 0] - rotation[0, 1]}
	sine := linalg.length(vee) / 2
	cosine := (rotation[0, 0] + rotation[1, 1] + rotation[2, 2] - 1) / 2
	angle := math.atan2(sine, cosine)
	if angle < 1e-6 {
		return IDENTITY
	}
	axis: V3
	if math.PI - angle < 1e-5 {
		// Half-turn: the axis is the longest column of R + I.
		sum := rotation + IDENTITY
		best := 0
		for j in 1 ..< 3 {
			if linalg.length(column(sum, j)) > linalg.length(column(sum, best)) {
				best = j
			}
		}
		axis = unit(column(sum, best), UP)
	} else {
		axis = vee / (2 * sine)
	}
	return hinge_rotation(axis, angle * weight)
}

@(private = "file")
smoothstep :: proc(value: f64) -> f64 {
	v := clamp(value, 0, 1)
	return v * v * (3 - 2 * v)
}

@(private = "file")
reach_interval :: proc(a, b: f64) -> (low, high: f64) {
	return math.sqrt(a * a + b * b + 2 * a * b * math.cos(155 * math.RAD_PER_DEG)), a + b - 1e-6
}

@(private = "file")
projected :: proc(vector, axis: V3) -> V3 {
	return vector - axis * linalg.dot(vector, axis)
}

@(private = "file")
blend_direction :: proc(first, second: V3, weight: f64) -> V3 {
	angle := math.acos(clamp(linalg.dot(first, second), -1, 1))
	tangent := unit(projected(second, first), column(bone_frame(first), 0))
	return first * math.cos(weight * angle) + tangent * math.sin(weight * angle)
}

@(private = "file")
aim_midpoint :: proc(first, second, pole: V3) -> (midpoint: V3, ok: bool) {
	dot := linalg.dot(first, second)
	if dot > -0.8 {
		return
	}
	bend := unit(projected(pole, first), column(bone_frame(first), 0))
	influence := 0.5 * smoothstep((-dot - 0.8) / 0.17)
	return unit(first + second + influence * bend, bend), true
}

@(private = "file")
aim_direction :: proc(first, second: V3, weight: f64, pole: V3) -> V3 {
	midpoint, ok := aim_midpoint(first, second, pole)
	if !ok {
		return blend_direction(first, second, weight)
	}
	if weight <= 0.5 {
		return blend_direction(first, midpoint, 2 * weight)
	}
	return blend_direction(midpoint, second, 2 * weight - 1)
}

// A limb's signed bend direction in the calibrated rest: the way its middle
// joint points from the line between its ends, or the body's facing (knees
// forward, elbows back) where it is straight.
@(private = "file")
rest_bend :: proc(rig: Reach_Rig, joints: [3]Reach_Joint, leg: bool) -> V3 {
	rest := rig.rest
	upper, elbow, wrist := rest[joints[0]], rest[joints[1]], rest[joints[2]]
	lateral := LEFT
	if leg {
		lateral = unit(rest[.Thigh_L] - rest[.Thigh_R], LEFT)
	} else if rig.arms[0] && rig.arms[1] {
		lateral = unit(rest[.Arm_L] - rest[.Arm_R], LEFT)
	}
	up := unit(projected(rest[.Head] - rest[.Hips], lateral), UP)
	facing := leg ? linalg.cross(lateral, up) : linalg.cross(up, lateral)
	axis := unit(wrist - upper, lateral)
	fallback := unit(projected(facing, axis), unit(projected(-up, axis), column(bone_frame(axis), 0)))
	observed := projected(elbow - upper, axis)
	confidence := smoothstep(linalg.length(observed) / (0.08 * linalg.length(elbow - upper)))
	observed = unit(observed, fallback)
	return aim_direction(fallback, observed, confidence, up)
}

// ---- limb solves ----------------------------------------------------------------

// Bounded damped-Jacobian steps of a two-bone limb towards a goal, without
// picking a new bend branch. preserve_pose holds the FK pose as a prior;
// limit_posture softens an unreachable goal.
@(private = "file")
relax_limb :: proc(pose: ^Reach_Pose, joints: [3]Reach_Joint, lengths: [2]f64, rest_hinge, goal: V3, preserve_pose := false, posture_weight := 0.35, iterations := 8, limit_posture := 0.0) {
	hip, knee, ankle := joints[0], joints[1], joints[2]
	origin := pose.p[hip]
	span := lengths[0] + lengths[1]
	damping := ((preserve_pose ? posture_weight : 0.15) * span) * ((preserve_pose ? posture_weight : 0.15) * span)
	prior := (limit_posture * span) * (limit_posture * span)
	total: [4]f64
	turn :: proc(vector: V3) -> (M3, V3) {
		size := linalg.length(vector)
		if size < 1e-12 {
			return IDENTITY, vector
		}
		// A trust region keeps the local Jacobian valid for large steps.
		angle := 0.35 * math.tanh(size / 0.35)
		return hinge_rotation(vector / size, angle), vector * (angle / size)
	}
	for _ in 0 ..< iterations {
		error := goal - pose.p[ankle]
		if linalg.length(error) <= 1e-9 {
			break
		}
		upper := pose.p[knee] - origin
		lower := pose.p[ankle] - pose.p[knee]
		// The posed joint axis, never a plane fitted each step (which can
		// reverse when the chain crosses a singularity).
		hinge := unit(pose.g[hip] * rest_hinge, rest_hinge)
		v := upper + lower
		bend := linalg.cross(hinge, lower)
		jacobian := Jacobian{
			0, v.z, -v.y, bend.x,
			-v.z, 0, v.x, bend.y,
			v.y, -v.x, 0, bend.z,
		}
		step: [4]f64
		if prior > 0 {
			normal := linalg.transpose(jacobian) * jacobian + (damping + prior) * M4(1)
			step = linalg.inverse(normal) * (transpose_times(jacobian, error) - prior * total)
		} else {
			residual := preserve_pose ? error + jacobian_times(jacobian, total) : error
			step = transpose_times(jacobian, linalg.inverse(jacobian * linalg.transpose(jacobian) + damping * IDENTITY) * residual)
			if preserve_pose {
				step -= total
			}
		}
		first, actual := turn(step.xyz)
		second, knee_step := turn(hinge * step.w)
		total.xyz += actual
		total.w += linalg.dot(knee_step, hinge)
		upper = first * upper
		lower = first * second * lower
		pose.p[knee] = origin + upper
		pose.p[ankle] = origin + upper + lower
		pose.g[hip] = first * pose.g[hip]
		pose.g[knee] = first * second * pose.g[knee]
	}
}

// Fits the ankle's clearance goal by separating the leg's aim from the knee
// flexion it needs along the calibrated hinge, keeping both lengths; near the
// reach limits it fades into the bounded joint solve.
@(private = "file")
place_floor :: proc(pose: ^Reach_Pose, rig: Reach_Rig, side: int, rest_hinge, goal: V3) {
	hip, knee, ankle := LEGS[side][0], LEGS[side][1], LEGS[side][2]
	if linalg.length(goal - pose.p[ankle]) <= 1e-9 {
		return
	}
	origin := pose.p[hip]
	upper := pose.p[knee] - origin
	lower := pose.p[ankle] - pose.p[knee]
	first, second := rig.leg_len[side][0], rig.leg_len[side][1]
	span := first + second
	vector := goal - origin
	radius := linalg.length(vector)
	direction := unit(vector, unit(upper + lower, unit(upper, -UP)))
	width_squared := (0.01 * span) * (0.01 * span)
	confidence := smoothstep(radius * radius / width_squared)
	old_direction := unit(upper + lower, direction)
	inner_limit := abs(first - second)
	distance := clamp(radius, inner_limit, span)
	// A small radial change can turn a deeply folded knee a long way.
	confidence *= smoothstep((distance - inner_limit) / (0.35 * min(first, second)))
	along, height_squared: f64
	if distance > 1e-10 * span {
		along = (first * first - second * second + distance * distance) / (2 * distance)
		height_squared = max(0, first * first - along * along)
	}
	confidence *= smoothstep(height_squared / (4 * width_squared))

	analytic: [2]M3
	has_analytic := false
	if confidence > 0 {
		height := math.sqrt(height_squared)
		reference := unit(linalg.cross(pose.g[hip] * rest_hinge, old_direction), {})
		observed := projected(upper, old_direction)
		observed_height := linalg.length(observed)
		// At extension the measured pole says little: new flexion goes to the
		// posed hinge, geometric steering fading in as the thigh and the
		// hip-ankle line separate (about 2 to 20 degrees).
		geometry := smoothstep((observed_height / first - 0.035) / 0.307)
		pole := height * observed / max(observed_height, 0.01 * span)
		flexion := max(0, height - observed_height)
		if flexion > 0 && along > 0 && distance > along {
			forward := linalg.dot(observed, reference)
			perpendicular := observed - forward * reference
			required := math.sqrt(max(0, height_squared - linalg.dot(perpendicular, perpendicular)))
			advance := min(required - forward, 2 * flexion)
			steered := observed + advance * reference
			closure := smoothstep(min(along, distance - along) / (0.1 * min(first, second)))
			steer := (1 - geometry) * closure
			pole += steer * (steered - pole)
		}
		pole_length := linalg.length(pole)
		if pole_length > 1e-9 {
			match := smoothstep((pole_length / height - 0.5) / 0.4)
			pole *= 1 + match * (height / pole_length - 1)
		}
		confidence *= smoothstep((linalg.dot(old_direction, direction) + 0.8) / 0.3)
		if pole_length > 1e-9 {
			pole = swing(old_direction, direction) * pole
		}
		sq := min(linalg.dot(pole, pole), height_squared)
		upper_aim := math.copy_sign(math.sqrt(max(0, first * first - sq)), along)
		lower_aim := math.copy_sign(math.sqrt(max(0, second * second - sq)), distance - along)
		new_upper := upper_aim * direction + pole
		new_lower := lower_aim * direction - pole
		alignment := min(linalg.dot(upper, new_upper) / (first * first), linalg.dot(lower, new_lower) / (second * second))
		confidence *= smoothstep((alignment - 0.45) / 0.35)
		analytic = {swing(upper, new_upper) * pose.g[hip], swing(lower, new_lower) * pose.g[knee]}
		has_analytic = true
		if confidence >= 1 {
			pose.g[hip], pose.g[knee] = analytic[0], analytic[1]
			pose.p[knee] = origin + new_upper
			pose.p[ankle] = origin + new_upper + new_lower
			return
		}
	}

	// A degenerate or unreachable circle gives no stable knee pole: the
	// bounded solve, with a smooth workspace prior.
	excess := max(0, radius - span, inner_limit - radius)
	prior := 0.15 * smoothstep(excess / (0.1 * span))
	relax_limb(pose, {hip, knee, ankle}, rig.leg_len[side], rest_hinge, goal, limit_posture = prior)
	if has_analytic {
		for joint, k in ([2]Reach_Joint{hip, knee}) {
			pose.g[joint] = rotation_fraction(analytic[k] * linalg.transpose(pose.g[joint]), confidence) * pose.g[joint]
		}
		pose.p[knee] = origin + pose.g[hip] * (rig.rest[knee] - rig.rest[hip])
		pose.p[ankle] = pose.p[knee] + pose.g[knee] * (rig.rest[ankle] - rig.rest[knee])
	}
}

// The knee's bend direction: the incoming plane, with the posed hinge's
// where that plane is weak.
@(private = "file")
knee_cue :: proc(upper, axis, hinge: V3, thigh_length, requested_height: f64) -> V3 {
	observed := projected(upper, axis)
	magnitude := linalg.length(observed)
	reference := linalg.cross(hinge, axis)
	weight := smoothstep((magnitude / thigh_length - 0.035) / 0.17)
	extra := (1 - weight) * max(0, requested_height - magnitude)
	return (observed + extra * reference) / max(magnitude + extra, 1e-9)
}

// Puts the ankle on its goal with the two-bone geometry, the foot turned to rotation.
@(private = "file")
place_leg :: proc(pose: ^Reach_Pose, rig: Reach_Rig, side: int, hinge, ankle_goal: V3, ankle_rotation: M3) {
	upper, lower, ankle := LEGS[side][0], LEGS[side][1], LEGS[side][2]
	p := &pose.p
	g := &pose.g
	a, b := rig.leg_len[side][0], rig.leg_len[side][1]
	old_upper, old_lower := p[lower] - p[upper], p[ankle] - p[lower]
	desired := ankle_goal - p[upper]
	old_direction := unit(old_upper + old_lower, unit(old_upper, -UP))
	radius := linalg.length(desired)
	direction := unit(desired, old_direction)
	// Near the hip or across an opposing axis the aim is ill-defined: keep
	// part of the incoming one.
	aim_weight := smoothstep(radius / (0.02 * (a + b))) * smoothstep((1 + linalg.dot(direction, old_direction)) / 0.12)
	direction = unit(old_direction + aim_weight * (direction - old_direction), old_direction)
	low, high := reach_interval(a, b)
	distance := clamp(radius, low, high)
	aim := swing(old_direction, direction)
	along := (a * a - b * b + distance * distance) / (2 * distance)
	requested_height := math.sqrt(max(0, a * a - along * along))
	cue := knee_cue(old_upper, old_direction, g[upper] * hinge, a, requested_height)
	cue_length := linalg.length(cue)
	// Two opposed cues can cancel: ask for less bend there.
	fit := smoothstep(cue_length / 0.55)
	distance = (a + b) + fit * fit * (distance - (a + b))
	along = (a * a - b * b + distance * distance) / (2 * distance)
	height := math.sqrt(max(0, a * a - along * along))
	pole := (height / max(cue_length, 1e-9)) * (aim * cue)
	first := along * direction + pole
	second := distance * direction - first
	g[upper] = swing(aim * old_upper, first) * aim * g[upper]
	g[lower] = swing(aim * old_lower, second) * aim * g[lower]
	g[ankle] = ankle_rotation
	p[lower], p[ankle] = p[upper] + first, p[upper] + first + second
}

// A rig's leg span: a neutral leg's hip-to-ankle length plus the hip width.
@(private = "file")
travel_span :: proc(rig: Reach_Rig) -> f64 {
	width := linalg.length(rig.rest[.Thigh_L] - rig.rest[.Thigh_R])
	leg := (linalg.length(rig.rest[.Foot_L] - rig.rest[.Thigh_L]) + linalg.length(rig.rest[.Foot_R] - rig.rest[.Thigh_R])) / 2
	return leg + width
}

@(private = "file")
positive_lift :: proc(depth, width: f64) -> f64 {
	if width > 0 && -width < depth && depth < width {
		return (depth + width) * (depth + width) / (4 * width)
	}
	return max(0, depth)
}

// Leaves room for the FK knee bend as an ankle goal nears full extension.
@(private = "file")
soften_extension :: proc(origin, ankle, fk_ankle: V3, lengths: [2]f64, strength: f64) -> V3 {
	vector := ankle - origin
	distance := linalg.length(vector)
	a, b := lengths[0], lengths[1]
	fk_radius := linalg.length(fk_ankle - origin)
	if distance <= fk_radius || distance <= 1e-9 {
		return ankle
	}
	fk_angle := math.acos(clamp((fk_radius * fk_radius - a * a - b * b) / (2 * a * b), -1, 1))
	limit := math.sqrt(a * a + b * b + 2 * a * b * math.cos(fk_angle * strength))
	width := max(0, limit - fk_radius) * strength
	if distance <= limit - width {
		return ankle
	}
	radius := width > 1e-9 ? limit - width * math.exp(-(distance - limit + width) / width) : limit
	if radius <= 0 {
		return origin
	}
	// Onto the softened reach sphere by a continuous metric: upright goals
	// resist moving across, level ones move radially.
	horizontal := vector.x * vector.x + vector.z * vector.z
	mobility := horizontal / (distance * distance)
	squared_error :: proc(m, horizontal, mobility, y, radius: f64) -> f64 {
		return horizontal / ((1 + m * mobility) * (1 + m * mobility)) + y * y / ((1 + m) * (1 + m)) - radius * radius
	}
	low, high := 0.0, max(1, distance / radius - 1)
	for squared_error(high, horizontal, mobility, vector.y, radius) > 0 {
		high *= 2
	}
	for _ in 0 ..< 40 {
		middle := (low + high) / 2
		if squared_error(middle, horizontal, mobility, vector.y, radius) > 0 {
			low = middle
		} else {
			high = middle
		}
	}
	m := (low + high) / 2
	corrected := vector
	corrected.x /= 1 + m * mobility
	corrected.z /= 1 + m * mobility
	corrected.y /= 1 + m
	return origin + corrected
}

// ---- legs ------------------------------------------------------------------------

// What the leg solve works out once per clip.
@(private = "file")
Leg_Reach :: struct {
	hinges:          [2]V3,
	gain:            f64,
	src_root:        V3,
	root_offset:     V3,
	hip_pivot:       V3,
	foot_offset:     [2]V3,
	leg_scale:       [2]f64,
	leg_span_offset: [2]V3,
}

@(private = "file")
legs_make :: proc(source, target: Reach_Rig) -> (legs: Leg_Reach) {
	for side in 0 ..< 2 {
		hip, ankle := LEGS[side][0], LEGS[side][2]
		line := unit(target.rest[ankle] - target.rest[hip], -UP)
		legs.hinges[side] = unit(linalg.cross(line, rest_bend(target, {hip, LEGS[side][1], ankle}, true)), column(bone_frame(line), 0))
	}
	span := travel_span(source)
	legs.gain = span > 1e-6 ? travel_span(target) / span : 1
	legs.src_root = source.rest[.Hips]
	legs.root_offset = target.rest[.Hips] - legs.gain * legs.src_root
	src_center := (source.rest[.Thigh_L] + source.rest[.Thigh_R]) / 2
	dst_center := (target.rest[.Thigh_L] + target.rest[.Thigh_R]) / 2
	// Part of the differing pelvis-to-socket offset is carried through the
	// hips' pitch and roll.
	legs.hip_pivot = 0.65 * (legs.gain * (src_center - legs.src_root) - (dst_center - target.rest[.Hips]))
	src_ankle_height := (source.soles[0][0].y + source.soles[0][1].y + source.soles[1][0].y + source.soles[1][1].y) / 4
	dst_ankle_height := (target.soles[0][0].y + target.soles[0][1].y + target.soles[1][0].y + target.soles[1][1].y) / 4
	for side in 0 ..< 2 {
		hip, ankle := LEGS[side][0], LEGS[side][2]
		width := (target.rest[hip] - dst_center).x - legs.gain * (source.rest[hip] - src_center).x
		legs.foot_offset[side] = {width, legs.gain * src_ankle_height - dst_ankle_height, 0}
		legs.leg_scale[side] = (target.leg_len[side][0] + target.leg_len[side][1]) / (source.leg_len[side][0] + source.leg_len[side][1])
		legs.leg_span_offset[side] = target.rest[ankle] - target.rest[hip] - legs.leg_scale[side] * (source.rest[ankle] - source.rest[hip])
	}
	return
}

// Where the target's hips and ankles go for a source pose.
@(private = "file")
legs_targets :: proc(legs: Leg_Reach, source: Reach_Pose, planar, hip_offset: f64) -> (root: V3, feet: [2]V3) {
	root = legs.gain * source.p[.Hips] + legs.root_offset + source.g[.Hips] * legs.hip_pivot - legs.hip_pivot
	shift := (planar - legs.gain) * (source.p[.Hips] - legs.src_root)
	shift.y = 0
	root += shift
	for side in 0 ..< 2 {
		ankle := LEGS[side][2]
		feet[side] = legs.gain * source.p[ankle] + source.g[ankle] * legs.foot_offset[side] + shift
	}
	root.y += hip_offset
	return
}

// The ankle lifted (and, below full stiffness, the sole turned flatter) so
// neither marker is under the floor.
@(private = "file")
floor_goal :: proc(rig: Reach_Rig, side: int, ankle: V3, rotation: M3, stiffness, softness: f64) -> (V3, M3) {
	markers := rig.soles[side]
	heights := [2]f64{ankle.y + (rotation * markers[0]).y, ankle.y + (rotation * markers[1]).y}
	depth := -min(heights[0], heights[1])
	if depth <= -softness {
		return ankle, rotation
	}
	if stiffness >= 1 {
		return ankle + positive_lift(depth, softness) * UP, rotation
	}
	// Pivot near the lower support point; roll only when the other is near
	// the floor too, and never a sole facing away from it.
	weight := smoothstep(depth / (0.015 + 3 * softness)) * (1 - smoothstep((max(heights[0], heights[1]) - 0.020) / 0.055))
	weight *= (1 - stiffness) * smoothstep((rotation * UP).y)
	corrected := rotation_fraction(swing(rotation * UP, UP), weight) * rotation
	heel_weight := smoothstep(0.5 + (heights[1] - heights[0]) / 0.016)
	support := heel_weight * markers[0] + (1 - heel_weight) * markers[1]
	moved := ankle + (rotation - corrected) * support
	clearance := moved.y + min((corrected * markers[0]).y, (corrected * markers[1]).y)
	return moved + positive_lift(-clearance, softness) * UP, corrected
}

// An airborne foot's goal moved towards the source's leg bend, hip-relative.
@(private = "file")
ankle_bend_goal :: proc(legs: Leg_Reach, source_rig: Reach_Rig, source: Reach_Pose, side: int, origin, position: V3, knee_bend: f64) -> V3 {
	if knee_bend <= 0 {
		return position
	}
	hip, ankle := LEGS[side][0], LEGS[side][2]
	relative := source.p[ankle] - source.p[hip]
	local_goal := origin + legs.leg_scale[side] * relative + source.g[hip] * legs.leg_span_offset[side]
	clearance := lowest_marker(source_rig, source, side)
	free := smoothstep((clearance - 0.015) / (0.14 * (source_rig.leg_len[side][0] + source_rig.leg_len[side][1])))
	return position + knee_bend * free * (local_goal - position)
}

@(private = "file")
softness_of :: proc(rig: Reach_Rig, side: int, options: Reach_Options) -> f64 {
	return 0.020 * f64(max(options.knee_extension, options.knee_bend)) * (rig.leg_len[side][0] + rig.leg_len[side][1])
}

// The ankle by the two-bone geometry.
@(private = "file")
guided_ankle :: proc(legs: Leg_Reach, rig, source_rig: Reach_Rig, source: Reach_Pose, pose: ^Reach_Pose, side: int, goal: V3, weights: Reach_Weights, options: Reach_Options) {
	hip, knee, ankle := LEGS[side][0], LEGS[side][1], LEGS[side][2]
	weight, rotation_weight := f64(weights.position), f64(weights.rotation)
	rotation := pose.g[ankle]
	ankle_fk := pose.p[ankle]
	origin := pose.p[hip]
	position := goal
	if weight > 0 {
		position = ankle_bend_goal(legs, source_rig, source, side, origin, position, f64(options.knee_bend))
	}
	if weight < 1 {
		position = ankle_fk + weight * (position - ankle_fk)
	}
	if weight > 0 && options.knee_extension > 0 {
		position = soften_extension(origin, position, ankle_fk, rig.leg_len[side], f64(options.knee_extension))
	}
	if rotation_weight < 1 && linalg.length(position - ankle_fk) > 1e-9 {
		preview := pose^
		place_leg(&preview, rig, side, legs.hinges[side], position, rotation)
		inherited := preview.g[knee] * linalg.transpose(pose.g[knee]) * rotation
		rotation = rotation_fraction(rotation * linalg.transpose(inherited), rotation_weight) * inherited
	}
	before_floor := rotation
	if options.floor_contact {
		position, rotation = floor_goal(rig, side, position, rotation, f64(options.foot_stiffness), softness_of(rig, side, options))
	}
	if weight == 0 && rotation == before_floor && linalg.length(position - ankle_fk) <= 1e-9 {
		return
	}
	place_leg(pose, rig, side, legs.hinges[side], position, rotation)
}

// The ankle by small damped steps that keep the FK posture, then the floor.
@(private = "file")
staged_ankle :: proc(legs: Leg_Reach, rig, source_rig: Reach_Rig, source: Reach_Pose, pose: ^Reach_Pose, side: int, goal: V3, weights: Reach_Weights, options: Reach_Options) {
	hip, knee, ankle := LEGS[side][0], LEGS[side][1], LEGS[side][2]
	original := pose.g[ankle]
	original_knee := pose.g[knee]
	target := ankle_bend_goal(legs, source_rig, source, side, pose.p[hip], goal, f64(options.knee_bend))
	if weight := f64(weights.position); weight > 0 {
		if options.knee_extension > 0 {
			target = soften_extension(pose.p[hip], target, pose.p[ankle], rig.leg_len[side], f64(options.knee_extension))
		}
		target = pose.p[ankle] + weight * (target - pose.p[ankle])
		relax_limb(pose, {hip, knee, ankle}, rig.leg_len[side], legs.hinges[side], target, preserve_pose = true)
	}
	inherited := pose.g[knee] * linalg.transpose(original_knee) * original
	rotation := original
	if weights.rotation < 1 {
		rotation = rotation_fraction(original * linalg.transpose(inherited), f64(weights.rotation)) * inherited
	}
	if options.floor_contact {
		adjusted: V3
		adjusted, rotation = floor_goal(rig, side, pose.p[ankle], rotation, f64(options.foot_stiffness), softness_of(rig, side, options))
		place_floor(pose, rig, side, legs.hinges[side], adjusted)
	}
	pose.g[ankle] = rotation
}

// ---- arms ------------------------------------------------------------------------

// A goal kept inside the arm's reach, easing into its limits.
@(private = "file")
softened_goal :: proc(origin, goal: V3, low, high: f64) -> V3 {
	vector := goal - origin
	distance := linalg.length(vector)
	margin := 0.012 * high
	if low + margin <= distance && distance <= high - margin {
		return goal
	}
	positive :: proc(value, margin: f64) -> f64 {
		if value <= -margin {
			return 0
		}
		if value >= margin {
			return value
		}
		return (value + margin) * (value + margin) / (4 * margin)
	}
	bounded := low + positive(distance - low, margin) - positive(distance - high, margin)
	return origin + bounded * unit(vector, -UP)
}

// The FK distance kept inside the reach, easing into a limit only when the
// goal moves away from the FK distance towards it.
@(private = "file")
reachable_distance :: proc(distance, fk_distance, first, second: f64) -> f64 {
	low := abs(first - second) + 1e-7
	high := first + second - 1e-7
	width := 0.025 * high
	lower := min(width, max(0, fk_distance - low) * 0.9)
	upper := min(width, max(0, high - fk_distance) * 0.9)
	if lower > 1e-8 && distance < low + lower {
		fraction := clamp((distance - low + lower) / (2 * lower), 0, 1)
		return low + lower * fraction * fraction
	}
	if upper > 1e-8 && distance > high - upper {
		fraction := clamp((high + upper - distance) / (2 * upper), 0, 1)
		return high - upper * fraction * fraction
	}
	return clamp(distance, low, high)
}

// Moves the wrist by offset in the arm's own bend plane.
@(private = "file")
place_fk_wrist :: proc(pose: ^Reach_Pose, joints: [3]Reach_Joint, lengths: [2]f64, offset: V3) {
	shoulder, elbow, wrist := joints[0], joints[1], joints[2]
	origin := pose.p[shoulder]
	before := pose.p[wrist] - origin
	old_first := pose.p[elbow] - origin
	old_second := pose.p[wrist] - pose.p[elbow]
	axis := unit(before, unit(old_first, -UP))
	bend := old_first - axis * linalg.dot(old_first, axis)
	bend_height := linalg.length(bend)
	first, second := lengths[0], lengths[1]
	influence := smoothstep(bend_height / (0.12 * min(first, second)))
	moved := offset * influence
	if bend_height < 1e-9 || linalg.length(moved) < 1e-8 {
		return
	}
	requested := before + moved
	direction := unit(requested, axis)
	distance := reachable_distance(linalg.length(requested), linalg.length(before), first, second)
	pole := swing(axis, direction) * (bend / bend_height)
	along := (first * first - second * second + distance * distance) / (2 * distance)
	new_first := along * direction + math.sqrt(max(0, first * first - along * along)) * pole
	new_second := distance * direction - new_first
	pose.p[elbow] = origin + new_first
	pose.p[wrist] = origin + distance * direction
	pose.g[shoulder] = swing(old_first, new_first) * pose.g[shoulder]
	pose.g[elbow] = swing(old_second, new_second) * pose.g[elbow]
}

// One regularized step towards the wrist goal, the elbow on the calibrated hinge.
@(private = "file")
place_calibrated_wrist :: proc(pose: ^Reach_Pose, joints: [3]Reach_Joint, lengths: [2]f64, goal: V3, weight: f64, rest_pole, rest_axis: V3) -> bool {
	wrist := joints[2]
	if weight <= 0 || linalg.length(goal - pose.p[wrist]) <= 1e-8 {
		return false
	}
	previous := pose.p[wrist]
	hinge := unit(linalg.cross(unit(rest_axis, -UP), rest_pole), column(bone_frame(rest_axis), 0))
	requested := previous + weight * (goal - previous)
	relax_limb(pose, joints, lengths, hinge, requested, preserve_pose = true, iterations = 1)
	return true
}

// Moves each reaching wrist towards the source's; returns each one's goal.
@(private = "file")
reach_wrists :: proc(legs: Leg_Reach, rig: Reach_Rig, source, raw: Reach_Pose, pose: ^Reach_Pose, planar: f64, arms: [2]bool, poles: [2]V3, options: Reach_Options) -> (goals: [2]V3) {
	calibrated := options.hand_mode == .Calibrated
	wrist_offset: V3
	alignment: M3
	if calibrated {
		travel := (planar - legs.gain) * (source.p[.Hips] - legs.src_root)
		wrist_offset = {legs.root_offset.x + travel.x, 0, legs.root_offset.z + travel.z}
	} else {
		alignment = pose.g[.Chest] * linalg.transpose(source.g[.Chest])
	}
	for side in 0 ..< 2 {
		if !arms[side] {
			continue
		}
		joints := ARMS[side]
		shoulder, elbow, wrist := joints[0], joints[1], joints[2]
		position := f64(options.hands[side].position)
		rotation := f64(options.hands[side].rotation)
		lengths := rig.arm_len[side]
		source_wrist := source.p[wrist]
		// From the chest, the source's offset is scaled by the ratio of leg
		// spans (Toyxyz copies it in metres, for rigs of one size).
		goal := calibrated ? legs.gain * source_wrist + wrist_offset : pose.p[.Chest] + alignment * (source_wrist - source.p[.Chest]) * legs.gain
		goals[side] = goal
		origin := pose.p[shoulder]
		// A goal at the shoulder gives no direction for the bend plane.
		position *= smoothstep(linalg.length(goal - origin) / (0.02 * (lengths[0] + lengths[1])))
		if calibrated {
			if !place_calibrated_wrist(pose, joints, lengths, goal, position, poles[side], rig.rest[wrist] - rig.rest[shoulder]) {
				continue
			}
		} else {
			low, high := reach_interval(lengths[0], lengths[1])
			goal = softened_goal(origin, goal, low, high)
			place_fk_wrist(pose, joints, lengths, (goal - pose.p[wrist]) * position)
		}
		if rotation >= 1 {
			continue
		}
		original := raw.g[wrist]
		inherited := pose.g[elbow] * linalg.transpose(raw.g[elbow]) * original
		pose.g[wrist] = rotation <= 0 ? inherited : rotation_fraction(original * linalg.transpose(inherited), rotation) * inherited
	}
	return
}
