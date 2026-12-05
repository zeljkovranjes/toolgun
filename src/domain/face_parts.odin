// Face shapes: the parts that are not skin, and the checks on each shape.
// Eyes turn about their centres as the source's eyes turn; the lower teeth
// and tongue move rigidly with the jaw the transferred chin describes; upper
// teeth stay with the skull; lashes, brows, hair and other cards ride the
// skin under them, fading out with distance.
package domain

import "core:fmt"
import "core:strings"
import "core:math/linalg"

// Fills the displacements of the target's eyes, teeth, tongue and attached
// parts for every shape, from the skin's and the source's eyes.
@(private)
carry_parts :: proc(result: ^Face_Transfer, source_meshes: []Mesh, shapes: []Face_Source_Shape, similarity: Face_Similarity, displacement: [][][3]f32) {
	source, target := &result.source, &result.target
	turn := similarity.rotation
	turn_back := linalg.transpose(turn)

	// Eyes: the side's centre of turning (the sphere through its largest
	// part), the source's eye of that side.
	Eye :: struct {
		center:        [3]f32,
		source_points: [dynamic]i32,
		target_points: [dynamic]i32,
	}
	eyes: [2]Eye
	for side in 0 ..< 2 {
		part := side == 0 ? Face_Part.Eye_Left : Face_Part.Eye_Right
		eyes[side].center = target.eye_centers[side]
		eyes[side].source_points = make([dynamic]i32, context.temp_allocator)
		eyes[side].target_points = make([dynamic]i32, context.temp_allocator)
		for p, i in source.part {
			if p == part {
				append(&eyes[side].source_points, i32(i))
			}
		}
		for p, i in target.part {
			if p == part {
				append(&eyes[side].target_points, i32(i))
			}
		}
	}

	// The jaw: skin below the mouth's corners, between them and in front.
	jaw := make([dynamic]i32, context.temp_allocator)
	if mouth, width, ok := face_mouth(result.target_markers); ok {
		chin_y := result.target_markers[.Chin].found ? result.target_markers[.Chin].position.y : mouth.y - width
		for p, i in target.points {
			if target.part[i] != .Skin {
				continue
			}
			if p.y < mouth.y - width * 0.12 && p.y > chin_y - width * 0.3 && abs(p.x - mouth.x) < width * 0.8 && p.z > mouth.z - width * 0.9 {
				append(&jaw, i32(i))
			}
		}
	}

	// Attached points: the skin under each, and how much they follow it.
	// Parts lying on the skin (brows, lashes, beards) bend with it point by
	// point; parts standing off it (glasses, headphones, hair buns) move
	// whole, as the skin under their near points moves on average.
	Ride :: struct {
		point:    i32,
		triangle: i32,
		bary:     [3]f32,
		weight:   f32,
	}
	rides := make([dynamic]Ride, context.temp_allocator)
	skin_keep := make([]bool, len(target.triangles), context.temp_allocator)
	for t, i in target.triangles {
		skin_keep[i] = target.part[t[0]] == .Skin
	}
	skin_tree := face_bvh_make(target.points, target.triangles, skin_keep, context.temp_allocator)
	near, far := target.height * 0.01, target.height * 0.08
	on_skin := make([]int, len(target.components), context.temp_allocator)
	for part, i in target.part {
		if part != .Attached {
			continue
		}
		t, q, bary, found := face_bvh_closest(&skin_tree, target.points[i], far)
		if !found {
			continue
		}
		distance := linalg.length(q - target.points[i])
		if distance <= near * 2 {
			on_skin[target.component[i]] += 1
		}
		weight := clamp(1 - (distance - near) / (far - near), 0, 1)
		if weight > 0 {
			append(&rides, Ride{point = i32(i), triangle = i32(t), bary = bary, weight = weight})
		}
	}
	// Per rigid part, its riders (indices into rides) and its points.
	Rigid :: struct {
		rides:  [dynamic]int,
		points: [dynamic]i32,
	}
	rigid := make(map[i32]Rigid, 8, context.temp_allocator)
	for c, k in target.components {
		if c.part == .Attached && on_skin[k] * 2 < c.points {
			rigid[i32(k)] = {rides = make([dynamic]int, context.temp_allocator), points = make([dynamic]i32, context.temp_allocator)}
		}
	}
	for r, k in rides {
		if g, ok := &rigid[target.component[r.point]]; ok {
			append(&g.rides, k)
		}
	}
	for _, i in target.points {
		if g, ok := &rigid[target.component[i]]; ok {
			append(&g.points, i32(i))
		}
	}

	rest := make([][3]f32, len(source.points), context.temp_allocator)
	moved := make([][3]f32, len(source.points), context.temp_allocator)
	for shape, si in shapes {
		d := displacement[si]
		// Eyes.
		point_delta := make([][3]f32, len(source.points), context.temp_allocator)
		for m in 0 ..< len(source_meshes) {
			if m >= len(shape.deltas) || shape.deltas[m] == nil {
				continue
			}
			for delta, v in shape.deltas[m] {
				if p := source.point_of[m][v]; p >= 0 && delta != {} {
					point_delta[p] = source.rotation * delta
				}
			}
		}
		for &eye in eyes {
			if len(eye.source_points) < 3 || len(eye.target_points) == 0 {
				continue
			}
			any := false
			for p, k in eye.source_points {
				rest[k] = source.points[p]
				moved[k] = source.points[p] + point_delta[p]
				any ||= point_delta[p] != {}
			}
			if !any {
				continue
			}
			rotation, _, _, _ := face_fit_rotation(rest[:len(eye.source_points)], moved[:len(eye.source_points)])
			r := turn * rotation * turn_back
			for p in eye.target_points {
				q := target.points[p] - eye.center
				d[p] = r * q - q
			}
		}
		// Lower teeth and tongue with the jaw.
		if len(jaw) >= 8 {
			jaw_rest := make([][3]f32, len(jaw), context.temp_allocator)
			jaw_moved := make([][3]f32, len(jaw), context.temp_allocator)
			any := false
			for p, k in jaw {
				jaw_rest[k] = target.points[p]
				jaw_moved[k] = target.points[p] + d[p]
				any ||= d[p] != {}
			}
			if any {
				rotation, _, from, to := face_fit_rotation(jaw_rest, jaw_moved)
				for part, i in target.part {
					if part == .Teeth_Lower || part == .Tongue {
						p := target.points[i]
						d[i] = rotation * (p - from) + to - p
					}
				}
			}
		}
		// Riders.
		for r in rides {
			t := target.triangles[r.triangle]
			under := d[t[0]] * r.bary[0] + d[t[1]] * r.bary[1] + d[t[2]] * r.bary[2]
			d[r.point] = under * r.weight
		}
		for _, g in rigid {
			if len(g.rides) < 3 {
				continue
			}
			from := make([][3]f32, len(g.rides), context.temp_allocator)
			to := make([][3]f32, len(g.rides), context.temp_allocator)
			weights := make([]f32, len(g.rides), context.temp_allocator)
			for k, j in g.rides {
				r := rides[k]
				t := target.triangles[r.triangle]
				from[j] = target.points[r.point]
				to[j] = from[j] + d[t[0]] * r.bary[0] + d[t[1]] * r.bary[1] + d[t[2]] * r.bary[2]
				weights[j] = r.weight
			}
			rotation, _, a, b := face_fit_rotation(from, to, weights)
			for i in g.points {
				p := target.points[i]
				d[i] = rotation * (p - a) + b - p
			}
		}
	}
}

