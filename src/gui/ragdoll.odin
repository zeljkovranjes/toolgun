package main

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Ragdoll and hitboxes' window: a rigged model's physics bodies, joints and
// hitboxes, fitted by the use case, previewed over the textured model, tuned
// body by body and written as `toolgun ragdoll` writes them. Reading and
// writing run on jobs; a fit takes milliseconds and runs as settings change.

// What a ragdoll job takes and gives.
Ragdoll_Job :: struct {
	reference: usecases.Ragdoll_Reference_Choice,
	session:   usecases.Ragdoll_Session,
	ragdoll:   domain.Ragdoll,
	request:   usecases.Ragdoll_Write_Request,
	result:    usecases.Ragdoll_Write_Result,
}

Ragdoll_Output_Mode :: enum {
	Into_Model,
	New_Model,
}

Ragdoll_State :: struct {
	started:     bool,
	path:        string,
	opening:     ^Job,
	// The job a model was read by, kept while it is shown.
	opened:      ^Job,
	reference:   usecases.Ragdoll_Reference_Choice,
	mode:        domain.Ragdoll_Mode,
	density:     Field,
	mass:        Field,
	percentile:  Field,
	capsules:    bool,
	hitboxes:    bool,
	// Changes to bodies, by bone name, in the window's memory.
	edits:       [dynamic]usecases.Ragdoll_Body_Edit,
	// The fitted ragdoll, in its own memory; fit_error says why there is none.
	arena:       virtual.Arena,
	ragdoll:     domain.Ragdoll,
	fitted:      bool,
	fit_error:   string,
	fit_ms:      f64,
	stale:       bool,
	selected:    int,
	output_mode: Ragdoll_Output_Mode,
	output:      Field,
	writing:     ^Job,
	written:     ^Job,
	camera:      Camera,
	show:        bit_set[Ragdoll_Show],
	pose:        f32,
	posed_at:    f32,
	view:        Rig_View,
	view_of:     ^Job,
	// The install the shown model was read with: its content and limits.
	engine_for:  string,
}

RAGDOLL_DENSITY_HELP :: "Kilograms per cubic metre; 900 is s&box's flesh, the Human's own."
// The density field's default: domain.RAGDOLL_DENSITY as text.
RAGDOLL_DENSITY_TEXT :: "900"

ragdoll_open_window :: proc() {
	s := &app.ragdoll
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Ragdoll, "toolgun · Ragdoll and hitboxes", size, {720, 480}) {
		return
	}
	if windows[.Ragdoll].focus == 0 {
		windows[.Ragdoll].focus = clay.ID("ragdoll-open").id
	}
	if s.started {
		return
	}
	s.started = true
	s.hitboxes = true
	s.selected = -1
	s.camera = CAMERA_DEFAULT
	s.show = {.Mesh, .Shapes, .Joints}
	field_set(&s.density, RAGDOLL_DENSITY_TEXT)
	field_set(&s.percentile, "70")
}

ragdoll_window_closed :: proc() {
	ragdoll_preview_free()
}

ragdoll_busy :: proc() -> bool {
	s := &app.ragdoll
	return jobs_collect(s.opening, s.writing) || ragdoll_shot_pending()
}

// The model shown, once read.
ragdoll_session :: proc() -> ^usecases.Ragdoll_Session {
	s := &app.ragdoll
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.ragdoll.session
}

ragdoll_open_file :: proc(path: string) {
	s := &app.ragdoll
	lower := strings.to_lower(path, context.temp_allocator)
	known := false
	for e in ([?]string{".vmdl", ".fbx", ".glb", ".gltf", ".vrm", ".dmx"}) {
		known ||= strings.has_suffix(lower, e)
	}
	if !known {
		s.fit_error = fmt.aprintf("%s is not a model this tool reads: choose a .vmdl, .fbx, .glb, .gltf or .dmx.", filepath.base(path), allocator = ui.ctx.allocator)
		return
	}
	job_drop(&s.opening)
	s.path = strings.clone(path, ui.ctx.allocator)
	job := job_new(.Ragdoll_Open)
	job.path = job_text(job, path)
	job.engine = app.engine
	s.engine_for = ragdoll_engine_path()
	job.ragdoll.reference = s.reference
	s.opening = job_go(job)
	s.fit_error = ""
	windows[.Ragdoll].again = true
}

