// Scans fused to their plinth (not in the library): a statue scanned on its
// base comes in as one surface, the base under the feet. Left in the body,
// the rig weights the base to a foot or the pelvis, which the validator
// rightly refuses as a distant region. A base is found from the body's
// horizontal cross sections, a wide flat slab under a sharp narrowing at
// its top, and split off into a mesh of its own that the rig holds still.
package domain

import "core:fmt"
import "core:math"

// The cross sections are taken this far apart, in heights, up to
// RIG_PLINTH_REACH.
@(private = "file")
RIG_PLINTH_STEP :: f32(.005)
// A base's top lies at most this high.
@(private = "file")
RIG_PLINTH_REACH :: f32(.25)
// A base is at least this wide (its section's area, in squared heights):
// two feet standing on the ground take about .016.
@(private = "file")
RIG_PLINTH_AREA :: f64(.03)

// The enclosed area of the body's cross section at height y (all contours
// together, holes taken off), from the segments the plane cuts out of each
// triangle, oriented by the triangle's facing (Green's theorem: no contour
// need be traced, which a scan's holes would break).
@(private = "file")
section_area :: proc(character: ^Rig_Character, y: f32) -> f64 {
	area: f64
	for m in character.meshes {
		if m.kind != .Body {
			continue
		}
		for t := 0; t + 2 < len(m.triangles); t += 3 {
			p := [3][3]f32{m.vertices[m.triangles[t]], m.vertices[m.triangles[t + 1]], m.vertices[m.triangles[t + 2]]}
			lo, hi := min(p[0].y, p[1].y, p[2].y), max(p[0].y, p[1].y, p[2].y)
			if y < lo || y >= hi {
				continue
			}
			crossing: [2][2]f32
			n := 0
			for k in 0 ..< 3 {
				a, b := p[k], p[(k + 1) % 3]
				if (a.y <= y) != (b.y <= y) && n < 2 {
					s := (y - a.y) / (b.y - a.y)
					crossing[n] = {a.x + (b.x - a.x) * s, a.z + (b.z - a.z) * s}
					n += 1
				}
			}
			if n != 2 {
				continue
			}
			normal := rig_cross(p[1] - p[0], p[2] - p[0])
			d := crossing[1] - crossing[0]
			// Run the segment with the surface's outside on its right.
			if d.y * normal.x - d.x * normal.z < 0 {
				crossing[0], crossing[1] = crossing[1], crossing[0]
			}
			area += .5 * (f64(crossing[0].x) * f64(crossing[1].y) - f64(crossing[1].x) * f64(crossing[0].y))
		}
	}
	return abs(area)
}

