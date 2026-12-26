package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../domain/motion"
import "../jsondoc"
import clay "../vendor/clay"

// Things to pick up, in place of the object's motion: a click on the object says
// where a palm goes, MotionBricks makes the rest, and it is tried here at once.
// What is set is a component of the object in the scene, so the scene keeps it.

Motion_Items :: struct {
	started:   bool,
	// The object shown, "" while none is.
	object:    string,
	// What the scene has, or what is being made of an object that has nothing.
	item:      motion.Item,
	made:      bool,
	loaded:    bool,
	// The hand whose spot the next click on the object sets.
	placing:   Maybe(Item_Mark),
	dragging:  Maybe(Item_Mark),
	// A change the scene does not have yet.
	changed:   bool,
	standing:  bool,
	looked:    u64,
	// The item in each frame of what was played.
	session:   string,
	places:    [dynamic]domain.Transform,
	message:   string,
	view:      Motion_View,
}

Item_Mark :: enum {
	Grip,
	Foregrip,
}

@(private = "file")
LOOK_MS :: 1000
@(private = "file")
CM :: f32(2.54)

motion_items_shown :: proc() -> bool {
	return app.motion.items.object != ""
}

// A change is on its way to the scene.
motion_items_unsettled :: proc() -> bool {
	m := &app.motion.items
	return m.changed && motion.item_ready(m.item) || app.motion.waiting[.Item_Set] > 0
}

// The connection is gone, and with it what was being tried.
motion_items_lost :: proc() {
	m := &app.motion.items
	if m.object != "" {
		motion_record_drop(&m.view)
		motion_keep(&m.session, "")
		m.places = nil
	}
}

// ---- the item and the editor ----------------------------------------------------------------------

// Shows an object as an item: one the scene knows as such, or one to be made.
motion_items_open :: proc(object: string, made: bool) {
	m := &app.motion.items
	if !m.started {
		m.started = true
		motion_view_open(&m.view)
	}
	items_forget()
	motion_keep(&m.object, object)
	m.made = made
	if made {
		motion_send(items_ask(.Item, "motionbricks_item_get"))
	} else {
		m.loaded, m.placing = true, .Grip
	}
}

// Another object, or back to what the object was before.
motion_items_leave :: proc() {
	m := &app.motion.items
	if m.object == "" {
		return
	}
	items_stop()
	items_forget()
	motion_keep(&m.object, "")
}

motion_items_closed :: proc() {
	m := &app.motion.items
	if !m.started {
		return
	}
	items_stop()
	items_forget()
	motion_keep(&m.object, "")
	motion_view_close(&m.view)
	m^ = {}
}

@(private = "file")
items_forget :: proc() {
	m := &app.motion.items
	m.item, m.made, m.loaded, m.changed = {}, false, false, false
	m.placing, m.dragging = nil, nil
	m.looked = 0
	motion_keep(&m.session, "")
	motion_keep(&m.message, "")
	m.places = nil
	motion_view_reset(&m.view)
}

@(private = "file")
items_ask :: proc(kind: Motion_Ask_Kind, tool: string) -> ^Motion_Ask {
	ask := motion_ask_new(kind, tool)
	ask.about = strings.clone(app.motion.items.object, motion_ask_allocator(ask))
	motion_ask_set(ask, "objectId", app.motion.items.object)
	return ask
}

@(private = "file")
items_stop :: proc() {
	s := &app.motion
	if s.items.session == "" || s.connection != .Connected {
		return
	}
	ask := motion_ask_new(.Item_Stop, "motionbricks_preview_stop")
	motion_ask_set(ask, "session", s.items.session)
	motion_send(ask)
}

@(private = "file")
items_send :: proc() {
	m := &app.motion.items
	spot :: proc(mark: motion.Item_Spot) -> jsondoc.Object {
		object := make(jsondoc.Object, context.temp_allocator)
		jsondoc.set(&object, "position", motion_vector(mark.position))
		jsondoc.set(&object, "normal", motion_vector(mark.normal))
		jsondoc.set(&object, "thumb", motion_vector(mark.thumb))
		return object
	}
	m.changed = false
	ask := items_ask(.Item_Set, "motionbricks_item_set")
	motion_ask_set(ask, "hand", motion.ITEM_HAND_KEYS[m.item.hand])
	motion_ask_set(ask, "grip", spot(m.item.grip.? or_else {}))
	if other, has := m.item.foregrip.?; has {
		motion_ask_set(ask, "foregrip", spot(other))
	}
	motion_ask_set(ask, "oneHandOffset", motion_vector(m.item.one.offset))
	motion_ask_set(ask, "oneHandTurn", motion_vector(m.item.one.turn))
	motion_ask_set(ask, "twoHandOffset", motion_vector(m.item.two.offset))
	motion_ask_set(ask, "twoHandTurn", motion_vector(m.item.two.turn))
	motion_send(ask)
}

