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

// Hold item's 3D view: the character in its clothes with its items, turned by
// dragging, and a handle on what is adjusted. A click chooses a hand or an item.

Hold_View_Draw :: struct {}

@(private = "file")
Hold_Drag :: enum {
	None,
	Orbit,
	Pan,
	Move,
	Turn,
}

// An item's look, made for the shape it was read as.
@(private = "file")
Item_View :: struct {
	arena:     virtual.Arena,
	made_for:  ^Job,
	textures:  []raster.Texture,
	materials: []raster.Material,
}

@(private = "file")
hv: struct {
	yaw, pitch, zoom: f32,
	// The camera's middle from where it is by itself.
	pan:        weapon.Vec3,
	drag:       Hold_Drag,
	// Whether the middle button drags.
	middle:     bool,
	// The handle's axis that was taken, the point on its ring, and the way the
	// handle stood then: it keeps that until it is let go.
	axis:       int,
	point:      weapon.Vec3,
	rot:        weapon.Quat,
	last:       [2]f32,
	// How deep in the view what is dragged is.
	depth:      f32,
	// Where the button went down, and whether the pointer left there since.
	press:      [2]f32,
	moved:      bool,
	arena:      virtual.Arena,
	// The motion the meshes below are made for.
	built_for:  ^Job,
	models:     []Rig_View,
	bones_of:   [][]int,
	items:      [2]Item_View,
	texture:    ^sdl.Texture,
	target:     raster.Target,
}

@(private = "file")
RING :: f32(3.5)
@(private = "file")
STEPS :: 40
@(private = "file")
YAW :: -30 * math.RAD_PER_DEG
@(private = "file")
PITCH :: 8 * math.RAD_PER_DEG
// From the camera to its middle, at zoom 1.
@(private = "file")
AWAY :: f32(125)

hold_view_reset :: proc() {
	hv.yaw, hv.pitch, hv.zoom, hv.pan = YAW, PITCH, 1, {}
}

