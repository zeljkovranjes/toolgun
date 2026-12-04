package domain

import "core:math"
import "core:math/linalg"
import "core:sync"
import "core:thread"

import "../formats/model"
import "delaunay"

// Part D of two-character retargeting: sustained contact (a hug, a carry, a
// grapple) solved over an interaction mesh (Ho, Komura, Tai 2010; Ho, Wang,
// Komura 2014). Each frame, both characters' joints are one point cloud,
// tetrahedralised (Delaunay) on the source. New joint positions minimise
//
//   laplacian  |L p - L s|^2   each joint's offset from its neighbours'
//              mean kept as on the source mesh: who is near whom
//   bones      |p_a - p_b - e_ab|^2, e_ab of the target's bone length, the
//              length moving from the source's to the target's over the
//              iterations
//   goals      each contact's two joints at their source offset
//   collision  a limb joint out of the other character's torso and head
//   balance    the trunk over the feet as on the source
//   acceleration (weight about 0.2) of the change from the source mesh
//
// with both characters' feet pinned where step 2 put them. Every term is a
// projection with a weight that does not change within a frame, so each
// frame's normal matrix is factored once (Cholesky) and each iteration is
// three back-substitutions. Keyframes are solved first (on threads), the
// frames between interpolated, then each window between two keyframes
// (under 10 frames) refined with the acceleration term, Gauss-Seidel over
// its frames. Joint rotations are rebuilt from the solved positions: each
// bone turned so its children lie where solved, a hand, the head and the
// toes keeping their turn, and the feet re-pinned.

Mesh_Options :: struct {
	laplacian:    f32,
	bones:        f32,
	acceleration: f32,
	goals:        f32,
	collision:    f32,
	balance:      f32,
	// Frames between keyframes (each window between two is one fewer, under
	// 10); iterations per keyframe; Gauss-Seidel sweeps over a window and
	// iterations per frame in each.
	key_spacing:  int,
	iterations:   int,
	sweeps:       int,
	window_iterations: int,
	// Threads solving keyframes and windows (0 for one).
	threads:      int,
	// A frame whose joints the solve moved less than this (a fraction of
	// the height) is left as it was.
	still:        f32,
}

DEFAULT_MESH :: Mesh_Options {
	laplacian    = 1,
	bones        = 10,
	acceleration = 0.2,
	goals        = 1,
	collision    = 4,
	balance      = 0.5,
	key_spacing  = 8,
	iterations   = 12,
	sweeps       = 4,
	window_iterations = 2,
	threads      = 0,
	still        = 0.001,
}

// What the mesh solve did, in A's target units: the mean Laplacian error
// (how far each joint's offset from its neighbours is from the source mesh's)
// and the mean bone-length error, before (the clips as steps 1-2 left them)
// and after; the tetrahedra per frame; keyframes and windows solved.
Mesh_Report :: struct {
	frames:          int,
	keyframes:       int,
	windows:         int,
	joints:          int,
	tetrahedra:      f32,
	laplacian_before: f32,
	laplacian_after: f32,
	length_after:    f32,
	feet_after:      f32,
}

// The mesh's joints: per point its character and bone, which character
// each point is, and the bones between points.
@(private = "file")
Mesh_Layout :: struct {
	side:     []Duo_Side,
	role:     []Role,
	source:   []int,
	target:   []int,
	parent:   []i32,
	pinned:   []bool,
	trunk:    []bool,
	limb:     []bool,
	// Lengths of each point's bone to its parent point on the target.
	length_t: []f32,
	count:    int,
}

@(private = "file")
MESH_ROLES := [?]Role{.Hips, .Spine_1, .Spine_2, .Spine_3, .Neck, .Head, .Clavicle_L, .Upper_Arm_L, .Forearm_L, .Hand_L, .Clavicle_R, .Upper_Arm_R, .Forearm_R, .Hand_R, .Thigh_L, .Calf_L, .Foot_L, .Toe_L, .Thigh_R, .Calf_R, .Foot_R, .Toe_R}

