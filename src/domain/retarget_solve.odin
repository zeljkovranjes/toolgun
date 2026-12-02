package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

import "../formats/model"

// What steps 3 and 4 share: the two fitted bodies, how their parts pair, and a
// position-based solver over the target's limb joints. The solver moves joint
// positions (each limb's chain bones and a tip past its last bone; the trunk
// and each limb's first joint stay), keeps every bone's length by projection,
// then turns each chain bone to point at its moved child: corrections on the
// clip it is given, never a fresh solve.

// A body point as the solver moves it: on the link from joint a to the next,
// t of the way, plus a fixed offset. a is -1 for a point that cannot move
// (on the trunk), whose position is offset.
Solver_Point :: struct {
	a:      int,
	t:      f32,
	offset: [3]f32,
}

Joint_Solver :: struct {
	// Per part: its first joint (-1 for the trunk) and joint count.
	first:     []int,
	count:     []int,
	positions: [][3]f32,
	start:     [][3]f32,
	inv_mass:  []f32,
	// From each joint to the next in its chain; 0 for the last.
	lengths:   []f32,
	// Each joint's part.
	part:      []i32,
	// The bones from below each joint's bone down to the next joint's
	// (parents first): paths[path_start[j]:path_start[j + 1]].
	paths:      []int,
	path_start: []int,
}

// Both rigs of a retarget, fitted, with their scratch poses.
Contact_Setup :: struct {
	source:      Contact_Body,
	target:      Contact_Body,
	// For each target part, the source part in its place, or -1.
	pairs:       []int,
	// Target height over source height.
	scale:       f32,
	source_pose: Body_Pose,
	target_pose: Body_Pose,
	solver:      Joint_Solver,
	// Each limb's local poses at the current frame, for the rebuild.
	local:       []Transform,
	saved:       []Transform,
	positions:   [][3]f32,
	hits:        [dynamic]Body_Hit,
	// The source's contacts as goals on the target, frame by frame.
	contacts:    Source_Contacts,
	// How hard step 2 holds each target part's foot per frame
	// (planted[frame * len(target.parts) + part]); empty without step 2.
	planted:     []f32,
	// Threads for the work over frames, besides the caller's.
	threads:     int,
}

// Fits both bodies of a job (the target's surface lent to a source without a
// mesh). False when either rig has no trunk.
contact_setup :: proc(job: ^Retarget_Job, options: Body_Options, allocator := context.allocator) -> (setup: Contact_Setup, ok: bool) {
	context.allocator = allocator
	if len(job.target_profile.trunk) == 0 || len(job.source_profile.trunk) == 0 {
		return
	}
	spheres := limb_sphere_count(job.target_profile, options)
	setup.target = body_cached(job.target_bodies, job.target, job.target_profile, job.target_meshes, options, spheres)
	setup.source = body_cached(job.source_bodies, job.source, job.source_profile, job.source_meshes, options, spheres)
	standing_root(&setup.target, job.target_standing)
	standing_root(&setup.source, job.source_standing)
	setup.pairs = pair_parts(setup.target, setup.source)
	if !setup.source.has_mesh {
		setup.source = body_own_surface(setup.source)
		back := pair_parts(setup.source, setup.target, context.temp_allocator)
		body_borrow(&setup.source, setup.target, back)
		body_mark_rest(&setup.source, options)
	}
	setup.scale = setup.target.height / max(setup.source.height, 1e-6)
	setup.source_pose = body_pose_make(setup.source)
	setup.target_pose = body_pose_make(setup.target)
	setup.solver = joint_solver_make(setup.target)
	setup.local = make([]Transform, len(job.target.bones))
	setup.saved = make([]Transform, len(job.target.bones))
	setup.positions = make([][3]f32, len(setup.solver.positions))
	setup.hits = make([dynamic]Body_Hit, 0, 256)
	setup.threads = job.options.check.threads
	if found, cached := job.source_contacts.?; cached {
		setup.contacts = found
	} else if job.scratch.procedure != nil {
		setup.contacts = source_contacts(&setup, job.source_clip, job.source_clip.frames, job.options.source_contacts, job.scratch)
		job.source_contacts = setup.contacts
	} else {
		setup.contacts = source_contacts(&setup, job.source_clip, job.source_clip.frames, job.options.source_contacts)
	}
	if len(job.planted_feet.slots) > 0 {
		parts := len(setup.target.parts)
		setup.planted = make([]f32, job.source_clip.frames * parts)
		for chain, p in setup.target.parts {
			if p == 0 || chain.role != .Leg {
				continue
			}
			for f in 0 ..< job.source_clip.frames {
				setup.planted[f * parts + p] = planted_weight(job.planted_feet, chain.slot, f)
			}
		}
	}
	return setup, true
}

