package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:slice"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The retargeter's preview: a rig's textured mesh and skeleton, posed at rest
// or at a clip's frame, drawn with an orthographic camera. The mesh is skinned
// on the CPU once per pose, and its triangles are drawn far to near (painter's
// order), as SDL's renderer has no depth buffer.

View_Angle :: enum {
	Front,
	Side,
	Free,
}

Camera :: struct {
	angle:      View_Angle,
	// The free view's turn about the rig's up axis and its tilt, in radians.
	yaw:        f32,
	pitch:      f32,
	zoom:       f32,
	show_mesh:  bool,
	show_bones: bool,
	// A press on the preview: an orbit once it moves, a click on a bone if not.
	dragging:   bool,
	moved:      bool,
	press:      [2]f32,
	last:       [2]f32,
	hover:      int,
	// A bone the camera centres on by name (a close-up of the head); "" for the body.
	focus:      string,
}

CAMERA_DEFAULT :: Camera {
	angle      = .Front,
	yaw        = 0.6,
	pitch      = 0.25,
	zoom       = 1,
	show_mesh  = true,
	show_bones = true,
	hover      = -1,
}

// A rig's preview buffers, sized once when the rig is shown, in one arena.
Rig_View :: struct {
	arena:        virtual.Arena,
	source:       ^usecases.Retarget_Source,
	rest_inverse: []matrix[4, 4]f32,
	local:        []domain.Transform,
	world:        []matrix[4, 4]f32,
	skin:         []matrix[4, 4]f32,
	// Joint positions at rest and in the pose, and on screen as last drawn.
	rest_joints:  [][3]f32,
	joints:       [][3]f32,
	screen:       [][2]f32,
	// Every mesh's vertices one after another: at rest, and posed.
	rest_positions: [][3]f32,
	rest_normals: [][3]f32,
	positions:    [][3]f32,
	normals:      [][3]f32,
	uvs:          [][2]f32,
	// Each vertex's colour from its material, before light.
	tints:        [][4]f32,
	triangles:    [][3]i32,
	// The image each triangle samples; -1 for none.
	triangle_image: []i32,
	vertices:     []sdl.Vertex,
	keys:         []Depth_Key,
	indices:      []i32,
	textures:     []^sdl.Texture,
	// Whether positions hold a pose other than rest, and which.
	posed:        bool,
	pose_clip:    ^Job,
	pose_time:    f32,
	// The frame the rig stands in and its size at rest, in skeleton units.
	up:           [3]f32,
	forward:      [3]f32,
	left:         [3]f32,
	center:       [3]f32,
	// Where the camera looks: the centre, carried along with the hips.
	look:         [3]f32,
	ground:       f32,
	height:       f32,
	half:         [2]f32,
}

Depth_Key :: struct {
	depth:    f32,
	triangle: i32,
}

Preview_Draw :: struct {
	rig: ^Retarget_Rig,
}

