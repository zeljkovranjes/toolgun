// Weight repair driven by the stress poses: local smoothing kept only when
// the measured objective improves (Validation/WeightRepair.cs), and bounded
// local trials for reversed, collapsed or stretched surfaces
// (SurfaceRepair.cs, JunctionWeights.cs).
package domain

import "base:runtime"
import "core:c/libc"
import "core:math"
import "core:slice"

// ---- copy-on-write weights -----------------------------------------------------------
// The library replaces rig.Weights with shallow clones on every trial. A pass
// here copies the outer array and each part it edits once, then edits those
// copies in place; callers still see a new Rig_Weights whenever anything
// changed, and the one they held is untouched.

Weights_Edit :: struct {
	original: Rig_Weights,
	copy:     Rig_Weights,
	copied:   []bool,
}

weights_edit_begin :: proc(rig: ^Rig_Generated, allocator := context.allocator) -> Weights_Edit {
	return {original = rig.weights, copied = make([]bool, len(rig.weights), allocator)}
}

// The part's rows, writable; rig.weights becomes the copy.
weights_edit_part :: proc(e: ^Weights_Edit, rig: ^Rig_Generated, part: int, allocator := context.allocator) -> [][]Rig_Influence {
	if e.copy == nil {
		e.copy = make(Rig_Weights, len(e.original), allocator)
		copy(e.copy, e.original)
	}
	if !e.copied[part] {
		rows := make([][]Rig_Influence, len(e.original[part]), allocator)
		copy(rows, e.original[part])
		e.copy[part] = rows
		e.copied[part] = true
	}
	rig.weights = e.copy
	return e.copy[part]
}

// ---- evidence ---------------------------------------------------------------------------

// WeightRepair.HasCompleteEvidence: every expected pose measured, finite and in range.
rig_weight_repair_has_complete_evidence :: proc(report: Rig_Validation_Report, expected: []string) -> bool {
	if len(expected) == 0 || has_error_except(report, "deformation") || len(report.stress_tests) != len(expected) {
		return false
	}
	names := make([]string, len(report.stress_tests), context.temp_allocator)
	for t, i in report.stress_tests {
		names[i] = t.pose
	}
	sort_strings(names)
	for n, i in names {
		if n != expected[i] {
			return false
		}
	}
	for t in report.stress_tests {
		if t.non_finite_vertices != 0 || t.non_finite_measurements != 0 || !rig_finite_f(t.maximum_stretch) || t.maximum_stretch < 1 || !rig_finite_f(t.minimum_area_ratio) || t.minimum_area_ratio < 0 || !rig_finite_f(t.source_edge_length) || !rig_finite_f(t.deformed_edge_length) || t.reversed_triangles < 0 || !rig_finite_f(t.reversed_area_fraction) || t.reversed_area_fraction < 0 || t.reversed_area_fraction > 1 {
			return false
		}
	}
	return true
}

@(private = "file")
weight_repair_score :: proc(report: Rig_Validation_Report, expected: []string) -> f64 {
	if !rig_weight_repair_has_complete_evidence(report, expected) {
		return math.INF_F64
	}
	sum: f64
	for t in report.stress_tests {
		sum += max(0, libc.log(max(1, f64(t.maximum_stretch) / 3.8))) + max(0, libc.log(.03 / max(f64(t.minimum_area_ratio), .00001)))
	}
	return sum
}

// WeightRepair.Improve: smooth the vertices of failing faces toward their
// neighbours while the stress score falls, up to 64 passes.
rig_weight_repair_improve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, initial: Rig_Validation_Report, validation: ^Rig_Validation_Geometry = nil) -> Rig_Validation_Report {
	if rig_report_passed(initial) || has_error_except(initial, "deformation") || rig_cancelled() {
		return initial
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	geometry := validation != nil ? validation : rig_validation_geometry_make(character)
	roles := rig_roles(rig)
	expected := rig_expected_poses(geometry.poses, roles)
	best_score := weight_repair_score(initial, expected)
	if math.is_inf(best_score) {
		return initial
	}
	adjacency := rig_validation_neighbors(geometry)
	height := geometry.height
	faces := rig_validation_faces(geometry)
	total := 0
	for m in character.meshes {
		total += len(m.vertices)
	}
	workers := rig_work_workers(total)
	// Each failing pose is posed and measured on a thread of its own; a
	// vertex any of them marks is affected (every mark writes true).
	Mark :: struct {
		character: ^Rig_Character,
		rig:       ^Rig_Generated,
		faces:     [][]Rig_Bind_Triangle,
		height:    f32,
		poses:     []Rig_Stress_Pose,
		posed:     [][][][3]f32,
		affected:  [][]bool,
	}
	posed := make([][][][3]f32, workers, context.temp_allocator)
	defer for buffer in posed {
		for part in buffer {
			delete(part, runtime.heap_allocator())
		}
		delete(buffer, runtime.heap_allocator())
	}
	best := initial
	edit := weights_edit_begin(rig)
	accepted := false
	affected := make([][]bool, len(character.meshes), context.temp_allocator)
	for m, p in character.meshes {
		affected[p] = make([]bool, len(m.vertices), context.temp_allocator)
	}
	values := make([]f32, len(rig.bones), context.temp_allocator)
	Change :: struct {
		part, vertex: int,
		before:       []Rig_Influence,
		after:        []Rig_Influence,
	}
	for _ in 0 ..< 64 {
		if rig_cancelled() {
			break
		}
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		for a in affected {
			slice.zero(a)
		}
		failing := make([dynamic]Rig_Stress_Pose, 0, len(geometry.poses), context.temp_allocator)
		for pose in geometry.poses {
			test: ^Rig_Stress_Result
			for &t in best.stress_tests {
				if t.pose == pose.name {
					test = &t
					break
				}
			}
			if test == nil || test.maximum_stretch <= 3.8 && test.minimum_area_ratio >= .03 {
				continue
			}
			append(&failing, pose)
		}
		mark := Mark{character, rig, faces, height, failing[:], posed, affected}
		rig_parallel_for(len(failing), min(workers, len(failing)), &mark, proc(data: rawptr, worker, item: int) {
			m := (^Mark)(data)
			if m.posed[worker] == nil {
				m.posed[worker] = make_pose_buffers(m.character, runtime.heap_allocator())
			}
			dst_parts := m.posed[worker]
			transforms := rig_deformation_pose_transforms(m.rig, m.poses[item], context.temp_allocator)
			rig_deformation_apply_transforms(m.character, m.rig, transforms.positions, transforms.rotations, dst_parts, 1)
			height := m.height
			for p in 0 ..< len(m.character.meshes) {
				dst := dst_parts[p]
				for face in m.faces[p] {
					a, b, c := face.a, face.b, face.c
					bad := face.area > height * height * 1e-10 && rig_length(rig_cross(dst[b] - dst[a], dst[c] - dst[a])) / face.area < .03
					for e in 0 ..< 3 {
						v, n, length := rig_bind_triangle_edge(face, e)
						if length > height * 1e-6 && rig_distance(dst[v], dst[n]) / length > 3.8 {
							bad = true
						}
					}
					if bad {
						m.affected[p][a] = true
						m.affected[p][b] = true
						m.affected[p][c] = true
					}
				}
			}
		})
		// New rows from the rows before this pass, then written together.
		changes := make([dynamic]Change, context.temp_allocator)
		region := make([]bool, 0, context.temp_allocator)
		for p in 0 ..< len(rig.weights) {
			old := rig.weights[p]
			region = make([]bool, len(old), context.temp_allocator)
			for v in 0 ..< len(old) {
				if affected[p][v] {
					region[v] = true
					for n in rig_neighbors_of(adjacency[p], v) {
						region[n] = true
					}
				}
			}
			for v in 0 ..< len(old) {
				if !region[v] {
					continue
				}
				neighbors := rig_neighbors_of(adjacency[p], v)
				if len(neighbors) == 0 {
					continue
				}
				slice.zero(values)
				amount: f32 = affected[p][v] ? .55 : .2
				for w in old[v] {
					values[w.bone] += w.weight * (1 - amount)
				}
				for n in neighbors {
					for w in old[n] {
						values[w.bone] += amount * w.weight / f32(len(neighbors))
					}
				}
				append(&changes, Change{p, v, old[v], rig_skinning_cleanup_dense(values, rig.profile.maximum_influences)})
			}
		}
		if len(changes) == 0 {
			break
		}
		for c in changes {
			weights_edit_part(&edit, rig, c.part)[c.vertex] = c.after
		}
		report := rig_validator_validate(character, rig, faces, geometry)
		score := weight_repair_score(report, expected)
		if score >= best_score {
			for c in changes {
				edit.copy[c.part][c.vertex] = c.before
			}
			break
		}
		accepted = true
		best_score = score
		report.repairs = best.repairs + len(changes)
		report.repair_passes = best.repair_passes + 1
		best = report
		if rig_report_passed(best) {
			break
		}
	}
	if !accepted {
		rig.weights = edit.original
	}
	return best
}

// ---- surface repair ------------------------------------------------------------------------

@(private = "file")
TRANSFER_ROUNDS :: 8
@(private = "file")
TRANSFERS_PER_NEIGHBORHOOD :: 1536

// Per part: the faces that fold, collapse or stretch too far. flags[face]
// has bit 0 while the face is in the set and bit 1 while list holds it, so
// a face leaves and comes back without a second entry.
@(private = "file")
Face_Set :: struct {
	flags: []u8,
	list:  [dynamic]i32,
}

@(private = "file")
face_set_add :: #force_inline proc(s: ^Face_Set, t: i32) {
	if s.flags[t] & 2 == 0 {
		append(&s.list, t)
	}
	s.flags[t] = 3
}

