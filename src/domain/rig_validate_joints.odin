// Every deforming joint probed in both directions on each axis
// (Validation/JointCoverage.cs), a limb's blend with its parent regularized
// by the measured joint thickness (JointWeightRepair.cs), and split surface
// seams closed with equal weights (SurfaceSeams.cs, SeamWeightRepair.cs).
package domain

import "base:runtime"
import "core:fmt"
import "core:slice"

// ---- joint coverage --------------------------------------------------------------------

@(private = "file")
Coverage_Job :: struct {
	character: ^Rig_Character,
	rig:       ^Rig_Generated,
	joints:    []int,
	faces:     [][]Rig_Bind_Triangle,
	height:    f32,
	buffers:   [][][][3]f32,
	result:    []Rig_Joint_Check,
}

// JointCoverage.Measure: six probes per poseable joint, ±30° about X, Y and
// Z, each measured on the faces that joint's skin reaches. Only those faces'
// vertices are skinned; the rest of a buffer keeps the bind pose.
rig_joint_coverage_measure :: proc(character: ^Rig_Character, rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry, allocator := context.allocator) -> []Rig_Joint_Check {
	// The per-worker pose buffers are scratch.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	joints := make([dynamic]int, 0, len(rig.bones), context.temp_allocator)
	for _, j in rig.bones {
		if rig_geometry_can_pose(rig, j) {
			append(&joints, j)
		}
	}
	result := make([]Rig_Joint_Check, len(joints) * 6, allocator)
	total := 0
	for m in character.meshes {
		total += len(m.vertices)
	}
	workers := max(1, min(rig_work_workers(total), len(joints)))
	job := Coverage_Job {
		character = character,
		rig       = rig,
		joints    = joints[:],
		faces     = rig_validation_faces(geometry),
		height    = geometry.height,
		buffers   = make([][][][3]f32, workers, context.temp_allocator),
		result    = result,
	}
	for w in 0 ..< workers {
		job.buffers[w] = make([][][3]f32, len(character.meshes), context.temp_allocator)
		for m, p in character.meshes {
			job.buffers[w][p] = make([][3]f32, len(m.vertices), context.temp_allocator)
			copy(job.buffers[w][p], m.vertices)
		}
	}
	if rig_validator_fine(character, geometry.height) {
		cache_patches(character, geometry.cache)
	}
	rig_parallel_for(len(joints), workers, &job, proc(raw: rawptr, worker, index: int) {
		job := (^Coverage_Job)(raw)
		arena: runtime.Arena
		context.allocator = runtime.arena_allocator(&arena)
		context.temp_allocator = context.allocator
		defer runtime.arena_destroy(&arena)
		rig := job.rig
		joint := job.joints[index]
		moving := make([]bool, len(rig.bones))
		moving[joint] = true
		for b in joint + 1 ..< len(moving) {
			moving[b] = rig.bones[b].parent >= 0 && moving[rig.bones[b].parent]
		}
		faces := make([][]Rig_Bind_Triangle, len(job.faces))
		vertices := make([][]i32, len(job.faces))
		for part, p in job.faces {
			weights := rig.weights[p]
			touched := make([]bool, len(weights))
			for row, v in weights {
				for w in row {
					if moving[w.bone] {
						touched[v] = true
						break
					}
				}
			}
			kept := make([dynamic]Rig_Bind_Triangle, 0, 64)
			used := make([]bool, len(weights))
			for f in part {
				if touched[f.a] || touched[f.b] || touched[f.c] {
					append(&kept, f)
					used[f.a], used[f.b], used[f.c] = true, true, true
				}
			}
			faces[p] = kept[:]
			list := make([dynamic]i32, 0, 64)
			for on, v in used {
				if on {
					append(&list, i32(v))
				}
			}
			vertices[p] = list[:]
		}
		buffer := job.buffers[worker]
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
				for list, p in vertices {
					src := job.character.meshes[p].vertices
					w := rig.weights[p]
					for v in list {
						buffer[p][v] = rig_skin_point(motions, src[v], w[v])
					}
				}
				r := rig_validator_measure_deformed(job.character, rig, pose.name, faces, buffer, transforms.rotations, job.height)
				r.role = pose.role
				job.result[probe] = {pose, r}
				probe += 1
				// Back to the bind pose for the next probe and joint.
				for list, p in vertices {
					src := job.character.meshes[p].vertices
					for v in list {
						buffer[p][v] = src[v]
					}
				}
			}
		}
	})
	return result
}

