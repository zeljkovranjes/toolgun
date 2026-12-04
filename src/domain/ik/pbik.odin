// A port of Unreal Engine 5's Full Body IK (PBIK, Engine/Plugins/Experimental/
// FullBodyIK/Source/PBIK): a position-based solver that treats each bone between
// the effectors and the solver root as a rigid body, ties the bodies together
// with joint constraints (with per-axis limits) and pulls them with pin
// constraints at the effectors, after a gross root "pre-pull" and per-chain
// "pull chain" pass. Settings, defaults and the order of every pass are Epic's.
//
// Stateless between calls: each solve starts from the pose it is given. The
// scratch holds every buffer, sized once by pbik_scratch_init; the topology
// (bodies and constraints) is rebuilt in place only when the effector bones or
// the root change, so a solve never allocates.
package ik

import "core:math"
import "core:mem"

import "../../formats/model"

Skeleton :: model.Skeleton
Transform :: model.Transform

// One IK goal on a bone, in model space.
Effector :: struct {
	bone:             int,
	position:         [3]f32,
	rotation:         quaternion128,
	// 0..1: blend from the bone's input position (0) to position (1).
	position_alpha:   f32,
	// 0..1: blend from the bone's input rotation (0) to rotation (1). The
	// bone ends with exactly this rotation (Unreal's Pin Rotation of 1).
	rotation_alpha:   f32,
	// 0..1: how hard the effector pulls; at 0 its chain only resists other effectors.
	strength_alpha:   f32,
	// 0..1: how much the whole chain is pre-rotated and stretched towards the goal.
	pull_chain_alpha: f32,
	// Bones up the hierarchy in this effector's chain; 0 stops at the nearest
	// branch or other effector. Chains with a depth get settings.sub_iterations.
	chain_depth:      int,
}

// An effector with Unreal's defaults: every alpha at 1, automatic chain depth.
effector :: proc "contextless" (bone: int, position: [3]f32, rotation: quaternion128) -> Effector {
	return {bone = bone, position = position, rotation = rotation, position_alpha = 1, rotation_alpha = 1, strength_alpha = 1, pull_chain_alpha = 1}
}

Limit_Type :: enum u8 {
	Free,
	// Clamped between min and max (degrees), relative to the rest pose.
	Limited,
	// No rotation about this axis away from the rest pose.
	Locked,
}

Axis_Limit :: struct {
	type:     Limit_Type,
	// Degrees: min in -180..0, max in 0..180.
	min, max: f32,
}

// Per-bone settings, as Unreal's FPBIKBoneSetting.
Bone_Settings :: struct {
	// 0..1: resistance to rotating; at 1 the bone keeps its input rotation.
	rotation_stiffness:   f32,
	// 0..1: resistance to moving; at 1 the bone keeps its input position.
	position_stiffness:   f32,
	// About the bone's own x, y and z axes.
	limits:               [3]Axis_Limit,
	use_preferred_angles: bool,
	// Local Euler angles in degrees (x roll, y pitch, z yaw) the bone turns
	// towards when its chain is squashed.
	preferred_angles:     [3]f32,
}

Root_Behavior :: enum u8 {
	// Move and turn the whole body by the effectors' average motion first.
	Pre_Pull,
	// Lock the root bone to its input transform.
	Pin_To_Input,
	// Treat the root like any other bone.
	Free,
}

Root_Pre_Pull :: struct {
	// 0..1: how much of the effectors' best-fit rotation turns the whole body.
	rotation_alpha:      f32,
	// 0..1 per axis (x, y, z) of that rotation's Euler angles.
	rotation_axis_alpha: [3]f32,
	// 0..1: how much of the effectors' mean offset moves the whole body.
	position_alpha:      f32,
	// 0..1 per axis of that offset.
	position_axis_alpha: [3]f32,
}

Pbik_Settings :: struct {
	// Constraint iterations per solve.
	iterations:              int,
	// Iterations over the chains of effectors with a chain_depth, before the main ones.
	sub_iterations:          int,
	// Global mass multiplier: higher is stiffer and needs more iterations.
	mass_multiplier:         f32,
	// Let bones lengthen to reach goals.
	allow_stretch:           bool,
	root_behavior:           Root_Behavior,
	pre_pull:                Root_Pre_Pull,
	// 0..1: multiplies every effector's pull_chain_alpha.
	global_pull_chain_alpha: f32,
	// Degrees a body may turn per constraint step.
	max_angle:               f32,
	// 1..2: pushes each correction past its target to converge faster.
	over_relaxation:         f32,
	// The solver root bone: only it and its descendants move.
	root:                    int,
	// Per-bone settings indexed by bone; empty for the defaults on every bone.
	bones:                   []Bone_Settings,
	// Not in Unreal, whose solve can stop centimetres short of a goal: FABRIK
	// iterations (Aristidou 2011) per effector chain after the solve that land
	// every full-strength effector on its goal, or straighten its chain towards
	// a goal out of reach. Chains with a limited, locked or fully stiff bone
	// are left as the solve leaves them. 0 for Unreal's result alone.
	finish_iterations:       int,
	// Finishing stops once an effector is this close to its goal, as a
	// fraction of its chain's length.
	finish_tolerance:        f32,
}

// Unreal's FPBIKSolverSettings defaults, rooted at bone 0, with the exact finish on.
PBIK_SETTINGS_DEFAULT :: Pbik_Settings {
	iterations              = 20,
	mass_multiplier         = 1,
	root_behavior           = .Pre_Pull,
	pre_pull                = {rotation_axis_alpha = {1, 1, 1}, position_alpha = 1, position_axis_alpha = {1, 1, 1}},
	global_pull_chain_alpha = 1,
	max_angle               = 30,
	over_relaxation         = 1.3,
	finish_iterations       = 16,
	finish_tolerance        = 1e-5,
}

