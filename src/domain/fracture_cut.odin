// The cutting under Gibs: a closed surface clipped by a plane and
// closed again over the cut. A surface is a chain of triangles in which every
// edge is walked once each way ("balanced"); clipping one leaves segments on
// the plane that always join into loops, so filling the loops closes it
// again whatever the input was: self crossing, several shells or full of
// slivers. Welding vertices keeps a chain balanced too, which is what lets
// the pieces be cleaned up without opening them.
package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

// What a triangle of a piece is.
@(private)
Frac_Kind :: enum u8 {
	// The model's own surface: src is its triangle, w its corners in it.
	Outside,
	// A surface the model lacks that is no cut: a filled opening, a sheet's
	// rim, a hollow part's inner wall.
	Wall,
	// A cut, against the cell key.
	Cut,
	// The face a slice made, laid out about the source's cap key.
	Slice,
}

@(private)
Frac_Tri :: struct {
	p:    [3]u32,
	// The model's triangle its corners' normals and coordinates come from, -1
	// for none; flip turns its normals over.
	src:  i32,
	key:  i32,
	// The solid it belongs to.
	solid: i32,
	kind: Frac_Kind,
	flip: bool,
	// Its corners in src: weights of src's second and third vertex.
	w:    [3][2]f32,
}

@(private)
Frac_Chain :: struct {
	points: [dynamic][3]f64,
	tris:   [dynamic]Frac_Tri,
}

// What clipping needs beside the chain, kept from one plane to the next.
@(private)
Frac_Scratch :: struct {
	side:     [dynamic]f64,
	remap:    [dynamic]u32,
	points:   [dynamic][3]f64,
	tris:     [dynamic]Frac_Tri,
	cut:      map[u64]u32,
	segments: [dynamic][2]u32,
	fill:     Frac_Fill,
}

@(private)
frac_edge_key :: #force_inline proc "contextless" (a, b: u32) -> u64 {
	return a < b ? u64(a) << 32 | u64(b) : u64(b) << 32 | u64(a)
}

