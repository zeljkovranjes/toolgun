package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

import "../formats/model"
import "ik"

// Step 2, foot contacts: find when each leg's foot is planted on the source,
// then hold it there on the target and re-solve the leg so it reaches.
//
// A leg's contact bone (its toe, or a hoof) is planted while it is low and
// still; the bone above it (the heel) while it is still, whatever its height.
// Gaps shorter than a window are filled and blips shorter than another are
// dropped. A clip that walks in place moves its planted feet with the ground
// it walks on (its treadmill speed, read from the feet), so in place or not a
// planted foot keeps still relative to the ground.
//
// On the target, a planted point is pinned where it lands (the heel where the
// heel lands, the toe where it lands with the heel held), set on the ground in
// its rest clearance, and blended in and out around each contact: what the
// pin moves the point by on the contact's first and last frames fades out
// around it, or, between contacts too close for that, the point eases from
// one pin to the next. Frames found planted on the result by the same rules
// are pinned as well (a fast foot slows into them once pinned). The hips
// drop (and move across) when a leg cannot reach its pin, and every leg is
// re-solved with PBIK (Unreal's full-body IK, src/domain/ik) from the hips to
// its heel, or with FABRIK alone, bone lengths kept and the foot keeping its
// pinned turn. Feet never go below the ground: the heel and toe are kept at
// least their rest clearance above it on every frame.
//
// Papers: Villegas 2021, Kovar 2002 (footskate cleanup), Aristidou 2011 (FABRIK).

// Every threshold and weight of the pass. Heights, speeds and lengths are
// fractions of the source or target body's height.
Foot_Contact_Options :: struct {
	// Multiply each leg's contact rule (Limb.contact: the toe's height above
	// the ground, and its speed per second).
	toe_height_scale: f32,
	toe_speed_scale:  f32,
	// The heel's speed per second under which it is planted.
	heel_speed:       f32,
	// A contact bone whose joint is this close to the ground at rest is a
	// toe, planted at its joint; one higher is planted at its tip.
	toe_joint:        f32,
	// The target's ground is its rest's lowest foot, unless the planted feet
	// stand further than this from it in the clip (a rest off the floor).
	clip_ground:      f32,
	// A foot's ground is its own lowest point in the clip when that is within
	// this of the lowest foot's (a rig whose feet end at different heights).
	own_ground:       f32,
	// Seconds: gaps this short between contacts are filled, contacts this
	// short dropped.
	fill_gap:         f32,
	min_contact:      f32,
	// Seconds over which a pin blends in before and out after a contact.
	blend:            f32,
	// Planted points are set on the ground at their rest clearance.
	plant:            bool,
	// No heel or toe below its rest clearance on any frame.
	keep_above:       bool,
	// The ground is not level, as on stairs: what stands still is held at the
	// height it stands at, on whatever that is. Goes with neither of the two
	// above. In the air only what stays there for this many seconds counts.
	uneven:           bool,
	uneven_held:      f32,
	// The hips drop when a leg cannot reach its pin, and move across for
	// what dropping cannot reach.
	lower_hips:       bool,
	// How far a leg may stretch, as a fraction of its length.
	max_reach:        f32,
	// Ground moving under the feet (an in-place walk) is followed when the
	// feet show it, faster than this per second.
	treadmill:        f32,
	// ...and holds this many times more of the low toes than still ground does.
	treadmill_votes:  f32,
	// On moving ground the feet of a hand-keyed in-place walk slide against
	// it: the speed limits are multiplied by this there.
	treadmill_speed:  f32,
	// A low toe, also up to this share of the ground's own speed, if more:
	// a planted toe keeps still on the ground and a swinging one passes it,
	// faster than the ground, so a share of its speed tells them apart on a
	// fast run in place, whose hand-keyed planted feet drift far more than a
	// walk's (a half also took the frames a toe lifts off in, which then
	// snapped). Not the heel, which is judged by its speed alone: it lifts
	// slower than that as the foot rolls onto its toe.
	treadmill_share:  f32,
	// Contacts found on the result by the same rules are pinned too.
	settle:           bool,
	// What re-solves the legs: Unreal's full-body IK, or FABRIK alone, and
	// how far (a fraction of the height) a two-bone leg's heel may miss its
	// pin before the two-bone solve takes over (a straight leg).
	solver:           Leg_Solver,
	miss:             f32,
	pbik_iterations:  int,
	// FABRIK (PBIK's finish too): iterations and the distance to the pin that is close enough.
	iterations:       int,
	tolerance:        f32,
	// A footstep event (AE_FOOTSTEP) where each foot comes down in the clip
	// written, at this volume (stock walks use 0.75).
	footsteps:        bool,
	footstep_volume:  f32,
}

DEFAULT_FOOT_CONTACTS :: Foot_Contact_Options {
	toe_height_scale = 1,
	toe_speed_scale  = 1,
	heel_speed       = 0.15,
	toe_joint        = 0.04,
	own_ground       = 0.25,
	clip_ground      = 0.1,
	fill_gap         = 0.1,
	min_contact      = 0.05,
	blend            = 0.12,
	plant            = true,
	keep_above       = true,
	lower_hips       = true,
	max_reach        = 0.998,
	treadmill        = 0.05,
	treadmill_votes  = 1.5,
	treadmill_speed  = 3,
	treadmill_share  = 0.25,
	settle           = true,
	solver           = .PBIK,
	miss             = 0.001,
	pbik_iterations  = 20,
	iterations       = 64,
	tolerance        = 1e-6,
	footsteps        = true,
	footstep_volume  = 0.75,
}

// Off level ground, what rises or sinks faster than this share of the height
// in a second does not stand.
@(private = "file")
UNEVEN_RISE :: f32(.03)

Leg_Solver :: enum u8 {
	PBIK,
	FABRIK,
}

// Frames first..last (inclusive) a point is planted.
Contact_Interval :: struct {
	first, last: int,
}

// When one leg's heel and ball are planted (see Foot). A leg whose contact
// bone has neither a toe joint nor a tip has only a heel: the contact bone
// itself, found by the toe's rule.
Leg_Contacts :: struct {
	slot: string,
	heel: []Contact_Interval,
	ball: []Contact_Interval,
}

// What the source's feet do, frame by frame.
Foot_Contacts :: struct {
	legs:   []Leg_Contacts,
	// The ground's speed under the feet per second, in the skeleton's frame:
	// zero unless the clip walks in place.
	ground: [3]f32,
}

// How well the target's feet hold, before and after the pass, in millimetres
// (the target's units when it does not say how long they are).
Foot_Report :: struct {
	contacts:          int,
	legs_with_contact: int,
	// Ground-relative travel of a planted point over one contact, averaged.
	slide_before:      f32,
	slide_after:       f32,
	// Largest distance of a fully planted point from its pin.
	pin_error:         f32,
	// Deepest a heel or toe goes below its rest clearance (0 for none).
	below_before:      f32,
	below_after:       f32,
	// Largest drop given to the hips.
	hips_drop:         f32,
}

// How hard step 2 holds each leg's foot (the most of its heel's and its
// ball's pin) on each frame: weight[frame * len(slots) + leg], legs by slot.
Planted_Feet :: struct {
	slots:  []string,
	weight: []f32,
}

