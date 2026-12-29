package main

import "core:math"
import "core:math/linalg"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import clay "../vendor/clay"
import "raster"

// Ragdoll and hitboxes' preview: the textured model (the retargeter's
// skinned mesh and software rasterizer), its physics shapes or hitboxes drawn
// as a second image laid over it, translucent, and each joint's limits on
// top: a cone's rim around its twist axis, a hinge's arc from straight to
// fully flexed. The test pose bends every joint to a share of its limits.

Ragdoll_Show :: enum {
	Mesh,
	Shapes,
	Joints,
	Hitboxes,
}

RAGDOLL_SHOW_NAMES := [Ragdoll_Show]string {
	.Mesh     = "Mesh",
	.Shapes   = "Shapes",
	.Joints   = "Joints",
	.Hitboxes = "Hitboxes",
}

Ragdoll_Draw :: struct {}

// An image a preview draws into, and the window's texture of it.
Mesh_Canvas :: struct {
	shown:   Studio_Key,
	target:  raster.Target,
	texture: ^sdl.Texture,
	width:   int,
	height:  int,
}

@(private = "file")
canvases: [2]Mesh_Canvas

// The shapes as triangles, rebuilt when the ragdoll, the pose or the
// selection changes.
@(private = "file")
shapes: struct {
	positions: [dynamic][3]f32,
	normals:   [dynamic][3]f32,
	colors:    [dynamic][4]f32,
	triangles: [dynamic][3]i32,
	materials: [dynamic]u16,
	projected: [dynamic][3]f32,
	lit:       [dynamic][4]f32,
	uvs:       [dynamic][2]f32,
	// Each body's (or hitbox's) ends and radius in model space, posed, for picking.
	ends:      [dynamic][2][3]f32,
	radii:     [dynamic]f32,
}

// The pose each bone has under the test pose, in model space.
@(private = "file")
posed: [dynamic]domain.Transform

ragdoll_preview_release :: proc() {
	for &c in canvases {
		mesh_canvas_release(&c)
	}
}

mesh_canvas_release :: proc(c: ^Mesh_Canvas) {
	if c.texture != nil {
		sdl.DestroyTexture(c.texture)
	}
	delete(c.target.color)
	delete(c.target.depth)
	c^ = {}
}

// Poses the model at the test pose and skins its mesh, when either changed.
ragdoll_view_pose :: proc() {
	canvases[0].shown = {}
	s := &app.ragdoll
	session := ragdoll_session()
	if session == nil || !s.fitted {
		return
	}
	skeleton := session.source.skeleton
	n := len(skeleton.bones)
	resize(&posed, n)
	domain.ragdoll_pose(s.ragdoll, skeleton, s.pose, posed[:])
	view := &s.view
	if len(view.world) != n {
		return
	}
	for t, i in posed {
		view.world[i] = linalg.matrix4_from_trs_f32(t.translation, t.rotation, t.scale)
		view.joints[i] = t.translation
	}
	if s.pose == 0 {
		copy(view.positions, view.rest_positions)
		copy(view.normals, view.rest_normals)
	} else {
		view_skin(view)
	}
	view.pose_version += 1
}

// Draws the preview into its box: floor, mesh, shapes or hitboxes, joints.
ragdoll_draw :: proc(box: clay.BoundingBox) {
	s := &app.ragdoll
	session := ragdoll_session()
	view := &s.view
	if session == nil || view.source == nil || box.width <= 0 || box.height <= 0 {
		return
	}
	t := ui.theme
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	view.look = view.center
	draw_floor(view, rows, origin, scale, to_fcolor(t.floor))
	if .Mesh in s.show && len(view.triangles) > 0 {
		mesh_canvas_model(&canvases[0], view, rows, origin, scale, box)
	}
	if s.fitted && (.Shapes in s.show || .Hitboxes in s.show) {
		build_shapes(session.source.skeleton)
		draw_shapes(view, rows, origin, scale, box, .Mesh in s.show)
	}
	if s.fitted && .Joints in s.show {
		draw_joints(view, rows, origin, scale)
	}
	if points, shown, ok := hitbox_handles(box); ok {
		if shown[.Start] {
			stroke(points[.Start], points[.End], max(1, px(1)), to_fcolor(t.focus))
		}
		for p, handle in points {
			if shown[handle] {
				disc(p, px(6), to_fcolor(t.background))
				disc(p, px(4.5), to_fcolor(handle == .Middle ? t.accent_text : t.focus))
			}
		}
	}
	studio_axes(box, rows)
	studio_mesh_stats(box, len(view.triangles))
}

