// Body landmark detection (BodyDetector) and the fitting passes it runs:
// centerline, body proportions, import pose, legs, hips, feet and wrists.
package domain

import "core:c/libc"
import "core:math"
import "core:slice"

RIG_HIP_HEIGHT_FRACTION :: f32(0.50)

RIG_IMPORT_POSE_WARNING :: "This model does not appear to be in T-Pose, A-Pose 1, or A-Pose 2. Detection is more reliable in one of these poses. You can continue, but check the landmarks carefully."

// HumanoidCenterline.Estimate: a density-resistant frontal midline.
rig_centerline_estimate :: proc(body: [][3]f32, minimum_y, height: f32) -> f32 {
	values := make([dynamic]f32, 0, len(body) / 2, context.temp_allocator)
	for p in body {
		if p.y > minimum_y + height * 0.35 && p.y < minimum_y + height * 0.8 {
			append(&values, p.x)
		}
	}
	existing := rig_quantile_sorted(values[:], 0.5)
	centers := make([dynamic]f32, 0, 7, context.temp_allocator)
	for fraction in ([7]f32{0.40, 0.46, 0.52, 0.58, 0.64, 0.70, 0.76}) {
		clear(&values)
		for p in body {
			if abs(p.y - minimum_y - height * fraction) < height * 0.016 {
				append(&values, p.x)
			}
		}
		if len(values) >= 4 {
			slice.sort(values[:])
			append(&centers, (values[int(f32(len(values) - 1) * 0.03)] + values[int(f32(len(values) - 1) * 0.97)]) * 0.5)
		}
	}
	if len(centers) == 0 {
		lo, hi := math.INF_F32, math.NEG_INF_F32
		for p in body {
			lo = min(lo, p.x)
			hi = max(hi, p.x)
		}
		return (lo + hi) * 0.5
	}
	candidate := rig_quantile_sorted(centers[:], 0.5)
	return abs(candidate - existing) <= height * 0.016 ? existing : candidate
}

// BodyProportions.EstimateBodyHeight: a low, narrow neck beneath an enlarged
// head gives a body scale independent of the total height.
rig_estimate_body_height :: proc(meshes: []Rig_Mesh_Part, bottom, height: f32) -> f32 {
	Section :: struct {
		y, width, depth: f32,
	}
	LOW :: 60
	SAMPLES :: LOW + 129
	ys: [SAMPLES]f32
	for s in 0 ..< SAMPLES {
		ys[s] = bottom + height * (0.5 + f32(s - LOW) * 0.0035)
	}
	Bounds :: struct {
		min_x, max_x, min_z, max_z: f32,
		count:                      int,
	}
	bounds: [SAMPLES]Bounds
	for &b in bounds {
		b = {math.INF_F32, math.NEG_INF_F32, math.INF_F32, math.NEG_INF_F32, 0}
	}
	step := height * 0.0035
	for mesh in meshes {
		for t := 0; t + 2 < len(mesh.triangles); t += 3 {
			for edge in 0 ..< 3 {
				a := mesh.vertices[mesh.triangles[t + edge]]
				b := mesh.vertices[mesh.triangles[t + (edge + 1) % 3]]
				lo, hi := min(a.y, b.y), max(a.y, b.y)
				if hi < ys[0] || lo > ys[SAMPLES - 1] + step || hi == lo {
					continue
				}
				first := max(int(math.floor((lo - ys[0]) / step)) - 1, 0)
				last := min(int(math.ceil((hi - ys[0]) / step)) + 1, SAMPLES - 1)
				for s in first ..= last {
					y := ys[s]
					if !((a.y <= y && b.y > y) || (b.y <= y && a.y > y)) {
						continue
					}
					p := rig_lerp(a, b, (y - a.y) / (b.y - a.y))
					r := &bounds[s]
					r.min_x = min(r.min_x, p.x)
					r.max_x = max(r.max_x, p.x)
					r.min_z = min(r.min_z, p.z)
					r.max_z = max(r.max_z, p.z)
					r.count += 1
				}
			}
		}
	}
	// A chibi head can swallow the neck contour entirely. Look for a
	// low, level pair of outstretched arms between a narrower trunk and
	// a broad, deep skull. Use the arm band's height, not the crown, to
	// seed both shoulders and the rest of the body.
	if !rig_exact_active {
		span, peak := f32(0), 0
		for b, i in bounds {
			if width := b.max_x - b.min_x; width > span {
				span, peak = width, i
			}
		}
		if span > .44 * height && ys[peak] < bottom + .67 * height {
			at := bounds[peak]
			mid := (at.max_x + at.min_x) * .5
			reach := span * .41
			first, last := peak, peak
			for first > 0 && bounds[first-1].max_x > mid + reach && bounds[first-1].min_x < mid - reach {first -= 1}
			for last + 1 < SAMPLES && bounds[last+1].max_x > mid + reach && bounds[last+1].min_x < mid - reach {last += 1}
			if first >= 10 && last - first >= 4 && last - first <= 42 {
				trunk, skull := 0, 0
				for b in bounds[first-10:first] {
					if b.min_x < mid && b.max_x > mid && b.max_x - b.min_x < span * .55 {trunk += 1}
				}
				for b in bounds[last+1:] {
					width := b.max_x - b.min_x
					if width > .24 * height && width < .8 * span && b.max_z - b.min_z > .2 * height && abs(b.max_x + b.min_x - 2 * mid) < height * .12 {
						skull += 1
					}
				}
				if trunk >= 6 && skull >= 24 {
					return ((ys[first] + ys[last]) * .5 - bottom) / .8
				}
			}
		}
	}
	sections := make([dynamic]Section, 0, SAMPLES - LOW, context.temp_allocator)
	for b, s in bounds {
		if s < LOW {continue}
		if b.count >= 4 && b.max_x - b.min_x > height * 0.005 && b.max_z - b.min_z > height * 0.005 {
			append(&sections, Section{ys[s], b.max_x - b.min_x, b.max_z - b.min_z})
		}
	}
	area :: #force_inline proc(s: Section) -> f32 {return s.width * s.depth}
	candidates := make([dynamic]Section, 0, len(sections), context.temp_allocator)
	for s in sections {
		if s.y < bottom + height * 0.9 {
			append(&candidates, s)
		}
	}
	if len(candidates) == 0 {
		return height
	}
	local_neck_height :: proc(meshes: []Rig_Mesh_Part, sections, candidates: []Section, bottom, height: f32) -> f32 {
		area :: #force_inline proc(s: Section) -> f32 {return s.width * s.depth}
		necks := make([dynamic]Section, 0, 8, context.temp_allocator)
		outer: for s in candidates {
			for n in sections {
				if abs(n.y - s.y) < height * 0.014 && !(area(n) >= area(s)) {
					continue outer
				}
			}
			below, above := false, false
			for n in sections {
				if n.y < s.y - height * 0.02 && n.y > s.y - height * 0.10 && n.width > s.width * 1.75 && n.depth > s.depth * 1.1 {
					below = true
				}
				if n.y > s.y + height * 0.02 && n.y < s.y + height * 0.12 && n.width > s.width * 1.75 && n.depth > s.depth * 1.5 {
					above = true
				}
			}
			if below && above {
				append(&necks, s)
			}
		}
		if len(necks) == 0 {
			return height
		}
		neck := necks[0]
		for n in necks {
			if n.y > neck.y {
				neck = n
			}
		}
		if neck.y >= bottom + height * 0.8 {
			return height
		}
		character := Rig_Character {
			meshes = meshes,
		}
		vertices := rig_merge(meshes, context.temp_allocator).vertices
		center := rig_centerline_estimate(vertices, bottom, height)
		contour := false
		for s in rig_mesh_sections_cut(&character, {center, neck.y, 0}, {0, 1, 0}, height * 0.3, height * 1e-5, context.temp_allocator) {
			if abs(s.center.x - center) < height * 0.025 && s.area > height * height * 0.0005 {
				contour = true
			}
		}
		if !contour {
			return height
		}
		return min(height, (neck.y - bottom) / 0.85)
	}
	narrowest := candidates[0]
	for s in candidates {
		if area(s) < area(narrowest) {
			narrowest = s
		}
	}
	if narrowest.y >= bottom + height * 0.8 {
		return local_neck_height(meshes, sections[:], candidates[:], bottom, height)
	}
	index := 0
	for s, i in sections {
		if s == narrowest {
			index = i
			break
		}
	}
	first, last := index, index
	same_neck :: proc(a, b, narrowest: Section, height: f32) -> bool {
		return b.width * b.depth <= narrowest.width * narrowest.depth * 2.5 && abs(a.y - b.y) <= height * 0.0071
	}
	for first > 0 && same_neck(sections[first], sections[first - 1], narrowest, height) {
		first -= 1
	}
	for last + 1 < len(sections) && same_neck(sections[last], sections[last + 1], narrowest, height) {
		last += 1
	}
	if last - first < 2 {
		return local_neck_height(meshes, sections[:], candidates[:], bottom, height)
	}
	neck_y := (sections[first].y + sections[last].y) * 0.5
	for later in sections {
		if !(later.y > neck_y + height * 0.1 && later.y < bottom + height * 0.9) {
			continue
		}
		below, above := false, false
		for s in sections {
			expanded := s.width > later.width * 1.35 && s.depth > later.depth * 1.1
			if s.y < later.y - height * 0.02 && s.y > later.y - height * 0.07 && expanded {
				below = true
			}
			if s.y > later.y + height * 0.02 && s.y < later.y + height * 0.07 && expanded {
				above = true
			}
		}
		if below && above {
			return local_neck_height(meshes, sections[:], candidates[:], bottom, height)
		}
	}
	head := false
	for s in sections {
		if s.y > max(neck_y + height * 0.025, bottom + height * 0.82) && s.width > narrowest.width * 2.2 && s.depth > narrowest.depth * 1.5 {
			head = true
		}
	}
	if !head {
		return local_neck_height(meshes, sections[:], candidates[:], bottom, height)
	}
	// An open waist between separate leg and torso shells can be the
	// narrowest section. A limb span above it isn't an oversized head.
	if !rig_exact_active {
		for s in sections {
			if s.y > neck_y && s.width > height * .65 && s.width > 3 * s.depth {
				// Modular bodies sometimes end at the collar. Paired edges
				// cancel, leaving the projected area of the open rim. Only
				// extrapolate the neck height for a substantial opening.
				if open_collar(meshes, bottom, height) {
					return height / .85
				}
				return height
			}
		}
	}
	return min(height, (neck_y - bottom) / 0.85)
}

