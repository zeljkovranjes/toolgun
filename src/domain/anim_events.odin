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
	// How fast a hit came, and how fast one comes at least in this clip, both
	// in sizes of the body a second; 0 for what is no hit.
	speed:    f32,
	least:    f32,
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

// A body comes down on itself, its feet on the ground all the time, when skin
// that was this far up (shares of its size) touches the ground and the body
// falls this fast (sizes a second): one that lies down slowly is not heard.
@(private = "file")
FALL_FROM :: f32(.15)
@(private = "file")
FALL_SPEED :: f32(.5)

// Seconds within which the feet of a body that lands come down.
@(private = "file")
LAND_FEET :: f32(.15)

// Nothing touches while the lowest skin is this far above the ground.
@(private = "file")
LAND_CLEAR :: f32(.03)

// The slowest move that is heard when it stops, the share of it that may be
// left after, and the seconds it may take to stop: an arm that swings slows
// down for longer.
@(private = "file")
HIT_SPEED :: f32(3)
// How many times as fast it is then as where it is slow in this clip (the
// slowest quarter of its frames): a dance is quick all the time.
@(private = "file")
HIT_USUAL :: f32(5)
@(private = "file")
HIT_LEFT :: f32(.3)
@(private = "file")
HIT_STOP :: f32(.05)

// One slower than that, but not by more than this share, is told of.
@(private = "file")
HIT_NEAR :: f32(.6)

// A body that is thrown back by this share of its size in HIT_BEFORE staggers:
// what whips and stops on it then strikes nothing.
@(private = "file")
HIT_THROWN :: f32(.02)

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

// The least share of how fast its skin moves that the bone itself does: the flank
// over a leg is drawn along by it, and strikes nothing when the leg stops.
@(private = "file")
HIT_OWN :: f32(.5)

// A bone whose skin rests this close to the ground (a share of the body's
// height) is a foot, where there are feet, whatever it hangs on.
@(private = "file")
FOOT_LOW :: f32(.03)

// A foot comes down when its sole falls by STEP_LIFT to a low point within
// STEP_NEAR of the ground: a run's feet may never stand still. It is down
// within STEP_TOUCH of that point. All are shares of the body's size.
@(private = "file")
STEP_LIFT :: f32(.03)
// At least this share of how high it goes in the clip: a paw that settles has
// not been up again.
@(private = "file")
STEP_RISE :: f32(.25)
@(private = "file")
STEP_NEAR :: f32(.04)
@(private = "file")
STEP_TOUCH :: f32(.02)
@(private = "file")
STEP_BEFORE :: f32(.3)

// A foot that goes by low on its way forward moves against the ground by more
// than this many sizes a second, or half the ground's own speed.
@(private = "file")
STEP_DRIFT :: f32(1.5)

// A low point of a sole.
@(private = "file")
Anim_Low :: struct {
	foot:   int,
	// The frame it is down, and how far it fell.
	frame:  int,
	drop:   f32,
	// How it moves along the ground while it is down.
	moves:  [3]f32,
	// It stands there as well, which is a step already.
	stands: bool,
}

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

// Every step, landing and hit of a clip, in its order. near gets what would be a
// hit if it were a little faster.
anim_events :: proc(body: Anim_Body, take: Anim_Take, allocator := context.allocator, near: ^[dynamic]Anim_Event = nil) -> []Anim_Event {
	events := make([dynamic]Anim_Event, allocator)
	if take.clip.frames < 3 || body.size <= 0 {
		return events[:]
	}
	anim_steps(body, take, &events)
	anim_lands(body, take, &events)
	anim_falls(body, take, &events)
	anim_hits(body, take, &events, near)
	slice.stable_sort_by(events[:], proc(a, b: Anim_Event) -> bool {return a.frame < b.frame})
	return events[:]
}

