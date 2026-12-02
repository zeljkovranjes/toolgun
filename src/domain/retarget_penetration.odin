package domain

import "core:math"
import "core:math/linalg"

import "../formats/model"
import "ik"

// Step 5, the penetration post-pass (after Zhu 2026): each frame, the skinned
// samples still inside another part (or under the ground) push the limb they
// are on, or the limb they are in, out by their depth and a margin, with UE5's
// full-body IK (PBIK): an effector on every limb joint holds it where it is but
// the pushed ones, the trunk turns stiffly, the hips stay. A frame is solved
// again until it is clean or out of rounds. The corrections are then smoothed
// over time, and a frame the smoothing leaves penetrating keeps its own.

Penetration_Options :: struct {
	// Samples deeper than the check's tolerance are pushed out to this
	// clearance (a fraction of the height).
	margin:          f32,
	// Detect-and-solve rounds per frame.
	rounds:          int,
	// Projection iterations of the limb joints towards the samples' goals,
	// and how freely each limb's second joint (the shoulder) moves.
	joint_iterations:  int,
	shoulder_mobility: f32,
	ground:          bool,
	// Degrees any bone may turn from its input; a fix that needs more is
	// not taken.
	max_turn:        f32,
	// PBIK: iterations, and how stiffly the trunk's bones turn (0..1).
	iterations:      int,
	trunk_stiffness: f32,
	// Frames of the Gaussian smoothing of the corrections (0 for none).
	smooth:          int,
}

DEFAULT_PENETRATION :: Penetration_Options {
	margin          = 0.004,
	rounds          = 12,
	joint_iterations  = 8,
	shoulder_mobility = 0.5,
	ground          = true,
	max_turn        = 45,
	iterations      = 20,
	trunk_stiffness = 0.8,
	smooth          = 2,
}

Penetration_Pass_Report :: struct {
	// Frames penetrating before the pass, and after it.
	before:  int,
	after:   int,
	// Frames the pass changed.
	solved:  int,
	// The largest turn it gave a bone, in degrees.
	max_turn: f32,
}

