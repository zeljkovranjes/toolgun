// A proxy's rig carried to its dense character (rig_proxy.odin): each dense
// vertex takes the weights of the closest point on the proxy surface near
// the proxy vertex it collapsed into (so a finger's vertices stay on that
// finger and a lip's on that lip), interpolated across that triangle, the
// strongest influences kept; one smoothing pass on the dense mesh's own
// graph, within each vertex's influences, takes out the proxy's facets.
// The result is validated on the dense mesh with the same stress poses and
// joint probes, and repaired locally where the dense surface folds.
package domain

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

// The issue codes the dense validation measures again; the proxy's other
// issues (head and torso rules, candidates, prior) carry over.
@(private = "file")
dense_measured :: proc(code: string) -> bool {
	switch code {
	case "profile", "duplicate", "hierarchy", "frame", "joint-placement", "mapping", "required", "weights", "influences", "normalization", "weight-ownership", "nondeforming-influence", "weight-region", "optional-pose", "surface-reversal", "deformation", "joint-deformation", "helper-placement":
		return true
	}
	return false
}

// The proxy's rig on the dense character: weights carried over, then
// validated and locally repaired there. Everything the result keeps is
// copied into the context allocator, so the proxy's rig may be freed.
rig_proxy_finish :: proc(proxy: ^Rig_Proxy, rig: ^Rig_Generated) -> ^Rig_Generated {
	rig_progress_stage(.Transfer)
	dense := proxy.dense
	out := new(Rig_Generated)
	out^ = {profile = rig.profile, bones = slice.clone(rig.bones)}
	for &b in out.bones {
		b.role = strings.clone(b.role)
		b.name = strings.clone(b.name)
	}
	if rig.anatomy != nil {
		out.anatomy = rig_anatomy_copy(rig.anatomy)
		for &p in out.anatomy.points {
			p.role = strings.clone(p.role)
		}
		for &p in out.anatomy.geometric_hand_points {
			p.role = strings.clone(p.role)
		}
		for &warning in out.anatomy.warnings {
			warning = strings.clone(warning)
		}
	}
	out.weights = proxy_transfer(proxy, rig)
	keep_local(dense, out)
	// A statue's base stays where it stands: all on the root.
	root := 0
	for b, i in rig.bones {
		if b.parent < 0 {
			root = i
			break
		}
	}
	for still, p in proxy.still {
		if still {
			rows := out.weights[p]
			block := make([]Rig_Influence, len(rows))
			for &row, v in rows {
				block[v] = {i32(root), 1}
				row = block[v:v + 1]
			}
		}
	}
	if rig_cancelled() {
		return out
	}
	rig_progress_stage(.Validation)
	authored := rig_source_head(out)
	geometry := rig_validation_geometry_make(dense)
	rig_validation_fold_unit_set(dense, rig_validation_fold_unit(proxy.character))
	report, checks := dense_measure(dense, out, geometry)
	if dense_score(report, checks) > 0 && !has_error_except(report, "deformation") {
		rig_progress_stage(.Repair)
		report, checks = dense_repair(proxy, out, geometry, report, checks)
	}
	finish_report(dense, out, rig, &report, checks, authored)
	for note in proxy.notes {
		add_issue(&out.report, "proxy", note, false)
	}
	return out
}

@(private = "file")
finish_report :: proc(character: ^Rig_Character, out, rig: ^Rig_Generated, report: ^Rig_Validation_Report, checks: []Rig_Joint_Check, authored: bool) {
	remaining := 0
	roles := make([dynamic]string, 0, 8, context.temp_allocator)
	for c in checks {
		append(&report.joint_stress_tests, c.result)
		if !rig_joint_coverage_bad(c.result) {
			continue
		}
		remaining += 1
		if !slice.contains(roles[:], c.pose.role) {
			append(&roles, c.pose.role)
		}
	}
	if remaining > 0 {
		add_issue(report, "joint-deformation", fmt.aprintf("%d joint motions still have unsafe deformation: %s.", remaining, join_strings(roles[:], ", ")), true, roles[0])
	}
	for issue in rig.report.issues {
		if issue.code == "weight-bleeding" && !rig_trunk_region_has_bleeding(rig_trunk_region_make(character, out), character, out) {
			continue
		}
		if !dense_measured(issue.code) && !(authored && issue.code == "head-weight-bleeding") {
			append(&report.issues, Rig_Validation_Issue{strings.clone(issue.code), strings.clone(issue.message), issue.error, strings.clone(issue.role)})
		}
	}
	if authored {
		add_issue(report, "source-head", "Kept the imported head and neck skin boundary.", false, "Head")
	}
	report.repairs += rig.report.repairs
	report.repair_passes += rig.report.repair_passes
	report.native_stress_tests = rig_report_clone(rig.report).native_stress_tests
	out.report = report^
}

@(private)
rig_finish_source_head :: proc(character: ^Rig_Character, rig: ^Rig_Generated) {
	if !rig_source_head(rig) {
		return
	}
	geometry := rig_validation_geometry_make(character)
	report, checks := dense_measure(character, rig, geometry)
	finish_report(character, rig, rig, &report, checks, true)
}

// SkinningLocality on the dense surface. The proxy keeps every influence
// within its bone's reach, but the dense surface bulges a little past the
// proxy's, so a weight at the edge of a bone's reach can carry just beyond
// it: such a weight is cut to RIG_PROXY_FAR_SHARE (the validator lets any
// bone hold up to .05 anywhere), the rest given to the vertex's strongest
// influence in reach.
@(private = "file")
keep_local :: proc(dense: ^Rig_Character, rig: ^Rig_Generated) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	Local :: struct {
		rig:      ^Rig_Generated,
		ends:     [][3]f32,
		locality: Rig_Skinning_Locality,
		mesh:     Rig_Mesh_Part,
		rows:     [][]Rig_Influence,
	}
	l := Local{rig = rig, ends = rig_geometry_segment_ends(rig, context.temp_allocator)}
	l.locality = rig_skinning_locality_make(dense, rig, l.ends, context.temp_allocator)
	for mesh, p in dense.meshes {
		if mesh.kind == .Accessory {
			continue
		}
		l.mesh, l.rows = mesh, rig.weights[p]
		count := len(mesh.vertices)
		rig_parallel_for((count + TRANSFER_CHUNK - 1) / TRANSFER_CHUNK, rig_work_workers(count), &l, proc(data: rawptr, worker, item: int) {
			l := (^Local)(data)
			for v in item * TRANSFER_CHUNK ..< min((item + 1) * TRANSFER_CHUNK, len(l.rows)) {
				point := l.mesh.vertices[v]
				row := l.rows[v]
				far :: proc(l: ^Local, point: [3]f32, x: Rig_Influence) -> bool {
					bone := l.rig.bones[x.bone]
					return rig_distance(point, rig_closest_on_segment(point, bone.position, l.ends[x.bone])) > rig_skinning_locality_limit(&l.locality, int(x.bone), point)
				}
				// The strongest influence in reach takes what is cut; with
				// none in reach the row stays as the proxy gave it.
				keeper := -1
				for x, i in row {
					if !far(l, point, x) && (keeper < 0 || x.weight > row[keeper].weight) {
						keeper = i
					}
				}
				if keeper < 0 {
					continue
				}
				excess: f32
				for &x, i in row {
					if i != keeper && x.weight > RIG_PROXY_FAR_SHARE && far(l, point, x) {
						excess += x.weight - RIG_PROXY_FAR_SHARE
						x.weight = RIG_PROXY_FAR_SHARE
					}
				}
				if excess == 0 {
					continue
				}
				row[keeper].weight += excess
				slice.sort_by(row, proc(a, b: Rig_Influence) -> bool {return a.weight > b.weight})
			}
		})
	}
}

