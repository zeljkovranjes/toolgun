// Vertebrate creature auto-rigging: geometry-sampled skeletons for
// quadrupeds, birds/bats, winged humanoids, and dragons using 3D clearance,
// low cross-sections, reach trajectories, and bilateral symmetry.
package domain

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:slice"

@(private = "file")
VERT_GRID_MAX :: 56

@(private = "file")
Vert_Grid :: struct {
	s:             Creature_Shape,
	ext:           [3]f32,
	span:          f32,
	cs:            f32,
	origin:        [3]f32,
	nx, ny, nz:    int,
	head:          []i32,
	next:          []i32,
	solid:         []bool,
	ext_air:       []bool,
	clearance:     []f32,
	max_clearance: f32,
	has_interior:  bool,
}

@(private = "file")
Vert_Slice :: struct {
	valid:  bool,
	y:      f32,
	cx, cz: f32,
	rx, rz: f32,
	gap:    bool,
	area:   f32,
}

@(private = "file")
Vert_Cluster :: struct {
	pts:      [dynamic]int,
	centroid: [3]f32,
	min_p:    [3]f32,
	max_p:    [3]f32,
}

@(private = "file")
Vert_Trunk :: struct {
	pelvis:     [3]f32,
	chest:      [3]f32,
	head:       [3]f32,
	head_r:     f32,
	torso_rx:   f32,
	torso_ry:   f32,
	belly_y:    f32,
	spine_pts:  [dynamic][3]f32,
	neck_pts:   [dynamic][3]f32,
	torso_mask: []bool,
	head_mask:  []bool,
}

@(private = "file")
Vert_Leg :: struct {
	upper:    [3]f32,
	lower:    [3]f32,
	hock:     [3]f32,
	has_hock: bool,
	paw:      [3]f32,
	toe:      [3]f32,
	has_toe:  bool,
	mask:     []bool,
}

@(private)
creature_vertebrate :: proc(s: Creature_Shape, kind: Creature_Kind) -> []Rig_Bone {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = context.allocator == context.temp_allocator)
	if len(s.points) < 12 {
		return nil
	}
	ext := s.hi - s.lo
	span := max(ext.x, ext.y, ext.z)
	if !rig_finite(ext) || !rig_finite_f(s.mid) || span < 1e-4 {
		return nil
	}

	g := vert_grid_build(s, ext, span)
	switch kind {
	case .Winged_Humanoid:
		return vert_rig_winged_humanoid(&g)
	case .Quadruped:
		return vert_rig_quadruped_or_dragon(&g, false)
	case .Dragon:
		return vert_rig_quadruped_or_dragon(&g, true)
	case .Bird:
		return vert_rig_bird(&g)
	case .None, .Auto, .Spider, .Insect, .Snake, .Generic, .Existing:
		return nil
	}
	return nil
}

@(private = "file")
vert_grid_build :: proc(s: Creature_Shape, ext: [3]f32, span: f32) -> Vert_Grid {
	cs := max(span / f32(VERT_GRID_MAX - 2), 1e-4)
	origin := s.lo - [3]f32{cs, cs, cs}
	nx := clamp(int(math.ceil(ext.x / cs)) + 3, 4, VERT_GRID_MAX + 2)
	ny := clamp(int(math.ceil(ext.y / cs)) + 3, 4, VERT_GRID_MAX + 2)
	nz := clamp(int(math.ceil(ext.z / cs)) + 3, 4, VERT_GRID_MAX + 2)
	total := nx * ny * nz

	head := make([]i32, total, context.temp_allocator)
	slice.fill(head, -1)
	next := make([]i32, len(s.points), context.temp_allocator)
	solid := make([]bool, total, context.temp_allocator)

	for p, i in s.points {
		ix := clamp(int((p.x - origin.x) / cs), 1, nx - 2)
		iy := clamp(int((p.y - origin.y) / cs), 1, ny - 2)
		iz := clamp(int((p.z - origin.z) / cs), 1, nz - 2)
		cell := ix + nx * (iy + ny * iz)
		next[i] = head[cell]
		head[cell] = i32(i)
		solid[cell] = true
	}

	// Exterior flood fill from padded boundary (0, 0, 0).
	ext_air := make([]bool, total, context.temp_allocator)
	queue := make([dynamic]int, 0, total / 4, context.temp_allocator)
	ext_air[0] = true
	append(&queue, 0)
	stride_y := nx
	stride_z := nx * ny
	for qh := 0; qh < len(queue); qh += 1 {
		c := queue[qh]
		iz := c / stride_z
		rem := c - iz * stride_z
		iy := rem / stride_y
		ix := rem - iy * stride_y
		if ix > 0 {
			nb := c - 1
			if !ext_air[nb] && !solid[nb] {
				ext_air[nb] = true
				append(&queue, nb)
			}
		}
		if ix + 1 < nx {
			nb := c + 1
			if !ext_air[nb] && !solid[nb] {
				ext_air[nb] = true
				append(&queue, nb)
			}
		}
		if iy > 0 {
			nb := c - stride_y
			if !ext_air[nb] && !solid[nb] {
				ext_air[nb] = true
				append(&queue, nb)
			}
		}
		if iy + 1 < ny {
			nb := c + stride_y
			if !ext_air[nb] && !solid[nb] {
				ext_air[nb] = true
				append(&queue, nb)
			}
		}
		if iz > 0 {
			nb := c - stride_z
			if !ext_air[nb] && !solid[nb] {
				ext_air[nb] = true
				append(&queue, nb)
			}
		}
		if iz + 1 < nz {
			nb := c + stride_z
			if !ext_air[nb] && !solid[nb] {
				ext_air[nb] = true
				append(&queue, nb)
			}
		}
	}

	// Two-pass 6-neighbor chamfer distance transform for interior clearance.
	clearance := make([]f32, total, context.temp_allocator)
	for c in 0 ..< total {
		if ext_air[c] {
			clearance[c] = 0
		} else if solid[c] {
			clearance[c] = 0.5 * cs
		} else {
			clearance[c] = 1e6
		}
	}
	for iz in 1 ..< nz - 1 {
		for iy in 1 ..< ny - 1 {
			base := nx * (iy + ny * iz)
			for ix in 1 ..< nx - 1 {
				c := base + ix
				if !ext_air[c] && !solid[c] {
					d := min(clearance[c - 1], clearance[c - stride_y], clearance[c - stride_z]) + cs
					if d < clearance[c] {
						clearance[c] = d
					}
				}
			}
		}
	}
	max_c: f32
	for iz := nz - 2; iz >= 1; iz -= 1 {
		for iy := ny - 2; iy >= 1; iy -= 1 {
			base := nx * (iy + ny * iz)
			for ix := nx - 2; ix >= 1; ix -= 1 {
				c := base + ix
				if !ext_air[c] && !solid[c] {
					d := min(clearance[c + 1], clearance[c + stride_y], clearance[c + stride_z]) + cs
					if d < clearance[c] {
						clearance[c] = d
					}
				}
				if clearance[c] > max_c {
					max_c = clearance[c]
				}
			}
		}
	}

	return Vert_Grid {
		s             = s,
		ext           = ext,
		span          = span,
		cs            = cs,
		origin        = origin,
		nx            = nx,
		ny            = ny,
		nz            = nz,
		head          = head,
		next          = next,
		solid         = solid,
		ext_air       = ext_air,
		clearance     = clearance,
		max_clearance = max_c,
		has_interior  = max_c >= 1.5 * cs,
	}
}

@(private = "file")
vert_cell_coords :: #force_inline proc(g: ^Vert_Grid, p: [3]f32) -> (ix, iy, iz: int) {
	ix = clamp(int((p.x - g.origin.x) / g.cs), 1, g.nx - 2)
	iy = clamp(int((p.y - g.origin.y) / g.cs), 1, g.ny - 2)
	iz = clamp(int((p.z - g.origin.z) / g.cs), 1, g.nz - 2)
	return
}

@(private = "file")
vert_clearance_at :: proc(g: ^Vert_Grid, p: [3]f32) -> f32 {
	ix, iy, iz := vert_cell_coords(g, p)
	best := g.clearance[ix + g.nx * (iy + g.ny * iz)]
	for dz in -1 ..= 1 {
		zz := clamp(iz + dz, 0, g.nz - 1)
		for dy in -1 ..= 1 {
			yy := clamp(iy + dy, 0, g.ny - 1)
			for dx in -1 ..= 1 {
				xx := clamp(ix + dx, 0, g.nx - 1)
				c := g.clearance[xx + g.nx * (yy + g.ny * zz)]
				if c > best {
					best = c
				}
			}
		}
	}
	return best
}

@(private = "file")
vert_cell_center :: #force_inline proc(g: ^Vert_Grid, ix, iy, iz: int) -> [3]f32 {
	return g.origin + [3]f32{(f32(ix) + 0.5) * g.cs, (f32(iy) + 0.5) * g.cs, (f32(iz) + 0.5) * g.cs}
}

// Snaps a point into the nearest high-clearance interior voxel (or nearest
// surface centroid for open shells) so joints do not float outside curved meshes.
@(private = "file")
vert_snap_inside :: proc(g: ^Vert_Grid, p: [3]f32, radius: f32, force_mid := false) -> [3]f32 {
	out := p
	if force_mid {
		out.x = g.s.mid
	}
	r_cells := clamp(int(math.ceil(radius / g.cs)), 1, 6)
	cx, cy, cz := vert_cell_coords(g, out)
	if g.has_interior {
		cur := g.clearance[cx + g.nx * (cy + g.ny * cz)]
		if cur >= 1.1 * g.cs {
			return out
		}
		best_score: f32 = -1e6
		best_pos := out
		for dz in -r_cells ..= r_cells {
			zz := cz + dz
			if zz < 1 || zz >= g.nz - 1 {
				continue
			}
			for dy in -r_cells ..= r_cells {
				yy := cy + dy
				if yy < 1 || yy >= g.ny - 1 {
					continue
				}
				for dx in -r_cells ..= r_cells {
					xx := cx + dx
					if xx < 1 || xx >= g.nx - 1 {
						continue
					}
					c := xx + g.nx * (yy + g.ny * zz)
					cl := g.clearance[c]
					if cl < 0.4 * g.cs {
						continue
					}
					pos := vert_cell_center(g, xx, yy, zz)
					d := rig_distance(pos, out)
					if d > radius {
						continue
					}
					score := cl - 0.35 * d
					if score > best_score {
						best_score = score
						best_pos = pos
					}
				}
			}
		}
		if best_score > -1e5 {
			if force_mid {
				best_pos.x = g.s.mid
			}
			return best_pos
		}
	}
	// Fallback for open shells: mean of nearby surface points.
	sum: [3]f32
	cnt := 0
	r_sq := radius * radius
	for dz in -r_cells ..= r_cells {
		zz := cz + dz
		if zz < 1 || zz >= g.nz - 1 {
			continue
		}
		for dy in -r_cells ..= r_cells {
			yy := cy + dy
			if yy < 1 || yy >= g.ny - 1 {
				continue
			}
			for dx in -r_cells ..= r_cells {
				xx := cx + dx
				if xx < 1 || xx >= g.nx - 1 {
					continue
				}
				for idx := g.head[xx + g.nx * (yy + g.ny * zz)]; idx >= 0; idx = g.next[idx] {
					q := g.s.points[idx]
					if rig_distance_sq(q, out) <= r_sq {
						sum += q
						cnt += 1
					}
				}
			}
		}
	}
	if cnt > 0 {
		res := sum / f32(cnt)
		if force_mid {
			res.x = g.s.mid
		}
		return res
	}
	return out
}

