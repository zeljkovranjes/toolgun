package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../usecases"
import clay "../vendor/clay"
import "raster"

// The preview popup: one clip baked onto the target as Convert would bake it,
// seen in first person (from the target's eye, with its field of view and the
// source's authored camera) or in third person (orbiting the arms), with the
// weapon model, a ghost of the source and the skeleton alone. "Convert"
// converts that clip.

// A mesh posed by a rig's bones: its rest in the rig's space (centimetres)
// and each vertex's bones in the rig (-1 for none).
Arm_Mesh :: struct {
	rest:      [][3]f32,
	joints:    [][4]i32,
	weights:   [][4]f32,
	triangles: [][3]u32,
}

Arm_Preview_Data :: struct {
	target_rig:  domain.Arm_Skeleton,
	source_rig:  domain.Arm_Skeleton,
	target_map:  domain.Hand_Mapping,
	source_map:  domain.Hand_Mapping,
	baked:       domain.Arm_Clip,
	original:    domain.Arm_Clip,
	// The source weapon moved onto the target's eye, when the bake locked the
	// grip; per frame (offsets) when the weapon space follows a body's eye.
	offset:      Maybe([3]f32),
	offsets:     [][3]f32,
	eye:         [3]f32,
	// The mean of the target's wrists at rest: where first person looks.
	look:        [3]f32,
	radius:      f32,
	camera_bone: int,
	arms:        Arm_Mesh,
	weapon:      Arm_Mesh,
	notes:       []string,
}

Arm_Preview_Draw :: struct {}

@(private = "file")
Preview_Key :: struct {
	motion:  domain.Hand_Motion_Options,
	fps:     f32,
	source:  rawptr,
	target:  rawptr,
	weapon:  string,
}

@(private = "file")
Preview_State :: struct {
	open:        bool,
	file:        int,
	row:         int,
	clip:        int,
	making:      ^Job,
	shown:       ^Job,
	key:         Preview_Key,
	first:       int,
	fov:         Field,
	authored:    bool,
	weapon:      bool,
	weapon_path: string,
	ghost:       bool,
	skeleton:    bool,
	playing:     bool,
	time:        f32,
	yaw, pitch:  f32,
	zoom:        f32,
	look_yaw:    f32,
	look_pitch:  f32,
	push:        f32,
	dragging:    bool,
	last:        [2]f32,
	scrubbing:   bool,
}

@(private = "file")
preview: Preview_State

arm_preview_shown :: proc() -> bool {
	return preview.open
}

arm_preview_busy :: proc() -> bool {
	return jobs_busy(preview.making) || preview.open && preview.playing
}

arm_preview_release :: proc() {
	job_drop(&preview.making)
	job_drop(&preview.shown)
	if arm_canvas.texture != nil {
		sdl.DestroyTexture(arm_canvas.texture)
	}
	arm_canvas = {}
	preview = {}
}

@(private = "file")
preview_reset_view :: proc() {
	// In front of the arms, to their right and above.
	preview.yaw, preview.pitch, preview.zoom = math.to_radians(f32(-35)), math.to_radians(f32(20)), 1
	preview.look_yaw, preview.look_pitch, preview.push = 0, 0, 0
}

// Opens the preview on a row of the Sources list.
arm_preview_open :: proc(r: int) {
	s := &app.arm
	if r < 0 || r >= len(s.rows) {
		return
	}
	if preview.fov.text == nil {
		field_set(&preview.fov, "75")
		preview.weapon, preview.authored, preview.ghost = true, true, false
	}
	preview.row, preview.file, preview.clip = r, s.rows[r].file, s.rows[r].clip
	preview.open, preview.playing, preview.time = true, false, 0
	preview_reset_view()
	job_drop(&preview.shown)
	preview_start()
	windows[.Arm].again = true
}

// The preview as a shot sets it.
arm_preview_shot :: proc(first, ghost, skeleton, weapon: bool, time: string) {
	preview.first = first ? 0 : 1
	preview.ghost, preview.skeleton, preview.weapon = ghost, skeleton, weapon
	if t, ok := strconv.parse_f32(time); ok {
		preview.time = t
	}
}

arm_preview_weapon :: proc(path: string) {
	preview.weapon_path = strings.clone(path, ui.ctx.allocator)
	preview.weapon = true
	preview_start()
}

@(private = "file")
preview_fps :: proc() -> f32 {
	fps, ok := strconv.parse_f32(strings.trim_space(field_text(&app.arm.fps)))
	return ok && fps >= 1 && fps <= 240 ? fps : 30
}

