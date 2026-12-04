package domain

import "core:math"
import "core:math/linalg"

import "../formats/model"

// Step 1c: egocentric mapping of the arms' surface relations, after Molla,
// Galvan Debarba and Boulic, "Egocentric Mapping of Body Surface
// Constraints" (IEEE TVCG 24(7), 2018, doi 10.1109/TVCG.2017.2708083, and
// its appendix). Each frame, every elbow and wrist of the source is written
// as a weighted sum of displacements from reference points on the source's
// body surface approximation (a crude trunk mesh, and capsules for the
// head, the other arm and the legs), the weights favouring near surfaces the
// joint faces (appendix A); each displacement is normalised by its kinematic
// path (section 5.2). The same reference points on the target's surface,
// with the displacements scaled by the target's paths, give the target's
// joint positions, which an analytic arm IK reaches: the standard (wrist
// first) and reversed (elbow first) solutions slerped by the joints'
// importance (appendix C), enforced gradually (algorithm 1's limb loop),
// the first pass leaving out the arms' relations to each other (section
// 6.1). A hand 3 cm in front of the source's chest lands 3 cm in front of
// the target's, not inside it; a touch stays a touch.
//
// Not ported: the egocentric planes (section 5.3), body folding (6.4), the
// root and feet's ground normalisation (steps 1-2 place those), and the
// extremities' orientation (6.5: the hands keep their world rotation). The
// trunk mesh is built from rays at rest (rings round the spine) instead of
// hand-picked points, and the head is a capsule.

Egocentric_Options :: struct {
	// Iterations of the limb loop (maxLCount).
	iterations: int,
	// Below this distance (a fraction of the height) a reference point's
	// proximity stops growing (appendix A's epsilon).
	near:       f32,
	// The least orthogonality weight (cos alpha floor, appendix A).
	facing:     f32,
}

DEFAULT_EGOCENTRIC :: Egocentric_Options {
	iterations = 10,
	near       = 0.006,
	facing     = 0.1,
}

Egocentric_Report :: struct {
	// Why it did not run ("" when it did), frames whose arms it moved, and
	// the farthest it moved a wrist (a fraction of the height).
	skipped: string,
	frames:  int,
	moved:   f32,
}

@(private = "file")
LEVELS :: [7]f32{-0.15, 0, 0.2, 0.4, 0.6, 0.8, 1.0}
@(private = "file")
ANGLES :: 8
@(private = "file")
LANDS :: len(LEVELS) * ANGLES + 2

@(private = "file")
Capsule :: enum u8 {
	Upper_Arm_L,
	Forearm_L,
	Hand_L,
	Upper_Arm_R,
	Forearm_R,
	Hand_R,
	Thigh_L,
	Calf_L,
	Thigh_R,
	Calf_R,
	Head,
}

// Each capsule's start role and the role its end follows (the hand's and
// head's ends are points fixed to their own bone).
@(private = "file")
CAPSULE_ROLES := [Capsule][2]Role {
	.Upper_Arm_L = {.Upper_Arm_L, .Forearm_L},
	.Forearm_L   = {.Forearm_L, .Hand_L},
	.Hand_L      = {.Hand_L, .Hand_L},
	.Upper_Arm_R = {.Upper_Arm_R, .Forearm_R},
	.Forearm_R   = {.Forearm_R, .Hand_R},
	.Hand_R      = {.Hand_R, .Hand_R},
	.Thigh_L     = {.Thigh_L, .Calf_L},
	.Calf_L      = {.Calf_L, .Foot_L},
	.Thigh_R     = {.Thigh_R, .Calf_R},
	.Calf_R      = {.Calf_R, .Foot_R},
	.Head        = {.Head, .Head},
}