// A change of the item: what was played is not of it any more.
@(private = "file")
items_changed :: proc() {
	m := &app.motion.items
	motion_record_drop(&m.view)
	motion_keep(&m.message, "")
	m.changed = true
}

// What the page needs of the editor, asked for while it is shown.
motion_items_ask :: proc() {
	s := &app.motion
	m := &s.items
	v := &m.view
	if s.connection != .Connected {
		return
	}
	now := sdl.GetTicks()
	if s.waiting[.Item_Scene] == 0 && (m.looked == 0 || now - m.looked > LOOK_MS) {
		m.looked = max(now, 1)
		ask := items_ask(.Item_Scene, "motionbricks_object_geometry")
		if v.scene.hash != "" {
			motion_ask_set(ask, "knownHash", v.scene.hash)
		}
		motion_send(ask)
	}
	// One step to undo for each change that is done with.
	if m.changed && !ui.down && motion.item_ready(m.item) && s.waiting[.Item_Set] == 0 {
		items_send()
	}
	if v.making && s.waiting[.Item_Frames] == 0 {
		ask := items_ask(.Item_Frames, "motionbricks_preview_frames")
		motion_ask_set(ask, "session", m.session)
		motion_ask_set(ask, "from", motion_number(len(v.frames)))
		motion_send(ask)
	}
	if model := motion_who_model(); model != v.rig_model {
		motion_record_drop(v)
		motion_rig_ask(v, model, .Items)
	}
}

motion_items_take :: proc(ask: ^Motion_Ask, object: jsondoc.Object, error: string) {
	s := &app.motion
	m := &s.items
	v := &m.view
	if ask.kind == .Item_Stop || ask.about != m.object {
		return
	}
	if strings.has_prefix(error, "Unknown tool") {
		v.outdated = true
		return
	}
	#partial switch ask.kind {
	case .Item:
		motion_keep(&s.error, error)
		if error == "" && !m.changed {
			m.item, m.loaded = motion.item_read(object), true
		}
	case .Item_Set:
		motion_keep(&s.error, error)
		if error == "" {
			m.made = true
			motion_keep(&m.message, "Set in the scene. Save the scene to keep it.")
			if !m.changed {
				m.item = motion.item_read(object)
			}
		} else if m.made {
			motion_send(items_ask(.Item, "motionbricks_item_get"))
		}
	case .Item_Scene:
		if error != "" {
			motion_keep(&s.error, error)
			return
		}
		motion_view_scene_take(v, object)
	case .Item_Play:
		motion_keep(&s.error, error)
		if error == "" {
			motion_keep(&m.session, domain.string_member(object, "session"))
			motion_record_start(v)
			m.places = nil
		}
	case .Item_Frames:
		if !v.making || domain.string_member(ask.arguments, "session") != m.session {
			return
		}
		if error != "" {
			motion_record_drop(v)
			motion_keep(&s.error, error)
			return
		}
		motion_record_take(v, object)
		v.figures.bones = v.record.bones
		allocator := virtual.arena_allocator(&v.record_arena)
		if m.places == nil {
			m.places = make([dynamic]domain.Transform, allocator)
		}
		append(&m.places, ..motion.item_places(object, context.temp_allocator))
		if motion_record_stuck(v) {
			motion_record_drop(v)
			items_stop()
			motion_keep(&s.error, MOTION_STUCK)
		} else if refusal := v.record.refusal; refusal != "" {
			motion_keep(&s.error, refusal)
		}
	}
}