@(private = "file")
preview_key :: proc() -> Preview_Key {
	s := &app.arm
	return {
		motion = s.options.motion,
		fps = preview_fps(),
		source = raw_data(s.files[preview.file].edit.hands),
		target = raw_data(s.target_edit.hands),
		weapon = preview.weapon_path,
	}
}

// Bakes the clip again with the window's mapping, options and weapon.
@(private = "file")
preview_start :: proc() {
	s := &app.arm
	f := &s.files[preview.file]
	if f.job == nil || !job_done(f.job) || !f.job.ok || arm_target_of() == nil {
		return
	}
	job_drop(&preview.making)
	job := job_new(.Arm_Preview)
	allocator := job_allocator(job)
	job.engine = app.engine
	job.arm.clip = preview.clip
	job.arm.request.motion = s.options.motion
	job.arm.request.fps = preview_fps()
	job.arm.hands = arm_clone_hands(f.edit.hands, allocator)
	job.arm.palms = f.edit.palms
	job.arm.request.target_mapping = arm_clone_hands(s.target_edit.hands, allocator)
	job.arm.request.target_palms = s.target_edit.palms
	job.arm.weapon = job_text(job, preview.weapon_path)
	preview.key = preview_key()
	preview.key.weapon = preview.weapon_path
	preview.making = job_go_reading(job, f.job, s.target)
}

arm_preview_poll :: proc() {
	if preview.making != nil && job_done(preview.making) {
		job_drop(&preview.shown)
		preview.shown, preview.making = preview.making, nil
	}
	if !preview.open {
		return
	}
	s := &app.arm
	if preview.file >= len(s.files) || s.files[preview.file].removed {
		preview.open = false
		return
	}
	key := preview_key()
	if preview.making == nil && (preview.shown == nil || key != preview.key) {
		preview_start()
	}
}

// ---- the job ----------------------------------------------------------------------------------

arm_preview_run :: proc(job: ^Job, s: usecases.Services) {
	a := &job.arm
	engine := job.engine.? or_else {}
	source := job.reads[0].arm.source
	target := job.reads[1].arm.target
	if a.hands != nil {
		m, e := usecases.arm_mapping_from_names(source.rig, a.hands)
		if e != "" {
			job.error = e
			return
		}
		source.mapping = m
	}
	if a.request.target_mapping != nil {
		m, e := usecases.arm_mapping_from_names(target.rig, a.request.target_mapping)
		if e != "" {
			job.error = e
			return
		}
		target.mapping = m
	}
	for side in domain.Hand_Side {
		if q, given := a.palms[side].?; given {
			source.palms[side] = q
		}
		if q, given := a.request.target_palms[side].?; given {
			target.palms[side] = q
		}
	}
	profile, error := usecases.arm_calibrate(source, target)
	if error != "" {
		job.error = error
		return
	}
	baked: usecases.Arm_Baked
	if baked, error = usecases.arm_bake(s, source, a.clip, target, &profile, a.request.motion, a.request.fps); error != "" {
		job.error = error
		return
	}
	p := &a.preview
	p.target_rig, p.source_rig = target.rig, source.rig
	p.target_map, p.source_map = target.mapping, source.mapping
	p.baked, p.original = baked.baked, baked.original
	p.offset = baked.options.weapon_space_offset
	p.offsets = domain.weapon_offsets(source.rig, baked.original, baked.options)
	p.notes = baked.notes
	p.eye = domain.eye_position(target.rig, target.mapping)
	p.camera_bone = -1
	for name in ([?]string{"camera", "view_camera", "camera_root"}) {
		for b, i in source.rig.bones {
			if p.camera_bone < 0 && strings.equal_fold(b.name, name) {
				p.camera_bone = i
			}
		}
	}
	// Where the hands are through the clip (every frame of up to 60): what
	// first person looks at when the source has no camera of its own, and
	// what third person orbits.
	nt := len(target.rig.bones)
	world := make([]domain.Arm_XForm, nt, context.temp_allocator)
	count := 0
	for f := 0; f < p.baked.frames; f += max(1, p.baked.frames / 60) {
		domain.arm_to_world(target.rig, domain.arm_clip_frame(p.baked, nt, f), world)
		for h in target.mapping.hands {
			p.look += world[h.wrist].pos
			count += 1
		}
	}
	p.look = count > 0 ? p.look / f32(count) : p.eye + {30, 0, -10}
	domain.arm_to_world(target.rig, domain.arm_clip_frame(p.baked, nt, 0), world)
	p.radius = 10
	for h in target.mapping.hands {
		for bone in ([4]int{h.wrist, h.forearm, h.upper_arm, h.clavicle}) {
			if bone >= 0 {
				p.radius = max(p.radius, linalg.length(world[bone].pos - p.look))
			}
		}
	}
	// The arms' mesh: an FBX target's own, a model's read from its source or,
	// without one (a Steam install's stock arms), from its compiled model.
	notes := make([dynamic]string)
	append(&notes, ..p.notes)
	arms := target.reading
	if target.kind == .Model {
		reading, e := usecases.arm_model_reading(s, target.path, engine.path)
		if e != "" {
			append(&notes, fmt.aprintf("The arms' mesh is not shown: %s", e))
		}
		arms = reading
	}
	p.arms = arm_mesh_build(arms, target.rig)
	// The weapon: the model chosen, else a weapon source's own meshes (a
	// file's: the gun beside its arms, not the arms).
	weapon := source.reading
	if a.weapon != "" {
		reading, e := usecases.arm_model_reading(s, a.weapon, engine.path)
		if e != "" {
			append(&notes, fmt.aprintf("The weapon model is not shown: %s", e))
		}
		weapon = reading
	} else if !source.is_model {
		weapon = usecases.arm_weapon_reading(&source)
	}
	p.weapon = arm_mesh_build(weapon, source.rig)
	p.notes = notes[:]
	job.ok = true
}

