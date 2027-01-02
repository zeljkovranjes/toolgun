// The skeleton solver (SkeletonSolver): bones placed on the landmarks
// (ReferenceFitting for the reference rigs), skinned and validated, with the
// repair passes and candidate skinnings the library tries; bone segments
// and ownership (RigGeometry, ReferenceFitting.Owner).
package domain

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strings"

// The first bone with a role, -1 for none.
rig_bone_index :: proc(rig: ^Rig_Generated, role: string) -> int {
	for b, i in rig.bones {
		if b.role == role {
			return i
		}
	}
	return -1
}

// ReferenceFitting.Owner: the nearest ancestor (or the bone) with an
// anatomical role.
rig_reference_owner :: proc(rig: ^Rig_Generated, bone: int) -> string {
	for i := bone; i >= 0; i = rig.bones[i].parent {
		if !strings.has_prefix(rig.bones[i].role, "Reference:") {
			return rig.bones[i].role
		}
	}
	return rig.bones[bone].role
}

@(private = "file")
is_finger_bone :: proc(role: string) -> bool {
	for f in RIG_FINGERS {
		if strings.has_prefix(role, f) {
			return true
		}
	}
	return false
}

// RigGeometry.CanPose: deforming bones, and a reference rig's anatomical
// controls.
rig_geometry_can_pose :: proc(rig: ^Rig_Generated, index: int) -> bool {
	b := rig.bones[index]
	return b.deform || rig.profile.reference != nil && b.role != "Root" && !strings.has_prefix(b.role, "Reference:") && rig.anatomy != nil && rig_anatomy_has(rig.anatomy, b.role)
}

// RigGeometry.AnatomicalEnd: where a terminal bone's segment ends.
rig_geometry_anatomical_end :: proc(anatomy: ^Rig_Anatomy, role: string) -> Maybe([3]f32) {
	if anatomy == nil {
		return nil
	}
	if role == "Head" {
		return anatomy.head_end
	}
	side, has_side := rig_role_side(role)
	if strings.has_prefix(role, "Hand.") && has_side {
		if end, ok := anatomy.hand_ends[side].?; ok {
			return end
		}
	}
	if strings.has_prefix(role, "Toe.") && has_side {
		if end, ok := anatomy.foot_ends[side].?; ok {
			return end
		}
	}
	if !has_side {
		return nil
	}
	for finger in RIG_FINGERS {
		for joint in ([3]string{"1", "2", "3"}) {
			if len(role) == len(finger) + 3 && strings.has_prefix(role, finger) && role[len(finger):len(finger) + 1] == joint {
				tip, ok := rig_anatomy_find(anatomy, strings.concatenate({finger, "Tip", role[len(role) - 2:]}, context.temp_allocator))
				if ok {
					return tip.position
				}
			}
		}
	}
	return nil
}

