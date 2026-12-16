package domain

import "base:runtime"

import "core:math"
import "core:math/linalg"
import "core:slice"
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
// push on a foot moves them; a foot step 2 holds planted only up out of the
// ground) by a two-bone solve whose knee follows the push.
// Frames are independent, so they are solved on several threads. Each pair
// of segments that comes near another keeps to one side of it while it is
// near (the side the input is on most of that time), so a push between
// them goes the same way on neighbouring frames. The frames solved alone are
// where a solve over time starts: every bone's correction and every foot's
// offset over the clip, kept small and penalized for their change and
// acceleration, held to goals that each frame still pressing in moves by the
// push that takes it out (see space_time).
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
	// The time scale (frames at 30 fps) of the solve over time through the
	// corrections (0 for none), and its rounds of fitting, checking and
	// pushing.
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
	smooth      = 8,
	rounds      = 16,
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
	// Frames the solve over time left failing, solved alone after it.
	resolved: int,
	// Frames the envelopes left failing, which keep the solve's pose, and
	// bone-frames where two intervals' envelopes turn a bone opposite ways.
	kept, opposed: int,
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
	// How hard step 2 holds each part's foot per frame (empty for none): a
	// held foot moves only up out of the ground, the leg's joints turning
	// for other pushes.
	planted:  []f32,
	// The side each pair of segments keeps of the other (nil for none).
	sides:    ^Sides,
	// Checks hold frames only to their source contacts at full weight.
	loose:    bool,
	// Only on the last sweep, after the fit and envelopes.
	swivel:   bool,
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
	// Per part: its foot is held planted on the frame (and was, while a
	// frame is solved again with its feet free).
	held:        []bool,
	was_held:    []bool,
	// The frame being solved, and its rotations kept while it is.
	frame:       int,
	saved:       []quaternion128,
}

// A scratch for one thread at a time. Its hits and pushes grow as it solves,
// on whichever thread has it: they live on the heap until fix_scratch_free,
// since allocator may be a temp allocator, its own thread's alone, and the
// solves hand their scratch to worker threads (two workers growing a
// caller's temp allocator at once corrupt each other's arrays).
@(private = "file")
fix_scratch_make :: proc(body: ^Contact_Body, allocator := context.allocator) -> (sc: Fix_Scratch) {
	context.allocator = allocator
	n := len(body.skeleton.bones)
	sc.pose = body_pose_make(body^)
	body_pose_keep_hits(body^, &sc.pose)
	sc.hits = make([dynamic]Body_Hit, 0, 512, runtime.heap_allocator())
	sc.groups = make([dynamic]Push_Group, 0, 64, runtime.heap_allocator())
	sc.pulls = make([dynamic]Push_Group, 0, 16, runtime.heap_allocator())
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
	sc.held = make([]bool, len(body.parts))
	sc.was_held = make([]bool, len(body.parts))
	sc.saved = make([]quaternion128, n)
	return
}

// Frees what fix_scratch_make put on the heap.
@(private = "file")
fix_scratch_free :: proc(sc: ^Fix_Scratch) {
	delete(sc.hits)
	delete(sc.groups)
	delete(sc.pulls)
}

// Loads which feet step 2 holds on frame f into the scratch.
@(private = "file")
frame_held :: proc(fx: ^Fixer, sc: ^Fix_Scratch, f: int) {
	parts := len(sc.held)
	for &h, p in sc.held {
		h = (f + 1) * parts <= len(fx.planted) && fx.planted[f * parts + p] > 0
	}
}