// Sizes a rig's buffers and computes its rest pose.
view_build :: proc(view: ^Rig_View, source: ^usecases.Retarget_Source) {
	virtual.arena_free_all(&view.arena)
	context.allocator = virtual.arena_allocator(&view.arena)
	view.source = source
	view.pose_clip, view.posed = nil, false
	bones := source.skeleton.bones
	n := len(bones)
	view.local = make([]domain.Transform, n)
	view.world = make([]matrix[4, 4]f32, n)
	view.skin = make([]matrix[4, 4]f32, n)
	view.rest_inverse = make([]matrix[4, 4]f32, n)
	view.joints = make([][3]f32, n)
	view.rest_joints = make([][3]f32, n)
	view.screen = make([][2]f32, n)
	for bone, i in bones {
		view.local[i] = bone.rest
	}
	pose_world(view, bones)
	for m, i in view.world {
		view.rest_inverse[i] = linalg.matrix4_inverse_f32(m)
	}
	copy(view.rest_joints, view.joints)

	vertex_count, triangle_count := 0, 0
	for mesh in source.meshes {
		vertex_count += len(mesh.positions)
		triangle_count += len(mesh.indices) / 3
	}
	view.rest_positions = make([][3]f32, vertex_count)
	view.rest_normals = make([][3]f32, vertex_count)
	view.positions = make([][3]f32, vertex_count)
	view.normals = make([][3]f32, vertex_count)
	view.uvs = make([][2]f32, vertex_count)
	view.tints = make([][4]f32, vertex_count)
	view.vertices = make([]sdl.Vertex, vertex_count)
	view.triangles = make([][3]i32, triangle_count)
	view.triangle_image = make([]i32, triangle_count)
	view.keys = make([]Depth_Key, triangle_count)
	view.indices = make([]i32, triangle_count * 3)
	view.textures = make([]^sdl.Texture, len(source.images))

	base, tri := 0, 0
	for mesh in source.meshes {
		copy(view.rest_positions[base:], mesh.positions)
		if len(mesh.uvs) == len(mesh.positions) {
			copy(view.uvs[base:], mesh.uvs)
		}
		for &tint in view.tints[base:][:len(mesh.positions)] {
			tint = {-1, -1, -1, 1}
		}
		for part in mesh.parts {
			image: i32 = -1
			tint := [4]f32{-1, -1, -1, 1}
			if part.material >= 0 && part.material < len(source.materials) {
				material := source.materials[part.material]
				tint = material.base_color
				if material.texture >= 0 && material.texture < len(source.images) {
					image = i32(material.texture)
				}
			}
			last := min(part.first + part.count, len(mesh.indices))
			for i := part.first; i + 2 < last; i += 3 {
				corners := [3]i32{i32(base) + i32(mesh.indices[i]), i32(base) + i32(mesh.indices[i + 1]), i32(base) + i32(mesh.indices[i + 2])}
				view.triangles[tri] = corners
				view.triangle_image[tri] = image
				for c in corners {
					view.tints[c] = tint
				}
				tri += 1
			}
		}
		// A mesh without parts draws all its triangles without a material.
		if len(mesh.parts) == 0 {
			for i := 0; i + 2 < len(mesh.indices); i += 3 {
				view.triangles[tri] = {i32(base) + i32(mesh.indices[i]), i32(base) + i32(mesh.indices[i + 1]), i32(base) + i32(mesh.indices[i + 2])}
				view.triangle_image[tri] = -1
				tri += 1
			}
		}
		if len(mesh.normals) == len(mesh.positions) {
			copy(view.rest_normals[base:], mesh.normals)
		} else {
			smooth_normals(view.rest_positions[base:][:len(mesh.positions)], mesh.indices, view.rest_normals[base:][:len(mesh.positions)])
		}
		base += len(mesh.positions)
	}
	view.triangles = view.triangles[:tri]
	view.triangle_image = view.triangle_image[:tri]
	view.keys = view.keys[:tri]
	view.indices = view.indices[:tri * 3]
	copy(view.positions, view.rest_positions)
	copy(view.normals, view.rest_normals)
}

// Normals for a mesh whose file has none: each vertex the sum of its
// triangles' area-weighted normals.
@(private = "file")
smooth_normals :: proc(positions: [][3]f32, indices: []u32, normals: [][3]f32) {
	for i := 0; i + 2 < len(indices); i += 3 {
		a, b, c := indices[i], indices[i + 1], indices[i + 2]
		if int(max(a, b, c)) >= len(positions) {
			continue
		}
		n := linalg.cross(positions[b] - positions[a], positions[c] - positions[a])
		normals[a] += n
		normals[b] += n
		normals[c] += n
	}
	for &n in normals {
		n = linalg.normalize0(n)
	}
}

