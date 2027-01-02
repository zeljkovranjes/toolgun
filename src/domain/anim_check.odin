package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"

// Looks through a clip for what an eye would stop at: bones that tremble,
// feet that slide or hang in the air while they stand, parts in each other or
// in the floor, and ends that do not meet. Lengths are judged against the
// body's size and a turn by how far it moves the skin, so a mouse and a giant
// are held to the same rule.

Anim_Kind :: enum u8 {
	// A bone turning back and forth from frame to frame.
	Shake,
	// One kick of a bone with nothing that struck it.
	Jolt,
	// A bone turned over from one frame to the next.
	Flip,
	// A foot that moves along, off or about the ground it stands on.
	Slide,
	Float,
	Twist,
	// The skin under the ground.
	Floor,
	// A part inside another.
	Through,
	// A loop that does not go on as it began.
	Seam,
	// A clip that does not begin or end in the pose of the one it joins.
	Join,
	// A body its feet could not carry, or that does not fall as one.
	Balance,
	Fall,
}

Anim_Severity :: enum u8 {
	// A question, or something measured.
	Note,
	Warning,
	Fault,
}

Anim_Finding :: struct {
	kind:        Anim_Kind,
	severity:    Anim_Severity,
	clip:        string,
	// The bone, limb or pair of parts.
	part:        string,
	// The frames it lasts, and the worst of them (a fraction of a frame when
	// it is worst between two).
	first, last: int,
	frame:       f32,
	// What was measured and the most it may be: millimetres, or degrees for
	// Flip and Twist and body weights for Balance.
	value:       f32,
	limit:       f32,
	// What else there is to say: the clip it joins, or for a Seam without a
	// part what the model has it do though the contract says otherwise: "loops"
	// or "once".
	other:       string,
	// Which of the clips given it is in, where there are several.
	take:        int,
	// For Balance: which way it tips.
	tips:        Anim_Tips,
}

// How a body tips at a moment: its weight and its motion press on the ground at
// a point outside what it stands on.
Anim_Tips :: struct {
	// Along the ground: how far ahead and to its left that point is from the
	// nearest edge, in millimetres. Both are 0 where it is inside and the body
	// turns or stops harder than what it stands on can push.
	ahead, left: f32,
	// How many times longer the move would have to take for the point to come
	// in; 0 where the weight is outside however slowly it goes.
	slower:      f32,
	// The moment this is at.
	frame:       int,
}

anim_with_finding :: proc(found: []Anim_Finding, f: Anim_Finding, allocator := context.allocator) -> []Anim_Finding {
	all := make([]Anim_Finding, len(found) + 1, allocator)
	copy(all, found)
	all[len(found)] = f
	return all
}

// The most each fault may measure. Lengths are shares of Anim_Body.size; 0
// stands for the default everywhere.
Anim_Limits :: struct {
	shake:      f32,
	jolt:       f32,
	// Degrees.
	flip:       f32,
	slide:      f32,
	float:      f32,
	// Degrees.
	twist:      f32,
	floor:      f32,
	through:    f32,
	seam:       f32,
	join:       f32,
	// Body weights the feet may fail to give.
	balance:    f32,
	// Metres a second squared a fall may be off.
	fall:       f32,
}

ANIM_LIMITS :: Anim_Limits {
	shake   = .012,
	jolt    = .06,
	flip    = 150,
	slide   = .03,
	float   = .04,
	twist   = 15,
	floor   = .03,
	through = .05,
	seam    = .01,
	join    = .02,
	balance = .25,
	fall    = 3,
}

// The contract's limits, the defaults where it has none.
anim_limits :: proc(own: Anim_Limits) -> (limits: Anim_Limits) {
	limits = ANIM_LIMITS
	pick :: proc(to: ^f32, own: f32) {
		if own > 0 {
			to^ = own
		}
	}
	pick(&limits.shake, own.shake)
	pick(&limits.jolt, own.jolt)
	pick(&limits.flip, own.flip)
	pick(&limits.slide, own.slide)
	pick(&limits.float, own.float)
	pick(&limits.twist, own.twist)
	pick(&limits.floor, own.floor)
	pick(&limits.through, own.through)
	pick(&limits.seam, own.seam)
	pick(&limits.join, own.join)
	pick(&limits.balance, own.balance)
	pick(&limits.fall, own.fall)
	return
}

// Times over its limit at which something is a fault and no longer a warning,
// set so that the s&box install's own clips and good motion capture have none
// that an eye would not find too.
@(private = "file")
CLEARLY := #partial [Anim_Kind]f32 {
	.Shake   = 2.5,
	.Jolt    = 4,
	.Slide   = 3.5,
	.Float   = 3.5,
	.Floor   = 2.7,
	.Through = 2.6,
	.Seam    = 5,
}

// How bad a value over its limit is. A limit of the user's own is meant as it
// is said.
@(private = "file")
anim_grade :: proc(kind: Anim_Kind, value, limit, own: f32) -> Anim_Severity {
	return own > 0 || value > limit * CLEARLY[kind] ? .Fault : .Warning
}

