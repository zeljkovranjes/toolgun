// Region repairs: the lumbar surface kept off the legs and the spine off the
// arms (Validation/TorsoWeightRepair.cs), axial skinning refined with
// normal-aware heat (TrunkSkinning.cs), the skull separated at the neck
// (HeadWeightRepair.cs), persistent finger folds (FingerWeightRepair.cs),
// the reference constraints tested with the editor's samples
// (ConstraintWeightRepair.cs), and the preview's pose interpolation
// (Rigging/PoseTransition.cs).
package domain

import "base:runtime"
import "core:math"
import "core:strings"

// ---- torso ------------------------------------------------------------------------------

// TorsoWeightRepair.Improve: keep the lumbar correction only when every
// stress pose stays as safe as before.
rig_torso_weight_repair_improve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, initial: Rig_Validation_Report) -> Rig_Validation_Report {
	if rig_cancelled() {
		return initial
	}
	roles := rig_roles(rig)
	expected := rig_expected_poses(rig_deformation_poses(), roles)
	if !rig_weight_repair_has_complete_evidence(initial, expected) {
		return initial
	}
	original := rig.weights
	rig.weights = rig_copy_weights(original)
	changed := rig_torso_weight_repair_apply(character, rig)
	if changed == 0 {
		rig.weights = original
		return initial
	}
	// Redistributed torso weight can expose a fold at the hip boundary.
	candidate := rig_validator_validate_and_repair(character, rig)
	ok := rig_report_passed(candidate) && rig_weight_repair_has_complete_evidence(candidate, expected) && len(candidate.stress_tests) == len(initial.stress_tests)
	if ok {
		for t, i in candidate.stress_tests {
			o := initial.stress_tests[i]
			if t.pose != o.pose || t.reversed_triangles > o.reversed_triangles || t.reversed_area_fraction > o.reversed_area_fraction + 1e-7 {
				ok = false
				break
			}
		}
	}
	if !ok {
		rig.weights = original
		return initial
	}
	candidate.repairs += initial.repairs + changed
	candidate.repair_passes = initial.repair_passes + 1
	return candidate
}

// TorsoWeightRepair.Apply: limit the legs' share of the central lower torso
// and the arms' share of the central upper spine; the rest goes to the axial
// bones. Writes rig.weights' rows in place; returns how many changed.
rig_torso_weight_repair_apply :: proc(character: ^Rig_Character, rig: ^Rig_Generated) -> int {
	pelvis := rig_bone_of_role(rig, "Pelvis")
	spine := rig_bone_of_role(rig, "SpineLower")
	left := rig_bone_of_role(rig, "UpperLeg.L")
	right := rig_bone_of_role(rig, "UpperLeg.R")
	if pelvis < 0 || spine < 0 || left < 0 || right < 0 {
		return 0
	}
	hips := (rig.bones[left].position + rig.bones[right].position) * .5
	half_width := abs(rig.bones[left].position.x - rig.bones[right].position.x) * .5
	rise := rig.bones[spine].position.y - hips.y
	if half_width < .001 || rise < .001 {
		return 0
	}
	n := len(rig.bones)
	legs := make([]bool, n, context.temp_allocator)
	arms := make([]bool, n, context.temp_allocator)
	torso := make([]bool, n, context.temp_allocator)
	shoulder_left := rig_bone_of_role(rig, "UpperArm.L")
	shoulder_right := rig_bone_of_role(rig, "UpperArm.R")
	chest := rig_bone_of_role(rig, "Chest")
	neck := rig_bone_of_role(rig, "Neck")
	shoulder_width: f32 = shoulder_left < 0 || shoulder_right < 0 ? 0 : abs(rig.bones[shoulder_left].position.x - rig.bones[shoulder_right].position.x) * .5
	constrain_shoulders := shoulder_width > .001 && chest >= 0 && neck >= 0
	for b, i in rig.bones {
		legs[i] = i == left || i == right || b.parent >= 0 && legs[b.parent]
		arms[i] = b.role == "Clavicle.L" || b.role == "Clavicle.R" || b.parent >= 0 && arms[b.parent]
		switch b.role {
		case "Pelvis", "SpineLower", "SpineMid", "Chest", "Neck":
			torso[i] = true
		}
	}
	smooth :: proc(value: f32) -> f32 {
		x := rig_clamp(value, 0, 1)
		return x * x * (3 - 2 * x)
	}
	limit :: proc(rig: ^Rig_Generated, torso: []bool, source: []Rig_Influence, limb: []bool, maximum: f32, fallback: int) -> []Rig_Influence {
		limb_total, torso_total: f32
		for w in source {
			if limb[w.bone] {
				limb_total += w.weight
			}
			if torso[w.bone] {
				torso_total += w.weight
			}
		}
		if limb_total <= maximum + .000001 {
			return source
		}
		removed := limb_total - maximum
		adjusted := make([]Rig_Influence, len(source) + (torso_total > .000001 ? 0 : 1), context.temp_allocator)
		for w, i in source {
			factor: f32 = 1
			if limb[w.bone] {
				factor = maximum / limb_total
			} else if torso[w.bone] && torso_total > .000001 {
				factor = 1 + removed / torso_total
			}
			adjusted[i] = {w.bone, w.weight * factor}
		}
		if torso_total <= .000001 {
			adjusted[len(adjusted) - 1] = {i32(fallback), removed}
		}
		return rig_skinning_cleanup(adjusted, len(rig.bones), rig.profile.maximum_influences)
	}
	changed := 0
	for mesh, part in character.meshes {
		if mesh.kind != .Body {
			continue
		}
		for point, v in mesh.vertices {
			central := 1 - smooth((abs(point.x - hips.x) - half_width) / half_width)
			maximum := 1 - central * smooth((point.y - hips.y) / rise)
			source := rig.weights[part][v]
			adjusted := limit(rig, torso, source, legs, maximum, pelvis)
			if constrain_shoulders && point.y >= rig.bones[spine].position.y && point.y <= rig.bones[neck].position.y {
				// The shoulder blades may follow the clavicles; the middle of the
				// spine follows the axial skeleton.
				center_x := rig.bones[chest].position.x
				shoulder_limit := smooth((abs(point.x - center_x) / shoulder_width - .1) / .6)
				adjusted = limit(rig, torso, adjusted, arms, shoulder_limit, chest)
			}
			if raw_data(adjusted) == raw_data(source) && len(adjusted) == len(source) {
				continue
			}
			rig.weights[part][v] = adjusted
			changed += 1
		}
	}
	return changed
}

