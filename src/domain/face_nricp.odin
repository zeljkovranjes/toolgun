// Face shapes: non-rigid ICP (Amberg, Romdhani and Vetter 2007, "Optimal Step
// Nonrigid ICP Algorithms for Surface Registration"), as charlienash/nricp
// ports it: an affine transform per source point, kept alike along edges by
// a stiffness that steps down, pulled onto the closest target points and the
// markers. Each step solves the normal equations of
//   [alpha (M ⊗ G); W D; beta D_L] X = [0; W U; beta L]
// with the sparse Cholesky factorization.
package domain

import "core:math"
import "core:math/linalg"

Face_Nricp_Options :: struct {
	stiffness:  []f32,
	// Marker weight per stiffness step (0 past its end).
	markers:    []f32,
	// Iterations per step at most; a step ends sooner when points move
	// less than settle.
	iterations: int,
	settle:     f32,
	// Closest points farther than reach, or whose normals differ by more
	// than 60 degrees, do not pull.
	reach:      f32,
	workers:    int,
}

// Six stiffness steps of two iterations: each costs a numeric
// factorization (the ordering is found once). Against eight steps of three
// on the test pairs, the fit takes half the time or less and its points
// land within 1.5% of the head of where they did on average.
FACE_NRICP_STIFFNESS := [6]f32{50, 15, 5, 2, 0.8, 0.35}
FACE_NRICP_MARKERS := [5]f32{10, 4, 1.5, 0.6, 0.2}

face_nricp_default :: proc(workers: int) -> Face_Nricp_Options {
	return {stiffness = FACE_NRICP_STIFFNESS[:], markers = FACE_NRICP_MARKERS[:], iterations = 2, settle = 1e-3, reach = 0.12, workers = workers}
}

