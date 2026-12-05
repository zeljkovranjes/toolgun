package main

import "core:math"
import "core:math/linalg"
import "core:mem/virtual"

import sdl "vendor:sdl3"

import "../domain"
import "../usecases"
import clay "../vendor/clay"
import "raster"

// LODs and collision's preview: each level textured (the retargeter's
// software rasterizer, a view per level in s&box's axes, so the collision
// lines up), and the collision shapes drawn as a second image laid over it,
// translucent, one colour per shape.

Lod_Draw :: struct {}

// An image the preview draws into, and the window's texture of it.
@(private = "file")
Lod_Canvas :: struct {
	target:  raster.Target,
	texture: ^sdl.Texture,
	width:   int,
	height:  int,
}

@(private = "file")
canvases: [2]Lod_Canvas

// A view per level (LOD0 first), made when the levels are; their meshes and
// sources live in the arena.
@(private = "file")
preview: struct {
	arena:   virtual.Arena,
	views:   [8]Rig_View,
	sources: [8]usecases.Retarget_Source,
	count:   int,
	of:      ^Job,
	stale:   bool,
	// The shapes as triangles in s&box's axes, a vertex per corner.
	positions: [dynamic][3]f32,
	normals:   [dynamic][3]f32,
	shape_of:  [dynamic]int,
	triangles: [dynamic][3]i32,
	materials: [dynamic]u16,
	projected: [dynamic][3]f32,
	lit:       [dynamic][4]f32,
	uvs:       [dynamic][2]f32,
}

// The views are made again for the next frame.
lod_preview_reset :: proc() {
	preview.stale = true
}

// A view per level, in s&box's axes; the shapes' triangles.
@(private = "file")
preview_build :: proc() {
	s := &app.lod
	session := lod_session()
	result := lod_result()
	preview.stale = false
	preview.count = 0
	preview.of = s.built
	virtual.arena_free_all(&preview.arena)
	clear(&preview.positions)
	clear(&preview.normals)
	clear(&preview.shape_of)
	clear(&preview.triangles)
	clear(&preview.materials)
	if session == nil {
		return
	}
	allocator := virtual.arena_allocator(&preview.arena)
	count := 1 + (result != nil ? min(len(result.levels), len(preview.views) - 1) : 0)
	for i in 0 ..< count {
		src := &preview.sources[i]
		src^ = session.source
		meshes := make([]domain.Mesh, len(session.source.meshes), allocator)
		for m, k in session.source.meshes {
			level := i == 0 ? m : result.levels[i - 1].meshes[k]
			meshes[k] = usecases.lod_engine_mesh(session.source, k, level, allocator = allocator)
		}
		src.meshes = meshes
		src.skeleton.up_axis = .Z
		view_build(&preview.views[i], src)
		view_frame(&preview.views[i], src, {})
	}
	preview.count = count
	if result != nil {
		for shape, k in result.shapes {
			add_shape(shape, k)
		}
	}
}

@(private = "file")
add_triangle :: proc(a, b, c: [3]f32, shape: int) {
	n := linalg.normalize0(linalg.cross(b - a, c - a))
	first := i32(len(preview.positions))
	append(&preview.positions, a, b, c)
	append(&preview.normals, n, n, n)
	append(&preview.shape_of, shape, shape, shape)
	append(&preview.triangles, [3]i32{first, first + 1, first + 2})
	append(&preview.materials, 0)
}

