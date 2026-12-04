// Volume, view and visibility evidence (VolumeEvidence, MultiViewEvidence,
// SurfaceVisibility).
package domain

import "core:c/libc"
import "core:math"
import "core:slice"

// VolumeEvidence: conservative triangle voxelization, exterior flood fill and
// interior clearance. ok false when the proportions exceed the humanoid
// volume limit (the library throws).
rig_volume_make :: proc(meshes: []Rig_Mesh_Part, resolution := 64, allocator := context.allocator) -> (volume: ^Rig_Volume_Evidence, ok: bool) {
	lo := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
	hi := -lo
	for m in meshes {
		for p in m.vertices {
			lo = rig_vmin(lo, p)
			hi = rig_vmax(hi, p)
		}
	}
	v := new(Rig_Volume_Evidence, allocator)
	v.cell_size = max((hi - lo).y / f32(resolution), 0.001)
	v.origin = lo - [3]f32{1, 1, 1} * v.cell_size * 2
	v.nx = int(math.ceil((hi.x - lo.x) / v.cell_size)) + 5
	v.ny = resolution + 5
	v.nz = int(math.ceil((hi.z - lo.z) / v.cell_size)) + 5
	if i64(v.nx) * i64(v.ny) * i64(v.nz) > 2_000_000 {
		return nil, false
	}
	n := v.nx * v.ny * v.nz
	v.cells = make([]u8, n, allocator)
	v.clearance = make([]i16, n, allocator)
	Raster :: struct {
		v:      ^Rig_Volume_Evidence,
		meshes: []Rig_Mesh_Part,
		starts: []int,
	}
	// Triangles in chunks over the workers; every cell a triangle touches
	// becomes 1, whoever writes it.
	triangles := 0
	starts := make([]int, len(meshes) + 1, context.temp_allocator)
	for m, i in meshes {
		starts[i] = triangles
		triangles += len(m.triangles) / 3
	}
	starts[len(meshes)] = triangles
	raster := Raster{v, meshes, starts}
	CHUNK :: 4096
	rig_parallel_for((triangles + CHUNK - 1) / CHUNK, rig_work_workers(triangles * 2), &raster, proc(data: rawptr, worker, item: int) {
		r := (^Raster)(data)
		first, last := item * CHUNK, min((item + 1) * CHUNK, r.starts[len(r.starts) - 1])
		m := 0
		for r.starts[m + 1] <= first {
			m += 1
		}
		for t in first ..< last {
			for r.starts[m + 1] <= t {
				m += 1
			}
			mesh := r.meshes[m]
			k := (t - r.starts[m]) * 3
			a, b, c := mesh.vertices[mesh.triangles[k]], mesh.vertices[mesh.triangles[k + 1]], mesh.vertices[mesh.triangles[k + 2]]
			longest := max(rig_distance(a, b), max(rig_distance(a, c), rig_distance(b, c)))
			divisions := clamp(int(math.ceil(longest / (r.v.cell_size * 0.45))), 1, 512)
			for u in 0 ..= divisions {
				for w in 0 ..= divisions - u {
					index := rig_volume_index(r.v, a + (b - a) * (f32(u) / f32(divisions)) + (c - a) * (f32(w) / f32(divisions)))
					if index >= 0 {
						r.v.cells[index] = 1
					}
				}
			}
		}
	})
	queue := make([dynamic]i32, 0, n / 4, context.temp_allocator)
	append(&queue, 0)
	v.cells[0] = 3
	for head := 0; head < len(queue); head += 1 {
		current := int(queue[head])
		neighbors, count := volume_adjacent(v, current)
		for k in 0 ..< count {
			next := neighbors[k]
			if v.cells[next] == 0 {
				v.cells[next] = 3
				append(&queue, i32(next))
			}
		}
	}
	clear(&queue)
	interior := 0
	for i in 0 ..< n {
		if v.cells[i] == 0 {
			v.cells[i] = 2
			interior += 1
			v.clearance[i] = max(i16)
		} else if v.cells[i] == 1 {
			append(&queue, i32(i))
		}
	}
	v.interior_cells = interior
	for head := 0; head < len(queue); head += 1 {
		current := int(queue[head])
		neighbors, count := volume_adjacent(v, current)
		for k in 0 ..< count {
			next := neighbors[k]
			if v.cells[next] == 2 && i32(v.clearance[next]) > i32(v.clearance[current]) + 1 {
				v.clearance[next] = v.clearance[current] + 1
				append(&queue, i32(next))
			}
		}
	}
	return v, true
}

