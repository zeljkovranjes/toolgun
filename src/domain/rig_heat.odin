// Heat-diffusion skinning (HeatSkinning): surface heat with exact source
// visibility and anatomical seed ownership, the screened Laplacian of Baran
// and Popovic (2007) solved per bone by conjugate gradients with one shared
// incomplete Cholesky preconditioner, bones in parallel.
package domain

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

@(private = "file")
Heat_Edge :: struct {
	node:   i32,
	weight: f64,
}

@(private = "file")
Heat_Source :: struct {
	bone:     i32,
	distance: f32,
	air:      f32,
	cost:     f32,
	anchor:   [3]f32,
}

@(private = "file")
Heat_Shared :: struct {
	rig:          ^Rig_Generated,
	points:       [][3]f32,
	normals:      [][3]f32,
	ownership:    []string,
	owners:       []string,
	ends:         [][3]f32,
	hand_nodes:   [Rig_Side][]bool,
	has_hand:     [Rig_Side]bool,
	trunk:        ^Rig_Trunk_Region,
	trunk_nodes:  []bool,
	visibility:   ^Rig_Surface_Visibility,
	height:       f32,
	tolerance:    f32,
	center:       f32,
	mass:         []f64,
	heat:         []f64,
	sources:      [][]i32,
	distances:    []f32,
	// CSR of the positive conductances.
	offsets:      []i32,
	edges:        []Heat_Edge,
	diagonal:     []f64,
	factor:       Heat_Factor,
	solutions:    [][]f64,
	residuals:    []f64,
}

// The incomplete Cholesky factor (Factor): per row, the strictly lower
// entries in column order.
@(private = "file")
Heat_Factor :: struct {
	offsets:  []i32,
	nodes:    []i32,
	values:   []f64,
	diagonal: []f64,
}

// HeatSkinning.Solve: the first heat candidate; ok false where the library
// throws.
rig_heat_skinning_solve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, allocator := context.allocator) -> (weights: Rig_Weights, ok: bool) {
	candidates, error := rig_heat_skinning_candidates(character, rig, false, nil, 1, allocator)
	if error != "" || len(candidates) == 0 {
		return nil, false
	}
	return candidates[0], true
}

// The first heat candidate with the closed-surface normal prior.
rig_heat_skinning_normal_candidate :: proc(character: ^Rig_Character, rig: ^Rig_Generated, trunk: ^Rig_Trunk_Region, allocator := context.allocator) -> (weights: Rig_Weights, ok: bool) {
	candidates, error := rig_heat_skinning_candidates(character, rig, true, trunk, 1, allocator)
	if error != "" || len(candidates) == 0 {
		return nil, false
	}
	return candidates[0], true
}

