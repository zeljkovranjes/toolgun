package domain

import "core:math/linalg"

import "../formats/model"

// No hand passes through the other character: each character's hands and
// forearms tested against the other's torso and head on every frame, past
// what the source itself had there (a hand resting on a back already sits a
// little inside its capsule). The separation pass pushes such a hand out to
// the surface with the arm's IK; the check counts what is left.

Duo_Check_Options :: struct {
	// Depth (a fraction of the height) a hand may go into the other's body
	// past the source's before it counts.
	tolerance:  f32,
	// Push hands out before the check, in this many rounds (0 for none).
	rounds:     int,
}

DEFAULT_DUO_CHECK :: Duo_Check_Options {
	tolerance = 0.005,
	rounds    = 2,
}

Duo_Check :: struct {
	frames:      int,
	// Frames where a hand or forearm is inside the other character.
	penetrating: int,
	// The deepest, in A's target units, where and what.
	worst_depth: f32,
	worst_frame: int,
	worst_side:  Duo_Side,
	worst_part:  Duo_Part,
	worst_into:  Duo_Part,
}

@(private = "file")
LIMB_PARTS :: [?]Duo_Part{.Hand_L, .Hand_R, .Forearm_L, .Forearm_R}
@(private = "file")
BODY_PARTS :: [?]Duo_Part{.Torso, .Head}

// One frame's hands inside the other character: for each, the push out of
// the body (in the shared frame) beyond the source's own overlap.
@(private = "file")
Inside :: struct {
	side:  Duo_Side,
	part:  Duo_Part,
	into:  Duo_Part,
	depth: f32,
	push:  [3]f32,
}

@(private = "file")
frame_insides :: proc(scene: ^Duo_Scene, f: int, worlds: [Duo_Side][]Transform, tolerance: f32, out: ^[dynamic]Inside) {
	clear(out)
	caps: [Duo_Side][Duo_Part]Capsule
	for side in Duo_Side {
		duo_target_capsules(scene, side, worlds[side], &caps[side])
	}
	for side in Duo_Side {
		other: Duo_Side = side == .A ? .B : .A
		for part in LIMB_PARTS {
			if !scene.target[side].has[part] || !scene.source[side].has[part] {
				continue
			}
			for into in BODY_PARTS {
				if !scene.target[other].has[into] || !scene.source[other].has[into] {
					continue
				}
				limb, body := caps[side][part], caps[other][into]
				gap, s, t := capsule_gap(limb, body)
				if gap >= 0 {
					continue
				}
				// What the source had there, scaled: a hand already resting
				// inside its capsule may stay as deep.
				ls, bs := scene.source_capsules[side][f][part], scene.source_capsules[other][f][into]
				source_gap, _, _ := capsule_gap(ls, bs)
				depth := min(source_gap * scene.world.scale, 0) - gap
				if depth <= tolerance {
					continue
				}
				p := linalg.lerp(limb.a, limb.b, s)
				q := linalg.lerp(body.a, body.b, t)
				n := linalg.normalize0(p - q)
				if n == {} {
					n = linalg.normalize0(p - (body.a + body.b) / 2)
				}
				append(out, Inside{side, part, into, depth, n * depth})
			}
		}
	}
}

// Pushes every hand inside the other character out to its surface, rounds
// times, with the arm's IK (and the spine and hips past its reach).
duo_separate :: proc(scene: ^Duo_Scene, options: Duo_Check_Options, point: Point_Options, report: ^Point_Report, allocator := context.allocator) {
	frames := scene.frames
	worlds: [Duo_Side][]Transform
	for side in Duo_Side {
		worlds[side] = make([]Transform, len(scene.job.slots[side].job.target.bones), context.temp_allocator)
	}
	found := make([dynamic]Inside, context.temp_allocator)
	tolerance := options.tolerance * scene.target[.A].height
	for _ in 0 ..< options.rounds {
		goals: Duo_Goals
		any := false
		for side in Duo_Side {
			goals.tracks[side] = make([dynamic]Goal_Track, context.temp_allocator)
		}
		for f in 0 ..< frames {
			for side in Duo_Side {
				global_pose(scene.job.slots[side].job.target, scene.clips[side], f, worlds[side])
			}
			frame_insides(scene, f, worlds, tolerance, &found)
			for in_ in found {
				rig := scene.rigs[in_.side]
				arm := (in_.part == .Hand_L || in_.part == .Forearm_L) ? 0 : 1
				bone := rig.hand[arm]
				if bone < 0 {
					continue
				}
				t := separate_track(&goals.tracks[in_.side], bone, arm, frames)
				w := worlds[in_.side][bone]
				move := model.rotate(scene.turn[in_.side], in_.push)
				if t.weight[f] > 0 {
					t.position[f] += move
				} else {
					t.position[f], t.rotation[f], t.weight[f] = w.translation + move, w.rotation, 1
				}
				any = true
			}
		}
		if !any {
			return
		}
		duo_apply_goals(scene, &goals, point, report)
	}
}

@(private = "file")
separate_track :: proc(tracks: ^[dynamic]Goal_Track, bone, arm, frames: int) -> ^Goal_Track {
	for &t in tracks {
		if t.bone == bone {
			return &t
		}
	}
	append(tracks, Goal_Track {
		bone = bone,
		kind = .Hand,
		arm = arm,
		weight = make([]f32, frames, context.temp_allocator),
		position = make([][3]f32, frames, context.temp_allocator),
		rotation = make([]quaternion128, frames, context.temp_allocator),
	})
	return &tracks[len(tracks) - 1]
}

// The check: how many frames have a hand inside the other character, and the
// deepest.
duo_check :: proc(scene: ^Duo_Scene, options: Duo_Check_Options) -> (check: Duo_Check) {
	check.frames = scene.frames
	worlds: [Duo_Side][]Transform
	for side in Duo_Side {
		worlds[side] = make([]Transform, len(scene.job.slots[side].job.target.bones), context.temp_allocator)
	}
	found := make([dynamic]Inside, context.temp_allocator)
	tolerance := options.tolerance * scene.target[.A].height
	for f in 0 ..< scene.frames {
		for side in Duo_Side {
			global_pose(scene.job.slots[side].job.target, scene.clips[side], f, worlds[side])
		}
		frame_insides(scene, f, worlds, tolerance, &found)
		if len(found) > 0 {
			check.penetrating += 1
		}
		for in_ in found {
			if in_.depth > check.worst_depth {
				check.worst_depth, check.worst_frame = in_.depth, f
				check.worst_side, check.worst_part, check.worst_into = in_.side, in_.part, in_.into
			}
		}
	}
	return
}