@(private = "file")
volume_adjacent :: #force_inline proc(v: ^Rig_Volume_Evidence, index: int) -> (out: [6]int, count: int) {
	x, y, z := index % v.nx, index / v.nx % v.ny, index / (v.nx * v.ny)
	if x > 0 {out[count] = index - 1; count += 1}
	if x < v.nx - 1 {out[count] = index + 1; count += 1}
	if y > 0 {out[count] = index - v.nx; count += 1}
	if y < v.ny - 1 {out[count] = index + v.nx; count += 1}
	if z > 0 {out[count] = index - v.nx * v.ny; count += 1}
	if z < v.nz - 1 {out[count] = index + v.nx * v.ny; count += 1}
	return
}

rig_volume_index :: #force_inline proc "contextless" (v: ^Rig_Volume_Evidence, p: [3]f32) -> int {
	q := (p - v.origin) / v.cell_size
	x, y, z := int(math.floor(q.x)), int(math.floor(q.y)), int(math.floor(q.z))
	return x < 0 || y < 0 || z < 0 || x >= v.nx || y >= v.ny || z >= v.nz ? -1 : x + v.nx * (y + v.ny * z)
}

rig_volume_contains :: #force_inline proc "contextless" (v: ^Rig_Volume_Evidence, p: [3]f32) -> bool {
	i := rig_volume_index(v, p)
	return i >= 0 && (v.cells[i] == 1 || v.cells[i] == 2)
}

// The length of a straight path that crosses air (ExteriorLength).
rig_volume_exterior_length :: proc "contextless" (v: ^Rig_Volume_Evidence, start, end: [3]f32) -> f32 {
	length := rig_distance(start, end)
	samples := max(1, int(math.ceil(length / (v.cell_size * 0.5))))
	outside := 0
	for i in 0 ..< samples {
		if !rig_volume_contains(v, rig_lerp(start, end, (f32(i) + 0.5) / f32(samples))) {
			outside += 1
		}
	}
	return length * f32(outside) / f32(samples)
}

rig_volume_clearance :: proc "contextless" (v: ^Rig_Volume_Evidence, p: [3]f32) -> f32 {
	i := rig_volume_index(v, p)
	return i >= 0 && v.cells[i] == 2 ? f32(v.clearance[i]) * v.cell_size : 0
}

// The deepest interior point near seed (VolumeEvidence.Refine).
rig_volume_refine :: proc(v: ^Rig_Volume_Evidence, seed: [3]f32, radius: f32) -> [3]f32 {
	best := seed
	best_score := rig_volume_contains(v, seed) ? rig_volume_clearance(v, seed) : -radius * 3
	steps := int(math.ceil(radius / v.cell_size))
	for x in -steps ..= steps {
		for y in -steps ..= steps {
			for z in -steps ..= steps {
				p := seed + [3]f32{f32(x), f32(y), f32(z)} * v.cell_size
				distance := rig_distance(p, seed)
				if distance > radius || !rig_volume_contains(v, p) {
					continue
				}
				score := rig_volume_clearance(v, p) - distance * 0.8
				if score > best_score {
					best_score = score
					best = p
				}
			}
		}
	}
	return best
}

