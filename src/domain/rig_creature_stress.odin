// Finite/rest and deformation stress validation for creature skeletons.
// Measures rest-pose LBS reproduction, chain-budgeted combined multi-joint
// bend poses, and per-joint local 5-axis bend probes on touched triangles.
// Runs bounded local constraint-projected repair over failing combined and
// per-joint constraints while enforcing bounded short-edge variation and
// exact seam/canonical-weld invariance.
package domain

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

@(private = "file")
JOINT_PROBE_LIMIT :: 48

@(private = "file")
PROBES_PER_JOINT :: 5

@(private = "file")
MAX_ACTIVE_REPAIR_POSES :: JOINT_PROBE_LIMIT * PROBES_PER_JOINT + 6

@(private = "file")
MAX_EDIT_LOGICAL_VERTS :: 1600

@(private = "file")
MAX_CAND_BONES :: 10

@(private = "file")
Joint_Frame :: struct {
	twist_axis: [3]f32,
	bend_a:     [3]f32,
	bend_b:     [3]f32,
}

@(private = "file")
Creature_Pose :: struct {
	name:      string,
	role:      string,
	rotations: []quaternion128, // per bone local delta rotation
	set:       []bool,
}

@(private = "file")
Stress_Geom :: struct {
	faces:       [][]Rig_Bind_Triangle,
	adj:         []Rig_Adjacency,
	scale:       f32,
	fold_unit:   f32,
	is_fine:     bool,
	patches:     [][]i32,
	patch_count: int,
}

@(private = "file")
Logical_Edge :: struct {
	other: i32,
	len:   f32,
}

@(private = "file")
Logical_Mesh :: struct {
	n_logical: int,
	lvid:      [][]i32,         // [part][vert] -> logical id
	groups:    [][][2]i32,      // [lv] -> list of (part, vert) aliases
	pos:       [][3]f32,        // [lv] -> bind position
	adj:       [][]Logical_Edge, // [lv] -> unique logical edge neighbors
}

@(private)
creature_validate_and_repair :: proc(
	c: ^Rig_Character,
	bones: []Rig_Bone,
	weights: ^Rig_Weights,
	seams: Rig_Surface_Seams,
	canon: []i32,
	mesh_offsets: []int,
	diag: f32,
	scratch: runtime.Allocator,
	out_alloc: runtime.Allocator,
) -> (report: Rig_Validation_Report) {
	report.issues = make([dynamic]Rig_Validation_Issue, 0, 8, out_alloc)
	report.stress_tests = make([dynamic]Rig_Stress_Result, 0, 8, out_alloc)
	report.joint_stress_tests = make([dynamic]Rig_Stress_Result, 0, 32, out_alloc)

	// 1. Structural, weight-contract, and rest-pose LBS finite validation.
	validate_rest_and_structure(c, bones, weights^, seams, diag, &report, out_alloc)
	for issue in report.issues {
		if issue.error {
			return report
		}
	}
	if rig_cancelled() {
		add_report_issue(&report, "cancelled", RIG_CANCELLED, true, "", out_alloc)
		return report
	}

	// 2. Measure bind geometry (triangles, fineness, patch grid) and logical seam-weld graph.
	geom := build_stress_geom(c, diag, scratch)
	lmesh := build_logical_mesh(c, seams, canon, mesh_offsets, &geom, scratch)
	poseable, frames, chain_lens := analyze_creature_joints(bones, weights^, geom.faces, scratch)

	// 3. Build chain-budgeted combined multi-joint poses and sample joints for full probes.
	poses := build_combined_poses(bones, poseable, frames, chain_lens, scratch)
	sampled := sample_probe_joints(poseable, scratch)
	rig_progress_stage(.Validation, len(poses) + len(sampled))

	stress_results := measure_combined_poses(c, bones, weights^, &geom, poses, scratch)
	if rig_cancelled() {
		add_report_issue(&report, "cancelled", RIG_CANCELLED, true, "", out_alloc)
		return report
	}
	probe_results := measure_joint_probes(c, bones, weights^, &geom, sampled, frames, false, scratch)
	if rig_cancelled() {
		add_report_issue(&report, "cancelled", RIG_CANCELLED, true, "", out_alloc)
		return report
	}

	// 4. Constraint-projected local weight repair over failing combined poses & joint probes.
	if (needs_repair(stress_results) || any_probe_bad(probe_results)) && !rig_cancelled() {
		rig_progress_stage(.Repair)
		stress_results, probe_results = repair_creature_weights(
			c, bones, weights, &geom, &lmesh, poses, sampled, frames,
			stress_results, probe_results, &report, scratch,
		)
	}

	for r in stress_results {
		cloned := r
		cloned.pose = strings.clone(r.pose, out_alloc)
		cloned.role = strings.clone(r.role, out_alloc)
		append(&report.stress_tests, cloned)
		if r.reversed_triangles > 0 {
			msg := fmt.tprintf("%s: %d surface triangles reverse orientation.", r.pose, r.reversed_triangles)
			add_report_issue(&report, "surface-reversal", msg, false, r.role, out_alloc)
		}
		if r.non_finite_vertices > 0 || r.non_finite_measurements > 0 {
			msg := fmt.tprintf("%s: deformation produced non-finite coordinates or measurements.", r.pose)
			add_report_issue(&report, "deformation", msg, true, r.role, out_alloc)
		} else if r.maximum_stretch > 4 || r.minimum_area_ratio < 0.025 {
			msg := fmt.tprintf("%s: unsafe deformation (stretch %.2f, area ratio %.3f).", r.pose, r.maximum_stretch, r.minimum_area_ratio)
			add_report_issue(&report, "deformation", msg, true, r.role, out_alloc)
		}
	}

	// 5. Format and emit final per-joint localized probe results.
	format_probe_names(bones, sampled, probe_results, scratch)
	bad_joints := make([dynamic]string, 0, 8, scratch)
	bad_count := 0
	for r in probe_results {
		cloned := r
		cloned.pose = strings.clone(r.pose, out_alloc)
		cloned.role = strings.clone(r.role, out_alloc)
		append(&report.joint_stress_tests, cloned)
		if creature_joint_probe_bad(r) {
			bad_count += 1
			if !slice.contains(bad_joints[:], r.role) {
				append(&bad_joints, r.role)
			}
		}
	}
	if bad_count > 0 {
		joined := join_strings(bad_joints[:], ", ", scratch)
		msg := fmt.tprintf("%d joint probes have unsafe deformation: %s.", bad_count, joined)
		add_report_issue(&report, "joint-deformation", msg, true, bad_joints[0], out_alloc)
	}

	return report
}

@(private = "file")
add_report_issue :: proc(r: ^Rig_Validation_Report, code, message: string, error: bool, role: string, alloc: runtime.Allocator) {
	append(&r.issues, Rig_Validation_Issue {
		code    = strings.clone(code, alloc),
		message = strings.clone(message, alloc),
		error   = error,
		role    = strings.clone(role, alloc),
	})
}

@(private = "file")
validate_rest_and_structure :: proc(
	c: ^Rig_Character,
	bones: []Rig_Bone,
	weights: Rig_Weights,
	seams: Rig_Surface_Seams,
	diag: f32,
	report: ^Rig_Validation_Report,
	out_alloc: runtime.Allocator,
) {
	roles := make(map[string]bool, len(bones), context.temp_allocator)
	names := make(map[string]bool, len(bones), context.temp_allocator)
	for b, i in bones {
		if b.role == "" || b.name == "" || b.role in roles || b.name in names {
			add_report_issue(report, "duplicate", "Duplicate or empty bone assignment.", true, b.role, out_alloc)
		}
		roles[b.role] = true
		names[b.name] = true
		if b.role != b.name {
			add_report_issue(report, "mapping", "Creature bone role must match bone name.", true, b.role, out_alloc)
		}
		if b.parent < -1 || b.parent >= i {
			add_report_issue(report, "hierarchy", "Invalid skeleton hierarchy.", true, b.role, out_alloc)
		}
		q_len_sq := rig_q_length_sq(b.rotation)
		if !rig_finite(b.position) || !rig_finite_f(q_len_sq) || abs(q_len_sq - 1) > 0.001 {
			add_report_issue(report, "frame", "Invalid bone orientation or position.", true, b.role, out_alloc)
		}
	}

	if len(weights) != len(c.meshes) {
		add_report_issue(report, "weights", "Missing mesh skinning.", true, "", out_alloc)
		return
	}

	rest_motions := make([]Rig_Bone_Motion, len(bones), context.temp_allocator)
	for b, i in bones {
		rest_motions[i] = {rotation = 1, bind = b.position, position = b.position}
	}
	rest_tol := max(diag * 1e-4, 1e-3)

	seen: bit_set[0 ..< 5]
	for part, p in weights {
		verts := c.meshes[p].vertices
		if len(part) != len(verts) {
			add_report_issue(report, "weights", "Skinning vertex count mismatch.", true, "", out_alloc)
			continue
		}
		for row, v in part {
			if (len(row) == 0 || len(row) > 4) && !(0 in seen) {
				add_report_issue(report, "influences", "Invalid influence count.", true, "", out_alloc)
				seen += {0}
			}
			sum64: f64
			bad := false
			unsorted := false
			non_deform := false
			for w, k in row {
				if w.bone < 0 || int(w.bone) >= len(bones) || !rig_finite_f(w.weight) || w.weight <= 0 || w.weight > 1 {
					bad = true
				} else if !bones[w.bone].deform {
					non_deform = true
				}
				if k > 0 && w.weight > row[k - 1].weight + 1e-6 {
					unsorted = true
				}
				sum64 += f64(w.weight)
			}
			if bad && !(1 in seen) {
				add_report_issue(report, "influences", "Invalid weight or bone index.", true, "", out_alloc)
				seen += {1}
			}
			if non_deform && !(2 in seen) {
				add_report_issue(report, "nondeforming-influence", "Skinning references a non-deforming bone.", true, "", out_alloc)
				seen += {2}
			}
			if unsorted && !(3 in seen) {
				add_report_issue(report, "influences", "Influences are not sorted descending.", true, "", out_alloc)
				seen += {3}
			}
			if abs(f32(sum64) - 1) > 0.0001 && !(4 in seen) {
				add_report_issue(report, "normalization", "Weights do not sum to one.", true, "", out_alloc)
				seen += {4}
			}

			rest_p := rig_skin_point(rest_motions, verts[v], row)
			if !rig_finite(rest_p) || rig_distance(rest_p, verts[v]) > rest_tol {
				add_report_issue(report, "weights", "Rest-pose skinning does not reproduce bind vertices.", true, "", out_alloc)
				return
			}
		}
	}

	if mismatches := rig_surface_seams_mismatches(seams, weights); mismatches > 0 {
		msg := fmt.tprintf("%d surface seams have mismatched skin weights.", mismatches)
		add_report_issue(report, "surface-seam", msg, false, "", out_alloc)
	}
}

