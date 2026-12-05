package unityimport

import "core:math"
import "core:math/linalg"
import "core:strconv"
import "core:strings"

import uf "../../formats/unity"

// Unity's humanoid muscle space onto bone rotations, as HumanPoseHandler
// sets a pose: each muscle an angle on one axis of its bone (between the
// limit's min and max), the angles a swing-twist rotation between the
// avatar's pre and post rotations, twists shared with the child bone, and
// the hips turned so the body faces the pose's body rotation. Ported from
// unity-asset-reader's humanoid.ts (checked there against the Unity
// editor's own poses; here against the same goldens).

MUSCLE_COUNT :: 95

// HumanTrait.MuscleName, in order.
MUSCLE_NAMES := [MUSCLE_COUNT]string {
	"Spine Front-Back", "Spine Left-Right", "Spine Twist Left-Right", "Chest Front-Back", "Chest Left-Right", "Chest Twist Left-Right", "UpperChest Front-Back", "UpperChest Left-Right",
	"UpperChest Twist Left-Right", "Neck Nod Down-Up", "Neck Tilt Left-Right", "Neck Turn Left-Right", "Head Nod Down-Up", "Head Tilt Left-Right", "Head Turn Left-Right", "Left Eye Down-Up",
	"Left Eye In-Out", "Right Eye Down-Up", "Right Eye In-Out", "Jaw Close", "Jaw Left-Right", "Left Upper Leg Front-Back", "Left Upper Leg In-Out", "Left Upper Leg Twist In-Out",
	"Left Lower Leg Stretch", "Left Lower Leg Twist In-Out", "Left Foot Up-Down", "Left Foot Twist In-Out", "Left Toes Up-Down", "Right Upper Leg Front-Back", "Right Upper Leg In-Out", "Right Upper Leg Twist In-Out",
	"Right Lower Leg Stretch", "Right Lower Leg Twist In-Out", "Right Foot Up-Down", "Right Foot Twist In-Out", "Right Toes Up-Down", "Left Shoulder Down-Up", "Left Shoulder Front-Back", "Left Arm Down-Up",
	"Left Arm Front-Back", "Left Arm Twist In-Out", "Left Forearm Stretch", "Left Forearm Twist In-Out", "Left Hand Down-Up", "Left Hand In-Out", "Right Shoulder Down-Up", "Right Shoulder Front-Back",
	"Right Arm Down-Up", "Right Arm Front-Back", "Right Arm Twist In-Out", "Right Forearm Stretch", "Right Forearm Twist In-Out", "Right Hand Down-Up", "Right Hand In-Out", "Left Thumb 1 Stretched",
	"Left Thumb Spread", "Left Thumb 2 Stretched", "Left Thumb 3 Stretched", "Left Index 1 Stretched", "Left Index Spread", "Left Index 2 Stretched", "Left Index 3 Stretched", "Left Middle 1 Stretched",
	"Left Middle Spread", "Left Middle 2 Stretched", "Left Middle 3 Stretched", "Left Ring 1 Stretched", "Left Ring Spread", "Left Ring 2 Stretched", "Left Ring 3 Stretched", "Left Little 1 Stretched",
	"Left Little Spread", "Left Little 2 Stretched", "Left Little 3 Stretched", "Right Thumb 1 Stretched", "Right Thumb Spread", "Right Thumb 2 Stretched", "Right Thumb 3 Stretched", "Right Index 1 Stretched",
	"Right Index Spread", "Right Index 2 Stretched", "Right Index 3 Stretched", "Right Middle 1 Stretched", "Right Middle Spread", "Right Middle 2 Stretched", "Right Middle 3 Stretched", "Right Ring 1 Stretched",
	"Right Ring Spread", "Right Ring 2 Stretched", "Right Ring 3 Stretched", "Right Little 1 Stretched", "Right Little Spread", "Right Little 2 Stretched", "Right Little 3 Stretched",
}

