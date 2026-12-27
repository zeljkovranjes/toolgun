package main

import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:strconv"

import sdl "vendor:sdl3"

import "../domain/hold"
import "../domain/weapon"
import clay "../vendor/clay"
import "raster"

// Hold item's 3D view: the character in its clothes with the item, turned by
// dragging, and a handle on what is adjusted.

Hold_View_Draw :: struct {}

@(private = "file")
Hold_Drag :: enum {
	None,
	Orbit,
	Move,
	Turn,
}

@(private = "file")
hv: struct {
	yaw, pitch, zoom: f32,
	// 0 moves, 1 turns.
	mode:       int,
	drag:       Hold_Drag,
	axis:       int,
	point:      weapon.Vec3,
	last:       [2]f32,
	arena:      virtual.Arena,
	// The motion and the shape the meshes below are made for.
	built_for:  ^Job,
	models:     []Rig_View,
	bones_of:   [][]int,
	shape_arena: virtual.Arena,
	shape_for:  ^Job,
	textures:   []raster.Texture,
	materials:  []raster.Material,
	texture:    ^sdl.Texture,
	target:     raster.Target,
}

@(private = "file")
HANDLE :: f32(5)
@(private = "file")
RING :: f32(3.5)
@(private = "file")
STEPS :: 40

hold_view_reset :: proc() {
	hv.yaw, hv.pitch, hv.zoom = math.to_radians(f32(-30)), math.to_radians(f32(8)), 1
}

hold_view_release :: proc() {
	if hv.texture != nil {
		sdl.DestroyTexture(hv.texture)
	}
	for &view in hv.models {
		virtual.arena_destroy(&view.arena)
	}
	virtual.arena_destroy(&hv.arena)
	virtual.arena_destroy(&hv.shape_arena)
	hv = {}
}

@(private = "file")
hold_view_build :: proc() {
	s := &app.hold
	if hv.built_for != s.shown {
		hv.built_for = s.shown
		for &view in hv.models {
			virtual.arena_destroy(&view.arena)
		}
		hv.models, hv.bones_of = nil, nil
		virtual.arena_free_all(&hv.arena)
		if session := hold_session(); session != nil {
			allocator := virtual.arena_allocator(&hv.arena)
			sources := s.shown.hold.models
			hv.models = make([]Rig_View, len(sources), allocator)
			hv.bones_of = make([][]int, len(sources), allocator)
			for &source, k in sources {
				view_build(&hv.models[k], &source)
				hv.bones_of[k] = make([]int, len(source.skeleton.bones), allocator)
				for b, i in source.skeleton.bones {
					hv.bones_of[k][i] = session.motion.skeleton.index[b.name] or_else -1
				}
			}
		}
	}
	if hv.shape_for != s.shape {
		hv.shape_for = s.shape
		hv.textures, hv.materials = nil, nil
		virtual.arena_free_all(&hv.shape_arena)
		if s.shape != nil && s.shape.ok {
			allocator := virtual.arena_allocator(&hv.shape_arena)
			images := s.shape.hold.images
			hv.textures = make([]raster.Texture, len(images), allocator)
			hv.materials = make([]raster.Material, len(images) + 1, allocator)
			for image, k in images {
				hv.materials[k].two_sided = true
				if image.width > 0 {
					hv.textures[k] = raster.texture_make(image.pixels, image.width, image.height, allocator)
					if len(hv.textures[k].levels) > 0 {
						hv.materials[k].texture = &hv.textures[k]
					}
				}
			}
			hv.materials[len(images)].two_sided = true
		}
	}
}

// The character's bones in the shown frame, with the item once it is fitted.
@(private = "file")
hold_world :: proc() -> []weapon.XForm {
	session, result := hold_session(), hold_result()
	if session == nil {
		return nil
	}
	motion := result != nil ? &result.motion : &session.motion
	n := len(motion.skeleton.bones)
	i := hold_frame_shown()
	return weapon.pose_world_alloc(motion.skeleton^, motion.locals[i * n:][:n])
}

