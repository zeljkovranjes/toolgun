// Collision that follows what is drawn. The mesh is taken apart into its loose
// parts, and a part whose convex hull takes in open air (collision_air.odin) is
// cut: where its two halves take in least, or like a cake when no one cut helps
// a ring or a tub. Hulls are then joined again wherever that takes in no open
// air, those that waste least first, and the ones the others already stand for
// are left out. Triangles are cut exactly, so halves meet without a slit. Last
// each hull gets few corners: s&box's model compiler moves the corners of hulls
// with many points, by centimetres from about twenty on.
package domain

import "base:runtime"
import pq "core:container/priority_queue"
import "core:math"
import "core:mem/virtual"
import "core:slice"

// The most corners a hull gets, and the most hulls unless more are asked for.
FOLLOW_CORNERS :: 18
FOLLOW_MAX_HULLS :: 128

// Shares of the tolerance: how thick a sheet or a wire is made at least, what a
// hull may leave bare for the sake of fewer hulls and for fewer corners (both
// together stay within the tolerance), and what is a mere ripple.
@(private = "file")
FOLLOW_THIN :: 0.9
@(private = "file")
FOLLOW_DETAIL :: 0.45
@(private = "file")
FOLLOW_ROUND :: 0.45
@(private = "file")
FOLLOW_RIPPLE :: 0.05

// A part is cut no more often than this, one cut within another.
@(private = "file")
FOLLOW_DEPTH :: 24

@(private = "file")
Follow_Tri :: [3][3]f64

@(private = "file")
Follow_Part :: struct {
	tris:   []Follow_Tri,
	solid:  Collision_Solid,
	hollow: bool,
	depth:  int,
	// What its cuts are judged on: the triangles, a dense mesh's thinned out.
	few:    []Follow_Tri,
	cuts:   []Follow_Cut,
	cakes:  []Follow_Cake,
	taken:  int,
}

@(private = "file")
Follow_Cut :: struct {
	normal: [3]f64,
	at:     f64,
	// Along the part's own edges, not just anywhere.
	edge:   bool,
	score:  f64,
	taken:  int,
}

// Slices about an axis through the part's middle, a and b across it.
@(private = "file")
Follow_Cake :: struct {
	middle: [3]f64,
	a, b:   [3]f64,
	slices: int,
	taken:  int,
}

@(private = "file")
Follow_Heaps :: struct {
	workers: int,
	keep:    []virtual.Arena,
	scratch: []virtual.Arena,
}

@(private = "file")
HALF :: 0.70710678118654752

@(private = "file")
FOLLOW_WAYS := [9][3]f64{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}, {0, HALF, HALF}, {0, HALF, -HALF}, {HALF, 0, HALF}, {HALF, 0, -HALF}, {HALF, HALF, 0}, {HALF, -HALF, 0}}

// The hulls of a drawn mesh, at most max_hulls of at most corners each. kept
// are shapes that stay beside them: what those stand for gets no hull. bound
// says that the most hulls were too few to follow it within the tolerance.
collision_follow :: proc(air: ^Collision_Air, kept: []Collision_Solid, max_hulls, corners: int, allocator := context.allocator) -> (hulls: []Hull, bound: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	heaps := Follow_Heaps {
		workers = clamp(rig_cpu_count - 2, 1, 32),
	}
	arenas := make([]virtual.Arena, 2 * heaps.workers + 1, context.temp_allocator)
	for &a in arenas {
		_ = virtual.arena_init_growing(&a)
	}
	defer for &a in arenas {
		virtual.arena_destroy(&a)
	}
	heaps.keep, heaps.scratch = arenas[:heaps.workers], arenas[heaps.workers:2 * heaps.workers]
	// The caller's own work lies in an arena too: joining goes through far
	// more hulls than it keeps.
	context.allocator = virtual.arena_allocator(&arenas[2 * heaps.workers])
	context.temp_allocator = context.allocator

	solids := follow_cut(air, &heaps)
	solids = follow_needed(air, kept, solids, air.within * FOLLOW_DETAIL / 2, &heaps)
	solids = follow_join(air, solids, &heaps)
	solids = follow_needed(air, kept, solids, air.within * FOLLOW_DETAIL, &heaps)
	fewest := clamp(corners, 8, FOLLOW_CORNERS)
	few := follow_few(air, solids, fewest, true, &heaps)
	for len(few) > max_hulls {
		bound = true
		if len(solids) == 1 {
			few = follow_few(air, solids, fewest, false, &heaps)
			break
		}
		solids = follow_limit(air, solids, max(len(solids) - (len(few) - max_hulls), 1), &heaps)
		few = follow_few(air, solids, fewest, true, &heaps)
	}
	hulls = make([]Hull, len(few), allocator)
	for s, i in few {
		hulls[i] = {slice.clone(s.hull.points, allocator), slice.clone(s.hull.triangles, allocator)}
	}
	return
}