// A file's meshes in a rig's space: each vertex carried from the file's
// bind onto the rig's rest by its strongest bone of the same name.
@(private = "file")
arm_mesh_build :: proc(reading: usecases.Retarget_Source, rig: domain.Arm_Skeleton) -> (m: Arm_Mesh) {
	bones := reading.skeleton.bones
	n := len(bones)
	if n == 0 || len(reading.meshes) == 0 {
		return
	}
	world := make([]matrix[4, 4]f32, n)
	inverse := make([]matrix[4, 4]f32, n)
	// What each bone's frame is stretched by: an armature exported at 100
	// (Drillimpact's and WRAD's arms) holds its bones in metres under it, so
	// an offset in a bone's frame is this short of the file's units.
	stretch := make([][3]f32, n)
	to_rig := make([]int, n)
	fallback := -1
	for b, i in bones {
		t := b.rest
		w := linalg.matrix4_from_trs_f32(t.translation, t.rotation, t.scale)
		if b.parent >= 0 {
			w = world[b.parent] * w
		}
		world[i] = w
		inverse[i] = linalg.matrix4_inverse_f32(w)
		stretch[i] = {linalg.length(w[0].xyz), linalg.length(w[1].xyz), linalg.length(w[2].xyz)}
		to_rig[i] = domain.arm_bone_index(rig, b.name)
		if fallback < 0 && to_rig[i] >= 0 {
			fallback = i
		}
	}
	if fallback < 0 {
		return
	}
	// File units to centimetres, from the lengths of bones both have.
	along, across: f32
	for b, i in bones {
		if b.parent < 0 || to_rig[i] < 0 || to_rig[b.parent] < 0 {
			continue
		}
		along += linalg.length(rig.rest_world[to_rig[i]].pos - rig.rest_world[to_rig[b.parent]].pos)
		across += linalg.length(world[i][3].xyz - world[b.parent][3].xyz)
	}
	scale: f32 = across > 1e-6 ? along / across : 1
	vertices, triangles := 0, 0
	for mesh in reading.meshes {
		vertices += len(mesh.positions)
		triangles += len(mesh.indices) / 3
	}
	m.rest = make([][3]f32, vertices)
	m.joints = make([][4]i32, vertices)
	m.weights = make([][4]f32, vertices)
	m.triangles = make([][3]u32, triangles)
	base, tri := 0, 0
	for mesh in reading.meshes {
		skinned := len(mesh.joints) == len(mesh.positions) && len(mesh.weights) == len(mesh.positions)
		for p, v in mesh.positions {
			strongest, best: int = fallback, -1
			weight: f32 = -1
			joints := [4]i32{-1, -1, -1, -1}
			weights: [4]f32
			if skinned {
				for k in 0 ..< 4 {
					j := int(mesh.joints[v][k])
					w := mesh.weights[v][k]
					if w <= 0 || j >= n || to_rig[j] < 0 {
						continue
					}
					joints[k], weights[k] = i32(to_rig[j]), w
					if w > weight {
						weight, best = w, j
					}
				}
			}
			if best >= 0 {
				strongest = best
			} else {
				joints[0], weights[0] = i32(to_rig[fallback]), 1
			}
			local := (inverse[strongest] * [4]f32{p.x, p.y, p.z, 1}).xyz * stretch[strongest] * scale
			r := rig.rest_world[to_rig[strongest]]
			m.rest[base + v] = r.pos + domain.arm_rotate(r.rot, local)
			m.joints[base + v], m.weights[base + v] = joints, weights
		}
		for i := 0; i + 2 < len(mesh.indices); i += 3 {
			a, b, c := mesh.indices[i], mesh.indices[i + 1], mesh.indices[i + 2]
			if int(max(a, b, c)) >= len(mesh.positions) {
				continue
			}
			m.triangles[tri] = {u32(base) + a, u32(base) + b, u32(base) + c}
			tri += 1
		}
		base += len(mesh.positions)
	}
	m.triangles = m.triangles[:tri]
	return
}

