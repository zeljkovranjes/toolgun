package main

import "core:math"
import "core:math/linalg"
import "core:mem/virtual"

import sdl "vendor:sdl3"

import "../domain"
import "../usecases"
import clay "../vendor/clay"

// Gibs' preview: the pieces as they will be written, put together,
// spread apart by the Explode slider, or falling. The fall is a simple one:
// gravity, a floor the pieces bounce and slide on, and s&box's own fade; they
// pass through each other.

Gibs_Draw :: struct {}

Gibs_Show :: enum {
	// Textured, as it will look.
	Model,
	// Each piece in a colour of its own.
	Pieces,
	// The inside faces alone.
	Inside,
}

GIBS_SHOW_NAMES := [?]string{"Model", "Pieces", "Inside"}

@(private = "file")
canvas: Mesh_Canvas

@(private = "file")
Body :: struct {
	first, count: int,
	centre:       [3]f32,
	// Points the floor is met with, about the centre.
	hull:         [][3]f32,
	reach:        f32,
	at, speed:    [3]f32,
	turn:         quaternion128,
	spin:         [3]f32,
	asleep:       bool,
	// Seconds until it starts to fade.
	fade:         f32,
	alpha:        f32,
}

@(private = "file")
preview: struct {
	arena:     virtual.Arena,
	view:      Rig_View,
	source:    usecases.Retarget_Source,
	bodies:    []Body,
	piece_of:  []i32,
	tri_piece: []i32,
	// The triangles and looks as the pieces have them, picked from by what
	// is shown.
	triangles: [][3]i32,
	materials: []u16,
	inside:    []bool,
	tints:     [][4]f32,
	of:        ^Job,
	stale:     bool,
	// What the view's vertices hold.
	explode:   f32,
	show:      Gibs_Show,
	selected:  int,
	part:      int,
	time:      f32,
	posed:     bool,
	shown:     [][3]i32,
	shown_material: []u16,
	// The last frame's camera, for picking.
	rows:      [3][3]f32,
	origin:    [2]f32,
	scale:     f32,
}

gibs_preview_reset :: proc() {
	preview.stale = true
}

@(private = "file")
build :: proc() {
	s := &app.gibs
	session := gibs_session()
	preview.stale, preview.of, preview.posed = false, s.built, false
	preview.bodies = nil
	canvas.shown = {}
	virtual.arena_free_all(&preview.arena)
	if session == nil {
		return
	}
	context.allocator = virtual.arena_allocator(&preview.arena)
	src := &preview.source
	src^ = session.source
	src.skeleton = {
		up_axis = .Z,
	}
	result := gibs_result()
	if result == nil {
		meshes := make([]domain.Mesh, len(session.whole))
		for m, i in session.whole {
			meshes[i] = m
			meshes[i].positions = make([][3]f32, len(m.positions))
			for p, k in m.positions {
				meshes[i].positions[k] = p * session.inches
			}
		}
		src.meshes = meshes
	} else {
		meshes := make([]domain.Mesh, len(result.cut.pieces))
		for p, i in result.cut.pieces {
			meshes[i] = usecases.gibs_piece_mesh(session^, result^, i, p, context.allocator)
		}
		src.meshes = meshes
		src.materials, src.images = s.built.gibs.materials, s.built.gibs.images
	}
	view := &preview.view
	view_build(view, src)
	view_frame(view, src, {})
	view.look = view.center
	preview.triangles, preview.materials = view.triangles, view.triangle_material
	preview.inside = make([]bool, len(view.triangles))
	preview.tri_piece = make([]i32, len(view.triangles))
	preview.piece_of = make([]i32, len(view.positions))
	preview.shown = make([][3]i32, len(view.triangles))
	preview.shown_material = make([]u16, len(view.triangles))
	preview.tints = make([][4]f32, len(view.tints))
	copy(preview.tints, view.tints)
	if result == nil {
		return
	}
	// The rasterizer's materials twice: as they are, and blended for a piece
	// fading out; then a plain one of each for the colours.
	plain := len(view.materials)
	materials := make(type_of(view.materials), plain * 2 + 2)
	copy(materials, view.materials)
	copy(materials[plain:], view.materials)
	for &m in materials[plain:][:plain] {
		m.blend = .Blend
	}
	materials[plain * 2 + 1].blend = .Blend
	view.materials = materials
	preview.bodies = make([]Body, len(result.cut.pieces))
	base := 0
	own := len(session.source.materials)
	for p, i in result.cut.pieces {
		b := &preview.bodies[i]
		b.first, b.count = base, len(p.mesh.positions)
		b.centre = (p.lo + p.hi) / 2
		hull := make([dynamic][3]f32)
		for shape in result.bodies[i].shapes {
			if shape.kind == .Hull {
				for q in shape.points {
					append(&hull, q - b.centre)
				}
				continue
			}
			for k in 0 ..< 8 {
				d := shape.dimensions * 0.5
				append(&hull, shape.origin + shape.axes * [3]f32{k & 1 == 0 ? -d.x : d.x, k & 2 == 0 ? -d.y : d.y, k & 4 == 0 ? -d.z : d.z} - b.centre)
			}
		}
		b.hull = hull[:]
		for q in b.hull {
			b.reach = max(b.reach, linalg.length(q))
		}
		b.reach = max(b.reach, 0.05)
		for &x in preview.piece_of[base:][:b.count] {
			x = i32(i)
		}
		base += b.count
	}
	for t, i in preview.triangles {
		preview.tri_piece[i] = preview.piece_of[t[0]]
		preview.inside[i] = int(preview.materials[i]) >= own && int(preview.materials[i]) < plain - 1
	}
	rest()
}

