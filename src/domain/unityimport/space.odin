// The Unity importer's rules: Unity's space and units onto s&box's, scenes
// and prefabs resolved the way Unity's prefab system resolves them, their
// components read into s&box's, lights' brightness, colliders, LOD groups,
// and humanoid avatars mapped onto the Retargeter's roles. Files are the use
// case's; this package sees YAML trees, meshes and names.
package unityimport

import "core:math"
import "core:math/linalg"

INCHES_PER_METRE :: f32(39.3700787)

// Unity: X right, Y up, Z forward, left-handed, metres. s&box: X forward,
// Y left, Z up, right-handed, inches. The map is a reflection; a mesh keeps
// its triangles' order through it (Unity's front faces wind the other way).
to_sbox_direction :: proc(v: [3]f32) -> [3]f32 {
	return {v.z, -v.x, v.y}
}

to_sbox_position :: proc(p: [3]f32) -> [3]f32 {
	return to_sbox_direction(p) * INCHES_PER_METRE
}

// A rotation conjugated by the reflection: its axis turns with the space
// and, the reflection flipping handedness, the axis's sign too.
to_sbox_rotation :: proc(q: [4]f32) -> quaternion128 {
	r := quaternion(w = q.w, x = -q.z, y = q.x, z = -q.y)
	return linalg.normalize(r)
}

// Per-axis scale: s&box's X is Unity's Z, Y is X, Z is Y.
to_sbox_scale :: proc(s: [3]f32) -> [3]f32 {
	return {s.z, s.x, s.y}
}

// A Unity rotation as a quaternion in Unity's own space (x, y, z, w).
unity_quat :: proc(q: [4]f32) -> quaternion128 {
	return linalg.normalize(quaternion(w = q.w, x = q.x, y = q.y, z = q.z))
}

// Unity's Euler angles (degrees, applied Z, then X, then Y) as a rotation.
unity_euler :: proc(degrees: [3]f32) -> quaternion128 {
	qx := linalg.quaternion_angle_axis_f32(math.to_radians(degrees.x), {1, 0, 0})
	qy := linalg.quaternion_angle_axis_f32(math.to_radians(degrees.y), {0, 1, 0})
	qz := linalg.quaternion_angle_axis_f32(math.to_radians(degrees.z), {0, 0, 1})
	return qy * qx * qz
}

quat_to_unity_array :: proc(q: quaternion128) -> [4]f32 {
	return {q.x, q.y, q.z, q.w}
}

// A Unity transform (local position, rotation, scale) as a matrix in Unity's space.
unity_matrix :: proc(position: [3]f32, rotation: [4]f32, scale: [3]f32) -> matrix[4, 4]f32 {
	r := linalg.matrix4_from_quaternion_f32(unity_quat(rotation))
	return linalg.matrix4_translate_f32(position) * r * linalg.matrix4_scale_f32(scale)
}

// The reflection itself as a matrix, with the unit change: s&box = M * unity.
SBOX_FROM_UNITY :: matrix[4, 4]f32{
	0, 0, INCHES_PER_METRE, 0,
	-INCHES_PER_METRE, 0, 0, 0,
	0, INCHES_PER_METRE, 0, 0,
	0, 0, 0, 1,
}

transform_point :: proc(m: matrix[4, 4]f32, p: [3]f32) -> [3]f32 {
	return (m * [4]f32{p.x, p.y, p.z, 1}).xyz
}

transform_vector :: proc(m: matrix[4, 4]f32, v: [3]f32) -> [3]f32 {
	return (m * [4]f32{v.x, v.y, v.z, 0}).xyz
}
