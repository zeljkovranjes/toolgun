package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

import "../formats/model"

// Where a clip can be heard: a foot that comes down, a body that lands and a
// part that moves fast and is stopped (a punch, a door that shuts, a magazine
// that clicks in). Speeds are in lengths of the body (Anim_Body.size) a
// second, so a mouse and a giant are held to the same rule.

Anim_Event_Kind :: enum u8 {
	Step,
	Land,
	Hit,
}

Anim_Event :: struct {
	kind:     Anim_Event_Kind,
	// The clip's own frame.
	frame:    int,
	bone:     int,
	// 0 to 1, from the speed it came with.
	strength: f32,
	// The leg that came down; "" for what is no step.
	slot:     string,
}

// The speeds at which a step, a landing and a hit are as strong as can be.
@(private = "file")
FULL_STEP :: f32(4)
@(private = "file")
FULL_LAND :: f32(6)
@(private = "file")
FULL_HIT :: f32(10)

// How far the body has to come down through the air for a landing: more than it
// does between the strides of a run. In the air for longer than a stride, a
// little is enough: a horse jumps far and not high.
@(private = "file")
LAND_DROP :: f32(.2)
@(private = "file")
LAND_LONG_DROP :: f32(.05)
@(private = "file")
LAND_LONG :: f32(.3)

// Nothing touches while the lowest skin is this far above the ground.
@(private = "file")
LAND_CLEAR :: f32(.03)

// The slowest move that is heard when it stops, the share of it that may be
// left after, and the seconds it may take to stop: an arm that swings slows
// down for longer.
@(private = "file")
HIT_SPEED :: f32(2)
@(private = "file")
HIT_LEFT :: f32(.3)
@(private = "file")
HIT_STOP :: f32(.05)

// The share of its fastest in the seconds before that a part still has when it
// is stopped: what swings to and fro has lost most of it where it turns.
@(private = "file")
HIT_FULL :: f32(.85)
@(private = "file")
HIT_BEFORE :: f32(.25)

// The share of its speed it may have the other way in the seconds after: a
// swing leaves its turn as fast as it came, a blow does not.
@(private = "file")
HIT_BACK :: f32(.5)
@(private = "file")
HIT_AFTER :: f32(.08)

// A bone whose skin rests this close to the ground (a share of the body's
// height) is a foot, where there are feet, whatever it hangs on.
@(private = "file")
FOOT_LOW :: f32(.03)

// Seconds a foot may be up between the end of a loop and its beginning and
// still have stood.
@(private = "file")
SEAM_GAP :: f32(.1)

// Seconds within which what stops together is one hit, and around a landing in
// which everything stops for that reason.
@(private = "file")
HIT_TOGETHER :: f32(.07)
@(private = "file")
LAND_SHAKES :: f32(.12)

// Every step, landing and hit of a clip, in its order.
anim_events :: proc(body: Anim_Body, take: Anim_Take, allocator := context.allocator) -> []Anim_Event {
	events := make([dynamic]Anim_Event, allocator)
	if take.clip.frames < 3 || body.size <= 0 {
		return events[:]
	}
	anim_steps(body, take, &events)
	anim_lands(body, take, &events)
	anim_hits(body, take, &events)
	slice.stable_sort_by(events[:], proc(a, b: Anim_Event) -> bool {return a.frame < b.frame})
	return events[:]
}

@(private = "file")
anim_steps :: proc(body: Anim_Body, take: Anim_Take, events: ^[dynamic]Anim_Event) {
	last := take.clip.frames - 1
	for foot, i in body.feet {
		runs := take.stands[i]
		for run in runs {
			if run.first == 0 && (!take.loops || runs[len(runs) - 1].last >= last - max(anim_frames(take, SEAM_GAP), 1)) {
				// It stood before the clip began.
				continue
			}
			speed: f32
			for f in run.first - anim_frames(take, .12) ..< run.first {
				// What came before a loop's beginning is its end.
				from := f
				if f < 0 {
					if !take.loops {
						continue
					}
					from = max(f + last, 0)
				}
				_, high := anim_lowest_sole(body, take, foot, from)
				_, low := anim_lowest_sole(body, take, foot, from + 1)
				speed = max(speed, (high - low) * take.clip.fps)
			}
			// A loop's last frame is its first again.
			frame := take.loops && run.first == last ? 0 : run.first
			append(events, Anim_Event{.Step, frame, foot.bone, clamp(speed / (FULL_STEP * body.size), 0, 1), foot.slot})
		}
	}
}

