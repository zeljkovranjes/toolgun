// Levels of detail: quadric edge collapse (Garland and Heckbert) on the
// Rigger's quadrics (rig_proxy.odin), made to keep what a render mesh carries.
// Each collapse moves a vertex onto a neighbour that exists (as Kapoulkine's
// meshoptimizer does), so every vertex of a level is one of the source's, with
// its UV, normal, colour and skin weights as they were. Vertices are welded by
// position; where the triangles on either side of an edge use different
// vertices there (a UV seam, a hard edge, a material border), or where an edge
// has one triangle (an open border), the edge is kept: a vertex on it moves
// only along it, onto the next vertex of the same seam or border, and a vertex
// where seams meet or branch never moves. No hole opens, no UV island tears,
// and each material keeps its outline. Collapses are ranked by their quadric
// error (the squared distance they move the surface, area weighted), in passes
// of independent collapses; a collapse that would turn a face over is skipped.
// Every level is taken from the same run, so each is a coarser copy of the one
// before.
package domain

import "base:runtime"
import "core:math"
import "core:slice"

// One level of detail of a mesh.
Lod_Level :: struct {
	// The source's vertices it keeps (indices into its arrays), in order.
	vertices:  []u32,
	// Triangles over vertices, three indices each, grouped by part.
	indices:   []u32,
	parts:     []Mesh_Part,
	// The furthest a collapse moved the surface, in the mesh's units.
	error:     f32,
	// The source is faceted (a normal per face): each triangle gets its own
	// corners with its face's normal (lod_level_mesh).
	flat:      bool,
	// It stopped short of its share: no collapse within max_error was left.
	limited:   bool,
}

Lod_Simplify_Options :: struct {
	// Each level's share of the source's triangles, largest first.
	ratios:      []f32,
	// No collapse moves the surface further than this, in the mesh's units;
	// 0 for no limit.
	max_error:   f32,
	// A collapse between vertices weighted to other bones costs this share of
	// its edge's length squared more, so joints keep their loops.
	skin_weight: f32,
}

LOD_SKIN_WEIGHT :: f32(0.5)

