package domain

import "core:math"
import "core:slice"

// Retarget Guard, Layer 2: a port of deform_core.c and _deform.py's prepare
// (MIT, github.com/zhuyifeiabcd1/retarget-guard), the skin contact deformer.
// After skinning, where two parts' skins still touch, it presses the soft
// tissue in, within each vertex's soft budget (rho times its thickness),
// statelessly from the posed vertices alone. The colliders are the rendered
// mesh itself. Metres, float32, as the reference.
//
// It moves vertices, not bones, so an exported animation cannot carry it:
// the retargeter offers it in the preview only.

@(private = "file")
DPARTS :: 32
@(private = "file")
DHASH :: 2048
@(private = "file")
DCELL :: f32(.06)

Guard_Deformer :: struct {
	count:    [DPARTS]int,
	nv, nf, nc, np, npart: int,
	faces:    []int,
	part:     []int,
	pairs:    []int,
	query:    []int,
	offset:   []int,
	adj:      []int,
	soft, pw, mask, csoft, cmask: []f32,
	rho, rim: f32,
	cpart:    []int,
	ccell:    []int,
	next, gnext, cell, members, start, fmembers, fstart: []int,
	head, global: [DPARTS][DHASH]int,
	lo, hi, centre: [DPARTS][3]f32,
	radius:   [DPARTS]f32,
	acc, weight, scale, event, fgeom: []f32,
	events, goffset, gmember: []int,
	touched, fids: []int,
	nt, nft:  int,
	seen, fseen: []bool,
}

@(private = "file")
fmn :: #force_inline proc "contextless" (a, b: f32) -> f32 {return a < b ? a : b}
@(private = "file")
fmx :: #force_inline proc "contextless" (a, b: f32) -> f32 {return a > b ? a : b}
@(private = "file")
fdot :: #force_inline proc "contextless" (a, b: []f32) -> f32 {return a[0] * b[0] + a[1] * b[1] + a[2] * b[2]}
@(private = "file")
fcross :: #force_inline proc "contextless" (a, b: []f32, o: []f32) {
	x := a[1] * b[2] - a[2] * b[1]
	y := a[2] * b[0] - a[0] * b[2]
	z := a[0] * b[1] - a[1] * b[0]
	o[0], o[1], o[2] = x, y, z
}
@(private = "file")
dhash :: #force_inline proc "contextless" (x, y, z: int) -> int {
	return int((cast(u32)i32(x) * 73856093 ~ cast(u32)i32(y) * 19349663 ~ cast(u32)i32(z) * 83492791) & (DHASH - 1))
}
@(private = "file")
fgap :: proc "contextless" (al, ah, bl, bh: []f32) -> f32 {
	r: f32 = 0
	for k in 0 ..< 3 {
		a := fmx(0, fmx(al[k] - bh[k], bl[k] - ah[k]))
		r += a * a
	}
	return r
}
@(private = "file")
fsmooth :: proc "contextless" (v: f32) -> f32 {
	x := fmx(0, fmn(1, v))
	return x * x * (3 - 2 * x)
}

