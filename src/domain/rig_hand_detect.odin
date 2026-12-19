// Geometric hand detection (HandDetector) and the hand fitting passes:
// detached palms (HandRegions), explicit finger counts (HandCountFitting),
// thumbs (ThumbFitting, ThumbTopology), finger centerlines (FingerAlignment)
// and sparse fingertips (SparseFingerFitting). The optional MediaPipe prior
// runs after these through Rig_Hand_Refiner (rig_wizard_detect_hand).
package domain

import "core:c/libc"
import "core:math"
import "core:slice"
import "core:strings"

// Whether a role names a finger landmark of a side ("Index2.L", "ThumbTip.L").
rig_is_finger_role :: proc(role: string, side: Rig_Side) -> bool {
	if !strings.has_suffix(role, side == .L ? ".L" : ".R") {
		return false
	}
	for f in RIG_FINGERS {
		if strings.has_prefix(role, f) {
			return true
		}
	}
	return false
}

@(private = "file")
side_prefix :: proc(side: Rig_Side) -> (hand, fingers: string) {
	return side == .L ? "L hand" : "R hand", side == .L ? "L fingers" : "R fingers"
}

@(private = "file")
remove_hand_warnings :: proc(a: ^Rig_Anatomy, side: Rig_Side) {
	hand, fingers := side_prefix(side)
	for i := len(a.warnings) - 1; i >= 0; i -= 1 {
		if strings.has_prefix(a.warnings[i], hand) || strings.has_prefix(a.warnings[i], fingers) {
			ordered_remove(&a.warnings, i)
		}
	}
}

@(private = "file")
remove_finger_points :: proc(a: ^Rig_Anatomy, side: Rig_Side) {
	for i := len(a.points) - 1; i >= 0; i -= 1 {
		if rig_is_finger_role(a.points[i].role, side) {
			ordered_remove(&a.points, i)
		}
	}
}

@(private = "file")
count_tips :: proc(a: ^Rig_Anatomy, side: Rig_Side) -> int {
	n := 0
	for f in RIG_FINGERS {
		if rig_anatomy_has(a, strings.concatenate({f, side == .L ? "Tip.L" : "Tip.R"}, context.temp_allocator)) {
			n += 1
		}
	}
	return n
}

// A whole, mesh-supported hand takes precedence over guessed branches.
// Ignore the file's leaf nodes: many FBX exporters put them outside the
// mesh, or even point them back into the palm.
@(private = "file")
source_hand :: proc(a: ^Rig_Anatomy, side: Rig_Side) -> bool {
	if a.source == nil || a.source.fingers[side] == 0 || rig_exact_active {
		return false
	}
	p := &a.source.position
	wrist := rig_anatomy_get(a, side == .L ? "Hand.L" : "Hand.R")
	count := a.source.fingers[side]
	chains: [5][4][3]f32
	for f in 0 ..< count {
		first := FINGER_ROLES[f][int(side)]
		chain := &chains[f]
		for j in 0 ..< 3 {
			q := p[Role(int(first) + j)]
			if rig_distance(wrist, q) > .16 * a.height || !rig_source_on_body(a, q) {
				return false
			}
			if j > 0 {
				length := rig_distance(chain[j - 1], q)
				if length < .001 * a.height || length > .05 * a.height {
					return false
				}
			}
			chain[j] = q
		}
		last := chain[2] - chain[1]
		if rig_dot(last, chain[1] - chain[0]) <= 0 {
			return false
		}
		for fraction in ([?]f32{.85, .6, .35}) {
			chain[3] = chain[2] + last * fraction
			if rig_volume_contains(a.volume, chain[3]) {
				break
			}
		}
	}
	along := chains[2][0] - wrist
	normal := rig_cross(along, chains[1][0] - chains[count - 1][0])
	if rig_length_sq(normal) < 1e-8 {
		return false
	}
	remove_finger_points(a, side)
	remove_hand_warnings(a, side)
	a.hands[side] = Rig_Hand_Frame{rig_normalize(along), rig_normalize(normal) * (side == .L ? 1 : -1), .95}
	a.hand_ends[side] = chains[2][3]
	suffix := side == .L ? ".L" : ".R"
	for f in 0 ..< count {
		for joint, j in ([4]string{"1", "2", "3", "Tip"}) {
			role := strings.concatenate({RIG_FINGERS[f], joint, suffix})
			rig_anatomy_set(a, role, chains[f][j], j < 3 ? .95 : .65)
		}
	}
	return true
}

// HandDetector.Detect: finger landmarks of one hand. expected_count is the
// confirmed number of fingers (0 to 5), or -1 to detect it. Returns true
// when the source joints were used and need no image-based refinement.
rig_hand_detector_detect :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side, expected_count := -1) -> bool {
	corrected := make([dynamic]Rig_Landmark, 0, 8, context.temp_allocator)
	for p in anatomy.points {
		if p.corrected && rig_is_finger_role(p.role, side) {
			append(&corrected, p)
		}
	}
	if source_hand(anatomy, side) {
		if expected_count >= 0 && expected_count != anatomy.source.fingers[side] {
			rig_hand_count_fitting_apply(character, anatomy, side, expected_count)
		}
		for point in corrected {
			if expected_count < 0 || rig_anatomy_has(anatomy, point.role) {
				rig_anatomy_put(anatomy, point)
			}
		}
		return true
	}
	forearm := rig_anatomy_get(anatomy, rig_role("Hand", side, context.temp_allocator)) - rig_anatomy_get(anatomy, rig_role("LowerArm", side, context.temp_allocator))
	lowered := rig_length_sq(forearm) > 0 && rig_normalize(forearm).y < -0.82
	sparse_caps := detect_geometry(character, anatomy, side, lowered)
	found := count_tips(anatomy, side)
	retry := expected_count >= 0 ? found < expected_count : found > 0 && found < 5
	if retry {
		candidate := rig_anatomy_copy(anatomy, context.temp_allocator)
		candidate_caps := detect_geometry(character, candidate, side, true)
		recovered := count_tips(candidate, side)
		if recovered > found && (expected_count >= 0 || preserves_extrema(character, anatomy, candidate, side)) {
			sparse_caps = candidate_caps
			remove_finger_points(anatomy, side)
			for p in candidate.points {
				if rig_is_finger_role(p.role, side) {
					rig_anatomy_put(anatomy, p)
				}
			}
			if frame, ok := candidate.hands[side].?; ok {
				anatomy.hands[side] = frame
			}
			remove_hand_warnings(anatomy, side)
			hand, fingers := side_prefix(side)
			for w in candidate.warnings {
				if strings.has_prefix(w, hand) || strings.has_prefix(w, fingers) {
					append(&anatomy.warnings, w)
				}
			}
		}
	}
	if expected_count >= 0 {
		rig_hand_count_fitting_apply(character, anatomy, side, expected_count)
	}
	for point in corrected {
		if expected_count < 0 || rig_anatomy_has(anatomy, point.role) {
			rig_anatomy_put(anatomy, point)
		}
	}
	rig_thumb_fitting_refine(character, anatomy, side)
	rig_finger_alignment_refine(character, anatomy, side)
	if sparse_caps {
		rig_sparse_finger_fitting_refine(character, anatomy, side)
	}
	return false
}