// A mesh's levels, one per ratio. Triangles that are points or lines are left
// out of every level.
lod_simplify :: proc(mesh: Mesh, options: Lod_Simplify_Options, allocator := context.allocator) -> []Lod_Level {
	levels := make([]Lod_Level, len(options.ratios), allocator)
	if len(mesh.positions) == 0 || len(mesh.indices) < 3 || len(options.ratios) == 0 {
		return levels
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	weld, positions := lod_weld(mesh)
	s: Lod_State
	lod_prepare(&s, mesh, false, weld, positions)
	// A faceted mesh (most edges hard) would keep every vertex: its normals
	// are left out of what a seam is, and each level gets face normals.
	if len(mesh.normals) > 0 && s.hard_edges * 2 > s.edges {
		s = {}
		lod_prepare(&s, mesh, true, weld, positions)
	}
	lod_quadrics(&s)
	skin := options.skin_weight > 0 ? options.skin_weight : LOD_SKIN_WEIGHT
	limit := options.max_error > 0 ? f64(options.max_error) * f64(options.max_error) : math.F64_MAX
	start := s.live
	for ratio, li in options.ratios {
		target := max(int(f64(start) * f64(ratio)), 1)
		limited := lod_reduce(&s, target, limit, skin, len(mesh.weights) > 0 ? mesh : {})
		levels[li] = lod_snapshot(&s, mesh, allocator)
		levels[li].limited = limited
	}
	return levels
}

// The mesh of a level: its vertices' attributes gathered from the source.
lod_level_mesh :: proc(source: Mesh, level: Lod_Level, allocator := context.allocator) -> Mesh {
	out := Mesh {
		name  = source.name,
		parts = slice.clone(level.parts, allocator),
	}
	if level.flat {
		// A vertex per corner, with its face's normal.
		count := len(level.indices)
		gather_corners(&out, source, level, allocator)
		out.indices = make([]u32, count, allocator)
		out.normals = make([][3]f32, count, allocator)
		for t := 0; t + 2 < count; t += 3 {
			a, b, c := out.positions[t], out.positions[t + 1], out.positions[t + 2]
			n := lod_normalize(lod_cross(b - a, c - a))
			for k in 0 ..< 3 {
				out.indices[t + k] = u32(t + k)
				out.normals[t + k] = n
			}
		}
		return out
	}
	n := len(level.vertices)
	out.positions = make([][3]f32, n, allocator)
	for v, i in level.vertices {
		out.positions[i] = source.positions[v]
	}
	if len(source.normals) == len(source.positions) {
		out.normals = make([][3]f32, n, allocator)
		for v, i in level.vertices {
			out.normals[i] = source.normals[v]
		}
	}
	if len(source.uvs) == len(source.positions) {
		out.uvs = make([][2]f32, n, allocator)
		for v, i in level.vertices {
			out.uvs[i] = source.uvs[v]
		}
	}
	if len(source.colors) == len(source.positions) {
		out.colors = make([][4]f32, n, allocator)
		for v, i in level.vertices {
			out.colors[i] = source.colors[v]
		}
	}
	if len(source.joints) == len(source.positions) && len(source.weights) == len(source.positions) {
		out.joints = make([][4]u16, n, allocator)
		out.weights = make([][4]f32, n, allocator)
		for v, i in level.vertices {
			out.joints[i] = source.joints[v]
			out.weights[i] = source.weights[v]
		}
	}
	if len(source.bind_positions) == len(source.positions) {
		out.bind_positions = make([][3]f32, n, allocator)
		for v, i in level.vertices {
			out.bind_positions[i] = source.bind_positions[v]
		}
	}
	out.indices = slice.clone(level.indices, allocator)
	return out
}

// The source vertex of each corner of a flat level, with its attributes.
@(private = "file")
gather_corners :: proc(out: ^Mesh, source: Mesh, level: Lod_Level, allocator: runtime.Allocator) {
	count := len(level.indices)
	out.positions = make([][3]f32, count, allocator)
	has_uv := len(source.uvs) == len(source.positions)
	has_color := len(source.colors) == len(source.positions)
	has_skin := len(source.joints) == len(source.positions) && len(source.weights) == len(source.positions)
	if has_uv {
		out.uvs = make([][2]f32, count, allocator)
	}
	if has_color {
		out.colors = make([][4]f32, count, allocator)
	}
	if has_skin {
		out.joints = make([][4]u16, count, allocator)
		out.weights = make([][4]f32, count, allocator)
	}
	for k in 0 ..< count {
		v := level.vertices[level.indices[k]]
		out.positions[k] = source.positions[v]
		if has_uv {
			out.uvs[k] = source.uvs[v]
		}
		if has_color {
			out.colors[k] = source.colors[v]
		}
		if has_skin {
			out.joints[k] = source.joints[v]
			out.weights[k] = source.weights[v]
		}
	}
}

// ---- the state ---------------------------------------------------------------------------

@(private = "file")
Lod_Kind :: enum u8 {
	// Inside a surface, one set of attributes: may move onto any neighbour.
	Manifold,
	// On an open border, or a seam (two sets of attributes, one each side):
	// may move along it only.
	Border,
	Seam,
	// Where seams or borders meet, branch or end, or the surface is not a
	// manifold: never moves.
	Locked,
}

@(private = "file")
Lod_Quadric :: struct {
	q: [10]f64,
	w: f64,
}

@(private = "file")
Lod_Candidate :: struct {
	a, b:  u32,
	error: f32,
}

@(private = "file")
Lod_State :: struct {
	// Each source vertex's representative: the first one with the same
	// position and attributes.
	canonical:  []u32,
	// Each vertex's welded (position) vertex, and those positions.
	weld:       []u32,
	positions:  [][3]f32,
	// Triangles as representative vertices, and their materials.
	corners:    [dynamic]u32,
	materials:  [dynamic]i32,
	// Each triangle's source face normal (not normalized): a collapse never
	// turns a triangle against it, however far passes have turned it.
	facing:     [dynamic][3]f32,
	live:       int,
	// Per welded vertex.
	kind:       []Lod_Kind,
	// The two neighbours along its seam or border.
	loop:       [][2]u32,
	// Its representatives (wedges), a ring through wedge_next.
	wedge_head: []u32,
	wedge_next: []u32,
	quadrics:   []Lod_Quadric,
	// Each welded vertex's triangles: adjacency[offsets[w]:offsets[w+1]].
	offsets:    []u32,
	adjacency:  []u32,
	// Where each representative and welded vertex went this run.
	remap:      []u32,
	moved:      []u32,
	locked:     []u32,
	pass:       u32,
	error:      f64,
	// Seam statistics of the source: edges, and how many are hard (the
	// normals differ across them).
	edges:      int,
	// Normals were left out of the attributes (lod_prepare).
	faceted:    bool,
	hard_edges: int,
	candidates: [dynamic]Lod_Candidate,
	// Each material in the order the source lists them.
	material_order: []i32,
}

LOD_NONE :: max(u32)

// Normals closer than this (cosine, about a degree) are one normal.
LOD_NORMAL_SAME :: f32(0.9998)

// Each vertex's welded vertex (vertices at one position are one; -0 and +0
// are one) and those positions.
@(private = "file")
lod_weld :: proc(mesh: Mesh) -> (weld: []u32, positions: [][3]f32) {
	n := len(mesh.positions)
	keys := make([][3]f32, n, context.temp_allocator)
	for p, i in mesh.positions {
		keys[i] = p + {0, 0, 0}
	}
	first := weld_keys(keys, context.temp_allocator)
	weld = make([]u32, n, context.temp_allocator)
	out := make([dynamic][3]f32, 0, n, context.temp_allocator)
	for f, i in first {
		if int(f) == i {
			weld[i] = u32(len(out))
			append(&out, keys[i])
		} else {
			weld[i] = weld[f]
		}
	}
	return weld, out[:]
}

// For each key, the first index holding an equal one: an open addressing
// table, far quicker than a map over millions of vertices.
@(private)
weld_keys :: proc(keys: []$K, allocator := context.allocator) -> []u32 {
	n := len(keys)
	first := make([]u32, n, allocator)
	size := 16
	for size < 2 * n {
		size <<= 1
	}
	table := make([]u32, size, context.temp_allocator)
	slice.fill(table, LOD_NONE)
	mask := u64(size - 1)
	WORDS :: size_of(K) / 4
	for i in 0 ..< n {
		k := keys[i]
		words := transmute([WORDS]u32)k
		h := u64(0x9E3779B97F4A7C15)
		for w in words {
			h = (h ~ u64(w)) * 0xFF51AFD7ED558CCD
			h ~= h >> 29
		}
		at := h & mask
		for {
			e := table[at]
			if e == LOD_NONE {
				table[at] = u32(i)
				first[i] = u32(i)
				break
			}
			if transmute([WORDS]u32)keys[e] == words {
				first[i] = e
				break
			}
			at = (at + 1) & mask
		}
	}
	return first
}

// Finds each vertex's representative, classifies the vertices and lists
// every welded vertex's triangles. faceted leaves normals out of the
// attributes.
@(private = "file")
lod_prepare :: proc(s: ^Lod_State, mesh: Mesh, faceted: bool, weld: []u32, positions: [][3]f32) {
	n := len(mesh.positions)
	s.faceted = faceted
	has_uv := len(mesh.uvs) == n
	has_normal := len(mesh.normals) == n && !faceted
	has_color := len(mesh.colors) == n
	has_skin := len(mesh.joints) == n && len(mesh.weights) == n
	s.canonical = make([]u32, n, context.temp_allocator)
	s.weld = weld
	welded := len(positions)
	// Each welded vertex's representatives, a list through next_rep.
	first_rep := make([]u32, welded, context.temp_allocator)
	slice.fill(first_rep, LOD_NONE)
	next_rep := make([]u32, n, context.temp_allocator)
	for i in 0 ..< n {
		w := weld[i]
		c := LOD_NONE
		for r := first_rep[w]; r != LOD_NONE; r = next_rep[r] {
			same := true
			if has_uv {
				d := mesh.uvs[i] - mesh.uvs[r]
				same &&= abs(d.x) <= 1e-6 && abs(d.y) <= 1e-6
			}
			if has_normal {
				same &&= lod_dot(mesh.normals[i], mesh.normals[r]) >= LOD_NORMAL_SAME
			}
			if has_color {
				d := mesh.colors[i] - mesh.colors[r]
				same &&= max(abs(d.x), abs(d.y), abs(d.z), abs(d.w)) <= 1.0 / 512
			}
			if has_skin {
				same &&= mesh.joints[i] == mesh.joints[r] && mesh.weights[i] == mesh.weights[r]
			}
			if same {
				c = r
				break
			}
		}
		if c == LOD_NONE {
			c = u32(i)
			next_rep[i] = first_rep[w]
			first_rep[w] = c
		}
		s.canonical[i] = c
	}
	s.positions = positions

	// Materials, in the order the parts list them.
	tri_material := make([]i32, len(mesh.indices) / 3, context.temp_allocator)
	order := make([dynamic]i32, 0, max(len(mesh.parts), 1), context.temp_allocator)
	for part in mesh.parts {
		for t := part.first / 3; t < (part.first + part.count) / 3 && t < len(tri_material); t += 1 {
			tri_material[t] = i32(part.material)
		}
		if !slice.contains(order[:], i32(part.material)) {
			append(&order, i32(part.material))
		}
	}
	if len(order) == 0 {
		append(&order, 0)
	}
	s.material_order = order[:]

	s.corners = make([dynamic]u32, 0, len(mesh.indices), context.temp_allocator)
	s.materials = make([dynamic]i32, 0, len(mesh.indices) / 3, context.temp_allocator)
	s.facing = make([dynamic][3]f32, 0, len(mesh.indices) / 3, context.temp_allocator)
	for t := 0; t + 2 < len(mesh.indices); t += 3 {
		a, b, c := mesh.indices[t], mesh.indices[t + 1], mesh.indices[t + 2]
		if int(a) >= n || int(b) >= n || int(c) >= n {
			continue
		}
		wa, wb, wc := s.weld[a], s.weld[b], s.weld[c]
		if wa == wb || wb == wc || wc == wa {
			continue
		}
		append(&s.corners, s.canonical[a], s.canonical[b], s.canonical[c])
		append(&s.materials, tri_material[t / 3])
		append(&s.facing, lod_cross(positions[wb] - positions[wa], positions[wc] - positions[wa]))
	}
	s.live = len(s.materials)

	// Wedges: the representatives each welded vertex's corners use.
	s.wedge_head = make([]u32, welded, context.temp_allocator)
	s.wedge_next = make([]u32, n, context.temp_allocator)
	slice.fill(s.wedge_head, LOD_NONE)
	slice.fill(s.wedge_next, LOD_NONE)
	wedges := make([]u8, welded, context.temp_allocator)
	linked := make([]bool, n, context.temp_allocator)
	for c in s.corners {
		if linked[c] {
			continue
		}
		linked[c] = true
		w := s.weld[c]
		s.wedge_next[c] = s.wedge_head[w]
		s.wedge_head[w] = c
		wedges[w] = min(wedges[w] + 1, 255)
	}

	lod_adjacency(s, welded)

	// Edges: an open border has no triangle the other way; a seam has one
	// that uses other vertices at either end, or another material.
	s.kind = make([]Lod_Kind, welded, context.temp_allocator)
	s.loop = make([][2]u32, welded, context.temp_allocator)
	special := make([]u8, welded, context.temp_allocator)
	kinds := make([]bit_set[Lod_Kind], welded, context.temp_allocator)
	broken := make([]bool, welded, context.temp_allocator)
	add :: proc(s: ^Lod_State, special: []u8, kinds: []bit_set[Lod_Kind], a, b: u32, kind: Lod_Kind) {
		for pair in ([2][2]u32{{a, b}, {b, a}}) {
			v := pair[0]
			if special[v] < 2 {
				s.loop[v][special[v]] = pair[1]
			}
			special[v] = min(special[v] + 1, 255)
			kinds[v] += {kind}
		}
	}
	tris := len(s.materials)
	for t in 0 ..< tris {
		for i in 0 ..< 3 {
			ca, cb := s.corners[3 * t + i], s.corners[3 * t + (i + 1) % 3]
			a, b := s.weld[ca], s.weld[cb]
			opposite, same_way := 0, 0
			ou, oj := -1, -1
			for k in s.offsets[b] ..< s.offsets[b + 1] {
				u := int(s.adjacency[k])
				for j in 0 ..< 3 {
					x, y := s.weld[s.corners[3 * u + j]], s.weld[s.corners[3 * u + (j + 1) % 3]]
					if x == b && y == a {
						opposite += 1
						ou, oj = u, j
					} else if u != t && x == a && y == b {
						same_way += 1
					}
				}
			}
			switch {
			case same_way > 0 || opposite > 1:
				broken[a], broken[b] = true, true
			case opposite == 0:
				add(s, special, kinds, a, b, .Border)
				s.edges += 1
			case a < b:
				s.edges += 1
				if s.corners[3 * ou + oj] != cb || s.corners[3 * ou + (oj + 1) % 3] != ca || s.materials[t] != s.materials[ou] {
					add(s, special, kinds, a, b, .Seam)
					if len(mesh.normals) == n && (lod_dot(mesh.normals[ca], mesh.normals[s.corners[3 * ou + (oj + 1) % 3]]) < LOD_NORMAL_SAME || lod_dot(mesh.normals[cb], mesh.normals[s.corners[3 * ou + oj]]) < LOD_NORMAL_SAME) {
						s.hard_edges += 1
					}
				}
			}
		}
	}
	for w in 0 ..< welded {
		k := Lod_Kind.Locked
		switch {
		case broken[w] || wedges[w] == 0:
		case special[w] == 0:
			if wedges[w] == 1 {
				k = .Manifold
			}
		case special[w] == 2 && kinds[w] == {.Border} && wedges[w] == 1:
			k = .Border
		case special[w] == 2 && kinds[w] == {.Seam} && wedges[w] == 2:
			k = .Seam
		}
		s.kind[w] = k
	}
	s.remap = make([]u32, n, context.temp_allocator)
	for &r, i in s.remap {
		r = u32(i)
	}
	s.moved = make([]u32, welded, context.temp_allocator)
	for &m, i in s.moved {
		m = u32(i)
	}
	s.locked = make([]u32, welded, context.temp_allocator)
}

// Each welded vertex's live triangles.
@(private = "file")
lod_adjacency :: proc(s: ^Lod_State, welded: int) {
	if len(s.offsets) != welded + 1 {
		s.offsets = make([]u32, welded + 1, context.temp_allocator)
	} else {
		slice.zero(s.offsets)
	}
	tris := len(s.materials)
	for c in s.corners[:3 * tris] {
		s.offsets[s.weld[c] + 1] += 1
	}
	for w in 0 ..< welded {
		s.offsets[w + 1] += s.offsets[w]
	}
	if len(s.adjacency) < 3 * tris {
		s.adjacency = make([]u32, 3 * tris, context.temp_allocator)
	}
	fill := make([]u32, welded, context.temp_allocator)
	for t in 0 ..< tris {
		for j in 0 ..< 3 {
			w := s.weld[s.corners[3 * t + j]]
			s.adjacency[s.offsets[w] + fill[w]] = u32(t)
			fill[w] += 1
		}
	}
}

// Face planes weighted by area, and a plane upright on the face along each
// border (ten times as heavy) and seam.
@(private = "file")
lod_quadrics :: proc(s: ^Lod_State) {
	s.quadrics = make([]Lod_Quadric, len(s.positions), context.temp_allocator)
	tris := len(s.materials)
	for t in 0 ..< tris {
		w := [3]u32{s.weld[s.corners[3 * t]], s.weld[s.corners[3 * t + 1]], s.weld[s.corners[3 * t + 2]]}
		p0, p1, p2 := s.positions[w[0]], s.positions[w[1]], s.positions[w[2]]
		cross := lod_cross(p1 - p0, p2 - p0)
		area := lod_length(cross)
		if area <= 0 {
			continue
		}
		normal := cross / area
		plane := qem_plane(f64(normal.x), f64(normal.y), f64(normal.z), -f64(lod_dot(normal, p0)))
		for v in w {
			s.quadrics[v].q += plane * f64(area)
			s.quadrics[v].w += f64(area)
		}
		for i in 0 ..< 3 {
			a, b := w[i], w[(i + 1) % 3]
			ka, kb := s.kind[a], s.kind[b]
			if ka == .Manifold || kb == .Manifold || !(s.loop[a][0] == b || s.loop[a][1] == b) {
				continue
			}
			// A seam is visited from both its triangles: once is enough.
			border := ka == .Border || kb == .Border
			if !border && a > b {
				continue
			}
			edge := s.positions[b] - s.positions[a]
			length_sq := lod_dot(edge, edge)
			m := lod_normalize(lod_cross(edge, normal))
			weight := f64(length_sq) * (border ? 10 : 1)
			edge_plane := qem_plane(f64(m.x), f64(m.y), f64(m.z), -f64(lod_dot(m, s.positions[a]))) * weight
			s.quadrics[a].q += edge_plane
			s.quadrics[a].w += weight
			s.quadrics[b].q += edge_plane
			s.quadrics[b].w += weight
		}
	}
}

// ---- collapsing --------------------------------------------------------------------------

@(private = "file")
lod_may_collapse :: #force_inline proc "contextless" (s: ^Lod_State, a, b: u32) -> bool {
	switch s.kind[a] {
	case .Manifold:
		return true
	case .Border, .Seam:
		return s.loop[a][0] == b || s.loop[a][1] == b
	case .Locked:
	}
	return false
}