// Runs work over the items, each worker with what it keeps in its own heap and
// its scratch freed after each item.
@(private = "file")
follow_run :: proc(heaps: ^Follow_Heaps, count: int, data: rawptr, work: proc(data: rawptr, item: int)) {
	Run :: struct {
		heaps: ^Follow_Heaps,
		data:  rawptr,
		work:  proc(data: rawptr, item: int),
	}
	run := Run{heaps, data, work}
	rig_parallel_for(count, heaps.workers, &run, proc(data: rawptr, worker, item: int) {
		r := (^Run)(data)
		context.allocator = virtual.arena_allocator(&r.heaps.keep[worker])
		context.temp_allocator = virtual.arena_allocator(&r.heaps.scratch[worker])
		r.work(r.data, item)
		free_all(context.temp_allocator)
	})
}

@(private = "file")
follow_solid :: proc(air: ^Collision_Air, points: [][3]f64, allocator := context.allocator) -> Collision_Solid {
	return collision_solid(points, air.within * FOLLOW_RIPPLE, air.within * FOLLOW_THIN, 0, allocator)
}

// ---- cutting -----------------------------------------------------------------------------

@(private = "file")
Follow_Round :: struct {
	air:   ^Collision_Air,
	parts: []Follow_Part,
	// One part's cut or cake each.
	jobs:  [][2]int,
	halves: [][]Follow_Part,
}

// The mesh's loose parts, cut until none takes in open air.
@(private = "file")
follow_cut :: proc(air: ^Collision_Air, heaps: ^Follow_Heaps) -> []Collision_Solid {
	sizes := make([]int, air.parts)
	for p in air.part {
		sizes[p] += 1
	}
	pending := make([]Follow_Part, air.parts)
	for &p, i in pending {
		p.tris = make([]Follow_Tri, sizes[i])
		sizes[i] = 0
	}
	for v, t in air.tris {
		p := air.part[t]
		pending[p].tris[sizes[p]] = {air.points[v[0]], air.points[v[1]], air.points[v[2]]}
		sizes[p] += 1
	}
	done := make([dynamic]Collision_Solid, 0, 2 * len(pending))
	for len(pending) > 0 {
		round := Follow_Round {
			air    = air,
			parts  = pending,
			halves = make([][]Follow_Part, len(pending)),
		}
		follow_run(heaps, len(pending), &round, proc(data: rawptr, item: int) {
			r := (^Follow_Round)(data)
			p := &r.parts[item]
			p.solid = follow_solid(r.air, follow_points(p.tris, context.temp_allocator))
			p.hollow = p.depth < FOLLOW_DEPTH && air_hollow(r.air, &p.solid)
			if p.hollow {
				p.taken = air_taken(r.air, p.solid)
				p.few = follow_thinned(r.air, p.tris, p.solid)
				p.cuts = follow_cuts(r.air, p^)
			}
		})
		// Every cut of every part side by side, however few parts there are.
		jobs := make([dynamic][2]int, 0, 256)
		for p, i in pending {
			for _, k in p.cuts {
				append(&jobs, [2]int{i, k})
			}
		}
		round.jobs = jobs[:]
		follow_run(heaps, len(jobs), &round, follow_try_cut)
		clear(&jobs)
		for &p, i in pending {
			if !p.hollow {
				continue
			}
			least := max(int)
			for c in p.cuts {
				least = min(least, c.taken)
			}
			// Round a ring one cut lets hardly any of the air out.
			if p.taken > 0 && least > p.taken * 3 / 4 {
				p.cakes = follow_cakes(p)
				for _, k in p.cakes {
					append(&jobs, [2]int{i, k})
				}
			}
		}
		round.jobs = jobs[:]
		follow_run(heaps, len(jobs), &round, follow_try_cake)
		follow_run(heaps, len(pending), &round, follow_halve)
		next := make([dynamic]Follow_Part, 0, 2 * len(pending))
		for p, i in pending {
			if len(round.halves[i]) > 0 {
				append(&next, ..round.halves[i])
			} else if len(p.solid.planes) > 0 {
				append(&done, p.solid)
			}
		}
		pending = next[:]
	}
	return done[:]
}

