package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

import "../formats/model"

// Makes a clip one a body of its weight could do. The path of the trunk
// nearest to the drawn one is looked for on which the weight stays over what
// stands, nothing has to pull at the ground and the body falls as bodies do.
// It is laid over the clip as one smooth layer: so the weight moves off a foot
// before it lifts, and the body goes down before it leaps, by itself. Feet and
// hands on the ground stay where they were, and the limbs bend to it.

Anim_Balance_Options :: struct {
	// How much of the layer is laid on: 0 to 1.
	strength: f32,
}

Anim_Balanced :: struct {
	// The new clip, or the one given when nothing of it could be made better.
	clip:          Clip,
	changed:       bool,
	before, after: Anim_Weigh_Report,
	// How far the trunk is from where it was drawn, frame by frame.
	shift:         [][3]f32,
	// The most of it, and the most a foot or hand on the ground moved.
	moved:         f32,
	slipped:       f32,
	rounds:        int,
	// What is still wrong, the worst first, and frames that were left as they
	// are because nothing within reach carries them.
	left:          []Anim_Finding,
	given_up:      int,
	// Why a clip with something wrong stays as it was drawn, and what the
	// mending that spoils least would have brought with it.
	kept:          Balance_Kept,
	worse:         []Anim_Finding,
}

Balance_Kept :: enum u8 {
	None,
	// Nothing near the drawn pose could be held much better.
	No_Better,
	// Mended it would have a fault it has not now.
	Worse,
	// Mended it would no longer join the clips it joins.
	Joins,
}

// How long before an end lifts the weight is off it, and after it is down
// before the weight is on it, over the root of size over g: a tenth of a second
// for a person.
@(private = "file")
LEAD :: f32(.33)
// Shares of Anim_Body.size. Farther than MOST the trunk is not moved: then
// the pose itself is wrong, and bending it would make another of it.
@(private = "file")
MOST :: f32(.25)
// Kept between the pressed point and the edge of what stands, where that is
// wide enough.
@(private = "file")
ROOM :: f32(.02)
// The time the layer takes to change, over the root of size over g: about a
// tenth of a second for a person. Where it trembles it is made slower.
@(private = "file")
SLOW :: f32(.4)
@(private = "file")
SLOWER := [?]f32{1, 1.5, 2.2}
// How near to straight a leg may be pulled: the last of it turns the knee by
// a lot for very little.
@(private = "file")
STRAIGHT :: f32(.99)
// What breaking a rule by a length counts, over moving by that length. What
// stands and how a body falls is kept to; where the weight is counts less, as
// it goes from foot to foot and the layer would jump along with it.
@(private = "file")
RULE :: f64(40)
@(private = "file")
RULE_WEIGHT :: f64(12)
// Parting limbs undoes some of the balance and the other way round: as often
// as the two are done in turn.
@(private = "file")
ROUNDS :: 4
// The farthest a limb is turned to part it, and the body in the air, in radians.
@(private = "file")
TURN_MOST :: f32(.5)

// Shares of the strength asked for that are tried in turn, when more of it
// brings a fault the clip had not.
@(private = "file")
WEAKER := [?]f32{1, .6, .35}
// How near together two faults are one, in seconds.
@(private = "file")
SAME_FAULT :: f32(.15)
// How far a pose that others join may move, as a share of what a join may be
// off.
@(private = "file")
JOINED :: f32(.2)

// The most an end on the ground may move, as a share of the size.
@(private = "file")
SLIP :: f32(.0009)
// Parts are looked at from this much of the depth they may have on.
@(private = "file")
TOUCHING :: f32(.7)

@(private = "file")
Limb_Work :: struct {
	end:    Anim_Foot,
	length: f32,
	// Which way it bends at rest, as its parent sees it.
	pole:   [3]f32,
	// The share of the body's weight the trunk does not take along while the
	// end stays.
	stays:  f32,
	// How much its end goes with the body, frame by frame: 0 on the ground.
	follow: []f32,
	// The turn that parts it from others, frame by frame (axis times angle).
	parted: [][3]f32,
}

@(private = "file")
Balance_Work :: struct {
	body:    Anim_Body,
	take:    Anim_Take,
	masses:  []Anim_Mass,
	kilos:   f32,
	round:   Anim_Round,
	flights: []Anim_Flight,
	support: [][]Anim_Touch,
	// What the weight is to rest on: support without an end that has just come
	// down or is about to lift, where others stand.
	bearing: [][]Anim_Touch,
	// The bone that takes the whole body along.
	carrier: int,
	limbs:   []Limb_Work,
	// The time it takes to change, as SLOW.
	slow:    f32,
	// The layer: metres, and axis times angle about the centre.
	shift:   [][3]f32,
	turned:  [][3]f32,
	// How the centre is pulled as drawn, before any layer.
	pull:    [][3]f32,
	// The turning of the body the last solve went by.
	turn:    [][3]f32,
	// Frames that no rule is kept on any more.
	let_go:  []bool,
	centre:  [][3]f32,
	// The frames that stay as they are drawn.
	kept:    []int,
	// How deep each pair of parts is in each other as drawn, frame by frame,
	// so that only what the layer does is undone.
	drawn:   []f32,
	// The limb each part of the volumes is, -1 for none that is bent here.
	part_limb: []int,
	// The clip with the layer on it, and its poses.
	clip:    Clip,
	world:   []Transform,
}

