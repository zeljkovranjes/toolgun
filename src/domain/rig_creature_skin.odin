// Offline geodesic voxel and surface-graph skinning for arbitrary creatures
// (quadrupeds, winged humanoids, birds, dragons, spiders, insects, snakes,
// generic branched rigs). Runs in model space without humanoid priors, resists
// bleed across nearby limbs via volumetric exterior penalties and closed-shell
// facing checks, couples UV/hard-edge seams, handles disconnected sub-meshes,
// smooths near joints, and trims to 4 sorted normalized influences per vertex.
package domain

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strings"

@(private = "file")
MAX_INFLUENCES :: 4

@(private = "file")
DIJKSTRA_TOP :: 6

@(private = "file")
SMOOTH_TOP :: 8

@(private = "file")
VOXEL_TARGET_RES :: 96

@(private = "file")
VOXEL_MAX_CELLS :: 600_000

@(private = "file")
STRETCHES :: 8

@(private = "file")
Creature_Volume :: struct {
	cells:          []u8, // 0 empty, 1 surface, 2 interior, 3 exterior
	nx, ny, nz:     int,
	origin:         [3]f32,
	cell_size:      f32,
	interior_cells: int,
}

@(private = "file")
Bone_Segment :: struct {
	start:         [3]f32,
	end:           [3]f32,
	dir:           [3]f32,
	length:        f32,
	child_is_leaf: bool,
}

@(private = "file")
Bone_Geom :: struct {
	active:   bool,
	segments: []Bone_Segment,
	scale:    f32,
}

@(private = "file")
Sparse_Row :: struct {
	bones:   [SMOOTH_TOP]i32,
	weights: [SMOOTH_TOP]f32,
	count:   u8,
}

// Binds an arbitrary creature skeleton to a character's meshes in model space,
// producing cleaned 4-influence skin weights and a deformation validation report.
creature_bind :: proc(c: ^Rig_Character, bones: []Rig_Bone) -> (weights: Rig_Weights, report: Rig_Validation_Report, error: string) {
	caller_alloc := context.allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

	if rig_cancelled() {
		report = make_cancelled_report(caller_alloc)
		return nil, report, RIG_CANCELLED
	}
	if err := validate_bind_inputs(c, bones); err != "" {
		return nil, {}, err
	}

	scratch_heap: Rig_Scratch
	scratch := rig_scratch_open(&scratch_heap)
	defer rig_scratch_close(&scratch_heap)

	total_verts := 0
	for m in c.meshes {
		total_verts += len(m.vertices)
	}
	mesh_offsets := make([]int, len(c.meshes) + 1, scratch)
	for m, p in c.meshes {
		mesh_offsets[p + 1] = mesh_offsets[p] + len(m.vertices)
	}

	merged_verts := make([][3]f32, total_verts, scratch)
	total_tris := 0
	for m in c.meshes {
		total_tris += len(m.triangles)
	}
	merged_tris := make([]i32, total_tris, scratch)

	lo := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
	hi := -lo
	tri_cursor := 0
	for m, p in c.meshes {
		off := mesh_offsets[p]
		copy(merged_verts[off:], m.vertices)
		for pos in m.vertices {
			lo = rig_vmin(lo, pos)
			hi = rig_vmax(hi, pos)
		}
		for idx in m.triangles {
			merged_tris[tri_cursor] = idx + i32(off)
			tri_cursor += 1
		}
	}
	diag := rig_length(hi - lo)
	if !rig_finite_f(diag) || diag < 1e-6 {
		return nil, {}, "The model has no usable size."
	}

	if rig_cancelled() {
		report = make_cancelled_report(caller_alloc)
		return nil, report, RIG_CANCELLED
	}

	rig_progress_stage(.Skinning, 5)
	vol := build_creature_volume(c.meshes, lo, hi, scratch)
	if rig_cancelled() {
		report = make_cancelled_report(caller_alloc)
		return nil, report, RIG_CANCELLED
	}
	rig_progress_advance()

	weld_tol := max(diag * 1e-5, 1e-6)
	adj := rig_neighbors_raw(merged_verts, merged_tris, weld_tol, scratch)
	edges := len(adj.items)
	edge_lengths := make([]f32, edges, scratch)
	edge_conductances := make([]f32, edges, scratch)
	edge_sum: f64
	for v in 0 ..< total_verts {
		pv := merged_verts[v]
		for k in adj.offsets[v] ..< adj.offsets[v + 1] {
			l := rig_distance(pv, merged_verts[adj.items[k]])
			edge_lengths[k] = l
			edge_conductances[k] = 1 / max(l, diag * 1e-5)
			edge_sum += f64(l)
		}
	}
	avg_edge := edges > 0 ? f32(edge_sum / f64(edges)) : diag * 0.02

	if rig_cancelled() {
		report = make_cancelled_report(caller_alloc)
		return nil, report, RIG_CANCELLED
	}

	// Welded canonical mapping so UV seams do not break closed-shell detection.
	canon := build_canonical_map(merged_verts, adj, weld_tol, scratch)
	normals := compute_welded_normals(merged_verts, merged_tris, canon, scratch)
	components := rig_components(adj, scratch)
	comp_count := 0
	for cid in components {
		comp_count = max(comp_count, int(cid) + 1)
	}

	bgeoms := build_bone_geoms(bones, merged_verts, &vol, diag, scratch)
	any_active := false
	for bg in bgeoms {
		if bg.active {
			any_active = true
			break
		}
	}
	if !any_active {
		return nil, {}, "Creature skeleton has no deforming bones."
	}
	rig_progress_advance()

	if rig_cancelled() {
		report = make_cancelled_report(caller_alloc)
		return nil, report, RIG_CANCELLED
	}

	// Geodesic surface-graph solve (seeded via exterior-penalized + normal-aware straight distance).
	top_bones, top_dists, top_counts := solve_surface_geodesics(
		merged_verts, normals, adj, edge_lengths, components, comp_count,
		bones, bgeoms, &vol, avg_edge, diag, scratch,
	)
	if rig_cancelled() {
		report = make_cancelled_report(caller_alloc)
		return nil, report, RIG_CANCELLED
	}
	rig_progress_advance()

	// Convert geodesic distances to initial sparse rows.
	seed_rows := distances_to_sparse(
		total_verts, merged_verts, normals, bones, bgeoms, &vol, avg_edge, diag,
		top_bones, top_dists, top_counts, scratch,
	)

	// Transfer weights onto small disconnected surface-hugging accessories (eyes, teeth, claws, plates).
	apply_disconnected_hugging(
		merged_verts, components, comp_count, seed_rows, bgeoms, diag, scratch,
	)
	if rig_cancelled() {
		report = make_cancelled_report(caller_alloc)
		return nil, report, RIG_CANCELLED
	}

	// Smooth weights near joints via bounded sparse screened Laplacian diffusion,
	// then bound influence variation across short edges before top-4 trimming.
	smoothed_rows := smooth_near_joints(
		total_verts, adj, edge_conductances, seed_rows, avg_edge, diag, scratch,
	)
	seams := rig_surface_seams_make(c, scratch)
	couple_sparse_seams(seams, canon, mesh_offsets, smoothed_rows, scratch)
	bound_sparse_edge_variation(
		merged_verts, adj, edge_lengths, bones, smoothed_rows, diag, scratch,
	)
	if rig_cancelled() {
		report = make_cancelled_report(caller_alloc)
		return nil, report, RIG_CANCELLED
	}
	rig_progress_advance()

	// Couple split surface seams (both UV/hard-edge seams and welded vertex clusters).
	couple_sparse_seams(seams, canon, mesh_offsets, smoothed_rows, scratch)

	// Pack into Rig_Weights on scratch for validation and optional local stress repair.
	scratch_weights := pack_sparse_to_weights(c, bones, mesh_offsets, smoothed_rows, scratch)
	rig_progress_advance()

	if rig_cancelled() {
		report = make_cancelled_report(caller_alloc)
		return nil, report, RIG_CANCELLED
	}

	// Validate rest & deformed joint bends, running bounded local repair if needed.
	report = creature_validate_and_repair(c, bones, &scratch_weights, seams, canon, mesh_offsets, diag, scratch, caller_alloc)
	if rig_cancelled() {
		report = make_cancelled_report(caller_alloc)
		return nil, report, RIG_CANCELLED
	}

	// Final pack onto caller's allocator: copy validated rows verbatim into contiguous per-part blocks.
	weights = clone_packed_weights(c, bones, scratch_weights, caller_alloc)
	return weights, report, ""
}

