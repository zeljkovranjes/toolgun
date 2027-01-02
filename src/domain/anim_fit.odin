package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strconv"
import "core:strings"

// Fits a clip to another height than it was drawn for: a vault to a higher
// rail, a climb to a ladder with closer rungs, a pull-up to a lower ledge.
// What the hands and feet hold is found in the clip and moved to where it is
// now, the body's path between holds is drawn along smoothly, and the limbs are
// bent again so that what holds does not slide.

Fit_Kind :: enum u8 {
	// An edge that is held or stepped on, and that the body goes over.
	Rail,
	// A surface from above.
	Ledge,
	// A ladder: every hold on the nearest of its rungs.
	Rung,
	// The ground itself.
	Floor,
}

Fit_Contact :: struct {
	// hands, feet, a limb as hand-left, its slot, or a bone of it.
	what:   string,
	kind:   Fit_Kind,
	// Metres over the ground; for a ladder, from one rung to the next.
	height: f32,
	// A ladder's lowest rung, in metres.
	first:  f32,
	// How high what is held is as drawn, when that is known: the nearest hold
	// is meant, and everything moves by what is between this and height.
	from:   Maybe(f32),
}

// A hold of the clip and where it went. Heights in metres over the ground.
Fit_Hold :: struct {
	limb:        string,
	first, last: int,
	from, to:    f32,
	// Moved, or only kept where it was.
	moved:       bool,
	// How far its limb is from where it should be at most, and how far what it
	// holds with goes about there, as drawn and now, in millimetres.
	off:         f32,
	slid_before: f32,
	slid:        f32,
}

// A limb that cannot reach what it should hold.
Fit_Short :: struct {
	limb:  string,
	frame: int,
	// Millimetres.
	by:    f32,
}

Fit_Result :: struct {
	clip:       Clip,
	// Why nothing was fitted.
	problem:    string,
	holds:      []Fit_Hold,
	short:      []Fit_Short,
	// The farthest the body goes from where it was drawn, in millimetres.
	body_moved: f32,
	// A ladder that moves under a clip that climbs in place: metres a second
	// down, as drawn and now.
	ladder:     f32,
	ladder_now: f32,
	// What the check finds in the new clip and not in the drawn one.
	worse:      []Anim_Finding,
}

// Whether a fitted clip is one to use: every limb reaches and it has no new
// fault.
fit_good :: proc(result: Fit_Result) -> bool {
	for f in result.worse {
		if f.severity == .Fault {
			return false
		}
	}
	return result.problem == "" && len(result.short) == 0
}

// Holds no further apart in height than this (a share of the body's height)
// are on one thing.
@(private = "file")
SAME_HEIGHT :: f32(.05)
// Seconds the body's path is drawn over.
@(private = "file")
BODY_EASE :: f32(.12)
// Seconds before and after a hold in which the body may go over what is held.
@(private = "file")
GOES_OVER :: f32(1)

// What one hold asks for.
@(private = "file")
Fit_Want :: struct {
	using hold: Anim_Held,
	// Which contact it is of; -1 for one that only stays where it is.
	contact:    int,
	to:         f32,
}

