// Vector and quaternion maths with System.Numerics' exact formulas (the
// library's MathQ and XForm, plus the Numerics calls it relies on), so the
// port lands on the same numbers. Quaternions are Odin's quaternion128
// (Hamilton product: a*b applies b first, as in Numerics).
package domain

import "base:intrinsics"
import "core:c/libc"
import "core:math"

// A rigid transform: rotation, then translation (XForm).
Rig_XForm :: struct {
	pos: [3]f32,
	rot: quaternion128,
}

RIG_XFORM_IDENTITY :: Rig_XForm {
	rot = 1,
}

RIG_NEAR_ZERO_LENGTH_SQ :: f32(1e-12)

rig_dot :: #force_inline proc "contextless" (a, b: [3]f32) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z
}

rig_cross :: #force_inline proc "contextless" (a, b: [3]f32) -> [3]f32 {
	return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}
}

rig_length_sq :: #force_inline proc "contextless" (v: [3]f32) -> f32 {
	return v.x * v.x + v.y * v.y + v.z * v.z
}

rig_length :: #force_inline proc "contextless" (v: [3]f32) -> f32 {
	return math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z)
}

rig_distance :: #force_inline proc "contextless" (a, b: [3]f32) -> f32 {
	return rig_length(a - b)
}

rig_distance_sq :: #force_inline proc "contextless" (a, b: [3]f32) -> f32 {
	return rig_length_sq(a - b)
}

// Vector3.Normalize: v / |v| (NaN for a zero vector, as Numerics gives).
rig_normalize :: #force_inline proc "contextless" (v: [3]f32) -> [3]f32 {
	return v / rig_length(v)
}

// Vector3.Lerp as .NET 10 computes it: MultiplyAddEstimate(a, 1 - t, b * t),
// one fused multiply-add per component where the CPU has FMA.
rig_lerp :: #force_inline proc "contextless" (a, b: [3]f32, t: f32) -> [3]f32 {
	s := 1 - t
	return {
		intrinsics.fused_mul_add(a.x, s, b.x * t),
		intrinsics.fused_mul_add(a.y, s, b.y * t),
		intrinsics.fused_mul_add(a.z, s, b.z * t),
	}
}

rig_vmin :: #force_inline proc "contextless" (a, b: [3]f32) -> [3]f32 {
	return {a.x < b.x ? a.x : b.x, a.y < b.y ? a.y : b.y, a.z < b.z ? a.z : b.z}
}

rig_vmax :: #force_inline proc "contextless" (a, b: [3]f32) -> [3]f32 {
	return {a.x > b.x ? a.x : b.x, a.y > b.y ? a.y : b.y, a.z > b.z ? a.z : b.z}
}

rig_vclamp :: #force_inline proc "contextless" (v, lo, hi: [3]f32) -> [3]f32 {
	return rig_vmin(rig_vmax(v, lo), hi)
}

rig_finite :: #force_inline proc "contextless" (v: [3]f32) -> bool {
	return rig_finite_f(v.x) && rig_finite_f(v.y) && rig_finite_f(v.z)
}

rig_finite_f :: #force_inline proc "contextless" (x: f32) -> bool {
	return x - x == 0
}

// Math.Clamp.
rig_clamp :: #force_inline proc "contextless" (x, lo, hi: f32) -> f32 {
	return x < lo ? lo : x > hi ? hi : x
}

rig_quat :: #force_inline proc "contextless" (x, y, z, w: f32) -> quaternion128 {
	return quaternion(x = x, y = y, z = z, w = w)
}

// Quaternion.LengthSquared and Dot: .NET 10's 4-wide dot sums in pairs.
rig_q_length_sq :: #force_inline proc "contextless" (q: quaternion128) -> f32 {
	return (q.x * q.x + q.y * q.y) + (q.z * q.z + q.w * q.w)
}

rig_q_dot :: #force_inline proc "contextless" (a, b: quaternion128) -> f32 {
	return (a.x * b.x + a.y * b.y) + (a.z * b.z + a.w * b.w)
}

rig_q_conjugate :: #force_inline proc "contextless" (q: quaternion128) -> quaternion128 {
	return rig_quat(-q.x, -q.y, -q.z, q.w)
}

// Quaternion operator *: a * b applies b first. .NET 10's sums run in this
// order; Odin's built-in product adds the same terms in another, which
// rounds differently.
rig_q_mul :: #force_inline proc "contextless" (a, b: quaternion128) -> quaternion128 {
	return rig_quat(
		b.x * a.w + b.w * a.x + b.z * a.y - b.y * a.z,
		b.y * a.w - b.z * a.x + b.w * a.y + b.x * a.z,
		b.z * a.w + b.y * a.x - b.x * a.y + b.w * a.z,
		b.w * a.w - b.x * a.x - b.y * a.y - b.z * a.z,
	)
}

