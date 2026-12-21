// Medial and geodesic skeleton extraction for snakes/worms and arbitrary
// generic creatures from uniformly voxel-sampled surface point clouds.
package domain

import "core:fmt"
import "core:math"
import "core:slice"

@(private)
creature_medial :: proc(s: Creature_Shape, kind: Creature_Kind, explicit_front: bool) -> []Rig_Bone {
	if len(s.points) == 0 {
		return nil
	}
	lo, hi, valid_count := medial_point_bounds(s.points)
	if valid_count == 0 {
		return nil
	}
	ext := hi - lo
	max_ext := max(ext.x, max(ext.y, ext.z))
	center := (lo + hi) * 0.5
	if max_ext < 1e-5 {
		bones := make([dynamic]Rig_Bone, 0, 1, context.allocator)
		root_name := kind == .Snake ? "head" : "root"
		creature_add(&bones, root_name, -1, center)
		return bones[:]
	}
	if kind == .Snake {
		return medial_snake(s.points, lo, hi, max_ext, explicit_front)
	}
	return medial_generic(s.points, lo, hi, max_ext, s.mid)
}

@(private = "file")
MEDIAL_INF :: f32(1e30)

@(private = "file")
Medial_Heap_Item :: struct {
	cost: f32,
	node: i32,
}

@(private = "file")
medial_heap_push :: proc(heap: ^[dynamic]Medial_Heap_Item, item: Medial_Heap_Item) {
	append(heap, item)
	idx := len(heap) - 1
	for idx > 0 {
		parent := (idx - 1) / 2
		if heap[parent].cost <= heap[idx].cost {
			break
		}
		heap[parent], heap[idx] = heap[idx], heap[parent]
		idx = parent
	}
}

@(private = "file")
medial_heap_pop :: proc(heap: ^[dynamic]Medial_Heap_Item) -> Medial_Heap_Item {
	top := heap[0]
	last := pop(heap)
	if len(heap) > 0 {
		heap[0] = last
		idx := 0
		n := len(heap)
		for {
			left := idx * 2 + 1
			if left >= n {
				break
			}
			best := left
			right := left + 1
			if right < n && heap[right].cost < heap[left].cost {
				best = right
			}
			if heap[idx].cost <= heap[best].cost {
				break
			}
			heap[idx], heap[best] = heap[best], heap[idx]
			idx = best
		}
	}
	return top
}

@(private = "file")
medial_point_bounds :: proc(points: [][3]f32) -> (lo, hi: [3]f32, count: int) {
	lo = {math.INF_F32, math.INF_F32, math.INF_F32}
	hi = {math.NEG_INF_F32, math.NEG_INF_F32, math.NEG_INF_F32}
	for p in points {
		if !rig_finite(p) {
			continue
		}
		lo = rig_vmin(lo, p)
		hi = rig_vmax(hi, p)
		count += 1
	}
	return
}

// Median nearest-neighbor surface spacing on a bounded probe set so sparse or
// dense clouds both choose a connected voxel cell size without bridging gaps.
@(private = "file")
medial_estimate_spacing :: proc(points: [][3]f32, max_ext: f32) -> f32 {
	n := len(points)
	if n < 2 {
		return max_ext / 50.0
	}
	probe_cap := n > 30_000 ? 32 : 80
	step := max(1, n / probe_cap)
	dists := make([dynamic]f32, 0, probe_cap, context.temp_allocator)
	for idx := 0; idx < n && len(dists) < probe_cap; idx += step {
		p := points[idx]
		if !rig_finite(p) {
			continue
		}
		best_sq := math.INF_F32
		for q, j in points {
			if j == idx || !rig_finite(q) {
				continue
			}
			d2 := rig_distance_sq(p, q)
			if d2 > 1e-12 && d2 < best_sq {
				best_sq = d2
			}
		}
		if best_sq < math.INF_F32 {
			append(&dists, math.sqrt(best_sq))
		}
	}
	if len(dists) == 0 {
		return max_ext / 50.0
	}
	slice.sort(dists[:])
	return dists[len(dists) / 2]
}

// Packs signed grid coordinates (shifted by +2048, up to 4095 per axis) into u64.
@(private = "file")
medial_pack_key :: #force_inline proc "contextless" (ix, iy, iz: i32) -> u64 {
	return u64(u32(ix + 2048)) | (u64(u32(iy + 2048)) << 21) | (u64(u32(iz + 2048)) << 42)
}

// ============================================================================
// Snake / Worm Topological Medial Extractor
// ============================================================================

@(private = "file")
Snake_Voxel :: struct {
	coord: [3]i32,
	pos:   [3]f32,
	count: i32,
}

@(private = "file")
Snake_Graph :: struct {
	voxels:  []Snake_Voxel,
	offsets: []i32,
	edges:   []i32,
	weights: []f32,
}

