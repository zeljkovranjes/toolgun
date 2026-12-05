// Face shapes: facial landmarks (markers) found from the geometry alone: the
// eyes from eyeballs or eye holes, the mouth from its opening or the lips'
// profile, the nose tip, chin and ears from the midline profile and the head's
// sides, all in the head's canonical frame (X the character's left).
package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

Face_Landmark :: enum u8 {
	Eye_Outer_Left,
	Eye_Inner_Left,
	Eye_Inner_Right,
	Eye_Outer_Right,
	Lid_Upper_Left,
	Lid_Lower_Left,
	Lid_Upper_Right,
	Lid_Lower_Right,
	Brow_Mid,
	Nose_Tip,
	Lip_Upper,
	Mouth_Left,
	Mouth_Right,
	Lip_Lower,
	Chin,
	Ear_Left,
	Ear_Right,
}

// Names in marker files and the command line.
FACE_LANDMARK_NAMES := [Face_Landmark]string {
	.Eye_Outer_Left  = "eye_outer_l",
	.Eye_Inner_Left  = "eye_inner_l",
	.Eye_Inner_Right = "eye_inner_r",
	.Eye_Outer_Right = "eye_outer_r",
	.Lid_Upper_Left  = "lid_upper_l",
	.Lid_Lower_Left  = "lid_lower_l",
	.Lid_Upper_Right = "lid_upper_r",
	.Lid_Lower_Right = "lid_lower_r",
	.Brow_Mid        = "brow_mid",
	.Nose_Tip        = "nose_tip",
	.Lip_Upper       = "lip_upper",
	.Mouth_Left      = "mouth_l",
	.Mouth_Right     = "mouth_r",
	.Lip_Lower       = "lip_lower",
	.Chin            = "chin",
	.Ear_Left        = "ear_l",
	.Ear_Right       = "ear_r",
}

// Words for the window.
FACE_LANDMARK_LABELS := [Face_Landmark]string {
	.Eye_Outer_Left  = "Left eye, outer corner",
	.Eye_Inner_Left  = "Left eye, inner corner",
	.Eye_Inner_Right = "Right eye, inner corner",
	.Eye_Outer_Right = "Right eye, outer corner",
	.Lid_Upper_Left  = "Left upper eyelid",
	.Lid_Lower_Left  = "Left lower eyelid",
	.Lid_Upper_Right = "Right upper eyelid",
	.Lid_Lower_Right = "Right lower eyelid",
	.Brow_Mid        = "Between the brows",
	.Nose_Tip        = "Nose tip",
	.Lip_Upper       = "Upper lip",
	.Mouth_Left      = "Left mouth corner",
	.Mouth_Right     = "Right mouth corner",
	.Lip_Lower       = "Lower lip",
	.Chin            = "Chin",
	.Ear_Left        = "Left ear",
	.Ear_Right       = "Right ear",
}

Face_Marker :: struct {
	// In the head's canonical frame.
	position: [3]f32,
	found:    bool,
	// Placed by hand (the window, a marker file) rather than found.
	manual:   bool,
}

Face_Markers :: [Face_Landmark]Face_Marker

// How the markers were found, for the report.
Face_Marker_Notes :: struct {
	eyes:  string,
	mouth: string,
}

// A landmark by its file name; ok false for an unknown one.
face_landmark_by_name :: proc(name: string) -> (l: Face_Landmark, ok: bool) {
	for n, k in FACE_LANDMARK_NAMES {
		if n == name {
			return k, true
		}
	}
	return
}

@(private = "file")
Loop :: struct {
	points:    [dynamic]i32,
	center:    [3]f32,
	low, high: [3]f32,
}

