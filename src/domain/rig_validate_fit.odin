// Pose-constrained skin weights: local weights fitted against the signed
// surface volume of every stress pose (Validation/PoseWeightFit.cs), the
// bounded repair that drives it (PoseWeightRepair.cs), coincident seam
// vertices kept together (WeightSeams.cs) and the compact spine candidate
// (SpineWeightSupport.cs). The fit's loss and gradient run over the poses on
// several threads: by default each pose's on its own, summed in pose order;
// on the library-exact path (rig_exact_active) each thread sums a fixed set
// of poses. Neither depends on scheduling.
package domain

import "base:runtime"
import "core:math"
import "core:slice"

// ---- weight seams ----------------------------------------------------------------------

Rig_Seam_Vertex :: struct {
	part, index: i32,
}

// Coincident vertices (material seams) that already have matching weights,
// grouped (WeightSeams). groups[part][vertex] is the group; vertices[group]
// its members.
Rig_Weight_Seams :: struct {
	groups:   [][]i32,
	vertices: [][]Rig_Seam_Vertex,
}

@(private = "file")
seam_match :: proc(a, b: []Rig_Influence) -> bool {
	if len(a) != len(b) {
		return false
	}
	outer: for w in a {
		for x in b {
			if x.bone == w.bone && abs(x.weight - w.weight) <= 1e-6 {
				continue outer
			}
		}
		return false
	}
	return true
}

rig_weight_seams_make :: proc(character: ^Rig_Character, weights: Rig_Weights, allocator := context.allocator) -> Rig_Weight_Seams {
	s: Rig_Weight_Seams
	s.groups = make([][]i32, len(character.meshes), allocator)
	at_point := make(map[[3]f32][dynamic]i32, 1024, context.temp_allocator)
	groups := make([dynamic][dynamic]Rig_Seam_Vertex, context.temp_allocator)
	for mesh, p in character.meshes {
		s.groups[p] = make([]i32, len(mesh.vertices), allocator)
		for point, v in mesh.vertices {
			candidates, found := &at_point[point]
			if !found {
				at_point[point] = make([dynamic]i32, 0, 2, context.temp_allocator)
				candidates = &at_point[point]
			}
			group: i32 = -1
			for g in candidates {
				first := groups[g][0]
				if seam_match(weights[p][v], weights[first.part][first.index]) {
					group = g
					break
				}
			}
			if group < 0 {
				group = i32(len(groups))
				append(candidates, group)
				append(&groups, make([dynamic]Rig_Seam_Vertex, 0, 1, context.temp_allocator))
			}
			s.groups[p][v] = group
			append(&groups[group], Rig_Seam_Vertex{i32(p), i32(v)})
		}
	}
	s.vertices = make([][]Rig_Seam_Vertex, len(groups), allocator)
	for g, i in groups {
		s.vertices[i] = make([]Rig_Seam_Vertex, len(g), allocator)
		copy(s.vertices[i], g[:])
	}
	return s
}

// WeightSeams.Preserved: every group still has one set of weights.
rig_weight_seams_preserved :: proc(s: Rig_Weight_Seams, weights: Rig_Weights) -> bool {
	for group in s.vertices {
		if len(group) < 2 {
			continue
		}
		first := group[0]
		for v in group[1:] {
			if !seam_match(weights[first.part][first.index], weights[v.part][v.index]) {
				return false
			}
		}
	}
	return true
}

// ---- spine support -----------------------------------------------------------------------

// SpineWeightSupport.Compact: torso weight spread over three or more spine
// bones handed to the two adjacent ones nearest its weighted centre.
rig_spine_weight_support_compact :: proc(rig: ^Rig_Generated, allocator := context.allocator) -> Rig_Weights {
	axial := make([dynamic]int, 0, 8, context.temp_allocator)
	for b, i in rig.bones {
		if !b.deform {
			continue
		}
		switch b.role {
		case "Pelvis", "SpineLower", "SpineMid", "SpineUpper", "Chest":
			append(&axial, i)
		}
	}
	if len(axial) < 3 {
		return rig.weights
	}
	for i in 1 ..< len(axial) {
		parent := rig.bones[axial[i]].parent
		for parent >= 0 && parent != axial[i - 1] {
			parent = rig.bones[parent].parent
		}
		if parent < 0 {
			return rig.weights
		}
	}
	index := make([]int, len(rig.bones), context.temp_allocator)
	for &x in index {
		x = -1
	}
	for b, i in axial {
		index[b] = i
	}
	result := make(Rig_Weights, len(rig.weights), allocator)
	for part, p in rig.weights {
		result[p] = make([][]Rig_Influence, len(part), allocator)
		copy(result[p], part)
		for weights, v in part {
			trunk := make([dynamic]Rig_Influence, 0, 8, context.temp_allocator)
			for w in weights {
				if index[w.bone] >= 0 {
					append(&trunk, w)
				}
			}
			if len(trunk) < 2 || len(trunk) == 2 && abs(index[trunk[0].bone] - index[trunk[1].bone]) == 1 {
				continue
			}
			// LINQ's Sum of floats accumulates in double.
			total_sum: f64
			center: [3]f32
			for w in trunk {
				total_sum += f64(w.weight)
			}
			total := f32(total_sum)
			if total <= 0 {
				continue
			}
			for w in trunk {
				center += rig.bones[w.bone].position * w.weight
			}
			center /= total
			pair := -1
			best := math.INF_F32
			blend: f32
			for i := 0; i + 1 < len(axial); i += 1 {
				a, b := rig.bones[axial[i]].position, rig.bones[axial[i + 1]].position
				length := rig_distance_sq(a, b)
				if length <= 0 {
					continue
				}
				nearest := rig_closest_on_segment(center, a, b)
				distance := rig_distance_sq(center, nearest)
				if distance >= best {
					continue
				}
				best, pair = distance, i
				blend = rig_clamp(rig_dot(nearest - a, b - a) / length, 0, 1)
			}
			if pair < 0 {
				continue
			}
			kept := make([dynamic]Rig_Influence, 0, len(weights) + 2, context.temp_allocator)
			for w in weights {
				if index[w.bone] < 0 {
					append(&kept, w)
				}
			}
			append(&kept, Rig_Influence{i32(axial[pair]), total * (1 - blend)}, Rig_Influence{i32(axial[pair + 1]), total * blend})
			result[p][v] = rig_skinning_cleanup(kept[:], len(rig.bones), rig.profile.maximum_influences, allocator)
		}
	}
	return result
}

// ---- the fit ------------------------------------------------------------------------------

@(private = "file")
VOLUME_MARGIN :: 0.05
@(private = "file")
STRETCH_MARGIN :: 3.8