@(private = "file")
hold_camera :: proc(box: clay.BoundingBox, world: []weapon.XForm) -> (c: Camera3, ok: bool) {
	session := hold_session()
	if session == nil || len(world) == 0 || box.width <= 1 || box.height <= 1 {
		return
	}
	right, left := &session.rig.right, &session.rig.left
	chest := (world[right.upper_arm].pos + world[left.upper_arm].pos) / 2
	target := chest + {0, 0, -9 / hv.zoom}
	dir := [3]f32{math.cos(hv.pitch) * math.cos(hv.yaw), math.cos(hv.pitch) * math.sin(hv.yaw), math.sin(hv.pitch)}
	c.pos = target + dir * 125 / hv.zoom
	c.fwd = linalg.normalize(target - c.pos)
	c.left = linalg.normalize(linalg.cross([3]f32{0, 0, 1}, c.fwd))
	c.up = linalg.cross(c.fwd, c.left)
	c.frame = box
	c.focal = box.height / 2 / math.tan(math.to_radians(f32(40)) / 2)
	c.center = {box.x + box.width / 2, box.y + box.height / 2}
	return c, true
}

// Where the handle stands, along the item's axes.
@(private = "file")
hold_handle :: proc(world: []weapon.XForm) -> (x: weapon.XForm, ok: bool) {
	session, result := hold_session(), hold_result()
	if session == nil || result == nil || len(world) == 0 {
		return
	}
	x = result.item[hold_frame_shown()]
	switch Hold_Part(app.hold.part) {
	case .Item:
	case .Left:
		x.pos = weapon.transform_point(world[session.rig.left.hand], session.rig.left.palm_center)
	case .Right:
		x.pos = weapon.transform_point(world[session.rig.right.hand], session.rig.right.palm_center)
	}
	return x, true
}

@(private = "file")
handle_unit :: proc(axis: int) -> (unit: weapon.Vec3) {
	unit[axis] = 1
	return
}

@(private = "file")
handle_arrow :: proc(c: Camera3, x: weapon.XForm, axis: int) -> (from, to: [2]f32, ok: bool) {
	a, _, ok_a := project3(c, x.pos)
	b, _, ok_b := project3(c, x.pos + weapon.rotate(x.rot, handle_unit(axis)) * HANDLE / hv.zoom)
	return a, b, ok_a && ok_b
}

@(private = "file")
ring_point :: proc(axis, step: int) -> (p: weapon.Vec3) {
	angle := f32(step) / STEPS * math.TAU
	p[(axis + 1) % 3], p[(axis + 2) % 3] = math.cos(angle), math.sin(angle)
	return
}

@(private = "file")
handle_hit :: proc(c: Camera3, x: weapon.XForm, p: [2]f32) -> (axis: int, point: weapon.Vec3, hit: bool) {
	near :: proc(p, from, to: [2]f32, low: f32) -> f32 {
		d := to - from
		l2 := linalg.dot(d, d)
		return linalg.length(p - (from + d * (l2 > 0 ? clamp(linalg.dot(p - from, d) / l2, low, 1) : 0)))
	}
	best := px(9)
	for k in 0 ..< 3 {
		if hv.mode == 0 {
			if from, to, ok := handle_arrow(c, x, k); ok {
				if d := near(p, from, to, .15); d < best {
					best, axis, hit = d, k, true
				}
			}
			continue
		}
		for i in 0 ..< STEPS {
			a, _, ok_a := project3(c, weapon.transform_point(x, ring_point(k, i) * RING / hv.zoom))
			b, _, ok_b := project3(c, weapon.transform_point(x, ring_point(k, i + 1) * RING / hv.zoom))
			if ok_a && ok_b {
				if d := near(p, a, b, 0); d < best {
					best, axis, point, hit = d, k, ring_point(k, i), true
				}
			}
		}
	}
	return
}

