// Pieces as meshes: the bits a piece is made of joined and closed, its cuts
// made uneven, then the triangles given back what the model's had (normals,
// coordinates, colours, materials) and the inside faces coordinates to scale.
package domain

import "core:math"
import "core:mem"
import "core:slice"

// The bits as one closed surface: a cut two of them share goes. Each cut
// triangle's solid becomes the number of its cut, and flip whether it faces
// the lower of the two cells it parts.
@(private)
frac_join_bits :: proc(ctx: ^Frac_Context, bits: []Frac_Bit, mine: []int, pairs: []Frac_Pair) -> (c: Frac_Chain) {
	first := make(map[int]int, len(mine), context.temp_allocator)
	count := 0
	for i in mine {
		first[i] = count
		count += len(bits[i].regions)
	}
	gone := make([]bool, count, context.temp_allocator)
	if len(mine) > 1 {
		for p in pairs {
			a, has_a := first[p.bits[0]]
			b, has_b := first[p.bits[1]]
			if has_a && has_b && p.regions[0] >= 0 {
				gone[a + p.regions[0]] = true
				gone[b + p.regions[1]] = true
			}
		}
	}
	for i in mine {
		b := bits[i]
		base := u32(len(c.points))
		append(&c.points, ..b.chain.points[:])
		for t, k in b.chain.tris {
			o := t
			if r := b.region[k]; r >= 0 {
				if gone[first[i] + int(r)] {
					continue
				}
				o.solid = i32(first[i]) + r
				o.flip = i32(b.cell) > t.key
			}
			o.p += base
			append(&c.tris, o)
		}
	}
	// Joining only moves what the bits' own welds already moved.
	frac_weld(&c, len(mine) > 1 ? 3 * ctx.source.weld : ctx.source.weld)
	fill: Frac_Fill
	_, _ = frac_close(&c, &fill, -1)
	return
}

// ---- uneven cuts ----------------------------------------------------------------------------

// A cut's triangles on its plane, with the triangle across each edge.
@(private = "file")
Frac_Flat :: struct {
	at:    [dynamic][2]f64,
	// The chain's point.
	id:    [dynamic]u32,
	tris:  [dynamic][3]i32,
	// Across the edge from corner k to the next; -1 at the rim.
	twin:  [dynamic][3]i32,
}

// Divides each cut finely enough and moves what is within it off its plane,
// by noise of the place alone: the piece across the cut moves alike. The rim
// stays, and so does the model's outside.
@(private)
frac_roughen :: proc(ctx: ^Frac_Context, c: ^Frac_Chain, d: Frac_Domain, size: f64) {
	o := ctx.options
	if o.rough <= 0 || o.detail <= 0 {
		return
	}
	share := [Fracture_Style]f64{.Auto = 1, .Glass = 0.4, .Wood = 0.8, .Stone = 1, .Metal = 0.5, .Parts = 0, .Cuts = 0.6}
	amount := f64(o.rough) * 0.25 * size * share[d.style]
	if amount <= 0 {
		return
	}
	steps := [5]f64{0, 0.6, 0.36, 0.22, 0.14}
	step := steps[o.detail] * size
	cuts := make(map[i32]int, 16, context.temp_allocator)
	lists := make([dynamic][dynamic]int, context.temp_allocator)
	for t, i in c.tris {
		if t.kind != .Cut {
			continue
		}
		at, seen := cuts[t.solid]
		if !seen {
			at = len(lists)
			cuts[t.solid] = at
			append(&lists, make([dynamic]int, context.temp_allocator))
		}
		append(&lists[at], i)
	}
	if len(lists) == 0 {
		return
	}
	dropped := make([]bool, len(c.tris), context.temp_allocator)
	fresh := make([dynamic]Frac_Tri, context.temp_allocator)
	for list in lists {
		n: [3]f64
		for i in list {
			t := c.tris[i]
			n += hull_cross(c.points[t.p[1]] - c.points[t.p[0]], c.points[t.p[2]] - c.points[t.p[0]])
		}
		n = hull_normalize(n)
		if n == {} {
			continue
		}
		u, v := frac_basis(n)
		f := frac_flat(c, list[:], u, v)
		base := len(f.at)
		origin := c.points[f.id[0]]
		lift := hull_dot(origin, n)
		face := c.tris[list[0]]
		way := face.flip ? -n : n
		frac_scatter(&f, u, v, n, way, lift, step)
		if len(f.at) == base {
			continue
		}
		rim := make([dynamic][2][2]f64, context.temp_allocator)
		for t, i in f.tris {
			for k in 0 ..< 3 {
				if f.twin[i][k] < 0 {
					append(&rim, [2][2]f64{f.at[t[k]], f.at[t[(k + 1) % 3]]})
				}
			}
		}
		tall := amount
		if d.style == .Wood {
			// Fibres torn across stand out further than ones split apart.
			tall *= 0.6 + 2.2 * abs(hull_dot(n, d.grain))
		}
		for k in base ..< len(f.at) {
			q := f.at[k]
			p := u * q.x + v * q.y + n * lift
			near := math.F64_MAX
			for r in rim {
				near = min(near, frac_to_segment(q, r[0], r[1]))
			}
			w := p / (0.8 * size)
			if d.style == .Wood {
				along := hull_dot(w, d.grain)
				w = (w - d.grain * along) * 2.2 + d.grain * along * 0.35
			}
			h := frac_noise(w, u64(o.seed), o.detail + 1) * tall
			h = clamp(h, -0.3 * near, 0.3 * near)
			append(&f.id, u32(len(c.points)))
			append(&c.points, p + way * h)
		}
		for i in list {
			dropped[i] = true
		}
		for t in f.tris {
			face.p = {f.id[t[0]], f.id[t[1]], f.id[t[2]]}
			append(&fresh, face)
		}
	}
	at := 0
	for t, i in c.tris {
		if !dropped[i] {
			c.tris[at] = t
			at += 1
		}
	}
	resize(&c.tris, at)
	append(&c.tris, ..fresh[:])
}