// HeatSkinning.Candidates: up to limit candidates (bounded by the trunk's
// limb boundaries or not, distant tails pruned before or after limiting);
// error is the library's exception message.
rig_heat_skinning_candidates :: proc(character: ^Rig_Character, rig: ^Rig_Generated, normal_prior := false, trunk: ^Rig_Trunk_Region = nil, limit := 4, allocator := context.allocator) -> (candidates: []Rig_Weights, error: string) {
	height := rig_character_anatomical_height(character)
	tolerance := height * 1e-5
	mesh := rig_merge(character.meshes, context.temp_allocator)
	n := len(mesh.vertices)
	adjacency := rig_neighbors(mesh, tolerance, context.temp_allocator)
	digits := rig_skin_regions_detached_digits(&mesh, adjacency, rig.anatomy, context.temp_allocator)
	s := Heat_Shared {
		rig       = rig,
		height    = height,
		tolerance = tolerance,
		trunk     = trunk,
	}
	hands: [Rig_Side][]bool
	if rig.anatomy != nil {
		hand_graph := rig_neighbors(mesh, height * 0.001, context.temp_allocator)
		for side in Rig_Side {
			if hand, ok := rig_anatomy_find(rig.anatomy, side == .L ? "Hand.L" : "Hand.R"); ok {
				hands[side] = rig_hand_detector_reachable_hand(&mesh, hand_graph, hand.position, height, context.temp_allocator)
				s.has_hand[side] = true
			}
		}
	}
	parent := make([]i32, n, context.temp_allocator)
	for &p, i in parent {
		p = i32(i)
	}
	find :: proc(parent: []i32, v: i32) -> i32 {
		v := v
		for parent[v] != v {
			parent[v] = parent[parent[v]]
			v = parent[v]
		}
		return v
	}
	t2 := tolerance * tolerance
	for v in 0 ..< n {
		for nb in rig_neighbors_of(adjacency, v) {
			if rig_distance_sq(mesh.vertices[v], mesh.vertices[nb]) <= t2 && digits[v] == digits[nb] {
				a, b := find(parent, i32(v)), find(parent, nb)
				if a != b {
					parent[max(a, b)] = min(a, b)
				}
			}
		}
	}
	mapping := make([]i32, n, context.temp_allocator)
	node_of_root := make([]i32, n, context.temp_allocator)
	slice.fill(node_of_root, -1)
	sums := make([dynamic][3]f32, 0, n, context.temp_allocator)
	counts := make([dynamic]i32, 0, n, context.temp_allocator)
	ownership := make([dynamic]string, 0, n, context.temp_allocator)
	for v in 0 ..< n {
		root := find(parent, i32(v))
		node := node_of_root[root]
		if node < 0 {
			node = i32(len(sums))
			node_of_root[root] = node
			append(&sums, [3]f32{})
			append(&counts, 0)
			append(&ownership, digits[v])
		}
		mapping[v] = node
		sums[node] += mesh.vertices[v]
		counts[node] += 1
	}
	count := len(sums)
	points := make([][3]f32, count, context.temp_allocator)
	for i in 0 ..< count {
		points[i] = sums[i] / f32(counts[i])
	}
	s.points = points
	s.ownership = ownership[:]
	if normal_prior {
		mapped := make([]i32, len(mesh.triangles), context.temp_allocator)
		for v, i in mesh.triangles {
			mapped[i] = mapping[v]
		}
		s.normals = rig_skinning_normals(points, mapped, context.temp_allocator)
	}
	s.trunk_nodes = make([]bool, count, context.temp_allocator)
	if trunk != nil {
		offset := 0
		for part in trunk.vertices {
			for belongs in part {
				if belongs {
					s.trunk_nodes[mapping[offset]] = true
				}
				offset += 1
			}
		}
	}
	for side in Rig_Side {
		if s.has_hand[side] {
			s.hand_nodes[side] = make([]bool, count, context.temp_allocator)
			for reached, v in hands[side] {
				if reached {
					s.hand_nodes[side][mapping[v]] = true
				}
			}
		}
	}
	// Cotangent conductances and lumped masses, per node in insertion order.
	Edge_List :: [dynamic]Heat_Edge
	lists := make([]Edge_List, count, context.temp_allocator)
	s.mass = make([]f64, count, context.temp_allocator)
	add_edge :: proc(lists: []Edge_List, a, b: i32, value: f64) {
		for side in 0 ..< 2 {
			from, to := side == 0 ? a : b, side == 0 ? b : a
			found := false
			for &e in lists[from] {
				if e.node == to {
					e.weight += value
					found = true
					break
				}
			}
			if !found {
				if lists[from] == nil {
					lists[from] = make(Edge_List, 0, 8, context.temp_allocator)
				}
				append(&lists[from], Heat_Edge{to, value})
			}
		}
	}
	for t := 0; t + 2 < len(mesh.triangles); t += 3 {
		a, b, c := mapping[mesh.triangles[t]], mapping[mesh.triangles[t + 1]], mapping[mesh.triangles[t + 2]]
		if a == b || a == c || b == c {
			continue
		}
		ab := points[b] - points[a]
		ac := points[c] - points[a]
		bc := points[c] - points[b]
		area := f64(rig_length(rig_cross(ab, ac)))
		if area <= f64(height) * f64(height) * 1e-12 {
			continue
		}
		s.mass[a] += area / 6
		s.mass[b] += area / 6
		s.mass[c] += area / 6
		add_edge(lists, b, c, 0.5 * f64(rig_dot(ab, ac)) / area)
		add_edge(lists, a, c, -0.5 * f64(rig_dot(ab, bc)) / area)
		add_edge(lists, a, b, 0.5 * f64(rig_dot(ac, bc)) / area)
	}
	s.offsets = make([]i32, count + 1, context.temp_allocator)
	total_edges := 0
	for l in lists {
		for e in l {
			if e.weight > 0 {
				total_edges += 1
			}
		}
	}
	s.edges = make([]Heat_Edge, total_edges, context.temp_allocator)
	k := 0
	for l, v in lists {
		s.offsets[v] = i32(k)
		for e in l {
			if e.weight > 0 {
				s.edges[k] = e
				k += 1
			}
		}
	}
	s.offsets[count] = i32(k)
	s.ends = rig_geometry_segment_ends(rig, context.temp_allocator)
	locality := rig_skinning_locality_make(character, rig, s.ends, context.temp_allocator)
	visible := make([dynamic]Rig_Mesh_Part, 0, len(character.meshes), context.temp_allocator)
	for m in character.meshes {
		if m.kind != .Accessory {
			append(&visible, m)
		}
	}
	s.visibility = rig_surface_visibility_make(visible[:], tolerance, context.temp_allocator)
	pelvis := -1
	for b, i in rig.bones {
		if b.role == "Pelvis" {
			pelvis = i
		}
	}
	s.center = rig.bones[pelvis].position.x
	s.owners = make([]string, len(rig.bones), context.temp_allocator)
	for b in 0 ..< len(rig.bones) {
		s.owners[b] = rig_reference_owner(rig, b)
	}
	s.heat = make([]f64, count, context.temp_allocator)
	s.sources = make([][]i32, count, context.temp_allocator)
	s.distances = make([]f32, count, context.temp_allocator)
	workers := rig_work_workers(count)
	CHUNK :: 512
	rig_parallel_for((count + CHUNK - 1) / CHUNK, workers, &s, proc(data: rawptr, worker, item: int) {
		s := (^Heat_Shared)(data)
		context.allocator = runtime.heap_allocator()
		first, last := item * CHUNK, min((item + 1) * CHUNK, len(s.points))
		eligible := make([dynamic]Heat_Source, 0, 64)
		candidates := make([dynamic]Heat_Source, 0, 16)
		defer delete(eligible)
		defer delete(candidates)
		for v in first ..< last {
			find_sources(s, v, &eligible, &candidates)
		}
	})
	for sources in s.sources {
		if sources == nil {
			return nil, "No anatomically compatible skinning source exists for a mesh region."
		}
	}
	// Components without a visible source take their nearest sources' heat.
	positive := Rig_Adjacency{make([]i32, count + 1, context.temp_allocator), make([]i32, total_edges, context.temp_allocator)}
	copy(positive.offsets, s.offsets)
	for e, i in s.edges {
		positive.items[i] = e.node
	}
	components := rig_components(positive, context.temp_allocator)
	component_count := 0
	for c in components {
		component_count = max(component_count, int(c) + 1)
	}
	heated := make([]bool, component_count, context.temp_allocator)
	for v in 0 ..< count {
		if s.heat[v] > 0 {
			heated[components[v]] = true
		}
	}
	for v in 0 ..< count {
		if !heated[components[v]] {
			s.heat[v] = max(s.mass[v], f64(height) * f64(height) * 1e-12) * f64(len(s.sources[v])) / (f64(s.distances[v]) * f64(s.distances[v]))
		}
	}
	s.diagonal = make([]f64, count, context.temp_allocator)
	for v in 0 ..< count {
		sum: f64 = 0
		for e in s.edges[s.offsets[v]:s.offsets[v + 1]] {
			sum += e.weight
		}
		s.diagonal[v] = s.heat[v] + sum
	}
	s.factor = heat_factor(&s)
	bone_count := len(rig.bones)
	s.solutions = make([][]f64, bone_count, context.temp_allocator)
	s.residuals = make([]f64, bone_count, context.temp_allocator)
	rig_parallel_for(bone_count, workers, &s, proc(data: rawptr, worker, b: int) {
		s := (^Heat_Shared)(data)
		if !s.rig.bones[b].deform {
			return
		}
		count := len(s.points)
		rhs := make([]f64, count, runtime.heap_allocator())
		any := false
		for v in 0 ..< count {
			for source in s.sources[v] {
				if int(source) == b {
					rhs[v] = s.heat[v] / f64(len(s.sources[v]))
					any = true
					break
				}
			}
		}
		if !any {
			delete(rhs, runtime.heap_allocator())
			return
		}
		s.solutions[b], s.residuals[b] = heat_solve(s, rhs)
		delete(rhs, runtime.heap_allocator())
	})
	defer for solution in s.solutions {
		delete(solution, runtime.heap_allocator())
	}
	field := make([][]f64, bone_count, context.temp_allocator)
	for b in 0 ..< bone_count {
		values := s.solutions[b]
		if values == nil {
			continue
		}
		bad := s.residuals[b] > 1e-5
		for x in values {
			if !(x - x == 0) || x < -1e-5 {
				bad = true
			}
		}
		if bad {
			return nil, fmt.aprintf("Heat solve failed for %s: residual %.4g.", rig.bones[b].role, s.residuals[b], allocator = allocator)
		}
		field[b] = make([]f64, count, context.temp_allocator)
		for x, v in values {
			field[b][v] = max(0, x)
		}
	}
	attached := make([]bool, count, context.temp_allocator)
	offset := 0
	for part in character.meshes {
		if part.kind != .Accessory {
			for v in 0 ..< len(part.vertices) {
				attached[mapping[offset + v]] = true
			}
		}
		offset += len(part.vertices)
	}
	hugging: Maybe(Rig_Surface_Hugging)
	maximum := rig.profile.maximum_influences
	results := make([dynamic]Rig_Weights, 0, limit, allocator)
	claim := make([]f32, bone_count, context.temp_allocator)
	w := make([]f64, bone_count, context.temp_allocator)
	sorted := make([]f64, bone_count, context.temp_allocator)
	dense := make([]f32, bone_count, context.temp_allocator)
	bounds := trunk == nil ? []bool{false} : []bool{true, false}
	outer: for bounded in bounds {
		for prune_first in ([2]bool{false, true}) {
			if len(results) >= limit {
				break outer
			}
			node_weights := make([][]Rig_Influence, count, context.temp_allocator)
			empty := false
			for v in 0 ..< count {
				for b in 0 ..< bone_count {
					w[b] = field[b] != nil ? field[b][v] : 0
				}
				if bounded && attached[v] {
					rig_trunk_region_constrain(trunk, points[v], s.trunk_nodes[v], claim)
					for b in 0 ..< bone_count {
						w[b] *= f64(claim[b])
					}
				}
				if prune_first && attached[v] {
					for b in 0 ..< bone_count {
						distance := rig_distance(points[v], rig_closest_on_segment(points[v], rig.bones[b].position, s.ends[b]))
						t := rig_clamp((distance / rig_skinning_locality_limit(&locality, b, points[v]) - 0.72) / 0.24, 0, 1)
						w[b] *= f64(1 - t * t * (3 - 2 * t))
					}
				}
				copy(sorted, w)
				slice.sort(sorted)
				threshold: f64 = bone_count > maximum ? sorted[bone_count - 1 - maximum] : 0
				for b in 0 ..< bone_count {
					dense[b] = f32(max(0, w[b] - threshold))
				}
				node_weights[v] = rig_skinning_cleanup_dense(dense, maximum, context.temp_allocator)
				if len(node_weights[v]) == 0 {
					empty = true
					break
				}
			}
			if empty {
				continue
			}
			result := make(Rig_Weights, len(character.meshes), allocator)
			offset = 0
			valid := true
			for m, p in character.meshes {
				weights := make([][]Rig_Influence, len(m.vertices), allocator)
				for v in 0 ..< len(m.vertices) {
					weights[v] = slice.clone(node_weights[mapping[offset + v]], allocator)
				}
				offset += len(m.vertices)
				if !prune_first && m.kind != .Accessory {
					for v in 0 ..< len(weights) {
						point := m.vertices[v]
						faded := make([]Rig_Influence, len(weights[v]), context.temp_allocator)
						for x, slot in weights[v] {
							distance := rig_distance(point, rig_closest_on_segment(point, rig.bones[x.bone].position, s.ends[x.bone]))
							limit_distance := rig_skinning_locality_limit(&locality, int(x.bone), point)
							t := limit_distance == height * 0.25 ? rig_clamp((distance / height - 0.18) / 0.06, 0, 1) : rig_clamp((distance / limit_distance - 0.72) / 0.24, 0, 1)
							faded[slot] = {x.bone, x.weight * (1 - t * t * (3 - 2 * t))}
						}
						weights[v] = rig_skinning_cleanup(faded, bone_count, maximum, allocator)
					}
				}
				if bounded && trunk != nil {
					row := make([]f32, bone_count, context.temp_allocator)
					for v in 0 ..< len(weights) {
						slice.fill(row, 0)
						for x in weights[v] {
							row[x.bone] = x.weight
						}
						rig_trunk_region_cap(trunk, m.vertices[v], trunk.vertices[p][v], row, rig.bones, s.ends)
						weights[v] = rig_skinning_cleanup_dense(rig_skinning_limit(row, maximum), maximum, allocator)
					}
				}
				for row in weights {
					if len(row) == 0 {
						valid = false
					}
				}
				result[p] = weights
			}
			if !valid {
				continue
			}
			if _, has := hugging.?; !has {
				hugging = rig_surface_hugging_make(character, rig, context.temp_allocator)
			}
			h := hugging.?
			append(&results, rig_surface_hugging_apply(&h, result, bone_count, maximum, allocator))
		}
	}
	if len(results) == 0 {
		return nil, "Heat solve found a mesh region without a local bone influence. Check its landmarks."
	}
	return results[:], ""
}

