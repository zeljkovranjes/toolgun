package ik

import "core:math"

// Vector and quaternion helpers with Unreal's semantics (FVector, FQuat and
// FRotator), so the solver below reads as Epic's PBIK does.

@(private)
SMALL_NUMBER :: f32(1e-8)
@(private)
KINDA_SMALL_NUMBER :: f32(1e-4)

@(private)
dot3 :: #force_inline proc "contextless" (a, b: [3]f32) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z
}

@(private)
cross3 :: #force_inline proc "contextless" (a, b: [3]f32) -> [3]f32 {
	return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}
}

@(private)
length3 :: #force_inline proc "contextless" (v: [3]f32) -> f32 {
	return math.sqrt(dot3(v, v))
}

// FVector::ToDirectionAndLength: a zero direction for a vector shorter than SMALL_NUMBER.
@(private)
direction_and_length :: #force_inline proc "contextless" (v: [3]f32) -> (direction: [3]f32, length: f32) {
	length = length3(v)
	if length > SMALL_NUMBER {
		direction = v * (1 / length)
	}
	return
}

// FVector::GetSafeNormal.
@(private)
safe_normal :: #force_inline proc "contextless" (v: [3]f32) -> [3]f32 {
	square := dot3(v, v)
	if square < SMALL_NUMBER {
		return {}
	}
	return v * (1 / math.sqrt(square))
}

// FVector::GetClampedToMaxSize.
@(private)
clamped_to_max_size :: proc "contextless" (v: [3]f32, max_size: f32) -> [3]f32 {
	if max_size < KINDA_SMALL_NUMBER {
		return {}
	}
	square := dot3(v, v)
	if square > max_size * max_size {
		return v * (max_size / math.sqrt(square))
	}
	return v
}

@(private)
quat :: #force_inline proc "contextless" (x, y, z, w: f32) -> quaternion128 {
	return quaternion(x = x, y = y, z = z, w = w)
}

@(private)
qscale :: #force_inline proc "contextless" (q: quaternion128, s: f32) -> quaternion128 {
	return quat(q.x * s, q.y * s, q.z * s, q.w * s)
}

@(private)
qdot :: #force_inline proc "contextless" (a, b: quaternion128) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
}

@(private)
qsize :: #force_inline proc "contextless" (q: quaternion128) -> f32 {
	return math.sqrt(qdot(q, q))
}

// FQuat::Normalize: identity for a quaternion too small to normalize.
@(private)
qnormalize :: #force_inline proc "contextless" (q: quaternion128) -> quaternion128 {
	square := qdot(q, q)
	if square >= SMALL_NUMBER {
		return qscale(q, 1 / math.sqrt(square))
	}
	return 1
}

// q * v * q⁻¹ for a unit quaternion.
@(private)
qrotate :: #force_inline proc "contextless" (q: quaternion128, v: [3]f32) -> [3]f32 {
	u := [3]f32{q.x, q.y, q.z}
	t := 2 * cross3(u, v)
	return v + q.w * t + cross3(u, t)
}

// q⁻¹ * v * q for a unit quaternion.
@(private)
qunrotate :: #force_inline proc "contextless" (q: quaternion128, v: [3]f32) -> [3]f32 {
	return qrotate(conj(q), v)
}

// FQuat(Axis, Angle) for a unit axis.
@(private)
axis_angle :: proc "contextless" (axis: [3]f32, radians: f32) -> quaternion128 {
	s, c := math.sincos(radians * 0.5)
	return quat(axis.x * s, axis.y * s, axis.z * s, c)
}

// FQuat::FindBetween_Helper behind FindBetweenNormals (norm_ab = 1) and
// FindBetweenVectors.
@(private)
find_between_helper :: proc "contextless" (a, b: [3]f32, norm_ab: f32) -> quaternion128 {
	w := norm_ab + dot3(a, b)
	if w >= 1e-6 * norm_ab {
		return qnormalize(quat(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x, w))
	}
	// a and b point opposite ways: turn half round any axis normal to a.
	if abs(a.x) > abs(a.z) {
		return qnormalize(quat(-a.y, a.x, 0, 0))
	}
	return qnormalize(quat(0, -a.z, a.y, 0))
}

