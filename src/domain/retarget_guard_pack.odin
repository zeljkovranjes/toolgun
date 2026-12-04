package domain

import "core:math"
import "core:slice"

// Retarget Guard's pack builder: a port of character.py's build_character
// (MIT, github.com/zhuyifeiabcd1/retarget-guard). Part membership comes from
// the skin weights; query and collider surfaces are picked by farthest-point
// sampling (seeded as NumPy's default_rng does) and keep their four
// strongest influences; soft thickness is a part's fraction of the distance
// to its bone segments. Arithmetic is in float32 where the reference's is.

// The 22 body semantics, in the reference's order.
GUARD_SEMANTICS :: [22]string{"pelvis", "l_hip", "r_hip", "spine1", "l_knee", "r_knee", "spine2", "l_ankle", "r_ankle", "spine3", "l_foot", "r_foot", "neck", "l_collar", "r_collar", "head", "l_shoulder", "r_shoulder", "l_elbow", "r_elbow", "l_wrist", "r_wrist"}
// Its 14 body parts: torso head l_uarm r_uarm l_farm r_farm l_hand r_hand
// l_thigh r_thigh l_shin r_shin l_foot r_foot.
GUARD_PARTS :: 14
@(private = "file")
BODY_PART := [22]int{0, 8, 9, 0, 10, 11, 0, 12, 13, 0, 12, 13, 1, 0, 0, 1, 2, 3, 4, 5, 6, 7}
@(private = "file")
Q_COUNT := [14]int{0, 0, 60, 60, 60, 60, 60, 60, 100, 100, 70, 70, 50, 50}
@(private = "file")
B_COUNT := [14]int{1000, 350, 250, 250, 200, 200, 220, 220, 450, 450, 280, 280, 220, 220}
GUARD_MAX_DEPTH :: [14]f64{.30, .13, .10, .10, .08, .08, .05, .05, .18, .18, .10, .10, .08, .08}
@(private = "file")
SOFT_F := [14]f32{.25, .03, .35, .35, .25, .25, .10, .10, .35, .35, .20, .20, .10, .10}
@(private = "file")
SEGS := [14][][2]int{{{0, 3}, {3, 6}, {6, 9}, {9, 12}, {9, 13}, {9, 14}}, {{12, 15}}, {{16, 18}}, {{17, 19}}, {{18, 20}}, {{19, 21}}, {{20, 20}}, {{21, 21}}, {{1, 4}}, {{2, 5}}, {{4, 7}}, {{5, 8}}, {{7, 10}}, {{8, 11}}}

// The directed pairs (query part, collider part, kind) the guard checks.
guard_pairs :: proc(allocator := context.allocator) -> [][3]int {
	out := make([dynamic][3]int, 0, 64, allocator)
	// torso head l_uarm r_uarm l_farm r_farm l_hand r_hand l_thigh r_thigh l_shin r_shin l_foot r_foot
	arm :: proc(side, which: int) -> int {return 2 + 2 * which + side}
	leg :: proc(side, which: int) -> int {return 8 + 2 * which + side}
	for side in 0 ..< 2 {
		other := 1 - side
		for a in 0 ..< 3 {
			append(&out, [3]int{arm(side, a), 0, 0}, [3]int{arm(side, a), 1, 1})
		}
		for a in 1 ..< 3 {
			for l in ([4]int{8, 9, 10, 11}) {
				append(&out, [3]int{arm(side, a), l, 2})
			}
			for a2 in 1 ..< 3 {
				append(&out, [3]int{arm(side, a), arm(other, a2), 3})
			}
		}
		for l in 1 ..< 3 {
			for l2 in 0 ..< 3 {
				append(&out, [3]int{leg(side, l), leg(other, l2), 4})
			}
			append(&out, [3]int{leg(side, l), 0, 5})
		}
	}
	append(&out, [3]int{8, 9, 6})
	return out[:]
}

// What build_character takes: a skinned mesh in bind, the skeleton (parents
// before children), and the joints playing the 22 semantics. Weights are per
// vertex lists (any length, joints ascending) in influence_*, rows given by
// influence_start (len = vertices + 1). rest_basis may be empty (identity).
Guard_Body :: struct {
	vertices:          [][3]f32,
	faces:             [][3]int,
	influence_start:   []int,
	influence_joint:   []int,
	influence_weight:  []f64,
	parents:           []int,
	rest_joints:       [][3]f32,
	rest_basis:        [][9]f32,
	semantic:          [22]int,
}

