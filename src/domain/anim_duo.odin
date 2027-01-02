package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"

// Two bodies in one clip, each a model with a clip of its own, played in one
// place: whether the hands that should be on the other are, whether any part
// of one is in the other, and the clips mended so that they are and it is not.
// Retargeting two characters together keeps what they do to each other; this
// looks at any two, whatever made their clips.

Pair_Limits :: struct {
	// Shares of the smaller body's size: how far a hand may be from what it
	// touches, how far it may slip on it, and how deep a part may be in the
	// other body, which gives way like flesh.
	off:    f32,
	slip:   f32,
	inside: f32,
}

PAIR_LIMITS :: Pair_Limits {
	off    = .02,
	slip   = .05,
	inside = .05,
}

// A hand of one side on a part of the other.
Pair_Touch :: struct {
	side:        Duo_Side,
	limb:        int,
	part:        int,
	// The other's hand, when it is on that; -1 for any other part.
	mate:        int,
	first, last: int,
}

// What a user says touches: hand-left=trunk is A's left hand on B's trunk, with
// b: before it a hand of B's on A.
Pair_Said :: struct {
	side:     Duo_Side,
	what, on: string,
}

Pair_Side :: struct {
	body:  Anim_Body,
	take:  Anim_Take,
	// Its model space in the shared one, which is A's.
	place: Transform,
	// What the two are tested against each other with: the body's volumes, or
	// for bones alone volumes as its proportions make them.
	solid: Contact_Body,
	limbs: []Anim_Limb,
	// Each limb's part of solid, and the skin of its hand in solid's samples.
	parts: []int,
	palms: [][]int,
	// Its clip comes round, and so does what is laid on it. It may go on after
	// the other's has ended.
	round: bool,
}

Pair :: struct {
	sides:   [Duo_Side]Pair_Side,
	// As far as both clips go.
	frames:  int,
	fps:     f32,
	// The smaller body's size in the shared space, and metres in a unit of it.
	size:    f32,
	meters:  f32,
	round:   bool,
	limits:  Pair_Limits,
	touches: []Pair_Touch,
}

Pair_Kind :: enum u8 {
	// A hand that is not on what it should touch.
	Off,
	// A hand that slips along it.
	Slips,
	// A part inside the other body.
	Inside,
}

Pair_Finding :: struct {
	kind:        Pair_Kind,
	// Whose part, and the part of the other it is off, on or in.
	side:        Duo_Side,
	part, other: string,
	first, last: int,
	frame:       f32,
	// Millimetres.
	value:       f32,
	limit:       f32,
}

// Puts two bodies with their clips into one space. offset is where B's place
// is from A's, in metres along A's axes and degrees about up. touches are the
// hands a user says are on the other; the rest are found.
pair_make :: proc(bodies: [Duo_Side]Anim_Body, takes: [Duo_Side]Anim_Take, offset: [4]f32, said: []Pair_Said, allocator := context.allocator) -> (pair: Pair, error: string) {
	context.allocator = allocator
	pair.fps = max(takes[.A].clip.fps, 1)
	pair.meters = bodies[.A].meters
	pair.size = max(f32)
	pair.round = true
	pair.frames = max(int)
	takes := takes
	for side in Duo_Side {
		if clip := takes[side].clip; abs(clip.fps - pair.fps) > .01 {
			takes[side] = anim_take(bodies[side], resample_clip(clip, pair.fps, 1), takes[side].loops)
		}
		pair.frames = min(pair.frames, takes[side].clip.frames)
	}
	if pair.frames < 3 {
		return pair, "a clip of one pose has nothing to look at"
	}
	up := bodies[.A].profile.up
	for side in Duo_Side {
		p := &pair.sides[side]
		p.body, p.take = bodies[side], takes[side]
		p.place = TRANSFORM_IDENTITY
		if side == .B {
			own := p.body.profile.up
			p.place.rotation = linalg.normalize(linalg.quaternion_angle_axis_f32(offset.w * math.RAD_PER_DEG, up) * (linalg.dot(own, up) > .9999 ? 1 : rotation_between(own, up)))
			p.place.translation = offset.xyz / pair.meters
			p.place.scale = p.body.meters / pair.meters
		}
		pair.size = min(pair.size, p.body.size * p.place.scale.x)
		own := p.take.clip.frames
		p.round = p.take.loops && linalg.length(p.take.world[(own - 1) * len(p.body.skeleton.bones) + p.body.hips].translation - p.take.world[p.body.hips].translation) < .01 * p.body.size
		pair.round &&= p.round && own == pair.frames
		p.solid = len(p.body.volumes.parts) > 0 ? p.body.volumes : solid_of_bones(p.body)
		p.limbs = anim_limbs(p.body, p.take)
		p.parts = make([]int, len(p.limbs))
		p.palms = make([][]int, len(p.limbs))
		for limb, i in p.limbs {
			p.parts[i] = -1
			for part, k in p.solid.parts {
				if k > 0 && part.slot == limb.slot && (part.role == .Arm) == limb.hand {
					p.parts[i] = k
				}
			}
			palm := make([dynamic]int)
			for bone, k in p.solid.sample_bone {
				if limb.hand && anim_below(p.body.skeleton, int(bone), limb.bone) {
					append(&palm, k)
				}
			}
			p.palms[i] = palm[:]
		}
	}
	pair.limits = PAIR_LIMITS
	for side in Duo_Side {
		// Of two clips of one length either both come round or none.
		if pair.sides[side].take.clip.frames == pair.frames {
			pair.sides[side].round = pair.round
		}
		own := bodies[side].contract.limits
		pair.limits.off = own.float > 0 ? own.float : pair.limits.off
		pair.limits.slip = own.slide > 0 ? own.slide : pair.limits.slip
		pair.limits.inside = own.through > 0 ? own.through : pair.limits.inside
	}
	pair.touches, error = pair_touches(pair, said)
	return
}

