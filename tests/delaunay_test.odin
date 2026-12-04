package tests

import "core:log"
import "core:math/rand"
import "core:testing"

import "../src/domain/delaunay"

// Every tetrahedron positive and no point strictly inside any circumsphere;
// their volumes summed (six times, on the grid).
@(private = "file")
expect_delaunay :: proc(t: ^testing.T, name: string, s: ^delaunay.Scratch, n: int) -> (volume: i128) {
	g := s.grid
	for tet in s.result {
		a, b, c, d := g[tet[0]], g[tet[1]], g[tet[2]], g[tet[3]]
		if !testing.expectf(t, delaunay.orient(a, b, c, d) > 0, "%s: a flat or inverted tetrahedron %v", name, tet) {
			return
		}
		u, v, w := b - a, c - a, d - a
		volume += i128(u.x) * (i128(v.y) * i128(w.z) - i128(v.z) * i128(w.y)) - i128(u.y) * (i128(v.x) * i128(w.z) - i128(v.z) * i128(w.x)) + i128(u.z) * (i128(v.x) * i128(w.y) - i128(v.y) * i128(w.x))
		for p in 0 ..< n {
			if i32(p) == tet[0] || i32(p) == tet[1] || i32(p) == tet[2] || i32(p) == tet[3] {
				continue
			}
			if !testing.expectf(t, delaunay.in_sphere(a, b, c, d, g[p]) <= 0, "%s: point %d inside the circumsphere of %v", name, p, tet) {
				return
			}
		}
	}
	return
}

// Random points: a valid Delaunay mesh.
@(test)
delaunay_of_random_points_is_empty_sphere :: proc(t: ^testing.T) {
	s: delaunay.Scratch
	delaunay.scratch_init(&s)
	defer delaunay.scratch_destroy(&s)
	r := rand.create(7)
	context.random_generator = rand.default_random_generator(&r)
	for n in ([]int{4, 5, 20, 300}) {
		points := make([][3]f32, n, context.temp_allocator)
		for &p in points {
			p = {rand.float32() * 2 - 1, rand.float32() * 2 - 1, rand.float32() * 2 - 1}
		}
		testing.expect(t, delaunay.build(&s, points))
		_ = expect_delaunay(t, "random", &s, n)
		log.infof("%d random points: %d tetrahedra", n, len(s.result))
	}
}

// A 5x5x5 lattice (every cube's corners on one sphere, faces of coplanar
// points): a valid mesh filling the cube exactly.
@(test)
delaunay_of_a_lattice_fills_the_cube :: proc(t: ^testing.T) {
	s: delaunay.Scratch
	delaunay.scratch_init(&s)
	defer delaunay.scratch_destroy(&s)
	points := make([dynamic][3]f32, context.temp_allocator)
	for x in 0 ..< 5 {
		for y in 0 ..< 5 {
			for z in 0 ..< 5 {
				append(&points, [3]f32{f32(x), f32(y), f32(z)})
			}
		}
	}
	testing.expect(t, delaunay.build(&s, points[:]))
	volume := expect_delaunay(t, "lattice", &s, len(points))
	side := i128(1) << delaunay.GRID_BITS
	testing.expectf(t, volume == 6 * side * side * side, "the tetrahedra fill %v of %v", volume, 6 * side * side * side)
	log.infof("5x5x5 lattice: %d tetrahedra", len(s.result))
}

// Coplanar and collinear points give no tetrahedra; a square pyramid whose
// base has many coplanar points fills its volume; coincident points merge.
@(test)
delaunay_of_degenerate_points :: proc(t: ^testing.T) {
	s: delaunay.Scratch
	delaunay.scratch_init(&s)
	defer delaunay.scratch_destroy(&s)
	flat := make([dynamic][3]f32, context.temp_allocator)
	for x in 0 ..< 6 {
		for y in 0 ..< 6 {
			append(&flat, [3]f32{f32(x), f32(y), 2})
		}
	}
	testing.expect(t, !delaunay.build(&s, flat[:]), "a plane of points spans 3D")
	testing.expect_value(t, len(s.result), 0)
	line := [][3]f32{{0, 0, 0}, {1, 1, 1}, {2, 2, 2}, {3, 3, 3}, {5, 5, 5}}
	testing.expect(t, !delaunay.build(&s, line), "a line of points spans 3D")

	// The base 0..4 square at z=0 (25 coplanar points), the apex above its centre.
	pyramid := make([dynamic][3]f32, context.temp_allocator)
	for x in 0 ..< 5 {
		for y in 0 ..< 5 {
			append(&pyramid, [3]f32{f32(x), f32(y), 0})
		}
	}
	append(&pyramid, [3]f32{2, 2, 4})
	// The same points again, coincident.
	append(&pyramid, [3]f32{2, 2, 4}, [3]f32{0, 0, 0})
	testing.expect(t, delaunay.build(&s, pyramid[:]))
	volume := expect_delaunay(t, "pyramid", &s, len(pyramid))
	side := i128(1) << delaunay.GRID_BITS
	// Base side and height are the whole grid: volume side^3 / 3, times 6.
	testing.expectf(t, volume == 2 * side * side * side, "the tetrahedra fill %v of %v", volume, 2 * side * side * side)
	testing.expect_value(t, s.same_as[26], 25)
	testing.expect_value(t, s.same_as[27], 0)
	for tet in s.result {
		for v in tet {
			testing.expectf(t, v != 26 && v != 27, "a merged point is in %v", tet)
		}
	}
}
