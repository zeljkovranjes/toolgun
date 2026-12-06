// A sparse Cholesky factorization (Rig_Cholesky) of a symmetric positive
// definite matrix on a mesh graph: the diagonal minus positive conductances
// between neighbours, as the heat solve's screened Laplacian is. Nested
// dissection on the nodes' positions orders it, the elimination tree gives
// each row's pattern, and the factor is built row by row (up-looking),
// independent subtrees of the dissection in parallel. Factored once, every
// right-hand side costs two triangular solves.
package domain

import "base:runtime"
import "core:math"
import "core:slice"

Rig_Cholesky :: struct {
	// Factor position -> node.
	order:   []i32,
	// Column k of L: rows[offsets[k]:offsets[k + 1]], the diagonal first,
	// then increasing rows.
	offsets: []int,
	rows:    []i32,
	values:  []f64,
	// Kept for rig_cholesky_refactor (made with keep_plan): node -> factor
	// position, the elimination tree and the dissection's tasks.
	position: []i32,
	parent:   []i32,
	tasks:    []Factor_Task,
}

// The columns solved together: their vectors interleaved per node.
RIG_CHOLESKY_LANES :: 8

Rig_Cholesky_Lanes :: [RIG_CHOLESKY_LANES]f64

// Factors diagonal - conductances (CSR offsets/nodes/weights over the
// nodes, both directions stored). ok false when the matrix is not positive
// definite or the work was cancelled.
rig_cholesky_make :: proc(points: [][3]f32, offsets, nodes: []i32, weights, diagonal: []f64, workers: int, allocator := context.allocator, keep_plan := false) -> (c: Rig_Cholesky, ok: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	n := len(points)
	f := Factor_State {
		points   = points,
		offsets  = offsets,
		nodes    = nodes,
		weights  = weights,
		diagonal = diagonal,
		side     = make([]u8, n, context.temp_allocator),
		ids      = make([]i32, n, context.temp_allocator),
		spare    = make([]i32, n, context.temp_allocator),
		order    = make([]i32, n, allocator),
	}
	for &id, i in f.ids {
		id = i32(i)
	}
	// The top of the dissection serially, its subtrees as parallel tasks.
	depth := 0
	if n >= 4096 {
		for (1 << uint(depth)) < 4 * workers {
			depth += 1
		}
	}
	tasks := make([dynamic]Factor_Task, 0, 2 << uint(depth), context.temp_allocator)
	dissect(&f, f.ids, 0, depth, depth, &tasks)
	// Deepest first: a level's tasks only need the levels below done.
	slice.stable_sort_by(tasks[:], proc(a, b: Factor_Task) -> bool {return a.level > b.level})
	f.tasks = tasks[:]
	rig_parallel_for(len(f.tasks), workers, &f, proc(data: rawptr, worker, item: int) {
		f := (^Factor_State)(data)
		task := f.tasks[item]
		if task.split {
			dissect(f, f.ids[task.first:task.last], task.first, -1, -1, nil)
		}
	})
	if rig_cancelled() {
		return {}, false
	}
	// The elimination tree of the permuted matrix.
	f.position = make([]i32, n, context.temp_allocator)
	for node, k in f.order {
		f.position[node] = i32(k)
	}
	f.parent = make([]i32, n, context.temp_allocator)
	ancestor := make([]i32, n, context.temp_allocator)
	for k in 0 ..< n {
		f.parent[k] = -1
		ancestor[k] = -1
		node := f.order[k]
		for e in offsets[node] ..< offsets[node + 1] {
			i := f.position[nodes[e]]
			for i != -1 && int(i) < k {
				next := ancestor[i]
				ancestor[i] = i32(k)
				if next == -1 {
					f.parent[i] = i32(k)
				}
				i = next
			}
		}
	}
	// Column counts, then the factor, row by row: the rows of a task touch
	// only the columns of its subtree.
	f.flag = make([]i32, n, context.temp_allocator)
	f.stack = make([]i32, n, context.temp_allocator)
	f.next = make([]int, n + 1, context.temp_allocator)
	for &x in f.flag {
		x = -1
	}
	f.counting = true
	factor_all(&f, workers)
	c.offsets = make([]int, n + 1, allocator)
	total := 0
	for k in 0 ..< n {
		c.offsets[k] = total
		total += f.next[k]
	}
	c.offsets[n] = total
	c.order = f.order
	c.rows = make([]i32, total, allocator)
	c.values = make([]f64, total, allocator)
	f.factor = &c
	f.x = make([]f64, n, context.temp_allocator)
	for &x in f.flag {
		x = -1
	}
	for k in 0 ..< n {
		f.next[k] = c.offsets[k] + 1
	}
	f.counting = false
	factor_all(&f, workers)
	if f.failed || rig_cancelled() {
		rig_cholesky_destroy(&c, allocator)
		return {}, false
	}
	if keep_plan {
		c.position = slice.clone(f.position, allocator)
		c.parent = slice.clone(f.parent, allocator)
		c.tasks = slice.clone(f.tasks, allocator)
	}
	return c, true
}

