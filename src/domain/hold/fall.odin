package hold

import "core:math"

import "../weapon"

@(private = "file")
GRAVITY :: f32(386)
@(private = "file")
FRICTION :: f32(.6)
@(private = "file")
BOUNCE :: f32(.2)
@(private = "file")
SUBSTEPS :: 16

// What nothing holds: it leaves the hand as it moved in it, falls and comes to
// lie on the floor, a box of its size. Before anyone takes it, it lies there.
@(private)
fall :: proc(item: ^Item, body: ^Body, main: Side, hands: []Hands_At, lies: Maybe(XForm), blocks: []Block, paths: [][]XForm, k: int, fps: f32) {
	path := paths[k]
	n := len(path)
	floor := body.floor
	if n == 0 {
		return
	}
	start := frame_at(blocks[k].from, fps, n)
	rest := blocks[k].rest
	if rest == .Hip || rest == .Shoulders {
		// One way round for all of it, the one its hand can take it by.
		side := drawn_by(blocks, k, main)
		roll := worn_roll(item, body, &hands[start], start, rest, side)
		for &p, i in path {
			p = worn(item, &body.frames[i], &hands[i].pose[side], rest, side, roll)
		}
		return
	}
	if at, known := lies.?; known && (k == 0 || rest == .Back) {
		for &p in path {
			p = at
		}
		return
	}
	if rest == .Back && k > 0 && blocks[0].kind == .Free {
		copy(path, paths[0])
		return
	}
	if rest != .Fall && k > 0 {
		x := paths[k - 1][max(start - 1, 0)]
		for &p in path {
			p = x
		}
		return
	}
	if k == 0 {
		x := weapon.XFORM_IDENTITY
		if len(blocks) > 1 {
			// Where it is taken first, whose frame may only begin in the next.
			next := 1
			for next < len(blocks) - 1 && blocks[next].kind == .Free {
				next += 1
			}
			at := frame_at(blocks[next].from, fps, n)
			for at < n - 1 && paths[next][at] == {} {
				at += 1
			}
			x = paths[next][at]
			ahead := weapon.rotate(x.rot, weapon.UNIT_X)
			x.rot = weapon.axis_angle(weapon.UNIT_Z, math.atan2(ahead.y, ahead.x))
		}
		// On its side, unless it is as wide as it is tall.
		size := item.high - item.low
		if size.y < size.z * .7 {
			x.rot = weapon.q_normalize(weapon.q_mul(x.rot, weapon.axis_angle(weapon.UNIT_X, math.PI / 2)))
		}
		x.pos.z += floor - lowest(item, x)
		for &p in path {
			p = x
		}
		return
	}
	// The last frame before is steady; two of them give its speed.
	last := max(start - 1, 0)
	x := paths[k - 1][last]
	before := paths[k - 1][max(last - 2, 0)]
	dt := f32(last - max(last - 2, 0)) / fps
	speed, spin: Vec3
	if dt > 0 && before != {} {
		speed = (x.pos - before.pos) / dt
		d := weapon.q_mul(x.rot, weapon.conj(before.rot))
		if d.w < 0 {
			d = weapon.q_neg(d)
		}
		spin = Vec3{d.x, d.y, d.z} * 2 / dt
	}
	size := item.high - item.low
	middle := (item.low + item.high) / 2
	// A solid box, for a mass of 1.
	inertia := Vec3{size.y * size.y + size.z * size.z, size.x * size.x + size.z * size.z, size.x * size.x + size.y * size.y} / 12
	inertia += Vec3{.5, .5, .5}
	center := weapon.transform_point(x, middle)
	rot := x.rot
	speed += weapon.cross(spin, center - x.pos)
	h := 1 / (fps * SUBSTEPS)
	for i in start ..< n {
		for _ in 0 ..< SUBSTEPS {
			speed.z -= GRAVITY * h
			center += speed * h
			w := quaternion(x = spin.x, y = spin.y, z = spin.z, w = 0)
			rot = weapon.q_normalize(weapon.q_add(rot, weapon.q_scale(weapon.q_mul(w, rot), h / 2)))
			deepest: f32
			for c in 0 ..< 8 {
				corner := Vec3{c & 1 != 0 ? size.x : -size.x, c & 2 != 0 ? size.y : -size.y, c & 4 != 0 ? size.z : -size.z} / 2
				arm := weapon.rotate(rot, corner)
				under := floor - (center.z + arm.z)
				if under <= 0 {
					continue
				}
				deepest = max(deepest, under)
				v := speed + weapon.cross(spin, arm)
				if v.z < 0 {
					back := v.z < -20 ? BOUNCE : 0
					push(&speed, &spin, rot, inertia, arm, weapon.UNIT_Z, -v.z * (1 + back), max(f32))
					along := speed + weapon.cross(spin, arm)
					along.z = 0
					if slip := weapon.length(along); slip > 1e-3 {
						push(&speed, &spin, rot, inertia, arm, -along / slip, slip, FRICTION * -v.z * (1 + back))
					}
				}
			}
			center.z += deepest * .4
			spin *= 1 - .6 * h
		}
		if weapon.length(speed) < 3 && weapon.length(spin) < .3 {
			speed, spin = {}, spin * .5
		}
		path[i] = {center - weapon.rotate(rot, middle), rot}
	}
	for i in 0 ..< start {
		path[i] = path[start]
	}
}