// Splits a statue's base off its body meshes into meshes of their own (kind
// Accessory, named "… plinth"); returns how many vertices it took (0 when
// there is no base) and, per mesh after the split, whether it is a base.
rig_plinth_separate :: proc(character: ^Rig_Character) -> (taken: int, plinth_meshes: []bool) {
	bottom, top := math.INF_F32, math.NEG_INF_F32
	for m in character.meshes {
		if m.kind == .Body {
			for p in m.vertices {
				bottom = min(bottom, p.y)
				top = max(top, p.y)
			}
		}
	}
	height := top - bottom
	if !(height > 0) {
		return
	}
	levels := int(RIG_PLINTH_REACH / RIG_PLINTH_STEP)
	areas := make([]f64, levels + 1, context.temp_allocator)
	for i in 1 ..= levels {
		areas[i] = section_area(character, bottom + height * RIG_PLINTH_STEP * f32(i))
	}
	base := max(areas[1], areas[2])
	if base < RIG_PLINTH_AREA * f64(height) * f64(height) {
		return
	}
	// The slab holds its area up to its top, then the feet (and whatever
	// else stands on it) take far less.
	narrow := -1
	for i in 2 ..= levels - 2 {
		if areas[i] >= base * .6 {
			continue
		}
		if areas[i] < base * .4 && areas[i + 1] < base * .4 && areas[i + 2] < base * .4 {
			narrow = i
		}
		break
	}
	if narrow < 0 {
		return
	}
	below, above := bottom + height * RIG_PLINTH_STEP * f32(narrow - 1), bottom + height * RIG_PLINTH_STEP * f32(narrow)
	for _ in 0 ..< 12 {
		middle := (below + above) * .5
		if section_area(character, middle) >= base * .5 {
			below = middle
		} else {
			above = middle
		}
	}
	cut := above + height * .002
	meshes := make([dynamic]Rig_Mesh_Part, 0, len(character.meshes) + 1)
	flags := make([dynamic]bool, 0, len(character.meshes) + 1, context.temp_allocator)
	for m in character.meshes {
		if m.kind != .Body {
			append(&meshes, m)
			append(&flags, false)
			continue
		}
		plinth := make([]bool, len(m.triangles) / 3, context.temp_allocator)
		count := 0
		for t := 0; t + 2 < len(m.triangles); t += 3 {
			a, b, c := m.vertices[m.triangles[t]], m.vertices[m.triangles[t + 1]], m.vertices[m.triangles[t + 2]]
			if (a.y + b.y + c.y) / 3 < cut {
				plinth[t / 3] = true
				count += 1
			}
		}
		if count == 0 || count == len(plinth) {
			append(&meshes, m)
			append(&flags, false)
			continue
		}
		body, base_part := split_mesh(m, plinth)
		base_part.name = fmt.aprintf("%s plinth", m.name)
		base_part.kind = .Accessory
		taken += len(base_part.vertices)
		append(&meshes, body, base_part)
		append(&flags, false, true)
	}
	if taken == 0 {
		return
	}
	if len(character.expressions) > 0 {
		// Each split inserts its base immediately after the original part.
		// Both parts use the same named controller, so bind it just once.
		indices := make([dynamic]int, 0, len(character.meshes), context.temp_allocator)
		for base, i in flags {
			if !base {
				append(&indices, i)
			}
		}
		for expression in character.expressions {
			for &bind in expression.binds {
				bind.mesh = indices[bind.mesh]
			}
		}
	}
	character.meshes = meshes[:]
	return taken, flags[:]
}

// A mesh's triangles split in two: those not taken, and those taken, each
// with the vertices and corner data they use.
@(private = "file")
split_mesh :: proc(m: Rig_Mesh_Part, take: []bool) -> (kept, taken: Rig_Mesh_Part) {
	part :: proc(m: Rig_Mesh_Part, take: []bool, want: bool) -> Rig_Mesh_Part {
		out := Rig_Mesh_Part{name = m.name, kind = m.kind}
		index := make([]i32, len(m.vertices), context.temp_allocator)
		for &i in index {
			i = -1
		}
		count := 0
		for t in take {
			if t == want {
				count += 1
			}
		}
		vertices := make([dynamic][3]f32, 0, count * 3 / 2)
		out.triangles = make([]i32, count * 3)
		if len(m.corner_normals) > 0 {
			out.corner_normals = make([][3]f32, count * 3)
		}
		if len(m.corner_uvs) > 0 {
			out.corner_uvs = make([][2]f32, count * 3)
		}
		if len(m.corner_colors) > 0 {
			out.corner_colors = make([][4]f32, count * 3)
		}
		if len(m.triangle_materials) > 0 {
			out.triangle_materials = make([]i32, count)
		}
		at := 0
		for t, f in take {
			if t != want {
				continue
			}
			for k in 0 ..< 3 {
				v := m.triangles[f * 3 + k]
				if index[v] < 0 {
					index[v] = i32(len(vertices))
					append(&vertices, m.vertices[v])
				}
				out.triangles[at * 3 + k] = index[v]
				if out.corner_normals != nil {
					out.corner_normals[at * 3 + k] = m.corner_normals[f * 3 + k]
				}
				if out.corner_uvs != nil {
					out.corner_uvs[at * 3 + k] = m.corner_uvs[f * 3 + k]
				}
				if out.corner_colors != nil {
					out.corner_colors[at * 3 + k] = m.corner_colors[f * 3 + k]
				}
			}
			if out.triangle_materials != nil {
				out.triangle_materials[at] = m.triangle_materials[f]
			}
			at += 1
		}
		out.vertices = vertices[:]
		out.morphs = remap_morphs(m.morphs, index, len(vertices))
		return out
	}
	return part(m, take, false), part(m, take, true)
}