// A built character: the pack and the full mesh fields Layer 2 uses.
Guard_Character :: struct {
	pack:        ^Guard_Pack,
	// The pack's sampled vertices, as indices into the body's vertices.
	vertex_ids:  []int,
	local_basis: [][9]f32,
	local_offset: [][3]f32,
	mesh_part:   []int,
	mesh_soft:   []f32,
	mesh_wi:     [][4]int,
	mesh_weight: [][4]f32,
	sample_normals: [][3]f32,
	sample_soft: []f32,
}

guard_character_free :: proc(c: ^Guard_Character, allocator := context.allocator) {
	context.allocator = allocator
	guard_pack_free(c.pack)
	delete(c.vertex_ids)
	delete(c.local_basis)
	delete(c.local_offset)
	delete(c.mesh_part)
	delete(c.mesh_soft)
	delete(c.mesh_wi)
	delete(c.mesh_weight)
	delete(c.sample_normals)
	delete(c.sample_soft)
	c^ = {}
}

// NumPy's PCG64 as default_rng(seed) starts it, for the seeds the builder
// uses (SeedSequence's output, fixed), and integers(n)'s first draw:
// Lemire's bounded 32-bit method on the low then high half of each 64-bit
// output.
@(private = "file")
Pcg :: struct {
	state, inc: u128,
	half:       u32,
	has_half:   bool,
}

@(private = "file")
pcg_seeded :: proc(seed: int) -> Pcg {
	switch seed {
	case 0:
		return {state = 0x1aa1b5345996452d09585eb7a69561e3, inc = 0x418ddadb3af71a82588133bc447873a9}
	case 1:
		return {state = 0x9c5b484bfedb756c2a6e7d6f320fbc7e, inc = 0x922af2da2645f895a19857b95740937b}
	}
	panic("guard: only seeds 0 and 1 are fixed")
}

@(private = "file")
pcg_next64 :: proc(r: ^Pcg) -> u64 {
	r.state = r.state * 0x2360ED051FC65DA44385DF649FCCF645 + r.inc
	x := u64(r.state >> 64) ~ u64(r.state & 0xFFFFFFFFFFFFFFFF)
	rot := u64(r.state >> 122)
	return (x >> rot) | (x << ((64 - rot) & 63))
}

@(private = "file")
pcg_next32 :: proc(r: ^Pcg) -> u32 {
	if r.has_half {
		r.has_half = false
		return r.half
	}
	next := pcg_next64(r)
	r.has_half = true
	r.half = u32(next >> 32)
	return u32(next & 0xFFFFFFFF)
}

// default_rng(seed).integers(n): the first draw of a fresh generator.
guard_rng_integer :: proc(seed, n: int) -> int {
	r := pcg_seeded(seed)
	rng := u64(n - 1)
	if rng == 0 {
		return 0
	}
	assert(rng < 0xFFFFFFFF)
	excl := rng + 1
	m := u64(pcg_next32(&r)) * excl
	leftover := m & 0xFFFFFFFF
	if leftover < excl {
		threshold := (0xFFFFFFFF - rng) % excl
		for leftover < threshold {
			m = u64(pcg_next32(&r)) * excl
			leftover = m & 0xFFFFFFFF
		}
	}
	return int(m >> 32)
}

@(private = "file")
norm32 :: #force_inline proc(a, b: [3]f32) -> f32 {
	d := a - b
	s := d[0] * d[0]
	s += d[1] * d[1]
	s += d[2] * d[2]
	return math.sqrt(s)
}

// Farthest-point sampling of count of points (_fps).
@(private = "file")
fps :: proc(points: [][3]f32, count, seed: int, allocator := context.allocator) -> []int {
	if len(points) <= count {
		ids := make([]int, len(points), allocator)
		for &v, i in ids {
			v = i
		}
		return ids
	}
	ids := make([]int, count, allocator)
	ids[0] = guard_rng_integer(seed, len(points))
	distance := make([]f32, len(points), context.temp_allocator)
	for p, i in points {
		distance[i] = norm32(p, points[ids[0]])
	}
	for c in 1 ..< count {
		best := 0
		for d, i in distance {
			if d > distance[best] {
				best = i
			}
		}
		ids[c] = best
		for p, i in points {
			distance[i] = min(distance[i], norm32(p, points[best]))
		}
	}
	return ids
}