// ---- trunk ------------------------------------------------------------------------------

@(private = "file")
trunk_apply :: proc(character: ^Rig_Character, rig: ^Rig_Generated, region: ^Rig_Trunk_Region, source, heat: Rig_Weights, amount: f32) -> Rig_Weights {
	result := rig_copy_weights(source)
	ends := rig_geometry_segment_ends(rig, context.temp_allocator)
	values := make([]f32, len(rig.bones), context.temp_allocator)
	for part, p in result {
		for &row, v in part {
			if !region.vertices[p][v] {
				continue
			}
			point := character.meshes[p].vertices[v]
			blend := amount * rig_trunk_region_blend(region, point)
			for &x in values {
				x = 0
			}
			for w in source[p][v] {
				values[w.bone] += w.weight * (1 - blend)
			}
			for w in heat[p][v] {
				values[w.bone] += w.weight * blend
			}
			removed: f32
			for &attachment in region.attachments {
				support := rig_trunk_attachment_support(&attachment, point)
				for b in 0 ..< len(values) {
					if !attachment.moving[b] {
						continue
					}
					cut := values[b] * (1 - support)
					values[b] -= cut
					if attachment.receiver >= 0 {
						values[attachment.receiver] += cut
					} else {
						removed += cut
					}
				}
			}
			// LINQ's Sum of floats accumulates in double.
			axial_sum: f64
			for w in heat[p][v] {
				if region.axial[w.bone] {
					axial_sum += f64(w.weight)
				}
			}
			axial := f32(axial_sum)
			if axial > 1e-6 {
				for w in heat[p][v] {
					if region.axial[w.bone] {
						values[w.bone] += removed * w.weight / axial
					}
				}
			} else {
				nearest := -1
				best := math.INF_F32
				for b in 0 ..< len(rig.bones) {
					if !region.axial[b] {
						continue
					}
					d := rig_distance_sq(point, rig_closest_on_segment(point, rig.bones[b].position, ends[b]))
					if d < best {
						best, nearest = d, b
					}
				}
				values[nearest] += removed
			}
			row = rig_skinning_cleanup_dense(rig_skinning_limit(values, rig.profile.maximum_influences), rig.profile.maximum_influences)
		}
	}
	return result
}