@(private = "file")
lod_collapse_error :: proc(s: ^Lod_State, a, b: u32, skin: f32, mesh: Mesh) -> f64 {
	q := s.quadrics[a]
	e := abs(qem_vertex_error(q.q, s.positions[b])) / max(q.w, 1e-30)
	if len(mesh.weights) > 0 {
		wa, wb := s.wedge_head[a], s.wedge_head[b]
		if wa != LOD_NONE && wb != LOD_NONE {
			d := lod_weight_distance(mesh.joints[wa], mesh.weights[wa], mesh.joints[wb], mesh.weights[wb])
			edge := s.positions[b] - s.positions[a]
			e += f64(skin * d * lod_dot(edge, edge))
		}
	}
	return e
}

// Half the summed difference of two vertices' bone weights: 0 the same, 1
// none shared.
@(private = "file")
lod_weight_distance :: proc "contextless" (ja: [4]u16, wa: [4]f32, jb: [4]u16, wb: [4]f32) -> f32 {
	total: f32
	for i in 0 ..< 4 {
		if wa[i] == 0 {
			continue
		}
		other: f32
		for k in 0 ..< 4 {
			if jb[k] == ja[i] {
				other += wb[k]
			}
		}
		total += abs(wa[i] - other)
	}
	for k in 0 ..< 4 {
		if wb[k] == 0 {
			continue
		}
		shared := false
		for i in 0 ..< 4 {
			shared ||= ja[i] == jb[k] && wa[i] != 0
		}
		if !shared {
			total += wb[k]
		}
	}
	return total * .5
}

