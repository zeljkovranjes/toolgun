package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import clay "../vendor/clay"
import "raster"

// The Rigger's preview: the character's mesh drawn by the software
// rasterizer (as the Retargeter's is), with the centerline, the points and,
// once generated, the bones over it. Points and the centerline drag to adjust;
// in the test step joints drag to bend their bones. Canonical space: X left,
// Y up, Z forward, centimetres.

// What the rasterizer needs of the character, made once in the job that
// reads it: each raster vertex is a character vertex with one uv and one
// material (vertices are split where corners differ), drawn from where the
// character vertex is posed.
Rigger_Mesh :: struct {
	vertex_count:      int,
	control:           []i32,
	uvs:               [][2]f32,
	tints:             [][4]f32,
	two_sided:         []bool,
	triangles:         [][3]i32,
	triangle_material: []u16,
	// Each triangle's character vertices, for normals.
	corners:           [][3]i32,
	materials:         []raster.Material,
	textures:          []raster.Texture,
	rest:              [][3]f32,
	lo, hi:            [3]f32,
}

// Builds the preview's mesh in the job's arena.
rigger_mesh_build :: proc(character: ^domain.Rig_Character, images: []domain.Image) -> (m: Rigger_Mesh) {
	vertices, corners := 0, 0
	for mesh in character.meshes {
		vertices += len(mesh.vertices)
		corners += len(mesh.triangles)
	}
	m.vertex_count = vertices
	m.rest = make([][3]f32, vertices)
	m.lo, m.hi = {max(f32), max(f32), max(f32)}, {min(f32), min(f32), min(f32)}
	plain := len(character.materials)
	m.textures = make([]raster.Texture, len(character.materials))
	m.materials = make([]raster.Material, plain + 1)
	for mat, i in character.materials {
		if i < len(images) && images[i].width > 0 {
			m.textures[i] = raster.texture_make(images[i].pixels, images[i].width, images[i].height)
			if len(m.textures[i].levels) > 0 {
				m.materials[i].texture = &m.textures[i]
			}
		}
		switch {
		case mat.translucent:
			m.materials[i].blend = .Blend
		case mat.alpha_test:
			m.materials[i].blend, m.materials[i].cutoff = .Mask, mat.alpha_cutoff
		}
		m.materials[i].two_sided = mat.double_sided
	}
	control := make([dynamic]i32, 0, vertices)
	uvs := make([dynamic][2]f32, 0, vertices)
	tints := make([dynamic][4]f32, 0, vertices)
	two_sided := make([dynamic]bool, 0, vertices)
	m.triangles = make([][3]i32, corners / 3)
	m.triangle_material = make([]u16, corners / 3)
	m.corners = make([][3]i32, corners / 3)
	Key :: struct {
		vertex:   i32,
		u, v:     f32,
		material: i32,
	}
	split := make(map[Key]i32)
	base, tri := 0, 0
	for mesh in character.meshes {
		for p, i in mesh.vertices {
			m.rest[base + i] = p
			m.lo, m.hi = linalg.min(m.lo, p), linalg.max(m.hi, p)
		}
		has_uv := len(mesh.corner_uvs) == len(mesh.triangles)
		clear(&split)
		for t := 0; t + 2 < len(mesh.triangles); t += 3 {
			material := -1
			if t / 3 < len(mesh.triangle_materials) {
				material = int(mesh.triangle_materials[t / 3])
			}
			if material < 0 || material >= plain {
				material = plain
			}
			tint := [4]f32{-1, -1, -1, 1}
			if material < plain {
				if c, ok := character.materials[material].color_factor.?; ok {
					tint = {c.r, c.g, c.b, character.materials[material].opacity_factor}
				}
			}
			for k in 0 ..< 3 {
				vertex := i32(base) + mesh.triangles[t + k]
				m.corners[tri][k] = vertex
				uv := has_uv ? [2]f32{mesh.corner_uvs[t + k].x, 1 - mesh.corner_uvs[t + k].y} : {}
				key := Key{vertex, uv.x, uv.y, i32(material)}
				at, found := split[key]
				if !found {
					at = i32(len(control))
					split[key] = at
					append(&control, vertex)
					append(&uvs, uv)
					append(&tints, tint)
					append(&two_sided, material < plain && character.materials[material].double_sided)
				}
				m.triangles[tri][k] = at
			}
			m.triangle_material[tri] = u16(material)
			tri += 1
		}
		base += len(mesh.vertices)
	}
	m.triangles, m.triangle_material, m.corners = m.triangles[:tri], m.triangle_material[:tri], m.corners[:tri]
	m.control, m.uvs, m.tints, m.two_sided = control[:], uvs[:], tints[:], two_sided[:]
	return
}

