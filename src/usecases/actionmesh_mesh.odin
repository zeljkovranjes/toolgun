package usecases

import "core:math"
import "core:path/filepath"

import "../domain"
import "../formats/gltf"

// The upstream skin is already bound, not a candidate for auto-rigging.
// read_character resolves the palette and converts bind positions to cm.
@(private)
actionmesh_mesh :: proc(data: []byte, path: string, skinned: bool) -> (character: domain.Rig_Character, rig: domain.Rig_Generated, error: string) {
	character, error = gltf.read_character(data, filepath.stem(path), path, {}, strip_rig = !skinned, bind_pose = true, deformation_mesh = true)
	if error != "" || !skinned {
		return
	}
	if !character.has_existing_skin || len(character.existing_bones) == 0 || len(character.existing_skin) != len(character.meshes) {
		return {}, {}, "Expected a skinned ActionMeshV2 mesh."
	}
	rig.bones = make([]domain.Rig_Bone, len(character.existing_bones))
	for bone, i in character.existing_bones {
		rig.bones[i] = {role = bone.name, name = bone.name, parent = bone.parent, position = bone.position, rotation = 1, deform = true}
	}
	if message := domain.rig_export_validate_frames(&rig); message != "" {
		return {}, {}, message
	}
	rig.weights = make(domain.Rig_Weights, len(character.meshes))
	for rows, part in character.existing_skin {
		if len(rows) != len(character.meshes[part].vertices) {
			return {}, {}, "Missing skin weights on an ActionMeshV2 mesh."
		}
		weights := make([]domain.Rig_Influence, len(rows)*4)
		rig.weights[part] = make([][]domain.Rig_Influence, len(rows))
		at := 0
		for row, i in rows {
			first := at
			sum: f32
			for weight, k in row.weights {
				if weight == 0 {continue}
				if weight < 0 || int(row.joints[k]) >= len(rig.bones) {
					return {}, {}, "Invalid deformation weight or joint index."
				}
				weights[at] = {bone = i32(row.joints[k]), weight = weight}
				at += 1
				sum += weight
			}
			if !(math.abs(sum - 1) < .0001) {
				return {}, {}, "Expected normalized deformation weights on every vertex."
			}
			rig.weights[part][i] = weights[first:at]
		}
	}
	return
}