@(private = "file")
face_set_remove :: #force_inline proc(s: ^Face_Set, t: i32) {
	s.flags[t] &= 2
}

// The faces in the set, each once, in no promised order; the list drops
// the ones that left.
@(private = "file")
face_set_items :: proc(s: ^Face_Set) -> []i32 {
	k := 0
	for t in s.list {
		if s.flags[t] & 1 != 0 {
			s.list[k] = t
			k += 1
		} else {
			s.flags[t] = 0
		}
	}
	resize(&s.list, k)
	return s.list[:]
}

@(private = "file")
Surface_Pose :: struct {
	stress:    Rig_Stress_Result,
	points:    [][][3]f32,
	bones:     [][3]f32,
	rotations: []quaternion128,
	motions:   []Rig_Bone_Motion,
	reversed:  []Face_Set,
	still:     []bool,
}

// One replaced row of a trial.
@(private = "file")
Override :: struct {
	vertex: i32,
	row:    []Rig_Influence,
}

// A trial's weights for one part: the rig's, with some rows replaced
// (overrides by ascending vertex once there are more than eight).
@(private = "file")
Candidate :: struct {
	base:      [][]Rig_Influence,
	overrides: []Override,
}

@(private = "file")
candidate_get :: #force_inline proc(c: ^Candidate, v: i32) -> []Rig_Influence {
	if len(c.overrides) <= 8 {
		for o in c.overrides {
			if o.vertex == v {
				return o.row
			}
		}
		return c.base[v]
	}
	lo, hi := 0, len(c.overrides)
	for lo < hi {
		mid := (lo + hi) / 2
		if c.overrides[mid].vertex < v {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(c.overrides) && c.overrides[lo].vertex == v {
		return c.overrides[lo].row
	}
	return c.base[v]
}

@(private = "file")
sort_overrides :: proc(o: []Override) {
	slice.sort_by(o, proc(a, b: Override) -> bool {return a.vertex < b.vertex})
}

@(private = "file")
Surface :: struct {
	character:     ^Rig_Character,
	rig:           ^Rig_Generated,
	geometry:      ^Rig_Validation_Geometry,
	poses:         []Surface_Pose,
	faces:         [][]Rig_Bind_Triangle,
	neighbors:     []Rig_Adjacency,
	touching:      []Rig_Touching,
	minimum_area:  f32,
	height:        f32,
	ends:          [][3]f32,
	locality:      Rig_Skinning_Locality,
	edit:          Weights_Edit,
	// The vertices edited so far, per part, and how many.
	edited:        [][]bool,
	edited_count:  int,
	trials:        int,
	accepted:      int,
	scratch:       runtime.Allocator,
	// The accepted rig's alignment and volume ratio per face and pose,
	// measured once: measure_slot[part][face] is the face's slot (-1 before
	// its first), measured[slot * poses + pose] the value while known.
	measure_slot:  [][]i32,
	measured:      [dynamic][2]f32,
	known:         [dynamic]bool,
	// Set while trials run in parallel: they read the measurements and
	// leave them alone (rig_surface_measure gives a missing one again).
	frozen:        bool,
	// Per vertex of the largest part, stamped sets: the vertices pending a
	// neighbourhood, its core, a region, and the core's critical severity.
	stamp:         u32,
	pending:       []u32,
	core:          []u32,
	region:        []u32,
	critical_mark: []u32,
	critical:      []f32,
}

@(private = "file")
next_stamp :: #force_inline proc(s: ^Surface) -> u32 {
	s.stamp += 1
	return s.stamp
}

@(private = "file")
measure_get :: #force_inline proc(s: ^Surface, pose, part: int, t: i32) -> (value: [2]f32, ok: bool) {
	slot := s.measure_slot[part][t]
	if slot < 0 {
		return
	}
	i := int(slot) * len(s.poses) + pose
	if !s.known[i] {
		return
	}
	return s.measured[i], true
}