// Adds a bone only if it is finite and separated from its parent (unless root).
@(private = "file")
vert_add_bone :: proc(g: ^Vert_Grid, bones: ^[dynamic]Rig_Bone, name: string, parent: int, pos: [3]f32, min_dist: f32) -> int {
	p := pos
	if !rig_finite(p) {
		p = parent >= 0 ? bones[parent].position : g.s.lo + g.ext * 0.5
	}
	p = {
		rig_clamp(p.x, g.s.lo.x, g.s.hi.x),
		rig_clamp(p.y, g.s.lo.y, g.s.hi.y),
		rig_clamp(p.z, g.s.lo.z, g.s.hi.z),
	}
	if parent >= 0 {
		par := bones[parent].position
		d := rig_distance(p, par)
		if d < min_dist {
			dir := p - par
			if rig_length_sq(dir) < 1e-10 {
				dir = {0, 1, 0}
			} else {
				dir = rig_normalize(dir)
			}
			p = par + dir * min_dist
			p = {
				rig_clamp(p.x, g.s.lo.x, g.s.hi.x),
				rig_clamp(p.y, g.s.lo.y, g.s.hi.y),
				rig_clamp(p.z, g.s.lo.z, g.s.hi.z),
			}
		}
	}
	return creature_add(bones, name, parent, p)
}

// Connected components over a masked subset of points using grid radius-2 jump
// (handles small sub-mesh seams between parts).
@(private = "file")
vert_components :: proc(g: ^Vert_Grid, mask: []bool, jump_cells := 2) -> []Vert_Cluster {
	n := len(g.s.points)
	visited := make([]bool, n, context.temp_allocator)
	clusters := make([dynamic]Vert_Cluster, 0, 16, context.temp_allocator)
	queue := make([dynamic]int, 0, 256, context.temp_allocator)
	max_d := f32(jump_cells) * g.cs * 1.45
	max_d_sq := max_d * max_d

	for i in 0 ..< n {
		if !mask[i] || visited[i] {
			continue
		}
		clear(&queue)
		visited[i] = true
		append(&queue, i)
		pts := make([dynamic]int, 0, 64, context.temp_allocator)
		sum: [3]f32
		lo := g.s.points[i]
		hi := lo
		for qh := 0; qh < len(queue); qh += 1 {
			cur := queue[qh]
			cp := g.s.points[cur]
			append(&pts, cur)
			sum += cp
			lo = rig_vmin(lo, cp)
			hi = rig_vmax(hi, cp)
			cx, cy, cz := vert_cell_coords(g, cp)
			for dz in -jump_cells ..= jump_cells {
				zz := cz + dz
				if zz < 1 || zz >= g.nz - 1 {
					continue
				}
				for dy in -jump_cells ..= jump_cells {
					yy := cy + dy
					if yy < 1 || yy >= g.ny - 1 {
						continue
					}
					for dx in -jump_cells ..= jump_cells {
						xx := cx + dx
						if xx < 1 || xx >= g.nx - 1 {
							continue
						}
						for nb := g.head[xx + g.nx * (yy + g.ny * zz)]; nb >= 0; nb = g.next[nb] {
							if mask[nb] && !visited[nb] && rig_distance_sq(cp, g.s.points[nb]) <= max_d_sq {
								visited[nb] = true
								append(&queue, int(nb))
							}
						}
					}
				}
			}
		}
		append(&clusters, Vert_Cluster{
			pts      = pts,
			centroid = sum / f32(len(pts)),
			min_p    = lo,
			max_p    = hi,
		})
	}
	return clusters[:]
}

// Geodesic BFS distances over a masked subset of points from a set of seeds.
@(private = "file")
vert_geodesic :: proc(g: ^Vert_Grid, mask: []bool, seeds: []int, jump_cells := 2) -> (dist: []f32, max_dist: f32) {
	n := len(g.s.points)
	dist = make([]f32, n, context.temp_allocator)
	slice.fill(dist, -1)
	if len(seeds) == 0 {
		return
	}
	heap := rig_heap_make(max(64, n / 4), context.temp_allocator)
	for s_idx in seeds {
		if s_idx >= 0 && s_idx < n && mask[s_idx] && dist[s_idx] < 0 {
			dist[s_idx] = 0
			rig_heap_push(&heap, i32(s_idx), 0)
		}
	}
	max_d := f32(jump_cells) * g.cs * 1.45
	max_d_sq := max_d * max_d

	for heap.count > 0 {
		node, d := rig_heap_pop(&heap)
		cur := int(node)
		if d > dist[cur] + 1e-6 {
			continue
		}
		if d > max_dist {
			max_dist = d
		}
		cp := g.s.points[cur]
		cx, cy, cz := vert_cell_coords(g, cp)
		for dz in -jump_cells ..= jump_cells {
			zz := cz + dz
			if zz < 1 || zz >= g.nz - 1 {
				continue
			}
			for dy in -jump_cells ..= jump_cells {
				yy := cy + dy
				if yy < 1 || yy >= g.ny - 1 {
					continue
				}
				for dx in -jump_cells ..= jump_cells {
					xx := cx + dx
					if xx < 1 || xx >= g.nx - 1 {
						continue
					}
					for nb := g.head[xx + g.nx * (yy + g.ny * zz)]; nb >= 0; nb = g.next[nb] {
						if !mask[nb] {
							continue
						}
						d_sq := rig_distance_sq(cp, g.s.points[nb])
						if d_sq > max_d_sq {
							continue
						}
						nd := d + math.sqrt(d_sq)
						if dist[nb] < 0 || nd < dist[nb] {
							dist[nb] = nd
							rig_heap_push(&heap, nb, nd)
						}
					}
				}
			}
		}
	}
	return
}

// Samples a curve of centroids along geodesic rings from 0..max_dist.
@(private = "file")
vert_geodesic_profile :: proc(g: ^Vert_Grid, mask: []bool, dist: []f32, max_dist: f32, bins: int, spar_bias: bool) -> (centers: [][3]f32, radii: []f32, counts: []int) {
	centers = make([][3]f32, bins, context.temp_allocator)
	radii = make([]f32, bins, context.temp_allocator)
	counts = make([]int, bins, context.temp_allocator)
	if max_dist <= 1e-5 || bins <= 0 {
		return
	}
	weights := make([]f32, bins, context.temp_allocator)
	bin_lo := make([][3]f32, bins, context.temp_allocator)
	bin_hi := make([][3]f32, bins, context.temp_allocator)
	for b in 0 ..< bins {
		bin_lo[b] = {math.INF_F32, math.INF_F32, math.INF_F32}
		bin_hi[b] = -bin_lo[b]
	}

	// Pass 1: find bounds per bin.
	for p, i in g.s.points {
		if !mask[i] || dist[i] < 0 {
			continue
		}
		b := clamp(int((dist[i] / max_dist) * f32(bins)), 0, bins - 1)
		bin_lo[b] = rig_vmin(bin_lo[b], p)
		bin_hi[b] = rig_vmax(bin_hi[b], p)
		counts[b] += 1
	}

	// Pass 2: weighted centroid (clearance-weighted, and optionally upper/leading biased for wings).
	for p, i in g.s.points {
		if !mask[i] || dist[i] < 0 {
			continue
		}
		b := clamp(int((dist[i] / max_dist) * f32(bins)), 0, bins - 1)
		w: f32 = 1
		if g.has_interior {
			cl := vert_clearance_at(g, p)
			w = max(cl / max(g.cs, 1e-4), 0.25)
		}
		if spar_bias {
			// Bias toward upper/forward leading ridge of wings so joints avoid trailing membranes.
			yh := max(bin_hi[b].y - bin_lo[b].y, 1e-4)
			zh := max(bin_hi[b].z - bin_lo[b].z, 1e-4)
			fy := (p.y - bin_lo[b].y) / yh
			fz := (p.z - bin_lo[b].z) / zh
			w *= 0.4 + 0.8 * fy + 0.5 * fz
		}
		centers[b] += p * w
		weights[b] += w
	}

	for b in 0 ..< bins {
		if weights[b] > 0 {
			centers[b] /= weights[b]
			ext := bin_hi[b] - bin_lo[b]
			radii[b] = 0.5 * max(ext.x, ext.y, ext.z)
		}
	}
	// Fill empty intermediate bins by linear interpolation.
	last_valid := -1
	for b in 0 ..< bins {
		if counts[b] > 0 {
			if last_valid >= 0 && b - last_valid > 1 {
				for k := last_valid + 1; k < b; k += 1 {
					t := f32(k - last_valid) / f32(b - last_valid)
					centers[k] = rig_lerp(centers[last_valid], centers[b], t)
					radii[k] = math.lerp(radii[last_valid], radii[b], t)
				}
			}
			last_valid = b
		}
	}
	return
}

// Interpolates a point along a geodesic profile at normalized t in [0, 1].
@(private = "file")
vert_sample_profile :: proc(centers: [][3]f32, counts: []int, t: f32) -> ([3]f32, bool) {
	first, last := -1, -1
	for c, i in counts {
		if c > 0 {
			if first < 0 {
				first = i
			}
			last = i
		}
	}
	if first < 0 {
		return {}, false
	}
	if first == last {
		return centers[first], true
	}
	pos := rig_clamp(t, 0, 1) * f32(last - first) + f32(first)
	i0 := clamp(int(math.floor(pos)), first, last)
	i1 := min(i0 + 1, last)
	f := pos - f32(i0)
	return rig_lerp(centers[i0], centers[i1], f), true
}