// The preview's buffers for the session shown, in one arena.
Rigger_View :: struct {
	arena:     virtual.Arena,
	mesh:      ^Rigger_Mesh,
	// Character vertices posed (meshes: the same, one slice per mesh) and
	// their normals; raster vertices on screen and lit.
	posed:     [][3]f32,
	meshes:    [][][3]f32,
	normals:   [][3]f32,
	projected: [][3]f32,
	lit:       [][4]f32,
	// Bones posed, and where the last frame drew bones and points.
	joints:    [][3]f32,
	bone_screen: [][2]f32,
	point_screen: [dynamic][2]f32,
	// Whether posed must be made again; bumped when it was.
	dirty:     bool,
	version:   int,
	// The camera of the last frame drawn, for drags.
	rows:      [3][3]f32,
	scale:     f32,
	center_screen: [2]f32,
	// A drag on the preview: a point (role), the centerline, a joint (its
	// bone index) or the camera; where it was taken and is now.
	drag_role: string,
	drag_line: bool,
	drag_bone: int,
	drag_at:   [3]f32,
	hover_role: string,
	hover_bone: int,
	canvas:    Rigger_Canvas,
}

@(private = "file")
Rigger_Canvas :: struct {
	target:      raster.Target,
	texture:     ^sdl.Texture,
	width:       int,
	height:      int,
	supersample: int,
	key:         [12]f32,
	wireframe:   bool,
	plain:       clay.Color,
	version:     int,
}

@(private = "file")
rigger_pool: struct {
	pool:    raster.Pool,
	started: bool,
}

rigger_view_start :: proc(mesh: ^Rigger_Mesh, w: ^domain.Rig_Wizard) {
	v := &app.rigger.view
	virtual.arena_free_all(&v.arena)
	context.allocator = virtual.arena_allocator(&v.arena)
	v.mesh = mesh
	v.posed = make([][3]f32, mesh.vertex_count)
	v.meshes = make([][][3]f32, len(w.character.meshes))
	base := 0
	for m, i in w.character.meshes {
		v.meshes[i] = v.posed[base:][:len(m.vertices)]
		base += len(m.vertices)
	}
	v.normals = make([][3]f32, mesh.vertex_count)
	v.projected = make([][3]f32, len(mesh.control))
	v.lit = make([][4]f32, len(mesh.control))
	v.point_screen = make([dynamic][2]f32, 0, 128)
	v.joints, v.bone_screen = nil, nil
	v.drag_role, v.drag_line, v.drag_bone = "", false, -1
	v.dirty = true
}

rigger_view_changed :: proc() {
	app.rigger.view.dirty = true
	windows[.Rigger].again = true
}

rigger_view_release :: proc() {
	c := &app.rigger.view.canvas
	if c.texture != nil {
		sdl.DestroyTexture(c.texture)
		c.texture = nil
	}
	c.version = -1
}

// Whether the preview shows the rig posed: in the test step.
@(private = "file")
showing_pose :: proc() -> bool {
	s := &app.rigger
	return s.wizard != nil && s.wizard.rig != nil && s.open == .Test
}