// ---- the popup --------------------------------------------------------------------------------

@(private = "file")
preview_data :: proc() -> ^Arm_Preview_Data {
	if preview.shown == nil || !preview.shown.ok {
		return nil
	}
	return &preview.shown.arm.preview
}

@(private = "file")
preview_frames :: proc() -> (frames: int, fps: f32) {
	d := preview_data()
	if d == nil {
		return 0, 30
	}
	return d.baked.frames, d.baked.fps > 0 ? d.baked.fps : 30
}

arm_preview_popup :: proc(delta: f32) {
	if !preview.open {
		return
	}
	s := &app.arm
	t := ui.theme
	frames, fps := preview_frames()
	duration := f32(max(frames - 1, 0)) / fps
	if preview.playing && frames > 1 {
		preview.time += delta
		if preview.time > duration {
			preview.time = math.mod(preview.time, duration)
		}
		windows[.Arm].again = true
	}
	switch {
	case key_pressed(sdl.K_ESCAPE):
		preview.open, preview.playing = false, false
		return
	case key_pressed(sdl.K_SPACE):
		preview.playing = !preview.playing
	case key_pressed(sdl.K_RIGHT):
		preview.playing = false
		preview.time = min(preview.time + 1 / fps, duration)
	case key_pressed(sdl.K_LEFT):
		preview.playing = false
		preview.time = max(preview.time - 1 / fps, 0)
	case key_pressed(sdl.K_HOME):
		preview_reset_view()
	}
	source := arm_source_of(preview.file)
	title_text := source != nil && preview.clip < len(source.clips) ? fmt.tprintf("%s · %s", filepath.base(source.path), source.clips[preview.clip].name) : ""
	if clay.UI(clay.ID("arm-preview-overlay"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_6, SPACE_6)},
		floating = {attachTo = .Root, zIndex = 50},
		backgroundColor = {0, 0, 0, 128},
	}) {
		if clay.UI(clay.ID("arm-preview"))({
			layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom},
			backgroundColor = t.surface,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			if row(SPACE_3) {
				title("Preview")
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(title_text, t.text_muted, SIZE_SMALL, .Mono)
				}
				_ = segmented("arm-preview-view", {"First person", "Third person"}, &preview.first)
			}
			preview_toolbar()
			preview_canvas()
			preview_legend()
			preview_transport(frames, fps, duration)
			if d := preview_data(); d != nil && len(d.notes) > 0 {
				if clay.UI(clay.ID("arm-preview-notes"))({
					layout = {sizing = {grow(), clay.SizingFit({max = px(72)})}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
					clip = {vertical = true, childOffset = clay.GetScrollOffset()},
				}) {
					for note in d.notes {
						label(note, t.text_muted, SIZE_SMALL)
					}
				}
			}
			blocked := arm_blocked(preview.row)
			if row() {
				if button("arm-preview-convert", "Convert", .Primary, enabled = blocked == "" && s.converting == nil) {
					preview.open, preview.playing = false, false
					arm_convert_start(preview.row)
				}
				if button("arm-preview-close", "Close") {
					preview.open, preview.playing = false, false
				}
				label("Esc", t.text_muted, SIZE_SMALL, wrap = .None)
				if blocked != "" {
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						muted(blocked, SIZE_SMALL)
					}
				}
			}
		}
	}
}

