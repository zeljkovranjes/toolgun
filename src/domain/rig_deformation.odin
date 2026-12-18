// Stress poses and linear-blend skinning (Validation/Deformation.cs,
// Rigging/RigPosePreview.cs, Rigging/RigPoseEditing.cs). Canonical anatomy is
// +X left, +Y up and +Z toward the toes.
package domain

import "core:c/libc"
import "base:runtime"
import "core:math"
import "core:strings"

Rig_Pose_Axis_Space :: enum u8 {
	World,
	Bone_Bend,
	Bone_Twist,
	Bone_Normal,
}

// One joint turned by a pose (StressJoint).
Rig_Stress_Joint :: struct {
	role:       string,
	axis:       [3]f32,
	degrees:    f32,
	axis_space: Rig_Pose_Axis_Space,
}

// A pose a rig is bent into to test its skin (StressPose). combined is the
// library's AdditionalJoints != null: such a pose applies when any of its
// joints turns, the others when their role exists.
Rig_Stress_Pose :: struct {
	name:       string,
	role:       string,
	axis:       [3]f32,
	degrees:    f32,
	axis_space: Rig_Pose_Axis_Space,
	additional: []Rig_Stress_Joint,
	combined:   bool,
}

// Per-bone joint rotations a pose sets (the library's role dictionary).
Rig_Joint_Rotations :: struct {
	rotation: []quaternion128,
	set:      []bool,
}

// Bone transforms in a pose: model-space positions and rotations.
Rig_Bone_Transforms :: struct {
	positions: [][3]f32,
	rotations: []quaternion128,
}

@(private = "file")
UNIT_X :: [3]f32{1, 0, 0}
@(private = "file")
UNIT_Y :: [3]f32{0, 1, 0}
@(private = "file")
UNIT_Z :: [3]f32{0, 0, 1}

@(private = "file")
stress_poses: []Rig_Stress_Pose

// Deformation.Poses, in the library's order.
rig_deformation_poses :: proc() -> []Rig_Stress_Pose {
	return stress_poses
}