// The role tree the kinematic paths follow.
@(private = "file")
ROLE_PARENT := [Role]Role {
	.Hips        = .Hips,
	.Spine_1     = .Hips,
	.Spine_2     = .Spine_1,
	.Spine_3     = .Spine_2,
	.Neck        = .Spine_3,
	.Head        = .Neck,
	.Clavicle_L  = .Spine_3,
	.Upper_Arm_L = .Clavicle_L,
	.Forearm_L   = .Upper_Arm_L,
	.Hand_L      = .Forearm_L,
	.Clavicle_R  = .Spine_3,
	.Upper_Arm_R = .Clavicle_R,
	.Forearm_R   = .Upper_Arm_R,
	.Hand_R      = .Forearm_R,
	.Thigh_L     = .Hips,
	.Calf_L      = .Thigh_L,
	.Foot_L      = .Calf_L,
	.Toe_L       = .Foot_L,
	.Thigh_R     = .Hips,
	.Calf_R      = .Thigh_R,
	.Foot_R      = .Calf_R,
	.Toe_R       = .Foot_R,
	.Thumb_1_L ..= .Pinky_3_R = .Hips,
}

@(private = "file")
TRUNK_ROLES :: [5]Role{.Hips, .Spine_1, .Spine_2, .Spine_3, .Neck}

// A rig's body surface approximation: trunk landmarks (rest position and the
// bone they move with) and capsule radii and end points.
@(private = "file")
Ego_Rig :: struct {
	skeleton: Skeleton,
	bones:    [Role]int,
	rest:     []Transform,
	rest_inv: []Transform,
	height:   f32,
	land:     [LANDS][3]f32,
	land_bone: [LANDS]int,
	land_role: [LANDS]Role,
	// Each landmark's radius off the trunk axis (for a rig without a mesh,
	// borrowed and scaled).
	land_radius: [LANDS]f32,
	radius:   [Capsule]f32,
	// The hand's and head's capsule ends at rest (model space).
	tip:      [Capsule][3]f32,
	triangles: [dynamic][3]int,
}

// The trunk polyline's present joints at rest.
@(private = "file")
trunk_points :: proc(r: ^Ego_Rig, world: []Transform) -> (pts: [5][3]f32, roles: [5]Role, n: int) {
	for role in TRUNK_ROLES {
		if b := r.bones[role]; b >= 0 {
			pts[n] = world[b].translation
			roles[n] = role
			n += 1
		}
	}
	return
}

// Point and tangent along the trunk at arc fraction t (below 0 it goes on
// down the first segment), and the role whose bone it moves with.
@(private = "file")
trunk_at :: proc(pts: [5][3]f32, roles: [5]Role, n: int, t: f32) -> (p, tangent: [3]f32, role: Role) {
	total: f32
	for i in 1 ..< n {
		total += linalg.length(pts[i] - pts[i - 1])
	}
	if t <= 0 {
		d := linalg.normalize0(pts[1] - pts[0])
		return pts[0] + d * (t * total), d, roles[0]
	}
	along := t * total
	for i in 1 ..< n {
		l := linalg.length(pts[i] - pts[i - 1])
		if along <= l || i == n - 1 {
			d := linalg.normalize0(pts[i] - pts[i - 1])
			return pts[i - 1] + d * min(along, l), d, roles[i - 1]
		}
		along -= l
	}
	return pts[n - 1], {0, 0, 1}, roles[n - 1]
}

