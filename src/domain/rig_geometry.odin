// Shared helpers of the rigger: the library's Geometry, the character's
// bounds and checks (ImportedCharacter), Anatomy's landmark book-keeping,
// JointProfile.At, quantiles and the worker pool (RigWork).
package domain

import "base:runtime"
import "core:math"
import "core:slice"
import "core:sync"
import "core:thread"

// Vertex adjacency in one block: the neighbours of v are
// items[offsets[v]:offsets[v+1]], in the order the library's hash sets keep
// them (first seen first).
Rig_Adjacency :: struct {
	offsets: []i32,
	items:   []i32,
}

rig_neighbors_of :: #force_inline proc "contextless" (a: Rig_Adjacency, v: int) -> []i32 {
	return a.items[a.offsets[v]:a.offsets[v + 1]]
}

rig_adjacency_count :: #force_inline proc "contextless" (a: Rig_Adjacency) -> int {
	return len(a.offsets) - 1
}

rig_mean :: proc(points: [][3]f32) -> [3]f32 {
	sum: [3]f32
	for p in points {
		sum += p
	}
	return sum / f32(len(points))
}

// Geometry.ClosestOnSegment.
rig_closest_on_segment :: proc "contextless" (p, a, b: [3]f32) -> [3]f32 {
	d := b - a
	return a + d * rig_clamp(rig_dot(p - a, d) / max(rig_length_sq(d), 1e-12), 0, 1)
}

// Geometry.Merge: one body mesh of all the parts' vertices and triangles.
rig_merge :: proc(parts: []Rig_Mesh_Part, allocator := context.allocator) -> Rig_Mesh_Part {
	vertex_count, index_count := 0, 0
	for part in parts {
		vertex_count += len(part.vertices)
		index_count += len(part.triangles)
	}
	vertices := make([][3]f32, vertex_count, allocator)
	triangles := make([]i32, index_count, allocator)
	v, t := 0, 0
	for part in parts {
		copy(vertices[v:], part.vertices)
		for index in part.triangles {
			triangles[t] = index + i32(v)
			t += 1
		}
		v += len(part.vertices)
	}
	return {name = "Combined surface", vertices = vertices, triangles = triangles, kind = .Body}
}

// Geometry.Neighbors: each vertex's edge neighbours, and with a weld
// tolerance every vertex within it too.
rig_neighbors :: proc(m: Rig_Mesh_Part, weld_tolerance: f32 = 0, allocator := context.allocator) -> Rig_Adjacency {
	return rig_neighbors_raw(m.vertices, m.triangles, weld_tolerance, allocator)
}

rig_neighbors_raw :: proc(vertices: [][3]f32, triangles: []i32, weld_tolerance: f32 = 0, allocator := context.allocator) -> Rig_Adjacency {
	n := len(vertices)
	// Directed pairs in the order the library adds them to its sets.
	pairs := make([dynamic][2]i32, 0, len(triangles) * 2, context.temp_allocator)
	for i := 0; i + 2 < len(triangles); i += 3 {
		for j in 0 ..< 3 {
			a, b := triangles[i + j], triangles[i + (j + 1) % 3]
			append(&pairs, [2]i32{a, b}, [2]i32{b, a})
		}
	}
	if weld_tolerance > 0 {
		groups := make(map[[3]i64][dynamic]i32, 16, context.temp_allocator)
		t2 := weld_tolerance * weld_tolerance
		for p, i in vertices {
			key := [3]i64{i64(math.floor(p.x / weld_tolerance)), i64(math.floor(p.y / weld_tolerance)), i64(math.floor(p.z / weld_tolerance))}
			for x in i64(-1) ..= 1 {
				for y in i64(-1) ..= 1 {
					for z in i64(-1) ..= 1 {
						nearby, ok := groups[key + {x, y, z}]
						if !ok {
							continue
						}
						for other in nearby {
							if rig_distance_sq(p, vertices[other]) <= t2 {
								append(&pairs, [2]i32{i32(i), other}, [2]i32{other, i32(i)})
							}
						}
					}
				}
			}
			group, found := &groups[key]
			if !found {
				groups[key] = make([dynamic]i32, 0, 2, context.temp_allocator)
				group = &groups[key]
			}
			append(group, i32(i))
		}
	}
	// Bucket by source vertex keeping the order, then drop repeats.
	counts := make([]i32, n + 1, context.temp_allocator)
	for p in pairs {
		counts[p[0] + 1] += 1
	}
	for v in 0 ..< n {
		counts[v + 1] += counts[v]
	}
	bucket := make([]i32, len(pairs), context.temp_allocator)
	cursor := make([]i32, n, context.temp_allocator)
	copy(cursor, counts[:n])
	for p in pairs {
		bucket[cursor[p[0]]] = p[1]
		cursor[p[0]] += 1
	}
	offsets := make([]i32, n + 1, allocator)
	items := make([dynamic]i32, 0, len(pairs) / 2 + n, allocator)
	for v in 0 ..< n {
		offsets[v] = i32(len(items))
		start := len(items)
		outer: for b in bucket[counts[v]:counts[v + 1]] {
			for existing in items[start:] {
				if existing == b {
					continue outer
				}
			}
			append(&items, b)
		}
	}
	offsets[n] = i32(len(items))
	return {offsets, items[:]}
}