// Finds every landmark it can on a head's skin.
face_landmarks_detect :: proc(head: ^Face_Head) -> (markers: Face_Markers, notes: Face_Marker_Notes) {
	skin := make([dynamic]i32, 0, len(head.points), context.temp_allocator)
	for p, i in head.points {
		_ = p
		if head.in_head[i] && head.part[i] == .Skin {
			append(&skin, i32(i))
		}
	}
	if len(skin) < 8 {
		return
	}
	w, h := head.width, head.height
	x0 := head.center.x
	loops := skin_loops(head)
	front := skin_front_grid(head)

	// Eyes: eyeballs, else a symmetric pair of holes in the skin. Each eye's
	// outline: its corners and the middle of its lids.
	eye_l, eye_r: [3]f32
	eye_radius: f32
	eyes_found, lids_found := false, false
	outline_l, outline_r: Eye_Outline
	if head.eye_radii[0] > 0 && head.eye_radii[1] > 0 {
		eye_l, eye_r = head.eye_centers[0], head.eye_centers[1]
		eye_radius = (head.eye_radii[0] + head.eye_radii[1]) * 0.5
		ok_l, ok_r: bool
		outline_l, ok_l = eyeball_outline(head, front, skin[:], .Eye_Left, eye_radius)
		outline_r, ok_r = eyeball_outline(head, front, skin[:], .Eye_Right, eye_radius)
		lids_found = ok_l && ok_r
		if !lids_found {
			// The eye's own bounds (a painted or flat eye on a coarse
			// face): its sides and its top and bottom.
			outline_l = part_outline(head, .Eye_Left)
			outline_r = part_outline(head, .Eye_Right)
			lids_found = true
		}
		eyes_found = true
		notes.eyes = "eyeballs"
	} else {
		best, best_a, best_b := f32(math.F32_MAX), -1, -1
		for a in 0 ..< len(loops) {
			la := loops[a]
			ea := la.high - la.low
			if la.center.x <= x0 || ea.x < w * 0.06 || ea.x > w * 0.4 || la.center.z < head.center.z {
				continue
			}
			for b in 0 ..< len(loops) {
				lb := loops[b]
				eb := lb.high - lb.low
				if lb.center.x >= x0 || eb.x < w * 0.06 || eb.x > w * 0.4 {
					continue
				}
				// Mirror images: the same height, depth and size.
				score := abs((la.center.x - x0) + (lb.center.x - x0)) + abs(la.center.y - lb.center.y) + abs(la.center.z - lb.center.z) + abs(ea.x - eb.x)
				if score < best && score < w * 0.15 {
					best, best_a, best_b = score, a, b
				}
			}
		}
		if best_a >= 0 {
			la, lb := loops[best_a], loops[best_b]
			eye_l, eye_r = la.center, lb.center
			eye_radius = (la.high.x - la.low.x + lb.high.x - lb.low.x) * 0.25
			outline_l = points_outline(head, la.points[:])
			outline_r = points_outline(head, lb.points[:])
			eyes_found, lids_found = true, true
			notes.eyes = "eye holes"
		}
	}
	// Left eye: its outer corner is on +x; right eye: its inner corner is.
	outer_l, inner_l, inner_r, outer_r := outline_l.plus, outline_l.minus, outline_r.plus, outline_r.minus
	if eyes_found {
		// The plane of symmetry: between the eyes.
		x0 = (eye_l.x + eye_r.x) * 0.5
	}

	// The midline: skin near the plane of symmetry.
	midline := make([dynamic]i32, 0, len(skin) / 8, context.temp_allocator)
	for i in skin {
		if abs(head.points[i].x - x0) < w * 0.035 {
			append(&midline, i)
		}
	}
	if len(midline) == 0 {
		return
	}
	// The front of the midline at a height: its most forward point.
	front_at :: proc(head: ^Face_Head, midline: []i32, y, band: f32) -> (p: [3]f32, ok: bool) {
		best := f32(-math.F32_MAX)
		for i in midline {
			q := head.points[i]
			if abs(q.y - y) <= band && q.z > best {
				best, p, ok = q.z, q, true
			}
		}
		return
	}

	nose: [3]f32
	nose_found := false
	eye_y: f32
	d: f32 // between the eyes' centres
	if eyes_found {
		eye_y = (eye_l.y + eye_r.y) * 0.5
		d = abs(eye_l.x - eye_r.x)
		best := f32(-math.F32_MAX)
		for i in midline {
			q := head.points[i]
			if q.y < eye_y - d * 0.1 && q.y > eye_y - d * 1.3 && q.z > best {
				best, nose, nose_found = q.z, q, true
			}
		}
	} else {
		best := f32(-math.F32_MAX)
		for i in midline {
			q := head.points[i]
			if q.y > head.low.y + h * 0.25 && q.y < head.low.y + h * 0.8 && q.z > best {
				best, nose, nose_found = q.z, q, true
			}
		}
		if nose_found {
			// The chin: the lowest midline point still at the face's front.
			chin_y := nose.y
			for i in midline {
				q := head.points[i]
				if q.y < chin_y && q.z > nose.z - w * 0.32 {
					chin_y = q.y
				}
			}
			eye_y = (head.high.y + chin_y) * 0.5
			d = w * 0.46
			eye_l = surface_front(head, skin[:], {x0 + d * 0.5, eye_y, 0}, w * 0.06)
			eye_r = surface_front(head, skin[:], {x0 - d * 0.5, eye_y, 0}, w * 0.06)
			outer_l = surface_front(head, skin[:], {x0 + d * 0.74, eye_y, 0}, w * 0.05)
			inner_l = surface_front(head, skin[:], {x0 + d * 0.26, eye_y, 0}, w * 0.05)
			inner_r = surface_front(head, skin[:], {x0 - d * 0.26, eye_y, 0}, w * 0.05)
			outer_r = surface_front(head, skin[:], {x0 - d * 0.74, eye_y, 0}, w * 0.05)
			eyes_found = true
			notes.eyes = "head proportions"
		}
	}
	if !nose_found {
		return
	}
	set :: proc(m: ^Face_Markers, l: Face_Landmark, p: [3]f32) {
		m[l] = {position = p, found = true}
	}
	set(&markers, .Nose_Tip, nose)
	if eyes_found {
		set(&markers, .Eye_Outer_Left, outer_l)
		set(&markers, .Eye_Inner_Left, inner_l)
		set(&markers, .Eye_Inner_Right, inner_r)
		set(&markers, .Eye_Outer_Right, outer_r)
		if lids_found {
			set(&markers, .Lid_Upper_Left, outline_l.top)
			set(&markers, .Lid_Lower_Left, outline_l.bottom)
			set(&markers, .Lid_Upper_Right, outline_r.top)
			set(&markers, .Lid_Lower_Right, outline_r.bottom)
		}
		if brow, ok := front_at(head, midline[:], eye_y + d * 0.3, d * 0.08); ok {
			set(&markers, .Brow_Mid, brow)
		}
	}

	// The mouth: a hole on the midline below the nose, else the lips' crease.
	mouth_found := false
	for l in loops {
		e := l.high - l.low
		if abs(l.center.x - x0) < w * 0.06 && l.center.y < nose.y && l.center.y > nose.y - d * 1.6 && e.x > w * 0.12 && e.x < w * 0.65 && l.center.z > head.center.z {
			set(&markers, .Mouth_Left, extreme(head, l.points[:], {1, 0, 0}))
			set(&markers, .Mouth_Right, extreme(head, l.points[:], {-1, 0, 0}))
			top := extreme(head, l.points[:], {0, 1, 0})
			bottom := extreme(head, l.points[:], {0, -1, 0})
			if upper, ok := front_at(head, midline[:], top.y + d * 0.06, d * 0.05); ok {
				set(&markers, .Lip_Upper, upper)
			}
			if lower, ok := front_at(head, midline[:], bottom.y - d * 0.06, d * 0.05); ok {
				set(&markers, .Lip_Lower, lower)
			}
			mouth_found = true
			notes.mouth = "mouth opening"
			break
		}
	}
	mouth_y := nose.y - d * 0.5
	if painted, painted_ok := painted_mouth(head, x0, eye_y, d); !mouth_found && painted_ok {
		// A mouth laid on the face as its own part (a coarse, painted
		// face): its ends, top and bottom.
		o := part_outline_of(head, painted)
		set(&markers, .Mouth_Left, o.plus)
		set(&markers, .Mouth_Right, o.minus)
		set(&markers, .Lip_Upper, o.top)
		set(&markers, .Lip_Lower, o.bottom)
		notes.mouth = "a mouth part"
		mouth_found = true
		mouth_y = (o.plus.y + o.minus.y) * 0.5
	} else if !mouth_found {
		// The slit: the deepest narrow crease in the skin's front below the
		// nose (both lips stand ahead of it) that runs out to both sides,
		// followed sideways to the mouth's corners.
		step := d * 0.004
		window := d * 0.07
		depths := make([dynamic]f32, context.temp_allocator)
		ys := make([dynamic]f32, context.temp_allocator)
		for y := nose.y - d * 0.22; y > nose.y - d * 1.2; y -= step {
			depth, _, ok := crease_at(front, x0, y, window, step)
			append(&depths, ok ? depth : 0)
			append(&ys, y)
		}
		best_score: f32 = 0
		best_y: f32
		best_ends: [2][3]f32
		for k in 1 ..< len(depths) - 1 {
			if depths[k] <= 0 || depths[k] < depths[k - 1] || depths[k] < depths[k + 1] {
				continue
			}
			ends, extent := crease_trace(front, x0, ys[k], depths[k], window, step, d)
			if score := depths[k] * extent; score > best_score {
				best_score, best_y, best_ends = score, ys[k], ends
			}
		}
		if best_score > 0 {
			mouth_y = best_y
			if upper, ok := lip_at(front, x0, best_y, best_y + d * 0.12, step); ok {
				set(&markers, .Lip_Upper, upper)
			}
			if lower, ok := lip_at(front, x0, best_y - d * 0.12, best_y, step); ok {
				set(&markers, .Lip_Lower, lower)
			}
			set(&markers, .Mouth_Left, best_ends[0])
			set(&markers, .Mouth_Right, best_ends[1])
			notes.mouth = "lip crease"
		} else {
			// Nothing marks the mouth: three fifths of the way from the
			// eyes down to the face's lowest front point.
			chin_y := nose.y
			for i in midline {
				if q := head.points[i]; q.y < chin_y && q.z > head.center.z {
					chin_y = q.y
				}
			}
			mouth_y = eye_y + (chin_y - eye_y) * 0.6
			half := d * 0.42
			set(&markers, .Mouth_Left, surface_front(head, skin[:], {x0 + half, mouth_y, 0}, w * 0.04))
			set(&markers, .Mouth_Right, surface_front(head, skin[:], {x0 - half, mouth_y, 0}, w * 0.04))
			notes.mouth = "head proportions"
		}
		mouth_found = true
	} else {
		mouth_y = (markers[.Mouth_Left].position.y + markers[.Mouth_Right].position.y) * 0.5
	}

	// The chin: the most forward point of the midline below the lower lip.
	below := markers[.Lip_Lower].found ? markers[.Lip_Lower].position.y - d * 0.15 : mouth_y - d * 0.3
	chin_best := f32(-math.F32_MAX)
	chin: [3]f32
	for i in midline {
		q := head.points[i]
		if q.y < below && q.y > mouth_y - d * 1.4 && q.z > chin_best {
			chin_best, chin = q.z, q
		}
	}
	if chin_best > -math.F32_MAX {
		set(&markers, .Chin, chin)
	}

	// Ears: the head's sides between the eyes' and the mouth's height, well
	// behind the eyes; a face mask without ears has none.
	ear_l, ear_r := [3]f32{-math.F32_MAX, 0, 0}, [3]f32{math.F32_MAX, 0, 0}
	eye_z := (eye_l.z + eye_r.z) * 0.5
	for i in skin {
		q := head.points[i]
		if q.y < eye_y + d * 0.2 && q.y > mouth_y && q.z < eye_z - w * 0.25 {
			if q.x > ear_l.x {
				ear_l = q
			}
			if q.x < ear_r.x {
				ear_r = q
			}
		}
	}
	if ear_l.x > -math.F32_MAX && ear_r.x < math.F32_MAX && ear_l.x - x0 > d * 0.9 && x0 - ear_r.x > d * 0.9 {
		set(&markers, .Ear_Left, ear_l)
		set(&markers, .Ear_Right, ear_r)
	}
	return
}