@(private = "file")
open_collar :: proc(meshes: []Rig_Mesh_Part, bottom, height: f32) -> bool {
	cut := bottom + height * .96
	opening: f64
	remainder: [3]f64
	for mesh in meshes {
		for t := 0; t + 2 < len(mesh.triangles); t += 3 {
			for edge in 0 ..< 3 {
				a := mesh.vertices[mesh.triangles[t + edge]]
				b := mesh.vertices[mesh.triangles[t + (edge + 1) % 3]]
				if min(a.y, b.y) > cut {
					opening += f64(a.x) * f64(b.z) - f64(a.z) * f64(b.x)
					remainder += [3]f64{f64(b.x) - f64(a.x), f64(b.y) - f64(a.y), f64(b.z) - f64(a.z)}
				}
			}
		}
	}
	// A split ending at the cut isn't a closed rim; its projected area
	// depends on the imported model's origin.
	return max(abs(remainder.x), abs(remainder.y), abs(remainder.z)) < 1e-5 * f64(height) && abs(opening) > .02 * f64(height * height)
}

// ImportPose.IsRecommended: both arms in a T-pose or an A-pose.
rig_import_pose_recommended :: proc(a: ^Rig_Anatomy) -> bool {
	angles: [2]f32
	index := 0
	for side in Rig_Side {
		sign: f32 = side == .L ? 1 : -1
		shoulder := rig_anatomy_get(a, side == .L ? "UpperArm.L" : "UpperArm.R")
		elbow := rig_anatomy_get(a, side == .L ? "LowerArm.L" : "LowerArm.R")
		wrist := rig_anatomy_get(a, side == .L ? "Hand.L" : "Hand.R")
		arm := wrist - shoulder
		outward := arm.x * sign
		if outward <= a.height * 0.035 {
			return false
		}
		angle := libc.atan2(-arm.y, outward) * 180 / math.PI
		if angle < -15 || angle > 57 {
			return false
		}
		if abs(arm.z) > rig_length(arm) * 0.35 {
			return false
		}
		upper := elbow - shoulder
		lower := wrist - elbow
		if rig_length_sq(upper) < 1e-8 || rig_length_sq(lower) < 1e-8 || rig_dot(rig_normalize(upper), rig_normalize(lower)) < 0.85 {
			return false
		}
		angles[index] = angle
		index += 1
	}
	return abs(angles[0] - angles[1]) <= 20
}

// BodyDetector.RefineCenter: the robust center of the points around seed in
// the plane across direction.
rig_body_detector_refine_center :: proc(points: [][3]f32, seed, direction_in: [3]f32, radius: f32) -> [3]f32 {
	direction := rig_normalize(direction_in)
	nearby := make([dynamic][3]f32, 0, 64, context.temp_allocator)
	for p in points {
		if abs(rig_dot(p - seed, direction)) < radius * 0.45 && rig_length(p - seed) < radius * 2 {
			append(&nearby, p)
		}
	}
	if len(nearby) < 4 {
		return seed
	}
	reference := abs(rig_dot(direction, {0, 0, 1})) > 0.9 ? [3]f32{0, 1, 0} : [3]f32{0, 0, 1}
	u := rig_normalize(rig_cross(direction, reference))
	v := rig_cross(direction, u)
	values := make([]f32, len(nearby), context.temp_allocator)
	center_on :: proc(nearby: [][3]f32, values: []f32, seed, axis: [3]f32) -> f32 {
		for p, i in nearby {
			values[i] = rig_dot(p - seed, axis)
		}
		slice.sort(values)
		n := f32(len(values) - 1)
		return (values[int(n * 0.1)] + values[int(n * 0.9)]) * 0.5
	}
	return seed + u * center_on(nearby[:], values, seed, u) + v * center_on(nearby[:], values, seed, v)
}

