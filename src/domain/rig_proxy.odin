// Dense characters are rigged through a proxy (not in the library, which
// rigs every vertex and neither scales in time nor in memory, and whose
// validation judges a dense mesh face by face). Above RIG_PROXY_THRESHOLD
// vertices, a simplified copy of the character is built: each mesh welded,
// stray specks dropped, then quadric edge collapse (Garland and Heckbert, in
// the threshold form of Forstmann's Fast Quadric Mesh Simplification) down
// to about RIG_PROXY_TARGET vertices in all, boundaries held by boundary
// planes. Detection reads the full mesh: its statistics (centerline,
// quantiles of the vertices about each landmark) expect vertices spread
// evenly, and the simplification crowds them where the surface curves.
// Skinning, validation and repair run on the proxy; the weights are then
// carried to every vertex of the full mesh and validated there
// (rig_proxy_finish, rig_proxy_transfer.odin).
package domain

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:sync"

// Characters with more vertices than this are rigged through a proxy.
RIG_PROXY_THRESHOLD :: 40_000
// The proxy's size, in welded vertices over every mesh.
RIG_PROXY_TARGET :: 24_000
// A mesh keeps at least this many welded vertices (eyes, teeth, nails).
RIG_PROXY_MESH_MINIMUM :: 400


// A dense character's proxy: its meshes in the same order, simplified.
Rig_Proxy :: struct {
	dense:     ^Rig_Character,
	// The dense character's meshes when the proxy was built: one freed
	// and another made at its address is not this one.
	fingerprint: u64,
	character: ^Rig_Character,
	// Per dense mesh: each vertex's welded vertex, and each welded vertex's
	// proxy vertex in the proxy mesh of the same index (-1 where a speck
	// was dropped).
	welded:    [][]i32,
	welded_to: [][]i32,
	// What the proxy left out, said as a report warning.
	notes:     []string,
	// Per dense mesh: a statue's base split off the body
	// (rig_plinth_separate), held still by the root.
	still:     []bool,
	arena:     virtual.Arena,
}

@(private = "file")
proxy_mutex: sync.Mutex
@(private = "file")
proxies: [dynamic]^Rig_Proxy

// The proxy a dense character is rigged through, nil for one rigged
// directly (rig_proxy_prepare).
rig_proxy_of :: proc(character: ^Rig_Character) -> ^Rig_Proxy {
	sync.mutex_lock(&proxy_mutex)
	defer sync.mutex_unlock(&proxy_mutex)
	for p in proxies {
		if p.dense == character && p.fingerprint == rig_character_fingerprint(character) {
			return p
		}
	}
	return nil
}

// Whether a character is dense enough to rig through a proxy.
rig_proxy_needed :: proc(character: ^Rig_Character) -> bool {
	total := 0
	for m in character.meshes {
		total += len(m.vertices)
	}
	return total > RIG_PROXY_THRESHOLD
}

// Builds and keeps the proxy of a dense character (until rig_proxy_release)
// and indexes it for the plane cuts of the fit; false when the character is
// rigged as it is (not dense, or nothing to simplify). A statue's base is
// split off the character first, so index the character after this.
rig_proxy_prepare :: proc(character: ^Rig_Character) -> bool {
	if !rig_proxy_needed(character) {
		return false
	}
	rig_proxy_release(character)
	rig_progress_stage(.Proxy)
	// In the character's own allocator: the base becomes a mesh of it.
	plinth, plinth_meshes := rig_plinth_separate(character)
	proxy := new(Rig_Proxy, runtime.heap_allocator())
	if virtual.arena_init_growing(&proxy.arena) != nil {
		free(proxy, runtime.heap_allocator())
		return false
	}
	context.allocator = virtual.arena_allocator(&proxy.arena)
	if !proxy_build(proxy, character) {
		virtual.arena_destroy(&proxy.arena)
		free(proxy, runtime.heap_allocator())
		return false
	}
	proxy.fingerprint = rig_character_fingerprint(character)
	proxy.still = make([]bool, len(character.meshes))
	if plinth > 0 {
		copy(proxy.still, plinth_meshes)
		notes := make([]string, len(proxy.notes) + 1)
		copy(notes, proxy.notes)
		notes[len(proxy.notes)] = fmt.aprintf("The base the character stands on (%d vertices) was split off into a mesh of its own, held still by the root.", plinth)
		proxy.notes = notes
	}
	rig_sections_register(proxy.character)
	sync.mutex_lock(&proxy_mutex)
	defer sync.mutex_unlock(&proxy_mutex)
	if proxies == nil {
		proxies = make([dynamic]^Rig_Proxy, runtime.heap_allocator())
	}
	append(&proxies, proxy)
	return true
}

