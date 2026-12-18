// Give the stock halfway helpers more of the outer elbow and kneecap.
// This changes the exported linear skin, not just the preview deformation.
package domain

import "core:slice"
import "core:strings"

// At a bend of angle a, equal upper and lower shares shrink the radius by
// cos(a/2). Their halfway helper rotates the same way without that shrinkage.
// Take equal amounts from the two segments so the first-order motion stays
// the same, preserving the split between twists on each segment.
@(private = "file")
joint_volume_row :: proc(row: []Rig_Influence, segment: []int, upper, lower, helper, maximum: int, support: f32) -> []Rig_Influence {
	a, b, h: f32
	slot := len(row)
	for w, i in row {
		switch segment[w.bone] {
		case upper:
			a += w.weight
		case lower:
			b += w.weight
		case helper:
			h, slot = w.weight, i
		}
	}
	total := a + b + h
	if min(a, b) <= 0 || total <= .5 {
		return nil
	}
	// The imbalance is unchanged by the transfer. This bell falls smoothly
	// to zero on rigid skin and, even at its peak strength, needs less than
	// either side can supply. Credit any stock helper weight already there.
	d := (a - b) / total
	blend := 1 - d * d
	target := .6 * total * blend * blend * support * rig_smooth(2 * total - 1)
	take := (target - h) * .5
	if take < .0005 {
		return nil
	}
	available_a, available_b := a, b
	if slot == len(row) && len(row) == maximum {
		// A full row can spare a weak, redundant twist on this limb. Fade
		// out as it gains weight. Never evict an unrelated influence or
		// transfer more from either segment than its share of the edit.
		weakest := f32(.05)
		for w, i in row {
			if (segment[w.bone] == upper || segment[w.bone] == lower) && w.weight < weakest {
				weakest, slot = w.weight, i
			}
		}
		if slot == len(row) {
			return nil
		}
		take *= rig_smooth(1 - weakest / .05)
		if take < weakest {
			return nil
		}
		if segment[row[slot].bone] == upper {
			available_a -= weakest
		} else {
			available_b -= weakest
		}
	}
	scale_a, scale_b := (a - take) / available_a, (b - take) / available_b
	next := make([]Rig_Influence, max(len(row), slot + 1))
	for w, i in row {
		if i == slot {
			continue
		}
		next[i] = w
		switch segment[w.bone] {
		case upper:
			next[i].weight *= scale_a
		case lower:
			next[i].weight *= scale_b
		}
	}
	next[slot] = {i32(helper), h + 2 * take}
	slice.stable_sort_by(next, proc(x, y: Rig_Influence) -> bool {return x.weight > y.weight})
	return next
}

// Operates on solved, cleaned weights. Only row headers need to be private:
// changed rows are replaced on context.allocator, never written through. The
// segment lookup uses temporary storage proportional to the bone count.
rig_apply_joint_volume :: proc(character: ^Rig_Character, rig: ^Rig_Generated) -> bool {
	if rig.authored || rig.report.authored || rig.profile == nil || rig.profile.reference == nil || rig.weights == nil {
		return false
	}
	segment := make([]int, len(rig.bones), context.temp_allocator)
	for bone, i in rig.bones {
		segment[i] = i
		if bone.parent >= 0 && strings.has_prefix(bone.role, "Reference:") && strings.contains(bone.name, "_twist") {
			segment[i] = bone.parent
		}
	}
	changed := false
	for _, helper in rig.bones {
		lower := rig_joint_helper_parent(rig, helper)
		if lower < 0 {
			continue
		}
		joint := rig.bones[lower]
		upper := joint.parent
		upper_role, end_role: string
		switch joint.role {
		case "LowerArm.L": upper_role, end_role = "UpperArm.L", "Hand.L"
		case "LowerArm.R": upper_role, end_role = "UpperArm.R", "Hand.R"
		case "LowerLeg.L": upper_role, end_role = "UpperLeg.L", "Foot.L"
		case "LowerLeg.R": upper_role, end_role = "UpperLeg.R", "Foot.R"
		}
		end := rig_bone_index(rig, end_role)
		if end < 0 || rig.bones[upper].role != upper_role {
			continue
		}
		incoming := joint.position - rig.bones[upper].position
		outgoing := rig.bones[end].position - joint.position
		a, b := rig_length(incoming), rig_length(outgoing)
		length := min(a, b)
		if length < 1e-4 {
			continue
		}
		incoming /= a
		outgoing /= b
		axis := incoming + outgoing
		if rig_length_sq(axis) < 1e-8 {
			continue
		}
		axis = rig_normalize(axis)
		// Canonical elbows point back, knees forward. Bias that direction
		// toward the outside of any bend already present in the bind pose.
		outer := [3]f32{0, 0, strings.has_prefix(joint.role, "LowerArm.") ? -1 : 1}
		outer = outer - axis * rig_dot(axis, outer) + incoming - outgoing
		if rig_length_sq(outer) < 1e-8 {
			continue
		}
		outer = rig_normalize(outer)
		width, reach := .3 * length, .35 * length
		reach_sq := width * width + reach * reach
		for mesh, p in character.meshes {
			if mesh.kind != .Body && mesh.kind != .Clothing {
				continue
			}
			for point, v in mesh.vertices {
				delta := point - joint.position
				if rig_length_sq(delta) >= reach_sq {
					continue
				}
				along := rig_dot(delta, axis)
				radial := delta - axis * along
				face := rig_dot(radial, outer)
				if face <= 0 || abs(along) >= width {
					continue
				}
				radius := rig_length(radial)
				support := rig_smooth(face / radius) * rig_smooth(1 - abs(along) / width)
				support *= rig_smooth((reach - radius) / (.12 * length))
				if support <= 0 {
					continue
				}
				row := &rig.weights[p][v]
				if next := joint_volume_row(row^, segment, upper, lower, helper, rig.profile.maximum_influences, support); next != nil {
					row^ = next
					changed = true
				}
			}
		}
	}
	return changed
}
