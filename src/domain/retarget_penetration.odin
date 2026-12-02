package domain

import "core:math"
import "core:math/linalg"
import "core:sync"
import "core:thread"

import "../formats/model"

// Step 5, the penetration post-pass (after Zhu 2026): every frame the check
// finds penetrating is solved until clean. Each iteration finds the skinned
// samples inside another part (or under the ground), groups them by the two
// segments that meet, and pushes the pair apart along the line between their
// bone axes (a capsule push), by the depth past the check's tolerance and a
// clearance. A push turns the joints between the two segments (Jacobian
// transpose; elbows and knees about their bend): first only the limbs, then
// the clavicles and the spine leaning away too, then the hips, with more turn
// allowed at the last stage. Legs keep their feet where they were (or where a
// push on a foot moves them) by a two-bone solve whose knee follows the push.
// Frames are independent, so they are solved on several threads. The
// corrections are then smoothed over time, the frames smoothing touched are
// checked again, and any it left penetrating are solved again, for a bounded
// number of rounds.

Penetration_Options :: struct {
	// Samples are pushed until no deeper than the check's tolerance less this
	// (a fraction of the height), so the check passes with room to spare.
	clearance:   f32,
	// Iterations of each stage (limbs; clavicles and spine; hips) on a frame.
	iterations:  int,
	// Degrees a bone turns at most in one iteration.
	step:        f32,
	// The most a bone may turn from its input, in degrees: limb bones (half
	// of it before the last stage), clavicles, and each trunk bone.
	limb_turn:   f32,
	girdle_turn: f32,
	trunk_turn:  f32,
	ground:      bool,
	// Frames of the Gaussian smoothing of the corrections (0 for none), and
	// the rounds of smoothing, checking and solving again.
	smooth:      int,
	rounds:      int,
	// Halvings of a clean frame's correction towards the least that keeps
	// it clean.
	shrink:      int,
	// Threads solving frames besides the caller's.
	threads:     int,
}

DEFAULT_PENETRATION :: Penetration_Options {
	clearance   = 0.002,
	iterations  = 16,
	step        = 10,
	limb_turn   = 120,
	girdle_turn = 30,
	trunk_turn  = 20,
	ground      = true,
	smooth      = 4,
	rounds      = 3,
	shrink      = 5,
	threads     = 7,
}

Penetration_Pass_Report :: struct {
	// Frames penetrating before the pass, and after it.
	before:   int,
	after:    int,
	// Frames the pass changed.
	solved:   int,
	// The largest turn it gave a bone, in degrees.
	max_turn: f32,
	// Frames solved again after smoothing left them penetrating.
	resolved: int,
}

// What a bone is to the solver.
@(private = "file")
Joint_Kind :: enum u8 {
	None,
	// The trunk's first bone (the hips).
	Root,
	Trunk,
	// A limb's link before where it leaves the body (a clavicle).
	Girdle,
	Limb,
	// An elbow or knee: turns about its bend only.
	Hinge,
	// An arm's links past the elbow (the wrist).
	End,
	// A leg's links from the ankle on: placed by the leg solve, not turned.
	Foot,
}

@(private = "file")
Leg :: struct {
	part:             int,
	hip, knee, ankle: int,
}

// The joints of a body as the solver sees them: each chain bone's kind, its
// nearest chain-bone ancestor and depth among them, and the legs.
@(private = "file")
Kinematics :: struct {
	kind:  []Joint_Kind,
	up:    []i32,
	depth: []i32,
	legs:  []Leg,
}

@(private = "file")
kinematics_make :: proc(body: Contact_Body, allocator := context.allocator) -> (k: Kinematics) {
	n := len(body.skeleton.bones)
	k.kind = make([]Joint_Kind, n, allocator)
	k.up = make([]i32, n, allocator)
	k.depth = make([]i32, n, allocator)
	legs := make([dynamic]Leg, 0, len(body.parts), allocator)
	for chain, p in body.parts {
		for b, link in chain.bones {
			switch {
			case p == 0:
				k.kind[b] = b == body.root ? .Root : .Trunk
			case link < chain.attach_link:
				k.kind[b] = .Girdle
			case chain.role == .Leg && link >= chain.attach_link + 2:
				k.kind[b] = .Foot
			case link == chain.attach_link + 1:
				k.kind[b] = .Hinge
			case link > chain.attach_link + 1:
				k.kind[b] = .End
			case:
				k.kind[b] = .Limb
			}
		}
		if p > 0 && chain.role == .Leg && len(chain.bones) >= chain.attach_link + 3 {
			a := chain.attach_link
			append(&legs, Leg{p, chain.bones[a], chain.bones[a + 1], chain.bones[a + 2]})
		}
	}
	for bone, i in body.skeleton.bones {
		k.up[i] = -1
		for q := bone.parent; q >= 0; q = body.skeleton.bones[q].parent {
			if k.kind[q] != .None {
				k.up[i] = i32(q)
				break
			}
		}
		// Parents come first, so the ancestor's depth is known.
		k.depth[i] = k.up[i] >= 0 ? k.depth[k.up[i]] + 1 : 0
	}
	k.legs = legs[:]
	return
}