// Factors a matrix with the same pattern again (new weights and diagonal),
// reusing the ordering and the factor's structure of c, which
// rig_cholesky_make made with keep_plan: only the numbers are computed.
rig_cholesky_refactor :: proc(c: ^Rig_Cholesky, offsets, nodes: []i32, weights, diagonal: []f64, workers: int) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	n := len(c.order)
	f := Factor_State {
		offsets  = offsets,
		nodes    = nodes,
		weights  = weights,
		diagonal = diagonal,
		order    = c.order,
		tasks    = c.tasks,
		position = c.position,
		parent   = c.parent,
		flag     = make([]i32, n, context.temp_allocator),
		stack    = make([]i32, n, context.temp_allocator),
		next     = make([]int, n + 1, context.temp_allocator),
		x        = make([]f64, n, context.temp_allocator),
		factor   = c,
	}
	slice.fill(f.flag, -1)
	for k in 0 ..< n {
		f.next[k] = c.offsets[k] + 1
	}
	factor_all(&f, workers)
	return !f.failed && !rig_cancelled()
}

rig_cholesky_destroy :: proc(c: ^Rig_Cholesky, allocator := context.allocator) {
	delete(c.order, allocator)
	delete(c.offsets, allocator)
	delete(c.rows, allocator)
	delete(c.values, allocator)
	delete(c.position, allocator)
	delete(c.parent, allocator)
	delete(c.tasks, allocator)
	c^ = {}
}

// Solves L Lᵀ x = b in place for up to RIG_CHOLESKY_LANES right-hand sides
// interleaved per node, in factor order (y[k] is node order[k]'s).
rig_cholesky_solve :: proc(c: ^Rig_Cholesky, y: []Rig_Cholesky_Lanes) {
	n := len(c.order)
	for j in 0 ..< n {
		start, end := c.offsets[j], c.offsets[j + 1]
		y[j] /= c.values[start]
		value := y[j]
		for q in start + 1 ..< end {
			y[c.rows[q]] -= c.values[q] * value
		}
	}
	for j := n - 1; j >= 0; j -= 1 {
		start, end := c.offsets[j], c.offsets[j + 1]
		value := y[j]
		for q in start + 1 ..< end {
			value -= c.values[q] * y[c.rows[q]]
		}
		y[j] = value / c.values[start]
	}
}

// Rows first..<last of the subtree starting at base: a whole subtree
// (split: still to dissect) or a separator, at its level of the dissection.
@(private)
Factor_Task :: struct {
	first, last: int,
	base:        int,
	level:       int,
	split:       bool,
}

