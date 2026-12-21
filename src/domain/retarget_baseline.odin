package domain

// Step 1 of the retargeter, the baseline (after Gleicher 1998): both rests
// aligned to one reference pose through the mapping, each mapped bone's
// world-space rotation from that reference copied across, the spine's bend
// spread over however many bones the target has, twist bones regenerated, and
// the root's motion scaled by the ratio of hip heights.

import "core:math"
import "core:math/linalg"
import "core:slice"

import "../formats/model"

// The pose both rigs are aligned to before rotations are copied.
Reference_Pose :: enum u8 {
	// The target's own (T or A), for a humanoid; each rig's rest otherwise.
	Auto,
	T,
	A,
	// No alignment: each bone moves from its own rest.
	Own_Rest,
}

// The parts the proportion trick (humanoid-retargeter's "natural shoulders,
// neck, head, feet") leaves in the target's own posture: they move from their
// own rest by as much as the source's do, rather than being turned to point
// where the source's point.
Natural_Part :: enum u8 {
	Shoulders,
	Neck,
	Head,
	Feet,
}

Twist_Mode :: enum u8 {
	// Regenerated where the source has no bone of the twist bone's name.
	Regenerate_Missing,
	Regenerate_All,
	// Twist bones hold their rest under their parent.
	Follow,
}

Baseline_Options :: struct {
	reference:      Reference_Pose,
	// Degrees below the horizontal of the arms in the A reference pose.
	a_pose_angle:   f32,
	// The proportion trick, and the parts it keeps natural when on.
	proportion_trick: bool,
	natural:        bit_set[Natural_Part],
	// Bones no role maps follow the source bone of the same name, if any.
	carry_by_name:  bool,
	// Bones keep how far the source's move from their rest offsets (a clip
	// that stretches a spine), scaled with the root's motion.
	carry_offsets:  bool,
	twist:          Twist_Mode,
	// How much of a limb's twist its twist bones take (1 = spread evenly).
	twist_amount:   f32,
	// Scales the root's motion; 0 for the ratio of hip heights.
	root_scale:     f32,
	// Drops the root's motion along the ground (the hips stay over the origin).
	in_place:       bool,
	// A bone shorter than this fraction of the body's height has no direction
	// to align.
	min_bone:       f32,
	// The source's ground is its rest's lowest foot, unless its feet stand
	// further than this fraction of its height from it through the clip (a
	// BVH's rest: hips at the origin, the clip's feet on y = 0).
	clip_ground:    f32,
}

DEFAULT_BASELINE :: Baseline_Options {
	reference     = .Auto,
	a_pose_angle  = 45,
	proportion_trick = true,
	natural       = {.Shoulders, .Neck, .Head, .Feet},
	carry_by_name = true,
	carry_offsets = true,
	twist         = .Regenerate_Missing,
	twist_amount  = 1,
	root_scale    = 0,
	in_place      = false,
	min_bone      = 0.005,
	clip_ground   = 0.1,
}

// How the baseline went.
Baseline_Report :: struct {
	// The pose both rigs were aligned to: T, A, or Unknown for their own rests.
	reference:  Rest_Pose,
	root_scale: f32,
	// The proportion trick and the parts it kept in the target's posture.
	proportion_trick: bool,
	natural:    bit_set[Natural_Part],
	// Target bones by how they were posed.
	by_role:    int,
	spine:      int,
	by_name:    int,
	twist:      int,
	at_rest:    int,
	// Spine bones between the hips and the neck, source and target.
	source_spine: int,
	target_spine: int,
	// Limbs carried chain to chain by their slot (bodies other than two
	// humanoids, whose limbs go role to role).
	limb_chains:  int,
}

@(private = "file")
Bone_Rule :: enum u8 {
	Rest,
	Role,
	Hips,
	Spine,
	Name,
	Twist,
}

@(private = "file")
Twist_Plan :: struct {
	bone:   int,
	limb:   int,
	// The bone after the limb (a forearm's hand), or the limb's parent for an
	// upper limb, whose twist is undone towards the shoulder or hip.
	other:  int,
	upper:  bool,
	weight: f32,
	// The limb's axis in its own rest frame.
	axis:   [3]f32,
	// The twist bone's rest in the limb's frame.
	k0:     quaternion128,
	// The other bone's rest relative to the limb (lower), or the limb's
	// relative to its parent (upper), inverted.
	l0_inv: quaternion128,
	// Continuous half angle for this clip, before the helper's weight.
	half_angle: f32,
}

// Everything the baseline needs per frame, worked out once per clip.
@(private = "file")
Baseline_Plan :: struct {
	rule:      []Bone_Rule,
	// The source bone (Role, Hips, Name), spine slot (Spine) or twist slot.
	from:      []int,
	// Role, Hips: world = m * source world * post. Spine: post of the slot.
	// Name: local = post * source local.
	post:      []quaternion128,
	// The source bone whose offset from its rest a bone takes (-1 for none),
	// and the turn from that bone's parent frame into this one's.
	offset_of: []int,
	offset:    []quaternion128,
	// Scales the offset from the source parent's units to the target's
	// (parents scaled in the file, a glTF armature's 100), with the root's.
	offset_scale: []f32,
	// Target rest translation and scale, source rest ones.
	rest_t:    [][3]f32,
	rest_s:    [][3]f32,
	scale_t:   [][3]f32,
	scale_s:   [][3]f32,
	m:         quaternion128,
	m_inv:     quaternion128,
	ratio:     f32,
	origin_s:  [3]f32,
	origin_t:  [3]f32,
	up_t:      [3]f32,
	// Chains whose bend is spread from the source's bones over the target's
	// by length (the spine; a non-humanoid's trunk and limbs). Each source
	// chain lies in s_bones from its anchor (the bone it hangs from) on,
	// with the inverse reference and where each bone ends along it (0 for
	// the anchor).
	chains:    []Chain_Spread,
	s_bones:   []int,
	s_ref_inv: []quaternion128,
	s_at:      []f32,
	// Spine bones: where each ends along its target chain (0..1).
	t_at:      []f32,
	twists:    []Twist_Plan,
}

@(private = "file")
Chain_Spread :: struct {
	first: int,
	count: int,
}