@(private = "file")
Arm_Estimate :: struct {
	shoulder:  [3]f32,
	hand:      [3]f32,
	downward:  f32,
	side_body: [][3]f32,
	socket:    Maybe(Rig_Arm_Socket),
}

// BodyDetector.Detect: every body landmark of a character. centerline
// overrides the estimated symmetry plane. error is the library's exception
// message when the body cannot be measured.
rig_body_detector_detect :: proc(character: ^Rig_Character, pose: Rig_Character_Pose = .Auto, centerline: Maybe(f32) = nil, allocator := context.allocator, source: ^Rig_Source_Pose = nil) -> (anatomy: ^Rig_Anatomy, error: string) {
	context.allocator = allocator
	if e := rig_character_validate(character); e != "" {
		return nil, e
	}
	body := rig_body_vertices(character, context.temp_allocator)
	if len(body) < 20 {
		return nil, "No sufficiently detailed body mesh was found."
	}
	lo, hi := body[0], body[0]
	for p in body {
		lo = rig_vmin(lo, p)
		hi = rig_vmax(hi, p)
	}
	h := hi.y - lo.y
	if h < .001 {
		return nil, "The body mesh has no usable height."
	}
	if x, ok := centerline.?; ok && !rig_finite_f(x) {
		return nil, "Invalid centerline position."
	}
	a := rig_anatomy_new()
	a.height = h
	for w in character.import_warnings {
		append(&a.warnings, w)
	}
	body_meshes := rig_body_meshes(character, context.temp_allocator)
	if source != nil && !rig_exact_active {
		volume, ok := rig_volume_make(body_meshes)
		if !ok {
			return nil, "The mesh proportions exceed the humanoid volume limit."
		}
		a.volume = volume
		a.views = rig_views_make(body, h)
		if rig_source_supported(source, a, lo.y) {
			a.source = source
			rig_source_body(character, a, lo.y, centerline)
		} else if bottom, covered := rig_source_covered(character, source, a); covered {
			rig_source_body(character, a, bottom, centerline)
		} else if repaired := rig_source_repair(character, source, a, lo.y); repaired != nil {
			a.source = repaired
			rig_source_body(character, a, lo.y, centerline)
		}
	}
	if a.source == nil {
		if character.has_existing_skin && !rig_exact_active {
			append(&a.warnings, RIG_SOURCE_UNVERIFIED_WARNING)
		}
		center := centerline.? or_else rig_centerline_estimate(body, lo.y, h)
		if !rig_finite_f(center) {
			return nil, "Invalid centerline position."
		}
		a.symmetry_plane_x = center
		if e := estimate_body(character, a, body, body_meshes, lo.y, hi.y); e != "" {
			return nil, e
		}
	} else if a.source.repair_warning != "" {
		append(&a.warnings, a.source.repair_warning)
	}
	if pose != .Auto {
		a.pose = pose
	}
	a.unrecommended_import_pose = !rig_import_pose_recommended(a)
	if a.volume.interior_cells == 0 {
		append(&a.warnings, "The body has no enclosed volume; landmark confidence is reduced.")
	}
	for m in character.meshes {
		if m.kind == .Clothing {
			append(&a.warnings, "Separate clothing is excluded from body landmark fitting.")
			break
		}
	}
	return a, ""
}

