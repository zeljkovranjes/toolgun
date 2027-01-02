// How far collision is off what is drawn. The space round a mesh is kept in a
// grid, each cell with its distance to the surface. Air is open where somebody
// can get to it: what a ball as wide as the tolerance reaches from outside, so
// a closed box is shut, and so is a gap too narrow to matter. A mesh that
// leaves out the faces nobody sees (the back of a wall clock, the bottom of a
// rock) is no open box: air its faces close round for more than half is shut
// as well, by its winding number, far triangles taken together. A shape is off
// by as much as the open air it takes in lies away from the surface.
package domain

import "base:runtime"
import "core:math"
import "core:mem/virtual"
import "core:slice"

// A cell's side over the tolerance, and the most cells there are: a house gets
// coarser ones.
AIR_CELL_SHARE :: 0.4
AIR_MOST_CELLS :: 16_000_000

// More of the surface than this left bare counts as being off.
COLLISION_BARE :: 0.01

Air_Mark :: enum u8 {
	// Farther from the surface than the tolerance, and not shut.
	Free,
	// Free, and reached from outside.
	Open,
	// Nearer than the tolerance, with open air before it.
	Near,
}

Air_Marks :: bit_set[Air_Mark;u8]

// A point of the drawn surface and the area it stands for.
Air_Sample :: struct {
	p:    [3]f64,
	area: f64,
}

// A drawn mesh and the air round it, lengths in the mesh's units.
Collision_Air :: struct {
	within:  f64,
	cell:    f64,
	lo:      [3]f64,
	dim:     [3]int,
	marks:   []Air_Marks,
	// Each cell's distance to the surface, max(f32) where it is well away.
	near:    []f32,
	// How many open cells come before each in its row along X; a row has one
	// more than it has cells, so any run of it is counted at once.
	before:  []u16,
	// The mesh welded, and each triangle's loose part (parts numbered in the
	// order they come, every part facing out).
	points:  [][3]f64,
	tris:    [][3]u32,
	part:    []u32,
	parts:   int,
	tree:    Surface_Tree,
	samples: []Air_Sample,
}

// The tolerance for a model this many metres across: 2 cm for a prop of
// ordinary size, a thirtieth of a small one, and for a large one growing with
// the root of its size.
collision_within :: proc(meters: f64) -> f64 {
	LEAST, MOST :: 0.6, 2.5
	switch {
	case meters < LEAST:
		return 0.02 * meters / LEAST
	case meters > MOST:
		return 0.02 * math.sqrt(meters / MOST)
	}
	return 0.02
}

// The grid of a mesh. double_sided says per triangle whether both its faces are
// seen (empty for none): such a sheet closes nothing off. ok is false for a
// mesh without a surface.
collision_air :: proc(positions: [][3]f32, indices: []u32, double_sided: []bool, within: f64, allocator := context.allocator) -> (air: Collision_Air, ok: bool) {
	context.allocator = allocator
	air.within = within
	seen := air_weld(&air, positions, indices, double_sided)
	if len(air.tris) == 0 {
		return {}, false
	}
	temp := context.temp_allocator
	context.temp_allocator = allocator
	air.tree = tree_build(air.points, air.tris)
	context.temp_allocator = temp
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)

	lo, hi := air.tree.nodes[0].lo, air.tree.nodes[0].hi
	air.cell = within * AIR_CELL_SHARE
	for {
		margin := within + 3 * air.cell
		size := hi - lo + 2 * margin
		air.lo = lo - margin
		air.dim = {int(size.x / air.cell) + 1, int(size.y / air.cell) + 1, int(size.z / air.cell) + 1}
		cells := f64(air.dim.x) * f64(air.dim.y) * f64(air.dim.z)
		if cells <= AIR_MOST_CELLS && air.dim.x < int(max(u16)) {
			break
		}
		air.cell *= max(math.pow(cells / AIR_MOST_CELLS, 1.0 / 3), 1.02)
	}
	count := air.dim.x * air.dim.y * air.dim.z
	air.marks = make([]Air_Marks, count)
	air.near = make([]f32, count)
	air.before = make([]u16, (air.dim.x + 1) * air.dim.y * air.dim.z)
	workers := clamp(rig_cpu_count - 2, 1, 32)
	air_distances(&air, workers)

	// What begins at its origin's plane stands on it: nobody comes from below.
	floor := abs(lo.z) < within / 2 ? int((lo.z + within - air.lo.z) / air.cell) : 0
	layer := air.dim.x * air.dim.y
	for at in floor * layer ..< count {
		if f64(air.near[at]) > within {
			air.marks[at] = {.Free}
		}
	}
	air_flood(&air)
	if air_shut(&air, seen, workers) {
		for &m in air.marks {
			m -= {.Open}
		}
		air_flood(&air)
	}
	air_approach(&air)
	for row in 0 ..< air.dim.y * air.dim.z {
		total: u16
		from, to := row * air.dim.x, row * (air.dim.x + 1)
		for x in 0 ..< air.dim.x {
			air.before[to + x] = total
			total += .Open in air.marks[from + x] ? 1 : 0
		}
		air.before[to + air.dim.x] = total
	}
	air_sample(&air)
	return air, true
}

