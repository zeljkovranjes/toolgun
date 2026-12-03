// The optional MediaPipe hand prior (HandView.cs, HandPriorRefinement.cs):
// each hand is rendered from six directions with its real front and back mesh
// depth, the hand model reads 21 landmarks off each view, and those lifted
// back onto the surface propose finger joints. Mesh depth, local centres,
// digit topology and agreement between views gate every change; geometric
// fingertips and corrected points stay.
package domain

import "base:runtime"
import "core:math"
import vmem "core:mem/virtual"
import "core:slice"
import "core:strings"

// One orthographic crop of a hand (HandView), HAND_VIEW_RESOLUTION² pixels.
Rig_Hand_View :: struct {
	center: [3]f32,
	right:  [3]f32,
	up:     [3]f32,
	normal: [3]f32,
	extent: f32,
	// RGB in [0, 1], rows top down: the model's input.
	rgb:    []f32,
	// The nearest and farthest surface depth along normal per pixel; -inf
	// and +inf where nothing was drawn.
	front:  []f32,
	back:   []f32,
}

// The rotations of the hand's normal about its forward axis the views look
// along, in degrees: the back of the hand, then the palm, each straight and
// turned both ways.
RIG_HAND_VIEW_DEGREES :: [6]f32{0, 35, -35, 180, 145, 215}

// A point's pixel (x right, y down) and depth along the view's normal.
rig_hand_view_project :: proc "contextless" (v: ^Rig_Hand_View, point: [3]f32) -> [3]f32 {
	R :: f32(HAND_VIEW_RESOLUTION)
	d := point - v.center
	return {(rig_dot(d, v.right) / v.extent + 0.5) * R, (0.5 - rig_dot(d, v.up) / v.extent) * R, rig_dot(d, v.normal)}
}

// The surface point under a pixel, halfway between its front and back depth.
// Small gaps between separately modelled phalanges are allowed (the nearest
// drawn pixel within two); larger silhouette misses are not.
rig_hand_view_lift :: proc "contextless" (v: ^Rig_Hand_View, pixel: [3]f32) -> (point: [3]f32, ok: bool) {
	R :: HAND_VIEW_RESOLUTION
	if !rig_finite(pixel) {
		return
	}
	x := int(math.floor(pixel.x))
	y := int(math.floor(pixel.y))
	if x < 0 || x >= R || y < 0 || y >= R {
		return
	}
	best := -1
	distance := 10
	for dy in -2 ..= 2 {
		for dx in -2 ..= 2 {
			px, py := x + dx, y + dy
			if px < 0 || px >= R || py < 0 || py >= R {
				continue
			}
			index := py * R + px
			d := dx * dx + dy * dy
			if d < distance && rig_finite_f(v.front[index]) {
				best = index
				distance = d
			}
		}
	}
	if best < 0 {
		return
	}
	depth := (v.front[best] + v.back[best]) * 0.5
	return v.center + v.right * ((pixel.x / f32(R) - 0.5) * v.extent) + v.up * ((0.5 - pixel.y / f32(R)) * v.extent) + v.normal * depth, true
}

// What the six views draw: the body triangles wholly in the hand region and
// their vertices' normals, gathered once for every view.
@(private = "file")
Hand_Scene :: struct {
	// Corners, three per triangle, in mesh then triangle order.
	corners: [][3]f32,
	// Area-weighted vertex normals, normalized; zero where the sum was too
	// short, which each view replaces by its own normal.
	normals: [][3]f32,
	// The hand region's vertices, for the crop bounds.
	points:  [][3]f32,
	wrist:   [3]f32,
	frame:   Rig_Hand_Frame,
	views:   []Rig_Hand_View,
}