anim_fit :: proc(body: Anim_Body, take: Anim_Take, contacts: []Fit_Contact, allocator := context.allocator) -> (result: Fit_Result) {
	temp := context.temp_allocator
	up := body.profile.up
	frames := take.clip.frames
	fps := max(take.clip.fps, 1)
	if frames < 3 {
		result.problem = "a clip of one pose has nothing to fit"
		return
	}
	// A skin shows where the ground is; a clip that only hangs or climbs would
	// put it under whatever its feet stand on.
	take := take
	if len(body.outline) > 0 {
		take.ground = body.ground
	}
	limbs := anim_limbs(body, take, temp)
	named := make([][]bool, len(contacts), temp)
	ladder := -1
	for contact, c in contacts {
		any: bool
		named[c], any = fit_named(body, limbs, contact.what)
		if !any {
			names := make([]string, len(limbs), temp)
			for limb, i in limbs {
				names[i] = limb.name
			}
			result.problem = fmt.aprintf("nothing named %s holds or stands on this model: name hands, feet%s%s", contact.what, len(names) > 0 ? ", " : "", strings.join(names, ", ", temp), allocator = allocator)
			return
		}
		if contact.kind == .Rung {
			ladder = c
		}
	}

	// A ladder that goes down under the climber is looked at as if it stood.
	belt := ladder >= 0 ? climb_belt(body, take, limbs, named[ladder]) : 0
	still := uneven_take(body, take, up * belt)
	holds := anim_find_holds(body, still, limbs, temp)
	if belt != 0 {
		slope, weight: f32
		for hold in holds {
			if named[ladder][hold.limb] && hold.last - hold.first > 2 {
				a, b := hold.first + 1, hold.last - 1
				_, low := anim_touch(body, still, limbs[hold.limb], a)
				_, high := anim_touch(body, still, limbs[hold.limb], b)
				slope += (high - low) * fps
				weight += f32(b - a)
			}
		}
		belt += slope / max(weight, 1)
		still = uneven_take(body, take, up * belt)
		holds = anim_find_holds(body, still, limbs, temp)
	}
	wants := make([]Fit_Want, len(holds), temp)
	for &want, i in wants {
		want.hold, want.contact, want.to = holds[i], -1, holds[i].height
	}
	// How many times as far a round of a climb goes.
	rate := f32(1)
	for contact, c in contacts {
		if contact.kind == .Rung {
			rate = want_rungs(body, still, contact, c, named[c], wants, belt)
		} else if !want_height(body, still, contact, c, named[c], limbs, wants) {
			result.problem = fit_nothing_held(body, still, contact, named[c], limbs, wants, allocator)
			return
		}
	}
	if ladder >= 0 && !slice.contains(contacts_of(wants), ladder) {
		result.problem = fit_nothing_held(body, still, contacts[ladder], named[ladder], limbs, wants, allocator)
		return
	}

	// A foot against the wall under whoever hangs goes along with the hands.
	for &want in wants {
		if want.contact >= 0 || limbs[want.limb].hand || on_ground(body, still, want.height) {
			continue
		}
		for hold in wants {
			if hold.contact >= 0 && limbs[hold.limb].hand && hold.first <= want.last && want.first <= hold.last && hangs(body, still, limbs[hold.limb], hold) {
				want.contact, want.to = hold.contact, want.height + hold.to - hold.height
				break
			}
		}
	}

	// Where each limb goes on each frame, and what the body would like best.
	round := take.loops && comes_back(body, take)
	climbs := travel_up(body, take) * (rate - 1) / f32(frames - 1)
	wanted := make([][3]f32, frames, temp)
	weight := make([]f32, frames, temp)
	for want in wants {
		limb := &limbs[want.limb]
		if want.contact < 0 && !stays(body, still, limb^, want) {
			continue
		}
		for f in want.first ..= want.last {
			limb.held[f] = true
			limb.move[f] = up * (want.to - want.height + (rate - 1) * belt * f32(f) / fps)
			wanted[f] += limb.move[f]
			weight[f] += 1
		}
	}
	// The least the body, and each limb's end, have to rise by.
	least := make([]f32, frames, temp)
	limb_least := make([]f32, frames * len(limbs), temp)
	slice.fill(least, min(f32))
	slice.fill(limb_least, min(f32))
	for contact, c in contacts {
		if contact.kind == .Rail || contact.kind == .Ledge {
			fit_goes_over(body, still, limbs, wants, c, wanted, weight, least, limb_least)
		}
	}
	for &w, f in wanted {
		w = weight[f] > 0 ? w / weight[f] - up * climbs * f32(f) : 0
		weight[f] = min(weight[f], 4)
		least[f] -= climbs * f32(f)
	}

	// The body's path: smooth, near what is asked, every held limb in reach and
	// clear of what it goes over.
	shift := anim_path(body, take, limbs, wanted, weight, least, up * climbs, BODY_EASE, round, false, temp)
	for s in shift {
		result.body_moved = max(result.body_moved, anim_mm(body, linalg.length(s)))
	}

	// Each limb on its way from hold to hold, against the body it goes with.
	for &limb, i in limbs {
		anim_limb_way(body, take, &limb, shift, limb_least[i * frames:][:frames], round, belt == 0)
	}
	misses: []f32
	result.clip, misses = anim_move(body, take, limbs, shift, allocator)

	// What came of it.
	again := anim_take(body, result.clip, take.loops, temp)
	again.loops, again.ground = take.loops, take.ground
	now := uneven_take(body, again, up * belt * rate)
	result.ladder, result.ladder_now = -belt * body.meters, -belt * rate * body.meters
	list := make([dynamic]Fit_Hold, allocator)
	for want in wants {
		limb := limbs[want.limb]
		if !limb.held[want.first] {
			continue
		}
		hold := Fit_Hold {
			limb        = strings.clone(limb.name, allocator),
			first       = want.first,
			last        = want.last,
			from        = (want.height - take.ground) * body.meters,
			to          = (want.to - take.ground) * body.meters,
			moved       = want.contact >= 0,
			slid_before = anim_mm(body, goes_about(body, still, limb, want)),
			slid        = anim_mm(body, goes_about(body, now, limb, want)),
		}
		for f in want.first ..= want.last {
			hold.off = max(hold.off, anim_mm(body, misses[want.limb * frames + f]))
		}
		append(&list, hold)
	}
	result.holds = list[:]
	short := make([dynamic]Fit_Short, allocator)
	for limb, i in limbs {
		worst := Fit_Short{limb = strings.clone(limb.name, allocator)}
		for f in 0 ..< frames {
			if by := misses[i * frames + f]; limb.held[f] && by > ANIM_REACHED * body.size && anim_mm(body, by) > worst.by {
				worst.frame, worst.by = f, anim_mm(body, by)
			}
		}
		if worst.by > 0 {
			append(&short, worst)
		}
	}
	result.short = short[:]
	result.worse = anim_new_findings(anim_check(body, take, temp), anim_check(body, again, allocator), allocator)
	return
}