// What a transferred influence past its bone's reach is cut to.
@(private = "file")
RIG_PROXY_FAR_SHARE :: f32(.04)

// The dense rig's validation and joint probes (none once it fails on more
// than deformation).
@(private = "file")
dense_measure :: proc(dense: ^Rig_Character, rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry) -> (report: Rig_Validation_Report, checks: []Rig_Joint_Check) {
	report = rig_validator_validate(dense, rig, nil, geometry)
	if !has_error_except(report, "deformation") && !rig_cancelled() {
		checks = dense_coverage_measure(dense, rig, geometry)
	}
	return
}

// ---- joint probes on a dense mesh -----------------------------------------------------------

// JointCoverage.Measure (rig_joint_coverage_measure) for a mesh judged patch
// by patch, with the same results, in a fraction of its memory: a probe's
// faces are kept as indices and summed straight into patches, where the
// library's copies every face it measures (gigabytes on a dense mesh with
// a worker per core).
@(private = "file")
dense_coverage_measure :: proc(dense: ^Rig_Character, rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry) -> []Rig_Joint_Check {
	if !rig_validator_fine(dense, geometry.height) {
		return rig_joint_coverage_measure(dense, rig, geometry)
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	joints := make([dynamic]int, 0, len(rig.bones), context.temp_allocator)
	for _, j in rig.bones {
		if rig_geometry_can_pose(rig, j) {
			append(&joints, j)
		}
	}
	result := make([]Rig_Joint_Check, len(joints) * 6)
	total := 0
	for m in dense.meshes {
		total += len(m.vertices)
	}
	job := Coverage_Job {
		dense    = dense,
		rig      = rig,
		joints   = joints[:],
		faces    = rig_validation_faces(geometry),
		height   = geometry.height,
		result   = result,
	}
	job.patches, job.patch_count = cache_patches(dense, geometry.cache)
	workers := max(1, min(rig_work_workers(total), len(joints), RIG_DENSE_COVERAGE_WORKERS))
	job.scratch = make([]Coverage_Scratch, workers, context.temp_allocator)
	for &s in job.scratch {
		s.moving = make([]bool, len(rig.bones), context.temp_allocator)
		s.touched = make([][]bool, len(dense.meshes), context.temp_allocator)
		s.posed = make([][][3]f32, len(dense.meshes), context.temp_allocator)
		s.kept = make([][dynamic]i32, len(dense.meshes), context.temp_allocator)
		s.used = make([][dynamic]i32, len(dense.meshes), context.temp_allocator)
		for m, p in dense.meshes {
			s.touched[p] = make([]bool, len(m.vertices), context.temp_allocator)
			s.posed[p] = make([][3]f32, len(m.vertices), context.temp_allocator)
			s.kept[p] = make([dynamic]i32, 0, 1024, context.temp_allocator)
			s.used[p] = make([dynamic]i32, 0, 1024, context.temp_allocator)
		}
		s.sums = make([]Coverage_Patch, job.patch_count, context.temp_allocator)
	}
	rig_parallel_for(len(joints), workers, &job, proc(raw: rawptr, worker, index: int) {
		job := (^Coverage_Job)(raw)
		arena: runtime.Arena
		context.allocator = runtime.arena_allocator(&arena)
		defer runtime.arena_destroy(&arena)
		s := &job.scratch[worker]
		rig := job.rig
		joint := job.joints[index]
		for b in 0 ..< len(s.moving) {
			s.moving[b] = b == joint || b > joint && rig.bones[b].parent >= 0 && s.moving[rig.bones[b].parent]
		}
		for part, p in job.faces {
			weights := rig.weights[p]
			touched := s.touched[p]
			for row, v in weights {
				touched[v] = false
				for w in row {
					if s.moving[w.bone] {
						touched[v] = true
						break
					}
				}
			}
			clear(&s.kept[p])
			clear(&s.used[p])
			// Corners of a kept face, each once (touched now marks "used").
			for f, i in part {
				if touched[f.a] || touched[f.b] || touched[f.c] {
					append(&s.kept[p], i32(i))
				}
			}
			for &t in touched {
				t = false
			}
			for i in s.kept[p] {
				f := part[i]
				for v in ([3]i32{f.a, f.b, f.c}) {
					if !touched[v] {
						touched[v] = true
						append(&s.used[p], v)
					}
				}
			}
		}
		names := [3]string{"X", "Y", "Z"}
		axes := [3][3]f32{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}
		probe := index * 6
		for axis, a in axes {
			for degrees in ([2]f32{-30, 30}) {
				pose := Rig_Stress_Pose {
					name    = fmt.aprintf("Joint %s %s %+d", rig.bones[joint].role, names[a], int(degrees), allocator = runtime.heap_allocator()),
					role    = rig.bones[joint].role,
					axis    = axis,
					degrees = degrees,
				}
				transforms := rig_deformation_pose_transforms(rig, pose)
				motions := rig_bone_motions(rig, transforms.positions, transforms.rotations)
				r := coverage_probe(job, s, motions, transforms.rotations)
				r.pose = pose.name
				r.role = pose.role
				job.result[probe] = {pose, r}
				probe += 1
			}
		}
	})
	return result
}

// Joint coverage measured this many probes' joints at once at most: each
// worker keeps a posed copy of the mesh.
@(private = "file")
RIG_DENSE_COVERAGE_WORKERS :: 8

@(private = "file")
Coverage_Job :: struct {
	dense:       ^Rig_Character,
	rig:         ^Rig_Generated,
	joints:      []int,
	faces:       [][]Rig_Bind_Triangle,
	patches:     [][]i32,
	patch_count: int,
	height:      f32,
	scratch:     []Coverage_Scratch,
	result:      []Rig_Joint_Check,
}

@(private = "file")
Coverage_Scratch :: struct {
	moving:  []bool,
	// Per mesh: per vertex scratch flags, posed positions; the probe's faces
	// and their corners.
	touched: [][]bool,
	posed:   [][][3]f32,
	kept:    [][dynamic]i32,
	used:    [][dynamic]i32,
	sums:    []Coverage_Patch,
}

// A patch's sums, as RigValidator's Patch keeps them.
@(private = "file")
Coverage_Patch :: struct {
	posed, transported:      [3]f32,
	bind_area, posed_area:   f64,
	bind_edges, posed_edges: f64,
}

// One probe measured patch by patch as rig_validator_measure_deformed
// measures the faces a joint's skin reaches (measure_patches without still
// bones): the same sums in the same order.
@(private = "file")
coverage_probe :: proc(job: ^Coverage_Job, s: ^Coverage_Scratch, motions: []Rig_Bone_Motion, rotations: []quaternion128) -> Rig_Stress_Result {
	rig := job.rig
	non_finite, invalid := 0, 0
	surface_area: f64
	for &x in s.sums {
		x = {}
	}
	tiny_area := job.height * job.height * 1e-10
	tiny_edge := job.height * 1e-6
	for part, p in job.faces {
		src := job.dense.meshes[p].vertices
		weights := rig.weights[p]
		dst := s.posed[p]
		for v in s.used[p] {
			dst[v] = rig_skin_point(motions, src[v], weights[v])
			if !rig_finite(dst[v]) {
				non_finite += 1
			}
		}
		own := job.patches[p]
		for i in s.kept[p] {
			face := part[i]
			a, b, c := face.a, face.b, face.c
			if !rig_finite_f(face.area) {
				invalid += 1
				continue
			}
			if face.area <= tiny_area {
				continue
			}
			posed_normal := rig_cross(dst[b] - dst[a], dst[c] - dst[a])
			posed_area := rig_length(posed_normal)
			if !rig_finite_f(posed_area) {
				invalid += 1
				continue
			}
			patch := &s.sums[own[face.face]]
			patch.posed += posed_normal
			patch.transported += rig_surface_transported(face.normal, weights[a], weights[b], weights[c], rotations)
			patch.bind_area += f64(face.area)
			patch.posed_area += f64(posed_area)
			surface_area += f64(face.area)
			for e in 0 ..< 3 {
				x, y, length := rig_bind_triangle_edge(face, e)
				posed_length := rig_distance(dst[x], dst[y])
				if !rig_finite_f(length) || !rig_finite_f(posed_length) {
					invalid += 1
					continue
				}
				if length <= tiny_edge {
					continue
				}
				patch.bind_edges += f64(length) * f64(length)
				patch.posed_edges += f64(posed_length) * f64(posed_length)
			}
		}
	}
	stretch, min_area: f32 = 1, 1
	source_edge, deformed_edge: f32
	reversed := 0
	reversed_area, folded_area: f64
	largest_fold: f32
	for patch in s.sums {
		if patch.bind_area <= 0 && patch.bind_edges <= 0 {
			continue
		}
		area_ratio: f32 = 1
		if patch.bind_area > 0 {
			ratio := f32(patch.posed_area / patch.bind_area)
			area_ratio = ratio
			if rig_finite_f(ratio) {
				min_area = min(min_area, ratio)
			} else {
				invalid += 1
			}
		}
		denominator := rig_length(patch.posed) * rig_length(patch.transported)
		alignment := denominator > 0 && rig_finite_f(denominator) ? rig_clamp(rig_dot(patch.posed, patch.transported) / denominator, -1, 1) : math.nan_f32()
		if math.is_nan(alignment) {
			invalid += 1
		} else if alignment < RIG_REVERSAL_LIMIT {
			reversed += 1
			reversed_area += patch.bind_area
		}
		if alignment < RIG_REVERSAL_LIMIT || area_ratio < .025 {
			folded_area += patch.bind_area
			largest_fold = max(largest_fold, f32(patch.bind_area))
		}
		if patch.bind_edges > 0 {
			ratio := f32(math.sqrt(patch.posed_edges / patch.bind_edges))
			if !rig_finite_f(ratio) {
				invalid += 1
			} else if ratio > stretch {
				stretch = ratio
				source_edge = f32(math.sqrt(patch.bind_edges))
				deformed_edge = f32(math.sqrt(patch.posed_edges))
			}
		}
	}
	return {
		maximum_stretch = stretch,
		minimum_area_ratio = min_area,
		non_finite_vertices = non_finite,
		source_edge_length = source_edge,
		deformed_edge_length = deformed_edge,
		non_finite_measurements = invalid,
		reversed_triangles = reversed,
		reversed_area_fraction = surface_area > 0 ? f32(reversed_area / surface_area) : 0,
		folded_area_fraction = surface_area > 0 ? f32(folded_area / surface_area) : 0,
		largest_fold = fold_size(job.dense, largest_fold),
	}
}

// How badly the stress poses and probes deform: folds, and how far past the
// stretch and area limits; 0 for none.
@(private = "file")
dense_score :: proc(report: Rig_Validation_Report, checks: []Rig_Joint_Check) -> (score: f64) {
	add :: proc(score: ^f64, r: Rig_Stress_Result) {
		score^ += f64(r.reversed_triangles) + 1e6 * f64(r.non_finite_vertices + r.non_finite_measurements) + 100 * max(0, f64(r.maximum_stretch) / 4 - 1) + 100 * max(0, 1 - f64(r.minimum_area_ratio) / .025)
	}
	for r in report.stress_tests {
		add(&score, r)
	}
	for c in checks {
		// A large fold on one joint matters more than several harmless
		// reversals in creases on other parts of the model.
		if rig_joint_coverage_bad(c.result) {
			score += 100
		}
		add(&score, c.result)
	}
	return
}

// Where the dense surface folds, smoothed locally: the vertices of the
// faces each failing pose or probe turns over or crushes, a few rings
// around them, smoothed over the dense graph (taking their neighbours'
// influences); kept while the folds and limits measured get better.
@(private = "file")
dense_repair :: proc(proxy: ^Rig_Proxy, rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry, initial: Rig_Validation_Report, initial_checks: []Rig_Joint_Check) -> (report: Rig_Validation_Report, checks: []Rig_Joint_Check) {
	dense := proxy.dense
	report, checks = initial, initial_checks
	score := dense_score(report, checks)
	graphs := make([]Rig_Adjacency, len(dense.meshes), context.temp_allocator)
	for mesh, p in dense.meshes {
		graphs[p] = welded_graph(mesh, proxy.welded[p], len(proxy.welded_to[p]), context.temp_allocator)
	}
	for round in 0 ..< RIG_DENSE_REPAIR_ROUNDS {
		if rig_cancelled() {
			break
		}
		poses := make([dynamic]Rig_Stress_Pose, 0, 16, context.temp_allocator)
		for r in report.stress_tests {
			if r.reversed_triangles > 0 || r.maximum_stretch > 4 || r.minimum_area_ratio < .025 {
				for p in geometry.poses {
					if p.name == r.pose {
						append(&poses, p)
						break
					}
				}
			}
		}
		for c in checks {
			if rig_joint_coverage_bad(c.result) {
				append(&poses, c.pose)
			}
		}
		if len(poses) == 0 {
			break
		}
		candidate := new(Rig_Generated)
		candidate^ = rig^
		marked := bad_regions(dense, rig, geometry, poses[:], proxy)
		candidate.weights = smooth_regions(dense, rig, proxy, graphs, marked, 2 + round)
		_ = rig_source_head(candidate)
		next_report, next_checks := dense_measure(dense, candidate, geometry)
		next := dense_score(next_report, next_checks)
		if has_error_except(next_report, "deformation") || next >= score {
			break
		}
		rig.weights = candidate.weights
		report, checks, score = next_report, next_checks, next
		if score == 0 {
			return
		}
	}
	if rig_report_passed(report) && !rig_cancelled() {
		return dense_joint_fit(dense, rig, geometry, report, checks, score)
	}
	return
}

// A shared palm can pass every curl and still fold when fingers spread.
// Fit all six directions of each failing joint alongside the standard
// poses, retaining those constraints even after a joint is repaired.
@(private = "file")
dense_joint_fit :: proc(dense: ^Rig_Character, rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry, initial: Rig_Validation_Report, initial_checks: []Rig_Joint_Check, initial_score: f64) -> (report: Rig_Validation_Report, checks: []Rig_Joint_Check) {
	report, checks = initial, initial_checks
	score := initial_score
	current := rig^
	current_report, current_checks := report, checks
	active := make(map[string]bool, context.temp_allocator)
	seams: Rig_Weight_Seams
	// Bound the fit's per-pose buffers. Widespread failures need a new
	// initial skin, not a local repair; leave their errors intact.
	max_joints :: 16
	limit := len(geometry.poses) + 6 * max_joints
	poses := make([dynamic]Rig_Stress_Pose, 0, limit, context.temp_allocator)
	samples := Rig_Validation_Report{stress_tests = make([dynamic]Rig_Stress_Result, 0, limit, context.temp_allocator)}
	for pass in 0 ..< 5 {
		failed := false
		for c in current_checks {
			if rig_joint_coverage_bad(c.result) {
				active[c.pose.role] = true
				failed = true
			}
		}
		if !failed && rig_report_passed(current_report) || len(active) > max_joints || rig_cancelled() {
			break
		}
		if pass == 0 {
			seams = rig_weight_seams_make(dense, rig.weights, context.temp_allocator)
		}
		clear(&poses)
		clear(&samples.stress_tests)
		append(&poses, ..geometry.poses)
		append(&samples.stress_tests, ..current_report.stress_tests[:])
		for c in current_checks {
			if active[c.pose.role] {
				append(&poses, c.pose)
				append(&samples.stress_tests, c.result)
			}
		}
		scope := geometry^
		scope.poses = poses[:]
		// Grow support once, refine within the influence budget, then let
		// stubborn folds trade their weakest influence for a neighbour.
		candidate := current
		candidate.weights = rig_pose_weight_fit_solve(dense, &current, &scope, samples, seams, expand_support = pass == 0, repair_support = pass == 2, iterations = 400, prioritize = pass > 0)
		_ = rig_source_head(&candidate)
		if rig_cancelled() || !rig_weight_seams_preserved(seams, candidate.weights) {
			break
		}
		next_report, next_checks := dense_measure(dense, &candidate, geometry)
		if has_error_except(next_report, "deformation") || len(next_checks) != len(checks) {
			break
		}
		current, current_report, current_checks = candidate, next_report, next_checks
		next := dense_score(next_report, next_checks)
		if !rig_report_passed(next_report) || next >= score {
			continue
		}
		next_report.repairs += report.repairs + rows_changed(rig.weights, candidate.weights)
		next_report.repair_passes += report.repair_passes + 1
		rig.weights = candidate.weights
		report, checks, score = next_report, next_checks, next
	}
	return
}

// Local smoothing rounds on the dense mesh, each over a wider ring.
@(private = "file")
RIG_DENSE_REPAIR_ROUNDS :: 4

// The welded graph of a dense mesh: each welded vertex's triangle
// neighbours (repeats kept: a shared edge counts twice).
@(private = "file")
welded_graph :: proc(mesh: Rig_Mesh_Part, source: []i32, count: int, allocator: runtime.Allocator) -> Rig_Adjacency {
	start := make([]i32, count + 1, allocator)
	for t := 0; t + 2 < len(mesh.triangles); t += 3 {
		for k in 0 ..< 3 {
			start[source[mesh.triangles[t + k]] + 1] += 2
		}
	}
	for v in 0 ..< count {
		start[v + 1] += start[v]
	}
	items := make([]i32, start[count], allocator)
	fill := make([]i32, count, context.temp_allocator)
	for t := 0; t + 2 < len(mesh.triangles); t += 3 {
		for k in 0 ..< 3 {
			a, b, c := source[mesh.triangles[t + k]], source[mesh.triangles[t + (k + 1) % 3]], source[mesh.triangles[t + (k + 2) % 3]]
			items[start[a] + fill[a]] = b
			items[start[a] + fill[a] + 1] = c
			fill[a] += 2
		}
	}
	return {start, items}
}

@(private = "file")
Bad_Job :: struct {
	dense:    ^Rig_Character,
	rig:      ^Rig_Generated,
	geometry: ^Rig_Validation_Geometry,
	poses:    []Rig_Stress_Pose,
	fine:     bool,
	patches:  [][]i32,
	count:    int,
	// Per worker: patch sums; per mesh, per face: marked bad by any pose.
	sums:     [][]Bad_Patch,
	bad:      [][]bool,
}

@(private = "file")
Bad_Patch :: struct {
	posed, transported:      [3]f32,
	bind_area, posed_area:   f32,
	bind_edges, posed_edges: f32,
}

// Per dense mesh, per welded vertex: whether a face some pose folds,
// crushes or overstretches touches it, judged as the validator judges it
// (patch by patch on a fine mesh).
@(private = "file")
bad_regions :: proc(dense: ^Rig_Character, rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry, poses: []Rig_Stress_Pose, proxy: ^Rig_Proxy) -> [][]bool {
	faces := rig_validation_faces(geometry)
	job := Bad_Job {
		dense    = dense,
		rig      = rig,
		geometry = geometry,
		poses    = poses,
		fine     = rig_validator_fine(dense, geometry.height),
		bad      = make([][]bool, len(faces), context.temp_allocator),
	}
	for f, p in faces {
		job.bad[p] = make([]bool, len(f), context.temp_allocator)
	}
	if job.fine {
		job.patches, job.count = cache_patches(dense, geometry.cache)
	}
	workers := min(len(poses), 8)
	job.sums = make([][]Bad_Patch, workers, context.temp_allocator)
	for w in 0 ..< workers {
		job.sums[w] = make([]Bad_Patch, job.fine ? job.count : 0, context.temp_allocator)
	}
	rig_parallel_for(len(poses), workers, &job, proc(data: rawptr, worker, item: int) {
		job := (^Bad_Job)(data)
		arena: runtime.Arena
		context.allocator = runtime.arena_allocator(&arena)
		defer runtime.arena_destroy(&arena)
		rig := job.rig
		height := job.geometry.height
		transforms := rig_validation_transforms(job.geometry, rig, job.poses[item])
		motions := rig_bone_motions(rig, transforms.positions, transforms.rotations, context.allocator)
		still := still_bones(rig, transforms, height)
		faces := rig_validation_faces(job.geometry)
		sums := job.sums[worker]
		for &s in sums {
			s = {}
		}
		bad := make([]bool, job.fine ? job.count : 0)
		for part, p in faces {
			src := job.dense.meshes[p].vertices
			weights := rig.weights[p]
			for face, f in part {
				if face.area <= height * height * 1e-10 || !moves_any(weights[face.a], still) && !moves_any(weights[face.b], still) && !moves_any(weights[face.c], still) {
					continue
				}
				a := rig_skin_point(motions, src[face.a], weights[face.a])
				b := rig_skin_point(motions, src[face.b], weights[face.b])
				c := rig_skin_point(motions, src[face.c], weights[face.c])
				posed := rig_cross(b - a, c - a)
				transported := rig_surface_transported(face.normal, weights[face.a], weights[face.b], weights[face.c], transforms.rotations)
				edges := rig_distance_sq(a, b) + rig_distance_sq(b, c) + rig_distance_sq(c, a)
				bind_edges := face.ab * face.ab + face.bc * face.bc + face.ca * face.ca
				if !job.fine {
					n := rig_length(posed) * rig_length(transported)
					if n > 0 && rig_dot(posed, transported) / n < RIG_REVERSAL_LIMIT || rig_length(posed) < face.area * .025 || edges > bind_edges * 16 {
						job.bad[p][f] = true
					}
					continue
				}
				s := &sums[job.patches[p][face.face]]
				s.posed += posed
				s.transported += transported
				s.bind_area += face.area
				s.posed_area += rig_length(posed)
				s.bind_edges += bind_edges
				s.posed_edges += edges
			}
		}
		if !job.fine {
			return
		}
		for s, i in sums {
			if s.bind_area <= 0 {
				continue
			}
			n := rig_length(s.posed) * rig_length(s.transported)
			bad[i] = n > 0 && rig_dot(s.posed, s.transported) / n < RIG_REVERSAL_LIMIT || s.posed_area < s.bind_area * .025 || s.posed_edges > s.bind_edges * 16
		}
		for part, p in faces {
			for face, f in part {
				if bad[job.patches[p][face.face]] {
					job.bad[p][f] = true
				}
			}
		}
	})
	marked := make([][]bool, len(faces), context.temp_allocator)
	for part, p in faces {
		source := proxy.welded[p]
		marked[p] = make([]bool, len(proxy.welded_to[p]), context.temp_allocator)
		for face, f in part {
			if job.bad[p][f] {
				marked[p][source[face.a]] = true
				marked[p][source[face.b]] = true
				marked[p][source[face.c]] = true
			}
		}
	}
	return marked
}

@(private = "file")
moves_any :: #force_inline proc "contextless" (weights: []Rig_Influence, still: []bool) -> bool {
	for w in weights {
		if !still[w.bone] {
			return true
		}
	}
	return false
}