@(private = "file")
validate_bind_inputs :: proc(c: ^Rig_Character, bones: []Rig_Bone) -> string {
	if c == nil || len(c.meshes) == 0 {
		return "The model contains no mesh."
	}
	any_vertex := false
	for m in c.meshes {
		if len(m.vertices) > 0 {
			any_vertex = true
		}
		for v in m.vertices {
			if !rig_finite(v) {
				return "The mesh contains non-finite coordinates."
			}
		}
		if len(m.triangles) % 3 != 0 {
			return "Invalid mesh topology."
		}
		for idx in m.triangles {
			if idx < 0 || int(idx) >= len(m.vertices) {
				return "Invalid mesh topology."
			}
		}
	}
	if !any_vertex {
		return "The model contains no mesh."
	}
	if len(bones) == 0 {
		return "Creature skeleton has no bones."
	}
	deforming := 0
	for b, i in bones {
		if b.role == "" || b.name == "" || b.role != b.name {
			return "Invalid bone role or name."
		}
		if b.parent < -1 || b.parent >= i {
			return "Invalid skeleton hierarchy."
		}
		if !rig_finite(b.position) {
			return "Invalid bone orientation or position."
		}
		q_len_sq := rig_q_length_sq(b.rotation)
		if !rig_finite_f(q_len_sq) || abs(q_len_sq - 1) > 0.001 {
			return "Invalid bone orientation or position."
		}
		if b.deform {
			deforming += 1
		}
	}
	if deforming == 0 {
		return "Creature skeleton has no deforming bones."
	}
	return ""
}

@(private = "file")
make_cancelled_report :: proc(allocator: runtime.Allocator) -> (r: Rig_Validation_Report) {
	r.issues = make([dynamic]Rig_Validation_Issue, 0, 1, allocator)
	append(&r.issues, Rig_Validation_Issue {
		code    = strings.clone("cancelled", allocator),
		message = strings.clone(RIG_CANCELLED, allocator),
		error   = true,
	})
	return r
}

@(private = "file")
build_creature_volume :: proc(meshes: []Rig_Mesh_Part, lo, hi: [3]f32, allocator: runtime.Allocator) -> Creature_Volume {
	extent := hi - lo
	max_extent := max(extent.x, extent.y, extent.z)
	cell_size := max(max_extent / f32(VOXEL_TARGET_RES), 1e-4)

	nx := int(math.ceil(extent.x / cell_size)) + 5
	ny := int(math.ceil(extent.y / cell_size)) + 5
	nz := int(math.ceil(extent.z / cell_size)) + 5
	total_cells := i64(nx) * i64(ny) * i64(nz)
	if total_cells > VOXEL_MAX_CELLS {
		scale := math.pow(f32(total_cells) / f32(VOXEL_MAX_CELLS), 1.0 / 3.0) * 1.05
		cell_size *= scale
		nx = max(5, int(math.ceil(extent.x / cell_size)) + 5)
		ny = max(5, int(math.ceil(extent.y / cell_size)) + 5)
		nz = max(5, int(math.ceil(extent.z / cell_size)) + 5)
	}

	v := Creature_Volume {
		cells     = make([]u8, nx * ny * nz, allocator),
		nx        = nx,
		ny        = ny,
		nz        = nz,
		origin    = lo - [3]f32{1, 1, 1} * cell_size * 2,
		cell_size = cell_size,
	}

	for m in meshes {
		for p in m.vertices {
			idx := volume_index(&v, p)
			if idx >= 0 {
				v.cells[idx] = 1
			}
		}
		for t := 0; t + 2 < len(m.triangles); t += 3 {
			if (t & 4095) == 0 && rig_cancelled() {
				return v
			}
			a, b, d := m.vertices[m.triangles[t]], m.vertices[m.triangles[t + 1]], m.vertices[m.triangles[t + 2]]
			longest := max(rig_distance(a, b), max(rig_distance(a, d), rig_distance(b, d)))
			divisions := clamp(int(math.ceil(longest / (cell_size * 0.45))), 1, 256)
			for u in 0 ..= divisions {
				fu := f32(u) / f32(divisions)
				for w in 0 ..= divisions - u {
					fw := f32(w) / f32(divisions)
					idx := volume_index(&v, a + (b - a) * fu + (d - a) * fw)
					if idx >= 0 {
						v.cells[idx] = 1
					}
				}
			}
		}
	}

	// Exterior flood fill from (0, 0, 0).
	n := nx * ny * nz
	queue := make([dynamic]i32, 0, min(n / 4, 65536), allocator)
	append(&queue, 0)
	v.cells[0] = 3
	nxy := nx * ny
	for head := 0; head < len(queue); head += 1 {
		if (head & 16383) == 0 && rig_cancelled() {
			return v
		}
		idx := int(queue[head])
		x := idx % nx
		y := (idx / nx) % ny
		z := idx / nxy
		if x > 0 && v.cells[idx - 1] == 0 {v.cells[idx - 1] = 3; append(&queue, i32(idx - 1))}
		if x + 1 < nx && v.cells[idx + 1] == 0 {v.cells[idx + 1] = 3; append(&queue, i32(idx + 1))}
		if y > 0 && v.cells[idx - nx] == 0 {v.cells[idx - nx] = 3; append(&queue, i32(idx - nx))}
		if y + 1 < ny && v.cells[idx + nx] == 0 {v.cells[idx + nx] = 3; append(&queue, i32(idx + nx))}
		if z > 0 && v.cells[idx - nxy] == 0 {v.cells[idx - nxy] = 3; append(&queue, i32(idx - nxy))}
		if z + 1 < nz && v.cells[idx + nxy] == 0 {v.cells[idx + nxy] = 3; append(&queue, i32(idx + nxy))}
	}

	interior := 0
	for &c in v.cells {
		if c == 0 {
			c = 2
			interior += 1
		}
	}
	v.interior_cells = interior
	return v
}

@(private = "file")
volume_index :: #force_inline proc "contextless" (v: ^Creature_Volume, p: [3]f32) -> int {
	q := (p - v.origin) / v.cell_size
	x, y, z := int(math.floor(q.x)), int(math.floor(q.y)), int(math.floor(q.z))
	return x < 0 || y < 0 || z < 0 || x >= v.nx || y >= v.ny || z >= v.nz ? -1 : x + v.nx * (y + v.ny * z)
}

@(private = "file")
volume_contains :: #force_inline proc "contextless" (v: ^Creature_Volume, p: [3]f32) -> bool {
	i := volume_index(v, p)
	return i >= 0 && (v.cells[i] == 1 || v.cells[i] == 2)
}

@(private = "file")
volume_exterior_length :: proc "contextless" (v: ^Creature_Volume, start, end: [3]f32) -> f32 {
	length := rig_distance(start, end)
	if length <= 1e-6 {
		return 0
	}
	samples := clamp(int(math.ceil(length / (v.cell_size * 0.5))), 1, 128)
	outside := 0
	for i in 0 ..< samples {
		if !volume_contains(v, rig_lerp(start, end, (f32(i) + 0.5) / f32(samples))) {
			outside += 1
		}
	}
	return length * f32(outside) / f32(samples)
}

