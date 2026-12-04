package domain

import "core:math"
import "core:mem"

// Retarget Guard, Layer 1: a port of guard_core.c from Retarget Guard (MIT,
// github.com/zhuyifeiabcd1/retarget-guard; Zhu, "Real-Time Self-Penetration
// Repair for Skinned Characters with Soft Contact Budgets", arXiv 2611.09693).
//
// Before skinning, a vertex-level QP over the 21 body joints' local rotations
// pushes sampled surface vertices of one body part out of another's, within
// a soft-tissue budget, and pulls hands back onto the surfaces the source
// touches. Joint limits, speed and acceleration bounds hold the correction
// smooth; a frame with nothing to fix and no correction in progress comes
// back bit-identical. Same algorithm, constants and order of operations as
// the C reference: row-major doubles, metres, radians. Bind local rotations
// are followed by the input rotations, then Exp(delta); joints that are not
// one of the 22 body semantics keep their input rotation.
//
// The pack (what a character is to the guard) comes from
// retarget_guard_pack.odin; the clip driver and the pipeline step from
// retarget_guard_pass.odin.

GUARD_CFG :: 54
GUARD_N :: 63
GUARD_PMAX :: 128
GUARD_MMAX :: 384
GUARD_WINDOW :: 6
@(private = "file")
CAND :: 4
@(private = "file")
HASH :: 1024
@(private = "file")
CELL :: 0.1
@(private = "file")
PI :: 3.141592653589793

// The 54 settings, in the reference's order (Settings.array()). Counts are
// stored as floats, as the reference's configuration array does.
Guard_Settings :: struct {
	k:                 f64,
	sweeps:            f64,
	w_vel:             f64,
	w_acc:             f64,
	w_pen:             f64,
	fps:               f64,
	zero_step:         f64,
	xi:                f64,
	influence:         f64,
	margin:            f64,
	rho:               f64,
	w_hand:            f64,
	w_hand_rot:        f64,
	w_foot:            f64,
	w_contact:         f64,
	spring_hz:         f64,
	eps:               f64,
	fade:              f64,
	pull_travel:       f64,
	row_alpha:         f64,
	calibration_scale: f64,
	source_scale:      f64,
	positive_offsets:  f64,
	w_pos_vel:         f64,
	w_pos_acc:         f64,
	w_res:             f64,
	spine_cost:        f64,
	spine_limit:       f64,
	neck_limit:        f64,
	hip_limit:         f64,
	wrist_limit:       f64,
	arm_limit:         f64,
	leg_limit:         f64,
	density:           f64,
	dense_near:        f64,
	limit_gain:        f64,
	max_speed:         f64,
	max_acc:           f64,
	slack_cap:         f64,
	hand_relax:        f64,
	clearance_band:    f64,
	release_tau:       f64,
	snap_deg:          f64,
	source_allow:      f64,
	rho_hand:          f64,
	rho_forearm:       f64,
	settle:            f64,
	urg_d0:            f64,
	urg_d1:            f64,
	urg_tau:           f64,
	urg_smooth:        f64,
	urg_speed:         f64,
	urg_acc:           f64,
	urg_slack:         f64,
}

#assert(size_of(Guard_Settings) == GUARD_CFG * size_of(f64))

// The reference's frozen h13 settings (settings.json), one for every character.
GUARD_SETTINGS :: Guard_Settings {
	k                 = 48,
	sweeps            = 8,
	w_vel             = 800000,
	w_acc             = 3600000,
	w_pen             = 10000000,
	fps               = 30,
	influence         = 0.02,
	rho               = 0.5,
	w_hand            = 1000000,
	w_hand_rot        = 50,
	w_foot            = 30,
	w_contact         = 1000000,
	eps               = 0.002,
	fade              = 1,
	pull_travel       = 0.06,
	row_alpha         = 1,
	w_pos_vel         = 32000000,
	w_pos_acc         = 80000000,
	w_res             = 100,
	spine_cost        = 1,
	spine_limit       = 3,
	neck_limit        = 3,
	hip_limit         = 8,
	wrist_limit       = 8,
	arm_limit         = 15,
	leg_limit         = 8,
	density           = 1,
	dense_near        = 0.02,
	limit_gain        = 3,
	max_speed         = 25,
	max_acc           = 60,
	slack_cap         = 0.01,
	hand_relax        = 2,
	clearance_band    = 10,
	release_tau       = 10,
	snap_deg          = 0.03,
	rho_hand          = 0.1,
	rho_forearm       = 0.1,
	settle            = 12,
	urg_d0            = 0.008,
	urg_d1            = 0.02,
	urg_tau           = 10,
	urg_smooth        = 16,
	urg_speed         = 3,
	urg_acc           = 6,
	urg_slack         = 10,
}

@(private = "file")
Cfg :: enum {
	KCFG, SWEEPS, WVEL, WACC, WPEN, FPS, ZERO, XI, INFLUENCE, MARGIN, RHO, WHAND, WROT, WFOOT, WCONTACT, SPRING, EPS, FADE, PULLTRAVEL, ROWALPHA, CALSCALE, SRCSCALE, POSOFFSET, POSVEL, POSACC, WRES, SPINECOST, SPINELIMIT, NECKLIMIT, HIPLIMIT, WRISTLIMIT, ARMLIMIT, LEGLIMIT, DENSITY, DENSENEAR, LIMITGAIN, MAXSPEED, MAXACC, SLACKCAP, HANDRELAX, CLEARANCEBAND, RELEASE, SNAP, SOURCEALLOW, RHOHAND, RHOFOREARM, SETTLE, URGD0, URGD1, URGTAU, URGSMOOTH, URGSPEED, URGACC, URGSLACK,
}

@(private = "file")
JOINT_W := [21]f64{2, 2, 8, 2, 2, 8, 3, 3, 8, 3, 3, 8, 4, 4, 8, 1, 1, 1, 1, 2, 2}
@(private = "file")
EE := [10]int{7, 8, 10, 11, 20, 21, 16, 17, 18, 19}

// What one character is to the guard: its skeleton in bind, and the sampled
// query and collider surface vertices in each influence's bind frame.
Guard_Pack :: struct {
	nj, ns, np: int,
	par:        []int,
	sem:        [22]int,
	slot:       []int,
	wi:         [][4]int,
	part:       []int,
	query:      []int,
	pairs:      [][3]int,
	members:    [2][14][]int,
	count:      [2][14]int,
	ancestor:   [][21]bool,
	used:       [2][14][]bool,
	lb, rb:     [][9]f64,
	lo, rj:     [][3]f64,
	local:      [][4][3]f64,
	normal:     [][4][3]f64,
	w:          [][4]f64,
	soft:       []f64,
	low, high:  [2][14][][3]f64,
	depth:      [14]f64,
	arm_extra:  [2]f64,
	sparse:     []bool,
}

// One posed character: world rotations and joints, skinned sample vertices
// on demand, per-part bounds and the nearest-vertex grids.
@(private = "file")
Geo :: struct {
	r:            [][9]f64,
	j:            [][3]f64,
	axes:         [21][9]f64,
	pb:           [][4][3]f64,
	c:            [][3]f64,
	normal:       [][3]f64,
	low, high:    [2][14][3]f64,
	ready:        []bool,
	normal_ready: []bool,
	near:         [GUARD_PMAX]bool,
	queries:      int,
	dense_pairs:  int,
	hint:         [14][]int,
	head:         [14][HASH]int,
	next:         []int,
	cell:         [][3]int,
	skinned:      int,
	pairs_near:   int,
}

@(private = "file")
Dist :: struct {
	gap, clear: [GUARD_PMAX]f64,
	value:      [GUARD_PMAX][CAND]f64,
	normal:     [GUARD_PMAX][CAND][3]f64,
	a, b:       [GUARD_PMAX][CAND]int,
	ga, gb:     [GUARD_PMAX]int,
}