// The nearest common chain-bone ancestor of two chain bones (-1 for none).
@(private = "file")
common_joint :: proc(k: ^Kinematics, a, b: int) -> int {
	a, b := a, b
	for a != b && a >= 0 && b >= 0 {
		if k.depth[a] >= k.depth[b] {
			a = int(k.up[a])
		} else {
			b = int(k.up[b])
		}
	}
	return a == b ? a : -1
}

// How much of a push a part takes when two meet: arms most, legs (they carry
// the feet) less, the trunk least.
@(private = "file")
part_yield :: proc(body: ^Contact_Body, part: int) -> f32 {
	if part <= 0 {
		return 0.2
	}
	return body.parts[part].role == .Leg ? 0.4 : 1
}

// How much a joint of a kind turns for a push at a stage (0 limbs, 1 and the
// clavicles and spine, 2 and the hips), relative to the others on the path.
@(private = "file")
joint_weight :: proc(kind: Joint_Kind, stage: int) -> f32 {
	switch kind {
	case .Limb, .Hinge:
		return 1
	case .End:
		return 0.35
	case .Girdle:
		return stage >= 1 ? 0.5 : 0
	case .Trunk:
		return stage >= 1 ? 0.3 : 0
	case .Root:
		return stage >= 2 ? 0.3 : 0
	case .None, .Foot:
	}
	return 0
}

// The most a joint of a kind may turn from its input at a stage, in radians.
@(private = "file")
joint_cap :: proc(kind: Joint_Kind, stage: int, options: Penetration_Options) -> f32 {
	degrees: f32
	switch kind {
	case .Limb, .Hinge, .End:
		degrees = stage >= 2 ? options.limb_turn : options.limb_turn * 0.5
	case .Girdle:
		degrees = options.girdle_turn
	case .Trunk, .Root:
		degrees = options.trunk_turn
	case .None, .Foot:
	}
	return degrees * math.RAD_PER_DEG
}

// Two segments of the body pressed together (or one into the ground, b -1),
// with the deepest sample there and how far past the goal it is.
@(private = "file")
Push_Group :: struct {
	a, b:           int,
	part_a, part_b: int,
	excess:         f32,
	point:          [3]f32,
	out:            [3]f32,
}

@(private = "file")
Fixer :: struct {
	body:    ^Contact_Body,
	kin:     ^Kinematics,
	options: Penetration_Options,
	check:   Check_Options,
	clip:    ^Clip,
	// The pass's input, frame-major local poses.
	input:   []Transform,
	// The frames to work on, taken in turn by the workers.
	frames:  []int,
	next:    int,
	// Solve them, or only check them, and the runs of them a worker takes.
	solve:   bool,
	runs:    [][2]int,
	// Per frame: whether it is clean after the work, and each leg's foot
	// offset in the pose kept.
	clean:   []bool,
	offsets: [][3]f32,
}

@(private = "file")
Fix_Scratch :: struct {
	pose:        Body_Pose,
	hits:        [dynamic]Body_Hit,
	groups:      [dynamic]Push_Group,
	local:       []Transform,
	world:       []Transform,
	best:        []Transform,
	// The pose and foot offsets the solve started from.
	start:        []Transform,
	start_offset: [][3]f32,
	// The frame's input, local and model space.
	input:       []Transform,
	input_world: []Transform,
	// Each bone's turn this iteration (model space, radians), each leg's foot
	// offset so far.
	omega:       [][3]f32,
	offset:      [][3]f32,
	best_offset: [][3]f32,
	// Each bone's largest single turn this iteration: pushes that agree are
	// not added past it, so many samples of one meeting do not overshoot.
	peak:        []f32,
}

@(private = "file")
fix_scratch_make :: proc(body: ^Contact_Body, allocator := context.allocator) -> (sc: Fix_Scratch) {
	context.allocator = allocator
	n := len(body.skeleton.bones)
	sc.pose = body_pose_make(body^)
	sc.hits = make([dynamic]Body_Hit, 0, 512)
	sc.groups = make([dynamic]Push_Group, 0, 64)
	sc.local = make([]Transform, n)
	sc.world = make([]Transform, n)
	sc.best = make([]Transform, n)
	sc.start = make([]Transform, n)
	sc.start_offset = make([][3]f32, len(body.parts))
	sc.input_world = make([]Transform, n)
	sc.omega = make([][3]f32, n)
	sc.peak = make([]f32, n)
	sc.offset = make([][3]f32, len(body.parts))
	sc.best_offset = make([][3]f32, len(body.parts))
	return
}