// TrunkSkinning.Improve: when a limb still holds part of the torso, blend
// the trunk toward normal-aware heat with the attachments cut back, at full,
// half and no strength, and keep the first that validates no worse.
rig_trunk_skinning_improve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, initial_in: Rig_Validation_Report) -> Rig_Validation_Report {
	if rig_cancelled() {
		return initial_in
	}
	initial := initial_in
	roles := rig_roles(rig)
	expected := rig_expected_poses(rig_deformation_poses(), roles)
	if !rig_report_passed(initial) || !rig_weight_repair_has_complete_evidence(initial, expected) {
		return initial
	}
	region := rig_trunk_region_make(character, rig)
	if !rig_trunk_region_has_bleeding(region, character, rig) {
		return initial
	}
	original := rig.weights
	heat, ok := rig_heat_skinning_normal_candidate(character, rig, region)
	if !ok {
		add_issue(&initial, "skinning-candidate", "The heat-diffusion skinning candidate could not be solved.", false)
	} else {
		geometry := rig_validation_geometry_make(character, nil, region)
		safe :: proc(character: ^Rig_Character, rig: ^Rig_Generated, region: ^Rig_Trunk_Region, report, initial: Rig_Validation_Report, expected: []string) -> bool {
			if rig_trunk_region_has_bleeding(region, character, rig) || !rig_report_passed(report) || !rig_weight_repair_has_complete_evidence(report, expected) {
				return false
			}
			for t, i in report.stress_tests {
				if i >= len(initial.stress_tests) {
					break
				}
				o := initial.stress_tests[i]
				if t.pose != o.pose || t.reversed_triangles > o.reversed_triangles || t.reversed_area_fraction > o.reversed_area_fraction + 1e-7 {
					return false
				}
			}
			return true
		}
		for amount in ([3]f32{1, .5, 0}) {
			rig.weights = trunk_apply(character, rig, region, original, heat, amount)
			candidate := rig_validator_validate_and_repair(character, rig, geometry)
			// Restricting a socket can expose a fold at its boundary: fit that
			// transition across poses without reopening trunk ownership.
			if rig_weight_repair_has_complete_evidence(candidate, expected) {
				worse := !rig_report_passed(candidate)
				for t, i in candidate.stress_tests {
					if i < len(initial.stress_tests) && t.reversed_triangles > initial.stress_tests[i].reversed_triangles {
						worse = true
					}
				}
				if worse {
					trial := new(Rig_Generated)
					trial^ = {profile = rig.profile, bones = rig.bones, anatomy = rig.anatomy, weights = rig.weights, report = candidate}
					refined := rig_pose_weight_repair_improve(character, trial, geometry, rig_joint_coverage_measure(character, trial, geometry))
					rig.weights = refined.weights
					candidate = refined.report
				}
			}
			if !safe(character, rig, region, candidate, initial, expected) {
				continue
			}
			// This stage owns the trunk. Repairs that reached a hand or the head
			// are undone where the correction validates without them; surface
			// sharing a bone with the trunk boundary stays as repaired.
			repaired := rig.weights
			rounding :: proc(a, b: []Rig_Influence) -> bool {
				if len(a) != len(b) {
					return false
				}
				for x, i in a {
					if x.bone != b[i].bone || abs(x.weight - b[i].weight) >= 1e-5 {
						return false
					}
				}
				return true
			}
			remote :: proc(rig: ^Rig_Generated, region: ^Rig_Trunk_Region, repaired, original: Rig_Weights, p, v: int) -> bool {
				if region.vertices[p][v] || slices_equal(repaired[p][v], original[p][v]) {
					return false
				}
				if rounding(repaired[p][v], original[p][v]) {
					return true
				}
				for list in ([2][]Rig_Influence{repaired[p][v], original[p][v]}) {
					for w in list {
						role := rig.bones[w.bone].role
						if region.axial[w.bone] || role == "Neck" || strings.has_prefix(role, "Clavicle.") || strings.has_prefix(role, "UpperArm.") || strings.has_prefix(role, "UpperLeg.") {
							return false
						}
					}
				}
				return true
			}
			any_remote := false
			for part, p in repaired {
				for _, v in part {
					if remote(rig, region, repaired, original, p, v) {
						any_remote = true
					}
				}
			}
			if any_remote {
				restored := rig_copy_weights(repaired)
				for part, p in restored {
					for &row, v in part {
						if remote(rig, region, repaired, original, p, v) {
							row = original[p][v]
						}
					}
				}
				rig.weights = restored
				scoped := rig_validator_validate(character, rig, nil, geometry)
				if safe(character, rig, region, scoped, initial, expected) {
					scoped.repairs = candidate.repairs
					scoped.repair_passes = candidate.repair_passes
					candidate = scoped
				} else {
					rig.weights = repaired
				}
			}
			candidate.repairs += initial.repairs
			candidate.repair_passes += initial.repair_passes + 1
			return candidate
		}
	}
	rig.weights = original
	// An arm bound against the body shares a crease with the flank; forcing
	// it apart tears it. The rig passed every test: warn rather than discard.
	add_issue(&initial, "weight-bleeding", "Part of the torso still follows a limb, which a closed rest pose can make unavoidable. Check the shoulder, hip and neck landmarks, or import an open T- or A-pose.", false)
	return initial
}

// ---- head -------------------------------------------------------------------------------

@(private = "file")
Head_Rule :: struct {
	character:  ^Rig_Character,
	selected:   [][]bool,
	skull:      []bool,
	origin_y:   f32,
	transition: f32,
}

