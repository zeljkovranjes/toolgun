// Face shapes: eyelids. Deformation transfer copies how the source's lid
// skin bends, not how far its edge travels over the eye, so a lid shaped
// unlike the source's (a thick lash shelf, a rounder eyeball) closes only
// part of the way and creases. On a target with eyeballs the lids therefore
// turn about the eye's centre instead, sliding over the eyeball as real lids
// do: each lid by the share of its eye's opening the source's lid edge
// crosses, most in the middle of the opening and none at its corners, fading
// out above the lid's fold. Lashes and other parts on the lid turn with it.
package domain

import "core:math"
import "core:math/linalg"

// Per side (left, right), the share of the opening each lid (upper, lower)
// closes in a shape: 1 is the whole opening, negative opens it wider.
Face_Lid_Closure :: [2][2]f32

// The source points on its lids' edges (per side, upper and lower; -1
// without markers) and its openings' heights.
@(private)
Lid_Edges :: struct {
	points:  [2][2]i32,
	heights: [2]f32,
}

@(private)
lid_edges :: proc(head: ^Face_Head, markers: Face_Markers) -> (e: Lid_Edges) {
	lids := [2][2]Face_Landmark{{.Lid_Upper_Left, .Lid_Lower_Left}, {.Lid_Upper_Right, .Lid_Lower_Right}}
	for side in 0 ..< 2 {
		e.points[side] = {-1, -1}
		top, bottom := markers[lids[side][0]], markers[lids[side][1]]
		if !top.found || !bottom.found || top.position.y <= bottom.position.y {
			continue
		}
		e.heights[side] = top.position.y - bottom.position.y
		for lid in 0 ..< 2 {
			at := lid == 0 ? top.position : bottom.position
			best, best_d := i32(-1), f32(math.F32_MAX)
			for p, i in head.points {
				if head.part[i] != .Skin {
					continue
				}
				if d := linalg.length2(p - at); d < best_d {
					best, best_d = i32(i), d
				}
			}
			e.points[side][lid] = best
		}
	}
	return
}

// How far a shape moves the source's lid edges, as shares of the openings.
@(private)
lid_closure :: proc(edges: Lid_Edges, point_delta: [][3]f32) -> (c: Face_Lid_Closure) {
	for side in 0 ..< 2 {
		up, low := edges.points[side][0], edges.points[side][1]
		if up < 0 || low < 0 || edges.heights[side] <= 0 {
			continue
		}
		c[side][0] = clamp(-point_delta[up].y / edges.heights[side], -0.6, 1.1)
		c[side][1] = clamp(point_delta[low].y / edges.heights[side], -0.6, 1.1)
		// Closed, the edges meet; they do not pass each other.
		if total := c[side][0] + c[side][1]; total > 1.02 {
			c[side][0] *= 1.02 / total
			c[side][1] *= 1.02 / total
		}
	}
	return
}

// An eye's opening as seen from the front: per column across the eyeball,
// the angles (about the eye's centre, in the side view; up is positive) of
// the highest and lowest points of its sphere the skin does not hide, which
// are where the lids' edges lie on it. Columns the skin hides all of (past
// the corners) are shut: both angles the nearest open column's middle.
LID_SLICES :: 48

@(private)
Lid_Opening :: struct {
	ok:           bool,
	center:       [3]f32,
	radius:       f32,
	// The columns span low_x .. low_x + width (the sphere's width); the
	// open ones visible_low .. visible_high.
	low_x, width: f32,
	visible_low:  f32,
	visible_high: f32,
	upper, lower: [LID_SLICES]f32,
}

@(private)
Lid_Openings :: [2]Lid_Opening

@(private)
lid_angle :: #force_inline proc(p, center: [3]f32) -> f32 {
	return math.atan2(p.y - center.y, p.z - center.z)
}

@(private)
lid_openings :: proc(target: ^Face_Head) -> (openings: Lid_Openings) {
	ROWS :: 96
	front := skin_front_grid(target)
	for side in 0 ..< 2 {
		o := &openings[side]
		o.center, o.radius = target.eye_centers[side], target.eye_radii[side]
		if o.radius <= 0 || !target.eye_round[side] {
			continue
		}
		c, r := o.center, o.radius
		o.low_x, o.width = c.x - r, 2 * r
		o.visible_low, o.visible_high = math.F32_MAX, -math.F32_MAX
		tolerance := r * 0.02
		seen: [LID_SLICES]bool
		for k in 0 ..< LID_SLICES {
			x := o.low_x + (f32(k) + 0.5) / LID_SLICES * o.width
			across := r * r - (x - c.x) * (x - c.x)
			o.upper[k], o.lower[k] = -math.F32_MAX, math.F32_MAX
			for row in 0 ..< ROWS {
				y := c.y - r + (f32(row) + 0.5) / ROWS * 2 * r
				h := across - (y - c.y) * (y - c.y)
				if h <= 0 {
					continue
				}
				p := [3]f32{x, y, c.z + math.sqrt(h)}
				if z, found := skin_front_at(front, p); found && z > p.z + tolerance {
					continue
				}
				a := lid_angle(p, c)
				o.upper[k], o.lower[k] = max(o.upper[k], a), min(o.lower[k], a)
				seen[k] = true
			}
			if seen[k] {
				o.visible_low, o.visible_high = min(o.visible_low, x), max(o.visible_high, x)
			}
		}
		if o.visible_high - o.visible_low < r * 0.3 {
			continue
		}
		// Shut columns: the nearest open column's middle, so the opening
		// closes to nothing at the corners.
		for k in 0 ..< LID_SLICES {
			if seen[k] {
				continue
			}
			near := -1
			for d in 1 ..< LID_SLICES {
				if k - d >= 0 && seen[k - d] {
					near = k - d
					break
				}
				if k + d < LID_SLICES && seen[k + d] {
					near = k + d
					break
				}
			}
			mid := (o.upper[near] + o.lower[near]) * 0.5
			o.upper[k], o.lower[k] = mid, mid
		}
		o.ok = true
	}
	return
}

