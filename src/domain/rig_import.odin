// Import normalization (HumanoidUp, HumanoidFacing): an imported character
// turned upright from its body geometry, then to face +Z from its feet.
package domain

import "core:math"
import "core:slice"
import "core:strings"

@(private = "file")
up_supports :: proc(character: ^Rig_Character, points: [][3]f32, up: [3]f32, center: [3]f32, reach: f32) -> bool {
	bottom, top := math.INF_F32, math.NEG_INF_F32
	for p in points {
		d := rig_dot(p, up)
		bottom = min(bottom, d)
		top = max(top, d)
	}
	height := top - bottom
	if height < 0.001 {
		return false
	}
	heads := sections_at(character, center, up, bottom, height, 0.92, reach)
	if len(heads) == 0 {
		return false
	}
	// LINQ's Sum of floats accumulates in double.
	total_sum: f64 = 0
	for s in heads {
		total_sum += f64(s.area)
	}
	total := f32(total_sum)
	if heads[0].area < total * 0.7 || heads[0].radius > height * 0.3 {
		return false
	}
	torsos := sections_at(character, center, up, bottom, height, 0.60, reach)
	if len(torsos) == 0 {
		return false
	}
	head, torso := heads[0].center, torsos[0].center
	horizontal :: proc(p, up: [3]f32) -> [3]f32 {
		return p - up * rig_dot(p, up)
	}
	if rig_length(horizontal(head - torso, up)) > height * 0.22 {
		return false
	}
	previous: Maybe([3]f32)
	evidence := 0
	for fraction in ([2]f32{0.25, 0.35}) {
		limbs := sections_at(character, center, up, bottom, height, fraction, reach)
		best := math.INF_F32
		direction: [3]f32
		for i in 0 ..< len(limbs) {
			for j in i + 1 ..< len(limbs) {
				a, b := limbs[i], limbs[j]
				delta := b.center - a.center
				length := rig_length(delta)
				if length < height * 0.06 || length > height * 0.45 || min(a.area, b.area) < max(a.area, b.area) * 0.2 {
					continue
				}
				if length < (a.radius + b.radius) * 1.1 {
					continue
				}
				offset := rig_length(horizontal((a.center + b.center) * 0.5 - torso, up))
				if offset > height * 0.2 || offset >= best {
					continue
				}
				direction = delta / length
				best = offset
			}
		}
		if !rig_finite_f(best) {
			continue
		}
		if prior, ok := previous.?; ok && abs(rig_dot(prior, direction)) < 0.85 {
			return false
		}
		previous = direction
		evidence += 1
	}
	return evidence > 0
}

// HumanoidUp.Find: the declared up unless a unique other axis is supported
// by a head, torso and paired lower limbs.
//
// Off the library's exact path a character is not stood on its body with a
// long tail for its head: its arms, chest and head are up there.
rig_humanoid_up :: proc(character: ^Rig_Character, exact := true) -> [3]f32 {
	points := rig_body_vertices(character, context.temp_allocator)
	if len(points) < 100 {
		return {0, 1, 0}
	}
	lo, hi := points[0], points[0]
	for p in points {
		lo = rig_vmin(lo, p)
		hi = rig_vmax(hi, p)
	}
	center := (lo + hi) * 0.5
	reach := rig_length(hi - lo)
	if up_supports(character, points, {0, 1, 0}, center, reach) {
		return {0, 1, 0}
	}
	candidate: Maybe([3]f32)
	for up in ([5][3]f32{{1, 0, 0}, {-1, 0, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1}}) {
		if !up_supports(character, points, up, center, reach) || !exact && upper_share(character, up) < RIG_UPPER_SHARE {
			continue
		}
		if _, found := candidate.?; found {
			return {0, 1, 0}
		}
		candidate = up
	}
	return candidate.? or_else [3]f32{0, 1, 0}
}

// The least share of a standing body's surface that is in its upper half.
RIG_UPPER_SHARE :: f32(.2)