// The human bones in m_HumanBoneIndex's order.
@(private = "file")
HIPS :: 0
@(private = "file")
LEFT_UPPER_LEG :: 1
@(private = "file")
RIGHT_UPPER_LEG :: 2
@(private = "file")
CHEST :: 8
@(private = "file")
UPPER_CHEST :: 9
@(private = "file")
LEFT_UPPER_ARM :: 14
@(private = "file")
RIGHT_UPPER_ARM :: 15

// Each human bone's muscle per axis (x twist, y, z), -1 for none, as
// HumanTrait.MuscleFromBone pairs them.
@(private = "file")
BONE_MUSCLES := [uf.HUMAN_BONE_COUNT][3]int {
	{-1, -1, -1}, // Hips: the body rotation moves it
	{23, 22, 21}, // LeftUpperLeg
	{31, 30, 29}, // RightUpperLeg
	{25, -1, 24}, // LeftLowerLeg
	{33, -1, 32}, // RightLowerLeg
	{-1, 27, 26}, // LeftFoot
	{-1, 35, 34}, // RightFoot
	{2, 1, 0}, // Spine
	{5, 4, 3}, // Chest
	{8, 7, 6}, // UpperChest
	{11, 10, 9}, // Neck
	{14, 13, 12}, // Head
	{-1, 38, 37}, // LeftShoulder
	{-1, 47, 46}, // RightShoulder
	{41, 40, 39}, // LeftUpperArm
	{50, 49, 48}, // RightUpperArm
	{43, -1, 42}, // LeftLowerArm
	{52, -1, 51}, // RightLowerArm
	{-1, 45, 44}, // LeftHand
	{-1, 54, 53}, // RightHand
	{-1, -1, 28}, // LeftToes
	{-1, -1, 36}, // RightToes
	{-1, 16, 15}, // LeftEye
	{-1, 18, 17}, // RightEye
	{-1, 20, 19}, // Jaw
}

// A finger phalanx's muscles (offsets from its finger's first: 1
// Stretched, Spread, 2 Stretched, 3 Stretched), per axis.
@(private = "file")
FINGER_MUSCLES := [3][3]int{{-1, 1, 0}, {-1, -1, 2}, {-1, -1, 3}}
@(private = "file")
LEFT_FINGERS :: 55
@(private = "file")
RIGHT_FINGERS :: 75

// A bone's twist shared with its child: the bone keeps the avatar's share
// and the child turns by the rest about the bone's axis.
@(private = "file")
Twist_Split :: struct {
	bone, child: int,
	field:       enum u8 {Arm, Fore_Arm, Upper_Leg, Leg},
}
@(private = "file")
TWISTS := [8]Twist_Split {
	{14, 16, .Arm},
	{15, 17, .Arm},
	{16, 18, .Fore_Arm},
	{17, 19, .Fore_Arm},
	{1, 3, .Upper_Leg},
	{2, 4, .Upper_Leg},
	{3, 5, .Leg},
	{4, 6, .Leg},
}

// A Unity quaternion (x, y, z, w).
@(private = "file")
uq :: #force_inline proc(q: [4]f32) -> quaternion128 {
	return quaternion(w = q[3], x = q[0], y = q[1], z = q[2])
}

// A muscle value as an angle (radians): 0 at the limit's centre, 1 at max,
// -1 at min.
muscle_angle :: proc(value, min, max: f32) -> f32 {
	return value >= 0 ? value * max : -value * min
}

// The rotation of a bone's three axis angles: twist about X first, then a
// swing about the axis (0, tan(y/2), tan(z/2)).
swing_twist :: proc(x, y, z: f32) -> quaternion128 {
	tx, ty, tz := math.tan(x / 2), math.tan(y / 2), math.tan(z / 2)
	return linalg.normalize(quaternion(w = 1, x = tx, y = ty + tx * tz, z = tz - tx * ty))
}

