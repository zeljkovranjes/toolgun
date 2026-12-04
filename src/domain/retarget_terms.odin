package domain

import "core:math/linalg"

import "../formats/model"

// Step 4, extra contact terms, as corrections on the clip it is given.
//
// ReConForM (Cheynel 2025): key points (each limb's sensors, contact bone and
// tip) near the ground on the source keep their height above it on the target
// (scaled), and do not slide across it more than the source's do; both weigh
// in by the source's height, fully under one threshold and not at all over
// another. R2ET (Zhang 2023): sampled limb vertices inside another part of the
// target are pushed out of it, and sensors that nearly touch another part on
// the source are pulled to the same distance from it on the target. A limb in
// one of the source's own contacts is left to step 5, which keeps it.

Term_Options :: struct {
	ground:         bool,
	// Fractions of the source's height: full weight under the first, none
	// over the second.
	ground_near:    f32,
	ground_far:     f32,
	height_weight:  f32,
	slide_weight:   f32,
	// A source point slower than this (fraction of height per second) is
	// still, and its target point is held across the ground.
	slide_speed:    f32,
	repel:          bool,
	repel_weight:   f32,
	// How far out of the other part a pushed vertex goes (fraction of height).
	repel_margin:   f32,
	attract:        bool,
	attract_weight: f32,
	// Source sensors this near another part (fraction of height) attract.
	attract_near:   f32,
	// Points on a limb straighter than this (its root to the point, over the
	// bones' lengths) are not pulled down.
	max_extension:  f32,
	iterations:     int,
	// The time scale of the fit over time the corrections get (frames at
	// 30 fps, 0 for none).
	smooth:         f32,
	root_mobility:  f32,
	// Each leg stays as step 2 left it, knee and foot.
	pin_legs:       bool,
}

DEFAULT_TERMS :: Term_Options {
	ground         = true,
	ground_near    = 0.05,
	ground_far     = 0.15,
	height_weight  = 1,
	slide_weight   = 0.6,
	slide_speed    = 0.15,
	repel          = true,
	repel_weight   = 1,
	repel_margin   = 0.002,
	attract        = true,
	attract_weight = 0.6,
	attract_near   = 0.05,
	max_extension  = 0.95,
	iterations     = 10,
	smooth         = 6,
	root_mobility  = 0.3,
	pin_legs       = true,
}

Term_Report :: struct {
	key_points:     int,
	// Frames with a vertex pushed out, and with an attracting sensor.
	repel_frames:   int,
	attract_frames: int,
	// Largest joint correction, metres (skeleton units when unknown).
	max_correction: f32,
}

@(private = "file")
Key_Point :: struct {
	target, source: Body_Point,
	// Heights above the ground at rest (rigs' feet differ: an ankle bone or
	// a toe tip stands higher on one than the other).
	clear_t, clear_s: f32,
	// A leg's foot (its heel, contact bone and tip) is step 2's: no height or
	// sliding term, only the ground's push.
	foot:             bool,
}

@(private = "file")
Term :: struct {
	point:  Solver_Point,
	goal:   [3]f32,
	weight: f32,
	// Only along axis (normal), or only across it (plane).
	axis:   [3]f32,
	plane:  bool,
}