@(private = "file")
items_play :: proc() {
	s := &app.motion
	m := &s.items
	v := &m.view
	if m.changed || !m.made || s.waiting[.Item_Set] + s.waiting[.Item_Play] > 0 {
		return
	}
	if v.playing || v.making {
		if len(v.frames) == 0 {
			motion_record_drop(v)
			items_stop()
		}
		motion_show_poses(v)
		return
	}
	if len(v.frames) > 0 {
		v.playing, v.seconds, v.tick = true, 0, sdl.GetTicks()
		return
	}
	ask := items_ask(.Item_Play, "motionbricks_item_preview")
	motion_ask_set(ask, "model", motion_who_model())
	motion_ask_set(ask, "standing", m.standing)
	motion_send(ask)
}

motion_items_keys :: proc() {
	m := &app.motion.items
	switch {
	case key_pressed(sdl.K_ESCAPE):
		m.placing = nil
	case !ui.text_field && key_pressed(sdl.K_SPACE):
		items_play()
	}
}

// ---- the view -------------------------------------------------------------------------------------

@(private = "file")
items_spot :: proc(mark: Item_Mark) -> ^Maybe(motion.Item_Spot) {
	m := &app.motion.items
	return mark == .Grip ? &m.item.grip : &m.item.foregrip
}

// The spots the item is held at as it is set.
@(private = "file")
items_marks :: proc() -> bit_set[Item_Mark] {
	m := &app.motion.items
	marks: bit_set[Item_Mark]
	if m.item.grip != nil {
		marks += {.Grip}
	}
	if m.item.hand == .Both && m.item.foregrip != nil {
		marks += {.Foregrip}
	}
	return marks
}

// Puts a palm on the surface under the pointer. One that is moved keeps the way
// its thumb was turned.
@(private = "file")
items_place :: proc(mark: Item_Mark, ray: motion.Ray) -> bool {
	m := &app.motion.items
	surface, hit := motion_surface_hit(&m.view, ray)
	if !hit {
		return false
	}
	at := items_spot(mark)
	if old, had := at.?; had {
		spot := motion.Item_Spot{surface.at, surface.normal, motion.thumb_along(surface.normal, motion.longest_way(m.view.scene))}
		at^ = motion.spot_turned(spot, items_turn(old))
	} else {
		at^ = items_first(mark, surface)
	}
	items_changed()
	return true
}

@(private = "file")
items_left :: proc(mark: Item_Mark) -> bool {
	return mark == .Foregrip || app.motion.items.item.hand == .Left
}

// A hand as one would lay it there oneself: along the item, its fingers up or
// away from the eye.
@(private = "file")
items_first :: proc(mark: Item_Mark, surface: Motion_Surface) -> motion.Item_Spot {
	v := &app.motion.items.view
	spot := motion.Item_Spot{surface.at, surface.normal, motion.thumb_along(surface.normal, motion.longest_way(v.scene))}
	_, forward, _, _ := motion.orbit_axes(v.camera)
	if linalg.dot(motion.fingers_way(spot, items_left(mark)), forward + {0, 0, 1}) < 0 {
		spot.thumb = -spot.thumb
	}
	return spot
}

// How far a thumb is turned away from the item's length.
@(private = "file")
items_turn :: proc(spot: motion.Item_Spot) -> f32 {
	along := motion.thumb_along(spot.normal, motion.longest_way(app.motion.items.view.scene))
	return math.to_degrees(math.atan2(linalg.dot(linalg.cross(along, spot.thumb), spot.normal), linalg.dot(along, spot.thumb)))
}