// Step 5 on clip (local poses on setup's target), checked with check.
retarget_penetration :: proc(setup: ^Contact_Setup, clip: ^Clip, options: Penetration_Options, check: Check_Options) -> (report: Penetration_Pass_Report) {
	body := &setup.target
	n := len(body.skeleton.bones)
	if n == 0 || clip.frames == 0 || len(body.sample_rest) == 0 || clip.bone_count != n {
		return
	}
	kin := kinematics_make(body^, context.temp_allocator)
	input := make([]Transform, clip.frames * n, context.temp_allocator)
	for f in 0 ..< clip.frames {
		frame_local(body.skeleton, clip^, f, input[f * n:][:n])
	}
	fx := Fixer {
		body    = body,
		kin     = &kin,
		options = options,
		check   = check,
		clip    = clip,
		input   = input,
		clean   = make([]bool, clip.frames, context.temp_allocator),
		offsets = make([][3]f32, clip.frames * len(body.parts), context.temp_allocator),
	}
	all := make([]int, clip.frames, context.temp_allocator)
	for &f, i in all {
		f = i
	}
	work := make([dynamic]int, 0, clip.frames, context.temp_allocator)
	changed := make([]bool, clip.frames, context.temp_allocator)

	// Which frames penetrate, then solve them.
	fix_run(&fx, all, false)
	for f in 0 ..< clip.frames {
		if !fx.clean[f] {
			append(&work, f)
		}
	}
	report.before = len(work)
	if len(work) > 0 {
		fix_run(&fx, work[:], true)
		for f in work {
			changed[f] = true
		}
	}

	// Smooth the corrections, check the frames smoothing touched, and solve
	// again the ones it left penetrating; the last round's solves stay as
	// they are.
	solved := make([]Transform, clip.frames * n, context.temp_allocator)
	touched := make([]bool, clip.frames, context.temp_allocator)
	radius := options.smooth
	smoother: Fix_Scratch
	solved_offsets := make([][3]f32, len(fx.offsets), context.temp_allocator)
	for _ in 0 ..< options.rounds {
		if radius <= 0 || len(work) == 0 {
			break
		}
		for f in 0 ..< clip.frames {
			frame_local(body.skeleton, clip^, f, solved[f * n:][:n])
		}
		copy(solved_offsets, fx.offsets)
		clear(&work)
		if smoother.local == nil {
			smoother = fix_scratch_make(body, context.temp_allocator)
		}
		for f in 0 ..< clip.frames {
			touched[f] = false
			for g in max(f - radius, 0) ..= min(f + radius, clip.frames - 1) {
				touched[f] ||= changed[g]
			}
			if touched[f] {
				smooth_frame(&fx, &smoother, f, radius, solved, solved_offsets, changed)
				append(&work, f)
			}
		}
		fix_run(&fx, work[:], false)
		clear(&work)
		for f in 0 ..< clip.frames {
			if touched[f] && !fx.clean[f] {
				append(&work, f)
			}
		}
		if len(work) == 0 {
			break
		}
		report.resolved += len(work)
		fix_run(&fx, work[:], true)
		for f in work {
			changed[f] = true
		}
	}

	// A frame still penetrating starts again from a clean neighbour's
	// corrections, which are near what it needs; it keeps its own pose when
	// none does better.
	fix_run(&fx, all, false)
	retry: Fix_Scratch
	for f in 0 ..< clip.frames {
		if fx.clean[f] {
			continue
		}
		if retry.local == nil {
			retry = fix_scratch_make(body, context.temp_allocator)
		}
		frame_local(body.skeleton, clip^, f, solved[f * n:][:n])
		for offset in ([4]int{-1, 1, -2, 2}) {
			g := f + offset
			if g < 0 || g >= clip.frames || !fx.clean[g] {
				continue
			}
			for i in 0 ..< n {
				d := clip.rotations[g * n + i] * conj(input[g * n + i].rotation)
				clip.rotations[f * n + i] = linalg.normalize(d * input[f * n + i].rotation)
			}
			if fx.clean[f] = fix_frame(&fx, &retry, f); fx.clean[f] {
				report.resolved += 1
				break
			}
		}
		if !fx.clean[f] {
			write_local(clip, f, solved[f * n:][:n])
		}
	}

	// What the pass did.
	fix_run(&fx, all, false)
	for f in 0 ..< clip.frames {
		if !fx.clean[f] {
			report.after += 1
		}
		moved := false
		base := f * n
		for i in 0 ..< n {
			q := clip.rotations[base + i] * conj(input[base + i].rotation)
			angle := 2 * math.acos(clamp(abs(q.w), 0, 1)) * math.DEG_PER_RAD
			if angle > 1e-3 {
				moved = true
			}
			report.max_turn = max(report.max_turn, angle)
		}
		if moved {
			report.solved += 1
		}
	}
	return
}