// Keeps the part of the chain where dot(n, p) - d is under 0 and closes it
// over the plane, the new faces keyed key. on_kept: points on the plane count
// as kept; the cell on the other side passes false, so each triangle in the
// plane goes to one of the two and none is lost or doubled.
@(private)
frac_clip :: proc(c: ^Frac_Chain, s: ^Frac_Scratch, n: [3]f64, d: f64, snap: f64, on_kept: bool, key, solid: i32) {
	resize(&s.side, len(c.points))
	inside, outside := 0, 0
	for p, i in c.points {
		v := hull_dot(n, p) - d
		if abs(v) < snap {
			v = 0
		}
		s.side[i] = v
		if v < 0 || v == 0 && on_kept {
			inside += 1
		} else {
			outside += 1
		}
	}
	if outside == 0 {
		return
	}
	if inside == 0 {
		clear(&c.points)
		clear(&c.tris)
		return
	}
	kept :: #force_inline proc "contextless" (v: f64, on_kept: bool) -> bool {
		return v < 0 || v == 0 && on_kept
	}
	resize(&s.remap, len(c.points))
	clear(&s.points)
	clear(&s.tris)
	clear(&s.cut)
	clear(&s.segments)
	for p, i in c.points {
		if kept(s.side[i], on_kept) {
			s.remap[i] = u32(len(s.points))
			append(&s.points, p)
		} else {
			s.remap[i] = max(u32)
		}
	}
	cross_at :: proc(c: ^Frac_Chain, s: ^Frac_Scratch, a, b: u32) -> (id: u32, t: f32) {
		// From the lower index to the higher, so both triangles on an edge
		// and both cells on a plane get the same point.
		lo, hi := min(a, b), max(a, b)
		sl, sh := s.side[lo], s.side[hi]
		k := sl / (sl - sh)
		t = f32(a == lo ? k : 1 - k)
		key := frac_edge_key(a, b)
		found: bool
		if id, found = s.cut[key]; found {
			return
		}
		id = u32(len(s.points))
		append(&s.points, c.points[lo] + (c.points[hi] - c.points[lo]) * k)
		s.cut[key] = id
		return
	}
	for t in c.tris {
		count := 0
		in_: [3]bool
		for v, k in t.p {
			in_[k] = kept(s.side[v], on_kept)
			count += in_[k] ? 1 : 0
		}
		switch count {
		case 0:
		case 3:
			o := t
			o.p = {s.remap[t.p[0]], s.remap[t.p[1]], s.remap[t.p[2]]}
			append(&s.tris, o)
		case 1:
			k := in_[0] ? 0 : in_[1] ? 1 : 2
			b, e := (k + 1) % 3, (k + 2) % 3
			pb, tb := cross_at(c, s, t.p[k], t.p[b])
			pe, te := cross_at(c, s, t.p[k], t.p[e])
			o := t
			o.p = {s.remap[t.p[k]], pb, pe}
			o.w = {t.w[k], t.w[k] + (t.w[b] - t.w[k]) * tb, t.w[k] + (t.w[e] - t.w[k]) * te}
			append(&s.tris, o)
			append(&s.segments, [2]u32{pe, pb})
		case 2:
			// The corner cut off, and the two kept in order after it.
			k := !in_[0] ? 0 : !in_[1] ? 1 : 2
			b, e := (k + 1) % 3, (k + 2) % 3
			pb, tb := cross_at(c, s, t.p[b], t.p[k])
			pe, te := cross_at(c, s, t.p[e], t.p[k])
			wb := t.w[b] + (t.w[k] - t.w[b]) * tb
			we := t.w[e] + (t.w[k] - t.w[e]) * te
			ob, oe := s.remap[t.p[b]], s.remap[t.p[e]]
			o := t
			if hull_length(s.points[ob] - s.points[pe]) <= hull_length(s.points[oe] - s.points[pb]) {
				o.p, o.w = {ob, oe, pe}, {t.w[b], t.w[e], we}
				append(&s.tris, o)
				o.p, o.w = {ob, pe, pb}, {t.w[b], we, wb}
			} else {
				o.p, o.w = {ob, oe, pb}, {t.w[b], t.w[e], wb}
				append(&s.tris, o)
				o.p, o.w = {oe, pe, pb}, {t.w[e], we, wb}
			}
			append(&s.tris, o)
			append(&s.segments, [2]u32{pb, pe})
		}
	}
	if len(s.segments) > 0 {
		face := Frac_Tri {
			src   = -1,
			key   = key,
			solid = solid,
			kind  = .Cut,
		}
		frac_fill(&s.fill, s.points[:], s.segments[:], n, &s.tris, face)
	}
	c.points, s.points = s.points, c.points
	c.tris, s.tris = s.tris, c.tris
}

// ---- filling loops --------------------------------------------------------------------------

// A polygon's vertex in the ring it is clipped from.
@(private)
Frac_Node :: struct {
	p:          [2]f64,
	id:         u32,
	prev, next: i32,
	reflex:     bool,
}

@(private)
Frac_Loop :: struct {
	first, count: int,
	area:         f64,
	outer:        int,
	right:        f64,
}

@(private)
Frac_Fill :: struct {
	local:  map[u32]i32,
	ids:    [dynamic]u32,
	// Segments leaving each point, as lists.
	head:   [dynamic]i32,
	after:  [dynamic]i32,
	path:   [dynamic]i32,
	place:  [dynamic]i32,
	flat:   [dynamic][2]f64,
	ring:   [dynamic]i32,
	loops:  [dynamic]Frac_Loop,
	nodes:  [dynamic]Frac_Node,
	holes:  [dynamic]int,
}

// Two axes across n, right handed: u x v = n.
@(private)
frac_basis :: proc "contextless" (n: [3]f64) -> (u, v: [3]f64) {
	a := abs(n.z) < 0.9 ? [3]f64{0, 0, 1} : [3]f64{1, 0, 0}
	u = hull_normalize(hull_cross(a, n))
	v = hull_cross(n, u)
	return
}

