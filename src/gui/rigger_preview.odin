package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"

import sdl "vendor:sdl3"

import "../domain"
import "../formats/texture"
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
		case !mat.authored_pbr && i < len(images) && images[i].width > 0:
			mode := texture.alpha_mode(images[i])
			if mode == .Mask || domain.rig_material_wants_alpha_test(mat.name) {
				m.materials[i].blend, m.materials[i].cutoff = .Mask, mat.alpha_cutoff
			} else if mode == .Blend {
				m.materials[i].blend = .Blend
			}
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
			if !mesh.hidden {
				m.lo, m.hi = linalg.min(m.lo, p), linalg.max(m.hi, p)
			}
		}
		clear(&split)
		// A mesh the file hides is rigged and not drawn, as in the file.
		for t := 0; !mesh.hidden && t + 2 < len(mesh.triangles); t += 3 {
			material := -1
			if t / 3 < len(mesh.triangle_materials) {
				material = int(mesh.triangle_materials[t / 3])
			}
			if material < 0 || material >= plain {
				material = plain
			}
			tint := [4]f32{-1, -1, -1, 1}
			set := 0
			if material < plain {
				set = character.materials[material].texture_uv[.Color]
				if c, ok := character.materials[material].color_factor.?; ok {
					tint = {c.r, c.g, c.b, character.materials[material].opacity_factor}
				}
			}
			for k in 0 ..< 3 {
				vertex := i32(base) + mesh.triangles[t + k]
				m.corners[tri][k] = vertex
				uv: [2]f32
				if set >= 0 && set < len(mesh.uv_sets) {
					p := mesh.uv_sets[set].values[t + k]
					uv = {p.x, 1 - p.y}
				}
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
	posing:    bool,
	version:   int,
	// The camera of the last frame drawn, for drags.
	rows:      [3][3]f32,
	scale:     f32,
	center_screen: [2]f32,
	center_world: [3]f32,
	pan:          [3]f32,
	panning:      bool,
	hide_floor:   bool,
	hide_line:    bool,
	// A drag on the preview: a point (role), the centerline, a joint (its
	// bone index) or the camera; where it was taken and is now.
	drag_role: string,
	drag_line: bool,
	drag_bone: int,
	drag_parent: int,
	drag_override: Maybe(quaternion128),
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
	key:         Rigger_Frame_Key,
	wireframe:   bool,
	plain:       clay.Color,
	version:     int,
}

@(private = "file")
Rigger_Frame_Key :: struct {
	rows: [3][3]f32,
	center: [3]f32,
	scale, width, height: f32,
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
	rigger_end_drag()
	v.pan, v.center_world, v.scale = {}, {}, 0
	v.hover_role, v.hover_bone = "", -1
	v.dirty = true
}

rigger_view_changed :: proc() {
	app.rigger.view.dirty = true
	windows[.Rigger].again = true
}

rigger_view_release :: proc() {
	rigger_show_points = true
	c := &app.rigger.view.canvas
	if c.texture != nil {
		sdl.DestroyTexture(c.texture)
		c.texture = nil
	}
	delete(c.target.color)
	delete(c.target.depth)
	c^ = {}
	if rigger_pool.started {
		raster.pool_destroy(&rigger_pool.pool)
		rigger_pool = {}
	}
}

// Whether the preview shows the rig posed: in the test step.
@(private)
showing_pose :: proc() -> bool {
	s := &app.rigger
	return s.wizard != nil && s.wizard.rig != nil && s.open == .Test
}

// Poses the mesh when what it shows changed.
@(private = "file")
view_update :: proc() {
	s := &app.rigger
	v := &s.view
	posing := showing_pose()
	if v.mesh == nil || !v.dirty && v.posing == posing {
		return
	}
	// Landmark and centerline edits change only the overlay. Reuse the
	// rest mesh, its normals and the cached raster for those frames.
	update_mesh := posing || v.posing || v.version == 0 || v.scale == 0
	v.dirty, v.posing = false, posing
	w := s.wizard
	s.pose_error = ""
	if w != nil && w.rig != nil {
		if len(v.joints) != len(w.rig.bones) {
			context.allocator = virtual.arena_allocator(&v.arena)
			v.joints = make([][3]f32, len(w.rig.bones))
			v.bone_screen = make([][2]f32, len(w.rig.bones))
		}
		if posing {
			s.pose_error = rw_pose(w, s.pose, s.bends[:], v.meshes, v.joints)
		}
		if !posing || s.pose_error != "" {
			for b, i in w.rig.bones {
				v.joints[i] = b.position
			}
		}
	}
	if !update_mesh {
		return
	}
	v.version += 1
	if !posing || s.pose_error != "" {
		if w.rig != nil && w.rig.adjusted != nil && s.open != .Body && s.open != .Hands {
			for mesh, i in w.rig.adjusted.meshes {
				copy(v.meshes[i], mesh.vertices)
			}
		} else {
			copy(v.posed, v.mesh.rest)
		}
	}
	if s.fixes.dragging {
		for on, i in s.fixes.highlight {
			if on {
				v.posed[i] += s.fixes.delta
			}
		}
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

// Keep the camera pivot on the same vertical axis as the rig's root.
// A tail can extend further behind the character than the body is wide.
@(private = "file")
body_center :: proc() -> [3]f32 {
	s := &app.rigger
	if s.wizard != nil && s.wizard.creature != .None && s.view.mesh.lo.x <= s.view.mesh.hi.x {
		return (s.view.mesh.lo + s.view.mesh.hi) * 0.5
	}
	root := domain.rig_anatomy_get(s.wizard.anatomy, "Root")
	return {root.x, (s.view.mesh.lo.y + s.view.mesh.hi.y) * .5, root.z}
}

@(private = "file")
view_center :: proc(center: [3]f32) -> [3]f32 {
	s := &app.rigger
	v := &s.view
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
view_fit :: proc(camera: Camera, box: clay.BoundingBox, center: [3]f32) -> (origin: [2]f32, scale: f32) {
	v := &app.rigger.view
	// Fit the longer side on either axis without moving the pivot.
	size := 2 * linalg.max(v.mesh.hi - center, center - v.mesh.lo)
	across := camera.angle == .Front ? size.x : camera.angle == .Side ? size.z : math.sqrt(size.x * size.x + size.z * size.z)
	scale = min(box.height * 0.86 / max(size.y, 1e-3), box.width * 0.9 / max(across, 1e-3)) * camera.zoom
	return {box.x + box.width / 2, box.y + box.height / 2}, scale
}

@(private)
to_screen :: proc(p: [3]f32) -> [2]f32 {
	v := &app.rigger.view
	d := p - v.center_world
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

// The left side keeps its full height. At smaller widths the visibility
// switches move into View rather than squeezing the preview off-screen.
rigger_center :: proc(drag_release: bool) {
	s := &app.rigger
	t := ui.theme
	camera := &s.camera
	width := workspace_width()
	if width >= 540 {
		width -= work_dock_width() + 4
	}
	if clay.UI()({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}}) {
		if row, shown := model_list_main(.Rigger, rigger_shown_path(), rigger_none()); shown {
			if row != nil {
				rigger_open_file(row.path)
			}
			return
		}
		rigger_view_header(width)
		canvas := clay.ID("rigger-canvas")
		focused := s.view.mesh != nil && s.wizard != nil && focusable(canvas)
		if s.view.mesh != nil && s.wizard != nil {
			if ui.pressed && hovered(canvas) {
				focus_on(canvas)
			}
			if focused {
				view_keys(camera)
			}
			rigger_input(canvas, drag_release)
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
				rigger_legend(width)
			}
		}
	}
}

rigger_reset_camera :: proc() {
	s := &app.rigger
	keep := s.camera
	s.camera = CAMERA_DEFAULT
	s.camera.show_mesh, s.camera.show_bones = keep.show_mesh, keep.show_bones
	s.look_role, s.view.pan = "", {}
	rigger_end_drag()
}

@(private = "file")
rigger_view_layers :: proc() {
	s := &app.rigger
	t := ui.theme
	has_rig := s.wizard != nil && s.wizard.rig != nil
	_ = checkbox("rigger-show-mesh", &s.camera.show_mesh)
	label("Mesh", t.text, SIZE_SMALL, wrap = .None)
	_ = checkbox("rigger-show-points", &rigger_show_points, enabled = !showing_pose())
	label("Points", showing_pose() ? t.disabled : t.text, SIZE_SMALL, wrap = .None)
	_ = checkbox("rigger-show-bones", &s.camera.show_bones, enabled = has_rig)
	label("Bones", has_rig ? t.text : t.disabled, SIZE_SMALL, wrap = .None)
}

@(private = "file")
rigger_view_header :: proc(width: f32) {
	s := &app.rigger
	t := ui.theme
	if clay.UI()({
		layout = {sizing = {grow(), fixed(32)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_1), childAlignment = {y = .Center}},
		backgroundColor = t.header,
	}) {
		if width >= 610 {
			if clay.UI()({layout = {sizing = {fixed(72), fit()}}}) {
				heading("3D View")
			}
		}
		angle := int(s.camera.angle)
		if segmented("rigger-angle", RIGGER_ANGLES[:], &angle) {
			s.camera.angle = View_Angle(angle)
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if width >= 500 {
			rigger_view_layers()
			if clay.UI()({layout = {sizing = {fixed(SPACE_2), fit()}}}) {}
		}
		if width >= 268 && link("rigger-reset-view", "Reset", size = SIZE_SMALL, plain = true) {
			rigger_reset_camera()
		}
		id := clay.ID("rigger-view-button")
		focused := focusable(id)
		if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
			s.dock.menu = !s.dock.menu
			focus_on(id)
		}
		if clay.UI(id)({
			layout = {sizing = {fit(), fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_1, 0), childGap = pxu(SPACE_1), childAlignment = {y = .Center}},
			backgroundColor = action_fill(id, s.dock.menu, t.widget),
			border = action_focus(focused), cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		}) {
			label("View", t.text, SIZE_SMALL, .Semibold, .None)
			rail_icon(.Down, t.text, 12)
		}
		if s.dock.menu {
			rigger_view_menu(width)
		}
	}
}

@(private = "file")
rigger_view_menu :: proc(width: f32) {
	s := &app.rigger
	t := ui.theme
	if clay.UI(clay.ID("rigger-view-menu"))({
		layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		floating = {attachTo = .Parent, attachment = {element = .RightTop, parent = .RightBottom}, offset = {-px(SPACE_1), px(2)}, zIndex = 20},
		backgroundColor = t.background, cornerRadius = clay.CornerRadiusAll(px(5)),
		border = {color = t.window_border, width = clay.BorderOutside(1)},
	}) {
		if width < 500 {
			if row(SPACE_1) {
				rigger_view_layers()
			}
		}
		if row(SPACE_1) {
			line, floor := !s.view.hide_line, !s.view.hide_floor
			if s.wizard == nil || s.wizard.creature == .None {
				if checkbox("rigger-line", &line) {
					s.view.hide_line = !line
				}
				label("Centerline", t.text, SIZE_SMALL, wrap = .None)
			}
			if checkbox("rigger-floor", &floor) {
				s.view.hide_floor = !floor
			}
			label("Floor", t.text, SIZE_SMALL, wrap = .None)
		}
		role := rigger_show_bones() ? s.selected_bone : s.selected_point
		if row() {
			if button("rigger-frame", "Frame selected", enabled = role != "") {
				rigger_look_at(role)
				s.dock.menu = false
				focus_on(clay.ID("rigger-canvas"))
			}
			if button("rigger-home", "Reset") {
				rigger_reset_camera()
				s.dock.menu = false
				focus_on(clay.ID("rigger-view-button"))
			}
		}
	}
}

// The preview from the keyboard (rule KM1): arrows orbit, + and - zoom.
@(private = "file")
view_keys :: proc(camera: ^Camera) {
	turn: [2]f32
	switch {
	case key_pressed(sdl.K_HOME):
		rigger_reset_camera()
	case key_pressed(sdl.K_F):
		s := &app.rigger
		rigger_look_at(rigger_show_bones() ? s.selected_bone : s.selected_point)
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
	if app.rigger.wizard != nil && !showing_pose() {
		rigger_aim_bar()
	}
	s := &app.rigger
	t := ui.theme
	v := &s.view
	if s.wizard == nil {
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, childAlignment = {x = .Center}, layoutDirection = .TopToBottom, childGap = pxu(SPACE_2)},
			floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}},
		}) {
			rail_icon(.Wire, ui.dragging ? t.active : t.text_muted, 36)
			if s.gmod_source != "" {
				heading("GMod addon")
				muted("The original addon stays unchanged.", SIZE_SMALL)
			} else if s.loading != nil {
				heading("Reading character…")
			} else {
				title("Drop a character here")
				if button("rigger-open", "Choose file…  Ctrl+O") {
					dialog_open_file(.Rigger_File)
				}
			}
		}
		return
	}
	name, detail := "", ""
	if s.aim != .None && s.loading == nil && !s.camera.dragging && hovered(clay.ID("rigger-canvas")) && !hovered(clay.ID(RIGGER_AIM_BAR)) {
		tooltip(s.aim == .Head ? "Head" : "Front", .Regular)
	}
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
	if name != "" && !ui.down {
		tooltip(fmt.tprintf("%s · %s", name, detail), .Regular)
	}
}