@(private = "file")
build_canonical_map :: proc(verts: [][3]f32, adj: Rig_Adjacency, weld_tol: f32, allocator: runtime.Allocator) -> []i32 {
	n := len(verts)
	canon := make([]i32, n, allocator)
	for i in 0 ..< n {
		canon[i] = i32(i)
	}
	t2 := weld_tol * weld_tol
	find_root :: proc "contextless" (c_map: []i32, x: i32) -> i32 {
		r := x
		for c_map[r] != r {
			c_map[r] = c_map[c_map[r]]
			r = c_map[r]
		}
		return r
	}
	for v in 0 ..< n {
		pv := verts[v]
		for u in rig_neighbors_of(adj, v) {
			if rig_distance_sq(pv, verts[u]) <= t2 {
				ra := find_root(canon, i32(v))
				rb := find_root(canon, u)
				if ra != rb {
					canon[max(ra, rb)] = min(ra, rb)
				}
			}
		}
	}
	for i in 0 ..< n {
		canon[i] = find_root(canon, i32(i))
	}
	return canon
}

@(private = "file")
compute_welded_normals :: proc(verts: [][3]f32, tris: []i32, canon: []i32, allocator: runtime.Allocator) -> [][3]f32 {
	n := len(verts)
	remap := make([]i32, n, allocator)
	slice.fill(remap, -1)
	canon_verts := make([dynamic][3]f32, 0, n, allocator)
	for v in 0 ..< n {
		c := canon[v]
		if remap[c] < 0 {
			remap[c] = i32(len(canon_verts))
			append(&canon_verts, verts[c])
		}
		remap[v] = remap[c]
	}
	canon_tris := make([dynamic]i32, 0, len(tris), allocator)
	for t := 0; t + 2 < len(tris); t += 3 {
		a, b, d := remap[tris[t]], remap[tris[t + 1]], remap[tris[t + 2]]
		if a != b && b != d && a != d {
			append(&canon_tris, a, b, d)
		}
	}
	normals := make([][3]f32, n, allocator)
	if len(canon_tris) == 0 {
		return normals
	}

	cn := len(canon_verts)
	cadj := rig_neighbors_raw(canon_verts[:], canon_tris[:], 0, allocator)
	components := rig_components(cadj, allocator)
	comp_count := 0
	for cid in components {
		comp_count = max(comp_count, int(cid) + 1)
	}
	origins := make([][3]f32, comp_count, allocator)
	assigned := make([]bool, comp_count, allocator)
	for v in 0 ..< cn {
		cid := components[v]
		if !assigned[cid] {
			origins[cid] = canon_verts[v]
			assigned[cid] = true
		}
	}
	volumes := make([]f64, comp_count, allocator)
	areas := make([]f64, comp_count, allocator)
	edge_total := make([]int, comp_count, allocator)
	edge_paired := make([]int, comp_count, allocator)
	edge_nonmanifold := make([]int, comp_count, allocator)
	canon_normals := make([][3]f32, cn, allocator)

	Edge_Info :: struct {
		count, direction, comp: i32,
	}
	edges := make(map[u64]Edge_Info, len(canon_tris), allocator)
	for t := 0; t + 2 < len(canon_tris); t += 3 {
		a, b, d := canon_tris[t], canon_tris[t + 1], canon_tris[t + 2]
		pa, pb, pd := canon_verts[a], canon_verts[b], canon_verts[d]
		nrm := rig_cross(pb - pa, pd - pa)
		area := rig_length(nrm)
		if area < 1e-12 {
			continue
		}
		nrm /= area
		cid := components[a]
		areas[cid] += f64(area) * 0.5
		origin := origins[cid]
		volumes[cid] += f64(rig_dot(pa - origin, rig_cross(pb - origin, pd - origin)))
		tri_idx := [3]i32{a, b, d}
		for corner in 0 ..< 3 {
			v := tri_idx[corner]
			nn := tri_idx[(corner + 1) % 3]
			oo := tri_idx[(corner + 2) % 3]
			x := canon_verts[nn] - canon_verts[v]
			y := canon_verts[oo] - canon_verts[v]
			canon_normals[v] += nrm * math.atan2(rig_length(rig_cross(x, y)), rig_dot(x, y))
			key := u64(u32(min(v, nn))) << 32 | u64(u32(max(v, nn)))
			e := edges[key]
			edges[key] = {e.count + 1, e.direction + (v < nn ? 1 : -1), cid}
		}
	}
	for _, e in edges {
		edge_total[e.comp] += 1
		if e.count == 2 && e.direction == 0 {
			edge_paired[e.comp] += 1
		} else if e.count > 2 {
			edge_nonmanifold[e.comp] += 1
		}
	}
	comp_valid := make([]bool, comp_count, allocator)
	for c in 0 ..< comp_count {
		if edge_total[c] > 0 && edge_paired[c] * 100 >= edge_total[c] * 85 && edge_nonmanifold[c] * 100 <= edge_total[c] * 5 && abs(volumes[c]) > 0.02 * math.pow(areas[c], 1.5) {
			comp_valid[c] = true
		}
	}
	for v in 0 ..< cn {
		cid := components[v]
		length := rig_length(canon_normals[v])
		if comp_valid[cid] && length > 1e-6 {
			sign: f32 = volumes[cid] > 0 ? 1 : -1
			canon_normals[v] = canon_normals[v] * (sign / length)
		} else {
			canon_normals[v] = {}
		}
	}
	for v in 0 ..< n {
		normals[v] = canon_normals[remap[v]]
	}
	return normals
}

@(private = "file")
build_bone_geoms :: proc(bones: []Rig_Bone, verts: [][3]f32, vol: ^Creature_Volume, diag: f32, allocator: runtime.Allocator) -> []Bone_Geom {
	nb := len(bones)
	children := make([][dynamic]int, nb, allocator)
	for &ch in children {
		ch = make([dynamic]int, 0, 4, allocator)
	}
	for b, i in bones {
		if !b.deform || b.parent < 0 {
			continue
		}
		p := b.parent
		for p >= 0 && !bones[p].deform {
			p = bones[p].parent
		}
		if p >= 0 {
			append(&children[p], i)
		}
	}

	// Detect exterior origin-roots (e.g. ground root at (0,0,0) far outside the mesh)
	// when they have deforming descendants inside/near the mesh.
	root_skip := make([]bool, nb, allocator)
	if nb > 1 {
		ext_thresh := max(vol.cell_size * 3.0, diag * 0.04)
		ext_thresh_sq := ext_thresh * ext_thresh
		for b, i in bones {
			if !b.deform || b.parent >= 0 || len(children[i]) == 0 {
				continue
			}
			if volume_contains(vol, b.position) {
				continue
			}
			near := false
			for p in verts {
				if rig_distance_sq(p, b.position) <= ext_thresh_sq {
					near = true
					break
				}
			}
			if !near {
				// Only skip if at least one child is closer to or inside the mesh.
				child_near := false
				for c in children[i] {
					if volume_contains(vol, bones[c].position) {
						child_near = true
						break
					}
					for p in verts {
						if rig_distance_sq(p, bones[c].position) <= ext_thresh_sq {
							child_near = true
							break
						}
					}
					if child_near {
						break
					}
				}
				if child_near {
					root_skip[i] = true
				}
			}
		}
	}

	geoms := make([]Bone_Geom, nb, allocator)
	for b, i in bones {
		if !b.deform || root_skip[i] {
			continue
		}
		geoms[i].active = true
		segs := make([dynamic]Bone_Segment, 0, max(1, len(children[i])), allocator)
		min_len := math.INF_F32
		if b.parent >= 0 && !root_skip[b.parent] && bones[b.parent].deform {
			pl := rig_distance(b.position, bones[b.parent].position)
			if pl > diag * 1e-4 {
				min_len = min(min_len, pl)
			}
		}

		if len(children[i]) > 0 {
			is_hub := len(children[i]) >= 2
			has_parent := b.parent >= 0 && !root_skip[b.parent] && bones[b.parent].deform
			p_axis: [3]f32
			if has_parent {
				pv := b.position - bones[b.parent].position
				if rig_length_sq(pv) > 1e-8 {
					p_axis = rig_normalize(pv)
				}
			}
			for c in children[i] {
				start := b.position
				dvec := bones[c].position - start
				slen := rig_length(dvec)
				sdir := slen > 1e-6 ? dvec / slen : [3]f32{0, 1, 0}
				is_axial := !is_hub || (has_parent && rig_length_sq(p_axis) > 0.5 && rig_dot(sdir, p_axis) > 0.45)
				end := is_axial ? bones[c].position : start + dvec * 0.55
				seg_len := is_axial ? slen : slen * 0.55
				if seg_len > diag * 1e-4 {
					min_len = min(min_len, seg_len)
				}
				append(&segs, Bone_Segment {
					start         = start,
					end           = end,
					dir           = sdir,
					length        = seg_len,
					child_is_leaf = is_axial && len(children[c]) == 0,
				})
			}
			if is_hub && has_parent {
				stub_end := rig_lerp(b.position, bones[b.parent].position, 0.30)
				stub_vec := stub_end - b.position
				stub_len := rig_length(stub_vec)
				if stub_len > 1e-6 {
					append(&segs, Bone_Segment {
						start         = b.position,
						end           = stub_end,
						dir           = stub_vec / stub_len,
						length        = stub_len,
						child_is_leaf = false,
					})
				}
			}
		} else {
			// Leaf bone: conservatively extend into interior mesh directly ahead
			// without shooting across internal cavities into unrelated bones.
			start := b.position
			end := start
			sdir := [3]f32{0, 1, 0}
			if b.parent >= 0 {
				pvec := start - bones[b.parent].position
				plen := rig_length(pvec)
				if plen > 1e-6 {
					sdir = pvec / plen
					max_reach := min(plen * 0.30, diag * 0.04)
					best_proj: f32 = 0
					for p in verts {
						delta := p - start
						proj := rig_dot(delta, sdir)
						if proj <= 0 || proj > max_reach {
							continue
						}
						dist := rig_length(delta)
						if proj < dist * 0.85 {
							continue
						}
						if vol.interior_cells > 0 && volume_exterior_length(vol, start, p) > vol.cell_size * 0.5 {
							continue
						}
						nearer_other := false
						d_self_sq := rig_distance_sq(p, start)
						for ob, obi in bones {
							if obi == i || obi == b.parent || !ob.deform || root_skip[obi] {
								continue
							}
							if rig_distance_sq(p, ob.position) * 1.15 < d_self_sq {
								nearer_other = true
								break
							}
						}
						if nearer_other {
							continue
						}
						best_proj = max(best_proj, proj)
					}
					if best_proj > vol.cell_size * 0.5 {
						reach := best_proj * 0.55
						end = start + sdir * reach
						min_len = min(min_len, reach)
					}
				}
			}
			append(&segs, Bone_Segment {
				start         = start,
				end           = end,
				dir           = sdir,
				length        = rig_distance(start, end),
				child_is_leaf = false,
			})
		}

		geoms[i].segments = segs[:]
		if !rig_finite_f(min_len) {
			min_len = diag * 0.15
		}
		geoms[i].scale = clamp(min_len, diag * 0.025, diag * 0.40)
	}
	return geoms
}

