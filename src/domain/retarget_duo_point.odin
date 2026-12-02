package domain

import "core:math"
import "core:math/linalg"
import "core:thread"

import "../formats/model"
import "ik"

// Part C of two-character retargeting: brief contacts (a clap, a high-five,
// a handshake) met at one point. After each character's passes up to foot
// pinning, each contact's two parts are given one meeting point: where they
// are now, shifted towards the character with less reach left, so the parts
// keep the gap they had on the source (surface to surface, scaled). Both
// parts get that point as an IK goal (a hand keeps the turn the baseline gave
// it, which is the source's, so palms that faced still face), blended in and
// out around the contact. Each character reaches with the arm first (PBIK
// from the chest), then leans its spine and bends its knees, and shifts its
// hips along the ground only as a last resort, its feet held where they were.
// The goals are held again after steps 3-5 have run.
//
// Positions are compared in one frame shared by both characters: each
// target's model space turned back by the shared world's turn.

Point_Options :: struct {
	// Seconds over which a goal blends in before and out after its contact.
	blend:       f32,
	// How far a head, torso or shoulder gives towards a meeting point, as a
	// fraction of the height (an arm gives what it has left of its length).
	trunk_reach: f32,
	// The longest an arm reaches, as a fraction of its length.
	max_reach:   f32,
	// A goal missed by more than this (a fraction of the height) goes on to
	// the next stage: spine and knees, then hips.
	tolerance:   f32,
	// Degrees the spine may lean, the fraction of the height the hips may
	// drop, and how far they may move along the ground.
	max_lean:    f32,
	max_crouch:  f32,
	max_shift:   f32,
	// PBIK's iterations per solve.
	iterations:  int,
	// Goals held again after steps 3-5.
	hold:        bool,
}

DEFAULT_POINT :: Point_Options {
	blend       = 0.15,
	trunk_reach = 0.03,
	max_reach   = 0.98,
	tolerance   = 0.002,
	max_lean    = 20,
	max_crouch  = 0.08,
	max_shift   = 0.1,
	iterations  = 20,
	hold        = true,
}

// How the contacts held, in the targets' units (A's): the gap each contact's
// parts are from their goal (surface to surface, against the source's,
// scaled), averaged over the frames fully held and at worst; and the frames
// where each stage past the arm was needed.
Point_Report :: struct {
	contacts:   int,
	goals:      int,
	miss_before: f32,
	miss_after: f32,
	worst_after: f32,
	leaned:     int,
	crouched:   int,
	shifted:    int,
}

// The bones the IK moves on one character.
Duo_Rig :: struct {
	hips:       int,
	spine:      [4]int,
	spine_n:    int,
	chest:      int,
	head:       int,
	upper:      [2]int,
	fore:       [2]int,
	hand:       [2]int,
	foot:       [2]int,
	arm_length: [2]f32,
}

duo_rig :: proc(skeleton: Skeleton, mapping: Bone_Mapping, profile: Body_Profile) -> (rig: Duo_Rig) {
	m := mapping.bones
	rig.hips = duo_hips(mapping, profile)
	for role in ([]Role{.Spine_1, .Spine_2, .Spine_3}) {
		if m[role] >= 0 {
			rig.spine[rig.spine_n] = m[role]
			rig.spine_n += 1
		}
	}
	rig.head = m[.Head]
	rig.upper = {m[.Upper_Arm_L], m[.Upper_Arm_R]}
	rig.fore = {m[.Forearm_L], m[.Forearm_R]}
	rig.hand = {m[.Hand_L], m[.Hand_R]}
	rig.foot = {m[.Foot_L], m[.Foot_R]}
	// The arms hang from the bone their clavicles (or upper arms) share.
	rig.chest = -1
	for c, i in ([2]int{m[.Clavicle_L], m[.Clavicle_R]}) {
		top := c >= 0 ? c : rig.upper[i]
		if top >= 0 && skeleton.bones[top].parent >= 0 {
			rig.chest = skeleton.bones[top].parent
		}
	}
	rest := make([]Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, rest)
	for i in 0 ..< 2 {
		if rig.upper[i] >= 0 && rig.fore[i] >= 0 && rig.hand[i] >= 0 {
			rig.arm_length[i] = linalg.length(rest[rig.fore[i]].translation - rest[rig.upper[i]].translation) + linalg.length(rest[rig.hand[i]].translation - rest[rig.fore[i]].translation)
		}
	}
	return
}