ragdoll_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.ragdoll
	#partial switch purpose {
	case .Ragdoll_Model:
		ragdoll_open_file(path)
	case .Ragdoll_Output:
		out := path
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			out = strings.concatenate({out, ".vmdl"}, context.temp_allocator)
		}
		field_set(&s.output, out)
		s.output_mode = .New_Model
	}
	windows[.Ragdoll].again = true
}

ragdoll_job_run :: proc(job: ^Job, s: usecases.Services) {
	r := &job.ragdoll
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Ragdoll_Open:
		r.session, job.error = usecases.ragdoll_open(s, job.path, engine.path, r.reference, images = true)
		job.ok = job.error == ""
	case .Ragdoll_Write:
		session := &job.reads[0].ragdoll.session
		r.result, job.error = usecases.ragdoll_write(s, session^, r.ragdoll, r.request, engine.path)
		job.ok = job.error == ""
	}
}

@(private = "file")
ragdoll_engine_path :: proc() -> string {
	engine, ok := app.engine.?
	return ok ? strings.clone(engine.path, ui.ctx.allocator) : ""
}

@(private = "file")
ragdoll_poll :: proc() {
	s := &app.ragdoll
	// A model read before the install was found (or with another) is read
	// again with it: its s&box paths and the Human's limits come from it.
	if s.path != "" && s.opening == nil && s.writing == nil {
		if engine, ok := app.engine.?; ok && engine.path != s.engine_for {
			ragdoll_open_file(s.path)
		}
	}
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			s.view_of = nil
			job_drop(&s.opened)
			s.opened, s.opening = s.opening, nil
			clear(&s.edits)
			s.selected = -1
			s.stale = true
			job_drop(&s.written)
			if field_text(&s.output) == "" || s.opened.ragdoll.session.source.kind != .VMDL {
				field_set(&s.output, ragdoll_default_output(s.path))
			}
			s.output_mode = s.opened.ragdoll.session.source.kind == .VMDL ? .Into_Model : .New_Model
		} else {
			s.fit_error = strings.clone(s.opening.error, ui.ctx.allocator)
			job_drop(&s.opening)
		}
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.written)
		s.written, s.writing = s.writing, nil
	}
	session := ragdoll_session()
	if session == nil {
		return
	}
	if s.view_of != s.opened {
		view_build(&s.view, &session.source)
		rig := domain.analyze(session.source.skeleton, context.temp_allocator)
		view_frame(&s.view, &session.source, {up = rig.up, forward = rig.forward, left = rig.left})
		s.view_of = s.opened
		s.posed_at = math.INF_F32
	}
	if s.stale {
		ragdoll_refit()
	}
	if s.posed_at != s.pose {
		ragdoll_view_pose()
		s.posed_at = s.pose
	}
}

// A new model's default path: beside the file, named after it.
@(private = "file")
ragdoll_default_output :: proc(path: string) -> string {
	stem := filepath.stem(path)
	return fmt.aprintf("%s/%s_ragdoll.vmdl", filepath.dir(path), strings.to_lower(stem, context.temp_allocator), allocator = ui.ctx.allocator)
}

// The fit's options as the fields give them, and what is wrong with a field.
@(private = "file")
ragdoll_options :: proc() -> (options: domain.Ragdoll_Options, problem: string) {
	s := &app.ragdoll
	options.mode = s.mode
	options.capsules_only = s.capsules
	options.no_hitboxes = !s.hitboxes
	if text := strings.trim_space(field_text(&s.density)); text != "" {
		v, ok := strconv.parse_f32(text)
		if !ok || v < 1 || v > 20000 {
			return options, fmt.tprintf("Density %s is not a number from 1 to 20000.", text)
		}
		options.density = v
	}
	if text := strings.trim_space(field_text(&s.mass)); text != "" {
		v, ok := strconv.parse_f32(text)
		if !ok || v < 0.01 || v > 100000 {
			return options, fmt.tprintf("Total mass %s is not a number from 0.01 to 100000.", text)
		}
		options.total_mass = v
	}
	if text := strings.trim_space(field_text(&s.percentile)); text != "" {
		v, ok := strconv.parse_f32(text)
		if !ok || v < 50 || v > 100 {
			return options, fmt.tprintf("Skin taken in %s is not a number from 50 to 100.", text)
		}
		options.percentile = v / 100
	}
	return
}