@(private = "file")
follow_points :: proc(tris: []Follow_Tri, allocator := context.allocator) -> [][3]f64 {
	out := make([][3]f64, 3 * len(tris), allocator)
	for t, i in tris {
		out[3 * i], out[3 * i + 1], out[3 * i + 2] = t[0], t[1], t[2]
	}
	return out
}

// Triangles enough to judge cuts on: of those smaller than a grid's cells, one
// for each cell.
@(private = "file")
follow_thinned :: proc(air: ^Collision_Air, tris: []Follow_Tri, s: Collision_Solid) -> []Follow_Tri {
	ENOUGH :: 1000
	if len(tris) <= ENOUGH {
		return tris
	}
	size := s.hi - s.lo
	step := max(air.cell, max(size.x, size.y, size.z) / 24)
	out := make([dynamic]Follow_Tri, 0, ENOUGH)
	taken := make(map[[3]i32]bool, ENOUGH, context.temp_allocator)
	for t in tris {
		if max(hull_length(t[1] - t[0]), hull_length(t[2] - t[1]), hull_length(t[0] - t[2])) < step {
			c := ((t[0] + t[1] + t[2]) / 3 - s.lo) / step
			key := [3]i32{i32(c.x), i32(c.y), i32(c.z)}
			if taken[key] {
				continue
			}
			taken[key] = true
		}
		append(&out, t)
	}
	return out[:]
}

// Where a part may be cut: evenly across it, and along its own edges, where
// many corners lie in one plane.
@(private = "file")
follow_cuts :: proc(air: ^Collision_Air, p: Follow_Part) -> []Follow_Cut {
	EVEN :: 7
	EDGES :: 6
	out := make([dynamic]Follow_Cut, 0, 128)
	points := follow_points(p.few, context.temp_allocator)
	along := make([]f64, len(points), context.temp_allocator)
	frame := principal_axes(points)
	least := air.within / 4
	Cluster :: struct {
		at:    f64,
		count: int,
	}
	clusters := make([dynamic]Cluster, 0, 64, context.temp_allocator)
	for way in 0 ..< len(FOLLOW_WAYS) + 3 {
		n: [3]f64
		if way < len(FOLLOW_WAYS) {
			n = FOLLOW_WAYS[way]
		} else {
			k := way - len(FOLLOW_WAYS)
			n = {frame[0, k], frame[1, k], frame[2, k]}
			// The model's own axes have been.
			if max(abs(n.x), abs(n.y), abs(n.z)) > .9999 {
				continue
			}
		}
		for q, i in points {
			along[i] = hull_dot(q, n)
		}
		slice.sort(along)
		lo, hi := along[0], along[len(along) - 1]
		if hi - lo < 2 * least {
			continue
		}
		for i in 1 ..= EVEN {
			append(&out, Follow_Cut{normal = n, at = lo + (hi - lo) * f64(i) / (EVEN + 1)})
		}
		clear(&clusters)
		for i := 0; i < len(along); {
			j := i
			for j < len(along) && along[j] - along[i] < follow_snap(air) {
				j += 1
			}
			if at := (along[i] + along[j - 1]) / 2; at > lo + least && at < hi - least {
				append(&clusters, Cluster{at, j - i})
			}
			i = j
		}
		slice.stable_sort_by(clusters[:], proc(a, b: Cluster) -> bool {return a.count > b.count})
		for c in clusters[:min(len(clusters), EDGES)] {
			append(&out, Follow_Cut{normal = n, at = c.at, edge = true})
		}
	}
	return out[:]
}

// A corner nearer to a cut than this lies on it.
@(private = "file")
follow_snap :: proc "contextless" (air: ^Collision_Air) -> f64 {
	return air.within * .02
}