// A shape's surface as triangles: a hull's own, a box's twelve, a sphere's
// or capsule's rings.
@(private = "file")
add_shape :: proc(shape: domain.Collision_Shape, index: int) {
	switch shape.kind {
	case .Hull:
		for t in shape.triangles {
			add_triangle(shape.points[t[0]], shape.points[t[1]], shape.points[t[2]], index)
		}
	case .Box:
		corner :: proc(s: domain.Collision_Shape, x, y, z: f32) -> [3]f32 {
			h := s.dimensions * 0.5
			return s.origin + s.axes * [3]f32{x * h.x, y * h.y, z * h.z}
		}
		faces := [6][4][3]f32 {
			{{-1, -1, -1}, {-1, 1, -1}, {1, 1, -1}, {1, -1, -1}},
			{{-1, -1, 1}, {1, -1, 1}, {1, 1, 1}, {-1, 1, 1}},
			{{-1, -1, -1}, {1, -1, -1}, {1, -1, 1}, {-1, -1, 1}},
			{{-1, 1, -1}, {-1, 1, 1}, {1, 1, 1}, {1, 1, -1}},
			{{-1, -1, -1}, {-1, -1, 1}, {-1, 1, 1}, {-1, 1, -1}},
			{{1, -1, -1}, {1, 1, -1}, {1, 1, 1}, {1, -1, 1}},
		}
		for f in faces {
			p: [4][3]f32
			for c, i in f {
				p[i] = corner(shape, c.x, c.y, c.z)
			}
			add_triangle(p[0], p[1], p[2], index)
			add_triangle(p[0], p[2], p[3], index)
		}
	case .Sphere, .Capsule:
		// Rings around the axis from point0 to point1 (a sphere's are one
		// point), each half a hemisphere.
		SIDES :: 16
		RINGS :: 8
		axis := shape.point1 - shape.point0
		length := linalg.length(axis)
		up := length > 1e-6 ? axis / length : [3]f32{0, 0, 1}
		side := linalg.normalize0(linalg.cross(up, abs(up.z) < 0.9 ? [3]f32{0, 0, 1} : [3]f32{1, 0, 0}))
		other := linalg.cross(up, side)
		point :: proc(shape: domain.Collision_Shape, up, side, other: [3]f32, ring, s: int) -> [3]f32 {
			// Rings 0..RINGS on the lower half, RINGS+1..2*RINGS+1 on the upper.
			upper := ring > RINGS
			r := upper ? ring - 1 : ring
			polar := f32(r) / f32(2 * RINGS) * math.PI
			around := f32(s) / SIDES * math.TAU
			out := -math.cos(polar) * up + math.sin(polar) * (math.cos(around) * side + math.sin(around) * other)
			return (upper ? shape.point1 : shape.point0) + out * shape.radius
		}
		for ring in 0 ..< 2 * RINGS + 1 {
			for s in 0 ..< SIDES {
				a := point(shape, up, side, other, ring, s)
				b := point(shape, up, side, other, ring, s + 1)
				c := point(shape, up, side, other, ring + 1, s + 1)
				d := point(shape, up, side, other, ring + 1, s)
				add_triangle(a, b, c, index)
				add_triangle(a, c, d, index)
			}
		}
	}
}

// Draws the preview into its box: floor, the level shown, the collision.
lod_draw :: proc(box: clay.BoundingBox) {
	s := &app.lod
	if box.width <= 0 || box.height <= 0 {
		return
	}
	if preview.stale || preview.of != s.built {
		preview_build()
	}
	if preview.count == 0 {
		return
	}
	t := ui.theme
	// Every level framed as LOD0 is, so switching does not move the camera.
	frame := &preview.views[0]
	rows := camera_rows(frame, s.camera)
	origin, scale := camera_fit(frame, s.camera, box)
	frame.look = frame.center
	draw_floor(frame, rows, origin, scale, to_fcolor(t.floor))
	view := &preview.views[clamp(s.level, 0, preview.count - 1)]
	view.look = frame.center
	draw_level(view, rows, origin, scale, box)
	result := lod_result()
	if s.show_hulls && result != nil && len(preview.triangles) > 0 {
		draw_shapes(view, rows, origin, scale, box, s.selected_shape)
	}
}

@(private = "file")
canvas_fit :: proc(c: ^Lod_Canvas, box: clay.BoundingBox) -> bool {
	width, height := int(math.ceil(box.width)), int(math.ceil(box.height))
	if width == c.width && height == c.height && c.texture != nil {
		return true
	}
	if c.texture != nil {
		sdl.DestroyTexture(c.texture)
	}
	c.texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STREAMING, i32(width), i32(height))
	if c.texture == nil {
		return false
	}
	_ = sdl.SetTextureBlendMode(c.texture, sdl.BLENDMODE_BLEND_PREMULTIPLIED)
	_ = sdl.SetTextureScaleMode(c.texture, .LINEAR)
	delete(c.target.color)
	delete(c.target.depth)
	c.width, c.height = width, height
	c.target = {
		width  = width,
		height = height,
		color  = make([]u32, width * height),
		depth  = make([]f32, width * height),
	}
	return true
}

@(private = "file")
canvas_show :: proc(c: ^Lod_Canvas, box: clay.BoundingBox, alpha: f32) {
	_ = sdl.UpdateTexture(c.texture, nil, raw_data(c.target.color), i32(c.width * 4))
	_ = sdl.SetTextureAlphaModFloat(c.texture, alpha)
	destination := sdl.FRect{box.x, box.y, f32(c.width), f32(c.height)}
	_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &destination)
}

