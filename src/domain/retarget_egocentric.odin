package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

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
// importance (appendix C), the swivel bounded by the flexion (6.2).
//
// Algorithm 1: an initialisation without the arms' relations to each other,
// each component projected out of the legs' half-spaces (6.1); then rounds
// of the limb loop, which attracts the joints in proportion to w, maps the
// egocentric planes between each arm segment and the other limbs' segments
// (5.3), relaxes them (appendix B), activates them in proportion to w (fig.
// 14) and brings the segment inside them (6.3: the shoulder turns the elbow
// onto the plane, bounded by the segment's angle to it, then IK takes the
// wrist onto it); each round ends with body folding (6.4, algorithm 2: a
// pitch of the hips towards the arms' targets on the legs, bounded by the
// thighs' flexion so a standing pose never folds, the head and feet kept).
//
// Not ported: the legs' own adaptation and the ground normalisation (steps
// 1-2 place the root and feet; the legs are references and plane owners
// here), and the extremities' orientation (6.5: the hands keep their world
// rotation). The trunk mesh is built from rays at rest (rings round the
// spine) instead of hand-picked points, and the head is a capsule.

Egocentric_Options :: struct {
	// Iterations of the limb loop (maxLCount) and of the main loop.
	iterations: int,
	rounds:     int,
	// Below this distance (a fraction of the height) a reference point's
	// proximity stops growing (appendix A's epsilon).
	near:       f32,
	// The least orthogonality weight (cos alpha floor, appendix A).
	facing:     f32,
	// How far an inactive plane starts back from the relaxed one, in the
	// segment's radii (fig. 14's mu).
	mu:         f32,
	// The offsets as step 5's rate-limited envelopes (the paper is
	// history independent; this keeps its frames from jumping).
	envelope:   bool,
}

DEFAULT_EGOCENTRIC :: Egocentric_Options {
	iterations = 10,
	rounds     = 2,
	near       = 0.006,
	facing     = 0.1,
	mu         = 2,
	envelope   = true,
}

Egocentric_Report :: struct {
	// Why it did not run ("" when it did), frames whose arms it moved, the
	// farthest it moved a wrist (a fraction of the height), and the main
	// loop rounds that folded the body.
	skipped: string,
	frames:  int,
	moved:   f32,
	folded:  int,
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
	// Metres per unit, and the body's axes at rest.
	unit:     f32,
	left, up, forward: [3]f32,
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
	r.unit = skeleton.unit_meters > 0 ? skeleton.unit_meters : 1
	r.left, r.up, r.forward = profile.left, profile.up, profile.forward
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
// the displacements denormalised by the target's paths). When init, without
// the other arm's elements, each component projected out of fences (the
// legs' half-spaces, section 6.1). Also the largest importance.
@(private = "file")
ego_target :: proc(r: ^Ego_Rig, pose: ^Ego_Pose, refs: []Ego_Ref, init: bool, fences: []Fence = nil) -> (p: [3]f32, top: f32) {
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
		q := x + tau * ref.v_hat
		if init {
			for fc in fences {
				if gap := fc.c - linalg.dot(fc.n, q); gap > 0 {
					q += gap * fc.n
				}
			}
		}
		p += ref.lambda * q
		sum += ref.lambda
		top = max(top, ref.lambda)
	}
	if sum > 0 {
		p /= sum
	}
	return
}

// An egocentric plane at the source (section 5.3) of arm segment i against
// segment j of another limb: the closest points' axial fraction on j, the
// way from j's closest point to i's, and both axes (in the target's frame).
@(private = "file")
Ego_Plane :: struct {
	i, j:           Capsule,
	tj:             f32,
	normal:         [3]f32,
	axis_i, axis_j: [3]f32,
}

// A half-space on the target: a segment's axis keeps dot(n, x) >= c.
@(private = "file")
Fence :: struct {
	n: [3]f32,
	c: f32,
}