// The mouth's centre and width from markers, for teeth and the jaw.
face_mouth :: proc(m: Face_Markers) -> (center: [3]f32, width: f32, ok: bool) {
	if !m[.Mouth_Left].found || !m[.Mouth_Right].found {
		return
	}
	a, b := m[.Mouth_Left].position, m[.Mouth_Right].position
	return (a + b) * 0.5, linalg.length(a - b), true
}

// Loops of open edges on the head's skin, as point lists.
@(private = "file")
skin_loops :: proc(head: ^Face_Head) -> []Loop {
	Edge :: [2]i32
	count := make(map[Edge]i32, len(head.triangles), context.temp_allocator)
	for t in head.triangles {
		if head.part[t[0]] != .Skin {
			continue
		}
		for k in 0 ..< 3 {
			a, b := t[k], t[(k + 1) % 3]
			e := Edge{min(a, b), max(a, b)}
			count[e] = (count[e] or_else 0) + 1
		}
	}
	adjacent := make(map[i32][dynamic]i32, 256, context.temp_allocator)
	for e, c in count {
		if c != 1 {
			continue
		}
		for k in 0 ..< 2 {
			list := adjacent[e[k]] or_else make([dynamic]i32, 0, 2, context.temp_allocator)
			append(&list, e[1 - k])
			adjacent[e[k]] = list
		}
	}
	seen := make(map[i32]bool, len(adjacent), context.temp_allocator)
	loops := make([dynamic]Loop, context.temp_allocator)
	starts := make([dynamic]i32, 0, len(adjacent), context.temp_allocator)
	for p in adjacent {
		append(&starts, p)
	}
	slice.sort(starts[:])
	for start in starts {
		if seen[start] {
			continue
		}
		l := Loop{points = make([dynamic]i32, context.temp_allocator), low = {math.F32_MAX, math.F32_MAX, math.F32_MAX}, high = {-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}}
		stack := make([dynamic]i32, context.temp_allocator)
		append(&stack, start)
		seen[start] = true
		for len(stack) > 0 {
			p := pop(&stack)
			append(&l.points, p)
			for q in adjacent[p] {
				if !seen[q] {
					seen[q] = true
					append(&stack, q)
				}
			}
		}
		if len(l.points) < 6 {
			continue
		}
		for p in l.points {
			q := head.points[p]
			l.center += q
			l.low = linalg.min(l.low, q)
			l.high = linalg.max(l.high, q)
		}
		l.center /= f32(len(l.points))
		if head.in_head[l.points[0]] {
			append(&loops, l)
		}
	}
	return loops[:]
}