@(private)
frac_cross2 :: #force_inline proc "contextless" (a, b, c: [2]f64) -> f64 {
	return (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
}

// Fills the loops directed segments make with triangles that walk each
// segment once, facing n: counter clockwise loops seen from n's tip are
// outlines, clockwise ones holes in the outline around them.
@(private)
frac_fill :: proc(f: ^Frac_Fill, points: [][3]f64, segments: [][2]u32, n: [3]f64, out: ^[dynamic]Frac_Tri, face: Frac_Tri) {
	clear(&f.local)
	clear(&f.ids)
	clear(&f.head)
	clear(&f.after)
	clear(&f.flat)
	clear(&f.ring)
	clear(&f.loops)
	u, v := frac_basis(n)
	origin := points[segments[0][0]]
	local_of :: proc(f: ^Frac_Fill, points: [][3]f64, id: u32, origin, u, v: [3]f64) -> i32 {
		if i, ok := f.local[id]; ok {
			return i
		}
		i := i32(len(f.ids))
		f.local[id] = i
		append(&f.ids, id)
		append(&f.head, -1)
		q := points[id] - origin
		append(&f.flat, [2]f64{hull_dot(q, u), hull_dot(q, v)})
		return i
	}
	resize(&f.after, len(segments))
	ends := make([][2]i32, len(segments), context.temp_allocator)
	for s, i in segments {
		ends[i] = {local_of(f, points, s[0], origin, u, v), local_of(f, points, s[1], origin, u, v)}
	}
	for i := len(segments) - 1; i >= 0; i -= 1 {
		a := ends[i][0]
		f.after[i] = f.head[a]
		f.head[a] = i32(i)
	}
	resize(&f.place, len(f.ids))
	for &p in f.place {
		p = -1
	}
	// Walked from each point while it has segments left; a point met again
	// closes a loop of its own.
	for start in 0 ..< len(f.ids) {
		for f.head[start] >= 0 {
			clear(&f.path)
			at := i32(start)
			append(&f.path, at)
			f.place[at] = 0
			for f.head[at] >= 0 {
				segment := f.head[at]
				f.head[at] = f.after[segment]
				at = ends[segment][1]
				if f.place[at] >= 0 {
					from := int(f.place[at])
					first := len(f.ring)
					for k in from ..< len(f.path) {
						append(&f.ring, f.path[k])
						f.place[f.path[k]] = -1
					}
					resize(&f.path, from)
					if len(f.ring) - first > 2 {
						append(&f.loops, Frac_Loop{first = first, count = len(f.ring) - first, outer = -1})
					}
				}
				f.place[at] = i32(len(f.path))
				append(&f.path, at)
			}
			for k in f.path {
				f.place[k] = -1
			}
		}
	}
	for &l in f.loops {
		ring := f.ring[l.first:l.first + l.count]
		l.right = -math.F64_MAX
		for i in 0 ..< len(ring) {
			a, b := f.flat[ring[i]], f.flat[ring[(i + 1) % len(ring)]]
			l.area += a.x * b.y - a.y * b.x
			l.right = max(l.right, a.x)
		}
		l.area /= 2
	}
	// Each hole to the smallest outline around it.
	for &hole, h in f.loops {
		if hole.area >= 0 {
			continue
		}
		best := math.F64_MAX
		for outline, o in f.loops {
			if o == h || outline.area <= -hole.area || outline.area >= best || outline.right < hole.right {
				continue
			}
			inside := 0
			tries := min(3, hole.count)
			for k in 0 ..< tries {
				q := f.flat[f.ring[hole.first + k * hole.count / tries]]
				inside += frac_in_ring(f, outline, q) ? 1 : -1
			}
			if inside > 0 {
				best, hole.outer = outline.area, o
			}
		}
	}
	for l, i in f.loops {
		if l.area < 0 && l.outer >= 0 {
			continue
		}
		clear(&f.nodes)
		reverse := l.area < 0
		size := frac_ring_nodes(f, l, reverse)
		if !reverse {
			// The hole furthest right first, so a bridge never crosses one
			// not joined yet.
			clear(&f.holes)
			for h, k in f.loops {
				if h.outer == i && h.area < 0 {
					append(&f.holes, k)
				}
			}
			for a in 1 ..< len(f.holes) {
				for b := a; b > 0 && f.loops[f.holes[b]].right > f.loops[f.holes[b - 1]].right; b -= 1 {
					f.holes[b], f.holes[b - 1] = f.holes[b - 1], f.holes[b]
				}
			}
			for h in f.holes {
				size += frac_bridge(f, f.loops[h])
			}
		}
		frac_ears(f, 0, size, reverse, l.area, out, face)
	}
}