@(private = "file")
frac_flat :: proc(c: ^Frac_Chain, list: []int, u, v: [3]f64) -> (f: Frac_Flat) {
	local := make(map[u32]i32, len(list) * 2, context.temp_allocator)
	tris := make([]Frac_Tri, len(list), context.temp_allocator)
	for i, k in list {
		t := c.tris[i]
		ids: [3]i32
		for p, j in t.p {
			at, seen := local[p]
			if !seen {
				at = i32(len(f.at))
				local[p] = at
				append(&f.at, [2]f64{hull_dot(c.points[p], u), hull_dot(c.points[p], v)})
				append(&f.id, p)
			}
			ids[j] = at
		}
		append(&f.tris, ids)
		append(&f.twin, [3]i32{-1, -1, -1})
		tris[k].p = {u32(ids[0]), u32(ids[1]), u32(ids[2])}
	}
	edges := frac_edges(tris)
	for i := 0; i < len(edges); {
		k := i
		for ; k < len(edges) && edges[k].key == edges[i].key; k += 1 {}
		// Only a plain edge between two triangles is one to divide.
		if k - i == 2 && edges[i].forward != edges[i + 1].forward {
			for side in 0 ..< 2 {
				e, other := edges[i + side], edges[i + 1 - side]
				t := f.tris[e.tri]
				for j in 0 ..< 3 {
					if frac_edge_key(u32(t[j]), u32(t[(j + 1) % 3])) == e.key {
						f.twin[e.tri][j] = other.tri
					}
				}
			}
		}
		i = k
	}
	return
}