// Every buffer of a solve, sized for a skeleton by pbik_scratch_init.
Pbik_Scratch :: struct {
	allocator:     mem.Allocator,
	capacity:      int,
	// The topology the buffers below describe; rebuilt when any differs.
	built:         bool,
	built_bones:   rawptr,
	built_count:   int,
	built_root:    int,
	built_keys:    []i32,
	built_keys_n:  int,
	// Per bone.
	bone_flags:    []Bone_Flags,
	bone_body:     []i32,
	bone_effector: []i32,
	bone_length:   []f32,
	local_pos:     [][3]f32,
	local_rot:     []quaternion128,
	// Rest pose rotations in model space: joint limits are measured from them.
	rest_rot:      []quaternion128,
	// Solved children of each bone, as a compressed list.
	child_start:   []i32,
	child_list:    []i32,
	// Leaf to root.
	bodies:        []Body,
	body_count:    int,
	joints:        []Joint,
	joint_count:   int,
	effectors:     []Effector_State,
	effector_n:    int,
	has_sub_chain: bool,
	// The exact finish: effectors parents first, one chain's bones and joint
	// positions, and the rigid motion of every bone it moved (current when
	// moved_mark matches moved_stamp).
	finish_order:  []i32,
	chain:         []i32,
	chain_pos:     [][3]f32,
	chain_len:     []f32,
	moved_rot:     []quaternion128,
	moved_shift:   [][3]f32,
	moved_mark:    []u32,
	moved_stamp:   u32,
	// Skeleton units to centimetres (Unreal's solver is tuned in centimetres)
	// and its square, which rotation pushes scale by.
	cm_per_unit:   f32,
	push_scale:    f32,
}

@(private)
Bone_Flag :: enum u8 {
	In_Branch,
	Solved,
	Sub_Root,
}
@(private)
Bone_Flags :: bit_set[Bone_Flag;u8]

// A rigid body (Unreal's FRigidBody) on a bone between an effector and the root,
// centred between the bone and its solved children.
@(private)
Body :: struct {
	position:         [3]f32,
	bone_local:       [3]f32,
	rotation:         quaternion128,
	initial_rotation: quaternion128,
	inv_mass:         f32,
	bone:             i32,
	parent:           i32,
	effector:         i32,
	depth:            i32,
	locked_by_sub:    bool,
	in_sub_chain:     bool,
	settings:         Bone_Settings,
}

// A ball joint (with optional limits) holding child body b to parent body a at b's bone.
@(private)
Joint :: struct {
	pin_a, pin_b: [3]f32,
	axis_rest:    [3][3]f32,
	a, b:         i32,
}

// An effector with its pin constraint and chain.
@(private)
Effector_State :: struct {
	using goal:     Effector,
	position_orig:  [3]f32,
	position_final: [3]f32,
	rotation_orig:  quaternion128,
	rotation_final: quaternion128,
	pin_local:      [3]f32,
	dist_input:     f32,
	dist_along:     f32,
	body:           i32,
	chain_root:     i32,
}

// Sizes the scratch for skeletons of up to bone_count bones and effectors.
pbik_scratch_init :: proc(scratch: ^Pbik_Scratch, bone_count: int, allocator := context.allocator) {
	n := bone_count
	scratch^ = {
		allocator     = allocator,
		capacity      = n,
		built_keys    = make([]i32, n, allocator),
		bone_flags    = make([]Bone_Flags, n, allocator),
		bone_body     = make([]i32, n, allocator),
		bone_effector = make([]i32, n, allocator),
		bone_length   = make([]f32, n, allocator),
		local_pos     = make([][3]f32, n, allocator),
		local_rot     = make([]quaternion128, n, allocator),
		rest_rot      = make([]quaternion128, n, allocator),
		child_start   = make([]i32, n + 1, allocator),
		child_list    = make([]i32, n, allocator),
		bodies        = make([]Body, n, allocator),
		joints        = make([]Joint, n, allocator),
		effectors     = make([]Effector_State, n, allocator),
		finish_order  = make([]i32, n, allocator),
		chain         = make([]i32, n, allocator),
		chain_pos     = make([][3]f32, n, allocator),
		chain_len     = make([]f32, n, allocator),
		moved_rot     = make([]quaternion128, n, allocator),
		moved_shift   = make([][3]f32, n, allocator),
		moved_mark    = make([]u32, n, allocator),
	}
}

pbik_scratch_destroy :: proc(scratch: ^Pbik_Scratch) {
	a := scratch.allocator
	delete(scratch.built_keys, a)
	delete(scratch.bone_flags, a)
	delete(scratch.bone_body, a)
	delete(scratch.bone_effector, a)
	delete(scratch.bone_length, a)
	delete(scratch.local_pos, a)
	delete(scratch.local_rot, a)
	delete(scratch.rest_rot, a)
	delete(scratch.child_start, a)
	delete(scratch.child_list, a)
	delete(scratch.bodies, a)
	delete(scratch.joints, a)
	delete(scratch.effectors, a)
	delete(scratch.finish_order, a)
	delete(scratch.chain, a)
	delete(scratch.chain_pos, a)
	delete(scratch.chain_len, a)
	delete(scratch.moved_rot, a)
	delete(scratch.moved_shift, a)
	delete(scratch.moved_mark, a)
	scratch^ = {}
}

