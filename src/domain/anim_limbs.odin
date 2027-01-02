package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"

import "../formats/model"

// Moving a clip's body and holding the ends of its limbs where they have to be
// while it moves: what fitting a clip to a height and mending two bodies in
// one clip have in common.

// A foot or a hand over a whole clip: where it has to be, frame by frame.
Anim_Limb :: struct {
	using end: Anim_Foot,
	hand:      bool,
	// As a user says it: hand-left, foot-front-right.
	name:      string,
	// The bones that bend, the held one last: the chain without an arm's
	// clavicle, which would leave the shoulder before the elbow bent.
	bends:     []int,
	length:    f32,
	// The skin it holds with, in Anim_Body.outline.
	touches:   []int,
	// Which way it bends, for frames on which it is straight.
	pole:      [][3]f32,
	// Whether it holds something, and how far it goes from where it was drawn.
	// Where it holds nothing it goes along with the body, all but what eases it
	// from one hold to the next.
	held:      []bool,
	move:      [][3]f32,
	// How far its bends turn about the line from its first joint to its end,
	// in radians: an elbow or a knee out of the way, the end where it was.
	swivel:    []f32,
}

// How far a limb stretches before the body goes along, as a share of its
// length: a straight knee or elbow snaps.
@(private = "file")
STRETCH :: f32(.985)
// How near its first joint a limb's end comes on its way, as a share of its
// length, where it was not drawn nearer.
@(private = "file")
FOLDED :: f32(.3)
// Seconds a limb's way from hold to hold is drawn over.
@(private = "file")
LIMB_EASE :: f32(.1)
// A limb may miss what it holds by this share of the body's size.
ANIM_REACHED :: f32(.002)

// Every foot, then every hand.
anim_limbs :: proc(body: Anim_Body, take: Anim_Take, allocator := context.allocator) -> []Anim_Limb {
	context.allocator = allocator
	limbs := make([]Anim_Limb, len(body.feet) + len(body.hands))
	rest := make([]Transform, len(body.skeleton.bones), context.temp_allocator)
	model.rest_world(body.skeleton, rest)
	n := len(body.skeleton.bones)
	for &limb, i in limbs {
		limb.hand = i >= len(body.feet)
		limb.end = limb.hand ? body.hands[i - len(body.feet)] : body.feet[i]
		limb.name = fmt.aprintf("%s-%s", limb.hand ? "hand" : "foot", limb.slot)
		limb.bends = limb.hand && len(limb.chain) >= 4 ? limb.chain[1:] : limb.chain
		for b, k in limb.bends[1:] {
			limb.length += linalg.length(take.world[b].translation - take.world[limb.bends[k]].translation)
		}
		limb.touches = limb.hand ? hand_touches(body, rest, limb.end) : limb.soles
		limb.held = make([]bool, take.clip.frames)
		limb.move = make([][3]f32, take.clip.frames)
		limb.swivel = make([]f32, take.clip.frames)

		// The bend where it is clearest, carried by what the limb hangs on.
		limb.pole = make([][3]f32, take.clip.frames)
		above := body.skeleton.bones[limb.bends[0]].parent
		most: f32
		bend: [3]f32
		for f in 0 ..< take.clip.frames {
			world := take.world[f * n:][:n]
			from, to := world[limb.bends[0]].translation, world[limb.bone].translation
			line := to - from
			out := world[limb.bends[1]].translation - from
			out -= line * (linalg.dot(out, line) / max(linalg.dot(line, line), 1e-12))
			if far := linalg.length(out); far > most {
				most = far
				bend = out / far
				if above >= 0 {
					bend = model.rotate(conj(world[above].rotation), bend)
				}
			}
		}
		for &pole, f in limb.pole {
			pole = above >= 0 ? model.rotate(take.world[f * n + above].rotation, bend) : bend
		}
	}
	return limbs
}