@(private = "file")
estimate_body :: proc(character: ^Rig_Character, a: ^Rig_Anatomy, body: [][3]f32, body_meshes: []Rig_Mesh_Part, bottom, top: f32) -> string {
	center := a.symmetry_plane_x
	h := rig_estimate_body_height(body_meshes, bottom, a.height)
	a.open_collar = h > a.height
	Center :: struct {
		body:  [][3]f32,
		min_y: f32,
		h:     f32,
		xs:    [dynamic]f32,
		zs:    [dynamic]f32,
	}
	cc := Center{body, bottom, h, make([dynamic]f32, 0, 1024, context.temp_allocator), make([dynamic]f32, 0, 1024, context.temp_allocator)}
	center_at :: proc(c: ^Center, y, x, width: f32) -> [3]f32 {
		seed := [3]f32{x, c.min_y + c.h * y, 0}
		clear(&c.xs)
		clear(&c.zs)
		for p in c.body {
			if abs(p.y - seed.y) < c.h * 0.025 && abs(p.x - x) < c.h * width {
				append(&c.xs, p.x)
				append(&c.zs, p.z)
			}
		}
		if len(c.xs) < 4 {
			return seed
		}
		slice.sort(c.xs[:])
		slice.sort(c.zs[:])
		n := f32(len(c.xs) - 1)
		return {(c.xs[int(n * 0.1)] + c.xs[int(n * 0.9)]) * 0.5, seed.y, (c.zs[int(n * 0.1)] + c.zs[int(n * 0.9)]) * 0.5}
	}
	rig_anatomy_set(a, "Root", {center, bottom, 0}, 0.9)
	rig_anatomy_set(a, "Pelvis", center_at(&cc, 0.52, center, 0.14), 0.7)
	rig_anatomy_set(a, "Chest", center_at(&cc, 0.75, center, 0.13), 0.7)
	rig_anatomy_set(a, "Neck", center_at(&cc, 0.85, center, 0.09), 0.75)
	rig_anatomy_set(a, "Head", center_at(&cc, 0.91, center, 0.1), 0.75)
	rig_anatomy_recompute_spine(a)
	sockets: [Rig_Side]Maybe([3]f32)
	adopt :: proc(estimate, socket: [3]f32, h: f32) -> [3]f32 {
		return rig_lerp(estimate, socket, rig_smooth((rig_distance(estimate, socket) / h - 0.01) / 0.015))
	}
	arms: [Rig_Side]Arm_Estimate
	values := make([dynamic]f32, 0, len(body) / 4, context.temp_allocator)
	for side in Rig_Side {
		sign: f32 = side == .L ? 1 : -1
		clear(&values)
		for p in body {
			if p.y > bottom + h * 0.4 && p.y < bottom + h * 0.86 {
				append(&values, (p.x - center) * sign)
			}
		}
		side_width := rig_quantile_sorted(values[:], 0.99)
		side_threshold := min(h * 0.14, side_width * 0.65)
		side_body := make([dynamic][3]f32, 0, len(body) / 8, context.temp_allocator)
		for p in body {
			if (p.x - center) * sign > side_threshold && p.y > bottom + h * 0.32 && p.y < bottom + h * 0.86 {
				append(&side_body, p)
			}
		}
		if len(side_body) < 8 {
			return "The mesh does not expose two separable arms. Correct its orientation or use an open rest pose."
		}
		clear(&values)
		for p in side_body {
			append(&values, (p.x - center) * sign)
		}
		furthest := rig_quantile_sorted(values[:], 0.97)
		far := make([dynamic][3]f32, 0, 64, context.temp_allocator)
		for p in side_body {
			if (p.x - center) * sign > furthest - h * 0.035 {
				append(&far, p)
			}
		}
		hand := rig_mean(far[:])
		shoulder := center_at(&cc, 0.80, center + sign * min(h * 0.105, furthest * 0.6), 0.055)
		// A large head's hair and face cards can overlap the entire
		// shoulder. On a level arm seed depth from its exposed end.
		if !rig_exact_active && h < a.height * .84 && abs(hand.y - shoulder.y) < h * .045 {
			shoulder.z = hand.z
		}
		downward := libc.atan2(shoulder.y - hand.y, abs(hand.x - shoulder.x)) * 180 / math.PI
		if downward > 50 {
			band := side_threshold < h * 0.14 ? min(h * 0.08, furthest * 0.28) : h * 0.08
			outer := make([dynamic][3]f32, 0, len(side_body), context.temp_allocator)
			for p in side_body {
				if (p.x - center) * sign > furthest - band {
					append(&outer, p)
				}
			}
			outer_arm := outer[:]
			if len(outer_arm) < 8 {
				outer_arm = side_body[:]
			}
			// The lowest points, stable by height.
			sorted := slice.clone(outer_arm, context.temp_allocator)
			slice.stable_sort_by(sorted, proc(a, b: [3]f32) -> bool {return a.y < b.y})
			hand = rig_mean(sorted[:max(8, len(outer_arm) / 30)])
			shoulder = center_at(&cc, 0.80, center + sign * min(h * 0.15, furthest * 0.75), 0.045)
			downward = libc.atan2(shoulder.y - hand.y, abs(hand.x - shoulder.x)) * 180 / math.PI
		}
		if side == .L {
			a.pose = downward < 15 ? .T_Pose : downward < 38 ? .A_Pose_1 : downward < 58 ? .A_Pose_2 : .Relaxed
		}
		arms[side] = {shoulder, hand, downward, side_body[:], rig_arm_socket_measure(body_meshes, shoulder, rig_lerp(shoulder, hand, 0.46), center, h)}
	}
	if !rig_exact_active && h < a.height * .84 && abs(arms[.L].downward) < 10 && abs(arms[.R].downward) < 10 &&
	   abs(arms[.L].hand.z - arms[.R].hand.z) < .05 * h {
		depth := (arms[.L].hand.z + arms[.R].hand.z) * .5
		for role in ([3]string{"Chest", "Neck", "Head"}) {
			marker, _ := rig_anatomy_find(a, role)
			if abs(marker.position.z - depth) > .06 * h {
				rig_anatomy_set(a, role, {center, marker.position.y, depth}, marker.confidence)
			}
		}
	}
	arms[.L].socket, arms[.R].socket = rig_arm_socket_level(arms[.L].socket, arms[.R].socket, rig_lerp(arms[.L].shoulder, arms[.L].hand, 0.46), rig_lerp(arms[.R].shoulder, arms[.R].hand, 0.46), h)
	for side in Rig_Side {
		sign: f32 = side == .L ? 1 : -1
		arm := arms[side]
		shoulder := arm.shoulder
		if socket, ok := arm.socket.?; ok {
			sockets[side] = socket.center
			shoulder = adopt(shoulder, socket.center, h)
		}
		if chest := rig_anatomy_get(a, "Chest"); chest.y > shoulder.y - h * 0.02 {
			landmark, _ := rig_anatomy_find(a, "Chest")
			rig_anatomy_set(a, "Chest", {chest.x, shoulder.y - h * 0.02, chest.z}, landmark.confidence)
		}
		wrist := rig_lerp(arm.hand, shoulder, 0.11)
		clavicle := rig_lerp(rig_anatomy_get(a, "Chest"), shoulder, 0.35)
		clavicle.y = shoulder.y + h * 0.015
		rig_anatomy_set(a, rig_role("Clavicle", side), clavicle, 0.7)
		rig_anatomy_set(a, rig_role("UpperArm", side), shoulder, 0.7)
		arm_surface := arm.downward > 58 ? arm.side_body : body
		rig_anatomy_set(a, rig_role("LowerArm", side), rig_body_detector_refine_center(arm_surface, rig_lerp(shoulder, wrist, 0.52), wrist - shoulder, h * 0.045), 0.6)
		rig_anatomy_set(a, rig_role("Hand", side), rig_body_detector_refine_center(arm_surface, wrist, wrist - shoulder, h * 0.035), 0.65)
		leg_x := center + sign * h * 0.055
		rig_anatomy_set(a, rig_role("UpperLeg", side), center_at(&cc, RIG_HIP_HEIGHT_FRACTION, leg_x, 0.055), 0.65)
		rig_anatomy_set(a, rig_role("LowerLeg", side), center_at(&cc, 0.28, leg_x, 0.05), 0.6)
		rig_anatomy_set(a, rig_role("Foot", side), center_at(&cc, 0.06, leg_x, 0.045), 0.65)
		rig_anatomy_set(a, rig_role("Toe", side), center_at(&cc, 0.025, leg_x, 0.055) + [3]f32{0, 0, 1} * h * 0.035, 0.5)
	}
	if a.volume == nil {
		volume, volume_ok := rig_volume_make(body_meshes)
		if !volume_ok {
			return "The mesh proportions exceed the humanoid volume limit."
		}
		a.volume = volume
	}
	if a.views == nil || h != a.height {
		a.views = rig_views_make(body, h)
	}
	snapshot := slice.clone(a.points[:], context.temp_allocator)
	for point in snapshot {
		if point.role == "Root" {
			continue
		}
		refined := rig_volume_refine(a.volume, point.position, h * 0.025)
		for side in Rig_Side {
			if measured, ok := sockets[side].?; ok && point.role == (side == .L ? "UpperArm.L" : "UpperArm.R") {
				refined = adopt(refined, measured, h)
			}
		}
		rig_anatomy_set(a, point.role, refined, point.confidence * (0.65 + 0.35 * rig_views_agreement(a.views, refined)))
	}
	rig_leg_fitting_refine(character, a, h)
	for side in Rig_Side {
		role := side == .L ? "Hand.L" : "Hand.R"
		if wrist, ok := rig_wrist_fitting_detect(character, a, side).?; ok {
			palm := rig_anatomy_get(a, role)
			if !rig_exact_active && rig_distance(palm, wrist) > a.height * .075 {
				// The first estimate reached the knuckles. Refit the
				// elbow along the shorter arm and seed fingers in the palm.
				shoulder := rig_anatomy_get(a, side == .L ? "UpperArm.L" : "UpperArm.R")
				elbow := rig_body_detector_refine_center(body, rig_lerp(shoulder, wrist, .52), wrist - shoulder, h * .045)
				rig_anatomy_set(a, side == .L ? "LowerArm.L" : "LowerArm.R", elbow, .6)
				palm = rig_lerp(wrist, palm, .5)
			}
			a.palm_centers[side] = palm
			landmark, _ := rig_anatomy_find(a, role)
			rig_anatomy_set(a, role, wrist, landmark.confidence)
		}
	}
	for role in ([2]string{"Pelvis", "Chest"}) {
		point, _ := rig_anatomy_find(a, role)
		position := point.position
		position.x = center
		rig_anatomy_set(a, role, position, point.confidence)
	}
	rig_anatomy_recompute_spine(a)
	if h < a.height * 0.999 {
		neck, _ := rig_anatomy_find(a, "Neck")
		best: Maybe(Rig_Section)
		for s in rig_mesh_sections_cut(character, {center, bottom + h * 0.85, neck.position.z}, {0, 1, 0}, h * 0.2, h * 1e-5, context.temp_allocator) {
			if abs(s.center.x - center) < h * 0.05 && s.radius < h * 0.1 {
				if b, has := best.?; !has || s.area > b.area {
					best = s
				}
			}
		}
		if section, ok := best.?; ok {
			rig_anatomy_set(a, "Neck", section.center, neck.confidence)
		}
		head, _ := rig_anatomy_find(a, "Head")
		neck_position := rig_anatomy_get(a, "Neck")
		skull: Maybe(Rig_Section)
		for s in rig_mesh_sections_cut(character, {center, head.position.y, neck_position.z}, {0, 1, 0}, h * 0.35, h * 1e-5, context.temp_allocator) {
			if s.area > h * h * 0.002 && abs(s.center.x - center) < h * 0.1 && abs(s.center.z - neck_position.z) < h * 0.15 {
				if b, has := skull.?; !has || s.area > b.area {
					skull = s
				}
			}
		}
		if section, ok := skull.?; ok && rig_distance(head.position, section.center) > h * 0.025 {
			rig_anatomy_set(a, "Head", section.center, head.confidence)
			head, _ = rig_anatomy_find(a, "Head")
		}
		if abs(head.position.z - rig_anatomy_get(a, "Neck").z) > h * 0.1 {
			rig_anatomy_set(a, "Head", {center, head.position.y, rig_anatomy_get(a, "Neck").z}, head.confidence)
		}
	}
	head_end: {
		end := rig_anatomy_get(a, "Head")
		end.y = top - (top - end.y) * 0.1
		end = rig_volume_refine(a.volume, end, a.height * 0.025)
		if rig_volume_contains(a.volume, end) && end.y > rig_anatomy_get(a, "Head").y {
			a.head_end = end
		} else {
			for fraction in ([7]f32{0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8}) {
				seed := [3]f32{center, top - (top - rig_anatomy_get(a, "Head").y) * fraction, rig_anatomy_get(a, "Neck").z}
				best: Maybe(Rig_Section)
				for s in rig_mesh_sections_cut(character, seed, {0, 1, 0}, a.height * 0.5, a.height * 1e-5, context.temp_allocator) {
					if s.area > a.height * a.height * 0.002 && abs(s.center.x - center) < a.height * 0.1 && abs(s.center.z - seed.z) < a.height * 0.15 {
						if b, has := best.?; !has || s.area > b.area {
							best = s
						}
					}
				}
				if section, ok := best.?; ok {
					a.head_end = section.center
					break
				}
			}
		}
	}
	return ""
}