@(private = "file")
Fit_Face :: struct {
	a, b, c:    i32,
	normal:     [3]f32,
	area:       f32,
	ab, bc, ca: f32,
}

@(private = "file")
Fit_Sample :: struct {
	positions: [][3]f32,
	rotations: []quaternion128,
	// Per weight slot: where its bone carries the vertex, less the vertex.
	delta:     [][3]f32,
	// The faces any of whose bones turn, and their vertices.
	faces:     []i32,
	vertices:  []i32,
	// Per face corner slot: the face normal its bone carries; nil when too
	// many to keep.
	carried:   [][3]f32,
	// Without them, on the port's faster path: each bone's rotation as a
	// matrix, cheaper to apply than the quaternion.
	matrices:  []matrix[3, 3]f32,
}

@(private = "file")
Fit :: struct {
	height:            f32,
	slot_start:        []int,
	slot_bone:         []i32,
	editable:          []bool,
	point:             [][3]f32,
	faces:             []Fit_Face,
	corner_start:      []int,
	samples:           []Fit_Sample,
	violation_penalty: f64,
	// Per worker: positions and a gradient to sum.
	points:            [][][3]f32,
	gradients:         [][]f64,
	losses:            []f64,
	workers:           int,
	// The port's faster path (not rig_exact_active): a loss and gradient
	// per pose, the poses shared out to whichever thread is free, heaviest
	// first, and summed in pose order.
	per_sample:        bool,
	sample_order:      []i32,
	sample_gradients:  [][]f64,
	sample_losses:     []f64,
}

@(private = "file")
Correction :: struct {
	s, y:         []f64,
	rho, scale:   f64,
}