// The skin a hand holds with: around the roots of its fingers, where an edge
// or a bar lies in it whether the hand lies on it or hangs from it. A hand
// without fingers holds with all of itself.
@(private = "file")
hand_touches :: proc(body: Anim_Body, rest: []Transform, hand: Anim_Foot) -> []int {
	roots: [3]f32
	fingers := 0
	for b in body.children[hand.bone] {
		if body.seen[b] {
			roots += rest[b].translation
			fingers += 1
		}
	}
	if fingers < 2 {
		return hand.soles
	}
	roots /= f32(fingers)
	near := make([dynamic]int)
	for k in hand.soles {
		p := body.outline[k]
		if (p.bone == hand.bone || body.skeleton.bones[p.bone].parent == hand.bone) && linalg.length(p.rest - roots) < .6 * linalg.length(roots - rest[hand.bone].translation) {
			append(&near, k)
		}
	}
	return len(near) > 0 ? near[:] : hand.soles
}

// Where a limb touches what it holds, on a frame: the middle of the skin it
// holds with, and how high the lowest of that is.
anim_touch :: proc(body: Anim_Body, take: Anim_Take, limb: Anim_Limb, frame: int) -> (at: [3]f32, height: f32) {
	if len(limb.touches) == 0 {
		at = take.world[frame * len(body.skeleton.bones) + limb.bone].translation
		return at, linalg.dot(at, body.profile.up) - (limb.hand ? 0 : limb.clear)
	}
	height = max(f32)
	for k in limb.touches {
		p := take.skin[frame * len(body.outline) + k]
		at += p
		height = min(height, linalg.dot(p, body.profile.up))
	}
	return at / f32(len(limb.touches)), height
}

// A limb that is still against the world for a while.
Anim_Held :: struct {
	limb:        int,
	first, last: int,
	// How high what it holds is, along up.
	height:      f32,
	// How far the body went over it meanwhile, in the body's sizes: what tells
	// a hand that holds from one that only hangs still.
	carried:     f32,
}

// A hand that holds goes no faster than this, in heights a second: the rule a
// heel is found by.
@(private = "file")
HAND_STILL :: f32(.15)
// The shortest hold of a hand, and the longest slip in one, in seconds.
@(private = "file")
HAND_HELD :: f32(.1)

// Every hold of a clip, feet and hands, on the floor or off it. take must be
// one that finds feet off the floor too (uneven).
anim_find_holds :: proc(body: Anim_Body, take: Anim_Take, limbs: []Anim_Limb, allocator := context.allocator) -> []Anim_Held {
	found := make([dynamic]Anim_Held, allocator)
	frames, n := take.clip.frames, len(body.skeleton.bones)
	fps := max(take.clip.fps, 1)
	still := make([]bool, frames, context.temp_allocator)
	heights := make([dynamic]f32, context.temp_allocator)
	for limb, i in limbs {
		runs: []Contact_Interval
		if limb.hand {
			for f in 0 ..< frames {
				a, b := max(f - 1, 0), min(f + 1, frames - 1)
				from, _ := anim_touch(body, take, limb, a)
				to, _ := anim_touch(body, take, limb, b)
				still[f] = linalg.length(to - from) * fps < HAND_STILL * body.profile.height * f32(max(b - a, 1))
			}
			held := max(int(math.round(HAND_HELD * fps)), 1)
			runs = mask_intervals(still, held, held + 1, context.temp_allocator)
		} else {
			runs = take.stands[i]
		}
		for run, r in runs {
			hold := Anim_Held{limb = i, first = run.first, last = run.last}
			// The first and the last frames of a hold are still as well, but next
			// to a move.
			before, after := r > 0 ? runs[r - 1].last : -1, r + 1 < len(runs) ? runs[r + 1].first : frames
			from, _ := anim_touch(body, take, limb, run.first)
			for hold.first - 1 > before && stays_at(body, take, limb, hold.first - 1, from) {
				hold.first -= 1
			}
			to, _ := anim_touch(body, take, limb, run.last)
			for hold.last + 1 < after && stays_at(body, take, limb, hold.last + 1, to) {
				hold.last += 1
			}
			clear(&heights)
			start := take.world[hold.first * n + limb.bends[0]].translation
			for f in hold.first ..= hold.last {
				_, height := anim_touch(body, take, limb, f)
				append(&heights, height)
				hold.carried = max(hold.carried, linalg.length(take.world[f * n + limb.bends[0]].translation - start) / body.size)
			}
			slice.sort(heights[:])
			hold.height = heights[len(heights) / 2]
			append(&found, hold)
		}
	}
	return found[:]
}