// The cells of open air the hulls of both halves take in.
@(private = "file")
follow_try_cut :: proc(data: rawptr, item: int) {
	r := (^Follow_Round)(data)
	p := &r.parts[r.jobs[item][0]]
	c := &p.cuts[r.jobs[item][1]]
	low := make([dynamic]Follow_Tri, 0, len(p.few) + 64, context.temp_allocator)
	high := make([dynamic]Follow_Tri, 0, len(p.few) + 64, context.temp_allocator)
	follow_split(p.few, c.normal, c.at, follow_snap(r.air), &low, &high)
	if len(low) == 0 || len(high) == 0 {
		c.score, c.taken = math.F64_MAX, max(int)
		return
	}
	volume, lowest, highest := 0.0, math.F64_MAX, -math.F64_MAX
	hollow := 0
	for half in ([2][]Follow_Tri{low[:], high[:]}) {
		s := follow_rough(half)
		taken := air_taken(r.air, s)
		c.taken += taken
		hollow += taken > 0 ? 1 : 0
		volume += s.volume
		for t in half {
			for q in t {
				d := hull_dot(q, c.normal)
				lowest, highest = min(lowest, d), max(highest, d)
			}
		}
	}
	// Of cuts about as good, the one that leaves a half done with and runs along
	// an edge (a tub's floor comes off whole before its wall is sliced), then
	// the one with the tighter hulls, nearer the middle.
	uneven := abs(2 * (c.at - lowest) / max(highest - lowest, 1e-12) - 1)
	ties := .06 * f64(hollow) + (c.edge ? 0 : .08) + .02 * uneven + .04 * volume / max(p.solid.volume, 1e-12)
	c.score = f64(c.taken) + f64(max(p.taken, 1)) * ties
}

// A hull good enough to compare cuts by.
@(private = "file")
follow_rough :: proc(tris: []Follow_Tri) -> Collision_Solid {
	return collision_solid(follow_points(tris, context.temp_allocator), 0, 0, 32, context.temp_allocator)
}

// Slices of a cake about each axis, the model's and the part's own.
@(private = "file")
follow_cakes :: proc(p: Follow_Part) -> []Follow_Cake {
	out := make([dynamic]Follow_Cake, 0, 36)
	frames := [2]matrix[3, 3]f64{1, principal_axes(follow_points(p.few))}
	for frame in frames {
		for k in 0 ..< 3 {
			axis := [3]f64{frame[0, k], frame[1, k], frame[2, k]}
			a := [3]f64{frame[0, (k + 1) % 3], frame[1, (k + 1) % 3], frame[2, (k + 1) % 3]}
			cake := Follow_Cake {
				a = a,
				b = hull_cross(axis, a),
			}
			for side in ([2][3]f64{cake.a, cake.b}) {
				lo, hi := math.F64_MAX, -math.F64_MAX
				for t in p.few {
					for q in t {
						d := hull_dot(q, side)
						lo, hi = min(lo, d), max(hi, d)
					}
				}
				cake.middle += side * ((lo + hi) / 2)
			}
			for slices in ([5]int{6, 8, 12, 16, 24}) {
				cake.slices = slices
				append(&out, cake)
			}
		}
	}
	return out[:]
}

@(private = "file")
follow_slices :: proc(tris: []Follow_Tri, c: Follow_Cake, snap: f64, allocator := context.allocator) -> [][]Follow_Tri {
	parts := make([dynamic][]Follow_Tri, 0, c.slices, context.temp_allocator)
	append(&parts, tris)
	for i in 0 ..< c.slices / 2 {
		turn := math.PI * f64(i) / f64(c.slices / 2)
		n := c.a * math.cos(turn) + c.b * math.sin(turn)
		next := make([dynamic][]Follow_Tri, 0, c.slices, context.temp_allocator)
		for part in parts {
			low := make([dynamic]Follow_Tri, 0, len(part) + 16, allocator)
			high := make([dynamic]Follow_Tri, 0, len(part) + 16, allocator)
			follow_split(part, n, hull_dot(c.middle, n), snap, &low, &high)
			if len(low) > 0 {
				append(&next, low[:])
			}
			if len(high) > 0 {
				append(&next, high[:])
			}
		}
		parts = next
	}
	return slice.clone(parts[:], allocator)
}

@(private = "file")
follow_try_cake :: proc(data: rawptr, item: int) {
	r := (^Follow_Round)(data)
	p := &r.parts[r.jobs[item][0]]
	c := &p.cakes[r.jobs[item][1]]
	for part in follow_slices(p.few, c^, follow_snap(r.air), context.temp_allocator) {
		c.taken += air_taken(r.air, follow_rough(part))
	}
}

