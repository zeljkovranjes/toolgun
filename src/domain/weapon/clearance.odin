package weapon

import "core:math"

// ---- the weapon kept clear of the head and body ----------------------------------------------
//
// A weapon rides the firing hand: wherever the hold and the clips put the
// hand, the weapon goes with it. Nothing kept it out of the body: the bat
// swing's hammer head sat in the Citizen's face, the katana's blade crossed
// it, the RPG7's tube ran through its jaw and the P90's stock sat inside its
// shoulder. The head, neck and trunk are capsules on their bones; the solve
// keeps the weapon's surface out of them by a margin in the hold pose and in
// every frame of the clips the character plays.

Body_Part :: enum u8 {
	Head,
	Neck,
	Chest,
	Belly,
	Hips,
}

// A capsule on a bone: its ends in the bone's space and its radius, in.
Bone_Capsule :: struct {
	bone:   string,
	a, b:   Vec3,
	radius: f32,
}

// The characters' heads, necks and trunks, measured from their meshes (the
// vertices each bone carries most, in its rest frame; the bones' x runs up
// the body and y forward). The Citizen is a bean about 7 in round from the
// hips to the top of its head, which rises 15 in above the head bone. The
// Human's head is 8 in across and 9 deep with the nose, its chest 13 wide
// and 10 deep.
BODY_CAPSULES := [Character_Kind][Body_Part]Bone_Capsule {
	.Citizen = {
		.Head  = {"head", {3.9, 0.7, 0}, {8.8, 0.7, 0}, 6.6},
		.Neck  = {"neck_0", {0.3, 0.65, 0}, {3.4, 0.65, 0}, 6.0},
		.Chest = {"spine_2", {2.8, 0.25, -0.2}, {2.8, 0.25, 0.2}, 7.0},
		.Belly = {"spine_0", {3.1, 0.25, -0.1}, {3.1, 0.25, 0.1}, 7.0},
		.Hips  = {"pelvis", {0.5, 0.2, -0.15}, {0.5, 0.2, 0.15}, 7.1},
	},
	.Human = {
		.Head  = {"head", {2.9, 0.9, 0}, {4.2, 0.9, 0}, 4.3},
		.Neck  = {"neck_0", {0, -0.1, 0}, {1.8, -0.1, 0}, 3.4},
		.Chest = {"spine_2", {3.5, -0.55, -1.6}, {3.5, -0.55, 1.6}, 5.1},
		.Belly = {"spine_0", {1.9, 0.1, -1.6}, {1.9, 0.1, 1.6}, 4.9},
		.Hips  = {"pelvis", {-0.9, -0.4, -1.85}, {-0.9, -0.4, 1.85}, 5.3},
	},
}

// How far the weapon stays out of each part, in: a few inches from the head
// and neck; the trunk may be touched (a stock rests on the shoulder), not
// entered.
BODY_MARGIN := [Body_Part]f32 {
	.Head  = 2,
	.Neck  = 1.5,
	.Chest = 0,
	.Belly = 0,
	.Hips  = 0,
}

Capsule3 :: struct {
	a, b:   Vec3,
	radius: f32,
}

// A pose of the character as the weapon in the firing hand meets it, in the
// hand bone's space: the body's capsules, its facing and up, and the
// forearm from the wrist toward the elbow. rest marks the weapon at rest
// (an idle), where its direction is judged as well as its clearance.
Hold_Frame :: struct {
	body:    [Body_Part]Capsule3,
	forward: Vec3,
	up:      Vec3,
	elbow:   Vec3,
	rest:    bool,
}

// The body's facing and up in a bone's own space (the hips'), read off the
// hold pose, so any pose of the same skeleton gives them.
Body_Facing :: struct {
	bone:    string,
	forward: Vec3,
	up:      Vec3,
}

body_facing :: proc(s: ^Skeleton, world: []XForm, forward, up: Vec3) -> Body_Facing {
	bone := index_of(s^, BODY_CAPSULES[.Citizen][.Hips].bone)
	if bone < 0 {
		bone = 0
	}
	r := conj(world[bone].rot)
	return {s.bones[bone].name, rotate(r, forward), rotate(r, up)}
}