// A body of bones alone given a surface where its proportions put one.
@(private = "file")
solid_of_bones :: proc(body: Anim_Body) -> Contact_Body {
	bare := contact_body(body.skeleton, body.profile, nil, DEFAULT_BODY, 2, context.temp_allocator)
	mesh: Mesh
	positions := make([dynamic][3]f32, context.temp_allocator)
	joints := make([dynamic][4]u16, context.temp_allocator)
	weights := make([dynamic][4]f32, context.temp_allocator)
	for seg in bare.segments {
		for radius, cell in seg.radii {
			turn := (f32(cell % SEGMENT_AROUND) + .5) / SEGMENT_AROUND * math.TAU - math.PI
			out := seg.across[0] * math.cos(turn) + seg.across[1] * math.sin(turn)
			along := (f32(cell / SEGMENT_AROUND) + .5) / SEGMENT_ALONG
			append(&positions, model.transform_point(bare.rest[seg.bone], seg.axis * along + out * radius))
			append(&joints, [4]u16{u16(seg.bone), 0, 0, 0})
			append(&weights, [4]f32{1, 0, 0, 0})
		}
	}
	mesh.positions, mesh.joints, mesh.weights = positions[:], joints[:], weights[:]
	return contact_body(body.skeleton, body.profile, {mesh}, DEFAULT_BODY, 2)
}

@(private = "file")
other_side :: proc(side: Duo_Side) -> Duo_Side {
	return side == .A ? .B : .A
}

// A point of one side's model space in the other's.
@(private = "file")
across :: proc(pair: Pair, side: Duo_Side, p: [3]f32) -> [3]f32 {
	return model.transform_point(model.transform_inverse(pair.sides[other_side(side)].place), model.transform_point(pair.sides[side].place, p))
}

// The hand of a side nearest to a part of the other, on a frame both poses are
// of: how far (negative inside), in the shared space, the way out of the other
// and the bone of the other there. far is the farthest looked at.
@(private = "file")
Pair_Gap :: struct {
	gap:  f32,
	out:  [3]f32,
	bone: int,
	// Where on the hand, in the shared space.
	at:   [3]f32,
}

@(private = "file")
pair_gap :: proc(pair: Pair, poses: ^[Duo_Side]Body_Pose, side: Duo_Side, limb, part, mate: int, far: f32) -> (gap: Pair_Gap) {
	own, other := pair.sides[side], pair.sides[other_side(side)]
	pose := &poses[side]
	scale := other.place.scale.x
	gap.gap, gap.bone = max(f32), -1
	rel := model.transform_mul(model.transform_inverse(other.place), own.place)
	chain := other.solid.parts[part]
	for k in own.palms[limb] {
		body_skin_segment(own.solid, pose, int(own.solid.bone_segment[own.solid.sample_bone[k]]))
		p := model.transform_point(rel, pose.samples[k])
		for s in chain.first_segment ..< chain.first_segment + chain.segment_count {
			seg := other.solid.segments[s]
			if mate >= 0 && !anim_below(other.body.skeleton, seg.bone, other.limbs[mate].bone) {
				continue
			}
			bound := seg.bound * poses[other_side(side)].scales[s] + min(far, gap.gap) / scale
			if linalg.length2(p - poses[other_side(side)].centers[s]) > bound * bound {
				continue
			}
			if d, out := segment_distance(other.solid, poses[other_side(side)], s, p); d * scale < gap.gap {
				gap = {d * scale, model.rotate(other.place.rotation, out), seg.bone, model.transform_point(own.place, pose.samples[k])}
			}
		}
	}
	return
}

// The middle of a hand in the space of a bone of the other on a frame.
@(private = "file")
palm_on :: proc(pair: Pair, worlds: [Duo_Side][]Transform, side: Duo_Side, limb, bone: int) -> [3]f32 {
	own := pair.sides[side]
	hand := own.limbs[limb]
	// A hand turns about its middle and not its wrist.
	at := worlds[side][hand.bone].translation
	count := f32(1)
	for b in own.body.children[hand.bone] {
		if own.body.seen[b] {
			at += worlds[side][b].translation
			count += 1
		}
	}
	return model.transform_point(model.transform_inverse(worlds[other_side(side)][bone]), across(pair, side, at / count))
}

@(private = "file")
pair_poses :: proc(pair: Pair, allocator := context.allocator) -> (poses: [Duo_Side]Body_Pose) {
	for side in Duo_Side {
		poses[side] = body_pose_make(pair.sides[side].solid, allocator)
	}
	return
}

// A hand that is on the other goes along with it: no faster past it than this,
// in heights a second. One that is within a touch of it may (a clap).
@(private = "file")
HAND_RIDES :: f32(.5)
// A hand that goes further than this along the other, as a share of the size,
// is meant to.
@(private = "file")
STROKES :: f32(.15)