// The weights with each marked region, grown by rings, smoothed: a few
// Jacobi passes of each weight halfway to its neighbours' mean, the
// neighbours' influences taken in, the strongest kept.
@(private = "file")
smooth_regions :: proc(dense: ^Rig_Character, rig: ^Rig_Generated, proxy: ^Rig_Proxy, graphs: []Rig_Adjacency, marked: [][]bool, rings: int) -> Rig_Weights {
	maximum := rig.profile.maximum_influences
	out := make(Rig_Weights, len(rig.weights))
	for part, p in rig.weights {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		out[p] = part
		source := proxy.welded[p]
		count := len(proxy.welded_to[p])
		graph := graphs[p]
		region := make([]bool, count, context.temp_allocator)
		copy(region, marked[p])
		any := false
		for on in region {
			any ||= on
		}
		if !any {
			continue
		}
		for _ in 0 ..< rings {
			grown := make([]bool, count, context.temp_allocator)
			copy(grown, region)
			for on, v in region {
				if on {
					for n in rig_neighbors_of(graph, v) {
						grown[n] = true
					}
				}
			}
			region = grown
		}
		// The welded rows, and the region's vertices.
		first := make([]i32, count, context.temp_allocator)
		slice.fill(first, -1)
		for w, v in source {
			if first[w] < 0 {
				first[w] = i32(v)
			}
		}
		members := make([dynamic]i32, 0, 1024, context.temp_allocator)
		for on, v in region {
			if on && first[v] >= 0 {
				append(&members, i32(v))
			}
		}
		rows := make([]Rig_Influence, count * maximum, context.temp_allocator)
		counts := make([]u8, count, context.temp_allocator)
		for w in 0 ..< count {
			if first[w] >= 0 {
				row := part[first[w]]
				counts[w] = u8(len(row))
				copy(rows[w * maximum:], row)
			}
		}
		next := make([]Rig_Influence, count * maximum, context.temp_allocator)
		next_counts := make([]u8, count, context.temp_allocator)
		// A bevel can put two close vertices on opposite sides of a long
		// triangle. Give the short edge more say in the shared motion.
		positions := dense.meshes[p].vertices
		factors := make([]f32, len(graph.items), context.temp_allocator)
		for w in members {
			center := positions[first[w]]
			total: f32
			for o, j in rig_neighbors_of(graph, int(w)) {
				factor := 1 / max(rig_distance_sq(center, positions[first[o]]), 1e-8)
				factors[int(graph.offsets[w]) + j] = factor
				total += factor
			}
			for &factor in factors[graph.offsets[w]:graph.offsets[w + 1]] {
				factor *= .5 / total
			}
		}
		for _ in 0 ..< RIG_DENSE_SMOOTH_PASSES {
			for w in members {
				values: [64]Rig_Influence
				n := 0
				add :: proc(values: ^[64]Rig_Influence, n: ^int, x: Rig_Influence, amount: f32) {
					for &v in values[:n^] {
						if v.bone == x.bone {
							v.weight += x.weight * amount
							return
						}
					}
					if n^ < len(values) {
						values[n^] = {x.bone, x.weight * amount}
						n^ += 1
					}
				}
				for x in rows[int(w) * maximum:][:counts[w]] {
					add(&values, &n, x, .5)
				}
				neighbors := rig_neighbors_of(graph, int(w))
				for o, j in neighbors {
					share := factors[int(graph.offsets[w]) + j]
					for x in rows[int(o) * maximum:][:counts[o]] {
						add(&values, &n, x, share)
					}
				}
				next_counts[w] = u8(keep_strongest(next[int(w) * maximum:][:maximum], values[:n]))
			}
			for w in members {
				counts[w] = next_counts[w]
				copy(rows[int(w) * maximum:][:maximum], next[int(w) * maximum:][:maximum])
			}
		}
		total := 0
		for w in source {
			if region[w] {
				total += int(counts[w])
			}
		}
		block := make([]Rig_Influence, total)
		rows_out := make([][]Rig_Influence, len(part))
		copy(rows_out, part)
		at := 0
		for w, v in source {
			if !region[w] {
				continue
			}
			n := int(counts[w])
			rows_out[v] = block[at:at + n]
			copy(rows_out[v], rows[int(w) * maximum:][:n])
			at += n
		}
		out[p] = rows_out
	}
	return out
}