@(private = "file")
upper_share :: proc(character: ^Rig_Character, up: [3]f32) -> f32 {
	bottom, top := math.INF_F32, math.NEG_INF_F32
	for m in character.meshes {
		if m.kind == .Body {
			for p in m.vertices {
				d := rig_dot(p, up)
				bottom, top = min(bottom, d), max(top, d)
			}
		}
	}
	middle := (bottom + top) / 2
	total, upper: f64
	for m in character.meshes {
		if m.kind != .Body {
			continue
		}
		for t := 0; t + 2 < len(m.triangles); t += 3 {
			a, b, c := m.vertices[m.triangles[t]], m.vertices[m.triangles[t + 1]], m.vertices[m.triangles[t + 2]]
			area := f64(rig_length(rig_cross(b - a, c - a)))
			total += area
			if rig_dot(a + b + c, up) / 3 > middle {
				upper += area
			}
		}
	}
	return total > 0 ? f32(upper / total) : 0
}

// Which way of the file is up: found from its skeleton or body, left as the
// file has it (Y once it is read), or said by hand.
Rig_Up :: enum u8 {
	Auto,
	Keep,
	Neg_Y,
	Pos_Z,
	Neg_Z,
	Pos_X,
	Neg_X,
}
RIG_UP_IDS := [Rig_Up]string{.Auto = "auto", .Keep = "keep", .Neg_Y = "-y", .Pos_Z = "+z", .Neg_Z = "-z", .Pos_X = "+x", .Neg_X = "-x"}

@(private = "file")
Turn :: enum {
	Upright_X,
	Upright_Neg_X,
	Upright_Neg_Y,
	Upright_Z,
	Upright_Neg_Z,
	Face_Left,
	Face_Right,
	Face_Back,
}

@(private = "file")
FACING_WARNING :: "The model did not face the front in its file, so it was turned to face it."

// A named skeleton knows which way its character faces: the toes point
// forward and the left limbs are on its left. Hair, a tail or a cape
// mislead the silhouette, never the joints. Return the pelvis index only
// for a recognised skeleton standing in the body, so it can anchor the
// character after the turn.
@(private = "file")
skeleton_facing :: proc(character: ^Rig_Character, presets: []Preset, low, high: [3]f32) -> (turn: Maybe(Turn), pelvis: Maybe(int)) {
	mapping, _, ok := rig_source_mapping(character, presets)
	if !ok {
		return
	}
	at :: proc(c: ^Rig_Character, m: ^Bone_Mapping, role: Role) -> [3]f32 {
		return c.existing_bones[m.bones[role]].position
	}
	height := high.y - low.y
	if at(character, &mapping, .Head).y - at(character, &mapping, .Hips).y < height * .15 {
		return
	}
	// An armature in another frame than its mesh reaches out of it.
	margin := [3]f32{height, height, height} * .05
	for role in Role.Hips ..= LAST_CORE_ROLE {
		if mapping.bones[role] < 0 {
			continue
		}
		joint := at(character, &mapping, role)
		if rig_vmin(joint, low - margin) != low - margin || rig_vmax(joint, high + margin) != high + margin {
			return
		}
	}
	flat :: proc(v: [3]f32) -> [3]f32 {
		return {v.x, 0, v.z}
	}
	feet: [3]f32
	if mapping.bones[.Toe_L] >= 0 && mapping.bones[.Toe_R] >= 0 {
		feet = flat(at(character, &mapping, .Toe_L) - at(character, &mapping, .Foot_L) + at(character, &mapping, .Toe_R) - at(character, &mapping, .Foot_R))
	}
	left := flat(at(character, &mapping, .Thigh_L) - at(character, &mapping, .Thigh_R) + at(character, &mapping, .Upper_Arm_L) - at(character, &mapping, .Upper_Arm_R))
	forward := feet
	if rig_length(feet) < height * .02 {
		// Left crossed with up.
		forward = {-left.z, 0, left.x}
	}
	length := rig_length(forward)
	if length < height * .02 {
		return
	}
	forward /= length
	switch {
	case forward.z >= .8:
	case forward.z <= -.8:
		turn = .Face_Back
	case forward.x <= -.8:
		turn = .Face_Left
	case forward.x >= .8:
		turn = .Face_Right
	}
	return turn, mapping.bones[.Hips]
}