@(private = "file")
preserves_extrema :: proc(character: ^Rig_Character, original, candidate: ^Rig_Anatomy, side: Rig_Side) -> bool {
	suffix := side == .L ? "Tip.L" : "Tip.R"
	previous := make([dynamic][3]f32, 0, 5, context.temp_allocator)
	tips := make([dynamic][3]f32, 0, 5, context.temp_allocator)
	for p in original.points {
		if strings.has_suffix(p.role, suffix) {
			append(&previous, p.position)
		}
	}
	for p in candidate.points {
		if strings.has_suffix(p.role, suffix) {
			append(&tips, p.position)
		}
	}
	tolerance := original.height * 0.012
	for p in previous {
		all_far := true
		for t in tips {
			if rig_distance(p, t) <= tolerance {
				all_far = false
			}
		}
		if all_far {
			return false
		}
	}
	for p, i in tips {
		for q in tips[i + 1:] {
			if rig_distance(p, q) < original.height * 0.006 {
				return false
			}
		}
	}
	for t in tips {
		if !rig_finite(t) {
			return false
		}
	}
	surface := rig_body_vertices(character, context.temp_allocator)
	sparse := make([dynamic][3]f32, 0, 5, context.temp_allocator)
	for t in tips {
		near := false
		for p in surface {
			if rig_distance(p, t) < original.height * 0.008 {
				near = true
				break
			}
		}
		if !near {
			append(&sparse, t)
		}
	}
	if len(sparse) == 0 {
		return true
	}
	triangles := rig_body_visibility(character, 0)
	for t in sparse {
		if !rig_surface_visibility_near_surface(triangles, t, original.height * 0.008) {
			return false
		}
	}
	return true
}

// Mean of the points farthest along axis: the top max(4, n/10), stable.
@(private = "file")
branch_tip :: proc(surface: ^Rig_Mesh_Part, branch: []i32, wrist, axis: [3]f32) -> [3]f32 {
	return extreme_mean(surface, branch, wrist, axis, max(4, len(branch) / 10), true)
}

// The mean of the first count points ordered by projection (descending or
// ascending, stable).
@(private = "file")
extreme_mean :: proc(surface: ^Rig_Mesh_Part, branch: []i32, origin, axis: [3]f32, count: int, descending: bool) -> [3]f32 {
	Item :: struct {
		key:   f32,
		order: int,
	}
	items := make([]Item, len(branch), context.temp_allocator)
	for v, i in branch {
		items[i] = {rig_dot(surface.vertices[v] - origin, axis), i}
	}
	if descending {
		slice.sort_by(items, proc(a, b: Item) -> bool {return a.key > b.key || a.key == b.key && a.order < b.order})
	} else {
		slice.sort_by(items, proc(a, b: Item) -> bool {return a.key < b.key || a.key == b.key && a.order < b.order})
	}
	sum: [3]f32
	n := min(count, len(items))
	for item in items[:n] {
		sum += surface.vertices[branch[item.order]]
	}
	return sum / f32(n)
}

// Four forward branches can all be fingers: a splayed thumb may never
// cross the forearm-normal cut that separates them. Look behind the
// knuckles for a fifth, sideways projection with a narrow closed section.
@(private = "file")
lateral_thumb :: proc(c: ^Rig_Character, points: [][3]f32, wrist, axis, across: [3]f32, spread: []f32, reach, h: f32) -> (base, tip: [3]f32, found: bool) {
	side := f32(0)
	for p in points {
		delta := p - wrist
		forward := rig_dot(delta, axis)
		if forward <= 0 || forward > reach * .6 {
			continue
		}
		lateral := rig_dot(delta, across)
		if abs(lateral) > abs(side) {
			side, tip = lateral, p
		}
	}
	if abs(side) < .06 * h || side > spread[0] - .02 * h && side < spread[len(spread) - 1] + .02 * h {
		return
	}
	direction := side > 0 ? across : -across
	p := tip - direction * abs(side) * .2
	cut := rig_mesh_sections_cut(c, p, direction, h * .065, h * .00001, context.temp_allocator)
	section, ok := rig_section_nearest(cut, p)
	if !ok || section.radius < h * .005 || section.radius > h * .03 || rig_distance(p, section.center) > h * .03 {
		return
	}
	base = rig_lerp(wrist, section.center, .45)
	tip = section.center + direction * abs(side) * .2
	return base, tip, true
}

@(private = "file")
Leg_Segment :: struct {
	from, to: [3]f32,
}

