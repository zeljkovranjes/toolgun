package tests

import "core:testing"

import "../src/gui/raster"

// A see-through surface over one of its own colour is that colour, not a
// brighter one.
@(test)
raster_see_through_surfaces_do_not_brighten :: proc(t: ^testing.T) {
	pool: raster.Pool
	raster.pool_init(&pool)
	defer raster.pool_destroy(&pool)
	color_at: [16 * 16]u32
	depth_at: [16 * 16]f32
	target := raster.Target{width = 16, height = 16, color = color_at[:], depth = depth_at[:]}
	screen := [][3]f32{{0, 16, 1}, {16, 16, 1}, {16, 0, 1}, {0, 0, 1}, {0, 16, 2}, {16, 16, 2}, {16, 0, 2}, {0, 0, 2}}
	color := [][4]f32{{0.1, 0.2, 0.4, 1}, {0.1, 0.2, 0.4, 1}, {0.1, 0.2, 0.4, 1}, {0.1, 0.2, 0.4, 1}, {0.1, 0.2, 0.4, 0.3}, {0.1, 0.2, 0.4, 0.3}, {0.1, 0.2, 0.4, 0.3}, {0.1, 0.2, 0.4, 0.3}}
	uv: [8][2]f32
	triangles := [][3]i32{{0, 1, 2}, {0, 2, 3}, {4, 5, 6}, {4, 6, 7}}
	materials := []raster.Material{{}, {blend = .Blend}}
	raster.draw(&pool, target, {screen, uv[:], color, triangles[:2], []u16{0, 0}, materials})
	alone := target.color[8 * 16 + 8]
	raster.draw(&pool, target, {screen, uv[:], color, triangles, []u16{0, 0, 1, 1}, materials})
	both := target.color[8 * 16 + 8]
	for shift := u32(0); shift < 32; shift += 8 {
		a, b := int((alone >> shift) & 0xff), int((both >> shift) & 0xff)
		testing.expectf(t, abs(a - b) <= 2, "%x over %x is %x", both, alone, b)
	}
}

// Two squares, the far one drawn last: the near one still covers it, and a
// square facing away is not drawn unless its material is two-sided.
@(test)
raster_keeps_the_nearest_and_culls_back_faces :: proc(t: ^testing.T) {
	pool: raster.Pool
	raster.pool_init(&pool)
	defer raster.pool_destroy(&pool)
	target := raster.Target{width = 64, height = 64}
	target.color = make([]u32, 64 * 64)
	target.depth = make([]f32, 64 * 64)
	defer delete(target.color)
	defer delete(target.depth)

	// Corners counter-clockwise as seen (screen y down: clockwise in numbers).
	square :: proc(x0, y0, x1, y1, z: f32) -> [4][3]f32 {
		return {{x0, y1, z}, {x1, y1, z}, {x1, y0, z}, {x0, y0, z}}
	}
	near := square(8, 8, 40, 40, 2)
	far := square(20, 20, 56, 56, 1)
	screen := [dynamic][3]f32{}
	defer delete(screen)
	append(&screen, ..near[:])
	append(&screen, ..far[:])
	color := make([][4]f32, len(screen))
	defer delete(color)
	for &c, i in color {
		c = i < 4 ? {1, 0, 0, 1} : {0, 0, 1, 1}
	}
	uv := make([][2]f32, len(screen))
	defer delete(uv)
	triangles := [][3]i32{{0, 1, 2}, {0, 2, 3}, {4, 5, 6}, {4, 6, 7}}
	materials := []raster.Material{{}}
	material := []u16{0, 0, 0, 0}
	mesh := raster.Mesh{screen[:], uv, color, triangles, material, materials}
	raster.draw(&pool, target, mesh)
	at :: proc(target: raster.Target, x, y: int) -> u32 {
		return target.color[y * target.width + x]
	}
	testing.expect_value(t, at(target, 30, 30) & 0xffffff, 0x0000ff) // red, near
	testing.expect_value(t, at(target, 50, 50) & 0xffffff, 0xff0000) // blue, far
	testing.expect_value(t, at(target, 4, 4), 0) // empty

	// A visible edge gets ink, but neither a hidden edge from the far
	// square nor the interior of the near square should pick it up.
	target.wire = 0.6
	raster.draw(&pool, target, mesh)
	testing.expect(t, at(target, 8, 22) != at(target, 12, 22))
	testing.expect_value(t, at(target, 20, 30) & 0xffffff, 0x0000ff)
	testing.expect_value(t, at(target, 7, 22), 0)
	target.wire = 0

	// Neutral previews must preserve cutouts, without taking the albedo
	// of the material. A green texture should never turn the red mesh green.
	texels := []u32{0x0000ff00}
	materials[0] = {blend = .Mask, cutoff = 0.5, texture = &raster.Texture{levels = {{width = 1, height = 1, texels = texels}}}}
	target.graphite = true
	raster.draw(&pool, target, mesh)
	testing.expect_value(t, at(target, 12, 22), 0)
	texels[0] |= 0xff000000
	raster.draw(&pool, target, mesh)
	testing.expect_value(t, at(target, 12, 22) & 0xffffff, 0x0000ff)
	target.graphite = false
	materials[0] = {}

	// The near square turned away: culled, so the far one shows through.
	flipped := [][3]i32{{0, 2, 1}, {0, 3, 2}, {4, 5, 6}, {4, 6, 7}}
	mesh.triangles = flipped
	raster.draw(&pool, target, mesh)
	testing.expect_value(t, at(target, 30, 30) & 0xffffff, 0xff0000)
	testing.expect_value(t, at(target, 12, 12), 0)
	materials[0].two_sided = true
	raster.draw(&pool, target, mesh)
	testing.expect_value(t, at(target, 30, 30) & 0xffffff, 0x0000ff)
}
