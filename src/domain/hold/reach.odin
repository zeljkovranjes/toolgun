package hold

import "core:math"
import "core:slice"

import "../weapon"

// A shoulder gives this much, in degrees, before an arm counts as too short.
@(private)
SHRUG :: f32(14)
@(private)
HEAD_TURN :: f32(24)
// A wrist bends this far without looking strained, in degrees.
@(private)
WRIST_EASY :: f32(40)

// Brings the arms, fingers and head of every frame to the item.
@(private)
reach_item :: proc(item: ^Item, body: ^Body, r: ^Result, hands: []Hands_At, weights: [][]f32, d: Document) {
	m := &r.motion
	n := len(m.skeleton.bones)
	fps := m.fps
	hold: [Side][]f32
	swivel: [Side][]f32
	for side in Side {
		hold[side] = hold_weights(r, side, weights)
		swivel[side] = make([]f32, m.frames, context.temp_allocator)
	}
	world := make([]XForm, n, context.temp_allocator)
	pose := weapon.Character_Pose{m.skeleton, nil, world, true}
	trial := make([]XForm, n, context.temp_allocator)
	// How the elbows turn is chosen frame by frame, then calmed over time.
	for i in 0 ..< m.frames {
		at := m.locals[i * n:(i + 1) * n]
		for side in Side {
			if hold[side][i] < .02 {
				continue
			}
			target := weapon.compose(r.item[i], hands[i].pose[side].wrist)
			best := max(f32)
			for k in -5 ..= 5 {
				angle := f32(k) * 12
				copy(trial, at)
				pose.locals, pose.dirty = trial, true
				arm_to(&pose, body.rig[side], target, 1, angle)
				w := weapon.pose_world_of(&pose)
				bend := wrist_bend(w, body.rig[side])
				cost := math.pow(max(bend - WRIST_EASY, 0), 1.5) + angle * angle * .012
				// Not into the ribs.
				elbow := w[body.rig[side].lower_arm].pos - body.frames[i].shoulder[side]
				inward := weapon.safe_normalize(body.frames[i].shoulder[other(side)] - body.frames[i].shoulder[side], {})
				cost += max(weapon.dot(elbow, inward) - 2, 0) * 12
				if cost < best {
					best, swivel[side][i] = cost, angle
				}
			}
		}
	}
	for side in Side {
		// Outside a hold the elbow is the motion's own.
		for &a, i in swivel[side] {
			a *= hold[side][i]
		}
		smooth_values(swivel[side], .16, fps)
	}
	gap_total: f32
	gaps := 0
	for i in 0 ..< m.frames {
		pose.locals, pose.dirty = m.locals[i * n:(i + 1) * n], true
		use: f32
		for b, k in r.blocks {
			if b.kind == .Use {
				use += weights[k][i]
			}
		}
		if use > 0 && item.use == .Shoulder && d.head > 0 {
			look_along(item, body, &body.frames[i], r, &pose, i, use * d.head)
		}
		for side in Side {
			w := hold[side][i]
			if w <= 1e-3 {
				continue
			}
			rig := body.rig[side]
			hand := &hands[i].pose[side]
			target := weapon.compose(r.item[i], hand.wrist)
			shrug(&pose, rig, target, w)
			out: f32 = side == .Left ? 1 : -1
			arm_to(&pose, rig, target, w, swivel[side][i] + hands[i].adjust.elbows[side] * out * w)
			weapon.arm_ik_apply_fingers(&pose, rig, hand, w)
			for b in ([?]int{rig.clavicle, rig.upper_arm, rig.lower_arm, rig.hand}) {
				if b >= 0 {
					r.changed[b] = true
				}
			}
			for f in rig.fingers {
				for b in f.joints {
					r.changed[b] = true
				}
			}
			if w > .999 {
				gap := weapon.distance(weapon.transform_point(weapon.pose_world_of(&pose)[rig.hand], rig.palm_center), weapon.transform_point(target, rig.palm_center))
				r.worst_gap = max(r.worst_gap, gap)
				gap_total += gap
				gaps += 1
			}
		}
	}
	r.mean_gap = gaps > 0 ? gap_total / f32(gaps) : 0
}

