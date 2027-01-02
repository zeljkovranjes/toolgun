package domain

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"

// Whether a body could move as a clip moves it. What touches the ground can
// only push, and hold sideways as far as it grips; off the ground the whole
// falls at 9.81 m/s2 and keeps the spin it left with. For every frame the
// pushes are looked for that give the body the acceleration and the turning it
// shows. What they cannot give is what it lacks, in parts of its own weight.

ANIM_GRAVITY :: f32(9.81)

// How hard what stands holds sideways, over how hard it is pressed down: a
// sole, a paw or a claw on a floor that is not smooth.
ANIM_GRIP :: f32(1)

// A weight carried: a place in a bone's own space.
Anim_Load :: struct {
	bone:  int,
	at:    [3]f32,
	kilos: f32,
}

// A place where the body presses on the ground.
Anim_Touch :: struct {
	at:   [3]f32,
	bone: int,
	// Whose end it is on: one of Anim_Body.feet, then of its hands; -1 for the
	// body itself.
	limb: int,
}

// A time with nothing on the ground.
Anim_Flight :: struct {
	first, last: int,
	// How far its fall is from 9.81 m/s2 where it is farthest off, and the
	// same for its spin: what the change of it does to skin at the body's size.
	off:         f32,
	spin:        f32,
	frame:       f32,
	// Both are too little to be seen in so short a time.
	slight:      bool,
}

// Everything frame by frame is in model space and as long as the clip, for a
// window to draw.
Anim_Weigh_Report :: struct {
	clip:       string,
	// Why the clip was not weighed; "" when it was.
	skipped:    string,
	// The body and what it carries.
	kilos:      f32,
	centre:     [][3]f32,
	// The point of the ground that weight and motion press on together.
	pressed:    [][3]f32,
	// What it stands on.
	support:    [][]Anim_Touch,
	// Body weights the ground cannot give, over the moment around each frame;
	// 0 in the air.
	lack:       []f32,
	// How far the pressed point is inside what it stands on, under 0 outside.
	inside:     []f32,
	air:        []bool,
	flights:    []Anim_Flight,
	// Over the frames something stands.
	lack_median, lack_p95: f32,
	frames_short: int,
	findings:   []Anim_Finding,
}

// Shares of Anim_Body.size, or of the speed a body of that size falls with
// (the root of g times size), by which a walk, too, is slow or quick.
@(private = "file")
NEAR :: f32(.03)
@(private = "file")
STILL :: f32(.15)
// Skin this close above a foot's lowest stands with it.
@(private = "file")
SOLE_DEEP :: f32(.02)
// A turning is counted at this arm: about from the middle of a body to the
// edge of its stand.
@(private = "file")
ARM :: f32(1. / 3)
// Seconds each side of a frame its speed and push are read from, over the
// root of size over g: a tenth of a second for a person. Anything a body does
// with its whole weight is slower, and a millimetre of trembling in a capture,
// a third of its weight from one frame to the next, is gone.
@(private = "file")
SMOOTH :: f32(.33)
// Seconds each side of a frame a lack is summed over, over the same root: half
// a second for a person, who has begun to fall by then.
@(private = "file")
TIPS :: f32(1.6)
// Frames without touch that make a flight.
@(private = "file")
FLIGHT :: 3
// A fall that is wrong for a moment only puts the body wrong by a little. Less
// than this share of its size over the whole flight is not seen.
@(private = "file")
UNSEEN :: f32(.05)
// The hardest push along its way that is put back into a step, over how hard the
// foot is pressed down: about what a runner's is.
@(private = "file")
BRAKES :: f32(.5)
// How hard a body may seem to gain speed in a loop that travels, in parts of g:
// it leans by as many parts of its height.
@(private = "file")
LEANS :: f32(.35)
// Under a clip that walks in place the feet are laid by eye: one that goes
// with the ground but for this share of its speed stands.
@(private = "file")
BELT_SHARE :: f32(.35)
// Directions the edge of what stands is looked for in.
@(private = "file")
EDGES :: 32

// A clip that comes round goes on from its end at its beginning: the frames
// of one round, and how far a round carries the body. No round: 0 frames.
Anim_Round :: struct {
	frames: int,
	travel: [3]f32,
}

