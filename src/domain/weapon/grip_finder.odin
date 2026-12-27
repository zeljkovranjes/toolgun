package weapon

import "core:fmt"
import "core:math"
import "core:slice"

// Where hands belong from the weapon's own geometry (GripFinder): the pistol
// grip below the receiver behind the trigger, the handguard ahead of the
// magazine, a melee weapon's handle. +X forward, +Y left, +Z up.

@(private = "file")
PALM_WRAP_DEGREES :: f32(70)

find_grips :: proc(a: ^Weapon_Analysis) {
	if bvh_empty(weapon_bvh(a)) {
		return
	}
	if analysis_bladed(a) {
		find_melee_grips(a)
		return
	}
	if a.type.type == .Throwable {
		if p, ok := throw_grip(a); ok {
			a.primary = p
		}
		return
	}
	primary, ok := find_pistol_grip(a)
	if !ok {
		primary, ok = bar_grip(a)
	}
	if !ok {
		primary, ok = fallback_primary(a)
	}
	if ok {
		a.primary = primary
	}
	support_candidates(a)
	if len(a.support_areas) > 0 {
		a.support = a.support_areas[0]
	}
}

// A part's triangles: its bone's subtree, or its meshes.
part_triangles :: proc(a: ^Weapon_Analysis, part: ^Part_Detection, allocator := context.temp_allocator) -> []int {
	mesh := a.asset.mesh
	s := a.asset.skeleton
	bone := part.bone != "" ? index_of(s, part.bone) : -1
	mesh_parts := make([dynamic]int, context.temp_allocator)
	for n in part.meshes {
		for pn, i in mesh.part_names {
			if pn == n {
				append(&mesh_parts, i)
				break
			}
		}
	}
	bones: []bool
	if bone >= 0 {
		bones = make([]bool, len(s.bones), context.temp_allocator)
		bones[bone] = true
		for b, i in s.bones {
			if b.parent >= 0 && bones[b.parent] {
				bones[i] = true
			}
		}
	}
	out := make([dynamic]int, allocator)
	for t in a.weapon_triangles {
		tb := triangle_bone(mesh, t)
		if (bones != nil && tb >= 0 && bones[tb]) || slice.contains(mesh_parts[:], int(mesh.triangle_part[t])) {
			append(&out, t)
		}
	}
	return out[:]
}

@(private = "file")
without_parts :: proc(a: ^Weapon_Analysis, kinds: bit_set[Part_Kind]) -> []int {
	excluded := make(map[int]bool, 64, context.temp_allocator)
	for &p in a.parts {
		if p.kind in kinds {
			for t in part_triangles(a, &p) {
				excluded[t] = true
			}
		}
	}
	out := make([dynamic]int, context.temp_allocator)
	for t in a.weapon_triangles {
		if !(t in excluded) {
			append(&out, t)
		}
	}
	return out[:]
}

@(private = "file")
frame_profile :: proc(a: ^Weapon_Analysis) -> Shape_Profile {
	tris := without_parts(a, {.Magazine, .Foregrip, .Pump})
	return len(tris) > 0 ? profile_build(a.asset.mesh, tris, allocator = context.temp_allocator) : a.profile
}

@(private = "file")
frame_triangles :: proc(a: ^Weapon_Analysis) -> []int {
	tris := without_parts(a, {.Magazine, .Foregrip, .Pump, .Trigger})
	return len(tris) > 0 ? tris : a.weapon_triangles
}

@(private = "file")
Run :: struct {
	start, end: int,
	// Where the handle leaves the gun above it.
	top:        f32,
}

@(private = "file")
runs_below :: proc(p: Shape_Profile, level: f32, min_len: int) -> []Run {
	runs := make([dynamic]Run, context.temp_allocator)
	start := -1
	for i in 0 ..= p.count {
		on := i < p.count && p_has(p, i) && p.bottom[i] < level
		if on && start < 0 {
			start = i
		} else if !on && start >= 0 {
			if i - start >= min_len {
				append(&runs, Run{start, i - 1, 0})
			}
			start = -1
		}
	}
	return runs[:]
}

// The widest a handle's drop is, in: wider ones are a receiver with its
// handle, or a stock.
@(private = "file")
HANDLE_MAX_WIDTH :: f32(4)
// The most between a pistol grip and the magazine ahead of it (inches).
@(private = "file")
TRIGGER_GUARD :: f32(4.6)