// What a goal moves: an arm's hand or elbow (PBIK from the chest), the head
// (the spine leans), the torso (the hips shift).
Goal_Kind :: enum u8 {
	Hand,
	Elbow,
	Head,
	Hips,
}

// One bone's goal on every frame: where it should be (absolute, in its
// target's model space), with its turn for a hand, and how much it holds.
Goal_Track :: struct {
	bone:     int,
	kind:     Goal_Kind,
	arm:      int,
	weight:   []f32,
	position: [][3]f32,
	rotation: []quaternion128,
	// Summed moves and how many contacts gave one, while being built.
	sum:      [][3]f32,
	count:    []f32,
}

// Both characters' goals.
Duo_Goals :: struct {
	tracks: [Duo_Side][dynamic]Goal_Track,
}

// A character's pose being solved: its local and model-space transforms and
// its solver's scratch.
Duo_Pose :: struct {
	skeleton:  ^Skeleton,
	local:     []Transform,
	world:     []Transform,
	saved:     []Transform,
	scratch:   ik.Pbik_Scratch,
	effectors: [dynamic]ik.Effector,
}

duo_pose_make :: proc(skeleton: ^Skeleton, allocator := context.allocator) -> (p: Duo_Pose) {
	n := len(skeleton.bones)
	p.skeleton = skeleton
	p.local = make([]Transform, n, allocator)
	p.world = make([]Transform, n, allocator)
	p.saved = make([]Transform, n, allocator)
	ik.pbik_scratch_init(&p.scratch, n, allocator)
	p.effectors = make([dynamic]ik.Effector, 0, 8, allocator)
	return
}

duo_pose_destroy :: proc(p: ^Duo_Pose) {
	ik.pbik_scratch_destroy(&p.scratch)
}

duo_pose_load :: proc(p: ^Duo_Pose, clip: Clip, frame: int) {
	frame_local(p.skeleton^, clip, frame, p.local)
	duo_pose_world(p)
}

duo_pose_world :: proc(p: ^Duo_Pose) {
	for bone, i in p.skeleton.bones {
		p.world[i] = bone.parent >= 0 ? model.transform_mul(p.world[bone.parent], p.local[i]) : p.local[i]
	}
}

// After a solve on world: the locals again.
duo_pose_from_world :: proc(p: ^Duo_Pose) {
	for bone, i in p.skeleton.bones {
		p.local[i] = bone.parent >= 0 ? model.transform_mul(model.transform_inverse(p.world[bone.parent]), p.world[i]) : p.world[i]
	}
}

// Turns bone (with everything below it) about its joint by q, in model space.
duo_turn :: proc(p: ^Duo_Pose, bone: int, q: quaternion128) {
	parent := p.skeleton.bones[bone].parent
	parent_rot: quaternion128 = parent >= 0 ? p.world[parent].rotation : 1
	p.local[bone].rotation = linalg.normalize(conj(parent_rot) * q * parent_rot * p.local[bone].rotation)
	duo_pose_world(p)
}

// Moves bone (with everything below it) by delta, in model space.
duo_move :: proc(p: ^Duo_Pose, bone: int, delta: [3]f32) {
	parent := p.skeleton.bones[bone].parent
	want := p.world[bone].translation + delta
	p.local[bone].translation = parent >= 0 ? model.transform_point(model.transform_inverse(p.world[parent]), want) : want
	duo_pose_world(p)
}

@(private = "file")
pbik_settings :: proc(root, iterations: int) -> ik.Pbik_Settings {
	settings := ik.PBIK_SETTINGS_DEFAULT
	settings.root = root
	settings.root_behavior = .Pin_To_Input
	settings.iterations = iterations
	return settings
}