// Builds a rig's surface approximation from its skinned meshes, or (with no
// mesh) from like's radii scaled by scale.
@(private = "file")
ego_rig_make :: proc(skeleton: Skeleton, meshes: []Mesh, mapping: Bone_Mapping, profile: Body_Profile, like: ^Ego_Rig, scale: f32, allocator := context.allocator) -> (r: Ego_Rig, ok: bool) {
	context.allocator = allocator
	n := len(skeleton.bones)
	r.skeleton = skeleton
	r.bones = mapping.bones
	r.height = profile.height
	r.rest = make([]Transform, n)
	r.rest_inv = make([]Transform, n)
	model.rest_world(skeleton, r.rest)
	for t, i in r.rest {
		r.rest_inv[i] = model.transform_inverse(t)
	}
	for role in ([?]Role{.Hips, .Spine_1, .Neck, .Head, .Upper_Arm_L, .Forearm_L, .Hand_L, .Upper_Arm_R, .Forearm_R, .Hand_R, .Thigh_L, .Calf_L, .Foot_L, .Thigh_R, .Calf_R, .Foot_R}) {
		if b := r.bones[role]; b < 0 || b >= n {
			return {}, false
		}
	}
	pts, roles, np := trunk_points(&r, r.rest)
	if np < 2 {
		return {}, false
	}
	pos :: proc(r: ^Ego_Rig, role: Role) -> [3]f32 {return r.rest[r.bones[role]].translation}
	// Hand and head capsule ends.
	for side in 0 ..< 2 {
		c := side == 0 ? Capsule.Hand_L : Capsule.Hand_R
		hand, fore := side == 0 ? Role.Hand_L : Role.Hand_R, side == 0 ? Role.Forearm_L : Role.Forearm_R
		r.tip[c] = pos(&r, hand) + linalg.normalize0(pos(&r, hand) - pos(&r, fore)) * (0.08 * r.height)
	}
	r.tip[.Head] = pos(&r, .Head) + linalg.normalize0(pos(&r, .Head) - pos(&r, .Neck)) * (0.12 * r.height)
	// Vertices with their strongest bone, at rest.
	Vert :: struct {
		p:    [3]f32,
		bone: int,
	}
	verts := make([dynamic]Vert, 0, 4096, context.temp_allocator)
	for m in meshes {
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) {
			continue
		}
		for p, i in m.positions {
			best, bone := f32(0), -1
			for k in 0 ..< 4 {
				if m.weights[i][k] > best && int(m.joints[i][k]) < n {
					best, bone = m.weights[i][k], int(m.joints[i][k])
				}
			}
			if bone >= 0 {
				append(&verts, Vert{p, bone})
			}
		}
	}
	has_mesh := len(verts) > 0 && like == nil
	// Each bone's capsule or trunk owner: the nearest mapped ancestor role.
	owner := make([]Role, n, context.temp_allocator)
	owned := make([]bool, n, context.temp_allocator)
	for b, i in skeleton.bones {
		if b.parent >= 0 {
			owner[i], owned[i] = owner[b.parent], owned[b.parent]
		}
		for role in Role {
			if r.bones[role] == i {
				owner[i], owned[i] = role, true
			}
		}
	}
	// Capsule radii: the mean distance of the segment's vertices to its axis.
	for c in Capsule {
		roles := CAPSULE_ROLES[c]
		a := pos(&r, roles[0])
		b := c == .Hand_L || c == .Hand_R || c == .Head ? r.tip[c] : pos(&r, roles[1])
		if !has_mesh {
			r.radius[c] = like != nil ? like.radius[c] * scale : 0.03 * r.height
			continue
		}
		sum, count: f32
		for v in verts {
			own := owner[v.bone]
			if !owned[v.bone] || own != roles[0] {
				continue
			}
			ab := b - a
			t := clamp(linalg.dot(v.p - a, ab) / max(linalg.dot(ab, ab), 1e-12), 0, 1)
			sum += linalg.length(v.p - (a + t * ab))
			count += 1
		}
		r.radius[c] = count > 0 ? sum / count : 0.03 * r.height
	}
	// Trunk rings: rays off the trunk axis at rest.
	trunk_role :: proc(role: Role) -> bool {
		return role == .Hips || role == .Spine_1 || role == .Spine_2 || role == .Spine_3 || role == .Neck || role == .Clavicle_L || role == .Clavicle_R
	}
	levels := LEVELS
	for t, li in levels {
		center, tangent, role := trunk_at(pts, roles, np, t)
		fwd := linalg.normalize0(profile.forward - tangent * linalg.dot(profile.forward, tangent))
		left := linalg.normalize0(linalg.cross(tangent, fwd))
		if linalg.dot(left, profile.left) < 0 {
			left = -left
		}
		for a in 0 ..< ANGLES {
			k := li * ANGLES + a
			theta := f32(a) * 2 * math.PI / ANGLES
			dir := fwd * math.cos(theta) + left * math.sin(theta)
			radius: f32
			if has_mesh {
				spacing := 0.2 * linalg.length(pts[np - 1] - pts[0])
				for v in verts {
					if !owned[v.bone] || !trunk_role(owner[v.bone]) {
						continue
					}
					d := v.p - center
					axial := linalg.dot(d, tangent)
					if abs(axial) > spacing * 0.5 {
						continue
					}
					radial := d - tangent * axial
					along := linalg.dot(radial, dir)
					if along <= 0 || along * along < 0.85 * linalg.dot(radial, radial) {
						continue
					}
					radius = max(radius, along)
				}
				if radius == 0 {
					radius = 0.1 * r.height
				}
			} else {
				radius = like != nil ? like.land_radius[k] * scale : 0.1 * r.height
			}
			r.land_radius[k] = radius
			r.land[k] = center + dir * radius
			r.land_role[k] = role
			r.land_bone[k] = r.bones[role]
		}
	}
	// The caps: on the axis below and at the top.
	for cap, ci in ([2]f32{levels[0], levels[len(levels) - 1]}) {
		center, _, role := trunk_at(pts, roles, np, cap)
		k := len(levels) * ANGLES + ci
		r.land[k] = center
		r.land_role[k] = role
		r.land_bone[k] = r.bones[role]
	}
	// Triangles: bands between rings, fans to the caps.
	r.triangles = make([dynamic][3]int, 0, 128)
	for li in 0 ..< len(levels) - 1 {
		for a in 0 ..< ANGLES {
			b := (a + 1) % ANGLES
			p0, p1 := li * ANGLES + a, li * ANGLES + b
			q0, q1 := (li + 1) * ANGLES + a, (li + 1) * ANGLES + b
			append(&r.triangles, [3]int{p0, p1, q1}, [3]int{p0, q1, q0})
		}
	}
	bottom, top := len(levels) * ANGLES, len(levels) * ANGLES + 1
	last := (len(levels) - 1) * ANGLES
	for a in 0 ..< ANGLES {
		b := (a + 1) % ANGLES
		append(&r.triangles, [3]int{bottom, b, a}, [3]int{top, last + a, last + b})
	}
	return r, true
}

