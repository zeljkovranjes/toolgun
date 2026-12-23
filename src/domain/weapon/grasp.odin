package weapon

import "core:fmt"
import "core:math"
import "core:slice"

// What a grasp backend is asked: everything in weapon space.
Grasp_Request :: struct {
	hand:             ^Hand_Rig,
	weapon:           ^Mesh_Bvh,
	surface:          Grip_Surface,
	style:            Grip_Style,
	// The side of the hand the index finger faces (toward the bore).
	index_toward:     Vec3,
	trigger:          Maybe(Vec3),
	index_off_trigger: bool,
	other_hand:       ^Hand_Shape,
	preferred_wrist:  Maybe(XForm),
	palm_offset:      f32,
	search_steps:     int,
}

Grasp_Quality :: struct {
	touching_fingers: int,
	floating_fingers: int,
	max_penetration:  f32,
	palm_penetration: f32,
	palm_gap:         f32,
	hand_overlap:     f32,
	wrist_deviation:  f32,
}

quality_score :: proc "contextless" (q: Grasp_Quality) -> f32 {
	return f32(q.touching_fingers) * 1.0 - f32(q.floating_fingers) * 0.8 - q.max_penetration * 6 - q.palm_penetration * 8 - max(0, q.palm_gap - 0.15) * 3 - q.hand_overlap * 6 - q.wrist_deviation * 0.01
}

Grasp_Candidate :: struct {
	pose:    Hand_Pose,
	quality: Grasp_Quality,
	source:  string,
	bonus:   f32,
}

candidate_rank :: proc "contextless" (c: Grasp_Candidate) -> f32 {
	return quality_score(c.quality) + c.bonus
}

@(private = "file")
seg_point :: #force_inline proc "contextless" (s: Hand_Segment, t: f32) -> Vec3 {
	return lerp3(s.a, s.b, t)
}

grasp_evaluate :: proc(r: ^Grasp_Request, pose: ^Hand_Pose) -> Grasp_Quality {
	shape := hand_shape_of(r.hand, pose)
	touching, floating := 0, 0
	max_pen: f32
	_, has_trigger := r.trigger.?
	for finger in r.hand.fingers {
		finger_touch := false
		for seg in shape.segments {
			if seg.finger != finger.kind {
				continue
			}
			for k in 1 ..= 4 {
				c, ok := bvh_closest(r.weapon^, seg_point(seg, f32(k) / 4), seg.radius * 3 + 0.5)
				if !ok {
					continue
				}
				gap := c.inside ? -c.distance : c.distance
				if gap < seg.radius + 0.08 {
					finger_touch = true
				}
				max_pen = max(max_pen, seg.radius - gap)
			}
		}
		if finger_touch {
			touching += 1
		} else if !(finger.kind == .Index && has_trigger) {
			floating += 1
		}
	}
	palm_pen: f32
	palm_gap := F32_MAX
	for p in shape.palm_points {
		c, ok := bvh_closest(r.weapon^, p, 4)
		if !ok {
			continue
		}
		gap := c.inside ? -c.distance : c.distance
		palm_pen = max(palm_pen, -gap)
		palm_gap = min(palm_gap, max(0, gap))
	}
	if palm_gap == F32_MAX {
		palm_gap = 4
	}
	overlap: f32
	if r.other_hand != nil {
		for seg in shape.segments {
			overlap = max(overlap, overlaps_other(seg, r.other_hand))
		}
	}
	deviation: f32
	if pref, ok := r.preferred_wrist.?; ok {
		deviation = deg(q_angle_between(pref.rot, pose.wrist.rot))
	}
	return {touching, floating, max(0, max_pen - 0.06), palm_pen, palm_gap, overlap, deviation}
}