// A clip with nothing wrong stays as it is, and so does one that could only be
// mended by spoiling something else. joined are frames at which other clips go
// on from this one or into it: their poses stay.
anim_balance :: proc(body: Anim_Body, take: Anim_Take, loads: []Anim_Load, options: Anim_Balance_Options, allocator := context.allocator, joined: []int = nil) -> (result: Anim_Balanced) {
	result.clip = take.clip
	result.before = anim_weight(body, take, loads, allocator)
	result.after = result.before
	result.left = result.before.findings
	result.shift = make([][3]f32, take.clip.frames, allocator)
	if result.before.skipped != "" || len(result.before.findings) == 0 {
		return
	}
	// A clip begins and ends in the pose of the one it joins, if that pose
	// stands; where it is known to join one, whether it stands or not.
	frames := take.clip.frames
	kept := slice.clone_to_dynamic(joined, context.temp_allocator)
	for f in ([2]int{0, frames - 1}) {
		if result.before.lack[f] <= anim_limits(body.contract.limits).balance && !slice.contains(kept[:], f) {
			append(&kept, f)
		}
	}
	drawn := anim_check(body, take, context.temp_allocator)
	untouched := result
	works: [len(SLOWER)]Balance_Work
	for weaker in WEAKER {
		hope := false
		for slower, k in SLOWER {
			w := &works[k]
			tried := untouched
			if w.take.clip.frames == 0 {
				w^ = balance_solve(body, take, loads, result.before, slower, kept[:], allocator)
			}
			balance_lay(w, loads, options.strength * weaker, drawn, &tried, allocator)
			if tried.changed {
				return tried
			}
			hope ||= tried.kept != .No_Better
			if result.kept == .None || (tried.kept != .No_Better && (result.kept == .No_Better || len(tried.worse) < len(result.worse))) {
				result = tried
			}
		}
		// Less of what is not worth it is not either.
		if !hope {
			break
		}
	}
	return
}

// Looks for the layer.
@(private = "file")
balance_solve :: proc(body: Anim_Body, take: Anim_Take, loads: []Anim_Load, report: Anim_Weigh_Report, slower: f32, kept: []int, allocator := context.allocator) -> (w: Balance_Work) {
	w = balance_work(body, take, loads, report, allocator)
	w.slow, w.kept = SLOW * slower, kept
	for round in 1 ..= ROUNDS {
		motion := anim_motion(body, w.masses, w.kilos, w.world, take.clip.frames, take.clip.fps, w.round, w.flights, context.temp_allocator)
		anim_restore_travel(body, take, w.round, w.support, &motion)
		balance_shift(&w, motion)
		balance_spin(&w, motion)
		balance_apply(&w, 1)
		if round > 1 && balance_part(&w) {
			balance_apply(&w, 1)
		}
	}
	return
}

// Lays strength of the layer on the clip, and takes it back where the clip is no
// better for it or has a fault that drawn, what was found in it, does not have.
@(private = "file")
balance_lay :: proc(w: ^Balance_Work, loads: []Anim_Load, strength: f32, drawn: []Anim_Finding, result: ^Anim_Balanced, allocator := context.allocator) {
	body, take := w.body, w.take
	frames := take.clip.frames
	result.rounds = ROUNDS
	for gone in w.let_go {
		result.given_up += int(gone)
	}
	// What stands has to stay where it is: where a limb does not reach, less
	// of the layer is taken.
	strength := strength
	slipped := balance_apply(w, strength)
	for _ in 0 ..< 6 {
		if slipped <= SLIP * body.size {
			break
		}
		strength *= .7
		slipped = balance_apply(w, strength)
	}
	made := anim_take(body, w.clip, take.loops, context.temp_allocator)
	made.loops, made.ground = take.loops, take.ground
	after := anim_weight(body, made, loads, allocator)

	// For a hundredth of the weight, or a tenth of what is wrong, no clip is
	// worth changing, nor for one thing mended by making another worse.
	was, is := balance_score(result.before), balance_score(after)
	if was - is < .1 * was + 1e-4 * f32(frames) || after.lack_p95 > result.before.lack_p95 + .05 || slipped > SLIP * body.size {
		result.kept = .No_Better
		return
	}
	near := int(math.ceil(SAME_FAULT * take.clip.fps))
	worse := make([dynamic]Anim_Finding, allocator)
	append(&worse, ..anim_new_findings(drawn, anim_check(body, made, allocator), context.temp_allocator, near))
	append(&worse, ..anim_new_findings(result.before.findings, after.findings, context.temp_allocator, near))
	if len(worse) > 0 {
		result.kept, result.worse = .Worse, worse[:]
		return
	}
	n := len(body.skeleton.bones)
	for f in w.kept {
		for b in 0 ..< n {
			if body.seen[b] && linalg.length(made.world[f * n + b].translation - take.world[f * n + b].translation) > JOINED * anim_limits(body.contract.limits).join * body.size {
				result.kept = .Joins
				return
			}
		}
	}
	result.after, result.clip, result.changed, result.slipped = after, w.clip, true, slipped
	result.shift = make([][3]f32, frames, allocator)
	for &s, f in result.shift {
		s = w.shift[f] * strength / body.meters
		result.moved = max(result.moved, linalg.length(s))
	}
	left := slice.clone(after.findings, allocator)
	slice.sort_by(left, proc(a, b: Anim_Finding) -> bool {
		return a.value / a.limit > b.value / b.limit
	})
	result.left = left
}