// HeatSkinning's FindSources: the nearest anatomically allowed bones a
// node sees (ties within a ten-thousandth of the height), and its heat.
@(private = "file")
find_sources :: proc(s: ^Heat_Shared, v: int, eligible, candidates: ^[dynamic]Heat_Source) {
	clear(eligible)
	clear(candidates)
	rig := s.rig
	point := s.points[v]
	for bone, b in rig.bones {
		role := s.owners[b]
		if !bone.deform || !rig_skin_regions_allows(s.ownership[v], role) || strings.has_suffix(role, ".L") && point.x < s.center - s.height * 0.025 || strings.has_suffix(role, ".R") && point.x > s.center + s.height * 0.025 {
			continue
		}
		if side, has_side := rig_role_side(bone.role); has_side && is_finger(bone.role) && s.has_hand[side] && !s.hand_nodes[side][v] {
			continue
		}
		support: f32 = 1
		if s.trunk_nodes[v] {
			for &attachment in s.trunk.attachments {
				if attachment.moving[b] {
					support = min(support, rig_trunk_attachment_support(&attachment, point))
				}
			}
		}
		if support <= 0 {
			continue
		}
		anchor := rig_closest_on_segment(point, bone.position, s.ends[b])
		distance := rig_distance(point, anchor)
		if s.normals != nil && s.normals[v] != {} && distance > s.tolerance {
			alignment := rig_dot(s.normals[v], (point - anchor) / distance)
			distance /= max(0.05, (1 + alignment) * 0.5)
		}
		distance /= max(support, 0.001)
		append(eligible, Heat_Source{bone = i32(b), distance = distance, anchor = anchor})
	}
	if len(eligible) == 0 {
		return
	}
	slice.stable_sort_by(eligible[:], proc(a, b: Heat_Source) -> bool {return a.distance < b.distance})
	cost := math.INF_F32
	for candidate in eligible {
		if candidate.distance > cost + s.height * 0.0001 {
			break
		}
		air: f32 = rig_surface_visibility_blocked(s.visibility, candidate.anchor, point, s.tolerance) ? s.height : 0
		value := candidate.distance + 6 * air
		cost = min(cost, value)
		c := candidate
		c.air = air
		c.cost = value
		append(candidates, c)
	}
	closest := make([dynamic]Heat_Source, 0, len(candidates), context.temp_allocator)
	for c in candidates {
		if c.cost <= cost + s.height * 0.0001 {
			append(&closest, c)
		}
	}
	slice.stable_sort_by(closest[:], proc(a, b: Heat_Source) -> bool {return a.bone < b.bone})
	sources := make([]i32, len(closest), runtime.heap_allocator())
	nearest := math.INF_F32
	min_air := math.INF_F32
	for c, i in closest {
		sources[i] = c.bone
		nearest = min(nearest, c.distance)
		min_air = min(min_air, c.air)
	}
	s.sources[v] = sources
	s.distances[v] = max(s.height * 0.002, nearest)
	if min_air == 0 {
		s.heat[v] = max(s.mass[v], f64(s.height) * f64(s.height) * 1e-12) * f64(len(sources)) / (f64(s.distances[v]) * f64(s.distances[v]))
	}
}