// Static part weights, seam masks, seeds and pooling groups (prepare):
// part labels feathered over the edges, each pair's mask easing in over 6 cm
// from the seam where the two parts meet, and surface seeds every 4 cm
// (22 mm on hands) for contacts and every 3 cm (8 mm on hands) for hands
// against hands, each vertex pooled with its nearest seed.
@(private = "file")
deform_prepare :: proc(rest: [][3]f32, faces: [][3]int, parts: []int, npart: int, pairs: [][2]int, allocator := context.allocator) -> (pw, masks: []f32, query, group, thin_group: []int) {
	context.allocator = allocator
	nv := len(rest)
	Edge :: [2]int
	all := make([dynamic]Edge, 0, 3 * len(faces), context.temp_allocator)
	for f in faces {
		for k in 0 ..< 3 {
			a, b := f[k], f[(k + 1) % 3]
			append(&all, Edge{min(a, b), max(a, b)})
		}
	}
	slice.sort_by(all[:], proc(x, y: Edge) -> bool {return x[0] != y[0] ? x[0] < y[0] : x[1] < y[1]})
	edges := make([dynamic]Edge, 0, len(all), context.temp_allocator)
	for e, i in all {
		if i == 0 || e != all[i - 1] {
			append(&edges, e)
		}
	}
	degree := make([]f32, nv, context.temp_allocator)
	for e in edges {
		degree[e[0]] += 1
		degree[e[1]] += 1
	}
	for &d in degree {
		d = max(d, 1)
	}
	pw = make([]f32, nv * npart)
	for p, i in parts {
		pw[i * npart + p] = 1
	}
	accum := make([]f32, nv * npart, context.temp_allocator)
	for _ in 0 ..< 8 {
		slice.zero(accum)
		// np.add.at over both directions: (a, b) first for every edge, then (b, a).
		for e in edges {
			for p in 0 ..< npart {
				accum[e[0] * npart + p] += pw[e[1] * npart + p]
			}
		}
		for e in edges {
			for p in 0 ..< npart {
				accum[e[1] * npart + p] += pw[e[0] * npart + p]
			}
		}
		for i in 0 ..< nv {
			for p in 0 ..< npart {
				pw[i * npart + p] = .5 * pw[i * npart + p] + .5 * accum[i * npart + p] / degree[i]
			}
		}
	}
	// Edge lengths as an adjacency list.
	adj_start := make([]int, nv + 1, context.temp_allocator)
	for e in edges {
		adj_start[e[0] + 1] += 1
		adj_start[e[1] + 1] += 1
	}
	for i in 1 ..= nv {
		adj_start[i] += adj_start[i - 1]
	}
	Neighbour :: struct {
		v:      int,
		length: f64,
	}
	adj := make([]Neighbour, adj_start[nv], context.temp_allocator)
	fill := make([]int, nv, context.temp_allocator)
	for e in edges {
		d := rest[e[0]] - rest[e[1]]
		l := f64(math.sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]))
		adj[adj_start[e[0]] + fill[e[0]]] = {e[1], l}
		fill[e[0]] += 1
		adj[adj_start[e[1]] + fill[e[1]]] = {e[0], l}
		fill[e[1]] += 1
	}
	masks = make([]f32, nv * len(pairs))
	dist := make([]f64, nv, context.temp_allocator)
	Item :: struct {
		d: f64,
		v: int,
	}
	heap := make([dynamic]Item, 0, nv, context.temp_allocator)
	less :: proc(a, b: Item) -> bool {return a.d != b.d ? a.d < b.d : a.v < b.v}
	for pair, k in pairs {
		a, b := pair[0], pair[1]
		for &d in dist {
			d = .06
		}
		clear(&heap)
		for e in edges {
			pa, pb := parts[e[0]], parts[e[1]]
			if (pa == a && pb == b) || (pa == b && pb == a) {
				for v in e {
					if dist[v] != 0 {
						dist[v] = 0
						append(&heap, Item{0, v})
					}
				}
			}
		}
		slice.sort_by(heap[:], less)
		for len(heap) > 0 {
			top := heap[0]
			// Pop the smallest (a binary heap, as heapq).
			last := pop(&heap)
			if len(heap) > 0 {
				heap[0] = last
				i := 0
				for {
					l, r := 2 * i + 1, 2 * i + 2
					s := i
					if l < len(heap) && less(heap[l], heap[s]) {
						s = l
					}
					if r < len(heap) && less(heap[r], heap[s]) {
						s = r
					}
					if s == i {
						break
					}
					heap[i], heap[s] = heap[s], heap[i]
					i = s
				}
			}
			if top.d > dist[top.v] {
				continue
			}
			for n in adj[adj_start[top.v]:adj_start[top.v + 1]] {
				if top.d + n.length < dist[n.v] {
					dist[n.v] = top.d + n.length
					append(&heap, Item{dist[n.v], n.v})
					i := len(heap) - 1
					for i > 0 {
						parent := (i - 1) / 2
						if !less(heap[i], heap[parent]) {
							break
						}
						heap[i], heap[parent] = heap[parent], heap[i]
						i = parent
					}
				}
			}
		}
		for i in 0 ..< nv {
			t := dist[i] / .06
			masks[i * len(pairs) + k] = f32(t * t * t * (10 - 15 * t + 6 * t * t))
		}
	}
	query = make([]int, nv)
	ids := make([dynamic]int, 0, nv, context.temp_allocator)
	available := make([dynamic]bool, 0, nv, context.temp_allocator)
	for p in 0 ..< npart {
		clear(&ids)
		for q, i in parts {
			if q == p {
				append(&ids, i)
			}
		}
		hand := p == 6 || p == 7
		for spec in ([2][2]f32{{2, hand ? .022 : .040}, {4, hand ? .008 : .030}}) {
			bit, spacing := int(spec[0]), spec[1]
			resize(&available, len(ids))
			slice.fill(available[:], true)
			for i, k in ids {
				if !available[k] {
					continue
				}
				query[i] |= bit
				for j, m in ids {
					d := rest[j] - rest[i]
					if math.sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]) < spacing {
						available[m] = false
					}
				}
			}
		}
	}
	nearest_seed :: proc(rest: [][3]f32, parts: []int, query: []int, bit, npart: int, out: []int) {
		for i in 0 ..< len(out) {
			out[i] = i
		}
		for p in 0 ..< npart {
			seeds := make([dynamic]int, context.temp_allocator)
			for q, i in parts {
				if q == p && query[i] & bit != 0 {
					append(&seeds, i)
				}
			}
			if len(seeds) == 0 {
				continue
			}
			for q, i in parts {
				if q != p {
					continue
				}
				best, best_d := seeds[0], max(f32)
				for s in seeds {
					d := rest[i] - rest[s]
					dd := d[0] * d[0] + d[1] * d[1] + d[2] * d[2]
					if dd < best_d {
						best, best_d = s, dd
					}
				}
				out[i] = best
			}
		}
	}
	group = make([]int, nv)
	thin_group = make([]int, nv)
	nearest_seed(rest, parts, query, 2, npart, group)
	nearest_seed(rest, parts, query, 4, npart, thin_group)
	return
}