// RigGeometry.SegmentEnds: where each bone's skinning segment ends.
rig_geometry_segment_ends :: proc(rig: ^Rig_Generated, allocator := context.allocator) -> [][3]f32 {
	ends := make([][3]f32, len(rig.bones), allocator)
	canonical: []Rig_Bone_Definition
	if rig.profile.reference != nil {
		canonical = rig_canonical_bones(5, context.temp_allocator)
	}
	children := make([dynamic]int, 0, 16, context.temp_allocator)
	for bone, index in rig.bones {
		clear(&children)
		for b, i in rig.bones {
			if b.parent == index && b.deform {
				append(&children, i)
			}
		}
		if rig.profile.reference != nil && !strings.has_prefix(bone.role, "Reference:") {
			clear(&children)
			for d in canonical {
				if d.parent == bone.role {
					if k := rig_bone_index(rig, d.role); k >= 0 {
						append(&children, k)
					}
				}
			}
		}
		if len(children) == 0 {
			if terminal, ok := rig_geometry_anatomical_end(rig.anatomy, bone.role).?; ok {
				ends[index] = terminal
				continue
			}
		}
		if len(children) == 0 && strings.has_prefix(bone.role, "Reference:") && strings.contains(bone.name, "twist") && bone.parent >= 0 {
			limb := rig.bones[bone.parent]
			along := make([dynamic][3]f32, 0, 4, context.temp_allocator)
			for b, i in rig.bones {
				if i != index && b.parent == bone.parent && (strings.contains(b.name, "twist") || !strings.has_prefix(b.role, "Reference:")) {
					append(&along, b.position)
				}
			}
			start := limb.position
			// The longest of the siblings' and the bone's offsets (first on ties).
			axis := bone.position - start
			best_length := math.NEG_INF_F32
			candidates := make([dynamic][3]f32, 0, len(along) + 1, context.temp_allocator)
			append(&candidates, ..along[:])
			append(&candidates, bone.position)
			for p in candidates {
				if l := rig_length_sq(p - start); l > best_length {
					best_length = l
					axis = p - start
				}
			}
			if rig_length_sq(axis) > 1e-8 {
				axis = rig_normalize(axis)
				at := rig_dot(bone.position - start, axis)
				found := false
				next: [3]f32
				next_at := math.INF_F32
				for p in along {
					d := rig_dot(p - start, axis)
					if d > at + 1e-3 && d < next_at {
						next_at = d
						next = p
						found = true
					}
				}
				if found {
					ends[index] = next
					continue
				}
			}
		}
		if strings.has_prefix(bone.role, "Hand.") {
			side := bone.role[len(bone.role) - 1:]
			sum: [3]f32
			count := 0
			for c in children {
				role := rig.bones[c].role
				for f in RIG_FINGERS[1:] {
					if role == strings.concatenate({f, "1.", side}, context.temp_allocator) {
						sum += rig.bones[c].position
						count += 1
					}
				}
			}
			if count > 0 {
				ends[index] = sum / f32(count)
				continue
			}
		}
		ends[index] = len(children) > 0 ? rig.bones[children[0]].position : bone.position
	}
	return ends
}

// SkeletonSolver.Frame: a bone rotation aiming the chosen axis along
// direction, rolled about it.
rig_skeleton_frame :: proc(direction: [3]f32, aim_axis: Rig_Axis, roll: f32, plane_normal: Maybe([3]f32) = nil) -> quaternion128 {
	aim := rig_normalize(direction)
	reference := plane_normal.? or_else [3]f32{0, 0, 1}
	if !rig_finite(reference) || rig_length_sq(reference) < 1e-8 || abs(rig_dot(aim, rig_normalize(reference))) > 0.95 {
		reference = abs(rig_dot(aim, {0, 0, 1})) > 0.95 ? [3]f32{0, 1, 0} : [3]f32{0, 0, 1}
	}
	perpendicular := rig_normalize(rig_cross(reference, aim))
	x, y, z: [3]f32
	switch aim_axis {
	case .Y:
		y = aim
		x = perpendicular
		z = rig_cross(x, y)
	case .Z:
		z = aim
		y = perpendicular
		x = rig_cross(y, z)
	case .X:
		x = aim
		y = perpendicular
		z = rig_cross(x, y)
	}
	return rig_q_normalize_raw(rig_q_mul(rig_q_axis_angle(aim, roll * math.PI / 180), rig_q_from_rows(x, y, z)))
}

// ReferenceFitting.Warp: carries reference points onto the fitted anatomy
// along their nearest mapped segment.
Rig_Reference_Warp :: struct {
	source:   []Rig_Bone,
	target:   map[string][3]f32,
	mapped:   []bool,
	segments: [][2]int, // end, start
	scale:    f32,
}