@(private = "file")
measure_set :: proc(s: ^Surface, pose, part: int, t: i32, value: [2]f32) {
	slot := s.measure_slot[part][t]
	if slot < 0 {
		slot = i32(len(s.measured) / len(s.poses))
		s.measure_slot[part][t] = slot
		// Appended one by one: the arrays grow geometrically, zeroed.
		for _ in 0 ..< len(s.poses) {
			append(&s.measured, [2]f32{})
			append(&s.known, false)
		}
	}
	i := int(slot) * len(s.poses) + pose
	s.measured[i] = value
	s.known[i] = true
}

@(private = "file")
measure_forget :: proc(s: ^Surface, part: int, t: i32) {
	slot := s.measure_slot[part][t]
	if slot >= 0 {
		slice.zero(s.known[int(slot) * len(s.poses):][:len(s.poses)])
	}
}

@(private = "file")
mark_edited :: proc(s: ^Surface, part: int, v: i32) {
	if s.edited[part] == nil {
		s.edited[part] = make([]bool, len(s.character.meshes[part].vertices), s.scratch)
	}
	if !s.edited[part][v] {
		s.edited[part][v] = true
		s.edited_count += 1
	}
}

// SurfaceRepair.Improve.
rig_surface_repair_improve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, initial: Rig_Validation_Report, validation: ^Rig_Validation_Geometry = nil) -> Rig_Validation_Report {
	return surface_improve(character, rig, initial, nil, validation)
}

// SurfaceRepair.TryWeights: proposed weights tried part by part, each kept
// when it improves every pose locally.
rig_surface_repair_try_weights :: proc(character: ^Rig_Character, rig: ^Rig_Generated, initial: Rig_Validation_Report, proposed: Rig_Weights, validation: ^Rig_Validation_Geometry = nil) -> Rig_Validation_Report {
	return surface_improve(character, rig, initial, proposed, validation)
}

@(private = "file")
stress_safe :: proc(t: Rig_Stress_Result) -> bool {
	return t.reversed_triangles == 0 && t.maximum_stretch <= 4 && t.minimum_area_ratio >= .025
}

@(private = "file")
surface_improve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, initial: Rig_Validation_Report, proposed: Rig_Weights, validation: ^Rig_Validation_Geometry) -> Rig_Validation_Report {
	if has_error_except(initial, "deformation") || rig_cancelled() {
		return initial
	}
	all_safe := true
	for t in initial.stress_tests {
		all_safe &&= stress_safe(t)
	}
	if all_safe {
		return initial
	}
	geometry := validation != nil ? validation : rig_validation_geometry_make(character)
	roles := rig_roles(rig)
	specifications := make([dynamic]Rig_Stress_Pose, 0, len(geometry.poses), context.temp_allocator)
	for p in geometry.poses {
		if rig_deformation_is_applicable(p, roles) {
			append(&specifications, p)
		}
	}
	expected := rig_expected_poses(geometry.poses, roles)
	if !rig_weight_repair_has_complete_evidence(initial, expected) || len(initial.stress_tests) != len(specifications) {
		return initial
	}
	for s, i in specifications {
		if initial.stress_tests[i].pose != s.name {
			return initial
		}
	}

	// The cached poses are the bulk of the memory: one arena, freed on return.
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	s := Surface {
		character    = character,
		rig          = rig,
		geometry     = geometry,
		faces        = rig_validation_faces(geometry),
		neighbors    = rig_validation_neighbors(geometry),
		touching     = rig_validation_touching(geometry),
		height       = geometry.height,
		minimum_area = geometry.height * geometry.height * 1e-10,
		scratch      = scratch,
	}
	s.poses = make([]Surface_Pose, len(specifications), scratch)
	for spec, i in specifications {
		pose := &s.poses[i]
		transforms := rig_validation_transforms(geometry, rig, spec, scratch)
		pose.stress = initial.stress_tests[i]
		pose.bones = transforms.positions
		pose.rotations = transforms.rotations
		pose.motions = rig_bone_motions(rig, transforms.positions, transforms.rotations, scratch)
		pose.points = make_pose_buffers(character, scratch)
		pose.still = still_bones(rig, transforms, s.height, scratch)
		pose.reversed = make([]Face_Set, len(s.faces), scratch)
		for f, p in s.faces {
			pose.reversed[p] = {flags = make([]u8, len(f), scratch), list = make([dynamic]i32, 0, 16, scratch)}
		}
	}
	largest := 0
	s.measure_slot = make([][]i32, len(s.faces), scratch)
	for f, p in s.faces {
		s.measure_slot[p] = make([]i32, len(f), scratch)
		slice.fill(s.measure_slot[p], -1)
		largest = max(largest, len(character.meshes[p].vertices))
	}
	s.measured = make([dynamic][2]f32, 0, 64 * len(s.poses), scratch)
	s.known = make([dynamic]bool, 0, 64 * len(s.poses), scratch)
	s.edited = make([][]bool, len(s.faces), scratch)
	s.pending = make([]u32, largest, scratch)
	s.core = make([]u32, largest, scratch)
	s.region = make([]u32, largest, scratch)
	s.critical_mark = make([]u32, largest, scratch)
	s.critical = make([]f32, largest, scratch)
	// Posing and finding each pose's bad faces is independent per pose.
	total := 0
	for m in character.meshes {
		total += len(m.vertices)
	}
	rig_parallel_for(len(s.poses), min(rig_work_workers(total), len(s.poses)), &s, proc(raw: rawptr, worker, item: int) {
		s := (^Surface)(raw)
		pose := &s.poses[item]
		rig_skin_into(s.character, s.rig.weights, pose.motions, pose.points)
		// A face all of whose bones keep their bind transform exactly keeps
		// its bind normal's direction (its corners scaled by their weight
		// sums, one within rounding): it cannot reverse, so only its area
		// and edges are measured.
		unmoved := make([]bool, len(pose.rotations), context.temp_allocator)
		for b in 0 ..< len(unmoved) {
			unmoved[b] = pose.rotations[b] == 1 && pose.bones[b] == s.rig.bones[b].position
		}
		for faces, p in s.faces {
			pts := pose.points[p]
			weights := s.rig.weights[p]
			for f, t in faces {
				if f.area <= s.minimum_area {
					continue
				}
				normal := rig_cross(pts[f.b] - pts[f.a], pts[f.c] - pts[f.a])
				bad := rig_length(normal) / f.area < .025 || stretched_edge(f, pts, s.height)
				if !bad {
					still := true
					for v in ([3]i32{f.a, f.b, f.c}) {
						for w in weights[v] {
							still &&= unmoved[w.bone]
						}
					}
					bad = !still && rig_surface_alignment(f.normal, normal, weights[f.a], weights[f.b], weights[f.c], pose.rotations) < RIG_REVERSAL_LIMIT
				}
				if bad {
					pose.reversed[p].flags[t] = 1
				}
			}
		}
	})
	for &pose in s.poses {
		for &set in pose.reversed {
			for flag, t in set.flags {
				if flag != 0 {
					face_set_add(&set, i32(t))
				}
			}
		}
	}

	s.ends = rig_geometry_segment_ends(rig, scratch)
	s.locality = rig_skinning_locality_make(character, rig, s.ends)
	s.edit = weights_edit_begin(rig, scratch)

	if proposed != nil {
		for part in 0 ..< len(s.faces) {
			region := make([dynamic]i32, scratch)
			overrides := make([dynamic]Override, scratch)
			local := true
			for v in 0 ..< len(rig.weights[part]) {
				if !slices_equal(rig.weights[part][v], proposed[part][v]) {
					append(&region, i32(v))
					append(&overrides, Override{i32(v), proposed[part][v]})
					if !surface_local(&s, proposed[part][v], character.meshes[part].vertices[v]) {
						local = false
					}
				}
			}
			if len(region) == 0 || !local {
				continue
			}
			candidate := Candidate{base = rig.weights[part], overrides = overrides[:]}
			triangles := region_triangles(&s, part, region[:])
			if ok, _ := try_candidate(&s, part, triangles, region[:], &candidate, true); !ok {
				continue
			}
			s.accepted += 1
			for v in region {
				mark_edited(&s, part, v)
			}
		}
	}
	// Smoothing can become useful again after a local transfer removes its
	// blocking fold: both passes revisit the cached poses, up to four cycles.
	cycle_start := s.accepted
	for phase := 0; proposed == nil && phase < 8 && !rig_cancelled(); phase += 1 {
		transfer := phase & 1 == 1
		if !transfer {
			cycle_start = s.accepted
		}
		budget := s.trials + (transfer ? TRANSFERS_PER_NEIGHBORHOOD * TRANSFER_ROUNDS : 48)
		for round := 0; round < (transfer ? TRANSFER_ROUNDS : 4) && s.trials < budget; round += 1 {
			before := s.accepted
			for part := 0; part < len(s.faces) && s.trials < budget; part += 1 {
				// Reserve trials for later parts: a detailed torso must not
				// exhaust every round before an elbow or a hand.
				part_budget := s.trials + max(1, (budget - s.trials) / (len(s.faces) - part))
				pending := next_stamp(&s)
				order := make([dynamic]i32, 0, 64, scratch)
				for &pose in s.poses {
					for t in face_set_items(&pose.reversed[part]) {
						f := s.faces[part][t]
						for v in ([3]i32{f.a, f.b, f.c}) {
							if s.pending[v] != pending {
								s.pending[v] = pending
								append(&order, v)
							}
						}
					}
				}
				// The smallest pending vertex each time: pending only shrinks.
				slice.sort(order[:])
				pending_count := len(order)
				next_start := 0
				for pending_count > 0 && s.trials < part_budget && !rig_cancelled() {
					for s.pending[order[next_start]] != pending {
						next_start += 1
					}
					start := order[next_start]
					s.pending[start] = 0
					pending_count -= 1
					core := next_stamp(&s)
					core_order := make([dynamic]i32, scratch)
					s.core[start] = core
					append(&core_order, start)
					for q := 0; q < len(core_order); q += 1 {
						for n in rig_neighbors_of(s.neighbors[part], int(core_order[q])) {
							if s.pending[n] == pending {
								s.pending[n] = 0
								pending_count -= 1
								s.core[n] = core
								append(&core_order, n)
							}
						}
					}
					if transfer {
						transfer_neighborhood(&s, part, core, core_order[:], part_budget)
						continue
					}
					blend_neighborhood(&s, part, core, core_order[:], part_budget)
				}
			}
			if s.accepted == before {
				break
			}
		}
		if transfer {
			// A broad junction correction can unlock local transfers.
			repair_junctions(&s)
			if s.accepted == cycle_start {
				break
			}
		}
	}
	if s.accepted == 0 {
		rig.weights = s.edit.original
		return initial
	}
	result := rig_validator_validate(character, rig, s.faces, geometry)
	// Keep safe progress even while another region still needs repair.
	ok := rig_weight_repair_has_complete_evidence(result, expected) && len(result.stress_tests) == len(initial.stress_tests)
	if ok {
		for t, i in result.stress_tests {
			o := initial.stress_tests[i]
			if t.pose != o.pose || t.reversed_triangles > o.reversed_triangles || t.reversed_area_fraction > o.reversed_area_fraction + 1e-7 || t.maximum_stretch > max(4, o.maximum_stretch) + .00001 || t.minimum_area_ratio < min(.025, o.minimum_area_ratio) - .000001 {
				ok = false
				break
			}
		}
	}
	if !ok {
		rig.weights = s.edit.original
		return initial
	}
	result.repairs = initial.repairs + s.edited_count
	result.repair_passes = initial.repair_passes + s.accepted
	return result
}

