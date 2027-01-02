// A rig's mesh as the software renderer (raster) draws it: every mesh in one
// list of corners with its materials' colours and textures, posed on the CPU.
// The app's previews, its screenshots and the films of `anim film` all draw
// this one.
package usecases

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../domain"
import "../gui/raster"

Drawn_Mesh :: struct {
	// The source's meshes, or a stand-in body for a file without any.
	meshes:       []domain.Mesh,
	stand_in:     bool,
	// Whether some vertex follows each bone (every bone for a stand-in body
	// or meshes without skin): helpers and IK targets do not, and are drawn
	// only when they play a role or the bone picker points at them.
	weighted:     []bool,
	// Every mesh's vertices one after another: at rest, and posed.
	rest_positions: [][3]f32,
	rest_normals: [][3]f32,
	positions:    [][3]f32,
	normals:      [][3]f32,
	uvs:          [][2]f32,
	// Each vertex's colour from its material, before light (negative for a
	// part without one); whether its material shows both faces (its normal
	// then turns to the viewer).
	tints:        [][4]f32,
	two_sided:    []bool,
	triangles:    [][3]i32,
	// Each triangle's material in materials; the last is the plain one for
	// parts without a material.
	triangle_material: []u16,
	materials:    []raster.Material,
	textures:     []raster.Texture,
	// Each vertex on screen with its depth, and lit, for the rasterizer.
	projected:    [][3]f32,
	lit:          [][4]f32,
}

// Lays out a source's meshes at rest and makes its textures; rest has the
// bones' places at rest.
drawn_mesh :: proc(source: ^Retarget_Source, rest: [][3]f32, allocator := context.allocator) -> (view: Drawn_Mesh) {
	context.allocator = allocator
	n := len(source.skeleton.bones)
	view.meshes, view.stand_in = source.meshes, false
	vertex_count := 0
	for mesh in source.meshes {
		vertex_count += len(mesh.positions)
	}
	if vertex_count == 0 && n > 1 {
		view.meshes, view.stand_in = stand_in_body(source.skeleton, rest, stand_in_bones(source^)), true
	}
	view.weighted = make([]bool, n)
	skinned := false
	for mesh in view.meshes {
		if view.stand_in || len(mesh.joints) != len(mesh.positions) || len(mesh.weights) != len(mesh.positions) {
			continue
		}
		for joints, v in mesh.joints {
			for j, k in joints {
				if mesh.weights[v][k] > 0 && int(j) < n {
					view.weighted[j], skinned = true, true
				}
			}
		}
	}
	if !skinned {
		slice.fill(view.weighted, true)
	}
	vertex_count = 0
	triangle_count := 0
	for mesh in view.meshes {
		vertex_count += len(mesh.positions)
		triangle_count += len(mesh.indices) / 3
	}
	view.rest_positions = make([][3]f32, vertex_count)
	view.rest_normals = make([][3]f32, vertex_count)
	view.positions = make([][3]f32, vertex_count)
	view.normals = make([][3]f32, vertex_count)
	view.uvs = make([][2]f32, vertex_count)
	view.tints = make([][4]f32, vertex_count)
	view.two_sided = make([]bool, vertex_count)
	view.projected = make([][3]f32, vertex_count)
	view.lit = make([][4]f32, vertex_count)
	view.triangles = make([][3]i32, triangle_count)
	view.triangle_material = make([]u16, triangle_count)

	// The materials as the rasterizer draws them, and a plain one last.
	view.textures = make([]raster.Texture, len(source.images))
	for image, i in source.images {
		view.textures[i] = raster.texture_make(image.pixels, image.width, image.height)
	}
	plain := len(source.materials)
	view.materials = make([]raster.Material, plain + 1)
	for m, i in source.materials {
		out := &view.materials[i]
		if m.texture >= 0 && m.texture < len(view.textures) && len(view.textures[m.texture].levels) > 0 {
			out.texture = &view.textures[m.texture]
		}
		#partial switch m.alpha {
		case .Mask:
			out.blend, out.cutoff = .Mask, m.alpha_cutoff
		case .Blend:
			out.blend = .Blend
		}
		out.two_sided = m.double_sided
	}

	base, tri := 0, 0
	for mesh in view.meshes {
		count := len(mesh.positions)
		copy(view.rest_positions[base:], mesh.positions)
		if len(mesh.uvs) == count {
			copy(view.uvs[base:], mesh.uvs)
		}
		for &tint in view.tints[base:][:count] {
			tint = {-1, -1, -1, 1}
		}
		if len(mesh.normals) == count {
			copy(view.rest_normals[base:], mesh.normals)
		} else {
			smooth_normals(view.rest_positions[base:][:count], mesh.indices, view.rest_normals[base:][:count])
		}
		// Faces wound against their normals (a mirrored export) turn round,
		// so culling keeps the outside.
		flip := len(mesh.normals) == count && wound_inside_out(mesh)
		parts := mesh.parts
		whole := [1]domain.Mesh_Part{{first = 0, count = len(mesh.indices), material = -1}}
		if len(parts) == 0 {
			parts = whole[:]
		}
		for part in parts {
			material := plain
			tint := [4]f32{-1, -1, -1, 1}
			two_sided := false
			if part.material >= 0 && part.material < plain {
				material = part.material
				tint = source.materials[material].base_color
				two_sided = source.materials[material].double_sided
			}
			last := min(part.first + part.count, len(mesh.indices))
			for i := part.first; i + 2 < last; i += 3 {
				corners := [3]i32{i32(base) + i32(mesh.indices[i]), i32(base) + i32(mesh.indices[i + 1]), i32(base) + i32(mesh.indices[i + 2])}
				if int(max(corners[0], corners[1], corners[2])) >= base + count {
					continue
				}
				if flip {
					corners[1], corners[2] = corners[2], corners[1]
				}
				view.triangles[tri] = corners
				view.triangle_material[tri] = u16(material)
				for c in corners {
					view.tints[c] = tint
					view.two_sided[c] = two_sided
				}
				tri += 1
			}
		}
		base += count
	}
	view.triangles = view.triangles[:tri]
	view.triangle_material = view.triangle_material[:tri]
	copy(view.positions, view.rest_positions)
	copy(view.normals, view.rest_normals)
	return
}