rig_reference_warp_make :: proc(source: []Rig_Bone, target: map[string][3]f32, allocator := context.allocator) -> (w: Rig_Reference_Warp, error: string) {
	context.allocator = allocator
	w.source = source
	w.target = target
	w.mapped = make([]bool, len(source))
	count := 0
	head := -1
	for b, i in source {
		if b.role != "Root" && !strings.has_prefix(b.role, "Reference:") && b.role in target {
			w.mapped[i] = true
			count += 1
			if b.role == "Head" {
				head = i
			}
		}
	}
	if count < 12 {
		return w, "The reference cannot be fitted to the detected anatomy."
	}
	segments := make([dynamic][2]int, 0, count)
	for i in 0 ..< len(source) {
		if !w.mapped[i] {
			continue
		}
		start := warp_parent(&w, i)
		if start >= 0 && rig_distance_sq(source[start].position, source[i].position) > 1e-6 {
			append(&segments, [2]int{i, start})
		}
	}
	w.segments = segments[:]
	foot_sum: f32 = 0
	feet := 0
	for b in source {
		if strings.has_prefix(b.role, "Foot.") {
			foot_sum += b.position.y
			feet += 1
		}
	}
	if head < 0 || feet == 0 || !("Head" in target) || !("Foot.L" in target) || !("Foot.R" in target) {
		return w, "The reference has invalid anatomical proportions."
	}
	height := source[head].position.y - foot_sum / f32(feet)
	w.scale = (target["Head"].y - (target["Foot.L"].y + target["Foot.R"].y) * 0.5) / height
	if !rig_finite_f(w.scale) || w.scale <= 0 {
		return w, "The reference has invalid anatomical proportions."
	}
	return w, ""
}

@(private = "file")
warp_parent :: proc(w: ^Rig_Reference_Warp, i: int) -> int {
	for p := w.source[i].parent; p >= 0; p = w.source[p].parent {
		if w.mapped[p] {
			return p
		}
	}
	return -1
}

rig_reference_warp_map :: proc(w: ^Rig_Reference_Warp, point: [3]f32, bone: int) -> [3]f32 {
	ancestor := w.mapped[bone] ? bone : warp_parent(w, bone)
	best := -1
	best_distance := math.INF_F32
	for pass in 0 ..< 2 {
		for s, k in w.segments {
			if pass == 0 && !(ancestor < 0 || s[1] == ancestor || s[0] == ancestor) {
				continue
			}
			a, b := w.source[s[1]].position, w.source[s[0]].position
			d := rig_distance_sq(point, rig_closest_on_segment(point, a, b))
			if d < best_distance {
				best_distance = d
				best = k
			}
		}
		if best >= 0 {
			break
		}
	}
	s := w.segments[best]
	start, end := s[1], s[0]
	a, b := w.source[start].position, w.source[end].position
	c, d := w.target[w.source[start].role], w.target[w.source[end].role]
	along := rig_dot(point - a, b - a) / rig_length_sq(b - a)
	offset := point - rig_lerp(a, b, along)
	from := rig_normalize(b - a)
	to := rig_normalize(d - c)
	dot := rig_dot(from, to)
	rotation: quaternion128
	if dot < -0.9999 {
		rotation = rig_q_mul(rig_skeleton_frame(to, .X, 0), rig_q_inverse(rig_skeleton_frame(from, .X, 0)))
	} else {
		cross := rig_cross(from, to)
		rotation = rig_q_normalize_raw(rig_quat(cross.x, cross.y, cross.z, 1 + dot))
	}
	return rig_lerp(c, d, along) + rig_rotate(rotation, offset) * w.scale
}

// ReferenceFitting.Aim: the child a bone points at.
@(private = "file")
reference_aim :: proc(bones: []Rig_Bone, bone: int) -> int {
	best := -1
	best_length := math.NEG_INF_F32
	for b, i in bones {
		if b.parent == bone {
			if d := rig_distance(b.position, bones[bone].position); d > best_length {
				best_length = d
				best = i
			}
		}
	}
	if best < 0 {
		return -1
	}
	axis := bones[best].position - bones[bone].position
	length := rig_length(axis)
	if length < 1e-4 {
		return -1
	}
	for b, i in bones {
		if b.parent != bone || i == best {
			continue
		}
		offset := b.position - bones[bone].position
		size := rig_length(offset)
		if size > length * 0.6 && rig_dot(offset / size, axis / length) < 0.94 {
			return -1
		}
	}
	return best
}