// One Layer 1 stream (target and source packs, and the state carried from
// frame to frame).
Guard :: struct {
	p, src:      ^Guard_Pack,
	cfg:         [GUARD_CFG]f64,
	prev, prev2, velocity: [GUARD_N]f64,
	oldallow:    [GUARD_PMAX]f64,
	urg:         f64,
	allow:       [GUARD_WINDOW][GUARD_PMAX]f64,
	contact:     [GUARD_WINDOW][GUARD_PMAX]bool,
	pull:        [GUARD_WINDOW][GUARD_PMAX]bool,
	history:     [GUARD_PMAX]u32,
	runs:        [GUARD_PMAX]int,
	frame:       int,
	available:   int,
	last_a, last_b: [GUARD_PMAX]int,
	current, ref, future, future_ref, source, old_ref: Geo,
	activation:  [2][GUARD_PMAX][CAND]f64,
	pull_weight: [2][GUARD_PMAX]f64,
	smooth_a:    [2][GUARD_PMAX][CAND][GUARD_N]f64,
	smooth_b:    [2][GUARD_PMAX][CAND]f64,
	old_ee, old_ee2: [10][3]f64,
	dist:        Dist,
	H:           [GUARD_N * GUARD_N]f64,
	g:           [GUARD_N]f64,
	A:           [GUARD_MMAX * GUARD_N]f64,
	b:           [GUARD_MMAX]f64,
	weight:      [GUARD_MMAX]f64,
	x:           [GUARD_N]f64,
	rows:        int,
	box:         Guard_Box_Scratch,
	// The host's own source contacts, per clip frame and pair (empty: the
	// method's rule alone). A pair the host marks on a frame is pulled as
	// the method pulls a hand resting 12 frames on a surface. Frames index
	// the stream modulo len, so a looping clip's laps share them.
	pull_input:  [][GUARD_PMAX]bool,
	allocator:   mem.Allocator,
}

// guard_box's work arrays (kept off the stack).
Guard_Box_Scratch :: struct {
	hs:  [GUARD_N * GUARD_N]f64,
	hx:  [GUARD_N]f64,
	res: [GUARD_MMAX]f64,
	at:  [GUARD_N * GUARD_MMAX]f64,
}

// Counts from the last step (the reference's timing[7:11] and [13:22]).
Guard_Stats :: struct {
	rows, source_frames, switches, pulls: f64,
	near_pairs, skinned, idle:            f64,
	queries, dense_pairs:                 f64,
	max_slack:                            f64,
	over_capacity:                        f64,
	max_acceleration, max_correction:     f64,
}

@(private = "file")
min2 :: #force_inline proc "contextless" (a, b: f64) -> f64 {return a < b ? a : b}
@(private = "file")
max2 :: #force_inline proc "contextless" (a, b: f64) -> f64 {return a > b ? a : b}

@(private = "file")
dotn :: #force_inline proc "contextless" (a, b: []f64) -> f64 {
	x: f64 = 0
	for i in 0 ..< len(a) {
		x += a[i] * b[i]
	}
	return x
}

@(private = "file")
dot3 :: #force_inline proc "contextless" (a, b: [3]f64) -> f64 {
	x: f64 = 0
	x += a[0] * b[0]
	x += a[1] * b[1]
	x += a[2] * b[2]
	return x
}

@(private = "file")
mm :: proc "contextless" (a, b: [9]f64) -> (o: [9]f64) {
	for i in 0 ..< 3 {
		for j in 0 ..< 3 {
			o[3 * i + j] = a[3 * i] * b[j] + a[3 * i + 1] * b[3 + j] + a[3 * i + 2] * b[6 + j]
		}
	}
	return
}

@(private = "file")
mv :: proc "contextless" (a: [9]f64, b: [3]f64) -> (o: [3]f64) {
	for i in 0 ..< 3 {
		o[i] = dot3({a[3 * i], a[3 * i + 1], a[3 * i + 2]}, b)
	}
	return
}

// Exp of a rotation vector and its SO(3) right Jacobian.
guard_exp :: proc "contextless" (v: [3]f64) -> (r, jr: [9]f64) {
	t2 := dot3(v, v)
	t := math.sqrt(t2)
	a, b, c: f64
	if t2 < 1e-8 {
		a = 1 - t2 / 6 + t2 * t2 / 120
		b = .5 - t2 / 24 + t2 * t2 / 720
		c = 1. / 6 - t2 / 120 + t2 * t2 / 5040
	} else {
		a = math.sin(t) / t
		b = (1 - math.cos(t)) / t2
		c = (t - math.sin(t)) / (t2 * t)
	}
	k := [9]f64{0, -v[2], v[1], v[2], 0, -v[0], -v[1], v[0], 0}
	kk := mm(k, k)
	for i in 0 ..< 9 {
		e: f64 = i % 4 == 0 ? 1 : 0
		r[i] = e + a * k[i] + b * kk[i]
		jr[i] = e - b * k[i] + c * kk[i]
	}
	return
}

// Builds a pack from the reference's arrays (guard_pack): joints parent
// before child, 22 semantics, bind local bases and offsets, world bind bases
// and joints, sampled vertices with four influences, outward normals, soft
// thickness, part and query labels, the directed pairs and each part's
// deepest penetration. ok is false where the reference returns NULL.
guard_pack_make :: proc(par: []int, sem: [22]int, lb: [][9]f64, lo: [][3]f64, rb: [][9]f64, rj: [][3]f64, vertices: [][3]f64, wi: [][4]int, w: [][4]f64, normals: [][3]f64, soft: []f64, part: []int, query: []int, pairs: [][3]int, depth: [14]f64, allocator := context.allocator) -> (p: ^Guard_Pack, ok: bool) {
	context.allocator = allocator
	nj, ns, np := len(par), len(vertices), len(pairs)
	if nj < 22 || ns < 1 || np < 1 || np > GUARD_PMAX {
		return nil, false
	}
	p = new(Guard_Pack)
	p.nj, p.ns, p.np = nj, ns, np
	p.par = make([]int, nj)
	copy(p.par, par)
	p.sem = sem
	p.slot = make([]int, nj)
	p.lb = make([][9]f64, nj)
	p.rb = make([][9]f64, nj)
	p.lo = make([][3]f64, nj)
	p.rj = make([][3]f64, nj)
	copy(p.lb, lb)
	copy(p.lo, lo)
	copy(p.rb, rb)
	copy(p.rj, rj)
	p.pairs = make([][3]int, np)
	copy(p.pairs, pairs)
	p.depth = depth
	p.ancestor = make([][21]bool, nj)
	p.wi = make([][4]int, ns)
	p.w = make([][4]f64, ns)
	p.part = make([]int, ns)
	p.query = make([]int, ns)
	p.soft = make([]f64, ns)
	p.local = make([][4][3]f64, ns)
	p.normal = make([][4][3]f64, ns)
	p.sparse = make([]bool, ns)
	for q in 0 ..< 2 {
		for a in 0 ..< 14 {
			p.used[q][a] = make([]bool, nj)
			p.low[q][a] = make([][3]f64, nj)
			p.high[q][a] = make([][3]f64, nj)
		}
	}
	defer if !ok {
		guard_pack_free(p, allocator)
		p = nil
	}
	for j in 0 ..< nj {
		p.slot[j] = -1
		if par[j] >= j || par[j] < -1 {
			return
		}
	}
	for k in 0 ..< 22 {
		if sem[k] < 0 || sem[k] >= nj {
			return
		}
		for a in 0 ..< k {
			if sem[k] == sem[a] {
				return
			}
		}
		if k > 0 {
			p.slot[sem[k]] = k - 1
		}
	}
	for j in 0 ..< nj {
		for b := j; b >= 0; b = par[b] {
			if p.slot[b] >= 0 {
				p.ancestor[j][p.slot[b]] = true
			}
		}
	}
	for q in 0 ..< 2 {
		for a in 0 ..< 14 {
			for j in 0 ..< nj {
				for l in 0 ..< 3 {
					p.low[q][a][j][l] = 1e30
					p.high[q][a][j][l] = -1e30
				}
			}
		}
	}
	counts: [2][14]int
	for i in 0 ..< ns {
		a, q := part[i], query[i]
		if a < 0 || a >= 14 || q < 0 || q > 1 || soft[i] < 0 {
			return
		}
		counts[q][a] += 1
	}
	for q in 0 ..< 2 {
		for a in 0 ..< 14 {
			p.members[q][a] = make([]int, counts[q][a])
		}
	}
	for i in 0 ..< ns {
		a, q := part[i], query[i]
		p.part[i] = a
		p.query[i] = q
		p.soft[i] = soft[i]
		p.members[q][a][p.count[q][a]] = i
		p.count[q][a] += 1
		sum: f64 = 0
		for z in 0 ..< 4 {
			b := wi[i][z]
			weight := w[i][z]
			if b < 0 || b >= nj || !(weight >= 0) {
				return
			}
			p.wi[i][z] = b
			p.w[i][z] = weight
			sum += weight
			for k in 0 ..< 3 {
				v, n: f64 = 0, 0
				for l in 0 ..< 3 {
					v += rb[b][l * 3 + k] * (vertices[i][l] - rj[b][l])
					n += rb[b][l * 3 + k] * normals[i][l]
				}
				p.local[i][z][k] = v
				p.normal[i][z][k] = n
				if weight > 0 {
					p.used[q][a][b] = true
					p.low[q][a][b][k] = min2(p.low[q][a][b][k], v)
					p.high[q][a][b][k] = max2(p.high[q][a][b][k], v)
				}
			}
		}
		if abs(sum - 1) > 1e-5 {
			return
		}
	}
	for k in 0 ..< np {
		a, b := pairs[k][0], pairs[k][1]
		if a < 0 || a >= 14 || b < 0 || b >= 14 || p.count[1][a] == 0 || p.count[0][b] == 0 {
			return
		}
	}
	// Density flags and clearance angles depend only on rest pack geometry.
	for a in 0 ..< 14 {
		for v in 0 ..< p.count[1][a] {
			limit := a >= 4 && a <= 7 ? p.count[1][a] : int(max2(8, f64(p.count[1][a] / 4)))
			p.sparse[p.members[1][a][v]] = v < limit
		}
	}
	lateral: [3]f64
	for l in 0 ..< 3 {
		lateral[l] = rj[sem[16]][l] - rj[sem[17]][l]
	}
	width := math.sqrt(dot3(lateral, lateral))
	if width < 1e-6 {
		return
	}
	for l in 0 ..< 3 {
		lateral[l] /= width
	}
	for side in 0 ..< 2 {
		shoulder, elbow := sem[16 + side], sem[18 + side]
		axis: [3]f64
		len: f64 = 0
		for l in 0 ..< 3 {
			axis[l] = rj[elbow][l] - rj[shoulder][l]
			len += axis[l] * axis[l]
		}
		len = math.sqrt(len)
		if len < 1e-6 {
			return
		}
		for l in 0 ..< 3 {
			axis[l] /= len
		}
		extent, radius: f64 = 0, 0
		for v in 0 ..< p.count[0][0] {
			i := p.members[0][0][v]
			d: [3]f64
			for l in 0 ..< 3 {
				d[l] = vertices[i][l] - rj[shoulder][l]
			}
			extent = max2(extent, (side != 0 ? -1 : 1) * dot3(d, lateral))
		}
		for v in 0 ..< p.count[0][2 + side] {
			i := p.members[0][2 + side][v]
			d: [3]f64
			for l in 0 ..< 3 {
				d[l] = vertices[i][l] - rj[shoulder][l]
			}
			along := dot3(d, axis)
			if along < .2 * len || along > .8 * len {
				continue
			}
			radius = max2(radius, math.sqrt(max2(0, dot3(d, d) - along * along)))
		}
		angle := math.asin(min2(.9, (extent + radius) / len)) * 180 / PI
		p.arm_extra[side] = max2(0, angle - 15)
	}
	return p, true
}