// Every piece back where the model has it.
@(private = "file")
rest :: proc() {
	for &b in preview.bodies {
		b.at, b.speed, b.spin = {}, {}, {}
		b.turn, b.alpha, b.asleep, b.fade = 1, 1, false, 0
	}
	preview.time, preview.posed = 0, false
}

// s&box's gravity, inches a second a second.
@(private = "file")
GRAVITY :: f32(850)

gibs_smash :: proc() {
	s := &app.gibs
	result := gibs_result()
	if preview.stale || preview.of != s.built {
		build()
	}
	if result == nil || len(preview.bodies) == 0 {
		return
	}
	rest()
	size := result.cut.diagonal
	seed := u32(s.settings.cut.seed) * 2654435761 + 1
	random :: proc(seed: ^u32) -> f32 {
		seed^ ~= seed^ << 13
		seed^ ~= seed^ >> 17
		seed^ ~= seed^ << 5
		return f32(seed^ >> 8) / f32(1 << 24)
	}
	for &b in preview.bodies {
		// Pushed off the point it was hit at, the nearer the harder.
		away := b.centre - result.cut.impact
		far := linalg.length(away)
		push := (40 + 0.9 * size) / (1 + 3 * far / max(size, 1))
		b.speed = linalg.normalize0(away) * push + {0, 0, 0.25 * push}
		for &x in b.spin {
			x = (random(&seed) - 0.5) * push / max(b.reach, 2) * 1.5
		}
		b.fade = s.settings.fade + 2 * random(&seed)
	}
	s.explode = 0
	s.smashing = true
	s.smashed_at = sdl.GetTicks()
	windows[.Gibs].again = true
}

gibs_unsmash :: proc() {
	s := &app.gibs
	s.smashing = false
	rest()
	windows[.Gibs].again = true
}

// Whether the fall still moves something.
gibs_moving :: proc() -> bool {
	if !app.gibs.smashing {
		return false
	}
	for b in preview.bodies {
		if b.alpha > 0 && (!b.asleep || app.gibs.settings.fade > 0) {
			return true
		}
	}
	return false
}

@(private = "file")
step :: proc(dt: f32) {
	ground := linalg.dot(preview.view.center, [3]f32{0, 0, 1}) + preview.view.ground
	fades := app.gibs.settings.fade > 0
	preview.time += dt
	for &b in preview.bodies {
		if fades && preview.time > b.fade {
			// The engine takes a second to fade a piece out.
			b.alpha = max(0, 1 - (preview.time - b.fade))
		}
		if b.asleep || b.alpha <= 0 {
			continue
		}
		b.speed.z -= GRAVITY * dt
		b.at += b.speed * dt
		if spin := linalg.length(b.spin); spin > 1e-4 {
			b.turn = linalg.normalize(linalg.quaternion_angle_axis_f32(spin * dt, b.spin / spin) * b.turn)
		}
		// Each point under the floor pushes back where it is.
		inertia := 0.3 * b.reach * b.reach
		deepest: f32
		touching := 0
		for q in b.hull {
			r := linalg.quaternion_mul_vector3(b.turn, q)
			under := ground - (b.centre.z + b.at.z + r.z)
			if under <= 0 {
				continue
			}
			touching += 1
			deepest = max(deepest, under)
			v := b.speed + linalg.cross(b.spin, r)
			if v.z >= 0 {
				continue
			}
			arm := linalg.cross(r, [3]f32{0, 0, 1})
			bounce: f32 = v.z < -60 ? 0.25 : 0
			push := -(1 + bounce) * v.z / (1 + linalg.dot(arm, arm) / inertia)
			slide := [3]f32{v.x, v.y, 0}
			drag := linalg.length(slide)
			grip := drag > 1e-3 ? -slide / drag * min(0.6 * push, drag * 0.4) : [3]f32{}
			hit := [3]f32{grip.x, grip.y, push}
			b.speed += hit
			b.spin += linalg.cross(r, hit) / inertia
		}
		b.at.z += deepest
		if touching > 0 {
			b.spin *= 1 - 2.5 * dt
			if linalg.length(b.speed) < 6 && linalg.length(b.spin) * b.reach < 6 && touching > 2 {
				b.asleep = true
			}
		}
	}
	preview.posed = false
}