// Marks points belonging to a wing/leg/tail cluster inside a global mask.
@(private = "file")
vert_mark_cluster :: proc(mask: []bool, c: Vert_Cluster) {
	for idx in c.pts {
		mask[idx] = true
	}
}

// Finds nearest point indices in `mask` to a target point.
@(private = "file")
vert_nearest_seeds :: proc(g: ^Vert_Grid, mask: []bool, target: [3]f32, max_count: int) -> []int {
	Cand :: struct {
		idx: int,
		d2:  f32,
	}
	cands := make([dynamic]Cand, 0, 32, context.temp_allocator)
	for p, i in g.s.points {
		if mask[i] {
			append(&cands, Cand{i, rig_distance_sq(p, target)})
		}
	}
	if len(cands) == 0 {
		return nil
	}
	slice.sort_by(cands[:], proc(a, b: Cand) -> bool {return a.d2 < b.d2})
	k := min(max_count, len(cands))
	out := make([]int, k, context.temp_allocator)
	for i in 0 ..< k {
		out[i] = cands[i].idx
	}
	return out
}

// ---- Optional Tail & Ears (shared) --------------------------------------------

@(private = "file")
vert_emit_tail :: proc(g: ^Vert_Grid, bones: ^[dynamic]Rig_Bone, pelvis_idx: int, pelvis_pos: [3]f32, torso_len, torso_rx, min_dist: f32, excluded: []bool) {
	// On a vertical trunk a rear-surface search can climb all the way
	// up the back to the horns. Follow the taper below the hips instead.
	if g.ext.x > .68*g.ext.z && g.ext.y > .8*g.ext.z && creature_support(g.s).pairs < 2 {
		low := g.s.hi.y
		for p in g.s.points {
			if abs(p.x-g.s.mid) < .35*torso_rx && p.z < pelvis_pos.z {
				low = min(low, p.y)
			}
		}
		drop := pelvis_pos.y-low
		if drop < 3*g.cs {
			return
		}
		points: [5][3]f32
		for &joint, k in points {
			y := pelvis_pos.y-drop*(.2+.18*f32(k))
			lo, hi := g.s.hi.z, g.s.lo.z
			for p in g.s.points {
				if abs(p.y-y) < max(.09*drop,g.cs) && abs(p.x-g.s.mid) < .35*torso_rx {
					lo, hi = min(lo,p.z), max(hi,p.z)
				}
			}
			if hi < lo {
				return
			}
			// A broad section still straddling the body is belly, not tail.
			if k >= 3 && (hi-lo > 1.5*torso_rx || (hi+lo)*.5 >= pelvis_pos.z) {
				return
			}
			joint = {g.s.mid, y, (hi+lo)*.5}
		}
		parent := pelvis_idx
		for pt, k in points {
			parent = vert_add_bone(g,bones,fmt.tprintf("tail_%02d",k+1),parent,pt,min_dist)
		}
		return
	}
	n := len(g.s.points)
	tail_mask := make([]bool, n, context.temp_allocator)
	cand_count := 0
	// Tail candidates lie near midline behind pelvis (or curling upward behind pelvis),
	// excluding torso/legs/wings/head.
	for p, i in g.s.points {
		if excluded[i] {
			continue
		}
		if p.z < pelvis_pos.z + 0.08 * torso_len && abs(p.x - g.s.mid) < max(0.75 * torso_rx, 0.14 * torso_len) {
			tail_mask[i] = true
			cand_count += 1
		}
	}
	if cand_count < 10 {
		return
	}
	// Pick connected component nearest to rear of pelvis.
	clusters := vert_components(g, tail_mask, 2)
	if len(clusters) == 0 {
		return
	}
	root_target := pelvis_pos - [3]f32{0, 0, 0.3 * torso_rx}
	best_ci := -1
	best_score: f32 = -1e6
	for c, ci in clusters {
		if len(c.pts) < 8 {
			continue
		}
		// Must stay primarily behind pelvis and reach backward.
		if c.centroid.z > pelvis_pos.z + 0.04 * torso_len {
			continue
		}
		d_root := math.INF_F32
		for idx in c.pts {
			d := rig_distance(g.s.points[idx], root_target)
			if d < d_root {
				d_root = d
			}
		}
		if d_root > max(0.55 * torso_len, 2.5 * torso_rx) {
			continue
		}
		ext_c := c.max_p - c.min_p
		reach := rig_length(ext_c)
		if reach < 0.14 * torso_len {
			continue
		}
		// Prefer longer posterior appendage starting closest to pelvis.
		score := reach - 1.5 * d_root
		if score > best_score {
			best_score = score
			best_ci = ci
		}
	}
	if best_ci < 0 {
		return
	}
	comp_mask := make([]bool, n, context.temp_allocator)
	vert_mark_cluster(comp_mask, clusters[best_ci])
	seeds := vert_nearest_seeds(g, comp_mask, root_target, 4)
	dist, max_dist := vert_geodesic(g, comp_mask, seeds, 2)
	if max_dist < max(0.14 * torso_len, 2.2 * min_dist) {
		return
	}
	bins := clamp(int(math.ceil(max_dist / max(g.cs * 1.5, 1e-4))), 10, 32)
	centers, _, counts := vert_geodesic_profile(g, comp_mask, dist, max_dist, bins, false)

	// Decide joint count by tail length relative to torso length.
	seg_len := max(0.24 * torso_len, min_dist * 1.6)
	k := clamp(int(math.round(max_dist / seg_len)), 2, 6)
	parent := pelvis_idx
	for j in 0 ..< k {
		t := k == 1 ? f32(0.5) : 0.12 + 0.82 * f32(j) / f32(k - 1)
		pt, ok := vert_sample_profile(centers, counts, t)
		if !ok {
			break
		}
		pt = vert_snap_inside(g, pt, g.cs * 2.5, false)
		name := fmt.tprintf("tail_%02d", j + 1)
		parent = vert_add_bone(g, bones, name, parent, pt, min_dist)
	}
}

@(private = "file")
vert_emit_ears :: proc(g: ^Vert_Grid, bones: ^[dynamic]Rig_Bone, head_idx: int, head_pos: [3]f32, head_r, min_dist: f32, excluded: []bool) {
	if head_r < 2.0 * g.cs {
		return
	}
	n := len(g.s.points)
	ear_mask := [2][]bool{
		make([]bool, n, context.temp_allocator),
		make([]bool, n, context.temp_allocator),
	}
	counts: [2]int
	for p, i in g.s.points {
		if excluded[i] {
			continue
		}
		d := rig_distance(p, head_pos)
		if d > 2.6 * head_r || d < 0.72 * head_r {
			continue
		}
		dx := p.x - g.s.mid
		if abs(dx) < 0.28 * head_r {
			continue
		}
		// Upper or lateral-upper ear lobes above head center (or wide floppy ears beside skull).
		if p.y > head_pos.y + 0.35 * head_r || (abs(dx) > 0.88 * head_r && p.y > head_pos.y - 0.55 * head_r && p.z < head_pos.z + 0.55 * head_r) {
			side := dx > 0 ? 0 : 1
			ear_mask[side][i] = true
			counts[side] += 1
		}
	}
	if counts[0] < 4 || counts[1] < 4 {
		return
	}

	Ear_Info :: struct {
		ok:   bool,
		base: [3]f32,
		tip:  [3]f32,
		len:  f32,
	}
	ears: [2]Ear_Info
	for side in 0 ..< 2 {
		clusters := vert_components(g, ear_mask[side], 2)
		best_ci := -1
		best_reach: f32
		for c, ci in clusters {
			if len(c.pts) < 4 {
				continue
			}
			// Find base (closest to head_pos) and tip (farthest from head_pos).
			near_d := math.INF_F32
			far_d: f32
			near_p, far_p := c.centroid, c.centroid
			for idx in c.pts {
				q := g.s.points[idx]
				dq := rig_distance(q, head_pos)
				if dq < near_d {
					near_d = dq
					near_p = q
				}
				if dq > far_d {
					far_d = dq
					far_p = q
				}
			}
			ear_l := rig_distance(near_p, far_p)
			if ear_l >= 0.32 * head_r && ear_l > best_reach {
				best_reach = ear_l
				best_ci = ci
				ears[side] = {true, rig_lerp(near_p, far_p, 0.25), rig_lerp(near_p, far_p, 0.85), ear_l}
			}
		}
		if best_ci < 0 {
			return
		}
	}

	// Verify bilateral symmetry of the two ear candidates.
	if !ears[0].ok || !ears[1].ok {
		return
	}
	max_el := max(ears[0].len, ears[1].len)
	if abs(ears[0].len - ears[1].len) > 0.55 * max_el || abs(ears[0].tip.y - ears[1].tip.y) > 0.65 * head_r {
		return
	}

	two_segs := 0.5 * (ears[0].len + ears[1].len) >= 0.72 * head_r && 0.5 * (ears[0].len + ears[1].len) >= 2.2 * min_dist
	suffixes := [2]string{"L", "R"}
	for side in 0 ..< 2 {
		e := ears[side]
		p0 := vert_snap_inside(g, e.base, g.cs * 1.8, false)
		idx1 := vert_add_bone(g, bones, fmt.tprintf("ear_01_%s", suffixes[side]), head_idx, p0, min_dist)
		if two_segs {
			p1 := vert_snap_inside(g, e.tip, g.cs * 1.8, false)
			vert_add_bone(g, bones, fmt.tprintf("ear_02_%s", suffixes[side]), idx1, p1, min_dist)
		}
	}
}

// ---- Wing Extraction (shared across Bird, Winged_Humanoid, Dragon) ----------