guard_pack_free :: proc(p: ^Guard_Pack, allocator := context.allocator) {
	if p == nil {
		return
	}
	context.allocator = allocator
	delete(p.par)
	delete(p.slot)
	delete(p.lb)
	delete(p.rb)
	delete(p.lo)
	delete(p.rj)
	delete(p.pairs)
	delete(p.ancestor)
	delete(p.wi)
	delete(p.w)
	delete(p.part)
	delete(p.query)
	delete(p.soft)
	delete(p.local)
	delete(p.normal)
	delete(p.sparse)
	for q in 0 ..< 2 {
		for a in 0 ..< 14 {
			delete(p.members[q][a])
			delete(p.used[q][a])
			delete(p.low[q][a])
			delete(p.high[q][a])
		}
	}
	free(p)
}

@(private = "file")
geo_make :: proc(o: ^Geo, p: ^Guard_Pack) {
	o.r = make([][9]f64, p.nj)
	o.j = make([][3]f64, p.nj)
	o.pb = make([][4][3]f64, p.ns)
	o.c = make([][3]f64, p.ns)
	o.normal = make([][3]f64, p.ns)
	o.ready = make([]bool, p.ns)
	o.normal_ready = make([]bool, p.ns)
	for a in 0 ..< 14 {
		o.hint[a] = make([]int, p.ns)
	}
	o.next = make([]int, p.ns)
	o.cell = make([][3]int, p.ns)
}

@(private = "file")
geo_free :: proc(o: ^Geo) {
	delete(o.r)
	delete(o.j)
	delete(o.pb)
	delete(o.c)
	delete(o.normal)
	delete(o.ready)
	delete(o.normal_ready)
	for a in 0 ..< 14 {
		delete(o.hint[a])
	}
	delete(o.next)
	delete(o.cell)
}

// A stream on target with source's observations (guard_create); nil where
// the reference returns NULL (mismatched pairs or invalid settings).
guard_create :: proc(target, source: ^Guard_Pack, settings: Guard_Settings, allocator := context.allocator) -> ^Guard {
	context.allocator = allocator
	p, s := target, source
	if p == nil || s == nil || p.np != s.np {
		return nil
	}
	for k in 0 ..< p.np {
		if p.pairs[k] != s.pairs[k] {
			return nil
		}
	}
	cfg := transmute([GUARD_CFG]f64)settings
	for i in 0 ..< GUARD_CFG {
		if !(cfg[i] >= 0) || math.is_inf(cfg[i]) {
			return nil
		}
	}
	c :: proc(cfg: [GUARD_CFG]f64, i: Cfg) -> f64 {return cfg[int(i)]}
	if c(cfg, .KCFG) < 1 || c(cfg, .KCFG) > 128 || c(cfg, .SWEEPS) < 1 || c(cfg, .FPS) <= 0 || c(cfg, .INFLUENCE) <= 0 || c(cfg, .WPEN) <= 0 {
		return nil
	}
	if c(cfg, .FADE) <= 0 || c(cfg, .FADE) > 1 || c(cfg, .ROWALPHA) <= 0 || c(cfg, .ROWALPHA) > 1 || c(cfg, .PULLTRAVEL) <= 0 {
		return nil
	}
	if c(cfg, .SPRING) != 0 || c(cfg, .WRES) <= 0 || c(cfg, .SPINECOST) < 1 {
		return nil
	}
	if c(cfg, .SOURCEALLOW) > 1 || c(cfg, .SETTLE) > 64 || c(cfg, .SETTLE) != math.floor(c(cfg, .SETTLE)) {
		return nil
	}
	if c(cfg, .DENSITY) > 2 || c(cfg, .DENSITY) != math.floor(c(cfg, .DENSITY)) || c(cfg, .DENSENEAR) > .04 {
		return nil
	}
	if (c(cfg, .MAXACC) > 0) != (c(cfg, .MAXSPEED) > 0) || (c(cfg, .MAXACC) > 0 && c(cfg, .ZERO) > 0) {
		return nil
	}
	// The Python wrapper's own check: the active range fits the 40 mm cutoff.
	if settings.influence + settings.eps > .04 {
		return nil
	}
	g := new(Guard)
	g.allocator = allocator
	g.p = p
	g.src = s
	g.cfg = cfg
	g.available = -1
	for i in 0 ..< GUARD_PMAX {
		g.last_a[i] = -1
		g.last_b[i] = -1
	}
	geo_make(&g.current, p)
	geo_make(&g.ref, p)
	geo_make(&g.future, p)
	geo_make(&g.future_ref, p)
	geo_make(&g.old_ref, p)
	geo_make(&g.source, s)
	return g
}

guard_free :: proc(g: ^Guard) {
	if g == nil {
		return
	}
	context.allocator = g.allocator
	geo_free(&g.current)
	geo_free(&g.ref)
	geo_free(&g.future)
	geo_free(&g.future_ref)
	geo_free(&g.old_ref)
	geo_free(&g.source)
	free(g)
}