// Cuts a hollow part where that does best: as the cake of fewest slices that
// lets all the air out, or nearly all, else in two.
@(private = "file")
follow_halve :: proc(data: rawptr, item: int) {
	r := (^Follow_Round)(data)
	p := &r.parts[item]
	if !p.hollow {
		return
	}
	out := make([dynamic]Follow_Part, 0, 2)
	cake := -1
	for most in ([2]int{0, p.taken / 20}) {
		for c, k in p.cakes {
			if c.taken <= most && (cake < 0 || c.slices < p.cakes[cake].slices || c.slices == p.cakes[cake].slices && c.taken < p.cakes[cake].taken) {
				cake = k
			}
		}
		if cake >= 0 {
			break
		}
	}
	if cake >= 0 {
		for part in follow_slices(p.tris, p.cakes[cake], follow_snap(r.air)) {
			append(&out, Follow_Part{tris = part, depth = p.depth + 1})
		}
		r.halves[item] = out[:]
		return
	}
	best := -1
	for c, k in p.cuts {
		if c.score < math.F64_MAX && (best < 0 || c.score < p.cuts[best].score) {
			best = k
		}
	}
	if best < 0 {
		return
	}
	low := make([dynamic]Follow_Tri, 0, len(p.tris) + 64)
	high := make([dynamic]Follow_Tri, 0, len(p.tris) + 64)
	follow_split(p.tris, p.cuts[best].normal, p.cuts[best].at, follow_snap(r.air), &low, &high)
	if len(low) == 0 || len(high) == 0 {
		return
	}
	append(&out, Follow_Part{tris = low[:], depth = p.depth + 1}, Follow_Part{tris = high[:], depth = p.depth + 1})
	r.halves[item] = out[:]
}

// The triangles on both sides of a plane, those across it cut. One that lies in
// the plane goes to the side its solid is on: a table top's underside is the
// top's, not the legs'.
@(private = "file")
follow_split :: proc(tris: []Follow_Tri, n: [3]f64, at, snap: f64, low, high: ^[dynamic]Follow_Tri) {
	for t in tris {
		side: [3]f64
		below, above := false, false
		for q, k in t {
			d := hull_dot(q, n) - at
			side[k] = abs(d) <= snap ? 0 : d
			below ||= side[k] < 0
			above ||= side[k] > 0
		}
		switch {
		case !above && !below:
			append(hull_dot(hull_cross(t[1] - t[0], t[2] - t[0]), n) > 0 ? low : high, t)
			continue
		case !above:
			append(low, t)
			continue
		case !below:
			append(high, t)
			continue
		}
		lower, upper: [4][3]f64
		lows, highs := 0, 0
		for k in 0 ..< 3 {
			j := (k + 1) % 3
			if side[k] <= 0 {
				lower[lows] = t[k]
				lows += 1
			}
			if side[k] >= 0 {
				upper[highs] = t[k]
				highs += 1
			}
			if side[k] * side[j] < 0 {
				q := t[k] + (t[j] - t[k]) * (side[k] / (side[k] - side[j]))
				lower[lows], upper[highs] = q, q
				lows += 1
				highs += 1
			}
		}
		for k in 2 ..< lows {
			append(low, Follow_Tri{lower[0], lower[k - 1], lower[k]})
		}
		for k in 2 ..< highs {
			append(high, Follow_Tri{upper[0], upper[k - 1], upper[k]})
		}
	}
}

// ---- joining -----------------------------------------------------------------------------

@(private = "file")
Follow_Pair :: struct {
	a, b: int,
	cost: f64,
}

@(private = "file")
Follow_Joining :: struct {
	air:    ^Collision_Air,
	solids: []Collision_Solid,
	pairs:  []Follow_Pair,
	// Any air may be taken in, the least first.
	limit:  bool,
}

@(private = "file")
pair_less :: proc(a, b: Follow_Pair) -> bool {
	if a.cost != b.cost {
		return a.cost < b.cost
	}
	return a.a != b.a ? a.a < b.a : a.b < b.b
}

@(private = "file")
follow_joint :: proc(air: ^Collision_Air, a, b: Collision_Solid, allocator := context.allocator) -> Collision_Solid {
	points := make([][3]f64, len(a.hull.points) + len(b.hull.points), context.temp_allocator)
	copy(points, a.hull.points)
	copy(points[len(a.hull.points):], b.hull.points)
	return collision_solid(points, air.within * FOLLOW_RIPPLE / 4, 0, 0, allocator)
}