@(private = "file")
pool_ready :: proc() {
	if !raster_pool.started {
		raster.pool_init(&raster_pool.pool)
		raster_pool.started = true
	}
}

// The level, textured and lit as the retargeter lights a model.
@(private = "file")
draw_level :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, box: clay.BoundingBox) {
	c := &canvases[0]
	if !canvas_fit(c, box) {
		return
	}
	pool_ready()
	plain := ui.theme.mesh
	default_tint := [4]f32{srgb_to_linear(plain.r / 255), srgb_to_linear(plain.g / 255), srgb_to_linear(plain.b / 255), 1}
	light := linalg.normalize(LIGHT_DIRECTION)
	corner := [2]f32{box.x, box.y}
	for p, i in view.positions {
		screen, depth := project(rows, origin, scale, view.look, p)
		screen -= corner
		view.projected[i] = {screen.x, screen.y, depth}
		n := view.normals[i]
		facing := [3]f32{linalg.dot(rows[0], n), linalg.dot(rows[1], n), linalg.dot(rows[2], n)}
		if view.two_sided[i] && facing.z < 0 {
			facing = -facing
		}
		shade := 0.38 + 0.62 * max(0, linalg.dot(facing, light))
		tint := view.tints[i]
		if tint.r < 0 {
			tint = default_tint
		}
		view.lit[i] = {tint.r * shade, tint.g * shade, tint.b * shade, tint.a}
	}
	raster.draw(&raster_pool.pool, c.target, {
		screen    = view.projected,
		uv        = view.uvs,
		color     = view.lit,
		triangles = view.triangles,
		material  = view.triangle_material,
		materials = view.materials,
	})
	canvas_show(c, box, 1)
}

// Colours the shapes take in turn.
@(private = "file")
SHAPE_COLORS := [?][4]f32{{0.20, 0.80, 0.35, 1}, {0.15, 0.70, 0.95, 1}, {0.98, 0.80, 0.15, 1}, {0.90, 0.30, 0.85, 1}, {1.00, 0.50, 0.20, 1}, {0.55, 0.45, 1.00, 1}}

// The collision over the level: every shape lit in its colour, the selected
// one alone bright when one is selected.
@(private = "file")
draw_shapes :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, box: clay.BoundingBox, selected: int) {
	c := &canvases[1]
	if !canvas_fit(c, box) {
		return
	}
	pool_ready()
	count := len(preview.positions)
	resize(&preview.projected, count)
	resize(&preview.lit, count)
	resize(&preview.uvs, count)
	light := linalg.normalize(LIGHT_DIRECTION)
	corner := [2]f32{box.x, box.y}
	for p, i in preview.positions {
		screen, depth := project(rows, origin, scale, view.look, p)
		screen -= corner
		preview.projected[i] = {screen.x, screen.y, depth}
		n := preview.normals[i]
		facing := [3]f32{linalg.dot(rows[0], n), linalg.dot(rows[1], n), linalg.dot(rows[2], n)}
		shade := 0.45 + 0.55 * abs(linalg.dot(facing, light))
		shape := preview.shape_of[i]
		col := SHAPE_COLORS[shape % len(SHAPE_COLORS)]
		if selected >= 0 && shape != selected {
			col = {0.5, 0.5, 0.5, 1}
		}
		preview.lit[i] = {col.r * shade, col.g * shade, col.b * shade, 1}
	}
	materials := [1]raster.Material{{two_sided = true}}
	raster.draw(&raster_pool.pool, c.target, {
		screen    = preview.projected[:],
		uv        = preview.uvs[:],
		color     = preview.lit[:],
		triangles = preview.triangles[:],
		material  = preview.materials[:],
		materials = materials[:],
	})
	canvas_show(c, box, 0.55)
}

// Frees the preview's memory when the window closes.
lod_preview_free :: proc() {
	for &c in canvases {
		if c.texture != nil {
			sdl.DestroyTexture(c.texture)
		}
		delete(c.target.color)
		delete(c.target.depth)
		c = {}
	}
	for &v in preview.views {
		virtual.arena_destroy(&v.arena)
	}
	virtual.arena_destroy(&preview.arena)
	delete(preview.positions)
	delete(preview.normals)
	delete(preview.shape_of)
	delete(preview.triangles)
	delete(preview.materials)
	delete(preview.projected)
	delete(preview.lit)
	delete(preview.uvs)
	preview = {}
}