@(private = "file")
build_stress_geom :: proc(c: ^Rig_Character, diag: f32, scratch: runtime.Allocator) -> Stress_Geom {
	g: Stress_Geom
	g.faces = make([][]Rig_Bind_Triangle, len(c.meshes), scratch)
	g.adj = make([]Rig_Adjacency, len(c.meshes), scratch)

	total_faces := 0
	for m, p in c.meshes {
		g.faces[p] = rig_bind_triangles_measure(m, scratch)
		g.adj[p] = rig_neighbors(m, 0, scratch)
		total_faces += len(g.faces[p])
	}

	g.scale = max(rig_character_anatomical_height(c), diag * 0.25)
	if !rig_finite_f(g.scale) || g.scale <= 1e-6 {
		g.scale = max(diag, 1e-3)
	}

	areas := make([dynamic]f32, 0, total_faces, scratch)
	edge_total: f64
	edge_count: i64
	small_faces: i64
	cell := g.scale * RIG_PATCH_SCALE
	for m, p in c.meshes {
		for f in g.faces[p] {
			if rig_finite_f(f.area) && f.area > 0 {
				append(&areas, f.area)
			}
			a, b, d := m.vertices[f.a], m.vertices[f.b], m.vertices[f.c]
			lab := rig_distance(a, b)
			lbc := rig_distance(b, d)
			lca := rig_distance(d, a)
			if rig_finite_f(lab) {
				edge_total += f64(lab)
				edge_count += 1
				if max(lab, max(lbc, lca)) < cell {
					small_faces += 1
				}
			}
		}
	}
	g.fold_unit = len(areas) > 0 ? rig_quantile_sorted(areas[:], 0.5) : 1
	if g.fold_unit <= 0 || !rig_finite_f(g.fold_unit) {
		g.fold_unit = 1
	}

	mean_fine := edge_count > 0 && edge_total / f64(edge_count) < f64(cell * 0.4)
	dense_fine := edge_count > 0 && f64(small_faces) >= f64(edge_count) * RIG_FINE_FACE_SHARE
	g.is_fine = mean_fine || dense_fine

	if g.is_fine && cell > 0 {
		ids := make(map[[4]i64]i32, 1024, scratch)
		g.patches = make([][]i32, len(c.meshes), scratch)
		for m, p in c.meshes {
			g.patches[p] = make([]i32, len(g.faces[p]), scratch)
			for face, fi in g.faces[p] {
				center := (m.vertices[face.a] + m.vertices[face.b] + m.vertices[face.c]) / 3
				n := face.normal
				ax, ay, az := abs(n.x), abs(n.y), abs(n.z)
				facing: i64 = ax >= ay && ax >= az ? (n.x < 0 ? 0 : 1) : ay >= az ? (n.y < 0 ? 2 : 3) : (n.z < 0 ? 4 : 5)
				key := [4]i64 {
					i64(math.floor(center.x / cell)),
					i64(math.floor(center.y / cell)),
					i64(math.floor(center.z / cell)),
					facing,
				}
				id, ok := ids[key]
				if !ok {
					id = i32(len(ids))
					ids[key] = id
				}
				g.patches[p][fi] = id
			}
		}
		g.patch_count = len(ids)
	}
	return g
}

@(private = "file")
build_logical_mesh :: proc(
	c: ^Rig_Character,
	seams: Rig_Surface_Seams,
	canon: []i32,
	mesh_offsets: []int,
	geom: ^Stress_Geom,
	scratch: runtime.Allocator,
) -> Logical_Mesh {
	total := mesh_offsets[len(c.meshes)]
	parent := make([]i32, total, scratch)
	for i in 0 ..< total {
		parent[i] = canon[i]
	}
	uf_find :: proc "contextless" (p_map: []i32, x: i32) -> i32 {
		r := x
		for p_map[r] != r {
			p_map[r] = p_map[p_map[r]]
			r = p_map[r]
		}
		return r
	}
	uf_join :: proc "contextless" (p_map: []i32, a, b: i32) {
		ra, rb := uf_find(p_map, a), uf_find(p_map, b)
		if ra != rb {
			p_map[max(ra, rb)] = min(ra, rb)
		}
	}
	for g in seams.groups {
		if len(g) < 2 {
			continue
		}
		base := mesh_offsets[g[0].part] + int(g[0].index)
		if base < 0 || base >= total {
			continue
		}
		for sv in g[1:] {
			if sv.part < 0 || int(sv.part) + 1 >= len(mesh_offsets) {
				continue
			}
			gv := mesh_offsets[sv.part] + int(sv.index)
			if gv >= mesh_offsets[sv.part] && gv < mesh_offsets[sv.part + 1] && gv < total {
				uf_join(parent, i32(base), i32(gv))
			}
		}
	}

	root_to_lv := make([]i32, total, scratch)
	slice.fill(root_to_lv, -1)
	n_logical := 0
	for i in 0 ..< total {
		r := uf_find(parent, i32(i))
		parent[i] = r
		if root_to_lv[r] < 0 {
			root_to_lv[r] = i32(n_logical)
			n_logical += 1
		}
	}

	lm: Logical_Mesh
	lm.n_logical = n_logical
	lm.lvid = make([][]i32, len(c.meshes), scratch)
	group_lists := make([][dynamic][2]i32, n_logical, scratch)
	for &gl in group_lists {
		gl = make([dynamic][2]i32, 0, 2, scratch)
	}
	lm.pos = make([][3]f32, n_logical, scratch)
	pos_set := make([]bool, n_logical, scratch)

	for m, p in c.meshes {
		nv := len(m.vertices)
		lm.lvid[p] = make([]i32, nv, scratch)
		off := mesh_offsets[p]
		for v in 0 ..< nv {
			lv := root_to_lv[parent[off + v]]
			lm.lvid[p][v] = lv
			append(&group_lists[lv], [2]i32{i32(p), i32(v)})
			if !pos_set[lv] {
				lm.pos[lv] = m.vertices[v]
				pos_set[lv] = true
			}
		}
	}
	lm.groups = make([][][2]i32, n_logical, scratch)
	for i in 0 ..< n_logical {
		lm.groups[i] = group_lists[i][:]
	}

	adj_lists := make([][dynamic]Logical_Edge, n_logical, scratch)
	for &al in adj_lists {
		al = make([dynamic]Logical_Edge, 0, 8, scratch)
	}
	add_edge :: proc(adj_lists: [][dynamic]Logical_Edge, a, b: i32, el: f32) {
		if a == b {
			return
		}
		for existing in adj_lists[a] {
			if existing.other == b {
				return
			}
		}
		append(&adj_lists[a], Logical_Edge{b, el})
	}
	for faces_part, p in geom.faces {
		lvs := lm.lvid[p]
		for f in faces_part {
			la, lb, lc := lvs[f.a], lvs[f.b], lvs[f.c]
			lab := rig_distance(lm.pos[la], lm.pos[lb])
			lbc := rig_distance(lm.pos[lb], lm.pos[lc])
			lca := rig_distance(lm.pos[lc], lm.pos[la])
			add_edge(adj_lists, la, lb, lab); add_edge(adj_lists, lb, la, lab)
			add_edge(adj_lists, lb, lc, lbc); add_edge(adj_lists, lc, lb, lbc)
			add_edge(adj_lists, lc, la, lca); add_edge(adj_lists, la, lc, lca)
		}
	}
	lm.adj = make([][]Logical_Edge, n_logical, scratch)
	for i in 0 ..< n_logical {
		lm.adj[i] = adj_lists[i][:]
	}
	return lm
}