// Poses the mesh when what it shows changed.
@(private = "file")
view_update :: proc() {
	s := &app.rigger
	v := &s.view
	if v.mesh == nil || !v.dirty {
		return
	}
	v.dirty = false
	v.version += 1
	w := s.wizard
	if w != nil && w.rig != nil {
		if len(v.joints) != len(w.rig.bones) {
			context.allocator = virtual.arena_allocator(&v.arena)
			v.joints = make([][3]f32, len(w.rig.bones))
			v.bone_screen = make([][2]f32, len(w.rig.bones))
		}
		s.pose_error = ""
		if showing_pose() {
			s.pose_error = rw_pose(w, s.pose, s.bends[:], v.meshes, v.joints)
		}
		if !showing_pose() || s.pose_error != "" {
			copy(v.posed, v.mesh.rest)
			for b, i in w.rig.bones {
				v.joints[i] = b.position
			}
		}
	} else {
		copy(v.posed, v.mesh.rest)
		v.joints = nil
	}
	for &n in v.normals {
		n = {}
	}
	for c in v.mesh.corners {
		n := linalg.cross(v.posed[c[1]] - v.posed[c[0]], v.posed[c[2]] - v.posed[c[0]])
		v.normals[c[0]] += n
		v.normals[c[1]] += n
		v.normals[c[2]] += n
	}
	for &n in v.normals {
		n = linalg.normalize0(n)
	}
}

// The camera's axes in canonical space: right, up and towards the viewer.
// Front looks at the character's face (+Z), so its left (+X) is on the right.
rigger_camera_rows :: proc(camera: Camera) -> [3][3]f32 {
	yaw, pitch: f32
	switch camera.angle {
	case .Front:
	case .Side:
		yaw = -math.PI / 2
	case .Free:
		yaw, pitch = camera.yaw, camera.pitch
	}
	left := [3]f32{1, 0, 0}
	forward := [3]f32{0, 0, 1}
	up := [3]f32{0, 1, 0}
	right := math.cos(yaw) * left - math.sin(yaw) * forward
	toward := math.sin(yaw) * left + math.cos(yaw) * forward
	u := math.cos(pitch) * up - math.sin(pitch) * toward
	toward = math.sin(pitch) * up + math.cos(pitch) * toward
	return {right, u, toward}
}

// The point the preview centres on: the body's middle, or the joint looked at.
@(private = "file")
view_center :: proc() -> [3]f32 {
	s := &app.rigger
	v := &s.view
	center := (v.mesh.lo + v.mesh.hi) / 2
	if s.look_role == "" {
		return center
	}
	if w := s.wizard; w != nil && w.rig != nil && len(v.joints) == len(w.rig.bones) {
		for b, i in w.rig.bones {
			if b.role == s.look_role {
				return v.joints[i]
			}
		}
	}
	if p, ok := domain.rig_anatomy_find(s.wizard.anatomy, s.look_role); ok {
		return p.position
	}
	return center
}

@(private = "file")
view_fit :: proc(camera: Camera, box: clay.BoundingBox) -> (origin: [2]f32, scale: f32) {
	v := &app.rigger.view
	size := v.mesh.hi - v.mesh.lo
	across := camera.angle == .Front ? size.x : camera.angle == .Side ? size.z : math.sqrt(size.x * size.x + size.z * size.z)
	scale = min(box.height * 0.86 / max(size.y, 1e-3), box.width * 0.9 / max(across, 1e-3)) * camera.zoom
	return {box.x + box.width / 2, box.y + box.height / 2}, scale
}

@(private = "file")
to_screen :: proc(p: [3]f32) -> [2]f32 {
	v := &app.rigger.view
	d := p - view_center()
	return v.center_screen + {linalg.dot(v.rows[0], d), -linalg.dot(v.rows[1], d)} * v.scale
}

// A pointer movement on screen as a movement in the view's plane.
@(private = "file")
screen_delta :: proc(d: [2]f32) -> [3]f32 {
	v := &app.rigger.view
	if v.scale <= 0 {
		return {}
	}
	return (v.rows[0] * d.x - v.rows[1] * d.y) / v.scale
}

Rigger_Draw :: struct {}