// Step 5 on clip (local poses on setup's target), checked with check. only,
// when given (one per frame), limits the frames solved to those it marks
// (Retarget Guard's residual); the envelopes still ramp each correction in
// over the frames beside them.
retarget_penetration :: proc(setup: ^Contact_Setup, clip: ^Clip, options: Penetration_Options, check: Check_Options, contact: Source_Contact_Options, only: []bool = nil) -> (report: Penetration_Pass_Report) {
	body := &setup.target
	n := len(body.skeleton.bones)
	if n == 0 || clip.frames == 0 || len(body.sample_rest) == 0 || clip.bone_count != n {
		return
	}
	kin := kinematics_make(body^, context.temp_allocator)
	if check.ground && options.ground {
		ground_lift(setup, clip, &kin, options, check)
	}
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
		planted  = setup.planted,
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

	// Which frames penetrate, then solve them alone, each pair of segments
	// pushed apart to the side it keeps; from there, the solve over time.
	fix_run(&fx, all, false)
	for f in 0 ..< clip.frames {
		if !fx.clean[f] && (only == nil || only[f]) {
			append(&work, f)
		}
	}
	report.before = len(work)
	if len(work) > 0 {
		loop := plays_round(body.skeleton, input, clip.frames)
		fix_run(&fx, work[:], true)
		sides := sides_make(&fx, loop, context.temp_allocator)
		fx.sides = &sides
		if options.smooth > 0 {
			report.resolved = space_time(&fx, work[:], loop)
			report.kept, report.opposed = envelope_corrections(&fx, loop)
		}
	}

	// A small swivel can free a knee or elbow without changing a planted
	// foot or a hand contact. Leave Guard's masked solve to its own checks.
	fx.swivel = len(work) > 0 && only == nil && options.step > 0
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

// A body lying or sitting on the floor whose trunk is thicker than the
// source's (a round belly where the source has a flat one) sinks into the
// floor, and no turn of a joint lifts it: the hips are raised over the
// frames it would, smoothly (each frame by the most a frame within the
// time scale needs, eased), and each leg whose foot step 2 holds planted,
// or that rests on the floor, reaches back down to where its foot was.
@(private = "file")
ground_lift :: proc(setup: ^Contact_Setup, clip: ^Clip, kin: ^Kinematics, options: Penetration_Options, check: Check_Options) {
	body := &setup.target
	skeleton := body.skeleton
	frames, parts := clip.frames, len(body.parts)
	h, up := body.height, body.up
	// The lowest a trunk or knee sample may be: inside the check's ground
	// tolerance by the clearance. A body on hands and knees has its knees
	// on the floor too, and a thicker knee sinks as a thicker belly does.
	floor := body.ground - max(check.ground_tolerance - options.clearance, 0) * h
	// Per bone (parents first): on the trunk or a leg above its ankle; a
	// bone with no segment (a knee helper) as its parent.
	lifts := make([]bool, len(skeleton.bones), context.temp_allocator)
	foot := make([]bool, len(skeleton.bones), context.temp_allocator)
	for leg in kin.legs {
		foot[leg.ankle] = true
	}
	for bone, b in skeleton.bones {
		foot[b] ||= bone.parent >= 0 && foot[bone.parent]
		if seg := body.bone_segment[b]; seg >= 0 {
			part := body.segments[seg].part
			lifts[b] = part == 0 || body.parts[part].role == .Leg
		} else {
			lifts[b] = bone.parent >= 0 && lifts[bone.parent]
		}
		lifts[b] &&= !foot[b]
	}
	need := make([]f32, frames, context.temp_allocator)
	pose := &setup.target_pose
	sinks := false
	for f in 0 ..< frames {
		body_pose_frame(body^, clip^, f, pose)
		low := floor
		for seg, s in body.segments {
			if !lifts[seg.bone] || linalg.dot(pose.centers[s], up) - seg.sample_bound * pose.scales[s] >= low {
				continue
			}
			body_skin_segment(body^, pose, s)
			for c in seg.first_cluster ..< seg.first_cluster + seg.cluster_count {
				for k in body.cluster_first[c] ..< body.cluster_first[c + 1] {
					if lifts[body.sample_bone[k]] {
						low = min(low, linalg.dot(pose.samples[k], up))
					}
				}
			}
		}
		need[f] = floor - low
		sinks ||= need[f] > 0
	}
	if !sinks {
		return
	}
	peak_ease(need, max(int(math.round(options.smooth * max(clip.fps, 1) / 30)), 1), context.temp_allocator, plays_round(skeleton, clip^))
	sc := fix_scratch_make(body, context.temp_allocator)
	defer fix_scratch_free(&sc)
	hips := body.root
	for f in 0 ..< frames {
		if need[f] <= 0 {
			continue
		}
		frame_local(skeleton, clip^, f, sc.local)
		forward(skeleton, sc.local, sc.input_world)
		shift := up * need[f]
		if parent := skeleton.bones[hips].parent; parent >= 0 {
			inverse := model.transform_inverse(sc.input_world[parent])
			shift = model.rotate(inverse.rotation, inverse.scale * shift)
		}
		sc.local[hips].translation += shift
		forward(skeleton, sc.local, sc.world)
		slice.zero(sc.offset)
		for leg in kin.legs {
			planted := (f + 1) * parts <= len(setup.planted) && setup.planted[f * parts + leg.part] > 0
			if planted || linalg.dot(sc.input_world[leg.ankle].translation, up) - body.ground < LIFT_RESTING * h {
				leg_solve(body, &sc, leg)
			}
		}
		write_local(clip, f, sc.local)
	}
}

// How near the floor (a fraction of the height) an ankle rests for its leg
// to reach back down when the hips are raised.
@(private = "file")
LIFT_RESTING :: 0.08

// Step 5's corrections as rate-limited envelopes. Each bone's correction
// (its turn off the input, a rotation vector in its parent's frame) over each
// interval it is needed in is a magnitude about one axis (the interval's mean
// way) and what is left across it. The magnitude becomes the least curve that
// is at least what each frame needs and changes no faster than the bone may
// (its own turn, or ENVELOPE_RATE where it turns less, less ENVELOPE_SLACK): a
// cone from each frame's need, so a correction ramps in before the frames
// that need it instead of jumping there, however large it is. Smoothed a
// little and put back under the cone for its acceleration. The legs are put
// back on their feet after. A frame the envelope leaves failing (a turn
// begun early that runs into another part) is pushed out from there and its
// push becomes its need, the envelopes again; one still failing after
// ENVELOPE_ROUNDS keeps the solve's pose. Returns the frames that keep it and
// the bone-frames where two intervals' envelopes turn a bone opposite ways.
@(private = "file")
envelope_corrections :: proc(fx: ^Fixer, loop: bool) -> (kept, opposed: int) {
	clip, body := fx.clip, fx.body
	frames, n, parts := clip.frames, clip.bone_count, len(body.parts)
	if frames < 3 {
		return
	}
	every := make([]int, frames, context.temp_allocator)
	for &f, i in every {
		f = i
	}
	fix_run(fx, every, false)
	was_clean := slice.clone(fx.clean, context.temp_allocator)
	solved := slice.clone(clip.rotations[:frames * n], context.temp_allocator)
	solved_offsets := slice.clone(fx.offsets[:frames * parts], context.temp_allocator)
	enveloped := make([]bool, n, context.temp_allocator)
	for i in 0 ..< n {
		#partial switch fx.kin.kind[i] {
		case .Trunk, .Girdle, .Limb, .Hinge, .End:
			enveloped[i] = true
		}
	}
	for leg in fx.kin.legs {
		enveloped[leg.ankle] = false
	}
	need := make([][3]f32, frames * n, context.temp_allocator)
	for f in 0 ..< frames {
		for i in 0 ..< n {
			need[f * n + i] = correction(fx, f, i)
		}
	}
	// Per bone, each pair of frames' allowed change (into f, from the frame
	// before; round the seam into frame 0 when loop), radians.
	rate := make([]f32, frames * n, context.temp_allocator)
	for f in 0 ..< frames {
		prev := f > 0 ? f - 1 : frames - 1
		for i in 0 ..< n {
			own := rotation_degrees(fx.input[f * n + i].rotation, fx.input[prev * n + i].rotation)
			rate[i * frames + f] = (max(own, ENVELOPE_RATE) - ENVELOPE_SLACK) * math.RAD_PER_DEG
		}
	}
	out := make([][3]f32, frames * n, context.temp_allocator)
	req := make([]f32, frames, context.temp_allocator)
	m := make([]f32, frames, context.temp_allocator)
	tmp := make([]f32, frames, context.temp_allocator)
	cap_m := make([]f32, frames, context.temp_allocator)
	first_axis := make([][3]f32, frames * n, context.temp_allocator)
	Work :: struct {
		fx:      ^Fixer,
		frames:  []int,
		scratch: []Fix_Scratch,
		solved:  []quaternion128,
	}
	work := Work{fx = fx, scratch = make([]Fix_Scratch, parallel_workers(frames, fx.options.threads, SPACE_TIME_RUN) + 1, context.temp_allocator)}
	for &sc in work.scratch {
		sc = fix_scratch_make(body, context.temp_allocator)
	}
	defer for &sc in work.scratch {
		fix_scratch_free(&sc)
	}
	// Frames that failed with more turn than they need: held to their need.
	// So are the frames the solve left penetrating, which keep its pose; one
	// it left open on a source contact may open, never penetrate.
	capped := make([]bool, frames, context.temp_allocator)
	written := make([dynamic]int, 0, frames, context.temp_allocator)
	was_pen := make([]bool, frames, context.temp_allocator)
	pen := make([]bool, frames, context.temp_allocator)
	envelope_penetrating(fx, work.scratch, was_pen)
	for f in 0 ..< frames {
		capped[f] = was_pen[f]
		if !was_pen[f] {
			append(&written, f)
		}
	}
	failing := make([dynamic]int, 0, frames, context.temp_allocator)
	// Whether a correction counts as needed: past ENVELOPE_LEAST, and never
	// one that is not a number (it would match neither test of the
	// intervals and stall them).
	needed :: proc(v: [3]f32) -> bool {
		return linalg.length(v) > ENVELOPE_LEAST * math.RAD_PER_DEG
	}
	for round in 0 ..< ENVELOPE_ROUNDS {
		slice.zero(out)
		slice.zero(first_axis)
		opposed = 0
		for i in 0 ..< n {
			if !enveloped[i] {
				continue
			}
			rates := rate[i * frames:][:frames]
			// The intervals the bone is corrected in: runs of frames, from one
			// it is not (round the seam when loop).
			start := 0
			if loop {
				for f in 0 ..< frames {
					if !needed(need[f * n + i]) {
						start = f
						break
					}
				}
			}
			for k := 0; k < frames; {
				f0 := (start + k) % frames
				if !needed(need[f0 * n + i]) {
					k += 1
					continue
				}
				first := k
				sum: [3]f32
				for k < frames && needed(need[((start + k) % frames) * n + i]) && (loop || start + k < frames) {
					sum += need[((start + k) % frames) * n + i]
					k += 1
				}
				if linalg.length2(sum) < 1e-12 {
					continue
				}
				axis := linalg.normalize(sum)
				slice.zero(req)
				for j in first ..< k {
					f := (start + j) % frames
					c := need[f * n + i]
					along := linalg.dot(c, axis)
					req[f] = max(along, 0)
					// What is across the axis (all of it, turned against
					// it) stays where it is needed.
					out[f * n + i] += along < 0 ? c : c - axis * along
				}
				copy(m, req)
				envelope_cone(m, rates, loop)
				// No more than a capped frame needs, and no faster than the
				// cone down to it.
				capped_any := false
				for f in 0 ..< frames {
					cap_m[f] = capped[f] ? req[f] : max(f32)
					capped_any ||= capped[f]
				}
				if capped_any {
					envelope_cap(cap_m, rates, loop)
					for f in 0 ..< frames {
						m[f] = max(min(m[f], cap_m[f]), req[f])
					}
				}
				for _ in 0 ..< ENVELOPE_SMOOTHINGS {
					for f in 0 ..< frames {
						a, b := f - 1, f + 1
						if loop {
							a, b = (a + frames) % frames, b % frames
						} else {
							a, b = max(a, 0), min(b, frames - 1)
						}
						tmp[f] = max((m[a] + 2 * m[f] + m[b]) * 0.25, req[f])
					}
					copy(m, tmp)
					envelope_cone(m, rates, loop)
					if capped_any {
						for f in 0 ..< frames {
							m[f] = max(min(m[f], cap_m[f]), req[f])
						}
					}
				}
				for f in 0 ..< frames {
					if m[f] <= 0 {
						continue
					}
					if seen := &first_axis[f * n + i]; seen^ == {} {
						seen^ = axis
					} else if linalg.dot(seen^, axis) < 0 {
						opposed += 1
					}
					out[f * n + i] += axis * m[f]
				}
			}
		}
		// The clip posed from the envelopes, legs back on their feet.
		copy(fx.offsets[:frames * parts], solved_offsets)
		envelope_write(fx, written[:], work.scratch, out, enveloped)
		fix_run(fx, every, false)
		envelope_penetrating(fx, work.scratch, pen)
		clear(&failing)
		for f in 0 ..< frames {
			if (!fx.clean[f] && was_clean[f]) || (pen[f] && !was_pen[f]) {
				append(&failing, f)
			}
		}
		if len(failing) == 0 {
			return
		}
		if round + 1 == ENVELOPE_ROUNDS {
			break
		}
		// Pushed out from there, or else the least share of the way back to
		// the solve's pose that is clean: the frame's need.
		work.frames = failing[:]
		work.solved = solved
		parallel_for(len(failing), min(len(work.scratch) - 1, parallel_workers(len(failing), fx.options.threads, SPACE_TIME_RUN)), &work, proc(data: rawptr, worker, k: int) {
			w := (^Work)(data)
			fx := w.fx
			sc := &w.scratch[worker]
			f := w.frames[k]
			n := fx.clip.bone_count
			rotations := fx.clip.rotations[f * n:][:n]
			copy(sc.saved, rotations)
			if fix_frame(fx, sc, f) {
				return
			}
			lo, hi: f32 = 0, 1
			for _ in 0 ..< ENVELOPE_HALVINGS {
				t := (lo + hi) * 0.5
				for &r, i in rotations {
					r = linalg.normalize(linalg.quaternion_slerp(sc.saved[i], w.solved[f * n + i], t))
				}
				body_pose_frame(fx.body^, fx.clip^, f, &sc.pose)
				body_penetrations(fx.body^, &sc.pose, fx.check, &sc.hits, frame_hands(fx.contacts.hands, f, len(fx.body.parts)))
				if len(sc.hits) == 0 && contacts_kept(fx, sc, f) {
					hi = t
				} else {
					lo = t
				}
			}
			for &r, i in rotations {
				r = linalg.normalize(linalg.quaternion_slerp(sc.saved[i], w.solved[f * n + i], hi))
			}
		})
		for f in failing {
			capped[f] = true
			for i in 0 ..< n {
				need[f * n + i] = correction(fx, f, i)
			}
		}
	}
	// What still fails keeps the solve's pose.
	for f in failing {
		copy(clip.rotations[f * n:][:n], solved[f * n:][:n])
		copy(fx.offsets[f * parts:][:parts], solved_offsets[f * parts:][:parts])
	}
	return len(failing), opposed
}