@(private = "file")
detect_geometry :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side, isolate := false) -> bool {
	anatomy.hands[side] = nil
	anatomy.hand_ends[side] = nil
	remove_finger_points(anatomy, side)
	remove_hand_warnings(anatomy, side)
	hand_role := rig_role("Hand", side, context.temp_allocator)
	reviewed_wrist := anatomy.palm_centers[side].? or_else rig_anatomy_get(anatomy, hand_role)
	axis := rig_normalize(reviewed_wrist - rig_anatomy_get(anatomy, rig_role("LowerArm", side, context.temp_allocator)))
	height := anatomy.height
	wrist := reviewed_wrist - axis * height * 0.045
	across := rig_cross(axis, {0, 0, 1})
	across = rig_length_sq(across) > 1e-8 ? rig_normalize(across) : [3]f32{0, 1, 0}
	surface, neighbors := rig_welded_surface(character, height * 0.001)
	n := len(surface.vertices)
	connected := rig_hand_detector_reachable_hand(surface, neighbors, reviewed_wrist, height, context.temp_allocator)
	connected_points := make(map[[3]f32]bool, 1024, context.temp_allocator)
	for p, i in surface.vertices {
		if connected[i] {
			connected_points[p] = true
		}
	}
	region := connected
	if !isolate {
		region = make([]bool, n, context.temp_allocator)
		slice.fill(region, true)
	}
	crop_radius := height * 0.18
	if detached := rig_hand_regions_detached(character, surface, neighbors, reviewed_wrist, axis, height, side); detached != nil {
		palm := make([dynamic]i32, 0, 256, context.temp_allocator)
		radius: f32 = 0
		for i in 0 ..< n {
			if detached[i] {
				append(&palm, i32(i))
				radius = max(radius, rig_distance(surface.vertices[i], wrist))
			}
		}
		if radius > crop_radius {
			region = detached
			crop_radius = radius + height * 0.005
			// The farthest fifth from the wrist, by squared distance (stable).
			Item :: struct {
				key:   f32,
				order: int,
			}
			items := make([]Item, len(palm), context.temp_allocator)
			for v, i in palm {
				items[i] = {rig_distance_sq(surface.vertices[v], reviewed_wrist), i}
			}
			slice.sort_by(items, proc(a, b: Item) -> bool {return a.key > b.key || a.key == b.key && a.order < b.order})
			sum: [3]f32
			count := min(max(4, len(palm) / 5), len(items))
			for item in items[:count] {
				sum += surface.vertices[palm[item.order]]
			}
			anatomy.hand_ends[side] = sum / f32(count)
		}
	}
	if _, has_end := anatomy.hand_ends[side].?; !has_end && n > 0 {
		components := rig_welded_components(character, neighbors)
		nearest :: proc(surface: ^Rig_Mesh_Part, point: [3]f32) -> int {
			best, distance := 0, math.INF_F32
			for p, v in surface.vertices {
				if d := rig_distance_sq(p, point); d < distance {
					distance = d
					best = v
				}
			}
			return best
		}
		shell := components[nearest(surface, reviewed_wrist)]
		if shell != components[nearest(surface, rig_anatomy_get(anatomy, "Chest"))] {
			tip: Maybe([3]f32)
			farthest := height * 0.02
			for p, v in surface.vertices {
				if components[v] == shell {
					if d := rig_dot(p - reviewed_wrist, axis); d > farthest {
						farthest = d
						tip = p
					}
				}
			}
			if end, ok := tip.?; ok {
				anatomy.hand_ends[side] = end
			}
		}
	}
	legs := make([dynamic]Leg_Segment, 0, 4, context.temp_allocator)
	for s in Rig_Side {
		for pair in ([2][2]string{{"UpperLeg", "LowerLeg"}, {"LowerLeg", "Foot"}}) {
			from, has_from := rig_anatomy_find(anatomy, rig_role(pair[0], s, context.temp_allocator))
			to, has_to := rig_anatomy_find(anatomy, rig_role(pair[1], s, context.temp_allocator))
			if has_from && has_to {
				append(&legs, Leg_Segment{from.position, to.position})
			}
		}
	}
	is_leg :: proc(p, wrist, axis: [3]f32, height: f32, legs: []Leg_Segment) -> bool {
		own := rig_distance(p, rig_closest_on_segment(p, wrist, wrist + axis * height * 0.3))
		for l in legs {
			if rig_distance(p, rig_closest_on_segment(p, l.from, l.to)) < own {
				return true
			}
		}
		return false
	}
	// Per vertex once: in the region and crop and not a leg; its reach along
	// the forearm.
	base := make([]bool, n, context.temp_allocator)
	along := make([]f32, n, context.temp_allocator)
	vertices := make([dynamic][3]f32, 0, 1024, context.temp_allocator)
	for p, i in surface.vertices {
		along[i] = rig_dot(p - wrist, axis)
		base[i] = region[i] && rig_distance(p, wrist) < crop_radius && !is_leg(p, wrist, axis, height, legs[:])
		if base[i] && along[i] > -height * 0.025 {
			append(&vertices, p)
		}
	}
	if len(vertices) < 12 {
		hand, _ := side_prefix(side)
		append(&anatomy.warnings, strings.concatenate({hand, " has insufficient geometry for finger reconstruction."}))
		return false
	}
	perpendicular := rig_normalize(rig_cross(axis, across))
	palm_mean := rig_mean(vertices[:])
	aa, bb, ab: f32
	for p in vertices {
		d := p - palm_mean
		x, y := rig_dot(d, across), rig_dot(d, perpendicular)
		aa += x * x
		bb += y * y
		ab += x * y
	}
	angle := 0.5 * libc.atan2(2 * ab, aa - bb)
	across = rig_normalize(across * libc.cos(angle) + perpendicular * libc.sin(angle))
	anatomy.hands[side] = Rig_Hand_Frame{axis, rig_normalize(rig_cross(axis, across)), 0.4}
	projections := make([]f32, len(vertices), context.temp_allocator)
	for p, i in vertices {
		projections[i] = rig_dot(p - wrist, axis)
	}
	reach := rig_quantile_sorted(projections, 0.99)
	best := make([dynamic][]i32, 0, 5, context.temp_allocator)
	best_score := math.NEG_INF_F32
	pooled := make([dynamic][]i32, 0, 8, context.temp_allocator)
	pooled_tips := make([dynamic][3]f32, 0, 8, context.temp_allocator)
	sparse_volume: ^Rig_Surface_Visibility
	fractions := make([dynamic]f32, 0, 33, context.temp_allocator)
	if isolate {
		for i := 38; i >= 6; i -= 1 {
			append(&fractions, f32(i) * 0.025)
		}
	} else {
		append(&fractions, 0.9, 0.85, 0.8, 0.7, 0.6, 0.5, 0.4, 0.3, 0.2, 0.15)
	}
	seen := make([]bool, n, context.temp_allocator)
	stamp := make([]i32, n, context.temp_allocator)
	serial: i32 = 0
	queue := make([dynamic]i32, 0, 1024, context.temp_allocator)
	branches := make([dynamic][]i32, 0, 8, context.temp_allocator)
	for fraction in fractions {
		clear(&branches)
		slice.fill(seen, false)
		threshold := reach * fraction
		for i in 0 ..< n {
			if seen[i] || !(base[i] && along[i] > threshold) {
				continue
			}
			clear(&queue)
			append(&queue, i32(i))
			seen[i] = true
			for head := 0; head < len(queue); head += 1 {
				current := queue[head]
				for next in rig_neighbors_of(neighbors, int(current)) {
					if !seen[next] && base[next] && along[next] > threshold {
						seen[next] = true
						append(&queue, next)
					}
				}
			}
			if len(queue) < (isolate ? 4 : 8) {
				continue
			}
			points := slice.clone(queue[:], context.temp_allocator)
			branch_center: [3]f32
			for v in points {
				branch_center += surface.vertices[v]
			}
			branch_center /= f32(len(points))
			wrist_distance := rig_distance(branch_center, reviewed_wrist)
			leg := false
			for s in Rig_Side {
				lower := rig_anatomy_get(anatomy, rig_role("LowerLeg", s, context.temp_allocator))
				foot := rig_anatomy_get(anatomy, rig_role("Foot", s, context.temp_allocator))
				if rig_distance(branch_center, rig_closest_on_segment(branch_center, lower, foot)) < wrist_distance * 0.65 {
					leg = true
				}
			}
			if leg {
				touches := false
				for v in points {
					if surface.vertices[v] in connected_points {
						touches = true
						break
					}
				}
				if !touches {
					continue
				}
			}
			lo_a, hi_a := math.INF_F32, math.NEG_INF_F32
			lo_x, hi_x := math.INF_F32, math.NEG_INF_F32
			for v in points {
				x := rig_dot(surface.vertices[v] - wrist, across)
				y := rig_dot(surface.vertices[v] - wrist, axis)
				lo_x = min(lo_x, x)
				hi_x = max(hi_x, x)
				lo_a = min(lo_a, y)
				hi_a = max(hi_a, y)
			}
			width := hi_x - lo_x
			length := hi_a - lo_a
			sparse_cap := false
			if isolate && len(points) >= 4 && len(points) < 8 && width > height * 0.003 && width < height * 0.025 && length > width * 0.05 && fraction > 0.5 {
				normal := rig_normalize(rig_cross(axis, across))
				lo_n, hi_n := math.INF_F32, math.NEG_INF_F32
				for v in points {
					d := rig_dot(surface.vertices[v], normal)
					lo_n = min(lo_n, d)
					hi_n = max(hi_n, d)
				}
				thickness := hi_n - lo_n
				if thickness > height * 0.002 && thickness < width * 2 {
					if sparse_volume == nil {
						sparse_volume = rig_body_visibility(character, 0)
					}
					tip_center := branch_center
					sparse_cap = true
					for k in 1 ..= 4 {
						if !rig_surface_visibility_contains(sparse_volume, tip_center - axis * (width * f32(k) * 0.5), height * 1e-5) {
							sparse_cap = false
							break
						}
					}
				}
			}
			if width < height * 0.035 && (length > height * 0.008 && length > width * (isolate ? 0.35 : 0.55) || sparse_cap) {
				append(&branches, points)
			}
		}
		for branch in branches {
			tip := branch_tip(surface, branch, wrist, axis)
			serial += 1
			for v in branch {
				stamp[v] = serial
			}
			low, high := math.INF_F32, math.NEG_INF_F32
			for v in branch {
				x := rig_dot(surface.vertices[v] - wrist, across)
				low = min(low, x)
				high = max(high, x)
			}
			match_count := 0
			existing := -1
			for b, k in pooled {
				matches := false
				if isolate {
					for v in b {
						if stamp[v] == serial {
							matches = true
							break
						}
					}
				} else {
					other := pooled_tips[k]
					lateral := rig_dot(other - wrist, across)
					matches = lateral >= low - height * 0.002 && lateral <= high + height * 0.002 && abs(rig_dot(other - tip, axis)) < height * 0.02
				}
				if matches {
					match_count += 1
					if existing < 0 {
						existing = k
					}
				}
			}
			if match_count > 1 {
				continue
			}
			if existing < 0 {
				append(&pooled, branch)
				append(&pooled_tips, tip)
			} else if len(branch) > len(pooled[existing]) {
				ordered_remove(&pooled, existing)
				ordered_remove(&pooled_tips, existing)
				append(&pooled, branch)
				append(&pooled_tips, tip)
			}
		}
		if len(branches) < 1 || len(branches) > 5 {
			continue
		}
		tips := make([][3]f32, len(branches), context.temp_allocator)
		for b, i in branches {
			tips[i] = branch_tip(surface, b, wrist, axis)
		}
		close := false
		for p, i in tips {
			for q in tips[i + 1:] {
				if rig_distance(p, q) < height * 0.009 {
					close = true
				}
			}
		}
		if close {
			continue
		}
		score := f32(len(branches))
		// LINQ's Sum of floats accumulates in double.
		total_sum: f64 = 0
		for b in branches {
			lo, hi := math.INF_F32, math.NEG_INF_F32
			for v in b {
				y := rig_dot(surface.vertices[v] - wrist, axis)
				lo = min(lo, y)
				hi = max(hi, y)
			}
			total_sum += f64(hi - lo)
		}
		score += f32(total_sum) / height
		if score > best_score {
			best_score = score
			clear(&best)
			append(&best, ..branches[:])
		}
	}
	if len(pooled) >= 1 && len(pooled) <= 5 && len(pooled) > len(best) {
		clear(&best)
		append(&best, ..pooled[:])
	}
	hand_warning, fingers_warning := side_prefix(side)
	if len(best) == 0 {
		append(&anatomy.warnings, strings.concatenate({fingers_warning, " are not separated; palm-only skinning will be used."}))
		return false
	}
	if len(best) == 1 {
		branch := best[0]
		tip := branch_tip(surface, branch, wrist, axis)
		start := extreme_mean(surface, branch, wrist, axis, max(4, len(branch) / 8), false)
		place_chain("Index", side, start, tip, vertices[:], height, anatomy)
		append(&anatomy.warnings, strings.concatenate({hand_warning, " has one detected finger branch; check its assignment."}))
		return false
	}
	// Branches ordered across the palm (stable).
	Ordered :: struct {
		key:   f32,
		order: int,
	}
	keys := make([]Ordered, len(best), context.temp_allocator)
	for b, i in best {
		center: [3]f32
		for v in b {
			center += surface.vertices[v]
		}
		center /= f32(len(b))
		keys[i] = {rig_dot(center - wrist, across), i}
	}
	slice.sort_by(keys, proc(a, b: Ordered) -> bool {return a.key < b.key || a.key == b.key && a.order < b.order})
	ordered := make([][]i32, len(best), context.temp_allocator)
	for k, i in keys {
		ordered[i] = best[k.order]
	}
	spread := make([]f32, len(ordered), context.temp_allocator)
	for b, i in ordered {
		spread[i] = rig_dot(branch_tip(surface, b, wrist, axis) - wrist, across)
	}
	slice.sort(spread)
	digit_center := (spread[(len(spread) - 1) / 2] + spread[len(spread) / 2]) * 0.5
	thumb, thumb_score := 0, math.NEG_INF_F32
	for b, i in ordered {
		tip := branch_tip(surface, b, wrist, axis)
		value := abs(rig_dot(tip - wrist, across) - digit_center) / max(rig_dot(tip - wrist, axis), height * 0.01)
		if value > thumb_score {
			thumb_score = value
			thumb = i
		}
	}
	side_base, side_tip: [3]f32
	side_thumb := false
	if !rig_exact_active && len(ordered) == 4 && anatomy.palm_centers[side] != nil {
		side_base, side_tip, side_thumb = lateral_thumb(character, vertices[:], wrist, axis, across, spread, reach, height)
		if side_thumb {
			thumb = rig_dot(side_tip - wrist, across) < digit_center ? -1 : len(ordered)
		}
	}
	others := make([dynamic]int, 0, 4, context.temp_allocator)
	for i in 0 ..< len(ordered) {
		if i != thumb {
			append(&others, i)
		}
	}
	context.user_ptr = &thumb
	slice.stable_sort_by(others[:], proc(a, b: int) -> bool {
		t := (^int)(context.user_ptr)^
		return abs(a - t) < abs(b - t)
	})
	others_tip: [3]f32
	for i in others {
		others_tip += branch_tip(surface, ordered[i], wrist, axis)
	}
	others_tip /= f32(len(others))
	thumb_direction := (side_thumb ? side_tip : branch_tip(surface, ordered[thumb], wrist, axis)) - others_tip
	thumb_spread := rig_dot(thumb_direction, across) >= 0 ? across : -across
	anatomy.hands[side] = Rig_Hand_Frame{axis, rig_normalize(rig_cross(axis, thumb_spread)) * (side == .L ? 1 : -1), 0.6}
	names := make([]string, len(ordered), context.temp_allocator)
	if side_thumb {
		place_chain("Thumb", side, side_base, side_tip, vertices[:], height, anatomy)
	} else {
		names[thumb] = "Thumb"
	}
	for o, i in others {
		names[o] = RIG_FINGERS[i + 1]
	}
	minimums := make([]f32, len(others), context.temp_allocator)
	for o, i in others {
		lowest := math.INF_F32
		for v in ordered[o] {
			lowest = min(lowest, rig_dot(surface.vertices[v] - wrist, axis))
		}
		minimums[i] = lowest
	}
	knuckles := rig_quantile_sorted(minimums, 0.2)
	for branch, i in ordered {
		tip := branch_tip(surface, branch, wrist, axis)
		base_point := extreme_mean(surface, branch, wrist, axis, max(4, len(branch) / 8), false)
		direction := rig_normalize(tip - base_point)
		if i == thumb {
			if proximal, ok := detached_digit_base(surface, neighbors, surface.vertices[branch[0]], reviewed_wrist, direction, height).?; ok {
				base_point = proximal
			} else if isolate {
				base_point -= direction * min(rig_distance(base_point, tip) * 0.2, height * 0.02)
			} else {
				base_point = tip + direction * rig_dot(wrist - tip, direction)
			}
		} else {
			base_point += axis * (knuckles - rig_dot(base_point - wrist, axis))
		}
		place_chain(names[i], side, base_point, tip, vertices[:], height, anatomy)
	}
	if len(best) < 5 && !side_thumb {
		count := len(best)
		digits := [6]string{"0", "1", "2", "3", "4", "5"}
		append(&anatomy.warnings, strings.concatenate({hand_warning, " has ", digits[count], " detected finger branches; check their assignments."}))
	}
	for b in best {
		if len(b) < 8 {
			return true
		}
	}
	return false
}

