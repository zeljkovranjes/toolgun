package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import weapon "../domain/weapon"
import "../usecases"
import clay "../vendor/clay"
import "raster"

// The Weapon Importer's preview, textured: first person from the player's
// eye at the baked field of view (the 16:9 screen the viewmodel is framed
// for), where dragging places the eye; third person, the Citizen or the
// Human holding the weapon as the grip was fitted, where on the Grip page
// dragging the arrows moves a hand along the weapon, or the weapon's own
// arrows and rings move and turn it in the hand (the firing hand follows).
// Both play the file's clips: in third person the weapon's parts move in
// the hands as the world model plays them in game.

Weapon_View_Draw :: struct {}

@(private = "file")
Weapon_Drag :: enum {
	None,
	Orbit,
	Eye,
	Grip,
	Weapon_Move,
	Weapon_Turn,
}

Camera3 :: struct {
	pos:            [3]f32,
	fwd, left, up:  [3]f32,
	focal:          f32,
	center:         [2]f32,
	// Where the image is drawn: the 16:9 screen in first person.
	frame:          clay.BoundingBox,
}

@(private = "file")
wv: struct {
	first:        int,
	yaw, pitch:   f32,
	zoom:         f32,
	eye_mode:     int,
	clip:         string,
	playing:      bool,
	time:         f32,
	drag:         Weapon_Drag,
	last:         [2]f32,
	grip_support: bool,
	grip_axis:    int,
	grip_amount:  f32,
	// What a drag on the Grip page moves: 0 a hand, 1 the weapon along its
	// arrows, 2 the weapon turned on its rings.
	grip_mode:    int,
	// The weapon's offset when its drag started, and the ring point
	// grabbed (weapon space, from the pivot).
	drag_offset:  weapon.XForm,
	ring_point:   weapon.Vec3,
	// What the preview keeps for the shown read: textures, materials and
	// the character's mesh, made again for another read.
	arena:        virtual.Arena,
	built_for:    int,
	// The look its materials are of, -1 for the weapon's own.
	built_skin:   int,
	textures:     []raster.Texture,
	materials:    []raster.Material,
	character:    Rig_View,
	has_character: bool,
	character_of: []int,
	// The arms model on a gun whose arms were added, by the viewmodel's bones.
	hands:        Rig_View,
	has_hands:    bool,
	hands_of:     []int,
	texture:      ^sdl.Texture,
	// What a scope's own lens shows.
	lens:         ^sdl.Texture,
	// The reticle and rim over it, and what they were drawn for.
	over, grain:  ^sdl.Texture,
	over_key:     Lens_Over_Key,
	target:       raster.Target,
}

@(private = "file")
GRIP_ARROW :: f32(4)
// The weapon gizmo's ring radius (inches) and its segments.
@(private = "file")
WEAPON_RING :: f32(3)
@(private = "file")
RING_STEPS :: 40
@(private = "file")
NEAR :: f32(0.5)

weapon_view_busy :: proc() -> bool {
	return (wv.playing || weapon_test_running()) && app.weapon.shown != nil
}

weapon_view_release :: proc() {
	weapon_test_release()
	weapon_picture_release()
	if wv.texture != nil {
		sdl.DestroyTexture(wv.texture)
	}
	for texture in ([3]^sdl.Texture{wv.lens, wv.over, wv.grain}) {
		if texture != nil {
			sdl.DestroyTexture(texture)
		}
	}
	virtual.arena_destroy(&wv.character.arena)
	virtual.arena_destroy(&wv.hands.arena)
	virtual.arena_destroy(&wv.arena)
	wv = {}
}

weapon_view_reset :: proc() {
	wv.yaw, wv.pitch, wv.zoom = math.to_radians(f32(-40)), math.to_radians(f32(12)), 1
}

// Plays a clip of the file in the view shown: first person with the file's
// arms, third person with the weapon's parts moving in the hands.
weapon_view_play :: proc(name: string) {
	weapon_test_close()
	wv.clip = strings.clone(name, ui.ctx.allocator)
	wv.playing, wv.time = true, 0
	windows[.Weapon].again = true
}

// What a drag on the Grip page moves: 0 a hand, 1 the weapon, 2 its turn.
weapon_view_grip_mode :: proc(mode: int) {
	wv.grip_mode = clamp(mode, 0, 2)
}

// The preview as a shot sets it.
weapon_view_shot :: proc(third: bool, yaw, pitch, zoom: f32, clip: string, time: f32) {
	wv.first = third ? 1 : 0
	if yaw != 0 || pitch != 0 {
		wv.yaw, wv.pitch = math.to_radians(yaw), math.to_radians(pitch)
	}
	if zoom > 0 {
		wv.zoom = zoom
	}
	if clip != "" {
		wv.clip = strings.clone(clip, ui.ctx.allocator)
	}
	wv.time = time
}

// ---- the panel --------------------------------------------------------------------------------