// The least curve at or over m whose change between frames f - 1 and f is at
// most rates[f] (round the seam, rates[0], when loop): two sweeps each way.
envelope_cone :: proc(m, rates: []f32, loop: bool) {
	frames := len(m)
	for _ in 0 ..< (loop ? 2 : 1) {
		if loop {
			m[0] = max(m[0], m[frames - 1] - rates[0])
		}
		for f in 1 ..< frames {
			m[f] = max(m[f], m[f - 1] - rates[f])
		}
		if loop {
			m[frames - 1] = max(m[frames - 1], m[0] - rates[0])
		}
		for f := frames - 2; f >= 0; f -= 1 {
			m[f] = max(m[f], m[f + 1] - rates[f + 1])
		}
	}
}

// Whether each frame as the clip has it penetrates (source contacts aside).
@(private = "file")
envelope_penetrating :: proc(fx: ^Fixer, scratch: []Fix_Scratch, pen: []bool) {
	Work :: struct {
		fx:      ^Fixer,
		scratch: []Fix_Scratch,
		pen:     []bool,
	}
	w := Work{fx, scratch, pen}
	parallel_for(len(pen), min(len(scratch) - 1, parallel_workers(len(pen), fx.options.threads, CHECK_RUN)), &w, proc(data: rawptr, worker, f: int) {
		w := (^Work)(data)
		sc := &w.scratch[worker]
		body_pose_frame(w.fx.body^, w.fx.clip^, f, &sc.pose)
		body_penetrations(w.fx.body^, &sc.pose, w.fx.check, &sc.hits, frame_hands(w.fx.contacts.hands, f, len(w.fx.body.parts)))
		w.pen[f] = len(sc.hits) > 0
	})
}

// The greatest curve at or under m whose change between frames f - 1 and f
// is at most rates[f]: envelope_cone upside down.
@(private = "file")
envelope_cap :: proc(m, rates: []f32, loop: bool) {
	frames := len(m)
	for _ in 0 ..< (loop ? 2 : 1) {
		if loop {
			m[0] = min(m[0], m[frames - 1] + rates[0])
		}
		for f in 1 ..< frames {
			m[f] = min(m[f], m[f - 1] + rates[f])
		}
		if loop {
			m[frames - 1] = min(m[frames - 1], m[0] + rates[0])
		}
		for f := frames - 2; f >= 0; f -= 1 {
			m[f] = min(m[f], m[f + 1] + rates[f + 1])
		}
	}
}

// Each of frames posed from its corrections (out, rotation vectors on
// the input) for the enveloped bones, the legs placed on the feet.
@(private = "file")
envelope_write :: proc(fx: ^Fixer, frames: []int, scratch: []Fix_Scratch, out: [][3]f32, enveloped: []bool) {
	Write :: struct {
		fx:        ^Fixer,
		frames:    []int,
		scratch:   []Fix_Scratch,
		out:       [][3]f32,
		enveloped: []bool,
	}
	wr := Write{fx, frames, scratch, out, enveloped}
	parallel_for(len(frames), min(len(scratch) - 1, parallel_workers(len(frames), fx.options.threads, CHECK_RUN)), &wr, proc(data: rawptr, worker, k: int) {
		wr := (^Write)(data)
		fx := wr.fx
		sc := &wr.scratch[worker]
		f := wr.frames[k]
		body := fx.body
		skeleton := body.skeleton
		n, parts := fx.clip.bone_count, len(body.parts)
		sc.input = fx.input[f * n:][:n]
		frame_local(skeleton, fx.clip^, f, sc.local)
		for i in 0 ..< n {
			if !wr.enveloped[i] {
				continue
			}
			v := wr.out[f * n + i]
			turn: quaternion128 = 1
			if angle := linalg.length(v); angle > 1e-9 {
				turn = linalg.quaternion_angle_axis_f32(angle, v / angle)
			}
			sc.local[i].rotation = linalg.normalize(turn * sc.input[i].rotation)
		}
		forward(skeleton, sc.local, sc.world)
		forward(skeleton, sc.input, sc.input_world)
		copy(sc.offset, fx.offsets[f * parts:][:parts])
		for leg in fx.kin.legs {
			leg_solve(body, sc, leg)
		}
		write_local(fx.clip, f, sc.local)
	})
}

// The least turn a frame's correction counts as needed (degrees); the most a
// correction may change between frames where its bone turns less, and the
// share of it kept back; smoothings for its acceleration; rounds of pushing
// the frames the envelopes leave failing.
@(private = "file")
ENVELOPE_LEAST :: 0.25
@(private = "file")
ENVELOPE_RATE :: f32(3)
@(private = "file")
ENVELOPE_SLACK :: f32(0.5)
@(private = "file")
ENVELOPE_SMOOTHINGS :: 2
@(private = "file")
ENVELOPE_ROUNDS :: 8
@(private = "file")
ENVELOPE_HALVINGS :: 6

// The side each pair of segments keeps of the other while they are near:
// per pair (a before b) and frame, the way a leaves b (zero where they are
// not near). It is the line between their bone axes where they come closest
// in the input (their common normal where the axes cross), turned so it
// never flips from one frame to the next, and to the side the input is on
// over most of the time they are near.
@(private = "file")
Sides :: struct {
	count:      int,
	frames:     int,
	// Per pair a * count + b: into directions (frames each), -1 for none.
	index:      []i32,
	directions: [][3]f32,
}

// How far apart (beyond both segments' largest radii, a fraction of the
// height) two segments' axes are still near.
@(private = "file")
SIDE_REACH :: 0.03