@(private = "file")
is_finger :: proc(role: string) -> bool {
	for f in RIG_FINGERS {
		if strings.has_prefix(role, f) {
			return true
		}
	}
	return false
}

// HeatSkinning.Factor: incomplete Cholesky on the mesh's own sparsity.
@(private = "file")
heat_factor :: proc(s: ^Heat_Shared) -> Heat_Factor {
	count := len(s.points)
	f := Heat_Factor {
		offsets  = make([]i32, count + 1, context.temp_allocator),
		diagonal = make([]f64, count, context.temp_allocator),
	}
	lower_count := 0
	for v in 0 ..< count {
		for e in s.edges[s.offsets[v]:s.offsets[v + 1]] {
			if int(e.node) < v {
				lower_count += 1
			}
		}
	}
	f.nodes = make([]i32, lower_count, context.temp_allocator)
	f.values = make([]f64, lower_count, context.temp_allocator)
	at := 0
	row := make([dynamic]Heat_Edge, 0, 16, context.temp_allocator)
	for i in 0 ..< count {
		f.offsets[i] = i32(at)
		clear(&row)
		for e in s.edges[s.offsets[i]:s.offsets[i + 1]] {
			if int(e.node) < i {
				append(&row, e)
			}
		}
		slice.stable_sort_by(row[:], proc(a, b: Heat_Edge) -> bool {return a.node < b.node})
		square: f64 = 0
		for e, k in row {
			j := e.node
			value := -e.weight
			other_nodes := f.nodes[f.offsets[j]:f.offsets[j + 1]]
			other_values := f.values[f.offsets[j]:f.offsets[j + 1]]
			a, b := 0, 0
			for a < k && b < len(other_nodes) {
				if f.nodes[at + a] == other_nodes[b] {
					value -= f.values[at + a] * other_values[b]
					a += 1
					b += 1
				} else if f.nodes[at + a] < other_nodes[b] {
					a += 1
				} else {
					b += 1
				}
			}
			value /= f.diagonal[j]
			f.nodes[at + k] = j
			f.values[at + k] = value
			square += value * value
		}
		at += len(row)
		f.diagonal[i] = math.sqrt(max(s.diagonal[i] - square, s.diagonal[i] * 1e-10))
	}
	f.offsets[count] = i32(at)
	return f
}