@(private = "file")
mesh_layout :: proc(scene: ^Duo_Scene, allocator := context.allocator) -> (m: Mesh_Layout) {
	total := len(MESH_ROLES) * 2
	m.side = make([]Duo_Side, total, allocator)
	m.role = make([]Role, total, allocator)
	m.source = make([]int, total, allocator)
	m.target = make([]int, total, allocator)
	m.parent = make([]i32, total, allocator)
	m.pinned = make([]bool, total, allocator)
	m.trunk = make([]bool, total, allocator)
	m.limb = make([]bool, total, allocator)
	m.length_t = make([]f32, total, allocator)
	for side in Duo_Side {
		j := &scene.job.slots[side].job
		first := m.count
		// Target bones in skeleton order, so parents come first.
		for role in MESH_ROLES {
			sb, tb := j.source_mapping.bones[role], j.target_mapping.bones[role]
			if sb < 0 || tb < 0 {
				continue
			}
			i := m.count
			m.side[i], m.role[i], m.source[i], m.target[i] = side, role, sb, tb
			#partial switch role {
			case .Foot_L, .Foot_R, .Toe_L, .Toe_R:
				m.pinned[i] = true
			case .Hips, .Spine_1, .Spine_2, .Spine_3, .Neck, .Head:
				m.trunk[i] = true
			case .Upper_Arm_L, .Forearm_L, .Hand_L, .Upper_Arm_R, .Forearm_R, .Hand_R:
				m.limb[i] = true
			}
			m.count += 1
		}
		// Each point's parent: the nearest point above its bone.
		for i in first ..< m.count {
			m.parent[i] = -1
			for b := j.target.bones[m.target[i]].parent; b >= 0 && m.parent[i] < 0; b = j.target.bones[b].parent {
				for k in first ..< m.count {
					if m.target[k] == b {
						m.parent[i] = i32(k)
					}
				}
			}
		}
	}
	return
}

// One worker's buffers, sized for the mesh's points.
@(private = "file")
Mesh_Work :: struct {
	tets:      delaunay.Scratch,
	start:     [dynamic]i32,
	list:      [dynamic]i32,
	edges:     [dynamic]u64,
	delta:     [][3]f64,
	a:         []f64,
	l:         []f64,
	factor:    []f64,
	lt_delta:  [][3]f64,
	rhs:       [][3]f64,
	x:         [][3]f64,
	free:      []int,
	at:        []int,
	weight:    []f64,
	q:         [][3]f64,
	lengths:   []f32,
	tet_count: int,
}

@(private = "file")
work_make :: proc(n: int, allocator := context.allocator) -> (w: Mesh_Work) {
	delaunay.scratch_init(&w.tets, allocator)
	w.start = make([dynamic]i32, allocator)
	w.list = make([dynamic]i32, allocator)
	w.edges = make([dynamic]u64, allocator)
	w.delta = make([][3]f64, n, allocator)
	w.a = make([]f64, n * n, allocator)
	w.l = make([]f64, n * n, allocator)
	w.factor = make([]f64, n * n, allocator)
	w.lt_delta = make([][3]f64, n, allocator)
	w.rhs = make([][3]f64, n, allocator)
	w.x = make([][3]f64, n, allocator)
	w.free = make([]int, n, allocator)
	w.at = make([]int, n, allocator)
	w.weight = make([]f64, n, allocator)
	w.q = make([][3]f64, n, allocator)
	w.lengths = make([]f32, n, allocator)
	return
}

// Everything the frames share: the layout, every frame's source mesh and
// pins and the solved positions (frame-major), all in the shared frame.
@(private = "file")
Mesh_Solve :: struct {
	scene:    ^Duo_Scene,
	layout:   Mesh_Layout,
	options:  Mesh_Options,
	// The contacts' goals (part C's meeting points) and each point's track
	// among its side's (-1 for none).
	goals:    ^Duo_Goals,
	track:    []i32,
	n:        int,
	frames:   int,
	// The source mesh (each character's joints about its placed hips,
	// scaled by its root scale), the clips as steps 1-2 left them, and the
	// solution.
	source:   [][3]f32,
	start:    [][3]f32,
	solved:   [][3]f32,
	keys:     []int,
	next:     int,
	jobs:     int,
	phase:    int,
	tets:     int,
	lock:     sync.Mutex,
}