// LegFitting.Refine: each leg fitted to its own triangle sections.
rig_leg_fitting_refine :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, body_height: f32) {
	bottom := rig_anatomy_get(anatomy, "Root").y
	h := body_height
	center := anatomy.symmetry_plane_x
	volume := rig_body_visibility(character, 0)
	preserve_symmetric_hip_height(character, anatomy, h, volume)
	sections := make([dynamic]Rig_Section, 0, 512, context.temp_allocator)
	for i in 0 ..= 126 {
		y := bottom + h * (0.02537 + f32(i) * 0.005)
		append(&sections, ..rig_mesh_sections_cut(character, {center, y, 0}, {0, 1, 0}, h * 0.45, h * 0.00001, context.temp_allocator))
	}
	for side in Rig_Side {
		sign: f32 = side == .L ? 1 : -1
		leg := make([dynamic]Rig_Section, 0, 128, context.temp_allocator)
		for s in sections {
			if (s.center.x - center) * sign > h * 0.015 && (s.center.x - center) * sign < h * 0.3 && s.radius < h * 0.095 {
				append(&leg, s)
			}
		}
		if len(leg) < 8 {
			continue
		}
		at :: proc(leg: []Rig_Section, y: f32, prior: [3]f32, h: f32, tolerance: f32 = 0.008) -> Maybe(Rig_Section) {
			best: Maybe(Rig_Section)
			score := math.INF_F32
			for s in leg {
				if abs(s.center.y - y) < h * tolerance {
					v := abs(s.center.y - y) * 4 + rig_distance(s.center, prior)
					if v < score {
						score = v
						best = s
					}
				}
			}
			return best
		}
		set :: proc(anatomy: ^Rig_Anatomy, role: string, side: Rig_Side, position: [3]f32, volume: ^Rig_Surface_Visibility, h: f32) {
			full := rig_role(role, side, context.temp_allocator)
			old, _ := rig_anatomy_find(anatomy, full)
			if !old.corrected && rig_surface_visibility_contains(volume, position, h * 0.00001) {
				rig_anatomy_set(anatomy, old.role, position, old.confidence)
			}
		}
		knee := rig_anatomy_get(anatomy, side == .L ? "LowerLeg.L" : "LowerLeg.R")
		knee_section, has_knee := at(leg[:], knee.y, knee, h).?
		if !has_knee {
			continue
		}
		narrow: Maybe(Rig_Section)
		narrow_score := math.INF_F32
		for s in leg {
			if !(abs(s.center.y - knee.y) < h * 0.065 && rig_distance(s.center, knee_section.center) < h * 0.09) {
				continue
			}
			below, has_below := at(leg[:], s.center.y - h * 0.025, s.center, h).?
			above, has_above := at(leg[:], s.center.y + h * 0.025, s.center, h).?
			if !has_below || !has_above || !(s.area < below.area * 0.92 && s.area < above.area * 0.92) {
				continue
			}
			v := s.area / knee_section.area + libc.pow((s.center.y - knee.y) / (h * 0.065), 2)
			if v < narrow_score {
				narrow_score = v
				narrow = s
			}
		}
		knee_y := knee.y
		if n, ok := narrow.?; ok {
			knee_y = (knee.y + n.center.y) * 0.5
		}
		if fit, ok := at(leg[:], knee_y, knee_section.center, h).?; ok {
			reach := rig_distance(fit.center, rig_anatomy_get(anatomy, side == .L ? "Foot.L" : "Foot.R")) * 0.18
			missed: Maybe(Rig_Section)
			missed_score := math.INF_F32
			for s in leg {
				if !(abs(s.center.y - fit.center.y) < h * 0.065 && s.area >= fit.area * 0.4) {
					continue
				}
				below, has_below := at(leg[:], s.center.y - reach, s.center, h).?
				above, has_above := at(leg[:], s.center.y + reach, s.center, h).?
				if !has_below || !has_above || !(s.area < below.area * 0.92 && s.area < above.area * 0.92) {
					continue
				}
				if rig_surface_visibility_blocked(volume, below.center, s.center, h * 0.00001) || rig_surface_visibility_blocked(volume, s.center, above.center, h * 0.00001) {
					continue
				}
				v := s.area / fit.area + libc.pow((s.center.y - fit.center.y) / (h * 0.13), 2)
				if v < missed_score {
					missed_score = v
					missed = s
				}
			}
			if m, has_missed := missed.?; has_missed && fit.area > m.area * 1.2 {
				fit = m
			}
			set(anatomy, "LowerLeg", side, fit.center, volume, h)
		}
		ankle := rig_anatomy_get(anatomy, side == .L ? "Foot.L" : "Foot.R")
		if ankle_section, ok := at(leg[:], ankle.y, knee_section.center, h).?; ok {
			set(anatomy, "Foot", side, ankle_section.center, volume, h)
		}
		if toe, ok := rig_foot_fitting_toe(character, anatomy, side, h).?; ok {
			set(anatomy, "Toe", side, toe.joint, volume, h)
			inside := true
			toe_position := rig_anatomy_get(anatomy, side == .L ? "Toe.L" : "Toe.R")
			for i in 0 ..< 13 {
				if !rig_surface_visibility_contains(volume, rig_lerp(toe_position, toe.end, f32(i) / 12), h * 0.00001) {
					inside = false
					break
				}
			}
			if inside {
				anatomy.foot_ends[side] = toe.end
			}
		}
	}
	rig_hip_fitting_refine(anatomy, sections[:], h, volume)
	rig_hip_fitting_raise_low_hips(anatomy, sections[:], h, volume)
	rig_hip_fitting_refine_detached(anatomy, sections[:], h, volume)
}