mesh_canvas_fit :: proc(c: ^Mesh_Canvas, box: clay.BoundingBox) -> bool {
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

mesh_canvas_show :: proc(c: ^Mesh_Canvas, box: clay.BoundingBox, alpha: f32) {
	_ = sdl.UpdateTexture(c.texture, nil, raw_data(c.target.color), i32(c.width * 4))
	_ = sdl.SetTextureAlphaModFloat(c.texture, alpha)
	destination := sdl.FRect{box.x, box.y, f32(c.width), f32(c.height)}
	_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &destination)
}

// The textured model, lit as the retargeter lights it, drawn into c.
mesh_canvas_model :: proc(c: ^Mesh_Canvas, view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, box: clay.BoundingBox) {
	if !mesh_canvas_fit(c, box) {
		return
	}
	key := studio_key(view, rows, origin, scale, box)
	if c.shown == key {
		destination := sdl.FRect{box.x, box.y, f32(c.width), f32(c.height)}
		_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &destination)
		return
	}
	c.shown = key
	c.target.wire = ui.wireframe ? 0.6 * ui.scale : 0
	mesh_raster(c.target, view, rows, origin, scale, {box.x, box.y})
	mesh_canvas_show(c, box, 1)
}

// The textured model, lit as the retargeter lights it, drawn into target,
// whose top left is at corner on screen.
mesh_raster :: proc(target: raster.Target, view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, corner: [2]f32) {
	shared_raster_start()
	plain := ui.theme.mesh
	default_tint := [4]f32{srgb_to_linear(plain.r / 255), srgb_to_linear(plain.g / 255), srgb_to_linear(plain.b / 255), 1}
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
	raster.draw(&raster_pool.pool, target, {
		screen    = view.projected,
		uv        = view.uvs,
		color     = view.lit,
		triangles = view.triangles,
		material  = view.triangle_material,
		materials = view.materials,
	})
}

@(private = "file")
SHAPE_SIDES :: 16
@(private = "file")
SHAPE_RINGS :: 4

// Every body's shape (or every hitbox) as triangles in model space, posed.
@(private = "file")
build_shapes :: proc(skeleton: domain.Skeleton) {
	s := &app.ragdoll
	r := s.ragdoll
	clear(&shapes.positions)
	clear(&shapes.normals)
	clear(&shapes.colors)
	clear(&shapes.triangles)
	clear(&shapes.materials)
	clear(&shapes.ends)
	clear(&shapes.radii)
	t := ui.theme
	color_of :: proc(c: clay.Color, bright: bool) -> [4]f32 {
		k: f32 = bright ? 1.25 : 1
		return {srgb_to_linear(min(c.r / 255 * k, 1)), srgb_to_linear(min(c.g / 255 * k, 1)), srgb_to_linear(min(c.b / 255 * k, 1)), 1}
	}
	if .Hitboxes in s.show {
		for h in r.hitboxes {
			frame := posed[h.bone]
			color := color_of(t.bones[presenters.ragdoll_group(h.part, h.side)], false)
			if h.key == s.hitbox {
				color = color_of(t.focus, false)
			}
			if h.shape == .Box {
				add_box(frame, {center = (h.a + h.b) / 2, rotation = 1, half = (h.b - h.a) / 2}, color)
			} else {
				add_capsule(frame, h.a, h.b, h.radius, color)
			}
		}
		return
	}
	for b, i in r.bodies {
		frame := posed[b.bone]
		color := color_of(t.bones[presenters.ragdoll_group(b.part, b.side)], i == s.selected)
		if i == s.selected {
			color = color_of(t.focus, false)
		}
		switch b.shape {
		case .Capsule, .Sphere:
			add_capsule(frame, b.a, b.b, b.radius, color)
		case .Box:
			add_box(frame, b, color)
		}
	}
}

@(private = "file")
add_vertex :: proc(frame: domain.Transform, p, n: [3]f32, color: [4]f32) -> i32 {
	append(&shapes.positions, domain.ragdoll_point(frame, p))
	append(&shapes.normals, domain.ragdoll_direction(frame.rotation, n))
	append(&shapes.colors, color)
	return i32(len(shapes.positions) - 1)
}