@(private = "file")
medial_snake :: proc(points: [][3]f32, lo, hi: [3]f32, max_ext: f32, explicit_front: bool) -> []Rig_Bone {
	d_nn := medial_estimate_spacing(points, max_ext)
	h := max(max_ext / 92.0, min(d_nn * 1.18, max_ext / 18.0))

	MAX_SNAKE_VOXELS :: 28_000
	voxels := make([dynamic]Snake_Voxel, 0, min(len(points), 8192), context.temp_allocator)
	cell_map := make(map[u64]i32, min(len(points), 8192), context.temp_allocator)

	for attempt in 0 ..< 5 {
		clear(&voxels)
		clear(&cell_map)
		inv_h := 1.0 / h
		for p in points {
			if !rig_finite(p) {
				continue
			}
			ix := i32(math.floor((p.x - lo.x) * inv_h))
			iy := i32(math.floor((p.y - lo.y) * inv_h))
			iz := i32(math.floor((p.z - lo.z) * inv_h))
			key := medial_pack_key(ix, iy, iz)
			if existing, ok := cell_map[key]; ok {
				v := &voxels[existing]
				v.pos += p
				v.count += 1
			} else {
				cell_map[key] = i32(len(voxels))
				append(&voxels, Snake_Voxel{coord = {ix, iy, iz}, pos = p, count = 1})
			}
		}
		if len(voxels) <= MAX_SNAKE_VOXELS || attempt == 4 {
			break
		}
		h *= 1.25
	}
	for &v in voxels {
		v.pos /= f32(v.count)
	}
	if len(voxels) < 2 {
		bones := make([dynamic]Rig_Bone, 0, 1, context.allocator)
		pos := len(voxels) == 1 ? voxels[0].pos : (lo + hi) * 0.5
		creature_add(&bones, "head", -1, pos)
		return bones[:]
	}

	graph := snake_build_graph(voxels[:], &cell_map)
	active := snake_connect_components(voxels[:], &graph, max_ext)
	if len(active) < 2 {
		bones := make([dynamic]Rig_Bone, 0, 1, context.allocator)
		pos := len(active) == 1 ? voxels[active[0]].pos : (lo + hi) * 0.5
		creature_add(&bones, "head", -1, pos)
		return bones[:]
	}

	// 3-sweep geodesic diameter over the connected snake graph.
	nv := len(voxels)
	dist_a := make([]f32, nv, context.temp_allocator)
	dist_b := make([]f32, nv, context.temp_allocator)
	heap := make([dynamic]Medial_Heap_Item, 0, len(active) / 2 + 16, context.temp_allocator)

	snake_dijkstra(graph, active[0], dist_a, &heap)
	tip_a := active[0]
	for idx in active {
		if dist_a[idx] < MEDIAL_INF * 0.5 && dist_a[idx] > dist_a[tip_a] {
			tip_a = idx
		}
	}
	snake_dijkstra(graph, tip_a, dist_a, &heap)
	tip_b := tip_a
	for idx in active {
		if dist_a[idx] < MEDIAL_INF * 0.5 && dist_a[idx] > dist_a[tip_b] {
			tip_b = idx
		}
	}
	snake_dijkstra(graph, tip_b, dist_b, &heap)
	far_from_b := tip_a
	for idx in active {
		if dist_b[idx] < MEDIAL_INF * 0.5 && dist_b[idx] > dist_b[far_from_b] {
			far_from_b = idx
		}
	}
	if dist_b[far_from_b] > dist_b[tip_a] + 2.0 * h {
		tip_a = far_from_b
		snake_dijkstra(graph, tip_a, dist_a, &heap)
	}

	geo_len := dist_a[tip_b]
	if geo_len < 1e-5 || geo_len >= MEDIAL_INF * 0.5 {
		bones := make([dynamic]Rig_Bone, 0, 1, context.allocator)
		creature_add(&bones, "head", -1, (lo + hi) * 0.5)
		return bones[:]
	}

	// Stage 1: initial single-tip parameterization to estimate tube radius and inward end tangents.
	slice_count := clamp(len(active) / 8, 16, 64)
	t_vals := make([]f32, len(active), context.temp_allocator)
	bins := make([][dynamic]i32, slice_count, context.temp_allocator)
	for b in 0 ..< slice_count {
		bins[b] = make([dynamic]i32, 0, len(active) / slice_count + 4, context.temp_allocator)
	}
	raw_centers := make([dynamic][3]f32, 0, slice_count, context.temp_allocator)
	raw_radii := make([dynamic]f32, 0, slice_count, context.temp_allocator)
	raw_bins := make([dynamic]int, 0, slice_count, context.temp_allocator)

	snake_bin_slices(voxels[:], active, dist_a, dist_b, slice_count, t_vals, bins, &raw_centers, &raw_radii, &raw_bins)
	if len(raw_centers) < 2 {
		bones := make([dynamic]Rig_Bone, 0, 1, context.allocator)
		creature_add(&bones, "head", -1, voxels[tip_a].pos)
		return bones[:]
	}

	// Stage 2: expand blunt/open-rim end tips to their local perpendicular ring so open
	// tubes produce unbiased axial level sets without blunting pointed snake tips.
	r_med := snake_middle_radius(raw_radii[:])
	for pass in 0 ..< 2 {
		s_lo_mult: f32 = pass == 0 ? 2.5 : 1.5
		s_hi_mult: f32 = pass == 0 ? 5.5 : 3.5
		f_lo: f32 = pass == 0 ? 0.20 : 0.15
		f_hi: f32 = pass == 0 ? 0.40 : 0.35
		slab_h_mult: f32 = pass == 0 ? 2.8 : 1.6
		slab_r_mult: f32 = pass == 0 ? 0.45 : 0.18

		tau_a, has_tau_a := snake_end_inward_tangent(raw_centers[:], r_med, s_lo_mult, s_hi_mult, f_lo, f_hi, true)
		tau_b, has_tau_b := snake_end_inward_tangent(raw_centers[:], r_med, s_lo_mult, s_hi_mult, f_lo, f_hi, false)
		if !has_tau_a || !has_tau_b {
			break
		}
		seeds_a := snake_collect_end_ring(voxels[:], graph, tip_a, dist_a, tau_a, h, r_med, slab_h_mult, slab_r_mult)
		seeds_b := snake_collect_end_ring(voxels[:], graph, tip_b, dist_b, tau_b, h, r_med, slab_h_mult, slab_r_mult)
		if len(seeds_a) <= 1 && len(seeds_b) <= 1 {
			break
		}
		snake_dijkstra_multi(graph, seeds_a, dist_a, &heap)
		snake_dijkstra_multi(graph, seeds_b, dist_b, &heap)
		snake_bin_slices(voxels[:], active, dist_a, dist_b, slice_count, t_vals, bins, &raw_centers, &raw_radii, &raw_bins)
		if len(raw_centers) < 2 {
			bones := make([dynamic]Rig_Bone, 0, 1, context.allocator)
			creature_add(&bones, "head", -1, voxels[tip_a].pos)
			return bones[:]
		}
		r_med = snake_middle_radius(raw_radii[:])
	}

	// Refine slice centers in thin perpendicular slabs restricted to local topological bins.
	k_cnt := len(raw_centers)
	refined := slice.clone(raw_centers[:], context.temp_allocator)
	max_slab_r := max(3.0 * h, 2.0 * r_med)
	for _ in 0 ..< 2 {
		for i in 0 ..< k_cnt {
			tangent_raw: [3]f32
			if i == 0 {
				tangent_raw = raw_centers[min(2, k_cnt - 1)] - raw_centers[0]
			} else if i == k_cnt - 1 {
				tangent_raw = raw_centers[k_cnt - 1] - raw_centers[max(0, k_cnt - 3)]
			} else {
				tangent_raw = raw_centers[i + 1] - raw_centers[i - 1]
			}
			if rig_length_sq(tangent_raw) < 1e-10 {
				continue
			}
			tau := rig_normalize(tangent_raw)
			step_len: f32
			if i == 0 {
				step_len = rig_distance(raw_centers[1], raw_centers[0])
			} else if i == k_cnt - 1 {
				step_len = rig_distance(raw_centers[k_cnt - 1], raw_centers[k_cnt - 2])
			} else {
				step_len = 0.5 * (rig_distance(raw_centers[i], raw_centers[i - 1]) + rig_distance(raw_centers[i + 1], raw_centers[i]))
			}
			slab_half := max(1.6 * h, 0.4 * step_len)
			center_b := raw_bins[i]
			b_lo := max(0, center_b - 2)
			b_hi := min(slice_count - 1, center_b + 2)

			p_sum: [3]f32
			p_cnt := 0
			p_min := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
			p_max := [3]f32{math.NEG_INF_F32, math.NEG_INF_F32, math.NEG_INF_F32}
			for b in b_lo ..= b_hi {
				for idx in bins[b] {
					vp := voxels[idx].pos
					if abs(rig_dot(vp - raw_centers[i], tau)) <= slab_half && rig_distance(vp, raw_centers[i]) <= max_slab_r {
						p_sum += vp
						p_cnt += 1
						p_min = rig_vmin(p_min, vp)
						p_max = rig_vmax(p_max, vp)
					}
				}
			}
			if p_cnt >= 3 {
				mean_p := p_sum / f32(p_cnt)
				mid_p := (p_min + p_max) * 0.5
				target := 0.5 * mean_p + 0.5 * mid_p
				delta := target - raw_centers[i]
				perp := delta - tau * rig_dot(delta, tau)
				refined[i] = raw_centers[i] + perp * 0.75
			}
		}
		copy(raw_centers[:], refined)
	}

	// Light 1D curve smoothing along interior slices suppresses discrete voxel zigzags without flattening bends.
	if k_cnt >= 5 {
		for _ in 0 ..< 2 {
			copy(refined, raw_centers[:])
			for i in 1 ..< k_cnt - 1 {
				refined[i] = raw_centers[i] * 0.6 + (raw_centers[i - 1] + raw_centers[i + 1]) * 0.2
			}
			copy(raw_centers[:], refined)
		}
	}

	// Recompute cross-section radius perpendicular to local tangent for head/tail sizing.
	for i in 0 ..< k_cnt {
		tau: [3]f32
		if i == 0 {
			tau = raw_centers[1] - raw_centers[0]
		} else if i == k_cnt - 1 {
			tau = raw_centers[k_cnt - 1] - raw_centers[k_cnt - 2]
		} else {
			tau = raw_centers[i + 1] - raw_centers[i - 1]
		}
		has_tau := rig_length_sq(tau) > 1e-10
		if has_tau {
			tau = rig_normalize(tau)
		}
		b := raw_bins[i]
		if len(bins[b]) > 0 {
			r_sum: f32
			for idx in bins[b] {
				d := voxels[idx].pos - raw_centers[i]
				if has_tau {
					d -= tau * rig_dot(d, tau)
				}
				r_sum += rig_length(d)
			}
			raw_radii[i] = r_sum / f32(len(bins[b]))
		}
	}

	// Compute cumulative arc length and decide which end is the large head.
	cum := make([]f32, k_cnt, context.temp_allocator)
	for i in 1 ..< k_cnt {
		cum[i] = cum[i - 1] + rig_distance(raw_centers[i - 1], raw_centers[i])
	}
	arc_len := cum[k_cnt - 1]
	if arc_len < 1e-5 {
		bones := make([dynamic]Rig_Bone, 0, 1, context.allocator)
		creature_add(&bones, "head", -1, raw_centers[0])
		return bones[:]
	}

	mean_a, max_a := snake_end_thickness(cum, raw_radii[:], arc_len, 0.02, 0.28)
	mean_b, max_b := snake_end_thickness(cum, raw_radii[:], arc_len, 0.72, 0.98)
	score_a := 0.6 * mean_a + 0.4 * max_a
	score_b := 0.6 * mean_b + 0.4 * max_b

	head_is_b := false
	// Import has already turned the user's chosen front toward +Z.
	// This lets them override the thick-end guess on tapering tails.
	if explicit_front && abs(raw_centers[k_cnt - 1].z - raw_centers[0].z) > h {
		head_is_b = raw_centers[k_cnt - 1].z > raw_centers[0].z
	} else if abs(score_a - score_b) > 0.03 * max(score_a, score_b) {
		head_is_b = score_b > score_a
	} else if abs(raw_centers[0].y - raw_centers[k_cnt - 1].y) > 0.05 * max_ext {
		head_is_b = raw_centers[k_cnt - 1].y > raw_centers[0].y
	} else {
		head_is_b = raw_centers[k_cnt - 1].z > raw_centers[0].z
	}
	if head_is_b {
		slice.reverse(raw_centers[:])
		slice.reverse(raw_radii[:])
		cum[0] = 0
		for i in 1 ..< k_cnt {
			cum[i] = cum[i - 1] + rig_distance(raw_centers[i - 1], raw_centers[i])
		}
		arc_len = cum[k_cnt - 1]
	}

	// Curvature-aware and radius-aware joint count along the curved snake.
	total_turn: f32
	for i in 1 ..< k_cnt - 1 {
		d0 := raw_centers[i] - raw_centers[i - 1]
		d1 := raw_centers[i + 1] - raw_centers[i]
		if rig_length_sq(d0) > 1e-10 && rig_length_sq(d1) > 1e-10 {
			total_turn += rig_angle_between(d0, d1)
		}
	}
	r_avg := rig_median(raw_radii[:])
	step_target := max(1.25 * r_avg, arc_len / 24.0)
	by_len := int(math.ceil(arc_len / max(step_target, 1e-4)))
	by_turn := int(math.ceil(total_turn / (math.PI / 4.0))) + 4
	min_joint_dist := max(2.0 * h, 0.02 * max_ext)
	max_non_coincident := max(2, int(arc_len / min_joint_dist) + 1)
	bone_count := clamp(max(max(8, by_len), by_turn), 2, min(26, max_non_coincident))

	bones := make([dynamic]Rig_Bone, 0, bone_count, context.allocator)
	sampled := make([dynamic][3]f32, 0, bone_count, context.temp_allocator)
	for j in 0 ..< bone_count {
		target_s := arc_len * (f32(j) / f32(bone_count - 1))
		p := snake_sample_polyline(raw_centers[:], cum, target_s)
		if len(sampled) > 0 && rig_distance(sampled[len(sampled) - 1], p) < min_joint_dist * 0.85 {
			if j == bone_count - 1 && len(sampled) > 1 {
				sampled[len(sampled) - 1] = p
			}
			continue
		}
		append(&sampled, p)
	}

	n_out := len(sampled)
	tail_count := n_out >= 4 ? max(1, n_out / 4) : (n_out >= 2 ? 1 : 0)
	tail_start := n_out - tail_count
	prev_idx := -1
	for p, i in sampled {
		name: string
		if i == 0 {
			name = "head"
		} else if i >= tail_start {
			name = n_out == 2 ? "tail" : fmt.tprintf("tail_%d", i - tail_start)
		} else {
			name = fmt.tprintf("spine_%d", i - 1)
		}
		prev_idx = creature_add(&bones, name, prev_idx, p)
	}
	return bones[:]
}