@(private = "file")
stretched_edge :: proc(f: Rig_Bind_Triangle, points: [][3]f32, height: f32) -> bool {
	for e in 0 ..< 3 {
		a, b, length := rig_bind_triangle_edge(f, e)
		if length > height * 1e-6 && rig_distance(points[a], points[b]) / length > 4 {
			return true
		}
	}
	return false
}

// SurfaceRepair's Local: every real weight on a deforming bone near enough.
@(private = "file")
surface_local :: proc(s: ^Surface, weights: []Rig_Influence, position: [3]f32) -> bool {
	for w in weights {
		bone := s.rig.bones[w.bone]
		if !bone.deform {
			return false
		}
		if w.weight > .05 && rig_distance(position, rig_closest_on_segment(position, bone.position, s.ends[w.bone])) > rig_skinning_locality_limit(&s.locality, int(w.bone), position) {
			return false
		}
	}
	return true
}

// The faces touching any of the vertices, ascending and once each.
@(private = "file")
region_triangles :: proc(s: ^Surface, part: int, region: []i32) -> []i32 {
	out := make([dynamic]i32, 0, len(region) * 6, s.scratch)
	for v in region {
		append(&out, ..rig_touching_of(s.touching[part], int(v)))
	}
	slice.sort(out[:])
	return slice.unique(out[:])
}

