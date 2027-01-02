// Convex decomposition: a port of V-HACD 4 (Khaled Mamou and John Ratcliff,
// BSD 3-clause, github.com/kmammou/v-hacd, include/VHACD.h) with its default
// parameters. The mesh is scaled into a unit cube and voxelized (each voxel a
// triangle touches is surface, the rest flood filled from outside, what the
// flood cannot reach inside). A hull is made around the surface voxels' corners;
// while its volume is more than 1% off the voxels', the voxels are split in two
// across the middle of their longest side (the voxels on the cut become
// surface) and each half hulled again, at most ten times deep. The hulls are
// then merged, cheapest first, until there are no more than asked, and on
// while a merge adds less than that 1% (unlike V-HACD, which stops at the
// count): a pair costs the volume its joint hull adds over the two, over the
// whole hull's volume (pairs whose bounds do not meet, the volume of their
// joint bounds).
// Last, each hull's vertices are drawn onto the mesh where it lies within a
// voxel ("shrink wrap") and the hull is made again with at most so many
// vertices. Its experimental best-plane search (off by default) is left out,
// and the hulls are V-HACD's own construction (collision_hull.odin).
package domain

import "base:runtime"
import pq "core:container/priority_queue"
import "core:math"
import "core:mem/virtual"
import "core:slice"

Vhacd_Options :: struct {
	// At most this many hulls.
	max_hulls:       int,
	// Voxels in the mesh's bounds.
	resolution:      int,
	// A hull within this percentage of its voxels' volume is not split.
	volume_error:    f64,
	max_depth:       int,
	max_vertices:    int,
	// Below this many voxels along every side, a piece is not split.
	min_edge_length: int,
	shrink_wrap:     bool,
}

VHACD_DEFAULTS :: Vhacd_Options {
	max_hulls       = 64,
	resolution      = 400_000,
	volume_error    = 1,
	max_depth       = 10,
	max_vertices    = 64,
	min_edge_length = 2,
	shrink_wrap     = true,
}

@(private = "file")
Voxel :: [3]u16

@(private = "file")
Voxel_Value :: enum u8 {
	Undefined,
	Outside_To_Walk,
	Outside,
	Inside,
	Surface,
}

@(private = "file")
Volume :: struct {
	dim:      [3]int,
	scale:    f64,
	lo:       [3]f64,
	data:     []Voxel_Value,
	surface:  [dynamic]Voxel,
	interior: [dynamic]Voxel,
}

@(private = "file")
Voxel_Hull :: struct {
	surface:     []Voxel,
	new_surface: []Voxel,
	interior:    []Voxel,
	lo, hi:      [3]int,
	depth:       int,
	hull:        Hull,
	has_hull:    bool,
	volume_error: f64,
}

@(private = "file")
Merge_Hull :: struct {
	hull:   Hull,
	volume: f64,
	lo, hi: [3]f64,
	alive:  bool,
}

@(private = "file")
Hull_Pair :: struct {
	a, b:      int,
	concavity: f64,
}