// The camera's settings on one row (first person), what is drawn on the next.
@(private = "file")
preview_toolbar :: proc() {
	t := ui.theme
	d := preview_data()
	if preview.first == 0 {
		if row(SPACE_3) {
			label("FOV", t.text, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {fixed(56), fit()}}}) {
				fov, ok := strconv.parse_f32(strings.trim_space(field_text(&preview.fov)))
				_ = field("arm-preview-fov", &preview.fov, "75", invalid = !ok || fov < 35 || fov > 120)
			}
			label("degrees", t.text_muted, SIZE_SMALL, wrap = .None)
			has_camera := d != nil && d.camera_bone >= 0
			_ = checkbox("arm-preview-authored", &preview.authored, enabled = has_camera)
			label("Authored camera", has_camera ? t.text : t.disabled, SIZE_SMALL, wrap = .None)
			if d != nil && !has_camera {
				label("No camera bone", t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
	if row(SPACE_3) {
		_ = checkbox("arm-preview-weapon", &preview.weapon)
		label("Weapon", t.text, SIZE_SMALL, wrap = .None)
		if d != nil && len(d.weapon.rest) == 0 && workspace_width() > 920 {
			label("Not loaded", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if button("arm-preview-weapon-model", "Weapon model…") {
			dialog_open_file(.Arm_Weapon)
		}
		if row := model_list_menu(.Arm_Weapon, "arm-preview-weapons", "Weapons of this project", 176); row != nil {
			arm_preview_weapon(row.path)
		}
		_ = checkbox("arm-preview-ghost", &preview.ghost)
		label("Show source", t.text, SIZE_SMALL, wrap = .None)
		_ = checkbox("arm-preview-skeleton", &preview.skeleton)
		label("Skeleton only", t.text, SIZE_SMALL, wrap = .None)
		_ = checkbox("arm-preview-wire", &ui.wireframe)
		label("Wireframe", t.text, SIZE_SMALL, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("arm-preview-reset", "Reset view", size = SIZE_SMALL) {
			preview_reset_view()
		}
	}
}

@(private = "file")
preview_canvas :: proc() {
	t := ui.theme
	canvas := clay.ID("arm-preview-canvas")
	over := hovered(canvas)
	if over && ui.wheel.y != 0 {
		if preview.first == 0 {
			preview.push += ui.wheel.y * 2
		} else {
			preview.zoom = clamp(preview.zoom * math.pow(1.15, ui.wheel.y), 0.2, 8)
		}
		ui.wheel = {}
	}
	if ui.pressed && over {
		preview.dragging, preview.last = true, ui.pointer
	}
	if preview.dragging {
		if !ui.down {
			preview.dragging = false
		} else {
			move := ui.pointer - preview.last
			preview.last = ui.pointer
			if preview.first == 0 {
				preview.look_yaw -= move.x * 0.004
				preview.look_pitch = clamp(preview.look_pitch + move.y * 0.004, -1.2, 1.2)
			} else {
				preview.yaw -= move.x * 0.01
				preview.pitch = clamp(preview.pitch + move.y * 0.01, -1.45, 1.45)
			}
		}
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Arm_Preview_Draw{}
	if clay.UI(clay.ID("arm-preview-viewport"))({
		layout = {sizing = {grow(), grow()}},
		backgroundColor = t.viewport,
		clip = {horizontal = true, vertical = true},
	}) {
		if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
			text := ""
			switch {
			case preview.making != nil && preview.shown == nil:
				text = "Baking the clip onto the target…"
			case arm_target_of() == nil:
				text = "Choose a target to preview the clip on it."
			case preview.shown != nil && !preview.shown.ok:
				text = preview.shown.error
			}
			if text != "" {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(520)}), fit()}, padding = pad(SPACE_3, SPACE_2)}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}, backgroundColor = t.raised, cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
					label(text, t.text, SIZE_BODY)
				}
			}
			if preview.making != nil && preview.shown != nil {
				if clay.UI()({layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)}, floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}}, backgroundColor = t.raised, cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
					label("Baking again…", t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
			hint := preview.first == 0 ? "Drag to look around · wheel to move forward · Home resets" : "Drag to orbit · wheel to zoom · Home resets"
			if clay.UI()({layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)}, floating = {attachTo = .Parent, attachment = {element = .RightBottom, parent = .RightBottom}, offset = {-px(SPACE_2), -px(SPACE_2)}}}) {
				label(hint, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

@(private = "file")
preview_legend :: proc() {
	t := ui.theme
	swatch :: proc(color: clay.Color, text: string) {
		if clay.UI()({layout = {sizing = {fixed(12), fixed(12)}}, backgroundColor = color, cornerRadius = clay.CornerRadiusAll(px(2))}) {}
		label(text, ui.theme.text_muted, SIZE_SMALL, wrap = .None)
	}
	if row(SPACE_2) {
		if !preview.skeleton {
			swatch(t.mesh, "Your arms")
		}
		swatch(t.info, "Arm bones")
		if d := preview_data(); preview.weapon && d != nil && len(d.weapon.rest) > 0 {
			swatch(t.border_strong, "Weapon")
		}
		if preview.ghost {
			swatch(t.warning, "Source (ghost)")
		}
	}
}

@(private = "file")
preview_transport :: proc(frames: int, fps, duration: f32) {
	t := ui.theme
	if row(SPACE_3) {
		if button("arm-preview-play", preview.playing ? "Pause" : "Play", enabled = frames > 1) {
			preview.playing = !preview.playing
		}
		label("Space", t.text_muted, SIZE_SMALL, wrap = .None)
		bar := clay.ID("arm-preview-scrub")
		if ui.pressed && hovered(bar) {
			preview.scrubbing = true
		}
		if !ui.down {
			preview.scrubbing = false
		}
		if preview.scrubbing && duration > 0 {
			if data := clay.GetElementData(bar); data.found && data.boundingBox.width > 0 {
				preview.time = clamp((ui.pointer.x - data.boundingBox.x) / data.boundingBox.width, 0, 1) * duration
				preview.playing = false
			}
		}
		fraction := duration > 0 ? preview.time / duration : 0
		if clay.UI(bar)({layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, childAlignment = {y = .Center}}}) {
			if clay.UI()({layout = {sizing = {grow(), fixed(4)}}, backgroundColor = t.border, cornerRadius = clay.CornerRadiusAll(px(2))}) {
				if clay.UI()({layout = {sizing = {clay.SizingPercent(fraction), grow()}}, backgroundColor = t.accent_text, cornerRadius = clay.CornerRadiusAll(px(2))}) {
					if clay.UI()({
						layout = {sizing = {fixed(12), fixed(12)}},
						floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .RightCenter}},
						backgroundColor = t.accent_text,
						cornerRadius = clay.CornerRadiusAll(px(6)),
					}) {}
				}
			}
		}
		frame := frames > 0 ? min(int(preview.time * fps + 0.5), frames - 1) : 0
		label(fmt.tprintf("Frame %d of %d · %.2f s", frame + 1, max(frames, 0), preview.time), t.text, SIZE_SMALL, .Mono, .None)
	}
}