@(private = "file")
snake_bin_slices :: proc(
	voxels: []Snake_Voxel,
	active: []i32,
	dist_a, dist_b: []f32,
	slice_count: int,
	t_vals: []f32,
	bins: [][dynamic]i32,
	raw_centers: ^[dynamic][3]f32,
	raw_radii: ^[dynamic]f32,
	raw_bins: ^[dynamic]int,
) {
	for &b in bins {
		clear(&b)
	}
	clear(raw_centers)
	clear(raw_radii)
	clear(raw_bins)

	for idx, k in active {
		da := dist_a[idx]
		db := dist_b[idx]
		if da >= MEDIAL_INF * 0.5 || db >= MEDIAL_INF * 0.5 {
			t_vals[k] = 0.5
		} else {
			t_vals[k] = da / max(da + db, 1e-6)
		}
		b := clamp(int(t_vals[k] * f32(slice_count)), 0, slice_count - 1)
		append(&bins[b], idx)
	}

	for b in 0 ..< slice_count {
		sum: [3]f32
		cnt := 0
		for idx in bins[b] {
			sum += voxels[idx].pos
			cnt += 1
		}
		if cnt == 0 {
			for nb in ([2]int{b - 1, b + 1}) {
				if nb >= 0 && nb < slice_count {
					for idx in bins[nb] {
						sum += voxels[idx].pos
						cnt += 1
					}
				}
			}
		}
		if cnt == 0 {
			continue
		}
		c := sum / f32(cnt)
		r_sq: f32
		if len(bins[b]) > 0 {
			for idx in bins[b] {
				r_sq += rig_distance_sq(voxels[idx].pos, c)
			}
			r_sq /= f32(len(bins[b]))
		}
		append(raw_centers, c)
		append(raw_radii, math.sqrt(r_sq))
		append(raw_bins, b)
	}
}

@(private = "file")
snake_middle_radius :: proc(radii: []f32) -> f32 {
	if len(radii) == 0 {
		return 1.0
	}
	lo := len(radii) / 4
	hi := max(lo + 1, (len(radii) * 3) / 4)
	r := rig_median(radii[lo:hi])
	return r > 1e-5 ? r : rig_median(radii)
}

@(private = "file")
snake_end_inward_tangent :: proc(
	centers: [][3]f32,
	r_med, s_lo_mult, s_hi_mult, f_lo, f_hi: f32,
	from_start: bool,
) -> (tau: [3]f32, ok: bool) {
	n := len(centers)
	if n < 2 {
		return {}, false
	}
	cum := make([]f32, n, context.temp_allocator)
	for i in 1 ..< n {
		cum[i] = cum[i - 1] + rig_distance(centers[i - 1], centers[i])
	}
	arc := cum[n - 1]
	if arc < 1e-5 {
		return {}, false
	}
	s0 := min(s_lo_mult * r_med, f_lo * arc)
	s1 := min(s_hi_mult * r_med, f_hi * arc)
	if from_start {
		i0 := 0
		for i0 + 1 < n && cum[i0] < s0 {
			i0 += 1
		}
		i1 := min(i0 + 1, n - 1)
		for i1 + 1 < n && cum[i1] < s1 {
			i1 += 1
		}
		if i1 <= i0 {
			i0, i1 = 0, min(2, n - 1)
		}
		d := centers[i1] - centers[i0]
		if rig_length_sq(d) > 1e-10 {
			return rig_normalize(d), true
		}
	} else {
		j0 := n - 1
		for j0 > 0 && (arc - cum[j0]) < s0 {
			j0 -= 1
		}
		j1 := max(j0 - 1, 0)
		for j1 > 0 && (arc - cum[j1]) < s1 {
			j1 -= 1
		}
		if j1 >= j0 {
			j0, j1 = n - 1, max(0, n - 3)
		}
		d := centers[j1] - centers[j0]
		if rig_length_sq(d) > 1e-10 {
			return rig_normalize(d), true
		}
	}
	return {}, false
}

@(private = "file")
snake_collect_end_ring :: proc(
	voxels: []Snake_Voxel,
	graph: Snake_Graph,
	tip: i32,
	tip_dist: []f32,
	tau_inward: [3]f32,
	h, r_med, slab_h_mult, slab_r_mult: f32,
) -> []i32 {
	p0 := voxels[tip].pos
	slab_half := max(slab_h_mult * h, slab_r_mult * r_med)
	max_geo := max(5.0 * h, 5.2 * r_med)
	max_euclid_sq := max(4.0 * h, 2.8 * r_med)
	max_euclid_sq *= max_euclid_sq

	seeds := make([dynamic]i32, 0, 32, context.temp_allocator)
	visited := make(map[i32]bool, 64, context.temp_allocator)
	queue := make([dynamic]i32, 0, 64, context.temp_allocator)

	visited[tip] = true
	append(&queue, tip)
	append(&seeds, tip)
	for head := 0; head < len(queue); head += 1 {
		u := queue[head]
		for e in graph.offsets[u] ..< graph.offsets[u + 1] {
			nb := graph.edges[e]
			if nb in visited {
				continue
			}
			if tip_dist[nb] > max_geo {
				continue
			}
			d := voxels[nb].pos - p0
			if rig_length_sq(d) > max_euclid_sq {
				continue
			}
			if abs(rig_dot(d, tau_inward)) > slab_half {
				continue
			}
			visited[nb] = true
			append(&queue, nb)
			append(&seeds, nb)
		}
	}

	if len(seeds) < 4 {
		single := make([]i32, 1, context.temp_allocator)
		single[0] = tip
		return single
	}
	centroid: [3]f32
	for s in seeds {
		centroid += voxels[s].pos
	}
	centroid /= f32(len(seeds))
	off := p0 - centroid
	off -= tau_inward * rig_dot(off, tau_inward)
	tip_offset := rig_length(off)
	r_sq: f32
	for s in seeds {
		d := voxels[s].pos - centroid
		d -= tau_inward * rig_dot(d, tau_inward)
		r_sq += rig_length_sq(d)
	}
	ring_r := math.sqrt(r_sq / f32(len(seeds)))
	is_open_or_blunt := tip_offset >= 0.40 * r_med || (ring_r >= 0.65 * r_med && tip_offset >= 0.20 * r_med)
	if !is_open_or_blunt {
		single := make([]i32, 1, context.temp_allocator)
		single[0] = tip
		return single
	}
	return seeds[:]
}

@(private = "file")
snake_end_thickness :: proc(cum, radii: []f32, arc_len, s_lo, s_hi: f32) -> (mean_r, max_r: f32) {
	sum: f32
	cnt := 0
	for r, i in radii {
		s := cum[i] / arc_len
		if s >= s_lo && s <= s_hi {
			sum += r
			max_r = max(max_r, r)
			cnt += 1
		}
	}
	if cnt > 0 {
		mean_r = sum / f32(cnt)
	}
	return
}

@(private = "file")
snake_sample_polyline :: proc(pts: [][3]f32, cum: []f32, s: f32) -> [3]f32 {
	if s <= 0 || len(pts) == 1 {
		return pts[0]
	}
	n := len(pts)
	if s >= cum[n - 1] {
		return pts[n - 1]
	}
	for i in 1 ..< n {
		if cum[i] >= s {
			seg := cum[i] - cum[i - 1]
			if seg < 1e-8 {
				return pts[i]
			}
			t := (s - cum[i - 1]) / seg
			return rig_lerp(pts[i - 1], pts[i], t)
		}
	}
	return pts[n - 1]
}

@(private = "file")
snake_build_graph :: proc(voxels: []Snake_Voxel, cell_map: ^map[u64]i32) -> Snake_Graph {
	n := len(voxels)
	counts := make([]i32, n + 1, context.temp_allocator)
	for v, i in voxels {
		deg: i32
		for dx in i32(-1) ..= 1 {
			for dy in i32(-1) ..= 1 {
				for dz in i32(-1) ..= 1 {
					if dx == 0 && dy == 0 && dz == 0 {
						continue
					}
					key := medial_pack_key(v.coord.x + dx, v.coord.y + dy, v.coord.z + dz)
					if _, ok := cell_map[key]; ok {
						deg += 1
					}
				}
			}
		}
		counts[i + 1] = deg
	}
	for i in 0 ..< n {
		counts[i + 1] += counts[i]
	}
	total_edges := int(counts[n])
	edges := make([]i32, total_edges, context.temp_allocator)
	weights := make([]f32, total_edges, context.temp_allocator)
	cursor := slice.clone(counts[:n], context.temp_allocator)
	for v, i in voxels {
		for dx in i32(-1) ..= 1 {
			for dy in i32(-1) ..= 1 {
				for dz in i32(-1) ..= 1 {
					if dx == 0 && dy == 0 && dz == 0 {
						continue
					}
					key := medial_pack_key(v.coord.x + dx, v.coord.y + dy, v.coord.z + dz)
					if nb, ok := cell_map[key]; ok {
						slot := cursor[i]
						cursor[i] += 1
						edges[slot] = nb
						weights[slot] = rig_distance(v.pos, voxels[nb].pos)
					}
				}
			}
		}
	}
	return {voxels = voxels, offsets = counts, edges = edges, weights = weights}
}