@(private = "file")
analyze_creature_joints :: proc(
	bones: []Rig_Bone,
	weights: Rig_Weights,
	faces: [][]Rig_Bind_Triangle,
	scratch: runtime.Allocator,
) -> (poseable: []int, frames: []Joint_Frame, chain_lens: []int) {
	nb := len(bones)
	frames = make([]Joint_Frame, nb, scratch)
	chain_lens = make([]int, nb, scratch)

	child_idx := make([]int, nb, scratch)
	slice.fill(child_idx, -1)
	child_len_sq := make([]f32, nb, scratch)
	for b, i in bones {
		if b.parent >= 0 {
			p := b.parent
			d2 := rig_distance_sq(b.position, bones[p].position)
			if d2 > child_len_sq[p] {
				child_len_sq[p] = d2
				child_idx[p] = i
			}
		}
	}

	for b, i in bones {
		axis := [3]f32{0, 1, 0}
		if c_i := child_idx[i]; c_i >= 0 && child_len_sq[i] > 1e-8 {
			axis = rig_normalize(bones[c_i].position - b.position)
		} else if b.parent >= 0 {
			d := b.position - bones[b.parent].position
			if rig_length_sq(d) > 1e-8 {
				axis = rig_normalize(d)
			}
		}
		ref := abs(axis.y) < 0.9 ? [3]f32{0, 1, 0} : [3]f32{0, 0, 1}
		bend_a := rig_normalize(rig_cross(axis, ref))
		bend_b := rig_cross(axis, bend_a)
		frames[i] = {twist_axis = axis, bend_a = bend_a, bend_b = bend_b}
	}

	bone_used := make([]bool, nb, scratch)
	for part, p in weights {
		if len(faces[p]) == 0 && len(part) > 0 {
			for row in part {
				for w in row {
					if w.weight > 0.01 {
						bone_used[w.bone] = true
					}
				}
			}
			continue
		}
		vert_used := make([]bool, len(part), scratch)
		for f in faces[p] {
			vert_used[f.a] = true
			vert_used[f.b] = true
			vert_used[f.c] = true
		}
		for row, v in part {
			if !vert_used[v] {
				continue
			}
			for w in row {
				if w.weight > 0.01 {
					bone_used[w.bone] = true
				}
			}
		}
	}

	subtree_used := make([]bool, nb, scratch)
	copy(subtree_used, bone_used)
	for i := nb - 1; i >= 0; i -= 1 {
		if subtree_used[i] && bones[i].parent >= 0 {
			subtree_used[bones[i].parent] = true
		}
	}

	is_poseable := make([]bool, nb, scratch)
	list := make([dynamic]int, 0, nb, scratch)
	for i in 0 ..< nb {
		if (bones[i].parent >= 0 || nb == 1) && subtree_used[i] {
			is_poseable[i] = true
			append(&list, i)
		}
	}
	if len(list) == 0 && nb > 0 {
		is_poseable[0] = true
		append(&list, 0)
	}

	// Longest root-to-leaf poseable chain length passing through each bone.
	up_p := make([]int, nb, scratch)
	down_p := make([]int, nb, scratch)
	for b, i in bones {
		up_p[i] = (is_poseable[i] ? 1 : 0) + (b.parent >= 0 ? up_p[b.parent] : 0)
	}
	for i := nb - 1; i >= 0; i -= 1 {
		cur := is_poseable[i] ? 1 : 0
		down_p[i] = max(down_p[i], cur)
		if p := bones[i].parent; p >= 0 {
			down_p[p] = max(down_p[p], down_p[i] + (is_poseable[p] ? 1 : 0))
		}
	}
	for i in 0 ..< nb {
		chain_lens[i] = max(1, up_p[i] + down_p[i] - (is_poseable[i] ? 1 : 0))
	}

	poseable = list[:]
	return
}

@(private = "file")
sample_probe_joints :: proc(poseable: []int, scratch: runtime.Allocator) -> []int {
	if len(poseable) <= JOINT_PROBE_LIMIT {
		return poseable
	}
	picked := make([]int, JOINT_PROBE_LIMIT, scratch)
	for i in 0 ..< JOINT_PROBE_LIMIT {
		idx := i * (len(poseable) - 1) / (JOINT_PROBE_LIMIT - 1)
		picked[i] = poseable[idx]
	}
	return picked
}

// Combined poses distribute a physical curve budget (~55-65 deg total) across
// each chain so a 26-segment snake does not curl 780 degrees through itself,
// while per-joint probes still test full +-30/+35 degrees individually.
@(private = "file")
build_combined_poses :: proc(
	bones: []Rig_Bone,
	poseable: []int,
	frames: []Joint_Frame,
	chain_lens: []int,
	scratch: runtime.Allocator,
) -> []Creature_Pose {
	nb := len(bones)
	depths := make([]int, nb, scratch)
	for b, i in bones {
		depths[i] = b.parent >= 0 ? depths[b.parent] + 1 : 0
	}

	Pose_Spec :: struct {
		name: string,
		mode: int, // 0 flex+, 1 flex-, 2 lat+, 3 lat-, 4 twist+, 5 s-curve
	}
	specs := [6]Pose_Spec {
		{"Flexion (+30)", 0},
		{"Extension (-30)", 1},
		{"Lateral bend (+30)", 2},
		{"Lateral bend (-30)", 3},
		{"Axial twist (+35)", 4},
		{"S-curve alternating", 5},
	}

	poses := make([]Creature_Pose, len(specs), scratch)
	rad_per_deg := f32(math.PI / 180.0)
	for spec, p_idx in specs {
		rots := make([]quaternion128, nb, scratch)
		set := make([]bool, nb, scratch)
		slice.fill(rots, quaternion128(1))
		for j in poseable {
			f := frames[j]
			clen := f32(max(chain_lens[j], 1))
			set[j] = true
			switch spec.mode {
			case 0:
				deg := clamp(55.0 / clen, 2.5, 18.0)
				rots[j] = rig_q_axis_angle(f.bend_a, deg * rad_per_deg)
			case 1:
				deg := clamp(55.0 / clen, 2.5, 18.0)
				rots[j] = rig_q_axis_angle(f.bend_a, -deg * rad_per_deg)
			case 2:
				deg := clamp(55.0 / clen, 2.5, 18.0)
				rots[j] = rig_q_axis_angle(f.bend_b, deg * rad_per_deg)
			case 3:
				deg := clamp(55.0 / clen, 2.5, 18.0)
				rots[j] = rig_q_axis_angle(f.bend_b, -deg * rad_per_deg)
			case 4:
				deg := clamp(65.0 / clen, 3.0, 22.0)
				rots[j] = rig_q_axis_angle(f.twist_axis, deg * rad_per_deg)
			case 5:
				sign: f32 = (depths[j] & 1) == 0 ? 1 : -1
				deg := clamp(75.0 / clen, 6.0, 22.0)
				q1 := rig_q_axis_angle(f.bend_a, sign * deg * rad_per_deg)
				q2 := rig_q_axis_angle(f.bend_b, 0.5 * deg * rad_per_deg)
				rots[j] = rig_q_normalize_raw(rig_q_mul(q1, q2))
			}
		}
		role := len(poseable) > 0 ? bones[poseable[0]].name : ""
		poses[p_idx] = {name = spec.name, role = role, rotations = rots, set = set}
	}
	return poses
}

@(private = "file")
creature_bone_transforms :: proc(bones: []Rig_Bone, rots: []quaternion128, set: []bool, allocator: runtime.Allocator) -> Rig_Bone_Transforms {
	n := len(bones)
	t := Rig_Bone_Transforms {
		positions = make([][3]f32, n, allocator),
		rotations = make([]quaternion128, n, allocator),
	}
	for b, i in bones {
		inherited: quaternion128 = b.parent < 0 ? 1 : t.rotations[b.parent]
		t.positions[i] = b.parent < 0 ? b.position : t.positions[b.parent] + rig_rotate(inherited, b.position - bones[b.parent].position)
		if set != nil && set[i] {
			t.rotations[i] = rig_q_normalize_raw(rig_q_mul(inherited, rots[i]))
		} else {
			t.rotations[i] = inherited
		}
	}
	return t
}