// The hand that takes it from the body or puts it there.
@(private)
drawn_by :: proc(blocks: []Block, k: int, main: Side) -> Side {
	for near in ([?]int{k + 1, k - 1}) {
		if near >= 0 && near < len(blocks) && (blocks[near].kind == .Left || blocks[near].kind == .Right) {
			return blocks[near].kind == .Left ? .Left : .Right
		}
	}
	return main
}

// What is long and has no trigger is drawn across the body.
@(private = "file")
drawn_across :: proc "contextless" (item: ^Item) -> bool {
	return !item.has_trigger && item.high.x - item.low.x > 14
}

// On the body: down across the back with its handle over the shoulder, in a
// holster on the side of its hand, or like a sword on the other side.
@(private = "file")
worn :: proc(item: ^Item, f: ^Body_Frame, pose: ^weapon.Hand_Pose, rest: Rest, side: Side, roll: f32) -> XForm {
	left := weapon.normalize(weapon.cross(f.up, f.forward))
	out := side == .Left ? left : -left
	middle := (item.low + item.high) / 2
	thick := (item.high.y - item.low.y) / 2
	x: XForm
	at: Vec3
	switch {
	case rest == .Shoulders:
		ahead := weapon.normalize(-f.up - out * .6)
		x.rot = weapon.from_axes(ahead, -f.forward)
		at = (f.shoulder[.Left] + f.shoulder[.Right]) / 2 - f.forward * (TRUNK_RADIUS * f.wide + 1 + thick) - f.up * 5
		// The handle no higher than an arm comes over the shoulder.
		grip := at + weapon.rotate(x.rot, pose.wrist.pos - middle)
		if high := weapon.dot(grip - f.shoulder[side], f.up) - 8; high > 0 {
			at -= ahead * (high / weapon.dot(ahead, f.up))
		}
	case drawn_across(item):
		x.rot = weapon.from_axes(weapon.normalize(-f.up * .75 - f.forward * .6 - out * .35), -out)
		middle = {pose.wrist.pos.x, middle.y, middle.z}
		at = f.hips - out * (TRUNK_RADIUS * f.wide * .7 + 1.5 + thick) + f.forward * (TRUNK_RADIUS * f.wide + 1) + f.up * 3
	case:
		x.rot = weapon.from_axes(weapon.normalize(-f.up - f.forward * .15), weapon.cross(f.forward, -f.up))
		at = f.hips + out * (TRUNK_RADIUS * f.wide + 1.5 + thick) - f.up * 2
		middle.x = item.low.x + (item.high.x - item.low.x) * .3
	}
	x.rot = weapon.q_normalize(weapon.q_mul(x.rot, weapon.axis_angle(weapon.UNIT_X, weapon.rad(roll))))
	x.pos = at - weapon.rotate(x.rot, middle)
	return x
}