// Drops a character's proxy and what the detectors and validation kept for
// it.
rig_proxy_release :: proc(character: ^Rig_Character) {
	sync.mutex_lock(&proxy_mutex)
	proxy: ^Rig_Proxy
	for p, i in proxies {
		if p.dense == character {
			proxy = p
			unordered_remove(&proxies, i)
			break
		}
	}
	sync.mutex_unlock(&proxy_mutex)
	if proxy == nil {
		return
	}
	rig_sections_release(proxy.character)
	rig_validation_release(proxy.character)
	rig_geometry_release(proxy.character)
	rig_trunk_release(proxy.character)
	virtual.arena_destroy(&proxy.arena)
	free(proxy, runtime.heap_allocator())
}

// ---- building ---------------------------------------------------------------------------

// One mesh welded: positions, triangles over them (degenerate ones gone),
// and each source vertex's welded vertex.
@(private = "file")
Welded_Mesh :: struct {
	positions: [][3]f32,
	triangles: [dynamic]i32,
	source:    []i32,
}

// source in allocator, the rest scratch.
@(private = "file")
weld_mesh :: proc(mesh: Rig_Mesh_Part, allocator: runtime.Allocator) -> Welded_Mesh {
	w := Welded_Mesh{source = make([]i32, len(mesh.vertices), allocator)}
	ids := make(map[[3]u32]i32, len(mesh.vertices), context.temp_allocator)
	positions := make([dynamic][3]f32, 0, len(mesh.vertices), context.temp_allocator)
	for p, i in mesh.vertices {
		// -0 and +0 are one position.
		q := p + {0, 0, 0}
		key := transmute([3]u32)q
		id, found := ids[key]
		if !found {
			id = i32(len(positions))
			ids[key] = id
			append(&positions, q)
		}
		w.source[i] = id
	}
	w.positions = positions[:]
	w.triangles = make([dynamic]i32, 0, len(mesh.triangles), context.temp_allocator)
	for t := 0; t + 2 < len(mesh.triangles); t += 3 {
		a, b, c := w.source[mesh.triangles[t]], w.source[mesh.triangles[t + 1]], w.source[mesh.triangles[t + 2]]
		if a != b && b != c && c != a {
			append(&w.triangles, a, b, c)
		}
	}
	return w
}

// Components smaller than this share of the mesh's largest, and smaller
// than RIG_PROXY_SPECK_SIZE of the character's height, are dropped as stray
// specks (scan noise, debris inside a body).
@(private = "file")
RIG_PROXY_SPECK_SHARE :: f32(.005)
@(private = "file")
RIG_PROXY_SPECK_SIZE :: f32(.015)

// Marks the welded vertices of stray specks; returns how many were dropped.
@(private = "file")
drop_specks :: proc(w: ^Welded_Mesh, height: f32, dropped: []bool) -> int {
	n := len(w.positions)
	parent := make([]i32, n, context.temp_allocator)
	for i in 0 ..< n {
		parent[i] = i32(i)
	}
	find :: proc(parent: []i32, v: i32) -> i32 {
		r := v
		for parent[r] != r {
			r = parent[r]
		}
		x := v
		for parent[x] != r {
			next := parent[x]
			parent[x] = r
			x = next
		}
		return r
	}
	used := make([]bool, n, context.temp_allocator)
	for t := 0; t + 2 < len(w.triangles); t += 3 {
		a, b, c := w.triangles[t], w.triangles[t + 1], w.triangles[t + 2]
		used[a], used[b], used[c] = true, true, true
		ra, rb, rc := find(parent, a), find(parent, b), find(parent, c)
		parent[rb] = ra
		parent[find(parent, rc)] = ra
	}
	count := make([]i32, n, context.temp_allocator)
	lo := make([][3]f32, n, context.temp_allocator)
	hi := make([][3]f32, n, context.temp_allocator)
	largest: i32 = 0
	for i in 0 ..< n {
		if !used[i] {
			continue
		}
		r := find(parent, i32(i))
		if count[r] == 0 {
			lo[r], hi[r] = w.positions[i], w.positions[i]
		}
		count[r] += 1
		lo[r] = rig_vmin(lo[r], w.positions[i])
		hi[r] = rig_vmax(hi[r], w.positions[i])
		largest = max(largest, count[r])
	}
	total := 0
	for i in 0 ..< n {
		if !used[i] {
			// Not on any triangle: nothing to rig, weighted from its neighbours.
			dropped[i] = true
			continue
		}
		r := find(parent, i32(i))
		if f32(count[r]) < f32(largest) * RIG_PROXY_SPECK_SHARE && rig_length(hi[r] - lo[r]) < height * RIG_PROXY_SPECK_SIZE {
			dropped[i] = true
			total += 1
		}
	}
	if total == 0 {
		return 0
	}
	kept := 0
	for t := 0; t + 2 < len(w.triangles); t += 3 {
		if !dropped[w.triangles[t]] {
			w.triangles[kept], w.triangles[kept + 1], w.triangles[kept + 2] = w.triangles[t], w.triangles[t + 1], w.triangles[t + 2]
			kept += 3
		}
	}
	resize(&w.triangles, kept)
	return total
}