// The baseline as a pipeline pass: overwrites clip with the source's motion.
baseline_pass :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	report.baseline = retarget_baseline(job^, clip)
}

// Writes clip (on job.target, job.source_clip's frames) from job.source_clip.
retarget_baseline :: proc(job: Retarget_Job, clip: ^Clip) -> (report: Baseline_Report) {
	ns, nt := len(job.source.bones), len(job.target.bones)
	src := job.source_clip
	if nt == 0 || clip.bone_count != nt || src.bone_count != ns || ns == 0 {
		return
	}
	plan := plan_baseline(job, &report, context.temp_allocator)

	source_world := make([]Transform, ns, context.temp_allocator)
	target_world := make([]Transform, nt, context.temp_allocator)
	want := make([]quaternion128, nt, context.temp_allocator)
	cumulative := make([]quaternion128, len(plan.s_bones), context.temp_allocator)
	anchor_delta := make([]quaternion128, len(plan.chains), context.temp_allocator)
	options := job.options.baseline
	// Bones keep the target's reference: its rest, or its standing pose.
	reference := standing_of(job.target, job.target_standing)

	for f in 0 ..< min(src.frames, clip.frames) {
		global_pose(job.source, src, f, source_world)
		at := f * nt
		source_at := f * ns

		// Each chain's bend from its anchor, cumulative along it.
		for c, i in plan.chains {
			anchor := source_world[plan.s_bones[c.first]].rotation * plan.s_ref_inv[c.first]
			anchor_delta[i] = anchor
			inverse := conj(anchor)
			cumulative[c.first] = 1
			for k in c.first + 1 ..< c.first + c.count {
				cumulative[k] = inverse * (source_world[plan.s_bones[k]].rotation * plan.s_ref_inv[k])
			}
		}

		// World rotations every mapped and spine bone takes.
		for rule, t in plan.rule {
			#partial switch rule {
			case .Role, .Hips:
				want[t] = linalg.normalize(plan.m * source_world[plan.from[t]].rotation * plan.post[t])
			case .Spine:
				c := plan.chains[plan.from[t]]
				bend := spine_bend(cumulative[c.first:][:c.count], plan.s_at[c.first:][:c.count], plan.t_at[t])
				want[t] = linalg.normalize(plan.m * (anchor_delta[plan.from[t]] * bend) * plan.post[t])
			}
		}

		// Down the target's tree: world poses and the locals written out.
		for bone, t in reference.bones {
			parent := bone.parent
			local := bone.rest
			switch plan.rule[t] {
			case .Rest:
			case .Role, .Spine:
				local.rotation = parent >= 0 ? conj(target_world[parent].rotation) * want[t] : want[t]
				if s := plan.offset_of[t]; s >= 0 {
					local.translation = plan.rest_t[t] + model.rotate(plan.offset[t], src.translations[source_at + s] - plan.rest_s[t]) * plan.offset_scale[t]
				}
			case .Hips:
				offset := source_world[plan.from[t]].translation - plan.origin_s
				moved := model.rotate(plan.m, offset) * plan.ratio
				if options.in_place {
					moved = plan.up_t * linalg.dot(moved, plan.up_t)
				}
				world := Transform{plan.origin_t + moved, want[t], bone.rest.scale}
				if parent >= 0 {
					world.scale = target_world[parent].scale * bone.rest.scale
					local = model.transform_mul(model.transform_inverse(target_world[parent]), world)
					local.scale = bone.rest.scale
				} else {
					local = world
				}
			case .Name:
				s := plan.from[t]
				local = {
					translation = plan.rest_t[t] + model.rotate(plan.offset[t], src.translations[source_at + s] - plan.rest_s[t]) * plan.offset_scale[t],
					rotation = linalg.normalize(plan.post[t] * src.rotations[source_at + s]),
					scale = plan.scale_t[t] * src.scales[source_at + s] / plan.scale_s[t],
				}
			case .Twist:
				p := &plan.twists[plan.from[t]]
				limb := want[p.limb]
				twist: quaternion128 = 1
				if p.upper {
					if p.other < t {
						relative := p.l0_inv * (conj(target_world[p.other].rotation) * limb)
						twist = twist_power(relative, p, -(1 - p.weight) * options.twist_amount)
					}
				} else {
					relative := (conj(limb) * want[p.other]) * p.l0_inv
					twist = twist_power(relative, p, p.weight * options.twist_amount)
				}
				w := limb * twist * p.k0
				local.rotation = linalg.normalize(parent >= 0 ? conj(target_world[parent].rotation) * w : w)
			}
			target_world[t] = parent >= 0 ? model.transform_mul(target_world[parent], local) : local
			clip.translations[at + t] = local.translation
			clip.rotations[at + t] = local.rotation
			clip.scales[at + t] = local.scale
		}
	}
	return
}

// The cumulative spine rotation at a fraction along the target's chain: the
// source's, blended inside the source bone that spans it.
@(private = "file")
spine_bend :: proc(cumulative: []quaternion128, ends: []f32, at: f32) -> quaternion128 {
	n := len(cumulative)
	// cumulative[0] is the hips (no bend), cumulative[k] the k-th bone's end.
	k := 0
	for k + 1 < n && ends[k + 1] <= at {
		k += 1
	}
	if k + 1 >= n {
		return cumulative[n - 1]
	}
	span := ends[k + 1] - ends[k]
	t := span > 0 ? (at - ends[k]) / span : 1
	if t <= 0 {
		return cumulative[k]
	}
	step := conj(cumulative[k]) * cumulative[k + 1]
	return cumulative[k] * quaternion_power(step, t)
}

// q raised to t: the same axis, t times the angle.
@(private = "file")
quaternion_power :: proc(q: quaternion128, t: f32) -> quaternion128 {
	q := q
	if q.w < 0 {
		q = -q
	}
	v := [3]f32{q.x, q.y, q.z}
	s := linalg.length(v)
	if s < 1e-9 {
		return 1
	}
	angle := 2 * math.atan2(s, q.w) * t
	axis := v / s
	half := angle * 0.5
	sh := math.sin(half)
	return quaternion(w = math.cos(half), x = axis.x * sh, y = axis.y * sh, z = axis.z * sh)
}

