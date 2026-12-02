package domain

import "core:math"
import "core:math/linalg"

// Step 3, the sphere-proxy solver (Guo 2025), with MeshRet's sensors (Ye 2024).
//
// Both rigs carry the same layout of spheres (8 on the trunk, the limbs
// sharing the rest of 40) and of ray-cast sensors (a 4x4 grid on each of the
// trunk's and limbs' carriers, kept where the ray hits that part's mesh),
// fitted to each one's skin. Each frame, every pair of spheres on different
// parts that is near on the source asks the target for the same
// surface-to-surface gap (scaled by the heights); pairs already penetrating on
// the source are skipped. Near sensor pairs ask for the same directional
// offset: along the source's offset (in the body's frame) the target's has its
// length, so neither side crosses to the other, while across it proportions
// decide; a fixed set of far pairs asks only for the same direction. The target's limb joints move to meet them, bone
// lengths kept by projection, and the chain bones turn to their new joints;
// legs stay as step 2 left them. Corrections are smoothed over time and
// applied whole: what penetration they leave is step 5's to fix. A limb in
// one of the source's own contacts (contact_part_weights) is left to step 5,
// which keeps the contact.

Proxy_Options :: struct {
	spheres:       bool,
	// MeshRet's sensors in addition to the spheres.
	sensors:       bool,
	// Pairs nearer than this (a fraction of the source's height, surface to
	// surface for spheres, point to point for sensors) are kept.
	near:          f32,
	// Pairs nearer than this on the source (a fraction of its height) are
	// contacts, pulled to the source's gap; others are only kept apart.
	contact:       f32,
	sphere_weight: f32,
	sensor_weight: f32,
	// The far pairs' direction weight, how many each sensor gets, and the
	// degrees a far pair may turn from the source's way before it pulls.
	far_weight:    f32,
	far_angle:     f32,
	far_pairs:     int,
	// A limb's spheres and sensors this far along it (0..1) are never paired
	// with the trunk: they sit where it joins.
	adjacent:      f32,
	// Projection iterations per frame, and rounds over the clip (each starts
	// from the last's result).
	// How far along a limb (0..1 from where it joins the body) one sphere
	// of a pair must be for the pair to count.
	distal:        f32,
	iterations:    int,
	rounds:        int,
	// Frames of the Gaussian smoothing the corrections get (0 for none).
	smooth:        int,
	// How freely each limb's second joint (the shoulder, the hip's child) moves.
	root_mobility: f32,
	// Each leg stays as step 2 left it, knee and foot: turning a knee for
	// a sensor or a term, frame by frame, makes it pop.
	pin_legs:      bool,
}

DEFAULT_PROXIES :: Proxy_Options {
	spheres       = true,
	sensors       = true,
	near          = 0.08,
	contact       = 0.02,
	sphere_weight = 1,
	sensor_weight = 0.5,
	far_weight    = 0.05,
	far_angle     = 60,
	far_pairs     = 2,
	adjacent      = 0.25,
	distal        = 0.6,
	iterations    = 8,
	rounds        = 1,
	smooth        = 6,
	root_mobility = 0.3,
	pin_legs      = true,
}

// Gaps in metres (skeleton units when the target does not say).
Proxy_Report :: struct {
	spheres:          int,
	// Sensor slots that hit on both rigs.
	sensors:          int,
	// Sphere pairs near on the source, per frame on average.
	near_pairs:       f32,
	// Mean difference of a near sphere pair's gap from the source's (scaled),
	// before and after.
	gap_error_before: f32,
	gap_error_after:  f32,
	// The largest joint correction.
	max_correction:   f32,
}

@(private = "file")
Pair_Constraint :: struct {
	a, b:      Solver_Point,
	// Spheres: the centre distance wanted. Sensors: the offset b - a wanted
	// (or its direction, for a far pair).
	distance:  f32,
	vector:    [3]f32,
	weight:    f32,
	// Spheres: only push apart (a target pair that penetrates, the source's not near).
	apart:     bool,
	direction: bool,
	sphere:    bool,
}