@(private = "file")
head_allows :: proc(data: rawptr, p, v, b: int) -> bool {
	h := (^Head_Rule)(data)
	return !h.selected[p][v] || h.skull[b] || h.character.meshes[p].vertices[v].y < h.origin_y + h.transition
}

@(private = "file")
head_bleeds :: proc(h: ^Head_Rule, weights: Rig_Weights) -> bool {
	for s, p in h.selected {
		for on, v in s {
			if !on {
				continue
			}
			for w in weights[p][v] {
				if w.weight > 1e-6 && !head_allows(h, p, v, int(w.bone)) {
					return true
				}
			}
		}
	}
	return false
}

// HeadWeightRepair.NeckSection: the neck's cross section at the joint, or a
// narrower shaft below it when the skull swallows the joint.
@(private = "file")
neck_section :: proc(character: ^Rig_Character, origin: [3]f32, height: f32) -> (section: Rig_Mesh_Section, ok: bool) {
	at :: proc(character: ^Rig_Character, point: [3]f32, height: f32) -> (Rig_Mesh_Section, bool) {
		for tolerance in ([2]f32{1e-5, 1e-4}) {
			found: Rig_Mesh_Section
			best := math.INF_F32
			for s in rig_mesh_sections_cut(character, point, {0, 1, 0}, height * .15, height * tolerance, context.temp_allocator) {
				if s.radius > height * .005 && s.radius < height * .08 && rig_distance(s.center, point) < s.radius * .5 {
					d := rig_distance_sq(s.center, point)
					if d < best {
						best, found = d, s
					}
				}
			}
			if best < math.INF_F32 {
				return found, true
			}
		}
		return {}, false
	}
	if s, found := at(character, origin, height); found {
		return s, true
	}
	lower := make([dynamic]Rig_Mesh_Section, 0, 16, context.temp_allocator)
	for i in 1 ..= 16 {
		if s, found := at(character, origin - {0, height * .005 * f32(i), 0}, height); found {
			append(&lower, s)
		}
	}
	if len(lower) < 2 {
		return {}, false
	}
	radius := math.INF_F32
	for s in lower {
		radius = min(radius, s.radius)
	}
	shaft := make([dynamic]Rig_Mesh_Section, 0, 16, context.temp_allocator)
	for s in lower {
		if s.radius < radius * 1.1 {
			append(&shaft, s)
		}
	}
	if len(shaft) < 2 {
		return {}, false
	}
	middle: f32
	for s in shaft {
		middle += s.center.y
	}
	middle /= f32(len(shaft))
	best := math.INF_F32
	for s in shaft {
		if d := abs(s.center.y - middle); d < best {
			best, section = d, s
		}
	}
	return section, true
}

