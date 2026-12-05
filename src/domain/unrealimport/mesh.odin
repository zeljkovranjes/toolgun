package unrealimport

import "core:math"
import "core:math/linalg"

import "../../domain"
import "../../formats/model"
import "../../formats/unreal"

// A mesh the helper wrote, in s&box's space: its skeleton (one root bone for
// a static mesh), one mesh per level of detail (a part per section, its
// material the slot's index) and each level's screen size.
Mesh_Levels :: struct {
	skeleton:    model.Skeleton,
	levels:      []model.Mesh,
	screen_size: []f32,
	skinned:     bool,
	// The bounds' radius, inches.
	radius:      f32,
}

convert_mesh :: proc(m: ^unreal.Mesh_File, allocator := context.allocator) -> (out: Mesh_Levels) {
	context.allocator = allocator
	out.skinned = m.kind == "skeletal" && len(m.bones) > 0
	out.skeleton = convert_skeleton(m.bones, out.skinned)
	out.levels = make([]model.Mesh, len(m.lods))
	out.screen_size = make([]f32, len(m.lods))
	lo, hi := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
	for &l, i in m.lods {
		out.levels[i] = convert_lod(&l, m.name, out.skinned)
		out.screen_size[i] = l.screen_size
		for p in out.levels[i].positions {
			lo = linalg.min(lo, p)
			hi = linalg.max(hi, p)
		}
	}
	if lo.x <= hi.x {
		out.radius = linalg.length(hi - lo) * 0.5
	}
	return
}

// Bones in s&box's space: local poses mirrored and in inches, a root turned
// to face +X.
convert_skeleton :: proc(bones: []unreal.Mesh_Bone, skinned: bool, allocator := context.allocator) -> model.Skeleton {
	context.allocator = allocator
	if !skinned {
		list := make([]model.Bone, 1)
		list[0] = {name = "root", parent = -1, rest = model.TRANSFORM_IDENTITY}
		return {bones = list, up_axis = .Z, unit_meters = 0.0254, unit_stated = true}
	}
	list := make([]model.Bone, len(bones))
	for b, i in bones {
		rest := model.Transform {
			translation = to_sbox_position(b.position),
			rotation    = to_sbox_rotation(b.rotation),
			scale       = b.scale,
		}
		if b.parent < 0 {
			rest.translation = turn_point(rest.translation)
			rest.rotation = CHARACTER_TURN * rest.rotation
		}
		list[i] = {name = b.name, parent = b.parent, rest = rest}
	}
	return {bones = list, up_axis = .Z, unit_meters = 0.0254, unit_stated = true}
}

@(private)
convert_lod :: proc(l: ^unreal.Mesh_Lod, name: string, skinned: bool) -> model.Mesh {
	n := len(l.positions)
	mesh := model.Mesh {
		name      = name,
		positions = make([][3]f32, n),
		indices   = make([]u32, len(l.indices)),
	}
	for p, i in l.positions {
		q := to_sbox_position(p)
		mesh.positions[i] = skinned ? turn_point(q) : q
	}
	if len(l.normals) == n {
		mesh.normals = make([][3]f32, n)
		for v, i in l.normals {
			q := linalg.normalize0(to_sbox_direction(v))
			mesh.normals[i] = skinned ? turn_point(q) : q
		}
	}
	if len(l.uvs) > 0 && len(l.uvs[0]) == n {
		mesh.uvs = make([][2]f32, n)
		copy(mesh.uvs, l.uvs[0])
	}
	if len(l.colors) == n && !all_white(l.colors) {
		mesh.colors = make([][4]f32, n)
		for c, i in l.colors {
			mesh.colors[i] = {to_linear(c.r), to_linear(c.g), to_linear(c.b), f32(c.a) / 255}
		}
	}
	if skinned && len(l.joints) == n && len(l.weights) == n {
		mesh.joints = make([][4]u16, n)
		mesh.weights = make([][4]f32, n)
		for k in 0 ..< n {
			mesh.joints[k], mesh.weights[k] = strongest_four(l.joints[k], l.weights[k])
		}
	}
	copy(mesh.indices, l.indices)
	parts := make([dynamic]model.Mesh_Part, 0, len(l.sections))
	for s in l.sections {
		if s.count <= 0 {
			continue
		}
		append(&parts, model.Mesh_Part{first = s.first * 3, count = s.count * 3, material = s.material})
	}
	if len(parts) == 0 && len(mesh.indices) > 0 {
		append(&parts, model.Mesh_Part{first = 0, count = len(mesh.indices), material = 0})
	}
	mesh.parts = parts[:]
	return mesh
}

@(private)
all_white :: proc(colors: [][4]u8) -> bool {
	for c in colors {
		if c != {255, 255, 255, 255} {
			return false
		}
	}
	return true
}

@(private)
to_linear :: proc(c: u8) -> f32 {
	v := f32(c) / 255
	return v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4)
}

