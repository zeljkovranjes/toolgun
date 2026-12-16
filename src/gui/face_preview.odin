package main

import "core:math/linalg"
import "core:mem/virtual"

import sdl "vendor:sdl3"

import "../domain"
import "../usecases"
import clay "../vendor/clay"
import "raster"

// Face shapes' previews: each head textured (the retargeter's software
// rasterizer), framed on its face as the fit found it, posed by the shape
// sliders (the source by its own shapes, the target by the carried ones),
// with its markers: found ones in the warning colour, ones placed by hand in
// the accent colour, the selected one ringed.

Face_Draw :: struct {
	side: int,
}

@(private = "file")
Face_Canvas :: struct {
	shown:   Studio_Key,
	tris:    int,
	target:  raster.Target,
	texture: ^sdl.Texture,
	width:   int,
	height:  int,
}

@(private = "file")
preview: struct {
	views:    [2]Rig_View,
	sources:  [2]usecases.Retarget_Source,
	// The head each view was built from, and the fit its pose is from.
	built:    [2]^Job,
	posed:    [2]^Job,
	valid:    [2]bool,
	stale:    bool,
	canvases: [2]Face_Canvas,
	// Per view vertex, the head's welded skin point it is (-1: none), for
	// placing a marker.
	skin:     [2][]i32,
	// As last drawn: the markers on screen, for picking.
	markers:  [2][domain.Face_Landmark][2]f32,
	shown:    [2][domain.Face_Landmark]bool,
	drawn:    [2]bool,
}

face_preview_invalidate :: proc(side: int) {
	preview.canvases[side].shown = {}
}

face_preview_reset :: proc() {
	preview.stale = true
}

// The sliders changed: both heads are posed again on the next draw.
face_preview_pose :: proc() {
	preview.valid = {}
	windows[.Face].again = true
}

// The head of a side as the fit read it (nil before a fit).
@(private = "file")
face_head_of :: proc(side: int) -> ^domain.Face_Head {
	result := face_result()
	if result == nil {
		return nil
	}
	return side == FACE_SOURCE ? &result.transfer.source : &result.transfer.target
}

@(private = "file")
face_view_build :: proc(side: int, file: ^usecases.Face_File) {
	s := &app.face
	view := &preview.views[side]
	preview.sources[side] = file.source
	view_build(view, &preview.sources[side])
	view_frame(view, &preview.sources[side], {})
	preview.built[side] = s.opened[side]
	preview.valid[side] = false
	preview.skin[side] = nil
}

// Rest positions plus each shape's deltas by its slider's weight.
@(private = "file")
face_view_pose :: proc(side: int, file: ^usecases.Face_File) {
	s := &app.face
	view := &preview.views[side]
	copy(view.positions, view.rest_positions)
	copy(view.normals, view.rest_normals)
	preview.posed[side] = s.ran
	result := face_result()
	if result == nil || view.stand_in {
		return
	}
	base := 0
	for mesh, m in view.meshes {
		count := len(mesh.positions)
		for w, i in s.weights {
			if w == 0 {
				continue
			}
			if side == FACE_TARGET {
				sh := result.transfer.shapes[i]
				if m < len(sh.deltas) && sh.deltas[m] != nil {
					for d, v in sh.deltas[m] {
						view.positions[base + v] += d * w
					}
					if sh.normal_deltas[m] != nil {
						for d, v in sh.normal_deltas[m] {
							view.normals[base + v] += d * w
						}
					}
				}
			} else if i < len(file.shapes) {
				sh := file.shapes[i]
				if m < len(sh.deltas) && sh.deltas[m] != nil {
					for d, v in sh.deltas[m] {
						view.positions[base + v] += d * w
					}
				}
			}
		}
		base += count
	}
	for &n in view.normals {
		n = linalg.normalize0(n)
	}
	view.pose_version += 1
}

// Each view vertex's welded skin point of the head, once fitted.
@(private = "file")
face_view_skin :: proc(side: int) {
	view := &preview.views[side]
	head := face_head_of(side)
	if head == nil || view.stand_in {
		return
	}
	skin := make([]i32, len(view.positions), virtual.arena_allocator(&view.arena))
	base := 0
	for mesh, m in view.meshes {
		for v in 0 ..< len(mesh.positions) {
			skin[base + v] = -1
			if m < len(head.point_of) && v < len(head.point_of[m]) {
				if p := head.point_of[m][v]; p >= 0 && head.part[p] == .Skin && head.in_head[p] {
					skin[base + v] = p
				}
			}
		}
		base += len(mesh.positions)
	}
	preview.skin[side] = skin
}