@(private = "file")
measure_combined_poses :: proc(
	c: ^Rig_Character,
	bones: []Rig_Bone,
	weights: Rig_Weights,
	geom: ^Stress_Geom,
	poses: []Creature_Pose,
	scratch: runtime.Allocator,
) -> []Rig_Stress_Result {
	results := make([]Rig_Stress_Result, len(poses), scratch)
	total_v := 0
	for m in c.meshes {
		total_v += len(m.vertices)
	}
	workers := max(1, min(rig_work_workers(total_v), len(poses)))
	buffers := make([][][][3]f32, workers, scratch)
	for w in 0 ..< workers {
		buffers[w] = make([][][3]f32, len(c.meshes), scratch)
		for m, p in c.meshes {
			buffers[w][p] = make([][3]f32, len(m.vertices), scratch)
		}
	}
	patch_remaps: [][]i32
	if geom.is_fine && geom.patches != nil {
		patch_remaps = make([][]i32, workers, scratch)
		for w in 0 ..< workers {
			patch_remaps[w] = make([]i32, geom.patch_count, scratch)
			slice.fill(patch_remaps[w], -1)
		}
	}

	Job :: struct {
		c:            ^Rig_Character,
		bones:        []Rig_Bone,
		weights:      Rig_Weights,
		geom:         ^Stress_Geom,
		poses:        []Creature_Pose,
		buffers:      [][][][3]f32,
		patch_remaps: [][]i32,
		results:      []Rig_Stress_Result,
	}
	job := Job{c, bones, weights, geom, poses, buffers, patch_remaps, results}
	rig_parallel_for(len(poses), workers, &job, proc(raw: rawptr, worker, item: int) {
		j := (^Job)(raw)
		defer rig_progress_advance()
		if rig_cancelled() {
			return
		}
		arena: runtime.Arena
		context.allocator = runtime.arena_allocator(&arena)
		context.temp_allocator = context.allocator
		defer runtime.arena_destroy(&arena)

		pose := j.poses[item]
		tf := creature_bone_transforms(j.bones, pose.rotations, pose.set, context.allocator)
		motions := make([]Rig_Bone_Motion, len(j.bones))
		for b, i in j.bones {
			motions[i] = {tf.rotations[i], b.position, tf.positions[i]}
		}
		buf := j.buffers[worker]
		for m, p in j.c.meshes {
			w := j.weights[p]
			dst := buf[p]
			for pt, v in m.vertices {
				dst[v] = rig_skin_point(motions, pt, w[v])
			}
		}
		pscratch: Patch_Scratch
		pscratch_ptr: ^Patch_Scratch
		if j.patch_remaps != nil {
			pscratch.remap = j.patch_remaps[worker]
			pscratch.active = make([dynamic]Patch_Stats, 0, min(j.geom.patch_count, 512))
			pscratch_ptr = &pscratch
		}
		res := measure_deformed_surface(j.c, j.weights, pose.name, j.geom, j.geom.faces, buf, tf.rotations, nil, nil, pscratch_ptr)
		res.role = pose.role
		j.results[item] = res
	})
	return results
}

@(private = "file")
probe_defs :: proc(f: Joint_Frame) -> [PROBES_PER_JOINT]struct {
	label: string,
	axis:  [3]f32,
	deg:   f32,
} {
	return {
		{"BendA +30", f.bend_a, 30},
		{"BendA -30", f.bend_a, -30},
		{"BendB +30", f.bend_b, 30},
		{"BendB -30", f.bend_b, -30},
		{"Twist +35", f.twist_axis, 35},
	}
}

@(private = "file")
measure_joint_probes :: proc(
	c: ^Rig_Character,
	bones: []Rig_Bone,
	weights: Rig_Weights,
	geom: ^Stress_Geom,
	sampled: []int,
	frames: []Joint_Frame,
	advance_progress: bool,
	scratch: runtime.Allocator,
) -> []Rig_Stress_Result {
	if len(sampled) == 0 {
		return nil
	}
	results := make([]Rig_Stress_Result, len(sampled) * PROBES_PER_JOINT, scratch)
	total_v := 0
	for m in c.meshes {
		total_v += len(m.vertices)
	}
	workers := max(1, min(rig_work_workers(total_v), len(sampled)))
	buffers := make([][][][3]f32, workers, scratch)
	for w in 0 ..< workers {
		buffers[w] = make([][][3]f32, len(c.meshes), scratch)
		for m, p in c.meshes {
			buffers[w][p] = make([][3]f32, len(m.vertices), scratch)
			copy(buffers[w][p], m.vertices)
		}
	}
	patch_remaps: [][]i32
	if geom.is_fine && geom.patches != nil {
		patch_remaps = make([][]i32, workers, scratch)
		for w in 0 ..< workers {
			patch_remaps[w] = make([]i32, geom.patch_count, scratch)
			slice.fill(patch_remaps[w], -1)
		}
	}

	Job :: struct {
		c:            ^Rig_Character,
		bones:        []Rig_Bone,
		weights:      Rig_Weights,
		geom:         ^Stress_Geom,
		joints:       []int,
		frames:       []Joint_Frame,
		buffers:      [][][][3]f32,
		patch_remaps: [][]i32,
		results:      []Rig_Stress_Result,
		progress:     bool,
	}
	job := Job{c, bones, weights, geom, sampled, frames, buffers, patch_remaps, results, advance_progress}
	rig_parallel_for(len(sampled), workers, &job, proc(raw: rawptr, worker, item: int) {
		j := (^Job)(raw)
		if j.progress {
			defer rig_progress_advance()
		}
		if rig_cancelled() {
			return
		}
		arena: runtime.Arena
		context.allocator = runtime.arena_allocator(&arena)
		context.temp_allocator = context.allocator
		defer runtime.arena_destroy(&arena)

		nb := len(j.bones)
		joint := j.joints[item]
		moving := make([]bool, nb)
		moving[joint] = true
		for b in joint + 1 ..< nb {
			if j.bones[b].parent >= 0 && moving[j.bones[b].parent] {
				moving[b] = true
			}
		}

		faces := make([][]Rig_Bind_Triangle, len(j.geom.faces))
		verts := make([][]i32, len(j.geom.faces))
		for part_faces, p in j.geom.faces {
			w := j.weights[p]
			touched := make([]bool, len(w))
			for row, v in w {
				for inf in row {
					if moving[inf.bone] {
						touched[v] = true
						break
					}
				}
			}
			kept := make([dynamic]Rig_Bind_Triangle, 0, 64)
			used := make([]bool, len(w))
			for f in part_faces {
				if touched[f.a] || touched[f.b] || touched[f.c] {
					append(&kept, f)
					used[f.a], used[f.b], used[f.c] = true, true, true
				}
			}
			faces[p] = kept[:]
			vlist := make([dynamic]i32, 0, 64)
			for on, v in used {
				if on {
					append(&vlist, i32(v))
				}
			}
			verts[p] = vlist[:]
		}

		buf := j.buffers[worker]
		probes := probe_defs(j.frames[joint])
		rots := make([]quaternion128, nb)
		set := make([]bool, nb)
		slice.fill(rots, quaternion128(1))
		set[joint] = true
		rad_per_deg := f32(math.PI / 180.0)

		pscratch: Patch_Scratch
		pscratch_ptr: ^Patch_Scratch
		if j.patch_remaps != nil {
			pscratch.remap = j.patch_remaps[worker]
			pscratch.active = make([dynamic]Patch_Stats, 0, 128)
			pscratch_ptr = &pscratch
		}
		for pr, pk in probes {
			rots[joint] = rig_q_axis_angle(pr.axis, pr.deg * rad_per_deg)
			tf := creature_bone_transforms(j.bones, rots, set, context.allocator)
			motions := make([]Rig_Bone_Motion, nb)
			for b, i in j.bones {
				motions[i] = {tf.rotations[i], b.position, tf.positions[i]}
			}
			for vlist, p in verts {
				src := j.c.meshes[p].vertices
				w := j.weights[p]
				for v in vlist {
					buf[p][v] = rig_skin_point(motions, src[v], w[v])
				}
			}
			res := measure_deformed_surface(j.c, j.weights, "", j.geom, faces, buf, tf.rotations, nil, verts, pscratch_ptr)
			res.role = j.bones[joint].name
			j.results[item * PROBES_PER_JOINT + pk] = res

			for vlist, p in verts {
				src := j.c.meshes[p].vertices
				for v in vlist {
					buf[p][v] = src[v]
				}
			}
		}
	})
	return results
}

@(private = "file")
format_probe_names :: proc(bones: []Rig_Bone, sampled: []int, results: []Rig_Stress_Result, scratch: runtime.Allocator) {
	labels := [PROBES_PER_JOINT]string{"BendA +30", "BendA -30", "BendB +30", "BendB -30", "Twist +35"}
	for joint, item in sampled {
		for pk in 0 ..< PROBES_PER_JOINT {
			results[item * PROBES_PER_JOINT + pk].pose = fmt.aprintf("Joint %s %s", bones[joint].name, labels[pk], scratch)
		}
	}
}

@(private = "file")
Patch_Stats :: struct {
	pid:                     i32,
	posed, transported:      [3]f32,
	bind_area, posed_area:   f64,
	bind_edges, posed_edges: f64,
}

@(private = "file")
Patch_Scratch :: struct {
	remap:  []i32,
	active: [dynamic]Patch_Stats,
}