// Runs the fixer over frames on options.threads threads and the caller's.
@(private = "file")
fix_run :: proc(fx: ^Fixer, frames: []int, solve: bool) {
	if len(frames) == 0 {
		return
	}
	fx.frames = frames
	fx.next = 0
	fx.solve = solve
	// Solves go by runs of neighbouring frames (cut to RUN frames so the
	// threads share long ones), each frame starting from the one before.
	runs := make([dynamic][2]int, 0, len(frames), context.temp_allocator)
	for i := 0; i < len(frames); {
		j := i + 1
		for j < len(frames) && frames[j] == frames[j - 1] + 1 && (!solve || j - i < RUN) {
			j += 1
		}
		if !solve {
			j = i + 1
		}
		append(&runs, [2]int{i, j})
		i = j
	}
	fx.runs = runs[:]
	// A check is cheap: threads pay off for it only on long clips.
	threads := max(fx.options.threads, 0)
	workers := solve ? min(threads, len(runs) - 1) : min(threads, len(frames) / 64)
	pool := make([]^thread.Thread, workers, context.temp_allocator)
	for &t in pool {
		t = thread.create_and_start_with_poly_data(fx, fix_worker)
	}
	fix_worker(fx)
	for t in pool {
		thread.join(t)
		thread.destroy(t)
	}
}

// Frames a worker solves in a row, each from its neighbour's result.
@(private = "file")
RUN :: 16

@(private = "file")
fix_worker :: proc(fx: ^Fixer) {
	// Scratch from this thread's own temp allocator.
	sc := fix_scratch_make(fx.body, context.temp_allocator)
	n := len(fx.body.skeleton.bones)
	for {
		r := sync.atomic_add(&fx.next, 1)
		if r >= len(fx.runs) {
			break
		}
		for i in fx.runs[r][0] ..< fx.runs[r][1] {
			f := fx.frames[i]
			if !fx.solve {
				body_pose_frame(fx.body^, fx.clip^, f, &sc.pose)
				body_penetrations(fx.body^, &sc.pose, fx.check, &sc.hits)
				fx.clean[f] = len(sc.hits) == 0
				continue
			}
			warm := i > fx.runs[r][0] && fx.clean[f - 1]
			if warm {
				for b in 0 ..< n {
					d := fx.clip.rotations[(f - 1) * n + b] * conj(fx.input[(f - 1) * n + b].rotation)
					fx.clip.rotations[f * n + b] = linalg.normalize(d * fx.input[f * n + b].rotation)
				}
			}
			fx.clean[f] = fix_frame(fx, &sc, f, warm)
		}
	}
}

// Model-space poses from local ones, parents first.
@(private = "file")
forward :: proc(skeleton: Skeleton, local, world: []Transform) {
	for bone, i in skeleton.bones {
		world[i] = bone.parent >= 0 ? model.transform_mul(world[bone.parent], local[i]) : local[i]
	}
}