@(private = "file")
frac_in_ring :: proc(f: ^Frac_Fill, l: Frac_Loop, q: [2]f64) -> bool {
	ring := f.ring[l.first:l.first + l.count]
	inside := false
	b := f.flat[ring[len(ring) - 1]]
	for r in ring {
		a := f.flat[r]
		if (a.y > q.y) != (b.y > q.y) && q.x < (b.x - a.x) * (q.y - a.y) / (b.y - a.y) + a.x {
			inside = !inside
		}
		b = a
	}
	return inside
}

@(private = "file")
frac_ring_nodes :: proc(f: ^Frac_Fill, l: Frac_Loop, reverse: bool) -> int {
	first := i32(len(f.nodes))
	n := i32(l.count)
	for k in 0 ..< n {
		at := f.ring[l.first + int(reverse ? n - 1 - k : k)]
		append(&f.nodes, Frac_Node{p = f.flat[at], id = f.ids[at], prev = first + (k + n - 1) % n, next = first + (k + 1) % n})
	}
	return int(n)
}

// Joins a hole into the outline of node 0 by an edge walked both ways, from
// the hole's rightmost point to a vertex it sees (David Eberly's
// "Triangulation by Ear Clipping"). Gives the nodes added.
@(private = "file")
frac_bridge :: proc(f: ^Frac_Fill, hole: Frac_Loop) -> int {
	first := i32(len(f.nodes))
	added := frac_ring_nodes(f, hole, false)
	m := first
	for k in first ..< i32(len(f.nodes)) {
		if f.nodes[k].p.x > f.nodes[m].p.x {
			m = k
		}
	}
	q := f.nodes[m].p
	// The outline's edge nearest to the right on q's line.
	best, near := i32(-1), math.F64_MAX
	hit: [2]f64
	at := i32(0)
	for {
		a, b := f.nodes[at], f.nodes[f.nodes[at].next]
		if (a.p.y <= q.y) && (b.p.y >= q.y) && a.p.y != b.p.y {
			x := a.p.x + (q.y - a.p.y) / (b.p.y - a.p.y) * (b.p.x - a.p.x)
			if x >= q.x && x < near {
				near, hit = x, {x, q.y}
				best = a.p.x > b.p.x ? at : a.next
			}
		}
		at = a.next
		if at == 0 {
			break
		}
	}
	if best < 0 {
		// Nothing to its right (a crossing outline): the nearest vertex.
		for {
			d := linalg.length(f.nodes[at].p - q)
			if d < near {
				near, best = d, at
			}
			at = f.nodes[at].next
			if at == 0 {
				break
			}
		}
	} else if f.nodes[best].p != hit {
		// A vertex inside the triangle q, hit, best hides best: the one at
		// the smallest angle to the line is seen.
		p := f.nodes[best].p
		slope := math.F64_MAX
		start := best
		at = start
		for {
			r := f.nodes[at].p
			if at != start && r.x >= q.x && r != q && frac_in_tri(r, q, hit, p) {
				tangent := abs(q.y - r.y) / max(r.x - q.x, 1e-300)
				if tangent < slope || tangent == slope && r.x < f.nodes[best].p.x {
					slope, best = tangent, at
				}
			}
			at = f.nodes[at].next
			if at == start {
				break
			}
		}
	}
	// Where bridges already meet, the corner q lies in.
	{
		p, i := f.nodes[best].p, best
		for _ in 0 ..< len(f.nodes) {
			if f.nodes[i].p == p {
				a, b := f.nodes[f.nodes[i].prev].p, f.nodes[f.nodes[i].next].p
				x, y := frac_cross2(a, p, q) >= 0, frac_cross2(p, b, q) >= 0
				if frac_cross2(a, p, b) > 0 ? x && y : x || y {
					best = i
					break
				}
			}
			i = f.nodes[i].next
			if i == best {
				break
			}
		}
	}
	// best -> m ... m' -> best'
	m2, b2 := i32(len(f.nodes)), i32(len(f.nodes)) + 1
	after_best, before_m := f.nodes[best].next, f.nodes[m].prev
	append(&f.nodes, Frac_Node{p = f.nodes[m].p, id = f.nodes[m].id, prev = before_m, next = b2})
	append(&f.nodes, Frac_Node{p = f.nodes[best].p, id = f.nodes[best].id, prev = m2, next = after_best})
	f.nodes[before_m].next = m2
	f.nodes[after_best].prev = b2
	f.nodes[best].next = m
	f.nodes[m].prev = best
	return added + 2
}