@(private = "file")
measure_deformed_surface :: proc(
	c: ^Rig_Character,
	weights: Rig_Weights,
	name: string,
	geom: ^Stress_Geom,
	faces: [][]Rig_Bind_Triangle,
	deformed: [][][3]f32,
	rotations: []quaternion128,
	still: []bool,
	touched_verts: [][]i32,
	pscratch: ^Patch_Scratch,
) -> Rig_Stress_Result {
	if geom.is_fine && geom.patches != nil {
		return measure_deformed_patches(c, weights, name, geom, faces, deformed, rotations, still, touched_verts, pscratch)
	}
	stretch, min_area: f32 = 1, 1
	source_edge, deformed_edge: f32
	non_finite, invalid, reversed := 0, 0, 0
	surface_area, reversed_area, folded_area: f64
	largest_fold: f32
	tiny_area := geom.scale * geom.scale * 1e-10
	tiny_edge := geom.scale * 1e-6

	for p in 0 ..< len(c.meshes) {
		dst := deformed[p]
		if touched_verts != nil {
			for v in touched_verts[p] {
				if !rig_finite(dst[v]) {
					non_finite += 1
				}
			}
		} else {
			for v in dst {
				if !rig_finite(v) {
					non_finite += 1
				}
			}
		}
		w := weights[p]
		for face in faces[p] {
			i, j, k := face.a, face.b, face.c
			if still != nil && !row_moves(w[i], still) && !row_moves(w[j], still) && !row_moves(w[k], still) {
				if !rig_finite_f(face.area) {
					invalid += 1
				} else if face.area > tiny_area {
					surface_area += f64(face.area)
				}
				continue
			}
			posed_normal := rig_cross(dst[j] - dst[i], dst[k] - dst[i])
			area, posed_area := face.area, rig_length(posed_normal)
			if !rig_finite_f(area) || !rig_finite_f(posed_area) {
				invalid += 1
			} else if area > tiny_area {
				ratio := posed_area / area
				if rig_finite_f(ratio) {
					min_area = min(min_area, ratio)
				} else {
					invalid += 1
				}
				surface_area += f64(area)
				alignment := rig_surface_alignment(face.normal, posed_normal, w[i], w[j], w[k], rotations)
				if alignment < RIG_REVERSAL_LIMIT {
					reversed += 1
					reversed_area += f64(area)
				}
				if alignment < RIG_REVERSAL_LIMIT || ratio < 0.025 {
					folded_area += f64(area)
					largest_fold = max(largest_fold, area)
				}
			}
			for e in 0 ..< 3 {
				a, b, length := rig_bind_triangle_edge(face, e)
				posed_length := rig_distance(dst[a], dst[b])
				if !rig_finite_f(length) || !rig_finite_f(posed_length) {
					invalid += 1
					continue
				}
				if length <= tiny_edge {
					continue
				}
				ratio := posed_length / length
				if !rig_finite_f(ratio) {
					invalid += 1
					continue
				}
				if ratio > stretch {
					stretch, source_edge, deformed_edge = ratio, length, posed_length
				}
			}
		}
	}
	return {
		pose                    = name,
		maximum_stretch         = stretch,
		minimum_area_ratio      = min_area,
		non_finite_vertices     = non_finite,
		source_edge_length      = source_edge,
		deformed_edge_length    = deformed_edge,
		non_finite_measurements = invalid,
		reversed_triangles      = reversed,
		reversed_area_fraction  = surface_area > 0 ? f32(reversed_area / surface_area) : 0,
		folded_area_fraction    = surface_area > 0 ? f32(folded_area / surface_area) : 0,
		largest_fold            = largest_fold > 0 ? largest_fold / geom.fold_unit : 0,
	}
}

@(private = "file")
measure_deformed_patches :: proc(
	c: ^Rig_Character,
	weights: Rig_Weights,
	name: string,
	geom: ^Stress_Geom,
	faces: [][]Rig_Bind_Triangle,
	deformed: [][][3]f32,
	rotations: []quaternion128,
	still: []bool,
	touched_verts: [][]i32,
	pscratch: ^Patch_Scratch,
) -> Rig_Stress_Result {
	non_finite, invalid := 0, 0
	surface_area: f64
	clear(&pscratch.active)
	tiny_area := geom.scale * geom.scale * 1e-10
	tiny_edge := geom.scale * 1e-6

	for p in 0 ..< len(c.meshes) {
		dst := deformed[p]
		if touched_verts != nil {
			for v in touched_verts[p] {
				if !rig_finite(dst[v]) {
					non_finite += 1
				}
			}
		} else {
			for v in dst {
				if !rig_finite(v) {
					non_finite += 1
				}
			}
		}
		w := weights[p]
		own := geom.patches[p]
		for face in faces[p] {
			i, j, k := face.a, face.b, face.c
			if !rig_finite_f(face.area) {
				invalid += 1
				continue
			}
			if face.area <= tiny_area {
				continue
			}
			if still != nil && !row_moves(w[i], still) && !row_moves(w[j], still) && !row_moves(w[k], still) {
				surface_area += f64(face.area)
				continue
			}
			posed_normal := rig_cross(dst[j] - dst[i], dst[k] - dst[i])
			posed_area := rig_length(posed_normal)
			if !rig_finite_f(posed_area) {
				invalid += 1
				continue
			}
			pid := own[face.face]
			idx := pscratch.remap[pid]
			if idx < 0 {
				idx = i32(len(pscratch.active))
				pscratch.remap[pid] = idx
				append(&pscratch.active, Patch_Stats{pid = pid})
			}
			patch := &pscratch.active[idx]
			patch.posed += posed_normal
			patch.transported += rig_surface_transported(face.normal, w[i], w[j], w[k], rotations)
			patch.bind_area += f64(face.area)
			patch.posed_area += f64(posed_area)
			surface_area += f64(face.area)
			for e in 0 ..< 3 {
				a, b, length := rig_bind_triangle_edge(face, e)
				posed_length := rig_distance(dst[a], dst[b])
				if !rig_finite_f(length) || !rig_finite_f(posed_length) {
					invalid += 1
					continue
				}
				if length <= tiny_edge {
					continue
				}
				patch.bind_edges += f64(length) * f64(length)
				patch.posed_edges += f64(posed_length) * f64(posed_length)
			}
		}
	}

	stretch, min_area: f32 = 1, 1
	source_edge, deformed_edge: f32
	reversed := 0
	reversed_area, folded_area: f64
	largest_fold: f32

	for patch in pscratch.active {
		pscratch.remap[patch.pid] = -1
		if patch.bind_area <= 0 && patch.bind_edges <= 0 {
			continue
		}
		area_ratio: f32 = 1
		if patch.bind_area > 0 {
			ratio := f32(patch.posed_area / patch.bind_area)
			area_ratio = ratio
			if rig_finite_f(ratio) {
				min_area = min(min_area, ratio)
			} else {
				invalid += 1
			}
		}
		denom := rig_length(patch.posed) * rig_length(patch.transported)
		alignment := denom > 0 && rig_finite_f(denom) ? rig_clamp(rig_dot(patch.posed, patch.transported) / denom, -1, 1) : math.nan_f32()
		if math.is_nan(alignment) {
			invalid += 1
		} else if alignment < RIG_REVERSAL_LIMIT {
			reversed += 1
			reversed_area += patch.bind_area
		}
		if alignment < RIG_REVERSAL_LIMIT || area_ratio < 0.025 {
			folded_area += patch.bind_area
			largest_fold = max(largest_fold, f32(patch.bind_area))
		}
		if patch.bind_edges > 0 {
			ratio := f32(math.sqrt(patch.posed_edges / patch.bind_edges))
			if !rig_finite_f(ratio) {
				invalid += 1
			} else if ratio > stretch {
				stretch = ratio
				source_edge = f32(math.sqrt(patch.bind_edges))
				deformed_edge = f32(math.sqrt(patch.posed_edges))
			}
		}
	}

	return {
		pose                    = name,
		maximum_stretch         = stretch,
		minimum_area_ratio      = min_area,
		non_finite_vertices     = non_finite,
		source_edge_length      = source_edge,
		deformed_edge_length    = deformed_edge,
		non_finite_measurements = invalid,
		reversed_triangles      = reversed,
		reversed_area_fraction  = surface_area > 0 ? f32(reversed_area / surface_area) : 0,
		folded_area_fraction    = surface_area > 0 ? f32(folded_area / surface_area) : 0,
		largest_fold            = largest_fold > 0 ? largest_fold / geom.fold_unit : 0,
	}
}

@(private = "file")
row_moves :: #force_inline proc "contextless" (row: []Rig_Influence, still: []bool) -> bool {
	for w in row {
		if !still[w.bone] {
			return true
		}
	}
	return false
}

@(private = "file")
needs_repair :: proc(results: []Rig_Stress_Result) -> bool {
	for r in results {
		if r.non_finite_vertices > 0 || r.non_finite_measurements > 0 || r.maximum_stretch > 4 || r.minimum_area_ratio < 0.025 {
			return true
		}
	}
	return false
}

@(private = "file")
any_probe_bad :: proc(probes: []Rig_Stress_Result) -> bool {
	for r in probes {
		if creature_joint_probe_bad(r) {
			return true
		}
	}
	return false
}

@(private = "file")
total_repair_penalty :: proc(combined, probes: []Rig_Stress_Result) -> f64 {
	sum: f64
	for r in combined {
		sum += 1000 * f64(r.non_finite_vertices + r.non_finite_measurements)
		sum += 60 * max(0, f64(r.maximum_stretch) / 3.85 - 1)
		sum += 60 * max(0, 1 - f64(r.minimum_area_ratio) / 0.028)
		sum += 0.05 * f64(r.reversed_triangles)
	}
	for r in probes {
		sum += 1000 * f64(r.non_finite_vertices + r.non_finite_measurements)
		sum += 40 * max(0, f64(r.maximum_stretch) / 3.85 - 1)
		if creature_joint_probe_bad(r) {
			sum += 10 + 100 * f64(r.folded_area_fraction) + 0.5 * f64(r.largest_fold)
		}
		sum += 0.01 * f64(r.reversed_triangles)
	}
	return sum
}