// Solves one frame from its pose in the clip; true when it ends clean.
@(private = "file")
fix_frame :: proc(fx: ^Fixer, sc: ^Fix_Scratch, f: int, warm := false) -> bool {
	body := fx.body
	skeleton := body.skeleton
	n := len(skeleton.bones)
	options, check := fx.options, fx.check
	sc.input = fx.input[f * n:][:n]
	frame_local(skeleton, fx.clip^, f, sc.local)
	copy(sc.start, sc.local)
	forward(skeleton, sc.local, sc.world)
	forward(skeleton, sc.input, sc.input_world)
	parts := len(body.parts)
	for &o, p in sc.offset {
		o = fx.offsets[(warm ? f - 1 : f) * parts + p]
		sc.start_offset[p] = o
	}
	h := body.height
	clearance := min(options.clearance, check.tolerance * 0.9)
	within := -(check.tolerance - clearance) * h
	floor: f32 = -1
	if check.ground && options.ground {
		floor = max(check.ground_tolerance - clearance, 0) * h
	}
	// The best pose so far: least depth past the check's tolerance, then
	// least past the clearance.
	best_fail, best_rest := max(f32), max(f32)
	copy(sc.best, sc.local)
	// The pushes' gain, grown while they help and cut when they overshoot.
	gain: f32 = 1
	last := max(f32)
	stages: for stage in 0 ..< 3 {
		// A stage that stops gaining hands over to the next; the last gets
		// twice the iterations.
		stage_best := max(f32)
		stalled := 0
		for _ in 0 ..< max(options.iterations, 1) * (stage == 2 ? 2 : 1) {
			fail, rest := fix_measure(fx, sc, within, floor)
			if fail < best_fail || (fail == best_fail && rest < best_rest) {
				best_fail, best_rest = fail, rest
				copy(sc.best, sc.local)
				copy(sc.best_offset, sc.offset)
			}
			if len(sc.hits) == 0 {
				break stages
			}
			if rest < stage_best * 0.98 {
				stage_best, stalled = rest, 0
			} else if stalled += 1; stalled >= 4 && stage < 2 {
				break
			}
			if rest < last {
				gain = min(gain * 1.5, 4)
			} else {
				gain = max(gain * 0.5, 0.25)
			}
			last = rest
			fix_step(fx, sc, stage, within, floor, gain)
		}
	}
	// The least of the correction from where the solve started (the input,
	// a neighbour's result, a smoothed pose) that still keeps the frame clean
	// with half the clearance: the solve pushes until it is out, often
	// further than needed, and the least is also what neighbours agree on.
	if best_fail == 0 {
		half := -(check.tolerance - clearance * 0.5) * h
		half_floor := floor < 0 ? floor : floor + clearance * 0.5 * h
		lo, hi: f32 = 0, 1
		for _ in 0 ..< options.shrink {
			t := (lo + hi) * 0.5
			for i in 0 ..< n {
				sc.local[i] = sc.best[i]
				sc.local[i].rotation = linalg.normalize(linalg.quaternion_slerp(sc.start[i].rotation, sc.best[i].rotation, t))
			}
			for &o, p in sc.offset {
				o = math.lerp(sc.start_offset[p], sc.best_offset[p], t)
			}
			forward(skeleton, sc.local, sc.world)
			for leg in fx.kin.legs {
				leg_solve(body, sc, leg)
			}
			if fail, _ := fix_measure(fx, sc, half, half_floor); fail == 0 && len(sc.hits) == 0 {
				hi = t
			} else {
				lo = t
			}
		}
		if hi < 1 {
			for i in 0 ..< n {
				sc.local[i] = sc.best[i]
				sc.local[i].rotation = linalg.normalize(linalg.quaternion_slerp(sc.start[i].rotation, sc.best[i].rotation, hi))
			}
			for &o, p in sc.offset {
				o = math.lerp(sc.start_offset[p], sc.best_offset[p], hi)
			}
			forward(skeleton, sc.local, sc.world)
			for leg in fx.kin.legs {
				leg_solve(body, sc, leg)
			}
			copy(sc.best, sc.local)
			copy(sc.best_offset, sc.offset)
		}
	}
	copy(fx.offsets[f * len(body.parts):][:len(body.parts)], sc.best_offset)
	write_local(fx.clip, f, sc.best)
	return best_fail == 0
}

// The posed scratch's hits within (and under floor), and their depth past
// the check's tolerance (fail) and in all (rest).
@(private = "file")
fix_measure :: proc(fx: ^Fixer, sc: ^Fix_Scratch, within, floor: f32) -> (fail, rest: f32) {
	body := fx.body
	copy(sc.pose.world, sc.world)
	body_pose_update(body^, &sc.pose)
	clear(&sc.hits)
	body_contacts(body^, &sc.pose, within, floor, fx.check.limb_limb, &sc.hits)
	tolerance := fx.check.tolerance * body.height
	ground_tolerance := fx.check.ground_tolerance * body.height
	for hit in sc.hits {
		limit := hit.inside == PART_GROUND ? ground_tolerance : tolerance
		if hit.depth > limit {
			fail += hit.depth - limit
		}
		rest += hit.depth
	}
	return
}