// Step 5 on clip (local poses on setup's target), checked with check.
retarget_penetration :: proc(setup: ^Contact_Setup, clip: ^Clip, options: Penetration_Options, check: Check_Options) -> (report: Penetration_Pass_Report) {
	body := &setup.target
	n := len(body.skeleton.bones)
	if n == 0 || clip.frames == 0 || len(body.sample_rest) == 0 {
		return
	}
	pose := &setup.target_pose
	hits := make([dynamic]Body_Hit, 0, 256, context.temp_allocator)
	scratch: ik.Pbik_Scratch
	ik.pbik_scratch_init(&scratch, n, context.temp_allocator)
	settings := ik.PBIK_SETTINGS_DEFAULT
	settings.root = body.root
	settings.root_behavior = .Pin_To_Input
	settings.iterations = options.iterations
	settings.bones = make([]ik.Bone_Settings, n, context.temp_allocator)
	for &b, i in settings.bones {
		if body.bone_part[i] == 0 {
			b.rotation_stiffness = options.trunk_stiffness
		}
	}
	// An effector on every limb joint past the first, the same set every
	// frame so the solver's topology is built once.
	Limb_Effector :: struct {
		part, link: int,
	}
	effectors := make([dynamic]ik.Effector, 0, n, context.temp_allocator)
	links := make([dynamic]Limb_Effector, 0, n, context.temp_allocator)
	for chain, p in body.parts {
		if p == 0 {
			continue
		}
		for b, k in chain.bones {
			if k == 0 || !is_descendant(body.skeleton, b, body.root) {
				continue
			}
			e := ik.effector(b, {}, 1)
			e.pull_chain_alpha = 0
			append(&effectors, e)
			append(&links, Limb_Effector{p, k})
		}
	}
	Goal :: struct {
		point: Solver_Point,
		goal:  [3]f32,
	}
	goals := make([dynamic]Goal, 0, 256, context.temp_allocator)
	s := &setup.solver
	solved := make([]Transform, clip.frames * n, context.temp_allocator)
	input := make([]Transform, clip.frames * n, context.temp_allocator)
	changed := make([]bool, clip.frames, context.temp_allocator)
	current := make([]Transform, n, context.temp_allocator)
	// Whether each frame still penetrates as it stands.
	penetrating := make([]bool, clip.frames, context.temp_allocator)
	margin := options.margin * body.height
	skeleton := body.skeleton
	for f in 0 ..< clip.frames {
		frame_local(skeleton, clip^, f, input[f * n:][:n])
		copy(solved[f * n:][:n], input[f * n:][:n])
		body_pose_frame(body^, clip^, f, pose)
		body_penetrations(body^, pose, check, &hits)
		if len(hits) == 0 {
			continue
		}
		report.before += 1
		penetrating[f] = true
		if len(effectors) == 0 {
			continue
		}
		// Each round pushes from where the last left the pose; the best pose
		// (least summed depth) is kept.
		best := max(f32)
		for round in 0 ..= options.rounds {
			score := penetration_score(body^, pose, check, &hits)
			// A pose that turns a bone further than max_turn from the input
			// is never kept.
			if score < best && (round == 0 || max_deviation(current, input[f * n:][:n]) <= options.max_turn) {
				best = score
				if round > 0 {
					copy(solved[f * n:][:n], current)
					changed[f] = true
				}
			}
			if len(hits) == 0 || round == options.rounds {
				break
			}
			// Where each penetrating sample (or the limb it is in) must go,
			// met by the limb joints (bone lengths kept), then by PBIK.
			joint_solver_load(s, body^, pose.world, options.shoulder_mobility)
			clear(&goals)
			lift: f32
			// Feet stay where step 2 put them, unless they are in the ground.
			free_feet: bit_set[0 ..< 64]
			for h in hits {
				if h.inside == PART_GROUND && h.part > 0 && h.part < 64 {
					free_feet += {int(h.part)}
				}
			}
			for chain, p in body.parts {
				if k := contact_index(chain); k > 0 && chain.role == .Leg && (p >= 64 || p not_in free_feet) {
					joint_solver_pin(s, p, k - 1)
				}
			}
			for h in hits {
				v := pose.samples[h.sample]
				out := h.out * (h.depth + margin)
				part, bone := int(h.part), int(body.sample_bone[h.sample])
				if h.inside == PART_GROUND {
					if !options.ground {
						continue
					}
					if part == 0 {
						lift = max(lift, h.depth + margin)
						continue
					}
				} else if stays(body^, part) > stays(body^, int(h.inside)) {
					// A vertex of the trunk (or a leg) inside a limb that
					// gives way more easily: that limb moves off it.
					if h.segment < 0 {
						continue
					}
					bone = body.segments[h.segment].bone
					out = -out
				}
				point := solver_point(s^, body^, pose.world, bone, model.transform_point(pose.inverse[bone], v))
				if point.a >= 0 {
					append(&goals, Goal{point, v + out})
				}
			}
			for _ in 0 ..< options.joint_iterations {
				for g in goals {
					solver_push(s, g.point, g.goal - solver_position(s^, g.point), 1)
				}
				solver_lengths(s)
			}
			if lift > 0 {
				world_to_local(skeleton, pose.world, current)
				pose.world[body.root].translation += body.up * lift
				if q := skeleton.bones[body.root].parent; q >= 0 {
					current[body.root] = model.transform_mul(model.transform_inverse(pose.world[q]), pose.world[body.root])
				} else {
					current[body.root] = pose.world[body.root]
				}
				for i in body.root + 1 ..< n {
					if q := skeleton.bones[i].parent; q >= 0 {
						pose.world[i] = model.transform_mul(pose.world[q], current[i])
					}
				}
				for &j in s.positions {
					j += body.up * lift
				}
			}
			// Each limb joint's effector where the joints went, turned to point
			// at the next one.
			for &e, i in effectors {
				l := links[i]
				chain := body.parts[l.part]
				j := s.first[l.part] + l.link
				next: [3]f32
				if l.link + 1 < len(chain.bones) {
					next = pose.world[chain.bones[l.link + 1]].translation
				} else {
					next = model.transform_point(pose.world[e.bone], chain.tip)
				}
				from := next - pose.world[e.bone].translation
				to := s.positions[j + 1] - s.positions[j]
				e.position = s.positions[j]
				e.rotation = pose.world[e.bone].rotation
				if linalg.length2(from) > 1e-12 && linalg.length2(to) > 1e-12 {
					e.rotation = linalg.normalize(rotation_between(from, to) * e.rotation)
				}
			}
			if !ik.pbik_solve(&skeleton, pose.world, effectors[:], settings, &scratch) {
				break
			}
			body_pose_update(body^, pose)
			world_to_local(skeleton, pose.world, current)
		}
		penetrating[f] = best > 0
	}
	// Smooth the corrections, keeping a frame's own where smoothing breaks it.
	smoothed := make([]Transform, n, context.temp_allocator)
	radius := options.smooth
	sigma := f32(max(radius, 1)) * 0.5
	for f in 0 ..< clip.frames {
		base := f * n
		any_change := false
		for g in max(f - radius, 0) ..= min(f + radius, clip.frames - 1) {
			any_change ||= changed[g]
		}
		if !any_change {
			continue
		}
		for i in 0 ..< n {
			sum: quaternion128
			total: f32
			for g in max(f - radius, 0) ..= min(f + radius, clip.frames - 1) {
				w := math.exp(-f32((g - f) * (g - f)) / (2 * sigma * sigma))
				d := solved[g * n + i].rotation * conj(input[g * n + i].rotation)
				if d.w < 0 {
					d = -d
				}
				sum += d * quaternion128(w)
				total += w
			}
			correction := linalg.normalize(sum)
			smoothed[i] = solved[base + i]
			smoothed[i].rotation = linalg.normalize(correction * input[base + i].rotation)
		}
		write_local(clip, f, smoothed)
		body_pose_frame(body^, clip^, f, pose)
		body_penetrations(body^, pose, check, &hits)
		if len(hits) > 0 {
			write_local(clip, f, solved[base:][:n])
		} else {
			penetrating[f] = false
		}
	}
	for f in 0 ..< clip.frames {
		base := f * n
		moved := false
		for i in 0 ..< min(n, clip.bone_count) {
			q := clip.rotations[f * clip.bone_count + i] * conj(input[base + i].rotation)
			angle := 2 * math.acos(clamp(abs(q.w), 0, 1)) * math.DEG_PER_RAD
			if angle > 1e-3 {
				moved = true
			}
			report.max_turn = max(report.max_turn, angle)
		}
		if moved {
			report.solved += 1
		}
		if penetrating[f] {
			report.after += 1
		}
	}
	return
}