// The opening's edges at x and how open it is there.
@(private)
lid_edges_at :: proc(o: ^Lid_Opening, x: f32) -> (upper, lower, open: f32) {
	t := (x - o.low_x) / o.width * LID_SLICES - 0.5
	k := clamp(int(math.floor(t)), 0, LID_SLICES - 2)
	f := clamp(t - f32(k), 0, 1)
	upper = o.upper[k] + (o.upper[k + 1] - o.upper[k]) * f
	lower = o.lower[k] + (o.lower[k + 1] - o.lower[k]) * f
	open = max(upper - lower, 0)
	return
}

// Turns the target's lids by a shape's closure: the displacement d of each
// point of the given kind (skin, or the parts riding it) round an eye
// becomes a turn about the eye's centre, blended into what it had where the
// lid fades out. Above the upper edge a point turns as the upper lid does,
// below the lower edge as the lower lid, and between them (the corners, the
// socket) by a share of each, so nothing folds where the lids meet.
@(private)
lids_close :: proc(target: ^Face_Head, openings: ^Lid_Openings, closure: Face_Lid_Closure, d: [][3]f32, part: Face_Part) {
	for side in 0 ..< 2 {
		o := &openings[side]
		if !o.ok {
			continue
		}
		// A lid that hardly moves keeps what the transfer gave it.
		if abs(closure[side][0]) < 0.03 && abs(closure[side][1]) < 0.03 {
			continue
		}
		radius := o.radius
		margin := (o.visible_high - o.visible_low) * 0.3
		for p, i in target.points {
			if target.part[i] != part || p.x < o.visible_low - margin || p.x > o.visible_high + margin {
				continue
			}
			q := p - o.center
			r := linalg.length(q)
			if r < radius * 0.8 || r > radius * 1.7 || q.z < -radius * 0.3 {
				continue
			}
			upper, lower, open := lid_edges_at(o, p.x)
			up := closure[side][0] * open
			down := closure[side][1] * open
			a := lid_angle(p, o.center)
			// How far past the lid's edge, along the eyeball.
			turn, fade: f32
			switch {
			case a >= upper:
				fade = 1 - clamp((a - upper - 0.25) / 0.5, 0, 1)
				turn = up
			case a <= lower:
				fade = 1 - clamp((lower - a - 0.2) / 0.4, 0, 1)
				turn = -down
			case:
				fade = 1
				turn = -down + (up + down) * (a - lower) / max(upper - lower, 1e-6)
			}
			// Off the eyeball, and past its corners, the transfer's own
			// move takes over.
			fade *= 1 - clamp((r - radius * 1.4) / (radius * 0.3), 0, 1)
			outside := max(o.visible_low - p.x, p.x - o.visible_high, 0)
			fade *= 1 - clamp(outside / margin, 0, 1)
			if fade <= 0 {
				continue
			}
			turn *= fade
			// About the x axis through the centre; positive turns the front
			// downward.
			cs, sn := math.cos(turn), math.sin(turn)
			moved := [3]f32{q.x, q.y * cs - q.z * sn, q.y * sn + q.z * cs}
			// A lid sliding over the eyeball keeps clear of it: its flat
			// triangles would cut into the sphere's bulge.
			if r >= radius * 0.95 && q.z > 0 {
				clearance := max(r, radius * 1.05)
				moved *= (r + (clearance - r) * clamp(abs(turn) / 0.15, 0, 1)) / r
			}
			d[i] = d[i] * (1 - fade) + (moved - q) * fade
		}
	}
}

// A flat or painted eye has no lids to close over it: a blink squashes it
// instead, towards the line where the source's lids meet, by the share of
// the opening they close.
@(private)
lids_squash :: proc(target: ^Face_Head, closure: Face_Lid_Closure, d: [][3]f32) {
	for side in 0 ..< 2 {
		if target.eye_radii[side] <= 0 || target.eye_round[side] {
			continue
		}
		up, down := max(closure[side][0], 0), max(closure[side][1], 0)
		shut := min(up + down, 1)
		if shut < 0.03 {
			continue
		}
		part := side == 0 ? Face_Part.Eye_Left : Face_Part.Eye_Right
		low, high := f32(math.F32_MAX), f32(-math.F32_MAX)
		for p, i in target.points {
			if target.part[i] == part {
				low, high = min(low, p.y), max(high, p.y)
			}
		}
		meet := high - (high - low) * up / max(up + down, 1e-6)
		// Never quite flat: a sliver stays, so the eye's faces keep their
		// way round.
		keep := max(1 - shut, 0.06)
		for p, i in target.points {
			if target.part[i] == part {
				d[i].y += (meet + (p.y - meet) * keep) - p.y
			}
		}
	}
}