// JointCoverage.Bad. Off the library's exact path a probe that only folds
// or crushes a little passes: a dense surface folds a patch or two in
// creases nobody sees, which the library fails as it would a broken joint.
rig_joint_coverage_bad :: proc(r: Rig_Stress_Result) -> bool {
	if r.non_finite_vertices > 0 || r.non_finite_measurements > 0 || r.maximum_stretch > 4 {
		return true
	}
	folds := r.reversed_triangles > 0 || r.minimum_area_ratio < .025
	if !folds || rig_exact_active {
		return folds
	}
	return r.folded_area_fraction >= RIG_PROBE_FOLDED_SHARE || r.largest_fold > RIG_PROBE_FOLD_FACES
}

// Off the exact path a joint probe fails once this share of the surface it
// moves folds or crushes,
RIG_PROBE_FOLDED_SHARE :: f32(.001)
// or once a single fold is larger than this many median faces (of the
// proxy, for a character rigged through one).
RIG_PROBE_FOLD_FACES :: f32(2)

@(private = "file")
coverage_score :: proc(checks: []Rig_Joint_Check) -> (sum: f64) {
	for c in checks {
		r := c.result
		sum += f64(r.reversed_triangles) + 1000000 * f64(r.non_finite_vertices + r.non_finite_measurements) + 100 * max(0, f64(r.maximum_stretch) / 4 - 1) + 100 * max(0, 1 - f64(r.minimum_area_ratio) / .025)
	}
	return
}

@(private)
rig_copy_weights :: proc(w: Rig_Weights, allocator := context.allocator) -> Rig_Weights {
	out := make(Rig_Weights, len(w), allocator)
	for part, p in w {
		out[p] = make([][]Rig_Influence, len(part), allocator)
		copy(out[p], part)
	}
	return out
}

// JointCoverage.Improve: fit the failing probes, then rerun repair with the
// failing probes added as constraints, up to four passes, while the probe
// score falls and the standard poses do not fold more.
rig_joint_coverage_improve :: proc(character: ^Rig_Character, rig_in: ^Rig_Generated, validation: ^Rig_Validation_Geometry = nil) -> ^Rig_Generated {
	if rig_cancelled() {
		return rig_in
	}
	rig := rig_in
	if !rig_report_passed(rig.report) {
		return rig
	}
	geometry := validation != nil ? validation : rig_validation_geometry_make(character)
	checks := rig_joint_coverage_measure(character, rig, geometry)
	any_bad :: proc(checks: []Rig_Joint_Check) -> bool {
		for c in checks {
			if rig_joint_coverage_bad(c.result) {
				return true
			}
		}
		return false
	}
	if any_bad(checks) {
		repaired := rig_pose_weight_repair_improve(character, rig, geometry, checks)
		if repaired != rig {
			rig = repaired
			checks = rig_joint_coverage_measure(character, rig, geometry)
		}
	}
	trunk := rig_trunk_region_make(character, rig)
	heat := Lazy_Weights{character = character, rig = rig, trunk = trunk, normal = true}
	plain_heat := Lazy_Weights{character = character, rig = rig}
	constraints := make([dynamic]Rig_Stress_Pose, 0, 32)
	constraint_names := make(map[string]bool, 32)
	for pass := 0; pass < 4 && any_bad(checks) && !rig_cancelled(); pass += 1 {
		failed := make([dynamic]Rig_Joint_Check, 0, len(checks), context.temp_allocator)
		for c in checks {
			if rig_joint_coverage_bad(c.result) {
				append(&failed, c)
			}
		}
		slice.stable_sort_by(failed[:], proc(a, b: Rig_Joint_Check) -> bool {return a.result.reversed_triangles > b.result.reversed_triangles})
		failed_poses := make([dynamic]Rig_Stress_Pose, 0, 24)
		for c in failed[:min(24, len(failed))] {
			append(&failed_poses, c.pose)
			// Keep failures found earlier after they are repaired: a spine
			// correction can otherwise undo the chest's.
			if !(c.pose.name in constraint_names) {
				constraint_names[c.pose.name] = true
				append(&constraints, c.pose)
			}
		}
		scope_poses := make([dynamic]Rig_Stress_Pose, 0, len(rig_deformation_poses()) + len(constraints))
		append(&scope_poses, ..rig_deformation_poses())
		append(&scope_poses, ..constraints[:])
		scope := rig_validation_geometry_make(character, scope_poses[:], trunk, geometry.allowed, geometry.allowed_data)
		candidate := new(Rig_Generated)
		candidate^ = {profile = rig.profile, bones = rig.bones, anatomy = rig.anatomy, weights = rig_copy_weights(rig.weights)}
		candidate.report = rig_validator_validate_and_repair(character, candidate, scope)
		candidate = rig_joint_weight_repair_improve(character, candidate, scope)
		folds := false
		for p in candidate.report.stress_tests {
			folds ||= p.reversed_triangles > 0
		}
		if folds {
			refine_sources(character, candidate, scope, failed_poses[:], {&heat, &plain_heat})
		}
		if !rig_report_passed(candidate.report) || rig_trunk_region_has_bleeding(trunk, character, candidate) {
			break
		}
		standard := rig_validator_validate(character, candidate)
		worse := !rig_report_passed(standard)
		for t, i in standard.stress_tests {
			if i >= len(rig.report.stress_tests) {
				break
			}
			o := rig.report.stress_tests[i]
			worse ||= t.reversed_triangles > o.reversed_triangles || t.reversed_area_fraction > o.reversed_area_fraction + 1e-7
		}
		if worse {
			break
		}
		next := rig_joint_coverage_measure(character, candidate, geometry)
		discovered := false
		for c in next {
			if rig_joint_coverage_bad(c.result) && !(c.pose.name in constraint_names) {
				constraint_names[c.pose.name] = true
				append(&constraints, c.pose)
				discovered = true
			}
		}
		if coverage_score(next) >= coverage_score(checks) {
			if discovered {
				continue
			}
			break
		}
		standard.repairs = rig.report.repairs + candidate.report.repairs
		standard.repair_passes = rig.report.repair_passes + candidate.report.repair_passes + 1
		candidate.report = standard
		rig = candidate
		checks = next
	}
	for c in checks {
		append(&rig.report.joint_stress_tests, c.result)
	}
	remaining := 0
	roles := make([dynamic]string, 0, 8, context.temp_allocator)
	for c in checks {
		if !rig_joint_coverage_bad(c.result) {
			continue
		}
		remaining += 1
		found := false
		for r in roles {
			found ||= r == c.pose.role
		}
		if !found {
			append(&roles, c.pose.role)
		}
	}
	if remaining > 0 {
		list := join_strings(roles[:], ", ")
		add_issue(&rig.report, "joint-deformation", fmt.aprintf("%d joint motions still have unsafe deformation: %s.", remaining, list), true, roles[0])
	}
	return rig
}