// How hard a leg (by slot) is held on frame f; 0 for a leg or frame not held.
planted_weight :: proc(planted: Planted_Feet, slot: string, f: int) -> f32 {
	legs := len(planted.slots)
	for s, i in planted.slots {
		if s == slot && (f + 1) * legs <= len(planted.weight) && f >= 0 {
			return planted.weight[f * legs + i]
		}
	}
	return 0
}

// The pass as the pipeline runs it.
foot_contacts_pass :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	contacts := detect_foot_contacts(job.source, job.source_clip, job.source_profile, job.options.contacts, job.source_standing, context.temp_allocator)
	came := Clip{name = clip.name, fps = clip.fps, frames = clip.frames, bone_count = clip.bone_count, scales = clip.scales}
	came.translations = slice.clone(clip.translations, context.temp_allocator)
	came.rotations = slice.clone(clip.rotations, context.temp_allocator)
	keep := job.scratch.procedure != nil ? &job.planted_feet : nil
	report.foot_contacts = foot_contacts(job.target, job.target_profile, contacts, job.source_clip.frames, clip, job.options.contacts, job.target_standing, keep, job.scratch)
	if !job.options.contacts.settle {
		return
	}
	// Planted on the result too: pinning slows a foot around its contacts,
	// so a fast foot (a run's) is found planted there by the same rules on
	// the target, a frame or two either side of the source's contacts,
	// where it still slid. Those frames are pinned as well, once, from the
	// clip as it came.
	found := detect_foot_contacts(job.target, clip^, job.target_profile, job.options.contacts, job.target_standing, context.temp_allocator)
	grew := false
	for &leg in contacts.legs {
		for other in found.legs {
			if other.slot == leg.slot {
				heel_grew, ball_grew: bool
				leg.heel, heel_grew = merge_intervals(resample(leg.heel, job.source_clip.frames, clip.frames, context.temp_allocator), other.heel, clip.frames)
				leg.ball, ball_grew = merge_intervals(resample(leg.ball, job.source_clip.frames, clip.frames, context.temp_allocator), other.ball, clip.frames)
				grew ||= heel_grew || ball_grew
			}
		}
	}
	if grew {
		copy(clip.translations, came.translations)
		copy(clip.rotations, came.rotations)
		report.foot_contacts = foot_contacts(job.target, job.target_profile, contacts, clip.frames, clip, job.options.contacts, job.target_standing, keep, job.scratch)
	}
}

// The pass on a clip that ends on its first pose, with the round before and the one
// after: a foot planted across the clip's ends is pinned once, so the last
// frame stays the first. On the clip alone each end had a pin of its own, and
// a walk that looped came out open. Any other clip is taken as it is.
foot_contacts_round_pass :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	// The last frame must be the first again, not one short of it.
	SAME_DEGREES :: 2
	from, _ := loop_seam(job.source, job.source_clip, -1, {}, true)
	onto, _ := loop_seam(job.target, clip^, -1, {}, true)
	if min(clip.frames, job.source_clip.frames) < 3 || max(from, onto) > SAME_DEGREES {
		foot_contacts_pass(job, clip, report)
		return
	}
	rounds := job^
	rounds.source_clip, _ = three_rounds(job.source, job.source_clip, job.source_profile)
	three, travel := three_rounds(job.target, clip^, job.target_profile)
	foot_contacts_pass(&rounds, &three, report)
	report.foot_contacts.contacts = (report.foot_contacts.contacts + 2) / 3

	n := clip.bone_count
	first := (clip.frames - 1) * n
	copy(clip.rotations, three.rotations[first:])
	copy(clip.translations, three.translations[first:])
	for bone, b in job.target.bones[:min(n, len(job.target.bones))] {
		if bone.parent < 0 {
			for f in 0 ..< clip.frames {
				clip.translations[f * n + b] -= travel
			}
		}
	}
	if legs := len(rounds.planted_feet.slots); legs > 0 {
		weight := rounds.planted_feet.weight[(clip.frames - 1) * legs:]
		job.planted_feet = {rounds.planted_feet.slots, weight[:clip.frames * legs]}
	}
}

// A clip that ends on its first pose, three times on end, and how far it goes along the
// ground in one. The last frame of a round is the first of the next.
@(private = "file")
three_rounds :: proc(skeleton: Skeleton, clip: Clip, profile: Body_Profile) -> (three: Clip, travel: [3]f32) {
	temp := context.temp_allocator
	n, round := clip.bone_count, clip.frames - 1
	if len(profile.trunk) > 0 && len(profile.trunk[0].bones) > 0 {
		hips := profile.trunk[0].bones[0]
		world := make([]Transform, len(skeleton.bones), temp)
		global_pose(skeleton, clip, 0, world)
		start := world[hips].translation
		global_pose(skeleton, clip, round, world)
		travel = horizontal(world[hips].translation - start, profile.up)
	}
	three = clip
	three.frames = 3 * round + 1
	three.translations = make([][3]f32, three.frames * n, temp)
	three.rotations = make([]quaternion128, three.frames * n, temp)
	scaled := len(clip.scales) == len(clip.translations)
	three.scales = scaled ? make([][3]f32, three.frames * n, temp) : nil
	for f in 0 ..< three.frames {
		k := min(f / round, 2)
		from := (f - k * round) * n
		copy(three.rotations[f * n:][:n], clip.rotations[from:][:n])
		copy(three.translations[f * n:][:n], clip.translations[from:][:n])
		if scaled {
			copy(three.scales[f * n:][:n], clip.scales[from:][:n])
		}
		for bone, b in skeleton.bones[:min(n, len(skeleton.bones))] {
			if bone.parent < 0 {
				three.translations[f * n + b] += travel * f32(k)
			}
		}
	}
	return
}

// The union of two sets of intervals on frames frames, and whether b adds a frame to a.
@(private)
merge_intervals :: proc(a, b: []Contact_Interval, frames: int) -> (merged: []Contact_Interval, grew: bool) {
	mask := make([]bool, frames, context.temp_allocator)
	for run in a {
		for f in max(run.first, 0) ..= min(run.last, frames - 1) {
			mask[f] = true
		}
	}
	for run in b {
		for f in max(run.first, 0) ..= min(run.last, frames - 1) {
			grew ||= !mask[f]
			mask[f] = true
		}
	}
	return mask_intervals(mask, 0, 1, context.temp_allocator), grew
}

// What a leg pins: its heel (the bone it is solved to) and its ball (-1 for
// none), a point on a bone: its joint, or its tip for a paw or hoof whose
// last bone ends on the ground. The chain runs from the hip to the heel.
@(private = "file")
Foot :: struct {
	limb:       int,
	chain:      []int,
	heel, ball: int,
	// Where the ball is in its bone's frame: zero for its joint.
	tip:        [3]f32,
}