@(private = "file")
creature_joint_probe_bad :: proc(r: Rig_Stress_Result) -> bool {
	if r.non_finite_vertices > 0 || r.non_finite_measurements > 0 || r.maximum_stretch > 4 {
		return true
	}
	folds := r.reversed_triangles > 0 || r.minimum_area_ratio < 0.025
	if !folds {
		return false
	}
	return r.folded_area_fraction >= RIG_PROBE_FOLDED_SHARE && r.largest_fold > RIG_PROBE_FOLD_FACES
}

@(private = "file")
Constraint_Pose :: struct {
	tf:     Rig_Bone_Transforms,
	moving: []bool, // nil for combined poses
	unsafe: bool,
}

@(private = "file")
Fit_Face_Ref :: struct {
	a, b, c:      i32, // edit idx (>= 0), or -lv - 1 (< 0) for fixed logical vertices
	face:         Rig_Bind_Triangle,
}

@(private = "file")
Local_Pose_Data :: struct {
	rotations:  []quaternion128,
	deltas:     [][3]f32,        // per edit slot
	fixed_pos:  [][3]f32,        // per fixed lv needed by this pose (indexed via fixed_map)
	faces:      []Fit_Face_Ref,
}

@(private = "file")
Local_Fit :: struct {
	lmesh:      ^Logical_Mesh,
	geom:       ^Stress_Geom,
	edit_lvs:   []i32,
	slot_start: []int,
	slot_bone:  []i32,
	lv_to_fix:  []i32,
	poses:      []Local_Pose_Data,
}

@(private = "file")
project_simplex :: proc(values: []f64) {
	low, high := math.INF_F64, -math.INF_F64
	for v in values {
		low = min(low, v - 1)
		high = max(high, v)
	}
	for _ in 0 ..< 36 {
		lambda := (low + high) * 0.5
		sum: f64
		for v in values {
			sum += clamp(v - lambda, 0, 1)
		}
		if sum > 1 {
			low = lambda
		} else {
			high = lambda
		}
	}
	lambda := (low + high) * 0.5
	for &v in values {
		v = clamp(v - lambda, 0, 1)
	}
}

// A single step size for the whole surface is dominated by its thinnest
// triangle. Project the violated constraints separately. At each corner
// project onto the simplex tangent plane. Move all available weights
// together so a vanishing influence cannot stall the entire solve.
@(private = "file")
project_skin_face :: proc(fit: ^Local_Fit, pose: ^Local_Pose_Data, values: []f64, corners: [3]i32, gradient: [3][3]f32, deficit: f32) -> bool {
	slopes: [3][MAX_CAND_BONES]f32
	total: f32
	for ev, i in corners {
		if ev < 0 || gradient[i] == 0 {
			continue
		}
		start := fit.slot_start[ev]
		row := slopes[i][:fit.slot_start[ev+1]-start]
		mean: f32
		for &s, j in row {
			s = rig_dot(gradient[i], pose.deltas[start+j])
			mean += s
		}
		mean /= f32(len(row))
		// Drop lower-bound variables pointing outside the feasible set.
		for {
			sum: f32
			n := 0
			for s, j in row {
				if values[start+j] > 1e-6 || s > mean {
					sum += s
					n += 1
				}
			}
			if n == 0 || sum <= mean*f32(n) {
				break
			}
			next := sum/f32(n)
			if next <= mean {
				break
			}
			mean = next
		}
		for &s, j in row {
			s -= mean
			if values[start+j] <= 1e-6 && s < 0 {
				s = 0
			}
			total += s*s
		}
	}
	if total <= 1e-20 {
		return false
	}
	for ev, i in corners {
		if ev < 0 || gradient[i] == 0 {
			continue
		}
		start := fit.slot_start[ev]
		row := values[start:fit.slot_start[ev+1]]
		added, taken: f64
		for w, j in row {
			delta := f64(slopes[i][j]*.7*deficit/total)
			added += max(0, delta)
			taken += min(w,max(0,-delta))
		}
		if min(added,taken) <= 1e-12 {
			continue
		}
		amount := min(added,taken,.05)
		for &w, j in row {
			delta := f64(slopes[i][j]*.7*deficit/total)
			if delta > 0 {
				w += amount*(delta/added)
			} else {
				w -= min(w,-delta)*(amount/taken)
			}
		}
	}
	return true
}

@(private = "file")
project_skin_fit :: proc(fit: ^Local_Fit, weights: Rig_Weights, values: []f64, iters: int) {
	epsilon := fit.geom.scale * 1e-6
	for _ in 0 ..< iters {
		changed := false
		for &pose in fit.poses {
			if rig_cancelled() {
				return
			}
			for ref in pose.faces {
				f := ref.face
				corners := [3]i32{ref.a, ref.b, ref.c}
				points: [3][3]f32
				for ev, i in corners {
					if ev < 0 {
						points[i] = pose.fixed_pos[fit.lv_to_fix[-ev-1]]
						continue
					}
					points[i] = fit.lmesh.pos[fit.edit_lvs[ev]]
					for k in fit.slot_start[ev] ..< fit.slot_start[ev+1] {
						points[i] += pose.deltas[k]*f32(values[k])
					}
				}
				for length, i in ([3]f32{f.ab, f.bc, f.ca}) {
					j := (i+1)%3
					delta := points[j]-points[i]
					bound := 3.45*length
					if length > epsilon && rig_length_sq(delta) > bound*bound {
						grad: [3][3]f32
						grad[i], grad[j] = delta, -delta
						size := rig_length(delta)
						if project_skin_face(fit, &pose, values, corners, grad, size*(size-bound)) {
							changed = true
						}
					}
				}
				if f.area <= epsilon*epsilon*100 {
					continue
				}
				// Signed area along the transported bind normal. Limit
				// compression and avoid a reflection even for thin faces.
				n := rig_cross(points[1]-points[0],points[2]-points[0])
				normal: [3]f32
				for ev in corners {
					if ev < 0 {
						v := fit.lmesh.groups[-ev-1][0]
						for inf in weights[v.x][v.y] {
							normal += rig_rotate(pose.rotations[inf.bone], f.normal)*inf.weight
						}
					} else {
						for k in fit.slot_start[ev] ..< fit.slot_start[ev+1] {
							if values[k] > 0 {
								normal += rig_rotate(pose.rotations[fit.slot_bone[k]], f.normal)*f32(values[k])
							}
						}
					}
				}
				deficit := .055*f.area*rig_length(normal) - rig_dot(n, normal)
				if deficit > 0 {
					grad := [3][3]f32{rig_cross(points[1]-points[2], normal), rig_cross(points[2]-points[0], normal), rig_cross(points[0]-points[1], normal)}
					if project_skin_face(fit, &pose, values, corners, grad, deficit) {
						changed = true
					}
				}
			}
		}
		if !changed {
			break
		}
	}
}

