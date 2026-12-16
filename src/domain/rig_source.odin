// A skinned import may already name its joints. Use the retarget presets
// for their positions only: the target skeleton and skin still come from
// the selected rig profile and go through the usual validation.
package domain

import "base:runtime"
import "core:c/libc"
import "core:math"

// Immutable after detection. In the same canonical world space as the mesh,
// shared by the wizard's copies and by subsequent rounds of detection.
Rig_Source_Pose :: struct {
	position: [Role][3]f32,
	fingers:  [Rig_Side]int,
}

@(private = "file")
SOURCE_ROLES := [Role]string {
	.Hips = "Pelvis", .Spine_1 = "SpineLower", .Spine_2 = "SpineMid", .Spine_3 = "Chest",
	.Neck = "Neck", .Head = "Head",
	.Clavicle_L = "Clavicle.L", .Upper_Arm_L = "UpperArm.L", .Forearm_L = "LowerArm.L", .Hand_L = "Hand.L",
	.Clavicle_R = "Clavicle.R", .Upper_Arm_R = "UpperArm.R", .Forearm_R = "LowerArm.R", .Hand_R = "Hand.R",
	.Thigh_L = "UpperLeg.L", .Calf_L = "LowerLeg.L", .Foot_L = "Foot.L", .Toe_L = "Toe.L",
	.Thigh_R = "UpperLeg.R", .Calf_R = "LowerLeg.R", .Foot_R = "Foot.R", .Toe_R = "Toe.R",
	.Thumb_1_L ..= .Pinky_3_R = "",
}

// Only named matches, not the structural guesses the retargeter can fill
// in for review. FBX object order need not be parent-first, so check the
// parent links before walking any chain. No transforms need reconstructing.
@(private)
rig_source_pose :: proc(c: ^Rig_Character, presets: []Preset, allocator := context.allocator) -> ^Rig_Source_Pose {
	bones := c.existing_bones
	if !c.has_existing_skin || len(bones) < int(LAST_CORE_ROLE) || len(presets) == 0 || rig_exact_active {
		return nil
	}
	skeleton := Skeleton{bones = make([]Bone, len(bones), context.temp_allocator)}
	for b, i in bones {
		if b.parent < -1 || b.parent >= len(bones) || !rig_finite(b.position) {
			return nil
		}
		skeleton.bones[i] = {name = b.name, parent = b.parent}
	}
	visited := make([]int, len(bones), context.temp_allocator)
	for _, i in bones {
		for j := i; j >= 0; j = bones[j].parent {
			if visited[j] == i + 1 {
				return nil
			}
			if visited[j] != 0 {
				break
			}
			visited[j] = i + 1
		}
	}
	best := -1
	mapping: Bone_Mapping
	for preset in presets {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		m := preset_mapping(preset, skeleton)
		// A two-joint spine can be interpolated. Never fill missing limbs,
		// the neck or the head with other nearby bones (hair, ears, etc.).
		if core_mapped(m) + int(m.bones[.Spine_2] < 0) != int(LAST_CORE_ROLE) + 1 || mapping_violations(m, skeleton) != 0 {
			continue
		}
		count := 0
		for index in m.bones {
			count += int(index >= 0)
		}
		if count > best {
			mapping, best = m, count
		}
	}
	if best < 0 {
		return nil
	}
	indices := &mapping.bones
	for pair in ([?][2]Role{{.Hips, .Spine_1}, {.Spine_1, .Spine_2}, {.Spine_2, .Spine_3}, {.Spine_1, .Clavicle_L}, {.Clavicle_L, .Upper_Arm_L}, {.Spine_1, .Clavicle_R}, {.Clavicle_R, .Upper_Arm_R}}) {
		a, b := indices[pair[0]], indices[pair[1]]
		if a >= 0 && b >= 0 && !is_ancestor(skeleton, a, b) {
			return nil
		}
	}
	pose := new(Rig_Source_Pose, allocator)
	for b, role in mapping.bones {
		if b >= 0 {
			pose.position[role] = bones[b].position
		}
	}
	if indices[.Spine_2] < 0 {
		pose.position[.Spine_2] = rig_lerp(pose.position[.Spine_1], pose.position[.Spine_3], .5)
	}
	// A partially named hand is not evidence for the digit count. Either
	// read intact chains in profile order or let geometry handle that hand.
	for side in Rig_Side {
		hand := indices[side == .L ? Role.Hand_L : Role.Hand_R]
		complete := true
		for roles, f in FINGER_ROLES {
			first := int(roles[int(side)])
			base := indices[Role(first)]
			middle := indices[Role(first + 1)]
			end := indices[Role(first + 2)]
			if base < 0 && middle < 0 && end < 0 {
				continue
			}
			if f != pose.fingers[side] || base < 0 || middle < 0 || end < 0 || !is_ancestor(skeleton, hand, base) || !is_ancestor(skeleton, base, middle) || !is_ancestor(skeleton, middle, end) {
				complete = false
				break
			}
			pose.fingers[side] += 1
		}
		if !complete || pose.fingers[side] < 3 {
			pose.fingers[side] = 0
		}
	}
	return pose
}

