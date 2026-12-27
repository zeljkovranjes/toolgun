// Shared helpers of the rigger: the library's Geometry, the character's
// bounds and checks (ImportedCharacter), Anatomy's landmark book-keeping,
// JointProfile.At and quantiles.
package domain

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:sync"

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
	// Scratch in an arena of its own: callers often want the result in the
	// temp allocator, and dense meshes make the scratch large.
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)
	// The welding grid: vertices sorted by cell (then index), each cell a
	// range. A vertex welds to the earlier vertices of the 27 cells around
	// it, in the order the library's per-cell lists hold them.
	Weld :: struct {
		vertices:  [][3]f32,
		tolerance: f32,
		keys:      [][3]i64,
		sorted:    []i32,
		cells:     map[[3]i64][2]i32,
	}
	weld: Weld
	if weld_tolerance > 0 {
		weld = {vertices = vertices, tolerance = weld_tolerance, keys = make([][3]i64, n, scratch), sorted = make([]i32, n, scratch)}
		for p, i in vertices {
			weld.keys[i] = {i64(math.floor(p.x / weld_tolerance)), i64(math.floor(p.y / weld_tolerance)), i64(math.floor(p.z / weld_tolerance))}
			weld.sorted[i] = i32(i)
		}
		context.user_ptr = &weld
		slice.sort_by(weld.sorted, proc(a, b: i32) -> bool {
			w := (^Weld)(context.user_ptr)
			ka, kb := w.keys[a], w.keys[b]
			if ka.x != kb.x {
				return ka.x < kb.x
			}
			if ka.y != kb.y {
				return ka.y < kb.y
			}
			if ka.z != kb.z {
				return ka.z < kb.z
			}
			return a < b
		})
		weld.cells = make(map[[3]i64][2]i32, n / 2 + 16, scratch)
		for k := 0; k < n; {
			key := weld.keys[weld.sorted[k]]
			first := k
			for k < n && weld.keys[weld.sorted[k]] == key {
				k += 1
			}
			weld.cells[key] = {i32(first), i32(k)}
		}
	}
	// Weld pairs (vertex, earlier vertex) in the order the library adds
	// them, found once for both passes below.
	welds := make([dynamic][2]i32, 0, 64, scratch)
	if weld.sorted != nil {
		t2 := weld.tolerance * weld.tolerance
		for p, i in vertices {
			key := weld.keys[i]
			for x in i64(-1) ..= 1 {
				for y in i64(-1) ..= 1 {
					for z in i64(-1) ..= 1 {
						cell, ok := weld.cells[key + {x, y, z}]
						if !ok {
							continue
						}
						for other in weld.sorted[cell[0]:cell[1]] {
							if int(other) >= i {
								break
							}
							if rig_distance_sq(p, vertices[other]) <= t2 {
								append(&welds, [2]i32{i32(i), other})
							}
						}
					}
				}
			}
		}
	}
	// Directed pairs in the order the library adds them to its sets:
	// triangle edges, then welds. Counted first, then bucketed by source.
	Emit :: proc(data: rawptr, a, b: i32)
	pairs :: proc(triangles: []i32, welds: [][2]i32, data: rawptr, emit: Emit) {
		for i := 0; i + 2 < len(triangles); i += 3 {
			for j in 0 ..< 3 {
				a, b := triangles[i + j], triangles[i + (j + 1) % 3]
				emit(data, a, b)
				emit(data, b, a)
			}
		}
		for w in welds {
			emit(data, w[0], w[1])
			emit(data, w[1], w[0])
		}
	}
	Fill :: struct {
		counts: []i32,
		cursor: []i32,
		bucket: []i32,
	}
	fill := Fill{counts = make([]i32, n + 1, scratch)}
	pairs(triangles, welds[:], &fill, proc(data: rawptr, a, b: i32) {
		(^Fill)(data).counts[a + 1] += 1
	})
	counts := fill.counts
	for v in 0 ..< n {
		counts[v + 1] += counts[v]
	}
	fill.bucket = make([]i32, counts[n], scratch)
	fill.cursor = make([]i32, n, scratch)
	copy(fill.cursor, counts[:n])
	pairs(triangles, welds[:], &fill, proc(data: rawptr, a, b: i32) {
		f := (^Fill)(data)
		f.bucket[f.cursor[a]] = b
		f.cursor[a] += 1
	})
	bucket := fill.bucket
	// Repeats dropped, first seen kept.
	offsets := make([]i32, n + 1, allocator)
	kept := 0
	for v in 0 ..< n {
		start := kept
		outer: for k in counts[v] ..< counts[v + 1] {
			b := bucket[k]
			for existing in bucket[start:kept] {
				if existing == b {
					continue outer
				}
			}
			bucket[kept] = b
			kept += 1
		}
		offsets[v + 1] = i32(kept)
	}
	items := make([]i32, kept, allocator)
	copy(items, bucket[:kept])
	return {offsets, items}
}