// The camera's frame on the face: up and the way it looks, from the fit.
@(private = "file")
face_frame_view :: proc(side: int, view: ^Rig_View) {
	head := face_head_of(side)
	if head == nil {
		return
	}
	back := linalg.transpose(head.rotation)
	view.up = back * [3]f32{0, 1, 0}
	view.forward = back * [3]f32{0, 0, 1}
	view.left = linalg.normalize0(linalg.cross(view.up, view.forward))
}

face_draw :: proc(box: clay.BoundingBox, d: Face_Draw) {
	s := &app.face
	side := d.side
	preview.drawn[side] = false
	if box.width <= 0 || box.height <= 0 {
		return
	}
	file := face_file(side)
	if file == nil {
		return
	}
	view := &preview.views[side]
	if preview.built[side] != s.opened[side] {
		face_view_build(side, file)
	}
	if preview.stale {
		preview.stale = false
		preview.valid = {}
		preview.skin = {}
	}
	if preview.posed[side] != s.ran || !preview.valid[side] {
		face_view_pose(side, file)
		preview.valid[side] = true
		preview.canvases[side].shown = {}
	}
	if preview.skin[side] == nil {
		face_view_skin(side)
	}
	face_frame_view(side, view)
	rows := camera_rows(view, s.camera)
	// Framed on the head's face, or on the whole model before a fit.
	center := view.center
	corners: [8][3]f32
	if head := face_head_of(side); head != nil {
		back := linalg.transpose(head.rotation)
		for i in 0 ..< 8 {
			c := [3]f32{i & 1 == 0 ? head.low.x : head.high.x, i & 2 == 0 ? head.low.y : head.high.y, i & 4 == 0 ? head.low.z : head.high.z}
			corners[i] = back * c
		}
		center = back * ((head.low + head.high) * 0.5)
	} else {
		for i in 0 ..< 8 {
			corners[i] = view.center + view.left * (i & 1 == 0 ? -view.half.x : view.half.x) + view.forward * (i & 2 == 0 ? -view.half.y : view.half.y) + view.up * (i & 4 == 0 ? -0.5 : 0.5) * view.height
		}
	}
	lo := [2]f32{max(f32), max(f32)}
	hi := -lo
	for c in corners {
		q := c - center
		p := [2]f32{linalg.dot(rows[0], q), linalg.dot(rows[1], q)}
		lo, hi = linalg.min(lo, p), linalg.max(hi, p)
	}
	size := linalg.max(hi - lo, [2]f32{1e-6, 1e-6})
	scale := min(box.width * 0.8 / size.x, box.height * 0.8 / size.y) * s.camera.zoom
	mid := (lo + hi) * 0.5
	origin := [2]f32{box.x + box.width / 2 - mid.x * scale, box.y + box.height / 2 + mid.y * scale}
	view.look = center
	face_draw_mesh(side, view, rows, origin, scale, box)
	face_draw_markers(side, rows, origin, scale, center)
	studio_axes(box, rows)
	studio_mesh_stats(box, preview.canvases[side].tris)
	preview.drawn[side] = true
}

@(private = "file")
face_canvas_fit :: proc(c: ^Face_Canvas, box: clay.BoundingBox) -> bool {
	width, height := int(box.width + 0.999), int(box.height + 0.999)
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

// The head, textured and lit as the retargeter lights a model.
@(private = "file")
face_draw_mesh :: proc(side: int, view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, box: clay.BoundingBox) {
	c := &preview.canvases[side]
	if !face_canvas_fit(c, box) {
		return
	}
	key := studio_key(view, rows, origin, scale, box)
	if key == c.shown {
		destination := sdl.FRect{box.x, box.y, f32(c.width), f32(c.height)}
		_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &destination)
		return
	}
	c.shown = key
	if !raster_pool.started {
		raster.pool_init(&raster_pool.pool)
		raster_pool.started = true
	}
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
	triangles, triangle_material := face_shown_triangles(side, view)
	c.tris = len(triangles)
	raster.draw(&raster_pool.pool, c.target, {
		screen    = view.projected,
		uv        = view.uvs,
		color     = view.lit,
		triangles = triangles,
		material  = triangle_material,
		materials = view.materials,
	})
	_ = sdl.UpdateTexture(c.texture, nil, raw_data(c.target.color), i32(c.width * 4))
	_ = sdl.SetTextureAlphaModFloat(c.texture, 1)
	_ = sdl.SetTextureColorModFloat(c.texture, 1, 1, 1)
	destination := sdl.FRect{box.x, box.y, f32(c.width), f32(c.height)}
	_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &destination)
}