// The root's turn in the standing pose a profile was read in.
@(private = "file")
standing_root :: proc(body: ^Contact_Body, standing: Skeleton) {
	if len(standing.bones) != len(body.skeleton.bones) || len(standing.bones) == 0 {
		return
	}
	world := make([]Transform, len(standing.bones), context.temp_allocator)
	model.rest_world(standing, world)
	body.root_rest = world[body.root].rotation
}

joint_solver_make :: proc(body: Contact_Body, allocator := context.allocator) -> (s: Joint_Solver) {
	context.allocator = allocator
	s.first = make([]int, len(body.parts))
	s.count = make([]int, len(body.parts))
	total := 0
	for chain, p in body.parts {
		if p == 0 {
			s.first[p] = -1
			continue
		}
		s.first[p] = total
		s.count[p] = len(chain.bones) + 1
		total += s.count[p]
	}
	s.positions = make([][3]f32, total)
	s.start = make([][3]f32, total)
	s.inv_mass = make([]f32, total)
	s.lengths = make([]f32, total)
	s.part = make([]i32, total)
	for p in 1 ..< len(body.parts) {
		for k in 0 ..< s.count[p] {
			s.part[s.first[p] + k] = i32(p)
		}
	}
	s.path_start = make([]int, total + 1)
	paths := make([dynamic]int)
	for chain, p in body.parts {
		if p == 0 {
			continue
		}
		for k in 0 ..< s.count[p] {
			s.path_start[s.first[p] + k] = len(paths)
			if k + 1 < len(chain.bones) {
				from := len(paths)
				for b := chain.bones[k + 1]; b >= 0 && b != chain.bones[k]; b = body.skeleton.bones[b].parent {
					append(&paths, b)
				}
				slice.reverse(paths[from:])
			}
		}
	}
	s.path_start[total] = len(paths)
	s.paths = paths[:]
	return
}

// Loads the solver from a posed target: joint positions, lengths, and the
// inverse masses (0 for each limb's first joint and for pinned joints, the
// second joint root_mobility).
joint_solver_load :: proc(s: ^Joint_Solver, body: Contact_Body, world: []Transform, root_mobility: f32) {
	for chain, p in body.parts {
		if p == 0 {
			continue
		}
		first := s.first[p]
		for k in 0 ..< s.count[p] {
			j := first + k
			if k < len(chain.bones) {
				s.positions[j] = world[chain.bones[k]].translation
			} else {
				s.positions[j] = model.transform_point(world[chain.bones[k - 1]], chain.tip)
			}
			s.inv_mass[j] = k == 0 ? 0 : (k == 1 ? root_mobility : 1)
		}
		for k in 0 ..< s.count[p] {
			j := first + k
			s.lengths[j] = k + 1 < s.count[p] ? linalg.length(s.positions[j + 1] - s.positions[j]) : 0
		}
	}
	copy(s.start, s.positions)
}

// Holds joints from chain index k of a part to its tip.
joint_solver_pin :: proc(s: ^Joint_Solver, part, k: int) {
	for i in max(k, 0) ..< s.count[part] {
		s.inv_mass[s.first[part] + i] = 0
	}
}