// A pose's world transforms and what the surface is there.
@(private = "file")
Ego_Pose :: struct {
	world: []Transform,
	land:  [LANDS][3]f32,
	cap_a, cap_b: [Capsule][3]f32,
	// The trunk's middle (for the triangles' outward side).
	middle: [3]f32,
}

@(private = "file")
ego_pose :: proc(r: ^Ego_Rig, local: []Transform, pose: ^Ego_Pose) {
	for b, i in r.skeleton.bones {
		pose.world[i] = b.parent < 0 ? local[i] : model.transform_mul(pose.world[b.parent], local[i])
	}
	moved :: proc(r: ^Ego_Rig, pose: ^Ego_Pose, bone: int, p: [3]f32) -> [3]f32 {
		return model.transform_point(pose.world[bone], model.transform_point(r.rest_inv[bone], p))
	}
	for k in 0 ..< LANDS {
		pose.land[k] = moved(r, pose, r.land_bone[k], r.land[k])
	}
	pose.middle = {}
	for k in 0 ..< LANDS {
		pose.middle += pose.land[k] / LANDS
	}
	for c in Capsule {
		roles := CAPSULE_ROLES[c]
		pose.cap_a[c] = pose.world[r.bones[roles[0]]].translation
		if c == .Hand_L || c == .Hand_R || c == .Head {
			pose.cap_b[c] = moved(r, pose, r.bones[roles[0]], r.tip[c])
		} else {
			pose.cap_b[c] = pose.world[r.bones[roles[1]]].translation
		}
	}
}

// The closest point of triangle abc to p, as barycentric weights.
@(private = "file")
closest_on_triangle :: proc(p, a, b, c: [3]f32) -> [3]f32 {
	ab, ac, ap := b - a, c - a, p - a
	d1, d2 := linalg.dot(ab, ap), linalg.dot(ac, ap)
	if d1 <= 0 && d2 <= 0 {
		return {1, 0, 0}
	}
	bp := p - b
	d3, d4 := linalg.dot(ab, bp), linalg.dot(ac, bp)
	if d3 >= 0 && d4 <= d3 {
		return {0, 1, 0}
	}
	vc := d1 * d4 - d3 * d2
	if vc <= 0 && d1 >= 0 && d3 <= 0 {
		v := d1 / (d1 - d3)
		return {1 - v, v, 0}
	}
	cp := p - c
	d5, d6 := linalg.dot(ab, cp), linalg.dot(ac, cp)
	if d6 >= 0 && d5 <= d6 {
		return {0, 0, 1}
	}
	vb := d5 * d2 - d1 * d6
	if vb <= 0 && d2 >= 0 && d6 <= 0 {
		w := d2 / (d2 - d6)
		return {1 - w, 0, w}
	}
	va := d3 * d6 - d5 * d4
	if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 {
		w := (d4 - d3) / ((d4 - d3) + (d5 - d6))
		return {0, 1 - w, w}
	}
	denom := 1 / (va + vb + vc)
	v, w := vb * denom, vc * denom
	return {1 - v - w, v, w}
}