// Fits the ragdoll again with the options and edits as they stand.
ragdoll_refit :: proc() {
	s := &app.ragdoll
	s.stale = false
	session := ragdoll_session()
	if session == nil {
		return
	}
	options, problem := ragdoll_options()
	if problem != "" {
		return
	}
	virtual.arena_free_all(&s.arena)
	ragdoll, seconds, error := usecases.ragdoll_fit(session^, options, s.edits[:], virtual.arena_allocator(&s.arena))
	s.fit_ms = seconds * 1000
	s.fitted = error == ""
	s.fit_error = error == "" ? "" : strings.clone(error, virtual.arena_allocator(&s.arena))
	s.ragdoll = ragdoll
	if s.selected >= len(ragdoll.bodies) {
		s.selected = -1
	}
	s.posed_at = math.INF_F32
	windows[.Ragdoll].again = true
}

// The edit of a body, made when it has none.
ragdoll_edit_for :: proc(bone: string) -> ^domain.Ragdoll_Edit {
	s := &app.ragdoll
	for &e in s.edits {
		if e.bone == bone {
			return &e.edit
		}
	}
	append(&s.edits, usecases.Ragdoll_Body_Edit{bone = strings.clone(bone, ui.ctx.allocator)})
	return &s.edits[len(s.edits) - 1].edit
}

@(private = "file")
ragdoll_blocked :: proc() -> string {
	s := &app.ragdoll
	session := ragdoll_session()
	switch {
	case s.opening != nil:
		return "Reading the model…"
	case session == nil:
		return "Open a rigged model first."
	case !s.fitted:
		return s.fit_error != "" ? s.fit_error : "No ragdoll fitted."
	}
	if _, problem := ragdoll_options(); problem != "" {
		return problem
	}
	if s.output_mode == .New_Model || session.source.kind != .VMDL {
		out := strings.trim_space(field_text(&s.output))
		if out == "" {
			return "Name the new .vmdl."
		}
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			return "The new model must be a .vmdl."
		}
	}
	return ""
}

ragdoll_write_start :: proc() {
	s := &app.ragdoll
	if s.writing != nil || ragdoll_blocked() != "" {
		return
	}
	job := job_new(.Ragdoll_Write)
	allocator := job_allocator(job)
	job.engine = app.engine
	r := s.ragdoll
	r.bodies = clone_slice(r.bodies, allocator)
	r.joints = clone_slice(r.joints, allocator)
	r.hitboxes = clone_slice(r.hitboxes, allocator)
	r.notes = nil
	job.ragdoll.ragdoll = r
	if s.output_mode == .New_Model || ragdoll_session().source.kind != .VMDL {
		job.ragdoll.request.to = job_text(job, strings.trim_space(field_text(&s.output)))
	}
	s.writing = job_go_reading(job, s.opened)
	windows[.Ragdoll].again = true
}

@(private = "file")
clone_slice :: proc(a: []$T, allocator := context.allocator) -> []T {
	out := make([]T, len(a), allocator)
	copy(out, a)
	return out
}

@(private = "file")
ragdoll_command :: proc() -> string {
	s := &app.ragdoll
	session := ragdoll_session()
	to := ""
	if s.output_mode == .New_Model || session != nil && session.source.kind != .VMDL {
		to = strings.trim_space(field_text(&s.output))
	}
	density := strings.trim_space(field_text(&s.density))
	if density == RAGDOLL_DENSITY_TEXT {
		density = ""
	}
	percentile := strings.trim_space(field_text(&s.percentile))
	if percentile == "70" {
		percentile = ""
	} else if v, ok := strconv.parse_f32(percentile); ok {
		percentile = fmt.tprintf("%g", v / 100)
	}
	return presenters.ragdoll_command({
		model      = s.path,
		to         = to,
		mode       = s.mode,
		reference  = s.reference,
		density    = density,
		mass       = strings.trim_space(field_text(&s.mass)),
		percentile = percentile,
		capsules   = s.capsules,
		hitboxes   = s.hitboxes,
		edits      = s.edits[:],
	})
}