// Solves pose (model-space transforms of every bone, parents before children)
// in place towards the effectors. Only the root's descendants move; scales pass
// through. False, with the pose untouched, when the skeleton outgrows the
// scratch, the root is out of range or an effector is not under the root. No
// effectors leave the pose as it is.
pbik_solve :: proc(skeleton: ^Skeleton, pose: []Transform, effectors: []Effector, settings: Pbik_Settings, scratch: ^Pbik_Scratch) -> bool {
	n := len(skeleton.bones)
	if n > scratch.capacity || len(pose) < n || len(effectors) > scratch.capacity || settings.root < 0 || settings.root >= n {
		return false
	}
	if len(effectors) == 0 {
		return true
	}
	if !topology_matches(scratch, skeleton, effectors, settings.root) {
		if !build_topology(scratch, skeleton, effectors, settings.root) {
			return false
		}
	}
	s := scratch
	root := i32(settings.root)
	bones := skeleton.bones
	s.cm_per_unit = skeleton.unit_meters > 0 ? skeleton.unit_meters * 100 : 1
	s.push_scale = s.cm_per_unit * s.cm_per_unit

	// FBone::UpdateFromInputs: input local transforms and lengths.
	for i in 0 ..< n {
		parent := bones[i].parent
		if .In_Branch not_in s.bone_flags[i] || parent < 0 {
			continue
		}
		parent_inv := conj(pose[parent].rotation)
		s.local_pos[i] = qrotate(parent_inv, pose[i].translation - pose[parent].translation)
		s.local_rot[i] = parent_inv * pose[i].rotation
		s.bone_length[i] = length3(s.local_pos[i])
	}

	// FRigidBody::UpdateFromInputs.
	for &body in s.bodies[:s.body_count] {
		bone := body.bone
		centroid := pose[bone].translation
		mass: f32 = 0
		for c in s.child_list[s.child_start[bone]:s.child_start[bone + 1]] {
			centroid += pose[c].translation
			mass += length3(pose[bone].translation - pose[c].translation)
		}
		centroid *= 1 / f32(s.child_start[bone + 1] - s.child_start[bone] + 1)
		rotation := pose[bone].rotation
		body.position = centroid
		body.rotation = rotation
		body.initial_rotation = rotation
		body.bone_local = qunrotate(rotation, pose[bone].translation - centroid)
		body.inv_mass = 1 / max(0.5, mass * s.cm_per_unit * settings.mass_multiplier * 100)
		body.settings = {}
		if int(bone) < len(settings.bones) {
			body.settings = settings.bones[bone]
		}
	}
	root_body := &s.bodies[s.bone_body[root]]
	if settings.root_behavior == .Pin_To_Input {
		root_body.inv_mass = 0
	}

	// Chain states (FEffector::UpdateChainStates), then the effectors' inputs.
	s.has_sub_chain = false
	for &body in s.bodies[:s.body_count] {
		body.in_sub_chain = false
		body.locked_by_sub = false
	}
	for &e, k in s.effectors[:s.effector_n] {
		e.goal = effectors[k]
		if e.chain_depth > 0 {
			s.has_sub_chain = true
		}
		update_chain_state(s, skeleton, &e, root)
		e.position_orig = pose[e.bone].translation
		e.rotation_orig = pose[e.bone].rotation
	}
	pinned_root := abs(root_body.inv_mass) <= SMALL_NUMBER
	for &e in s.effectors[:s.effector_n] {
		e.position_final = e.position_orig + (e.position - e.position_orig) * e.position_alpha
		e.rotation_final = slerp(e.rotation_orig, e.rotation, e.rotation_alpha)
		if pinned_root && !settings.allow_stretch {
			// Clamp to the reach of the bones so a pinned root never sees extreme forces.
			reach: f32 = 0
			for b := i32(e.bone); b != root; b = i32(bones[b].parent) {
				reach += s.bone_length[b]
			}
			root_position := pose[root].translation
			e.position_final = root_position + clamped_to_max_size(e.position_final - root_position, reach)
		}
		e.dist_input = 0
		e.dist_along = 0
		if e.chain_root >= 0 {
			chain_root := &s.bodies[e.chain_root]
			start := chain_root.effector >= 0 ? s.effectors[chain_root.effector].position_orig : chain_root.position
			e.dist_input = length3(start - pose[e.bone].translation)
			for b := i32(e.bone); b >= 0 && s.bone_body[b] != e.chain_root; b = i32(bones[b].parent) {
				e.dist_along += s.bone_length[b]
			}
		}
		// FPinConstraint::UpdateFromInputs.
		pin_body := &s.bodies[e.body]
		e.pin_local = qunrotate(pin_body.rotation, pose[e.bone].translation - pin_body.position)
	}

	// FJointConstraint::UpdateFromInputs.
	for &j in s.joints[:s.joint_count] {
		a, b := &s.bodies[j.a], &s.bodies[j.b]
		pin := pose[b.bone].translation
		j.pin_a = qunrotate(a.rotation, pin - a.position)
		j.pin_b = qunrotate(b.rotation, pin - b.position)
	}

	apply_root_pre_pull(s, settings)
	apply_preferred_angles(s, skeleton)
	apply_pull_chain_alpha(s, skeleton, settings.global_pull_chain_alpha)
	if s.has_sub_chain && settings.sub_iterations > 0 {
		for &body in s.bodies[:s.body_count] {
			body.locked_by_sub = !body.in_sub_chain
		}
		for i in 0 ..< settings.sub_iterations {
			constraint_pass(s, settings, i, settings.sub_iterations)
		}
		for &body in s.bodies[:s.body_count] {
			body.locked_by_sub = false
		}
	}
	for i in 0 ..< settings.iterations {
		constraint_pass(s, settings, i, settings.iterations)
	}

	// FPBIKSolver::UpdateBonesFromBodies, root to leaf.
	for i in 0 ..< n {
		flags := s.bone_flags[i]
		if .In_Branch not_in flags {
			continue
		}
		parent := bones[i].parent
		if .Solved not_in flags && parent >= 0 {
			pose[i].translation = pose[parent].translation + qrotate(pose[parent].rotation, s.local_pos[i])
			pose[i].rotation = qnormalize(pose[parent].rotation * s.local_rot[i])
			continue
		}
		if body := s.bone_body[i]; body >= 0 {
			b := &s.bodies[body]
			rotation := qnormalize(b.rotation)
			pose[i].translation = b.position + qrotate(rotation, b.bone_local)
			pose[i].rotation = rotation
		}
		if k := s.bone_effector[i]; k >= 0 {
			e := &s.effectors[k]
			if s.bone_body[i] < 0 {
				pose[i].translation = parent >= 0 ? pose[parent].translation + qrotate(pose[parent].rotation, s.local_pos[i]) : e.position_final
			}
			pose[i].rotation = e.rotation_final
		}
	}
	finish_chains(s, skeleton, pose, settings)
	return true
}

