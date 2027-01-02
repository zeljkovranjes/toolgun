// Arthropod auto-rigging: geometry-based leg pair counting and full
// skeleton measurement for spiders (4 pairs) and insects (3 pairs).
package domain

import "core:fmt"
import "core:math"
import "core:slice"

@(private = "file")
ARTHROPOD_SLICES :: 48

@(private = "file")
ARTHROPOD_MAX_GX :: 64

@(private = "file")
ARTHROPOD_MAX_GY :: 48

@(private = "file")
Body_Slice :: struct {
	has_body: bool,
	cx, cy:   f32,
	rx:       f32,
	y_lo:     f32,
	y_hi:     f32,
	area:     f32,
}

@(private = "file")
Arthropod_Analysis :: struct {
	lo, hi, size:           [3]f32,
	mid, half_w, h, l:      f32,
	span, step:             f32,
	slices:                 [ARTHROPOD_SLICES]Body_Slice,
	z_body_min, z_body_max: f32,
	has_any_body:           bool,
}

@(private = "file")
Leg_Cluster :: struct {
	side:     Rig_Side,
	points:   []int,
	centroid: [3]f32,
	min_y:    f32,
	max_y:    f32,
	min_z:    f32,
	max_z:    f32,
	max_lat:  f32,
}

@(private = "file")
Leg_Rig :: struct {
	side:    Rig_Side,
	coxa:    [3]f32,
	knee:    [3]f32,
	ankle:   [3]f32,
	foot:    [3]f32,
	azimuth: f32,
	score:   f32,
}

@(private = "file")
Point_Hash :: struct {
	lo:        [3]f32,
	cell_size: f32,
	head:      map[[3]i32]i32,
	next:      []i32,
}

@(private = "file")
Heap_Node :: struct {
	dist: f32,
	idx:  int,
}

// Observed count of low, mutually-separated bilateral leg pairs per side.
// Returns 0 when no convincing paired legs exist (e.g. snakes, blobs);
// may return 1 (biped/bird), 2 (quadruped/dragon), 3 (insect), or 4 (spider).
@(private)
creature_leg_pairs :: proc(s: Creature_Shape) -> int {
	a, ok := arthropod_analyze_body(s)
	if !ok {
		return 0
	}
	left, right := extract_low_leg_clusters(s, &a)
	if len(left) == 0 || len(right) == 0 {
		return 0
	}
	pairs := pair_leg_clusters(left, right, &a)
	return len(pairs)
}

@(private)
creature_arthropod :: proc(s: Creature_Shape, kind: Creature_Kind) -> []Rig_Bone {
	target_pairs: int
	switch kind {
	case .Spider:
		target_pairs = 4
	case .Insect:
		target_pairs = 3
	case .None, .Auto, .Quadruped, .Winged_Humanoid, .Bird, .Dragon, .Snake, .Generic, .Existing:
		return nil
	}
	a, ok := arthropod_analyze_body(s)
	if !ok {
		return nil
	}
	left_clusters, right_clusters := extract_low_leg_clusters(s, &a)

	// Trace all detected lower legs upward to their coxae and measure body tagmata.
	traced_left, traced_right, used := trace_detected_legs(s, &a, left_clusters, right_clusters)

	// Estimate thorax Z span from traced coxae (or fall back to body profile).
	z_thorax, z_coxa_min, z_coxa_max := estimate_thorax_z(&a, traced_left[:], traced_right[:])

	// Recompute azimuth around the measured thorax center, then reconcile to target_pairs.
	assign_leg_azimuths(traced_left, a.mid, z_thorax)
	assign_leg_azimuths(traced_right, a.mid, z_thorax)

	// If one or both sides are missing pairs (e.g. raised forelegs or occluded limbs),
	// try tracing any high lateral appendages before mirroring or interpolating.
	if len(traced_left) < target_pairs || len(traced_right) < target_pairs {
		add_raised_leg_candidates(s, &a, used, z_thorax, z_coxa_min, z_coxa_max, &traced_left, &traced_right)
	}

	final_left, final_right := reconcile_leg_pairs(
		s,
		&a,
		traced_left,
		traced_right,
		target_pairs,
		z_thorax,
		z_coxa_min,
		z_coxa_max,
	)

	// Re-anchor thorax Z if reconciliation updated leg attachments.
	z_thorax, z_coxa_min, z_coxa_max = estimate_thorax_z(&a, final_left, final_right)
	body := measure_body_rig(s, &a, kind, z_thorax, z_coxa_min, z_coxa_max)

	neck: [3][3]f32
	necks: int
	neck, necks, body.head, body.head_end = raised_neck(s, &a, body, z_coxa_max)

	has_ant := false
	ant_l, ant_r: [3][3]f32
	if kind == .Insect && necks == 0 {
		has_ant, ant_l, ant_r = detect_antennae(s, &a, used, body.head, body.head_end)
	}

	// Retain bones on caller's context.allocator.
	bones := make([dynamic]Rig_Bone, 0, 12 + target_pairs * 8)
	root_idx := creature_add(&bones, "root", -1, body.root)

	// What a tall animal has far behind its last legs is a tail, and hangs loose.
	behind := creature_stands_tall(a.size) && z_coxa_min - body.abdomen_end.z > .25 * a.l ? [3]string{"tail_01", "tail_02", "tail_end"} : {"abdomen", "abdomen_1", "abdomen_end"}
	abd_parent := creature_add(&bones, behind[0], root_idx, body.abdomen)
	if body.has_abdomen_1 {
		abd_parent = creature_add(&bones, behind[1], abd_parent, body.abdomen_1)
	}
	creature_add(&bones, behind[2], abd_parent, body.abdomen_end)

	thorax_idx := creature_add(&bones, "thorax", root_idx, body.thorax)
	head_parent := thorax_idx
	for at, i in neck[:necks] {
		head_parent = creature_add(&bones, fmt.tprintf("neck_%02d", i + 1), head_parent, at)
	}
	head_idx := creature_add(&bones, "head", head_parent, body.head)
	creature_add(&bones, "head_end", head_idx, body.head_end)

	if has_ant {
		ant_l0 := creature_add(&bones, "antenna_L", head_idx, ant_l[0])
		ant_l1 := creature_add(&bones, "antenna_mid_L", ant_l0, ant_l[1])
		creature_add(&bones, "antenna_tip_L", ant_l1, ant_l[2])

		ant_r0 := creature_add(&bones, "antenna_R", head_idx, ant_r[0])
		ant_r1 := creature_add(&bones, "antenna_mid_R", ant_r0, ant_r[1])
		creature_add(&bones, "antenna_tip_R", ant_r1, ant_r[2])
	}

	for pair_idx in 0 ..< target_pairs {
		emit_leg_chain(&bones, thorax_idx, pair_idx, .L, final_left[pair_idx])
		emit_leg_chain(&bones, thorax_idx, pair_idx, .R, final_right[pair_idx])
	}

	return bones[:]
}

// The neck of a body that holds its head up, in joints from the chest, and the
// head where the skull sits on it. None, and the head as it was, for a low body
// or when what is ahead of the front legs does not rise.
@(private = "file")
raised_neck :: proc(s: Creature_Shape, a: ^Arthropod_Analysis, body: Body_Rig, z_coxa_max: f32) -> (neck: [3][3]f32, count: int, head, head_end: [3]f32) {
	head, head_end = body.head, body.head_end
	if !creature_stands_tall(a.size) {
		return
	}
	top := a.lo.y
	for p in s.points {
		if p.z > z_coxa_max {
			top = max(top, p.y)
		}
	}
	base := body.thorax.y
	rise := top - base
	if rise < .25 * a.h {
		return
	}
	// The neck is narrow from back to front at each height; the head is the
	// longest slab over it. Horns and ears over the head are short again.
	SLABS :: 16
	n: [SLABS]int
	z_sum, z_lo, z_hi: [SLABS]f32
	z_lo = math.INF_F32
	z_hi = -math.INF_F32
	for p in s.points {
		if p.z <= z_coxa_max || p.y < base {
			continue
		}
		i := clamp(int((p.y - base) / rise * SLABS), 0, SLABS - 1)
		n[i] += 1
		z_sum[i] += p.z
		z_lo[i], z_hi[i] = min(z_lo[i], p.z), max(z_hi[i], p.z)
	}
	skull := -1
	for i in SLABS * 2 / 5 ..< SLABS {
		if n[i] > 0 && (skull < 0 || z_hi[i] - z_lo[i] > z_hi[skull] - z_lo[skull]) {
			skull = i
		}
	}
	if skull < 0 {
		return
	}
	for under in n[:skull] {
		if under == 0 {
			return
		}
	}
	slab_y :: proc(base, rise: f32, i: f32) -> f32 {
		return base + (i + .5) / SLABS * rise
	}
	nape := skull - 2
	head = {a.mid, slab_y(base, rise, f32(skull) - .5), z_sum[nape] / f32(n[nape])}
	head_end = {a.mid, slab_y(base, rise, f32(skull)), z_hi[skull]}
	count = clamp(int(math.ceil(rig_distance(body.thorax, head) / (.25 * a.h))), 1, len(neck))
	for i in 0 ..< count {
		at := f32(i + 1) / f32(count + 1) * f32(skull)
		slab := int(at)
		neck[i] = {a.mid, slab_y(base, rise, at), z_sum[slab] / f32(n[slab])}
	}
	return
}

