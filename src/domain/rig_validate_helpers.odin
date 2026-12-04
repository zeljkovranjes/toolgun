// Helper placement: a reference rig's deforming helpers (twists, kneecap and
// elbow helpers, metacarpals) must sit inside the limb they move. The stress
// poses never catch a misplaced one: a helper the poses do not turn follows
// its parent rigidly, wherever it sits. s&box turns them (the reference's
// constraints, a clip's twist channels, bone merge), about their own pivot,
// so one outside its limb swings the skin it moves away from the body. Not in
// the library.
package domain

import "core:fmt"
import "core:strings"

// A helper sits outside when it lies further from its parent's segment than
// the skin it and its parent move reaches in its direction, by more than
// this share of the height; one this close to the segment is on it.
@(private = "file")
HELPER_MARGIN :: f32(.01)
// The weight that counts a vertex into a helper's limb.
@(private = "file")
HELPER_WEIGHT :: f32(.1)

@(private = "file")
Helper :: struct {
	bone:      int,
	start:     [3]f32,
	axis:      [3]f32, // the parent's segment, start to end
	length_sq: f32,
	along:     f32, // where the helper projects on it, in segment lengths
	direction: [3]f32, // from the segment out to the helper
	distance:  f32,
	slab:      f32, // half the band of the segment around the helper, in segment lengths
	reach:     f32, // how far the limb's skin reaches in direction, in the band
	seen:      bool, // some of the limb's skin is in the band
	moves:     bool, // the helper itself moves some skin
}

// Adds a "helper-placement" error for each deforming helper outside the
// limb it moves.
rig_validate_helper_placement :: proc(character: ^Rig_Character, rig: ^Rig_Generated, height: f32, r: ^Rig_Validation_Report) {
	if rig.profile == nil || rig.profile.reference == nil || height <= 0 {
		return
	}
	ends := rig_geometry_segment_ends(rig, context.temp_allocator)
	helpers := make([dynamic]Helper, 0, 32, context.temp_allocator)
	// The helpers a vertex weighted to a bone counts for: the bone's own,
	// and those of its children.
	of_bone := make([][dynamic]int, len(rig.bones), context.temp_allocator)
	// The skull's helpers (eyes, ears, lids, jaw) are not on a limb: they sit
	// beside or in front of the head by design, and the library rigs them
	// wherever the reference puts them (the Citizen's ears on a low-poly
	// head lie outside it, and the library passes that rig).
	skull := make([]bool, len(rig.bones), context.temp_allocator)
	for b, i in rig.bones {
		skull[i] = b.role == "Head" || b.parent >= 0 && skull[b.parent]
	}
	for b, i in rig.bones {
		if !b.deform || b.parent < 0 || skull[b.parent] || !strings.has_prefix(b.role, "Reference:") {
			continue
		}
		start := rig.bones[b.parent].position
		axis := ends[b.parent] - start
		length_sq := rig_length_sq(axis)
		if length_sq < 1e-8 {
			continue
		}
		along := rig_dot(b.position - start, axis) / length_sq
		radial := b.position - (start + axis * along)
		distance := rig_length(radial)
		if distance <= height * HELPER_MARGIN {
			continue
		}
		length := rig_length(axis)
		h := Helper {
			bone      = i,
			start     = start,
			axis      = axis,
			length_sq = length_sq,
			along     = along,
			direction = radial / distance,
			distance  = distance,
			slab      = max(.15, height * .02 / length),
		}
		for k in ([2]int{i, b.parent}) {
			append(&of_bone[k], len(helpers))
		}
		append(&helpers, h)
	}
	if len(helpers) == 0 {
		return
	}
	for m, part in character.meshes {
		if part >= len(rig.weights) {
			break
		}
		rows := rig.weights[part]
		for v, k in m.vertices {
			if k >= len(rows) {
				break
			}
			for w in rows[k] {
				if w.weight < HELPER_WEIGHT || w.bone < 0 || int(w.bone) >= len(of_bone) {
					continue
				}
				for index in of_bone[w.bone] {
					h := &helpers[index]
					h.moves ||= int(w.bone) == h.bone
					along := rig_dot(v - h.start, h.axis) / h.length_sq
					if abs(along - h.along) > h.slab {
						continue
					}
					reach := rig_dot(v - (h.start + h.axis * along), h.direction)
					if !h.seen || reach > h.reach {
						h.reach, h.seen = reach, true
					}
				}
			}
		}
	}
	// A helper that moves no skin cannot swing any (the Citizen's eyes and
	// ears on a character whose face the stock skin did not reach).
	for h in helpers {
		if !h.moves {
			continue
		}
		outside := h.seen ? h.distance - h.reach : h.distance
		if outside > height * HELPER_MARGIN {
			b := rig.bones[h.bone]
			add_issue(r, "helper-placement", fmt.aprintf("%s sits %.1f cm outside the limb it moves; s&box would swing that skin away when it turns.", b.name, outside), true, b.role)
		}
	}
}