// A deformer for a mesh at rest (metres): its triangles, each vertex's part
// (0..13) and soft thickness. pairs are the guard's directed pairs; rho the
// soft budget's share (the guard's rho).
guard_deformer_make :: proc(rest: [][3]f32, faces: [][3]int, parts: []int, soft: []f32, guard_pairs: [][3]int, rho: f32 = .5, rim: f32 = .035, allocator := context.allocator) -> (g: ^Guard_Deformer, ok: bool) {
	context.allocator = allocator
	nv, nf := len(rest), len(faces)
	npart := 0
	for p in parts {
		npart = max(npart, p + 1)
	}
	set := make([dynamic][2]int, 0, len(guard_pairs), context.temp_allocator)
	for x in guard_pairs {
		if x[0] == x[1] {
			continue
		}
		e := [2]int{min(x[0], x[1]), max(x[0], x[1])}
		found := false
		for s in set {
			found ||= s == e
		}
		if !found {
			append(&set, e)
		}
	}
	slice.sort_by(set[:], proc(a, b: [2]int) -> bool {return a[0] != b[0] ? a[0] < b[0] : a[1] < b[1]})
	pairs := set[:]
	np := len(pairs)
	if nv < 1 || nf < 1 || npart < 1 || npart > DPARTS || rho < 0 || rim <= 0 {
		return nil, false
	}
	for x in pairs {
		if x[1] >= npart {
			return nil, false
		}
	}
	pw, mask, query, group, thin_group := deform_prepare(rest, faces, parts, npart, pairs, context.temp_allocator)
	nc := nv
	g = new(Guard_Deformer)
	g.nv, g.nf, g.nc, g.np, g.npart, g.rho, g.rim = nv, nf, nc, np, npart, rho, rim
	g.goffset = make([]int, 2 * (nc + 1) + 1)
	g.gmember = make([]int, 2 * nc + 1)
	g.cpart = make([]int, nc + 1)
	g.ccell = make([]int, 3 * nc + 1)
	g.csoft = make([]f32, nc + 1)
	g.cmask = make([]f32, nc * np + 1)
	g.event = make([]f32, nc * 13 + 1)
	g.events = make([]int, nc + 1)
	g.query = make([]int, nc + 1)
	g.faces = make([]int, 3 * nf + 1)
	g.part = make([]int, nv + 1)
	g.pairs = make([]int, 2 * np + 1)
	g.offset = make([]int, nv + 2)
	g.adj = make([]int, 3 * nf + 1)
	g.soft = make([]f32, nv + 1)
	g.pw = make([]f32, nv * npart + 1)
	g.mask = make([]f32, nv * np + 1)
	g.next = make([]int, nv + nc + 1)
	g.gnext = make([]int, nv * npart + 1)
	g.fmembers = make([]int, nv * npart + 1)
	g.fstart = make([]int, npart + 2)
	g.cell = make([]int, 3 * nv + 1)
	g.members = make([]int, nc + 1)
	g.start = make([]int, npart + 2)
	g.fgeom = make([]f32, 10 * nf + 1)
	g.acc = make([]f32, 3 * nv + 1)
	g.weight = make([]f32, nv + 1)
	g.scale = make([]f32, nv + 1)
	g.touched = make([]int, nv + 1)
	g.fids = make([]int, nf + 1)
	g.seen = make([]bool, nv + 1)
	g.fseen = make([]bool, nf + 1)
	copy(g.cpart, parts)
	copy(g.csoft, soft)
	for p in 0 ..< np {
		for i in 0 ..< nc {
			g.cmask[p * nc + i] = mask[i * np + p]
		}
	}
	copy(g.query, query)
	for f, i in faces {
		g.faces[3 * i], g.faces[3 * i + 1], g.faces[3 * i + 2] = f[0], f[1], f[2]
	}
	copy(g.part, parts)
	for x, i in pairs {
		g.pairs[2 * i], g.pairs[2 * i + 1] = x[0], x[1]
	}
	copy(g.soft, soft)
	for p in 0 ..< npart {
		for i in 0 ..< nv {
			g.pw[p * nv + i] = pw[i * npart + p]
		}
	}
	for p in 0 ..< np {
		for i in 0 ..< nv {
			g.mask[p * nv + i] = mask[i * np + p]
		}
	}
	for p in 0 ..< npart {
		g.fstart[p + 1] = g.fstart[p]
		for i in 0 ..< nv {
			if pw[i * npart + p] > 0 {
				g.fmembers[g.fstart[p + 1]] = i
				g.fstart[p + 1] += 1
			}
		}
	}
	defer if !ok {
		guard_deformer_free(g)
		g = nil
	}
	for i in 0 ..< nv {
		if parts[i] < 0 || parts[i] >= npart || !(soft[i] >= 0) {
			return
		}
	}
	for i in 0 ..< nc {
		g.count[parts[i]] += 1
		if query[i] != 0 {
			g.start[parts[i] + 1] += 1
		}
	}
	for k in 0 ..< 3 * nf {
		if g.faces[k] < 0 || g.faces[k] >= nv {
			return
		}
		g.offset[g.faces[k] + 1] += 1
	}
	for i in 1 ..= nv {
		g.offset[i] += g.offset[i - 1]
	}
	for p in 1 ..= npart {
		g.start[p] += g.start[p - 1]
	}
	for k in 0 ..< 3 * nf {
		i := g.faces[k]
		g.adj[g.offset[i] + g.next[i]] = k / 3
		g.next[i] += 1
	}
	count: [DPARTS]int
	for i in 0 ..< nc {
		if query[i] != 0 {
			g.members[g.start[parts[i]] + count[parts[i]]] = i
			count[parts[i]] += 1
		}
	}
	for mode in 0 ..< 2 {
		grouping := mode != 0 ? thin_group : group
		off := g.goffset[mode * (nc + 1):]
		members := g.gmember[mode * nc:]
		slice.zero(g.next[:nc])
		for i in 0 ..< nc {
			id := grouping[i]
			if id < 0 || id >= nc || parts[id] != parts[i] {
				return
			}
			off[id + 1] += 1
		}
		for i in 1 ..= nc {
			off[i] += off[i - 1]
		}
		for i in 0 ..< nc {
			id := grouping[i]
			members[off[id] + g.next[id]] = i
			g.next[id] += 1
		}
	}
	return g, true
}