// Where the whole weight is and what moves it, in metres, seconds and kilos.
Anim_Motion :: struct {
	kilos:   f32,
	centre:  [][3]f32,
	// Its acceleration.
	pull:    [][3]f32,
	// The body's spin about its centre, and the rate at which it changes.
	spin:    [][3]f32,
	turn:    [][3]f32,
	// How hard it is to turn, about the model's axes.
	inertia: []matrix[3, 3]f32,
}

anim_round :: proc(body: Anim_Body, take: Anim_Take) -> (round: Anim_Round) {
	frames, n := take.clip.frames, len(body.skeleton.bones)
	if !take.loops || frames < 8 {
		return
	}
	// A file may end on its first pose again, or one frame before it.
	gap, step: f32
	for b in 0 ..< n {
		from := [3]quaternion128{take.world[b].rotation, take.world[n + b].rotation, take.world[(frames - 1) * n + b].rotation}
		gap += rotation_degrees(from[0], from[2])
		step += rotation_degrees(from[0], from[1])
	}
	hips := [2][3]f32{take.world[body.hips].translation, take.world[(frames - 1) * n + body.hips].translation}
	round.travel = hips[1] - hips[0]
	round.frames = frames - 1
	if gap > .5 * step {
		round.frames = frames
		round.travel *= f32(frames) / f32(frames - 1)
	}
	round.travel -= body.profile.up * linalg.dot(round.travel, body.profile.up)
	return
}

// The body's masses with the loads among them.
anim_carried_masses :: proc(body: Anim_Body, loads: []Anim_Load, allocator := context.allocator) -> (masses: []Anim_Mass, kilos: f32) {
	all := make([]Anim_Mass, len(body.masses) + len(loads), allocator)
	copy(all, body.masses)
	for l, i in loads {
		all[len(body.masses) + i] = {l.bone, l.at, l.kilos}
	}
	for m in all {
		kilos += m.kilos
	}
	return all, kilos
}

// The middle of the skin at the end of a limb, where a hand has what it
// carries: of every bone from the held one on.
anim_palm :: proc(body: Anim_Body, bone: int) -> (at: [3]f32) {
	rest := make([]Transform, len(body.skeleton.bones), context.temp_allocator)
	model.rest_world(body.skeleton, rest)
	sum: [3]f32
	count := 0
	for p in body.outline {
		if anim_below(body.skeleton, p.bone, bone) {
			sum += p.rest
			count += 1
		}
	}
	if count == 0 {
		return
	}
	return model.transform_point(model.transform_inverse(rest[bone]), sum / f32(count))
}