@(private = "file")
extreme :: proc(head: ^Face_Head, points: []i32, direction: [3]f32) -> [3]f32 {
	best := f32(-math.F32_MAX)
	out: [3]f32
	for p in points {
		if d := linalg.dot(head.points[p], direction); d > best {
			best, out = d, head.points[p]
		}
	}
	return out
}

// The skin point nearest to p.
@(private = "file")
skin_near :: proc(head: ^Face_Head, skin: []i32, p: [3]f32) -> [3]f32 {
	best := f32(math.F32_MAX)
	out := p
	for i in skin {
		if d := linalg.length2(head.points[i] - p); d < best {
			best, out = d, head.points[i]
		}
	}
	return out
}

// The most forward skin point within radius of (p.x, p.y) seen from the front.
@(private = "file")
surface_front :: proc(head: ^Face_Head, skin: []i32, p: [3]f32, radius: f32) -> [3]f32 {
	best := f32(-math.F32_MAX)
	out := p
	for r := radius; best == -math.F32_MAX && r < head.width; r *= 2 {
		for i in skin {
			q := head.points[i]
			if abs(q.x - p.x) <= r && abs(q.y - p.y) <= r && q.z > best {
				best, out = q.z, q
			}
		}
	}
	return out
}

// How deep the skin's front at (x, y) lies behind the lower of the highest
// fronts just above and just below it, within window: a crease between two
// bulges (the lips) is deep, a slope is not.
@(private = "file")
crease_at :: proc(front: ^Front_Grid, x, y, window, step: f32) -> (depth, z: f32, ok: bool) {
	z, ok = skin_front_at(front, {x, y, 0})
	if !ok {
		return
	}
	above, below := f32(-math.F32_MAX), f32(-math.F32_MAX)
	for s := step; s <= window; s += step {
		if za, oka := skin_front_at(front, {x, y + s, 0}); oka {
			above = max(above, za)
		}
		if zb, okb := skin_front_at(front, {x, y - s, 0}); okb {
			below = max(below, zb)
		}
	}
	if above == -math.F32_MAX || below == -math.F32_MAX {
		return 0, z, false
	}
	return min(above, below) - z, z, true
}

