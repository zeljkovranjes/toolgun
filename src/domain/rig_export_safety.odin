package domain

import "core:strings"

// Only known quality issues may be waived. In particular a distant joint,
// helper or region can stop validation before the first pose is measured.
// The writers include every bone, even ones the solver would not deform.
@(private)
rig_export_report_problem :: proc(r: Rig_Validation_Report) -> string {
	for issue in r.issues {
		if !issue.error {
			continue
		}
		switch issue.code {
		case "deformation", "joint-deformation", "native-deformation", "surface-reversal", "surface-seam",
		     "joint-placement", "helper-placement", "head-weight-bleeding", "weight-bleeding", "weight-region",
		     "weight-ownership", "nondeforming-influence", "skinning-candidate", "optional-pose":
			continue
		case "cancelled":
			return "Rig validation was cancelled. Generate the rig again before exporting."
		case:
			return issue.message != "" ? issue.message : "The rig failed a required validity check. Fix it before exporting."
		}
	}
	for tests in ([3][]Rig_Stress_Result{r.stress_tests[:], r.joint_stress_tests[:], r.native_stress_tests[:]}) {
		for t in tests {
			if t.non_finite_vertices != 0 || t.non_finite_measurements != 0 ||
			   !rig_finite_f(t.maximum_stretch) || !rig_finite_f(t.minimum_area_ratio) ||
			   !rig_finite_f(t.source_edge_length) || !rig_finite_f(t.deformed_edge_length) ||
			   !rig_finite_f(t.reversed_area_fraction) || !rig_finite_f(t.folded_area_fraction) || !rig_finite_f(t.largest_fold) {
				return "Cannot export: a stress test produced non-finite coordinates or measurements."
			}
		}
	}
	return ""
}

// Recheck after height matching too: even finite world positions can overflow
// when scaled or converted to a parent-relative translation.
rig_export_validate_frames :: proc(rig: ^Rig_Generated) -> string {
	for b, i in rig.bones {
		if b.parent < -1 || b.parent >= i {
			return "Invalid skeleton hierarchy."
		}
		length_sq := rig_q_length_sq(b.rotation)
		if !rig_finite(b.position) || !rig_finite_f(length_sq) || abs(length_sq - 1) > .001 {
			return "Invalid bone orientation or position."
		}
		if position, _ := rig_bone_local(rig, i); !rig_finite(position) {
			return "Invalid parent-relative bone position."
		}
	}
	return ""
}

// The report can predate a transfer or the addition of the file's own bones
// and weights. Check what will actually be indexed, before mesh optimization
// or any writer runs, without running the solver or changing the report.
rig_export_validate :: proc(character: ^Rig_Character, rig: ^Rig_Generated, formats: Rig_Export_Formats) -> string {
	if character == nil || rig == nil || rig.profile == nil || len(rig.bones) == 0 {
		return "Generate a rig before exporting."
	}
	if message := rig_export_report_problem(rig.report); message != "" {
		return message
	}
	// Reference validation looks up the parent role by index.
	if reference := rig.profile.reference; reference != nil {
		for b, i in reference.bones {
			if b.parent < -1 || b.parent >= i {
				return "Invalid reference hierarchy."
			}
		}
	}
	if message := rig_profile_validate(rig.profile); message != "" {
		return message
	}
	if message := rig_export_validate_frames(rig); message != "" {
		return message
	}
	if .Vmdl in formats && len(rig.bones) > 65536 {
		return "DMX joint indices must fit in 16 bits."
	}
	roles := make(map[string]int, len(rig.bones), context.temp_allocator)
	names := make(map[string]bool, len(rig.bones), context.temp_allocator)
	for b, i in rig.bones {
		name := strings.to_lower(b.name, context.temp_allocator)
		if b.role == "" || strings.trim_space(name) == "" || b.role in roles || name in names {
			return "Duplicate or empty bone assignment."
		}
		roles[b.role] = i
		names[name] = true
	}
	for d in rig.profile.bones {
		i, found := roles[d.role]
		if !found {
			if d.required {
				return "A required profile bone is missing."
			}
			continue
		}
		b := rig.bones[i]
		parent := b.parent < 0 ? "" : rig.bones[b.parent].role
		if b.name != d.name || parent != d.parent {
			return "Skeleton differs from the selected profile."
		}
		delete_key(&roles, d.role)
	}
	// rig_extras_finish appends imported chains under the fitted skeleton.
	for role, i in roles {
		if !strings.has_prefix(role, RIG_EXTRA_PREFIX) || rig.bones[i].parent < 0 {
			return "Skeleton differs from the selected profile."
		}
	}
	if message := rig_character_validate(character); message != "" {
		return message
	}
	// Character validation covers the mesh and morph streams. Material
	// numbers also go into text formats where NaN and infinity are invalid.
	for &m in character.materials {
		if !rig_finite(m.emissive_factor) || !rig_finite_f(m.emissive_strength) ||
		   !rig_finite_f(m.metallic_factor) || !rig_finite_f(m.roughness_factor) ||
		   !rig_finite_f(m.opacity_factor) || !rig_finite_f(m.alpha_cutoff) ||
		   !rig_finite_f(m.normal_scale) || !rig_finite_f(m.occlusion_strength) {
			return "A material contains non-finite values."
		}
		if color, ok := m.color_factor.?; ok && !rig_finite(color) {
			return "A material contains a non-finite color."
		}
		if sg, ok := m.specular_glossiness.?; ok {
			if !rig_finite(sg.specular_factor) || !rig_finite_f(sg.glossiness_factor) {
				return "A material contains non-finite specular or glossiness values."
			}
			for value in sg.diffuse_factor {
				if !rig_finite_f(value) {
					return "A material contains a non-finite diffuse color."
				}
			}
		}
	}
	if len(rig.weights) != len(character.meshes) {
		return "Missing mesh skinning."
	}
	for part, p in rig.weights {
		if len(part) != len(character.meshes[p].vertices) {
			return "Skinning vertex count mismatch."
		}
		for row in part {
			if len(row) == 0 || len(row) > rig.profile.maximum_influences {
				return "Invalid influence count."
			}
			sum: f64
			for w in row {
				if w.bone < 0 || int(w.bone) >= len(rig.bones) || !rig_finite_f(w.weight) || w.weight <= 0 || w.weight > 1 {
					return "Invalid weight or bone index."
				}
				sum += f64(w.weight)
			}
			if abs(f32(sum) - 1) > .0001 {
				return "Weights do not sum to one."
			}
		}
	}
	if .Vmdl in formats {
		for expression in character.expressions {
			for bind in expression.binds {
				if bind.mesh < 0 || bind.mesh >= len(character.meshes) || bind.morph < 0 || bind.morph >= len(character.meshes[bind.mesh].morphs) || !rig_finite_f(bind.weight) {
					return "Invalid expression binding."
				}
			}
		}
	}
	return ""
}