@(private)
topology_matches :: proc(s: ^Pbik_Scratch, skeleton: ^Skeleton, effectors: []Effector, root: int) -> bool {
	if !s.built || s.built_bones != raw_data(skeleton.bones) || s.built_count != len(skeleton.bones) || s.built_root != root || s.built_keys_n != len(effectors) {
		return false
	}
	for e, k in effectors {
		if s.built_keys[k] != i32(e.bone) {
			return false
		}
	}
	return true
}

// FPBIKSolver::InitBones, InitBodies and InitConstraints into the scratch's buffers.
@(private)
build_topology :: proc(s: ^Pbik_Scratch, skeleton: ^Skeleton, effectors: []Effector, root_bone: int) -> bool {
	s.built = false
	bones := skeleton.bones
	n := len(bones)
	root := i32(root_bone)

	for bone, i in bones {
		s.rest_rot[i] = bone.parent < 0 ? bone.rest.rotation : s.rest_rot[bone.parent] * bone.rest.rotation
		flags: Bone_Flags
		if i32(i) == root || (bone.parent >= 0 && .In_Branch in s.bone_flags[bone.parent]) {
			flags += {.In_Branch}
		}
		s.bone_flags[i] = flags
		s.bone_body[i] = -1
		s.bone_effector[i] = -1
	}
	for e, k in effectors {
		if e.bone < 0 || e.bone >= n || .In_Branch not_in s.bone_flags[e.bone] {
			return false
		}
		s.bone_effector[e.bone] = i32(k)
		for b := i32(e.bone);; b = i32(bones[b].parent) {
			s.bone_flags[b] += {.Solved}
			if b == root {
				break
			}
		}
	}

	// Solved children, as a compressed list.
	for i in 0 ..= n {
		s.child_start[i] = 0
	}
	for bone, i in bones {
		if .Solved in s.bone_flags[i] && bone.parent >= 0 && i32(i) != root {
			s.child_start[bone.parent + 1] += 1
		}
	}
	for i in 0 ..< n {
		s.child_start[i + 1] += s.child_start[i]
	}
	for i in 0 ..< n {
		s.bone_length[i] = 0 // used below as a fill cursor
	}
	for bone, i in bones {
		if .Solved in s.bone_flags[i] && bone.parent >= 0 && i32(i) != root {
			cursor := &s.bone_length[bone.parent]
			s.child_list[s.child_start[bone.parent] + i32(cursor^)] = i32(i)
			cursor^ += 1
		}
	}
	for i in 0 ..< n {
		children := s.child_start[i + 1] - s.child_start[i]
		if children > 1 || i32(i) == root || s.bone_effector[i] >= 0 {
			s.bone_flags[i] += {.Sub_Root}
		}
	}

	// A body on every bone from each effector's parent up to the root.
	s.body_count = 0
	for e in effectors {
		next := i32(e.bone)
		for {
			body_bone := next == root ? next : i32(bones[next].parent)
			if s.bone_body[body_bone] < 0 {
				depth: i32 = 0
				for b := body_bone; b != root; b = i32(bones[b].parent) {
					depth += 1
				}
				s.bone_body[body_bone] = 0
				s.bodies[s.body_count] = {bone = body_bone, depth = depth}
				s.body_count += 1
			}
			next = body_bone
			if next == root {
				break
			}
		}
	}
	// Leaf to root (deepest first; ties by bone), then link bones and parents.
	bodies := s.bodies[:s.body_count]
	for i in 1 ..< len(bodies) {
		item := bodies[i]
		j := i
		for j > 0 && (bodies[j - 1].depth < item.depth || (bodies[j - 1].depth == item.depth && bodies[j - 1].bone > item.bone)) {
			bodies[j] = bodies[j - 1]
			j -= 1
		}
		bodies[j] = item
	}
	for &body, i in bodies {
		s.bone_body[body.bone] = i32(i)
		body.effector = -1
	}
	for &body in bodies {
		parent := bones[body.bone].parent
		body.parent = body.bone != root && parent >= 0 ? s.bone_body[parent] : -1
	}

	// Pins first (their pull is what the joints then resolve), then joints leaf to root.
	s.effector_n = len(effectors)
	for e, k in effectors {
		body_bone := i32(e.bone) == root ? i32(e.bone) : i32(bones[e.bone].parent)
		body := s.bone_body[body_bone]
		s.effectors[k] = {goal = e, body = body, chain_root = -1}
		s.bodies[body].effector = i32(k)
	}
	// Effectors parents first, so finishing a chain carries the effectors below it.
	for k in 0 ..< s.effector_n {
		item := i32(k)
		j := k
		for j > 0 && effectors[s.finish_order[j - 1]].bone > effectors[item].bone {
			s.finish_order[j] = s.finish_order[j - 1]
			j -= 1
		}
		s.finish_order[j] = item
	}
	s.joint_count = 0
	for body, i in bodies {
		if body.parent < 0 {
			continue
		}
		rest := s.rest_rot[body.bone]
		s.joints[s.joint_count] = {
			a = body.parent,
			b = i32(i),
			axis_rest = {qrotate(rest, {1, 0, 0}), qrotate(rest, {0, 1, 0}), qrotate(rest, {0, 0, 1})},
		}
		s.joint_count += 1
	}

	s.built = true
	s.built_bones = raw_data(bones)
	s.built_count = n
	s.built_root = root_bone
	s.built_keys_n = len(effectors)
	for e, k in effectors {
		s.built_keys[k] = i32(e.bone)
	}
	return true
}