// Holds both feet where saved has them, the legs re-solved from the hips.
duo_hold_feet :: proc(p: ^Duo_Pose, rig: Duo_Rig, iterations: int) {
	if rig.hips < 0 || rig.foot[0] < 0 || rig.foot[1] < 0 {
		return
	}
	clear(&p.effectors)
	for f in rig.foot {
		append(&p.effectors, ik.effector(f, p.saved[f].translation, p.saved[f].rotation))
	}
	if ik.pbik_solve(p.skeleton, p.world, p.effectors[:], pbik_settings(rig.hips, iterations), &p.scratch) {
		duo_pose_from_world(p)
		duo_pose_world(p)
	}
}

// The arms' goals at a frame, solved from the chest; the largest miss left
// and the summed miss vector of the goals that missed.
@(private = "file")
reach_arms :: proc(p: ^Duo_Pose, rig: Duo_Rig, tracks: []Goal_Track, f: int, iterations: int) -> (worst: f32, miss: [3]f32) {
	if rig.chest < 0 {
		return
	}
	clear(&p.effectors)
	for &t in tracks {
		w := t.weight[f]
		if w <= 0 || (t.kind != .Hand && t.kind != .Elbow) {
			continue
		}
		e := ik.effector(t.bone, t.position[f], t.rotation[f])
		if t.kind == .Elbow {
			e.rotation_alpha = 0
		}
		append(&p.effectors, e)
	}
	if len(p.effectors) == 0 {
		return
	}
	if ik.pbik_solve(p.skeleton, p.world, p.effectors[:], pbik_settings(rig.chest, iterations), &p.scratch) {
		duo_pose_from_world(p)
		duo_pose_world(p)
	}
	for &t in tracks {
		if t.weight[f] <= 0 || (t.kind != .Hand && t.kind != .Elbow) {
			continue
		}
		d := t.position[f] - p.world[t.bone].translation
		worst = max(worst, linalg.length(d))
		miss += d
	}
	return
}

// Leans the spine so point moves towards point + miss, by at most max_lean
// degrees, spread over the spine's bones.
@(private = "file")
lean :: proc(p: ^Duo_Pose, rig: Duo_Rig, point, miss: [3]f32, max_lean: f32) -> bool {
	if rig.spine_n == 0 {
		return false
	}
	pivot := p.world[rig.spine[0]].translation
	arm := point - pivot
	reach := linalg.length(arm)
	if reach < 1e-6 {
		return false
	}
	axis := linalg.cross(arm, miss)
	if linalg.length(axis) < 1e-9 {
		return false
	}
	axis = linalg.normalize(axis)
	sideways := miss - arm * (linalg.dot(miss, arm) / (reach * reach))
	angle := min(math.atan2(linalg.length(sideways), reach), max_lean * math.RAD_PER_DEG)
	q := linalg.quaternion_angle_axis_f32(angle / f32(rig.spine_n), axis)
	for i in 0 ..< rig.spine_n {
		duo_turn(p, rig.spine[i], q)
	}
	return true
}