@(private = "file")
sides_make :: proc(fx: ^Fixer, loop: bool, allocator := context.allocator) -> (sides: Sides) {
	body := fx.body
	frames, n := fx.clip.frames, len(body.skeleton.bones)
	count := len(body.segments)
	sides.count, sides.frames = count, frames
	sides.index = make([]i32, count * count, allocator)
	slice.fill(sides.index, -1)
	world := make([]Transform, frames * n, context.temp_allocator)
	local := make([]Transform, n, context.temp_allocator)
	for f in 0 ..< frames {
		frame_local(body.skeleton, fx.clip^, f, local)
		forward(body.skeleton, local, world[f * n:][:n])
	}
	between := make([][3]f32, frames, context.temp_allocator)
	across := make([][3]f32, frames, context.temp_allocator)
	near := make([]bool, frames, context.temp_allocator)
	run := make([dynamic]int, 0, frames, context.temp_allocator)
	directions := make([dynamic][3]f32, 0, frames * 8, allocator)
	h := body.height
	for a in 0 ..< count {
		for b in a + 1 ..< count {
			sa, sb := body.segments[a], body.segments[b]
			if sa.part == sb.part {
				continue
			}
			reach := sa.largest + sb.largest + SIDE_REACH * h
			any := false
			for f in 0 ..< frames {
				pa, pb, da, db := axes_closest(body, world[f * n:][:n], a, b)
				between[f], across[f] = pa - pb, linalg.cross(da, db)
				if linalg.length2(across[f]) <= 0.01 * linalg.length2(da) * linalg.length2(db) {
					across[f] = {}
				}
				near[f] = linalg.length2(between[f]) < reach * reach
				any ||= near[f]
			}
			if !any {
				continue
			}
			sides.index[a * count + b] = i32(len(directions) / frames)
			first := len(directions)
			resize(&directions, first + frames)
			dir := directions[first:][:frames]
			// The runs of near frames, round the seam when the clip plays
			// round: from a frame not near (the first frame when none is).
			start := 0
			if loop {
				for f in 0 ..< frames {
					if !near[f] {
						start = f
						break
					}
				}
			}
			for k := 0; k < frames; {
				if !near[(start + k) % frames] {
					k += 1
					continue
				}
				clear(&run)
				for k < frames && near[(start + k) % frames] && (loop || start + k < frames) {
					append(&run, (start + k) % frames)
					k += 1
				}
				side_run(dir, run[:], between, across, 0.01 * h)
			}
		}
	}
	sides.directions = directions[:]
	return
}

// One run of near frames' directions: from its middle frame out, each kept
// on the side of its neighbour's, then all turned to the side the axes are
// on over most of the run (weighted by how far apart they are).
@(private = "file")
side_run :: proc(dir: [][3]f32, run: []int, between, across: [][3]f32, apart: f32) {
	raw :: proc(between, across, last: [3]f32, apart: f32) -> [3]f32 {
		v := last
		if l := linalg.length(between); l > apart {
			v = between / l
		} else if linalg.length2(across) > 0 {
			v = linalg.normalize(across)
		} else if l > 1e-9 {
			v = between / l
		}
		if linalg.dot(v, last) < 0 {
			v = -v
		}
		return v
	}
	middle := len(run) / 2
	m := run[middle]
	dir[m] = raw(between[m], across[m], {}, 0.01 * apart)
	if linalg.dot(dir[m], between[m]) < 0 {
		dir[m] = -dir[m]
	}
	for j in middle + 1 ..< len(run) {
		dir[run[j]] = raw(between[run[j]], across[run[j]], dir[run[j - 1]], apart)
	}
	for j := middle - 1; j >= 0; j -= 1 {
		dir[run[j]] = raw(between[run[j]], across[run[j]], dir[run[j + 1]], apart)
	}
	vote: f32
	for f in run {
		vote += linalg.dot(dir[f], between[f])
	}
	if vote < 0 {
		for f in run {
			dir[f] = -dir[f]
		}
	}
}

// The way segment a keeps from segment b on frame f, if they are near.
@(private = "file")
side_of :: proc(fx: ^Fixer, a, b, f: int) -> (direction: [3]f32, ok: bool) {
	sides := fx.sides
	if sides == nil || a == b || a < 0 || b < 0 || f < 0 || f >= sides.frames {
		return
	}
	lo, hi := min(a, b), max(a, b)
	k := sides.index[lo * sides.count + hi]
	if k < 0 {
		return
	}
	direction = sides.directions[int(k) * sides.frames + f]
	if linalg.length2(direction) == 0 {
		return
	}
	return a < b ? direction : -direction, true
}

// Step 5 over time. The unknowns are each bone's correction (its turn from
// the input, in its parent's frame, as a rotation vector) and each leg's
// foot offset, on every frame. A banded least-squares solve keeps them small
// and penalizes their change and acceleration over frames (round the seam
// when the clip plays round), while holding them to goals: at first the
// corrections of the frames solved alone. Then, round by round, every frame
// still pressing into another part past the clearance (or open on a source
// contact) moves its goal by the push that takes it out (its solve alone
// from the fitted pose, each pair pushed to the side it keeps), and a frame
// that fails the check is held to its goal harder: an augmented Lagrangian,
// a goal keeping what it took to be clean, so no frame switches its
// correction on or off alone. Frames the rounds leave failing are solved
// alone from there, and from a clean neighbour's corrections if still
// failing; returns how many.
@(private = "file")
space_time :: proc(fx: ^Fixer, solved: []int, loop: bool) -> int {
	clip, body := fx.clip, fx.body
	frames, n, parts := clip.frames, len(body.skeleton.bones), len(body.parts)
	options := fx.options
	fit := fit_make(fx, options.smooth * max(clip.fps, 1) / 30, loop, context.temp_allocator)
	defer for &sc in fit.scratch {
		fix_scratch_free(&sc)
	}
	// Frames fail only on the source's contacts at full weight: those
	// fading in or out are goals of the pushes alone.
	fx.loose = true
	for f in solved {
		fit.weight[f] = GOAL_WEIGHT
		for i in 0 ..< n {
			fit.goal_turns[f * n + i] = correction(fx, f, i)
		}
		copy(fit.goal_offsets[f * parts:][:parts], fx.offsets[f * parts:][:parts])
		fit_need(fx, &fit, f, fx.offsets[f * parts:][:parts])
	}
	scope := make([dynamic]int, 0, frames, context.temp_allocator)
	Round :: struct {
		fx:    ^Fixer,
		fit:   ^Fit,
		scope: []int,
	}
	for k in 0 ..< options.rounds {
		// A round whose pushes barely change the fit has done what it can.
		if change := fit_round(fx, &fit); k > 0 && change < ROUND_STILL * math.RAD_PER_DEG {
			break
		}
		// The frames the fit moved, or holds to a goal: the rest have the
		// input's clean pose.
		clear(&scope)
		for f in 0 ..< frames {
			if fit.weight[f] > 0 || fit_moves(fx, &fit, f) {
				append(&scope, f)
			}
		}
		round := Round{fx, &fit, scope[:]}
		workers := min(len(fit.scratch) - 1, parallel_workers(len(scope), options.threads, SPACE_TIME_RUN))
		parallel_for(len(scope), workers, &round, proc(data: rawptr, worker, k: int) {
			r := (^Round)(data)
			space_time_frame(r.fx, r.fit, &r.fit.scratch[worker], r.scope[k])
		})
		failing := 0
		for f in scope {
			failing += int(fit.failing[f])
		}
		if failing == 0 {
			break
		}
		fit_push(fx, &fit)
	}
	// What the rounds left failing, solved alone from there.
	every := make([]int, frames, context.temp_allocator)
	for &f, i in every {
		f = i
	}
	fix_run(fx, every, false)
	fx.loose = false
	failed := make([dynamic]int, 0, frames, context.temp_allocator)
	for f in 0 ..< frames {
		if !fx.clean[f] {
			append(&failed, f)
		}
	}
	fix_run(fx, failed[:], true)
	// A frame still failing starts again from a clean neighbour's
	// corrections, which are near what it needs, sweeping forward and then
	// back so a frame made clean helps the next; it keeps its own pose when
	// none does better.
	sc := &fit.scratch[0]
	own := make([]Transform, n, context.temp_allocator)
	own_offsets := make([][3]f32, parts, context.temp_allocator)
	for sweep in 0 ..< 2 {
		for k in 0 ..< frames {
			f := sweep == 0 ? k : frames - 1 - k
			if fx.clean[f] {
				continue
			}
			frame_local(body.skeleton, clip^, f, own)
			copy(own_offsets, fx.offsets[f * parts:][:parts])
			step := sweep == 0 ? -1 : 1
			for offset in ([4]int{step, -step, 2 * step, -2 * step}) {
				g := f + offset
				if fit.pad > 0 {
					g = (g % frames + frames) % frames
				}
				if g < 0 || g >= frames || !fx.clean[g] {
					continue
				}
				for i in 0 ..< n {
					d := clip.rotations[g * n + i] * conj(fx.input[g * n + i].rotation)
					clip.rotations[f * n + i] = linalg.normalize(d * fx.input[f * n + i].rotation)
				}
				copy(fx.offsets[f * parts:][:parts], fx.offsets[g * parts:][:parts])
				if fx.clean[f] = fix_frame(fx, sc, f); fx.clean[f] {
					break
				}
			}
			if !fx.clean[f] {
				write_local(clip, f, own)
				copy(fx.offsets[f * parts:][:parts], own_offsets)
			}
		}
	}
	return len(failed)
}