// Splits a triangle mesh (positions, three indices per triangle) into convex
// hulls, in the mesh's own space.
vhacd :: proc(positions: [][3]f32, indices: []u32, options: Vhacd_Options, allocator := context.allocator) -> []Hull {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	o := options
	if o.max_hulls <= 0 {
		o.max_hulls = VHACD_DEFAULTS.max_hulls
	}
	if o.resolution <= 0 {
		o.resolution = VHACD_DEFAULTS.resolution
	}
	if o.volume_error <= 0 {
		o.volume_error = VHACD_DEFAULTS.volume_error
	}
	if o.max_depth <= 0 {
		o.max_depth = VHACD_DEFAULTS.max_depth
	}
	if o.max_vertices <= 0 {
		o.max_vertices = VHACD_DEFAULTS.max_vertices
	}
	if o.min_edge_length <= 0 {
		o.min_edge_length = VHACD_DEFAULTS.min_edge_length
	}
	if len(positions) == 0 || len(indices) < 3 {
		return nil
	}

	// The mesh in a unit cube about its centre, welded within a thousandth.
	lo, hi := positions[0], positions[0]
	for p in positions {
		lo = {min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)}
		hi = {max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z)}
	}
	center := ([3]f64{f64(lo.x), f64(lo.y), f64(lo.z)} + [3]f64{f64(hi.x), f64(hi.y), f64(hi.z)}) * .5
	extent := f64(max(hi.x - lo.x, hi.y - lo.y, hi.z - lo.z))
	if extent <= 0 {
		return nil
	}
	inverse := 1 / extent
	keys := make([][3]i32, len(positions), context.temp_allocator)
	normalized := make([][3]f64, len(positions), context.temp_allocator)
	for p, i in positions {
		q := ([3]f64{f64(p.x), f64(p.y), f64(p.z)} - center) * inverse
		normalized[i] = q
		keys[i] = {i32(math.round(q.x * 1000)), i32(math.round(q.y * 1000)), i32(math.round(q.z * 1000))}
	}
	first := weld_keys(keys, context.temp_allocator)
	points := make([dynamic][3]f64, 0, len(positions), context.temp_allocator)
	index_of := make([]u32, len(positions), context.temp_allocator)
	for f, i in first {
		if int(f) == i {
			index_of[i] = u32(len(points))
			append(&points, normalized[i])
		} else {
			index_of[i] = index_of[f]
		}
	}
	tris := make([dynamic][3]u32, 0, len(indices) / 3, context.temp_allocator)
	for t := 0; t + 2 < len(indices); t += 3 {
		if int(indices[t]) >= len(positions) || int(indices[t + 1]) >= len(positions) || int(indices[t + 2]) >= len(positions) {
			continue
		}
		a, b, c := index_of[indices[t]], index_of[indices[t + 1]], index_of[indices[t + 2]]
		if a != b && b != c && c != a {
			append(&tris, [3]u32{a, b, c})
		}
	}
	if len(tris) == 0 {
		return nil
	}
	tree := tree_build(points[:], tris[:])

	volume := voxelize(points[:], tris[:], o.resolution)
	root := Voxel_Hull {
		surface  = volume.surface[:],
		interior = volume.interior[:],
		hi       = volume.dim - 1,
	}
	voxel_hull_finish(&root, &volume)
	overall := root.has_hull ? hull_volume(root.hull) : 0

	// Heaps, one per worker: pieces split on a worker live in its heap until
	// the hulls are made; merge costs use a scratch heap each, freed as they go.
	workers := clamp(rig_cpu_count - 2, 1, 32)
	arenas := make([]virtual.Arena, 2 * workers, context.temp_allocator)
	for &a in arenas {
		_ = virtual.arena_init_growing(&a)
	}
	defer for &a in arenas {
		virtual.arena_destroy(&a)
	}
	scratch := arenas[workers:]

	// Split until every piece is complete, each round's pieces side by side.
	done := make([dynamic]Hull, 0, 64, context.temp_allocator)
	pending := make([dynamic]Voxel_Hull, 0, 64, context.temp_allocator)
	append(&pending, root)
	Round :: struct {
		pending: []Voxel_Hull,
		halves:  [][2]Voxel_Hull,
		split:   []bool,
		stop:    bool,
		volume:  ^Volume,
		options: Vhacd_Options,
		arenas:  []virtual.Arena,
	}
	for len(pending) > 0 {
		round := Round {
			pending = pending[:],
			halves  = make([][2]Voxel_Hull, len(pending), context.temp_allocator),
			split   = make([]bool, len(pending), context.temp_allocator),
			stop    = len(pending) + len(done) > 100_000,
			volume  = &volume,
			options = o,
			arenas  = arenas[:workers],
		}
		rig_parallel_for(len(pending), workers, &round, proc(data: rawptr, worker, item: int) {
			r := (^Round)(data)
			vh := r.pending[item]
			if r.stop || voxel_hull_complete(vh, r.options) {
				return
			}
			context.allocator = virtual.arena_allocator(&r.arenas[worker])
			context.temp_allocator = context.allocator
			a, b := voxel_hull_split(vh, r.volume)
			r.halves[item] = {a, b}
			r.split[item] = true
		})
		next := make([dynamic]Voxel_Hull, 0, 2 * len(pending), context.temp_allocator)
		for vh, i in pending {
			if round.split[i] {
				append(&next, round.halves[i][0], round.halves[i][1])
			} else if vh.has_hull {
				append(&done, vh.hull)
			}
		}
		pending = next
	}
	if overall <= 0 {
		overall = 1
	}

	hulls := make([dynamic]Merge_Hull, 0, len(done), context.temp_allocator)
	for h in done {
		append(&hulls, merge_hull_make(h))
	}
	live := len(hulls)
	if live > 1 {
		// Every pair's cost, a row of the triangle per item.
		Costs :: struct {
			hulls:   []Merge_Hull,
			against: int,
			overall: f64,
			costs:   []f64,
			arenas:  []virtual.Arena,
		}
		n := len(hulls)
		costs := Costs {
			hulls   = hulls[:],
			overall = overall,
			costs   = make([]f64, n * (n - 1) / 2, context.temp_allocator),
			arenas  = scratch,
		}
		rig_parallel_for(n - 1, workers, &costs, proc(data: rawptr, worker, item: int) {
			c := (^Costs)(data)
			context.temp_allocator = virtual.arena_allocator(&c.arenas[worker])
			i := item + 1
			row := c.costs[i * (i - 1) / 2:]
			for j in 0 ..< i {
				row[j] = merge_cost(c.hulls[i], c.hulls[j], c.overall)
			}
			free_all(context.temp_allocator)
		})
		queue: pq.Priority_Queue(Hull_Pair)
		pq.init(&queue, proc(a, b: Hull_Pair) -> bool {return a.concavity < b.concavity}, pq.default_swap_proc(Hull_Pair), max(len(costs.costs), 16), context.temp_allocator)
		for i in 1 ..< n {
			for j in 0 ..< i {
				pq.push(&queue, Hull_Pair{i, j, costs.costs[i * (i - 1) / 2 + j]})
			}
		}
		against := make([]f64, 0, context.temp_allocator)
		// Down to the most asked for, then on while a merge adds less than
		// the volume error to the whole's volume (a barrel's pieces become
		// one hull, an arch's sides stay apart).
		for live > 1 && pq.len(queue) > 0 {
			pair := pq.pop(&queue)
			if !hulls[pair.a].alive || !hulls[pair.b].alive {
				continue
			}
			if live <= o.max_hulls && pair.concavity * 100 >= o.volume_error {
				break
			}
			joined := merge_hull_make(convex_hull(merge_points(hulls[pair.a].hull, hulls[pair.b].hull), 0, context.temp_allocator))
			hulls[pair.a].alive = false
			hulls[pair.b].alive = false
			live -= 1
			id := len(hulls)
			append(&hulls, joined)
			// The new hull's cost against each live one.
			if len(against) < id {
				against = make([]f64, 2 * id, context.temp_allocator)
			}
			costs.hulls = hulls[:]
			costs.against = id
			costs.costs = against
			rig_parallel_for(id, workers, &costs, proc(data: rawptr, worker, k: int) {
				c := (^Costs)(data)
				if !c.hulls[k].alive {
					return
				}
				context.temp_allocator = virtual.arena_allocator(&c.arenas[worker])
				c.costs[k] = merge_cost(c.hulls[c.against], c.hulls[k], c.overall)
				free_all(context.temp_allocator)
			})
			for k in 0 ..< id {
				if hulls[k].alive {
					pq.push(&queue, Hull_Pair{id, k, against[k]})
				}
			}
		}
	}

	// Shrink wrapped onto the mesh, capped in vertices, back in the mesh's space.
	out := make([dynamic]Hull, 0, live, allocator)
	for h in hulls {
		if !h.alive {
			continue
		}
		pts := slice.clone(h.hull.points, context.temp_allocator)
		if o.shrink_wrap {
			for &p in pts {
				if near, ok := tree_closest_within(&tree, p, volume.scale); ok {
					p = near
				}
			}
		}
		reduced := convex_hull(pts, o.max_vertices, context.temp_allocator)
		if len(reduced.triangles) == 0 {
			reduced = h.hull
		}
		final := Hull {
			points    = make([][3]f64, len(reduced.points), allocator),
			triangles = slice.clone(reduced.triangles, allocator),
		}
		for p, i in reduced.points {
			final.points[i] = p * extent + center
		}
		append(&out, final)
	}
	return out[:]
}