@(private = "file")
anim_steps :: proc(body: Anim_Body, take: Anim_Take, events: ^[dynamic]Anim_Event) {
	last := take.clip.frames - 1
	all := make([]f32, take.clip.frames * len(body.feet), context.temp_allocator)
	lows := make([dynamic]Anim_Low, context.temp_allocator)
	downs := make([][dynamic]int, len(body.feet), context.temp_allocator)
	for found, i in body.feet {
		foot := found
		apart: bool
		foot.soles, apart = anim_soles(body, found)
		heights := all[i * take.clip.frames:][:take.clip.frames]
		own := max(f32)
		for &h, f in heights {
			_, h = anim_lowest_sole(body, take, foot, f)
			own = min(own, h)
		}
		down := &downs[i]
		down^ = make([dynamic]int, context.temp_allocator)
		// The bone a stand is seen by is not the one that stands where the foot
		// hangs apart.
		runs := apart ? nil : take.stands[i]
		for run in runs {
			if run.first == 0 && (!take.loops || runs[len(runs) - 1].last >= last - max(anim_frames(take, SEAM_GAP), 1)) {
				// It stood before the clip began.
				continue
			}
			// It may have been still without having been up.
			top := heights[run.first]
			for f in run.first - anim_frames(take, STEP_BEFORE) ..< run.first {
				if f >= 0 || take.loops {
					top = max(top, heights[f < 0 ? max(f + last, 0) : f])
				}
			}
			if top - heights[run.first] > STEP_TOUCH * body.size {
				append(down, run.first)
			}
		}

		// The sole's rest is above the ground where a rig has its foot apart.
		rest := f32(0)
		for sole, k in foot.soles {
			h := linalg.dot(body.outline[sole].rest, body.profile.up) - body.ground
			rest = k == 0 ? h : min(rest, h)
		}
		floor := take.ground + rest
		if abs(own - floor) < .1 * body.size {
			floor = own
		}
		anim_low_points(body, take, foot, i, heights, floor, down[:], &lows)
	}
	anim_drop_passes(body, take, &lows)
	for low in lows {
		if !low.stands {
			append(&downs[low.foot], low.frame)
		}
	}
	for down, i in downs {
		foot := body.feet[i]
		heights := all[i * take.clip.frames:][:take.clip.frames]
		for f in down {
			speed: f32
			for g in f - anim_frames(take, .12) ..< f {
				if g < 0 && !take.loops {
					continue
				}
				// What came before a loop's beginning is its end.
				from := g < 0 ? max(g + last, 0) : g
				speed = max(speed, (heights[from] - heights[from + 1]) * take.clip.fps)
			}
			// A loop's last frame is its first again.
			frame := take.loops && f == last ? 0 : f
			append(events, Anim_Event{kind = .Step, frame = frame, bone = foot.bone, strength = clamp(speed / (FULL_STEP * body.size), 0, 1), slot = foot.slot})
		}
	}
}