// Collapses passes until at most target triangles are left; true when it
// stopped short at the error limit.
@(private = "file")
lod_reduce :: proc(s: ^Lod_State, target: int, limit: f64, skin: f32, mesh: Mesh) -> (limited: bool) {
	if s.candidates == nil {
		s.candidates = make([dynamic]Lod_Candidate, 0, s.live * 3 / 2, context.temp_allocator)
	}
	for s.live > target {
		clear(&s.candidates)
		for t in 0 ..< s.live {
			for i in 0 ..< 3 {
				a, b := s.weld[s.corners[3 * t + i]], s.weld[s.corners[3 * t + (i + 1) % 3]]
				ab, ba := lod_may_collapse(s, a, b), lod_may_collapse(s, b, a)
				switch {
				case ab && ba:
					if a < b {
						eab, eba := lod_collapse_error(s, a, b, skin, mesh), lod_collapse_error(s, b, a, skin, mesh)
						if eab <= eba {
							append(&s.candidates, Lod_Candidate{a, b, f32(eab)})
						} else {
							append(&s.candidates, Lod_Candidate{b, a, f32(eba)})
						}
					}
				case ab:
					append(&s.candidates, Lod_Candidate{a, b, f32(lod_collapse_error(s, a, b, skin, mesh))})
				case ba:
					append(&s.candidates, Lod_Candidate{b, a, f32(lod_collapse_error(s, b, a, skin, mesh))})
				}
			}
		}
		if len(s.candidates) == 0 {
			return false
		}
		slice.sort_by(s.candidates[:], proc(x, y: Lod_Candidate) -> bool {return x.error < y.error})
		goal := s.live - target
		// As meshoptimizer does, a pass takes collapses up to one and a half
		// times the error of the one that would reach half its goal (each
		// removes about two triangles), so dear ones wait for a later pass
		// that may find cheaper ones beside them.
		cutoff := limit
		if half := goal / 4; half < len(s.candidates) {
			cutoff = min(limit, 1.5 * f64(s.candidates[half].error))
		}
		removed := 0
		for _ in 0 ..< 2 {
			s.pass += 1
			for c in s.candidates {
				if removed >= goal {
					break
				}
				if f64(c.error) > cutoff {
					limited = cutoff == limit
					break
				}
				if s.locked[c.a] == s.pass || s.locked[c.b] == s.pass {
					continue
				}
				gone := lod_collapse(s, c.a, c.b)
				if gone > 0 {
					removed += gone
					s.error = max(s.error, f64(c.error))
				}
			}
			if removed > 0 || cutoff == limit {
				break
			}
			// Nothing within the cutoff could go: allow up to the limit.
			cutoff = limit
		}
		if removed == 0 {
			return limited
		}
		lod_rewrite(s)
		if limited {
			return true
		}
	}
	return false
}

