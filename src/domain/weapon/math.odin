// The Weapon Importer's rules (a port of the user's weapon-importer library's
// engine-free core): reading a weapon's parts, type, grips and clips, fitting
// hands to it, and planning what a bake writes. Space is s&box model space:
// inches, Z up, +X forward. Quaternions follow System.Numerics, which the
// library uses: a * b applies b first.
package weapon

import "core:math"

Vec2 :: [2]f32
Vec3 :: [3]f32
Vec4 :: [4]f32
Quat :: quaternion128

QUAT_IDENTITY :: Quat(1)
UNIT_X :: Vec3{1, 0, 0}
UNIT_Y :: Vec3{0, 1, 0}
UNIT_Z :: Vec3{0, 0, 1}
F32_MAX :: f32(3.40282347e+38)

// A rigid transform: rotation, then translation.
XForm :: struct {
	pos: Vec3,
	rot: Quat,
}

XFORM_IDENTITY :: XForm{{0, 0, 0}, 1}

quat :: #force_inline proc "contextless" (x, y, z, w: f32) -> Quat {
	return quaternion(x = x, y = y, z = z, w = w)
}

dot :: #force_inline proc "contextless" (a, b: Vec3) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z
}

cross :: #force_inline proc "contextless" (a, b: Vec3) -> Vec3 {
	return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}
}

length_sq :: #force_inline proc "contextless" (v: Vec3) -> f32 {
	return dot(v, v)
}

length :: #force_inline proc "contextless" (v: Vec3) -> f32 {
	return math.sqrt(dot(v, v))
}

distance :: #force_inline proc "contextless" (a, b: Vec3) -> f32 {
	return length(a - b)
}

// v / |v|, NaN for a zero vector as System.Numerics gives.
normalize :: #force_inline proc "contextless" (v: Vec3) -> Vec3 {
	return v / length(v)
}

safe_normalize :: proc "contextless" (v, fallback: Vec3) -> Vec3 {
	l := length_sq(v)
	return l > 1e-12 ? v / math.sqrt(l) : fallback
}

vmin :: #force_inline proc "contextless" (a, b: Vec3) -> Vec3 {
	return {min(a.x, b.x), min(a.y, b.y), min(a.z, b.z)}
}

vmax :: #force_inline proc "contextless" (a, b: Vec3) -> Vec3 {
	return {max(a.x, b.x), max(a.y, b.y), max(a.z, b.z)}
}

vabs :: #force_inline proc "contextless" (v: Vec3) -> Vec3 {
	return {abs(v.x), abs(v.y), abs(v.z)}
}

lerp3 :: #force_inline proc "contextless" (a, b: Vec3, t: f32) -> Vec3 {
	return a + (b - a) * t
}

sign :: #force_inline proc "contextless" (x: f32) -> f32 {
	return x > 0 ? 1 : x < 0 ? -1 : 0
}

clamp01 :: #force_inline proc "contextless" (x: f32) -> f32 {
	return clamp(x, 0, 1)
}

is_finite :: #force_inline proc "contextless" (x: f32) -> bool {
	return !math.is_nan(x) && !math.is_inf(x)
}

finite3 :: proc "contextless" (v: Vec3) -> bool {
	return is_finite(v.x) && is_finite(v.y) && is_finite(v.z)
}

deg :: #force_inline proc "contextless" (radians: f32) -> f32 {
	return radians * 180 / math.PI
}

rad :: #force_inline proc "contextless" (degrees: f32) -> f32 {
	return degrees * math.PI / 180
}

// System.Numerics' Vector3.Transform(v, q).
rotate :: proc "contextless" (q: Quat, v: Vec3) -> Vec3 {
	x2 := q.x + q.x
	y2 := q.y + q.y
	z2 := q.z + q.z
	wx2 := q.w * x2
	wy2 := q.w * y2
	wz2 := q.w * z2
	xx2 := q.x * x2
	xy2 := q.x * y2
	xz2 := q.x * z2
	yy2 := q.y * y2
	yz2 := q.y * z2
	zz2 := q.z * z2
	return {
		v.x * (1 - yy2 - zz2) + v.y * (xy2 - wz2) + v.z * (xz2 + wy2),
		v.x * (xy2 + wz2) + v.y * (1 - xx2 - zz2) + v.z * (yz2 - wx2),
		v.x * (xz2 - wy2) + v.y * (yz2 + wx2) + v.z * (1 - xx2 - yy2),
	}
}