hold_view_release :: proc() {
	if hv.texture != nil {
		sdl.DestroyTexture(hv.texture)
	}
	for &view in hv.models {
		virtual.arena_destroy(&view.arena)
	}
	virtual.arena_destroy(&hv.arena)
	for &view in hv.items {
		virtual.arena_destroy(&view.arena)
	}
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
	for &view, which in hv.items {
		shape := s.shape[which]
		if view.made_for == shape {
			continue
		}
		view.made_for = shape
		view.textures, view.materials = nil, nil
		virtual.arena_free_all(&view.arena)
		if shape == nil || !shape.ok {
			continue
		}
		allocator := virtual.arena_allocator(&view.arena)
		images := shape.hold.images
		view.textures = make([]raster.Texture, len(images), allocator)
		view.materials = make([]raster.Material, len(images) + 1, allocator)
		for image, k in images {
			view.materials[k].two_sided = true
			if image.width > 0 {
				view.textures[k] = raster.texture_make(image.pixels, image.width, image.height, allocator)
				if len(view.textures[k].levels) > 0 {
					view.materials[k].texture = &view.textures[k]
				}
			}
		}
		view.materials[len(images)].two_sided = true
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

// The middle of what the camera shows.
@(private = "file")
hold_target :: proc(world: []weapon.XForm) -> weapon.Vec3 {
	session := hold_session()
	chest := (world[session.rig.right.upper_arm].pos + world[session.rig.left.upper_arm].pos) / 2
	return chest + {0, 0, -9 / hv.zoom} + hv.pan
}

// Closer to the chosen hand or item, and back to the whole character.
@(private = "file")
hold_zoom :: proc(world: []weapon.XForm, by: f32) {
	old := hv.zoom
	if len(world) == 0 {
		return
	}
	before := hold_target(world)
	hv.zoom = clamp(old * by, .4, 8)
	from, to := max(old, 1), max(hv.zoom, 1)
	if to < from {
		hv.pan *= (to - 1) / (from - 1)
		return
	}
	focus, found := hold_part_at(world)
	if action := hold_spot_action(); found && action != nil {
		focus.pos = weapon.transform_point(hold_chosen().result.item[hold_frame_shown()], action.spot)
	}
	if found && to > from {
		// It would stay where it is on screen with 1, and comes to the middle.
		hv.pan += focus.pos + (before - focus.pos) * math.pow(from / to, 1.6) - hold_target(world)
	}
}

@(private = "file")
hold_camera :: proc(box: clay.BoundingBox, world: []weapon.XForm) -> (c: Camera3, ok: bool) {
	if len(world) == 0 || box.width <= 1 || box.height <= 1 {
		return
	}
	target := hold_target(world)
	dir := [3]f32{math.cos(hv.pitch) * math.cos(hv.yaw), math.cos(hv.pitch) * math.sin(hv.yaw), math.sin(hv.pitch)}
	c.pos = target + dir * AWAY / hv.zoom
	c.fwd = linalg.normalize(target - c.pos)
	c.left = linalg.normalize(linalg.cross([3]f32{0, 0, 1}, c.fwd))
	c.up = linalg.cross(c.fwd, c.left)
	c.frame = box
	c.focal = box.height / 2 / math.tan(math.to_radians(f32(40)) / 2)
	c.center = {box.x + box.width / 2, box.y + box.height / 2}
	return c, true
}

// A hand's move whose spot on the item a click sets.
@(private = "file")
hold_spot_action :: proc() -> ^hold.Action {
	action, _ := hold_move_chosen()
	return action != nil && action.place == .Item ? action : nil
}

// Where the handle stands, along the item's axes. It would be in the way of a
// spot on the item.
@(private = "file")
hold_handle :: proc(world: []weapon.XForm) -> (x: weapon.XForm, ok: bool) {
	if hold_spot_action() != nil {
		return
	}
	x, ok = hold_part_at(world)
	if hv.drag == .Move || hv.drag == .Turn {
		x.rot = hv.rot
	}
	return
}

// The chosen hand or item, along the item's axes.
@(private = "file")
hold_part_at :: proc(world: []weapon.XForm) -> (x: weapon.XForm, ok: bool) {
	session, result := hold_session(), hold_chosen().result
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
ring_point :: proc(axis, step: int) -> (p: weapon.Vec3) {
	angle := f32(step) / STEPS * math.TAU
	p[(axis + 1) % 3], p[(axis + 2) % 3] = math.cos(angle), math.sin(angle)
	return
}

// How far p is from a line on screen, and how far along it that is.
@(private = "file")
line_near :: proc(p, from, to: [2]f32, low: f32 = 0) -> (far, along: f32) {
	d := to - from
	l2 := linalg.dot(d, d)
	along = l2 > 0 ? clamp(linalg.dot(p - from, d) / l2, low, 1) : 0
	return linalg.length(p - (from + d * along)), along
}

@(private = "file")
handle_hit :: proc(c: Camera3, x: weapon.XForm, p: [2]f32) -> (axis: int, point: weapon.Vec3, hit: bool) {
	best := px(7)
	for k in 0 ..< 3 {
		for i in 0 ..< STEPS {
			a, _, ok_a := project3(c, weapon.transform_point(x, ring_point(k, i) * RING / hv.zoom))
			b, _, ok_b := project3(c, weapon.transform_point(x, ring_point(k, i + 1) * RING / hv.zoom))
			if ok_a && ok_b {
				if d, _ := line_near(p, a, b); d < best {
					best, axis, point, hit = d, k, ring_point(k, i), true
				}
			}
		}
	}
	return
}

// ---- where an item snaps to -------------------------------------------------------------------

@(private = "file")
Hold_Snap :: struct {
	what: hold.What,
	name: string,
	at:   weapon.Vec3,
}

// Dragged to one of these, the item is used there from then on.
@(private = "file")
hold_snaps :: proc(world: []weapon.XForm) -> []Hold_Snap {
	session, c := hold_session(), hold_chosen()
	if c.result == nil || session.with != "" {
		return nil
	}
	side := c.result.main
	places := hold.use_places(&session.motion, &session.rig, hold_frame_shown(), side)
	rig := side == .Left ? &session.rig.left : &session.rig.right
	what := c.item.what
	mouth := what == .Eat || what == .Smoke ? what : .Drink
	out := make([]Hold_Snap, 4, context.temp_allocator)
	out[0] = {mouth, "Mouth", places[.Mouth]}
	out[1] = {.Call, "Ear", places[.Ear]}
	out[2] = {what == .Read || what == .Aim ? what : .Look, "Eyes", places[.Eyes]}
	out[3] = {.Carry, "Hand", weapon.transform_point(world[rig.hand], rig.palm_center)}
	return out
}

@(private = "file")
hold_snap_near :: proc(c: Camera3, snaps: []Hold_Snap, p: [2]f32) -> int {
	best, near := -1, px(20)
	for snap, i in snaps {
		if at, _, seen := project3(c, snap.at); seen {
			if d := linalg.length(at - p); d < near {
				best, near = i, d
			}
		}
	}
	return best
}

// ---- what is under the pointer ----------------------------------------------------------------

@(private = "file")
Hold_Pick :: struct {
	what:       Hold_Part,
	// The item, and the point on it with the way out of it, in its own space.
	which:      int,
	point, out: weapon.Vec3,
	// From the camera along its middle.
	depth:      f32,
}

// Through a point on screen, one unit deep for each unit of its length.
@(private = "file")
screen_ray :: proc(c: Camera3, p: [2]f32) -> [3]f32 {
	return c.fwd + c.left * (c.center.x - p.x) / c.focal + c.up * (c.center.y - p.y) / c.focal
}

// Where a ray in an item's own space meets it as it is drawn, parts moved.
@(private = "file")
item_ray :: proc(which: int, from, dir: weapon.Vec3) -> (depth: f32, point, out: weapon.Vec3, hit: bool) {
	job := app.hold.shape[which]
	if job == nil || !job.ok {
		return
	}
	analysis := job.hold.item.analysis
	mesh, of := &analysis.asset.mesh, job.hold.shape.of
	moved := hold_shape_moved(which)
	if moved == nil {
		if weapon.b_intersect(analysis.weapon_bounds, from, 1 / dir, max(f32)) < 0 {
			return
		}
	}
	// The ray as each group sees it, instead of every corner moved.
	froms := make([]weapon.Vec3, len(moved), context.temp_allocator)
	dirs := make([]weapon.Vec3, len(moved), context.temp_allocator)
	for x, g in moved {
		back := weapon.inverse(x)
		froms[g], dirs[g] = weapon.transform_point(back, from), weapon.rotate(back.rot, dir)
	}
	depth = max(f32)
	best, best_group := -1, -1
	for t in analysis.weapon_triangles {
		o, d, group := from, dir, -1
		if moved != nil {
			if g := int(of[mesh.indices[t * 3]]); g >= 0 && g < len(moved) {
				o, d, group = froms[g], dirs[g], g
			}
		}
		x, y, z := weapon.triangle(mesh^, t)
		if at, ok := weapon.ray_triangle(o, d, x, y, z); ok && at < depth {
			depth, best, best_group = at, t, group
		}
	}
	if best < 0 {
		return
	}
	point, out = from + dir * depth, weapon.face_normal(mesh^, best)
	if best_group >= 0 {
		out = weapon.rotate(moved[best_group].rot, out)
	}
	if weapon.dot(out, dir) > 0 {
		out = -out
	}
	return depth, point, out, true
}

// The spot at the side of an item nearest to a hand of that side, before one is
// clicked.
hold_side_spot :: proc(which: int, side: hold.Side) -> (spot, out: weapon.Vec3) {
	job := app.hold.shape[which]
	if job == nil || !job.ok {
		return
	}
	analysis := job.hold.item.analysis
	bounds := analysis.weapon_bounds
	out = {0, side == .Left ? 1 : -1, 0}
	from := (bounds.min + bounds.max) / 2 + out * (bounds.max.y - bounds.min.y + 1)
	best := max(f32)
	for t in analysis.weapon_triangles {
		x, y, z := weapon.triangle(analysis.asset.mesh, t)
		at := weapon.closest_on_triangle(from, x, y, z)
		if far := weapon.length_sq(at - from); far < best {
			best, spot = far, at
		}
	}
	return
}

// The nearest hand or item at a point of the view, unless the body is before it.
@(private = "file")
hold_pick :: proc(c: Camera3, world: []weapon.XForm, p: [2]f32) -> (pick: Hold_Pick, found: bool) {
	session := hold_session()
	if session == nil || len(world) == 0 {
		return
	}
	pick.depth = max(f32)
	frame := hold_frame_shown()
	// A thin barrel can be missed by a little.
	reach := px(4)
	for near in ([5][2]f32{{}, {reach, 0}, {-reach, 0}, {0, reach}, {0, -reach}}) {
		dir := screen_ray(c, p + near)
		for which in 0 ..< 2 {
			result := hold_item_of(which).result
			if result == nil {
				continue
			}
			back := weapon.inverse(result.item[frame])
			depth, point, out, hit := item_ray(which, weapon.transform_point(back, c.pos), weapon.rotate(back.rot, dir))
			if hit && depth < pick.depth {
				pick, found = {.Item, which, point, out, depth}, true
			}
		}
		if found {
			break
		}
	}
	for rig, side in ([hold.Side]^weapon.Hand_Rig{.Left = &session.rig.left, .Right = &session.rig.right}) {
		consider :: proc(pick: ^Hold_Pick, found: ^bool, c: Camera3, p: [2]f32, a, b: weapon.Vec3, thick: f32, side: hold.Side) {
			from, za, ok_a := project3(c, a)
			to, zb, ok_b := project3(c, b)
			if !ok_a || !ok_b {
				return
			}
			far, along := line_near(p, from, to)
			depth := za + (zb - za) * along
			if far <= thick * c.focal / depth && depth - thick < pick.depth {
				pick^, found^ = {what = side == .Left ? .Left : .Right, depth = depth - thick}, true
			}
		}
		// Its thickness by its size: a finger, then the palm.
		finger := rig.hand_length * .055
		wrist, palm := world[rig.hand].pos, weapon.transform_point(world[rig.hand], rig.palm_center)
		consider(&pick, &found, c, p, wrist, palm, finger * 3, side)
		for f in rig.fingers {
			for joint, k in f.joints {
				at := world[joint]
				tip := k + 1 < len(f.joints) ? world[f.joints[k + 1]].pos : at.pos
				if k + 1 == len(f.joints) && k < len(f.along) && k < len(f.lengths) {
					tip = at.pos + weapon.rotate(at.rot, f.along[k]) * f.lengths[k]
				}
				consider(&pick, &found, c, p, at.pos, tip, finger, side)
			}
		}
	}
	if !found {
		return
	}
	// The skin of a hand is before its bones, and a sleeve before that.
	dir := screen_ray(c, p)
	for &view in hv.models {
		for t in view.triangles {
			at, hit := weapon.ray_triangle(c.pos, dir, view.positions[t[0]], view.positions[t[1]], view.positions[t[2]])
			if hit && at < pick.depth - 2 {
				return {}, false
			}
		}
	}
	return
}

@(private = "file")
hold_pick_name :: proc(pick: Hold_Pick) -> string {
	switch pick.what {
	case .Item:
		if action := hold_spot_action(); action != nil && pick.which == hold_which() {
			return action.side == .Left ? "Left hand goes here" : "Right hand goes here"
		}
		return hold_item_name(pick.which)
	case .Left:
		return "Left hand"
	case .Right:
		return "Right hand"
	}
	return ""
}

@(private = "file")
hold_view_click :: proc(pick: Hold_Pick, found: bool) {
	s := &app.hold
	if !found {
		s.move = {}
		return
	}
	if pick.what == .Item {
		if action := hold_spot_action(); action != nil && pick.which == hold_which() {
			action.spot, action.out = pick.point, pick.out
			hold_changed(apart = true)
			return
		}
		hold_choose(pick.which)
	} else {
		// Of two items each hand has its own.
		if result := hold_result(); result != nil && result.has_other {
			hold_choose((result.first.main == .Left) == (pick.what == .Left) ? 0 : 1)
		}
	}
	s.move = {}
	s.part = int(pick.what)
}

// ---- the panel --------------------------------------------------------------------------------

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
		hold_zoom(world, math.pow(1.15, ui.wheel.y))
		ui.wheel = {}
	}
	on_handle := false
	middle := hold_buttons.middle
	hold_buttons.middle = false
	if over && (ui.pressed && !hv.middle || middle && hv.drag == .None) {
		hv.drag, hv.last, hv.press, hv.moved = .Orbit, ui.pointer, ui.pointer, false
		hv.middle = middle
		if middle || sdl.GetModState() & sdl.KMOD_SHIFT != {} {
			hv.drag = .Pan
		} else if has_camera && has_handle {
			if axis, point, hit := handle_hit(camera, handle, ui.pointer); hit {
				hv.drag, hv.axis, hv.point, hv.rot = .Turn, axis, point, handle.rot
				s.playing, s.loop = false, {}
			}
		}
		if hv.drag == .Orbit && has_camera && hold_spot_action() == nil {
			// A hand or the item itself is taken and goes along.
			if pick, found := hold_pick(camera, world, ui.pointer); found {
				hold_view_click(pick, true)
				if taken, ok := hold_part_at(world); ok {
					hv.drag, hv.rot, hv.depth = .Move, taken.rot, pick.depth
					s.playing, s.loop = false, {}
				}
			}
		}
	}
	hv.moved ||= linalg.length(ui.pointer - hv.press) > px(3)
	if has_camera && over && (!ui.down || ui.released) {
		if has_handle {
			_, _, on_handle = handle_hit(camera, handle, ui.pointer)
		}
		if clicking := ui.released && hv.drag == .Orbit && !hv.moved; clicking || !on_handle && hv.drag == .None {
			pick, found := hold_pick(camera, world, ui.pointer)
			if clicking {
				hold_view_click(pick, found)
				if !found && ui.double {
					hold_view_reset()
				}
				ui.again = true
			} else if found {
				tooltip(hold_pick_name(pick), .Regular)
			}
		}
	}
	if ui.released && hv.drag == .Move && hv.moved && Hold_Part(s.part) == .Item && has_camera {
		snaps := hold_snaps(world)
		if i := hold_snap_near(camera, snaps, ui.pointer); i >= 0 {
			hold_take_up(snaps[i].what)
		}
	}
	if hv.middle ? .MIDDLE not_in sdl.GetMouseState(nil, nil) : !ui.down {
		hv.drag, hv.middle = .None, false
	}
	move := ui.pointer - hv.last
	if hv.drag != .None && move != {} && (hv.moved || hv.drag != .Move) {
		hv.last = ui.pointer
		switch hv.drag {
		case .None:
		case .Orbit:
			hv.yaw -= move.x * .01
			hv.pitch = clamp(hv.pitch + move.y * .01, -1.45, 1.45)
		case .Pan:
			if has_camera {
				hv.pan += (camera.left * move.x + camera.up * move.y) * AWAY / hv.zoom / camera.focal
				// Never out of sight.
				if far := weapon.length(hv.pan); far > 60 {
					hv.pan *= 60 / far
				}
			}
		case .Move:
			if hv.moved && has_camera {
				by, _ := hold_move_turn(hold_adjust(true))
				way := -(camera.left * move.x + camera.up * move.y) * hv.depth / camera.focal
				by^ += weapon.rotate(weapon.conj(hv.rot), way)
				hold_changed()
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
					by := linalg.dot(move, d) / linalg.dot(d, d) * .1
					turn[hv.axis] += math.to_degrees(by)
					hv.point = weapon.rotate(weapon.axis_angle(unit, by), hv.point)
					hold_changed()
				}
			}
		}
	}
	if s.shown == nil && s.opening == nil && s.starting == nil && s.root == "" {
		empty_view("hold-drop", "Drop an animation", "FBX, glTF, GLB or BVH. Then choose what they hold: a cup, a phone, a tool.", .Hold_Animation)
		return
	}
	if hold_session() != nil {
		if clay.UI()(view_strip()) {
			if button("hold-view-front", "Front") {
				hold_view_reset()
				hv.yaw, hv.pitch = 0, 0
			}
			if button("hold-view-side", "Side") {
				hold_view_reset()
				hv.yaw, hv.pitch = -math.PI / 2, 0
			}
			if view_menu() {
				if view_reset_asked() {
					hold_view_reset()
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
			case s.opening != nil || s.starting != nil:
				text = "Reading the motion…"
			case s.shown == nil && s.asked != "":
				text = "Loading the character from s&box…"
			case s.shown == nil:
				text = movie_ready(&s.link) ? "Click a character on the right to load it from your movie, or open an animation." : "Open an animation, or a character from your movie in s&box."
			case !s.shown.ok:
				text = s.shown.error
			case len(s.shown.hold.models) == 0:
				text = "The character's model could not be read here."
			}
			if text != "" {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(420)}), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
					muted(text)
				}
			}
		}
	}
}