// The limbs a user's word means.
@(private = "file")
fit_named :: proc(body: Anim_Body, limbs: []Anim_Limb, what: string) -> (named: []bool, any: bool) {
	named = make([]bool, len(limbs), context.temp_allocator)
	bone := -1
	for b, i in body.skeleton.bones {
		if strings.equal_fold(b.name, what) {
			bone = i
		}
	}
	for limb, i in limbs {
		switch {
		case strings.equal_fold(what, "hands"):
			named[i] = limb.hand
		case strings.equal_fold(what, "feet"):
			named[i] = !limb.hand
		case:
			named[i] = strings.equal_fold(what, limb.name) || strings.equal_fold(what, limb.slot) || (bone >= 0 && anim_below(body.skeleton, bone, limb.bends[0]))
		}
		any ||= named[i]
	}
	return
}

@(private = "file")
contacts_of :: proc(wants: []Fit_Want) -> []int {
	list := make([]int, len(wants), context.temp_allocator)
	for want, i in wants {
		list[i] = want.contact
	}
	return list
}

// The take with its feet found off the floor too, and with the world moving
// past it at a speed stood still.
@(private = "file")
uneven_take :: proc(body: Anim_Body, take: Anim_Take, belt: [3]f32) -> Anim_Take {
	temp := context.temp_allocator
	body := body
	rule := take.rule
	rule.name, rule.uneven = take.clip.name, true
	body.contract.clips = slice.clone([]Anim_Rule{rule}, temp)
	clip := take.clip
	if belt != {} {
		clip.translations = slice.clone(clip.translations, temp)
		for bone, b in body.skeleton.bones {
			if bone.parent < 0 {
				for f in 0 ..< clip.frames {
					clip.translations[f * clip.bone_count + b] -= belt * f32(f) / max(clip.fps, 1)
				}
			}
		}
	}
	still := anim_take(body, clip, take.loops, temp)
	still.ground = take.ground
	return still
}

// How fast a ladder goes along up under limbs that climb in place: the speed
// they share while they hold, or none when they hold on to what stands.
@(private = "file")
climb_belt :: proc(body: Anim_Body, take: Anim_Take, limbs: []Anim_Limb, named: []bool) -> f32 {
	up, h := body.profile.up, body.profile.height
	n := len(body.skeleton.bones)
	fps := max(take.clip.fps, 1)
	speeds := make([dynamic]f32, context.temp_allocator)
	for limb, i in limbs {
		for f in 1 ..< (named[i] ? take.clip.frames - 1 : 1) {
			v := (take.world[(f + 1) * n + limb.bone].translation - take.world[(f - 1) * n + limb.bone].translation) * fps * .5
			rise := linalg.dot(v, up)
			if linalg.length(v - up * rise) < .15 * h {
				append(&speeds, rise)
			}
		}
	}
	slice.sort(speeds[:])
	// The speed most of them are near.
	most, none: int
	best: f32
	last := 0
	radius := .05 * h
	for speed, first in speeds {
		last = max(last, first)
		sum: f32
		for last < len(speeds) && speeds[last] < speed + radius {
			last += 1
		}
		if last - first > most {
			most = last - first
			for s in speeds[first:last] {
				sum += s
			}
			best = sum / f32(most)
		}
		none += int(abs(speed) < .5 * radius)
	}
	return f32(most) > 1.5 * f32(none) && abs(best) > radius ? best : 0
}

