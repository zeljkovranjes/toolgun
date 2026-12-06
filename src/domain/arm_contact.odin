package domain

// The bake's contact pass: each digit kept outside the weapon it holds. A
// digit is its axis (knuckle, joints, tip) thickened by a radius from its
// length; where that goes into the weapon's mesh (generalized winding number
// past one half, depth to the nearest triangle), the digit turns aside at
// its knuckle first, then bends or straightens, by the smallest angles that
// clear it, smoothed over time so the correction eases in and out.
//
// The weapon's triangles are grouped by the bone carrying them, each group
// in a bounding volume hierarchy in that bone's rest: a query point is
// carried into each group's rest instead of the mesh into the frame, nearest
// triangles are found by branch and bound, and the winding number takes far
// clusters as one dipole each (Barill et al. 2018), so a weapon of tens of
// thousands of triangles costs a few hundred operations a query.

import "core:math"
import "core:slice"

// The weapon's surface in the source's rest pose (its rig's space,
// centimetres), each vertex carried rigidly by one source bone.
Weapon_Shape :: struct {
	rest:      [][3]f32,
	bone:      []int,
	triangles: [][3]u32,
}

// How deep the digits went into the weapon over the clip, before and after
// the pass (cm, their thickened axes): the deepest, and each digit's by its
// first joint; and in how many frames the pass turned one.
Contact_Report :: struct {
	before, after: f32,
	frames:        int,
	digits:        []Digit_Contact,
}

Digit_Contact :: struct {
	bone:          int,
	before, after: f32,
}

// A digit's radius against its length (knuckle to tip): a finger about 9 cm
// long is about 1.6 cm thick.
@(private = "file")
DIGIT_RADIUS :: 0.09
// Contact the pass leaves alone (cm): a hand holds the grip with its skin on it.
@(private = "file")
CONTACT_SLACK :: 0.1
@(private = "file")
SPREAD_LIMIT :: 20 * math.PI / 180
@(private = "file")
BEND_LIMIT :: 45 * math.PI / 180
@(private = "file")
ANGLE_STEP :: 1 * math.PI / 180
// A cluster this many times its radius away counts as one dipole.
@(private = "file")
FAR_CLUSTER :: 2
@(private = "file")
LEAF_TRIANGLES :: 8

@(private = "file")
Contact_Digit :: struct {
	joints: []int,
	frames: []quaternion128,
	// The tip in the last joint's frame.
	tip:    [3]f32,
	radius: f32,
	wrist:  int,
}

@(private = "file")
Contact_Node :: struct {
	lo, hi:      [3]f32,
	// The cluster's area-weighted centre and normal (half the cross products'
	// sum), and the radius about that centre holding its box.
	centre, area: [3]f32,
	radius:      f32,
	// A leaf's triangles, or its two children (right = left + 1).
	first, count: int,
	left:        int,
}

// The triangles one bone carries, in its rest.
@(private = "file")
Contact_Part :: struct {
	bone:      int,
	triangles: [][3]u32,
	nodes:     []Contact_Node,
}

@(private = "file")
Contact_Frame :: struct {
	verts:  [][3]f32,
	parts:  []Contact_Part,
	// Per part: the frame's weapon space into the part's rest.
	inverse: []Arm_XForm,
	points: [dynamic][3]f32,
	// Balls known free of the surface this frame, inside or outside: a point
	// in one is on the same side, with no winding number to take.
	sides:  [dynamic]Contact_Side,
}

@(private = "file")
Contact_Side :: struct {
	centre: [3]f32,
	radius: f32,
	inside: bool,
}