// How it is turned about its length, in degrees, so that the wrist that takes
// it bends least. Flat against the body, either side of it is as good.
@(private = "file")
worn_roll :: proc(item: ^Item, body: ^Body, h: ^Hands_At, i: int, rest: Rest, side: Side) -> f32 {
	if item.has_trigger && rest == .Hip {
		return 0
	}
	f := &body.frames[i]
	pose := &h.pose[side]
	left := weapon.normalize(weapon.cross(f.up, f.forward))
	out := side == .Left ? left : -left
	// About where the elbow is when the hand is there.
	elbow := f.shoulder[side] + (rest == .Shoulders ? out * 4 + f.up * 7 + f.forward * 5 : out * 3 - f.up * 9 + f.forward * 3)
	best, best_cost: f32 = 0, max(f32)
	for step in 0 ..< 24 {
		roll := f32(step) * 15
		x := worn(item, f, pose, rest, side, roll)
		wrist := weapon.compose(x, pose.wrist)
		bend := weapon.deg(weapon.v_angle_between(wrist.pos - elbow, weapon.rotate(wrist.rot, body.rig[side].finger_direction)))
		flat := math.sin(weapon.rad(roll))
		if cost := bend + 40 * flat * flat; cost < best_cost {
			best, best_cost = roll, cost
		}
	}
	return best
}

// Between the body and the hand, share of the way: pulled out first, then
// round the outside. At the shoulder its tip goes behind the head and up.
@(private)
drawn :: proc(f: ^Body_Frame, pose: ^weapon.Hand_Pose, rest: Rest, side: Side, on, held: XForm, share: f32) -> XForm {
	left := weapon.normalize(weapon.cross(f.up, f.forward))
	out := side == .Left ? left : -left
	grip := pose.wrist.pos
	from, to := weapon.transform_point(on, grip), weapon.transform_point(held, grip)
	over: Vec3
	middle: Quat
	if rest == .Shoulders {
		over = f.shoulder[side] + f.up * 17 + out * 7 + f.forward * 3
		tip := weapon.rotate(on.rot, weapon.UNIT_X)
		middle = weapon.q_mul(weapon.from_to(tip, weapon.normalize(f.up * .5 - f.forward * .7 + out * .5)), on.rot)
	} else {
		over = (from + to) / 2 + f.forward * 9 + f.up * 4
		middle = weapon.slerp(on.rot, held.rot, .5)
	}
	at := weapon.lerp3(weapon.lerp3(from, over, share), weapon.lerp3(over, to, share), share)
	rot := weapon.slerp(weapon.slerp(on.rot, middle, share), weapon.slerp(middle, held.rot, share), share)
	return {at - weapon.rotate(rot, grip), rot}
}

// Changes the speed of the point at arm along dir by change, with at most
// limit of it as a force on the middle.
@(private = "file")
push :: proc "contextless" (speed, spin: ^Vec3, rot: Quat, inertia, arm, dir: Vec3, change, limit: f32) {
	turn := weapon.cross(arm, dir)
	eased := weapon.rotate(rot, weapon.rotate(weapon.conj(rot), turn) / inertia)
	give := 1 + weapon.dot(weapon.cross(eased, arm), dir)
	amount := min(change / give, limit)
	speed^ += dir * amount
	spin^ += eased * amount
}

@(private = "file")
lowest :: proc "contextless" (item: ^Item, x: XForm) -> f32 {
	z := max(f32)
	for c in 0 ..< 8 {
		p := Vec3{c & 1 != 0 ? item.high.x : item.low.x, c & 2 != 0 ? item.high.y : item.low.y, c & 4 != 0 ? item.high.z : item.low.z}
		z = min(z, weapon.transform_point(x, p).z)
	}
	return z
}