// ---- the window -------------------------------------------------------------------------------

ragdoll_frame :: proc() {
	ragdoll_poll()
	ragdoll_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		ragdoll_open_file(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_W, CTRL):
		window_close(.Ragdoll)
		return
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Ragdoll_Model)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(ragdoll_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		ragdoll_write_start()
	}
	t := ui.theme
	if clay.UI(clay.ID("ragdoll-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		ragdoll_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			ragdoll_main()
			ragdoll_side()
		}
	}
}

@(private = "file")
ragdoll_summary :: proc() -> string {
	s := &app.ragdoll
	session := ragdoll_session()
	if session == nil || !s.fitted {
		return "Physics bodies, joints and hitboxes for a rigged model."
	}
	r := s.ragdoll
	return fmt.tprintf("%s, %s, %s · %.1f kg · %.0f%% of the skin inside a shape · %s", presenters.plural(len(r.bodies), "body", "bodies"), presenters.plural(len(r.joints), "joint", "joints"), presenters.plural(len(r.hitboxes), "hitbox", "hitboxes"), r.total_mass, r.coverage * 100, presenters.ragdoll_mode_text(r, session.preset))
}

@(private = "file")
ragdoll_header :: proc() {
	s := &app.ragdoll
	t := ui.theme
	blocked := ragdoll_blocked()
	busy := s.writing != nil
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			title("Ragdoll and hitboxes")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(ragdoll_summary(), t.text_muted, SIZE_SMALL)
			}
			if blocked != "" && !busy {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(300)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			if button("ragdoll-write", busy ? "Writing…" : "Write ragdoll", .Primary, enabled = blocked == "" && !busy) {
				ragdoll_write_start()
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command_line("ragdoll-copy-command", ragdoll_command())
	}
}

