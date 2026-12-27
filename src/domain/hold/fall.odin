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
fall :: proc(item: ^Item, body: ^Body, main: Side, lies: Maybe(XForm), blocks: []Block, paths: [][]XForm, k: int, fps: f32) {
	path := paths[k]
	n := len(path)
	floor := body.floor
	if n == 0 {
		return
	}
	start := frame_at(blocks[k].from, fps, n)
	rest := blocks[k].rest
	if rest == .Hip || rest == .Shoulders {
		for &p, i in path {
			p = worn(item, &body.frames[i], rest, main)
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

// On the body: pointing down beside the hip, or down across the back.
@(private = "file")
worn :: proc(item: ^Item, f: ^Body_Frame, rest: Rest, main: Side) -> XForm {
	left := weapon.normalize(weapon.cross(f.up, f.forward))
	out := main == .Left ? left : -left
	middle := (item.low + item.high) / 2
	thick := (item.high.y - item.low.y) / 2
	x: XForm
	at: Vec3
	if rest == .Hip {
		// On the side of the hand that draws it, its top forward.
		x.rot = weapon.from_axes(weapon.normalize(-f.up - f.forward * .15), weapon.cross(f.forward, -f.up))
		at = f.hips + out * (6.5 + thick) - f.up * 2
		middle.x = item.low.x + (item.high.x - item.low.x) * .3
	} else {
		// The end that is held is over the shoulder.
		ahead := weapon.normalize(-f.up - out * .6)
		x.rot = weapon.from_axes(ahead, -f.forward)
		at = (f.shoulder[.Left] + f.shoulder[.Right]) / 2 - f.forward * (6 + thick) - f.up * 5
	}
	x.pos = at - weapon.rotate(x.rot, middle)
	return x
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
