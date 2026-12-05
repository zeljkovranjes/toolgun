// Face shapes: eyelids. Deformation transfer copies how the source's lid
// skin bends, not how far its edge travels over the eye, so a lid shaped
// unlike the source's (a thick lash shelf, a rounder eyeball) closes only
// part of the way and creases. On a target with eyeballs the lids therefore
// turn about the eye's centre instead, sliding over the eyeball as real lids
// do: the source's lids give the timing (the share of its opening they
// cross, its strongest blink taken as shut), and the target's upper lid
// comes down to a line about two thirds down its opening while the lower
// lid rises to meet it, both fading out over the lid's rows. Every lid
// point keeps clear of the eyeball all the way (a morph moves in a straight
// line, which cuts into the sphere a turn goes round), and lash cards and
// other parts on the lids ride the lid point under them.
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
// the angles (about the lids' axis, up is positive) of the highest and
// lowest points of its sphere the skin does not hide, which are where the
// lids' edges lie on it. Columns the skin hides all of (past the corners)
// are shut: both angles the nearest open column's middle. The lids turn
// about the axis through the eyeball's centre along the line from corner to
// corner, as real lids do.
LID_SLICES :: 48

@(private)
Lid_Opening :: struct {
	ok:           bool,
	center:       [3]f32,
	radius:       f32,
	// The lids' frame: axis (corner to corner), front and up.
	axis, front, up: [3]f32,
	// The columns span -radius .. radius along the axis; the open ones
	// visible_low .. visible_high.
	visible_low:  f32,
	visible_high: f32,
	upper, lower: [LID_SLICES]f32,
}

@(private)
Lid_Openings :: [2]Lid_Opening

// A point's place in an eye's lid frame: along the axis, and its angle
// about it.
@(private)
lid_place :: #force_inline proc(o: ^Lid_Opening, p: [3]f32) -> (along, angle: f32) {
	q := p - o.center
	return linalg.dot(q, o.axis), math.atan2(linalg.dot(q, o.up), linalg.dot(q, o.front))
}

// A point turned about an eye's lid axis by turn (positive lowers the
// front), its distance from the axis set to reach.
@(private)
lid_turn :: #force_inline proc(o: ^Lid_Opening, p: [3]f32, turn, reach: f32) -> [3]f32 {
	q := p - o.center
	along := linalg.dot(q, o.axis)
	a := math.atan2(linalg.dot(q, o.up), linalg.dot(q, o.front)) - turn
	return o.center + o.axis * along + (o.front * math.cos(a) + o.up * math.sin(a)) * reach
}

@(private)
lid_openings :: proc(target: ^Face_Head) -> (openings: Lid_Openings) {
	front := skin_front_grid(target)
	for side in 0 ..< 2 {
		o := &openings[side]
		o.center, o.radius = target.eye_centers[side], target.eye_radii[side]
		if o.radius <= 0 || !target.eye_round[side] {
			continue
		}
		// First across the head, then about the line between the corners
		// that finds.
		o.axis, o.front, o.up = {1, 0, 0}, {0, 0, 1}, {0, 1, 0}
		if !lid_measure(o, front) {
			continue
		}
		corner :: proc(o: ^Lid_Opening, along: f32) -> [3]f32 {
			t := (along + o.radius) / (2 * o.radius) * LID_SLICES - 0.5
			k := clamp(int(math.round(t)), 0, LID_SLICES - 1)
			a := (o.upper[k] + o.lower[k]) * 0.5
			ring := math.sqrt(max(o.radius * o.radius - along * along, 0))
			return o.center + o.axis * along + (o.front * math.cos(a) + o.up * math.sin(a)) * ring
		}
		axis := linalg.normalize0(corner(o, o.visible_high) - corner(o, o.visible_low))
		// A corner line tilted past 25 degrees is a misread opening.
		if axis.x > 0.9 {
			o.axis = axis
			o.front = linalg.normalize0([3]f32{0, 0, 1} - axis * axis.z)
			o.up = linalg.cross(o.front, o.axis)
			if !lid_measure(o, front) {
				continue
			}
		}
		o.ok = true
	}
	return
}