// Where a body point sits on the solver's links, from the posed target.
solver_point :: proc(s: Joint_Solver, body: Contact_Body, world: []Transform, bone: int, local: [3]f32) -> Solver_Point {
	at := model.transform_point(world[bone], local)
	seg := body.bone_segment[bone]
	if seg < 0 || body.segments[seg].part <= 0 {
		return {a = -1, offset = at}
	}
	part := body.segments[seg].part
	a := s.first[part] + body.segments[seg].link
	p0, p1 := s.positions[a], s.positions[a + 1]
	d := p1 - p0
	l2 := linalg.dot(d, d)
	t := l2 > 0 ? clamp(linalg.dot(at - p0, d) / l2, 0, 1) : 0
	return {a = a, t = t, offset = at - (p0 + d * t)}
}

solver_position :: #force_inline proc(s: Joint_Solver, p: Solver_Point) -> [3]f32 {
	if p.a < 0 {
		return p.offset
	}
	return math.lerp(s.positions[p.a], s.positions[p.a + 1], p.t) + p.offset
}

// How much a point moves for a unit push, summed over its joints.
@(private = "file")
point_weight :: #force_inline proc(s: Joint_Solver, p: Solver_Point) -> f32 {
	if p.a < 0 {
		return 0
	}
	u := 1 - p.t
	return u * u * s.inv_mass[p.a] + p.t * p.t * s.inv_mass[p.a + 1]
}

@(private = "file")
point_move :: #force_inline proc(s: ^Joint_Solver, p: Solver_Point, delta: [3]f32) {
	if p.a < 0 {
		return
	}
	s.positions[p.a] += delta * ((1 - p.t) * s.inv_mass[p.a])
	s.positions[p.a + 1] += delta * (p.t * s.inv_mass[p.a + 1])
}

// Moves a point by delta (times stiffness, 0..1) as far as its joints let it.
solver_push :: proc(s: ^Joint_Solver, p: Solver_Point, delta: [3]f32, stiffness: f32) {
	w := point_weight(s^, p)
	if w <= 1e-9 {
		return
	}
	point_move(s, p, delta * (stiffness / w))
}

// Changes b - a by delta (times stiffness), shared by how free each point is.
solver_push_pair :: proc(s: ^Joint_Solver, a, b: Solver_Point, delta: [3]f32, stiffness: f32) {
	w := point_weight(s^, a) + point_weight(s^, b)
	if w <= 1e-9 {
		return
	}
	k := stiffness / w
	point_move(s, a, -delta * k)
	point_move(s, b, delta * k)
}

// Restores every link's length (one projection sweep).
solver_lengths :: proc(s: ^Joint_Solver) {
	for p in 1 ..< len(s.first) {
		first := s.first[p]
		for k in 0 ..< s.count[p] - 1 {
			i, j := first + k, first + k + 1
			wi, wj := s.inv_mass[i], s.inv_mass[j]
			if wi + wj <= 0 {
				continue
			}
			d := s.positions[j] - s.positions[i]
			l := linalg.length(d)
			if l < 1e-9 {
				continue
			}
			c := (l - s.lengths[i]) / (l * (wi + wj))
			s.positions[i] += d * (c * wi)
			s.positions[j] -= d * (c * wj)
		}
	}
}