// A pose of named bones (any space; positions in units scale inches long)
// as the firing hand meets it. False without the hand, the forearm or a
// part's bone.
hold_frame :: proc(kind: Character_Kind, names: []string, world: []XForm, scale: f32, hand, forearm: string, facing: Body_Facing, rest: bool) -> (frame: Hold_Frame, ok: bool) {
	find :: proc(names: []string, name: string) -> int {
		for n, i in names {
			if n == name {
				return i
			}
		}
		return -1
	}
	h, f, b := find(names, hand), find(names, forearm), find(names, facing.bone)
	if h < 0 || f < 0 || b < 0 {
		return {}, false
	}
	at :: proc(x: XForm, scale: f32) -> XForm {return {x.pos * scale, x.rot}}
	into := inverse(at(world[h], scale))
	for c, part in BODY_CAPSULES[kind] {
		i := find(names, c.bone)
		if i < 0 {
			return {}, false
		}
		bone := compose(into, at(world[i], scale))
		frame.body[part] = {transform_point(bone, c.a), transform_point(bone, c.b), c.radius}
	}
	facing_rot := q_mul(into.rot, world[b].rot)
	frame.forward = rotate(facing_rot, facing.forward)
	frame.up = rotate(facing_rot, facing.up)
	frame.elbow = safe_normalize(transform_point(into, world[f].pos * scale), {})
	frame.rest = rest
	return frame, true
}

// The hold frame of a pose of the character's own skeleton.
hold_frame_of :: proc(kind: Character_Kind, s: ^Skeleton, world: []XForm, rig: ^Character_Rig, facing: Body_Facing, rest: bool) -> (Hold_Frame, bool) {
	names := make([]string, len(s.bones), context.temp_allocator)
	for b, i in s.bones {
		names[i] = b.name
	}
	return hold_frame(kind, names, world, 1, s.bones[rig.right.hand].name, s.bones[rig.right.lower_arm].name, facing, rest)
}

// Points over the weapon's surface, no further apart than spacing along and
// across each triangle, one per cell of that size: what the clearance
// measures.
weapon_samples :: proc(a: ^Weapon_Analysis, spacing: f32 = 0.6, allocator := context.allocator) -> []Vec3 {
	mesh := a.asset.mesh
	cells := make(map[[3]i32]Vec3, 1024, context.temp_allocator)
	put :: proc(cells: ^map[[3]i32]Vec3, p: Vec3, spacing: f32) {
		key := [3]i32{i32(math.floor(p.x / spacing)), i32(math.floor(p.y / spacing)), i32(math.floor(p.z / spacing))}
		if key not_in cells {
			cells[key] = p
		}
	}
	for t in a.weapon_triangles {
		p0 := mesh.positions[mesh.indices[t * 3]]
		p1 := mesh.positions[mesh.indices[t * 3 + 1]]
		p2 := mesh.positions[mesh.indices[t * 3 + 2]]
		n := int(math.ceil(max(distance(p0, p1), distance(p1, p2), distance(p2, p0)) / spacing))
		n = clamp(n, 1, 64)
		for i in 0 ..= n {
			for j in 0 ..= n - i {
				u, v := f32(i) / f32(n), f32(j) / f32(n)
				put(&cells, p0 + (p1 - p0) * u + (p2 - p0) * v, spacing)
			}
		}
	}
	out := make([]Vec3, len(cells), allocator)
	i := 0
	for _, p in cells {
		out[i] = p
		i += 1
	}
	return out
}

@(private = "file")
segment_point_distance :: #force_inline proc "contextless" (p, a, b: Vec3) -> f32 {
	ab := b - a
	t := clamp(dot(p - a, ab) / max(dot(ab, ab), 1e-9), 0, 1)
	return length(p - (a + ab * t))
}

// How far the weapon's surface (points in the weapon's space, the weapon at
// weapon_xf in the capsules' space) stays out of each part beyond its
// margin, the worst first: negative where it comes closer than the margin.
Body_Gap :: struct {
	// The gap beyond the margin, and the plain distance to the part's
	// surface (negative inside it), in.
	over:  f32,
	gap:   f32,
	part:  Body_Part,
	frame: int,
}

// At rest (an idle) the weapon keeps this much further from the head and
// neck: the sledgehammer's head 2 in in front of the Citizen's eye still
// read as at its face.
REST_EXTRA_MARGIN :: f32(1)