// Creature rigs can end at the actual contact landmark. Extending the
// shin past a terminal paw invents a second foot below the floor and
// turns a planted knee through the paw's rotation.
@(private)
terminal_foot :: proc(skeleton: Skeleton, profile: Body_Profile, limb: Limb) -> bool {
	if profile.creature == .None || profile.kind == .Humanoid || limb.role != .Leg ||
	   limb.contact_bone < 0 || len(limb.chain.bones) == 0 || limb.chain.bones[len(limb.chain.bones)-1] != limb.contact_bone {
		return false
	}
	buf: [192]byte
	parsed := parse_creature_name(skeleton.bones[limb.contact_bone].name, buf[:])
	tokens := parsed.tokens[:parsed.token_count]
	return has_any_tok(tokens, {"paw", "hoof", "foot", "feet"}) && !has_any_tok(tokens, {"toe", "ball", "claw"})
}

// Every leg's foot. A contact bone whose joint is on the ground at rest (a
// toe) is the ball with the bone above it the heel; one whose joint is above
// it (a paw's last bone) is the heel with its tip the ball, the tip one more
// of the bone before it along.
@(private = "file")
leg_feet :: proc(skeleton: Skeleton, profile: Body_Profile, options: Foot_Contact_Options, allocator := context.allocator) -> []Foot {
	rest := make([]Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, rest)
	up := profile.up
	tip_of :: proc(skeleton: Skeleton, rest: []Transform, bone: int) -> (tip: [3]f32, ok: bool) {
		parent := skeleton.bones[bone].parent
		if parent < 0 {
			return
		}
		along := rest[bone].translation - rest[parent].translation
		return model.transform_point(model.transform_inverse(rest[bone]), rest[bone].translation + along), true
	}
	// On a high-ankled humanoid the ankle-to-ball vector can point almost
	// straight down. Extrapolating a paw tip there invents a second foot
	// below the sole and drives the toe as an IK effector instead of the ankle.
	is_toe :: proc(skeleton: Skeleton, profile: Body_Profile, b: int) -> bool {
		return profile.kind == .Humanoid && read_name(skeleton.bones[b].name).kind == .Toe
	}
	ground := max(f32)
	for limb in profile.limbs {
		if limb.role == .Leg && limb.contact_bone >= 0 {
			b := limb.contact_bone
			ground = min(ground, linalg.dot(rest[b].translation, up))
			if terminal_foot(skeleton, profile, limb) {
				continue
			}
			// The bone carried on past its joint reaches the ground for a
			// hoof or paw, whose last bone points down the leg; a toe's
			// joint points forward along the foot, and carried on it would
			// put the ground under the floor.
			if tip, ok := tip_of(skeleton, rest, b); ok && !is_toe(skeleton, profile, b) {
				along := rest[b].translation - rest[skeleton.bones[b].parent].translation
				if -linalg.dot(along, up) >= math.cos(f32(math.PI / 4)) * linalg.length(along) {
					ground = min(ground, linalg.dot(model.transform_point(rest[b], tip), up))
				}
			}
		}
	}
	feet := make([dynamic]Foot, allocator)
	for limb, i in profile.limbs {
		if limb.role != .Leg || len(limb.chain.bones) == 0 {
			continue
		}
		bones := limb.chain.bones
		k := len(bones) - 1
		if at, found := slice.linear_search(bones, limb.contact_bone); found {
			k = at
		} else if limb.contact_bone >= 0 {
			// A foot that is a bone apart from its leg.
			append(&feet, Foot{i, bones, limb.contact_bone, -1, {}})
			continue
		}
		b := bones[k]
		if terminal_foot(skeleton, profile, limb) {
			append(&feet, Foot{i, bones[:k + 1], b, -1, {}})
		} else if linalg.dot(rest[b].translation, up) - ground <= options.toe_joint * profile.height || is_toe(skeleton, profile, b) {
			if k >= 2 {
				append(&feet, Foot{i, bones[:k], bones[k - 1], b, {}})
			} else {
				append(&feet, Foot{i, bones[:k + 1], b, -1, {}})
			}
		} else if tip, ok := tip_of(skeleton, rest, b); ok && k >= 1 {
			append(&feet, Foot{i, bones[:k + 1], b, b, tip})
		} else {
			append(&feet, Foot{i, bones[:k + 1], b, -1, {}})
		}
	}
	return feet[:]
}

@(private = "file")
ball_at :: proc(world: []Transform, foot: Foot) -> [3]f32 {
	return model.transform_point(world[foot.ball], foot.tip)
}

@(private = "file")
horizontal :: proc(v, up: [3]f32) -> [3]f32 {
	return v - up * linalg.dot(v, up)
}