// Turns each limb's chain bones so each child (and the tip) lies towards its
// joint in positions; bone lengths stay as they are. world (from local) is
// updated; the clip's frame gets the new local rotations.
solver_rebuild :: proc(body: Contact_Body, positions: [][3]f32, s: Joint_Solver, world, local: []Transform, clip: ^Clip, frame: int) {
	bones := body.skeleton.bones
	for chain, p in body.parts {
		if p == 0 {
			continue
		}
		first := s.first[p]
		// A leg's foot keeps its turn in the world (it stays planted) and a
		// limb's last bone its turn on its parent: swung to point at a moved
		// tip a few centimetres off, a toe or hand would flip.
		feet: [8]quaternion128
		for k in 0 ..< min(len(chain.bones), len(feet)) {
			feet[k] = world[chain.bones[k]].rotation
		}
		a := chain.attach_link
		leg := chain.role == .Leg && len(chain.bones) >= a + 3 && a + 3 <= len(feet)
		ankle: [3]f32
		if leg {
			ankle = world[chain.bones[a + 2]].translation
		}
		for b, k in chain.bones {
			parent := bones[b].parent
			if leg && k >= a + 2 {
				break
			}
			// A clavicle keeps its turn: swung towards a shoulder joint the
			// solve moved (a hand pulled to the thigh), it droops.
			if k + 1 == len(chain.bones) || (chain.role == .Arm && k < a) {
				continue
			}
			current: [3]f32
			if k + 1 < len(chain.bones) {
				current = world[chain.bones[k + 1]].translation
			} else {
				current = model.transform_point(world[b], chain.tip)
			}
			origin := world[b].translation
			from := current - origin
			to := positions[first + k + 1] - origin
			if linalg.length2(from) < 1e-12 || linalg.length2(to) < 1e-12 {
				continue
			}
			swing := rotation_between(from, to)
			world[b].rotation = linalg.normalize(swing * world[b].rotation)
			local[b].rotation = parent >= 0 ? linalg.normalize(conj(world[parent].rotation) * world[b].rotation) : world[b].rotation
			// The bones down to the next chain bone follow.
			follow(s, bones, first + k, world, local)
		}
		if leg {
			// The ankle back where it was (the knee where the swings left
			// it), the foot turned as it was: steps 3 and 4 never move a
			// foot step 2 planted.
			hip, knee := chain.bones[a], chain.bones[a + 1]
			h, kp := world[hip].translation, world[knee].translation
			l1 := linalg.length(kp - h)
			l2 := linalg.length(world[chain.bones[a + 2]].translation - kp)
			to := ankle - h
			reach := linalg.length(to)
			if l1 > 1e-6 && l2 > 1e-6 && reach > 1e-6 {
				along := to / reach
				d := clamp(reach, abs(l1 - l2) + 1e-4 * (l1 + l2), (l1 + l2) * 0.9999)
				bend := (kp - h) - along * linalg.dot(kp - h, along)
				if linalg.length2(bend) > 1e-12 * l1 * l1 {
					bend = linalg.normalize(bend)
					x := (l1 * l1 - l2 * l2 + d * d) / (2 * d)
					new_knee := h + along * x + bend * math.sqrt(max(l1 * l1 - x * x, 0))
					turn_toward(bones, world, local, hip, kp - h, new_knee - h)
					follow(s, bones, first + a, world, local)
					follow(s, bones, first + a + 1, world, local)
					c := world[knee].translation
					turn_toward(bones, world, local, knee, world[chain.bones[a + 2]].translation - c, h + along * d - c)
					follow(s, bones, first + a + 1, world, local)
				}
			}
			for k in a + 2 ..< len(chain.bones) {
				b := chain.bones[k]
				parent := bones[b].parent
				world[b].rotation = feet[k]
				local[b].rotation = parent >= 0 ? linalg.normalize(conj(world[parent].rotation) * feet[k]) : feet[k]
				follow(s, bones, first + k, world, local)
			}
		}
		base := frame * clip.bone_count
		for b in chain.bones {
			if b < clip.bone_count {
				clip.rotations[base + b] = local[b].rotation
			}
		}
	}
}

// The bones from a chain link down to the next chain bone, posed again.
@(private = "file")
follow :: proc(s: Joint_Solver, bones: []model.Bone, link: int, world, local: []Transform) {
	for i in s.paths[s.path_start[link]:s.path_start[link + 1]] {
		world[i] = model.transform_mul(world[bones[i].parent], local[i])
	}
}