// Each digit of a baked clip moved out of the weapon, frame by frame.
// offsets: the weapon space offset of each frame (nil: fixed at offset).
keep_digits_outside :: proc(profile: ^Hand_Profile, source_clip: Arm_Clip, baked: ^Arm_Clip, offsets: [][3]f32, offset: [3]f32, shape: ^Weapon_Shape) -> (report: Contact_Report) {
	if shape == nil || len(shape.triangles) == 0 || baked.frames == 0 {
		return
	}
	ns := len(profile.source.bones)
	nt := len(profile.target.bones)
	digits := contact_digits(profile)
	if len(digits) == 0 {
		return
	}
	// Per digit and frame: the spread and bend that clear it.
	spread := make([][]f32, len(digits), context.temp_allocator)
	bend := make([][]f32, len(digits), context.temp_allocator)
	report.digits = make([]Digit_Contact, len(digits), context.temp_allocator)
	for i in 0 ..< len(digits) {
		spread[i] = make([]f32, baked.frames, context.temp_allocator)
		bend[i] = make([]f32, baked.frames, context.temp_allocator)
		report.digits[i].bone = digits[i].joints[0]
	}
	// Whether each digit came clear in the frame before.
	cleared := make([]bool, len(digits), context.temp_allocator)
	source_world := make([]Arm_XForm, ns, context.temp_allocator)
	target_world := make([]Arm_XForm, nt, context.temp_allocator)
	frame := Contact_Frame {
		verts  = shape.rest,
		parts  = contact_parts(shape),
		points = make([dynamic][3]f32, context.temp_allocator),
		sides  = make([dynamic]Contact_Side, context.temp_allocator),
	}
	frame.inverse = make([]Arm_XForm, len(frame.parts), context.temp_allocator)
	for f in 0 ..< baked.frames {
		arm_to_world(profile.source, arm_clip_frame(source_clip, ns, f), source_world)
		place_weapon(&frame, profile.source, source_world, offsets != nil ? offsets[f] : offset)
		locals := arm_clip_frame(baked^, nt, f)
		arm_to_world(profile.target, locals, target_world)
		for d, i in digits {
			depth := digit_depth(&frame, profile.target, target_world, locals, d, 0, 0)
			report.digits[i].before = max(report.digits[i].before, depth)
			report.before = max(report.before, depth)
			if depth > CONTACT_SLACK {
				previous := f > 0 ? [2]f32{spread[i][f - 1], bend[i][f - 1]} : {}
				turn: [2]f32
				turn, cleared[i] = clear_digit(&frame, profile.target, target_world, locals, d, depth, previous, f == 0 || cleared[i])
				spread[i][f], bend[i][f] = turn.x, turn.y
			} else {
				cleared[i] = true
			}
		}
	}
	half := max(int(math.round((baked.fps > 0 ? baked.fps : 30) * 0.1)), 0)
	for i in 0 ..< len(digits) {
		ease(spread[i], half, baked.looping)
		ease(bend[i], half, baked.looping)
	}
	for f in 0 ..< baked.frames {
		locals := arm_clip_frame(baked^, nt, f)
		arm_to_world(profile.target, locals, target_world)
		moved := false
		for d, i in digits {
			if spread[i][f] != 0 || bend[i][f] != 0 {
				turn_digit(profile.target, target_world, locals, d, spread[i][f], bend[i][f], nil)
				moved = true
			}
		}
		if moved {
			report.frames += 1
		}
		// The depth after, for the report.
		arm_to_world(profile.source, arm_clip_frame(source_clip, ns, f), source_world)
		place_weapon(&frame, profile.source, source_world, offsets != nil ? offsets[f] : offset)
		arm_to_world(profile.target, locals, target_world)
		for d, i in digits {
			depth := digit_depth(&frame, profile.target, target_world, locals, d, 0, 0)
			report.digits[i].after = max(report.digits[i].after, depth)
			report.after = max(report.after, depth)
		}
	}
	return
}

// The digits the solve bends, as chains of parent and child joints.
@(private = "file")
contact_digits :: proc(profile: ^Hand_Profile) -> []Contact_Digit {
	rig := profile.target
	out := make([dynamic]Contact_Digit, context.temp_allocator)
	digits: for digit in profile.digits {
		joints := digit.joints
		n := len(joints)
		if n == 0 || rig.bones[joints[0]].parent < 0 {
			continue
		}
		for t in 1 ..< n {
			if rig.bones[joints[t]].parent != joints[t - 1] {
				continue digits
			}
		}
		last := joints[n - 1]
		tip: [3]f32
		if len(rig.children[last]) > 0 {
			tip = rig.bones[rig.children[last][0]].rest.pos
		} else {
			// Carried on along the last joint by its own length.
			before := n >= 2 ? joints[n - 2] : rig.bones[last].parent
			along := rig.rest_world[last].pos - rig.rest_world[before].pos
			tip = arm_rotate(arm_conj(rig.rest_world[last].rot), along)
		}
		length := arm_length(tip)
		for t in 1 ..< n {
			length += arm_length(rig.bones[joints[t]].rest.pos)
		}
		if length < 1e-4 {
			continue
		}
		append(&out, Contact_Digit{joints, digit.frames, tip, DIGIT_RADIUS * length, digit.wrist})
	}
	return out[:]
}

