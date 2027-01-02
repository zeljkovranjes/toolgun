package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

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
	// Twist and body weights for Balance.
	value:       f32,
	limit:       f32,
	// What else there is to say: the clip it joins.
	other:       string,
}

// The most each fault may measure. Lengths are shares of Anim_Body.size; 0
// stands for the default everywhere.
Anim_Limits :: struct {
	shake:      f32,
	jolt:       f32,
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
	shake   = .002,
	jolt    = .012,
	slide   = .03,
	float   = .03,
	twist   = 15,
	floor   = .015,
	through = .015,
	seam    = .006,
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

// Everything wrong with one clip by itself. What it joins is anim_joins'.
anim_check :: proc(body: Anim_Body, take: Anim_Take, allocator := context.allocator) -> []Anim_Finding {
	found := make([dynamic]Anim_Finding, allocator)
	if take.clip.frames < 2 || body.size <= 0 {
		return found[:]
	}
	limits := anim_limits(body.contract.limits)
	anim_check_shake(body, take, limits, &found)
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

// Turns back and forth in a row that make a tremble: two whole swings. A
// quick move turns round once, a blow and its rebound twice.
@(private = "file")
SWINGS :: 4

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
	// How the turn of a bone changes from one frame to the next, as the way
	// its farthest skin is thrown: change[f] is what frame f does to it.
	change := make([][3]f32, frames, context.temp_allocator)
	size := make([]f32, frames, context.temp_allocator)
	near := make([dynamic]f32, context.temp_allocator)
	for bone, b in body.skeleton.bones[:min(n, len(body.skeleton.bones))] {
		reach := body.reach[b]
		if reach <= 0 {
			continue
		}
		change[0], change[frames - 1] = {}, {}
		size[0], size[frames - 1] = 0, 0
		root := bone.parent < 0 || b == body.hips
		for f in 1 ..< frames - 1 {
			q0, q1, q2 := clip.rotations[(f - 1) * n + b], clip.rotations[f * n + b], clip.rotations[(f + 1) * n + b]
			change[f] = (rotation_vector(q2 * conj(q1)) - rotation_vector(q1 * conj(q0))) * reach
			if root {
				t0, t1, t2 := clip.translations[(f - 1) * n + b], clip.translations[f * n + b], clip.translations[(f + 1) * n + b]
				change[f] += t2 - 2 * t1 + t0
			}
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
			if swings >= SWINGS {
				// What dangles alone may flutter; what carries others is the body.
				append(found, Anim_Finding {
					kind     = .Shake,
					severity = body.carried[b] > 2 ? .Fault : .Warning,
					part     = bone.name,
					first    = first,
					last     = first + swings - 1,
					frame    = f32(worst),
					value    = anim_mm(body, size[worst] * .25),
					limit    = anim_mm(body, least * .25),
				})
				continue
			}
			// A kick stands out from the frames around it; a fast swing has as
			// much before and after.
			clear(&near)
			for g in max(1, first - 5) ..= min(frames - 2, first + swings + 4) {
				if g < first || g >= first + swings {
					append(&near, size[g])
				}
			}
			slice.sort(near[:])
			usual := len(near) > 0 ? near[len(near) / 2] : 0
			if size[worst] > limits.jolt * body.size && size[worst] > 5 * usual && !struck[worst] {
				append(found, Anim_Finding {
					kind     = .Jolt,
					severity = body.carried[b] > 2 ? .Fault : .Warning,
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

// A turn as its axis times its angle, the short way round.
@(private = "file")
rotation_vector :: proc(q: quaternion128) -> [3]f32 {
	v, w := [3]f32{imag(q), jmag(q), kmag(q)}, real(q)
	if w < 0 {
		v, w = -v, -w
	}
	s := linalg.length(v)
	return s < 1e-9 ? 2 * v : v * (2 * math.atan2(s, w) / s)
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
			// heel to toe.
			path := make([][3]f32, last - first + 1, context.temp_allocator)
			highest, highest_at := f32(0), first
			for f in first ..= last {
				sole, height := anim_lowest_sole(body, take, foot, f)
				if over := height - take.ground; over > highest {
					highest, highest_at = over, f
				}
				if f < last {
					d := anim_sole(body, take, foot, f + 1, sole) - anim_sole(body, take, foot, f, sole) - take.belt / fps
					path[f - first + 1] = path[f - first] + d - up * linalg.dot(d, up)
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
			turned, least, most: f32
			twist_at := first
			for f in first ..< last {
				turned += anim_turn_about(take.world[(f + 1) * n + foot.bone].rotation * conj(take.world[f * n + foot.bone].rotation), up)
				least, most = min(least, turned), max(most, turned)
				if turned == least || turned == most {
					twist_at = f + 1
				}
			}
			twist := (most - least) * math.DEG_PER_RAD
			add :: proc(found: ^[dynamic]Anim_Finding, kind: Anim_Kind, part: string, first, last, at: int, value, limit: f32) {
				if value > limit {
					append(found, Anim_Finding{kind = kind, severity = .Fault, part = part, first = first, last = last, frame = f32(at), value = value, limit = limit})
				}
			}
			add(found, .Slide, foot.slot, first, last, slide_at, anim_mm(body, slide), anim_mm(body, limits.slide * body.size))
			if !take.rule.uneven {
				add(found, .Float, foot.slot, first, last, highest_at, anim_mm(body, highest), anim_mm(body, limits.float * body.size))
			}
			add(found, .Twist, foot.slot, first, last, twist_at, twist, limits.twist)
		}
	}
}

// Poses looked at for each frame, those between two frames too: a hand can
// pass through a leg from one frame to the next.
@(private = "file")
BETWEEN :: 2

@(private = "file")
anim_check_parts :: proc(body: Anim_Body, take: Anim_Take, limits: Anim_Limits, found: ^[dynamic]Anim_Finding) {
	up := body.profile.up
	k := len(body.outline)
	// Under the floor: the outline's lowest point, halfway between frames too.
	if k > 0 && !take.rule.uneven {
		limit := limits.floor * body.size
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
					worst = {kind = .Floor, severity = .Fault, first = f, limit = anim_mm(body, limit)}
					open = true
				}
				worst.last = f
				if value := anim_mm(body, under); value > worst.value {
					worst.value, worst.frame, worst.part = value, at, body.skeleton.bones[body.outline[which].bone].name
				}
			} else if open {
				append(found, worst)
				open = false
			}
		}
		if open {
			append(found, worst)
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
	pose := body_pose_make(body.volumes, context.temp_allocator)
	hits := make([dynamic]Body_Hit, context.temp_allocator)
	close :: proc(found: ^[dynamic]Anim_Finding, f: ^Anim_Finding) {
		if f.value > 0 {
			append(found, f^)
			f^ = {}
		}
	}
	for g in 0 ..< fine.frames {
		body_pose_frame(body.volumes, fine, g, &pose)
		body_penetrations(body.volumes, &pose, options, &hits)
		for h in hits {
			// A pair is one pair whichever of the two is measured.
			a, b := min(int(h.part), int(h.inside)), max(int(h.part), int(h.inside))
			if b < 0 || a < 0 || anim_may_touch(body, body.volumes.parts[a].slot, body.volumes.parts[b].slot) {
				continue
			}
			at := a * parts + b
			if seen[at] >= 0 && g - seen[at] > 2 * BETWEEN {
				close(found, &open[at])
			}
			f := &open[at]
			if f.value == 0 {
				f^ = {kind = .Through, severity = .Fault, first = g / BETWEEN, limit = anim_mm(body, limit)}
			}
			f.last, seen[at] = (g + BETWEEN - 1) / BETWEEN, g
			if value := anim_mm(body, h.depth); value > f.value {
				f.value, f.frame = value, f32(g) / BETWEEN
				f.part = fmt.tprintf("%s in %s", anim_part_name(body, int(h.part)), anim_part_name(body, int(h.inside)))
			}
		}
	}
	for &f in open {
		close(found, &f)
	}
	for &f in found {
		if f.kind == .Through {
			f.part = strings.clone(f.part, found.allocator)
		}
	}
}

@(private = "file")
anim_part_name :: proc(body: Anim_Body, part: int) -> string {
	return part == 0 ? "trunk" : body.volumes.parts[part].slot
}

@(private = "file")
anim_may_touch :: proc(body: Anim_Body, a, b: string) -> bool {
	a, b := a == "" ? "trunk" : a, b == "" ? "trunk" : b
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

// How far two poses are apart where they are farthest, and the bone there.
@(private = "file")
anim_apart :: proc(body: Anim_Body, a, b: []Transform) -> (far: f32, bone: int) {
	turn, move := anim_onto(body, a[body.hips], b[body.hips])
	for i in 0 ..< len(body.skeleton.bones) {
		d := linalg.length(linalg.quaternion128_mul_vector3(turn, a[i].translation) + move - b[i].translation)
		if d > far {
			far, bone = d, i
		}
	}
	return
}

@(private = "file")
anim_pose_of :: proc(body: Anim_Body, take: Anim_Take, frame: int) -> []Transform {
	n := len(body.skeleton.bones)
	return take.world[frame * n:][:n]
}

@(private = "file")
anim_check_seam :: proc(body: Anim_Body, take: Anim_Take, limits: Anim_Limits, found: ^[dynamic]Anim_Finding) {
	frames := take.clip.frames
	if frames < 4 {
		return
	}
	first, last := anim_pose_of(body, take, 0), anim_pose_of(body, take, frames - 1)
	gap, bone := anim_apart(body, last, first)
	// A file may leave out the frame that is its first again: then the gap is
	// one more frame's move, and no fault.
	before, _ := anim_apart(body, anim_pose_of(body, take, frames - 2), last)
	after, _ := anim_apart(body, first, anim_pose_of(body, take, 1))
	limit := limits.seam * body.size
	if gap > limit + 1.5 * max(before, after) {
		append(found, Anim_Finding {
			kind = .Seam, severity = .Fault, part = body.skeleton.bones[bone].name,
			first = 0, last = frames - 1, frame = f32(frames - 1),
			value = anim_mm(body, gap), limit = anim_mm(body, limit),
		})
	}
}

// Whether clips begin and end in the pose of a clip they join. What a
// contract names has to fit; where it names nothing the nearest is looked
// for, and a clip that fits none is asked about, never failed.
anim_joins :: proc(body: Anim_Body, takes: []Anim_Take, allocator := context.allocator) -> []Anim_Finding {
	found := make([dynamic]Anim_Finding, allocator)
	limit := anim_limits(body.contract.limits).join * body.size
	for take, i in takes {
		if take.loops || take.clip.frames < 2 || .Join in take.rule.ignore {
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
				if k == i || other.clip.frames < 1 || (said != "" && !strings.equal_fold(other.clip.name, said)) {
					continue
				}
				// A beginning joins an end, or a loop anywhere it may be left;
				// an end joins a beginning.
				from := end == 0 && !other.loops ? other.clip.frames - 1 : 0
				to := other.loops && end == 0 ? other.clip.frames - 1 : from
				step := max(1, (to - from) / 32)
				for f := from; f <= to; f += step {
					if far, b := anim_apart(body, pose, anim_pose_of(body, other, f)); far < near {
						near, bone, which = far, b, k
					}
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
			})
		}
	}
	return found[:]
}