// PoseWeightFit.Solve: new weights for the faces around each fold, fitted
// against every pose; trials stay private until the caller validates them.
rig_pose_weight_fit_solve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry, initial: Rig_Validation_Report, seams: Rig_Weight_Seams, expand_support, repair_support: bool, iterations: int, prioritize := false) -> Rig_Weights {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)
	context.temp_allocator = scratch

	violation_penalty: f64 = prioritize ? 1000 : 0
	roles := rig_roles(rig, scratch)
	specs := make([dynamic]Rig_Stress_Pose, 0, len(geometry.poses), scratch)
	for p in geometry.poses {
		if rig_deformation_is_applicable(p, roles) {
			append(&specs, p)
		}
	}
	transforms := make([]Rig_Bone_Transforms, len(specs), scratch)
	for s, i in specs {
		transforms[i] = rig_validation_transforms(geometry, rig, s, scratch)
	}
	meshes := character.meshes
	height := geometry.height
	faces_all := rig_validation_faces(geometry)
	neighbors := rig_validation_neighbors(geometry)
	seeds := make([][]bool, len(meshes), scratch)
	editable := make([][]bool, len(meshes), scratch)
	// The bones each seed's supports want, per vertex a list through
	// support_entries (support_head[p][v], -1 for none).
	Support_Entry :: struct {
		bone:  i32,
		value: f32,
		next:  i32,
	}
	support_head := make([][]i32, len(meshes), scratch)
	support_entries := make([dynamic]Support_Entry, 0, 64, scratch)
	for m, p in meshes {
		seeds[p] = make([]bool, len(m.vertices), scratch)
		editable[p] = make([]bool, len(m.vertices), scratch)
	}
	// Per bone: a sum and the stamp of the vertex it belongs to.
	bone_sum := make([]f32, len(rig.bones), scratch)
	bone_mark := make([]u32, len(rig.bones), scratch)
	bone_touched := make([dynamic]i32, 0, len(rig.bones), scratch)
	stamp: u32
	total_vertices := 0
	for m in meshes {
		total_vertices += len(m.vertices)
	}
	// Each failing pose finds its seeds on a thread of its own: the corners
	// of the faces that fold, tear or collapse, in face order, each with the
	// strongest neighbouring bone that would move it apart (bone -1 for
	// none). They are merged in pose order, as one pose after another would.
	Seed_Mark :: struct {
		part, vertex, bone: i32,
		sum:                f32,
	}
	Seed_Work :: struct {
		character:  ^Rig_Character,
		rig:        ^Rig_Generated,
		transforms: []Rig_Bone_Transforms,
		faces:      [][]Rig_Bind_Triangle,
		neighbors:  []Rig_Adjacency,
		height:     f32,
		failing:    []int,
		marks:      [][dynamic]Seed_Mark,
		buffers:    [][][][3]f32,
		sums:       [][]f32,
		stamps:     [][]u32,
		counters:   []u32,
		touched:    [][dynamic]i32,
	}
	failing := make([dynamic]int, 0, len(specs), scratch)
	for sample in 0 ..< len(specs) {
		report := initial.stress_tests[sample]
		if !(report.reversed_triangles == 0 && report.maximum_stretch <= 4 && report.minimum_area_ratio >= .025) {
			append(&failing, sample)
		}
	}
	seed_workers := clamp(rig_work_workers(total_vertices), 1, max(1, len(failing)))
	work := Seed_Work {
		character  = character,
		rig        = rig,
		transforms = transforms,
		faces      = faces_all,
		neighbors  = neighbors,
		height     = height,
		failing    = failing[:],
		marks      = make([][dynamic]Seed_Mark, len(failing), scratch),
		buffers    = make([][][][3]f32, seed_workers, scratch),
		sums       = make([][]f32, seed_workers, scratch),
		stamps     = make([][]u32, seed_workers, scratch),
		counters   = make([]u32, seed_workers, scratch),
		touched    = make([][dynamic]i32, seed_workers, scratch),
	}
	for w in 0 ..< seed_workers {
		work.buffers[w] = make_pose_buffers(character, scratch)
		work.sums[w] = make([]f32, len(rig.bones), scratch)
		work.stamps[w] = make([]u32, len(rig.bones), scratch)
		work.touched[w] = make([dynamic]i32, 0, len(rig.bones), scratch)
	}
	rig_parallel_for(len(failing), seed_workers, &work, proc(data: rawptr, worker, item: int) {
		work := (^Seed_Work)(data)
		rig := work.rig
		height := work.height
		t := work.transforms[work.failing[item]]
		buffer := work.buffers[worker]
		bone_sum, bone_mark := work.sums[worker], work.stamps[worker]
		bone_touched := &work.touched[worker]
		stamp := &work.counters[worker]
		marks := make([dynamic]Seed_Mark, 0, 64, runtime.heap_allocator())
		rig_deformation_apply_transforms(work.character, rig, t.positions, t.rotations, buffer, 1)
		posed :: proc(t: Rig_Bone_Transforms, rig: ^Rig_Generated, point: [3]f32, b: i32) -> [3]f32 {
			return t.positions[b] + rig_rotate(t.rotations[b], point - rig.bones[b].position)
		}
		for p in 0 ..< len(work.character.meshes) {
			dst := buffer[p]
			weights := rig.weights[p]
			for f in work.faces[p] {
				if !face_failing(f, dst, weights, t.rotations, height) {
					continue
				}
				for v in ([3]i32{f.a, f.b, f.c}) {
					mark := Seed_Mark{i32(p), v, -1, 0}
					defer append(&marks, mark)
					point := work.character.meshes[p].vertices[v]
					row := weights[v]
					first := posed(t, rig, point, row[0].bone)
					rigid := true
					for w in row {
						if rig_distance(posed(t, rig, point, w.bone), first) > height * 1e-5 {
							rigid = false
							break
						}
					}
					if !rigid {
						continue
					}
					// The strongest neighbouring bone that would move this vertex apart.
					stamp^ += 1
					clear(bone_touched)
					for n in rig_neighbors_of(work.neighbors[p], int(v)) {
						for w in weights[n] {
							in_row := false
							for old in row {
								if old.bone == w.bone {
									in_row = true
								}
							}
							if !in_row && rig_distance(posed(t, rig, point, w.bone), first) > height * 1e-5 {
								if bone_mark[w.bone] != stamp^ {
									bone_mark[w.bone] = stamp^
									bone_sum[w.bone] = 0
									append(bone_touched, w.bone)
								}
								bone_sum[w.bone] += w.weight
							}
						}
					}
					for bone in bone_touched {
						sum := bone_sum[bone]
						if mark.bone < 0 || sum > mark.sum || sum == mark.sum && bone < mark.bone {
							mark.bone, mark.sum = bone, sum
						}
					}
				}
			}
		}
		work.marks[item] = marks
	})
	any_seed := false
	for &marks in work.marks {
		for m in marks {
			p, v := int(m.part), m.vertex
			seeds[p][v] = true
			any_seed = true
			if m.bone < 0 {
				continue
			}
			if support_head[p] == nil {
				support_head[p] = make([]i32, len(meshes[p].vertices), scratch)
				slice.fill(support_head[p], -1)
			}
			found := false
			for e := support_head[p][v]; e >= 0; e = support_entries[e].next {
				if support_entries[e].bone == m.bone {
					support_entries[e].value += m.sum
					found = true
					break
				}
			}
			if !found {
				append(&support_entries, Support_Entry{m.bone, m.sum, support_head[p][v]})
				support_head[p][v] = i32(len(support_entries) - 1)
			}
		}
		delete(marks)
	}
	if !any_seed {
		return rig.weights
	}
	for p in 0 ..< len(meshes) {
		copy(editable[p], seeds[p])
	}
	close_seams :: proc(editable: [][]bool, seams: Rig_Weight_Seams, scratch: runtime.Allocator) {
		closed := make([]bool, len(seams.vertices), scratch)
		for e, p in editable {
			for on, v in e {
				if on {
					closed[seams.groups[p][v]] = true
				}
			}
		}
		for on, g in closed {
			if on {
				for v in seams.vertices[g] {
					editable[v.part][v.index] = true
				}
			}
		}
	}
	close_seams(editable, seams, scratch)
	for _ in 0 ..< 2 {
		grown := make([][]bool, len(meshes), scratch)
		for e, p in editable {
			grown[p] = make([]bool, len(e), scratch)
			copy(grown[p], e)
			for on, v in e {
				if on {
					for n in rig_neighbors_of(neighbors[p], v) {
						grown[p][n] = true
					}
				}
			}
		}
		editable = grown
		close_seams(editable, seams, scratch)
	}
	if repair_support {
		radius := height * .03
		distance := make([][]f32, len(meshes), scratch)
		for m, p in meshes {
			distance[p] = make([]f32, len(m.vertices), scratch)
			for &d in distance[p] {
				d = math.INF_F32
			}
		}
		// Seam aliases share a vertex's distance; the queue is per part with
		// the part in the high bits.
		Item :: struct {
			v:    Rig_Seam_Vertex,
			cost: f32,
		}
		queue := make([dynamic]Item, 0, 256, scratch)
		// Not named push and pop: inside, pop would call itself instead of
		// the builtin and recurse until the stack runs out.
		queue_push :: proc(q: ^[dynamic]Item, it: Item) {
			append(q, it)
			i := len(q) - 1
			for i > 0 {
				parent := (i - 1) / 2
				if q[parent].cost <= q[i].cost {
					break
				}
				q[parent], q[i] = q[i], q[parent]
				i = parent
			}
		}
		queue_pop :: proc(q: ^[dynamic]Item) -> Item {
			top := q[0]
			last := pop(q)
			if len(q) > 0 {
				q[0] = last
				i := 0
				for {
					l, r := 2 * i + 1, 2 * i + 2
					s := i
					if l < len(q) && q[l].cost < q[s].cost {
						s = l
					}
					if r < len(q) && q[r].cost < q[s].cost {
						s = r
					}
					if s == i {
						break
					}
					q[i], q[s] = q[s], q[i]
					i = s
				}
			}
			return top
		}
		visit :: proc(q: ^[dynamic]Item, distance: [][]f32, radius: f32, p, v: i32, value: f32) {
			if value > radius || value >= distance[p][v] {
				return
			}
			distance[p][v] = value
			queue_push(q, {{p, v}, value})
		}
		for s, p in seeds {
			for on, v in s {
				if on {
					visit(&queue, distance, radius, i32(p), i32(v), 0)
				}
			}
		}
		for len(queue) > 0 {
			it := queue_pop(&queue)
			if it.cost > distance[it.v.part][it.v.index] {
				continue
			}
			editable[it.v.part][it.v.index] = true
			for alias in seams.vertices[seams.groups[it.v.part][it.v.index]] {
				visit(&queue, distance, radius, alias.part, alias.index, it.cost)
			}
			point := meshes[it.v.part].vertices[it.v.index]
			for n in rig_neighbors_of(neighbors[it.v.part], int(it.v.index)) {
				visit(&queue, distance, radius, it.v.part, n, it.cost + rig_distance(point, meshes[it.v.part].vertices[n]))
			}
		}
	}

	// The fitted vertices: one per seam group, in part then index order.
	ends := rig_geometry_segment_ends(rig, scratch)
	locality := rig_skinning_locality_make(character, rig, ends)
	group_index := make([]i32, len(seams.vertices), scratch)
	for &g in group_index {
		g = -1
	}
	Vertex :: struct {
		aliases:  []Rig_Seam_Vertex,
		point:    [3]f32,
		bones:    []i32,
		initial:  []f64,
		caps:     []f64,
		editable: bool,
	}
	vertices := make([dynamic]Vertex, 0, 1024, scratch)
	faces := make([dynamic]Fit_Face, 0, 1024, scratch)
	far :: proc(rig: ^Rig_Generated, ends: [][3]f32, locality: ^Rig_Skinning_Locality, point: [3]f32, bone: i32) -> bool {
		return rig_distance(point, rig_closest_on_segment(point, rig.bones[bone].position, ends[bone])) > rig_skinning_locality_limit(locality, int(bone), point)
	}
	for p in 0 ..< len(meshes) {
		indices := make([]i32, len(meshes[p].vertices), scratch)
		used := make([]bool, len(meshes[p].vertices), scratch)
		selected := make([dynamic]Rig_Bind_Triangle, 0, 64, scratch)
		for f in faces_all[p] {
			if editable[p][f.a] || editable[p][f.b] || editable[p][f.c] {
				append(&selected, f)
				used[f.a], used[f.b], used[f.c] = true, true, true
			}
		}
		for on, v in used {
			if !on {
				continue
			}
			group := seams.groups[p][v]
			if group_index[group] >= 0 {
				indices[v] = group_index[group]
				continue
			}
			aliases := seams.vertices[group]
			weights := rig.weights[p][v]
			point := meshes[p].vertices[v]
			if repair_support {
				// The bone the aliases' supports want most.
				stamp += 1
				clear(&bone_touched)
				for a in aliases {
					if support_head[a.part] == nil {
						continue
					}
					for e := support_head[a.part][a.index]; e >= 0; e = support_entries[e].next {
						entry := support_entries[e]
						if bone_mark[entry.bone] != stamp {
							bone_mark[entry.bone] = stamp
							bone_sum[entry.bone] = 0
							append(&bone_touched, entry.bone)
						}
						bone_sum[entry.bone] += entry.value
					}
				}
				extra: i32 = -1
				best: f32
				for bone in bone_touched {
					value := bone_sum[bone]
					if extra < 0 || value > best || value == best && bone < extra {
						extra, best = bone, value
					}
				}
				if extra >= 0 {
					ranked := make([]Rig_Influence, len(weights), scratch)
					copy(ranked, weights)
					slice.stable_sort_by(ranked, proc(a, b: Rig_Influence) -> bool {return a.weight > b.weight})
					proposed := make([dynamic]Rig_Influence, 0, len(ranked) + 1, scratch)
					append(&proposed, ..ranked[:min(len(ranked), rig.profile.maximum_influences - 1)])
					append(&proposed, Rig_Influence{extra, .01})
					replacement := rig_skinning_cleanup(proposed[:], len(rig.bones), rig.profile.maximum_influences, scratch)
					allowed := !far(rig, ends, &locality, point, extra)
					for a in aliases {
						allowed &&= rig_validation_allows(geometry, int(a.part), int(a.index), point, replacement)
					}
					if allowed {
						weights = replacement
					}
				}
			}
			if expand_support && editable[p][v] {
				// Retained bones get the stamp before the sums take theirs.
				stamp += 1
				retained := stamp
				for w in weights {
					bone_mark[w.bone] = retained
				}
				stamp += 1
				clear(&bone_touched)
				for a in aliases {
					for n in rig_neighbors_of(neighbors[a.part], int(a.index)) {
						for w in rig.weights[a.part][n] {
							if bone_mark[w.bone] == retained {
								continue
							}
							if bone_mark[w.bone] != stamp {
								bone_mark[w.bone] = stamp
								bone_sum[w.bone] = 0
								append(&bone_touched, w.bone)
							}
							bone_sum[w.bone] += w.weight
						}
					}
				}
				Ranked :: struct {
					bone: i32,
					sum:  f32,
				}
				ranked := make([dynamic]Ranked, 0, len(bone_touched), scratch)
				for bone in bone_touched {
					append(&ranked, Ranked{bone, bone_sum[bone]})
				}
				slice.sort_by(ranked[:], proc(a, b: Ranked) -> bool {return a.sum != b.sum ? a.sum > b.sum : a.bone < b.bone})
				grown := make([dynamic]Rig_Influence, 0, len(weights) + 4, scratch)
				append(&grown, ..weights)
				taken := 0
				for r in ranked {
					if taken >= 4 {
						break
					}
					ok := !far(rig, ends, &locality, point, r.bone)
					for a in aliases {
						ok &&= rig_validation_influence_allowed(geometry, int(a.part), int(a.index), int(r.bone))
					}
					if ok {
						append(&grown, Rig_Influence{r.bone, 0})
						taken += 1
					}
				}
				weights = grown[:]
			}
			item := Vertex {
				aliases  = aliases,
				point    = point,
				bones    = make([]i32, len(weights), scratch),
				initial  = make([]f64, len(weights), scratch),
				caps     = make([]f64, len(weights), scratch),
				editable = editable[p][v] && len(weights) > 1,
			}
			for w, i in weights {
				item.bones[i] = w.bone
				item.initial[i] = f64(w.weight)
				item.caps[i] = far(rig, ends, &locality, point, w.bone) ? max(f64(w.weight), .05) : 1
			}
			if geometry.allowed != nil {
				for w, i in weights {
					for a in aliases {
						if !geometry.allowed(geometry.allowed_data, int(a.part), int(a.index), int(w.bone)) {
							item.caps[i] = 0
						}
					}
				}
			}
			if geometry.trunk != nil {
				in_trunk := false
				for a in aliases {
					in_trunk ||= geometry.trunk.vertices[a.part][a.index]
				}
				if in_trunk {
					for w, i in weights {
						for &attachment in geometry.trunk.attachments {
							if rig_trunk_attachment_support(&attachment, point) == 0 && attachment.moving[w.bone] {
								item.caps[i] = f64(w.weight)
								break
							}
						}
					}
				}
			}
			index := i32(len(vertices))
			indices[v] = index
			group_index[group] = index
			append(&vertices, item)
		}
		for f in selected {
			append(&faces, Fit_Face{indices[f.a], indices[f.b], indices[f.c], f.normal, f.area, f.ab, f.bc, f.ca})
		}
	}

	// Flat weight slots.
	nv := len(vertices)
	fit := Fit {
		height            = height,
		slot_start        = make([]int, nv + 1, scratch),
		editable          = make([]bool, nv, scratch),
		point             = make([][3]f32, nv, scratch),
		faces             = faces[:],
		violation_penalty = violation_penalty,
	}
	for v, i in vertices {
		fit.slot_start[i + 1] = fit.slot_start[i] + len(v.bones)
		fit.editable[i] = v.editable
		fit.point[i] = v.point
	}
	slots := fit.slot_start[nv]
	fit.slot_bone = make([]i32, slots, scratch)
	initial_values := make([]f64, slots, scratch)
	caps := make([]f64, slots, scratch)
	for v, i in vertices {
		copy(fit.slot_bone[fit.slot_start[i]:], v.bones)
		copy(initial_values[fit.slot_start[i]:], v.initial)
		copy(caps[fit.slot_start[i]:], v.caps)
	}
	active := make([]bool, len(rig.bones), scratch)
	for b in fit.slot_bone {
		active[b] = true
	}
	samples := make([dynamic]Fit_Sample, 0, len(transforms), scratch)
	for t in transforms {
		duplicate := false
		for s in samples {
			same := true
			for on, b in active {
				if on && (s.positions[b] != t.positions[b] || s.rotations[b] != t.rotations[b]) {
					same = false
					break
				}
			}
			if same {
				duplicate = true
				break
			}
		}
		if duplicate {
			continue
		}
		append(&samples, Fit_Sample{positions = t.positions, rotations = t.rotations})
	}
	fit.corner_start = make([]int, len(faces) * 3 + 1, scratch)
	for f, i in faces {
		fit.corner_start[i * 3 + 1] = fit.corner_start[i * 3] + int(fit.slot_start[f.a + 1] - fit.slot_start[f.a])
		fit.corner_start[i * 3 + 2] = fit.corner_start[i * 3 + 1] + int(fit.slot_start[f.b + 1] - fit.slot_start[f.b])
		fit.corner_start[i * 3 + 3] = fit.corner_start[i * 3 + 2] + int(fit.slot_start[f.c + 1] - fit.slot_start[f.c])
	}
	corners := fit.corner_start[len(faces) * 3]
	keep_carried := i64(corners) * i64(len(samples)) <= 8_000_000
	// Each sample's slots, faces and carried normals on a thread of its
	// own; the arrays are made here, the arena being the caller's.
	Sample_Build :: struct {
		fit:     ^Fit,
		rig:     ^Rig_Generated,
		samples: []Fit_Sample,
		height:  f32,
		moved:   [][]bool,
		used:    [][]bool,
	}
	sample_workers := clamp(rig_work_workers(slots * len(samples) * 8), 1, max(1, len(samples)))
	build := Sample_Build{&fit, rig, samples[:], height, make([][]bool, sample_workers, scratch), make([][]bool, sample_workers, scratch)}
	for w in 0 ..< sample_workers {
		build.moved[w] = make([]bool, nv, scratch)
		build.used[w] = make([]bool, nv, scratch)
	}
	for &sample in samples {
		sample.delta = make([][3]f32, slots, scratch)
		sample.faces = make([]i32, len(faces), scratch)
		sample.vertices = make([]i32, nv, scratch)
		if keep_carried {
			sample.carried = make([][3]f32, corners, scratch)
		} else if !rig_exact_active {
			sample.matrices = make([]matrix[3, 3]f32, len(sample.rotations), scratch)
		}
	}
	rig_parallel_for(len(samples), sample_workers, &build, proc(data: rawptr, worker, item: int) {
		build := (^Sample_Build)(data)
		fit := build.fit
		rig := build.rig
		sample := &build.samples[item]
		nv := len(fit.point)
		for i in 0 ..< nv {
			for k in fit.slot_start[i] ..< fit.slot_start[i + 1] {
				b := fit.slot_bone[k]
				sample.delta[k] = sample.positions[b] + rig_rotate(sample.rotations[b], fit.point[i] - rig.bones[b].position) - fit.point[i]
			}
		}
		moved, used := build.moved[worker], build.used[worker]
		slice.zero(used)
		for i in 0 ..< nv {
			moved[i] = false
			for k in fit.slot_start[i] ..< fit.slot_start[i + 1] {
				b := fit.slot_bone[k]
				if sample.rotations[b] != 1 || rig_distance(sample.positions[b], rig.bones[b].position) > build.height * 1e-6 {
					moved[i] = true
					break
				}
			}
		}
		count := 0
		for f, i in fit.faces {
			if moved[f.a] || moved[f.b] || moved[f.c] {
				sample.faces[count] = i32(i)
				count += 1
				used[f.a], used[f.b], used[f.c] = true, true, true
			}
		}
		sample.faces = sample.faces[:count]
		count = 0
		for on, i in used {
			if on {
				sample.vertices[count] = i32(i)
				count += 1
			}
		}
		sample.vertices = sample.vertices[:count]
		if sample.carried != nil {
			for f, i in fit.faces {
				at := fit.corner_start[i * 3]
				for v in ([3]i32{f.a, f.b, f.c}) {
					for k in fit.slot_start[v] ..< fit.slot_start[v + 1] {
						sample.carried[at] = rig_rotate(sample.rotations[fit.slot_bone[k]], f.normal)
						at += 1
					}
				}
			}
		} else if sample.matrices != nil {
			for q, b in sample.rotations {
				x, y, z, w := q.x, q.y, q.z, q.w
				sample.matrices[b] = {
					1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y),
					2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x),
					2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y),
				}
			}
		}
	})
	fit.samples = samples[:]
	fit.workers = clamp(rig_work_workers(slots * len(samples) * 8), 1, max(1, len(samples)))
	fit.points = make([][][3]f32, fit.workers, scratch)
	for w in 0 ..< fit.workers {
		fit.points[w] = make([][3]f32, nv, scratch)
	}
	fit.per_sample = !rig_exact_active
	if fit.per_sample {
		fit.sample_order = make([]i32, len(samples), scratch)
		fit.sample_gradients = make([][]f64, len(samples), scratch)
		fit.sample_losses = make([]f64, len(samples), scratch)
		for s in 0 ..< len(samples) {
			fit.sample_order[s] = i32(s)
			fit.sample_gradients[s] = make([]f64, slots, scratch)
		}
		context.user_ptr = &fit
		slice.sort_by(fit.sample_order, proc(a, b: i32) -> bool {
			fit := (^Fit)(context.user_ptr)
			return len(fit.samples[a].faces) > len(fit.samples[b].faces) || len(fit.samples[a].faces) == len(fit.samples[b].faces) && a < b
		})
	} else {
		fit.gradients = make([][]f64, fit.workers, scratch)
		fit.losses = make([]f64, fit.workers, scratch)
		for w in 0 ..< fit.workers {
			fit.gradients[w] = make([]f64, slots, scratch)
		}
	}

	weights_now := make([]f64, slots, scratch)
	copy(weights_now, initial_values)
	candidate := make([]f64, slots, scratch)
	gradient := make([]f64, slots, scratch)
	previous_gradient := make([]f64, slots, scratch)
	previous := make([]f64, slots, scratch)
	direction := make([]f64, slots, scratch)
	history := make([dynamic]Correction, 0, 9, scratch)
	for iteration in 0 ..< iterations {
		loss := fit_evaluate(&fit, weights_now, gradient)
		max_gradient, ss, sy: f64
		for v in 0 ..< nv {
			row := gradient[fit.slot_start[v]:fit.slot_start[v + 1]]
			mean: f64
			for g in row {
				mean += g
			}
			mean /= f64(len(row))
			for &g, i in row {
				k := fit.slot_start[v] + i
				g = fit.editable[v] ? g - mean : 0
				s := weights_now[k] - previous[k]
				y := g - previous_gradient[k]
				ss += s * s
				sy += s * y
				max_gradient = max(max_gradient, abs(g))
			}
		}
		if loss < 1e-9 || max_gradient < 1e-10 {
			break
		}
		if iteration > 0 && sy > 1e-12 && ss > 1e-12 {
			c := Correction {
				s = make([]f64, slots, scratch),
				y = make([]f64, slots, scratch),
			}
			yy: f64
			for k in 0 ..< slots {
				c.s[k] = weights_now[k] - previous[k]
				c.y[k] = gradient[k] - previous_gradient[k]
				yy += c.y[k] * c.y[k]
			}
			c.rho = 1 / sy
			c.scale = sy / max(yy, 1e-12)
			append(&history, c)
			if len(history) > 8 {
				ordered_remove(&history, 0)
			}
		}
		copy(direction, gradient)
		alpha := make([]f64, len(history), scratch)
		for h := len(history) - 1; h >= 0; h -= 1 {
			alpha[h] = history[h].rho * dot64(history[h].s, direction)
			add64(direction, history[h].y, -alpha[h])
		}
		scale := len(history) > 0 ? history[len(history) - 1].scale : .01 / max(max_gradient, 1e-6)
		for &d in direction {
			d *= scale
		}
		for h in 0 ..< len(history) {
			beta := history[h].rho * dot64(history[h].y, direction)
			add64(direction, history[h].s, alpha[h] - beta)
		}
		step: f64 = 1
		improved := false
		for search := 0; search < 14; search, step = search + 1, step * .5 {
			for v in 0 ..< nv {
				for k in fit.slot_start[v] ..< fit.slot_start[v + 1] {
					candidate[k] = weights_now[k] - step * direction[k]
				}
				if fit.editable[v] {
					project(candidate[fit.slot_start[v]:fit.slot_start[v + 1]], caps[fit.slot_start[v]:fit.slot_start[v + 1]])
				}
			}
			next := fit_evaluate(&fit, candidate, nil)
			if next < loss - 1e-12 {
				copy(previous, weights_now)
				copy(previous_gradient, gradient)
				copy(weights_now, candidate)
				improved = true
				break
			}
		}
		if !improved {
			break
		}
	}
	// The result shares every row it does not change.
	result := make(Rig_Weights, len(rig.weights))
	for part, p in rig.weights {
		result[p] = make([][]Rig_Influence, len(part))
		copy(result[p], part)
	}
	for item, v in vertices {
		if !item.editable {
			continue
		}
		row := make([dynamic]Rig_Influence, 0, len(item.bones), scratch)
		for b, i in item.bones {
			w := f32(weights_now[fit.slot_start[v] + i])
			if w > 1e-8 {
				append(&row, Rig_Influence{b, w})
			}
		}
		fitted: []Rig_Influence
		if expand_support {
			fitted = rig_skinning_cleanup(row[:], len(rig.bones), rig.profile.maximum_influences, context.allocator)
		} else {
			fitted = make([]Rig_Influence, len(row))
			copy(fitted, row[:])
		}
		for alias in item.aliases {
			result[alias.part][alias.index] = fitted
		}
	}
	return result
}