@(private = "file")
items_input :: proc(v: ^Motion_View, c: Camera3, over: bool) {
	m := &app.motion.items
	ray := motion.orbit_ray(v.camera, ui.pointer - c.center, c.focal)
	if over && ui.wheel.y != 0 {
		v.camera.distance = clamp(v.camera.distance * math.pow(0.87, ui.wheel.y), 6, 2000)
		ui.wheel = {}
	}
	if ui.pressed && over {
		v.last, v.press = ui.pointer, ui.pointer
		v.drag = .LSHIFT in sdl.GetModState() || .RSHIFT in sdl.GetModState() ? .Pan : .Orbit
		if !motion_shows_played(v) && m.placing == nil {
			for mark in items_marks() {
				spot := items_spot(mark).? or_else {}
				if at, _, visible := project3(c, spot.position); visible && linalg.length(at - ui.pointer) < px(12) {
					m.dragging, v.drag = mark, .None
				}
			}
		}
	}
	if mark, dragging := m.dragging.?; dragging {
		if !ui.down {
			m.dragging = nil
		} else if linalg.length(ui.pointer - v.press) >= px(3) {
			items_place(mark, ray)
		}
		return
	}
	if v.drag == .None {
		return
	}
	if !ui.down {
		if v.drag == .Orbit && linalg.length(ui.pointer - v.press) < px(4) {
			if motion_shows_played(v) {
				motion_show_poses(v)
			} else if mark, placing := m.placing.?; placing && items_place(mark, ray) {
				m.placing = nil
				if mark == .Grip && m.item.hand == .Both && m.item.foregrip == nil {
					m.placing = .Foregrip
				}
			}
		}
		v.drag = .None
		return
	}
	move := ui.pointer - v.last
	v.last = ui.pointer
	if v.drag == .Orbit {
		v.camera.yaw -= move.x * 0.008
		v.camera.pitch = clamp(v.camera.pitch + move.y * 0.008, -motion.ORBIT_PITCH_LIMIT, motion.ORBIT_PITCH_LIMIT)
	} else {
		motion.orbit_pan(&v.camera, move, c.focal)
	}
}