@(private = "file")
blend_neighborhood :: proc(s: ^Surface, part: int, core: u32, core_order: []i32, part_budget: int) {
	rig := s.rig
	region := make([dynamic]i32, 0, len(core_order) * 6, s.scratch)
	in_region := next_stamp(s)
	for v in core_order {
		s.region[v] = in_region
		append(&region, v)
	}
	for v in core_order {
		for n in rig_neighbors_of(s.neighbors[part], int(v)) {
			if s.region[n] != in_region {
				s.region[n] = in_region
				append(&region, n)
			}
		}
	}
	triangles := region_triangles(s, part, region[:])
	values := make([]f32, len(rig.bones), s.scratch)
	for blend in ([5]f32{.2, .4, .65, .85, 1}) {
		if s.trials >= part_budget {
			break
		}
		s.trials += 1
		current := rig.weights[part]
		overrides := make([dynamic]Override, 0, len(region), s.scratch)
		valid := true
		for v in region {
			neighbors := rig_neighbors_of(s.neighbors[part], int(v))
			if len(neighbors) == 0 {
				continue
			}
			amount := s.core[v] == core ? blend : blend * .35
			slice.zero(values)
			for w in current[v] {
				values[w.bone] += w.weight * (1 - amount)
			}
			for n in neighbors {
				for w in current[n] {
					values[w.bone] += w.weight * amount / f32(len(neighbors))
				}
			}
			row := rig_skinning_cleanup_dense(values, rig.profile.maximum_influences)
			append(&overrides, Override{v, row})
			if !surface_local(s, row, s.character.meshes[part].vertices[v]) {
				valid = false
			}
		}
		if !valid {
			continue
		}
		sort_overrides(overrides[:])
		candidate := Candidate{base = current, overrides = overrides[:]}
		if ok, _ := try_candidate(s, part, triangles, region[:], &candidate, true); !ok {
			continue
		}
		s.accepted += 1
		for v in region {
			mark_edited(s, part, v)
		}
		break
	}
}

@(private = "file")
PORTIONS := [6]f32{.01, .03, .1, .3, .6, 1}

// One single-vertex transfer: part of donor's weight moved to target.
@(private = "file")
Transfer :: struct {
	vertex:  i32,
	donor:   i32,
	target:  i32,
	portion: f32,
}

// SurfaceRepair.VertexTransfers, in the library's order.
@(private = "file")
vertex_transfers :: proc(s: ^Surface, part: int, v: i32) -> []Transfer {
	rows := s.rig.weights[part]
	supported := make([dynamic]i32, 0, 16, context.temp_allocator)
	for w in rows[v] {
		append(&supported, w.bone)
	}
	for n in rig_neighbors_of(s.neighbors[part], int(v)) {
		for w in rows[n] {
			append(&supported, w.bone)
		}
	}
	slice.sort(supported[:])
	bones := slice.unique(supported[:])
	donors := make([]Rig_Influence, len(rows[v]), context.temp_allocator)
	copy(donors, rows[v])
	slice.stable_sort_by(donors, proc(a, b: Rig_Influence) -> bool {return a.weight > b.weight})
	out := make([dynamic]Transfer, 0, len(donors) * len(bones) * 6, s.scratch)
	for donor in donors {
		for target in bones {
			if target == donor.bone {
				continue
			}
			for portion in PORTIONS {
				append(&out, Transfer{v, donor.bone, target, portion})
			}
		}
	}
	return out[:]
}

@(private = "file")
transfer_weights :: proc(s: ^Surface, part: int, t: Transfer, values: []f32) -> []Rig_Influence {
	slice.zero(values)
	donor_weight: f32
	for w in s.rig.weights[part][t.vertex] {
		values[w.bone] = w.weight
		if w.bone == t.donor {
			donor_weight = w.weight
		}
	}
	amount := donor_weight * t.portion
	values[t.donor] -= amount
	values[t.target] += amount
	return rig_skinning_cleanup_dense(values, s.rig.profile.maximum_influences)
}

@(private = "file")
transfer_neighborhood :: proc(s: ^Surface, part: int, core: u32, core_order: []i32, part_budget: int) {
	rig := s.rig
	faces := s.faces[part]
	critical := next_stamp(s)
	for &pose in s.poses {
		for t in face_set_items(&pose.reversed[part]) {
			f := faces[t]
			if s.core[f.a] != core && s.core[f.b] != core && s.core[f.c] != core {
				continue
			}
			pts := pose.points[part]
			severity: f32
			if f.area > s.minimum_area {
				ratio := rig_length(rig_cross(pts[f.b] - pts[f.a], pts[f.c] - pts[f.a])) / f.area
				if ratio < .025 {
					severity = .025 / max(ratio, 1e-10) - 1
				}
			}
			for e in 0 ..< 3 {
				a, b, length := rig_bind_triangle_edge(f, e)
				if length > s.height * 1e-6 {
					severity = max(severity, rig_distance(pts[a], pts[b]) / (4 * length) - 1)
				}
			}
			if severity <= 0 {
				continue
			}
			for v in ([3]i32{f.a, f.b, f.c}) {
				if s.core[v] == core {
					if s.critical_mark[v] != critical {
						s.critical_mark[v] = critical
						s.critical[v] = 0
					}
					s.critical[v] = max(s.critical[v], severity)
				}
			}
		}
	}
	// Score single-vertex transfers without changing the live rig; commit the
	// best safe one.
	values := make([]f32, len(rig.bones), s.scratch)
	best_weights: []Rig_Influence
	best_vertex: i32 = -1
	local_trials := 0
	best_gain: f64
	trials := make([dynamic]Trial, 0, 64, s.scratch)
	try_one :: proc(s: ^Surface, part: int, t: Transfer, values: []f32, local_trials: ^int, part_budget: int, trials: ^[dynamic]Trial) -> (stop: bool) {
		if s.trials >= part_budget || local_trials^ >= TRANSFERS_PER_NEIGHBORHOOD / 2 {
			return true
		}
		s.trials += 1
		local_trials^ += 1
		weights := transfer_weights(s, part, t, values)
		if !surface_local(s, weights, s.character.meshes[part].vertices[t.vertex]) {
			return false
		}
		append(trials, Trial{region = {t.vertex, -1}, count = 1, rows = {weights, nil}, triangles = rig_touching_of(s.touching[part], int(t.vertex))})
		return false
	}
	{
		// Unsafe faces first, from a quarter of the budget.
		Ranked :: struct {
			v: i32,
			s: f32,
		}
		order := make([dynamic]Ranked, 0, len(core_order), context.temp_allocator)
		for v in core_order {
			if s.critical_mark[v] == critical {
				append(&order, Ranked{v, s.critical[v]})
			}
		}
		slice.sort_by(order[:], proc(a, b: Ranked) -> bool {return a.s != b.s ? a.s > b.s : a.v < b.v})
		taken := 0
		stop := false
		outer: for r in order {
			for t in vertex_transfers(s, part, r.v) {
				if taken >= TRANSFERS_PER_NEIGHBORHOOD / 4 {
					break outer
				}
				taken += 1
				if try_one(s, part, t, values, &local_trials, part_budget, &trials) {
					stop = true
					break outer
				}
			}
		}
		if !stop {
			// Then the vertices in turn, one transfer each per round.
			sorted := make([]i32, len(core_order), context.temp_allocator)
			copy(sorted, core_order)
			slice.sort(sorted)
			streams := make([][]Transfer, len(sorted), context.temp_allocator)
			for v, i in sorted {
				streams[i] = vertex_transfers(s, part, v)
			}
			round: for k := 0;; k += 1 {
				remaining := false
				for stream in streams {
					if k < len(stream) {
						remaining = true
						if try_one(s, part, stream[k], values, &local_trials, part_budget, &trials) {
							break round
						}
					}
				}
				if !remaining {
					break
				}
			}
		}
		evaluate_trials(s, part, trials[:])
		for t in trials {
			if t.valid && t.gain > best_gain {
				best_weights = t.rows[0]
				best_vertex = t.region[0]
				best_gain = t.gain
			}
		}
	}
	if best_weights != nil {
		overrides := [1]Override{{best_vertex, best_weights}}
		candidate := Candidate{base = rig.weights[part], overrides = overrides[:]}
		region := [1]i32{best_vertex}
		if ok, _ := try_candidate(s, part, rig_touching_of(s.touching[part], int(best_vertex)), region[:], &candidate, true); ok {
			s.accepted += 1
			mark_edited(s, part, best_vertex)
		}
		return
	}
	// Adjacent vertices can block each other's safe motion: move an edge
	// together, with only the weights already on it.
	// Each edge once, in order of its first end: an edge between two core
	// vertices comes up first at the smaller one.
	edges := make([dynamic][2]i32, s.scratch)
	sorted := make([]i32, len(core_order), s.scratch)
	copy(sorted, core_order)
	slice.sort(sorted)
	for v in sorted {
		ns := make([]i32, len(rig_neighbors_of(s.neighbors[part], int(v))), context.temp_allocator)
		copy(ns, rig_neighbors_of(s.neighbors[part], int(v)))
		slice.sort(ns)
		for n, i in ns {
			if i > 0 && n == ns[i - 1] || n < v && s.core[n] == core {
				continue
			}
			append(&edges, [2]i32{min(v, n), max(v, n)})
		}
	}
	best_pair: Maybe([4]rawptr)
	best_a, best_b: i32
	best_first, best_second: []Rig_Influence
	_ = best_pair
	found := false
	clear(&trials)
	pairs: for a in PORTIONS {
		for b in PORTIONS {
			for e in edges {
				if s.trials >= part_budget || local_trials >= TRANSFERS_PER_NEIGHBORHOOD {
					break pairs
				}
				s.trials += 1
				local_trials += 1
				first := edge_blend(s, part, e[0], e[1], a)
				second := edge_blend(s, part, e[1], e[0], b)
				if !surface_local(s, first, s.character.meshes[part].vertices[e[0]]) || !surface_local(s, second, s.character.meshes[part].vertices[e[1]]) {
					continue
				}
				region := [2]i32{e[0], e[1]}
				append(&trials, Trial{region = region, count = 2, rows = {first, second}, triangles = region_triangles(s, part, region[:])})
			}
		}
	}
	evaluate_trials(s, part, trials[:])
	for t in trials {
		if t.valid && t.gain > best_gain {
			found = true
			best_a, best_b, best_first, best_second, best_gain = t.region[0], t.region[1], t.rows[0], t.rows[1], t.gain
		}
	}
	if found {
		overrides := [2]Override{{best_a, best_first}, {best_b, best_second}}
		candidate := Candidate{base = rig.weights[part], overrides = overrides[:]}
		region := [2]i32{best_a, best_b}
		if ok, _ := try_candidate(s, part, region_triangles(s, part, region[:]), region[:], &candidate, true); ok {
			s.accepted += 1
			mark_edited(s, part, best_a)
			mark_edited(s, part, best_b)
		}
	}
}