@(private = "file")
snake_connect_components :: proc(voxels: []Snake_Voxel, graph: ^Snake_Graph, max_ext: f32) -> []i32 {
	n := len(voxels)
	labels := make([]i32, n, context.temp_allocator)
	slice.fill(labels, -1)
	queue := make([]i32, n, context.temp_allocator)
	comp_starts := make([dynamic]i32, 0, 16, context.temp_allocator)
	comp_sizes := make([dynamic]i32, 0, 16, context.temp_allocator)
	comp_lists := make([dynamic]i32, 0, n, context.temp_allocator)

	comp_id: i32
	best_comp: i32
	best_size: i32
	for i in 0 ..< n {
		if labels[i] >= 0 {
			continue
		}
		start := i32(len(comp_lists))
		head, tail := 0, 0
		queue[tail] = i32(i)
		tail += 1
		labels[i] = comp_id
		for head < tail {
			u := queue[head]
			head += 1
			append(&comp_lists, u)
			for e in graph.offsets[u] ..< graph.offsets[u + 1] {
				nb := graph.edges[e]
				if labels[nb] < 0 {
					labels[nb] = comp_id
					queue[tail] = nb
					tail += 1
				}
			}
		}
		sz := i32(len(comp_lists)) - start
		append(&comp_starts, start)
		append(&comp_sizes, sz)
		if sz > best_size {
			best_size = sz
			best_comp = comp_id
		}
		comp_id += 1
	}

	if comp_id == 1 {
		return comp_lists[:]
	}

	// Single dominant body (>= 80% of voxels): ignore small detached eyes/teeth/debris.
	if int(best_size) * 100 >= n * 80 {
		s := comp_starts[best_comp]
		return comp_lists[s : s + comp_sizes[best_comp]]
	}

	// Segmented body: keep major components and MST-bridge close gaps.
	Comp_Ref :: struct {
		id:    i32,
		start: i32,
		size:  i32,
	}
	sig := make([dynamic]Comp_Ref, 0, int(comp_id), context.temp_allocator)
	min_sig := max(i32(4), best_size / 25)
	for id in 0 ..< comp_id {
		if comp_sizes[id] >= min_sig {
			append(&sig, Comp_Ref{id = id, start = comp_starts[id], size = comp_sizes[id]})
		}
	}
	slice.sort_by(sig[:], proc(a, b: Comp_Ref) -> bool {
		return a.size > b.size
	})
	MAX_BRIDGE_COMPS :: 24
	if len(sig) > MAX_BRIDGE_COMPS {
		resize(&sig, MAX_BRIDGE_COMPS)
	}

	m := len(sig)
	if m <= 1 {
		s := comp_starts[best_comp]
		return comp_lists[s : s + comp_sizes[best_comp]]
	}

	MAX_SAMPLES :: 96
	samples := make([][dynamic]i32, m, context.temp_allocator)
	for c, ci in sig {
		samples[ci] = make([dynamic]i32, 0, min(int(c.size), MAX_SAMPLES), context.temp_allocator)
		stride := max(1, int(c.size) / MAX_SAMPLES)
		for k := 0; k < int(c.size) && len(samples[ci]) < MAX_SAMPLES; k += stride {
			append(&samples[ci], comp_lists[int(c.start) + k])
		}
	}

	// Prim's MST over significant components; discard bridges > 0.30 * max_ext.
	Bridge :: struct {
		a, b: i32,
		dist: f32,
	}
	in_mst := make([]bool, m, context.temp_allocator)
	in_mst[0] = true
	bridges := make([dynamic]Bridge, 0, m, context.temp_allocator)
	kept_comps := make([dynamic]int, 0, m, context.temp_allocator)
	append(&kept_comps, 0)
	max_gap := 0.30 * max_ext

	for _ in 1 ..< m {
		best_ci := -1
		best_d := math.INF_F32
		best_u, best_v: i32
		for ci in 0 ..< m {
			if in_mst[ci] {
				continue
			}
			for cj in kept_comps {
				for u in samples[cj] {
					for v in samples[ci] {
						d := rig_distance_sq(voxels[u].pos, voxels[v].pos)
						if d < best_d {
							best_d = d
							best_ci = ci
							best_u = u
							best_v = v
						}
					}
				}
			}
		}
		if best_ci < 0 {
			break
		}
		gap := math.sqrt(best_d)
		if gap > max_gap {
			break
		}
		in_mst[best_ci] = true
		append(&kept_comps, best_ci)
		append(&bridges, Bridge{a = best_u, b = best_v, dist = gap})
	}

	if len(bridges) > 0 {
		extra := make([]i32, n, context.temp_allocator)
		for b in bridges {
			extra[b.a] += 1
			extra[b.b] += 1
		}
		new_offsets := make([]i32, n + 1, context.temp_allocator)
		for i in 0 ..< n {
			deg := (graph.offsets[i + 1] - graph.offsets[i]) + extra[i]
			new_offsets[i + 1] = new_offsets[i] + deg
		}
		tot := int(new_offsets[n])
		new_edges := make([]i32, tot, context.temp_allocator)
		new_weights := make([]f32, tot, context.temp_allocator)
		cursor := slice.clone(new_offsets[:n], context.temp_allocator)
		for i in 0 ..< n {
			for e in graph.offsets[i] ..< graph.offsets[i + 1] {
				slot := cursor[i]
				cursor[i] += 1
				new_edges[slot] = graph.edges[e]
				new_weights[slot] = graph.weights[e]
			}
		}
		for b in bridges {
			sa := cursor[b.a]
			cursor[b.a] += 1
			new_edges[sa] = b.b
			new_weights[sa] = b.dist

			sb := cursor[b.b]
			cursor[b.b] += 1
			new_edges[sb] = b.a
			new_weights[sb] = b.dist
		}
		graph.offsets = new_offsets
		graph.edges = new_edges
		graph.weights = new_weights
	}

	active := make([dynamic]i32, 0, n, context.temp_allocator)
	for ci in kept_comps {
		c := sig[ci]
		for k in 0 ..< c.size {
			append(&active, comp_lists[c.start + k])
		}
	}
	return active[:]
}

@(private = "file")
snake_dijkstra :: proc(graph: Snake_Graph, start: i32, dist: []f32, heap: ^[dynamic]Medial_Heap_Item) {
	snake_dijkstra_multi(graph, {start}, dist, heap)
}

@(private = "file")
snake_dijkstra_multi :: proc(graph: Snake_Graph, starts: []i32, dist: []f32, heap: ^[dynamic]Medial_Heap_Item) {
	slice.fill(dist, MEDIAL_INF)
	clear(heap)
	for s in starts {
		if dist[s] > 0 {
			dist[s] = 0
			medial_heap_push(heap, {cost = 0, node = s})
		}
	}
	for len(heap) > 0 {
		cur := medial_heap_pop(heap)
		u := cur.node
		if cur.cost > dist[u] {
			continue
		}
		for e in graph.offsets[u] ..< graph.offsets[u + 1] {
			nb := graph.edges[e]
			nd := cur.cost + graph.weights[e]
			if nd < dist[nb] {
				dist[nb] = nd
				medial_heap_push(heap, {cost = nd, node = nb})
			}
		}
	}
}

// ============================================================================
// Arbitrary .Generic Creature Medial / Geodesic Branching Extractor
// ============================================================================

@(private = "file")
Generic_Grid :: struct {
	origin:       [3]f32,
	h:            f32,
	nx, ny, nz:   int,
	state:        []u8, // 0 empty, 1 surface, 2 interior, 3 exterior
	clearance:    []f32,
	surf_idx:     []i32,
	surf_pos:     [][3]f32,
	has_interior: bool,
}

@(private = "file")
Generic_Branch :: struct {
	parent_branch: int,
	attach_cell:   i32,
	attach_pos:    [3]f32,
	pts:           [][3]f32,
	mean_radius:   f32,
}

@(private = "file")
Tree_Node :: struct {
	pos:      [3]f32,
	parent:   int,
	branch:   int,
	children: [dynamic]int,
}

@(private = "file")
medial_generic :: proc(points: [][3]f32, lo, hi: [3]f32, max_ext, mid_x: f32) -> []Rig_Bone {
	grid, ok := generic_build_grid(points, lo, hi, max_ext)
	if !ok {
		bones := make([dynamic]Rig_Bone, 0, 1, context.allocator)
		creature_add(&bones, "root", -1, (lo + hi) * 0.5)
		return bones[:]
	}

	solid_cells := generic_solid_component(&grid)
	if len(solid_cells) < 2 {
		bones := make([dynamic]Rig_Bone, 0, 1, context.allocator)
		pos := len(solid_cells) == 1 ? generic_cell_pos(grid, solid_cells[0]) : (lo + hi) * 0.5
		creature_add(&bones, "root", -1, pos)
		return bones[:]
	}

	n_cells := grid.nx * grid.ny * grid.nz
	cost := make([]f32, n_cells, context.temp_allocator)
	geo := make([]f32, n_cells, context.temp_allocator)
	parent := make([]i32, n_cells, context.temp_allocator)
	attach := make([]i32, n_cells, context.temp_allocator)
	in_skel := make([]bool, n_cells, context.temp_allocator)
	suppressed := make([]bool, n_cells, context.temp_allocator)
	skel_branch := make([]i32, n_cells, context.temp_allocator)
	slice.fill(cost, MEDIAL_INF)
	slice.fill(geo, MEDIAL_INF)
	slice.fill(parent, -1)
	slice.fill(attach, -1)
	slice.fill(skel_branch, -1)

	heap := make([dynamic]Medial_Heap_Item, 0, len(solid_cells) / 4 + 32, context.temp_allocator)
	v_root := generic_pick_root(grid, solid_cells, mid_x, cost, &heap)

	in_skel[v_root] = true
	skel_branch[v_root] = 0
	cost[v_root] = 0
	geo[v_root] = 0
	parent[v_root] = -1
	attach[v_root] = v_root
	medial_heap_push(&heap, {cost = 0, node = v_root})

	branches := make([dynamic]Generic_Branch, 0, 28, context.temp_allocator)
	append(&branches, Generic_Branch{
		parent_branch = -1,
		attach_cell   = v_root,
		attach_pos    = generic_cell_pos(grid, v_root),
	})

	max_r_root := grid.clearance[v_root]
	generic_dijkstra_step(grid, cost, geo, parent, attach, &heap)
	max_geo_init: f32
	for c in solid_cells {
		if geo[c] < MEDIAL_INF * 0.5 {
			max_geo_init = max(max_geo_init, geo[c])
		}
	}
	is_elongated := grid.has_interior ? (max_geo_init >= 1.65 * max(max_r_root, 1.0)) : true

	MAX_BRANCHES :: 28
	MAX_ATTEMPTS :: 42
	min_prot_abs := max(3.8, 0.055 * (max_ext / grid.h))
	rejections := 0
	path_buf := make([dynamic]i32, 0, 256, context.temp_allocator)

	for attempt := 0; attempt < MAX_ATTEMPTS && len(branches) < MAX_BRANCHES; attempt += 1 {
		generic_dijkstra_step(grid, cost, geo, parent, attach, &heap)

		best_cell: i32 = -1
		best_excess: f32 = 0
		for c in solid_cells {
			if in_skel[c] || suppressed[c] || geo[c] >= MEDIAL_INF * 0.5 {
				continue
			}
			att := attach[c]
			if att < 0 {
				continue
			}
			r_att := grid.has_interior ? grid.clearance[att] : 0.0
			excess := geo[c] - 0.90 * r_att
			if excess > best_excess {
				best_excess = excess
				best_cell = c
			}
		}
		if best_cell < 0 || best_excess < min_prot_abs * 0.75 {
			break
		}

		clear(&path_buf)
		cur := best_cell
		guard := 0
		for cur >= 0 && !in_skel[cur] && guard < len(solid_cells) {
			append(&path_buf, cur)
			cur = parent[cur]
			guard += 1
		}
		if cur < 0 || !in_skel[cur] || len(path_buf) == 0 {
			suppressed[best_cell] = true
			rejections += 1
			if rejections >= 4 {
				break
			}
			continue
		}
		v_att := cur
		append(&path_buf, v_att)
		slice.reverse(path_buf[:])

		path_len := geo[best_cell]
		r_att := grid.has_interior ? grid.clearance[v_att] : generic_surface_local_radius(grid, path_buf[0], path_buf[:])
		protrusion := grid.has_interior ? (path_len - 0.90 * r_att) : path_len

		r_limb := generic_branch_radius(grid, path_buf[:], geo, r_att)
		accepted := false
		if len(branches) <= 2 && is_elongated && v_att == v_root {
			accepted = protrusion >= max(3.5, 0.52 * r_att)
		} else {
			if protrusion >= min_prot_abs {
				if grid.has_interior && r_att > 3.0 && r_limb <= 0.35 * r_att {
					accepted = protrusion >= 2.0 * r_limb
				} else if grid.has_interior && r_att > 3.0 && protrusion < 0.85 * r_att && r_limb > 0.38 * r_att {
					accepted = false
				} else {
					accepted = protrusion >= max(2.1 * r_limb, 0.45 * r_att)
				}
			}
		}

		if !accepted {
			suppress_start := max(1, len(path_buf) / 2)
			for idx in suppress_start ..< len(path_buf) {
				suppressed[path_buf[idx]] = true
			}
			generic_suppress_radius(grid, best_cell, max(3.0, r_limb), suppressed)
			rejections += 1
			if rejections >= 4 {
				break
			}
			continue
		}
		rejections = 0

		branch_id := len(branches)
		pts := generic_extract_medial_positions(grid, path_buf[:])
		append(&branches, Generic_Branch{
			parent_branch = int(skel_branch[v_att]),
			attach_cell   = v_att,
			attach_pos    = pts[0],
			pts           = pts,
			mean_radius   = r_limb * grid.h,
		})

		for c in path_buf {
			if !in_skel[c] {
				in_skel[c] = true
				skel_branch[c] = i32(branch_id)
				cost[c] = 0
				geo[c] = 0
				parent[c] = -1
				attach[c] = c
				medial_heap_push(&heap, {cost = 0, node = c})
			}
		}
	}

	return generic_emit_bones(branches[:], grid.h, max_ext)
}