@(private = "file")
Factor_State :: struct {
	points:    [][3]f32,
	offsets:   []i32,
	nodes:     []i32,
	weights:   []f64,
	diagonal:  []f64,
	// Dissection: the side of each node in the split under way.
	side:      []u8,
	ids:       []i32,
	spare:     []i32,
	order:     []i32,
	tasks:     []Factor_Task,
	position:  []i32,
	parent:    []i32,
	// Row patterns: the last row that marked a column, and a stack.
	flag:      []i32,
	stack:     []i32,
	// Counting: entries per column; factoring: the next free slot.
	next:      []int,
	counting:  bool,
	factor:    ^Rig_Cholesky,
	x:         []f64,
	failed:    bool,
}

@(private = "file")
SIDE_DONE :: 3

// Orders ids into f.order[first:]: the halves of a median split along the
// axis whose boundary is shortest, then the smaller of the two boundaries
// between them. Down to depth 0 it records the subtrees and separators as
// tasks at their level instead (depth < 0: all the way, no tasks).
@(private = "file")
dissect :: proc(f: ^Factor_State, ids: []i32, first: int, depth, levels: int, tasks: ^[dynamic]Factor_Task) {
	level := levels - depth
	if depth == 0 {
		append(tasks, Factor_Task{first = first, last = first + len(ids), base = first, level = level, split = true})
		return
	}
	axis, cut := -1, u8(0)
	if len(ids) > 8 {
		axis, cut = best_split(f, ids)
	}
	if axis < 0 {
		copy(f.order[first:], ids)
		for id in ids {
			f.side[id] = SIDE_DONE
		}
		if tasks != nil {
			append(tasks, Factor_Task{first = first, last = first + len(ids), base = first, level = level})
		}
		return
	}
	middle := len(ids) / 2
	select_by_axis(f.points, ids, middle, axis)
	for id in ids[:middle] {
		f.side[id] = 1
	}
	for id in ids[middle:] {
		f.side[id] = 2
	}
	// Left non-separator, right non-separator, separator.
	spare := f.spare[first:first + len(ids)]
	counts := [3]int{}
	for id in ids {
		if f.side[id] == cut && on_boundary(f, id) {
			counts[2] += 1
		} else {
			counts[f.side[id] - 1] += 1
		}
	}
	at := [3]int{0, counts[0], counts[0] + counts[1]}
	for id in ids {
		slot := int(f.side[id]) - 1
		if f.side[id] == cut && on_boundary(f, id) {
			slot = 2
		}
		spare[at[slot]] = id
		at[slot] += 1
	}
	copy(ids, spare)
	separator := ids[counts[0] + counts[1]:]
	copy(f.order[first + counts[0] + counts[1]:], separator)
	for id in separator {
		f.side[id] = SIDE_DONE
	}
	if tasks != nil && len(separator) > 0 {
		append(tasks, Factor_Task{first = first + counts[0] + counts[1], last = first + len(ids), base = first, level = level})
	}
	dissect(f, ids[:counts[0]], first, depth - 1, levels, tasks)
	dissect(f, ids[counts[0]:counts[0] + counts[1]], first + counts[0], depth - 1, levels, tasks)
}

// The axis whose median split leaves the fewest boundary nodes, and the
// side to take them from; -1 when the points do not spread.
@(private = "file")
best_split :: proc(f: ^Factor_State, ids: []i32) -> (axis: int, cut: u8) {
	low := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
	high := -low
	for id in ids {
		p := f.points[id]
		low = {min(low.x, p.x), min(low.y, p.y), min(low.z, p.z)}
		high = {max(high.x, p.x), max(high.y, p.y), max(high.z, p.z)}
	}
	axis = -1
	best := max(int)
	middle := len(ids) / 2
	for candidate in 0 ..< 3 {
		if high[candidate] <= low[candidate] {
			continue
		}
		select_by_axis(f.points, ids, middle, candidate)
		for id in ids[:middle] {
			f.side[id] = 1
		}
		for id in ids[middle:] {
			f.side[id] = 2
		}
		boundary := [3]int{}
		for id in ids {
			if on_boundary(f, id) {
				boundary[f.side[id]] += 1
			}
		}
		side: u8 = boundary[1] <= boundary[2] ? 1 : 2
		if boundary[side] < best {
			axis, cut, best = candidate, side, boundary[side]
		}
	}
	return
}

