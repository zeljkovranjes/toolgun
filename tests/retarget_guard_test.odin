package tests

import "core:encoding/endian"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/domain"

// The reference package's own arrays and results, dumped on the VM from
// retarget-guard's demo (two CC0 MPFB bodies and its procedural belly-touch
// motion): see ~/.cache/rguard/ref/dump.py.
@(private = "file")
GUARD_DEMO :: "/tmp/toolgun-fixtures/retarget_guard/demo_ref.bin"

@(private = "file")
Ref_Array :: struct {
	dims: []int,
	f:    []f64,
	i:    []i64,
}

@(private = "file")
read_ref :: proc(path: string) -> (out: map[string]Ref_Array, ok: bool) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {
		return
	}
	at := 0
	u32_at :: proc(d: []u8, at: ^int) -> int {
		v, _ := endian.get_u32(d[at^:at^ + 4], .Little)
		at^ += 4
		return int(v)
	}
	for at < len(data) {
		n := u32_at(data, &at)
		name := string(data[at:at + n])
		at += n
		code := data[at]
		at += 1
		ndim := u32_at(data, &at)
		a: Ref_Array
		a.dims = make([]int, ndim)
		total := 1
		for d in 0 ..< ndim {
			v, _ := endian.get_u64(data[at:at + 8], .Little)
			at += 8
			a.dims[d] = int(v)
			total *= int(v)
		}
		if code == 0 {
			a.f = (cast([^]f64)raw_data(data[at:]))[:total]
		} else {
			a.i = (cast([^]i64)raw_data(data[at:]))[:total]
		}
		at += total * 8
		out[name] = a
	}
	return out, true
}

@(private = "file")
ref_body :: proc(r: map[string]Ref_Array, which: string) -> (body: domain.Guard_Body) {
	key :: proc(which, name: string) -> string {return fmt.tprintf("%s.in.%s", which, name)}
	v := r[key(which, "vertices")]
	f := r[key(which, "faces")]
	w := r[key(which, "skin_weights")]
	par := r[key(which, "joint_parents")]
	rj := r[key(which, "rest_joints")]
	rb := r[key(which, "rest_basis")]
	sem := r[key(which, "semantic_map")]
	nv, nj := v.dims[0], par.dims[0]
	body.vertices = make([][3]f32, nv)
	for i in 0 ..< nv {
		for l in 0 ..< 3 {
			body.vertices[i][l] = f32(v.f[3 * i + l])
		}
	}
	body.faces = make([][3]int, f.dims[0])
	for i in 0 ..< f.dims[0] {
		for l in 0 ..< 3 {
			body.faces[i][l] = int(f.i[3 * i + l])
		}
	}
	body.influence_start = make([]int, nv + 1)
	joints := make([dynamic]int)
	weights := make([dynamic]f64)
	for i in 0 ..< nv {
		body.influence_start[i] = len(joints)
		for j in 0 ..< nj {
			if x := w.f[i * nj + j]; x != 0 {
				append(&joints, j)
				append(&weights, x)
			}
		}
	}
	body.influence_start[nv] = len(joints)
	body.influence_joint = joints[:]
	body.influence_weight = weights[:]
	body.parents = make([]int, nj)
	body.rest_joints = make([][3]f32, nj)
	body.rest_basis = make([][9]f32, nj)
	for j in 0 ..< nj {
		body.parents[j] = int(par.i[j])
		for l in 0 ..< 3 {
			body.rest_joints[j][l] = f32(rj.f[3 * j + l])
		}
		for l in 0 ..< 9 {
			body.rest_basis[j][l] = f32(rb.f[9 * j + l])
		}
	}
	for k in 0 ..< 22 {
		body.semantic[k] = int(sem.i[k])
	}
	return
}