@(private = "file")
proxy_build :: proc(proxy: ^Rig_Proxy, dense: ^Rig_Character) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	allocator := context.allocator
	height := rig_character_height(dense)
	lo, hi := rig_character_minimum(dense), rig_character_maximum(dense)
	center := (lo + hi) * .5
	count := len(dense.meshes)
	welded := make([]Welded_Mesh, count, context.temp_allocator)
	total := 0
	for m, p in dense.meshes {
		welded[p] = weld_mesh(m, allocator)
		total += len(welded[p].positions)
	}
	if total <= RIG_PROXY_TARGET * 5 / 4 {
		return false
	}
	ratio := f32(RIG_PROXY_TARGET) / f32(total)
	proxy.dense = dense
	proxy.welded = make([][]i32, count)
	proxy.welded_to = make([][]i32, count)
	meshes := make([]Rig_Mesh_Part, count)
	notes := make([dynamic]string, 0, 2)
	specks := 0
	kept_vertices := 0
	for m, p in dense.meshes {
		w := &welded[p]
		proxy.welded[p] = w.source
		dropped := make([]bool, len(w.positions), context.temp_allocator)
		specks += drop_specks(w, height, dropped)
		vertices := len(w.positions)
		target := max(int(f32(vertices) * ratio), min(vertices, RIG_PROXY_MESH_MINIMUM))
		triangle_target := int(f64(len(w.triangles) / 3) * f64(target) / f64(max(vertices, 1)))
		positions, triangles, map_to := qem_simplify(w.positions, w.triangles[:], dropped, triangle_target, center, height, allocator)
		meshes[p] = Rig_Mesh_Part {
			name      = m.name,
			kind      = m.kind,
			vertices  = positions,
			triangles = triangles,
		}
		proxy.welded_to[p] = map_to
		kept_vertices += len(positions)
	}
	if specks > 0 {
		append(&notes, fmt.aprintf("%d vertices of stray specks were left out of the proxy and follow their nearest surface.", specks))
	}
	append(&notes, fmt.aprintf("Rigged on a %d-vertex proxy of the %d-vertex mesh, the weights then carried to every vertex.", kept_vertices, total))
	c := new(Rig_Character)
	c^ = dense^
	c.meshes = meshes
	c.embedded_textures = nil
	proxy.character = c
	proxy.notes = notes[:]
	return true
}

// ---- quadric edge collapse ----------------------------------------------------------------

@(private = "file")
Qem_Triangle :: struct {
	v:       [3]i32,
	err:     [4]f32,
	n:       [3]f32,
	deleted: bool,
	dirty:   bool,
}

@(private = "file")
Qem_Vertex :: struct {
	q:      [10]f64,
	p:      [3]f32,
	tstart: i32,
	tcount: i32,
	border: bool,
}

@(private = "file")
Qem_Ref :: struct {
	tid:     i32,
	tvertex: i32,
}

@(private = "file")
Qem :: struct {
	vertices:  []Qem_Vertex,
	triangles: [dynamic]Qem_Triangle,
	refs:      [dynamic]Qem_Ref,
	// Each collapsed vertex's survivor at the time, -1 for none.
	parent:    []i32,
	deleted:   int,
}

// Boundary planes weigh this much against a face's own.
@(private = "file")
QEM_BORDER_WEIGHT :: 10.0