// HandDetector.ReachableHand: vertices within 22% of the height of the wrist
// along the surface.
rig_hand_detector_reachable_hand :: proc(mesh: ^Rig_Mesh_Part, neighbors: Rig_Adjacency, wrist: [3]f32, height: f32, allocator := context.allocator) -> []bool {
	n := len(mesh.vertices)
	distance := make([]f32, n, context.temp_allocator)
	slice.fill(distance, math.INF_F32)
	nearest := math.INF_F32
	for p in mesh.vertices {
		nearest = min(nearest, rig_distance(p, wrist))
	}
	queue := rig_heap_make(n / 8 + 16, context.temp_allocator)
	for p, v in mesh.vertices {
		d := rig_distance(p, wrist)
		if d > nearest + height * 0.012 {
			continue
		}
		distance[v] = d
		rig_heap_push(&queue, i32(v), d)
	}
	limit := height * 0.22
	for queue.count > 0 {
		vertex, cost := rig_heap_pop(&queue)
		if cost > distance[vertex] {
			continue
		}
		for next in rig_neighbors_of(neighbors, int(vertex)) {
			candidate := cost + rig_distance(mesh.vertices[vertex], mesh.vertices[next])
			if candidate >= distance[next] || candidate > limit {
				continue
			}
			distance[next] = candidate
			rig_heap_push(&queue, next, candidate)
		}
	}
	reached := make([]bool, n, allocator)
	for d, i in distance {
		reached[i] = rig_finite_f(d)
	}
	return reached
}