// Moves welded vertex a onto b when no face turns over, the surface does not
// fold onto itself, and every wedge of a has one on b to go to; returns the
// triangles it removes (0: not done).
@(private = "file")
lod_collapse :: proc(s: ^Lod_State, a, b: u32) -> int {
	Pair :: struct {
		from, to: u32,
	}
	pairs: [4]Pair
	pair_count := 0
	gone := 0
	// The third corners of the triangles on the edge.
	opposite: [4]u32
	opposite_count := 0
	pa, pb := s.positions[a], s.positions[b]
	for k in s.offsets[a] ..< s.offsets[a + 1] {
		t := s.adjacency[k]
		c := [3]u32{s.remap[s.corners[3 * t]], s.remap[s.corners[3 * t + 1]], s.remap[s.corners[3 * t + 2]]}
		w := [3]u32{s.moved[s.weld[c[0]]], s.moved[s.weld[c[1]]], s.moved[s.weld[c[2]]]}
		j := 0
		for j < 3 && w[j] != a {
			j += 1
		}
		if j == 3 {
			// It went onto another vertex this pass.
			continue
		}
		x, y := (j + 1) % 3, (j + 2) % 3
		if w[x] == w[y] {
			continue
		}
		if w[x] == b || w[y] == b {
			to := w[x] == b ? c[x] : c[y]
			found := false
			for p in pairs[:pair_count] {
				if p.from == c[j] {
					if p.to != to {
						return 0
					}
					found = true
				}
			}
			if !found {
				if pair_count == len(pairs) {
					return 0
				}
				pairs[pair_count] = {c[j], to}
				pair_count += 1
			}
			third := w[x] == b ? w[y] : w[x]
			seen := false
			for o in opposite[:opposite_count] {
				seen ||= o == third
			}
			if !seen {
				if opposite_count == len(opposite) {
					return 0
				}
				opposite[opposite_count] = third
				opposite_count += 1
			}
			gone += 1
			continue
		}
		px, py := s.positions[w[x]], s.positions[w[y]]
		before := lod_cross(px - pa, py - pa)
		after := lod_cross(px - pb, py - pb)
		lb, la := lod_length(before), lod_length(after)
		if la <= lb * 1e-6 {
			return 0
		}
		if lb > 0 && lod_dot(before, after) < .25 * lb * la {
			return 0
		}
		if lod_dot(after, s.facing[t]) <= 0 {
			return 0
		}
	}
	if gone == 0 {
		return 0
	}
	// The link condition: a and b share no neighbour but those third
	// corners, or the collapse would lay triangles onto each other (and close
	// a hole of three vertices).
	if lod_common_neighbours(s, a, b) > opposite_count {
		return 0
	}
	// Every wedge of a must go somewhere.
	for c := s.wedge_head[a]; c != LOD_NONE; c = s.wedge_next[c] {
		found := false
		for p in pairs[:pair_count] {
			found ||= p.from == c
		}
		if !found {
			return 0
		}
	}
	for p in pairs[:pair_count] {
		s.remap[p.from] = p.to
	}
	s.moved[a] = b
	s.quadrics[b].q += s.quadrics[a].q
	s.quadrics[b].w += s.quadrics[a].w
	s.locked[a] = s.pass
	s.locked[b] = s.pass
	if s.kind[a] == .Border || s.kind[a] == .Seam {
		other := s.loop[a][0] == b ? s.loop[a][1] : s.loop[a][0]
		for &l in s.loop[b] {
			if l == a {
				l = other
			}
		}
		for &l in s.loop[other] {
			if l == a {
				l = b
			}
		}
		s.locked[other] = s.pass
	}
	return gone
}