// A bone's local rotation for its angles: pre * swing_twist(sgn * angles) * post⁻¹.
axes_rotation :: proc(axes: uf.Avatar_Axes, angles: [3]f32) -> quaternion128 {
	s := axes.sgn
	r := swing_twist(s.x * angles.x, s.y * angles.y, s.z * angles.z)
	return linalg.normalize(uq(axes.pre_q) * r * conj(uq(axes.post_q)))
}

@(private = "file")
axes_of :: proc(a: uf.Human_Avatar, node: int) -> (axes: uf.Avatar_Axes, ok: bool) {
	if node < 0 || node >= len(a.nodes) || a.nodes[node].axes < 0 || a.nodes[node].axes >= len(a.axes) {
		return
	}
	return a.axes[a.nodes[node].axes], true
}

@(private = "file")
angles_of :: proc(axes: uf.Avatar_Axes, muscles: [3]int, values: []f32, scale: f32 = 1) -> (angles: [3]f32) {
	for m, d in muscles {
		if m >= 0 && m < len(values) {
			angles[d] = muscle_angle(values[m], scale * axes.min[d], scale * axes.max[d])
		}
	}
	return
}

// Every skeleton node's local rotation (Unity space) for a pose: muscles
// (95 values, MUSCLE_NAMES' order) and the body's rotation. Nodes no muscle
// moves keep their skeleton pose. out has one per node.
human_rotations :: proc(a: uf.Human_Avatar, muscles: []f32, body_rotation: quaternion128, out: []quaternion128) {
	for n, i in a.nodes {
		out[i] = uq(n.rotation)
	}
	twist: [uf.HUMAN_BONE_COUNT]f32
	for bone in 0 ..< uf.HUMAN_BONE_COUNT {
		node := a.bones[bone]
		axes, ok := axes_of(a, node)
		m := BONE_MUSCLES[bone]
		if !ok || (m[0] < 0 && m[1] < 0 && m[2] < 0) {
			continue
		}
		angles := angles_of(axes, m, muscles)
		// No upper chest: its muscles bend the chest, at half the chest's limits.
		if bone == CHEST && a.bones[UPPER_CHEST] < 0 {
			angles += angles_of(axes, BONE_MUSCLES[UPPER_CHEST], muscles, 0.5)
		}
		twist[bone] = axes.sgn.x * angles.x
		out[node] = axes_rotation(axes, angles)
	}
	hands := [2]struct {
		has:   bool,
		nodes: [uf.HAND_BONE_COUNT]int,
		first: int,
	}{{a.has_left_hand, a.left_hand, LEFT_FINGERS}, {a.has_right_hand, a.right_hand, RIGHT_FINGERS}}
	for hand in hands {
		if !hand.has {
			continue
		}
		for node, i in hand.nodes {
			axes, ok := axes_of(a, node)
			if !ok {
				continue
			}
			base := hand.first + 4 * (i / 3)
			m: [3]int
			for f, d in FINGER_MUSCLES[i % 3] {
				m[d] = f < 0 ? -1 : base + f
			}
			out[node] = axes_rotation(axes, angles_of(axes, m, muscles))
		}
	}
	for t in TWISTS {
		node, child := a.bones[t.bone], a.bones[t.child]
		axes, ok := axes_of(a, node)
		if child < 0 || !ok || twist[t.bone] == 0 {
			continue
		}
		share: f32
		switch t.field {
		case .Arm:
			share = a.arm_twist
		case .Fore_Arm:
			share = a.fore_arm_twist
		case .Upper_Leg:
			share = a.upper_leg_twist
		case .Leg:
			share = a.leg_twist
		}
		moved := (1 - share) * twist[t.bone]
		post := uq(axes.post_q)
		r := post * quaternion(w = math.cos(moved / 2), x = math.sin(moved / 2), y = 0, z = 0) * conj(post)
		out[node] = linalg.normalize(out[node] * conj(r))
		out[child] = linalg.normalize(r * out[child])
	}
	hips := a.bones[HIPS]
	if hips < 0 {
		return
	}
	out[hips] = 1
	body := body_frame(a, out)
	// The body rotation is in the Animator's space; the hips' rotation is
	// local to its parent: divide by the transforms above it.
	_, above := above_hips(a)
	out[hips] = linalg.normalize(conj(above) * (linalg.normalize(body_rotation) * conj(body)))
}