// A capsule from a to b (in the frame's bone space): two hemispheres and the
// cylinder between them.
@(private = "file")
add_capsule :: proc(frame: domain.Transform, a, b: [3]f32, radius: f32, color: [4]f32) {
	append(&shapes.ends, [2][3]f32{domain.ragdoll_point(frame, a), domain.ragdoll_point(frame, b)})
	append(&shapes.radii, radius)
	axis := b - a
	z := linalg.length(axis) > 1e-6 ? linalg.normalize(axis) : [3]f32{0, 0, 1}
	x := abs(z.x) < 0.9 ? linalg.normalize(linalg.cross(z, [3]f32{1, 0, 0})) : linalg.normalize(linalg.cross(z, [3]f32{0, 1, 0}))
	y := linalg.cross(z, x)
	// Rings from the far pole of a's cap to the far pole of b's.
	ring_count := 2 * SHAPE_RINGS + 2
	first := i32(len(shapes.positions))
	for k in 0 ..< ring_count {
		// Latitude from -90 to 90 degrees, the two middle rings on the equator.
		lat: f32
		center: [3]f32
		if k <= SHAPE_RINGS {
			lat = -math.PI / 2 + f32(k) / f32(SHAPE_RINGS) * math.PI / 2
			center = a
		} else {
			lat = f32(k - SHAPE_RINGS - 1) / f32(SHAPE_RINGS) * math.PI / 2
			center = b
		}
		for j in 0 ..< SHAPE_SIDES {
			lon := f32(j) / SHAPE_SIDES * 2 * math.PI
			n := (math.cos(lon) * x + math.sin(lon) * y) * math.cos(lat) + z * math.sin(lat)
			add_vertex(frame, center + n * radius, n, color)
		}
	}
	for k in 0 ..< ring_count - 1 {
		for j in 0 ..< SHAPE_SIDES {
			j2 := (j + 1) % SHAPE_SIDES
			p00 := first + i32(k * SHAPE_SIDES + j)
			p01 := first + i32(k * SHAPE_SIDES + j2)
			p10 := first + i32((k + 1) * SHAPE_SIDES + j)
			p11 := first + i32((k + 1) * SHAPE_SIDES + j2)
			append(&shapes.triangles, [3]i32{p00, p01, p11}, [3]i32{p00, p11, p10})
			append(&shapes.materials, 0, 0)
		}
	}
}

@(private = "file")
add_box :: proc(frame: domain.Transform, b: domain.Ragdoll_Body, color: [4]f32) {
	axes := [3][3]f32{domain.ragdoll_direction(b.rotation, {1, 0, 0}), domain.ragdoll_direction(b.rotation, {0, 1, 0}), domain.ragdoll_direction(b.rotation, {0, 0, 1})}
	long := 0
	for k in 1 ..< 3 {
		if b.half[k] > b.half[long] {
			long = k
		}
	}
	reach := axes[long] * b.half[long]
	append(&shapes.ends, [2][3]f32{domain.ragdoll_point(frame, b.center - reach), domain.ragdoll_point(frame, b.center + reach)})
	append(&shapes.radii, max(b.half[(long + 1) % 3], b.half[(long + 2) % 3]))
	for face in 0 ..< 6 {
		k := face / 2
		sign: f32 = face % 2 == 0 ? 1 : -1
		n := axes[k] * sign
		u := axes[(k + 1) % 3] * b.half[(k + 1) % 3]
		v := axes[(k + 2) % 3] * b.half[(k + 2) % 3]
		c := b.center + n * b.half[k]
		// Counter-clockwise seen from outside.
		if sign < 0 {
			u = -u
		}
		p0 := add_vertex(frame, c - u - v, n, color)
		p1 := add_vertex(frame, c + u - v, n, color)
		p2 := add_vertex(frame, c + u + v, n, color)
		p3 := add_vertex(frame, c - u + v, n, color)
		append(&shapes.triangles, [3]i32{p0, p1, p2}, [3]i32{p0, p2, p3})
		append(&shapes.materials, 0, 0)
	}
}