// FEffector::UpdateChainStates: the chain runs up to the nearest branch,
// effector or root, or chain_depth bones when set.
@(private)
update_chain_state :: proc(s: ^Pbik_Scratch, skeleton: ^Skeleton, e: ^Effector_State, root: i32) {
	bones := skeleton.bones
	e.chain_root = -1
	child := i32(e.bone)
	parent := i32(bones[child].parent)
	for depth := 1; parent >= 0; depth += 1 {
		flags := s.bone_flags[parent]
		if .Solved not_in flags {
			break // only when the effector is on the solver root
		}
		at_any_root := .Sub_Root in flags || parent == root
		at_chain_root := e.chain_depth > 0 ? depth > e.chain_depth || at_any_root : at_any_root
		if at_chain_root {
			e.chain_root = s.bone_body[child]
			break
		}
		s.bodies[s.bone_body[parent]].in_sub_chain = true
		child = parent
		parent = i32(bones[parent].parent)
	}
}

// FPBIKSolver::ApplyRootPrePull: moves and turns every body with the root by the
// effectors' best-fit motion (shape matching, Müller 2005; rotation by Müller 2016).
@(private)
apply_root_pre_pull :: proc(s: ^Pbik_Scratch, settings: Pbik_Settings) {
	if settings.root_behavior != .Pre_Pull {
		return
	}
	effectors := s.effectors[:s.effector_n]
	initial_centroid, current_centroid: [3]f32
	for e in effectors {
		initial_centroid += e.position_orig
		current_centroid += e.position_final
	}
	inv_count := 1 / f32(len(effectors))
	initial_centroid *= inv_count
	current_centroid *= inv_count

	rotation_offset: quaternion128 = 1
	if len(effectors) > 1 {
		// Rows of the 3x3 deformation gradient: sum of P Qᵀ.
		dx, dy, dz: [3]f32
		for e in effectors {
			p := safe_normal(e.position_orig - initial_centroid)
			q := safe_normal(e.position_final - current_centroid)
			dx += p.x * q
			dy += p.y * q
			dz += p.z * q
		}
		for _ in 0 ..< 50 {
			c0 := qrotate(rotation_offset, {1, 0, 0})
			c1 := qrotate(rotation_offset, {0, 1, 0})
			c2 := qrotate(rotation_offset, {0, 0, 1})
			omega := cross3(c0, dx) + cross3(c1, dy) + cross3(c2, dz)
			omega *= 1 / (abs(dot3(c0, dx) + dot3(c1, dy) + dot3(c2, dz)) + SMALL_NUMBER)
			w := length3(omega)
			if w < SMALL_NUMBER {
				break
			}
			rotation_offset = qnormalize(axis_angle(omega * (1 / w), w) * rotation_offset)
		}
	}

	pre := settings.pre_pull
	position_offset := (current_centroid - initial_centroid) * pre.position_axis_alpha * pre.position_alpha
	euler := quat_to_rotator(rotation_offset) * pre.rotation_axis_alpha
	final_rotation := qnormalize(fast_lerp(1, rotator_to_quat(euler), pre.rotation_alpha))

	root_body := &s.bodies[s.bone_body[s.built_root]]
	root_position := root_body.position
	root_inv := conj(root_body.rotation)
	new_root_position := root_position + position_offset
	new_root_rotation := final_rotation * root_body.rotation
	for &body in s.bodies[:s.body_count] {
		local_position := qrotate(root_inv, body.position - root_position)
		local_rotation := root_inv * body.rotation
		body.position = new_root_position + qrotate(new_root_rotation, local_position)
		body.rotation = new_root_rotation * local_rotation
	}
}

// FEffector::ApplyPreferredAngles for every effector, then the stretch it
// causes removed (FPBIKSolver::ApplyPreferredAngles).
@(private)
apply_preferred_angles :: proc(s: ^Pbik_Scratch, skeleton: ^Skeleton) {
	bones := skeleton.bones
	turned := false
	for e in s.effectors[:s.effector_n] {
		if e.chain_root < 0 || e.dist_input <= SMALL_NUMBER {
			continue
		}
		chain_root := &s.bodies[e.chain_root]
		start := chain_root.effector >= 0 ? s.effectors[chain_root.effector].position_final : chain_root.position
		dist := length3(start - e.position_final)
		if dist >= e.dist_input {
			continue // stretched
		}
		// The squash, eased (CircularEaseOut).
		squash := (e.dist_input - dist) / e.dist_input
		squash = math.sqrt(1 - (squash - 1) * (squash - 1))
		if abs(squash) <= SMALL_NUMBER {
			continue
		}
		for b := i32(bones[e.bone].parent); b >= 0 && (.Solved in s.bone_flags[b]); b = i32(bones[b].parent) {
			body := &s.bodies[s.bone_body[b]]
			if body.settings.use_preferred_angles {
				current_local := body.rotation
				initial_local := body.initial_rotation
				if body.parent >= 0 {
					parent := &s.bodies[body.parent]
					current_local = conj(parent.rotation) * body.rotation
					initial_local = conj(parent.initial_rotation) * body.initial_rotation
				}
				from_input := quat_to_rotator(current_local * conj(initial_local))
				preferred := Rotator(body.settings.preferred_angles) * squash
				delta: Rotator
				for axis in 0 ..< 3 {
					// Turn towards the preferred angle unless already bent past it.
					if abs(preferred[axis]) > SMALL_NUMBER && abs(preferred[axis]) > abs(from_input[axis]) {
						delta[axis] = preferred[axis] - from_input[axis]
					}
				}
				body.rotation = qnormalize(body.rotation * rotator_to_quat(delta))
				turned = true
			}
			if s.bone_body[b] == e.chain_root {
				break
			}
		}
	}
	if !turned {
		return // nothing turned, so no stretch to remove
	}
	for k := s.joint_count - 1; k >= 0; k -= 1 {
		joint_remove_stretch(s, &s.joints[k], 1)
	}
}

