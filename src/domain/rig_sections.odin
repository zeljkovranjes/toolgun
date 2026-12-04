// Closed plane sections of the body (MeshSections) and the frontal
// silhouette (FrontSilhouette). A character registered with
// rig_sections_register answers cuts from a bounding volume hierarchy over its
// body triangles; the triangles a cut can touch are visited in the library's
// order, so the sections come out identical, only faster.
package domain

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:slice"
import "core:sync"

// A closed contour of a plane cut (MeshSections.Section).
Rig_Mesh_Section :: Rig_Section
Rig_Section :: struct {
	center:         [3]f32,
	area:           f32,
	radius:         f32,
	minimum_radius: f32,
}

@(private = "file")
Section_Node :: struct {
	lo, hi:      [3]f32,
	// Leaves: first and count into Section_Index.order; inner: left child
	// index in first (right is first + 1), count 0.
	first:       i32,
	count:       i32,
}

// The body triangles of a character with their bounds (one entry per
// triangle, in the order the library visits them).
@(private = "file")
Section_Index :: struct {
	character: ^Rig_Character,
	// Each triangle's mesh and its first index into that mesh's triangles.
	mesh:      []i32,
	corner:    []i32,
	lo, hi:    [][3]f32,
	order:     []i32,
	nodes:     [dynamic]Section_Node,
	// Welded surfaces of every mesh (rig_welded_surface), built on demand.
	// The index and everything it holds live on its own arena, on the heap,
	// whatever the registering caller's allocator: a caller's arena may be
	// gone before the index is released.
	arena:       runtime.Arena,
	allocator:   runtime.Allocator,
	welded:      [dynamic]Welded_Surface,
	visible:     [dynamic]Visibility_Cache,
	lock:        sync.Mutex,
	// The meshes as registered (rig_character_fingerprint): a character
	// whose meshes changed, or a new one at the same address, is not this one.
	fingerprint: u64,
}

@(private = "file")
Visibility_Cache :: struct {
	tolerance:  f32,
	visibility: ^Rig_Surface_Visibility,
}

@(private = "file")
Welded_Surface :: struct {
	tolerance: f32,
	surface:    ^Rig_Mesh_Part,
	adjacency:  Rig_Adjacency,
	components: []i32,
}

@(private = "file")
section_lock: sync.RW_Mutex
@(private = "file")
section_indexes: [dynamic]^Section_Index

// Builds the cut index of a character's body meshes; cuts on it are then
// fast. The character must not change until rig_sections_release, which
// frees the index.
rig_sections_register :: proc(c: ^Rig_Character) {
	rig_sections_release(c)
	index := new(Section_Index, runtime.heap_allocator())
	index.allocator = runtime.arena_allocator(&index.arena)
	context.allocator = index.allocator
	index.character = c
	index.fingerprint = rig_character_fingerprint(c)
	total := 0
	for m in c.meshes {
		if m.kind == .Body {
			total += len(m.triangles) / 3
		}
	}
	index.mesh = make([]i32, total)
	index.corner = make([]i32, total)
	index.lo = make([][3]f32, total)
	index.hi = make([][3]f32, total)
	index.order = make([]i32, total)
	k := 0
	for m, mi in c.meshes {
		if m.kind != .Body {
			continue
		}
		for t := 0; t + 2 < len(m.triangles); t += 3 {
			a, b, cc := m.vertices[m.triangles[t]], m.vertices[m.triangles[t + 1]], m.vertices[m.triangles[t + 2]]
			index.mesh[k] = i32(mi)
			index.corner[k] = i32(t)
			index.lo[k] = rig_vmin(a, rig_vmin(b, cc))
			index.hi[k] = rig_vmax(a, rig_vmax(b, cc))
			index.order[k] = i32(k)
			k += 1
		}
	}
	index.nodes = make([dynamic]Section_Node, 0, max(total / 2, 1))
	if total > 0 {
		append(&index.nodes, Section_Node{})
		build_section_node(index, 0, 0, total)
	}
	context.allocator = runtime.heap_allocator()
	sync.rw_mutex_lock(&section_lock)
	append(&section_indexes, index)
	sync.rw_mutex_unlock(&section_lock)
}