// The centre column: toolbar, preview and legend.
rigger_center :: proc() {
	s := &app.rigger
	t := ui.theme
	camera := &s.camera
	view_update()
	if clay.UI()({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}}) {
		if clay.UI()({layout = {sizing = {grow(), fixed(36)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_1), childAlignment = {y = .Center}}, backgroundColor = t.surface}) {
			angle := int(camera.angle)
			if segmented("rigger-angle", RIGGER_ANGLES[:], &angle) {
				camera.angle = View_Angle(angle)
			}
			_ = checkbox("rigger-show-mesh", &camera.show_mesh)
			label("Mesh", t.text, SIZE_SMALL, wrap = .None)
			_ = checkbox("rigger-show-points", &rigger_show_points)
			label("Points", t.text, SIZE_SMALL, wrap = .None)
			has_rig := s.wizard != nil && s.wizard.rig != nil
			_ = checkbox("rigger-show-bones", &camera.show_bones, enabled = has_rig)
			label("Bones", has_rig ? t.text : t.disabled, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("rigger-reset-view", "Reset", size = SIZE_SMALL) {
				keep := camera^
				camera^ = CAMERA_DEFAULT
				camera.show_mesh, camera.show_bones = keep.show_mesh, keep.show_bones
				s.look_role = ""
			}
		}
		canvas := clay.ID("rigger-canvas")
		focused := s.view.mesh != nil && s.wizard != nil && focusable(canvas)
		if s.view.mesh != nil && s.wizard != nil {
			if ui.pressed && hovered(canvas) {
				focus_on(canvas)
			}
			if focused {
				view_keys(camera)
			}
			rigger_input(canvas)
		}
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Rigger_Draw{}
		if clay.UI(clay.ID("rigger-viewport"))({
			layout = {sizing = {grow(), grow()}},
			backgroundColor = t.viewport,
			border = action_focus(ui.dragging || focused),
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				rigger_overlay()
			}
		}
		if s.wizard != nil {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_1), layoutDirection = .TopToBottom, childGap = pxu(4)}, backgroundColor = t.surface}) {
				rigger_legend()
			}
		}
	}
}

// The preview from the keyboard (rule KM1): arrows orbit, + and - zoom.
@(private = "file")
view_keys :: proc(camera: ^Camera) {
	turn: [2]f32
	switch {
	case key_pressed(sdl.K_LEFT):
		turn.x = 1
	case key_pressed(sdl.K_RIGHT):
		turn.x = -1
	case key_pressed(sdl.K_UP):
		turn.y = -1
	case key_pressed(sdl.K_DOWN):
		turn.y = 1
	case key_pressed(sdl.K_EQUALS), key_pressed(sdl.K_KP_PLUS), key_pressed(sdl.K_PLUS):
		camera.zoom = clamp(camera.zoom * 1.25, 0.2, 12)
	case key_pressed(sdl.K_MINUS), key_pressed(sdl.K_KP_MINUS):
		camera.zoom = clamp(camera.zoom / 1.25, 0.2, 12)
	}
	if turn == {} {
		return
	}
	if camera.angle != .Free {
		camera.yaw, camera.pitch = camera.angle == .Side ? -math.PI / 2 : 0, 0
		camera.angle = .Free
	}
	camera.yaw += turn.x * math.PI / 12
	camera.pitch = clamp(camera.pitch + turn.y * math.PI / 12, -1.45, 1.45)
}

@(private = "file")
RIGGER_ANGLES := [?]string{"Front", "Side", "Orbit"}

@(private = "file")
rigger_show_points := true