hold_view_draw :: proc(box: clay.BoundingBox) {
	session := hold_session()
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
	for &view, which in hv.items {
		result := hold_item_of(which).result
		if result == nil || len(view.materials) == 0 {
			continue
		}
		x := result.item[hold_frame_shown()]
		shown := &app.hold.shape[which].hold
		analysis := shown.item.analysis
		mesh := &analysis.asset.mesh
		moved := hold_shape_moved(which)
		for &m in moved {
			m = weapon.compose(x, m)
		}
		positions := make([][3]f32, len(mesh.positions), context.temp_allocator)
		for p, i in mesh.positions {
			at := x
			if moved != nil {
				if g := int(shown.shape.of[i]); g >= 0 && g < len(moved) {
					at = moved[g]
				}
			}
			positions[i] = weapon.transform_point(at, p)
		}
		base := u16(len(materials))
		append(&materials, ..view.materials)
		count := len(view.materials) - 1
		// Without a picture of its own it is one clear colour.
		clear := [4]f32{.62, .32, .08, 1}
		tints := make([][4]f32, count, context.temp_allocator)
		for &tint in tints {
			tint = clear
		}
		look := Tri_Look{base = base, plain = base + u16(count), count = count, materials = view.materials, tints = tints, bare = clear}
		add_tri_mesh(&b, c, mesh, analysis.weapon_triangles, positions, look, t)
	}
	rasterize(&hv.texture, &hv.target, c.frame, &b, materials[:])
	if hold_result() == nil {
		return
	}
	for rig, side in ([hold.Side]^weapon.Hand_Rig{.Left = &session.rig.left, .Right = &session.rig.right}) {
		if p, _, seen := project3(c, weapon.transform_point(world[rig.hand], rig.palm_center)); seen {
			disc(p, max(3, px(4)), to_fcolor(side == .Left ? HOLD_LEFT : HOLD_RIGHT))
		}
	}
	if action, result := hold_spot_action(), hold_chosen().result; action != nil && result != nil {
		// The spot the hand goes to, and the way it comes from.
		x := result.item[hold_frame_shown()]
		at, _, ok_at := project3(c, weapon.transform_point(x, action.spot))
		to, _, ok_to := project3(c, weapon.transform_point(x, action.spot + action.out * 2))
		if ok_at && ok_to {
			color := to_fcolor(action.side == .Left ? HOLD_LEFT : HOLD_RIGHT)
			stroke(at, to, max(2, px(2)), color)
			disc(at, px(5), color)
			ring(at, px(8), max(2, px(2)), to_fcolor(t.focus))
		}
	}
	handle, has_handle := hold_handle(world)
	if !has_handle {
		return
	}
	colors := [3]clay.Color{t.error, t.success, t.info}
	for k in 0 ..< 3 {
		held := hv.drag == .Turn && hv.axis == k
		color := to_fcolor(colors[k])
		color.a = held ? 1 : .7
		for i in 0 ..< STEPS {
			from, _, ok_a := project3(c, weapon.transform_point(handle, ring_point(k, i) * RING / hv.zoom))
			to, _, ok_b := project3(c, weapon.transform_point(handle, ring_point(k, i + 1) * RING / hv.zoom))
			if ok_a && ok_b {
				stroke(from, to, max(1.5, px(held ? 3 : 1.5)), color)
			}
		}
	}
	if hv.drag == .Move && hv.moved && Hold_Part(app.hold.part) == .Item {
		snaps := hold_snaps(world)
		near := hold_snap_near(c, snaps, ui.pointer)
		for snap, i in snaps {
			if at, _, seen := project3(c, snap.at); seen {
				ring(at, px(i == near ? 12 : 8), max(2, px(2)), to_fcolor(i == near ? t.focus : t.text))
				studio_label(at + {px(14), -px(7)}, snap.name, i == near ? t.focus : t.text)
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
	s.turn = hold_shot.mode == "turn" ? 1 : 0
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
	return hold_shot.started && shot.path != "" && (s.starting != nil || s.opening != nil || s.fitting != nil || s.shaping != {} || s.shown != nil && s.shown.ok && s.shown.hold.session.item_path != "" && s.fitted == nil && s.error == "")
}

hold_shot_drive :: proc() {
	if hold_shot.started && hold_shot.time > 0 && hold_session() != nil {
		app.hold.time = min(hold_shot.time, hold_seconds())
		hold_shot.time = 0
	}
}
