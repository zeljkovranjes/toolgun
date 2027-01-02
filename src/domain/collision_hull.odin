// Convex hulls of point sets, as V-HACD 4 builds them (its ConvexHull, from
// Julio Jerez's Newton): a tetrahedron, then the point furthest out from each
// face in turn, faces taken first in first out, so a hull capped at a vertex
// count keeps the points that span the most volume. A point is added only
// when it lies further out than a ten-thousandth of the points' extent.
package domain

import "core:math"

// A convex hull: its vertices and its outward-facing triangles over them.
Hull :: struct {
	points:    [][3]f64,
	triangles: [][3]u32,
}

@(private = "file")
Hull_Face :: struct {
	v:      [3]u32,
	// The face across each edge (v[j], v[j+1]).
	twin:   [3]i32,
	n:      [3]f64,
	d:      f64,
	alive:  bool,
	mark:   u32,
}

HULL_TOLERANCE :: 1e-4

// The hull of points, with at most max_vertices vertices (0 for no cap).
// Empty when the points are fewer than four, or all on one plane. within leaves
// out the points that lie no further than that outside the hull of the others.
convex_hull :: proc(points: [][3]f64, max_vertices := 0, allocator := context.allocator, within: f64 = 0) -> Hull {
	if len(points) < 4 {
		return {}
	}
	lo, hi := points[0], points[0]
	for p in points {
		lo = {min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)}
		hi = {max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z)}
	}
	diagonal := hull_length(hi - lo)
	if diagonal <= 0 {
		return {}
	}
	tolerance := max(HULL_TOLERANCE * diagonal, within)
	limit := max_vertices > 0 ? max_vertices : len(points)
	if limit < 4 {
		limit = 4
	}

	// The starting tetrahedron: the lowest point in x, the point furthest
	// from it, the one furthest from their line, the one furthest from
	// their plane.
	i0 := 0
	for p, i in points {
		if p.x < points[i0].x {
			i0 = i
		}
	}
	i1, best := -1, f64(0)
	for p, i in points {
		if d := hull_length(p - points[i0]); d > best {
			i1, best = i, d
		}
	}
	if i1 < 0 || best <= tolerance {
		return {}
	}
	axis := (points[i1] - points[i0]) / best
	i2 := -1
	best = 0
	for p, i in points {
		off := p - points[i0]
		if d := hull_length(off - axis * hull_dot(off, axis)); d > best {
			i2, best = i, d
		}
	}
	if i2 < 0 || best <= tolerance {
		return {}
	}
	normal := hull_normalize(hull_cross(points[i1] - points[i0], points[i2] - points[i0]))
	i3 := -1
	best = 0
	for p, i in points {
		if d := abs(hull_dot(p - points[i0], normal)); d > best {
			i3, best = i, d
		}
	}
	if i3 < 0 || best <= tolerance {
		return {}
	}

	used := make([]bool, len(points), context.temp_allocator)
	order := make([dynamic]u32, 0, min(limit, len(points)), context.temp_allocator)
	for i in ([4]int{i0, i1, i2, i3}) {
		used[i] = true
		append(&order, u32(i))
	}
	faces := make([dynamic]Hull_Face, 0, 64, context.temp_allocator)
	tetra := [4][3]u32{{u32(i0), u32(i1), u32(i2)}, {u32(i0), u32(i3), u32(i1)}, {u32(i1), u32(i3), u32(i2)}, {u32(i2), u32(i3), u32(i0)}}
	if hull_dot(normal, points[i3] - points[i0]) > 0 {
		// The base must face away from the apex: turn every face over.
		for &f in tetra {
			f[1], f[2] = f[2], f[1]
		}
	}
	for v in tetra {
		f := Hull_Face {
			v     = v,
			alive = true,
		}
		hull_plane(&f, points)
		append(&faces, f)
	}
	hull_link(faces[:])

	queue := make([dynamic]i32, 0, 64, context.temp_allocator)
	for i in 0 ..< 4 {
		append(&queue, i32(i))
	}
	head := 0
	visible := make([dynamic]i32, 0, 32, context.temp_allocator)
	stack := make([dynamic]i32, 0, 32, context.temp_allocator)
	Horizon :: struct {
		face: i32,
		edge: int,
		a, b: u32,
	}
	horizon := make([dynamic]Horizon, 0, 32, context.temp_allocator)
	starts := make(map[u32]int, 32, context.temp_allocator)
	mark: u32 = 0
	for head < len(queue) && len(order) < limit {
		fi := queue[head]
		head += 1
		f := faces[fi]
		if !f.alive {
			continue
		}
		// The point furthest out from this face.
		pick, far := -1, tolerance
		for p, i in points {
			if used[i] {
				continue
			}
			if d := hull_dot(f.n, p) + f.d; d > far {
				pick, far = i, d
			}
		}
		if pick < 0 {
			continue
		}
		p := points[pick]
		// The faces it sees, from this one across their edges.
		mark += 1
		clear(&visible)
		clear(&stack)
		append(&stack, fi)
		faces[fi].mark = mark
		for len(stack) > 0 {
			g := pop(&stack)
			append(&visible, g)
			for t in faces[g].twin {
				if faces[t].mark != mark && faces[t].alive && hull_dot(faces[t].n, p) + faces[t].d > 0 {
					faces[t].mark = mark
					append(&stack, t)
				}
			}
		}
		// Its horizon must be one closed loop; a point that would leave
		// another is passed over.
		clear(&horizon)
		clear(&starts)
		for g in visible {
			for j in 0 ..< 3 {
				t := faces[g].twin[j]
				if faces[t].mark != mark {
					append(&horizon, Horizon{t, j, faces[g].v[j], faces[g].v[(j + 1) % 3]})
				}
			}
		}
		closed := len(horizon) >= 3
		for h, k in horizon {
			if h.a in starts {
				closed = false
			}
			starts[h.a] = k
		}
		for h in horizon {
			closed &&= h.b in starts
		}
		used[pick] = true
		if !closed {
			for g in visible {
				faces[g].mark = 0
			}
			continue
		}
		for g in visible {
			faces[g].alive = false
		}
		first := i32(len(faces))
		for h, k in horizon {
			// The new face shares its edge (a, b) with the deleted one.
			nf := Hull_Face {
				v     = {u32(pick), h.a, h.b},
				alive = true,
			}
			nf.twin[1] = h.face
			hull_plane(&nf, points)
			append(&faces, nf)
			id := first + i32(k)
			// The face outside takes the new one across the shared edge.
			outside := &faces[h.face]
			for j in 0 ..< 3 {
				if outside.v[j] == h.b && outside.v[(j + 1) % 3] == h.a {
					outside.twin[j] = id
				}
			}
			append(&queue, id)
		}
		for h, k in horizon {
			id := first + i32(k)
			next := first + i32(starts[h.b])
			faces[id].twin[2] = next
			faces[next].twin[0] = id
		}
		append(&order, u32(pick))
	}

	// The live faces over the vertices they use, compacted.
	index := make(map[u32]u32, len(order), context.temp_allocator)
	out_points := make([dynamic][3]f64, 0, len(order), allocator)
	out_tris := make([dynamic][3]u32, 0, len(faces), allocator)
	for f in faces {
		if !f.alive {
			continue
		}
		tri: [3]u32
		for v, j in f.v {
			k, found := index[v]
			if !found {
				k = u32(len(out_points))
				index[v] = k
				append(&out_points, points[v])
			}
			tri[j] = k
		}
		append(&out_tris, tri)
	}
	return {points = out_points[:], triangles = out_tris[:]}
}