@(private = "file")
bone_euclidean_distance :: #force_inline proc "contextless" (p: [3]f32, bg: Bone_Geom) -> (dist: f32, anchor: [3]f32) {
	dist = math.INF_F32
	for seg in bg.segments {
		q := rig_closest_on_segment(p, seg.start, seg.end)
		d := rig_distance(p, q)
		if seg.child_is_leaf && seg.length > 1e-6 {
			over := rig_dot(p - seg.end, seg.dir)
			if over > 0 {
				d += 0.75 * over
			}
		}
		if d < dist {
			dist = d
			anchor = q
		}
	}
	return
}

@(private = "file")
bone_straight_distance :: proc "contextless" (p, normal: [3]f32, bg: Bone_Geom, vol: ^Creature_Volume, diag: f32) -> (distance, facing: f32) {
	d, anchor := bone_euclidean_distance(p, bg)
	if !rig_finite_f(d) {
		return math.INF_F32, 1
	}
	ext: f32
	if vol.interior_cells > 0 {
		ext = volume_exterior_length(vol, anchor, p)
		if ext > vol.cell_size * 1.2 {
			d += 8.0 * (ext - vol.cell_size * 1.2)
		}
	}
	facing = 1
	if d > diag * 1e-5 && normal != {} {
		raw_d := rig_distance(p, anchor)
		if raw_d > diag * 1e-5 {
			align := rig_dot(normal, (p - anchor) / raw_d)
			if rig_finite_f(align) {
				facing = 1.0 / max(0.08, (1.0 + align) * 0.5)
				d *= facing
			}
		}
	}
	return d, facing
}

@(private = "file")
Dijkstra_Node :: struct {
	dist:   f32,
	vertex: i32,
	bone:   i32,
}

@(private = "file")
dheap_push :: proc(h: ^[dynamic]Dijkstra_Node, item: Dijkstra_Node) {
	append(h, item)
	i := len(h^) - 1
	for i > 0 {
		p := (i - 1) / 2
		if h[p].dist <= h[i].dist {
			break
		}
		h[p], h[i] = h[i], h[p]
		i = p
	}
}

@(private = "file")
dheap_pop :: proc(h: ^[dynamic]Dijkstra_Node) -> Dijkstra_Node {
	top := h[0]
	last := pop(h)
	if len(h^) > 0 {
		h[0] = last
		i := 0
		n := len(h^)
		for {
			l, r := 2 * i + 1, 2 * i + 2
			smallest := i
			if l < n && h[l].dist < h[smallest].dist {
				smallest = l
			}
			if r < n && h[r].dist < h[smallest].dist {
				smallest = r
			}
			if smallest == i {
				break
			}
			h[i], h[smallest] = h[smallest], h[i]
			i = smallest
		}
	}
	return top
}

@(private = "file")
topk_insert :: proc "contextless" (bones: []i32, dists: []f32, count: ^u8, b: i32, d: f32) -> bool {
	c := int(count^)
	for i in 0 ..< c {
		if bones[i] == b {
			if d >= dists[i] {
				return false
			}
			dists[i] = d
			// Bubble left to maintain ascending order.
			j := i
			for j > 0 && dists[j] < dists[j - 1] {
				dists[j], dists[j - 1] = dists[j - 1], dists[j]
				bones[j], bones[j - 1] = bones[j - 1], bones[j]
				j -= 1
			}
			return true
		}
	}
	if c == DIJKSTRA_TOP && d >= dists[DIJKSTRA_TOP - 1] {
		return false
	}
	pos := min(c, DIJKSTRA_TOP - 1)
	if c < DIJKSTRA_TOP {
		count^ += 1
	}
	bones[pos] = b
	dists[pos] = d
	for pos > 0 && dists[pos] < dists[pos - 1] {
		dists[pos], dists[pos - 1] = dists[pos - 1], dists[pos]
		bones[pos], bones[pos - 1] = bones[pos - 1], bones[pos]
		pos -= 1
	}
	return true
}