// Reads the motion off poses by laying a parabola through each weight's path
// around a frame. A parabola is what a fall is, so this smoothing leaves one
// as it was. Around a flight (from, to) it does not look past its ends.
anim_motion :: proc(body: Anim_Body, masses: []Anim_Mass, kilos: f32, world: []Transform, frames: int, fps: f32, round: Anim_Round, flights: []Anim_Flight, allocator := context.allocator) -> (motion: Anim_Motion) {
	n := len(body.skeleton.bones)
	motion.kilos = kilos
	motion.centre = make([][3]f32, frames, allocator)
	motion.pull = make([][3]f32, frames, allocator)
	motion.spin = make([][3]f32, frames, allocator)
	motion.turn = make([][3]f32, frames, allocator)
	motion.inertia = make([]matrix[3, 3]f32, frames, allocator)
	count := len(masses)
	path := make([][3]f32, frames * count, context.temp_allocator)
	for f in 0 ..< frames {
		for m, i in masses {
			path[f * count + i] = model.transform_point(world[f * n + m.bone], m.at) * body.meters
		}
	}
	size := body.size * body.meters
	wide := max(int(math.round(SMOOTH * math.sqrt(size / ANIM_GRAVITY) * fps)), 2)
	travel := round.travel * body.meters
	weights := make([][3]f32, 2 * wide + 1, context.temp_allocator)
	speed := make([][3]f32, count, context.temp_allocator)
	push := make([][3]f32, count, context.temp_allocator)
	for f in 0 ..< frames {
		low, high := f - wide, f + wide
		if round.frames == 0 || 2 * wide + 1 > round.frames {
			// As many frames at the ends, from one side.
			low, high = max(low, 0), min(high, frames - 1)
			if low == 0 {
				high = min(2 * wide, frames - 1)
			} else if high == frames - 1 {
				low = max(frames - 1 - 2 * wide, 0)
			}
		}
		for flight in flights {
			if f >= flight.first && f <= flight.last {
				low, high = max(f - wide, flight.first), min(f + wide, flight.last)
				if high - low < 2 {
					low, high = flight.first, flight.last
				}
			}
		}
		fit := weights[:high - low + 1]
		parabola(low - f, 1 / fps, fit)
		for i in 0 ..< count {
			v, a: [3]f32
			for w, k in fit {
				j := low + k
				p: [3]f32
				switch {
				case j < 0:
					p = path[(j + round.frames) * count + i] - travel
				case j >= frames:
					p = path[(j - round.frames) * count + i] + travel
				case:
					p = path[j * count + i]
				}
				v += p * w.y
				a += p * w.z
			}
			speed[i], push[i] = v, a
		}
		centre, moving, pull: [3]f32
		for m, i in masses {
			share := m.kilos / kilos
			centre += path[f * count + i] * share
			moving += speed[i] * share
			pull += push[i] * share
		}
		spin, turn: [3]f32
		inertia: matrix[3, 3]f32
		for m, i in masses {
			r := path[f * count + i] - centre
			spin += m.kilos * linalg.cross(r, speed[i] - moving)
			turn += m.kilos * linalg.cross(r, push[i])
			round_about := linalg.dot(r, r)
			for x in 0 ..< 3 {
				for y in 0 ..< 3 {
					inertia[x, y] += m.kilos * ((x == y ? round_about : 0) - r[x] * r[y])
				}
			}
		}
		motion.centre[f], motion.pull[f], motion.spin[f], motion.turn[f], motion.inertia[f] = centre, pull, spin, turn, inertia
	}
	return
}

// What each of a row of samples, first frames from the one asked about, counts
// for in the value, the slope and the bend of the parabola nearest to them.
@(private = "file")
parabola :: proc(first: int, dt: f32, out: [][3]f32) {
	s: [5]f64
	for _, i in out {
		t, power := f64(first + i), f64(1)
		for &sum in s {
			sum += power
			power *= t
		}
	}
	m := matrix[3, 3]f64{
		s[0], s[1], s[2],
		s[1], s[2], s[3],
		s[2], s[3], s[4],
	}
	inverse := linalg.inverse(m)
	for &w, i in out {
		t := f64(first + i)
		c := inverse * [3]f64{1, t, t * t}
		w = {f32(c.x), f32(c.y / f64(dt)), f32(2 * c.z / f64(dt * dt))}
	}
}

// The places the body presses on the ground with, frame by frame: its feet
// where they stand, then any skin near the ground that lies still against it.
// Nil in the air.
@(private = "file")
anim_find_support :: proc(body: Anim_Body, take: Anim_Take, allocator := context.allocator) -> [][]Anim_Touch {
	up := body.profile.up
	frames, k := take.clip.frames, len(body.outline)
	fps := take.clip.fps
	support := make([][]Anim_Touch, frames, allocator)
	owner := anim_owners(body, context.temp_allocator)
	quick := STILL * math.sqrt(ANIM_GRAVITY * body.size / body.meters)
	along := max(quick, BELT_SHARE * linalg.length(take.belt))
	moment := max(int(math.round(.05 * fps)), 1)

	// Still: it lies there. Near: it only passes, but so low that it bears
	// where nothing else does.
	still := make([]bool, frames * k, context.temp_allocator)
	near := make([]bool, frames * k, context.temp_allocator)
	mask := make([]bool, frames, context.temp_allocator)
	for i in 0 ..< k {
		for f in 0 ..< frames {
			mask[f] = false
			if linalg.dot(take.skin[f * k + i], up) - take.ground > NEAR * body.size {
				continue
			}
			a, b := max(f - 1, 0), min(f + 1, frames - 1)
			v := (take.skin[b * k + i] - take.skin[a * k + i]) * fps / f32(b - a) - take.belt
			rise := linalg.dot(v, up)
			near[f * k + i] = abs(rise) < quick
			mask[f] = near[f * k + i] && linalg.length(v) < along
		}
		for run in mask_intervals(mask, moment, moment, context.temp_allocator) {
			for f in run.first ..= run.last {
				still[f * k + i] = true
			}
		}
	}
	all := make([dynamic]Anim_Touch, context.temp_allocator)
	for f in 0 ..< frames {
		clear(&all)
		for foot, i in body.feet {
			stands := false
			for run in take.stands[i] {
				stands ||= f >= run.first && f <= run.last
			}
			if !stands {
				continue
			}
			_, low := anim_lowest_sole(body, take, foot, f)
			// One held still in the air bears nothing.
			if low - take.ground > 2 * NEAR * body.size && !take.rule.uneven {
				continue
			}
			for s in 0 ..< len(foot.soles) {
				at := anim_sole(body, take, foot, f, s)
				if linalg.dot(at, up) <= low + SOLE_DEEP * body.size {
					append(&all, Anim_Touch{at, foot.bone, i})
				}
			}
		}
		for i in 0 ..< k {
			if still[f * k + i] {
				append(&all, Anim_Touch{take.skin[f * k + i], body.outline[i].bone, owner[body.outline[i].bone]})
			}
		}
		if len(all) == 0 {
			for i in 0 ..< k {
				if near[f * k + i] {
					append(&all, Anim_Touch{take.skin[f * k + i], body.outline[i].bone, owner[body.outline[i].bone]})
				}
			}
		}
		support[f] = outermost(body, all[:], allocator)
	}
	return support
}