// What a shape does wrong on the target: triangles turned over or stretched
// far, lone points shooting out, the mouth's skin inside the teeth and the
// eyelids inside the eyes (only where they were not at rest).
face_quality :: proc(target: ^Face_Head, deformed: [][3]f32, d: [][3]f32, normals: [][3]f32) -> (q: Face_Shape_Quality) {
	h := target.height
	skin_triangles := make([dynamic][3]i32, context.temp_allocator)
	for t in target.triangles {
		if target.part[t[0]] == .Skin {
			append(&skin_triangles, t)
		}
	}
	for t in target.triangles {
		if target.part[t[0]] != .Skin || d[t[0]] == {} && d[t[1]] == {} && d[t[2]] == {} {
			continue
		}
		a, b, c := target.points[t[0]], target.points[t[1]], target.points[t[2]]
		n0 := linalg.cross(b - a, c - a)
		n1 := linalg.cross(deformed[t[1]] - deformed[t[0]], deformed[t[2]] - deformed[t[0]])
		bad := false
		if linalg.dot(n0, n1) < 0 {
			q.flipped += 1
			bad = true
		}
		ratio := linalg.length(n1) / max(linalg.length(n0), 1e-20)
		if ratio > 6 || ratio < 1.0 / 6 {
			q.stretched += 1
			bad = true
		}
		if bad && hidden_from_front(target.points, skin_triangles[:], (a + b + c) / 3, h * 0.004) {
			q.hidden += 1
		}
	}
	for p, i in target.points {
		_ = p
		if target.part[i] != .Skin || linalg.length(d[i]) < h * 0.01 {
			continue
		}
		neighbors := face_neighbors_of(target, i)
		if len(neighbors) == 0 {
			continue
		}
		mean: [3]f32
		for j in neighbors {
			mean += d[j]
		}
		mean /= f32(len(neighbors))
		deviation := linalg.length(d[i] - mean)
		if deviation > h * 0.015 && deviation > 0.75 * max(linalg.length(d[i]), linalg.length(mean)) {
			q.spikes += 1
		}
	}
	// The mouth's skin inside the teeth.
	teeth := make([]bool, len(target.triangles), context.temp_allocator)
	any_teeth := false
	for t, i in target.triangles {
		part := target.part[t[0]]
		teeth[i] = part == .Teeth_Upper || part == .Teeth_Lower
		any_teeth ||= teeth[i]
	}
	if any_teeth {
		rest_tree := face_bvh_make(target.points, target.triangles, teeth, context.temp_allocator)
		moved_tree := face_bvh_make(deformed, target.triangles, teeth, context.temp_allocator)
		reach := h * 0.08
		inside :: proc(tree: ^Face_Bvh, p: [3]f32, reach, margin: f32) -> bool {
			t, q, _, found := face_bvh_closest(tree, p, reach)
			if !found {
				return false
			}
			tri := tree.triangles[t]
			a, b, c := tree.points[tri[0]], tree.points[tri[1]], tree.points[tri[2]]
			n := linalg.normalize0(linalg.cross(b - a, c - a))
			return linalg.dot(p - q, n) < -margin
		}
		for i in 0 ..< len(target.points) {
			if target.part[i] != .Skin || d[i] == {} {
				continue
			}
			if inside(&moved_tree, deformed[i], reach, h * 0.002) && !inside(&rest_tree, target.points[i], reach, h * 0.002) {
				q.lips_in_teeth += 1
			}
		}
	}
	// Eyelids inside the eyes: skin outside an eyeball's sphere at rest that
	// sinks into it by more than a margin, at the shape's full weight or at
	// half of it (a morph moves in a straight line).
	margin := h * 0.002
	for side in 0 ..< 2 {
		center, radius := target.eye_centers[side], target.eye_radii[side]
		if radius <= 0 {
			continue
		}
		for p, i in target.points {
			if target.part[i] != .Skin || d[i] == {} || linalg.length(p - center) > radius * 1.6 || linalg.length(p - center) < radius * 0.95 {
				continue
			}
			deep := radius * 0.95 - margin
			if linalg.length(deformed[i] - center) < deep || linalg.length(p + d[i] * 0.5 - center) < deep {
				q.lids_in_eyes += 1
			}
		}
	}
	_ = normals
	return
}