// Follows a crease from (x, y) out to each side while it stays at least a
// sixth as deep: its ends on the skin (left, right) and how far it runs.
@(private = "file")
crease_trace :: proc(front: ^Front_Grid, x, y, depth, window, step, d: f32) -> (ends: [2][3]f32, extent: f32) {
	stride := d * 0.015
	for side in 0 ..< 2 {
		sign: f32 = side == 0 ? 1 : -1
		cy := y
		_, z, _ := crease_at(front, x, y, window, step)
		end := [3]f32{x, y, z}
		for cx := x + sign * stride; abs(cx - x) < d * 1.2; cx += sign * stride {
			best, best_y, best_z := f32(0), cy, f32(0)
			for dy := -window * 0.5; dy <= window * 0.5; dy += step {
				if k, kz, ok := crease_at(front, cx, cy + dy, window, step); ok && k > best {
					best, best_y, best_z = k, cy + dy, kz
				}
			}
			if best < depth / 6 {
				break
			}
			cy = best_y
			end = {cx, cy, best_z}
			extent += stride
		}
		ends[side] = end
	}
	return
}

// The most forward point of the skin's front at x between two heights.
@(private = "file")
lip_at :: proc(front: ^Front_Grid, x, low, high, step: f32) -> (p: [3]f32, ok: bool) {
	best := f32(-math.F32_MAX)
	for y := low; y <= high; y += step {
		if z, found := skin_front_at(front, {x, y, 0}); found && z > best {
			best, p, ok = z, {x, y, z}, true
		}
	}
	return
}