@(private = "file")
ragdoll_main :: proc() {
	s := &app.ragdoll
	t := ui.theme
	if clay.UI(clay.ID("ragdoll-main"))({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom}}) {
		ragdoll_result()
		if s.opened == nil && s.opening == nil {
			ragdoll_empty()
			return
		}
		if row() {
			angle := int(s.camera.angle)
			if segmented("ragdoll-angle", PREVIEW_ANGLES[:], &angle) {
				s.camera.angle = View_Angle(angle)
			}
			for name, show in RAGDOLL_SHOW_NAMES {
				on := show in s.show
				if checkbox("ragdoll-show", &on, index = u32(show)) {
					if on {
						s.show += {show}
						// Shapes and hitboxes take turns.
						if show == .Shapes {
							s.show -= {.Hitboxes}
						} else if show == .Hitboxes {
							s.show -= {.Shapes}
						}
					} else {
						s.show -= {show}
					}
				}
				label(name, t.text, SIZE_SMALL, wrap = .None)
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("ragdoll-reset-view", "Reset view", size = SIZE_SMALL) {
				keep := s.camera
				s.camera = CAMERA_DEFAULT
				s.camera.show_mesh, s.camera.show_bones = keep.show_mesh, keep.show_bones
			}
		}
		canvas := clay.ID("ragdoll-canvas")
		ragdoll_preview_input(canvas)
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Ragdoll_Draw{}
		if clay.UI(clay.ID("ragdoll-viewport"))({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				ragdoll_overlay()
			}
		}
		// The test pose: every joint bent to a share of its limits.
		if row(SPACE_3) {
			label("Test pose", t.text, SIZE_SMALL, .Semibold, .None)
			value := (s.pose + 1) / 2
			if v, changed := ragdoll_slider("ragdoll-pose", value); changed {
				s.pose = math.round((v * 2 - 1) * 20) / 20
			}
			if clay.UI()({layout = {sizing = {fixed(px(150)), fit()}}}) {
				label(ragdoll_pose_text(s.pose), t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if link("ragdoll-pose-rest", "Rest", size = SIZE_SMALL) {
				s.pose = 0
			}
		}
	}
}

@(private = "file")
ragdoll_pose_text :: proc(pose: f32) -> string {
	switch {
	case pose == 0:
		return "Rest"
	case pose > 0:
		return fmt.tprintf("%.0f%% of each limit", pose * 100)
	}
	return fmt.tprintf("%.0f%% the other way", -pose * 100)
}

// What shows over the preview: reading, a failure, or the body under the pointer.
@(private = "file")
ragdoll_overlay :: proc() {
	s := &app.ragdoll
	t := ui.theme
	text := ""
	switch {
	case s.opening != nil:
		text = fmt.tprintf("Reading %s…", filepath.base(s.path))
	case ragdoll_session() == nil:
		text = "Open a rigged model to preview its ragdoll."
	}
	if text != "" {
		if clay.UI()({layout = {sizing = {fit(), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
			muted(text)
		}
		return
	}
	if s.selected >= 0 && s.selected < len(s.ragdoll.bodies) {
		b := s.ragdoll.bodies[s.selected]
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
			floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			label(fmt.tprintf("%s · %s · %s", b.name, presenters.ragdoll_shape_name(b.shape), presenters.ragdoll_size_text(b)), t.text, SIZE_SMALL, .Mono, .None)
		}
	}
}

// Orbit by dragging, zoom with the wheel, click a shape to select its body.
@(private = "file")
ragdoll_preview_input :: proc(canvas: clay.ElementId) {
	s := &app.ragdoll
	over := hovered(canvas)
	camera_input(&s.camera, over)
	if ui.released && s.camera.dragging {
		if !s.camera.moved {
			if data := clay.GetElementData(canvas); data.found {
				s.selected = ragdoll_pick(data.boundingBox)
			}
		}
		s.camera.dragging, s.camera.moved = false, false
	}
}

@(private = "file")
ragdoll_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("ragdoll-drop"))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_6), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = ui.dragging ? t.focus : t.border_strong, width = clay.BorderOutside(1)},
	}) {
		heading("No model yet")
		label("Open a rigged model: an s&box .vmdl (the Rigger's too), or an FBX, glTF/GLB or DMX with a skinned mesh. Its bodies, joints and hitboxes are fitted to its skin at once. Drop a file here or use Open model… (Ctrl+O).", t.text_muted, SIZE_SMALL)
		if button("ragdoll-drop-open", "Open model…") {
			dialog_open_file(.Ragdoll_Model)
		}
	}
	if s := &app.ragdoll; s.fit_error != "" {
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				body(s.fit_error)
			}
		}
	}
}

