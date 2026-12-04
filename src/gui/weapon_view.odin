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
// Human holding the weapon as the grip was fitted, where dragging the
// arrows on the Grip page moves a hand along the weapon.

Weapon_View_Draw :: struct {}

@(private = "file")
Weapon_Drag :: enum {
	None,
	Orbit,
	Eye,
	Grip,
}

@(private = "file")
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
	// What the preview keeps for the shown read: textures, materials and
	// the character's mesh, made again for another read.
	arena:        virtual.Arena,
	built_for:    ^Job,
	textures:     []raster.Texture,
	materials:    []raster.Material,
	character:    Rig_View,
	has_character: bool,
	character_of: []int,
	texture:      ^sdl.Texture,
	target:       raster.Target,
}

@(private = "file")
GRIP_ARROW :: f32(4)
@(private = "file")
NEAR :: f32(0.5)

weapon_view_busy :: proc() -> bool {
	return wv.playing && app.weapon.shown != nil
}

weapon_view_release :: proc() {
	wv.playing = false
	if wv.texture != nil {
		sdl.DestroyTexture(wv.texture)
		wv.texture = nil
	}
}

weapon_view_reset :: proc() {
	wv.yaw, wv.pitch, wv.zoom = math.to_radians(f32(-40)), math.to_radians(f32(12)), 1
}

// Plays a clip of the file in first person.
weapon_view_play :: proc(name: string) {
	wv.clip = strings.clone(name, ui.ctx.allocator)
	wv.first, wv.playing, wv.time = 0, true, 0
	windows[.Weapon].again = true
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
	if clay.UI(clay.ID("weapon-view"))({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom}}) {
		if row(SPACE_3) {
			heading("Preview")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			_ = segmented("weapon-view-mode", {"First person", "Third person"}, &wv.first)
		}
		if wv.first == 0 {
			weapon_eye_toolbar()
		}
		weapon_canvas()
		weapon_view_legend()
	}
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
	if row(SPACE_2) {
		label("Eye", t.text, SIZE_SMALL, .Semibold, .None)
		for k in Weapon_Eye_Field.X ..= Weapon_Eye_Field.Z {
			eye_field("weapon-eye", &s.eye[k], names[k], u32(k))
		}
		label("in", t.text_muted, SIZE_SMALL, wrap = .None)
		if clay.UI()({layout = {sizing = {fixed(px(SPACE_2)), fit()}}}) {}
		for k in Weapon_Eye_Field.Pitch ..= Weapon_Eye_Field.Roll {
			eye_field("weapon-eye", &s.eye[k], names[k], u32(k))
		}
		label("°", t.text_muted, SIZE_SMALL, wrap = .None)
	}
	if row(SPACE_2) {
		eye_field("weapon-eye", &s.eye[.Fov], names[.Fov], u32(Weapon_Eye_Field.Fov))
		label("° across", t.text_muted, SIZE_SMALL, wrap = .None)
		_ = segmented("weapon-eye-mode", {"Drag turns", "Drag moves"}, &wv.eye_mode)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			session := weapon_session()
			source := s.eye_manual ? "placed by hand" : (session != nil && session.has_eye ? session.eye_auto_source : "")
			label(source, t.text_muted, SIZE_SMALL)
		}
		if button("weapon-eye-reset", "Reset to automatic", enabled = s.eye_manual || s.fov_manual) {
			weapon_eye_reset()
		}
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
	if ui.pressed && over {
		wv.drag, wv.last = .Orbit, ui.pointer
		if wv.first == 0 {
			wv.drag = .Eye
		} else if Weapon_Page(s.page) == .Grip && has_camera {
			if support, axis, hit := weapon_grip_hit(camera, ui.pointer); hit {
				wv.drag, wv.grip_support, wv.grip_axis, wv.grip_amount = .Grip, support, axis, 0
			}
		}
	}
	if wv.drag != .None {
		if !ui.down {
			if wv.drag == .Grip && abs(wv.grip_amount) > 0.05 {
				axis: weapon.Vec3
				axis[wv.grip_axis] = wv.grip_amount
				weapon_grip_move(wv.grip_support, axis)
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
			}
		}
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Weapon_View_Draw{}
	if clay.UI(clay.ID("weapon-viewport"))({
		layout = {sizing = {grow(), grow()}},
		backgroundColor = t.viewport,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border, width = clay.BorderOutside(1)},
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
			case wv.first == 0 && !s.shown.weapon.preview.has_fp:
				text = "The file has no first-person arms: the viewmodel is the weapon alone, placed by the hold."
			case wv.first == 1 && session != nil && !session.has_grip:
				text = "No grip was found, so the weapon is not held."
			}
			if text != "" {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(520)}), fit()}, padding = pad(SPACE_3, SPACE_2)}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}, backgroundColor = t.raised, cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
					label(text, t.text, SIZE_BODY)
				}
			}
			hint := "Drag to orbit · wheel to zoom"
			switch {
			case wv.first == 0:
				hint = wv.eye_mode == 0 ? "Drag turns the eye · Shift+drag moves it · wheel moves forward" : "Drag moves the eye · wheel moves forward"
			case Weapon_Page(s.page) == .Grip:
				hint = "Drag an arrow to move a hand · drag elsewhere to orbit"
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
				label(name != "" ? name : "rest pose", t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			label("The frame is the 16:9 screen the viewmodel is baked for.", t.text_muted, SIZE_SMALL, wrap = .None)
		} else {
			if Weapon_Page(app.weapon.page) == .Grip {
				swatch(t.accent_text, "Firing hand")
				swatch(t.warning, "Support hand")
				swatch(t.error, "Forward")
				swatch(t.success, "Side")
				swatch(t.info, "Up")
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if s := app.weapon.shown; s != nil && s.ok && s.weapon.preview.character_note != "" {
				label(s.weapon.preview.character_note, t.text_muted, SIZE_SMALL)
			}
			if link("weapon-view-reset", "Reset view", size = SIZE_SMALL) {
				weapon_view_reset()
			}
		}
	}
}