@(init, private = "file")
build_stress_poses :: proc "contextless" () {
	context = runtime.default_context()
	p := make([dynamic]Rig_Stress_Pose, 0, 40)
	add :: proc(p: ^[dynamic]Rig_Stress_Pose, name, role: string, axis: [3]f32, degrees: f32, space := Rig_Pose_Axis_Space.World) {
		append(p, Rig_Stress_Pose{name = name, role = role, axis = axis, degrees = degrees, axis_space = space})
	}
	add(&p, "Neutral", "Root", UNIT_Y, 0)
	add(&p, "Arm raise", "UpperArm.L", UNIT_Z, 75)
	add(&p, "Shoulder rotation", "UpperArm.R", UNIT_Y, 60)
	add(&p, "Elbow bend", "LowerArm.L", UNIT_Y, -100, .Bone_Bend)
	add(&p, "Elbow extension (extreme)", "LowerArm.L", UNIT_Y, 100, .Bone_Bend)
	add(&p, "Wrist rotation", "Hand.L", UNIT_X, 45, .Bone_Twist)
	add(&p, "Torso bend", "SpineLower", UNIT_X, 30)
	add(&p, "Head rotation", "Head", UNIT_Y, 55)
	add(&p, "Hip flexion", "UpperLeg.L", UNIT_X, -75)
	add(&p, "Hip extension (extreme)", "UpperLeg.L", UNIT_X, 75)
	add(&p, "Hip abduction", "UpperLeg.R", UNIT_Z, -40)
	add(&p, "Hip adduction", "UpperLeg.R", UNIT_Z, 40)
	add(&p, "Right hip flexion", "UpperLeg.R", UNIT_X, -75)
	add(&p, "Right hip extension (extreme)", "UpperLeg.R", UNIT_X, 75)
	add(&p, "Left hip abduction", "UpperLeg.L", UNIT_Z, 40)
	add(&p, "Left hip adduction", "UpperLeg.L", UNIT_Z, -40)
	add(&p, "Knee bend", "LowerLeg.L", UNIT_X, 100, .Bone_Bend)
	add(&p, "Knee extension (extreme)", "LowerLeg.L", UNIT_X, -100, .Bone_Bend)
	add(&p, "Ankle movement", "Foot.L", UNIT_X, 30)
	add(&p, "Finger curl", "Index1.L", UNIT_Z, 70, .Bone_Bend)
	add(&p, "Thumb movement", "Thumb1.L", UNIT_Y, 45, .Bone_Bend)
	add(&p, "Right finger curl", "Index1.R", UNIT_Z, -70, .Bone_Bend)
	add(&p, "Right thumb movement", "Thumb1.R", UNIT_Y, -45, .Bone_Bend)
	add(&p, "Thumb opposition", "Thumb1.L", UNIT_Z, 45, .Bone_Normal)
	add(&p, "Right thumb opposition", "Thumb1.R", UNIT_Z, -45, .Bone_Normal)
	for side in ([2]string{"L", "R"}) {
		sign: f32 = side == "L" ? 1 : -1
		joints := make([dynamic]Rig_Stress_Joint, 0, 12)
		for finger in ([4]string{"Index", "Middle", "Ring", "Pinky"}) {
			for j in ([3]struct {
					n: string,
					d: f32,
				}{{"1", 65}, {"2", 80}, {"3", 55}}) {
				append(&joints, Rig_Stress_Joint{role = concat_strings(finger, concat_strings(j.n, side == "L" ? ".L" : ".R", context.allocator), context.allocator), axis = UNIT_Z, degrees = j.d * sign, axis_space = .Bone_Bend})
			}
		}
		append(&p, Rig_Stress_Pose{name = side == "L" ? "Full finger curl" : "Right full finger curl", role = side == "L" ? "Hand.L" : "Hand.R", axis = UNIT_Z, degrees = 0, additional = joints[:], combined = true})
	}
	for side in ([2]string{"L", "R"}) {
		sign: f32 = side == "L" ? 1 : -1
		joints := make([]Rig_Stress_Joint, 2)
		joints[0] = {role = side == "L" ? "Thumb2.L" : "Thumb2.R", axis = UNIT_Y, degrees = 45 * sign, axis_space = .Bone_Bend}
		joints[1] = {role = side == "L" ? "Thumb3.L" : "Thumb3.R", axis = UNIT_Y, degrees = 40 * sign, axis_space = .Bone_Bend}
		append(&p, Rig_Stress_Pose{name = side == "L" ? "Thumb curl and opposition" : "Right thumb curl and opposition", role = side == "L" ? "Thumb1.L" : "Thumb1.R", axis = UNIT_Z, degrees = 30 * sign, axis_space = .Bone_Normal, additional = joints, combined = true})
	}
	add(&p, "Forearm twist", "LowerArm.L", UNIT_X, 75, .Bone_Twist)
	add(&p, "Right forearm twist", "LowerArm.R", UNIT_X, -75, .Bone_Twist)
	add(&p, "Torso twist", "SpineLower", UNIT_Y, 30)
	for side in ([2]string{"L", "R"}) {
		for finger in ([3]string{"Middle", "Ring", "Pinky"}) {
			lower := finger == "Middle" ? "middle" : finger == "Ring" ? "ring" : "pinky"
			name := side == "R" ? concat_strings(concat_strings("Right ", lower, context.allocator), " finger curl", context.allocator) : concat_strings(finger, " finger curl", context.allocator)
			role := concat_strings(finger, side == "L" ? "1.L" : "1.R", context.allocator)
			add(&p, name, role, UNIT_Z, side == "L" ? 70 : -70, .Bone_Bend)
		}
	}
	stress_poses = p[:]
}

// The joints a pose turns: its own, then its additional ones.
rig_deformation_joints :: proc(pose: Rig_Stress_Pose, allocator := context.temp_allocator) -> []Rig_Stress_Joint {
	out := make([]Rig_Stress_Joint, 1 + len(pose.additional), allocator)
	out[0] = {pose.role, pose.axis, pose.degrees, pose.axis_space}
	copy(out[1:], pose.additional)
	return out
}

// Deformation.IsApplicable: roles is the set of the rig's bone roles.
rig_deformation_is_applicable :: proc(pose: Rig_Stress_Pose, roles: map[string]bool) -> bool {
	if !pose.combined {
		return pose.role in roles
	}
	if pose.degrees != 0 && pose.role in roles {
		return true
	}
	for j in pose.additional {
		if j.degrees != 0 && j.role in roles {
			return true
		}
	}
	return false
}

// The rig's bone roles as a set.
rig_roles :: proc(rig: ^Rig_Generated, allocator := context.temp_allocator) -> map[string]bool {
	roles := make(map[string]bool, len(rig.bones), allocator)
	for b in rig.bones {
		roles[b.role] = true
	}
	return roles
}