// Whether p is in the triangle, its edges included, whichever way it turns.
@(private = "file")
frac_in_tri :: #force_inline proc "contextless" (p, a, b, c: [2]f64) -> bool {
	x, y, z := frac_cross2(a, b, p), frac_cross2(b, c, p), frac_cross2(c, a, p)
	return x >= 0 && y >= 0 && z >= 0 || x <= 0 && y <= 0 && z <= 0
}

// Whether the ring runs out to the vertex and back along the same line, as it
// does where the mesh's edges meet others half way: such a corner holds
// nothing and goes first, or ears would be cut across what lies beside it.
@(private = "file")
frac_spike :: #force_inline proc "contextless" (nodes: []Frac_Node, i: i32) -> bool {
	a, b := nodes[nodes[i].prev].p - nodes[i].p, nodes[nodes[i].next].p - nodes[i].p
	along := a.x * b.x + a.y * b.y
	return along > 0 && abs(a.x * b.y - a.y * b.x) <= 1e-6 * along
}

// Clips a ring's ears until it is a triangle. Every vertex is used, so the
// fill meets its surroundings vertex for vertex; a ring with no ear left (its
// outline crosses itself) still closes, by the flattest corner.
@(private = "file")
frac_ears :: proc(f: ^Frac_Fill, start: i32, count: int, reverse: bool, area: f64, out: ^[dynamic]Frac_Tri, face: Frac_Tri) {
	nodes := f.nodes[:]
	turn :: #force_inline proc "contextless" (nodes: []Frac_Node, i: i32) -> f64 {
		return frac_cross2(nodes[nodes[i].prev].p, nodes[i].p, nodes[nodes[i].next].p)
	}
	emit :: proc(nodes: []Frac_Node, i: i32, reverse: bool, out: ^[dynamic]Frac_Tri, face: Frac_Tri) {
		t := face
		a, b, c := nodes[nodes[i].prev].id, nodes[i].id, nodes[nodes[i].next].id
		if a == b || b == c || c == a {
			// There and back along one edge: it cancels itself.
			return
		}
		t.p = reverse ? {c, b, a} : {a, b, c}
		append(out, t)
	}
	tiny := 1e-12 * abs(area)
	at := start
	for _ in 0 ..< count {
		nodes[at].reflex = turn(nodes, at) <= tiny
		at = nodes[at].next
	}
	left := count
	at = start
	for left > 3 {
		ear := i32(-1)
		i := at
		for _ in 0 ..< left {
			if frac_spike(nodes, i) {
				ear = i
				break
			}
			i = nodes[i].next
		}
		for _ in 0 ..< (ear < 0 ? left : 0) {
			if !nodes[i].reflex {
				a, b, c := nodes[nodes[i].prev].p, nodes[i].p, nodes[nodes[i].next].p
				lo := [2]f64{min(a.x, b.x, c.x), min(a.y, b.y, c.y)}
				hi := [2]f64{max(a.x, b.x, c.x), max(a.y, b.y, c.y)}
				clear_ := true
				k := nodes[nodes[i].next].next
				for k != nodes[i].prev {
					q := nodes[k].p
					if nodes[k].reflex && q.x >= lo.x && q.x <= hi.x && q.y >= lo.y && q.y <= hi.y && q != a && q != b && q != c && frac_in_tri(q, a, b, c) {
						clear_ = false
						break
					}
					k = nodes[k].next
				}
				if clear_ {
					ear = i
					break
				}
			}
			i = nodes[i].next
		}
		if ear < 0 {
			flattest := math.F64_MAX
			i = at
			for _ in 0 ..< left {
				if s := abs(turn(nodes, i)); s < flattest {
					flattest, ear = s, i
				}
				i = nodes[i].next
			}
		}
		emit(nodes, ear, reverse, out, face)
		p, n := nodes[ear].prev, nodes[ear].next
		nodes[p].next, nodes[n].prev = n, p
		nodes[p].reflex = turn(nodes, p) <= tiny
		nodes[n].reflex = turn(nodes, n) <= tiny
		left -= 1
		// On past the next vertex, so ears do not fan from one corner.
		at = nodes[n].next
	}
	emit(nodes, at, reverse, out, face)
}