@(private = "file")
generic_build_grid :: proc(points: [][3]f32, lo, hi: [3]f32, max_ext: f32) -> (grid: Generic_Grid, ok: bool) {
	d_nn := medial_estimate_spacing(points, max_ext)
	h := max(max_ext / 72.0, min(d_nn * 1.15, max_ext / 18.0))
	ext := hi - lo

	MAX_CELLS :: 360_000
	nx := int(math.ceil(ext.x / h)) + 3
	ny := int(math.ceil(ext.y / h)) + 3
	nz := int(math.ceil(ext.z / h)) + 3
	total := i64(nx) * i64(ny) * i64(nz)
	if total > MAX_CELLS {
		scale := math.pow(f32(total) / f32(MAX_CELLS), 1.0 / 3.0) * 1.03
		h *= scale
		nx = int(math.ceil(ext.x / h)) + 3
		ny = int(math.ceil(ext.y / h)) + 3
		nz = int(math.ceil(ext.z / h)) + 3
	}
	n_cells := nx * ny * nz
	if n_cells <= 0 || n_cells > MAX_CELLS + 32_000 {
		return {}, false
	}

	origin := lo - [3]f32{h, h, h}
	state := make([]u8, n_cells, context.temp_allocator)
	surf_idx := make([]i32, n_cells, context.temp_allocator)
	slice.fill(surf_idx, -1)

	surf_pos := make([dynamic][3]f32, 0, min(len(points), 16_384), context.temp_allocator)
	surf_counts := make([dynamic]i32, 0, min(len(points), 16_384), context.temp_allocator)
	surf_cells := make([dynamic]i32, 0, min(len(points), 16_384), context.temp_allocator)

	inv_h := 1.0 / h
	for p in points {
		if !rig_finite(p) {
			continue
		}
		ix := clamp(int(math.floor((p.x - origin.x) * inv_h)), 1, nx - 2)
		iy := clamp(int(math.floor((p.y - origin.y) * inv_h)), 1, ny - 2)
		iz := clamp(int(math.floor((p.z - origin.z) * inv_h)), 1, nz - 2)
		c := ix + nx * (iy + ny * iz)
		if surf_idx[c] < 0 {
			surf_idx[c] = i32(len(surf_pos))
			state[c] = 1
			append(&surf_pos, p)
			append(&surf_counts, 1)
			append(&surf_cells, i32(c))
		} else {
			si := surf_idx[c]
			surf_pos[si] += p
			surf_counts[si] += 1
		}
	}
	for i in 0 ..< len(surf_pos) {
		surf_pos[i] /= f32(surf_counts[i])
	}
	if len(surf_cells) == 0 {
		return {}, false
	}

	grid = {
		origin   = origin,
		h        = h,
		nx       = nx,
		ny       = ny,
		nz       = nz,
		state    = state,
		surf_idx = surf_idx,
	}

	generic_bridge_surface(&grid, &surf_cells, &surf_pos, max_ext)
	grid.surf_pos = surf_pos[:]

	// Exterior 6-connected flood fill from padded corner (0,0,0).
	queue := make([dynamic]i32, 0, n_cells / 4, context.temp_allocator)
	state[0] = 3
	append(&queue, 0)
	for head := 0; head < len(queue); head += 1 {
		c := int(queue[head])
		x, y, z := c % nx, (c / nx) % ny, c / (nx * ny)
		if x > 0 && state[c - 1] == 0 {state[c - 1] = 3; append(&queue, i32(c - 1))}
		if x < nx - 1 && state[c + 1] == 0 {state[c + 1] = 3; append(&queue, i32(c + 1))}
		if y > 0 && state[c - nx] == 0 {state[c - nx] = 3; append(&queue, i32(c - nx))}
		if y < ny - 1 && state[c + nx] == 0 {state[c + nx] = 3; append(&queue, i32(c + nx))}
		if z > 0 && state[c - nx * ny] == 0 {state[c - nx * ny] = 3; append(&queue, i32(c - nx * ny))}
		if z < nz - 1 && state[c + nx * ny] == 0 {state[c + nx * ny] = 3; append(&queue, i32(c + nx * ny))}
	}

	interior_raw := 0
	for i in 0 ..< n_cells {
		if state[i] == 0 {
			state[i] = 2
			interior_raw += 1
		}
	}

	// If raw fill leaked through small surface gaps, try 1-cell hole closing.
	if interior_raw < len(surf_cells) / 3 {
		closed_ext := make([]bool, n_cells, context.temp_allocator)
		blocked := make([]bool, n_cells, context.temp_allocator)
		for sc in surf_cells {
			c := int(sc)
			blocked[c] = true
			x, y, z := c % nx, (c / nx) % ny, c / (nx * ny)
			if x > 0 {blocked[c - 1] = true}
			if x < nx - 1 {blocked[c + 1] = true}
			if y > 0 {blocked[c - nx] = true}
			if y < ny - 1 {blocked[c + nx] = true}
			if z > 0 {blocked[c - nx * ny] = true}
			if z < nz - 1 {blocked[c + nx * ny] = true}
		}
		clear(&queue)
		if !blocked[0] {
			closed_ext[0] = true
			append(&queue, 0)
		}
		for head := 0; head < len(queue); head += 1 {
			c := int(queue[head])
			x, y, z := c % nx, (c / nx) % ny, c / (nx * ny)
			if x > 0 && !blocked[c - 1] && !closed_ext[c - 1] {closed_ext[c - 1] = true; append(&queue, i32(c - 1))}
			if x < nx - 1 && !blocked[c + 1] && !closed_ext[c + 1] {closed_ext[c + 1] = true; append(&queue, i32(c + 1))}
			if y > 0 && !blocked[c - nx] && !closed_ext[c - nx] {closed_ext[c - nx] = true; append(&queue, i32(c - nx))}
			if y < ny - 1 && !blocked[c + nx] && !closed_ext[c + nx] {closed_ext[c + nx] = true; append(&queue, i32(c + nx))}
			if z > 0 && !blocked[c - nx * ny] && !closed_ext[c - nx * ny] {closed_ext[c - nx * ny] = true; append(&queue, i32(c - nx * ny))}
			if z < nz - 1 && !blocked[c + nx * ny] && !closed_ext[c + nx * ny] {closed_ext[c + nx * ny] = true; append(&queue, i32(c + nx * ny))}
		}
		interior_closed := 0
		for i in 0 ..< n_cells {
			if state[i] != 1 && !closed_ext[i] {
				interior_closed += 1
			}
		}
		if interior_closed > interior_raw && interior_closed >= len(surf_cells) / 4 {
			for i in 0 ..< n_cells {
				if state[i] != 1 {
					state[i] = closed_ext[i] ? 3 : 2
				}
			}
			interior_raw = interior_closed
		}
	}

	clearance := make([]f32, n_cells, context.temp_allocator)
	grid.has_interior = interior_raw > 0
	if grid.has_interior {
		for i in 0 ..< n_cells {
			clearance[i] = state[i] == 3 ? 0.0 : MEDIAL_INF
		}
		generic_edt_3d(clearance, nx, ny, nz)
		for i in 0 ..< n_cells {
			if state[i] == 3 {
				clearance[i] = 0
			} else if clearance[i] >= MEDIAL_INF * 0.5 {
				clearance[i] = 1.0
			} else {
				clearance[i] = max(1.0, math.sqrt(clearance[i]))
			}
		}
	} else {
		for i in 0 ..< n_cells {
			if state[i] == 1 {
				clearance[i] = 1.0
			}
		}
	}
	grid.clearance = clearance
	return grid, true
}