@(private = "file")
sections_at :: proc(character: ^Rig_Character, center, up: [3]f32, bottom, height, fraction, reach: f32) -> []Rig_Section {
	origin := center + up * (bottom + height * fraction - rig_dot(center, up))
	list := make([dynamic]Rig_Section, 0, 8, context.temp_allocator)
	for s in rig_mesh_sections_cut(character, origin, up, reach, height * 1e-5, context.temp_allocator) {
		if s.area > height * height * 1e-6 {
			append(&list, s)
		}
	}
	slice.stable_sort_by(list[:], proc(a, b: Rig_Section) -> bool {return a.area > b.area})
	return list[:]
}

// Two legs standing side by side under the torso: the character faces
// along Z already, whatever trails behind it. A tail as thick as a calf
// pairs with one leg front to back, but never under the torso.
@(private = "file")
standing_torso :: proc(character: ^Rig_Character, bottom, height: f32) -> Maybe([3]f32) {
	lo, hi := rig_character_minimum(character), rig_character_maximum(character)
	center := (lo + hi) * .5
	reach := rig_length(hi - lo)
	up := [3]f32{0, 1, 0}
	knees := [2][]Rig_Section{sections_at(character, center, up, bottom, height, .25, reach), sections_at(character, center, up, bottom, height, .35, reach)}
	// Thighs can touch where the calves below them do not.
	calves := [1][]Rig_Section{sections_at(character, center, up, bottom, height, .15, reach)}
	// A tail held level is cut lengthwise, larger than the chest beside it.
	torsos := sections_at(character, center, up, bottom, height, .6, reach)
	for section in torsos {
		if section.area < torsos[0].area * .2 {
			break
		}
		beside, known := over_legs(section.center, knees[:], height)
		if !known {
			beside, _ = over_legs(section.center, calves[:], height)
		}
		if beside {
			return section.center
		}
		if known {
			return nil
		}
	}
	return nil
}

@(private = "file")
over_legs :: proc(torso: [3]f32, limbs_at: [][]Rig_Section, height: f32) -> (beside, known: bool) {
	for limbs in limbs_at {
		best := height * .08
		across := false
		paired := false
		for a, i in limbs {
			for b in limbs[i + 1:] {
				delta := b.center - a.center
				length := rig_length(delta)
				if length < height * .06 || length > height * .45 || length < (a.radius + b.radius) * 1.1 || min(a.radius, b.radius) < max(a.radius, b.radius) * RIG_CALF_PAIR_RATIO {
					continue
				}
				middle := (a.center + b.center) * .5 - torso
				if offset := math.sqrt(middle.x * middle.x + middle.z * middle.z); offset < best {
					best, paired = offset, true
					across = abs(delta.x) > abs(delta.z) * 2
				}
			}
		}
		if paired && !across {
			return false, true
		}
		known ||= paired
	}
	return known, known
}

@(private = "file")
turn_point :: proc(turn: Turn, p: [3]f32) -> [3]f32 {
	switch turn {
	case .Upright_X:
		return {-p.y, p.x, p.z}
	case .Upright_Neg_X:
		return {p.y, -p.x, p.z}
	case .Upright_Neg_Y:
		return {p.x, -p.y, -p.z}
	case .Upright_Z:
		return {p.x, p.z, -p.y}
	case .Upright_Neg_Z:
		return {p.x, -p.z, p.y}
	case .Face_Left:
		// sign 1: (z, y, -x)
		return {p.z, p.y, -p.x}
	case .Face_Right:
		return {-p.z, p.y, p.x}
	case .Face_Back:
		return {-p.x, p.y, -p.z}
	}
	return p
}