guard_deformer_free :: proc(g: ^Guard_Deformer, allocator := context.allocator) {
	if g == nil {
		return
	}
	context.allocator = allocator
	for s in ([?][]int{g.faces, g.part, g.pairs, g.query, g.events, g.offset, g.adj, g.cpart, g.ccell, g.next, g.gnext, g.cell, g.members, g.start, g.fmembers, g.fstart, g.goffset, g.gmember, g.touched, g.fids}) {
		delete(s)
	}
	for s in ([?][]f32{g.soft, g.pw, g.mask, g.csoft, g.cmask, g.acc, g.weight, g.scale, g.event, g.fgeom}) {
		delete(s)
	}
	delete(g.seen)
	delete(g.fseen)
	free(g)
}

// Exact nearest collider vertex inside the requested radius.
@(private = "file")
dnearest :: proc(g: ^Guard_Deformer, v: []f32, part: int, q: []f32, radius: f32, distance: ^f32) -> int {
	c: [3]int
	for k in 0 ..< 3 {
		c[k] = int(math.floor(q[k] / DCELL))
	}
	best := radius * radius
	found := -1
	limit := int(math.ceil(radius / DCELL))
	for r in 0 ..= limit {
		for x in c[0] - r ..= c[0] + r {
			for y in c[1] - r ..= c[1] + r {
				for z in c[2] - r ..= c[2] + r {
					if r != 0 && abs(x - c[0]) < r && abs(y - c[1]) < r && abs(z - c[2]) < r {
						continue
					}
					lo := [3]f32{f32(x) * DCELL, f32(y) * DCELL, f32(z) * DCELL}
					hi := [3]f32{f32(x + 1) * DCELL, f32(y + 1) * DCELL, f32(z + 1) * DCELL}
					if fgap(q, q, lo[:], hi[:]) > best {
						continue
					}
					for j := g.head[part][dhash(x, y, z)]; j >= 0; j = g.next[j] {
						if g.ccell[3 * j] != x || g.ccell[3 * j + 1] != y || g.ccell[3 * j + 2] != z {
							continue
						}
						d := [3]f32{q[0] - v[3 * j], q[1] - v[3 * j + 1], q[2] - v[3 * j + 2]}
						ds := fdot(d[:], d[:])
						if ds < best || (ds == best && (found < 0 || j < found)) {
							best = ds
							found = j
						}
					}
				}
			}
		}
		edge: f32 = 1e20
		for k in 0 ..< 3 {
			edge = fmn(edge, fmn(q[k] - f32(c[k] - r) * DCELL, f32(c[k] + r + 1) * DCELL - q[k]))
		}
		if edge * edge >= best {
			break
		}
	}
	distance^ = math.sqrt(best)
	return found
}