// Whether a posed face folds, collapses or stretches past the stress
// limits (the faces the fit seeds from); the cheap measures first.
@(private = "file")
face_failing :: #force_inline proc(f: Rig_Bind_Triangle, dst: [][3]f32, weights: [][]Rig_Influence, rotations: []quaternion128, height: f32) -> bool {
	if f.area <= height * height * 1e-10 {
		return false
	}
	normal := rig_cross(dst[f.b] - dst[f.a], dst[f.c] - dst[f.a])
	if rig_length(normal) / f.area < .025 {
		return true
	}
	for e in 0 ..< 3 {
		a, b, length := rig_bind_triangle_edge(f, e)
		if length > height * 1e-6 && rig_distance(dst[a], dst[b]) / length > 4 {
			return true
		}
	}
	return rig_surface_alignment(f.normal, normal, weights[f.a], weights[f.b], weights[f.c], rotations) < RIG_REVERSAL_LIMIT
}

@(private = "file")
dot64 :: proc(a, b: []f64) -> (r: f64) {
	for x, i in a {
		r += x * b[i]
	}
	return
}

@(private = "file")
add64 :: proc(a, b: []f64, scale: f64) {
	for &x, i in a {
		x += scale * b[i]
	}
}

// Onto the capped simplex: sum one, each weight within [0, cap].
@(private = "file")
project :: proc(values, caps: []f64) {
	low, high := math.INF_F64, -math.INF_F64
	for v, i in values {
		low = min(low, v - caps[i])
		high = max(high, v)
	}
	for _ in 0 ..< 40 {
		lambda := (low + high) * .5
		sum: f64
		for v, i in values {
			sum += clamp(v - lambda, 0, caps[i])
		}
		if sum > 1 {
			low = lambda
		} else {
			high = lambda
		}
	}
	lambda := (low + high) * .5
	for &v, i in values {
		v = clamp(v - lambda, 0, caps[i])
	}
}