// Final clean-up: opens joints that sink in, eases the palm onto the surface,
// keeps joints in their limits (ContactRefiner.Refine).
contact_refine :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, iterations := 3) {
	for _ in 0 ..< iterations {
		changed := false
		for &finger in r.hand.fingers {
			flex := flex_of(pose, finger.kind)
			for j in 0 ..< len(flex) {
				min_flex: f32 = finger.kind == .Thumb && j == 0 ? -0.8 : -0.15
				clamped := clamp(flex[j], min_flex, finger.max_flex[j])
				if clamped != flex[j] {
					flex[j] = clamped
					changed = true
				}
			}
			for _ in 0 ..< 30 {
				_, penetrating, joint := finger_contact(r, pose, &finger, 0)
				if !penetrating || joint < 0 {
					break
				}
				flex[joint] = max(-0.15, flex[joint] - 0.03)
				changed = true
			}
		}
		shape := hand_shape_of(r.hand, pose)
		gap := F32_MAX
		for p in shape.palm_points {
			if c, ok := bvh_closest(r.weapon^, p, 3); ok && !c.inside {
				gap = min(gap, c.distance)
			}
		}
		if gap > 0.25 && gap < 3 && r.style != .Overlay {
			move := -r.surface.normal * (gap - 0.1) * 0.6
			pose.wrist.pos += move
			if palm_penetrates(r, pose) {
				pose.wrist.pos -= move
			} else {
				changed = true
			}
		}
		if !changed {
			break
		}
	}
}

@(private = "file")
palm_penetrates :: proc(r: ^Grasp_Request, pose: ^Hand_Pose) -> bool {
	shape := hand_shape_of(r.hand, pose)
	for p in shape.palm_points {
		if c, ok := bvh_closest(r.weapon^, p, 1); ok && c.inside && c.distance > 0.02 {
			return true
		}
	}
	return false
}

@(private = "file")
STEP :: f32(3 * math.PI / 180)
@(private = "file")
CONTACT_TOLERANCE :: f32(0.05)

// The (2 steps + 1)^2 neighbourhood of rolls and slides, best first.
procedural_generate :: proc(r: ^Grasp_Request, allocator := context.allocator) -> []Grasp_Candidate {
	steps := max(0, r.search_steps)
	side := 2 * steps + 1
	out := make([]Grasp_Candidate, side * side, allocator)
	for i in 0 ..< len(out) {
		roll := i / side - steps
		slide := i % side - steps
		pose := procedural_solve(r, f32(roll) * rad(8), f32(slide) * 0.3)
		out[i] = {pose, grasp_evaluate(r, &pose), fmt.aprintf("Procedural roll %d° slide %s", roll * 8, num1(f32(slide) * 0.3), allocator = allocator), 0}
	}
	slice.stable_sort_by(out, proc(a, b: Grasp_Candidate) -> bool {return quality_score(a.quality) > quality_score(b.quality)})
	return out
}

// Places the palm and closes the fingers for one wrist placement.
procedural_solve :: proc(r: ^Grasp_Request, roll: f32 = 0, slide: f32 = 0) -> Hand_Pose {
	pose := hand_pose_open(r.hand, place_wrist(r, roll, slide))
	push_palm_out(r, &pose)
	close_hand(r, &pose)
	return pose
}

// Closes an open hand's fingers on the weapon from where its wrist is.
@(private)
close_hand :: proc(r: ^Grasp_Request, pose: ^Hand_Pose) {
	rig := r.hand
	trigger, has_trigger := r.trigger.?
	@(static) ratios := [3]f32{1.0, 1.15, 0.85}
	for &finger in rig.fingers {
		if finger.kind == .Index && has_trigger && !r.index_off_trigger {
			place_on_trigger(r, pose, &finger, trigger)
			continue
		}
		if finger.kind == .Thumb {
			pose_thumb(r, pose, &finger)
			continue
		}
		max_scale: f32 = finger.kind == .Index && has_trigger && r.index_off_trigger ? 0.25 : 1
		close_finger(r, pose, &finger, ratios[:], max_scale)
	}
	if surface_radius(r.surface) > 0.9 {
		for finger in rig.fingers {
			if finger.kind == .Ring || finger.kind == .Pinky {
				pose.spread[finger.kind] = -0.06
			}
		}
	}
	contact_refine(r, pose)
}

place_wrist :: proc(r: ^Grasp_Request, roll, slide: f32) -> XForm {
	rig := r.hand
	s := r.surface
	palm_world := -s.normal
	axis := s.axis
	knuckles := dot(axis, r.index_toward) > 0 ? -axis : axis
	knuckles = normalize(knuckles - palm_world * dot(knuckles, palm_world))
	if abs(roll) > 1e-5 {
		knuckles = rotate(axis_angle_raw(palm_world, roll), knuckles)
	}
	local_frame := from_axes(rig.palm_normal, rig.knuckle_line)
	world_frame := from_axes(palm_world, knuckles)
	rot := q_normalize(q_mul(world_frame, conj(local_frame)))
	along: f32
	switch r.style {
	case .Wrap, .Handle: along = 0.62
	case .Pump: along = 0.45
	case .Cradle: along = 0.3
	case .Overlay: along = 0.35
	}
	palm_point := lerp3(rig.palm_center, rig.knuckle_center, along) + rig.palm_normal * (palm_thickness(rig) * 0.5)
	contact := s.contact + axis * slide + s.normal * (0.03 + r.palm_offset)
	return {contact - rotate(rot, palm_point), rot}
}