// The hands that are on the other body: as a user says, for the whole clip,
// and as they are found, near it and going along with it for a while.
@(private = "file")
pair_touches :: proc(pair: Pair, said: []Pair_Said, allocator := context.allocator) -> (touches: []Pair_Touch, error: string) {
	temp := context.temp_allocator
	list := make([dynamic]Pair_Touch, allocator)
	for s in said {
		own, other := pair.sides[s.side], pair.sides[other_side(s.side)]
		touch := Pair_Touch{side = s.side, limb = -1, part = -1, mate = -1, last = pair.frames - 1}
		for limb, i in own.limbs {
			if limb.hand && (strings.equal_fold(s.what, limb.name) || strings.equal_fold(s.what, own.body.skeleton.bones[limb.bone].name)) {
				touch.limb = i
			}
		}
		if touch.limb < 0 {
			names := make([dynamic]string, temp)
			for limb in own.limbs {
				if limb.hand {
					append(&names, limb.name)
				}
			}
			return nil, fmt.aprintf("%v has no hand named %s: %s", s.side, s.what, len(names) > 0 ? fmt.tprintf("it has %s", strings.join(names[:], ", ", temp)) : "it has none", allocator = allocator)
		}
		for limb, i in other.limbs {
			if strings.equal_fold(s.on, limb.name) {
				touch.part, touch.mate = other.parts[i], limb.hand ? i : -1
			}
		}
		for part, k in other.solid.parts {
			if touch.part < 0 && (strings.equal_fold(s.on, pair_part_name(other, k)) || slice.contains(part.bones, find_bone(other.body.skeleton, s.on))) {
				touch.part = k
			}
		}
		if touch.part < 0 {
			names := make([dynamic]string, temp)
			for limb, i in other.limbs {
				if limb.hand && other.parts[i] >= 0 {
					append(&names, limb.name)
				}
			}
			for _, k in other.solid.parts {
				append(&names, pair_part_name(other, k))
			}
			return nil, fmt.aprintf("%v has no part named %s: it has %s, or a bone", other_side(s.side), s.on, strings.join(names[:], ", ", temp), allocator = allocator)
		}
		append(&list, touch)
	}

	rule := DEFAULT_DUO_CONTACTS
	rule.speed = HAND_RIDES
	height := (pair.sides[.A].body.profile.height + pair.sides[.B].body.profile.height * pair.sides[.B].place.scale.x) / 2
	near, touching, speed := rule.near * height, rule.touch * height, rule.speed * height
	poses := pair_poses(pair, temp)
	most := max(len(pair.sides[.A].solid.parts), len(pair.sides[.B].solid.parts))
	hands := max(len(pair.sides[.A].limbs), len(pair.sides[.B].limbs))
	gaps := make([]Pair_Gap, pair.frames * 2 * hands * most, temp)
	for f in 0 ..< pair.frames {
		for side in Duo_Side {
			body_pose_frame(pair.sides[side].solid, pair.sides[side].take.clip, f, &poses[side])
		}
		for side in Duo_Side {
			for limb, i in pair.sides[side].limbs {
				for part in 0 ..< (limb.hand ? len(pair.sides[other_side(side)].solid.parts) : 0) {
					gaps[((f * 2 + int(side)) * hands + i) * most + part] = pair_gap(pair, &poses, side, i, part, -1, near)
				}
			}
		}
	}
	Found :: struct {
		using touch: Pair_Touch,
		mean:        f32,
	}
	found := make([dynamic]Found, temp)
	mask := make([]bool, pair.frames, temp)
	for side in Duo_Side {
		other := pair.sides[other_side(side)]
		for limb, i in pair.sides[side].limbs {
			if !limb.hand {
				continue
			}
			for part in 0 ..< len(other.solid.parts) {
				for f in 0 ..< pair.frames {
					g := gaps[((f * 2 + int(side)) * hands + i) * most + part]
					mask[f] = false
					if g.bone < 0 || g.gap > near {
						continue
					}
					a, b := max(f - 1, 0), min(f + 1, pair.frames - 1)
					moved := palm_on(pair, pair_worlds(pair, b), side, i, g.bone) - palm_on(pair, pair_worlds(pair, a), side, i, g.bone)
					mask[f] = g.gap <= touching || linalg.length(moved) * other.place.scale.x * pair.fps < speed * f32(b - a)
				}
				for run in mask_intervals(mask, int(math.round(rule.fill_gap * pair.fps)), max(int(math.round(rule.min_contact * pair.fps)), 2), temp) {
					hit := Found{touch = {side, i, part, -1, run.first, run.last}}
					closest := max(f32)
					hands_near := 0
					for f in run.first ..= run.last {
						g := gaps[((f * 2 + int(side)) * hands + i) * most + part]
						hit.mean += min(g.gap, near)
						closest = min(closest, g.gap)
						for mate, k in other.limbs {
							if mate.hand && g.bone >= 0 && anim_below(other.body.skeleton, g.bone, mate.bone) {
								hands_near += 1
								hit.mate = k
							}
						}
					}
					count := run.last - run.first + 1
					hit.mean /= f32(count)
					if hands_near * 2 < count {
						hit.mate = -1
					}
					// A hand that only goes by is never quite there.
					if closest < near * .4 || f32(count) > .5 * pair.fps {
						append(&found, hit)
					}
				}
			}
		}
	}
	// One thing at a time for each hand: what it is nearest to, and what the
	// user said before anything found.
	slice.stable_sort_by(found[:], proc(a, b: Found) -> bool {return a.mean < b.mean})
	for hit in found {
		taken := false
		for touch in list {
			same := touch.side == hit.side && touch.limb == hit.limb
			// Two arms on each other are found from both.
			same ||= touch.side != hit.side && touch.part == pair.sides[hit.side].parts[hit.limb] && hit.part == pair.sides[touch.side].parts[touch.limb]
			taken ||= same && touch.first <= hit.last && hit.first <= touch.last
		}
		if !taken {
			append(&list, hit.touch)
		}
	}
	return list[:], ""
}

@(private = "file")
pair_worlds :: proc(pair: Pair, frame: int) -> (worlds: [Duo_Side][]Transform) {
	for side in Duo_Side {
		n := len(pair.sides[side].body.skeleton.bones)
		worlds[side] = pair.sides[side].take.world[frame * n:][:n]
	}
	return
}

pair_part_name :: proc(side: Pair_Side, part: int) -> string {
	body := side.body
	body.volumes = side.solid
	return anim_part_name(body, part)
}

// A part of one side in a part of the other where it is deepest, all in the
// shared space.
@(private = "file")
Pair_Hit :: struct {
	side:        Duo_Side,
	part, other: int,
	depth:       f32,
	at, out:     [3]f32,
}

