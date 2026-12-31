// A model's meshes as solids to cut: the triangles welded, told apart into
// the parts they make, each part closed. An open part has its openings filled
// or, when it is a sheet, a thickness given; a part facing inwards is turned
// over, unless it lies in another: then it is that part's hollow.
package domain

import "core:fmt"
import "core:math"
import "core:slice"

// One closed part of the model.
@(private)
Frac_Solid :: struct {
	name:     string,
	chain:    Frac_Chain,
	volume:   f64,
	area:     f64,
	lo, hi:   [3]f64,
	// The material most of its surface has.
	material: int,
	// Its triangles have an inner wall (it was hollowed or is a sheet).
	hollow:   bool,
}

// The model's triangles with what their corners carry.
@(private)
Frac_Source :: struct {
	meshes:   []Mesh,
	// Per triangle: its mesh, its first index there, its material.
	mesh:     []i32,
	first:    []i32,
	material: []i32,
	// What two points must differ by to be two, and the model's diagonal.
	weld:     f64,
	diagonal: f64,
	// Its bounds.
	lo, hi:   [3]f64,
	// The faces slices made.
	caps:     [dynamic]Frac_Cap,
}

@(private)
frac_solids :: proc(meshes: []Mesh, materials: []Material, scale: f32, o: Fracture_Options, notes: ^[dynamic]string) -> (solids: []Frac_Solid, source: Frac_Source) {
	source.meshes = meshes
	count, tri_count := 0, 0
	for m in meshes {
		count += len(m.positions)
		tri_count += len(m.indices) / 3
	}
	all: Frac_Chain
	reserve(&all.points, count)
	reserve(&all.tris, tri_count)
	source.mesh = make([]i32, tri_count)
	source.first = make([]i32, tri_count)
	source.material = make([]i32, tri_count)
	at, broken := 0, 0
	for m, mi in meshes {
		base := u32(len(all.points))
		for p in m.positions {
			append(&all.points, [3]f64{f64(p.x), f64(p.y), f64(p.z)} * f64(scale))
		}
		first := at
		for t := 0; t + 2 < len(m.indices); t += 3 {
			source.mesh[at], source.first[at], source.material[at] = i32(mi), i32(t), -1
			ids := [3]u32{m.indices[t], m.indices[t + 1], m.indices[t + 2]}
			finite := true
			for id in ids {
				finite &&= int(id) < len(m.positions)
				if finite {
					p := m.positions[id]
					sum := p.x + p.y + p.z
					finite &&= !math.is_nan(sum) && !math.is_inf(sum)
				}
			}
			if finite {
				append(&all.tris, Frac_Tri{p = ids + base, src = i32(at), key = -1, w = {{0, 0}, {1, 0}, {0, 1}}})
			} else {
				broken += 1
			}
			at += 1
		}
		for part in m.parts {
			for t := part.first / 3; t < (part.first + part.count) / 3 && first + t < at; t += 1 {
				source.material[first + t] = i32(part.material)
			}
		}
	}
	if broken > 0 {
		append(notes, fmt.aprintf("%d broken triangles (no real position) are left out", broken))
	}
	lo, hi: [3]f64 = math.F64_MAX, -math.F64_MAX
	for t in all.tris {
		for v in t.p {
			p := all.points[v]
			lo = {min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)}
			hi = {max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z)}
		}
	}
	if len(all.tris) == 0 {
		return
	}
	source.lo, source.hi = lo, hi
	source.diagonal = hull_length(hi - lo)
	source.weld = 1e-5 * source.diagonal
	frac_weld(&all, source.weld)
	if len(all.tris) == 0 {
		return
	}

	group, groups := frac_parts(all.tris[:])
	lists := make([][dynamic]Frac_Tri, groups)
	for t, i in all.tris {
		append(&lists[group[i]], t)
	}
	made := make([dynamic]Frac_Solid)
	fill: Frac_Fill
	everything := frac_tree(all)
	closed, sheets, shells, turned, flat := 0, 0, 0, 0, 0
	thickness := f64(o.thickness > 0 ? o.thickness : fracture_thickness(f32(source.diagonal)))
	pending := make([dynamic]Frac_Solid, context.temp_allocator)
	for list, g in lists {
		solid := frac_solid_of(all.points[:], list[:])
		frac_name(&solid, source)
		frac_drop_twins(&solid.chain)
		open := frac_open(solid.chain.tris[:])
		area: f64
		for t in solid.chain.tris {
			area += frac_area(solid.chain.points[:], t)
		}
		if area <= 1e-12 * source.diagonal * source.diagonal {
			flat += 1
			continue
		}
		if len(open) > 0 {
			trial := Frac_Chain {
				points = solid.chain.points,
			}
			append(&trial.tris, ..solid.chain.tris[:])
			filled, openings := frac_close(&trial, &fill, i32(g))
			volume := frac_volume(trial.points[:], trial.tris[:])
			deep := 2 * abs(volume) / (area + filled)
			fill_it := false
			switch o.openings {
			case .Auto:
				// Open and drawn from the front alone, it is a solid whose
				// hidden faces were left out. Drawn from both sides, with no
				// depth to speak of, or with something to see through the
				// opening (a bowl's inside), it is a sheet.
				shown: f64
				for t in trial.tris[len(solid.chain.tris):] {
					a, b, c := trial.points[t.p[0]], trial.points[t.p[1]], trial.points[t.p[2]]
					n := hull_cross(b - a, c - a)
					size := hull_length(n) / 2
					if size <= 0 {
						continue
					}
					n = hull_normalize(n) * (volume < 0 ? 1 : -1)
					from := (a + b + c) / 3 + n * source.weld * 4
					shown += frac_ray(&everything, from, n, source.diagonal, true) < source.diagonal ? size : 0
				}
				two_sided := solid.material >= 0 && solid.material < len(materials) && materials[solid.material].double_sided
				if len(o.skin.names) > 0 {
					// A body is one all through: its skin ends where clothes
					// hide it. Hair has no depth, a skirt is mostly opening.
					fill_it = deep > 2 * thickness && filled < 0.6 * area
				} else {
					fill_it = deep > 0.3 * thickness && shown < 0.25 * filled && (!two_sided || filled < 0.12 * area)
				}
			case .Close:
				fill_it = deep > 1e-4 * source.diagonal
			case .Sheet:
			}
			if o.wall > 0 {
				// Cut as a shell, an open vase stays open.
				frac_thicken(&solid.chain, f64(o.wall), false)
				solid.hollow = true
				shells += 1
				_, _ = frac_close(&solid.chain, &fill, i32(g))
			} else if fill_it {
				solid.chain = trial
				closed += openings
			} else {
				frac_thicken(&solid.chain, thickness, true)
				solid.hollow = true
				sheets += 1
				_, _ = frac_close(&solid.chain, &fill, i32(g))
			}
		}
		frac_weld(&solid.chain, source.weld)
		_, _ = frac_close(&solid.chain, &fill, i32(g))
		frac_measure(&solid)
		if len(solid.chain.tris) == 0 || solid.volume == 0 {
			flat += 1
			continue
		}
		append(&pending, solid)
	}
	// A part facing inwards is the hollow of the smallest part around it.
	inside := make([]int, len(pending), context.temp_allocator)
	for &s, i in pending {
		inside[i] = -1
		if s.volume >= 0 {
			continue
		}
		p := s.chain.points[s.chain.tris[0].p[0]]
		for other, k in pending {
			if other.volume <= -s.volume || inside[i] >= 0 && other.volume >= pending[inside[i]].volume {
				continue
			}
			if p.x < other.lo.x || p.y < other.lo.y || p.z < other.lo.z || p.x > other.hi.x || p.y > other.hi.y || p.z > other.hi.z {
				continue
			}
			if frac_winding(other.chain, p) > 0.5 {
				inside[i] = k
			}
		}
		if inside[i] < 0 {
			for &t in s.chain.tris {
				t.p = {t.p[0], t.p[2], t.p[1]}
				t.w = {t.w[0], t.w[2], t.w[1]}
				t.flip = !t.flip
			}
			s.volume = -s.volume
			turned += 1
		}
	}
	for s, i in pending {
		if inside[i] >= 0 {
			to := &pending[inside[i]]
			base := u32(len(to.chain.points))
			append(&to.chain.points, ..s.chain.points[:])
			for t in s.chain.tris {
				o := t
				o.p += base
				append(&to.chain.tris, o)
			}
			to.volume += s.volume
			to.area += s.area
			to.hollow = true
		}
	}
	for s, i in pending {
		if inside[i] < 0 {
			append(&made, s)
		}
	}
	for &s, i in made {
		for &t in s.chain.tris {
			t.solid = i32(i)
		}
	}
	if closed > 0 {
		append(notes, fmt.aprintf("%d opening%s in the mesh %s closed with the inside material", closed, closed == 1 ? "" : "s", closed == 1 ? "was" : "were"))
	}
	if sheets > 0 {
		append(notes, fmt.aprintf("%d sheet%s without thickness %s made %.2g in thick", sheets, sheets == 1 ? "" : "s", sheets == 1 ? "was" : "were", thickness))
	}
	if shells > 0 {
		append(notes, fmt.aprintf("%d open part%s cut as a shell, with walls %.3g in thick", shells, shells == 1 ? " is" : "s are", o.wall))
	}
	if turned > 0 {
		append(notes, fmt.aprintf("%d part%s facing inwards %s turned the right way round", turned, turned == 1 ? "" : "s", turned == 1 ? "was" : "were"))
	}
	if flat > 0 {
		append(notes, fmt.aprintf("%d part%s without area or volume %s left out", flat, flat == 1 ? "" : "s", flat == 1 ? "was" : "were"))
	}
	return made[:], source
}

