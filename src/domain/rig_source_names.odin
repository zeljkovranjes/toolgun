package domain

import "core:strings"

// Some DCC exports mix conventions even within a limb. Only use the
// retargeter's name tokens when no complete preset fits. Require whole
// tokens: a hand slot, head tracker or secondary armour isn't a joint.
@(private = "file")
source_joint_name :: proc(text: string) -> Name {
	n := read_name(text)
	word := strings.trim_prefix(n.words, "skeleton")
	for len(word) > 0 && is_digit(word[len(word) - 1]) {
		word = word[:len(word) - 1]
	}
	switch word {
	case "knee", "elbow":
		n.helper = false
		n.kind = word == "knee" ? .Calf : .Forearm
	case "fist":
		n.kind = .Hand
	case "hip", "hips", "pelvis", "spine", "chest", "upperchest", "torso", "abdomen", "waist", "neck", "head",
	     "clavicle", "collar", "shoulder", "upperarm", "armupper", "arm", "lowerarm", "armlower", "forearm", "hand", "wrist",
	     "thigh", "upleg", "upperleg", "legupper", "calf", "shin", "leg", "lowerleg", "leglower", "foot", "ankle", "toe", "toes", "ball",
	     "thumb", "index", "middle", "ring", "pinky", "pinkie", "little", "handthumb", "handindex", "handmiddle", "handring", "handpinky":
		n.kind = kind_of_words(word, n.side, n.number)
	case:
		return {}
	}
	return n
}

// Joint numbers can run either way (even opposite ways on the two arms).
// Order homonymous segments by ancestry, never object order or suffix.
// Two separate candidates for the same chain are ambiguous.
@(private)
source_named_mapping :: proc(s: Skeleton) -> Bone_Mapping {
	context.allocator = context.temp_allocator
	Chain :: struct {
		bones: [4]int,
		count: int,
	}
	chains: [Role_Kind][Side]Chain
	for bone, i in s.bones {
		n := source_joint_name(bone.name)
		if n.helper || n.kind == .None || (n.kind <= .Head) != (n.side == .None) {
			continue
		}
		chain := &chains[n.kind][n.side]
		if chain.count >= len(chain.bones) {
			chain.count += 1
			continue
		}
		at := chain.count
		for at > 0 && is_ancestor(s, i, chain.bones[at - 1]) {
			chain.bones[at] = chain.bones[at - 1]
			at -= 1
		}
		if at > 0 && !is_ancestor(s, chain.bones[at - 1], i) {
			chain.count = len(chain.bones) + 1
			continue
		}
		chain.bones[at] = i
		chain.count += 1
	}
	m := mapping_empty()
	for role in Role.Hips ..= LAST_CORE_ROLE {
		side: Side = .None
		if role >= .Clavicle_L {
			side = (role >= .Clavicle_R && role <= .Hand_R) || role >= .Thigh_R ? .Right : .Left
		}
		kind := role_kind(role)
		chain := chains[kind][side]
		// A wrist above a hand, or several consecutive forearm segments:
		// the first pivot bends the whole chain.
		if chain.count == 1 || chain.count == 2 && (kind == .Hand || kind == .Neck || kind == .Calf) ||
		   kind == .Forearm && chain.count >= 2 && chain.count <= len(chain.bones) {
			m.bones[role] = chain.bones[0]
		}
	}
	spine, neck := chains[.Spine][.None], chains[.Neck][.None]
	// Compact game rigs may label whole chains torso_joint, neck_joint,
	// arm_joint and leg_joint instead of naming individual segments.
	if m.bones[.Hips] < 0 && spine.count == 3 && neck.count == 2 && m.bones[.Head] < 0 {
		m.bones[.Hips], m.bones[.Head] = spine.bones[0], neck.bones[1]
		spine.bones[0], spine.bones[1], spine.count = spine.bones[1], spine.bones[2], 2
	}
	if spine.count < 2 || spine.count > 4 {
		return mapping_empty()
	}
	m.bones[.Spine_1], m.bones[.Spine_3] = spine.bones[0], spine.bones[spine.count - 1]
	m.bones[.Spine_2] = spine.count >= 3 ? spine.bones[spine.count / 2] : -1
	for side, k in ([2]Side{.Left, .Right}) {
		arm := k == 0 ? Role.Upper_Arm_L : Role.Upper_Arm_R
		leg := k == 0 ? Role.Thigh_L : Role.Thigh_R
		for group, limb in ([2]Chain{chains[.Upper_Arm][side], chains[.Calf][side]}) {
			if group.count != 3 + limb {
				continue
			}
			first := limb == 0 ? arm : leg
			for j in 0 ..< group.count {
				role := Role(int(first) + j)
				if m.bones[role] >= 0 {
					return mapping_empty()
				}
				m.bones[role] = group.bones[j]
			}
		}
		hand := m.bones[k == 0 ? Role.Hand_L : Role.Hand_R]
		for pair in FINGER_ROLES {
			first := pair[k]
			digit := chains[role_kind(first)][side]
			if hand >= 0 && digit.count == 3 && is_ancestor(s, hand, digit.bones[0]) {
				for j in 0 ..< 3 {
					m.bones[Role(int(first) + j)] = digit.bones[j]
				}
			}
		}
	}
	return m
}