// Whether a shape does something wrong that shows: what face_quality_words
// says, less the triangles squeezed out of sight inside the mouth.
face_quality_alarming :: proc(q: Face_Shape_Quality) -> bool {
	return q.flipped + q.stretched > q.hidden || q.spikes > 0 || q.lips_in_teeth > 0 || q.lids_in_eyes > 0
}

// The quality in words for a report: "" when nothing is wrong.
face_quality_words :: proc(q: Face_Shape_Quality, allocator := context.allocator) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	counted :: proc(parts: ^[dynamic]string, n: int, one, many: string) {
		if n > 0 {
			append(parts, fmt.tprintf("%d %s", n, n == 1 ? one : many))
		}
	}
	// Out of sight (inside the mouth, behind the lips): said apart.
	seen_flipped, seen_stretched := q.flipped, q.stretched
	hidden := q.hidden
	take := min(hidden, seen_stretched)
	seen_stretched -= take
	seen_flipped -= min(hidden - take, seen_flipped)
	counted(&parts, seen_flipped, "triangle turned over", "triangles turned over")
	counted(&parts, seen_stretched, "triangle stretched 6 times", "triangles stretched 6 times")
	if hidden > 0 {
		append(&parts, fmt.tprintf("%d %s inside the mouth, out of sight", hidden, hidden == 1 ? "triangle squeezed" : "triangles squeezed"))
	}
	counted(&parts, q.spikes, "point shooting out", "points shooting out")
	counted(&parts, q.lips_in_teeth, "lip point inside the teeth", "lip points inside the teeth")
	counted(&parts, q.lids_in_eyes, "eyelid point inside an eye", "eyelid points inside the eyes")
	return strings.join(parts[:], ", ", allocator)
}