// HumanoidFacing.Reorient: positions and corner normals turned, a warning
// added; the character is changed in place (its arrays are its own).
@(private = "file")
reorient :: proc(character: ^Rig_Character, turn: Turn, warning: string) {
	axes := file_axes(character)
	for &axis in axes {
		axis = turn_point(turn, axis)
	}
	character.file_axes = axes
	rotation := rig_q_from_rows(turn_point(turn, {1, 0, 0}), turn_point(turn, {0, 1, 0}), turn_point(turn, {0, 0, 1}))
	for &b in character.existing_bones {
		b.position = turn_point(turn, b.position)
		b.rotation = rotation * b.rotation
	}
	for m in character.meshes {
		for &p in m.vertices {
			p = turn_point(turn, p)
		}
		for &n in m.corner_normals {
			n = turn_point(turn, n)
		}
		for morph in m.morphs {
			for &d in morph.deltas {
				d = turn_point(turn, d)
			}
			for &n in morph.normal_deltas {
				n = turn_point(turn, n)
			}
		}
	}
	if warning == "" {
		return
	}
	rig_import_warn(character, warning)
}

// A unit the file does not state is the one the user says, else one the body's
// size allows, as it is for whatever else opens the file (body_unit). A note says
// what it was taken for, and that of a size few bodies have.
rig_settle_unit :: proc(character: ^Rig_Character, file: string, said := Unit_Said{}, person := false) {
	was := character.source_unit_cm / 100
	if character.source_unit_stated || was <= 0 {
		if said.meters > 0 && said.meters != was {
			rig_import_warn(character, unit_stated_note(file, was))
		}
		return
	}
	extent := rig_character_maximum(character) - rig_character_minimum(character)
	size := max(extent.x, extent.y, extent.z) / character.source_unit_cm
	unit := body_unit({unit_meters = was}, size, said, person)
	if unit == was {
		if note := unit_size_note(file, size, unit); note != "" && said == {} {
			rig_import_warn(character, note)
		}
		return
	}
	factor := unit / was
	for &b in character.existing_bones {
		b.position *= factor
	}
	for m in character.meshes {
		for &p in m.vertices {
			p *= factor
		}
		for morph in m.morphs {
			for &d in morph.deltas {
				d *= factor
			}
		}
	}
	character.source_unit_cm *= factor
	rig_import_warn(character, unit_note(file, size, was, unit, said))
}

@(private = "file")
rig_import_warn :: proc(character: ^Rig_Character, warning: string) {
	warnings := make([]string, len(character.import_warnings) + 1)
	copy(warnings, character.import_warnings)
	warnings[len(warnings) - 1] = warning
	character.import_warnings = warnings
}

@(private = "file")
file_axes :: proc(character: ^Rig_Character) -> [3][3]f32 {
	return character.file_axes == {} ? {{1, 0, 0}, {0, 1, 0}, {0, 0, 1}} : character.file_axes
}

// The direction of the file that now points along this axis.
@(private = "file")
file_direction :: proc(character: ^Rig_Character, axis: [3]f32) -> (d: [3]f32) {
	for a, i in file_axes(character) {
		d[i] = math.round(rig_dot(a, axis))
	}
	return
}

@(private = "file")
main_axis :: proc(v: [3]f32) -> (axis: [3]f32) {
	best := 0
	for i in 1 ..< 3 {
		if abs(v[i]) > abs(v[best]) {
			best = i
		}
	}
	axis[best] = v[best] < 0 ? -1 : 1
	return
}

@(private = "file")
up_axis :: proc(up: Rig_Up) -> [3]f32 {
	switch up {
	case .Auto, .Keep:
	case .Neg_Y:
		return {0, -1, 0}
	case .Pos_Z:
		return {0, 0, 1}
	case .Neg_Z:
		return {0, 0, -1}
	case .Pos_X:
		return {1, 0, 0}
	case .Neg_X:
		return {-1, 0, 0}
	}
	return {0, 1, 0}
}

@(private = "file")
up_turn :: proc(up: [3]f32) -> (turn: Turn, needed: bool) {
	switch up {
	case {1, 0, 0}:
		return .Upright_X, true
	case {-1, 0, 0}:
		return .Upright_Neg_X, true
	case {0, -1, 0}:
		return .Upright_Neg_Y, true
	case {0, 0, 1}:
		return .Upright_Z, true
	case {0, 0, -1}:
		return .Upright_Neg_Z, true
	}
	return
}