// Each arm's segments, and the other limbs' segments each has a plane
// against (appendix D: six per segment).
@(private = "file")
ARM_SEGMENTS :: [2][2]Capsule{{.Upper_Arm_L, .Forearm_L}, {.Upper_Arm_R, .Forearm_R}}
@(private = "file")
PLANE_OWNERS :: [2][6]Capsule{{.Upper_Arm_R, .Forearm_R, .Thigh_L, .Calf_L, .Thigh_R, .Calf_R}, {.Upper_Arm_L, .Forearm_L, .Thigh_L, .Calf_L, .Thigh_R, .Calf_R}}

// The closest points of segments p1q1 and p2q2, as fractions along each
// (Ericson, Real-Time Collision Detection 5.1.9).
@(private = "file")
segments_closest :: proc(p1, q1, p2, q2: [3]f32) -> (s, t: f32) {
	d1, d2, r := q1 - p1, q2 - p2, p1 - p2
	a, e, f := linalg.dot(d1, d1), linalg.dot(d2, d2), linalg.dot(d2, r)
	if a <= 1e-12 && e <= 1e-12 {
		return 0, 0
	}
	if a <= 1e-12 {
		return 0, clamp(f / e, 0, 1)
	}
	c := linalg.dot(d1, r)
	if e <= 1e-12 {
		return clamp(-c / a, 0, 1), 0
	}
	b := linalg.dot(d1, d2)
	denom := a * e - b * b
	s = denom > 1e-12 ? clamp((b * f - c * e) / denom, 0, 1) : 0
	t = (b * s + f) / e
	if t < 0 {
		t = 0
		s = clamp(-c / a, 0, 1)
	} else if t > 1 {
		t = 1
		s = clamp((b - c) / a, 0, 1)
	}
	return
}

// One arm's egocentric planes on a source pose.
@(private = "file")
ego_planes :: proc(pose: ^Ego_Pose, side: int, to_target: matrix[3, 3]f32, out: ^[2][6]Ego_Plane) {
	segments, owners := ARM_SEGMENTS, PLANE_OWNERS
	for i, k in segments[side] {
		for j, m in owners[side] {
			ai, bi := pose.cap_a[i], pose.cap_b[i]
			aj, bj := pose.cap_a[j], pose.cap_b[j]
			s, t := segments_closest(ai, bi, aj, bj)
			n := linalg.normalize0((ai + s * (bi - ai)) - (aj + t * (bj - aj)))
			if n == {} {
				n = linalg.normalize0(linalg.cross(bi - ai, bj - aj))
			}
			out[k][m] = {i, j, t, to_target * n, to_target * linalg.normalize0(bi - ai), to_target * linalg.normalize0(bj - aj)}
		}
	}
}

// A plane mapped onto the target (its closest point in j's cylinder
// coordinates), relaxed against its twin projected onto j (appendix B) and
// activated in proportion to w (fig. 14), deflated to a fence on i's axis.
@(private = "file")
plane_fence :: proc(r: ^Ego_Rig, pose: ^Ego_Pose, pl: Ego_Plane, w, mu: f32) -> (fence: Fence, ok: bool) {
	if pl.normal == {} {
		return
	}
	ai, bi := pose.cap_a[pl.i], pose.cap_b[pl.i]
	aj, bj := pose.cap_a[pl.j], pose.cap_b[pl.j]
	ri, rj := r.radius[pl.i], r.radius[pl.j]
	// ep'(i|j): j's tangent plane at the mapped closest point.
	n1 := linalg.quaternion_mul_vector3(between(pl.axis_j, linalg.normalize0(bj - aj)), pl.normal)
	p1 := aj + pl.tj * (bj - aj) + n1 * rj
	// ep+(i|j): ep'(j|i), i's plane facing j, turned round onto j's surface.
	n2 := linalg.quaternion_mul_vector3(between(pl.axis_i, linalg.normalize0(bi - ai)), pl.normal)
	p2 := (linalg.dot(n2, aj) >= linalg.dot(n2, bj) ? aj : bj) + n2 * rj
	// Signed distances of i (deflated) to each, weighted by the S curve
	// k = 1 / (1 + 2^-d), d in cm.
	d1 := min(linalg.dot(n1, ai), linalg.dot(n1, bi)) - linalg.dot(n1, p1) - ri
	d2 := min(linalg.dot(n2, ai), linalg.dot(n2, bi)) - linalg.dot(n2, p2) - ri
	k :: proc(d, unit: f32) -> f32 {
		return 1 / (1 + math.pow(f32(2), clamp(-d * unit * 100, -60, 60)))
	}
	k1, k2 := k(d1, r.unit), k(d2, r.unit)
	sigma := k1 / max(k1 + k2, 1e-12)
	n := linalg.normalize0(sigma * n1 + (1 - sigma) * n2)
	if n == {} {
		return
	}
	p := sigma * p1 + (1 - sigma) * p2
	return {n, linalg.dot(n, p) - (1 - w) * mu * ri + ri}, true
}