// Solves the interaction mesh over every frame and writes the clips; goals
// are the contacts' meeting points (positional goals, held softly).
duo_mesh_solve :: proc(scene: ^Duo_Scene, goals: ^Duo_Goals, options: Mesh_Options) -> (report: Mesh_Report) {
	s := new(Mesh_Solve, context.temp_allocator)
	s.scene, s.options, s.goals = scene, options, goals
	s.layout = mesh_layout(scene, context.temp_allocator)
	s.n = s.layout.count
	s.track = make([]i32, s.n, context.temp_allocator)
	for i in 0 ..< s.n {
		s.track[i] = -1
		// The arms' goals only: the trunk's relations are the mesh's own.
		for t, k in goals.tracks[s.layout.side[i]] {
			if t.bone == s.layout.target[i] && (t.kind == .Hand || t.kind == .Elbow) {
				s.track[i] = i32(k)
			}
		}
	}
	s.frames = scene.frames
	report.frames, report.joints = s.frames, s.n
	if s.n < 5 || s.frames == 0 {
		return
	}
	total := s.frames * s.n
	s.source = make([][3]f32, total, context.temp_allocator)
	s.start = make([][3]f32, total, context.temp_allocator)
	s.solved = make([][3]f32, total, context.temp_allocator)
	mesh_points(s)

	// Keyframes: the first, every key_spacing, and the last.
	spacing := clamp(options.key_spacing, 1, 10)
	keys := make([dynamic]int, context.temp_allocator)
	for f := 0; f < s.frames; f += spacing {
		append(&keys, f)
	}
	if keys[len(keys) - 1] != s.frames - 1 {
		append(&keys, s.frames - 1)
	}
	s.keys = keys[:]
	report.keyframes = len(keys)
	report.windows = max(len(keys) - 1, 0)
	report.laplacian_before = mesh_laplacian_error(s, s.start)

	// Keyframes, then the frames between them interpolated, then the windows.
	copy(s.solved, s.start)
	run_parallel(s, 0, len(s.keys))
	for k in 0 ..< len(s.keys) - 1 {
		a, b := s.keys[k], s.keys[k + 1]
		for f in a + 1 ..< b {
			t := f32(f - a) / f32(b - a)
			for i in 0 ..< s.n {
				da := s.solved[a * s.n + i] - s.source[a * s.n + i]
				db := s.solved[b * s.n + i] - s.source[b * s.n + i]
				s.solved[f * s.n + i] = s.source[f * s.n + i] + linalg.lerp(da, db, t)
				if s.layout.pinned[i] {
					s.solved[f * s.n + i] = s.start[f * s.n + i]
				}
			}
		}
	}
	// Windows of one parity at a time: each reads two frames past its ends,
	// which lie in windows of the other parity.
	run_parallel(s, 1, (report.windows + 1) / 2)
	run_parallel(s, 2, report.windows / 2)
	report.tetrahedra = f32(s.tets) / f32(max(s.frames, 1))
	report.laplacian_after = mesh_laplacian_error(s, s.solved)
	mesh_rebuild(s)
	report.length_after, report.feet_after = mesh_errors(s)
	return
}

// Both meshes of every frame in the shared frame: the source's (each
// character's joints about its hips placed in the shared world, scaled by
// its root scale) and the clips' as steps 1-2 left them.
@(private = "file")
mesh_points :: proc(s: ^Mesh_Solve) {
	scene := s.scene
	m := s.layout
	sw, tw: [Duo_Side][]Transform
	for side in Duo_Side {
		j := &scene.job.slots[side].job
		sw[side] = make([]Transform, len(j.source.bones), context.temp_allocator)
		tw[side] = make([]Transform, len(j.target.bones), context.temp_allocator)
	}
	world := scene.world
	for f in 0 ..< s.frames {
		hips: [Duo_Side][3]f32
		for side in Duo_Side {
			j := &scene.job.slots[side].job
			global_pose(j.source, j.source_clip, f, sw[side])
			global_pose(j.target, scene.clips[side], f, tw[side])
			hips[side] = world.source_hips[side] >= 0 ? sw[side][world.source_hips[side]].translation : {}
		}
		placed: [Duo_Side][3]f32
		for side in Duo_Side {
			placed[side] = rotate_by(scene.unturn[side], duo_world_hips(world, side, hips))
		}
		for i in 0 ..< s.n {
			side := m.side[i]
			s.source[f * s.n + i] = placed[side] + (sw[side][m.source[i]].translation - hips[side]) * world.roots[side]
			s.start[f * s.n + i] = rotate_by(scene.unturn[side], tw[side][m.target[i]].translation)
		}
	}
	// Each point's bone length on the target.
	for side in Duo_Side {
		j := &scene.job.slots[side].job
		global_pose(j.target, scene.clips[side], 0, tw[side])
	}
	for i in 0 ..< s.n {
		if p := m.parent[i]; p >= 0 {
			side := m.side[i]
			m.length_t[i] = linalg.length(tw[side][m.target[i]].translation - tw[side][m.target[p]].translation)
		}
	}
}