// The quadric of a plane ax+by+cz+d=0 (upper triangle of its 4x4 outer
// product); shared with the LOD simplifier (lod_simplify.odin).
@(private)
qem_plane :: #force_inline proc "contextless" (a, b, c, d: f64) -> [10]f64 {
	return {a * a, a * b, a * c, a * d, b * b, b * c, b * d, c * c, c * d, d * d}
}

@(private = "file")
qem_det :: #force_inline proc "contextless" (m: [10]f64, a11, a12, a13, a21, a22, a23, a31, a32, a33: int) -> f64 {
	return m[a11] * m[a22] * m[a33] + m[a13] * m[a21] * m[a32] + m[a12] * m[a23] * m[a31] - m[a13] * m[a22] * m[a31] - m[a11] * m[a23] * m[a32] - m[a12] * m[a21] * m[a33]
}

@(private)
qem_vertex_error :: #force_inline proc "contextless" (q: [10]f64, p: [3]f32) -> f64 {
	x, y, z := f64(p.x), f64(p.y), f64(p.z)
	return q[0] * x * x + 2 * q[1] * x * y + 2 * q[2] * x * z + 2 * q[3] * x + q[4] * y * y + 2 * q[5] * y * z + 2 * q[6] * y + q[7] * z * z + 2 * q[8] * z + q[9]
}

// The error of collapsing an edge and where its vertex goes: the quadric's
// optimum, or the better end or midpoint when that is singular, on a
// boundary, or far off the edge.
@(private = "file")
qem_edge_error :: proc "contextless" (s: ^Qem, a, b: i32) -> (error: f64, p: [3]f32) {
	va, vb := &s.vertices[a], &s.vertices[b]
	q := va.q + vb.q
	if !(va.border && vb.border) {
		det := qem_det(q, 0, 1, 2, 1, 4, 5, 2, 5, 7)
		if det != 0 {
			x := -1 / det * qem_det(q, 1, 2, 3, 4, 5, 6, 5, 7, 8)
			y := 1 / det * qem_det(q, 0, 2, 3, 1, 5, 6, 2, 7, 8)
			z := -1 / det * qem_det(q, 0, 1, 3, 1, 4, 6, 2, 5, 8)
			p = {f32(x), f32(y), f32(z)}
			if rig_finite(p) && rig_distance_sq(p, (va.p + vb.p) * .5) <= rig_distance_sq(va.p, vb.p) * 4 {
				return qem_vertex_error(q, p), p
			}
		}
	}
	mid := (va.p + vb.p) * .5
	e1, e2, e3 := qem_vertex_error(q, va.p), qem_vertex_error(q, vb.p), qem_vertex_error(q, mid)
	error = min(e1, e2, e3)
	p = error == e1 ? va.p : error == e2 ? vb.p : mid
	return
}

@(private = "file")
qem_triangle_errors :: proc "contextless" (s: ^Qem, t: ^Qem_Triangle) {
	for j in 0 ..< 3 {
		e, _ := qem_edge_error(s, t.v[j], t.v[(j + 1) % 3])
		t.err[j] = f32(e)
	}
	t.err[3] = min(t.err[0], t.err[1], t.err[2])
}