@(private = "file")
vert_emit_wings :: proc(g: ^Vert_Grid, bones: ^[dynamic]Rig_Bone, chest_idx: int, chest_pos: [3]f32, torso_rx, torso_len, min_dist: f32, wing_mask: [2][]bool, folded_fallback: bool) {
	suffixes := [2]string{"L", "R"}
	n := len(g.s.points)

	Wing_Geom :: struct {
		ok:       bool,
		joints:   [4][3]f32,
		count:    int,
		max_dist: f32,
	}
	wings: [2]Wing_Geom

	for side in 0 ..< 2 {
		sx: f32 = side == 0 ? 1 : -1
		clusters := vert_components(g, wing_mask[side], 2)
		best_ci := -1
		best_score: f32 = -1e6
		for c, ci in clusters {
			if len(c.pts) < 8 {
				continue
			}
			reach := max(abs(c.max_p.x - g.s.mid), abs(c.min_p.x - g.s.mid))
			ext_c := c.max_p - c.min_p
			span_c := rig_length(ext_c)
			// Closest point to chest shoulder.
			root_ref := chest_pos + [3]f32{sx * 0.7 * torso_rx, 0, 0}
			d_chest := math.INF_F32
			for idx in c.pts {
				d := rig_distance(g.s.points[idx], root_ref)
				if d < d_chest {
					d_chest = d
				}
			}
			// A detached membrane can start beyond a round body or a
			// large ear. Prefer real lateral reach over a long flank.
			score := span_c + 4 * reach - 0.55 * d_chest
			if span_c >= max(0.22 * torso_len, 2.5 * min_dist) && score > best_score {
				best_score = score
				best_ci = ci
			}
		}
		if best_ci < 0 {
			continue
		}
		comp_mask := make([]bool, n, context.temp_allocator)
		vert_mark_cluster(comp_mask, clusters[best_ci])
		root_ref := chest_pos + [3]f32{sx * 0.65 * torso_rx, 0.05 * torso_len, -0.05 * torso_len}
		seeds := vert_nearest_seeds(g, comp_mask, root_ref, 5)
		dist, max_d := vert_geodesic(g, comp_mask, seeds, 2)
		if max_d < 3.0 * min_dist {
			continue
		}
		bins := clamp(int(math.ceil(max_d / max(g.cs * 1.3, 1e-4))), 14, 36)
		centers, _, counts := vert_geodesic_profile(g, comp_mask, dist, max_d, bins, true)

		p_root, ok0 := vert_sample_profile(centers, counts, 0.05)
		p_tip, ok3 := vert_sample_profile(centers, counts, 0.94)
		if !ok0 || !ok3 {
			continue
		}

		// Surface distance can end at the trailing edge of a membrane
		// instead of its tip. Trace the longest spar outwards in that case.
		if (sx*(p_tip.x-g.s.mid) < .36*g.ext.x || p_tip.y < chest_pos.y-.3*g.ext.y) && g.ext.x > 4*torso_rx {
			variants: [4][3]f32
			for &joint, k in variants {
				x := math.lerp(torso_rx,.48*g.ext.x,f32(k)/3)
				total: f32
				for p, i in g.s.points {
					if !wing_mask[side][i] || abs(sx*(p.x-g.s.mid)-x) > .04*g.ext.x {
						continue
					}
					w := 1 / (1 + abs(p.y-chest_pos.y)/max(g.cs, .1*g.ext.y))
					joint += p*w
					total += w
				}
				if total > 0 {
					joint /= total
				} else {
					joint = chest_pos + [3]f32{sx*x, 0, 0}
				}
			}
			wings[side] = {true, variants, 4, max_d}
			continue
		}

		// Detect wrist/elbow peak curvature or highest Y point in t in [0.22, 0.56].
		best_t2: f32 = 0.36
		best_bend: f32 = -1
		for k in 0 ..= 12 {
			t := 0.22 + 0.34 * f32(k) / 12.0
			pt, ok := vert_sample_profile(centers, counts, t)
			if !ok {
				continue
			}
			chord := rig_lerp(p_root, p_tip, t)
			bend := rig_distance(pt, chord) + 0.35 * max(0, pt.y - chord.y)
			if bend > best_bend {
				best_bend = bend
				best_t2 = t
			}
		}
		p_mid1, ok1 := vert_sample_profile(centers, counts, best_t2)
		if !ok1 {
			p_mid1 = rig_lerp(p_root, p_tip, 0.36)
		}

		p_root = vert_snap_inside(g, p_root, g.cs * 2.5, false)
		p_mid1 = vert_snap_inside(g, p_mid1, g.cs * 2.5, false)
		p_tip = vert_snap_inside(g, p_tip, g.cs * 2.0, false)

		if max_d >= max(0.50 * torso_len, 4.0 * min_dist) {
			t3 := rig_clamp(best_t2 + 0.52 * (0.94 - best_t2), min(best_t2 + 0.14, 0.80), 0.80)
			p_mid2, ok2 := vert_sample_profile(centers, counts, t3)
			if !ok2 {
				p_mid2 = rig_lerp(p_mid1, p_tip, 0.5)
			}
			p_mid2 = vert_snap_inside(g, p_mid2, g.cs * 2.5, false)
			wings[side] = {true, {p_root, p_mid1, p_mid2, p_tip}, 4, max_d}
		} else {
			wings[side] = {true, {p_root, p_mid1, p_tip, {}}, 3, max_d}
		}
	}

	// Mirror missing side only if one side succeeded strongly.
	if wings[0].ok && !wings[1].ok {
		wings[1] = wings[0]
		for k in 0 ..< wings[1].count {
			wings[1].joints[k].x = 2 * g.s.mid - wings[1].joints[k].x
			wings[1].joints[k] = vert_snap_inside(g, wings[1].joints[k], g.cs * 2.5, false)
		}
	} else if wings[1].ok && !wings[0].ok {
		wings[0] = wings[1]
		for k in 0 ..< wings[0].count {
			wings[0].joints[k].x = 2 * g.s.mid - wings[0].joints[k].x
			wings[0].joints[k] = vert_snap_inside(g, wings[0].joints[k], g.cs * 2.5, false)
		}
	}

	// Fallback for folded wings tucked closely to torso sides on Bird/Dragon.
	if !wings[0].ok && !wings[1].ok && folded_fallback {
		for side in 0 ..< 2 {
			sx: f32 = side == 0 ? 1 : -1
			p0 := vert_snap_inside(g, chest_pos + [3]f32{sx * 0.75 * torso_rx, 0.05 * torso_len, -0.05 * torso_len}, g.cs * 3.0, false)
			p1 := vert_snap_inside(g, chest_pos + [3]f32{sx * 1.05 * torso_rx, 0.02 * torso_len, -0.35 * torso_len}, g.cs * 3.0, false)
			p2 := vert_snap_inside(g, chest_pos + [3]f32{sx * 0.85 * torso_rx, -0.10 * torso_len, -0.70 * torso_len}, g.cs * 3.0, false)
			wings[side] = {true, {p0, p1, p2, {}}, 3, torso_len * 0.7}
		}
	}

	for side in 0 ..< 2 {
		w := wings[side]
		if !w.ok {
			continue
		}
		// The shoulder is inside the body, not on the first free bit
		// of membrane. The latter can be a long way down the span.
		reach := abs(w.joints[w.count-1].x-g.s.mid)
		offset := min(.72*torso_rx, .30*reach)
		if offset > 0 && abs(w.joints[0].x-g.s.mid) > offset {
			root := rig_lerp(chest_pos,w.joints[0],offset/abs(w.joints[0].x-g.s.mid))
			root.z = min(root.z, chest_pos.z - .25*offset)
			w.joints[0] = root
		}
		parent := chest_idx
		for k in 0 ..< w.count {
			name := k == w.count - 1 ? fmt.tprintf("wingtip_%s", suffixes[side]) : fmt.tprintf("wing_%02d_%s", k + 1, suffixes[side])
			parent = vert_add_bone(g, bones, name, parent, w.joints[k], min_dist)
		}
	}
}

// ---- Low Cross-Section Leg Tracker (shared) ----------------------------------