// Smoothing passes per round.
@(private = "file")
RIG_DENSE_SMOOTH_PASSES :: 4

// ---- transfer ------------------------------------------------------------------------------

@(private = "file")
Transfer_Job :: struct {
	proxy:     ^Rig_Proxy,
	rig:       ^Rig_Generated,
	part:      int,
	maximum:   int,
	// The dense mesh welded: positions and normals per welded vertex.
	positions: [][3]f32,
	normals:   [][3]f32,
	// The proxy mesh: triangles touching each vertex, face normals.
	touching:  Rig_Touching,
	faces:     [][3]f32,
	grid:      ^Point_Grid,
	// Welded rows, maximum per vertex.
	rows:      []Rig_Influence,
	counts:    []u8,
}

@(private = "file")
TRANSFER_CHUNK :: 2048

@(private = "file")
proxy_transfer :: proc(proxy: ^Rig_Proxy, rig: ^Rig_Generated) -> Rig_Weights {
	dense := proxy.dense
	maximum := rig.profile.maximum_influences
	weights := make(Rig_Weights, len(dense.meshes))
	for mesh, p in dense.meshes {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		source := proxy.welded[p]
		welded_to := proxy.welded_to[p]
		count := len(welded_to)
		job := Transfer_Job {
			proxy     = proxy,
			rig       = rig,
			part      = p,
			maximum   = maximum,
			positions = make([][3]f32, count, context.temp_allocator),
			normals   = make([][3]f32, count, context.temp_allocator),
			rows      = make([]Rig_Influence, count * maximum, context.temp_allocator),
			counts    = make([]u8, count, context.temp_allocator),
		}
		for v, i in source {
			job.positions[v] = mesh.vertices[i]
		}
		for t := 0; t + 2 < len(mesh.triangles); t += 3 {
			a, b, c := source[mesh.triangles[t]], source[mesh.triangles[t + 1]], source[mesh.triangles[t + 2]]
			n := rig_cross(job.positions[b] - job.positions[a], job.positions[c] - job.positions[a])
			job.normals[a] += n
			job.normals[b] += n
			job.normals[c] += n
		}
		// The proxy mesh this one carries from; a mesh the proxy left empty
		// takes the nearest proxy vertex of any mesh.
		proxy_mesh := proxy.character.meshes[p]
		job.touching = touching_of(proxy_mesh, context.temp_allocator)
		job.faces = make([][3]f32, len(proxy_mesh.triangles) / 3, context.temp_allocator)
		for t := 0; t + 2 < len(proxy_mesh.triangles); t += 3 {
			a, b, c := proxy_mesh.vertices[proxy_mesh.triangles[t]], proxy_mesh.vertices[proxy_mesh.triangles[t + 1]], proxy_mesh.vertices[proxy_mesh.triangles[t + 2]]
			job.faces[t / 3] = rig_normalize(rig_cross(b - a, c - a))
		}
		unmapped := false
		for m in welded_to {
			unmapped ||= m < 0
		}
		if unmapped {
			job.grid = point_grid_make(proxy.character, len(proxy_mesh.vertices) > 0 ? p : -1, context.temp_allocator)
		}
		rig_parallel_for((count + TRANSFER_CHUNK - 1) / TRANSFER_CHUNK, rig_work_workers(count), &job, proc(data: rawptr, worker, item: int) {
			job := (^Transfer_Job)(data)
			for w in item * TRANSFER_CHUNK ..< min((item + 1) * TRANSFER_CHUNK, len(job.positions)) {
				transfer_vertex(job, w)
			}
		})
		smooth_rows(&job, mesh, source)
		// Every vertex its own row, the copies of a welded one alike.
		total := 0
		for v in source {
			total += int(job.counts[v])
		}
		block := make([]Rig_Influence, total)
		rows := make([][]Rig_Influence, len(source))
		at := 0
		for v, i in source {
			n := int(job.counts[v])
			rows[i] = block[at:at + n]
			copy(rows[i], job.rows[int(v) * maximum:][:n])
			at += n
		}
		weights[p] = rows
	}
	return weights
}