// Reads an eye's opening in its lid frame; false when hardly any of the
// eyeball shows.
@(private)
lid_measure :: proc(o: ^Lid_Opening, front: ^Front_Grid) -> bool {
	ROWS :: 96
	r := o.radius
	o.visible_low, o.visible_high = math.F32_MAX, -math.F32_MAX
	tolerance := r * 0.02
	seen: [LID_SLICES]bool
	for k in 0 ..< LID_SLICES {
		along := -r + (f32(k) + 0.5) / LID_SLICES * 2 * r
		ring := math.sqrt(r * r - along * along)
		o.upper[k], o.lower[k] = -math.F32_MAX, math.F32_MAX
		for row in 0 ..< ROWS {
			a := -math.PI * 0.5 + (f32(row) + 0.5) / ROWS * math.PI
			p := o.center + o.axis * along + (o.front * math.cos(a) + o.up * math.sin(a)) * ring
			if z, found := skin_front_at(front, p); found && z > p.z + tolerance {
				continue
			}
			o.upper[k], o.lower[k] = max(o.upper[k], a), min(o.lower[k], a)
			seen[k] = true
		}
		if seen[k] {
			o.visible_low, o.visible_high = min(o.visible_low, along), max(o.visible_high, along)
		}
	}
	if o.visible_high - o.visible_low < r * 0.3 {
		return false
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
	// The edges as smooth curves: a coarse lid's rows and the eyeball's
	// facets make the columns jag, which would crease a closing lid.
	for _ in 0 ..< 2 {
		up, low := o.upper, o.lower
		for k in 1 ..< LID_SLICES - 1 {
			o.upper[k] = (up[k - 1] + 2 * up[k] + up[k + 1]) * 0.25
			o.lower[k] = (low[k - 1] + 2 * low[k] + low[k + 1]) * 0.25
		}
	}
	return true
}

// The opening's edges at a place along the axis and how open it is there.
@(private)
lid_edges_at :: proc(o: ^Lid_Opening, along: f32) -> (upper, lower, open: f32) {
	t := (along + o.radius) / (2 * o.radius) * LID_SLICES - 0.5
	k := clamp(int(math.floor(t)), 0, LID_SLICES - 2)
	f := clamp(t - f32(k), 0, 1)
	upper = o.upper[k] + (o.upper[k + 1] - o.upper[k]) * f
	lower = o.lower[k] + (o.lower[k + 1] - o.lower[k]) * f
	open = max(upper - lower, 0)
	return
}

// Turns the target's skin round each round eye by a shape's closure, about
// the lids' axis. Above the upper edge a point turns as the upper lid does,
// below the lower edge as the lower lid, and between them (the corners, the
// socket) by a share of each, so nothing folds where the lids meet. Past the
// lid's fold, off the eyeball and past the corners the turn fades out and
// the transfer's own move takes over. What fades is the angle, never the
// position: a point turned part of the way still lies on its arc, where a
// blend of its rest and turned places would cut inside it (a dent).
//
// A morph is a straight move, so at half weight a turned point sits on the
// chord of its arc. Each point on the eyeball therefore stands out from the
// axis at full weight by just enough that the middle of that chord keeps a
// lid's thickness over the eyeball.
@(private)
lids_close :: proc(target: ^Face_Head, openings: ^Lid_Openings, closure: Face_Lid_Closure, d: [][3]f32) {
	for side in 0 ..< 2 {
		o := &openings[side]
		if !o.ok {
			continue
		}
		cu, cl := closure[side][0], closure[side][1]
		// A lid that hardly moves keeps what the transfer gave it.
		if abs(cu) < 0.03 && abs(cl) < 0.03 {
			continue
		}
		// A blink: the upper lid comes about two thirds of the way and the
		// lower lid rises to meet it; shut, the upper lid laps a little over
		// the lower so no slit shows between them.
		total := max(cu, 0) + max(cl, 0)
		if total >= 0.5 && cu > 0 {
			share := clamp(cu / total, 0.65, 0.8)
			cu, cl = total * share, total * (1 - share)
		}
		// Shut, the lids lap over each other by a fifth of the widest
		// opening, the upper lid most of it: a lap that shrank with the
		// opening would leave a slit towards the corners.
		widest: f32
		for k in 0 ..< LID_SLICES {
			widest = max(widest, o.upper[k] - o.lower[k])
		}
		lap := 0.2 * widest * clamp((total - 0.85) / 0.15, 0, 1)
		span := o.visible_high - o.visible_low
		radius := o.radius
		thick := radius * 0.03
		margin := span * 0.5
		for p, i in target.points {
			if target.part[i] != .Skin {
				continue
			}
			q := p - o.center
			r := linalg.length(q)
			along, a := lid_place(o, p)
			ahead := linalg.dot(q, o.front)
			if along < o.visible_low - margin || along > o.visible_high + margin || r < radius * 0.7 || r > radius * 1.9 || ahead < -radius * 0.3 {
				continue
			}
			// Past the corners the corner's own edges: the lids pull the skin
			// along as far as they travel at the corner, fading out beyond,
			// so the corner shears over several rows instead of one.
			corner := clamp(along, o.visible_low, o.visible_high)
			outside := abs(along - corner)
			upper, lower, open := lid_edges_at(o, corner)
			up := cu * open + lap * 0.7
			down := cl * open + lap * 0.3
			// Past the corners the lids meet but don't cross: the skin there
			// runs on between them and would fold.
			if outside > 0 && up + down > open * 0.9 {
				k := 1 + (open * 0.9 / (up + down) - 1) * smooth01(outside / (margin * 0.25))
				up, down = up * k, down * k
			}
			// How far past the lid's edge, along the eyeball: the lid's rows
			// turn whole up to its fold, then fade out, over at least twice
			// the turn so the rows above keep their order (a faster fade
			// would turn a row past the one below it: a fold).
			wu := max(0.5, 2 * abs(up))
			wl := max(0.4, 2 * abs(down))
			turn, fade: f32
			switch {
			case a >= upper:
				fade = 1 - smooth01((a - upper - 0.25) / wu)
				turn = up
			case a <= lower:
				fade = 1 - smooth01((lower - a - 0.2) / wl)
				turn = -down
			case:
				fade = 1
				turn = -down + (up + down) * (a - lower) / max(upper - lower, 1e-6)
			}
			// Off the eyeball, behind its centre and deep inside it the
			// transfer's own move takes over, gradually: a sudden stop would
			// leave a seam down the temple.
			fade *= 1 - smooth01((r - radius * 1.5) / (radius * 0.4))
			fade *= smooth01((ahead + radius * 0.3) / (radius * 0.25))
			fade *= smooth01((r - radius * 0.7) / (radius * 0.15))
			fade *= 1 - smooth01(outside / margin)
			if fade <= 0 {
				continue
			}
			turn *= fade
			// Distance from the axis: at rest, and over the eyeball at this
			// place along the axis.
			rest := math.sqrt(max(r * r - along * along, 0))
			ball := math.sqrt(max(radius * radius - along * along, 0))
			reach := rest
			// Shut, a lash ledge standing out from the upper lid's edge
			// would face down onto the lower lid, a dark notch along the
			// line where they meet (deepest at the outer corner, where the
			// ledge stands out most): it lies back towards the lid's
			// surface. Upper lid only, coming in gradually above the lower
			// edge: at the corners, where the edges meet, a sudden start
			// would turn the rows over.
			if lap > 0 && ball > 0 && rest > ball + thick {
				ledge := (1 - smooth01(abs(a - upper) / 0.35)) * smooth01((a - lower) / 0.3)
				reach -= (rest - ball - thick) * 0.6 * lap / (0.2 * widest) * ledge * fade
			}
			if ball > 0 && reach > ball && r >= radius * 0.97 {
				keep := min(reach, ball + thick)
				reach = max(reach, 2 * keep / math.cos(turn * 0.5) - reach)
			}
			moved := lid_turn(o, p, turn, reach)
			d[i] = d[i] * (1 - fade) + (moved - p)
		}
	}
}

@(private)
smooth01 :: #force_inline proc(t: f32) -> f32 {
	s := clamp(t, 0, 1)
	return s * s * (3 - 2 * s)
}