// Unreal keeps up to eight influences, strongest first; s&box takes four.
@(private)
strongest_four :: proc(joints: [8]u16, weights: [8]f32) -> (j: [4]u16, w: [4]f32) {
	order: [8]int = {0, 1, 2, 3, 4, 5, 6, 7}
	for a in 1 ..< 8 {
		for b := a; b > 0 && weights[order[b]] > weights[order[b - 1]]; b -= 1 {
			order[b], order[b - 1] = order[b - 1], order[b]
		}
	}
	total: f32
	for k in 0 ..< 4 {
		j[k] = joints[order[k]]
		w[k] = max(weights[order[k]], 0)
		total += w[k]
	}
	if total > 0 {
		w /= total
	} else {
		w = {1, 0, 0, 0}
	}
	return
}

// The thinnest a collision box is made (inches): Unreal keeps a plane's box
// flat, which s&box cannot build a hull from.
COLLISION_BOX_MIN :: 0.5

// Unreal's simple collision as s&box shapes (s&box's space and inches): a
// box (at least COLLISION_BOX_MIN thick), sphere or capsule as it is, each
// convex piece as a hull.
convert_collision :: proc(c: unreal.Mesh_Collision, allocator := context.allocator) -> []domain.Collision_Shape {
	context.allocator = allocator
	shapes := make([dynamic]domain.Collision_Shape)
	for b in c.boxes {
		q := to_sbox_rotation(b.rotation)
		size := b.size * INCHES_PER_CENTIMETRE
		append(&shapes, domain.Collision_Shape{kind = .Box, origin = to_sbox_position(b.center), axes = linalg.matrix3_from_quaternion_f32(q), dimensions = {max(size.x, COLLISION_BOX_MIN), max(size.y, COLLISION_BOX_MIN), max(size.z, COLLISION_BOX_MIN)}, material = -1})
	}
	for s in c.spheres {
		p := to_sbox_position(s.center)
		append(&shapes, domain.Collision_Shape{kind = .Sphere, point0 = p, point1 = p, radius = s.radius * INCHES_PER_CENTIMETRE, material = -1})
	}
	for s in c.capsules {
		q := to_sbox_rotation(s.rotation)
		axis := linalg.quaternion128_mul_vector3(q, [3]f32{0, 0, 1}) * (s.length * 0.5 * INCHES_PER_CENTIMETRE)
		p := to_sbox_position(s.center)
		append(&shapes, domain.Collision_Shape{kind = .Capsule, point0 = p - axis, point1 = p + axis, radius = s.radius * INCHES_PER_CENTIMETRE, material = -1})
	}
	for piece in c.convex {
		points := make([][3]f64, len(piece), context.temp_allocator)
		for p, i in piece {
			q := to_sbox_position(p)
			points[i] = {f64(q.x), f64(q.y), f64(q.z)}
		}
		hull := domain.convex_hull(points, 255, context.temp_allocator)
		if len(hull.points) < 4 {
			continue
		}
		hp := make([][3]f32, len(hull.points))
		for p, i in hull.points {
			hp[i] = {f32(p.x), f32(p.y), f32(p.z)}
		}
		tris := make([][3]u32, len(hull.triangles))
		copy(tris, hull.triangles)
		append(&shapes, domain.Collision_Shape{kind = .Hull, points = hp, triangles = tris, material = -1})
	}
	return shapes[:]
}

// ModelDoc's switch threshold for a level Unreal shows at a screen size
// (the share of the screen's height the bounds cover): ModelDoc switches
// once one pixel covers threshold/50 inches, on a 1080-pixel-high screen.
screen_threshold :: proc(screen_size, radius: f32) -> f32 {
	if screen_size <= 0 || radius <= 0 {
		return 0
	}
	t := 100 * radius / (screen_size * 1080)
	return f32(math.round(f64(t) * 10) / 10)
}

// A sequence onto a model's skeleton (s&box's space, convert_skeleton's):
// each model bone takes the sequence's bone of its name, mirrored and in
// inches, a root turned as the model's is; a bone the sequence lacks keeps
// its rest pose. Scale is left out (s&box's clips carry none).
convert_anim :: proc(a: ^unreal.Anim_File, skeleton: model.Skeleton, allocator := context.allocator) -> (clip: model.Clip, matched: int) {
	context.allocator = allocator
	n := len(skeleton.bones)
	frames := max(a.frames, 1)
	clip = {
		name         = a.name,
		fps          = a.fps,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}
	source := make([]int, n, context.temp_allocator)
	by_name := make(map[string]int, len(a.bones), context.temp_allocator)
	for b, i in a.bones {
		by_name[b.name] = i
	}
	for b, i in skeleton.bones {
		source[i] = by_name[b.name] or_else -1
		if source[i] >= 0 {
			matched += 1
		}
	}
	m := len(a.bones)
	for f in 0 ..< frames {
		for b, i in skeleton.bones {
			k := f * n + i
			clip.scales[k] = {1, 1, 1}
			s := source[i]
			if s < 0 || a.frames == 0 {
				clip.translations[k] = b.rest.translation
				clip.rotations[k] = b.rest.rotation
				continue
			}
			t := to_sbox_position(a.positions[f * m + s])
			q := to_sbox_rotation(a.rotations[f * m + s])
			if b.parent < 0 {
				t = turn_point(t)
				q = CHARACTER_TURN * q
			}
			clip.translations[k] = t
			clip.rotations[k] = q
		}
	}
	return
}
