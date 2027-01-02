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
reach_item :: proc(item: ^Item, body: ^Body, r: ^Result, hands: []Hands_At, goals: [Side][]Hand_Goal, weights: [][]f32, d: Document) {
	m := &r.motion
	n := len(m.skeleton.bones)
	fps := m.fps
	swivel: [Side][]f32
	for side in Side {
		swivel[side] = make([]f32, m.frames, context.temp_allocator)
	}
	world := make([]XForm, n, context.temp_allocator)
	pose := weapon.Character_Pose{m.skeleton, nil, world, true}
	trial := make([]XForm, n, context.temp_allocator)
	// How the elbows turn is chosen frame by frame, then calmed over time.
	for i in 0 ..< m.frames {
		at := m.locals[i * n:(i + 1) * n]
		for side in Side {
			if goals[side][i].weight < .02 {
				continue
			}
			target := goals[side][i].wrist
			best := max(f32)
			// Further round only when nothing near the motion's own is good.
			for k in 0 ..= 20 {
				if k > 10 && best < 60 {
					break
				}
				angle := f32((k + 1) / 2) * (k % 2 == 0 ? 12 : -12)
				copy(trial, at)
				pose.locals, pose.dirty = trial, true
				arm_to(&pose, body.rig[side], &body.frames[i], target, side, angle)
				w := weapon.pose_world_of(&pose)
				bend := wrist_bend(w, body.rig[side])
				cost := math.pow(max(bend - WRIST_EASY, 0), 1.5) + angle * angle * .012
				// Not into the ribs.
				elbow := w[body.rig[side].lower_arm].pos - body.frames[i].shoulder[side]
				inward := weapon.safe_normalize(body.frames[i].shoulder[other(side)] - body.frames[i].shoulder[side], {})
				cost += max(weapon.dot(elbow, inward) - 2, 0) * 12
				// The forearm goes round the trunk, not through it.
				for share in ([?]f32{.35, .65, 1}) {
					at := weapon.lerp3(w[body.rig[side].lower_arm].pos, w[body.rig[side].hand].pos, share)
					cost += weapon.length(out_of_trunk(&body.frames[i], at, ARM_RADIUS)) * 25
				}
				if cost < best {
					best, swivel[side][i] = cost, angle
				}
			}
		}
	}
	for side in Side {
		// Outside a hold the elbow is the motion's own.
		for &a, i in swivel[side] {
			a *= goals[side][i].weight
		}
		smooth_values(swivel[side], .16, fps)
	}
	gap_total: f32
	gaps := 0
	turned: [Side]Quat
	met := [Side][]int{.Left = meetings(goals[.Left]), .Right = meetings(goals[.Right])}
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
		} else if use > 0 && WHATS[item.what].watched && d.head > 0 {
			look_at(item, body, &body.frames[i], r, &pose, i, use * d.head)
		}
		for side in Side {
			goal := &goals[side][i]
			w := goal.weight
			if w <= 1e-3 {
				turned[side] = {}
				continue
			}
			rig := body.rig[side]
			target := goal.wrist
			if at := met[side][i]; w <= .999 && at != i {
				// It goes for where the item will be when they meet, not after
				// it all the way.
				then := goals[side][at].wrist
				then.pos += body.frames[i].shoulder[side] - body.frames[at].shoulder[side]
				target = {weapon.lerp3(then.pos, target.pos, w), weapon.slerp(then.rot, target.rot, w)}
			}
			shrug(&pose, rig, target, w)
			out: f32 = side == .Left ? 1 : -1
			way := on_the_way(&pose, rig, &body.frames[i], target, w, side, &turned[side])
			arm_to(&pose, rig, &body.frames[i], way, side, swivel[side][i] * smoother(w * 1.4) + hands[i].adjust.elbows[side] * out * w)
			weapon.arm_ik_apply_fingers(&pose, rig, &goal.pose, w)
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
		at := weapon.pose_world_of(&pose)
		for side in Side {
			goals[side][i].is = at[body.rig[side].hand]
		}
	}
	r.mean_gap = gaps > 0 ? gap_total / f32(gaps) : 0
}

@(private)
hold_weights :: proc(item: ^Item, r: ^Result, side: Side, weights: [][]f32) -> []f32 {
	out := make([]f32, r.motion.frames, context.temp_allocator)
	for b, k in r.blocks {
		// Used with the one hand it has a place for.
		one := b.kind == .Use && side != r.main && item.what != .None && !item.has[.Support]
		if holds(b.kind, side, r.main) && !one {
			for &w, i in out {
				w += weights[k][i]
			}
		}
	}
	return out
}