// HeadWeightRepair.Improve: hand the skull above a measured neck contour to
// the head, across a transition; repair the result and keep it when it
// validates (or fails only probes the rig fails too).
rig_head_weight_repair_improve :: proc(character: ^Rig_Character, rig: ^Rig_Generated) -> ^Rig_Generated {
	if rig_cancelled() {
		return rig
	}
	if !rig_report_passed(rig.report) {
		return rig
	}
	head := rig_bone_of_role(rig, "Head")
	neck := rig_bone_of_role(rig, "Neck")
	if head < 0 || neck < 0 {
		return rig
	}
	height := rig_character_anatomical_height(character)
	section, found := neck_section(character, rig.bones[neck].position, height)
	if !found {
		return rig
	}
	origin := section.center
	skull := make([]bool, len(rig.bones))
	skull[head] = true
	for b in head + 1 ..< len(skull) {
		skull[b] = rig.bones[b].parent >= 0 && skull[rig.bones[b].parent]
	}
	transition := max(section.radius * .5, height * .005)
	merged := rig_merge(character.meshes, context.temp_allocator)
	graph := rig_neighbors(merged, height * 1e-5, context.temp_allocator)
	// Cut the analysis graph at the neck plane, outer hair shells included.
	kept := make([dynamic]i32, 0, len(graph.items), context.temp_allocator)
	offsets := make([]i32, len(graph.offsets), context.temp_allocator)
	for v in 0 ..< rig_adjacency_count(graph) {
		offsets[v] = i32(len(kept))
		a := merged.vertices[v].y - origin.y
		for n in rig_neighbors_of(graph, v) {
			b := merged.vertices[n].y - origin.y
			if (a <= 0 && b > 0) || (b <= 0 && a > 0) {
				continue
			}
			append(&kept, n)
		}
	}
	offsets[rig_adjacency_count(graph)] = i32(len(kept))
	components := rig_components(Rig_Adjacency{offsets, kept[:]}, context.temp_allocator)
	ends := rig_geometry_segment_ends(rig, context.temp_allocator)
	count := 0
	for c in components {
		count = max(count, int(c) + 1)
	}
	cranial := make([]bool, count, context.temp_allocator)
	below := make([]bool, count, context.temp_allocator)
	minimum := make([][3]f32, count, context.temp_allocator)
	maximum := make([][3]f32, count, context.temp_allocator)
	for i in 0 ..< count {
		minimum[i] = math.INF_F32
		maximum[i] = -math.INF_F32
	}
	near_head :: proc(rig: ^Rig_Generated, ends: [][3]f32, skull: []bool, head, neck: int, point: [3]f32) -> bool {
		distance := rig_distance_sq(point, rig_closest_on_segment(point, rig.bones[head].position, ends[head]))
		other := math.INF_F32
		for b, i in rig.bones {
			if b.deform && !skull[i] && i != neck {
				other = min(other, rig_distance_sq(point, rig_closest_on_segment(point, b.position, ends[i])))
			}
		}
		return distance < other * .5
	}
	for point, v in merged.vertices {
		c := components[v]
		minimum[c] = rig_vmin(minimum[c], point)
		maximum[c] = rig_vmax(maximum[c], point)
		if point.y < origin.y - height * .001 {
			below[c] = true
		}
		if point.y <= origin.y {
			continue
		}
		if near_head(rig, ends, skull, head, neck, point) {
			cranial[c] = true
		}
	}
	// Sparse skulls may have only distant corner vertices: confirm their
	// bounds centre against the volume.
	volume: ^Rig_Surface_Visibility
	for c in 0 ..< count {
		if below[c] || cranial[c] {
			continue
		}
		center := (minimum[c] + maximum[c]) * .5
		if !near_head(rig, ends, skull, head, neck, center) {
			continue
		}
		if volume == nil {
			volume = rig_surface_visibility_make(rig_body_meshes(character, context.temp_allocator), height * 1e-5, context.temp_allocator)
		}
		cranial[c] = rig_surface_visibility_contains(volume, center, height * 1e-5)
	}
	rule := new(Head_Rule)
	rule^ = {character = character, selected = make([][]bool, len(character.meshes)), skull = skull, origin_y = origin.y, transition = transition}
	offset := 0
	for mesh, p in character.meshes {
		rule.selected[p] = make([]bool, len(mesh.vertices))
		if mesh.kind == .Body || mesh.kind == .Clothing || mesh.kind == .Hair {
			for v in 0 ..< len(mesh.vertices) {
				c := components[offset + v]
				rule.selected[p][v] = cranial[c] && !below[c]
			}
		}
		offset += len(mesh.vertices)
	}
	if !head_bleeds(rule, rig.weights) {
		return rig
	}
	candidate := new(Rig_Generated)
	candidate^ = {profile = rig.profile, bones = rig.bones, anatomy = rig.anatomy, weights = rig_copy_weights(rig.weights)}
	values := make([]f32, len(rig.bones), context.temp_allocator)
	for s, p in rule.selected {
		for on, v in s {
			if !on {
				continue
			}
			for &x in values {
				x = 0
			}
			removed: f32
			blend := rig_smooth((character.meshes[p].vertices[v].y - origin.y) / transition)
			for w in rig.weights[p][v] {
				if skull[w.bone] {
					values[w.bone] += w.weight
				} else {
					values[w.bone] += w.weight * (1 - blend)
					removed += w.weight * blend
				}
			}
			// What the torso held goes where the neck goes: to the neck at the
			// section and to the head above the transition.
			values[neck] += removed * (1 - blend)
			values[head] += removed * blend
			candidate.weights[p][v] = rig_skinning_cleanup_dense(values, rig.profile.maximum_influences)
		}
	}
	// Guard the trunk only where the reviewed rig already keeps it.
	trunk := rig_trunk_region_make(character, rig)
	geometry := rig_validation_geometry_make(character, nil, rig_trunk_region_has_bleeding(trunk, character, rig) ? nil : trunk, head_allows, rule)
	candidate.report = rig_validator_validate_and_repair(character, candidate, geometry)
	// A fold the rig already carries elsewhere is no reason to leave the
	// face on the torso; only a fold the head candidate adds is.
	worse := !rig_report_passed(candidate.report) || len(candidate.report.stress_tests) != len(rig.report.stress_tests)
	if !worse {
		for t, i in candidate.report.stress_tests {
			o := rig.report.stress_tests[i]
			if t.pose != o.pose || t.reversed_triangles > o.reversed_triangles {
				worse = true
			}
		}
	}
	if worse {
		candidate = rig_pose_weight_repair_improve(character, candidate, geometry, rig_joint_coverage_measure(character, candidate, geometry))
	}
	if rig_report_passed(candidate.report) {
		candidate = rig_seam_weight_repair_improve(character, rig_joint_coverage_improve(character, candidate, geometry), geometry)
	}
	// A joint probe the reviewed rig fails as well is no verdict on the head.
	acceptable := rig_report_passed(candidate.report)
	if !acceptable {
		only_probes := true
		for i in candidate.report.issues {
			if i.error && i.code != "joint-deformation" {
				only_probes = false
			}
		}
		if only_probes {
			before := make(map[string]bool, 16, context.temp_allocator)
			for c in rig_joint_coverage_measure(character, rig, geometry, context.temp_allocator) {
				if rig_joint_coverage_bad(c.result) {
					before[c.pose.name] = true
				}
			}
			acceptable = true
			for c in rig_joint_coverage_measure(character, candidate, geometry, context.temp_allocator) {
				if rig_joint_coverage_bad(c.result) && !(c.pose.name in before) {
					acceptable = false
				}
			}
		}
	}
	if acceptable && !head_bleeds(rule, candidate.weights) {
		candidate.report.repairs += rig.report.repairs
		candidate.report.repair_passes += rig.report.repair_passes + 1
		return candidate
	}
	add_issue(&rig.report, "head-weight-bleeding", "The face still follows a shoulder or torso joint. Check the neck and head landmarks.", true, "Head")
	return rig
}