// How far the closed fist's channel (the palm's grip point, pushed in by
// the grip's half depth) sits from the grip's axis through its cross
// section, in: 0 when the handle runs through the middle of the fist.
grip_axis_offset :: proc(rig: ^Hand_Rig, wrist: XForm, s: Grip_Surface) -> f32 {
	palm := lerp3(rig.palm_center, rig.knuckle_center, 0.62) + rig.palm_normal * (palm_thickness(rig) * 0.5 + s.depth * 0.5)
	d := transform_point(wrist, palm) - s.center
	return length(d - s.axis * dot(d, s.axis))
}

// Where the closed fist's hole is: the centre of the circle through the
// middle and ring fingers' joints (knuckle, middle, end), which a handle the
// fingers close round runs through. False when those fingers lie straight.
fist_center :: proc(rig: ^Hand_Rig, pose: ^Hand_Pose) -> (center: Vec3, ok: bool) {
	sum: Vec3
	n := 0
	for &f in rig.fingers {
		if (f.kind != .Middle && f.kind != .Ring) || len(f.joints) < 3 {
			continue
		}
		seg := finger_segments(rig, pose, &f)
		ab := seg[1].a - seg[0].a
		ac := seg[2].a - seg[0].a
		normal := cross(ab, ac)
		nn := dot(normal, normal)
		if nn < 1e-6 {
			continue
		}
		sum += seg[0].a + (cross(normal, ab) * dot(ac, ac) + cross(ac, normal) * dot(ab, ab)) / (2 * nn)
		n += 1
	}
	if n == 0 {
		return {}, false
	}
	return sum / f32(n), true
}

// How far the fist's hole (fist_center) sits from the grip's axis, in; the
// palm's grip point (grip_axis_offset) when the fingers lie straight.
fist_axis_offset :: proc(rig: ^Hand_Rig, pose: ^Hand_Pose, s: Grip_Surface) -> f32 {
	c, ok := fist_center(rig, pose)
	if !ok {
		return grip_axis_offset(rig, pose.wrist, s)
	}
	d := c - s.center
	return length(d - s.axis * dot(d, s.axis))
}

// A handle held in the fist runs through its hole: the hand moved across the
// handle until it does. The palm-point placement left the Citizen's closed
// fingers 0.5 to 0.9 in to one side, the handle at the fingertips in s&box.
// Not for pistol grips: wider than round, moved so they sank 2 in into the
// palm. A fist far off (over 3 in) is not closed round this handle and stays.
fist_onto_axis :: proc(rig: ^Hand_Rig, pose: ^Hand_Pose, s: Grip_Surface) {
	for _ in 0 ..< 2 {
		c, ok := fist_center(rig, pose)
		if !ok {
			return
		}
		d := c - s.center
		off := d - s.axis * dot(d, s.axis)
		if length(off) > 3 {
			return
		}
		pose.wrist.pos -= off
	}
}

@(private = "file")
push_palm_out :: proc(r: ^Grasp_Request, pose: ^Hand_Pose) {
	for _ in 0 ..< 6 {
		shape := hand_shape_of(r.hand, pose)
		worst: f32
		push: Vec3
		for p in shape.palm_points {
			c, ok := bvh_closest(r.weapon^, p, 3)
			if !ok {
				continue
			}
			depth := c.inside ? c.distance : -c.distance
			if depth > worst {
				worst = depth
				push = c.normal
			}
		}
		if worst <= 0.01 {
			return
		}
		dir := dot(push, r.surface.normal) > 0.2 ? push : r.surface.normal
		pose.wrist.pos += dir * (worst + 0.02)
	}
}