@(private = "file")
up_named :: proc(axis: [3]f32) -> Rig_Up {
	for up in Rig_Up {
		if up != .Auto && up_axis(up) == axis {
			return up
		}
	}
	return .Keep
}

// Which way of its file a character stands on now, however that was found.
rig_up_now :: proc(character: ^Rig_Character) -> Rig_Up {
	return up_named(file_direction(character, {0, 1, 0}))
}

// The up direction that puts this point of the character, its head, on top.
rig_up_with_head_at :: proc(character: ^Rig_Character, head: [3]f32) -> Rig_Up {
	middle: [3]f64
	total: f64
	for &m in character.meshes {
		if m.kind != .Body || m.hidden {
			continue
		}
		for t := 0; t + 2 < len(m.triangles); t += 3 {
			a, b, c := m.vertices[m.triangles[t]], m.vertices[m.triangles[t + 1]], m.vertices[m.triangles[t + 2]]
			area := f64(rig_length(rig_cross(b - a, c - a)))
			sum := a + b + c
			middle += {f64(sum.x), f64(sum.y), f64(sum.z)} * area / 3
			total += area
		}
	}
	if total <= 0 {
		return rig_up_now(character)
	}
	middle /= total
	return up_named(file_direction(character, main_axis(head - {f32(middle.x), f32(middle.y), f32(middle.z)})))
}

// The front direction that turns this place on the surface to the front.
// toward points from the surface to who looks at it: only what faces them
// counts, over an area large enough for a nose or a fold not to decide.
rig_front_with_face_at :: proc(character: ^Rig_Character, point, toward: [3]f32) -> Creature_Facing {
	size := rig_character_maximum(character) - rig_character_minimum(character)
	radius := max(size.x, size.y, size.z) * .06
	normal: [3]f32
	for &m in character.meshes {
		if m.hidden {
			continue
		}
		for t := 0; t + 2 < len(m.triangles); t += 3 {
			a, b, c := m.vertices[m.triangles[t]], m.vertices[m.triangles[t + 1]], m.vertices[m.triangles[t + 2]]
			if rig_distance((a + b + c) / 3, point) > radius {
				continue
			}
			if n := rig_cross(b - a, c - a); rig_dot(n, toward) > 0 {
				normal += n
			}
		}
	}
	normal.y = 0
	if rig_length(normal) == 0 {
		normal = {toward.x, 0, toward.z}
	}
	return front_named(character, main_axis(normal))
}

// Which way of its file a character faces now, however that was found.
rig_front_now :: proc(character: ^Rig_Character) -> Creature_Facing {
	return front_named(character, {0, 0, 1})
}

// The front direction that has a character face the other way than it does now.
rig_front_opposite :: proc(character: ^Rig_Character) -> Creature_Facing {
	return front_named(character, {0, 0, -1})
}

// The front direction that turns this axis of the character as it stands now
// to the front.
@(private = "file")
front_named :: proc(character: ^Rig_Character, axis: [3]f32) -> Creature_Facing {
	front := file_direction(character, axis)
	if turn, needed := up_turn(file_direction(character, {0, 1, 0})); needed {
		front = turn_point(turn, front)
	}
	switch front {
	case {0, 0, -1}:
		return .Neg_Z
	case {1, 0, 0}:
		return .Pos_X
	case {-1, 0, 0}:
		return .Neg_X
	}
	return .Pos_Z
}

// Move the mesh and all rest joints together before proxying and fitting.
// Normals and blend shape deltas are vectors, not positions.
@(private = "file")
center_character :: proc(character: ^Rig_Character, center: [3]f32) {
	move_character(character, {center.x, 0, center.z})
}