// The limb each bone is the end of (from its held bone on), as Anim_Touch has it.
anim_owners :: proc(body: Anim_Body, allocator := context.allocator) -> []int {
	owner := make([]int, len(body.skeleton.bones), allocator)
	for &o, b in owner {
		o = -1
		for foot, i in body.feet {
			if anim_below(body.skeleton, b, foot.bone) {
				o = i
			}
		}
		for hand, i in body.hands {
			if o < 0 && anim_below(body.skeleton, b, hand.bone) {
				o = len(body.feet) + i
			}
		}
	}
	return owner
}

// The two directions along the ground.
anim_ground_axes :: proc(body: Anim_Body) -> (a, b: [3]f32) {
	a = body.profile.forward - body.profile.up * linalg.dot(body.profile.forward, body.profile.up)
	a = linalg.normalize(a)
	return a, linalg.cross(body.profile.up, a)
}

// The touches that are the corners of what it stands on, one of each limb at
// least: those between them carry nothing the corners could not.
@(private = "file")
outermost :: proc(body: Anim_Body, all: []Anim_Touch, allocator := context.allocator) -> []Anim_Touch {
	if len(all) == 0 {
		return nil
	}
	a, b := anim_ground_axes(body)
	kept := make([dynamic]int, context.temp_allocator)
	WAYS :: 12
	for s in 0 ..< WAYS {
		sin, cos := math.sincos(f32(s) * math.TAU / WAYS)
		way := a * cos + b * sin
		best, far := 0, min(f32)
		for t, i in all {
			if d := linalg.dot(t.at, way); d > far {
				best, far = i, d
			}
		}
		if !slice.contains(kept[:], best) {
			append(&kept, best)
		}
	}
	for t, i in all {
		known := false
		for k in kept {
			known ||= all[k].limb == t.limb
		}
		if !known {
			append(&kept, i)
		}
	}
	out := make([]Anim_Touch, len(kept), allocator)
	for k, i in kept {
		out[i] = all[k]
	}
	return out
}

// How far a point is inside what stands, over the ground; under 0 outside.
anim_inside :: proc(body: Anim_Body, touches: []Anim_Touch, at: [3]f32) -> (inside: f32) {
	a, b := anim_ground_axes(body)
	inside = max(f32)
	for s in 0 ..< EDGES {
		sin, cos := math.sincos(f32(s) * math.TAU / EDGES)
		way := a * cos + b * sin
		edge := min(f32)
		for t in touches {
			edge = max(edge, linalg.dot(t.at, way))
		}
		inside = min(inside, edge - linalg.dot(at, way))
	}
	return
}

// Pushes looked for at each touch, round the cone its grip gives.
@(private = "file")
RAYS :: 6

// The weight is borne first and the turning stopped with what is left: else a
// body that leans past its feet would be pushed aside a little, which hides
// how far it leans.
@(private = "file")
BORNE_FIRST :: 10