// Forstmann's update_mesh: the live triangles compacted, each vertex's
// triangle list rebuilt; the first time also the quadrics and boundaries.
@(private = "file")
qem_update :: proc(s: ^Qem, iteration: int) {
	if iteration > 0 {
		kept := 0
		for t in s.triangles {
			if !t.deleted {
				s.triangles[kept] = t
				kept += 1
			}
		}
		resize(&s.triangles, kept)
	}
	for &v in s.vertices {
		v.tstart = 0
		v.tcount = 0
	}
	for t in s.triangles {
		for j in 0 ..< 3 {
			s.vertices[t.v[j]].tcount += 1
		}
	}
	start: i32 = 0
	for &v in s.vertices {
		v.tstart = start
		start += v.tcount
		v.tcount = 0
	}
	resize(&s.refs, len(s.triangles) * 3)
	for t, i in s.triangles {
		for j in 0 ..< 3 {
			v := &s.vertices[t.v[j]]
			s.refs[v.tstart + v.tcount] = {i32(i), i32(j)}
			v.tcount += 1
		}
	}
	if iteration != 0 {
		return
	}
	for &t in s.triangles {
		p0, p1, p2 := s.vertices[t.v[0]].p, s.vertices[t.v[1]].p, s.vertices[t.v[2]].p
		n := rig_normalize(rig_cross(p1 - p0, p2 - p0))
		if !rig_finite(n) {
			// A degenerate face: no plane, no facing.
			n = {}
		}
		t.n = n
		plane := qem_plane(f64(n.x), f64(n.y), f64(n.z), -f64(rig_dot(n, p0)))
		for j in 0 ..< 3 {
			s.vertices[t.v[j]].q += plane
		}
	}
	// Boundary edges (in one triangle only) get a plane through them,
	// upright on their face, so a boundary keeps its line.
	Seen :: struct {
		id:    i32,
		count: i32,
		tid:   i32,
	}
	seen := make([dynamic]Seen, 0, 32, context.temp_allocator)
	for &v, vi in s.vertices {
		clear(&seen)
		for k in 0 ..< v.tcount {
			r := s.refs[v.tstart + k]
			t := s.triangles[r.tid]
			outer: for j in 0 ..< 3 {
				id := t.v[j]
				if int(id) == vi {
					continue
				}
				for &e in seen {
					if e.id == id {
						e.count += 1
						continue outer
					}
				}
				append(&seen, Seen{id, 1, r.tid})
			}
		}
		for e in seen {
			if e.count != 1 {
				continue
			}
			v.border = true
			s.vertices[e.id].border = true
			if int(e.id) < vi {
				continue
			}
			a, b := v.p, s.vertices[e.id].p
			m := rig_normalize(rig_cross(b - a, s.triangles[e.tid].n))
			plane := qem_plane(f64(m.x), f64(m.y), f64(m.z), -f64(rig_dot(m, a))) * QEM_BORDER_WEIGHT
			v.q += plane
			s.vertices[e.id].q += plane
		}
	}
	for &t in s.triangles {
		qem_triangle_errors(s, &t)
	}
}

// Whether moving vertex i0 (collapsing i1 into it) to p turns or
// degenerates one of its other triangles; marks those it shares with i1.
@(private = "file")
qem_flipped :: proc "contextless" (s: ^Qem, p: [3]f32, i1: i32, v: ^Qem_Vertex, deleted: []bool) -> bool {
	for k in 0 ..< v.tcount {
		r := s.refs[v.tstart + k]
		t := &s.triangles[r.tid]
		if t.deleted {
			continue
		}
		id1, id2 := t.v[(r.tvertex + 1) % 3], t.v[(r.tvertex + 2) % 3]
		if id1 == i1 || id2 == i1 {
			deleted[k] = true
			continue
		}
		d1 := rig_normalize(s.vertices[id1].p - p)
		d2 := rig_normalize(s.vertices[id2].p - p)
		if abs(rig_dot(d1, d2)) > .999 {
			return true
		}
		n := rig_normalize(rig_cross(d1, d2))
		deleted[k] = false
		if t.n != {} && rig_dot(n, t.n) < .2 {
			return true
		}
		// No new slivers: the proxy is validated face by face.
		a, b := s.vertices[id1].p, s.vertices[id2].p
		quality := qem_quality(p, a, b)
		if quality < QEM_MINIMUM_QUALITY && quality < qem_quality(s.vertices[t.v[r.tvertex]].p, a, b) {
			return true
		}
	}
	return false
}

// A collapse may not leave a triangle below this shape quality (1 for an
// equilateral one) unless it was worse before.
@(private = "file")
QEM_MINIMUM_QUALITY :: f32(.3)

// 4√3·area over the summed squared edges: 1 equilateral, 0 degenerate.
@(private = "file")
qem_quality :: #force_inline proc "contextless" (a, b, c: [3]f32) -> f32 {
	edges := rig_distance_sq(a, b) + rig_distance_sq(b, c) + rig_distance_sq(c, a)
	return edges > 0 ? 2 * math.SQRT_THREE * rig_length(rig_cross(b - a, c - a)) / edges : 0
}

@(private = "file")
qem_update_triangles :: proc(s: ^Qem, i0: i32, v: ^Qem_Vertex, deleted: []bool) {
	for k in 0 ..< v.tcount {
		r := s.refs[v.tstart + k]
		t := &s.triangles[r.tid]
		if t.deleted {
			continue
		}
		if deleted[k] {
			t.deleted = true
			s.deleted += 1
			continue
		}
		t.v[r.tvertex] = i0
		t.dirty = true
		qem_triangle_errors(s, t)
		append(&s.refs, r)
	}
}