// Smooth the sampled skin plane on broad body surfaces. The support depends
// on nearest distance, not nearest identity, so vertex switches are
// continuous. Thin hands keep their exact nearest surface to avoid averaging
// across fingers.
@(private = "file")
dsurface :: proc(g: ^Guard_Deformer, v, n: []f32, part: int, q: []f32, nearest_id: int, distance: f32, point, normal: []f32, soft: ^f32) {
	if part == 6 || part == 7 {
		copy(point[:3], v[3 * nearest_id:][:3])
		copy(normal[:3], n[3 * nearest_id:][:3])
		soft^ = g.csoft[nearest_id]
		return
	}
	support :: f32(.03 * .03)
	best := distance * distance
	radius := math.sqrt(best + support)
	sum: f32 = 0
	lo, hi: [3]int
	for k in 0 ..< 3 {
		point[k] = 0
		normal[k] = 0
		lo[k] = int(math.floor((q[k] - radius) / DCELL))
		hi[k] = int(math.floor((q[k] + radius) / DCELL))
	}
	soft^ = 0
	for x in lo[0] ..= hi[0] {
		for y in lo[1] ..= hi[1] {
			for z in lo[2] ..= hi[2] {
				cl := [3]f32{f32(x) * DCELL, f32(y) * DCELL, f32(z) * DCELL}
				ch := [3]f32{f32(x + 1) * DCELL, f32(y + 1) * DCELL, f32(z + 1) * DCELL}
				if fgap(q, q, cl[:], ch[:]) > best + support {
					continue
				}
				for i := g.head[part][dhash(x, y, z)]; i >= 0; i = g.next[i] {
					if g.ccell[3 * i] != x || g.ccell[3 * i + 1] != y || g.ccell[3 * i + 2] != z {
						continue
					}
					d := [3]f32{q[0] - v[3 * i], q[1] - v[3 * i + 1], q[2] - v[3 * i + 2]}
					u := fmx(0, (fdot(d[:], d[:]) - best) / support)
					if u >= 1 {
						continue
					}
					w := (1 - u) * (1 - u) * (1 - u) * (1 + 3 * u)
					sum += w
					soft^ += w * g.csoft[i]
					for k in 0 ..< 3 {
						point[k] += w * v[3 * i + k]
						normal[k] += w * n[3 * i + k]
					}
				}
			}
		}
	}
	norm := fmx(math.sqrt(fdot(normal, normal)), 1e-12)
	for k in 0 ..< 3 {
		point[k] /= sum
		normal[k] /= norm
	}
	soft^ /= sum
}

@(private = "file")
dfield :: proc(g: ^Guard_Deformer, v: []f32, part, pair: int, point, dir: []f32, depth, width: f32, visits: ^f64) {
	lo, hi: [3]int
	for k in 0 ..< 3 {
		lo[k] = int(math.floor((point[k] - width) / DCELL))
		hi[k] = int(math.floor((point[k] + width) / DCELL))
	}
	inv := 1 / (width * width)
	visit_count := 0
	for x in lo[0] ..= hi[0] {
		for y in lo[1] ..= hi[1] {
			for z in lo[2] ..= hi[2] {
				cl := [3]f32{f32(x) * DCELL, f32(y) * DCELL, f32(z) * DCELL}
				ch := [3]f32{f32(x + 1) * DCELL, f32(y + 1) * DCELL, f32(z + 1) * DCELL}
				if fgap(point, point, cl[:], ch[:]) >= width * width {
					continue
				}
				for j := g.global[part][dhash(x, y, z)]; j >= 0; j = g.gnext[part * g.nv + j] {
					if g.cell[3 * j] != x || g.cell[3 * j + 1] != y || g.cell[3 * j + 2] != z {
						continue
					}
					w := g.pw[part * g.nv + j] * g.mask[pair * g.nv + j]
					if w <= 0 {
						continue
					}
					d := [3]f32{v[3 * j] - point[0], v[3 * j + 1] - point[1], v[3 * j + 2] - point[2]}
					u := fdot(d[:], d[:]) * inv
					if u >= 1 {
						continue
					}
					visit_count += 1
					a := (1 - u) * (1 - u) * (1 - u) * (1 + 3 * u) * depth * w
					if a < 1e-8 {
						continue
					}
					blend := a * 100
					blend *= blend
					blend *= blend
					if !g.seen[j] {
						g.seen[j] = true
						g.touched[g.nt] = j
						g.nt += 1
					}
					for k in 0 ..< 3 {
						g.acc[3 * j + k] += blend * a * dir[k]
					}
					g.weight[j] += blend
				}
			}
		}
	}
	visits^ += f64(visit_count)
}