@(private)
air_centre :: #force_inline proc "contextless" (air: ^Collision_Air, x, y, z: int) -> [3]f64 {
	return air.lo + ([3]f64{f64(x), f64(y), f64(z)} + .5) * air.cell
}

// The cell p lies in, if it lies in the grid.
@(private = "file")
air_cell :: #force_inline proc "contextless" (air: ^Collision_Air, p: [3]f64) -> (at: int, inside: bool) {
	c := (p - air.lo) / air.cell
	if min(c.x, c.y, c.z) < 0 || int(c.x) >= air.dim.x || int(c.y) >= air.dim.y || int(c.z) >= air.dim.z {
		return 0, false
	}
	return int(c.x) + air.dim.x * (int(c.y) + air.dim.y * int(c.z)), true
}

// The mesh's triangles over welded points, its loose parts told apart and
// turned to face out. Gives back which of them are seen from both sides.
@(private = "file")
air_weld :: proc(air: ^Collision_Air, positions: [][3]f32, indices: []u32, double_sided: []bool) -> []bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = context.allocator == context.temp_allocator)
	step := air.within * .01
	keys := make([][3]i32, len(positions), context.temp_allocator)
	for p, i in positions {
		keys[i] = {i32(math.round(f64(p.x) / step)), i32(math.round(f64(p.y) / step)), i32(math.round(f64(p.z) / step))}
	}
	first := weld_keys(keys, context.temp_allocator)
	index_of := make([]u32, len(positions), context.temp_allocator)
	points := make([dynamic][3]f64, 0, len(positions))
	for f, i in first {
		if int(f) == i {
			index_of[i] = u32(len(points))
			p := positions[i]
			append(&points, [3]f64{f64(p.x), f64(p.y), f64(p.z)})
		} else {
			index_of[i] = index_of[f]
		}
	}
	tris := make([dynamic][3]u32, 0, len(indices) / 3)
	seen := make([dynamic]bool, 0, len(indices) / 3)
	root := make([]u32, len(points), context.temp_allocator)
	for &r, i in root {
		r = u32(i)
	}
	find :: proc "contextless" (root: []u32, i: u32) -> u32 {
		i := i
		for root[i] != i {
			root[i] = root[root[i]]
			i = root[i]
		}
		return i
	}
	for t := 0; t + 2 < len(indices); t += 3 {
		if int(max(indices[t], indices[t + 1], indices[t + 2])) >= len(positions) {
			continue
		}
		v := [3]u32{index_of[indices[t]], index_of[indices[t + 1]], index_of[indices[t + 2]]}
		if v[0] == v[1] || v[1] == v[2] || v[2] == v[0] {
			continue
		}
		append(&tris, v)
		append(&seen, t / 3 < len(double_sided) && double_sided[t / 3])
		a := find(root, v[0])
		for k in 1 ..< 3 {
			root[find(root, v[k])] = a
		}
	}
	air.points, air.tris = points[:], tris[:]
	air.part = make([]u32, len(tris))
	number := make(map[u32]u32, 64, context.temp_allocator)
	volumes := make([dynamic]f64, 0, 64, context.temp_allocator)
	for v, t in tris {
		r := find(root, v[0])
		part, known := number[r]
		if !known {
			part = u32(len(number))
			number[r] = part
			append(&volumes, 0)
		}
		air.part[t] = part
		// About a point of its own, so that a part far off loses no digits.
		o := points[r]
		volumes[part] += hull_dot(points[v[0]] - o, hull_cross(points[v[1]] - o, points[v[2]] - o))
	}
	air.parts = len(number)
	for &v, t in tris {
		if volumes[air.part[t]] < 0 {
			v[1], v[2] = v[2], v[1]
		}
	}
	return seen[:]
}