// The origin of a file whose character lies can be anywhere along the body
// once it stands.
@(private = "file")
ground_character :: proc(character: ^Rig_Character) {
	low, high := math.INF_F32, math.NEG_INF_F32
	for m in character.meshes {
		if m.kind == .Body {
			for p in m.vertices {
				low, high = min(low, p.y), max(high, p.y)
			}
		}
	}
	if high > low && abs(low) > (high - low) * .05 {
		move_character(character, {0, low, 0})
	}
}

@(private = "file")
move_character :: proc(character: ^Rig_Character, offset: [3]f32) {
	if offset == {} {
		return
	}
	for &b in character.existing_bones {
		b.position -= offset
	}
	for m in character.meshes {
		for &p in m.vertices {
			p -= offset
		}
	}
}

// Without a recognised pelvis, preserve an already local authoring origin.
// For distant camera-space bodies, prefer the torso above a pair of legs
// to bounds that may also include wings or a long tail.
@(private = "file")
center_distant_character :: proc(character: ^Rig_Character) {
	low, high := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}, [3]f32{math.NEG_INF_F32, math.NEG_INF_F32, math.NEG_INF_F32}
	for m in character.meshes {
		if m.kind != .Body {
			continue
		}
		for p in m.vertices {
			low = rig_vmin(low, p)
			high = rig_vmax(high, p)
		}
	}
	if low.y >= high.y {
		return
	}
	height := high.y - low.y
	center := (low + high) * .5
	distant :: proc(p: [3]f32, height: f32) -> bool {
		return rig_length({p.x, 0, p.z}) > height * RIG_CENTER_TOLERANCE
	}
	if !distant(center, height) {
		return
	}
	if torso, ok := standing_torso(character, low.y, height).?; ok {
		if !distant(torso, height) {
			return
		}
		center = torso
	}
	center_character(character, center)
	rig_import_warn(character, "The character stood far from the origin and was moved over it.")
}

// How far (in heights) a character may stand from the origin before it is
// moved over it.
RIG_CENTER_TOLERANCE :: f32(.25)

// A named skeleton knows which way is up: its head is above its hips. Tall
// ears, horns or a crest break the silhouette's test for a head, never the
// joints. known is false for a skeleton no preset names, one whose spine
// leans between two axes, and an armature in another frame than its mesh.
@(private = "file")
skeleton_up :: proc(character: ^Rig_Character, presets: []Preset) -> (up: [3]f32, known: bool) {
	mapping, _, ok := rig_source_mapping(character, presets)
	if !ok {
		return
	}
	low, high := rig_character_minimum(character), rig_character_maximum(character)
	size := high - low
	reach := max(size.x, size.y, size.z) * .05
	margin := [3]f32{reach, reach, reach}
	for role in Role.Hips ..= LAST_CORE_ROLE {
		if mapping.bones[role] < 0 {
			continue
		}
		joint := character.existing_bones[mapping.bones[role]].position
		if rig_vmin(joint, low - margin) != low - margin || rig_vmax(joint, high + margin) != high + margin {
			return
		}
	}
	spine := character.existing_bones[mapping.bones[.Head]].position - character.existing_bones[mapping.bones[.Hips]].position
	length := rig_length(spine)
	if length < 1e-6 {
		return
	}
	spine /= length
	for axis in 0 ..< 3 {
		if abs(spine[axis]) >= .8 {
			up[axis] = spine[axis] > 0 ? 1 : -1
			return up, true
		}
	}
	return
}

rig_creature_orient :: proc(c: ^Rig_Character, kind: Creature_Kind, facing: Creature_Facing) {
	direction := facing
	if direction == .Auto && kind != .Existing && kind != .Generic && kind != .Snake {
		direction = creature_facing(c, kind)
	}
	switch direction {
	case .Auto, .Pos_Z:
	case .Neg_Z:
		reorient(c, .Face_Back, "It was turned by 180 degrees to face the front.")
	case .Pos_X:
		reorient(c, .Face_Right, "It was turned by 90 degrees to face the front.")
	case .Neg_X:
		reorient(c, .Face_Left, "It was turned by 90 degrees to face the front.")
	}
}