@(private = "file")
solve_surface_geodesics :: proc(
	verts: [][3]f32,
	normals: [][3]f32,
	adj: Rig_Adjacency,
	edge_lengths: []f32,
	components: []i32,
	comp_count: int,
	bones: []Rig_Bone,
	bgeoms: []Bone_Geom,
	vol: ^Creature_Volume,
	avg_edge: f32,
	diag: f32,
	allocator: runtime.Allocator,
) -> (top_bones: []i32, top_dists: []f32, top_counts: []u8) {
	n := len(verts)
	nb := len(bones)
	top_bones = make([]i32, n * DIJKSTRA_TOP, allocator)
	top_dists = make([]f32, n * DIJKSTRA_TOP, allocator)
	top_counts = make([]u8, n, allocator)
	slice.fill(top_bones, -1)
	slice.fill(top_dists, math.INF_F32)

	// Measure per-vertex nearest penalized distance + shortlist of close candidate bones.
	CAND :: 8
	cand_bones := make([]i32, n * CAND, allocator)
	cand_dists := make([]f32, n * CAND, allocator)
	cand_counts := make([]u8, n, allocator)
	nearest_dist := make([]f32, n, allocator)
	slice.fill(cand_bones, -1)
	slice.fill(cand_dists, math.INF_F32)
	slice.fill(nearest_dist, math.INF_F32)

	Seed_Job :: struct {
		verts:        [][3]f32,
		normals:      [][3]f32,
		bgeoms:       []Bone_Geom,
		vol:          ^Creature_Volume,
		diag:         f32,
		cand_bones:   []i32,
		cand_dists:   []f32,
		cand_counts:  []u8,
		nearest_dist: []f32,
	}
	sjob := Seed_Job{verts, normals, bgeoms, vol, diag, cand_bones, cand_dists, cand_counts, nearest_dist}
	CHUNK :: 1024
	workers := rig_work_workers(n)
	rig_parallel_for((n + CHUNK - 1) / CHUNK, workers, &sjob, proc(raw: rawptr, _, item: int) {
		j := (^Seed_Job)(raw)
		if rig_cancelled() {
			return
		}
		num_bones := len(j.bgeoms)
		Pair :: struct {
			b: i32,
			d: f32,
		}
		arena: runtime.Arena
		context.allocator = runtime.arena_allocator(&arena)
		defer runtime.arena_destroy(&arena)
		euclid := make([dynamic]Pair, 0, num_bones)

		first := item * CHUNK
		last := min(first + CHUNK, len(j.verts))
		for v in first ..< last {
			p := j.verts[v]
			nrm := j.normals[v]
			clear(&euclid)
			for b in 0 ..< num_bones {
				if !j.bgeoms[b].active {
					continue
				}
				d, _ := bone_euclidean_distance(p, j.bgeoms[b])
				append(&euclid, Pair{i32(b), d})
			}
			slice.sort_by(euclid[:], proc(a, b: Pair) -> bool {
				return a.d != b.d ? a.d < b.d : a.b < b.b
			})
			best := math.INF_F32
			base := v * CAND
			cnt := 0
			for item_pair in euclid {
				if item_pair.d > best + j.diag * 0.025 && cnt >= 2 {
					break
				}
				sd, _ := bone_straight_distance(p, nrm, j.bgeoms[item_pair.b], j.vol, j.diag)
				best = min(best, sd)
				// Insert sorted into vertex's candidate list.
				at := cnt
				for at > 0 && sd < j.cand_dists[base + at - 1] {
					at -= 1
				}
				if at < CAND {
					end := min(cnt, CAND - 1)
					for k := end; k > at; k -= 1 {
						j.cand_dists[base + k] = j.cand_dists[base + k - 1]
						j.cand_bones[base + k] = j.cand_bones[base + k - 1]
					}
					j.cand_dists[base + at] = sd
					j.cand_bones[base + at] = item_pair.b
					if cnt < CAND {
						cnt += 1
					}
				}
			}
			j.cand_counts[v] = u8(cnt)
			j.nearest_dist[v] = best
		}
	})

	if rig_cancelled() {
		return
	}

	// Compute per-(bone, component, stretch) baseline minimum distance for seed eligibility.
	stride_comp := comp_count * STRETCHES
	baseline := make([]f32, nb * stride_comp, allocator)
	slice.fill(baseline, math.INF_F32)

	stretch_of :: #force_inline proc "contextless" (p: [3]f32, bg: Bone_Geom) -> int {
		best_seg := bg.segments[0]
		if len(bg.segments) > 1 {
			best_d2 := math.INF_F32
			for seg in bg.segments {
				q := rig_closest_on_segment(p, seg.start, seg.end)
				d2 := rig_distance_sq(p, q)
				if d2 < best_d2 {
					best_d2 = d2
					best_seg = seg
				}
			}
		}
		slen_sq := best_seg.length * best_seg.length
		if slen_sq <= 1e-12 {
			return 0
		}
		return clamp(int(rig_dot(p - best_seg.start, best_seg.end - best_seg.start) / slen_sq * STRETCHES), 0, STRETCHES - 1)
	}

	for v in 0 ..< n {
		p := verts[v]
		cid := int(components[v])
		base := v * CAND
		cnt := int(cand_counts[v])
		nd := nearest_dist[v]
		for k in 0 ..< cnt {
			b := int(cand_bones[base + k])
			d := cand_dists[base + k]
			band := clamp(bgeoms[b].scale * 0.08, diag * 0.002, diag * 0.012)
			if d <= nd + band {
				st := stretch_of(p, bgeoms[b])
				idx := b * stride_comp + cid * STRETCHES + st
				baseline[idx] = min(baseline[idx], d)
			}
		}
	}

	heap := make([dynamic]Dijkstra_Node, 0, min(n * 2, 65536), allocator)
	for v in 0 ..< n {
		p := verts[v]
		cid := int(components[v])
		base := v * CAND
		cnt := int(cand_counts[v])
		nd := nearest_dist[v]
		v_off := v * DIJKSTRA_TOP
		for k in 0 ..< cnt {
			b := int(cand_bones[base + k])
			d := cand_dists[base + k]
			band := clamp(bgeoms[b].scale * 0.08, diag * 0.002, diag * 0.012)
			if d > nd + band {
				continue
			}
			st := stretch_of(p, bgeoms[b])
			base_d := baseline[b * stride_comp + cid * STRETCHES + st]
			if d <= base_d + diag * 0.02 {
				if topk_insert(top_bones[v_off:v_off + DIJKSTRA_TOP], top_dists[v_off:v_off + DIJKSTRA_TOP], &top_counts[v], i32(b), d) {
					dheap_push(&heap, {d, i32(v), i32(b)})
				}
			}
		}
	}

	// Bounded multi-source Top-K geodesic propagation.
	max_sigma := max(diag * 0.050, avg_edge * 1.5)
	max_pops := max(2_500_000, n * 36)
	pops := 0
	for len(heap) > 0 && pops < max_pops {
		if (pops & 8191) == 0 && rig_cancelled() {
			return
		}
		pops += 1
		cur := dheap_pop(&heap)
		v := int(cur.vertex)
		v_off := v * DIJKSTRA_TOP
		vcnt := int(top_counts[v])
		active := false
		for i in 0 ..< vcnt {
			if top_bones[v_off + i] == cur.bone {
				active = top_dists[v_off + i] == cur.dist
				break
			}
		}
		if !active {
			continue
		}
		d0 := top_dists[v_off]
		b0 := int(top_bones[v_off])
		sigma_v := clamp(max(0.28 * bgeoms[b0].scale, avg_edge * 1.35), diag * 0.008, max_sigma)
		if cur.dist - d0 > sigma_v * 5.2 {
			continue
		}
		bg := bgeoms[cur.bone]
		for e in adj.offsets[v] ..< adj.offsets[v + 1] {
			nb_v := int(adj.items[e])
			elen := edge_lengths[e]
			n_off := nb_v * DIJKSTRA_TOP
			if top_counts[nb_v] > 0 && cur.dist + elen - top_dists[n_off] > max_sigma * 5.2 {
				continue
			}
			if top_counts[nb_v] == DIJKSTRA_TOP && cur.dist + elen >= top_dists[n_off + DIJKSTRA_TOP - 1] {
				continue
			}
			facing: f32 = 1
			if elen > 0 && normals[nb_v] != {} {
				p_nb := verts[nb_v]
				_, anchor := bone_euclidean_distance(p_nb, bg)
				raw_d := rig_distance(p_nb, anchor)
				if raw_d > diag * 1e-5 {
					align := rig_dot(normals[nb_v], (p_nb - anchor) / raw_d)
					if rig_finite_f(align) {
						facing = 1.0 / max(0.08, (1.0 + align) * 0.5)
					}
				}
			}
			next_d := cur.dist + elen * facing
			if top_counts[nb_v] > 0 && next_d - top_dists[n_off] > max_sigma * 5.2 {
				continue
			}
			if topk_insert(top_bones[n_off:n_off + DIJKSTRA_TOP], top_dists[n_off:n_off + DIJKSTRA_TOP], &top_counts[nb_v], cur.bone, next_d) {
				dheap_push(&heap, {next_d, i32(nb_v), cur.bone})
			}
		}
	}
	return
}