// ReferenceFitting.Swing: the shortest rotation from one direction onto another.
@(private = "file")
reference_swing :: proc(from_in, to_in: [3]f32) -> quaternion128 {
	if rig_length_sq(from_in) < 1e-12 || rig_length_sq(to_in) < 1e-12 {
		return 1
	}
	from := rig_normalize(from_in)
	to := rig_normalize(to_in)
	dot := rig_dot(from, to)
	if dot > 0.999999 {
		return 1
	}
	if dot < -0.999999 {
		axis := rig_cross(from, {1, 0, 0})
		if rig_length_sq(axis) < 1e-6 {
			axis = rig_cross(from, {0, 1, 0})
		}
		return rig_q_axis_angle(rig_normalize(axis), math.PI)
	}
	cross := rig_cross(from, to)
	return rig_q_normalize_raw(rig_quat(cross.x, cross.y, cross.z, 1 + dot))
}

// ReferenceFitting.Create: the reference skeleton fitted through the
// landmarks, frames swung onto the fitted bones.
rig_reference_fitting_create :: proc(anatomy: ^Rig_Anatomy, profile: ^Rig_Profile, allocator := context.allocator) -> (rig: ^Rig_Generated, error: string) {
	context.allocator = allocator
	source := profile.reference.bones
	bones := slice.clone(source)
	target := make(map[string][3]f32, len(anatomy.points))
	for p in anatomy.points {
		target[p.role] = p.position
	}
	warp: Rig_Reference_Warp
	if warp, error = rig_reference_warp_make(source, target, context.temp_allocator); error != "" {
		return
	}
	has_digit_geometry :: proc(source: []Rig_Bone, index: int, anatomy: ^Rig_Anatomy) -> bool {
		if is_finger_bone(source[index].role) {
			return rig_anatomy_has(anatomy, source[index].role)
		}
		if !strings.has_prefix(source[index].role, "Reference:") {
			return true
		}
		any_child, any_found := false, false
		for b in source {
			if b.parent == index && is_finger_bone(b.role) {
				any_child = true
				if rig_anatomy_has(anatomy, b.role) {
					any_found = true
				}
			}
		}
		return !any_child || any_found
	}
	for bone, i in source {
		if anchor, ok := rig_anatomy_find(anatomy, bone.role); ok {
			bones[i].position = anchor.position
		} else {
			bones[i].position = rig_reference_warp_map(&warp, bone.position, i)
		}
		bones[i].deform = bone.deform && has_digit_geometry(source, i, anatomy)
	}
	swing := make([]quaternion128, len(bones), context.temp_allocator)
	for i in 0 ..< len(bones) {
		parent := source[i].parent
		swing[i] = parent >= 0 ? swing[parent] : 1
		if child := reference_aim(source, i); child >= 0 {
			swing[i] = reference_swing(source[child].position - source[i].position, bones[child].position - bones[i].position)
		}
		bones[i].rotation = rig_q_normalize_raw(rig_q_mul(swing[i], source[i].rotation))
	}
	rig = new(Rig_Generated)
	rig^ = {profile = profile, bones = bones, anatomy = anatomy}
	// Keep the hierarchy for modular heads, but don't seed absent facial
	// features into the neck or torso.
	if anatomy.open_collar {
		for &bone, i in rig.bones {
			if bone.role != "Head" && rig_reference_owner(rig, i) == "Head" {
				bone.deform = false
			}
		}
	}
	return rig, ""
}