// Applies one frame's goals to a character: arms first, then the spine and
// knees, then the hips along the ground; the feet held where they were.
// False, the pose untouched, when every goal is already met.
duo_reach :: proc(p: ^Duo_Pose, rig: Duo_Rig, tracks: []Goal_Track, f: int, height: f32, up: [3]f32, options: Point_Options, report: ^Point_Report) -> (moved: bool) {
	// Nothing to do when every goal is already met (a character onto itself).
	idle := true
	for &t in tracks {
		if t.weight[f] <= 0 {
			continue
		}
		r := p.world[t.bone].rotation
		g := t.rotation[f]
		same_turn := t.kind != .Hand || abs(g.w * r.w + g.x * r.x + g.y * r.y + g.z * r.z) > 1 - 1e-6
		idle &&= same_turn && linalg.length(t.position[f] - p.world[t.bone].translation) <= 1e-5 * height
	}
	if idle {
		return false
	}
	moved = true
	copy(p.saved, p.world)
	tolerance := options.tolerance * height
	worst, miss := reach_arms(p, rig, tracks, f, options.iterations)

	// The head's and the hips' goals, and what the arms still miss.
	head_miss, hips_miss: [3]f32
	has_head, has_hips := false, false
	for &t in tracks {
		w := t.weight[f]
		if w <= 0 {
			continue
		}
		#partial switch t.kind {
		case .Head:
			head_miss, has_head = t.position[f] - p.world[t.bone].translation, true
		case .Hips:
			hips_miss, has_hips = t.position[f] - p.world[t.bone].translation, true
		}
	}
	lean_miss := miss
	if has_head {
		lean_miss += head_miss
		worst = max(worst, linalg.length(head_miss))
	}
	if worst > tolerance {
		// Spine and knees: lean towards what is missed, and drop the hips for
		// a goal below reach.
		point := rig.head >= 0 ? p.world[rig.head].translation : p.world[rig.chest].translation
		if !has_head && rig.chest >= 0 {
			point = p.world[rig.chest].translation
		}
		leaned := lean(p, rig, point, lean_miss, options.max_lean)
		down := -linalg.dot(lean_miss, up)
		crouched := false
		if down > tolerance && rig.hips >= 0 {
			duo_move(p, rig.hips, -up * min(down, options.max_crouch * height))
			crouched = true
		}
		if leaned || crouched {
			duo_hold_feet(p, rig, options.iterations)
			worst, miss = reach_arms(p, rig, tracks, f, options.iterations)
			report.leaned += leaned ? 1 : 0
			report.crouched += crouched ? 1 : 0
		}
	}
	if (worst > tolerance || has_hips) && rig.hips >= 0 {
		// The last resort: the hips along the ground.
		shift := miss + hips_miss
		shift -= up * linalg.dot(shift, up)
		if length := linalg.length(shift); length > tolerance {
			if length > options.max_shift * height {
				shift *= options.max_shift * height / length
			}
			duo_move(p, rig.hips, shift)
			duo_hold_feet(p, rig, options.iterations)
			_, _ = reach_arms(p, rig, tracks, f, options.iterations)
			report.shifted += 1
		}
	}
	return
}

// How much a goal holds at frame f of a contact first..last blending over
// blend frames: 1 inside, easing to 0 outside.
duo_goal_weight :: proc(f, first, last, blend: int) -> f32 {
	switch {
	case f >= first && f <= last:
		return 1
	case blend <= 0:
		return 0
	case f < first:
		x := 1 - f32(first - f) / f32(blend + 1)
		return x <= 0 ? 0 : x * x * (3 - 2 * x)
	case:
		x := 1 - f32(f - last) / f32(blend + 1)
		return x <= 0 ? 0 : x * x * (3 - 2 * x)
	}
}

// The bone that carries a part's goal, and how it moves.
@(private)
part_goal :: proc(rig: Duo_Rig, part: Duo_Part) -> (bone: int, kind: Goal_Kind, arm: int) {
	switch part {
	case .Hand_L, .Forearm_L:
		return rig.hand[0], .Hand, 0
	case .Hand_R, .Forearm_R:
		return rig.hand[1], .Hand, 1
	case .Shoulder_L:
		return rig.fore[0], .Elbow, 0
	case .Shoulder_R:
		return rig.fore[1], .Elbow, 1
	case .Head:
		return rig.head, .Head, -1
	case .Torso:
		return rig.hips, .Hips, -1
	}
	return -1, .Hips, -1
}

@(private)
track_of :: proc(tracks: ^[dynamic]Goal_Track, bone: int, kind: Goal_Kind, arm, frames: int, allocator := context.allocator) -> ^Goal_Track {
	for &t in tracks {
		if t.bone == bone {
			return &t
		}
	}
	append(tracks, Goal_Track {
		bone = bone,
		kind = kind,
		arm = arm,
		weight = make([]f32, frames, allocator),
		position = make([][3]f32, frames, allocator),
		rotation = make([]quaternion128, frames, allocator),
		sum = make([][3]f32, frames, allocator),
		count = make([]f32, frames, allocator),
	})
	return &tracks[len(tracks) - 1]
}