// Drops and frees a character's cut index (rig_sections_register).
rig_sections_release :: proc(c: ^Rig_Character) {
	sync.rw_mutex_lock(&section_lock)
	defer sync.rw_mutex_unlock(&section_lock)
	for index, i in section_indexes {
		if index.character == c {
			unordered_remove(&section_indexes, i)
			runtime.arena_destroy(&index.arena)
			free(index, runtime.heap_allocator())
			return
		}
	}
}

@(private = "file")
build_section_node :: proc(index: ^Section_Index, node, first, count: int) {
	lo := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
	hi := -lo
	for i in first ..< first + count {
		t := index.order[i]
		lo = rig_vmin(lo, index.lo[t])
		hi = rig_vmax(hi, index.hi[t])
	}
	if count <= 8 {
		index.nodes[node] = {lo, hi, i32(first), i32(count)}
		return
	}
	extent := hi - lo
	axis := extent.x > extent.y ? (extent.x > extent.z ? 0 : 2) : (extent.y > extent.z ? 1 : 2)
	Sort :: struct {
		index: ^Section_Index,
		axis:  int,
	}
	context.user_ptr = &Sort{index, axis}
	half := count / 2
	slice.sort_by(index.order[first:first + count], proc(a, b: i32) -> bool {
		s := (^Sort)(context.user_ptr)
		return s.index.lo[a][s.axis] + s.index.hi[a][s.axis] < s.index.lo[b][s.axis] + s.index.hi[b][s.axis]
	})
	left := len(index.nodes)
	append(&index.nodes, Section_Node{}, Section_Node{})
	index.nodes[node] = {lo, hi, i32(left), 0}
	build_section_node(index, left, first, half)
	build_section_node(index, left + 1, first + half, count - half)
}

@(private = "file")
find_section_index :: proc(c: ^Rig_Character) -> ^Section_Index {
	sync.rw_mutex_shared_lock(&section_lock)
	defer sync.rw_mutex_shared_unlock(&section_lock)
	for index in section_indexes {
		if index.character == c && index.fingerprint == rig_character_fingerprint(c) {
			return index
		}
	}
	return nil
}

// The triangles a plane cut within reach can touch, in the library's order.
@(private = "file")
section_candidates :: proc(index: ^Section_Index, origin, normal: [3]f32, reach: f32) -> []i32 {
	found := make([dynamic]i32, 0, 256, context.temp_allocator)
	stack: [128]i32
	top := 0
	if len(index.nodes) > 0 {
		stack[0] = 0
		top = 1
	}
	reach_sq := reach * reach
	for top > 0 {
		top -= 1
		node := index.nodes[stack[top]]
		// The box must straddle the plane and come within reach.
		center := (node.lo + node.hi) * 0.5
		half := (node.hi - node.lo) * 0.5
		distance := rig_dot(center - origin, normal)
		spread := abs(normal.x) * half.x + abs(normal.y) * half.y + abs(normal.z) * half.z
		margin := spread * 1e-4 + 1e-6
		if distance - spread > margin || distance + spread < -margin {
			continue
		}
		if rig_distance_sq(origin, rig_vclamp(origin, node.lo, node.hi)) > reach_sq {
			continue
		}
		if node.count > 0 {
			for i in node.first ..< node.first + node.count {
				append(&found, index.order[i])
			}
		} else if top + 2 <= len(stack) {
			stack[top] = node.first
			stack[top + 1] = node.first + 1
			top += 2
		}
	}
	slice.sort(found[:])
	return found[:]
}