@(private)
join_strings :: proc(values: []string, separator: string, allocator := context.allocator) -> string {
	n := 0
	for v, i in values {
		n += len(v) + (i > 0 ? len(separator) : 0)
	}
	out := make([]byte, n, allocator)
	at := 0
	for v, i in values {
		if i > 0 {
			at += copy(out[at:], separator)
		}
		at += copy(out[at:], v)
	}
	return string(out)
}

// A heat-diffusion weight field solved on first use (the library's Lazy);
// failed when the solve gave up.
Lazy_Weights :: struct {
	character: ^Rig_Character,
	rig:       ^Rig_Generated,
	trunk:     ^Rig_Trunk_Region,
	normal:    bool,
	done:      bool,
	failed:    bool,
	value:     Rig_Weights,
}

lazy_weights_get :: proc(l: ^Lazy_Weights) -> (Rig_Weights, bool) {
	if !l.done {
		l.done = true
		ok: bool
		if l.normal {
			l.value, ok = rig_heat_skinning_normal_candidate(l.character, l.rig, l.trunk)
		} else {
			l.value, ok = rig_heat_skinning_solve(l.character, l.rig)
		}
		l.failed = !ok
	}
	return l.value, !l.failed
}

// JointCoverage.RefineSources: blend the failing joints' chains toward each
// heat field, at full, half and a quarter strength, until no pose folds.
@(private = "file")
refine_sources :: proc(character: ^Rig_Character, rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry, failed: []Rig_Stress_Pose, fields: []^Lazy_Weights) {
	moving := make([]bool, len(rig.bones), context.temp_allocator)
	for b, i in rig.bones {
		root := false
		for p in failed {
			root ||= p.role == b.role
		}
		moving[i] = root || b.parent >= 0 && moving[b.parent]
	}
	mixed := make([dynamic]Rig_Influence, 0, 16, context.temp_allocator)
	for field in fields {
		source, ok := lazy_weights_get(field)
		if !ok {
			continue
		}
		for amount in ([3]f32{1, .5, .25}) {
			proposed := rig_copy_weights(rig.weights)
			for part, p in proposed {
				for &row, v in part {
					// Two LINQ sums, each accumulated in double.
					current, refined: f64
					for w in rig.weights[p][v] {
						if moving[w.bone] {
							current += f64(w.weight)
						}
					}
					for w in source[p][v] {
						if moving[w.bone] {
							refined += f64(w.weight)
						}
					}
					support := min(1, f32(current) + f32(refined)) * amount
					if support < .001 {
						continue
					}
					clear(&mixed)
					for w in rig.weights[p][v] {
						append(&mixed, Rig_Influence{w.bone, w.weight * (1 - support)})
					}
					for w in source[p][v] {
						append(&mixed, Rig_Influence{w.bone, w.weight * support})
					}
					weights := rig_skinning_cleanup(mixed[:], len(rig.bones), rig.profile.maximum_influences)
					if !rig_validation_allows(geometry, p, v, character.meshes[p].vertices[v], weights) {
						continue
					}
					row = weights
				}
			}
			rig.report = rig_surface_repair_try_weights(character, rig, rig.report, proposed, geometry)
			rig.report = rig_surface_repair_improve(character, rig, rig.report, geometry)
			clean := true
			for p in rig.report.stress_tests {
				clean &&= p.reversed_triangles == 0
			}
			if clean {
				return
			}
		}
	}
}