// HandView.Render: the six crops of a side's hand, none without a hand frame
// or with fewer than 12 hand vertices. Views draw on several threads.
rig_hand_view_render :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side, allocator := context.allocator) -> []Rig_Hand_View {
	frame, has_frame := anatomy.hands[side].?
	if !has_frame {
		return nil
	}
	wrist := rig_anatomy_get(anatomy, side == .L ? "Hand.L" : "Hand.R")
	height := anatomy.height
	radius_sq := (height * 0.16) * (height * 0.16)
	behind := -height * 0.025

	points := make([dynamic][3]f32, 0, 1024, allocator)
	corners := make([dynamic][3]f32, 0, 4096, allocator)
	normals := make([dynamic][3]f32, 0, 4096, allocator)
	inside := make([dynamic]bool, context.temp_allocator)
	sums := make([dynamic][3]f32, context.temp_allocator)
	for &part in character.meshes {
		if part.kind != .Body {
			continue
		}
		// InHand per vertex, and the hand vertices in mesh order.
		resize(&inside, len(part.vertices))
		any_inside := false
		for p, i in part.vertices {
			d := p - wrist
			inside[i] = rig_dot(d, d) < radius_sq && rig_dot(d, frame.forward) > behind
			if inside[i] {
				append(&points, p)
				any_inside = true
			}
		}
		if !any_inside {
			continue
		}
		// Normals summed over every triangle of the part, kept only where a
		// drawn triangle uses them.
		resize(&sums, len(part.vertices))
		slice.zero(sums[:])
		t := part.triangles
		for k := 0; k + 2 < len(t); k += 3 {
			a, b, c := t[k], t[k + 1], t[k + 2]
			if !inside[a] && !inside[b] && !inside[c] {
				continue
			}
			pa := part.vertices[a]
			n := rig_cross(part.vertices[b] - pa, part.vertices[c] - pa)
			sums[a] += n
			sums[b] += n
			sums[c] += n
		}
		for k := 0; k + 2 < len(t); k += 3 {
			a, b, c := t[k], t[k + 1], t[k + 2]
			if !inside[a] || !inside[b] || !inside[c] {
				continue
			}
			for i in t[k:k + 3] {
				append(&corners, part.vertices[i])
				n := sums[i]
				append(&normals, rig_length_sq(n) > 1e-12 ? rig_normalize(n) : [3]f32{})
			}
		}
	}
	if len(points) < 12 {
		return nil
	}

	R :: HAND_VIEW_RESOLUTION
	degrees := RIG_HAND_VIEW_DEGREES
	scene := Hand_Scene {
		corners = corners[:],
		normals = normals[:],
		points  = points[:],
		wrist   = wrist,
		frame   = frame,
		views   = make([]Rig_Hand_View, len(degrees), allocator),
	}
	for &view, i in scene.views {
		normal := rig_rotate(rig_q_axis_angle(frame.forward, degrees[i] * math.PI / 180), frame.normal)
		view.normal = normal
		view.rgb = make([]f32, R * R * 3, allocator)
		view.front = make([]f32, R * R, allocator)
		view.back = make([]f32, R * R, allocator)
	}
	rig_parallel_for(len(scene.views), len(scene.views), &scene, proc(data: rawptr, worker, item: int) {
		render_hand_view((^Hand_Scene)(data), &(^Hand_Scene)(data).views[item])
	})
	return scene.views
}

@(private = "file")
render_hand_view :: proc(s: ^Hand_Scene, view: ^Rig_Hand_View) {
	normal := view.normal
	right := rig_normalize(rig_cross(s.frame.forward, normal))
	up := rig_normalize(rig_cross(normal, right))
	xmin, xmax := math.INF_F32, math.NEG_INF_F32
	ymin, ymax := math.INF_F32, math.NEG_INF_F32
	for p in s.points {
		x := rig_dot(p - s.wrist, right)
		y := rig_dot(p - s.wrist, up)
		xmin, xmax = min(xmin, x), max(xmax, x)
		ymin, ymax = min(ymin, y), max(ymax, y)
	}
	view.right = right
	view.up = up
	view.center = s.wrist + right * ((xmin + xmax) * 0.5) + up * ((ymin + ymax) * 0.5)
	view.extent = max(xmax - xmin, ymax - ymin) * 1.25
	slice.fill(view.rgb, 0.08)
	slice.fill(view.front, math.NEG_INF_F32)
	slice.fill(view.back, math.INF_F32)
	light := rig_normalize(normal + up * 0.4 + right * 0.35)
	for k := 0; k < len(s.corners); k += 3 {
		n: [3][3]f32
		for j in 0 ..< 3 {
			n[j] = s.normals[k + j]
			if n[j] == {} {
				n[j] = normal
			}
		}
		draw_hand_triangle(view, light, rig_hand_view_project(view, s.corners[k]), rig_hand_view_project(view, s.corners[k + 1]), rig_hand_view_project(view, s.corners[k + 2]), n[0], n[1], n[2])
	}
}

