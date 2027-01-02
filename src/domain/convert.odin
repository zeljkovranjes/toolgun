// A file read by any reader made ready for any writer: Y up, +Z front, centimetres,
// bones with no scale of their own at rest, and names each used once.
package domain

import "core:fmt"
import "core:math/linalg"
import "core:strings"

import "../formats/model"

Convert_Format :: enum u8 {
	FBX,
	GLB,
	GLTF,
	BVH,
}

CONVERT_EXTENSIONS := [Convert_Format]string {
	.FBX  = ".fbx",
	.GLB  = ".glb",
	.GLTF = ".gltf",
	.BVH  = ".bvh",
}

CONVERT_NAMES := [Convert_Format]string {
	.FBX  = "FBX",
	.GLB  = "GLB",
	.GLTF = "glTF",
	.BVH  = "BVH",
}

convert_format_of :: proc(path: string) -> (Convert_Format, bool) {
	for extension, format in CONVERT_EXTENSIONS {
		if len(path) > len(extension) && strings.equal_fold(path[len(path) - len(extension):], extension) {
			return format, true
		}
	}
	return .FBX, false
}

Converted :: struct {
	character: Rig_Character,
	// The bones and each mesh's weights, empty for a mesh that has none.
	rig:       Rig_Generated,
	skeleton:  model.Skeleton,
	clips:     []model.Clip,
	// Bones or clips whose names were given twice or left out.
	renamed:   int,
}

// The front of a file with this axis up that does not state another.
usual_front :: proc(up: model.Up_Axis) -> [3]f32 {
	return up == .Z ? {0, -1, 0} : {0, 0, 1}
}

// The turn that stands a file with Y up and its front on +Z.
y_up_turn :: proc(skeleton: model.Skeleton) -> quaternion128 {
	up, front := up_vector(skeleton.up_axis), skeleton.front
	if front == 0 {
		front = usual_front(skeleton.up_axis)
	}
	side := linalg.cross(up, front)
	return linalg.quaternion_from_matrix3_f32(matrix[3, 3]f32{
		side.x, side.y, side.z,
		up.x, up.y, up.z,
		front.x, front.y, front.z,
	})
}