// Unwrap before dividing the rotation among helpers. Otherwise a wrist
// going from +179 to -179 turns a half-weight helper backwards by 179°.
@(private = "file")
twist_power :: proc(q: quaternion128, p: ^Twist_Plan, t: f32) -> quaternion128 {
	along := linalg.dot([3]f32{q.x, q.y, q.z}, p.axis)
	// At a 180° swing the twist is undefined. Keep the preceding value.
	length := math.sqrt(q.w * q.w + along * along)
	if length >= 1e-9 {
		// Use the same normalized swing/twist decomposition as the other
		// baseline rotations so the contact solver sees the same bind pose.
		v := p.axis * along
		twist := quaternion(w = q.w, x = v.x, y = v.y, z = v.z) / quaternion128(length)
		raw := math.atan2(q.w < 0 ? -along : along, abs(q.w))
		turns := math.round((p.half_angle - raw) / math.PI)
		p.half_angle = raw + math.PI * turns
		if turns == 0 {
			return quaternion_power(twist, t)
		}
	}
	half := p.half_angle * t
	v := p.axis * math.sin(half)
	return quaternion(w = math.cos(half), x = v.x, y = v.y, z = v.z)
}

@(private = "file")
plan_baseline :: proc(job: Retarget_Job, report: ^Baseline_Report, allocator := context.allocator) -> (plan: Baseline_Plan) {
	context.allocator = allocator
	options := job.options.baseline
	ns, nt := len(job.source.bones), len(job.target.bones)
	sm, tm := job.source_mapping, job.target_mapping

	// The frame change from the source's body axes to the target's.
	plan.m = frame_change(job.source_profile, job.target_profile)
	plan.m_inv = conj(plan.m)
	plan.up_t = linalg.normalize0(job.target_profile.up)

	// The reference both rigs are aligned to.
	reference := options.reference
	humanoids := job.source_profile.kind == .Humanoid && job.target_profile.kind == .Humanoid
	pose := Rest_Pose.Unknown
	switch reference {
	case .Own_Rest:
	case .T:
		pose = .T
	case .A:
		pose = .A
	case .Auto:
		if humanoids {
			pose = rest_pose_of(standing_of(job.target, job.target_standing), tm)
			if pose == .Unknown {
				pose = .T
			}
		}
	}
	if !humanoids {
		pose = .Unknown
	}
	report.reference = pose
	report.proportion_trick = options.proportion_trick
	report.natural = options.proportion_trick ? options.natural : {}

	// Each rig's reference: its rest, or the standing frame a rest that does
	// not stand (a horse's folded legs, LaFAN1's line) gives.
	source_rest := make([]Transform, ns)
	target_rest := make([]Transform, nt)
	// Every rest a bone keeps or moves from is this reference's.
	source_skeleton := standing_of(job.source, job.source_standing)
	target_skeleton := standing_of(job.target, job.target_standing)
	model.rest_world(source_skeleton, source_rest)
	model.rest_world(target_skeleton, target_rest)

	// Two humanoids go role to role with their spines spread; other bodies
	// go chain to chain: the trunk's root as the hips, the rest of the trunk
	// and each limb (by its slot) spread by length.
	pairs := make([dynamic]Chain_Pair)
	hips_s, hips_t := sm.bones[.Hips], tm.bones[.Hips]
	s_chain, t_chain: []int
	if humanoids {
		s_chain = spine_chain(job.source, sm)
		t_chain = spine_chain(job.target, tm)
		if len(s_chain) > 0 && len(t_chain) > 0 && hips_s >= 0 && hips_t >= 0 {
			append(&pairs, Chain_Pair{hips_s, s_chain, t_chain, chain_end(sm), chain_end(tm), false})
		} else {
			s_chain, t_chain = nil, nil
		}
	} else {
		hips_s, hips_t = trunk_root(job.source_profile, hips_s), trunk_root(job.target_profile, hips_t)
		trunk_s, trunk_t := trunk_bones(job.source_profile, hips_s), trunk_bones(job.target_profile, hips_t)
		if hips_s >= 0 && hips_t >= 0 && len(trunk_s) > 0 && len(trunk_t) > 0 {
			append(&pairs, Chain_Pair{hips_s, trunk_s, trunk_t, -1, -1, false})
		}
	}
	if !humanoids || job.target_profile.creature == .Winged_Humanoid && job.source_profile.creature == .Winged_Humanoid {
		matches, _ := pair_limbs(job.source_profile, job.target_profile)
		for limb, i in job.target_profile.limbs {
			// A humanoid's arms and legs already transfer via the role map.
			if matches[i] < 0 || (humanoids && limb.role != .Wing && limb.role != .Tail) {
				continue
			}
			from := job.source_profile.limbs[matches[i]]
			if len(from.chain.bones) == 0 || len(limb.chain.bones) == 0 {
				continue
			}
			anchor := job.source.bones[from.chain.bones[0]].parent
			if anchor < 0 {
				continue
			}
			append(&pairs, Chain_Pair{anchor, from.chain.bones, limb.chain.bones, -1, -1, limb.role == .Leg})
			report.limb_chains += 1
		}
	}

	source_ref := reference_rotations(job.source, source_rest, sm, job.source_profile, s_chain, pose, options)
	target_ref := reference_rotations(job.target, target_rest, tm, job.target_profile, t_chain, pose, options)

	// Hip heights and the ground under the hips, from each rig's standing pose.
	hs, origin_s := hip_height(standing_of(job.source, job.source_standing), hips_s, sm, job.source_profile)
	ht, origin_t := hip_height(standing_of(job.target, job.target_standing), hips_t, tm, job.target_profile)
	plan.ratio = options.root_scale
	if plan.ratio <= 0 {
		switch {
		case hs > 0 && ht > 0:
			plan.ratio = ht / hs
		case job.source_profile.height > 0 && job.target_profile.height > 0:
			plan.ratio = job.target_profile.height / job.source_profile.height
		case:
			plan.ratio = 1
		}
	}
	report.root_scale = plan.ratio
	plan.origin_s = origin_s
	plan.origin_t = origin_t
	// A source rest off its clip's floor: the hips' height is measured from
	// where the clip's feet stand, or every frame floats (or sinks) by the
	// gap, scaled. A target of the same skeleton shares the clip's floor.
	if up_s := linalg.normalize0(job.source_profile.up); hips_s >= 0 && linalg.length(up_s) > 0.5 {
		if floor, ok := clip_floor(job.source, job.source_clip, sm, job.source_profile); ok {
			lift := floor - linalg.dot(origin_s, up_s)
			if abs(lift) > options.clip_ground * job.source_profile.height {
				plan.origin_s += up_s * lift
				if same_skeleton(job.source, job.target) {
					plan.origin_t += linalg.normalize0(job.target_profile.up) * lift
				}
			}
		}
	}

	plan.rule = make([]Bone_Rule, nt)
	plan.from = make([]int, nt)
	plan.post = make([]quaternion128, nt)
	plan.rest_t = make([][3]f32, nt)
	plan.rest_s = make([][3]f32, nt)
	plan.scale_t = make([][3]f32, nt)
	plan.scale_s = make([][3]f32, nt)

	// Chains: the source's bones as cumulative deltas from their anchor, the
	// target's by where they end along their own chain. A bone at the same
	// place in chains of one length takes its partner's offset too.
	total := 0
	for pair in pairs {
		total += len(pair.source) + 1
	}
	plan.chains = make([]Chain_Spread, len(pairs))
	plan.s_bones = make([]int, total)
	plan.s_ref_inv = make([]quaternion128, total)
	plan.s_at = make([]f32, total)
	plan.t_at = make([]f32, nt)
	spread_from := make([]int, nt, context.temp_allocator)
	at := 0
	for pair, i in pairs {
		count := len(pair.source) + 1
		plan.chains[i] = {at, count}
		plan.s_bones[at] = pair.anchor
		copy(plan.s_bones[at + 1:], pair.source)
		for k in 0 ..< count {
			plan.s_ref_inv[at + k] = conj(source_ref[plan.s_bones[at + k]])
		}
		source_ends := plan.s_at[at + 1:][:count - 1]
		ends := make([]f32, len(pair.target), context.temp_allocator)
		if pair.leg && len(pair.source) >= 2 && len(pair.target) >= 2 {
			// A paw rotates independently of its shin. Never interpolate
			// that last rotation into the knee, even if a hock is missing.
			leg_ends(source_rest, pair.source, source_ends)
			if len(pair.source) == len(pair.target) {
				copy(ends, source_ends)
			} else {
				leg_ends(target_rest, pair.target, ends)
			}
		} else {
			chain_ends(source_rest, pair.source, pair.source_end, source_ends)
			chain_ends(target_rest, pair.target, pair.target_end, ends)
		}
		for b, k in pair.target {
			if plan.rule[b] != .Rest {
				continue
			}
			plan.rule[b] = .Spine
			plan.from[b] = i
			plan.t_at[b] = ends[k]
			plan.post[b] = plan.m_inv * target_ref[b]
			spread_from[b] = len(pair.source) == len(pair.target) ? pair.source[k] : -1
		}
		at += count
	}
	report.source_spine = len(s_chain)
	report.target_spine = len(t_chain)

	// Mapped roles both rigs have (two humanoids), or the hips alone.
	for role in Role {
		t, s := tm.bones[role], sm.bones[role]
		if role == .Hips {
			t, s = hips_t, hips_s
		} else if !humanoids {
			continue
		}
		if t < 0 || s < 0 || plan.rule[t] != .Rest || in_chain(s_chain, s) {
			continue
		}
		plan.rule[t] = role == .Hips ? .Hips : .Role
		plan.from[t] = s
		plan.post[t] = conj(source_ref[s]) * plan.m_inv * target_ref[t]
	}
	// A finger segment the source lacks (the Soldier's two-bone pinky) moves
	// with the segment before it, which the reference keeps it straight on.
	if humanoids {
		for role in Role.Thumb_1_L ..= Role.Pinky_3_R {
			t := tm.bones[role]
			segment := (int(role) - int(Role.Thumb_1_L)) % 3
			if t < 0 || segment == 0 || sm.bones[role] >= 0 || plan.rule[t] != .Rest {
				continue
			}
			s := sm.bones[Role(int(role) - 1)]
			if s < 0 && segment == 2 {
				s = sm.bones[Role(int(role) - 2)]
			}
			if s < 0 {
				continue
			}
			plan.rule[t] = .Role
			plan.from[t] = s
			plan.post[t] = conj(source_ref[s]) * plan.m_inv * target_ref[t]
		}
	}

	// Twist bones on limbs the source moves.
	twists := make([dynamic]Twist_Plan)
	is_twist := make([]int, nt)
	for &x in is_twist {
		x = -1
	}
	if options.twist != .Follow {
		for tw in job.target_twists {
			if tw.bone < 0 || tw.bone >= nt || plan.rule[tw.bone] != .Rest {
				continue
			}
			if p, ok := twist_plan(job.target, target_rest, tm, plan.rule, tw); ok {
				is_twist[tw.bone] = len(twists)
				append(&twists, p)
			}
		}
	}
	plan.twists = twists[:]

	// Profiles handle the main limb chains. Remaining appendages can still
	// match across DCC spelling conventions, but only when both rigs have
	// one unambiguous instance of the same semantic joint. An exact name
	// always wins. Never infer an IK target, twist or an opposite-side bone.
	aliases: map[string]int
	keys: []string
	if options.carry_by_name && job.source_profile.creature != .None && job.source_profile.creature == job.target_profile.creature {
		aliases = make(map[string]int, ns, context.temp_allocator)
		for bone, i in source_skeleton.bones {
			if key := creature_bone_key(bone.name); key != "" {
				aliases[key] = key in aliases ? -1 : i
			}
		}
		keys = make([]string, nt, context.temp_allocator)
		taken := make(map[string]bool, nt, context.temp_allocator)
		for bone, i in target_skeleton.bones {
			key := creature_bone_key(bone.name)
			if key == "" {
				continue
			}
			if taken[key] {
				delete_key(&aliases, key)
			}
			taken[key], keys[i] = true, key
		}
	}

	for bone, t in target_skeleton.bones {
		if plan.rule[t] != .Rest {
			continue
		}
		if is_twist[t] >= 0 && options.twist == .Regenerate_All {
			plan.rule[t], plan.from[t] = .Twist, is_twist[t]
			continue
		}
		if options.carry_by_name {
			s := model.find_bone(job.source, bone.name)
			if s < 0 && keys != nil {
				if candidate, unique := aliases[keys[t]]; unique {
					s = candidate
				}
			}
			if s >= 0 {
				plan.rule[t] = .Name
				plan.from[t] = s
				plan.post[t] = bone.rest.rotation * conj(source_skeleton.bones[s].rest.rotation)
				plan.scale_t[t] = bone.rest.scale
				plan.scale_s[t] = safe_scale(source_skeleton.bones[s].rest.scale)
				continue
			}
		}
		if is_twist[t] >= 0 {
			plan.rule[t], plan.from[t] = .Twist, is_twist[t]
		}
	}

	// Offsets: each bone's source bone, its translation's frame turned from the
	// source parent's rest to the target parent's.
	plan.offset_of = make([]int, nt)
	plan.offset = make([]quaternion128, nt)
	plan.offset_scale = make([]f32, nt)
	for bone, t in target_skeleton.bones {
		s := -1
		#partial switch plan.rule[t] {
		case .Name:
			s = plan.from[t]
		case .Role:
			s = options.carry_offsets ? plan.from[t] : -1
		case .Spine:
			s = options.carry_offsets ? spread_from[t] : -1
		}
		plan.offset_of[t] = s
		plan.rest_t[t] = bone.rest.translation
		if s < 0 {
			continue
		}
		plan.rest_s[t] = source_skeleton.bones[s].rest.translation
		from_parent: quaternion128 = 1
		onto_parent: quaternion128 = 1
		from_scale, onto_scale: f32 = 1, 1
		if p := job.source.bones[s].parent; p >= 0 {
			from_parent, from_scale = source_rest[p].rotation, abs(source_rest[p].scale.x)
		}
		if bone.parent >= 0 {
			onto_parent, onto_scale = target_rest[bone.parent].rotation, abs(target_rest[bone.parent].scale.x)
		}
		plan.offset_scale[t] = onto_scale > 1e-12 ? plan.ratio * from_scale / onto_scale : plan.ratio
		plan.offset[t] = linalg.normalize(conj(onto_parent) * plan.m * from_parent)
	}
	// A detached IK goal's translation includes the limb's whole swing.
	// On an attached target the parent rotations already carry that swing;
	// adding it again as a local offset can put the foot above the hips.
	if humanoids && options.carry_offsets {
		for pair in CHAINS {
			if role_kind(pair[1]) not_in (bit_set[Role_Kind]{.Forearm, .Hand, .Calf, .Foot, .Toe}) {
				continue
			}
			a, b := sm.bones[pair[0]], sm.bones[pair[1]]
			parent, child := tm.bones[pair[0]], tm.bones[pair[1]]
			if a < 0 || b < 0 || parent < 0 || child < 0 || plan.offset_of[child] != b {
				continue
			}
			if !is_ancestor(job.source, a, b) && is_ancestor(job.target, parent, child) {
				plan.offset_of[child] = -1
			}
		}
	}

	for rule in plan.rule {
		switch rule {
		case .Rest:
			report.at_rest += 1
		case .Role, .Hips:
			report.by_role += 1
		case .Spine:
			report.spine += 1
		case .Name:
			report.by_name += 1
		case .Twist:
			report.twist += 1
		}
	}
	return
}