body_gap :: proc(points: []Vec3, weapon_xf: XForm, body: [Body_Part]Capsule3, rest := false) -> (worst: Body_Gap) {
	worst.over = F32_MAX
	worst.gap = F32_MAX
	into := inverse(weapon_xf)
	for c, part in body {
		a, b := transform_point(into, c.a), transform_point(into, c.b)
		margin := BODY_MARGIN[part] + (rest && (part == .Head || part == .Neck) ? REST_EXTRA_MARGIN : 0)
		for p in points {
			d := segment_point_distance(p, a, b) - c.radius
			if over := d - margin; over < worst.over {
				worst = {over, d, part, 0}
			}
		}
	}
	return
}

// The worst gap over frames (the weapon at weapon_in_hand in each).
frames_gap :: proc(points: []Vec3, weapon_in_hand: XForm, frames: []Hold_Frame) -> (worst: Body_Gap) {
	worst.over = F32_MAX
	worst.gap = F32_MAX
	for &f, i in frames {
		g := body_gap(points, weapon_in_hand, f.body)
		if g.over < worst.over {
			worst = g
			worst.frame = i
		}
	}
	return
}

// The body's capsules on a pose of the character's skeleton, in its space.
body_capsules :: proc(kind: Character_Kind, s: ^Skeleton, world: []XForm) -> (body: [Body_Part]Capsule3, ok: bool) {
	for c, part in BODY_CAPSULES[kind] {
		i := index_of(s^, c.bone)
		if i < 0 {
			return {}, false
		}
		body[part] = {transform_point(world[i], c.a), transform_point(world[i], c.b), c.radius}
	}
	return body, true
}

// The shortest move (world space, along the body's right, forward and down
// and their halves, up to MAX_CLEAR_MOVE) that takes a weapon held at
// weapon_world out of the body by every part's margin; zero when it is
// out already, and the best found when no move up to the limit is enough.
MAX_CLEAR_MOVE :: f32(8)

clear_move :: proc(points: []Vec3, weapon_world: XForm, body: [Body_Part]Capsule3, forward, up: Vec3) -> (move: Vec3, gap: Body_Gap) {
	gap = body_gap(points, weapon_world, body)
	if gap.over >= 0 {
		return {}, gap
	}
	right := normalize(cross(forward, up))
	dirs := [?]Vec3{right, forward, -up, normalize(right - up), normalize(right + forward), normalize(forward - up), normalize(right + forward - up)}
	best := gap
	for step in 1 ..= int(MAX_CLEAR_MOVE / 0.25) {
		d := f32(step) * 0.25
		found := false
		for dir in dirs {
			moved := weapon_world
			moved.pos += dir * d
			g := body_gap(points, moved, body)
			if g.over >= 0 && (!found || g.over > best.over) {
				move, best, found = dir * d, g, true
			} else if !found && g.over > best.over {
				move, best = dir * d, g
			}
		}
		if found {
			break
		}
	}
	return move, best
}

// ---- how a hand holds a melee weapon ---------------------------------------------------------

// A blade's flat (the thinnest of the weapon's cross axes) and its edge (the
// thinner side across the other axis), in the weapon's space. has_flat is
// false for a weapon about as thick as it is wide past the grip (a bat, a
// round haft); has_edge is false for a blade as thick on both sides (two
// edges, or a hammer's head).
Blade :: struct {
	flat:     Vec3,
	edge:     Vec3,
	has_flat: bool,
	has_edge: bool,
}