@(private = "file")
preserve_symmetric_hip_height :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, h: f32, volume: ^Rig_Surface_Visibility) {
	left, _ := rig_anatomy_find(anatomy, "UpperLeg.L")
	right, _ := rig_anatomy_find(anatomy, "UpperLeg.R")
	if left.corrected || right.corrected || abs(left.position.y - right.position.y) < h * 0.00001 {
		return
	}
	height := rig_anatomy_get(anatomy, "Root").y + h * RIG_HIP_HEIGHT_FRACTION
	center := anatomy.symmetry_plane_x
	if abs(left.position.y - height) > h * 0.025 || abs(right.position.y - height) > h * 0.025 {
		return
	}
	l, r := left.position, right.position
	l.y = height
	r.y = height
	if !rig_surface_visibility_contains(volume, l, h * 0.00001) || !rig_surface_visibility_contains(volume, r, h * 0.00001) {
		return
	}
	samples := make([dynamic][3]f32, 0, 256, context.temp_allocator)
	seen := make(map[[3]f32]bool, 256, context.temp_allocator)
	for m in character.meshes {
		if m.kind != .Body {
			continue
		}
		for p in m.vertices {
			if abs(p.y - height) < h * 0.09 && abs(p.x - center) < h * 0.16 && !(p in seen) {
				seen[p] = true
				append(&samples, p)
			}
		}
	}
	for sign in ([2]f32{1, -1}) {
		count, supported := 0, 0
		for p in samples {
			if (p.x - center) * sign > h * 0.001 {
				count += 1
				if rig_surface_visibility_near_surface(volume, {2 * center - p.x, p.y, p.z}, h * 0.001) {
					supported += 1
				}
			}
		}
		if count < 12 || f32(supported) < f32(count) * 0.95 {
			return
		}
	}
	left.position = l
	right.position = r
	rig_anatomy_put(anatomy, left)
	rig_anatomy_put(anatomy, right)
}

@(private = "file")
group_rows :: proc(sections: []Rig_Section) -> [][]Rig_Section {
	// Sections sharing a center height, rows in ascending height, each row in
	// the sections' order (GroupBy then OrderBy).
	keys := make([dynamic]f32, 0, 32, context.temp_allocator)
	for s in sections {
		found := false
		for k in keys {
			if k == s.center.y {
				found = true
			}
		}
		if !found {
			append(&keys, s.center.y)
		}
	}
	slice.stable_sort(keys[:])
	rows := make([][]Rig_Section, len(keys), context.temp_allocator)
	for k, i in keys {
		row := make([dynamic]Rig_Section, 0, 4, context.temp_allocator)
		for s in sections {
			if s.center.y == k {
				append(&row, s)
			}
		}
		rows[i] = row[:]
	}
	return rows
}

// HipFitting.RefineDetached: a detached ball-and-socket hip.
rig_hip_fitting_refine_detached :: proc(anatomy: ^Rig_Anatomy, sections: []Rig_Section, height: f32, volume: ^Rig_Surface_Visibility) {
	for side in Rig_Side {
		prior, _ := rig_anatomy_find(anatomy, side == .L ? "UpperLeg.L" : "UpperLeg.R")
		if prior.corrected {
			continue
		}
		knee := rig_anatomy_get(anatomy, side == .L ? "LowerLeg.L" : "LowerLeg.R")
		sign: f32 = side == .L ? 1 : -1
		coverage :: proc(volume: ^Rig_Surface_Visibility, knee, hip: [3]f32, height: f32) -> int {
			n := 0
			for i in 1 ..= 19 {
				if rig_surface_visibility_contains(volume, rig_lerp(knee, hip, f32(i) / 20), height * 1e-5) {
					n += 1
				}
			}
			return n
		}
		old_coverage := coverage(volume, knee, prior.position, height)
		if old_coverage >= 17 {
			continue
		}
		filtered := make([dynamic]Rig_Section, 0, 64, context.temp_allocator)
		for s in sections {
			if s.center.y > knee.y + height * 0.04 && s.center.y < prior.position.y + height * 0.06 && (s.center.x - anatomy.symmetry_plane_x) * sign > height * 0.02 && s.radius < height * 0.08 {
				append(&filtered, s)
			}
		}
		path := make([dynamic]Rig_Section, 0, 64, context.temp_allocator)
		previous := knee
		for row in group_rows(filtered[:]) {
			step := row[0].center.y - previous.y
			if len(path) > 0 && step > height * 0.011 {
				break
			}
			next := row[0]
			for s in row {
				if rig_distance_sq(s.center, previous) < rig_distance_sq(next.center, previous) {
					next = s
				}
			}
			lateral := rig_length([3]f32{next.center.x - previous.x, 0, next.center.z - previous.z})
			if lateral > height * 0.035 {
				if len(path) > 0 {
					break
				}
				continue
			}
			append(&path, next)
			previous = next.center
		}
		if len(path) < 12 || path[len(path) - 1].center.y - path[0].center.y < height * 0.08 {
			continue
		}
		last := path[len(path) - 1]
		cap: Maybe(Rig_Section)
		for s in path {
			if s.center.y > last.center.y - height * 0.06 {
				if c, has := cap.?; !has || s.minimum_radius > c.minimum_radius {
					cap = s
				}
			}
		}
		top, has_cap := cap.?
		if !has_cap {
			continue
		}
		shaft: f32 = 0
		for s in path[:len(path) / 2] {
			shaft += s.minimum_radius
		}
		shaft /= f32(len(path) / 2)
		if top.minimum_radius < shaft * 1.5 || last.minimum_radius > top.minimum_radius * 0.75 || top.center.y >= last.center.y - height * 0.005 || rig_distance(top.center, prior.position) > height * 0.22 {
			continue
		}
		if !rig_surface_visibility_contains(volume, top.center, height * 1e-5) || coverage(volume, knee, top.center, height) < max(17, old_coverage + 4) {
			continue
		}
		prior.position = top.center
		rig_anatomy_put(anatomy, prior)
	}
}