// What joining each pair costs, math.F64_MAX where it may not be.
@(private = "file")
follow_costs :: proc(j: ^Follow_Joining, heaps: ^Follow_Heaps) {
	follow_run(heaps, len(j.pairs), j, proc(data: rawptr, item: int) {
		j := (^Follow_Joining)(data)
		p := &j.pairs[item]
		a, b := j.solids[p.a], j.solids[p.b]
		one := follow_joint(j.air, a, b, context.temp_allocator)
		waste := one.volume - a.volume - b.volume
		cell := j.air.cell * j.air.cell * j.air.cell
		switch {
		case j.limit:
			p.cost = f64(air_taken(j.air, one)) * cell + .01 * max(waste, 0)
		case air_hollow(j.air, &one):
			p.cost = math.F64_MAX
		case:
			p.cost = waste
		}
	})
}

@(private = "file")
follow_near :: proc "contextless" (a, b: Collision_Solid, gap: f64) -> bool {
	for k in 0 ..< 3 {
		if a.lo[k] - gap > b.hi[k] || b.lo[k] - gap > a.hi[k] {
			return false
		}
	}
	return true
}

// Joins two hulls wherever that takes in no open air, those that waste least
// first.
@(private = "file")
follow_join :: proc(air: ^Collision_Air, from: []Collision_Solid, heaps: ^Follow_Heaps) -> []Collision_Solid {
	solids := make([dynamic]Collision_Solid, 0, 2 * len(from))
	append(&solids, ..from)
	alive := make([]bool, 2 * len(from) + 1)
	// Farther apart than this there is open air between them.
	gap := 2 * air.within + air.cell
	pairs := make([dynamic]Follow_Pair, 0, 4 * len(from))
	for i in 0 ..< len(from) {
		alive[i] = true
		for k in 0 ..< i {
			if follow_near(from[i], from[k], gap) {
				append(&pairs, Follow_Pair{a = i, b = k})
			}
		}
	}
	queue: pq.Priority_Queue(Follow_Pair)
	pq.init(&queue, pair_less, pq.default_swap_proc(Follow_Pair), max(len(pairs), 16))
	joining := Follow_Joining{air = air}
	offer :: proc(j: ^Follow_Joining, solids: []Collision_Solid, pairs: []Follow_Pair, queue: ^pq.Priority_Queue(Follow_Pair), heaps: ^Follow_Heaps) {
		j.solids, j.pairs = solids, pairs
		follow_costs(j, heaps)
		for p in pairs {
			if p.cost < math.F64_MAX {
				pq.push(queue, p)
			}
		}
	}
	offer(&joining, solids[:], pairs[:], &queue, heaps)
	for pq.len(queue) > 0 {
		p := pq.pop(&queue)
		if !alive[p.a] || !alive[p.b] {
			continue
		}
		id := len(solids)
		append(&solids, follow_joint(air, solids[p.a], solids[p.b]))
		alive[p.a], alive[p.b], alive[id] = false, false, true
		clear(&pairs)
		for k in 0 ..< id {
			if alive[k] && follow_near(solids[id], solids[k], gap) {
				append(&pairs, Follow_Pair{a = id, b = k})
			}
		}
		offer(&joining, solids[:], pairs[:], &queue, heaps)
	}
	return follow_alive(solids[:], alive)
}

@(private = "file")
follow_alive :: proc(solids: []Collision_Solid, alive: []bool) -> []Collision_Solid {
	out := make([dynamic]Collision_Solid, 0, len(solids))
	for s, i in solids {
		if alive[i] {
			append(&out, s)
		}
	}
	return out[:]
}