@(private = "file")
distances_to_sparse :: proc(
	n: int,
	verts: [][3]f32,
	normals: [][3]f32,
	bones: []Rig_Bone,
	bgeoms: []Bone_Geom,
	vol: ^Creature_Volume,
	avg_edge: f32,
	diag: f32,
	top_bones: []i32,
	top_dists: []f32,
	top_counts: []u8,
	allocator: runtime.Allocator,
) -> []Sparse_Row {
	rows := make([]Sparse_Row, n, allocator)
	for v in 0 ..< n {
		v_off := v * DIJKSTRA_TOP
		cnt := int(top_counts[v])
		if cnt == 0 {
			// Fallback: direct penalized distance across active bones.
			best_b := i32(-1)
			best_d := math.INF_F32
			for _, b in bones {
				if !bgeoms[b].active {
					continue
				}
				d, _ := bone_straight_distance(verts[v], normals[v], bgeoms[b], vol, diag)
				if d < best_d {
					best_d = d
					best_b = i32(b)
				}
			}
			if best_b < 0 {
				for b_def, b in bones {
					if b_def.deform {
						best_b = i32(b)
						break
					}
				}
			}
			rows[v].bones[0] = best_b
			rows[v].weights[0] = 1
			rows[v].count = 1
			continue
		}

		d0 := top_dists[v_off]
		max_sigma := max(diag * 0.050, avg_edge * 1.5)
		sum64: f64
		vals: [DIJKSTRA_TOP]f32
		for k in 0 ..< cnt {
			bk := int(top_bones[v_off + k])
			sigma_k := clamp(max(0.30 * bgeoms[bk].scale, avg_edge * 1.35), diag * 0.008, max_sigma)
			w := math.exp(-max(0, top_dists[v_off + k] - d0) / sigma_k)
			vals[k] = w
			sum64 += f64(w)
		}
		if sum64 <= 1e-30 {
			rows[v].bones[0] = top_bones[v_off]
			rows[v].weights[0] = 1
			rows[v].count = 1
			continue
		}
		inv := f32(1.0 / sum64)
		for k in 0 ..< cnt {
			rows[v].bones[k] = top_bones[v_off + k]
			rows[v].weights[k] = vals[k] * inv
		}
		rows[v].count = u8(cnt)
	}
	return rows
}

// Small disconnected accessories (eyes, teeth, claws, plates) copy the nearest
// larger component's skinning when sitting closely on it without a bone passing through.
@(private = "file")
apply_disconnected_hugging :: proc(
	verts: [][3]f32,
	components: []i32,
	comp_count: int,
	rows: []Sparse_Row,
	bgeoms: []Bone_Geom,
	diag: f32,
	allocator: runtime.Allocator,
) {
	if comp_count <= 1 {
		return
	}
	comp_verts := make([][dynamic]i32, comp_count, allocator)
	for &cv in comp_verts {
		cv = make([dynamic]i32, 0, 16, allocator)
	}
	for c, v in components {
		append(&comp_verts[c], i32(v))
	}

	cell := max(diag * 0.025, 1e-4)
	key_of :: #force_inline proc "contextless" (p: [3]f32, cell: f32) -> [3]i64 {
		return {i64(math.floor(p.x / cell)), i64(math.floor(p.y / cell)), i64(math.floor(p.z / cell))}
	}
	grid := make(map[[3]i64][dynamic]i32, len(verts) / 4 + 16, allocator)
	for p, v in verts {
		key := key_of(p, cell)
		list, ok := &grid[key]
		if !ok {
			grid[key] = make([dynamic]i32, 0, 4, allocator)
			list = &grid[key]
		}
		append(list, i32(v))
	}

	order := make([]int, comp_count, allocator)
	for i in 0 ..< comp_count {
		order[i] = i
	}
	context.user_ptr = &comp_verts
	slice.stable_sort_by(order, proc(a, b: int) -> bool {
		cv := (^[][dynamic]i32)(context.user_ptr)^
		return len(cv[a]) > len(cv[b])
	})

	search_rad := cell * 2.0
	rad_sq := search_rad * search_rad

	for cid in order {
		cv := comp_verts[cid]
		if len(cv) == 0 || len(cv) * 3 > len(verts) {
			continue
		}
		// Bounding radius of this component.
		center: [3]f32
		for v in cv {
			center += verts[v]
		}
		center /= f32(len(cv))
		r_sq: f32
		for v in cv {
			r_sq = max(r_sq, rig_distance_sq(verts[v], center))
		}
		radius := math.sqrt(r_sq)
		if radius > diag * 0.14 {
			continue
		}
		// Skip if a bone segment actually threads through this component's interior.
		threaded := false
		for bg in bgeoms {
			if !bg.active {
				continue
			}
			d, _ := bone_euclidean_distance(center, bg)
			if d < radius * 0.65 {
				threaded = true
				break
			}
		}
		if threaded {
			continue
		}

		// Find closest vertex in a strictly larger component within search_rad.
		hosts := make([]i32, len(cv), allocator)
		slice.fill(hosts, -1)
		matched := 0
		for v, idx in cv {
			p := verts[v]
			key := key_of(p, cell)
			best_sq := rad_sq
			best_host := i32(-1)
			for dx in i64(-2) ..= 2 {
				for dy in i64(-2) ..= 2 {
					for dz in i64(-2) ..= 2 {
						bucket, ok := grid[key + {dx, dy, dz}]
						if !ok {
							continue
						}
						for other in bucket {
							ocid := int(components[other])
							if ocid == cid || len(comp_verts[ocid]) <= len(cv) {
								continue
							}
							d2 := rig_distance_sq(p, verts[other])
							if d2 < best_sq {
								best_sq = d2
								best_host = other
							}
						}
					}
				}
			}
			hosts[idx] = best_host
			if best_host >= 0 {
				matched += 1
			}
		}
		if f32(matched) < f32(len(cv)) * 0.75 {
			continue
		}
		// Small rigid accessory: average host weights so the piece does not shear.
		acc_b := make([dynamic]i32, 0, 16, allocator)
		acc_w := make([dynamic]f64, 0, 16, allocator)
		for h in hosts {
			if h < 0 {
				continue
			}
			r := rows[h]
			for k in 0 ..< int(r.count) {
				b := r.bones[k]
				at := 0
				for at < len(acc_b) && acc_b[at] != b {
					at += 1
				}
				if at == len(acc_b) {
					append(&acc_b, b)
					append(&acc_w, 0)
				}
				acc_w[at] += f64(r.weights[k])
			}
		}
		if len(acc_b) > 0 {
			rigid_row := build_sparse_row_from_accum(acc_b[:], acc_w[:])
			if rigid_row.count > 0 {
				for v in cv {
					rows[v] = rigid_row
				}
			}
		}
	}
}

@(private = "file")
build_sparse_row_from_accum :: proc(bones: []i32, weights: []f64) -> Sparse_Row {
	Pair :: struct {
		b: i32,
		w: f64,
	}
	buf: [64]Pair
	cnt := min(len(bones), len(buf))
	for i in 0 ..< cnt {
		buf[i] = {bones[i], weights[i]}
	}
	slice.sort_by(buf[:cnt], proc(a, b: Pair) -> bool {
		return a.w != b.w ? a.w > b.w : a.b < b.b
	})
	keep := min(cnt, SMOOTH_TOP)
	sum: f64
	for i in 0 ..< keep {
		if buf[i].w > 0 {
			sum += buf[i].w
		}
	}
	out: Sparse_Row
	if sum <= 1e-30 {
		return out
	}
	inv := 1.0 / sum
	k := 0
	for i in 0 ..< keep {
		if buf[i].w <= 0 {
			continue
		}
		out.bones[k] = buf[i].b
		out.weights[k] = f32(buf[i].w * inv)
		k += 1
	}
	out.count = u8(k)
	return out
}