@(private = "file")
cf :: #force_inline proc "contextless" (g: ^Guard, i: Cfg) -> f64 {
	return g.cfg[int(i)]
}

@(private = "file")
fk :: proc(p: ^Guard_Pack, pose: [][9]f64, d: ^[GUARD_N]f64, o: ^Geo) {
	for i in 0 ..< p.ns {
		o.ready[i] = false
		o.normal_ready[i] = false
	}
	o.skinned, o.pairs_near, o.queries, o.dense_pairs = 0, 0, 0, 0
	for j in 0 ..< p.nj {
		k, pa := p.slot[j], p.par[j]
		local, jr: [9]f64
		if d != nil && k >= 0 {
			r: [9]f64
			r, jr = guard_exp({d[3 * k], d[3 * k + 1], d[3 * k + 2]})
			local = mm(pose[j], r)
		} else {
			local = pose[j]
		}
		r := mm(p.lb[j], local)
		if pa < 0 {
			o.r[j] = r
			o.j[j] = p.lo[j]
		} else {
			o.r[j] = mm(o.r[pa], r)
			o.j[j] = mv(o.r[pa], p.lo[j])
			for a in 0 ..< 3 {
				o.j[j][a] += o.j[pa][a]
			}
		}
		if k >= 0 {
			o.axes[k] = d != nil ? mm(o.r[j], jr) : o.r[j]
		}
	}
}

@(private = "file")
skin_vertex :: proc(p: ^Guard_Pack, o: ^Geo, i: int) {
	if o.ready[i] {
		return
	}
	o.ready[i] = true
	o.skinned += 1
	o.c[i] = {}
	for z in 0 ..< 4 {
		if p.w[i][z] > 0 {
			b := p.wi[i][z]
			o.pb[i][z] = mv(o.r[b], p.local[i][z])
			for j in 0 ..< 3 {
				o.pb[i][z][j] += o.j[b][j]
				o.c[i][j] += p.w[i][z] * o.pb[i][z][j]
			}
		}
	}
}

@(private = "file")
skin_normal :: proc(p: ^Guard_Pack, o: ^Geo, i: int) {
	if o.normal_ready[i] {
		return
	}
	o.normal_ready[i] = true
	o.normal[i] = {}
	for z in 0 ..< 4 {
		if p.w[i][z] > 0 {
			n := mv(o.r[p.wi[i][z]], p.normal[i][z])
			for j in 0 ..< 3 {
				o.normal[i][j] += p.w[i][z] * n[j]
			}
		}
	}
	len := math.sqrt(dot3(o.normal[i], o.normal[i]))
	for j in 0 ..< 3 {
		o.normal[i][j] /= max2(len, 1e-12)
	}
}

@(private = "file")
hash :: #force_inline proc "contextless" (x, y, z: int) -> int {
	return int((cast(u32)i32(x) * 73856093 ~ cast(u32)i32(y) * 19349663 ~ cast(u32)i32(z) * 83492791) & (HASH - 1))
}

@(private = "file")
box_gap :: proc "contextless" (al, ah, bl, bh: [3]f64) -> f64 {
	d: f64 = 0
	for j in 0 ..< 3 {
		v := max2(0, max2(al[j] - bh[j], bl[j] - ah[j]))
		d += v * v
	}
	return d
}

// Convex hull of transformed per-influence boxes bounds LBS without skinning.
// Only parts in a potentially close directed pair are skinned and indexed.
@(private = "file")
skin :: proc(p: ^Guard_Pack, o: ^Geo) {
	needed: [2][14]bool
	for q in 0 ..< 2 {
		for a in 0 ..< 14 {
			lo, hi := &o.low[q][a], &o.high[q][a]
			for l in 0 ..< 3 {
				lo[l] = 1e30
				hi[l] = -1e30
			}
			for b in 0 ..< p.nj {
				if !p.used[q][a][b] {
					continue
				}
				for l in 0 ..< 3 {
					mn := o.j[b][l]
					mx := mn
					for j in 0 ..< 3 {
						x := o.r[b][3 * l + j] * p.low[q][a][b][j]
						y := o.r[b][3 * l + j] * p.high[q][a][b][j]
						mn += min2(x, y)
						mx += max2(x, y)
					}
					lo[l] = min2(lo[l], mn)
					hi[l] = max2(hi[l], mx)
				}
			}
		}
	}
	for k in 0 ..< p.np {
		a, b := p.pairs[k][0], p.pairs[k][1]
		o.near[k] = box_gap(o.low[1][a], o.high[1][a], o.low[0][b], o.high[0][b]) <= .04 * .04
		if o.near[k] {
			needed[1][a] = true
			needed[0][b] = true
		}
	}
	for phase in 0 ..< 2 {
		q := 1 - phase
		// Exact query bounds prune additional body parts before their LBS.
		if q == 0 {
			needed[0] = {}
			for k in 0 ..< p.np {
				if !o.near[k] {
					continue
				}
				a, b := p.pairs[k][0], p.pairs[k][1]
				o.near[k] = box_gap(o.low[1][a], o.high[1][a], o.low[0][b], o.high[0][b]) <= .04 * .04
				if o.near[k] {
					needed[0][b] = true
				}
			}
		}
		for a in 0 ..< 14 {
			if !needed[q][a] {
				continue
			}
			lo, hi := &o.low[q][a], &o.high[q][a]
			for l in 0 ..< 3 {
				lo[l] = 1e30
				hi[l] = -1e30
			}
			if q == 0 {
				for &h in o.head[a] {
					h = -1
				}
			}
			for v in 0 ..< p.count[q][a] {
				i := p.members[q][a][v]
				skin_vertex(p, o, i)
				for l in 0 ..< 3 {
					lo[l] = min2(lo[l], o.c[i][l])
					hi[l] = max2(hi[l], o.c[i][l])
				}
				if q == 0 {
					for l in 0 ..< 3 {
						o.cell[i][l] = int(math.floor(o.c[i][l] / CELL))
					}
					h := hash(o.cell[i][0], o.cell[i][1], o.cell[i][2])
					o.next[i] = o.head[a][h]
					o.head[a][h] = i
				}
			}
		}
	}
	for k in 0 ..< p.np {
		if !o.near[k] {
			continue
		}
		a, b := p.pairs[k][0], p.pairs[k][1]
		o.near[k] = box_gap(o.low[1][a], o.high[1][a], o.low[0][b], o.high[0][b]) <= .04 * .04
		o.pairs_near += int(o.near[k])
	}
}

// Exact nearest vertex within radius. Expanding cell shells terminate once
// the unvisited cells' lower bound exceeds the current best distance.
@(private = "file")
nearest :: proc(o: ^Geo, part: int, v: [3]f64, radius: f64, seed: int, distance: ^f64) -> int {
	c: [3]int
	for l in 0 ..< 3 {
		c[l] = int(math.floor(v[l] / CELL))
	}
	best := radius * radius
	found := -1
	limit := int(math.ceil(radius / CELL))
	if seed >= 0 {
		d: [3]f64
		for l in 0 ..< 3 {
			d[l] = v[l] - o.c[seed][l]
		}
		sq := dot3(d, d)
		if sq <= best {
			best = sq
			found = seed
		}
	}
	for r in 0 ..= limit {
		for x in c[0] - r ..= c[0] + r {
			for y in c[1] - r ..= c[1] + r {
				for z in c[2] - r ..= c[2] + r {
					if r != 0 && abs(x - c[0]) < r && abs(y - c[1]) < r && abs(z - c[2]) < r {
						continue
					}
					lo := [3]f64{f64(x) * CELL, f64(y) * CELL, f64(z) * CELL}
					hi := [3]f64{f64(x + 1) * CELL, f64(y + 1) * CELL, f64(z + 1) * CELL}
					if box_gap(v, v, lo, hi) > best {
						continue
					}
					for i := o.head[part][hash(x, y, z)]; i >= 0; i = o.next[i] {
						if o.cell[i][0] != x || o.cell[i][1] != y || o.cell[i][2] != z {
							continue
						}
						d: [3]f64
						for l in 0 ..< 3 {
							d[l] = v[l] - o.c[i][l]
						}
						sq := dot3(d, d)
						if sq < best || (sq == best && (found < 0 || i < found)) {
							best = sq
							found = i
						}
					}
				}
			}
		}
		edge: f64 = 1e30
		for l in 0 ..< 3 {
			edge = min2(edge, min2(v[l] - f64(c[l] - r) * CELL, f64(c[l] + r + 1) * CELL - v[l]))
		}
		if edge * edge >= best {
			break
		}
	}
	distance^ = math.sqrt(best)
	return found
}