// Joins on down to `most` hulls, those that take in the least open air first.
// Each is offered to its nearest neighbours alone.
@(private = "file")
follow_limit :: proc(air: ^Collision_Air, from: []Collision_Solid, most: int, heaps: ^Follow_Heaps) -> []Collision_Solid {
	NEIGHBOURS :: 12
	solids := make([dynamic]Collision_Solid, 0, 2 * len(from))
	append(&solids, ..from)
	alive := make([]bool, 2 * len(from) + 1)
	slice.fill(alive[:len(from)], true)
	live := len(from)
	Near :: struct {
		id:   int,
		away: f64,
	}
	near := make([dynamic]Near, 0, len(from))
	pairs := make([dynamic]Follow_Pair, 0, NEIGHBOURS * len(from))
	offers :: proc(solids: []Collision_Solid, alive: []bool, id: int, near: ^[dynamic]Near, pairs: ^[dynamic]Follow_Pair) {
		clear(near)
		for s, k in solids {
			if k == id || !alive[k] {
				continue
			}
			away: f64
			for c in 0 ..< 3 {
				between := max(s.lo[c] - solids[id].hi[c], solids[id].lo[c] - s.hi[c], 0)
				off := (s.lo[c] + s.hi[c] - solids[id].lo[c] - solids[id].hi[c]) / 2
				away += between * between + .01 * off * off
			}
			append(near, Near{k, away})
		}
		slice.stable_sort_by(near[:], proc(a, b: Near) -> bool {return a.away < b.away})
		for n in near[:min(len(near), NEIGHBOURS)] {
			append(pairs, Follow_Pair{a = max(id, n.id), b = min(id, n.id)})
		}
	}
	joining := Follow_Joining {
		air   = air,
		limit = true,
	}
	for live > most {
		clear(&pairs)
		for i in 0 ..< len(solids) {
			if alive[i] {
				offers(solids[:], alive, i, &near, &pairs)
			}
		}
		queue: pq.Priority_Queue(Follow_Pair)
		pq.init(&queue, pair_less, pq.default_swap_proc(Follow_Pair), len(pairs) + 16)
		joining.solids, joining.pairs = solids[:], pairs[:]
		follow_costs(&joining, heaps)
		for p in pairs {
			pq.push(&queue, p)
		}
		for live > most && pq.len(queue) > 0 {
			p := pq.pop(&queue)
			if !alive[p.a] || !alive[p.b] {
				continue
			}
			id := len(solids)
			append(&solids, follow_joint(air, solids[p.a], solids[p.b]))
			alive[p.a], alive[p.b], alive[id] = false, false, true
			live -= 1
			clear(&pairs)
			offers(solids[:], alive, id, &near, &pairs)
			joining.solids, joining.pairs = solids[:], pairs[:]
			follow_costs(&joining, heaps)
			for q in pairs {
				pq.push(&queue, q)
			}
		}
	}
	return follow_alive(solids[:], alive)
}

// ---- leaving out -------------------------------------------------------------------------

// Without the hulls the others stand for, smallest first: every bit of the
// surface a hull holds lies within detail of another, or of a kept shape.
@(private = "file")
follow_needed :: proc(air: ^Collision_Air, kept, solids: []Collision_Solid, detail: f64, heaps: ^Follow_Heaps) -> []Collision_Solid {
	Work :: struct {
		air:    ^Collision_Air,
		solids: []Collision_Solid,
		holds:  [][]u32,
		detail: f64,
	}
	all := make([]Collision_Solid, len(solids) + len(kept))
	copy(all, solids)
	copy(all[len(solids):], kept)
	work := Work{air, all, make([][]u32, len(all)), detail}
	follow_run(heaps, len(all), &work, proc(data: rawptr, item: int) {
		w := (^Work)(data)
		out := make([dynamic]u32, 0, 64)
		for s, i in w.air.samples {
			if solid_distance(&w.solids[item], s.p, w.detail) < w.detail {
				append(&out, u32(i))
			}
		}
		w.holds[item] = out[:]
	})
	held := make([]u32, len(air.samples))
	for holds in work.holds {
		for i in holds {
			held[i] += 1
		}
	}
	Order :: struct {
		id:     int,
		volume: f64,
	}
	order := make([]Order, len(solids))
	for s, i in solids {
		order[i] = {i, s.volume}
	}
	slice.stable_sort_by(order, proc(a, b: Order) -> bool {return a.volume < b.volume})
	needed := make([]bool, len(solids))
	check: for o in order {
		for i in work.holds[o.id] {
			if held[i] == 1 {
				needed[o.id] = true
				continue check
			}
		}
		for i in work.holds[o.id] {
			held[i] -= 1
		}
	}
	return follow_alive(solids, needed)
}

// ---- few corners -------------------------------------------------------------------------

// Each hull with few corners; one that is round comes in halves where a single
// one would leave too much of it bare, unless split is false.
@(private = "file")
follow_few :: proc(air: ^Collision_Air, solids: []Collision_Solid, corners: int, split: bool, heaps: ^Follow_Heaps) -> []Collision_Solid {
	Work :: struct {
		air:     ^Collision_Air,
		solids:  []Collision_Solid,
		out:     [][]Collision_Solid,
		corners: int,
		split:   bool,
	}
	work := Work{air, solids, make([][]Collision_Solid, len(solids)), corners, split}
	follow_run(heaps, len(solids), &work, proc(data: rawptr, item: int) {
		w := (^Work)(data)
		out := make([dynamic]Collision_Solid, 0, 2)
		follow_simple(w.air, w.solids[item], w.corners, w.split ? 0 : max(int), &out)
		w.out[item] = out[:]
	})
	out := make([dynamic]Collision_Solid, 0, len(solids))
	for list in work.out {
		append(&out, ..list)
	}
	return out[:]
}