@(private = "file")
Evaluate_Job :: struct {
	fit:      ^Fit,
	values:   []f64,
	gradient: bool,
}

// The loss over every sample; gradient, when given, receives d loss / d weight.
@(private = "file")
fit_evaluate :: proc(fit: ^Fit, values: []f64, gradient: []f64) -> f64 {
	job := Evaluate_Job{fit, values, gradient != nil}
	if fit.per_sample {
		rig_parallel_for(len(fit.samples), fit.workers, &job, proc(raw: rawptr, worker, item: int) {
			job := (^Evaluate_Job)(raw)
			fit := job.fit
			s := fit.sample_order[item]
			sample := &fit.samples[s]
			g: []f64
			if job.gradient {
				g = fit.sample_gradients[s]
				for v in sample.vertices {
					slice.zero(g[fit.slot_start[v]:fit.slot_start[v + 1]])
				}
			}
			fit.sample_losses[s] = sample_loss(fit, sample, job.values, g, fit.points[worker])
		})
	} else {
		rig_parallel_for(fit.workers, fit.workers, &job, proc(raw: rawptr, _, worker: int) {
			job := (^Evaluate_Job)(raw)
			fit := job.fit
			g := job.gradient ? fit.gradients[worker] : nil
			if g != nil {
				slice.zero(g)
			}
			loss: f64
			for s := worker; s < len(fit.samples); s += fit.workers {
				loss += sample_loss(fit, &fit.samples[s], job.values, g, fit.points[worker])
			}
			fit.losses[worker] = loss
		})
	}
	loss: f64
	if fit.per_sample {
		for s in fit.sample_losses {
			loss += s
		}
		if gradient != nil {
			slice.zero(gradient)
			for &sample, s in fit.samples {
				g := fit.sample_gradients[s]
				for v in sample.vertices {
					for k in fit.slot_start[v] ..< fit.slot_start[v + 1] {
						gradient[k] += g[k]
					}
				}
			}
		}
		return loss
	}
	for w in 0 ..< fit.workers {
		loss += fit.losses[w]
	}
	if gradient != nil {
		copy(gradient, fit.gradients[0])
		for w in 1 ..< fit.workers {
			for x, k in fit.gradients[w] {
				gradient[k] += x
			}
		}
	}
	return loss
}