// A source chain and the target chain its bend spreads over, the bone the
// source's hangs from, and the bone after each chain's last (-1 for a tip).
@(private = "file")
Chain_Pair :: struct {
	anchor:     int,
	source:     []int,
	target:     []int,
	source_end: int,
	target_end: int,
	leg:        bool,
}

@(private = "file")
leg_ends :: proc(world: []Transform, chain: []int, ends: []f32) {
	tip := len(chain) - 1
	chain_ends(world, chain[:tip], chain[tip], ends[:tip])
	for &x in ends[:tip] {
		x *= .5
	}
	ends[tip] = 1
}

// The trunk's root bone (a body's hips), else the mapping's hips.
@(private = "file")
trunk_root :: proc(profile: Body_Profile, hips: int) -> int {
	if len(profile.trunk) > 0 && len(profile.trunk[0].bones) > 0 {
		return profile.trunk[0].bones[0]
	}
	return hips
}

// The trunk's bones after its root, segment after segment.
@(private = "file")
trunk_bones :: proc(profile: Body_Profile, root: int) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	for segment in profile.trunk {
		for b in segment.bones {
			if b != root && !in_chain(out[:], b) {
				append(&out, b)
			}
		}
	}
	return out[:]
}

@(private = "file")
standing_of :: proc(skeleton, standing: Skeleton) -> Skeleton {
	return standing.bones != nil ? standing : skeleton
}