// A pack from the reference's own pack arrays, so the solver is compared on
// identical inputs.
@(private = "file")
ref_pack :: proc(r: map[string]Ref_Array, which: string) -> ^domain.Guard_Pack {
	key :: proc(which, name: string) -> string {return fmt.tprintf("%s.pack.%s", which, name)}
	f3 :: proc(a: Ref_Array) -> [][3]f64 {return (cast([^][3]f64)raw_data(a.f))[:a.dims[0]]}
	f9 :: proc(a: Ref_Array) -> [][9]f64 {return (cast([^][9]f64)raw_data(a.f))[:a.dims[0]]}
	ints :: proc(a: Ref_Array) -> []int {
		out := make([]int, len(a.i))
		for v, i in a.i {
			out[i] = int(v)
		}
		return out
	}
	wi := r[key(which, "wi")]
	ns := wi.dims[0]
	wi4 := make([][4]int, ns)
	w4 := make([][4]f64, ns)
	for i in 0 ..< ns {
		for z in 0 ..< 4 {
			wi4[i][z] = int(wi.i[4 * i + z])
			w4[i][z] = r[key(which, "weights")].f[4 * i + z]
		}
	}
	semi := ints(r[key(which, "semantic_map")])
	sem: [22]int
	copy(sem[:], semi)
	p, ok := domain.guard_pack_make(ints(r[key(which, "parents")]), sem, f9(r[key(which, "local_basis")]), f3(r[key(which, "local_offset")]), f9(r[key(which, "rest_basis")]), f3(r[key(which, "rest_joints")]), f3(r[key(which, "vertices")]), wi4, w4, f3(r[key(which, "normals")]), r[key(which, "soft")].f, ints(r[key(which, "part")]), ints(r[key(which, "query")]), domain.guard_pairs(), domain.GUARD_MAX_DEPTH)
	assert(ok)
	return p
}

// Runs the demo motion through a target and source pack with lookahead L;
// the worst difference from the reference's deltas (radians), and whether
// every frame the reference left untouched is bit-identical here.
@(private = "file")
demo_stream :: proc(r: map[string]Ref_Array, target, source: ^domain.Guard_Pack, L: int) -> (worst: f64, untouched_exact: bool, frames: int) {
	m := r["motion.matrices"]
	frames = m.dims[0]
	nj := m.dims[1]
	poses := (cast([^][9]f64)raw_data(m.f))[:frames * nj]
	out := domain.guard_run_clip(target, source, poses, poses, frames, L, false, domain.GUARD_SETTINGS)
	defer domain.guard_result_free(&out)
	ref := r[fmt.tprintf("L%d.delta", L)]
	ref_pose := r[fmt.tprintf("L%d.pose", L)]
	untouched_exact = out.ok
	for f in 0 ..< frames {
		zero := true
		for i in 0 ..< 63 {
			worst = max(worst, abs(out.deltas[f][i] - ref.f[f * 63 + i]))
			zero &&= ref.f[f * 63 + i] == 0
		}
		if zero {
			for i in 0 ..< nj * 9 {
				untouched_exact &&= transmute(u64)out.poses[f * nj + i / 9][i % 9] == transmute(u64)poses[f * nj + i / 9][i % 9]
				untouched_exact &&= transmute(u64)ref_pose.f[f * nj * 9 + i] == transmute(u64)poses[f * nj + i / 9][i % 9]
			}
		}
	}
	return
}

