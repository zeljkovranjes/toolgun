// Heat-diffusion skinning (HeatSkinning): surface heat with exact source
// visibility and anatomical seed ownership, the screened Laplacian of Baran
// and Popovic (2007) solved per bone, bones in parallel: by default with one
// sparse Cholesky factor shared by every bone (rig_cholesky), exactly as the
// library (rig_exact_active) by conjugate gradients with one shared
// incomplete Cholesky preconditioner.
package domain

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:sync"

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
	edge_nodes:   []i32,
	edge_weights: []f64,
	diagonal:     []f64,
	factor:       Heat_Factor,
	cholesky:     Rig_Cholesky,
	direct:       bool,
	// The conjugate-gradient solves (exact path, or no direct factor):
	// every bone's whole field.
	solutions:    [][]f64,
	residuals:    []f64,
	solved:       []i32,
	// The direct solves: per node the HEAT_TOP strongest clamped fields
	// (top[node * HEAT_TOP:], strongest first, a zero value past the
	// last), each group's vectors in buffers until merged; bad marks a
	// bone whose solve went negative or non-finite.
	top:          []Heat_Top,
	position:     []i32,
	bad:          []bool,
	buffers:      [][]Rig_Cholesky_Lanes,
	batch_first:  int,
	batch_count:  int,
}

// The strongest fields a node keeps: a row needs the maximum + 1 largest
// after the trunk and locality scale them, and heat_row allows a maximum of
// up to 16.
@(private = "file")
HEAT_TOP :: 17