// Frames a worker of the solve over time takes at least.
@(private = "file")
SPACE_TIME_RUN :: 4

// How hard the fit holds a frame to its goal at first, how much harder each
// round it fails the check, and at most; the most a goal moves past its push.
@(private = "file")
GOAL_WEIGHT :: 1
@(private = "file")
WEIGHT_GROWTH :: f32(1.5)
@(private = "file")
WEIGHT_MOST :: 64
@(private = "file")
GAIN_MOST :: 16
// The largest change of any bone's fitted correction, in degrees, below
// which a round stops the rounds.
@(private = "file")
ROUND_STILL :: 0.1

// A bone's correction on frame f in the clip: its turn from the input.
@(private = "file")
correction :: proc(fx: ^Fixer, f, i: int) -> [3]f32 {
	n := fx.clip.bone_count
	d := fx.clip.rotations[f * n + i] * conj(fx.input[f * n + i].rotation)
	if real(d) < 0 {
		d = -d
	}
	return rotation_vector(d)
}

// Whether the fit moves frame f off the input at all.
@(private = "file")
fit_moves :: proc(fx: ^Fixer, fit: ^Fit, f: int) -> bool {
	n, parts := fx.clip.bone_count, len(fx.body.parts)
	for i in 0 ..< n {
		if fit.moved[i] && linalg.length2(fit.turns[f * n + i]) > 1e-6 {
			return true
		}
	}
	least := 1e-4 * fx.body.height
	for o in fit.offsets[f * parts:][:parts] {
		if linalg.length2(o) > least * least {
			return true
		}
	}
	return false
}

// One frame of a round, posed as the fit left it: whether it fails the
// check (on its source contacts at full weight), and, while it presses in
// past the clearance (or opens on a source contact), the push that takes it
// out: how far solving it alone from there moves each bone's turn and each
// foot's offset. The frame keeps its fitted pose.
@(private = "file")
space_time_frame :: proc(fx: ^Fixer, fit: ^Fit, sc: ^Fix_Scratch, f: int) {
	body := fx.body
	skeleton := body.skeleton
	n, parts := len(skeleton.bones), len(body.parts)
	sc.frame = f
	sc.input = fx.input[f * n:][:n]
	frame_contacts(fx, sc, f)
	frame_held(fx, sc, f)
	frame_local(skeleton, fx.clip^, f, sc.local)
	forward(skeleton, sc.local, sc.world)
	forward(skeleton, sc.input, sc.input_world)
	copy(sc.offset, fx.offsets[f * parts:][:parts])
	within, floor, _ := fix_bounds(fx)
	fail, _, _ := fix_measure(fx, sc, within, floor)
	fit.failing[f] = fail > 0 || !contacts_kept(fx, sc, f)
	fit.pushing[f] = len(sc.hits) > 0 || len(sc.pulls) > 0
	if !fit.pushing[f] {
		return
	}
	if fit.weight[f] <= 0 {
		// A frame the fit pressed in: its goal from where it is.
		copy(fit.goal_turns[f * n:][:n], fit.turns[f * n:][:n])
		copy(fit.goal_offsets[f * parts:][:parts], sc.offset)
		fit.weight[f] = GOAL_WEIGHT
	} else if fit.failing[f] {
		fit.weight[f] = min(fit.weight[f] * WEIGHT_GROWTH, WEIGHT_MOST)
	}
	// The frame solved from where it is: the push is how far that moves
	// it.
	for i in 0 ..< n {
		fit.push_turns[f * n + i] = correction(fx, f, i)
	}
	copy(sc.saved, fx.clip.rotations[f * n:][:n])
	copy(sc.keep_offset, fx.offsets[f * parts:][:parts])
	fit_before(fx, fit, f, sc.keep_offset)
	fix_frame(fx, sc, f)
	for i in 0 ..< n {
		fit.push_turns[f * n + i] = correction(fx, f, i) - fit.push_turns[f * n + i]
	}
	for p in 0 ..< parts {
		fit.push_offsets[f * parts + p] = fx.offsets[f * parts + p] - sc.keep_offset[p]
	}
	fit_need(fx, fit, f, fx.offsets[f * parts:][:parts])
	copy(fx.clip.rotations[f * n:][:n], sc.saved)
	copy(fx.offsets[f * parts:][:parts], sc.keep_offset)
}

// The round's pushes added to the goals: each scaled by how little of the
// round's changes together reach its frame's fitted value (the fit holds a
// goal against its neighbours and against none), so the pushes reach the
// frames, without pushing past where neighbours pushing alike take them.
@(private = "file")
fit_push :: proc(fx: ^Fixer, fit: ^Fit) {
	frames, n, parts := fx.clip.frames, fx.clip.bone_count, len(fx.body.parts)
	options := fx.options
	time_fit_factor(&fit.band, fit.weight)
	for &b, i in fit.b {
		f := ((i - fit.pad) % frames + frames) % frames
		b = fit.pushing[f] ? fit.weight[f] : 0
	}
	time_fit_solve(&fit.band)
	for f in 0 ..< frames {
		if !fit.pushing[f] {
			continue
		}
		gain := 1 / clamp(fit.x[f + fit.pad], 1 / GAIN_MOST, 1)
		for i in 0 ..< n {
			goal := &fit.goal_turns[f * n + i]
			if fit.placed[i] {
				// The leg solve turns the hips and knees as the pushes left
				// them: their goals from what it left, and the push.
				goal^ = correction(fx, f, i) + fit.push_turns[f * n + i]
			} else {
				goal^ += fit.push_turns[f * n + i] * gain
			}
			if limit, l := joint_cap(fx.kin.kind[i], 2, options), linalg.length(goal^); l > limit {
				goal^ *= limit / l
			}
		}
		for p in 0 ..< parts {
			fit.goal_offsets[f * parts + p] += fit.push_offsets[f * parts + p] * gain
		}
	}
}

// Notes each foot's rise on frame f (offsets, its parts') before a push.
@(private = "file")
fit_before :: proc(fx: ^Fixer, fit: ^Fit, f: int, offsets: [][3]f32) {
	parts := len(offsets)
	for o, p in offsets {
		fit.start[f * parts + p] = linalg.dot(o, fx.body.up)
	}
}