// A scored trial of one vertex's or one edge's weights (try_candidate
// without commit).
@(private = "file")
Trial :: struct {
	region:    [2]i32,
	count:     int,
	rows:      [2][]Rig_Influence,
	triangles: []i32,
	valid:     bool,
	gain:      f64,
}

// Scores trials on every core: each is independent of the others, and the
// measurements they share are filled first, pose by pose.
@(private = "file")
evaluate_trials :: proc(s: ^Surface, part: int, trials: []Trial) {
	Job :: struct {
		s:         ^Surface,
		part:      int,
		trials:    []Trial,
		triangles: []i32,
		values:    [][][2]f32,
		computed:  [][]bool,
	}
	job := Job{s = s, part = part, trials = trials}
	workers := min(rig_work_workers(len(s.character.meshes[part].vertices)), len(trials) / 4)
	if workers > 1 {
		all := make([dynamic]i32, 0, len(trials) * 8, context.temp_allocator)
		for t in trials {
			append(&all, ..t.triangles)
		}
		slice.sort(all[:])
		job.triangles = slice.unique(all[:])
		job.values = make([][][2]f32, len(s.poses), context.temp_allocator)
		job.computed = make([][]bool, len(s.poses), context.temp_allocator)
		for i in 0 ..< len(s.poses) {
			job.values[i] = make([][2]f32, len(job.triangles), context.temp_allocator)
			job.computed[i] = make([]bool, len(job.triangles), context.temp_allocator)
		}
		rig_parallel_for(len(s.poses), workers, &job, proc(data: rawptr, worker, item: int) {
			job := (^Job)(data)
			s := job.s
			pose := &s.poses[item]
			faces := s.faces[job.part]
			current := s.rig.weights[job.part]
			old_points := pose.points[job.part]
			for t, k in job.triangles {
				f := faces[t]
				if f.area <= s.minimum_area {
					continue
				}
				if _, known := measure_get(s, item, job.part, t); known {
					continue
				}
				old_normal := rig_cross(old_points[f.b] - old_points[f.a], old_points[f.c] - old_points[f.a])
				pa, pv := rig_surface_measure(f.normal, old_normal, current[f.a], current[f.b], current[f.c], pose.rotations)
				job.values[item][k] = {pa, pv}
				job.computed[item][k] = true
			}
		})
		// New slots grow the shared arrays: one thread.
		for i in 0 ..< len(s.poses) {
			for t, k in job.triangles {
				if job.computed[i][k] {
					measure_set(s, i, part, t, job.values[i][k])
				}
			}
		}
	}
	s.frozen = true
	defer s.frozen = false
	rig_parallel_for(len(trials), max(workers, 1), &job, proc(data: rawptr, worker, item: int) {
		job := (^Job)(data)
		t := &job.trials[item]
		overrides: [2]Override
		for k in 0 ..< t.count {
			overrides[k] = {t.region[k], t.rows[k]}
		}
		candidate := Candidate{base = job.s.rig.weights[job.part], overrides = overrides[:t.count]}
		t.valid, t.gain = try_candidate(job.s, job.part, t.triangles, t.region[:t.count], &candidate, false)
	})
}

// SurfaceRepair.PairTransfers' Blend: first's weights moved amount toward second's.
@(private = "file")
edge_blend :: proc(s: ^Surface, part: int, first, second: i32, amount: f32) -> []Rig_Influence {
	rows := s.rig.weights[part]
	mixed := make([]Rig_Influence, len(rows[first]) + len(rows[second]), context.temp_allocator)
	for w, i in rows[first] {
		mixed[i] = {w.bone, w.weight * (1 - amount)}
	}
	for w, i in rows[second] {
		mixed[len(rows[first]) + i] = {w.bone, w.weight * amount}
	}
	return rig_skinning_cleanup(mixed, len(s.rig.bones), s.rig.profile.maximum_influences)
}