// The handles under drops wider than one, looked for lower down, where each
// stands alone: a rifle's lower receiver hangs below its handguard, and the
// two read as one drop.
@(private = "file")
handles_under :: proc(p: Shape_Profile, wide: []Run, receiver_bottom, drop: f32) -> []Run {
	out := make([dynamic]Run, context.temp_allocator)
	for run in wide {
		if f32(run.end - run.start + 1) * p.bin_width <= HANDLE_MAX_WIDTH {
			continue
		}
		deepest := F32_MAX
		for i in run.start ..= run.end {
			if p_has(p, i) {
				deepest = min(deepest, p.bottom[i])
			}
		}
		for level := receiver_bottom - drop - 0.25; level > deepest + 0.9; level -= 0.25 {
			found := false
			for part in runs_below(p, level, 2) {
				if part.start >= run.start && part.end <= run.end && f32(part.end - part.start + 1) * p.bin_width <= HANDLE_MAX_WIDTH {
					low := F32_MAX
					for i in part.start ..= part.end {
						if p_has(p, i) {
							low = min(low, p.bottom[i])
						}
					}
					if level - low > 1.2 {
						append(&out, Run{part.start, part.end, level})
						found = true
					}
				}
			}
			if found {
				break
			}
		}
	}
	return out[:]
}

// The drop most like a handle, how much like one, and its depth.
@(private = "file")
best_handle :: proc(a: ^Weapon_Analysis, p: Shape_Profile, runs: []Run) -> (best_run: Run, best_score, best_depth: f32, best_reason: string) {
	length := analysis_length(a)
	trigger := analysis_part(a, .Trigger)
	mag := analysis_part(a, .Magazine)
	pistol_like := length < 14
	best_run = {-1, -1, 0}
	best_score = -F32_MAX
	for run in runs {
		x0 := p_x(p, run.start)
		x1 := p_x(p, run.end)
		width := x1 - x0 + p.bin_width
		cx := (x0 + x1) * 0.5
		deepest := F32_MAX
		for i in run.start ..= run.end {
			if p_has(p, i) {
				deepest = min(deepest, p.bottom[i])
			}
		}
		depth := run.top - deepest
		score := min(depth, 6) * 0.8
		why := fmt.tprintf("handle below the receiver (%s in)", num1(depth))
		score -= abs(clamp(width, 0.8, 3.2) - width) * 1.2
		if trigger != nil {
			behind := trigger.center.x - cx
			outside: f32 = behind < -1 ? -1 - behind : behind > 4.5 ? behind - 4.5 : 0
			score += 2 - outside
			if outside == 0 {
				why = fmt.tprintf("%s, behind the trigger", why)
			}
		}
		if !pistol_like {
			if x0 < p.min_x + length * 0.12 {
				score -= 3
			}
			if mag != nil && cx > mag.center.x {
				score -= 2
			}
			if width > 5 {
				score -= 2
			}
		}
		if score > best_score {
			best_score = score
			best_run = run
			best_depth = depth
			best_reason = why
		}
	}
	return
}