@(private = "file")
heat_factor_apply :: proc(f: ^Heat_Factor, rhs, result: []f64) {
	n := len(rhs)
	for i in 0 ..< n {
		value := rhs[i]
		for k in f.offsets[i] ..< f.offsets[i + 1] {
			value -= f.values[k] * result[f.nodes[k]]
		}
		result[i] = value / f.diagonal[i]
	}
	for i := n - 1; i >= 0; i -= 1 {
		result[i] /= f.diagonal[i]
		for k in f.offsets[i] ..< f.offsets[i + 1] {
			result[f.nodes[k]] -= f.values[k] * result[i]
		}
	}
}

// HeatSkinning.SolveSystem: preconditioned conjugate gradients.
@(private = "file")
heat_solve :: proc(s: ^Heat_Shared, rhs: []f64) -> (x: []f64, residual: f64) {
	count := len(rhs)
	heap := runtime.heap_allocator()
	x = make([]f64, count, heap)
	r := slice.clone(rhs, heap)
	z := make([]f64, count, heap)
	p := make([]f64, count, heap)
	ap := make([]f64, count, heap)
	defer delete(r, heap)
	defer delete(z, heap)
	defer delete(p, heap)
	defer delete(ap, heap)
	dot :: proc(a, b: []f64) -> f64 {
		sum: f64 = 0
		for i in 0 ..< len(a) {
			sum += a[i] * b[i]
		}
		return sum
	}
	norm := dot(rhs, rhs)
	heat_factor_apply(&s.factor, r, z)
	copy(p, z)
	rz := dot(r, z)
	for iteration := 0; iteration < 4096 && dot(r, r) > norm * 1e-18; iteration += 1 {
		for v in 0 ..< count {
			value := s.diagonal[v] * p[v]
			for e in s.edges[s.offsets[v]:s.offsets[v + 1]] {
				value -= e.weight * p[e.node]
			}
			ap[v] = value
		}
		alpha := rz / dot(p, ap)
		for v in 0 ..< count {
			x[v] += alpha * p[v]
			r[v] -= alpha * ap[v]
		}
		heat_factor_apply(&s.factor, r, z)
		next := dot(r, z)
		beta := next / rz
		for v in 0 ..< count {
			p[v] = z[v] + beta * p[v]
		}
		rz = next
	}
	return x, math.sqrt(dot(r, r) / norm)
}