// Whether a clip is a set of poses, one a frame, as an aim matrix or a sheet
// of hand poses is: between its frames there is no motion to judge.
anim_is_poses :: proc(body: Anim_Body, take: Anim_Take) -> bool {
	name := strings.to_lower(take.clip.name, context.temp_allocator)
	for word in ([?]string{"matrix", "handposes", "hand_poses"}) {
		if strings.contains(name, word) {
			return true
		}
	}
	frames, n := take.clip.frames, len(body.skeleton.bones)
	if frames < 3 {
		return true
	}
	// Most frames a jump away from both their neighbours.
	jumps := 0
	for f in 1 ..< frames - 1 {
		far: f32
		for b in 0 ..< n {
			p := take.world[f * n + b].translation
			far = max(far, linalg.length(take.world[(f + 1) * n + b].translation - 2 * p + take.world[(f - 1) * n + b].translation))
		}
		jumps += int(far > .35 * body.size)
	}
	return jumps * 2 > frames
}

// Everything wrong with one clip by itself. What it joins is anim_joins'.
anim_check :: proc(body: Anim_Body, take: Anim_Take, allocator := context.allocator) -> []Anim_Finding {
	found := make([dynamic]Anim_Finding, allocator)
	if take.clip.frames < 2 || body.size <= 0 {
		return found[:]
	}
	if anim_is_poses(body, take) {
		return found[:]
	}
	limits := anim_limits(body.contract.limits)
	anim_check_shake(body, take, limits, &found)
	anim_check_flips(body, take, limits, &found)
	anim_check_feet(body, take, limits, &found)
	anim_check_parts(body, take, limits, &found)
	if take.loops {
		anim_check_seam(body, take, limits, &found)
	}
	kept := 0
	for f in found {
		if f.kind not_in take.rule.ignore {
			found[kept] = f
			found[kept].clip = take.clip.name
			kept += 1
		}
	}
	resize(&found, kept)
	return found[:]
}

// Seconds around a footfall in which a jolt has its cause.
@(private = "file")
STRUCK :: f32(.05)

// Changes of speed back and forth in a row that make a tremble: two whole
// swings, in which the bone itself turns back at least REVERSALS times. A
// quick move turns round once, a blow and its rebound twice, and a leg swung
// through in a few frames of a slow clip changes speed back and forth without
// ever turning back. ROUGH of them are a tremble whatever they ride on.
@(private = "file")
SWINGS :: 4
// Times faster than any frame around it that a kick is.
@(private = "file")
STANDS_OUT :: f32(2)
@(private = "file")
REVERSALS :: 3
@(private = "file")
ROUGH :: 8

// Each bone's own skin farthest from its joint, in the outline; -1 for a bone
// with none, whose joint stands for it.
@(private = "file")
anim_tips :: proc(body: Anim_Body) -> []int {
	n := len(body.skeleton.bones)
	rest := make([]Transform, n, context.temp_allocator)
	model.rest_world(body.skeleton, rest)
	tips := make([]int, n, context.temp_allocator)
	slice.fill(tips, -1)
	for p, i in body.outline {
		if old := tips[p.bone]; old < 0 || linalg.length(p.rest - rest[p.bone].translation) > linalg.length(body.outline[old].rest - rest[p.bone].translation) {
			tips[p.bone] = i
		}
	}
	return tips
}