// ---- joint weight repair --------------------------------------------------------------

@(private = "file")
joint_blend :: proc(source: []Rig_Influence, maximum, bone_count: int, moving: []bool, parent: int, total, axial, amount: f32, allocator: runtime.Allocator) -> []Rig_Influence {
	if total < .0001 {
		return source
	}
	t := rig_clamp(.5 + axial, 0, 1)
	envelope := t * t * (3 - 2 * t)
	if amount < 0 {
		if total > .9999 {
			return source
		}
		target := total + (-amount) * total * (1 - total) * (1 - envelope)
		scaled := make([]Rig_Influence, len(source), context.temp_allocator)
		for w, i in source {
			scaled[i] = {w.bone, w.weight * (moving[w.bone] ? target / total : (1 - target) / (1 - total))}
		}
		return rig_skinning_cleanup(scaled, bone_count, maximum, allocator)
	}
	retained := 1 - amount + envelope * amount
	blended := make([]Rig_Influence, len(source) + 1, context.temp_allocator)
	for w, i in source {
		blended[i] = {w.bone, w.weight * (moving[w.bone] ? retained : 1)}
	}
	blended[len(source)] = {i32(parent), total * (1 - retained)}
	return rig_skinning_cleanup(blended, bone_count, maximum, allocator)
}

@(private = "file")
Joint_Trial :: struct {
	width, blend: f32,
	stress:       Rig_Stress_Result,
}