// Sets bone's world rotation, its children following.
@(private = "file")
keep_world :: proc(r: ^Ego_Rig, local: []Transform, pose: ^Ego_Pose, bone: int, rot: quaternion128) {
	parent := r.skeleton.bones[bone].parent
	parent_rot: quaternion128 = parent >= 0 ? pose.world[parent].rotation : 1
	local[bone].rotation = linalg.normalize(conj(parent_rot) * rot)
	ego_pose(r, local, pose)
}

// Brings arm segment k (0 upper, 1 lower) of side inside a fence (section
// 6.3): the shoulder turns the elbow onto the plane, by no more than the
// segment's angle to it; for the lower segment IK then takes the wrist to
// the plane's nearest point.
@(private = "file")
fence_enforce :: proc(r: ^Ego_Rig, local: []Transform, pose: ^Ego_Pose, side, k: int, fc: Fence) {
	U := r.bones[side == 0 ? Role.Upper_Arm_L : Role.Upper_Arm_R]
	F := r.bones[side == 0 ? Role.Forearm_L : Role.Forearm_R]
	H := r.bones[side == 0 ? Role.Hand_L : Role.Hand_R]
	S := pose.world[U].translation
	E := pose.world[F].translation
	if linalg.dot(fc.n, E) < fc.c {
		a := linalg.length(E - S)
		if a < 1e-6 {
			return
		}
		dir := (E - S) / a
		h := fc.c - linalg.dot(fc.n, S)
		want := fc.n
		if h < a {
			u := linalg.normalize0((E - S) - fc.n * linalg.dot(fc.n, E - S))
			if u == {} {
				u = linalg.normalize0(linalg.cross(fc.n, r.left))
			}
			want = linalg.normalize0(h * fc.n + math.sqrt(max(a * a - h * h, 0)) * u)
		}
		angle := math.acos(clamp(linalg.dot(dir, want), -1, 1))
		bound := math.acos(clamp(abs(linalg.dot(dir, fc.n)), 0, 1))
		if angle > 1e-6 {
			hand_rot := pose.world[H].rotation
			aim(r, local, pose, U, F, slerp_dir(dir, want, min(bound / angle, 1)))
			keep_world(r, local, pose, H, hand_rot)
		}
	}
	if k == 1 {
		W := pose.world[H].translation
		if gap := fc.c - linalg.dot(fc.n, W); gap > 0 {
			limb_ik(r, local, pose, U, F, H, pose.world[F].translation, W + gap * fc.n, 0)
		}
	}
}

@(private = "file")
LEG_CAPSULES :: bit_set[Capsule]{.Thigh_L, .Calf_L, .Thigh_R, .Calf_R}