// The bone with a role, or -1.
rig_bone_of_role :: proc(rig: ^Rig_Generated, role: string) -> int {
	for b, i in rig.bones {
		if b.role == role {
			return i
		}
	}
	return -1
}

@(private = "file")
definition_aim :: proc(profile: ^Rig_Profile, role: string) -> Rig_Axis {
	for d in profile.bones {
		if d.role == role {
			return d.aim_axis
		}
	}
	return .X
}

// Deformation.JointRotations.
rig_deformation_joint_rotations :: proc(rig: ^Rig_Generated, pose: Rig_Stress_Pose, allocator := context.allocator) -> Rig_Joint_Rotations {
	r := Rig_Joint_Rotations {
		rotation = make([]quaternion128, len(rig.bones), allocator),
		set      = make([]bool, len(rig.bones), allocator),
	}
	apply :: proc(rig: ^Rig_Generated, r: ^Rig_Joint_Rotations, s: Rig_Stress_Joint) {
		joint := rig_bone_of_role(rig, s.role)
		if joint < 0 {
			return
		}
		axis := s.axis
		if s.axis_space != .World {
			aim := definition_aim(rig.profile, s.role)
			local: [3]f32
			switch s.axis_space {
			case .Bone_Twist:
				local = aim == .Y ? UNIT_Y : aim == .Z ? UNIT_Z : UNIT_X
			case .Bone_Bend:
				local = aim == .Y ? UNIT_X : UNIT_Y
			case .Bone_Normal:
				local = aim == .Z ? UNIT_X : UNIT_Z
			case .World:
			}
			axis = rig_rotate(rig.bones[joint].rotation, local)
		}
		rotation := rig_q_axis_angle(axis, s.degrees * math.PI / 180)
		if r.set[joint] {
			r.rotation[joint] = rig_q_normalize_raw(rig_q_mul(r.rotation[joint], rotation))
		} else {
			r.rotation[joint] = rotation
			r.set[joint] = true
		}
	}
	apply(rig, &r, {pose.role, pose.axis, pose.degrees, pose.axis_space})
	for j in pose.additional {
		apply(rig, &r, j)
	}
	return r
}

// Human parents the helper to the lower segment. Citizen can put a
// twist bone between them. In either case the bend is at the same joint.
rig_joint_helper_parent :: proc(rig: ^Rig_Generated, helper: int) -> int {
	b := rig.bones[helper]
	if !b.deform || rig.profile == nil || rig.profile.reference == nil || !strings.has_prefix(b.role, "Reference:") {
		return -1
	}
	joint := b.parent
	for joint >= 0 && strings.has_prefix(rig.bones[joint].role, "Reference:") {
		joint = rig.bones[joint].parent
	}
	if joint < 0 || rig.bones[joint].parent < 0 || rig_distance_sq(b.position, rig.bones[joint].position) >= 1e-6 {
		return -1
	}
	switch b.name {
	case "arm_elbow_helper_L":
		return rig.bones[joint].role == "LowerArm.L" ? joint : -1
	case "arm_elbow_helper_R":
		return rig.bones[joint].role == "LowerArm.R" ? joint : -1
	case "leg_knee_helper_L":
		return rig.bones[joint].role == "LowerLeg.L" ? joint : -1
	case "leg_knee_helper_R":
		return rig.bones[joint].role == "LowerLeg.R" ? joint : -1
	}
	return -1
}

// Deformation.BoneTransforms: descendants inherit their parent's motion.
rig_deformation_bone_transforms :: proc(rig: ^Rig_Generated, joints: Rig_Joint_Rotations, allocator := context.allocator) -> Rig_Bone_Transforms {
	n := len(rig.bones)
	t := Rig_Bone_Transforms {
		positions = make([][3]f32, n, allocator),
		rotations = make([]quaternion128, n, allocator),
	}
	for b, i in rig.bones {
		inherited: quaternion128 = b.parent < 0 ? 1 : t.rotations[b.parent]
		t.positions[i] = b.parent < 0 ? b.position : t.positions[b.parent] + rig_rotate(inherited, b.position - rig.bones[b.parent].position)
		if joints.set != nil && joints.set[i] {
			t.rotations[i] = rig_q_normalize_raw(rig_q_mul(inherited, joints.rotation[i]))
		} else {
			t.rotations[i] = inherited
		}
		if parent := rig_joint_helper_parent(rig, i); parent >= 0 {
			t.rotations[i] = rig_q_normalize_raw(rig_q_slerp(t.rotations[rig.bones[parent].parent], t.rotations[parent], 0.5))
		}
	}
	return t
}