@(private = "file")
emit_leg_chain :: proc(bones: ^[dynamic]Rig_Bone, thorax_idx, pair_idx: int, side: Rig_Side, leg: Leg_Rig) {
	buf: [32]u8
	side_str := RIG_SIDE_NAMES[side]
	num := pair_idx + 1

	coxa_name := fmt.bprintf(buf[:], "leg_%02d_%s", num, side_str)
	coxa_idx := creature_add(bones, coxa_name, thorax_idx, leg.coxa)

	knee_name := fmt.bprintf(buf[:], "leg_%02d_knee_%s", num, side_str)
	knee_idx := creature_add(bones, knee_name, coxa_idx, leg.knee)

	ankle_name := fmt.bprintf(buf[:], "leg_%02d_ankle_%s", num, side_str)
	ankle_idx := creature_add(bones, ankle_name, knee_idx, leg.ankle)

	foot_name := fmt.bprintf(buf[:], "leg_%02d_foot_%s", num, side_str)
	creature_add(bones, foot_name, ankle_idx, leg.foot)
}

@(private = "file")
estimate_point_step :: proc(points: [][3]f32, span: f32) -> f32 {
	n := len(points)
	samples := min(32, n)
	dists := make([dynamic]f32, 0, samples, context.temp_allocator)
	for s_idx in 0 ..< samples {
		idx := (s_idx * n) / samples
		q := points[idx]
		best_sq := math.INF_F32
		for other, j in points {
			if j == idx {
				continue
			}
			d_sq := rig_distance_sq(q, other)
			if d_sq > 1e-10 && d_sq < best_sq {
				best_sq = d_sq
			}
		}
		if rig_finite_f(best_sq) && best_sq < math.INF_F32 {
			append(&dists, math.sqrt(best_sq))
		}
	}
	if len(dists) == 0 {
		return span / 64.0
	}
	slice.sort(dists[:])
	med := dists[len(dists) / 2]
	return rig_clamp(med, span / 128.0, span / 18.0)
}

@(private = "file")
arthropod_analyze_body :: proc(s: Creature_Shape) -> (a: Arthropod_Analysis, ok: bool) {
	if len(s.points) < 12 || !rig_finite(s.lo) || !rig_finite(s.hi) || !rig_finite_f(s.mid) {
		return {}, false
	}
	ext := s.hi - s.lo
	if !rig_finite(ext) || ext.x <= 1e-5 || ext.y <= 1e-5 || ext.z <= 1e-5 {
		return {}, false
	}
	a.lo = s.lo
	a.hi = s.hi
	a.size = ext
	a.mid = s.mid
	a.half_w = max(s.hi.x - s.mid, s.mid - s.lo.x, ext.x * 0.5)
	a.h = ext.y
	a.l = ext.z
	a.span = max(ext.x, ext.y, ext.z)
	a.step = estimate_point_step(s.points, a.span)

	// Bucket points along Z for fast slice lookups.
	dz := a.l / f32(ARTHROPOD_SLICES)
	buckets: [ARTHROPOD_SLICES][dynamic]int
	for bi in 0 ..< ARTHROPOD_SLICES {
		buckets[bi] = make([dynamic]int, 0, 32, context.temp_allocator)
	}
	for pt, pi in s.points {
		bz := clamp(int((pt.z - s.lo.z) / dz), 0, ARTHROPOD_SLICES - 1)
		append(&buckets[bz], pi)
	}

	gx := clamp(int(math.ceil(ext.x / (a.step * 1.15))), 8, ARTHROPOD_MAX_GX)
	gy := clamp(int(math.ceil(a.h / (a.step * 1.15))), 8, ARTHROPOD_MAX_GY)
	cell_x := ext.x / f32(gx)
	cell_y := a.h / f32(gy)
	dilate_x := cell_x < a.step * 0.85 ? 1 : 0
	dilate_y := cell_y < a.step * 0.85 ? 1 : 0

	mid_ix := clamp(int((s.mid - s.lo.x) / cell_x), 0, gx - 1)
	probe_r := max(1, int(math.ceil(a.half_w * 0.08 / cell_x)))
	pinch_extra := max(2, int(math.ceil(a.half_w * 0.12 / cell_x)))
	bin_reach := max(0, int(math.ceil(a.step * 0.75 / dz)) - 1)

	grid: [ARTHROPOD_MAX_GX * ARTHROPOD_MAX_GY]u8
	comp_id: [ARTHROPOD_MAX_GX * ARTHROPOD_MAX_GY]i16
	queue := make([dynamic]int, 0, 512, context.temp_allocator)

	for zi in 0 ..< ARTHROPOD_SLICES {
		for idx in 0 ..< gx * gy {
			grid[idx] = 0
			comp_id[idx] = 0
		}
		lo_b := max(0, zi - bin_reach)
		hi_b := min(ARTHROPOD_SLICES - 1, zi + bin_reach)
		pt_count := 0
		for b_idx in lo_b ..= hi_b {
			for pi in buckets[b_idx] {
				pt := s.points[pi]
				ix := clamp(int((pt.x - s.lo.x) / cell_x), 0, gx - 1)
				iy := clamp(int((pt.y - s.lo.y) / cell_y), 0, gy - 1)
				for ox in -dilate_x ..= dilate_x {
					nx := ix + ox
					if nx < 0 || nx >= gx {
						continue
					}
					for oy in -dilate_y ..= dilate_y {
						ny := iy + oy
						if ny < 0 || ny >= gy {
							continue
						}
						grid[ny * gx + nx] = 1
					}
				}
				pt_count += 1
			}
		}
		if pt_count < 3 {
			continue
		}

		// Find connected components touching the sagittal midline band and keep the dominant one.
		best_comp: i16 = 0
		best_score := -1
		next_comp: i16 = 1

		x_start := max(0, mid_ix - probe_r)
		x_end := min(gx - 1, mid_ix + probe_r)
		for seed_y in 0 ..< gy {
			for seed_x in x_start ..= x_end {
				seed_cell := seed_y * gx + seed_x
				if grid[seed_cell] == 0 || comp_id[seed_cell] != 0 {
					continue
				}
				cid := next_comp
				next_comp += 1
				clear(&queue)
				append(&queue, seed_cell)
				comp_id[seed_cell] = cid
				min_cy, max_cy := seed_y, seed_y
				for head := 0; head < len(queue); head += 1 {
					cur := queue[head]
					cx_i := cur % gx
					cy_i := cur / gx
					min_cy = min(min_cy, cy_i)
					max_cy = max(max_cy, cy_i)
					for oy in -1 ..= 1 {
						ny := cy_i + oy
						if ny < 0 || ny >= gy {
							continue
						}
						for ox in -1 ..= 1 {
							if ox == 0 && oy == 0 {
								continue
							}
							nx := cx_i + ox
							if nx < 0 || nx >= gx {
								continue
							}
							nc := ny * gx + nx
							if grid[nc] != 0 && comp_id[nc] == 0 {
								comp_id[nc] = cid
								append(&queue, nc)
							}
						}
					}
				}
				score := len(queue) + (max_cy - min_cy) * 2
				if score > best_score {
					best_score = score
					best_comp = cid
				}
			}
		}

		if best_comp == 0 {
			continue
		}

		// Measure column Y bounds of the dominant midline component.
		col_lo: [ARTHROPOD_MAX_GX]int
		col_hi: [ARTHROPOD_MAX_GX]int
		col_has: [ARTHROPOD_MAX_GX]bool
		for ix in 0 ..< gx {
			col_lo[ix] = gy
			col_hi[ix] = -1
		}
		for cy_i in 0 ..< gy {
			row_off := cy_i * gx
			for ix in 0 ..< gx {
				if comp_id[row_off + ix] == best_comp {
					col_has[ix] = true
					col_lo[ix] = min(col_lo[ix], cy_i)
					col_hi[ix] = max(col_hi[ix], cy_i)
				}
			}
		}

		core_lo := gy
		core_hi := -1
		for ix in x_start ..= x_end {
			if col_has[ix] {
				core_lo = min(core_lo, col_lo[ix])
				core_hi = max(core_hi, col_hi[ix])
			}
		}
		if core_hi < core_lo {
			continue
		}
		core_span := max(1, core_hi - core_lo + 1)

		// Walk outward +X and -X, stopping at lateral pinch where thin legs emerge.
		walk_side :: proc(
			col_has: ^[ARTHROPOD_MAX_GX]bool,
			col_lo, col_hi: ^[ARTHROPOD_MAX_GX]int,
			gx, mid_ix, dir, core_lo, core_span, pinch_extra: int,
			cell_y, h: f32,
		) -> int {
			last := mid_ix
			drop_cells := max(2, int(math.ceil(h * 0.10 / cell_y)))
			for ix := mid_ix + dir; ix >= 0 && ix < gx; ix += dir {
				if !col_has[ix] {
					break
				}
				span_i := col_hi[ix] - col_lo[ix] + 1
				thin := f32(span_i) <= f32(core_span) * 0.42
				dropped := col_lo[ix] < core_lo - drop_cells
				if thin || dropped {
					// Confirm component continues outward past the pinch rather than terminating at a round flank.
					furthest := ix
					for probe := ix + dir; probe >= 0 && probe < gx; probe += dir {
						if !col_has[probe] {
							break
						}
						furthest = probe
					}
					if abs(furthest - ix) >= pinch_extra || dropped {
						break
					}
				}
				last = ix
			}
			return last
		}

		ix_pos := walk_side(&col_has, &col_lo, &col_hi, gx, mid_ix, 1, core_lo, core_span, pinch_extra, cell_y, a.h)
		ix_neg := walk_side(&col_has, &col_lo, &col_hi, gx, mid_ix, -1, core_lo, core_span, pinch_extra, cell_y, a.h)

		x_min := s.lo.x + f32(ix_neg) * cell_x
		x_max := s.lo.x + f32(ix_pos + 1) * cell_x
		rx := max(cell_x, max(x_max - s.mid, s.mid - x_min))

		// Measure vertical belly bounds from the inner core columns.
		inner_span_ix := max(probe_r, (ix_pos - ix_neg) / 3)
		in_lo := max(ix_neg, mid_ix - inner_span_ix)
		in_hi := min(ix_pos, mid_ix + inner_span_ix)
		y_lo_ix := gy
		y_hi_ix := -1
		for ix in in_lo ..= in_hi {
			if col_has[ix] {
				y_lo_ix = min(y_lo_ix, col_lo[ix])
				y_hi_ix = max(y_hi_ix, col_hi[ix])
			}
		}
		if y_hi_ix < y_lo_ix {
			y_lo_ix = core_lo
			y_hi_ix = core_hi
		}

		y_lo := s.lo.y + f32(y_lo_ix) * cell_y
		y_hi := s.lo.y + f32(y_hi_ix + 1) * cell_y
		a.slices[zi] = Body_Slice {
			has_body = true,
			cx       = s.mid,
			cy       = (y_lo + y_hi) * 0.5,
			rx       = rx,
			y_lo     = y_lo,
			y_hi     = y_hi,
			area     = max(rx * 2.0, cell_x) * max(y_hi - y_lo, cell_y),
		}
	}

	// Smooth rx and y_lo across neighboring slices to suppress 1-2 slice attachment spikes.
	raw := a.slices
	max_area: f32 = 0
	for zi in 0 ..< ARTHROPOD_SLICES {
		if !raw[zi].has_body {
			continue
		}
		rxs: [5]f32
		ylos: [5]f32
		yhis: [5]f32
		cnt := 0
		for off in -2 ..= 2 {
			k := zi + off
			if k >= 0 && k < ARTHROPOD_SLICES && raw[k].has_body {
				rxs[cnt] = raw[k].rx
				ylos[cnt] = raw[k].y_lo
				yhis[cnt] = raw[k].y_hi
				cnt += 1
			}
		}
		slice.sort(rxs[:cnt])
		slice.sort(ylos[:cnt])
		slice.sort(yhis[:cnt])
		// Lower quantile for rx, upper quantile for y_lo to resist leg attachment bulges.
		rx_idx := cnt >= 3 ? 1 : 0
		ylo_idx := cnt >= 3 ? cnt - 2 : cnt - 1
		a.slices[zi].rx = rxs[rx_idx]
		a.slices[zi].y_lo = ylos[ylo_idx]
		a.slices[zi].y_hi = yhis[cnt / 2]
		a.slices[zi].cy = (a.slices[zi].y_lo + a.slices[zi].y_hi) * 0.5
		a.slices[zi].area = max(a.slices[zi].rx * 2.0, cell_x) * max(a.slices[zi].y_hi - a.slices[zi].y_lo, cell_y)
		max_area = max(max_area, a.slices[zi].area)
	}

	if max_area > 0 {
		first_b := -1
		last_b := -1
		for zi in 0 ..< ARTHROPOD_SLICES {
			sl := &a.slices[zi]
			if sl.has_body && (sl.area >= max_area * 0.04 || sl.rx >= a.step * 1.4) {
				if first_b < 0 {
					first_b = zi
				}
				last_b = zi
				a.has_any_body = true
			} else {
				sl.has_body = false
			}
		}
		if a.has_any_body {
			a.z_body_min = s.lo.z + (f32(first_b) + 0.5) * dz
			a.z_body_max = s.lo.z + (f32(last_b) + 0.5) * dz
		}
	}
	return a, true
}