// Geometry.Components: a connected-component label per vertex, numbered in
// order of each component's first vertex.
rig_components :: proc(adjacency: Rig_Adjacency, allocator := context.allocator) -> []i32 {
	n := rig_adjacency_count(adjacency)
	labels := make([]i32, n, allocator)
	slice.fill(labels, -1)
	queue := make([]i32, n, context.temp_allocator)
	id: i32 = 0
	for i in 0 ..< n {
		if labels[i] >= 0 {
			continue
		}
		head, tail := 0, 0
		queue[tail] = i32(i)
		tail += 1
		labels[i] = id
		for head < tail {
			v := queue[head]
			head += 1
			for next in rig_neighbors_of(adjacency, int(v)) {
				if labels[next] < 0 {
					labels[next] = id
					queue[tail] = next
					tail += 1
				}
			}
		}
		id += 1
	}
	return labels
}

// BodyDetector.Quantile: the value at (n-1)*q in sorted order, 0 for none.
// Sorts values in place.
rig_quantile_sorted :: proc(values: []f32, q: f32) -> f32 {
	if len(values) == 0 {
		return 0
	}
	slice.sort(values)
	return values[int(f32(len(values) - 1) * q)]
}

// BodyDetector.Quantile on a copy.
rig_quantile :: proc(values: []f32, q: f32) -> f32 {
	scratch := slice.clone(values, context.temp_allocator)
	return rig_quantile_sorted(scratch, q)
}

rig_median :: proc(values: []f32) -> f32 {
	return rig_quantile(values, 0.5)
}

rig_character_minimum :: proc(c: ^Rig_Character) -> [3]f32 {
	m := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
	for mesh in c.meshes {
		for p in mesh.vertices {
			m = rig_vmin(m, p)
		}
	}
	return m
}

rig_character_maximum :: proc(c: ^Rig_Character) -> [3]f32 {
	m := [3]f32{math.NEG_INF_F32, math.NEG_INF_F32, math.NEG_INF_F32}
	for mesh in c.meshes {
		for p in mesh.vertices {
			m = rig_vmax(m, p)
		}
	}
	return m
}

rig_character_height :: proc(c: ^Rig_Character) -> f32 {
	return rig_character_maximum(c).y - rig_character_minimum(c).y
}

// The height of the body meshes alone: scene bounds may include long props.
rig_character_anatomical_height :: proc(c: ^Rig_Character) -> f32 {
	lo, hi := math.INF_F32, math.NEG_INF_F32
	for mesh in c.meshes {
		if mesh.kind != .Body {
			continue
		}
		for p in mesh.vertices {
			lo = min(lo, p.y)
			hi = max(hi, p.y)
		}
	}
	return lo <= hi ? hi - lo : rig_character_height(c)
}