// MultiViewEvidence: six orthographic depth envelopes of the body.
rig_views_make :: proc(vertices: [][3]f32, height: f32, allocator := context.allocator) -> ^Rig_Multi_View_Evidence {
	e := new(Rig_Multi_View_Evidence, allocator)
	e.cell = height / 48
	ANGLES :: [6]f32{0, 180, 90, -90, 45, -45}
	e.views = make([]Rig_View, 6, allocator)
	for angle, k in ANGLES {
		lateral := [3]f32{libc.cos(angle * math.PI / 180), 0, libc.sin(angle * math.PI / 180)}
		depth := rig_cross(lateral, {0, 1, 0})
		pixels := make(map[[2]i32]Rig_View_Range, 1024, allocator)
		for p in vertices {
			key := [2]i32{i32(math.floor(rig_dot(p, lateral) / e.cell)), i32(math.floor(p.y / e.cell))}
			d := rig_dot(p, depth)
			old, found := pixels[key]
			if !found {
				old = {d, d}
			}
			pixels[key] = {min(old.min, d), max(old.max, d)}
		}
		e.views[k] = {lateral, pixels}
	}
	return e
}

// The share of views whose envelope supports a point (Agreement).
rig_views_agreement :: proc(e: ^Rig_Multi_View_Evidence, point: [3]f32) -> f32 {
	votes := 0
	for view in e.views {
		x := i32(math.floor(rig_dot(point, view.lateral) / e.cell))
		y := i32(math.floor(point.y / e.cell))
		depth := rig_dot(point, rig_cross(view.lateral, {0, 1, 0}))
		supported := false
		for dx in i32(-1) ..= 1 {
			for dy in i32(-1) ..= 1 {
				if r, ok := view.pixels[{x + dx, y + dy}]; ok && depth >= r.min - e.cell && depth <= r.max + e.cell {
					supported = true
				}
			}
		}
		if supported {
			votes += 1
		}
	}
	return f32(votes) / f32(len(e.views))
}

// Triangle occlusion and per-shell ray containment (SurfaceVisibility).
Rig_Surface_Visibility :: struct {
	a, b, c:   [][3]f32,
	component: []i32,
	nodes:     []Rig_Visibility_Node,
}

Rig_Visibility_Node :: struct {
	lo, hi: [3]f32,
	// Leaves: start and count into the faces; inner: count 0, left child in
	// start, right child start + 1.
	start:  i32,
	count:  i32,
}

// Builds the visibility structure of meshes; a tolerance of 0 welds
// coincident points at a millionth of the model's extent.
rig_surface_visibility_make :: proc(meshes: []Rig_Mesh_Part, tolerance: f32 = 0, allocator := context.allocator) -> ^Rig_Surface_Visibility {
	merged := rig_merge(meshes, context.temp_allocator)
	tol := tolerance
	if tol <= 0 && len(merged.vertices) > 0 {
		lo, hi := merged.vertices[0], merged.vertices[0]
		for p in merged.vertices {
			lo = rig_vmin(lo, p)
			hi = rig_vmax(hi, p)
		}
		size := hi - lo
		tol = max(size.x, max(size.y, size.z)) * 1e-6
	}
	components := rig_components(rig_neighbors(merged, tol, context.temp_allocator), context.temp_allocator)
	n := len(merged.triangles) / 3
	s := new(Rig_Surface_Visibility, allocator)
	s.a = make([][3]f32, n, allocator)
	s.b = make([][3]f32, n, allocator)
	s.c = make([][3]f32, n, allocator)
	s.component = make([]i32, n, allocator)
	order := make([]i32, n, context.temp_allocator)
	centers := make([][3]f32, n, context.temp_allocator)
	for t in 0 ..< n {
		order[t] = i32(t)
		pa, pb, pc := merged.vertices[merged.triangles[t * 3]], merged.vertices[merged.triangles[t * 3 + 1]], merged.vertices[merged.triangles[t * 3 + 2]]
		centers[t] = (pa + pb + pc) / 3
	}
	nodes := make([dynamic]Rig_Visibility_Node, 0, max(n / 4, 1), allocator)
	Build :: struct {
		merged:  ^Rig_Mesh_Part,
		order:   []i32,
		centers: [][3]f32,
		nodes:   ^[dynamic]Rig_Visibility_Node,
	}
	build :: proc(b: ^Build, node, start, count: int) {
		lo := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
		hi := -lo
		for i in start ..< start + count {
			t := int(b.order[i])
			for k in 0 ..< 3 {
				p := b.merged.vertices[b.merged.triangles[t * 3 + k]]
				lo = rig_vmin(lo, p)
				hi = rig_vmax(hi, p)
			}
		}
		if count <= 8 {
			b.nodes[node] = {lo, hi, i32(start), i32(count)}
			return
		}
		extent := hi - lo
		axis := extent.x > extent.y ? (extent.x > extent.z ? 0 : 2) : (extent.y > extent.z ? 1 : 2)
		Key :: struct {
			centers: [][3]f32,
			axis:    int,
		}
		context.user_ptr = &Key{b.centers, axis}
		slice.sort_by(b.order[start:start + count], proc(x, y: i32) -> bool {
			k := (^Key)(context.user_ptr)
			return k.centers[x][k.axis] < k.centers[y][k.axis]
		})
		half := count / 2
		left := len(b.nodes)
		append(b.nodes, Rig_Visibility_Node{}, Rig_Visibility_Node{})
		b.nodes[node] = {lo, hi, i32(left), 0}
		build(b, left, start, half)
		build(b, left + 1, start + half, count - half)
	}
	if n > 0 {
		append(&nodes, Rig_Visibility_Node{})
		b := Build{&merged, order, centers, &nodes}
		build(&b, 0, 0, n)
	}
	for t, i in order {
		s.a[i] = merged.vertices[merged.triangles[t * 3]]
		s.b[i] = merged.vertices[merged.triangles[t * 3 + 1]]
		s.c[i] = merged.vertices[merged.triangles[t * 3 + 2]]
		s.component[i] = components[merged.triangles[t * 3]]
	}
	s.nodes = nodes[:]
	return s
}