@(private = "file")
safe_scale :: proc(s: [3]f32) -> [3]f32 {
	return {abs(s.x) > 1e-12 ? s.x : 1, abs(s.y) > 1e-12 ? s.y : 1, abs(s.z) > 1e-12 ? s.z : 1}
}

@(private = "file")
in_chain :: proc(chain: []int, bone: int) -> bool {
	for b in chain {
		if b == bone {
			return true
		}
	}
	return false
}

// The rotation taking the source's body axes (left, up, and the forward they
// make) onto the target's.
@(private)
frame_change :: proc(source, target: Body_Profile) -> quaternion128 {
	basis :: proc(p: Body_Profile) -> (matrix[3, 3]f32, bool) {
		up := linalg.normalize0(p.up)
		left := p.left - up * linalg.dot(p.left, up)
		if linalg.length(up) < 0.5 || linalg.length(left) < 1e-6 {
			return {}, false
		}
		left = linalg.normalize(left)
		forward := linalg.cross(up, left)
		return matrix[3, 3]f32{
			left.x, up.x, forward.x,
			left.y, up.y, forward.y,
			left.z, up.z, forward.z,
		}, true
	}
	bs, ok_s := basis(source)
	bt, ok_t := basis(target)
	if !ok_s || !ok_t {
		return 1
	}
	return linalg.normalize(linalg.quaternion_from_matrix3_f32(bt * linalg.transpose(bs)))
}

// The bone the spine ends at: the neck, else the head.
@(private = "file")
chain_end :: proc(mapping: Bone_Mapping) -> int {
	return mapping.bones[.Neck] >= 0 ? mapping.bones[.Neck] : mapping.bones[.Head]
}