// Finds when the feet of every leg in profile are planted in a clip on
// skeleton (standing: as foot_contacts).
detect_foot_contacts :: proc(skeleton: Skeleton, clip: Clip, profile: Body_Profile, options: Foot_Contact_Options, standing := Skeleton{}, allocator := context.allocator) -> (contacts: Foot_Contacts) {
	Point :: struct {
		limb, foot:     int,
		toe_rule, ball: bool,
	}
	points := make([dynamic]Point, context.temp_allocator)
	legs := make([dynamic]int, context.temp_allocator)
	feet := leg_feet(len(standing.bones) > 0 ? standing : skeleton, profile, options, context.temp_allocator)
	for foot, i in feet {
		append(&legs, foot.limb)
		append(&points, Point{foot.limb, i, foot.ball < 0, false})
		if foot.ball >= 0 {
			append(&points, Point{foot.limb, i, true, true})
		}
	}
	frames := clip.frames
	contacts.legs = make([]Leg_Contacts, len(legs), allocator)
	if frames == 0 || len(points) == 0 || profile.height <= 0 {
		for &leg, i in contacts.legs {
			leg.slot = profile.limbs[legs[i]].slot
		}
		return
	}

	// Every point's path.
	np := len(points)
	path := make([][3]f32, frames * np, context.temp_allocator)
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	for f in 0 ..< frames {
		global_pose(skeleton, clip, f, world)
		for p, i in points {
			path[f * np + i] = p.ball ? ball_at(world, feet[p.foot]) : world[feet[p.foot].heel].translation
		}
	}
	up := profile.up
	h := profile.height
	fps := clip.fps > 0 ? clip.fps : 30
	// Each point's ground: its own lowest, unless that is more than
	// own_ground above the lowest of all (a foot that never comes down).
	ground := max(f32)
	floors := make([]f32, np, context.temp_allocator)
	slice.fill(floors, max(f32))
	for f in 0 ..< frames {
		for i in 0 ..< np {
			floors[i] = min(floors[i], linalg.dot(path[f * np + i], up))
		}
	}
	for floor in floors {
		ground = min(ground, floor)
	}
	for &floor in floors {
		if floor - ground > options.own_ground * h {
			floor = ground
		}
	}
	velocity :: proc(path: [][3]f32, np, frames, i, f: int, fps: f32) -> [3]f32 {
		a, b := max(f - 1, 0), min(f + 1, frames - 1)
		if a == b {
			return {}
		}
		return (path[b * np + i] - path[a * np + i]) * fps / f32(b - a)
	}

	// The ground's speed: the velocity most low toes share (still ground,
	// or the treadmill under an in-place walk), the mean of those within a
	// contact's speed of it. Still ground wins unless it holds clearly fewer.
	low := make([dynamic][3]f32, context.temp_allocator)
	radius := max(f32)
	for p, i in points {
		if !p.toe_rule {
			continue
		}
		rule := profile.limbs[p.limb].contact
		radius = min(radius, rule.speed * options.toe_speed_scale * h)
		for f in 0 ..< frames {
			if linalg.dot(path[f * np + i], up) - floors[i] < rule.height * options.toe_height_scale * h {
				append(&low, horizontal(velocity(path, np, frames, i, f, fps), up))
			}
		}
	}
	near :: proc(samples: [][3]f32, v: [3]f32, radius: f32) -> (count: int, sum: [3]f32) {
		for w in samples {
			if linalg.length(w - v) < radius {
				count += 1
				sum += w
			}
		}
		return
	}
	still, _ := near(low[:], {}, radius)
	best, best_sum := 0, [3]f32{}
	// Some of them stand for all in a long clip, whose time would grow with its
	// square; each still counts all the others.
	for i := 0; i < len(low); i += max(1, len(low) / 2048) {
		if count, sum := near(low[:], low[i], radius); count > best {
			best, best_sum = count, sum
		}
	}
	if best > 0 && f32(best) > f32(still) * options.treadmill_votes {
		if g := best_sum / f32(best); linalg.length(g) > options.treadmill * h {
			contacts.ground = g
		}
	}

	slack: f32 = contacts.ground == {} ? 1 : options.treadmill_speed
	share := linalg.length(contacts.ground) * options.treadmill_share
	fill := int(math.round(options.fill_gap * fps))
	shortest := max(int(math.round(options.min_contact * fps)), 1)
	around := max(int(math.round(.05 * fps)), 1)
	mask := make([]bool, frames, context.temp_allocator)
	for &leg, li in contacts.legs {
		limb := profile.limbs[legs[li]]
		leg.slot = limb.slot
		for p, i in points {
			if p.limb != legs[li] {
				continue
			}
			rule := limb.contact
			for f in 0 ..< frames {
				speed := linalg.length(velocity(path, np, frames, i, f, fps) - contacts.ground)
				if p.toe_rule {
					low := linalg.dot(path[f * np + i], up) - floors[i] < rule.height * options.toe_height_scale * h
					mask[f] = (low || options.uneven) && speed < max(rule.speed * options.toe_speed_scale * slack * h, share)
				} else {
					mask[f] = speed < options.heel_speed * slack * h
				}
				if options.uneven && mask[f] {
					// A foot that is lifted slowly does not stand. Over a
					// moment, so that trembling does not count.
					a, b := max(f - around, 0), min(f + around, frames - 1)
					rise := linalg.dot(path[b * np + i] - path[a * np + i], up)
					mask[f] = abs(rise) * fps < UNEVEN_RISE * h * f32(max(b - a, 1))
				}
			}
			intervals := mask_intervals(mask, fill, shortest, allocator)
			if options.uneven {
				// The top of a jump is slow for a moment, too.
				kept := 0
				for run in intervals {
					height: f32
					for f in run.first ..= run.last {
						height += linalg.dot(path[f * np + i], up) - floors[i]
					}
					height /= f32(run.last - run.first + 1)
					if height < rule.height * options.toe_height_scale * h || f32(run.last - run.first + 1) >= options.uneven_held * fps {
						intervals[kept] = run
						kept += 1
					}
				}
				intervals = intervals[:kept]
			}
			if p.ball {
				leg.ball = intervals
			} else {
				leg.heel = intervals
			}
		}
	}
	return
}

// The height a foot's point stands at over a contact: the middle one, so
// that how it lands and lifts does not count.
@(private = "file")
standing_height :: proc(before: [][2][3]f32, legs, leg, point: int, run: Contact_Interval, up: [3]f32) -> f32 {
	heights := make([]f32, run.last - run.first + 1, context.temp_allocator)
	for &height, k in heights {
		height = linalg.dot(before[(run.first + k) * legs + leg][point], up)
	}
	slice.sort(heights)
	return heights[len(heights) / 2]
}

// The runs of a mask, gaps up to fill frames filled and runs under shortest dropped.
@(private)
mask_intervals :: proc(mask: []bool, fill, shortest: int, allocator := context.allocator) -> []Contact_Interval {
	runs := make([dynamic]Contact_Interval, allocator)
	for f := 0; f < len(mask); {
		if !mask[f] {
			f += 1
			continue
		}
		start := f
		for f < len(mask) && mask[f] {
			f += 1
		}
		if n := len(runs); n > 0 && start - runs[n - 1].last - 1 <= fill {
			runs[n - 1].last = f - 1
		} else {
			append(&runs, Contact_Interval{start, f - 1})
		}
	}
	kept := 0
	for run in runs {
		if run.last - run.first + 1 >= shortest {
			runs[kept] = run
			kept += 1
		}
	}
	resize(&runs, kept)
	return runs[:]
}

// One planted point of one target leg: its weight and pin per frame.
@(private = "file")
Pin_Track :: struct {
	clearance: f32,
	intervals: []Contact_Interval,
	// Per frame: how much the pin holds (0..1) and which interval's it is.
	weight:    []f32,
	nearest:   []i32,
	// Per interval: where its point is held at its first frame.
	pins:      [][3]f32,
	// Frames a pin blends in and out over.
	blend:     int,
}

@(private = "file")
Target_Leg :: struct {
	foot:       Foot,
	chain:      []int,
	heel, ball: Pin_Track,
	has_ball:   bool,
	lengths:    []f32,
	reach:      f32,
	pole:       [3]f32,
}