// A pose's transforms straight from its joints.
rig_deformation_pose_transforms :: proc(rig: ^Rig_Generated, pose: Rig_Stress_Pose, allocator := context.allocator) -> Rig_Bone_Transforms {
	joints := rig_deformation_joint_rotations(rig, pose, context.temp_allocator)
	return rig_deformation_bone_transforms(rig, joints, allocator)
}

// A bone's motion: posed = position + rotation applied to (bind_point - bind),
// in the library's order of operations (Vector3.Transform of the offset from
// the bone, then the posed position). A matrix form rounds differently, and
// repair trials compare gains and limits that one rounding step flips.
Rig_Bone_Motion :: struct {
	rotation: quaternion128,
	bind:     [3]f32,
	position: [3]f32,
}

rig_bone_motions :: proc(rig: ^Rig_Generated, positions: [][3]f32, rotations: []quaternion128, allocator := context.temp_allocator) -> []Rig_Bone_Motion {
	out := make([]Rig_Bone_Motion, len(rig.bones), allocator)
	for b, i in rig.bones {
		out[i] = {rotations[i], b.position, positions[i]}
	}
	return out
}

// One vertex skinned by its influences.
rig_skin_point :: #force_inline proc "contextless" (motions: []Rig_Bone_Motion, point: [3]f32, weights: []Rig_Influence) -> [3]f32 {
	p: [3]f32
	for w in weights {
		m := &motions[w.bone]
		p += (m.position + rig_rotate(m.rotation, point - m.bind)) * w.weight
	}
	return p
}

// Deformation.ApplyTransforms: skins every vertex into destination, on
// several threads for a large mesh.
rig_deformation_apply_transforms :: proc(character: ^Rig_Character, rig: ^Rig_Generated, positions: [][3]f32, rotations: []quaternion128, destination: [][][3]f32, workers := 1) {
	motions := rig_bone_motions(rig, positions, rotations)
	rig_skin_into(character, rig.weights, motions, destination, workers)
}

// Skins with given motions and weights; workers > 1 splits the vertices.
rig_skin_into :: proc(character: ^Rig_Character, weights: Rig_Weights, motions: []Rig_Bone_Motion, destination: [][][3]f32, workers := 1) {
	total := 0
	for m in character.meshes {
		total += len(m.vertices)
	}
	if workers <= 1 || total < 8192 {
		for mesh, part in character.meshes {
			dst := destination[part]
			w := weights[part]
			for v, i in mesh.vertices {
				dst[i] = rig_skin_point(motions, v, w[i])
			}
		}
		return
	}
	Job :: struct {
		character:   ^Rig_Character,
		weights:     Rig_Weights,
		motions:     []Rig_Bone_Motion,
		destination: [][][3]f32,
	}
	CHUNK :: 4096
	chunks := make([dynamic][3]int, 0, total / CHUNK + len(character.meshes), context.temp_allocator)
	for mesh, part in character.meshes {
		for start := 0; start < len(mesh.vertices); start += CHUNK {
			append(&chunks, [3]int{part, start, min(start + CHUNK, len(mesh.vertices))})
		}
	}
	Data :: struct {
		job:    Job,
		chunks: [][3]int,
	}
	data := Data{{character, weights, motions, destination}, chunks[:]}
	rig_parallel_for(len(chunks), workers, &data, proc(raw: rawptr, worker, item: int) {
		d := (^Data)(raw)
		c := d.chunks[item]
		src := d.job.character.meshes[c[0]].vertices
		dst := d.job.destination[c[0]]
		w := d.job.weights[c[0]]
		for i in c[1] ..< c[2] {
			dst[i] = rig_skin_point(d.job.motions, src[i], w[i])
		}
	})
}

// Deformation.ApplyRotations: new buffers in the pose.
rig_deformation_apply_rotations :: proc(character: ^Rig_Character, rig: ^Rig_Generated, joints: Rig_Joint_Rotations, allocator := context.allocator) -> [][][3]f32 {
	t := rig_deformation_bone_transforms(rig, joints, context.temp_allocator)
	result := make([][][3]f32, len(character.meshes), allocator)
	total := 0
	for m, i in character.meshes {
		result[i] = make([][3]f32, len(m.vertices), allocator)
		total += len(m.vertices)
	}
	rig_deformation_apply_transforms(character, rig, t.positions, t.rotations, result, rig_work_workers(total))
	return result
}