@(private = "file")
stays_at :: proc(body: Anim_Body, take: Anim_Take, limb: Anim_Limb, frame: int, place: [3]f32) -> bool {
	at, _ := anim_touch(body, take, limb, frame)
	return linalg.length(at - place) < .003 * body.profile.height
}

// A clip whose body goes along shift (one for each frame) while its limbs go
// where their own moves say. misses says how far each limb's end is from
// there, limb after limb, where it is too short.
anim_move :: proc(body: Anim_Body, take: Anim_Take, limbs: []Anim_Limb, shift: [][3]f32, allocator := context.allocator) -> (clip: Clip, misses: []f32) {
	clip = clone_clip(take.clip, allocator)
	frames, n := clip.frames, len(body.skeleton.bones)
	misses = make([]f32, frames * len(limbs), allocator)
	local := make([]Transform, n, context.temp_allocator)
	world := make([]Transform, n, context.temp_allocator)
	goals := make([dynamic]Anim_Goal, context.temp_allocator)
	follows := anim_followers(body, take, limbs, context.temp_allocator)
	for f in 0 ..< frames {
		anim_frame(clip, f, local)
		anim_world(body.skeleton, local, world)
		anim_shift(body.skeleton, local, world, body.hips, shift[f])
		clear(&goals)
		for limb in limbs {
			if linalg.length(limb.move[f] - shift[f]) > 1e-5 * body.size {
				was := take.world[f * n + limb.bone]
				append(&goals, Anim_Goal{chain = limb.bends, at = was.translation + limb.move[f], rotation = was.rotation, pole = limb.pole[f]})
			}
		}
		anim_hold(body.skeleton, local, world, goals[:])
		for limb in limbs {
			if abs(limb.swivel[f]) < 1e-4 {
				continue
			}
			first, end := limb.bends[0], world[limb.bone]
			axis := linalg.normalize0(end.translation - world[first].translation)
			turned := linalg.quaternion_angle_axis_f32(limb.swivel[f], axis) * world[first].rotation
			above := body.skeleton.bones[first].parent
			local[first].rotation = linalg.normalize(above < 0 ? turned : conj(world[above].rotation) * turned)
			anim_world(body.skeleton, local, world)
			local[limb.bone].rotation = linalg.normalize(conj(world[body.skeleton.bones[limb.bone].parent].rotation) * end.rotation)
			anim_world(body.skeleton, local, world)
		}
		for follow in follows {
			wanted := model.transform_mul(world[limbs[follow.limb].bone], follow.offset)
			parent := body.skeleton.bones[follow.bone].parent
			local[follow.bone] = parent < 0 ? wanted : model.transform_mul(model.transform_inverse(world[parent]), wanted)
			anim_world(body.skeleton, local, world)
		}
		for limb, i in limbs {
			misses[i * frames + f] = linalg.length(world[limb.bone].translation - take.world[f * n + limb.bone].translation - limb.move[f])
		}
		anim_set_frame(&clip, f, local)
	}
	return
}

// A bone without skin that lies on a limb's end on every frame though it does
// not hang on it: a target the game's own IK pulls that end to.
@(private = "file")
Anim_Follow :: struct {
	bone, limb: int,
	offset:     Transform,
}