// Pins the planted feet on clip (local poses on target, frames on the grid
// of a source clip of source_frames frames) where contacts says, re-solving
// the legs, in place. Legs pair with the source's by slot. standing is the
// target posed standing when its rest does not stand (the ground and the
// feet's clearances come from it). planted, when given, gets how hard each
// foot is held, from planted_allocator.
foot_contacts :: proc(target: Skeleton, profile: Body_Profile, contacts: Foot_Contacts, source_frames: int, clip: ^Clip, options: Foot_Contact_Options, standing := Skeleton{}, planted: ^Planted_Feet = nil, planted_allocator := context.allocator) -> (report: Foot_Report) {
	frames := clip.frames
	n := len(target.bones)
	if frames == 0 || n == 0 || profile.height <= 0 {
		return
	}
	temp := context.temp_allocator
	up := profile.up
	fps := clip.fps > 0 ? clip.fps : 30
	blend := max(int(math.round(options.blend * fps)), 0)

	// The ground: the lowest heel or toe at rest; each keeps its own height above it.
	rest := make([]Transform, n, temp)
	stands := len(standing.bones) > 0 ? standing : target
	model.rest_world(stands, rest)
	legs := make([dynamic]Target_Leg, temp)
	ground := max(f32)
	for foot in leg_feet(stands, profile, options, temp) {
		limb := profile.limbs[foot.limb]
		ground = min(ground, linalg.dot(rest[foot.heel].translation, up))
		if foot.ball >= 0 {
			ground = min(ground, linalg.dot(ball_at(rest, foot), up))
		}
		source: ^Leg_Contacts
		for &leg in contacts.legs {
			if leg.slot == limb.slot {
				source = &leg
			}
		}
		leg := Target_Leg{foot = foot, chain = foot.chain, has_ball = foot.ball >= 0}
		if len(foot.chain) == 3 && terminal_foot(stands, profile, limb) {
			// A single-point paw supplies no foot direction. Keep the
			// elbow/knee on its bind side through full extension instead
			// of letting per-frame IK pick either side of the leg.
			h := rest[foot.chain[0]].translation
			k := rest[foot.chain[1]].translation
			axis := linalg.normalize0(rest[foot.heel].translation-h)
			bend := k-h-axis*linalg.dot(k-h, axis)
			if linalg.length(bend) < .015*profile.height {
				bend = profile.forward
				if limb.slot == "front-left" || limb.slot == "front-right" {
					bend = -bend
				}
			}
			leg.pole = linalg.normalize0(bend)
		}
		if source != nil {
			leg.heel.intervals = resample(source.heel, source_frames, frames, temp)
			if leg.has_ball {
				leg.ball.intervals = resample(source.ball, source_frames, frames, temp)
			} else if len(source.ball) > 0 {
				// A toe on the source can plant without its heel. Preserve
				// those intervals on a single-point paw or hoof.
				leg.heel.intervals, _ = merge_intervals(leg.heel.intervals, resample(source.ball, source_frames, frames, temp), frames)
			}
		}
		append(&legs, leg)
	}
	if len(legs) == 0 {
		return
	}
	for &leg in legs {
		leg.heel.clearance = linalg.dot(rest[leg.foot.heel].translation, up) - ground
		if leg.has_ball {
			leg.ball.clearance = linalg.dot(ball_at(rest, leg.foot), up) - ground
		}
		weigh(&leg.heel, frames, blend, temp)
		weigh(&leg.ball, frames, blend, temp)
		report.contacts += len(leg.heel.intervals) + len(leg.ball.intervals)
		if len(leg.heel.intervals) + len(leg.ball.intervals) > 0 {
			report.legs_with_contact += 1
		}
		leg.lengths = make([]f32, len(leg.chain), temp)
	}

	// The hips: the lowest bone above every leg.
	hips := legs[0].chain[0]
	for leg in legs[1:] {
		hips = common_ancestor(target, hips, leg.chain[0])
	}
	if hips == legs[0].chain[0] && len(legs) == 1 {
		hips = target.bones[hips].parent
	}

	// The feet as they come, frame by frame: heel and ball for the pins and
	// the report.
	before := make([][2][3]f32, frames * len(legs), temp)
	world := make([]Transform, n, temp)
	for f in 0 ..< frames {
		global_pose(target, clip^, f, world)
		for leg, i in legs {
			before[f * len(legs) + i] = {world[leg.foot.heel].translation, leg.has_ball ? ball_at(world, leg.foot) : {}}
		}
	}

	// A rest that does not stand on the clip's floor (a BVH's, hips at the
	// origin): the ground is where the planted feet stand in the clip, the
	// median of each planted point less its clearance, when that is more than
	// clip_ground from the rest's ground.
	{
		heights := make([dynamic]f32, temp)
		for leg, i in legs {
			for k in 0 ..< (leg.has_ball ? 2 : 1) {
				track := k == 0 ? leg.heel : leg.ball
				for f in 0 ..< frames {
					if track.weight[f] >= 1 {
						append(&heights, linalg.dot(before[f * len(legs) + i][k], up) - track.clearance)
					}
				}
			}
		}
		if len(heights) > 0 {
			slice.sort(heights[:])
			if floor := heights[len(heights) / 2]; abs(floor - ground) > options.clip_ground * profile.height {
				ground = floor
			}
		}
	}

	// The ground's speed on the target: the median speed of its planted points.
	ground_velocity: [3]f32
	if contacts.ground != {} {
		xs := make([dynamic]f32, temp)
		ys := make([dynamic]f32, temp)
		zs := make([dynamic]f32, temp)
		for leg, i in legs {
			track := leg.has_ball ? leg.ball : leg.heel
			k := leg.has_ball ? 1 : 0
			for run in track.intervals {
				for f in run.first ..< run.last {
					v := horizontal(before[(f + 1) * len(legs) + i][k] - before[f * len(legs) + i][k], up) * fps
					append(&xs, v.x)
					append(&ys, v.y)
					append(&zs, v.z)
				}
			}
		}
		if len(xs) > 0 {
			slice.sort(xs[:])
			slice.sort(ys[:])
			slice.sort(zs[:])
			m := len(xs) / 2
			ground_velocity = {xs[m], ys[m], zs[m]}
		}
	}

	if planted != nil {
		planted.slots = make([]string, len(legs), planted_allocator)
		planted.weight = make([]f32, frames * len(legs), planted_allocator)
		for leg, i in legs {
			planted.slots[i] = profile.limbs[leg.foot.limb].slot
			for f in 0 ..< frames {
				planted.weight[f * len(legs) + i] = max(leg.heel.weight[f], leg.has_ball ? leg.ball.weight[f] : 0)
			}
		}
	}

	// Pins in the order their contacts start. A point that lands while the
	// other point of its foot is held is pinned where the foot puts it (so
	// the two pins keep the foot's shape); else where it lands, the foot
	// set on the ground by its lowest point.
	for &leg, i in legs {
		h, b := 0, 0
		for h < len(leg.heel.intervals) || b < len(leg.ball.intervals) {
			heel_first := b >= len(leg.ball.intervals) || (h < len(leg.heel.intervals) && leg.heel.intervals[h].first <= leg.ball.intervals[b].first)
			if heel_first {
				f := leg.heel.intervals[h].first
				heel, ball := before[f * len(legs) + i][0], before[f * len(legs) + i][1]
				pin := heel
				if options.uneven {
					// Beside the other point as the foot has it, at its own height.
					if leg.has_ball && leg.ball.weight[f] >= 1 && int(leg.ball.nearest[f]) < b {
						pin = pin_at(leg.ball, f, ground_velocity, fps) + heel - ball
					}
					pin += up * (standing_height(before, len(legs), i, 0, leg.heel.intervals[h], up) - linalg.dot(pin, up))
				} else if leg.has_ball && leg.ball.weight[f] >= 1 && int(leg.ball.nearest[f]) < b {
					on := pin_at(leg.ball, f, ground_velocity, fps)
					pin = pivot_above(on, heel - ball, ground + leg.heel.clearance, up)
				} else if options.plant {
					gap := linalg.dot(heel, up) - ground - leg.heel.clearance
					if leg.has_ball {
						gap = min(gap, linalg.dot(ball, up) - ground - leg.ball.clearance)
					}
					pin -= up * gap
				}
				leg.heel.pins[h] = pin
				h += 1
			} else {
				f := leg.ball.intervals[b].first
				heel, ball := before[f * len(legs) + i][0], before[f * len(legs) + i][1]
				pin := ball
				if options.uneven {
					if leg.heel.weight[f] >= 1 && int(leg.heel.nearest[f]) < h {
						pin = pin_at(leg.heel, f, ground_velocity, fps) + ball - heel
					}
					pin += up * (standing_height(before, len(legs), i, 1, leg.ball.intervals[b], up) - linalg.dot(pin, up))
				} else if leg.heel.weight[f] >= 1 && int(leg.heel.nearest[f]) < h {
					on := pin_at(leg.heel, f, ground_velocity, fps)
					pin = pivot_above(on, ball - heel, ground + leg.ball.clearance, up)
				} else if options.plant {
					pin += up * (ground + leg.ball.clearance - linalg.dot(pin, up))
				}
				leg.ball.pins[b] = pin
				b += 1
			}
		}
	}

	// Each frame: where each heel goes and how it turns, the hips lowered for
	// legs that cannot reach, then every leg solved.
	Goal :: struct {
		position: [3]f32,
		rotation: quaternion128,
	}
	longest, iterative := 0, 0
	for leg in legs {
		if leg.pole == {} {
			longest = max(longest, len(leg.chain))
			iterative += 1
		}
	}
	use_pbik := options.solver == .PBIK && hips >= 0 && iterative > 0
	solved := make([][3]f32, use_pbik ? 0 : longest, temp)
	tolerance := options.tolerance * profile.height

	// PBIK (Unreal's full-body IK) on the legs alone: the hips held where
	// they are put, every bone but the legs' fully stiff.
	solver_skeleton := target
	effectors := make([]ik.Effector, use_pbik ? iterative : 0, temp)
	scratch: ik.Pbik_Scratch
	settings := ik.PBIK_SETTINGS_DEFAULT
	if use_pbik {
		ik.pbik_scratch_init(&scratch, n, temp)
		settings.root = hips
		settings.root_behavior = .Pin_To_Input
		settings.iterations = options.pbik_iterations
		settings.finish_iterations = options.iterations
		settings.finish_tolerance = options.tolerance
		settings.bones = make([]ik.Bone_Settings, n, temp)
		for &b in settings.bones {
			b = {rotation_stiffness = 1, position_stiffness = 1}
		}
		for leg in legs {
			if leg.pole != {} {
				continue
			}
			for b in leg.chain {
				settings.bones[b] = {}
			}
		}
	}
	// Each frame: where each heel goes and how it turns, and how far the hips
	// drop (and move across) for legs that cannot reach.
	all_goals := make([]Goal, frames * len(legs), temp)
	drops := make([]f32, frames, temp)
	acrosses := make([][3]f32, frames, temp)
	for f in 0 ..< frames {
		global_pose(target, clip^, f, world)
		drop: f32
		for &leg, i in legs {
			heel := world[leg.foot.heel]
			p, rotation := heel.translation, heel.rotation
			ball_offset: [3]f32
			if leg.has_ball {
				ball_offset = ball_at(world, leg.foot) - p
			}
			hw := leg.heel.weight[f]
			if hw > 0 {
				p = math.lerp(p, held_at(leg.heel, f, ground_velocity, fps, before, len(legs), i, 0), hw)
			}
			if bw := leg.has_ball ? leg.ball.weight[f] : 0; bw > 0 {
				pin := held_at(leg.ball, f, ground_velocity, fps, before, len(legs), i, 1)
				if hw > 0 {
					// Turned towards the ball's pin as much as both hold: a
					// turn by the ball's weight alone snapped the foot when
					// the heel let go (its weight reaching 0) under a held ball.
					turn := linalg.quaternion_slerp(quaternion128(1), linalg.quaternion_between_two_vector3(ball_offset, pin - p), bw * hw)
					rotation = linalg.normalize(turn * rotation)
					ball_offset = model.rotate(turn, ball_offset)
					// Along that line, as far from the pin as the foot is long,
					// as much as the ball holds harder than the heel.
					if bw > hw {
						p = math.lerp(p, pin - ball_offset, (bw - hw) / (1 - hw))
					}
				} else {
					p = math.lerp(p, pin - ball_offset, bw)
				}
			}
			if options.keep_above {
				// A heel too low under a held ball turns up about the ball.
				if bw := leg.has_ball ? leg.ball.weight[f] : 0; bw > 0 && linalg.dot(p, up) < ground + leg.heel.clearance {
					ball := p + ball_offset
					raised := pivot_above(ball, p - ball, ground + leg.heel.clearance, up)
					turn := linalg.quaternion_between_two_vector3(-ball_offset, raised - ball)
					rotation = linalg.normalize(turn * rotation)
					ball_offset = ball - raised
					p = raised
				}
				// A ball too low under a held heel turns up about the heel.
				if leg.has_ball && hw > 0 && linalg.dot(p + ball_offset, up) < ground + leg.ball.clearance {
					raised := pivot_above(p, ball_offset, ground + leg.ball.clearance, up) - p
					turn := linalg.quaternion_between_two_vector3(ball_offset, raised)
					rotation = linalg.normalize(turn * rotation)
					ball_offset = raised
				}
				lift := max(ground + leg.heel.clearance - linalg.dot(p, up), 0)
				if leg.has_ball {
					lift = max(lift, ground + leg.ball.clearance - linalg.dot(p + ball_offset, up))
				}
				p += up * lift
			}
			all_goals[f * len(legs) + i] = {p, rotation}

			reach: f32
			for b, k in leg.chain[1:] {
				leg.lengths[k] = linalg.length(world[b].translation - world[leg.chain[k]].translation)
				reach += leg.lengths[k]
			}
			leg.reach = reach * options.max_reach
			if options.lower_hips && hips >= 0 {
				d := p - world[leg.chain[0]].translation
				if linalg.length(d) > leg.reach {
					// The drop t along -up with |d + up*t| = reach, or the
					// nearest the leg gets when none does.
					du := linalg.dot(d, up)
					disc := du * du - linalg.dot(d, d) + leg.reach * leg.reach
					drop = max(drop, disc >= 0 ? -du - math.sqrt(disc) : -du)
				}
			}
		}
		// What the drop leaves out of reach, the hips move across for: the
		// largest shortfall of any leg.
		across: [3]f32
		if options.lower_hips && hips >= 0 {
			for leg, i in legs {
				d := all_goals[f * len(legs) + i].position - (world[leg.chain[0]].translation - up * drop)
				if excess := linalg.length(d) - leg.reach; excess > 0 {
					if pull := horizontal(d, up); linalg.length(pull) > 1e-9 {
						step := pull * (excess / linalg.length(pull))
						if linalg.length(step) > linalg.length(across) {
							across = step
						}
					}
				}
			}
		}
		drops[f], acrosses[f] = drop, across
	}
	// The hips move smoothly: each frame's drop is the most any frame within
	// the blend needs, eased over the blend, so it is never less than the
	// frame needs and never jumps between frames (a per-frame drop snapped
	// the knees).
	smooth_hips(drops, acrosses, blend, temp)

	for f in 0 ..< frames {
		global_pose(target, clip^, f, world)
		goals := all_goals[f * len(legs):][:len(legs)]
		if drop, across := drops[f], acrosses[f]; drop > 0 || across != {} {
			parent := target.bones[hips].parent
			shift := across - up * drop
			if parent >= 0 {
				inverse := model.transform_inverse(world[parent])
				shift = model.rotate(inverse.rotation, inverse.scale * shift)
			}
			clip.translations[f * clip.bone_count + hips] += shift
			report.hips_drop = max(report.hips_drop, drop)
			global_pose(target, clip^, f, world)
		}
		if use_pbik {
			at := 0
			for leg, i in legs {
				if leg.pole == {} {
					effectors[at] = ik.effector(leg.foot.heel, goals[i].position, goals[i].rotation)
					effectors[at].chain_depth = len(leg.chain)
					at += 1
				}
			}
			ik.pbik_solve(&solver_skeleton, world, effectors, settings, &scratch)
		} else if iterative > 0 {
			for leg, i in legs {
				if leg.pole != {} {
					continue
				}
				chain := leg.chain
				k := len(chain) - 1
				for b, j in chain {
					solved[j] = world[b].translation
				}
				fabrik(solved[:k + 1], leg.lengths[:k], goals[i].position, options.iterations, tolerance)
				for j in 0 ..< k {
					b := chain[j]
					from := world[chain[j + 1]].translation - world[b].translation
					turn := linalg.quaternion_between_two_vector3(from, solved[j + 1] - solved[j])
					world[b].rotation = linalg.normalize(turn * world[b].rotation)
					world[b].translation = solved[j]
				}
				world[chain[k]].rotation = goals[i].rotation
				world[chain[k]].translation = solved[k]
			}
		}
		// A straight leg has no bend to start from: PBIK and FABRIK leave it
		// straight, its heel past a goal nearer than the leg is long (the
		// foot through the floor). A two-bone leg (hip, knee, heel) that
		// misses is solved again by the two-bone solve, bending the way the
		// knee does, or the body's forward when it is straight.
		if miss := options.miss * profile.height; miss > 0 {
			facing := profile.forward
			if hips >= 0 {
				facing = model.rotate(world[hips].rotation * conj(rest[hips].rotation), profile.forward)
			}
			for leg, i in legs {
				if leg.pole == {} && len(leg.chain) == 3 && linalg.length(world[leg.foot.heel].translation - goals[i].position) > miss {
					solve_two_bone_leg(world, leg.chain, goals[i].position, goals[i].rotation, facing)
				}
			}
		}
		for leg, i in legs {
			if leg.pole == {} {
				continue
			}
			if linalg.length(world[leg.foot.heel].translation-goals[i].position) <= tolerance {
				continue
			}
			pole := leg.pole
			if parent := target.bones[leg.chain[0]].parent; parent >= 0 {
				pole = model.rotate(world[parent].rotation*conj(rest[parent].rotation), pole)
			}
			solve_two_bone_leg(world, leg.chain, goals[i].position, goals[i].rotation, pole, true)
		}
		// Rotations only: the bones keep their lengths exactly.
		for leg in legs {
			for b in leg.chain {
				if b >= clip.bone_count {
					continue
				}
				parent := target.bones[b].parent
				local := parent < 0 ? world[b] : model.transform_mul(model.transform_inverse(world[parent]), world[b])
				clip.rotations[f * clip.bone_count + b] = linalg.normalize(local.rotation)
			}
		}
	}

	// How the feet hold now.
	unit := target.unit_meters > 0 ? target.unit_meters * 1000 : 1
	slides_before, slides_after: f32
	previous := make([][2][3]f32, len(legs), temp)
	for f in 0 ..< frames {
		global_pose(target, clip^, f, world)
		for leg, i in legs {
			for k in 0 ..< (leg.has_ball ? 2 : 1) {
				track := k == 0 ? leg.heel : leg.ball
				floor := ground + track.clearance
				now := k == 0 ? world[leg.foot.heel].translation : ball_at(world, leg.foot)
				was := before[f * len(legs) + i][k]
				report.below_before = max(report.below_before, (floor - linalg.dot(was, up)) * unit)
				report.below_after = max(report.below_after, (floor - linalg.dot(now, up)) * unit)
				if track.weight[f] >= 1 {
					report.pin_error = max(report.pin_error, linalg.length(now - pin_at(track, f, ground_velocity, fps)) * unit)
				}
				// Ground-relative travel inside a contact, from the frame before.
				if r := track.nearest[f]; r >= 0 && f > track.intervals[r].first && f <= track.intervals[r].last {
					step := drift(ground_velocity, f - 1, f, fps)
					slides_before += linalg.length(horizontal(was - before[(f - 1) * len(legs) + i][k] - step, up)) * unit
					slides_after += linalg.length(horizontal(now - previous[i][k] - step, up)) * unit
				}
				previous[i][k] = now
			}
		}
	}
	if report.contacts > 0 {
		report.slide_before = slides_before / f32(report.contacts)
		report.slide_after = slides_after / f32(report.contacts)
	}
	return
}