// ---- voxels ------------------------------------------------------------------------------

@(private = "file")
voxelize :: proc(points: [][3]f64, tris: [][3]u32, resolution: int) -> Volume {
	v: Volume
	dim := max(int(math.pow(f64(resolution), .33) * 1.5), 32)
	lo, hi := points[0], points[0]
	for p in points {
		lo = {min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)}
		hi = {max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z)}
	}
	v.lo = lo
	d := hi - lo
	r: f64
	switch {
	case d.x >= d.y && d.x >= d.z:
		r = d.x
		v.dim = {dim, 2 + int(f64(dim) * d.y / d.x), 2 + int(f64(dim) * d.z / d.x)}
	case d.y >= d.x && d.y >= d.z:
		r = d.y
		v.dim = {2 + int(f64(dim) * d.x / d.y), dim, 2 + int(f64(dim) * d.z / d.y)}
	case:
		r = d.z
		v.dim = {2 + int(f64(dim) * d.x / d.z), 2 + int(f64(dim) * d.y / d.z), dim}
	}
	v.scale = r / f64(dim - 1)
	inverse := f64(dim - 1) / r
	v.data = make([]Voxel_Value, v.dim.x * v.dim.y * v.dim.z, context.temp_allocator)
	v.surface = make([dynamic]Voxel, 0, 1024, context.temp_allocator)
	for t in tris {
		p: [3][3]f64
		i0, i1: [3]int
		for c in 0 ..< 3 {
			p[c] = (points[t[c]] - lo) * inverse
			cell := [3]int{int(p[c].x + .5), int(p[c].y + .5), int(p[c].z + .5)}
			if c == 0 {
				i0, i1 = cell, cell
			} else {
				i0 = {min(i0.x, cell.x), min(i0.y, cell.y), min(i0.z, cell.z)}
				i1 = {max(i1.x, cell.x), max(i1.y, cell.y), max(i1.z, cell.z)}
			}
		}
		for k in 0 ..< 3 {
			if i0[k] > 0 {
				i0[k] -= 1
			}
			if i1[k] < v.dim[k] {
				i1[k] += 1
			}
		}
		for i in i0.x ..< i1.x {
			for j in i0.y ..< i1.y {
				for k in i0.z ..< i1.z {
					at := volume_at(&v, i, j, k)
					if v.data[at] == .Undefined && tri_box_overlap({f64(i), f64(j), f64(k)}, {.5, .5, .5}, p[0], p[1], p[2]) {
						v.data[at] = .Surface
						append(&v.surface, Voxel{u16(i), u16(j), u16(k)})
					}
				}
			}
		}
	}
	// Flood the outside from the box's faces, then what is left is inside.
	for i in 0 ..< v.dim.x {
		for j in 0 ..< v.dim.y {
			for k in 0 ..< v.dim.z {
				edge := i == 0 || j == 0 || k == 0 || i == v.dim.x - 1 || j == v.dim.y - 1 || k == v.dim.z - 1
				at := volume_at(&v, i, j, k)
				if edge && v.data[at] == .Undefined {
					v.data[at] = .Outside_To_Walk
				}
			}
		}
	}
	strides := [3]int{v.dim.y * v.dim.z, v.dim.z, 1}
	for {
		walked := 0
		for i in 0 ..< v.dim.x {
			for j in 0 ..< v.dim.y {
				for k in 0 ..< v.dim.z {
					at := volume_at(&v, i, j, k)
					if v.data[at] != .Outside_To_Walk {
						continue
					}
					walked += 1
					v.data[at] = .Outside
					cell := [3]int{i, j, k}
					for axis in 0 ..< 3 {
						walk(&v, at, cell[axis], v.dim[axis], strides[axis])
					}
				}
			}
		}
		if walked == 0 {
			break
		}
	}
	v.interior = make([dynamic]Voxel, 0, 1024, context.temp_allocator)
	for i in 0 ..< v.dim.x {
		for j in 0 ..< v.dim.y {
			for k in 0 ..< v.dim.z {
				at := volume_at(&v, i, j, k)
				if v.data[at] == .Undefined {
					v.data[at] = .Inside
					append(&v.interior, Voxel{u16(i), u16(j), u16(k)})
				}
			}
		}
	}
	return v
}