// Adds the low points of a sole near the floor; down has the frames it is
// known to stand from. A loop is gone round once, from where the sole is
// highest.
@(private = "file")
anim_low_points :: proc(body: Anim_Body, take: Anim_Take, foot: Anim_Foot, index: int, heights: []f32, floor: f32, down: []int, lows: ^[dynamic]Anim_Low) {
	last := take.clip.frames - 1
	start := 0
	if take.loops {
		for h, f in heights[:last] {
			if h > heights[start] {
				start = f
			}
		}
	}
	lift := max(STEP_LIFT * body.size, STEP_RISE * (slice.max(heights) - slice.min(heights)))
	top, low := start, start
	falls := false
	for k in start ..= start + last {
		f := take.loops ? k % last : k
		h := heights[f]
		at :: proc(take: Anim_Take, heights: []f32, k: int) -> f32 {
			return heights[take.loops ? k % (take.clip.frames - 1) : k]
		}
		if !falls {
			if h > at(take, heights, top) {
				top = k
			}
			if h < at(take, heights, top) - lift {
				falls, low = true, k
			}
		}
		if falls && h < at(take, heights, low) {
			low = k
		}
		if falls && (h > at(take, heights, low) + lift || k == start + last) {
			bottom := at(take, heights, low)
			if bottom - floor < STEP_NEAR * body.size {
				touch := top
				for at(take, heights, touch) > bottom + STEP_TOUCH * body.size {
					touch += 1
				}
				stands := false
				for d in down {
					// Its own stand, wherever in the stride that was seen.
					round := take.loops && d < top ? d + last : d
					stands ||= round > top && round < k
				}
				after := touch + 1
				for after < k && at(take, heights, after) < bottom + STEP_TOUCH * body.size {
					after += 1
				}
				after = take.loops ? after : min(after, last)
				moves: [3]f32
				if after > touch {
					from, to := take.loops ? touch % last : touch, take.loops ? after % last : after
					sole, _ := anim_lowest_sole(body, take, foot, from)
					d := anim_sole(body, take, foot, to, sole) - anim_sole(body, take, foot, from, sole)
					up := body.profile.up
					moves = (d - up * linalg.dot(d, up)) * take.clip.fps / f32(after - touch)
				}
				append(lows, Anim_Low{index, take.loops ? touch % last : touch, at(take, heights, top) - bottom, moves, stands})
			}
			falls, top = false, k
		}
	}
}

// Takes out the low points where a foot only goes by. What stands moves as the
// ground does, which is still or runs back under a clip that runs in place:
// most of what comes down hard agrees on which.
@(private = "file")
anim_drop_passes :: proc(body: Anim_Body, take: Anim_Take, lows: ^[dynamic]Anim_Low) {
	with :: proc(body: Anim_Body, moves, ground: [3]f32) -> bool {
		return linalg.length(moves - ground) < max(STEP_DRIFT * body.size, .5 * linalg.length(ground))
	}
	votes :: proc(body: Anim_Body, lows: []Anim_Low, ground: [3]f32) -> (sum: f32) {
		for low in lows {
			sum += with(body, low.moves, ground) ? low.drop : 0
		}
		return
	}
	ground: [3]f32
	most := votes(body, lows[:], ground)
	for low in lows {
		if v := votes(body, lows[:], low.moves); v > most {
			ground, most = low.moves, v
		}
	}
	kept := 0
	for low in lows {
		if with(body, low.moves, ground) {
			lows[kept] = low
			kept += 1
		}
	}
	resize(lows, kept)
}

@(private = "file")
anim_lands :: proc(body: Anim_Body, take: Anim_Take, events: ^[dynamic]Anim_Event) {
	n, k := len(body.skeleton.bones), len(body.outline)
	top, before: f32
	air := 0
	height: f32
	known := len(events)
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
			append(events, Anim_Event{kind = .Land, frame = f, bone = bone, strength = clamp((before - height) * take.clip.fps / (FULL_LAND * body.size), 0, 1)})
		}
		air = 0
	}
	// Down on one foot alone is a stride of a run, which the step says.
	soon := anim_frames(take, LAND_FEET)
	kept := known
	for land in events[known:] {
		feet := 0
		for e in events[:known] {
			feet += int(abs(e.frame - land.frame) <= soon)
		}
		if feet != 1 || len(body.feet) < 2 {
			events[kept] = land
			kept += 1
		}
	}
	resize(events, kept)
}

