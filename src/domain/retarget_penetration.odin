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
// Frames are independent, so they are solved on several threads. A smooth
// fit through the corrections over time (each bone's turn held to the solved
// frames' and penalized for its acceleration, a banded least-squares solve)
// then replaces them, the frames it left failing are solved again from it
// and held harder in the next round, for a bounded number of rounds.
//
// The source's own contacts (a hand on the other, on the hip, arms folded on
// the chest) are goals, not penetrations: a pair of parts touching on the
// source is pressed apart only along the surface normal where they meet, to
// the check's depth, and pulled together along it when the gap between them
// opens past contact_gap (or past where the source's gap is while the
// contact fades in or out).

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
	// The time scale (frames at 30 fps) of the smooth fit through the
	// corrections (0 for none), and the rounds of fitting, checking and
	// solving again.
	smooth:      f32,
	rounds:      int,
	// Halvings of a clean frame's correction towards the least that keeps
	// it clean.
	shrink:      int,
	// Threads solving frames besides the caller's.
	threads:     int,
	// A source contact's gap on the target: the most it may open before it
	// is pulled closed (a fraction of the height), and how far in it is
	// pressed when pulled.
	contact_gap:   f32,
	contact_press: f32,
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
	rounds      = 4,
	shrink      = 5,
	threads     = 7,
	contact_gap   = 0.0025,
	contact_press = 0.001,
}