// The thickness a sheet gets when none is chosen, inches.
fracture_thickness :: proc(diagonal: f32) -> f32 {
	return clamp(diagonal * 0.01, 0.05, 1)
}

// Which part each triangle is of: triangles meet across an edge two of them
// share. Where more meet (boxes touching along an edge) they stay apart when
// each part has the edge closed on its own.
@(private = "file")
frac_parts :: proc(tris: []Frac_Tri) -> (group: []i32, count: int) {
	parent := make([]i32, len(tris), context.temp_allocator)
	for &p, i in parent {
		p = i32(i)
	}
	edges := frac_edges(tris)
	next :: proc(edges: []Frac_Edge, i: int) -> int {
		k := i
		for k < len(edges) && edges[k].key == edges[i].key {
			k += 1
		}
		return k
	}
	for i := 0; i < len(edges); {
		k := next(edges, i)
		if k - i == 2 {
			frac_join(parent, edges[i].tri, edges[i + 1].tri)
		}
		i = k
	}
	for i := 0; i < len(edges); {
		k := next(edges, i)
		if k - i > 2 {
			apart := true
			for a in i ..< k {
				balance := 0
				for b in i ..< k {
					if frac_find(parent, edges[a].tri) == frac_find(parent, edges[b].tri) {
						balance += edges[b].forward ? 1 : -1
					}
				}
				apart &&= balance == 0
			}
			if !apart {
				for a in i + 1 ..< k {
					frac_join(parent, edges[i].tri, edges[a].tri)
				}
			}
		}
		i = k
	}
	number := make([]i32, len(tris), context.temp_allocator)
	group = make([]i32, len(tris), context.temp_allocator)
	for _, i in tris {
		root := frac_find(parent, i32(i))
		if number[root] == 0 {
			count += 1
			number[root] = i32(count)
		}
		group[i] = number[root] - 1
	}
	return
}

