// Improve already valid skins. A joint can pass the fold tests but still
// pinch on one side and stretch on the other. Fit its existing weight split
// to both directions of the bend, using the actual linear-blend motions.
package domain

import "base:runtime"
import "core:math"
import "core:slice"

@(private = "file")
Bend_Sample :: struct {
	motions:   []Rig_Bone_Motion,
	rotations: []quaternion128,
	points:    [][3]f32,
}

@(private = "file")
Bend_Vertex :: struct {
	vertex, parent, child: int,
}

// Score just the triangles incident on the vertex being changed. Weight by
// bind area, not tessellation density. A signed prism also detects a fold
// that an edge-length or unsigned-area objective alone would reward.
@(private = "file")
bend_loss :: proc(samples: []Bend_Sample, faces: []Rig_Bind_Triangle, incident: []i32, rows: [][]Rig_Influence, tiny: f32) -> (loss: f64) {
	for t in incident {
		f := faces[t]
		if f.area <= tiny || min(f.ab, f.bc, f.ca) <= 0 {
			continue
		}
		for s in samples {
			a, b, c := s.points[f.a], s.points[f.b], s.points[f.c]
			n := rig_cross(b - a, c - a)
			transported := rig_surface_transported(f.normal, rows[f.a], rows[f.b], rows[f.c], s.rotations)
			volume := rig_dot(n, transported) / rig_length_sq(f.normal)
			ab := rig_distance(a, b) / f.ab - 1
			bc := rig_distance(b, c) / f.bc - 1
			ca := rig_distance(c, a) / f.ca - 1
			area := rig_length(n) / f.area - 1
			if volume <= 0 || area < -.97 || max(ab, bc, ca) > 2.9 {
				return math.INF_F64
			}
			pinch := max(0, .45 - volume)
			loss += f64(f.area) * f64(ab * ab + bc * bc + ca * ca + area * area + .25 * abs(area) + 2 * pinch * pinch)
		}
	}
	return
}

@(private = "file")
fit_bend :: proc(rig: ^Rig_Generated, geometry: ^Rig_Validation_Geometry, part: int, active: []Bend_Vertex, samples: []Bend_Sample) {
	vertices := geometry.character.meshes[part].vertices
	rows := rig.weights[part]
	faces := rig_validation_faces(geometry)[part]
	touching := rig_validation_touching(geometry)[part]
	tiny := geometry.height * geometry.height * 1e-10
	for s in samples {
		for point, v in vertices {
			s.points[v] = rig_skin_point(s.motions, point, rows[v])
		}
	}
	// Coordinate descent, coarse to fine. The geometric series caps the
	// adjustment below eight percentage points even on an extreme bend.
	for step: f32 = .04; step >= .005; step *= .5 {
		if rig_cancelled() {
			return
		}
		for edit in active {
			v := edit.vertex
			row := rows[v]
			incident := rig_touching_of(touching, v)
			best := bend_loss(samples, faces, incident, rows, tiny)
			if best <= 0 {
				continue
			}
			parent, child := &row[edit.parent].weight, &row[edit.child].weight
			a, b := parent^, child^
			amount: f32
			for delta in ([2]f32{-step, step}) {
				if min(a - delta, b + delta) < .001 {
					continue
				}
				parent^, child^ = a - delta, b + delta
				if !rig_validation_allows(geometry, part, v, vertices[v], row) {
					continue
				}
				for s in samples {
					s.points[v] = rig_skin_point(s.motions, vertices[v], row)
				}
				loss := bend_loss(samples, faces, incident, rows, tiny)
				if loss < best {
					best, amount = loss, delta
				}
			}
			parent^, child^ = a - amount, b + amount
			for s in samples {
				s.points[v] = rig_skin_point(s.motions, vertices[v], row)
			}
		}
	}
}