// Marks up to 64 undefined voxels either way along one axis to be walked.
@(private = "file")
walk :: proc(v: ^Volume, at, position, size, stride: int) {
	WALK :: 64
	for step, count := position + 1, 0; step < size && count < WALK; step, count = step + 1, count + 1 {
		q := at + (step - position) * stride
		if v.data[q] != .Undefined {
			break
		}
		v.data[q] = .Outside_To_Walk
	}
	for step, count := position - 1, 0; step >= 0 && count < WALK; step, count = step - 1, count + 1 {
		q := at - (position - step) * stride
		if v.data[q] != .Undefined {
			break
		}
		v.data[q] = .Outside_To_Walk
	}
}

@(private = "file")
volume_at :: #force_inline proc "contextless" (v: ^Volume, i, j, k: int) -> int {
	return k + j * v.dim.z + i * v.dim.y * v.dim.z
}

// Akenine-Möller's triangle and box overlap test (separating axes).
@(private = "file")
tri_box_overlap :: proc "contextless" (center, half, a, b, c: [3]f64) -> bool {
	v0, v1, v2 := a - center, b - center, c - center
	e0, e1, e2 := v1 - v0, v2 - v1, v0 - v2
	axis_test :: #force_inline proc "contextless" (pa, pb, fa, fb, x0, y0, x1, y1, h1, h2: f64) -> bool {
		p0 := pa * x0 + pb * y0
		p1 := pa * x1 + pb * y1
		lo, hi := min(p0, p1), max(p0, p1)
		rad := fa * h1 + fb * h2
		return !(lo > rad || hi < -rad)
	}
	fex, fey, fez := abs(e0.x), abs(e0.y), abs(e0.z)
	if !axis_test(e0.z, -e0.y, fez, fey, v0.y, v0.z, v2.y, v2.z, half.y, half.z) {return false}
	if !axis_test(-e0.z, e0.x, fez, fex, v0.x, v0.z, v2.x, v2.z, half.x, half.z) {return false}
	if !axis_test(e0.y, -e0.x, fey, fex, v1.x, v1.y, v2.x, v2.y, half.x, half.y) {return false}
	fex, fey, fez = abs(e1.x), abs(e1.y), abs(e1.z)
	if !axis_test(e1.z, -e1.y, fez, fey, v0.y, v0.z, v2.y, v2.z, half.y, half.z) {return false}
	if !axis_test(-e1.z, e1.x, fez, fex, v0.x, v0.z, v2.x, v2.z, half.x, half.z) {return false}
	if !axis_test(e1.y, -e1.x, fey, fex, v0.x, v0.y, v1.x, v1.y, half.x, half.z) {return false}
	fex, fey, fez = abs(e2.x), abs(e2.y), abs(e2.z)
	if !axis_test(e2.z, -e2.y, fez, fey, v0.y, v0.z, v1.y, v1.z, half.y, half.z) {return false}
	if !axis_test(-e2.z, e2.x, fez, fex, v0.x, v0.z, v1.x, v1.z, half.x, half.z) {return false}
	if !axis_test(e2.y, -e2.x, fey, fex, v1.x, v1.y, v2.x, v2.y, half.x, half.y) {return false}
	for k in 0 ..< 3 {
		lo, hi := min(v0[k], v1[k], v2[k]), max(v0[k], v1[k], v2[k])
		if lo > half[k] || hi < -half[k] {
			return false
		}
	}
	normal := hull_cross(e0, e1)
	vmin, vmax: [3]f64
	for q in 0 ..< 3 {
		if normal[q] > 0 {
			vmin[q], vmax[q] = -half[q] - v0[q], half[q] - v0[q]
		} else {
			vmin[q], vmax[q] = half[q] - v0[q], -half[q] - v0[q]
		}
	}
	if hull_dot(normal, vmin) > 0 {
		return false
	}
	return hull_dot(normal, vmax) >= 0
}