@(private = "file")
sample_body_slice :: proc(a: ^Arthropod_Analysis, z: f32) -> (sl: Body_Slice) {
	dz := a.l / f32(ARTHROPOD_SLICES)
	f_idx := (z - a.lo.z) / dz - 0.5
	i0 := clamp(int(math.floor(f_idx)), 0, ARTHROPOD_SLICES - 1)
	i1 := clamp(i0 + 1, 0, ARTHROPOD_SLICES - 1)
	t := rig_clamp(f_idx - f32(i0), 0, 1)
	s0 := a.slices[i0]
	s1 := a.slices[i1]
	if s0.has_body && s1.has_body {
		return Body_Slice {
			has_body = true,
			cx       = s0.cx + (s1.cx - s0.cx) * t,
			cy       = s0.cy + (s1.cy - s0.cy) * t,
			rx       = s0.rx + (s1.rx - s0.rx) * t,
			y_lo     = s0.y_lo + (s1.y_lo - s0.y_lo) * t,
			y_hi     = s0.y_hi + (s1.y_hi - s0.y_hi) * t,
			area     = s0.area + (s1.area - s0.area) * t,
		}
	}
	if s0.has_body {
		return s0
	}
	if s1.has_body {
		return s1
	}
	return {}
}

@(private = "file")
point_in_trunk :: proc(a: ^Arthropod_Analysis, pt: [3]f32, margin: f32) -> bool {
	sl := sample_body_slice(a, pt.z)
	if !sl.has_body {
		return false
	}
	return abs(pt.x - a.mid) <= sl.rx + margin && pt.y >= sl.y_lo - margin
}

@(private = "file")
build_point_hash :: proc(points: [][3]f32, indices: []int, lo: [3]f32, cell_size: f32) -> Point_Hash {
	h: Point_Hash
	h.lo = lo
	h.cell_size = cell_size
	h.head = make(map[[3]i32]i32, len(indices) * 2 + 16, context.temp_allocator)
	h.next = make([]i32, len(indices), context.temp_allocator)
	for pi, local_i in indices {
		pt := points[pi]
		key := [3]i32 {
			i32(math.floor((pt.x - lo.x) / cell_size)),
			i32(math.floor((pt.y - lo.y) / cell_size)),
			i32(math.floor((pt.z - lo.z) / cell_size)),
		}
		if prev, exists := h.head[key]; exists {
			h.next[local_i] = prev
		} else {
			h.next[local_i] = -1
		}
		h.head[key] = i32(local_i)
	}
	return h
}

@(private = "file")
cluster_indices_3d :: proc(points: [][3]f32, indices: []int, lo: [3]f32, eps: f32) -> [][]int {
	if len(indices) == 0 {
		return nil
	}
	ph := build_point_hash(points, indices, lo, eps)
	eps_sq := eps * eps
	visited := make([]bool, len(indices), context.temp_allocator)
	queue := make([dynamic]int, 0, 128, context.temp_allocator)
	groups := make([dynamic][]int, 0, 16, context.temp_allocator)

	for start_i in 0 ..< len(indices) {
		if visited[start_i] {
			continue
		}
		clear(&queue)
		append(&queue, start_i)
		visited[start_i] = true
		for head := 0; head < len(queue); head += 1 {
			cur_local := queue[head]
			cur_pt := points[indices[cur_local]]
			ck := [3]i32 {
				i32(math.floor((cur_pt.x - lo.x) / eps)),
				i32(math.floor((cur_pt.y - lo.y) / eps)),
				i32(math.floor((cur_pt.z - lo.z) / eps)),
			}
			for dx in i32(-1) ..= i32(1) {
				for dy in i32(-1) ..= i32(1) {
					for dz in i32(-1) ..= i32(1) {
						nkey := [3]i32{ck.x + dx, ck.y + dy, ck.z + dz}
						for nb := ph.head[nkey] or_else -1; nb >= 0; nb = ph.next[nb] {
							nb_i := int(nb)
							if visited[nb_i] {
								continue
							}
							if rig_distance_sq(cur_pt, points[indices[nb_i]]) <= eps_sq {
								visited[nb_i] = true
								append(&queue, nb_i)
							}
						}
					}
				}
			}
		}
		group := make([]int, len(queue), context.temp_allocator)
		for q_local, gi in queue {
			group[gi] = indices[q_local]
		}
		append(&groups, group)
	}
	return groups[:]
}