@(private = "file")
find_pistol_grip :: proc(a: ^Weapon_Analysis) -> (Grip_Candidate, bool) {
	p := frame_profile(a)
	frame := bvh_build(&a.asset.mesh, frame_triangles(a), context.temp_allocator)
	length := analysis_length(a)
	bore_z := a.bore_start.z
	from := p_bin(p, p.min_x + length * 0.2)
	to := p_bin(p, p.min_x + length * 0.8)
	receiver_bottom := p_percentile(p, .Bottom, length < 14 ? 0.75 : 0.6, from, to)
	drop := max(0.9, min(2.5, (bore_z - receiver_bottom) * 0.8))
	runs := runs_below(p, receiver_bottom - drop, 2)
	if len(runs) == 0 {
		return {}, false
	}
	for &run in runs {
		run.top = receiver_bottom
	}
	trigger := analysis_part(a, .Trigger)
	pistol_like := length < 14
	chosen, best_score, depth, best_reason := best_handle(a, p, runs)
	// A shallow bump and no trigger to say it is the grip: the M4A1's stock
	// was taken for it, its real one lost in the drop of its receiver.
	handles := runs
	if !pistol_like && trigger == nil && depth < 1.5 {
		under := handles_under(p, runs, receiver_bottom, drop)
		if run, score, deeper, why := best_handle(a, p, under); run.start >= 0 && deeper > max(depth, 1.5) {
			chosen, best_score, best_reason = run, score, why
			handles = under
		}
	}
	if !pistol_like && trigger == nil && analysis_part(a, .Magazine) == nil && chosen.start >= 0 {
		// Nothing says which part is which: the deepest drop is the magazine
		// when another handle hangs right behind it, across a trigger guard. A
		// bullpup's magazine is further from its grip. Where the guard joins
		// them into one drop they are told apart lower down.
		if p_x(p, chosen.end) - p_x(p, chosen.start) > HANDLE_MAX_WIDTH + 1 && p_x(p, chosen.start) >= p.min_x + length * 0.12 {
			handles = handles_under(p, {chosen}, receiver_bottom, drop)
			if run, score, _, why := best_handle(a, p, handles); run.start >= 0 {
				chosen, best_score, best_reason = run, score, why
			}
		}
		for run in handles {
			gap := p_x(p, chosen.start) - p_x(p, run.end)
			width := p_x(p, run.end) - p_x(p, run.start) + p.bin_width
			if run.end >= chosen.start || gap > TRIGGER_GUARD || width < 0.8 || width > HANDLE_MAX_WIDTH || p_x(p, run.start) < p.min_x + length * 0.12 {
				continue
			}
			deepest := F32_MAX
			for i in run.start ..= run.end {
				if p_has(p, i) {
					deepest = min(deepest, p.bottom[i])
				}
			}
			if run.top - deepest >= 1.8 {
				chosen = run
				best_reason = fmt.tprintf("handle below the receiver (%s in), behind the magazine", num1(run.top - deepest))
				break
			}
		}
	}
	if !pistol_like && p_x(p, chosen.start) < p.min_x + length * 0.12 && p_x(p, chosen.end) - p_x(p, chosen.start) > 5 {
		return stock_wrist(a, frame, p, trigger)
	}
	grip_bottom := F32_MAX
	for i in chosen.start ..= chosen.end {
		if p_has(p, i) {
			grip_bottom = min(grip_bottom, p.bottom[i])
		}
	}
	axis := grip_axis(frame, a, p, chosen, chosen.top, grip_bottom)
	contact_z := chosen.top - (chosen.top - grip_bottom) * 0.32
	reaching := make([dynamic]int, context.temp_allocator)
	for i in chosen.start ..= chosen.end {
		if p_has(p, i) && p.bottom[i] <= contact_z {
			append(&reaching, i)
		}
	}
	prof_x0 := len(reaching) > 0 ? p_x(p, reaching[0]) : p_x(p, chosen.start)
	prof_x1 := len(reaching) > 0 ? p_x(p, reaching[len(reaching) - 1]) : p_x(p, chosen.end)
	prof_mid := len(reaching) > 0 ? reaching[len(reaching) / 2] : (chosen.start + chosen.end) / 2
	profile_center := Vec3{(prof_x0 + prof_x1) * 0.5, p_has(p, prof_mid) ? (p.left[prof_mid] + p.right[prof_mid]) * 0.5 : a.bore_start.y, contact_z}
	ray_center, has_ray := section_center(frame, a, contact_z, prof_x0 - 0.5, prof_x1 + 0.5)
	center, inside_ok := inside_center(frame, prof_x0 - 0.5, prof_x1 + 0.5, profile_center.y, contact_z)
	if !inside_ok {
		center = has_ray && ray_center.x >= prof_x0 - p.bin_width && ray_center.x <= prof_x1 + p.bin_width ? ray_center : profile_center
	}
	back := normalize(-UNIT_X - axis * dot(-UNIT_X, axis))
	right := normalize(cross(axis, back))
	if right.y > 0 {
		right = -right
	}
	r := rad(PALM_WRAP_DEGREES)
	dir := normalize(back * math.cos(r) + right * math.sin(r))
	surface: Grip_Surface
	ok: bool
	if bvh_inside(frame, center, 60) {
		surface, ok = probe_from_inside(frame, center, dir, axis)
		// With a magazine and springs in it the first wall met is one of
		// theirs: the hand is on the last one, just outside of it.
		if h, hit := bvh_raycast(frame, center + dir * 1.6, -dir, 1.6); ok && hit && distance(h.point, center) > distance(surface.contact, center) + .08 {
			surface = surface_measure(frame, h.point, dot(h.normal, dir) < 0 ? -h.normal : h.normal, h.triangle, axis)
		}
	} else if h, hit := bvh_raycast(frame, center + dir * 3, -dir, 3); hit {
		// From outside: in a hollow one the first wall met is its inner side.
		surface, ok = surface_measure(frame, h.point, dot(h.normal, dir) < 0 ? -h.normal : h.normal, h.triangle, axis), true
	}
	if !ok {
		surface, ok = surface_from_point(frame, center + dir * 3, axis)
	}
	if !ok {
		return {}, false
	}
	along := axis - surface.normal * dot(axis, surface.normal)
	if length_sq(along) > 1e-4 {
		surface.axis = normalize(along)
	}
	confidence := clamp(0.45 + best_score * 0.08, 0.3, 0.95)
	return {surface = surface, style = .Wrap, confidence = confidence, reason = clone_str(best_reason)}, true
}