// What the preview says when it has nothing to show, and the point or bone
// under the pointer.
@(private = "file")
rigger_overlay :: proc() {
	s := &app.rigger
	t := ui.theme
	v := &s.view
	if s.wizard == nil {
		text := "Drop a character here, or choose a file (Ctrl+O)."
		if s.loading != nil {
			text = "Reading…"
		}
		if clay.UI()({layout = {sizing = {fit(), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
			muted(text)
		}
		return
	}
	name, detail := "", ""
	switch {
	case v.hover_role != "":
		name = presenters.rig_role_label(v.hover_role)
		if p, ok := domain.rig_anatomy_find(s.wizard.anatomy, v.hover_role); ok {
			detail = presenters.RIG_POINT_STATUS_WORDS[presenters.rig_point_status(p)]
		}
	case v.hover_bone >= 0 && s.wizard.rig != nil && v.hover_bone < len(s.wizard.rig.bones):
		b := s.wizard.rig.bones[v.hover_bone]
		name, detail = presenters.rig_role_label(b.role), b.name
	}
	if name != "" {
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1), layoutDirection = .TopToBottom},
			floating = {attachTo = .Root, offset = ui.pointer + {px(14), px(10)}, zIndex = 30, pointerCaptureMode = .Passthrough},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border_strong, width = clay.BorderOutside(1)},
		}) {
			label(name, t.text, SIZE_SMALL, .Semibold, .None)
			label(detail, t.text_muted, SIZE_SMALL, wrap = .None)
		}
	}
}