// FPBIKSolver::ApplyPullChainAlpha: turns and stretches each effector's chain
// as a whole towards its goal.
@(private)
apply_pull_chain_alpha :: proc(s: ^Pbik_Scratch, skeleton: ^Skeleton, global_alpha: f32) {
	if abs(global_alpha) <= SMALL_NUMBER {
		return
	}
	bones := skeleton.bones
	for &e in s.effectors[:s.effector_n] {
		if e.chain_root < 0 || e.dist_along < SMALL_NUMBER || e.pull_chain_alpha < SMALL_NUMBER {
			continue
		}
		chain_root := &s.bodies[e.chain_root]
		chain_start := chain_root.position + qrotate(chain_root.rotation, chain_root.bone_local)
		if chain_root.effector >= 0 {
			root_effector := &s.effectors[chain_root.effector]
			chain_start += root_effector.position_final - root_effector.position_orig
		}
		pin_body := &s.bodies[e.body]
		current_dir, current_len := direction_and_length(pin_body.position + qrotate(pin_body.rotation, e.pin_local) - chain_start)
		new_dir, new_len := direction_and_length(e.position_final - chain_start)
		alpha := e.pull_chain_alpha * e.strength_alpha * global_alpha
		delta_rotation := qnormalize(fast_lerp(1, find_between_normals(current_dir, new_dir), alpha))
		delta_position := new_dir * ((new_len - current_len) * alpha)

		inv_chain_length := 1 / e.dist_along
		// Unreal starts the falloff at the effector bone, one bone below the
		// first body it moves; kept as is.
		dist_from_effector: f32 = 0
		walker := i32(e.bone)
		for b := i32(bones[e.bone].parent); b >= 0; b = i32(bones[b].parent) {
			body_index := s.bone_body[b]
			body := &s.bodies[body_index]
			if !position_locked(body) {
				body.position = chain_start + qrotate(delta_rotation, body.position - chain_start)
				body.position += delta_position * (1 - dist_from_effector * inv_chain_length)
			}
			if !rotation_locked(body) {
				body.rotation = delta_rotation * body.rotation
			}
			if body_index == e.chain_root {
				break
			}
			dist_from_effector += s.bone_length[walker]
			walker = b
		}
	}
}

// One iteration: pins and joints, exact limits on the last one, then stretch
// removed root to leaf, growing to full over the first half of the iterations.
@(private)
constraint_pass :: proc(s: ^Pbik_Scratch, settings: Pbik_Settings, iteration, iterations: int) {
	for &e in s.effectors[:s.effector_n] {
		pin_solve(s, &e, settings)
	}
	for &j in s.joints[:s.joint_count] {
		joint_solve(s, &j, settings)
	}
	if iteration == iterations - 1 {
		for k := s.joint_count - 1; k >= 0; k -= 1 {
			j := &s.joints[k]
			if !s.bodies[j.b].locked_by_sub {
				joint_limits(s, j, settings, true)
			}
		}
	}
	if !settings.allow_stretch {
		amount := min(1, f32(iteration + 1) / (f32(iterations) / 2))
		for k := s.joint_count - 1; k >= 0; k -= 1 {
			joint_remove_stretch(s, &s.joints[k], amount)
		}
	}
}

@(private)
position_locked :: #force_inline proc "contextless" (b: ^Body) -> bool {
	return b.locked_by_sub || b.inv_mass <= SMALL_NUMBER || abs(b.settings.position_stiffness - 1) <= SMALL_NUMBER
}

@(private)
rotation_locked :: #force_inline proc "contextless" (b: ^Body) -> bool {
	return b.locked_by_sub || b.inv_mass <= SMALL_NUMBER || abs(b.settings.rotation_stiffness - 1) <= SMALL_NUMBER
}

// FRigidBody::ApplyPushToRotateBody (equation 8 of "Detailed Rigid Body
// Simulation with Extended Position Based Dynamics").
@(private)
push_to_rotate :: #force_inline proc(s: ^Pbik_Scratch, b: ^Body, push, offset: [3]f32, settings: Pbik_Settings) {
	if rotation_locked(b) {
		return
	}
	lambda := b.inv_mass * (1 - b.settings.rotation_stiffness) * settings.over_relaxation * s.push_scale
	omega := lambda * cross3(offset, push)
	apply_rotation_delta(b, quat(omega.x, omega.y, omega.z, 0), settings)
}

@(private)
apply_position_delta :: #force_inline proc "contextless" (b: ^Body, delta: [3]f32, settings: Pbik_Settings) {
	if position_locked(b) {
		return
	}
	b.position += delta * ((1 - b.settings.position_stiffness) * settings.over_relaxation)
}

// FRigidBody::ApplyRotationDelta, clamped to max_angle per step.
@(private)
apply_rotation_delta :: #force_inline proc "contextless" (b: ^Body, delta: quaternion128, settings: Pbik_Settings) {
	if rotation_locked(b) {
		return
	}
	clamped := delta
	max_phi := settings.max_angle * (math.PI / 180)
	if phi := qsize(delta); phi > max_phi {
		clamped = qscale(delta, max_phi / phi)
	}
	b.rotation += qscale(clamped * b.rotation, 0.5)
}