@(private = "file")
stock_wrist :: proc(a: ^Weapon_Analysis, frame: Mesh_Bvh, p: Shape_Profile, trigger: ^Part_Detection) -> (Grip_Candidate, bool) {
	tx := trigger != nil ? trigger.center.x : p.min_x + analysis_length(a) * 0.38
	best := -1
	best_score := F32_MAX
	for i in p_bin(p, tx - 4) ..= p_bin(p, tx - 1) {
		if !p_has(p, i) {
			continue
		}
		score := p_height(p, i) + abs(p_x(p, i) - (tx - 2)) * 0.6
		if score < best_score {
			best_score = score
			best = i
		}
	}
	if best < 0 {
		return {}, false
	}
	x := p_x(p, best)
	y := (p.left[best] + p.right[best]) * 0.5
	center := Vec3{x, y, (p.top[best] + p.bottom[best]) * 0.5}
	hits := bvh_raycast_all(frame, {x, y, p.bottom[best] - 2}, UNIT_Z, p_height(p, best) + 4)
	for h := 0; h + 1 < len(hits); h += 2 {
		thick := hits[h + 1].point.z - hits[h].point.z
		if thick >= 0.5 && thick <= 3.2 {
			center = {x, y, (hits[h].point.z + hits[h + 1].point.z) * 0.5}
			break
		}
	}
	back := p_bin(p, x - 1.5)
	fore := p_bin(p, x + 1.5)
	axis := UNIT_X
	if p_has(p, back) && p_has(p, fore) {
		axis = normalize(Vec3{p_x(p, fore) - p_x(p, back), 0, (p.top[fore] + p.bottom[fore] - p.top[back] - p.bottom[back]) * 0.5})
	}
	surface, ok := probe_from_inside(frame, center, normalize(Vec3{0, -1, 0.35}), axis)
	if !ok {
		surface, ok = surface_from_point(frame, center - UNIT_Y * 2, axis)
	}
	if !ok {
		return {}, false
	}
	return {surface = surface, style = .Wrap, confidence = 0.6, reason = "wrist of the stock (no pistol grip)"}, true
}

@(private = "file")
inside_center :: proc(bvh: Mesh_Bvh, x0, x1, y, z: f32) -> (Vec3, bool) {
	N :: 24
	best_start, best_len, start := -1, 0, -1
	for i in 0 ..= N {
		at := Vec3{x0 + (x1 - x0) * (f32(i) + 0.5) / N, y, z}
		inside := i < N && (bvh_inside(bvh, at, 60) || between_walls(bvh, at))
		if inside && start < 0 {
			start = i
		}
		if !inside && start >= 0 {
			if i - start > best_len {
				best_len = i - start
				best_start = start
			}
			start = -1
		}
	}
	if best_len == 0 {
		return {}, false
	}
	mid := f32(best_start) + f32(best_len) * 0.5
	return {x0 + (x1 - x0) * mid / N, y, z}, true
}

// In a hollow grip: a wall on either side of the point. Beside a trigger, in
// its guard, there is none.
@(private = "file")
between_walls :: proc(bvh: Mesh_Bvh, at: Vec3) -> bool {
	_, left := bvh_raycast(bvh, at, UNIT_Y, 1.2)
	_, right := bvh_raycast(bvh, at, -UNIT_Y, 1.2)
	return left && right
}

@(private = "file")
section_center :: proc(bvh: Mesh_Bvh, a: ^Weapon_Analysis, z, x0, x1: f32) -> (Vec3, bool) {
	y := a.bore_start.y
	back, ok_b := bvh_raycast(bvh, {x0 - 4, y, z}, UNIT_X, x1 - x0 + 8)
	front, ok_f := bvh_raycast(bvh, {x1 + 4, y, z}, -UNIT_X, x1 - x0 + 8)
	if !ok_b || !ok_f || front.point.x <= back.point.x {
		return {}, false
	}
	cx := (back.point.x + front.point.x) * 0.5
	l, ok_l := bvh_raycast(bvh, {cx, y + 6, z}, -UNIT_Y, 12)
	r, ok_r := bvh_raycast(bvh, {cx, y - 6, z}, UNIT_Y, 12)
	cy := ok_l && ok_r ? (l.point.y + r.point.y) * 0.5 : y
	return {cx, cy, z}, true
}