// Half as thick as a forearm, in.
@(private)
ARM_RADIUS :: f32(1.6)

// How a point has to move to leave the trunk by the nearest way round it.
@(private)
out_of_trunk :: proc(f: ^Body_Frame, p: Vec3, radius: f32) -> Vec3 {
	top := (f.shoulder[.Left] + f.shoulder[.Right]) / 2
	axis := top - f.hips
	along := weapon.dot(p - f.hips, axis) / max(weapon.length_sq(axis), 1)
	if along < -.15 || along > .95 {
		return {}
	}
	from := p - f.hips - axis * along
	far := weapon.length(from)
	// It ends softly above and below.
	need := (TRUNK_RADIUS * f.wide + radius) * smoother((along + .15) / .15) * smoother((.95 - along) / .15) - far
	return need > 0 ? (far > .5 ? from / far : f.forward) * need : {}
}

// The same for a point on its way, as far as it is deeper in than both ends.
@(private)
round_trunk :: proc(f: ^Body_Frame, from, to, at: Vec3, share: f32) -> Vec3 {
	out := out_of_trunk(f, at, ARM_RADIUS)
	deep := weapon.length(out)
	if deep <= 0 {
		return {}
	}
	ends := weapon.length(out_of_trunk(f, from, ARM_RADIUS)) * (1 - share) + weapon.length(out_of_trunk(f, to, ARM_RADIUS)) * share
	return out * (max(deep - ends, 0) / deep)
}

// For each frame the nearest at which the hand is all the way there.
@(private = "file")
meetings :: proc(goals: []Hand_Goal) -> []int {
	out := make([]int, len(goals), context.temp_allocator)
	for &o, i in out {
		o = goals[i].weight > .999 ? i : i > 0 && goals[i].weight <= goals[i - 1].weight && goals[i].weight > 0 ? out[i - 1] : i
	}
	for i := len(goals) - 2; i >= 0; i -= 1 {
		if goals[i].weight <= .999 && goals[i].weight > 0 && goals[i].weight < goals[i + 1].weight {
			out[i] = out[i + 1]
		}
	}
	return out
}

// Where a hand is that has gone share of the way. From beside the hip to over
// the shoulder it swings round the shoulder; straight on it would fold the arm.
@(private = "file")
on_the_way :: proc(pose: ^weapon.Character_Pose, rig: ^weapon.Hand_Rig, f: ^Body_Frame, target: XForm, share: f32, side: Side, turned: ^Quat) -> XForm {
	w := weapon.pose_world_of(pose)
	hand, shoulder := w[rig.hand], w[rig.upper_arm].pos
	// Close to half a turn the shorter way changes sides from one frame to the
	// next. It goes on the way it began.
	turn := weapon.q_normalize(weapon.q_mul(weapon.conj(hand.rot), target.rot))
	if turned^ == {} ? turn.w < 0 : weapon.q_dot(turn, turned^) < 0 {
		turn = weapon.q_neg(turn)
	}
	turned^ = turn
	if share > .999 {
		return target
	}
	angle := 2 * math.acos(clamp(turn.w, -1, 1))
	x := XForm{weapon.lerp3(hand.pos, target.pos, share), weapon.q_normalize(weapon.q_mul(hand.rot, weapon.axis_angle({turn.x, turn.y, turn.z}, angle * share)))}
	from, to := hand.pos - shoulder, target.pos - shoulder
	round := smoother((weapon.deg(weapon.v_angle_between(from, to)) - 60) / 60)
	if round <= 0 {
		x.pos += round_trunk(f, hand.pos, target.pos, x.pos, share)
		return x
	}
	out := weapon.safe_normalize(f.shoulder[side] - f.shoulder[other(side)], {})
	a, b := weapon.safe_normalize(from, f.forward), weapon.safe_normalize(to, f.forward)
	// Even steps along an arc that bows out ahead and to its own side.
	middle := weapon.safe_normalize(a + b + (f.forward + out * .6) * .7, f.forward)
	dir := arc(arc(a, middle, share), arc(middle, b, share), share)
	far := weapon.length(from) + (weapon.length(to) - weapon.length(from)) * share
	x.pos = weapon.lerp3(x.pos, shoulder + dir * far, round)
	x.pos += round_trunk(f, hand.pos, target.pos, x.pos, share)
	return x
}