// Traces a leg upward from low cross-section seed points to its hip/shoulder attachment.
@(private = "file")
vert_trace_leg_up :: proc(g: ^Vert_Grid, candidates: []bool, seed_pts: []int, attach_y: f32, side: Rig_Side, check_toe: bool) -> (leg: Vert_Leg, ok: bool) {
	if len(seed_pts) == 0 {
		return
	}
	n := len(g.s.points)
	leg.mask = make([]bool, n, context.temp_allocator)

	// Lowest Y among seed points.
	min_y := math.INF_F32
	for idx in seed_pts {
		if g.s.points[idx].y < min_y {
			min_y = g.s.points[idx].y
		}
		leg.mask[idx] = true
	}

	// Track upward in horizontal Y slabs from min_y up to attach_y.
	if attach_y <= min_y + 2.0 * g.cs {
		return
	}
	SLABS :: 18
	dy := (attach_y - min_y) / f32(SLABS)
	traj := make([dynamic][3]f32, 0, SLABS + 1, context.temp_allocator)
	slabs_radii := make([dynamic]f32, 0, SLABS + 1, context.temp_allocator)

	// Initial paw centroid at lowest slab.
	paw_sum: [3]f32
	paw_cnt := 0
	paw_max_z := math.NEG_INF_F32
	paw_min_z := math.INF_F32
	for idx in seed_pts {
		p := g.s.points[idx]
		if p.y <= min_y + max(dy * 1.3, 1.5 * g.cs) {
			paw_sum += p
			paw_cnt += 1
			paw_max_z = max(paw_max_z, p.z)
			paw_min_z = min(paw_min_z, p.z)
		}
	}
	if paw_cnt == 0 {
		return
	}
	cur_center := paw_sum / f32(paw_cnt)
	paw_pos := cur_center
	paw_pos.y = min_y + min(0.05 * (attach_y - min_y), g.cs * 0.8)
	append(&traj, paw_pos)
	append(&slabs_radii, 0.5 * (paw_max_z - paw_min_z))

	step_r := max(0.16 * (attach_y - min_y), 3.0 * g.cs)
	for s_i in 1 ..= SLABS {
		y0 := min_y + f32(s_i) * dy - 0.6 * dy
		y1 := min_y + f32(s_i) * dy + 0.6 * dy
		sum: [3]f32
		cnt := 0
		lo_s := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
		hi_s := -lo_s
		for p, idx in g.s.points {
			if !candidates[idx] || p.y < y0 || p.y > y1 {
				continue
			}
			// Must stay on correct side of midline and within local cylinder of previous slice.
			if side == .L && p.x < g.s.mid - g.cs {
				continue
			}
			if side == .R && p.x > g.s.mid + g.cs {
				continue
			}
			dx := p.x - cur_center.x
			dz := p.z - cur_center.z
			if dx * dx + dz * dz <= step_r * step_r {
				sum += p
				cnt += 1
				lo_s = rig_vmin(lo_s, p)
				hi_s = rig_vmax(hi_s, p)
				leg.mask[idx] = true
			}
		}
		if cnt == 0 {
			continue
		}
		c := sum / f32(cnt)
		r := 0.5 * max(hi_s.x - lo_s.x, hi_s.z - lo_s.z)
		// Stop expanding laterally if we entered the wide torso core.
		if len(slabs_radii) >= 3 && s_i > SLABS * 3 / 4 && r > 2.2 * slabs_radii[len(slabs_radii) - 1] && r > 2.0 * step_r {
			break
		}
		cur_center = c
		append(&traj, c)
		append(&slabs_radii, r)
	}

	if len(traj) < 3 {
		return
	}

	leg.paw = traj[0]
	leg.upper = traj[len(traj) - 1]
	leg_len := rig_distance(leg.upper, leg.paw)
	if leg_len < 2.0 * g.cs {
		return
	}

	// Optional toe for Bird when foot extends markedly forward.
	if check_toe && paw_max_z - leg.paw.z > max(0.14 * leg_len, 2.0 * g.cs) {
		toe_sum: [3]f32
		toe_cnt := 0
		z_cut := math.lerp(leg.paw.z, paw_max_z, f32(0.65))
		for idx in seed_pts {
			p := g.s.points[idx]
			if p.y <= min_y + max(dy * 1.5, 2.0 * g.cs) && p.z >= z_cut {
				toe_sum += p
				toe_cnt += 1
			}
		}
		if toe_cnt >= 2 {
			leg.toe = toe_sum / f32(toe_cnt)
			leg.has_toe = true
		}
	}

	// Detect knee/elbow bend in upper/mid trajectory (t in [0.22, 0.58])
	// and optional digitigrade/unguligrade hock bend in lower trajectory (t in [0.58, 0.86]).
	chord := leg.paw - leg.upper
	chord_len_sq := max(rig_length_sq(chord), 1e-8)
	best_upper_t: f32 = 0.44
	best_upper_dev: f32 = -1
	best_hock_t: f32 = 0.74
	best_hock_dev: f32 = -1
	upper_pt := rig_lerp(leg.upper, leg.paw, 0.45)
	hock_pt := rig_lerp(leg.upper, leg.paw, 0.74)

	for pt in traj {
		rel := pt - leg.upper
		t := rig_clamp(rig_dot(rel, chord) / chord_len_sq, 0, 1)
		proj := leg.upper + chord * t
		// Z deviation carries the primary flexion signature (knee forward / elbow back / hock back).
		dev := abs(pt.z - proj.z) + 0.25 * abs(pt.x - proj.x)
		if t >= 0.22 && t <= 0.58 && dev > best_upper_dev {
			best_upper_dev = dev
			best_upper_t = t
			upper_pt = pt
		} else if t > 0.58 && t <= 0.86 && dev > best_hock_dev {
			best_hock_dev = dev
			best_hock_t = t
			hock_pt = pt
		}
	}

	if best_upper_dev < 0.02 * leg_len {
		upper_pt = traj[clamp(len(traj) / 2, 1, len(traj) - 2)]
	}
	leg.lower = vert_snap_inside(g, upper_pt, g.cs * 2.0, false)

	if best_hock_dev > max(0.045 * leg_len, 1.5 * g.cs) && best_hock_t - best_upper_t >= 0.16 && rig_distance(hock_pt, leg.paw) >= 1.5 * g.cs && rig_distance(hock_pt, leg.lower) >= 1.5 * g.cs {
		leg.hock = vert_snap_inside(g, hock_pt, g.cs * 2.0, false)
		leg.has_hock = true
	}

	leg.upper = vert_snap_inside(g, leg.upper, g.cs * 2.0, false)
	leg.paw = vert_snap_inside(g, leg.paw, g.cs * 1.5, false)
	ok = true
	return
}

// ---- Winged Humanoid ---------------------------------------------------------