@(private = "file")
build_and_solve_local_fit :: proc(
	c: ^Rig_Character,
	bones: []Rig_Bone,
	weights: Rig_Weights,
	geom: ^Stress_Geom,
	lmesh: ^Logical_Mesh,
	edit_lvs: []i32,
	lv_to_edit: []i32,
	c_poses: []Constraint_Pose,
	expand_support: bool,
	iters: int,
	out_alloc: runtime.Allocator,
) -> Rig_Weights {
	// Pose matrices, deltas and affected face lists can dwarf the
	// four exported weights. Release them between refinement passes.
	arena: runtime.Arena
	scratch := runtime.arena_allocator(&arena)
	defer runtime.arena_destroy(&arena)
	n_edit := len(edit_lvs)
	slot_start := make([]int, n_edit + 1, scratch)
	slot_bones_dyn := make([dynamic]i32, 0, n_edit * 6, scratch)
	init_vals_dyn := make([dynamic]f64, 0, n_edit * 6, scratch)

	cand_b := make([dynamic]i32, 0, 16, scratch)
	cand_w := make([dynamic]f64, 0, 16, scratch)

	children: [][dynamic]i32
	if expand_support {
		children = make([][dynamic]i32, len(bones), scratch)
		for b, i in bones {
			if b.parent >= 0 && b.deform {
				append(&children[b.parent], i32(i))
			}
		}
	}

	for lv, ev in edit_lvs {
		clear(&cand_b)
		clear(&cand_w)
		alias := lmesh.groups[lv][0]
		cur_row := weights[alias[0]][alias[1]]
		for inf in cur_row {
			append(&cand_b, inf.bone)
			append(&cand_w, f64(inf.weight) + 1.0) // ensure existing bones rank high
		}
		if expand_support {
			// Gather candidate bones from immediate logical neighbors (never remote limbs).
			has_short := false
			for edge in lmesh.adj[lv] {
				if edge.len < geom.scale * 0.01 {
					has_short = true
				}
				nb_alias := lmesh.groups[edge.other][0]
				for inf in weights[nb_alias[0]][nb_alias[1]] {
					at := 0
					for at < len(cand_b) && cand_b[at] != inf.bone {
						at += 1
					}
					if at == len(cand_b) {
						append(&cand_b, inf.bone)
						append(&cand_w, 0)
					}
					cand_w[at] += f64(inf.weight) * 0.5
				}
			}
			if has_short || len(edit_lvs) < 800 {
				for edge in lmesh.adj[lv] {
					for e2 in lmesh.adj[edge.other] {
						nb2 := lmesh.groups[e2.other][0]
						for inf in weights[nb2[0]][nb2[1]] {
							at := 0
							for at < len(cand_b) && cand_b[at] != inf.bone {
								at += 1
							}
							if at == len(cand_b) {
								append(&cand_b, inf.bone)
								append(&cand_w, 0)
							}
							cand_w[at] += f64(inf.weight) * 0.15
						}
					}
				}
			}
			// Include direct parent and deforming children of current bones so hub joints can enter.
			for inf in cur_row {
				p_b := i32(bones[inf.bone].parent)
				if p_b >= 0 && bones[p_b].deform {
					at := 0
					for at < len(cand_b) && cand_b[at] != p_b {
						at += 1
					}
					if at == len(cand_b) {
						append(&cand_b, p_b)
						append(&cand_w, 0.05)
					}
				}
				for ch in children[inf.bone] {
					at := 0
					for at < len(cand_b) && cand_b[at] != ch {
						at += 1
					}
					if at == len(cand_b) {
						append(&cand_b, ch)
						append(&cand_w, 0.02)
					}
				}
			}
		}

		// Order candidate bones by priority weight, keep up to MAX_CAND_BONES.
		Pair :: struct {
			b: i32,
			score, cur: f64,
		}
		pairs := make([dynamic]Pair, 0, len(cand_b), scratch)
		for b, i in cand_b {
			cur_val: f64 = 0
			for inf in cur_row {
				if inf.bone == b {
					cur_val = f64(inf.weight)
					break
				}
			}
			append(&pairs, Pair{b, cand_w[i], cur_val})
		}
		slice.sort_by(pairs[:], proc(a, b: Pair) -> bool {
			return a.score != b.score ? a.score > b.score : a.b < b.b
		})
		keep := min(len(pairs), expand_support ? MAX_CAND_BONES : 4)
		for i in 0 ..< keep {
			append(&slot_bones_dyn, pairs[i].b)
			append(&init_vals_dyn, pairs[i].cur)
		}
		slot_start[ev + 1] = len(slot_bones_dyn)
	}

	values := make([]f64, len(init_vals_dyn), scratch)
	copy(values, init_vals_dyn[:])
	for ev in 0 ..< n_edit {
		project_simplex(values[slot_start[ev]:slot_start[ev + 1]])
	}

	fixed_mark := make([]bool, lmesh.n_logical, scratch)
	// Pre-collect faces touching at least one editable vertex once, then filter per pose.
	Edit_Face :: struct {
		p:          int,
		la, lb, lc: i32,
		ra, rb, rc: i32,
		f:          Rig_Bind_Triangle,
	}
	edit_faces := make([dynamic]Edit_Face, 0, n_edit * 3, scratch)
	for part_faces, p in geom.faces {
		lvs := lmesh.lvid[p]
		for f in part_faces {
			la, lb, lc := lvs[f.a], lvs[f.b], lvs[f.c]
			ea, eb, ec := lv_to_edit[la], lv_to_edit[lb], lv_to_edit[lc]
			if ea < 0 && eb < 0 && ec < 0 {
				continue
			}
			ra := ea >= 0 ? ea : -la - 1
			rb := eb >= 0 ? eb : -lb - 1
			rc := ec >= 0 ? ec : -lc - 1
			append(&edit_faces, Edit_Face{p, la, lb, lc, ra, rb, rc, f})
		}
	}

	poses_data := make([]Local_Pose_Data, len(c_poses), scratch)
	for cp, pi in c_poses {
		pfaces := make([dynamic]Fit_Face_Ref, 0, cp.moving == nil ? len(edit_faces) : min(128,len(edit_faces)), scratch)
		for ef in edit_faces {
			if cp.moving != nil {
				// A rigidly moving triangle is as safe as a stationary one.
				// Only evaluate transitions across the rotating subtree.
				inside, outside := false, false
				for v in ([3]i32{ef.f.a, ef.f.b, ef.f.c}) {
					for inf in weights[ef.p][v] {
						if cp.moving[inf.bone] {
							inside = true
						} else {
							outside = true
						}
					}
				}
				if !inside || !outside {
					continue
				}
			}
			if ef.ra < 0 { fixed_mark[ef.la] = true }
			if ef.rb < 0 { fixed_mark[ef.lb] = true }
			if ef.rc < 0 { fixed_mark[ef.lc] = true }
			append(&pfaces, Fit_Face_Ref{ef.ra, ef.rb, ef.rc, ef.f})
		}
		deltas := make([][3]f32, len(slot_bones_dyn), scratch)
		for lv, ev in edit_lvs {
			pt := lmesh.pos[lv]
			for k in slot_start[ev] ..< slot_start[ev + 1] {
				b := slot_bones_dyn[k]
				deltas[k] = cp.tf.positions[b] + rig_rotate(cp.tf.rotations[b], pt - bones[b].position) - pt
			}
		}
		poses_data[pi] = {
			rotations = cp.tf.rotations,
			deltas    = deltas,
			faces     = pfaces[:],
		}
	}

	fixed_lvs_dyn := make([dynamic]i32, 0, 256, scratch)
	lv_to_fix := make([]i32, lmesh.n_logical, scratch)
	slice.fill(lv_to_fix, -1)
	for on, lv in fixed_mark {
		if on {
			lv_to_fix[lv] = i32(len(fixed_lvs_dyn))
			append(&fixed_lvs_dyn, i32(lv))
		}
	}
	for cp, pi in c_poses {
		fpos := make([][3]f32, len(fixed_lvs_dyn), scratch)
		motions := make([]Rig_Bone_Motion, len(bones), scratch)
		for b, i in bones {
			motions[i] = {cp.tf.rotations[i], b.position, cp.tf.positions[i]}
		}
		for lv, fi in fixed_lvs_dyn {
			alias := lmesh.groups[lv][0]
			fpos[fi] = rig_skin_point(motions, lmesh.pos[lv], weights[alias[0]][alias[1]])
		}
		poses_data[pi].fixed_pos = fpos
	}

	fit := Local_Fit {
		lmesh      = lmesh,
		geom       = geom,
		edit_lvs   = edit_lvs,
		slot_start = slot_start,
		slot_bone  = slot_bones_dyn[:],
		lv_to_fix  = lv_to_fix,
		poses      = poses_data,
	}

	project_skin_fit(&fit, weights, values, min(iters, 12))

	// Build updated Rig_Weights sharing exact trimmed slice across every seam/weld alias.
	out := make(Rig_Weights, len(c.meshes), out_alloc)
	for part, p in weights {
		out[p] = make([][]Rig_Influence, len(part), out_alloc)
		copy(out[p], part)
	}
	cleaned: [4]Rig_Influence
	tmp_row := make([dynamic]Rig_Influence, 0, MAX_CAND_BONES, scratch)
	for lv, ev in edit_lvs {
		clear(&tmp_row)
		for k in slot_start[ev] ..< slot_start[ev + 1] {
			w := f32(values[k])
			if w > 1e-6 {
				append(&tmp_row, Rig_Influence{slot_bones_dyn[k], w})
			}
		}
		n_out := creature_trim_row(tmp_row[:], bones, cleaned[:])
		row := make([]Rig_Influence, n_out, out_alloc)
		copy(row, cleaned[:n_out])
		for alias in lmesh.groups[lv] {
			out[alias[0]][alias[1]] = row
		}
	}
	return out
}