@(private = "file")
make_leg_cluster :: proc(s: Creature_Shape, a: ^Arthropod_Analysis, pts: []int) -> (c: Leg_Cluster, ok: bool) {
	if len(pts) == 0 {
		return {}, false
	}
	sum: [3]f32
	min_x := math.INF_F32
	max_x := math.NEG_INF_F32
	min_y := math.INF_F32
	max_y := math.NEG_INF_F32
	min_z := math.INF_F32
	max_z := math.NEG_INF_F32
	max_lat: f32 = 0

	for pi in pts {
		pt := s.points[pi]
		sum += pt
		min_x = min(min_x, pt.x)
		max_x = max(max_x, pt.x)
		min_y = min(min_y, pt.y)
		max_y = max(max_y, pt.y)
		min_z = min(min_z, pt.z)
		max_z = max(max_z, pt.z)
		max_lat = max(max_lat, abs(pt.x - a.mid))
	}
	centroid := sum / f32(len(pts))
	if min_y > a.lo.y + a.h * 0.24 {
		return {}, false
	}
	// Reject components crossing both sides of the midline (tails, low abdomen, coiled snakes).
	if min_x < a.mid - a.step * 1.5 && max_x > a.mid + a.step * 1.5 {
		return {}, false
	}
	if abs(centroid.x - a.mid) < max(a.step * 1.5, a.half_w * 0.05) {
		return {}, false
	}
	side: Rig_Side = centroid.x >= a.mid ? .L : .R
	return Leg_Cluster {
		side     = side,
		points   = pts,
		centroid = centroid,
		min_y    = min_y,
		max_y    = max_y,
		min_z    = min_z,
		max_z    = max_z,
		max_lat  = max_lat,
	}, true
}

@(private = "file")
extract_low_leg_clusters :: proc(s: Creature_Shape, a: ^Arthropod_Analysis) -> (left, right: []Leg_Cluster) {
	margin := max(a.step * 1.5, min(a.half_w, a.h) * 0.03)
	y_cap := a.lo.y + a.h * 0.36
	low_pts := make([dynamic]int, 0, len(s.points) / 2, context.temp_allocator)

	for pt, pi in s.points {
		if pt.y <= y_cap && !point_in_trunk(a, pt, margin) {
			append(&low_pts, pi)
		}
	}
	if len(low_pts) == 0 {
		return nil, nil
	}

	eps := max(a.step * 2.35, a.span * 0.023)
	raw_groups := cluster_indices_3d(s.points, low_pts[:], a.lo, eps)
	min_pts := clamp(len(s.points) / 300, 2, 6)

	l_list := make([dynamic]Leg_Cluster, 0, 8, context.temp_allocator)
	r_list := make([dynamic]Leg_Cluster, 0, 8, context.temp_allocator)

	shin_y_cap := a.lo.y + a.h * 0.22
	shin_eps := max(a.step * 2.1, a.span * 0.020)
	split_sep := max(a.step * 3.5, 0.07 * max(a.l, a.half_w))

	for grp in raw_groups {
		if len(grp) < min_pts {
			continue
		}
		// Check if adjacent legs merged near y_cap; if clearly separated at shin level, split them.
		shin_pts := make([dynamic]int, 0, len(grp), context.temp_allocator)
		for pi in grp {
			if s.points[pi].y <= shin_y_cap {
				append(&shin_pts, pi)
			}
		}
		emitted_split := false
		if len(shin_pts) >= min_pts * 2 {
			sub_groups := cluster_indices_3d(s.points, shin_pts[:], a.lo, shin_eps)
			valid_subs := make([dynamic]Leg_Cluster, 0, len(sub_groups), context.temp_allocator)
			for sub in sub_groups {
				if len(sub) < min_pts {
					continue
				}
				if lc, ok := make_leg_cluster(s, a, sub); ok {
					append(&valid_subs, lc)
				}
			}
			// Merge sub-clusters that are closer than split_sep (e.g. splayed toes on one foot).
			if len(valid_subs) >= 2 {
				merged := make([dynamic]Leg_Cluster, 0, len(valid_subs), context.temp_allocator)
				used_sub := make([]bool, len(valid_subs), context.temp_allocator)
				for i in 0 ..< len(valid_subs) {
					if used_sub[i] {
						continue
					}
					used_sub[i] = true
					comb := make([dynamic]int, 0, len(valid_subs[i].points), context.temp_allocator)
					for pi in valid_subs[i].points {
						append(&comb, pi)
					}
					ci := valid_subs[i].centroid
					for j in i + 1 ..< len(valid_subs) {
						if used_sub[j] {
							continue
						}
						cj := valid_subs[j].centroid
						dx_sub := ci.x - cj.x
						dz_sub := ci.z - cj.z
						xz_dist := math.sqrt(dx_sub * dx_sub + dz_sub * dz_sub)
						if xz_dist < split_sep {
							used_sub[j] = true
							for pi in valid_subs[j].points {
								append(&comb, pi)
							}
						}
					}
					if lc, ok := make_leg_cluster(s, a, comb[:]); ok {
						append(&merged, lc)
					}
				}
				if len(merged) >= 2 {
					for lc in merged {
						if lc.side == .L {
							append(&l_list, lc)
						} else {
							append(&r_list, lc)
						}
					}
					emitted_split = true
				}
			}
		}
		if !emitted_split {
			if lc, ok := make_leg_cluster(s, a, grp); ok {
				if lc.side == .L {
					append(&l_list, lc)
				} else {
					append(&r_list, lc)
				}
			}
		}
	}

	return l_list[:], r_list[:]
}

@(private = "file")
pair_leg_clusters :: proc(left, right: []Leg_Cluster, a: ^Arthropod_Analysis) -> [][2]int {
	if len(left) == 0 || len(right) == 0 {
		return nil
	}
	z_tol := max(0.28 * a.l, 0.25 * a.span)
	pairs := make([dynamic][2]int, 0, min(len(left), len(right)), context.temp_allocator)
	r_used := make([]bool, len(right), context.temp_allocator)

	// Sort indices by Z descending for deterministic front-to-back pairing.
	l_order := make([]int, len(left), context.temp_allocator)
	for i in 0 ..< len(left) {
		l_order[i] = i
	}
	// Simple insertion sort (tiny N <= 16).
	for i := 1; i < len(l_order); i += 1 {
		key := l_order[i]
		j := i - 1
		for j >= 0 && left[l_order[j]].centroid.z < left[key].centroid.z {
			l_order[j + 1] = l_order[j]
			j -= 1
		}
		l_order[j + 1] = key
	}

	for li in l_order {
		lc := left[li]
		best_rj := -1
		best_cost := math.INF_F32
		for rc, rj in right {
			if r_used[rj] {
				continue
			}
			dz := abs(lc.centroid.z - rc.centroid.z)
			if dz > z_tol {
				continue
			}
			dx := abs(abs(lc.centroid.x - a.mid) - abs(rc.centroid.x - a.mid))
			cost := dz + 0.35 * dx
			if cost < best_cost {
				best_cost = cost
				best_rj = rj
			}
		}
		if best_rj >= 0 {
			r_used[best_rj] = true
			append(&pairs, [2]int{li, best_rj})
		}
	}
	return pairs[:]
}

@(private = "file")
heap_push :: proc(h: ^[dynamic]Heap_Node, node: Heap_Node) {
	append(h, node)
	i := len(h^) - 1
	for i > 0 {
		parent := (i - 1) / 2
		if h[parent].dist <= h[i].dist {
			break
		}
		h[parent], h[i] = h[i], h[parent]
		i = parent
	}
}