// ---- fingers ------------------------------------------------------------------------------

@(private = "file")
finger_role :: proc(role, side: string) -> bool {
	if !strings.has_suffix(role, side == "L" ? ".L" : ".R") {
		return false
	}
	for f in RIG_FINGERS[1:] {
		if strings.has_prefix(role, f) {
			return true
		}
	}
	return false
}

// FingerWeightRepair.Blend: the side's finger and palm weights moved amount
// toward the candidate's, the other influences kept.
rig_finger_weight_repair_blend :: proc(rig: ^Rig_Generated, original, candidate: Rig_Weights, side: string, amount: f32) -> Rig_Weights {
	movable := make([]bool, len(rig.bones), context.temp_allocator)
	for b, i in rig.bones {
		if b.role == (side == "L" ? "Hand.L" : "Hand.R") {
			movable[i] = true
			continue
		}
		for f in RIG_FINGERS[1:] {
			for j in ([3]string{"1", "2", "3"}) {
				if b.role == strings.concatenate({f, j, side == "L" ? ".L" : ".R"}, context.temp_allocator) {
					movable[i] = true
				}
			}
		}
	}
	result := make(Rig_Weights, len(original))
	values := make([dynamic]Rig_Influence, 0, 16, context.temp_allocator)
	for part, p in original {
		result[p] = make([][]Rig_Influence, len(part))
		for weights, v in part {
			// LINQ's Sum of floats accumulates in double.
			total_sum, replacement_sum: f64
			fixed := 0
			for w in weights {
				if movable[w.bone] {
					total_sum += f64(w.weight)
				} else {
					fixed += 1
				}
			}
			for w in candidate[p][v] {
				if movable[w.bone] {
					replacement_sum += f64(w.weight)
				}
			}
			total, replacement := f32(total_sum), f32(replacement_sum)
			if total < .01 || replacement < .01 {
				result[p][v] = weights
				continue
			}
			clear(&values)
			for w in weights {
				if movable[w.bone] {
					append(&values, Rig_Influence{w.bone, w.weight * (1 - amount)})
				}
			}
			for w in candidate[p][v] {
				if movable[w.bone] {
					append(&values, Rig_Influence{w.bone, w.weight / replacement * total * amount})
				}
			}
			// Reserve the original influences before limiting the replacement.
			cleaned := rig_skinning_cleanup(values[:], len(rig.bones), rig.profile.maximum_influences - fixed, context.temp_allocator)
			row := make([]Rig_Influence, fixed + len(cleaned))
			k := 0
			for w in weights {
				if !movable[w.bone] {
					row[k] = w
					k += 1
				}
			}
			for w in cleaned {
				row[k] = {w.bone, w.weight * total}
				k += 1
			}
			result[p][v] = row
		}
	}
	return result
}

// The heat candidate FingerWeightRepair asks for, solved by the caller.
Rig_Heat_Source :: proc(data: rawptr) -> (weights: Rig_Weights, ok: bool)

