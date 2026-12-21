// Face shapes: aligning one head onto another from matching markers: a
// similarity (rotation, uniform scale, offset; Horn's quaternion method,
// Umeyama's scale), then a thin-plate spline through the markers.
package domain

import "core:math"
import "core:math/linalg"

IDENTITY3 :: matrix[3, 3]f64{1, 0, 0, 0, 1, 0, 0, 0, 1}

// p' = scale * rotation * p + offset.
Face_Similarity :: struct {
	rotation: matrix[3, 3]f32,
	scale:    f32,
	offset:   [3]f32,
}

face_similarity_apply :: proc(s: Face_Similarity, p: [3]f32) -> [3]f32 {
	return s.scale * (s.rotation * p) + s.offset
}

// The rotation best turning the centred xs onto the centred ys, by weight
// (Horn 1987: the largest eigenvector of the 4x4 matrix of their
// cross-covariance), and the scale that then fits.
face_fit_rotation :: proc(xs, ys: [][3]f32, weights: []f32 = nil) -> (rotation: matrix[3, 3]f32, scale: f32, cx, cy: [3]f32) {
	total: f64 = 0
	sx, sy: [3]f64
	for x, i in xs {
		w := weights == nil ? 1 : f64(weights[i])
		sx += w * linalg.to_f64(x)
		sy += w * linalg.to_f64(ys[i])
		total += w
	}
	if total <= 0 {
		return 1, 1, {}, {}
	}
	mx, my := sx / total, sy / total
	m: matrix[3, 3]f64
	spread: f64 = 0
	for x, i in xs {
		w := weights == nil ? 1 : f64(weights[i])
		a := linalg.to_f64(x) - mx
		b := linalg.to_f64(ys[i]) - my
		for r in 0 ..< 3 {
			for c in 0 ..< 3 {
				m[r, c] += w * a[r] * b[c]
			}
		}
		spread += w * linalg.dot(a, a)
	}
	r := rotation_from_covariance(m)
	// The scale that best fits once turned.
	fit: f64 = 0
	for xp, i in xs {
		wt := weights == nil ? 1 : f64(weights[i])
		a := r * (linalg.to_f64(xp) - mx)
		b := linalg.to_f64(ys[i]) - my
		fit += wt * linalg.dot(a, b)
	}
	scale = spread > 0 ? f32(fit / spread) : 1
	for rr in 0 ..< 3 {
		for c in 0 ..< 3 {
			rotation[rr, c] = f32(r[rr, c])
		}
	}
	return rotation, scale, linalg.to_f32(mx), linalg.to_f32(my)
}

// Horn's proper rotation for sum(weight * source * transpose(target)).
@(private)
rotation_from_covariance :: proc(m: matrix[3, 3]f64) -> matrix[3, 3]f64 {
	n := matrix[4, 4]f64{
		m[0, 0] + m[1, 1] + m[2, 2], m[1, 2] - m[2, 1], m[2, 0] - m[0, 2], m[0, 1] - m[1, 0],
		m[1, 2] - m[2, 1], m[0, 0] - m[1, 1] - m[2, 2], m[0, 1] + m[1, 0], m[2, 0] + m[0, 2],
		m[2, 0] - m[0, 2], m[0, 1] + m[1, 0], -m[0, 0] + m[1, 1] - m[2, 2], m[1, 2] + m[2, 1],
		m[0, 1] - m[1, 0], m[2, 0] + m[0, 2], m[1, 2] + m[2, 1], -m[0, 0] - m[1, 1] + m[2, 2],
	}
	values, vectors := symmetric_eigen4(n)
	best := 0
	for k in 1 ..< 4 {
		if values[k] > values[best] {
			best = k
		}
	}
	q := [4]f64{vectors[0, best], vectors[1, best], vectors[2, best], vectors[3, best]}
	q = linalg.normalize0(q)
	w, x, y, z := q[0], q[1], q[2], q[3]
	return matrix[3, 3]f64{
		w * w + x * x - y * y - z * z, 2 * (x * y - w * z), 2 * (x * z + w * y),
		2 * (x * y + w * z), w * w - x * x + y * y - z * z, 2 * (y * z - w * x),
		2 * (x * z - w * y), 2 * (y * z + w * x), w * w - x * x - y * y + z * z,
	}
}

// The similarity carrying xs onto ys.
face_fit_similarity :: proc(xs, ys: [][3]f32) -> Face_Similarity {
	rotation, scale, cx, cy := face_fit_rotation(xs, ys)
	return {rotation = rotation, scale = scale, offset = cy - scale * (rotation * cx)}
}