@(private = "file")
vert_rig_winged_humanoid :: proc(g: ^Vert_Grid) -> []Rig_Bone {
	n := len(g.s.points)
	NY :: 48
	dy := g.ext.y / f32(NY)
	slabs := make([]Vert_Slice, NY, context.temp_allocator)

	// Measure central sagittal core per Y slab, ignoring wide lateral wings/arms.
	XBINS :: 64
	dx_bin := max(g.ext.x / f32(XBINS), 1e-4)
	mid_bin := clamp(int((g.s.mid - g.s.lo.x) / dx_bin), 0, XBINS - 1)

	for sy in 0 ..< NY {
		y0 := g.s.lo.y + f32(sy) * dy
		y1 := y0 + dy
		occ_x: [XBINS]bool
		for p in g.s.points {
			if p.y >= y0 && p.y <= y1 {
				bx := clamp(int((p.x - g.s.lo.x) / dx_bin), 0, XBINS - 1)
				occ_x[bx] = true
			}
		}
		// Expand outward from mid_bin (allow 1 empty bin gap for thin surface).
		b_lo := mid_bin
		for b_lo > 0 {
			if occ_x[b_lo - 1] {
				b_lo -= 1
			} else if b_lo > 1 && occ_x[b_lo - 2] {
				b_lo -= 2
			} else {
				break
			}
		}
		b_hi := mid_bin
		for b_hi + 1 < XBINS {
			if occ_x[b_hi + 1] {
				b_hi += 1
			} else if b_hi + 2 < XBINS && occ_x[b_hi + 2] {
				b_hi += 2
			} else {
				break
			}
		}
		// Also check if legs sit slightly off-midline (center gap at mid_bin).
		center_empty := !occ_x[mid_bin] && (mid_bin == 0 || !occ_x[mid_bin - 1]) && (mid_bin + 1 >= XBINS || !occ_x[mid_bin + 1])

		x_lo := g.s.lo.x + f32(b_lo) * dx_bin
		x_hi := g.s.lo.x + f32(b_hi + 1) * dx_bin
		if center_empty {
			// Widen slightly to capture both legs below crotch.
			x_lo = g.s.mid - 0.28 * g.ext.y
			x_hi = g.s.mid + 0.28 * g.ext.y
		}

		// Compute clearance-weighted center in Z within core X range to resist dorsal wings.
		sum_z, sum_w: f32
		min_z, max_z := math.INF_F32, math.NEG_INF_F32
		min_x, max_x := math.INF_F32, math.NEG_INF_F32
		cnt := 0
		for p in g.s.points {
			if p.y >= y0 && p.y <= y1 && p.x >= x_lo && p.x <= x_hi {
				w: f32 = 1
				if g.has_interior {
					w = max(vert_clearance_at(g, p) / max(g.cs, 1e-4), 0.2)
					w *= w
				}
				sum_z += p.z * w
				sum_w += w
				min_z = min(min_z, p.z)
				max_z = max(max_z, p.z)
				min_x = min(min_x, p.x)
				max_x = max(max_x, p.x)
				cnt += 1
			}
		}
		if cnt < 3 {
			continue
		}
		rx := 0.5 * (max_x - min_x)
		rz := 0.5 * (max_z - min_z)
		slabs[sy] = {
			valid = true,
			y     = 0.5 * (y0 + y1),
			cx    = g.s.mid,
			cz    = sum_w > 0 ? sum_z / sum_w : 0.5 * (min_z + max_z),
			rx    = rx,
			rz    = rz,
			gap   = center_empty,
			area  = rx * rz,
		}
	}

	// Find continuous central head top (skip detached high wingtips above head).
	top_sy := NY - 1
	for top_sy > NY / 2 {
		if slabs[top_sy].valid && !slabs[top_sy].gap && slabs[top_sy].area > 1e-5 {
			cont := 0
			for k in 1 ..= 3 {
				if top_sy - k >= 0 && slabs[top_sy - k].valid && !slabs[top_sy - k].gap {
					cont += 1
				}
			}
			if cont >= 2 {
				break
			}
		}
		top_sy -= 1
	}
	top_sy = max(top_sy, 12)
	body_top_y := slabs[top_sy].valid ? slabs[top_sy].y + 0.5 * dy : g.s.hi.y
	body_h := max(body_top_y - g.s.lo.y, 0.25 * g.ext.y)

	// Find the crotch-to-torso transition above the knees.
	pelvis_max := max(2, top_sy - 6)
	pelvis_sy := clamp(int(0.47 * body_h / dy), 2, pelvis_max)
	p_scan_lo := clamp(int(0.35 * body_h / dy), 1, max(1, pelvis_max - 1))
	p_scan_hi := clamp(int(0.62 * body_h / dy), p_scan_lo, pelvis_max)
	for sy := p_scan_lo; sy <= p_scan_hi; sy += 1 {
		if slabs[sy].valid && !slabs[sy].gap && sy + 1 < NY && slabs[sy + 1].valid && !slabs[sy + 1].gap {
			if sy > 0 && (!slabs[sy - 1].valid || slabs[sy - 1].gap) {
				pelvis_sy = sy + 1
				break
			}
		}
	}
	// The perineal gap closes below the hip sockets themselves.
	pelvis_sy = min(pelvis_max, pelvis_sy + int(.065*body_h/dy))
	pelvis_y := g.s.lo.y + (f32(pelvis_sy) + 0.5) * dy

	// Find neck (narrowest central cross-section in upper torso).
	neck_lo_y := pelvis_y + 0.52 * (body_top_y - pelvis_y)
	neck_hi_y := body_top_y - 0.12 * (body_top_y - pelvis_y)
	neck_sy_lo := min(top_sy - 1, pelvis_sy + 2)
	neck_sy_hi := max(neck_sy_lo, top_sy - 1)
	neck_sy := clamp(int((lerp_y(neck_lo_y, neck_hi_y, 0.45) - g.s.lo.y) / dy), neck_sy_lo, neck_sy_hi)
	best_area := math.INF_F32
	scan_lo := clamp(int((neck_lo_y - g.s.lo.y) / dy), neck_sy_lo, neck_sy_hi)
	scan_hi := clamp(int((neck_hi_y - g.s.lo.y) / dy), scan_lo, neck_sy_hi)
	for sy := scan_lo; sy <= scan_hi; sy += 1 {
		if slabs[sy].valid && !slabs[sy].gap && slabs[sy].area < best_area {
			best_area = slabs[sy].area
			neck_sy = sy
		}
	}

	slice_pos :: proc(g: ^Vert_Grid, slabs: []Vert_Slice, sy: int, fallback_y: f32) -> [3]f32 {
		s := slabs[clamp(sy, 0, len(slabs) - 1)]
		if s.valid {
			return {g.s.mid, s.y, s.cz}
		}
		return {g.s.mid, fallback_y, 0.5 * (g.s.lo.z + g.s.hi.z)}
	}

	neck_pos := slice_pos(g, slabs, neck_sy, neck_lo_y)
	chest_hi := max(pelvis_sy + 1, neck_sy - 1)
	chest_sy := clamp(pelvis_sy + int(math.round(0.72 * f32(neck_sy - pelvis_sy))), pelvis_sy + 1, chest_hi)
	sp1_sy := clamp(pelvis_sy + int(math.round(0.26 * f32(neck_sy - pelvis_sy))), pelvis_sy, chest_sy)
	sp2_sy := clamp(pelvis_sy + int(math.round(0.50 * f32(neck_sy - pelvis_sy))), sp1_sy, chest_sy)
	head_lo := min(top_sy, neck_sy + 1)
	head_sy := clamp(neck_sy + int(math.round(0.45 * f32(top_sy - neck_sy))), head_lo, top_sy)

	pelvis_pos := vert_snap_inside(g, slice_pos(g, slabs, pelvis_sy, pelvis_y), g.cs * 3.0, true)
	sp1_pos := vert_snap_inside(g, slice_pos(g, slabs, sp1_sy, pelvis_y), g.cs * 3.0, true)
	sp2_pos := vert_snap_inside(g, slice_pos(g, slabs, sp2_sy, pelvis_y), g.cs * 3.0, true)
	chest_pos := vert_snap_inside(g, slice_pos(g, slabs, chest_sy, pelvis_y), g.cs * 3.0, true)
	neck_pos = vert_snap_inside(g, neck_pos, g.cs * 2.5, true)
	head_pos := vert_snap_inside(g, slice_pos(g, slabs, head_sy, body_top_y), g.cs * 3.0, true)

	// The arms and wing membranes can be connected at chest height.
	// Bound the shoulder width by the trunk rather than their span.
	torso_rx := slabs[chest_sy].valid ? rig_clamp(slabs[chest_sy].rx, 0.06 * body_h, 0.135 * body_h) : 0.12 * body_h
	torso_rz := slabs[chest_sy].valid ? rig_clamp(slabs[chest_sy].rz, 0.04 * body_h, 0.18 * body_h) : 0.08 * body_h
	head_r := slabs[head_sy].valid ? rig_clamp(max(slabs[head_sy].rx, slabs[head_sy].rz), 0.05 * body_h, 0.18 * body_h) : 0.09 * body_h

	min_dist := max(0.015 * body_h, g.cs * 0.6)
	bones := make([dynamic]Rig_Bone, 0, 40)
	pelvis_idx := vert_add_bone(g, &bones, "pelvis", -1, pelvis_pos, min_dist)
	sp1_idx := vert_add_bone(g, &bones, "spine_01", pelvis_idx, sp1_pos, min_dist)
	sp2_idx := vert_add_bone(g, &bones, "spine_02", sp1_idx, sp2_pos, min_dist)
	chest_idx := vert_add_bone(g, &bones, "chest", sp2_idx, chest_pos, min_dist)
	neck_idx := vert_add_bone(g, &bones, "neck_01", chest_idx, neck_pos, min_dist)
	head_idx := vert_add_bone(g, &bones, "head", neck_idx, head_pos, min_dist)

	// Legs: low cross-section tracking below pelvis (exclude dorsal wings and central rear tail).
	leg_cands := make([]bool, n, context.temp_allocator)
	for p, i in g.s.points {
		if p.y <= pelvis_pos.y + 0.04 * body_h && abs(p.x - g.s.mid) <= max(1.65 * torso_rx, 0.24 * body_h) && p.z >= pelvis_pos.z - 1.5 * torso_rz {
			if !(abs(p.x - g.s.mid) < 0.35 * torso_rx && p.z < pelvis_pos.z - 0.8 * torso_rz) {
				leg_cands[i] = true
			}
		}
	}
	used_mask := make([]bool, n, context.temp_allocator)
	for p, i in g.s.points {
		in_torso := p.y >= pelvis_pos.y - 0.04 * body_h && p.y <= body_top_y + 0.02 * body_h && abs(p.x - g.s.mid) <= torso_rx * 1.05 && p.z >= chest_pos.z - 1.2 * torso_rz
		in_head := rig_distance(p, head_pos) <= 1.2 * head_r
		if in_torso || in_head {
			used_mask[i] = true
		}
	}

	suffixes := [2]string{"L", "R"}
	for side in 0 ..< 2 {
		rs: Rig_Side = side == 0 ? .L : .R
		sx: f32 = side == 0 ? 1 : -1
		seeds := make([dynamic]int, 0, 32, context.temp_allocator)
		for p, i in g.s.points {
			if leg_cands[i] && p.y < g.s.lo.y + 0.14 * body_h && ((side == 0 && p.x > g.s.mid + 0.01 * body_h) || (side == 1 && p.x < g.s.mid - 0.01 * body_h)) {
				append(&seeds, i)
			}
		}
		leg, ok := vert_trace_leg_up(g, leg_cands, seeds[:], pelvis_pos.y, rs, true)
		if !ok {
			leg = Vert_Leg {
				upper = {g.s.mid + sx * 0.55 * torso_rx, pelvis_pos.y - 0.04 * body_h, pelvis_pos.z},
				lower = {g.s.mid + sx * 0.55 * torso_rx, g.s.lo.y + 0.5 * (pelvis_pos.y - g.s.lo.y), pelvis_pos.z},
				paw   = {g.s.mid + sx * 0.55 * torso_rx, g.s.lo.y + 0.04 * body_h, pelvis_pos.z},
			}
		} else {
			for flag, i in leg.mask {
				if flag {
					used_mask[i] = true
				}
			}
		}
		u_idx := vert_add_bone(g, &bones, fmt.tprintf("leg_upper_%s", suffixes[side]), pelvis_idx, leg.upper, min_dist)
		l_idx := vert_add_bone(g, &bones, fmt.tprintf("leg_lower_%s", suffixes[side]), u_idx, leg.lower, min_dist)
		a_idx := vert_add_bone(g, &bones, fmt.tprintf("ankle_%s", suffixes[side]), l_idx, leg.paw, min_dist)
		if leg.has_toe {
			vert_add_bone(g, &bones, fmt.tprintf("ball_%s", suffixes[side]), a_idx, leg.toe, min_dist)
		}
	}

	// Separate upper lateral/dorsal appendages into Arms (near torso Z) and Wings (dorsal/rear).
	arm_mask := [2][]bool{
		make([]bool, n, context.temp_allocator),
		make([]bool, n, context.temp_allocator),
	}
	wing_mask := [2][]bool{
		make([]bool, n, context.temp_allocator),
		make([]bool, n, context.temp_allocator),
	}
	upper_lat := [2][]bool{
		make([]bool, n, context.temp_allocator),
		make([]bool, n, context.temp_allocator),
	}
	for p, i in g.s.points {
		if used_mask[i] {
			continue
		}
		dx := p.x - g.s.mid
		is_upper_lat := p.y >= pelvis_pos.y + 0.10 * body_h && abs(dx) >= 0.45 * torso_rx
		is_dorsal_wing := p.z < chest_pos.z - 0.55 * torso_rz && abs(dx) >= 0.25 * torso_rx
		if !is_upper_lat && !is_dorsal_wing {
			continue
		}
		side := dx > 0 ? 0 : 1
		// Exclude ears right next to head.
		if rig_distance(p, head_pos) < 1.8 * head_r && abs(dx) < 1.5 * head_r {
			continue
		}
		upper_lat[side][i] = true
	}

	for side in 0 ..< 2 {
		clusters := vert_components(g, upper_lat[side], 2)
		if len(clusters) == 1 {
			// Single component (arm and wing touch near shoulder): split anterior vs dorsal-posterior.
			for idx in clusters[0].pts {
				p := g.s.points[idx]
				if p.z >= chest_pos.z - 0.65 * torso_rz && p.y <= neck_pos.y + 0.08 * body_h {
					arm_mask[side][idx] = true
				} else {
					wing_mask[side][idx] = true
				}
			}
		} else {
			// Multiple components: arm is closest in Z to chest_pos within arm height band;
			// dorsal/wider/higher components are wings.
			best_arm := -1
			best_arm_score: f32 = -1e6
			for c, ci in clusters {
				if len(c.pts) < 6 {
					continue
				}
				dz := abs(c.centroid.z - chest_pos.z)
				if c.centroid.y > neck_pos.y + 0.10 * body_h {
					continue
				}
				score := -dz - 0.4 * abs(c.centroid.y - chest_pos.y)
				if score > best_arm_score {
					best_arm_score = score
					best_arm = ci
				}
			}
			for c, ci in clusters {
				if ci == best_arm {
					vert_mark_cluster(arm_mask[side], c)
				} else if len(c.pts) >= 6 {
					vert_mark_cluster(wing_mask[side], c)
				}
			}
		}
		for i in 0 ..< n {
			if arm_mask[side][i] || wing_mask[side][i] {
				used_mask[i] = true
			}
		}
	}

	// Emit Arms.
	for side in 0 ..< 2 {
		sx: f32 = side == 0 ? 1 : -1
		clav_pos := vert_snap_inside(g, rig_lerp(chest_pos, chest_pos + [3]f32{sx * torso_rx, 0.02 * body_h, 0}, 0.45), g.cs * 2.0, false)
		clav_idx := vert_add_bone(g, &bones, fmt.tprintf("clavicle_%s", suffixes[side]), chest_idx, clav_pos, min_dist)

		arm_len_est := 0.36 * body_h
		sh_p := chest_pos + [3]f32{sx * torso_rx, 0, 0}
		el_p := sh_p + [3]f32{sx * 0.45 * arm_len_est, -0.15 * arm_len_est, 0}
		ha_p := sh_p + [3]f32{sx * 0.90 * arm_len_est, -0.32 * arm_len_est, 0}

		seeds := vert_nearest_seeds(g, arm_mask[side], sh_p, 4)
		dist, max_d := vert_geodesic(g, arm_mask[side], seeds, 2)
		if max_d >= 3.0 * min_dist {
			bins := clamp(int(math.ceil(max_d / max(g.cs * 1.3, 1e-4))), 10, 28)
			centers, _, counts := vert_geodesic_profile(g, arm_mask[side], dist, max_d, bins, false)
			if p0, ok0 := vert_sample_profile(centers, counts, 0.08); ok0 && abs(p0.x-g.s.mid) < 1.25*torso_rx {
				sh_p = vert_snap_inside(g, p0, g.cs * 2.0, false)
			}
			if p2, ok2 := vert_sample_profile(centers, counts, 0.88); ok2 {
				ha_p = vert_snap_inside(g, p2, g.cs * 1.8, false)
			}
			// Elbow at maximum curvature around t in [0.34, 0.62].
			best_t: f32 = 0.48
			best_dev: f32 = -1
			for k in 0 ..= 8 {
				t := 0.34 + 0.28 * f32(k) / 8.0
				if pt, ok := vert_sample_profile(centers, counts, t); ok {
					d := rig_distance(pt, rig_lerp(sh_p, ha_p, t))
					if d > best_dev {
						best_dev = d
						best_t = t
					}
				}
			}
			if p1, ok1 := vert_sample_profile(centers, counts, best_t); ok1 {
				el_p = vert_snap_inside(g, p1, g.cs * 2.0, false)
			}
			if rig_distance(el_p,ha_p) < .32*rig_distance(sh_p,ha_p) {
				el_p = vert_snap_inside(g, rig_lerp(sh_p,ha_p,.48), 3*g.cs, false)
			}
		}

		ua_idx := vert_add_bone(g, &bones, fmt.tprintf("arm_upper_%s", suffixes[side]), clav_idx, sh_p, min_dist)
		la_idx := vert_add_bone(g, &bones, fmt.tprintf("arm_lower_%s", suffixes[side]), ua_idx, el_p, min_dist)
		vert_add_bone(g, &bones, fmt.tprintf("hand_%s", suffixes[side]), la_idx, ha_p, min_dist)
	}

	// Emit Wings, optional Tail, and optional Ears.
	vert_emit_wings(g, &bones, chest_idx, chest_pos, torso_rx, 0.55 * body_h, min_dist, wing_mask, true)
	vert_emit_tail(g, &bones, pelvis_idx, pelvis_pos, 0.55 * body_h, torso_rx, min_dist, used_mask)
	vert_emit_ears(g, &bones, head_idx, head_pos, head_r, min_dist, used_mask)

	return bones[:]
}