// One number for how wrong a clip is, to tell better from worse.
@(private = "file")
balance_score :: proc(report: Anim_Weigh_Report) -> (score: f32) {
	for l in report.lack {
		score += min(l, 2) * min(l, 2)
	}
	for flight in report.flights {
		if off := max(flight.off, flight.spin) / ANIM_GRAVITY; !flight.slight {
			score += off * off * f32(flight.last - flight.first + 1)
		}
	}
	return
}

@(private = "file")
balance_work :: proc(body: Anim_Body, take: Anim_Take, loads: []Anim_Load, report: Anim_Weigh_Report, allocator := context.allocator) -> (w: Balance_Work) {
	frames, n := take.clip.frames, len(body.skeleton.bones)
	w.body, w.take, w.flights, w.support, w.centre = body, take, report.flights, report.support, report.centre
	w.masses, w.kilos = anim_carried_masses(body, loads, context.temp_allocator)
	w.round = anim_round(body, take)
	w.shift = make([][3]f32, frames, context.temp_allocator)
	w.turned = make([][3]f32, frames, context.temp_allocator)
	w.let_go = make([]bool, frames, context.temp_allocator)
	w.clip = clone_clip(take.clip, allocator)
	w.world = slice.clone(take.world, context.temp_allocator)
	// Hips beside the spine, not under it, take only the legs along: then the
	// bone above both.
	w.carrier = body.hips
	for {
		under: f32
		for m in w.masses {
			under += anim_below(body.skeleton, m.bone, w.carrier) ? m.kilos : 0
		}
		parent := body.skeleton.bones[w.carrier].parent
		if under > .9 * w.kilos || parent < 0 {
			break
		}
		w.carrier = parent
	}
	rest := make([]Transform, n, context.temp_allocator)
	model.rest_world(body.skeleton, rest)
	// The feet and hands as Anim_Touch counts them, then a tail or a wing, which
	// never stands but may have to make way.
	ends := make([dynamic]Anim_Foot, context.temp_allocator)
	append(&ends, ..body.feet)
	append(&ends, ..body.hands)
	for limb, i in body.profile.limbs {
		if bones := limb.chain.bones; (limb.role == .Tail || limb.role == .Wing) && len(bones) > 1 {
			append(&ends, Anim_Foot{limb = i, slot = limb.slot, chain = bones, bone = bones[len(bones) - 1]})
		}
	}
	w.limbs = make([]Limb_Work, len(ends), context.temp_allocator)
	for &limb, l in w.limbs {
		foot := l < len(body.feet)
		limb.end = ends[l]
		limb.follow = make([]f32, frames, context.temp_allocator)
		limb.parted = make([][3]f32, frames, context.temp_allocator)
		chain := limb.end.chain
		for b, i in chain[1:] {
			limb.length += linalg.length(rest[b].translation - rest[chain[i]].translation)
		}
		limb.pole = bend_of(rest, chain)
		if linalg.length(limb.pole) < .02 * limb.length {
			limb.pole = foot ? body.profile.forward : -body.profile.forward
		}
		if parent := body.skeleton.bones[chain[0]].parent; parent >= 0 {
			limb.pole = model.rotate(conj(rest[parent].rotation), limb.pole)
		}
		limb.pole = linalg.normalize(limb.pole)
		for m in w.masses {
			if anim_below(body.skeleton, m.bone, limb.end.bone) {
				limb.stays += m.kilos / w.kilos
			} else if anim_below(body.skeleton, m.bone, chain[0]) {
				limb.stays += .5 * m.kilos / w.kilos
			}
		}
		// A foot stays where it was drawn also while it swings, to land where
		// it did, and goes with the body only in a flight. A hand goes with the
		// body unless it is on the ground.
		held := make([]bool, frames, context.temp_allocator)
		for &h, f in held {
			h = foot
			for flight in w.flights {
				h &&= f < flight.first || f > flight.last
			}
			if !foot {
				for touch in w.support[f] {
					h ||= touch.limb == l
				}
			}
		}
		// Over half of a flight, so that the legs are not torn along.
		ease := .15 * take.clip.fps
		for flight in w.flights {
			ease = max(ease, min(.5 * f32(flight.last - flight.first + 2), .35 * take.clip.fps))
		}
		for &v, f in limb.follow {
			far := frames
			for h, g in held {
				if h {
					d := abs(f - g)
					if w.round.frames > 0 {
						d = min(d, abs(w.round.frames - d))
					}
					far = min(far, d)
				}
			}
			v = math.smoothstep(f32(0), f32(1), f32(far) / ease)
		}
	}
	balance_bearing(&w)
	parts := body.volumes.parts
	if len(parts) < 2 {
		return
	}
	w.part_limb = make([]int, len(parts), context.temp_allocator)
	for &of, p in w.part_limb {
		of = -1
		for limb, l in w.limbs {
			// An arm and a leg may both be called left.
			if p > 0 && limb.end.slot == parts[p].slot && parts[p].role == body.profile.limbs[limb.end.limb].role {
				of = l
			}
		}
	}
	w.drawn = make([]f32, frames * len(parts) * len(parts), context.temp_allocator)
	scratch := overlap_scratch(body.volumes)
	for f in 0 ..< frames {
		for hit in frame_overlaps(w, &scratch, take.world, f) {
			w.drawn[pair_at(w, f, hit)] = hit.depth
		}
	}
	return
}