// Shaft regression shared by the hip fits: the mean center and the slope of
// center per unit height of sections.
@(private = "file")
shaft_fit :: proc(shaft: []Rig_Section, height: f32) -> (mean, slope: [3]f32, ok: bool) {
	for s in shaft {
		mean += s.center
	}
	mean /= f32(len(shaft))
	// LINQ's Sum of floats accumulates in double.
	variance_sum: f64 = 0
	for s in shaft {
		variance_sum += f64((s.center.y - mean.y) * (s.center.y - mean.y))
	}
	variance := f32(variance_sum)
	if variance < height * height * 1e-8 {
		return {}, {}, false
	}
	for s in shaft {
		slope += (s.center - mean) * (s.center.y - mean.y)
	}
	return mean, slope / variance, true
}

// HipFitting.RaiseLowHips: raise hips that sit below the thighs' junction.
rig_hip_fitting_raise_low_hips :: proc(anatomy: ^Rig_Anatomy, sections: []Rig_Section, height: f32, volume: ^Rig_Surface_Visibility) {
	old: [2]Rig_Landmark
	old[0], _ = rig_anatomy_find(anatomy, "UpperLeg.L")
	old[1], _ = rig_anatomy_find(anatomy, "UpperLeg.R")
	if old[0].corrected || old[1].corrected {
		return
	}
	candidates: [2][3]f32
	center := anatomy.symmetry_plane_x
	for i in 0 ..< 2 {
		sign: f32 = i == 0 ? 1 : -1
		hip := old[i].position
		leg := make([dynamic]Rig_Section, 0, 64, context.temp_allocator)
		for s in sections {
			if (s.center.x - center) * sign > height * 0.02 && abs(s.center.x - hip.x) < height * 0.06 && s.center.y > hip.y - height * 0.07 && s.center.y < hip.y + height * 0.15 && s.radius < height * 0.095 {
				append(&leg, s)
			}
		}
		if len(leg) == 0 {
			return
		}
		top := leg[0]
		for s in leg {
			if s.center.y > top.center.y {
				top = s
			}
		}
		if top.center.y < hip.y + height * 0.015 || top.minimum_radius < height * 0.012 {
			return
		}
		joins, overlaps := false, false
		for s in sections {
			if abs(s.center.x - center) < height * 0.015 && s.area > top.area * 1.5 {
				if s.center.y > top.center.y && s.center.y < top.center.y + height * 0.02 {
					joins = true
				}
				if s.center.y < top.center.y && s.center.y > top.center.y - height * 0.03 {
					overlaps = true
				}
			}
		}
		if !joins || overlaps {
			return
		}
		shaft := make([dynamic]Rig_Section, 0, 16, context.temp_allocator)
		for s in leg {
			if s.center.y < top.center.y - height * 0.015 && s.center.y > top.center.y - height * 0.06 {
				append(&shaft, s)
			}
		}
		if len(shaft) < 4 {
			return
		}
		average: f32 = 0
		for s in shaft {
			average += s.minimum_radius
		}
		if top.minimum_radius < average / f32(len(shaft)) * 0.85 {
			return
		}
		mean, slope, ok := shaft_fit(shaft[:], height)
		if !ok {
			return
		}
		candidate := mean + slope * (top.center.y + top.minimum_radius - mean.y)
		if rig_distance(candidate, hip) > height * 0.14 || !rig_surface_visibility_contains(volume, candidate, height * 0.00001) {
			return
		}
		candidates[i] = candidate
	}
	if abs(candidates[0].y - candidates[1].y) > abs(old[0].position.y - old[1].position.y) + height * 0.01 {
		return
	}
	pelvis, _ := rig_anatomy_find(anatomy, "Pelvis")
	lift := (candidates[0].y + candidates[1].y - old[0].position.y - old[1].position.y) * 0.5
	moved := pelvis.position + [3]f32{0, lift, 0}
	if !pelvis.corrected && rig_surface_visibility_contains(volume, moved, height * 0.00001) {
		pelvis.position = moved
		rig_anatomy_put(anatomy, pelvis)
	}
	for i in 0 ..< 2 {
		old[i].position = candidates[i]
		rig_anatomy_put(anatomy, old[i])
	}
}

// HipFitting.Refine: the socket above the last separated thigh section,
// extended from the shaft below the groin.
rig_hip_fitting_refine :: proc(anatomy: ^Rig_Anatomy, sections: []Rig_Section, height: f32, volume: ^Rig_Surface_Visibility) {
	center := anatomy.symmetry_plane_x
	original: [2]Rig_Landmark
	original[0], _ = rig_anatomy_find(anatomy, "UpperLeg.L")
	original[1], _ = rig_anatomy_find(anatomy, "UpperLeg.R")
	candidates := [2][3]f32{original[0].position, original[1].position}
	for index in 0 ..< 2 {
		sign: f32 = index == 0 ? 1 : -1
		old := original[index]
		if old.corrected {
			continue
		}
		hip := old.position
		knee := rig_anatomy_get(anatomy, index == 0 ? "LowerLeg.L" : "LowerLeg.R")
		leg := make([dynamic]Rig_Section, 0, 64, context.temp_allocator)
		for s in sections {
			if s.center.y > knee.y + (hip.y - knee.y) * 0.35 && s.center.y < hip.y + height * 0.01 && (s.center.x - center) * sign > height * 0.02 && abs(s.center.x - hip.x) < height * 0.07 && s.radius < height * 0.1 {
				append(&leg, s)
			}
		}
		if len(leg) == 0 {
			continue
		}
		top := leg[0]
		for s in leg {
			if s.center.y > top.center.y {
				top = s
			}
		}
		if top.center.y > hip.y - height * 0.025 || top.minimum_radius < height * 0.012 {
			continue
		}
		shaft := make([dynamic]Rig_Section, 0, 16, context.temp_allocator)
		for s in leg {
			if s.center.y < top.center.y - height * 0.02 && s.center.y > top.center.y - height * 0.08 {
				append(&shaft, s)
			}
		}
		if len(shaft) < 4 {
			continue
		}
		mean, slope, ok := shaft_fit(shaft[:], height)
		if !ok {
			continue
		}
		y := top.center.y + top.minimum_radius
		candidate := mean + slope * (y - mean.y)
		if !rig_finite(candidate) || candidate.y >= hip.y || (candidate.x - center) * sign < height * 0.01 || rig_distance(candidate, hip) > rig_distance(hip, knee) * 0.2 {
			continue
		}
		inside := true
		for i in 0 ..= 20 {
			if !rig_surface_visibility_contains(volume, rig_lerp(knee, candidate, f32(i) / 20), height * 0.00001) {
				inside = false
				break
			}
		}
		if !inside {
			continue
		}
		candidates[index] = candidate
	}
	if abs(candidates[0].y - candidates[1].y) > abs(original[0].position.y - original[1].position.y) + height * 0.005 {
		return
	}
	for i in 0 ..< 2 {
		original[i].position = candidates[i]
		rig_anatomy_put(anatomy, original[i])
	}
}

Rig_Foot_Fit :: struct {
	joint, end: [3]f32,
}