// Every part of each in every part of the other deeper than limit.
@(private = "file")
pair_hits :: proc(pair: Pair, poses: ^[Duo_Side]Body_Pose, limit: f32, hits: ^[dynamic]Pair_Hit) {
	clear(hits)
	for side in Duo_Side {
		own, other := pair.sides[side], pair.sides[other_side(side)]
		pose, against := &poses[side], &poses[other_side(side)]
		rel := model.transform_mul(model.transform_inverse(other.place), own.place)
		scale := other.place.scale.x
		first := len(hits)
		for seg, s in own.solid.segments {
			center := model.transform_point(rel, pose.centers[s])
			around := seg.sample_bound * pose.scales[s] * rel.scale.x
			for t, k in other.solid.segments {
				reach := t.bound * against.scales[k] + around
				if seg.sample_count == 0 || linalg.length2(center - against.centers[k]) > reach * reach {
					continue
				}
				body_skin_segment(own.solid, pose, s)
				for c in seg.first_cluster ..< seg.first_cluster + seg.cluster_count {
					at := model.transform_point(rel, pose.cluster_center[c])
					near := t.bound * against.scales[k] + pose.cluster_radius[c] * rel.scale.x
					if linalg.length2(at - against.centers[k]) > near * near {
						continue
					}
					for i in own.solid.cluster_first[c] ..< own.solid.cluster_first[c + 1] {
						p := model.transform_point(rel, pose.samples[i])
						d, out := segment_distance(other.solid, against^, k, p)
						if -d * scale <= limit {
							continue
						}
						hit := Pair_Hit{side, seg.part, t.part, -d * scale, model.transform_point(own.place, pose.samples[i]), model.rotate(other.place.rotation, out)}
						known := false
						for &h in hits[first:] {
							if h.part == hit.part && h.other == hit.other {
								known = true
								if hit.depth > h.depth {
									h = hit
								}
							}
						}
						if !known {
							append(hits, hit)
						}
					}
				}
			}
		}
	}
}

// Everything wrong between the two: clips are the sides' own, or those a fix
// made of them.
pair_check :: proc(pair: Pair, clips: [Duo_Side]Clip, allocator := context.allocator) -> []Pair_Finding {
	temp := context.temp_allocator
	found := make([dynamic]Pair_Finding, allocator)
	poses := pair_poses(pair, temp)
	mm := pair.meters * 1000
	edge := max(int(math.round(.05 * pair.fps)), 1)

	// Hands on the other.
	Seen :: struct {
		off:         f32,
		off_at:      int,
		first, last: int,
		bone:        int,
		from:        [3]f32,
		slip:        f32,
		slip_at:     int,
	}
	seen := make([]Seen, len(pair.touches), temp)
	for &s in seen {
		s.first, s.last, s.bone = -1, -1, -1
	}
	for f in 0 ..< pair.frames {
		for side in Duo_Side {
			body_pose_frame(pair.sides[side].solid, clips[side], f, &poses[side])
		}
		worlds := [Duo_Side][]Transform{.A = poses[.A].world, .B = poses[.B].world}
		for touch, i in pair.touches {
			// A hand that comes or goes is not there yet, or no more.
			first, last := touch_inner(pair, touch, edge)
			if f < first || f > last {
				continue
			}
			s := &seen[i]
			gap := pair_gap(pair, &poses, touch.side, touch.limb, touch.part, touch.mate, 2 * pair.size)
			if off := abs(min(gap.gap, 2 * pair.size)); gap.gap > pair.limits.off * pair.size {
				s.first = s.first < 0 ? f : s.first
				s.last = f
				if off > s.off {
					s.off, s.off_at = off, f
				}
			}
			if s.bone < 0 {
				if gap.bone < 0 {
					continue
				}
				s.bone = gap.bone
				s.from = palm_on(pair, worlds, touch.side, touch.limb, s.bone)
			}
			if slip := linalg.length(palm_on(pair, worlds, touch.side, touch.limb, s.bone) - s.from) * pair.sides[other_side(touch.side)].place.scale.x; slip > s.slip {
				s.slip, s.slip_at = slip, f
			}
		}
	}
	for touch, i in pair.touches {
		s := seen[i]
		own, other := pair.sides[touch.side], pair.sides[other_side(touch.side)]
		finding := Pair_Finding {
			side  = touch.side,
			part  = own.limbs[touch.limb].name,
			other = strings.clone(touch.mate >= 0 ? other.limbs[touch.mate].name : pair_part_name(other, touch.part), allocator),
		}
		if s.off > 0 {
			finding.kind, finding.first, finding.last, finding.frame = .Off, s.first, s.last, f32(s.off_at)
			finding.value, finding.limit = s.off * mm, pair.limits.off * pair.size * mm
			append(&found, finding)
		}
		if s.slip > pair.limits.slip * pair.size && s.slip < STROKES * pair.size {
			finding.kind, finding.first, finding.last, finding.frame = .Slips, touch.first, touch.last, f32(s.slip_at)
			finding.value, finding.limit = s.slip * mm, pair.limits.slip * pair.size * mm
			append(&found, finding)
		}
	}

	// Each in the other, between two frames too.
	BETWEEN :: 2
	fine: [Duo_Side]Clip
	for side in Duo_Side {
		fine[side] = resample_clip(clips[side], pair.fps * BETWEEN, 1, temp)
	}
	hits := make([dynamic]Pair_Hit, temp)
	open := make([dynamic]Pair_Finding, temp)
	ids := make([dynamic][3]int, temp)
	limit := pair.limits.inside * pair.size
	for g in 0 ..< min(fine[.A].frames, fine[.B].frames) {
		for side in Duo_Side {
			body_pose_frame(pair.sides[side].solid, fine[side], g, &poses[side])
		}
		pair_hits(pair, &poses, limit, &hits)
		for hit in hits {
			// The same two parts are one fault, whichever of them is measured.
			a, b := hit.part, hit.other
			if hit.side == .B {
				a, b = b, a
			}
			at := -1
			for id, k in ids {
				if id.x == a && id.y == b && f32(g - id.z) <= .2 * pair.fps * BETWEEN {
					at = k
				}
			}
			if at < 0 {
				at = len(open)
				append(&open, Pair_Finding{kind = .Inside, first = g / BETWEEN, limit = limit * mm})
				append(&ids, [3]int{a, b, g})
			}
			ids[at].z = g
			f := &open[at]
			f.last = (g + BETWEEN - 1) / BETWEEN
			if value := hit.depth * mm; value > f.value {
				f.value, f.frame, f.side = value, f32(g) / BETWEEN, hit.side
				f.part, f.other = pair_part_name(pair.sides[hit.side], hit.part), pair_part_name(pair.sides[other_side(hit.side)], hit.other)
			}
		}
	}
	for f in open {
		f := f
		f.part, f.other = strings.clone(f.part, allocator), strings.clone(f.other, allocator)
		append(&found, f)
	}
	return found[:]
}