// Everything both characters share while their contacts are solved: their
// parts on source and target, the shared world, and per-side scratch.
Duo_Scene :: struct {
	job:     ^Duo_Job,
	clips:   ^[Duo_Side]Clip,
	world:   Duo_World,
	frames:  int,
	fps:     f32,
	source:  [Duo_Side]Duo_Body,
	target:  [Duo_Side]Duo_Body,
	rigs:    [Duo_Side]Duo_Rig,
	// Target model space into the shared frame, and back.
	turn:    [Duo_Side]quaternion128,
	unturn:  [Duo_Side]quaternion128,
	// The source parts' capsules on every frame.
	source_capsules: [Duo_Side][][Duo_Part]Capsule,
}

duo_scene :: proc(job: ^Duo_Job, clips: ^[Duo_Side]Clip, world: Duo_World, sizes: Part_Sizes, allocator := context.allocator) -> (scene: Duo_Scene) {
	scene.job, scene.clips, scene.world = job, clips, world
	scene.frames = min(clips[.A].frames, clips[.B].frames)
	scene.fps = clips[.A].fps > 0 ? clips[.A].fps : 30
	for side in Duo_Side {
		j := &job.slots[side].job
		scene.source[side] = duo_body(j.source, j.source_mapping, j.source_profile, sizes)
		scene.target[side] = duo_body(j.target, j.target_mapping, j.target_profile, sizes)
		scene.rigs[side] = duo_rig(j.target, j.target_mapping, j.target_profile)
		scene.turn[side] = world.turn[side]
		scene.unturn[side] = conj(world.turn[side])
	}
	scene.source_capsules = duo_source_capsules(job, scene.source, scene.frames, allocator)
	return
}

// A target's capsules at a frame, in the shared frame.
duo_target_capsules :: proc(scene: ^Duo_Scene, side: Duo_Side, world: []Transform, out: ^[Duo_Part]Capsule) {
	duo_capsules(scene.target[side], world, out)
	q := scene.unturn[side]
	for &c in out {
		c.a = model.rotate(q, c.a)
		c.b = model.rotate(q, c.b)
	}
}

// Where a contact's two target parts should be relative to each other at a
// frame: the source's offset between them, its gap kept surface to surface
// and scaled, in the shared frame; and the points along each part.
duo_contact_goal :: proc(scene: ^Duo_Scene, c: Duo_Contact, f: int, sizes: Part_Sizes) -> (offset: [3]f32, s, t: f32) {
	x, y := scene.source_capsules[.A][f][c.a], scene.source_capsules[.B][f][c.b]
	gap: f32
	gap, s, t = capsule_gap(x, y)
	p := linalg.lerp(x.a, x.b, s)
	q := linalg.lerp(y.a, y.b, t)
	n := linalg.normalize0(q - p)
	if n == {} {
		n = linalg.normalize0((y.a + y.b) / 2 - (x.a + x.b) / 2)
	}
	radii := sizes.radius[c.a] * scene.target[.A].height + sizes.radius[c.b] * scene.target[.B].height
	return n * (gap * scene.world.scale + radii), s, t
}

// The miss of a contact at a frame: how far the parts are from where they
// should be relative to each other, in the shared frame (target units).
duo_contact_miss :: proc(scene: ^Duo_Scene, c: Duo_Contact, f: int, worlds: [Duo_Side][]Transform, sizes: Part_Sizes) -> (miss: [3]f32, p, q: [3]f32) {
	offset, s, t := duo_contact_goal(scene, c, f, sizes)
	caps: [Duo_Side][Duo_Part]Capsule
	for side in Duo_Side {
		duo_target_capsules(scene, side, worlds[side], &caps[side])
	}
	p = linalg.lerp(caps[.A][c.a].a, caps[.A][c.a].b, s)
	q = linalg.lerp(caps[.B][c.b].a, caps[.B][c.b].b, t)
	return (q - p) - offset, p, q
}