@(private)
find_between_normals :: proc "contextless" (a, b: [3]f32) -> quaternion128 {
	return find_between_helper(a, b, 1)
}

@(private)
find_between_vectors :: proc "contextless" (a, b: [3]f32) -> quaternion128 {
	return find_between_helper(a, b, math.sqrt(dot3(a, a) * dot3(b, b)))
}

// FQuat::FastLerp: unnormalized, along the short way.
@(private)
fast_lerp :: #force_inline proc "contextless" (a, b: quaternion128, alpha: f32) -> quaternion128 {
	bias: f32 = qdot(a, b) >= 0 ? 1 : -1
	return qscale(b, alpha) + qscale(a, bias * (1 - alpha))
}

// FQuat::Slerp (normalized).
@(private)
slerp :: proc "contextless" (a, b: quaternion128, alpha: f32) -> quaternion128 {
	raw_cosom := qdot(a, b)
	cosom := abs(raw_cosom)
	scale0, scale1: f32
	if cosom < 0.9999 {
		omega := math.acos(cosom)
		inv_sin := 1 / math.sin(omega)
		scale0 = math.sin((1 - alpha) * omega) * inv_sin
		scale1 = math.sin(alpha * omega) * inv_sin
	} else {
		scale0 = 1 - alpha
		scale1 = alpha
	}
	if raw_cosom < 0 {
		scale1 = -scale1
	}
	return qnormalize(qscale(a, scale0) + qscale(b, scale1))
}

// FMath::Acos clamps its input.
@(private)
acos_clamped :: #force_inline proc "contextless" (x: f32) -> f32 {
	return math.acos(clamp(x, -1, 1))
}

// FRotator::NormalizeAxis: an angle in degrees wrapped into (-180, 180].
@(private)
normalize_axis :: proc "contextless" (degrees: f32) -> f32 {
	angle := math.mod(degrees, 360)
	if angle < 0 {
		angle += 360
	}
	if angle > 180 {
		angle -= 360
	}
	return angle
}

// An FRotator as a vector in Unreal's FVector Euler order: x = roll,
// y = pitch, z = yaw, in degrees.
@(private)
Rotator :: [3]f32

// FRotator::Quaternion.
@(private)
rotator_to_quat :: proc "contextless" (r: Rotator) -> quaternion128 {
	HALF :: math.PI / 360
	sr, cr := math.sincos(r.x * HALF)
	sp, cp := math.sincos(r.y * HALF)
	sy, cy := math.sincos(r.z * HALF)
	return quat(cr * sp * sy - sr * cp * cy, -cr * sp * cy - sr * cp * sy, cr * cp * sy - sr * sp * cy, cr * cp * cy + sr * sp * sy)
}

// FQuat::Rotator.
@(private)
quat_to_rotator :: proc "contextless" (q: quaternion128) -> Rotator {
	SINGULARITY :: 0.4999995
	TO_DEGREES :: 180 / math.PI
	singularity_test := q.z * q.x - q.w * q.y
	yaw := math.atan2(2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z)) * TO_DEGREES
	if singularity_test < -SINGULARITY {
		return {normalize_axis(-yaw - 2 * math.atan2(q.x, q.w) * TO_DEGREES), -90, yaw}
	}
	if singularity_test > SINGULARITY {
		return {normalize_axis(yaw - 2 * math.atan2(q.x, q.w) * TO_DEGREES), 90, yaw}
	}
	pitch := math.asin(2 * singularity_test) * TO_DEGREES
	roll := math.atan2(-2 * (q.w * q.x + q.y * q.z), 1 - 2 * (q.x * q.x + q.y * q.y)) * TO_DEGREES
	return {roll, pitch, yaw}
}