@(private = "file")
RIGGER_AIM_BAR :: "rigger-aim-bar"

// Over the preview: starts, explains and ends saying by clicks where the
// head and the front of the character are.
@(private = "file")
rigger_aim_bar :: proc() {
	s := &app.rigger
	t := ui.theme
	if clay.UI(clay.ID(RIGGER_AIM_BAR))({
		layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		switch {
		case s.loading != nil:
			label("Reading the model…", t.text, SIZE_SMALL, wrap = .None)
		case s.aim == .None:
			if link("rigger-aim", rigger_is_creature() ? "Wrong way round? Click its front" : "Wrong way round? Click its head, then its front", size = SIZE_SMALL) {
				rigger_aim_start()
			}
			if rigger_can_turn_back(false) && link("rigger-turn-undo", "Undo turn", size = SIZE_SMALL) {
				rigger_turn_back(false)
			}
			if rigger_can_turn_back(true) && link("rigger-turn-redo", "Redo turn", size = SIZE_SMALL) {
				rigger_turn_back(true)
			}
		case s.aim == .Head:
			label("Click the head", t.text, SIZE_SMALL, .Semibold, .None)
			label("Drag to turn the view", t.text_muted, SIZE_SMALL, wrap = .None)
			if link("rigger-aim-cancel", "Cancel", size = SIZE_SMALL) {
				s.aim = .None
			}
		case s.aim == .Front:
			label("Click the front, like the face or chest", t.text, SIZE_SMALL, .Semibold, .None)
			if link("rigger-aim-done", "It is right", size = SIZE_SMALL) {
				s.aim = .None
			}
			if !rigger_is_creature() && link("rigger-aim-head", "Head again", size = SIZE_SMALL) {
				rigger_aim_start()
			}
		}
		if s.aim != .None && s.loading == nil {
			if s.aim_missed {
				label("That click missed the model", t.warning, SIZE_SMALL, wrap = .None)
			} else if s.wizard.rig != nil || len(s.undo) > 0 {
				label("Moved points and the rig start over", t.warning, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

rigger_aim_start :: proc() {
	s := &app.rigger
	if s.wizard == nil || showing_pose() || s.loading != nil || s.working != nil || s.saving != nil {
		return
	}
	s.aim, s.aim_missed = rigger_is_creature() ? .Front : .Head, false
	s.camera.show_mesh = true
	s.look_role = ""
	s.dock.picker, s.dock.menu = false, false
	if workspace_width() < 540 {
		s.dock.properties = false
	}
}

// A click on the head turns the character so the head is on top, one on the
// front so it faces the front. Both read the file again.
@(private = "file")
rigger_aim_at :: proc() {
	s := &app.rigger
	v := &s.view
	if s.loading != nil || s.working != nil || s.saving != nil {
		return
	}
	hit := rigger_triangle_under()
	s.aim_missed = hit < 0
	if s.aim_missed {
		return
	}
	point: [3]f32
	for corner in v.mesh.corners[hit] {
		vertex := int(corner)
		for mesh in s.wizard.character.meshes {
			if vertex < len(mesh.vertices) {
				point += mesh.vertices[vertex] / 3
				break
			}
			vertex -= len(mesh.vertices)
		}
	}
	character := s.wizard.character
	up, facing := s.up, s.facing
	if s.aim == .Head {
		s.aim = .Front
		up, facing = domain.rig_up_with_head_at(character, point), .Auto
		if up == domain.rig_up_now(character) {
			return
		}
	} else {
		s.aim = .None
		facing = domain.rig_front_with_face_at(character, point, v.rows[2])
		if facing == domain.rig_front_now(character) {
			return
		}
		if !rigger_is_creature() {
			up = domain.rig_up_now(character)
		}
	}
	rigger_turn(up, facing)
}

// The colours and shapes, and what a drag does in this step.
@(private = "file")
rigger_legend :: proc(width: f32) {
	s := &app.rigger
	t := ui.theme
	item :: proc() -> clay.ElementDeclaration {
		return {layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_1), childAlignment = {y = .Center}}}
	}
	if colorblind {
		per_line := width >= 420 ? 5 : width >= 266 ? 3 : 2
		for start := 0; start < len(presenters.Role_Group); start += per_line {
			if row(SPACE_2) {
				for name, group in presenters.ROLE_GROUP_NAMES {
					if group == .Extra && (s.wizard == nil || s.wizard.rig == nil || s.wizard.rig.extra_bones == 0 || s.wizard.rig.extras_dropped) {
						continue
					}
					if int(group) >= start && int(group) < start + per_line {
						if clay.UI()(item()) {
							swatch(t.bones[group], 8)
							label(name, t.text_muted, SIZE_SMALL, wrap = .None)
						}
					}
				}
			}
		}
	}
	hint := "Drag to orbit"
	if s.aim != .None {
		hint = "Click the model"
	} else if showing_pose() && s.camera.show_bones {
		hint = "Drag joints to pose"
	} else if !showing_pose() && s.working == nil && s.saving == nil {
		if s.wizard.creature == .None && s.wizard.step == .Centerline && s.camera.angle == .Front && !s.view.hide_line {
			hint = rigger_show_points ? "Drag points or centerline" : "Drag centerline"
		} else if rigger_show_points {
			hint = "Drag points to move"
		}
	}
	if width >= 610 {
		hint = fmt.tprintf("%s   ·   Drag background to orbit   ·   Shift+drag to pan   ·   Wheel to zoom   ·   F to frame", hint)
	} else if width >= 360 {
		hint = fmt.tprintf("%s   ·   Shift+drag to pan   ·   Wheel to zoom", hint)
	}
	label(hint, t.text_muted, SIZE_SMALL)
}

// A joint drag previews a live rotation, unlike a point drag which isn't
// committed until release. Escape must restore an existing override, or
// remove the new override so the pose preset drives this joint again.
rigger_cancel_drag :: proc() {
	s := &app.rigger
	v := &s.view
	if v.drag_bone >= 0 && v.drag_parent >= 0 && showing_pose() {
		role := s.wizard.rig.bones[v.drag_parent].role
		for &b, i in s.bends {
			if b.role != role {
				continue
			}
			if previous, ok := v.drag_override.?; ok {
				b.rotation = previous
			} else {
				unordered_remove(&s.bends, i)
			}
			rigger_view_changed()
			break
		}
	}
	rigger_end_drag()
}

rigger_end_drag :: proc() {
	s := &app.rigger
	if s.fixes.dragging {
		s.fixes.dragging, s.fixes.delta = false, {}
		rigger_view_changed()
	}
	v := &s.view
	v.drag_role, v.drag_line, v.drag_bone, v.panning = "", false, -1, false
	v.drag_parent, v.drag_override = -1, nil
	s.camera.dragging, s.camera.moved = false, false
}

// Zoom about the pointer. Shift-drag pans even when starting on a joint;
// otherwise a drag grabs the visible handle or orbits on the background.
@(private = "file")
rigger_input :: proc(canvas: clay.ElementId, drag_release: bool) {
	s := &app.rigger
	v := &s.view
	w := s.wizard
	camera := &s.camera
	over := hovered(canvas) && !hovered(clay.ID(RIGGER_AIM_BAR))
	posing := showing_pose()
	if posing || s.working != nil {
		s.aim = .None
	}
	editable := !posing && s.working == nil && s.saving == nil
	if camera.dragging && (v.drag_bone >= 0 && (!posing || v.drag_bone >= len(w.rig.bones)) ||
	   (v.drag_role != "" || v.drag_line) && !editable || !ui.down && !drag_release) {
		rigger_end_drag()
	}
	if over && ui.wheel.y != 0 && !camera.dragging {
		before := camera.zoom
		camera.zoom = clamp(before * math.pow(1.15, ui.wheel.y), 0.2, 12)
		v.pan += screen_delta(ui.pointer - v.center_screen) * (1 - before / camera.zoom)
		ui.wheel = {}
	}
	// What is under the pointer, from where the last frame drew it.
	v.hover_role, v.hover_bone = "", -1
	if over && !camera.dragging && !v.dirty && v.posing == posing {
		best := px(9) * px(9)
		if posing && camera.show_bones && len(v.bone_screen) == len(w.rig.bones) {
			for p, i in v.bone_screen {
				can_pose := w.creature != .None || domain.rig_geometry_can_pose(w.rig, i)
				if w.rig.bones[i].parent >= 0 && can_pose && linalg.length2(p - ui.pointer) < best {
					best, v.hover_bone = linalg.length2(p - ui.pointer), i
				}
			}
		} else if editable && rigger_show_points && s.aim == .None {
			skip_root := w.creature == .None
			n := 0
			for p in w.anatomy.points {
				if (skip_root && p.role == "Root") || !point_shown(p.role) {
					continue
				}
				if n < len(v.point_screen) && linalg.length2(v.point_screen[n] - ui.pointer) < best {
					best, v.hover_role = linalg.length2(v.point_screen[n] - ui.pointer), p.role
				}
				n += 1
			}
		}
	}
	if ui.pressed && over {
		if posing && s.fixes.picking && camera.show_mesh && !v.dirty {
			rigger_pick_part()
			return
		}
		line_x := to_screen({w.anatomy.symmetry_plane_x, 0, 0}).x
		on_line := w.creature == .None && editable && !v.hide_line && w.step == .Centerline && camera.angle == .Front && abs(ui.pointer.x - line_x) < px(6)
		camera.dragging, camera.moved = true, false
		camera.press, camera.last = ui.pointer, ui.pointer
		v.drag_role, v.drag_line, v.drag_bone = "", false, -1
		switch {
		case sdl.GetModState() & sdl.KMOD_SHIFT != {}:
			v.panning = true
		case s.aim != .None:
		case rigger_can_move_part() && !rigger_busy() && linalg.length2(ui.pointer - rigger_part_handle()) <= px(12) * px(12):
			s.fixes.dragging = true
		case v.hover_bone >= 0:
			v.drag_bone = v.hover_bone
			v.drag_parent = w.rig.bones[v.drag_bone].parent
			for v.drag_parent >= 0 && w.creature == .None && !domain.rig_geometry_can_pose(w.rig, v.drag_parent) {
				v.drag_parent = w.rig.bones[v.drag_parent].parent
			}
			if v.drag_parent >= 0 {
				for b in s.bends {
					if b.role == w.rig.bones[v.drag_parent].role {
						v.drag_override = b.rotation
						break
					}
				}
			}
			s.selected_bone = w.rig.bones[v.hover_bone].role
			s.dock.picker = false
			if ui.double {
				rigger_look_at(s.selected_bone)
			}
		case v.hover_role != "" && editable:
			v.drag_role = v.hover_role
			v.drag_at = domain.rig_anatomy_get(w.anatomy, v.hover_role)
			rigger_select_point(v.hover_role)
			s.dock.picker = false
			if ui.double {
				rigger_look_at(v.hover_role)
			}
		case on_line:
			s.open, s.dock.picker = .Body, false
			v.drag_line = true
			v.drag_at = {w.anatomy.symmetry_plane_x, 0, 0}
		}
	}
	if camera.dragging && ui.pointer != camera.last && (ui.down || drag_release) {
		d := ui.pointer - camera.last
		if linalg.length2(ui.pointer - camera.press) > px(3) * px(3) {
			camera.moved = true
		}
		switch {
		case v.panning:
			v.pan -= screen_delta(d)
		case s.fixes.dragging:
			s.fixes.delta = screen_delta(ui.pointer - camera.press)
			rigger_view_changed()
		case v.drag_role != "":
			v.drag_at += screen_delta(d)
		case v.drag_line:
			v.drag_at.x += screen_delta(d).x
		case v.drag_bone >= 0:
			bone, parent := v.drag_bone, v.drag_parent
			if camera.moved && parent >= 0 {
				from := v.joints[bone] - v.joints[parent]
				rw_bend(w, s.pose, &s.bends, parent, from, from + screen_delta(d))
				// The parent owns the rotation. Show that joint's editable
				// angles and Reset joint, not the child's unchanged values.
				s.selected_bone = w.rig.bones[parent].role
				rigger_view_changed()
			}
		case camera.moved:
			if camera.angle != .Free {
				camera.yaw, camera.pitch = camera.angle == .Side ? -math.PI / 2 : 0, 0
				camera.angle = .Free
			}
			camera.yaw -= d.x * 0.01 / ui.scale
			camera.pitch = clamp(camera.pitch + d.y * 0.01 / ui.scale, -1.45, 1.45)
		}
		camera.last = ui.pointer
	}
	if (drag_release || ui.released) && camera.dragging {
		switch {
		case s.aim != .None && !camera.moved && !v.panning && !v.dirty:
			rigger_aim_at()
		case s.fixes.dragging && camera.moved && rigger_can_move_part() && !rigger_busy():
			fix := rigger_selected_fix()
			rigger_bind(fix.part, fix.role, fix.offset + s.fixes.delta)
		case v.drag_role != "" && camera.moved:
			rigger_move_point(v.drag_role, v.drag_at)
		case v.drag_line && camera.moved:
			rigger_move_centerline(v.drag_at.x)
		}
		rigger_end_drag()
		ui.again = true
	}
}

// Whether a point shows in the step open: the hands' points from the hands
// step on, the body's always.
@(private = "file")
point_shown :: proc(role: string) -> bool {
	s := &app.rigger
	if s.wizard.creature == .None && presenters.rig_role_is_hand_point(role) {
		return s.wizard.step != .Centerline && s.wizard.step != .Body
	}
	return true
}

// A pair of directions in the view plane specifies the exact world-space
// rotation, even on terminal joints and bones pointing at the camera.
rigger_bend_by :: proc(role: string, angle: f32) {
	s := &app.rigger
	w := s.wizard
	if w == nil || w.rig == nil {
		return
	}
	bone := domain.rig_bone_of_role(w.rig, role)
	if bone < 0 || (w.creature == .None && !domain.rig_geometry_can_pose(w.rig, bone)) {
		return
	}
	rows := rigger_camera_rows(s.camera)
	to := rows[0] * math.cos(angle) + rows[1] * math.sin(angle)
	rw_bend(w, s.pose, &s.bends, bone, rows[0], to)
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
	// The right-side editors run after the viewport layout. Consume their
	// changes here so the joint handles and the skinned mesh agree this frame.
	view_update()
	v.rows = rigger_camera_rows(s.camera)
	mid := body_center()
	v.center_screen, v.scale = view_fit(s.camera, box, mid)
	v.center_world = view_center(mid) + v.pan

	// The floor: a grid on the ground under the character.
	floor := to_fcolor(t.floor)
	reach := max(v.mesh.hi.y - v.mesh.lo.y, 1) * 0.6
	if !v.hide_floor {
		ground := [3]f32{mid.x, v.mesh.lo.y, mid.z}
		for i in 0 ..= 8 {
			f := (f32(i) / 8 * 2 - 1) * reach
			stroke(to_screen(ground + {f, 0, -reach}), to_screen(ground + {f, 0, reach}), 1, floor)
			stroke(to_screen(ground + {-reach, 0, f}), to_screen(ground + {reach, 0, f}), 1, floor)
		}
	}
	if s.camera.show_mesh {
		draw_rigger_mesh(box, v.center_world)
	}

	// The centerline: through X, from the feet to the top of the head.
	x := v.drag_line ? v.drag_at.x : w.anatomy.symmetry_plane_x
	if w.creature == .None && s.camera.angle != .Side && !v.hide_line {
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
			if w.creature == .None && !domain.rig_geometry_can_pose(w.rig, i) {
				continue
			}
			parent := b.parent
			for parent >= 0 && w.creature == .None && !domain.rig_geometry_can_pose(w.rig, parent) {
				parent = w.rig.bones[parent].parent
			}
			if parent >= 0 {
				role := w.rig.bones[parent].role
				active := s.selected_bone != "" && (role == s.selected_bone || b.role == s.selected_bone) || i == v.hover_bone
				studio_bone(v.bone_screen[parent], v.bone_screen[i], to_fcolor(t.bones[presenters.rig_role_group(role)]), active)
			}
		}
		for b, i in w.rig.bones {
			if w.creature == .None && !domain.rig_geometry_can_pose(w.rig, i) {
				continue
			}
			disc(v.bone_screen[i], px(3), to_fcolor(t.bones[presenters.rig_role_group(b.role)]))
			if b.role == s.selected_bone || i == v.hover_bone || b.role == s.look_role {
				ring(v.bone_screen[i], px(7), max(1.5, px(2)), to_fcolor(b.role == s.look_role || b.role == s.selected_bone ? t.active : t.text))
			}
		}
	}

	// Creature Body parent hierarchy lines while editing joints before/without generated bones overlay.
	if rigger_show_points && !showing_pose() && w.creature != .None && len(w.creature_bones) > 0 && (w.rig == nil || !s.camera.show_bones) {
		for b in w.creature_bones {
			if b.parent < 0 || b.parent >= len(w.creature_bones) {
				continue
			}
			parent := w.creature_bones[b.parent]
			p0, ok0 := domain.rig_anatomy_find(w.anatomy, parent.name)
			p1, ok1 := domain.rig_anatomy_find(w.anatomy, b.name)
			pos0 := parent.name == v.drag_role ? v.drag_at : (ok0 ? p0.position : parent.position)
			pos1 := b.name == v.drag_role ? v.drag_at : (ok1 ? p1.position : b.position)
			active := s.selected_point != "" && (parent.name == s.selected_point || b.name == s.selected_point) || v.hover_role == b.name || v.hover_role == parent.name
			studio_bone(to_screen(pos0), to_screen(pos1), to_fcolor(t.bones[presenters.rig_role_group(parent.name)]), active)
		}
	}

	if rigger_can_move_part() {
		at := rigger_part_handle()
		disc(at, px(12), to_fcolor(t.raised))
		ring(at, px(12), px(2), to_fcolor(t.active))
		for arm in ([2][2]f32{{px(7), 0}, {0, px(7)}}) {
			stroke(at - arm, at + arm, px(2), to_fcolor(t.text))
		}
	}

	// Points: a disc in their part's colour, a ring round those to check,
	// the focus colour round the selected one.
	clear(&v.point_screen)
	if rigger_show_points && !showing_pose() {
		skip_root := w.creature == .None
		for p in w.anatomy.points {
			if (skip_root && p.role == "Root") || !point_shown(p.role) {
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
				ring(screen, r + px(6), max(1.5, px(2)), to_fcolor(p.role == v.hover_role && p.role != s.selected_point ? t.text : t.active))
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
	key := Rigger_Frame_Key{v.rows, center, v.scale, box.width, box.height}
	width, height := int(math.ceil(box.width)), int(math.ceil(box.height))
	supersample := 1
	if key == c.key && c.version == v.version && c.texture != nil && c.wireframe == ui.wireframe && c.plain == ui.theme.mesh && c.target.graphite == ui.graphite {
		if c.supersample == 1 && !ui.down && width * height * 4 <= SUPERSAMPLE_PIXELS {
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
	origin := [2]f32{box.width, box.height} * 0.5
	m := v.mesh
	for vertex, i in m.control {
		p := v.posed[vertex]
		d := p - center
		screen := (origin + {linalg.dot(v.rows[0], d), -linalg.dot(v.rows[1], d)} * v.scale) * ss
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
		if v.posing && s.fixes.selected >= 0 && s.fixes.highlight[vertex] {
			tint = {0.04, 0.72, 0.92, tint.a}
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