// The least of |a x - b| with no part of x under 0 (Lawson and Hanson), and
// what is left. A little of x itself counts, so that among many touches the
// answer is one.
@(private = "file")
least_pushes :: proc(a: [][6]f64, b: [6]f64) -> (left: [6]f64) {
	MOST :: 24
	RIDGE :: 1e-6
	x := make([]f64, len(a), context.temp_allocator)
	used: [MOST]int
	count := 0
	dot6 :: proc(a, b: [6]f64) -> (sum: f64) {
		for v, i in a {
			sum += v * b[i]
		}
		return
	}
	left = b
	for _ in 0 ..< 3 * len(a) {
		best, most := -1, 1e-9
		for column, i in a {
			if slice.contains(used[:count], i) {
				continue
			}
			if gain := dot6(column, left); gain > most {
				best, most = i, gain
			}
		}
		if best < 0 || count == MOST {
			break
		}
		used[count] = best
		count += 1
		for count > 0 {
			// The best with these alone; none of them may come out pulling.
			g: [MOST][MOST]f64
			y: [MOST]f64
			for i in 0 ..< count {
				for j in 0 ..= i {
					v := dot6(a[used[i]], a[used[j]]) + (i == j ? RIDGE : 0)
					for m in 0 ..< j {
						v -= g[i][m] * g[j][m]
					}
					g[i][j] = i == j ? math.sqrt(max(v, 1e-15)) : v / g[j][j]
				}
				y[i] = dot6(a[used[i]], b)
				for m in 0 ..< i {
					y[i] -= g[i][m] * y[m]
				}
				y[i] /= g[i][i]
			}
			for i := count - 1; i >= 0; i -= 1 {
				for m in i + 1 ..< count {
					y[i] -= g[m][i] * y[m]
				}
				y[i] /= g[i][i]
			}
			step := f64(1)
			for u, i in used[:count] {
				if y[i] <= 0 {
					step = min(step, x[u] / (x[u] - y[i] + 1e-15))
				}
			}
			kept := 0
			for u, i in used[:count] {
				x[u] += step * (y[i] - x[u])
				if x[u] > 1e-12 {
					used[kept] = u
					kept += 1
				} else {
					x[u] = 0
				}
			}
			done := kept == count
			count = kept
			if done {
				break
			}
		}
		left = b
		for u in used[:count] {
			for &v, i in left {
				v -= a[u][i] * x[u]
			}
		}
	}
	return
}