@(private = "file")
rotate_by :: #force_inline proc(q: quaternion128, v: [3]f32) -> [3]f32 {
	return model.rotate(q, v)
}

// Runs phase 0 (keyframe k), 1 (window 2k) or 2 (window 2k+1) over count
// jobs on the threads.
@(private = "file")
run_parallel :: proc(s: ^Mesh_Solve, phase, count: int) {
	if count <= 0 {
		return
	}
	s.phase, s.jobs, s.next = phase, count, 0
	worker :: proc(s: ^Mesh_Solve) {
		w := work_make(s.n, context.temp_allocator)
		defer delaunay.scratch_destroy(&w.tets)
		tets := 0
		for {
			k := sync.atomic_add(&s.next, 1)
			if k >= s.jobs {
				break
			}
			if s.phase == 0 {
				solve_frame(s, &w, s.keys[k], 0, s.options.iterations, true)
				tets += w.tet_count
			} else {
				window := 2 * k + s.phase - 1
				a, b := s.keys[window], s.keys[window + 1]
				for _ in 0 ..< max(s.options.sweeps, 1) {
					for f in a + 1 ..< b {
						solve_frame(s, &w, f, s.options.acceleration, s.options.window_iterations, false)
					}
				}
				tets += w.tet_count * (b - a - 1)
			}
		}
		sync.mutex_lock(&s.lock)
		s.tets += tets
		sync.mutex_unlock(&s.lock)
	}
	threads := clamp(s.options.threads, 1, 64)
	threads = min(threads, count)
	spawned := make([]^thread.Thread, threads - 1, context.temp_allocator)
	for &t in spawned {
		t = thread.create_and_start_with_poly_data(s, worker)
	}
	worker(s)
	for t in spawned {
		thread.join(t)
		thread.destroy(t)
	}
}

// One frame: its source mesh tetrahedralised, the normal matrix built and
// factored, then the projections and solves iterated. acceleration couples
// it to the frames around (a window's refinement); grow moves the bone
// lengths from the source's to the target's over the iterations.
@(private = "file")
solve_frame :: proc(s: ^Mesh_Solve, w: ^Mesh_Work, f: int, acceleration: f32, iterations: int, grow: bool) {
	n := s.n
	m := s.layout
	o := s.options
	src := s.source[f * n:][:n]
	pins := s.start[f * n:][:n]
	p := s.solved[f * n:][:n]

	// Neighbours on the source mesh (the nearest six where it is flat).
	if delaunay.build(&w.tets, src) {
		delaunay.neighbours(&w.tets, n, &w.start, &w.list, &w.edges)
	} else {
		nearest_neighbours(src, w)
	}
	w.tet_count = len(w.tets.result)
	// The Laplacian L = I - W (uniform weights) and its source coordinates.
	for &x in w.l {
		x = 0
	}
	for i in 0 ..< n {
		w.l[i * n + i] = 1
		count := int(w.start[i + 1] - w.start[i])
		mean: [3]f64
		for k in w.start[i] ..< w.start[i + 1] {
			j := int(w.list[k])
			w.l[i * n + j] -= 1 / f64(count)
			mean += to64(src[j])
		}
		w.delta[i] = count > 0 ? to64(src[i]) - mean / f64(count) : {}
	}

	// Which points take a projection, with what weight, this frame.
	for i in 0 ..< n {
		switch {
		case goal_weight(s, i, f) > 0:
			w.weight[i] = f64(o.goals)
		case m.limb[i]:
			w.weight[i] = f64(o.collision)
		case m.trunk[i]:
			w.weight[i] = f64(o.balance)
		case:
			w.weight[i] = 0
		}
	}

	// A = wl LtL + wb (bone incidence) + diag(weights) + 6 wa I.
	wl, wb, wa := f64(o.laplacian), f64(o.bones), f64(acceleration)
	for i in 0 ..< n {
		for j in 0 ..< n {
			sum: f64
			for k in 0 ..< n {
				sum += w.l[k * n + i] * w.l[k * n + j]
			}
			w.a[i * n + j] = wl * sum
		}
		w.a[i * n + i] += w.weight[i] + 6 * wa + 1e-9
	}
	for i in 0 ..< n {
		if j := m.parent[i]; j >= 0 {
			w.a[i * n + i] += wb
			w.a[int(j) * n + int(j)] += wb
			w.a[i * n + int(j)] -= wb
			w.a[int(j) * n + i] -= wb
		}
	}
	// The free points' block, factored in place (Cholesky).
	free := 0
	for i in 0 ..< n {
		w.at[i] = -1
		if !m.pinned[i] {
			w.free[free], w.at[i] = i, free
			free += 1
		}
	}
	for i in 0 ..< n {
		if m.pinned[i] {
			p[i] = pins[i]
		}
	}
	// L^T delta, the Laplacian's part of every right-hand side.
	for i in 0 ..< n {
		sum: [3]f64
		for k in 0 ..< n {
			sum += w.l[k * n + i] * w.delta[k]
		}
		w.lt_delta[i] = wl * sum
	}
	// A_FF, factored (Cholesky).
	factor := w.factor[:free * free]
	for r in 0 ..< free {
		for c in 0 ..< free {
			factor[r * free + c] = w.a[w.free[r] * n + w.free[c]]
		}
	}
	if !cholesky(factor, free) {
		return
	}

	for it in 0 ..< max(iterations, 1) {
		// Bone lengths: from the source's towards the target's.
		t := grow ? f32(it + 1) / f32(max(iterations, 1)) : 1
		for i in 0 ..< n {
			if j := m.parent[i]; j >= 0 {
				w.lengths[i] = math.lerp(linalg.length(src[i] - src[j]), m.length_t[i], t)
			}
		}
		mesh_project(s, f, p, src, w)
		// rhs = wl Lt delta + bone terms + weights q + 6 wa target.
		for i in 0 ..< n {
			w.rhs[i] = w.lt_delta[i] + w.weight[i] * w.q[i]
		}
		for i in 0 ..< n {
			if j := m.parent[i]; j >= 0 {
				e := to64(linalg.normalize0(p[i] - p[j]) * w.lengths[i])
				w.rhs[i] += wb * e
				w.rhs[int(j)] -= wb * e
			}
		}
		if wa > 0 {
			accel_target(s, f, w.x)
			for i in 0 ..< n {
				w.rhs[i] += 6 * wa * w.x[i]
			}
		}
		// Move the pinned points' columns over, then solve each axis.
		for r in 0 ..< free {
			i := w.free[r]
			b := w.rhs[i]
			for j in 0 ..< n {
				if m.pinned[j] {
					b -= w.a[i * n + j] * to64(p[j])
				}
			}
			w.x[r] = b
		}
		cholesky_solve(factor, free, w.x[:free])
		for r in 0 ..< free {
			p[w.free[r]] = to32(w.x[r])
		}
	}
}