@(private = "file")
anim_lands :: proc(body: Anim_Body, take: Anim_Take, events: ^[dynamic]Anim_Event) {
	n, k := len(body.skeleton.bones), len(body.outline)
	top, before: f32
	air := 0
	height: f32
	for f in 0 ..< take.clip.frames {
		world := take.world[f * n:][:n]
		before = height
		height = anim_body_height(body, world)
		low, bone := max(f32), 0
		for p, i in take.skin[f * k:][:k] {
			if h := linalg.dot(p, body.profile.up); h < low {
				low, bone = h, body.outline[i].bone
			}
		}
		if k == 0 {
			for t, i in world {
				if h := linalg.dot(t.translation, body.profile.up); h < low {
					low, bone = h, i
				}
			}
		}
		stands := false
		for runs, i in take.stands {
			for run in runs {
				if f >= run.first && f <= run.last {
					stands, bone = true, body.feet[i].bone
				}
			}
		}
		if !stands && low > take.ground + LAND_CLEAR * body.size {
			top = air > 0 ? max(top, height) : height
			air += 1
			continue
		}
		if air > 0 && top - height > (f32(air) > LAND_LONG * take.clip.fps ? LAND_LONG_DROP : LAND_DROP) * body.size {
			append(events, Anim_Event{.Land, f, bone, clamp((before - height) * take.clip.fps / (FULL_LAND * body.size), 0, 1), ""})
		}
		air = 0
	}
}

// How high a body is: its weight where it has feet to land on, else the bone
// that carries it, which a part that swings down from a hinge does not take
// along.
@(private = "file")
anim_body_height :: proc(body: Anim_Body, world: []Transform) -> f32 {
	height, total: f32
	if len(body.feet) > 0 {
		for m in body.masses {
			height += m.kilos * linalg.dot(model.transform_point(world[m.bone], m.at), body.profile.up)
			total += m.kilos
		}
	}
	return total > 0 ? height / total : linalg.dot(world[body.hips].translation, body.profile.up)
}