// Deforms source onto the target surface (a tree over its triangles, and
// which of its points are on open edges). marker_points are source point
// indices pulled to marker_targets. Points are in the same frame, the head
// about 1 tall. Returns the source's deformed points.
face_nricp :: proc(
	source: [][3]f32,
	source_triangles: [][3]i32,
	neighbor_offsets, neighbor_list: []i32,
	source_boundary: []bool,
	target: ^Face_Bvh,
	target_boundary: []bool,
	marker_points: []i32,
	marker_targets: [][3]f32,
	options: Face_Nricp_Options,
	allocator := context.allocator,
) -> (deformed: [][3]f32, ok: bool) {
	n := len(source)
	deformed = make([][3]f32, n, allocator)
	copy(deformed, source)
	if n == 0 {
		return deformed, true
	}
	nodes := 4 * n
	// The pattern: within a point's block, and the same row of a neighbour's.
	offsets := make([]i32, nodes + 1, context.temp_allocator)
	for i in 0 ..< n {
		degree := neighbor_offsets[i + 1] - neighbor_offsets[i]
		for a in 0 ..< 4 {
			offsets[4 * i + a + 1] = 3 + degree
		}
	}
	for k in 0 ..< nodes {
		offsets[k + 1] += offsets[k]
	}
	list := make([]i32, offsets[nodes], context.temp_allocator)
	weights := make([]f64, offsets[nodes], context.temp_allocator)
	diagonal := make([]f64, nodes, context.temp_allocator)
	points := make([][3]f32, nodes, context.temp_allocator)
	for i in 0 ..< n {
		for a in 0 ..< 4 {
			node := 4 * i + a
			points[node] = source[i]
			at := offsets[node]
			for b in 0 ..< 4 {
				if b != a {
					list[at] = i32(4 * i + b)
					at += 1
				}
			}
			for j in neighbor_list[neighbor_offsets[i]:neighbor_offsets[i + 1]] {
				list[at] = 4 * j + i32(a)
				at += 1
			}
		}
	}
	marker_of := make([]i32, n, context.temp_allocator)
	for &m in marker_of {
		m = -1
	}
	for p, k in marker_points {
		if p >= 0 && int(p) < n {
			marker_of[p] = i32(k)
		}
	}
	data_weight := make([]f64, n, context.temp_allocator)
	closest := make([][3]f32, n, context.temp_allocator)
	rhs := make([]Rig_Cholesky_Lanes, nodes, context.temp_allocator)
	position := make([]i32, nodes, context.temp_allocator)
	gamma: f64 = 1
	// A little pull towards where each point is keeps parts the target
	// does not reach solvable.
	hold: f64 = 1e-6
	// The pattern never changes: the ordering and the factor's structure
	// are found once and only the numbers are factored again.
	factor: Rig_Cholesky
	planned := false
	defer if planned {
		rig_cholesky_destroy(&factor)
	}
	for alpha_f, step in options.stiffness {
		alpha := f64(alpha_f)
		beta := step < len(options.markers) ? f64(options.markers[step]) : 0
		for _ in 0 ..< options.iterations {
			// Closest compatible target points.
			normals := face_normals(deformed, source_triangles)
			for i in 0 ..< n {
				data_weight[i] = 0
				t, q, bary, found := face_bvh_closest(target, deformed[i], options.reach)
				if !found {
					continue
				}
				tri := target.triangles[t]
				a, b, c := target.points[tri[0]], target.points[tri[1]], target.points[tri[2]]
				tn := linalg.normalize0(linalg.cross(b - a, c - a))
				if linalg.dot(tn, normals[i]) < 0.5 {
					continue
				}
				on_edge := min(bary[0], bary[1], bary[2]) < 1e-4
				if on_edge && (target_boundary[tri[0]] || target_boundary[tri[1]] || target_boundary[tri[2]]) {
					continue
				}
				data_weight[i] = source_boundary[i] ? 0.5 : 1
				closest[i] = q
			}
			delete(normals)
			// The normal equations' values.
			for i in 0 ..< n {
				v := [4]f64{f64(source[i].x), f64(source[i].y), f64(source[i].z), 1}
				degree := f64(neighbor_offsets[i + 1] - neighbor_offsets[i])
				block := data_weight[i] * data_weight[i] + hold
				if marker_of[i] >= 0 {
					block += beta * beta
				}
				for a in 0 ..< 4 {
					node := 4 * i + a
					g := a == 3 ? gamma : 1
					diagonal[node] = alpha * alpha * degree * g * g + block * v[a] * v[a]
					at := offsets[node]
					for b in 0 ..< 4 {
						if b != a {
							weights[at] = -block * v[a] * v[b]
							at += 1
						}
					}
					for _ in neighbor_list[neighbor_offsets[i]:neighbor_offsets[i + 1]] {
						weights[at] = alpha * alpha * g * g
						at += 1
					}
				}
			}
			factored: bool
			if !planned {
				factor, factored = rig_cholesky_make(points, offsets, list, weights, diagonal, options.workers, keep_plan = true)
				planned = factored
				if factored {
					for node, k in factor.order {
						position[node] = i32(k)
					}
				}
			} else {
				factored = rig_cholesky_refactor(&factor, offsets, list, weights, diagonal, options.workers)
			}
			if !factored {
				return deformed, false
			}
			// Right-hand sides, in factor order.
			for i in 0 ..< n {
				v := [4]f64{f64(source[i].x), f64(source[i].y), f64(source[i].z), 1}
				pull := data_weight[i] * data_weight[i] * linalg.to_f64(closest[i]) + hold * linalg.to_f64(deformed[i])
				if marker_of[i] >= 0 {
					pull += beta * beta * linalg.to_f64(marker_targets[marker_of[i]])
				}
				for a in 0 ..< 4 {
					lane: Rig_Cholesky_Lanes
					lane[0], lane[1], lane[2] = v[a] * pull.x, v[a] * pull.y, v[a] * pull.z
					rhs[position[4 * i + a]] = lane
				}
			}
			rig_cholesky_solve(&factor, rhs)
			moved: f32 = 0
			for i in 0 ..< n {
				p: [3]f64
				v := [4]f64{f64(source[i].x), f64(source[i].y), f64(source[i].z), 1}
				for a in 0 ..< 4 {
					lane := rhs[position[4 * i + a]]
					p += v[a] * [3]f64{lane[0], lane[1], lane[2]}
				}
				next := linalg.to_f32(p)
				if math.is_nan(next.x) || math.is_nan(next.y) || math.is_nan(next.z) {
					return deformed, false
				}
				moved = max(moved, linalg.length(next - deformed[i]))
				deformed[i] = next
			}
			if moved < options.settle {
				break
			}
		}
	}
	return deformed, true
}