// Quaternion.Inverse: the conjugate divided by the squared length.
rig_q_inverse :: proc "contextless" (q: quaternion128) -> quaternion128 {
	l := rig_q_length_sq(q)
	return rig_quat(-q.x / l, -q.y / l, -q.z / l, q.w / l)
}

// Quaternion.Normalize (no guard): each part divided by the length.
rig_q_normalize_raw :: proc "contextless" (q: quaternion128) -> quaternion128 {
	l := math.sqrt(rig_q_length_sq(q))
	return rig_quat(q.x / l, q.y / l, q.z / l, q.w / l)
}

// MathQ.Normalize: identity for a near-zero or non-finite quaternion.
rig_q_normalize :: proc "contextless" (q: quaternion128) -> quaternion128 {
	length_sq := rig_q_length_sq(q)
	if !rig_finite_f(length_sq) || length_sq < RIG_NEAR_ZERO_LENGTH_SQ {
		return 1
	}
	s := 1 / math.sqrt(length_sq)
	return rig_quat(q.x * s, q.y * s, q.z * s, q.w * s)
}

// Vector3.Transform(v, q) as .NET 10 computes it: q * (v, 1) * conjugate(q),
// two quaternion products (not the rotation-matrix form older .NET used).
rig_rotate :: #force_inline proc "contextless" (q: quaternion128, v: [3]f32) -> [3]f32 {
	r := rig_q_mul(q, rig_q_mul(rig_quat(v.x, v.y, v.z, 1), rig_q_conjugate(q)))
	return {r.x, r.y, r.z}
}

// Quaternion.CreateFromAxisAngle (axis as given, not normalized).
rig_q_axis_angle :: proc "contextless" (axis: [3]f32, angle: f32) -> quaternion128 {
	half := angle * 0.5
	s := libc.sin(half)
	return rig_quat(axis.x * s, axis.y * s, axis.z * s, libc.cos(half))
}

// Quaternion.CreateFromRotationMatrix of the Numerics matrix whose rows are
// x, y and z: the rotation taking +X, +Y, +Z onto x, y, z.
rig_q_from_rows :: proc "contextless" (x, y, z: [3]f32) -> quaternion128 {
	m11, m12, m13 := x.x, x.y, x.z
	m21, m22, m23 := y.x, y.y, y.z
	m31, m32, m33 := z.x, z.y, z.z
	trace := m11 + m22 + m33
	if trace > 0 {
		s := math.sqrt(trace + 1)
		w := s * 0.5
		s = 0.5 / s
		return rig_quat((m23 - m32) * s, (m31 - m13) * s, (m12 - m21) * s, w)
	}
	if m11 >= m22 && m11 >= m33 {
		s := math.sqrt(1 + m11 - m22 - m33)
		inv := 0.5 / s
		return rig_quat(0.5 * s, (m12 + m21) * inv, (m13 + m31) * inv, (m23 - m32) * inv)
	}
	if m22 > m33 {
		s := math.sqrt(1 + m22 - m11 - m33)
		inv := 0.5 / s
		return rig_quat((m21 + m12) * inv, 0.5 * s, (m32 + m23) * inv, (m31 - m13) * inv)
	}
	s := math.sqrt(1 + m33 - m11 - m22)
	inv := 0.5 / s
	return rig_quat((m31 + m13) * inv, (m32 + m23) * inv, 0.5 * s, (m12 - m21) * inv)
}

// Quaternion.Slerp.
rig_q_slerp :: proc "contextless" (a, b: quaternion128, t: f32) -> quaternion128 {
	EPSILON :: f32(1e-6)
	cos_omega := rig_q_dot(a, b)
	flip := false
	if cos_omega < 0 {
		flip = true
		cos_omega = -cos_omega
	}
	s1, s2: f32
	if cos_omega > 1 - EPSILON {
		s1 = 1 - t
		s2 = flip ? -t : t
	} else {
		omega := libc.acos(cos_omega)
		inv_sin := 1 / libc.sin(omega)
		s1 = libc.sin((1 - t) * omega) * inv_sin
		s2 = flip ? -libc.sin(t * omega) * inv_sin : libc.sin(t * omega) * inv_sin
	}
	return rig_quat(s1 * a.x + s2 * b.x, s1 * a.y + s2 * b.y, s1 * a.z + s2 * b.z, s1 * a.w + s2 * b.w)
}

// MathQ.Perpendicular: a stable unit vector perpendicular to a unit vector.
rig_perpendicular :: proc "contextless" (unit: [3]f32) -> [3]f32 {
	p := rig_cross(unit, {1, 0, 0})
	if rig_length_sq(p) < 1e-6 {
		p = rig_cross(unit, {0, 1, 0})
	}
	return rig_normalize(p)
}