// Step 4 on clip (local poses on the target, frames matching source_clip).
retarget_terms :: proc(setup: ^Contact_Setup, source_clip: Clip, clip: ^Clip, options: Term_Options) -> (report: Term_Report) {
	target, source := &setup.target, &setup.source
	s := &setup.solver
	joints := len(s.positions)
	if joints == 0 || clip.frames == 0 {
		return
	}
	keys := key_points(setup)
	report.key_points = len(keys)
	unit := target.skeleton.unit_meters > 0 ? target.skeleton.unit_meters : 1
	deltas := make([][3]f32, clip.frames * joints, context.temp_allocator)
	terms := make([dynamic]Term, 0, 1024, context.temp_allocator)
	previous_source := make([][3]f32, len(keys), context.temp_allocator)
	previous_target := make([][3]f32, len(keys), context.temp_allocator)
	previous_weight := make([]f32, len(keys), context.temp_allocator)
	// Each part's lowest sample above the ground, this frame.
	low := make([]f32, len(target.parts), context.temp_allocator)
	sp, tp := &setup.source_pose, &setup.target_pose
	near_s := options.ground_near * source.height
	far_s := options.ground_far * source.height
	attract_s := options.attract_near * source.height
	margin := options.repel_margin * target.height
	still := options.slide_speed * source.height / max(source_clip.fps, 1)
	held := make([]f32, len(target.parts), context.temp_allocator)
	for f in 0 ..< clip.frames {
		body_pose_frame(source^, source_clip, min(f, source_clip.frames - 1), sp)
		body_pose_frame(target^, clip^, f, tp)
		joint_solver_load(s, target^, tp.world, options.root_mobility)
		if options.pin_legs {
			for chain, p in target.parts {
				if chain.role == .Leg {
					joint_solver_pin(s, p, 1)
				}
			}
		}
		clear(&terms)
		repelled, attracted := false, false
		for &l in low {
			l = max(f32)
		}
		// From the segments' bounds: no higher than the lowest vertex.
		for seg, k in target.segments {
			bottom := linalg.dot(tp.centers[k], target.up) - seg.sample_bound * tp.scales[k] - target.ground
			low[seg.part] = min(low[seg.part], max(bottom, 0))
		}
		for key, i in keys {
			ps := body_point(sp.world, key.source)
			pt := body_point(tp.world, key.target)
			point := solver_point(s^, target^, tp.world, key.target.bone, key.target.local)
			if options.ground && !key.foot {
				h := linalg.dot(ps, source.up) - source.ground
				w := 1 - clamp((h - near_s) / max(far_s - near_s, 1e-9), 0, 1)
				if w > 0 {
					// A point that rests near the ground keeps its height over
					// its own rest clearance; any other, its height.
					wanted := h * setup.scale
					if key.clear_s < far_s && key.clear_t < options.ground_far * target.height {
						wanted = key.clear_t + (h - key.clear_s) * setup.scale
					}
					// It is pulled down only when the source's touches the
					// ground: higher up, proportions decide its height.
					now := linalg.dot(pt, target.up) - target.ground
					wanted = max(wanted, 0)
					// Never lower than lets the limb's lowest vertex stay above
					// the ground, and a limb held nearly straight (the trunk
					// stays) cannot reach lower: pulling it would fold its end.
					wanted = max(wanted, now - low[key.target.part])
					if wanted >= now || (h <= near_s && limb_extension(s^, point) < options.max_extension) {
						append(&terms, Term{point = point, goal = pt + target.up * (wanted - now), weight = options.height_weight * w, axis = target.up})
					}
					// A point still on the source (slower than slide_speed)
					// stays where it was on the target, across the ground.
					if f > 0 && previous_weight[i] > 0 {
						moved := ps - previous_source[i]
						moved -= source.up * linalg.dot(moved, source.up)
						if linalg.length(moved) < still {
							append(&terms, Term{point = point, goal = previous_target[i], weight = options.slide_weight * min(w, previous_weight[i]), axis = target.up, plane = true})
						}
					}
				}
				previous_weight[i] = w
				previous_source[i] = ps
			}
			if options.attract && key.target.part > 0 {
				for q in 0 ..< len(setup.pairs) {
					if q == key.target.part {
						continue
					}
					sq := setup.pairs[q]
					if sq < 0 || sq == key.source.part {
						continue
					}
					d_s, _ := part_distance(source^, sp^, sq, ps, attract_s)
					if d_s < 0 || d_s >= attract_s {
						continue
					}
					d_t, out := part_distance(target^, tp^, q, pt, attract_s * setup.scale * 2)
					if d_t == max(f32) {
						continue
					}
					w := 1 - d_s / attract_s
					append(&terms, Term{point = point, goal = pt + out * (d_s * setup.scale - d_t), weight = options.attract_weight * w, axis = out})
					attracted = true
				}
			}
		}
		if options.repel {
			clear(&setup.hits)
			body_contacts(target^, tp, margin, options.ground ? 0 : -1, true, &setup.hits)
			for h in setup.hits {
				if h.part <= 0 {
					continue
				}
				v := tp.samples[h.sample]
				bone := int(target.sample_bone[h.sample])
				local := model.transform_point(tp.inverse[bone], v)
				// Out of the ground to it, out of a part to the margin.
				push := h.inside == PART_GROUND ? h.depth : h.depth + margin
				append(&terms, Term{point = solver_point(s^, target^, tp.world, bone, local), goal = v + h.out * push, weight = options.repel_weight, axis = h.out})
				repelled = true
			}
		}
		// A limb in a source contact is step 5's to keep in it.
		contact_part_weights(target^, setup.contacts, f, held)
		for &t in terms {
			t.weight *= contact_release(s^, held, t.point)
		}
		if repelled {report.repel_frames += 1}
		if attracted {report.attract_frames += 1}
		for _ in 0 ..< (len(terms) > 0 ? options.iterations : 0) {
			for t in terms {
				p := solver_position(s^, t.point)
				delta := t.goal - p
				along := t.axis * linalg.dot(delta, t.axis)
				delta = t.plane ? delta - along : along
				if t.weight > 0 {
					solver_push(s, t.point, delta, min(t.weight, 1))
				}
			}
			solver_lengths(s)
		}
		for key, i in keys {
			point := solver_point_at(s^, target^, tp.world, key.target)
			previous_target[i] = point
		}
		for j in 0 ..< joints {
			deltas[f * joints + j] = s.positions[j] - s.start[j]
		}
	}
	fit_corrections(deltas, clip.frames, joints, options.smooth * max(clip.fps, 1) / 30, plays_round(setup.target.skeleton, clip^))
	report.max_correction = solver_apply(setup, clip, deltas, options.root_mobility) * unit
	return
}