@(private = "file")
to64 :: #force_inline proc(v: [3]f32) -> [3]f64 {
	return {f64(v.x), f64(v.y), f64(v.z)}
}

@(private = "file")
to32 :: #force_inline proc(v: [3]f64) -> [3]f32 {
	return {f32(v.x), f32(v.y), f32(v.z)}
}

// Each point's six nearest, where the points do not span 3D.
@(private = "file")
nearest_neighbours :: proc(points: [][3]f32, w: ^Mesh_Work) {
	n := len(points)
	K :: 6
	resize(&w.start, n + 1)
	clear(&w.list)
	for i in 0 ..< n {
		w.start[i] = i32(len(w.list))
		best: [K]i32
		dist: [K]f32
		count := 0
		for j in 0 ..< n {
			if j == i {
				continue
			}
			d := linalg.length2(points[j] - points[i])
			k := min(count, K - 1)
			if count == K && d >= dist[K - 1] {
				continue
			}
			for k > 0 && dist[k - 1] > d {
				if k < K {
					dist[k], best[k] = dist[k - 1], best[k - 1]
				}
				k -= 1
			}
			dist[k], best[k] = d, i32(j)
			count = min(count + 1, K)
		}
		append(&w.list, ..best[:count])
	}
	w.start[n] = i32(len(w.list))
}

// The mesh point of a character's bone, or -1.
@(private = "file")
point_of :: proc(m: Mesh_Layout, side: Duo_Side, bone: int) -> i32 {
	for i in 0 ..< m.count {
		if m.side[i] == side && m.target[i] == bone {
			return i32(i)
		}
	}
	return -1
}

// How much point i's goal holds at frame f (0 for none).
@(private = "file")
goal_weight :: proc(s: ^Mesh_Solve, i, f: int) -> f32 {
	if k := s.track[i]; k >= 0 {
		return s.goals.tracks[s.layout.side[i]][k].weight[f]
	}
	return 0
}