// The bones strictly between the hips and the neck (or head), hips side first.
@(private)
spine_chain :: proc(skeleton: Skeleton, mapping: Bone_Mapping) -> []int {
	hips, end := mapping.bones[.Hips], chain_end(mapping)
	if hips < 0 || end < 0 {
		return nil
	}
	trunk := mapped_trunk(skeleton, mapping, hips, context.temp_allocator)
	at := -1
	for b, k in trunk {
		if b == end {
			at = k
		}
	}
	if at <= 1 {
		return nil
	}
	return trunk[1:at]
}

// Where each chain bone ends along the chain from its first joint to end's,
// as fractions of the chain's length. Every bone spans at least a little
// (a zero-length bone, as BVH's LowerBack, too), so no two end together.
@(private = "file")
chain_ends :: proc(world: []Transform, chain: []int, end: int, out: []f32) {
	total: f32 = 0
	for b, k in chain {
		switch {
		case k + 1 < len(chain):
			out[k] = linalg.length(world[chain[k + 1]].translation - world[b].translation)
		case end >= 0:
			out[k] = linalg.length(world[end].translation - world[b].translation)
		case k > 0:
			// A tip: as long as the bone before it.
			out[k] = out[k - 1]
		}
		total += out[k]
	}
	least := max(total, 1e-6) * 0.02 / f32(len(chain))
	sum: f32 = 0
	for &x in out {
		sum += max(x, least)
		x = sum
	}
	for &x in out {
		x /= sum
	}
	out[len(out) - 1] = 1
}

// Each bone's world rotation in the reference pose: its rest turned so the
// mapped limbs point as the pose has them (pose Unknown: the rest itself).
@(private = "file")
reference_rotations :: proc(skeleton: Skeleton, rest: []Transform, mapping: Bone_Mapping, profile: Body_Profile, spine: []int, pose: Rest_Pose, options: Baseline_Options) -> []quaternion128 {
	n := len(skeleton.bones)
	ref := make([]quaternion128, n)
	for r, i in rest {
		ref[i] = r.rotation
	}
	if pose == .Unknown {
		return ref
	}
	up := linalg.normalize0(profile.up)
	left := linalg.normalize0(profile.left - up * linalg.dot(profile.left, up))
	forward := linalg.cross(up, left)
	min_length := max(profile.height, 1e-6) * options.min_bone
	corrections: [Role]quaternion128
	for &c in corrections {
		c = 1
	}

	natural := options.proportion_trick ? options.natural : {}
	angle := pose == .A ? options.a_pose_angle * math.RAD_PER_DEG : 0
	arm_l := left * math.cos(angle) - up * math.sin(angle)
	arm_r := -left * math.cos(angle) - up * math.sin(angle)

	align :: proc(rest: []Transform, from, to: int, canonical: [3]f32, min_length: f32) -> quaternion128 {
		if from < 0 || to < 0 {
			return 1
		}
		d := rest[to].translation - rest[from].translation
		length := linalg.length(d)
		if length < min_length {
			return 1
		}
		return linalg.normalize(linalg.quaternion_between_two_vector3_f32(d / length, canonical))
	}
	b := mapping.bones
	next_of :: proc(b: [Role]int, roles: ..Role) -> int {
		for r in roles {
			if b[r] >= 0 {
				return b[r]
			}
		}
		return -1
	}
	// The spine chain bone by bone; then the roles.
	end := chain_end(mapping)
	spine_first := len(spine) > 0 ? spine[0] : next_of(b, .Spine_1, .Spine_2, .Spine_3, .Neck, .Head)
	// Overlapping vertebrae can step down before the chain rises, even
	// on its first link. Turning that return link upright flips the pelvis.
	upright :: proc(rest: []Transform, from, to: int, up: [3]f32, min_length: f32) -> quaternion128 {
		if from < 0 || to < 0 || linalg.dot(rest[to].translation - rest[from].translation, up) <= 0 {
			return 1
		}
		return align(rest, from, to, up, min_length)
	}
	corrections[.Hips] = upright(rest, b[.Hips], spine_first, up, min_length)
	spine_corrections := make([]quaternion128, len(spine), context.temp_allocator)
	for s, k in spine {
		next := k + 1 < len(spine) ? spine[k + 1] : end
		spine_corrections[k] = upright(rest, s, next, up, min_length)
	}
	for role in ([?]Role{.Spine_1, .Spine_2, .Spine_3}) {
		next := -1
		#partial switch role {
		case .Spine_1:
			next = next_of(b, .Spine_2, .Spine_3, .Neck, .Head)
		case .Spine_2:
			next = next_of(b, .Spine_3, .Neck, .Head)
		case:
			next = next_of(b, .Neck, .Head)
		}
		corrections[role] = align(rest, b[role], next, up, min_length)
	}
	if .Neck not_in natural {
		corrections[.Neck] = align(rest, b[.Neck], b[.Head], up, min_length)
	}
	if .Head not_in natural {
		corrections[.Head] = corrections[.Neck]
	}
	sides := [2]struct {
		clavicle, upper, fore, hand, thigh, calf, foot, toe: Role,
		side:                                                  [3]f32,
		arm:                                                   [3]f32,
		first_finger:                                          Role,
	} {
		{.Clavicle_L, .Upper_Arm_L, .Forearm_L, .Hand_L, .Thigh_L, .Calf_L, .Foot_L, .Toe_L, left, arm_l, .Thumb_1_L},
		{.Clavicle_R, .Upper_Arm_R, .Forearm_R, .Hand_R, .Thigh_R, .Calf_R, .Foot_R, .Toe_R, -left, arm_r, .Thumb_1_R},
	}
	for s in sides {
		if .Shoulders not_in natural {
			corrections[s.clavicle] = align(rest, b[s.clavicle], b[s.upper], s.side, min_length)
		}
		corrections[s.upper] = align(rest, b[s.upper], b[s.fore], s.arm, min_length)
		corrections[s.fore] = align(rest, b[s.fore], b[s.hand], s.arm, min_length)
		// The hand straight along the arm (the wrist to its middle knuckle),
		// its palm laid flat; the forearm's turn without fingers to say how.
		hand_turn := corrections[s.fore]
		if along, _ := palm_axes(rest, b, s.hand, s.first_finger, 1); along != {} {
			hand_turn = linalg.normalize(linalg.quaternion_between_two_vector3_f32(along, s.arm))
		}
		corrections[s.hand] = linalg.normalize(palm_turn(rest, b, s.hand, s.first_finger, hand_turn, forward) * hand_turn)
		finger_corrections(skeleton, rest, b, s.hand, s.first_finger, min_length, &corrections)
		corrections[s.thigh] = align(rest, b[s.thigh], b[s.calf], -up, min_length)
		corrections[s.calf] = align(rest, b[s.calf], b[s.foot], -up, min_length)
		if .Feet not_in natural && b[s.foot] >= 0 && b[s.toe] >= 0 {
			// Only the foot's heading: its pitch is the rig's own.
			d := rest[b[s.toe]].translation - rest[b[s.foot]].translation
			rise := linalg.dot(d, up)
			flat := linalg.length(d - up * rise)
			if flat > min_length {
				corrections[s.foot] = align(rest, b[s.foot], b[s.toe], linalg.normalize(forward * flat + up * rise), min_length)
			}
		}
		corrections[s.toe] = corrections[s.foot]
	}
	for role in Role {
		if bone := b[role]; bone >= 0 {
			ref[bone] = linalg.normalize(corrections[role] * rest[bone].rotation)
		}
	}
	for s, k in spine {
		ref[s] = linalg.normalize(spine_corrections[k] * rest[s].rotation)
	}
	return ref
}