@(private = "file")
touch_inner :: proc(pair: Pair, touch: Pair_Touch, edge: int) -> (first, last: int) {
	first, last = touch.first, touch.last
	if first > 0 {
		first += edge
	}
	if last < pair.frames - 1 {
		last -= edge
	}
	if first > last {
		first = (touch.first + touch.last) / 2
		last = first
	}
	return
}

Pair_Mended :: struct {
	clips:         [Duo_Side]Clip,
	// Whether they are any better than the drawn ones, which they are else.
	changed:       bool,
	before, after: []Pair_Finding,
	// How far each body, and a hand of it, went at most, in millimetres.
	moved:         [Duo_Side]f32,
	// How far a foot that stands went from where it was, in millimetres.
	feet:          [Duo_Side]f32,
	// What the check of each body by itself finds that it did not before.
	worse:         [Duo_Side][]Anim_Finding,
}

// Rounds of looking where the hands and arms are and moving them.
@(private = "file")
ROUNDS :: 12
// Seconds over which a body goes out of the other, an arm gives way, and a
// hand comes back onto the other.
@(private = "file")
PARTS_EASE :: f32(.25)
@(private = "file")
GIVES_EASE :: f32(.15)
@(private = "file")
TOUCH_EASE :: f32(.1)
// Seconds after the other's clip has ended that a longer one is as drawn again,
// and before its beginning comes round.
@(private = "file")
ALONE_EASE :: f32(.25)

// An arm of a side that is in a part of the other for a while, and the one way
// it gives: along out, or, while its hand holds, with its elbow about the line
// from shoulder to hand.
@(private = "file")
Pair_Yield :: struct {
	side:        Duo_Side,
	limb, other: int,
	first, last: int,
	deepest:     f32,
	out:         [3]f32,
	turn:        f32,
	// By how much, frame by frame, and that eased.
	by, eased:   []f32,
}

// Hands back onto the other body where they were meant to be, and the bodies
// out of each other, smoothly and with the feet where they stand.
pair_mend :: proc(pair: Pair, allocator := context.allocator) -> (result: Pair_Mended) {
	drawn := pair_check(pair, {.A = pair.sides[.A].take.clip, .B = pair.sides[.B].take.clip}, allocator)
	if len(drawn) == 0 {
		return {clips = {.A = clone_clip(pair.sides[.A].take.clip, allocator), .B = clone_clip(pair.sides[.B].take.clip, allocator)}}
	}
	least := max(f32)
	// What an arm is turned out of may be worse for it than where it was: each
	// kind of mending has to earn its place.
	for how in ([?]bit_set[Pair_Way]{{.Hands, .Arms}, {.Hands}, {.Arms}, {}}) {
		tried := pair_mend_by(pair, how, allocator)
		if bad := pair_badness(pair, tried.after, tried.worse); bad < least {
			least, result = bad, tried
			if bad < .5 {
				break
			}
		}
	}
	result.before, result.changed = drawn, pair_badness(pair, drawn, {}) > least
	if !result.changed {
		result = {clips = {.A = clone_clip(pair.sides[.A].take.clip, allocator), .B = clone_clip(pair.sides[.B].take.clip, allocator)}, before = drawn, after = drawn}
	}
	return
}

// How much is wrong with two clips: how far over its limit and how long each
// fault is, and what either body has now that it had not.
@(private = "file")
pair_badness :: proc(pair: Pair, found: []Pair_Finding, worse: [Duo_Side][]Anim_Finding) -> (bad: f32) {
	for f in found {
		bad += f.value / f.limit * (.2 + f32(f.last - f.first + 1) / f32(pair.frames))
	}
	for list in worse {
		for f in list {
			bad += f.severity == .Fault ? 2 : .05
		}
	}
	return
}

@(private = "file")
Pair_Way :: enum u8 {
	Hands,
	Arms,
}