@(private = "file")
repair_creature_weights :: proc(
	c: ^Rig_Character,
	bones: []Rig_Bone,
	weights: ^Rig_Weights,
	geom: ^Stress_Geom,
	lmesh: ^Logical_Mesh,
	poses: []Creature_Pose,
	sampled: []int,
	frames: []Joint_Frame,
	initial_stress: []Rig_Stress_Result,
	initial_probes: []Rig_Stress_Result,
	report: ^Rig_Validation_Report,
	scratch: runtime.Allocator,
) -> ([]Rig_Stress_Result, []Rig_Stress_Result) {
	best_stress := initial_stress
	best_probes := initial_probes
	best_score := total_repair_penalty(best_stress, best_probes)
	if best_score <= 0 {
		return best_stress, best_probes
	}

	buf := make([][][3]f32, len(c.meshes), scratch)
	touched_v := make([][]bool, len(c.meshes), scratch)
	moved_verts := make([][dynamic]i32, len(c.meshes), scratch)
	for m, p in c.meshes {
		buf[p] = make([][3]f32, len(m.vertices), scratch)
		copy(buf[p], m.vertices)
		touched_v[p] = make([]bool, len(m.vertices), scratch)
		moved_verts[p] = make([dynamic]i32, 0, 128, scratch)
	}
	nb := len(bones)
	rad_per_deg := f32(math.PI / 180.0)
	tiny_area := geom.scale * geom.scale * 1e-10
	tiny_edge := geom.scale * 1e-6

	fits := 0
	expand, prioritize := false, false
	active := make([]bool, len(best_probes), scratch)
	for _ in 0 ..< 12 {
		if rig_cancelled() {
			break
		}
		// 1. Gather failing combined poses and worst failing joint probes.
		c_poses := make([dynamic]Constraint_Pose, 0, MAX_ACTIVE_REPAIR_POSES, scratch)
		for pose, pi in poses {
			r := best_stress[pi]
			if r.non_finite_vertices > 0 || r.non_finite_measurements > 0 || r.maximum_stretch > 3.85 || r.minimum_area_ratio < 0.04 || r.reversed_triangles > 0 || fits > 0 {
				tf := creature_bone_transforms(bones, pose.rotations, pose.set, scratch)
				append(&c_poses, Constraint_Pose{tf, nil, r.maximum_stretch > 4 || r.minimum_area_ratio < .025})
			}
		}

		// Pick failing joint probes ordered by severity.
		Probe_Cand :: struct {
			item, pk: int,
			sev:      f64,
		}
		bad_p := make([dynamic]Probe_Cand, 0, len(best_probes), scratch)
		for r, idx in best_probes {
			active[idx] ||= creature_joint_probe_bad(r) || r.maximum_stretch > 3.75 || r.minimum_area_ratio < .04
			if active[idx] {
				sev := 50 * max(0, f64(r.maximum_stretch) / 3.85 - 1) + 20 * f64(r.folded_area_fraction) + f64(r.largest_fold) + 0.1 * f64(r.reversed_triangles)
				append(&bad_p, Probe_Cand{idx / PROBES_PER_JOINT, idx % PROBES_PER_JOINT, sev})
			}
		}
		slice.sort_by(bad_p[:], proc(a, b: Probe_Cand) -> bool {
			return a.sev > b.sev
		})
		for pc in bad_p {
			joint := sampled[pc.item]
			pr := probe_defs(frames[joint])[pc.pk]
			rots := make([]quaternion128, nb, scratch)
			set := make([]bool, nb, scratch)
			slice.fill(rots, quaternion128(1))
			rots[joint] = rig_q_axis_angle(pr.axis, pr.deg * rad_per_deg)
			set[joint] = true
			tf := creature_bone_transforms(bones, rots, set, scratch)
			moving := make([]bool, nb, scratch)
			moving[joint] = true
			for b in joint + 1 ..< nb {
				if bones[b].parent >= 0 && moving[bones[b].parent] {
					moving[b] = true
				}
			}
			append(&c_poses, Constraint_Pose{tf, moving, creature_joint_probe_bad(best_probes[pc.item*PROBES_PER_JOINT+pc.pk])})
		}

		if len(c_poses) == 0 {
			break
		}

		// 2. Mark failing logical vertices from failing triangles across active poses.
		seed_mark := make([]bool, lmesh.n_logical, scratch)
		any_seed := false
		motions := make([]Rig_Bone_Motion, nb, scratch)
		for cp in c_poses {
			// Keep earlier violations as constraints, but don't keep
			// editing the entire surface for a single residual fold.
			if !cp.unsafe && fits > 0 {
				continue
			}
			for b, i in bones {
				motions[i] = {cp.tf.rotations[i], b.position, cp.tf.positions[i]}
			}
			for m, p in c.meshes {
				w := weights^[p]
				dst := buf[p]
				if cp.moving == nil {
					for pt, v in m.vertices {
						dst[v] = rig_skin_point(motions, pt, w[v])
					}
				} else {
					clear(&moved_verts[p])
					slice.zero(touched_v[p])
					for pt, v in m.vertices {
						for inf in w[v] {
							if cp.moving[inf.bone] {
								dst[v] = rig_skin_point(motions, pt, w[v])
								touched_v[p][v] = true
								append(&moved_verts[p], i32(v))
								break
							}
						}
					}
				}
				lvs := lmesh.lvid[p]
				for f in geom.faces[p] {
					if cp.moving != nil && !touched_v[p][f.a] && !touched_v[p][f.b] && !touched_v[p][f.c] {
						continue
					}
					bad := false
					if f.area > tiny_area {
						pn := rig_cross(dst[f.b] - dst[f.a], dst[f.c] - dst[f.a])
						ratio := rig_length(pn) / f.area
						align := rig_surface_alignment(f.normal, pn, w[f.a], w[f.b], w[f.c], cp.tf.rotations)
						bad = !rig_finite_f(ratio) || ratio < .032 || align < RIG_REVERSAL_LIMIT
					}
					for e in 0 ..< 3 {
						a, b, length := rig_bind_triangle_edge(f, e)
						if length > tiny_edge && rig_distance_sq(dst[a], dst[b]) > (3.70*length)*(3.70*length) {
							bad = true
							break
						}
					}
					if bad {
						seed_mark[lvs[f.a]] = true
						seed_mark[lvs[f.b]] = true
						seed_mark[lvs[f.c]] = true
						any_seed = true
					}
				}
				if cp.moving == nil {
					copy(dst, m.vertices)
				} else {
					for v in moved_verts[p] {
						dst[v] = m.vertices[v]
					}
				}
			}
		}
		if !any_seed {
			break
		}

		fits += 1
		if prioritize {
			// Alternating projection may settle in a cycle where a later
			// safe pose always undoes the same earlier correction. Finish
			// with the failed constraints, then remeasure every pose.
			slice.stable_sort_by(c_poses[:], proc(a, b: Constraint_Pose) -> bool {
				return !a.unsafe && b.unsafe
			})
		}

		// Grow editable logical vertices 1-2 rings bounded by MAX_EDIT_LOGICAL_VERTS.
		edit_mark := make([]bool, lmesh.n_logical, scratch)
		copy(edit_mark, seed_mark)
		edit_count := 0
		for on in edit_mark {
			if on {
				edit_count += 1
			}
		}
		for ring in 0 ..< 2 {
			if edit_count >= MAX_EDIT_LOGICAL_VERTS {
				break
			}
			next_mark := make([]bool, lmesh.n_logical, scratch)
			copy(next_mark, edit_mark)
			for on, lv in edit_mark {
				if !on {
					continue
				}
				for edge in lmesh.adj[lv] {
					if ring == 0 || edit_count < 600 || edge.len < geom.scale * 0.025 {
						if !next_mark[edge.other] {
							next_mark[edge.other] = true
							edit_count += 1
							if edit_count >= MAX_EDIT_LOGICAL_VERTS {
								break
							}
						}
					}
				}
				if edit_count >= MAX_EDIT_LOGICAL_VERTS {
					break
				}
			}
			edit_mark = next_mark
		}

		edit_lvs_dyn := make([dynamic]i32, 0, edit_count, scratch)
		lv_to_edit := make([]i32, lmesh.n_logical, scratch)
		slice.fill(lv_to_edit, -1)
		for on, lv in edit_mark {
			if on {
				lv_to_edit[lv] = i32(len(edit_lvs_dyn))
				append(&edit_lvs_dyn, i32(lv))
			}
		}

		// Solve on the actual export palette first. Only introduce
		// neighboring bones when the locked palette cannot converge.
		cand := weights^
		if expand {
			cand = build_and_solve_local_fit(
				c, bones, cand, geom, lmesh, edit_lvs_dyn[:], lv_to_edit, c_poses[:], true, 6, scratch,
			)
		}
		cand = build_and_solve_local_fit(
			c, bones, cand, geom, lmesh, edit_lvs_dyn[:], lv_to_edit, c_poses[:], false, 12, scratch,
		)

		trial_stress := measure_combined_poses(c, bones, cand, geom, poses, scratch)
		trial_probes := measure_joint_probes(c, bones, cand, geom, sampled, frames, false, scratch)
		trial_score := total_repair_penalty(trial_stress, trial_probes)

		if trial_score + 1e-6 < best_score || !needs_repair(trial_stress) && !any_probe_bad(trial_probes) {
			changed := 0
			for lv in edit_lvs_dyn {
				alias := lmesh.groups[lv][0]
				if !slices_equal(weights^[alias[0]][alias[1]], cand[alias[0]][alias[1]]) {
					changed += len(lmesh.groups[lv])
				}
			}
			weights^ = cand
			expand, prioritize = false, false
			best_stress = trial_stress
			best_probes = trial_probes
			best_score = trial_score
			report.repairs += max(changed, 1)
			report.repair_passes += 1
			if !needs_repair(best_stress) && !any_probe_bad(best_probes) {
				break
			}
		} else {
			// Correcting a bend can expose a different weak direction.
			// Retain its constraint, not the regressed weights.
			added := false
			for r, i in trial_probes {
				if !active[i] && creature_joint_probe_bad(r) {
					active[i], added = true, true
				}
			}
			if !added && prioritize {
				break
			}
			prioritize = !added && expand
			expand = !added && !prioritize
		}
	}

	return best_stress, best_probes
}