// Everything allocated is the caller's. The morph tracks and names of the
// clips are shared with them.
convert_scene :: proc(skeleton: model.Skeleton, meshes: []model.Mesh, clips: []model.Clip, name: string, allocator := context.allocator) -> (out: Converted, error: string) {
	context.allocator = allocator
	turn := y_up_turn(skeleton)
	unit := (skeleton.unit_meters > 0 ? skeleton.unit_meters : 0.01) * 100
	n := len(skeleton.bones)

	// The bones at rest, their scale taken into the lengths.
	source_rest := make([]model.Transform, n, context.temp_allocator)
	model.rest_world(skeleton, source_rest)
	world := make([]model.Transform, n, context.temp_allocator)
	bones := make([]model.Bone, n)
	rig_bones := make([]Rig_Bone, n)
	names := make(map[string]int, n, context.temp_allocator)
	for b, i in skeleton.bones {
		r := source_rest[i]
		world[i] = {model.rotate(turn, r.translation) * unit, linalg.normalize(turn * r.rotation), 1}
		if !rig_finite(world[i].translation) {
			return {}, fmt.aprintf("%s has no finite place at rest.", b.name)
		}
		bones[i] = {
			name   = convert_name(&names, b.name, "bone", &out.renamed),
			parent = b.parent,
			holder = b.holder,
			rest   = b.parent < 0 ? world[i] : model.transform_under(world[b.parent], world[i]),
		}
		bones[i].rest.rotation = linalg.normalize(bones[i].rest.rotation)
		bones[i].rest.scale = 1
		rig_bones[i] = {name = bones[i].name, parent = b.parent, position = world[i].translation, rotation = world[i].rotation, deform = true, holder = b.holder}
	}
	out.skeleton = {bones = bones, up_axis = .Y, unit_meters = 0.01, unit_stated = true}
	out.rig.bones = rig_bones

	// The clips, each bone's scale as it is against the rest.
	out.clips = make([]model.Clip, len(clips))
	clear(&names)
	posed := make([]model.Transform, n, context.temp_allocator)
	for clip, k in clips {
		c := &out.clips[k]
		c^ = clip
		c.name = convert_name(&names, clip.name, "animation", &out.renamed)
		c.translations = make([][3]f32, clip.frames * n)
		c.rotations = make([]quaternion128, clip.frames * n)
		c.scales = make([][3]f32, clip.frames * n)
		for f in 0 ..< clip.frames {
			for b, i in bones {
				at := f * n + i
				local := model.Transform{clip.translations[at], clip.rotations[at], clip.scales[at]}
				posed[i] = b.parent < 0 ? local : model.transform_mul(posed[b.parent], local)
			}
			for b, i in bones {
				at := f * n + i
				ratio := convert_ratio(posed[i].scale, source_rest[i].scale)
				p := model.Transform{model.rotate(turn, posed[i].translation) * unit, turn * posed[i].rotation, ratio}
				world[i] = p
				if b.parent >= 0 {
					p = model.transform_under(world[b.parent], p)
				}
				c.translations[at], c.rotations[at], c.scales[at] = p.translation, linalg.normalize(p.rotation), p.scale
				// Told apart from the rest only where they differ.
				if linalg.length(p.translation - b.rest.translation) < 1e-4 {
					c.translations[at] = b.rest.translation
				}
				if d := c.rotations[at] * conj(b.rest.rotation); abs(d.w) > 1 - 1e-9 && abs(d.x) + abs(d.y) + abs(d.z) < 1e-5 {
					c.rotations[at] = b.rest.rotation
				}
			}
		}
	}

	out.character.name = name
	out.character.source_up_axis, out.character.source_unit_cm, out.character.source_unit_stated = 1, 1, true
	out.character.meshes = make([]Rig_Mesh_Part, len(meshes))
	out.rig.weights = make(Rig_Weights, len(meshes))
	clear(&names)
	unused: int
	for m, i in meshes {
		out.character.meshes[i], out.rig.weights[i] = convert_mesh(m, turn, unit, n)
		for row in out.rig.weights[i] {
			for influence in row {
				// A mesh that hangs from it needs a bone there.
				for k := int(influence.bone); k >= 0 && bones[k].holder; k = bones[k].parent {
					bones[k].holder, rig_bones[k].holder = false, false
				}
			}
		}
		out.character.meshes[i].name = convert_name(&names, m.name, "mesh", &unused)
	}
	return out, ""
}

@(private = "file")
convert_ratio :: proc(scale, rest: [3]f32) -> (ratio: [3]f32) {
	for k in 0 ..< 3 {
		// A bone scaled away keeps a trace: no format takes a scale of 0.
		ratio[k] = abs(rest[k]) > 1e-9 ? max(scale[k] / rest[k], 1e-4) : 1
		if abs(ratio[k] - 1) < 1e-4 {
			ratio[k] = 1
		}
	}
	return
}

// A name not used yet: the writers tell bones apart by it.
@(private = "file")
convert_name :: proc(names: ^map[string]int, name, fallback: string, renamed: ^int) -> string {
	wanted := strings.trim_space(name) == "" ? fallback : name
	if wanted not_in names {
		renamed^ += wanted != name ? 1 : 0
		names[wanted] = 1
		return strings.clone(wanted)
	}
	renamed^ += 1
	for k := names[wanted]; ; k += 1 {
		next := fmt.tprintf("%s_%d", wanted, k)
		if next not_in names {
			names[wanted] = k + 1
			names[next] = 1
			return strings.clone(next)
		}
	}
}

