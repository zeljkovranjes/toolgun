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
// lines up), and the collision shapes laid over it as a light tint with
// their outlines, one colour per shape, so the textured model stays in view.

Lod_Draw :: struct {}

// An image the preview draws into, and the window's texture of it.
@(private = "file")
Lod_Canvas :: struct {
	shown:   Studio_Key,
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
	// The shapes' outlines: a hull's and a box's edges between faces that
	// meet at an angle, a sphere's or capsule's rims and four meridians.
	edges:     [dynamic]Lod_Edge,
}

// An outline's edge and the normals of the faces it parts (one normal twice
// on a curved shape), to tell the edges facing the viewer from those behind.
@(private = "file")
Lod_Edge :: struct {
	a, b:   [3]f32,
	n0, n1: [3]f32,
	shape:  int,
}

// The views are made again for the next frame.
lod_preview_reset :: proc() {
	preview.stale = true
}

// A view per level, in s&box's axes; the shapes' triangles.
@(private = "file")
preview_build :: proc() {
	canvases[0].shown = {}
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
	clear(&preview.edges)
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
		// Without the bones: they are in the file's own axes and sizes, and would
		// take the middle of the view away from the model.
		src.skeleton = {up_axis = .Z}
		src.standing = {}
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
// or capsule's rings; and its outline.
@(private = "file")
add_shape :: proc(shape: domain.Collision_Shape, index: int) {
	switch shape.kind {
	case .Hull:
		for t in shape.triangles {
			add_triangle(shape.points[t[0]], shape.points[t[1]], shape.points[t[2]], index)
		}
		add_outline(shape.points, shape.triangles, index)
	case .Box:
		h := shape.dimensions * 0.5
		corners: [8][3]f32
		for &c, i in corners {
			c = shape.origin + shape.axes * [3]f32{i & 1 == 0 ? -h.x : h.x, i & 2 == 0 ? -h.y : h.y, i & 4 == 0 ? -h.z : h.z}
		}
		// Each face's corners, counter-clockwise seen from outside.
		faces := [6][4]u32{{0, 2, 3, 1}, {4, 5, 7, 6}, {0, 1, 5, 4}, {2, 6, 7, 3}, {0, 4, 6, 2}, {1, 3, 7, 5}}
		triangles: [12][3]u32
		for f, i in faces {
			triangles[i * 2] = {f[0], f[1], f[2]}
			triangles[i * 2 + 1] = {f[0], f[2], f[3]}
		}
		for t in triangles {
			add_triangle(corners[t[0]], corners[t[1]], corners[t[2]], index)
		}
		add_outline(corners[:], triangles[:], index)
	case .Sphere, .Capsule:
		// Rings around the axis from point0 to point1 (a sphere's are one
		// point), each half a hemisphere.
		axis := shape.point1 - shape.point0
		length := linalg.length(axis)
		up := length > 1e-6 ? axis / length : [3]f32{0, 0, 1}
		side := linalg.normalize0(linalg.cross(up, abs(up.z) < 0.9 ? [3]f32{0, 0, 1} : [3]f32{1, 0, 0}))
		other := linalg.cross(up, side)
		for ring in 0 ..< 2 * ROUND_RINGS + 1 {
			for s in 0 ..< ROUND_SIDES {
				a := round_point(shape, up, side, other, ring, s)
				b := round_point(shape, up, side, other, ring, s + 1)
				c := round_point(shape, up, side, other, ring + 1, s + 1)
				d := round_point(shape, up, side, other, ring + 1, s)
				add_triangle(a, b, c, index)
				add_triangle(a, c, d, index)
			}
		}
		// The rims where the caps meet the side (one for a sphere), and
		// four meridians.
		edge :: proc(shape: domain.Collision_Shape, a, b: [3]f32, index: int) {
			n := linalg.normalize0((a + b) * 0.5 - closest_on_axis(shape, (a + b) * 0.5))
			append(&preview.edges, Lod_Edge{a = a, b = b, n0 = n, n1 = n, shape = index})
		}
		rims := length > 1e-6 ? 2 : 1
		for k in 0 ..< rims {
			ring := ROUND_RINGS + k
			for s in 0 ..< ROUND_SIDES {
				edge(shape, round_point(shape, up, side, other, ring, s), round_point(shape, up, side, other, ring, s + 1), index)
			}
		}
		for s := 0; s < ROUND_SIDES; s += ROUND_SIDES / 4 {
			for ring in 0 ..< 2 * ROUND_RINGS + 1 {
				edge(shape, round_point(shape, up, side, other, ring, s), round_point(shape, up, side, other, ring + 1, s), index)
			}
		}
	}
}

@(private = "file")
ROUND_SIDES :: 16
@(private = "file")
ROUND_RINGS :: 8

// A point of a sphere's or capsule's surface: rings 0..ROUND_RINGS on the
// lower half, ROUND_RINGS+1..2*ROUND_RINGS+1 on the upper.
@(private = "file")
round_point :: proc(shape: domain.Collision_Shape, up, side, other: [3]f32, ring, s: int) -> [3]f32 {
	upper := ring > ROUND_RINGS
	r := upper ? ring - 1 : ring
	polar := f32(r) / f32(2 * ROUND_RINGS) * math.PI
	around := f32(s) / ROUND_SIDES * math.TAU
	out := -math.cos(polar) * up + math.sin(polar) * (math.cos(around) * side + math.sin(around) * other)
	return (upper ? shape.point1 : shape.point0) + out * shape.radius
}

@(private = "file")
closest_on_axis :: proc(shape: domain.Collision_Shape, p: [3]f32) -> [3]f32 {
	axis := shape.point1 - shape.point0
	along := linalg.dot(axis, axis)
	if along < 1e-12 {
		return shape.point0
	}
	return shape.point0 + axis * clamp(linalg.dot(p - shape.point0, axis) / along, 0, 1)
}

// A flat-faced shape's outline: the edges between triangles that are not in
// one plane, and the edges only one triangle has.
@(private = "file")
add_outline :: proc(points: [][3]f32, triangles: [][3]u32, index: int) {
	Side :: struct {
		normal: [3]f32,
		count:  int,
	}
	sides := make(map[[2]u32]Side, len(triangles) * 3 / 2 + 1, context.temp_allocator)
	for t in triangles {
		n := linalg.normalize0(linalg.cross(points[t[1]] - points[t[0]], points[t[2]] - points[t[0]]))
		for k in 0 ..< 3 {
			a, b := t[k], t[(k + 1) % 3]
			key := [2]u32{min(a, b), max(a, b)}
			side, seen := sides[key]
			if !seen {
				sides[key] = {n, 1}
				continue
			}
			sides[key] = {side.normal, side.count + 1}
			if linalg.dot(side.normal, n) < 0.99 {
				append(&preview.edges, Lod_Edge{a = points[key[0]], b = points[key[1]], n0 = side.normal, n1 = n, shape = index})
			}
		}
	}
	for key, side in sides {
		if side.count == 1 {
			append(&preview.edges, Lod_Edge{a = points[key[0]], b = points[key[1]], n0 = side.normal, n1 = side.normal, shape = index})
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
	// Every level framed as LOD0 is, so switching does not move the camera;
	// framed below the caption over the preview's top.
	frame := &preview.views[0]
	rows := camera_rows(frame, s.camera)
	room := box
	if caption := clay.GetElementData(clay.ID("lod-caption")); caption.found {
		top := caption.boundingBox.y + caption.boundingBox.height - box.y
		if top > 0 && top < box.height / 2 {
			room.y += top
			room.height -= top
		}
	}
	origin, scale := lod_fit(frame, rows, s.camera.zoom, room)
	frame.look = frame.center
	draw_floor(frame, rows, origin, scale, to_fcolor(t.floor))
	view := &preview.views[clamp(s.level, 0, preview.count - 1)]
	view.look = frame.center
	draw_level(view, rows, origin, scale, box)
	result := lod_result()
	if s.show_hulls && result != nil && len(preview.triangles) > 0 {
		draw_shapes(view, rows, origin, scale, box, s.selected_shape)
	}
	studio_axes(room, rows)
	studio_mesh_stats(room, len(view.triangles))
}

// The whole model and its collision in view from any angle (the shapes
// counted shown or not, so the camera stays put when they are switched):
// their bounds as seen fill this share of the preview, centred.
@(private = "file")
LOD_FILL :: 0.72

@(private = "file")
lod_fit :: proc(view: ^Rig_View, rows: [3][3]f32, zoom: f32, box: clay.BoundingBox) -> (origin: [2]f32, scale: f32) {
	lo := [2]f32{max(f32), max(f32)}
	hi := -lo
	for i in 0 ..< 8 {
		d := view.left * (i & 1 == 0 ? -view.half.x : view.half.x) + view.forward * (i & 2 == 0 ? -view.half.y : view.half.y) + view.up * (i & 4 == 0 ? -0.5 : 0.5) * view.height
		p := [2]f32{linalg.dot(rows[0], d), linalg.dot(rows[1], d)}
		lo, hi = linalg.min(lo, p), linalg.max(hi, p)
	}
	for q in preview.positions {
		d := q - view.center
		p := [2]f32{linalg.dot(rows[0], d), linalg.dot(rows[1], d)}
		lo, hi = linalg.min(lo, p), linalg.max(hi, p)
	}
	size := linalg.max(hi - lo, [2]f32{1e-3, 1e-3})
	scale = min(box.width * LOD_FILL / size.x, box.height * LOD_FILL / size.y) * zoom
	mid := (lo + hi) * 0.5
	return {box.x + box.width / 2 - mid.x * scale, box.y + box.height / 2 + mid.y * scale}, scale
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
	// Premultiplied: the colour is scaled with the alpha, else it adds.
	_ = sdl.SetTextureAlphaModFloat(c.texture, alpha)
	_ = sdl.SetTextureColorModFloat(c.texture, alpha, alpha, alpha)
	destination := sdl.FRect{box.x, box.y, f32(c.width), f32(c.height)}
	_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &destination)
}

// The level, textured and lit as the retargeter lights a model.
@(private = "file")
draw_level :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, box: clay.BoundingBox) {
	c := &canvases[0]
	if !canvas_fit(c, box) {
		return
	}
	key := studio_key(view, rows, origin, scale, box)
	if c.shown == key {
		destination := sdl.FRect{box.x, box.y, f32(c.width), f32(c.height)}
		_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &destination)
		return
	}
	c.shown = key
	shared_raster_start()
	plain := ui.theme.mesh
	default_tint := [4]f32{srgb_to_linear(plain.r / 255), srgb_to_linear(plain.g / 255), srgb_to_linear(plain.b / 255), 1}
	c.target.wire = ui.wireframe ? 0.6 * ui.scale : 0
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
		tint := view.tints[i]
		if tint.r < 0 {
			tint = default_tint
		}
		view.lit[i] = studio_light(facing, tint)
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

// The collision over the level: every shape a light tint of its colour, so
// the textured model shows through, and its outline (dim where it faces
// away); the other shapes grey when one is selected.
@(private = "file")
draw_shapes :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, box: clay.BoundingBox, selected: int) {
	c := &canvases[1]
	if !canvas_fit(c, box) {
		return
	}
	shared_raster_start()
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
		col := SHAPE_COLORS[preview.shape_of[i] % len(SHAPE_COLORS)]
		preview.lit[i] = {col.r * shade, col.g * shade, col.b * shade, 1}
	}
	// A selected shape alone is tinted.
	triangles := preview.triangles[:]
	if selected >= 0 {
		chosen := make([dynamic][3]i32, 0, len(triangles), context.temp_allocator)
		for t in triangles {
			if preview.shape_of[t[0]] == selected {
				append(&chosen, t)
			}
		}
		triangles = chosen[:]
	}
	materials := [1]raster.Material{{two_sided = true}}
	raster.draw(&raster_pool.pool, c.target, {
		screen    = preview.projected[:],
		uv        = preview.uvs[:],
		color     = preview.lit[:],
		triangles = triangles,
		material  = preview.materials[:len(triangles)],
		materials = materials[:],
	})
	canvas_show(c, box, SHAPE_TINT)
	// The other shapes faint when one is selected; then the edges behind,
	// dim; then those in front over a dark halo, so they read on a light
	// texture and a dark one.
	width := px(1)
	halo := sdl.FColor{0, 0, 0, 0.35}
	for pass in 0 ..< 3 {
		for e in preview.edges {
			shown := selected < 0 || e.shape == selected
			if pass == 0 {
				if !shown {
					a, _ := project(rows, origin, scale, view.look, e.a)
					b, _ := project(rows, origin, scale, view.look, e.b)
					stroke(a, b, width, {0.5, 0.5, 0.5, 0.3})
				}
				continue
			}
			facing := linalg.dot(rows[2], e.n0) > 0 || linalg.dot(rows[2], e.n1) > 0
			if !shown || facing != (pass == 2) {
				continue
			}
			a, _ := project(rows, origin, scale, view.look, e.a)
			b, _ := project(rows, origin, scale, view.look, e.b)
			col := SHAPE_COLORS[e.shape % len(SHAPE_COLORS)]
			if pass == 1 {
				stroke(a, b, width, {col.r, col.g, col.b, 0.35})
				continue
			}
			stroke(a, b, width + px(2), halo)
			stroke(a, b, width, {col.r, col.g, col.b, 1})
		}
	}
}

// How strongly a shape's faces tint the model under them.
@(private = "file")
SHAPE_TINT :: 0.2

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
	delete(preview.edges)
	preview = {}
}