// MeshSections.Cut: the closed contours where a plane through origin crosses
// the body meshes, within reach of origin, joining crossing points closer
// than tolerance. Each section's center is its area centroid.
rig_mesh_sections_cut :: proc(character: ^Rig_Character, origin, normal_in: [3]f32, reach, tolerance: f32, allocator := context.allocator) -> []Rig_Section {
	normal := rig_normalize(normal_in)
	u := rig_normalize(rig_cross(normal, abs(normal.z) > 0.9 ? [3]f32{0, 1, 0} : [3]f32{0, 0, 1}))
	v := rig_cross(normal, u)
	Cut :: struct {
		points:    [dynamic][2]f32,
		edges:     [dynamic][2]i32,
		edge_seen: map[u64]bool,
		cells:     map[[2]i32][dynamic]i32,
		origin:    [3]f32,
		u, v:      [3]f32,
		tolerance: f32,
	}
	cut := Cut {
		points    = make([dynamic][2]f32, 0, 256, context.temp_allocator),
		edges     = make([dynamic][2]i32, 0, 256, context.temp_allocator),
		edge_seen = make(map[u64]bool, 256, context.temp_allocator),
		cells     = make(map[[2]i32][dynamic]i32, 256, context.temp_allocator),
		origin    = origin,
		u         = u,
		v         = v,
		tolerance = tolerance,
	}
	node_of :: proc(c: ^Cut, position: [3]f32) -> i32 {
		delta := position - c.origin
		p := [2]f32{rig_dot(delta, c.u), rig_dot(delta, c.v)}
		x := i32(math.floor(p.x / c.tolerance))
		y := i32(math.floor(p.y / c.tolerance))
		t2 := c.tolerance * c.tolerance
		for i in i32(-1) ..= 1 {
			for j in i32(-1) ..= 1 {
				if nearby, ok := c.cells[{x + i, y + j}]; ok {
					for n in nearby {
						d := c.points[n] - p
						if d.x * d.x + d.y * d.y <= t2 {
							return n
						}
					}
				}
			}
		}
		index := i32(len(c.points))
		append(&c.points, p)
		bucket, found := &c.cells[{x, y}]
		if !found {
			c.cells[{x, y}] = make([dynamic]i32, 0, 2, context.temp_allocator)
			bucket = &c.cells[{x, y}]
		}
		append(bucket, index)
		return index
	}
	triangle :: proc(c: ^Cut, a0, b0, c0: [3]f32, origin, normal: [3]f32, reach: f32) {
		points := [3][3]f32{a0, b0, c0}
		crossings: [3][3]f32
		count := 0
		for e in 0 ..< 3 {
			a, b := points[e], points[(e + 1) % 3]
			da, db := rig_dot(a - origin, normal), rig_dot(b - origin, normal)
			if (da <= 0 && db > 0) || (db <= 0 && da > 0) {
				crossings[count] = rig_lerp(a, b, da / (da - db))
				count += 1
			}
		}
		if count != 2 || rig_distance(crossings[0], origin) > reach || rig_distance(crossings[1], origin) > reach {
			return
		}
		first, second := node_of(c, crossings[0]), node_of(c, crossings[1])
		if first != second {
			lo, hi := min(first, second), max(first, second)
			key := u64(u32(lo)) << 32 | u64(u32(hi))
			if !(key in c.edge_seen) {
				c.edge_seen[key] = true
				append(&c.edges, [2]i32{lo, hi})
			}
		}
	}
	if index := find_section_index(character); index != nil {
		for t in section_candidates(index, origin, normal, reach) {
			m := character.meshes[index.mesh[t]]
			k := index.corner[t]
			triangle(&cut, m.vertices[m.triangles[k]], m.vertices[m.triangles[k + 1]], m.vertices[m.triangles[k + 2]], origin, normal, reach)
		}
	} else {
		for m in character.meshes {
			if m.kind != .Body {
				continue
			}
			for t := 0; t + 2 < len(m.triangles); t += 3 {
				triangle(&cut, m.vertices[m.triangles[t]], m.vertices[m.triangles[t + 1]], m.vertices[m.triangles[t + 2]], origin, normal, reach)
			}
		}
	}
	n := len(cut.points)
	// Neighbours in the order the library's edge set yields them.
	offsets := make([]i32, n + 1, context.temp_allocator)
	for e in cut.edges {
		offsets[e[0] + 1] += 1
		offsets[e[1] + 1] += 1
	}
	for i in 0 ..< n {
		offsets[i + 1] += offsets[i]
	}
	items := make([]i32, len(cut.edges) * 2, context.temp_allocator)
	cursor := make([]i32, n, context.temp_allocator)
	copy(cursor, offsets[:n])
	for e in cut.edges {
		items[cursor[e[0]]] = e[1]
		cursor[e[0]] += 1
		items[cursor[e[1]]] = e[0]
		cursor[e[1]] += 1
	}
	sections := make([dynamic]Rig_Section, 0, 8, allocator)
	seen := make([]bool, n, context.temp_allocator)
	queue := make([dynamic]i32, 0, 64, context.temp_allocator)
	polygon := make([dynamic][2]f32, 0, 64, context.temp_allocator)
	for start in 0 ..< n {
		if seen[start] {
			continue
		}
		clear(&queue)
		append(&queue, i32(start))
		seen[start] = true
		valid := true
		for head := 0; head < len(queue); head += 1 {
			p := queue[head]
			if offsets[p + 1] - offsets[p] != 2 {
				valid = false
			}
			for next in items[offsets[p]:offsets[p + 1]] {
				if !seen[next] {
					seen[next] = true
					append(&queue, next)
				}
			}
		}
		component_size := len(queue)
		if component_size < 6 || !valid {
			continue
		}
		clear(&polygon)
		previous, current := i32(-1), i32(start)
		for {
			append(&polygon, cut.points[current])
			around := items[offsets[current]:offsets[current + 1]]
			next := around[0] != previous ? around[0] : around[1]
			previous = current
			current = next
			if current == i32(start) || len(polygon) > component_size {
				break
			}
		}
		if current != i32(start) || len(polygon) != component_size {
			continue
		}
		twice_area: f32 = 0
		weighted: [2]f32
		for i in 0 ..< len(polygon) {
			a, b := polygon[i], polygon[(i + 1) % len(polygon)]
			c := a.x * b.y - b.x * a.y
			twice_area += c
			weighted += (a + b) * c
		}
		if abs(twice_area) < tolerance * tolerance {
			continue
		}
		center := weighted / (3 * twice_area)
		radius: f32 = 0
		for p in polygon {
			d := p - center
			radius = max(radius, math.sqrt(d.x * d.x + d.y * d.y))
		}
		minimum := math.INF_F32
		for i in 0 ..< len(polygon) {
			a, b := polygon[i], polygon[(i + 1) % len(polygon)]
			ab := b - a
			t := rig_clamp(((center - a).x * ab.x + (center - a).y * ab.y) / max(ab.x * ab.x + ab.y * ab.y, 1e-12), 0, 1)
			d := center - (a + ab * t)
			minimum = min(minimum, math.sqrt(d.x * d.x + d.y * d.y))
		}
		append(&sections, Rig_Section{origin + u * center.x + v * center.y, abs(twice_area) * 0.5, radius, minimum})
	}
	return sections[:]
}