// ImportedCharacter.Validate: "" when the character is usable.
rig_character_validate :: proc(c: ^Rig_Character) -> string {
	any_vertex := false
	for m in c.meshes {
		if len(m.vertices) > 0 {
			any_vertex = true
		}
	}
	if !any_vertex {
		return "The model contains no mesh."
	}
	for m in c.meshes {
		for v in m.vertices {
			if !rig_finite(v) {
				return "The mesh contains non-finite coordinates."
			}
		}
		if len(m.triangles) % 3 != 0 {
			return "Invalid mesh topology."
		}
		for i in m.triangles {
			if i < 0 || int(i) >= len(m.vertices) {
				return "Invalid mesh topology."
			}
		}
		if len(m.corner_normals) != 0 {
			if len(m.corner_normals) != len(m.triangles) {
				return "Invalid mesh normals."
			}
			for n in m.corner_normals {
				if !rig_finite(n) {
					return "Invalid mesh normals."
				}
			}
		}
		if len(m.corner_uvs) != 0 {
			if len(m.corner_uvs) != len(m.triangles) {
				return "Invalid mesh texture coordinates."
			}
			for uv in m.corner_uvs {
				if !rig_finite_f(uv.x) || !rig_finite_f(uv.y) {
					return "Invalid mesh texture coordinates."
				}
			}
		}
		if len(m.corner_colors) != 0 {
			if len(m.corner_colors) != len(m.triangles) {
				return "Invalid mesh vertex colors."
			}
			for c in m.corner_colors {
				if !rig_finite_f(c.x) || !rig_finite_f(c.y) || !rig_finite_f(c.z) || !rig_finite_f(c.w) {
					return "Invalid mesh vertex colors."
				}
			}
		}
		if len(m.triangle_materials) != 0 {
			if len(m.triangle_materials) != len(m.triangles) / 3 {
				return "Invalid mesh material assignment."
			}
			for i in m.triangle_materials {
				if i < -1 || int(i) >= len(c.materials) {
					return "Invalid mesh material assignment."
				}
			}
		}
	}
	if rig_character_height(c) < 0.001 {
		return "The model has no usable height."
	}
	return ""
}

// The body meshes' vertices in mesh order, in one array.
rig_body_vertices :: proc(c: ^Rig_Character, allocator := context.allocator) -> [][3]f32 {
	n := 0
	for m in c.meshes {
		if m.kind == .Body {
			n += len(m.vertices)
		}
	}
	out := make([][3]f32, n, allocator)
	i := 0
	for m in c.meshes {
		if m.kind == .Body {
			copy(out[i:], m.vertices)
			i += len(m.vertices)
		}
	}
	return out
}

// The body meshes (Meshes.Where(Kind == Body)).
rig_body_meshes :: proc(c: ^Rig_Character, allocator := context.allocator) -> []Rig_Mesh_Part {
	out := make([dynamic]Rig_Mesh_Part, 0, len(c.meshes), allocator)
	for m in c.meshes {
		if m.kind == .Body {
			append(&out, m)
		}
	}
	return out[:]
}

// A side's suffix: "Hand" + side -> "Hand.L".
rig_role :: proc(base: string, side: Rig_Side, allocator := context.allocator) -> string {
	return concat_strings(base, side == .L ? ".L" : ".R", allocator)
}

// The side a role ends with (".L" or ".R"), ok false for none.
rig_role_side :: proc(role: string) -> (side: Rig_Side, ok: bool) {
	if len(role) < 2 || role[len(role) - 2] != '.' {
		return .L, false
	}
	switch role[len(role) - 1] {
	case 'L':
		return .L, true
	case 'R':
		return .R, true
	}
	return .L, false
}

// a + b in one allocation.
concat_strings :: proc(a, b: string, allocator: runtime.Allocator) -> string {
	out := make([]byte, len(a) + len(b), allocator)
	copy(out, a)
	copy(out[len(a):], b)
	return string(out)
}

// A landmark's index in a list by role, -1 for none.
rig_landmark_index :: proc(points: []Rig_Landmark, role: string) -> int {
	for p, i in points {
		if p.role == role {
			return i
		}
	}
	return -1
}

rig_anatomy_find :: proc(a: ^Rig_Anatomy, role: string) -> (landmark: Rig_Landmark, ok: bool) {
	i := rig_landmark_index(a.points[:], role)
	if i < 0 {
		return {}, false
	}
	return a.points[i], true
}

rig_anatomy_has :: proc(a: ^Rig_Anatomy, role: string) -> bool {
	return rig_landmark_index(a.points[:], role) >= 0
}

// Anatomy[role]: the position of a landmark that must exist.
rig_anatomy_get :: proc(a: ^Rig_Anatomy, role: string) -> [3]f32 {
	i := rig_landmark_index(a.points[:], role)
	assert(i >= 0, role)
	return a.points[i].position
}

// Sets or replaces a landmark (Points[role] = landmark), keeping its place.
rig_anatomy_put :: proc(a: ^Rig_Anatomy, landmark: Rig_Landmark) {
	i := rig_landmark_index(a.points[:], landmark.role)
	if i >= 0 {
		a.points[i] = landmark
	} else {
		append(&a.points, landmark)
	}
}

rig_anatomy_remove :: proc(a: ^Rig_Anatomy, role: string) {
	i := rig_landmark_index(a.points[:], role)
	if i >= 0 {
		ordered_remove(&a.points, i)
	}
}