// Geometry.Neighbors of the character's merged meshes (Geometry.Merge) at a
// weld tolerance. The rig asks for the same few graphs many times, so each
// is measured once per character and tolerance and kept on the heap until
// rig_geometry_release; callers must not free it.
rig_merged_neighbors :: proc(character: ^Rig_Character, weld_tolerance: f32) -> Rig_Adjacency {
	sync.mutex_lock(&welded_mutex)
	defer sync.mutex_unlock(&welded_mutex)
	for g in welded_graphs {
		if g.character == character && g.fingerprint == rig_character_fingerprint(character) && g.tolerance == weld_tolerance {
			return g.graph
		}
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = runtime.heap_allocator()
	mesh := rig_merge(character.meshes, context.temp_allocator)
	graph := rig_neighbors(mesh, weld_tolerance)
	append(&welded_graphs, Welded_Graph{character, rig_character_fingerprint(character), weld_tolerance, graph})
	return graph
}

// Frees the graphs rig_merged_neighbors kept for a character; call before
// the character is freed or changed.
rig_geometry_release :: proc(character: ^Rig_Character) {
	sync.mutex_lock(&welded_mutex)
	defer sync.mutex_unlock(&welded_mutex)
	heap := runtime.heap_allocator()
	for i := len(welded_graphs) - 1; i >= 0; i -= 1 {
		if g := welded_graphs[i]; g.character == character {
			delete(g.graph.offsets, heap)
			delete(g.graph.items, heap)
			unordered_remove(&welded_graphs, i)
		}
	}
}

@(private = "file")
Welded_Graph :: struct {
	character:   ^Rig_Character,
	fingerprint: u64,
	tolerance:   f32,
	graph:       Rig_Adjacency,
}

// What tells a character's meshes apart from those of one freed before it
// at the same address: the caches above key on both.
@(private)
rig_character_fingerprint :: proc "contextless" (character: ^Rig_Character) -> u64 {
	h := u64(uintptr(raw_data(character.meshes))) ~ u64(len(character.meshes))
	for m in character.meshes {
		h = h * 1099511628211 ~ u64(uintptr(raw_data(m.vertices))) ~ u64(len(m.vertices)) << 40
	}
	return h
}

@(private = "file")
welded_mutex: sync.Mutex
@(private = "file")
welded_graphs: [dynamic]Welded_Graph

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

// The character and its rig with Z up and its front to -Y, for programs that
// take a file's numbers as they are. Only what is turned is copied.
rig_z_up :: proc(character: ^Rig_Character, rig: ^Rig_Generated, allocator := context.temp_allocator) -> (out: Rig_Character, skin: Rig_Generated) {
	context.allocator = allocator
	turn :: proc(list: [][3]f32) -> [][3]f32 {
		turned := make([][3]f32, len(list))
		for p, i in list {
			turned[i] = {p.x, -p.z, p.y}
		}
		return turned
	}
	out = character^
	out.meshes = slice.clone(character.meshes)
	for &mesh in out.meshes {
		mesh.vertices = turn(mesh.vertices)
		mesh.corner_normals = turn(mesh.corner_normals)
		mesh.morphs = slice.clone(mesh.morphs)
		for &morph in mesh.morphs {
			morph.deltas = turn(morph.deltas)
			morph.normal_deltas = turn(morph.normal_deltas)
		}
	}
	if rig == nil {
		return
	}
	skin = rig^
	skin.bones = slice.clone(rig.bones)
	quarter := linalg.quaternion_angle_axis_f32(math.PI / 2, {1, 0, 0})
	for &bone in skin.bones {
		p := bone.position
		bone.position = {p.x, -p.z, p.y}
		bone.rotation = quarter * bone.rotation
	}
	return
}

// Export only. Scale the full bind pose about the model origin so grounded
// characters stay grounded. A meshoptimizer result already owns its vertices.
rig_match_height :: proc(character: ^Rig_Character, rig: ^Rig_Generated, owns_vertices := false) -> (out: Rig_Character, skin: Rig_Generated, error: string) {
	reference := rig.profile.reference
	if reference == nil || !(reference.height_cm > 0) || !rig_finite_f(reference.height_cm) {
		return {}, {}, "The selected reference has no measurable height."
	}
	height := rig_character_anatomical_height(character)
	if !(height > 0) || !rig_finite_f(height) {
		return {}, {}, "Cannot match the height of a flat or empty character."
	}
	factor := reference.height_cm / height
	context.allocator = context.temp_allocator
	out, skin = character^, rig^
	if !owns_vertices {
		out.meshes = slice.clone(character.meshes)
	}
	for &mesh in out.meshes {
		if !owns_vertices {
			mesh.vertices = slice.clone(mesh.vertices)
			mesh.morphs = slice.clone(mesh.morphs)
		}
		for &p in mesh.vertices {
			p *= factor
		}
		for &morph in mesh.morphs {
			if !owns_vertices {
				morph.deltas = slice.clone(morph.deltas)
			}
			for &d in morph.deltas {
				d *= factor
			}
		}
	}
	skin.bones = slice.clone(rig.bones)
	for &bone in skin.bones {
		bone.position *= factor
	}
	return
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
		for morph in m.morphs {
			if len(morph.deltas) != len(m.vertices) || len(morph.normal_deltas) != 0 && len(morph.normal_deltas) != len(m.vertices) {
				return "Morph data does not match the mesh's vertex count."
			}
			for d in morph.deltas {
				if !rig_finite(d) {
					return "A morph contains non-finite coordinates."
				}
			}
			for d in morph.normal_deltas {
				if !rig_finite(d) {
					return "A morph contains non-finite normals."
				}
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
		for set in m.uv_sets {
			if len(set.values) != len(m.triangles) {
				return "Invalid mesh texture coordinates."
			}
			for uv in set.values {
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