// Notes the rise each held foot's solve or push asked for on frame f
// (offsets, its parts' after it): only where it raised the foot, since one
// pushed from the fit keeps the fit's rise, and that taken as asked for would
// spread a little further each round.
@(private = "file")
fit_need :: proc(fx: ^Fixer, fit: ^Fit, f: int, offsets: [][3]f32) {
	parts := len(offsets)
	for o, p in offsets {
		if rise := linalg.dot(o, fx.body.up); rise > fit.start[f * parts + p] + 1e-6 * fx.body.height {
			fit.need[f * parts + p] = max(fit.need[f * parts + p], rise)
		}
	}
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
	// one before, cut short enough (at most RUN frames) that there are about
	// RUNS of them: their length depends on the frames to solve alone, so
	// the result does not change with the threads.
	run := clamp(len(frames) / RUNS, 1, RUN)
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
	// A check is cheap: a thread pays off for it from CHECK_RUN frames.
	threads := max(fx.options.threads, 0)
	workers := solve ? min(threads, len(runs) - 1) : min(threads, len(frames) / CHECK_RUN)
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

// Frames a check gives each thread at least.
@(private = "file")
CHECK_RUN :: 16

// Frames a worker solves in a row, each from its neighbour's result.
@(private = "file")
RUN :: 16
// About how many runs a solve is cut into: enough for every thread of a
// large machine to get several.
@(private = "file")
RUNS :: 16

// Whether a clip plays round, as the preview plays it: its last pose within
// ROUND_DEGREES of its first on every bone (travel aside); of a clip, or of
// its frame-major local poses (frames of them).
plays_round :: proc {
	plays_round_poses,
	plays_round_clip,
}

plays_round_clip :: proc(skeleton: Skeleton, clip: Clip) -> bool {
	degrees, _ := loop_seam(skeleton, clip, -1, {}, true)
	return clip.frames >= 3 && degrees <= ROUND_DEGREES
}

plays_round_poses :: proc(skeleton: Skeleton, poses: []Transform, frames: int) -> bool {
	n := len(skeleton.bones)
	if frames < 3 || len(poses) < frames * n {
		return false
	}
	last := (frames - 1) * n
	for i in 0 ..< n {
		if rotation_degrees(poses[i].rotation, poses[last + i].rotation) > ROUND_DEGREES {
			return false
		}
	}
	return true
}

// How far a clip's last pose may be from its first, per bone, to play round.
ROUND_DEGREES :: 20

// The share of a frame's whole push kept past the least that keeps it clean.
@(private = "file")
SHRINK_MARGIN :: f32(0.2)

@(private = "file")
fix_worker :: proc(fx: ^Fixer) {
	// Scratch from this thread's own temp allocator, its hits and pushes on
	// the heap.
	sc := fix_scratch_make(fx.body, context.temp_allocator)
	defer fix_scratch_free(&sc)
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
				hands := frame_hands(fx.contacts.hands, f, len(fx.body.parts))
				body_penetrations(fx.body^, &sc.pose, fx.check, &sc.hits, hands)
				if len(sc.hits) == 0 {
					fx.clean[f] = contacts_kept(fx, &sc, f)
				} else {
					fx.clean[f] = fx.swivel && swivel_frame(fx, &sc, f, hands)
				}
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

// The leg solve's knee pole can pull a thigh back into its neighbour.
// Swivel about the line from hip to ankle (or shoulder to wrist), undoing
// the turn at the far end: both the end's position and rotation stay put.
// Turn towards increasing separation at the deepest sample, accepting only
// a fully clean pose. Opposite swivels on adjacent frames together must fit
// within one envelope step.
@(private = "file")
swivel_frame :: proc(fx: ^Fixer, sc: ^Fix_Scratch, f: int, hands: []f32) -> bool {
	body, world := fx.body, sc.pose.world
	hit := sc.hits[0]
	for h in sc.hits[1:] {
		if h.depth > hit.depth {
			hit = h
		}
	}
	Turn :: struct {
		bone: int,
		axis: [3]f32,
	}
	turns: [4]Turn
	count := 0
	for seg, side in ([2]int{int(body.bone_segment[body.sample_bone[hit.sample]]), hit.segment}) {
		if seg < 0 {
			continue
		}
		s := &body.segments[seg]
		chain := &body.parts[s.part]
		a := chain.attach_link
		if (chain.role != .Leg && chain.role != .Arm) || s.link < a || s.link >= a + 2 || len(chain.bones) <= a + 2 {
			continue
		}
		first, last := chain.bones[a], chain.bones[a + 2]
		if !is_ancestor(body.skeleton, first, last) {
			continue
		}
		p := world[first].translation
		axis := unit_or(world[last].translation - p, {})
		normal := side == 0 ? hit.out : -hit.out
		speed := linalg.dot(axis, linalg.cross(sc.pose.samples[hit.sample] - p, normal))
		if abs(speed) <= body.height * 1e-6 {
			continue
		}
		if speed < 0 {
			axis = -axis
		}
		turns[count] = {first, model.rotate(conj(world[first].rotation), axis)}
		turns[count + 1] = {last, model.rotate(conj(world[last].rotation), -axis)}
		count += 2
	}
	if count == 0 {
		return false
	}
	frame_local(body.skeleton, fx.clip^, f, sc.local)
	base := f * fx.clip.bone_count
	limit := min(fx.options.step, (ENVELOPE_RATE - ENVELOPE_SLACK) * 0.5) * math.RAD_PER_DEG
	for scale in ([3]f32{0.25, 0.5, 1}) {
		for t in turns[:count] {
			i := base + t.bone
			q := linalg.normalize(fx.clip.rotations[i] * linalg.quaternion_angle_axis_f32(scale * limit, t.axis))
			if fx.kin.kind[t.bone] != .Foot && rotation_degrees(q, fx.input[i].rotation) > fx.options.limb_turn {
				return false
			}
			sc.local[t.bone].rotation = q
		}
		forward(body.skeleton, sc.local, world)
		body_pose_update(body^, &sc.pose)
		body_penetrations(body^, &sc.pose, fx.check, &sc.hits, hands)
		if len(sc.hits) == 0 && contacts_kept(fx, sc, f) {
			for t in turns[:count] {
				fx.clip.rotations[base + t.bone] = sc.local[t.bone].rotation
			}
			return true
		}
	}
	return false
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
	sc.frame = f
	sc.input = fx.input[f * n:][:n]
	frame_contacts(fx, sc, f)
	frame_held(fx, sc, f)
	frame_local(skeleton, fx.clip^, f, sc.local)
	copy(sc.start, sc.local)
	forward(skeleton, sc.local, sc.world)
	forward(skeleton, sc.input, sc.input_world)
	parts := len(body.parts)
	for &o, p in sc.offset {
		o = fx.offsets[(warm ? f - 1 : f) * parts + p]
		if sc.held[p] {
			// Its own rise, not a neighbour's: one carried from frame to
			// frame only grows, and a foot planted near a straight knee
			// bends the knee far for a little rise.
			own := fx.offsets[f * parts + p]
			o = body.up * linalg.dot(own, body.up)
		}
		sc.start_offset[p] = o
	}
	// A neighbour's correction moves the legs off this frame's feet.
	if warm {
		for leg in fx.kin.legs {
			leg_solve(body, sc, leg)
		}
		copy(sc.start, sc.local)
	}
	within, floor, clearance := fix_bounds(fx)
	h := body.height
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
	// A frame its held feet leave penetrating (legs crossing where both are
	// planted) is solved again with them free, and lets them go when that
	// penetrates less: penetration comes first, a planted foot is a goal.
	if best_fail > 0 && slice.contains(sc.held, true) {
		copy(sc.keep, sc.best)
		copy(sc.keep_offset, sc.best_offset)
		copy(sc.local, sc.best)
		copy(sc.offset, sc.best_offset)
		forward(skeleton, sc.local, sc.world)
		copy(sc.was_held, sc.held)
		slice.fill(sc.held, false)
		if fail, lost, rest := fix_stages(fx, sc, within, floor); fail < best_fail {
			best_fail, best_lost, best_rest = fail, lost, rest
			for was, p in sc.was_held {
				if was {
					fx.planted[f * parts + p] = 0
				}
			}
		} else {
			copy(sc.best, sc.keep)
			copy(sc.best_offset, sc.keep_offset)
			copy(sc.held, sc.was_held)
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
		// A share of the whole push past the least that is clean: a frame at
		// the very edge of clean fails again with the smallest change, and the
		// fit through its neighbours is one.
		if t := min(hi + SHRINK_MARGIN, 1); t < 1 {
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
			copy(sc.best, sc.local)
			copy(sc.best_offset, sc.offset)
		}
	}
	copy(fx.offsets[f * len(body.parts):][:len(body.parts)], sc.best_offset)
	write_local(fx.clip, f, sc.best)
	return best_fail == 0 && best_lost == 0
}

// How deep samples are pushed to (within, negative: that deep) and how far
// under the ground (floor, -1 for no ground), and the clearance that leaves
// inside the check's tolerance.
@(private = "file")
fix_bounds :: proc(fx: ^Fixer) -> (within, floor, clearance: f32) {
	options, check := fx.options, fx.check
	h := fx.body.height
	clearance = min(options.clearance, check.tolerance * 0.9)
	within = -(check.tolerance - clearance) * h
	floor = -1
	if check.ground && options.ground {
		floor = max(check.ground_tolerance - clearance, 0) * h
	}
	return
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
	hands := frame_hands(fx.contacts.hands, sc.frame, len(body.parts))
	body_contacts(body^, &sc.pose, within, floor, fx.check.limb_limb, &sc.hits, hands)
	tolerance := fx.check.tolerance * body.height
	ground_tolerance := fx.check.ground_tolerance * body.height
	for hit in sc.hits {
		limit := hit.inside == PART_GROUND ? ground_tolerance : tolerance
		limit *= hand_allowance(body^, hands, int(body.bone_segment[body.sample_bone[hit.sample]]), int(hit.inside))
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
			press := fx.press * hand_allowance(body^, hands, int(c.a), b)
			wanted := -press + loose * fx.fade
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
		if fx.loose && c.weight < 1 {
			continue
		}
		gap, _, _, segment, _ := contact_nearest(fx.body^, &sc.pose, c, reach)
		if segment >= 0 && gap > fx.keep + (1 - c.weight) * fx.fade {
			return false
		}
	}
	return true
}

// The pushes of the current hits and pulls turned into joint turns (in
// sc.omega, model space; elbows and knees about their bend) and feet moved
// (in sc.offset). A pair of segments is pushed apart along the side it keeps
// where it has one. True when the hips turned.
@(private = "file")
fix_turns :: proc(fx: ^Fixer, sc: ^Fix_Scratch, stage: int, within, floor, gain: f32) -> (root_moved: bool) {
	body := fx.body
	kin := fx.kin
	h := body.height
	extra := 0.0005 * h
	// The pushes, one per pair of segments: the deepest sample's excess.
	clear(&sc.groups)
	hands := frame_hands(fx.contacts.hands, sc.frame, len(body.parts))
	for hit in sc.hits {
		a := int(body.bone_segment[body.sample_bone[hit.sample]])
		if a < 0 {
			continue
		}
		b := hit.inside == PART_GROUND ? -1 : hit.segment
		limit := within * hand_allowance(body^, hands, a, int(hit.inside))
		excess := (hit.inside == PART_GROUND ? hit.depth - floor : hit.depth + limit) + extra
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
			// Parts touching on the source keep to their surface only where
			// an arm can give way: legs touching (thighs brushing in a walk)
			// are pushed apart like any two, to the surface they touch at.
			contact := b >= 0 && in_contact(sc.touching, int(hit.part), int(hit.inside)) && part_yield(body, int(hit.part), true) + part_yield(body, int(hit.inside), true) > 0
			append(&sc.groups, Push_Group{a, b, int(hit.part), int(hit.inside), excess, sc.pose.samples[hit.sample], hit.out, contact})
		}
	}

	for &w in sc.omega {
		w = {}
	}
	for &p in sc.peak {
		p = 0
	}
	for g in sc.groups {
		direction := g.out
		// Parts touching on the source part along the normal where they
		// meet, staying in contact; others along the line between their axes.
		if g.b >= 0 && !g.contact {
			// The line between the two bone axes where they come closest: the
			// way one capsule leaves the other, the same for every sample of
			// the pair, on the side the pair keeps where it keeps one.
			side, kept := side_of(fx, g.a, g.b, sc.frame)
			pa, pb, da, db := axes_closest(body, sc.world, g.a, g.b)
			if d := pa - pb; linalg.length2(d) > (0.01 * h) * (0.01 * h) {
				direction = linalg.normalize(d)
			} else if across := linalg.cross(da, db); linalg.length2(across) > 0.01 * linalg.length2(da) * linalg.length2(db) {
				// The axes cross: apart along their common normal, on the
				// side the deepest sample is already leaving by.
				direction = linalg.normalize(across)
				if linalg.dot(direction, kept ? side : g.out) < 0 {
					direction = -direction
				}
			} else if kept {
				direction = side
			}
			if kept && linalg.dot(direction, side) < -0.3 {
				direction = -direction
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
	return
}

// One iteration: fix_turns' turns applied, at most a step and at most each
// joint's cap from the input, the legs put back on their feet.
@(private = "file")
fix_step :: proc(fx: ^Fixer, sc: ^Fix_Scratch, stage: int, within, floor, gain: f32) {
	body := fx.body
	kin := fx.kin
	skeleton := body.skeleton
	n := len(skeleton.bones)
	options := fx.options
	copy(sc.step_offset, sc.offset)
	root_moved := fix_turns(fx, sc, stage, within, floor, gain)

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
	side_weight :: proc(kin: ^Kinematics, bone, top: int, stage: int, hips, held: bool) -> (sum: f32, foot: bool) {
		if bone < 0 {
			return
		}
		if kin.kind[bone] == .Foot && !held {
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
	// A held foot is pushed by the ground alone (up, by its offset), the
	// rest of what reaches it taken by its leg's joints.
	held_a := g.part_a > 0 && sc.held[g.part_a] && g.b >= 0
	held_b := g.part_b > 0 && sc.held[g.part_b]
	sum_a, foot_a := side_weight(kin, bone_a, top, stage, hips && b_leg && !a_leg, held_a)
	sum_b, foot_b := side_weight(kin, bone_b, top, stage, hips && a_leg && !b_leg, held_b)
	// An arm against a leg: the arm alone gives way, the legs keep the gait.
	arm_leg := (a_leg && g.part_b > 0 && !b_leg) || (b_leg && g.part_a > 0 && !a_leg)
	ya := sum_a > 0 && !(arm_leg && a_leg) ? part_yield(body, g.part_a, g.contact) : 0
	yb := sum_b > 0 && !(arm_leg && b_leg) ? part_yield(body, g.part_b, g.contact) : 0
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
		// alone cannot free moves its foot too, unless it is held planted.
		if foot || (stage >= feet_free && part > 0 && body.parts[part].role == .Leg && !sc.held[part]) {
			if part > 0 && part < len(sc.offset) {
				move := foot ? push : push * 0.5
				if sc.held[part] {
					move = body.up * linalg.dot(move, body.up)
				}
				o := sc.offset[part] + move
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

// The solve over time of step 5's corrections: per frame, how hard it holds
// to the goal (0 where there is none), the goals and the fitted values (each
// bone's turn as a rotation vector, each leg's foot offset), and the banded
// system's factors.
@(private = "file")
Fit :: struct {
	weight:  []f32,
	// The weights for a leg whose foot is held planted on some frames.
	held:    []f32,
	// A held foot's rise per frame, and the frames it is eased over; the
	// most each frame's solves and pushes asked of each foot, and its rise
	// before the last (frame-major): the rise is eased from those, not from
	// the last fit's, which would spread it a little further each round.
	rise:    []f32,
	need:    []f32,
	start:   []f32,
	blend:   int,
	goal_turns:   [][3]f32,
	goal_offsets: [][3]f32,
	turns:        [][3]f32,
	offsets:      [][3]f32,
	// The fitted corrections of the round before.
	last_turns:   [][3]f32,
	// The banded fit through the weights (its change and acceleration
	// penalties, the pull to no correction that fades it out away from the
	// goals, the frames carried round the seam), and through a held leg's.
	using band: Time_Fit,
	held_band:  Time_Fit,
	// Per leg: its thigh's and shin's length, and per frame (leg-major) the
	// way from its hip to its ankle in the input.
	thigh, shin: []f32,
	reach:       [][3]f32,
	most:        []f32,
	// Bones with any goal, and those the leg solve places.
	moved:      []bool,
	placed:     []bool,
	// Per frame in the rounds: whether it fails the check, and whether it
	// presses in past the clearance (or opens on a source contact), with the
	// push that takes it out (each bone's turn, each foot's offset).
	failing:      []bool,
	pushing:      []bool,
	push_turns:   [][3]f32,
	push_offsets: [][3]f32,
	// One per thread of the rounds' frames.
	scratch:    []Fix_Scratch,
}

@(private = "file")
fit_make :: proc(fx: ^Fixer, length: f32, loop: bool, allocator := context.allocator) -> (fit: Fit) {
	context.allocator = allocator
	frames, n, parts := fx.clip.frames, len(fx.body.skeleton.bones), len(fx.body.parts)
	fit.weight = make([]f32, frames)
	fit.held = make([]f32, frames)
	fit.rise = make([]f32, frames)
	fit.need = make([]f32, frames * parts)
	fit.start = make([]f32, frames * parts)
	fit.blend = max(int(math.round(length)), 1)
	fit.goal_turns = make([][3]f32, frames * n)
	fit.goal_offsets = make([][3]f32, frames * parts)
	fit.turns = make([][3]f32, frames * n)
	fit.offsets = make([][3]f32, frames * parts)
	fit.last_turns = make([][3]f32, frames * n)
	fit.failing = make([]bool, frames)
	fit.pushing = make([]bool, frames)
	fit.push_turns = make([][3]f32, frames * n)
	fit.push_offsets = make([][3]f32, frames * parts)
	fit.band = time_fit_make(frames, length, loop)
	fit.held_band = time_fit_make(frames, length, loop)
	fit.moved = make([]bool, n)
	fit.placed = make([]bool, n)
	legs := len(fx.kin.legs)
	fit.thigh = make([]f32, legs)
	fit.shin = make([]f32, legs)
	fit.reach = make([][3]f32, legs * frames)
	fit.most = make([]f32, frames)
	world := make([]Transform, n, context.temp_allocator)
	for leg in fx.kin.legs {
		fit.placed[leg.hip], fit.placed[leg.knee], fit.placed[leg.ankle] = true, true, true
	}
	for f in 0 ..< frames {
		forward(fx.body.skeleton, fx.input[f * n:][:n], world)
		for leg, k in fx.kin.legs {
			hip, knee, ankle := world[leg.hip].translation, world[leg.knee].translation, world[leg.ankle].translation
			fit.reach[k * frames + f] = ankle - hip
			if f == 0 {
				fit.thigh[k], fit.shin[k] = linalg.length(knee - hip), linalg.length(ankle - knee)
			}
		}
	}
	fit.scratch = make([]Fix_Scratch, parallel_workers(frames, fx.options.threads, SPACE_TIME_RUN) + 1)
	for &sc in fit.scratch {
		sc = fix_scratch_make(fx.body, allocator)
	}
	return
}

// One round: the fit through the goals of the frames it holds to, written
// over every frame, legs back on their feet. Returns how far it moved any
// bone's fitted correction from the round before (radians).
@(private = "file")
fit_round :: proc(fx: ^Fixer, fit: ^Fit) -> (change: f32) {
	clip, body := fx.clip, fx.body
	frames, n, parts := clip.frames, len(body.skeleton.bones), len(body.parts)
	for &m in fit.moved {
		m = false
	}
	for f in 0 ..< frames {
		if fit.weight[f] <= 0 {
			continue
		}
		for i in 0 ..< n {
			fit.moved[i] ||= linalg.length2(fit.goal_turns[f * n + i]) > 1e-12
		}
	}
	copy(fit.last_turns, fit.turns)
	copy(fit.turns, fit.goal_turns)
	copy(fit.offsets, fit.goal_offsets)
	time_fit_factor(&fit.band, fit.weight)
	// The fitted values replace the goals' copies in place.
	for i in 0 ..< n {
		if fit.moved[i] {
			time_fit_series(&fit.band, fit.weight, fit.turns, n, i)
		}
	}
	for t, k in fit.turns {
		change = max(change, linalg.length(t - fit.last_turns[k]))
	}
	// A foot held planted keeps no offset across the ground (only up out
	// of it): held to none hard there, so the fit eases it in and out
	// around the contact instead.
	held := make([]bool, parts, context.temp_allocator)
	for p in 0 ..< parts {
		if len(fx.planted) != frames * parts {
			break
		}
		for f in 0 ..< frames {
			held[p] ||= fx.planted[f * parts + p] > 0
		}
	}
	up := body.up
	for p in 0 ..< parts {
		if !held[p] {
			time_fit_series(&fit.band, fit.weight, fit.offsets, parts, p)
			continue
		}
		// Its rise out of the ground the most any frame near needs, eased
		// (a rise that follows each frame's need bends a near-straight knee
		// back and forth); what is left held to none where the foot is held.
		for f in 0 ..< frames {
			o := &fit.offsets[f * parts + p]
			fit.rise[f] = fit.need[f * parts + p]
			o^ -= up * linalg.dot(o^, up)
			fit.held[f] = fit.weight[f]
			if fx.planted[f * parts + p] > 0 {
				fit.held[f] = HELD_FIT
				o^ = {}
			}
		}
		rise_ease(fx, fit, p)
		time_fit_factor(&fit.held_band, fit.held)
		time_fit_series(&fit.held_band, fit.held, fit.offsets, parts, p)
		for f in 0 ..< frames {
			fit.offsets[f * parts + p] += up * fit.rise[f]
		}
	}
	// Each frame's fitted pose, on threads.
	Fit_Work :: struct {
		fx:  ^Fixer,
		fit: ^Fit,
	}
	work := Fit_Work{fx, fit}
	parallel_for(frames, len(fit.scratch) - 1, &work, proc(data: rawptr, worker, f: int) {
		w := (^Fit_Work)(data)
		fx, fit := w.fx, w.fit
		clip, body, input := fx.clip, fx.body, fx.input
		n, parts := len(body.skeleton.bones), len(body.parts)
		sc := &fit.scratch[worker]
		base := f * n
		for i in 0 ..< n {
			if !fit.moved[i] {
				clip.rotations[base + i] = input[base + i].rotation
				continue
			}
			v := fit.turns[base + i]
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
	})
	return
}

// A held foot's rise over time (fit.rise, what each frame needs), eased
// as the knee bends for it, not as the foot rises: near straight, a little
// rise bends the knee far, so a rise eased in height still snaps the knee.
// Each frame's rise is at least what it needs.
@(private = "file")
rise_ease :: proc(fx: ^Fixer, fit: ^Fit, part: int) {
	frames := len(fit.rise)
	leg := -1
	for l, k in fx.kin.legs {
		if l.part == part {
			leg = k
		}
	}
	if leg < 0 {
		peak_ease(fit.rise, fit.blend, context.temp_allocator, fit.pad > 0)
		return
	}
	up := fx.body.up
	l1, l2 := fit.thigh[leg], fit.shin[leg]
	bend :: proc(v: [3]f32, l1, l2: f32) -> f32 {
		c := clamp((l1 * l1 + l2 * l2 - linalg.length2(v)) / (2 * l1 * l2), -1, 1)
		return math.PI - math.acos(c)
	}
	reach := fit.reach[leg * frames:][:frames]
	bends := make([]f32, frames, context.temp_allocator)
	for f in 0 ..< frames {
		bends[f] = bend(reach[f] + up * fit.rise[f], l1, l2) - bend(reach[f], l1, l2)
	}
	peak_ease(bends, fit.blend, context.temp_allocator, fit.pad > 0)
	// No frame rises past the most a frame near it needs (within three
	// blends).
	most := fit.most[:frames]
	copy(most, fit.rise)
	peak_hold(most, 3 * fit.blend, fit.pad > 0)
	for f in 0 ..< frames {
		// The least rise, from what the frame needs, that bends the knee
		// as far as the eased bend.
		base := bend(reach[f], l1, l2)
		lo, hi := fit.rise[f], most[f]
		if bend(reach[f] + up * lo, l1, l2) - base >= bends[f] {
			continue
		}
		if hi <= lo || bend(reach[f] + up * hi, l1, l2) - base < bends[f] {
			fit.rise[f] = max(hi, lo)
			continue
		}
		for _ in 0 ..< 24 {
			mid := (lo + hi) * 0.5
			if bend(reach[f] + up * mid, l1, l2) - base >= bends[f] {
				hi = mid
			} else {
				lo = mid
			}
		}
		fit.rise[f] = hi
	}
}

// Values replaced in place by the largest within blend frames (round the
// ends with wrap).
@(private = "file")
peak_hold :: proc(values: []f32, blend: int, wrap: bool) {
	frames := len(values)
	held := make([]f32, frames, context.temp_allocator)
	for f in 0 ..< frames {
		for d in -blend ..= blend {
			g := f + d
			if wrap {
				g = (g % frames + frames) % frames
			} else if g < 0 || g >= frames {
				continue
			}
			held[f] = max(held[f], values[g])
		}
	}
	copy(values, held)
}

// How hard the fit holds a held foot's offset to none.
@(private = "file")
HELD_FIT :: 1024

// A unit quaternion (w >= 0) as its turn's axis times its angle.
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