// The clip first person plays: the one chosen, else the idle's.
@(private = "file")
weapon_view_clip_name :: proc(session: ^usecases.Weapon_Session) -> string {
	if wv.clip != "" {
		return wv.clip
	}
	if b, ok := session.setup.weapon_animations[.Idle]; ok {
		return b.clip
	}
	return ""
}

// ---- the cameras ------------------------------------------------------------------------------

@(private = "file")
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
		if !read {
			if !session.has_eye {
				return
			}
			eye, angles, fov = session.eye_auto.pos, weapon.eye_angles(session.eye_auto.rot), weapon.EYE_DEFAULT_FOV
		}
		q := weapon.eye_rotation(angles)
		c.pos = eye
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

// ---- drawing ----------------------------------------------------------------------------------

@(private = "file")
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
	if wv.built_for == s.shown {
		return
	}
	wv.built_for = s.shown
	virtual.arena_free_all(&wv.arena)
	allocator := virtual.arena_allocator(&wv.arena)
	p := &s.shown.weapon.preview
	wv.textures = make([]raster.Texture, len(p.images), allocator)
	wv.materials = make([]raster.Material, len(p.images) + 1, allocator)
	for image, k in p.images {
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
	if wv.first == 0 {
		if !p.has_fp {
			return
		}
		fp := &p.fp
		skeleton := &fp.asset.skeleton
		world := skeleton.rest_world
		if clip := weapon.find_clip(&fp.asset, weapon_view_clip_name(session)); clip != nil {
			frames := weapon.frame_count(clip^)
			if frames > 0 && clip.bones == len(skeleton.bones) {
				fps := clip.fps > 0 ? clip.fps : 30
				f := int(wv.time * fps) % frames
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
		add_tri_mesh(&b, c, mesh, fp.triangles, positions, plain, t)
	} else {
		pose := &session.reference
		if session.has_grip {
			pose = &session.grip.posed
		}
		world := weapon.pose_world_of(pose)
		if wv.has_character {
			view := &wv.character
			base := u16(len(materials))
			append(&materials, ..view.materials)
			bones := view.source.skeleton.bones
			for bone, i in bones {
				if j := wv.character_of[i]; j >= 0 && j < len(world) {
					x := world[j]
					view.world[i] = linalg.matrix4_from_trs_f32(x.pos, x.rot, {1, 1, 1})
				} else {
					r := bone.rest
					m := linalg.matrix4_from_trs_f32(r.translation, r.rotation, r.scale)
					view.world[i] = bone.parent >= 0 ? view.world[bone.parent] * m : m
				}
			}
			view_skin(view)
			first := i32(len(b.screen))
			light := linalg.normalize(c.fwd - c.up * 0.3 + c.left * 0.2)
			grey := [4]f32{srgb_to_linear(f32(t.mesh.r) / 255), srgb_to_linear(f32(t.mesh.g) / 255), srgb_to_linear(f32(t.mesh.b) / 255), 1}
			for position, i in view.positions {
				screen, z, visible := project3(c, position)
				append(&b.screen, [3]f32{screen.x - c.frame.x, screen.y - c.frame.y, visible ? 1 / z : -1})
				append(&b.uv, view.uvs[i])
				shade := 0.35 + 0.65 * abs(linalg.dot(view.normals[i], light))
				tint := view.tints[i]
				if tint.r < 0 {
					tint = grey
				}
				append(&b.color, [4]f32{tint.r * shade, tint.g * shade, tint.b * shade, tint.a})
			}
			for tri, k in view.triangles {
				if b.screen[first + tri[0]].z < 0 || b.screen[first + tri[1]].z < 0 || b.screen[first + tri[2]].z < 0 {
					continue
				}
				append(&b.triangles, [3]i32{tri[0] + first, tri[1] + first, tri[2] + first})
				append(&b.material, base + view.triangle_material[k])
			}
		}
		if held, has := weapon_world(session); has {
			mesh := &session.analysis.asset.mesh
			positions := make([][3]f32, len(mesh.positions), context.temp_allocator)
			for p0, v in mesh.positions {
				positions[v] = held.pos + weapon.rotate(held.rot, p0)
			}
			add_tri_mesh(&b, c, mesh, session.analysis.weapon_triangles, positions, plain, t)
		}
	}
	weapon_rasterize(c.frame, &b, materials[:])
	if wv.first == 1 && Weapon_Page(s.page) == .Grip {
		weapon_draw_grips(c, session)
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

// A weapon mesh's triangles, a vertex per corner (its UVs are per corner),
// lit flat and textured by the scene material each names.
@(private = "file")
add_tri_mesh :: proc(b: ^Batch, c: Camera3, mesh: ^weapon.Tri_Mesh, triangles: []int, positions: [][3]f32, plain: u16, t: Palette) {
	light := linalg.normalize(c.fwd - c.up * 0.3 + c.left * 0.2)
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
		shade := 0.35 + 0.65 * abs(linalg.dot(n, light))
		material := plain
		textured := false
		if mesh.triangle_material != nil {
			if m := int(mesh.triangle_material[tri]); m >= 0 && m < int(plain) {
				material = u16(m)
				textured = wv.materials[m].texture != nil
			}
		}
		color := textured ? [4]f32{shade, shade, shade, 1} : [4]f32{grey.r * shade, grey.g * shade, grey.b * shade, 1}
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
	width, height := int(math.ceil(frame.width)), int(math.ceil(frame.height))
	if width <= 0 || height <= 0 || len(b.triangles) == 0 {
		return
	}
	if wv.texture == nil || wv.target.width != width || wv.target.height != height {
		if wv.texture != nil {
			sdl.DestroyTexture(wv.texture)
		}
		wv.texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STREAMING, i32(width), i32(height))
		if wv.texture == nil {
			return
		}
		_ = sdl.SetTextureBlendMode(wv.texture, sdl.BLENDMODE_BLEND_PREMULTIPLIED)
		delete(wv.target.color, ui.ctx.allocator)
		delete(wv.target.depth, ui.ctx.allocator)
		wv.target = {width = width, height = height, color = make([]u32, width * height, ui.ctx.allocator), depth = make([]f32, width * height, ui.ctx.allocator)}
	}
	if !raster_pool.started {
		raster.pool_init(&raster_pool.pool)
		raster_pool.started = true
	}
	raster.draw(&raster_pool.pool, wv.target, {screen = b.screen[:], uv = b.uv[:], color = b.color[:], triangles = b.triangles[:], material = b.material[:], materials = materials})
	_ = sdl.UpdateTexture(wv.texture, nil, raw_data(wv.target.color), i32(width * 4))
	destination := sdl.FRect{frame.x, frame.y, f32(width), f32(height)}
	_ = sdl.RenderTexture(ui.renderer, wv.texture, nil, &destination)
}

// The grips' arrows: forward (red), side (green) and up (blue) on the
// weapon, at each hand's contact; the one dragged shows where it goes.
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