// Leaves out of what stands the ends the weight is not to be on yet, or any
// more. Where the same ends stand together for a moment only, most of it is
// needed to go from one to the other.
@(private = "file")
balance_bearing :: proc(w: ^Balance_Work) {
	frames := w.clip.frames
	w.bearing = make([][]Anim_Touch, frames, context.temp_allocator)
	on :: proc(w: ^Balance_Work, f, limb: int) -> bool {
		f := f
		if w.round.frames > 0 {
			f = f %% w.round.frames
		}
		for touch in w.support[clamp(f, 0, w.clip.frames - 1)] {
			if touch.limb == limb {
				return true
			}
		}
		return false
	}
	same :: proc(w: ^Balance_Work, f, g: int) -> bool {
		for pair in ([2][2]int{{f, g}, {g, f}}) {
			for touch in w.support[pair[0]] {
				if !on(w, pair[1], touch.limb) {
					return false
				}
			}
		}
		return true
	}
	most := int(math.round(LEAD * math.sqrt(w.body.size * w.body.meters / ANIM_GRAVITY) * w.clip.fps))
	copy(w.bearing, w.support)
	for first := 0; first < frames; {
		last := first
		for last + 1 < frames && same(w, first, last + 1) {
			last += 1
		}
		lead := min(most, (last - first + 1) / 4)
		for f in first ..= last {
			kept := make([dynamic]Anim_Touch, context.temp_allocator)
			for touch in w.support[f] {
				if on(w, f - lead, touch.limb) && on(w, f + lead, touch.limb) {
					append(&kept, touch)
				}
			}
			if len(kept) > 0 {
				w.bearing[f] = kept[:]
			}
		}
		first = last + 1
	}
}

// What looking for parts in each other needs, made once for a clip.
@(private = "file")
Overlap_Scratch :: struct {
	pose:  Body_Pose,
	hits:  [dynamic]Body_Hit,
	worst: [dynamic]Body_Hit,
}

@(private = "file")
overlap_scratch :: proc(volumes: Contact_Body) -> (scratch: Overlap_Scratch) {
	scratch.pose = body_pose_make(volumes, context.temp_allocator)
	scratch.hits.allocator = context.temp_allocator
	scratch.worst.allocator = context.temp_allocator
	return
}

// A pair is one pair whichever of the two is measured.
@(private = "file")
pair_at :: proc(w: Balance_Work, f: int, hit: Body_Hit) -> int {
	parts := len(w.body.volumes.parts)
	return (f * parts + int(min(hit.part, hit.inside))) * parts + int(max(hit.part, hit.inside))
}