@(private = "file")
anim_followers :: proc(body: Anim_Body, take: Anim_Take, limbs: []Anim_Limb, allocator := context.allocator) -> []Anim_Follow {
	found := make([dynamic]Anim_Follow, allocator)
	n := len(body.skeleton.bones)
	for b in 0 ..< n {
		if body.seen[b] {
			continue
		}
		search: for limb, i in limbs {
			if anim_below(body.skeleton, b, limb.bone) {
				continue
			}
			for f in 0 ..< take.clip.frames {
				if linalg.length(take.world[f * n + b].translation - take.world[f * n + limb.bone].translation) > 1e-3 * body.size {
					continue search
				}
			}
			append(&found, Anim_Follow{b, i, model.transform_mul(model.transform_inverse(take.world[limb.bone]), take.world[b])})
			break
		}
	}
	return found[:]
}

// A smooth path through what some frames ask for, each as hard as its weight
// says, over about so many seconds; frames that ask for nothing lie on the way
// between those that do, or go back to none where rests is set. A clip that
// comes round has a path that does.
anim_smooth :: proc(wanted: [][3]f32, weight: []f32, fps, seconds: f32, comes_round, rests: bool, allocator := context.allocator) -> [][3]f32 {
	path := slice.clone(wanted, allocator)
	// The last frame of a round is its first again.
	frames := comes_round ? len(path) - 1 : len(path)
	if frames < 3 {
		return path
	}
	fit := time_fit_make(frames, max(seconds * fps, 1), comes_round, context.temp_allocator)
	weight := weight
	if !rests {
		// Frames that ask for nothing are held a little to the straight way
		// between those that do.
		weight = slice.clone(weight, context.temp_allocator)
		fit.mu = 0
		last := -1
		for f in 0 ..= frames {
			if f < frames && weight[f] <= 0 {
				continue
			}
			for g in last + 1 ..< f {
				from, to := path[max(last, 0)], path[min(f, frames - 1)]
				if last < 0 {
					from = to
				} else if f == frames {
					to = from
				}
				path[g] = f < frames || last >= 0 ? linalg.lerp(from, to, f32(g - last) / f32(f - last)) : 0
				weight[g] = 1e-3
			}
			last = f
		}
	}
	time_fit_factor(&fit, weight)
	time_fit_series(&fit, weight, path[:frames], 1, 0)
	if comes_round {
		path[frames] = path[0]
	}
	return path
}

// The body's path over a clip: smooth, near what some frames want of it as hard
// as their weight says, at least so high, and with every held limb in reach of
// what it holds. goes is what it goes along by each frame already, which wanted
// and least are told without.
@(private)
anim_path :: proc(body: Anim_Body, take: Anim_Take, limbs: []Anim_Limb, wanted: [][3]f32, weight, least: []f32, goes: [3]f32, seconds: f32, round, rests: bool, allocator := context.allocator) -> [][3]f32 {
	up := body.profile.up
	fps := max(take.clip.fps, 1)
	wanted, weight := wanted, weight
	wanted, weight = slice.clone(wanted, context.temp_allocator), slice.clone(weight, context.temp_allocator)
	path := anim_smooth(wanted, weight, fps, seconds, round, rests, context.temp_allocator)
	// What has to be outweighs what is only wanted.
	most := f32(1e4)
	for w in weight {
		most = max(most, 100 * w)
	}
	for _ in 0 ..< 40 {
		off := false
		for p, f in path {
			at := p
			for _ in 0 ..< 16 {
				if rise := linalg.dot(at, up); rise < least[f] {
					at += up * (least[f] - rise)
				}
				at = in_reach(body, take, limbs, f, at, goes * f32(f))
			}
			if linalg.length(at - p) > .2 * ANIM_REACHED * body.size {
				wanted[f], weight[f] = at, clamp(weight[f] * 3, 4, most)
				off = true
			}
		}
		if !off {
			break
		}
		path = anim_smooth(wanted, weight, fps, seconds, round, rests, context.temp_allocator)
	}
	out := slice.clone(path, allocator)
	for &p, f in out {
		p += goes * f32(f)
	}
	return out
}