// Drops eased over time (peak_ease), the moves across averaged over the
// same raised cosine.
@(private = "file")
smooth_hips :: proc(drops: []f32, acrosses: [][3]f32, blend: int, allocator := context.allocator) {
	frames := len(drops)
	if blend <= 0 || frames < 2 {
		return
	}
	peak_ease(drops, blend, allocator)
	across := make([][3]f32, frames, allocator)
	copy(across, acrosses)
	for f in 0 ..< frames {
		total: f32
		moved: [3]f32
		for g in max(f - blend, 0) ..= min(f + blend, frames - 1) {
			w := 0.5 * (1 + math.cos(math.PI * f32(g - f) / f32(blend + 1)))
			moved += across[g] * w
			total += w
		}
		acrosses[f] = moved / total
	}
}

// Values eased over time in place: each the largest within blend frames,
// then averaged over a raised cosine as wide, which is never below what the
// frame had and never jumps between frames; round the ends with wrap.
@(private)
peak_ease :: proc(values: []f32, blend: int, allocator := context.allocator, wrap := false) {
	frames := len(values)
	if blend <= 0 || frames < 2 {
		return
	}
	// The frames around f (round the ends when wrap), and where each is.
	lo :: proc(f, blend, frames: int, wrap: bool) -> int {
		return wrap ? f - blend : max(f - blend, 0)
	}
	hi :: proc(f, blend, frames: int, wrap: bool) -> int {
		return wrap ? f + blend : min(f + blend, frames - 1)
	}
	at :: proc(g, frames: int) -> int {
		return (g % frames + frames) % frames
	}
	peak := make([]f32, frames, allocator)
	for f in 0 ..< frames {
		for g in lo(f, blend, frames, wrap) ..= hi(f, blend, frames, wrap) {
			peak[f] = max(peak[f], values[at(g, frames)])
		}
	}
	for f in 0 ..< frames {
		sum, total: f32
		for g in lo(f, blend, frames, wrap) ..= hi(f, blend, frames, wrap) {
			w := 0.5 * (1 + math.cos(math.PI * f32(g - f) / f32(blend + 1)))
			sum += peak[at(g, frames)] * w
			total += w
		}
		values[f] = sum / total
	}
}

