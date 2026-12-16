// Not in the library: the Neck landmark raised to the narrowest part of the
// neck when the face cannot be handed to the head from where it was found.
// HeadWeightRepair cuts the neck at the Neck joint; on a character whose
// collar or shoulders reach up to the detected joint, that section is wide,
// the skull's transition reaches down onto the torso and the repair fails
// ("The face still follows a shoulder or torso joint"). The library leaves
// the user to drag Neck up; this finds where to (on Soldier, 3 cm up makes
// the library itself pass).
package domain

// The narrowest neck section between the Neck landmark and the way up to
// the Head landmark, and the anatomy with Neck moved there; false when the
// neck is not clearly narrower above the landmark.
rig_neck_raised :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, allocator := context.allocator) -> (raised: ^Rig_Anatomy, rise: f32, ok: bool) {
	neck, has_neck := rig_anatomy_find(anatomy, "Neck")
	head, has_head := rig_anatomy_find(anatomy, "Head")
	if !has_neck || !has_head || neck.corrected {
		return
	}
	height := rig_character_anatomical_height(character)
	span := head.position.y - neck.position.y
	if !(height > 0) || span < height * RIG_NECK_STEP * 2 {
		return
	}
	at := neck.position
	radius_at :: proc(character: ^Rig_Character, point: [3]f32, height: f32) -> (radius: f32, found: bool) {
		best := max(f32)
		for s in rig_mesh_sections_cut(character, point, {0, 1, 0}, height * .15, height * 1e-5, context.temp_allocator) {
			// The neck's own contour: around the axis, of a neck's size.
			if s.radius > height * .005 && s.radius < height * .08 && rig_distance(s.center, point) < s.radius {
				if d := rig_distance_sq(s.center, point); d < best {
					best, radius, found = d, s.radius, true
				}
			}
		}
		return
	}
	start, has_start := radius_at(character, at, height)
	if !has_start {
		return
	}
	narrowest := start
	best_y := at.y
	for y := at.y + height * RIG_NECK_STEP; y <= at.y + span * RIG_NECK_REACH; y += height * RIG_NECK_STEP {
		if r, found := radius_at(character, {at.x, y, at.z}, height); found && r < narrowest {
			narrowest, best_y = r, y
		}
	}
	if best_y - at.y < height * RIG_NECK_MINIMUM_RISE || narrowest > start * .95 {
		return
	}
	raised = rig_anatomy_copy(anatomy, allocator)
	i := rig_landmark_index(raised.points[:], "Neck")
	raised.points[i].position.y = best_y
	return raised, best_y - at.y, true
}

// The neck is cut this far apart (in heights) on the way up, to this share
// of the way to the Head landmark.
@(private = "file")
RIG_NECK_STEP :: f32(.0025)
@(private = "file")
RIG_NECK_REACH :: f32(.75)
// Neck moves only when the narrowest section is at least this far above.
@(private = "file")
RIG_NECK_MINIMUM_RISE :: f32(.005)