@(private = "file")
part_rho :: #force_inline proc "contextless" (a, b: int, r: [3]f64) -> f64 {
	return (a == 6 || a == 7) ? r[1] : ((a == 4 || a == 5) && b == 0) ? r[2] : r[0]
}

@(private = "file")
distances :: proc(p: ^Guard_Pack, o: ^Geo, rho: [3]f64, density: int, dense_near: f64, d: ^Dist) {
	for k in 0 ..< p.np {
		a, b := p.pairs[k][0], p.pairs[k][1]
		d.gap[k] = .04
		d.clear[k] = .04
		d.ga[k] = -1
		d.gb[k] = -1
		for u in 0 ..< CAND {
			d.a[k][u] = -1
			d.b[k][u] = -1
			d.value[k][u] = .04
		}
		if !o.near[k] {
			continue
		}
		dense := density == 2 || (density == 1 && box_gap(o.low[1][a], o.high[1][a], o.low[0][b], o.high[0][b]) <= dense_near * dense_near)
		o.dense_pairs += int(dense)
		for v in 0 ..< p.count[1][a] {
			i := p.members[1][a][v]
			if !dense && !p.sparse[i] {
				continue
			}
			q := o.c[i]
			// Part boundary gate: negative planes outside the part AABB by
			// more than 12 mm are not anatomical penetration.
			outside := box_gap(q, q, o.low[0][b], o.high[0][b])
			if outside > .04 * .04 {
				continue
			}
			distance: f64
			radius := outside <= .012 * .012 ? max2(.04, p.depth[b] / .7) : .04
			seed := o.hint[b][i]
			if seed < 0 || seed >= p.ns || p.query[seed] != 0 || p.part[seed] != b {
				seed = -1
			}
			o.queries += 1
			j := nearest(o, b, q, radius, seed, &distance)
			o.hint[b][i] = j
			if j < 0 {
				continue
			}
			disp: [3]f64
			for l in 0 ..< 3 {
				disp[l] = q[l] - o.c[j][l]
			}
			skin_normal(p, o, j)
			phi := dot3(disp, o.normal[j])
			inside := phi < 0 && (distance < .012 || phi < -.7 * distance) && phi > -p.depth[b] && outside <= .012 * .012
			gap := inside ? phi : distance
			eff := gap < 0 ? min2(0, gap + part_rho(a, b, rho) * (p.soft[i] + p.soft[j])) : gap
			if gap < d.gap[k] {
				d.gap[k] = gap
			}
			if eff < d.clear[k] {
				d.clear[k] = eff
				d.ga[k] = i
				d.gb[k] = j
			}
			for u in 0 ..< CAND {
				if eff < d.value[k][u] {
					for h := CAND - 1; h > u; h -= 1 {
						d.value[k][h] = d.value[k][h - 1]
						d.a[k][h] = d.a[k][h - 1]
						d.b[k][h] = d.b[k][h - 1]
						d.normal[k][h] = d.normal[k][h - 1]
					}
					d.value[k][u] = eff
					d.a[k][u] = i
					d.b[k][u] = j
					for l in 0 ..< 3 {
						d.normal[k][u][l] = inside ? o.normal[j][l] : disp[l] / max2(distance, 1e-12)
					}
					break
				}
			}
		}
	}
}

// Jacobian of n dot (vertex a - vertex b), including blended influences
// and the SO(3) right Jacobian for additive exponential coordinates.
@(private = "file")
mesh_row :: proc(p: ^Guard_Pack, o: ^Geo, a, b: int, n: [3]f64, row: []f64) {
	for k in 0 ..< 21 {
		moment: [3]f64
		joint := p.sem[k + 1]
		for z in 0 ..< 4 {
			wa := p.ancestor[p.wi[a][z]][k] ? p.w[a][z] : 0
			wb := p.ancestor[p.wi[b][z]][k] ? p.w[b][z] : 0
			for l in 0 ..< 3 {
				if wa != 0 {
					moment[l] += wa * (o.pb[a][z][l] - o.j[joint][l])
				}
				if wb != 0 {
					moment[l] -= wb * (o.pb[b][z][l] - o.j[joint][l])
				}
			}
		}
		mn := [3]f64{moment[1] * n[2] - moment[2] * n[1], moment[2] * n[0] - moment[0] * n[2], moment[0] * n[1] - moment[1] * n[0]}
		for l in 0 ..< 3 {
			row[3 * k + l] = o.axes[k][l] * mn[0] + o.axes[k][3 + l] * mn[1] + o.axes[k][6 + l] * mn[2]
		}
	}
}

@(private = "file")
add_cost :: proc(g: ^Guard, j: []f64, error, weight: f64) {
	for a in 0 ..< GUARD_N {
		if j[a] == 0 {
			continue
		}
		g.g[a] += weight * j[a] * error
		for b in 0 ..= a {
			g.H[a * GUARD_N + b] += weight * j[a] * j[b]
		}
	}
}

@(private = "file")
objective :: proc(g: ^Guard) {
	p := g.p
	o, ref := &g.current, &g.ref
	g.H = {}
	// Reduce smoothing for deep penetration; keep shallow contact stable.
	sm := cf(g, .URGSMOOTH) > 1 ? 1 - g.urg * (1 - 1 / cf(g, .URGSMOOTH)) : 1
	for i in 0 ..< GUARD_N {
		j := i / 3 + 1
		w := JOINT_W[j - 1] * ((j == 3 || j == 6 || j == 9 || j == 12 || j == 15) ? cf(g, .SPINECOST) : 1)
		// x is the increment at prev. Residual, velocity and acceleration all
		// retain the anatomical prior; a steady residual pays WRES.
		g.H[i * GUARD_N + i] = w * (cf(g, .WRES) + sm * cf(g, .WVEL) + sm * cf(g, .WACC))
		g.g[i] = w * (cf(g, .WRES) * g.prev[i] + sm * cf(g, .WACC) * (g.prev2[i] - g.prev[i]))
	}
	ends := cf(g, .POSVEL) + cf(g, .POSACC) > 0 ? 10 : 6
	for e in 0 ..< ends {
		b := p.sem[EE[e]]
		jp: [3][GUARD_N]f64
		for k in 0 ..< 21 {
			if !p.ancestor[b][k] {
				continue
			}
			j := p.sem[k + 1]
			v: [3]f64
			for l in 0 ..< 3 {
				v[l] = o.j[b][l] - o.j[j][l]
			}
			for l in 0 ..< 3 {
				ax := &o.axes[k]
				jp[0][k * 3 + l] = ax[3 + l] * v[2] - ax[6 + l] * v[1]
				jp[1][k * 3 + l] = ax[6 + l] * v[0] - ax[l] * v[2]
				jp[2][k * 3 + l] = ax[l] * v[1] - ax[3 + l] * v[0]
			}
		}
		for l in 0 ..< 3 {
			error := o.j[b][l] - ref.j[b][l]
			if e < 6 {
				add_cost(g, jp[l][:], error, (e < 4 ? cf(g, .WFOOT) : cf(g, .WHAND) / (1 + cf(g, .HANDRELAX) * max2(0, p.arm_extra[e - 4] - cf(g, .CLEARANCEBAND)) / 15)))
			}
			// Preserve Cartesian residual velocity/acceleration, including FK
			// transport under a changing input pose, not just delta angles.
			if cf(g, .POSVEL) > 0 {
				add_cost(g, jp[l][:], error - g.old_ee[e][l], sm * cf(g, .POSVEL))
			}
			if cf(g, .POSACC) > 0 {
				add_cost(g, jp[l][:], error - 2 * g.old_ee[e][l] + g.old_ee2[e][l], sm * cf(g, .POSACC))
			}
		}
		if e >= 4 && e < 6 {
			for col in 0 ..< 3 {
				jp = {}
				for k in 0 ..< 21 {
					if !p.ancestor[b][k] {
						continue
					}
					for l in 0 ..< 3 {
						ax, r := &o.axes[k], &o.r[b]
						jp[0][k * 3 + l] = ax[3 + l] * r[6 + col] - ax[6 + l] * r[3 + col]
						jp[1][k * 3 + l] = ax[6 + l] * r[col] - ax[l] * r[6 + col]
						jp[2][k * 3 + l] = ax[l] * r[3 + col] - ax[3 + l] * r[col]
					}
				}
				for l in 0 ..< 3 {
					add_cost(g, jp[l][:], o.r[b][3 * l + col] - ref.r[b][3 * l + col], cf(g, .WROT))
				}
			}
		}
	}
}