// The frame a rig stands in, from its body profile (or its up axis when the
// profile has none), and its size at rest in that frame.
view_frame :: proc(view: ^Rig_View, source: ^usecases.Retarget_Source, profile: domain.Body_Profile) {
	view.up, view.forward, view.left = profile.up, profile.forward, profile.left
	if linalg.length2(view.up) < 0.5 || linalg.length2(view.forward) < 0.5 {
		switch source.skeleton.up_axis {
		case .Y:
			view.up, view.forward, view.left = {0, 1, 0}, {0, 0, 1}, {1, 0, 0}
		case .Z:
			view.up, view.forward, view.left = {0, 0, 1}, {1, 0, 0}, {0, 1, 0}
		case .X:
			view.up, view.forward, view.left = {1, 0, 0}, {0, 0, 1}, {0, 1, 0}
		}
	}
	if linalg.length2(view.left) < 0.5 {
		view.left = linalg.cross(view.up, view.forward)
	}
	lo := [3]f32{max(f32), max(f32), max(f32)}
	hi := -lo
	extend :: proc(view: ^Rig_View, p: [3]f32, lo, hi: ^[3]f32) {
		q := [3]f32{linalg.dot(p, view.left), linalg.dot(p, view.up), linalg.dot(p, view.forward)}
		lo^ = linalg.min(lo^, q)
		hi^ = linalg.max(hi^, q)
	}
	for p in view.rest_joints {
		extend(view, p, &lo, &hi)
	}
	for p in view.rest_positions {
		extend(view, p, &lo, &hi)
	}
	if lo.x > hi.x {
		lo, hi = {-1, -1, -1}, {1, 1, 1}
	}
	mid := (lo + hi) / 2
	view.center = view.left * mid.x + view.up * mid.y + view.forward * mid.z
	view.ground = lo.y - mid.y
	view.height = max(hi.y - lo.y, 1e-3)
	view.half = {max((hi.x - lo.x) / 2, 1e-3), max((hi.z - lo.z) / 2, 1e-3)}
}

@(private = "file")
pose_world :: proc(view: ^Rig_View, bones: []domain.Bone) {
	for bone, i in bones {
		t := view.local[i]
		m := linalg.matrix4_from_trs_f32(t.translation, t.rotation, t.scale)
		if bone.parent >= 0 {
			m = view.world[bone.parent] * m
		}
		view.world[i] = m
		view.joints[i] = m[3].xyz
	}
}

// Poses a rig at a clip's time, or at rest, and skins its mesh when the pose
// changed.
@(private = "file")
view_pose :: proc(rig: ^Retarget_Rig) {
	view := &rig.view
	source := view.source
	if source == nil {
		return
	}
	bones := source.skeleton.bones
	clip := rig_clip(rig)
	if clip == nil || clip.bone_count != len(bones) || clip.frames == 0 {
		if view.posed || view.pose_clip != nil {
			for bone, i in bones {
				view.local[i] = bone.rest
			}
			pose_world(view, bones)
			copy(view.positions, view.rest_positions)
			copy(view.normals, view.rest_normals)
			view.posed, view.pose_clip = false, nil
		}
		return
	}
	duration := clip_duration(clip)
	rig.time = duration > 0 ? math.mod(rig.time, duration) : 0
	if view.posed && view.pose_clip == rig.clip_job && view.pose_time == rig.time {
		return
	}
	view.posed, view.pose_clip, view.pose_time = true, rig.clip_job, rig.time
	domain.clip_pose(clip^, rig.time, view.local)
	pose_world(view, bones)
	for m, i in view.world {
		view.skin[i] = m * view.rest_inverse[i]
	}
	base := 0
	for mesh in source.meshes {
		count := len(mesh.positions)
		if len(mesh.joints) != count || len(mesh.weights) != count {
			copy(view.positions[base:], view.rest_positions[base:][:count])
			copy(view.normals[base:], view.rest_normals[base:][:count])
			base += count
			continue
		}
		for v in 0 ..< count {
			p := view.rest_positions[base + v]
			n := view.rest_normals[base + v]
			sum_p, sum_n: [3]f32
			total: f32
			for k in 0 ..< 4 {
				w := mesh.weights[v][k]
				j := int(mesh.joints[v][k])
				if w <= 0 || j >= len(view.skin) {
					continue
				}
				m := view.skin[j]
				sum_p += w * (m * [4]f32{p.x, p.y, p.z, 1}).xyz
				sum_n += w * (m * [4]f32{n.x, n.y, n.z, 0}).xyz
				total += w
			}
			if total > 0 {
				view.positions[base + v] = sum_p / total
				view.normals[base + v] = linalg.normalize0(sum_n)
			} else {
				view.positions[base + v] = p
				view.normals[base + v] = n
			}
		}
		base += count
	}
}

clip_duration :: proc(clip: ^domain.Clip) -> f32 {
	return clip.fps > 0 ? f32(clip.frames) / clip.fps : 0
}

// Frees what the window's renderer holds for a rig.
view_release_textures :: proc(view: ^Rig_View) {
	for &texture in view.textures {
		if texture != nil {
			sdl.DestroyTexture(texture)
			texture = nil
		}
	}
}