// One reference: where a joint is relative to one surface element.
@(private = "file")
Ego_Ref :: struct {
	// A trunk triangle (>= 0), else a capsule.
	triangle: int,
	capsule:  Capsule,
	// The reference point: barycentric weights, or the capsule's axial
	// fraction and outward direction (world, at the source).
	bary:     [3]f32,
	t:        f32,
	dir:      [3]f32,
	axis:     [3]f32,
	lambda:   f32,
	// The displacement normalised by the kinematic path, and the path's
	// roles and coefficients (|cos alpha_i|).
	v_hat:    [3]f32,
	path:     [12]Role,
	coef:     [12]f32,
	steps:    int,
	// Whether the element is on the other arm (left out at initialisation).
	other_arm: bool,
}

// The roles from a to b along the role tree, present on both rigs.
@(private = "file")
role_path :: proc(a, b: Role, both: [Role]bool) -> (path: [12]Role, n: int) {
	up :: proc(r: Role) -> (chain: [12]Role, n: int) {
		x := r
		for {
			chain[n] = x
			n += 1
			if x == .Hips || n == 12 {
				return
			}
			x = ROLE_PARENT[x]
		}
	}
	ca, na := up(a)
	cb, nb := up(b)
	// Lowest common ancestor.
	ia, ib := na - 1, nb - 1
	for ia > 0 && ib > 0 && ca[ia - 1] == cb[ib - 1] {
		ia -= 1
		ib -= 1
	}
	for i in 0 ..= ia {
		if both[ca[i]] && n < 12 {
			path[n] = ca[i]
			n += 1
		}
	}
	for i := ib - 1; i >= 0; i -= 1 {
		if both[cb[i]] && n < 12 {
			path[n] = cb[i]
			n += 1
		}
	}
	return
}

// The joint's references on a source pose.
@(private = "file")
ego_refs :: proc(r: ^Ego_Rig, pose: ^Ego_Pose, joint: Role, side: int, options: Egocentric_Options, both: [Role]bool, out: ^[dynamic]Ego_Ref) {
	clear(out)
	p := pose.world[r.bones[joint]].translation
	near := options.near * r.height
	add :: proc(r: ^Ego_Rig, pose: ^Ego_Pose, ref: ^Ego_Ref, x, n, p: [3]f32, parent, joint: Role, near, facing: f32, both: [Role]bool, out: ^[dynamic]Ego_Ref) {
		v := p - x
		l := linalg.length(v)
		lp := l <= near ? 1 / near : 1 / l
		cos_a: f32 = l > 1e-9 ? linalg.dot(n, v / l) : 1
		lo := cos_a <= facing ? facing : cos_a
		ref.lambda = lp * lo
		ref.path, ref.steps = role_path(parent, joint, both)
		tau: f32
		for i in 1 ..< ref.steps {
			s := pose.world[r.bones[ref.path[i]]].translation - pose.world[r.bones[ref.path[i - 1]]].translation
			ls := linalg.length(s)
			c: f32 = l > 1e-9 && ls > 1e-9 ? abs(linalg.dot(v / l, s / ls)) : 0
			ref.coef[i] = c
			tau += ls * c
		}
		ref.v_hat = tau > 1e-9 ? v / tau : {}
		append(out, ref^)
	}
	for tri, ti in r.triangles {
		a, b, c := pose.land[tri[0]], pose.land[tri[1]], pose.land[tri[2]]
		bary := closest_on_triangle(p, a, b, c)
		x := a * bary[0] + b * bary[1] + c * bary[2]
		n := linalg.normalize0(linalg.cross(b - a, c - a))
		if linalg.dot(n, (a + b + c) / 3 - pose.middle) < 0 {
			n = -n
		}
		owner := tri[0]
		if bary[1] > bary[0] && bary[1] >= bary[2] {
			owner = tri[1]
		} else if bary[2] > bary[0] && bary[2] > bary[1] {
			owner = tri[2]
		}
		ref := Ego_Ref{triangle = ti, bary = bary}
		add(r, pose, &ref, x, n, p, r.land_role[owner], joint, near, options.facing, both, out)
	}
	for c in Capsule {
		mine := side == 0 ? (c == .Upper_Arm_L || c == .Forearm_L || c == .Hand_L) : (c == .Upper_Arm_R || c == .Forearm_R || c == .Hand_R)
		if mine {
			continue
		}
		a, b := pose.cap_a[c], pose.cap_b[c]
		ab := b - a
		t := clamp(linalg.dot(p - a, ab) / max(linalg.dot(ab, ab), 1e-12), 0, 1)
		axis_point := a + t * ab
		dir := linalg.normalize0(p - axis_point)
		if dir == {} {
			dir = linalg.normalize0(linalg.cross(ab, [3]f32{0, 0, 1}))
		}
		x := axis_point + dir * r.radius[c]
		ref := Ego_Ref{triangle = -1, capsule = c, t = t, dir = dir, axis = linalg.normalize0(ab), other_arm = c <= .Hand_R}
		add(r, pose, &ref, x, dir, p, CAPSULE_ROLES[c][0], joint, near, options.facing, both, out)
	}
}