// Vertices split only by their normal, UV or colour are one point again.
@(private = "file")
convert_mesh :: proc(m: model.Mesh, turn: quaternion128, unit: f32, bones: int) -> (part: Rig_Mesh_Part, rows: [][]Rig_Influence) {
	Key :: struct {
		position: [3]f32,
		joints:   [4]u16,
		weights:  [4]f32,
		morphs:   u64,
	}
	skinned := len(m.joints) == len(m.positions) && len(m.weights) == len(m.positions) && bones > 0
	points := make(map[Key]i32, len(m.positions), context.temp_allocator)
	point_of := make([]i32, len(m.positions), context.temp_allocator)
	kept := make([dynamic]int, 0, len(m.positions), context.temp_allocator)
	for p, i in m.positions {
		key := Key{position = p}
		if skinned {
			key.joints, key.weights = m.joints[i], m.weights[i]
		}
		for morph in m.morphs {
			for v in transmute([3]u32)morph.deltas[i] {
				key.morphs = (key.morphs ~ u64(v)) * 0x100000001b3
			}
		}
		point, seen := points[key]
		if !seen {
			point = i32(len(kept))
			points[key] = point
			append(&kept, i)
		}
		point_of[i] = point
	}
	part.kind = model.classify_mesh(m.name)
	part.vertices = make([][3]f32, len(kept))
	for from, i in kept {
		part.vertices[i] = model.rotate(turn, m.positions[from]) * unit
	}
	part.triangles = make([]i32, len(m.indices))
	for v, i in m.indices {
		part.triangles[i] = point_of[v]
	}
	if len(m.normals) == len(m.positions) {
		part.corner_normals = make([][3]f32, len(m.indices))
		for v, i in m.indices {
			part.corner_normals[i] = model.rotate(turn, m.normals[v])
		}
	}
	sets := make([dynamic]model.UV_Set)
	add_uvs :: proc(sets: ^[dynamic]model.UV_Set, uvs: [][2]f32, indices: []u32, vertices: int) {
		if len(uvs) != vertices {
			return
		}
		values := make([][2]f32, len(indices))
		for v, i in indices {
			values[i] = {uvs[v].x, 1 - uvs[v].y}
		}
		append(sets, model.UV_Set{values = values})
	}
	add_uvs(&sets, m.uvs, m.indices, len(m.positions))
	if len(sets) > 0 {
		for extra in m.extra_uvs {
			add_uvs(&sets, extra, m.indices, len(m.positions))
		}
	}
	part.uv_sets = sets[:]
	if len(m.colors) == len(m.positions) {
		part.corner_colors = make([][4]f32, len(m.indices))
		for v, i in m.indices {
			part.corner_colors[i] = m.colors[v]
		}
	}
	part.triangle_materials = make([]i32, len(m.indices) / 3)
	for &material in part.triangle_materials {
		material = -1
	}
	for p in m.parts {
		for t in p.first / 3 ..< (p.first + p.count) / 3 {
			part.triangle_materials[t] = i32(p.material)
		}
	}
	part.morphs = make([]model.Morph, len(m.morphs))
	for morph, k in m.morphs {
		to := &part.morphs[k]
		to.name = morph.name
		to.deltas = make([][3]f32, len(kept))
		for from, i in kept {
			to.deltas[i] = model.rotate(turn, morph.deltas[from]) * unit
		}
		if len(morph.normal_deltas) == len(m.positions) {
			to.normal_deltas = make([][3]f32, len(kept))
			for from, i in kept {
				to.normal_deltas[i] = model.rotate(turn, morph.normal_deltas[from])
			}
		}
	}
	if !skinned {
		return
	}
	rows = make([][]Rig_Influence, len(kept))
	for from, i in kept {
		total: f32
		count := 0
		for w, k in m.weights[from] {
			if w > 0 && int(m.joints[from][k]) < bones {
				total += w
				count += 1
			}
		}
		if count == 0 {
			// Nothing holds the point: it goes with the first bone.
			rows[i] = make([]Rig_Influence, 1)
			rows[i][0] = {0, 1}
			continue
		}
		rows[i] = make([]Rig_Influence, count)
		at := 0
		for w, k in m.weights[from] {
			if w > 0 && int(m.joints[from][k]) < bones {
				rows[i][at] = {i32(m.joints[from][k]), w / total}
				at += 1
			}
		}
	}
	return
}