// The view's triangles less those of the parts hidden in the preview.
@(private = "file")
face_shown_triangles :: proc(side: int, view: ^Rig_View) -> ([][3]i32, []u16) {
	head := face_head_of(side)
	if head == nil || len(app.face.hidden[side]) == 0 || view.stand_in {
		return view.triangles, view.triangle_material
	}
	hide := make([]bool, len(head.components), context.temp_allocator)
	any := false
	for _, i in head.components {
		hide[i] = face_part_hidden(side, face_part_key(i))
		any ||= hide[i]
	}
	if !any {
		return view.triangles, view.triangle_material
	}
	gone := make([]bool, len(view.positions), context.temp_allocator)
	base := 0
	for mesh, m in view.meshes {
		if m < len(head.point_of) {
			for p, v in head.point_of[m] {
				if p >= 0 && v < len(mesh.positions) {
					k := head.component[p]
					gone[base + v] = k >= 0 && hide[k]
				}
			}
		}
		base += len(mesh.positions)
	}
	triangles := make([dynamic][3]i32, 0, len(view.triangles), context.temp_allocator)
	materials := make([dynamic]u16, 0, len(view.triangles), context.temp_allocator)
	for t, i in view.triangles {
		if gone[t[0]] || gone[t[1]] || gone[t[2]] {
			continue
		}
		append(&triangles, t)
		append(&materials, view.triangle_material[i])
	}
	return triangles[:], materials[:]
}

// The markers: a dot each (found: warning colour; by hand: accent), the
// selected one ringed.
@(private = "file")
face_draw_markers :: proc(side: int, rows: [3][3]f32, origin: [2]f32, scale: f32, center: [3]f32) {
	s := &app.face
	t := ui.theme
	preview.shown[side] = {}
	head := face_head_of(side)
	markers, ok := face_markers_of(side)
	if head == nil || !ok {
		return
	}
	back := linalg.transpose(head.rotation)
	r := px(5)
	for m, l in markers {
		if !m.found {
			continue
		}
		screen, _ := project(rows, origin, scale, center, back * m.position)
		preview.markers[side][l] = screen
		preview.shown[side][l] = true
		color := m.manual ? t.accent : t.warning
		disc(screen, r + px(1.5), to_fcolor(t.background))
		disc(screen, r, to_fcolor(color))
		if s.marker == int(l) {
			ring(screen, r + px(5), px(2), to_fcolor(t.focus))
		}
	}
}

// The marker under the pointer on a side's preview (-1: none).
face_marker_hovered :: proc(side: int) -> int {
	if !preview.drawn[side] {
		return -1
	}
	best, best_d := -1, px(10) * px(10)
	for at, l in preview.markers[side] {
		if !preview.shown[side][l] {
			continue
		}
		if d := linalg.length2(at - ui.pointer); d < best_d {
			best, best_d = int(l), d
		}
	}
	return best
}

// The head's skin point under the pointer (the nearest to the viewer of
// those drawn within a few pixels of it), in the head's canonical frame.
face_preview_pick :: proc(side: int, pointer: [2]f32) -> (position: [3]f32, ok: bool) {
	head := face_head_of(side)
	skin := preview.skin[side]
	if head == nil || skin == nil || !preview.drawn[side] {
		return
	}
	view := &preview.views[side]
	box := clay.GetElementData(clay.ID("face-canvas", u32(side))).boundingBox
	local := pointer - [2]f32{box.x, box.y}
	reach := px(8) * px(8)
	best, best_depth := i32(-1), f32(-max(f32))
	for p, i in view.projected {
		if skin[i] < 0 {
			continue
		}
		if linalg.length2(p.xy - local) <= reach && p.z > best_depth {
			best, best_depth = skin[i], p.z
		}
	}
	if best < 0 {
		return
	}
	return head.points[best], true
}

face_preview_free :: proc() {
	for &c in preview.canvases {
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
	preview = {}
}