// FPinConstraint::Solve: pull the effector's pin point on its body to the goal.
@(private)
pin_solve :: proc(s: ^Pbik_Scratch, e: ^Effector_State, settings: Pbik_Settings) {
	if e.strength_alpha <= KINDA_SMALL_NUMBER {
		return
	}
	b := &s.bodies[e.body]
	offset := qrotate(b.rotation, e.pin_local)
	correction := (e.position_final - (b.position + offset)) * e.strength_alpha
	push_to_rotate(s, b, correction, offset, settings)
	// Applied in full, ignoring position stiffness, so the pin converges.
	offset = qrotate(b.rotation, e.pin_local)
	correction = (e.position_final - (b.position + offset)) * e.strength_alpha
	b.position += correction * settings.over_relaxation
}

// FJointConstraint::Solve.
@(private)
joint_solve :: proc(s: ^Pbik_Scratch, j: ^Joint, settings: Pbik_Settings) {
	a, b := &s.bodies[j.a], &s.bodies[j.b]
	if a.locked_by_sub && b.locked_by_sub {
		return
	}
	w := a.inv_mass + b.inv_mass
	if abs(w) <= SMALL_NUMBER {
		return
	}
	offset_a := qrotate(a.rotation, j.pin_a)
	offset_b := qrotate(b.rotation, j.pin_b)
	correction := (b.position + offset_b) - (a.position + offset_a)
	direction, length := direction_and_length(correction)
	correct := direction * (length / w)
	correct_a := correct * a.inv_mass
	correct_b := -correct * b.inv_mass
	push_to_rotate(s, a, correct_a, offset_a, settings)
	push_to_rotate(s, b, correct_b, offset_b, settings)
	joint_limits(s, j, settings, false)
	apply_position_delta(a, correct_a, settings)
	apply_position_delta(b, correct_b, settings)
	a.rotation = qnormalize(a.rotation)
	b.rotation = qnormalize(b.rotation)
}

// FJointConstraint::RemoveStretch: move b so its pin point meets a's.
@(private)
joint_remove_stretch :: #force_inline proc "contextless" (s: ^Pbik_Scratch, j: ^Joint, percent: f32) {
	a, b := &s.bodies[j.a], &s.bodies[j.b]
	on_a := a.position + qrotate(a.rotation, j.pin_a)
	on_b := b.position + qrotate(b.rotation, j.pin_b)
	b.position -= (on_b - on_a) * percent
}

// The joint's axes, measured from the rest pose and turned by each body's
// motion since the input (FJointConstraint's XA..ZB and the projections).
@(private)
Joint_Axes :: struct {
	a, b: [3][3]f32,
}

@(private)
joint_axes :: #force_inline proc "contextless" (s: ^Pbik_Scratch, j: ^Joint) -> (axes: Joint_Axes) {
	a, b := &s.bodies[j.a], &s.bodies[j.b]
	rot_a := a.rotation * conj(a.initial_rotation)
	rot_b := b.rotation * conj(b.initial_rotation)
	for axis in 0 ..< 3 {
		axes.a[axis] = qrotate(rot_a, j.axis_rest[axis])
		axes.b[axis] = qrotate(rot_b, j.axis_rest[axis])
	}
	return
}

// FJointConstraint::UpdateJointLimits: fixed, hinge and min/max limits on b's
// rotation relative to a; exact in the final pass, a correction otherwise.
@(private)
joint_limits :: proc(s: ^Pbik_Scratch, j: ^Joint, settings: Pbik_Settings, final: bool) {
	a, b := &s.bodies[j.a], &s.bodies[j.b]
	limits := b.settings.limits
	if limits[0].type == .Free && limits[1].type == .Free && limits[2].type == .Free {
		return
	}
	LOCK_THRESHOLD :: 2 // degrees
	locked, limited: [3]bool
	for &l, axis in limits {
		if l.max < l.min {
			l.max = l.min + 1
		}
		locked[axis] = l.type == .Locked || (l.type == .Limited && l.max - l.min < LOCK_THRESHOLD)
		limited[axis] = l.type == .Limited && !locked[axis]
	}

	if locked[0] && locked[1] && locked[2] {
		// Fixed: b keeps its rest offset from a.
		orig_offset := a.initial_rotation * conj(b.initial_rotation)
		current_offset := a.rotation * conj(b.rotation)
		delta := orig_offset * conj(current_offset)
		if final {
			b.rotation = conj(delta) * b.rotation
			return
		}
		rotation_correction(a, b, quat(delta.x, delta.y, delta.z, 0), settings)
		return
	}

	// Locked on two axes: a hinge about the third.
	for axis in 0 ..< 3 {
		if !locked[axis] && locked[(axis + 1) % 3] && locked[(axis + 2) % 3] {
			axes := joint_axes(s, j)
			rotate_to_align(a, b, axes.a[axis], axes.b[axis], settings, final)
			break
		}
	}

	if !(limited[0] || limited[1] || limited[2]) {
		return
	}
	axes := joint_axes(s, j)
	xa, ya, za := axes.a[0], axes.a[1], axes.a[2]
	yb, zb := axes.b[1], axes.b[2]
	zb_on_x := safe_normal(zb - xa * dot3(zb, xa))
	zb_on_y := safe_normal(zb - ya * dot3(zb, ya))
	yb_on_z := safe_normal(yb - za * dot3(yb, za))
	if limited[0] {
		angle := signed_angle(za, zb_on_x, xa)
		rotate_within_limits(a, b, limits[0], angle, xa, zb_on_x, za, settings, final)
	}
	if limited[1] {
		angle := -signed_angle(za, zb_on_y, ya)
		rotate_within_limits(a, b, limits[1], angle, -ya, zb_on_y, za, settings, final)
	}
	if limited[2] {
		angle := signed_angle(ya, yb_on_z, za)
		rotate_within_limits(a, b, limits[2], angle, za, yb_on_z, ya, settings, final)
	}
}