// HumanoidFacing.Normalize: up from the body geometry, then an unambiguous
// quarter turn so the feet point at +Z. Off the library's exact path, a
// named skeleton decides up, facing and horizontal origin. Legs standing
// side by side are never turned. A chosen up or front is taken as it is; the
// front is that of the character once it stands.
rig_humanoid_normalize :: proc(character: ^Rig_Character, presets: []Preset = nil, exact := true, chosen := Rig_Up.Auto, front := Creature_Facing.Auto) {
	// Unrecognised mesh names default to Body. An alternate outfit or a
	// prop parked offstage must not become part of the silhouette. Leave
	// the mesh and its skin in place for body groups. Some files hide the
	// only body, so don't discard it when there is no visible substitute.
	if !exact && rig_has_hidden(character) {
		visible := 0
		for m in character.meshes {
			if !m.hidden && m.kind == .Body && len(m.triangles) > 0 {
				visible += len(m.vertices)
			}
		}
		if visible >= 20 {
			for &m in character.meshes {
				if m.hidden && m.kind == .Body {
					m.kind = .Accessory
				}
			}
		}
	}
	up := up_axis(chosen)
	if chosen == .Auto {
		named := false
		if !exact {
			up, named = skeleton_up(character, presets)
		}
		if !named {
			up = rig_humanoid_up(character, exact)
		}
	}
	if turn, needed := up_turn(up); needed {
		reorient(character, turn, chosen == .Auto ? "The character was turned upright. If that is wrong, choose another up direction." : "")
		if !exact {
			ground_character(character)
		}
	}
	#partial switch front {
	case .Neg_Z:
		reorient(character, .Face_Back, "")
	case .Pos_X:
		reorient(character, .Face_Right, "")
	case .Neg_X:
		reorient(character, .Face_Left, "")
	}
	if !exact && len(presets) > 0 {
		turn, pelvis := skeleton_facing(character, presets, rig_character_minimum(character), rig_character_maximum(character))
		if i, known := pelvis.?; known {
			if t, turned := turn.?; turned && front == .Auto {
				reorient(character, t, FACING_WARNING)
			}
			center_character(character, character.existing_bones[i].position)
			return
		}
	}
	defer if !exact {
		center_distant_character(character)
	}
	if front != .Auto {
		return
	}
	body := rig_body_vertices(character, context.temp_allocator)
	if len(body) < 100 {
		return
	}
	bottom, top := math.INF_F32, math.NEG_INF_F32
	for p in body {
		bottom = min(bottom, p.y)
		top = max(top, p.y)
	}
	height := top - bottom
	legs := make([dynamic][3]f32, 0, len(body) / 4, context.temp_allocator)
	seen := make(map[[3]f32]bool, len(body) / 4, context.temp_allocator)
	for p in body {
		if p.y > bottom + height * 0.15 && p.y < bottom + height * 0.35 && !(p in seen) {
			seen[p] = true
			append(&legs, p)
		}
	}
	if len(legs) < 20 {
		return
	}
	center := rig_mean(legs[:])
	x_variance, z_variance: f64
	for p in legs {
		x_variance += f64((p.x - center.x) * (p.x - center.x))
		z_variance += f64((p.z - center.z) * (p.z - center.z))
	}
	if f32(z_variance / f64(len(legs))) < f32(x_variance / f64(len(legs))) * 3 {
		return
	}
	zs := make([]f32, len(legs), context.temp_allocator)
	for p, i in legs {
		zs[i] = p.z
	}
	slice.sort(zs)
	n := f32(len(zs) - 1)
	middle := (zs[int(n * 0.1)] + zs[int(n * 0.9)]) * 0.5
	near := 0
	for p in legs {
		if abs(p.z - middle) < height * 0.012 {
			near += 1
		}
	}
	if f32(near) > f32(len(legs)) * 0.15 {
		return
	}
	feet := make([dynamic]f32, 0, 256, context.temp_allocator)
	for p in body {
		if p.y < bottom + height * 0.07 {
			append(&feet, p.x)
		}
	}
	if len(feet) < 8 {
		return
	}
	slice.sort(feet[:])
	fn := f32(len(feet) - 1)
	forward := (feet[int(fn * 0.1)] + feet[int(fn * 0.9)]) * 0.5 - center.x
	if separated, ok := separated_feet_forward(character, bottom, height, middle).?; ok {
		forward = separated
	}
	if abs(forward) < height * 0.012 || !exact && standing_torso(character, bottom, height) != nil {
		return
	}
	reorient(character, forward < 0 ? .Face_Left : .Face_Right, exact ? "The character was turned to face forward." : FACING_WARNING)
}