blade_of :: proc(a: ^Weapon_Analysis) -> (blade: Blade) {
	p, ok := a.primary.?
	if !ok || !analysis_bladed(a) {
		return
	}
	mesh := a.asset.mesh
	from := p.surface.center.x + MELEE_FIST
	lo, hi := Vec3{F32_MAX, F32_MAX, F32_MAX}, Vec3{-F32_MAX, -F32_MAX, -F32_MAX}
	for t in a.weapon_triangles {
		for c in 0 ..< 3 {
			v := mesh.positions[mesh.indices[t * 3 + c]]
			if v.x > from {
				lo, hi = vmin(lo, v), vmax(hi, v)
			}
		}
	}
	if lo.x > hi.x {
		return
	}
	size := hi - lo
	thin, wide := 1, 2
	if size.z < size.y {
		thin, wide = 2, 1
	}
	if size[thin] > size[wide] * 0.5 {
		return
	}
	blade.has_flat = true
	blade.flat[thin] = 1
	// The edge: of the two sides across the wide axis, the one whose outer
	// third is thinner across the flat.
	mid := (lo + hi) * 0.5
	sum, count: [2]f32
	for t in a.weapon_triangles {
		for c in 0 ..< 3 {
			v := mesh.positions[mesh.indices[t * 3 + c]]
			off := (v[wide] - mid[wide]) / (size[wide] * 0.5)
			if v.x <= from || abs(off) < 0.6 {
				continue
			}
			side := off > 0 ? 1 : 0
			sum[side] += abs(v[thin] - mid[thin])
			count[side] += 1
		}
	}
	if count[0] < 4 || count[1] < 4 {
		return
	}
	thick := [2]f32{sum[0] / count[0], sum[1] / count[1]}
	if min(thick[0], thick[1]) > max(thick[0], thick[1]) * 0.75 {
		return
	}
	blade.has_edge = true
	blade.edge[wide] = thick[1] < thick[0] ? 1 : -1
	return
}

// How far a hand around a melee weapon's handle (the hand at wrist in the
// weapon's space) is from how a hand holds one: the head or blade (+X) out
// of the thumb's side of the fist, leaning toward the fingers by up to 45°
// as a handle lies across the palm diagonally, a blade's flat against the
// palm and its edge toward the fingers. The machete was held with its flat
// toward the fingers, its edge sideways, and its blade along the forearm.
HANDLE_LEAN_MAX :: f32(45)

handle_penalty :: proc(rig: ^Hand_Rig, wrist: XForm, blade: Blade, toward := UNIT_X) -> (penalty: f32) {
	inv := conj(wrist.rot)
	tip := rotate(inv, toward)
	thumb := -dot(tip, rig.knuckle_line)
	lean := deg(math.atan2(dot(tip, rig.finger_direction), thumb))
	if lean < 0 {
		penalty += -lean * 0.15
	} else if lean > HANDLE_LEAN_MAX {
		penalty += (lean - HANDLE_LEAN_MAX) * 0.15
	}
	if blade.has_flat {
		against := abs(dot(rotate(inv, blade.flat), rig.palm_normal))
		penalty += max(0, math.cos(rad(30)) - against) * 12
	}
	if blade.has_edge {
		penalty += max(0, -dot(rotate(inv, blade.edge), rig.finger_direction)) * 8
	}
	return
}

// How far a melee weapon at rest (at weapon_in_hand in a rest frame) points
// from forward or up: back behind the body, along the forearm toward the
// elbow, or level to the side (the Human's own hold, the fist beside its
// ear, laid every blade flat behind the head).
rest_penalty :: proc(weapon_in_hand: XForm, frame: ^Hold_Frame, toward := UNIT_X) -> (penalty: f32) {
	tip := rotate(weapon_in_hand.rot, toward)
	penalty += max(0, -0.2 - dot(tip, frame.forward)) * 8
	penalty += max(0, dot(tip, frame.elbow) - 0.4) * 8
	penalty += max(0, 0.6 - max(dot(tip, frame.up), dot(tip, frame.forward))) * 8
	return
}

// What a shortfall of the margin costs a placement: per inch, the worst
// frame's and the frames' mean.
CLEARANCE_WEIGHT :: f32(3)

clearance_penalty :: proc(points: []Vec3, weapon_in_hand: XForm, frames: []Hold_Frame) -> f32 {
	if len(frames) == 0 || len(points) == 0 {
		return 0
	}
	worst, sum: f32
	for &f in frames {
		short := max(0, -body_gap(points, weapon_in_hand, f.body, f.rest).over)
		worst = max(worst, short)
		sum += short
	}
	return (worst + 0.3 * sum / f32(len(frames))) * CLEARANCE_WEIGHT
}

body_part_label :: proc(p: Body_Part) -> string {
	switch p {
	case .Head: return "head"
	case .Neck: return "neck"
	case .Chest: return "chest"
	case .Belly: return "belly"
	case .Hips: return "hips"
	}
	return ""
}