// ---- pose preview (RigPosePreview) --------------------------------------------------

// A joint rotation set by hand in the preview, on top of a pose.
Rig_Role_Rotation :: struct {
	role:     string,
	rotation: quaternion128,
}

// RigPosePreview.Rotations: the arms turned to a T pose (0 degrees down) or an
// A pose (30 or 45); Auto leaves the bind pose. Fails when an arm chain is
// missing or has no length.
rig_pose_preview_rotations :: proc(rig: ^Rig_Generated, pose: Rig_Character_Pose, allocator := context.allocator) -> (r: Rig_Joint_Rotations, error: string) {
	r = {
		rotation = make([]quaternion128, len(rig.bones), allocator),
		set      = make([]bool, len(rig.bones), allocator),
	}
	degrees: f32
	#partial switch pose {
	case .Auto:
		return r, ""
	case .T_Pose:
		degrees = 0
	case .A_Pose_1:
		degrees = 30
	case .A_Pose_2:
		degrees = 45
	case:
		return r, "Unsupported preview pose."
	}
	for side in ([2]struct {
			shoulder, elbow: string,
			sign:            f32,
		}{{"UpperArm.L", "LowerArm.L", 1}, {"UpperArm.R", "LowerArm.R", -1}}) {
		shoulder := rig_bone_of_role(rig, side.shoulder)
		elbow := rig_bone_of_role(rig, side.elbow)
		if shoulder < 0 || elbow < 0 {
			return r, "The rig needs both arm chains to preview this pose."
		}
		direction := rig.bones[elbow].position - rig.bones[shoulder].position
		if rig_length_sq(direction) < 1e-8 {
			return r, "An arm has no usable length."
		}
		direction = rig_normalize(direction)
		radians := degrees * math.PI / 180
		target := [3]f32{side.sign * libc.cos(radians), -libc.sin(radians), 0}
		axis := rig_cross(direction, target)
		dot := rig_clamp(rig_dot(direction, target), -1, 1)
		rotation := dot < -.99999 ? rig_q_axis_angle(UNIT_Z, math.PI) : rig_q_normalize_raw(rig_quat(axis.x, axis.y, axis.z, 1 + dot))
		r.rotation[shoulder] = rotation
		r.set[shoulder] = true
	}
	return r, ""
}

// The preview's rotations with hand-set joint rotations replacing the pose's.
rig_pose_preview_with :: proc(rig: ^Rig_Generated, pose: Rig_Character_Pose, overrides: []Rig_Role_Rotation, allocator := context.allocator) -> (r: Rig_Joint_Rotations, error: string) {
	r, error = rig_pose_preview_rotations(rig, pose, allocator)
	for o in overrides {
		if b := rig_bone_of_role(rig, o.role); b >= 0 {
			r.rotation[b] = o.rotation
			r.set[b] = true
		}
	}
	return
}

// RigPoseEditing.Rotate: a world-space drag of bone index from one direction
// to another, folded into the pose's joint rotation for that bone (in place).
rig_pose_editing_rotate :: proc(rig: ^Rig_Generated, joints: ^Rig_Joint_Rotations, index: int, from, to: [3]f32) {
	if !rig_finite(from) || !rig_finite(to) || rig_length_sq(from) < 1e-10 || rig_length_sq(to) < 1e-10 {
		return
	}
	a, b := rig_normalize(from), rig_normalize(to)
	dot := rig_clamp(rig_dot(a, b), -1, 1)
	if dot > 1 - 1e-7 {
		return
	}
	delta: quaternion128
	if dot < -1 + 1e-6 {
		basis := abs(a.x) < .8 ? UNIT_X : UNIT_Y
		delta = rig_q_axis_angle(rig_normalize(rig_cross(a, basis)), math.PI)
	} else {
		c := rig_cross(a, b)
		delta = rig_q_normalize_raw(rig_quat(c.x, c.y, c.z, 1 + dot))
	}
	t := rig_deformation_bone_transforms(rig, joints^, context.temp_allocator)
	parent := rig.bones[index].parent
	inherited: quaternion128 = parent < 0 ? 1 : t.rotations[parent]
	current: quaternion128 = joints.set[index] ? joints.rotation[index] : 1
	joints.rotation[index] = rig_q_normalize_raw(rig_q_mul(rig_q_mul(rig_q_mul(rig_q_inverse(inherited), delta), inherited), current))
	joints.set[index] = true
}