// The smallest rotation taking a to b (unit vectors).
@(private = "file")
between :: proc(a, b: [3]f32) -> quaternion128 {
	c := linalg.dot(a, b)
	if c < -0.9999 {
		axis := linalg.normalize0(linalg.cross(a, [3]f32{1, 0, 0}))
		if axis == {} {
			axis = linalg.normalize0(linalg.cross(a, [3]f32{0, 1, 0}))
		}
		return linalg.quaternion_angle_axis_f32(math.PI, axis)
	}
	v := linalg.cross(a, b)
	q := quaternion(w = 1 + c, x = v.x, y = v.y, z = v.z)
	return linalg.normalize(q)
}

// The joint's position on the target pose from its references (equation 2,
// the displacements denormalised by the target's paths); without the other
// arm's elements when init. Also the largest importance.
@(private = "file")
ego_target :: proc(r: ^Ego_Rig, pose: ^Ego_Pose, refs: []Ego_Ref, init: bool) -> (p: [3]f32, top: f32) {
	sum: f32
	for &ref in refs {
		if init && ref.other_arm {
			continue
		}
		x: [3]f32
		if ref.triangle >= 0 {
			tri := r.triangles[ref.triangle]
			x = pose.land[tri[0]] * ref.bary[0] + pose.land[tri[1]] * ref.bary[1] + pose.land[tri[2]] * ref.bary[2]
		} else {
			a, b := pose.cap_a[ref.capsule], pose.cap_b[ref.capsule]
			turn := between(ref.axis, linalg.normalize0(b - a))
			x = a + ref.t * (b - a) + linalg.quaternion_mul_vector3(turn, ref.dir) * r.radius[ref.capsule]
		}
		tau: f32
		for i in 1 ..< ref.steps {
			s := pose.world[r.bones[ref.path[i]]].translation - pose.world[r.bones[ref.path[i - 1]]].translation
			tau += linalg.length(s) * ref.coef[i]
		}
		p += ref.lambda * (x + tau * ref.v_hat)
		sum += ref.lambda
		top = max(top, ref.lambda)
	}
	if sum > 0 {
		p /= sum
	}
	return
}

// Turns bone so the direction from its joint to child's joint becomes dir
// (world), the smallest turn, in local and world.
@(private = "file")
aim :: proc(r: ^Ego_Rig, local: []Transform, pose: ^Ego_Pose, bone, child: int, dir: [3]f32) {
	cur := linalg.normalize0(pose.world[child].translation - pose.world[bone].translation)
	if cur == {} || dir == {} {
		return
	}
	turn := between(cur, linalg.normalize0(dir))
	world_rot := turn * pose.world[bone].rotation
	parent := r.skeleton.bones[bone].parent
	parent_rot: quaternion128 = parent >= 0 ? pose.world[parent].rotation : 1
	local[bone].rotation = linalg.normalize(conj(parent_rot) * world_rot)
	ego_pose(r, local, pose)
}