@(private = "file")
items_canvas :: proc() {
	m := &app.motion.items
	v := &m.view
	t := ui.theme
	id := clay.ID("motion-canvas")
	data := clay.GetElementData(id)
	before := v.playing
	motion_record_step(v)
	if before && !v.playing {
		motion_show_poses(v)
	}
	if data.found && data.boundingBox.width > 1 && data.boundingBox.height > 1 {
		if !v.framed && len(v.scene.meshes) > 0 {
			v.framed = true
			items_frame(v, data.boundingBox)
		}
		if v.arriving && len(v.frames) > 0 {
			v.arriving = false
			motion_view_frame(v, data.boundingBox)
		}
		// Back to the item, close up, once the character is away.
		if !motion_shows_played(v) && v.followed {
			items_frame(v, data.boundingBox)
		}
		v.followed = motion_shows_played(v)
		items_input(v, motion_camera(v, data.boundingBox), hovered(id))
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Motion_View_Draw{}
	if clay.UI(clay.ID("motion-viewport"))({layout = {sizing = {grow(), grow()}}, backgroundColor = t.viewport, clip = {horizontal = true, vertical = true}}) {
		if clay.UI(id)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
			if clay.UI()({
				layout = {sizing = {fit(), fit()}},
				floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}},
			}) {
				motion_who()
			}
			if clay.UI()({
				layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_3), padding = pad(SPACE_2, SPACE_1)},
				floating = {attachTo = .Parent, attachment = {element = .RightTop, parent = .RightTop}, offset = {-px(SPACE_2), px(SPACE_2)}},
				backgroundColor = t.raised,
				cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			}) {
				turns := [4][2]f32{{0, 0.05}, {math.PI / 2, 0.05}, {math.PI, 0.05}, {0, motion.ORBIT_PITCH_LIMIT}}
				names := [4]string{"Front", "Side", "Back", "Top"}
				for name, i in names {
					if link("motion-item-look", name, u32(i), SIZE_SMALL) {
						v.camera.yaw, v.camera.pitch = turns[i].x, turns[i].y
					}
				}
				if link("motion-item-all", "Show all", size = SIZE_SMALL) && data.found {
					items_frame(v, data.boundingBox)
				}
			}
			if clay.UI()({
				layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
				floating = {attachTo = .Parent, attachment = {element = .LeftBottom, parent = .LeftBottom}, offset = {px(SPACE_2), -px(SPACE_2)}, pointerCaptureMode = .Passthrough},
				backgroundColor = t.raised,
				cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			}) {
				hint := "Drag a hand along the object · drag elsewhere to look around · wheel to zoom"
				mark, placing := m.placing.?
				switch {
				case v.outdated:
					hint = "Update MotionBricks in this project to set up things to pick up."
				case motion_shows_played(v):
					hint = "Click to go back to the item · drag to look around"
				case placing:
					hint = mark == .Grip ? "Click where the palm goes · drag to look around" : "Click where the other palm goes · drag to look around"
				}
				label(hint, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

@(private = "file")
items_frame :: proc(v: ^Motion_View, box: clay.BoundingBox) {
	lo, hi := motion.own_bounds(v.scene)
	motion.orbit_frame(&v.camera, lo - 4, hi + 4, {box.width, box.height})
}

motion_items_draw :: proc(box: clay.BoundingBox) {
	m := &app.motion.items
	v := &m.view
	if box.width <= 1 || box.height <= 1 || !m.started {
		return
	}
	c := motion_camera(v, box)
	motion_draw_floor(v, c)
	// The item goes where it is carried.
	stands := make([]domain.Transform, len(v.scene.meshes), context.temp_allocator)
	played := motion_shows_played(v) && len(m.places) > 0
	for &mesh, i in v.scene.meshes {
		stands[i] = mesh.place
		if played && mesh.own {
			at := clamp(int(v.seconds * v.record.fps), 0, len(m.places) - 1)
			mesh.place = motion.moved_from(m.places[0], m.places[at])
		}
	}
	b := motion_batch(v, c)
	for &mesh, i in v.scene.meshes {
		mesh.place = stands[i]
	}
	materials := MOTION_MATERIALS
	motion_rasterize(v, box, &b, materials[:])
	if motion_shows_played(v) {
		return
	}
	for mark in items_marks() {
		items_hand_draw(c, items_spot(mark).? or_else {}, items_left(mark), m.dragging == mark)
	}
	if mark, placing := m.placing.?; placing && motion_over_canvas() {
		// Where a click would put it.
		if surface, hit := motion_surface_hit(v, motion.orbit_ray(v.camera, ui.pointer - c.center, c.focal)); hit {
			items_hand_draw(c, items_first(mark, surface), items_left(mark), true)
		}
	}
}

@(private = "file")
motion_over_canvas :: proc() -> bool {
	return hovered(clay.ID("motion-canvas"))
}

// A hand laid flat on a spot: the palm, four fingers and the thumb.
@(private = "file")
items_hand_draw :: proc(c: Camera3, spot: motion.Item_Spot, left, lit: bool) {
	fingers := motion.fingers_way(spot, left)
	color := to_fcolor(lit ? ui.theme.text : ui.theme.warning)
	center := spot.position + spot.normal * 0.4
	at :: proc(center, fingers, thumb: [3]f32, along, across: f32) -> [3]f32 {
		return center + fingers * along + thumb * across
	}
	wide := max(1.5, px(2))
	palm := [5][2]f32{{-1.7, 1.2}, {1.7, 1.6}, {1.7, -1.6}, {-1.7, -1.2}, {-1.7, 1.2}}
	for i in 0 ..< len(palm) - 1 {
		motion_line(c, at(center, fingers, spot.thumb, palm[i].x, palm[i].y), at(center, fingers, spot.thumb, palm[i + 1].x, palm[i + 1].y), wide, color)
	}
	lengths := [4]f32{2.8, 3.2, 3.0, 2.3}
	for length, i in lengths {
		across := 1.2 - f32(i) * 0.8
		motion_line(c, at(center, fingers, spot.thumb, 1.7, across), at(center, fingers, spot.thumb, 1.7 + length, across), wide * 1.6, color)
	}
	motion_line(c, at(center, fingers, spot.thumb, -0.6, 1.3), at(center, fingers, spot.thumb, 1.2, 3.2), wide * 1.6, color)
	if p, _, visible := project3(c, center); visible {
		disc(p, px(5), to_fcolor(ui.theme.background))
		disc(p, px(4), color)
	}
}

// ---- the panel ------------------------------------------------------------------------------------

motion_items_header :: proc() {
	s := &app.motion
	m := &s.items
	v := &m.view
	if workbar(s.object_name) {
		motion_pages()
		motion_actions()
		playing := v.playing || v.making && len(v.frames) == 0
		if button("motion-item-play", playing ? "Stop" : "Pick up", .Primary, enabled = m.made && !s.no_model && !m.changed) {
			items_play()
		}
		if hovered(clay.ID("motion-item-play")) {
			tooltip(playing ? "Stop · Space" : m.made ? "Try it: walk up, pick it up, carry it and put it down · Space" : "First click where the hand goes.", .Regular)
		}
	}
	status := m.message
	switch {
	case s.waiting[.Compile] > 0:
		status = "Compiling the model…"
	case v.making && len(v.frames) == 0:
		status = "Making the motion… the first time takes a little longer."
	case v.playing:
		status = fmt.tprintf("Playing · %.1f s", v.seconds)
	}
	work_status(status, s.connection == .Connected ? "Connected to the s&box editor" : "Not connected")
}

motion_items_body :: proc() {
	m := &app.motion.items
	t := ui.theme
	if !m.loaded {
		if clay.UI()({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
		}) {
			muted(fmt.tprintf("Opening %s…", app.motion.object_name))
		}
		return
	}
	if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
		items_canvas()
		if clay.UI(clay.ID("motion-side"))(mesh_dock()) {
			items_panel()
		}
	}
	if len(m.view.frames) > 0 {
		if clay.UI()({
			layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2)},
			backgroundColor = t.surface,
			border = {color = t.border, width = {top = 1}},
		}) {
			motion_playback(&m.view, "Drag to look at it again")
		}
	}
}