@(private = "file")
on_boundary :: #force_inline proc(f: ^Factor_State, id: i32) -> bool {
	own := f.side[id]
	for e in f.offsets[id] ..< f.offsets[id + 1] {
		other := f.side[f.nodes[e]]
		if other != own && other != SIDE_DONE {
			return true
		}
	}
	return false
}

// Partially sorts ids so ids[k] has the k-th smallest coordinate on axis,
// smaller ones before it and larger ones after.
@(private = "file")
select_by_axis :: proc(points: [][3]f32, ids: []i32, k: int, axis: int) {
	lo, hi := 0, len(ids) - 1
	for lo < hi {
		a, b, c := points[ids[lo]][axis], points[ids[(lo + hi) / 2]][axis], points[ids[hi]][axis]
		pivot := max(min(a, b), min(max(a, b), c))
		i, j := lo, hi
		for i <= j {
			for points[ids[i]][axis] < pivot {
				i += 1
			}
			for points[ids[j]][axis] > pivot {
				j -= 1
			}
			if i <= j {
				ids[i], ids[j] = ids[j], ids[i]
				i += 1
				j -= 1
			}
		}
		if k <= j {
			hi = j
		} else if k >= i {
			lo = i
		} else {
			return
		}
	}
}

// Counts or factors every row, a level of the dissection at a time from
// the deepest: its tasks in parallel, each one's rows in order, except long
// separators, which factor_separator spreads over the cores.
@(private = "file")
factor_all :: proc(f: ^Factor_State, workers: int) {
	Level :: struct {
		f:       ^Factor_State,
		tasks:   []Factor_Task,
		workers: int,
	}
	for start := 0; start < len(f.tasks); {
		end := start
		for end < len(f.tasks) && f.tasks[end].level == f.tasks[start].level {
			end += 1
		}
		level := Level{f, f.tasks[start:end], max(2, workers / (end - start))}
		rig_parallel_for(end - start, workers, &level, proc(data: rawptr, worker, item: int) {
			level := (^Level)(data)
			f := level.f
			task := level.tasks[item]
			if !f.counting && !task.split && task.last - task.first >= DENSE_SEPARATOR {
				factor_separator(f, task, level.workers)
				return
			}
			for k in task.first ..< task.last {
				if f.failed || (k & 255 == 0 && rig_cancelled()) {
					return
				}
				factor_row(f, k, task.base)
			}
		})
		if f.failed || rig_cancelled() {
			return
		}
		start = end
	}
}

// Separators at least this long are factored by factor_separator.
@(private = "file")
DENSE_SEPARATOR :: 128