@(private = "file")
touching_of :: proc(mesh: Rig_Mesh_Part, allocator: runtime.Allocator) -> Rig_Touching {
	start := make([]i32, len(mesh.vertices) + 1, allocator)
	for v in mesh.triangles {
		start[v + 1] += 1
	}
	for v in 0 ..< len(mesh.vertices) {
		start[v + 1] += start[v]
	}
	faces := make([]i32, len(mesh.triangles), allocator)
	fill := make([]i32, len(mesh.vertices), context.temp_allocator)
	for v, k in mesh.triangles {
		faces[start[v] + fill[v]] = i32(k / 3)
		fill[v] += 1
	}
	return {start, faces}
}

// Ericson's closest point on a triangle, with its barycentric coordinates.
@(private = "file")
closest_on_triangle :: proc "contextless" (p, a, b, c: [3]f32) -> (q: [3]f32, bary: [3]f32) {
	ab, ac, ap := b - a, c - a, p - a
	d1, d2 := rig_dot(ab, ap), rig_dot(ac, ap)
	if d1 <= 0 && d2 <= 0 {
		return a, {1, 0, 0}
	}
	bp := p - b
	d3, d4 := rig_dot(ab, bp), rig_dot(ac, bp)
	if d3 >= 0 && d4 <= d3 {
		return b, {0, 1, 0}
	}
	vc := d1 * d4 - d3 * d2
	if vc <= 0 && d1 >= 0 && d3 <= 0 {
		v := d1 / (d1 - d3)
		return a + ab * v, {1 - v, v, 0}
	}
	cp := p - c
	d5, d6 := rig_dot(ab, cp), rig_dot(ac, cp)
	if d6 >= 0 && d5 <= d6 {
		return c, {0, 0, 1}
	}
	vb := d5 * d2 - d1 * d6
	if vb <= 0 && d2 >= 0 && d6 <= 0 {
		w := d2 / (d2 - d6)
		return a + ac * w, {1 - w, 0, w}
	}
	va := d3 * d6 - d5 * d4
	if va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0 {
		w := (d4 - d3) / ((d4 - d3) + (d5 - d6))
		return b + (c - b) * w, {0, 1 - w, w}
	}
	denominator := 1 / (va + vb + vc)
	v, w := vb * denominator, vc * denominator
	return a + ab * v + ac * w, {1 - v - w, v, w}
}