// Moves the fall on to now; reports whether it goes on.
gibs_step :: proc() {
	s := &app.gibs
	if !s.smashing || preview.bodies == nil {
		return
	}
	now := f32(sdl.GetTicks() - s.smashed_at) / 1000
	if s.fall_to > 0 {
		now = s.fall_to
	}
	// A window hidden for long is caught up with over a few frames.
	now = min(now, preview.time + (s.fall_to > 0 ? now : 0.25))
	for preview.time + 1.0 / 240 <= now {
		step(1.0 / 240)
	}
	if gibs_moving() && s.fall_to == 0 {
		windows[.Gibs].again = true
	}
}

// Colours the pieces take in turn, far apart in hue.
gibs_color :: proc(index: int) -> [4]f32 {
	hue := math.mod(f32(index) * 0.61803398875 + 0.08, 1) * 6
	light: f32 = index % 3 == 0 ? 0.85 : index % 3 == 1 ? 0.62 : 0.45
	x := 1 - abs(math.mod(hue, 2) - 1)
	c: [3]f32
	switch int(hue) {
	case 0:
		c = {1, x, 0}
	case 1:
		c = {x, 1, 0}
	case 2:
		c = {0, 1, x}
	case 3:
		c = {0, x, 1}
	case 4:
		c = {x, 0, 1}
	case:
		c = {1, 0, x}
	}
	c = (c * 0.75 + 0.25) * light
	return {c.r, c.g, c.b, 1}
}

// Where the slider puts a piece: away from the middle, as far again as the
// model is wide at the end of it.
@(private = "file")
spread :: proc(b: Body, explode: f32) -> [3]f32 {
	return (b.centre - preview.view.center) * explode * 1.6
}

// The vertices, colours and triangles for what is shown now.
@(private = "file")
pose :: proc() {
	s := &app.gibs
	view := &preview.view
	if preview.posed && preview.explode == s.explode && preview.show == s.show && preview.selected == s.selected && preview.part == s.part {
		return
	}
	preview.posed, preview.explode, preview.show = true, s.explode, s.show
	preview.selected, preview.part = s.selected, s.part
	result := gibs_result()
	view.pose_version += 1
	plain := len(view.materials) / 2 - 1
	for b, i in preview.bodies {
		offset := s.smashing ? b.at : spread(b, s.explode)
		still := b.turn == 1
		dim: f32 = s.selected >= 0 && s.selected != i || s.part >= 0 && result.cut.pieces[i].section != s.part ? 0.22 : 1
		color := gibs_color(i)
		for v in b.first ..< b.first + b.count {
			p := view.rest_positions[v]
			if still {
				view.positions[v], view.normals[v] = p + offset, view.rest_normals[v]
			} else {
				view.positions[v] = linalg.quaternion_mul_vector3(b.turn, p - b.centre) + b.centre + offset
				view.normals[v] = linalg.quaternion_mul_vector3(b.turn, view.rest_normals[v])
			}
			tint := s.show == .Pieces ? color : preview.tints[v]
			if tint.r < 0 {
				tint = {0.6, 0.6, 0.6, 1}
			}
			tint.rgb *= dim
			tint.a *= b.alpha
			view.tints[v] = tint
		}
	}
	count := 0
	for t, i in preview.triangles {
		b := preview.bodies[preview.tri_piece[i]]
		if b.alpha <= 0 || s.show == .Inside && !preview.inside[i] {
			continue
		}
		preview.shown[count] = t
		m := s.show == .Pieces ? plain * 2 : int(preview.materials[i])
		if b.alpha < 1 {
			m += s.show == .Pieces ? 1 : plain
		}
		preview.shown_material[count] = u16(m)
		count += 1
	}
	view.triangles, view.triangle_material = preview.shown[:count], preview.shown_material[:count]
}