@(private = "file")
smoothstep :: proc "contextless" (v: f64) -> f64 {
	x := max2(0, min2(1, v))
	return x * x * (3 - 2 * x)
}

// Fixed per-pair state: spatial fade, temporal fade and an absolute-coordinate
// row filter. The latter avoids a jump when the closest material pair
// changes. Updating both A and b in absolute delta coordinates preserves the
// same plane.
@(private = "file")
rows :: proc(g: ^Guard, o, ref: ^Geo, dist: ^Dist, time: int, future: int, switches: ^f64) -> int {
	p := g.p
	slot := time % GUARD_WINDOW
	selected: [GUARD_PMAX][CAND]bool
	count := 0
	K := int(cf(g, .KCFG))
	// Reserve one worst row per pair before filling extra rows globally.
	for pass in 0 ..< 2 {
		for count < K {
			best := cf(g, .INFLUENCE)
			bk, bu := -1, -1
			for k in 0 ..< p.np {
				for u in (pass != 0 ? 1 : 0) ..< (pass != 0 ? CAND : 1) {
					clear := dist.value[k][u] + g.allow[slot][k] - cf(g, .EPS)
					if !selected[k][u] && dist.a[k][u] >= 0 && clear < best {
						best = clear
						bk = k
						bu = u
					}
				}
			}
			if bk < 0 {
				break
			}
			selected[bk][bu] = true
			count += 1
		}
	}
	// Retiring rows retain their filtered plane while fading, within K.
	outer: for k in 0 ..< p.np {
		if count >= K {
			break
		}
		for u in 0 ..< CAND {
			if count >= K {
				continue outer
			}
			if !selected[k][u] && g.activation[future][k][u] >= 1e-5 {
				selected[k][u] = true
				count += 1
			}
		}
	}
	for k in 0 ..< p.np {
		for u in 0 ..< CAND {
			clear := dist.value[k][u] + g.allow[slot][k] - cf(g, .EPS)
			desired := selected[k][u] && dist.a[k][u] >= 0 ? smoothstep((cf(g, .INFLUENCE) - clear) / cf(g, .INFLUENCE)) : 0
			activation := &g.activation[future][k][u]
			fresh := activation^ == 0
			activation^ += cf(g, .FADE) * (desired - activation^)
			if activation^ < 1e-5 && desired == 0 {
				activation^ = 0
				continue
			}
			// Fading state survives deselection, but only K rows enter the QP.
			if !selected[k][u] {
				continue
			}
			a, b := dist.a[k][u], dist.b[k][u]
			row: [GUARD_N]f64
			normal := dist.normal[k][u]
			if a >= 0 {
				mesh_row(p, o, a, b, normal, row[:])
				rhs := -clear
				if future == 0 && u == 0 {
					if cf(g, .XI) > 0 && g.frame != 0 {
						skin_vertex(p, ref, a)
						skin_vertex(p, ref, b)
						skin_vertex(p, &g.old_ref, a)
						skin_vertex(p, &g.old_ref, b)
						approach: f64 = 0
						for j in 0 ..< 3 {
							approach += normal[j] * (ref.c[a][j] - ref.c[b][j] - g.old_ref.c[a][j] + g.old_ref.c[b][j])
						}
						approach += g.allow[slot][k] - g.oldallow[k]
						rhs = max2(rhs, -cf(g, .XI) / cf(g, .FPS) * clear / cf(g, .INFLUENCE) - approach)
					}
					switches^ += (g.last_a[k] >= 0 && (g.last_a[k] != a || g.last_b[k] != b)) ? 1 : 0
					g.last_a[k] = a
					g.last_b[k] = b
				}
				rhs += dotn(row[:], g.prev[:])
				alpha := fresh ? 1 : cf(g, .ROWALPHA)
				for j in 0 ..< GUARD_N {
					g.smooth_a[future][k][u][j] += alpha * (row[j] - g.smooth_a[future][k][u][j])
				}
				g.smooth_b[future][k][u] += alpha * (rhs - g.smooth_b[future][k][u])
			}
			r := g.rows
			g.rows += 1
			if r >= GUARD_MMAX {
				return -1
			}
			copy(g.A[r * GUARD_N:][:GUARD_N], g.smooth_a[future][k][u][:])
			g.b[r] = g.smooth_b[future][k][u] - dotn(g.A[r * GUARD_N:][:GUARD_N], g.prev[:])
			g.weight[r] = cf(g, .WPEN) * activation^
			if cf(g, .SLACKCAP) > 0 {
				cap := cf(g, .SLACKCAP) * (cf(g, .URGSLACK) > 1 ? 1 + g.urg * (cf(g, .URGSLACK) - 1) : 1)
				g.weight[r] *= min2(1, cap / max2(cap, -clear))
			}
		}
	}
	for k in 0 ..< p.np {
		a, b := dist.ga[k], dist.gb[k]
		gate: f64 = 0
		if a >= 0 && cf(g, .WCONTACT) > 0 && g.pull[slot][k] {
			skin_vertex(p, ref, a)
			skin_vertex(p, ref, b)
			v: [3]f64
			for j in 0 ..< 3 {
				v[j] = ref.c[a][j] - ref.c[b][j]
			}
			gate = 1 - smoothstep(max2(0, math.sqrt(dot3(v, v)) - .01) / cf(g, .PULLTRAVEL))
		}
		pw := &g.pull_weight[future][k]
		pw^ += cf(g, .FADE) * (gate - pw^)
		if gate == 0 || pw^ < 1e-5 || a < 0 {
			continue
		}
		r := g.rows
		g.rows += 1
		if r >= GUARD_MMAX {
			return -1
		}
		normal: [3]f64
		for j in 0 ..< 3 {
			normal[j] = o.c[a][j] - o.c[b][j]
		}
		len := math.sqrt(dot3(normal, normal))
		if len < 1e-12 {
			g.rows -= 1
			continue
		}
		for j in 0 ..< 3 {
			normal[j] /= -len
		}
		mesh_row(p, o, a, b, normal, g.A[r * GUARD_N:][:GUARD_N])
		g.b[r] = len - .01
		g.weight[r] = cf(g, .WCONTACT) * pw^ * gate
	}
	return 0
}

// Box-constrained squared-hinge QP. Fixed cyclic coordinate sweeps, each
// coordinate uses at most eight safeguarded piecewise-Newton updates. Every
// iterate is feasible; no soft bound rows or post-solve clipping. h is lower
// triangular on entry. Work O(sweeps*n*(n+8*rows)), no allocation.
guard_box :: proc(n, m, sweeps: int, h, g, a, b, w, lower, upper: []f64, x: []f64, s: ^Guard_Box_Scratch) -> int {
	if n < 1 || n > GUARD_N || m < 0 || m > GUARD_MMAX || sweeps < 1 {
		return -1
	}
	hs, hx, res, at := s.hs[:], s.hx[:], s.res[:], s.at[:]
	for i in 0 ..< n {
		if lower[i] > upper[i] || !(h[i * n + i] > 0) {
			return -2
		}
		x[i] = max2(lower[i], min2(upper[i], 0))
		for j in 0 ..< n {
			hs[i * n + j] = i >= j ? h[i * n + j] : h[j * n + i]
		}
		for r in 0 ..< m {
			at[i * m + r] = a[r * n + i]
		}
	}
	for i in 0 ..< n {
		hx[i] = g[i] + dotn(hs[i * n:][:n], x[:n])
	}
	for r in 0 ..< m {
		if !(w[r] > 0) {
			return -3
		}
		res[r] = b[r] - dotn(a[r * n:][:n], x[:n])
	}
	for _ in 0 ..< sweeps {
		for i in 0 ..< n {
			lo, hi := lower[i] - x[i], upper[i] - x[i]
			v: f64 = 0
			base, diag := hx[i], hs[i * n + i]
			ai := at[i * m:]
			for _ in 0 ..< 8 {
				grad, curvature := base + diag * v, diag
				for r in 0 ..< m {
					e := res[r] - ai[r] * v
					if e > 0 {
						grad -= w[r] * ai[r] * e
						curvature += w[r] * ai[r] * ai[r]
					}
				}
				if abs(grad) < 1e-10 || (v == lo && grad >= 0) || (v == hi && grad <= 0) {
					break
				}
				if grad > 0 {
					hi = v
				} else {
					lo = v
				}
				v = max2(lo, min2(hi, v - grad / curvature))
			}
			// Roundoff aside each update minimizes a convex 1D objective. The
			// final bounded inner step is accepted only if it decreases it.
			change := base * v + .5 * diag * v * v
			for r in 0 ..< m {
				e, en := max2(0, res[r]), max2(0, res[r] - ai[r] * v)
				change += .5 * w[r] * (en * en - e * e)
			}
			if change > 1e-12 {
				v = 0
			}
			x[i] += v
			for j in 0 ..< n {
				hx[j] += hs[i * n + j] * v
			}
			for r in 0 ..< m {
				res[r] -= ai[r] * v
			}
		}
	}
	return 0
}