// The closest point to p on the segment a-b.
@(private = "file")
closest_on :: proc(p, a, b: [3]f32) -> [3]f32 {
	d := b - a
	l := linalg.dot(d, d)
	t := l > 0 ? clamp(linalg.dot(p - a, d) / l, 0, 1) : 0
	return a + d * t
}

// Every point's projection this iteration: a contact's points towards their
// meeting points by how much their goals hold, a limb point out of the other
// character's torso and head (past the source's own overlap), the trunk
// over the feet as on the source; the point itself otherwise.
@(private = "file")
mesh_project :: proc(s: ^Mesh_Solve, f: int, p, src: [][3]f32, w: ^Mesh_Work) {
	n := s.n
	m := s.layout
	scene := s.scene
	sizes := scene.target[.A].sizes
	up := linalg.normalize0(scene.world.source_up[.A])
	for i in 0 ..< n {
		w.q[i] = to64(p[i])
	}
	// The trunk over the feet.
	for side in Duo_Side {
		com, com_s, feet, feet_s: [3]f32
		trunk, pinned := 0, 0
		for i in 0 ..< n {
			if m.side[i] != side {
				continue
			}
			if m.trunk[i] {
				com += p[i]
				com_s += src[i]
				trunk += 1
			}
			if m.pinned[i] {
				feet += p[i]
				feet_s += src[i]
				pinned += 1
			}
		}
		if trunk == 0 || pinned == 0 {
			continue
		}
		want := feet / f32(pinned) + (com_s / f32(trunk) - feet_s / f32(pinned))
		shift := want - com / f32(trunk)
		shift -= up * linalg.dot(shift, up)
		for i in 0 ..< n {
			if m.side[i] == side && m.trunk[i] {
				w.q[i] = to64(p[i] + shift)
			}
		}
	}
	// Limbs out of the other character.
	for i in 0 ..< n {
		if !m.limb[i] {
			continue
		}
		side := m.side[i]
		other: Duo_Side = side == .A ? .B : .A
		h := scene.target[other].height
		hips := point_of_role(m, other, .Hips)
		top := point_of_role(m, other, .Neck)
		if top < 0 {
			top = point_of_role(m, other, .Spine_3)
		}
		head := point_of_role(m, other, .Head)
		limb_radius := sizes.radius[.Hand_L] * scene.target[side].height
		push: [3]f32
		if hips >= 0 && top >= 0 {
			push += out_of(p[i], p[hips], p[top], src[i], src[hips], src[top], sizes.radius[.Torso] * h + limb_radius)
		}
		if head >= 0 {
			push += out_of(p[i], p[head], p[head], src[i], src[head], src[head], sizes.radius[.Head] * h + limb_radius)
		}
		w.q[i] = to64(p[i] + push)
	}
	// Contacts last: their points towards their meeting points.
	for i in 0 ..< n {
		if weight := goal_weight(s, i, f); weight > 0 {
			t := &s.goals.tracks[m.side[i]][s.track[i]]
			w.q[i] = to64(linalg.lerp(p[i], rotate_by(scene.unturn[m.side[i]], t.position[f]), weight))
		}
	}
}

@(private = "file")
point_of_role :: proc(m: Mesh_Layout, side: Duo_Side, role: Role) -> int {
	for i in 0 ..< m.count {
		if m.side[i] == side && m.role[i] == role {
			return i
		}
	}
	return -1
}

// How far to push x out of the capsule a-b (radius r) to be no deeper than
// the source's x was in its capsule.
@(private = "file")
out_of :: proc(x, a, b, xs, as, bs: [3]f32, r: f32) -> [3]f32 {
	c := closest_on(x, a, b)
	gap := linalg.length(x - c) - r
	gap_s := linalg.length(xs - closest_on(xs, as, bs)) - r
	depth := min(gap_s, 0) - gap
	if depth <= 0 {
		return {}
	}
	n := linalg.normalize0(x - c)
	return n * depth
}

// Where frame f's points would be for the smallest acceleration of the
// change from the source mesh, given the frames around.
@(private = "file")
accel_target :: proc(s: ^Mesh_Solve, f: int, out: [][3]f64) {
	n := s.n
	delta :: proc(s: ^Mesh_Solve, f, i: int) -> [3]f64 {
		g := clamp(f, 0, s.frames - 1)
		return to64(s.solved[g * s.n + i] - s.source[g * s.n + i])
	}
	for i in 0 ..< n {
		k1 := delta(s, f - 2, i) - 2 * delta(s, f - 1, i)
		k2 := delta(s, f - 1, i) + delta(s, f + 1, i)
		k3 := -2 * delta(s, f + 1, i) + delta(s, f + 2, i)
		out[i] = to64(s.source[f * n + i]) - (k1 - 2 * k2 + k3) / 6
	}
}