// Where a body point lands with the solver's current joints.
@(private = "file")
solver_point_at :: proc(s: Joint_Solver, body: Contact_Body, world: []Transform, p: Body_Point) -> [3]f32 {
	// The point's place on its link at the frame's start, moved with the joints.
	start := s
	start.positions = s.start
	at := solver_point(start, body, world, p.bone, p.local)
	return solver_position(s, at)
}

// Each limb's sensors (hit on both rigs), contact bone and tip, paired.
@(private = "file")
key_points :: proc(setup: ^Contact_Setup) -> []Key_Point {
	target, source := setup.target, setup.source
	keys := make([dynamic]Key_Point, context.temp_allocator)
	for chain, p in target.parts {
		q := setup.pairs[p]
		if p == 0 || q < 0 {
			continue
		}
		other := source.parts[q]
		for i in 0 ..< min(chain.sensor_count, other.sensor_count) {
			a, b := target.sensors[chain.first_sensor + i], source.sensors[other.first_sensor + i]
			if a.hit && b.hit {
				append(&keys, Key_Point{target = a.point, source = b.point})
			}
		}
		last, other_last := chain.bones[len(chain.bones) - 1], other.bones[len(other.bones) - 1]
		append(&keys, Key_Point{target = {bone = last, part = p, local = chain.tip, along = 1}, source = {bone = other_last, part = q, local = other.tip, along = 1}})
		if chain.contact >= 0 && other.contact >= 0 {
			append(&keys, Key_Point{target = {bone = chain.contact, part = p}, source = {bone = other.contact, part = q}})
		}
	}
	for &key in keys {
		chain := target.parts[key.target.part]
		if heel := contact_index(chain) - 1; chain.role == .Leg && heel >= 0 {
			for b in chain.bones[heel:] {
				key.foot ||= b == key.target.bone
			}
		}
		key.clear_t = linalg.dot(body_point(target.rest, key.target), target.up) - target.ground
		key.clear_s = linalg.dot(body_point(source.rest, key.source), source.up) - source.ground
	}
	return keys[:]
}

// How straight a limb is from its first joint to a point on it: the
// distance over the bones' lengths between (1 for a straight one, 0 on the trunk).
@(private = "file")
limb_extension :: proc(s: Joint_Solver, p: Solver_Point) -> f32 {
	if p.a < 0 {
		return 0
	}
	first := s.first[s.part[p.a]]
	length: f32
	for j in first ..< p.a {
		length += s.lengths[j]
	}
	length += s.lengths[p.a] * p.t
	if length <= 0 {
		return 0
	}
	return linalg.length(solver_position(s, p) - p.offset - s.positions[first]) / length
}