// ---- keeping chains clean -------------------------------------------------------------------

// Points closer than reach made one, triangles that vanish dropped, points
// no triangle uses dropped.
@(private)
frac_weld :: proc(c: ^Frac_Chain, reach: f64) {
	n := len(c.points)
	if n == 0 {
		return
	}
	cell := max(reach, 1e-9) * 4
	grid := make(map[[3]i64]i32, n, context.temp_allocator)
	after := make([]i32, n, context.temp_allocator)
	onto := make([]u32, n, context.temp_allocator)
	kept := make([dynamic][3]f64, 0, n, context.temp_allocator)
	place :: proc "contextless" (p: [3]f64, cell: f64) -> [3]i64 {
		return {i64(math.floor(p.x / cell)), i64(math.floor(p.y / cell)), i64(math.floor(p.z / cell))}
	}
	used := make([]bool, n, context.temp_allocator)
	for t in c.tris {
		used[t.p[0]], used[t.p[1]], used[t.p[2]] = true, true, true
	}
	for p, i in c.points {
		if !used[i] {
			continue
		}
		lo, hi := place(p - reach, cell), place(p + reach, cell)
		found := -1
		search: for x in lo.x ..= hi.x {
			for y in lo.y ..= hi.y {
				for z in lo.z ..= hi.z {
					k := (grid[{x, y, z}] or_else 0) - 1
					for k >= 0 {
						if hull_length(kept[k] - p) <= reach {
							found = int(k)
							break search
						}
						k = after[k] - 1
					}
				}
			}
		}
		if found < 0 {
			found = len(kept)
			append(&kept, p)
			at := place(p, cell)
			after[found] = grid[at] or_else 0
			grid[at] = i32(found) + 1
		}
		onto[i] = u32(found)
	}
	out := 0
	for t in c.tris {
		o := t
		o.p = {onto[t.p[0]], onto[t.p[1]], onto[t.p[2]]}
		if o.p[0] == o.p[1] || o.p[1] == o.p[2] || o.p[2] == o.p[0] {
			continue
		}
		c.tris[out] = o
		out += 1
	}
	resize(&c.tris, out)
	resize(&c.points, len(kept))
	copy(c.points[:], kept[:])
}

// A directed edge of a triangle, for sorting.
@(private)
Frac_Edge :: struct {
	key:     u64,
	tri:     i32,
	forward: bool,
}

@(private)
frac_edges :: proc(tris: []Frac_Tri, allocator := context.temp_allocator) -> []Frac_Edge {
	edges := make([]Frac_Edge, 3 * len(tris), allocator)
	for t, i in tris {
		for k in 0 ..< 3 {
			a, b := t.p[k], t.p[(k + 1) % 3]
			edges[3 * i + k] = {frac_edge_key(a, b), i32(i), a < b}
		}
	}
	frac_sort_edges(edges)
	return edges
}