// The weapon's triangles by the bone of their first vertex (in bone order),
// each group with its hierarchy.
@(private = "file")
contact_parts :: proc(shape: ^Weapon_Shape) -> []Contact_Part {
	by_bone := make(map[int][dynamic][3]u32, context.temp_allocator)
	for t in shape.triangles {
		b := shape.bone[t[0]]
		if b not_in by_bone {
			by_bone[b] = make([dynamic][3]u32, context.temp_allocator)
		}
		list := &by_bone[b]
		append(list, t)
	}
	parts := make([dynamic]Contact_Part, context.temp_allocator)
	for bone, list in by_bone {
		part := Contact_Part{bone = bone, triangles = list[:]}
		nodes := make([dynamic]Contact_Node, context.temp_allocator)
		append(&nodes, Contact_Node{})
		build_node(&nodes, 0, shape.rest, part.triangles, 0, len(part.triangles))
		part.nodes = nodes[:]
		append(&parts, part)
	}
	slice.sort_by(parts[:], proc(a, b: Contact_Part) -> bool {return a.bone < b.bone})
	return parts[:]
}

@(private = "file")
build_node :: proc(nodes: ^[dynamic]Contact_Node, index: int, verts: [][3]f32, triangles: [][3]u32, first, count: int) {
	node: Contact_Node
	node.lo = {1e30, 1e30, 1e30}
	node.hi = {-1e30, -1e30, -1e30}
	weight: f32
	weighted: [3]f32
	clo, chi := [3]f32{1e30, 1e30, 1e30}, [3]f32{-1e30, -1e30, -1e30}
	for t in triangles[first:first + count] {
		a, b, c := verts[t[0]], verts[t[1]], verts[t[2]]
		for v in ([3][3]f32{a, b, c}) {
			node.lo = {min(node.lo.x, v.x), min(node.lo.y, v.y), min(node.lo.z, v.z)}
			node.hi = {max(node.hi.x, v.x), max(node.hi.y, v.y), max(node.hi.z, v.z)}
		}
		n := arm_cross(b - a, c - a) * 0.5
		area := arm_length(n)
		centre := (a + b + c) / 3
		node.area += n
		weighted += centre * area
		weight += area
		clo = {min(clo.x, centre.x), min(clo.y, centre.y), min(clo.z, centre.z)}
		chi = {max(chi.x, centre.x), max(chi.y, centre.y), max(chi.z, centre.z)}
	}
	node.centre = weight > 0 ? weighted / weight : (node.lo + node.hi) * 0.5
	for x in ([2]f32{node.lo.x, node.hi.x}) {
		for y in ([2]f32{node.lo.y, node.hi.y}) {
			for z in ([2]f32{node.lo.z, node.hi.z}) {
				node.radius = max(node.radius, arm_length([3]f32{x, y, z} - node.centre))
			}
		}
	}
	node.first, node.count = first, count
	if count > LEAF_TRIANGLES {
		// Split at the middle of the centres' widest spread (half and half
		// when every centre falls on one side).
		extent := chi - clo
		axis := extent.x >= extent.y && extent.x >= extent.z ? 0 : extent.y >= extent.z ? 1 : 2
		middle := (clo[axis] + chi[axis]) * 1.5
		half := 0
		list := triangles[first:first + count]
		for t, i in list {
			if verts[t[0]][axis] + verts[t[1]][axis] + verts[t[2]][axis] < middle {
				list[i], list[half] = list[half], t
				half += 1
			}
		}
		if half == 0 || half == count {
			half = count / 2
		}
		node.left = len(nodes)
		append(nodes, Contact_Node{}, Contact_Node{})
		nodes[index] = node
		build_node(nodes, node.left, verts, triangles, first, half)
		build_node(nodes, node.left + 1, verts, triangles, first + half, count - half)
		return
	}
	node.left = -1
	nodes[index] = node
}