// JointWeightRepair.Improve: for each folding limb pose, ramp the limb's
// weight into its parent's over a width of the measured joint radius; the
// three best trials are cleaned up and repaired, the first better one kept.
rig_joint_weight_repair_improve :: proc(character: ^Rig_Character, rig_in: ^Rig_Generated, validation: ^Rig_Validation_Geometry = nil) -> ^Rig_Generated {
	if rig_cancelled() {
		return rig_in
	}
	rig := rig_in
	geometry := validation != nil ? validation : rig_validation_geometry_make(character)
	roles := rig_roles(rig)
	specifications := make([dynamic]Rig_Stress_Pose, 0, len(geometry.poses), context.temp_allocator)
	for p in geometry.poses {
		if rig_deformation_is_applicable(p, roles) {
			append(&specifications, p)
		}
	}
	expected := rig_expected_poses(geometry.poses, roles)
	if !rig_weight_repair_has_complete_evidence(rig.report, expected) {
		return rig
	}
	folded := false
	for p in rig.report.stress_tests {
		folded ||= p.reversed_triangles > 0
	}
	if !folded {
		return rig
	}
	faces := rig_validation_faces(geometry)
	buffer := make_pose_buffers(character, context.temp_allocator)
	height := rig_character_anatomical_height(character)
	standard := len(geometry.poses) == len(rig_deformation_poses())
	for _ in 0 ..< 4 {
		before := 0
		for p in rig.report.stress_tests {
			before += p.reversed_triangles
		}
		scheduled := make([dynamic]Rig_Stress_Result, 0, len(rig.report.stress_tests), context.temp_allocator)
		for p in rig.report.stress_tests {
			if p.reversed_triangles > 0 {
				append(&scheduled, p)
			}
		}
		slice.stable_sort_by(scheduled[:], proc(a, b: Rig_Stress_Result) -> bool {
			ua := a.maximum_stretch > 4 || a.minimum_area_ratio < .025
			ub := b.maximum_stretch > 4 || b.minimum_area_ratio < .025
			if ua != ub {
				return ua
			}
			return a.reversed_area_fraction > b.reversed_area_fraction
		})
		for item in scheduled {
			stress: Rig_Stress_Result
			for p in rig.report.stress_tests {
				if p.pose == item.pose {
					stress = p
				}
			}
			if stress.reversed_triangles == 0 {
				continue
			}
			specification: Rig_Stress_Pose
			for s in specifications {
				if s.name == stress.pose {
					specification = s
				}
			}
			role := specification.role
			if standard && !(has_prefix(role, "UpperArm.") || has_prefix(role, "LowerArm.") || has_prefix(role, "UpperLeg.") || has_prefix(role, "LowerLeg.")) {
				continue
			}
			joint := rig_bone_of_role(rig, role)
			bone := rig.bones[joint]
			child := -1
			for b, i in rig.bones {
				if b.parent == joint && b.deform {
					child = i
					break
				}
			}
			if child < 0 || bone.parent < 0 || !rig.bones[bone.parent].deform || rig_distance_sq(rig.bones[child].position, bone.position) < 1e-8 {
				continue
			}
			axis := rig_normalize(rig.bones[child].position - bone.position)
			moving := make([]bool, len(rig.bones), context.temp_allocator)
			moving[joint] = true
			for i in joint + 1 ..< len(moving) {
				moving[i] = rig.bones[i].parent >= 0 && moving[rig.bones[i].parent]
			}
			sum: f32
			count := 0
			for mesh in character.meshes {
				for p in mesh.vertices {
					delta := p - bone.position
					along := rig_dot(delta, axis)
					radial := rig_length(delta - axis * along)
					if abs(along) < height * .006 && radial < height * .07 {
						sum += radial
						count += 1
					}
				}
			}
			radius := rig_clamp(count > 0 ? sum / f32(count) : height * .025, height * .01, height * .065)
			totals := make([][]f32, len(character.meshes), context.temp_allocator)
			axial := make([][]f32, len(character.meshes), context.temp_allocator)
			for mesh, part in character.meshes {
				totals[part] = make([]f32, len(mesh.vertices), context.temp_allocator)
				axial[part] = make([]f32, len(mesh.vertices), context.temp_allocator)
				for point, v in mesh.vertices {
					t: f64
					for w in rig.weights[part][v] {
						if moving[w.bone] {
							t += f64(w.weight)
						}
					}
					totals[part][v] = f32(t)
					axial[part][v] = rig_dot(point - bone.position, axis)
				}
			}
			Params :: struct {
				rig:      ^Rig_Generated,
				character: ^Rig_Character,
				moving:   []bool,
				parent:   int,
				totals:   [][]f32,
				axial:    [][]f32,
				radius:   f32,
			}
			params := Params{rig, character, moving, bone.parent, totals, axial, radius}
			materialize :: proc(p: ^Params, width, blend: f32, allocator: runtime.Allocator) -> Rig_Weights {
				out := make(Rig_Weights, len(p.character.meshes), allocator)
				for mesh, part in p.character.meshes {
					out[part] = make([][]Rig_Influence, len(mesh.vertices), allocator)
					for v in 0 ..< len(mesh.vertices) {
						if v & 4095 == 0 && rig_cancelled() {
							return out
						}
						out[part][v] = joint_blend(p.rig.weights[part][v], p.rig.profile.maximum_influences, len(p.rig.bones), p.moving, p.parent, p.totals[part][v], p.axial[part][v] / (2 * width * p.radius), blend, allocator)
					}
				}
				return out
			}
			blends := stress.reversed_triangles < 16 ? []f32{-.025, -.05, -.1, -.2, -.35, .025, .05, .1, .2, .35} : []f32{.5, 1}
			trials := make([dynamic]Joint_Trial, 0, 4, context.temp_allocator)
			widths: for width in ([4]f32{2, 3, 4, 6}) {
				// Widen only while the narrower ramp still leaves folds.
				for t in trials {
					if t.stress.reversed_triangles == 0 {
						break widths
					}
				}
				for blend in blends {
					if rig_cancelled() {
						break widths
					}
					arena: runtime.Arena
					trial_allocator := runtime.arena_allocator(&arena)
					candidate := Rig_Generated {
						profile = rig.profile,
						bones   = rig.bones,
						anatomy = rig.anatomy,
						weights = materialize(&params, width, blend, trial_allocator),
					}
					result := rig_validator_measure_pose(character, &candidate, specification, faces, buffer, height)
					runtime.arena_destroy(&arena)
					if result.reversed_triangles >= stress.reversed_triangles || result.reversed_area_fraction > stress.reversed_area_fraction {
						continue
					}
					append(&trials, Joint_Trial{width, blend, result})
					if len(trials) > 3 {
						slice.stable_sort_by(trials[:], trial_less)
						resize(&trials, 3)
					}
				}
			}
			// A broad correction can expose a local seam: clean up and repair
			// before judging it. The best three are repaired at once (one at
			// a time on a dense mesh), each on a scratch heap; the first of
			// them (in order) that is better is kept, as if they had been
			// tried in turn.
			slice.stable_sort_by(trials[:], trial_less)
			Repair_Run :: struct {
				scratch: Rig_Scratch,
				rig:     Rig_Generated,
				report:  Rig_Validation_Report,
			}
			Repair_Runs :: struct {
				character: ^Rig_Character,
				geometry:  ^Rig_Validation_Geometry,
				params:    ^Params,
				trials:    []Joint_Trial,
				runs:      []Repair_Run,
			}
			if rig_cancelled() {
				return rig
			}
			picked := trials[:min(3, len(trials))]
			repairs := Repair_Runs{character, geometry, &params, picked, make([]Repair_Run, len(picked), context.temp_allocator)}
			repair :: proc(data: rawptr, i: int) {
				r := (^Repair_Runs)(data)
				run := &r.runs[i]
				context.allocator = rig_scratch_open(&run.scratch)
				t := r.trials[i]
				p := r.params
				run.rig = {profile = p.rig.profile, bones = p.rig.bones, anatomy = p.rig.anatomy, weights = materialize(p, t.width, t.blend, context.allocator)}
				run.report = rig_validator_validate_and_repair(r.character, &run.rig, r.geometry)
			}
			at_once := rig_trials_at_once(character)
			kept := -1
			for first := 0; first < len(picked) && kept < 0; first += at_once {
				last := min(first + at_once, len(picked))
				if last - first == 1 {
					repair(&repairs, first)
				} else {
					Wave :: struct {
						runs:  ^Repair_Runs,
						first: int,
					}
					wave := Wave{&repairs, first}
					rig_concurrently(last - first, &wave, proc(data: rawptr, i: int) {
						w := (^Wave)(data)
						repair(w.runs, w.first + i)
					})
				}
				for i in first ..< last {
					if rig_skeleton_solver_better_skinning(repairs.runs[i].report, rig.report, expected) {
						kept = i
						break
					}
				}
				for i in first ..< last {
					if i != kept {
						rig_scratch_close(&repairs.runs[i].scratch)
					}
				}
			}
			if kept >= 0 {
				run := &repairs.runs[kept]
				candidate := new(Rig_Generated)
				candidate^ = {profile = rig.profile, bones = rig.bones, anatomy = rig.anatomy, weights = rig_weights_clone(run.rig.weights), report = rig_report_clone(run.report)}
				candidate.report.repairs += rig.report.repairs
				candidate.report.repair_passes += rig.report.repair_passes + 1
				rig = candidate
				rig_scratch_close(&run.scratch)
			}
		}
		after := 0
		for p in rig.report.stress_tests {
			after += p.reversed_triangles
		}
		if before == after {
			break
		}
	}
	return rig
}