// Points a step apart put into the cut wherever its rim is not near, on a
// lattice of the plane itself: the piece across the cut gets the same ones.
// Each goes into the triangle it lies in, then edges are turned to the better
// diagonal (Delaunay's, by Lawson's flips).
@(private = "file")
frac_scatter :: proc(f: ^Frac_Flat, u, v, n, way: [3]f64, lift, step: f64) {
	x, y := frac_basis(way)
	place :: proc "contextless" (q: [2]f64, u, v, n, x, y: [3]f64, lift: f64) -> [2]f64 {
		p := u * q.x + v * q.y + n * lift
		return {hull_dot(p, x), hull_dot(p, y)}
	}
	lo, hi: [2]f64 = math.F64_MAX, -math.F64_MAX
	area: f64
	for q in f.at {
		r := place(q, u, v, n, x, y, lift)
		lo = {min(lo.x, r.x), min(lo.y, r.y)}
		hi = {max(hi.x, r.x), max(hi.y, r.y)}
	}
	for t in f.tris {
		area += abs(frac_cross2(f.at[t[0]], f.at[t[1]], f.at[t[2]])) / 2
	}
	// No cut is worth more points than this.
	MOST :: 300
	gap := max(step, math.sqrt(area / MOST))
	rim := make([dynamic][2][2]f64, context.temp_allocator)
	for t, i in f.tris {
		for k in 0 ..< 3 {
			if f.twin[i][k] < 0 {
				append(&rim, [2][2]f64{f.at[t[k]], f.at[t[(k + 1) % 3]]})
			}
		}
	}
	high := gap * math.sqrt(f64(0.75))
	for j := math.floor(lo.y / high); j * high <= hi.y; j += 1 {
		for i := math.floor(lo.x / gap) - 1; i * gap <= hi.x; i += 1 {
			r := Frac_Random{u64(i64(i)) * 0x8da6b343 ~ u64(i64(j)) * 0xd8163841}
			_ = frac_next(&r)
			at := [2]f64{(i + (i64(j) % 2 == 0 ? 0 : 0.5) + 0.5 * (frac_next(&r) - 0.5)) * gap, (j + 0.5 * (frac_next(&r) - 0.5)) * high}
			p := x * at.x + y * at.y + n * lift
			q := [2]f64{hull_dot(p, u), hull_dot(p, v)}
			near := false
			for e in rim {
				if frac_to_segment(q, e[0], e[1]) < 0.45 * gap {
					near = true
					break
				}
			}
			if near {
				continue
			}
			for t, k in f.tris {
				a, b, c := f.at[t[0]], f.at[t[1]], f.at[t[2]]
				if frac_cross2(a, b, q) >= 0 && frac_cross2(b, c, q) >= 0 && frac_cross2(c, a, q) >= 0 {
					frac_insert(f, i32(k), q)
					break
				}
			}
		}
	}
	frac_flips(f)
}

// The triangle divided in three about q.
@(private = "file")
frac_insert :: proc(f: ^Frac_Flat, t: i32, q: [2]f64) {
	m := i32(len(f.at))
	append(&f.at, q)
	a, b, c := f.tris[t][0], f.tris[t][1], f.tris[t][2]
	ab, bc, ca := f.twin[t][0], f.twin[t][1], f.twin[t][2]
	t2, t3 := i32(len(f.tris)), i32(len(f.tris)) + 1
	f.tris[t], f.twin[t] = {a, b, m}, {ab, t2, t3}
	append(&f.tris, [3]i32{b, c, m}, [3]i32{c, a, m})
	append(&f.twin, [3]i32{bc, t3, t}, [3]i32{ca, t, t2})
	frac_retwin(f, bc, t, t2)
	frac_retwin(f, ca, t, t3)
}

@(private = "file")
frac_retwin :: proc(f: ^Frac_Flat, t, from, to: i32) {
	if t < 0 {
		return
	}
	for k in 0 ..< 3 {
		if f.twin[t][k] == from {
			f.twin[t][k] = to
			return
		}
	}
}

@(private = "file")
frac_flips :: proc(f: ^Frac_Flat) {
	for _ in 0 ..< 32 {
		changed := false
		for i in 0 ..< len(f.tris) {
			for k in 0 ..< 3 {
				t := i32(i)
				o := f.twin[t][k]
				if o <= t || f.twin[t][(k + 1) % 3] == o || f.twin[t][(k + 2) % 3] == o {
					continue
				}
				j := f.twin[o][0] == t ? 0 : f.twin[o][1] == t ? 1 : 2
				a, b, x := f.tris[t][k], f.tris[t][(k + 1) % 3], f.tris[t][(k + 2) % 3]
				y := f.tris[o][(j + 2) % 3]
				if x == y || !frac_better(f.at[a], f.at[b], f.at[x], f.at[y]) {
					continue
				}
				// a b x and b a y become x a y and y b x.
				bx, xa := f.twin[t][(k + 1) % 3], f.twin[t][(k + 2) % 3]
				ay, yb := f.twin[o][(j + 1) % 3], f.twin[o][(j + 2) % 3]
				f.tris[t], f.twin[t] = {x, a, y}, {xa, ay, o}
				f.tris[o], f.twin[o] = {y, b, x}, {yb, bx, t}
				frac_retwin(f, ay, o, t)
				frac_retwin(f, bx, t, o)
				changed = true
				break
			}
		}
		if !changed {
			break
		}
	}
}

@(private = "file")
frac_far :: #force_inline proc "contextless" (a, b: [2]f64) -> f64 {
	d := a - b
	return math.sqrt(d.x * d.x + d.y * d.y)
}