@(private = "file")
anim_check_shake :: proc(body: Anim_Body, take: Anim_Take, limits: Anim_Limits, found: ^[dynamic]Anim_Finding) {
	clip := take.clip
	frames, n := clip.frames, clip.bone_count
	if frames < 4 {
		return
	}
	struck := make([]bool, frames, context.temp_allocator)
	around := int(math.ceil(STRUCK * clip.fps))
	for runs in take.stands {
		for run in runs {
			for at in ([2]int{run.first, run.last}) {
				for f in max(at - around, 0) ..= min(at + around, frames - 1) {
					struck[f] = true
				}
			}
		}
	}
	// How the move of each bone's farthest skin changes from one frame to the
	// next: change[f] is what frame f does to it. The skin and not the bone's
	// turn, since a forearm that twists back what its upper arm twisted does
	// not show.
	change := make([][3]f32, frames, context.temp_allocator)
	size := make([]f32, frames, context.temp_allocator)
	// The move itself from each frame to the next.
	moved := make([][3]f32, frames, context.temp_allocator)
	path := make([][3]f32, frames, context.temp_allocator)
	near := make([dynamic]f32, context.temp_allocator)
	tips := anim_tips(body)
	// The frames a bone was found at fault on: what hangs on it shakes with it
	// and is not named again.
	blamed := make([]bool, n * frames, context.temp_allocator)
	for bone, b in body.skeleton.bones[:min(n, len(body.skeleton.bones))] {
		if !body.seen[b] {
			continue
		}
		change[0], change[frames - 1] = {}, {}
		size[0], size[frames - 1] = 0, 0
		// Where the body goes is its own; a limb is seen against the body.
		own := bone.parent < 0 || b == body.hips || anim_below(body.skeleton, body.hips, b)
		for f in 0 ..< frames {
			at := take.world[f * n + b].translation
			if tips[b] >= 0 {
				at = take.skin[f * len(body.outline) + tips[b]]
			}
			path[f] = own ? at : at - take.world[f * n + body.hips].translation
			if bone.parent >= 0 {
				blamed[b * frames + f] = blamed[bone.parent * frames + f]
			}
		}
		for f in 0 ..< frames - 1 {
			moved[f] = path[f + 1] - path[f]
		}
		for f in 1 ..< frames - 1 {
			change[f] = moved[f] - moved[f - 1]
			size[f] = linalg.length(change[f])
		}
		least := limits.shake * body.size
		opposed := proc(a, b: [3]f32, la, lb, least: f32) -> bool {
			return la > least && lb > least && linalg.dot(a, b) < -.5 * la * lb
		}
		for f := 1; f < frames - 1; {
			if f + 1 >= frames - 1 || !opposed(change[f], change[f + 1], size[f], size[f + 1], least) {
				f += 1
				continue
			}
			first, worst := f, f
			for f + 1 < frames - 1 && opposed(change[f], change[f + 1], size[f], size[f + 1], least) {
				f += 1
				if size[f] > size[worst] {
					worst = f
				}
			}
			swings := f - first + 1
			f += 1
			if blamed[b * frames + worst] {
				continue
			}
			blame :: proc(blamed: []bool, first, last: int) {
				for g in max(first - 1, 0) ..= min(last + 1, len(blamed) - 1) {
					blamed[g] = true
				}
			}
			back := 0
			for g in first ..< first + swings {
				back += int(linalg.dot(moved[g - 1], moved[g]) < 0)
			}
			if swings >= ROUGH || (swings >= SWINGS && back >= REVERSALS) {
				// What dangles alone may flutter; what carries others is the body.
				blame(blamed[b * frames:][:frames], first, first + swings)
				append(found, Anim_Finding {
					kind     = .Shake,
					severity = body.carried[b] > 2 ? anim_grade(.Shake, size[worst], least, body.contract.limits.shake) : .Warning,
					part     = bone.name,
					first    = first,
					last     = first + swings - 1,
					frame    = f32(worst),
					value    = anim_mm(body, size[worst] * .25),
					limit    = anim_mm(body, least * .25),
				})
				continue
			}
			// A kick stands out from the frames around it, in how fast it goes
			// and in how that changes; a fast swing has as much before and after.
			clear(&near)
			peak, others: f32
			for g in max(1, first - 5) ..= min(frames - 2, first + swings + 4) {
				if g < first || g >= first + swings {
					append(&near, size[g])
				}
				if fast := linalg.length(moved[g]); g >= first - 1 && g < first + swings {
					peak = max(peak, fast)
				} else {
					others = max(others, fast)
				}
			}
			slice.sort(near[:])
			usual := len(near) > 0 ? near[len(near) / 2] : 0
			if size[worst] > limits.jolt * body.size && size[worst] > 5 * usual && peak > STANDS_OUT * others && !struck[worst] {
				// A kick comes back to where the bone was; a punch goes one way and
				// is meant more often than not.
				there, back: f32
				for g in first ..< min(first + swings + 1, frames) {
					back = linalg.length(path[g] - path[first - 1])
					there = max(there, back)
				}
				returns := back < .5 * there
				blame(blamed[b * frames:][:frames], first, first + swings)
				append(found, Anim_Finding {
					kind     = .Jolt,
					severity = body.carried[b] > 2 && returns ? anim_grade(.Jolt, size[worst], limits.jolt * body.size, body.contract.limits.jolt) : .Warning,
					part     = bone.name,
					first    = first,
					last     = first + swings - 1,
					frame    = f32(worst),
					value    = anim_mm(body, size[worst]),
					limit    = anim_mm(body, limits.jolt * body.size),
				})
			}
		}
	}
}

// The seconds a flip takes, as at 30 frames a second: a clip with more frames
// may have it over several of them.
@(private = "file")
FLIP_TIME :: f32(1. / 30)
// Degrees a second under which a turn is no flip: where a clip has few frames
// for its length a bone may well come round between two of them.
@(private = "file")
FLIP_SPEED :: f32(2000)
// The share of it that the bone turns in the same time just before or after
// when it is a quick move: a punch and a spin gather speed and lose it.
@(private = "file")
FLIP_ALONE :: f32(.5)
// Times in a row a bone may be over the limit: a flip, and back again. What does
// it more often spins, like a propeller.
@(private = "file")
FLIP_BACK :: 2
// What swings out between the two poses, as a share of the body's size: less is
// not seen, and with more of it on a bone that carries others it is a fault.
@(private = "file")
FLIP_SEEN :: f32(.01)
@(private = "file")
FLIP_LARGE :: f32(.03)
// A bone this small in the model has been scaled away: it has no turn.
@(private = "file")
FLIP_GONE :: f32(.05)