@(private = "file")
pair_mend_by :: proc(pair: Pair, how: bit_set[Pair_Way], allocator := context.allocator) -> (result: Pair_Mended) {
	temp := context.temp_allocator
	pair := pair
	for side in Duo_Side {
		for &limb in pair.sides[side].limbs {
			slice.fill(limb.held, false)
			slice.fill(limb.move, [3]f32{})
			slice.fill(limb.swivel, 0)
		}
	}
	touches := pair.touches
	if .Hands not_in how {
		pair.touches = nil
	}
	frames := pair.frames
	Way :: struct {
		shift:  [][3]f32,
		push:   [][3]f32,
		clip:   Clip,
		// How far each limb is from where it should be.
		misses: []f32,
	}
	ways: [Duo_Side]Way
	drawn := [Duo_Side]Clip{.A = pair.sides[.A].take.clip, .B = pair.sides[.B].take.clip}
	poses := pair_poses(pair, temp)
	limit := pair.limits.inside * pair.size

	// Trunks first: as far apart as they have to be, half of it each.
	away, apart := pair_apart(pair, &poses, .8 * limit, temp)
	for side in Duo_Side {
		p, w := pair.sides[side], &ways[side]
		own := p.take.clip.frames
		w.shift = make([][3]f32, own, temp)
		w.push = make([][3]f32, own, temp)
		w.clip = drawn[side]
		// Where the other's clip has ended nothing is asked any more, and the
		// body goes back to where it was drawn.
		far := make([]f32, own, temp)
		copy(far, apart)
		peak_ease(far, int(math.round(PARTS_EASE * pair.fps)), temp, p.round)
		for &push, f in w.push {
			push = model.rotate(conj(p.place.rotation), away[f < frames ? f : f - frames < own - f ? frames - 1 : 0] * (far[f] * (side == .A ? -.5 : .5))) / p.place.scale.x
		}
		for &limb, i in p.limbs {
			if !limb.hand {
				for run in p.take.stands[i] {
					for f in run.first ..= run.last {
						limb.held[f] = true
					}
				}
			}
		}
	}
	for touch in pair.touches {
		for f in touch.first ..= touch.last {
			pair.sides[touch.side].limbs[touch.limb].held[f] = true
			if touch.mate >= 0 {
				pair.sides[other_side(touch.side)].limbs[touch.mate].held[f] = true
			}
		}
	}

	// Where on the other each hand is to stay: the middle of where it was, or
	// the way it was drawn along it when it goes far.
	Anchor :: struct {
		bone:    int,
		// Where the hand was nearest to where it belongs.
		best:    int,
		at:      [][3]f32,
		// What brings it onto the surface there, in the bone's space, which way
		// that is, and how hard each frame asks for it.
		onto:    [][3]f32,
		out:     [][3]f32,
		gap:     []f32,
		hard:    []f32,
		// Where the hand is now, and the bone's turn and scale in the shared
		// space.
		now:     [][3]f32,
		turn:    []quaternion128,
		scale:   [][3]f32,
	}
	anchors := make([]Anchor, len(pair.touches), temp)
	for touch, i in pair.touches {
		a := &anchors[i]
		a.bone = -1
		count := touch.last - touch.first + 1
		a.at, a.onto, a.out = make([][3]f32, count, temp), make([][3]f32, count, temp), make([][3]f32, count, temp)
		a.hard, a.gap = make([]f32, count, temp), make([]f32, count, temp)
		a.now, a.turn, a.scale = make([][3]f32, count, temp), make([]quaternion128, count, temp), make([][3]f32, count, temp)
		slice.fill(a.hard, math.pow(TOUCH_EASE * pair.fps, 4) * .1)
		best := max(f32)
		for f in touch.first ..= touch.last {
			for side in Duo_Side {
				body_pose_frame(pair.sides[side].solid, drawn[side], f, &poses[side])
			}
			if gap := pair_gap(pair, &poses, touch.side, touch.limb, touch.part, touch.mate, 2 * pair.size); gap.bone >= 0 && abs(gap.gap) < best {
				best, a.bone, a.best = abs(gap.gap), gap.bone, f - touch.first
			}
		}
		if a.bone < 0 {
			continue
		}
		low, high := ([3]f32)(max(f32)), ([3]f32)(min(f32))
		middle: [3]f32
		for &at, k in a.at {
			at = palm_on(pair, pair_worlds(pair, touch.first + k), touch.side, touch.limb, a.bone)
			low, high = linalg.min(low, at), linalg.max(high, at)
		}
		line := make([]f32, count, temp)
		for axis in 0 ..< 3 {
			for at, k in a.at {
				line[k] = at[axis]
			}
			slice.sort(line)
			middle[axis] = line[count / 2]
		}
		if linalg.length(high - low) * pair.sides[other_side(touch.side)].place.scale.x < STROKES * pair.size {
			slice.fill(a.at, middle)
		}
	}

	hits := make([dynamic]Pair_Hit, temp)
	yields := make([dynamic]Pair_Yield, temp)
	for round in 0 ..= ROUNDS {
		for side in Duo_Side {
			pair_way(pair, side, yields[:], ways[side].push, &ways[side].shift)
			ways[side].clip, ways[side].misses = anim_move(pair.sides[side].body, pair.sides[side].take, pair.sides[side].limbs, ways[side].shift, temp)
		}
		if round == ROUNDS {
			break
		}
		off: f32
		for f in 0 ..< frames {
			for side in Duo_Side {
				body_pose_frame(pair.sides[side].solid, ways[side].clip, f, &poses[side])
			}
			worlds := [Duo_Side][]Transform{.A = poses[.A].world, .B = poses[.B].world}
			// From where a hand is and not from where it was to be: one that cannot
			// reach would be asked for more and more.
			for side in Duo_Side {
				p := pair.sides[side]
				for &limb in p.limbs {
					if limb.hand && limb.held[f] {
						limb.move[f] = worlds[side][limb.bone].translation - p.take.world[f * len(p.body.skeleton.bones) + limb.bone].translation
					}
				}
			}
			if .Arms in how {
				pair_hits(pair, &poses, .8 * limit, &hits)
			}
			for hit in hits {
				off = max(off, hit.depth - limit)
				yields_to(pair, hit, f, .7 * limit, worlds, &yields)
			}
			for touch, i in pair.touches {
				a, k := &anchors[i], f - touch.first
				if k < 0 || f > touch.last || a.bone < 0 {
					continue
				}
				other := pair.sides[other_side(touch.side)]
				under := worlds[other_side(touch.side)][a.bone]
				gap := pair_gap(pair, &poses, touch.side, touch.limb, touch.part, touch.mate, 2 * pair.size)
				a.now[k] = palm_on(pair, worlds, touch.side, touch.limb, a.bone)
				a.turn[k] = other.place.rotation * under.rotation
				a.scale[k] = under.scale * other.place.scale.x
				a.out[k] = model.rotate(conj(a.turn[k]), gap.out)
				a.gap[k] = gap.gap / a.scale[k].x
				// A hand deep in a part may be nearest to any side of it: it goes
				// back to where its own shoulder is.
				axis := linalg.normalize0(other.solid.segments[other.solid.bone_segment[a.bone]].axis)
				from := a.now[k] - axis * linalg.dot(a.now[k], axis)
				if linalg.length(from) < -a.gap[k] {
					own := pair.sides[touch.side]
					shoulder := across(pair, touch.side, worlds[touch.side][own.limbs[touch.limb].bends[0]].translation) - under.translation
					back := model.rotate(conj(under.rotation), shoulder) - a.now[k] * under.scale
					back -= axis * linalg.dot(back, axis)
					a.out[k] = unit_or(back, a.out[k])
				}
				off = max(off, abs(gap.gap), linalg.length(a.at[k] + a.onto[k] - a.now[k]) * a.scale[k].x)
			}
		}
		if off < .002 * pair.size {
			break
		}
		for touch, i in pair.touches {
			a := &anchors[i]
			if a.bone < 0 {
				continue
			}
			pair_onto(a.out, a.gap, a.best, .05 * pair.size)
			// What is missing along the way out, from where the hand is.
			for &out, k in a.out {
				out *= linalg.dot(a.now[k] - a.at[k] - a.onto[k], out) - a.gap[k]
			}
			if len(a.out) > 2 {
				a.out = anim_smooth(a.out, a.hard, pair.fps, TOUCH_EASE, pair.round && len(a.out) == frames, false, temp)
			}
			own, other := pair.sides[touch.side], pair.sides[other_side(touch.side)]
			for &onto, k in a.onto {
				onto += a.out[k]
				move := model.rotate(a.turn[k], a.scale[k] * (a.at[k] + onto - a.now[k]))
				// Two hands come half the way each.
				share: f32 = touch.mate >= 0 ? .5 : 1
				own.limbs[touch.limb].move[touch.first + k] += model.rotate(conj(own.place.rotation), move * share) / own.place.scale.x
				if touch.mate >= 0 {
					other.limbs[touch.mate].move[touch.first + k] -= model.rotate(conj(other.place.rotation), move * share) / other.place.scale.x
				}
			}
		}
	}
	for side in Duo_Side {
		p, w := pair.sides[side], ways[side]
		result.clips[side] = clone_clip(w.clip, allocator)
		for s in w.shift {
			result.moved[side] = max(result.moved[side], anim_mm(p.body, linalg.length(s)))
		}
		for limb, i in p.limbs {
			own := p.take.clip.frames
			for f in 0 ..< (limb.hand || w.misses == nil ? 0 : own) {
				if limb.held[f] {
					result.feet[side] = max(result.feet[side], anim_mm(p.body, w.misses[i * own + f]))
				}
			}
		}
		again := anim_take(p.body, result.clips[side], p.take.loops, temp)
		again.loops = p.take.loops
		result.worse[side] = anim_new_findings(anim_check(p.body, p.take, temp), anim_check(p.body, again, allocator), allocator)
	}
	pair.touches = touches
	result.after = pair_check(pair, result.clips, allocator)
	return
}