// Scales each side's closures so the source's strongest closure shuts the
// eye: its lid markers seldom sit right on the lids' edges, so a full blink
// measures somewhat less than the whole opening.
@(private)
lids_normalize :: proc(closures: []Face_Lid_Closure) {
	for side in 0 ..< 2 {
		most: f32
		for c in closures {
			most = max(most, max(c[side][0], 0) + max(c[side][1], 0))
		}
		if most < 0.5 || most >= 1 {
			continue
		}
		for &c in closures {
			c[side][0] /= most
			c[side][1] /= most
		}
	}
}

// The skin of the lids round a round eye: in front of the eye's centre,
// within the lids' reach.
@(private)
lid_skin :: #force_inline proc(target: ^Face_Head, side, i: int) -> bool {
	r := target.eye_radii[side]
	if r <= 0 || !target.eye_round[side] || target.part[i] != .Skin {
		return false
	}
	q := target.points[i] - target.eye_centers[side]
	return q.z > -r * 0.3 && linalg.length2(q) < r * r * 2.9
}

// Lash cards and other parts lying on the lids ride the lid point under
// them rigidly: its move, and its turn about the lids' axis.
@(private)
lids_carry :: proc(target: ^Face_Head, openings: ^Lid_Openings, d: [][3]f32) {
	for side in 0 ..< 2 {
		o := &openings[side]
		radius := target.eye_radii[side]
		if !o.ok {
			continue
		}
		c := target.eye_centers[side]
		reach := radius * 0.3
		lid := make([dynamic]i32, context.temp_allocator)
		for i in 0 ..< len(target.points) {
			if lid_skin(target, side, i) {
				append(&lid, i32(i))
			}
		}
		for p, i in target.points {
			if target.part[i] != .Attached || linalg.length2(p - c) > radius * radius * 3.2 {
				continue
			}
			best, best_d := i32(-1), reach * reach
			for k in lid {
				if e := linalg.length2(target.points[k] - p); e < best_d {
					best, best_d = k, e
				}
			}
			if best < 0 {
				continue
			}
			s := target.points[best]
			moved := s + d[best]
			_, before := lid_place(o, s)
			_, after := lid_place(o, moved)
			off := p - s
			// The offset turned about the axis by the lid point's turn.
			along := linalg.dot(off, o.axis)
			fy, fz := linalg.dot(off, o.up), linalg.dot(off, o.front)
			cs, sn := math.cos(after - before), math.sin(after - before)
			rotated := o.axis * along + o.up * (fy * cs + fz * sn) + o.front * (fz * cs - fy * sn)
			d[i] = moved + rotated - p
		}
	}
}