@(private = "file")
generic_bridge_surface :: proc(grid: ^Generic_Grid, surf_cells: ^[dynamic]i32, surf_pos: ^[dynamic][3]f32, max_ext: f32) {
	ns := len(surf_cells)
	if ns < 2 {
		return
	}
	nx, ny, nz := grid.nx, grid.ny, grid.nz
	labels := make([]i32, ns, context.temp_allocator)
	slice.fill(labels, -1)
	queue := make([]i32, ns, context.temp_allocator)

	Comp :: struct {
		id:    i32,
		start: int,
		count: int,
	}
	comps := make([dynamic]Comp, 0, 16, context.temp_allocator)
	comp_elems := make([dynamic]i32, 0, ns, context.temp_allocator)

	comp_id: i32
	best_count := 0
	best_comp: i32
	for s_i in 0 ..< ns {
		if labels[s_i] >= 0 {
			continue
		}
		start := len(comp_elems)
		head, tail := 0, 0
		queue[tail] = i32(s_i)
		tail += 1
		labels[s_i] = comp_id
		for head < tail {
			si := queue[head]
			head += 1
			append(&comp_elems, si)
			c := int(surf_cells[si])
			x, y, z := c % nx, (c / nx) % ny, c / (nx * ny)
			for dx in -1 ..= 1 {
				xx := x + dx
				if xx < 0 || xx >= nx {continue}
				for dy in -1 ..= 1 {
					yy := y + dy
					if yy < 0 || yy >= ny {continue}
					for dz in -1 ..= 1 {
						if dx == 0 && dy == 0 && dz == 0 {continue}
						zz := z + dz
						if zz < 0 || zz >= nz {continue}
						nb_cell := xx + nx * (yy + ny * zz)
						nb_si := grid.surf_idx[nb_cell]
						if nb_si >= 0 && labels[nb_si] < 0 {
							labels[nb_si] = comp_id
							queue[tail] = nb_si
							tail += 1
						}
					}
				}
			}
		}
		cnt := len(comp_elems) - start
		append(&comps, Comp{id = comp_id, start = start, count = cnt})
		if cnt > best_count {
			best_count = cnt
			best_comp = comp_id
		}
		comp_id += 1
	}

	if comp_id <= 1 {
		return
	}

	// Single dominant body: drop small detached eyes/teeth/noise.
	if best_count * 100 >= ns * 82 {
		for c in comps {
			if c.id == best_comp {
				continue
			}
			for k in 0 ..< c.count {
				si := comp_elems[c.start + k]
				cell := surf_cells[si]
				grid.state[cell] = 0
				grid.surf_idx[cell] = -1
			}
		}
		return
	}

	// Multi-part creature: keep substantial components and MST-bridge close gaps.
	sig := make([dynamic]Comp, 0, len(comps), context.temp_allocator)
	min_sig := max(4, best_count / 30)
	for c in comps {
		if c.count >= min_sig {
			append(&sig, c)
		} else {
			for k in 0 ..< c.count {
				si := comp_elems[c.start + k]
				cell := surf_cells[si]
				grid.state[cell] = 0
				grid.surf_idx[cell] = -1
			}
		}
	}
	slice.sort_by(sig[:], proc(a, b: Comp) -> bool {
		return a.count > b.count
	})
	MAX_COMPS :: 24
	if len(sig) > MAX_COMPS {
		for c in sig[MAX_COMPS:] {
			for k in 0 ..< c.count {
				si := comp_elems[c.start + k]
				cell := surf_cells[si]
				grid.state[cell] = 0
				grid.surf_idx[cell] = -1
			}
		}
		resize(&sig, MAX_COMPS)
	}

	m := len(sig)
	if m <= 1 {
		return
	}
	MAX_SAMPLES :: 96
	samples := make([][dynamic]i32, m, context.temp_allocator)
	for c, ci in sig {
		samples[ci] = make([dynamic]i32, 0, min(c.count, MAX_SAMPLES), context.temp_allocator)
		stride := max(1, c.count / MAX_SAMPLES)
		for k := 0; k < c.count && len(samples[ci]) < MAX_SAMPLES; k += stride {
			append(&samples[ci], comp_elems[c.start + k])
		}
	}

	in_mst := make([]bool, m, context.temp_allocator)
	in_mst[0] = true
	kept := make([dynamic]int, 0, m, context.temp_allocator)
	append(&kept, 0)
	max_gap_sq := (0.32 * max_ext) * (0.32 * max_ext)

	for _ in 1 ..< m {
		best_ci := -1
		best_d2 := math.INF_F32
		best_si_a, best_si_b: i32
		for ci in 0 ..< m {
			if in_mst[ci] {
				continue
			}
			for cj in kept {
				for sa in samples[cj] {
					for sb in samples[ci] {
						d2 := rig_distance_sq(surf_pos[sa], surf_pos[sb])
						if d2 < best_d2 {
							best_d2 = d2
							best_ci = ci
							best_si_a = sa
							best_si_b = sb
						}
					}
				}
			}
		}
		if best_ci < 0 || best_d2 > max_gap_sq {
			break
		}
		in_mst[best_ci] = true
		append(&kept, best_ci)

		ca := int(surf_cells[best_si_a])
		cb := int(surf_cells[best_si_b])
		ax, ay, az := ca % nx, (ca / nx) % ny, ca / (nx * ny)
		bx, by, bz := cb % nx, (cb / nx) % ny, cb / (nx * ny)
		steps := max(abs(bx - ax), max(abs(by - ay), abs(bz - az)))
		for s in 1 ..< steps {
			t := f32(s) / f32(steps)
			px := clamp(int(math.round(f32(ax) + f32(bx - ax) * t)), 1, nx - 2)
			py := clamp(int(math.round(f32(ay) + f32(by - ay) * t)), 1, ny - 2)
			pz := clamp(int(math.round(f32(az) + f32(bz - az) * t)), 1, nz - 2)
			cell := px + nx * (py + ny * pz)
			if grid.state[cell] == 0 {
				grid.state[cell] = 1
				grid.surf_idx[cell] = i32(len(surf_pos))
				append(surf_pos, generic_cell_pos(grid^, i32(cell)))
				append(surf_cells, i32(cell))
			}
		}
	}

	for c, ci in sig {
		if in_mst[ci] {
			continue
		}
		for k in 0 ..< c.count {
			si := comp_elems[c.start + k]
			cell := surf_cells[si]
			grid.state[cell] = 0
			grid.surf_idx[cell] = -1
		}
	}
}

// Exact 3D squared Euclidean Distance Transform (Felzenszwalb-Huttenlocher).
@(private = "file")
generic_edt_3d :: proc(dt: []f32, nx, ny, nz: int) {
	max_dim := max(nx, max(ny, nz))
	f := make([]f32, max_dim, context.temp_allocator)
	out := make([]f32, max_dim, context.temp_allocator)
	v := make([]int, max_dim, context.temp_allocator)
	z := make([]f32, max_dim + 1, context.temp_allocator)

	for zz in 0 ..< nz {
		for yy in 0 ..< ny {
			base := nx * (yy + ny * zz)
			for xx in 0 ..< nx {
				f[xx] = dt[base + xx]
			}
			edt_1d(f[:nx], out[:nx], v[:nx], z[:nx + 1])
			for xx in 0 ..< nx {
				dt[base + xx] = out[xx]
			}
		}
	}
	for zz in 0 ..< nz {
		for xx in 0 ..< nx {
			base := xx + nx * ny * zz
			for yy in 0 ..< ny {
				f[yy] = dt[base + yy * nx]
			}
			edt_1d(f[:ny], out[:ny], v[:ny], z[:ny + 1])
			for yy in 0 ..< ny {
				dt[base + yy * nx] = out[yy]
			}
		}
	}
	stride_z := nx * ny
	for yy in 0 ..< ny {
		for xx in 0 ..< nx {
			base := xx + nx * yy
			for zz in 0 ..< nz {
				f[zz] = dt[base + zz * stride_z]
			}
			edt_1d(f[:nz], out[:nz], v[:nz], z[:nz + 1])
			for zz in 0 ..< nz {
				dt[base + zz * stride_z] = out[zz]
			}
		}
	}
}

@(private = "file")
edt_1d :: proc(f, out: []f32, v: []int, z: []f32) {
	n := len(f)
	k := 0
	v[0] = 0
	z[0] = math.NEG_INF_F32
	z[1] = math.INF_F32
	for q in 1 ..< n {
		if f[q] >= MEDIAL_INF * 0.5 {
			continue
		}
		if k == 0 && f[v[0]] >= MEDIAL_INF * 0.5 {
			v[0] = q
			continue
		}
		fq := f[q] + f32(q * q)
		s := (fq - (f[v[k]] + f32(v[k] * v[k]))) / f32(2 * q - 2 * v[k])
		for s <= z[k] {
			k -= 1
			s = (fq - (f[v[k]] + f32(v[k] * v[k]))) / f32(2 * q - 2 * v[k])
		}
		k += 1
		v[k] = q
		z[k] = s
		z[k + 1] = math.INF_F32
	}
	if f[v[0]] >= MEDIAL_INF * 0.5 {
		for q in 0 ..< n {
			out[q] = MEDIAL_INF
		}
		return
	}
	k = 0
	for q in 0 ..< n {
		for z[k + 1] < f32(q) {
			k += 1
		}
		dq := f32(q - v[k])
		out[q] = dq * dq + f[v[k]]
	}
}

@(private = "file")
generic_solid_component :: proc(grid: ^Generic_Grid) -> []i32 {
	nx, ny, nz := grid.nx, grid.ny, grid.nz
	n_cells := nx * ny * nz
	visited := make([]bool, n_cells, context.temp_allocator)
	queue := make([]i32, n_cells, context.temp_allocator)
	best := make([dynamic]i32, 0, 1024, context.temp_allocator)
	cur := make([dynamic]i32, 0, 1024, context.temp_allocator)

	for i in 0 ..< n_cells {
		if visited[i] || (grid.state[i] != 1 && grid.state[i] != 2) {
			continue
		}
		clear(&cur)
		head, tail := 0, 0
		queue[tail] = i32(i)
		tail += 1
		visited[i] = true
		for head < tail {
			c := int(queue[head])
			head += 1
			append(&cur, i32(c))
			x, y, z := c % nx, (c / nx) % ny, c / (nx * ny)
			for dx in -1 ..= 1 {
				xx := x + dx
				if xx < 0 || xx >= nx {continue}
				for dy in -1 ..= 1 {
					yy := y + dy
					if yy < 0 || yy >= ny {continue}
					for dz in -1 ..= 1 {
						if dx == 0 && dy == 0 && dz == 0 {continue}
						zz := z + dz
						if zz < 0 || zz >= nz {continue}
						nb := xx + nx * (yy + ny * zz)
						if !visited[nb] && (grid.state[nb] == 1 || grid.state[nb] == 2) {
							visited[nb] = true
							queue[tail] = i32(nb)
							tail += 1
						}
					}
				}
			}
		}
		if len(cur) > len(best) {
			clear(&best)
			append(&best, ..cur[:])
		}
	}
	return best[:]
}

