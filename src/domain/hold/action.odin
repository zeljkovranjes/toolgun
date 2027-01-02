package hold

import "core:math"

import "../weapon"

// Where a hand is to be in a frame, and how much.
@(private)
Hand_Goal :: struct {
	wrist:  XForm,
	pose:   weapon.Hand_Pose,
	weight: f32,
	// Where the arm got it to.
	is:     XForm,
}

// On the item where it holds it, and where its actions send it. Actions that
// follow closely go from one place straight to the next.
@(private)
hand_goals :: proc(item: ^Item, body: ^Body, r: ^Result, hands: []Hands_At, weights: [][]f32, d: Document) -> (goals: [Side][]Hand_Goal) {
	fps := r.motion.fps
	for side in Side {
		held := hold_weights(item, r, side, weights)
		goals[side] = make([]Hand_Goal, r.motion.frames, context.temp_allocator)
		for &g, i in goals[side] {
			pose := &hands[i].pose[side]
			g = {wrist = weapon.compose(r.item[i], pose.wrist), pose = pose^, weight = held[i]}
			t := (f32(i) + .5) / fps
			for a, k in d.actions {
				if a.side != side {
					continue
				}
				share := action_share(d.actions, k, t)
				if share <= 0 {
					continue
				}
				to, shape := action_hand(item, body, i, r.item[i], a)
				if g.weight <= 0 {
					g = {wrist = to, pose = shape, weight = share}
					continue
				}
				// Around the item, not through it.
				out: Vec3 = {0, side == .Left ? 1 : -1, 0}
				around := weapon.rotate(r.item[i].rot, out) * math.sin(share * math.PI) * 1.5
				between := weapon.lerp3(g.wrist.pos, to.pos, share)
				around += round_trunk(&body.frames[i], g.wrist.pos, to.pos, between + around, share)
				g.wrist = {between + around, weapon.slerp(g.wrist.rot, to.rot, share)}
				g.pose = weapon.hand_pose_lerp(g.pose, shape, share)
				g.weight = 1 - (1 - g.weight) * (1 - share)
			}
		}
	}
	return
}

@(private = "file")
action_share :: proc(actions: []Action, k: int, t: f32) -> f32 {
	a := actions[k]
	ease := max(a.ease, 1e-3)
	end := a.at + max(a.stay, 0)
	for next in actions[k + 1:] {
		if next.side == a.side {
			// It is still here until the next has it.
			if next.at - max(next.ease, 1e-3) < end + ease {
				return t >= next.at ? 0 : smoother((t - a.at + ease) / ease)
			}
			break
		}
	}
	return t < a.at ? smoother((t - a.at + ease) / ease) : t <= end ? 1 : 1 - smoother((t - end) / ease)
}

// The palm at the place, its fingers the way the forearm comes.
@(private = "file")
action_hand :: proc(item: ^Item, body: ^Body, i: int, x: XForm, a: Action) -> (wrist: XForm, pose: weapon.Hand_Pose) {
	rig := body.rig[a.side]
	f := &body.frames[i]
	left := weapon.normalize(weapon.cross(f.up, f.forward))
	side: f32 = a.side == .Left ? 1 : -1
	at, normal: Vec3
	curl: f32 = .3
	switch a.place {
	case .Item:
		out := weapon.length(a.out) > .1 ? weapon.normalize(a.out) : Vec3{0, side, 0}
		at, normal = weapon.transform_point(x, a.spot + out * rig.hand_length * .07), -weapon.rotate(x.rot, out)
		curl = .55
	case .Hip:
		at, normal = f.hips + left * side * 7.5 + f.forward * 1.5 - f.up * 1, -left * side
	case .Chest:
		at, normal = (f.shoulder[.Left] + f.shoulder[.Right]) / 2 + f.forward * 6 - f.up * 8 + left * side * 2.5, -f.forward
	case .Back:
		at, normal = f.shoulder[a.side] + f.up * 2.5 - f.forward * 4.5, f.forward
	}
	along := at - f.elbow[a.side]
	along -= normal * weapon.dot(along, normal)
	along = weapon.safe_normalize(along, f.forward)
	pose = weapon.hand_pose_open(rig, {})
	pose.wrist.rot = weapon.q_normalize(weapon.q_mul(weapon.from_axes(along, normal), weapon.conj(weapon.from_axes(rig.finger_direction, rig.palm_normal))))
	turn := turn_of(a.turn)
	if a.place == .Item {
		turn = weapon.q_mul(weapon.q_mul(x.rot, turn), weapon.conj(x.rot))
	}
	pose.wrist.rot = weapon.q_normalize(weapon.q_mul(turn, pose.wrist.rot))
	pose.wrist.pos = at - weapon.rotate(pose.wrist.rot, rig.palm_center)
	for kind in pose.has {
		for &joint in pose.flex[kind] {
			joint = (kind == .Thumb ? curl * .5 : curl * 1.3) * (1 + a.close)
		}
	}
	return pose.wrist, pose
}

// The parts of the item away from their places.
@(private)
move_parts :: proc(r: ^Result, goals: [Side][]Hand_Goal, moves: []Part_Move, allocator := context.allocator) {
	names := make([dynamic]string, allocator)
	for m in moves {
		known := false
		for n in names {
			known ||= n == m.part
		}
		if !known {
			append(&names, m.part)
		}
	}
	n := r.motion.frames
	r.parts = names[:]
	r.moved = make([]XForm, len(names) * n, allocator)
	for &x in r.moved {
		x = weapon.XFORM_IDENTITY
	}
	for m in moves {
		row: []XForm
		for name, k in names {
			if name == m.part {
				row = r.moved[k * n:(k + 1) * n]
			}
		}
		ease := max(m.ease, 1e-3)
		first := frame_at(m.at, r.motion.fps, n)
		for i in first ..< n {
			t := (f32(i) + .5) / r.motion.fps
			if t > m.at + m.stay + ease {
				break
			}
			back := 1 - smoother((t - m.at - m.stay) / ease)
			away: XForm
			if side, carried := m.hand.?; carried {
				// As it was in the hand when it was taken.
				in_hand := weapon.compose(weapon.inverse(goals[side][first].is), r.item[first])
				away = weapon.compose(weapon.inverse(r.item[i]), weapon.compose(goals[side][i].is, in_hand))
			} else {
				share := smoother((t - m.at) / ease)
				away = {m.move * share, turn_of(m.turn * share)}
			}
			row[i] = weapon.compose({away.pos * back, weapon.slerp(weapon.QUAT_IDENTITY, away.rot, back)}, row[i])
		}
	}
}
