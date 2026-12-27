// A skinned import may already name its joints. Use the retarget presets
// for their positions and to identify the artist's head/neck boundary.
// The generated skin still goes through the selected profile's validation.
package domain

import "base:runtime"
import "core:c/libc"
import "core:fmt"
import "core:math"
import "core:strings"

RIG_SOURCE_UNVERIFIED_WARNING :: "Could not verify the imported armature. Landmarks were fitted from mesh geometry; review them before continuing."

// Immutable after detection. In the same canonical world space as the mesh,
// shared by the wizard's copies and by subsequent rounds of detection.
Rig_Source_Pose :: struct {
	position:       [Role][3]f32,
	fingers:        [Rig_Side]int,
	head_share:     [][]f32,
	bone:           [Role]int,
	repair_warning: string,
}

@(private)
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
// parent links before walking any chain. The skeleton is temporary.
@(private)
rig_source_mapping :: proc(c: ^Rig_Character, presets: []Preset) -> (mapping: Bone_Mapping, skeleton: Skeleton, ok: bool) {
	bones := c.existing_bones
	if len(bones) < PRESET_MIN_CORE || len(presets) == 0 {
		return
	}
	skeleton = Skeleton{bones = make([]Bone, len(bones), context.temp_allocator)}
	for b, i in bones {
		if b.parent < -1 || b.parent >= len(bones) || !rig_finite(b.position) {
			return
		}
		skeleton.bones[i] = {name = b.name, parent = b.parent}
	}
	visited := make([]int, len(bones), context.temp_allocator)
	for _, i in bones {
		for j := i; j >= 0; j = bones[j].parent {
			if visited[j] == i + 1 {
				return
			}
			if visited[j] != 0 {
				break
			}
			visited[j] = i + 1
		}
	}
	best := -1
	for i in 0 ..= len(presets) {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		m: Bone_Mapping
		if i < len(presets) {
			m = preset_mapping(presets[i], skeleton)
		} else if best < 0 {
			m = source_named_mapping(skeleton)
		} else {
			break
		}
		if m.bones[.Hips] < 0 || m.bones[.Spine_1] < 0 || m.bones[.Spine_3] < 0 || m.bones[.Head] < 0 {
			trunk_from_limbs(&m, bones, skeleton)
		}
		// Only interpolate internal markers between known joints. Never
		// substitute a hair bone for a head or a control for a missing limb.
		n := core_mapped(m)
		if n < PRESET_MIN_CORE || (m.bones[.Clavicle_L] < 0) != (m.bones[.Clavicle_R] < 0) ||
		   (m.bones[.Toe_L] < 0) != (m.bones[.Toe_R] < 0) {
			continue
		}
		for optional in ([6]Role{.Spine_2, .Neck, .Clavicle_L, .Clavicle_R, .Toe_L, .Toe_R}) {
			n += int(m.bones[optional] < 0)
		}
		if n != int(LAST_CORE_ROLE) + 1 || (m.bones[.Toe_L] < 0 && len(c.existing_skin) == 0) {
			continue
		}
		if m.bones[.Neck] < 0 && bones[m.bones[.Head]].parent != m.bones[.Spine_3] {
			continue
		}
		if m.bones[.Clavicle_L] < 0 && (bones[m.bones[.Upper_Arm_L]].parent != m.bones[.Spine_3] ||
		   bones[m.bones[.Upper_Arm_R]].parent != m.bones[.Spine_3]) {
			continue
		}
		// Some exporters leave the toe controls beside the pelvis under
		// the armature root. They are still usable landmarks when local
		// to the correct foot. Ignore only that link for the chain check;
		// keep the actual joint, weights and source hierarchy intact.
		links := m
		for pair in ([2][4]Role{{.Toe_L, .Foot_L, .Calf_L, .Foot_R}, {.Toe_R, .Foot_R, .Calf_R, .Foot_L}}) {
			if m.bones[pair[0]] < 0 {
				continue
			}
			toe, foot := bones[m.bones[pair[0]]], bones[m.bones[pair[1]]]
			if toe.parent != bones[m.bones[.Hips]].parent {
				continue
			}
			d := rig_distance_sq(toe.position, foot.position)
			if d < rig_distance_sq(toe.position, bones[m.bones[pair[3]]].position) && d < rig_distance_sq(foot.position, bones[m.bones[pair[2]]].position) {
				links.bones[pair[0]] = -1
			}
		}
		if mapping_violations(links, skeleton) != 0 {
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
		return
	}
	position := make([][3]f32, len(bones), context.temp_allocator)
	for b, i in bones {
		position[i] = b.position
	}
	spread_spine(&mapping, skeleton, position)
	for pair in ([?][2]Role{{.Hips, .Spine_1}, {.Spine_1, .Spine_2}, {.Spine_2, .Spine_3}, {.Spine_1, .Clavicle_L}, {.Clavicle_L, .Upper_Arm_L}, {.Spine_1, .Clavicle_R}, {.Clavicle_R, .Upper_Arm_R}}) {
		a, b := mapping.bones[pair[0]], mapping.bones[pair[1]]
		if a >= 0 && b >= 0 && !is_ancestor(skeleton, a, b) {
			return
		}
	}
	return mapping, skeleton, true
}

// A skeleton can name its limbs one way and its trunk another, or not at all
// (spine.006 for the head). Named limbs say what the trunk is: both thighs
// hang from the hips and both arms from the chest. The head is what stands
// over the chest, in the middle, numbered on from it: a bone with a name of
// its own (an ear, hair) is no head. Anything ambiguous is left as it was.
@(private = "file")
trunk_from_limbs :: proc(m: ^Bone_Mapping, bones: []Rig_Source_Bone, skeleton: Skeleton) {
	for role in ([?]Role{.Upper_Arm_L, .Forearm_L, .Hand_L, .Upper_Arm_R, .Forearm_R, .Hand_R, .Thigh_L, .Calf_L, .Foot_L, .Thigh_R, .Calf_R, .Foot_R}) {
		if m.bones[role] < 0 {
			return
		}
	}
	clavicles := m.bones[.Clavicle_L] >= 0 && m.bones[.Clavicle_R] >= 0
	arm_l, arm_r := m.bones[clavicles ? .Clavicle_L : .Upper_Arm_L], m.bones[clavicles ? .Clavicle_R : .Upper_Arm_R]
	hips, chest := bones[m.bones[.Thigh_L]].parent, bones[arm_l].parent
	if hips < 0 || chest < 0 || hips == chest || bones[m.bones[.Thigh_R]].parent != hips || bones[arm_r].parent != chest || !is_ancestor(skeleton, hips, chest) {
		return
	}
	spine := make([dynamic]int, context.temp_allocator)
	for b := chest; b != hips; b = bones[b].parent {
		inject_at(&spine, 0, b)
	}
	if len(spine) < 2 {
		return
	}
	across := bones[m.bones[.Upper_Arm_L]].position - bones[m.bones[.Upper_Arm_R]].position
	width := rig_length(across)
	along := bones[chest].position - bones[hips].position
	if width < 1e-6 || rig_length(along) < 1e-6 {
		return
	}
	across /= width
	only_child :: proc(bones: []Rig_Source_Bone, parent: int) -> (child, count: int) {
		child = -1
		for b, i in bones {
			if b.parent == parent {
				child = i
				count += 1
			}
		}
		return
	}
	stem :: proc(name: string) -> string {
		return strings.trim_right(name, "0123456789._- ")
	}
	neck := -1
	for b, i in bones {
		from := b.position - bones[chest].position
		if b.parent != chest || i == arm_l || i == arm_r || abs(rig_dot(from, across)) > width * .1 || rig_dot(from, along) < 0 {
			continue
		}
		if neck >= 0 {
			return
		}
		neck = i
	}
	if neck < 0 {
		return
	}
	// A head carries ears, eyes, a jaw or hair. Without them the chain could
	// run on into a pony tail.
	head, joints := neck, 1
	for {
		child, count := only_child(bones, head)
		if count >= 2 {
			break
		}
		if count == 0 {
			if joints > 3 {
				return
			}
			break
		}
		head = child
		joints += 1
	}
	if joints > 4 || stem(bones[head].name) != stem(bones[chest].name) {
		return
	}
	m.bones[.Hips], m.bones[.Head] = hips, head
	m.bones[.Neck] = head != neck ? neck : -1
	m.bones[.Spine_1], m.bones[.Spine_3] = spine[0], chest
	m.bones[.Spine_2] = len(spine) >= 3 ? spine[len(spine) / 2] : -1
}

// No transforms need reconstructing: the joints are already in the mesh's
// canonical space.
@(private)
rig_source_pose :: proc(c: ^Rig_Character, presets: []Preset, allocator := context.allocator) -> ^Rig_Source_Pose {
	if !c.has_existing_skin || rig_exact_active {
		return nil
	}
	bones := c.existing_bones
	mapping, skeleton, ok := rig_source_mapping(c, presets)
	if !ok {
		return nil
	}
	for rows, i in c.existing_skin {
		if i >= len(c.meshes) || (len(rows) != 0 && len(rows) != len(c.meshes[i].vertices)) {
			return nil
		}
	}
	indices := &mapping.bones
	pose := new(Rig_Source_Pose, allocator)
	pose.bone = mapping.bones
	for b, role in mapping.bones {
		if b >= 0 {
			pose.position[role] = bones[b].position
		}
	}
	// Some Source rigs stack several spine helpers at the same pivot.
	// Spread only the collapsed markers; keep the source joint IDs so
	// clothing, face and accessory weights still follow their own bones.
	p := &pose.position
	close := rig_distance(p[.Hips], p[.Head]) * .005
	if indices[.Spine_2] < 0 || rig_distance(p[.Spine_1], p[.Spine_2]) <= close ||
	   rig_distance(p[.Spine_2], p[.Spine_3]) <= close {
		p[.Spine_2] = rig_lerp(p[.Spine_1], p[.Spine_3], .5)
	}
	if rig_distance(p[.Spine_1], p[.Hips]) <= close {
		p[.Spine_1] = rig_lerp(p[.Hips], p[.Spine_2], .5)
	}
	if indices[.Neck] < 0 {
		pose.position[.Neck] = rig_lerp(pose.position[.Spine_3], pose.position[.Head], .7)
	}
	pose.head_share = source_head_share(c, indices[.Head], indices[.Neck], p[.Neck].y, allocator)
	if indices[.Clavicle_L] < 0 {
		for pair in ([2][2]Role{{.Clavicle_L, .Upper_Arm_L}, {.Clavicle_R, .Upper_Arm_R}}) {
			pose.position[pair[0]] = rig_lerp(pose.position[.Spine_3], pose.position[pair[1]], .3)
		}
	}
	// A root-level toe control can sit exactly at the ankle. Locate the
	// forefoot from its weighted surface instead of feeding a zero-length
	// foot to the solver. Require the normal on-body and facing checks.
	for pair in ([2][3]Role{{.Foot_L, .Toe_L, .Calf_L}, {.Foot_R, .Toe_R, .Calf_R}}) {
		foot, toe := indices[pair[0]], indices[pair[1]]
		ankle := bones[foot].position
		if toe >= 0 && (bones[toe].parent != bones[indices[.Hips]].parent || rig_distance(ankle, bones[toe].position) >= .01 * rig_distance(pose.position[.Head], pose.position[.Hips])) {
			continue
		}
		// A rounded shoe can have its centroid at the ankle. Keep the
		// usual centroid when usable, otherwise use the local forward
		// surface. A stray weight on a distant accessory isn't a foot.
		shin := rig_distance(ankle, p[pair[2]])
		sum, front_sum: f32
		center, front: [3]f32
		for rows, mesh in c.existing_skin {
			for row, v in rows {
				for w, k in row.weights {
					if w > 0 && (int(row.joints[k]) == foot || int(row.joints[k]) == toe) {
						q := c.meshes[mesh].vertices[v]
						center += w * q
						sum += w
						if q.z > ankle.z + .1 * shin && q.y <= ankle.y + .25 * shin && rig_distance_sq(q, ankle) <= shin * shin {
							front += w * q
							front_sum += w
						}
					}
				}
			}
		}
		if sum > 0 && center.z / sum > ankle.z + .05 * shin {
			pose.position[pair[1]] = center / sum
		} else if front_sum >= 2 && front_sum >= .05 * sum {
			pose.position[pair[1]] = front / front_sum
		} else if toe < 0 {
			return nil
		}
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

// A detached eye, ear or hair shell can be closer to a shoulder than to
// the head. Follow the named head subtree, not the nearest body surface.
@(private)
source_head_share :: proc(c: ^Rig_Character, head, neck: int, neck_y: f32, allocator: runtime.Allocator) -> [][]f32 {
	if len(c.existing_skin) == 0 {
		return nil
	}
	skull := make([]bool, len(c.existing_bones), context.temp_allocator)
	for _, i in skull {
		for j := i; j >= 0; j = c.existing_bones[j].parent {
			if j == head {
				skull[i] = true
				break
			}
		}
	}
	shares := make([][]f32, len(c.meshes), allocator)
	confirmed := false
	for rows, p in c.existing_skin {
		for row, v in rows {
			point := c.meshes[p].vertices[v]
			if point.y < neck_y {
				continue
			}
			h, n: f32
			for w, k in row.weights {
				b := int(row.joints[k])
				if b < len(skull) && skull[b] {
					h += w
				} else if b == neck {
					n += w
				}
			}
			// Require the original skin to put most of this point on the
			// head and neck. Never borrow a raised arm or a torso weight.
			if h <= 0 || h + n < .8 || h + n > 1.001 {
				continue
			}
			if shares[p] == nil {
				shares[p] = make([]f32, len(rows), allocator)
			}
			shares[p][v] = h / (h + n)
			confirmed ||= h >= .99 && point.y >= c.existing_bones[head].position.y
		}
	}
	return confirmed ? shares : nil
}

// Apply after proxy interpolation so the face can't inherit a neighbouring
// shoulder weight. Only the head/neck split is kept, never source bone IDs.
@(private)
rig_source_head :: proc(rig: ^Rig_Generated) -> bool {
	if rig.anatomy == nil || rig.anatomy.source == nil || rig.anatomy.source.head_share == nil || len(rig.weights) != len(rig.anatomy.source.head_share) {
		return false
	}
	head, neck := rig_bone_index(rig, "Head"), rig_bone_index(rig, "Neck")
	if head < 0 || neck < 0 || !rig.bones[head].deform || !rig.bones[neck].deform {
		return false
	}
	// Rows from welding/interpolation can share their backing storage.
	// Don't rewrite a row another vertex (or the previous candidate) uses.
	count := 0
	for shares, p in rig.anatomy.source.head_share {
		if len(shares) > 0 && len(shares) != len(rig.weights[p]) {
			return false
		}
		for h in shares {
			if h > 0 {
				count += 1 + int(h < .99999 && rig.profile.maximum_influences > 1)
			}
		}
	}
	block := make([]Rig_Influence, count)
	for shares, p in rig.anatomy.source.head_share {
		for h, v in shares {
			if h == 0 {
				continue
			}
			n := 1
			if h >= .99999 || rig.profile.maximum_influences == 1 {
				block[0] = {i32(h < .5 ? neck : head), 1}
			} else {
				n = 2
				block[0], block[1] = {i32(head), h}, {i32(neck), 1 - h}
				if h < .5 {
					block[0], block[1] = block[1], block[0]
				}
			}
			rig.weights[p][v] = block[:n]
			block = block[n:]
		}
	}
	return true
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
	// A tall helmet or an exaggerated skull can put the head pivot
	// near half height. Require actual skull weights above that pivot
	// and both shoulders below it before accepting those proportions.
	min_head: f32 = .55
	limb_scale := h
	if source.head_share != nil && p[.Head].y > max(p[.Upper_Arm_L].y, p[.Upper_Arm_R].y) {
		min_head = .5
		// On short, large-headed characters the head joint can sit below
		// half height. Require a second independent signal: a pair of
		// named arm chains extending out on opposite sides of the torso.
		if p[.Hand_L].x > p[.Forearm_L].x && p[.Forearm_L].x > p[.Upper_Arm_L].x &&
		   p[.Hand_R].x < p[.Forearm_R].x && p[.Forearm_R].x < p[.Upper_Arm_R].x &&
		   p[.Hand_L].x - p[.Hand_R].x > .35 * h {
			min_head = .35
		}
		// Scale minimum limb lengths to the skeleton, not a headdress.
		limb_scale = min(h, (p[.Head].y - bottom) / .8)
	}
	if p[.Head].y < bottom + min_head * h || p[.Head].y > bottom + h || abs(p[.Head].x - center) > .1 * h {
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
		if shoulder.y <= hip.y || hip.y - knee.y < .06 * limb_scale || knee.y - ankle.y < .06 * limb_scale || ankle.y > bottom + .22 * h || toe.z < ankle.z - .01 * h {
			return false
		}
		if rig_distance(shoulder, elbow) < .04 * limb_scale || rig_distance(elbow, wrist) < .04 * limb_scale || rig_distance(ankle, toe) < .005 * limb_scale {
			return false
		}
	}
	return true
}

// A single misplaced pivot need not discard the rest of an authored pose.
// Never infer a missing role, borrow a descendant's skin, or accumulate
// repairs across wizard resets. The original pose and skin stay untouched.
@(private)
rig_source_repair :: proc(c: ^Rig_Character, source: ^Rig_Source_Pose, a: ^Rig_Anatomy, bottom: f32) -> ^Rig_Source_Pose {
	if source.repair_warning != "" || len(c.existing_skin) != len(c.meshes) {
		return nil
	}
	p := &source.position
	bad := Role.Hips
	for role in Role.Hips ..= LAST_CORE_ROLE {
		if rig_source_on_body(a, p[role]) && (role != .Head || p[.Head].y > p[.Neck].y) {
			continue
		}
		if bad != .Hips {
			return nil
		}
		#partial switch role {
		case .Head:
			if source.bone[.Neck] < 0 {
				return nil
			}
		case .Forearm_L, .Forearm_R, .Hand_L, .Hand_R:
		case:
			return nil
		}
		bad = role
	}
	if bad == .Hips || source.bone[bad] < 0 {
		return nil
	}

	// The head pivot belongs inside the skull. Elbow and wrist pivots
	// belong at the proximal end of the surface their bone controls.
	parent := p[Role(int(bad) - 1)]
	h := a.height
	nearest, furthest := h, f32(0)
	above := 0
	full_y := bottom
	center: [3]f32
	total: f32
	for pass in 0 ..< 2 {
		count := 0
		for rows, i in c.existing_skin {
			m := &c.meshes[i]
			if m.hidden || m.kind != .Body {
				continue
			}
			for row, v in rows {
				weight, sum: f32
				for w, k in row.weights {
					sum += w
					if int(row.joints[k]) == source.bone[bad] {
						weight += w
					}
				}
				if weight < .5 || weight > 1.001 || !rig_finite_f(sum) || sum < .99 || sum > 1.001 {
					continue
				}
				q := m.vertices[v]
				if bad == .Head {
					if q.y < parent.y - .015 * h {
						continue
					}
					above += int(q.y > parent.y)
					nearest, furthest = min(nearest, q.y - parent.y), max(furthest, q.y - parent.y)
					if weight >= .99 {
						full_y = max(full_y, q.y)
					}
				} else {
					d := rig_distance(q, parent)
					if pass == 0 {
						nearest, furthest = min(nearest, d), max(furthest, d)
					} else if d > nearest + .015 * h {
						continue
					}
				}
				count += 1
				if bad == .Head || pass == 1 {
					center += weight * q
					total += weight
				}
			}
		}
		if count < 4 || furthest - nearest < .02 * h {
			return nil
		}
		if bad == .Head {
			if above < 4 {
				return nil
			}
			break
		}
	}
	center /= total
	candidate := source^
	candidate.position[bad] = center
	if bad == .Head {
		if center.y <= max(parent.y, p[.Upper_Arm_L].y, p[.Upper_Arm_R].y) || rig_distance(center, parent) > .15 * h {
			return nil
		}
		// The old pivot may have confirmed a share below the new head.
		if full_y < center.y {
			candidate.head_share = nil
		}
	} else if rig_distance(center, parent) > .25 * h {
		return nil
	}
	if !rig_source_supported(&candidate, a, bottom) {
		return nil
	}
	repaired := new(Rig_Source_Pose)
	repaired^ = candidate
	repaired.repair_warning = fmt.aprintf("Repaired the imported %s landmark from its skin weights. Review its position before continuing.", SOURCE_ROLES[bad])
	return repaired
}

// A dressed model can omit the skin beneath its boots or sleeves. Retry
// the same joint tests with the visible, skinned garments included. Never
// feed a failed retry's bounds or volume into geometry-only detection.
@(private)
rig_source_covered :: proc(c: ^Rig_Character, source: ^Rig_Source_Pose, a: ^Rig_Anatomy) -> (bottom: f32, ok: bool) {
	parts := make([dynamic]Rig_Mesh_Part, 0, len(c.meshes), context.temp_allocator)
	covered := false
	for m, i in c.meshes {
		if m.hidden {
			continue
		}
		if m.kind == .Body {
			append(&parts, m)
		} else if (m.kind == .Shoe || m.kind == .Clothing) && i < len(c.existing_skin) && len(c.existing_skin[i]) > 0 {
			garment := m
			garment.kind = .Body
			append(&parts, garment)
			covered = true
		}
	}
	if !covered {
		return
	}
	dressed := Rig_Character{meshes = parts[:]}
	bottom = rig_character_minimum(&dressed).y
	height := rig_character_maximum(&dressed).y - bottom
	volume, built := rig_volume_make(parts[:])
	if !built {
		return
	}
	body := rig_body_vertices(&dressed, context.temp_allocator)
	candidate := Rig_Anatomy{height = height, volume = volume, views = rig_views_make(body, height)}
	accepted := source
	if !rig_source_supported(source, &candidate, bottom) {
		accepted = rig_source_repair(c, source, &candidate, bottom)
		if accepted == nil {
			return
		}
	}
	a.height, a.volume, a.views, a.source = height, volume, candidate.views, accepted
	return bottom, true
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