// SkeletonSolver.CreateSkeleton.
rig_skeleton_solver_create :: proc(anatomy: ^Rig_Anatomy, profile: ^Rig_Profile, allocator := context.allocator) -> (rig: ^Rig_Generated, error: string) {
	if e := rig_profile_validate(profile); e != "" {
		return nil, e
	}
	if profile.reference != nil {
		return rig_reference_fitting_create(anatomy, profile, allocator)
	}
	context.allocator = allocator
	bones := make([dynamic]Rig_Bone, 0, len(profile.bones))
	ids := make(map[string]int, len(profile.bones), context.temp_allocator)
	for definition in profile.bones {
		p, found := rig_anatomy_find(anatomy, definition.role)
		if !found {
			placement, has_placement := definition.placement.?
			start, has_start := rig_anatomy_find(anatomy, placement.start_role)
			end, has_end := rig_anatomy_find(anatomy, placement.end_role)
			if has_placement && has_start && has_end {
				p = {definition.role, rig_lerp(start.position, end.position, placement.fraction), min(start.confidence, end.confidence), false}
			} else {
				if definition.required {
					return nil, strings.concatenate({"Missing required landmark: ", definition.role})
				}
				continue
			}
		}
		parent := -1
		if definition.parent != "" {
			parent = ids[definition.parent] or_else -1
			if parent < 0 {
				if !definition.required {
					continue
				}
				return nil, "Required bone parent is missing."
			}
		}
		child_role := ""
		for b in profile.bones {
			if b.parent == definition.role && rig_anatomy_has(anatomy, b.role) {
				child_role = b.role
				break
			}
		}
		aim: [3]f32
		if child_role == "" {
			aim = parent < 0 ? [3]f32{0, 1, 0} : p.position - bones[parent].position
		} else {
			aim = rig_anatomy_get(anatomy, child_role) - p.position
		}
		if child_role == "" {
			if terminal, ok := rig_geometry_anatomical_end(anatomy, definition.role).?; ok {
				aim = terminal - p.position
			}
		}
		hand_frame: Maybe(Rig_Hand_Frame)
		if strings.has_prefix(definition.role, "Hand.") || is_finger_bone(definition.role) {
			hand_frame = anatomy.hands[strings.has_suffix(definition.role, ".L") ? .L : .R]
		}
		normal: Maybe([3]f32)
		if frame, ok := hand_frame.?; ok {
			normal = frame.normal
			if strings.has_prefix(definition.role, "Hand.") {
				aim = frame.forward
			}
		}
		if rig_length_sq(aim) < 1e-8 {
			aim = {0, 1, 0}
		}
		ids[definition.role] = len(bones)
		append(&bones, Rig_Bone{definition.role, definition.name, parent, p.position, rig_skeleton_frame(aim, definition.aim_axis, definition.roll, normal), definition.deform, false})
	}
	rig = new(Rig_Generated)
	rig^ = {profile = profile, bones = bones[:], anatomy = anatomy}
	return rig, ""
}

@(private = "file")
copy_weights :: proc(w: Rig_Weights, allocator := context.allocator) -> Rig_Weights {
	out := make(Rig_Weights, len(w), allocator)
	for part, p in w {
		out[p] = make([][]Rig_Influence, len(part), allocator)
		for row, v in part {
			out[p][v] = slice.clone(row, allocator)
		}
	}
	return out
}

@(private = "file")
stress_folds :: proc(r: Rig_Validation_Report) -> int {
	n := 0
	for t in r.stress_tests {
		n += t.reversed_triangles
	}
	return n
}

// SkeletonSolver.Fit: the rig of a character for a profile, validated and
// repaired, the stock skin copied onto the limb joints of a reference rig.
rig_skeleton_solver_fit :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, profile: ^Rig_Profile, allocator := context.allocator) -> (rig: ^Rig_Generated, error: string) {
	context.allocator = allocator
	if rig, error = fit_with_hand_prior(character, anatomy, profile); error != "" {
		return
	}
	rig.report = rig_torso_weight_repair_improve(character, rig, rig.report)
	rig.report = rig_trunk_skinning_improve(character, rig, rig.report)
	cranial := rig_head_weight_repair_improve(character, rig)
	solved := cranial
	if cranial == rig {
		solved = rig_seam_weight_repair_improve(character, rig_joint_coverage_improve(character, rig))
	}
	transferred, kept := rig_skin_transfer_apply(character, solved)
	return rig_joint_blend_apply(character, transferred, kept), ""
}