// Brings one arm's elbow and wrist towards their goals: the standard IK
// (wrist first) and reversed (elbow first) solutions slerped by gamma
// (appendix C). The hand keeps its world rotation.
@(private = "file")
arm_ik :: proc(r: ^Ego_Rig, local: []Transform, pose: ^Ego_Pose, side: int, elbow_goal, wrist_goal: [3]f32, gamma: f32) {
	U := r.bones[side == 0 ? Role.Upper_Arm_L : Role.Upper_Arm_R]
	F := r.bones[side == 0 ? Role.Forearm_L : Role.Forearm_R]
	H := r.bones[side == 0 ? Role.Hand_L : Role.Hand_R]
	hand_rot := pose.world[H].rotation
	S := pose.world[U].translation
	E0 := pose.world[F].translation
	W0 := pose.world[H].translation
	a, b := linalg.length(E0 - S), linalg.length(W0 - E0)
	if a < 1e-6 || b < 1e-6 {
		return
	}
	// Standard: the wrist on its goal, the elbow towards its own.
	span := wrist_goal - S
	d := clamp(linalg.length(span), abs(a - b) + 1e-4, a + b - 1e-4)
	axis := linalg.normalize0(span)
	if axis == {} {
		return
	}
	along := (a * a - b * b + d * d) / (2 * d)
	h := math.sqrt(max(a * a - along * along, 0))
	// The elbow's plane: towards its goal, leaning on the plane it came in
	// with so a goal near the shoulder-wrist line does not flip it.
	pole := elbow_goal - S
	pole -= axis * linalg.dot(pole, axis)
	came := (E0 - S) - axis * linalg.dot(E0 - S, axis)
	pole = linalg.normalize0(pole + linalg.normalize0(came) * (0.25 * a))
	if pole == {} {
		pole = linalg.normalize0(came)
	}
	E_std := S + along * axis + h * pole
	W_std := S + d * axis
	// Reversed: the elbow towards its goal, the wrist as near its own.
	E_rev := S + a * linalg.normalize0(elbow_goal - S)
	W_rev := E_rev + b * linalg.normalize0(wrist_goal - E_rev)
	upper := slerp_dir(linalg.normalize0(E_std - S), linalg.normalize0(E_rev - S), gamma)
	fore := slerp_dir(linalg.normalize0(W_std - E_std), linalg.normalize0(W_rev - E_rev), gamma)
	aim(r, local, pose, U, F, upper)
	aim(r, local, pose, F, H, fore)
	parent := r.skeleton.bones[H].parent
	parent_rot: quaternion128 = parent >= 0 ? pose.world[parent].rotation : 1
	local[H].rotation = linalg.normalize(conj(parent_rot) * hand_rot)
	ego_pose(r, local, pose)
}

@(private = "file")
slerp_dir :: proc(a, b: [3]f32, t: f32) -> [3]f32 {
	if a == {} {
		return b
	}
	if b == {} {
		return a
	}
	turn := between(a, b)
	q := linalg.quaternion_slerp(quaternion128(1), turn, t)
	return linalg.quaternion_mul_vector3(q, a)
}

// Step 1c as the pipeline runs it.
egocentric_pass :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	report.egocentric = retarget_egocentric(job^, clip)
}