@(private = "file")
smooth_near_joints :: proc(
	n: int,
	adj: Rig_Adjacency,
	edge_conductances: []f32,
	seed_rows: []Sparse_Row,
	avg_edge: f32,
	diag: f32,
	allocator: runtime.Allocator,
) -> []Sparse_Row {
	cur := make([]Sparse_Row, n, allocator)
	next := make([]Sparse_Row, n, allocator)
	copy(cur, seed_rows)

	edge_ratio := clamp(avg_edge / max(diag * 0.015, 1e-6), 0.25, 4.0)
	iters := clamp(int(math.ceil(18.0 / edge_ratio)), 12, 32)
	seed_alpha := clamp(0.14 * math.sqrt(edge_ratio), 0.10, 0.24)
	nb_beta := 1.0 - seed_alpha

	// Mark transition vertices and expand 4 rings so diffusion is not frozen at ring 1.
	smooth_active := make([]bool, n, allocator)
	for v in 0 ..< n {
		rv := seed_rows[v]
		if rv.count > 1 {
			smooth_active[v] = true
			continue
		}
		b0 := rv.bones[0]
		for nb_v in rig_neighbors_of(adj, v) {
			rn := seed_rows[nb_v]
			if rn.count > 1 || rn.bones[0] != b0 {
				smooth_active[v] = true
				break
			}
		}
	}
	next_active := make([]bool, n, allocator)
	for _ in 0 ..< 4 {
		copy(next_active, smooth_active)
		for on, v in smooth_active {
			if !on {
				continue
			}
			for nb_v in rig_neighbors_of(adj, v) {
				next_active[nb_v] = true
			}
		}
		copy(smooth_active, next_active)
	}

	Smooth_Job :: struct {
		n:                 int,
		adj:               Rig_Adjacency,
		edge_conductances: []f32,
		seed_rows:         []Sparse_Row,
		cur:               []Sparse_Row,
		next:              []Sparse_Row,
		smooth_active:     []bool,
		seed_alpha:        f32,
		nb_beta:           f32,
	}

	workers := rig_work_workers(n)
	CHUNK :: 2048
	for _ in 0 ..< iters {
		if rig_cancelled() {
			break
		}
		job := Smooth_Job{n, adj, edge_conductances, seed_rows, cur, next, smooth_active, seed_alpha, nb_beta}
		rig_parallel_for((n + CHUNK - 1) / CHUNK, workers, &job, proc(raw: rawptr, _, item: int) {
			j := (^Smooth_Job)(raw)
			first := item * CHUNK
			last := min(first + CHUNK, j.n)
			acc_b: [64]i32
			acc_w: [64]f64
			for v in first ..< last {
				if !j.smooth_active[v] {
					j.next[v] = j.cur[v]
					continue
				}
				offsets := j.adj.offsets
				items := j.adj.items
				if offsets[v] == offsets[v + 1] {
					j.next[v] = j.cur[v]
					continue
				}
				acc_cnt := 0
				add_term :: #force_inline proc(ab: ^[64]i32, aw: ^[64]f64, cnt: ^int, b: i32, w: f64) {
					for i in 0 ..< cnt^ {
						if ab[i] == b {
							aw[i] += w
							return
						}
					}
					if cnt^ < 64 {
						ab[cnt^] = b
						aw[cnt^] = w
						cnt^ += 1
					}
				}
				sv := j.seed_rows[v]
				for k in 0 ..< int(sv.count) {
					add_term(&acc_b, &acc_w, &acc_cnt, sv.bones[k], f64(sv.weights[k] * j.seed_alpha))
				}
				cond_sum: f64
				for e in offsets[v] ..< offsets[v + 1] {
					cond_sum += f64(j.edge_conductances[e])
				}
				if cond_sum > 0 {
					inv_cond := f64(j.nb_beta) / cond_sum
					for e in offsets[v] ..< offsets[v + 1] {
						nb_v := items[e]
						rn := j.cur[nb_v]
						scale := f64(j.edge_conductances[e]) * inv_cond
						for k in 0 ..< int(rn.count) {
							add_term(&acc_b, &acc_w, &acc_cnt, rn.bones[k], f64(rn.weights[k]) * scale)
						}
					}
				} else {
					cv := j.cur[v]
					for k in 0 ..< int(cv.count) {
						add_term(&acc_b, &acc_w, &acc_cnt, cv.bones[k], f64(cv.weights[k] * j.nb_beta))
					}
				}
				j.next[v] = build_sparse_row_from_accum(acc_b[:acc_cnt], acc_w[:acc_cnt])
			}
		})
		cur, next = next, cur
	}
	return cur
}

// Bounds influence variation across short edges in full sparse space (beyond top-4)
// so small triangle edges cannot amplify small weight deltas into huge stretch spikes.
@(private = "file")
bound_sparse_edge_variation :: proc(
	verts: [][3]f32,
	adj: Rig_Adjacency,
	edge_lengths: []f32,
	bones: []Rig_Bone,
	rows: []Sparse_Row,
	diag: f32,
	scratch: runtime.Allocator,
) {
	n := len(rows)
	if n == 0 || len(bones) == 0 {
		return
	}
	depth := make([]int, len(bones), scratch)
	for b, i in bones {
		depth[i] = b.parent >= 0 ? depth[b.parent] + 1 : 0
	}
	edge_lever_arm :: proc(p: [3]f32, rv, ru: Sparse_Row, bones: []Rig_Bone, depth: []int, diag: f32) -> f32 {
		lever := diag * 0.02
		for kv in 0 ..< int(rv.count) {
			bv := int(rv.bones[kv])
			for ku in 0 ..< int(ru.count) {
				bu := int(ru.bones[ku])
				if bv == bu {
					continue
				}
				a, c := bv, bu
				for a >= 0 && c >= 0 && a != c {
					if depth[a] >= depth[c] {
						lever = max(lever, rig_distance(p, bones[a].position))
						a = bones[a].parent
					} else {
						lever = max(lever, rig_distance(p, bones[c].position))
						c = bones[c].parent
					}
				}
			}
		}
		return lever
	}

	next := make([]Sparse_Row, n, scratch)
	dirty := make([]bool, n, scratch)
	next_dirty := make([]bool, n, scratch)
	slice.fill(dirty, true)
	changed_list := make([dynamic]i32, 0, min(n, 4096), scratch)
	ab: [64]i32
	aw: [64]f64
	tiny_lock := diag * 0.0005

	for _ in 0 ..< 24 {
		if rig_cancelled() {
			break
		}
		clear(&changed_list)
		slice.zero(next_dirty)
		for v in 0 ..< n {
			if !dirty[v] {
				continue
			}
			rv := rows[v]
			if rv.count == 0 {
				continue
			}
			// Accumulate neighbor pulls along edges whose variation exceeds physical stretch budget.
			cnt := 0
			for k in 0 ..< int(rv.count) {
				ab[k] = rv.bones[k]
				aw[k] = f64(rv.weights[k])
				cnt += 1
			}
			pull_weight: f64 = 1.0
			any_edge := false
			for e in adj.offsets[v] ..< adj.offsets[v + 1] {
				u := int(adj.items[e])
				el := edge_lengths[e]
				ru := rows[u]
				if ru.count == 0 {
					continue
				}
				// Compute L1 difference across sparse rows.
				l1: f32
				for kv in 0 ..< int(rv.count) {
					bv := rv.bones[kv]
					wu: f32 = 0
					for ku in 0 ..< int(ru.count) {
						if ru.bones[ku] == bv {
							wu = ru.weights[ku]
							break
						}
					}
					l1 += abs(rv.weights[kv] - wu)
				}
				for ku in 0 ..< int(ru.count) {
					bu := ru.bones[ku]
					in_v := false
					for kv in 0 ..< int(rv.count) {
						if rv.bones[kv] == bu {
							in_v = true
							break
						}
					}
					if !in_v {
						l1 += ru.weights[ku]
					}
				}
				if l1 <= 1e-4 {
					continue
				}
				mid_p := (verts[v] + verts[u]) * 0.5
				lever := edge_lever_arm(mid_p, rv, ru, bones, depth, diag)
				// Limit the weight gradient before packing to four bones;
				// the pose solver then checks the actual packed gradients.
				max_l1 := el <= tiny_lock ? f32(0) : clamp(4 * el / lever, 0.002, 2.0)
				if l1 <= max_l1 {
					continue
				}
				alpha := el <= tiny_lock ? f64(1.0) : f64(clamp((l1 - max_l1) / l1, 0.05, 0.85))
				any_edge = true
				pull_weight += alpha
				for ku in 0 ..< int(ru.count) {
					bu := ru.bones[ku]
					at := 0
					for at < cnt && ab[at] != bu {
						at += 1
					}
					if at == cnt {
						if cnt >= 64 {
							continue
						}
						ab[cnt] = bu
						aw[cnt] = 0
						cnt += 1
					}
					aw[at] += alpha * f64(ru.weights[ku])
				}
			}
			if any_edge {
				inv := 1.0 / pull_weight
				for i in 0 ..< cnt {
					aw[i] *= inv
				}
				next[v] = build_sparse_row_from_accum(ab[:cnt], aw[:cnt])
				append(&changed_list, i32(v))
				next_dirty[v] = true
				for e in adj.offsets[v] ..< adj.offsets[v + 1] {
					next_dirty[adj.items[e]] = true
				}
			}
		}
		if len(changed_list) == 0 {
			break
		}
		for v in changed_list {
			rows[v] = next[v]
		}
		dirty, next_dirty = next_dirty, dirty
	}
}