// The colours and shapes, and what a drag does in this step.
@(private = "file")
rigger_legend :: proc() {
	s := &app.rigger
	t := ui.theme
	item :: proc() -> clay.ElementDeclaration {
		return {layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_1), childAlignment = {y = .Center}}}
	}
	if colorblind {
		if row(SPACE_3) {
			for name, group in presenters.ROLE_GROUP_NAMES {
				if clay.UI()(item()) {
					swatch(t.bones[group], 8)
					label(name, t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
		}
	}
	hint := "Drag a point to move it"
	if showing_pose() {
		hint = "Drag a joint to pose it"
	} else if s.wizard.step == .Centerline && s.camera.angle == .Front {
		hint = "Drag a point or the centerline"
	} else if !rigger_show_points {
		hint = "Arrows to orbit · + / − to zoom"
	}
	label(fmt.tprintf("%s   ·   Drag background to orbit   ·   Wheel to zoom", hint), t.text_muted, SIZE_SMALL)
}

// Wheel zoom; a press on a point, the centerline or a joint drags it, on
// empty space orbits.
@(private = "file")
rigger_input :: proc(canvas: clay.ElementId) {
	s := &app.rigger
	v := &s.view
	w := s.wizard
	camera := &s.camera
	over := hovered(canvas)
	posing := showing_pose()
	editable := !posing && s.working == nil
	if over && ui.wheel.y != 0 {
		camera.zoom = clamp(camera.zoom * math.pow(1.15, ui.wheel.y), 0.2, 12)
		ui.wheel = {}
	}
	// What is under the pointer, from where the last frame drew it.
	v.hover_role, v.hover_bone = "", -1
	if over && !camera.dragging {
		best := px(9) * px(9)
		if posing && camera.show_bones {
			for p, i in v.bone_screen {
				if w.rig.bones[i].parent >= 0 && domain.rig_geometry_can_pose(w.rig, i) && linalg.length2(p - ui.pointer) < best {
					best, v.hover_bone = linalg.length2(p - ui.pointer), i
				}
			}
		} else if rigger_show_points {
			n := 0
			for p in w.anatomy.points {
				if p.role == "Root" || !point_shown(p.role) {
					continue
				}
				if n < len(v.point_screen) && linalg.length2(v.point_screen[n] - ui.pointer) < best {
					best, v.hover_role = linalg.length2(v.point_screen[n] - ui.pointer), p.role
				}
				n += 1
			}
		}
	}
	line_x := to_screen({w.anatomy.symmetry_plane_x, 0, 0}).x
	on_line := editable && w.step == .Centerline && camera.angle == .Front && v.hover_role == "" && abs(ui.pointer.x - line_x) < px(6)
	if ui.pressed && over {
		camera.dragging, camera.moved = true, false
		camera.press, camera.last = ui.pointer, ui.pointer
		v.drag_role, v.drag_line, v.drag_bone = "", false, -1
		switch {
		case v.hover_bone >= 0:
			v.drag_bone = v.hover_bone
			s.selected_bone = w.rig.bones[v.hover_bone].role
		case v.hover_role != "" && editable:
			v.drag_role = v.hover_role
			v.drag_at = domain.rig_anatomy_get(w.anatomy, v.hover_role)
			s.selected_point = v.hover_role
		case v.hover_role != "":
			s.selected_point = v.hover_role
		case on_line:
			v.drag_line = true
			v.drag_at = {w.anatomy.symmetry_plane_x, 0, 0}
		}
	}
	if camera.dragging && ui.down {
		d := ui.pointer - camera.last
		if linalg.length(ui.pointer - camera.press) > px(3) {
			camera.moved = true
		}
		switch {
		case v.drag_role != "":
			v.drag_at += screen_delta(d)
			rigger_view_changed()
		case v.drag_line:
			v.drag_at.x += screen_delta(d).x
			rigger_view_changed()
		case v.drag_bone >= 0:
			bone := v.drag_bone
			parent := w.rig.bones[bone].parent
			for parent >= 0 && !domain.rig_geometry_can_pose(w.rig, parent) {
				parent = w.rig.bones[parent].parent
			}
			if camera.moved && parent >= 0 && d != {} {
				from := v.joints[bone] - v.joints[parent]
				rw_bend(w, s.pose, &s.bends, parent, from, from + screen_delta(d))
				rigger_view_changed()
			}
		case camera.moved:
			if camera.angle != .Free {
				camera.yaw, camera.pitch = camera.angle == .Side ? -math.PI / 2 : 0, 0
				camera.angle = .Free
			}
			camera.yaw -= d.x * 0.01
			camera.pitch = clamp(camera.pitch + d.y * 0.01, -1.45, 1.45)
		}
		camera.last = ui.pointer
	}
	if ui.released && camera.dragging {
		switch {
		case v.drag_role != "" && camera.moved:
			rigger_move_point(v.drag_role, v.drag_at)
		case v.drag_line && camera.moved:
			rigger_move_centerline(v.drag_at.x)
		}
		v.drag_role, v.drag_line, v.drag_bone = "", false, -1
		camera.dragging, camera.moved = false, false
	}
}

// Whether a point shows in the step open: the hands' points from the hands
// step on, the body's always.
@(private = "file")
point_shown :: proc(role: string) -> bool {
	s := &app.rigger
	if presenters.rig_role_is_hand_point(role) {
		return s.wizard.step != .Centerline && s.wizard.step != .Body
	}
	return true
}

// Turns a bone about the view's axis (the keyboard's bend): its child
// swings by the angle, as a drag would move it.
rigger_bend_by :: proc(role: string, angle: f32) {
	s := &app.rigger
	v := &s.view
	w := s.wizard
	if w == nil || w.rig == nil || len(v.joints) != len(w.rig.bones) {
		return
	}
	bone := -1
	for b, i in w.rig.bones {
		if b.role == role {
			bone = i
		}
	}
	child := -1
	for b, i in w.rig.bones {
		if b.parent == bone && b.deform {
			child = i
			break
		}
	}
	if bone < 0 || child < 0 {
		return
	}
	rows := rigger_camera_rows(s.camera)
	from := v.joints[child] - v.joints[bone]
	rw_bend(w, s.pose, &s.bends, bone, from, domain.rig_rotate(domain.rig_q_axis_angle(rows[2], angle), from))
	rigger_view_changed()
}

// Draws the preview into its box: floor, mesh, centerline, points, bones.
rigger_draw :: proc(box: clay.BoundingBox) {
	s := &app.rigger
	v := &s.view
	t := ui.theme
	w := s.wizard
	if v.mesh == nil || w == nil || box.width <= 0 || box.height <= 0 {
		return
	}
	v.rows = rigger_camera_rows(s.camera)
	v.center_screen, v.scale = view_fit(s.camera, box)
	center := view_center()

	// The floor: a grid on the ground under the character.
	floor := to_fcolor(t.floor)
	reach := max(v.mesh.hi.y - v.mesh.lo.y, 1) * 0.6
	mid := (v.mesh.lo + v.mesh.hi) / 2
	for i in 0 ..= 8 {
		f := (f32(i) / 8 * 2 - 1) * reach
		ground := [3]f32{mid.x, v.mesh.lo.y, mid.z}
		stroke(to_screen(ground + {f, 0, -reach}), to_screen(ground + {f, 0, reach}), 1, floor)
		stroke(to_screen(ground + {-reach, 0, f}), to_screen(ground + {reach, 0, f}), 1, floor)
	}
	if s.camera.show_mesh {
		draw_rigger_mesh(box, center)
	}

	// The centerline: through X, from the feet to the top of the head.
	x := v.drag_line ? v.drag_at.x : w.anatomy.symmetry_plane_x
	if s.camera.angle != .Side {
		a := to_screen({x, v.mesh.lo.y - reach * 0.05, mid.z})
		b := to_screen({x, v.mesh.hi.y + reach * 0.05, mid.z})
		line_color := to_fcolor(w.step == .Centerline ? t.accent_text : t.text_muted)
		dashes := 24
		for i in 0 ..< dashes {
			if i % 2 == 0 {
				stroke(linalg.lerp(a, b, f32(i) / f32(dashes)), linalg.lerp(a, b, f32(i + 1) / f32(dashes)), max(1, px(2)), line_color)
			}
		}
		if w.step == .Centerline && s.camera.angle == .Front {
			disc(a, px(5), line_color)
			disc(b, px(5), line_color)
		}
	}

	// Bones: a line from each to its parent, a disc at each joint.
	if w.rig != nil && s.camera.show_bones && len(v.joints) == len(w.rig.bones) {
		for _, i in w.rig.bones {
			v.bone_screen[i] = to_screen(v.joints[i])
		}
		// Only bones that pose show (helpers and IK targets of a reference rig
		// do not), each joined to its nearest shown ancestor.
		for b, i in w.rig.bones {
			if !domain.rig_geometry_can_pose(w.rig, i) {
				continue
			}
			parent := b.parent
			for parent >= 0 && !domain.rig_geometry_can_pose(w.rig, parent) {
				parent = w.rig.bones[parent].parent
			}
			if parent >= 0 {
				role := w.rig.bones[parent].role
				active := s.selected_bone != "" && (role == s.selected_bone || b.role == s.selected_bone) || i == v.hover_bone
				studio_bone(v.bone_screen[parent], v.bone_screen[i], to_fcolor(t.bones[presenters.rig_role_group(role)]), active)
			}
		}
		for b, i in w.rig.bones {
			if !domain.rig_geometry_can_pose(w.rig, i) {
				continue
			}
			disc(v.bone_screen[i], px(3), to_fcolor(t.bones[presenters.rig_role_group(b.role)]))
			if b.role == s.selected_bone || i == v.hover_bone || b.role == s.look_role {
				ring(v.bone_screen[i], px(7), max(1.5, px(2)), to_fcolor(b.role == s.look_role || b.role == s.selected_bone ? t.focus : t.text))
			}
		}
	}

	// Points: a disc in their part's colour, a ring round those to check,
	// the focus colour round the selected one.
	clear(&v.point_screen)
	if rigger_show_points && !showing_pose() {
		for p in w.anatomy.points {
			if p.role == "Root" || !point_shown(p.role) {
				continue
			}
			at := p.role == v.drag_role ? v.drag_at : p.position
			screen := to_screen(at)
			append(&v.point_screen, screen)
			color := to_fcolor(t.bones[presenters.rig_role_group(p.role)])
			r := presenters.rig_role_is_finger(p.role) ? px(3) : px(4)
			if presenters.rig_point_status(p) == .Check {
				ring(screen, r + px(3), max(1, px(1.5)), to_fcolor(t.text))
			}
			if show_emission && (p.role == s.selected_point || p.role == v.hover_role) {
				disc(screen, r + px(6), {color.r, color.g, color.b, 0.18})
			}
			disc(screen, r, color)
			if p.role == s.selected_point || p.role == v.hover_role || p.role == s.look_role {
				ring(screen, r + px(6), max(1.5, px(2)), to_fcolor(p.role == v.hover_role && p.role != s.selected_point ? t.text : t.focus))
			}
		}
	}
	studio_axes(box, v.rows)
	studio_mesh_stats(box, len(v.mesh.triangles))
}

@(private = "file")
SUPERSAMPLE_PIXELS :: 8_000_000

// The mesh, drawn into an image once per change of pose or camera, then once
// more supersampled when still.
@(private = "file")
draw_rigger_mesh :: proc(box: clay.BoundingBox, center: [3]f32) {
	s := &app.rigger
	v := &s.view
	c := &v.canvas
	key := [12]f32{v.rows[0].x, v.rows[0].y, v.rows[0].z, v.rows[1].x, v.rows[1].y, v.rows[1].z, v.scale, center.x, center.y, center.z, box.width, box.height}
	key[0] += box.x * 1e-7 + box.y * 1e-9
	width, height := int(math.ceil(box.width)), int(math.ceil(box.height))
	supersample := 1
	if key == c.key && c.version == v.version && c.texture != nil && c.wireframe == ui.wireframe && c.plain == ui.theme.mesh && c.target.graphite == ui.graphite {
		if c.supersample == 1 && width * height * 4 <= SUPERSAMPLE_PIXELS {
			supersample = 2
		} else {
			show_rigger_canvas(box)
			return
		}
	} else {
		windows[.Rigger].again = true
	}
	if !rigger_pool.started {
		raster.pool_init(&rigger_pool.pool)
		rigger_pool.started = true
	}
	ss := f32(supersample)
	width, height = width * supersample, height * supersample
	if width != c.width || height != c.height || c.texture == nil {
		if c.texture != nil {
			sdl.DestroyTexture(c.texture)
		}
		c.texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STREAMING, i32(width), i32(height))
		if c.texture == nil {
			return
		}
		_ = sdl.SetTextureBlendMode(c.texture, sdl.BLENDMODE_BLEND_PREMULTIPLIED)
		_ = sdl.SetTextureScaleMode(c.texture, .LINEAR)
		delete(c.target.color)
		delete(c.target.depth)
		c.width, c.height = width, height
		c.target = {width = width, height = height, color = make([]u32, width * height), depth = make([]f32, width * height)}
	}
	plain := ui.theme.mesh
	default_tint := [4]f32{srgb_to_linear(plain.r / 255), srgb_to_linear(plain.g / 255), srgb_to_linear(plain.b / 255), 1}
	c.wireframe, c.plain = ui.wireframe, plain
	c.target.graphite = ui.graphite
	c.target.wire = ui.wireframe ? 0.6 * ss * ui.scale : 0
	corner := [2]f32{box.x, box.y}
	m := v.mesh
	for vertex, i in m.control {
		p := v.posed[vertex]
		d := p - center
		screen := (v.center_screen + {linalg.dot(v.rows[0], d), -linalg.dot(v.rows[1], d)} * v.scale - corner) * ss
		v.projected[i] = {screen.x, screen.y, linalg.dot(v.rows[2], d)}
		n := v.normals[vertex]
		facing := [3]f32{linalg.dot(v.rows[0], n), linalg.dot(v.rows[1], n), linalg.dot(v.rows[2], n)}
		if m.two_sided[i] && facing.z < 0 {
			facing = -facing
		}
		tint := m.tints[i]
		if tint.r < 0 {
			tint = default_tint
		}
		if ui.graphite {
			tint = {0.14, 0.165, 0.205, tint.a}
		}
		v.lit[i] = studio_light(facing, tint)
	}
	raster.draw(&rigger_pool.pool, c.target, {screen = v.projected, uv = m.uvs, color = v.lit, triangles = m.triangles, material = m.triangle_material, materials = m.materials})
	_ = sdl.UpdateTexture(c.texture, nil, raw_data(c.target.color), i32(width * 4))
	c.key, c.version, c.supersample = key, v.version, supersample
	show_rigger_canvas(box)
}

@(private = "file")
show_rigger_canvas :: proc(box: clay.BoundingBox) {
	c := &app.rigger.view.canvas
	if c.texture == nil {
		return
	}
	ss := f32(c.supersample)
	destination := sdl.FRect{box.x, box.y, f32(c.width) / ss, f32(c.height) / ss}
	_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &destination)
}