// Bones that turn over against their parents, which no move does in so short a
// time. Two poses may look alike but for that, as when a limb is turned about
// its own length and the next bone back: between them, where a game blends, it
// swings round. Which sign a file gives the same turn says nothing.
@(private = "file")
anim_check_flips :: proc(body: Anim_Body, take: Anim_Take, limits: Anim_Limits, found: ^[dynamic]Anim_Finding) {
	clip := take.clip
	n, frames := clip.bone_count, clip.frames
	fps := clip.fps > 0 ? clip.fps : 30
	wide := max(int(math.round(FLIP_TIME * fps)), 1)
	// In fewer frames there is nothing to tell a flip from: an aim up and down.
	if frames < 5 * wide || 180 * fps / f32(wide) < FLIP_SPEED {
		return
	}
	gone :: proc(body: Anim_Body, take: Anim_Take, f, b: int) -> bool {
		scale := take.world[f * len(body.skeleton.bones) + b].scale
		return max(abs(scale.x), abs(scale.y), abs(scale.z)) < FLIP_GONE
	}
	turns := make([]f32, frames - wide, context.temp_allocator)
	// The frames a bone is turned over on, or one it hangs on: that is one flip.
	over := make([]bool, n * frames, context.temp_allocator)
	half := make([]Transform, n, context.temp_allocator)
	for bone, b in body.skeleton.bones[:min(n, len(body.skeleton.bones))] {
		if bone.parent >= 0 {
			copy(over[b * frames:][:frames], over[bone.parent * frames:][:frames])
		}
		if !body.seen[b] {
			continue
		}
		most: f32
		for &turn, f in turns {
			turn = rotation_degrees(clip.rotations[f * n + b], clip.rotations[(f + wide) * n + b])
			most = max(most, turn)
		}
		if most <= limits.flip {
			continue
		}
		outer: for turn, f in turns {
			if turn <= limits.flip || turn * fps / f32(wide) < FLIP_SPEED || over[b * frames + f] {
				continue
			}
			// The steps of this length about it.
			times := 1
			around: f32
			for k in -3 ..= 3 {
				g := f + k * wide
				if k == 0 || g < 0 || g >= len(turns) {
					continue
				}
				if turns[g] > limits.flip {
					times += 1
				} else if abs(k) <= 2 {
					around = max(around, turns[g])
				}
			}
			for g in f + 1 ..< min(f + wide, len(turns)) {
				if turns[g] > turn {
					continue outer
				}
			}
			if times > FLIP_BACK || around > FLIP_ALONE * turn || gone(body, take, f, b) || gone(body, take, f + wide, b) {
				continue
			}
			swings := anim_swing(body, take, f, f + wide, b, half)
			if swings < FLIP_SEEN * body.size {
				continue
			}
			for g in max(f - wide, 0) ..= min(f + 2 * wide, frames - 1) {
				over[b * frames + g] = true
			}
			own := body.contract.limits.flip
			append(found, Anim_Finding {
				kind     = .Flip,
				severity = own > 0 || swings > FLIP_LARGE * body.size && body.carried[b] > 2 ? .Fault : .Warning,
				part     = bone.name,
				first    = f,
				last     = f + wide,
				frame    = f32(f) + f32(wide) / 2,
				value    = turn,
				limit    = limits.flip,
			})
		}
	}
	// A bone that is turned over jolts, too: that is the same fault.
	kept := 0
	for f in found {
		same := false
		for flip in found {
			same ||= flip.kind == .Flip && (f.kind == .Jolt || f.kind == .Shake) && f.part == flip.part && f.first <= flip.last + 1 && f.last >= flip.first - 1
		}
		if !same {
			found[kept] = f
			kept += 1
		}
	}
	resize(found, kept)
}

// How far what hangs on a bone is from the straight way between two frames when
// they are blended half and half, as a game does: the farthest of its skin, or
// of the joints where there is none. half has room for a pose.
@(private = "file")
anim_swing :: proc(body: Anim_Body, take: Anim_Take, from, to, bone: int, half: []Transform) -> (most: f32) {
	n, k := take.clip.bone_count, len(body.outline)
	clip := take.clip
	for b, i in body.skeleton.bones[:n] {
		x, y := from * n + i, to * n + i
		local := Transform {
			translation = (clip.translations[x] + clip.translations[y]) / 2,
			rotation    = linalg.normalize(linalg.quaternion_slerp(clip.rotations[x], clip.rotations[y], .5)),
			scale       = (clip.scales[x] + clip.scales[y]) / 2,
		}
		half[i] = b.parent < 0 ? local : model.transform_mul(half[b.parent], local)
		if k == 0 && anim_below(body.skeleton, i, bone) {
			most = max(most, linalg.length(half[i].translation - (take.world[x].translation + take.world[y].translation) / 2))
		}
	}
	for p, i in body.outline {
		if !anim_below(body.skeleton, p.bone, bone) {
			continue
		}
		// By the bone that moves it most, which is as good as all for this.
		on := model.transform_point(model.transform_inverse(take.world[from * n + p.bone]), take.skin[from * k + i])
		middle := (take.skin[from * k + i] + take.skin[to * k + i]) / 2
		most = max(most, linalg.length(model.transform_point(half[p.bone], on) - middle))
	}
	return
}

