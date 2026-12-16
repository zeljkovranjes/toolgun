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
rig_humanoid_up :: proc(character: ^Rig_Character) -> [3]f32 {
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
		if !up_supports(character, points, up, center, reach) {
			continue
		}
		if _, found := candidate.?; found {
			return {0, 1, 0}
		}
		candidate = up
	}
	return candidate.? or_else [3]f32{0, 1, 0}
}

@(private = "file")
Turn :: enum {
	Upright_X,
	Upright_Neg_X,
	Upright_Neg_Y,
	Upright_Z,
	Upright_Neg_Z,
	Face_Left,
	Face_Right,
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
	}
	return p
}

// HumanoidFacing.Reorient: positions and corner normals turned, a warning
// added; the character is changed in place (its arrays are its own).
@(private = "file")
reorient :: proc(character: ^Rig_Character, turn: Turn, warning: string) {
	for &b in character.existing_bones {
		b.position = turn_point(turn, b.position)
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
	warnings := make([]string, len(character.import_warnings) + 1)
	copy(warnings, character.import_warnings)
	warnings[len(warnings) - 1] = warning
	character.import_warnings = warnings
}

// Not in the library: a character standing far from the origin moved over
// it, its height kept. Camera-space bodies (SAM 3D Body puts one metres
// down the view axis) come in like that, and the detectors place the root,
// the feet and an arm's landmarks on the origin's X and Z, which leaves
// them out of the body. Returns whether it moved.
rig_humanoid_center :: proc(character: ^Rig_Character) -> bool {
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
	if low.y > high.y {
		return false
	}
	center := (low + high) * .5
	offset := [3]f32{center.x, 0, center.z}
	if rig_length(offset) <= (high.y - low.y) * RIG_CENTER_TOLERANCE {
		return false
	}
	for &b in character.existing_bones {
		b.position -= offset
	}
	for m in character.meshes {
		for &p in m.vertices {
			p -= offset
		}
	}
	warnings := make([]string, len(character.import_warnings) + 1)
	copy(warnings, character.import_warnings)
	warnings[len(warnings) - 1] = "The character stood far from the origin and was moved over it."
	character.import_warnings = warnings
	return true
}

// How far (in heights) a character may stand from the origin before it is
// moved over it.
RIG_CENTER_TOLERANCE :: f32(.25)

// HumanoidFacing.Normalize: up from the body geometry, then an unambiguous
// quarter turn so the feet point at +Z.
rig_humanoid_normalize :: proc(character: ^Rig_Character) {
	up := rig_humanoid_up(character)
	if up != {0, 1, 0} {
		turn: Turn
		switch {
		case up == {1, 0, 0}:
			turn = .Upright_X
		case up == {-1, 0, 0}:
			turn = .Upright_Neg_X
		case up == {0, -1, 0}:
			turn = .Upright_Neg_Y
		case up == {0, 0, 1}:
			turn = .Upright_Z
		case:
			turn = .Upright_Neg_Z
		}
		reorient(character, turn, "The character's up direction was corrected from its body geometry.")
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
	if abs(forward) < height * 0.012 {
		return
	}
	reorient(character, forward < 0 ? .Face_Left : .Face_Right, "The character was turned to face forward.")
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
	return strings.has_suffix(lower, ".fbx") || strings.has_suffix(lower, ".obj") || strings.has_suffix(lower, ".gltf") || strings.has_suffix(lower, ".glb")
}

RIG_MAXIMUM_IMPORT_BYTES :: 512 * 1024 * 1024