@(private = "file")
sample_loss :: proc(fit: ^Fit, sample: ^Fit_Sample, values: []f64, g: []f64, points: [][3]f32) -> f64 {
	loss: f64
	for v in sample.vertices {
		point := fit.point[v]
		for k in fit.slot_start[v] ..< fit.slot_start[v + 1] {
			point += sample.delta[k] * f32(values[k])
		}
		points[v] = point
	}
	tiny := f64(fit.height) * f64(fit.height) * 1e-10
	penalty := fit.violation_penalty
	for face_index in sample.faces {
		f := fit.faces[face_index]
		if f64(f.area) <= tiny {
			continue
		}
		a, b, c := points[f.a], points[f.b], points[f.c]
		n := rig_cross(b - a, c - a)
		corner_vertices := [3]i32{f.a, f.b, f.c}
		carried :: #force_inline proc(fit: ^Fit, sample: ^Fit_Sample, face_index: i32, corner: int, v: i32, i: int, normal: [3]f32) -> [3]f32 {
			if sample.carried == nil {
				bone := fit.slot_bone[fit.slot_start[v] + i]
				if sample.matrices != nil {
					return sample.matrices[bone] * normal
				}
				return rig_rotate(sample.rotations[bone], normal)
			}
			return sample.carried[fit.corner_start[int(face_index) * 3 + corner] + i]
		}
		transported: [3]f32
		for corner in 0 ..< 3 {
			v := corner_vertices[corner]
			normal: [3]f32
			for i in 0 ..< fit.slot_start[v + 1] - fit.slot_start[v] {
				normal += carried(fit, sample, face_index, corner, v, i, f.normal) * (f32(values[fit.slot_start[v] + i]) / 3)
			}
			transported += normal
		}
		denominator := f64(f.area) * f64(f.area)
		volume := f64(rig_dot(n, transported)) / denominator
		deficit := VOLUME_MARGIN - volume
		violation := max(0, .001 - volume)
		loss += penalty * .5 * violation * violation
		if deficit > 0 {
			loss += .5 * deficit * deficit
			if g != nil {
				derivatives := [3][3]f32{rig_cross(b - c, transported), rig_cross(c - a, transported), rig_cross(a - b, transported)}
				for corner in 0 ..< 3 {
					v := corner_vertices[corner]
					if !fit.editable[v] {
						continue
					}
					for i in 0 ..< fit.slot_start[v + 1] - fit.slot_start[v] {
						k := fit.slot_start[v] + i
						g[k] -= (deficit + penalty * violation) * (f64(rig_dot(derivatives[corner], sample.delta[k])) + f64(rig_dot(n, carried(fit, sample, face_index, corner, v, i, f.normal))) / 3) / denominator
					}
				}
			}
		}
		edges := [3]struct {
			first, second: i32,
			length:        f32,
		}{{f.a, f.b, f.ab}, {f.b, f.c, f.bc}, {f.c, f.a, f.ca}}
		for e in edges {
			if e.length <= fit.height * 1e-6 {
				continue
			}
			delta := points[e.first] - points[e.second]
			posed_length := rig_length(delta)
			excess := f64(posed_length / e.length) - STRETCH_MARGIN
			if excess <= 0 {
				continue
			}
			loss += .5 * excess * excess
			if g == nil {
				continue
			}
			direction := delta / (posed_length * e.length)
			if fit.editable[e.first] {
				for k in fit.slot_start[e.first] ..< fit.slot_start[e.first + 1] {
					g[k] += excess * f64(rig_dot(direction, sample.delta[k]))
				}
			}
			if fit.editable[e.second] {
				for k in fit.slot_start[e.second] ..< fit.slot_start[e.second + 1] {
					g[k] -= excess * f64(rig_dot(direction, sample.delta[k]))
				}
			}
		}
		area_deficit := .03 - f64(rig_length(n) / f.area)
		if area_deficit > 0 {
			loss += penalty * .5 * area_deficit * area_deficit
			if g != nil {
				direction := n / max(rig_length(n), 1e-12)
				derivatives := [3][3]f32{rig_cross(b - c, direction), rig_cross(c - a, direction), rig_cross(a - b, direction)}
				for corner in 0 ..< 3 {
					v := corner_vertices[corner]
					if !fit.editable[v] {
						continue
					}
					for k in fit.slot_start[v] ..< fit.slot_start[v + 1] {
						g[k] -= penalty * area_deficit * f64(rig_dot(derivatives[corner], sample.delta[k])) / f64(f.area)
					}
				}
			}
		}
	}
	return loss
}