// How far apart the two have to be along the ground on each frame, and which
// way from A to B, so that no trunk is in the other's trunk or legs.
@(private = "file")
pair_apart :: proc(pair: Pair, poses: ^[Duo_Side]Body_Pose, limit: f32, allocator := context.allocator) -> (away: [][3]f32, apart: []f32) {
	temp := context.temp_allocator
	up := pair.sides[.A].body.profile.up
	away = make([][3]f32, pair.frames, temp)
	apart = make([]f32, pair.frames, allocator)
	weight := make([]f32, pair.frames, temp)
	slice.fill(weight, 1)
	for &way, f in away {
		worlds := pair_worlds(pair, f)
		way = model.transform_point(pair.sides[.B].place, worlds[.B][pair.sides[.B].body.hips].translation) - worlds[.A][pair.sides[.A].body.hips].translation
		way -= up * linalg.dot(way, up)
	}
	away = anim_smooth(away, weight, pair.fps, .3, pair.round, false, allocator)
	for &way in away {
		way = linalg.length(way) > .05 * pair.size ? linalg.normalize(way) : pair.sides[.A].body.profile.forward
	}
	hits := make([dynamic]Pair_Hit, temp)
	in_each_other :: proc(pair: Pair, poses: ^[Duo_Side]Body_Pose, by: [3]f32, limit: f32, hits: ^[dynamic]Pair_Hit) -> bool {
		pair := pair
		pair.sides[.B].place.translation += by
		pair_hits(pair, poses, limit, hits)
		for hit in hits {
			part, other := pair.sides[hit.side].solid.parts[hit.part], pair.sides[other_side(hit.side)].solid.parts[hit.other]
			// Legs stand where they stand, and arms give way by themselves.
			if (hit.part == 0 || hit.other == 0) && part.role != .Arm && other.role != .Arm {
				return true
			}
		}
		return false
	}
	needed :: proc(pair: Pair, poses: ^[Duo_Side]Body_Pose, f: int, way: [3]f32, limit: f32, hits: ^[dynamic]Pair_Hit) -> f32 {
		for side in Duo_Side {
			body_pose_frame(pair.sides[side].solid, pair.sides[side].take.clip, f, &poses[side])
		}
		if !in_each_other(pair, poses, 0, limit, hits) {
			return 0
		}
		low, high := f32(0), .1 * pair.size
		for in_each_other(pair, poses, way * high, limit, hits) && high < 2 * pair.size {
			low, high = high, high * 2
		}
		for _ in 0 ..< 7 {
			middle := (low + high) / 2
			if in_each_other(pair, poses, way * middle, limit, hits) {
				low = middle
			} else {
				high = middle
			}
		}
		return high
	}
	// Straight back, or to a side where that is much less: two heads go past
	// each other.
	step := max(int(.25 * pair.fps), 1)
	best, turn := max(f32), f32(0)
	for degrees in ([?]f32{0, 30, -30, 60, -60, 90, -90}) {
		q := linalg.quaternion_angle_axis_f32(degrees * math.RAD_PER_DEG, up)
		most: f32
		for f := 0; f < pair.frames; f += step {
			most = max(most, needed(pair, poses, f, model.rotate(q, away[f]), limit, &hits))
		}
		if most < .75 * best {
			best, turn = most, degrees
		}
		if best == 0 {
			break
		}
	}
	for &by, f in apart {
		away[f] = model.rotate(linalg.quaternion_angle_axis_f32(turn * math.RAD_PER_DEG, up), away[f])
		by = needed(pair, poses, f, away[f], limit, &hits)
	}
	return
}