// Each cell's distance to the surface as far as a little over the tolerance:
// every triangle, in pieces of a few cells, is measured by the cells round it.
@(private = "file")
air_distances :: proc(air: ^Collision_Air, workers: int) {
	SLAB :: 8
	slice.fill(air.near, max(f32))
	band := air.within + 1.5 * air.cell
	pieces := make([dynamic][3][3]f64, 0, len(air.tris), context.temp_allocator)
	for v in air.tris {
		a, b, c := air.points[v[0]], air.points[v[1]], air.points[v[2]]
		n := max(int(math.ceil(max(hull_length(b - a), hull_length(c - b), hull_length(a - c)) / (8 * air.cell))), 1)
		u, w := (b - a) / f64(n), (c - a) / f64(n)
		for i in 0 ..< n {
			for j in 0 ..< n - i {
				p := a + u * f64(i) + w * f64(j)
				append(&pieces, [3][3]f64{p, p + u, p + w})
				if i + j < n - 1 {
					append(&pieces, [3][3]f64{p + u, p + u + w, p + w})
				}
			}
		}
	}
	span :: proc "contextless" (air: ^Collision_Air, piece: [3][3]f64, band: f64, k: int) -> (from, to: int) {
		lo, hi := min(piece[0][k], piece[1][k], piece[2][k]) - band, max(piece[0][k], piece[1][k], piece[2][k]) + band
		from = max(int(math.ceil((lo - air.lo[k]) / air.cell - .5)), 0)
		to = min(int(math.floor((hi - air.lo[k]) / air.cell - .5)), air.dim[k] - 1)
		return
	}
	// Which pieces each slab of layers has to look at.
	slabs := (air.dim.z + SLAB - 1) / SLAB
	starts := make([]int, slabs + 1, context.temp_allocator)
	for piece in pieces {
		from, to := span(air, piece, band, 2)
		for s in from / SLAB ..= to / SLAB {
			starts[s + 1] += 1
		}
	}
	for s in 0 ..< slabs {
		starts[s + 1] += starts[s]
	}
	lists := make([]u32, starts[slabs], context.temp_allocator)
	at := slice.clone(starts, context.temp_allocator)
	for piece, i in pieces {
		from, to := span(air, piece, band, 2)
		for s in from / SLAB ..= to / SLAB {
			lists[at[s]] = u32(i)
			at[s] += 1
		}
	}
	Work :: struct {
		air:    ^Collision_Air,
		pieces: [][3][3]f64,
		starts: []int,
		lists:  []u32,
		band:   f64,
	}
	work := Work{air, pieces[:], starts, lists, band}
	rig_parallel_for(slabs, workers, &work, proc(data: rawptr, worker, slab: int) {
		w := (^Work)(data)
		air := w.air
		for i in w.lists[w.starts[slab]:w.starts[slab + 1]] {
			piece := w.pieces[i]
			x0, x1 := span(air, piece, w.band, 0)
			y0, y1 := span(air, piece, w.band, 1)
			z0, z1 := span(air, piece, w.band, 2)
			for z in max(z0, slab * SLAB) ..= min(z1, slab * SLAB + SLAB - 1) {
				for y in y0 ..= y1 {
					row := air.dim.x * (y + air.dim.y * z)
					for x in x0 ..= x1 {
						p := air_centre(air, x, y, z)
						d := f32(hull_length(closest_on_triangle(p, piece[0], piece[1], piece[2]) - p))
						air.near[row + x] = min(air.near[row + x], d)
					}
				}
			}
		}
	})
}

// Opens the free cells joined to the grid's sides, a run along X at a time.
@(private = "file")
air_flood :: proc(air: ^Collision_Air) {
	stack := make([dynamic]int, 0, 4096, context.temp_allocator)
	wanted :: #force_inline proc "contextless" (m: Air_Marks) -> bool {
		return .Free in m && .Open not_in m
	}
	fill :: proc(air: ^Collision_Air, stack: ^[dynamic]int, seed: int) {
		append(stack, seed)
		row_step, layer := air.dim.x, air.dim.x * air.dim.y
		for len(stack) > 0 {
			at := pop(stack)
			if !wanted(air.marks[at]) {
				continue
			}
			row := at / row_step * row_step
			from, to := at, at
			for from > row && wanted(air.marks[from - 1]) {
				from -= 1
			}
			for to < row + row_step - 1 && wanted(air.marks[to + 1]) {
				to += 1
			}
			for i in from ..= to {
				air.marks[i] += {.Open}
			}
			y, z := at % layer / row_step, at / layer
			for side in 0 ..< 4 {
				step: int
				switch side {
				case 0:
					step = y > 0 ? -row_step : 0
				case 1:
					step = y < air.dim.y - 1 ? row_step : 0
				case 2:
					step = z > 0 ? -layer : 0
				case 3:
					step = z < air.dim.z - 1 ? layer : 0
				}
				if step == 0 {
					continue
				}
				inside := false
				for i in from + step ..= to + step {
					w := wanted(air.marks[i])
					if w && !inside {
						append(stack, i)
					}
					inside = w
				}
			}
		}
	}
	for z in 0 ..< air.dim.z {
		for y in 0 ..< air.dim.y {
			row := air.dim.x * (y + air.dim.y * z)
			step := y == 0 || y == air.dim.y - 1 || z == 0 || z == air.dim.z - 1 ? 1 : air.dim.x - 1
			for x := 0; x < air.dim.x; x += step {
				if wanted(air.marks[row + x]) {
					fill(air, &stack, row + x)
				}
			}
		}
	}
}