// ---- the repair ------------------------------------------------------------------------------

@(private = "file")
MAXIMUM_FOLDS :: 1000

@(private = "file")
pose_repair_score :: proc(r: Rig_Validation_Report) -> f64 {
	sum: f64
	for p in r.stress_tests {
		sum += f64(p.reversed_triangles) + 100 * max(0, f64(p.maximum_stretch) / 4 - 1) + 100 * max(0, 1 - f64(p.minimum_area_ratio) / .025)
	}
	return sum
}

// A stress test of a joint probe or a native pose, with its pose.
Rig_Joint_Check :: struct {
	pose:   Rig_Stress_Pose,
	result: Rig_Stress_Result,
}

@(private)
report_copy :: proc(r: Rig_Validation_Report, allocator := context.allocator) -> Rig_Validation_Report {
	out: Rig_Validation_Report
	out.issues = make([dynamic]Rig_Validation_Issue, len(r.issues), allocator)
	copy(out.issues[:], r.issues[:])
	out.stress_tests = make([dynamic]Rig_Stress_Result, len(r.stress_tests), allocator)
	copy(out.stress_tests[:], r.stress_tests[:])
	out.joint_stress_tests = make([dynamic]Rig_Stress_Result, len(r.joint_stress_tests), allocator)
	copy(out.joint_stress_tests[:], r.joint_stress_tests[:])
	out.native_stress_tests = make([dynamic]Rig_Stress_Result, len(r.native_stress_tests), allocator)
	copy(out.native_stress_tests[:], r.native_stress_tests[:])
	out.repairs = r.repairs
	out.repair_passes = r.repair_passes
	return out
}