// FootFitting.Toe: the forefoot from the measured footprint.
rig_foot_fitting_toe :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side, h: f32) -> Maybe(Rig_Foot_Fit) {
	sign: f32 = side == .L ? 1 : -1
	bottom := rig_anatomy_get(anatomy, "Root").y
	ankle := rig_anatomy_get(anatomy, side == .L ? "Foot.L" : "Foot.R")
	points := make([dynamic][3]f32, 0, 256, context.temp_allocator)
	for m in character.meshes {
		if m.kind != .Body {
			continue
		}
		for p in m.vertices {
			if (p.x - anatomy.symmetry_plane_x) * sign > h * 0.01 && p.y < bottom + h * 0.05 && rig_distance({p.x, ankle.y, p.z}, ankle) < h * 0.16 {
				append(&points, p)
			}
		}
	}
	if len(points) < 12 {
		return nil
	}
	mean := rig_mean(points[:])
	xx, xz, zz: f32
	for p in points {
		d := p - mean
		xx += d.x * d.x
		xz += d.x * d.z
		zz += d.z * d.z
	}
	angle := 0.5 * libc.atan2(2 * xz, xx - zz)
	axis := [3]f32{libc.cos(angle), 0, libc.sin(angle)}
	if axis.z < 0 {
		axis = -axis
	}
	if axis.z < 0.5 {
		return nil
	}
	projected := make([]f32, len(points), context.temp_allocator)
	for p, i in points {
		projected[i] = rig_dot(p, axis)
	}
	slice.sort(projected)
	n := f32(len(projected) - 1)
	heel, tip := projected[int(n * 0.02)], projected[int(n * 0.98)]
	length := tip - heel
	if length < h * 0.04 || length > h * 0.23 {
		return nil
	}
	section_at :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side, ankle, axis: [3]f32, heel, length, fraction, h, bottom, sign: f32) -> Maybe([3]f32) {
		seed := ankle + axis * (heel + length * fraction - rig_dot(ankle, axis))
		seed.y = rig_anatomy_get(anatomy, side == .L ? "Toe.L" : "Toe.R").y
		best: Maybe([3]f32)
		distance := math.INF_F32
		for s in rig_mesh_sections_cut(character, seed, axis, h * 0.15, h * 0.00001, context.temp_allocator) {
			if (s.center.x - anatomy.symmetry_plane_x) * sign > h * 0.01 && s.center.y < bottom + h * 0.08 && s.radius < h * 0.09 {
				if d := rig_distance(s.center, seed); d < distance {
					distance = d
					best = s.center
				}
			}
		}
		return best
	}
	joint, has_joint := section_at(character, anatomy, side, ankle, axis, heel, length, 0.75, h, bottom, sign).?
	if !has_joint {
		return nil
	}
	end, has_end := section_at(character, anatomy, side, ankle, axis, heel, length, 0.97, h, bottom, sign).?
	if !has_end {
		return nil
	}
	return Rig_Foot_Fit{joint, end}
}

@(private = "file")
Wrist_Section :: struct {
	offset:  f32,
	section: Rig_Section,
}

// WristFitting.Detect: the forearm's bottleneck before the palm expands.
rig_wrist_fitting_detect :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side) -> Maybe([3]f32) {
	wrist := rig_anatomy_get(anatomy, side == .L ? "Hand.L" : "Hand.R")
	axis := rig_normalize(wrist - rig_anatomy_get(anatomy, side == .L ? "LowerArm.L" : "LowerArm.R"))
	h := anatomy.height
	sections := wrist_scan(character, wrist, axis, h)
	centers := make([dynamic][3]f32, 0, len(sections), context.temp_allocator)
	for s in sections {
		if s.section.radius < h * 0.045 {
			append(&centers, s.section.center)
		}
	}
	if refined, ok := wrist_centerline(centers[:], axis, h).?; ok && rig_dot(refined, axis) < 0.999 {
		axis = refined
		sections = wrist_scan(character, wrist, axis, h)
	}
	best := wrist_bottleneck(sections, h)
	if best != nil || rig_exact_active {
		return best
	}
	// On a stylised hand the seed can already cut several separate
	// fingers. Only then search farther up the forearm for a wider wrist.
	digits := 0
	for s in rig_mesh_sections_cut(character, wrist, axis, h * .12, h * .00001, context.temp_allocator) {
		if s.radius >= .005 * h && s.radius < .025 * h && rig_distance(s.center, wrist) < h * .08 {
			digits += 1
		}
	}
	if digits < 3 {
		return nil
	}
	return wrist_bottleneck(wrist_scan(character, wrist - axis * h * .065, axis, h, .13), h, .025, .065)
}

@(private = "file")
wrist_bottleneck :: proc(sections: []Wrist_Section, h: f32, minimum := f32(.01), maximum := f32(.045)) -> Maybe([3]f32) {
	best: Maybe([3]f32)
	best_score: f32 = 0
	outer: for item in sections {
		offset, section := item.offset, item.section
		radius := math.sqrt(section.area / math.PI)
		if radius < h * minimum || radius > h * maximum {
			continue
		}
		for s in sections {
			if abs(s.offset - offset) < h * 0.006 && s.section.area < section.area * 0.999 {
				continue outer
			}
		}
		// LINQ's Average of floats accumulates in double.
		proximal_sum: f64 = 0
		proximal, distal := 0, 0
		distal_max := math.NEG_INF_F32
		for s in sections {
			if s.offset < offset - h * 0.02 && s.offset > offset - h * 0.045 {
				proximal_sum += f64(s.section.area)
				proximal += 1
			}
			if s.offset > offset + h * 0.02 && s.offset < offset + h * 0.055 {
				distal_max = max(distal_max, s.section.radius)
				distal += 1
			}
		}
		if proximal < 4 || distal < 4 {
			continue
		}
		before := f32(proximal_sum / f64(proximal)) / section.area
		after := distal_max / section.radius
		if before < 1.15 || after < 1.12 {
			continue
		}
		score := libc.log(before) * 0.5 + libc.log(after) - abs(offset) / h * 0.5
		if score > best_score {
			best_score = score
			best = section.center
		}
	}
	return best
}

@(private = "file")
wrist_scan :: proc(character: ^Rig_Character, wrist, axis: [3]f32, h: f32, reach := f32(.085)) -> []Wrist_Section {
	sections := make([dynamic]Wrist_Section, 0, 67, context.temp_allocator)
	for i in 0 ..= 66 {
		offset := h * (-0.12 + f32(i) * 0.00225)
		seed := wrist + axis * offset
		best: Maybe(Rig_Section)
		distance := math.INF_F32
		for s in rig_mesh_sections_cut(character, seed, axis, h * reach, h * 0.00001, context.temp_allocator) {
			d := rig_distance(s.center, seed)
			if d < h * 0.04 && d < distance {
				distance = d
				best = s
			}
		}
		if s, ok := best.?; ok {
			append(&sections, Wrist_Section{offset, s})
		}
	}
	return sections[:]
}

@(private = "file")
wrist_centerline :: proc(centers: [][3]f32, estimate: [3]f32, h: f32) -> Maybe([3]f32) {
	if len(centers) < 8 {
		return nil
	}
	mean := rig_mean(centers)
	direction := estimate
	for _ in 0 ..< 12 {
		next: [3]f32
		for c in centers {
			d := c - mean
			next += d * rig_dot(d, direction)
		}
		if rig_length_sq(next) < h * h * 1e-10 {
			return nil
		}
		direction = rig_normalize(next)
	}
	if rig_dot(direction, estimate) < 0 {
		direction = -direction
	}
	if rig_dot(direction, estimate) < 0.9 {
		return nil
	}
	return direction
}