// One welded dense vertex's row: the closest point on the triangles around
// its proxy vertex and their neighbours' (facing ones preferred), its
// corners' rows blended there.
@(private = "file")
transfer_vertex :: proc(job: ^Transfer_Job, w: int) {
	proxy_mesh := job.proxy.character.meshes[job.part]
	proxy_rows := job.rig.weights[job.part]
	point := job.positions[w]
	normal := job.normals[w]
	start := job.proxy.welded_to[job.part][w]
	row := job.rows[w * job.maximum:][:job.maximum]
	if start < 0 {
		part, nearest := point_grid_nearest(job.grid, point)
		job.counts[w] = u8(blend_rows(row, {job.rig.weights[part][nearest], nil, nil}, {1, 0, 0}))
		return
	}
	// A collapse's survivor may have slid along a boundary or a flat
	// stretch: walk the proxy downhill to the vertex nearest the point.
	at := start
	near := rig_distance_sq(point, proxy_mesh.vertices[at])
	for _ in 0 ..< 256 {
		next := at
		for face in rig_touching_of(job.touching, int(at)) {
			for corner in proxy_mesh.triangles[face * 3:][:3] {
				if d := rig_distance_sq(point, proxy_mesh.vertices[corner]); d < near {
					near, next = d, corner
				}
			}
		}
		if next == at {
			break
		}
		at = next
	}
	best := math.INF_F32
	best_face: i32 = -1
	best_bary: [3]f32
	for face in rig_touching_of(job.touching, int(at)) {
		for corner in 0 ..< 3 {
			around := proxy_mesh.triangles[face * 3 + i32(corner)]
			for t in rig_touching_of(job.touching, int(around)) {
				a, b, c := proxy_mesh.vertices[proxy_mesh.triangles[t * 3]], proxy_mesh.vertices[proxy_mesh.triangles[t * 3 + 1]], proxy_mesh.vertices[proxy_mesh.triangles[t * 3 + 2]]
				q, bary := closest_on_triangle(point, a, b, c)
				if !rig_finite(q) {
					continue
				}
				d := rig_distance_sq(point, q)
				if rig_dot(normal, job.faces[t]) < 0 {
					d *= 4
				}
				if d < best {
					best, best_face, best_bary = d, t, bary
				}
			}
		}
	}
	if best_face < 0 {
		job.counts[w] = u8(blend_rows(row, {proxy_rows[at], nil, nil}, {1, 0, 0}))
		return
	}
	corners := proxy_mesh.triangles[best_face * 3:][:3]
	job.counts[w] = u8(blend_rows(row, {proxy_rows[corners[0]], proxy_rows[corners[1]], proxy_rows[corners[2]]}, best_bary))
}