@(private = "file")
grip_axis :: proc(bvh: Mesh_Bvh, a: ^Weapon_Analysis, p: Shape_Profile, run: Run, top, bottom: f32) -> Vec3 {
	x0 := p_x(p, run.start) - 0.5
	x1 := p_x(p, run.end) + 0.5
	upper, ok_u := section_center(bvh, a, top - (top - bottom) * 0.15, x0, x1)
	lower, ok_l := section_center(bvh, a, bottom + (top - bottom) * 0.15, x0, x1)
	if ok_u && ok_l && distance(upper, lower) > 0.5 {
		d := normalize(upper - lower)
		if d.z > 0.7 {
			return d
		}
	}
	return normalize(Vec3{0.28, 0, 1})
}

// Casts from inside a part outward and measures where the ray leaves it.
probe_from_inside :: proc(bvh: Mesh_Bvh, inside, direction: Vec3, axis_hint: Maybe(Vec3)) -> (Grip_Surface, bool) {
	h, ok := bvh_raycast(bvh, inside, direction, 12)
	if !ok {
		return {}, false
	}
	outward := -h.normal
	if dot(outward, direction) < 0 {
		outward = -outward
	}
	return surface_measure(bvh, h.point, outward, h.triangle, axis_hint), true
}

@(private = "file")
bar_grip :: proc(a: ^Weapon_Analysis) -> (Grip_Candidate, bool) {
	trigger := analysis_part(a, .Trigger)
	if trigger == nil {
		return {}, false
	}
	frame := bvh_build(&a.asset.mesh, frame_triangles(a), context.temp_allocator)
	x := trigger.center.x - 1.6
	start := Vec3{x, a.bore_start.y, a.weapon_bounds.min.z - 2}
	hits := bvh_raycast_all(frame, start, UNIT_Z, b_size(a.weapon_bounds).z + 4)
	if len(hits) < 2 {
		return {}, false
	}
	z0 := hits[0].point.z
	z1 := hits[1].point.z
	thickness := z1 - z0
	if thickness < 0.4 || thickness > 3 || z1 > a.bore_start.z {
		return {}, false
	}
	center := Vec3{x, a.bore_start.y, (z0 + z1) * 0.5}
	surface, ok := probe_from_inside(frame, center, normalize(Vec3{0, -1, -0.3}), UNIT_X)
	if !ok {
		return {}, false
	}
	raked := normalize(Vec3{0.35, 0, 1})
	along := raked - surface.normal * dot(raked, surface.normal)
	if length_sq(along) > 1e-4 {
		surface.axis = normalize(along)
	}
	return {surface = surface, style = .Wrap, confidence = 0.5, reason = fmt.aprintf("bar behind the trigger (%s in thick)", num1(thickness))}, true
}

@(private = "file")
fallback_primary :: proc(a: ^Weapon_Analysis) -> (Grip_Candidate, bool) {
	length := analysis_length(a)
	x := a.weapon_bounds.min.x + length * (length < 14 ? 0.3 : 0.35)
	bvh := weapon_bvh(a)
	below := Vec3{x, a.bore_start.y, a.weapon_bounds.min.z - 2}
	hit, ok := bvh_raycast(bvh, below, UNIT_Z, b_size(a.weapon_bounds).z + 4)
	if !ok {
		return {}, false
	}
	s := surface_measure(bvh, hit.point, -UNIT_Z, hit.triangle, UNIT_X)
	return {surface = s, style = .Wrap, confidence = 0.25, reason = "no pistol grip found; using the underside"}, true
}