// How far up the body goes from a clip's first frame to its last.
@(private = "file")
travel_up :: proc(body: Anim_Body, take: Anim_Take) -> f32 {
	last := (take.clip.frames - 1) * len(body.skeleton.bones)
	return linalg.dot(take.world[last + body.hips].translation - take.world[body.hips].translation, body.profile.up)
}

// Whether the last pose is the first again, wherever the body has gone.
@(private = "file")
comes_back :: proc(body: Anim_Body, take: Anim_Take) -> bool {
	last := (take.clip.frames - 1) * len(body.skeleton.bones)
	gone := take.world[last + body.hips].translation - take.world[body.hips].translation
	for b in 0 ..< len(body.skeleton.bones) {
		if body.seen[b] && linalg.length(take.world[last + b].translation - take.world[b].translation - gone) > .05 * body.size {
			return false
		}
	}
	return true
}

@(private = "file")
on_ground :: proc(body: Anim_Body, take: Anim_Take, height: f32) -> bool {
	return abs(height - take.ground) < SAME_HEIGHT * body.profile.height
}

// Whether a hand holds what is over its shoulder.
@(private = "file")
hangs :: proc(body: Anim_Body, take: Anim_Take, limb: Anim_Limb, want: Fit_Want) -> bool {
	shoulder := take.world[want.first * len(body.skeleton.bones) + limb.bends[0]].translation
	return want.height > linalg.dot(shoulder, body.profile.up)
}

// The holds a height is meant for: of those of the limbs named, the ones on
// the one thing that carries the body most, or the one nearest to where the
// user says it is. Whatever else holds on to the same thing goes along.
@(private = "file")
want_height :: proc(body: Anim_Body, take: Anim_Take, contact: Fit_Contact, index: int, named: []bool, limbs: []Anim_Limb, wants: []Fit_Want) -> bool {
	same := SAME_HEIGHT * body.profile.height
	order := make([dynamic]int, context.temp_allocator)
	_, told := contact.from.?
	for want, i in wants {
		// The ground is not what a rail or a ledge is, unless that is said.
		if named[want.limb] && want.contact < 0 && (contact.kind == .Floor || told || !on_ground(body, take, want.height)) {
			append(&order, i)
		}
	}
	if len(order) == 0 {
		return false
	}
	context.user_ptr = raw_data(wants)
	slice.sort_by(order[:], proc(a, b: int) -> bool {
		wants := ([^]Fit_Want)(context.user_ptr)
		return wants[a].height < wants[b].height
	})
	best := min(f32)
	middle: f32
	for i := 0; i < len(order); {
		sum, seconds, score: f32
		first := i
		for ; i < len(order) && (i == first || wants[order[i]].height - wants[order[i - 1]].height < same); i += 1 {
			want := wants[order[i]]
			held := f32(want.last - want.first + 1) / max(take.clip.fps, 1)
			sum += want.height * held
			seconds += held
			score += held * want.carried
			// Whoever hangs does not move much.
			if limbs[want.limb].hand && hangs(body, take, limbs[want.limb], want) {
				score += held * .3
			}
			score += held * .01
		}
		height := sum / seconds
		if from, said := contact.from.?; said {
			score = -abs(height - take.ground - from / body.meters)
		} else if contact.kind == .Floor {
			score = -height
		}
		if score > best {
			best, middle = score, height
		}
	}
	// Feet that come to stand on it show where its top is; hands that hang from
	// it hold a little lower.
	stood, count: f32
	for want in wants {
		if over := want.height - middle; contact.kind != .Floor && want.contact < 0 && !limbs[want.limb].hand && want.carried > .1 && over > -same && over < 2 * same && !on_ground(body, take, want.height) {
			stood += want.height
			count += 1
		}
	}
	top := count > 0 ? stood / count : middle
	if from, said := contact.from.?; said {
		top = take.ground + from / body.meters
	}
	for &want in wants {
		if want.contact >= 0 || (abs(want.height - middle) > same && (abs(want.height - top) > same || limbs[want.limb].hand)) {
			continue
		}
		if named[want.limb] || !limbs[want.limb].hand || want.carried > .1 {
			// All by as much: how each holds it stays as it was drawn.
			want.contact, want.to = index, want.height - top + take.ground + contact.height / body.meters
		}
	}
	return true
}