// Shuts the open cells that parts with faces left out close round. Parts
// without a gap need no asking: the flood stopped at them. Says whether any
// cell was shut.
@(private = "file")
air_shut :: proc(air: ^Collision_Air, double_sided: []bool, workers: int) -> bool {
	// A part is closed when each edge is gone along as often one way as the other.
	edges := make([][2]u32, 3 * len(air.tris), context.temp_allocator)
	for v, t in air.tris {
		for k in 0 ..< 3 {
			a, b := v[k], v[(k + 1) % 3]
			edges[3 * t + k] = {min(a, b), max(a, b)}
		}
	}
	first := weld_keys(edges, context.temp_allocator)
	turns := make([]i32, len(edges), context.temp_allocator)
	for v, t in air.tris {
		for k in 0 ..< 3 {
			turns[first[3 * t + k]] += v[k] < v[(k + 1) % 3] ? 1 : -1
		}
	}
	gaps := make([]bool, air.parts, context.temp_allocator)
	for f, i in first {
		if turns[f] != 0 {
			gaps[air.part[i / 3]] = true
		}
	}
	leaky := make([dynamic][3]u32, 0, 256, context.temp_allocator)
	for v, t in air.tris {
		if gaps[air.part[t]] && !double_sided[t] {
			append(&leaky, v)
		}
	}
	if len(leaky) == 0 {
		return false
	}
	tree := tree_build(air.points, leaky[:])
	far := make([]Far_Node, len(tree.nodes), context.temp_allocator)
	far_nodes(&tree, far, 0)

	// A block of cells is asked at its middle, and cell by cell only where
	// that is not plain. Across an opening it is a half: a little under that
	// shuts the opening itself.
	BLOCK :: 4
	SHUT :: .48
	Work :: struct {
		air:    ^Collision_Air,
		tree:   ^Surface_Tree,
		far:    []Far_Node,
		shut:   []bool,
		lo, hi: [3]int,
	}
	work := Work {
		air  = air,
		tree = &tree,
		far  = far,
		shut = make([]bool, (air.dim.z + BLOCK - 1) / BLOCK, context.temp_allocator),
	}
	for k in 0 ..< 3 {
		work.lo[k] = max(int((tree.nodes[0].lo[k] - air.lo[k]) / air.cell), 0)
		work.hi[k] = min(int((tree.nodes[0].hi[k] - air.lo[k]) / air.cell), air.dim[k] - 1)
	}
	rig_parallel_for(len(work.shut), workers, &work, proc(data: rawptr, worker, slab: int) {
		w := (^Work)(data)
		air := w.air
		z0, z1 := max(slab * BLOCK, w.lo.z), min(slab * BLOCK + BLOCK - 1, w.hi.z)
		if z0 > z1 {
			return
		}
		for y0 := w.lo.y; y0 <= w.hi.y; y0 += BLOCK {
			for x0 := w.lo.x; x0 <= w.hi.x; x0 += BLOCK {
				y1, x1 := min(y0 + BLOCK - 1, w.hi.y), min(x0 + BLOCK - 1, w.hi.x)
				open := 0
				for z in z0 ..= z1 {
					for y in y0 ..= y1 {
						row := air.dim.x * (y + air.dim.y * z)
						for x in x0 ..= x1 {
							open += .Open in air.marks[row + x] ? 1 : 0
						}
					}
				}
				if open == 0 {
					continue
				}
				middle := (air_centre(air, x0, y0, z0) + air_centre(air, x1, y1, z1)) / 2
				whole := abs(tree_winding(w.tree, w.far, middle))
				if whole < .1 {
					continue
				}
				for z in z0 ..= z1 {
					for y in y0 ..= y1 {
						row := air.dim.x * (y + air.dim.y * z)
						for x in x0 ..= x1 {
							if .Open in air.marks[row + x] && (whole > .9 || abs(tree_winding(w.tree, w.far, air_centre(air, x, y, z))) > SHUT) {
								air.marks[row + x] -= {.Free}
								w.shut[slab] = true
							}
						}
					}
				}
			}
		}
	})
	return slice.contains(work.shut, true)
}

// A tree node seen from far off: its triangles' areas as one small face.
@(private = "file")
Far_Node :: struct {
	centre: [3]f64,
	normal: [3]f64,
	area:   f64,
	radius: f64,
}

@(private = "file")
far_nodes :: proc(t: ^Surface_Tree, out: []Far_Node, node: int) {
	n := t.nodes[node]
	f: Far_Node
	if n.count > 0 {
		for o in t.order[n.first:n.first + n.count] {
			a, b, c := t.points[t.tris[o][0]], t.points[t.tris[o][1]], t.points[t.tris[o][2]]
			normal := hull_cross(b - a, c - a) / 2
			area := hull_length(normal)
			f.normal += normal
			f.area += area
			f.centre += (a + b + c) / 3 * area
		}
	} else {
		for child in n.first ..= n.first + 1 {
			far_nodes(t, out, child)
			f.normal += out[child].normal
			f.area += out[child].area
			f.centre += out[child].centre * out[child].area
		}
	}
	f.centre = f.area > 0 ? f.centre / f.area : (n.lo + n.hi) / 2
	for k in 0 ..< 3 {
		side := max(n.hi[k] - f.centre[k], f.centre[k] - n.lo[k])
		f.radius += side * side
	}
	f.radius = math.sqrt(f.radius)
	out[node] = f
}

// How often the tree's triangles wind round p: 1 within a closed mesh, 0
// outside, half where half of all directions end on a face's back.
@(private = "file")
tree_winding :: proc(t: ^Surface_Tree, far: []Far_Node, p: [3]f64) -> f64 {
	stack: [128]int
	top := 1
	stack[0] = 0
	total: f64
	for top > 0 {
		top -= 1
		n := t.nodes[stack[top]]
		f := far[stack[top]]
		to := f.centre - p
		away := hull_length(to)
		if away > 3 * f.radius && away > 0 {
			total += hull_dot(f.normal, to) / (away * away * away)
			continue
		}
		if n.count == 0 {
			if top + 2 <= len(stack) {
				stack[top], stack[top + 1] = n.first, n.first + 1
				top += 2
			}
			continue
		}
		for o in t.order[n.first:n.first + n.count] {
			a, b, c := t.points[t.tris[o][0]] - p, t.points[t.tris[o][1]] - p, t.points[t.tris[o][2]] - p
			la, lb, lc := hull_length(a), hull_length(b), hull_length(c)
			over := hull_dot(a, hull_cross(b, c))
			under := la * lb * lc + hull_dot(a, b) * lc + hull_dot(b, c) * la + hull_dot(c, a) * lb
			total += 2 * math.atan2(over, under)
		}
	}
	return total / (4 * math.PI)
}