@(private)
refine_limb_weights :: proc(character: ^Rig_Character, rig: ^Rig_Generated) {
	allocator := context.allocator
	scratch: Rig_Scratch
	context.allocator = rig_scratch_open(&scratch)
	defer rig_scratch_close(&scratch)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	candidate := rig^
	candidate.weights = rig_weights_clone(rig.weights)
	geometry := rig_validation_geometry_make(character, trunk = rig_trunk_region_make(character, rig))
	owner := make([]string, len(rig.bones))
	for _, i in rig.bones {
		owner[i] = rig_reference_owner(rig, i)
	}
	// Lock coincident vertices, including seams between different parts.
	total, largest := 0, 0
	for mesh in character.meshes {
		total += len(mesh.vertices)
		if mesh.kind == .Body {
			largest = max(largest, len(mesh.vertices))
		}
	}
	unique := make(map[[3]f32]bool, total)
	for mesh in character.meshes {
		for point in mesh.vertices {
			unique[point] = !(point in unique)
		}
	}
	active := make([dynamic]Bend_Vertex)
	samples: [4]Bend_Sample
	for &s in samples {
		s.points = make([][3]f32, largest)
	}
	for joint in rig.bones {
		pose := Rig_Stress_Pose{role = joint.role, degrees = 100, axis_space = .Bone_Bend}
		secondary := Rig_Stress_Pose{role = joint.role, axis_space = .Bone_Twist, degrees = 75}
		switch joint.role {
		case "LowerArm.L", "LowerArm.R", "LowerLeg.L", "LowerLeg.R":
		case "UpperArm.L", "UpperArm.R":
			pose.axis_space, pose.axis, pose.degrees = .World, {0, 0, 1}, 75
			secondary.axis_space, secondary.axis, secondary.degrees = .World, {0, 1, 0}, 60
		case "UpperLeg.L", "UpperLeg.R":
			pose.axis_space, pose.axis, pose.degrees = .World, {1, 0, 0}, 75
			secondary.axis_space, secondary.axis, secondary.degrees = .World, {0, 0, 1}, 40
		case:
			continue
		}
		if rig_cancelled() {
			return
		}
		if joint.parent < 0 {
			continue
		}
		for &s, i in samples {
			if i == 2 {
				pose = secondary
			}
			t := rig_deformation_pose_transforms(rig, pose)
			s.rotations = t.rotations
			s.motions = rig_bone_motions(rig, t.positions, t.rotations)
			pose.degrees = -pose.degrees
		}
		for mesh, p in character.meshes {
			if mesh.kind != .Body {
				continue
			}
			clear(&active)
			for row, v in candidate.weights[p] {
				if len(row) < 2 || !unique[mesh.vertices[v]] {
					continue
				}
				// Share only between existing influences on adjacent segments
				// of this limb. Never diffuse through space or cross sides.
				a, b := -1, -1
				for w, i in row {
					if owner[w.bone] == owner[joint.parent] && (a < 0 || w.weight > row[a].weight) {
						a = i
					}
					if owner[w.bone] == joint.role && (b < 0 || w.weight > row[b].weight) {
						b = i
					}
				}
				if a >= 0 && b >= 0 && row[a].weight + row[b].weight >= .5 {
					append(&active, Bend_Vertex{v, a, b})
				}
			}
			if len(active) > 0 {
				fit_bend(&candidate, geometry, p, active[:], samples[:])
			}
		}
	}
	changed := 0
	for part, p in candidate.weights {
		for row, v in part {
			if !slices_equal(row, rig.weights[p][v]) {
				slice.stable_sort_by(row, proc(a, b: Rig_Influence) -> bool {return a.weight > b.weight})
				changed += 1
			}
		}
	}
	if changed == 0 || rig_cancelled() {
		return
	}
	// The trunk constraint was enforced at each edit. The final validation
	// also has to work on rigs with a pre-existing torso warning.
	geometry.trunk = nil
	accept_limb_fit(character, rig, &candidate, geometry, changed, allocator)
}

// Try the helpers separately so a bad bend never loses the ordinary fit.
// Only the row headers are copied: the helper pass replaces whole rows.
@(private)
fit_joint_volume :: proc(character: ^Rig_Character, rig: ^Rig_Generated) -> int {
	allocator := context.allocator
	scratch: Rig_Scratch
	context.allocator = rig_scratch_open(&scratch)
	defer rig_scratch_close(&scratch)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	candidate := rig^
	candidate.weights = rig_copy_weights(rig.weights)
	if !rig_apply_joint_volume(character, &candidate) || rig_cancelled() {
		return 0
	}
	before := rig.report.repairs
	geometry := rig_validation_geometry_make(character)
	accept_limb_fit(character, rig, &candidate, geometry, rows_changed(candidate.weights, rig.weights), allocator)
	return rig.report.repairs - before
}

// Recheck the full mesh, including every twist, finger and off-axis probe.
@(private = "file")
accept_limb_fit :: proc(character: ^Rig_Character, rig, candidate: ^Rig_Generated, geometry: ^Rig_Validation_Geometry, edits: int, allocator: runtime.Allocator) {
	changed := edits
	for attempt in 0 ..< 2 {
		report := rig_validator_validate(character, candidate, nil, geometry)
		old := &rig.report
		if !rig_report_passed(report) || len(report.stress_tests) != len(old.stress_tests) {
			return
		}
		for next, i in report.stress_tests {
			before := old.stress_tests[i]
			if next.pose != before.pose || next.reversed_triangles > before.reversed_triangles || next.reversed_area_fraction > before.reversed_area_fraction + 1e-7 {
				return
			}
		}
		checks := dense_coverage_measure(character, candidate, geometry)
		defer for check in checks {
			delete(check.pose.name, runtime.heap_allocator())
		}
		if len(checks) != len(old.joint_stress_tests) || rig_cancelled() {
			return
		}
		bad := make(map[string]bool)
		for check, i in checks {
			before := old.joint_stress_tests[i]
			if check.pose.name != before.pose {
				return
			}
			if rig_joint_coverage_bad(check.result) || check.result.reversed_triangles > before.reversed_triangles {
				bad[check.pose.role] = true
			}
		}
		if len(bad) > 0 {
			if attempt > 0 {
				return
			}
			// A helper may rotate independently of the bend in the editor.
			// Roll back its region, then validate the remaining edits together.
			for part, p in candidate.weights {
				for row, v in part {
					for w in row {
						if rig.bones[w.bone].role in bad {
							part[v] = rig.weights[p][v]
							break
						}
					}
				}
			}
			changed = rows_changed(candidate.weights, rig.weights)
			if changed == 0 {
				return
			}
			continue
		}
		// The original rows may share storage at seams. Keep only changed
		// rows, in one allocation owned by the wizard, not the trial.
		count := 0
		for part, p in candidate.weights {
			for row, v in part {
				if !slices_equal(row, rig.weights[p][v]) {
					count += len(row)
				}
			}
		}
		block := make([]Rig_Influence, count, allocator)
		for part, p in candidate.weights {
			for row, v in part {
				if !slices_equal(row, rig.weights[p][v]) {
					copy(block[:len(row)], row)
					rig.weights[p][v] = block[:len(row)]
					block = block[len(row):]
				}
			}
		}
		copy(old.stress_tests[:], report.stress_tests[:])
		for check, i in checks {
			name := old.joint_stress_tests[i].pose
			old.joint_stress_tests[i] = check.result
			old.joint_stress_tests[i].pose = name
		}
		old.repairs += changed
		old.repair_passes += 1
		return
	}
}