// Soles this close to the lowest one (a share of the body's size) press on the
// ground with it.
@(private = "file")
PRESSES :: f32(.02)

// How a foot moves over the ground from a frame to the next: as the point of
// its sole does that moves least, about which the rest may turn.
@(private = "file")
anim_sole_move :: proc(body: Anim_Body, take: Anim_Take, foot: Anim_Foot, frame: int, lowest: f32) -> (move: [3]f32) {
	up := body.profile.up
	n := len(body.skeleton.bones)
	flat :: proc(d, up: [3]f32) -> [3]f32 {
		return d - up * linalg.dot(d, up)
	}
	belt := take.belt / (take.clip.fps > 0 ? take.clip.fps : 30)
	// Under the ankle, too, which a foot standing flat turns about.
	move = flat(take.world[(frame + 1) * n + foot.bone].translation - take.world[frame * n + foot.bone].translation - belt, up)
	for i in 0 ..< len(foot.soles) {
		at := anim_sole(body, take, foot, frame, i)
		if linalg.dot(at, up) - lowest > PRESSES * body.size {
			continue
		}
		if d := flat(anim_sole(body, take, foot, frame + 1, i) - at - belt, up); linalg.length2(d) < linalg.length2(move) {
			move = d
		}
	}
	return
}

@(private = "file")
anim_check_feet :: proc(body: Anim_Body, take: Anim_Take, limits: Anim_Limits, found: ^[dynamic]Anim_Finding) {
	up := body.profile.up
	n := len(body.skeleton.bones)
	fps := take.clip.fps > 0 ? take.clip.fps : 30
	// A foot is not still on the frames it lands and lifts on.
	edge := max(int(math.round(.04 * fps)), 1)
	for foot, i in body.feet {
		for run in take.stands[i] {
			first, last := run.first, run.last
			if first > 0 {
				first += edge
			}
			if last < take.clip.frames - 1 {
				last -= edge
			}
			if last - first < 2 {
				continue
			}
			// The path of whatever it presses on, so that a foot may roll from
			// heel to toe and turn on any point of its sole.
			path := make([][3]f32, last - first + 1, context.temp_allocator)
			highest, highest_at := f32(0), first
			for f in first ..= last {
				_, height := anim_lowest_sole(body, take, foot, f)
				if over := height - take.ground; over > highest {
					highest, highest_at = over, f
				}
				if f < last {
					path[f - first + 1] = path[f - first] + anim_sole_move(body, take, foot, f, height)
				}
			}
			slide, slide_at := f32(0), first
			step := max(1, len(path) / 128)
			for a := 0; a < len(path); a += step {
				for b := a + step; b < len(path); b += step {
					if far := linalg.length(path[b] - path[a]); far > slide {
						slide, slide_at = far, first + b
					}
				}
			}
			// A foot that is a bone apart from its leg turns by itself.
			stands := foot.loose >= 0 ? foot.loose : foot.bone
			turned, least, most: f32
			twist_at := first
			for f in first ..< last {
				turned += anim_turn_about(take.world[(f + 1) * n + stands].rotation * conj(take.world[f * n + stands].rotation), up)
				least, most = min(least, turned), max(most, turned)
				if turned == least || turned == most {
					twist_at = f + 1
				}
			}
			twist := (most - least) * math.DEG_PER_RAD
			add :: proc(found: ^[dynamic]Anim_Finding, kind: Anim_Kind, part: string, first, last, at: int, value, limit, own: f32) {
				if value > limit {
					append(found, Anim_Finding{kind = kind, severity = anim_grade(kind, value, limit, own), part = part, first = first, last = last, frame = f32(at), value = value, limit = limit})
				}
			}
			add(found, .Slide, foot.slot, first, last, slide_at, anim_mm(body, slide), anim_mm(body, limits.slide * body.size), body.contract.limits.slide)
			if !take.rule.uneven {
				add(found, .Float, foot.slot, first, last, highest_at, anim_mm(body, highest), anim_mm(body, limits.float * body.size), body.contract.limits.float)
			}
			// A dancer turns on the ball of a foot: asked about, no fault.
			if twist > limits.twist {
				append(found, Anim_Finding{kind = .Twist, severity = body.contract.limits.twist > 0 ? .Fault : .Warning, part = foot.slot, first = first, last = last, frame = f32(twist_at), value = twist, limit = limits.twist})
			}
		}
	}
}

// Poses looked at for each frame, those between two frames too: a hand can
// pass through a leg from one frame to the next.
@(private = "file")
BETWEEN :: 2

// How much deeper than others a leg may be in the trunk.
@(private = "file")
FOLDS :: f32(1.5)