@(private = "file")
generic_cell_pos :: #force_inline proc "contextless" (grid: Generic_Grid, c: i32) -> [3]f32 {
	if grid.state[c] == 1 && grid.surf_idx[c] >= 0 && int(grid.surf_idx[c]) < len(grid.surf_pos) {
		return grid.surf_pos[grid.surf_idx[c]]
	}
	ci := int(c)
	nx, ny := grid.nx, grid.ny
	x := ci % nx
	y := (ci / nx) % ny
	z := ci / (nx * ny)
	return grid.origin + [3]f32{f32(x) + 0.5, f32(y) + 0.5, f32(z) + 0.5} * grid.h
}

@(private = "file")
generic_pick_root :: proc(grid: Generic_Grid, solid: []i32, mid_x: f32, scratch_dist: []f32, heap: ^[dynamic]Medial_Heap_Item) -> i32 {
	centroid: [3]f32
	for c in solid {
		centroid += generic_cell_pos(grid, c)
	}
	centroid /= f32(len(solid))

	if grid.has_interior {
		max_r: f32
		for c in solid {
			if grid.clearance[c] > max_r {
				max_r = grid.clearance[c]
			}
		}
		best_c := solid[0]
		best_score := math.NEG_INF_F32
		for c in solid {
			r := grid.clearance[c]
			if r < max_r * 0.92 {
				continue
			}
			p := generic_cell_pos(grid, c)
			d_center := rig_distance(p, centroid) / max(grid.h, 1e-4)
			d_mid := abs(p.x - mid_x) / max(grid.h, 1e-4)
			score := r - 0.02 * d_center - 0.01 * d_mid
			if score > best_score {
				best_score = score
				best_c = c
			}
		}
		return best_c
	}

	// Open-surface fallback: pick geodesic 1-median along the diameter.
	dist_a := scratch_dist
	dist_b := make([]f32, len(scratch_dist), context.temp_allocator)
	generic_surface_dijkstra(grid, solid[0], dist_a, heap)
	tip_a := solid[0]
	for c in solid {
		if dist_a[c] < MEDIAL_INF * 0.5 && dist_a[c] > dist_a[tip_a] {
			tip_a = c
		}
	}
	generic_surface_dijkstra(grid, tip_a, dist_a, heap)
	tip_b := tip_a
	for c in solid {
		if dist_a[c] < MEDIAL_INF * 0.5 && dist_a[c] > dist_a[tip_b] {
			tip_b = c
		}
	}
	generic_surface_dijkstra(grid, tip_b, dist_b, heap)
	best_c := solid[0]
	best_score := math.INF_F32
	for c in solid {
		if dist_a[c] >= MEDIAL_INF * 0.5 || dist_b[c] >= MEDIAL_INF * 0.5 {
			continue
		}
		p := generic_cell_pos(grid, c)
		score := abs(dist_a[c] - dist_b[c]) + 0.1 * (rig_distance(p, centroid) / max(grid.h, 1e-4))
		if score < best_score {
			best_score = score
			best_c = c
		}
	}
	slice.fill(scratch_dist, MEDIAL_INF)
	return best_c
}

@(private = "file")
generic_surface_dijkstra :: proc(grid: Generic_Grid, start: i32, dist: []f32, heap: ^[dynamic]Medial_Heap_Item) {
	slice.fill(dist, MEDIAL_INF)
	clear(heap)
	dist[start] = 0
	medial_heap_push(heap, {cost = 0, node = start})
	nx, ny, nz := grid.nx, grid.ny, grid.nz
	for len(heap) > 0 {
		cur := medial_heap_pop(heap)
		u := int(cur.node)
		if cur.cost > dist[u] {
			continue
		}
		x, y, z := u % nx, (u / nx) % ny, u / (nx * ny)
		for dx in -1 ..= 1 {
			xx := x + dx
			if xx < 0 || xx >= nx {continue}
			for dy in -1 ..= 1 {
				yy := y + dy
				if yy < 0 || yy >= ny {continue}
				for dz in -1 ..= 1 {
					if dx == 0 && dy == 0 && dz == 0 {continue}
					zz := z + dz
					if zz < 0 || zz >= nz {continue}
					nb := xx + nx * (yy + ny * zz)
					if grid.state[nb] != 1 && grid.state[nb] != 2 {
						continue
					}
					d_uw := math.sqrt(f32(dx * dx + dy * dy + dz * dz))
					nd := cur.cost + d_uw
					if nd < dist[nb] {
						dist[nb] = nd
						medial_heap_push(heap, {cost = nd, node = i32(nb)})
					}
				}
			}
		}
	}
}

@(private = "file")
generic_dijkstra_step :: proc(
	grid: Generic_Grid,
	cost, geo: []f32,
	parent, attach: []i32,
	heap: ^[dynamic]Medial_Heap_Item,
) {
	nx, ny, nz := grid.nx, grid.ny, grid.nz
	for len(heap) > 0 {
		cur := medial_heap_pop(heap)
		u := int(cur.node)
		if cur.cost > cost[u] {
			continue
		}
		ru := grid.clearance[u]
		x, y, z := u % nx, (u / nx) % ny, u / (nx * ny)
		for dx in -1 ..= 1 {
			xx := x + dx
			if xx < 0 || xx >= nx {continue}
			for dy in -1 ..= 1 {
				yy := y + dy
				if yy < 0 || yy >= ny {continue}
				for dz in -1 ..= 1 {
					if dx == 0 && dy == 0 && dz == 0 {continue}
					zz := z + dz
					if zz < 0 || zz >= nz {continue}
					nb := xx + nx * (yy + ny * zz)
					if grid.state[nb] != 1 && grid.state[nb] != 2 {
						continue
					}
					d_uw := math.sqrt(f32(dx * dx + dy * dy + dz * dz))
					r_mid := 0.5 * (ru + grid.clearance[nb])
					w_uw := grid.has_interior ? d_uw * (1.0 + 6.0 / (r_mid + 0.5)) : d_uw
					nc := cur.cost + w_uw
					if nc < cost[nb] {
						cost[nb] = nc
						geo[nb] = geo[u] + d_uw
						parent[nb] = i32(u)
						attach[nb] = attach[u]
						medial_heap_push(heap, {cost = nc, node = i32(nb)})
					}
				}
			}
		}
	}
}

@(private = "file")
generic_branch_radius :: proc(grid: Generic_Grid, path: []i32, geo: []f32, r_att: f32) -> f32 {
	if !grid.has_interior {
		return generic_surface_local_radius(grid, path[len(path) / 2], path)
	}
	exit_idx := 0
	for c, i in path {
		if geo[c] >= 0.85 * r_att {
			exit_idx = i
			break
		}
	}
	end_idx := exit_idx + max(1, (len(path) - exit_idx) * 2 / 3)
	end_idx = min(end_idx, len(path))
	vals := make([dynamic]f32, 0, end_idx - exit_idx + 1, context.temp_allocator)
	for i in exit_idx ..< end_idx {
		append(&vals, grid.clearance[path[i]])
	}
	if len(vals) == 0 {
		return 1.0
	}
	slice.sort(vals[:])
	return vals[len(vals) / 2]
}

// Estimates local cross-section radius (in voxel units) when interior fill is unavailable.
@(private = "file")
generic_surface_local_radius :: proc(grid: Generic_Grid, sample_cell: i32, path: []i32) -> f32 {
	p0 := generic_cell_pos(grid, sample_cell)
	tau := [3]f32{0, 1, 0}
	if len(path) >= 2 {
		dir := generic_cell_pos(grid, path[len(path) - 1]) - generic_cell_pos(grid, path[0])
		if rig_length_sq(dir) > 1e-10 {
			tau = rig_normalize(dir)
		}
	}
	nx, ny, nz := grid.nx, grid.ny, grid.nz
	ci := int(sample_cell)
	cx, cy, cz := ci % nx, (ci / nx) % ny, ci / (nx * ny)
	rad_cells := min(10, max(4, len(path) / 4))
	sum: f32
	cnt := 0
	for dx in -rad_cells ..= rad_cells {
		xx := cx + dx
		if xx < 0 || xx >= nx {continue}
		for dy in -rad_cells ..= rad_cells {
			yy := cy + dy
			if yy < 0 || yy >= ny {continue}
			for dz in -rad_cells ..= rad_cells {
				zz := cz + dz
				if zz < 0 || zz >= nz {continue}
				c := xx + nx * (yy + ny * zz)
				if grid.state[c] != 1 {
					continue
				}
				d := generic_cell_pos(grid, i32(c)) - p0
				if abs(rig_dot(d, tau)) <= 2.0 * grid.h {
					perp := d - tau * rig_dot(d, tau)
					sum += rig_length(perp)
					cnt += 1
				}
			}
		}
	}
	if cnt == 0 {
		return 1.0
	}
	return max(1.0, (sum / f32(cnt)) / grid.h)
}

@(private = "file")
generic_suppress_radius :: proc(grid: Generic_Grid, center: i32, rad_voxels: f32, suppressed: []bool) {
	r := clamp(int(math.ceil(rad_voxels)), 2, 12)
	r2 := r * r
	nx, ny, nz := grid.nx, grid.ny, grid.nz
	ci := int(center)
	cx, cy, cz := ci % nx, (ci / nx) % ny, ci / (nx * ny)
	for dx in -r ..= r {
		xx := cx + dx
		if xx < 0 || xx >= nx {continue}
		for dy in -r ..= r {
			yy := cy + dy
			if yy < 0 || yy >= ny {continue}
			for dz in -r ..= r {
				if dx * dx + dy * dy + dz * dz > r2 {continue}
				zz := cz + dz
				if zz < 0 || zz >= nz {continue}
				suppressed[xx + nx * (yy + ny * zz)] = true
			}
		}
	}
}