// Whether the edge a b between triangles a b x and b a y should run x y
// instead: their corner is a convex one and y lies in the circle through a, b
// and x.
@(private = "file")
frac_better :: proc "contextless" (a, b, x, y: [2]f64) -> bool {
	size := abs(frac_cross2(a, b, x)) + abs(frac_cross2(b, a, y))
	floor := 1e-9 * size
	if frac_cross2(x, a, y) <= floor || frac_cross2(y, b, x) <= floor {
		return false
	}
	p, q, r := a - y, b - y, x - y
	pp, qq, rr := p.x * p.x + p.y * p.y, q.x * q.x + q.y * q.y, r.x * r.x + r.y * r.y
	det := p.x * (q.y * rr - qq * r.y) - p.y * (q.x * rr - qq * r.x) + pp * (q.x * r.y - q.y * r.x)
	return det > 1e-9 * size * (pp + qq + rr)
}

@(private = "file")
frac_to_segment :: proc "contextless" (p, a, b: [2]f64) -> f64 {
	d, q := b - a, p - a
	l := d.x * d.x + d.y * d.y
	t := l > 0 ? clamp((q.x * d.x + q.y * d.y) / l, 0, 1) : 0
	return frac_far(p, a + d * t)
}

// Smooth noise from -1 to 1 in a few octaves.
@(private = "file")
frac_noise :: proc "contextless" (p: [3]f64, seed: u64, octaves: int) -> f64 {
	value :: proc "contextless" (x, y, z: i64, seed: u64) -> f64 {
		r := Frac_Random{u64(x) * 0x8da6b343 ~ u64(y) * 0xd8163841 ~ u64(z) * 0xcb1ab31f ~ seed * 0x9e3779b97f4a7c15}
		_ = frac_next(&r)
		return 2 * frac_next(&r) - 1
	}
	total, weight, reach := 0.0, 1.0, 0.0
	q := p
	for k in 0 ..< octaves {
		c := [3]f64{math.floor(q.x), math.floor(q.y), math.floor(q.z)}
		t := q - c
		t = t * t * (3 - 2 * t)
		x, y, z := i64(c.x), i64(c.y), i64(c.z)
		h := seed + u64(k)
		at: [2]f64
		for &v, dz in at {
			w := z + i64(dz)
			v = math.lerp(math.lerp(value(x, y, w, h), value(x + 1, y, w, h), t.x), math.lerp(value(x, y + 1, w, h), value(x + 1, y + 1, w, h), t.x), t.y)
		}
		total += weight * math.lerp(at[0], at[1], t.z)
		reach += weight
		weight *= 0.5
		q = q * 2.03 + 17.31
	}
	return total / reach * 1.4
}

// ---- meshes ---------------------------------------------------------------------------------

FRACTURE_EXTRA_UVS :: 2

// What a point of a skinned mesh moves with.
@(private = "file")
Skin_Point :: struct {
	joints:  [4]u16,
	weights: [4]f32,
}

// The skin at a place in a triangle: its corners' weights in proportion, the
// four strongest kept.
@(private = "file")
skin_at :: proc(m: Mesh, i0, i1, i2: u32, w: [2]f32) -> (out: Skin_Point) {
	joints: [12]u16
	weights: [12]f32
	count := 0
	shares := [3]f32{1 - w.x - w.y, w.x, w.y}
	for i, corner in ([3]u32{i0, i1, i2}) {
		for k in 0 ..< 4 {
			weight := m.weights[i][k] * shares[corner]
			if weight <= 0 {
				continue
			}
			at := count
			for j in 0 ..< count {
				if joints[j] == m.joints[i][k] {
					at = j
				}
			}
			joints[at] = m.joints[i][k]
			weights[at] += weight
			count = max(count, at + 1)
		}
	}
	total: f32
	for k in 0 ..< 4 {
		best := -1
		for j in 0 ..< count {
			if weights[j] > 0 && (best < 0 || weights[j] > weights[best]) {
				best = j
			}
		}
		if best < 0 {
			break
		}
		out.joints[k], out.weights[k] = joints[best], weights[best]
		total += weights[best]
		weights[best] = 0
	}
	if total > 0 {
		out.weights /= total
	}
	return
}