// HandView.Triangle: every pixel centre inside the triangle lowers the back
// depth; the nearest one also sets the front depth and a lit skin colour.
@(private = "file")
draw_hand_triangle :: proc "contextless" (view: ^Rig_Hand_View, light, a, b, c, na, nb, nc: [3]f32) {
	R :: HAND_VIEW_RESOLUTION
	edge :: #force_inline proc "contextless" (p, q: [3]f32, x, y: f32) -> f32 {
		return (x - p.x) * (q.y - p.y) - (y - p.y) * (q.x - p.x)
	}
	area := edge(a, b, c.x, c.y)
	if abs(area) < 1e-6 {
		return
	}
	xmin := max(0, int(math.floor(min(a.x, b.x, c.x))))
	xmax := min(R - 1, int(math.ceil(max(a.x, b.x, c.x))))
	ymin := max(0, int(math.floor(min(a.y, b.y, c.y))))
	ymax := min(R - 1, int(math.ceil(max(a.y, b.y, c.y))))
	for y in ymin ..= ymax {
		for x in xmin ..= xmax {
			px, py := f32(x) + 0.5, f32(y) + 0.5
			u := edge(b, c, px, py) / area
			v := edge(c, a, px, py) / area
			w := 1 - u - v
			if u < 0 || v < 0 || w < 0 {
				continue
			}
			index := y * R + x
			z := u * a.z + v * b.z + w * c.z
			view.back[index] = min(view.back[index], z)
			if z <= view.front[index] {
				continue
			}
			view.front[index] = z
			n := na * u + nb * v + nc * w
			if rig_length_sq(n) > 1e-12 {
				n = rig_normalize(n)
			}
			shade := 0.45 + 0.5 * abs(rig_dot(n, light))
			view.rgb[index * 3] = shade * 0.78
			view.rgb[index * 3 + 1] = shade * 0.68
			view.rgb[index * 3 + 2] = shade * 0.59
		}
	}
}

// One view the model saw a hand in (presence 0.75 or more, at least 18
// landmarks on the mesh, the wrist where the anatomy has it), with its
// landmarks lifted onto the mesh.
Rig_Hand_Observation :: struct {
	view:       ^Rig_Hand_View,
	prediction: Hand_Prediction,
	points:     [HAND_LANDMARKS]Maybe([3]f32),
}

@(private = "file")
Hand_Runs :: struct {
	model:       Hand_Landmark_Model,
	views:       []Rig_Hand_View,
	predictions: []Hand_Prediction,
	errors:      []string,
}

// The first half of HandPriorRefinement.Refine: the side's six views, run
// through the model on several threads at once, and the ones it saw the hand
// in. error is the model's when it could not run.
rig_hand_prior_observe :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side, model: Hand_Landmark_Model, allocator := context.allocator) -> (views: []Rig_Hand_View, observations: []Rig_Hand_Observation, error: string) {
	views = rig_hand_view_render(character, anatomy, side, allocator)
	runs := Hand_Runs {
		model       = model,
		views       = views,
		predictions = make([]Hand_Prediction, len(views), allocator),
		errors      = make([]string, len(views), allocator),
	}
	rig_parallel_for(len(views), len(views), &runs, proc(data: rawptr, worker, item: int) {
		r := (^Hand_Runs)(data)
		r.predictions[item], r.errors[item] = r.model.predict(r.model.data, r.views[item].rgb)
	})
	for e in runs.errors {
		if e != "" {
			return views, nil, e
		}
	}

	height := anatomy.height
	wrist := rig_anatomy_get(anatomy, side == .L ? "Hand.L" : "Hand.R")
	accepted := make([dynamic]Rig_Hand_Observation, 0, len(views), allocator)
	for &view, i in views {
		prediction := runs.predictions[i]
		// Presence is a distinct model output. Handedness is never used as
		// landmark confidence.
		if !rig_finite_f(prediction.presence) || prediction.presence < 0.75 {
			continue
		}
		o := Rig_Hand_Observation {
			view       = &view,
			prediction = prediction,
		}
		lifted := 0
		for pixel, j in prediction.pixels {
			if p, ok := rig_hand_view_lift(&view, pixel); ok {
				o.points[j] = p
				lifted += 1
			}
		}
		if lifted < 18 {
			continue
		}
		expected := rig_hand_view_project(&view, wrist)
		pixel := prediction.pixels[0]
		if !rig_finite(pixel) || math.sqrt((pixel.x - expected.x) * (pixel.x - expected.x) + (pixel.y - expected.y) * (pixel.y - expected.y)) * view.extent / HAND_VIEW_RESOLUTION > height * 0.04 {
			continue
		}
		append(&accepted, o)
	}
	return views, accepted[:], ""
}