@(private = "file")
generic_extract_medial_positions :: proc(grid: Generic_Grid, path: []i32) -> [][3]f32 {
	m := len(path)
	pts := make([][3]f32, m, context.temp_allocator)
	for c, i in path {
		pts[i] = generic_cell_pos(grid, c)
	}
	if m < 3 {
		return pts
	}
	nx, ny, nz := grid.nx, grid.ny, grid.nz
	if grid.has_interior {
		for i in 1 ..< m - 1 {
			c := int(path[i])
			x, y, z := c % nx, (c / nx) % ny, c / (nx * ny)
			w_sum: f32
			p_sum: [3]f32
			for dx in -1 ..= 1 {
				xx := x + dx
				if xx < 0 || xx >= nx {continue}
				for dy in -1 ..= 1 {
					yy := y + dy
					if yy < 0 || yy >= ny {continue}
					for dz in -1 ..= 1 {
						zz := z + dz
						if zz < 0 || zz >= nz {continue}
						nb := xx + nx * (yy + ny * zz)
						if grid.state[nb] != 1 && grid.state[nb] != 2 {
							continue
						}
						r := grid.clearance[nb]
						w := r * r
						p_sum += generic_cell_pos(grid, i32(nb)) * w
						w_sum += w
					}
				}
			}
			if w_sum > 1e-6 {
				pts[i] = rig_lerp(pts[i], p_sum / w_sum, 0.55)
			}
		}
	} else {
		for i in 1 ..< m - 1 {
			dir := pts[i + 1] - pts[i - 1]
			if rig_length_sq(dir) < 1e-10 {
				continue
			}
			tau := rig_normalize(dir)
			c := int(path[i])
			cx, cy, cz := c % nx, (c / nx) % ny, c / (nx * ny)
			rad := 6
			p_sum: [3]f32
			cnt := 0
			for dx in -rad ..= rad {
				xx := cx + dx
				if xx < 0 || xx >= nx {continue}
				for dy in -rad ..= rad {
					yy := cy + dy
					if yy < 0 || yy >= ny {continue}
					for dz in -rad ..= rad {
						zz := cz + dz
						if zz < 0 || zz >= nz {continue}
						nb := xx + nx * (yy + ny * zz)
						if grid.state[nb] != 1 {continue}
						vp := generic_cell_pos(grid, i32(nb))
						if abs(rig_dot(vp - pts[i], tau)) <= 1.8 * grid.h {
							p_sum += vp
							cnt += 1
						}
					}
				}
			}
			if cnt >= 3 {
				delta := (p_sum / f32(cnt)) - pts[i]
				perp := delta - tau * rig_dot(delta, tau)
				pts[i] += perp * 0.65
			}
		}
	}

	smoothed := slice.clone(pts, context.temp_allocator)
	for _ in 0 ..< 2 {
		for i in 1 ..< m - 1 {
			smoothed[i] = pts[i] * 0.5 + (pts[i - 1] + pts[i + 1]) * 0.25
		}
		copy(pts, smoothed)
	}
	return pts
}

@(private = "file")
generic_emit_bones :: proc(branches: []Generic_Branch, h, max_ext: f32) -> []Rig_Bone {
	min_joint_dist := max(2.6 * h, 0.025 * max_ext)

	nodes := make([dynamic]Tree_Node, 0, 64, context.temp_allocator)
	branch_nodes := make([][dynamic]int, len(branches), context.temp_allocator)
	for b in 0 ..< len(branches) {
		branch_nodes[b] = make([dynamic]int, 0, 8, context.temp_allocator)
	}

	append(&nodes, Tree_Node{
		pos      = branches[0].attach_pos,
		parent   = -1,
		branch   = 0,
		children = make([dynamic]int, 0, 6, context.temp_allocator),
	})
	append(&branch_nodes[0], 0)

	MAX_BONES :: 72
	for b_idx in 1 ..< len(branches) {
		if len(nodes) >= MAX_BONES {
			break
		}
		br := branches[b_idx]
		if len(br.pts) < 2 {
			continue
		}
		parent_b := br.parent_branch
		if parent_b < 0 || parent_b >= b_idx || len(branch_nodes[parent_b]) == 0 {
			parent_b = 0
		}

		attach_node := generic_find_or_split_attach(&nodes, &branch_nodes[parent_b], br.attach_pos, min_joint_dist)

		pts := br.pts
		cum := make([]f32, len(pts), context.temp_allocator)
		for i in 1 ..< len(pts) {
			cum[i] = cum[i - 1] + rig_distance(pts[i - 1], pts[i])
		}
		arc_len := cum[len(pts) - 1]
		if arc_len < min_joint_dist {
			continue
		}

		total_turn: f32
		for i in 1 ..< len(pts) - 1 {
			d0 := pts[i] - pts[i - 1]
			d1 := pts[i + 1] - pts[i]
			if rig_length_sq(d0) > 1e-10 && rig_length_sq(d1) > 1e-10 {
				total_turn += rig_angle_between(d0, d1)
			}
		}

		step_r := max(2.2 * br.mean_radius, arc_len / 7.0)
		by_len := int(math.round(arc_len / max(step_r, 1e-4)))
		by_turn := int(math.ceil(total_turn / (math.PI / 4.5))) + 1
		max_by_dist := max(1, int(arc_len / min_joint_dist))
		segs := clamp(max(by_len, by_turn), 1, min(8, max_by_dist))
		remaining_budget := MAX_BONES - len(nodes)
		segs = min(segs, max(1, remaining_budget))

		prev_node := attach_node
		append(&branch_nodes[b_idx], attach_node)
		for s in 1 ..= segs {
			target_s := arc_len * (f32(s) / f32(segs))
			p := snake_sample_polyline(pts, cum, target_s)
			if rig_distance(nodes[prev_node].pos, p) < min_joint_dist {
				if s == segs && prev_node != attach_node && len(nodes[prev_node].children) == 0 {
					nodes[prev_node].pos = p
				}
				continue
			}
			new_id := len(nodes)
			append(&nodes, Tree_Node{
				pos      = p,
				parent   = prev_node,
				branch   = b_idx,
				children = make([dynamic]int, 0, 4, context.temp_allocator),
			})
			append(&nodes[prev_node].children, new_id)
			append(&branch_nodes[b_idx], new_id)
			prev_node = new_id
		}
	}

	// Anti-coincidence guard in BFS topological order: collapse any non-root joint too close to its parent.
	collapse_thresh := min_joint_dist * 0.75
	alive := make([]bool, len(nodes), context.temp_allocator)
	slice.fill(alive, true)
	bfs := make([dynamic]int, 0, len(nodes), context.temp_allocator)
	append(&bfs, 0)
	for head := 0; head < len(bfs); head += 1 {
		u := bfs[head]
		for c in nodes[u].children {
			if alive[c] && nodes[c].parent == u {
				append(&bfs, c)
			}
		}
		if u > 0 {
			p := nodes[u].parent
			for p > 0 && !alive[p] {
				p = nodes[p].parent
			}
			nodes[u].parent = p
			if p >= 0 && rig_distance(nodes[u].pos, nodes[p].pos) < collapse_thresh {
				alive[u] = false
				for c in nodes[u].children {
					if alive[c] && nodes[c].parent == u {
						nodes[c].parent = p
						append(&nodes[p].children, c)
					}
				}
			}
		}
	}

	bones := make([dynamic]Rig_Bone, 0, len(nodes), context.allocator)
	next_branch_id := 0
	generic_emit_dfs(nodes[:], alive, &bones, 0, -1, 0, 0, &next_branch_id)
	return bones[:]
}

@(private = "file")
generic_emit_dfs :: proc(
	nodes: []Tree_Node,
	alive: []bool,
	bones: ^[dynamic]Rig_Bone,
	u: int,
	parent_bone: int,
	branch_tag: int,
	step_in_branch: int,
	next_branch_id: ^int,
) {
	if !alive[u] {
		return
	}
	name: string
	if parent_bone < 0 {
		name = "root"
	} else {
		name = fmt.tprintf("branch_%d_%d", branch_tag, step_in_branch)
	}
	bone_idx := creature_add(bones, name, parent_bone, nodes[u].pos)

	live_children := 0
	for c in nodes[u].children {
		if alive[c] && nodes[c].parent == u {
			live_children += 1
		}
	}
	for c in nodes[u].children {
		if !alive[c] || nodes[c].parent != u {
			continue
		}
		if parent_bone < 0 || live_children > 1 || nodes[c].branch != nodes[u].branch {
			new_tag := next_branch_id^
			next_branch_id^ += 1
			generic_emit_dfs(nodes, alive, bones, c, bone_idx, new_tag, 0, next_branch_id)
		} else {
			generic_emit_dfs(nodes, alive, bones, c, bone_idx, branch_tag, step_in_branch + 1, next_branch_id)
		}
	}
}

@(private = "file")
generic_find_or_split_attach :: proc(
	nodes: ^[dynamic]Tree_Node,
	parent_list: ^[dynamic]int,
	pos: [3]f32,
	min_joint_dist: f32,
) -> int {
	best_node := parent_list[0]
	best_d := rig_distance(nodes[best_node].pos, pos)
	for nid in parent_list[1:] {
		d := rig_distance(nodes[nid].pos, pos)
		if d < best_d {
			best_d = d
			best_node = nid
		}
	}
	if best_d <= min_joint_dist * 1.25 || len(parent_list) < 2 {
		return best_node
	}

	best_seg_idx := -1
	best_seg_d := best_d
	best_proj := pos
	for i in 0 ..< len(parent_list) - 1 {
		a_id := parent_list[i]
		b_id := parent_list[i + 1]
		if nodes[b_id].parent != a_id {
			continue
		}
		proj := rig_closest_on_segment(pos, nodes[a_id].pos, nodes[b_id].pos)
		d := rig_distance(pos, proj)
		if d < best_seg_d {
			best_seg_d = d
			best_seg_idx = i
			best_proj = proj
		}
	}
	if best_seg_idx < 0 {
		return best_node
	}
	a_id := parent_list[best_seg_idx]
	b_id := parent_list[best_seg_idx + 1]
	da := rig_distance(best_proj, nodes[a_id].pos)
	db := rig_distance(best_proj, nodes[b_id].pos)
	if da <= min_joint_dist {
		return a_id
	}
	if db <= min_joint_dist {
		return b_id
	}

	mid_id := len(nodes)
	append(nodes, Tree_Node{
		pos      = best_proj,
		parent   = a_id,
		branch   = nodes[b_id].branch,
		children = make([dynamic]int, 0, 4, context.temp_allocator),
	})
	for &ch, ci in nodes[a_id].children {
		if ch == b_id {
			nodes[a_id].children[ci] = mid_id
			break
		}
	}
	nodes[b_id].parent = mid_id
	append(&nodes[mid_id].children, b_id)
	inject_at(parent_list, best_seg_idx + 1, mid_id)
	return mid_id
}