q_dot :: #force_inline proc "contextless" (a, b: Quat) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
}

q_length_sq :: #force_inline proc "contextless" (q: Quat) -> f32 {
	return q_dot(q, q)
}

q_scale :: #force_inline proc "contextless" (q: Quat, s: f32) -> Quat {
	return quat(q.x * s, q.y * s, q.z * s, q.w * s)
}

q_add :: #force_inline proc "contextless" (a, b: Quat) -> Quat {
	return quat(a.x + b.x, a.y + b.y, a.z + b.z, a.w + b.w)
}

q_neg :: #force_inline proc "contextless" (q: Quat) -> Quat {
	return quat(-q.x, -q.y, -q.z, -q.w)
}

conj :: #force_inline proc "contextless" (q: Quat) -> Quat {
	return quat(-q.x, -q.y, -q.z, q.w)
}

// Hamilton product (System.Numerics' operator *): b first.
q_mul :: #force_inline proc "contextless" (a, b: Quat) -> Quat {
	cx := a.y * b.z - a.z * b.y
	cy := a.z * b.x - a.x * b.z
	cz := a.x * b.y - a.y * b.x
	d := a.x * b.x + a.y * b.y + a.z * b.z
	return quat(a.x * b.w + b.x * a.w + cx, a.y * b.w + b.y * a.w + cy, a.z * b.w + b.z * a.w + cz, a.w * b.w - d)
}

// Identity for a near-zero or non-finite quaternion (MathQ.Normalize).
q_normalize :: proc "contextless" (q: Quat) -> Quat {
	l := q_length_sq(q)
	if !is_finite(l) || l < 1e-12 {
		return QUAT_IDENTITY
	}
	return q_scale(q, 1 / math.sqrt(l))
}

axis_angle_raw :: proc "contextless" (axis: Vec3, radians: f32) -> Quat {
	half := radians * 0.5
	s := math.sin(half)
	return quat(axis.x * s, axis.y * s, axis.z * s, math.cos(half))
}

axis_angle :: proc "contextless" (axis: Vec3, radians: f32) -> Quat {
	if length_sq(axis) < 1e-12 {
		return QUAT_IDENTITY
	}
	return axis_angle_raw(normalize(axis), radians)
}

perpendicular :: proc "contextless" (unit: Vec3) -> Vec3 {
	p := cross(unit, UNIT_X)
	if length_sq(p) < 1e-6 {
		p = cross(unit, UNIT_Y)
	}
	return normalize(p)
}

from_to :: proc "contextless" (a, b: Vec3) -> Quat {
	if length_sq(a) < 1e-12 || length_sq(b) < 1e-12 {
		return QUAT_IDENTITY
	}
	an := normalize(a)
	bn := normalize(b)
	d := dot(an, bn)
	if d >= 1 - 1e-8 {
		return QUAT_IDENTITY
	}
	if d <= -1 + 1e-7 {
		return axis_angle_raw(perpendicular(an), math.PI)
	}
	c := cross(an, bn)
	return q_normalize(quat(c.x, c.y, c.z, 1 + d))
}

// q == swing * twist, twist about the axis.
swing_twist :: proc "contextless" (q: Quat, twist_axis: Vec3) -> (swing, twist: Quat) {
	axis := normalize(twist_axis)
	n := q_normalize(q)
	p := n.x * axis.x + n.y * axis.y + n.z * axis.z
	twist = q_normalize(quat(axis.x * p, axis.y * p, axis.z * p, n.w))
	swing = q_normalize(q_mul(n, conj(twist)))
	return
}

q_angle_between :: proc "contextless" (a, b: Quat) -> f32 {
	d := q_mul(conj(q_normalize(a)), q_normalize(b))
	s := math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
	return 2 * math.atan2(s, abs(d.w))
}

v_angle_between :: proc "contextless" (a, b: Vec3) -> f32 {
	if length_sq(a) < 1e-12 || length_sq(b) < 1e-12 {
		return 0
	}
	return math.atan2(length(cross(a, b)), dot(a, b))
}