weapon_view_panel :: proc(delta: f32) {
	if wv.zoom == 0 {
		weapon_view_reset()
	}
	if wv.playing {
		wv.time += delta
		windows[.Weapon].again = true
	}
	if clay.UI(clay.ID("weapon-view"))({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
		if weapon_session() == nil {
			weapon_canvas()
			return
		}
		if row(SPACE_3) {
			heading("Preview")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			mode := weapon_testing() ? 2 : wv.first
			// What is thrown leaves the board the test shoots at.
			session := weapon_session()
			modes := []string{"First person", "Third person", "Test"}
			if session != nil && session.setup.type == .Throwable {
				modes = modes[:2]
			}
			if segmented("weapon-view-mode", modes, &mode) {
				if mode == 2 {
					weapon_test_open()
				} else {
					weapon_test_close()
					wv.first = mode
				}
			}
		}
		if weapon_testing() {
			weapon_test_toolbar()
		} else if wv.first == 0 {
			weapon_eye_toolbar()
		} else if Weapon_Page(app.weapon.page) == .Grip {
			if row(SPACE_2) {
				label("Drag", ui.theme.text, SIZE_SMALL, .Semibold, .None)
				_ = segmented("weapon-grip-mode", {"Move hand", "Move model", "Rotate model"}, &wv.grip_mode)
			}
		}
		weapon_canvas()
		if weapon_testing() {
			wv.time += delta
			weapon_test_legend()
		} else {
			weapon_view_legend()
		}
	}
}

// The test looks through the first-person eye.
weapon_view_first :: proc() {
	wv.first, wv.playing, wv.drag = 0, false, .None
}

@(private = "file")
weapon_eye_toolbar :: proc() {
	s := &app.weapon
	t := ui.theme
	eye_field :: proc(id: string, f: ^Field, name: string, index: u32) {
		t := ui.theme
		label(name, t.text_muted, SIZE_SMALL, wrap = .None)
		if clay.UI()({layout = {sizing = {fixed(54), fit()}}}) {
			_, ok := parse_number(field_text(f))
			if field(fmt.tprintf("%s-%d", id, index), f, "0", invalid = !ok) {
				if index == 6 {
					app.weapon.fov_manual = true
				} else {
					app.weapon.eye_manual = true
				}
			}
		}
	}
	names := [Weapon_Eye_Field]string{.X = "X", .Y = "Y", .Z = "Z", .Pitch = "Pitch", .Yaw = "Yaw", .Roll = "Roll", .Fov = "FOV"}
	angles :: proc(s: ^Weapon_State, names: [Weapon_Eye_Field]string) {
		for k in Weapon_Eye_Field.Pitch ..= Weapon_Eye_Field.Roll {
			eye_field("weapon-eye", &s.eye[k], names[k], u32(k))
		}
		label("°", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
	}
	compact := workspace_width() - (weapon_source_docked() ? 240 : 0) < 920
	if row(SPACE_2) {
		label("Eye", t.text, SIZE_SMALL, .Semibold, .None)
		for k in Weapon_Eye_Field.X ..= Weapon_Eye_Field.Z {
			eye_field("weapon-eye", &s.eye[k], names[k], u32(k))
		}
		label("in", t.text_muted, SIZE_SMALL, wrap = .None)
		if !compact {
			angles(s, names)
		}
	}
	if compact {
		if row(SPACE_2) {
			angles(s, names)
		}
	}
	if row(SPACE_2) {
		eye_field("weapon-eye", &s.eye[.Fov], names[.Fov], u32(Weapon_Eye_Field.Fov))
		label("° across", t.text_muted, SIZE_SMALL, wrap = .None)
		_ = segmented("weapon-eye-mode", {"Drag turns", "Drag moves"}, &wv.eye_mode)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("weapon-eye-reset", compact ? "Reset" : "Reset to automatic", enabled = s.eye_manual || s.fov_manual) {
			weapon_eye_reset()
		}
	}
	session := weapon_session()
	source := s.eye_manual ? "placed by hand" : (session != nil && session.has_eye ? session.eye_auto_source : "")
	if source != "" {
		label(source, t.text_muted, SIZE_SMALL)
	}
}

@(private = "file")
parse_number :: proc(text: string) -> (f32, bool) {
	v, ok := strconv.parse_f32(strings.trim_space(text))
	return v, ok
}

@(private = "file")
weapon_canvas :: proc() {
	s := &app.weapon
	t := ui.theme
	canvas := clay.ID("weapon-canvas")
	data := clay.GetElementData(canvas)
	over := hovered(canvas)
	camera, has_camera := Camera3{}, false
	if data.found {
		camera, has_camera = weapon_camera(data.boundingBox)
	}
	testing := weapon_testing()
	if testing {
		ui.wheel = over ? {} : ui.wheel
		if has_camera {
			weapon_test_step(camera, canvas, over)
		}
	}
	if over && ui.wheel.y != 0 {
		if wv.first == 0 && has_camera {
			eye, angles, _, ok := weapon_eye_values()
			if ok {
				weapon_eye_set(eye + camera.fwd * ui.wheel.y * 0.5, angles)
			}
		} else {
			wv.zoom = clamp(wv.zoom * math.pow(1.15, ui.wheel.y), 0.3, 6)
		}
		ui.wheel = {}
	}
	if ui.pressed && over && !testing {
		wv.drag, wv.last = .Orbit, ui.pointer
		if wv.first == 0 {
			wv.drag = .Eye
		} else if Weapon_Page(s.page) == .Grip && has_camera {
			if wv.grip_mode == 0 {
				if support, axis, hit := weapon_grip_hit(camera, ui.pointer); hit {
					wv.drag, wv.grip_support, wv.grip_axis, wv.grip_amount = .Grip, support, axis, 0
				}
			} else if session := weapon_session(); session != nil {
				if axis, point, hit := weapon_gizmo_hit(camera, ui.pointer, wv.grip_mode == 2); hit {
					wv.drag = wv.grip_mode == 2 ? .Weapon_Turn : .Weapon_Move
					wv.grip_axis, wv.grip_amount, wv.ring_point = axis, 0, point
					wv.drag_offset = session.setup.ik.weapon_offset
				}
			}
		}
	}
	if wv.drag != .None {
		if !ui.down {
			switch wv.drag {
			case .Grip:
				if abs(wv.grip_amount) > 0.05 {
					axis: weapon.Vec3
					axis[wv.grip_axis] = wv.grip_amount
					weapon_grip_move(wv.grip_support, axis)
				}
			case .Weapon_Move, .Weapon_Turn:
				// Kept: read again so the support hand's plan and the
				// fields follow; a click without a move leaves it.
				if session := weapon_session(); session != nil {
					if abs(wv.grip_amount) > 1e-3 {
						s.offset_for = 0
						weapon_setup_changed()
					} else {
						usecases.weapon_reseat(session, wv.drag_offset)
					}
				}
			case .None, .Orbit, .Eye:
			}
			wv.drag = .None
		} else {
			move := ui.pointer - wv.last
			wv.last = ui.pointer
			switch wv.drag {
			case .None:
			case .Orbit:
				wv.yaw -= move.x * 0.01
				wv.pitch = clamp(wv.pitch + move.y * 0.01, -1.45, 1.45)
			case .Eye:
				eye, angles, _, ok := weapon_eye_values()
				if ok && has_camera && (move.x != 0 || move.y != 0) {
					moving := wv.eye_mode == 1 || .LSHIFT in sdl.GetModState() || .RSHIFT in sdl.GetModState()
					if moving {
						step := f32(0.04) / ui.scale
						weapon_eye_set(eye + camera.left * move.x * step + camera.up * move.y * step, angles)
					} else {
						step := f32(0.12) / ui.scale
						weapon_eye_set(eye, {clamp(angles.x + move.y * step, -89, 89), angles.y - move.x * step, angles.z})
					}
				}
			case .Grip:
				if has_camera {
					if from, to, ok := weapon_grip_arrow(camera, wv.grip_support, wv.grip_axis); ok {
						d := to - from
						if l2 := linalg.dot(d, d); l2 > 1 {
							wv.grip_amount += linalg.dot(move, d) / l2 * GRIP_ARROW
						}
					}
				}
			case .Weapon_Move:
				session := weapon_session()
				if from, to, ok := weapon_move_arrow(camera, wv.grip_axis); ok && session != nil && has_camera {
					d := to - from
					if l2 := linalg.dot(d, d); l2 > 1 {
						wv.grip_amount += linalg.dot(move, d) / l2 * GRIP_ARROW
					}
					unit: weapon.Vec3
					unit[wv.grip_axis] = wv.grip_amount
					offset := wv.drag_offset
					offset.pos += weapon.rotate(offset.rot, unit)
					usecases.weapon_reseat(session, offset)
				}
			case .Weapon_Turn:
				session := weapon_session()
				if session != nil && has_camera {
					if held, ok := weapon_world(session); ok {
						// The grabbed point turns with the weapon: its
						// tangent on screen, per half inch, gives the turn.
						pivot := session.setup.primary.contact
						unit: weapon.Vec3
						unit[wv.grip_axis] = 1
						point := pivot + wv.ring_point * WEAPON_RING
						a, _, ok_a := project3(camera, weapon.transform_point(held, point))
						b, _, ok_b := project3(camera, weapon.transform_point(held, point + weapon.cross(unit, wv.ring_point) * 0.5))
						if d := b - a; ok_a && ok_b && linalg.dot(d, d) > 1e-3 {
							wv.grip_amount += linalg.dot(move, d) / linalg.dot(d, d) * 0.5 / WEAPON_RING
						}
						turn := weapon.axis_angle(unit, wv.grip_amount)
						usecases.weapon_reseat(session, weapon.compose(wv.drag_offset, {pivot - weapon.rotate(turn, pivot), turn}))
					}
				}
			}
		}
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Weapon_View_Draw{}
	if clay.UI(clay.ID("weapon-viewport"))({
		layout = {sizing = {grow(), grow()}},
		backgroundColor = t.viewport,
		clip = {horizontal = true, vertical = true},
	}) {
		if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
			text := ""
			session := weapon_session()
			switch {
			case s.path == "":
				text = "Choose a weapon file to see it here."
			case s.shown == nil:
				text = "Reading the weapon…"
			case !s.shown.ok:
				text = s.shown.error
			case testing:
				if !weapon.stats_apply(session.setup.type) {
					text = "An item has no attack to test. Choose another type under File."
				}
			case wv.first == 0 && !s.shown.weapon.preview.has_fp:
				text = "The file has no first-person arms: the viewmodel is the weapon alone, placed by the hold."
			case wv.first == 1 && session != nil && !session.has_grip:
				text = "No grip was found, so the weapon is not held."
			}
			if text != "" {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(min(520, workspace_width() - 328))}), fit()}, padding = pad(SPACE_3, SPACE_2)}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
					muted(text)
				}
			}
			if session == nil {
				return
			}
			hint := "Drag to orbit · wheel to zoom"
			if testing && data.found && has_camera {
				weapon_test_hud(session, camera, data.boundingBox)
			}
			switch {
			case testing:
				hint = weapon.is_firearm(session.setup.type) ? (len(session.setup.attachments) > 0 ? "Point to aim · hold to fire · hold right click to look down the sight · R reloads" : "Point to aim · hold to fire · R reloads") : "Point to aim · hold to swing · right click for a heavy attack, held to block · R to look at it"
			case wv.first == 0 && s.attach.aiming:
				hint = "Looking through the sight"
			case wv.first == 0:
				hint = wv.eye_mode == 0 ? "Drag turns the eye · Shift+drag moves it · wheel moves forward" : "Drag moves the eye · wheel moves forward"
			case Weapon_Page(s.page) == .Grip:
				hints := [3]string{"Drag an arrow to move a hand · drag elsewhere to orbit", "Drag an arrow to move the weapon in the hand · drag elsewhere to orbit", "Drag a ring to turn the weapon in the hand · drag elsewhere to orbit"}
				hint = hints[clamp(wv.grip_mode, 0, 2)]
			}
			if testing && !weapon.stats_apply(session.setup.type) {
				return
			}
			if clay.UI()({layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)}, floating = {attachTo = .Parent, attachment = {element = .RightBottom, parent = .RightBottom}, offset = {-px(SPACE_2), -px(SPACE_2)}}, backgroundColor = t.raised, cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
				label(hint, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

@(private = "file")
weapon_view_legend :: proc() {
	t := ui.theme
	swatch :: proc(color: clay.Color, text: string) {
		if clay.UI()({layout = {sizing = {fixed(12), fixed(12)}}, backgroundColor = color, cornerRadius = clay.CornerRadiusAll(px(2))}) {}
		label(text, ui.theme.text_muted, SIZE_SMALL, wrap = .None)
	}
	if row(SPACE_2) {
		if wv.first == 0 {
			session := weapon_session()
			if session != nil && app.weapon.shown.weapon.preview.has_fp {
				clips := app.weapon.shown.weapon.preview.fp.asset.clips
				name := weapon_view_clip_name(session)
				if button("weapon-view-play", wv.playing ? "Pause" : "Play", enabled = len(clips) > 0) {
					wv.playing = !wv.playing
				}
				weapon_next_clip(clips, name)
				label(elide(name != "" ? weapon.clip_label(name) : "rest pose", .Regular, pxu(SIZE_SMALL), px(144)), t.text_muted, SIZE_SMALL, .Regular, .None)
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			label("16:9", t.text_muted, SIZE_SMALL, .Regular, .None)
		} else {
			// The weapon's clips play in the hands while the grip is
			// adjusted: its parts move as the world model's do in game.
			if session := weapon_session(); session != nil && session.has_grip {
				clips := session.analysis.asset.clips
				name := weapon_view_clip_name(session)
				if button("weapon-view-play-third", wv.playing ? "Pause" : "Play", enabled = len(clips) > 0) {
					wv.playing = !wv.playing
				}
				weapon_next_clip(clips, name)
				label(elide(name != "" ? weapon.clip_label(name) : "rest pose", .Regular, pxu(SIZE_SMALL), px(144)), t.text_muted, SIZE_SMALL, .Regular, .None)
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("weapon-view-reset", "Reset view", size = SIZE_SMALL) {
				weapon_view_reset()
			}
		}
	}
	if s := app.weapon.shown; wv.first == 0 && s != nil && s.ok && s.weapon.preview.hands_note != "" {
		muted(s.weapon.preview.hands_note, SIZE_SMALL)
	}
	if wv.first == 1 {
		if Weapon_Page(app.weapon.page) == .Grip {
			if row(SPACE_1) {
				swatch(t.accent_text, "Firing hand")
				if wv.grip_mode == 0 {
					swatch(t.warning, "Support hand")
				}
				swatch(t.error, "Forward")
				swatch(t.success, "Side")
				swatch(t.info, "Up")
			}
		}
		if s := app.weapon.shown; s != nil && s.ok && s.weapon.preview.character_note != "" {
			muted(s.weapon.preview.character_note, SIZE_SMALL)
		}
	}
}

@(private = "file")
weapon_next_clip :: proc(clips: []weapon.Clip, name: string) {
	if link("weapon-view-next-clip", "Next clip", size = SIZE_SMALL) && len(clips) > 0 {
		next := 0
		for c, i in clips {
			if c.name == name {
				next = (i + 1) % len(clips)
			}
		}
		wv.clip = strings.clone(clips[next].name, ui.ctx.allocator)
		wv.time = 0
	}
}

// The clip the preview plays: the one chosen, else the idle's, else the
// fire's (a graph without idle rests on it, and the eye is framed on it).
@(private = "file")
weapon_view_clip_name :: proc(session: ^usecases.Weapon_Session) -> string {
	if wv.clip != "" {
		return wv.clip
	}
	animations := session.arms != nil ? session.arms.animations : session.setup.weapon_animations
	for role in ([2]weapon.Animation_Role{.Idle, .Fire}) {
		if b, ok := animations[role]; ok && b.clip != "" {
			return b.clip
		}
	}
	return ""
}

// ---- the cameras ------------------------------------------------------------------------------

project3 :: proc(c: Camera3, p: [3]f32) -> (screen: [2]f32, z: f32, ok: bool) {
	d := p - c.pos
	z = linalg.dot(d, c.fwd)
	if z < NEAR {
		return {}, z, false
	}
	return {c.center.x - linalg.dot(d, c.left) / z * c.focal, c.center.y - linalg.dot(d, c.up) / z * c.focal}, z, true
}

// The camera for the canvas: the eye's (first person) or the orbit's.
@(private = "file")
weapon_camera :: proc(box: clay.BoundingBox) -> (c: Camera3, ok: bool) {
	session := weapon_session()
	if session == nil || box.width <= 1 || box.height <= 1 {
		return
	}
	if wv.first == 0 {
		eye, angles, fov, read := weapon_eye_values()
		if weapon_testing() && !app.weapon.shown.weapon.preview.has_fp {
			// The weapon alone, held up to an eye at the origin.
			eye, angles, fov, read = {}, {}, read ? fov : weapon.EYE_DEFAULT_FOV, true
		}
		if !read {
			if !session.has_eye {
				return
			}
			eye, angles, fov = session.eye_auto.pos, weapon.eye_angles(session.eye_auto.rot), weapon.EYE_DEFAULT_FOV
		}
		aimed: weapon.XForm
		aimed, fov = weapon_aim_eye(session, {eye, weapon.eye_rotation(angles)}, fov)
		q := aimed.rot
		c.pos = aimed.pos
		c.fwd, c.left, c.up = weapon.rotate(q, weapon.UNIT_X), weapon.rotate(q, weapon.UNIT_Y), weapon.rotate(q, weapon.UNIT_Z)
		width := min(box.width, box.height * 16 / 9)
		height := width * 9 / 16
		c.frame = {box.x + (box.width - width) / 2, box.y + (box.height - height) / 2, width, height}
		c.focal = width / 2 / math.tan(math.to_radians(fov) / 2)
		c.center = {c.frame.x + width / 2, c.frame.y + height / 2}
		return c, true
	}
	look, has_look := weapon_world(session)
	// The hands at the weapon, more of the body the further out.
	target := look.pos + {0, 0, -12 / wv.zoom}
	if !has_look {
		target = {0, 0, 40}
	}
	dir := [3]f32{math.cos(wv.pitch) * math.cos(wv.yaw), math.cos(wv.pitch) * math.sin(wv.yaw), math.sin(wv.pitch)}
	// The orbit starts in front of the character (it faces +X), to its
	// right (-Y), a little above.
	c.pos = target + dir * 125 / wv.zoom
	c.fwd = linalg.normalize(target - c.pos)
	c.left = linalg.normalize(linalg.cross([3]f32{0, 0, 1}, c.fwd))
	c.up = linalg.cross(c.fwd, c.left)
	c.frame = box
	c.focal = box.height / 2 / math.tan(math.to_radians(f32(40)) / 2)
	c.center = {box.x + box.width / 2, box.y + box.height / 2}
	return c, true
}

// Where the weapon is held in third person: the hold bone's world with the
// solved offset.
@(private = "file")
weapon_world :: proc(session: ^usecases.Weapon_Session) -> (x: weapon.XForm, ok: bool) {
	if !session.has_grip {
		return
	}
	world := weapon.pose_world_of(&session.grip.posed)
	return weapon.compose(world[session.rig.hold_bone], session.grip.weapon_in_hold), true
}

// A grip's arrow on screen, from the contact to its tip.
@(private = "file")
weapon_grip_arrow :: proc(c: Camera3, support: bool, axis: int) -> (from, to: [2]f32, ok: bool) {
	session := weapon_session()
	if session == nil {
		return
	}
	held := weapon_world(session) or_return
	contact := session.setup.primary.contact
	if support {
		sup, has := session.setup.support.?
		if !has || !session.setup.use_support_hand {
			return
		}
		contact = sup.contact
	}
	unit: weapon.Vec3
	unit[axis] = 1
	at := held.pos + weapon.rotate(held.rot, contact)
	tip := at + weapon.rotate(held.rot, unit) * GRIP_ARROW
	a, _, ok_a := project3(c, at)
	b, _, ok_b := project3(c, tip)
	return a, b, ok_a && ok_b
}

// The arrow under the pointer, if any.
@(private = "file")
weapon_grip_hit :: proc(c: Camera3, p: [2]f32) -> (support: bool, axis: int, hit: bool) {
	best := px(9)
	for side in 0 ..< 2 {
		for k in 0 ..< 3 {
			from, to, ok := weapon_grip_arrow(c, side == 1, k)
			if !ok {
				continue
			}
			d := to - from
			l2 := linalg.dot(d, d)
			u := l2 > 0 ? clamp(linalg.dot(p - from, d) / l2, 0.15, 1) : 0
			if dist := linalg.length(p - (from + d * u)); dist < best {
				best, support, axis, hit = dist, side == 1, k, true
			}
		}
	}
	return
}

// The weapon gizmo's arrow along a weapon axis, from the pivot (the firing
// hand's contact, where the weapon moves and turns about) to its tip.
@(private = "file")
weapon_move_arrow :: proc(c: Camera3, axis: int) -> (from, to: [2]f32, ok: bool) {
	session := weapon_session()
	if session == nil {
		return
	}
	held := weapon_world(session) or_return
	unit: weapon.Vec3
	unit[axis] = 1
	at := weapon.transform_point(held, session.setup.primary.contact)
	a, _, ok_a := project3(c, at)
	b, _, ok_b := project3(c, at + weapon.rotate(held.rot, unit) * GRIP_ARROW)
	return a, b, ok_a && ok_b
}

// A unit point of the ring about a weapon axis, at angle phi: the turn's
// positive way runs along cross(axis, point).
@(private = "file")
ring_unit :: proc(axis: int, phi: f32) -> weapon.Vec3 {
	a, b: weapon.Vec3
	a[(axis + 1) % 3] = 1
	b[(axis + 2) % 3] = 1
	return a * math.cos(phi) + b * math.sin(phi)
}

// A ring's segments on screen, each with the unit point it starts at.
@(private = "file")
weapon_ring :: proc(c: Camera3, held: weapon.XForm, pivot: weapon.Vec3, axis: int) -> (points: [RING_STEPS + 1][2]f32, units: [RING_STEPS + 1]weapon.Vec3, visible: [RING_STEPS + 1]bool) {
	for i in 0 ..= RING_STEPS {
		units[i] = ring_unit(axis, f32(i) / RING_STEPS * 2 * math.PI)
		points[i], _, visible[i] = project3(c, weapon.transform_point(held, pivot + units[i] * WEAPON_RING))
	}
	return
}

// The weapon gizmo's arrow (turn false) or ring (turn true) under the
// pointer, and for a ring the unit point grabbed.
@(private = "file")
weapon_gizmo_hit :: proc(c: Camera3, p: [2]f32, turn: bool) -> (axis: int, point: weapon.Vec3, hit: bool) {
	best := px(9)
	near :: proc(p, from, to: [2]f32, lo: f32) -> f32 {
		d := to - from
		l2 := linalg.dot(d, d)
		u := l2 > 0 ? clamp(linalg.dot(p - from, d) / l2, lo, 1) : 0
		return linalg.length(p - (from + d * u))
	}
	if !turn {
		for k in 0 ..< 3 {
			if from, to, ok := weapon_move_arrow(c, k); ok {
				if dist := near(p, from, to, 0.15); dist < best {
					best, axis, hit = dist, k, true
				}
			}
		}
		return
	}
	session := weapon_session()
	if session == nil {
		return
	}
	held := weapon_world(session) or_return
	for k in 0 ..< 3 {
		points, units, visible := weapon_ring(c, held, session.setup.primary.contact, k)
		for i in 0 ..< RING_STEPS {
			if visible[i] && visible[i + 1] {
				if dist := near(p, points[i], points[i + 1], 0); dist < best {
					best, axis, point, hit = dist, k, units[i], true
				}
			}
		}
	}
	return
}

// The weapon gizmo: arrows to move the weapon in the hand or rings to turn
// it, forward (red), side (green) and up (blue), at the firing hand.
@(private = "file")
weapon_draw_gizmo :: proc(c: Camera3, session: ^usecases.Weapon_Session) {
	t := ui.theme
	held, ok := weapon_world(session)
	if !ok {
		return
	}
	colors := [3]clay.Color{t.error, t.success, t.info}
	pivot := session.setup.primary.contact
	for k in 0 ..< 3 {
		width := max(2, px(2.5))
		if (wv.drag == .Weapon_Move || wv.drag == .Weapon_Turn) && wv.grip_axis == k {
			width *= 1.6
		}
		if wv.grip_mode == 1 {
			if from, to, shown := weapon_move_arrow(c, k); shown {
				stroke(from, to, width, to_fcolor(colors[k]))
				disc(to, width * 1.8, to_fcolor(colors[k]))
			}
		} else {
			points, _, visible := weapon_ring(c, held, pivot, k)
			for i in 0 ..< RING_STEPS {
				if visible[i] && visible[i + 1] {
					stroke(points[i], points[i + 1], width, to_fcolor(colors[k]))
				}
			}
		}
	}
	if center, _, visible := project3(c, weapon.transform_point(held, pivot)); visible {
		disc(center, max(3, px(5)), to_fcolor(t.accent_text))
	}
}

// The weapon's parts where the clip playing puts them, from the reference
// pose the mesh is in, with the body's own motion taken out as the world
// model's rig takes it out; nil while nothing plays.
@(private = "file")
weapon_parts_posed :: proc(session: ^usecases.Weapon_Session) -> []weapon.XForm {
	if !wv.playing && wv.time == 0 {
		return nil
	}
	a := session.analysis
	s := &a.asset.skeleton
	clip := weapon.find_clip(&a.asset, weapon_view_clip_name(session))
	if clip == nil || clip.bones != len(s.bones) {
		return nil
	}
	frames := weapon.frame_count(clip^)
	if frames == 0 {
		return nil
	}
	fps := clip.fps > 0 ? clip.fps : 30
	world := weapon.pose_world_alloc(s^, weapon.frame(clip^, int(wv.time * fps) % frames))
	reference := weapon.reference_world(a)
	body := weapon.compose(reference[a.root_bone], weapon.inverse(world[a.root_bone]))
	for &x, i in world {
		x = weapon.compose(body, weapon.compose(x, weapon.inverse(reference[i])))
	}
	return world
}

// ---- drawing ----------------------------------------------------------------------------------

@(private)
Batch :: struct {
	screen:    [dynamic][3]f32,
	uv:        [dynamic][2]f32,
	color:     [dynamic][4]f32,
	triangles: [dynamic][3]i32,
	material:  [dynamic]u16,
}

// The textures and the character's mesh for the shown read.
@(private = "file")
weapon_view_build :: proc() {
	s := &app.weapon
	skin := weapon_skin_shown()
	if wv.built_for == s.read_count && wv.built_skin == skin {
		return
	}
	wv.built_for, wv.built_skin = s.read_count, skin
	virtual.arena_free_all(&wv.arena)
	allocator := virtual.arena_allocator(&wv.arena)
	p := &s.shown.weapon.preview
	images := skin >= 0 && skin < len(p.skins) ? p.skins[skin] : p.images
	wv.textures = make([]raster.Texture, len(p.images), allocator)
	wv.materials = make([]raster.Material, len(p.images) + 1, allocator)
	for image, k in images {
		wv.materials[k].two_sided = true
		if image.width > 0 {
			wv.textures[k] = raster.texture_make(image.pixels, image.width, image.height, allocator)
			if len(wv.textures[k].levels) > 0 {
				wv.materials[k].texture = &wv.textures[k]
			}
		}
	}
	wv.materials[len(p.images)].two_sided = true
	wv.has_character = p.has_character
	if p.has_character {
		view_build(&wv.character, &p.character)
		session := s.shown.weapon.session
		bones := p.character.skeleton.bones
		wv.character_of = make([]int, len(bones), allocator)
		for b, i in bones {
			wv.character_of[i] = session.character.skeleton.index[b.name] or_else -1
		}
	}
	wv.has_hands = p.has_hands
	if p.has_hands {
		view_build(&wv.hands, &p.hands)
		bones := p.hands.skeleton.bones
		wv.hands_of = make([]int, len(bones), allocator)
		for b, i in bones {
			wv.hands_of[i] = p.fp.asset.skeleton.index[b.name] or_else -1
		}
	}
}

// A character's model skinned to a pose: of maps its bones to world's, those
// without one staying at rest on their parents.
add_rig_view :: proc(b: ^Batch, materials: ^[dynamic]raster.Material, c: Camera3, view: ^Rig_View, of: []int, world: []weapon.XForm, t: Palette, scales: [][3]f32 = nil) {
	base := u16(len(materials))
	append(materials, ..view.materials)
	for bone, i in view.source.skeleton.bones {
		if j := of[i]; j >= 0 && j < len(world) {
			x := world[j]
			view.world[i] = linalg.matrix4_from_trs_f32(x.pos, x.rot, scales == nil ? {1, 1, 1} : scales[i])
		} else {
			r := bone.rest
			m := linalg.matrix4_from_trs_f32(r.translation, r.rotation, r.scale)
			view.world[i] = bone.parent >= 0 ? view.world[bone.parent] * m : m
		}
	}
	view_skin(view)
	first := i32(len(b.screen))
	grey := [4]f32{srgb_to_linear(f32(t.mesh.r) / 255), srgb_to_linear(f32(t.mesh.g) / 255), srgb_to_linear(f32(t.mesh.b) / 255), 1}
	for position, i in view.positions {
		screen, z, visible := project3(c, position)
		append(&b.screen, [3]f32{screen.x - c.frame.x, screen.y - c.frame.y, visible ? 1 / z : -1})
		append(&b.uv, view.uvs[i])
		tint := view.tints[i]
		if tint.r < 0 {
			tint = grey
		}
		append(&b.color, studio_two_sided(view.normals[i], c.left, c.up, c.fwd, tint))
	}
	for tri, k in view.triangles {
		if b.screen[first + tri[0]].z < 0 || b.screen[first + tri[1]].z < 0 || b.screen[first + tri[2]].z < 0 {
			continue
		}
		append(&b.triangles, [3]i32{tri[0] + first, tri[1] + first, tri[2] + first})
		append(&b.material, base + view.triangle_material[k])
	}
}

weapon_view_draw :: proc(box: clay.BoundingBox, _: Weapon_View_Draw) {
	s := &app.weapon
	session := weapon_session()
	if session == nil || box.width <= 1 || box.height <= 1 {
		return
	}
	c, ok := weapon_camera(box)
	if !ok {
		return
	}
	weapon_view_build()
	t := ui.theme
	b: Batch
	b.screen.allocator = context.temp_allocator
	b.uv.allocator = context.temp_allocator
	b.color.allocator = context.temp_allocator
	b.triangles.allocator = context.temp_allocator
	b.material.allocator = context.temp_allocator
	materials := make([dynamic]raster.Material, context.temp_allocator)
	append(&materials, ..wv.materials)
	plain := u16(len(wv.materials) - 1)
	p := &s.shown.weapon.preview
	testing := weapon_testing()
	own := Tri_Look{plain = plain, count = int(plain), materials = wv.materials}
	on := testing ? weapon_test_on() : weapon.attach_fitted(session.setup.attachments[:])
	// Where the sight's part of the gun is, for its lens.
	lens_from: Maybe(weapon.XForm)
	if testing {
		weapon_test_board(c, session)
	} else if wv.first == 0 && weapon_aim_share() > 0 {
		weapon_aim_scene(c)
	}
	if testing && !p.has_fp {
		held := weapon_test_held(session)
		mesh := &session.analysis.asset.mesh
		positions := make([][3]f32, len(mesh.positions), context.temp_allocator)
		for p0, v in mesh.positions {
			positions[v] = weapon.transform_point(held, p0)
		}
		add_tri_mesh(&b, c, mesh, session.analysis.weapon_triangles, positions, own, t)
		moved: [weapon.Attach_Slot]weapon.XForm
		for &x in moved {
			x = held
		}
		weapon_attach_draw(&b, &materials, c, session, on, moved, t)
		lens_from = moved[.Sight]
	} else if wv.first == 0 {
		if !p.has_fp {
			return
		}
		fp := &p.fp
		skeleton := &fp.asset.skeleton
		world := skeleton.rest_world
		name, seconds, once := weapon_view_clip_name(session), wv.time, false
		if testing {
			name, seconds, once = weapon_test_clip(session, &fp.asset, wv.time)
		}
		if clip := weapon.find_clip(&fp.asset, name); clip != nil {
			frames := weapon.frame_count(clip^)
			if frames > 0 && clip.bones == len(skeleton.bones) {
				fps := clip.fps > 0 ? clip.fps : 30
				f := once ? min(int(seconds * fps), frames - 1) : int(seconds * fps) % frames
				locals := weapon.frame(clip^, f)
				posed := make([]weapon.XForm, len(skeleton.bones), context.temp_allocator)
				for bone, i in skeleton.bones {
					posed[i] = bone.parent >= 0 ? weapon.compose(posed[bone.parent], locals[i]) : locals[i]
				}
				world = posed
			}
		}
		mesh := &fp.asset.mesh
		skin := make([]weapon.XForm, len(world), context.temp_allocator)
		for x, i in world {
			skin[i] = weapon.compose(x, weapon.inverse(skeleton.rest_world[i]))
		}
		positions := make([][3]f32, len(mesh.positions), context.temp_allocator)
		for p0, v in mesh.positions {
			if mesh.joints == nil {
				x := skin[max(mesh.vertex_bone[v], 0)]
				positions[v] = x.pos + weapon.rotate(x.rot, p0)
				continue
			}
			sum: [3]f32
			total: f32
			for k in 0 ..< 4 {
				j, w := mesh.joints[v][k], mesh.weights[v][k]
				if w <= 0 || j < 0 || int(j) >= len(skin) {
					continue
				}
				sum += w * (skin[j].pos + weapon.rotate(skin[j].rot, p0))
				total += w
			}
			positions[v] = total > 0 ? sum / total : p0
		}
		add_tri_mesh(&b, c, mesh, fp.triangles, positions, own, t)
		moved: [weapon.Attach_Slot]weapon.XForm
		for &x, slot in moved {
			x = weapon.XFORM_IDENTITY
			bone := session.mounts[slot].bone
			if session.arms != nil {
				bone = session.arms.renamed[bone] or_else bone
				if slot == .Magazine && session.arms.magazine != "" {
					bone = session.arms.magazine
				}
			}
			if at := weapon.index_of(skeleton^, bone); at >= 0 {
				x = skin[at]
			}
		}
		weapon_attach_draw(&b, &materials, c, session, on, moved, t)
		lens_from = moved[.Sight]
		if wv.has_hands {
			add_rig_view(&b, &materials, c, &wv.hands, wv.hands_of, world, t)
		}
	} else {
		pose := &session.reference
		if session.has_grip {
			pose = &session.grip.posed
		}
		world := weapon.pose_world_of(pose)
		if wv.has_character {
			add_rig_view(&b, &materials, c, &wv.character, wv.character_of, world, t)
		}
		if held, has := weapon_world(session); has {
			mesh := &session.analysis.asset.mesh
			parts := weapon_parts_posed(session)
			positions := make([][3]f32, len(mesh.positions), context.temp_allocator)
			for p0, v in mesh.positions {
				p := p0
				if parts != nil && v < len(mesh.vertex_bone) {
					if bone := int(mesh.vertex_bone[v]); bone >= 0 && bone < len(parts) {
						p = weapon.transform_point(parts[bone], p0)
					}
				}
				positions[v] = weapon.transform_point(held, p)
			}
			add_tri_mesh(&b, c, mesh, session.analysis.weapon_triangles, positions, own, t)
			moved: [weapon.Attach_Slot]weapon.XForm
			for &x, slot in moved {
				x = held
				if at := weapon.index_of(session.analysis.asset.skeleton, session.mounts[slot].bone); parts != nil && at >= 0 && at < len(parts) {
					x = weapon.compose(held, parts[at])
				}
			}
			weapon_attach_draw(&b, &materials, c, session, on, moved, t)
			lens_from = moved[.Sight]
		}
	}
	scoped := weapon_scoped(session)
	if !scoped {
		weapon_rasterize(c.frame, &b, materials[:])
	}
	if wv.first == 0 && weapon_aim_share() > 0 {
		weapon_draw_reticle(c, session, scoped)
	}
	if lens, read, sight := weapon_lens_shown(session); sight && !testing && weapon_aim_share() == 0 && Weapon_Page(s.page) == .Attach && lens_from != nil {
		weapon_draw_lens_mark(c, session, lens, read, lens_from.?)
	}
	if testing {
		weapon_test_sight(c)
	} else {
		studio_axes(box, {-c.left, c.up, -c.fwd})
		studio_mesh_stats(box, len(b.triangles))
	}
	if !testing && Weapon_Page(s.page) == .Sounds {
		weapon_draw_eject(c, session)
	}
	if wv.first == 1 && Weapon_Page(s.page) == .Grip {
		if wv.grip_mode == 0 {
			weapon_draw_grips(c, session)
		} else {
			weapon_draw_gizmo(c, session)
		}
	}
	if wv.first == 0 {
		// The screen's edge.
		f := c.frame
		edge := to_fcolor(t.border_strong)
		corners := [4][2]f32{{f.x, f.y}, {f.x + f.width, f.y}, {f.x + f.width, f.y + f.height}, {f.x, f.y + f.height}}
		for k in 0 ..< 4 {
			stroke(corners[k], corners[(k + 1) % 4], max(1, px(1)), edge)
		}
	}
}

// A mesh's materials in a picture's list: where they start, and the one for
// triangles without. tints colour those without a texture, grey when nil.
Tri_Look :: struct {
	base, plain: u16,
	count:       int,
	materials:   []raster.Material,
	tints:       [][4]f32,
	// For triangles with no material; grey when not set.
	bare:        [4]f32,
}

weapon_plain_material :: proc() -> u16 {
	return u16(len(wv.materials) - 1)
}

// How far the gun is brought up to the eye, 0 to 1.
@(private = "file")
weapon_aim_share :: proc() -> f32 {
	if weapon_testing() {
		return weapon_test_aim()
	}
	return app.weapon.attach.aiming && wv.first == 0 ? 1 : 0
}

// The sight on the gun, as shown.
@(private = "file")
weapon_sight_on :: proc(session: ^usecases.Weapon_Session) -> (part: weapon.Attachment, ok: bool) {
	on := weapon_testing() ? weapon_test_on() : weapon.attach_fitted(session.setup.attachments[:])
	if i := on[.Sight]; i >= 0 && i < len(session.setup.attachments) {
		return session.setup.attachments[i], true
	}
	return
}

// Through a scope there is only its picture, as in the game.
@(private = "file")
weapon_scoped :: proc(session: ^usecases.Weapon_Session) -> bool {
	part, ok := weapon_sight_on(session)
	return ok && part.effect == .Cross && !weapon.attach_through_lens(part) && wv.first == 0 && weapon_aim_share() > 0.92
}

// The sight on the gun when it is looked through its own lens, and its model.
@(private = "file")
weapon_lens_shown :: proc(session: ^usecases.Weapon_Session) -> (part: weapon.Attachment, read: ^usecases.Weapon_Attachment, ok: bool) {
	part = weapon_sight_on(session) or_return
	if !weapon.attach_through_lens(part) || !session.mounts[.Sight].found {
		return
	}
	read = weapon_attach_model(part)
	return part, read, read != nil && read.error == ""
}

// How much the view turns slower for a sight's zoom that the camera has not.
weapon_lens_zoom :: proc(session: ^usecases.Weapon_Session) -> f32 {
	part, _, ok := weapon_lens_shown(session)
	return ok ? max(part.stats[.Zoom], 1) : 1
}

// The lens's corners on the screen, its middle and how far a radius reaches
// there; the gun's space moved.
@(private = "file")
weapon_lens_corners :: proc(c: Camera3, session: ^usecases.Weapon_Session, part: weapon.Attachment, read: ^usecases.Weapon_Attachment, moved: weapon.XForm) -> (corners: [][2]f32, radius: f32, ok: bool) {
	at, wide := usecases.weapon_lens(session, part, &read.model)
	middle, _ := project3(c, weapon.transform_point(moved, at)) or_return
	side, _ := project3(c, weapon.transform_point(moved, at + {0, wide, 0})) or_return
	mesh := &read.lens.mesh
	corners = make([][2]f32, len(mesh.positions), context.temp_allocator)
	for p, i in mesh.positions {
		corners[i], _ = project3(c, weapon.transform_point(moved, at + p * wide)) or_return
	}
	return corners, linalg.length(side - middle), true
}

// Where the lens is, while it is set on the page.
@(private = "file")
weapon_draw_lens_mark :: proc(c: Camera3, session: ^usecases.Weapon_Session, part: weapon.Attachment, read: ^usecases.Weapon_Attachment, moved: weapon.XForm) {
	corners, _, ok := weapon_lens_corners(c, session, part, read, moved)
	if !ok {
		return
	}
	// The edges only one of its faces has.
	mesh := &read.lens.mesh
	seen := make(map[[2]i32]int, len(mesh.indices), context.temp_allocator)
	for v, i in mesh.indices {
		w := mesh.indices[i % 3 == 2 ? i - 2 : i + 1]
		seen[{min(v, w), max(v, w)}] += 1
	}
	for edge, count in seen {
		if count == 1 {
			stroke(corners[edge[0]], corners[edge[1]], max(1.5, px(1.5)), to_fcolor(ui.theme.accent_text))
		}
	}
}

// What a sight is looked through at in the preview: a floor and a board a
// person's size, as the test has them, ten metres off.
@(private = "file")
weapon_aim_scene :: proc(c: Camera3) {
	weapon_range_scene(c, 394)
}

// The magnified picture in the lens, its reticle over it and dark towards
// the rim, as the game's shader draws it.
@(private = "file")
weapon_draw_lens :: proc(c: Camera3, session: ^usecases.Weapon_Session, part: weapon.Attachment, read: ^usecases.Weapon_Attachment) {
	SIZE :: 768
	corners, radius, ok := weapon_lens_corners(c, session, part, read, weapon.XFORM_IDENTITY)
	if !ok || radius < 2 {
		return
	}
	if wv.lens == nil {
		wv.lens = sdl.CreateTexture(ui.renderer, .RGBA32, .TARGET, SIZE, SIZE)
		if wv.lens == nil {
			return
		}
		_ = sdl.SetTextureBlendMode(wv.lens, sdl.BLENDMODE_NONE)
	}
	// The picture, in a texture of its own as the game's camera makes it.
	own := ui.theme
	night := part.night
	if night.style == .Image && read.ramp.width == 0 {
		night.style = .Own
	}
	if night.style != .Off {
		// The scene in the dark, as the night vision shows its colours.
		ui.theme = night_palette(night, read.ramp)
	}
	background := ui.theme.viewport
	before := sdl.GetRenderTarget(ui.renderer)
	_ = sdl.SetRenderTarget(ui.renderer, wv.lens)
	_ = sdl.SetRenderClipRect(ui.renderer, nil)
	_ = sdl.SetRenderDrawColor(ui.renderer, u8(background.r), u8(background.g), u8(background.b), 255)
	_ = sdl.RenderClear(ui.renderer)
	inside := c
	inside.frame = {0, 0, SIZE, SIZE}
	inside.center = {SIZE / 2, SIZE / 2}
	inside.focal = c.focal * max(part.stats[.Zoom], 1) * SIZE / 2 / radius
	if weapon_testing() {
		weapon_test_board(inside, session)
	} else {
		weapon_aim_scene(inside)
	}
	ui.theme = own
	_ = sdl.SetRenderTarget(ui.renderer, before)
	lens_over_update(part, read, 1 / radius)
	// Across the lens, whatever its shape: the picture through its glass,
	// then the reticle and the dark rim.
	mesh := &read.lens.mesh
	vertices := make([]sdl.Vertex, len(mesh.indices), context.temp_allocator)
	Layer :: struct {
		texture: ^sdl.Texture,
		color:   [4]f32,
	}
	grain := night.style == .Image ? weapon.Vec3{1, 1, 1} : night.color
	layers := [3]Layer{{wv.lens, {part.look.tint.x, part.look.tint.y, part.look.tint.z, 1}}, {night.style != .Off && night.grain > 0 ? night_grain() : nil, {grain.x, grain.y, grain.z, night.grain}}, {wv.over, {1, 1, 1, 1}}}
	for layer, i in layers {
		if layer.texture == nil {
			continue
		}
		for v, k in mesh.indices {
			uv := mesh.corner_uvs[k]
			if i == 1 && weapon_view_busy() {
				// The same grain another way round, so that it moves.
				turn := int(sdl.GetTicks() / 33)
				uv = {turn & 1 != 0 ? 1 - uv.x : uv.x, turn & 2 != 0 ? 1 - uv.y : uv.y}
				if turn % 5 < 2 {
					uv = uv.yx
				}
			}
			vertices[k] = {sdl.FPoint(corners[v]), sdl.FColor(layer.color), sdl.FPoint(uv)}
		}
		_ = sdl.RenderGeometry(ui.renderer, layer.texture, raw_data(vertices), i32(len(vertices)), nil, 0)
	}
}

// The dark theme's colours, a scene in the dark, as the night vision shows them.
@(private = "file")
night_palette :: proc(night: weapon.Night_Vision, ramp: weapon.Picture) -> Palette {
	palette := DARK
	colors := (cast([^]clay.Color)&palette)[:size_of(Palette) / size_of(clay.Color)]
	for &color in colors {
		light := weapon.Vec3{srgb_to_linear(color.r / 255), srgb_to_linear(color.g / 255), srgb_to_linear(color.b / 255)}
		seen := weapon.night_seen(night, ramp, light, 0)
		for k in 0 ..< 3 {
			v := clamp(seen[k], 0, 1)
			color[k] = (v <= 0.0031308 ? v * 12.92 : 1.055 * math.pow(v, 1 / 2.4) - 0.055) * 255
		}
	}
	return palette
}

// Specks lighter and darker by chance, as strong as their cover.
@(private = "file")
night_grain :: proc() -> ^sdl.Texture {
	SIDE :: 256
	if wv.grain == nil {
		wv.grain = sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, SIDE, SIDE)
		if wv.grain == nil {
			return nil
		}
		_ = sdl.SetTextureBlendMode(wv.grain, sdl.BLENDMODE_BLEND)
		pixels := make([]u8, SIDE * SIDE * 4, context.temp_allocator)
		seed := u32(0x9E3779B9)
		for i in 0 ..< SIDE * SIDE {
			seed ~= seed << 13
			seed ~= seed >> 17
			seed ~= seed << 5
			speck := int(seed & 255) - 128
			pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2] = speck > 0 ? 255 : 0, speck > 0 ? 255 : 0, speck > 0 ? 255 : 0
			pixels[i * 4 + 3] = u8(min(abs(speck), 127) * 2)
		}
		_ = sdl.UpdateTexture(wv.grain, nil, raw_data(pixels), SIDE * 4)
	}
	return wv.grain
}

// What decides the reticle and rim as drawn.
@(private = "file")
Lens_Over_Key :: struct {
	reticle:         weapon.Reticle,
	size, line, rim: f32,
	color:           weapon.Vec3,
	effect:          weapon.Attach_Effect,
	shape:           weapon.Lens_Shape,
	image:           rawptr,
	pixel:           f32,
}

@(private = "file")
lens_over_update :: proc(part: weapon.Attachment, read: ^usecases.Weapon_Attachment, pixel: f32) {
	SIDE :: 512
	look := part.look
	key := Lens_Over_Key{look.reticle, look.size, look.line, look.rim, part.color, part.effect, read.lens.shape, raw_data(read.image.pixels), pixel}
	if wv.over != nil && wv.over_key == key {
		return
	}
	if wv.over == nil {
		wv.over = sdl.CreateTexture(ui.renderer, .RGBA32, .STREAMING, SIDE, SIDE)
		if wv.over == nil {
			return
		}
		_ = sdl.SetTextureBlendMode(wv.over, sdl.BLENDMODE_BLEND_PREMULTIPLIED)
	}
	wv.over_key = key
	pixels := weapon.lens_over(part, read.lens.shape, read.image, SIDE, max(pixel, 2.0 / SIDE), context.temp_allocator)
	_ = sdl.UpdateTexture(wv.over, nil, raw_data(pixels), SIDE * 4)
}

// The eye moved behind the gun's sight as aiming moves the gun before the
// eye, in the gun's space.
@(private = "file")
weapon_aim_eye :: proc(session: ^usecases.Weapon_Session, eye: weapon.XForm, fov: f32) -> (aimed: weapon.XForm, narrowed: f32) {
	share := weapon_aim_share()
	if share <= 0 {
		return eye, fov
	}
	point := weapon.gun_sight_line(session.analysis, &session.mounts)
	effect := weapon.Attach_Effect.None
	zoom := weapon.AIM_ZOOM
	if part, ok := weapon_sight_on(session); ok {
		if read := weapon_attach_model(part); read != nil && read.error == "" {
			point = usecases.weapon_sight_point(session, part, &read.model)
		}
		effect, zoom = part.effect, max(part.stats[.Zoom], 1)
	}
	away := usecases.weapon_sight_distance(session, point, effect)
	if part, read, ok := weapon_lens_shown(session); ok {
		// Only the lens is magnified.
		away, zoom = weapon.lens_distance(weapon.attach_lens(&read.model, part).radius), 1
	}
	s := math.smoothstep(f32(0), 1, share)
	aimed = {linalg.lerp(eye.pos, point - {away, 0, 0}, s), linalg.quaternion_slerp(eye.rot, weapon.QUAT_IDENTITY, s)}
	narrowed = math.to_degrees(2 * math.atan(math.tan(math.to_radians(fov) / 2) / linalg.lerp(f32(1), zoom, s)))
	return
}

// What the sight looked through shows: its own lens, a scope's dark surround
// and cross, or its dot.
@(private = "file")
weapon_draw_reticle :: proc(c: Camera3, session: ^usecases.Weapon_Session, scoped: bool) {
	if part, read, through := weapon_lens_shown(session); through {
		if weapon_aim_share() > 0.5 {
			weapon_draw_lens(c, session, part, read)
		}
		return
	}
	part, ok := weapon_sight_on(session)
	if !ok || weapon_aim_share() <= 0.9 {
		return
	}
	color := sdl.FColor{part.color.x, part.color.y, part.color.z, 1}
	size := c.frame.height / 1080
	if scoped {
		reach := c.frame.height * 0.44
		black := sdl.FColor{0, 0, 0, 1}
		// Strips from the circle's edge out to the frame's.
		for y := c.frame.y; y < c.frame.y + c.frame.height; y += 1 {
			d := y - c.center.y
			half := abs(d) < reach ? math.sqrt(reach * reach - d * d) : 0
			stroke({c.frame.x, y}, {c.center.x - half, y}, 1.5, black)
			stroke({c.center.x + half, y}, {c.frame.x + c.frame.width, y}, 1.5, black)
		}
		line := sdl.FColor{0, 0, 0, 0.85}
		width := max(1, 1.5 * size)
		stroke(c.center - {reach, 0}, c.center - {5 * size, 0}, width, line)
		stroke(c.center + {5 * size, 0}, c.center + {reach, 0}, width, line)
		stroke(c.center + {0, 5 * size}, c.center + {0, reach}, width, line)
		disc(c.center, max(1.5, 1.5 * size), color)
	} else if part.effect == .Dot {
		glow := color
		glow.a = 0.25
		disc(c.center, 6 * size, glow)
		disc(c.center, max(1.5, 2.5 * size), color)
	}
}

// A weapon mesh's triangles, a vertex per corner (its UVs are per corner),
// lit flat and textured by the scene material each names.
add_tri_mesh :: proc(b: ^Batch, c: Camera3, mesh: ^weapon.Tri_Mesh, triangles: []int, positions: [][3]f32, look: Tri_Look, t: Palette) {
	grey := [4]f32{srgb_to_linear(f32(t.border_strong.r) / 255), srgb_to_linear(f32(t.border_strong.g) / 255), srgb_to_linear(f32(t.border_strong.b) / 255), 1}
	for tri in triangles {
		corners: [3][3]f32
		screens: [3][3]f32
		visible := true
		for k in 0 ..< 3 {
			corners[k] = positions[mesh.indices[tri * 3 + k]]
			s, z, ok := project3(c, corners[k])
			visible &&= ok
			screens[k] = {s.x - c.frame.x, s.y - c.frame.y, ok ? 1 / z : 0}
		}
		if !visible {
			continue
		}
		n := linalg.normalize0(linalg.cross(corners[1] - corners[0], corners[2] - corners[0]))
		material := look.plain
		tint := look.bare.a > 0 ? look.bare : grey
		if mesh.triangle_material != nil {
			if m := int(mesh.triangle_material[tri]); m >= 0 && m < look.count {
				material = look.base + u16(m)
				if look.materials[m].texture != nil {
					tint = {1, 1, 1, 1}
				} else if look.tints != nil {
					tint = look.tints[m]
				}
			}
		}
		color := studio_two_sided(n, c.left, c.up, c.fwd, tint)
		first := i32(len(b.screen))
		for k in 0 ..< 3 {
			append(&b.screen, screens[k])
			uv: [2]f32
			if mesh.corner_uvs != nil {
				uv = mesh.corner_uvs[tri * 3 + k]
			}
			append(&b.uv, uv)
			append(&b.color, color)
		}
		append(&b.triangles, [3]i32{first, first + 1, first + 2})
		append(&b.material, material)
	}
}

@(private = "file")
weapon_rasterize :: proc(frame: clay.BoundingBox, b: ^Batch, materials: []raster.Material) {
	rasterize(&wv.texture, &wv.target, frame, b, materials)
}

// Draws a batch into a view's own texture, made again when the view's size
// changes, and that onto the window.
rasterize :: proc(texture: ^^sdl.Texture, target: ^raster.Target, frame: clay.BoundingBox, b: ^Batch, materials: []raster.Material) {
	width, height := int(math.ceil(frame.width)), int(math.ceil(frame.height))
	if width <= 0 || height <= 0 || len(b.triangles) == 0 {
		return
	}
	if texture^ == nil || target.width != width || target.height != height {
		if texture^ != nil {
			sdl.DestroyTexture(texture^)
		}
		texture^ = sdl.CreateTexture(ui.renderer, .RGBA32, .STREAMING, i32(width), i32(height))
		if texture^ == nil {
			return
		}
		_ = sdl.SetTextureBlendMode(texture^, sdl.BLENDMODE_BLEND_PREMULTIPLIED)
		delete(target.color, ui.ctx.allocator)
		delete(target.depth, ui.ctx.allocator)
		target^ = {width = width, height = height, color = make([]u32, width * height, ui.ctx.allocator), depth = make([]f32, width * height, ui.ctx.allocator)}
	}
	shared_raster_start()
	target.wire = ui.wireframe ? 0.6 * ui.scale : 0
	raster.draw(&raster_pool.pool, target^, {screen = b.screen[:], uv = b.uv[:], color = b.color[:], triangles = b.triangles[:], material = b.material[:], materials = materials})
	_ = sdl.UpdateTexture(texture^, nil, raw_data(target.color), i32(width * 4))
	destination := sdl.FRect{frame.x, frame.y, f32(width), f32(height)}
	_ = sdl.RenderTexture(ui.renderer, texture^, nil, &destination)
}

// The grips' arrows: forward (red), side (green) and up (blue) on the
// weapon, at each hand's contact; the one dragged shows where it goes.
// Where the casings leave the gun, and which way.
@(private = "file")
weapon_draw_eject :: proc(c: Camera3, session: ^usecases.Weapon_Session) {
	e, has := session.setup.eject.?
	if !has || !weapon.is_firearm(session.setup.type) || session.setup.effects[.Shell].use == .Off {
		return
	}
	held := weapon.XFORM_IDENTITY
	if wv.first == 1 {
		held = weapon_world(session) or_else weapon.XFORM_IDENTITY
	}
	// As the engine throws them: ahead and to the right of the point's own way.
	way := weapon.normalize(weapon.rotate(weapon.EJECT_ROTATION, {1, -1, 0}))
	from, _, seen := project3(c, weapon.transform_point(held, e.canonical))
	to, _, seen_to := project3(c, weapon.transform_point(held, e.canonical + way * 3))
	if !seen || !seen_to {
		return
	}
	color := to_fcolor(ui.theme.warning)
	stroke(from, to, max(2, px(2)), color)
	disc(from, max(3, px(4)), color)
}

@(private = "file")
weapon_draw_grips :: proc(c: Camera3, session: ^usecases.Weapon_Session) {
	t := ui.theme
	held, ok := weapon_world(session)
	if !ok {
		return
	}
	colors := [3]clay.Color{t.error, t.success, t.info}
	for side in 0 ..< 2 {
		support := side == 1
		contact := session.setup.primary.contact
		if support {
			sup, has := session.setup.support.?
			if !has || !session.setup.use_support_hand {
				continue
			}
			contact = sup.contact
		}
		at := held.pos + weapon.rotate(held.rot, contact)
		center, _, visible := project3(c, at)
		if !visible {
			continue
		}
		for k in 0 ..< 3 {
			from, to, shown := weapon_grip_arrow(c, support, k)
			if !shown {
				continue
			}
			width := max(2, px(2.5))
			if wv.drag == .Grip && wv.grip_support == support && wv.grip_axis == k {
				width *= 1.6
			}
			stroke(from, to, width, to_fcolor(colors[k]))
			disc(to, width * 1.8, to_fcolor(colors[k]))
		}
		disc(center, max(3, px(5)), to_fcolor(support ? t.warning : t.accent_text))
		if wv.drag == .Grip && wv.grip_support == support {
			unit: weapon.Vec3
			unit[wv.grip_axis] = wv.grip_amount
			moved, _, ok_moved := project3(c, held.pos + weapon.rotate(held.rot, contact + unit))
			if ok_moved {
				stroke(center, moved, max(1, px(1.5)), to_fcolor(t.text))
				disc(moved, max(3, px(5)), to_fcolor(t.text))
			}
		}
	}
}