// Each part's frame in the weapon space of this frame, inverted.
@(private = "file")
place_weapon :: proc(frame: ^Contact_Frame, rig: Arm_Skeleton, world: []Arm_XForm, shift: [3]f32) {
	for part, i in frame.parts {
		x := arm_compose(world[part.bone], arm_inverse(rig.rest_world[part.bone]))
		x.pos += shift
		frame.inverse[i] = arm_inverse(x)
	}
	clear(&frame.sides)
}

// The digit's world rotations with a spread at its knuckle and a bend shared
// by its joints, applied to locals (nil: only to world).
@(private = "file")
turn_digit :: proc(rig: Arm_Skeleton, world, locals: []Arm_XForm, d: Contact_Digit, spread, bend: f32, axis: ^[dynamic][3]f32) {
	n := len(d.joints)
	share := bend / f32(n)
	parent := world[rig.bones[d.joints[0]].parent]
	for t in 0 ..< n {
		b := d.joints[t]
		p := rig.bones[b].parent
		turned := arm_compose(parent, locals[b])
		// The parent's delta from rest, carried into the joint's frame.
		a := arm_normalize_q(parent.rot * arm_conj(rig.rest_world[p].rot) * d.frames[t])
		extra := arm_axis_angle({0, 1, 0}, share)
		if t == 0 {
			extra = arm_axis_angle({0, 0, 1}, spread) * extra
		}
		turned.rot = arm_normalize_q(a * extra * arm_conj(a) * turned.rot)
		if axis != nil {
			append(axis, turned.pos)
		} else {
			locals[b].rot = arm_normalize_q(arm_conj(parent.rot) * turned.rot)
			world[b] = turned
		}
		parent = turned
	}
	if axis != nil {
		append(axis, parent.pos + arm_rotate(parent.rot, d.tip))
	}
}

// How deep the digit's thickened axis goes into the weapon, turned so: from
// a radius past its knuckle, which its own joints do not move.
@(private = "file")
digit_depth :: proc(frame: ^Contact_Frame, rig: Arm_Skeleton, world, locals: []Arm_XForm, d: Contact_Digit, spread, bend: f32) -> (depth: f32) {
	clear(&frame.points)
	turn_digit(rig, world, locals, d, spread, bend, &frame.points)
	axis := frame.points[:]
	step := max(d.radius, 0.2)
	from := d.radius
	for k in 0 ..< len(axis) - 1 {
		a, b := axis[k], axis[k + 1]
		length := arm_distance(a, b)
		if length < 1e-6 {
			continue
		}
		count := max(1, int(math.ceil(length / step)))
		for j in 1 ..= count {
			along := length * f32(j) / f32(count)
			if along >= from {
				depth = max(depth, point_depth(frame, a + (b - a) * (along / length), d.radius))
			}
		}
		from = max(from - length, 0)
	}
	return
}

// The point's sphere into the weapon (cm, 0 when clear).
@(private = "file")
point_depth :: proc(frame: ^Contact_Frame, p: [3]f32, radius: f32) -> f32 {
	side: ^Contact_Side
	#reverse for &s in frame.sides {
		d := arm_length(p - s.centre)
		if d < s.radius {
			// Outside with the surface a finger's thickness away: clear.
			if !s.inside && s.radius - d >= radius {
				return 0
			}
			side = &s
			break
		}
	}
	// Further from the surface than a finger is thick: outside (a hand
	// does not reach deeper than that into a gun).
	limit := radius + 2
	nearest := limit * limit
	for part, i in frame.parts {
		x := frame.inverse[i]
		nearest_in(part, frame.verts, x.pos + arm_rotate(x.rot, p), 0, &nearest)
	}
	if nearest >= limit * limit {
		remember(frame, {p, limit, false})
		return 0
	}
	distance := math.sqrt(nearest)
	inside: bool
	if side != nil {
		inside = side.inside
	} else {
		solid: f32
		for part, i in frame.parts {
			x := frame.inverse[i]
			solid += solid_angle(part, frame.verts, x.pos + arm_rotate(x.rot, p), 0)
		}
		inside = solid / (4 * math.PI) > 0.5
	}
	remember(frame, {p, distance, inside})
	if inside {
		return distance + radius
	}
	return max(radius - distance, 0)
}

