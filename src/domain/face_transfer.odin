// Face shapes: deformation transfer (Sumner and Popović 2004, "Deformation
// Transfer for Triangle Meshes"). The source head is fitted onto the target
// (markers, a thin-plate spline, then non-rigid ICP), which pairs each
// target triangle with the source triangles over it. Each shape's source
// deformation gradients (per triangle, with Sumner's fourth vertex along the
// normal) are then carried to the paired target triangles by one sparse
// least-squares solve: its normal matrix is the same for every shape, so it
// is factored once (Cholesky) and each shape costs a back-substitution.
// Eyes turn rigidly as the source's do, lids turn over the eyeballs (see
// face_lids), the lower teeth and tongue follow the jaw the transferred chin
// describes, and lashes, brows and hair ride the skin under them.
package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"
import "core:time"

// A source shape: per source mesh, a delta per vertex (nil where the mesh
// does not move).
Face_Source_Shape :: struct {
	name:   string,
	deltas: [][][3]f32,
}

Face_Request :: struct {
	source_up, target_up:       Up_Axis,
	source_front, target_front: Face_Front,
	// Markers placed by hand (found and manual set) win over those found.
	source_markers:             Face_Markers,
	target_markers:             Face_Markers,
	source_parts, target_parts: []Face_Part_Override,
	workers:                    int,
}

Face_Shape_Quality :: struct {
	flipped:        int,
	stretched:      int,
	// Of those, the ones out of sight from the front: behind the lips,
	// inside the mouth.
	hidden:         int,
	spikes:         int,
	// Skin points of the mouth inside the teeth, and of the eyelids inside
	// the eyes, that were not at rest.
	lips_in_teeth:  int,
	lids_in_eyes:   int,
}

Face_Target_Shape :: struct {
	name:          string,
	// Per target mesh, in its file's frame and units (nil where nothing moves).
	deltas:        [][][3]f32,
	normal_deltas: [][][3]f32,
	quality:       Face_Shape_Quality,
	// The largest move, in file units.
	largest:       f32,
}

Face_Transfer :: struct {
	source, target:           Face_Head,
	source_markers:           Face_Markers,
	target_markers:           Face_Markers,
	source_notes:             Face_Marker_Notes,
	target_notes:             Face_Marker_Notes,
	// The source's skin points fitted onto the target, in the target's
	// canonical frame and units (one per source point; skin only).
	fitted:                   [][3]f32,
	// Per target triangle: some source triangle lies over it.
	matched:                  []bool,
	// Of the target's face (between brow and chin, ear to ear, facing
	// forward): the fraction with no source triangle over it.
	unmatched:                f32,
	shapes:                   []Face_Target_Shape,
	correspond_seconds:       f64,
	// Of which the non-rigid fit.
	fit_seconds:              f64,
	factor_seconds:           f64,
	solve_seconds:            f64,
	free_points:              int,
	// Target points round the eyes and the mouth held to the source's rims:
	// (target point, source point) pairs.
	rim_pairs:                [][2]i32,
	notes:                    []string,
}

@(private = "file")
Triangle_Pairs :: struct {
	offsets: []i32,
	sources: []i32,
}