@(private = "file")
is_descendant :: proc(skeleton: Skeleton, bone, root: int) -> bool {
	for b := bone; b >= 0; b = skeleton.bones[b].parent {
		if b == root {
			return true
		}
	}
	return false
}

@(private = "file")
world_to_local :: proc(skeleton: Skeleton, world, local: []Transform) {
	for bone, i in skeleton.bones {
		local[i] = bone.parent >= 0 ? model.transform_mul(model.transform_inverse(world[bone.parent]), world[i]) : world[i]
	}
}

@(private = "file")
write_local :: proc(clip: ^Clip, frame: int, local: []Transform) {
	base := frame * clip.bone_count
	for i in 0 ..< min(len(local), clip.bone_count) {
		clip.translations[base + i] = local[i].translation
		clip.rotations[base + i] = local[i].rotation
		clip.scales[base + i] = local[i].scale
	}
}

// How firmly a part stays when two touch: the trunk, then legs (they carry
// the feet), then arms, tails and wings.
@(private = "file")
stays :: proc(body: Contact_Body, part: int) -> int {
	if part == 0 {
		return 2
	}
	return body.parts[part].role == .Leg ? 1 : 0
}

// The largest turn between two local poses, in degrees.
@(private = "file")
max_deviation :: proc(a, b: []Transform) -> (largest: f32) {
	for i in 0 ..< len(a) {
		q := a[i].rotation * conj(b[i].rotation)
		largest = max(largest, 2 * math.acos(clamp(abs(q.w), 0, 1)) * math.DEG_PER_RAD)
	}
	return
}