@(private = "file")
repair_junctions :: proc(s: ^Surface) {
	for part in 0 ..< len(s.faces) {
		in_seeds := next_stamp(s)
		seeds := make([dynamic]i32, 0, 64, s.scratch)
		for &pose in s.poses {
			for t in face_set_items(&pose.reversed[part]) {
				f := s.faces[part][t]
				for v in ([3]i32{f.a, f.b, f.c}) {
					if s.region[v] != in_seeds {
						s.region[v] = in_seeds
						append(&seeds, v)
					}
				}
			}
		}
		if len(seeds) == 0 {
			continue
		}
		slice.sort(seeds[:])
		candidates := junction_candidates(s.character.meshes[part], s.rig, part, seeds[:], s.neighbors[part], s.height, s.scratch)
		// Each candidate scored on its own thread (no measurement kept),
		// the best taken in candidate order.
		Job :: struct {
			s:          ^Surface,
			part:       int,
			candidates: []Candidate,
			regions:    [][]i32,
			faces:      [][]i32,
			valid:      []bool,
			gains:      []f64,
		}
		job := Job {
			s          = s,
			part       = part,
			candidates = candidates,
			regions    = make([][]i32, len(candidates), s.scratch),
			faces      = make([][]i32, len(candidates), s.scratch),
			valid      = make([]bool, len(candidates), s.scratch),
			gains      = make([]f64, len(candidates), s.scratch),
		}
		for &candidate, i in candidates {
			region := make([]i32, len(candidate.overrides), s.scratch)
			local := true
			for o, k in candidate.overrides {
				region[k] = o.vertex
				if !surface_local(s, o.row, s.character.meshes[part].vertices[o.vertex]) {
					local = false
				}
			}
			if len(region) == 0 || !local {
				continue
			}
			job.regions[i] = region
			job.faces[i] = region_triangles(s, part, region)
		}
		s.frozen = true
		rig_parallel_for(len(candidates), rig_work_workers(len(s.character.meshes[part].vertices)), &job, proc(data: rawptr, worker, item: int) {
			job := (^Job)(data)
			if job.regions[item] != nil {
				job.valid[item], job.gains[item] = try_candidate(job.s, job.part, job.faces[item], job.regions[item], &job.candidates[item], false)
			}
		})
		s.frozen = false
		best := -1
		best_gain: f64
		for i in 0 ..< len(candidates) {
			if job.valid[i] && job.gains[i] > best_gain {
				best, best_gain = i, job.gains[i]
			}
		}
		if best >= 0 {
			if ok, _ := try_candidate(s, part, job.faces[best], job.regions[best], &candidates[best], true); ok {
				s.accepted += 1
				for v in job.regions[best] {
					mark_edited(s, part, v)
				}
			}
		}
	}
}

// JunctionWeights.Candidates: the inner-thigh surface shared by both legs
// evened out over a geodesic radius, at three radii and four strengths.
// Only rows that change are overrides.
@(private = "file")
junction_candidates :: proc(mesh: Rig_Mesh_Part, rig: ^Rig_Generated, part: int, seeds: []i32, neighbors: Rig_Adjacency, height: f32, allocator: runtime.Allocator) -> []Candidate {
	left := rig_bone_of_role(rig, "UpperLeg.L")
	right := rig_bone_of_role(rig, "UpperLeg.R")
	if left < 0 || right < 0 || rig.bones[left].parent != rig.bones[right].parent {
		return nil
	}
	original := rig.weights[part]
	weight_of :: proc(row: []Rig_Influence, bone: int) -> f32 {
		sum: f32
		for w in row {
			if int(w.bone) == bone {
				sum += w.weight
			}
		}
		return sum
	}
	distance := make([]f32, len(mesh.vertices), context.temp_allocator)
	for &d in distance {
		d = math.INF_F32
	}
	queue := make([dynamic]Queued, 0, 64, context.temp_allocator)
	for v in seeds {
		l, r := weight_of(original[v], left), weight_of(original[v], right)
		if l + r < .5 || min(l, r) < (l + r) * .2 {
			continue
		}
		distance[v] = 0
		heap_push(&queue, {v, 0})
	}
	if len(queue) == 0 {
		return nil
	}
	limit := height * .12
	for len(queue) > 0 {
		q := heap_pop(&queue)
		if q.cost > distance[q.vertex] || q.cost > limit {
			continue
		}
		for n in rig_neighbors_of(neighbors, int(q.vertex)) {
			next := q.cost + rig_distance(mesh.vertices[q.vertex], mesh.vertices[n])
			if next >= distance[n] || next > limit {
				continue
			}
			distance[n] = next
			heap_push(&queue, {n, next})
		}
	}
	out := make([dynamic]Candidate, 0, 12, allocator)
	for radius in ([3]f32{.05, .08, .12}) {
		for amount in ([4]f32{.25, .5, .75, 1}) {
			overrides := make([dynamic]Override, 0, 64, allocator)
			for v in 0 ..< len(original) {
				if distance[v] >= radius * height {
					continue
				}
				l, r := weight_of(original[v], left), weight_of(original[v], right)
				total := l + r
				if l <= 0 || r <= 0 {
					continue
				}
				t := distance[v] / (radius * height)
				support := rig_clamp(min(l, r) / (total * .25), 0, 1)
				blend := amount * (1 - t * t * (3 - 2 * t)) * support * support * (3 - 2 * support)
				row := make([]Rig_Influence, len(original[v]), allocator)
				changed := false
				for w, i in original[v] {
					row[i] = w
					if int(w.bone) == left || int(w.bone) == right {
						row[i].weight = w.weight * (1 - blend) + total * .5 * blend
						changed ||= row[i].weight != w.weight
					}
				}
				if changed {
					append(&overrides, Override{i32(v), row})
				}
			}
			append(&out, Candidate{base = original, overrides = overrides[:]})
		}
	}
	return out[:]
}

// A binary heap of vertices by cost, for the geodesic searches (the library's
// PriorityQueue: equal costs leave in no promised order).
Queued :: struct {
	vertex: i32,
	cost:   f32,
}

heap_push :: proc(h: ^[dynamic]Queued, q: Queued) {
	append(h, q)
	i := len(h) - 1
	for i > 0 {
		parent := (i - 1) / 2
		if h[parent].cost <= h[i].cost {
			break
		}
		h[parent], h[i] = h[i], h[parent]
		i = parent
	}
}

heap_pop :: proc(h: ^[dynamic]Queued) -> Queued {
	top := h[0]
	last := pop(h)
	if len(h) > 0 {
		h[0] = last
		i := 0
		for {
			l, r := 2 * i + 1, 2 * i + 2
			smallest := i
			if l < len(h) && h[l].cost < h[smallest].cost {
				smallest = l
			}
			if r < len(h) && h[r].cost < h[smallest].cost {
				smallest = r
			}
			if smallest == i {
				break
			}
			h[i], h[smallest] = h[smallest], h[i]
			i = smallest
		}
	}
	return top
}