// A ball free of the surface, kept with the frame's latest few hundred.
@(private = "file")
remember :: proc(frame: ^Contact_Frame, side: Contact_Side) {
	if len(frame.sides) >= 256 {
		clear(&frame.sides)
	}
	append(&frame.sides, side)
}

// The squared distance to the part's nearest triangle, when nearer than best.
@(private = "file")
nearest_in :: proc(part: Contact_Part, verts: [][3]f32, p: [3]f32, index: int, best: ^f32) {
	node := part.nodes[index]
	q := [3]f32{clamp(p.x, node.lo.x, node.hi.x), clamp(p.y, node.lo.y, node.hi.y), clamp(p.z, node.lo.z, node.hi.z)}
	if arm_length2(q - p) >= best^ {
		return
	}
	if node.left < 0 {
		for t in part.triangles[node.first:node.first + node.count] {
			best^ = min(best^, arm_length2(p - contact_closest(p, verts[t[0]], verts[t[1]], verts[t[2]])))
		}
		return
	}
	// The nearer child first, so the further one is pruned more often.
	l, r := part.nodes[node.left], part.nodes[node.left + 1]
	if arm_length2(p - (l.lo + l.hi) * 0.5) <= arm_length2(p - (r.lo + r.hi) * 0.5) {
		nearest_in(part, verts, p, node.left, best)
		nearest_in(part, verts, p, node.left + 1, best)
	} else {
		nearest_in(part, verts, p, node.left + 1, best)
		nearest_in(part, verts, p, node.left, best)
	}
}

// The solid angle the part's triangles subtend at p (Van Oosterom and
// Strackee's per triangle; a far cluster's as one dipole).
@(private = "file")
solid_angle :: proc(part: Contact_Part, verts: [][3]f32, p: [3]f32, index: int) -> f32 {
	node := part.nodes[index]
	r := node.centre - p
	d := arm_length(r)
	if d > FAR_CLUSTER * node.radius {
		return arm_dot(node.area, r) / (d * d * d)
	}
	if node.left >= 0 {
		return solid_angle(part, verts, p, node.left) + solid_angle(part, verts, p, node.left + 1)
	}
	total: f64 = 0
	for t in part.triangles[node.first:node.first + node.count] {
		a := [3]f64{f64(verts[t[0]].x - p.x), f64(verts[t[0]].y - p.y), f64(verts[t[0]].z - p.z)}
		b := [3]f64{f64(verts[t[1]].x - p.x), f64(verts[t[1]].y - p.y), f64(verts[t[1]].z - p.z)}
		c := [3]f64{f64(verts[t[2]].x - p.x), f64(verts[t[2]].y - p.y), f64(verts[t[2]].z - p.z)}
		la := math.sqrt(a.x * a.x + a.y * a.y + a.z * a.z)
		lb := math.sqrt(b.x * b.x + b.y * b.y + b.z * b.z)
		lc := math.sqrt(c.x * c.x + c.y * c.y + c.z * c.z)
		cross := [3]f64{b.y * c.z - b.z * c.y, b.z * c.x - b.x * c.z, b.x * c.y - b.y * c.x}
		num := a.x * cross.x + a.y * cross.y + a.z * cross.z
		den := la * lb * lc + (a.x * b.x + a.y * b.y + a.z * b.z) * lc + (b.x * c.x + b.y * c.y + b.z * c.z) * la + (c.x * a.x + c.y * a.y + c.z * a.z) * lb
		total += 2 * math.atan2(num, den)
	}
	return f32(total)
}