@(private = "file")
arc :: proc(a, b: Vec3, share: f32) -> Vec3 {
	return weapon.rotate(weapon.slerp(weapon.QUAT_IDENTITY, weapon.from_to(a, b), share), a)
}

// The arm onto its target, its elbow on the side the motion has it, then turned
// about the line from the shoulder to the wrist, which moves neither.
@(private)
arm_to :: proc(pose: ^weapon.Character_Pose, rig: ^weapon.Hand_Rig, f: ^Body_Frame, target: XForm, side: Side, swivel: f32) {
	w := weapon.pose_world_of(pose)
	shoulder := w[rig.upper_arm].pos
	was, wrist := w[rig.lower_arm].pos - shoulder, w[rig.hand].pos - shoulder
	weapon.arm_ik_solve(pose, rig, target)
	w = weapon.pose_world_of(pose)
	upper, hand := w[rig.upper_arm], w[rig.hand]
	axis := hand.pos - shoulder
	if weapon.length(axis) < 1 || weapon.length(wrist) < 1 {
		return
	}
	along := weapon.normalize(axis)
	// The side is carried over by way of an arm held out ahead, so that it
	// turns steadily wherever the hand goes but straight behind.
	bent := was - wrist * (weapon.dot(was, wrist) / weapon.length_sq(wrist))
	sure := clamp(weapon.length(bent) / 2, 0, 1)
	out := weapon.safe_normalize(f.shoulder[side] - f.shoulder[other(side)], {})
	elbow := weapon.rotate(weapon.from_to(wrist, f.forward), weapon.safe_normalize(bent, {})) * sure + (out * .3 - f.up) * (1 - sure)
	elbow = weapon.rotate(weapon.from_to(f.forward, along), elbow)
	is := w[rig.lower_arm].pos - shoulder
	turn := math.atan2(weapon.dot(weapon.cross(is, elbow), along), weapon.dot(is, elbow) - weapon.dot(is, along) * weapon.dot(elbow, along))
	weapon.pose_set_world_rotation(pose, rig.upper_arm, weapon.q_normalize(weapon.q_mul(weapon.axis_angle(axis, turn + weapon.rad(swivel)), upper.rot)))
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

// The head turns to what is looked at.
@(private = "file")
look_at :: proc(item: ^Item, body: ^Body, f: ^Body_Frame, r: ^Result, pose: ^weapon.Character_Pose, i: int, weight: f32) {
	if body.neck < 0 {
		return
	}
	line := weapon.transform_point(r.item[i], item.use_at) - (f.eye[.Left] + f.eye[.Right]) / 2
	turn := weapon.from_to(f.look, weapon.safe_normalize(line, f.look))
	if angle := weapon.deg(weapon.q_angle_between(weapon.QUAT_IDENTITY, turn)); angle > HEAD_TURN {
		turn = weapon.slerp(weapon.QUAT_IDENTITY, turn, HEAD_TURN / angle)
	}
	turn = weapon.slerp(weapon.QUAT_IDENTITY, turn, weight)
	neck := weapon.pose_world_of(pose)[body.neck].rot
	weapon.pose_set_world_rotation(pose, body.neck, weapon.q_normalize(weapon.q_mul(turn, neck)))
	r.changed[body.neck] = true
}

// Where the result is not good, compared with the motion as it came.
@(private)
check :: proc(before: ^Motion, body: ^Body, r: ^Result, goals: [Side][]Hand_Goal, actions: []Action, allocator := context.allocator) -> []Mark {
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
			target := goals[side][i].wrist
			a.short[i] = weapon.distance(a.palm[i], weapon.transform_point(target, rig.palm_center))
			a.bend[i] = wrist_bend(world, rig)
		}
	}
	for side in Side {
		held := goals[side]
		a := &after[side]
		bad := make([]f32, before.frames, context.temp_allocator)
		for g, i in held {
			bad[i] = g.weight > .999 && a.short[i] > .4 ? a.short[i] : 0
		}
		mark_runs(&marks, bad, .Reach, side, fps)
		for g, i in held {
			bad[i] = g.weight > .999 && a.bend[i] > 80 ? a.bend[i] : 0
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
	for a in actions {
		for b in r.blocks {
			if one := b.kind == .Left ? Side.Left : .Right; a.at >= b.from && a.at < b.to && (b.kind == .Left || b.kind == .Right) && one == a.side {
				append(&marks, Mark{a.at, a.at + max(a.stay, .1), .Away, a.side, 1})
			}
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
