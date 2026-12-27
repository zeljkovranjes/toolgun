package weapon

import "core:math"

// The fingers of a hand on a handle, closed once more the way fingers close:
// what lies beside one, a trigger guard over the middle finger, is slid
// along and does not stop it.

@(private = "file")
STEP :: f32(3 * math.PI / 180)
// What a finger gives before it counts as inside, in.
@(private = "file")
SOFT :: f32(.08)

// Wraps the fingers around the handle, the index finger on the trigger when
// there is one. along is the same hand with that finger straight on the side
// of the weapon instead.
rewrap :: proc(r: ^Grasp_Request, a: ^Weapon_Analysis, pose: ^Hand_Pose) -> (along: Hand_Pose, has_along: bool) {
	trigger: Vec3
	has_trigger: bool
	if is_firearm(a.type.type) {
		trigger, has_trigger = trigger_face(r, a)
	}
	down := dot(r.surface.axis, r.index_toward) > 0 ? -r.surface.axis : r.surface.axis
	// The guard under the trigger: the other fingers are below it.
	guard: Mesh_Hit
	has_guard: bool
	if has_trigger {
		guard, has_guard = bvh_raycast(r.weapon^, trigger + UNIT_X * .3, -UNIT_Z, 1.6)
	}
	best := pose^
	best_cost := F32_MAX
	// Lower, a finger has its room under the guard; further around, it gets
	// past the side of the handle and closes over its front.
	for lower: f32 = 0; lower <= 1.21; lower += .15 {
		for around: f32 = 0; around <= .81; around += .2 {
			trial := pose^
			trial.wrist.pos += down * lower + UNIT_X * (is_firearm(a.type.type) ? around : 0)
			cost := lower * .5 + around * .5
			shape := hand_shape_of(r.hand, &trial)
			for p in shape.palm_points {
				if gap, _, near := gap_at(r, p, 2); near {
					cost += max(-gap - .05, 0) * 3 + max(gap - .35, 0) * .5
				}
			}
			for &finger in r.hand.fingers {
				if finger.kind == .Thumb || finger.kind == .Index && has_trigger || cost >= best_cost {
					continue
				}
				cost += wrap_finger(r, &trial, &finger)
				bent: f32
				for f in flex_of(&trial, finger.kind) {
					bent += f
				}
				cost += max(1.7 - bent, 0) * .8
				if has_guard {
					for s in finger_segments(r.hand, &trial, &finger) {
						cost += max(s.b.z + s.radius * .7 - guard.point.z, 0) * 2
					}
				}
			}
			if cost < best_cost {
				best, best_cost = trial, cost
			}
			if !is_firearm(a.type.type) {
				break
			}
		}
	}
	pose^ = best
	index := hand_finger(r.hand, .Index)
	if !has_trigger || index == nil || len(index.joints) != 3 {
		return
	}
	along = pose^
	index_on_trigger(r, pose, index, trigger)
	index_along(r, &along, index, trigger)
	return along, true
}

