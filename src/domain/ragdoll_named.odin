package domain

// What the Ragdoll tool's reference gives a bone by its name, for a ragdoll
// an importer brings with its own bodies and limits: the hitbox tags of the
// part the name says (spine segments under a spine read as the chest) and
// that part's joint friction.
ragdoll_named_part :: proc(reference: Ragdoll_Reference, bone, parent: string) -> (tags: string, friction: f32) {
	name := read_name(bone)
	part := part_of_kind(name.kind)
	if name.kind == .Spine && read_name(parent).kind == .Spine {
		part = .Chest
	}
	return reference.tags[part][name.side], reference.limits[part].friction
}