Penetration_Pass_Report :: struct {
	// Frames penetrating or losing a source contact before the pass, and
	// after it.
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
// the feet) less, the trunk least; in a source contact, only arms.
@(private = "file")
part_yield :: proc(body: ^Contact_Body, part: int, contact: bool) -> f32 {
	arm := part > 0 && body.parts[part].role != .Leg
	if contact {
		return arm ? 1 : 0
	}
	if part <= 0 {
		return 0.2
	}
	return arm ? 1 : 0.4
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
	// Two parts touching on the source: pushed (or pulled) along the
	// surface normal, only the arms moving.
	contact:        bool,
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
	// The source's contacts, and in target units: how far one may open
	// before it is pulled (contact_gap) and before a frame fails (keep, a
	// little inside the final check's), how far in a pull presses, and how
	// much more each may open as its weight fades to none.
	contacts: Source_Contacts,
	open, keep, press, fade: f32,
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
	// Each leg's foot offset as the iteration started.
	step_offset:  [][3]f32,
	// The best of a first solve while a second is tried.
	keep:         []Transform,
	keep_offset:  [][3]f32,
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
	// The frame's source contacts, the part pairs among them, and the pulls
	// for those open too far.
	contacts:    []Source_Contact,
	touching:    u64,
	pulls:       [dynamic]Push_Group,
}

@(private = "file")
fix_scratch_make :: proc(body: ^Contact_Body, allocator := context.allocator) -> (sc: Fix_Scratch) {
	context.allocator = allocator
	n := len(body.skeleton.bones)
	sc.pose = body_pose_make(body^)
	sc.hits = make([dynamic]Body_Hit, 0, 512)
	sc.groups = make([dynamic]Push_Group, 0, 64)
	sc.pulls = make([dynamic]Push_Group, 0, 16)
	sc.local = make([]Transform, n)
	sc.world = make([]Transform, n)
	sc.best = make([]Transform, n)
	sc.start = make([]Transform, n)
	sc.start_offset = make([][3]f32, len(body.parts))
	sc.keep = make([]Transform, n)
	sc.keep_offset = make([][3]f32, len(body.parts))
	sc.step_offset = make([][3]f32, len(body.parts))
	sc.input_world = make([]Transform, n)
	sc.omega = make([][3]f32, n)
	sc.peak = make([]f32, n)
	sc.offset = make([][3]f32, len(body.parts))
	sc.best_offset = make([][3]f32, len(body.parts))
	return
}

// Step 5 on clip (local poses on setup's target), checked with check.
retarget_penetration :: proc(setup: ^Contact_Setup, clip: ^Clip, options: Penetration_Options, check: Check_Options, contact: Source_Contact_Options) -> (report: Penetration_Pass_Report) {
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
		contacts = setup.contacts,
	}
	{
		h := body.height
		unit := body.skeleton.unit_meters > 0 ? body.skeleton.unit_meters : 1
		fx.open = options.contact_gap * h
		fx.press = options.contact_press * h
		fx.keep = max(contact.keep * 0.8 / unit, fx.open)
		fx.fade = max(contact.release - contact.touch, 0) * h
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

	// Fit smooth corrections through the solved ones (each bone's turn and
	// each leg's foot offset over time, held to them and penalized for
	// their acceleration), check every frame the fit changed, and solve
	// again the ones it left failing, holding the fit harder to them in the
	// next round; the last round's solves stay as they are.
	solved := make([]Transform, clip.frames * n, context.temp_allocator)
	if options.smooth > 0 && len(work) > 0 {
		fit := fit_make(&fx, options.smooth * max(clip.fps, 1) / 30, context.temp_allocator)
		for f in work {
			fit.weight[f] = 1
		}
		for _ in 0 ..< options.rounds {
			fit_round(&fx, &fit)
			clear(&work)
			fix_run(&fx, all, false)
			for f in 0 ..< clip.frames {
				if !fx.clean[f] {
					append(&work, f)
					fit.weight[f] = fit.weight[f] > 0 ? min(fit.weight[f] * 4, 1024) : 1
				}
			}
			if len(work) == 0 {
				break
			}
			report.resolved += len(work)
			fix_run(&fx, work[:], true)
		}
		// The last round's solves are sharp: fit once more, and a frame the
		// fit leaves failing takes back its solve and holds the next fit
		// harder. No solving here, only checks.
		if len(work) > 0 {
			parts := len(body.parts)
			saved := make([]quaternion128, len(clip.rotations), context.temp_allocator)
			saved_offsets := make([][3]f32, len(fx.offsets), context.temp_allocator)
			for _ in 0 ..< POLISH {
				copy(saved, clip.rotations)
				copy(saved_offsets, fx.offsets)
				fit_round(&fx, &fit)
				fix_run(&fx, all, false)
				reverted := 0
				for f in 0 ..< clip.frames {
					if fx.clean[f] {
						continue
					}
					copy(clip.rotations[f * n:][:n], saved[f * n:][:n])
					copy(fx.offsets[f * parts:][:parts], saved_offsets[f * parts:][:parts])
					fit.weight[f] = fit.weight[f] > 0 ? min(fit.weight[f] * 4, 1024) : 1
					reverted += 1
				}
				if reverted == 0 {
					break
				}
			}
		}
	}

	// A frame still failing starts again from a clean neighbour's
	// corrections, which are near what it needs, sweeping forward and then
	// back so a frame made clean helps the next; it keeps its own pose when
	// none does better.
	fix_run(&fx, all, false)
	retry: Fix_Scratch
	parts := len(body.parts)
	own_offsets := make([][3]f32, parts, context.temp_allocator)
	for sweep in 0 ..< 2 {
		for k in 0 ..< clip.frames {
			f := sweep == 0 ? k : clip.frames - 1 - k
			if fx.clean[f] {
				continue
			}
			if retry.local == nil {
				retry = fix_scratch_make(body, context.temp_allocator)
			}
			frame_local(body.skeleton, clip^, f, solved[f * n:][:n])
			copy(own_offsets, fx.offsets[f * parts:][:parts])
			step := sweep == 0 ? -1 : 1
			for offset in ([4]int{step, -step, 2 * step, -2 * step}) {
				g := f + offset
				if g < 0 || g >= clip.frames || !fx.clean[g] {
					continue
				}
				for i in 0 ..< n {
					d := clip.rotations[g * n + i] * conj(input[g * n + i].rotation)
					clip.rotations[f * n + i] = linalg.normalize(d * input[f * n + i].rotation)
				}
				copy(fx.offsets[f * parts:][:parts], fx.offsets[g * parts:][:parts])
				if fx.clean[f] = fix_frame(&fx, &retry, f); fx.clean[f] {
					report.resolved += 1
					break
				}
			}
			if !fx.clean[f] {
				write_local(clip, f, solved[f * n:][:n])
				copy(fx.offsets[f * parts:][:parts], own_offsets)
			}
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
	// Solves go by runs of neighbouring frames, each frame starting from the
	// one before, cut short enough (at most RUN frames) that every thread
	// gets several.
	run := clamp(len(frames) / (2 * (max(fx.options.threads, 0) + 1)), 1, RUN)
	runs := make([dynamic][2]int, 0, len(frames), context.temp_allocator)
	for i := 0; i < len(frames); {
		j := i + 1
		for j < len(frames) && frames[j] == frames[j - 1] + 1 && (!solve || j - i < run) {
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

// Fits after the last round that only check, taking back the solve where
// the fit fails.
@(private = "file")
POLISH :: 3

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
				fx.clean[f] = len(sc.hits) == 0 && contacts_kept(fx, &sc, f)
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
	frame_contacts(fx, sc, f)
	frame_local(skeleton, fx.clip^, f, sc.local)
	copy(sc.start, sc.local)
	forward(skeleton, sc.local, sc.world)
	forward(skeleton, sc.input, sc.input_world)
	parts := len(body.parts)
	for &o, p in sc.offset {
		o = fx.offsets[(warm ? f - 1 : f) * parts + p]
		sc.start_offset[p] = o
	}
	// A neighbour's correction moves the legs off this frame's feet.
	if warm {
		for leg in fx.kin.legs {
			leg_solve(body, sc, leg)
		}
		copy(sc.start, sc.local)
	}
	h := body.height
	clearance := min(options.clearance, check.tolerance * 0.9)
	within := -(check.tolerance - clearance) * h
	floor: f32 = -1
	if check.ground && options.ground {
		floor = max(check.ground_tolerance - clearance, 0) * h
	}
	best_fail, best_lost, best_rest := fix_stages(fx, sc, within, floor)
	// A frame its source contacts leave penetrating is solved again without
	// them from there, and keeps that when it penetrates less: penetration
	// comes first, a contact is a goal.
	if best_fail > 0 && len(sc.contacts) > 0 {
		// From the best pose with them: the least push out keeps what it
		// can of the contacts.
		copy(sc.keep, sc.best)
		copy(sc.keep_offset, sc.best_offset)
		copy(sc.local, sc.best)
		copy(sc.offset, sc.best_offset)
		forward(skeleton, sc.local, sc.world)
		contacts := sc.contacts
		sc.contacts = nil
		fail, _, _ := fix_stages(fx, sc, within, floor)
		sc.contacts = contacts
		if fail < best_fail {
			// Clean without them: the contacts again from there, kept only
			// as long as the frame stays as clean.
			copy(sc.keep, sc.best)
			copy(sc.keep_offset, sc.best_offset)
			copy(sc.local, sc.best)
			copy(sc.offset, sc.best_offset)
			forward(skeleton, sc.local, sc.world)
			best_fail, best_lost, best_rest = fix_measure(fx, sc, within, floor)
			if again, lost, rest := fix_stages(fx, sc, within, floor); again <= fail && lost < best_lost {
				best_fail, best_lost, best_rest = again, lost, rest
			} else {
				copy(sc.best, sc.keep)
				copy(sc.best_offset, sc.keep_offset)
			}
		} else {
			copy(sc.best, sc.keep)
			copy(sc.best_offset, sc.keep_offset)
		}
	}
	// The least of the correction from where the solve started (the input,
	// a neighbour's result, a smoothed pose) that still keeps the frame clean
	// with half the clearance: the solve pushes until it is out, often
	// further than needed, and the least is also what neighbours agree on.
	if best_fail == 0 && best_lost == 0 {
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
			if fail, lost, _ := fix_measure(fx, sc, half, half_floor); fail == 0 && lost == 0 && len(sc.hits) == 0 && len(sc.pulls) == 0 {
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
	return best_fail == 0 && best_lost == 0
}

// The solve's stages from the scratch's pose, the best pose kept in
// sc.best: least depth past the check's tolerance first (a contact the
// target cannot keep without it is let go), then least lost contact, then
// least depth past the clearance and least opening past contact_gap.
@(private = "file")
fix_stages :: proc(fx: ^Fixer, sc: ^Fix_Scratch, within, floor: f32) -> (best_fail, best_lost, best_rest: f32) {
	options := fx.options
	best_fail, best_lost, best_rest = max(f32), max(f32), max(f32)
	copy(sc.best, sc.local)
	copy(sc.best_offset, sc.offset)
	// The pushes' gain, grown while they help and cut when they overshoot.
	gain: f32 = 1
	last := max(f32)
	stages: for stage in 0 ..< 3 {
		// A stage that stops gaining hands over to the next; the last gets
		// twice the iterations.
		stage_best := max(f32)
		stalled := 0
		for _ in 0 ..< max(options.iterations, 1) * (stage == 2 ? 2 : 1) {
			fail, lost, rest := fix_measure(fx, sc, within, floor)
			if fail < best_fail || (fail == best_fail && (lost < best_lost || (lost == best_lost && rest < best_rest))) {
				best_fail, best_lost, best_rest = fail, lost, rest
				copy(sc.best, sc.local)
				copy(sc.best_offset, sc.offset)
			}
			if len(sc.hits) == 0 && len(sc.pulls) == 0 {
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
	return
}

// The posed scratch's hits within (and under floor) and its source contacts
// open too far (the pulls): the hits' depth past the check's tolerance
// (fail), how far the contacts open past keep (lost), and the hits' depth
// and the contacts' opening past contact_gap in all (rest).
@(private = "file")
fix_measure :: proc(fx: ^Fixer, sc: ^Fix_Scratch, within, floor: f32) -> (fail, lost, rest: f32) {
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
	// Source contacts open too far: pulled to pressed in, along the normal
	// of the part they are to touch where they come nearest.
	clear(&sc.pulls)
	reach := CONTACT_REACH * body.height
	for c in sc.contacts {
		gap, sample, out, segment, b := contact_nearest(body^, &sc.pose, c, reach)
		if segment < 0 {
			continue
		}
		part := int(body.segments[c.a].part)
		loose := 1 - c.weight
		if keep := fx.keep + loose * fx.fade; gap > keep {
			lost += gap - keep
		}
		if open := fx.open + loose * fx.fade; gap > open {
			rest += gap - open
			wanted := -fx.press + loose * fx.fade
			pull := Push_Group{int(c.a), segment, part, b, gap - wanted, sc.pose.samples[sample], out, true}
			// One pull per segment and part, however many contacts ask it.
			known := false
			for &g in sc.pulls {
				if g.a == pull.a && g.part_b == pull.part_b {
					if pull.excess > g.excess {
						g = pull
					}
					known = true
					break
				}
			}
			if !known {
				append(&sc.pulls, pull)
			}
		}
	}
	return
}

// How far apart (a fraction of the height) a source contact is still looked
// for on the target: farther, the target cannot be asked to close it.
@(private = "file")
CONTACT_REACH :: 0.25

// Loads a frame's source contacts into the scratch.
@(private = "file")
frame_contacts :: proc(fx: ^Fixer, sc: ^Fix_Scratch, f: int) {
	sc.contacts = nil
	sc.touching = 0
	if f + 1 < len(fx.contacts.start) {
		sc.contacts = fx.contacts.contacts[fx.contacts.start[f]:fx.contacts.start[f + 1]]
		sc.touching = contact_pairs(fx.body^, fx.contacts, f)
	}
}

// Whether the posed scratch keeps frame f's source contacts within keep.
@(private = "file")
contacts_kept :: proc(fx: ^Fixer, sc: ^Fix_Scratch, f: int) -> bool {
	frame_contacts(fx, sc, f)
	reach := CONTACT_REACH * fx.body.height
	for c in sc.contacts {
		gap, _, _, segment, _ := contact_nearest(fx.body^, &sc.pose, c, reach)
		if segment >= 0 && gap > fx.keep + (1 - c.weight) * fx.fade {
			return false
		}
	}
	return true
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
			append(&sc.groups, Push_Group{a, b, int(hit.part), int(hit.inside), excess, sc.pose.samples[hit.sample], hit.out, b >= 0 && in_contact(sc.touching, int(hit.part), int(hit.inside))})
		}
	}

	for &w in sc.omega {
		w = {}
	}
	for &p in sc.peak {
		p = 0
	}
	copy(sc.step_offset, sc.offset)
	root_moved := false
	for g in sc.groups {
		direction := g.out
		// Parts touching on the source part along the normal where they
		// meet, staying in contact; others along the line between their axes.
		if g.b >= 0 && !g.contact {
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
	for g in sc.pulls {
		root_moved ||= push_pair(kin, body, sc, g, -g.out * (gain * g.excess), stage)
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

	// Legs back on their feet, knees where the pushes took them; a leg
	// nothing moved is left as it is (its samples stay skinned).
	for leg in kin.legs {
		if root_moved || sc.offset[leg.part] != sc.step_offset[leg.part] || linalg.length2(sc.omega[leg.hip]) > 0 || linalg.length2(sc.omega[leg.knee]) > 0 {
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
	ya := sum_a > 0 ? part_yield(body, g.part_a, g.contact) : 0
	yb := sum_b > 0 ? part_yield(body, g.part_b, g.contact) : 0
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
	// The knee where the pushes left it, eased towards the input's as the
	// leg straightens, so a leg near straight does not flip its knee.
	input_bend := sc.input_world[leg.knee].translation - hip
	input_bend -= (to / reach) * linalg.dot(input_bend, to / reach)
	pole := (knee - hip) + unit_or(input_bend, model.rotate(body_turn(body^, sc.world), body.forward)) * (KNEE_POLE * l1)
	new_knee, new_ankle := two_bone_soft(hip, goal, pole, l1, l2, KNEE_SOFTNESS)
	swing_bone(skeleton, sc, leg.hip, knee - hip, new_knee - hip)
	forward(skeleton, sc.local, sc.world)
	swing_bone(skeleton, sc, leg.knee, sc.world[leg.ankle].translation - sc.world[leg.knee].translation, new_ankle - sc.world[leg.knee].translation)
	forward(skeleton, sc.local, sc.world)
	if parent := skeleton.bones[leg.ankle].parent; parent >= 0 {
		sc.local[leg.ankle].rotation = linalg.normalize(conj(sc.world[parent].rotation) * sc.input_world[leg.ankle].rotation)
	}
	forward(skeleton, sc.local, sc.world)
}

// How far the input's knee leads the leg's bend (a share of the thigh), and
// the soft reach of the leg solve (a share of the leg's length).
@(private = "file")
KNEE_POLE :: 0.05
@(private = "file")
KNEE_SOFTNESS :: 0.01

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

// The smoothing of step 5's corrections over time: per frame, how hard the
// fit holds to the solved correction (0 where there is none), the solved
// corrections (each bone's turn as a rotation vector, each leg's foot
// offset), and the banded system's factors.
@(private = "file")
Fit :: struct {
	weight:  []f32,
	turns:   [][3]f32,
	offsets: [][3]f32,
	// The acceleration penalty, and the pull to no correction that fades it
	// out away from the solved frames.
	lambda, mu: f32,
	// LDL^T of the pentadiagonal system: d, and the two subdiagonals of L.
	d, m1, m2:  []f32,
	// Right-hand side and solution of one series.
	b, x:       []f32,
	// Bones with any correction this round.
	moved:      []bool,
	scratch:    Fix_Scratch,
}

@(private = "file")
fit_make :: proc(fx: ^Fixer, length: f32, allocator := context.allocator) -> (fit: Fit) {
	context.allocator = allocator
	frames, n, parts := fx.clip.frames, len(fx.body.skeleton.bones), len(fx.body.parts)
	fit.weight = make([]f32, frames)
	fit.turns = make([][3]f32, frames * n)
	fit.offsets = make([][3]f32, frames * parts)
	l2 := length * length
	// A time scale of length frames: the penalty smooths over about as many,
	// and the correction fades out over about twice as many.
	fit.lambda = l2 * l2
	fit.mu = 1.0 / 16
	fit.d = make([]f32, frames)
	fit.m1 = make([]f32, frames)
	fit.m2 = make([]f32, frames)
	fit.b = make([]f32, frames)
	fit.x = make([]f32, frames)
	fit.moved = make([]bool, n)
	fit.scratch = fix_scratch_make(fx.body, allocator)
	return
}

// One round: the solved corrections of the frames the fit holds to, read
// from the clip; the smooth fit through them written over every frame, legs
// back on their feet.
@(private = "file")
fit_round :: proc(fx: ^Fixer, fit: ^Fit) {
	clip, body := fx.clip, fx.body
	frames, n, parts := clip.frames, len(body.skeleton.bones), len(body.parts)
	input := fx.input
	for &m in fit.moved {
		m = false
	}
	for f in 0 ..< frames {
		if fit.weight[f] <= 0 {
			continue
		}
		for i in 0 ..< n {
			d := clip.rotations[f * n + i] * conj(input[f * n + i].rotation)
			if d.w < 0 {
				d = -d
			}
			v := rotation_vector(d)
			fit.turns[f * n + i] = v
			fit.moved[i] ||= linalg.length2(v) > 1e-12
		}
		copy(fit.offsets[f * parts:][:parts], fx.offsets[f * parts:][:parts])
	}
	fit_factor(fit, frames)
	// Each series in turn: the fitted values over the solved ones.
	series :: proc(fit: ^Fit, values: [][3]f32, stride, index, frames: int) {
		for c in 0 ..< 3 {
			for f in 0 ..< frames {
				fit.b[f] = fit.weight[f] > 0 ? fit.weight[f] * values[f * stride + index][c] : 0
			}
			fit_solve(fit, frames)
			for f in 0 ..< frames {
				values[f * stride + index][c] = fit.x[f]
			}
		}
	}
	// The fitted values replace the solved ones in place: read back each
	// round from the clip.
	smoothed := fit.turns
	for i in 0 ..< n {
		if fit.moved[i] {
			series(fit, smoothed, n, i, frames)
		}
	}
	for p in 0 ..< parts {
		series(fit, fit.offsets, parts, p, frames)
	}
	sc := &fit.scratch
	for f in 0 ..< frames {
		base := f * n
		for i in 0 ..< n {
			if !fit.moved[i] {
				clip.rotations[base + i] = input[base + i].rotation
				continue
			}
			v := smoothed[base + i]
			angle := linalg.length(v)
			correction := angle > 1e-9 ? linalg.quaternion_angle_axis_f32(angle, v / angle) : quaternion128(1)
			clip.rotations[base + i] = linalg.normalize(correction * input[base + i].rotation)
		}
		// Feet back on the ground where the solves put them, turned as in
		// the input: bones fitted one by one would let them drift.
		copy(sc.offset, fit.offsets[f * parts:][:parts])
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
}

// Factors (W + lambda D^T D + mu I), D the second difference over frames, as
// L D L^T with L unit lower triangular of bandwidth 2.
@(private = "file")
fit_factor :: proc(fit: ^Fit, frames: int) {
	// The bands of the matrix: a0 the diagonal, a1 and a2 the first and
	// second off it (in d, m1, m2 until factored).
	a0, a1, a2 := fit.d, fit.m1, fit.m2
	for f in 0 ..< frames {
		a0[f], a1[f], a2[f] = fit.weight[f] + fit.mu, 0, 0
	}
	coefficients := [3]f32{1, -2, 1}
	for r in 0 ..< frames - 2 {
		for i in 0 ..< 3 {
			a0[r + i] += fit.lambda * coefficients[i] * coefficients[i]
			if i < 2 {
				a1[r + i] += fit.lambda * coefficients[i] * coefficients[i + 1]
			}
		}
		a2[r] += fit.lambda * coefficients[0] * coefficients[2]
	}
	for i in 0 ..< frames {
		d := a0[i]
		if i >= 1 {
			d -= fit.m1[i - 1] * fit.m1[i - 1] * fit.d[i - 1]
		}
		if i >= 2 {
			d -= fit.m2[i - 2] * fit.m2[i - 2] * fit.d[i - 2]
		}
		// a1[i] and a2[i] are still the matrix's: m1[i] and m2[i] are only
		// written below.
		below1 := a1[i]
		below2 := a2[i]
		if i >= 1 {
			below1 -= fit.m2[i - 1] * fit.m1[i - 1] * fit.d[i - 1]
		}
		fit.d[i] = d
		fit.m1[i] = below1 / d
		fit.m2[i] = below2 / d
	}
}

// Solves the factored system for fit.b into fit.x.
@(private = "file")
fit_solve :: proc(fit: ^Fit, frames: int) {
	x := fit.x
	for i in 0 ..< frames {
		y := fit.b[i]
		if i >= 1 {
			y -= fit.m1[i - 1] * x[i - 1]
		}
		if i >= 2 {
			y -= fit.m2[i - 2] * x[i - 2]
		}
		x[i] = y
	}
	for i in 0 ..< frames {
		x[i] /= fit.d[i]
	}
	for i := frames - 1; i >= 0; i -= 1 {
		if i + 1 < frames {
			x[i] -= fit.m1[i] * x[i + 1]
		}
		if i + 2 < frames {
			x[i] -= fit.m2[i] * x[i + 2]
		}
	}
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