// The rows of a separator S (task.first..<task.last, its subtree's columns
// from task.base) in phases, most of the work on every core: (1) each row's
// solve against the subtree's columns below S, independent per row once
// those are final; (2) each row's update from the other S rows' entries in
// those columns, again per row; (3) S's own block, a dense up-looking
// factorization, in row order. The entries are the up-looking ones; only
// the order of the sums differs.
@(private = "file")
factor_separator :: proc(f: ^Factor_State, task: Factor_Task, workers: int) {
	Separator :: struct {
		f:       ^Factor_State,
		base:    int,
		first:   int,
		size:    int,
		// Per row: the columns below S and their entries, in the order
		// solved; the S columns of its pattern, ascending; the diagonal
		// less the squares of the entries below S.
		lower:   [][]i32,
		values:  [][]f64,
		inside:  [][]i32,
		rest:    []f64,
		// Row r's S part (size per row): the right-hand side, then L's
		// entries; S's columns of L, transposed (column i's rows at i*size).
		dense:   []f64,
		columns: []f64,
		// Where each column below S had its first S entry.
		start:   []int,
		scratch: []Separator_Scratch,
	}
	Separator_Scratch :: struct {
		flag:  []i32,
		stack: []i32,
		x:     []f64,
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	span := task.last - task.base
	size := task.last - task.first
	s := Separator {
		f       = f,
		base    = task.base,
		first   = task.first,
		size    = size,
		lower   = make([][]i32, size, context.temp_allocator),
		values  = make([][]f64, size, context.temp_allocator),
		inside  = make([][]i32, size, context.temp_allocator),
		rest    = make([]f64, size, context.temp_allocator),
		dense   = make([]f64, size * size, context.temp_allocator),
		columns = make([]f64, size * size, context.temp_allocator),
		start   = make([]int, task.first - task.base, context.temp_allocator),
		scratch = make([]Separator_Scratch, workers, context.temp_allocator),
	}
	for &w in s.scratch {
		w.flag = make([]i32, span, context.temp_allocator)
		slice.fill(w.flag, -1)
		w.stack = make([]i32, span, context.temp_allocator)
		w.x = make([]f64, span, context.temp_allocator)
	}
	// (1) Each row against the columns below S, which are final.
	rig_parallel_for(size, workers, &s, proc(data: rawptr, worker, r: int) {
		s := (^Separator)(data)
		f := s.f
		if f.failed || rig_cancelled() {
			return
		}
		w := &s.scratch[worker]
		c := f.factor
		b := s.base
		k := s.first + r
		node := f.order[k]
		// The pattern, as factor_row finds it, relative to base.
		top := k - b
		w.flag[k - b] = i32(k)
		for e in f.offsets[node] ..< f.offsets[node + 1] {
			i := int(f.position[f.nodes[e]])
			if i >= k {
				continue
			}
			length := 0
			for w.flag[i - b] != i32(k) {
				w.stack[length] = i32(i)
				length += 1
				w.flag[i - b] = i32(k)
				i = int(f.parent[i])
			}
			for length > 0 {
				length -= 1
				top -= 1
				w.stack[top] = w.stack[length]
			}
		}
		pattern := w.stack[top:k - b]
		below := 0
		for j in pattern {
			if int(j) < s.first {
				below += 1
			}
		}
		// Workers allocate on the heap; the rows are freed at the end.
		lower := make([]i32, below, runtime.heap_allocator())
		values := make([]f64, below, runtime.heap_allocator())
		inside := make([]i32, len(pattern) - below, runtime.heap_allocator())
		x := w.x
		for e in f.offsets[node] ..< f.offsets[node + 1] {
			i := int(f.position[f.nodes[e]])
			if i < k {
				x[i - b] = -f.weights[e]
			}
		}
		d := f.diagonal[node]
		at, in_at := 0, 0
		for j in pattern {
			if int(j) >= s.first {
				inside[in_at] = j
				in_at += 1
				continue
			}
			start := c.offsets[j]
			l := x[int(j) - b] / c.values[start]
			x[int(j) - b] = 0
			for q in start + 1 ..< f.next[j] {
				x[int(c.rows[q]) - b] -= c.values[q] * l
			}
			d -= l * l
			lower[at] = j
			values[at] = l
			at += 1
		}
		slice.sort(inside)
		row := s.dense[r * s.size:]
		for i in inside {
			row[int(i) - s.first] = x[int(i) - b]
			x[int(i) - b] = 0
		}
		s.lower[r], s.values[r], s.inside[r], s.rest[r] = lower, values, inside, d
	})
	defer for r in 0 ..< size {
		delete(s.lower[r], runtime.heap_allocator())
		delete(s.values[r], runtime.heap_allocator())
		delete(s.inside[r], runtime.heap_allocator())
	}
	if f.failed || rig_cancelled() {
		return
	}
	// The S rows' entries into the columns below S, in row order.
	c := f.factor
	for &x in s.start {
		x = -1
	}
	for r in 0 ..< size {
		k := i32(s.first + r)
		for j, at in s.lower[r] {
			if s.start[int(j) - s.base] < 0 {
				s.start[int(j) - s.base] = f.next[j]
			}
			c.rows[f.next[j]] = k
			c.values[f.next[j]] = s.values[r][at]
			f.next[j] += 1
		}
	}
	// (2) Each row's update from the earlier S rows' entries there.
	rig_parallel_for(size, workers, &s, proc(data: rawptr, worker, r: int) {
		s := (^Separator)(data)
		f := s.f
		if rig_cancelled() {
			return
		}
		c := f.factor
		k := i32(s.first + r)
		row := s.dense[r * s.size:]
		for j, at in s.lower[r] {
			l := s.values[r][at]
			for q in s.start[int(j) - s.base] ..< f.next[j] {
				i := c.rows[q]
				if i >= k {
					break
				}
				row[int(i) - s.first] -= c.values[q] * l
			}
		}
	})
	if rig_cancelled() {
		return
	}
	// (3) S's block, row by row.
	for r in 0 ..< size {
		if r & 63 == 0 && rig_cancelled() {
			return
		}
		row := s.dense[r * size:(r + 1) * size]
		d := s.rest[r]
		for i in s.inside[r] {
			col := int(i) - s.first
			l := row[col] / s.columns[col * size + col]
			row[col] = l
			d -= l * l
			column := s.columns[col * size:]
			for m in col + 1 ..< r {
				row[m] -= column[m] * l
			}
		}
		if !(d > 0) {
			f.failed = true
			return
		}
		k := s.first + r
		diagonal := math.sqrt(d)
		s.columns[r * size + r] = diagonal
		c.rows[c.offsets[k]] = i32(k)
		c.values[c.offsets[k]] = diagonal
		for i in s.inside[r] {
			col := int(i) - s.first
			s.columns[col * size + r] = row[col]
			c.rows[f.next[i]] = i32(k)
			c.values[f.next[i]] = row[col]
			f.next[i] += 1
		}
	}
}

// Row k's pattern (the elimination tree's reach from the row's entries)
// onto f.stack[top:k], in topological order; then its count or its values.
@(private = "file")
factor_row :: proc(f: ^Factor_State, k: int, first: int) {
	node := f.order[k]
	stack := f.stack
	top := k
	f.flag[k] = i32(k)
	for e in f.offsets[node] ..< f.offsets[node + 1] {
		i := f.position[f.nodes[e]]
		if int(i) >= k {
			continue
		}
		// Walk up to a marked column, then push the path in order.
		length := 0
		for f.flag[i] != i32(k) {
			stack[first + length] = i
			length += 1
			f.flag[i] = i32(k)
			i = f.parent[i]
		}
		for length > 0 {
			length -= 1
			top -= 1
			stack[top] = stack[first + length]
		}
	}
	if f.counting {
		for p in top ..< k {
			f.next[stack[p]] += 1
		}
		f.next[k] += 1
		return
	}
	c := f.factor
	x := f.x
	for e in f.offsets[node] ..< f.offsets[node + 1] {
		i := f.position[f.nodes[e]]
		if int(i) < k {
			x[i] = -f.weights[e]
		}
	}
	d := f.diagonal[node]
	for p in top ..< k {
		j := stack[p]
		start := c.offsets[j]
		l := x[j] / c.values[start]
		x[j] = 0
		end := f.next[j]
		for q in start + 1 ..< end {
			x[c.rows[q]] -= c.values[q] * l
		}
		d -= l * l
		c.rows[end] = i32(k)
		c.values[end] = l
		f.next[j] = end + 1
	}
	if !(d > 0) {
		f.failed = true
		return
	}
	c.rows[c.offsets[k]] = i32(k)
	c.values[c.offsets[k]] = math.sqrt(d)
}