// ---- pieces ------------------------------------------------------------------------------

// The hull of a piece (the corners of its surface voxels) and its volume
// error. Only the lowest and highest corner of each row along x can be a hull
// vertex (any other lies between two), so only those are hulled.
@(private = "file")
voxel_hull_finish :: proc(vh: ^Voxel_Hull, v: ^Volume) {
	adjust := v.lo - v.scale * .5
	ly, lz := vh.lo.y, vh.lo.z
	ny, nz := vh.hi.y - ly + 2, vh.hi.z - lz + 2
	rows := make([][2]int, max(ny * nz, 0), context.temp_allocator)
	for &r in rows {
		r = {max(int), -1}
	}
	for list in ([2][]Voxel{vh.surface, vh.new_surface}) {
		for x in list {
			for c in 0 ..< 4 {
				y, z := int(x.y) + (c & 1) - ly, int(x.z) + (c >> 1) - lz
				if y < 0 || z < 0 || y >= ny || z >= nz {
					continue
				}
				r := &rows[y * nz + z]
				r[0] = min(r[0], int(x.x))
				r[1] = max(r[1], int(x.x) + 1)
			}
		}
	}
	cloud := make([dynamic][3]f64, 0, 2 * len(rows), context.temp_allocator)
	for r, i in rows {
		if r[1] < 0 {
			continue
		}
		y, z := f64(i / nz + ly), f64(i % nz + lz)
		append(&cloud, [3]f64{f64(r[0]), y, z} * v.scale + adjust, [3]f64{f64(r[1]), y, z} * v.scale + adjust)
	}
	vh.hull = convex_hull(cloud[:], 0, context.temp_allocator)
	vh.has_hull = len(vh.hull.triangles) > 0
	hull := vh.has_hull ? hull_volume(vh.hull) : 0
	voxel := v.scale * v.scale * v.scale * f64(len(vh.interior) + len(vh.new_surface) + len(vh.surface))
	vh.volume_error = voxel > 0 ? abs(hull - voxel) * 100 / voxel : 0
}