@(private = "file")
trial_less :: proc(a, b: Joint_Trial) -> bool {
	if a.stress.reversed_triangles != b.stress.reversed_triangles {
		return a.stress.reversed_triangles < b.stress.reversed_triangles
	}
	return a.stress.reversed_area_fraction < b.stress.reversed_area_fraction
}

@(private)
has_prefix :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

// ---- surface seams ------------------------------------------------------------------------

// Vertices of split surface edges, grouped without welding anything
// (SurfaceSeams): each group of two or more shares an authored edge.
Rig_Surface_Seams :: struct {
	groups: [][]Rig_Seam_Vertex,
}

rig_surface_seams_make :: proc(character: ^Rig_Character, allocator := context.allocator) -> Rig_Surface_Seams {
	offsets := make([]int, len(character.meshes) + 1, context.temp_allocator)
	for m, p in character.meshes {
		offsets[p + 1] = offsets[p] + len(m.vertices)
	}
	parent := make([]i32, offsets[len(character.meshes)], context.temp_allocator)
	for &x, i in parent {
		x = i32(i)
	}
	root :: proc(parent: []i32, v: i32) -> i32 {
		v := v
		for parent[v] != v {
			parent[v] = parent[parent[v]]
			v = parent[v]
		}
		return v
	}
	join :: proc(parent: []i32, first, second: i32) {
		a, b := root(parent, first), root(parent, second)
		if a != b {
			parent[max(a, b)] = min(a, b)
		}
	}
	points := make(map[[3]f32]i32, 1024, context.temp_allocator)
	Edge :: struct {
		a, b, x, y: i32,
		kind:       Rig_Mesh_Kind,
	}
	Pair :: struct {
		first, second: Edge,
		count:         int,
	}
	edges := make(map[[2]i32]Pair, 1024, context.temp_allocator)
	edge_order := make([dynamic][2]i32, 0, 1024, context.temp_allocator)
	for mesh, p in character.meshes {
		ids := make([]i32, len(mesh.vertices), context.temp_allocator)
		for point, v in mesh.vertices {
			id, ok := points[point]
			if !ok {
				id = i32(len(points))
				points[point] = id
			}
			ids[v] = id
		}
		Boundary :: struct {
			a, b:  i32,
			count: int,
		}
		boundary := make(map[[2]i32]Boundary, len(mesh.triangles), context.temp_allocator)
		boundary_order := make([dynamic][2]i32, 0, len(mesh.triangles), context.temp_allocator)
		add :: proc(boundary: ^map[[2]i32]Boundary, order: ^[dynamic][2]i32, a, b: i32) {
			key := [2]i32{min(a, b), max(a, b)}
			if old, ok := boundary[key]; ok {
				boundary[key] = {old.a, old.b, old.count + 1}
			} else {
				boundary[key] = {a, b, 1}
				append(order, key)
			}
		}
		for t := 0; t + 2 < len(mesh.triangles); t += 3 {
			a, b, c := mesh.triangles[t], mesh.triangles[t + 1], mesh.triangles[t + 2]
			if rig_length_sq(rig_cross(mesh.vertices[b] - mesh.vertices[a], mesh.vertices[c] - mesh.vertices[a])) == 0 {
				continue
			}
			add(&boundary, &boundary_order, a, b)
			add(&boundary, &boundary_order, b, c)
			add(&boundary, &boundary_order, c, a)
		}
		for key in boundary_order {
			e := boundary[key]
			if e.count != 1 {
				continue
			}
			x, y := ids[e.a], ids[e.b]
			if x == y {
				continue
			}
			k := [2]i32{min(x, y), max(x, y)}
			next := Edge{i32(offsets[p]) + e.a, i32(offsets[p]) + e.b, x, y, mesh.kind}
			if old, ok := edges[k]; ok {
				edges[k] = {old.first, next, old.count + 1}
			} else {
				edges[k] = {next, {}, 1}
				append(&edge_order, k)
			}
		}
	}
	for k in edge_order {
		pair := edges[k]
		if pair.count != 2 {
			continue
		}
		a, b := pair.first, pair.second
		if a.x != b.y || a.y != b.x || a.kind != b.kind {
			continue
		}
		join(parent, a.a, b.b)
		join(parent, a.b, b.a)
	}
	// Groups in order of their first vertex.
	members := make(map[i32][dynamic]Rig_Seam_Vertex, 64, context.temp_allocator)
	order := make([dynamic]i32, 0, 64, context.temp_allocator)
	for m, p in character.meshes {
		for v in 0 ..< len(m.vertices) {
			r := root(parent, i32(offsets[p] + v))
			list, ok := &members[r]
			if !ok {
				members[r] = make([dynamic]Rig_Seam_Vertex, 0, 2, context.temp_allocator)
				list = &members[r]
				append(&order, r)
			}
			append(list, Rig_Seam_Vertex{i32(p), i32(v)})
		}
	}
	groups := make([dynamic][]Rig_Seam_Vertex, 0, 64, allocator)
	for r in order {
		list := members[r]
		if len(list) > 1 {
			g := make([]Rig_Seam_Vertex, len(list), allocator)
			copy(g, list[:])
			append(&groups, g)
		}
	}
	return {groups[:]}
}