// FingerWeightRepair.Improve: hands whose finger curls still fold get the
// visibility-constrained heat candidate blended in, kept on measured gain.
rig_finger_weight_repair_improve :: proc(character: ^Rig_Character, rig: ^Rig_Generated, initial: Rig_Validation_Report, heat: Rig_Heat_Source, heat_data: rawptr) -> Rig_Validation_Report {
	if rig_cancelled() {
		return initial
	}
	if rig.anatomy == nil {
		return initial
	}
	roles := rig_roles(rig)
	expected := rig_expected_poses(rig_deformation_poses(), roles)
	if !rig_weight_repair_has_complete_evidence(initial, expected) {
		return initial
	}
	failing := make(map[string]bool, 8, context.temp_allocator)
	for t in initial.stress_tests {
		if t.reversed_triangles > 0 {
			failing[t.pose] = true
		}
	}
	sides := make([dynamic]string, 0, 2, context.temp_allocator)
	for side in ([2]string{"L", "R"}) {
		hit := false
		for p in rig_deformation_poses() {
			if !rig_deformation_is_applicable(p, roles) || !(p.name in failing) {
				continue
			}
			if p.degrees != 0 && finger_role(p.role, side) {
				hit = true
			}
			for j in p.additional {
				if j.degrees != 0 && finger_role(j.role, side) {
					hit = true
				}
			}
		}
		if hit {
			append(&sides, side)
		}
	}
	if len(sides) == 0 {
		return initial
	}
	candidate, ok := heat(heat_data)
	if !ok {
		return initial
	}
	result := initial
	if !rig_report_passed(initial) {
		// Both hands may fail: validate their combined candidate first.
		for amount in ([3]f32{1, .75, .5}) {
			trial := rig.weights
			for side in sides {
				trial = rig_finger_weight_repair_blend(rig, trial, candidate, side, amount)
			}
			tested := rig_surface_repair_try_weights(character, rig, result, trial)
			if !report_same(tested, result) {
				return tested
			}
		}
		return result
	}
	for side in sides {
		original := rig.weights
		for amount in ([3]f32{1, .75, .5}) {
			trial := rig_finger_weight_repair_blend(rig, original, candidate, side, amount)
			tested := rig_surface_repair_try_weights(character, rig, result, trial)
			if report_same(tested, result) {
				continue
			}
			result = tested
			break
		}
	}
	return result
}

// Whether a pass returned the report it was given (the library compares
// references): the same stress test storage.
@(private)
report_same :: proc(a, b: Rig_Validation_Report) -> bool {
	return raw_data(a.stress_tests) == raw_data(b.stress_tests) && len(a.stress_tests) == len(b.stress_tests) && len(a.issues) == len(b.issues)
}

// ---- reference constraints ------------------------------------------------------------------

// ConstraintWeightRepair.Poses: each applicable stress pose at half and full
// strength, for the editor to sample with s&box's constraint evaluator.
rig_constraint_weight_repair_poses :: proc(rig: ^Rig_Generated, allocator := context.allocator) -> []Rig_Stress_Pose {
	roles := rig_roles(rig)
	out := make([dynamic]Rig_Stress_Pose, 0, 64, allocator)
	for p in rig_deformation_poses() {
		if !rig_deformation_is_applicable(p, roles) {
			continue
		}
		if p.degrees == 0 && !p.combined {
			append(&out, p)
			continue
		}
		half := p
		half.name = strings.concatenate({p.name, " (Half)"}, allocator)
		half.degrees = p.degrees * .5
		if p.combined {
			half.additional = make([]Rig_Stress_Joint, len(p.additional), allocator)
			for j, i in p.additional {
				half.additional[i] = j
				half.additional[i].degrees = j.degrees * .5
			}
		}
		append(&out, half, p)
	}
	return out[:]
}