// One iteration: the pushes of the current hits turned into joint turns, the
// turns applied and capped, the legs put back on their feet.
@(private = "file")
fix_step :: proc(fx: ^Fixer, sc: ^Fix_Scratch, stage: int, within, floor, gain: f32) {
	body := fx.body
	kin := fx.kin
	skeleton := body.skeleton
	n := len(skeleton.bones)
	options := fx.options
	h := body.height
	extra := 0.0005 * h

	// The pushes, one per pair of segments: the deepest sample's excess.
	clear(&sc.groups)
	for hit in sc.hits {
		a := int(body.bone_segment[body.sample_bone[hit.sample]])
		if a < 0 {
			continue
		}
		b := hit.inside == PART_GROUND ? -1 : hit.segment
		excess := (hit.inside == PART_GROUND ? hit.depth - floor : hit.depth + within) + extra
		found := false
		for &g in sc.groups {
			if g.a == a && g.b == b {
				if excess > g.excess {
					g.excess, g.point, g.out = excess, sc.pose.samples[hit.sample], hit.out
				}
				found = true
				break
			}
		}
		if !found {
			append(&sc.groups, Push_Group{a, b, int(hit.part), int(hit.inside), excess, sc.pose.samples[hit.sample], hit.out})
		}
	}

	for &w in sc.omega {
		w = {}
	}
	for &p in sc.peak {
		p = 0
	}
	root_moved := false
	for g in sc.groups {
		direction := g.out
		if g.b >= 0 {
			// The line between the two bone axes where they come closest: the
			// way one capsule leaves the other, the same for every sample of
			// the pair and for neighbouring frames.
			pa, pb, da, db := axes_closest(body, sc.world, g.a, g.b)
			if d := pa - pb; linalg.length2(d) > (0.01 * h) * (0.01 * h) {
				direction = linalg.normalize(d)
			} else if across := linalg.cross(da, db); linalg.length2(across) > 0.01 * linalg.length2(da) * linalg.length2(db) {
				// The axes cross: apart along their common normal, on the
				// side the deepest sample is already leaving by.
				direction = linalg.normalize(across)
				if linalg.dot(direction, g.out) < 0 {
					direction = -direction
				}
			}
		}
		along := linalg.dot(direction, g.out)
		push := direction * (gain * g.excess / max(along, 0.3))
		root_moved ||= push_pair(kin, body, sc, g, push, stage)
	}

	for &w, i in sc.omega {
		if l := linalg.length(w); l > sc.peak[i] && l > 0 {
			w *= sc.peak[i] / l
		}
	}

	// Hinges turn about their bend only.
	for chain, p in body.parts {
		link := chain.attach_link + 1
		if p == 0 || link >= len(chain.bones) {
			continue
		}
		joint := chain.bones[link]
		if kin.kind[joint] != .Hinge || linalg.length2(sc.omega[joint]) == 0 {
			continue
		}
		upper := sc.world[joint].translation - sc.world[chain.bones[link - 1]].translation
		lower: [3]f32
		if link + 1 < len(chain.bones) {
			lower = sc.world[chain.bones[link + 1]].translation - sc.world[joint].translation
		} else {
			lower = model.transform_point(sc.world[joint], chain.tip) - sc.world[joint].translation
		}
		axis := linalg.cross(upper, lower)
		if linalg.length2(axis) < 0.02 * linalg.length2(upper) * linalg.length2(lower) {
			// Straight: no bend to turn about, so the joints above move.
			sc.omega[joint] = {}
			continue
		}
		axis = linalg.normalize(axis)
		sc.omega[joint] = axis * linalg.dot(sc.omega[joint], axis)
	}

	// Turn each joint in model space, at most a step, then at most its cap
	// from the input.
	step := options.step * math.RAD_PER_DEG
	for i in 0 ..< n {
		w := sc.omega[i]
		angle := linalg.length(w)
		if angle < 1e-7 {
			continue
		}
		q := linalg.quaternion_angle_axis_f32(min(angle, step), w / angle)
		if parent := skeleton.bones[i].parent; parent >= 0 {
			r := sc.world[parent].rotation
			sc.local[i].rotation = linalg.normalize(conj(r) * q * r * sc.local[i].rotation)
		} else {
			sc.local[i].rotation = linalg.normalize(q * sc.local[i].rotation)
		}
		limit := joint_cap(kin.kind[i], stage, options)
		d := sc.local[i].rotation * conj(sc.input[i].rotation)
		turn := 2 * math.acos(clamp(abs(d.w), 0, 1))
		if turn > limit && turn > 1e-6 {
			sc.local[i].rotation = linalg.normalize(linalg.quaternion_slerp(sc.input[i].rotation, sc.local[i].rotation, limit / turn))
		}
	}
	forward(skeleton, sc.local, sc.world)

	// Legs back on their feet, knees where the pushes took them.
	for leg in kin.legs {
		if root_moved || linalg.length2(sc.offset[leg.part]) > 0 || linalg.length2(sc.omega[leg.hip]) > 0 || linalg.length2(sc.omega[leg.knee]) > 0 {
			leg_solve(body, sc, leg)
		}
	}
}