// Closes a finger: joints together until the first contact, then the distal
// joints one by one so the finger wraps.
close_finger :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, finger: ^Finger_Rig, ratios: []f32, max_scale: f32 = 1) {
	flex := flex_of(pose, finger.kind)
	n := len(finger.joints)
	limits: [3]f32
	for j in 0 ..< n {
		limits[j] = finger.max_flex[j] * max_scale
	}
	first_contact := -1
	for iter := 0; iter < 80 && first_contact < 0; iter += 1 {
		moved := false
		before: [3]f32
		copy(before[:n], flex)
		for j in 0 ..< n {
			next := min(limits[j], flex[j] + STEP * ratios[min(j, len(ratios) - 1)])
			if next > flex[j] {
				moved = true
			}
			flex[j] = next
		}
		if !moved {
			break
		}
		touching, penetrating, joint := finger_contact(r, pose, finger, 0)
		if penetrating {
			copy(flex, before[:n])
			first_contact = max(0, joint)
		} else if touching {
			first_contact = max(0, joint)
		}
	}
	if first_contact < 0 {
		return
	}
	for j in first_contact + 1 ..< n {
		for _ in 0 ..< 60 {
			if flex[j] >= limits[j] {
				break
			}
			prev := flex[j]
			flex[j] = min(limits[j], flex[j] + STEP)
			touching, penetrating, _ := finger_contact(r, pose, finger, j)
			if penetrating {
				flex[j] = prev
				break
			}
			if touching {
				break
			}
		}
	}
}

finger_contact :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, finger: ^Finger_Rig, from: int) -> (touching, penetrating: bool, joint: int) {
	segs := finger_segments(r.hand, pose, finger)
	joint = -1
	for i in 0 ..< len(finger.joints) {
		seg := segs[i]
		if seg.joint < from {
			continue
		}
		for k in 1 ..= 4 {
			p := seg_point(seg, f32(k) / 4)
			c, ok := bvh_closest(r.weapon^, p, seg.radius * 3 + 0.2)
			if !ok {
				continue
			}
			gap := c.inside ? -c.distance : c.distance
			if gap < seg.radius - 0.06 {
				return true, true, seg.joint
			}
			if gap < seg.radius + CONTACT_TOLERANCE && !touching {
				touching = true
				joint = seg.joint
			}
		}
		if r.other_hand != nil && overlaps_other(seg, r.other_hand) > 0.05 {
			return true, true, seg.joint
		}
	}
	return
}

// One finger's segments (cheaper than the whole hand).
finger_segments :: proc(rig: ^Hand_Rig, pose: ^Hand_Pose, finger: ^Finger_Rig) -> [3]Hand_Segment {
	s := rig.skeleton
	chain: [8]int
	n := 0
	for b := s.bones[finger.joints[0]].parent; b >= 0 && b != rig.hand && n < len(chain); b = s.bones[b].parent {
		chain[n] = b
		n += 1
	}
	world := pose.wrist
	for i := n - 1; i >= 0; i -= 1 {
		world = compose(world, s.bones[chain[i]].rest)
	}
	out: [3]Hand_Segment
	for j in 0 ..< len(finger.joints) {
		local := s.bones[finger.joints[j]].rest
		local.rot = pose_local_rotation(pose, rig, finger, j)
		world = compose(world, local)
		out[j] = {finger.kind, j, world.pos, transform_point(world, finger.along[j] * finger.lengths[j]), segment_radius(finger, j)}
	}
	return out
}

overlaps_other :: proc(seg: Hand_Segment, other: ^Hand_Shape) -> f32 {
	worst: f32
	for o in other.segments {
		d := segment_distance(seg.a, seg.b, o.a, o.b)
		worst = max(worst, seg.radius + o.radius - d)
	}
	return worst
}

segment_distance :: proc "contextless" (p1, q1, p2, q2: Vec3) -> f32 {
	d1 := q1 - p1
	d2 := q2 - p2
	rr := p1 - p2
	a := dot(d1, d1)
	e := dot(d2, d2)
	f := dot(d2, rr)
	s, t: f32
	if a <= 1e-9 && e <= 1e-9 {
		return distance(p1, p2)
	}
	if a <= 1e-9 {
		s = 0
		t = clamp(f / e, 0, 1)
	} else {
		c := dot(d1, rr)
		if e <= 1e-9 {
			t = 0
			s = clamp(-c / a, 0, 1)
		} else {
			b := dot(d1, d2)
			denom := a * e - b * b
			s = denom > 1e-9 ? clamp((b * f - c * e) / denom, 0, 1) : 0
			t = (b * s + f) / e
			if t < 0 {
				t = 0
				s = clamp(-c / a, 0, 1)
			} else if t > 1 {
				t = 1
				s = clamp((b - c) / a, 0, 1)
			}
		}
	}
	return distance(p1 + d1 * s, p2 + d2 * t)
}