// The reach a part would have left after taking a meeting point's whole move
// (point is where that puts it); each part takes its share of the two, so the
// one with less left moves less, and one that cannot reach moves none.
@(private = "file")
reach_left :: proc(scene: ^Duo_Scene, side: Duo_Side, part: Duo_Part, point: [3]f32, world: []Transform, options: Point_Options) -> f32 {
	rig := scene.rigs[side]
	h := scene.target[side].height
	arm := -1
	#partial switch part {
	case .Hand_L, .Forearm_L:
		arm = 0
	case .Hand_R, .Forearm_R:
		arm = 1
	}
	if arm < 0 || rig.upper[arm] < 0 || rig.arm_length[arm] <= 0 {
		return options.trunk_reach * h
	}
	shoulder := model.rotate(scene.unturn[side], world[rig.upper[arm]].translation)
	return max(rig.arm_length[arm] * options.max_reach - linalg.length(point - shoulder), 0) + 1e-4 * h
}

// Whether contact k sets its bones' goals at frame f: of the contacts moving
// the same two bones then (a hand on a hand and on its forearm), the one whose
// parts are closest on the source.
duo_contact_leads :: proc(scene: ^Duo_Scene, contacts: []Duo_Contact, k, f, blend: int) -> bool {
	c := contacts[k]
	ba, _, _ := part_goal(scene.rigs[.A], c.a)
	bb, _, _ := part_goal(scene.rigs[.B], c.b)
	gap :: proc(scene: ^Duo_Scene, c: Duo_Contact, f: int) -> f32 {
		g, _, _ := capsule_gap(scene.source_capsules[.A][f][c.a], scene.source_capsules[.B][f][c.b])
		return g
	}
	mine := gap(scene, c, f)
	for o, j in contacts {
		if j == k || f < o.first - blend || f > o.last + blend {
			continue
		}
		oa, _, _ := part_goal(scene.rigs[.A], o.a)
		ob, _, _ := part_goal(scene.rigs[.B], o.b)
		if oa != ba || ob != bb {
			continue
		}
		if other := gap(scene, o, f); other < mine || other == mine && j < k {
			return false
		}
	}
	return true
}

// Builds both characters' goals from the contacts on the clips as they are.
duo_point_goals :: proc(scene: ^Duo_Scene, contacts: []Duo_Contact, options: Point_Options, sizes: Part_Sizes, allocator := context.allocator) -> (goals: Duo_Goals) {
	frames := scene.frames
	blend := int(math.round(options.blend * scene.fps))
	worlds: [Duo_Side][]Transform
	for side in Duo_Side {
		goals.tracks[side] = make([dynamic]Goal_Track, allocator)
		worlds[side] = make([]Transform, len(scene.job.slots[side].job.target.bones), context.temp_allocator)
	}
	for c, k in contacts {
		bone_a, kind_a, arm_a := part_goal(scene.rigs[.A], c.a)
		bone_b, kind_b, arm_b := part_goal(scene.rigs[.B], c.b)
		if bone_a < 0 || bone_b < 0 {
			continue
		}
		ta := track_of(&goals.tracks[.A], bone_a, kind_a, arm_a, frames, allocator)
		tb := track_of(&goals.tracks[.B], bone_b, kind_b, arm_b, frames, allocator)
		for f in max(c.first - blend, 0) ..= min(c.last + blend, frames - 1) {
			w := duo_goal_weight(f, c.first, c.last, blend)
			if w <= 0 || !duo_contact_leads(scene, contacts, k, f, blend) {
				continue
			}
			for side in Duo_Side {
				global_pose(scene.job.slots[side].job.target, scene.clips[side], f, worlds[side])
			}
			miss, p, q := duo_contact_miss(scene, c, f, worlds, sizes)
			ra := reach_left(scene, .A, c.a, p + miss, worlds[.A], options)
			rb := reach_left(scene, .B, c.b, q - miss, worlds[.B], options)
			share_a := ra / (ra + rb)
			// A's part moves along the miss, B's against it.
			ta.sum[f] += model.rotate(scene.turn[.A], miss * share_a)
			tb.sum[f] -= model.rotate(scene.turn[.B], miss * (1 - share_a))
			ta.count[f] += 1
			tb.count[f] += 1
			ta.weight[f] = max(ta.weight[f], w)
			tb.weight[f] = max(tb.weight[f], w)
		}
	}
	// Each goal: where its bone is, moved by the mean of its contacts' moves
	// times its weight, its turn kept.
	for side in Duo_Side {
		target := scene.job.slots[side].job.target
		for &t in goals.tracks[side] {
			for f in 0 ..< frames {
				if t.weight[f] <= 0 {
					continue
				}
				global_pose(target, scene.clips[side], f, worlds[side])
				w := worlds[side][t.bone]
				t.position[f] = w.translation + t.sum[f] / t.count[f] * t.weight[f]
				t.rotation[f] = w.rotation
			}
		}
	}
	return
}