// Least significant byte first, over the bytes that differ.
@(private = "file")
frac_sort_edges :: proc(edges: []Frac_Edge) {
	from := edges
	to := make([]Frac_Edge, len(edges), context.temp_allocator)
	all, any_: u64 = max(u64), 0
	for e in edges {
		all &= e.key
		any_ |= e.key
	}
	for shift: uint = 0; shift < 64; shift += 8 {
		if (all ~ any_) >> shift & 0xff == 0 {
			continue
		}
		counts: [257]int
		for e in from {
			counts[(e.key >> shift & 0xff) + 1] += 1
		}
		for i in 1 ..< 257 {
			counts[i] += counts[i - 1]
		}
		for e in from {
			b := e.key >> shift & 0xff
			to[counts[b]] = e
			counts[b] += 1
		}
		from, to = to, from
	}
	if raw_data(from) != raw_data(edges) {
		copy(edges, from)
	}
}

// The segments that would close the triangles: each edge walked more one way
// than the other, turned round, as often as it is short.
@(private)
frac_open :: proc(tris: []Frac_Tri, allocator := context.temp_allocator) -> [][2]u32 {
	edges := frac_edges(tris)
	out := make([dynamic][2]u32, allocator)
	for i := 0; i < len(edges); {
		k, balance := i, 0
		for ; k < len(edges) && edges[k].key == edges[i].key; k += 1 {
			balance += edges[k].forward ? 1 : -1
		}
		a, b := u32(edges[i].key >> 32), u32(edges[i].key)
		for ; balance > 0; balance -= 1 {
			append(&out, [2]u32{b, a})
		}
		for ; balance < 0; balance += 1 {
			append(&out, [2]u32{a, b})
		}
		i = k
	}
	return out[:]
}

// The loops segments make (each a run of points), split where they meet.
@(private)
frac_loops :: proc(segments: [][2]u32, allocator := context.temp_allocator) -> [][]u32 {
	head := make(map[u32]i32, len(segments), context.temp_allocator)
	after := make([]i32, len(segments), context.temp_allocator)
	for i := len(segments) - 1; i >= 0; i -= 1 {
		after[i] = (head[segments[i][0]] or_else 0)
		head[segments[i][0]] = i32(i) + 1
	}
	place := make(map[u32]int, len(segments), context.temp_allocator)
	path := make([dynamic]u32, context.temp_allocator)
	loops := make([dynamic][]u32, allocator)
	for s in segments {
		for (head[s[0]] or_else 0) > 0 {
			clear(&path)
			clear(&place)
			at := s[0]
			append(&path, at)
			place[at] = 0
			for {
				segment := (head[at] or_else 0) - 1
				if segment < 0 {
					break
				}
				head[at] = after[segment]
				at = segments[segment][1]
				if from, seen := place[at]; seen {
					loop := make([]u32, len(path) - from, allocator)
					copy(loop, path[from:])
					for id in loop {
						delete_key(&place, id)
					}
					resize(&path, from)
					if len(loop) > 2 {
						append(&loops, loop)
					}
				}
				place[at] = len(path)
				append(&path, at)
			}
		}
	}
	return loops[:]
}