@(private = "file")
detached_digit_base :: proc(mesh: ^Rig_Mesh_Part, neighbors: Rig_Adjacency, seed, wrist, direction: [3]f32, height: f32) -> Maybe([3]f32) {
	start := -1
	for p, i in mesh.vertices {
		if p == seed {
			start = i
			break
		}
	}
	if start < 0 {
		return nil
	}
	visited := make([]bool, len(mesh.vertices), context.temp_allocator)
	queue := make([dynamic]i32, 0, 256, context.temp_allocator)
	append(&queue, i32(start))
	visited[start] = true
	for head := 0; head < len(queue); head += 1 {
		v := queue[head]
		if rig_distance(mesh.vertices[v], wrist) > height * 0.14 {
			return nil
		}
		for next in rig_neighbors_of(neighbors, int(v)) {
			if !visited[next] {
				visited[next] = true
				append(&queue, next)
			}
		}
	}
	center: [3]f32
	for v in queue {
		center += mesh.vertices[v]
	}
	center /= f32(len(queue))
	radius: f32 = 0
	for v in queue {
		d := mesh.vertices[v] - center
		radius = max(radius, rig_length(d - direction * rig_dot(d, direction)))
	}
	if radius > height * 0.018 {
		return nil
	}
	zero: [3]f32
	return extreme_mean(mesh, queue[:], zero, direction, max(4, len(queue) / 15), false)
}

@(private = "file")
place_chain :: proc(name: string, side: Rig_Side, start, tip: [3]f32, vertices: [][3]f32, height: f32, anatomy: ^Rig_Anatomy) {
	suffix := side == .L ? ".L" : ".R"
	digits := [4]string{"", "1", "2", "3"}
	for joint in 1 ..= 3 {
		seed := rig_lerp(start, tip, f32(joint - 1) / 3)
		rig_anatomy_set(anatomy, strings.concatenate({name, digits[joint], suffix}), rig_body_detector_refine_center(vertices, seed, tip - start, height * 0.006), 0.60)
	}
	rig_anatomy_set(anatomy, strings.concatenate({name, "Tip", suffix}), tip, 0.70)
}

// HandRegions.Detached: shells of their own around the wrist that look like
// a palm; nil when there are none.
rig_hand_regions_detached :: proc(character: ^Rig_Character, mesh: ^Rig_Mesh_Part, neighbors: Rig_Adjacency, wrist, axis: [3]f32, height: f32, side: Rig_Side) -> []bool {
	components := rig_welded_components(character, neighbors)
	n := len(mesh.vertices)
	group_count: i32 = 0
	for c in components {
		group_count = max(group_count, c + 1)
	}
	// Members of each component in vertex order.
	offsets := make([]i32, group_count + 1, context.temp_allocator)
	for c in components {
		offsets[c + 1] += 1
	}
	for g in 0 ..< int(group_count) {
		offsets[g + 1] += offsets[g]
	}
	members := make([]i32, n, context.temp_allocator)
	cursor := make([]i32, group_count, context.temp_allocator)
	copy(cursor, offsets[:group_count])
	for c, v in components {
		members[cursor[c]] = i32(v)
		cursor[c] += 1
	}
	selected := make([]bool, n, context.temp_allocator)
	count := 0
	sign: f32 = side == .L ? 1 : -1
	for g in 0 ..< int(group_count) {
		indices := members[offsets[g]:offsets[g + 1]]
		if len(indices) < 12 {
			continue
		}
		center: [3]f32
		lo := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
		hi := -lo
		min_along, min_distance := math.INF_F32, math.INF_F32
		for v in indices {
			p := mesh.vertices[v]
			center += p
			lo = rig_vmin(lo, p)
			hi = rig_vmax(hi, p)
			min_along = min(min_along, rig_dot(p - wrist, axis))
			min_distance = min(min_distance, rig_distance(p, wrist))
		}
		center /= f32(len(indices))
		if (center.x - wrist.x) * sign < -height * 0.035 || rig_dot(center - wrist, axis) < height * 0.008 {
			continue
		}
		if min_along < -height * 0.15 || min_distance > height * 0.08 {
			continue
		}
		if rig_length(hi - lo) > height * 0.6 {
			continue
		}
		for v in indices {
			selected[v] = true
		}
		count += len(indices)
	}
	return count >= 12 ? selected : nil
}

// HandCountFitting.Apply: an explicit digit count; fingers detection could
// not resolve get low-confidence chains for review.
rig_hand_count_fitting_apply :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side, count: int) {
	fingers := count == 1 ? []string{"Index"} : RIG_FINGERS[:count]
	for i := len(anatomy.points) - 1; i >= 0; i -= 1 {
		role := anatomy.points[i].role
		if !rig_is_finger_role(role, side) {
			continue
		}
		kept := false
		for f in fingers {
			if strings.has_prefix(role, f) {
				kept = true
			}
		}
		if !kept {
			ordered_remove(&anatomy.points, i)
		}
	}
	remove_hand_warnings(anatomy, side)
	if count == 0 {
		return
	}
	suffix := side == .L ? ".L" : ".R"
	wrist := rig_anatomy_get(anatomy, rig_role("Hand", side, context.temp_allocator))
	forward := rig_normalize(wrist - rig_anatomy_get(anatomy, rig_role("LowerArm", side, context.temp_allocator)))
	normal := [3]f32{0, 0, 1}
	if frame, ok := anatomy.hands[side].?; ok {
		normal = frame.normal
	}
	across := rig_cross(normal, forward)
	if rig_length_sq(across) < 1e-8 {
		across = rig_cross(abs(forward.z) < 0.9 ? [3]f32{0, 0, 1} : [3]f32{0, 1, 0}, forward)
	}
	across = rig_normalize(across) * (side == .L ? 1 : -1)
	if thumb, ok := rig_anatomy_find(anatomy, strings.concatenate({"ThumbTip", suffix}, context.temp_allocator)); ok && rig_dot(thumb.position - wrist, across) < 0 {
		across = -across
	}
	surface := make([dynamic][3]f32, 0, 1024, context.temp_allocator)
	for m in character.meshes {
		if m.kind != .Body {
			continue
		}
		for p in m.vertices {
			if rig_distance(p, wrist) < anatomy.height * 0.13 {
				append(&surface, p)
			}
		}
	}
	unresolved := 0
	joints := [4]string{"1", "2", "3", "Tip"}
	for finger in fingers {
		if rig_anatomy_has(anatomy, strings.concatenate({finger, "Tip", suffix}, context.temp_allocator)) {
			continue
		}
		unresolved += 1
		ordinal := 0
		for f, k in RIG_FINGERS {
			if f == finger {
				ordinal = k
			}
		}
		spread := f32(2 - ordinal) * anatomy.height * 0.009
		start := wrist + forward * anatomy.height * (finger == "Thumb" ? 0.015 : 0.03) + across * spread
		direction := rig_normalize(forward + across * (finger == "Thumb" ? 0.8 : 0))
		length := anatomy.height * (finger == "Pinky" ? 0.035 : finger == "Thumb" ? 0.04 : 0.05)
		for joint in 0 ..< 4 {
			seed := start + direction * length * (f32(joint) / 3)
			center := len(surface) > 3 ? rig_body_detector_refine_center(surface[:], seed, direction, anatomy.height * 0.008) : seed
			rig_anatomy_set(anatomy, strings.concatenate({finger, joints[joint], suffix}), center, 0.2)
		}
	}
	if unresolved > 0 {
		hand, _ := side_prefix(side)
		digits := [6]string{"0", "1", "2", "3", "4", "5"}
		append(&anatomy.warnings, strings.concatenate({hand, ": ", digits[unresolved], " finger chain(s) need adjustment. Their positions could not be determined reliably."}))
	}
}

@(private = "file")
finger_chain_roles :: proc(finger: string, side: Rig_Side) -> [4]string {
	suffix := side == .L ? ".L" : ".R"
	return {
		strings.concatenate({finger, "1", suffix}, context.temp_allocator),
		strings.concatenate({finger, "2", suffix}, context.temp_allocator),
		strings.concatenate({finger, "3", suffix}, context.temp_allocator),
		strings.concatenate({finger, "Tip", suffix}, context.temp_allocator),
	}
}