@(private)
hold_weights :: proc(r: ^Result, side: Side, weights: [][]f32) -> []f32 {
	out := make([]f32, r.motion.frames, context.temp_allocator)
	for b, k in r.blocks {
		if holds(b.kind, side, r.main) {
			for &w, i in out {
				w += weights[k][i]
			}
		}
	}
	return out
}

// The arm onto its target, then its elbow turned about the line from the
// shoulder to the wrist, which moves neither.
@(private)
arm_to :: proc(pose: ^weapon.Character_Pose, rig: ^weapon.Hand_Rig, target: XForm, weight, swivel: f32) {
	weapon.arm_ik_solve(pose, rig, target, weight)
	if abs(swivel) < .01 {
		return
	}
	w := weapon.pose_world_of(pose)
	shoulder, hand := w[rig.upper_arm], w[rig.hand]
	axis := hand.pos - shoulder.pos
	if weapon.length(axis) < 1 {
		return
	}
	turn := weapon.axis_angle(axis, weapon.rad(swivel))
	weapon.pose_set_world_rotation(pose, rig.upper_arm, weapon.q_normalize(weapon.q_mul(turn, shoulder.rot)))
	weapon.pose_set_world_rotation(pose, rig.hand, hand.rot)
}

// The angle between the forearm and the hand.
@(private)
wrist_bend :: proc(world: []XForm, rig: ^weapon.Hand_Rig) -> f32 {
	forearm := world[rig.hand].pos - world[rig.lower_arm].pos
	return weapon.deg(weapon.v_angle_between(forearm, weapon.rotate(world[rig.hand].rot, rig.finger_direction)))
}

// The collarbone helps an arm that is too short.
@(private = "file")
shrug :: proc(pose: ^weapon.Character_Pose, rig: ^weapon.Hand_Rig, target: XForm, weight: f32) {
	if rig.clavicle < 0 {
		return
	}
	w := weapon.pose_world_of(pose)
	shoulder := w[rig.upper_arm].pos
	reach := weapon.distance(shoulder, w[rig.lower_arm].pos) + weapon.distance(w[rig.lower_arm].pos, w[rig.hand].pos)
	line := target.pos - shoulder
	// From a nearly straight arm on, so that it does not set in all at once.
	short := weapon.length(line) - reach * .94
	if short <= 0 {
		return
	}
	from := shoulder - w[rig.clavicle].pos
	turn := weapon.from_to(from, from + weapon.safe_normalize(line, {}) * short)
	if angle := weapon.deg(weapon.q_angle_between(weapon.QUAT_IDENTITY, turn)); angle > SHRUG {
		turn = weapon.slerp(weapon.QUAT_IDENTITY, turn, SHRUG / angle)
	}
	turn = weapon.slerp(weapon.QUAT_IDENTITY, turn, weight)
	weapon.pose_set_world_rotation(pose, rig.clavicle, weapon.q_normalize(weapon.q_mul(turn, w[rig.clavicle].rot)))
}

// The head comes to the sights: its eye to the line of sight, by the neck.
@(private = "file")
look_along :: proc(item: ^Item, body: ^Body, f: ^Body_Frame, r: ^Result, pose: ^weapon.Character_Pose, i: int, weight: f32) {
	off := sight_off(item, f, r.item[i], r.main)
	if weapon.length(off) < .05 || body.neck < 0 {
		return
	}
	w := weapon.pose_world_of(pose)
	neck := w[body.neck]
	from := f.eye[r.main] - neck.pos
	turn := weapon.from_to(from, from - off)
	if angle := weapon.deg(weapon.q_angle_between(weapon.QUAT_IDENTITY, turn)); angle > HEAD_TURN {
		turn = weapon.slerp(weapon.QUAT_IDENTITY, turn, HEAD_TURN / angle)
	}
	turn = weapon.slerp(weapon.QUAT_IDENTITY, turn, weight)
	head := w[body.head].rot
	weapon.pose_set_world_rotation(pose, body.neck, weapon.q_normalize(weapon.q_mul(turn, neck.rot)))
	// Leaning over, it still looks where it did for the most part.
	keep := weapon.slerp(weapon.q_normalize(weapon.q_mul(turn, head)), head, .5)
	weapon.pose_set_world_rotation(pose, body.head, keep)
	r.changed[body.neck], r.changed[body.head] = true, true
}