// The smallest radius ratio of two sections taken for a pair of calves.
RIG_CALF_PAIR_RATIO :: f32(.6)

@(private = "file")
separated_feet_forward :: proc(character: ^Rig_Character, bottom, height, middle: f32) -> Maybe(f32) {
	lo, hi := rig_character_minimum(character), rig_character_maximum(character)
	origin := (lo + hi) * 0.5
	origin.y = bottom + height * 0.25
	sections := rig_mesh_sections_cut(character, origin, {0, 1, 0}, rig_length(hi - lo), height * 1e-5, context.temp_allocator)
	if len(sections) <= 2 {
		return nil
	}
	left, right: Maybe(Rig_Section)
	for s in sections {
		if s.center.z > middle + height * 0.025 {
			if l, ok := left.?; !ok || s.center.z < l.center.z {
				left = s
			}
		}
		if s.center.z < middle - height * 0.025 {
			if r, ok := right.?; !ok || s.center.z > r.center.z {
				right = s
			}
		}
	}
	l, has_left := left.?
	r, has_right := right.?
	if !has_left || !has_right {
		return nil
	}
	// The two calves are a pair. A tail, a cape or a staff behind one leg
	// is far thinner, and pairing a leg with it turns a character that
	// already faces forward a quarter turn (the library does: catgirl's
	// tail makes its legs look separated front to back).
	if min(l.radius, r.radius) < max(l.radius, r.radius) * RIG_CALF_PAIR_RATIO {
		return nil
	}
	mesh := rig_merge(rig_body_meshes(character, context.temp_allocator), context.temp_allocator)
	neighbors := rig_neighbors(mesh, height * 1e-5, context.temp_allocator)
	visited := make([]bool, len(mesh.vertices), context.temp_allocator)
	queue := make([dynamic]i32, 0, 1024, context.temp_allocator)
	for section in ([2]Rig_Section{l, r}) {
		seed := -1
		distance := math.INF_F32
		for p, i in mesh.vertices {
			if d := rig_distance_sq(p, section.center); d < distance {
				seed = i
				distance = d
			}
		}
		if seed < 0 || distance > height * height * 0.08 * 0.08 {
			return nil
		}
		if !visited[seed] {
			visited[seed] = true
			append(&queue, i32(seed))
		}
	}
	for head := 0; head < len(queue); head += 1 {
		for next in rig_neighbors_of(neighbors, int(queue[head])) {
			if !visited[next] && mesh.vertices[next].y < bottom + height * 0.4 {
				visited[next] = true
				append(&queue, next)
			}
		}
	}
	feet := make([dynamic]f32, 0, 256, context.temp_allocator)
	for p, i in mesh.vertices {
		if visited[i] && p.y < bottom + height * 0.07 {
			append(&feet, p.x)
		}
	}
	if len(feet) < 8 {
		return nil
	}
	slice.sort(feet[:])
	n := f32(len(feet) - 1)
	return (feet[int(n * 0.1)] + feet[int(n * 0.9)]) * 0.5 - (l.center.x + r.center.x) * 0.5
}

// Whether a file is one the rigger reads (ModelImporter.CanImport).
rig_can_import :: proc(path: string) -> bool {
	lower := strings.to_lower(path, context.temp_allocator)
	return strings.has_suffix(lower, ".fbx") || strings.has_suffix(lower, ".obj") || strings.has_suffix(lower, ".gltf") || strings.has_suffix(lower, ".glb") || strings.has_suffix(lower, ".mdl")
}

RIG_MAXIMUM_IMPORT_BYTES :: 512 * 1024 * 1024