@(private = "file")
draw_shapes :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, box: clay.BoundingBox, over_mesh: bool) {
	c := &canvases[1]
	if !mesh_canvas_fit(c, box) {
		return
	}
	shared_raster_start()
	count := len(shapes.positions)
	resize(&shapes.projected, count)
	resize(&shapes.lit, count)
	resize(&shapes.uvs, count)
	light := linalg.normalize(LIGHT_DIRECTION)
	corner := [2]f32{box.x, box.y}
	for p, i in shapes.positions {
		screen, depth := project(rows, origin, scale, view.look, p)
		screen -= corner
		shapes.projected[i] = {screen.x, screen.y, depth}
		n := shapes.normals[i]
		facing := [3]f32{linalg.dot(rows[0], n), linalg.dot(rows[1], n), linalg.dot(rows[2], n)}
		shade := 0.45 + 0.55 * max(0, linalg.dot(facing, light))
		col := shapes.colors[i]
		shapes.lit[i] = {col.r * shade, col.g * shade, col.b * shade, 1}
	}
	materials := [1]raster.Material{{}}
	raster.draw(&raster_pool.pool, c.target, {
		screen    = shapes.projected[:],
		uv        = shapes.uvs[:],
		color     = shapes.lit[:],
		triangles = shapes.triangles[:],
		material  = shapes.materials[:],
		materials = materials[:],
	})
	mesh_canvas_show(c, box, over_mesh ? 0.62 : 1)
}

// Each joint at its place: a dot, its twist or hinge axis, and its limits.
@(private = "file")
draw_joints :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32) {
	s := &app.ragdoll
	r := s.ragdoll
	t := ui.theme
	length := view.height * 0.07
	for j in r.joints {
		parent := posed[r.bodies[j.parent].bone]
		at := domain.ragdoll_point(parent, j.origin)
		frame := linalg.normalize(parent.rotation * j.rotation)
		x := domain.ragdoll_direction(frame, {1, 0, 0})
		y := domain.ragdoll_direction(frame, {0, 1, 0})
		z := domain.ragdoll_direction(frame, {0, 0, 1})
		selected := j.child == s.selected
		color := to_fcolor(selected ? t.focus : (j.kind == .Hinge ? t.warning : t.accent_text))
		width := selected ? max(2, px(2.5)) : max(1.5, px(1.5))
		p0, _ := project(rows, origin, scale, view.look, at)
		STEPS :: 24
		switch j.kind {
		case .Cone:
			swing := j.swing * math.RAD_PER_DEG
			rim := at + z * length * math.cos(swing)
			last: [2]f32
			for k in 0 ..= STEPS {
				a := f32(k) / STEPS * 2 * math.PI
				p, _ := project(rows, origin, scale, view.look, rim + (x * math.cos(a) + y * math.sin(a)) * length * math.sin(swing))
				if k > 0 {
					stroke(last, p, width, color)
				}
				if k % 6 == 0 {
					stroke(p0, p, max(1, px(1)), color)
				}
				last = p
			}
		case .Hinge:
			last: [2]f32
			lo, hi := j.min_angle * math.RAD_PER_DEG, j.max_angle * math.RAD_PER_DEG
			for k in 0 ..= STEPS {
				a := lo + (hi - lo) * f32(k) / STEPS
				p, _ := project(rows, origin, scale, view.look, at + (x * math.cos(a) + y * math.sin(a)) * length)
				if k > 0 {
					stroke(last, p, width, color)
				}
				if k == 0 || k == STEPS {
					stroke(p0, p, max(1, px(1)), color)
				}
				last = p
			}
			axis, _ := project(rows, origin, scale, view.look, at + z * length * 0.6)
			stroke(p0, axis, width, color)
		}
		disc(p0, selected ? px(4) : px(3), color)
	}
}

// Where the selected hitbox's handles are on screen: its middle, its ends
// where they are far enough apart to be told from it, and its side.
@(private = "file")
hitbox_handles :: proc(box: clay.BoundingBox) -> (points: [Ragdoll_Handle][2]f32, shown: [Ragdoll_Handle]bool, ok: bool) {
	s := &app.ragdoll
	at := ragdoll_hitbox()
	if !s.fitted || .Hitboxes not_in s.show || at < 0 || s.ragdoll.hitboxes[at].bone >= len(posed) {
		return
	}
	h := s.ragdoll.hitboxes[at]
	frame := posed[h.bone]
	rows := camera_rows(&s.view, s.camera)
	origin, scale := camera_fit(&s.view, s.camera, box)
	points[.Start], _ = project(rows, origin, scale, s.view.look, domain.ragdoll_point(frame, h.a))
	points[.End], _ = project(rows, origin, scale, s.view.look, domain.ragdoll_point(frame, h.b))
	points[.Middle] = (points[.Start] + points[.End]) / 2
	shown[.Middle] = true
	if h.shape == .Box {
		return points, shown, true
	}
	along := points[.End] - points[.Start]
	length := linalg.length(along)
	shown[.Start] = length > px(28)
	shown[.End] = shown[.Start]
	side := length > 1 ? [2]f32{-along.y, along.x} / length : [2]f32{1, 0}
	points[.Radius] = points[.Middle] + side * max(h.radius * scale, px(16))
	shown[.Radius] = true
	return points, shown, true
}

