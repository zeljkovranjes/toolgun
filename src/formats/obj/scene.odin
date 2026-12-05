package obj

import "core:slice"

import "../model"

// An OBJ read as a scene, as the other readers give one: each group an
// indexed mesh (corners with the same point, normal and UV share a vertex),
// its triangles grouped by material, no bones; centimetres, Y up (read
// turns a Z-up file).
scene_of :: proc(c: model.Imported_Character, allocator := context.allocator) -> model.Scene {
	context.allocator = allocator
	materials := make([]model.Material, len(c.materials))
	textures := make([dynamic]model.Texture_Source)
	for m, i in c.materials {
		color := [3]f32{1, 1, 1}
		if f, has := m.color_factor.?; has {
			color = f
		}
		out := model.Material {
			name         = m.name,
			base_color   = {color.x, color.y, color.z, m.opacity_factor > 0 ? m.opacity_factor : 1},
			texture      = -1,
			alpha        = m.alpha_test ? .Mask : m.translucent ? .Blend : .Opaque,
			alpha_cutoff = m.alpha_cutoff,
			double_sided = m.double_sided,
		}
		if m.color_texture != "" {
			out.texture = len(textures)
			append(&textures, model.Texture_Source{path = m.color_texture})
		}
		materials[i] = out
	}
	meshes := make([]model.Mesh, len(c.meshes))
	Key :: struct {
		point:  i32,
		normal: [3]f32,
		uv:     [2]f32,
		color:  [4]f32,
	}
	for m, mi in c.meshes {
		corners := len(m.triangles)
		has_normals := len(m.corner_normals) == corners
		has_uvs := len(m.corner_uvs) == corners
		has_colors := len(m.corner_colors) == corners
		seen := make(map[Key]u32, corners, context.temp_allocator)
		positions := make([dynamic][3]f32, 0, len(m.vertices))
		normals := make([dynamic][3]f32, 0, has_normals ? len(m.vertices) : 0)
		uvs := make([dynamic][2]f32, 0, has_uvs ? len(m.vertices) : 0)
		colors := make([dynamic][4]f32, 0, has_colors ? len(m.vertices) : 0)
		vertex := make([]u32, corners, context.temp_allocator)
		for k in 0 ..< corners {
			key := Key {
				point = m.triangles[k],
			}
			if has_normals {
				key.normal = m.corner_normals[k]
			}
			if has_uvs {
				key.uv = m.corner_uvs[k]
			}
			if has_colors {
				key.color = m.corner_colors[k]
			}
			v, found := seen[key]
			if !found {
				v = u32(len(positions))
				seen[key] = v
				append(&positions, m.vertices[m.triangles[k]])
				if has_normals {
					append(&normals, key.normal)
				}
				if has_uvs {
					// Lower-left origin in the file, rows top-down here.
					append(&uvs, [2]f32{key.uv.x, 1 - key.uv.y})
				}
				if has_colors {
					append(&colors, key.color)
				}
			}
			vertex[k] = v
		}
		// Triangles grouped by material, in the order the materials come.
		triangle_count := corners / 3
		order := make([]int, triangle_count, context.temp_allocator)
		for &o, t in order {
			o = t
		}
		material_of :: proc(m: model.Corner_Mesh, t: int) -> i32 {
			return t < len(m.triangle_materials) ? m.triangle_materials[t] : -1
		}
		current := m
		context.user_ptr = &current
		slice.stable_sort_by(order, proc(a, b: int) -> bool {
			mesh := (^model.Corner_Mesh)(context.user_ptr)
			return material_of(mesh^, a) < material_of(mesh^, b)
		})
		indices := make([]u32, corners)
		parts := make([dynamic]model.Mesh_Part, 0, 4)
		for t, k in order {
			material := material_of(m, t)
			if len(parts) == 0 || parts[len(parts) - 1].material != int(material) {
				append(&parts, model.Mesh_Part{first = 3 * k, material = int(material)})
			}
			parts[len(parts) - 1].count += 3
			for j in 0 ..< 3 {
				indices[3 * k + j] = vertex[3 * t + j]
			}
		}
		meshes[mi] = {
			name      = m.name,
			positions = positions[:],
			normals   = normals[:],
			uvs       = uvs[:],
			colors    = colors[:],
			indices   = indices,
			parts     = parts[:],
		}
	}
	return {
		skeleton = {up_axis = .Y, unit_meters = c.source_unit_cm > 0 ? 0.01 : 0, unit_stated = true},
		meshes = meshes,
		materials = materials,
		textures = textures[:],
	}
}