anim_weight :: proc(body: Anim_Body, take: Anim_Take, loads: []Anim_Load = nil, allocator := context.allocator) -> (report: Anim_Weigh_Report) {
	frames := take.clip.frames
	report.clip = take.clip.name
	masses: []Anim_Mass
	masses, report.kilos = anim_carried_masses(body, loads, context.temp_allocator)
	switch {
	case frames < 5:
		report.skipped = "too short to weigh"
		return
	case anim_is_poses(body, take):
		report.skipped = "a set of poses, with no motion between them"
		return
	case report.kilos <= 0 || body.size <= 0:
		report.skipped = "the model has no skin to weigh"
		return
	case take.rule.ignore >= {.Balance, .Fall}:
		report.skipped = "its rule leaves balance out"
		return
	}
	up, size, fps := body.profile.up, body.size * body.meters, take.clip.fps
	report.support = anim_find_support(body, take, allocator)
	report.air = make([]bool, frames, allocator)
	held := 0
	flights := make([dynamic]Anim_Flight, allocator)
	for f in 0 ..< frames {
		report.air[f] = len(report.support[f]) == 0
		if !report.air[f] {
			held += 1
		} else if f > 0 && report.air[f - 1] {
			flights[len(flights) - 1].last = f
		} else {
			append(&flights, Anim_Flight{first = f, last = f})
		}
	}
	if held == 0 {
		report.skipped = "nothing touches the ground: it hangs, climbs, swims or flies"
		return
	}
	kept := 0
	for flight in flights {
		if flight.last - flight.first + 1 >= FLIGHT {
			flights[kept] = flight
			kept += 1
		}
	}
	resize(&flights, kept)
	report.flights = flights[:]

	round := anim_round(body, take)
	motion := anim_motion(body, masses, report.kilos, take.world, frames, fps, round, report.flights, context.temp_allocator)
	anim_restore_travel(body, take, round, report.support, &motion)
	report.centre = make([][3]f32, frames, allocator)
	report.pressed = make([][3]f32, frames, allocator)
	report.lack = make([]f32, frames, allocator)
	report.inside = make([]f32, frames, allocator)
	along, across := anim_ground_axes(body)
	rays: [RAYS][3]f32
	for &ray, i in rays {
		sin, cos := math.sincos(f32(i) * math.TAU / RAYS)
		ray = up + ANIM_GRIP * (along * cos + across * sin)
	}
	columns := make([dynamic][6]f64, context.temp_allocator)
	missing := make([][6]f64, frames, context.temp_allocator)
	limits := anim_limits(body.contract.limits)
	for f in 0 ..< frames {
		centre := motion.centre[f]
		report.centre[f] = centre / body.meters
		report.pressed[f] = report.centre[f] + up * (take.ground - linalg.dot(report.centre[f], up))
		if report.air[f] {
			continue
		}
		clear(&columns)
		ground: f32
		for touch in report.support[f] {
			ground += linalg.dot(touch.at, up) / f32(len(report.support[f]))
			r := touch.at * body.meters - centre
			for ray in rays {
				t := linalg.cross(r, ray) / (ARM * size)
				append(&columns, [6]f64{BORNE_FIRST * f64(ray.x), BORNE_FIRST * f64(ray.y), BORNE_FIRST * f64(ray.z), f64(t.x), f64(t.y), f64(t.z)})
			}
		}
		push := (motion.pull[f] + up * ANIM_GRAVITY) / ANIM_GRAVITY
		turn := motion.turn[f] / (report.kilos * ANIM_GRAVITY * ARM * size)
		missing[f] = least_pushes(columns[:], {BORNE_FIRST * f64(push.x), BORNE_FIRST * f64(push.y), BORNE_FIRST * f64(push.z), f64(turn.x), f64(turn.y), f64(turn.z)})
		report.pressed[f] = anim_pressed(up, centre, motion.pull[f], motion.turn[f] / report.kilos, ground * body.meters) / body.meters
		report.inside[f] = anim_inside(body, report.support[f], report.pressed[f])
	}
	// What is missing one way now and the other way a moment later is how a
	// capture trembles, or a step that is a little off: it takes the body
	// nowhere. So it is summed, by direction, over the time a body tips in.
	lacks := make([dynamic]f32, context.temp_allocator)
	tips := max(int(math.round(TIPS * math.sqrt(size / ANIM_GRAVITY) * fps)), 1)
	for f in 0 ..< frames {
		if report.air[f] {
			continue
		}
		sum: [6]f64
		count := 0
		for j in f - tips ..= f + tips {
			at := j
			if round.frames > 0 {
				at = (j %% round.frames)
			} else if j < 0 || j >= frames {
				continue
			}
			sum += missing[at]
			count += 1
		}
		sum /= f64(count)
		unborne := linalg.length([3]f64{sum[0], sum[1], sum[2]}) / BORNE_FIRST
		report.lack[f] = f32(unborne + linalg.length([3]f64{sum[3], sum[4], sum[5]}))
		append(&lacks, report.lack[f])
		report.frames_short += int(report.lack[f] > limits.balance)
	}
	slice.sort(lacks[:])
	report.lack_median = lacks[len(lacks) / 2]
	report.lack_p95 = lacks[min(len(lacks) * 95 / 100, len(lacks) - 1)]
	for &flight in report.flights {
		weigh_flight(&flight, motion, up, size, fps)
	}
	report.findings = weigh_findings(body, take, report, limits, allocator)
	return
}

// Where on the ground a push has to start that gives the centre this pull and
// the body this turning (for each kilo).
anim_pressed :: proc(up, centre, pull, turn: [3]f32, ground: f32) -> [3]f32 {
	height := linalg.dot(centre, up) - ground
	along := pull - up * linalg.dot(pull, up)
	// A body that is nearly weightless presses nowhere in particular.
	lift := max(linalg.dot(pull, up) + ANIM_GRAVITY, .25 * ANIM_GRAVITY)
	return centre - up * height + (linalg.cross(up, turn) - height * along) / lift
}