// Anatomy.Set: an automatic landmark, confidence clamped to 0..1.
rig_anatomy_set :: proc(a: ^Rig_Anatomy, role: string, p: [3]f32, confidence: f32) {
	rig_anatomy_put(a, {role = role, position = p, confidence = rig_clamp(confidence, 0, 1)})
}

rig_geometric_hand_point_remove :: proc(a: ^Rig_Anatomy, role: string) {
	i := rig_landmark_index(a.geometric_hand_points[:], role)
	if i >= 0 {
		ordered_remove(&a.geometric_hand_points, i)
	}
}

rig_geometric_hand_point_put :: proc(a: ^Rig_Anatomy, landmark: Rig_Landmark) {
	i := rig_landmark_index(a.geometric_hand_points[:], landmark.role)
	if i >= 0 {
		a.geometric_hand_points[i] = landmark
	} else {
		append(&a.geometric_hand_points, landmark)
	}
}

// Anatomy.RecomputeSpine: the lower and middle spine between pelvis and
// chest, unless corrected.
rig_anatomy_recompute_spine :: proc(a: ^Rig_Anatomy) {
	Spine :: struct {
		role: string,
		t:    f32,
	}
	for s in ([2]Spine{{"SpineLower", 0.32}, {"SpineMid", 0.66}}) {
		p, ok := rig_anatomy_find(a, s.role)
		if !ok || !p.corrected {
			rig_anatomy_set(a, s.role, rig_lerp(rig_anatomy_get(a, "Pelvis"), rig_anatomy_get(a, "Chest"), s.t), 0.7)
		}
	}
}

// Anatomy.Correct: a reviewed position, with the spine and hand frames it
// moves. Returns false for an unknown role or a non-finite position.
rig_anatomy_correct :: proc(a: ^Rig_Anatomy, role: string, p: [3]f32) -> bool {
	if !rig_finite(p) {
		return false
	}
	i := rig_landmark_index(a.points[:], role)
	if i < 0 {
		return false
	}
	previous := a.points[i].position
	a.points[i] = {role = a.points[i].role, position = p, confidence = 1, corrected = true}
	rig_geometric_hand_point_remove(a, role)
	if role == "Pelvis" || role == "Chest" {
		rig_anatomy_recompute_spine(a)
	}
	for side in Rig_Side {
		hand := side == .L ? "Hand.L" : "Hand.R"
		lower := side == .L ? "LowerArm.L" : "LowerArm.R"
		if role == hand {
			if palm, ok := a.palm_centers[side].?; ok {
				a.palm_centers[side] = palm + (p - previous)
			}
			if end, ok := a.hand_ends[side].?; ok {
				a.hand_ends[side] = end + (p - previous)
			}
		}
		frame, has_frame := a.hands[side].?
		if role != hand && role != lower || !has_frame {
			continue
		}
		forward := rig_anatomy_get(a, hand) - rig_anatomy_get(a, lower)
		if rig_length_sq(forward) < 1e-8 {
			a.hands[side] = nil
			continue
		}
		forward = rig_normalize(forward)
		normal := frame.normal - forward * rig_dot(frame.normal, forward)
		if rig_length_sq(normal) < 1e-8 {
			a.hands[side] = nil
			continue
		}
		a.hands[side] = Rig_Hand_Frame{forward = forward, normal = rig_normalize(normal), confidence = frame.confidence}
	}
	return true
}

// Anatomy.Copy: the landmarks and frames copied, the volume and views shared.
rig_anatomy_copy :: proc(a: ^Rig_Anatomy, allocator := context.allocator) -> ^Rig_Anatomy {
	c := new(Rig_Anatomy, allocator)
	c^ = a^
	c.points = make([dynamic]Rig_Landmark, len(a.points), max(len(a.points), 64), allocator)
	copy(c.points[:], a.points[:])
	c.geometric_hand_points = make([dynamic]Rig_Landmark, len(a.geometric_hand_points), max(len(a.geometric_hand_points), 16), allocator)
	copy(c.geometric_hand_points[:], a.geometric_hand_points[:])
	c.warnings = make([dynamic]string, len(a.warnings), max(len(a.warnings), 4), allocator)
	copy(c.warnings[:], a.warnings[:])
	return c
}

rig_anatomy_new :: proc(allocator := context.allocator) -> ^Rig_Anatomy {
	a := new(Rig_Anatomy, allocator)
	a.points = make([dynamic]Rig_Landmark, 0, 64, allocator)
	a.geometric_hand_points = make([dynamic]Rig_Landmark, 0, 16, allocator)
	a.warnings = make([dynamic]string, 0, 4, allocator)
	return a
}