// A hand's palm after a turn: its way (the wrist to the middle knuckle, else
// the first mapped) and across it (the index knuckle to the pinky's, square
// to the way); each zero when the knuckles are not mapped.
@(private = "file")
palm_axes :: proc(rest: []Transform, b: [Role]int, hand_role, first: Role, turn: quaternion128) -> (along, across: [3]f32) {
	knuckle :: proc(b: [Role]int, first: Role, fingers: []int) -> int {
		for finger in fingers {
			if k := b[Role(int(first) + 3 * finger)]; k >= 0 {
				return k
			}
		}
		return -1
	}
	middle_order := [4]int{2, 1, 3, 4}
	index_order := [2]int{1, 2}
	pinky_order := [2]int{4, 3}
	hand := b[hand_role]
	middle := knuckle(b, first, middle_order[:])
	if hand < 0 || middle < 0 {
		return
	}
	along = linalg.normalize0(model.rotate(turn, rest[middle].translation - rest[hand].translation))
	index, pinky := knuckle(b, first, index_order[:]), knuckle(b, first, pinky_order[:])
	if along == {} || index < 0 || pinky < 0 || index == pinky {
		return
	}
	across = model.rotate(turn, rest[index].translation - rest[pinky].translation)
	across = linalg.normalize0(across - along * linalg.dot(across, along))
	return
}

// The turn about a hand's way that lays its palm flat in the reference: the
// knuckles across it towards the front, as a T pose's palms face down. Rests
// that hold the palm otherwise (the s&box Human's is rolled about 16 degrees
// from Mixamo's) would keep that roll, and every finger would curl askew.
@(private = "file")
palm_turn :: proc(rest: []Transform, b: [Role]int, hand_role, first: Role, turn: quaternion128, forward: [3]f32) -> quaternion128 {
	along, across := palm_axes(rest, b, hand_role, first, turn)
	want := linalg.normalize0(forward - along * linalg.dot(forward, along))
	if across == {} || want == {} {
		return 1
	}
	angle := math.atan2(linalg.dot(linalg.cross(across, want), along), linalg.dot(across, want))
	return linalg.quaternion_angle_axis_f32(angle, along)
}

// A hand's fingers in the reference: flat and straight, the four along the
// palm's way and the thumb halfway between it and across, towards the index.
// Rests differ most here (Mixamo's fingers lie straight, the s&box Human's
// curl, fan out and hold the thumb in), so copying each finger's turn from
// its own rest would add the target's rest pose to the source's motion. Each
// segment turns from the hand's correction by the least arc; one with no
// joint after it moves with the one before.
@(private = "file")
finger_corrections :: proc(skeleton: Skeleton, rest: []Transform, b: [Role]int, hand_role, first: Role, min_length: f32, corrections: ^[Role]quaternion128) {
	turn := corrections[hand_role]
	along, across := palm_axes(rest, b, hand_role, first, turn)
	thumb := across != {} ? linalg.normalize(along + across) : [3]f32{}
	for finger in 0 ..< 5 {
		straight := finger == 0 ? thumb : along
		for segment in 0 ..< 3 {
			role := Role(int(first) + 3 * finger + segment)
			corrections[role] = segment > 0 ? corrections[Role(int(role) - 1)] : turn
			bone := b[role]
			if bone < 0 || straight == {} {
				continue
			}
			next := segment < 2 ? b[Role(int(role) + 1)] : -1
			if next < 0 {
				next = first_child(skeleton, bone)
			}
			if next < 0 {
				continue
			}
			d := model.rotate(turn, rest[next].translation - rest[bone].translation)
			if length := linalg.length(d); length >= min_length {
				corrections[role] = linalg.normalize(linalg.quaternion_between_two_vector3_f32(d / length, straight) * turn)
			}
		}
	}
}

@(private = "file")
first_child :: proc(skeleton: Skeleton, bone: int) -> int {
	for b, i in skeleton.bones {
		if b.parent == bone {
			return i
		}
	}
	return -1
}

// The hips' height above the ground (the lowest foot, toe or contact bone)
// and the point on the ground under them.
@(private)
hip_height :: proc(skeleton: Skeleton, hips: int, mapping: Bone_Mapping, profile: Body_Profile) -> (height: f32, origin: [3]f32) {	up := linalg.normalize0(profile.up)
	if hips < 0 || linalg.length(up) < 0.5 {
		return 0, {}
	}
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, world)
	ground := max(f32)
	for role in ([?]Role{.Foot_L, .Foot_R, .Toe_L, .Toe_R}) {
		if b := mapping.bones[role]; b >= 0 {
			ground = min(ground, linalg.dot(world[b].translation, up))
		}
	}
	for limb in profile.limbs {
		if limb.contact_bone >= 0 && limb.contact_bone < len(world) {
			ground = min(ground, linalg.dot(world[limb.contact_bone].translation, up))
		}
	}
	if ground == max(f32) {
		for w in world {
			ground = min(ground, linalg.dot(w.translation, up))
		}
	}
	at := world[hips].translation
	height = linalg.dot(at, up) - ground
	origin = at - up * height
	return
}