// Whether most of a mesh's faces are wound clockwise against the normals its
// file gives, by area.
@(private = "file")
wound_inside_out :: proc(mesh: domain.Mesh) -> bool {
	agree: f32
	for i := 0; i + 2 < len(mesh.indices); i += 3 {
		a, b, c := mesh.indices[i], mesh.indices[i + 1], mesh.indices[i + 2]
		if int(max(a, b, c)) >= len(mesh.positions) {
			continue
		}
		face := linalg.cross(mesh.positions[b] - mesh.positions[a], mesh.positions[c] - mesh.positions[a])
		agree += linalg.dot(face, mesh.normals[a] + mesh.normals[b] + mesh.normals[c])
	}
	return agree < 0
}

// The bones a stand-in body shows, each by the line from its parent. A
// humanoid's are those that lead to a role or hang from one (finger tips, a held
// weapon), below the bone they all hang from: the line down to a root on the
// floor and the targets of hand and foot IK are no part of a body, not those that
// hang from a hand either. Of any other creature it is every bone.
@(private = "file")
stand_in_bones :: proc(source: Retarget_Source) -> []bool {
	bones := source.skeleton.bones
	body := make([]bool, len(bones), context.temp_allocator)
	mapping, _ := domain.detect_mapping(source.skeleton, nil)
	if retarget_profile(source, mapping, context.temp_allocator).kind != .Humanoid {
		slice.fill(body, true)
		return body
	}
	// How many of the roles' bones each bone has at or under it, and whether it
	// is at or under one. Parents come before their children.
	roles := make([]int, len(bones), context.temp_allocator)
	under := make([]bool, len(bones), context.temp_allocator)
	total := 0
	for bone in mapping.bones {
		if bone >= 0 && !under[bone] {
			roles[bone], under[bone] = 1, true
			total += 1
		}
	}
	if total == 0 {
		slice.fill(body, true)
		return body
	}
	#reverse for bone, i in bones {
		if bone.parent >= 0 {
			roles[bone.parent] += roles[i]
		}
	}
	for bone, i in bones {
		hangs := bone.parent >= 0 && under[bone.parent] && (roles[i] > 0 || !ik_named(bone.name))
		under[i] ||= hangs
		body[i] = hangs || roles[i] > 0 && roles[i] < total
	}
	return body
}

// Whether a word of a bone's name says it is for IK: hand_R_to_L_ikrule.
@(private = "file")
ik_named :: proc(name: string) -> bool {
	rest := strings.to_lower(name, context.temp_allocator)
	for word in strings.split_multi_iterate(&rest, {"_", "-", ".", ":", " "}) {
		if word == "ik" || word == "ikrule" {
			return true
		}
	}
	return false
}