@(private = "file")
lerp_y :: #force_inline proc(a, b, t: f32) -> f32 {
	return a + (b - a) * t
}

// Find an interior centre in a sagittal station. Prefer clearance in
// closed regions. On open surfaces fall back to the local cross-section,
// never the model-wide bounding box (which includes horns and tails).
@(private = "file")
vert_station :: proc(g: ^Vert_Grid, at: [3]f32, half_z, half_y, half_x: f32) -> [3]f32 {
	sum: [3]f32
	count := 0
	for p in g.s.points {
		if abs(p.z-at.z) <= half_z && abs(p.y-at.y) <= half_y && abs(p.x-g.s.mid) <= half_x {
			sum += p
			count += 1
		}
	}
	centre := at
	if count > 0 {
		centre = sum/f32(count)
		centre.x = g.s.mid
		centre.z = .65*at.z + .35*centre.z
	}
	ix, iy, iz := vert_cell_coords(g, centre)
	best: f32 = 0
	result := centre
	nz := int(math.ceil(half_z/g.cs))
	ny := int(math.ceil(half_y/g.cs))
	for z in max(1,iz-nz) ..= min(g.nz-2,iz+nz) {
		for y in max(1,iy-ny) ..= min(g.ny-2,iy+ny) {
			clearance := g.clearance[ix+g.nx*(y+g.ny*z)]
			if clearance <= g.cs {
				continue
			}
			q := vert_cell_center(g,ix,y,z)
			score := clearance - .55*abs(q.y-centre.y) - 1.15*abs(q.z-at.z)
			if score > best {
				best = score
				result = {g.s.mid, q.y, q.z}
			}
		}
	}
	return result
}

// The feet anchor the shoulder/hip stations. PCA of the whole surface
// tilts a short animal's spine into its raised tail or its outspread wings.
@(private = "file")
vert_extract_horizontal_trunk :: proc(g: ^Vert_Grid, is_bird: bool) -> (t: Vert_Trunk) {
	s, d := g.s, g.ext
	feet := creature_support(s)
	wide := d.x > .68*d.z
	high := d.y > .8*d.z
	vertical := wide && high && feet.pairs < 2
	mid := s.mid
	scale := max(g.cs, min(d.y,d.z))
	t.torso_rx = min(.44*d.x, .22*scale)
	t.torso_ry = min(.24*d.y, .19*d.z)
	t.torso_mask = make([]bool, len(s.points), context.temp_allocator)
	t.head_mask = make([]bool, len(s.points), context.temp_allocator)
	t.spine_pts = make([dynamic][3]f32, 0, 2, context.temp_allocator)
	t.neck_pts = make([dynamic][3]f32, 0, 3, context.temp_allocator)

	// Default search windows for a flying animal or a pose without
	// separated ground contacts. The centres themselves come from the mesh.
	rear, front := f32(.32), f32(.64)
	hips_y, chest_y, skull_y := f32(.56), f32(.59), f32(.73)
	skull_z := f32(.87)
	if feet.pairs >= 2 && feet.front-feet.rear > .16 {
		rear, front = feet.rear, feet.front
		if wide {
			hips_y, chest_y = .32, .42
		}
	} else if !wide && feet.pairs == 1 {
		if feet.front > .5 {
			front = feet.front
		} else {
			rear = feet.rear
		}
	} else if vertical {
		rear, front = .49, .56
		hips_y, chest_y = .34, .57
		if is_bird {
			skull_z = .62
		}
	} else if is_bird {
		hips_y, chest_y, skull_y = .66, .70, .72
	}
	point :: proc(s: Creature_Shape, y,z: f32) -> [3]f32 {
		return {s.mid, s.lo.y + (s.hi.y-s.lo.y)*y, s.lo.z + (s.hi.z-s.lo.z)*z}
	}
	t.pelvis = vert_station(g,point(s,hips_y,rear),.08*d.z,.23*d.y,t.torso_rx)
	t.chest = vert_station(g,point(s,chest_y,front),.08*d.z,.23*d.y,t.torso_rx)
	if vertical {
		// On a round upright torso, independent clearance maxima can
		// coincide or even put the chest below the hips. Keep the safe
		// depth from the fit, but separate stations along the upright axis.
		t.pelvis.y = min(t.pelvis.y, s.lo.y + (hips_y+.04)*d.y)
		t.chest.y = max(t.chest.y, s.lo.y + (chest_y-.04)*d.y)
	}
	t.belly_y = min(t.pelvis.y,t.chest.y)-t.torso_ry
	for i in 1 ..= 2 {
		p := rig_lerp(t.pelvis,t.chest,f32(i)/3)
		if !vertical {
			p = vert_station(g,p,.045*d.z,.16*d.y,t.torso_rx)
		}
		append(&t.spine_pts, p)
	}
	t.head = vert_station(g,point(s,skull_y,skull_z),.11*d.z,.25*d.y,t.torso_rx)
	if vertical {
		t.head.y = max(t.head.y, t.chest.y + .13*d.y)
	}
	t.head_r = min(t.torso_rx,.17*d.y)
	length := max(rig_distance(t.chest,t.pelvis),g.cs*2)
	neck_count := clamp(int(math.ceil(rig_distance(t.head,t.chest)/(.6*length))),1,3)
	for i in 1 ..= neck_count {
		p := rig_lerp(t.chest,t.head,f32(i)/f32(neck_count+1))
		append(&t.neck_pts, vert_snap_inside(g,p,3*g.cs,true))
	}
	for p, i in s.points {
		if abs(p.x-mid) > t.torso_rx {
			continue
		}
		t.head_mask[i] = rig_distance(p,t.head) < 1.15*t.head_r
		t.torso_mask[i] = p.z >= t.pelvis.z-.12*length && p.z <= t.chest.z && p.y >= t.belly_y
	}
	return
}

// ---- Quadruped & Dragon ------------------------------------------------------

