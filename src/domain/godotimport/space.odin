// The Godot importer's rules: Godot's space and units onto s&box's, scenes
// instanced the way Godot's SceneState instances them, nodes read into
// s&box components (renderers, lights, cameras, colliders, bodies), models
// put together from an imported scene's nodes (skeletons, skins, clips),
// materials read into the Material converter's shape, and what has no
// s&box counterpart reported. Files are the use case's; this package sees
// documents, values and meshes.
package godotimport

import "core:math"
import "core:math/linalg"

import gd "../../formats/godot"
import "../../formats/model"

INCHES_PER_METRE :: f32(39.3700787)

// Godot: X right, Y up, Z towards the viewer (a model's front), right-
// handed, metres. s&box: X forward, Y left, Z up, right-handed, inches.
// The map is a rotation (a third of a turn about (1, 1, 1)): Godot's Z is
// s&box's X, so a model facing +Z (glTF's and Godot's front) faces +X.
to_sbox_direction :: proc(v: [3]f32) -> [3]f32 {
	return {v.z, v.x, v.y}
}

to_sbox_position :: proc(p: [3]f32) -> [3]f32 {
	return to_sbox_direction(p) * INCHES_PER_METRE
}

// The map as a quaternion: q_sbox = R * q * R^-1.
@(private)
R :: quaternion128(quaternion(w = 0.5, x = 0.5, y = 0.5, z = 0.5))

to_sbox_rotation :: proc(q: quaternion128) -> quaternion128 {
	return linalg.normalize(R * q * linalg.quaternion_inverse(R))
}

to_sbox_scale :: proc(s: [3]f32) -> [3]f32 {
	return {s.z, s.x, s.y}
}

// A Godot basis (rows) as a rotation and a per-axis scale. A mirrored
// basis keeps its mirror in the scale's first axis.
decompose :: proc(basis: matrix[3, 3]f32) -> (rotation: quaternion128, scale: [3]f32) {
	columns := [3][3]f32{{basis[0, 0], basis[1, 0], basis[2, 0]}, {basis[0, 1], basis[1, 1], basis[2, 1]}, {basis[0, 2], basis[1, 2], basis[2, 2]}}
	for c, k in columns {
		scale[k] = linalg.length(c)
	}
	if linalg.determinant(basis) < 0 {
		scale.x = -scale.x
	}
	m: matrix[3, 3]f32
	for k in 0 ..< 3 {
		s := scale[k] != 0 ? scale[k] : 1
		for r in 0 ..< 3 {
			m[r, k] = columns[k][r] / s
		}
	}
	rotation = linalg.normalize(linalg.quaternion_from_matrix3(m))
	return
}

// A Godot transform as s&box's position, rotation and scale.
to_sbox_transform :: proc(t: gd.Transform) -> (position: [3]f32, rotation: quaternion128, scale: [3]f32) {
	q, s := decompose(t.basis)
	return to_sbox_position(t.origin), to_sbox_rotation(q), to_sbox_scale(s)
}

// Cameras and lights look down their -Z in Godot and down their +X in
// s&box: half a turn about the object's own up.
LOOK_FIX :: quaternion128(quaternion(w = 0, x = 0, y = 0, z = 1))

to_model_transform :: proc(t: gd.Transform) -> model.Transform {
	q, s := decompose(t.basis)
	return {translation = t.origin, rotation = q, scale = s}
}

from_model_transform :: proc(t: model.Transform) -> gd.Transform {
	m := linalg.matrix3_from_quaternion_f32(t.rotation)
	for c in 0 ..< 3 {
		for r in 0 ..< 3 {
			m[r, c] *= t.scale[c]
		}
	}
	return {basis = m, origin = t.translation}
}

gd_matrix :: proc(t: gd.Transform) -> matrix[4, 4]f32 {
	b := t.basis
	return {
		b[0, 0], b[0, 1], b[0, 2], t.origin.x,
		b[1, 0], b[1, 1], b[1, 2], t.origin.y,
		b[2, 0], b[2, 1], b[2, 2], t.origin.z,
		0, 0, 0, 1,
	}
}