// ThumbFitting.Contained: a three-bone chain inside the surface.
rig_thumb_fitting_contained :: proc(volume: ^Rig_Surface_Visibility, chain: [4][3]f32, height: f32, allow_boundary := false) -> bool {
	for bone in 0 ..< 3 {
		for sample in 0 ..< 9 {
			point := rig_lerp(chain[bone], chain[bone + 1], f32(sample) / 9)
			if !rig_surface_visibility_contains(volume, point, height * 0.00001) && (!allow_boundary || !rig_surface_visibility_near_surface(volume, point, height * 0.0001)) {
				return false
			}
		}
	}
	return true
}

// ThumbFitting.Refine: a missing thumb metacarpal from the palm-to-digit
// transition. Returns whether the thumb changed.
rig_thumb_fitting_refine :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side) -> bool {
	roles := finger_chain_roles("Thumb", side)
	if _, has_palm := anatomy.palm_centers[side].?; !has_palm {
		return false
	}
	landmarks: [4]Rig_Landmark
	for r, i in roles {
		p, ok := rig_anatomy_find(anatomy, r)
		if !ok {
			return false
		}
		landmarks[i] = p
	}
	for p in landmarks {
		if p.corrected || p.confidence < 0.35 {
			return false
		}
	}
	wrist := rig_anatomy_get(anatomy, rig_role("Hand", side, context.temp_allocator))
	length := rig_distance(wrist, landmarks[3].position)
	if length < anatomy.height * 0.025 {
		return false
	}
	if rig_distance(wrist, landmarks[0].position) < length * 0.55 {
		volume := rig_body_visibility(character, anatomy.height * 0.00001)
		chain := [4][3]f32{landmarks[0].position, landmarks[1].position, landmarks[2].position, landmarks[3].position}
		if rig_thumb_fitting_contained(volume, chain, anatomy.height, true) {
			return thumb_topology_refine(character, anatomy, side)
		}
	}
	candidate, ok := thumb_solve(character, anatomy, side).?
	if !ok {
		return false
	}
	for i in 0 ..< 3 {
		landmarks[i].position = candidate[i]
		rig_anatomy_put(anatomy, landmarks[i])
	}
	thumb_topology_refine(character, anatomy, side)
	return true
}

@(private = "file")
thumb_solve :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side) -> Maybe([4][3]f32) {
	tip_landmark, has_tip := rig_anatomy_find(anatomy, side == .L ? "ThumbTip.L" : "ThumbTip.R")
	if !has_tip {
		return nil
	}
	wrist := rig_anatomy_get(anatomy, rig_role("Hand", side, context.temp_allocator))
	tip := tip_landmark.position
	axis := rig_normalize(tip - wrist)
	h := anatomy.height
	Item :: struct {
		t:       f32,
		section: Rig_Section,
	}
	chain := make([dynamic]Item, 0, 31, context.temp_allocator)
	for i in 0 ..< 31 {
		t := 0.95 - f32(i) * 0.025
		seed := rig_lerp(wrist, tip, t)
		best: Maybe(Rig_Section)
		distance := math.INF_F32
		for s in rig_mesh_sections_cut(character, seed, axis, h * 0.1, h * 0.00001, context.temp_allocator) {
			d := rig_distance(s.center, seed)
			if s.radius > h * 0.002 && s.radius < h * 0.015 && d < h * 0.025 && d < distance {
				distance = d
				best = s
			}
		}
		section, ok := best.?
		if !ok {
			if len(chain) > 0 {
				break
			}
			continue
		}
		if len(chain) > 0 && rig_distance(section.center, chain[len(chain) - 1].section.center) > rig_distance(wrist, tip) * 0.08 {
			break
		}
		append(&chain, Item{t, section})
	}
	if len(chain) < 5 || chain[len(chain) - 1].t > 0.78 {
		return nil
	}
	knuckle := chain[len(chain) - 1].section.center
	midpoint := rig_lerp(knuckle, tip, 0.5)
	middle: Maybe(Rig_Section)
	distance := math.INF_F32
	for s in rig_mesh_sections_cut(character, midpoint, tip - knuckle, h * 0.07, h * 0.00001, context.temp_allocator) {
		if s.radius < h * 0.015 {
			if d := rig_distance(s.center, midpoint); d < distance {
				distance = d
				middle = s
			}
		}
	}
	m, has_middle := middle.?
	if !has_middle || rig_distance(m.center, midpoint) > h * 0.012 {
		return nil
	}
	volume := rig_body_visibility(character, h * 0.00001)
	for t in ([4]f32{0.35, 0.45, 0.55, 0.25}) {
		root := rig_lerp(wrist, knuckle, t)
		result := [4][3]f32{root, knuckle, m.center, tip}
		if rig_thumb_fitting_contained(volume, result, h) {
			return result
		}
	}
	return nil
}

@(private = "file")
Loop :: struct {
	center: [3]f32,
	along:  f32,
	count:  int,
}

// ThumbTopology.Refine: closed transverse edge loops place the last thumb
// joint of a sparse thumb.
@(private = "file")
thumb_topology_refine :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side) -> bool {
	suffix := side == .L ? ".L" : ".R"
	role := strings.concatenate({"Thumb3", suffix}, context.temp_allocator)
	start := rig_anatomy_get(anatomy, strings.concatenate({"Thumb2", suffix}, context.temp_allocator))
	tip := rig_anatomy_get(anatomy, strings.concatenate({"ThumbTip", suffix}, context.temp_allocator))
	length := rig_distance(start, tip)
	height := anatomy.height
	if length < height * 0.01 {
		return false
	}
	axis := (tip - start) / length
	current := rig_dot(rig_anatomy_get(anatomy, role) - start, axis) / length
	if current < 0.35 || current > 0.65 {
		return false
	}
	choices := make([dynamic][3]f32, 0, 2, context.temp_allocator)
	for mesh in character.meshes {
		if mesh.kind != .Body {
			continue
		}
		loops := find_loops(mesh, start, tip, height)
		slice.stable_sort_by(loops, proc(a, b: Loop) -> bool {return a.along < b.along})
		for l in loops {
			if abs(l.along - current) < 0.12 {
				return false
			}
		}
		if len(loops) != 2 || loops[0].count < 4 || loops[0].count > 8 || loops[1].count < 4 || loops[1].count > 8 {
			continue
		}
		if loops[0].along > current || loops[1].along < current || loops[1].along > 1.05 || loops[1].along - loops[0].along < 0.45 {
			continue
		}
		candidate := loops[1].center
		furthest := rig_dot(candidate - start, axis)
		if furthest > length * 0.8 {
			candidate = rig_lerp(start, candidate, length * 0.8 / furthest)
		}
		if rig_distance(candidate, tip) < height * 0.002 || rig_distance(candidate, rig_anatomy_get(anatomy, role)) > length * 0.55 {
			continue
		}
		append(&choices, candidate)
	}
	if len(choices) != 1 {
		return false
	}
	chain := [4][3]f32{rig_anatomy_get(anatomy, strings.concatenate({"Thumb1", suffix}, context.temp_allocator)), start, choices[0], tip}
	volume := rig_body_visibility(character, height * 0.00001)
	if !rig_thumb_fitting_contained(volume, chain, height) {
		return false
	}
	landmark, _ := rig_anatomy_find(anatomy, role)
	landmark.position = choices[0]
	rig_anatomy_put(anatomy, landmark)
	return true
}