// The body's place nearest to at from where every held limb reaches what it
// holds: along is what it goes by already.
@(private = "file")
in_reach :: proc(body: Anim_Body, take: Anim_Take, limbs: []Anim_Limb, f: int, at, along: [3]f32) -> [3]f32 {
	n := len(body.skeleton.bones)
	at := at
	for limb in limbs {
		if !limb.held[f] {
			continue
		}
		joint, end := take.world[f * n + limb.bends[0]].translation, take.world[f * n + limb.bone].translation
		far := max(STRETCH * limb.length, linalg.length(end - joint))
		line := end + limb.move[f] - joint - along - at
		if long := linalg.length(line); long > far {
			at += line * (1 - far / long)
		}
	}
	return at
}

// Where a limb goes on the frames it holds nothing: along with the body, eased
// from what it held to what it holds next, over what it has to pass and not
// through the floor. push is what it gives way by, frame by frame, if it does,
// and from the first to before the second of alone it goes as it was drawn.
@(private)
anim_limb_way :: proc(body: Anim_Body, take: Anim_Take, limb: ^Anim_Limb, shift: [][3]f32, least: []f32, round, floor: bool, push: [][3]f32 = nil, alone := [2]int{}) {
	up := body.profile.up
	frames, n := len(shift), len(body.skeleton.bones)
	wanted := make([][3]f32, frames, context.temp_allocator)
	weight := make([]f32, frames, context.temp_allocator)
	for f in 0 ..< frames {
		if limb.held[f] {
			wanted[f], weight[f] = limb.move[f] - shift[f], 1e4
			continue
		}
		if push != nil && push[f] != {} {
			wanted[f], weight[f] = push[f], math.pow(LIMB_EASE * max(take.clip.fps, 1), 4)
		} else if f >= alone[0] && f < alone[1] {
			weight[f] = math.pow(LIMB_EASE * max(take.clip.fps, 1), 4)
		}
		if floor && !limb.hand {
			_, low := anim_touch(body, take, limb^, f)
			least[f] = max(least[f], min(take.ground - low, 0))
		}
	}
	own: [][3]f32
	for _ in 0 ..< 12 {
		own = anim_smooth(wanted, weight, max(take.clip.fps, 1), LIMB_EASE, round, true, context.temp_allocator)
		off := false
		for f in 0 ..< frames {
			if short := least[f] - linalg.dot(own[f] + shift[f], up); !limb.held[f] && short > .2 * ANIM_REACHED * body.size {
				wanted[f] = own[f] + up * short
				weight[f] = clamp(weight[f] * 4, 4, 1e4)
				off = true
			}
		}
		if !off {
			break
		}
	}
	for f in 0 ..< frames {
		if limb.held[f] {
			continue
		}
		limb.move[f] = shift[f] + own[f]
		// No straighter than a limb goes that is to bend again, and not folded
		// so far that it turns over.
		joint, end := take.world[f * n + limb.bends[0]].translation, take.world[f * n + limb.bone].translation
		line := end + own[f] - joint
		drawn := linalg.length(end - joint)
		far := max(STRETCH * limb.length, drawn)
		near := min(FOLDED * limb.length, drawn)
		if long := linalg.length(line); long > far {
			limb.move[f] -= line * (1 - far / long)
		} else if long < near && long > 1e-6 {
			limb.move[f] += line * (near / long - 1)
		}
	}
}

// The findings of after that before did not have, or not as badly. near is how
// many frames apart two may be and still be one, any number without it.
anim_new_findings :: proc(before, after: []Anim_Finding, allocator := context.allocator, near := max(int) / 2) -> []Anim_Finding {
	found := make([dynamic]Anim_Finding, allocator)
	search: for f in after {
		for old in before {
			if old.kind == f.kind && old.part == f.part && old.severity >= f.severity && old.value * 1.25 >= f.value && old.first - near <= f.last && f.first - near <= old.last {
				continue search
			}
		}
		append(&found, f)
	}
	return found[:]
}
