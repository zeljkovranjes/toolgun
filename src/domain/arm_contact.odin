package domain

// The bake's contact pass: each digit kept outside the weapon it holds. A
// digit is its axis (knuckle, joints, tip) thickened by a radius from its
// length; where that goes into the weapon's mesh (generalized winding number
// past one half, depth to the nearest triangle), the digit turns aside at
// its knuckle first, then bends or straightens, by the smallest angles that
// clear it, smoothed over time so the correction eases in and out.

import "core:math"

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

@(private = "file")
Contact_Digit :: struct {
	joints: []int,
	frames: []quaternion128,
	// The tip in the last joint's frame.
	tip:    [3]f32,
	radius: f32,
	reach:  f32,
	wrist:  int,
}

@(private = "file")
Contact_Frame :: struct {
	shape:  ^Weapon_Shape,
	posed:  [][3]f32,
	near:   [dynamic]int,
	points: [dynamic][3]f32,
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
	source_world := make([]Arm_XForm, ns, context.temp_allocator)
	target_world := make([]Arm_XForm, nt, context.temp_allocator)
	skin := make([]Arm_XForm, ns, context.temp_allocator)
	frame := Contact_Frame {
		shape  = shape,
		posed  = make([][3]f32, len(shape.rest), context.temp_allocator),
		near   = make([dynamic]int, context.temp_allocator),
		points = make([dynamic][3]f32, context.temp_allocator),
	}
	for f in 0 ..< baked.frames {
		arm_to_world(profile.source, arm_clip_frame(source_clip, ns, f), source_world)
		shift := offsets != nil ? offsets[f] : offset
		pose_weapon(profile.source, source_world, shift, shape, skin, frame.posed)
		locals := arm_clip_frame(baked^, nt, f)
		arm_to_world(profile.target, locals, target_world)
		for d, i in digits {
			gather_near(&frame, target_world[d.wrist].pos, d.reach)
			if len(frame.near) == 0 {
				continue
			}
			depth := digit_depth(&frame, profile.target, target_world, locals, d, 0, 0)
			report.digits[i].before = max(report.digits[i].before, depth)
			report.before = max(report.before, depth)
			if depth > CONTACT_SLACK {
				spread[i][f], bend[i][f] = clear_digit(&frame, profile.target, target_world, locals, d, depth)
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
		shift := offsets != nil ? offsets[f] : offset
		pose_weapon(profile.source, source_world, shift, shape, skin, frame.posed)
		arm_to_world(profile.target, locals, target_world)
		for d, i in digits {
			gather_near(&frame, target_world[d.wrist].pos, d.reach)
			if len(frame.near) > 0 {
				depth := digit_depth(&frame, profile.target, target_world, locals, d, 0, 0)
				report.digits[i].after = max(report.digits[i].after, depth)
				report.after = max(report.after, depth)
			}
		}
	}
	return
}

// The digits the solve bends, as chains of parent and child joints.
@(private = "file")
contact_digits :: proc(profile: ^Hand_Profile) -> []Contact_Digit {
	out := make([dynamic]Contact_Digit, context.temp_allocator)
	for dist in profile.distributions {
		if d, ok := contact_digit(profile.target, dist.target, dist.target_frames, dist.target_wrist); ok {
			append(&out, d)
		}
	}
	return out[:]
}

@(private = "file")
contact_digit :: proc(rig: Arm_Skeleton, joints: []int, frames: []quaternion128, wrist: int) -> (d: Contact_Digit, ok: bool) {
	n := len(joints)
	if n == 0 || rig.bones[joints[0]].parent < 0 {
		return
	}
	for t in 1 ..< n {
		if rig.bones[joints[t]].parent != joints[t - 1] {
			return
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
		return
	}
	radius := DIGIT_RADIUS * length
	reach := arm_distance(rig.rest_world[wrist].pos, rig.rest_world[joints[0]].pos) + length + radius + 1
	return {joints, frames, tip, radius, reach, wrist}, true
}

@(private = "file")
pose_weapon :: proc(rig: Arm_Skeleton, world: []Arm_XForm, shift: [3]f32, shape: ^Weapon_Shape, skin: []Arm_XForm, out: [][3]f32) {
	for r, b in rig.rest_world {
		skin[b] = arm_compose(world[b], arm_inverse(r))
	}
	for p, v in shape.rest {
		x := skin[shape.bone[v]]
		out[v] = x.pos + arm_rotate(x.rot, p) + shift
	}
}

// The triangles within reach of a hand.
@(private = "file")
gather_near :: proc(frame: ^Contact_Frame, centre: [3]f32, reach: f32) {
	clear(&frame.near)
	for t, i in frame.shape.triangles {
		a, b, c := frame.posed[t[0]], frame.posed[t[1]], frame.posed[t[2]]
		lo := [3]f32{min(a.x, b.x, c.x), min(a.y, b.y, c.y), min(a.z, b.z, c.z)}
		hi := [3]f32{max(a.x, b.x, c.x), max(a.y, b.y, c.y), max(a.z, b.z, c.z)}
		q := [3]f32{clamp(centre.x, lo.x, hi.x), clamp(centre.y, lo.y, hi.y), clamp(centre.z, lo.z, hi.z)}
		if arm_length2(q - centre) <= reach * reach {
			append(&frame.near, i)
		}
	}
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
		original := locals[b]
		turned := arm_compose(parent, original)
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
	nearest: f32 = 1e30
	for i in frame.near {
		t := frame.shape.triangles[i]
		q := contact_closest(p, frame.posed[t[0]], frame.posed[t[1]], frame.posed[t[2]])
		nearest = min(nearest, arm_length2(p - q))
	}
	nearest = math.sqrt(nearest)
	// Further from the surface than a finger is thick: outside (a hand
	// does not reach deeper than that into a gun).
	if nearest > radius + 2 {
		return 0
	}
	if contact_winding(p, frame.posed, frame.shape.triangles) > 0.5 {
		return nearest + radius
	}
	return max(radius - nearest, 0)
}

// The smallest spread, then bend, then both, that clear the digit; the
// shallowest within the limits when none does.
@(private = "file")
clear_digit :: proc(frame: ^Contact_Frame, rig: Arm_Skeleton, world, locals: []Arm_XForm, d: Contact_Digit, depth: f32) -> (spread, bend: f32) {
	best := depth
	try :: proc(frame: ^Contact_Frame, rig: Arm_Skeleton, world, locals: []Arm_XForm, d: Contact_Digit, s, b: f32, best: ^f32, spread, bend: ^f32) -> bool {
		x := digit_depth(frame, rig, world, locals, d, s, b)
		if x < best^ - 1e-4 {
			best^, spread^, bend^ = x, s, b
		}
		return x <= CONTACT_SLACK
	}
	spreads := int(SPREAD_LIMIT / ANGLE_STEP)
	bends := int(BEND_LIMIT / ANGLE_STEP)
	for k in 1 ..= spreads {
		for sign in ([2]f32{1, -1}) {
			if try(frame, rig, world, locals, d, sign * f32(k) * ANGLE_STEP, 0, &best, &spread, &bend) {
				return
			}
		}
	}
	for k in 1 ..= bends {
		for sign in ([2]f32{1, -1}) {
			if try(frame, rig, world, locals, d, 0, sign * f32(k) * ANGLE_STEP, &best, &spread, &bend) {
				return
			}
		}
	}
	// Both, coarser, by the size of the turn.
	COARSE :: 4
	found := false
	cost: f32 = 1e30
	for i := -spreads; i <= spreads; i += COARSE {
		for j := -bends; j <= bends; j += COARSE {
			if i == 0 || j == 0 {
				continue
			}
			s, b := f32(i) * ANGLE_STEP, f32(j) * ANGLE_STEP
			c := abs(s) + abs(b)
			if found && c >= cost {
				continue
			}
			x := digit_depth(frame, rig, world, locals, d, s, b)
			if x <= CONTACT_SLACK {
				found, cost, spread, bend, best = true, c, s, b, x
			} else if !found && x < best - 1e-4 {
				best, spread, bend = x, s, b
			}
		}
	}
	return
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

// The generalized winding number of a triangle soup about p (Van Oosterom
// and Strackee's solid angles over 4 pi): past one half is inside.
@(private = "file")
contact_winding :: proc(p: [3]f32, verts: [][3]f32, tris: [][3]u32) -> f32 {
	total: f64 = 0
	for t in tris {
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
	return f32(total / (4 * math.PI))
}