// A body whose legs give way lands too, though its feet never left the ground.
@(private = "file")
anim_falls :: proc(body: Anim_Body, take: Anim_Take, events: ^[dynamic]Anim_Event) {
	n, k := len(body.skeleton.bones), len(body.outline)
	if len(body.feet) == 0 || k == 0 {
		return
	}
	// The skin that is off the ground as it stands, up from the feet: knees and
	// shins too, as a body comes down on those.
	high := make([dynamic]int, context.temp_allocator)
	outer: for p, i in body.outline {
		for hand in body.hands {
			if anim_below(body.skeleton, p.bone, hand.chain[0]) {
				continue outer
			}
		}
		if linalg.dot(p.rest, body.profile.up) - body.ground > FALL_FROM * body.size {
			append(&high, i)
		}
	}
	if len(high) == 0 {
		return
	}
	known := len(events)
	shakes, moment := anim_frames(take, LAND_SHAKES), max(anim_frames(take, .1), 1)
	up := false
	top: f32
	for f in 0 ..< take.clip.frames {
		height := anim_body_height(body, take.world[f * n:][:n])
		low, bone := max(f32), 0
		for i in high {
			if h := linalg.dot(take.skin[f * k + i], body.profile.up); h < low {
				low, bone = h, body.outline[i].bone
			}
		}
		if low > take.ground + FALL_FROM * body.size {
			top = up ? max(top, height) : height
			up = true
		}
		if !up || low > take.ground + LAND_CLEAR * body.size {
			continue
		}
		up = false
		from := max(f - moment, 0)
		speed := f32(0)
		if f > from {
			speed = (anim_body_height(body, take.world[from * n:][:n]) - height) * take.clip.fps / f32(f - from)
		}
		heard := speed < FALL_SPEED * body.size || top - height < LAND_DROP * body.size
		for e in events[:known] {
			heard ||= e.kind == .Land && abs(e.frame - f) <= shakes
		}
		if !heard {
			append(events, Anim_Event{kind = .Land, frame = f, bone = bone, strength = clamp(speed / (FULL_LAND * body.size), 0, 1)})
		}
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
anim_hits :: proc(body: Anim_Body, take: Anim_Take, events, near: ^[dynamic]Anim_Event) {
	n, k := len(body.skeleton.bones), len(body.outline)
	frames, fps := take.clip.frames, take.clip.fps
	Hit :: struct {
		frame, bone:  int,
		speed, least: f32,
	}
	hits := make([dynamic]Hit, context.temp_allocator)
	slower := make([dynamic]Hit, context.temp_allocator)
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
	rest := make([]Transform, n, context.temp_allocator)
	model.rest_world(body.skeleton, rest)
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
		slow := slice.clone(speeds, context.temp_allocator)
		slice.sort(slow)
		least := max(HIT_SPEED * body.size, HIT_USUAL * slow[len(slow) / 4])
		for f in 1 ..< frames - 2 {
			speed := speeds[f]
			if speed < HIT_NEAR * least || speed < HIT_FULL * slice.max(speeds[max(f - before, 0):f]) {
				continue
			}
			point, step := fastest(body, take, bone, first, after, f)
			// Put somewhere else between two frames is no move.
			if linalg.length(place(body, take, bone, point, f) - place(body, take, bone, point, f - 1)) < .25 * step {
				continue
			}
			if point >= 0 {
				at := model.transform_point(model.transform_inverse(rest[bone]), body.outline[point].rest)
				if linalg.length(model.transform_point(take.world[(f + 1) * n + bone], at) - model.transform_point(take.world[f * n + bone], at)) < HIT_OWN * step {
					continue
				}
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
					// An arm strikes with its hand.
					struck := bone
					for hand in body.hands {
						if anim_below(body.skeleton, bone, hand.chain[0]) {
							struck = hand.bone
						}
					}
					// What went another way than the body strikes all the same.
					went := place(body, take, bone, point, g) - place(body, take, bone, point, max(g - before, 0))
					if linalg.dot(went, body.profile.forward) > -.5 * linalg.length(went) || !anim_thrown_back(body, take, g) {
						append(speed < least ? &slower : &hits, Hit{g, struck, speed, least})
					}
					break
				}
			}
		}
	}

	// A blow stops the whole body a little: what stops together is one hit, at
	// the part that was fastest.
	faster :: proc(a, b: Hit) -> bool {return a.speed > b.speed}
	slice.sort_by(hits[:], faster)
	known := len(events)
	outer: for h in hits {
		for e, i in events {
			if e.kind == .Land && abs(e.frame - h.frame) <= shakes || i >= known && abs(e.frame - h.frame) <= together {
				continue outer
			}
		}
		append(events, hit_event(body, h))
	}
	if near == nil {
		return
	}
	slice.sort_by(slower[:], faster)
	first := len(near)
	next: for h in slower {
		for list in ([2][]Anim_Event{events[:], near[first:]}) {
			for e in list {
				if e.kind != .Step && abs(e.frame - h.frame) <= shakes {
					continue next
				}
			}
		}
		append(near, hit_event(body, h))
	}
	slice.stable_sort_by(near[first:], proc(a, b: Anim_Event) -> bool {return a.frame < b.frame})

	hit_event :: proc(body: Anim_Body, h: Hit) -> Anim_Event {
		return {kind = .Hit, frame = h.frame, bone = h.bone, strength = clamp(h.speed / (FULL_HIT * body.size), 0, 1), speed = h.speed / body.size, least = h.least / body.size}
	}
}