// Marks the cells near the surface that have open air before them: from open
// air on towards the surface, never away from it and never through it.
@(private = "file")
air_approach :: proc(air: ^Collision_Air) {
	stack := make([dynamic]int, 0, 4096, context.temp_allocator)
	layer := air.dim.x * air.dim.y
	steps := [6]int{-1, 1, -air.dim.x, air.dim.x, -layer, layer}
	// The grid's outermost cells are all well away from the surface, so no
	// step from a cell with a near one beside it leaves the grid.
	for m, at in air.marks {
		if .Open not_in m || air.near[at] == max(f32) {
			continue
		}
		append(&stack, at)
		for len(stack) > 0 {
			from := pop(&stack)
			for step in steps {
				to := from + step
				if to < 0 || to >= len(air.marks) {
					continue
				}
				if air.near[to] >= air.near[from] || air.marks[to] & {.Free, .Near} != {} || f64(air.near[to]) > air.within {
					continue
				}
				if f64(air.near[to]) <= air.cell && tree_between(&air.tree, air_middle(air, from), air_middle(air, to)) {
					continue
				}
				air.marks[to] += {.Near}
				append(&stack, to)
			}
		}
	}
}

// The middle of a cell by its place in the grid.
@(private = "file")
air_middle :: proc "contextless" (air: ^Collision_Air, at: int) -> [3]f64 {
	return air_centre(air, at % air.dim.x, at / air.dim.x % air.dim.y, at / (air.dim.x * air.dim.y))
}

// Whether the mesh comes between two points.
@(private = "file")
tree_between :: proc "contextless" (t: ^Surface_Tree, a, b: [3]f64) -> bool {
	EDGE :: 1e-9
	way := b - a
	lo := [3]f64{min(a.x, b.x), min(a.y, b.y), min(a.z, b.z)}
	hi := [3]f64{max(a.x, b.x), max(a.y, b.y), max(a.z, b.z)}
	stack: [128]int
	top := 1
	stack[0] = 0
	nodes: for top > 0 {
		top -= 1
		n := t.nodes[stack[top]]
		for k in 0 ..< 3 {
			if n.lo[k] > hi[k] || n.hi[k] < lo[k] {
				continue nodes
			}
		}
		if n.count == 0 {
			if top + 2 <= len(stack) {
				stack[top], stack[top + 1] = n.first, n.first + 1
				top += 2
			}
			continue
		}
		for o in t.order[n.first:n.first + n.count] {
			p := t.points[t.tris[o][0]]
			u, v := t.points[t.tris[o][1]] - p, t.points[t.tris[o][2]] - p
			across := hull_cross(way, v)
			flat := hull_dot(u, across)
			if flat == 0 {
				continue
			}
			from := a - p
			x := hull_dot(from, across) / flat
			up := hull_cross(from, u)
			y := hull_dot(way, up) / flat
			along := hull_dot(v, up) / flat
			if x >= -EDGE && y >= -EDGE && x + y <= 1 + EDGE && along >= -EDGE && along <= 1 + EDGE {
				return true
			}
		}
	}
	return false
}

// Points all over the surface, closer together than a cell.
@(private = "file")
air_sample :: proc(air: ^Collision_Air) {
	// A scan has more triangles than are needed to tell.
	every := 1 + len(air.tris) / 300_000
	out := make([dynamic]Air_Sample, 0, 2 * len(air.tris) / every + 1)
	for t := 0; t < len(air.tris); t += every {
		v := air.tris[t]
		a, b, c := air.points[v[0]], air.points[v[1]], air.points[v[2]]
		area := hull_length(hull_cross(b - a, c - a)) / 2 * f64(every)
		n := max(int(math.ceil(max(hull_length(b - a), hull_length(c - b), hull_length(a - c)) / air.cell)), 1)
		u, w := (b - a) / f64(n), (c - a) / f64(n)
		for i in 0 ..< n {
			for j in 0 ..< n - i {
				p := a + u * (f64(i) + 1.0 / 3) + w * (f64(j) + 1.0 / 3)
				append(&out, Air_Sample{p, area / f64(n * n)})
				if i + j < n - 1 {
					append(&out, Air_Sample{p + (u + w) / 3, area / f64(n * n)})
				}
			}
		}
	}
	air.samples = out[:]
}

// ---- shapes ------------------------------------------------------------------------------

// A collision shape to measure: a convex one by its faces' planes (the normal
// and how far out it lies), or a mesh, which is hit but holds no room.
Collision_Solid :: struct {
	hull:   Hull,
	planes: [][4]f64,
	lo, hi: [3]f64,
	volume: f64,
	mesh:   bool,
	// A mesh's triangles.
	tree:   Surface_Tree,
}