// Shares a push between the two sides of a meeting (a, and b or the ground):
// each side's joints between its segment and the joint both hang from turn
// to move their point by their share. A foot is moved by its leg's offset
// instead. True when the hips turned.
@(private = "file")
push_pair :: proc(kin: ^Kinematics, body: ^Contact_Body, sc: ^Fix_Scratch, g: Push_Group, push: [3]f32, stage: int) -> (root_moved: bool) {
	bone_a := body.segments[g.a].bone
	bone_b := g.b >= 0 ? body.segments[g.b].bone : -1
	top := bone_b >= 0 ? common_joint(kin, bone_a, bone_b) : -1
	// The hips may turn for the upper body against a leg (the leg solve keeps
	// the feet), but never for the ground.
	hips := stage >= 2 && top == body.root && bone_b >= 0
	side_weight :: proc(kin: ^Kinematics, bone, top: int, stage: int, hips: bool) -> (sum: f32, foot: bool) {
		if bone < 0 {
			return
		}
		if kin.kind[bone] == .Foot {
			return 1, true
		}
		for j := bone; j >= 0 && j != top; j = int(kin.up[j]) {
			if kin.kind[j] != .Root || hips {
				sum += joint_weight(kin.kind[j], hips && kin.kind[j] == .Root ? 2 : stage)
			}
		}
		return
	}
	a_leg := g.part_a > 0 && body.parts[g.part_a].role == .Leg
	b_leg := g.part_b > 0 && body.parts[g.part_b].role == .Leg
	sum_a, foot_a := side_weight(kin, bone_a, top, stage, hips && b_leg && !a_leg)
	sum_b, foot_b := side_weight(kin, bone_b, top, stage, hips && a_leg && !b_leg)
	ya := sum_a > 0 ? part_yield(body, g.part_a) : 0
	yb := sum_b > 0 ? part_yield(body, g.part_b) : 0
	if ya + yb <= 0 {
		return
	}
	share_a := ya / (ya + yb)
	// Legs crossing each other free their feet a stage early.
	feet_free := a_leg && b_leg ? 1 : 2
	turn_side :: proc(kin: ^Kinematics, body: ^Contact_Body, sc: ^Fix_Scratch, bone, top, part: int, sum: f32, foot: bool, point, push: [3]f32, stage, feet_free: int, hips: bool) -> (root_moved: bool) {
		if sum <= 0 {
			return
		}
		// A foot moves by its leg's offset; at the last stage a leg the knee
		// alone cannot free moves its foot too.
		if foot || (stage >= feet_free && part > 0 && body.parts[part].role == .Leg) {
			if part > 0 && part < len(sc.offset) {
				o := sc.offset[part] + (foot ? push : push * 0.5)
				limit := 0.15 * body.height
				if l := linalg.length(o); l > limit {
					o *= limit / l
				}
				sc.offset[part] = o
			}
			if foot {
				return
			}
		}
		damping := (0.08 * body.height) * (0.08 * body.height)
		for j := bone; j >= 0 && j != top; j = int(kin.up[j]) {
			if kin.kind[j] == .Root && !hips {
				continue
			}
			w := joint_weight(kin.kind[j], hips && kin.kind[j] == .Root ? 2 : stage) / sum
			if w <= 0 {
				continue
			}
			r := point - sc.world[j].translation
			// Damped: a point near the joint asks for a turn that would
			// swing the rest of the limb far.
			turn := linalg.cross(r, push) * (w / (linalg.length2(r) + damping))
			sc.omega[j] += turn
			sc.peak[j] = max(sc.peak[j], linalg.length(turn))
			root_moved ||= kin.kind[j] == .Root
		}
		return
	}
	hips_a := hips && b_leg && !a_leg
	hips_b := hips && a_leg && !b_leg
	root_moved = turn_side(kin, body, sc, bone_a, top, g.part_a, sum_a, foot_a, g.point, push * share_a, stage, feet_free, hips_a)
	root_moved ||= turn_side(kin, body, sc, bone_b, top, g.part_b, sum_b, foot_b, g.point, -push * (1 - share_a), stage, feet_free, hips_b)
	return
}

// The points where two segments' bone axes come closest (model space).
@(private = "file")
axes_closest :: proc(body: ^Contact_Body, world: []Transform, a, b: int) -> (pa, pb, da, db: [3]f32) {
	sa, sb := body.segments[a], body.segments[b]
	a0 := world[sa.bone].translation
	a1 := model.transform_point(world[sa.bone], sa.axis)
	b0 := world[sb.bone].translation
	b1 := model.transform_point(world[sb.bone], sb.axis)
	da, db = a1 - a0, b1 - b0
	r := a0 - b0
	aa, bb, ab := linalg.dot(da, da), linalg.dot(db, db), linalg.dot(da, db)
	ar, br := linalg.dot(da, r), linalg.dot(db, r)
	denominator := aa * bb - ab * ab
	s, t: f32
	if denominator > 1e-12 {
		s = clamp((ab * br - bb * ar) / denominator, 0, 1)
	}
	if bb > 1e-12 {
		t = clamp((ab * s + br) / bb, 0, 1)
	}
	if aa > 1e-12 {
		s = clamp((ab * t - ar) / aa, 0, 1)
	}
	return a0 + da * s, b0 + db * t, da, db
}