// System.Numerics' Quaternion.CreateFromRotationMatrix of a matrix whose rows
// are the rotation's images of X, Y and Z.
q_from_rows :: proc "contextless" (x, y, z: Vec3) -> Quat {
	m11, m12, m13 := x.x, x.y, x.z
	m21, m22, m23 := y.x, y.y, y.z
	m31, m32, m33 := z.x, z.y, z.z
	trace := m11 + m22 + m33
	if trace > 0 {
		s := math.sqrt(trace + 1)
		w := s * 0.5
		s = 0.5 / s
		return quat((m23 - m32) * s, (m31 - m13) * s, (m12 - m21) * s, w)
	}
	if m11 >= m22 && m11 >= m33 {
		s := math.sqrt(1 + m11 - m22 - m33)
		inv := 0.5 / s
		return quat(0.5 * s, (m12 + m21) * inv, (m13 + m31) * inv, (m23 - m32) * inv)
	}
	if m22 > m33 {
		s := math.sqrt(1 + m22 - m11 - m33)
		inv := 0.5 / s
		return quat((m21 + m12) * inv, 0.5 * s, (m32 + m23) * inv, (m31 - m13) * inv)
	}
	s := math.sqrt(1 + m33 - m11 - m22)
	inv := 0.5 / s
	return quat((m31 + m13) * inv, (m32 + m23) * inv, 0.5 * s, (m12 - m21) * inv)
}

// The rotation whose local X and Y map onto x and y (re-orthonormalized).
from_axes :: proc "contextless" (x_in, y_in: Vec3) -> Quat {
	if length_sq(x_in) < 1e-12 {
		return QUAT_IDENTITY
	}
	x := normalize(x_in)
	y := y_in - x * dot(y_in, x)
	if length_sq(y) < 1e-8 {
		y = perpendicular(x)
	}
	y = normalize(y)
	z := cross(x, y)
	return q_normalize(q_from_rows(x, y, z))
}

// The rotation taking +Y to forward and +Z to up (orthonormalized).
basis_from_forward_up :: proc "contextless" (forward, up: Vec3) -> Quat {
	if length_sq(forward) < 1e-12 {
		return QUAT_IDENTITY
	}
	y := normalize(forward)
	z := up - y * dot(up, y)
	if length_sq(z) < 1e-8 {
		fallback := abs(dot(y, UNIT_Z)) > 0.99 ? UNIT_X : UNIT_Z
		z = fallback - y * dot(fallback, y)
	}
	z = normalize(z)
	x := cross(y, z)
	return q_normalize(q_from_rows(x, y, z))
}

// System.Numerics' Quaternion.Slerp.
slerp_raw :: proc "contextless" (q1, q2: Quat, t: f32) -> Quat {
	cos_omega := q_dot(q1, q2)
	flip := false
	if cos_omega < 0 {
		flip = true
		cos_omega = -cos_omega
	}
	s1, s2: f32
	if cos_omega > 1 - 1e-6 {
		s1 = 1 - t
		s2 = flip ? -t : t
	} else {
		omega := math.acos(cos_omega)
		inv := 1 / math.sin(omega)
		s1 = math.sin((1 - t) * omega) * inv
		s2 = flip ? -math.sin(t * omega) * inv : math.sin(t * omega) * inv
	}
	return q_add(q_scale(q1, s1), q_scale(q2, s2))
}

// Shortest-path slerp, normalized (MathQ.Slerp).
slerp :: proc "contextless" (a, b: Quat, t: f32) -> Quat {
	bb := b
	if q_dot(a, b) < 0 {
		bb = q_neg(b)
	}
	return q_normalize(slerp_raw(a, bb, t))
}

compose :: proc "contextless" (parent, local: XForm) -> XForm {
	return {parent.pos + rotate(parent.rot, local.pos), q_normalize(q_mul(parent.rot, local.rot))}
}

inverse :: proc "contextless" (x: XForm) -> XForm {
	inv := conj(q_normalize(x.rot))
	return {-rotate(inv, x.pos), inv}
}

to_local :: proc "contextless" (parent_world, world: XForm) -> XForm {
	return compose(inverse(parent_world), world)
}

transform_point :: #force_inline proc "contextless" (x: XForm, p: Vec3) -> Vec3 {
	return x.pos + rotate(x.rot, p)
}

transform_vector :: #force_inline proc "contextless" (x: XForm, v: Vec3) -> Vec3 {
	return rotate(x.rot, v)
}

// The rotation's angle in degrees, 0..180.
angle_deg :: proc "contextless" (q: Quat) -> f32 {
	return deg(2 * math.acos(clamp(abs(q.w), 0, 1)))
}

smoothstep :: proc "contextless" (x: f32) -> f32 {
	t := clamp01(x)
	return t * t * (3 - 2 * t)
}