// Where a clip's feet stand: the median over its frames of the lowest foot,
// toe or contact joint (the bones hip_height takes the rest's ground from).
// In a walk one foot is down in every frame, so the median is a planted one;
// false without feet. Step 1 and the two-character world stand on it.
@(private)
clip_floor :: proc(skeleton: Skeleton, clip: Clip, mapping: Bone_Mapping, profile: Body_Profile) -> (floor: f32, ok: bool) {
	if clip.frames == 0 || clip.bone_count != len(skeleton.bones) {
		return
	}
	up := linalg.normalize0(profile.up)
	bones := make([dynamic]int, context.temp_allocator)
	for role in ([?]Role{.Foot_L, .Foot_R, .Toe_L, .Toe_R}) {
		if b := mapping.bones[role]; b >= 0 {
			append(&bones, b)
		}
	}
	for limb in profile.limbs {
		if limb.contact_bone >= 0 && limb.contact_bone < len(skeleton.bones) {
			append(&bones, limb.contact_bone)
		}
	}
	if len(bones) == 0 {
		return
	}
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	lowest := make([]f32, clip.frames, context.temp_allocator)
	for f in 0 ..< clip.frames {
		global_pose(skeleton, clip, f, world)
		lowest[f] = max(f32)
		for b in bones {
			lowest[f] = min(lowest[f], linalg.dot(world[b].translation, up))
		}
	}
	slice.sort(lowest)
	return lowest[len(lowest) / 2], true
}

// Whether two skeletons are one: the same bones, by name, under the same parents.
@(private = "file")
same_skeleton :: proc(a, b: Skeleton) -> bool {
	if len(a.bones) != len(b.bones) {
		return false
	}
	for bone, i in a.bones {
		if bone.name != b.bones[i].name || bone.parent != b.bones[i].parent {
			return false
		}
	}
	return true
}

// A twist bone's plan: the limb it twists with and how much of its twist.
@(private = "file")
twist_plan :: proc(skeleton: Skeleton, rest: []Transform, mapping: Bone_Mapping, rules: []Bone_Rule, twist: Twist_Target) -> (plan: Twist_Plan, ok: bool) {
	upper, child: Role
	#partial switch twist.role {
	case .Upper_Arm_L:
		upper, child = .Upper_Arm_L, .Forearm_L
	case .Upper_Arm_R:
		upper, child = .Upper_Arm_R, .Forearm_R
	case .Thigh_L:
		upper, child = .Thigh_L, .Calf_L
	case .Thigh_R:
		upper, child = .Thigh_R, .Calf_R
	case .Forearm_L:
		upper, child = .Forearm_L, .Hand_L
	case .Forearm_R:
		upper, child = .Forearm_R, .Hand_R
	case .Calf_L:
		upper, child = .Calf_L, .Foot_L
	case .Calf_R:
		upper, child = .Calf_R, .Foot_R
	case:
		return {}, false
	}
	limb, next := mapping.bones[upper], mapping.bones[child]
	if limb < 0 || next < 0 || (rules[limb] != .Role && rules[limb] != .Hips) {
		return {}, false
	}
	is_upper := twist.role == .Upper_Arm_L || twist.role == .Upper_Arm_R || twist.role == .Thigh_L || twist.role == .Thigh_R
	if !is_upper && rules[next] != .Role {
		return {}, false
	}
	d := rest[next].translation - rest[limb].translation
	length := linalg.length(d)
	if length < 1e-9 {
		return {}, false
	}
	r0 := rest[limb].rotation
	plan = {
		bone   = twist.bone,
		limb   = limb,
		upper  = is_upper,
		weight = clamp(linalg.dot(rest[twist.bone].translation - rest[limb].translation, d) / (length * length), 0, 1),
		axis   = linalg.normalize(model.rotate(conj(r0), d)),
		k0     = conj(r0) * rest[twist.bone].rotation,
	}
	if is_upper {
		parent := skeleton.bones[limb].parent
		if parent < 0 {
			return {}, false
		}
		plan.other = parent
		plan.l0_inv = conj(conj(rest[parent].rotation) * r0)
	} else {
		plan.other = next
		plan.l0_inv = conj(conj(r0) * rest[next].rotation)
	}
	return plan, true
}

// The target's twist bones: its preset's when it lists any, else bones named
// twist or roll under a mapped limb bone and not mapped themselves.
twist_targets :: proc(skeleton: Skeleton, mapping: Bone_Mapping, preset: Preset, allocator := context.allocator) -> []Twist_Target {
	out := make([dynamic]Twist_Target, allocator)
	mapped := make([]bool, len(skeleton.bones), context.temp_allocator)
	for b in mapping.bones {
		if b >= 0 {
			mapped[b] = true
		}
	}
	if len(preset.twist_bones) > 0 {
		for twist in preset.twist_bones {
			for bone, i in skeleton.bones {
				if !mapped[i] && preset_name_matches(preset, bone.name, twist.name) {
					append(&out, Twist_Target{i, twist.role})
					break
				}
			}
		}
		return out[:]
	}
	for bone, i in skeleton.bones {
		if mapped[i] || !named_twist(bone.name) {
			continue
		}
		role, found := nearest_role(skeleton, mapping, i)
		if found {
			append(&out, Twist_Target{i, role})
		}
	}
	return out[:]
}

// A bone named as a twist or roll bone.
named_twist :: proc(name: string) -> bool {
	for i in 0 ..< len(name) {
		rest := name[i:]
		if len(rest) >= 5 && equal_fold(rest[:5], "twist") || len(rest) >= 4 && equal_fold(rest[:4], "roll") {
			return true
		}
	}
	return false
}

// The role of a bone's nearest mapped ancestor.
nearest_role :: proc(skeleton: Skeleton, mapping: Bone_Mapping, bone: int) -> (role: Role, found: bool) {
	for p := skeleton.bones[bone].parent; p >= 0; p = skeleton.bones[p].parent {
		for r in Role {
			if mapping.bones[r] == p {
				return r, true
			}
		}
	}
	return {}, false
}