// Inverse of the exact discrete stopping distance:
// d = u + max(u-a,0) + max(u-2a,0) + ... . A continuous stopping
// approximation underestimates this by up to a/8 near a joint bound.
@(private = "file")
stop_speed :: proc(distance, acceleration: f64) -> f64 {
	d := max2(0, distance)
	n := math.floor((math.sqrt(1 + 8 * d / acceleration) - 1) * .5)
	return d / (n + 1) + .5 * acceleration * n
}

@(private = "file")
joint_limit :: proc(g: ^Guard, j: int) -> f64 {
	deg: f64
	if j == 3 || j == 6 || j == 9 {
		deg = cf(g, .SPINELIMIT) / 3
	} else if j == 12 || j == 15 {
		deg = cf(g, .NECKLIMIT)
	} else if j == 1 || j == 2 {
		deg = cf(g, .HIPLIMIT)
	} else if j == 20 || j == 21 {
		deg = cf(g, .WRISTLIMIT)
	} else if j >= 13 {
		deg = min2(75, cf(g, .ARMLIMIT) + cf(g, .LIMITGAIN) * max2(0, g.p.arm_extra[(j == 14 || j == 17 || j == 19) ? 1 : 0] - cf(g, .CLEARANCEBAND)))
	} else {
		deg = cf(g, .LEGLIMIT)
	}
	// Inscribed component box: ||delta_j|| <= degree limit. In particular the
	// sum of the three spine norms <= SPINELIMIT, regardless of input pose.
	return deg * (PI / 180) / math.sqrt(f64(3.0))
}