@(private)
signed_angle :: #force_inline proc "contextless" (from, to, axis: [3]f32) -> f32 {
	angle := acos_clamped(dot3(from, to)) * (180 / math.PI)
	return dot3(cross3(from, to), axis) >= 0 ? angle : -angle
}

@(private)
rotate_within_limits :: proc(a, b: ^Body, limit: Axis_Limit, angle: f32, axis, current, reference: [3]f32, settings: Pbik_Settings, final: bool) {
	if angle >= limit.min && angle <= limit.max {
		return
	}
	target := angle < limit.min ? limit.min : limit.max
	target_vec := qrotate(axis_angle(axis, target * (math.PI / 180)), reference)
	rotate_to_align(a, b, target_vec, current, settings, final)
}

@(private)
rotate_to_align :: proc(a, b: ^Body, axis_a, axis_b: [3]f32, settings: Pbik_Settings, final: bool) {
	if final {
		b.rotation = find_between_vectors(axis_b, axis_a) * b.rotation
		return
	}
	axis, magnitude := direction_and_length(cross3(axis_a, axis_b))
	effective_inv_mass := dot3(axis, axis)
	if effective_inv_mass < KINDA_SMALL_NUMBER {
		return
	}
	push := axis * (magnitude / effective_inv_mass)
	rotation_correction(a, b, quat(push.x, push.y, push.z, 0), settings)
}

// FJointConstraint::ApplyRotationCorrection: turn a by delta and b against it.
@(private)
rotation_correction :: #force_inline proc "contextless" (a, b: ^Body, delta: quaternion128, settings: Pbik_Settings) {
	apply_rotation_delta(a, qscale(delta, 1 - a.settings.rotation_stiffness), settings)
	apply_rotation_delta(b, qscale(delta, -(1 - b.settings.rotation_stiffness)), settings)
}

// Not in Unreal: lands each full-strength effector on its goal with FABRIK
// (Aristidou 2011) along its chain (the chain root's position held), turns each
// chain bone by the swing from its old direction to its new one and carries
// every bone below along rigidly. Bone lengths and twist are kept.
@(private)
finish_chains :: proc(s: ^Pbik_Scratch, skeleton: ^Skeleton, pose: []Transform, settings: Pbik_Settings) {
	if settings.finish_iterations <= 0 {
		return
	}
	bones := skeleton.bones
	effectors: for k in s.finish_order[:s.effector_n] {
		e := &s.effectors[k]
		if e.chain_root < 0 || e.strength_alpha < 1 || s.bone_effector[e.bone] != k {
			continue
		}
		top := s.bodies[e.chain_root].bone
		joints := 0
		for b := i32(e.bone);; b = i32(bones[b].parent) {
			s.chain[joints] = b
			joints += 1
			if b == top {
				break
			}
		}
		if joints < 2 {
			continue
		}
		chain := s.chain[:joints]
		// Top (held) first.
		for i in 0 ..< joints / 2 {
			chain[i], chain[joints - 1 - i] = chain[joints - 1 - i], chain[i]
		}
		for b in chain[:joints - 1] {
			body := &s.bodies[s.bone_body[b]]
			l := body.settings.limits
			if l[0].type != .Free || l[1].type != .Free || l[2].type != .Free || rotation_locked(body) {
				continue effectors
			}
		}
		pos := s.chain_pos[:joints]
		lengths := s.chain_len[:joints - 1]
		total: f32 = 0
		for b, i in chain {
			pos[i] = pose[b].translation
		}
		for i in 0 ..< joints - 1 {
			lengths[i] = length3(pos[i + 1] - pos[i])
			total += lengths[i]
		}
		target := e.position_final
		tolerance := settings.finish_tolerance * total
		if length3(pos[joints - 1] - target) <= tolerance {
			continue
		}
		origin := pos[0]
		if length3(target - origin) >= total {
			// Out of reach: straight towards the goal.
			toward := safe_normal(target - origin)
			for i in 1 ..< joints {
				pos[i] = pos[i - 1] + toward * lengths[i - 1]
			}
		} else {
			for _ in 0 ..< settings.finish_iterations {
				pos[joints - 1] = target
				for i := joints - 2; i >= 0; i -= 1 {
					pos[i] = pos[i + 1] + safe_normal(pos[i] - pos[i + 1]) * lengths[i]
				}
				pos[0] = origin
				for i in 1 ..< joints {
					pos[i] = pos[i - 1] + safe_normal(pos[i] - pos[i - 1]) * lengths[i - 1]
				}
				if length3(pos[joints - 1] - target) <= tolerance {
					break
				}
			}
		}

		s.moved_stamp += 1
		stamp := s.moved_stamp
		for b, i in chain {
			old := pose[b]
			rotation := old.rotation
			if i < joints - 1 {
				swing := find_between_vectors(pose[chain[i + 1]].translation - old.translation, pos[i + 1] - pos[i])
				rotation = qnormalize(swing * old.rotation)
			}
			delta := rotation * conj(old.rotation)
			s.moved_rot[b] = delta
			s.moved_shift[b] = pos[i] - qrotate(delta, old.translation)
			s.moved_mark[b] = stamp
			pose[b].translation = pos[i]
			pose[b].rotation = rotation
		}
		for i in int(top) + 1 ..< len(bones) {
			parent := bones[i].parent
			if parent < 0 || s.moved_mark[parent] != stamp || s.moved_mark[i] == stamp {
				continue
			}
			delta, shift := s.moved_rot[parent], s.moved_shift[parent]
			pose[i].translation = qrotate(delta, pose[i].translation) + shift
			pose[i].rotation = qnormalize(delta * pose[i].rotation)
			s.moved_rot[i] = delta
			s.moved_shift[i] = shift
			s.moved_mark[i] = stamp
		}
	}
}