// Where the result is not good, compared with the motion as it came.
@(private)
check :: proc(before: ^Motion, body: ^Body, r: ^Result, hands: []Hands_At, weights: [][]f32, allocator := context.allocator) -> []Mark {
	marks := make([dynamic]Mark, allocator)
	n := len(before.skeleton.bones)
	fps := before.fps
	world := make([]XForm, n, context.temp_allocator)
	after: [Side]struct {
		palm, elbow: []Vec3,
		short, bend: []f32,
	}
	for side in Side {
		after[side] = {make([]Vec3, before.frames, context.temp_allocator), make([]Vec3, before.frames, context.temp_allocator), make([]f32, before.frames, context.temp_allocator), make([]f32, before.frames, context.temp_allocator)}
	}
	for i in 0 ..< before.frames {
		weapon.pose_world(before.skeleton^, r.motion.locals[i * n:(i + 1) * n], world)
		for side in Side {
			rig := body.rig[side]
			a := &after[side]
			a.palm[i] = weapon.transform_point(world[rig.hand], rig.palm_center)
			a.elbow[i] = world[rig.lower_arm].pos
			target := weapon.compose(r.item[i], hands[i].pose[side].wrist)
			a.short[i] = weapon.distance(a.palm[i], weapon.transform_point(target, rig.palm_center))
			a.bend[i] = wrist_bend(world, rig)
		}
	}
	for side in Side {
		held := hold_weights(r, side, weights)
		a := &after[side]
		bad := make([]f32, before.frames, context.temp_allocator)
		for w, i in held {
			bad[i] = w > .999 && a.short[i] > .4 ? a.short[i] : 0
		}
		mark_runs(&marks, bad, .Reach, side, fps)
		for w, i in held {
			bad[i] = w > .999 && a.bend[i] > 80 ? a.bend[i] : 0
		}
		mark_runs(&marks, bad, .Wrist, side, fps)
		palm, elbow := make([]Vec3, before.frames, context.temp_allocator), make([]Vec3, before.frames, context.temp_allocator)
		for &f, i in body.frames {
			palm[i], elbow[i] = f.palm[side], f.elbow[side]
		}
		was_palm, is_palm := sharpness(palm, fps), sharpness(a.palm, fps)
		was_elbow, is_elbow := sharpness(elbow, fps), sharpness(a.elbow, fps)
		reach := int(.2 * fps)
		for i in 0 ..< before.frames {
			lo, hi := max(0, i - reach), min(before.frames, i + reach + 1)
			more := max(is_palm[i] - 2 * slice.max(was_palm[lo:hi]), is_elbow[i] - 2 * slice.max(was_elbow[lo:hi]))
			bad[i] = more > 900 ? more : 0
		}
		mark_runs(&marks, bad, .Jerk, side, fps)
	}
	for b in r.blocks {
		if b.sure < .55 {
			append(&marks, Mark{b.from, b.to, .Unsure, r.main, b.sure})
		}
	}
	slice.sort_by(marks[:], proc(a, b: Mark) -> bool {return a.from < b.from})
	return marks[:]
}

// How sharply a point turns or speeds up, inches a second squared.
@(private)
sharpness :: proc(p: []Vec3, fps: f32) -> []f32 {
	out := make([]f32, len(p), context.temp_allocator)
	for i in 1 ..< len(p) - 1 {
		out[i] = weapon.length(p[i + 1] - 2 * p[i] + p[i - 1]) * fps * fps
	}
	return out
}

@(private = "file")
mark_runs :: proc(marks: ^[dynamic]Mark, bad: []f32, kind: Mark_Kind, side: Side, fps: f32) {
	for i := 0; i < len(bad); {
		if bad[i] <= 0 {
			i += 1
			continue
		}
		j, clear := i, 0
		worst: f32
		last := i
		// Runs with little between them are one.
		for j < len(bad) && clear < int(fps / 5) {
			if bad[j] > 0 {
				worst, last, clear = max(worst, bad[j]), j, 0
			} else {
				clear += 1
			}
			j += 1
		}
		append(marks, Mark{f32(i) / fps, f32(last + 1) / fps, kind, side, worst})
		i = last + 1
	}
}