// Whether skin covers the point seen from the front (+z): a skin triangle
// over it, nearer the viewer by more than margin.
@(private)
hidden_from_front :: proc(points: [][3]f32, triangles: [][3]i32, p: [3]f32, margin: f32) -> bool {
	for t in triangles {
		a, b, c := points[t[0]], points[t[1]], points[t[2]]
		if max(a.z, b.z, c.z) < p.z + margin || p.x < min(a.x, b.x, c.x) || p.x > max(a.x, b.x, c.x) || p.y < min(a.y, b.y, c.y) || p.y > max(a.y, b.y, c.y) {
			continue
		}
		det := (b.y - c.y) * (a.x - c.x) + (c.x - b.x) * (a.y - c.y)
		if abs(det) < 1e-20 {
			continue
		}
		u := ((b.y - c.y) * (p.x - c.x) + (c.x - b.x) * (p.y - c.y)) / det
		v := ((c.y - a.y) * (p.x - c.x) + (a.x - c.x) * (p.y - c.y)) / det
		w := 1 - u - v
		if u < 0 || v < 0 || w < 0 {
			continue
		}
		if u * a.z + v * b.z + w * c.z > p.z + margin {
			return true
		}
	}
	return false
}

// Smooths a shape's skin where it turns triangles over: the points of each
// turned triangle and their neighbours take the mean of their neighbours'
// moves, a step at a time, and later steps also ease those points back
// towards rest, keeping the step with the fewest turned over (none, mostly).
// Where the transfer creases a small feature (thin triangles along closed
// lips), this keeps the skin whole and leaves the rest of the shape as it was.
@(private)
untangle :: proc(target: ^Face_Head, d: [][3]f32) {
	turned :: proc(target: ^Face_Head, d: [][3]f32, t: [3]i32) -> bool {
		a, b, c := target.points[t[0]], target.points[t[1]], target.points[t[2]]
		n0 := linalg.cross(b - a, c - a)
		n1 := linalg.cross(b + d[t[1]] - a - d[t[0]], c + d[t[2]] - a - d[t[0]])
		return linalg.dot(n0, n1) < 0
	}
	region := make([]bool, len(target.points), context.temp_allocator)
	next := make([][3]f32, len(target.points), context.temp_allocator)
	best: [][3]f32
	best_count := max(int)
	for step in 0 ..< 40 {
		count := 0
		for t in target.triangles {
			if target.part[t[0]] != .Skin || d[t[0]] == {} && d[t[1]] == {} && d[t[2]] == {} {
				continue
			}
			if turned(target, d, t) {
				count += 1
				for k in 0 ..< 3 {
					region[t[k]] = true
					for j in face_neighbors_of(target, int(t[k])) {
						if target.part[j] == .Skin {
							region[j] = true
						}
					}
				}
			}
		}
		if count < best_count {
			if best == nil {
				if count == 0 {
					return
				}
				best = make([][3]f32, len(d), context.temp_allocator)
			}
			copy(best, d)
			best_count = count
		}
		if count == 0 {
			break
		}
		for &inside, i in region {
			next[i] = d[i]
			if !inside {
				continue
			}
			inside = false
			mean: [3]f32
			n := 0
			for j in face_neighbors_of(target, i) {
				if target.part[j] == .Skin {
					mean += d[j]
					n += 1
				}
			}
			if n > 0 {
				next[i] = d[i] * 0.5 + mean / f32(n) * 0.5
			}
			// Smoothing alone cannot part triangles pressed flat: ease them.
			if step >= 10 {
				next[i] *= 0.85
			}
		}
		copy(d, next)
	}
	copy(d, best)
	// Still turned: halve those triangles' moves until none is. At no move
	// a triangle is as it was at rest, so this ends.
	for _ in 0 ..< 40 {
		count := 0
		for t in target.triangles {
			if target.part[t[0]] != .Skin || d[t[0]] == {} && d[t[1]] == {} && d[t[2]] == {} || !turned(target, d, t) {
				continue
			}
			count += 1
			for k in 0 ..< 3 {
				region[t[k]] = true
			}
		}
		if count == 0 {
			return
		}
		for &inside, i in region {
			if inside {
				d[i] *= 0.5
				inside = false
			}
		}
	}
}