// The deepest place of every pair of parts that are in each other on a frame,
// those the contract lets be in each other left out.
@(private = "file")
frame_overlaps :: proc(w: Balance_Work, scratch: ^Overlap_Scratch, world: []Transform, f: int) -> []Body_Hit {
	body := w.body
	n := len(body.skeleton.bones)
	copy(scratch.pose.world, world[f * n:][:n])
	body_pose_update(body.volumes, &scratch.pose)
	options := DEFAULT_CHECK
	options.tolerance = TOUCHING * anim_limits(body.contract.limits).through * body.size / body.volumes.height
	options.ground = false
	body_penetrations(body.volumes, &scratch.pose, options, &scratch.hits)
	clear(&scratch.worst)
	search: for hit in scratch.hits {
		if anim_may_touch(body, anim_part_name(body, int(hit.part)), anim_part_name(body, int(hit.inside))) {
			continue
		}
		for &known in scratch.worst {
			if pair_at(w, 0, known) == pair_at(w, 0, hit) {
				if hit.depth > known.depth {
					known = hit
				}
				continue search
			}
		}
		append(&scratch.worst, hit)
	}
	return scratch.worst[:]
}

// Turns limbs away from what the layer has brought them into: the one that is
// free rather than the one that stands, and that one only about the line from
// its first joint to its end, which stays. Gives back whether any was turned.
@(private = "file")
balance_part :: proc(w: ^Balance_Work) -> (changed: bool) {
	if w.drawn == nil {
		return
	}
	body := w.body
	frames, n := w.clip.frames, len(body.skeleton.bones)
	size := body.size * body.meters
	limit := anim_limits(body.contract.limits).through * body.size
	rules := make([][dynamic]Anim_Wave_Rule, len(w.limbs), context.temp_allocator)
	for &list in rules {
		list.allocator = context.temp_allocator
	}
	scratch := overlap_scratch(body.volumes)
	for f in 0 ..< (w.round.frames > 0 ? w.round.frames : frames) {
		for hit in frame_overlaps(w^, &scratch, w.world, f) {
			deeper := hit.depth - max(w.drawn[pair_at(w^, f, hit)], TOUCHING * limit)
			a, b := w.part_limb[hit.part], w.part_limb[hit.inside]
			if deeper <= 0 || (a < 0 && b < 0) {
				continue
			}
			l, out := a, hit.out
			if a < 0 || (b >= 0 && w.limbs[b].follow[f] > w.limbs[a].follow[f]) {
				l, out = b, -hit.out
			}
			arm := (scratch.pose.samples[hit.sample] - w.world[f * n + w.limbs[l].end.chain[0]].translation) * body.meters
			way := linalg.cross(arm, out) / size
			// Straight at the joint: no turn moves it that way.
			if linalg.length(way) < .05 {
				continue
			}
			append(&rules[l], Anim_Wave_Rule {
				frame  = f,
				see    = {1 = {f64(way.x), f64(way.y), f64(way.z)}},
				goal   = f64((deeper + .1 * limit) * body.meters + linalg.dot(way, w.limbs[l].parted[f]) * size),
				weight = RULE,
			})
		}
	}
	slow := f64(w.slow * math.sqrt(size / ANIM_GRAVITY) * w.clip.fps)
	for &list, l in rules {
		if len(list) == 0 {
			continue
		}
		limb := &w.limbs[l]
		for f in 0 ..< (w.round.frames > 0 ? w.round.frames : frames) {
			if limb.follow[f] >= .5 {
				continue
			}
			line := linalg.normalize0(w.world[f * n + limb.end.bone].translation - w.world[f * n + limb.end.chain[0]].translation)
			side := linalg.normalize(linalg.cross(line, abs(line.x) < .7 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}))
			for way in ([2][3]f32{side, linalg.cross(line, side)}) {
				append(&list, Anim_Wave_Rule{frame = f, see = {1 = {f64(way.x), f64(way.y), f64(way.z)}}, weight = RULE, exact = true})
			}
		}
		balance_pin(w, &list)
		wave := anim_wave(frames, w.round.frames, slow, list[:], context.temp_allocator)
		far: f32
		for v in wave {
			far = max(far, linalg.length(v) / size)
		}
		// So far round it would be another pose: it is told instead.
		if far > TURN_MOST {
			continue
		}
		for v, f in wave {
			limb.parted[f] = v / size
		}
		changed = true
	}
	return
}

// How far the middle joint of a chain is off the line from its first to its last.
@(private = "file")
bend_of :: proc(world: []Transform, chain: []int) -> [3]f32 {
	first, last := world[chain[0]].translation, world[chain[len(chain) - 1]].translation
	middle := world[chain[len(chain) / 2]].translation - first
	line := linalg.normalize0(last - first)
	return middle - line * linalg.dot(middle, line)
}

@(private = "file")
turn_by :: proc(v: [3]f32) -> quaternion128 {
	angle := linalg.length(v)
	return angle < 1e-7 ? 1 : linalg.quaternion_angle_axis_f32(angle, v / angle)
}