@(private = "file")
exact_match :: proc(a, b: []Rig_Influence) -> bool {
	if len(a) != len(b) {
		return false
	}
	outer: for w in a {
		for x in b {
			if x.bone == w.bone && x.weight == w.weight {
				continue outer
			}
		}
		return false
	}
	return true
}

// SurfaceSeams.Mismatches: groups whose vertices differ in weight.
rig_surface_seams_mismatches :: proc(s: Rig_Surface_Seams, weights: Rig_Weights) -> int {
	n := 0
	for group in s.groups {
		first := weights[group[0].part][group[0].index]
		for v in group[1:] {
			if !exact_match(first, weights[v.part][v.index]) {
				n += 1
				break
			}
		}
	}
	return n
}

// SurfaceSeams.Couple: each mismatched group given its members' mean weights.
rig_surface_seams_couple :: proc(s: Rig_Surface_Seams, rig: ^Rig_Generated, allocator := context.allocator) -> Rig_Weights {
	result := rig_copy_weights(rig.weights, allocator)
	mixed := make([dynamic]Rig_Influence, 0, 16, context.temp_allocator)
	for group in s.groups {
		first := rig.weights[group[0].part][group[0].index]
		same := true
		for v in group {
			same &&= exact_match(first, rig.weights[v.part][v.index])
		}
		if same {
			continue
		}
		clear(&mixed)
		for v in group {
			for w in rig.weights[v.part][v.index] {
				append(&mixed, Rig_Influence{w.bone, w.weight / f32(len(group))})
			}
		}
		weights := rig_skinning_cleanup(mixed[:], len(rig.bones), rig.profile.maximum_influences, allocator)
		for v in group {
			result[v.part][v.index] = weights
		}
	}
	return result
}

