package domain

import "core:math"
import "core:math/linalg"

import "../formats/model"

// Part B of two-character retargeting: contacts between the two characters,
// found on the source the way foot contacts are: a pair of body parts (one on
// each) touches while their surfaces are close and they move together. Each
// part is a capsule along its bones, sized by the character's height.

Duo_Part :: enum u8 {
	Hand_L,
	Hand_R,
	Forearm_L,
	Forearm_R,
	Shoulder_L,
	Shoulder_R,
	Head,
	Torso,
}

DUO_PART_NAMES := [Duo_Part]string {
	.Hand_L     = "left hand",
	.Hand_R     = "right hand",
	.Forearm_L  = "left forearm",
	.Forearm_R  = "right forearm",
	.Shoulder_L = "left shoulder",
	.Shoulder_R = "right shoulder",
	.Head       = "head",
	.Torso      = "torso",
}

// Each part's capsule radius, and a hand's and head's length past their
// joint, as fractions of the character's height.
Part_Sizes :: struct {
	radius:      [Duo_Part]f32,
	hand_length: f32,
	head_length: f32,
}

DEFAULT_PART_SIZES :: Part_Sizes {
	radius = {
		.Hand_L     = 0.03,
		.Hand_R     = 0.03,
		.Forearm_L  = 0.03,
		.Forearm_R  = 0.03,
		.Shoulder_L = 0.04,
		.Shoulder_R = 0.04,
		.Head       = 0.06,
		.Torso      = 0.075,
	},
	hand_length = 0.1,
	head_length = 0.12,
}

// When two parts are in contact, as foot contacts are found: their surfaces
// within near of each other (a fraction of the pair's mean height) and their
// closest points moving against each other slower than speed (heights per
// second), or their surfaces within touch whatever their speed (a slap, a
// high-five in passing); gaps of fill_gap seconds filled and contacts shorter
// than min_contact dropped.
Duo_Contact_Options :: struct {
	near:        f32,
	speed:       f32,
	touch:       f32,
	fill_gap:    f32,
	min_contact: f32,
	sizes:       Part_Sizes,
}

DEFAULT_DUO_CONTACTS :: Duo_Contact_Options {
	near        = 0.04,
	speed       = 0.6,
	touch       = 0.005,
	fill_gap    = 0.1,
	min_contact = 0.05,
	sizes       = DEFAULT_PART_SIZES,
}

// A contact: part a of character A touches part b of character B over frames
// first..last, closest (in the source's units, surface to surface; below 0
// for parts that overlap) at the frame given.
Duo_Contact :: struct {
	a, b:          Duo_Part,
	first, last:   int,
	closest:       f32,
	closest_frame: int,
}

// A character's parts on its skeleton: each part's bones (the capsule runs
// from one to the other; a hand's and the head's past their joint, along tip
// in the bone's own frame) and its height.
Duo_Body :: struct {
	from:   [Duo_Part]int,
	to:     [Duo_Part]int,
	tip:    [Duo_Part][3]f32,
	// A part without its bones (a rig with no arms) is never in contact.
	has:    [Duo_Part]bool,
	height: f32,
	up:     [3]f32,
	sizes:  Part_Sizes,
}

// A part's capsule at a pose.
Capsule :: struct {
	a, b:   [3]f32,
	radius: f32,
}

// A character's parts from its mapping and profile.
duo_body :: proc(skeleton: Skeleton, mapping: Bone_Mapping, profile: Body_Profile, sizes: Part_Sizes) -> (body: Duo_Body) {
	m := mapping.bones
	body.height = profile.height
	body.up = linalg.normalize0(profile.up)
	body.sizes = sizes
	set :: proc(body: ^Duo_Body, part: Duo_Part, from, to: int) {
		body.from[part], body.to[part] = from, to
		body.has[part] = from >= 0 && (to >= 0 || part == .Hand_L || part == .Hand_R || part == .Head)
	}
	set(&body, .Hand_L, m[.Hand_L], -1)
	set(&body, .Hand_R, m[.Hand_R], -1)
	set(&body, .Forearm_L, m[.Forearm_L], m[.Hand_L])
	set(&body, .Forearm_R, m[.Forearm_R], m[.Hand_R])
	set(&body, .Shoulder_L, m[.Upper_Arm_L], m[.Forearm_L])
	set(&body, .Shoulder_R, m[.Upper_Arm_R], m[.Forearm_R])
	set(&body, .Head, m[.Head], -1)
	top := m[.Neck] >= 0 ? m[.Neck] : m[.Spine_3] >= 0 ? m[.Spine_3] : m[.Spine_2]
	set(&body, .Torso, duo_hips(mapping, profile), top)
	// A hand points on from its forearm, a head from its neck, as at rest,
	// turning with the bone.
	rest := make([]Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, rest)
	from_bones := [?]int{m[.Forearm_L], m[.Forearm_R], m[.Neck] >= 0 ? m[.Neck] : top}
	for part, i in ([?]Duo_Part{.Hand_L, .Hand_R, .Head}) {
		at := body.from[part]
		if at < 0 {
			continue
		}
		direction := body.up
		if b := from_bones[i]; b >= 0 {
			if d := linalg.normalize0(rest[at].translation - rest[b].translation); d != {} {
				direction = d
			}
		}
		body.tip[part] = model.rotate(conj(rest[at].rotation), direction)
	}
	return
}