// The camera's axes in the rig's space: right, up and towards the viewer.
@(private = "file")
camera_rows :: proc(view: ^Rig_View, camera: Camera) -> (rows: [3][3]f32) {
	yaw, pitch: f32
	switch camera.angle {
	case .Front:
	case .Side:
		yaw = math.PI / 2
	case .Free:
		yaw, pitch = camera.yaw, camera.pitch
	}
	right := math.cos(yaw) * view.left - math.sin(yaw) * view.forward
	toward := math.sin(yaw) * view.left + math.cos(yaw) * view.forward
	up := math.cos(pitch) * view.up - math.sin(pitch) * toward
	toward = math.sin(pitch) * view.up + math.cos(pitch) * toward
	return {right, up, toward}
}

// Where the camera puts the rig's centre on screen, and its pixels per unit.
@(private = "file")
camera_fit :: proc(view: ^Rig_View, camera: Camera, box: clay.BoundingBox) -> (origin: [2]f32, scale: f32) {
	across: f32
	switch camera.angle {
	case .Front:
		across = view.half.x
	case .Side:
		across = view.half.y
	case .Free:
		across = math.sqrt(view.half.x * view.half.x + view.half.y * view.half.y)
	}
	scale = min(box.height * 0.86 / view.height, box.width * 0.45 / across) * camera.zoom
	return {box.x + box.width / 2, box.y + box.height / 2}, scale
}

@(private = "file")
project :: proc(rows: [3][3]f32, origin: [2]f32, scale: f32, center, p: [3]f32) -> (screen: [2]f32, depth: f32) {
	d := p - center
	return {origin.x + linalg.dot(rows[0], d) * scale, origin.y - linalg.dot(rows[1], d) * scale}, linalg.dot(rows[2], d)
}

// The centre column: preview toolbar, the preview, its legend and the clip's
// timeline.
retarget_center :: proc() {
	s := &app.retarget
	t := ui.theme
	camera := &s.camera
	rig := &s.rigs[s.side]
	if clay.UI()({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom}}) {
		if row() {
			side := int(s.side)
			if segmented("retarget-preview-side", {"Source", "Target"}, &side) {
				s.side = Retarget_Side(side)
				s.selected_role, s.picker_role = -1, -1
			}
			angle := int(camera.angle)
			if segmented("retarget-angle", {"Front", "Side", "Orbit"}, &angle) {
				camera.angle = View_Angle(angle)
			}
			_ = checkbox("retarget-show-mesh", &camera.show_mesh)
			label("Mesh", t.text, SIZE_SMALL, wrap = .None)
			_ = checkbox("retarget-show-bones", &camera.show_bones)
			label("Bones", t.text, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("retarget-reset-view", "Reset view", size = SIZE_SMALL) {
				hide := camera^
				camera^ = CAMERA_DEFAULT
				camera.show_mesh, camera.show_bones = hide.show_mesh, hide.show_bones
			}
		}

		canvas := clay.ID("retarget-canvas")
		preview_input(rig, canvas)
		view_pose(rig)
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Preview_Draw{rig}
		if clay.UI(clay.ID("retarget-viewport"))({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				preview_overlay(rig)
			}
		}
		preview_legend()
		timeline(rig)
	}
}