// Fits, pairs and transfers every shape onto the target meshes.
face_transfer :: proc(
	source_meshes: []Mesh,
	source_materials: []Material,
	shapes: []Face_Source_Shape,
	target_meshes: []Mesh,
	target_materials: []Material,
	target_skeleton: ^Skeleton,
	request: Face_Request,
	allocator := context.allocator,
) -> (result: Face_Transfer, error: string) {
	context.allocator = allocator
	notes := make([dynamic]string)
	start := time.tick_now()
	workers := max(request.workers, 1)

	// The source's head: the meshes some shape moves, and the meshes inside
	// their bounds that none moves (eyeballs, teeth), for the markers.
	skip := make([]bool, len(source_meshes), context.temp_allocator)
	moved_low, moved_high := [3]f32{math.F32_MAX, math.F32_MAX, math.F32_MAX}, [3]f32{-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
	for mesh, m in source_meshes {
		moved := false
		for s in shapes {
			moved ||= m < len(s.deltas) && s.deltas[m] != nil
		}
		skip[m] = !moved
		if moved {
			for p in mesh.positions {
				moved_low, moved_high = linalg.min(moved_low, p), linalg.max(moved_high, p)
			}
		}
	}
	margin := (moved_high - moved_low) * 0.05
	for mesh, m in source_meshes {
		if !skip[m] || len(mesh.positions) == 0 {
			continue
		}
		inside := true
		for p in mesh.positions {
			if !linalg.all(linalg.greater_than_equal(p, moved_low - margin)) || !linalg.all(linalg.less_than_equal(p, moved_high + margin)) {
				inside = false
				break
			}
		}
		skip[m] = !inside
	}
	result.source, error = face_head_make(source_meshes, source_materials, {up = request.source_up, front = request.source_front, skip = skip, overrides = request.source_parts})
	if error != "" {
		return result, concat_strings("the source: ", error, allocator)
	}
	// Shapes that move only small parts laid over a face that never moves
	// (an anime mouth, eyelines and brows on Unity-chan) carry no skin
	// motion to transfer: the skin found is then far narrower than what the
	// shapes move.
	all_low, all_high := [3]f32{math.F32_MAX, math.F32_MAX, math.F32_MAX}, [3]f32{-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
	for p in result.source.points {
		all_low, all_high = linalg.min(all_low, p), linalg.max(all_high, p)
	}
	if result.source.width < 0.4 * (all_high.x - all_low.x) {
		names := make([dynamic]string, context.temp_allocator)
		for mesh, m in source_meshes {
			if !skip[m] && len(mesh.positions) > 0 {
				append(&names, mesh.name)
			}
		}
		return result, fmt.aprintf("the source's shapes move small parts laid over its face (%s), not the face's own skin; face shapes copy how a face's skin moves, so the source needs shapes on its face mesh (ARKit, VRM, the Citizen)", strings.join(names[:], ", ", context.temp_allocator), allocator = allocator)
	}
	result.target, error = face_head_make(target_meshes, target_materials, {up = request.target_up, front = request.target_front, skeleton = target_skeleton, overrides = request.target_parts})
	if error != "" {
		return result, concat_strings("the target: ", error, allocator)
	}
	source, target := &result.source, &result.target
	result.source_markers, result.source_notes = face_landmarks_detect(source)
	result.target_markers, result.target_notes = face_landmarks_detect(target)
	for l in Face_Landmark {
		if request.source_markers[l].manual {
			result.source_markers[l] = request.source_markers[l]
		}
		if request.target_markers[l].manual {
			result.target_markers[l] = request.target_markers[l]
		}
	}
	if center, width, ok := face_mouth(result.source_markers); ok {
		face_assign_mouth_parts(source, center, width)
	}
	if center, width, ok := face_mouth(result.target_markers); ok {
		face_assign_mouth_parts(target, center, width)
	}

	// Markers both heads have.
	from := make([dynamic][3]f32, context.temp_allocator)
	onto := make([dynamic][3]f32, context.temp_allocator)
	for l in Face_Landmark {
		if result.source_markers[l].found && result.target_markers[l].found {
			append(&from, result.source_markers[l].position)
			append(&onto, result.target_markers[l].position)
		}
	}
	if len(from) < 4 {
		return result, "too few markers on both heads to match them (4 at least): place the eyes' corners, the nose tip and the mouth's corners by hand"
	}
	similarity := face_fit_similarity(from[:], onto[:])
	// Work in the target's frame with its head 1 tall.
	unit := 1 / target.height
	work_from := make([][3]f32, len(from), context.temp_allocator)
	work_onto := make([][3]f32, len(onto), context.temp_allocator)
	for p, i in from {
		work_from[i] = face_similarity_apply(similarity, p) * unit
		work_onto[i] = onto[i] * unit
	}
	spline, spline_ok := face_spline_fit(work_from, work_onto, 1e-4, context.temp_allocator)
	if !spline_ok {
		return result, "the markers do not span the face (they lie on a line or a plane): check their places"
	}

	// The source's skin, warped by the markers.
	source_skin := make([dynamic]i32, context.temp_allocator)
	skin_index := make([]i32, len(source.points), context.temp_allocator)
	slice.fill(skin_index, -1)
	for p, i in source.points {
		_ = p
		if source.part[i] == .Skin {
			skin_index[i] = i32(len(source_skin))
			append(&source_skin, i32(i))
		}
	}
	if len(source_skin) == 0 {
		return result, "the source has no skin with shapes on it"
	}
	warped := make([][3]f32, len(source_skin), context.temp_allocator)
	for p, k in source_skin {
		warped[k] = face_spline_apply(spline, face_similarity_apply(similarity, source.points[p]) * unit)
	}
	skin_triangles := make([dynamic][3]i32, context.temp_allocator)
	skin_triangle_of := make([dynamic]i32, context.temp_allocator)
	for t, i in source.triangles {
		a, b, c := skin_index[t[0]], skin_index[t[1]], skin_index[t[2]]
		if a >= 0 && b >= 0 && c >= 0 {
			append(&skin_triangles, [3]i32{a, b, c})
			append(&skin_triangle_of, i32(i))
		}
	}
	skin_offsets, skin_list := triangle_neighbors(len(source_skin), skin_triangles[:])
	skin_boundary := face_boundary(warped, skin_triangles[:], context.temp_allocator)

	// The target's skin in its head, the surface the source is fitted to.
	target_work := make([][3]f32, len(target.points), context.temp_allocator)
	for p, i in target.points {
		target_work[i] = p * unit
	}
	target_keep := make([]bool, len(target.triangles), context.temp_allocator)
	for t, i in target.triangles {
		target_keep[i] = target.part[t[0]] == .Skin && target.in_head[t[0]] && target.in_head[t[1]] && target.in_head[t[2]]
	}
	target_tree := face_bvh_make(target_work, target.triangles, target_keep, context.temp_allocator)
	marker_points := make([dynamic]i32, context.temp_allocator)
	marker_targets := make([dynamic][3]f32, context.temp_allocator)
	for l in Face_Landmark {
		if !result.source_markers[l].found || !result.target_markers[l].found {
			continue
		}
		at := result.source_markers[l].position
		best, best_d := i32(-1), f32(math.F32_MAX)
		for p, k in source_skin {
			if d := linalg.length2(source.points[p] - at); d < best_d {
				best, best_d = i32(k), d
			}
		}
		if best >= 0 {
			append(&marker_points, best)
			append(&marker_targets, result.target_markers[l].position * unit)
		}
	}
	fit_start := time.tick_now()
	fitted, fit_ok := face_nricp(warped, skin_triangles[:], skin_offsets, skin_list, skin_boundary, &target_tree, target.boundary, marker_points[:], marker_targets[:], face_nricp_default(workers), context.temp_allocator)
	result.fit_seconds = time.duration_seconds(time.tick_since(fit_start))
	if !fit_ok {
		return result, "fitting the source onto the target failed (the solve did not converge): check the markers"
	}
	result.fitted = make([][3]f32, len(fitted))
	for p, i in fitted {
		result.fitted[i] = p / unit
	}

	// Pairs: each target triangle with the fitted source triangle over its
	// centre, and each source triangle with the target triangle under its own.
	fitted_tree := face_bvh_make(fitted, skin_triangles[:], nil, context.temp_allocator)
	pairs := make([dynamic][2]i32, context.temp_allocator)
	reach: f32 = 0.04
	for t, i in target.triangles {
		if !target_keep[i] {
			continue
		}
		a, b, c := target_work[t[0]], target_work[t[1]], target_work[t[2]]
		center := (a + b + c) / 3
		normal := linalg.normalize0(linalg.cross(b - a, c - a))
		k, _, _, found := face_bvh_closest(&fitted_tree, center, reach)
		if !found {
			continue
		}
		st := skin_triangles[k]
		sn := linalg.normalize0(linalg.cross(fitted[st[1]] - fitted[st[0]], fitted[st[2]] - fitted[st[0]]))
		if linalg.dot(sn, normal) > 0.3 {
			append(&pairs, [2]i32{i32(i), skin_triangle_of[k]})
		}
	}
	for st, k in skin_triangles {
		a, b, c := fitted[st[0]], fitted[st[1]], fitted[st[2]]
		center := (a + b + c) / 3
		normal := linalg.normalize0(linalg.cross(b - a, c - a))
		t, _, _, found := face_bvh_closest(&target_tree, center, reach)
		if !found {
			continue
		}
		tt := target.triangles[t]
		tn := linalg.normalize0(linalg.cross(target_work[tt[1]] - target_work[tt[0]], target_work[tt[2]] - target_work[tt[0]]))
		if linalg.dot(tn, normal) > 0.3 {
			append(&pairs, [2]i32{i32(t), skin_triangle_of[k]})
		}
	}
	slice.sort_by(pairs[:], proc(a, b: [2]i32) -> bool {return a[0] < b[0] || a[0] == b[0] && a[1] < b[1]})
	paired := Triangle_Pairs {
		offsets = make([]i32, len(target.triangles) + 1, context.temp_allocator),
		sources = make([]i32, len(pairs), context.temp_allocator),
	}
	for p, i in pairs {
		paired.offsets[p[0] + 1] += 1
		paired.sources[i] = p[1]
	}
	for i in 0 ..< len(target.triangles) {
		paired.offsets[i + 1] += paired.offsets[i]
	}
	result.matched = make([]bool, len(target.triangles))
	for i in 0 ..< len(target.triangles) {
		result.matched[i] = paired.offsets[i + 1] > paired.offsets[i]
	}
	result.unmatched = face_unmatched(target, result.target_markers, result.matched, target_keep)
	result.correspond_seconds = time.duration_seconds(time.tick_since(start))

	// Each shape's deformation gradient per paired source triangle, turned
	// into the target's frame.
	used := make([]bool, len(source.triangles), context.temp_allocator)
	for s in paired.sources {
		used[s] = true
	}
	source_inverse := make([]matrix[3, 3]f64, len(source.triangles), context.temp_allocator)
	for t, i in source.triangles {
		if used[i] {
			source_inverse[i] = linalg.inverse(frame_of(source.points[t[0]], source.points[t[1]], source.points[t[2]]))
		}
	}
	turn := matrix_f64(similarity.rotation)
	point_delta := make([][3]f32, len(source.points), context.temp_allocator)
	gradients := make([][]matrix[3, 3]f64, len(shapes), context.temp_allocator)
	rims := face_rims(&result, skin_index, similarity)
	result.rim_pairs = make([][2]i32, len(rims))
	for r, k in rims {
		result.rim_pairs[k] = {r.point, r.source}
	}
	rim_moves := make([][][3]f32, len(shapes), context.temp_allocator)
	edges := lid_edges(source, result.source_markers)
	closures := make([]Face_Lid_Closure, len(shapes), context.temp_allocator)
	for shape, si in shapes {
		source_point_deltas(source, source_meshes, shape, point_delta)
		g := make([]matrix[3, 3]f64, len(target.triangles), context.temp_allocator)
		for i in 0 ..< len(target.triangles) {
			from, to := paired.offsets[i], paired.offsets[i + 1]
			if from == to {
				g[i] = 1
				continue
			}
			sum: matrix[3, 3]f64
			for k in from ..< to {
				st := paired.sources[k]
				t := source.triangles[st]
				a := source.points[t[0]] + point_delta[t[0]]
				b := source.points[t[1]] + point_delta[t[1]]
				c := source.points[t[2]] + point_delta[t[2]]
				q := frame_of(a, b, c) * source_inverse[st]
				sum += turn * q * linalg.transpose(turn)
			}
			g[i] = (1 / f64(to - from)) * sum
		}
		gradients[si] = g
		closures[si] = lid_closure(edges, point_delta)
		moves := make([][3]f32, len(rims), context.temp_allocator)
		for r, k in rims {
			moves[k] = r.scale * (similarity.scale * (similarity.rotation * point_delta[r.source]))
		}
		rim_moves[si] = moves
	}

	// The points free to move: those of triangles some shape changes, and
	// two rings around them on the skin. The rest hold still.
	moving := make([]bool, len(target.triangles), context.temp_allocator)
	for i in 0 ..< len(target.triangles) {
		if target.part[target.triangles[i][0]] != .Skin {
			continue
		}
		for g in gradients {
			d := g[i] - IDENTITY3
			if frobenius2(d) > 1e-8 {
				moving[i] = true
				break
			}
		}
	}
	free := make([]bool, len(target.points), context.temp_allocator)
	for t, i in target.triangles {
		if moving[i] {
			free[t[0]], free[t[1]], free[t[2]] = true, true, true
		}
	}
	for _ in 0 ..< 2 {
		grown := slice.clone(free, context.temp_allocator)
		for t in target.triangles {
			if target.part[t[0]] == .Skin && (free[t[0]] || free[t[1]] || free[t[2]]) {
				grown[t[0]], grown[t[1]], grown[t[2]] = true, true, true
			}
		}
		free = grown
	}
	// Skin with no source over it (under a chin the source does not reach,
	// down the neck) keeps its shape but is free to follow further out, so
	// a jaw that opens stretches the skin below it instead of being held
	// at the chin.
	for _ in 0 ..< 8 {
		grown := slice.clone(free, context.temp_allocator)
		for t, i in target.triangles {
			if target.part[t[0]] == .Skin && paired.offsets[i] == paired.offsets[i + 1] && (free[t[0]] || free[t[1]] || free[t[2]]) {
				grown[t[0]], grown[t[1]], grown[t[2]] = true, true, true
			}
		}
		free = grown
	}
	// The rims are free whatever moves them.
	for r in rims {
		free[r.point] = true
	}

	displacement := make([][][3]f32, len(shapes), context.temp_allocator)
	for &d in displacement {
		d = make([][3]f32, len(target.points), context.temp_allocator)
	}
	factor_start := time.tick_now()
	system, system_ok := build_system(target, free, rims, workers)
	result.free_points = system.points
	result.factor_seconds = time.duration_seconds(time.tick_since(factor_start))
	if !system_ok {
		return result, "the transfer's system could not be factored"
	}
	solve_start := time.tick_now()
	solve_shapes(&system, target, gradients, rims, rim_moves, displacement)
	destroy_system(&system)
	result.solve_seconds = time.duration_seconds(time.tick_since(solve_start))
	// Where the source stays still under a target point, so does the
	// target: the solve fixes only shapes' gradients, and a shape that
	// moves the mouth would otherwise nudge the whole face a little.
	{
		match := make([]i32, len(target.points), context.temp_allocator)
		slice.fill(match, -1)
		for p, i in target.points {
			if target.part[i] != .Skin {
				continue
			}
			if k, _, bary, found := face_bvh_closest(&fitted_tree, p * unit, 0.03); found {
				st := skin_triangles[k]
				corner := bary[0] >= bary[1] && bary[0] >= bary[2] ? 0 : bary[1] >= bary[2] ? 1 : 2
				match[i] = source_skin[st[corner]]
			}
		}
		still := source.height * 0.001
		for shape, si in shapes {
			source_point_deltas(source, source_meshes, shape, point_delta)
			d := displacement[si]
			for m, i in match {
				if m < 0 || d[i] == {} {
					continue
				}
				moved := linalg.length(point_delta[m])
				d[i] *= clamp((moved - still) / (still * 3), 0, 1)
			}
		}
	}
	// The lids turn over the eyes; then the parts that are not skin, the
	// parts on the lids riding the lid points under them, and every lid
	// point kept clear of its eyeball.
	openings := lid_openings(target)
	lids_normalize(closures)
	for si in 0 ..< len(shapes) {
		despike(target, displacement[si])
		lids_close(target, &openings, closures[si], displacement[si])
		untangle(target, displacement[si])
	}
	carry_parts(&result, source_meshes, shapes, similarity, displacement)
	for si in 0 ..< len(shapes) {
		lips_out_of_teeth(target, displacement[si])
	}
	for si in 0 ..< len(shapes) {
		lids_carry(target, &openings, displacement[si])
		lids_squash(target, closures[si], displacement[si])
		lids_clear(target, displacement[si])
	}

	// Back to each mesh's vertices, in the file's frame.
	result.shapes = make([]Face_Target_Shape, len(shapes))
	back := linalg.transpose(target.rotation)
	rest_normals := target.normals
	for shape, si in shapes {
		out := &result.shapes[si]
		out.name = shape.name
		out.deltas = make([][][3]f32, len(target_meshes))
		out.normal_deltas = make([][][3]f32, len(target_meshes))
		d := displacement[si]
		deformed := make([][3]f32, len(target.points), context.temp_allocator)
		for p, i in target.points {
			deformed[i] = p + d[i]
		}
		normals := face_normals(deformed, target.triangles, context.temp_allocator)
		for m, mi in target_meshes {
			points := target.point_of[mi]
			any := false
			for p in points {
				if p >= 0 && linalg.length2(d[p]) > 1e-14 {
					any = true
					break
				}
			}
			if !any {
				continue
			}
			deltas := make([][3]f32, len(points))
			turns := make([][3]f32, len(points))
			for p, v in points {
				if p < 0 {
					continue
				}
				deltas[v] = back * d[p]
				out.largest = max(out.largest, linalg.length(d[p]))
				if v < len(m.normals) && linalg.length2(normals[p] - rest_normals[p]) > 1e-10 {
					// The vertex's own normal turned as the smooth one turns.
					q := rotation_between(rest_normals[p], normals[p])
					own := target.rotation * m.normals[v]
					turns[v] = back * (q * own - own)
				}
			}
			out.deltas[mi] = deltas
			out.normal_deltas[mi] = turns
		}
		out.quality = face_quality(target, deformed, d, normals)
	}
	result.notes = notes[:]
	return result, ""
}

// The triangle's edges and Sumner's fourth vertex (along the normal, by the
// square root of the cross product's length) as the columns of a frame.
@(private = "file")
frame_of :: proc(a, b, c: [3]f32) -> matrix[3, 3]f64 {
	e1 := linalg.to_f64(b - a)
	e2 := linalg.to_f64(c - a)
	n := linalg.cross(e1, e2)
	l := linalg.length(n)
	e3 := l > 0 ? n / math.sqrt(l) : [3]f64{}
	return {
		e1.x, e2.x, e3.x,
		e1.y, e2.y, e3.y,
		e1.z, e2.z, e3.z,
	}
}

@(private = "file")
frobenius2 :: proc(m: matrix[3, 3]f64) -> f64 {
	s: f64 = 0
	for r in 0 ..< 3 {
		for c in 0 ..< 3 {
			s += m[r, c] * m[r, c]
		}
	}
	return s
}

@(private = "file")
matrix_f64 :: proc(m: matrix[3, 3]f32) -> (out: matrix[3, 3]f64) {
	for r in 0 ..< 3 {
		for c in 0 ..< 3 {
			out[r, c] = f64(m[r, c])
		}
	}
	return
}

// The rotation turning unit a onto unit b.
@(private = "file")
rotation_between :: proc(a, b: [3]f32) -> matrix[3, 3]f32 {
	v := linalg.cross(a, b)
	c := linalg.dot(a, b)
	if c < -0.9999 {
		return 1
	}
	k := 1 / (1 + c)
	return {
		v.x * v.x * k + c, v.x * v.y * k - v.z, v.x * v.z * k + v.y,
		v.y * v.x * k + v.z, v.y * v.y * k + c, v.y * v.z * k - v.x,
		v.z * v.x * k - v.y, v.z * v.y * k + v.x, v.z * v.z * k + c,
	}
}

// A shape's delta per welded source point, in the canonical frame.
@(private = "file")
source_point_deltas :: proc(head: ^Face_Head, meshes: []Mesh, shape: Face_Source_Shape, out: [][3]f32) {
	slice.zero(out)
	for m in 0 ..< len(meshes) {
		if m >= len(shape.deltas) || shape.deltas[m] == nil {
			continue
		}
		for d, v in shape.deltas[m] {
			if p := head.point_of[m][v]; p >= 0 && d != {} {
				out[p] = head.rotation * d
			}
		}
	}
}

@(private = "file")
triangle_neighbors :: proc(n: int, triangles: [][3]i32) -> (offsets, list: []i32) {
	Edge :: [2]i32
	edges := make([dynamic]Edge, 0, len(triangles) * 3, context.temp_allocator)
	for t in triangles {
		for k in 0 ..< 3 {
			a, b := t[k], t[(k + 1) % 3]
			append(&edges, Edge{min(a, b), max(a, b)})
		}
	}
	slice.sort_by(edges[:], proc(a, b: Edge) -> bool {return a[0] < b[0] || a[0] == b[0] && a[1] < b[1]})
	counts := make([]i32, n + 1, context.temp_allocator)
	unique := make([dynamic]Edge, 0, len(edges), context.temp_allocator)
	for e, i in edges {
		if i == 0 || e != edges[i - 1] {
			append(&unique, e)
			counts[e[0]] += 1
			counts[e[1]] += 1
		}
	}
	offsets = make([]i32, n + 1, context.temp_allocator)
	for i in 0 ..< n {
		offsets[i + 1] = offsets[i] + counts[i]
	}
	list = make([]i32, offsets[n], context.temp_allocator)
	fill := make([]i32, n, context.temp_allocator)
	for e in unique {
		list[offsets[e[0]] + fill[e[0]]] = e[1]
		fill[e[0]] += 1
		list[offsets[e[1]] + fill[e[1]]] = e[0]
		fill[e[1]] += 1
	}
	return
}

// The target's face: triangles between the brows and the chin, ear to ear,
// facing forward; the share of them no source triangle covers.
@(private = "file")
face_unmatched :: proc(target: ^Face_Head, markers: Face_Markers, matched, keep: []bool) -> f32 {
	if !markers[.Chin].found || !markers[.Nose_Tip].found {
		return 0
	}
	top := markers[.Brow_Mid].found ? markers[.Brow_Mid].position.y : markers[.Nose_Tip].position.y + (markers[.Nose_Tip].position.y - markers[.Chin].position.y) * 0.6
	bottom := markers[.Chin].position.y
	half := target.width * 0.35
	if markers[.Eye_Outer_Left].found && markers[.Eye_Outer_Right].found {
		half = (markers[.Eye_Outer_Left].position.x - markers[.Eye_Outer_Right].position.x) * 0.6
	}
	x0 := markers[.Nose_Tip].position.x
	total, missing := 0, 0
	for t, i in target.triangles {
		if !keep[i] {
			continue
		}
		a, b, c := target.points[t[0]], target.points[t[1]], target.points[t[2]]
		center := (a + b + c) / 3
		normal := linalg.cross(b - a, c - a)
		if center.y < bottom || center.y > top || abs(center.x - x0) > half || normal.z <= 0 {
			continue
		}
		total += 1
		if !matched[i] {
			missing += 1
		}
	}
	return total > 0 ? f32(missing) / f32(total) : 0
}

// A target point on the rim of an eye or the mouth (an open edge of its
// skin), the fitted source rim point over it, and how much the source's
// move is stretched per axis to the target's opening.
@(private = "file")
Rim :: struct {
	point:  i32,
	source: i32,
	scale:  [3]f32,
}

// Rims: the target's open edges round each eye and the mouth, paired with
// the nearest open edge of the fitted source's same opening. A blink moves
// the source's lid edge across its eye; the target's lid edge has to cross
// the target's eye, whatever the lids' shapes, so it follows the source's
// edge scaled by the openings' widths and heights. Openings only one head
// has (a mouth closed by a mouth bag) have no rims.
@(private = "file")
face_rims :: proc(result: ^Face_Transfer, skin_index: []i32, similarity: Face_Similarity) -> []Rim {
	Opening :: struct {
		plus, minus, top, bottom: Face_Landmark,
	}
	openings := [3]Opening {
		{.Eye_Outer_Left, .Eye_Inner_Left, .Lid_Upper_Left, .Lid_Lower_Left},
		{.Eye_Inner_Right, .Eye_Outer_Right, .Lid_Upper_Right, .Lid_Lower_Right},
		{.Mouth_Left, .Mouth_Right, .Lip_Upper, .Lip_Lower},
	}
	source, target := &result.source, &result.target
	sm, tm := result.source_markers, result.target_markers
	rims := make([dynamic]Rim, context.temp_allocator)
	for o in openings {
		if !(sm[o.plus].found && sm[o.minus].found && sm[o.top].found && sm[o.bottom].found && tm[o.plus].found && tm[o.minus].found && tm[o.top].found && tm[o.bottom].found) {
			continue
		}
		source_width := abs(sm[o.plus].position.x - sm[o.minus].position.x) * similarity.scale
		source_height := abs(sm[o.top].position.y - sm[o.bottom].position.y) * similarity.scale
		width := abs(tm[o.plus].position.x - tm[o.minus].position.x)
		height := abs(tm[o.top].position.y - tm[o.bottom].position.y)
		if source_width <= 0 || source_height <= 0 || width <= 0 || height <= 0 {
			continue
		}
		scale := [3]f32{clamp(width / source_width, 0.25, 4), clamp(height / source_height, 0.25, 4), 1}
		// Near the opening's outline: an ellipse through its corners and the
		// middle of its lids (a lid's far edge, such as a lash shelf's, is
		// not its rim).
		center := [3]f32{(tm[o.plus].position.x + tm[o.minus].position.x) * 0.5, (tm[o.top].position.y + tm[o.bottom].position.y) * 0.5, (tm[o.plus].position.z + tm[o.minus].position.z + tm[o.top].position.z + tm[o.bottom].position.z) * 0.25}
		half := [2]f32{width * 0.5, height * 0.5}
		inside :: proc(p, center: [3]f32, half: [2]f32) -> bool {
			e := (p.xy - center.xy) / half
			r := linalg.length(e)
			return r > 0.6 && r < 1.35 && p.z > center.z - half.x * 1.4
		}
		// The fitted source's rim points of this opening.
		near := make([dynamic]i32, context.temp_allocator)
		for p, i in source.points {
			_ = p
			if k := skin_index[i]; k >= 0 && source.boundary[i] && inside(result.fitted[k], center, half) {
				append(&near, i32(i))
			}
		}
		if len(near) == 0 {
			continue
		}
		// Each target rim point, with the nearest fitted source rim point;
		// an opening counts only when both its lids (or lips) have rims, so
		// a lid's far edge alone (a lash shelf over an eye in a closed
		// socket) does not drag the face.
		reach := width * 0.25
		found := make([dynamic]Rim, context.temp_allocator)
		above, below := 0, 0
		for p, i in target.points {
			if !target.boundary[i] || target.part[i] != .Skin || !target.in_head[i] || !inside(p, center, half) {
				continue
			}
			best, best_d := i32(-1), reach * reach
			for s in near {
				if d := linalg.length2(result.fitted[skin_index[s]] - p); d < best_d {
					best, best_d = s, d
				}
			}
			if best >= 0 {
				append(&found, Rim{point = i32(i), source = best, scale = scale})
				if p.y > center.y + half.y * 0.4 {
					above += 1
				} else if p.y < center.y - half.y * 0.4 {
					below += 1
				}
			}
		}
		if above >= 3 && below >= 3 {
			append(&rims, ..found[:])
		}
	}
	return rims[:]
}

// The transfer's normal matrix: Sumner's A^T A over the free points and a
// fourth vertex per triangle that touches one, plus the rims' holds,
// factored.
@(private = "file")
Transfer_System :: struct {
	// Node of each target point (-1: held still), and of each triangle's
	// fourth vertex (-1: the triangle is left out).
	node_of_point:    []i32,
	node_of_triangle: []i32,
	points:           int,
	nodes:            int,
	// Per triangle in the system: its weight and its coefficients, per
	// column of the gradient, on its four nodes.
	weight:           []f64,
	coefficients:     [][3][4]f64,
	// How hard each rim point is held to its move.
	rim_weight:       f64,
	factor:           Rig_Cholesky,
	position:         []i32,
}

@(private = "file")
build_system :: proc(target: ^Face_Head, free: []bool, rims: []Rim, workers: int) -> (s: Transfer_System, ok: bool) {
	s.node_of_point = make([]i32, len(target.points), context.temp_allocator)
	slice.fill(s.node_of_point, -1)
	positions := make([dynamic][3]f32, context.temp_allocator)
	for p, i in target.points {
		if free[i] && target.part[i] == .Skin {
			s.node_of_point[i] = i32(len(positions))
			append(&positions, p)
		}
	}
	s.points = len(positions)
	s.node_of_triangle = make([]i32, len(target.triangles), context.temp_allocator)
	slice.fill(s.node_of_triangle, -1)
	s.weight = make([]f64, len(target.triangles), context.temp_allocator)
	s.coefficients = make([][3][4]f64, len(target.triangles), context.temp_allocator)
	mean_area: f64 = 0
	count := 0
	for t, i in target.triangles {
		if s.node_of_point[t[0]] < 0 && s.node_of_point[t[1]] < 0 && s.node_of_point[t[2]] < 0 {
			continue
		}
		if target.part[t[0]] != .Skin {
			continue
		}
		a, b, c := target.points[t[0]], target.points[t[1]], target.points[t[2]]
		area := f64(linalg.length(linalg.cross(b - a, c - a))) * 0.5
		if area <= 1e-14 {
			continue
		}
		s.node_of_triangle[i] = i32(len(positions))
		append(&positions, (a + b + c) / 3)
		s.weight[i] = area
		mean_area += area
		count += 1
		inverse := linalg.inverse(frame_of(a, b, c))
		for col in 0 ..< 3 {
			s.coefficients[i][col] = {-(inverse[0, col] + inverse[1, col] + inverse[2, col]), inverse[0, col], inverse[1, col], inverse[2, col]}
		}
	}
	if count == 0 {
		return s, true
	}
	mean_area /= f64(count)
	for &w in s.weight {
		w /= mean_area
	}
	s.nodes = len(positions)
	// A^T A by node pairs.
	Key :: u64
	entries := make(map[Key]f64, count * 10, context.temp_allocator)
	diagonal := make([]f64, s.nodes, context.temp_allocator)
	for t, i in target.triangles {
		four := s.node_of_triangle[i]
		if four < 0 {
			continue
		}
		nodes := [4]i32{s.node_of_point[t[0]], s.node_of_point[t[1]], s.node_of_point[t[2]], four}
		for col in 0 ..< 3 {
			k := s.coefficients[i][col]
			for a in 0 ..< 4 {
				if nodes[a] < 0 {
					continue
				}
				for b in 0 ..< 4 {
					if nodes[b] < 0 {
						continue
					}
					v := s.weight[i] * k[a] * k[b]
					if nodes[a] == nodes[b] {
						diagonal[nodes[a]] += v
					} else if nodes[a] < nodes[b] {
						entries[Key(nodes[a]) << 32 | Key(nodes[b])] += v
					}
				}
			}
		}
	}
	// A whisper of each node's own diagonal keeps parts with no still point
	// solvable without moving the rest.
	for &d in diagonal {
		d += 1e-9 * d + 1e-12
	}
	// The rims are held to their moves several times as hard as a point's
	// triangles hold it on average.
	if len(rims) > 0 && s.points > 0 {
		mean: f64 = 0
		for d in diagonal[:s.points] {
			mean += d
		}
		s.rim_weight = 4 * mean / f64(s.points)
		for r in rims {
			if node := s.node_of_point[r.point]; node >= 0 {
				diagonal[node] += s.rim_weight
			}
		}
	}
	counts := make([]i32, s.nodes + 1, context.temp_allocator)
	for key in entries {
		a, b := i32(key >> 32), i32(key & 0xffffffff)
		counts[a + 1] += 1
		counts[b + 1] += 1
	}
	for i in 0 ..< s.nodes {
		counts[i + 1] += counts[i]
	}
	list := make([]i32, counts[s.nodes], context.temp_allocator)
	weights := make([]f64, counts[s.nodes], context.temp_allocator)
	fill := make([]i32, s.nodes, context.temp_allocator)
	for key, v in entries {
		a, b := i32(key >> 32), i32(key & 0xffffffff)
		list[counts[a] + fill[a]] = b
		weights[counts[a] + fill[a]] = -v
		fill[a] += 1
		list[counts[b] + fill[b]] = a
		weights[counts[b] + fill[b]] = -v
		fill[b] += 1
	}
	s.factor, ok = rig_cholesky_make(positions[:], counts, list, weights, diagonal, workers)
	if !ok {
		return
	}
	s.position = make([]i32, s.nodes, context.temp_allocator)
	for node, k in s.factor.order {
		s.position[node] = i32(k)
	}
	return s, true
}

@(private = "file")
destroy_system :: proc(s: ^Transfer_System) {
	rig_cholesky_destroy(&s.factor)
}

// Each shape's displacements of the free points: A^T (Q - I) per shape and
// axis, plus the rims' held moves, back-substituted RIG_CHOLESKY_LANES
// columns at a time.
@(private = "file")
solve_shapes :: proc(s: ^Transfer_System, target: ^Face_Head, gradients: [][]matrix[3, 3]f64, rims: []Rim, rim_moves: [][][3]f32, out: [][][3]f32) {
	if s.nodes == 0 {
		return
	}
	columns := len(gradients) * 3
	lanes := make([]Rig_Cholesky_Lanes, s.nodes, context.temp_allocator)
	for first := 0; first < columns; first += RIG_CHOLESKY_LANES {
		slice.zero(lanes)
		last := min(first + RIG_CHOLESKY_LANES, columns)
		for t, i in target.triangles {
			four := s.node_of_triangle[i]
			if four < 0 {
				continue
			}
			nodes := [4]i32{s.node_of_point[t[0]], s.node_of_point[t[1]], s.node_of_point[t[2]], four}
			for column in first ..< last {
				shape, axis := column / 3, column % 3
				q := gradients[shape][i]
				for col in 0 ..< 3 {
					value := q[axis, col] - (axis == col ? 1 : 0)
					if value == 0 {
						continue
					}
					k := s.coefficients[i][col]
					for a in 0 ..< 4 {
						if nodes[a] >= 0 {
							lanes[s.position[nodes[a]]][column - first] += s.weight[i] * k[a] * value
						}
					}
				}
			}
		}
		for r, k in rims {
			node := s.node_of_point[r.point]
			if node < 0 {
				continue
			}
			for column in first ..< last {
				lanes[s.position[node]][column - first] += s.rim_weight * f64(rim_moves[column / 3][k][column % 3])
			}
		}
		rig_cholesky_solve(&s.factor, lanes)
		for p, i in s.node_of_point {
			if p < 0 {
				continue
			}
			lane := lanes[s.position[p]]
			for column in first ..< last {
				out[column / 3][i][column % 3] = f32(lane[column - first])
			}
		}
	}
}