// Lays strength of the layer on the drawn clip. Gives back how far the worst
// end on the ground is from where it was drawn.
@(private = "file")
balance_apply :: proc(w: ^Balance_Work, strength: f32) -> (slipped: f32) {
	skeleton := w.body.skeleton
	n := len(skeleton.bones)
	local := make([]Transform, w.clip.bone_count, context.temp_allocator)
	goals := make([dynamic]Anim_Goal, context.temp_allocator)
	least := 1e-6 * w.body.size
	for f in 0 ..< w.clip.frames {
		drawn, world := w.take.world[f * n:][:n], w.world[f * n:][:n]
		anim_frame(w.take.clip, f, local)
		copy(world, drawn)
		by, turn := w.shift[f] * (strength / w.body.meters), w.turned[f] * strength
		still := linalg.length(by) < least && linalg.length(turn) < 1e-6
		for limb in w.limbs {
			still &&= linalg.length(limb.parted[f]) < 1e-6
		}
		if still {
			anim_set_frame(&w.clip, f, local)
			continue
		}
		q := turn_by(turn)
		at := drawn[w.carrier]
		place := w.centre[f] + model.rotate(q, at.translation - w.centre[f]) + by
		anim_shift(skeleton, local, drawn, w.carrier, place - at.translation)
		rotate_bone(skeleton, local, drawn, w.carrier, q)
		anim_world(skeleton, local, world)
		for limb in w.limbs {
			if linalg.length(limb.parted[f]) >= 1e-6 {
				rotate_bone(skeleton, local, world, limb.end.chain[0], turn_by(limb.parted[f] * strength))
				anim_world(skeleton, local, world)
			}
		}
		clear(&goals)
		for limb in w.limbs {
			if limb.follow[f] >= 1 {
				continue
			}
			end, chain := limb.end.bone, limb.end.chain
			goal := Anim_Goal {
				chain    = chain,
				at       = linalg.lerp(drawn[end].translation, world[end].translation, limb.follow[f]),
				rotation = linalg.quaternion_slerp(drawn[end].rotation, world[end].rotation, limb.follow[f]),
			}
			// A bent limb says itself which way it bends, a straight one bends
			// as it does at rest, and there is no jump between the two.
			bend := bend_of(world, chain)
			much := linalg.length(bend)
			own := math.smoothstep(f32(.005), f32(.03), much / limb.length)
			pole := limb.pole
			if parent := skeleton.bones[chain[0]].parent; parent >= 0 {
				pole = model.rotate(world[parent].rotation, pole)
			}
			if own > 0 {
				pole = linalg.normalize0(linalg.lerp(pole, bend / much, own))
			}
			goal.pole = pole
			append(&goals, goal)
		}
		anim_hold(skeleton, local, world, goals[:])
		for limb in w.limbs {
			if limb.follow[f] == 0 {
				slipped = max(slipped, linalg.length(world[limb.end.bone].translation - drawn[limb.end.bone].translation))
			}
		}
		anim_set_frame(&w.clip, f, local)
	}
	return
}

// Turns a bone and all on it about its joint, by a turn in model space.
@(private = "file")
rotate_bone :: proc(skeleton: Skeleton, local, world: []Transform, bone: int, q: quaternion128) {
	above := quaternion128(1)
	if parent := skeleton.bones[bone].parent; parent >= 0 {
		above = world[parent].rotation
	}
	local[bone].rotation = linalg.normalize(conj(above) * q * above * local[bone].rotation)
}

// Rules under which a layer does nothing on the frames that are kept, nor yet on
// those beside them, so that the clip also goes on there as it did.
@(private = "file")
balance_pin :: proc(w: ^Balance_Work, rules: ^[dynamic]Anim_Wave_Rule) {
	for kept in w.kept {
		for f in kept - 1 ..= kept + 1 {
			at := f
			if w.round.frames > 0 {
				at = f %% w.round.frames
			} else if f < 0 || f >= w.clip.frames {
				continue
			}
			for axis in 0 ..< 3 {
				rule := Anim_Wave_Rule{frame = at, weight = RULE * 10, exact = true}
				rule.see[1][axis] = 1
				append(rules, rule)
			}
		}
	}
}