@(private = "file")
find_loops :: proc(mesh: Rig_Mesh_Part, start, tip: [3]f32, height: f32) -> []Loop {
	length := rig_distance(start, tip)
	axis := (tip - start) / length
	along :: proc(p, start, axis: [3]f32, length: f32) -> f32 {
		return rig_dot(p - start, axis) / length
	}
	local :: proc(p, start, tip, axis: [3]f32, length, height: f32) -> bool {
		a := rig_dot(p - start, axis) / length
		return a > 0.12 && a < 1.15 && rig_distance(p, rig_closest_on_segment(p, start, tip)) < height * 0.02
	}
	// Nodes by position, in first-seen order; neighbour lists without repeats.
	node_of := make(map[[3]f32]int, 256, context.temp_allocator)
	positions := make([dynamic][3]f32, 0, 256, context.temp_allocator)
	graph := make([dynamic][dynamic]int, 0, 256, context.temp_allocator)
	add_node :: proc(p: [3]f32, node_of: ^map[[3]f32]int, positions: ^[dynamic][3]f32, graph: ^[dynamic][dynamic]int) -> int {
		if k, ok := node_of[p]; ok {
			return k
		}
		k := len(positions)
		node_of[p] = k
		append(positions, p)
		append(graph, make([dynamic]int, 0, 4, context.temp_allocator))
		return k
	}
	add_edge :: proc(list: ^[dynamic]int, n: int) {
		for x in list {
			if x == n {
				return
			}
		}
		append(list, n)
	}
	for i := 0; i + 2 < len(mesh.triangles); i += 3 {
		for edge in 0 ..< 3 {
			a := mesh.vertices[mesh.triangles[i + edge]]
			b := mesh.vertices[mesh.triangles[i + (edge + 1) % 3]]
			if a == b || !local(a, start, tip, axis, length, height) || !local(b, start, tip, axis, length, height) || abs(rig_dot(rig_normalize(b - a), axis)) >= 0.5 {
				continue
			}
			ka := add_node(a, &node_of, &positions, &graph)
			kb := add_node(b, &node_of, &positions, &graph)
			add_edge(&graph[ka], kb)
			add_edge(&graph[kb], ka)
		}
	}
	loops := make([dynamic]Loop, 0, 4, context.temp_allocator)
	seen := make([]bool, len(positions), context.temp_allocator)
	in_group := make([]bool, len(positions), context.temp_allocator)
	group := make([dynamic]int, 0, 32, context.temp_allocator)
	for seed in 0 ..< len(positions) {
		if seen[seed] {
			continue
		}
		seen[seed] = true
		clear(&group)
		append(&group, seed)
		for head := 0; head < len(group); head += 1 {
			for n in graph[group[head]] {
				if !seen[n] {
					seen[n] = true
					append(&group, n)
				}
			}
		}
		for k in group {
			in_group[k] = true
		}
		for {
			removed := false
			for i := len(group) - 1; i >= 0; i -= 1 {
				k := group[i]
				inside := 0
				for n in graph[k] {
					if in_group[n] {
						inside += 1
					}
				}
				if inside < 2 {
					removed = true
				}
			}
			if !removed {
				break
			}
			// Remove every current leaf at once, as the library does.
			leaves := make([dynamic]int, 0, 8, context.temp_allocator)
			for k in group {
				inside := 0
				for n in graph[k] {
					if in_group[n] {
						inside += 1
					}
				}
				if inside < 2 {
					append(&leaves, k)
				}
			}
			for k in leaves {
				in_group[k] = false
			}
			kept := 0
			for k in group {
				if in_group[k] {
					group[kept] = k
					kept += 1
				}
			}
			resize(&group, kept)
		}
		count := len(group)
		lo_along, hi_along := math.INF_F32, math.NEG_INF_F32
		center: [3]f32
		for k in group {
			a := along(positions[k], start, axis, length)
			lo_along = min(lo_along, a)
			hi_along = max(hi_along, a)
			center += positions[k]
		}
		for k in group {
			in_group[k] = false
		}
		if count < 3 || count > 24 || hi_along - lo_along > 0.4 {
			continue
		}
		center /= f32(count)
		u := rig_normalize(rig_cross(axis, abs(axis.y) < 0.9 ? [3]f32{0, 1, 0} : [3]f32{1, 0, 0}))
		v := rig_cross(axis, u)
		angles := make([]f32, count, context.temp_allocator)
		for k, i in group {
			angles[i] = libc.atan2(rig_dot(positions[k] - center, v), rig_dot(positions[k] - center, u))
		}
		slice.sort(angles)
		gap: f32 = math.NEG_INF_F32
		for i in 0 ..< count {
			g := i == count - 1 ? angles[0] + math.TAU - angles[i] : angles[i + 1] - angles[i]
			gap = max(gap, g)
		}
		if gap > 2.2 {
			continue
		}
		append(&loops, Loop{center, along(center, start, axis, length), count})
	}
	return loops[:]
}

// FingerAlignment.Refine: non-thumb chains centered on their own sections.
// Returns how many chains changed.
rig_finger_alignment_refine :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side) -> int {
	chains := make([dynamic][4]string, 0, 4, context.temp_allocator)
	for finger in RIG_FINGERS[1:] {
		roles := finger_chain_roles(finger, side)
		valid := true
		for r in roles {
			p, ok := rig_anatomy_find(anatomy, r)
			if !ok || p.corrected || p.confidence < 0.35 {
				valid = false
			}
		}
		if valid {
			append(&chains, roles)
		}
	}
	if len(chains) == 0 {
		return 0
	}
	wrist := rig_anatomy_get(anatomy, rig_role("Hand", side, context.temp_allocator))
	h := anatomy.height
	reach: f32 = math.NEG_INF_F32
	for roles in chains {
		for r in roles {
			reach = max(reach, rig_distance(wrist, rig_anatomy_get(anatomy, r)))
		}
	}
	reach += h * 0.035
	local := hand_surface(character, wrist, reach)
	volume := rig_body_visibility(character, h * 0.00001)
	changed := 0
	for roles in chains {
		previous: [4][3]f32
		for r, i in roles {
			previous[i] = rig_anatomy_get(anatomy, r)
		}
		fitted, ok := finger_fit(&local, volume, wrist, previous, h).?
		if !ok {
			continue
		}
		for i in 0 ..< 3 {
			landmark, _ := rig_anatomy_find(anatomy, roles[i])
			landmark.position = fitted[i]
			rig_anatomy_put(anatomy, landmark)
		}
		changed += 1
	}
	return changed
}

// The body triangles whose bounds come within radius of the wrist.
@(private = "file")
hand_surface :: proc(character: ^Rig_Character, wrist: [3]f32, radius: f32) -> Rig_Character {
	parts := make([dynamic]Rig_Mesh_Part, 0, 4, context.temp_allocator)
	squared := radius * radius
	for mesh in character.meshes {
		if mesh.kind != .Body {
			continue
		}
		triangles := make([dynamic]i32, 0, 1024, context.temp_allocator)
		for i := 0; i + 2 < len(mesh.triangles); i += 3 {
			a, b, c := mesh.vertices[mesh.triangles[i]], mesh.vertices[mesh.triangles[i + 1]], mesh.vertices[mesh.triangles[i + 2]]
			nearest := rig_vclamp(wrist, rig_vmin(a, rig_vmin(b, c)), rig_vmax(a, rig_vmax(b, c)))
			if rig_distance_sq(nearest, wrist) > squared {
				continue
			}
			append(&triangles, mesh.triangles[i], mesh.triangles[i + 1], mesh.triangles[i + 2])
		}
		if len(triangles) > 0 {
			append(&parts, Rig_Mesh_Part{name = mesh.name, vertices = mesh.vertices, triangles = triangles[:], kind = .Body})
		}
	}
	return {meshes = parts[:]}
}