// Simplifies a welded mesh (dropped vertices left out) to about target
// triangles; returns the proxy's positions and triangles and each welded
// vertex's proxy vertex (-1 for dropped ones). Works in units of the
// character's height about its center, so the error thresholds hold at
// any scale.
@(private = "file")
qem_simplify :: proc(positions: [][3]f32, triangles: []i32, dropped: []bool, target: int, center: [3]f32, height: f32, allocator: runtime.Allocator) -> (out_positions: [][3]f32, out_triangles: []i32, map_to: []i32) {
	n := len(positions)
	s: Qem
	s.vertices = make([]Qem_Vertex, n, context.temp_allocator)
	s.parent = make([]i32, n, context.temp_allocator)
	scale := 1 / max(height, 1e-6)
	for p, i in positions {
		s.vertices[i].p = (p - center) * scale
		s.parent[i] = -1
	}
	s.triangles = make([dynamic]Qem_Triangle, 0, len(triangles) / 3, context.temp_allocator)
	for t := 0; t + 2 < len(triangles); t += 3 {
		append(&s.triangles, Qem_Triangle{v = {triangles[t], triangles[t + 1], triangles[t + 2]}})
	}
	s.refs = make([dynamic]Qem_Ref, 0, len(triangles), context.temp_allocator)
	start_count := len(s.triangles)
	deleted0 := make([dynamic]bool, 0, 32, context.temp_allocator)
	deleted1 := make([dynamic]bool, 0, 32, context.temp_allocator)
	if start_count > target {
		for iteration in 0 ..< 100 {
			if start_count - s.deleted <= target || rig_cancelled() {
				break
			}
			if iteration % 5 == 0 {
				qem_update(&s, iteration)
			}
			for &t in s.triangles {
				t.dirty = false
			}
			threshold := f32(1e-9 * math.pow(f64(iteration + 3), 7))
			for i in 0 ..< len(s.triangles) {
				t := &s.triangles[i]
				if t.err[3] > threshold || t.deleted || t.dirty {
					continue
				}
				for j in 0 ..< 3 {
					if t.err[j] >= threshold {
						continue
					}
					i0, i1 := t.v[j], t.v[(j + 1) % 3]
					v0, v1 := &s.vertices[i0], &s.vertices[i1]
					if v0.border != v1.border {
						continue
					}
					_, p := qem_edge_error(&s, i0, i1)
					resize(&deleted0, int(v0.tcount))
					resize(&deleted1, int(v1.tcount))
					if qem_flipped(&s, p, i1, v0, deleted0[:]) || qem_flipped(&s, p, i0, v1, deleted1[:]) {
						continue
					}
					v0.p = p
					v0.q += v1.q
					tstart := i32(len(s.refs))
					qem_update_triangles(&s, i0, v0, deleted0[:])
					qem_update_triangles(&s, i0, v1, deleted1[:])
					tcount := i32(len(s.refs)) - tstart
					if tcount <= v0.tcount {
						if tcount > 0 {
							copy(s.refs[v0.tstart:v0.tstart + tcount], s.refs[tstart:tstart + tcount])
						}
					} else {
						v0.tstart = tstart
					}
					v0.tcount = tcount
					s.parent[i1] = i0
					break
				}
				if start_count - s.deleted <= target {
					break
				}
			}
		}
	}
	// The survivors, in order; every other vertex follows its collapses.
	index := make([]i32, n, context.temp_allocator)
	for i in 0 ..< n {
		index[i] = -1
	}
	kept := make([dynamic]i32, 0, len(s.triangles) * 3, allocator)
	count: i32 = 0
	for t in s.triangles {
		if t.deleted {
			continue
		}
		a, b, c := t.v[0], t.v[1], t.v[2]
		if a == b || b == c || c == a {
			continue
		}
		for v in t.v {
			if index[v] < 0 {
				index[v] = count
				count += 1
			}
		}
		append(&kept, index[a], index[b], index[c])
	}
	out_positions = make([][3]f32, count, allocator)
	for i in 0 ..< n {
		if index[i] >= 0 {
			out_positions[index[i]] = s.vertices[i].p * height + center
		}
	}
	map_to = make([]i32, n, allocator)
	for i in 0 ..< n {
		if dropped[i] {
			map_to[i] = -1
			continue
		}
		r := i32(i)
		for s.parent[r] >= 0 {
			r = s.parent[r]
		}
		map_to[i] = index[r]
	}
	return out_positions, kept[:], map_to
}