// SurfaceRepair.TryCandidate: whether new weights on region improve every
// pose's faces around it without creating or worsening a fold, collapse or
// stretch; commit writes them into the rig and the cached poses.
@(private = "file")
try_candidate :: proc(s: ^Surface, part: int, triangles: []i32, region: []i32, candidate: ^Candidate, commit: bool) -> (ok: bool, gain: f64) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	rig := s.rig
	src := s.character.meshes[part].vertices
	current := rig.weights[part]
	faces := s.faces[part]
	for v in region {
		if !rig_validation_allows(s.geometry, part, int(v), src[v], candidate_get(candidate, v)) {
			return false, 0
		}
	}
	// A large region (a whole proposed candidate) finds its points through
	// an index; a small one by scanning.
	slot: []i32
	if len(region) > 64 {
		slot = make([]i32, len(src), context.temp_allocator)
		slice.fill(slot, -1)
		for v, k in region {
			slot[v] = i32(k)
		}
	}
	// Bones the trial touches: a pose turning none of them leaves its faces
	// at their bind shape and scores nothing. A commit visits every pose.
	bones: [dynamic]i32
	if !commit {
		bones = make([dynamic]i32, 0, 16, context.temp_allocator)
		for t in triangles {
			f := faces[t]
			for v in ([3]i32{f.a, f.b, f.c}) {
				for w in current[v] {
					append(&bones, w.bone)
				}
				for w in candidate_get(candidate, v) {
					append(&bones, w.bone)
				}
			}
		}
	}
	updates: [][][3]f32
	reversals: [][dynamic]i32
	if commit {
		updates = make([][][3]f32, len(s.poses), context.temp_allocator)
		reversals = make([][dynamic]i32, len(s.poses), context.temp_allocator)
	}
	scratch := make([][3]f32, len(region), context.temp_allocator)
	total_improvement: f64
	hh := s.height * s.height
	for &pose, pose_index in s.poses {
		if !commit {
			all_still := true
			for b in bones {
				if !pose.still[b] {
					all_still = false
					break
				}
			}
			if all_still {
				continue
			}
		}
		points := commit ? make([][3]f32, len(region), context.temp_allocator) : scratch
		for v, k in region {
			value := rig_skin_point(pose.motions, src[v], candidate_get(candidate, v))
			if !rig_finite(value) {
				return false, 0
			}
			points[k] = value
		}
		old_points := pose.points[part]
		point :: #force_inline proc(region, slot: []i32, points, old: [][3]f32, v: i32) -> [3]f32 {
			if slot != nil {
				return slot[v] >= 0 ? points[slot[v]] : old[v]
			}
			for r, k in region {
				if r == v {
					return points[k]
				}
			}
			return old[v]
		}
		old_deficit, new_deficit, old_volume, new_volume, old_error, new_error: f64
		reversed: [dynamic]i32
		if commit {
			reversed = make([dynamic]i32, 0, 8, context.temp_allocator)
		}
		for t in triangles {
			f := faces[t]
			a := point(region, slot, points, old_points, f.a)
			b := point(region, slot, points, old_points, f.b)
			c := point(region, slot, points, old_points, f.c)
			normal := rig_cross(b - a, c - a)
			if f.area > s.minimum_area {
				ratio := rig_length(normal) / f.area
				old_normal := rig_cross(old_points[f.b] - old_points[f.a], old_points[f.c] - old_points[f.a])
				old_ratio := rig_length(old_normal) / f.area
				if !rig_finite_f(ratio) || ratio < min(.025, old_ratio) - .000001 {
					return false, 0
				}
				old_error += f64(max(0, (.025 - old_ratio) / .025))
				new_error += f64(max(0, (.025 - ratio) / .025))
				if commit && ratio < .025 {
					append(&reversed, t)
				}
				previous, known := measure_get(s, pose_index, part, t)
				if !known {
					pa, pv := rig_surface_measure(f.normal, old_normal, current[f.a], current[f.b], current[f.c], pose.rotations)
					previous = {pa, pv}
					if !s.frozen {
						measure_set(s, pose_index, part, t, previous)
					}
				}
				na, nv := rig_surface_measure(f.normal, normal, candidate_get(candidate, f.a), candidate_get(candidate, f.b), candidate_get(candidate, f.c), pose.rotations)
				if !rig_finite_f(previous[0]) || !rig_finite_f(na) || !rig_finite_f(previous[1]) || !rig_finite_f(nv) {
					return false, 0
				}
				if na < RIG_REVERSAL_LIMIT {
					if previous[0] >= RIG_REVERSAL_LIMIT {
						return false, 0
					}
					if commit {
						append(&reversed, t)
					}
				}
				// The library scales in float, then sums in double.
				share := f.area / hh
				old_deficit += f64(share * max(0, -previous[0]))
				new_deficit += f64(share * max(0, -na))
				old_volume += f64(share * max(0, -previous[1]))
				new_volume += f64(share * max(0, -nv))
			}
			for e in 0 ..< 3 {
				v, n, length := rig_bind_triangle_edge(f, e)
				if length <= s.height * 1e-6 {
					continue
				}
				stretch := rig_distance(point(region, slot, points, old_points, v), point(region, slot, points, old_points, n)) / length
				old_stretch := rig_distance(old_points[v], old_points[n]) / length
				limit := pose.stress.maximum_stretch <= 4 ? min(4, pose.stress.maximum_stretch * 1.01) : max(4, old_stretch)
				if !rig_finite_f(stretch) || stretch > limit + .00001 {
					return false, 0
				}
				old_error += f64(max(0, old_stretch / 4 - 1))
				new_error += f64(max(0, stretch / 4 - 1))
				if commit && stretch > 4 {
					append(&reversed, t)
				}
			}
		}
		if new_deficit > old_deficit + 1e-9 || new_volume > old_volume + 1e-9 {
			return false, 0
		}
		if new_error > old_error + 1e-7 {
			return false, 0
		}
		total_improvement += old_volume - new_volume + old_error - new_error
		if commit {
			updates[pose_index] = points
			reversals[pose_index] = reversed
		}
	}
	if total_improvement <= 1e-9 {
		return false, 0
	}
	gain = total_improvement
	if !commit {
		return true, gain
	}
	rows := weights_edit_part(&s.edit, rig, part)
	for v in region {
		rows[v] = candidate_get(candidate, v)
	}
	for t in triangles {
		measure_forget(s, part, t)
	}
	for &pose, i in s.poses {
		for v, k in region {
			pose.points[part][v] = updates[i][k]
		}
		for t in triangles {
			face_set_remove(&pose.reversed[part], t)
		}
		for t in reversals[i] {
			face_set_add(&pose.reversed[part], t)
		}
	}
	return true, gain
}
