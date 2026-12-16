package domain

import "base:runtime"

// Keep just the correspondence between heat candidates, not their weights.
@(private)
Clothing_Contact :: struct {
	part:    i32,
	corners: [3]i32,
	bary:    [3]f32,
}

@(private = "file")
Clothing_Face :: struct {
	part, offset: i32,
	normal:       [3]f32,
}

// Open panels need not enclose a volume. Orient each area vector by the
// authored normals when available, otherwise use the triangle winding.
@(private = "file")
clothing_normal :: proc(m: ^Rig_Mesh_Part, k: int) -> [3]f32 {
	a, b, c := m.vertices[m.triangles[k]], m.vertices[m.triangles[k + 1]], m.vertices[m.triangles[k + 2]]
	n := rig_cross(b - a, c - a)
	if len(m.corner_normals) > 0 && rig_dot(n, m.corner_normals[k] + m.corner_normals[k + 1] + m.corner_normals[k + 2]) < 0 {
		n = -n
	}
	return n
}

// Like face_bvh_closest, but a back-facing sheet across a narrow gap must
// not hide the matching surface, even when the two touch. With no clothing
// normal the closest nondegenerate triangle wins.
@(private = "file")
clothing_nearest :: proc(tree: ^Face_Bvh, faces: []Clothing_Face, node: i32, point, normal: [3]f32, best: ^f32, hit: ^Clothing_Contact) {
	n := tree.nodes[node]
	if rig_distance_sq(point, rig_vclamp(point, n.low, n.high)) >= best^ {
		return
	}
	if n.count == 0 {
		clothing_nearest(tree, faces, n.left, point, normal, best, hit)
		clothing_nearest(tree, faces, n.left + 1, point, normal, best, hit)
		return
	}
	for t in tree.order[n.first:][:n.count] {
		face := faces[t]
		if face.normal == {} || rig_dot(normal, face.normal) < 0 {
			continue
		}
		tri := tree.triangles[t]
		q, bary := rig_closest_barycentric(point, tree.points[tri[0]], tree.points[tri[1]], tree.points[tri[2]])
		if d := rig_distance_sq(point, q); d < best^ && rig_finite(bary) {
			best^ = d
			hit^ = {face.part, tri - face.offset, bary}
		}
	}
}

// A garment may be tessellated more finely than its host. Index the body
// triangles once across all parts, so even a point far from every corner can
// bind to a sparse face. Do not let the host in turn copy the garment.
@(private)
clothing_contacts :: proc(h: ^Rig_Surface_Hugging, character: ^Rig_Character, reach: f32, allocator: runtime.Allocator) -> (handled: []bool) {
	meshes := character.meshes
	has_clothing := false
	count, bodies, body := 0, 0, 0
	for m, p in meshes {
		if m.kind == .Clothing && len(m.vertices) > 0 {
			has_clothing = true
		}
		if m.kind == .Body {
			count += len(m.triangles) / 3
			bodies += 1
			body = p
		}
	}
	if !has_clothing || count == 0 {
		return nil
	}
	points := meshes[body].vertices
	if bodies > 1 {
		points = rig_body_vertices(character, context.temp_allocator)
	}
	triangles := make([][3]i32, count, context.temp_allocator)
	faces := make([]Clothing_Face, count, context.temp_allocator)
	t, offset := 0, i32(0)
	for &m, p in meshes {
		if m.kind != .Body {
			continue
		}
		for k := 0; k < len(m.triangles); k += 3 {
			triangles[t] = [3]i32{m.triangles[k], m.triangles[k + 1], m.triangles[k + 2]} + offset
			faces[t] = {i32(p), offset, clothing_normal(&m, k)}
			t += 1
		}
		offset += i32(len(m.vertices))
	}
	tree := face_bvh_make(points, triangles, allocator = context.temp_allocator)
	handled = make([]bool, len(meshes), context.temp_allocator)
	for &m, p in meshes {
		if m.kind != .Clothing || len(m.vertices) == 0 {
			continue
		}
		normals := make([][3]f32, len(m.vertices), context.temp_allocator)
		for k := 0; k < len(m.triangles); k += 3 {
			n := clothing_normal(&m, k)
			for v in m.triangles[k:][:3] {
				normals[v] += n
			}
		}
		hits := make([]Clothing_Contact, len(m.vertices), allocator)
		hugging := 0
		for point, v in m.vertices {
			hits[v].part = -1
			best := reach * reach
			clothing_nearest(&tree, faces, 0, point, normals[v], &best, &hits[v])
			if hits[v].part >= 0 {
				hugging += 1
			}
		}
		if f32(hugging) < f32(len(m.vertices)) * 0.9 {
			continue
		}
		if h.clothing == nil {
			h.clothing = make([][]Clothing_Contact, len(meshes), allocator)
		}
		h.clothing[p] = hits
		h.any, handled[p] = true, true
		for hit in hits {
			if hit.part >= 0 {
				handled[hit.part] = true
			}
		}
	}
	return
}