// JointProfile.At: the bones' shares at u lower-limb lengths from the
// joint, interpolated between samples.
rig_joint_profile_at :: proc(p: Rig_Joint_Profile, u: f32, allocator := context.allocator) -> []f32 {
	x := rig_clamp(u / RIG_JOINT_PROFILE_STEP + RIG_JOINT_PROFILE_HALF, 0, f32(len(p.shares) - 1))
	i := min(int(x), len(p.shares) - 2)
	t := x - f32(i)
	out := make([]f32, len(p.shares[i]), allocator)
	for s, b in p.shares[i] {
		out[b] = s + (p.shares[i + 1][b] - s) * t
	}
	return out
}

// RigWork.WorkerCount: the threads the library's passes use for a mesh of
// this many vertices, the caller's included. The port leaves two cores free
// instead of using a quarter of them.
rig_work_workers :: proc(vertex_count: int) -> int {
	if vertex_count < 8192 {
		return 1
	}
	return clamp(rig_cpu_count - 2, 1, 32)
}

// The machine's logical processors; the use case sets it once (domain does
// not ask the OS).
rig_cpu_count := 4

// Runs work over 0..<count on workers threads in all (the caller's one of
// them), the extra ones at low priority. work gets the worker's index
// (0..<workers) so it can keep scratch apart; each item runs once.
rig_parallel_for :: proc(count, workers: int, data: rawptr, work: proc(data: rawptr, worker, item: int)) {
	if count <= 0 {
		return
	}
	n := clamp(min(workers, count) - 1, 0, 63)
	if n == 0 {
		for i in 0 ..< count {
			work(data, 0, i)
		}
		return
	}
	Shared :: struct {
		next:  int,
		count: int,
		data:  rawptr,
		work:  proc(data: rawptr, worker, item: int),
	}
	Start :: struct {
		shared: ^Shared,
		worker: int,
	}
	run :: proc(s: ^Shared, worker: int) {
		for {
			item := sync.atomic_add(&s.next, 1)
			if item >= s.count {
				break
			}
			s.work(s.data, worker, item)
		}
	}
	shared := Shared{count = count, data = data, work = work}
	pool: [63]^thread.Thread
	starts: [63]Start
	for i in 0 ..< n {
		starts[i] = {&shared, i + 1}
		pool[i] = thread.create_and_start_with_poly_data(&starts[i], proc(s: ^Start) {
			run(s.shared, s.worker)
		}, priority = .Low)
	}
	run(&shared, 0)
	for t in pool[:n] {
		thread.join(t)
		thread.destroy(t)
	}
}

// A binary min-heap of (node, key) pairs for the surface distance searches.
Rig_Heap :: struct {
	nodes: [dynamic]i32,
	keys:  [dynamic]f32,
	count: int,
}

rig_heap_make :: proc(capacity: int, allocator := context.allocator) -> Rig_Heap {
	return {make([dynamic]i32, 0, capacity, allocator), make([dynamic]f32, 0, capacity, allocator), 0}
}

rig_heap_clear :: proc(h: ^Rig_Heap) {
	clear(&h.nodes)
	clear(&h.keys)
	h.count = 0
}

rig_heap_push :: proc(h: ^Rig_Heap, node: i32, key: f32) {
	append(&h.nodes, node)
	append(&h.keys, key)
	i := h.count
	h.count += 1
	for i > 0 {
		parent := (i - 1) / 2
		if h.keys[parent] <= key {
			break
		}
		h.nodes[i] = h.nodes[parent]
		h.keys[i] = h.keys[parent]
		i = parent
	}
	h.nodes[i] = node
	h.keys[i] = key
}

rig_heap_pop :: proc(h: ^Rig_Heap) -> (node: i32, key: f32) {
	node, key = h.nodes[0], h.keys[0]
	h.count -= 1
	last_node, last_key := h.nodes[h.count], h.keys[h.count]
	pop(&h.nodes)
	pop(&h.keys)
	if h.count == 0 {
		return
	}
	i := 0
	for {
		child := 2 * i + 1
		if child >= h.count {
			break
		}
		if child + 1 < h.count && h.keys[child + 1] < h.keys[child] {
			child += 1
		}
		if h.keys[child] >= last_key {
			break
		}
		h.nodes[i] = h.nodes[child]
		h.keys[i] = h.keys[child]
		i = child
	}
	h.nodes[i] = last_node
	h.keys[i] = last_key
	return
}