// SeamWeightRepair.Improve: close split seams with equal weights, refit
// their neighbourhoods against every pose, and keep it only when every pose
// and probe stays clean; otherwise report the open seams.
rig_seam_weight_repair_improve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, validation: ^Rig_Validation_Geometry = nil) -> ^Rig_Generated {
	if rig_cancelled() {
		return rig
	}
	if !rig_report_passed(rig.report) {
		return rig
	}
	seams := rig_surface_seams_make(character)
	gaps := rig_surface_seams_mismatches(seams, rig.weights)
	if gaps == 0 {
		return rig
	}
	candidate := new(Rig_Generated)
	candidate^ = {profile = rig.profile, bones = rig.bones, anatomy = rig.anatomy, weights = rig_surface_seams_couple(seams, rig)}
	geometry := validation != nil ? validation : rig_validation_geometry_make(character)
	candidate.report = rig_validator_validate(character, candidate, nil, geometry)
	checks := rig_joint_coverage_measure(character, candidate, geometry)
	candidate = rig_pose_weight_repair_improve(character, candidate, geometry, checks)
	checks = rig_joint_coverage_measure(character, candidate, geometry)
	safe :: proc(p: Rig_Stress_Result) -> bool {
		return p.non_finite_vertices == 0 && p.non_finite_measurements == 0 && p.reversed_triangles == 0 && p.maximum_stretch <= 4 && p.minimum_area_ratio >= .025
	}
	ok := rig_report_passed(candidate.report) && rig_surface_seams_mismatches(seams, candidate.weights) == 0
	for p in candidate.report.stress_tests {
		ok &&= safe(p)
	}
	for c in checks {
		ok &&= safe(c.result)
	}
	if ok {
		// Closing seams must not bring a limb onto the torso; a rig already
		// carrying that warning is no reason to leave its seams open.
		trunk := rig_trunk_region_make(character, rig)
		ok = rig_trunk_region_has_bleeding(trunk, character, rig) || !rig_trunk_region_has_bleeding(trunk, character, candidate)
	}
	if ok {
		candidate.report.repairs = rig.report.repairs + rows_changed(candidate.weights, rig.weights)
		candidate.report.repair_passes += rig.report.repair_passes + 1
		for c in checks {
			append(&candidate.report.joint_stress_tests, c.result)
		}
		return candidate
	}
	add_issue(&rig.report, "surface-seam", fmt.aprintf("%d split surface seams still have unequal weights and may open during movement.", gaps), true)
	return rig
}