@(private = "file")
face_scale :: proc(g: ^Guard_Deformer, d: []f32, f: int) -> f32 {
	a, b, c := g.faces[3 * f], g.faces[3 * f + 1], g.faces[3 * f + 2]
	z, w, t, s: [3]f32
	e := g.fgeom[10 * f:]
	h := e[3:]
	n := e[6:]
	inv := e[9]
	for k in 0 ..< 3 {
		z[k] = d[3 * b + k] - d[3 * a + k]
		w[k] = d[3 * c + k] - d[3 * a + k]
	}
	fcross(e, w[:], t[:])
	fcross(z[:], h, s[:])
	B := fmx(0, -(fdot(t[:], n) + fdot(s[:], n)) * inv)
	fcross(z[:], w[:], t[:])
	C := fmx(0, -fdot(t[:], n) * inv)
	return fmn(1, 1.6 / fmx(1e-12, B + math.sqrt(B * B + 3.2 * C)))
}

// The displacement (out, nv*3) for the posed vertices and their outward unit
// normals (v, n, nv*3), in metres. stats: contacts, field vertex visits,
// moved vertices, affected triangles, minimum local scale, final scale,
// nearest queries, near pairs. A negative return is not valid output.
guard_deform :: proc(g: ^Guard_Deformer, v, n: []f32, out: []f32, stats: ^[8]f64) -> int {
	cv, cn := v, n
	stats^ = {}
	stats[4], stats[5] = 1, 1
	slice.zero(out[:g.nv * 3])
	slice.zero(g.acc[:g.nv * 3])
	slice.zero(g.weight[:g.nv])
	slice.zero(g.seen[:g.nv])
	slice.zero(g.fseen[:g.nf])
	g.nt, g.nft = 0, 0
	for p in 0 ..< g.npart {
		for k in 0 ..< 3 {
			g.lo[p][k] = 1e20
			g.hi[p][k] = -1e20
			g.centre[p][k] = 0
		}
		g.radius[p] = 0
	}
	for i in 0 ..< g.nv * 3 {
		if math.is_nan(v[i]) || math.is_inf(v[i]) || math.is_nan(n[i]) || math.is_inf(n[i]) {
			return -2
		}
	}
	for i in 0 ..< g.nc {
		for k in 0 ..< 3 {
			a := cv[3 * i + k]
			p := g.cpart[i]
			g.lo[p][k] = fmn(g.lo[p][k], a)
			g.hi[p][k] = fmx(g.hi[p][k], a)
			g.centre[p][k] += a
		}
	}
	for p in 0 ..< g.npart {
		for k in 0 ..< 3 {
			g.centre[p][k] /= fmx(1, f32(g.count[p]))
		}
	}
	for i in 0 ..< g.nc {
		p := g.cpart[i]
		q := [3]f32{cv[3 * i] - g.centre[p][0], cv[3 * i + 1] - g.centre[p][1], cv[3 * i + 2] - g.centre[p][2]}
		g.radius[p] = fmx(g.radius[p], fdot(q[:], q[:]))
	}
	for p in 0 ..< g.npart {
		g.radius[p] = math.sqrt(g.radius[p])
	}
	needed: [DPARTS]bool
	for p in 0 ..< g.np {
		a, b := g.pairs[2 * p], g.pairs[2 * p + 1]
		if fgap(g.lo[a][:], g.hi[a][:], g.lo[b][:], g.hi[b][:]) < .12 * .12 {
			needed[a] = true
			needed[b] = true
			stats[7] += 1
		}
	}
	if stats[7] == 0 {
		return 0
	}
	for p in 0 ..< g.npart {
		for h in 0 ..< DHASH {
			g.head[p][h] = -1
			g.global[p][h] = -1
		}
	}
	for i in 0 ..< g.nv {
		for k in 0 ..< 3 {
			g.cell[3 * i + k] = int(math.floor(v[3 * i + k] / DCELL))
		}
	}
	for i in 0 ..< g.nc {
		if !needed[g.cpart[i]] {
			continue
		}
		for k in 0 ..< 3 {
			g.ccell[3 * i + k] = int(math.floor(cv[3 * i + k] / DCELL))
		}
		h := dhash(g.ccell[3 * i], g.ccell[3 * i + 1], g.ccell[3 * i + 2])
		g.next[i] = g.head[g.cpart[i]][h]
		g.head[g.cpart[i]][h] = i
	}
	for p in 0 ..< g.npart {
		if !needed[p] {
			continue
		}
		for it in g.fstart[p] ..< g.fstart[p + 1] {
			i := g.fmembers[it]
			h := dhash(g.cell[3 * i], g.cell[3 * i + 1], g.cell[3 * i + 2])
			g.gnext[p * g.nv + i] = g.global[p][h]
			g.global[p][h] = i
		}
	}
	for p in 0 ..< g.np {
		a, b := g.pairs[2 * p], g.pairs[2 * p + 1]
		if fgap(g.lo[a][:], g.hi[a][:], g.lo[b][:], g.hi[b][:]) >= .12 * .12 {
			continue
		}
		// Prefer hands and arms as contact owners; otherwise the smaller skin.
		pa := (a == 6 || a == 7) ? 0 : (a >= 2 && a <= 5) ? 1 : 2
		pb := (b == 6 || b == 7) ? 0 : (b >= 2 && b <= 5) ? 1 : 2
		swap := pa > pb || (pa == pb && g.count[a] > g.count[b])
		source, target := swap ? b : a, swap ? a : b
		ne := 0
		thin := (source == 6 || source == 7) && (target == 6 || target == 7)
		off := g.goffset[(thin ? 1 : 0) * (g.nc + 1):]
		members := g.gmember[(thin ? 1 : 0) * g.nc:]
		for it in g.start[source] ..< g.start[source + 1] {
			seed := g.members[it]
			if g.query[seed] & (thin ? 4 : 2) == 0 {
				continue
			}
			size := off[seed + 1] - off[seed]
			if size == 0 {
				continue
			}
			q: [3]f32
			for z in off[seed] ..< off[seed + 1] {
				for k in 0 ..< 3 {
					q[k] += cv[3 * members[z] + k] / f32(size)
				}
			}
			rad: f32 = 0
			for z in off[seed] ..< off[seed + 1] {
				i := members[z]
				diff := [3]f32{cv[3 * i] - q[0], cv[3 * i + 1] - q[1], cv[3 * i + 2] - q[2]}
				rad = fmx(rad, fdot(diff[:], diff[:]))
			}
			rad = math.sqrt(rad)
			if fgap(q[:], q[:], g.lo[target][:], g.hi[target][:]) > (.12 + rad) * (.12 + rad) {
				continue
			}
			bound := q - g.centre[target]
			if fdot(bound[:], bound[:]) > (g.radius[target] + rad + .012) * (g.radius[target] + rad + .012) {
				continue
			}
			distance: f32
			stats[6] += 1
			j := dnearest(g, cv, target, q[:], .12 + rad, &distance)
			if j < 0 {
				continue
			}
			point, normal: [3]f32
			target_soft: f32
			dsurface(g, cv, cn, target, q[:], j, distance, point[:], normal[:], &target_soft)
			ev := g.event[13 * seed:][:13]
			for z in off[seed] ..< off[seed + 1] {
				i := members[z]
				diff := [3]f32{cv[3 * i] - point[0], cv[3 * i + 1] - point[1], cv[3 * i + 2] - point[2]}
				phi := fdot(diff[:], normal[:])
				facing := fmx(0, -fdot(cn[3 * i:], normal[:]))
				dist2 := fdot(diff[:], diff[:])
				if facing <= 0 || dist2 > .12 * .12 {
					continue
				}
				local := facing * facing * g.cmask[p * g.nc + i]
				weight := math.exp(-phi / .004) * local
				ev[0] += weight
				for k in 0 ..< 3 {
					ev[1 + k] += weight * cv[3 * i + k]
					ev[4 + k] += weight * (cv[3 * i + k] - phi * normal[k])
					ev[7 + k] += weight * normal[k]
				}
				ev[10] += weight * g.csoft[i]
				ev[12] += local
			}
			if ev[0] > 0 {
				diff := [3]f32{(ev[1] - ev[4]) / ev[0], (ev[2] - ev[5]) / ev[0], (ev[3] - ev[6]) / ev[0]}
				raw := fmx(0, -fdot(diff[:], normal[:]))
				sa := ev[10] / ev[0]
				total := sa + target_soft
				dep := fmn(raw * fsmooth(raw / .002) * fmn(1, ev[12] / .05) * 1.15, g.rho * total)
				if dep > 1e-7 && total > 0 {
					ev[10] = ev[0] * dep
					ev[11] = ev[0] * dep * sa / total
					ev[12] = ev[0] * dep * target_soft / total
					g.events[ne] = seed
					ne += 1
				} else {
					slice.zero(ev)
				}
			}
		}
		for e in 0 ..< ne {
			ev := g.event[13 * g.events[e]:][:13]
			q, pt, normal, neg: [3]f32
			for k in 0 ..< 3 {
				q[k] = ev[1 + k] / ev[0]
				pt[k] = ev[4 + k] / ev[0]
				normal[k] = ev[7 + k] / ev[0]
			}
			norm := fmx(math.sqrt(fdot(normal[:], normal[:])), 1e-12)
			for k in 0 ..< 3 {
				normal[k] /= norm
				neg[k] = -normal[k]
			}
			dep, da, db := ev[10] / ev[0], ev[11] / ev[0], ev[12] / ev[0]
			width := g.rim + 2.0 * math.sqrt(.08 * dep)
			wa := (source == 6 || source == 7) ? (.035 + 1.5 * math.sqrt(.012 * da)) : width
			wb := (target == 6 || target == 7) ? (.035 + 1.5 * math.sqrt(.012 * db)) : width
			dfield(g, v, target, p, pt[:], neg[:], db, wb, &stats[1])
			dfield(g, v, source, p, q[:], normal[:], da, wa, &stats[1])
			stats[0] += 1
			slice.zero(ev)
		}
	}
	for t in 0 ..< g.nt {
		i := g.touched[t]
		d := out[3 * i:][:3]
		for k in 0 ..< 3 {
			d[k] = g.acc[3 * i + k] / fmx(g.weight[i], 1e-25)
		}
		scale := fmn(1, g.rho * g.soft[i] / fmx(math.sqrt(fdot(d, d)), 1e-12))
		for k in 0 ..< 3 {
			d[k] *= scale
		}
		for k in g.offset[i] ..< g.offset[i + 1] {
			f := g.adj[k]
			if !g.fseen[f] {
				g.fseen[f] = true
				g.fids[g.nft] = f
				g.nft += 1
			}
		}
	}
	for it in 0 ..< g.nft {
		f := g.fids[it]
		a, b, c := g.faces[3 * f], g.faces[3 * f + 1], g.faces[3 * f + 2]
		e := g.fgeom[10 * f:][:10]
		for k in 0 ..< 3 {
			e[k] = v[3 * b + k] - v[3 * a + k]
			e[3 + k] = v[3 * c + k] - v[3 * a + k]
		}
		fcross(e[0:3], e[3:6], e[6:9])
		e[9] = 1 / fmx(fdot(e[6:9], e[6:9]), 1e-20)
	}
	// Limit only the local triangles; a crossed finger must not scale down an
	// unrelated chest dent. Repeat the local bound, then certify the
	// interpolation with the same analytic oriented-area bound.
	for _ in 0 ..< 16 {
		for t in 0 ..< g.nt {
			g.scale[g.touched[t]] = 1
		}
		limited := false
		for it in 0 ..< g.nft {
			f := g.fids[it]
			s := face_scale(g, out, f)
			if s < .9999 {
				limited = true
				stats[4] = min(stats[4], f64(s))
				for k in 0 ..< 3 {
					i := g.faces[3 * f + k]
					if g.seen[i] {
						g.scale[i] = fmn(g.scale[i], s)
					}
				}
			}
		}
		if !limited {
			break
		}
		for t in 0 ..< g.nt {
			i := g.touched[t]
			for k in 0 ..< 3 {
				out[3 * i + k] *= g.scale[i]
			}
		}
	}
	final: f32 = 1
	for it in 0 ..< g.nft {
		final = fmn(final, face_scale(g, out, g.fids[it]))
	}
	stats[5] = f64(final)
	if final < 1 {
		for t in 0 ..< g.nt {
			for k in 0 ..< 3 {
				out[3 * g.touched[t] + k] *= final
			}
		}
	}
	stats[2] = f64(g.nt)
	stats[3] = f64(g.nft)
	return 0
}