// An eye's outline: its corners (plus on +x, minus on -x) and the middle of
// its upper and lower lids.
@(private = "file")
Eye_Outline :: struct {
	plus, minus, top, bottom: [3]f32,
}

// The outline of points (an eye hole's rim): their ends sideways, and their
// highest and lowest near the middle.
@(private = "file")
points_outline :: proc(head: ^Face_Head, points: []i32) -> (o: Eye_Outline) {
	o.plus = extreme(head, points, {1, 0, 0})
	o.minus = extreme(head, points, {-1, 0, 0})
	mid, band := (o.plus.x + o.minus.x) * 0.5, (o.plus.x - o.minus.x) * 0.15
	o.top.y, o.bottom.y = -math.F32_MAX, math.F32_MAX
	for i in points {
		p := head.points[i]
		if abs(p.x - mid) > band {
			continue
		}
		if p.y > o.top.y {
			o.top = p
		}
		if p.y < o.bottom.y {
			o.bottom = p
		}
	}
	if o.top.y == -math.F32_MAX {
		o.top, o.bottom = o.plus, o.minus
	}
	return
}

// The outline of a part from its bounds: the middle of its sides, top and
// bottom, at the front of its points there.
@(private = "file")
part_outline :: proc(head: ^Face_Head, part: Face_Part) -> (o: Eye_Outline) {
	low, high := [3]f32{math.F32_MAX, math.F32_MAX, math.F32_MAX}, [3]f32{-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
	for p, i in head.points {
		if head.part[i] == part {
			low, high = linalg.min(low, p), linalg.max(high, p)
		}
	}
	return bounds_outline(low, high)
}

// The same for one component.
@(private = "file")
part_outline_of :: proc(head: ^Face_Head, component: int) -> Eye_Outline {
	c := head.components[component]
	return bounds_outline(c.low, c.high)
}

@(private = "file")
bounds_outline :: proc(low, high: [3]f32) -> (o: Eye_Outline) {
	mid := (low + high) * 0.5
	o.plus = {high.x, mid.y, high.z}
	o.minus = {low.x, mid.y, high.z}
	o.top = {mid.x, high.y, high.z}
	o.bottom = {mid.x, low.y, high.z}
	return
}

// A mouth laid on a face as its own part: on the skin (not named), on the
// midline well below the eyes, wider than tall, as wide as a mouth.
@(private = "file")
painted_mouth :: proc(head: ^Face_Head, x0, eye_y, d: f32) -> (best: int, ok: bool) {
	w := head.width
	best = -1
	for c, i in head.components {
		e := c.high - c.low
		if c.part != .Attached || c.by_name || abs(c.center.x - x0) > w * 0.06 || c.center.y > eye_y - d * 0.45 || c.center.y < eye_y - d * 2 {
			continue
		}
		if e.x < w * 0.1 || e.x > w * 0.6 || e.y > e.x * 0.8 || c.center.z < head.center.z {
			continue
		}
		if best < 0 || e.x > head.components[best].high.x - head.components[best].low.x {
			best = i
		}
	}
	return best, best >= 0
}

// The outline of an eyeball's visible part (seen from the front, not behind
// the skin), on the skin around it: the lids' edges.
@(private = "file")
eyeball_outline :: proc(head: ^Face_Head, front: ^Front_Grid, skin: []i32, part: Face_Part, radius: f32) -> (o: Eye_Outline, ok: bool) {
	tolerance := radius * 0.05
	visible := make([dynamic]i32, context.temp_allocator)
	for p, i in head.points {
		if head.part[i] != part {
			continue
		}
		if z, found := skin_front_at(front, p); found && z > p.z + tolerance {
			continue
		}
		append(&visible, i32(i))
	}
	if len(visible) < 3 {
		return
	}
	o = points_outline(head, visible[:])
	if o.plus.x - o.minus.x < radius * 0.3 {
		return
	}
	// On the skin where a skin point lies close; a coarse face keeps the
	// eyeball's own outline.
	near :: proc(head: ^Face_Head, skin: []i32, p: [3]f32, reach: f32) -> [3]f32 {
		q := skin_near(head, skin, p)
		return linalg.length(q - p) <= reach ? q : p
	}
	reach := (o.plus.x - o.minus.x) * 0.2
	o.plus, o.minus = near(head, skin, o.plus, reach), near(head, skin, o.minus, reach)
	o.top, o.bottom = near(head, skin, o.top, reach), near(head, skin, o.bottom, reach)
	return o, true
}