// Eigenvalues and eigenvectors (columns) of a symmetric 4x4 matrix, by
// cyclic Jacobi rotations.
@(private = "file")
symmetric_eigen4 :: proc(m: matrix[4, 4]f64) -> (values: [4]f64, vectors: matrix[4, 4]f64) {
	a := m
	v := matrix[4, 4]f64{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1}
	for _ in 0 ..< 64 {
		off: f64 = 0
		for p in 0 ..< 4 {
			for q in p + 1 ..< 4 {
				off += a[p, q] * a[p, q]
			}
		}
		if off < 1e-24 {
			break
		}
		for p in 0 ..< 4 {
			for q in p + 1 ..< 4 {
				if abs(a[p, q]) < 1e-300 {
					continue
				}
				theta := (a[q, q] - a[p, p]) / (2 * a[p, q])
				t := (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + math.sqrt(theta * theta + 1))
				c := 1 / math.sqrt(t * t + 1)
				s := t * c
				for k in 0 ..< 4 {
					akp, akq := a[k, p], a[k, q]
					a[k, p] = c * akp - s * akq
					a[k, q] = s * akp + c * akq
				}
				for k in 0 ..< 4 {
					apk, aqk := a[p, k], a[q, k]
					a[p, k] = c * apk - s * aqk
					a[q, k] = s * apk + c * aqk
				}
				for k in 0 ..< 4 {
					vkp, vkq := v[k, p], v[k, q]
					v[k, p] = c * vkp - s * vkq
					v[k, q] = s * vkp + c * vkq
				}
			}
		}
	}
	return {a[0, 0], a[1, 1], a[2, 2], a[3, 3]}, v
}

// A thin-plate spline in 3D (kernel |r|) through control points: an affine
// part and a weight per control.
Face_Spline :: struct {
	controls: [][3]f32,
	weights:  [][3]f64,
	affine:   [4][3]f64,
}

// The spline carrying controls exactly onto targets, softened by smoothing
// (0 interpolates).
face_spline_fit :: proc(controls, targets: [][3]f32, smoothing: f64 = 0, allocator := context.allocator) -> (s: Face_Spline, ok: bool) {
	n := len(controls)
	if n < 4 {
		return
	}
	size := n + 4
	a := make([]f64, size * size, context.temp_allocator)
	b := make([]f64, size * 3, context.temp_allocator)
	for i in 0 ..< n {
		for j in 0 ..< n {
			a[i * size + j] = f64(linalg.length(controls[i] - controls[j]))
		}
		a[i * size + i] += smoothing
		p := controls[i]
		for k in 0 ..< 3 {
			a[i * size + n + k] = f64(p[k])
			a[(n + k) * size + i] = f64(p[k])
			b[i * 3 + k] = f64(targets[i][k])
		}
		a[i * size + n + 3] = 1
		a[(n + 3) * size + i] = 1
	}
	if !face_solve_dense(a, b, size, 3) {
		return
	}
	s.controls = make([][3]f32, n, allocator)
	copy(s.controls, controls)
	s.weights = make([][3]f64, n, allocator)
	for i in 0 ..< n {
		s.weights[i] = {b[i * 3], b[i * 3 + 1], b[i * 3 + 2]}
	}
	for k in 0 ..< 4 {
		s.affine[k] = {b[(n + k) * 3], b[(n + k) * 3 + 1], b[(n + k) * 3 + 2]}
	}
	return s, true
}

face_spline_apply :: proc(s: Face_Spline, p: [3]f32) -> [3]f32 {
	q := linalg.to_f64(p)
	out := s.affine[0] * q.x + s.affine[1] * q.y + s.affine[2] * q.z + s.affine[3]
	for c, i in s.controls {
		out += s.weights[i] * f64(linalg.length(p - c))
	}
	return linalg.to_f32(out)
}

// Solves the dense size x size system a x = b for columns right-hand sides
// in place (b becomes x), by Gaussian elimination with partial pivoting.
face_solve_dense :: proc(a, b: []f64, size, columns: int) -> bool {
	for k in 0 ..< size {
		pivot := k
		for r in k + 1 ..< size {
			if abs(a[r * size + k]) > abs(a[pivot * size + k]) {
				pivot = r
			}
		}
		if abs(a[pivot * size + k]) < 1e-14 {
			return false
		}
		if pivot != k {
			for c in 0 ..< size {
				a[k * size + c], a[pivot * size + c] = a[pivot * size + c], a[k * size + c]
			}
			for c in 0 ..< columns {
				b[k * columns + c], b[pivot * columns + c] = b[pivot * columns + c], b[k * columns + c]
			}
		}
		for r in k + 1 ..< size {
			f := a[r * size + k] / a[k * size + k]
			if f == 0 {
				continue
			}
			for c in k ..< size {
				a[r * size + c] -= f * a[k * size + c]
			}
			for c in 0 ..< columns {
				b[r * columns + c] -= f * b[k * columns + c]
			}
		}
	}
	for k := size - 1; k >= 0; k -= 1 {
		for c in 0 ..< columns {
			v := b[k * columns + c]
			for j in k + 1 ..< size {
				v -= a[k * size + j] * b[j * columns + c]
			}
			b[k * columns + c] = v / a[k * size + k]
		}
	}
	return true
}