// Step 3 on clip (local poses on the target, frames matching source_clip).
retarget_proxies :: proc(setup: ^Contact_Setup, source_clip: Clip, clip: ^Clip, options: Proxy_Options) -> (report: Proxy_Report) {
	target, source := &setup.target, &setup.source
	s := &setup.solver
	joints := len(s.positions)
	report.spheres = len(target.spheres)
	sensors := make([]bool, len(target.sensors), context.temp_allocator)
	source_sensor := make([]int, len(target.sensors), context.temp_allocator)
	for chain, p in target.parts {
		q := setup.pairs[p]
		for i in 0 ..< chain.sensor_count {
			t := chain.first_sensor + i
			source_sensor[t] = -1
			if q < 0 || i >= source.parts[q].sensor_count {
				continue
			}
			o := source.parts[q].first_sensor + i
			if target.sensors[t].hit && source.sensors[o].hit {
				sensors[t] = true
				source_sensor[t] = o
				report.sensors += 1
			}
		}
	}
	if joints == 0 || clip.frames == 0 || (!options.spheres && !(options.sensors && report.sensors > 0)) {
		return
	}
	far := far_pairs(target^, sensors, options.far_pairs)
	unit := target.skeleton.unit_meters > 0 ? target.skeleton.unit_meters : 1
	deltas := make([][3]f32, clip.frames * joints, context.temp_allocator)
	scratch := make([][3]f32, clip.frames, context.temp_allocator)
	constraints := make([dynamic]Pair_Constraint, 0, 1024, context.temp_allocator)
	sensor_scratch := Sensor_Scratch {
		valid   = sensors,
		source  = source_sensor,
		far     = far,
		inside  = make([]u8, len(source.sensors) * len(source.parts), context.temp_allocator),
		at_s    = make([][3]f32, len(source.sensors), context.temp_allocator),
		at_t    = make([][3]f32, len(target.sensors), context.temp_allocator),
		order   = make([dynamic]int, 0, len(target.sensors), context.temp_allocator),
		heights = make([]f32, len(target.sensors), context.temp_allocator),
	}
	sp, tp := &setup.source_pose, &setup.target_pose
	error_sum, error_count: f32
	far_cos := math.cos(options.far_angle * math.RAD_PER_DEG)
	pair_count: int
	held := make([]f32, len(target.parts), context.temp_allocator)

	for round in 0 ..< max(options.rounds, 1) {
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
			source_axes, target_axes := body_axes(source^, sp.world), body_axes(target^, tp.world)
			clear(&constraints)
			near := options.near * source.height
			contact := options.contact * source.height
			if options.spheres {
				pairs, sum, count := sphere_constraints(setup, options, near, &constraints)
				if round == 0 {
					pair_count += pairs
					error_sum += sum
					error_count += count
				}
			}
			if options.sensors && report.sensors > 0 {
				sensor_constraints(setup, options, &sensor_scratch, source_axes, target_axes, near, contact, far_cos, &constraints)
			}
			// A limb in a source contact is step 5's to keep in it.
			contact_part_weights(target^, setup.contacts, f, held)
			for &c in constraints {
				c.weight *= min(contact_release(s^, held, c.a), contact_release(s^, held, c.b))
			}
			for _ in 0 ..< (len(constraints) > 0 ? options.iterations : 0) {
				for c in constraints {
					pa, pb := solver_position(s^, c.a), solver_position(s^, c.b)
					d := pb - pa
					wanted: [3]f32
					switch {
					case c.sphere:
						l := linalg.length(d)
						if l < 1e-9 || (c.apart && l >= c.distance) {
							continue
						}
						wanted = d * (c.distance / l)
					case c.direction:
						// Only a pair turned far from the source's way (an arm
						// on the wrong side of the body) is turned back.
						u := unit_or(c.vector, d)
						l := linalg.length(d)
						if l < 1e-9 || linalg.dot(d, u) >= far_cos * l {
							continue
						}
						wanted = u * l
					case:
						// Along the source's offset, the same signed length;
						// across it, free (proportions decide).
						u := unit_or(c.vector, d)
						along := linalg.dot(d, u)
						if c.apart && along >= linalg.length(c.vector) {
							continue
						}
						wanted = d + u * (linalg.length(c.vector) - along)
					}
					solver_push_pair(s, c.a, c.b, wanted - d, c.weight)
				}
				solver_lengths(s)
			}
			for j in 0 ..< joints {
				deltas[f * joints + j] = s.positions[j] - s.start[j]
			}
		}
		smooth_corrections(deltas, clip.frames, joints, options.smooth, scratch, plays_round(setup.target.skeleton, clip^))
		report.max_correction = max(report.max_correction, solver_apply(setup, clip, deltas, options.root_mobility) * unit)
	}
	report.near_pairs = f32(pair_count) / f32(clip.frames)
	report.gap_error_before = error_count > 0 ? error_sum / error_count * unit : 0
	// The gaps once more, on the result.
	if options.spheres {
		error_sum, error_count = 0, 0
		constraints_after := make([dynamic]Pair_Constraint, 0, 1024, context.temp_allocator)
		for f in 0 ..< clip.frames {
			body_pose_frame(source^, source_clip, min(f, source_clip.frames - 1), sp)
			body_pose_frame(target^, clip^, f, tp)
			joint_solver_load(s, target^, tp.world, options.root_mobility)
			clear(&constraints_after)
			_, sum, count := sphere_constraints(setup, options, options.near * source.height, &constraints_after)
			error_sum += sum
			error_count += count
		}
		report.gap_error_after = error_count > 0 ? error_sum / error_count * unit : 0
	}
	return
}

