package domain

// Meshes a character's file hides (an outfit's other tops, say) are rigged
// with the rest. A VMDL keeps them as body groups that are off until chosen;
// a format with no such switch is written without them.

rig_has_hidden :: proc(character: ^Rig_Character) -> bool {
	for m in character.meshes {
		if m.hidden {
			return true
		}
	}
	return false
}

// The character and its skin without the hidden meshes, sharing everything
// else with the ones given. The copies index their meshes anew, so what the
// character keeps per mesh besides (the file's own skin, face poses) is not
// carried: the mesh formats this is for write neither.
rig_without_hidden :: proc(character: ^Rig_Character, rig: ^Rig_Generated, allocator := context.allocator) -> (shown: Rig_Character, skin: Rig_Generated) {
	shown, skin = character^, rig^
	meshes := make([dynamic]Rig_Mesh_Part, 0, len(character.meshes), allocator)
	weights := make([dynamic][][]Rig_Influence, 0, len(character.meshes), allocator)
	for m, i in character.meshes {
		if m.hidden {
			continue
		}
		append(&meshes, m)
		if i < len(rig.weights) {
			append(&weights, rig.weights[i])
		}
	}
	shown.meshes = meshes[:]
	shown.existing_skin, shown.has_existing_skin = nil, false
	shown.expressions = nil
	skin.weights = Rig_Weights(weights[:])
	return
}