from_matrix :: proc(m: matrix[4, 4]f32) -> gd.Transform {
	return {basis = matrix[3, 3]f32{m[0, 0], m[0, 1], m[0, 2], m[1, 0], m[1, 1], m[1, 2], m[2, 0], m[2, 1], m[2, 2]}, origin = {m[0, 3], m[1, 3], m[2, 3]}}
}

transform_inverse :: proc(t: gd.Transform) -> gd.Transform {
	return from_matrix(linalg.inverse(gd_matrix(t)))
}

// Godot's Euler angles (radians, applied in YXZ order by default) as a
// rotation.
euler :: proc(e: [3]f32, order := 2) -> quaternion128 {
	qx := linalg.quaternion_angle_axis_f32(e.x, {1, 0, 0})
	qy := linalg.quaternion_angle_axis_f32(e.y, {0, 1, 0})
	qz := linalg.quaternion_angle_axis_f32(e.z, {0, 0, 1})
	// EulerOrder: XYZ, XZY, YXZ, YZX, ZXY, ZYX; the first named is applied first.
	switch order {
	case 0:
		return qz * qy * qx
	case 1:
		return qy * qz * qx
	case 3:
		return qx * qz * qy
	case 4:
		return qy * qx * qz
	case 5:
		return qx * qy * qz
	}
	return qz * qx * qy
}

// ---- meshes, skeletons and clips in s&box's space ------------------------------------------

// A mesh in Godot's space (metres, Y up) in s&box's: inches, Z up.
mesh_to_sbox :: proc(m: model.Mesh, allocator := context.allocator) -> model.Mesh {
	out := m
	out.positions = make([][3]f32, len(m.positions), allocator)
	for p, i in m.positions {
		out.positions[i] = to_sbox_position(p)
	}
	out.normals = make([][3]f32, len(m.normals), allocator)
	for n, i in m.normals {
		out.normals[i] = to_sbox_direction(n)
	}
	if len(m.bind_positions) > 0 {
		out.bind_positions = make([][3]f32, len(m.bind_positions), allocator)
		for p, i in m.bind_positions {
			out.bind_positions[i] = to_sbox_position(p)
		}
	}
	return out
}

// A bone pose in s&box's space: the space's rotation carries every frame,
// so locals stay locals.
pose_to_sbox :: proc(t: model.Transform) -> model.Transform {
	return {translation = to_sbox_position(t.translation), rotation = to_sbox_rotation(t.rotation), scale = to_sbox_scale(t.scale)}
}

skeleton_to_sbox :: proc(skeleton: model.Skeleton, allocator := context.allocator) -> model.Skeleton {
	out := skeleton
	out.bones = make([]model.Bone, len(skeleton.bones), allocator)
	for b, i in skeleton.bones {
		out.bones[i] = b
		out.bones[i].rest = pose_to_sbox(b.rest)
	}
	out.up_axis = .Z
	out.unit_meters = 0.0254
	out.unit_stated = true
	return out
}

clip_to_sbox :: proc(clip: model.Clip, allocator := context.allocator) -> model.Clip {
	out := clip
	out.translations = make([][3]f32, len(clip.translations), allocator)
	out.rotations = make([]quaternion128, len(clip.rotations), allocator)
	out.scales = make([][3]f32, len(clip.scales), allocator)
	for k in 0 ..< len(clip.translations) {
		out.translations[k] = to_sbox_position(clip.translations[k])
		out.rotations[k] = to_sbox_rotation(clip.rotations[k])
		out.scales[k] = to_sbox_scale(clip.scales[k])
	}
	return out
}

// A distance in metres as inches.
inches :: proc(metres: f32) -> f32 {
	return metres * INCHES_PER_METRE
}

@(private)
srgb_to_linear :: proc(c: f32) -> f32 {
	if c <= 0.04045 {
		return c / 12.92
	}
	return math.pow((c + 0.055) / 1.055, 2.4)
}