// Whether two body points sit where a limb joins the trunk.
@(private = "file")
adjacent :: #force_inline proc(a, b: Body_Point, limit: f32) -> bool {
	return (a.part == 0 && b.along < limit) || (b.part == 0 && a.along < limit)
}

// The sphere pairs of a frame (setup's poses loaded) as constraints, with how
// many are near on the source and their summed gap error (target units).
@(private = "file")
sphere_constraints :: proc(setup: ^Contact_Setup, options: Proxy_Options, near: f32, out: ^[dynamic]Pair_Constraint) -> (pairs: int, error_sum, error_count: f32) {
	target, source := &setup.target, &setup.source
	s := &setup.solver
	sw, tw := setup.source_pose.world, setup.target_pose.world
	contact := options.contact * source.height
	for ti in 0 ..< len(target.spheres) {
		a := target.spheres[ti]
		si := source_sphere(setup, ti)
		if si < 0 {
			continue
		}
		for tj in ti + 1 ..< len(target.spheres) {
			b := target.spheres[tj]
			// Only pairs with a hand or forearm (or a foot or shin) in them:
			// an upper arm brushing the chest pulled to its gap swings the
			// whole arm, a frame at a time.
			if a.part == b.part || adjacent(a, b, options.adjacent) || max(a.part > 0 ? a.along : 0, b.part > 0 ? b.along : 0) < options.distal {
				continue
			}
			sj := source_sphere(setup, tj)
			if sj < 0 {
				continue
			}
			sa, sb := source.spheres[si], source.spheres[sj]
			gap := linalg.length(body_point(sw, sb) - body_point(sw, sa)) - sa.radius * sw[sa.bone].scale.x - sb.radius * sw[sb.bone].scale.x
			if gap < 0 {
				continue
			}
			radii := a.radius * tw[a.bone].scale.x + b.radius * tw[b.bone].scale.x
			current := linalg.length(body_point(tw, b) - body_point(tw, a))
			if gap < near {
				wanted := radii + gap * setup.scale
				pairs += 1
				error_sum += abs(current - wanted)
				error_count += 1
				w := 1 - gap / near
				if gap >= contact && current >= wanted {
					continue
				}
				append(out, Pair_Constraint {
					a = solver_point(s^, target^, tw, a.bone, a.local),
					b = solver_point(s^, target^, tw, b.bone, b.local),
					distance = wanted,
					weight = options.sphere_weight * w * w,
					sphere = true,
					// Only a contact pulls together; a pair merely near is
					// kept from coming nearer than the source's.
					apart = gap >= contact,
				})
			}
		}
	}
	return
}

// The source sphere in a target sphere's place, or -1.
@(private = "file")
source_sphere :: proc(setup: ^Contact_Setup, t: int) -> int {
	part := setup.target.spheres[t].part
	q := setup.pairs[part]
	if q < 0 {
		return -1
	}
	k := t - setup.target.parts[part].first_sphere
	if k >= setup.source.parts[q].sphere_count {
		return -1
	}
	return setup.source.parts[q].first_sphere + k
}

// Each valid sensor's far partners on other parts, picked by a fixed stride.
@(private = "file")
far_pairs :: proc(body: Contact_Body, valid: []bool, per_sensor: int) -> [][2]int {
	pairs := make([dynamic][2]int, context.temp_allocator)
	n := len(body.sensors)
	if n == 0 || per_sensor <= 0 {
		return nil
	}
	for i in 0 ..< n {
		if !valid[i] {
			continue
		}
		found := 0
		for step in 1 ..< n {
			j := (i + step * 97) % n
			if j == i || !valid[j] || body.sensors[j].part == body.sensors[i].part {
				continue
			}
			append(&pairs, [2]int{i, j})
			found += 1
			if found >= per_sensor {
				break
			}
		}
	}
	return pairs[:]
}