// Orbit by dragging, zoom with the wheel, and a click on a bone: it takes the
// role selected in the mapping table, or selects its own role.
@(private = "file")
preview_input :: proc(rig: ^Retarget_Rig, canvas: clay.ElementId) {
	s := &app.retarget
	camera := &s.camera
	over := hovered(canvas)
	if over && ui.wheel.y != 0 {
		camera.zoom = clamp(camera.zoom * math.pow(1.15, ui.wheel.y), 0.2, 8)
		ui.wheel = {}
	}
	if ui.pressed && over {
		camera.dragging, camera.moved = true, false
		camera.press, camera.last = ui.pointer, ui.pointer
	}
	if camera.dragging && ui.down {
		if linalg.length(ui.pointer - camera.press) > px(4) && !camera.moved {
			camera.moved = true
			// An orbit starts from the angle shown.
			switch camera.angle {
			case .Front:
				camera.yaw, camera.pitch = 0, 0
			case .Side:
				camera.yaw, camera.pitch = math.PI / 2, 0
			case .Free:
			}
			camera.angle = .Free
		}
		if camera.moved {
			d := ui.pointer - camera.last
			camera.yaw += d.x * 0.01
			camera.pitch = clamp(camera.pitch + d.y * 0.01, -1.45, 1.45)
		}
		camera.last = ui.pointer
	}
	// The bone under the pointer, from where the last frame drew the joints.
	camera.hover = -1
	if over && camera.show_bones && rig.view.source != nil && !camera.moved {
		best := px(10) * px(10)
		for p, i in rig.view.screen {
			d := linalg.length2(p - ui.pointer)
			if d < best {
				best, camera.hover = d, i
			}
		}
	}
	if ui.released && camera.dragging {
		if !camera.moved && camera.hover >= 0 {
			if s.selected_role >= 0 {
				rig_assign(rig, domain.Role(s.selected_role), camera.hover)
			} else if role := rig.role_of[camera.hover]; role >= 0 {
				s.selected_role = role
				s.tab = .Mapping
			}
		}
		camera.dragging, camera.moved = false, false
	}
}