// The skin of every point of a chain: what the model's surface has there, and
// for a point inside it, a cut's, that of the nearest point which has some.
// nil when the model has no skin.
@(private = "file")
chain_skin :: proc(src: ^Frac_Source, c: Frac_Chain) -> []Skin_Point {
	skinned := false
	for m in src.meshes {
		skinned ||= len(m.joints) == len(m.positions) && len(m.weights) == len(m.positions) && len(m.positions) > 0
	}
	if !skinned {
		return nil
	}
	out := make([]Skin_Point, len(c.points), context.temp_allocator)
	known := make([dynamic]u32, 0, len(c.points), context.temp_allocator)
	for t in c.tris {
		if t.src < 0 {
			continue
		}
		m := src.meshes[src.mesh[t.src]]
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) {
			continue
		}
		first := int(src.first[t.src])
		for v, k in t.p {
			if out[v].weights == {} {
				out[v] = skin_at(m, m.indices[first], m.indices[first + 1], m.indices[first + 2], t.w[k])
				if out[v].weights != {} {
					append(&known, v)
				}
			}
		}
	}
	if len(known) == 0 {
		return nil
	}
	for &s, i in out {
		if s.weights != {} {
			continue
		}
		best, from := math.F64_MAX, known[0]
		for v in known {
			e := c.points[v] - c.points[i]
			if d := hull_dot(e, e); d < best {
				best, from = d, v
			}
		}
		s = out[from]
	}
	return out
}