// HandPriorRefinement.Refine: moves a side's finger joints to the model's
// proposals where they are better supported than geometry's. The model always
// predicts five digits, so a four-digit or fused hand keeps geometry.
rig_hand_prior_refine :: proc(character: ^Rig_Character, anatomy: ^Rig_Anatomy, side: Rig_Side, model: Hand_Landmark_Model) -> Rig_Hand_Refinement_Report {
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != nil {
		return {status = "Geometry fallback: out of memory"}
	}
	defer vmem.arena_destroy(&arena)
	scratch := vmem.arena_allocator(&arena)

	suffix := side == .L ? ".L" : ".R"
	for finger in RIG_FINGERS {
		if !rig_anatomy_has(anatomy, strings.concatenate({finger, "Tip", suffix}, scratch)) {
			return {status = "Geometry fallback: nonstandard finger topology"}
		}
	}
	views, observations, error := rig_hand_prior_observe(character, anatomy, side, model, scratch)
	if error != "" {
		return {status = strings.concatenate({"Geometry fallback: ", error})}
	}
	if len(observations) < 2 {
		return {status = "Geometry fallback: insufficient multi-view agreement", views = len(views), accepted_views = len(observations)}
	}
	height := anatomy.height
	wrist := rig_anatomy_get(anatomy, side == .L ? "Hand.L" : "Hand.R")

	surface := make([dynamic][3]f32, 0, 1024, scratch)
	reach := height * 0.17
	for &part in character.meshes {
		if part.kind == .Body {
			for p in part.vertices {
				if rig_distance(p, wrist) < reach {
					append(&surface, p)
				}
			}
		}
	}

	changes := make([dynamic]Rig_Landmark, 0, 15, scratch)
	empty_scores := false
	digits: for digit in 0 ..< 5 {
		finger := RIG_FINGERS[digit]
		source: [4]Rig_Landmark
		for joint, j in ([4]string{"1", "2", "3", "Tip"}) {
			ok: bool
			if source[j], ok = rig_anatomy_find(anatomy, strings.concatenate({finger, joint, suffix}, scratch)); !ok {
				continue digits
			}
		}
		candidate: [4][3]f32
		confidence: [4]f32
		votes := make([dynamic]^Rig_Hand_Observation, 0, len(observations), scratch)
		agreed := make([dynamic]^Rig_Hand_Observation, 0, len(observations), scratch)
		for joint in 0 ..< 4 {
			if source[joint].corrected {
				candidate[joint] = source[joint].position
				confidence[joint] = 1
				continue
			}
			index := 1 + digit * 4 + joint
			clear(&votes)
			for &o in observations {
				if _, ok := o.points[index].?; ok {
					append(&votes, &o)
				}
			}
			if len(votes) < 2 {
				continue digits
			}
			near := height * 0.006
			// The vote most others agree with; the first of equals.
			best: ^Rig_Hand_Observation
			best_count := -1
			for o in votes {
				count := 0
				for v in votes {
					if rig_distance(o.points[index].?, v.points[index].?) < near {
						count += 1
					}
				}
				if count > best_count {
					best, best_count = o, count
				}
			}
			clear(&agreed)
			different := false
			for v in votes {
				if rig_distance(best.points[index].?, v.points[index].?) < near {
					append(&agreed, v)
					// Front and back alone are the same projection: a second,
					// genuinely different viewing angle is needed.
					if abs(rig_dot(best.view.normal, v.view.normal)) < 0.95 {
						different = true
					}
				}
			}
			if len(agreed) < 2 || !different {
				continue digits
			}
			sum: [3]f32
			for v in agreed {
				sum += v.points[index].?
			}
			candidate[joint] = sum / f32(len(agreed))
			spread, presence: f32
			for v in agreed {
				spread += rig_distance(v.points[index].?, candidate[joint])
				presence += v.prediction.presence
			}
			spread /= f32(len(agreed))
			presence /= f32(len(agreed))
			confidence[joint] = presence * (1 - spread / (height * 0.012))
		}
		// Digit extrema from 3D segmentation stay authoritative; a 2D finger
		// identity that disagrees is rejected.
		if rig_distance(candidate[3], source[3].position) > height * 0.012 {
			continue
		}
		candidate[3] = source[3].position
		for joint in 0 ..< 3 {
			if source[joint].corrected {
				continue
			}
			direction := candidate[joint + 1] - candidate[joint]
			if rig_length_sq(direction) < 1e-8 {
				continue digits
			}
			candidate[joint] = rig_body_detector_refine_center(surface[:], candidate[joint], direction, height * 0.004)
			if rig_distance(candidate[joint], source[joint].position) > height * 0.018 {
				continue digits
			}
		}
		if !hand_chain_plausible(candidate, height) {
			continue
		}
		current := [4][3]f32{source[0].position, source[1].position, source[2].position, source[3].position}
		candidate_score, ok_candidate := hand_chain_score(candidate, digit, observations[:], surface[:], height, scratch)
		current_score, ok_current := hand_chain_score(current, digit, observations[:], surface[:], height, scratch)
		if !ok_candidate || !ok_current {
			// The library's Average over no errors throws, which its refiner
			// reports as a fallback.
			empty_scores = true
			break
		}
		if candidate_score + 0.001 >= current_score {
			continue
		}
		for j in 0 ..< 3 {
			if !source[j].corrected && rig_distance(candidate[j], source[j].position) > height * 0.0001 {
				append(&changes, Rig_Landmark{role = source[j].role, position = candidate[j], confidence = rig_clamp(confidence[j], 0, 1)})
			}
		}
	}
	if empty_scores {
		return {status = "Geometry fallback: Sequence contains no elements"}
	}
	thumb := false
	for c in changes {
		rig_anatomy_put(anatomy, c)
		thumb ||= strings.has_prefix(c.role, "Thumb")
	}
	if thumb {
		_ = rig_thumb_fitting_refine(character, anatomy, side)
	}
	if len(changes) > 0 {
		_ = rig_finger_alignment_refine(character, anatomy, side)
	}
	status := len(changes) > 0 ? "Refined with mesh-supported hand prior" : "Geometry retained: no better supported candidate"
	return {status = status, views = len(views), accepted_views = len(observations), adjusted_joints = len(changes)}
}