// The port against the reference package on its own demo: the same pack
// from the bundled bodies, and the same corrected rotations for the demo
// motion with no lookahead and five frames of it.
@(test)
guard_matches_reference_demo :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	r, ok := read_ref(GUARD_DEMO)
	if !ok {
		return
	}
	// NumPy's default_rng(seed).integers(n), first draw.
	for c in ([?][3]int{{0, 100, 85}, {0, 1000, 850}, {0, 4321, 3675}, {0, 99999, 85061}, {1, 7, 3}, {1, 4321, 2044}, {1, 99999, 47318}}) {
		testing.expectf(t, domain.guard_rng_integer(c[0], c[1]) == c[2], "default_rng(%d).integers(%d)", c[0], c[1])
	}
	settings := r["settings"]
	cfg := transmute([domain.GUARD_CFG]f64)domain.GUARD_SETTINGS
	for v, i in settings.f {
		testing.expectf(t, cfg[i] == v, "setting %d: %v, reference %v", i, cfg[i], v)
	}
	packs: [2]domain.Guard_Character
	for which, k in ([2]string{"source", "target"}) {
		c, reason, built := domain.guard_build_character(ref_body(r, which))
		if !testing.expectf(t, built, "%s: %s", which, reason) {
			return
		}
		packs[k] = c
		key :: proc(which, name: string) -> string {return fmt.tprintf("%s.pack.%s", which, name)}
		ids := r[key(which, "vertex_ids")]
		same := len(ids.i) == len(c.vertex_ids)
		for v, i in ids.i {
			same &&= i < len(c.vertex_ids) && int(v) == c.vertex_ids[i]
		}
		testing.expectf(t, same, "%s: sampled vertices differ", which)
		if !same {
			continue
		}
		p := c.pack
		worst_w, worst_n, worst_soft, worst_v: f64
		for i in 0 ..< p.ns {
			testing.expect(t, p.part[i] == int(r[key(which, "part")].i[i]) && p.query[i] == int(r[key(which, "query")].i[i]))
			for z in 0 ..< 4 {
				testing.expect(t, p.wi[i][z] == int(r[key(which, "wi")].i[4 * i + z]))
				worst_w = max(worst_w, abs(p.w[i][z] - r[key(which, "weights")].f[4 * i + z]))
			}
			for l in 0 ..< 3 {
				worst_n = max(worst_n, abs(f64(c.sample_normals[i][l]) - r[key(which, "normals")].f[3 * i + l]))
			}
			worst_soft = max(worst_soft, abs(f64(c.sample_soft[i]) - r[key(which, "soft")].f[i]))
		}
		for j in 0 ..< p.nj {
			for l in 0 ..< 3 {
				worst_v = max(worst_v, abs(f64(c.local_offset[j][l]) - r[key(which, "local_offset")].f[3 * j + l]))
			}
			for l in 0 ..< 9 {
				worst_v = max(worst_v, abs(f64(c.local_basis[j][l]) - r[key(which, "local_basis")].f[9 * j + l]))
			}
		}
		clearance := r[key(which, "clearance")]
		fmt.printfln("guard parity, %s pack: %d samples identical; max |diff| weights %.3g, normals %.3g, soft %.3g m, bind %.3g; clearance %.6f/%.6f vs %.6f/%.6f", which, p.ns, worst_w, worst_n, worst_soft, worst_v, p.arm_extra[0], p.arm_extra[1], clearance.f[0], clearance.f[1])
		testing.expect(t, worst_w < 1e-7 && worst_n < 1e-5 && worst_soft < 1e-7 && worst_v < 1e-6)
		testing.expect(t, abs(p.arm_extra[0] - clearance.f[0]) < 1e-6 && abs(p.arm_extra[1] - clearance.f[1]) < 1e-6)
	}
	defer for &c in packs {
		domain.guard_character_free(&c)
	}
	ref_packs := [2]^domain.Guard_Pack{ref_pack(r, "source"), ref_pack(r, "target")}
	defer for p in ref_packs {
		domain.guard_pack_free(p)
	}
	for L in ([2]int{0, 5}) {
		// The solver on the reference's own packs, then on packs built here.
		worst, exact, frames := demo_stream(r, ref_packs[1], ref_packs[0], L)
		built_worst, built_exact, _ := demo_stream(r, packs[1].pack, packs[0].pack, L)
		fmt.printfln("guard parity, lookahead %d, %d frames: max |delta - reference| %.3g rad on the reference's packs, %.3g rad on packs built here; untouched frames bit-identical: %v, %v", L, frames, worst, built_worst, exact, built_exact)
		testing.expectf(t, worst < 1e-9 && exact, "lookahead %d: %.3g", L, worst)
		testing.expectf(t, built_worst < 1e-5 && built_exact, "lookahead %d, built packs: %.3g", L, built_worst)
	}
}