// Turns a bone in model space so from points along to.
@(private = "file")
turn_toward :: proc(bones: []model.Bone, world, local: []Transform, b: int, from, to: [3]f32) {
	if linalg.length2(from) < 1e-12 || linalg.length2(to) < 1e-12 {
		return
	}
	world[b].rotation = linalg.normalize(rotation_between(from, to) * world[b].rotation)
	parent := bones[b].parent
	local[b].rotation = parent >= 0 ? linalg.normalize(conj(world[parent].rotation) * world[b].rotation) : world[b].rotation
}

// The shortest turn taking direction from onto direction to.
rotation_between :: proc(from, to: [3]f32) -> quaternion128 {
	a := linalg.normalize(from)
	b := linalg.normalize(to)
	d := linalg.dot(a, b)
	if d > 0.999999 {
		return 1
	}
	if d < -0.999999 {
		axis := linalg.cross(a, [3]f32{1, 0, 0})
		if linalg.length2(axis) < 1e-6 {
			axis = linalg.cross(a, [3]f32{0, 1, 0})
		}
		return linalg.quaternion_angle_axis_f32(math.PI, linalg.normalize(axis))
	}
	c := linalg.cross(a, b)
	q := quaternion(w = 1 + d, x = c.x, y = c.y, z = c.z)
	return linalg.normalize(q)
}

// Local poses of a clip's frame (rest for bones past the clip).
frame_local :: proc(skeleton: Skeleton, clip: Clip, frame: int, local: []Transform) {
	base := frame * clip.bone_count
	for bone, i in skeleton.bones {
		if i < clip.bone_count {
			local[i] = {clip.translations[base + i], clip.rotations[base + i], clip.scales[base + i]}
		} else {
			local[i] = bone.rest
		}
	}
}

// A body's left, up and forward at a pose.
Body_Axes :: struct {
	left, up, forward: [3]f32,
}

body_axes :: proc(body: Contact_Body, world: []Transform) -> Body_Axes {
	turn := body_turn(body, world)
	return {model.rotate(turn, body.left), model.rotate(turn, body.up), model.rotate(turn, body.forward)}
}

// A vector of the source at a frame carried into the target: the same
// left/up/forward components in each body's frame, scaled by the heights.
carry_vector :: #force_inline proc(scale: f32, source, target: Body_Axes, v: [3]f32) -> [3]f32 {
	c := [3]f32{linalg.dot(v, source.left), linalg.dot(v, source.up), linalg.dot(v, source.forward)} * scale
	return target.left * c.x + target.up * c.y + target.forward * c.z
}

// A least-squares fit over time of per-frame values (one series at a time):
// held to goals by a weight per frame, pulled a little towards none (mu),
// and penalized for their change (velocity) and acceleration (lambda) over
// frames, round the seam when the clip plays round.
Time_Fit :: struct {
	velocity, lambda, mu: f32,
	// Frames carried round from the other end on each side when the clip
	// plays round (0 when it does not): the fit runs over them too, so the
	// values meet across the seam.
	pad:                  int,
	// LDL^T of the pentadiagonal system: d, and the two subdiagonals of L;
	// the weights it was factored for.
	d, m1, m2:            []f32,
	factored:             []f32,
	ready:                bool,
	// Right-hand side and solution of one series.
	b, x:                 []f32,
}

// A fit over frames with a time scale of length frames: the penalties
// smooth over about as many, and a value fades to none over about twice as
// many away from its goals.
time_fit_make :: proc(frames: int, length: f32, loop: bool, allocator := context.allocator) -> (t: Time_Fit) {
	context.allocator = allocator
	l2 := length * length
	t.velocity = l2
	t.lambda = l2 * l2
	t.mu = 1.0 / 16
	if loop {
		t.pad = min(frames, max(12, 4 * max(int(math.round(length)), 1)))
	}
	size := frames + 2 * t.pad
	t.d = make([]f32, size)
	t.m1 = make([]f32, size)
	t.m2 = make([]f32, size)
	t.b = make([]f32, size)
	t.x = make([]f32, size)
	t.factored = make([]f32, frames)
	return
}