// A body for a file with a skeleton and no mesh (a BVH, a clip exported
// without its skin): a capsule along each bone, moving rigidly with it, as
// thick as the bone is long within limits set by the skeleton's size. Bones
// that are not in body get none.
@(private = "file")
stand_in_body :: proc(skeleton: domain.Skeleton, joints: [][3]f32, body: []bool) -> []domain.Mesh {
	SIDES :: 8
	lo, hi := joints[0], joints[0]
	for p in joints {
		lo, hi = linalg.min(lo, p), linalg.max(hi, p)
	}
	size := max(linalg.length(hi - lo), 1e-3)
	segments := 0
	for bone, i in skeleton.bones {
		if bone.parent >= 0 && body[i] && linalg.length(joints[i] - joints[bone.parent]) > size * 0.004 {
			segments += 1
		}
	}
	mesh := domain.Mesh {
		name      = "stand-in body",
		positions = make([][3]f32, segments * (SIDES * 2 + 2)),
		normals   = make([][3]f32, segments * (SIDES * 2 + 2)),
		joints    = make([][4]u16, segments * (SIDES * 2 + 2)),
		weights   = make([][4]f32, segments * (SIDES * 2 + 2)),
		indices   = make([]u32, segments * SIDES * 4 * 3),
	}
	v, k := 0, 0
	for bone, i in skeleton.bones {
		if bone.parent < 0 || !body[i] {
			continue
		}
		a, b := joints[bone.parent], joints[i]
		axis := b - a
		length := linalg.length(axis)
		if length <= size * 0.004 {
			continue
		}
		axis /= length
		radius := clamp(length * 0.16, size * 0.008, size * 0.035)
		side := linalg.normalize(linalg.cross(axis, abs(axis.y) < 0.9 ? [3]f32{0, 1, 0} : [3]f32{1, 0, 0}))
		other := linalg.cross(axis, side)
		first := v
		for end in 0 ..< 2 {
			at := end == 0 ? a : b
			for s in 0 ..< SIDES {
				angle := f32(s) / SIDES * math.TAU
				out := side * math.cos(angle) + other * math.sin(angle)
				mesh.positions[v] = at + out * radius
				mesh.normals[v] = out
				v += 1
			}
		}
		// Rounded ends: a point a radius beyond each joint.
		mesh.positions[v], mesh.normals[v] = a - axis * radius, -axis
		mesh.positions[v + 1], mesh.normals[v + 1] = b + axis * radius, axis
		tip_a, tip_b := u32(v), u32(v + 1)
		v += 2
		for j in first ..< v {
			mesh.joints[j], mesh.weights[j] = {u16(bone.parent), 0, 0, 0}, {1, 0, 0, 0}
		}
		for s in 0 ..< SIDES {
			p0, p1 := u32(first + s), u32(first + (s + 1) % SIDES)
			q0, q1 := p0 + SIDES, p1 + SIDES
			// Counter-clockwise seen from outside.
			faces := [4][3]u32{{p0, p1, q1}, {p0, q1, q0}, {tip_a, p1, p0}, {tip_b, q0, q1}}
			for f in faces {
				mesh.indices[k], mesh.indices[k + 1], mesh.indices[k + 2] = f[0], f[1], f[2]
				k += 3
			}
		}
	}
	meshes := make([]domain.Mesh, 1)
	meshes[0] = mesh
	return meshes
}

// Normals for a mesh whose file has none: each vertex the sum of its
// triangles' area-weighted normals.
@(private = "file")
smooth_normals :: proc(positions: [][3]f32, indices: []u32, normals: [][3]f32) {
	for i := 0; i + 2 < len(indices); i += 3 {
		a, b, c := indices[i], indices[i + 1], indices[i + 2]
		if int(max(a, b, c)) >= len(positions) {
			continue
		}
		n := linalg.cross(positions[b] - positions[a], positions[c] - positions[a])
		normals[a] += n
		normals[b] += n
		normals[c] += n
	}
	for &n in normals {
		n = linalg.normalize0(n)
	}
}

