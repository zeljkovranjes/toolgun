// 3D Delaunay tetrahedralisation by Bowyer-Watson insertion, robust on any
// input: points are snapped onto an integer grid of 2^GRID_BITS cells across
// their bounding box, where the orientation and in-sphere predicates are
// exact in 128-bit integers, and the hull is closed by "ghost" tetrahedra on a
// vertex at infinity (as CGAL does), so no bounding simplex distorts it.
// Coincident points are merged; points that do not span 3D (all coplanar or
// collinear) give no tetrahedra.
//
// A scratch keeps every buffer between calls, so a mesh per frame does not
// allocate once the buffers have grown.
package delaunay

import "core:slice"

// Grid resolution: coordinates in 0..2^GRID_BITS. With 20 bits every
// in-sphere determinant stays below 2^113.
GRID_BITS :: 20

// The vertex at infinity.
INF :: i32(-1)

// A tetrahedron: four vertices, positively oriented, and the tetrahedron
// across the face opposite each (-1 for none while building).
@(private)
Tet :: struct {
	v:     [4]i32,
	n:     [4]i32,
	alive: bool,
	// Marks the insertion that put it in the cavity.
	mark:  u32,
}

// The vertices of the face opposite vertex i, ordered so vertex i is on its
// positive side.
@(private)
FACE := [4][3]int{{1, 3, 2}, {0, 2, 3}, {0, 3, 1}, {0, 1, 2}}

Scratch :: struct {
	grid:     [][3]i64,
	// The point each one is merged into (itself for most).
	same_as:  []i32,
	tets:     [dynamic]Tet,
	free:     [dynamic]i32,
	cavity:   [dynamic]i32,
	stack:    [dynamic]i32,
	boundary: [dynamic][2]i32,
	made:     [dynamic]i32,
	faces:    map[[3]i32][2]i32,
	stamp:    u32,
	// The finite tetrahedra of the last build.
	result:   [dynamic][4]i32,
}

scratch_init :: proc(s: ^Scratch, allocator := context.allocator) {
	s.tets = make([dynamic]Tet, allocator)
	s.free = make([dynamic]i32, allocator)
	s.cavity = make([dynamic]i32, allocator)
	s.stack = make([dynamic]i32, allocator)
	s.boundary = make([dynamic][2]i32, allocator)
	s.made = make([dynamic]i32, allocator)
	s.faces = make(map[[3]i32][2]i32, allocator)
	s.result = make([dynamic][4]i32, allocator)
}

scratch_destroy :: proc(s: ^Scratch) {
	delete(s.grid)
	delete(s.same_as)
	delete(s.tets)
	delete(s.free)
	delete(s.cavity)
	delete(s.stack)
	delete(s.boundary)
	delete(s.made)
	delete(s.faces)
	delete(s.result)
}

// Tetrahedralises points; the finite tetrahedra (indices into points, each
// positively oriented on the grid) are in s.result, and s.same_as gives the
// point each coincident one was merged into. False when the points do not
// span 3D (s.result is then empty).
build :: proc(s: ^Scratch, points: [][3]f32) -> bool {
	n := len(points)
	clear(&s.tets)
	clear(&s.free)
	clear(&s.result)
	if len(s.grid) < n {
		delete(s.grid)
		delete(s.same_as)
		s.grid = make([][3]i64, n)
		s.same_as = make([]i32, n)
	}
	if n < 4 {
		for i in 0 ..< n {
			s.same_as[i] = i32(i)
		}
		return false
	}
	snap(s, points)

	// The first simplex: four points that span 3D.
	i0 := 0
	i1, i2, i3 := -1, -1, -1
	for i in 1 ..< n {
		if s.grid[i] != s.grid[i0] {
			i1 = i
			break
		}
	}
	if i1 < 0 {
		return false
	}
	for i in i1 + 1 ..< n {
		if cross(s.grid[i0], s.grid[i1], s.grid[i]) != {} {
			i2 = i
			break
		}
	}
	if i2 < 0 {
		return false
	}
	for i in i2 + 1 ..< n {
		if orient(s.grid[i0], s.grid[i1], s.grid[i2], s.grid[i]) != 0 {
			i3 = i
			break
		}
	}
	if i3 < 0 {
		return false
	}
	first := [4]i32{i32(i0), i32(i1), i32(i2), i32(i3)}
	if orient(s.grid[i0], s.grid[i1], s.grid[i2], s.grid[i3]) < 0 {
		first[0], first[1] = first[1], first[0]
	}
	start := new_tet(s, first)
	// A ghost on each face, its outside (the infinite vertex's side) positive.
	clear(&s.faces)
	clear(&s.made)
	append(&s.made, start)
	for i in 0 ..< 4 {
		f := FACE[i]
		v := s.tets[start].v
		ghost := new_tet(s, {v[f[0]], v[f[2]], v[f[1]], INF})
		s.tets[start].n[i] = ghost
		s.tets[ghost].n[3] = start
		append(&s.made, ghost)
	}
	link_made(s)

	// Merged points never enter.
	for i in 0 ..< n {
		s.same_as[i] = i32(i)
	}
	order := [4]int{i0, i1, i2, i3}
	for i in 0 ..< n {
		if slice.contains(order[:], i) {
			continue
		}
		if dup := duplicate_of(s, i, order[:]); dup >= 0 {
			s.same_as[i] = i32(dup)
			continue
		}
		insert(s, i32(i))
	}
	for t in s.tets {
		if t.alive && t.v[3] != INF {
			append(&s.result, t.v)
		}
	}
	return true
}