@(private = "file")
pose_thumb :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, thumb: ^Finger_Rig) {
	opposition: f32
	ratios: [3]f32
	scale: f32
	#partial switch r.style {
	case .Wrap, .Handle, .Pump:
		opposition, ratios, scale = 0.55, {0.7, 1, 1}, 1
	case .Cradle:
		opposition, ratios, scale = 0.25, {0.5, 0.8, 0.8}, 0.7
	case:
		opposition, ratios, scale = 0.15, {0.3, 0.5, 0.5}, 0.5
	}
	flex := flex_of(pose, thumb.kind)
	slice.zero(flex)
	placed := false
	best_depth := F32_MAX
	best_o, best_s, best_e := opposition, f32(0), f32(0)
	extends := [4]f32{0, -0.25, -0.5, -0.75}
	spreads := [4]f32{0, 0.2, 0.4, -0.2}
	outer: for extend in extends {
		for spread in spreads {
			for o := opposition; o >= -0.45; o -= 0.1 {
				pose.thumb_opposition = o
				pose.spread[thumb.kind] = spread
				flex[0] = extend
				depth := thumb_depth(r, pose, thumb)
				cost := depth + (opposition - o) * 0.02 + abs(spread) * 0.03 - extend * 0.05
				if cost < best_depth {
					best_depth = cost
					best_o, best_s, best_e = o, spread, extend
				}
				if depth <= 0 {
					placed = true
					break outer
				}
			}
		}
	}
	pose.thumb_opposition = best_o
	pose.spread[thumb.kind] = best_s
	flex[0] = best_e
	floor := best_e
	close_finger(r, pose, thumb, ratios[:], scale)
	flex[0] = max(flex[0], floor)
}

@(private = "file")
thumb_depth :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, thumb: ^Finger_Rig) -> f32 {
	worst: f32
	segs := finger_segments(r.hand, pose, thumb)
	for i in 0 ..< len(thumb.joints) {
		seg := segs[i]
		for k in 1 ..= 4 {
			if c, ok := bvh_closest(r.weapon^, seg_point(seg, f32(k) / 4), seg.radius + 0.5); ok {
				gap := c.inside ? -c.distance : c.distance
				worst = max(worst, seg.radius - 0.06 - gap)
			}
		}
	}
	return worst
}

@(private = "file")
place_on_trigger :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, index: ^Finger_Rig, trigger: Vec3) {
	flex := flex_of(pose, index.kind)
	n := len(flex)
	best: [3]f32
	copy(best[:n], flex)
	best_error := F32_MAX
	hi_b := index.max_flex[min(1, len(index.max_flex) - 1)]
	for a: f32 = 0; a <= index.max_flex[0]; a += 0.12 {
		for b: f32 = 0; b <= hi_b; b += 0.12 {
			flex[0] = a
			if n > 1 {flex[1] = b}
			if n > 2 {flex[2] = b * 0.7}
			err := trigger_error(r, pose, index, trigger)
			if err < best_error {
				best_error = err
				copy(best[:n], flex)
			}
		}
	}
	copy(flex, best[:n])
	deltas := [2]f32{0.03, -0.03}
	for _ in 0 ..< 40 {
		improved := false
		for j in 0 ..< n {
			for d in deltas {
				old := flex[j]
				flex[j] = clamp(old + d, 0, index.max_flex[j])
				err := trigger_error(r, pose, index, trigger)
				if err + 1e-4 < best_error {
					best_error = err
					improved = true
				} else {
					flex[j] = old
				}
			}
		}
		if !improved {
			break
		}
	}
}

@(private = "file")
trigger_error :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, index: ^Finger_Rig, trigger: Vec3) -> f32 {
	segs := finger_segments(r.hand, pose, index)
	n := len(index.joints)
	pad := seg_point(segs[n - 1], 0.6)
	err := distance(pad, trigger)
	for i in 0 ..< n {
		seg := segs[i]
		for k in 1 ..= 3 {
			if c, ok := bvh_closest(r.weapon^, seg_point(seg, f32(k) / 3), seg.radius + 0.3); ok {
				gap := c.inside ? -c.distance : c.distance
				if gap < seg.radius * 0.5 {
					err += (seg.radius * 0.5 - gap) * 4
				}
			}
		}
	}
	return err
}