// Solves a hip-knee-heel leg in model space for the heel's goal and turn:
// the knee bends towards where it is (the baseline's bend, carried from the
// source; the body's facing when the leg is straight). Only the chain's
// world poses change.
@(private = "file")
solve_two_bone_leg :: proc(world: []Transform, chain: []int, goal: [3]f32, rotation: quaternion128, facing: [3]f32, fixed_pole := false) {
	hip, knee, heel := chain[0], chain[1], chain[2]
	h, k, a := world[hip].translation, world[knee].translation, world[heel].translation
	l1, l2 := linalg.length(k - h), linalg.length(a - k)
	if l1 < 1e-9 || l2 < 1e-9 {
		return
	}
	// The knee's own bend, eased towards the body's forward as the leg
	// straightens, so a straight leg does not flip its knee.
	pole := fixed_pole ? facing : (k - h) + facing * (0.05 * l1)
	new_knee, new_heel := two_bone_soft(h, goal, pole, l1, l2, 0)
	thigh := rotation_between(k - h, new_knee - h)
	shin := rotation_between(model.rotate(thigh, a - k), new_heel - new_knee)
	world[hip].rotation = linalg.normalize(thigh * world[hip].rotation)
	world[knee].rotation = linalg.normalize(shin * thigh * world[knee].rotation)
	world[knee].translation = new_knee
	world[heel].rotation = rotation
	world[heel].translation = new_heel
}