// The point an earlier one sits on, on the grid, or -1.
@(private)
duplicate_of :: proc(s: ^Scratch, i: int, first: []int) -> int {
	for j in 0 ..< i {
		if s.grid[j] == s.grid[i] && s.same_as[j] == i32(j) {
			return j
		}
	}
	for j in first {
		if j > i && s.grid[j] == s.grid[i] {
			return j
		}
	}
	return -1
}

// Points onto the integer grid over their bounding box.
@(private)
snap :: proc(s: ^Scratch, points: [][3]f32) {
	lo := [3]f64{max(f64), max(f64), max(f64)}
	hi := -lo
	for p in points {
		for k in 0 ..< 3 {
			lo[k] = min(lo[k], f64(p[k]))
			hi[k] = max(hi[k], f64(p[k]))
		}
	}
	extent := max(hi.x - lo.x, hi.y - lo.y, hi.z - lo.z)
	scale := extent > 0 ? f64(i64(1) << GRID_BITS) / extent : 1
	for p, i in points {
		for k in 0 ..< 3 {
			s.grid[i][k] = i64((f64(p[k]) - lo[k]) * scale + 0.5)
		}
	}
}

@(private)
new_tet :: proc(s: ^Scratch, v: [4]i32) -> i32 {
	t := Tet{v = v, n = {-1, -1, -1, -1}, alive = true}
	if len(s.free) > 0 {
		at := pop(&s.free)
		s.tets[at] = t
		return at
	}
	append(&s.tets, t)
	return i32(len(s.tets) - 1)
}

// Adds point p: removes every tetrahedron whose circumsphere holds it (the
// cavity, connected and star-shaped from p) and joins p to the cavity's
// boundary faces.
@(private)
insert :: proc(s: ^Scratch, p: i32) {
	s.stamp += 1
	seed := i32(-1)
	for t, i in s.tets {
		if t.alive && conflicts(s, t, p) {
			seed = i32(i)
			break
		}
	}
	if seed < 0 {
		return
	}
	clear(&s.cavity)
	clear(&s.stack)
	clear(&s.boundary)
	s.tets[seed].mark = s.stamp
	append(&s.stack, seed)
	for len(s.stack) > 0 {
		t := pop(&s.stack)
		append(&s.cavity, t)
		for k in 0 ..< 4 {
			u := s.tets[t].n[k]
			if s.tets[u].mark == s.stamp {
				continue
			}
			if conflicts(s, s.tets[u], p) {
				s.tets[u].mark = s.stamp
				append(&s.stack, u)
			} else {
				append(&s.boundary, [2]i32{t, i32(k)})
			}
		}
	}
	clear(&s.made)
	clear(&s.faces)
	for b in s.boundary {
		t, k := b[0], int(b[1])
		outside := s.tets[t].n[k]
		v := s.tets[t].v
		f := FACE[k]
		x, y, z := v[f[0]], v[f[1]], v[f[2]]
		// (x, y, z, p) is positive; the infinite vertex goes last by an even
		// permutation.
		nv: [4]i32
		switch {
		case x == INF:
			nv = {p, z, y, x}
		case y == INF:
			nv = {x, z, p, y}
		case z == INF:
			nv = {y, x, p, z}
		case:
			nv = {x, y, z, p}
		}
		made := new_tet(s, nv)
		// The face away from p is the boundary face.
		for j in 0 ..< 4 {
			if nv[j] == p {
				s.tets[made].n[j] = outside
			}
		}
		for j in 0 ..< 4 {
			if s.tets[outside].n[j] == t {
				s.tets[outside].n[j] = made
			}
		}
		append(&s.made, made)
	}
	for t in s.cavity {
		s.tets[t].alive = false
		append(&s.free, t)
	}
	link_made(s)
}

// Links the new tetrahedra to each other across the faces they share (all
// but those already linked).
@(private)
link_made :: proc(s: ^Scratch) {
	for t in s.made {
		for j in 0 ..< 4 {
			if s.tets[t].n[j] >= 0 {
				continue
			}
			v := s.tets[t].v
			f := FACE[j]
			key := [3]i32{v[f[0]], v[f[1]], v[f[2]]}
			slice.sort(key[:])
			if other, found := s.faces[key]; found {
				s.tets[t].n[j] = other[0]
				s.tets[other[0]].n[other[1]] = t
				delete_key(&s.faces, key)
			} else {
				s.faces[key] = {t, i32(j)}
			}
		}
	}
}