// MathQ.FromTo: the shortest arc taking direction a onto b.
rig_q_from_to :: proc "contextless" (a, b: [3]f32) -> quaternion128 {
	if rig_length_sq(a) < RIG_NEAR_ZERO_LENGTH_SQ || rig_length_sq(b) < RIG_NEAR_ZERO_LENGTH_SQ {
		return 1
	}
	an := rig_normalize(a)
	bn := rig_normalize(b)
	d := rig_dot(an, bn)
	if d >= 1 - 1e-8 {
		return 1
	}
	if d <= -1 + 1e-7 {
		return rig_q_axis_angle(rig_perpendicular(an), math.PI)
	}
	c := rig_cross(an, bn)
	return rig_q_normalize(rig_quat(c.x, c.y, c.z, 1 + d))
}

// MathQ.SwingTwist: q == swing * twist, twist about the axis.
rig_q_swing_twist :: proc "contextless" (q: quaternion128, twist_axis: [3]f32) -> (swing, twist: quaternion128) {
	axis := rig_normalize(twist_axis)
	n := rig_q_normalize(q)
	projection := n.x * axis.x + n.y * axis.y + n.z * axis.z
	twist = rig_q_normalize(rig_quat(axis.x * projection, axis.y * projection, axis.z * projection, n.w))
	swing = rig_q_normalize(rig_q_mul(n, rig_q_conjugate(twist)))
	return
}

// MathQ.AngleBetween for rotations, in [0, pi].
rig_q_angle_between :: proc "contextless" (a, b: quaternion128) -> f32 {
	delta := rig_q_mul(rig_q_conjugate(rig_q_normalize(a)), rig_q_normalize(b))
	sin_half := math.sqrt(delta.x * delta.x + delta.y * delta.y + delta.z * delta.z)
	return 2 * libc.atan2(sin_half, abs(delta.w))
}

// MathQ.AngleBetween for directions, in [0, pi].
rig_angle_between :: proc "contextless" (a, b: [3]f32) -> f32 {
	if rig_length_sq(a) < RIG_NEAR_ZERO_LENGTH_SQ || rig_length_sq(b) < RIG_NEAR_ZERO_LENGTH_SQ {
		return 0
	}
	return libc.atan2(rig_length(rig_cross(a, b)), rig_dot(a, b))
}

// MathQ.BasisFromForwardUp: +Y onto forward, +Z onto up made orthogonal.
rig_q_basis_from_forward_up :: proc "contextless" (forward, up: [3]f32) -> quaternion128 {
	if rig_length_sq(forward) < RIG_NEAR_ZERO_LENGTH_SQ {
		return 1
	}
	y := rig_normalize(forward)
	z := up - y * rig_dot(up, y)
	if rig_length_sq(z) < 1e-8 {
		fallback := abs(rig_dot(y, {0, 0, 1})) > 0.99 ? [3]f32{1, 0, 0} : [3]f32{0, 0, 1}
		z = fallback - y * rig_dot(fallback, y)
	}
	z = rig_normalize(z)
	x := rig_cross(y, z)
	return rig_q_normalize(rig_q_from_rows(x, y, z))
}

// XForm.Compose: world = parent ∘ local.
rig_xform_compose :: proc "contextless" (parent, local: Rig_XForm) -> Rig_XForm {
	return {parent.pos + rig_rotate(parent.rot, local.pos), rig_q_normalize(parent.rot * local.rot)}
}

rig_xform_inverse :: proc "contextless" (x: Rig_XForm) -> Rig_XForm {
	inv := rig_q_conjugate(rig_q_normalize(x.rot))
	return {-rig_rotate(inv, x.pos), inv}
}

rig_xform_to_local :: proc "contextless" (parent_world, world: Rig_XForm) -> Rig_XForm {
	return rig_xform_compose(rig_xform_inverse(parent_world), world)
}

rig_xform_point :: proc "contextless" (x: Rig_XForm, p: [3]f32) -> [3]f32 {
	return x.pos + rig_rotate(x.rot, p)
}

rig_xform_vector :: proc "contextless" (x: Rig_XForm, v: [3]f32) -> [3]f32 {
	return rig_rotate(x.rot, v)
}

// MathF.Round: to nearest, ties to even.
rig_round :: proc "contextless" (x: f32) -> f32 {
	r := math.floor(x + 0.5)
	if r - x == 0.5 && math.mod(r, 2) != 0 {
		r -= 1
	}
	return r
}

// TrunkRegion.Smooth: a smoothstep over 0..1.
rig_smooth :: proc "contextless" (x: f32) -> f32 {
	t := rig_clamp(x, 0, 1)
	return t * t * (3 - 2 * t)
}