// Takes a lone skin point that moves away from all its neighbours (what
// face_quality counts as shooting out) back to its neighbours' mean move.
@(private)
despike :: proc(target: ^Face_Head, d: [][3]f32) {
	h := target.height
	for _ in 0 ..< 3 {
		fixed := 0
		for i in 0 ..< len(target.points) {
			if target.part[i] != .Skin || linalg.length(d[i]) < h * 0.01 {
				continue
			}
			neighbors := face_neighbors_of(target, i)
			if len(neighbors) == 0 {
				continue
			}
			mean: [3]f32
			for j in neighbors {
				mean += d[j]
			}
			mean /= f32(len(neighbors))
			deviation := linalg.length(d[i] - mean)
			if deviation > h * 0.0125 && deviation > 0.7 * max(linalg.length(d[i]), linalg.length(mean)) {
				d[i] = mean
				fixed += 1
			}
		}
		if fixed == 0 {
			return
		}
	}
}

// Moves the mouth's skin that a shape pushes into the teeth (as they are
// moved) back out onto them, a little in front. Skin already behind the
// teeth at rest stays where it is.
@(private)
lips_out_of_teeth :: proc(target: ^Face_Head, d: [][3]f32) {
	teeth := make([]bool, len(target.triangles), context.temp_allocator)
	any_teeth := false
	for t, i in target.triangles {
		part := target.part[t[0]]
		teeth[i] = part == .Teeth_Upper || part == .Teeth_Lower
		any_teeth ||= teeth[i]
	}
	if !any_teeth {
		return
	}
	h := target.height
	deformed := make([][3]f32, len(target.points), context.temp_allocator)
	for p, i in target.points {
		deformed[i] = p + d[i]
	}
	rest_tree := face_bvh_make(target.points, target.triangles, teeth, context.temp_allocator)
	moved_tree := face_bvh_make(deformed, target.triangles, teeth, context.temp_allocator)
	reach, margin := h * 0.08, h * 0.002
	for i in 0 ..< len(target.points) {
		if target.part[i] != .Skin || d[i] == {} {
			continue
		}
		t, q, _, found := face_bvh_closest(&moved_tree, deformed[i], reach)
		if !found {
			continue
		}
		tri := target.triangles[t]
		n := linalg.normalize0(linalg.cross(deformed[tri[1]] - deformed[tri[0]], deformed[tri[2]] - deformed[tri[0]]))
		if linalg.dot(deformed[i] - q, n) >= -margin {
			continue
		}
		if rt, rq, _, rfound := face_bvh_closest(&rest_tree, target.points[i], reach); rfound {
			rtri := target.triangles[rt]
			rn := linalg.normalize0(linalg.cross(target.points[rtri[1]] - target.points[rtri[0]], target.points[rtri[2]] - target.points[rtri[0]]))
			if linalg.dot(target.points[i] - rq, rn) < -margin {
				continue
			}
		}
		d[i] = q + n * margin * 2 - target.points[i]
	}
}