// Where the hips' parent is in the Animator's space: the transforms between
// them as the avatar was made (the Animator's own excluded).
@(private = "file")
above_hips :: proc(a: uf.Human_Avatar) -> (t: [3]f32, q: quaternion128) {
	q = 1
	path := a.nodes[a.bones[HIPS]].path
	for n in a.transforms {
		if n.path != path || n.parent < 0 {
			continue
		}
		for at := n.parent; at >= 0 && a.transforms[at].parent >= 0; at = a.transforms[at].parent {
			r := uq(a.transforms[at].rotation)
			t = a.transforms[at].position + linalg.quaternion_mul_vector3(r, t)
			q = r * q
		}
		return
	}
	return
}

// Node positions and rotations relative to the hips, for local rotations.
@(private = "file")
hips_space :: proc(a: uf.Human_Avatar, local: []quaternion128, t: [][3]f32, q: []quaternion128, known: []bool) {
	hips := a.bones[HIPS]
	for n, i in a.nodes {
		known[i] = false
		if i == hips {
			t[i], q[i], known[i] = {}, 1, true
			continue
		}
		p := n.parent
		if p < 0 || p >= i || !known[p] {
			continue
		}
		t[i] = t[p] + linalg.quaternion_mul_vector3(q[p], n.position)
		q[i] = q[p] * local[i]
		known[i] = true
	}
}

// The body's frame for local rotations (the hips at the identity): up from
// the middle of the upper legs to the middle of the upper arms, right from
// the left upper leg and arm to the right ones.
@(private = "file")
body_frame :: proc(a: uf.Human_Avatar, local: []quaternion128) -> quaternion128 {
	n := len(a.nodes)
	t := make([][3]f32, n, context.temp_allocator)
	q := make([]quaternion128, n, context.temp_allocator)
	known := make([]bool, n, context.temp_allocator)
	hips_space(a, local, t, q, known)
	at :: proc(a: uf.Human_Avatar, t: [][3]f32, known: []bool, bone: int) -> [3]f32 {
		node := a.bones[bone]
		return node >= 0 && known[node] ? t[node] : {}
	}
	legs := at(a, t, known, LEFT_UPPER_LEG) + at(a, t, known, RIGHT_UPPER_LEG)
	arms := at(a, t, known, LEFT_UPPER_ARM) + at(a, t, known, RIGHT_UPPER_ARM)
	up := linalg.normalize0(arms - legs)
	across := (at(a, t, known, RIGHT_UPPER_LEG) - at(a, t, known, LEFT_UPPER_LEG)) + (at(a, t, known, RIGHT_UPPER_ARM) - at(a, t, known, LEFT_UPPER_ARM))
	front := linalg.normalize0(linalg.cross(linalg.normalize0(across), up))
	x := linalg.cross(up, front)
	m := matrix[3, 3]f32{
		x.x, up.x, front.x,
		x.y, up.y, front.y,
		x.z, up.z, front.z,
	}
	return linalg.normalize(linalg.quaternion_from_matrix3_f32(m))
}