// The triangles with the points they use alone.
@(private)
frac_solid_of :: proc(points: [][3]f64, tris: []Frac_Tri) -> (s: Frac_Solid) {
	map_ := make(map[u32]u32, len(tris), context.temp_allocator)
	reserve(&s.chain.tris, len(tris))
	reserve(&s.chain.points, len(tris) / 2 + 2)
	for t in tris {
		o := t
		for v, k in t.p {
			id, seen := map_[v]
			if !seen {
				id = u32(len(s.chain.points))
				map_[v] = id
				append(&s.chain.points, points[v])
			}
			o.p[k] = id
		}
		append(&s.chain.tris, o)
	}
	return
}

@(private)
frac_measure :: proc(s: ^Frac_Solid) {
	s.volume = frac_volume(s.chain.points[:], s.chain.tris[:])
	s.area = 0
	for t in s.chain.tris {
		s.area += frac_area(s.chain.points[:], t)
	}
	s.lo, s.hi = frac_bounds(s.chain.points[:])
}

// The mesh it comes from, and the material most of it has.
@(private = "file")
frac_name :: proc(s: ^Frac_Solid, source: Frac_Source) {
	s.material = -1
	most: f64
	seen := make([dynamic][2]f64, context.temp_allocator)
	for t in s.chain.tris {
		m := f64(source.material[t.src])
		at := -1
		for x, i in seen {
			if x[0] == m {
				at = i
			}
		}
		if at < 0 {
			at = len(seen)
			append(&seen, [2]f64{m, 0})
		}
		seen[at][1] += frac_area(s.chain.points[:], t)
		if seen[at][1] > most {
			most, s.material = seen[at][1], int(m)
		}
	}
	s.name = source.meshes[source.mesh[s.chain.tris[0].src]].name
}