// ---- drawing ----------------------------------------------------------------------------------

@(private = "file")
View :: struct {
	pos:          [3]f32,
	fwd, left, up: [3]f32,
	focal:        f32,
	center:       [2]f32,
}

@(private = "file")
view_project :: proc(v: View, p: [3]f32) -> (screen: [2]f32, depth: f32, ok: bool) {
	d := p - v.pos
	z := linalg.dot(d, v.fwd)
	if z < 1 {
		return {}, z, false
	}
	return {v.center.x - linalg.dot(d, v.left) / z * v.focal, v.center.y - linalg.dot(d, v.up) / z * v.focal}, z, true
}

@(private = "file")
basis_of :: proc(fwd: [3]f32) -> quaternion128 {
	f := linalg.normalize0(fwd)
	left := linalg.cross([3]f32{0, 0, 1}, f)
	if linalg.length2(left) < 1e-6 {
		left = {0, 1, 0}
	}
	left = linalg.normalize(left)
	return domain.arm_from_rows(f, left, linalg.cross(f, left))
}

arm_preview_draw :: proc(box: clay.BoundingBox, _: Arm_Preview_Draw) {
	d := preview_data()
	if d == nil || box.width <= 0 || box.height <= 0 || d.baked.frames == 0 {
		return
	}
	t := ui.theme
	nt, ns := len(d.target_rig.bones), len(d.source_rig.bones)
	fps := d.baked.fps > 0 ? d.baked.fps : 30
	frame := clamp(int(preview.time * fps + 0.5), 0, d.baked.frames - 1)
	target := make([]domain.Arm_XForm, nt, context.temp_allocator)
	domain.arm_to_world(d.target_rig, domain.arm_clip_frame(d.baked, nt, frame), target)
	source := make([]domain.Arm_XForm, ns, context.temp_allocator)
	sframe := clamp(frame, 0, max(d.original.frames - 1, 0))
	if d.original.frames > 0 {
		domain.arm_to_world(d.source_rig, domain.arm_clip_frame(d.original, ns, sframe), source)
	} else {
		copy(source, d.source_rig.rest_world)
	}
	// The source moved where the weapon is held on the target.
	offset, fixed := d.offset.?
	if sframe < len(d.offsets) {
		offset = d.offsets[sframe]
	}
	if !fixed {
		count := 0
		for h in d.target_map.hands {
			if sh, ok := domain.hand_of(d.source_map, h.side); ok {
				offset += target[h.wrist].pos - source[sh.wrist].pos
				count += 1
			}
		}
		offset = count > 0 ? offset / f32(count) : {}
	}
	moved := make([]domain.Arm_XForm, ns, context.temp_allocator)
	for x, i in source {
		moved[i] = {x.pos + offset, x.rot}
	}

	v := View{center = {box.x + box.width / 2, box.y + box.height / 2}}
	fov := f32(50)
	if preview.first == 0 {
		fov = 75
		if f, ok := strconv.parse_f32(strings.trim_space(field_text(&preview.fov))); ok {
			fov = clamp(f, 35, 120)
		}
		// The library's framing: a source with a camera looks along its view
		// (forward), else the eye looks at the hands' average through the clip.
		q := d.camera_bone >= 0 ? quaternion128(1) : basis_of(d.look - d.eye)
		v.pos = d.eye
		if preview.authored && d.camera_bone >= 0 && d.camera_bone < ns {
			motion := domain.arm_to_local(d.source_rig.rest_world[d.camera_bone], source[d.camera_bone])
			v.pos = d.eye + domain.arm_rotate(q, motion.pos)
			q = domain.arm_normalize_q(q * motion.rot)
		}
		q = domain.arm_normalize_q(q * domain.arm_axis_angle({0, 0, 1}, preview.look_yaw) * domain.arm_axis_angle({0, 1, 0}, preview.look_pitch))
		v.fwd, v.left, v.up = domain.arm_rotate(q, {1, 0, 0}), domain.arm_rotate(q, {0, 1, 0}), domain.arm_rotate(q, {0, 0, 1})
		v.pos += v.fwd * preview.push
	} else {
		dir := [3]f32{math.cos(preview.pitch) * math.cos(preview.yaw), math.cos(preview.pitch) * math.sin(preview.yaw), math.sin(preview.pitch)}
		v.pos = d.look + dir * d.radius * 3.2 / preview.zoom
		q := basis_of(-dir)
		v.fwd, v.left, v.up = domain.arm_rotate(q, {1, 0, 0}), domain.arm_rotate(q, {0, 1, 0}), domain.arm_rotate(q, {0, 0, 1})
	}
	// Across a 16:9 screen: a wider preview shows more beside it, not less
	// above and below.
	v.focal = min(box.width, box.height * 16 / 9) / 2 / math.tan(math.to_radians(fov) / 2)

	if !preview.skeleton || preview.weapon {
		draw_meshes(box, v, d, target, moved, t)
	}
	bones :: proc(v: View, rig: domain.Arm_Skeleton, world: []domain.Arm_XForm, keep: []bool, color: sdl.FColor, width: f32) {
		for b, i in rig.bones {
			if keep != nil && !keep[i] || b.parent < 0 || keep != nil && !keep[b.parent] {
				continue
			}
			a, _, ok_a := view_project(v, world[b.parent].pos)
			c, _, ok_c := view_project(v, world[i].pos)
			if ok_a && ok_c {
				stroke(a, c, width, color)
			}
		}
		for x, i in world {
			if keep != nil && !keep[i] {
				continue
			}
			if p, _, ok := view_project(v, x.pos); ok {
				disc(p, width * 1.4, color)
			}
		}
	}
	// The target's arm bones (those detection mapped and what lies between).
	keep := domain.arm_owned_bones(d.target_rig, d.target_map)
	if preview.ghost {
		ghost := to_fcolor(t.warning)
		ghost.a = 0.75
		bones(v, d.source_rig, moved, domain.arm_owned_bones(d.source_rig, d.source_map), ghost, max(1, px(1.5)))
	}
	bones(v, d.target_rig, target, keep, to_fcolor(t.info), max(1.5, px(2)))
	studio_axes(box, {-v.left, v.up, -v.fwd})
}

