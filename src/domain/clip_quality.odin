package domain

import "core:math/linalg"
import "core:slice"

import "../formats/model"

// How good a converted clip is, measured on the clip as written: its feet
// (sliding while planted, sinking below the ground), its joints (jumps from
// one frame to the next, bones that stretch), its loop seam, and the final
// check's penetration counts. Lengths in millimetres (skeleton units times
// unit_mm).

Quality_Options :: struct {
	// A bone's turn on a frame off the halfway turn between the frames
	// around it by more than this (degrees, at 30 fps: a pop, not a fast
	// swing) is a jump.
	jump_degrees: f32,
}

DEFAULT_QUALITY :: Quality_Options {
	jump_degrees = 10,
}

Clip_Quality :: struct {
	frames:          int,
	// Planted contacts found on the clip, and how far a planted foot travels
	// along the ground over one: the mean and the worst.
	contacts:        int,
	slide:           f32,
	slide_worst:     f32,
	// The deepest a foot goes below the rig's ground, and on how many frames
	// it is below.
	below:           f32,
	below_frames:    int,
	// The final check's frames with a limb inside the body or another limb,
	// with the ground, and with any penetration, of its frames.
	limb_body:       int,
	limb_limb:       int,
	ground_frames:   int,
	penetrating:     int,
	checked:         int,
	// The largest pop of a bone (its turn off the halfway turn between the
	// frames around it, degrees at 30 fps), its bone, and the frames with a
	// jump.
	jump:            f32,
	jump_bone:       string,
	jump_frames:     int,
	// The largest change of a bone's length from its rest, as a share, and
	// its bone.
	length_error:    f32,
	length_bone:     string,
	// The loop's seam: the worst bone's turn (degrees) and the hips' place.
	looping:         bool,
	seam_degrees:    f32,
	seam:            f32,
	unit_mm:         f32,
}