@(private = "file")
anim_hits :: proc(body: Anim_Body, take: Anim_Take, events: ^[dynamic]Anim_Event) {
	n, k := len(body.skeleton.bones), len(body.outline)
	frames, fps := take.clip.frames, take.clip.fps
	Hit :: struct {
		frame, bone: int,
		speed:       f32,
		// The hit it goes with.
		with:        int,
	}
	hits := make([dynamic]Hit, context.temp_allocator)
	stop := max(anim_frames(take, HIT_STOP), 1)
	together := max(anim_frames(take, HIT_TOGETHER), 1)
	shakes := anim_frames(take, LAND_SHAKES)

	// A bone is followed by its skin, farthest out where it moves most; one of
	// a model without skin by its joint.
	place :: proc(body: Anim_Body, take: Anim_Take, bone, point, frame: int) -> [3]f32 {
		if point < 0 {
			return take.world[frame * len(body.skeleton.bones) + bone].translation
		}
		return take.skin[frame * len(body.outline) + point]
	}
	speeds := make([]f32, frames - 1, context.temp_allocator)
	before := anim_frames(take, HIT_BEFORE)
	from := 0
	for bone in 0 ..< n {
		to := from
		for to < k && body.outline[to].bone == bone {
			to += 1
		}
		first, after := from, to
		from = to
		if k == 0 {
			first, after = -1, 0
		}
		if first == after || anim_of_a_leg(body, bone, first) {
			continue
		}
		// The move from f to f + 1, by the point that moves most.
		fastest :: proc(body: Anim_Body, take: Anim_Take, bone, first, after, f: int) -> (point: int, step: f32) {
			point = first
			for p in first ..< after {
				if d := linalg.length2(place(body, take, bone, p, f + 1) - place(body, take, bone, p, f)); d > step {
					point, step = p, d
				}
			}
			return point, math.sqrt(step)
		}
		for &v, f in speeds {
			_, step := fastest(body, take, bone, first, after, f)
			v = step * fps
		}
		for f in 1 ..< frames - 2 {
			speed := speeds[f]
			if speed < HIT_SPEED * body.size || speed < HIT_FULL * slice.max(speeds[max(f - before, 0):f]) {
				continue
			}
			point, step := fastest(body, take, bone, first, after, f)
			// Put somewhere else between two frames is no move.
			if linalg.length(place(body, take, bone, point, f) - place(body, take, bone, point, f - 1)) < .25 * step {
				continue
			}
			way := (place(body, take, bone, point, f + 1) - place(body, take, bone, point, f)) / step
			for g in f + 1 ..= min(f + stop, frames - 2) {
				if linalg.dot(place(body, take, bone, point, g + 1) - place(body, take, bone, point, g), way) <= HIT_LEFT * step {
					back: f32
					for b in g ..= min(g + anim_frames(take, HIT_AFTER), frames - 2) {
						back = max(back, linalg.dot(place(body, take, bone, point, b) - place(body, take, bone, point, b + 1), way))
					}
					if back > HIT_BACK * step {
						break
					}
					struck := bone
					for hand in body.hands {
						if anim_below(body.skeleton, bone, hand.bone) {
							struck = hand.bone
						}
					}
					append(&hits, Hit{g, struck, speed, len(hits)})
					break
				}
			}
		}
	}

	// Everything on an arm stops with its hand, and a body with all it has:
	// what hangs together is one hit, where it was fastest.
	root :: proc(hits: []Hit, i: int) -> int {
		r := i
		for hits[r].with != r {
			r = hits[r].with
		}
		return r
	}
	for a, i in hits {
		for b, j in hits[:i] {
			if abs(a.frame - b.frame) <= together && (anim_below(body.skeleton, a.bone, b.bone) || anim_below(body.skeleton, b.bone, a.bone)) {
				x, y := root(hits[:], i), root(hits[:], j)
				if hits[x].speed < hits[y].speed {
					x, y = y, x
				}
				hits[y].with = x
			}
		}
	}
	outer: for h, i in hits {
		if h.with != i {
			continue
		}
		for e in events {
			if e.kind == .Land && abs(e.frame - h.frame) <= shakes {
				continue outer
			}
		}
		append(events, Anim_Event{.Hit, h.frame, h.bone, clamp(h.speed / (FULL_HIT * body.size), 0, 1), ""})
	}
}

// Whether a bone is part of a leg, or a foot hung beside one (a rig that moves
// its feet by bones of their own). first is its first point of the outline.
@(private = "file")
anim_of_a_leg :: proc(body: Anim_Body, bone, first: int) -> bool {
	for hand in body.hands {
		if anim_below(body.skeleton, bone, hand.chain[0]) {
			return false
		}
	}
	for foot in body.feet {
		if anim_below(body.skeleton, bone, foot.chain[0]) {
			return true
		}
	}
	if len(body.feet) == 0 || first < 0 {
		return false
	}
	for p in body.outline[first:] {
		if p.bone != bone {
			break
		}
		if linalg.dot(p.rest, body.profile.up) - body.ground < FOOT_LOW * body.profile.height {
			return true
		}
	}
	return false
}

// How many of a clip's frames a time is.
@(private = "file")
anim_frames :: proc(take: Anim_Take, seconds: f32) -> int {
	return int(math.round(seconds * take.clip.fps))
}
