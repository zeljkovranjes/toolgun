package unityimport

import "../../domain"
import uf "../../formats/unity"

// A humanoid avatar's mapping (Unity's HumanBodyBones by the names its
// HumanDescription uses) onto the Retargeter's roles. Unity has Spine,
// Chest and UpperChest where the Retargeter has three spine bones; a rig
// without an upper chest leaves spine_3 to the Retargeter's structure.
human_role :: proc(human: string) -> (role: domain.Role, ok: bool) {
	switch human {
	case "Hips":
		return .Hips, true
	case "Spine":
		return .Spine_1, true
	case "Chest":
		return .Spine_2, true
	case "UpperChest":
		return .Spine_3, true
	case "Neck":
		return .Neck, true
	case "Head":
		return .Head, true
	case "LeftShoulder":
		return .Clavicle_L, true
	case "LeftUpperArm":
		return .Upper_Arm_L, true
	case "LeftLowerArm":
		return .Forearm_L, true
	case "LeftHand":
		return .Hand_L, true
	case "RightShoulder":
		return .Clavicle_R, true
	case "RightUpperArm":
		return .Upper_Arm_R, true
	case "RightLowerArm":
		return .Forearm_R, true
	case "RightHand":
		return .Hand_R, true
	case "LeftUpperLeg":
		return .Thigh_L, true
	case "LeftLowerLeg":
		return .Calf_L, true
	case "LeftFoot":
		return .Foot_L, true
	case "LeftToes":
		return .Toe_L, true
	case "RightUpperLeg":
		return .Thigh_R, true
	case "RightLowerLeg":
		return .Calf_R, true
	case "RightFoot":
		return .Foot_R, true
	case "RightToes":
		return .Toe_R, true
	case "Left Thumb Proximal":
		return .Thumb_1_L, true
	case "Left Thumb Intermediate":
		return .Thumb_2_L, true
	case "Left Thumb Distal":
		return .Thumb_3_L, true
	case "Left Index Proximal":
		return .Index_1_L, true
	case "Left Index Intermediate":
		return .Index_2_L, true
	case "Left Index Distal":
		return .Index_3_L, true
	case "Left Middle Proximal":
		return .Middle_1_L, true
	case "Left Middle Intermediate":
		return .Middle_2_L, true
	case "Left Middle Distal":
		return .Middle_3_L, true
	case "Left Ring Proximal":
		return .Ring_1_L, true
	case "Left Ring Intermediate":
		return .Ring_2_L, true
	case "Left Ring Distal":
		return .Ring_3_L, true
	case "Left Little Proximal":
		return .Pinky_1_L, true
	case "Left Little Intermediate":
		return .Pinky_2_L, true
	case "Left Little Distal":
		return .Pinky_3_L, true
	case "Right Thumb Proximal":
		return .Thumb_1_R, true
	case "Right Thumb Intermediate":
		return .Thumb_2_R, true
	case "Right Thumb Distal":
		return .Thumb_3_R, true
	case "Right Index Proximal":
		return .Index_1_R, true
	case "Right Index Intermediate":
		return .Index_2_R, true
	case "Right Index Distal":
		return .Index_3_R, true
	case "Right Middle Proximal":
		return .Middle_1_R, true
	case "Right Middle Intermediate":
		return .Middle_2_R, true
	case "Right Middle Distal":
		return .Middle_3_R, true
	case "Right Ring Proximal":
		return .Ring_1_R, true
	case "Right Ring Intermediate":
		return .Ring_2_R, true
	case "Right Ring Distal":
		return .Ring_3_R, true
	case "Right Little Proximal":
		return .Pinky_1_R, true
	case "Right Little Intermediate":
		return .Pinky_2_R, true
	case "Right Little Distal":
		return .Pinky_3_R, true
	}
	return {}, false
}

// The Retargeter's mapping of a skeleton from an avatar's human bones;
// confidence 1 where the avatar names a bone the skeleton has. mapped
// counts them.
avatar_mapping :: proc(skeleton: domain.Skeleton, human: []uf.Human_Bone) -> (mapping: domain.Bone_Mapping, mapped: int) {
	mapping = domain.mapping_empty()
	for h in human {
		role, ok := human_role(h.human)
		if !ok {
			continue
		}
		for b, i in skeleton.bones {
			if b.name == h.bone {
				mapping.bones[role] = i
				mapping.confidence[role] = 1
				mapped += 1
				break
			}
		}
	}
	return
}