// Rows blended by amounts into out: the strongest len(out) influences,
// normalized, strongest first; returns how many.
@(private = "file")
blend_rows :: proc "contextless" (out: []Rig_Influence, rows: [3][]Rig_Influence, amounts: [3]f32) -> int {
	CAPACITY :: 48
	sum: [CAPACITY]Rig_Influence
	n := 0
	for row, r in rows {
		if amounts[r] <= 0 {
			continue
		}
		next: for x in row {
			for &s in sum[:n] {
				if s.bone == x.bone {
					s.weight += x.weight * amounts[r]
					continue next
				}
			}
			if n < CAPACITY {
				sum[n] = {x.bone, x.weight * amounts[r]}
				n += 1
			}
		}
	}
	return keep_strongest(out, sum[:n])
}

// The strongest len(out) positive influences of values into out, normalized,
// strongest first (ties by bone); returns how many.
@(private = "file")
keep_strongest :: proc "contextless" (out: []Rig_Influence, values: []Rig_Influence) -> int {
	// Insertion sort: a handful of values.
	for i in 1 ..< len(values) {
		x := values[i]
		j := i
		for j > 0 && (values[j - 1].weight < x.weight || values[j - 1].weight == x.weight && values[j - 1].bone > x.bone) {
			values[j] = values[j - 1]
			j -= 1
		}
		values[j] = x
	}
	n := 0
	total: f32 = 0
	for x in values {
		if n == len(out) || x.weight <= 1e-6 {
			break
		}
		out[n] = x
		total += x.weight
		n += 1
	}
	for &x in out[:n] {
		x.weight /= total
	}
	return n
}