// Moves clip's arms (local poses on job.target) so each elbow and wrist
// keeps its relation to the body surface the source's has.
retarget_egocentric :: proc(job: Retarget_Job, clip: ^Clip) -> (report: Egocentric_Report) {
	options := job.options.egocentric
	nt, ns := len(job.target.bones), len(job.source.bones)
	src_clip := job.source_clip
	if nt == 0 || ns == 0 || clip.bone_count != nt || src_clip.bone_count != ns || src_clip.frames != clip.frames {
		report.skipped = "no clip"
		return
	}
	context.allocator = context.temp_allocator
	target, t_ok := ego_rig_make(job.target, job.target_meshes, job.target_mapping, job.target_profile, nil, 1)
	if !t_ok {
		report.skipped = "the target lacks a role the body surface needs"
		return
	}
	src_like: ^Ego_Rig
	has_source_mesh := false
	for m in job.source_meshes {
		has_source_mesh ||= len(m.joints) == len(m.positions) && len(m.positions) > 0
	}
	if !has_source_mesh {
		src_like = &target
	}
	source, s_ok := ego_rig_make(job.source, job.source_meshes, job.source_mapping, job.source_profile, src_like, job.source_profile.height / max(job.target_profile.height, 1e-6))
	if !s_ok {
		report.skipped = "the source lacks a role the body surface needs"
		return
	}
	both: [Role]bool
	// The source's body frame onto the target's: the displacements and
	// capsule directions are written in the source's model space.
	to_target: matrix[3, 3]f32
	{
		s, t := job.source_profile, job.target_profile
		sm := matrix[3, 3]f32{s.forward.x, s.left.x, s.up.x, s.forward.y, s.left.y, s.up.y, s.forward.z, s.left.z, s.up.z}
		tm := matrix[3, 3]f32{t.forward.x, t.left.x, t.up.x, t.forward.y, t.left.y, t.up.y, t.forward.z, t.left.z, t.up.z}
		to_target = tm * linalg.transpose(sm)
	}
	for role in Role {
		both[role] = target.bones[role] >= 0 && source.bones[role] >= 0
	}
	s_pose := Ego_Pose{world = make([]Transform, ns)}
	t_pose := Ego_Pose{world = make([]Transform, nt)}
	s_local := make([]Transform, ns)
	t_local := make([]Transform, nt)
	refs: [2][2][dynamic]Ego_Ref // [side][elbow, wrist]
	for &s in refs {
		for &j in s {
			j = make([dynamic]Ego_Ref, 0, 160)
		}
	}
	joints := [2][2]Role{{.Forearm_L, .Hand_L}, {.Forearm_R, .Hand_R}}
	for f in 0 ..< clip.frames {
		for i in 0 ..< ns {
			k := f * ns + i
			s_local[i] = {src_clip.translations[k], src_clip.rotations[k], src_clip.scales[k]}
		}
		for i in 0 ..< nt {
			k := f * nt + i
			t_local[i] = {clip.translations[k], clip.rotations[k], clip.scales[k]}
		}
		ego_pose(&source, s_local, &s_pose)
		ego_pose(&target, t_local, &t_pose)
		for side in 0 ..< 2 {
			for j in 0 ..< 2 {
				ego_refs(&source, &s_pose, joints[side][j], side, options, both, &refs[side][j])
				for &ref in refs[side][j] {
					ref.v_hat = to_target * ref.v_hat
					ref.dir = to_target * ref.dir
					ref.axis = to_target * ref.axis
				}
			}
		}
		before := [2][3]f32{t_pose.world[target.bones[.Hand_L]].translation, t_pose.world[target.bones[.Hand_R]].translation}
		// Initialisation without the arms' relations to each other, then
		// the limb loop attracting the joints in proportion to w.
		iterations := max(options.iterations, 1)
		for it in 0 ..= iterations {
			init := it == 0
			w: f32 = init ? 1 : f32(it) / f32(iterations)
			for side in 0 ..< 2 {
				elbow, top_mid := ego_target(&target, &t_pose, refs[side][0][:], init)
				wrist, top_end := ego_target(&target, &t_pose, refs[side][1][:], init)
				cur_e := t_pose.world[target.bones[joints[side][0]]].translation
				cur_w := t_pose.world[target.bones[joints[side][1]]].translation
				gamma := top_mid + top_end > 0 ? top_mid / (top_mid + top_end) : 0
				arm_ik(&target, t_local, &t_pose, side, cur_e + w * (elbow - cur_e), cur_w + w * (wrist - cur_w), gamma)
			}
		}
		moved: f32
		for side in 0 ..< 2 {
			moved = max(moved, linalg.length(t_pose.world[target.bones[joints[side][1]]].translation - before[side]))
		}
		if moved > 1e-4 * target.height {
			report.frames += 1
		}
		report.moved = max(report.moved, moved / max(target.height, 1e-6))
		for i in 0 ..< nt {
			clip.rotations[f * nt + i] = t_local[i].rotation
		}
	}
	return
}