@(private = "file")
support_candidates :: proc(a: ^Weapon_Analysis) {
	list := make([dynamic]Grip_Candidate, context.temp_allocator)
	t := a.type.type
	bvh := weapon_bvh(a)
	if fg := analysis_part(a, .Foregrip); fg != nil {
		if s, ok := probe_from_inside(bvh, fg.center, normalize(Vec3{-0.6, 0.6, 0}), UNIT_Z); ok {
			append(&list, Grip_Candidate{surface = s, style = .Wrap, confidence = clamp(fg.confidence, 0.4, 0.95), reason = "foregrip"})
		}
	}
	if pump := analysis_part(a, .Pump); pump != nil {
		if s, ok := probe_from_inside(bvh, pump.center, normalize(Vec3{0, 0.55, -1}), UNIT_X); ok {
			append(&list, Grip_Candidate{surface = s, style = .Pump, confidence = clamp(pump.confidence, 0.4, 0.95), reason = "pump"})
		}
	}
	if t == .Pistol || t == .Revolver || (analysis_length(a) < 12 && t == .Custom) {
		if primary, ok := a.primary.?; ok {
			if s, ok2 := probe_from_inside(bvh, primary.surface.center, normalize(Vec3{0.15, 1, -0.2}), primary.surface.axis); ok2 {
				append(&list, Grip_Candidate{surface = s, style = .Overlay, confidence = 0.7, reason = "two-handed pistol grip"})
			}
		}
	} else if hg, ok := handguard(a); ok {
		if analysis_part(a, .Foregrip) == nil {
			if fg, found := vertical_foregrip(a); found {
				append(&list, fg)
			}
		}
		append(&list, hg)
	}
	if mag := analysis_part(a, .Magazine); mag != nil && t != .Pistol && t != .Revolver {
		tris := part_triangles(a, mag)
		if len(tris) > 0 {
			top := -F32_MAX
			for tri in tris {
				x, y, z := triangle(a.asset.mesh, tri)
				top = max(top, max(x.z, max(y.z, z.z)))
			}
			inside := Vec3{mag.center.x, mag.center.y, min(top - 0.6, (top + mag.center.z) * 0.5)}
			if s, ok := probe_from_inside(bvh, inside, normalize(Vec3{0.2, 1, -0.3}), UNIT_Z); ok {
				append(&list, Grip_Candidate{surface = s, style = .Wrap, confidence = 0.35, reason = "magazine well"})
			}
		}
	}
	slice.stable_sort_by(list[:], proc(x, y: Grip_Candidate) -> bool {return x.confidence > y.confidence})
	append(&a.support_areas, ..list[:])
}

// Where along the weapon the support hand can go: ahead of the magazine
// and trigger, short of the muzzle, near ideal.
@(private = "file")
handguard_span :: proc(a: ^Weapon_Analysis) -> (min_x, max_x, ideal: f32, ok: bool) {
	length := analysis_length(a)
	grip_x := a.weapon_bounds.min.x + length * 0.35
	if primary, has := a.primary.?; has {
		grip_x = primary.surface.center.x
	}
	muzzle_x := a.weapon_bounds.max.x
	if m, has := a.muzzle.?; has {
		muzzle_x = m.model.pos.x
	}
	reach := muzzle_x - grip_x
	if reach < 4 {
		return
	}
	mag_x := grip_x
	if m := analysis_part(a, .Magazine); m != nil {
		mag_x = m.center.x
	}
	trig_x := grip_x
	if tr := analysis_part(a, .Trigger); tr != nil {
		trig_x = tr.center.x
	}
	ahead := max(mag_x, trig_x)
	ideal = grip_x + clamp(reach * 0.45, 5, 16)
	min_x = max(ahead + 2.2, grip_x + 4)
	max_x = muzzle_x - 1.5
	if min_x > max_x {
		// No room ahead of the magazine: the hand goes as far forward as the
		// muzzle's keep-clear zone (forbidden_regions) allows, not 0.5 in
		// from the muzzle, where a short bullpup (the P90, 5.3 in from grip
		// to muzzle) had the left hand squeezed onto it.
		min_x = clamp(ideal, grip_x + 2, max(grip_x + 2, muzzle_x - muzzle_clear_length(a) - 0.5))
		max_x = min_x
	}
	return min_x, max_x, ideal, true
}