// The hips' local position for a pose (local, as human_rotations made it):
// the body position (bodyPosition, in human scale units) is the centre of
// the human bones' masses, here taken at their heads and set off by what
// that misses in the skeleton pose (m_RootX), kept in the body's frame.
hips_position :: proc(a: uf.Human_Avatar, local: []quaternion128, body_position: [3]f32, body_rotation: quaternion128) -> [3]f32 {
	hips := a.bones[HIPS]
	if hips < 0 {
		return body_position * a.scale
	}
	n := len(a.nodes)
	t := make([][3]f32, n, context.temp_allocator)
	q := make([]quaternion128, n, context.temp_allocator)
	known := make([]bool, n, context.temp_allocator)
	centre :: proc(a: uf.Human_Avatar, t: [][3]f32, known: []bool) -> [3]f32 {
		// Each limb bone weighs at the middle of its segment (to the next
		// bone down the limb), the trunk's at the middle of the segment from
		// the bone below; the hips, head, hands and toes at their heads.
		@(static, rodata) NEXT := [uf.HUMAN_BONE_COUNT]int{-1, 3, 4, 5, 6, 20, 21, -1, -1, -1, -1, -1, 14, 15, 16, 17, 18, 19, -1, -1, -1, -1, -1, -1, -1}
		sum: [3]f32
		total: f32
		below := -1
		for node, bone in a.bones {
			if node < 0 || !known[node] {
				continue
			}
			at := t[node]
			if next := NEXT[bone]; next >= 0 && a.bones[next] >= 0 && known[a.bones[next]] {
				at = (t[node] + t[a.bones[next]]) / 2
			}
			if bone >= 7 && bone <= 10 && below >= 0 && known[below] {
				at = (t[below] + t[node]) / 2
			}
			if bone == HIPS || (bone >= 7 && bone <= 10) {
				below = node
			}
			sum += at * a.mass[bone]
			total += a.mass[bone]
		}
		return total > 0 ? sum / total : {}
	}
	// The skeleton pose: every node in the root's space.
	for node, i in a.nodes {
		r := uq(node.rotation)
		if node.parent < 0 || node.parent >= i {
			t[i], q[i], known[i] = node.position, r, true
			continue
		}
		t[i] = t[node.parent] + linalg.quaternion_mul_vector3(q[node.parent], node.position)
		q[i] = q[node.parent] * r
		known[i] = true
	}
	missed := linalg.quaternion_mul_vector3(conj(uq(a.body_rotation)), a.body_position - centre(a, t, known))
	// The pose, relative to the hips.
	hips_space(a, local, t, q, known)
	above_t, above_q := above_hips(a)
	turn := above_q * local[hips]
	body := linalg.normalize(body_rotation)
	world := body_position * a.scale - linalg.quaternion_mul_vector3(turn, centre(a, t, known)) - linalg.quaternion_mul_vector3(body, missed)
	return linalg.quaternion_mul_vector3(conj(above_q), world - above_t)
}

// The muscle (MUSCLE_NAMES' index) a humanoid clip's float curve on the
// Animator drives: by name as Unity writes it (fingers as
// "LeftHand.Index.1 Stretched"), or by AssetRipper's binding index when it
// could not name it; -1 for none (the root and IK goals).
muscle_index :: proc(attribute: string) -> int {
	name := attribute
	// LeftHand.Index.1 Stretched / LeftHand.Index.Spread / LeftHand.Index.1
	if hand, dot, finger_part := strings.partition(attribute, "."); dot != "" && (hand == "LeftHand" || hand == "RightHand") {
		finger, _, rest := strings.partition(finger_part, ".")
		side := hand == "LeftHand" ? "Left" : "Right"
		rest = strings.trim_suffix(rest, " Stretched")
		if rest == "Spread" {
			name = strings.concatenate({side, " ", finger, " Spread"}, context.temp_allocator)
		} else {
			name = strings.concatenate({side, " ", finger, " ", rest, " Stretched"}, context.temp_allocator)
		}
	}
	for n, i in MUSCLE_NAMES {
		if n == name {
			return i
		}
	}
	// AssetRipper's HumanoidMuscleType: motion (7), root (7), four limbs
	// (7 each), then the 55 body muscles and the 40 finger ones.
	if index, ok := strconv.parse_int(attribute); ok && index >= 42 && index < 42 + MUSCLE_COUNT {
		return index - 42
	}
	return -1
}