// pivot + offset, turned about pivot so it is no lower than floor and as far
// from pivot.
@(private = "file")
pivot_above :: proc(pivot, offset: [3]f32, floor: f32, up: [3]f32) -> [3]f32 {
	rise := floor - linalg.dot(pivot, up)
	if linalg.dot(offset, up) >= rise {
		return pivot + offset
	}
	length := linalg.length(offset)
	flat := horizontal(offset, up)
	across := linalg.length(flat)
	if rise >= length || across < 1e-9 {
		return pivot + up * rise
	}
	return pivot + up * rise + flat * (math.sqrt(length * length - rise * rise) / across)
}

// How far ground moving at v goes from frame from to frame to.
@(private = "file")
drift :: proc(v: [3]f32, from, to: int, fps: f32) -> [3]f32 {
	return v * f32(to - from) / fps
}

// Where a track's pin is at frame f: its interval's, carried by the ground.
@(private = "file")
pin_at :: proc(track: Pin_Track, f: int, ground: [3]f32, fps: f32) -> [3]f32 {
	return pin_of(track, int(track.nearest[f]), f, ground, fps)
}

// Where a track holds its point at frame f: its pin inside its interval.
// Between two intervals whose blends meet (a foot barely lifted), eased
// from one pin to the next. Else, around an interval, the point as it comes
// (before, the feet as they came, stride legs a frame) moved as far as the
// pin moved it on the interval's nearest frame, so the blend fades a fixed
// correction in and out: blending to the pin itself pulled a swinging foot
// back towards where it stood, further each frame, and snapped the knee and
// the foot at the blend's ends.
@(private = "file")
held_at :: proc(track: Pin_Track, f: int, ground: [3]f32, fps: f32, before: [][2][3]f32, stride, leg, k: int) -> [3]f32 {
	r := int(track.nearest[f])
	run := track.intervals[r]
	b := clamp(f, run.first, run.last)
	if b == f {
		return pin_at(track, f, ground, fps)
	}
	lo, hi := f < run.first ? r - 1 : r, f < run.first ? r : r + 1
	if lo >= 0 && hi < len(track.intervals) && track.intervals[hi].first - track.intervals[lo].last - 1 <= 2 * track.blend {
		a, z := track.intervals[lo].last, track.intervals[hi].first
		x := f32(f - a) / f32(z - a)
		return math.lerp(pin_of(track, lo, f, ground, fps), pin_of(track, hi, f, ground, fps), x * x * (3 - 2 * x))
	}
	return before[f * stride + leg][k] + pin_at(track, b, ground, fps) - before[b * stride + leg][k]
}

// Where interval r of a track holds its point at frame f, carried by the ground.
@(private = "file")
pin_of :: proc(track: Pin_Track, r, f: int, ground: [3]f32, fps: f32) -> [3]f32 {
	return track.pins[r] + ground * f32(f - track.intervals[r].first) / fps
}

// Fills a track's per-frame weights: 1 inside its intervals, easing to 0
// over blend frames around them, from the nearest interval.
@(private = "file")
weigh :: proc(track: ^Pin_Track, frames, blend: int, allocator := context.allocator) {
	track.weight = make([]f32, frames, allocator)
	track.nearest = make([]i32, frames, allocator)
	track.pins = make([][3]f32, len(track.intervals), allocator)
	track.blend = blend
	slice.fill(track.nearest, -1)
	for run, r in track.intervals {
		for f in max(run.first - blend, 0) ..= min(run.last + blend, frames - 1) {
			w: f32 = 1
			if d := max(run.first - f, f - run.last); d > 0 {
				x := 1 - f32(d) / f32(blend + 1)
				w = x * x * (3 - 2 * x)
			}
			if w > track.weight[f] {
				track.weight[f] = w
				track.nearest[f] = i32(r)
			}
		}
	}
}

// Intervals on a grid of from frames carried onto one of to frames.
@(private = "file")
resample :: proc(intervals: []Contact_Interval, from, to: int, allocator := context.allocator) -> []Contact_Interval {
	out := make([]Contact_Interval, len(intervals), allocator)
	if from == to || from <= 1 || to <= 1 {
		copy(out, intervals)
		return out
	}
	s := f32(to - 1) / f32(from - 1)
	for run, i in intervals {
		out[i] = {int(math.round(f32(run.first) * s)), int(math.round(f32(run.last) * s))}
	}
	return out
}

@(private = "file")
common_ancestor :: proc(skeleton: Skeleton, a, b: int) -> int {
	for x := a; x >= 0; x = skeleton.bones[x].parent {
		for y := b; y >= 0; y = skeleton.bones[y].parent {
			if x == y {
				return x
			}
		}
	}
	return -1
}

// FABRIK (Aristidou 2011): moves a chain's joints so its end reaches goal,
// its first joint held and every segment's length kept. Starts from the
// joints as given, so a bent leg keeps the way it bends.
fabrik :: proc(joints: [][3]f32, lengths: []f32, goal: [3]f32, iterations: int, tolerance: f32) {
	k := len(joints) - 1
	if k < 1 {
		return
	}
	base := joints[0]
	total: f32
	for l in lengths {
		total += l
	}
	along :: proc(from, toward: [3]f32, length: f32) -> [3]f32 {
		d := toward - from
		l := linalg.length(d)
		return l > 1e-12 ? from + d * (length / l) : from
	}
	if linalg.length(goal - base) >= total {
		for i in 0 ..< k {
			joints[i + 1] = along(joints[i], goal, lengths[i])
		}
		return
	}
	for _ in 0 ..< iterations {
		if linalg.length(joints[k] - goal) <= tolerance {
			return
		}
		joints[k] = goal
		for i := k - 1; i >= 0; i -= 1 {
			joints[i] = along(joints[i + 1], joints[i], lengths[i])
		}
		joints[0] = base
		for i in 0 ..< k {
			joints[i + 1] = along(joints[i], joints[i + 1], lengths[i])
		}
	}
}