// a (n by n, row-major, symmetric positive definite) into its lower Cholesky
// factor, in place. False when it is not positive definite.
@(private = "file")
cholesky :: proc(a: []f64, n: int) -> bool {
	for j in 0 ..< n {
		d := a[j * n + j]
		for k in 0 ..< j {
			d -= a[j * n + k] * a[j * n + k]
		}
		if d <= 0 {
			return false
		}
		d = math.sqrt(d)
		a[j * n + j] = d
		for i in j + 1 ..< n {
			sum := a[i * n + j]
			for k in 0 ..< j {
				sum -= a[i * n + k] * a[j * n + k]
			}
			a[i * n + j] = sum / d
		}
	}
	return true
}

// Solves L L^T x = b in place, three right-hand sides at once.
@(private = "file")
cholesky_solve :: proc(l: []f64, n: int, x: [][3]f64) {
	for i in 0 ..< n {
		sum := x[i]
		for k in 0 ..< i {
			sum -= l[i * n + k] * x[k]
		}
		x[i] = sum / l[i * n + i]
	}
	for i := n - 1; i >= 0; i -= 1 {
		sum := x[i]
		for k in i + 1 ..< n {
			sum -= l[k * n + i] * x[k]
		}
		x[i] = sum / l[i * n + i]
	}
}

// The mean Laplacian error of points against the source mesh, every frame.
@(private = "file")
mesh_laplacian_error :: proc(s: ^Mesh_Solve, points: [][3]f32) -> f32 {
	n := s.n
	w := work_make(n, context.temp_allocator)
	defer delaunay.scratch_destroy(&w.tets)
	total: f64
	count := 0
	for f in 0 ..< s.frames {
		src := s.source[f * n:][:n]
		p := points[f * n:][:n]
		if delaunay.build(&w.tets, src) {
			delaunay.neighbours(&w.tets, n, &w.start, &w.list, &w.edges)
		} else {
			nearest_neighbours(src, &w)
		}
		for i in 0 ..< n {
			k0, k1 := w.start[i], w.start[i + 1]
			if k1 == k0 {
				continue
			}
			ms, mp: [3]f32
			for k in k0 ..< k1 {
				ms += src[w.list[k]]
				mp += p[w.list[k]]
			}
			ds := src[i] - ms / f32(k1 - k0)
			dp := p[i] - mp / f32(k1 - k0)
			total += f64(linalg.length(dp - ds))
			count += 1
		}
	}
	return count > 0 ? f32(total / f64(count)) : 0
}

// The bone-length error of the solved points, and how far the rebuilt feet
// are from their pins.
@(private = "file")
mesh_errors :: proc(s: ^Mesh_Solve) -> (length, feet: f32) {
	n := s.n
	m := s.layout
	count := 0
	for f in 0 ..< s.frames {
		for i in 0 ..< n {
			if j := m.parent[i]; j >= 0 {
				length += abs(linalg.length(s.solved[f * n + i] - s.solved[f * n + int(j)]) - m.length_t[i])
				count += 1
			}
		}
	}
	if count > 0 {
		length /= f32(count)
	}
	tw: [Duo_Side][]Transform
	for side in Duo_Side {
		tw[side] = make([]Transform, len(s.scene.job.slots[side].job.target.bones), context.temp_allocator)
	}
	for f in 0 ..< s.frames {
		for side in Duo_Side {
			global_pose(s.scene.job.slots[side].job.target, s.scene.clips[side], f, tw[side])
		}
		for i in 0 ..< n {
			if m.pinned[i] {
				at := rotate_by(s.scene.unturn[m.side[i]], tw[m.side[i]][m.target[i]].translation)
				feet = max(feet, linalg.length(at - s.start[f * n + i]))
			}
		}
	}
	return
}