// The convex shape round points, with at most so many corners (0 for any
// number), leaving out those no more than slack outside it. One thinner than
// thin is made that thick.
collision_solid :: proc(points: [][3]f64, slack: f64 = 0, thin: f64 = 0, most := 0, allocator := context.allocator) -> (s: Collision_Solid) {
	points := points
	if thin > 0 && len(points) > 0 {
		frame := principal_axes(points)
		// The thinnest way first.
		for k := 2; k >= 0; k -= 1 {
			axis := [3]f64{frame[0, k], frame[1, k], frame[2, k]}
			lo, hi := math.F64_MAX, -math.F64_MAX
			for p in points {
				d := hull_dot(p, axis)
				lo, hi = min(lo, d), max(hi, d)
			}
			lack := thin - (hi - lo)
			if lack <= 1e-9 {
				break
			}
			twice := make([][3]f64, 2 * len(points), context.temp_allocator)
			for p, i in points {
				twice[2 * i], twice[2 * i + 1] = p - axis * (lack / 2), p + axis * (lack / 2)
			}
			points = twice
		}
	}
	s.hull = convex_hull(points, most, allocator, slack)
	s.volume = hull_volume(s.hull)
	s.lo, s.hi = hull_bounds(s.hull)
	planes := make([dynamic][4]f64, 0, len(s.hull.triangles), allocator)
	size := hull_length(s.hi - s.lo)
	each: for t in s.hull.triangles {
		a := s.hull.points[t[0]]
		n := hull_normalize(hull_cross(s.hull.points[t[1]] - a, s.hull.points[t[2]] - a))
		out := -math.F64_MAX
		for p in s.hull.points {
			out = max(out, hull_dot(n, p))
		}
		// A sliver's normal points anywhere.
		if out - hull_dot(n, a) > 1e-3 * size || n == {} {
			continue
		}
		for q in planes {
			if hull_dot(q.xyz, n) > 1 - 1e-9 {
				continue each
			}
		}
		append(&planes, [4]f64{n.x, n.y, n.z, out})
	}
	s.planes = planes[:]
	return
}

// A mesh that is hit as it is, each triangle by itself.
collision_mesh :: proc(points: [][3]f64, tris: [][3]u32, allocator := context.allocator) -> (s: Collision_Solid) {
	s.mesh = true
	s.hull = {points, tris}
	context.temp_allocator = allocator
	s.tree = tree_build(points, tris)
	s.lo, s.hi = s.tree.nodes[0].lo, s.tree.nodes[0].hi
	return
}

// How far outside a convex shape's planes p lies, 0 and less within it. Past an
// edge the shape itself is farther off than that.
@(private)
solid_outside :: #force_inline proc "contextless" (s: Collision_Solid, p: [3]f64) -> f64 {
	out := -math.F64_MAX
	for q in s.planes {
		out = max(out, q.x * p.x + q.y * p.y + q.z * p.z - q.w)
	}
	return out
}

// How far p lies from a shape, 0 within it; math.F64_MAX when that is no less
// than reach.
@(private)
solid_distance :: proc(s: ^Collision_Solid, p: [3]f64, reach: f64) -> f64 {
	for k in 0 ..< 3 {
		if p[k] < s.lo[k] - reach || p[k] > s.hi[k] + reach {
			return math.F64_MAX
		}
	}
	if s.mesh {
		near, found := tree_closest_within(&s.tree, p, reach)
		return found ? hull_length(near - p) : math.F64_MAX
	}
	if len(s.planes) == 0 {
		return math.F64_MAX
	}
	out := solid_outside(s^, p)
	if out <= 0 {
		return 0
	}
	if out >= reach {
		return math.F64_MAX
	}
	best := math.F64_MAX
	for t in s.hull.triangles {
		c := closest_on_triangle(p, s.hull.points[t[0]], s.hull.points[t[1]], s.hull.points[t[2]])
		best = min(best, hull_length(c - p))
	}
	return best
}

// How far p lies from a shape, 0 within it.
collision_distance :: proc(s: ^Collision_Solid, p: [3]f64) -> f64 {
	return solid_distance(s, p, math.F64_MAX)
}

// The loose parts of a mesh as an exporter wrote them, as indices into it: what
// hangs together by its edges. Hulls laid side by side share whole edges, so of
// the triangles at an edge the two nearest in the file belong together.
mesh_elements :: proc(positions: [][3]f32, indices: []u32, allocator := context.allocator) -> [][]u32 {
	keys := make([][3]f32, len(positions), context.temp_allocator)
	for p, i in positions {
		// -0 and 0 are one place.
		keys[i] = p + 0
	}
	first := weld_keys(keys, context.temp_allocator)
	count := len(indices) / 3
	root := make([]int, count, context.temp_allocator)
	for &r, i in root {
		r = i
	}
	find :: proc "contextless" (root: []int, i: int) -> int {
		i := i
		for root[i] != i {
			root[i] = root[root[i]]
			i = root[i]
		}
		return i
	}
	at := make(map[[2]u32][dynamic]int, count, context.temp_allocator)
	for t in 0 ..< count {
		for k in 0 ..< 3 {
			edge := [2]u32{first[indices[3 * t + k]], first[indices[3 * t + (k + 1) % 3]]}
			list := at[edge]
			list.allocator = context.temp_allocator
			append(&list, t)
			at[edge] = list
		}
	}
	for t in 0 ..< count {
		for k in 0 ..< 3 {
			nearest := -1
			for other in at[{first[indices[3 * t + (k + 1) % 3]], first[indices[3 * t + k]]}] {
				if other != t && (nearest < 0 || abs(other - t) < abs(nearest - t)) {
					nearest = other
				}
			}
			if nearest >= 0 {
				a, b := find(root, t), find(root, nearest)
				root[max(a, b)] = min(a, b)
			}
		}
	}
	out := make([dynamic][dynamic]u32, context.temp_allocator)
	number := make(map[int]int, 16, context.temp_allocator)
	for t in 0 ..< count {
		r := find(root, t)
		k, known := number[r]
		if !known {
			k = len(out)
			number[r] = k
			append(&out, make([dynamic]u32, allocator))
		}
		append(&out[k], indices[3 * t], indices[3 * t + 1], indices[3 * t + 2])
	}
	elements := make([][]u32, len(out), allocator)
	for list, i in out {
		elements[i] = list[:]
	}
	return elements
}