// ConstraintWeightRepair.Improve: the rig tested and repaired against the
// editor's native constraint samples as well as the stress poses and probes.
// Fails (error) on samples that do not cover the poses or are not finite.
rig_constraint_weight_repair_improve :: proc(character: ^Rig_Character, source: ^Rig_Generated, samples: []Rig_Pose_Sample) -> (result: ^Rig_Generated, error: string) {
	if source.profile.reference == nil {
		return source, "Native constraint validation requires a reference rig."
	}
	poses := rig_constraint_weight_repair_poses(source, context.temp_allocator)
	expected := make([]string, len(poses), context.temp_allocator)
	for p, i in poses {
		expected[i] = p.name
	}
	sort_strings(expected)
	names := make([]string, len(samples), context.temp_allocator)
	for s, i in samples {
		names[i] = s.pose.name
	}
	sort_strings(names)
	if len(names) != len(expected) {
		return source, "Incomplete native deformation evidence."
	}
	for n, i in names {
		if n != expected[i] {
			return source, "Incomplete native deformation evidence."
		}
	}
	for s in samples {
		if len(s.positions) != len(source.bones) || len(s.rotations) != len(source.bones) {
			return source, "Invalid native bone transform."
		}
		for p in s.positions {
			if !rig_finite(p) {
				return source, "Invalid native bone transform."
			}
		}
		for q in s.rotations {
			l := rig_q_length_sq(q)
			if !rig_finite_f(l) || abs(l - 1) > .001 {
				return source, "Invalid native bone transform."
			}
		}
	}
	rig := new(Rig_Generated)
	rig^ = {profile = source.profile, bones = source.bones, anatomy = source.anatomy, weights = rig_copy_weights(source.weights)}
	geometry := rig_validation_geometry_make(character)
	joints := rig_joint_coverage_measure(character, rig, geometry)
	native := make([]Rig_Pose_Sample, len(samples))
	all := make([dynamic]Rig_Stress_Pose, 0, len(rig_deformation_poses()) + len(joints) + len(samples))
	append(&all, ..rig_deformation_poses())
	for j in joints {
		append(&all, j.pose)
	}
	for s, i in samples {
		native[i] = s
		native[i].pose.name = strings.concatenate({"Native: ", s.pose.name})
		append(&all, native[i].pose)
	}
	scope := rig_validation_geometry_make(character, all[:], rig_trunk_region_make(character, rig))
	scope.sampled = make(map[string]Rig_Pose_Sample, len(native))
	for s in native {
		scope.sampled[s.pose.name] = s
	}
	rig.report = rig_validator_validate(character, rig, rig_validation_faces(scope), scope)
	rig.report = rig_surface_repair_improve(character, rig, rig.report, scope)
	rig = rig_pose_weight_repair_improve(character, rig, scope, nil)
	combined := rig.report
	rig.report = rig_validator_validate(character, rig)
	for p in combined.stress_tests {
		if strings.has_prefix(p.pose, "Joint ") {
			append(&rig.report.joint_stress_tests, p)
		}
	}
	for p in combined.stress_tests {
		if strings.has_prefix(p.pose, "Native: ") {
			append(&rig.report.native_stress_tests, p)
		}
	}
	rig.report.repairs = source.report.repairs + combined.repairs
	rig.report.repair_passes = source.report.repair_passes + combined.repair_passes
	bad := !rig_report_passed(combined) || len(rig.report.native_stress_tests) != len(expected)
	for p in combined.stress_tests {
		bad ||= p.reversed_triangles != 0 || p.maximum_stretch > 4 || p.minimum_area_ratio < .025 || p.non_finite_measurements != 0 || p.non_finite_vertices != 0
	}
	if bad {
		add_issue(&rig.report, "native-deformation", "The fitted reference constraints still cause unsafe deformation. Review the joints before saving.", true)
	}
	return rig, ""
}

// ---- pose transitions (PoseTransition) --------------------------------------------------------

// Interpolates per-bone joint rotations toward a target, including changes
// made during a transition.
Rig_Pose_Transition :: struct {
	current: Rig_Joint_Rotations,
	start:   Rig_Joint_Rotations,
	target:  Rig_Joint_Rotations,
	active:  bool,
}

rig_pose_transition_make :: proc(bone_count: int, allocator := context.allocator) -> Rig_Pose_Transition {
	make_rotations :: proc(n: int, allocator: runtime.Allocator) -> Rig_Joint_Rotations {
		return {make([]quaternion128, n, allocator), make([]bool, n, allocator)}
	}
	return {current = make_rotations(bone_count, allocator), start = make_rotations(bone_count, allocator), target = make_rotations(bone_count, allocator)}
}

// PoseTransition.Begin: from where the pose is now toward rotations.
rig_pose_transition_begin :: proc(t: ^Rig_Pose_Transition, rotations: Rig_Joint_Rotations) {
	for i in 0 ..< len(t.current.set) {
		t.start.set[i] = t.current.set[i] || rotations.set[i]
		t.start.rotation[i] = t.current.set[i] ? t.current.rotation[i] : 1
		t.target.set[i] = rotations.set[i]
		t.target.rotation[i] = rotations.set[i] ? rotations.rotation[i] : 1
	}
	t.active = true
}

// PoseTransition.Sample: smoothstep from start to target; at 1 the target.
rig_pose_transition_sample :: proc(t: ^Rig_Pose_Transition, fraction: f32) {
	s := rig_clamp(fraction, 0, 1)
	s = s * s * (3 - 2 * s)
	for i in 0 ..< len(t.start.set) {
		if t.start.set[i] {
			t.current.set[i] = true
			t.current.rotation[i] = rig_q_slerp(t.start.rotation[i], t.target.set[i] ? t.target.rotation[i] : 1, s)
		}
	}
	if fraction >= 1 {
		copy(t.current.set, t.target.set)
		copy(t.current.rotation, t.target.rotation)
		t.active = false
	}
}

rig_pose_transition_reset :: proc(t: ^Rig_Pose_Transition) {
	for i in 0 ..< len(t.current.set) {
		t.current.set[i], t.start.set[i], t.target.set[i] = false, false, false
	}
	t.active = false
}