// Whether p is inside a tetrahedron's circumsphere: for a ghost, beyond its
// hull face, or on that face's plane inside its circumcircle.
@(private)
conflicts :: proc(s: ^Scratch, t: Tet, p: i32) -> bool {
	g := s.grid
	if t.v[3] == INF {
		a, b, c := g[t.v[0]], g[t.v[1]], g[t.v[2]]
		o := orient(a, b, c, g[p])
		if o != 0 {
			return o > 0
		}
		return in_circle(a, b, c, g[p])
	}
	a, b, c, d := g[t.v[0]], g[t.v[1]], g[t.v[2]], g[t.v[3]]
	return in_sphere_raw(a, b, c, d, g[p]) < 0
}

// The sign of det[b-a, c-a, d-a]: positive when d is on the positive side
// of a, b, c.
orient :: proc(a, b, c, d: [3]i64) -> int {
	return sign(det3(b - a, c - a, d - a))
}

@(private)
cross :: proc(a, b, c: [3]i64) -> [3]i64 {
	u, v := b - a, c - a
	return {u.y * v.z - u.z * v.y, u.z * v.x - u.x * v.z, u.x * v.y - u.y * v.x}
}

@(private)
det3 :: proc(u, v, w: [3]i64) -> i128 {
	return i128(u.x) * (i128(v.y) * i128(w.z) - i128(v.z) * i128(w.y)) - i128(u.y) * (i128(v.x) * i128(w.z) - i128(v.z) * i128(w.x)) + i128(u.z) * (i128(v.x) * i128(w.y) - i128(v.y) * i128(w.x))
}

@(private)
sign :: proc(x: i128) -> int {
	return x > 0 ? 1 : x < 0 ? -1 : 0
}

// 1 when e is strictly inside the circumsphere of a, b, c, d (of either
// orientation), 0 on it, -1 outside; 0 for a flat a, b, c, d.
in_sphere :: proc(a, b, c, d, e: [3]i64) -> int {
	return -sign(in_sphere_raw(a, b, c, d, e)) * orient(a, b, c, d)
}

// det[[a-e, |a-e|^2], [b-e, ...], [c-e, ...], [d-e, ...]]: negative when e is
// inside the circumsphere of a positively oriented a, b, c, d.
@(private)
in_sphere_raw :: proc(a, b, c, d, e: [3]i64) -> i128 {
	pa, pb, pc, pd := a - e, b - e, c - e, d - e
	la := i128(pa.x * pa.x + pa.y * pa.y + pa.z * pa.z)
	lb := i128(pb.x * pb.x + pb.y * pb.y + pb.z * pb.z)
	lc := i128(pc.x * pc.x + pc.y * pc.y + pc.z * pc.z)
	ld := i128(pd.x * pd.x + pd.y * pd.y + pd.z * pd.z)
	return -la * det3(pb, pc, pd) + lb * det3(pa, pc, pd) - lc * det3(pa, pb, pd) + ld * det3(pa, pb, pc)
}

// Whether p, on the plane of a, b, c, is strictly inside their circumcircle:
// inside the sphere through them and a point off the plane.
@(private)
in_circle :: proc(a, b, c, p: [3]i64) -> bool {
	n := cross(a, b, c)
	k := 0
	for i in 1 ..< 3 {
		if abs(n[i]) > abs(n[k]) {
			k = i
		}
	}
	q := a
	q[k] += 1
	o := orient(a, b, c, q)
	if o == 0 {
		return false
	}
	return sign(in_sphere_raw(a, b, c, q, p)) * o < 0
}

// Every point's neighbours along the tetrahedra's edges, as offsets into
// list (start[i] ..< start[i+1]); a merged point and the one it was merged
// into are each other's neighbours. edges is scratch.
neighbours :: proc(s: ^Scratch, n: int, start: ^[dynamic]i32, list: ^[dynamic]i32, edges: ^[dynamic]u64) {
	clear(edges)
	for t in s.result {
		for i in 0 ..< 4 {
			for j in i + 1 ..< 4 {
				a, b := u64(t[i]), u64(t[j])
				append(edges, min(a, b) << 32 | max(a, b), max(a, b) << 32 | min(a, b))
			}
		}
	}
	for i in 0 ..< n {
		if r := s.same_as[i]; r != i32(i) {
			a, b := u64(i), u64(r)
			append(edges, a << 32 | b, b << 32 | a)
		}
	}
	slice.sort(edges[:])
	resize(start, n + 1)
	clear(list)
	at := 0
	for i in 0 ..< n {
		start[i] = i32(len(list))
		for at < len(edges) && int(edges[at] >> 32) == i {
			b := i32(edges[at] & 0xffff_ffff)
			if len(list) == int(start[i]) || list[len(list) - 1] != b {
				append(list, b)
			}
			at += 1
		}
	}
	start[n] = i32(len(list))
}