// Two parts where they are deepest in each other: part is the one whose skin is
// inside the other.
@(private = "file")
Parts_Deep :: struct {
	depth:        f32,
	part, inside: i32,
}

// For every frame of a clip, each pair of parts that are in each other and may
// not be: at the lower's number times how many there are, and the higher's.
@(private = "file")
parts_overlaps :: proc(body: Anim_Body, clip: Clip, options: Check_Options) -> []Parts_Deep {
	Work :: struct {
		body:    Contact_Body,
		clip:    Clip,
		options: Check_Options,
		parts:   int,
		meant:   []bool,
		deepest: []Parts_Deep,
		poses:   []Body_Pose,
		hits:    [][dynamic]Body_Hit,
	}
	temp := context.temp_allocator
	parts := len(body.volumes.parts)
	workers := parallel_workers(clip.frames, options.threads, 16)
	w := Work {
		body    = body.volumes,
		clip    = clip,
		options = options,
		parts   = parts,
		meant   = make([]bool, parts * parts, temp),
		deepest = make([]Parts_Deep, clip.frames * parts * parts, temp),
		poses   = make([]Body_Pose, workers + 1, temp),
		hits    = make([][dynamic]Body_Hit, workers + 1, temp),
	}
	for a in 0 ..< parts {
		for b in a ..< parts {
			w.meant[a * parts + b] = anim_may_touch(body, anim_part_name(body, a), anim_part_name(body, b))
		}
	}
	for &pose in w.poses {
		pose = body_pose_make(body.volumes, temp)
	}
	parallel_for(clip.frames, workers, &w, proc(data: rawptr, worker, g: int) {
		w := (^Work)(data)
		hits := &w.hits[worker]
		// Each worker's own, from its thread's allocator: they grow.
		if hits.allocator.procedure == nil {
			hits^ = make([dynamic]Body_Hit, 0, 1024, context.temp_allocator)
		}
		body_pose_frame(w.body, w.clip, g, &w.poses[worker])
		body_penetrations(w.body, &w.poses[worker], w.options, hits)
		for h in hits {
			// A pair is one pair whichever of the two is measured.
			a, b := int(min(h.part, h.inside)), int(max(h.part, h.inside))
			if a < 0 || w.meant[a * w.parts + b] {
				continue
			}
			if deep := &w.deepest[(g * w.parts + a) * w.parts + b]; h.depth > deep.depth {
				deep^ = {h.depth, h.part, h.inside}
			}
		}
	})
	return w.deepest
}

@(private = "file")
anim_check_parts :: proc(body: Anim_Body, take: Anim_Take, limits: Anim_Limits, found: ^[dynamic]Anim_Finding) {
	up := body.profile.up
	k := len(body.outline)
	// Under the floor: the outline's lowest point, halfway between frames too.
	if k > 0 && !take.rule.uneven {
		limit := limits.floor * body.size
		// While nothing stands, as in a jump that ends on lower ground, the floor
		// is only a guess.
		add := proc(body: Anim_Body, take: Anim_Take, found: ^[dynamic]Anim_Finding, worst: Anim_Finding) {
			f := worst
			stands := len(body.feet) == 0
			for runs in take.stands {
				for run in runs {
					stands ||= f32(run.first) <= f.frame && f.frame <= f32(run.last)
				}
			}
			f.severity = stands ? anim_grade(.Floor, f.value, f.limit, body.contract.limits.floor) : .Warning
			append(found, f)
		}
		worst: Anim_Finding
		open := false
		for f in 0 ..< take.clip.frames {
			low, at, which := max(f32), f32(f), 0
			for i in 0 ..< k {
				h := linalg.dot(take.skin[f * k + i], up)
				if h < low {
					low, at, which = h, f32(f), i
				}
				if f + 1 < take.clip.frames {
					if half := (h + linalg.dot(take.skin[(f + 1) * k + i], up)) * .5; half < low {
						low, at, which = half, f32(f) + .5, i
					}
				}
			}
			under := take.ground - low
			if under > limit {
				if !open {
					worst = {kind = .Floor, first = f, limit = anim_mm(body, limit)}
					open = true
				}
				worst.last = f
				if value := anim_mm(body, under); value > worst.value {
					worst.value, worst.frame, worst.part = value, at, body.skeleton.bones[body.outline[which].bone].name
				}
			} else if open {
				add(body, take, found, worst)
				open = false
			}
		}
		if open {
			add(body, take, found, worst)
		}
	}
	if len(body.volumes.parts) < 2 {
		return
	}

	// Parts in each other, pair by pair.
	parts := len(body.volumes.parts)
	limit := limits.through * body.size
	options := DEFAULT_CHECK
	options.tolerance = limit / body.volumes.height
	options.ground = false
	open := make([]Anim_Finding, parts * parts, context.temp_allocator)
	seen := make([]int, parts * parts, context.temp_allocator)
	slice.fill(seen, -1)
	fine := resample_clip(take.clip, take.clip.fps * BETWEEN, 1, context.temp_allocator)
	deepest := parts_overlaps(body, fine, options)
	close :: proc(body: Anim_Body, found: ^[dynamic]Anim_Finding, f: ^Anim_Finding) {
		if f.value > 0 {
			f.severity = anim_grade(.Through, f.value, f.limit, body.contract.limits.through)
			append(found, f^)
			f^ = {}
		}
	}
	for g in 0 ..< fine.frames {
		for h, at in deepest[g * parts * parts:][:parts * parts] {
			a, b := at / parts, at % parts
			if h.depth <= 0 {
				continue
			}
			// A thigh folds into the belly in a crouch, flesh on flesh.
			most := limit
			if a == 0 && body.volumes.parts[b].role == .Leg {
				most *= FOLDS
				if h.depth <= most {
					continue
				}
			}
			if seen[at] >= 0 && g - seen[at] > 2 * BETWEEN {
				close(body, found, &open[at])
			}
			f := &open[at]
			if f.value == 0 {
				f^ = {kind = .Through, first = g / BETWEEN, limit = anim_mm(body, most)}
			}
			f.last, seen[at] = (g + BETWEEN - 1) / BETWEEN, g
			if value := anim_mm(body, h.depth); value > f.value {
				f.value, f.frame = value, f32(g) / BETWEEN
				f.part = fmt.tprintf("%s in %s", anim_part_name(body, int(h.part)), anim_part_name(body, int(h.inside)))
			}
		}
	}
	for &f in open {
		close(body, found, &f)
	}
	for &f in found {
		if f.kind == .Through {
			f.part = strings.clone(f.part, found.allocator)
		}
	}
}