// How many welded vertices are neighbours of both a and b, as the pass has
// moved them; more than any vertex has counts as too many.
@(private = "file")
lod_common_neighbours :: proc(s: ^Lod_State, a, b: u32) -> int {
	LINK :: 48
	gather :: proc(s: ^Lod_State, v: u32, out: ^[LINK]u32) -> (count: int, ok: bool) {
		for k in s.offsets[v] ..< s.offsets[v + 1] {
			t := s.adjacency[k]
			w: [3]u32
			for i in 0 ..< 3 {
				w[i] = s.moved[s.weld[s.remap[s.corners[3 * int(t) + i]]]]
			}
			j := 0
			for j < 3 && w[j] != v {
				j += 1
			}
			if j == 3 || w[(j + 1) % 3] == w[(j + 2) % 3] {
				continue
			}
			for n in ([2]u32{w[(j + 1) % 3], w[(j + 2) % 3]}) {
				seen := false
				for m in out[:count] {
					seen ||= m == n
				}
				if seen {
					continue
				}
				if count == LINK {
					return count, false
				}
				out[count] = n
				count += 1
			}
		}
		return count, true
	}
	around_a, around_b: [LINK]u32
	na, ok_a := gather(s, a, &around_a)
	nb, ok_b := gather(s, b, &around_b)
	if !ok_a || !ok_b {
		return max(int)
	}
	common := 0
	for x in around_a[:na] {
		for y in around_b[:nb] {
			if x == y {
				common += 1
			}
		}
	}
	return common
}