// The section nearest a point, ok false for none (MinBy distance).
rig_section_nearest :: proc(sections: []Rig_Section, p: [3]f32) -> (best: Rig_Section, ok: bool) {
	distance := math.INF_F32
	for s in sections {
		d := rig_distance(s.center, p)
		if d < distance {
			distance = d
			best = s
			ok = true
		}
	}
	return
}

// Frontal occupancy of a window of the character (FrontSilhouette).
Rig_Silhouette :: struct {
	filled:        []bool,
	near, far:     []f32,
	columns, rows: int,
	left, bottom:  f32,
	cell:          f32,
}

rig_silhouette_make :: proc(meshes: []Rig_Mesh_Part, left, bottom, width, tall, cell: f32, allocator := context.allocator) -> Rig_Silhouette {
	s := Rig_Silhouette {
		left    = left,
		bottom  = bottom,
		cell    = cell,
		columns = int(math.ceil(width / cell)) + 2,
		rows    = int(math.ceil(tall / cell)) + 2,
	}
	n := s.columns * s.rows
	s.filled = make([]bool, n, allocator)
	s.near = make([]f32, n, allocator)
	s.far = make([]f32, n, allocator)
	slice.fill(s.near, math.INF_F32)
	slice.fill(s.far, math.NEG_INF_F32)
	right := left + f32(s.columns) * cell
	top := bottom + f32(s.rows) * cell
	for mesh in meshes {
		for t := 0; t + 2 < len(mesh.triangles); t += 3 {
			a, b, c := mesh.vertices[mesh.triangles[t]], mesh.vertices[mesh.triangles[t + 1]], mesh.vertices[mesh.triangles[t + 2]]
			low := rig_vmin(a, rig_vmin(b, c))
			high := rig_vmax(a, rig_vmax(b, c))
			if high.x < left || low.x > right || high.y < bottom || low.y > top {
				continue
			}
			divisions := clamp(int(math.ceil(max(high.x - low.x, high.y - low.y) / (cell * 0.5))), 1, 256)
			for u in 0 ..= divisions {
				for v in 0 ..= divisions - u {
					p := a + (b - a) * (f32(u) / f32(divisions)) + (c - a) * (f32(v) / f32(divisions))
					x, y := rig_silhouette_column(s, p.x), rig_silhouette_row(s, p.y)
					if x < 0 || y < 0 || x >= s.columns || y >= s.rows {
						continue
					}
					i := x + s.columns * y
					s.filled[i] = true
					s.near[i] = min(s.near[i], p.z)
					s.far[i] = max(s.far[i], p.z)
				}
			}
		}
	}
	return s
}