// Whether the whole body is on its way back as a part of it stops.
@(private = "file")
anim_thrown_back :: proc(body: Anim_Body, take: Anim_Take, frame: int) -> bool {
	if len(body.feet) == 0 {
		return false
	}
	n := len(body.skeleton.bones)
	from := max(frame - anim_frames(take, HIT_BEFORE), 0)
	moved := take.world[frame * n + body.hips].translation - take.world[from * n + body.hips].translation
	return linalg.dot(moved, body.profile.forward) < -HIT_THROWN * body.size
}

// Whether a bone is part of a leg, or a foot hung beside one (a rig that moves
// its feet by bones of their own). first is its first point of the outline.
@(private = "file")
anim_of_a_leg :: proc(body: Anim_Body, bone, first: int) -> bool {
	for foot in body.feet {
		if anim_below(body.skeleton, bone, foot.chain[0]) {
			return true
		}
	}
	return anim_foot_apart(body, bone, first)
}

// Whether a bone is on no limb and yet stands on the ground at rest.
@(private = "file")
anim_foot_apart :: proc(body: Anim_Body, bone, first: int) -> bool {
	if len(body.feet) == 0 || first < 0 {
		return false
	}
	for ends in ([2][]Anim_Foot{body.feet, body.hands}) {
		for end in ends {
			if anim_below(body.skeleton, bone, end.chain[0]) {
				return false
			}
		}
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

// The skin a foot stands on: what hangs on its leg, or the feet hung apart
// that rest nearest to it, when the rig has such.
@(private = "file")
anim_soles :: proc(body: Anim_Body, foot: Anim_Foot) -> (soles: []int, apart: bool) {
	if len(foot.soles) == 0 {
		return foot.soles, false
	}
	up := body.profile.up
	flat :: proc(body: Anim_Body, foot: Anim_Foot, p, up: [3]f32) -> f32 {
		near := max(f32)
		for sole in foot.soles {
			d := p - body.outline[sole].rest
			near = min(near, linalg.length(d - up * linalg.dot(d, up)))
		}
		return near
	}
	list := make([dynamic]int, context.temp_allocator)
	first := 0
	for p, i in body.outline {
		if p.bone != body.outline[first].bone {
			first = i
		}
		if linalg.dot(p.rest, up) - body.ground > FOOT_LOW * body.profile.height || !anim_foot_apart(body, p.bone, first) {
			continue
		}
		nearest := true
		own := flat(body, foot, p.rest, up)
		for other in body.feet {
			nearest &&= other.bone == foot.bone || len(other.soles) == 0 || flat(body, other, p.rest, up) >= own
		}
		if nearest {
			append(&list, i)
		}
	}
	return len(list) > 0 ? list[:] : foot.soles, len(list) > 0
}

// How many of a clip's frames a time is.
@(private = "file")
anim_frames :: proc(take: Anim_Take, seconds: f32) -> int {
	return int(math.round(seconds * take.clip.fps))
}