@(private = "file")
voxel_hull_complete :: proc(vh: Voxel_Hull, o: Vhacd_Options) -> bool {
	if !vh.has_hull || vh.volume_error < o.volume_error || vh.depth > o.max_depth {
		return true
	}
	d := vh.hi - vh.lo
	return d.x <= o.min_edge_length && d.y <= o.min_edge_length && d.z <= o.min_edge_length
}

// The two halves of a piece, cut across the middle of its longest side.
@(private = "file")
voxel_hull_split :: proc(parent: Voxel_Hull, v: ^Volume) -> (a, b: Voxel_Hull) {
	d := parent.hi - parent.lo
	axis := 2
	switch {
	case d.x >= d.y && d.x >= d.z:
		axis = 0
	case d.y >= d.x && d.y >= d.z:
		axis = 1
	}
	at := (parent.hi[axis] + 1 + parent.lo[axis]) / 2
	half :: proc(parent: Voxel_Hull, v: ^Volume, axis, at: int, upper: bool) -> Voxel_Hull {
		lo, hi := parent.lo, parent.hi
		if upper {
			lo[axis] = at + 1
		} else {
			hi[axis] = at
		}
		inside :: #force_inline proc "contextless" (x: Voxel, lo, hi: [3]int) -> bool {
			return int(x.x) >= lo.x && int(x.y) >= lo.y && int(x.z) >= lo.z && int(x.x) <= hi.x && int(x.y) <= hi.y && int(x.z) <= hi.z
		}
		cut := upper ? lo[axis] : at
		interior := make([dynamic]Voxel, 0, len(parent.interior) / 2 + 1, context.temp_allocator)
		new_surface := make([dynamic]Voxel, 0, len(parent.new_surface) / 2 + 16, context.temp_allocator)
		surface := make([dynamic]Voxel, 0, len(parent.surface) / 2 + 1, context.temp_allocator)
		for x in parent.interior {
			if inside(x, lo, hi) {
				if int(x[axis]) == cut {
					append(&new_surface, x)
				} else {
					append(&interior, x)
				}
			}
		}
		for x in parent.surface {
			if inside(x, lo, hi) {
				append(&surface, x)
			}
		}
		for x in parent.new_surface {
			if inside(x, lo, hi) {
				append(&new_surface, x)
			}
		}
		vh := Voxel_Hull {
			surface     = surface[:],
			new_surface = new_surface[:],
			interior    = interior[:],
			depth       = parent.depth + 1,
			lo          = {max(int), max(int), max(int)},
			hi          = {0, 0, 0},
		}
		for list in ([3][]Voxel{vh.surface, vh.new_surface, vh.interior}) {
			for x in list {
				p := [3]int{int(x.x), int(x.y), int(x.z)}
				vh.lo = {min(vh.lo.x, p.x), min(vh.lo.y, p.y), min(vh.lo.z, p.z)}
				vh.hi = {max(vh.hi.x, p.x), max(vh.hi.y, p.y), max(vh.hi.z, p.z)}
			}
		}
		voxel_hull_finish(&vh, v)
		return vh
	}
	return half(parent, v, axis, at, false), half(parent, v, axis, at, true)
}