// A loop that walks, in place or not, has the same speed all the time: how it
// quickens and slows within a step was taken out with its travel. A push
// forward as the foot is behind, a brake as it is ahead: what that has to have
// been is put back. A body may also lean steadily along its way, as one does
// that gains speed, which a loop cannot tell; by more than that it falls. How
// far it leans is known only to as far as the ground goes in a frame, as that is
// how well it is known when a foot lands and lifts.
anim_restore_travel :: proc(body: Anim_Body, take: Anim_Take, round: Anim_Round, support: [][]Anim_Touch, motion: ^Anim_Motion) {
	going := take.belt
	if going == {} && round.frames > 0 {
		going = round.travel * take.clip.fps / f32(round.frames)
	}
	if linalg.length(going) < STILL * math.sqrt(ANIM_GRAVITY * body.size / body.meters) {
		return
	}
	up := body.profile.up
	way := linalg.normalize(going)
	missing := make([]f32, len(support), context.temp_allocator)
	sum, weight, tall: f32
	for touches, f in support {
		if len(touches) == 0 {
			continue
		}
		ground: f32
		edge, back := min(f32), max(f32)
		for touch in touches {
			ground += linalg.dot(touch.at, up) * body.meters / f32(len(touches))
			d := linalg.dot(touch.at, way) * body.meters
			edge, back = max(edge, d), min(back, d)
		}
		lift := max(linalg.dot(motion.pull[f], up) + ANIM_GRAVITY, 0)
		height := linalg.dot(motion.centre[f], up) - ground
		if height <= 0 {
			continue
		}
		at := linalg.dot(anim_pressed(up, motion.centre[f], motion.pull[f], motion.turn[f] / motion.kilos, ground), way)
		missing[f] = clamp((at - clamp(at, back, edge)) * lift / height, -BRAKES * lift, BRAKES * lift)
		sum += missing[f]
		tall += height
		weight += 1
	}
	if weight == 0 {
		return
	}
	known := linalg.length(going) * body.meters / take.clip.fps * ANIM_GRAVITY / (tall / weight) + LEANS * ANIM_GRAVITY
	lean := sum / weight
	lean -= clamp(lean, -known, known)
	for touches, f in support {
		if len(touches) > 0 {
			// The lean is left in where it shows, and put into no other frame.
			motion.pull[f] += way * (missing[f] - clamp(lean, min(missing[f], 0), max(missing[f], 0)))
		}
	}
}

@(private = "file")
weigh_flight :: proc(flight: ^Anim_Flight, motion: Anim_Motion, up: [3]f32, size, fps: f32) {
	first, last := flight.first, flight.last
	// On its first and last frame the ground still has a part in it.
	if last - first >= 5 {
		first, last = first + 1, last - 1
	}
	count := last - first + 1
	// A moment of it at a time, as a long one may fall well on the whole and
	// stop in between.
	span := clamp(int(math.round(.25 * fps)), 3, count)
	weights := make([][3]f32, span, context.temp_allocator)
	parabola(-span / 2, 1 / fps, weights)
	flight.slight = true
	seconds := f32(flight.last - flight.first) / fps
	for from in first ..= last - span + 1 {
		pull, spin: [3]f32
		for w, k in weights {
			pull += motion.centre[from + k] * w.z
			spin += motion.spin[from + k] * w.y
		}
		off := linalg.length(pull + up * ANIM_GRAVITY)
		turn := linalg.length(linalg.inverse(motion.inertia[from + span / 2]) * spin) * size
		if max(off, turn) > max(flight.off, flight.spin) {
			flight.frame = f32(from + span / 2)
		}
		flight.off, flight.spin = max(flight.off, off), max(flight.spin, turn)
		if max(off, turn) * seconds * seconds / 8 > UNSEEN * size {
			flight.slight = false
		}
	}
}