@(private = "file")
Heat_Top :: struct {
	value: f32,
	bone:  i32,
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
	// Everything but the candidates is scratch, gone on return.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	height := rig_character_anatomical_height(character)
	tolerance := height * 1e-5
	mesh := rig_merge(character.meshes, context.temp_allocator)
	n := len(mesh.vertices)
	adjacency := rig_merged_neighbors(character, tolerance)
	digits := rig_skin_regions_detached_digits(&mesh, adjacency, rig.anatomy, context.temp_allocator)
	s := Heat_Shared {
		rig       = rig,
		height    = height,
		tolerance = tolerance,
		trunk     = trunk,
	}
	hands: [Rig_Side][]bool
	if rig.anatomy != nil {
		hand_graph := rig_merged_neighbors(character, height * 0.001)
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
		if area <= f64(height * height) * 1e-12 {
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
	s.edge_nodes = make([]i32, total_edges, context.temp_allocator)
	s.edge_weights = make([]f64, total_edges, context.temp_allocator)
	k := 0
	for l, v in lists {
		s.offsets[v] = i32(k)
		for e in l {
			if e.weight > 0 {
				s.edge_nodes[k] = e.node
				s.edge_weights[k] = e.weight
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
	defer for sources in s.sources {
		delete(sources, runtime.heap_allocator())
	}
	s.distances = make([]f32, count, context.temp_allocator)
	workers := rig_work_workers(count)
	CHUNK :: 512
	rig_parallel_for((count + CHUNK - 1) / CHUNK, workers, &s, proc(data: rawptr, worker, item: int) {
		s := (^Heat_Shared)(data)
		context.allocator = runtime.heap_allocator()
		if rig_cancelled() {
			return
		}
		first, last := item * CHUNK, min((item + 1) * CHUNK, len(s.points))
		eligible := make([dynamic]Heat_Source, 0, 64)
		candidates := make([dynamic]Heat_Source, 0, 16)
		defer delete(eligible)
		defer delete(candidates)
		for v in first ..< last {
			find_sources(s, v, &eligible, &candidates)
		}
	})
	if rig_cancelled() {
		return nil, RIG_CANCELLED
	}
	for sources in s.sources {
		if sources == nil {
			return nil, "No anatomically compatible skinning source exists for a mesh region."
		}
	}
	// Components without a visible source take their nearest sources' heat.
	components := rig_components(Rig_Adjacency{s.offsets, s.edge_nodes}, context.temp_allocator)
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
			s.heat[v] = max(s.mass[v], f64(height * height) * 1e-12) * f64(len(s.sources[v])) / f64(s.distances[v] * s.distances[v])
		}
	}
	s.diagonal = make([]f64, count, context.temp_allocator)
	for v in 0 ..< count {
		sum: f64 = 0
		for weight in s.edge_weights[s.offsets[v]:s.offsets[v + 1]] {
			sum += weight
		}
		s.diagonal[v] = s.heat[v] + sum
	}
	bone_count := len(rig.bones)
	deforming := 0
	for b in rig.bones {
		if b.deform {
			deforming += 1
		}
	}
	rig_progress_stage(.Heat, deforming)
	// The factor lives on the heap, freed as soon as the solves are done.
	heap := runtime.heap_allocator()
	if !rig_exact_active {
		s.cholesky, s.direct = rig_cholesky_make(points, s.offsets, s.edge_nodes, s.edge_weights, s.diagonal, workers, heap)
		if rig_cancelled() {
			return nil, RIG_CANCELLED
		}
	}
	if !s.direct {
		s.factor = heat_factor(&s)
		s.solutions = make([][]f64, bone_count, context.temp_allocator)
	}
	s.residuals = make([]f64, bone_count, context.temp_allocator)
	// The deforming bones some node takes heat from, solved a few at a
	// time: one pass over the matrix and the factor serves them all.
	sourced := make([]bool, bone_count, context.temp_allocator)
	for sources in s.sources {
		for b in sources {
			sourced[b] = true
		}
	}
	solved := make([dynamic]i32, 0, bone_count, context.temp_allocator)
	for b in 0 ..< bone_count {
		if sourced[b] && rig.bones[b].deform {
			append(&solved, i32(b))
		} else if rig.bones[b].deform {
			rig_progress_advance()
		}
	}
	s.solved = solved[:]
	if s.direct {
		// Groups solved a batch at a time, each group's vectors 64 bytes a
		// node; after each batch every node keeps its strongest fields.
		s.position = make([]i32, count, context.temp_allocator)
		for node, at in s.cholesky.order {
			s.position[node] = i32(at)
		}
		s.top = make([]Heat_Top, count * HEAT_TOP, context.temp_allocator)
		s.bad = make([]bool, bone_count, context.temp_allocator)
		groups := (len(solved) + RIG_CHOLESKY_LANES - 1) / RIG_CHOLESKY_LANES
		concurrent := clamp(HEAT_DIRECT_SCRATCH / max(count * size_of(Rig_Cholesky_Lanes), 1), 1, max(workers, 1))
		concurrent = min(concurrent, groups)
		s.buffers = make([][]Rig_Cholesky_Lanes, concurrent, context.temp_allocator)
		for &b in s.buffers {
			b = make([]Rig_Cholesky_Lanes, count, heap)
		}
		for first := 0; first < groups && !rig_cancelled(); first += concurrent {
			s.batch_first, s.batch_count = first, min(concurrent, groups - first)
			rig_parallel_for(s.batch_count, s.batch_count, &s, proc(data: rawptr, worker, item: int) {
				s := (^Heat_Shared)(data)
				if rig_cancelled() {
					return
				}
				group := s.batch_first + item
				bones := s.solved[group * RIG_CHOLESKY_LANES:min((group + 1) * RIG_CHOLESKY_LANES, len(s.solved))]
				heat_solve_direct(s, bones, s.buffers[item])
				for _ in bones {
					rig_progress_advance()
				}
			})
			MERGE_CHUNK :: 4096
			rig_parallel_for((count + MERGE_CHUNK - 1) / MERGE_CHUNK, workers, &s, proc(data: rawptr, worker, item: int) {
				s := (^Heat_Shared)(data)
				for node in item * MERGE_CHUNK ..< min((item + 1) * MERGE_CHUNK, len(s.position)) {
					top := s.top[node * HEAT_TOP:][:HEAT_TOP]
					k := s.position[node]
					for g in 0 ..< s.batch_count {
						group := s.batch_first + g
						bones := s.solved[group * RIG_CHOLESKY_LANES:min((group + 1) * RIG_CHOLESKY_LANES, len(s.solved))]
						for b, l in bones {
							heat_top_insert(top, {f32(max(0, s.buffers[g][k][l])), b})
						}
					}
				}
			})
		}
		for b in s.buffers {
			delete(b, heap)
		}
		rig_cholesky_destroy(&s.cholesky, heap)
		if rig_cancelled() {
			return nil, RIG_CANCELLED
		}
		for b in 0 ..< bone_count {
			if s.bad[b] || s.residuals[b] > 1e-5 {
				return nil, fmt.aprintf("Heat solve failed for %s: residual %.4g.", rig.bones[b].role, s.residuals[b], allocator = allocator)
			}
		}
	} else {
		rig_parallel_for((len(solved) + HEAT_LANES - 1) / HEAT_LANES, workers, &s, proc(data: rawptr, worker, group: int) {
			s := (^Heat_Shared)(data)
			if rig_cancelled() {
				return
			}
			bones := s.solved[group * HEAT_LANES:min((group + 1) * HEAT_LANES, len(s.solved))]
			heat_solve(s, bones)
			for _ in bones {
				rig_progress_advance()
			}
		})
	}
	defer for solution in s.solutions {
		delete(solution, heap)
	}
	if rig_cancelled() {
		return nil, RIG_CANCELLED
	}
	// The solutions become the clamped fields in place.
	field := s.solutions
	for b in 0 ..< len(field) {
		values := field[b]
		if values == nil {
			continue
		}
		bad := s.residuals[b] > 1e-5
		for &x in values {
			if !(x - x == 0) || x < -1e-5 {
				bad = true
			}
			x = max(0, x)
		}
		if bad {
			return nil, fmt.aprintf("Heat solve failed for %s: residual %.4g.", rig.bones[b].role, s.residuals[b], allocator = allocator)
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
	rows := Heat_Rows {
		s           = &s,
		field       = field,
		locality    = &locality,
		attached    = attached,
		maximum     = maximum,
		buffer      = make([]Rig_Influence, count * maximum, context.temp_allocator),
		node_weights = make([][]Rig_Influence, count, context.temp_allocator),
		scratch     = make([]Heat_Row_Scratch, max(workers, 1), context.temp_allocator),
	}
	for &scratch in rows.scratch {
		scratch.w = make([]f64, bone_count, context.temp_allocator)
		scratch.claim = make([]f32, bone_count, context.temp_allocator)
		scratch.dense = make([]f32, bone_count, context.temp_allocator)
	}
	bounds := trunk == nil ? []bool{false} : []bool{true, false}
	outer: for bounded in bounds {
		for prune_first in ([2]bool{false, true}) {
			if len(results) >= limit {
				break outer
			}
			rows.bounded, rows.prune_first, rows.empty = bounded, prune_first, false
			ROW_CHUNK :: 1024
			rig_parallel_for((count + ROW_CHUNK - 1) / ROW_CHUNK, workers, &rows, proc(data: rawptr, worker, item: int) {
				rows := (^Heat_Rows)(data)
				first, last := item * ROW_CHUNK, min((item + 1) * ROW_CHUNK, len(rows.node_weights))
				for v in first ..< last {
					if !heat_row(rows, &rows.scratch[worker], v) {
						sync.atomic_store(&rows.empty, true)
						return
					}
				}
			})
			if rows.empty {
				continue
			}
			node_weights := rows.node_weights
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

// One node's row of a candidate: the clamped fields, bounded by the trunk
// and pruned by locality as the candidate asks, past the strongest maximum
// cut to the next one's level, cleaned up. False for an empty row.
@(private = "file")
Heat_Rows :: struct {
	s:            ^Heat_Shared,
	field:        [][]f64,
	locality:     ^Rig_Skinning_Locality,
	attached:     []bool,
	maximum:      int,
	bounded:      bool,
	prune_first:  bool,
	empty:        bool,
	buffer:       []Rig_Influence,
	node_weights: [][]Rig_Influence,
	scratch:      []Heat_Row_Scratch,
}

@(private = "file")
Heat_Row_Scratch :: struct {
	w:     []f64,
	claim: []f32,
	dense: []f32,
}

@(private = "file")
heat_row :: proc(rows: ^Heat_Rows, scratch: ^Heat_Row_Scratch, v: int) -> bool {
	s := rows.s
	bones := s.rig.bones
	bone_count := len(bones)
	maximum := rows.maximum
	point := s.points[v]
	w := scratch.w
	if s.top != nil {
		slice.zero(w)
		for t in s.top[v * HEAT_TOP:][:HEAT_TOP] {
			if t.value <= 0 {
				break
			}
			w[t.bone] = f64(t.value)
		}
	} else {
		for b in 0 ..< bone_count {
			w[b] = rows.field[b] != nil ? rows.field[b][v] : 0
		}
	}
	if rows.bounded && rows.attached[v] {
		rig_trunk_region_constrain(s.trunk, point, s.trunk_nodes[v], scratch.claim)
		for b in 0 ..< bone_count {
			w[b] *= f64(scratch.claim[b])
		}
	}
	if rows.prune_first && rows.attached[v] {
		for b in 0 ..< bone_count {
			distance := rig_distance(point, rig_closest_on_segment(point, bones[b].position, s.ends[b]))
			t := rig_clamp((distance / rig_skinning_locality_limit(rows.locality, b, point) - 0.72) / 0.24, 0, 1)
			w[b] *= f64(1 - t * t * (3 - 2 * t))
		}
	}
	// The (maximum + 1)th largest value: the library sorts the row for it.
	threshold: f64 = 0
	if bone_count > maximum {
		top: [17]f64
		assert(maximum < len(top))
		count := 0
		for x in w {
			at := count
			for at > 0 && x > top[at - 1] {
				at -= 1
			}
			if at > maximum {
				continue
			}
			for i := min(count, maximum); i > at; i -= 1 {
				top[i] = top[i - 1]
			}
			top[at] = x
			count = min(count + 1, maximum + 1)
		}
		threshold = top[maximum]
	}
	for b in 0 ..< bone_count {
		scratch.dense[b] = f32(max(0, w[b] - threshold))
	}
	out := rows.buffer[v * maximum:(v + 1) * maximum]
	n := cleanup_dense_into(scratch.dense, maximum, out)
	rows.node_weights[v] = out[:n]
	return n > 0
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
		// The library squares in float, then divides in double.
		s.heat[v] = max(s.mass[v], f64(s.height * s.height) * 1e-12) * f64(len(sources)) / f64(s.distances[v] * s.distances[v])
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
		for node in s.edge_nodes[s.offsets[v]:s.offsets[v + 1]] {
			if int(node) < v {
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
		for k in s.offsets[i] ..< s.offsets[i + 1] {
			if int(s.edge_nodes[k]) < i {
				append(&row, Heat_Edge{s.edge_nodes[k], s.edge_weights[k]})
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

// Bones solved together: their vectors interleaved per node, so the
// matrix and the factor are read once for all of them. Each lane does the
// arithmetic of its own solve, in the same order.
@(private = "file")
HEAT_LANES :: 4

@(private = "file")
Heat_Lanes :: [HEAT_LANES]f64

// The preconditioner's forward substitution for row i (rows before it done).
@(private = "file")
heat_factor_forward :: #force_inline proc(f: ^Heat_Factor, i: int, value: Heat_Lanes, result: []Heat_Lanes) {
	value := value
	for k in f.offsets[i] ..< f.offsets[i + 1] {
		value -= f.values[k] * result[f.nodes[k]]
	}
	result[i] = value / f.diagonal[i]
}

// The backward substitution over all rows.
@(private = "file")
heat_factor_backward :: proc(f: ^Heat_Factor, result: []Heat_Lanes) {
	for i := len(result) - 1; i >= 0; i -= 1 {
		result[i] /= f.diagonal[i]
		value := result[i]
		for k in f.offsets[i] ..< f.offsets[i + 1] {
			result[f.nodes[k]] -= f.values[k] * value
		}
	}
}

// HeatSkinning.SolveSystem for up to HEAT_LANES bones: preconditioned
// conjugate gradients, each lane stopping where its own solve does; into
// s.solutions and s.residuals.
@(private = "file")
heat_solve :: proc(s: ^Heat_Shared, bones: []i32) {
	count := len(s.points)
	heap := runtime.heap_allocator()
	block := make([]Heat_Lanes, count * 6, heap)
	defer delete(block, heap)
	x := block[0:count]
	r := block[count:2 * count]
	z := block[2 * count:3 * count]
	p := block[3 * count:4 * count]
	ap := block[4 * count:5 * count]
	rhs := block[5 * count:6 * count]
	for b, l in bones {
		for v in 0 ..< count {
			for source in s.sources[v] {
				if source == b {
					rhs[v][l] = s.heat[v] / f64(len(s.sources[v]))
					break
				}
			}
		}
	}
	dot :: proc(a, b: []Heat_Lanes) -> Heat_Lanes {
		sum: Heat_Lanes
		for i in 0 ..< len(a) {
			sum += a[i] * b[i]
		}
		return sum
	}
	norm := dot(rhs, rhs)
	copy(r, rhs)
	for v in 0 ..< count {
		heat_factor_forward(&s.factor, v, r[v], z)
	}
	heat_factor_backward(&s.factor, z)
	copy(p, z)
	rz := dot(r, z)
	rr := dot(r, r)
	active: [HEAT_LANES]bool
	for l in 0 ..< len(bones) {
		active[l] = true
	}
	for iteration := 0; ; iteration += 1 {
		any := false
		for l in 0 ..< len(bones) {
			active[l] &&= iteration < 4096 && rr[l] > norm[l] * 1e-18
			any ||= active[l]
		}
		if !any || rig_cancelled() {
			break
		}
		pap: Heat_Lanes
		for v in 0 ..< count {
			value := s.diagonal[v] * p[v]
			for k in s.offsets[v] ..< s.offsets[v + 1] {
				value -= s.edge_weights[k] * p[s.edge_nodes[k]]
			}
			ap[v] = value
			pap += p[v] * value
		}
		// A lane that stopped keeps its x and r: its step is zero.
		alpha: Heat_Lanes
		for l in 0 ..< HEAT_LANES {
			if active[l] {
				alpha[l] = rz[l] / pap[l]
			}
		}
		// The step, the residual's norm and the forward substitution in
		// one pass over the nodes.
		rr = {}
		for v in 0 ..< count {
			x[v] += alpha * p[v]
			r[v] -= alpha * ap[v]
			rr += r[v] * r[v]
			heat_factor_forward(&s.factor, v, r[v], z)
		}
		heat_factor_backward(&s.factor, z)
		next := dot(r, z)
		beta: Heat_Lanes
		for l in 0 ..< HEAT_LANES {
			if active[l] {
				beta[l] = next[l] / rz[l]
				rz[l] = next[l]
			}
		}
		for v in 0 ..< count {
			p[v] = z[v] + beta * p[v]
		}
	}
	for b, l in bones {
		values := make([]f64, count, heap)
		for v in 0 ..< count {
			values[v] = x[v][l]
		}
		s.solutions[b] = values
		s.residuals[b] = math.sqrt(rr[l] / norm[l])
	}
}

// The scratch the direct solves may hold at once, in bytes.
@(private = "file")
HEAT_DIRECT_SCRATCH :: 192 << 20

// The same systems by the shared Cholesky factor: two triangular solves per
// group into y (factor order), then each bone's relative residual as its
// solve would report it and whether its field went negative or non-finite.
@(private = "file")
heat_solve_direct :: proc(s: ^Heat_Shared, bones: []i32, y: []Rig_Cholesky_Lanes) {
	count := len(s.points)
	slice.zero(y)
	order := s.cholesky.order
	norm: Rig_Cholesky_Lanes
	for node, k in order {
		sources := s.sources[node]
		for b, l in bones {
			for source in sources {
				if source == b {
					value := s.heat[node] / f64(len(sources))
					y[k][l] = value
					norm[l] += value * value
					break
				}
			}
		}
	}
	rig_cholesky_solve(&s.cholesky, y)
	rr: Rig_Cholesky_Lanes
	bad: [RIG_CHOLESKY_LANES]bool
	for v in 0 ..< count {
		x := y[s.position[v]]
		value := s.diagonal[v] * x
		for k in s.offsets[v] ..< s.offsets[v + 1] {
			value -= s.edge_weights[k] * y[s.position[s.edge_nodes[k]]]
		}
		for b, l in bones {
			for source in s.sources[v] {
				if source == b {
					value[l] -= s.heat[v] / f64(len(s.sources[v]))
					break
				}
			}
			bad[l] ||= !(x[l] - x[l] == 0) || x[l] < -1e-5
		}
		rr += value * value
	}
	for b, l in bones {
		s.residuals[b] = math.sqrt(rr[l] / norm[l])
		s.bad[b] = bad[l]
	}
}

// Into a node's strongest fields: by value, then bone, so the kept set does
// not depend on the order they come in.
@(private = "file")
heat_top_insert :: #force_inline proc(top: []Heat_Top, t: Heat_Top) {
	if t.value <= 0 {
		return
	}
	last := len(top) - 1
	if top[last].value > t.value || top[last].value == t.value && top[last].bone < t.bone {
		return
	}
	at := last
	for at > 0 && (top[at - 1].value < t.value || top[at - 1].value == t.value && top[at - 1].bone > t.bone) {
		top[at] = top[at - 1]
		at -= 1
	}
	top[at] = t
}