@(private = "file")
fit_with_hand_prior :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, profile: ^Rig_Profile) -> (rig: ^Rig_Generated, error: string) {
	changes := make([dynamic]Rig_Landmark, 0, 8, context.temp_allocator)
	for p in anatomy.geometric_hand_points {
		current, ok := rig_anatomy_find(anatomy, p.role)
		if ok && !current.corrected && current.position != p.position {
			append(&changes, p)
		}
	}
	if len(changes) == 0 {
		return fit_geometry(character, anatomy, profile)
	}
	geometry := rig_anatomy_copy(anatomy)
	for p in changes {
		rig_anatomy_put(geometry, p)
	}
	clear(&geometry.geometric_hand_points)
	baseline: ^Rig_Generated
	if baseline, error = fit_geometry(character, geometry, profile); error != "" {
		return
	}
	proposal: ^Rig_Generated
	if proposal, error = rig_skeleton_solver_create(anatomy, profile); error != "" {
		return
	}
	proposal.weights = copy_weights(baseline.weights)
	proposal.report = rig_validator_validate_and_repair(character, proposal)
	if accept_hand_prior(proposal, baseline) {
		return proposal, ""
	}
	if !rig_report_passed(baseline.report) {
		if proposal, error = fit_geometry(character, anatomy, profile); error != "" {
			return
		}
		if accept_hand_prior(proposal, baseline) {
			return proposal, ""
		}
	}
	for p in changes {
		side, _ := rig_role_side(p.role)
		if report, ok := &baseline.anatomy.hand_refinements[side].?; ok {
			report.status = "Geometry retained after deformation validation"
			report.adjusted_joints = 0
		}
	}
	return baseline, ""
}

@(private = "file")
expected_poses :: proc(rig: ^Rig_Generated) -> []string {
	return rig_expected_poses(rig_deformation_poses(), rig_roles(rig))
}

@(private = "file")
accept_hand_prior :: proc(candidate, baseline: ^Rig_Generated) -> bool {
	expected := expected_poses(candidate)
	if !rig_report_passed(candidate.report) || !rig_weight_repair_has_complete_evidence(candidate.report, expected) {
		return false
	}
	for t in candidate.report.stress_tests {
		if t.maximum_stretch > 4 || t.minimum_area_ratio < 0.025 {
			return false
		}
	}
	if !rig_report_passed(baseline.report) {
		return true
	}
	if !rig_weight_repair_has_complete_evidence(baseline.report, expected) {
		return false
	}
	for t, i in candidate.report.stress_tests {
		if i >= len(baseline.report.stress_tests) {
			break
		}
		b := baseline.report.stress_tests[i]
		if !(t.pose == b.pose && t.reversed_triangles <= b.reversed_triangles && t.reversed_area_fraction <= b.reversed_area_fraction + 1e-7) {
			return false
		}
	}
	return true
}

// The heat candidates of a fit, solved on first use.
@(private = "file")
Heat_Candidates :: struct {
	character:  ^Rig_Character,
	rig:        ^Rig_Generated,
	trunk:      ^Rig_Trunk_Region,
	solved:     bool,
	candidates: []Rig_Weights,
	error:      string,
	// Where the candidates live: the fit's scratch heap.
	allocator:  runtime.Allocator,
}

@(private = "file")
heat_candidates :: proc(h: ^Heat_Candidates) -> ([]Rig_Weights, string) {
	if !h.solved {
		h.solved = true
		h.candidates, h.error = rig_heat_skinning_candidates(h.character, h.rig, false, h.trunk, allocator = h.allocator)
	}
	return h.candidates, h.error
}

@(private = "file")
heat_first :: proc(data: rawptr) -> (weights: Rig_Weights, ok: bool) {
	h := (^Heat_Candidates)(data)
	candidates, error := heat_candidates(h)
	if error != "" || len(candidates) == 0 {
		return nil, false
	}
	return copy_weights(candidates[0]), true
}