// A vertical foregrip found by its shape: a short post hanging at least 2 in
// below the handguard's underside, ahead of the magazine, held wrapped like a
// pistol grip. toolgun's extension: the library finds one only by its part's
// name, and cradles the handguard otherwise, which bends the wrist round the
// post (veresk: 125°).
@(private = "file")
vertical_foregrip :: proc(a: ^Weapon_Analysis) -> (Grip_Candidate, bool) {
	min_x, max_x, _, ok := handguard_span(a)
	if !ok {
		return {}, false
	}
	p := a.profile
	bore_z := a.bore_start.z
	lo, hi := p_bin(p, min_x), p_bin(p, max_x)
	// The handguard's own underside: the median of the bins a little below the bore.
	guard := make([dynamic]f32, context.temp_allocator)
	for i in lo ..= hi {
		if under := bore_z - p.bottom[i]; p_has(p, i) && under >= 0.15 && under <= 4.5 {
			append(&guard, p.bottom[i])
		}
	}
	if len(guard) < 3 {
		return {}, false
	}
	slice.sort(guard[:])
	floor := guard[len(guard) / 2]
	best_start, best_end, best_depth := -1, -1, f32(0)
	// Nothing says which part the magazine is: a post across a trigger guard
	// from the grip that goes lower than it is, not a foregrip.
	magazine_x, grip_bottom := -F32_MAX, F32_MAX
	if primary, has := a.primary.?; has && analysis_part(a, .Magazine) == nil {
		x := primary.surface.center.x
		magazine_x = x + HANDLE_MAX_WIDTH / 2 + TRIGGER_GUARD
		for i in p_bin(p, x - 1) ..= p_bin(p, x + 1) {
			if p_has(p, i) {
				grip_bottom = min(grip_bottom, p.bottom[i])
			}
		}
	}
	start := -1
	for i in lo ..= hi + 1 {
		deep := i <= hi && p_has(p, i) && floor - p.bottom[i] >= 2
		if deep && start < 0 {
			start = i
		}
		if !deep && start >= 0 {
			width := f32(i - start) * p.bin_width
			depth: f32
			for k in start ..< i {
				depth = max(depth, floor - p.bottom[k])
			}
			if width >= 0.6 && width <= 3 && depth > best_depth && (p_x(p, start) > magazine_x || floor - depth > grip_bottom - .3) {
				best_start, best_end, best_depth = start, i - 1, depth
			}
			start = -1
		}
	}
	if best_start < 0 {
		return {}, false
	}
	mid := (best_start + best_end) / 2
	inside := Vec3{p_x(p, mid), (p.left[mid] + p.right[mid]) / 2, floor - best_depth * 0.5}
	s, found := probe_from_inside(weapon_bvh(a), inside, normalize(Vec3{-0.6, 0.6, 0}), UNIT_Z)
	if !found {
		return {}, false
	}
	return {surface = s, style = .Wrap, confidence = 0.7, reason = "vertical foregrip under the handguard"}, true
}

@(private = "file")
handguard :: proc(a: ^Weapon_Analysis) -> (Grip_Candidate, bool) {
	p := a.profile
	min_x, max_x, ideal, ok := handguard_span(a)
	if !ok {
		return {}, false
	}
	x := clamp(ideal, min_x, max_x)
	bore_z := a.bore_start.z
	best_bin := -1
	best_dist := F32_MAX
	for i in p_bin(p, min_x) ..= p_bin(p, max_x) {
		if !p_has(p, i) {
			continue
		}
		under := bore_z - p.bottom[i]
		if under < 0.15 || under > 4.5 {
			continue
		}
		d := abs(p_x(p, i) - x)
		d -= min(p_height(p, i), 3) * 0.8
		if d < best_dist {
			best_dist = d
			best_bin = i
		}
	}
	if best_bin >= 0 {
		x = p_x(p, best_bin)
	}
	bin := p_bin(p, x)
	z_mid := p_has(p, bin) ? (min(bore_z, p.top[bin]) + p.bottom[bin]) * 0.5 : bore_z
	inside := Vec3{x, a.bore_start.y, z_mid}
	bvh := weapon_bvh(a)
	s, probed := probe_from_inside(bvh, inside, normalize(Vec3{0, 0.5, -1}), UNIT_X)
	if !probed {
		below, ok2 := bvh_raycast(bvh, {x, a.bore_start.y, a.weapon_bounds.min.z - 2}, UNIT_Z, 20)
		if !ok2 {
			return {}, false
		}
		s = surface_measure(bvh, below.point, -UNIT_Z, below.triangle, UNIT_X)
	}
	return {surface = s, style = .Cradle, confidence = best_bin >= 0 ? 0.65 : 0.4, reason = "handguard under the barrel"}, true
}

// A melee weapon's handle: the longest slim stretch of it, an end's first.
@(private)
Melee_Handle :: struct {
	butt, length: f32,
	// Toward the head or blade.
	toward:       Vec3,
	found:        bool,
}