anim_part_name :: proc(body: Anim_Body, part: int) -> string {
	if part == 0 {
		return "trunk"
	}
	p := body.volumes.parts[part]
	role := limb_role_name(p.role)
	return strings.contains(p.slot, role) ? p.slot : fmt.tprintf("%s %s", p.slot, role)
}

@(private)
anim_may_touch :: proc(body: Anim_Body, a, b: string) -> bool {
	for pair in body.contract.inside {
		if (strings.equal_fold(pair[0], a) && strings.equal_fold(pair[1], b)) || (strings.equal_fold(pair[0], b) && strings.equal_fold(pair[1], a)) {
			return true
		}
	}
	return false
}

// Carries a pose to the same place and facing as another: where a clip has
// walked to does not count when its end is laid on a beginning.
@(private = "file")
anim_onto :: proc(body: Anim_Body, from, to: Transform) -> (turn: quaternion128, move: [3]f32) {
	up := body.profile.up
	turn = linalg.quaternion_angle_axis_f32(heading_turn(from.rotation, to.rotation, body.profile) * math.RAD_PER_DEG, up)
	d := to.translation - linalg.quaternion128_mul_vector3(turn, from.translation)
	return turn, d - up * linalg.dot(d, up)
}

// How far two poses are apart where they are farthest, and the bone there; no
// closer look is taken once that is most.
@(private)
anim_apart :: proc(body: Anim_Body, a, b: []Transform, most := max(f32)) -> (far: f32, bone: int) {
	turn, move := anim_onto(body, a[body.hips], b[body.hips])
	for i in 0 ..< len(body.skeleton.bones) {
		if !body.seen[i] {
			continue
		}
		d := linalg.length(linalg.quaternion128_mul_vector3(turn, a[i].translation) + move - b[i].translation)
		if d > far {
			far, bone = d, i
			if far >= most {
				return
			}
		}
	}
	return
}

@(private)
anim_pose_of :: proc(body: Anim_Body, take: Anim_Take, frame: int) -> []Transform {
	n := len(body.skeleton.bones)
	return take.world[frame * n:][:n]
}

// An end this far from the beginning (a share of the body's size) is of a clip
// that was only marked as a loop: models mark jumps and landings too.
@(private = "file")
NO_LOOP :: f32(.15)

@(private = "file")
anim_check_seam :: proc(body: Anim_Body, take: Anim_Take, limits: Anim_Limits, found: ^[dynamic]Anim_Finding) {
	frames := take.clip.frames
	if frames < 4 {
		return
	}
	first, last := anim_pose_of(body, take, 0), anim_pose_of(body, take, frames - 1)
	turn, move := anim_onto(body, last[body.hips], first[body.hips])
	before, after := anim_pose_of(body, take, frames - 2), anim_pose_of(body, take, 1)
	limit := limits.seam * body.size
	// Each bone by itself: a file may leave out the frame that is its first
	// again, and then the gap is one more frame of that bone's own move.
	gap, over: f32
	bone: int
	for i in 0 ..< len(body.skeleton.bones) {
		if !body.seen[i] {
			continue
		}
		far := linalg.length(linalg.quaternion128_mul_vector3(turn, last[i].translation) + move - first[i].translation)
		step := max(linalg.length(last[i].translation - before[i].translation), linalg.length(after[i].translation - first[i].translation))
		if far - 1.5 * step > over {
			gap, over, bone = far, far - 1.5 * step, i
		}
	}
	if over > limit {
		append(found, Anim_Finding {
			kind = .Seam, severity = over > NO_LOOP * body.size && take.rule.loops == nil ? .Warning : anim_grade(.Seam, over, limit, body.contract.limits.seam), part = body.skeleton.bones[bone].name,
			first = 0, last = frames - 1, frame = f32(frames - 1),
			value = anim_mm(body, gap), limit = anim_mm(body, limit),
		})
	}
}