@(private)
rows_changed :: proc(a, b: Rig_Weights) -> int {
	n := 0
	for part, p in a {
		for row, v in part {
			if !slices_equal(row, b[p][v]) {
				n += 1
			}
		}
	}
	return n
}

// PoseWeightRepair.Improve: the fit against the stress poses plus the joint
// probes, kept only when the whole candidate validates without a fold.
rig_pose_weight_repair_improve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry, joints: []Rig_Joint_Check) -> ^Rig_Generated {
	if rig_cancelled() {
		return rig
	}
	poses := make([dynamic]Rig_Stress_Pose, 0, len(geometry.poses) + len(joints))
	append(&poses, ..geometry.poses)
	for j in joints {
		append(&poses, j.pose)
	}
	roles := rig_roles(rig)
	expected_order := make([dynamic]string, 0, len(poses), context.temp_allocator)
	for p in poses {
		if rig_deformation_is_applicable(p, roles) {
			append(&expected_order, p.name)
		}
	}
	expected := make([]string, len(expected_order), context.temp_allocator)
	copy(expected, expected_order[:])
	sort_strings(expected)
	initial: Rig_Validation_Report
	append(&initial.issues, ..rig.report.issues[:])
	append(&initial.stress_tests, ..rig.report.stress_tests[:])
	for j in joints {
		append(&initial.stress_tests, j.result)
	}
	if !rig_weight_repair_has_complete_evidence(initial, expected) || len(initial.stress_tests) != len(expected_order) {
		return rig
	}
	for t, i in initial.stress_tests {
		if t.pose != expected_order[i] {
			return rig
		}
	}
	all_clean := true
	for p in initial.stress_tests {
		all_clean &&= stress_clean(p)
	}
	if rig_report_passed(initial) && all_clean {
		return rig
	}
	// The fit's cost grows with the faces its folds cover; thousands mean
	// weights wrong at a scale a local fit does not mend.
	folds: i64
	if rig_validator_fine(character, rig_character_anatomical_height(character)) {
		fraction: f64
		triangles := 0
		for p in initial.stress_tests {
			fraction += f64(p.reversed_area_fraction)
		}
		for m in character.meshes {
			triangles += len(m.triangles) / 3
		}
		folds = i64(math.round(fraction * f64(triangles)))
	} else {
		for p in initial.stress_tests {
			folds += i64(p.reversed_triangles)
		}
	}
	if folds > MAXIMUM_FOLDS {
		return rig
	}
	trunk := geometry.trunk
	if trunk != nil && rig_trunk_region_has_bleeding(trunk, character, rig) {
		return rig
	}
	if trunk == nil {
		// Keep ownership already established: a standalone repair can precede
		// the trunk stage.
		existing := rig_trunk_region_make(character, rig)
		if !rig_trunk_region_has_bleeding(existing, character, rig) {
			trunk = existing
		}
	}
	scope := rig_validation_geometry_make(character, poses[:], trunk, geometry.allowed, geometry.allowed_data)
	scope.sampled = geometry.sampled
	seams := rig_weight_seams_make(character, rig.weights)
	candidate := new(Rig_Generated)
	candidate^ = {profile = rig.profile, bones = rig.bones, anatomy = rig.anatomy, weights = rig.weights, report = initial}
	best_weights := rig.weights
	best_report := initial
	Stage :: struct {
		expand, support: bool,
		iterations:      int,
	}
	for attempt in 0 ..< 2 {
		if attempt == 1 {
			candidate.weights = best_weights
			candidate.weights = rig_spine_weight_support_compact(candidate)
			candidate.report = rig_validator_validate(character, candidate, nil, scope)
			if !rig_weight_repair_has_complete_evidence(candidate.report, expected) {
				return rig
			}
		}
		attempt_weights := candidate.weights
		attempt_report := candidate.report
		for stage in ([5]Stage{{false, false, 240}, {true, false, 240}, {false, false, 600}, {false, true, 600}, {false, true, 600}}) {
			if rig_cancelled() {
				break
			}
			if stage.expand {
				candidate.weights = attempt_weights
				candidate.report = attempt_report
			}
			candidate.weights = rig_pose_weight_fit_solve(character, candidate, scope, candidate.report, seams, stage.expand, stage.support, stage.iterations, attempt == 1)
			candidate.report = rig_validator_validate(character, candidate, nil, scope)
			// The continuous fit can unlock a discrete transfer: finish locally.
			candidate.report = rig_surface_repair_improve(character, candidate, candidate.report, scope)
			if !rig_weight_repair_has_complete_evidence(candidate.report, expected) {
				return rig
			}
			if pose_repair_score(candidate.report) < pose_repair_score(best_report) {
				best_weights = candidate.weights
				best_report = candidate.report
			}
			folded := false
			for p in candidate.report.stress_tests {
				folded ||= p.reversed_triangles > 0
			}
			if !rig_report_passed(candidate.report) || folded || !rig_weight_seams_preserved(seams, candidate.weights) {
				continue
			}
			// The ordinary report, rebuilt for the standard poses.
			report := rig_validator_validate(character, candidate, nil, geometry)
			folded = false
			for p in report.stress_tests {
				folded ||= p.reversed_triangles > 0
			}
			if !rig_report_passed(report) || folded || trunk != nil && rig_trunk_region_has_bleeding(trunk, character, candidate) {
				return rig
			}
			report.repairs = rig.report.repairs + rows_changed(candidate.weights, rig.weights)
			report.repair_passes = rig.report.repair_passes + 1
			candidate.report = report
			return candidate
		}
	}
	return rig
}

// No fold, tear or collapse, and every measurement finite.
@(private)
stress_clean :: proc(p: Rig_Stress_Result) -> bool {
	return p.reversed_triangles == 0 && p.maximum_stretch <= 4 && p.minimum_area_ratio >= .025
}
