package tests

import "core:log"
import "core:math"
import "core:testing"
import "core:time"

import "../src/gui/raster"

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

// A preview-sized frame of a closed 22k-triangle mesh fits in a 60 fps frame:
// the fastest of several frames, as other tests share the cores.
@(test)
raster_draws_a_big_mesh_within_a_frame :: proc(t: ^testing.T) {
	pool: raster.Pool
	raster.pool_init(&pool)
	defer raster.pool_destroy(&pool)
	W, H :: 1200, 1300
	target := raster.Target{width = W, height = H, color = make([]u32, W * H), depth = make([]f32, W * H)}
	defer delete(target.color)
	defer delete(target.depth)

	// A sphere of 22k triangles filling the frame, textured.
	ROWS, COLUMNS :: 75, 150
	screen := make([][3]f32, (ROWS + 1) * (COLUMNS + 1))
	uv := make([][2]f32, len(screen))
	color := make([][4]f32, len(screen))
	defer delete(screen)
	defer delete(uv)
	defer delete(color)
	for r in 0 ..= ROWS {
		for c in 0 ..= COLUMNS {
			theta := f32(r) / ROWS * math.PI
			phi := f32(c) / COLUMNS * math.TAU
			p := [3]f32{math.sin(theta) * math.cos(phi), math.cos(theta), math.sin(theta) * math.sin(phi)}
			i := r * (COLUMNS + 1) + c
			screen[i] = {W / 2 + p.x * 580, H / 2 - p.y * 620, p.z}
			uv[i] = {f32(c) / COLUMNS * 4, f32(r) / ROWS * 2}
			color[i] = {0.8, 0.7, 0.6, 1}
		}
	}
	triangles := make([dynamic][3]i32)
	defer delete(triangles)
	for r in 0 ..< ROWS {
		for c in 0 ..< COLUMNS {
			i := i32(r * (COLUMNS + 1) + c)
			append(&triangles, [3]i32{i, i + COLUMNS + 1, i + 1}, [3]i32{i + 1, i + COLUMNS + 1, i + COLUMNS + 2})
		}
	}
	pixels := make([]u8, 512 * 512 * 4)
	defer delete(pixels)
	for &p, i in pixels {
		p = u8(i * 7)
	}
	texture := raster.texture_make(pixels, 512, 512)
	defer {
		for l in texture.levels {
			delete(l.texels)
		}
		delete(texture.levels)
	}
	materials := []raster.Material{{texture = &texture}}
	material := make([]u16, len(triangles))
	defer delete(material)
	mesh := raster.Mesh{screen, uv, color, triangles[:], material, materials}
	raster.draw(&pool, target, mesh)
	per_frame := max(f64)
	for _ in 0 ..< 20 {
		start := time.tick_now()
		raster.draw(&pool, target, mesh)
		per_frame = min(per_frame, time.duration_milliseconds(time.tick_since(start)))
	}
	log.infof("%d triangles at %dx%d: %.2f ms a frame", len(triangles), W, H, per_frame)
	testing.expectf(t, per_frame < 16, "%.2f ms a frame", per_frame)
}