// Looks for the layer of the trunk, from how the body moves with the last one.
@(private = "file")
balance_shift :: proc(w: ^Balance_Work, motion: Anim_Motion) {
	body := w.body
	frames, n, fps := w.clip.frames, len(body.skeleton.bones), w.clip.fps
	up, size := body.profile.up, body.size * body.meters
	along, across := anim_ground_axes(body)
	slow := f64(w.slow * math.sqrt(size / ANIM_GRAVITY) * fps)

	// The turning of the limbs is taken as it is; not too much of it, and not
	// all of a change at once, or the rounds would chase each other.
	most := .15 * ANIM_GRAVITY * size
	first := w.turn == nil
	if first {
		w.pull = motion.pull
		w.turn = make([][3]f32, frames, context.temp_allocator)
	}
	for &turn, f in w.turn {
		now := motion.turn[f] / w.kilos
		if long := linalg.length(now); long > most {
			now *= most / long
		}
		turn = first ? now : linalg.lerp(turn, now, f32(.4))
	}

	rules := make([dynamic]Anim_Wave_Rule, context.temp_allocator)
	Frame :: struct {
		// The share of a shift the centre goes along with.
		share:      f32,
		shift:      [3]f32,
		// The pull without the shift that is looked for, and whether that can
		// bend here.
		pull:       [3]f32,
		bends:      bool,
		fps:        f32,
		rules:      ^[dynamic]Anim_Wave_Rule,
		motion:     Anim_Motion,
		f:          int,
	}
	// The rule that way sees place of the centre and pull of its acceleration
	// come to goal.
	add :: proc(at: Frame, way: [3]f32, place, pull, goal: f32, weight: f64, exact := false) {
		rule := Anim_Wave_Rule{frame = at.f, weight = weight, exact = exact}
		v := [3]f64{f64(way.x), f64(way.y), f64(way.z)}
		rule.see[1] = v * f64(place * at.share)
		if at.bends && pull != 0 {
			k := f64(pull * at.share * at.fps * at.fps)
			rule.see[0], rule.see[2] = v * k, v * k
			rule.see[1] -= 2 * k * v
		}
		if rule.see == {} {
			return
		}
		known := place * linalg.dot(way, at.motion.centre[at.f] - at.share * at.shift)
		known += pull * linalg.dot(way, at.pull)
		rule.goal = f64(goal - known)
		append(at.rules, rule)
	}
	for _ in 0 ..< 6 {
		clear(&rules)
		for f in 0 ..< (w.round.frames > 0 ? w.round.frames : frames) {
			at := Frame{share = 1, shift = w.shift[f], fps = fps, rules = &rules, motion = motion, f = f}
			before, after := f - 1, f + 1
			if w.round.frames > 0 {
				before, after = (before + w.round.frames) % w.round.frames, after % w.round.frames
			}
			at.bends = before >= 0 && after < frames
			for limb in w.limbs {
				at.share -= limb.stays * (1 - limb.follow[f])
				// No leg is pulled longer than it is.
				if limb.follow[f] >= 1 {
					continue
				}
				end := w.take.world[f * n + limb.end.bone].translation
				from := w.world[f * n + limb.end.chain[0]].translation - end
				drawn := linalg.length(w.take.world[f * n + limb.end.chain[0]].translation - end)
				far := linalg.length(from)
				if far < 1e-6 {
					continue
				}
				// As long as its bones are on this frame: a clip may stretch them.
				length, longest_bone: f32
				for b, i in limb.end.chain[1:] {
					bone := linalg.length(w.take.world[f * n + b].translation - w.take.world[f * n + limb.end.chain[i]].translation)
					length += bone
					longest_bone = max(longest_bone, bone)
				}
				// Nor folded shorter than the bones let it.
				way := from / far
				longest := max(length * STRAIGHT, drawn)
				shortest := min(1.02 * max(2 * longest_bone - length, 0), drawn)
				v := [3]f64{f64(way.x), f64(way.y), f64(way.z)}
				weight := RULE * 4 * f64(1 - limb.follow[f])
				here := linalg.dot(way, w.shift[f])
				append(&rules, Anim_Wave_Rule{frame = f, see = {1 = -v}, goal = f64((far - longest) * body.meters - here), weight = weight})
				append(&rules, Anim_Wave_Rule{frame = f, see = {1 = v}, goal = f64((shortest - far) * body.meters + here), weight = weight})
			}
			at.share = max(at.share, .3)
			bend: [3]f32
			if at.bends {
				bend = at.share * (w.shift[before] - 2 * w.shift[f] + w.shift[after]) * fps * fps
			}
			if w.let_go[f] {
				for axis in 0 ..< 3 {
					rule := Anim_Wave_Rule{frame = f, weight = 4, exact = true}
					rule.see[1][axis] = 1
					append(&rules, rule)
				}
				continue
			}
			// On the ground the pull is the drawn one and what the shift adds:
			// measured again it is smoothed, and round by round the shift would
			// grow to make up for that. In the air, where the legs go with the
			// body by and by, it has to be measured.
			at.pull = w.pull[f]
			touches := w.bearing[f]
			if len(touches) == 0 {
				flying := at.bends && len(w.support[before]) == 0 && len(w.support[after]) == 0 && in_flight(w.flights, f)
				if flying {
					at.pull = motion.pull[f] - bend
					for axis in 0 ..< 3 {
						way: [3]f32
						way[axis] = 1
						add(at, way, 0, 1, -ANIM_GRAVITY * up[axis], RULE * f64(.5 * size / ANIM_GRAVITY), true)
					}
				}
				continue
			}
			ground: f32
			on_itself := false
			for touch in touches {
				ground += linalg.dot(touch.at, up) * body.meters / f32(len(touches))
				on_itself ||= touch.limb < 0 && goes_along(w^, touches, touch.bone)
			}
			// What lies on its own trunk takes its stand along.
			if on_itself {
				continue
			}
			height := linalg.dot(motion.centre[f], up) - ground
			lift := max(linalg.dot(w.pull[f] + bend, up) + ANIM_GRAVITY, .25 * ANIM_GRAVITY)
			per_pull := RULE_WEIGHT * f64(height / ANIM_GRAVITY)
			add(at, up, 0, 1, -.8 * ANIM_GRAVITY, per_pull)
			aside := linalg.cross(up, w.turn[f]) / lift
			WAYS :: 16
			for s in 0 ..< WAYS {
				sin, cos := math.sincos(f32(s) * math.TAU / WAYS)
				way := along * cos + across * sin
				edge, back := min(f32), max(f32)
				for touch in touches {
					d := linalg.dot(touch.at, way) * body.meters
					edge, back = max(edge, d), min(back, d)
				}
				room := min(ROOM * size, .25 * (edge - back))
				add(at, -way, 1, -height / lift, room - edge + linalg.dot(way, aside), RULE_WEIGHT)
				if s % 2 == 0 {
					add(at, -way, 0, 1, -.9 * ANIM_GRIP * lift, per_pull)
				}
			}
		}
		balance_pin(w, &rules)
		shift := anim_wave(frames, w.round.frames, slow, rules[:], context.temp_allocator)
		// Where it would have to go too far nothing is asked for, there and
		// around it, and the rest is solved without.
		over := false
		for s in shift {
			if linalg.length(s) > MOST * size {
				over = true
			}
		}
		if !over {
			copy(w.shift, shift)
			return
		}
		for s, f in shift {
			if linalg.length(s) > .5 * MOST * size {
				w.let_go[f] = true
			}
		}
		for flight in w.flights {
			if slice.contains(w.let_go[flight.first:flight.last + 1], true) {
				slice.fill(w.let_go[flight.first:flight.last + 1], true)
			}
		}
	}
	slice.zero(w.shift)
	slice.fill(w.let_go, true)
}