// How well a chain fits the views and the mesh: for each joint the mean of
// its two nearest observations plus its distance from the local centre, in
// heights. ok is false when a joint has no observation at all.
@(private = "file")
hand_chain_score :: proc(chain: [4][3]f32, digit: int, observations: []Rig_Hand_Observation, surface: [][3]f32, height: f32, scratch: runtime.Allocator) -> (score: f32, ok: bool) {
	errors := make([dynamic]f32, 0, len(observations), scratch)
	for j in 0 ..< 3 {
		index := 1 + digit * 4 + j
		clear(&errors)
		for &o in observations {
			if p, has := o.points[index].?; has {
				append(&errors, rig_distance(chain[j], p) / height)
			}
		}
		if len(errors) == 0 {
			return 0, false
		}
		slice.sort(errors[:])
		take := min(2, len(errors))
		mean: f32
		for e in errors[:take] {
			mean += e
		}
		score += mean / f32(take)
		center := rig_body_detector_refine_center(surface, chain[j], chain[j + 1] - chain[j], height * 0.004)
		score += rig_distance(chain[j], center) / height
	}
	return score, true
}

// Phalanx lengths within 0.2-5 % of height and within five times of each
// other, and no joint bent back past about 81°.
@(private = "file")
hand_chain_plausible :: proc(chain: [4][3]f32, height: f32) -> bool {
	lengths: [3]f32
	for i in 0 ..< 3 {
		lengths[i] = rig_distance(chain[i], chain[i + 1])
		if lengths[i] < height * 0.002 || lengths[i] > height * 0.05 {
			return false
		}
	}
	if max(lengths[0], lengths[1], lengths[2]) > min(lengths[0], lengths[1], lengths[2]) * 5 {
		return false
	}
	for i in 0 ..< 2 {
		if rig_dot(rig_normalize(chain[i + 1] - chain[i]), rig_normalize(chain[i + 2] - chain[i + 1])) < 0.15 {
			return false
		}
	}
	return true
}