// Measures clip (local poses on skeleton, finished). contacts are found on
// it with the step-2 options; check is the pipeline's final check (frames
// counted on the clip as it left the passes).
measure_quality :: proc(skeleton: Skeleton, profile: Body_Profile, hips: int, clip: Clip, finish: Finish_Report, check: Penetration_Report, contact_options: Foot_Contact_Options, options: Quality_Options, standing := Skeleton{}) -> (q: Clip_Quality) {
	q.frames = clip.frames
	unit := skeleton.unit_meters > 0 ? skeleton.unit_meters : 0.0254
	q.unit_mm = unit * 1000
	q.limb_body, q.limb_limb, q.ground_frames, q.penetrating, q.checked = check.limb_body, check.limb_limb, check.ground, check.penetrating, check.frames
	q.looping, q.seam_degrees, q.seam = finish.looping, finish.seam_degrees, finish.seam_distance * q.unit_mm
	n := clip.bone_count
	if clip.frames == 0 || n != len(skeleton.bones) {
		return
	}
	up := profile.up
	// Joints: pops and bones that stretch.
	pops := make([]f32, n, context.temp_allocator)
	q.jump_frames = clip_pops(clip, pops, options.jump_degrees)
	for p, i in pops {
		if p > q.jump {
			q.jump, q.jump_bone = p, skeleton.bones[i].name
		}
	}
	for f in 0 ..< clip.frames {
		for bone, i in skeleton.bones {
			rest := linalg.length(bone.rest.translation)
			if bone.parent < 0 || i == hips || rest < 1e-4 * max(profile.height, 1e-6) {
				continue
			}
			e := abs(linalg.length(clip.translations[f * n + i]) - rest) / rest
			if e > q.length_error {
				q.length_error, q.length_bone = e, bone.name
			}
		}
	}

	// Feet: below the ground, and sliding while planted.
	feet := foot_bones(skeleton, profile, context.temp_allocator)
	if len(feet) == 0 || profile.height <= 0 {
		return
	}
	rest := make([]Transform, n, context.temp_allocator)
	model_rest := len(standing.bones) == n ? standing : skeleton
	model.rest_world(model_rest, rest)
	ground := max(f32)
	for b in feet {
		ground = min(ground, linalg.dot(rest[b].translation, up))
	}
	positions := make([][3]f32, clip.frames * n, context.temp_allocator)
	world := make([]Transform, n, context.temp_allocator)
	for f in 0 ..< clip.frames {
		global_pose(skeleton, clip, f, world)
		lowest := max(f32)
		for b in feet {
			positions[f * n + b] = world[b].translation
			lowest = min(lowest, linalg.dot(world[b].translation, up))
		}
		// Within a millimetre is on the ground.
		if below := ground - lowest; below * q.unit_mm > 1 {
			q.below = max(q.below, below * q.unit_mm)
			q.below_frames += 1
		}
	}
	found := detect_foot_contacts(skeleton, clip, profile, contact_options, standing, context.temp_allocator)
	fps := clip.fps > 0 ? clip.fps : 30
	// The ground under an in-place walk moves at the median speed of the
	// planted points over their contacts, as step 2 pins them: the
	// detection's estimate (the commonest speed of low toes, swing frames
	// among them) is only good enough to find the contacts.
	ground_velocity := found.ground
	if ground_velocity != {} {
		xs := make([dynamic]f32, context.temp_allocator)
		ys := make([dynamic]f32, context.temp_allocator)
		zs := make([dynamic]f32, context.temp_allocator)
		for leg in found.legs {
			for l in profile.limbs {
				if l.slot != leg.slot || l.contact_bone < 0 {
					continue
				}
				toe := l.contact_bone
				bone := len(leg.ball) > 0 || terminal_foot(model_rest, profile, l) ? toe : skeleton.bones[toe].parent
				if bone < 0 {
					continue
				}
				for run in (len(leg.ball) > 0 ? leg.ball : leg.heel) {
					for f in run.first ..< run.last {
						v := positions[(f + 1) * n + bone] - positions[f * n + bone]
						v = (v - up * linalg.dot(v, up)) * fps
						append(&xs, v.x)
						append(&ys, v.y)
						append(&zs, v.z)
					}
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
	total: f32 = 0
	for leg in found.legs {
		limb := -1
		for l, i in profile.limbs {
			if l.slot == leg.slot && l.contact_bone >= 0 {
				limb = i
			}
		}
		if limb < 0 {
			continue
		}
		toe := profile.limbs[limb].contact_bone
		heel := skeleton.bones[toe].parent
		measure :: proc(q: ^Clip_Quality, total: ^f32, positions: [][3]f32, n, bone: int, intervals: []Contact_Interval, ground: [3]f32, up: [3]f32, fps: f32) {
			if bone < 0 {
				return
			}
			for run in intervals {
				start := positions[run.first * n + bone]
				worst: f32 = 0
				for f in run.first ..= run.last {
					// Relative to the ground, which moves under an in-place walk.
					d := positions[f * n + bone] - start - ground * f32(f - run.first) / fps
					d -= up * linalg.dot(d, up)
					worst = max(worst, linalg.length(d))
				}
				worst *= q.unit_mm
				q.contacts += 1
				total^ += worst
				q.slide_worst = max(q.slide_worst, worst)
			}
		}
		measure(&q, &total, positions, n, toe, leg.ball, ground_velocity, up, fps)
		measure(&q, &total, positions, n, len(leg.ball) > 0 ? heel : toe, leg.heel, ground_velocity, up, fps)
	}
	if q.contacts > 0 {
		q.slide = total / f32(q.contacts)
	}
	return
}

// Each bone's largest pop over a clip (pops[bone]): its turn on a frame off
// the halfway turn between the frames around it, in degrees scaled to 30 fps
// (a pop shrinks with the square of the frame time). Returns the frames with
// a pop over jump.
clip_pops :: proc(clip: Clip, pops: []f32, jump: f32) -> (frames: int) {
	n := clip.bone_count
	for &p in pops {
		p = 0
	}
	scale_to_30 := clip.fps > 0 ? (clip.fps / 30) * (clip.fps / 30) : 1
	for f in 1 ..< max(clip.frames - 1, 1) {
		jumped := false
		for i in 0 ..< min(n, len(pops)) {
			before := linalg.normalize(clip.rotations[(f - 1) * n + i])
			after := linalg.normalize(clip.rotations[(f + 1) * n + i])
			d := rotation_degrees(linalg.quaternion_slerp(before, after, 0.5), clip.rotations[f * n + i]) * scale_to_30
			pops[i] = max(pops[i], d)
			jumped ||= d > jump
		}
		frames += jumped ? 1 : 0
	}
	return
}