// Open seams can let the outside flood into a body part. In that case
// require the depth envelopes of at least five of the six views to agree.
@(private)
rig_source_on_body :: proc(a: ^Rig_Anatomy, point: [3]f32) -> bool {
	return rig_volume_contains(a.volume, point) || rig_views_agreement(a.views, point) >= .8
}

// The importer's upright/forward normalization has already turned the bones
// with the mesh. Reject a mirrored, sideways, posed or detached armature
// rather than swapping its sides or mixing two frames of reference.
@(private)
rig_source_supported :: proc(source: ^Rig_Source_Pose, a: ^Rig_Anatomy, bottom: f32) -> bool {
	p := &source.position
	h := a.height
	center := p[.Hips].x
	if p[.Head].y < bottom + .55 * h || p[.Head].y > bottom + h || abs(p[.Head].x - center) > .1 * h {
		return false
	}
	for role in Role.Hips ..= LAST_CORE_ROLE {
		if !rig_source_on_body(a, p[role]) {
			return false
		}
	}
	for role in Role.Spine_1 ..= Role.Head {
		if p[role].y <= p[Role(int(role) - 1)].y {
			return false
		}
	}
	for side in Rig_Side {
		sign: f32 = side == .L ? 1 : -1
		shoulder := p[side == .L ? Role.Upper_Arm_L : Role.Upper_Arm_R]
		elbow := p[side == .L ? Role.Forearm_L : Role.Forearm_R]
		wrist := p[side == .L ? Role.Hand_L : Role.Hand_R]
		hip := p[side == .L ? Role.Thigh_L : Role.Thigh_R]
		knee := p[side == .L ? Role.Calf_L : Role.Calf_R]
		ankle := p[side == .L ? Role.Foot_L : Role.Foot_R]
		toe := p[side == .L ? Role.Toe_L : Role.Toe_R]
		for q in ([?][3]f32{shoulder, elbow, wrist, hip, knee, ankle, toe}) {
			if (q.x - center) * sign < h * .01 {
				return false
			}
		}
		if shoulder.y <= hip.y || hip.y - knee.y < .06 * h || knee.y - ankle.y < .06 * h || ankle.y > bottom + .22 * h || toe.z < ankle.z - .01 * h {
			return false
		}
		if rig_distance(shoulder, elbow) < .04 * h || rig_distance(elbow, wrist) < .04 * h || rig_distance(ankle, toe) < .005 * h {
			return false
		}
	}
	return true
}

@(private)
rig_source_body :: proc(c: ^Rig_Character, a: ^Rig_Anatomy, bottom: f32, centerline: Maybe(f32)) {
	p := &a.source.position
	center := centerline.? or_else p[.Hips].x
	a.symmetry_plane_x = center
	rig_anatomy_set(a, "Root", {center, bottom, 0}, .9)
	for role in Role.Hips ..= LAST_CORE_ROLE {
		position := p[role]
		if role <= .Head {
			position.x += center - p[.Hips].x
		}
		rig_anatomy_set(a, SOURCE_ROLES[role], position, .95)
	}
	arm := p[.Hand_L] - p[.Upper_Arm_L]
	downward := libc.atan2(-arm.y, abs(arm.x)) * 180 / math.PI
	a.pose = downward < 15 ? .T_Pose : downward < 38 ? .A_Pose_1 : downward < 58 ? .A_Pose_2 : .Relaxed
	// Terminal points have no canonical source role. Keep them on the
	// mesh, not on arbitrary leaf helpers or the top of a headdress.
	head := rig_anatomy_get(a, "Head")
	for i in 1 ..< a.volume.ny {
		point := head + [3]f32{0, f32(i) * a.volume.cell_size, 0}
		if point.y >= bottom + a.height || !rig_volume_contains(a.volume, point) {
			break
		}
		a.head_end = point
	}
	for side in Rig_Side {
		if fit, ok := rig_foot_fitting_toe(c, a, side, a.height).?; ok {
			toe := p[side == .L ? Role.Toe_L : Role.Toe_R]
			if fit.end.z > toe.z && rig_volume_exterior_length(a.volume, toe, fit.end) == 0 {
				a.foot_ends[side] = fit.end
			}
		}
	}
}