// Factors (W + velocity D1^T D1 + lambda D2^T D2 + mu I), W the weights per
// frame and D1, D2 the first and second difference over frames, as L D L^T
// with L unit lower triangular of bandwidth 2; kept while the weights stay.
time_fit_factor :: proc(t: ^Time_Fit, weight: []f32) {
	source := len(t.factored)
	if t.ready && slice.equal(t.factored, weight[:source]) {
		return
	}
	copy(t.factored, weight[:source])
	t.ready = true
	// The bands of the matrix: a0 the diagonal, a1 and a2 the first and
	// second off it (in d, m1, m2 until factored), over the frames and those
	// carried round on either side.
	a0, a1, a2 := t.d, t.m1, t.m2
	frames := source + 2 * t.pad
	for i in 0 ..< frames {
		a0[i], a1[i], a2[i] = weight[((i - t.pad) % source + source) % source] + t.mu, 0, 0
	}
	coefficients := [3]f32{1, -2, 1}
	for r in 0 ..< frames - 2 {
		for i in 0 ..< 3 {
			a0[r + i] += t.lambda * coefficients[i] * coefficients[i]
			if i < 2 {
				a1[r + i] += t.lambda * coefficients[i] * coefficients[i + 1]
			}
		}
		a2[r] += t.lambda * coefficients[0] * coefficients[2]
	}
	for r in 0 ..< frames - 1 {
		a0[r] += t.velocity
		a0[r + 1] += t.velocity
		a1[r] -= t.velocity
	}
	for i in 0 ..< frames {
		d := a0[i]
		if i >= 1 {
			d -= t.m1[i - 1] * t.m1[i - 1] * t.d[i - 1]
		}
		if i >= 2 {
			d -= t.m2[i - 2] * t.m2[i - 2] * t.d[i - 2]
		}
		// a1[i] and a2[i] are still the matrix's: m1[i] and m2[i] are only
		// written below.
		below1 := a1[i]
		below2 := a2[i]
		if i >= 1 {
			below1 -= t.m2[i - 1] * t.m1[i - 1] * t.d[i - 1]
		}
		t.d[i] = d
		t.m1[i] = below1 / d
		t.m2[i] = below2 / d
	}
}

// Solves the factored system for t.b into t.x.
time_fit_solve :: proc(t: ^Time_Fit) {
	x := t.x
	frames := len(x)
	for i in 0 ..< frames {
		y := t.b[i]
		if i >= 1 {
			y -= t.m1[i - 1] * x[i - 1]
		}
		if i >= 2 {
			y -= t.m2[i - 2] * x[i - 2]
		}
		x[i] = y
	}
	for i in 0 ..< frames {
		x[i] /= t.d[i]
	}
	for i := frames - 1; i >= 0; i -= 1 {
		if i + 1 < frames {
			x[i] -= t.m1[i] * x[i + 1]
		}
		if i + 2 < frames {
			x[i] -= t.m2[i] * x[i + 2]
		}
	}
}

// One series (values[f * stride + index], frame-major) fitted in place
// through its goals, held by weight (factored for it).
time_fit_series :: proc(t: ^Time_Fit, weight: []f32, values: [][3]f32, stride, index: int) {
	frames := len(t.factored)
	for c in 0 ..< 3 {
		for i in 0 ..< len(t.b) {
			f := ((i - t.pad) % frames + frames) % frames
			t.b[i] = weight[f] > 0 ? weight[f] * values[f * stride + index][c] : 0
		}
		time_fit_solve(t)
		for f in 0 ..< frames {
			values[f * stride + index][c] = t.x[f + t.pad]
		}
	}
}

