package domain

import "../formats/model"

// Model-space poses shared by every retargeting pass.

// Model-space transforms of every bone of skeleton at a clip's frame (clamped
// to the clip), parents before children. Bones past the clip's bone_count, or
// every bone of an empty clip, hold their rest. len(out) >= len(skeleton.bones).
global_pose :: proc(skeleton: Skeleton, clip: Clip, frame: int, out: []Transform) {
	n := len(skeleton.bones)
	if clip.frames <= 0 || clip.bone_count <= 0 {
		for bone, i in skeleton.bones {
			out[i] = bone.parent < 0 ? bone.rest : model.transform_mul(out[bone.parent], bone.rest)
		}
		return
	}
	f := clamp(frame, 0, clip.frames - 1)
	base := f * clip.bone_count
	moved := min(n, clip.bone_count)
	for bone, i in skeleton.bones {
		local := bone.rest
		if i < moved {
			local = {clip.translations[base + i], clip.rotations[base + i], clip.scales[base + i]}
		}
		out[i] = bone.parent < 0 ? local : model.transform_mul(out[bone.parent], local)
	}
}

// The local poses (relative to each parent) of model-space transforms, written
// into a clip's frame. The inverse of global_pose for uniform scale.
local_pose :: proc(skeleton: Skeleton, world: []Transform, clip: ^Clip, frame: int) {
	base := frame * clip.bone_count
	for bone, i in skeleton.bones[:min(len(skeleton.bones), clip.bone_count)] {
		local := world[i]
		if bone.parent >= 0 {
			local = model.transform_mul(model.transform_inverse(world[bone.parent]), world[i])
		}
		clip.translations[base + i] = local.translation
		clip.rotations[base + i] = local.rotation
		clip.scales[base + i] = local.scale
	}
}