@(private = "file")
heap_pop :: proc(h: ^[dynamic]Heap_Node) -> Heap_Node {
	top := h[0]
	last := h[len(h^) - 1]
	pop(h)
	if len(h^) > 0 {
		h[0] = last
		i := 0
		n := len(h^)
		for {
			l_child := 2 * i + 1
			r_child := 2 * i + 2
			smallest := i
			if l_child < n && h[l_child].dist < h[smallest].dist {
				smallest = l_child
			}
			if r_child < n && h[r_child].dist < h[smallest].dist {
				smallest = r_child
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
trace_detected_legs :: proc(
	s: Creature_Shape,
	a: ^Arthropod_Analysis,
	left_clusters, right_clusters: []Leg_Cluster,
) -> (traced_left, traced_right: [dynamic]Leg_Rig, used: []bool) {
	used = make([]bool, len(s.points), context.temp_allocator)
	traced_left = trace_side_legs(s, a, .L, left_clusters, used)
	traced_right = trace_side_legs(s, a, .R, right_clusters, used)
	return
}

@(private = "file")
trace_side_legs :: proc(
	s: Creature_Shape,
	a: ^Arthropod_Analysis,
	side: Rig_Side,
	clusters: []Leg_Cluster,
	used: []bool,
) -> [dynamic]Leg_Rig {
	legs := make([dynamic]Leg_Rig, 0, len(clusters) + 2, context.temp_allocator)
	if len(clusters) == 0 {
		return legs
	}
	margin := max(a.step * 1.5, min(a.half_w, a.h) * 0.03)
	pool := make([dynamic]int, 0, len(s.points) / 2, context.temp_allocator)
	local_of := make([]int, len(s.points), context.temp_allocator)
	for i in 0 ..< len(local_of) {
		local_of[i] = -1
	}

	for pt, pi in s.points {
		on_side := side == .L ? (pt.x > a.mid + a.step * 0.5) : (pt.x < a.mid - a.step * 0.5)
		if !on_side || point_in_trunk(a, pt, margin) {
			continue
		}
		local_of[pi] = len(pool)
		append(&pool, pi)
	}
	if len(pool) == 0 {
		return legs
	}

	eps := max(a.step * 2.25, a.span * 0.023)
	eps_sq := eps * eps
	ph := build_point_hash(s.points, pool[:], a.lo, eps)

	owner := make([]i16, len(pool), context.temp_allocator)
	dist := make([]f32, len(pool), context.temp_allocator)
	for i in 0 ..< len(pool) {
		owner[i] = -1
		dist[i] = math.INF_F32
	}

	pq := make([dynamic]Heap_Node, 0, len(pool) / 2, context.temp_allocator)
	for cl, ci in clusters {
		for pi in cl.points {
			li := local_of[pi]
			if li < 0 {
				continue
			}
			owner[li] = i16(ci)
			dist[li] = 0
			heap_push(&pq, Heap_Node{dist = 0, idx = li})
		}
	}

	for len(pq) > 0 {
		cur := heap_pop(&pq)
		if cur.dist > dist[cur.idx] {
			continue
		}
		cur_pt := s.points[pool[cur.idx]]
		cur_owner := owner[cur.idx]
		ck := [3]i32 {
			i32(math.floor((cur_pt.x - a.lo.x) / eps)),
			i32(math.floor((cur_pt.y - a.lo.y) / eps)),
			i32(math.floor((cur_pt.z - a.lo.z) / eps)),
		}
		for dx in i32(-1) ..= i32(1) {
			for dy in i32(-1) ..= i32(1) {
				for dz in i32(-1) ..= i32(1) {
					nkey := [3]i32{ck.x + dx, ck.y + dy, ck.z + dz}
					for nb := ph.head[nkey] or_else -1; nb >= 0; nb = ph.next[nb] {
						nb_i := int(nb)
						d_sq := rig_distance_sq(cur_pt, s.points[pool[nb_i]])
						if d_sq > eps_sq {
							continue
						}
						nd := cur.dist + math.sqrt(d_sq)
						if nd < dist[nb_i] {
							dist[nb_i] = nd
							owner[nb_i] = cur_owner
							heap_push(&pq, Heap_Node{dist = nd, idx = nb_i})
						}
					}
				}
			}
		}
	}

	buckets := make([][dynamic]int, len(clusters), context.temp_allocator)
	for ci in 0 ..< len(clusters) {
		buckets[ci] = make([dynamic]int, 0, 32, context.temp_allocator)
	}
	for ow, li in owner {
		if ow >= 0 {
			pi := pool[li]
			used[pi] = true
			append(&buckets[ow], pi)
		}
	}

	for ci in 0 ..< len(clusters) {
		if len(buckets[ci]) < 2 {
			continue
		}
		if leg, ok := fit_leg_from_points(s, a, side, buckets[ci][:], true); ok {
			append(&legs, leg)
		}
	}
	return legs
}

@(private = "file")
fit_leg_from_points :: proc(
	s: Creature_Shape,
	a: ^Arthropod_Analysis,
	side: Rig_Side,
	pts: []int,
	grounded: bool,
) -> (leg: Leg_Rig, ok: bool) {
	if len(pts) < 2 {
		return {}, false
	}
	min_y := math.INF_F32
	for pi in pts {
		min_y = min(min_y, s.points[pi].y)
	}

	// 1. Foot: outermost points in the bottom pad of the leg.
	foot_y_band := min_y + max(a.step * 2.5, a.h * 0.05)
	foot_pts := make([dynamic]int, 0, 16, context.temp_allocator)
	for pi in pts {
		if s.points[pi].y <= foot_y_band {
			append(&foot_pts, pi)
		}
	}
	if len(foot_pts) == 0 {
		return {}, false
	}
	foot: [3]f32
	if len(foot_pts) <= 2 {
		for pi in foot_pts {
			foot += s.points[pi]
		}
		foot /= f32(len(foot_pts))
	} else {
		// Average the distal half (furthest laterally from midline) inside the ground pad.
		max_lat: f32 = 0
		for pi in foot_pts {
			max_lat = max(max_lat, abs(s.points[pi].x - a.mid))
		}
		lat_thresh := max_lat - max(a.step * 1.5, max_lat * 0.25)
		cnt := 0
		for pi in foot_pts {
			pt := s.points[pi]
			if abs(pt.x - a.mid) >= lat_thresh {
				foot += pt
				cnt += 1
			}
		}
		if cnt > 0 {
			foot /= f32(cnt)
		} else {
			for pi in foot_pts {
				foot += s.points[pi]
			}
			foot /= f32(len(foot_pts))
		}
	}

	// 2. Coxa: points closest to the body trunk wall.
	Trunk_Dist :: struct {
		pi: int,
		d:  f32,
	}
	tdists := make([]Trunk_Dist, len(pts), context.temp_allocator)
	for pi, idx in pts {
		pt := s.points[pi]
		sl := sample_body_slice(a, pt.z)
		d_trunk: f32
		if sl.has_body {
			dx := max(f32(0), abs(pt.x - a.mid) - sl.rx)
			dy := max(f32(0), sl.y_lo - pt.y) + max(f32(0), pt.y - sl.y_hi)
			d_trunk = math.sqrt(dx * dx + dy * dy)
		} else {
			dz_body: f32 = 0
			if a.has_any_body {
				if pt.z < a.z_body_min {
					dz_body = a.z_body_min - pt.z
				} else if pt.z > a.z_body_max {
					dz_body = pt.z - a.z_body_max
				}
			}
			lat_x := abs(pt.x - a.mid)
			d_trunk = math.sqrt(lat_x * lat_x + dz_body * dz_body)
		}
		tdists[idx] = Trunk_Dist{pi = pi, d = d_trunk}
	}
	slice.sort_by(tdists, proc(x, y: Trunk_Dist) -> bool {
		return x.d < y.d
	})
	coxa_cnt := clamp(len(pts) / 10, 1, 6)
	coxa: [3]f32
	for i in 0 ..< coxa_cnt {
		coxa += s.points[tdists[i].pi]
	}
	coxa /= f32(coxa_cnt)

	// Seat coxa just onto the body wall rather than floating outside the trunk margin.
	coxa_sl := sample_body_slice(a, coxa.z)
	if coxa_sl.has_body {
		sign: f32 = side == .L ? 1.0 : -1.0
		target_x := a.mid + sign * max(coxa_sl.rx * 0.88, a.step)
		if side == .L {
			coxa.x = min(coxa.x, target_x + a.step * 0.5)
		} else {
			coxa.x = max(coxa.x, target_x - a.step * 0.5)
		}
		if coxa.y < coxa_sl.y_lo {
			coxa.y = rig_lerp({0, coxa.y, 0}, {0, coxa_sl.y_lo, 0}, 0.5).y
		}
	}

	// 3. Geodesic centerline from coxa to foot to locate arched knee and ankle.
	coxa_seed := tdists[0].pi
	eps := max(a.step * 2.4, a.span * 0.025)
	eps_sq := eps * eps
	ph := build_point_hash(s.points, pts, a.lo, eps)

	gdist := make([]f32, len(pts), context.temp_allocator)
	for i in 0 ..< len(pts) {
		gdist[i] = math.INF_F32
	}
	seed_local := 0
	for pi, li in pts {
		if pi == coxa_seed {
			seed_local = li
			break
		}
	}
	pq := make([dynamic]Heap_Node, 0, len(pts), context.temp_allocator)
	gdist[seed_local] = 0
	heap_push(&pq, Heap_Node{dist = 0, idx = seed_local})

	for len(pq) > 0 {
		cur := heap_pop(&pq)
		if cur.dist > gdist[cur.idx] {
			continue
		}
		cur_pt := s.points[pts[cur.idx]]
		ck := [3]i32 {
			i32(math.floor((cur_pt.x - a.lo.x) / eps)),
			i32(math.floor((cur_pt.y - a.lo.y) / eps)),
			i32(math.floor((cur_pt.z - a.lo.z) / eps)),
		}
		for dx in i32(-1) ..= i32(1) {
			for dy in i32(-1) ..= i32(1) {
				for dz in i32(-1) ..= i32(1) {
					nkey := [3]i32{ck.x + dx, ck.y + dy, ck.z + dz}
					for nb := ph.head[nkey] or_else -1; nb >= 0; nb = ph.next[nb] {
						nb_i := int(nb)
						d_sq := rig_distance_sq(cur_pt, s.points[pts[nb_i]])
						if d_sq > eps_sq {
							continue
						}
						nd := cur.dist + math.sqrt(d_sq)
						if nd < gdist[nb_i] {
							gdist[nb_i] = nd
							heap_push(&pq, Heap_Node{dist = nd, idx = nb_i})
						}
					}
				}
			}
		}
	}

	max_g: f32 = 0
	for gd in gdist {
		if rig_finite_f(gd) && gd < math.INF_F32 {
			max_g = max(max_g, gd)
		}
	}

	NB :: 12
	curve: [NB][3]f32
	curve_ok: [NB]bool
	if max_g > a.step {
		sums: [NB][3]f32
		counts: [NB]int
		for gd, li in gdist {
			if !rig_finite_f(gd) || gd >= math.INF_F32 {
				continue
			}
			b := clamp(int((gd / max_g) * f32(NB - 1) + 0.5), 0, NB - 1)
			sums[b] += s.points[pts[li]]
			counts[b] += 1
		}
		for b in 0 ..< NB {
			if counts[b] > 0 {
				curve[b] = sums[b] / f32(counts[b])
				curve_ok[b] = true
			}
		}
	}

	// Fill any empty bins linearly between coxa and foot.
	curve[0] = coxa
	curve_ok[0] = true
	curve[NB - 1] = foot
	curve_ok[NB - 1] = true
	for b in 1 ..< NB - 1 {
		if curve_ok[b] {
			continue
		}
		prev := b - 1
		next := b + 1
		for next < NB && !curve_ok[next] {
			next += 1
		}
		t := f32(b - prev) / f32(next - prev)
		curve[b] = rig_lerp(curve[prev], curve[next], t)
		curve_ok[b] = true
	}

	// Pick knee as the strongest bend/arch apex along the interior curve.
	knee_idx := 4
	best_knee_score: f32 = -1
	base_y := max(coxa.y, foot.y)
	for b in 2 ..< NB - 2 {
		c_pt := curve[b]
		closest := rig_closest_on_segment(c_pt, coxa, foot)
		dev := rig_distance(c_pt, closest)
		arch_bonus := max(f32(0), c_pt.y - base_y) * 0.45
		kscore := dev + arch_bonus
		if kscore > best_knee_score {
			best_knee_score = kscore
			knee_idx = b
		}
	}
	chord := rig_distance(coxa, foot)
	knee := curve[knee_idx]
	if best_knee_score < max(a.step, chord * 0.06) {
		knee_idx = 5
		knee = curve[knee_idx]
	}

	// Pick ankle between knee and foot, capturing tarsus bend or lower shin joint.
	ankle := rig_lerp(knee, foot, 0.78)
	if knee_idx + 2 <= NB - 2 {
		best_ank_idx := -1
		best_ank_dev: f32 = 0
		kf_dist := rig_distance(knee, foot)
		for b in knee_idx + 1 ..< NB - 1 {
			dev := rig_distance(curve[b], rig_closest_on_segment(curve[b], knee, foot))
			if dev > best_ank_dev {
				best_ank_dev = dev
				best_ank_idx = b
			}
		}
		if best_ank_idx >= 0 && best_ank_dev > max(a.step * 0.8, kf_dist * 0.08) {
			ankle = curve[best_ank_idx]
		} else {
			// Snap to the lower centerline curve near 78% of the knee->foot arc.
			target_b := clamp(knee_idx + ((NB - 1 - knee_idx) * 3) / 4, knee_idx + 1, NB - 2)
			ankle = curve[target_b]
		}
	}

	reach := rig_distance(coxa, knee) + rig_distance(knee, foot)
	ground_bonus: f32 = grounded ? 1.0 : 0.25
	// A hanging abdomen or a stinger may form a large low island.
	// Prefer the thin lateral supports that reach the ground; point
	// count alone rewards the larger accessory over an actual leg.
	height := max(0,foot.y-a.lo.y)/max(a.step,a.h)
	score := (reach + min(12,f32(len(pts)))*a.step*.05) * ground_bonus / (1+20*height*height)

	return Leg_Rig {
		side  = side,
		coxa  = coxa,
		knee  = knee,
		ankle = ankle,
		foot  = foot,
		score = score,
	}, true
}

@(private = "file")
estimate_thorax_z :: proc(a: ^Arthropod_Analysis, left, right: []Leg_Rig) -> (z_thorax, z_min, z_max: f32) {
	sum_z: f32 = 0
	cnt := 0
	z_min = math.INF_F32
	z_max = math.NEG_INF_F32
	for lg in left {
		sum_z += lg.coxa.z
		z_min = min(z_min, lg.coxa.z)
		z_max = max(z_max, lg.coxa.z)
		cnt += 1
	}
	for lg in right {
		sum_z += lg.coxa.z
		z_min = min(z_min, lg.coxa.z)
		z_max = max(z_max, lg.coxa.z)
		cnt += 1
	}
	if cnt > 0 {
		return sum_z / f32(cnt), z_min, z_max
	}
	if a.has_any_body {
		z_c := rig_lerp({0, 0, a.z_body_min}, {0, 0, a.z_body_max}, 0.55).z
		return z_c, z_c - a.l * 0.15, z_c + a.l * 0.15
	}
	z_c := (a.lo.z + a.hi.z) * 0.5
	return z_c, z_c - a.l * 0.15, z_c + a.l * 0.15
}

@(private = "file")
assign_leg_azimuths :: proc(legs: [dynamic]Leg_Rig, mid, z_thorax: f32) {
	for &lg in legs {
		lat := abs(lg.foot.x - mid)
		fwd := lg.foot.z - z_thorax
		// 0 = straight ahead (+Z), pi/2 = lateral, pi = straight behind (-Z).
		lg.azimuth = math.atan2(lat, fwd)
	}
}

@(private = "file")
add_raised_leg_candidates :: proc(
	s: Creature_Shape,
	a: ^Arthropod_Analysis,
	used: []bool,
	z_thorax, z_coxa_min, z_coxa_max: f32,
	traced_left, traced_right: ^[dynamic]Leg_Rig,
) {
	margin := max(a.step * 1.5, min(a.half_w, a.h) * 0.03)
	z_lo := z_coxa_min - a.l * 0.18
	z_hi := max(z_coxa_max + a.l * 0.35, a.z_body_max + a.l * 0.15)
	min_pts := clamp(len(s.points) / 300, 3, 8)
	eps := max(a.step * 2.35, a.span * 0.023)

	for side in Rig_Side {
		cand := make([dynamic]int, 0, 128, context.temp_allocator)
		for pt, pi in s.points {
			if used[pi] {
				continue
			}
			on_side := side == .L ? (pt.x > a.mid + a.step) : (pt.x < a.mid - a.step)
			if !on_side || point_in_trunk(a, pt, margin) {
				continue
			}
			if pt.z < z_lo || pt.z > z_hi {
				continue
			}
			append(&cand, pi)
		}
		if len(cand) < min_pts {
			continue
		}
		groups := cluster_indices_3d(s.points, cand[:], a.lo, eps)
		for grp in groups {
			if len(grp) < min_pts {
				continue
			}
			if leg, ok := fit_leg_from_points(s, a, side, grp, false); ok {
				if rig_distance(leg.coxa, leg.foot) < max(a.step * 4.0, a.span * 0.08) {
					continue
				}
				leg.azimuth = math.atan2(abs(leg.foot.x - a.mid), leg.foot.z - z_thorax)
				target := side == .L ? traced_left : traced_right
				// Skip if too close in azimuth to an already traced grounded leg.
				duplicate := false
				for ex in target^ {
					if abs(ex.azimuth - leg.azimuth) < 0.25 {
						duplicate = true
						break
					}
				}
				if !duplicate {
					append(target, leg)
				}
			}
		}
	}
}

@(private = "file")
mirror_leg :: proc(leg: Leg_Rig, side: Rig_Side, mid: f32) -> Leg_Rig {
	mirror_pt :: #force_inline proc(p: [3]f32, mid: f32) -> [3]f32 {
		return {2.0 * mid - p.x, p.y, p.z}
	}
	return Leg_Rig {
		side    = side,
		coxa    = mirror_pt(leg.coxa, mid),
		knee    = mirror_pt(leg.knee, mid),
		ankle   = mirror_pt(leg.ankle, mid),
		foot    = mirror_pt(leg.foot, mid),
		azimuth = leg.azimuth,
		score   = leg.score,
	}
}

@(private = "file")
reconcile_leg_pairs :: proc(
	s: Creature_Shape,
	a: ^Arthropod_Analysis,
	left_in, right_in: [dynamic]Leg_Rig,
	target_pairs: int,
	z_thorax, z_coxa_min, z_coxa_max: f32,
) -> (left_out, right_out: []Leg_Rig) {
	// Trim extra candidates by highest leg score, then sort front-to-back by azimuth.
	trim_and_sort :: proc(arr: [dynamic]Leg_Rig, limit: int) -> [dynamic]Leg_Rig {
		out := make([dynamic]Leg_Rig, 0, limit, context.temp_allocator)
		for item in arr {
			append(&out, item)
		}
		if len(out) > limit {
			slice.sort_by(out[:], proc(x, y: Leg_Rig) -> bool {
				return x.score > y.score
			})
			resize(&out, limit)
		}
		slice.sort_by(out[:], proc(x, y: Leg_Rig) -> bool {
			if abs(x.azimuth - y.azimuth) > 0.05 {
				return x.azimuth < y.azimuth
			}
			return x.coxa.z > y.coxa.z
		})
		return out
	}

	l_work := trim_and_sort(left_in, target_pairs)
	r_work := trim_and_sort(right_in, target_pairs)

	// Mirror unmatched legs across sagittal mid if one side has more detected legs.
	for len(l_work) < target_pairs && len(r_work) > len(l_work) {
		best_idx := -1
		best_gap: f32 = -1
		for r_leg, ri in r_work {
			min_diff := math.INF_F32
			for l_leg in l_work {
				min_diff = min(min_diff, abs(r_leg.azimuth - l_leg.azimuth))
			}
			if min_diff > best_gap {
				best_gap = min_diff
				best_idx = ri
			}
		}
		if best_idx < 0 || best_gap < 0.20 {
			break
		}
		append(&l_work, mirror_leg(r_work[best_idx], .L, a.mid))
	}
	for len(r_work) < target_pairs && len(l_work) > len(r_work) {
		best_idx := -1
		best_gap: f32 = -1
		for l_leg, li in l_work {
			min_diff := math.INF_F32
			for r_leg in r_work {
				min_diff = min(min_diff, abs(l_leg.azimuth - r_leg.azimuth))
			}
			if min_diff > best_gap {
				best_gap = min_diff
				best_idx = li
			}
		}
		if best_idx < 0 || best_gap < 0.20 {
			break
		}
		append(&r_work, mirror_leg(l_work[best_idx], .R, a.mid))
	}

	// Synthesize any remaining missing pairs using measured creature proportions.
	if len(l_work) < target_pairs || len(r_work) < target_pairs {
		// Measure average leg radius, knee elevation, and splay from detected legs.
		avg_reach := a.half_w * 0.78
		avg_knee_y := a.lo.y + a.h * 0.65
		avg_foot_y := a.lo.y
		avg_coxa_y := a.lo.y + a.h * 0.35
		if a.has_any_body {
			sl_th := sample_body_slice(a, z_thorax)
			if sl_th.has_body {
				avg_coxa_y = sl_th.cy
			}
		}
		sample_cnt := len(l_work) + len(r_work)
		if sample_cnt > 0 {
			sum_reach, sum_ky, sum_fy, sum_cy: f32
			for lg in l_work {
				sum_reach += abs(lg.foot.x - a.mid)
				sum_ky += lg.knee.y
				sum_fy += lg.foot.y
				sum_cy += lg.coxa.y
			}
			for lg in r_work {
				sum_reach += abs(lg.foot.x - a.mid)
				sum_ky += lg.knee.y
				sum_fy += lg.foot.y
				sum_cy += lg.coxa.y
			}
			avg_reach = sum_reach / f32(sample_cnt)
			avg_knee_y = sum_ky / f32(sample_cnt)
			avg_foot_y = sum_fy / f32(sample_cnt)
			avg_coxa_y = sum_cy / f32(sample_cnt)
		}

		// Target canonical fan angles in [0.42..2.50] rad for 4 pairs or [0.55..2.35] for 3 pairs.
		ang_min: f32 = target_pairs == 4 ? 0.45 : 0.58
		ang_max: f32 = target_pairs == 4 ? 2.48 : 2.32
		coxa_span := max(z_coxa_max - z_coxa_min, a.l * 0.16)
		c_z0 := z_thorax + coxa_span * 0.5
		c_z1 := z_thorax - coxa_span * 0.5

		fill_side :: proc(
			s: Creature_Shape,
			a: ^Arthropod_Analysis,
			work: ^[dynamic]Leg_Rig,
			side: Rig_Side,
			target_pairs: int,
			z_thorax, c_z0, c_z1, ang_min, ang_max, avg_reach, avg_coxa_y, avg_knee_y, avg_foot_y: f32,
		) {
			sign: f32 = side == .L ? 1.0 : -1.0
			for slot in 0 ..< target_pairs {
				if len(work^) >= target_pairs {
					break
				}
				f := target_pairs > 1 ? f32(slot) / f32(target_pairs - 1) : 0.5
				ang := ang_min + (ang_max - ang_min) * f
				// Check if an existing leg already covers this angular slot.
				covered := false
				for ex in work^ {
					if abs(ex.azimuth - ang) < 0.32 {
						covered = true
						break
					}
				}
				if covered {
					continue
				}
				cz := c_z0 + (c_z1 - c_z0) * f
				sl := sample_body_slice(a, cz)
				rx := sl.has_body ? max(sl.rx * 0.90, a.step) : a.half_w * 0.18
				coxa := [3]f32{a.mid + sign * rx, sl.has_body ? sl.cy : avg_coxa_y, cz}
				dir_x := math.sin(ang) * sign
				dir_z := math.cos(ang)
				foot := [3]f32 {
					rig_clamp(a.mid + dir_x * avg_reach, a.lo.x, a.hi.x),
					avg_foot_y,
					rig_clamp(z_thorax + dir_z * avg_reach, a.lo.z, a.hi.z),
				}
				// Snap foot/knee gently toward nearest surface point if one lies nearby.
				best_f_pt := foot
				best_fd_sq := (a.span * 0.14) * (a.span * 0.14)
				for pt in s.points {
					if (side == .L && pt.x <= a.mid) || (side == .R && pt.x >= a.mid) {
						continue
					}
					d_sq := rig_distance_sq(pt, foot)
					if d_sq < best_fd_sq {
						best_fd_sq = d_sq
						best_f_pt = pt
					}
				}
				foot = best_f_pt
				knee := [3]f32 {
					rig_lerp(coxa, foot, 0.52).x,
					avg_knee_y,
					rig_lerp(coxa, foot, 0.52).z,
				}
				ankle := rig_lerp(knee, foot, 0.78)
				append(work, Leg_Rig {
					side    = side,
					coxa    = coxa,
					knee    = knee,
					ankle   = ankle,
					foot    = foot,
					azimuth = ang,
				})
			}
		}

		fill_side(s, a, &l_work, .L, target_pairs, z_thorax, c_z0, c_z1, ang_min, ang_max, avg_reach, avg_coxa_y, avg_knee_y, avg_foot_y)
		fill_side(s, a, &r_work, .R, target_pairs, z_thorax, c_z0, c_z1, ang_min, ang_max, avg_reach, avg_coxa_y, avg_knee_y, avg_foot_y)
	}

	l_final := trim_and_sort(l_work, target_pairs)
	r_final := trim_and_sort(r_work, target_pairs)
	return l_final[:], r_final[:]
}

@(private = "file")
Body_Rig :: struct {
	root:          [3]f32,
	abdomen:       [3]f32,
	abdomen_1:     [3]f32,
	abdomen_end:   [3]f32,
	has_abdomen_1: bool,
	thorax:        [3]f32,
	head:          [3]f32,
	head_end:      [3]f32,
}

@(private = "file")
measure_body_rig :: proc(
	s: Creature_Shape,
	a: ^Arthropod_Analysis,
	kind: Creature_Kind,
	z_thorax, z_coxa_min, z_coxa_max: f32,
) -> Body_Rig {
	dz := a.l / f32(ARTHROPOD_SLICES)
	z_bmin := a.has_any_body ? a.z_body_min : a.lo.z + a.l * 0.10
	z_bmax := a.has_any_body ? a.z_body_max : a.hi.z - a.l * 0.10
	body_len := max(z_bmax - z_bmin, a.l * 0.25)

	// Locate waist pinch (pedicel) behind the leg-bearing thorax.
	waist_lo := z_bmin + body_len * 0.15
	waist_hi := min(z_bmax - body_len * 0.15, z_coxa_min + body_len * 0.04)
	z_root := z_coxa_min - body_len * 0.05
	if waist_hi > waist_lo {
		best_area := math.INF_F32
		found_waist := false
		for zi in 0 ..< ARTHROPOD_SLICES {
			sl := a.slices[zi]
			if !sl.has_body {
				continue
			}
			zc := a.lo.z + (f32(zi) + 0.5) * dz
			if zc >= waist_lo && zc <= waist_hi && sl.area < best_area {
				best_area = sl.area
				z_root = zc
				found_waist = true
			}
		}
		if !found_waist {
			z_root = rig_clamp(z_coxa_min, waist_lo, waist_hi)
		}
	}
	z_root = rig_clamp(z_root, z_bmin + body_len * 0.12, z_thorax - max(a.step, body_len * 0.05))

	// Abdomen: rear peak behind z_root down to z_bmin.
	z_abd_end := z_bmin + min(dz * 0.5, body_len * 0.03)
	z_abd := (z_root + z_abd_end) * 0.5
	max_abd_area: f32 = -1
	for zi in 0 ..< ARTHROPOD_SLICES {
		sl := a.slices[zi]
		if !sl.has_body {
			continue
		}
		zc := a.lo.z + (f32(zi) + 0.5) * dz
		if zc >= z_abd_end && zc <= z_root - max(a.step, body_len * 0.03) {
			if sl.area > max_abd_area {
				max_abd_area = sl.area
				z_abd = zc
			}
		}
	}
	abd_span := z_root - z_abd_end
	abd_sl := sample_body_slice(a, z_abd)
	abd_rad := abd_sl.has_body ? max(abd_sl.rx, (abd_sl.y_hi - abd_sl.y_lo) * 0.5) : a.half_w * 0.18
	has_abd1 := abd_span > max(abd_rad * 1.9, a.step * 6.0)
	z_abd0 := has_abd1 ? rig_lerp({0, 0, z_root}, {0, 0, z_abd_end}, 0.34).z : z_abd
	z_abd1 := rig_lerp({0, 0, z_root}, {0, 0, z_abd_end}, 0.68).z

	// Thorax: center of leg attachments, ahead of root.
	z_th := max(z_thorax, z_root + max(a.step, body_len * 0.06))
	z_th = min(z_th, z_bmax - max(a.step * 2.0, body_len * 0.10))

	// Head: for insects, search for neck pinch ahead of coxa_z_max then head peak.
	z_head_end := z_bmax - min(dz * 0.5, body_len * 0.03)
	z_head := rig_lerp({0, 0, z_th}, {0, 0, z_head_end}, 0.58).z
	if kind == .Insect {
		neck_lo := max(z_th + body_len * 0.04, z_coxa_max - body_len * 0.02)
		neck_hi := z_head_end - body_len * 0.08
		if neck_hi > neck_lo {
			z_neck := neck_lo
			neck_area := math.INF_F32
			for zi in 0 ..< ARTHROPOD_SLICES {
				sl := a.slices[zi]
				if !sl.has_body {
					continue
				}
				zc := a.lo.z + (f32(zi) + 0.5) * dz
				if zc >= neck_lo && zc <= neck_hi && sl.area < neck_area {
					neck_area = sl.area
					z_neck = zc
				}
			}
			head_peak_area: f32 = -1
			for zi in 0 ..< ARTHROPOD_SLICES {
				sl := a.slices[zi]
				if !sl.has_body {
					continue
				}
				zc := a.lo.z + (f32(zi) + 0.5) * dz
				if zc > z_neck && zc <= z_head_end && sl.area > head_peak_area {
					head_peak_area = sl.area
					z_head = zc
				}
			}
		}
	}
	z_head = rig_clamp(z_head, z_th + max(a.step, body_len * 0.05), z_head_end - max(a.step, body_len * 0.03))

	body_pt :: proc(s: Creature_Shape, a: ^Arthropod_Analysis, z: f32) -> [3]f32 {
		sl := sample_body_slice(a, z)
		if sl.has_body {
			return {a.mid, sl.cy, z}
		}
		// Nearest surface points near (mid, z) as fallback.
		sum_y: f32 = 0
		cnt := 0
		tol := max(a.step * 2.5, a.l * 0.04)
		for pt in s.points {
			if abs(pt.z - z) <= tol && abs(pt.x - a.mid) <= a.half_w * 0.25 {
				sum_y += pt.y
				cnt += 1
			}
		}
		cy := cnt > 0 ? sum_y / f32(cnt) : a.lo.y + a.h * 0.45
		return {a.mid, cy, z}
	}

	return Body_Rig {
		root          = body_pt(s, a, z_root),
		abdomen       = body_pt(s, a, z_abd0),
		abdomen_1     = body_pt(s, a, z_abd1),
		abdomen_end   = body_pt(s, a, z_abd_end),
		has_abdomen_1 = has_abd1,
		thorax        = body_pt(s, a, z_th),
		head          = body_pt(s, a, z_head),
		head_end      = body_pt(s, a, z_head_end),
	}
}

@(private = "file")
detect_antennae :: proc(
	s: Creature_Shape,
	a: ^Arthropod_Analysis,
	used: []bool,
	head, head_end: [3]f32,
) -> (ok: bool, ant_l, ant_r: [3][3]f32) {
	body_len := max(a.z_body_max - a.z_body_min, a.l * 0.25)
	head_sl := sample_body_slice(a, head.z)
	head_ry := head_sl.has_body ? max((head_sl.y_hi - head_sl.y_lo) * 0.5, a.h * 0.08) : a.h * 0.12
	margin := max(a.step * 1.4, min(a.half_w, a.h) * 0.025)

	z_min := head.z - body_len * 0.08
	y_min := max(a.lo.y + a.h * 0.24, head.y - head_ry * 0.15)
	min_len := max(body_len * 0.10, max(a.h * 0.14, a.step * 4.0))
	eps := max(a.step * 2.35, a.span * 0.023)
	min_pts := clamp(len(s.points) / 350, 2, 6)

	Antenna_Cand :: struct {
		base, mid, tip: [3]f32,
		length:         f32,
	}

	best_side :: proc(
		s: Creature_Shape,
		a: ^Arthropod_Analysis,
		used: []bool,
		side: Rig_Side,
		head, head_end: [3]f32,
		z_min, y_min, margin, eps, min_len, body_len: f32,
		min_pts: int,
	) -> (cand: Antenna_Cand, found: bool) {
		pts := make([dynamic]int, 0, 64, context.temp_allocator)
		for pt, pi in s.points {
			if used[pi] {
				continue
			}
			on_side := side == .L ? (pt.x > a.mid + a.step * 0.3) : (pt.x < a.mid - a.step * 0.3)
			if !on_side || pt.z < z_min || pt.y < y_min {
				continue
			}
			if point_in_trunk(a, pt, margin) {
				continue
			}
			append(&pts, pi)
		}
		if len(pts) < min_pts {
			return {}, false
		}
		groups := cluster_indices_3d(s.points, pts[:], a.lo, eps)
		best_len: f32 = 0
		for grp in groups {
			if len(grp) < min_pts {
				continue
			}
			// Base: closest point to anterior head segment; Tip: furthest point from head.
			base: [3]f32
			tip: [3]f32
			min_hd := math.INF_F32
			max_hd: f32 = -1
			for pi in grp {
				pt := s.points[pi]
				d_head := rig_distance(pt, rig_closest_on_segment(pt, head, head_end))
				if d_head < min_hd {
					min_hd = d_head
					base = pt
				}
				if d_head > max_hd {
					max_hd = d_head
					tip = pt
				}
			}
			if min_hd > max(body_len * 0.25, a.step * 6.0) {
				continue
			}
			ant_len := rig_distance(base, tip)
			if ant_len < min_len || tip.z < head.z {
				continue
			}
			// Find midpoint with strongest perpendicular curve offset along the shaft.
			mid_pt := rig_lerp(base, tip, 0.5)
			best_dev: f32 = 0
			for pi in grp {
				pt := s.points[pi]
				dev := rig_distance(pt, rig_closest_on_segment(pt, base, tip))
				if dev > best_dev {
					best_dev = dev
					mid_pt = pt
				}
			}
			if best_dev < a.step * 0.75 {
				mid_pt = rig_lerp(base, tip, 0.5)
			}
			if ant_len > best_len {
				best_len = ant_len
				cand = Antenna_Cand{base = base, mid = mid_pt, tip = tip, length = ant_len}
				found = true
			}
		}
		return cand, found
	}

	cl, ok_l := best_side(s, a, used, .L, head, head_end, z_min, y_min, margin, eps, min_len, body_len, min_pts)
	cr, ok_r := best_side(s, a, used, .R, head, head_end, z_min, y_min, margin, eps, min_len, body_len, min_pts)
	if !ok_l || !ok_r {
		return false, {}, {}
	}
	// Require bilateral symmetry so asymmetric stray spikes aren't mistaken for antennae.
	sym_tol := max(0.22 * a.span, a.step * 6.0)
	if abs(cl.tip.z - cr.tip.z) > sym_tol || abs(abs(cl.tip.x - a.mid) - abs(cr.tip.x - a.mid)) > sym_tol {
		return false, {}, {}
	}
	return true, {cl.base, cl.mid, cl.tip}, {cr.base, cr.mid, cr.tip}
}