// The middle of the trigger's front. Without a part of its own it is what
// stands in the hole of the guard, ahead of the grip.
trigger_face :: proc(r: ^Grasp_Request, a: ^Weapon_Analysis) -> (face: Vec3, ok: bool) {
	if part := analysis_part(a, .Trigger); part != nil {
		if front, hit := bvh_raycast(r.weapon^, part.center + UNIT_X * .7, -UNIT_X, 1.2); hit {
			return front.point, true
		}
		return part.center, true
	}
	CELL :: f32(.08)
	COLUMNS :: 64
	ROWS :: 60
	from := Vec3{r.surface.contact.x - .5, 0, r.surface.contact.z - 1}
	solid :: proc(r: ^Grasp_Request, p: Vec3) -> bool {
		c, near := bvh_closest(r.weapon^, p, 3)
		return near && c.inside
	}
	// A hole a finger goes through, not the room inside a hollow grip.
	open_across :: proc(r: ^Grasp_Request, p: Vec3) -> bool {
		_, left := bvh_raycast(r.weapon^, p, UNIT_Y, 2)
		_, right := bvh_raycast(r.weapon^, p, -UNIT_Y, 2)
		return !left && !right
	}
	// In each column the empty stretch with the thin guard under it and the
	// frame over it.
	low, high: [COLUMNS]f32
	for x in 0 ..< COLUMNS {
		under, start := -1, -1
		for z in 0 ..< ROWS {
			p := from + Vec3{f32(x), 0, f32(z)} * CELL
			if solid(r, p) {
				if start >= 0 && under >= 0 {
					height := f32(z - start) * CELL
					if height > .35 && height < 2 && height > high[x] - low[x] && open_across(r, from + Vec3{f32(x), 0, f32(z + start) / 2} * CELL) {
						low[x], high[x] = from.z + f32(start) * CELL, p.z
					}
				}
				under = start >= 0 || under < 0 ? z : under
				start = -1
			} else if start < 0 {
				start = z
				// The guard is a strip, not the grip.
				if under >= 0 && f32(z - under) * CELL > .6 {
					under = -1
				}
			}
		}
	}
	// The hole from the back to the front, the trigger may part it.
	first, last, split := -1, -1, -1
	for x in 0 ..< COLUMNS {
		if high[x] <= low[x] {
			continue
		}
		if first < 0 {
			first = x
		} else if x - last > 1 {
			if f32(x - last) * CELL > .8 {
				break
			}
			split = x
		}
		last = x
	}
	width := f32(last - first + 1) * CELL
	if first < 0 || width < .5 || width > 4 {
		return
	}
	at := split >= 0 ? split : first + int(f32(last - first) * .35)
	return {from.x + f32(at) * CELL, 0, low[at] + (high[at] - low[at]) * .5}, true
}

@(private = "file")
gap_at :: proc(r: ^Grasp_Request, p: Vec3, reach: f32) -> (gap: f32, out: Vec3, near: bool) {
	c, ok := bvh_closest(r.weapon^, p, reach)
	if !ok {
		return
	}
	out = safe_normalize(c.inside ? c.point - p : p - c.point, {})
	return c.inside ? -c.distance : c.distance, out, true
}

// Whether closing the finger further presses it into something, and with
// which joint. beside is how deep it is in what it slides along.
@(private = "file")
pressed :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, finger: ^Finger_Rig, from: int) -> (joint: int, beside: f32) {
	joint = -1
	flex := flex_of(pose, finger.kind)
	now := finger_segments(r.hand, pose, finger)
	before: [3]f32
	copy(before[:], flex)
	for j in from ..< len(flex) {
		flex[j] += STEP
	}
	next := finger_segments(r.hand, pose, finger)
	copy(flex, before[:len(flex)])
	for i in 0 ..< len(finger.joints) {
		if i < from {
			continue
		}
		for k in 1 ..= 5 {
			p, q := lerp3(now[i].a, now[i].b, f32(k) / 5), lerp3(next[i].a, next[i].b, f32(k) / 5)
			gap, out, near := gap_at(r, p, now[i].radius + .2)
			if !near || gap > now[i].radius {
				continue
			}
			if dot(out, safe_normalize(q - p, {})) < -.35 {
				if joint < 0 && gap < now[i].radius - SOFT * .5 {
					joint = i
				}
			} else {
				beside = max(beside, now[i].radius - gap - SOFT)
			}
		}
	}
	return
}