// The cells of row (y, z) whose middles a convex shape holds, from above to.
@(private = "file")
solid_row :: proc "contextless" (air: ^Collision_Air, s: Collision_Solid, y, z: int) -> (from, to: int) {
	p := air_centre(air, 0, y, z)
	lo, hi := s.lo.x, s.hi.x
	for q in s.planes {
		room := q.w - q.y * p.y - q.z * p.z
		switch {
		case q.x > 1e-9:
			hi = min(hi, room / q.x)
		case q.x < -1e-9:
			lo = max(lo, room / q.x)
		case room < 0:
			return 0, -1
		}
	}
	from = max(int(math.ceil((lo - p.x) / air.cell)), 0)
	to = min(int(math.floor((hi - p.x) / air.cell)), air.dim.x - 1)
	return
}

// The rows a shape can hold cells of.
@(private = "file")
solid_rows :: proc "contextless" (air: ^Collision_Air, s: Collision_Solid, k: int) -> (from, to: int) {
	return max(int((s.lo[k] - air.lo[k]) / air.cell), 0), min(int((s.hi[k] - air.lo[k]) / air.cell), air.dim[k] - 1)
}

// How many cells of open air a convex shape takes in, counted no further than
// past most.
@(private)
air_taken :: proc "contextless" (air: ^Collision_Air, s: Collision_Solid, most := max(int)) -> (count: int) {
	if len(s.planes) == 0 {
		return 0
	}
	x0, x1 := solid_rows(air, s, 0)
	y0, y1 := solid_rows(air, s, 1)
	z0, z1 := solid_rows(air, s, 2)
	for z in z0 ..= z1 {
		for y in y0 ..= y1 {
			row := (air.dim.x + 1) * (y + air.dim.y * z)
			if air.before[row + x1 + 1] == air.before[row + x0] {
				continue
			}
			from, to := solid_row(air, s, y, z)
			if from <= to {
				count += int(air.before[row + to + 1] - air.before[row + from])
				if count > most {
					return
				}
			}
		}
	}
	return
}

// The farthest a point on a shape's faces lies from the surface in air somebody
// reaches, when that is more than least. The face that closes an opening lies on
// open air, not in it: a cell behind a face has to be open too. Where the
// surface is well away the cells alone tell.
@(private)
air_reached :: proc(air: ^Collision_Air, s: ^Collision_Solid, least: f64) -> (reach: f64, at: [3]f64) {
	reach = least
	slack := air.cell * .867
	for t in s.hull.triangles {
		a, b, c := s.hull.points[t[0]], s.hull.points[t[1]], s.hull.points[t[2]]
		n := max(int(math.ceil(max(hull_length(b - a), hull_length(c - b), hull_length(a - c)) / air.cell)), 1)
		u, w := (b - a) / f64(n), (c - a) / f64(n)
		behind := s.mesh ? [3]f64{} : hull_normalize(hull_cross(b - a, c - a)) * air.cell
		for i in 0 ..= n {
			for j in 0 ..= n - i {
				p := a + u * f64(i) + w * f64(j)
				k, inside := air_cell(air, p)
				if !inside {
					// Past the grid there is nothing but open air.
					if d := air_distance(air, p, math.F64_MAX); d > reach {
						reach, at = d, p
					}
					continue
				}
				if air.marks[k] & {.Open, .Near} == {} {
					continue
				}
				if back, held := air_cell(air, p - behind); held && air.marks[back] & {.Open, .Near} == {} {
					continue
				}
				if air.near[k] == max(f32) || f64(air.near[k]) + slack <= reach {
					continue
				}
				if d := air_distance(air, p, math.F64_MAX); d > reach {
					reach, at = d, p
				}
			}
		}
	}
	return
}

// How far p is from the drawn surface, known to be no more than reach.
@(private = "file")
air_distance :: proc(air: ^Collision_Air, p: [3]f64, reach: f64) -> f64 {
	// Any of the surface's points is near enough to begin with.
	bound := min(reach, hull_length(air.points[air.tris[0][0]] - p))
	near, found := tree_closest_within(&air.tree, p, bound * (1 + 1e-9) + 1e-12)
	return found ? hull_length(near - p) : bound
}

// Whether a convex shape takes in open air farther from the surface than the
// tolerance.
@(private)
air_hollow :: proc(air: ^Collision_Air, s: ^Collision_Solid) -> bool {
	if air_taken(air, s^, 0) > 0 {
		return true
	}
	reach, _ := air_reached(air, s, air.within * 1.001)
	return reach > air.within * 1.001
}

// ---- measuring ---------------------------------------------------------------------------