// A sheet drawn from both sides by two triangles back to back holds nothing:
// one of each pair goes, and the sheet is thickened as any other.
@(private = "file")
frac_drop_twins :: proc(c: ^Frac_Chain) {
	Twin :: struct {
		ids: [3]u32,
		odd: bool,
	}
	of :: proc(p: [3]u32) -> Twin {
		k := p[0] < p[1] ? (p[0] < p[2] ? 0 : 2) : (p[1] < p[2] ? 1 : 2)
		a, b, c := p[k], p[(k + 1) % 3], p[(k + 2) % 3]
		return b < c ? {{a, b, c}, false} : {{a, c, b}, true}
	}
	seen := make(map[Twin]i32, len(c.tris), context.temp_allocator)
	dropped := make([]bool, len(c.tris), context.temp_allocator)
	any_ := false
	for t, i in c.tris {
		key := of(t.p)
		back := Twin{key.ids, !key.odd}
		if k, ok := seen[back]; ok && k > 0 {
			dropped[i], any_ = true, true
			seen[back] = 0
		} else {
			seen[key] = i32(i) + 1
		}
	}
	if !any_ {
		return
	}
	n := 0
	for t, i in c.tris {
		if !dropped[i] {
			c.tris[n] = t
			n += 1
		}
	}
	resize(&c.tris, n)
}

// Gives the surface an inner side `thickness` under it, and a rim along its
// open edges. A sheet's other side is drawn as its front is; a hollow part's
// inner wall is inside. No wall goes further than a third of the way to the
// surface across.
@(private)
frac_thicken :: proc(c: ^Frac_Chain, thickness: f64, sheet: bool) {
	n := len(c.points)
	tree := frac_tree(c^)
	normals := make([][3]f64, n, context.temp_allocator)
	faces := make([][3]f64, len(c.tris), context.temp_allocator)
	for t, i in c.tris {
		a, b, d := c.points[t.p[0]], c.points[t.p[1]], c.points[t.p[2]]
		faces[i] = hull_normalize(hull_cross(b - a, d - a))
		for k in 0 ..< 3 {
			// By the corner's angle, so the triangulation does not matter.
			x := hull_normalize(c.points[t.p[(k + 1) % 3]] - c.points[t.p[k]])
			y := hull_normalize(c.points[t.p[(k + 2) % 3]] - c.points[t.p[k]])
			normals[t.p[k]] += faces[i] * math.acos(clamp(hull_dot(x, y), -1, 1))
		}
	}
	lean := make([]f64, n, context.temp_allocator)
	for &x, i in lean {
		x = 1
		normals[i] = hull_normalize(normals[i])
	}
	for t, i in c.tris {
		for v in t.p {
			lean[v] = min(lean[v], hull_dot(normals[v], faces[i]))
		}
	}
	// Where the faces about a point look apart, their mean may lead out of
	// the part: turned until every one of them has it under it.
	odd := false
	for x in lean {
		odd ||= x < 0.35
	}
	for round := 0; odd && round < 40; round += 1 {
		worst := make([]i32, n, context.temp_allocator)
		least := make([]f64, n, context.temp_allocator)
		slice.fill(least, 2)
		for t, i in c.tris {
			for v in t.p {
				if d := hull_dot(normals[v], faces[i]); faces[i] != {} && d < least[v] {
					least[v], worst[v] = d, i32(i)
				}
			}
		}
		for v in 0 ..< n {
			if round == 0 || least[v] > lean[v] {
				lean[v] = least[v]
			}
			if least[v] < 0.35 {
				normals[v] = hull_normalize(normals[v] + faces[worst[v]] * (0.4 / f64(1 + round / 8)))
			}
		}
	}
	if odd {
		slice.fill(lean, 1)
		for t, i in c.tris {
			if faces[i] == {} {
				continue
			}
			for v in t.p {
				lean[v] = min(lean[v], hull_dot(normals[v], faces[i]))
			}
		}
	}
	open := frac_open(c.tris[:])
	count := len(c.tris)
	for i in 0 ..< n {
		step := thickness / max(lean[i], 0.35)
		if lean[i] < 0.05 {
			// No way in from here: the wall runs to a point.
			step = thickness * 1e-3
		}
		across := frac_ray(&tree, c.points[i] - normals[i] * thickness * 1e-3, -normals[i], step * 3)
		step = min(step, across / 3)
		append(&c.points, c.points[i] - normals[i] * step)
	}
	base := u32(n)
	for i in 0 ..< count {
		t := c.tris[i]
		t.p = {t.p[0] + base, t.p[2] + base, t.p[1] + base}
		t.w = {t.w[0], t.w[2], t.w[1]}
		t.flip = !t.flip
		if !sheet {
			t.kind = .Wall
		}
		append(&c.tris, t)
	}
	for s in open {
		// The rim walks the open edge the way that closes it.
		a, b := s[0], s[1]
		rim := Frac_Tri {
			src  = -1,
			key  = -1,
			kind = .Wall,
		}
		rim.p = {a, b, b + base}
		append(&c.tris, rim)
		rim.p = {a, b + base, a + base}
		append(&c.tris, rim)
	}
}