// Solves every frame's goals on both characters (one thread each).
duo_apply_goals :: proc(scene: ^Duo_Scene, goals: ^Duo_Goals, options: Point_Options, report: ^Point_Report) {
	Work :: struct {
		scene:   ^Duo_Scene,
		goals:   ^Duo_Goals,
		options: Point_Options,
		side:    Duo_Side,
		report:  Point_Report,
	}
	run :: proc(w: ^Work) {
		scene := w.scene
		tracks := w.goals.tracks[w.side][:]
		if len(tracks) == 0 {
			return
		}
		slot := &scene.job.slots[w.side]
		pose := duo_pose_make(&slot.job.target, context.temp_allocator)
		defer duo_pose_destroy(&pose)
		clip := &scene.clips[w.side]
		body := scene.target[w.side]
		for f in 0 ..< scene.frames {
			active := false
			for &t in tracks {
				active ||= t.weight[f] > 0
			}
			if !active {
				continue
			}
			duo_pose_load(&pose, clip^, f)
			if duo_reach(&pose, scene.rigs[w.side], tracks, f, body.height, body.up, w.options, &w.report) {
				local_pose(slot.job.target, pose.world, clip, f)
				w.report.goals += 1
			}
		}
	}
	work := [Duo_Side]Work{.A = {scene, goals, options, .A, {}}, .B = {scene, goals, options, .B, {}}}
	t := thread.create_and_start_with_poly_data(&work[.A], run)
	run(&work[.B])
	thread.join(t)
	thread.destroy(t)
	for side in Duo_Side {
		report.goals += work[side].report.goals
		report.leaned += work[side].report.leaned
		report.crouched += work[side].report.crouched
		report.shifted += work[side].report.shifted
	}
}

// How far the contacts' parts are from where they should be, over the frames
// each is fully held: the mean and the largest, in the shared frame.
duo_contact_misses :: proc(scene: ^Duo_Scene, contacts: []Duo_Contact, sizes: Part_Sizes) -> (mean, worst: f32) {
	worlds: [Duo_Side][]Transform
	for side in Duo_Side {
		worlds[side] = make([]Transform, len(scene.job.slots[side].job.target.bones), context.temp_allocator)
	}
	count := 0
	for c, k in contacts {
		for f in c.first ..= min(c.last, scene.frames - 1) {
			if !duo_contact_leads(scene, contacts, k, f, 0) {
				continue
			}
			for side in Duo_Side {
				global_pose(scene.job.slots[side].job.target, scene.clips[side], f, worlds[side])
			}
			miss, _, _ := duo_contact_miss(scene, c, f, worlds, sizes)
			d := linalg.length(miss)
			mean += d
			worst = max(worst, d)
			count += 1
		}
	}
	if count > 0 {
		mean /= f32(count)
	}
	return
}
