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

	// Eyes: eyeballs, else a symmetric pair of holes in the skin.
	eye_l, eye_r: [3]f32
	eye_radius: f32
	eyes_found := false
	left_eye, right_eye := -1, -1
	for c, i in head.components {
		if c.part == .Eye_Left && (left_eye < 0 || c.points > head.components[left_eye].points) {
			left_eye = i
		}
		if c.part == .Eye_Right && (right_eye < 0 || c.points > head.components[right_eye].points) {
			right_eye = i
		}
	}
	outer_l, inner_l, inner_r, outer_r: [3]f32
	if left_eye >= 0 && right_eye >= 0 {
		el, er := head.components[left_eye], head.components[right_eye]
		eye_l, eye_r = el.center, er.center
		eye_radius = (el.high.x - el.low.x + er.high.x - er.low.x) * 0.25
		// The corners: where the skin closest to the eyeball's sides is.
		outer_l = skin_near(head, skin[:], eye_l + {eye_radius * 1.05, 0, 0})
		inner_l = skin_near(head, skin[:], eye_l - {eye_radius * 1.05, 0, 0})
		inner_r = skin_near(head, skin[:], eye_r + {eye_radius * 1.05, 0, 0})
		outer_r = skin_near(head, skin[:], eye_r - {eye_radius * 1.05, 0, 0})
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
			outer_l = extreme(head, la.points[:], {1, 0, 0})
			inner_l = extreme(head, la.points[:], {-1, 0, 0})
			inner_r = extreme(head, lb.points[:], {1, 0, 0})
			outer_r = extreme(head, lb.points[:], {-1, 0, 0})
			eyes_found = true
			notes.eyes = "eye holes"
		}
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
		if brow, ok := front_at(head, midline[:], eye_y + d * 0.3, d * 0.08); ok {
			set(&markers, .Brow_Mid, brow)
		}
	}

	// The mouth: a hole on the midline below the nose, else the lips'
	// profile (the slit is the deepest point between the two lips).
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
	if !mouth_found {
		// Profile from below the nose to well under it, in steps.
		steps :: 48
		profile: [steps]f32
		ys: [steps]f32
		points: [steps][3]f32
		valid: [steps]bool
		top, bottom := nose.y - d * 0.15, nose.y - d * 1.6
		for k in 0 ..< steps {
			y := top + (bottom - top) * f32(k) / (steps - 1)
			ys[k] = y
			p, ok := front_at(head, midline[:], y, abs(bottom - top) / steps)
			profile[k], points[k], valid[k] = p.z, p, ok
		}
		// The lips: the first two forward bumps; the slit: the deepest
		// point between them.
		bumps := make([dynamic]int, 0, 4, context.temp_allocator)
		for k in 1 ..< steps - 1 {
			if valid[k] && valid[k - 1] && valid[k + 1] && profile[k] >= profile[k - 1] && profile[k] > profile[k + 1] {
				append(&bumps, k)
			}
		}
		if len(bumps) >= 2 {
			upper, lower := bumps[0], bumps[1]
			slit := upper
			for k in upper ..= lower {
				if valid[k] && profile[k] < profile[slit] {
					slit = k
				}
			}
			mouth_y = ys[slit]
			set(&markers, .Lip_Upper, points[upper])
			set(&markers, .Lip_Lower, points[lower])
			notes.mouth = "lip profile"
		} else {
			notes.mouth = "head proportions"
		}
		half := d * 0.42
		set(&markers, .Mouth_Left, surface_front(head, skin[:], {x0 + half, mouth_y, 0}, w * 0.04))
		set(&markers, .Mouth_Right, surface_front(head, skin[:], {x0 - half, mouth_y, 0}, w * 0.04))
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