@(private = "file")
couple_sparse_seams :: proc(
	seams: Rig_Surface_Seams,
	canon: []i32,
	mesh_offsets: []int,
	rows: []Sparse_Row,
	allocator: runtime.Allocator,
) {
	// Couple welded canonical clusters first.
	n := len(rows)
	groups := make(map[i32][dynamic]i32, 64, allocator)
	for c, v in canon {
		if int(c) != v {
			list, ok := &groups[c]
			if !ok {
				groups[c] = make([dynamic]i32, 0, 4, allocator)
				list = &groups[c]
				append(list, c)
			}
			append(list, i32(v))
		}
	}
	acc_b: [64]i32
	acc_w: [64]f64
	average_into :: proc(indices: []i32, out_rows: []Sparse_Row, ab: ^[64]i32, aw: ^[64]f64) {
		cnt := 0
		for v in indices {
			r := out_rows[v]
			for k in 0 ..< int(r.count) {
				b := r.bones[k]
				at := 0
				for at < cnt && ab[at] != b {
					at += 1
				}
				if at == cnt {
					if cnt >= 64 {
						continue
					}
					ab[cnt] = b
					aw[cnt] = 0
					cnt += 1
				}
				aw[at] += f64(r.weights[k])
			}
		}
		if cnt > 0 {
			avg := build_sparse_row_from_accum(ab[:cnt], aw[:cnt])
			if avg.count > 0 {
				for v in indices {
					out_rows[v] = avg
				}
			}
		}
	}
	for _, list in groups {
		average_into(list[:], rows, &acc_b, &acc_w)
	}
	// Couple authored split-edge seam groups.
	buf := make([dynamic]i32, 0, 8, allocator)
	for g in seams.groups {
		clear(&buf)
		for sv in g {
			if sv.part < 0 || int(sv.part) + 1 >= len(mesh_offsets) {
				continue
			}
			gv := mesh_offsets[sv.part] + int(sv.index)
			if gv >= mesh_offsets[sv.part] && gv < mesh_offsets[sv.part + 1] && gv < n {
				append(&buf, i32(gv))
			}
		}
		if len(buf) > 1 {
			average_into(buf[:], rows, &acc_b, &acc_w)
		}
	}
}

@(private)
creature_trim_row :: proc(influences: []Rig_Influence, bones: []Rig_Bone, out: []Rig_Influence) -> int {
	if len(out) == 0 {
		return 0
	}
	tmp_b: [64]i32
	tmp_w: [64]f64
	cnt := 0
	for inf in influences {
		b := int(inf.bone)
		if b < 0 || b >= len(bones) || !bones[b].deform || !rig_finite_f(inf.weight) || inf.weight <= 0 {
			continue
		}
		at := 0
		for at < cnt && tmp_b[at] != inf.bone {
			at += 1
		}
		if at == cnt {
			if cnt >= 64 {
				continue
			}
			tmp_b[cnt] = inf.bone
			tmp_w[cnt] = 0
			cnt += 1
		}
		tmp_w[at] += f64(inf.weight)
	}
	if cnt == 0 {
		for bone, b in bones {
			if bone.deform {
				out[0] = {i32(b), 1}
				return 1
			}
		}
		return 0
	}

	Pair :: struct {
		b: i32,
		w: f64,
	}
	pairs: [64]Pair
	for i in 0 ..< cnt {
		pairs[i] = {tmp_b[i], tmp_w[i]}
	}
	slice.sort_by(pairs[:cnt], proc(a, b: Pair) -> bool {
		return a.w != b.w ? a.w > b.w : a.b < b.b
	})

	keep := min(cnt, min(MAX_INFLUENCES, len(out)))
	sum64: f64
	for i in 0 ..< keep {
		sum64 += pairs[i].w
	}
	retained: f64
	n_out := 0
	for i in 0 ..< keep {
		if pairs[i].w / sum64 >= 0.001 {
			retained += pairs[i].w
			n_out += 1
		}
	}
	if n_out == 0 {
		out[0] = {pairs[0].b, 1}
		return 1
	}
	inv := 1.0 / retained
	k := 0
	for i in 0 ..< keep {
		if pairs[i].w / sum64 >= 0.001 {
			out[k] = {pairs[i].b, f32(pairs[i].w * inv)}
			k += 1
		}
	}
	if k == 1 {
		out[0].weight = 1
	}
	return k
}

@(private = "file")
pack_sparse_to_weights :: proc(c: ^Rig_Character, bones: []Rig_Bone, mesh_offsets: []int, rows: []Sparse_Row, allocator: runtime.Allocator) -> Rig_Weights {
	weights := make(Rig_Weights, len(c.meshes), allocator)
	tmp: [SMOOTH_TOP]Rig_Influence
	cleaned: [MAX_INFLUENCES]Rig_Influence
	for m, p in c.meshes {
		nv := len(m.vertices)
		part_rows := nv > 0 ? make([][]Rig_Influence, nv, allocator) : nil
		block := nv > 0 ? make([]Rig_Influence, nv * MAX_INFLUENCES, allocator) : nil
		cursor := 0
		off := mesh_offsets[p]
		for v in 0 ..< nv {
			sr := rows[off + v]
			for k in 0 ..< int(sr.count) {
				tmp[k] = {sr.bones[k], sr.weights[k]}
			}
			n := creature_trim_row(tmp[:sr.count], bones, cleaned[:])
			dst := block[cursor:cursor + n]
			copy(dst, cleaned[:n])
			part_rows[v] = dst
			cursor += n
		}
		weights[p] = part_rows
	}
	return weights
}

@(private = "file")
clone_packed_weights :: proc(c: ^Rig_Character, bones: []Rig_Bone, src: Rig_Weights, allocator: runtime.Allocator) -> Rig_Weights {
	weights := make(Rig_Weights, len(c.meshes), allocator)
	cleaned: [MAX_INFLUENCES]Rig_Influence
	for m, p in c.meshes {
		nv := len(m.vertices)
		part_rows := nv > 0 ? make([][]Rig_Influence, nv, allocator) : nil
		total := 0
		for v in 0 ..< nv {
			row := src[p][v]
			if len(row) >= 1 && len(row) <= MAX_INFLUENCES {
				total += len(row)
			} else {
				total += creature_trim_row(row, bones, cleaned[:])
			}
		}
		block := total > 0 ? make([]Rig_Influence, total, allocator) : nil
		cursor := 0
		for v in 0 ..< nv {
			row := src[p][v]
			if len(row) >= 1 && len(row) <= MAX_INFLUENCES {
				dst := block[cursor:cursor + len(row)]
				copy(dst, row)
				part_rows[v] = dst
				cursor += len(row)
			} else {
				n := creature_trim_row(row, bones, cleaned[:])
				if n > 0 {
					dst := block[cursor:cursor + n]
					copy(dst, cleaned[:n])
					part_rows[v] = dst
					cursor += n
				}
			}
		}
		weights[p] = part_rows
	}
	return weights
}