// The view's input, and its place in the layout.
hold_view_panel :: proc() {
	s := &app.hold
	t := ui.theme
	canvas := clay.ID("hold-canvas")
	data := clay.GetElementData(canvas)
	over := hovered(canvas)
	world := hold_world()
	camera, has_camera := Camera3{}, false
	if data.found {
		camera, has_camera = hold_camera(data.boundingBox, world)
	}
	handle, has_handle := hold_handle(world)
	if over && ui.wheel.y != 0 {
		hv.zoom = clamp(hv.zoom * math.pow(1.15, ui.wheel.y), .4, 8)
		ui.wheel = {}
	}
	if ui.pressed && over {
		hv.drag, hv.last = .Orbit, ui.pointer
		if has_camera && has_handle {
			if axis, point, hit := handle_hit(camera, handle, ui.pointer); hit {
				hv.drag, hv.axis, hv.point = hv.mode == 0 ? .Move : .Turn, axis, point
				s.playing = false
			}
		}
	}
	if !ui.down {
		hv.drag = .None
	}
	move := ui.pointer - hv.last
	if hv.drag != .None && move != {} {
		hv.last = ui.pointer
		switch hv.drag {
		case .None:
		case .Orbit:
			hv.yaw -= move.x * .01
			hv.pitch = clamp(hv.pitch + move.y * .01, -1.45, 1.45)
		case .Move:
			if from, to, ok := handle_arrow(camera, handle, hv.axis); ok && has_handle {
				d := to - from
				if l2 := linalg.dot(d, d); l2 > 1 {
					by, _ := hold_move_turn(hold_adjust(true))
					by[hv.axis] += linalg.dot(move, d) / l2 * HANDLE / hv.zoom
					hold_changed()
				}
			}
		case .Turn:
			// The grabbed point's way on screen, a little further round.
			if has_handle {
				unit := handle_unit(hv.axis)
				radius := RING / hv.zoom
				a, _, ok_a := project3(camera, weapon.transform_point(handle, hv.point * radius))
				b, _, ok_b := project3(camera, weapon.transform_point(handle, (hv.point + weapon.cross(unit, hv.point) * .1) * radius))
				if d := b - a; ok_a && ok_b && linalg.dot(d, d) > 1e-3 {
					_, turn := hold_move_turn(hold_adjust(true))
					turn[hv.axis] += math.to_degrees(linalg.dot(move, d) / linalg.dot(d, d) * .1)
					hold_changed()
				}
			}
		}
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Hold_View_Draw{}
	if clay.UI(clay.ID("hold-viewport"))({
		layout = {sizing = {grow(), grow()}},
		backgroundColor = t.viewport,
		clip = {horizontal = true, vertical = true},
	}) {
		if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
			text := ""
			switch {
			case s.shown == nil && s.opening == nil && s.root == "":
				text = "Choose your s&box project, or open an animation."
			case s.shown == nil && (s.opening != nil || s.starting != nil):
				text = "Reading the motion…"
			case s.shown == nil && s.asked != "":
				text = "Loading the character from s&box…"
			case s.shown == nil && hold_live_ready():
				text = "Click a character on the right to load it from your movie."
			case s.shown == nil:
				text = "Nothing from Movie Maker yet. You can also open an animation."
			case !s.shown.ok:
				text = s.shown.error
			case len(s.shown.hold.models) == 0:
				text = "The character's model could not be read here."
			}
			if text != "" {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(420)}), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
					muted(text)
				}
				return
			}
			if clay.UI()({floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}}}) {
				_ = segmented("hold-handle", {"Move", "Turn"}, &hv.mode)
			}
			if clay.UI()({layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)}, floating = {attachTo = .Parent, attachment = {element = .RightBottom, parent = .RightBottom}, offset = {-px(SPACE_2), -px(SPACE_2)}}, backgroundColor = t.raised, cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
				label("Drag a handle to adjust · drag elsewhere to turn · wheel to zoom", t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

hold_view_draw :: proc(box: clay.BoundingBox) {
	session, result := hold_session(), hold_result()
	world := hold_world()
	c, ok := hold_camera(box, world)
	if !ok {
		return
	}
	hold_view_build()
	t := ui.theme
	b: Batch
	b.screen.allocator = context.temp_allocator
	b.uv.allocator = context.temp_allocator
	b.color.allocator = context.temp_allocator
	b.triangles.allocator = context.temp_allocator
	b.material.allocator = context.temp_allocator
	materials := make([dynamic]raster.Material, context.temp_allocator)
	for &view, k in hv.models {
		// A file's own mesh is in its own unit; the motion is in inches.
		skeleton := &view.source.skeleton
		unit := skeleton.unit_meters > 0 ? skeleton.unit_meters / .0254 : 1
		scales := make([][3]f32, len(skeleton.bones), context.temp_allocator)
		for bone, i in skeleton.bones {
			scales[i] = bone.rest.scale * (bone.parent >= 0 ? scales[bone.parent] : unit)
		}
		add_rig_view(&b, &materials, c, &view, hv.bones_of[k], world, t, scales)
	}
	if result != nil && len(hv.materials) > 0 {
		x := result.item[hold_frame_shown()]
		analysis := app.hold.shape.hold.item.analysis
		mesh := &analysis.asset.mesh
		positions := make([][3]f32, len(mesh.positions), context.temp_allocator)
		for p, i in mesh.positions {
			positions[i] = weapon.transform_point(x, p)
		}
		base := u16(len(materials))
		append(&materials, ..hv.materials)
		count := len(hv.materials) - 1
		// Without a picture of its own it is one clear colour.
		clear := [4]f32{.62, .32, .08, 1}
		tints := make([][4]f32, count, context.temp_allocator)
		for &tint in tints {
			tint = clear
		}
		look := Tri_Look{base = base, plain = base + u16(count), count = count, materials = hv.materials, tints = tints, bare = clear}
		add_tri_mesh(&b, c, mesh, analysis.weapon_triangles, positions, look, t)
	}
	rasterize(&hv.texture, &hv.target, c.frame, &b, materials[:])
	if result == nil {
		return
	}
	for rig, side in ([hold.Side]^weapon.Hand_Rig{.Left = &session.rig.left, .Right = &session.rig.right}) {
		if p, _, seen := project3(c, weapon.transform_point(world[rig.hand], rig.palm_center)); seen {
			disc(p, max(3, px(4)), to_fcolor(side == .Left ? HOLD_LEFT : HOLD_RIGHT))
		}
	}
	handle, has_handle := hold_handle(world)
	if !has_handle {
		return
	}
	colors := [3]clay.Color{t.error, t.success, t.info}
	for k in 0 ..< 3 {
		width := max(2, px(2.5)) * (hv.drag != .None && hv.drag != .Orbit && hv.axis == k ? 1.6 : 1)
		if hv.mode == 0 {
			if from, to, seen := handle_arrow(c, handle, k); seen {
				stroke(from, to, width, to_fcolor(colors[k]))
				disc(to, width * 1.8, to_fcolor(colors[k]))
			}
			continue
		}
		for i in 0 ..< STEPS {
			from, _, ok_a := project3(c, weapon.transform_point(handle, ring_point(k, i) * RING / hv.zoom))
			to, _, ok_b := project3(c, weapon.transform_point(handle, ring_point(k, i + 1) * RING / hv.zoom))
			if ok_a && ok_b {
				stroke(from, to, width, to_fcolor(colors[k]))
			}
		}
	}
}

// ---- in shot mode -----------------------------------------------------------------------------

//   --hold PATH            a character's folder, a project or an animation; also
//                          how Movie Maker opens this window
//   --hold-time SECONDS    the moment shown
//   --hold-part item|left|right, --hold-mode move|turn
//   --hold-yaw DEGREES, --hold-zoom N
@(private = "file")
hold_shot: struct {
	folder, part, mode: string,
	time, yaw, zoom:    f32,
	started:            bool,
}

hold_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--hold":
		hold_shot.folder = value
	case "--hold-time":
		hold_shot.time, _ = strconv.parse_f32(value)
	case "--hold-part":
		hold_shot.part = value
	case "--hold-mode":
		hold_shot.mode = value
	case "--hold-yaw":
		hold_shot.yaw, _ = strconv.parse_f32(value)
	case "--hold-zoom":
		hold_shot.zoom, _ = strconv.parse_f32(value)
	}
}

hold_shot_start :: proc() {
	if shot.window != .Hold {
		return
	}
	hold_open_window()
	if hold_shot.folder != "" {
		hold_open_from(hold_shot.folder)
	}
	s := &app.hold
	s.part = hold_shot.part == "left" ? 1 : hold_shot.part == "right" ? 2 : 0
	hv.mode = hold_shot.mode == "turn" ? 1 : 0
	if hold_shot.yaw != 0 {
		hv.yaw = math.to_radians(hold_shot.yaw)
	}
	if hold_shot.zoom > 0 {
		hv.zoom = hold_shot.zoom
	}
	hold_shot.started = true
}

hold_shot_pending :: proc() -> bool {
	s := &app.hold
	return hold_shot.started && shot.path != "" && (s.starting != nil || s.opening != nil || s.fitting != nil || s.shaping != nil || s.shown != nil && s.shown.ok && s.shown.hold.session.item_path != "" && s.fitted == nil && s.error == "")
}

hold_shot_drive :: proc() {
	if hold_shot.started && hold_shot.time > 0 && hold_session() != nil {
		app.hold.time = min(hold_shot.time, hold_seconds())
		hold_shot.time = 0
	}
}