// Per-frame joint corrections (frame-major) fitted over time, with a time
// scale of length frames (none at 0), round the seam when the clip plays
// round: each joint held to its correction on every frame (none where the
// frame's solve left it alone) and penalized for its change and
// acceleration, as step 5's corrections are.
fit_corrections :: proc(deltas: [][3]f32, frames, joints: int, length: f32, loop: bool) {
	if length <= 0 || frames < 3 {
		return
	}
	t := time_fit_make(frames, length, loop, context.temp_allocator)
	weight := make([]f32, frames, context.temp_allocator)
	slice.fill(weight, CORRECTION_WEIGHT)
	time_fit_factor(&t, weight)
	for j in 0 ..< joints {
		for f in 0 ..< frames {
			if linalg.length2(deltas[f * joints + j]) > 0 {
				time_fit_series(&t, weight, deltas, joints, j)
				break
			}
		}
	}
}

// How hard fit_corrections holds each frame's correction: against the
// pull to none (mu), how little of it the fit gives up.
CORRECTION_WEIGHT :: 4

// The chain index of a leg's contact bone, or -1.
contact_index :: proc(chain: Body_Chain) -> int {
	for b, k in chain.bones {
		if b == chain.contact {
			return k
		}
	}
	return -1
}

// Applies per-frame joint corrections (frame-major, the solver's joints) to
// clip by turning the chain bones. Penetration they cause is step 5's to
// fix: a guard that took a half or a quarter of a frame's correction where
// the whole would add some made the limbs jump between frames. The largest
// correction applied, in skeleton units.
solver_apply :: proc(setup: ^Contact_Setup, clip: ^Clip, deltas: [][3]f32, root_mobility: f32) -> (largest: f32) {
	target := &setup.target
	s := &setup.solver
	tp := &setup.target_pose
	joints := len(s.positions)
	if joints == 0 {
		return
	}
	for f in 0 ..< clip.frames {
		// Frames the solve left alone are not touched.
		moved: f32
		for d in deltas[f * joints:][:joints] {
			moved = max(moved, linalg.length(d))
		}
		if moved <= 1e-6 {
			continue
		}
		body_pose_frame(target^, clip^, f, tp)
		frame_local(target.skeleton, clip^, f, setup.local)
		joint_solver_load(s, target^, tp.world, root_mobility)
		for j in 0 ..< joints {
			setup.positions[j] = s.start[j] + deltas[f * joints + j]
		}
		solver_rebuild(target^, setup.positions, s^, tp.world, setup.local, clip, f)
		largest = max(largest, moved)
	}
	return
}


// The knee and the end of a two-bone limb from hip reaching for goal (bones
// l1 and l2 long), bending towards pole (taken across the hip-to-goal line).
// The reach is soft: within softness (a share of the limb's length) of
// straight the limb straightens gradually and its end falls short of goal,
// so the knee never snaps straight between frames (soft IK).
two_bone_soft :: proc(hip, goal, pole: [3]f32, l1, l2, softness: f32) -> (knee, end: [3]f32) {
	to := goal - hip
	reach := linalg.length(to)
	total := l1 + l2
	if reach < 1e-9 || total < 1e-9 {
		return hip + unit_or(pole, {0, 1, 0}) * l1, goal
	}
	along := to / reach
	d := reach
	soft := softness * total
	if hard := total - soft; soft > 0 && d > hard {
		d = hard + soft * (1 - math.exp(-(d - hard) / soft))
	}
	d = clamp(d, abs(l1 - l2) + 1e-4 * total, total * 0.99999)
	bend := pole - along * linalg.dot(pole, along)
	bend = unit_or(bend, abs(along.y) < 0.9 ? linalg.normalize(linalg.cross(along, [3]f32{0, 1, 0})) : [3]f32{1, 0, 0})
	x := (l1 * l1 - l2 * l2 + d * d) / (2 * d)
	y := math.sqrt(max(l1 * l1 - x * x, 0))
	return hip + along * x + bend * y, hip + along * d
}