// How far shapes are off a drawn mesh, in its units.
Collision_Measure :: struct {
	// The farthest they reach into open air, and where.
	reach:    f64,
	reach_at: [3]f64,
	// The open air beyond the tolerance they take in.
	air:      f64,
	// The share of the surface farther than the tolerance outside every shape,
	// how far its farthest point is, and where.
	bare:     f64,
	gap:      f64,
	gap_at:   [3]f64,
}

// How far off collision is at its worst, and where: the air it reaches into, or
// the surface it leaves bare when that is more than a detail.
collision_worst :: proc(m: Collision_Measure) -> (off: f64, at: [3]f64) {
	if m.bare > COLLISION_BARE && m.gap > m.reach {
		return m.gap, m.gap_at
	}
	return m.reach, m.reach_at
}

// Whether it is farther off than the tolerance it was measured with.
collision_over :: proc(m: Collision_Measure, within: f64) -> bool {
	return m.reach > within * 1.01 || m.bare > COLLISION_BARE
}

collision_measure :: proc(air: ^Collision_Air, solids: []Collision_Solid) -> (m: Collision_Measure) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	Found :: struct {
		far:   f64,
		at:    [3]f64,
		cells: int,
		// Of the surface.
		bare:  f64,
		area:  f64,
	}
	Work :: struct {
		air:    ^Collision_Air,
		solids: []Collision_Solid,
		found:  []Found,
		heaps:  []virtual.Arena,
	}
	CHUNK :: 2048
	workers := clamp(rig_cpu_count - 2, 1, 32)
	heaps := make([]virtual.Arena, workers, context.temp_allocator)
	for &h in heaps {
		_ = virtual.arena_init_growing(&h)
	}
	defer for &h in heaps {
		virtual.arena_destroy(&h)
	}

	// The cells every layer's shapes hold between them.
	work := Work{air, solids, make([]Found, air.dim.z, context.temp_allocator), heaps}
	rig_parallel_for(air.dim.z, workers, &work, proc(data: rawptr, worker, z: int) {
		w := (^Work)(data)
		air := w.air
		f := &w.found[z]
		context.temp_allocator = virtual.arena_allocator(&w.heaps[worker])
		held := make([]bool, air.dim.x * air.dim.y, context.temp_allocator)
		for s in w.solids {
			z0, z1 := solid_rows(air, s, 2)
			if s.mesh || z < z0 || z > z1 {
				continue
			}
			y0, y1 := solid_rows(air, s, 1)
			for y in y0 ..= y1 {
				from, to := solid_row(air, s, y, z)
				if from <= to {
					slice.fill(held[y * air.dim.x + from:y * air.dim.x + to + 1], true)
				}
			}
		}
		for y in 0 ..< air.dim.y {
			// A cell is no farther off than the one before it and a step.
			bound := math.F64_MAX
			row := air.dim.x * (y + air.dim.y * z)
			for x in 0 ..< air.dim.x {
				bound += air.cell
				if !held[y * air.dim.x + x] || air.marks[row + x] & {.Open, .Near} == {} {
					continue
				}
				if .Open in air.marks[row + x] {
					f.cells += 1
				}
				d := f64(air.near[row + x])
				p := air_centre(air, x, y, z)
				if air.near[row + x] == max(f32) {
					if bound <= f.far {
						continue
					}
					d = air_distance(air, p, bound)
				}
				bound = d
				if d > f.far {
					f.far, f.at = d, p
				}
			}
		}
		free_all(context.temp_allocator)
	})
	cells := 0
	for f in work.found {
		cells += f.cells
		if f.far > m.reach {
			m.reach, m.reach_at = f.far, f.at
		}
	}
	m.air = f64(cells) * air.cell * air.cell * air.cell

	// The shapes' own faces, where a cell's middle is not the farthest point.
	work.found = make([]Found, len(solids), context.temp_allocator)
	for &f in work.found {
		f.far = m.reach
	}
	rig_parallel_for(len(solids), workers, &work, proc(data: rawptr, worker, item: int) {
		w := (^Work)(data)
		f := &w.found[item]
		f.far, f.at = air_reached(w.air, &w.solids[item], f.far)
	})
	for f in work.found {
		if f.far > m.reach {
			m.reach, m.reach_at = f.far, f.at
		}
	}

	chunks := (len(air.samples) + CHUNK - 1) / CHUNK
	work.found = make([]Found, chunks, context.temp_allocator)
	rig_parallel_for(chunks, workers, &work, proc(data: rawptr, worker, item: int) {
		w := (^Work)(data)
		f := &w.found[item]
		for s in w.air.samples[item * CHUNK:min((item + 1) * CHUNK, len(w.air.samples))] {
			f.area += s.area
			off := math.F64_MAX
			for &solid in w.solids {
				off = min(off, solid_distance(&solid, s.p, off))
				if off == 0 {
					break
				}
			}
			if off > w.air.within {
				f.bare += s.area
			}
			if off > f.far {
				f.far, f.at = off, s.p
			}
		}
	})
	area: f64
	for f in work.found {
		area += f.area
		m.bare += f.bare
		if f.far > m.gap {
			m.gap, m.gap_at = f.far, f.at
		}
	}
	m.bare = area > 0 ? m.bare / area : 0
	return
}