// Fills every opening left, each loop on the plane it lies closest to. Loops
// that run the other way round on that plane are filled with it, so a crack
// around a panel is closed as a crack and not by two faces over the panel.
// Gives the area filled.
@(private)
frac_close :: proc(c: ^Frac_Chain, fill: ^Frac_Fill, solid: i32) -> (area: f64, openings: int) {
	segments := frac_open(c.tris[:])
	if len(segments) == 0 {
		return
	}
	face := Frac_Tri {
		src   = -1,
		key   = -1,
		solid = solid,
		kind  = .Wall,
	}
	Opening :: struct {
		ring:   []u32,
		n:      [3]f64,
		size:   f64,
		filled: bool,
	}
	loops := frac_loops(segments)
	list := make([]Opening, len(loops), context.temp_allocator)
	for loop, k in loops {
		n: [3]f64
		origin := c.points[loop[0]]
		for id, i in loop {
			n += hull_cross(c.points[id] - origin, c.points[loop[(i + 1) % len(loop)]] - origin)
		}
		size := hull_length(n)
		list[k] = {ring = loop, n = size > 0 ? n / size : {0, 0, 1}, size = size / 2}
	}
	// The largest first: it is the one others lie in.
	slice.stable_sort_by(list, proc(a, b: Opening) -> bool {
		return a.size > b.size
	})
	for &o, k in list {
		if o.filled {
			continue
		}
		ring := make([dynamic][2]u32, context.temp_allocator)
		add :: proc(ring: ^[dynamic][2]u32, loop: []u32) {
			for id, i in loop {
				append(ring, [2]u32{id, loop[(i + 1) % len(loop)]})
			}
		}
		add(&ring, o.ring)
		o.filled = true
		covered := o.size
		near := 0.02 * math.sqrt(o.size)
		for &other in list[k + 1:] {
			if other.filled || hull_dot(other.n, o.n) > -0.98 {
				continue
			}
			on := true
			for id in other.ring {
				on &&= abs(hull_dot(c.points[id] - c.points[o.ring[0]], o.n)) < near
			}
			if on {
				other.filled = true
				add(&ring, other.ring)
				covered = abs(covered - other.size)
			}
		}
		frac_fill(fill, c.points[:], ring[:], o.n, &c.tris, face)
		area += covered
		openings += 1
	}
	return
}

// The volume a chain holds, less than 0 when it faces inwards.
@(private)
frac_volume :: proc(points: [][3]f64, tris: []Frac_Tri) -> f64 {
	if len(tris) == 0 {
		return 0
	}
	origin := points[tris[0].p[0]]
	total: f64
	for t in tris {
		total += hull_dot(points[t.p[0]] - origin, hull_cross(points[t.p[1]] - origin, points[t.p[2]] - origin))
	}
	return total / 6
}

@(private)
frac_area :: #force_inline proc "contextless" (points: [][3]f64, t: Frac_Tri) -> f64 {
	return hull_length(hull_cross(points[t.p[1]] - points[t.p[0]], points[t.p[2]] - points[t.p[0]])) / 2
}

@(private)
frac_bounds :: proc(points: [][3]f64) -> (lo, hi: [3]f64) {
	lo, hi = math.F64_MAX, -math.F64_MAX
	for p in points {
		lo, hi = linalg.min(lo, p), linalg.max(hi, p)
	}
	return
}

// The triangles' connected groups, through shared points: a group per
// triangle, numbered in order of first use.
@(private)
frac_groups :: proc(tris: []Frac_Tri, points: int, allocator := context.temp_allocator) -> (group: []i32, count: int) {
	parent := make([]i32, points, context.temp_allocator)
	for &p, i in parent {
		p = i32(i)
	}
	for t in tris {
		frac_join(parent, i32(t.p[0]), i32(t.p[1]))
		frac_join(parent, i32(t.p[0]), i32(t.p[2]))
	}
	number := make([]i32, points, context.temp_allocator)
	group = make([]i32, len(tris), allocator)
	for t, i in tris {
		root := frac_find(parent, i32(t.p[0]))
		if number[root] == 0 {
			count += 1
			number[root] = i32(count)
		}
		group[i] = number[root] - 1
	}
	return
}

@(private)
frac_find :: proc "contextless" (parent: []i32, i: i32) -> i32 {
	at := i
	for parent[at] != at {
		parent[at] = parent[parent[at]]
		at = parent[at]
	}
	return at
}

@(private)
frac_join :: proc "contextless" (parent: []i32, a, b: i32) {
	x, y := frac_find(parent, a), frac_find(parent, b)
	if x != y {
		parent[max(x, y)] = min(x, y)
	}
}