// Whether a bone on the ground moves as the trunk does: it hangs on it, and
// not on a limb whose end stands.
@(private = "file")
goes_along :: proc(w: Balance_Work, touches: []Anim_Touch, bone: int) -> bool {
	for touch in touches {
		if touch.limb >= 0 && anim_below(w.body.skeleton, bone, w.limbs[touch.limb].end.chain[0]) {
			return false
		}
	}
	return anim_below(w.body.skeleton, bone, w.carrier)
}

// Whether a frame is in a flight long enough for its fall to be seen.
@(private = "file")
in_flight :: proc(flights: []Anim_Flight, f: int) -> bool {
	for flight in flights {
		if f >= flight.first && f <= flight.last && !flight.slight {
			return true
		}
	}
	return false
}

// Turns the body in its flights so that it keeps the spin it left with. Which
// spin that is, is free: the one that brings it to the ground as it was drawn.
@(private = "file")
balance_spin :: proc(w: ^Balance_Work, motion: Anim_Motion) {
	limit := .5 * anim_limits(w.body.contract.limits).fall
	for flight in w.flights {
		if flight.slight || flight.spin <= limit || w.let_go[flight.first] {
			continue
		}
		joined := false
		for f in w.kept {
			joined ||= f > flight.first && f < flight.last
		}
		if joined {
			continue
		}
		count := flight.last - flight.first
		ease := make([]matrix[3, 3]f32, count, context.temp_allocator)
		whole: matrix[3, 3]f32
		sum: [3]f32
		for &m, i in ease {
			f := flight.first + i
			m = linalg.inverse(motion.inertia[f])
			whole += m
			sum += m * (motion.spin[f] + motion.spin[f + 1]) * .5
		}
		kept := linalg.inverse(whole) * sum
		turn: [3]f32
		turns := make([][3]f32, count, context.temp_allocator)
		far: f32
		for m, i in ease {
			f := flight.first + i
			turns[i] = turn
			far = max(far, linalg.length(w.turned[f] + turn))
			turn += m * (kept - (motion.spin[f] + motion.spin[f + 1]) * .5) / w.clip.fps
		}
		if far > TURN_MOST {
			continue
		}
		for v, i in turns {
			w.turned[flight.first + i] += v
		}
	}
}