// Whether triangle v has the directed edge (a, b).
@(private = "file")
hull_shares :: proc "contextless" (v: [3]u32, a, b: u32) -> bool {
	for j in 0 ..< 3 {
		if v[j] == a && v[(j + 1) % 3] == b {
			return true
		}
	}
	return false
}

@(private = "file")
hull_plane :: proc(f: ^Hull_Face, points: [][3]f64) {
	a, b, c := points[f.v[0]], points[f.v[1]], points[f.v[2]]
	f.n = hull_normalize(hull_cross(b - a, c - a))
	f.d = -hull_dot(f.n, a)
}

// Each face's neighbour across each edge, by matching the reversed edge.
@(private = "file")
hull_link :: proc(faces: []Hull_Face) {
	for &f, i in faces {
		for j in 0 ..< 3 {
			a, b := f.v[j], f.v[(j + 1) % 3]
			for g, k in faces {
				if k != i && hull_shares(g.v, b, a) {
					f.twin[j] = i32(k)
				}
			}
		}
	}
}

// The volume a closed hull holds.
hull_volume :: proc(h: Hull) -> f64 {
	if len(h.points) == 0 {
		return 0
	}
	bary: [3]f64
	for p in h.points {
		bary += p
	}
	bary /= f64(len(h.points))
	total: f64
	for t in h.triangles {
		a, b, c := h.points[t[0]] - bary, h.points[t[1]] - bary, h.points[t[2]] - bary
		total += hull_dot(a, hull_cross(b, c))
	}
	return total / 6
}

// The hull's bounds.
hull_bounds :: proc(h: Hull) -> (lo, hi: [3]f64) {
	if len(h.points) == 0 {
		return
	}
	lo, hi = h.points[0], h.points[0]
	for p in h.points {
		lo = {min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)}
		hi = {max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z)}
	}
	return
}

// Whether p is inside the hull, or within slack of its faces.
hull_contains :: proc(h: Hull, p: [3]f64, slack: f64) -> bool {
	for t in h.triangles {
		a, b, c := h.points[t[0]], h.points[t[1]], h.points[t[2]]
		n := hull_normalize(hull_cross(b - a, c - a))
		if hull_dot(n, p - a) > slack {
			return false
		}
	}
	return len(h.triangles) > 0
}

@(private)
hull_cross :: #force_inline proc "contextless" (a, b: [3]f64) -> [3]f64 {
	return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}
}

@(private)
hull_dot :: #force_inline proc "contextless" (a, b: [3]f64) -> f64 {
	return a.x * b.x + a.y * b.y + a.z * b.z
}

@(private)
hull_length :: #force_inline proc "contextless" (a: [3]f64) -> f64 {
	return math.sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
}

@(private)
hull_normalize :: #force_inline proc "contextless" (a: [3]f64) -> [3]f64 {
	l := hull_length(a)
	return l > 0 ? a / l : {}
}