@(private = "file")
Sensor_Scratch :: struct {
	valid:   []bool,
	source:  []int,
	far:     [][2]int,
	// Per source sensor and part: 0 not known yet this frame, 1 outside, 2 inside.
	inside:  []u8,
	at_s:    [][3]f32,
	at_t:    [][3]f32,
	order:   [dynamic]int,
	heights: []f32,
}

// The sensor pairs of a frame (setup's poses loaded) as constraints: pairs
// near on the source, found by sweeping the sensors along the source's up
// axis, and the far pairs, each only when it asks for something now.
@(private = "file")
sensor_constraints :: proc(setup: ^Contact_Setup, options: Proxy_Options, x: ^Sensor_Scratch, source_axes, target_axes: Body_Axes, near, contact, far_cos: f32, out: ^[dynamic]Pair_Constraint) {
	target, source := &setup.target, &setup.source
	s := &setup.solver
	sw, tw := setup.source_pose.world, setup.target_pose.world
	parts := len(source.parts)
	for &v in x.inside {
		v = 0
	}
	if len(x.order) == 0 {
		for ok, i in x.valid {
			if ok {
				append(&x.order, i)
			}
		}
	}
	for i in x.order {
		x.at_s[x.source[i]] = body_point(sw, source.sensors[x.source[i]].point)
		x.at_t[i] = body_point(tw, target.sensors[i].point)
		x.heights[i] = linalg.dot(x.at_s[x.source[i]], source.up)
	}
	// By height; the last frame's order is nearly right, so insertion sort.
	for k in 1 ..< len(x.order) {
		i := x.order[k]
		m := k
		for m > 0 && x.heights[x.order[m - 1]] > x.heights[i] {
			x.order[m] = x.order[m - 1]
			m -= 1
		}
		x.order[m] = i
	}
	inside :: proc(source: ^Contact_Body, pose: ^Body_Pose, x: ^Sensor_Scratch, o, part, parts: int) -> bool {
		state := &x.inside[o * parts + part]
		if state^ == 0 {
			d, _ := part_distance(source^, pose^, part, x.at_s[o], 0)
			state^ = d < 0 ? 2 : 1
		}
		return state^ == 2
	}
	for k in 0 ..< len(x.order) {
		i := x.order[k]
		a := target.sensors[i]
		si := x.source[i]
		for m in k + 1 ..< len(x.order) {
			j := x.order[m]
			if x.heights[j] - x.heights[i] >= near {
				break
			}
			b := target.sensors[j]
			if a.part == b.part || adjacent(a.point, b.point, options.adjacent) {
				continue
			}
			sj := x.source[j]
			offset := x.at_s[sj] - x.at_s[si]
			d := linalg.length(offset)
			if d >= near {
				continue
			}
			apart := d >= contact
			wanted := carry_vector(setup.scale, source_axes, target_axes, offset)
			if apart {
				// Kept apart and already far enough: nothing to ask.
				current := x.at_t[j] - x.at_t[i]
				if linalg.dot(current, unit_or(wanted, current)) >= linalg.length(wanted) {
					continue
				}
			}
			if inside(source, &setup.source_pose, x, si, source.sensors[sj].part, parts) || inside(source, &setup.source_pose, x, sj, source.sensors[si].part, parts) {
				continue
			}
			w := 1 - d / near
			append(out, Pair_Constraint {
				a = solver_point(s^, target^, tw, a.bone, a.local),
				b = solver_point(s^, target^, tw, b.bone, b.local),
				vector = wanted,
				weight = options.sensor_weight * w * w,
				apart = apart,
			})
		}
	}
	for pair in x.far {
		i, j := pair[0], pair[1]
		offset := x.at_s[x.source[j]] - x.at_s[x.source[i]]
		wanted := carry_vector(setup.scale, source_axes, target_axes, offset)
		current := x.at_t[j] - x.at_t[i]
		if linalg.dot(current, unit_or(wanted, current)) >= far_cos * linalg.length(current) {
			continue
		}
		a, b := target.sensors[i], target.sensors[j]
		append(out, Pair_Constraint {
			a = solver_point(s^, target^, tw, a.bone, a.local),
			b = solver_point(s^, target^, tw, b.bone, b.local),
			vector = wanted,
			weight = options.far_weight,
			direction = true,
		})
	}
}