@(private = "file")
visibility_box :: #force_inline proc "contextless" (node: Rig_Visibility_Node, start, direction: [3]f32, lo, hi: f32) -> bool {
	near, far := lo, hi
	for axis in 0 ..< 3 {
		o, d := start[axis], direction[axis]
		if abs(d) < 1e-12 {
			if o < node.lo[axis] || o > node.hi[axis] {
				return false
			}
			continue
		}
		a, b := (node.lo[axis] - o) / d, (node.hi[axis] - o) / d
		if a > b {
			a, b = b, a
		}
		near = max(near, a)
		far = min(far, b)
		if near > far {
			return false
		}
	}
	return true
}

@(private = "file")
visibility_hit :: #force_inline proc "contextless" (s: ^Rig_Surface_Visibility, f: int, start, direction: [3]f32, lo, hi: f32) -> (t: f64, ok: bool) {
	ab := s.b[f] - s.a[f]
	ac := s.c[f] - s.a[f]
	p := rig_cross(direction, ac)
	det := f64(rig_dot(ab, p))
	if abs(det) < 1e-12 {
		return 0, false
	}
	offset := start - s.a[f]
	u := f64(rig_dot(offset, p)) / det
	if u < -1e-6 || u > 1 + 1e-6 {
		return 0, false
	}
	q := rig_cross(offset, ab)
	v := f64(rig_dot(direction, q)) / det
	if v < -1e-6 || u + v > 1 + 1e-6 {
		return 0, false
	}
	t = f64(rig_dot(ac, q)) / det
	return t, t > f64(lo) && t < f64(hi)
}