// The ways out from frame to frame made to agree: a hand deep in a part is
// nearer to its far side, but belongs where it came in. It starts from the frame
// that is surest, and where a way is turned round the gap is at least so deep.
@(private = "file")
pair_onto :: proc(outs: [][3]f32, gaps: []f32, from: int, least: f32) {
	for step in ([2]int{1, -1}) {
		way := outs[from]
		for k := from + step; k >= 0 && k < len(outs); k += step {
			if linalg.dot(outs[k], way) < .3 {
				outs[k] = way
				if gaps[k] < 0 {
					gaps[k] = min(gaps[k], -least)
				}
			}
			way = outs[k]
		}
	}
}

// Adds to how far an arm gives way where it is in the other: all of it by an
// arm that is in a trunk or a leg, half by each of two arms.
@(private = "file")
yields_to :: proc(pair: Pair, hit: Pair_Hit, f: int, limit: f32, worlds: [Duo_Side][]Transform, yields: ^[dynamic]Pair_Yield) {
	for turn in 0 ..< 2 {
		side, part, other, out := hit.side, hit.part, hit.other, hit.out
		if turn == 1 {
			side, part, other, out = other_side(side), hit.other, hit.part, -out
		}
		own, against := pair.sides[side], pair.sides[other_side(side)]
		if part == 0 || own.solid.parts[part].role != .Arm {
			continue
		}
		index, known := slice.linear_search(own.parts, part)
		if !known {
			continue
		}
		limb := own.limbs[index]
		excess := (hit.depth - limit) * (other > 0 && against.solid.parts[other].role == .Arm ? .5 : 1)
		at := model.transform_point(model.transform_inverse(own.place), hit.at)
		shoulder, hand := worlds[side][limb.bends[0]].translation, worlds[side][limb.bone].translation
		axis := linalg.normalize0(hand - shoulder)
		from := (at - shoulder) - axis * linalg.dot(at - shoulder, axis)
		// Which way the elbow goes out, and how far for a turn.
		lever := linalg.dot(linalg.cross(axis, from), model.rotate(conj(own.place.rotation), out)) * own.place.scale.x

		y: ^Pair_Yield
		near := int(.3 * pair.fps)
		for &old in yields {
			if old.side == side && old.limb == index && old.other == other && f >= old.first - near && f <= old.last + near {
				y = &old
			}
		}
		if y == nil {
			append(yields, Pair_Yield{side = side, limb = index, other = other, first = f, last = f, by = make([]f32, own.take.clip.frames, context.temp_allocator), eased = make([]f32, own.take.clip.frames, context.temp_allocator)})
			y = &yields[len(yields) - 1]
		}
		y.first, y.last = min(y.first, f), max(y.last, f)
		if y.deepest == 0 {
			// An arm comes from its own shoulder, so that is where it goes back to
			// when it is too deep to tell.
			back := linalg.normalize0(model.rotate(own.place.rotation, shoulder - at))
			y.out = hit.depth > 2 * pair.limits.inside * pair.size && linalg.dot(out, back) < .5 ? back : out
			y.turn = lever < 0 ? -1 : 1
		}
		if hit.depth > y.deepest {
			y.deepest = hit.depth
		}
		if limb.held[f] {
			if abs(lever) > .03 * pair.size {
				y.by[f] = clamp(y.by[f] + .7 * excess / abs(lever), 0, 1.2)
			}
		} else {
			along := clamp(linalg.length(at - shoulder) / limb.length, .4, 1)
			y.by[f] += .7 * excess / along / clamp(linalg.dot(out, y.out), .5, 1)
		}
	}
}

// A side's body and limbs for what its trunk is pushed by, what its hands
// touch and how its arms give way.
@(private = "file")
pair_way :: proc(pair: Pair, side: Duo_Side, yields: []Pair_Yield, push: [][3]f32, shift: ^[][3]f32) {
	temp := context.temp_allocator
	p := pair.sides[side]
	frames := p.take.clip.frames
	weight := make([]f32, frames, temp)
	least := make([]f32, frames, temp)
	slice.fill(least, min(f32))
	slice.fill(weight, math.pow(f32(.12) * pair.fps, 4))
	shift^ = anim_path(p.body, p.take, p.limbs, push, weight, least, 0, .12, p.round, true, temp)
	ease := int(math.ceil(ALONE_EASE * pair.fps))
	alone := frames > pair.frames ? [2]int{pair.frames + ease, p.round ? frames - ease : frames} : {}
	for &limb, i in p.limbs {
		give := make([][3]f32, frames, temp)
		slice.fill(limb.swivel, 0)
		for &y in yields {
			if y.side != side || y.limb != i {
				continue
			}
			copy(y.eased, y.by)
			peak_ease(y.eased, int(math.round(GIVES_EASE * pair.fps)), temp, p.round)
			for by, f in y.eased {
				if limb.held[f] {
					limb.swivel[f] += by * y.turn
				} else {
					give[f] += model.rotate(conj(p.place.rotation), y.out * by) / p.place.scale.x
				}
			}
		}
		slice.fill(least, min(f32))
		anim_limb_way(p.body, p.take, &limb, shift^, least, p.round, true, give, alone)
	}
}