@(private = "file")
finger_fit :: proc(local: ^Rig_Character, volume: ^Rig_Surface_Visibility, wrist: [3]f32, previous: [4][3]f32, h: f32) -> Maybe([4][3]f32) {
	tip := previous[3]
	inward := wrist - tip
	if rig_length_sq(inward) < h * h * 0.000001 {
		return nil
	}
	axis := rig_normalize(inward)
	center := tip
	step := h * 0.0015
	path := make([dynamic][3]f32, 0, 80, context.temp_allocator)
	append(&path, tip)
	radii := make([dynamic]f32, 0, 80, context.temp_allocator)
	areas := make([dynamic]f32, 0, 80, context.temp_allocator)
	ended := false
	for _ in 0 ..< 75 {
		seed := center + axis * step
		section: Maybe(Rig_Section)
		for offset in ([5]f32{0, 0.15, -0.15, 0.35, -0.35}) {
			distance := math.INF_F32
			for s in rig_mesh_sections_cut(local, seed + axis * (step * offset), axis, h * 0.035, h * 0.00001, context.temp_allocator) {
				if s.radius > h * 0.0007 && s.radius < h * 0.016 && rig_distance(s.center, seed) < h * 0.018 {
					if d := rig_distance_sq(s.center, seed); d < distance {
						distance = d
						section = s
					}
				}
			}
			if _, found := section.?; found {
				break
			}
		}
		s, found := section.?
		if !found {
			ended = true
			break
		}
		difference := s.center - center
		if len(path) > 1 && rig_length(difference) > h * 0.006 {
			ended = true
			break
		}
		if len(path) > 5 {
			recent := areas[max(0, len(areas) - 3):]
			average: f32 = 0
			for a in recent {
				average += a
			}
			average /= f32(len(recent))
			if s.area > average * 1.8 {
				ended = true
				break
			}
		}
		if len(path) > 2 && rig_surface_visibility_blocked(volume, center, s.center, h * 0.00001) {
			ended = true
			break
		}
		if rig_length_sq(difference) < 1e-12 {
			return nil
		}
		tangent := rig_normalize(difference)
		if len(path) > 1 && rig_dot(axis, tangent) < 0.3 {
			ended = true
			break
		}
		center = s.center
		append(&path, center)
		append(&radii, s.radius)
		append(&areas, s.area)
		if len(path) > 2 {
			axis = rig_normalize(rig_lerp(axis, tangent, 0.25))
		}
		if rig_distance(center, tip) > rig_length(inward) * 0.8 {
			return nil
		}
	}
	if len(path) < 8 || !ended {
		return nil
	}
	extension := center + axis * radii[len(radii) - 1] * 0.5
	if rig_surface_visibility_contains(volume, extension, h * 0.00001) && !rig_surface_visibility_blocked(volume, center, extension, h * 0.00001) {
		append(&path, extension)
	}
	slice.reverse(path[:])
	distances := make([]f32, len(path), context.temp_allocator)
	for i in 1 ..< len(path) {
		distances[i] = distances[i - 1] + rig_distance(path[i - 1], path[i])
	}
	coverage := rig_distance(path[0], tip) / rig_distance(previous[0], tip)
	if coverage < 0.6 {
		return nil
	}
	retain_base := coverage < 0.85
	Projection :: struct {
		point:  [3]f32,
		offset: f32,
	}
	project :: proc(point: [3]f32, path: [][3]f32, distances: []f32) -> Projection {
		best := math.INF_F32
		offset: f32 = 0
		result := point
		for i in 1 ..< len(path) {
			closest := rig_closest_on_segment(point, path[i - 1], path[i])
			distance := rig_distance_sq(point, closest)
			if distance >= best {
				continue
			}
			best = distance
			result = closest
			offset = distances[i - 1] + rig_distance(closest, path[i - 1])
		}
		return {result, offset}
	}
	first, take := retain_base ? 1 : 0, retain_base ? 2 : 3
	mean_offset: f32 = 0
	previous_points := previous
	for p in previous_points[first:first + take] {
		mean_offset += rig_distance(p, project(p, path[:], distances).point)
	}
	if mean_offset / f32(take) < h * 0.00025 {
		return nil
	}
	fitted: [4][3]f32
	total := distances[len(distances) - 1]
	for f, k in ([4]f32{0, 0.5, 0.78, 1}) {
		target := total * f
		i := -1
		for d, j in distances {
			if d >= target {
				i = j
				break
			}
		}
		if i <= 0 {
			fitted[k] = path[0]
			continue
		}
		fitted[k] = rig_lerp(path[i - 1], path[i], (target - distances[i - 1]) / max(distances[i] - distances[i - 1], 1e-8))
	}
	if retain_base {
		fitted[0] = previous[0]
	}
	if rig_distance(previous[0], tip) >= rig_distance(fitted[0], tip) * 0.6 {
		second := project(previous[1], path[:], distances)
		third := project(previous[2], path[:], distances)
		if second.offset < h * 0.001 || third.offset - second.offset < h * 0.001 || total - third.offset < h * 0.001 {
			return nil
		}
		fitted[1] = second.point
		fitted[2] = third.point
	}
	for bone in 0 ..< 3 {
		for sample in 0 ..< 9 {
			if !rig_surface_visibility_contains(volume, rig_lerp(fitted[bone], fitted[bone + 1], f32(sample) / 9), h * 0.00001) {
				return nil
			}
		}
	}
	return fitted
}

// SparseFingerFitting.Refine: short cap-derived chains extended from a
// resolved neighbouring knuckle, inside their own finger.
rig_sparse_finger_fitting_refine :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side) {
	chains := make([dynamic][4]string, 0, 4, context.temp_allocator)
	for finger in RIG_FINGERS[1:] {
		roles := finger_chain_roles(finger, side)
		valid := true
		for r in roles {
			p, ok := rig_anatomy_find(anatomy, r)
			if !ok || p.corrected || p.confidence < 0.35 {
				valid = false
			}
		}
		if valid {
			append(&chains, roles)
		}
	}
	frame, has_frame := anatomy.hands[side].?
	if len(chains) < 3 || !has_frame {
		return
	}
	axis := frame.forward
	h := anatomy.height
	chain_length :: proc(a: ^Rig_Anatomy, r: [4]string) -> f32 {
		return rig_distance(rig_anatomy_get(a, r[0]), rig_anatomy_get(a, r[3]))
	}
	reference := chains[0]
	for r in chains {
		if chain_length(anatomy, r) > chain_length(anatomy, reference) {
			reference = r
		}
	}
	longest := chain_length(anatomy, reference)
	knuckle := rig_dot(rig_anatomy_get(anatomy, reference[0]), axis)
	volume := rig_body_visibility(character, h * 1e-5)
	surface := rig_body_vertices(character, context.temp_allocator)
	for roles in chains {
		if chain_length(anatomy, roles) > longest * 0.65 {
			continue
		}
		tip := rig_anatomy_get(anatomy, roles[3])
		extension := rig_dot(tip, axis) - knuckle
		if extension <= chain_length(anatomy, roles) * 1.25 || extension > longest * 1.25 {
			continue
		}
		root := tip - axis * extension
		local := make([dynamic][3]f32, 0, 256, context.temp_allocator)
		points: for p in surface {
			if rig_distance(p, rig_closest_on_segment(p, root, tip)) >= h * 0.015 {
				continue
			}
			own := rig_length_sq(rig_cross(p - tip, axis))
			for other in chains {
				if other == roles {
					continue
				}
				if !(own <= rig_length_sq(rig_cross(p - rig_anatomy_get(anatomy, other[3]), axis))) {
					continue points
				}
			}
			append(&local, p)
		}
		fitted: [4][3]f32
		for t, k in ([4]f32{0, 0.5, 0.78, 1}) {
			seed := rig_lerp(root, tip, t)
			fitted[k] = t == 1 || len(local) < 4 ? seed : rig_body_detector_refine_center(local[:], seed, axis, h * 0.006)
		}
		inside := true
		check: for b in 0 ..< 3 {
			for s in 0 ..< 10 {
				if !rig_surface_visibility_contains(volume, rig_lerp(fitted[b], fitted[b + 1], f32(s) / 10), h * 1e-5) {
					inside = false
					break check
				}
			}
		}
		if !inside {
			continue
		}
		for joint in 0 ..< 3 {
			landmark, _ := rig_anatomy_find(anatomy, roles[joint])
			landmark.position = fitted[joint]
			rig_anatomy_put(anatomy, landmark)
		}
	}
}