// Puts a leg's ankle back where the input had it (plus its foot offset), the
// knee in the plane the pushes left it in, the foot turned as in the input.
@(private = "file")
leg_solve :: proc(body: ^Contact_Body, sc: ^Fix_Scratch, leg: Leg) {
	skeleton := body.skeleton
	hip := sc.world[leg.hip].translation
	knee := sc.world[leg.knee].translation
	ankle := sc.world[leg.ankle].translation
	goal := sc.input_world[leg.ankle].translation + sc.offset[leg.part]
	l1 := linalg.length(knee - hip)
	l2 := linalg.length(ankle - knee)
	to := goal - hip
	reach := linalg.length(to)
	if l1 < 1e-6 || l2 < 1e-6 || reach < 1e-6 {
		return
	}
	along := to / reach
	d := clamp(reach, abs(l1 - l2) + 1e-4 * (l1 + l2), (l1 + l2) * 0.9999)
	bend := knee - hip
	bend -= along * linalg.dot(bend, along)
	if linalg.length2(bend) < 1e-10 * l1 * l1 {
		bend = sc.input_world[leg.knee].translation - hip
		bend -= along * linalg.dot(bend, along)
		if linalg.length2(bend) < 1e-10 * l1 * l1 {
			bend = model.rotate(body_turn(body^, sc.world), body.forward)
			bend -= along * linalg.dot(bend, along)
		}
	}
	bend = linalg.normalize(bend)
	x := (l1 * l1 - l2 * l2 + d * d) / (2 * d)
	y := math.sqrt(max(l1 * l1 - x * x, 0))
	new_knee := hip + along * x + bend * y
	new_ankle := hip + along * d
	swing_bone(skeleton, sc, leg.hip, knee - hip, new_knee - hip)
	forward(skeleton, sc.local, sc.world)
	swing_bone(skeleton, sc, leg.knee, sc.world[leg.ankle].translation - sc.world[leg.knee].translation, new_ankle - sc.world[leg.knee].translation)
	forward(skeleton, sc.local, sc.world)
	if parent := skeleton.bones[leg.ankle].parent; parent >= 0 {
		sc.local[leg.ankle].rotation = linalg.normalize(conj(sc.world[parent].rotation) * sc.input_world[leg.ankle].rotation)
	}
	forward(skeleton, sc.local, sc.world)
}

// Turns a bone (model space, about its origin) so from points along to.
@(private = "file")
swing_bone :: proc(skeleton: Skeleton, sc: ^Fix_Scratch, bone: int, from, to: [3]f32) {
	if linalg.length2(from) < 1e-12 || linalg.length2(to) < 1e-12 {
		return
	}
	q := rotation_between(from, to)
	if parent := skeleton.bones[bone].parent; parent >= 0 {
		r := sc.world[parent].rotation
		sc.local[bone].rotation = linalg.normalize(conj(r) * q * r * sc.local[bone].rotation)
	} else {
		sc.local[bone].rotation = linalg.normalize(q * sc.local[bone].rotation)
	}
}

// A frame's corrections (its rotations against the input) as its solved
// neighbours' within radius frames, each faded by a raised cosine of its
// distance and averaged where more than one fully covers the frame: a solved
// frame alone keeps its own correction, and its neighbours take it in and
// out over radius frames rather than at once. Written into the clip.
@(private = "file")
smooth_frame :: proc(fx: ^Fixer, sc: ^Fix_Scratch, f, radius: int, solved: []Transform, solved_offsets: [][3]f32, changed: []bool) {
	clip, body := fx.clip, fx.body
	n := len(body.skeleton.bones)
	parts := len(body.parts)
	input := fx.input
	base := f * n
	for &o in sc.offset {
		o = {}
	}
	for i in 0 ..< n {
		sum: [3]f32
		total: f32
		for g in max(f - radius, 0) ..= min(f + radius, clip.frames - 1) {
			if !changed[g] {
				continue
			}
			w := 0.5 * (1 + math.cos(math.PI * f32(g - f) / f32(radius + 1)))
			d := solved[g * n + i].rotation * conj(input[g * n + i].rotation)
			if d.w < 0 {
				d = -d
			}
			sum += rotation_vector(d) * w
			total += w
			if i == 0 {
				for p in 0 ..< parts {
					sc.offset[p] += solved_offsets[g * parts + p] * w
				}
			}
		}
		if total <= 0 {
			clip.rotations[base + i] = input[base + i].rotation
			continue
		}
		if i == 0 {
			for &o in sc.offset {
				o /= max(total, 1)
			}
		}
		v := sum / max(total, 1)
		angle := linalg.length(v)
		correction := angle > 1e-9 ? linalg.quaternion_angle_axis_f32(angle, v / angle) : quaternion128(1)
		clip.rotations[base + i] = linalg.normalize(correction * input[base + i].rotation)
	}
	// Feet back on the ground where the solves put them, turned as in the
	// input: bones averaged one by one would let them drift.
	sc.input = input[base:][:n]
	frame_local(body.skeleton, clip^, f, sc.local)
	forward(body.skeleton, sc.local, sc.world)
	forward(body.skeleton, sc.input, sc.input_world)
	for leg in fx.kin.legs {
		leg_solve(body, sc, leg)
	}
	write_local(clip, f, sc.local)
	copy(fx.offsets[f * parts:][:parts], sc.offset)
}

// A unit quaternion (w >= 0) as its turn's axis times its angle.
@(private = "file")
rotation_vector :: proc(q: quaternion128) -> [3]f32 {
	v := [3]f32{imag(q), jmag(q), kmag(q)}
	s := linalg.length(v)
	if s < 1e-9 {
		return v * 2
	}
	return v * (2 * math.atan2(s, real(q)) / s)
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