// The arms and the weapon through the rasterizer, with a depth buffer: a
// hand on a grip shows in front of it however the triangles are ordered.
@(private = "file")
arm_canvas: struct {
	texture: ^sdl.Texture,
	target:  raster.Target,
}

@(private = "file")
draw_meshes :: proc(box: clay.BoundingBox, v: View, d: ^Arm_Preview_Data, target, moved: []domain.Arm_XForm, t: Palette) {
	meshes: [2]^Arm_Mesh
	rests: [2][]domain.Arm_XForm
	poses: [2][]domain.Arm_XForm
	tints: [2]clay.Color
	count := 0
	if !preview.skeleton && len(d.arms.rest) > 0 {
		meshes[count], rests[count], poses[count], tints[count] = &d.arms, d.target_rig.rest_world, target, t.mesh
		count += 1
	}
	if preview.weapon && len(d.weapon.rest) > 0 {
		meshes[count], rests[count], poses[count], tints[count] = &d.weapon, d.source_rig.rest_world, moved, t.border_strong
		count += 1
	}
	if count == 0 {
		return
	}
	vertices, triangles := 0, 0
	for m in meshes[:count] {
		vertices += len(m.rest)
		triangles += len(m.triangles)
	}
	screen := make([][3]f32, vertices, context.temp_allocator)
	uv := make([][2]f32, vertices, context.temp_allocator)
	color := make([][4]f32, vertices, context.temp_allocator)
	normal := make([][3]f32, vertices, context.temp_allocator)
	world := make([][3]f32, vertices, context.temp_allocator)
	visible := make([]bool, vertices, context.temp_allocator)
	tris := make([dynamic][3]i32, 0, triangles, context.temp_allocator)
	base := 0
	for m, k in meshes[:count] {
		skin := make([]domain.Arm_XForm, len(rests[k]), context.temp_allocator)
		for r, i in rests[k] {
			skin[i] = domain.arm_compose(poses[k][i], domain.arm_inverse(r))
		}
		for p, i in m.rest {
			sum: [3]f32
			total: f32
			for j in 0 ..< 4 {
				b, w := m.joints[i][j], m.weights[i][j]
				if b < 0 || w <= 0 || int(b) >= len(skin) {
					continue
				}
				x := skin[b]
				sum += w * (x.pos + domain.arm_rotate(x.rot, p))
				total += w
			}
			at := base + i
			world[at] = total > 0 ? sum / total : p
			s, z, ok := view_project(v, world[at])
			// Depth as 1/z: it interpolates linearly across the screen, and
			// is larger nearer, as the rasterizer wants.
			screen[at], visible[at] = {s.x - box.x, s.y - box.y, ok ? 1 / z : 0}, ok
		}
		for tri in m.triangles {
			a, b, c := i32(base) + i32(tri[0]), i32(base) + i32(tri[1]), i32(base) + i32(tri[2])
			n := linalg.cross(world[b] - world[a], world[c] - world[a])
			normal[a] += n
			normal[b] += n
			normal[c] += n
			// A triangle reaching behind the eye is left out, not clipped.
			if visible[a] && visible[b] && visible[c] {
				append(&tris, [3]i32{a, b, c})
			}
		}
		tint := [3]f32{srgb_to_linear(tints[k].r / 255), srgb_to_linear(tints[k].g / 255), srgb_to_linear(tints[k].b / 255)}
		for i in 0 ..< len(m.rest) {
			at := base + i
			n := linalg.normalize0(normal[at])
			color[at] = studio_two_sided(n, v.left, v.up, v.fwd, {tint.x, tint.y, tint.z, 1})
		}
		base += len(m.rest)
	}
	width, height := int(math.ceil(box.width)), int(math.ceil(box.height))
	if width <= 0 || height <= 0 {
		return
	}
	c := &arm_canvas
	if c.texture == nil || c.target.width != width || c.target.height != height {
		if c.texture != nil {
			sdl.DestroyTexture(c.texture)
		}
		c.texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STREAMING, i32(width), i32(height))
		if c.texture == nil {
			return
		}
		_ = sdl.SetTextureBlendMode(c.texture, sdl.BLENDMODE_BLEND_PREMULTIPLIED)
		delete(c.target.color, ui.ctx.allocator)
		delete(c.target.depth, ui.ctx.allocator)
		c.target = {width = width, height = height, color = make([]u32, width * height, ui.ctx.allocator), depth = make([]f32, width * height, ui.ctx.allocator)}
	}
	shared_raster_start()
	materials := [1]raster.Material{{two_sided = true}}
	material := make([]u16, len(tris), context.temp_allocator)
	c.target.wire = ui.wireframe ? 0.6 * ui.scale : 0
	raster.draw(&raster_pool.pool, c.target, {screen = screen, uv = uv, color = color, triangles = tris[:], material = material, materials = materials[:]})
	_ = sdl.UpdateTexture(c.texture, nil, raw_data(c.target.color), i32(width * 4))
	destination := sdl.FRect{box.x, box.y, f32(width), f32(height)}
	_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &destination)
}