// What shows over the preview: why it is empty, and the bone under the pointer.
@(private = "file")
preview_overlay :: proc(rig: ^Retarget_Rig) {
	s := &app.retarget
	t := ui.theme
	source := rig.view.source
	if rig_source(rig) == nil {
		text := s.side == .Source ? "Open a source rig or clip to preview it." : "Choose a target armature to preview it."
		if rig.loading != nil {
			text = "Reading…"
		}
		if clay.UI()({layout = {sizing = {fit(), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
			muted(text)
		}
		return
	}
	if s.selected_role >= 0 {
		role := domain.Role(s.selected_role)
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
			floating = {attachTo = .Parent, attachment = {element = .CenterTop, parent = .CenterTop}, offset = {0, px(SPACE_2)}},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			label(fmt.tprintf("Click a bone to make it %s", presenters.role_label(role)), t.text, SIZE_SMALL, wrap = .None)
		}
	}
	if hover := s.camera.hover; hover >= 0 && hover < len(source.skeleton.bones) {
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1), layoutDirection = .TopToBottom},
			floating = {attachTo = .Root, offset = ui.pointer + {px(14), px(10)}, zIndex = 30, pointerCaptureMode = .Passthrough},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border_strong, width = clay.BorderOutside(1)},
		}) {
			label(source.skeleton.bones[hover].name, t.text, SIZE_SMALL, .Mono, .None)
			if role := rig.role_of[hover]; role >= 0 {
				label(presenters.role_label(domain.Role(role)), t.bones[presenters.role_group(domain.Role(role))], SIZE_SMALL, .Semibold, .None)
			} else {
				label("No role", t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

@(private = "file")
preview_legend :: proc() {
	t := ui.theme
	if row(SPACE_3) {
		for name, group in presenters.ROLE_GROUP_NAMES {
			if row(SPACE_1) {
				swatch(t.bones[group], 8)
				label(name, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
		if row(SPACE_1) {
			swatch(t.bone, 8)
			label("No role", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		label("Drag to orbit · wheel to zoom", t.text_muted, SIZE_SMALL, wrap = .None)
	}
}

// Play, scrub and trim the clip shown: the source's clip, or the target's rest
// pose until retargeted motion comes.
@(private = "file")
timeline :: proc(rig: ^Retarget_Rig) {
	s := &app.retarget
	t := ui.theme
	if s.side == .Target {
		if row() {
			muted("The target shows its rest pose. Retargeted motion plays here from step 1.", SIZE_SMALL)
		}
		return
	}
	source := rig_source(rig)
	if source == nil || len(source.clips) == 0 {
		if source != nil {
			if row() {
				muted("This file has no clips: the source shows its rest pose.", SIZE_SMALL)
			}
		}
		return
	}
	clip := rig_clip(rig)
	if row() {
		if button("retarget-play", rig.playing ? "Pause" : "Play", enabled = clip != nil) {
			rig.playing = !rig.playing
		}
		if clip == nil {
			muted(rig.clip_job != nil && !job_done(rig.clip_job) ? "Loading the clip…" : "The clip could not be read.", SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		} else {
			duration := clip_duration(clip)
			fraction := duration > 0 ? clamp(rig.time / duration, 0, 1) : 0
			if f, scrubbed := scrubber("retarget-scrub", fraction); scrubbed {
				rig.time = f * duration
				rig.playing = false
			}
			frame := clip.fps > 0 ? min(int(rig.time * clip.fps), clip.frames - 1) : 0
			label(fmt.tprintf("%d / %d", frame + 1, clip.frames), t.text_muted, SIZE_SMALL, .Mono, .None)
		}
		_ = button("retarget-trim", "Trim…", enabled = false)
	}
	if row() {
		label(source.clips[max(rig.clip, 0)].name, t.text, SIZE_SMALL, .Mono, .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		muted(fmt_tprint("Trim: ", presenters.retarget_step_note(1)), SIZE_SMALL)
	}
}

// A bar that sets a fraction by clicking or dragging on it.
@(private = "file")
scrubber :: proc(id: string, fraction: f32) -> (value: f32, changed: bool) {
	t := ui.theme
	eid := clay.ID(id)
	@(static) dragging: bool
	if ui.pressed && hovered(eid) {
		dragging = true
	}
	if !ui.down {
		dragging = false
	}
	value = fraction
	if dragging {
		if data := clay.GetElementData(eid); data.found && data.boundingBox.width > 0 {
			value = clamp((ui.pointer.x - data.boundingBox.x) / data.boundingBox.width, 0, 1)
			changed = true
		}
	}
	if clay.UI(eid)({layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, childAlignment = {y = .Center}}}) {
		if clay.UI()({layout = {sizing = {grow(), fixed(4)}}, backgroundColor = t.border, cornerRadius = clay.CornerRadiusAll(px(2))}) {
			if clay.UI()({layout = {sizing = {clay.SizingPercent(value), grow()}}, backgroundColor = t.accent, cornerRadius = clay.CornerRadiusAll(px(2))}) {
				if clay.UI()({
					layout = {sizing = {fixed(12), fixed(12)}},
					floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .RightCenter}},
					backgroundColor = t.accent,
					cornerRadius = clay.CornerRadiusAll(px(6)),
					border = {color = t.surface, width = clay.BorderOutside(2)},
				}) {}
			}
		}
	}
	return
}

// Draws a rig into the preview's box: the floor, the mesh far to near, then
// the skeleton over it.
preview_draw :: proc(box: clay.BoundingBox, d: Preview_Draw) {
	rig := d.rig
	view := &rig.view
	if view.source == nil || box.width <= 0 || box.height <= 0 {
		return
	}
	s := &app.retarget
	t := ui.theme
	camera := s.camera
	rows := camera_rows(view, camera)
	origin, scale := camera_fit(view, camera, box)

	// The camera follows the hips across the ground, so a clip that travels
	// stays in view while the floor slides under it.
	view.look = view.center
	focused := false
	if camera.focus != "" {
		if bone := domain.find_bone(view.source.skeleton, camera.focus); bone >= 0 && bone < len(view.joints) {
			view.look, focused = view.joints[bone], true
		}
	}
	if view.posed && !focused {
		hips := max(rig.mapping.bones[.Hips], 0)
		if hips < len(view.joints) {
			d := view.joints[hips] - view.rest_joints[hips]
			view.look += d - view.up * linalg.dot(d, view.up)
		}
	}

	draw_floor(view, rows, origin, scale, to_fcolor(t.floor))
	if camera.show_mesh && len(view.triangles) > 0 {
		draw_mesh(view, rows, origin, scale, t.mesh)
	}
	for p, i in view.joints {
		view.screen[i], _ = project(rows, origin, scale, view.look, p)
	}
	if camera.show_bones {
		draw_skeleton(rig, view)
	}
}

// A grid on the ground, its lines fixed to the ground as the camera follows.
@(private = "file")
draw_floor :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, color: sdl.FColor) {
	LINES :: 8
	reach := max(view.height * 0.6, max(view.half.x, view.half.y) * 1.4)
	spacing := reach * 2 / LINES
	moved := view.look - view.center
	snap :: proc(v, step: f32) -> f32 {
		return math.round(v / step) * step
	}
	ground := view.center + view.up * view.ground + view.left * snap(linalg.dot(moved, view.left), spacing) + view.forward * snap(linalg.dot(moved, view.forward), spacing)
	for i in 0 ..= LINES {
		f := (f32(i) / LINES * 2 - 1) * reach
		a, _ := project(rows, origin, scale, view.look, ground + view.left * f - view.forward * reach)
		b, _ := project(rows, origin, scale, view.look, ground + view.left * f + view.forward * reach)
		stroke(a, b, 1, color)
		a, _ = project(rows, origin, scale, view.look, ground + view.forward * f - view.left * reach)
		b, _ = project(rows, origin, scale, view.look, ground + view.forward * f + view.left * reach)
		stroke(a, b, 1, color)
	}
}

@(private = "file")
LIGHT_DIRECTION :: [3]f32{-0.36, 0.56, 0.74}

@(private = "file")
draw_mesh :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, plain: clay.Color) {
	default_tint := [4]f32{srgb_to_linear(plain.r / 255), srgb_to_linear(plain.g / 255), srgb_to_linear(plain.b / 255), 1}
	light := linalg.normalize(LIGHT_DIRECTION)
	depths := make([]f32, len(view.positions), context.temp_allocator)
	for p, i in view.positions {
		screen, depth := project(rows, origin, scale, view.look, p)
		depths[i] = depth
		n := view.normals[i]
		facing := [3]f32{linalg.dot(rows[0], n), linalg.dot(rows[1], n), linalg.dot(rows[2], n)}
		shade := 0.38 + 0.62 * max(0, linalg.dot(facing, light))
		tint := view.tints[i]
		if tint.r < 0 {
			tint = default_tint
		}
		view.vertices[i] = {
			position  = {screen.x, screen.y},
			color     = {linear_to_srgb(tint.r * shade), linear_to_srgb(tint.g * shade), linear_to_srgb(tint.b * shade), tint.a},
			tex_coord = {view.uvs[i].x, view.uvs[i].y},
		}
	}
	for corners, i in view.triangles {
		view.keys[i] = {depths[corners[0]] + depths[corners[1]] + depths[corners[2]], i32(i)}
	}
	slice.sort_by(view.keys, proc(a, b: Depth_Key) -> bool {return a.depth < b.depth})

	// Runs of triangles that sample the same image go to SDL as one call.
	run_start, run_image := 0, i32(-2)
	for key, i in view.keys {
		image := view.triangle_image[key.triangle]
		if image != run_image {
			draw_run(view, run_start, i, run_image)
			run_start, run_image = i, image
		}
		corners := view.triangles[key.triangle]
		view.indices[i * 3 + 0] = corners[0]
		view.indices[i * 3 + 1] = corners[1]
		view.indices[i * 3 + 2] = corners[2]
	}
	draw_run(view, run_start, len(view.keys), run_image)
}

@(private = "file")
draw_run :: proc(view: ^Rig_View, first, last: int, image: i32) {
	if last <= first {
		return
	}
	texture: ^sdl.Texture
	if image >= 0 {
		texture = view_texture(view, int(image))
	}
	indices := view.indices[first * 3:last * 3]
	_ = sdl.RenderGeometry(ui.renderer, texture, raw_data(view.vertices), i32(len(view.vertices)), raw_data(indices), i32(len(indices)))
}

// An image's texture in this window's renderer, made the first time it is
// drawn.
@(private = "file")
view_texture :: proc(view: ^Rig_View, image: int) -> ^sdl.Texture {
	if view.textures[image] != nil {
		return view.textures[image]
	}
	picture := view.source.images[image]
	if picture.width <= 0 || picture.height <= 0 || len(picture.pixels) < picture.width * picture.height * 4 {
		return nil
	}
	texture := sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(picture.width), i32(picture.height))
	if texture == nil {
		return nil
	}
	_ = sdl.UpdateTexture(texture, nil, raw_data(picture.pixels), i32(picture.width * 4))
	_ = sdl.SetTextureBlendMode(texture, sdl.BLENDMODE_BLEND)
	view.textures[image] = texture
	return texture
}

@(private = "file")
draw_skeleton :: proc(rig: ^Retarget_Rig, view: ^Rig_View) {
	s := &app.retarget
	t := ui.theme
	bones := view.source.skeleton.bones
	width := max(1.5, px(2))
	// Bones without a role (helpers, IK targets, twist bones) stay faint, so
	// the mapped skeleton reads first.
	color_of :: proc(rig: ^Retarget_Rig, bone: int) -> sdl.FColor {
		if bone >= 0 && bone < len(rig.role_of) && rig.role_of[bone] >= 0 {
			return to_fcolor(ui.theme.bones[presenters.role_group(domain.Role(rig.role_of[bone]))])
		}
		faint := to_fcolor(ui.theme.bone)
		faint.a = 0.45
		return faint
	}
	for bone, i in bones {
		if bone.parent < 0 {
			continue
		}
		// A segment is the parent's bone when both ends have roles; one to a
		// helper (a hand's attachment, an IK target) stays faint.
		if rig.role_of[bone.parent] >= 0 && rig.role_of[i] >= 0 {
			stroke(view.screen[bone.parent], view.screen[i], width, color_of(rig, bone.parent))
		} else {
			stroke(view.screen[bone.parent], view.screen[i], max(1, px(1)), color_of(rig, -1))
		}
	}
	selected := -1
	if s.selected_role >= 0 {
		selected = rig.mapping.bones[domain.Role(s.selected_role)]
	}
	for p, i in view.screen {
		r := rig.role_of[i] >= 0 ? px(3) : px(2)
		disc(p, r, color_of(rig, i))
		if i == selected || i == s.camera.hover {
			ring(p, px(7), max(1.5, px(2)), to_fcolor(i == selected ? t.focus : t.text))
		}
	}
}

// A line of a width.
@(private = "file")
stroke :: proc(a, b: [2]f32, width: f32, color: sdl.FColor) {
	d := b - a
	length := linalg.length(d)
	if length < 0.01 {
		return
	}
	n := [2]f32{-d.y, d.x} / length * width / 2
	vertices := [4]sdl.Vertex{{sdl.FPoint(a + n), color, {}}, {sdl.FPoint(b + n), color, {}}, {sdl.FPoint(b - n), color, {}}, {sdl.FPoint(a - n), color, {}}}
	indices := [6]i32{0, 1, 2, 0, 2, 3}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], 4, &indices[0], 6)
}

@(private = "file")
SIDES :: 12

@(private = "file")
disc :: proc(c: [2]f32, r: f32, color: sdl.FColor) {
	vertices: [SIDES + 1]sdl.Vertex
	indices: [SIDES * 3]i32
	vertices[0] = {sdl.FPoint(c), color, {}}
	for i in 0 ..< SIDES {
		angle := f32(i) * 2 * math.PI / SIDES
		vertices[i + 1] = {sdl.FPoint(c + r * [2]f32{math.cos(angle), math.sin(angle)}), color, {}}
		indices[i * 3 + 0] = 0
		indices[i * 3 + 1] = i32(i + 1)
		indices[i * 3 + 2] = i32((i + 1) % SIDES + 1)
	}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], len(vertices), &indices[0], len(indices))
}

@(private = "file")
ring :: proc(c: [2]f32, r, width: f32, color: sdl.FColor) {
	vertices: [SIDES * 2]sdl.Vertex
	indices: [SIDES * 6]i32
	for i in 0 ..< SIDES {
		angle := f32(i) * 2 * math.PI / SIDES
		dir := [2]f32{math.cos(angle), math.sin(angle)}
		vertices[i * 2] = {sdl.FPoint(c + (r + width / 2) * dir), color, {}}
		vertices[i * 2 + 1] = {sdl.FPoint(c + (r - width / 2) * dir), color, {}}
		a, b := i32(i * 2), i32((i + 1) % SIDES * 2)
		indices[i * 6 + 0], indices[i * 6 + 1], indices[i * 6 + 2] = a, b, a + 1
		indices[i * 6 + 3], indices[i * 6 + 4], indices[i * 6 + 5] = b, b + 1, a + 1
	}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], len(vertices), &indices[0], len(indices))
}

@(private = "file")
srgb_to_linear :: proc(c: f32) -> f32 {
	return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)
}

@(private = "file")
linear_to_srgb :: proc(value: f32) -> f32 {
	c := clamp(value, 0, 1)
	return c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(c, 1 / 2.4) - 0.055
}