// What the last write did, or why it failed.
@(private = "file")
ragdoll_result :: proc() {
	s := &app.ragdoll
	t := ui.theme
	job := s.written
	if job == nil {
		return
	}
	if !job.ok {
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
				body(job.error)
				if row() {
					if button("ragdoll-result-copy", "Copy details") {
						copy_text(job.error)
					}
					if button("ragdoll-result-dismiss", "Dismiss") {
						job_drop(&s.written)
					}
				}
			}
		}
		return
	}
	result := job.ragdoll.result
	if banner(.Success) {
		glyph(.Success)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			body(fmt.tprintf("Wrote the ragdoll into %s", filepath.base(result.model_file)))
			for f in result.files {
				label(elide(f.path, .Mono, pxu(SIZE_SMALL), px(560), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			for n in result.notes {
				label(n, t.text_muted, SIZE_SMALL)
			}
			if row() {
				if button("ragdoll-result-show", show_in_file_manager_label()) {
					open_path(filepath.dir(result.model_file))
				}
				if button("ragdoll-result-copy-path", "Copy path") {
					copy_text(result.model_file)
				}
				if button("ragdoll-result-dismiss", "Dismiss") {
					job_drop(&s.written)
				}
			}
		}
	}
}

@(private = "file")
ragdoll_side :: proc() {
	t := ui.theme
	width: f32 = ui.width / ui.scale >= WIDE_LAYOUT ? 400 : 320
	if clay.UI(clay.ID("ragdoll-side"))({
		layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		ragdoll_model_panel()
		divider()
		ragdoll_fit_panel()
		divider()
		ragdoll_bodies_panel()
		divider()
		ragdoll_output_panel()
	}
}

@(private = "file")
ragdoll_model_panel :: proc() {
	s := &app.ragdoll
	t := ui.theme
	if column(SPACE_2) {
		if panel_heading("Model") {
			if button("ragdoll-open", "Open model…") {
				dialog_open_file(.Ragdoll_Model)
			}
			label("Ctrl+O", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if s.path == "" {
			muted("A rigged model: .vmdl, .fbx, .glb, .gltf or .dmx.", SIZE_SMALL)
			return
		}
		arm_path_line("ragdoll-path", s.path)
		if s.opening != nil {
			progress_bar(-1)
			return
		}
		session := ragdoll_session()
		if session == nil {
			if s.fit_error != "" {
				if banner(.Error) {
					glyph(.Error)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						body(s.fit_error)
					}
				}
			}
			return
		}
		limits := session.reference.source != "" ? filepath.base(session.reference.source) : "built-in copy of the Human's"
		key_values({{"Bones", fmt.tprintf("%d", len(session.source.skeleton.bones))}, {"Limits from", limits}, {"Fitted in", fmt.tprintf("%.0f ms", s.fit_ms)}}, mono_values = false, label_width = 96)
		for n in session.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
		if s.fitted {
			for n in s.ragdoll.notes {
				label(n, t.text_muted, SIZE_SMALL)
			}
		}
	}
}

@(private = "file")
RAGDOLL_MODES := [?]string{"Auto", "Humanoid", "Chains"}
@(private = "file")
RAGDOLL_REFERENCES := [?]string{"Human", "Citizen"}

@(private = "file")
ragdoll_fit_panel :: proc() {
	s := &app.ragdoll
	t := ui.theme
	if column(SPACE_3) {
		if panel_heading("Fit") {
			if link("ragdoll-defaults", "Defaults", size = SIZE_SMALL) {
				s.mode, s.capsules, s.hitboxes = .Auto, false, true
				field_set(&s.density, RAGDOLL_DENSITY_TEXT)
				field_set(&s.mass, "")
				field_set(&s.percentile, "70")
				s.stale = true
			}
		}
		if column(SPACE_1) {
			label("Bodies", t.text, SIZE_SMALL, .Semibold, .None)
			mode := int(s.mode)
			if segmented("ragdoll-mode", RAGDOLL_MODES[:], &mode) {
				s.mode = domain.Ragdoll_Mode(mode)
				s.stale = true
			}
			label("Humanoid: the Human's bodies by role. Chains: a body per bone with skin, for animals and props.", t.text_muted, SIZE_SMALL)
		}
		if column(SPACE_1) {
			label("Joint limits from", t.text, SIZE_SMALL, .Semibold, .None)
			reference := int(s.reference)
			if segmented("ragdoll-reference", RAGDOLL_REFERENCES[:], &reference) {
				s.reference = usecases.Ragdoll_Reference_Choice(reference)
				if s.path != "" {
					ragdoll_open_file(s.path)
				}
			}
		}
		number_row :: proc(id, name, help: string, f: ^Field, placeholder: string) {
			t := ui.theme
			if column(SPACE_1) {
				label(name, t.text, SIZE_SMALL, .Semibold, .None)
				if clay.UI()({layout = {sizing = {fixed(px(120)), fit()}}}) {
					if field(id, f, placeholder) {
						app.ragdoll.stale = true
					}
				}
				label(help, t.text_muted, SIZE_SMALL)
			}
		}
		number_row("ragdoll-density", "Density", RAGDOLL_DENSITY_HELP, &s.density, RAGDOLL_DENSITY_TEXT)
		number_row("ragdoll-mass", "Total mass", "Kilograms, shared by volume; empty: by density, a humanoid's kept to a person's of its height.", &s.mass, "by density")
		number_row("ragdoll-percentile", "Skin taken in", "Percent of each bone's skin its shape's radius takes in.", &s.percentile, "70")
		if _, problem := ragdoll_options(); problem != "" {
			if row(SPACE_2) {
				glyph(.Error, SIZE_SMALL)
				label(problem, t.text, SIZE_SMALL)
			}
		}
		if row() {
			if checkbox("ragdoll-capsules", &s.capsules) {
				s.stale = true
			}
			label("Capsules only (no boxes)", t.text, SIZE_SMALL, wrap = .None)
		}
		if row() {
			if checkbox("ragdoll-hitboxes", &s.hitboxes) {
				s.stale = true
			}
			label("Hitboxes, tagged as the Human's", t.text, SIZE_SMALL, wrap = .None)
		}
	}
}

@(private = "file")
ragdoll_bodies_panel :: proc() {
	s := &app.ragdoll
	t := ui.theme
	if !s.fitted {
		return
	}
	r := s.ragdoll
	if column(SPACE_2) {
		if panel_heading("Bodies") {
			label(fmt.tprintf("%.1f kg", r.total_mass), t.text_muted, SIZE_SMALL, wrap = .None)
		}
		muted("Select a body here or in the preview to change it.", SIZE_SMALL)
		list := clay.ID("ragdoll-bodies")
		_, _ = list_keys(list, &s.selected, len(r.bodies))
		if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
			for b, i in r.bodies {
				id := clay.ID("ragdoll-body", u32(i))
				if clicked(id) {
					s.selected = s.selected == i ? -1 : i
				}
				if clay.UI(id)(list_row(id, s.selected == i)) {
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(elide(b.name, .Mono, pxu(SIZE_SMALL), px(150)), t.text, SIZE_SMALL, .Mono, .None)
					}
					label(presenters.ragdoll_shape_name(b.shape), t.text_muted, SIZE_SMALL, wrap = .None)
					if clay.UI()({layout = {sizing = {fixed(px(64)), fit()}, childAlignment = {x = .Right}}}) {
						label(fmt.tprintf("%.1f kg", b.mass), t.text_muted, SIZE_SMALL, wrap = .None)
					}
				}
			}
		}
		if s.selected >= 0 && s.selected < len(r.bodies) {
			ragdoll_body_editor(s.selected)
		}
	}
}

// The selected body's sizes, mass and joint limits.
@(private = "file")
ragdoll_body_editor :: proc(i: int) {
	s := &app.ragdoll
	t := ui.theme
	b := s.ragdoll.bodies[i]
	edit := ragdoll_edit_for(b.name)
	joint := -1
	for j, k in s.ragdoll.joints {
		if j.child == i {
			joint = k
		}
	}
	if column(SPACE_2) {
		label(fmt.tprintf("%s: %s, %s", b.name, presenters.ragdoll_shape_name(b.shape), presenters.ragdoll_size_text(b)), t.text, SIZE_SMALL, .Semibold)
		changed := false
		scaled :: proc(id, name: string, value: ^f32, low, high: f32) -> (changed: bool) {
			t := ui.theme
			current := value^ > 0 ? value^ : 1
			if row(SPACE_2) {
				if clay.UI()({layout = {sizing = {fixed(px(80)), fit()}}}) {
					label(name, t.text, SIZE_SMALL, wrap = .None)
				}
				if v, moved := ragdoll_slider(id, (current - low) / (high - low)); moved {
					value^ = math.round((low + v * (high - low)) * 100) / 100
					changed = true
				}
				if clay.UI()({layout = {sizing = {fixed(px(56)), fit()}}}) {
					label(fmt.tprintf("%.2f×", current), t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
			return
		}
		changed |= scaled("ragdoll-radius", "Radius", &edit.radius_scale, 0.5, 1.5)
		changed |= scaled("ragdoll-length", "Length", &edit.length_scale, 0.5, 1.5)
		degrees :: proc(id, name: string, value: ^f32, current, high: f32) -> (changed: bool) {
			t := ui.theme
			shown := value^ > 0 ? value^ : current
			if row(SPACE_2) {
				if clay.UI()({layout = {sizing = {fixed(px(80)), fit()}}}) {
					label(name, t.text, SIZE_SMALL, wrap = .None)
				}
				if v, moved := ragdoll_slider(id, shown / high); moved {
					value^ = max(math.round(v * high), 1)
					changed = true
				}
				if clay.UI()({layout = {sizing = {fixed(px(56)), fit()}}}) {
					label(fmt.tprintf("%.0f°", shown), t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
			return
		}
		if joint >= 0 {
			j := s.ragdoll.joints[joint]
			switch j.kind {
			case .Cone:
				changed |= degrees("ragdoll-swing", "Swing", &edit.swing, j.swing, 120)
				changed |= degrees("ragdoll-twist", "Twist", &edit.twist, j.twist_max, 120)
			case .Hinge:
				changed |= degrees("ragdoll-flex", "Bends to", &edit.flex_max, j.max_angle + j.rest_bend, 175)
			}
		} else {
			muted("The root body: it has no joint above it.", SIZE_SMALL)
		}
		@(static) mass_field: Field
		@(static) mass_for: string
		if mass_for != b.name {
			mass_for = b.name
			field_set(&mass_field, edit.mass > 0 ? fmt.tprintf("%g", edit.mass) : "")
		}
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {fixed(px(80)), fit()}}}) {
				label("Mass", t.text, SIZE_SMALL, wrap = .None)
			}
			if clay.UI()({layout = {sizing = {fixed(px(96)), fit()}}}) {
				if field("ragdoll-body-mass", &mass_field, fmt.tprintf("%.1f", b.mass)) {
					v, ok := strconv.parse_f32(strings.trim_space(field_text(&mass_field)))
					edit.mass = ok && v > 0 ? v : 0
					changed = true
				}
			}
			label("kg", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if link("ragdoll-body-reset", "Reset this body", size = SIZE_SMALL) {
			edit^ = {}
			mass_for = ""
			changed = true
		}
		if changed {
			s.stale = true
		}
	}
}

@(private = "file")
ragdoll_output_panel :: proc() {
	s := &app.ragdoll
	t := ui.theme
	session := ragdoll_session()
	if column(SPACE_2) {
		if panel_heading("Output") {}
		vmdl_source := session != nil && session.source.kind == .VMDL
		if vmdl_source {
			mode := int(s.output_mode)
			if segmented("ragdoll-output-mode", {"Into the model", "New model"}, &mode) {
				s.output_mode = Ragdoll_Output_Mode(mode)
			}
		}
		if vmdl_source && s.output_mode == .Into_Model {
			muted("PhysicsShapeList, PhysicsJointList, PhysicsBodyMarkupList and HitboxSetList are written into the model as ModelDoc writes them, replacing its own; it is backed up first and nothing else in it changes.", SIZE_SMALL)
			return
		}
		label("New model", t.text_muted, SIZE_SMALL, wrap = .None)
		if row() {
			_ = field("ragdoll-output", &s.output, "model_ragdoll.vmdl", path = true)
			if button("ragdoll-output-choose", "Choose…") {
				dialog_save_file(.Ragdoll_Output)
			}
		}
		if vmdl_source {
			muted("A new .vmdl that pulls the model in as a prefab and adds the ragdoll and hitboxes; the model itself is not changed. It must be in the model's project.", SIZE_SMALL)
		} else {
			muted("A new s&box model of this file (mesh, materials, textures, clips) with the ragdoll and hitboxes in it, as retarget export makes one.", SIZE_SMALL)
		}
	}
}

// A horizontal slider from 0 to 1: drag or click on it, or the arrow keys
// while it has the focus. Reports a changed value.
ragdoll_slider :: proc(id: string, fraction: f32) -> (value: f32, changed: bool) {
	t := ui.theme
	eid := clay.ID(id)
	focused := focusable(eid)
	@(static) dragging: clay.ElementId
	if ui.pressed && hovered(eid) {
		dragging = eid
		focus_on(eid)
	}
	if !ui.down {
		dragging = {}
	}
	value = clamp(fraction, 0, 1)
	if dragging == eid {
		if data := clay.GetElementData(eid); data.found && data.boundingBox.width > 0 {
			value = clamp((ui.pointer.x - data.boundingBox.x) / data.boundingBox.width, 0, 1)
			changed = true
		}
	}
	if focused {
		if key_pressed(sdl.K_RIGHT) {
			value, changed = min(value + 0.05, 1), true
		}
		if key_pressed(sdl.K_LEFT) {
			value, changed = max(value - 0.05, 0), true
		}
	}
	if clay.UI(eid)({
		layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, childAlignment = {y = .Center}},
		border = focused ? {color = t.focus, width = clay.BorderOutside(pxu(FOCUS_RING))} : {},
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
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