// target and source are windows of horizon+1 local poses ([nj] matrices each,
// relative to bind). out gets the 21 local rotation residuals, pose_out the
// corrected local pose (zero deltas keep the input bits). A failing return
// (negative) must never be taken as output.
@(private = "file")
step_once :: proc(g: ^Guard, target, source: [][9]f64, horizon: int, out: ^[GUARD_N]f64, pose_out: [][9]f64, stats: ^Guard_Stats) -> int {
	if g == nil || horizon < 0 || horizon >= GUARD_WINDOW {
		return -1
	}
	p, s := g.p, g.src
	stats^ = {}
	rr := [3]f64{cf(g, .RHO), cf(g, .RHOHAND), cf(g, .RHOFOREARM)}
	for i in 0 ..< (horizon + 1) * p.nj {
		for v in target[i] {
			if math.is_nan(v) || math.is_inf(v) {
				return -4
			}
		}
	}
	for i in 0 ..< (horizon + 1) * s.nj {
		for v in source[i] {
			if math.is_nan(v) || math.is_inf(v) {
				return -4
			}
		}
	}
	for i := g.available + 1; i <= g.frame + horizon; i += 1 {
		offset := i - g.frame
		slot := i % GUARD_WINDOW
		if offset < 0 {
			return -2
		}
		fk(s, source[offset * s.nj:][:s.nj], nil, &g.source)
		skin(s, &g.source)
		distances(s, &g.source, rr, int(cf(g, .DENSITY)), cf(g, .DENSENEAR), &g.dist)
		for k in 0 ..< p.np {
			gap := g.dist.clear[k]
			depth := max2(0, -gap)
			g.allow[slot][k] = (p.pairs[k][2] == 6 ? .04 : .003) + cf(g, .SOURCEALLOW) * depth
			g.history[k] = ((g.history[k] << 1) | u32(gap < .015)) & 31
			g.contact[slot][k] = g.history[k] != 0
			hand := s.pairs[k][0] == 6 || s.pairs[k][0] == 7
			g.runs[k] = hand && gap < .008 ? g.runs[k] + 1 : 0
			g.pull[slot][k] = g.runs[k] >= 12 || (len(g.pull_input) > 0 && g.pull_input[i % len(g.pull_input)][k])
		}
		stats.queries += f64(g.source.queries)
		stats.dense_pairs += f64(g.source.dense_pairs)
		stats.source_frames += 1
		g.available = i
	}
	fk(p, target[:p.nj], &g.prev, &g.current)
	fk(p, target[:p.nj], nil, &g.ref)
	if horizon != 0 {
		fk(p, target[horizon * p.nj:][:p.nj], &g.prev, &g.future)
		fk(p, target[horizon * p.nj:][:p.nj], nil, &g.future_ref)
	}
	skin(p, &g.current)
	if horizon != 0 {
		skin(p, &g.future)
	}
	stats.near_pairs = f64(g.current.pairs_near)
	stats.skinned = f64(g.current.skinned)
	if g.current.pairs_near == 0 && (horizon == 0 || g.future.pairs_near == 0) && dotn(g.prev[:], g.prev[:]) == 0 && dotn(g.velocity[:], g.velocity[:]) == 0 {
		out^ = {}
		copy(pose_out[:p.nj], target[:p.nj])
		g.prev2 = {}
		g.old_ee = {}
		g.old_ee2 = {}
		g.urg = 0
		for f in 0 ..< 2 {
			for k in 0 ..< p.np {
				g.pull_weight[f][k] *= 1 - cf(g, .FADE)
				for u in 0 ..< CAND {
					g.activation[f][k][u] *= 1 - cf(g, .FADE)
				}
			}
		}
		if cf(g, .XI) > 0 {
			copy(g.old_ref.r, g.ref.r)
			copy(g.old_ref.j, g.ref.j)
			for &r in g.old_ref.ready {
				r = false
			}
		}
		copy(g.oldallow[:p.np], g.allow[g.frame % GUARD_WINDOW][:p.np])
		g.frame += 1
		stats.idle = 1
		return 0
	}
	g.rows = 0
	if cf(g, .URGTAU) > 0 {
		g.urg *= 1 - 1 / cf(g, .URGTAU)
	}
	for f in 0 ..< 1 + int(horizon > 0) {
		frame := g.frame + (f != 0 ? horizon : 0)
		geo := f != 0 ? &g.future : &g.current
		distances(p, geo, rr, int(cf(g, .DENSITY)), cf(g, .DENSENEAR), &g.dist)
		stats.queries += f64(geo.queries)
		stats.dense_pairs += f64(geo.dense_pairs)
		if cf(g, .URGD1) > cf(g, .URGD0) {
			// Hand/forearm penetration into the torso; soft tissue cannot
			// absorb it. Take the larger current/future urgency, rise
			// immediately and decay with URGTAU.
			worst: f64 = 0
			for k in 0 ..< p.np {
				a := p.pairs[k][0]
				if a >= 4 && a <= 7 && p.pairs[k][1] == 0 && g.dist.a[k][0] >= 0 {
					worst = max2(worst, -(g.dist.value[k][0] + g.allow[frame % GUARD_WINDOW][k] - cf(g, .EPS)))
				}
			}
			g.urg = max2(g.urg, min2(1, max2(0, (worst - cf(g, .URGD0)) / (cf(g, .URGD1) - cf(g, .URGD0)))))
		}
		rc := rows(g, geo, f != 0 ? &g.future_ref : &g.ref, &g.dist, frame, f, &stats.switches)
		if rc != 0 {
			return rc - 10
		}
	}
	objective(g)
	lower, upper: [GUARD_N]f64
	uv := cf(g, .URGSPEED) > 1 ? 1 + g.urg * (cf(g, .URGSPEED) - 1) : 1
	ua := cf(g, .URGACC) > 1 ? 1 + g.urg * (cf(g, .URGACC) - 1) : 1
	for i in 0 ..< GUARD_N {
		limit := joint_limit(g, i / 3 + 1)
		lower[i] = -limit - g.prev[i]
		upper[i] = limit - g.prev[i]
		if cf(g, .MAXACC) > 0 && cf(g, .MAXSPEED) > 0 {
			a := ua * cf(g, .MAXACC) * (PI / 180) / (math.sqrt(f64(3.)) * cf(g, .FPS) * cf(g, .FPS))
			vmax := uv * cf(g, .MAXSPEED) * (PI / 180) / (math.sqrt(f64(3.)) * cf(g, .FPS))
			// Braking distance includes the next discrete frame. These bounds
			// outrank collision/contact costs, including impossible rows.
			vlo := max2(lower[i], -min2(vmax, stop_speed(-lower[i], a)))
			vhi := min2(upper[i], min2(vmax, stop_speed(upper[i], a)))
			hard_lo, hard_hi := lower[i], upper[i]
			lower[i] = max2(vlo, g.velocity[i] - a)
			upper[i] = min2(vhi, g.velocity[i] + a)
			if lower[i] > upper[i] {
				// Roundoff at a braking boundary.
				if lower[i] - upper[i] <= 1e-10 {
					lower[i] = .5 * (lower[i] + upper[i])
					upper[i] = lower[i]
				} else {
					// As urgency decays the speed bound tightens. Brake at the
					// current acceleration, keeping the hard joint bounds.
					v := g.velocity[i] > 0 ? g.velocity[i] - a : g.velocity[i] + a
					lower[i] = max2(hard_lo, min2(hard_hi, v))
					upper[i] = lower[i]
				}
			}
		}
	}
	if rc := guard_box(GUARD_N, g.rows, int(cf(g, .SWEEPS)), g.H[:], g.g[:], g.A[:], g.b[:], g.weight[:], lower[:], upper[:], g.x[:], &g.box); rc != 0 {
		return rc - 20
	}
	// Release unconstrained joints toward zero with the time constant,
	// subject to speed and acceleration bounds.
	held: [21]bool
	if cf(g, .RELEASE) > 0 {
		step: [GUARD_N]f64
		for i in 0 ..< GUARD_N {
			step[i] = min2(upper[i], max2(lower[i], -g.prev[i] / cf(g, .RELEASE)))
		}
		// Hold joints only when this release step would violate a constraint.
		for r in 0 ..< g.rows {
			if dotn(g.A[r * GUARD_N:][:GUARD_N], step[:]) >= g.b[r] {
				continue
			}
			for k in 0 ..< 21 {
				for a in 0 ..< 3 {
					if abs(g.A[r * GUARD_N + k * 3 + a]) > 1e-9 {
						held[k] = true
					}
				}
			}
		}
		for k in 0 ..< 21 {
			if !held[k] {
				for a in 0 ..< 3 {
					g.x[k * 3 + a] = step[k * 3 + a]
				}
			}
		}
	}
	for r in 0 ..< g.rows {
		slack := g.b[r] - dotn(g.A[r * GUARD_N:][:GUARD_N], g.x[:])
		capacity: f64 = 0
		for i in 0 ..< GUARD_N {
			capacity += g.A[r * GUARD_N + i] * (g.A[r * GUARD_N + i] > 0 ? upper[i] : lower[i])
		}
		stats.max_slack = max2(stats.max_slack, slack)
		stats.over_capacity += g.b[r] > capacity + .005 ? 1 : 0
	}
	for k in 0 ..< 21 {
		v: [3]f64
		norm: f64 = 0
		for a in 0 ..< 3 {
			i := k * 3 + a
			v[a] = g.prev[i] + g.x[i]
			norm += v[a] * v[a]
		}
		norm = math.sqrt(norm)
		if math.is_nan(norm) || math.is_inf(norm) {
			return -30
		}
		scale := norm > cf(g, .ZERO) ? 1 - cf(g, .ZERO) / norm : 0
		if cf(g, .SNAP) > 0 && !held[k] && norm < cf(g, .SNAP) * PI / 180 {
			scale = 0
		}
		for a in 0 ..< 3 {
			i := k * 3 + a
			out[i] = v[a] * scale
			g.prev2[i] = g.prev[i]
			g.prev[i] = out[i]
			vel := out[i] - g.prev2[i]
			stats.max_acceleration = max2(stats.max_acceleration, abs(vel - g.velocity[i]))
			g.velocity[i] = vel
			stats.max_correction = max2(stats.max_correction, abs(out[i]))
		}
	}
	for j in 0 ..< p.nj {
		k := p.slot[j]
		if k < 0 || (out[3 * k] == 0 && out[3 * k + 1] == 0 && out[3 * k + 2] == 0) {
			pose_out[j] = target[j]
		} else {
			r, _ := guard_exp({out[3 * k], out[3 * k + 1], out[3 * k + 2]})
			pose_out[j] = mm(target[j], r)
		}
	}
	if cf(g, .POSVEL) + cf(g, .POSACC) > 0 {
		fk(p, target[:p.nj], out, &g.current)
		for e in 0 ..< 10 {
			for l in 0 ..< 3 {
				g.old_ee2[e][l] = g.old_ee[e][l]
				g.old_ee[e][l] = g.current.j[p.sem[EE[e]]][l] - g.ref.j[p.sem[EE[e]]][l]
			}
		}
	}
	if cf(g, .XI) > 0 {
		copy(g.old_ref.r, g.ref.r)
		copy(g.old_ref.j, g.ref.j)
		for &r in g.old_ref.ready {
			r = false
		}
	}
	copy(g.oldallow[:p.np], g.allow[g.frame % GUARD_WINDOW][:p.np])
	for k in 0 ..< p.np {
		stats.pulls += g.pull[g.frame % GUARD_WINDOW][k] ? 1 : 0
	}
	g.frame += 1
	stats.rows = f64(g.rows)
	return 0
}

// One output frame (guard_step). The first frame has no history, so the
// speed limits would make a pose that already penetrates climb out over
// several output frames: it settles on it first.
guard_step :: proc(g: ^Guard, target, source: [][9]f64, horizon: int, out: ^[GUARD_N]f64, pose_out: [][9]f64, stats: ^Guard_Stats) -> int {
	if g == nil {
		return -1
	}
	if g.frame == 0 {
		for _ in 0 ..< int(cf(g, .SETTLE)) {
			if rc := step_once(g, target, source, horizon, out, pose_out, stats); rc != 0 {
				return rc
			}
		}
	}
	return step_once(g, target, source, horizon, out, pose_out, stats)
}

// The diagnostic the reference's guard_geometry gives, with the step's own
// grid and gates at full density and each pair's soft budget (rho for the
// body, rho_hand for a hand, rho_forearm for a forearm on the torso): every
// pair's raw gap and its clearance after the soft budget, in metres
// (negative: penetrating). scratch is reused between calls.
Guard_Probe :: struct {
	geo:  Geo,
	dist: Dist,
}

guard_probe_make :: proc(p: ^Guard_Pack, allocator := context.allocator) -> ^Guard_Probe {
	context.allocator = allocator
	probe := new(Guard_Probe)
	geo_make(&probe.geo, p)
	return probe
}

guard_probe_free :: proc(probe: ^Guard_Probe, allocator := context.allocator) {
	context.allocator = allocator
	geo_free(&probe.geo)
	free(probe)
}

guard_probe :: proc(probe: ^Guard_Probe, p: ^Guard_Pack, pose: [][9]f64, rho: [3]f64, gap, clear: []f64) {
	o := &probe.geo
	for &h in o.hint {
		for &v in h {
			v = 0
		}
	}
	fk(p, pose, nil, o)
	skin(p, o)
	distances(p, o, rho, 2, .04, &probe.dist)
	copy(gap[:p.np], probe.dist.gap[:p.np])
	copy(clear[:p.np], probe.dist.clear[:p.np])
}