gibs_draw :: proc(box: clay.BoundingBox) {
	s := &app.gibs
	if box.width <= 0 || box.height <= 0 {
		return
	}
	if preview.stale || preview.of != s.built {
		build()
	}
	view := &preview.view
	if view.source == nil || len(view.positions) == 0 {
		return
	}
	gibs_step()
	if len(preview.bodies) > 0 {
		pose()
	}
	rows := camera_rows(view, s.camera)
	// Room for the pieces as they spread.
	lo := [2]f32{max(f32), max(f32)}
	hi := -lo
	grown := 1 + 1.6 * s.explode
	for i in 0 ..< 8 {
		d := view.left * (i & 1 == 0 ? -view.half.x : view.half.x) + view.forward * (i & 2 == 0 ? -view.half.y : view.half.y) + view.up * (i & 4 == 0 ? -0.5 : 0.5) * view.height
		p := [2]f32{linalg.dot(rows[0], d), linalg.dot(rows[1], d)} * grown
		lo, hi = linalg.min(lo, p), linalg.max(hi, p)
	}
	size := linalg.max(hi - lo, [2]f32{1e-3, 1e-3})
	fill: f32 = s.smashing ? 0.5 : 0.72
	scale := min(box.width * fill / size.x, box.height * fill / size.y) * s.camera.zoom
	origin := [2]f32{box.x + box.width / 2, box.y + box.height / 2}
	preview.rows, preview.origin, preview.scale = rows, origin, scale
	draw_floor(view, rows, origin, scale, to_fcolor(ui.theme.floor))
	mesh_canvas_model(&canvas, view, rows, origin, scale, box)
	if result := gibs_result(); result != nil && !s.smashing && s.explode == 0 {
		gibs_draw_cuts({rows, origin, scale, view.look})
	}
	if result := gibs_result(); result != nil && !result.character && !s.smashing && s.explode == 0 && s.mode != .Slice {
		// Where it is hit.
		at, _ := project(rows, origin, scale, view.look, result.cut.impact)
		_, set := s.settings.cut.impact.?
		color := to_fcolor(set ? ui.theme.accent : ui.theme.text_muted)
		dark := sdl.FColor{0, 0, 0, 0.55}
		ring(at, px(7), px(3.5), dark)
		ring(at, px(7), px(1.5), color)
		for k in 0 ..< 4 {
			d := [2]f32{k < 2 ? (k == 0 ? -1 : 1) : 0, k < 2 ? 0 : (k == 2 ? -1 : 1)}
			stroke(at + d * px(5), at + d * px(11), px(3), dark)
			stroke(at + d * px(5), at + d * px(11), px(1.5), color)
		}
	}
	studio_axes(box, rows)
	studio_mesh_stats(box, len(view.triangles))
}

// The last frame's view, for what is drawn and grabbed over it.
gibs_view :: proc() -> Gibs_View {
	return {preview.rows, preview.origin, preview.scale, preview.view.look}
}

// The piece under the pointer and the place on the model it covers; with a
// part, that part's alone, whatever is before it.
gibs_pick :: proc(at: [2]f32, part := -1) -> (piece: int, point: [3]f32, found: bool) {
	view := &preview.view
	if len(preview.bodies) == 0 || preview.scale <= 0 || preview.stale || preview.of != app.gibs.built {
		return
	}
	pieces := gibs_result().cut.pieces
	near := -max(f32)
	flat :: proc(p: [3]f32) -> (q: [2]f32, depth: f32) {
		return project(preview.rows, preview.origin, preview.scale, preview.view.look, p)
	}
	for t in view.triangles {
		if part >= 0 && pieces[preview.piece_of[t[0]]].section != part {
			continue
		}
		a, da := flat(view.positions[t[0]])
		b, db := flat(view.positions[t[1]])
		c, dc := flat(view.positions[t[2]])
		area := (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x)
		if abs(area) < 1e-6 {
			continue
		}
		u := ((b.x - at.x) * (c.y - at.y) - (b.y - at.y) * (c.x - at.x)) / area
		v := ((c.x - at.x) * (a.y - at.y) - (c.y - at.y) * (a.x - at.x)) / area
		w := 1 - u - v
		if u < 0 || v < 0 || w < 0 {
			continue
		}
		if depth := u * da + v * db + w * dc; depth > near {
			near, found = depth, true
			piece = int(preview.piece_of[t[0]])
			point = view.rest_positions[t[0]] * u + view.rest_positions[t[1]] * v + view.rest_positions[t[2]] * w
		}
	}
	return
}

gibs_preview_free :: proc() {
	mesh_canvas_release(&canvas)
	virtual.arena_destroy(&preview.view.arena)
	virtual.arena_destroy(&preview.arena)
	preview = {}
}