// Every part's capsule at a pose (model-space transforms).
duo_capsules :: proc(body: Duo_Body, world: []Transform, out: ^[Duo_Part]Capsule) {
	h := body.height
	for part in Duo_Part {
		if !body.has[part] {
			out[part] = {}
			continue
		}
		a := world[body.from[part]].translation
		c := Capsule{a = a, radius = body.sizes.radius[part] * h}
		switch part {
		case .Hand_L, .Hand_R, .Head:
			// Past the joint, away from the bone before it.
			length := part == .Head ? body.sizes.head_length : body.sizes.hand_length
			c.b = a + model.rotate(world[body.from[part]].rotation, body.tip[part]) * length * h
		case .Forearm_L, .Forearm_R, .Shoulder_L, .Shoulder_R, .Torso:
			c.b = world[body.to[part]].translation
		}
		out[part] = c
	}
}

// The closest points of two segments: s along the first, t along the second.
segment_closest :: proc(p0, p1, q0, q1: [3]f32) -> (s, t: f32) {
	d1, d2 := p1 - p0, q1 - q0
	r := p0 - q0
	a, e := linalg.dot(d1, d1), linalg.dot(d2, d2)
	f := linalg.dot(d2, r)
	EPS :: 1e-12
	if a <= EPS && e <= EPS {
		return 0, 0
	}
	if a <= EPS {
		return 0, clamp(f / e, 0, 1)
	}
	c := linalg.dot(d1, r)
	if e <= EPS {
		return clamp(-c / a, 0, 1), 0
	}
	b := linalg.dot(d1, d2)
	denominator := a * e - b * b
	s = denominator > EPS ? clamp((b * f - c * e) / denominator, 0, 1) : 0
	t = (b * s + f) / e
	if t < 0 {
		t = 0
		s = clamp(-c / a, 0, 1)
	} else if t > 1 {
		t = 1
		s = clamp((b - c) / a, 0, 1)
	}
	return
}

// Surface to surface: the capsules' distance less their radii (below 0 inside).
capsule_gap :: proc(x, y: Capsule) -> (gap: f32, s, t: f32) {
	s, t = segment_closest(x.a, x.b, y.a, y.b)
	p := linalg.lerp(x.a, x.b, s)
	q := linalg.lerp(y.a, y.b, t)
	return linalg.length(q - p) - x.radius - y.radius, s, t
}

// The parts' capsules on every frame of both characters' source clips,
// frame-major: capsules[side][f][part].
duo_source_capsules :: proc(job: ^Duo_Job, bodies: [Duo_Side]Duo_Body, frames: int, allocator := context.allocator) -> (capsules: [Duo_Side][][Duo_Part]Capsule) {
	for side in Duo_Side {
		j := &job.slots[side].job
		capsules[side] = make([][Duo_Part]Capsule, frames, allocator)
		world := make([]Transform, len(j.source.bones), context.temp_allocator)
		for f in 0 ..< frames {
			global_pose(j.source, j.source_clip, f, world)
			duo_capsules(bodies[side], world, &capsules[side][f])
		}
	}
	return
}

// Finds the contacts between the two characters on the source.
detect_duo_contacts :: proc(job: ^Duo_Job, options: Duo_Contact_Options, allocator := context.allocator) -> []Duo_Contact {
	frames := min(job.slots[.A].job.source_clip.frames, job.slots[.B].job.source_clip.frames)
	if frames == 0 {
		return nil
	}
	bodies: [Duo_Side]Duo_Body
	for side in Duo_Side {
		j := &job.slots[side].job
		bodies[side] = duo_body(j.source, j.source_mapping, j.source_profile, options.sizes)
	}
	capsules := duo_source_capsules(job, bodies, frames, context.temp_allocator)
	h := (bodies[.A].height + bodies[.B].height) / 2
	fps := job.slots[.A].job.source_clip.fps
	if fps <= 0 {
		fps = 30
	}
	fill := int(math.round(options.fill_gap * fps))
	shortest := max(int(math.round(options.min_contact * fps)), 1)
	near := options.near * h
	speed := options.speed * h
	touch := options.touch * h
	mask := make([]bool, frames, context.temp_allocator)
	gaps := make([]f32, frames, context.temp_allocator)
	contacts := make([dynamic]Duo_Contact, allocator)
	for pa in Duo_Part {
		if !bodies[.A].has[pa] {
			continue
		}
		for pb in Duo_Part {
			if !bodies[.B].has[pb] {
				continue
			}
			any := false
			for f in 0 ..< frames {
				x, y := capsules[.A][f][pa], capsules[.B][f][pb]
				gap, s, t := capsule_gap(x, y)
				gaps[f] = gap
				mask[f] = false
				if gap > near {
					continue
				}
				// How fast the closest points part: their relative velocity,
				// from the frames around.
				f0, f1 := max(f - 1, 0), min(f + 1, frames - 1)
				relative: [3]f32
				if f1 > f0 {
					xa := linalg.lerp(capsules[.A][f0][pa].a, capsules[.A][f0][pa].b, s)
					xb := linalg.lerp(capsules[.A][f1][pa].a, capsules[.A][f1][pa].b, s)
					ya := linalg.lerp(capsules[.B][f0][pb].a, capsules[.B][f0][pb].b, t)
					yb := linalg.lerp(capsules[.B][f1][pb].a, capsules[.B][f1][pb].b, t)
					relative = ((xb - xa) - (yb - ya)) * fps / f32(f1 - f0)
				}
				mask[f] = gap <= touch || linalg.length(relative) < speed
				any ||= mask[f]
			}
			if !any {
				continue
			}
			for run in mask_intervals(mask, fill, shortest, context.temp_allocator) {
				c := Duo_Contact{a = pa, b = pb, first = run.first, last = run.last, closest = max(f32)}
				for f in run.first ..= run.last {
					if gaps[f] < c.closest {
						c.closest, c.closest_frame = gaps[f], f
					}
				}
				append(&contacts, c)
			}
		}
	}
	return contacts[:]
}