@(private = "file")
fit_geometry :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, profile: ^Rig_Profile) -> (rig: ^Rig_Generated, error: string) {
	if rig, error = rig_skeleton_solver_create(anatomy, profile); error != "" {
		return
	}
	// The envelope fields and heat candidates are only needed until the
	// skinning is chosen.
	fit_scratch: Rig_Scratch
	scratch := rig_scratch_open(&fit_scratch)
	skinning := rig_skinning_cache_make(character, scratch)
	validation := rig_validation_geometry_make(character)
	if rig.weights, error = rig_skinning_solve(character, rig, skinning); error != "" {
		rig_skinning_cache_release(skinning)
		rig_scratch_close(&fit_scratch)
		return
	}
	heat := Heat_Candidates{character = character, rig = rig, allocator = scratch}
	rig.report = rig_validator_validate_and_repair(character, rig, validation)
	heat.trunk = skinning.trunk
	rig.report = rig_finger_weight_repair_improve(character, rig, rig.report, heat_first, &heat)
	repaired := rig.weights
	failed := try_skinning_candidates(character, rig, skinning, &heat, validation)
	if raw_data(rig.weights) != raw_data(repaired) {
		rig.report = rig_finger_weight_repair_improve(character, rig, rig.report, heat_first, &heat)
	}
	rig_skinning_cache_release(skinning)
	rig_scratch_close(&fit_scratch)
	source := rig_report_passed(rig.report) || failed == nil ? rig : failed
	refined := rig_joint_weight_repair_improve(character, source, validation)
	return rig_report_passed(refined.report) ? refined : rig, ""
}