// Area-weighted outward normals (vertex_normals), in float32.
guard_vertex_normals :: proc(v: [][3]f32, faces: [][3]int, allocator := context.allocator) -> [][3]f32 {
	n := make([][3]f32, len(v), allocator)
	fn := make([][3]f32, len(faces), context.temp_allocator)
	for f, i in faces {
		a, b := v[f[1]] - v[f[0]], v[f[2]] - v[f[0]]
		fn[i] = {a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]}
	}
	for k in 0 ..< 3 {
		for f, i in faces {
			n[f[k]] += fn[i]
		}
	}
	for &x in n {
		x /= max(norm32(x, {}), 1e-12)
	}
	return n
}

@(private = "file")
mat3_t_mul :: proc(a, b: [9]f32) -> (o: [9]f32) {
	// a^T b
	for i in 0 ..< 3 {
		for j in 0 ..< 3 {
			o[3 * i + j] = a[i] * b[j] + a[3 + i] * b[3 + j] + a[6 + i] * b[6 + j]
		}
	}
	return
}

// Builds the pack from a body (build_character). ok is false, with a reason,
// where the reference raises.
guard_build_character :: proc(body: Guard_Body, allocator := context.allocator) -> (c: Guard_Character, reason: string, ok: bool) {
	context.allocator = allocator
	nv, nj := len(body.vertices), len(body.parents)
	if nj < 22 || len(body.rest_joints) != nj {
		return {}, "expected 22 or more joints", false
	}
	for p, j in body.parents {
		if p < -1 || p >= j {
			return {}, "joints must come after their parents", false
		}
	}
	sem := body.semantic
	for k in 0 ..< 22 {
		if sem[k] < 0 || sem[k] >= nj {
			return {}, "a body semantic is not a joint", false
		}
		for a in 0 ..< k {
			if sem[a] == sem[k] {
				return {}, "body semantics must be distinct joints", false
			}
		}
	}
	if nv == 0 || len(body.influence_start) != nv + 1 {
		return {}, "expected vertices and their weights", false
	}
	w_of :: proc(body: Guard_Body, i: int) -> ([]int, []f64) {
		s, e := body.influence_start[i], body.influence_start[i + 1]
		return body.influence_joint[s:e], body.influence_weight[s:e]
	}
	// Bad rows are dropped; the reference allows 1% (more is an error).
	valid := make([]bool, nv, context.temp_allocator)
	removed_v := 0
	for i in 0 ..< nv {
		ok_row := true
		for x in body.vertices[i] {
			ok_row &&= !math.is_nan(x) && !math.is_inf(x)
		}
		js, ws := w_of(body, i)
		sum: f64 = 0
		for wv, z in ws {
			ok_row &&= wv >= 0 && !math.is_inf(wv) && js[z] >= 0 && js[z] < nj
			sum += wv
		}
		valid[i] = ok_row && sum > 0
		removed_v += int(!valid[i])
	}
	removed_f := 0
	faces := make([dynamic][3]int, 0, len(body.faces), context.temp_allocator)
	remap := make([]int, nv, context.temp_allocator)
	ids := make([dynamic]int, 0, nv, context.temp_allocator)
	for i in 0 ..< nv {
		remap[i] = -1
		if valid[i] {
			remap[i] = len(ids)
			append(&ids, i)
		}
	}
	for f in body.faces {
		if f[0] < 0 || f[1] < 0 || f[2] < 0 || f[0] >= nv || f[1] >= nv || f[2] >= nv || !valid[f[0]] || !valid[f[1]] || !valid[f[2]] {
			removed_f += 1
			continue
		}
		append(&faces, [3]int{remap[f[0]], remap[f[1]], remap[f[2]]})
	}
	if f64(removed_v) > .01 * f64(nv) || f64(removed_f) > .01 * f64(len(body.faces)) || len(faces) == 0 {
		return {}, "systematic invalid mesh vertices, weights or faces", false
	}
	n := len(ids)
	v := make([][3]f32, n, context.temp_allocator)
	for id, i in ids {
		v[i] = body.vertices[id]
	}
	joints := body.rest_joints
	basis := make([][9]f32, nj, context.temp_allocator)
	for j in 0 ..< nj {
		basis[j] = len(body.rest_basis) == nj ? body.rest_basis[j] : {1, 0, 0, 0, 1, 0, 0, 0, 1}
	}
	lb := make([][9]f32, nj)
	lo := make([][3]f32, nj)
	for p, j in body.parents {
		if p < 0 {
			lb[j] = basis[j]
			lo[j] = joints[j]
		} else {
			lb[j] = mat3_t_mul(basis[p], basis[j])
			d := joints[j] - joints[p]
			for i in 0 ..< 3 {
				lo[j][i] = basis[p][i] * d[0] + basis[p][3 + i] * d[1] + basis[p][6 + i] * d[2]
			}
		}
	}
	// Each joint's part: its own semantic's, else its closest mapped
	// ancestor's.
	bp := make([]int, nj, context.temp_allocator)
	for p, j in body.parents {
		bp[j] = p >= 0 ? bp[p] : 0
		for k in 0 ..< 22 {
			if sem[k] == j {
				bp[j] = BODY_PART[k]
			}
		}
	}
	labels := make([]int, n)
	purity := make([]f64, n, context.temp_allocator)
	for id, i in ids {
		js, ws := w_of(body, id)
		pw: [14]f64
		sum: f64 = 0
		for wv, z in ws {
			pw[bp[js[z]]] += wv
			sum += wv
		}
		best := 0
		for a in 0 ..< 14 {
			pw[a] /= sum
			if pw[a] > pw[best] {
				best = a
			}
		}
		labels[i] = best
		purity[i] = pw[best]
	}
	sj: [22][3]f32
	for k in 0 ..< 22 {
		sj[k] = joints[sem[k]]
	}
	qi := make([dynamic]int, 0, 1024, context.temp_allocator)
	bi := make([dynamic]int, 0, 8192, context.temp_allocator)
	sel := make([dynamic]int, 0, n, context.temp_allocator)
	pts := make([dynamic][3]f32, 0, n, context.temp_allocator)
	pick :: proc(sel: []int, v: [][3]f32, pts: ^[dynamic][3]f32, count, seed: int, into: ^[dynamic]int) {
		clear(pts)
		for i in sel {
			append(pts, v[i])
		}
		chosen := fps(pts[:], count, seed, context.temp_allocator)
		for c in chosen {
			append(into, sel[c])
		}
	}
	for p in 0 ..< 14 {
		if Q_COUNT[p] != 0 {
			clear(&sel)
			for i in 0 ..< n {
				if labels[i] == p && purity[i] >= .9 {
					append(&sel, i)
				}
			}
			if p == 2 || p == 3 {
				a, b := p == 2 ? 16 : 17, p == 2 ? 18 : 19
				axis := sj[b] - sj[a]
				aa := axis[0] * axis[0] + axis[1] * axis[1] + axis[2] * axis[2]
				if aa < 1e-12 {
					return {}, "zero-length upper arm", false
				}
				kept := 0
				for i in sel {
					d := v[i] - sj[a]
					if (d[0] * axis[0] + d[1] * axis[1] + d[2] * axis[2]) / aa > .35 {
						sel[kept] = i
						kept += 1
					}
				}
				resize(&sel, kept)
			}
			if len(sel) == 0 {
				return {}, "no high-purity query surface for a body part", false
			}
			pick(sel[:], v, &pts, Q_COUNT[p], 0, &qi)
		}
		clear(&sel)
		for i in 0 ..< n {
			if labels[i] == p && purity[i] >= .6 {
				append(&sel, i)
			}
		}
		if len(sel) == 0 {
			return {}, "no collider surface for a body part", false
		}
		pick(sel[:], v, &pts, B_COUNT[p], 1, &bi)
	}
	// Four strongest influences (a stable sort of the dense row: ties and
	// the zero-weight rest by joint index), renormalised in float32.
	mesh_wi := make([][4]int, n)
	mesh_weight := make([][4]f32, n)
	Influence :: struct {
		joint:  int,
		weight: f64,
	}
	row := make([dynamic]Influence, 0, 16, context.temp_allocator)
	for id, i in ids {
		js, ws := w_of(body, id)
		clear(&row)
		for wv, z in ws {
			merged := false
			for &r in row {
				if r.joint == js[z] {
					r.weight += wv
					merged = true
				}
			}
			if !merged {
				append(&row, Influence{js[z], wv})
			}
		}
		slice.stable_sort_by(row[:], proc(a, b: Influence) -> bool {
			if a.weight != b.weight {
				return a.weight > b.weight
			}
			return a.joint < b.joint
		})
		top: [4]Influence
		got := 0
		for r in row {
			if got < 4 && r.weight > 0 {
				top[got] = r
				got += 1
			}
		}
		// Zero-weight columns, lowest joint first, as the dense sort gives.
		for j := 0; got < 4 && j < nj; j += 1 {
			used := false
			for t in top[:got] {
				used ||= t.joint == j
			}
			if !used {
				top[got] = {j, 0}
				got += 1
			}
		}
		sum: f64 = 0
		for t in top {
			sum += t.weight
		}
		for t, z in top {
			mesh_wi[i][z] = t.joint
			mesh_weight[i][z] = f32(t.weight / sum)
		}
	}
	normals := guard_vertex_normals(v, faces[:], context.temp_allocator)
	soft := guard_soft_thickness(v, labels, sj)
	// The pack: queries first, then colliders.
	ns := len(qi) + len(bi)
	vertex_ids := make([]int, ns)
	sv := make([][3]f64, ns, context.temp_allocator)
	sn := make([][3]f64, ns, context.temp_allocator)
	swi := make([][4]int, ns, context.temp_allocator)
	sw := make([][4]f64, ns, context.temp_allocator)
	ssoft := make([]f64, ns, context.temp_allocator)
	spart := make([]int, ns, context.temp_allocator)
	squery := make([]int, ns, context.temp_allocator)
	sample_normals := make([][3]f32, ns)
	sample_soft := make([]f32, ns)
	for k in 0 ..< ns {
		i := k < len(qi) ? qi[k] : bi[k - len(qi)]
		vertex_ids[k] = ids[i]
		for l in 0 ..< 3 {
			sv[k][l] = f64(v[i][l])
			sn[k][l] = f64(normals[i][l])
		}
		sample_normals[k] = normals[i]
		sample_soft[k] = soft[i]
		swi[k] = mesh_wi[i]
		for z in 0 ..< 4 {
			sw[k][z] = f64(mesh_weight[i][z])
		}
		ssoft[k] = f64(soft[i])
		spart[k] = labels[i]
		squery[k] = k < len(qi) ? 1 : 0
	}
	lb64 := make([][9]f64, nj, context.temp_allocator)
	rb64 := make([][9]f64, nj, context.temp_allocator)
	lo64 := make([][3]f64, nj, context.temp_allocator)
	rj64 := make([][3]f64, nj, context.temp_allocator)
	for j in 0 ..< nj {
		for i in 0 ..< 9 {
			lb64[j][i] = f64(lb[j][i])
			rb64[j][i] = f64(basis[j][i])
		}
		for i in 0 ..< 3 {
			lo64[j][i] = f64(lo[j][i])
			rj64[j][i] = f64(joints[j][i])
		}
	}
	pairs := guard_pairs(context.temp_allocator)
	pack, pack_ok := guard_pack_make(body.parents, sem, lb64, lo64, rb64, rj64, sv, swi, sw, sn, ssoft, spart, squery, pairs, GUARD_MAX_DEPTH)
	if !pack_ok {
		return {}, "invalid character pack", false
	}
	// The mesh fields keep the body's own vertex numbering (dropped rows
	// get no part).
	mesh_part := make([]int, nv)
	mesh_soft := make([]f32, nv)
	full_wi := make([][4]int, nv)
	full_w := make([][4]f32, nv)
	for i in 0 ..< nv {
		mesh_part[i] = -1
	}
	for id, i in ids {
		mesh_part[id] = labels[i]
		mesh_soft[id] = soft[i]
		full_wi[id] = mesh_wi[i]
		full_w[id] = mesh_weight[i]
	}
	delete(labels)
	delete(mesh_wi)
	delete(mesh_weight)
	delete(soft)
	return {pack = pack, vertex_ids = vertex_ids, local_basis = lb, local_offset = lo, mesh_part = mesh_part, mesh_soft = mesh_soft, mesh_wi = full_wi, mesh_weight = full_w, sample_normals = sample_normals, sample_soft = sample_soft}, "", true
}

// Each vertex's soft thickness: its part's fraction of the distance to the
// nearest of the part's bone segments (soft_thickness), in float32.
guard_soft_thickness :: proc(v: [][3]f32, labels: []int, sj: [22][3]f32, allocator := context.allocator) -> []f32 {
	out := make([]f32, len(v), allocator)
	for x, i in v {
		part := labels[i]
		best: f32 = max(f32)
		for s in SEGS[part] {
			origin, axis := sj[s[0]], sj[s[1]] - sj[s[0]]
			d := x - origin
			t := d[0] * axis[0]
			t += d[1] * axis[1]
			t += d[2] * axis[2]
			aa := axis[0] * axis[0]
			aa += axis[1] * axis[1]
			aa += axis[2] * axis[2]
			u := clamp(t / max(aa, 1e-9), 0, 1)
			best = min(best, norm32(x, origin + u * axis))
		}
		out[i] = SOFT_F[part] * best
	}
	return out
}
