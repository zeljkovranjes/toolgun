// The Unreal importer's rules: Unreal's space and units onto s&box's,
// meshes with their levels of detail, sockets and simple collision,
// skeletons, material graphs baked into textures, and levels' actors. Files
// are the use case's; this package sees the helper's data, names and pixels.
package unrealimport

import "core:math"
import "core:math/linalg"

INCHES_PER_CENTIMETRE :: f32(1 / 2.54)

// Unreal: X forward, Y right, Z up, left-handed, centimetres. s&box: X
// forward, Y left, Z up, right-handed, inches. The map mirrors Y; a mesh's
// triangles keep their order through it (Unreal's front faces wind the
// other way round from s&box's in its own space).
to_sbox_direction :: proc(v: [3]f32) -> [3]f32 {
	return {v.x, -v.y, v.z}
}

to_sbox_position :: proc(p: [3]f32) -> [3]f32 {
	return to_sbox_direction(p) * INCHES_PER_CENTIMETRE
}

// A rotation conjugated by the mirror: its axis is mirrored and, the mirror
// flipping handedness, its angle reversed.
to_sbox_rotation :: proc(q: [4]f32) -> quaternion128 {
	r := quaternion(w = q.w, x = -q.x, y = q.y, z = -q.z)
	return linalg.normalize(r)
}

// Unreal's FRotator (degrees: pitch about Y, yaw about Z, roll about X) as
// Unreal's quaternion (x, y, z, w), as FRotator::Quaternion makes it.
rotator_quat :: proc(pitch, yaw, roll: f32) -> [4]f32 {
	sp, cp := math.sin(math.to_radians(pitch) * 0.5), math.cos(math.to_radians(pitch) * 0.5)
	sy, cy := math.sin(math.to_radians(yaw) * 0.5), math.cos(math.to_radians(yaw) * 0.5)
	sr, cr := math.sin(math.to_radians(roll) * 0.5), math.cos(math.to_radians(roll) * 0.5)
	return {cr * sp * sy - sr * cp * cy, -cr * sp * cy - sr * cp * sy, cr * cp * sy - sr * sp * cy, cr * cp * cy + sr * sp * sy}
}

// Unreal's characters face +Y; s&box's face +X. A skeletal mesh turns a
// quarter about Z (after the mirror, +Y is s&box's -Y).
CHARACTER_TURN :: quaternion128(quaternion(w = 0.70710678, x = 0, y = 0, z = 0.70710678))

turn_point :: proc(p: [3]f32) -> [3]f32 {
	return {-p.y, p.x, p.z}
}