// Body folding (section 6.4, algorithm 2): the hips pitched by the
// importance-weighted turn taking each arm joint, seen from the root,
// towards where its reference on each leg segment puts it; bounded by the
// thighs' common flexion (none standing), the head and feet kept where they
// were. Whether it folded.
@(private = "file")
ego_fold :: proc(r: ^Ego_Rig, local: []Transform, pose: ^Ego_Pose, refs: ^[2][2][dynamic]Ego_Ref, joints: [2][2]Role) -> bool {
	hips := r.bones[.Hips]
	root := pose.world[hips].translation
	frame := pose.world[hips].rotation * conj(r.rest[hips].rotation)
	left := linalg.normalize0(linalg.quaternion_mul_vector3(frame, r.left))
	up := linalg.normalize0(linalg.quaternion_mul_vector3(frame, r.up))
	forward := linalg.normalize0(linalg.quaternion_mul_vector3(frame, r.forward))
	flat :: proc(v, left: [3]f32) -> [3]f32 {
		return v - left * linalg.dot(left, v)
	}
	theta, sum: f32
	for side in 0 ..< 2 {
		for j in 0 ..< 2 {
			pj := flat(pose.world[r.bones[joints[side][j]]].translation - root, left)
			for &ref in refs[side][j] {
				if ref.triangle >= 0 || ref.capsule not_in LEG_CAPSULES {
					continue
				}
				one := [1]Ego_Ref{ref}
				pi, _ := ego_target(r, pose, one[:], false)
				pi = flat(pi - root, left)
				if linalg.length2(pi) < 1e-12 || linalg.length2(pj) < 1e-12 {
					continue
				}
				theta += ref.lambda * math.atan2(linalg.dot(left, linalg.cross(pj, pi)), linalg.dot(pj, pi))
				sum += ref.lambda
			}
		}
	}
	if sum <= 0 {
		return false
	}
	theta /= sum
	bound := f32(math.F32_MAX)
	for leg in ([2][3]Role{{.Thigh_L, .Calf_L, .Foot_L}, {.Thigh_R, .Calf_R, .Foot_R}}) {
		d := flat(pose.world[r.bones[leg[1]]].translation - pose.world[r.bones[leg[0]]].translation, left)
		bound = min(bound, math.atan2(linalg.dot(d, forward), -linalg.dot(d, up)))
	}
	theta = clamp(theta, -max(bound, 0), max(bound, 0))
	if abs(theta) < 1e-5 {
		return false
	}
	head := r.bones[.Head]
	head_rot := pose.world[head].rotation
	feet: [2]Transform
	for side in 0 ..< 2 {
		feet[side] = pose.world[r.bones[side == 0 ? Role.Foot_L : Role.Foot_R]]
	}
	keep_world(r, local, pose, hips, linalg.quaternion_angle_axis_f32(theta, left) * pose.world[hips].rotation)
	keep_world(r, local, pose, head, head_rot)
	for side in 0 ..< 2 {
		T := r.bones[side == 0 ? Role.Thigh_L : Role.Thigh_R]
		C := r.bones[side == 0 ? Role.Calf_L : Role.Calf_R]
		Fo := r.bones[side == 0 ? Role.Foot_L : Role.Foot_R]
		limb_ik(r, local, pose, T, C, Fo, pose.world[C].translation, feet[side].translation, 0)
		keep_world(r, local, pose, Fo, feet[side].rotation)
	}
	return true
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

// Brings a limb's mid and end joints (bones U, F, H) towards their goals:
// the standard IK (end first, the swivel towards the mid goal bounded by the
// flexion, section 6.2) and the reversed one (mid first) slerped by gamma
// (appendix C). H keeps its world rotation.
@(private = "file")
limb_ik :: proc(r: ^Ego_Rig, local: []Transform, pose: ^Ego_Pose, U, F, H: int, elbow_goal, wrist_goal: [3]f32, gamma: f32) {
	hand_rot := pose.world[H].rotation
	S := pose.world[U].translation
	E0 := pose.world[F].translation
	W0 := pose.world[H].translation
	a, b := linalg.length(E0 - S), linalg.length(W0 - E0)
	if a < 1e-6 || b < 1e-6 {
		return
	}
	// Standard: the end on its goal, the mid joint swivelled towards its own.
	span := wrist_goal - S
	d := clamp(linalg.length(span), abs(a - b) + 1e-4, a + b - 1e-4)
	axis := linalg.normalize0(span)
	if axis == {} {
		return
	}
	along := (a * a - b * b + d * d) / (2 * d)
	h := math.sqrt(max(a * a - along * along, 0))
	came := linalg.normalize0((E0 - S) - axis * linalg.dot(E0 - S, axis))
	goal := linalg.normalize0((elbow_goal - S) - axis * linalg.dot(elbow_goal - S, axis))
	pole := came
	if came == {} {
		pole = goal
	} else if goal != {} {
		flexion := math.PI - math.acos(clamp((a * a + b * b - d * d) / (2 * a * b), -1, 1))
		swivel := math.atan2(linalg.dot(axis, linalg.cross(came, goal)), linalg.dot(came, goal))
		swivel = clamp(swivel, -flexion, flexion)
		pole = linalg.quaternion_mul_vector3(linalg.quaternion_angle_axis_f32(swivel, axis), came)
	}
	if pole == {} {
		pole = linalg.normalize0(linalg.cross(axis, r.left))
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
	keep_world(r, local, pose, H, hand_rot)
}

@(private = "file")
arm_ik :: proc(r: ^Ego_Rig, local: []Transform, pose: ^Ego_Pose, side: int, elbow_goal, wrist_goal: [3]f32, gamma: f32) {
	U := r.bones[side == 0 ? Role.Upper_Arm_L : Role.Upper_Arm_R]
	F := r.bones[side == 0 ? Role.Forearm_L : Role.Forearm_R]
	H := r.bones[side == 0 ? Role.Hand_L : Role.Hand_R]
	limb_ik(r, local, pose, U, F, H, elbow_goal, wrist_goal, gamma)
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
	planes: [2][2][6]Ego_Plane
	input: []quaternion128
	if options.envelope {
		input = make([]quaternion128, clip.frames * nt)
		copy(input, clip.rotations[:clip.frames * nt])
	}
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
		for side in 0 ..< 2 {
			ego_planes(&s_pose, side, to_target, &planes[side])
		}
		// Initialisation: without the arms' relations to each other, each
		// component kept out of the legs' half-spaces.
		for side in 0 ..< 2 {
			elbow_fences, wrist_fences: [8]Fence
			ne, nw: int
			for k in 0 ..< 2 {
				for m in 2 ..< 6 {
					if fc, ok := plane_fence(&target, &t_pose, planes[side][k][m], 1, options.mu); ok {
						elbow_fences[ne] = fc
						ne += 1
						if k == 1 {
							wrist_fences[nw] = fc
							nw += 1
						}
					}
				}
			}
			elbow, top_mid := ego_target(&target, &t_pose, refs[side][0][:], true, elbow_fences[:ne])
			wrist, top_end := ego_target(&target, &t_pose, refs[side][1][:], true, wrist_fences[:nw])
			gamma := top_mid + top_end > 0 ? top_mid / (top_mid + top_end) : 0
			arm_ik(&target, t_local, &t_pose, side, elbow, wrist, gamma)
		}
		// The main loop: the limb loop attracting the joints in proportion
		// to w and keeping each segment inside its activated planes, then
		// body folding.
		iterations := max(options.iterations, 1)
		for _ in 0 ..< max(options.rounds, 1) {
			for l in 1 ..= iterations {
				w := f32(l) / f32(iterations)
				for side in 0 ..< 2 {
					elbow, top_mid := ego_target(&target, &t_pose, refs[side][0][:], false)
					wrist, top_end := ego_target(&target, &t_pose, refs[side][1][:], false)
					cur_e := t_pose.world[target.bones[joints[side][0]]].translation
					cur_w := t_pose.world[target.bones[joints[side][1]]].translation
					gamma := top_mid + top_end > 0 ? top_mid / (top_mid + top_end) : 0
					arm_ik(&target, t_local, &t_pose, side, cur_e + w * (elbow - cur_e), cur_w + w * (wrist - cur_w), gamma)
					for k in 0 ..< 2 {
						for m in 0 ..< 6 {
							if fc, ok := plane_fence(&target, &t_pose, planes[side][k][m], w, options.mu); ok {
								fence_enforce(&target, t_local, &t_pose, side, k, fc)
							}
						}
					}
				}
			}
			if ego_fold(&target, t_local, &t_pose, &refs, joints) {
				report.folded += 1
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
	if options.envelope {
		ego_envelope(input, clip, plays_round(job.target, clip^))
	}
	return
}

// The least turn an offset counts as there (degrees), the most it may change
// a frame where its bone turns less, and the share kept back: step 5's.
@(private = "file")
EGO_ENVELOPE_LEAST :: 0.25
@(private = "file")
EGO_ENVELOPE_RATE :: f32(3)
@(private = "file")
EGO_ENVELOPE_SLACK :: f32(0.5)

// The egocentric offsets as step 5's rate-limited envelopes: each bone's
// turn off its input (a rotation vector) over each run of frames it is
// turned in is a magnitude along the run's mean axis, raised by
// envelope_cone to change no faster than the bone's own turn (or
// EGO_ENVELOPE_RATE, less the slack) so it ramps in and out instead of
// jumping, smoothed twice and put back over each frame's offset and under
// the cone; what is across the axis stays.
@(private = "file")
ego_envelope :: proc(input: []quaternion128, clip: ^Clip, loop: bool) {
	frames, n := clip.frames, clip.bone_count
	if frames < 3 {
		return
	}
	offset := make([][3]f32, frames)
	out := make([][3]f32, frames)
	rates := make([]f32, frames)
	req := make([]f32, frames)
	m := make([]f32, frames)
	tmp := make([]f32, frames)
	there :: proc(v: [3]f32) -> bool {
		return linalg.length(v) > EGO_ENVELOPE_LEAST * math.RAD_PER_DEG
	}
	for i in 0 ..< n {
		turned := false
		for f in 0 ..< frames {
			d := clip.rotations[f * n + i] * conj(input[f * n + i])
			if real(d) < 0 {
				d = -d
			}
			offset[f] = rotation_vector(d)
			turned ||= there(offset[f])
			prev := f > 0 ? f - 1 : frames - 1
			rates[f] = (max(rotation_degrees(input[f * n + i], input[prev * n + i]), EGO_ENVELOPE_RATE) - EGO_ENVELOPE_SLACK) * math.RAD_PER_DEG
		}
		if !turned {
			continue
		}
		slice.zero(out)
		start := 0
		if loop {
			for f in 0 ..< frames {
				if !there(offset[f]) {
					start = f
					break
				}
			}
		}
		for k := 0; k < frames; {
			if !there(offset[(start + k) % frames]) {
				k += 1
				continue
			}
			first := k
			sum: [3]f32
			for k < frames && there(offset[(start + k) % frames]) && (loop || start + k < frames) {
				sum += offset[(start + k) % frames]
				k += 1
			}
			if linalg.length2(sum) < 1e-12 {
				continue
			}
			axis := linalg.normalize(sum)
			slice.zero(req)
			for j in first ..< k {
				f := (start + j) % frames
				along := linalg.dot(offset[f], axis)
				req[f] = max(along, 0)
				out[f] += along < 0 ? offset[f] : offset[f] - axis * along
			}
			copy(m, req)
			envelope_cone(m, rates, loop)
			for _ in 0 ..< 2 {
				for f in 0 ..< frames {
					a, b := f - 1, f + 1
					if loop {
						a, b = (a + frames) % frames, b % frames
					} else {
						a, b = max(a, 0), min(b, frames - 1)
					}
					tmp[f] = max((m[a] + 2 * m[f] + m[b]) * 0.25, req[f])
				}
				copy(m, tmp)
				envelope_cone(m, rates, loop)
			}
			for f in 0 ..< frames {
				out[f] += axis * m[f]
			}
		}
		for f in 0 ..< frames {
			turn: quaternion128 = 1
			if angle := linalg.length(out[f]); angle > 1e-9 {
				turn = linalg.quaternion_angle_axis_f32(angle, out[f] / angle)
			}
			clip.rotations[f * n + i] = linalg.normalize(turn * input[f * n + i])
		}
	}
}
