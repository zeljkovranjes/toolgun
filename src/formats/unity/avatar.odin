package unity

import "core:strconv"

// A humanoid Avatar as a built game keeps it (its AvatarConstant, which
// AssetRipper exports under m_Avatar): the human skeleton (m_Human's
// m_Skeleton and m_SkeletonPose), each node's axes (the rotations before and
// after its muscles, their signs and limits), which nodes the human bones and
// fingers are, the twist shares, the human scale, the bones' masses, and
// the transform path of every node (m_TOS by the nodes' m_ID).

HUMAN_BONE_COUNT :: 25
HAND_BONE_COUNT :: 15

Avatar_Axes :: struct {
	// Unity quaternions (x, y, z, w).
	pre_q:  [4]f32,
	post_q: [4]f32,
	sgn:    [3]f32,
	// Radians, per axis: min at most 0, max at least 0.
	min:    [3]f32,
	max:    [3]f32,
}

Avatar_Node :: struct {
	parent:   int,
	// Index in Human_Avatar.axes; -1 for none.
	axes:     int,
	// The transform's path under the Animator ("" for the root).
	path:     string,
	// The skeleton pose: local position and rotation (x, y, z, w).
	position: [3]f32,
	rotation: [4]f32,
}

Human_Avatar :: struct {
	// The human skeleton: the human bones and the nodes between them, its
	// root standing for the Animator's (nodes above the hips are folded
	// into the hips' pose).
	nodes:           []Avatar_Node,
	// Every transform under the Animator as the avatar was made
	// (m_AvatarSkeleton), the Animator's own first: what lies above the hips.
	transforms:      []Avatar_Node,
	axes:            []Avatar_Axes,
	// Node of each human bone (HumanBodyBones' order up to Jaw), -1 for none.
	bones:           [HUMAN_BONE_COUNT]int,
	// Each hand's finger nodes (thumb, index, middle, ring, little; three
	// each), -1 for none.
	left_hand:       [HAND_BONE_COUNT]int,
	right_hand:      [HAND_BONE_COUNT]int,
	has_left_hand:   bool,
	has_right_hand:  bool,
	arm_twist:       f32,
	fore_arm_twist:  f32,
	upper_leg_twist: f32,
	leg_twist:       f32,
	// The human scale: body positions are in units of it.
	scale:           f32,
	// Each human bone's share of the body's mass.
	mass:            [HUMAN_BONE_COUNT]f32,
	// The body (its centre of mass and frame) in the skeleton pose, in the
	// root's space (m_RootX).
	body_position:   [3]f32,
	body_rotation:   [4]f32,
}

// Reads an Avatar document's body; ok false when it holds no human
// description (a generic avatar).
read_avatar :: proc(body: ^Node, allocator := context.allocator) -> (a: Human_Avatar, ok: bool) {
	context.allocator = allocator
	avatar := get(body, "m_Avatar")
	human := get_in(avatar, "m_Human", "data")
	skeleton := get_in(human, "m_Skeleton", "data")
	node_items := items_of(skeleton, "m_Node")
	if len(node_items) == 0 {
		return
	}
	paths := make(map[u32]string, 64, context.temp_allocator)
	if tos := get(body, "m_TOS"); tos != nil {
		for key, i in tos.keys {
			if id, parsed := strconv.parse_u64(key); parsed {
				paths[u32(id)] = tos.items[i].text
			}
		}
	}
	a.nodes = read_nodes(skeleton, get_in(human, "m_SkeletonPose", "data"), paths)
	a.transforms = read_nodes(get_in(avatar, "m_AvatarSkeleton", "data"), get_in(avatar, "m_AvatarSkeletonPose", "data"), paths)
	axes_items := items_of(skeleton, "m_AxesArray")
	a.axes = make([]Avatar_Axes, len(axes_items))
	for x, i in axes_items {
		limit := get(x, "m_Limit")
		a.axes[i] = {
			pre_q  = quat_of(x, "m_PreQ"),
			post_q = quat_of(x, "m_PostQ"),
			sgn    = vec3_of(x, "m_Sgn", {1, 1, 1}),
			min    = vec3_of(limit, "m_Min"),
			max    = vec3_of(limit, "m_Max"),
		}
	}
	read_indices(text_of(human, "m_HumanBoneIndex"), a.bones[:])
	read_indices(text_of(get_in(human, "m_LeftHand", "data"), "m_HandBoneIndex"), a.left_hand[:])
	read_indices(text_of(get_in(human, "m_RightHand", "data"), "m_HandBoneIndex"), a.right_hand[:])
	a.has_left_hand = bool_of(human, "m_HasLeftHand")
	a.has_right_hand = bool_of(human, "m_HasRightHand")
	a.arm_twist = f32_of(human, "m_ArmTwist", 0.5)
	a.fore_arm_twist = f32_of(human, "m_ForeArmTwist", 0.5)
	a.upper_leg_twist = f32_of(human, "m_UpperLegTwist", 0.5)
	a.leg_twist = f32_of(human, "m_LegTwist", 0.5)
	a.scale = f32_of(human, "m_Scale", 1)
	root_x := get(human, "m_RootX")
	a.body_position = vec3_of(root_x, "t")
	a.body_rotation = quat_of(root_x, "q")
	for m, i in items_of(human, "m_HumanBoneMass") {
		if i < HUMAN_BONE_COUNT {
			a.mass[i] = as_f32(m)
		}
	}
	return a, a.bones[0] >= 0
}

// A skeleton's nodes (m_Node, named by m_ID through paths) at its pose (m_X).
@(private = "file")
read_nodes :: proc(skeleton, pose: ^Node, paths: map[u32]string) -> []Avatar_Node {
	items := items_of(skeleton, "m_Node")
	ids := hex_u32s(text_of(skeleton, "m_ID"), context.temp_allocator)
	x := items_of(pose, "m_X")
	nodes := make([]Avatar_Node, len(items))
	for n, i in items {
		nodes[i] = {parent = int_of(n, "m_ParentId", -1), axes = int_of(n, "m_AxesId", -1), rotation = {0, 0, 0, 1}}
		if i < len(ids) {
			nodes[i].path = paths[ids[i]]
		}
		if i < len(x) {
			nodes[i].position = vec3_of(x[i], "t")
			nodes[i].rotation = quat_of(x[i], "q")
		}
	}
	return nodes
}

// A little-endian array of 32-bit values written as hex (m_ID).
@(private = "file")
hex_u32s :: proc(text: string, allocator := context.allocator) -> []u32 {
	bytes := hex_bytes(text, context.temp_allocator)
	out := make([]u32, len(bytes) / 4, allocator)
	for &v, i in out {
		v = u32(bytes[i * 4]) | u32(bytes[i * 4 + 1]) << 8 | u32(bytes[i * 4 + 2]) << 16 | u32(bytes[i * 4 + 3]) << 24
	}
	return out
}

// Node indices (i32, -1 for none) written as hex, into out; the rest -1.
@(private = "file")
read_indices :: proc(text: string, out: []int) {
	values := hex_u32s(text, context.temp_allocator)
	for &o, i in out {
		o = i < len(values) ? int(i32(values[i])) : -1
	}
}