@(private = "file")
weigh_findings :: proc(body: Anim_Body, take: Anim_Take, report: Anim_Weigh_Report, limits: Anim_Limits, allocator := context.allocator) -> []Anim_Finding {
	found := make([dynamic]Anim_Finding, allocator)
	short := make([]bool, len(report.lack), context.temp_allocator)
	for l, f in report.lack {
		short[f] = l > limits.balance
	}
	// What is over in a moment is a footfall.
	moment := max(int(math.round(.1 * take.clip.fps)), 2)
	if .Balance not_in take.rule.ignore {
		for run in mask_intervals(short, 2, moment, context.temp_allocator) {
			worst := run.first
			for f in run.first ..= run.last {
				if report.lack[f] > report.lack[worst] {
					worst = f
				}
			}
			// What is missing is summed over the time a body tips in: where its
			// weight is farthest out within that is where it falls from.
			farthest := worst
			around := max(int(math.round(TIPS / 2 * math.sqrt(body.size * body.meters / ANIM_GRAVITY) * take.clip.fps)), 1)
			for f in max(run.first - around, 0) ..= min(run.last + around, take.clip.frames - 1) {
				if !report.air[f] && report.inside[f] < report.inside[farthest] {
					farthest = f
				}
			}
			append(&found, Anim_Finding {
				kind     = .Balance,
				severity = .Warning,
				clip     = take.clip.name,
				part     = anim_support_name(body, report.support[worst], allocator),
				first    = run.first,
				last     = run.last,
				frame    = f32(worst),
				value    = report.lack[worst],
				limit    = limits.balance,
				tips     = anim_tips(body, report, farthest),
			})
		}
	}
	if .Fall not_in take.rule.ignore {
		for flight in report.flights {
			if value := max(flight.off, flight.spin); value > limits.fall && !flight.slight {
				append(&found, Anim_Finding {
					kind     = .Fall,
					severity = .Warning,
					clip     = take.clip.name,
					first    = flight.first,
					last     = flight.last,
					frame    = flight.frame,
					value    = value,
					limit    = limits.fall,
					other    = flight.spin > flight.off ? "spin" : "",
				})
			}
		}
	}
	return found[:]
}

// Which way the body tips on a frame, and what would hold it.
@(private = "file")
anim_tips :: proc(body: Anim_Body, report: Anim_Weigh_Report, f: int) -> (tips: Anim_Tips) {
	at := report.pressed[f]
	touches := report.support[f]
	if report.inside[f] >= 0 || len(touches) == 0 {
		return
	}
	a, b := anim_ground_axes(body)
	most := min(f32)
	for s in 0 ..< EDGES {
		sin, cos := math.sincos(f32(s) * math.TAU / EDGES)
		way := a * cos + b * sin
		edge := min(f32)
		for t in touches {
			edge = max(edge, linalg.dot(t.at, way))
		}
		if over := linalg.dot(at, way) - edge; over > most {
			most = over
			tips.ahead = over * cos
			// b is to the left or to the right, as the model has its hands.
			tips.left = over * sin * (linalg.dot(b, body.profile.left) < 0 ? -1 : 1)
		}
	}
	tips.frame = f
	tips.ahead, tips.left = anim_mm(body, tips.ahead), anim_mm(body, tips.left)
	// The weight itself presses right under it. What the motion adds goes with
	// the square of how fast it is.
	up := body.profile.up
	under := report.centre[f] + up * linalg.dot(at - report.centre[f], up)
	if anim_inside(body, touches, under) <= 0 {
		return
	}
	low, high := f32(0), f32(1)
	for _ in 0 ..< 12 {
		middle := (low + high) / 2
		if anim_inside(body, touches, under + (at - under) * middle) >= 0 {
			low = middle
		} else {
			high = middle
		}
	}
	tips.slower = 1 / math.sqrt(max(low, 1e-4))
	return
}

// What stands on a frame, by name: "left foot, right foot", or the body.
@(private = "file")
anim_support_name :: proc(body: Anim_Body, touches: []Anim_Touch, allocator := context.allocator) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for t in touches {
		name := "body"
		if t.limb >= len(body.feet) {
			name = anim_end_name(body.hands[t.limb - len(body.feet)].slot, "hand")
		} else if t.limb >= 0 {
			name = anim_end_name(body.feet[t.limb].slot, "foot")
		}
		if !slice.contains(names[:], name) {
			append(&names, name)
		}
	}
	return strings.join(names[:], ", ", allocator)
}

// "left" is the left foot; "foot_2" says it already.
@(private = "file")
anim_end_name :: proc(slot, what: string) -> string {
	return strings.contains(slot, what) ? slot : strings.concatenate({slot, " ", what}, context.temp_allocator)
}