// Each hold of a ladder on the nearest of its new rungs. A climb that comes
// round has to end whole rungs further than it began, so it goes faster or
// slower; that is how many times as fast.
@(private = "file")
want_rungs :: proc(body: Anim_Body, take: Anim_Take, contact: Fit_Contact, index: int, named: []bool, wants: []Fit_Want, belt: f32) -> (rate: f32) {
	rate = 1
	apart := contact.height / body.meters
	lowest := take.ground + contact.first / body.meters
	climbed := travel_up(body, take)
	climbs := take.loops && abs(climbed) > .3 * apart
	if climbs {
		rate = max(math.round(abs(climbed) / apart), 1) * apart / abs(climbed)
	}
	middle, count, across, along: f32
	for want in wants {
		if named[want.limb] && (belt != 0 || !on_ground(body, take, want.height)) {
			middle += want.height
			count += 1
		}
	}
	middle /= max(count, 1)
	// A round has no lowest rung to keep to: all its holds move together by
	// what puts them on rungs best.
	if climbs {
		for want in wants {
			if named[want.limb] && (belt != 0 || !on_ground(body, take, want.height)) {
				turn := (middle + (want.height - middle) * rate - lowest) / apart * math.TAU
				across += math.cos(turn)
				along += math.sin(turn)
			}
		}
	}
	together := climbs ? -math.atan2(along, across) / math.TAU * apart : 0
	for &want in wants {
		if !named[want.limb] || (belt == 0 && on_ground(body, take, want.height)) {
			continue
		}
		height := middle + (want.height - middle) * rate + together
		rung := math.round((height - lowest) / apart)
		want.contact, want.to = index, lowest + (belt == 0 ? max(rung, 0) : rung) * apart
	}
	return
}

// Whether a hold no contact speaks of stays where it is while the body moves:
// a foot on the ground, or one the body goes over.
@(private = "file")
stays :: proc(body: Anim_Body, take: Anim_Take, limb: Anim_Limb, want: Fit_Want) -> bool {
	return !limb.hand && (on_ground(body, take, want.height) || want.carried > .15)
}

@(private = "file")
fit_nothing_held :: proc(body: Anim_Body, take: Anim_Take, contact: Fit_Contact, named: []bool, limbs: []Anim_Limb, wants: []Fit_Want, allocator := context.allocator) -> string {
	out := strings.builder_make(allocator)
	fmt.sbprintf(&out, "%s hold nothing%s in this clip", contact.what, contact.kind == .Floor ? "" : contact.kind == .Rung ? " that stands still or goes by at one speed" : " above the floor")
	said := 0
	for want in wants {
		if said < 6 && (named[want.limb] || !limbs[want.limb].hand) {
			fmt.sbprintf(&out, "%s %s at %.2f m", said == 0 ? "; still are:" : ",", limbs[want.limb].name, (want.height - take.ground) * body.meters)
			said += 1
		}
	}
	return strings.to_string(out)
}