// Which takes are sets of poses, which join nothing.
anim_all_poses :: proc(body: Anim_Body, takes: []Anim_Take, allocator := context.allocator) -> []bool {
	poses := make([]bool, len(takes), allocator)
	for take, i in takes {
		poses[i] = anim_is_poses(body, take)
	}
	return poses
}

// The frame of other at which a pose is nearest to it, if that is nearer than
// most. A beginning joins an end, or a loop anywhere it may be left; an end
// joins a beginning.
@(private = "file")
anim_nearest :: proc(body: Anim_Body, pose: []Transform, begins: bool, other: Anim_Take, most: f32) -> (near: f32, bone, frame: int) {
	near, frame = most, -1
	from := begins && !other.loops ? other.clip.frames - 1 : 0
	to := other.loops && begins ? other.clip.frames - 1 : from
	step := max(1, (to - from) / 32)
	for f := from; f <= to; f += step {
		if far, b := anim_apart(body, pose, anim_pose_of(body, other, f), near); far < near {
			near, bone, frame = far, b, f
		}
	}
	return
}

// Whether clips begin and end in the pose of a clip they join. What a
// contract names has to fit; where it names nothing the nearest is looked
// for, and a clip that fits none is asked about, never failed. Only the first
// judged of the takes are asked about, all without it.
anim_joins :: proc(body: Anim_Body, takes: []Anim_Take, allocator := context.allocator, judged := max(int)) -> []Anim_Finding {
	found := make([dynamic]Anim_Finding, allocator)
	limit := anim_limits(body.contract.limits).join * body.size
	poses := anim_all_poses(body, takes, context.temp_allocator)
	for take, i in takes[:min(judged, len(takes))] {
		if take.loops || poses[i] || .Join in take.rule.ignore {
			continue
		}
		for end in 0 ..< 2 {
			said := end == 0 ? take.rule.starts : take.rule.ends
			if strings.equal_fold(said, "free") {
				continue
			}
			frame := end == 0 ? 0 : take.clip.frames - 1
			pose := anim_pose_of(body, take, frame)
			near, bone, which := max(f32), 0, -1
			for other, k in takes {
				// One that joins is enough.
				if which >= 0 && near <= limit {
					break
				}
				if k == i || poses[k] || (said != "" && !strings.equal_fold(other.clip.name, said)) {
					continue
				}
				if far, b, f := anim_nearest(body, pose, end == 0, other, near); f >= 0 {
					near, bone, which = far, b, k
				}
			}
			if which >= 0 && near <= limit {
				continue
			}
			append(&found, Anim_Finding {
				kind     = .Join,
				severity = said != "" ? .Fault : .Note,
				clip     = take.clip.name,
				part     = which >= 0 ? body.skeleton.bones[bone].name : "",
				first    = frame,
				last     = frame,
				frame    = f32(frame),
				value    = which >= 0 ? anim_mm(body, near) : 0,
				limit    = anim_mm(body, limit),
				other    = which >= 0 ? takes[which].clip.name : said,
				take     = i,
			})
		}
	}
	return found[:]
}

// The frames of a take at which another is joined to it, or it to another:
// what changes it has to keep those poses. poses is from anim_all_poses.
anim_joined_frames :: proc(body: Anim_Body, takes: []Anim_Take, poses: []bool, which: int, allocator := context.allocator) -> []int {
	frames := make([dynamic]int, allocator)
	take := takes[which]
	if poses[which] {
		return frames[:]
	}
	keep :: proc(frames: ^[dynamic]int, frame: int) {
		if !slice.contains(frames[:], frame) {
			append(frames, frame)
		}
	}
	// So that what is just within it is kept too.
	limit := anim_limits(body.contract.limits).join * body.size * (1 + 1e-4)
	last := take.clip.frames - 1
	for other, k in takes {
		if k == which || poses[k] {
			continue
		}
		for begins in ([2]bool{true, false}) {
			if !take.loops {
				if _, _, f := anim_nearest(body, anim_pose_of(body, take, begins ? 0 : last), begins, other, limit); f >= 0 {
					keep(&frames, begins ? 0 : last)
				}
			}
			if !other.loops {
				if _, _, f := anim_nearest(body, anim_pose_of(body, other, begins ? 0 : other.clip.frames - 1), begins, take, limit); f >= 0 {
					keep(&frames, f)
				}
			}
		}
	}
	// A loop's end is its beginning.
	if take.loops && (slice.contains(frames[:], 0) || slice.contains(frames[:], last)) {
		keep(&frames, 0)
		keep(&frames, last)
	}
	return frames[:]
}