// ---- merging -----------------------------------------------------------------------------

@(private = "file")
merge_hull_make :: proc(h: Hull) -> Merge_Hull {
	m := Merge_Hull {
		hull   = h,
		volume = hull_volume(h),
		alive  = len(h.triangles) > 0,
	}
	lo, hi := hull_bounds(h)
	// Inflated by a tenth of half its diagonal.
	grow := hull_length(hi - lo) * .5 * .1
	m.lo, m.hi = lo - grow, hi + grow
	return m
}

@(private = "file")
merge_points :: proc(a, b: Hull) -> [][3]f64 {
	out := make([][3]f64, len(a.points) + len(b.points), context.temp_allocator)
	copy(out, a.points)
	copy(out[len(a.points):], b.points)
	return out
}

// The volume a pair's joint hull adds over the two, over the whole's.
@(private = "file")
merge_cost :: proc(a, b: Merge_Hull, overall: f64) -> f64 {
	meet := a.lo.x <= b.hi.x && b.lo.x <= a.hi.x && a.lo.y <= b.hi.y && b.lo.y <= a.hi.y && a.lo.z <= b.hi.z && b.lo.z <= a.hi.z
	if !meet {
		lo := [3]f64{min(a.lo.x, b.lo.x), min(a.lo.y, b.lo.y), min(a.lo.z, b.lo.z)}
		hi := [3]f64{max(a.hi.x, b.hi.x), max(a.hi.y, b.hi.y), max(a.hi.z, b.hi.z)}
		d := hi - lo
		return abs(a.volume + b.volume - d.x * d.y * d.z) / overall
	}
	joined := convex_hull(merge_points(a.hull, b.hull), 0, context.temp_allocator)
	return abs(a.volume + b.volume - hull_volume(joined)) / overall
}

// ---- the mesh's triangles, for the shrink wrap and for what is measured from them --------

@(private)
Surface_Node :: struct {
	lo, hi:      [3]f64,
	// Children (first, first+1), or a run of triangles when count > 0.
	first, count: int,
}

@(private)
Surface_Tree :: struct {
	nodes:  [dynamic]Surface_Node,
	order:  []u32,
	points: [][3]f64,
	tris:   [][3]u32,
}

@(private)
tree_build :: proc(points: [][3]f64, tris: [][3]u32) -> Surface_Tree {
	t := Surface_Tree {
		points = points,
		tris   = tris,
		order  = make([]u32, len(tris), context.temp_allocator),
		nodes  = make([dynamic]Surface_Node, 0, 2 * len(tris) / 4 + 1, context.temp_allocator),
	}
	for &o, i in t.order {
		o = u32(i)
	}
	centers := make([][3]f64, len(tris), context.temp_allocator)
	for tri, i in tris {
		centers[i] = (points[tri[0]] + points[tri[1]] + points[tri[2]]) / 3
	}
	append(&t.nodes, Surface_Node{})
	Job :: struct {
		node, first, count: int,
	}
	stack := make([dynamic]Job, 0, 64, context.temp_allocator)
	append(&stack, Job{0, 0, len(tris)})
	for len(stack) > 0 {
		job := pop(&stack)
		lo, hi := [3]f64{math.F64_MAX, math.F64_MAX, math.F64_MAX}, [3]f64{-math.F64_MAX, -math.F64_MAX, -math.F64_MAX}
		for o in t.order[job.first:job.first + job.count] {
			for v in tris[o] {
				p := points[v]
				lo = {min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)}
				hi = {max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z)}
			}
		}
		t.nodes[job.node].lo, t.nodes[job.node].hi = lo, hi
		if job.count <= 4 {
			t.nodes[job.node].first, t.nodes[job.node].count = job.first, job.count
			continue
		}
		d := hi - lo
		axis := d.x >= d.y && d.x >= d.z ? 0 : d.y >= d.z ? 1 : 2
		run := t.order[job.first:job.first + job.count]
		half := job.count / 2
		select_nth(run, half, centers, axis)
		left := len(t.nodes)
		append(&t.nodes, Surface_Node{}, Surface_Node{})
		t.nodes[job.node].first = left
		append(&stack, Job{left, job.first, half}, Job{left + 1, job.first + half, job.count - half})
	}
	return t
}