rig_silhouette_column :: #force_inline proc(s: Rig_Silhouette, x: f32) -> int {
	return int(math.floor((x - s.left) / s.cell))
}

rig_silhouette_row :: #force_inline proc(s: Rig_Silhouette, y: f32) -> int {
	return int(math.floor((y - s.bottom) / s.cell))
}

rig_silhouette_filled :: #force_inline proc(s: Rig_Silhouette, x, y: int) -> bool {
	return x >= 0 && y >= 0 && x < s.columns && y < s.rows && s.filled[x + s.columns * y]
}

rig_silhouette_inside :: proc(s: Rig_Silhouette, p: [2]f32) -> bool {
	return rig_silhouette_filled(s, rig_silhouette_column(s, p.x), rig_silhouette_row(s, p.y))
}

// The middle of the surface's depth range at a point, ok false where empty.
rig_silhouette_depth :: proc(s: Rig_Silhouette, p: [2]f32) -> (depth: f32, ok: bool) {
	x, y := rig_silhouette_column(s, p.x), rig_silhouette_row(s, p.y)
	if !rig_silhouette_filled(s, x, y) {
		return 0, false
	}
	i := x + s.columns * y
	return (s.near[i] + s.far[i]) * 0.5, true
}

// The length of a straight path that crosses open space inside the window.
rig_silhouette_open_length :: proc(s: Rig_Silhouette, from, to: [2]f32) -> f32 {
	d := to - from
	length := math.sqrt(d.x * d.x + d.y * d.y)
	samples := int(math.ceil(length / (s.cell * 0.5)))
	if samples < 2 {
		return 0
	}
	open := 0
	for i in 1 ..< samples {
		t := f32(i) / f32(samples)
		// Vector2.Lerp: a fused multiply-add per component, as .NET 10 does.
		p := [2]f32{intrinsics.fused_mul_add(from.x, 1 - t, to.x * t), intrinsics.fused_mul_add(from.y, 1 - t, to.y * t)}
		x, y := rig_silhouette_column(s, p.x), rig_silhouette_row(s, p.y)
		if x >= 0 && y >= 0 && x < s.columns && y < s.rows && !s.filled[x + s.columns * y] {
			open += 1
		}
	}
	return length * f32(open) / f32(samples)
}