@(private = "file")
try_skinning_candidates :: proc(character: ^Rig_Character, rig: ^Rig_Generated, skinning: ^Rig_Skinning_Cache, heat: ^Heat_Candidates, validation: ^Rig_Validation_Geometry) -> ^Rig_Generated {
	all_flat := true
	for t in rig.report.stress_tests {
		if t.reversed_triangles != 0 {
			all_flat = false
		}
	}
	if rig_report_passed(rig.report) && all_flat {
		return nil
	}
	for issue in rig.report.issues {
		if issue.error && issue.code != "deformation" && issue.code != "weight-region" {
			return nil
		}
	}
	best_weights := rig.weights
	best_cloned := false
	best_report := rig.report
	initially_passed := rig_report_passed(best_report)
	expected := expected_poses(rig)
	failed: ^Rig_Generated
	failure_score := math.INF_F64
	Candidate_Kind :: enum {
		Heat,
		Envelope,
	}
	Step :: struct {
		kind:               Candidate_Kind,
		locality, regions:  bool,
	}
	steps := make([dynamic]Step, 0, 5, context.temp_allocator)
	if initially_passed {
		append(&steps, Step{kind = .Heat})
	}
	append(&steps, Step{.Envelope, true, false}, Step{.Envelope, false, true}, Step{.Envelope, true, true})
	if !initially_passed {
		append(&steps, Step{kind = .Heat})
	}
	// The candidates are validated and repaired up to three at once (one on
	// a dense mesh), each on a scratch heap, then judged in the library's
	// order: the outcome is that of trying them in turn, and what stops the
	// library stops here (the rest of that wave is dropped).
	trials_at_once := rig_trials_at_once(character)
	Trial :: struct {
		scratch: Rig_Scratch,
		rig:     Rig_Generated,
		report:  Rig_Validation_Report,
		// Not a trial: the heat step's error, added to the best report at
		// this point of the order.
		error:   string,
	}
	Wave :: struct {
		character:  ^Rig_Character,
		validation: ^Rig_Validation_Geometry,
		trials:     [dynamic]Trial,
	}
	wave := Wave{character, validation, make([dynamic]Trial, 0, trials_at_once + 1, context.temp_allocator)}
	next_step := 0
	heat_list: []Rig_Weights
	next_heat := 0
	add_trial :: proc(trials: ^[dynamic]Trial, rig: ^Rig_Generated) -> ^Trial {
		append(trials, Trial{rig = rig^})
		t := &trials[len(trials) - 1]
		rig_scratch_open(&t.scratch)
		return t
	}
	run: for {
		clear(&wave.trials)
		trial_count := 0
		for trial_count < trials_at_once {
			if next_heat < len(heat_list) {
				t := add_trial(&wave.trials, rig)
				t.rig.weights = copy_weights(heat_list[next_heat], rig_scratch_allocator(&t.scratch))
				next_heat += 1
				trial_count += 1
				continue
			}
			if next_step == len(steps) {
				break
			}
			step := steps[next_step]
			next_step += 1
			switch step.kind {
			case .Heat:
				candidates, error := heat_candidates(heat)
				if error != "" {
					append(&wave.trials, Trial{error = error})
				}
				heat_list = candidates
				next_heat = 0
			case .Envelope:
				t := add_trial(&wave.trials, rig)
				error: string
				t.rig.weights, error = rig_skinning_solve(character, rig, skinning, step.locality, step.regions, rig_scratch_allocator(&t.scratch))
				if error != "" {
					rig_scratch_close(&t.scratch)
					pop(&wave.trials)
					continue
				}
				trial_count += 1
			}
		}
		if len(wave.trials) == 0 {
			break
		}
		rig_concurrently(len(wave.trials), &wave, proc(data: rawptr, i: int) {
			w := (^Wave)(data)
			t := &w.trials[i]
			if t.error == "" {
				context.allocator = rig_scratch_allocator(&t.scratch)
				t.report = rig_validator_validate_and_repair(w.character, &t.rig, w.validation)
			}
		})
		stop := false
		for &t in wave.trials {
			if stop {
				break
			}
			if t.error != "" {
				append(&best_report.issues, Rig_Validation_Issue{code = "skinning-candidate", message = strings.clone(t.error)})
				continue
			}
			candidate := t.report
			if !rig_report_passed(candidate) && rig_weight_repair_has_complete_evidence(candidate, expected) {
				score: f64 = 0
				for s in candidate.stress_tests {
					score += f64(max(0, s.maximum_stretch / 4 - 1) + max(0, 1 - s.minimum_area_ratio / 0.025))
				}
				if score < failure_score {
					failure_score = score
					f := new(Rig_Generated)
					f^ = {profile = rig.profile, bones = slice.clone(rig.bones), weights = rig_weights_clone(t.rig.weights), report = rig_report_clone(candidate)}
					if rig.anatomy != nil {
						f.anatomy = rig_anatomy_copy(rig.anatomy)
					}
					failed = f
				}
			}
			if !rig_skeleton_solver_better_skinning(candidate, best_report, expected) {
				continue
			}
			if best_cloned {
				rig_weights_free(best_weights)
			}
			best_weights = rig_weights_clone(t.rig.weights)
			best_cloned = true
			best_report = rig_report_clone(candidate)
			best_report.repair_passes += 1
			stop = true
			for s in candidate.stress_tests {
				if s.reversed_triangles != 0 {
					stop = false
				}
			}
		}
		for &t in wave.trials {
			rig_scratch_close(&t.scratch)
		}
		if stop {
			break run
		}
	}
	rig.weights = best_weights
	rig.report = best_report
	return failed
}

// SkeletonSolver.BetterSkinning: a candidate that passes with complete
// evidence and folds less in every pose.
rig_skeleton_solver_better_skinning :: proc(candidate, current: Rig_Validation_Report, expected: []string) -> bool {
	if !rig_report_passed(candidate) || !rig_weight_repair_has_complete_evidence(candidate, expected) {
		return false
	}
	for t in candidate.stress_tests {
		if t.maximum_stretch > 4 || t.minimum_area_ratio < 0.025 {
			return false
		}
	}
	if !rig_report_passed(current) {
		return true
	}
	if !rig_weight_repair_has_complete_evidence(current, expected) {
		return false
	}
	if len(candidate.stress_tests) != len(current.stress_tests) {
		return false
	}
	for t, i in candidate.stress_tests {
		if t.pose != current.stress_tests[i].pose {
			return false
		}
	}
	for t, i in candidate.stress_tests {
		c := current.stress_tests[i]
		if !(t.reversed_triangles <= c.reversed_triangles && t.reversed_area_fraction <= c.reversed_area_fraction + 1e-7) {
			return false
		}
	}
	return stress_folds(candidate) < stress_folds(current)
}