// How often the chain winds around p: 1 inside, 0 outside.
@(private = "file")
frac_winding :: proc(c: Frac_Chain, p: [3]f64) -> f64 {
	total: f64
	for t in c.tris {
		x, y, z := c.points[t.p[0]] - p, c.points[t.p[1]] - p, c.points[t.p[2]] - p
		lx, ly, lz := hull_length(x), hull_length(y), hull_length(z)
		over := hull_dot(x, hull_cross(y, z))
		under := lx * ly * lz + hull_dot(x, y) * lz + hull_dot(y, z) * lx + hull_dot(z, x) * ly
		total += 2 * math.atan2(over, under)
	}
	return total / (4 * math.PI)
}

// How far from `from` along direction the tree's surface is, at most reach;
// with fronts, only surface that faces back.
@(private)
frac_ray :: proc(b: ^Face_Bvh, from, direction: [3]f64, reach: f64, fronts := false) -> f64 {
	if len(b.nodes) == 0 {
		return reach
	}
	best := reach
	stack: [64]i32
	depth := 1
	inverse := [3]f64{1 / direction.x, 1 / direction.y, 1 / direction.z}
	for depth > 0 {
		depth -= 1
		node := b.nodes[stack[depth]]
		near, far := 0.0, best
		for k in 0 ..< 3 {
			if direction[k] == 0 {
				if from[k] < f64(node.low[k]) || from[k] > f64(node.high[k]) {
					far = -1
				}
				continue
			}
			t0, t1 := (f64(node.low[k]) - from[k]) * inverse[k], (f64(node.high[k]) - from[k]) * inverse[k]
			near, far = max(near, min(t0, t1)), min(far, max(t0, t1))
		}
		if near > far * (1 + 1e-6) + 1e-9 {
			continue
		}
		if node.count > 0 {
			for k in node.first ..< node.first + node.count {
				t := b.triangles[b.order[k]]
				p0, p1, p2 := frac_wide(b.points[t[0]]), frac_wide(b.points[t[1]]), frac_wide(b.points[t[2]])
				e1, e2 := p1 - p0, p2 - p0
				h := hull_cross(direction, e2)
				det := hull_dot(e1, h)
				if abs(det) < 1e-14 || fronts && det < 0 {
					continue
				}
				s := (from - p0) / det
				u := hull_dot(s, h)
				q := hull_cross(s, e1)
				v := hull_dot(direction, q)
				if u < -1e-9 || v < -1e-9 || u + v > 1 + 1e-9 {
					continue
				}
				if d := hull_dot(e2, q); d > 1e-9 && d < best {
					best = d
				}
			}
			continue
		}
		stack[depth], stack[depth + 1] = node.left, node.left + 1
		depth += 2
	}
	return best
}

@(private)
frac_wide :: #force_inline proc "contextless" (p: [3]f32) -> [3]f64 {
	return {f64(p.x), f64(p.y), f64(p.z)}
}

@(private)
frac_narrow :: #force_inline proc "contextless" (p: [3]f64) -> [3]f32 {
	return {f32(p.x), f32(p.y), f32(p.z)}
}

// A tree of the solid's surface for frac_ray, in the temporary allocator.
@(private)
frac_tree :: proc(c: Frac_Chain) -> Face_Bvh {
	points := make([][3]f32, len(c.points), context.temp_allocator)
	for p, i in c.points {
		points[i] = frac_narrow(p)
	}
	triangles := make([][3]i32, len(c.tris), context.temp_allocator)
	for t, i in c.tris {
		triangles[i] = {i32(t.p[0]), i32(t.p[1]), i32(t.p[2])}
	}
	return face_bvh_make(points, triangles, allocator = context.temp_allocator)
}
