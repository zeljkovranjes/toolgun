package domain

import "../formats/model"

@(private)
remapped_uv_sets :: proc(sets: []model.UV_Set, corners: int) -> []model.UV_Set {
	if len(sets) == 0 {
		return nil
	}
	out := make([]model.UV_Set, len(sets))
	for set, i in sets {
		out[i] = {set.name, make([][2]f32, corners)}
	}
	return out
}

// Both the vertex fetch reorder and scan splitting change control point
// indices. A negative destination means that point went to the other part.
@(private)
remap_morphs :: proc(morphs: []model.Morph, remap: []i32, count: int) -> []model.Morph {
	if len(morphs) == 0 {
		return nil
	}
	out := make([]model.Morph, len(morphs))
	for m, i in morphs {
		o := &out[i]
		o.name = m.name
		o.deltas = make([][3]f32, count)
		if len(m.normal_deltas) > 0 {
			o.normal_deltas = make([][3]f32, count)
		}
		for to, from in remap {
			if to >= 0 {
				o.deltas[to] = m.deltas[from]
				if o.normal_deltas != nil {
					o.normal_deltas[to] = m.normal_deltas[from]
				}
			}
		}
	}
	return out
}

// Odin port of meshoptimizer v1.3, meshopt_optimizeVertexCacheFifo and
// meshopt_optimizeVertexFetchRemap. See meshoptimizer.LICENSE.
// Keep the original face number, not just the three point indices: UV seams,
// colours and hard normals belong to corners, not to control points.
@(private = "file")
Meshopt_Vertex :: struct {
	live, offset, stamp: int,
}

@(private = "file")
meshopt_fifo :: proc(indices: []i32, faces: []int, vertices: []Meshopt_Vertex, adjacent, stack: []int, emitted: []bool) {
	CACHE :: 16
	for v in indices {
		vertices[v] = {}
	}
	for v in indices {
		vertices[v].live += 1
	}
	// Allocate adjacency lists only for vertices used in this material run.
	end := 0
	for v in indices {
		if vertices[v].offset == 0 {
			end += vertices[v].live
			vertices[v].offset = end
		}
	}
	for i := len(indices) - 1; i >= 0; i -= 1 {
		v := &vertices[indices[i]]
		v.offset -= 1
		adjacent[v.offset] = i / 3
	}
	clock, top, cursor, written := CACHE + 1, 0, 0, 0
	current := int(indices[0])
	for written < len(faces) {
		first := top
		vertex := vertices[current]
		// A previous fan may already have emitted some of these triangles.
		for i := vertex.offset; vertices[current].live > 0; i += 1 {
			face := adjacent[i]
			if emitted[face] {
				continue
			}
			emitted[face] = true
			faces[written] = face
			written += 1
			for index in indices[face * 3:][:3] {
				stack[top] = int(index)
				top += 1
				v := &vertices[index]
				v.live -= 1
				if clock - v.stamp > CACHE {
					v.stamp = clock
					clock += 1
				}
			}
		}
		// Prefer the oldest cached vertex that will survive its whole fan.
		current = -1
		best := -1
		for index in stack[first:top] {
			v := vertices[index]
			age := clock - v.stamp
			priority := 2 * v.live + age <= CACHE ? age : 0
			if v.live > 0 && priority > best {
				current, best = index, priority
			}
		}
		for current < 0 && top > 0 {
			top -= 1
			if vertices[stack[top]].live > 0 {
				current = stack[top]
			}
		}
		for current < 0 && cursor < len(indices) {
			if vertices[indices[cursor]].live > 0 {
				current = int(indices[cursor])
			}
			cursor += 1
		}
	}
}

// Export-only copies. Preserve material boundaries, blend order, winding and
// unreferenced control points. The live wizard still indexes the original mesh.
rig_meshopt :: proc(character: ^Rig_Character, rig: ^Rig_Generated) -> (out: Rig_Character, skin: Rig_Generated) {
	context.allocator = context.temp_allocator
	out, skin = character^, rig^
	out.meshes = make([]Rig_Mesh_Part, len(character.meshes))
	skin.weights = make(Rig_Weights, len(rig.weights))
	// Source influences are not the generated skin and no longer index this copy.
	out.existing_skin, out.has_existing_skin = nil, false
	for m, part in character.meshes {
		dst := &out.meshes[part]
		dst^ = m
		n := len(m.vertices)
		indices := m.triangles
		order := make([]int, len(indices) / 3)
		vertices := make([]Meshopt_Vertex, n)
		adjacent, stack := make([]int, len(indices)), make([]int, len(indices))
		emitted := make([]bool, len(order))
		for start := 0; start < len(order); {
			end := len(order)
			material: i32 = -1
			if len(m.triangle_materials) != 0 {
				material = m.triangle_materials[start]
				end = start + 1
				for end < len(order) && m.triangle_materials[end] == material {
					end += 1
				}
			}
			if end == start + 1 || material >= 0 && int(material) < len(character.materials) && character.materials[material].translucent {
				for f in start ..< end {
					order[f] = f
				}
			} else {
				meshopt_fifo(indices[start * 3:end * 3], order[start:end], vertices, adjacent, stack, emitted[start:end])
				for &face in order[start:end] {
					face += start
				}
			}
			start = end
		}
		dst.vertices = make([][3]f32, n)
		dst.triangles = make([]i32, len(indices))
		dst.corner_normals = make([][3]f32, len(m.corner_normals))
		dst.uv_sets = remapped_uv_sets(m.uv_sets, len(indices))
		dst.corner_colors = make([][4]f32, len(m.corner_colors))
		skin.weights[part] = make([][]Rig_Influence, n)
		remap := make([]i32, n)
		next := 0
		for face, i in order {
			for k in 0 ..< 3 {
				from, to := face * 3 + k, i * 3 + k
				v := indices[from]
				if remap[v] == 0 {
					next += 1
					remap[v] = i32(next)
				}
				dst.triangles[to] = remap[v] - 1
				if len(m.corner_normals) > 0 {
					dst.corner_normals[to] = m.corner_normals[from]
				}
				for set, j in m.uv_sets {
					dst.uv_sets[j].values[to] = set.values[from]
				}
				if len(m.corner_colors) > 0 {
					dst.corner_colors[to] = m.corner_colors[from]
				}
			}
		}
		for index, v in remap {
			to := int(index) - 1
			if index == 0 {
				to = next
				next += 1
			}
			remap[v] = i32(to)
			dst.vertices[to] = m.vertices[v]
			skin.weights[part][to] = rig.weights[part][v]
		}
		dst.morphs = remap_morphs(m.morphs, remap, n)
	}
	return
}