@(private = "file")
follow_simple :: proc(air: ^Collision_Air, s: Collision_Solid, corners, depth: int, out: ^[dynamic]Collision_Solid) {
	DEPTH :: 3
	few, off := follow_reduced(air, s, corners)
	if off <= air.within * FOLLOW_ROUND || depth > DEPTH {
		append(out, few)
		return
	}
	// Halved where the worse half comes out best.
	best := math.F64_MAX
	halves: [2]Collision_Solid
	for n in FOLLOW_WAYS {
		lo, hi := math.F64_MAX, -math.F64_MAX
		for q in s.hull.points {
			d := hull_dot(q, n)
			lo, hi = min(lo, d), max(hi, d)
		}
		if hi - lo < 2 * air.within {
			continue
		}
		at := (lo + hi) / 2
		sides: [2][dynamic][3]f64
		for &side in sides {
			side = make([dynamic][3]f64, 0, 2 * len(s.hull.points), context.temp_allocator)
		}
		for q in s.hull.points {
			append(&sides[hull_dot(q, n) <= at ? 0 : 1], q)
		}
		for t in s.hull.triangles {
			for k in 0 ..< 3 {
				// Each edge is two triangles', one way and the other.
				a, b := s.hull.points[t[k]], s.hull.points[t[(k + 1) % 3]]
				da, db := hull_dot(a, n) - at, hull_dot(b, n) - at
				if da <= 0 && db > 0 {
					q := a + (b - a) * (da / (da - db))
					append(&sides[0], q)
					append(&sides[1], q)
				}
			}
		}
		made: [2]Collision_Solid
		worst, count := 0.0, 0
		for &side, k in sides {
			made[k] = collision_solid(side[:], allocator = context.temp_allocator)
			if len(made[k].planes) == 0 {
				worst = math.F64_MAX
				break
			}
			_, half_off := follow_reduced(air, made[k], corners)
			worst = max(worst, half_off)
			count += len(made[k].hull.points)
		}
		if score := worst + .001 * air.within * f64(count); score < best {
			best, halves = score, made
		}
	}
	if best == math.F64_MAX {
		append(out, few)
		return
	}
	for half in halves {
		follow_simple(air, half, corners, depth + 1, out)
	}
}

// The hull with at most so many corners, always taking the one farthest out of
// those taken, and how far the farthest left out lies outside it.
@(private = "file")
follow_reduced :: proc(air: ^Collision_Air, s: Collision_Solid, corners: int) -> (few: Collision_Solid, off: f64) {
	points := s.hull.points
	if len(points) <= corners {
		return collision_solid(points), 0
	}
	taken := make([dynamic][3]f64, 0, corners, context.temp_allocator)
	used := make([]bool, len(points), context.temp_allocator)
	for k in 0 ..< 3 {
		ends: [2]int
		for p, i in points {
			if p[k] < points[ends[0]][k] {
				ends[0] = i
			}
			if p[k] > points[ends[1]][k] {
				ends[1] = i
			}
		}
		for i in ends {
			if !used[i] {
				used[i] = true
				append(&taken, points[i])
			}
		}
	}
	for {
		few = collision_solid(taken[:], allocator = context.temp_allocator)
		far := -1
		off = 0
		for p, i in points {
			if used[i] {
				continue
			}
			// Corners in one plane make no hull yet: the one farthest from
			// those taken is next.
			d := math.F64_MAX
			if len(few.planes) > 0 {
				d = solid_outside(few, p)
			} else {
				for q in taken {
					d = min(d, hull_length(p - q))
				}
			}
			if d > off {
				far, off = i, d
			}
		}
		if len(taken) >= corners || far < 0 || len(few.planes) > 0 && off < air.within * FOLLOW_RIPPLE {
			break
		}
		used[far] = true
		append(&taken, points[far])
	}
	if len(few.planes) == 0 {
		return collision_solid(points, most = corners), off
	}
	return collision_solid(taken[:]), off
}