@(private)
frac_piece :: proc(ctx: ^Frac_Context, c: Frac_Chain, d: Frac_Domain, output: mem.Allocator) -> (piece: Fracture_Piece) {
	Vertex :: struct {
		p:      u32,
		normal: [3]f32,
		uv:     [2]f32,
		extra:  [FRACTURE_EXTRA_UVS][2]f32,
		color:  [4]f32,
	}
	src := ctx.source
	inside := i32(ctx.materials + int(d.style))
	colored, extras := false, 0
	for m in src.meshes {
		colored ||= len(m.colors) == len(m.positions) && len(m.colors) > 0
		extras = max(extras, min(len(m.extra_uvs), FRACTURE_EXTRA_UVS))
	}
	// The triangles by material, the inside last.
	material := make([]i32, len(c.tris), context.temp_allocator)
	used := make([dynamic]i32, context.temp_allocator)
	// A body's hair, cloth and shells look as they do on the model: the backs
	// and rims that made them solid to cut are not drawn.
	body := d.style == .Cuts && len(ctx.options.skin.names) > 0
	for t, i in c.tris {
		if body && t.kind == .Wall {
			material[i] = -2
			continue
		}
		m := t.kind == .Outside && t.src >= 0 ? src.material[t.src] : inside
		material[i] = m
		if !slice.contains(used[:], m) {
			append(&used, m)
		}
	}
	slice.sort(used[:])

	// A cut's coordinates lie on its plane, however uneven it is made.
	Plane :: struct {
		n: [3]f64,
	}
	planes := make(map[i32]Plane, 16, context.temp_allocator)
	for t in c.tris {
		if t.kind == .Cut {
			p := planes[t.solid] or_else {}
			p.n += hull_cross(c.points[t.p[1]] - c.points[t.p[0]], c.points[t.p[2]] - c.points[t.p[0]])
			planes[t.solid] = p
		}
	}
	axes :: proc(n: [3]f64, d: Frac_Domain) -> (u, v: [3]f64) {
		if d.style == .Wood {
			along := d.grain - n * hull_dot(n, d.grain)
			if hull_length(along) > 0.35 {
				v = hull_normalize(along)
				return hull_cross(v, n), v
			}
		}
		return frac_basis(n)
	}

	seen := make(map[Vertex]u32, 2 * len(c.tris), context.temp_allocator)
	vertices := make([dynamic]Vertex, 0, 2 * len(c.tris), context.temp_allocator)
	indices := make([dynamic]u32, 0, 3 * len(c.tris), context.temp_allocator)
	parts := make([dynamic]Mesh_Part, context.temp_allocator)
	most: f64
	piece.material = -1
	for m in used {
		part := Mesh_Part {
			first    = len(indices),
			material = int(m),
		}
		area: f64
		for t, i in c.tris {
			if material[i] != m {
				continue
			}
			a, b, e := c.points[t.p[0]], c.points[t.p[1]], c.points[t.p[2]]
			cross := hull_cross(b - a, e - a)
			size := hull_length(cross) / 2
			area += size
			face := hull_normalize(cross)
			if face == {} {
				// A sliver with no area faces nowhere of its own.
				face = {0, 0, 1}
			}
			u, v: [3]f64
			if t.kind != .Outside {
				if t.kind == .Cut {
					n := hull_normalize(planes[t.solid].n)
					if n == {} {
						n = face
					}
					u, v = axes(n, d)
					if hull_dot(face, n) > 0.99999 || size < 1e-9 * src.diagonal * src.diagonal {
						face = n
					}
				} else if t.kind == .Slice {
					u, v = axes(src.caps[t.key].n, d)
				} else {
					k := abs(face.x) >= abs(face.y) && abs(face.x) >= abs(face.z) ? 0 : abs(face.y) >= abs(face.z) ? 1 : 2
					n: [3]f64
					n[k] = face[k] < 0 ? -1 : 1
					u, v = axes(n, d)
				}
			}
			ids: [3]u32
			for k in 0 ..< 3 {
				x := Vertex {
					p      = t.p[k],
					normal = frac_narrow(face),
					color  = 1,
				}
				if t.src >= 0 {
					sm := src.meshes[src.mesh[t.src]]
					first := int(src.first[t.src])
					i0, i1, i2 := sm.indices[first], sm.indices[first + 1], sm.indices[first + 2]
					w := t.w[k]
					blend :: #force_inline proc "contextless" (a, b, c: [$N]f32, w: [2]f32) -> [N]f32 {
						return a + (b - a) * w.x + (c - a) * w.y
					}
					if len(sm.normals) == len(sm.positions) {
						n := lod_normalize(blend(sm.normals[i0], sm.normals[i1], sm.normals[i2], w))
						if t.flip {
							n = -n
						}
						if n != {} {
							x.normal = n
						}
					}
					if t.kind == .Outside {
						if len(sm.uvs) == len(sm.positions) {
							x.uv = blend(sm.uvs[i0], sm.uvs[i1], sm.uvs[i2], w)
						}
						for set in 0 ..< min(extras, len(sm.extra_uvs)) {
							if e := sm.extra_uvs[set]; len(e) == len(sm.positions) {
								x.extra[set] = blend(e[i0], e[i1], e[i2], w)
							}
						}
						if len(sm.colors) == len(sm.positions) {
							x.color = blend(sm.colors[i0], sm.colors[i1], sm.colors[i2], w)
						}
					}
				}
				if t.kind == .Slice && d.style == .Cuts {
					// The picture lies once over the cut, about its middle.
					cap := src.caps[t.key]
					p := c.points[t.p[k]] - cap.centre
					scale := 2 * max(cap.radius, 1e-9)
					x.uv = {f32(hull_dot(p, u) / scale + 0.5), f32(hull_dot(p, v) / scale + 0.5)}
				} else if t.kind != .Outside {
					p := c.points[t.p[k]]
					scale := f64(ctx.options.inside_size)
					x.uv = {f32(hull_dot(p, u) / scale), f32(hull_dot(p, v) / scale)}
				}
				id, found := seen[x]
				if !found {
					id = u32(len(vertices))
					seen[x] = id
					append(&vertices, x)
				}
				ids[k] = id
			}
			append(&indices, ids[0], ids[1], ids[2])
		}
		part.count = len(indices) - part.first
		append(&parts, part)
		if m == inside {
			piece.inside_area = area
		} else {
			piece.outside_area += area
			if area > most {
				most, piece.material = area, int(m)
			}
		}
	}

	piece.style, piece.section, piece.choice = d.style, d.section, d.choice
	piece.volume = frac_volume(c.points[:], c.tris[:])
	lo, hi := frac_bounds(c.points[:])
	piece.lo, piece.hi = frac_narrow(lo), frac_narrow(hi)
	mesh := &piece.mesh
	mesh.name = "piece"
	mesh.positions = make([][3]f32, len(vertices), output)
	mesh.normals = make([][3]f32, len(vertices), output)
	mesh.uvs = make([][2]f32, len(vertices), output)
	if colored {
		mesh.colors = make([][4]f32, len(vertices), output)
	}
	if extras > 0 {
		mesh.extra_uvs = make([][][2]f32, extras, output)
		for &e in mesh.extra_uvs {
			e = make([][2]f32, len(vertices), output)
		}
	}
	for x, i in vertices {
		mesh.positions[i] = frac_narrow(c.points[x.p])
		mesh.normals[i], mesh.uvs[i] = x.normal, x.uv
		if colored {
			mesh.colors[i] = x.color
		}
		for set in 0 ..< extras {
			mesh.extra_uvs[set][i] = x.extra[set]
		}
	}
	if skin := chain_skin(src, c); skin != nil {
		mesh.joints = make([][4]u16, len(vertices), output)
		mesh.weights = make([][4]f32, len(vertices), output)
		for x, i in vertices {
			mesh.joints[i], mesh.weights[i] = skin[x.p].joints, skin[x.p].weights
		}
	}
	mesh.indices = slice.clone(indices[:], output)
	mesh.parts = slice.clone(parts[:], output)
	return
}