// Reorders run so the triangle at n is the one a sort by centre along axis
// would put there, with none after it lower and none before it higher
// (Hoare's selection).
@(private = "file")
select_nth :: proc(run: []u32, n: int, centers: [][3]f64, axis: int) {
	lo, hi := 0, len(run) - 1
	for lo < hi {
		pivot := centers[run[(lo + hi) / 2]][axis]
		i, j := lo, hi
		for i <= j {
			for centers[run[i]][axis] < pivot {
				i += 1
			}
			for centers[run[j]][axis] > pivot {
				j -= 1
			}
			if i <= j {
				run[i], run[j] = run[j], run[i]
				i += 1
				j -= 1
			}
		}
		switch {
		case n <= j:
			hi = j
		case n >= i:
			lo = i
		case:
			return
		}
	}
}

// The closest point of the mesh to p, when one lies within reach.
@(private)
tree_closest_within :: proc(t: ^Surface_Tree, p: [3]f64, reach: f64) -> (closest: [3]f64, ok: bool) {
	best := reach * reach
	stack: [128]int
	top := 1
	stack[0] = 0
	for top > 0 {
		top -= 1
		n := t.nodes[stack[top]]
		q := [3]f64{clamp(p.x, n.lo.x, n.hi.x), clamp(p.y, n.lo.y, n.hi.y), clamp(p.z, n.lo.z, n.hi.z)}
		if hull_dot(q - p, q - p) > best {
			continue
		}
		if n.count > 0 {
			for o in t.order[n.first:n.first + n.count] {
				tri := t.tris[o]
				c := closest_on_triangle(p, t.points[tri[0]], t.points[tri[1]], t.points[tri[2]])
				if d := hull_dot(c - p, c - p); d <= best {
					best, closest, ok = d, c, true
				}
			}
			continue
		}
		if top + 2 <= len(stack) {
			stack[top], stack[top + 1] = n.first, n.first + 1
			top += 2
		}
	}
	return
}

// Ericson's closest point on a triangle.
closest_on_triangle :: proc "contextless" (p, a, b, c: [3]f64) -> [3]f64 {
	ab, ac, ap := b - a, c - a, p - a
	d1, d2 := hull_dot(ab, ap), hull_dot(ac, ap)
	if d1 <= 0 && d2 <= 0 {
		return a
	}
	bp := p - b
	d3, d4 := hull_dot(ab, bp), hull_dot(ac, bp)
	if d3 >= 0 && d4 <= d3 {
		return b
	}
	vc := d1 * d4 - d3 * d2
	if vc <= 0 && d1 >= 0 && d3 <= 0 {
		return a + ab * (d1 / (d1 - d3))
	}
	cp := p - c
	d5, d6 := hull_dot(ab, cp), hull_dot(ac, cp)
	if d6 >= 0 && d5 <= d6 {
		return c
	}
	vb := d5 * d2 - d1 * d6
	if vb <= 0 && d2 >= 0 && d6 <= 0 {
		return a + ac * (d2 / (d2 - d6))
	}
	va := d3 * d6 - d5 * d4
	if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 {
		return b + (c - b) * ((d4 - d3) / ((d4 - d3) + (d5 - d6)))
	}
	denom := 1 / (va + vb + vc)
	v := vb * denom
	w := vc * denom
	return a + ab * v + ac * w
}