// The best turn taking directions from onto to (weights 1): Horn's
// quaternion, the top eigenvector of his 4x4 matrix by power iteration.
@(private = "file")
best_turn :: proc(from, to: [][3]f32) -> quaternion128 {
	s: matrix[3, 3]f32
	for u, i in from {
		a := linalg.normalize0(u)
		b := linalg.normalize0(to[i])
		for r in 0 ..< 3 {
			for c in 0 ..< 3 {
				s[r, c] += a[r] * b[c]
			}
		}
	}
	sxx, sxy, sxz := s[0, 0], s[0, 1], s[0, 2]
	syx, syy, syz := s[1, 0], s[1, 1], s[1, 2]
	szx, szy, szz := s[2, 0], s[2, 1], s[2, 2]
	n := matrix[4, 4]f32{
		sxx + syy + szz, syz - szy, szx - sxz, sxy - syx,
		syz - szy, sxx - syy - szz, sxy + syx, szx + sxz,
		szx - sxz, sxy + syx, -sxx + syy - szz, syz + szy,
		sxy - syx, szx + sxz, syz + szy, -sxx - syy + szz,
	}
	// Shift so the largest eigenvalue is the largest in size.
	shift := f32(len(from)) * 3
	for i in 0 ..< 4 {
		n[i, i] += shift
	}
	q := [4]f32{1, 0, 0, 0}
	for _ in 0 ..< 32 {
		q = linalg.normalize0(n * q)
	}
	return linalg.normalize(quaternion(w = q[0], x = q[1], y = q[2], z = q[3]))
}

// Rebuilds both clips from the solved points: the hips moved, each bone
// turned so its children lie where solved, a hand, the head and the toes
// keeping their turn, the feet re-pinned. A frame the solve left where it
// was is not touched.
@(private = "file")
mesh_rebuild :: proc(s: ^Mesh_Solve) {
	Work :: struct {
		s:    ^Mesh_Solve,
		side: Duo_Side,
	}
	run :: proc(w: ^Work) {
		s := w.s
		side := w.side
		scene := s.scene
		m := s.layout
		slot := &scene.job.slots[side]
		pose := duo_pose_make(&slot.job.target, context.temp_allocator)
		defer duo_pose_destroy(&pose)
		clip := &scene.clips[side]
		rig := scene.rigs[side]
		h := scene.target[side].height
		turn := scene.turn[side]
		from := make([dynamic][3]f32, context.temp_allocator)
		to := make([dynamic][3]f32, context.temp_allocator)
		for f in 0 ..< s.frames {
			moved: f32
			for i in 0 ..< s.n {
				if m.side[i] == side {
					moved = max(moved, linalg.length(s.solved[f * s.n + i] - s.start[f * s.n + i]))
				}
			}
			if moved <= s.options.still * h {
				continue
			}
			duo_pose_load(&pose, clip^, f)
			copy(pose.saved, pose.world)
			for i in 0 ..< s.n {
				if m.side[i] != side {
					continue
				}
				b := m.target[i]
				at := rotate_by(turn, s.solved[f * s.n + i])
				if m.role[i] == .Hips {
					duo_move(&pose, b, at - pose.world[b].translation)
				}
				clear(&from)
				clear(&to)
				for j in 0 ..< s.n {
					if m.parent[j] == i32(i) {
						append(&from, pose.world[m.target[j]].translation - pose.world[b].translation)
						append(&to, rotate_by(turn, s.solved[f * s.n + j]) - at)
					}
				}
				switch len(from) {
				case 0:
					// A leaf keeps the turn it had.
					duo_turn(&pose, b, linalg.normalize(pose.saved[b].rotation * conj(pose.world[b].rotation)))
				case 1:
					duo_turn(&pose, b, rotation_between(from[0], to[0]))
				case:
					duo_turn(&pose, b, best_turn(from[:], to[:]))
				}
			}
			duo_hold_feet(&pose, rig, s.options.iterations)
			// Hips solved farther than the legs reach move towards the feet.
			if rig.hips >= 0 && rig.foot[0] >= 0 && rig.foot[1] >= 0 {
				miss := (pose.saved[rig.foot[0]].translation - pose.world[rig.foot[0]].translation + pose.saved[rig.foot[1]].translation - pose.world[rig.foot[1]].translation) / 2
				if linalg.length(miss) > 1e-4 * h {
					duo_move(&pose, rig.hips, miss)
					duo_hold_feet(&pose, rig, s.options.iterations)
				}
			}
			local_pose(slot.job.target, pose.world, clip, f)
		}
	}
	work := [Duo_Side]Work{.A = {s, .A}, .B = {s, .B}}
	t := thread.create_and_start_with_poly_data(&work[.A], run)
	run(&work[.B])
	thread.join(t)
	thread.destroy(t)
}