// Skins the meshes: skin has what each bone does to a vertex at rest.
drawn_skin :: proc(view: ^Drawn_Mesh, skin: []matrix[4, 4]f32) {
	base := 0
	for mesh in view.meshes {
		count := len(mesh.positions)
		if len(mesh.joints) != count || len(mesh.weights) != count {
			copy(view.positions[base:], view.rest_positions[base:][:count])
			copy(view.normals[base:], view.rest_normals[base:][:count])
			base += count
			continue
		}
		for v in 0 ..< count {
			p := view.rest_positions[base + v]
			n := view.rest_normals[base + v]
			sum_p, sum_n: [3]f32
			total: f32
			for k in 0 ..< 4 {
				w := mesh.weights[v][k]
				j := int(mesh.joints[v][k])
				if w <= 0 || j >= len(skin) {
					continue
				}
				m := skin[j]
				sum_p += w * (m * [4]f32{p.x, p.y, p.z, 1}).xyz
				sum_n += w * (m * [4]f32{n.x, n.y, n.z, 0}).xyz
				total += w
			}
			if total > 0 {
				view.positions[base + v] = sum_p / total
				view.normals[base + v] = linalg.normalize0(sum_n)
			} else {
				view.positions[base + v] = p
				view.normals[base + v] = n
			}
		}
		base += count
	}
}

// Places and lights every vertex for a camera: its rows are right, up and
// towards the viewer, origin is where look falls in the image, scale its pixels
// a unit. plain colours the parts without a material, over what every part
// when its alpha is more than 0.
drawn_project :: proc(view: ^Drawn_Mesh, rows: [3][3]f32, origin: [2]f32, scale: f32, look: [3]f32, plain: [4]f32, over := [4]f32{}) {
	for p, i in view.positions {
		d := p - look
		view.projected[i] = {origin.x + linalg.dot(rows[0], d) * scale, origin.y - linalg.dot(rows[1], d) * scale, linalg.dot(rows[2], d)}
		n := view.normals[i]
		facing := [3]f32{linalg.dot(rows[0], n), linalg.dot(rows[1], n), linalg.dot(rows[2], n)}
		if view.two_sided[i] && facing.z < 0 {
			// The back of a two-sided surface is lit as its front.
			facing = -facing
		}
		tint := view.tints[i]
		if tint.r < 0 {
			tint = plain
		}
		if over.a > 0 {
			tint = {over.r, over.g, over.b, tint.a}
		}
		view.lit[i] = studio_light(facing, tint)
	}
}

// What raster.draw takes, once it is posed and projected.
drawn_raster :: proc(view: ^Drawn_Mesh) -> raster.Mesh {
	return {
		screen    = view.projected,
		uv        = view.uvs,
		color     = view.lit,
		triangles = view.triangles,
		material  = view.triangle_material,
		materials = view.materials,
	}
}

LIGHT_DIRECTION :: [3]f32{-0.36, 0.56, 0.74}

// Linear light. A soft overhead key, sky fill and a cool grazing reflection.
// Shade vertices, not fragments; the rasterizer interpolates before sRGB.
studio_light :: #force_inline proc(n: [3]f32, tint: [4]f32) -> [4]f32 {
	key := max(0, linalg.dot(n, LIGHT_DIRECTION))
	sky := 0.27 + 0.11 * n.y + 0.78 * key
	rim := 1 - min(abs(n.z), 1)
	rim *= rim * rim
	spec := max(0, linalg.dot(n, [3]f32{-0.193, 0.30, 0.934}))
	spec *= spec
	spec *= spec
	spec *= spec
	spec = spec * spec * 0.095
	return {
		tint.r * sky + 0.048 * rim + spec,
		tint.g * (sky + 0.02) + 0.095 * rim + spec,
		tint.b * (sky + 0.05) + 0.175 * rim + spec,
		tint.a,
	}
}

// The axes a model is looked at along, from its body profile, or from its up
// axis when that has none. They turn, never mirror: left is up × forward even
// when the profile's is the other way (a mirrored rig).
drawn_axes :: proc(source: ^Retarget_Source, profile: domain.Body_Profile) -> (up, forward, left: [3]f32) {
	up, forward = profile.up, profile.forward
	if linalg.length2(up) < 0.5 || linalg.length2(forward) < 0.5 {
		switch source.skeleton.up_axis {
		case .Y:
			up, forward = {0, 1, 0}, {0, 0, 1}
		case .Z:
			up, forward = {0, 0, 1}, {1, 0, 0}
		case .X:
			up, forward = {1, 0, 0}, {0, 0, 1}
		}
	}
	return up, forward, linalg.normalize0(linalg.cross(up, forward))
}