@(private)
melee_handle :: proc(a: ^Weapon_Analysis) -> Melee_Handle {
	p := a.profile
	big :: proc(p: Shape_Profile, i: int) -> f32 {return max(p_height(p, i), p_width(p, i))}
	small :: proc(p: Shape_Profile, i: int) -> f32 {return max(0.05, min(p_height(p, i), p_width(p, i)))}
	runs := make([dynamic]Run, context.temp_allocator)
	start := -1
	for i in 0 ..= p.count {
		on := i < p.count && p_has(p, i) && big(p, i) <= 2.2 && big(p, i) / small(p, i) <= 2.4
		if on && start < 0 {
			start = i
		} else if !on && start >= 0 {
			if i - start >= 3 {
				append(&runs, Run{start, i - 1, 0})
			}
			start = -1
		}
	}
	handle: Run
	if len(runs) > 0 {
		best := -F32_MAX
		for r in runs {
			l := f32(r.end - r.start + 1) * p.bin_width
			at_end: f32 = r.start <= 2 || r.end >= p.count - 3 ? 1.5 : 0
			if l + at_end > best {
				best = l + at_end
				handle = r
			}
		}
	} else {
		n := max(2, p.count / 5)
		avg :: proc(p: Shape_Profile, from, count: int) -> f32 {
			sum: f32
			k := 0
			for i in from ..< from + count {
				if p_has(p, i) {
					sum += big(p, i)
					k += 1
				}
			}
			return k > 0 ? sum / f32(k) : 99
		}
		rear := avg(p, 0, n)
		front := avg(p, p.count - n, n)
		handle = rear <= front ? Run{0, n - 1, 0} : Run{p.count - n, p.count - 1, 0}
	}
	x0 := p_x(p, handle.start)
	x1 := p_x(p, handle.end)
	handle_length := x1 - x0 + p.bin_width
	before, after := 0, 0
	for i in 0 ..< handle.start {
		if p_has(p, i) {before += 1}
	}
	for i in handle.end + 1 ..< p.count {
		if p_has(p, i) {after += 1}
	}
	toward := after >= before ? UNIT_X : -UNIT_X
	// The butt: the handle's end away from the head or blade.
	butt := toward.x > 0 ? x0 - p.bin_width * 0.5 : x1 + p.bin_width * 0.5
	return {butt, handle_length, toward, len(runs) > 0}
}

// A hold on the handle, this far up it from the butt.
@(private)
melee_grip_at :: proc(a: ^Weapon_Analysis, handle: Melee_Handle, up: f32, left: bool) -> (s: Grip_Surface, ok: bool) {
	p := a.profile
	x := handle.butt + handle.toward.x * up
	bin := p_bin(p, x)
	has := p_has(p, bin)
	center := Vec3{x, has ? (p.left[bin] + p.right[bin]) * 0.5 : a.bore_start.y, has ? (p.top[bin] + p.bottom[bin]) * 0.5 : a.bore_start.z}
	// The palms face each side of the handle as seen looking at the head:
	// the right palm on its right. Fixed -Y/+Y sides put a head lying at -X
	// (the Sledgehammer) in the other hand's palm, and the left wrist bent
	// 115° round it (the Katana, its blade at +X: 34°).
	side := -cross(UNIT_Z, handle.toward)
	s = probe_from_inside(weapon_bvh(a), center, left ? -side : side, handle.toward) or_return
	// The handle runs along the weapon, toward the head: the analysis turns
	// a weapon whose handle axis points back end for end. (The patch's
	// principal axis can come out across a thin round handle, which turned
	// the hand across it and left the Sledgehammer's head behind.)
	s.axis = safe_normalize(handle.toward - s.normal * dot(handle.toward, s.normal), handle.toward)
	return s, true
}

@(private = "file")
find_melee_grips :: proc(a: ^Weapon_Analysis) {
	handle := melee_handle(a)
	// The hands hold from the butt, never by the head (the Sledgehammer's
	// right hand sat 1.8 in under its head): one hand on the middle of a
	// short handle or a fist's width up a long one; two hands fist over fist
	// from the butt, the left hand lowest and the right hand above it, as a
	// right-handed swing holds a hammer, a bat or a sword.
	two_handed := handle.length > MELEE_TWO_HAND_HANDLE
	up := min(handle.length * 0.5, MELEE_FIST * 0.6)
	if two_handed {
		up = min(MELEE_FIST * 0.5 + MELEE_FIST, handle.length - MELEE_FIST * 0.3)
	}
	s, ok := melee_grip_at(a, handle, up, false)
	if !ok {
		return
	}
	a.primary = Grip_Candidate{surface = s, style = .Handle, confidence = handle.found && handle.length > 2.5 ? 0.75 : 0.4, reason = fmt.aprintf("handle (%s in)", num1(handle.length))}
	if two_handed {
		if s2, ok2 := melee_grip_at(a, handle, MELEE_FIST * 0.5, true); ok2 {
			support := Grip_Candidate{surface = s2, style = .Handle, confidence = 0.55, reason = "long handle, two-handed"}
			append(&a.support_areas, support)
			a.support = support
		}
	}
}

// A fist's width along a handle, in; a handle longer than
// MELEE_TWO_HAND_HANDLE takes both hands.
MELEE_FIST :: f32(3.7)
MELEE_TWO_HAND_HANDLE :: f32(7)