@(private = "file")
items_panel :: proc() {
	s := &app.motion
	m := &s.items
	t := ui.theme
	if column(SPACE_2) {
		heading(s.object_name)
		muted("Something to pick up. Say where the hand goes, then try it.", SIZE_SMALL)
		if !m.made && link("motion-item-back", "Do something else with it", size = SIZE_SMALL) {
			motion_items_away()
			return
		}
		section_label("Held with")
		hand := int(m.item.hand)
		if segmented("motion-item-hand", {"Right", "Left", "Both hands"}, &hand) {
			m.item.hand = motion.Item_Hand(hand)
			m.placing = m.item.grip == nil ? .Grip : m.item.hand == .Both && m.item.foregrip == nil ? .Foregrip : nil
			if m.item.hand != .Both {
				m.item.foregrip = nil
			}
			items_changed()
		}
		items_spot_panel(.Grip, m.item.hand == .Both ? "Right hand" : "Hand")
		if m.item.hand == .Both {
			items_spot_panel(.Foregrip, "Left hand")
		}
		if !motion.item_ready(m.item) {
			muted("Click on the object where the palm goes.", SIZE_SMALL)
			return
		}
		carry := m.item.hand == .Both ? &m.item.two : &m.item.one
		section_label("Carried")
		muted("Moves it away from where the hands hold it by themselves.", SIZE_SMALL)
		names := [3]string{"Forward (cm)", "Left (cm)", "Up (cm)"}
		for name, axis in names {
			value := carry.offset[axis] * CM
			if scrub("motion-item-offset", name, &value, 0.5, -60, 60, u32(axis)) {
				carry.offset[axis] = value / CM
				items_changed()
			}
		}
		turns := [3]string{"Tilt (°)", "Turn (°)", "Roll (°)"}
		for name, axis in turns {
			if scrub("motion-item-turn", name, &carry.turn[axis], 1, -180, 180, u32(axis)) {
				items_changed()
			}
		}
		if carry^ != {} && link("motion-item-carry-back", "Back to how MotionBricks holds it", size = SIZE_SMALL) {
			carry^ = {}
			items_changed()
		}
		section_label("Try it")
		if row(SPACE_2) {
			if checkbox("motion-item-standing", &m.standing) {
				motion_record_drop(&m.view)
			}
			label("Start standing beside it", t.text, SIZE_SMALL)
		}
		muted("In a game: character.PickUpAsync(item), and Drop to let go.", SIZE_SMALL)
	}
}

@(private = "file")
items_spot_panel :: proc(mark: Item_Mark, name: string) {
	m := &app.motion.items
	t := ui.theme
	at := items_spot(mark)
	spot, has := at.?
	if row(SPACE_2) {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(name, t.text, SIZE_SMALL)
		}
		if m.placing == mark {
			if has && button("motion-item-cancel", "Cancel", index = u32(mark)) {
				m.placing = nil
			}
			label("Click on the object", t.warning, SIZE_SMALL, wrap = .None)
		} else if button("motion-item-place", has ? "Move…" : "Place…", index = u32(mark)) {
			m.placing = mark
			motion_show_poses(&m.view)
		}
	}
	if has {
		turn := items_turn(spot)
		if scrub("motion-item-thumb", "Turn the hand (°)", &turn, 1, -180, 180, u32(mark)) {
			spot.thumb = motion.thumb_along(spot.normal, motion.longest_way(m.view.scene))
			at^ = motion.spot_turned(spot, turn)
			items_changed()
		}
	}
}