// Connected sets of member cells in scan order (FrontSilhouette.Regions);
// member is computed for every cell first.
rig_silhouette_regions :: proc(s: Rig_Silhouette, member: []bool, allocator := context.allocator) -> [][dynamic]i32 {
	n := s.columns * s.rows
	seen := make([]bool, n, context.temp_allocator)
	regions := make([dynamic][dynamic]i32, 0, 8, allocator)
	queue := make([dynamic]i32, 0, 64, context.temp_allocator)
	for start in 0 ..< n {
		if !member[start] || seen[start] {
			continue
		}
		component := make([dynamic]i32, 0, 16, allocator)
		clear(&queue)
		append(&queue, i32(start))
		seen[start] = true
		for head := 0; head < len(queue); head += 1 {
			i := queue[head]
			append(&component, i)
			x, y := int(i) % s.columns, int(i) / s.columns
			for d in ([4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) {
				px, py := x + d.x, y + d.y
				if px < 0 || py < 0 || px >= s.columns || py >= s.rows {
					continue
				}
				k := px + s.columns * py
				if !member[k] || seen[k] {
					continue
				}
				seen[k] = true
				append(&queue, i32(k))
			}
		}
		append(&regions, component)
	}
	return regions[:]
}

// Every mesh of a character merged into one (Geometry.Merge) with its vertex
// adjacency welded at tolerance (Geometry.Neighbors). Cached for a registered
// character, else built in the temp allocator.
rig_welded_surface :: proc(c: ^Rig_Character, tolerance: f32, body_only := true) -> (surface: ^Rig_Mesh_Part, adjacency: Rig_Adjacency) {
	index := find_section_index(c)
	if index == nil || !body_only {
		surface = new(Rig_Mesh_Part, context.temp_allocator)
		surface^ = rig_merge(body_only ? rig_body_meshes(c, context.temp_allocator) : c.meshes, context.temp_allocator)
		return surface, rig_neighbors(surface^, tolerance, context.temp_allocator)
	}
	sync.mutex_lock(&index.lock)
	defer sync.mutex_unlock(&index.lock)
	for w in index.welded {
		if w.tolerance == tolerance {
			return w.surface, w.adjacency
		}
	}
	context.allocator = index.allocator
	surface = new(Rig_Mesh_Part)
	surface^ = rig_merge(rig_body_meshes(c, context.temp_allocator))
	adjacency = rig_neighbors(surface^, tolerance)
	append(&index.welded, Welded_Surface{tolerance, surface, adjacency, nil})
	return
}

// SurfaceVisibility of a character's body meshes at a tolerance, cached for
// a registered character, else built in the temp allocator.
rig_body_visibility :: proc(c: ^Rig_Character, tolerance: f32 = 0) -> ^Rig_Surface_Visibility {
	index := find_section_index(c)
	if index == nil {
		return rig_surface_visibility_make(rig_body_meshes(c, context.temp_allocator), tolerance, context.temp_allocator)
	}
	sync.mutex_lock(&index.lock)
	defer sync.mutex_unlock(&index.lock)
	for v in index.visible {
		if v.tolerance == tolerance {
			return v.visibility
		}
	}
	visibility := rig_surface_visibility_make(rig_body_meshes(c, context.temp_allocator), tolerance, index.allocator)
	append(&index.visible, Visibility_Cache{tolerance, visibility})
	return visibility
}

// Components of a welded surface's adjacency (rig_welded_surface), cached
// with it for a registered character.
rig_welded_components :: proc(c: ^Rig_Character, adjacency: Rig_Adjacency) -> []i32 {
	index := find_section_index(c)
	if index != nil {
		sync.mutex_lock(&index.lock)
		defer sync.mutex_unlock(&index.lock)
		for &w in index.welded {
			if raw_data(w.adjacency.items) == raw_data(adjacency.items) {
				if w.components == nil {
					w.components = rig_components(adjacency, index.allocator)
				}
				return w.components
			}
		}
	}
	return rig_components(adjacency, context.temp_allocator)
}