@(private = "file")
vert_rig_quadruped_or_dragon :: proc(g: ^Vert_Grid, is_dragon: bool) -> []Rig_Bone {
	t := vert_extract_horizontal_trunk(g, false)
	n := len(g.s.points)
	torso_len := max(rig_distance(t.pelvis, t.chest), 2.5 * g.cs)
	min_dist := max(0.015 * max(torso_len, g.ext.y), g.cs * 0.6)

	bones := make([dynamic]Rig_Bone, 0, 44)
	pelvis_idx := vert_add_bone(g, &bones, "pelvis", -1, t.pelvis, min_dist)
	parent := pelvis_idx
	for sp, i in t.spine_pts {
		parent = vert_add_bone(g, &bones, fmt.tprintf("spine_%02d", i + 1), parent, sp, min_dist)
	}
	chest_idx := vert_add_bone(g, &bones, "chest", parent, t.chest, min_dist)
	parent = chest_idx
	for nk, i in t.neck_pts {
		parent = vert_add_bone(g, &bones, fmt.tprintf("neck_%02d", i + 1), parent, nk, min_dist)
	}
	head_idx := vert_add_bone(g, &bones, "head", parent, t.head, min_dist)

	// Build leg candidates: below torso belly + lower flanks, excluding wide wings & central rear tail.
	// A wyvern has just one foot station. Splitting that station at
	// the chest creates two leg chains that both claim the same paw.
	wyvern := is_dragon && creature_support(g.s).pairs < 2
	leg_cands := make([]bool, n, context.temp_allocator)
	z_mid := 0.5 * (t.pelvis.z + t.chest.z)
	leg_max_x := max(1.75 * t.torso_rx, 0.28 * torso_len)
	if !is_dragon {
		leg_max_x = max(leg_max_x, g.ext.x*.5)
	}
	for p, i in g.s.points {
		if t.head_mask[i] {
			continue
		}
		if wyvern {
			dx := abs(p.x-g.s.mid)
			leg_cands[i] = p.y <= t.pelvis.y && dx > .045*g.ext.x && dx < .38*g.ext.x
			continue
		}
		if p.y <= max(t.chest.y, t.pelvis.y) + 0.05 * t.torso_ry && abs(p.x - g.s.mid) <= leg_max_x && p.z >= t.pelvis.z - 0.55 * torso_len && p.z <= t.chest.z + 0.55 * torso_len {
			if p.z < t.pelvis.z - 0.12 * torso_len && abs(p.x - g.s.mid) < 0.45 * t.torso_rx {
				continue
			}
			leg_cands[i] = true
		}
	}

	used_mask := make([]bool, n, context.temp_allocator)
	for i in 0 ..< n {
		if t.torso_mask[i] || t.head_mask[i] {
			used_mask[i] = true
		}
	}

	// A raised paw must be seeded at its own lowest point, not the
	// ground under the other three feet. Exclude a grounded tail.
	quadrant :: proc(p: [3]f32, mid, z_mid: f32, wyvern: bool) -> (int,int) {
		return !wyvern && p.z >= z_mid ? 0 : 1, p.x > mid ? 0 : 1
	}
	heights: [2][2]f32
	for &pair in heights {
		pair = {g.s.hi.y,g.s.hi.y}
	}
	min_x := .12*t.torso_rx
	for p, i in g.s.points {
		if leg_cands[i] && abs(p.x-g.s.mid) >= min_x {
			row, col := quadrant(p,g.s.mid,z_mid,wyvern)
			heights[row][col] = min(heights[row][col],p.y)
		}
	}
	quad_seeds: [2][2][dynamic]int // [front(0)/hind(1)][L(0)/R(1)]
	for f in 0 ..< 2 {
		for s in 0 ..< 2 {
			quad_seeds[f][s] = make([dynamic]int, 0, 32, context.temp_allocator)
		}
	}
	for p, i in g.s.points {
		if !leg_cands[i] || abs(p.x-g.s.mid) < min_x {
			continue
		}
		front,side := quadrant(p,g.s.mid,z_mid,wyvern)
		if p.y <= heights[front][side] + max(.06*g.ext.y,2*g.cs) {
			append(&quad_seeds[front][side], i)
		}
	}

	for row in 0 ..< 2 {
		front := row == 0
		if front && wyvern {
			continue
		}
		attach := front ? t.chest : t.pelvis
		attach.y -= (front ? f32(.15) : f32(.10)) * t.torso_ry
		pair: [2]Vert_Leg
		for &leg, side in pair {
			rs: Rig_Side = side == 0 ? .L : .R
			found: bool
			leg, found = vert_trace_leg_up(g, leg_cands, quad_seeds[row][side][:], attach.y, rs, false)
			if found {
				for flag, i in leg.mask {
					used_mask[i] = used_mask[i] || flag
				}
			} else {
				sx: f32 = side == 0 ? 1 : -1
				leg.upper = attach + [3]f32{sx * .75 * t.torso_rx, -.1 * t.torso_ry, 0}
				leg.paw = leg.upper
				leg.paw.y = g.s.lo.y + .03 * g.ext.y
				leg.lower = rig_lerp(leg.upper, leg.paw, .5)
			}
		}
		// Require bend evidence on both sides: a single noisy slab must
		// not change the segment count of just one leg when mirroring.
		hocks := pair[0].has_hock && pair[1].has_hock
		for leg, side in pair {
			prefix := front ? "front" : "hind"
			suffix := side == 0 ? "L" : "R"
			root := front ? chest_idx : pelvis_idx
			upper := vert_add_bone(g, &bones, fmt.tprintf("%s_upper_leg_%s", prefix, suffix), root, leg.upper, min_dist)
			link := vert_add_bone(g, &bones, fmt.tprintf("%s_lower_leg_%s", prefix, suffix), upper, leg.lower, min_dist)
			if hocks {
				link = vert_add_bone(g, &bones, fmt.tprintf("%s_hock_%s", prefix, suffix), link, leg.hock, min_dist)
			}
			vert_add_bone(g, &bones, fmt.tprintf("%s_paw_%s", prefix, suffix), link, leg.paw, min_dist)
		}
	}

	// Wings for Dragon (lateral points outside torso & legs, including drooping wingtips).
	if is_dragon {
		wing_mask := [2][]bool{
			make([]bool, n, context.temp_allocator),
			make([]bool, n, context.temp_allocator),
		}
		for p, i in g.s.points {
			if used_mask[i] {
				continue
			}
			dx := p.x - g.s.mid
			if abs(dx) > 1.05 * t.torso_rx {
				side := dx > 0 ? 0 : 1
				wing_mask[side][i] = true
				used_mask[i] = true
			}
		}
		vert_emit_wings(g, &bones, chest_idx, t.chest, t.torso_rx, torso_len, min_dist, wing_mask, true)
	}

	vert_emit_tail(g, &bones, pelvis_idx, t.pelvis, torso_len, t.torso_rx, min_dist, used_mask)
	vert_emit_ears(g, &bones, head_idx, t.head, t.head_r, min_dist, used_mask)

	return bones[:]
}

// ---- Bird (including Bats) ---------------------------------------------------

@(private = "file")
vert_rig_bird :: proc(g: ^Vert_Grid) -> []Rig_Bone {
	t := vert_extract_horizontal_trunk(g, true)
	n := len(g.s.points)
	torso_len := max(rig_distance(t.pelvis, t.chest), 2.5 * g.cs)
	min_dist := max(0.015 * max(torso_len, g.ext.y), g.cs * 0.6)

	bones := make([dynamic]Rig_Bone, 0, 36)
	pelvis_idx := vert_add_bone(g, &bones, "pelvis", -1, t.pelvis, min_dist)
	parent := pelvis_idx
	for sp, i in t.spine_pts {
		parent = vert_add_bone(g, &bones, fmt.tprintf("spine_%02d", i + 1), parent, sp, min_dist)
	}
	chest_idx := vert_add_bone(g, &bones, "chest", parent, t.chest, min_dist)
	parent = chest_idx
	for nk, i in t.neck_pts {
		parent = vert_add_bone(g, &bones, fmt.tprintf("neck_%02d", i + 1), parent, nk, min_dist)
	}
	head_idx := vert_add_bone(g, &bones, "head", parent, t.head, min_dist)

	used_mask := make([]bool, n, context.temp_allocator)
	for i in 0 ..< n {
		if t.torso_mask[i] || t.head_mask[i] {
			used_mask[i] = true
		}
	}

	// Bird/Bat Legs: low cross-sections below pelvis/belly, near midline (inside wing span).
	leg_cands := make([]bool, n, context.temp_allocator)
	leg_rx_lim := max(1.45 * t.torso_rx, 0.22 * torso_len)
	for p, i in g.s.points {
		if t.head_mask[i] {
			continue
		}
		if p.y <= t.pelvis.y + 0.35 * t.torso_ry && abs(p.x - g.s.mid) <= leg_rx_lim && p.z >= t.pelvis.z - 0.65 * torso_len && p.z <= t.chest.z + 0.65 * torso_len {
			leg_cands[i] = true
		}
	}

	low_y_lim := g.s.lo.y + max(0.28 * (max(t.belly_y, g.s.lo.y + 0.1 * g.ext.y) - g.s.lo.y), 2.5 * g.cs)
	leg_seeds: [2][dynamic]int
	leg_seeds[0] = make([dynamic]int, 0, 32, context.temp_allocator)
	leg_seeds[1] = make([dynamic]int, 0, 32, context.temp_allocator)
	for p, i in g.s.points {
		if !leg_cands[i] || p.y > low_y_lim || abs(p.x - g.s.mid) < g.cs * 0.5 {
			continue
		}
		side := p.x > g.s.mid ? 0 : 1
		append(&leg_seeds[side], i)
	}

	suffixes := [2]string{"L", "R"}
	for side in 0 ..< 2 {
		rs: Rig_Side = side == 0 ? .L : .R
		sx: f32 = side == 0 ? 1 : -1
		leg, ok_l := vert_trace_leg_up(g, leg_cands, leg_seeds[side][:], t.pelvis.y - 0.05 * t.torso_ry, rs, true)
		if !ok_l {
			leg = Vert_Leg {
				upper = {g.s.mid + sx * 0.55 * t.torso_rx, t.pelvis.y - 0.20 * t.torso_ry, t.pelvis.z},
				lower = {g.s.mid + sx * 0.55 * t.torso_rx, 0.5 * (t.pelvis.y + g.s.lo.y), t.pelvis.z},
				paw   = {g.s.mid + sx * 0.55 * t.torso_rx, g.s.lo.y + 0.03 * g.ext.y, t.pelvis.z},
			}
		} else {
			for flag, i in leg.mask {
				if flag {
					used_mask[i] = true
				}
			}
		}
		u_idx := vert_add_bone(g, &bones, fmt.tprintf("thigh_%s", suffixes[side]), pelvis_idx, leg.upper, min_dist)
		l_idx := vert_add_bone(g, &bones, fmt.tprintf("shin_%s", suffixes[side]), u_idx, leg.lower, min_dist)
		f_parent := l_idx
		if leg.has_hock {
			f_parent = vert_add_bone(g, &bones, fmt.tprintf("hock_%s", suffixes[side]), l_idx, leg.hock, min_dist)
		}
		f_idx := vert_add_bone(g, &bones, fmt.tprintf("foot_%s", suffixes[side]), f_parent, leg.paw, min_dist)
		if leg.has_toe {
			vert_add_bone(g, &bones, fmt.tprintf("toe_%s", suffixes[side]), f_idx, leg.toe, min_dist)
		}
	}

	// Bird/Bat Wings: lateral points outside torso & legs (including drooping wingtips).
	wing_mask := [2][]bool{
		make([]bool, n, context.temp_allocator),
		make([]bool, n, context.temp_allocator),
	}
	for p, i in g.s.points {
		if used_mask[i] {
			continue
		}
		dx := p.x - g.s.mid
		if abs(dx) > 1.05 * t.torso_rx {
			side := dx > 0 ? 0 : 1
			wing_mask[side][i] = true
			used_mask[i] = true
		}
	}
	vert_emit_wings(g, &bones, chest_idx, t.chest, t.torso_rx, torso_len, min_dist, wing_mask, true)
	vert_emit_tail(g, &bones, pelvis_idx, t.pelvis, torso_len, t.torso_rx, min_dist, used_mask)
	vert_emit_ears(g, &bones, head_idx, t.head, t.head_r, min_dist, used_mask)

	return bones[:]
}