// Inside any closed shell: an odd count of distinct crossings along a fixed
// ray, counted per shell so overlapping shells form a union.
rig_surface_visibility_contains :: proc(s: ^Rig_Surface_Visibility, point: [3]f32, tolerance: f32) -> bool {
	if len(s.nodes) == 0 {
		return false
	}
	direction := rig_normalize([3]f32{0.9137, 0.3271, 0.2423})
	Hit :: struct {
		component: i32,
		t:         f64,
	}
	hits := make([dynamic]Hit, 0, 16, context.temp_allocator)
	stack: [64]i32
	top := 1
	for top > 0 {
		top -= 1
		node := s.nodes[stack[top]]
		if !visibility_box(node, point, direction, tolerance, math.INF_F32) {
			continue
		}
		if node.count == 0 {
			stack[top], stack[top + 1] = node.start + 1, node.start
			top += 2
			continue
		}
		for f in node.start ..< node.start + node.count {
			if t, ok := visibility_hit(s, int(f), point, direction, tolerance, math.INF_F32); ok {
				append(&hits, Hit{s.component[f], t})
			}
		}
	}
	slice.sort_by(hits[:], proc(a, b: Hit) -> bool {
		return a.component < b.component || a.component == b.component && a.t < b.t
	})
	for i := 0; i < len(hits); {
		j := i
		count := 0
		last := math.NEG_INF_F64
		for j < len(hits) && hits[j].component == hits[i].component {
			if hits[j].t - last > f64(tolerance) {
				count += 1
				last = hits[j].t
			}
			j += 1
		}
		if count % 2 == 1 {
			return true
		}
		i = j
	}
	return false
}

// Whether a straight path crosses the surface, or leaves every shell at its
// middle.
rig_surface_visibility_blocked :: proc(s: ^Rig_Surface_Visibility, start, end: [3]f32, tolerance: f32) -> bool {
	direction := end - start
	length := rig_length(direction)
	if length <= 2 * tolerance {
		return false
	}
	lo := tolerance / length
	hi := 1 - lo
	if len(s.nodes) > 0 {
		stack: [64]i32
		top := 1
		for top > 0 {
			top -= 1
			node := s.nodes[stack[top]]
			if !visibility_box(node, start, direction, lo, hi) {
				continue
			}
			if node.count == 0 {
				stack[top], stack[top + 1] = node.start + 1, node.start
				top += 2
				continue
			}
			for f in node.start ..< node.start + node.count {
				if _, ok := visibility_hit(s, int(f), start, direction, lo, hi); ok {
					return true
				}
			}
		}
	}
	return !rig_surface_visibility_contains(s, (start + end) * 0.5, tolerance)
}

// Whether any triangle lies within distance of a point.
rig_surface_visibility_near_surface :: proc(s: ^Rig_Surface_Visibility, point: [3]f32, distance: f32) -> bool {
	if !rig_finite(point) || !rig_finite_f(distance) || distance < 0 || len(s.nodes) == 0 {
		return false
	}
	squared := distance * distance
	stack: [64]i32
	top := 1
	for top > 0 {
		top -= 1
		node := s.nodes[stack[top]]
		if rig_distance_sq(point, rig_vclamp(point, node.lo, node.hi)) > squared {
			continue
		}
		if node.count == 0 {
			stack[top], stack[top + 1] = node.start + 1, node.start
			top += 2
			continue
		}
		for f in node.start ..< node.start + node.count {
			if rig_distance_sq(point, rig_closest_on_triangle(point, s.a[f], s.b[f], s.c[f])) <= squared {
				return true
			}
		}
	}
	return false
}

rig_closest_on_triangle :: proc "contextless" (point, a, b, c: [3]f32) -> [3]f32 {
	normal := rig_cross(b - a, c - a)
	area := rig_length_sq(normal)
	if area > 1e-20 {
		projected := point - normal * (rig_dot(point - a, normal) / area)
		if rig_dot(rig_cross(b - a, projected - a), normal) >= 0 && rig_dot(rig_cross(c - b, projected - b), normal) >= 0 && rig_dot(rig_cross(a - c, projected - c), normal) >= 0 {
			return projected
		}
	}
	nearest := rig_closest_on_segment(point, a, b)
	bc := rig_closest_on_segment(point, b, c)
	ca := rig_closest_on_segment(point, c, a)
	if rig_distance_sq(point, bc) < rig_distance_sq(point, nearest) {
		nearest = bc
	}
	if rig_distance_sq(point, ca) < rig_distance_sq(point, nearest) {
		nearest = ca
	}
	return nearest
}