// Moves, stretches or widens the selected hitbox by the handle under the
// pointer. Whether the pointer is taken.
ragdoll_drag :: proc(box: clay.BoundingBox, over: bool) -> bool {
	s := &app.ragdoll
	session := ragdoll_session()
	points, shown, ok := hitbox_handles(box)
	if !ok || session == nil || s.camera.dragging {
		s.grab = {}
		return false
	}
	h := s.ragdoll.hitboxes[ragdoll_hitbox()]
	if ui.pressed && over {
		near := px(9)
		for p, handle in points {
			if d := linalg.length(ui.pointer - p); shown[handle] && d < near {
				near = d
				s.grab = {handle = handle, press = ui.pointer}
			}
		}
	}
	if s.grab.handle == .None {
		return false
	}
	moved := ui.pointer - s.grab.press
	if !s.grab.moved {
		// A number typed in the inspector may be taken with this very press.
		edit := ragdoll_hitbox_edit(h.key)
		s.grab.edit, s.grab.radius = edit, h.radius / (edit.radius_scale > 0 ? edit.radius_scale : 1)
		if linalg.length(moved) == 0 {
			if !ui.down {
				s.grab = {}
			}
			return true
		}
		if s.changed {
			return true
		}
		s.grab.moved = true
	}
	if linalg.length(moved) > 0 && (ui.down || ui.released) {
		rows := camera_rows(&s.view, s.camera)
		_, scale := camera_fit(&s.view, s.camera, box)
		edit := s.grab.edit
		if s.grab.handle == .Radius {
			side := linalg.normalize(points[.Radius] - points[.Middle])
			before := s.grab.radius * (edit.radius_scale > 0 ? edit.radius_scale : 1)
			factor := (before + linalg.dot(moved, side) / scale) / s.grab.radius
			edit.radius_scale = clamp(math.round(factor * 100) / 100, 0.1, 4)
		} else {
			// From the screen to the posed bone, and from there to the model
			// at rest, which is what the changes are kept in.
			by := (rows[0] * moved.x - rows[1] * moved.y) / scale
			by = domain.ragdoll_direction(linalg.quaternion_inverse(posed[h.bone].rotation), by)
			by = domain.ragdoll_direction(session.rig.world[h.bone].rotation, by)
			steps: [3]f32
			for axis, k in session.axes {
				steps[k] = math.round(linalg.dot(axis, by) * session.unit_meters * 1000) / 10
			}
			if s.grab.handle != .End {
				edit.start += steps
			}
			if s.grab.handle != .Start {
				edit.end += steps
			}
		}
		ragdoll_hitbox_set(h, edit)
	}
	if !ui.down {
		s.grab = {}
	}
	return true
}

// The body or hitbox nearest the pointer on screen, within a few pixels of its
// shape; -1 for none.
ragdoll_pick :: proc(box: clay.BoundingBox) -> int {
	s := &app.ragdoll
	view := &s.view
	if !s.fitted || len(shapes.ends) == 0 {
		return -1
	}
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	best, best_d := -1, max(f32)
	for ends, i in shapes.ends {
		a, depth_a := project(rows, origin, scale, view.look, ends[0])
		b, depth_b := project(rows, origin, scale, view.look, ends[1])
		ab := b - a
		l2 := linalg.dot(ab, ab)
		u := l2 > 0 ? clamp(linalg.dot(ui.pointer - a, ab) / l2, 0, 1) : 0
		d := linalg.length(ui.pointer - (a + u * ab)) - shapes.radii[i] * scale
		// Nearer the camera wins a tie.
		d -= (depth_a + depth_b) * 0.5 * scale * 0.001
		if d < best_d {
			best, best_d = i, d
		}
	}
	if best < 0 || best_d > px(6) {
		return -1
	}
	return best
}

// Reset the shapes' memory when the window closes.
ragdoll_preview_free :: proc() {
	delete(shapes.positions)
	delete(shapes.normals)
	delete(shapes.colors)
	delete(shapes.triangles)
	delete(shapes.materials)
	delete(shapes.projected)
	delete(shapes.lit)
	delete(shapes.uvs)
	delete(shapes.ends)
	delete(shapes.radii)
	delete(posed)
	shapes = {}
	posed = {}
	ragdoll_preview_release()
}

