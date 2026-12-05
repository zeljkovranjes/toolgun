// Face shapes: closest points on a triangle mesh, through a bounding volume
// tree of its triangles (median splits on the longest axis).
package domain

import "core:math"
import "core:math/linalg"
import "core:slice"

Face_Bvh :: struct {
	points:    [][3]f32,
	triangles: [][3]i32,
	// Triangles in tree order; a leaf covers order[first:first + count].
	order:     []i32,
	nodes:     [dynamic]Face_Bvh_Node,
}

Face_Bvh_Node :: struct {
	low, high: [3]f32,
	// A leaf when count > 0; else children at left and left + 1.
	first:     i32,
	count:     i32,
	left:      i32,
}

FACE_BVH_LEAF :: 6

// A tree over the triangles that keep(t) allows (all when keep is nil).
face_bvh_make :: proc(points: [][3]f32, triangles: [][3]i32, keep: []bool = nil, allocator := context.allocator) -> (b: Face_Bvh) {
	context.allocator = allocator
	b.points, b.triangles = points, triangles
	order := make([dynamic]i32, 0, len(triangles))
	for _, t in triangles {
		if keep == nil || keep[t] {
			append(&order, i32(t))
		}
	}
	b.order = order[:]
	b.nodes = make([dynamic]Face_Bvh_Node, 0, max(2 * len(b.order) / FACE_BVH_LEAF + 1, 1))
	centers := make([][3]f32, len(triangles), context.temp_allocator)
	for t, i in triangles {
		centers[i] = (points[t[0]] + points[t[1]] + points[t[2]]) / 3
	}
	if len(b.order) > 0 {
		append(&b.nodes, Face_Bvh_Node{})
		face_bvh_build(&b, 0, 0, len(b.order), centers)
	}
	return
}

@(private = "file")
Bvh_Sort :: struct {
	centers: [][3]f32,
	axis:    int,
}

@(private = "file")
face_bvh_build :: proc(b: ^Face_Bvh, node, first, count: int, centers: [][3]f32) {
	low, high := [3]f32{math.F32_MAX, math.F32_MAX, math.F32_MAX}, [3]f32{-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
	for k in first ..< first + count {
		t := b.triangles[b.order[k]]
		for c in 0 ..< 3 {
			low = linalg.min(low, b.points[t[c]])
			high = linalg.max(high, b.points[t[c]])
		}
	}
	b.nodes[node].low, b.nodes[node].high = low, high
	if count <= FACE_BVH_LEAF {
		b.nodes[node].first, b.nodes[node].count = i32(first), i32(count)
		return
	}
	e := high - low
	axis := e.x >= e.y && e.x >= e.z ? 0 : (e.y >= e.z ? 1 : 2)
	span := b.order[first:first + count]
	sorting := Bvh_Sort{centers, axis}
	context.user_ptr = &sorting
	slice.sort_by(span, proc(a, b: i32) -> bool {
		s := (^Bvh_Sort)(context.user_ptr)
		return s.centers[a][s.axis] < s.centers[b][s.axis]
	})
	half := count / 2
	left := len(b.nodes)
	append(&b.nodes, Face_Bvh_Node{}, Face_Bvh_Node{})
	b.nodes[node].left = i32(left)
	face_bvh_build(b, left, first, half, centers)
	face_bvh_build(b, left + 1, first + half, count - half, centers)
}

face_bvh_destroy :: proc(b: ^Face_Bvh, allocator := context.allocator) {
	delete(b.order, allocator)
	delete(b.nodes)
	b^ = {}
}

// The closest point to p on the tree's triangles within reach: the
// triangle, the point and its barycentric weights. found false when none
// lies within reach.
face_bvh_closest :: proc(b: ^Face_Bvh, p: [3]f32, reach: f32 = math.F32_MAX) -> (triangle: int, point: [3]f32, bary: [3]f32, found: bool) {
	if len(b.nodes) == 0 {
		return
	}
	best := reach * reach
	if reach == math.F32_MAX {
		best = math.F32_MAX
	}
	stack: [64]i32
	top := 1
	stack[0] = 0
	for top > 0 {
		top -= 1
		n := b.nodes[stack[top]]
		if box_distance2(p, n.low, n.high) >= best {
			continue
		}
		if n.count > 0 {
			for k in n.first ..< n.first + n.count {
				t := b.order[k]
				tri := b.triangles[t]
				q, w := face_closest_on_triangle(p, b.points[tri[0]], b.points[tri[1]], b.points[tri[2]])
				d := linalg.length2(q - p)
				if d < best {
					best, triangle, point, bary, found = d, int(t), q, w, true
				}
			}
			continue
		}
		l, r := b.nodes[n.left], b.nodes[n.left + 1]
		dl, dr := box_distance2(p, l.low, l.high), box_distance2(p, r.low, r.high)
		// Nearer child last, so it is searched first.
		if top + 2 > len(stack) {
			continue
		}
		if dl < dr {
			stack[top], stack[top + 1] = n.left + 1, n.left
		} else {
			stack[top], stack[top + 1] = n.left, n.left + 1
		}
		top += 2
	}
	return
}

@(private = "file")
box_distance2 :: proc(p, low, high: [3]f32) -> f32 {
	d := linalg.max(linalg.max(low - p, p - high), [3]f32{})
	return linalg.length2(d)
}

// The closest point of triangle abc to p, and its barycentric weights
// (Ericson, Real-Time Collision Detection 5.1.5).
face_closest_on_triangle :: proc "contextless" (p, a, b, c: [3]f32) -> (q: [3]f32, w: [3]f32) {
	ab, ac, ap := b - a, c - a, p - a
	d1, d2 := linalg.dot(ab, ap), linalg.dot(ac, ap)
	if d1 <= 0 && d2 <= 0 {
		return a, {1, 0, 0}
	}
	bp := p - b
	d3, d4 := linalg.dot(ab, bp), linalg.dot(ac, bp)
	if d3 >= 0 && d4 <= d3 {
		return b, {0, 1, 0}
	}
	vc := d1 * d4 - d3 * d2
	if vc <= 0 && d1 >= 0 && d3 <= 0 {
		v := d1 / (d1 - d3)
		return a + v * ab, {1 - v, v, 0}
	}
	cp := p - c
	d5, d6 := linalg.dot(ab, cp), linalg.dot(ac, cp)
	if d6 >= 0 && d5 <= d6 {
		return c, {0, 0, 1}
	}
	vb := d5 * d2 - d1 * d6
	if vb <= 0 && d2 >= 0 && d6 <= 0 {
		v := d2 / (d2 - d6)
		return a + v * ac, {1 - v, 0, v}
	}
	va := d3 * d6 - d5 * d4
	if va <= 0 && (d4 - d3) >= 0 && (d5 - d6) >= 0 {
		v := (d4 - d3) / ((d4 - d3) + (d5 - d6))
		return b + v * (c - b), {0, 1 - v, v}
	}
	denom := 1 / (va + vb + vc)
	v, u := vb * denom, vc * denom
	return a + ab * v + ac * u, {1 - v - u, v, u}
}