// One Laplacian pass over the dense mesh's welded graph: each weight halfway
// to its neighbours' mean of that bone, within the vertex's own influences.
@(private = "file")
smooth_rows :: proc(job: ^Transfer_Job, mesh: Rig_Mesh_Part, source: []i32) {
	count := len(job.positions)
	Smooth :: struct {
		job:    ^Transfer_Job,
		graph:  Rig_Adjacency,
		rows:   []Rig_Influence,
		counts: []u8,
	}
	s := Smooth{job, welded_graph(mesh, source, count, context.temp_allocator), make([]Rig_Influence, len(job.rows), context.temp_allocator), make([]u8, count, context.temp_allocator)}
	rig_parallel_for((count + TRANSFER_CHUNK - 1) / TRANSFER_CHUNK, rig_work_workers(count), &s, proc(data: rawptr, worker, item: int) {
		s := (^Smooth)(data)
		job := s.job
		k := job.maximum
		for w in item * TRANSFER_CHUNK ..< min((item + 1) * TRANSFER_CHUNK, len(job.positions)) {
			own := job.rows[w * k:][:job.counts[w]]
			neighbors := rig_neighbors_of(s.graph, w)
			values: [32]Rig_Influence
			n := min(len(own), len(values))
			for x, i in own[:n] {
				values[i] = x
			}
			if len(neighbors) > 0 {
				share := .5 / f32(len(neighbors))
				for &x in values[:n] {
					x.weight *= .5
				}
				for other in neighbors {
					for y in job.rows[int(other) * k:][:job.counts[other]] {
						for &x in values[:n] {
							if x.bone == y.bone {
								x.weight += y.weight * share
								break
							}
						}
					}
				}
			}
			s.counts[w] = u8(keep_strongest(s.rows[w * k:][:k], values[:n]))
		}
	})
	copy(job.rows, s.rows)
	copy(job.counts, s.counts)
}

// ---- nearest proxy vertex --------------------------------------------------------------------

// The proxy's vertices bucketed in a uniform grid, for the dense vertices of
// parts the proxy left out.
@(private = "file")
Point_Grid :: struct {
	cell:   f32,
	lo:     [3]f32,
	cells:  map[[3]i32][2]i32,
	// (part, vertex) sorted by cell.
	order:  [][2]i32,
	points: [][3]f32,
}

@(private = "file")
point_grid_make :: proc(c: ^Rig_Character, only: int, allocator: runtime.Allocator) -> ^Point_Grid {
	g := new(Point_Grid, allocator)
	items := make([dynamic][2]i32, 0, 1024, allocator)
	for m, p in c.meshes {
		if only >= 0 && p != only {
			continue
		}
		for _, v in m.vertices {
			append(&items, [2]i32{i32(p), i32(v)})
		}
	}
	g.order = items[:]
	g.points = make([][3]f32, len(items), allocator)
	lo, hi := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}, [3]f32{math.NEG_INF_F32, math.NEG_INF_F32, math.NEG_INF_F32}
	for it, i in items {
		g.points[i] = c.meshes[it[0]].vertices[it[1]]
		lo = rig_vmin(lo, g.points[i])
		hi = rig_vmax(hi, g.points[i])
	}
	g.lo = lo
	extent := hi - lo
	g.cell = max(max(extent.x, extent.y, extent.z) / 48, 1e-6)
	key :: proc(g: ^Point_Grid, p: [3]f32) -> [3]i32 {
		return {i32((p.x - g.lo.x) / g.cell), i32((p.y - g.lo.y) / g.cell), i32((p.z - g.lo.z) / g.cell)}
	}
	keys := make([][3]i32, len(items), context.temp_allocator)
	index := make([]i32, len(items), context.temp_allocator)
	for p, i in g.points {
		keys[i] = key(g, p)
		index[i] = i32(i)
	}
	context.user_ptr = &keys
	slice.sort_by(index, proc(a, b: i32) -> bool {
		k := (^[][3]i32)(context.user_ptr)^
		ka, kb := k[a], k[b]
		return ka.x != kb.x ? ka.x < kb.x : ka.y != kb.y ? ka.y < kb.y : ka.z != kb.z ? ka.z < kb.z : a < b
	})
	order := make([][2]i32, len(items), allocator)
	points := make([][3]f32, len(items), allocator)
	for i, k in index {
		order[k] = g.order[i]
		points[k] = g.points[i]
	}
	g.order, g.points = order, points
	g.cells = make(map[[3]i32][2]i32, len(items) / 4 + 16, allocator)
	for k := 0; k < len(index); {
		first := k
		cell := keys[index[k]]
		for k < len(index) && keys[index[k]] == cell {
			k += 1
		}
		g.cells[cell] = {i32(first), i32(k)}
	}
	return g
}

@(private = "file")
point_grid_nearest :: proc(g: ^Point_Grid, p: [3]f32) -> (part, vertex: int) {
	center := [3]i32{i32(math.floor((p.x - g.lo.x) / g.cell)), i32(math.floor((p.y - g.lo.y) / g.cell)), i32(math.floor((p.z - g.lo.z) / g.cell))}
	best := math.INF_F32
	found := -1
	for ring: i32 = 0; ring < 64; ring += 1 {
		for x in -ring ..= ring {
			for y in -ring ..= ring {
				for z in -ring ..= ring {
					if max(abs(x), abs(y), abs(z)) != ring {
						continue
					}
					cell, ok := g.cells[center + {x, y, z}]
					if !ok {
						continue
					}
					for k in cell[0] ..< cell[1] {
						if d := rig_distance_sq(p, g.points[k]); d < best {
							best, found = d, int(k)
						}
					}
				}
			}
		}
		// Anything in a farther ring is at least ring cells away.
		if found >= 0 && math.sqrt(best) <= f32(ring) * g.cell {
			break
		}
	}
	if found < 0 {
		return 0, 0
	}
	return int(g.order[found][0]), int(g.order[found][1])
}