// Keeps every lid point clear of its eyeball, at the shape's full weight and
// at half of it: a morph moves each point in a straight line, which cuts
// into the sphere a lid turns round. A point that would sink in further than
// it sits at rest (at most a little outside the sphere) is carried out from
// the centre until both are clear; a sliver of a sink is left alone, as the
// eyeball's facets lie inside its sphere anyway and a lid's thin edge rows
// would turn over. Points inside the eyeball at rest (lid skin tucked behind
// it) stay as they are.
@(private)
lids_clear :: proc(target: ^Face_Head, d: [][3]f32) {
	for side in 0 ..< 2 {
		radius := target.eye_radii[side]
		if radius <= 0 || !target.eye_round[side] {
			continue
		}
		c := target.eye_centers[side]
		for p, i in target.points {
			if target.part[i] != .Skin && target.part[i] != .Attached || linalg.length2(d[i]) < 1e-14 {
				continue
			}
			q := p - c
			if q.z < 0 || linalg.length(q) < radius * 0.97 || linalg.length2(q) > radius * radius * 3.2 {
				continue
			}
			clear := min(linalg.length(q), radius * 1.02)
			for step in 0 ..< 8 {
				end := q + d[i]
				half := q + d[i] * 0.5
				short := max(clear - linalg.length(end), 2 * (clear - linalg.length(half)))
				if short <= radius * (step == 0 ? 0.01 : 1e-3) {
					break
				}
				d[i] += linalg.normalize0(end) * short
			}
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