// The turn that clears the digit at the least cost, a spread costing less
// than a bend (spread first): a pattern search, its steps halving from 8
// degrees to 1, from no turn or the frame before's (whichever scores
// better); when that does not clear it and the frame before was clear, from
// the best of a coarse grid over the limits too. Where nothing clears, the
// shallowest it finds.
@(private = "file")
clear_digit :: proc(frame: ^Contact_Frame, rig: Arm_Skeleton, world, locals: []Arm_XForm, d: Contact_Digit, depth: f32, previous: [2]f32, previous_clear: bool) -> (turn: [2]f32, cleared: bool) {
	// A thousandth of a centimetre in the weapon outweighs any turn.
	score :: proc(depth: f32, t: [2]f32) -> f32 {
		return max(depth - CONTACT_SLACK, 0) * 1e4 + abs(t.x) + 1.5 * abs(t.y)
	}
	search :: proc(frame: ^Contact_Frame, rig: Arm_Skeleton, world, locals: []Arm_XForm, d: Contact_Digit, from: [2]f32, from_score: f32) -> (turn: [2]f32, best: f32) {
		turn, best = from, from_score
		step: f32 = 8 * ANGLE_STEP
		for step >= ANGLE_STEP * 0.99 {
			improved := false
			for dir in ([4][2]f32{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) {
				t := [2]f32{clamp(turn.x + dir.x * step, -SPREAD_LIMIT, SPREAD_LIMIT), clamp(turn.y + dir.y * step, -BEND_LIMIT, BEND_LIMIT)}
				if t == turn {
					continue
				}
				x := score(digit_depth(frame, rig, world, locals, d, t.x, t.y), t)
				if x < best {
					best, turn, improved = x, t, true
				}
			}
			if !improved {
				step *= 0.5
			}
		}
		return
	}
	start, start_score := [2]f32{}, score(depth, {})
	if previous != {} {
		if x := score(digit_depth(frame, rig, world, locals, d, previous.x, previous.y), previous); x < start_score {
			start, start_score = previous, x
		}
	}
	best: f32
	turn, best = search(frame, rig, world, locals, d, start, start_score)
	if best >= 10 && previous_clear {
		// Not clear: the best of a coarse grid, refined.
		grid, grid_score := turn, best
		for i in -4 ..= 4 {
			for j in -6 ..= 6 {
				t := [2]f32{f32(i) * SPREAD_LIMIT / 4, f32(j) * BEND_LIMIT / 6}
				if x := score(digit_depth(frame, rig, world, locals, d, t.x, t.y), t); x < grid_score {
					grid, grid_score = t, x
				}
			}
		}
		if grid != turn {
			turn, best = search(frame, rig, world, locals, d, grid, grid_score)
		}
	}
	return turn, best < 10
}

// Eases a correction in and out: each frame takes the largest within a tenth
// of a second either side (keeping its sign), then the mean of those, so a
// frame never gets less than it needs and nothing jumps.
@(private = "file")
ease :: proc(values: []f32, half: int, looping: bool) {
	n := len(values)
	if half == 0 || n < 2 {
		return
	}
	at :: proc(values: []f32, i: int, looping: bool) -> f32 {
		n := len(values)
		return values[looping ? (i % n + n) % n : clamp(i, 0, n - 1)]
	}
	wide := make([]f32, n, context.temp_allocator)
	for f in 0 ..< n {
		for k in -half ..= half {
			v := at(values, f + k, looping)
			if abs(v) > abs(wide[f]) {
				wide[f] = v
			}
		}
	}
	for f in 0 ..< n {
		sum: f32
		for k in -half ..= half {
			sum += at(wide, f + k, looping)
		}
		eased := sum / f32(2 * half + 1)
		// Opposite turns side by side: the frame keeps its own.
		values[f] = abs(eased) >= abs(values[f]) ? eased : values[f]
	}
}

@(private = "file")
contact_closest :: proc(p, a, b, c: [3]f32) -> [3]f32 {
	ab, ac, ap := b - a, c - a, p - a
	d1, d2 := arm_dot(ab, ap), arm_dot(ac, ap)
	if d1 <= 0 && d2 <= 0 {return a}
	bp := p - b
	d3, d4 := arm_dot(ab, bp), arm_dot(ac, bp)
	if d3 >= 0 && d4 <= d3 {return b}
	vc := d1 * d4 - d3 * d2
	if vc <= 0 && d1 >= 0 && d3 <= 0 {return a + ab * (d1 / (d1 - d3))}
	cp := p - c
	d5, d6 := arm_dot(ab, cp), arm_dot(ac, cp)
	if d6 >= 0 && d5 <= d6 {return c}
	vb := d5 * d2 - d1 * d6
	if vb <= 0 && d2 >= 0 && d6 <= 0 {return a + ac * (d2 / (d2 - d6))}
	va := d3 * d6 - d5 * d4
	if va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0 {return b + (c - b) * ((d4 - d3) / ((d4 - d3) + (d5 - d6)))}
	denom := 1 / (va + vb + vc)
	return a + ab * (vb * denom) + ac * (vc * denom)
}