// While the body is over or under what was moved, it goes along with it, so
// that it passes the way it was drawn; whatever passed above still does.
@(private = "file")
fit_goes_over :: proc(body: Anim_Body, take: Anim_Take, limbs: []Anim_Limb, wants: []Fit_Want, index: int, wanted: [][3]f32, weight, least, limb_least: []f32) {
	up := body.profile.up
	frames, n, k := take.clip.frames, len(body.skeleton.bones), len(body.outline)
	fps := max(take.clip.fps, 1)
	around := int(GOES_OVER * fps)
	wide := .04 * body.profile.height
	// What each point of the skin is of: a limb, or -1 for the trunk.
	owner := make([]int, n, context.temp_allocator)
	for &o, b in owner {
		o = -1
		for limb, i in limbs {
			if anim_below(body.skeleton, b, limb.bends[0]) {
				o = i
			}
		}
	}
	lows := make([]f32, len(limbs) + 1, context.temp_allocator)
	ends := make([][2]f32, len(limbs) + 1, context.temp_allocator)
	for want in wants {
		if want.contact != index {
			continue
		}
		edge, _ := anim_touch(body, take, limbs[want.limb], (want.first + want.last) / 2)
		first, last := max(want.first - around, 0), min(want.last + around, frames - 1)
		way := take.world[last * n + body.hips].translation - take.world[first * n + body.hips].translation
		way -= up * linalg.dot(way, up)
		if linalg.length(way) < .3 * body.size {
			continue
		}
		way = linalg.normalize(way)
		rise := want.to - want.height
		for f in first ..= last {
			slice.fill(lows, max(f32))
			slice.fill(ends, [2]f32{max(f32), min(f32)})
			for p, i in body.outline {
				at := take.skin[f * k + i]
				along := linalg.dot(at - edge, way)
				o := owner[p.bone] + 1
				ends[o] = {min(ends[o][0], along), max(ends[o][1], along)}
				if abs(along) < wide {
					lows[o] = min(lows[o], linalg.dot(at, up))
				}
			}
			for low, o in lows {
				if ends[o][0] > wide || ends[o][1] < -wide {
					continue
				}
				// Over it by as much as before, or by a hand's width at least where
				// it had more.
				over := low - want.height
				need := low < max(f32) && over > -.3 * wide ? rise - max(over - .5 * wide, 0) : min(f32)
				if o == 0 {
					wanted[f] += up * rise * 4
					weight[f] += 4
					least[f] = max(least[f], need)
				} else if !limbs[o - 1].held[f] {
					at := &limb_least[(o - 1) * frames + f]
					at^ = max(at^, need)
				}
			}
		}
	}
}

// How far what a limb holds with goes about while it holds.
@(private = "file")
goes_about :: proc(body: Anim_Body, take: Anim_Take, limb: Anim_Limb, want: Fit_Want) -> (far: f32) {
	from, _ := anim_touch(body, take, limb, (want.first + want.last) / 2)
	for f in want.first ..= want.last {
		at, _ := anim_touch(body, take, limb, f)
		far = max(far, linalg.length(at - from))
	}
	return
}

// A contact as it is said: WHAT=KIND@HEIGHT, the height in metres or with m,
// cm or in behind it. A ladder's may have its lowest rung behind a plus; any
// other may say first where the hold is as drawn, as rail@1.0:1.2.
fit_contact_from :: proc(text: string, allocator := context.allocator) -> (contact: Fit_Contact, error: string) {
	HELP :: "--contact takes WHAT=KIND@HEIGHT, as hands=rail@1.2, feet=rung@0.3+0.15 or hand-left=ledge@31in"
	what, equals, rest := strings.partition(text, "=")
	kind, at, height := strings.partition(rest, "@")
	if equals == "" || at == "" || what == "" {
		return {}, HELP
	}
	contact.what = strings.clone(strings.trim_space(what), allocator)
	switch strings.to_lower(kind, context.temp_allocator) {
	case "rail":
		contact.kind = .Rail
	case "ledge":
		contact.kind = .Ledge
	case "rung":
		contact.kind = .Rung
	case "floor":
		contact.kind = .Floor
	case:
		return {}, fmt.tprintf("%s is no kind of hold: rail, ledge, rung or floor", kind)
	}
	ok := true
	if contact.kind == .Rung {
		apart, plus, first := strings.partition(height, "+")
		contact.height, ok = length_from(apart)
		if ok && plus != "" {
			contact.first, ok = length_from(first)
		}
		if ok && contact.height <= 0 {
			return {}, "a ladder's rungs are some way apart, as rung@0.3"
		}
	} else {
		from, colon, to := strings.partition(height, ":")
		if colon == "" {
			to = from
		} else {
			drawn: f32
			drawn, ok = length_from(from)
			contact.from = drawn
		}
		if ok {
			contact.height, ok = length_from(to)
		}
	}
	return contact, ok ? "" : HELP
}

// A length in metres, or with its unit behind it: m, cm or in.
length_from :: proc(text: string) -> (metres: f32, ok: bool) {
	text := text
	text = strings.trim_space(text)
	unit := f32(1)
	for u in ([?]struct {
		name:   string,
		metres: f32,
	}{{"cm", .01}, {"in", .0254}, {"m", 1}}) {
		if strings.has_suffix(text, u.name) {
			text, unit = strings.trim_space(strings.trim_suffix(text, u.name)), u.metres
			break
		}
	}
	metres, ok = strconv.parse_f32(text)
	metres *= unit
	// What it reads takes nan and inf too.
	return metres, ok && metres - metres == 0
}