// Applies the pass's collapses to the triangles, drops the ones that became
// lines and lists each vertex's triangles again.
@(private = "file")
lod_rewrite :: proc(s: ^Lod_State) {
	kept := 0
	for t in 0 ..< s.live {
		c := [3]u32{s.remap[s.corners[3 * t]], s.remap[s.corners[3 * t + 1]], s.remap[s.corners[3 * t + 2]]}
		w0, w1, w2 := s.weld[c[0]], s.weld[c[1]], s.weld[c[2]]
		if w0 == w1 || w1 == w2 || w2 == w0 {
			continue
		}
		s.corners[3 * kept], s.corners[3 * kept + 1], s.corners[3 * kept + 2] = c[0], c[1], c[2]
		s.materials[kept] = s.materials[t]
		s.facing[kept] = s.facing[t]
		kept += 1
	}
	s.live = kept
	resize(&s.corners, 3 * kept)
	resize(&s.materials, kept)
	resize(&s.facing, kept)
	lod_adjacency(s, len(s.positions))
}

// The live triangles as a level: the representatives they use, compacted,
// and the triangles grouped by material in the source's order.
@(private = "file")
lod_snapshot :: proc(s: ^Lod_State, mesh: Mesh, allocator: runtime.Allocator) -> Lod_Level {
	level := Lod_Level {
		error = f32(math.sqrt(s.error)),
		flat  = s.faceted,
	}
	index := make(map[u32]u32, s.live, context.temp_allocator)
	vertices := make([dynamic]u32, 0, s.live, allocator)
	indices := make([dynamic]u32, 0, 3 * s.live, allocator)
	parts := make([dynamic]Mesh_Part, 0, len(s.material_order), allocator)
	for material in s.material_order {
		first := len(indices)
		for t in 0 ..< s.live {
			if s.materials[t] != material && len(s.material_order) > 1 {
				continue
			}
			for j in 0 ..< 3 {
				c := s.corners[3 * t + j]
				i, found := index[c]
				if !found {
					i = u32(len(vertices))
					index[c] = i
					append(&vertices, c)
				}
				append(&indices, i)
			}
		}
		if len(indices) > first && len(mesh.parts) > 0 {
			append(&parts, Mesh_Part{first = first, count = len(indices) - first, material = int(material)})
		}
	}
	level.vertices = vertices[:]
	level.indices = indices[:]
	level.parts = parts[:]
	return level
}

// ---- vectors -----------------------------------------------------------------------------

@(private)
lod_cross :: #force_inline proc "contextless" (a, b: [3]f32) -> [3]f32 {
	return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}
}

@(private)
lod_dot :: #force_inline proc "contextless" (a, b: [3]f32) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z
}

@(private)
lod_length :: #force_inline proc "contextless" (a: [3]f32) -> f32 {
	return math.sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
}

@(private)
lod_normalize :: #force_inline proc "contextless" (a: [3]f32) -> [3]f32 {
	l := lod_length(a)
	return l > 0 ? a / l : {}
}