// All joints together until one is pressed on, then those after it. Returns
// how bad it is: not reached, or deep in what is beside it.
@(private = "file")
wrap_finger :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, finger: ^Finger_Rig) -> (cost: f32) {
	RATIOS := [3]f32{1, 1.15, .85}
	flex := flex_of(pose, finger.kind)
	for &f in flex {
		f = 0
	}
	first := -1
	for _ in 0 ..< 60 {
		if first, _ = pressed(r, pose, finger, 0); first >= 0 {
			break
		}
		moved := false
		for &f, j in flex {
			next := min(finger.max_flex[j], f + STEP * RATIOS[min(j, 2)])
			moved ||= next > f
			f = next
		}
		if !moved {
			break
		}
	}
	if first < 0 {
		return 1
	}
	for j in first + 1 ..< len(flex) {
		for _ in 0 ..< 40 {
			if at, _ := pressed(r, pose, finger, j); at >= 0 || flex[j] >= finger.max_flex[j] {
				break
			}
			flex[j] = min(finger.max_flex[j], flex[j] + STEP)
		}
	}
	_, beside := pressed(r, pose, finger, 0)
	return beside * 4
}

// How deep the finger is in the weapon, summed over its length.
@(private = "file")
depth :: proc(r: ^Grasp_Request, segments: [3]Hand_Segment, soft: f32) -> (deep: f32) {
	for s in segments {
		for k in 1 ..= 4 {
			if gap, _, near := gap_at(r, lerp3(s.a, s.b, f32(k) / 4), s.radius + .1); near {
				deep += max(s.radius - soft - gap, 0)
			}
		}
	}
	return
}

// Its last pad on the front of the trigger, the finger bent evenly.
@(private = "file")
index_on_trigger :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, index: ^Finger_Rig, face: Vec3) {
	flex := flex_of(pose, .Index)
	target := face + UNIT_X * segment_radius(index, 2) * .85
	best: [3]f32
	best_spread: f32
	best_cost := F32_MAX
	for spread: f32 = -.3; spread <= .31; spread += .1 {
		pose.spread[.Index] = spread
		for a: f32 = -.1; a <= 1.2; a += .1 {
			for b: f32 = .1; b <= 1.5; b += .1 {
				for c: f32 = .1; c <= 1; c += .15 {
					flex[0], flex[1], flex[2] = a, b, c
					s := finger_segments(r.hand, pose, index)
					cost := distance(lerp3(s[2].a, s[2].b, .6), target) * 2 + abs(c - b * .6) * .3 + abs(spread) * .2
					if cost < best_cost {
						if cost += depth(r, s, .12) * 1.5; cost < best_cost {
							best, best_spread, best_cost = {a, b, c}, spread, cost
						}
					}
				}
			}
		}
	}
	copy(flex, best[:])
	pose.spread[.Index] = best_spread
}

// Straight on the side of the weapon, over the trigger.
@(private = "file")
index_along :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, index: ^Finger_Rig, trigger: Vec3) {
	flex := flex_of(pose, .Index)
	out: f32 = r.hand.side == .Right ? -1 : 1
	best: [3]f32
	best_spread: f32
	best_cost := F32_MAX
	for spread: f32 = -.84; spread <= .85; spread += .06 {
		pose.spread[.Index] = spread
		for a: f32 = -.35; a <= .7; a += .06 {
			for b: f32 = 0; b <= .5; b += .08 {
				flex[0], flex[1], flex[2] = a, b, b * .5
				s := finger_segments(r.hand, pose, index)
				tip := s[2].b
				cost := (1 - dot(safe_normalize(tip - s[0].a, UNIT_X), UNIT_X)) * 2 + max(trigger.z + .55 - tip.z, tip.z - trigger.z - 1.1, 0) * 1.5 + b * .3
				gap, _, near := gap_at(r, tip, 2)
				cost += abs((near ? gap : 2) - s[2].radius)
				// Outside, not through the guard.
				for g in s {
					cost += max(.3 - g.b.y * out, 0) * 3
				}
				if cost < best_cost {
					if cost += depth(r, s, .06) * 3; cost < best_cost {
						best, best_spread, best_cost = {a, b, b * .5}, spread, cost
					}
				}
			}
		}
	}
	copy(flex, best[:])
	pose.spread[.Index] = best_spread
}
