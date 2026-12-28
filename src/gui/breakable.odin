package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Breakable Props' window: a model cut into the pieces it breaks into, made
// by the use case as `toolgun breakable` makes them, spread apart or dropped
// in the preview, and written into the model or a new one. Reading, cutting
// and writing run on jobs; the pieces are cut again when a setting changes.

// What a breakable job takes and gives.
Breakable_Job :: struct {
	session:   usecases.Breakable_Session,
	settings:  usecases.Breakable_Settings,
	result:    usecases.Breakable_Result,
	// The preview's materials and images, the insides' after the model's.
	materials: []domain.Material,
	images:    []domain.Image,
	request:   usecases.Breakable_Request,
	written:   usecases.Breakable_Written,
}

Breakable_State :: struct {
	started:     bool,
	path:        string,
	opening:     ^Job,
	opened:      ^Job,
	open_error:  string,
	building:    ^Job,
	built:       ^Job,
	// A setting that changes the pieces did since they were cut.
	stale:       bool,
	settings:    usecases.Breakable_Settings,
	// What Defaults goes back to: the model's own health over the defaults.
	start:       usecases.Breakable_Settings,
	// The typed settings.
	inside:      Field,
	surface:     Field,
	sound:       Field,
	into_model:  bool,
	output:      Field,
	output_for:  string,
	// The output as Toolgun filled it in, and the last project taken in
	// (project_follow).
	filled:      string,
	seen:        int,
	engine_for:  string,
	writing:     ^Job,
	written:     ^Job,
	camera:      Camera,
	explode:     f32,
	show:        Breakable_Show,
	selected:    int,
	smashing:    bool,
	smashed_at:  u64,
	// A shot's fall stops here, seconds; 0 runs on.
	fall_to:     f32,
	closed:      struct {
		preset, cut, inside, open, physics, breaking, game, second, output, model, pieces: bool,
	},
}

breakable_open_window :: proc() {
	s := &app.breakable
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Breakable, "toolgun · Breakable Props", size, {720, 480}) {
		return
	}
	if windows[.Breakable].focus == 0 {
		windows[.Breakable].focus = clay.ID("breakable-open").id
	}
	if s.started {
		return
	}
	context.allocator = windows[.Breakable].ctx.allocator
	s.started = true
	s.selected = -1
	s.camera = lod_camera_default()
	s.start = usecases.breakable_defaults()
	breakable_use(s.start)
}

// Takes settings over, their fields with them.
@(private = "file")
breakable_use :: proc(settings: usecases.Breakable_Settings) {
	s := &app.breakable
	s.settings = settings
	s.settings.inside = strings.clone(settings.inside, ui.ctx.allocator)
	s.settings.surface = strings.clone(settings.surface, ui.ctx.allocator)
	s.settings.break_sound = strings.clone(settings.break_sound, ui.ctx.allocator)
	field_set(&s.inside, settings.inside == "auto" || settings.inside == "outside" ? "" : settings.inside)
	field_set(&s.surface, settings.surface)
	field_set(&s.sound, settings.break_sound == "auto" || settings.break_sound == "none" ? "" : settings.break_sound)
	s.stale = true
}

breakable_window_closed :: proc() {
	s := &app.breakable
	breakable_preview_free()
	job_drop(&s.opening)
	job_drop(&s.opened)
	job_drop(&s.building)
	job_drop(&s.built)
	job_drop(&s.writing)
	job_drop(&s.written)
	s^ = {}
}

breakable_busy :: proc() -> bool {
	s := &app.breakable
	return jobs_busy(s.opening, s.building, s.writing) || breakable_shot_pending()
}

breakable_session :: proc() -> ^usecases.Breakable_Session {
	s := &app.breakable
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.breakable.session
}

breakable_result :: proc() -> ^usecases.Breakable_Result {
	s := &app.breakable
	if s.built == nil || !job_done(s.built) || !s.built.ok {
		return nil
	}
	return &s.built.breakable.result
}

breakable_open_file :: proc(path: string) {
	s := &app.breakable
	lower := strings.to_lower(path, context.temp_allocator)
	known := false
	for e in LOD_READS {
		known ||= strings.has_suffix(lower, e)
	}
	if !known {
		s.open_error = fmt.aprintf("%s is not a model this tool reads: choose a .vmdl, .fbx, .glb, .gltf, .obj or .dmx.", filepath.base(path), allocator = ui.ctx.allocator)
		return
	}
	job_drop(&s.opening)
	s.path = strings.clone(path, ui.ctx.allocator)
	job := job_new(.Breakable_Open)
	job.path = job_text(job, path)
	job.engine = app.engine
	s.engine_for = breakable_engine_path()
	s.opening = job_go(job)
	s.open_error = ""
	windows[.Breakable].again = true
}

breakable_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.breakable
	#partial switch purpose {
	case .Breakable_Model:
		breakable_open_file(path)
	case .Breakable_Output:
		out := path
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			out = strings.concatenate({out, ".vmdl"}, context.temp_allocator)
		}
		field_set(&s.output, out)
		s.into_model = false
	}
	windows[.Breakable].again = true
}

breakable_job_run :: proc(job: ^Job, s: usecases.Services) {
	b := &job.breakable
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Breakable_Open:
		b.session, job.error = usecases.breakable_open(s, job.path, engine.path, images = true)
	case .Breakable_Build:
		b.result = usecases.breakable_build(job.reads[0].breakable.session, b.settings)
		job.error = b.result.error
		if job.error == "" {
			b.materials, b.images = usecases.breakable_inside_looks(s, job.reads[0].breakable.session, b.settings, b.result)
		}
	case .Breakable_Write:
		b.written, job.error = usecases.breakable_write(s, job.reads[0].breakable.session, b.settings, job.reads[1].breakable.result, b.request, engine.path)
	}
	job.ok = job.error == ""
}

@(private = "file")
breakable_engine_path :: proc() -> string {
	engine, ok := app.engine.?
	return ok ? strings.clone(engine.path, ui.ctx.allocator) : ""
}

@(private = "file")
breakable_poll :: proc() {
	s := &app.breakable
	// Read again once the install is found: its paths and surfaces come from it.
	if s.path != "" && s.opening == nil && s.writing == nil {
		if engine, ok := app.engine.?; ok && engine.path != s.engine_for {
			breakable_open_file(s.path)
		}
	}
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			job_drop(&s.building)
			job_drop(&s.built)
			job_drop(&s.opened)
			job_drop(&s.written)
			s.opened, s.opening = s.opening, nil
			session := breakable_session()
			s.selected, s.explode, s.smashing = -1, 0, false
			anew := s.output_for != s.path
			project_fill(&s.output, &s.filled, breakable_default_output(s.path, session.source.kind == .VMDL), anew)
			if anew {
				s.output_for = s.path
				s.start = usecases.breakable_defaults()
				if !session.saved {
					s.start = session.settings
				}
				breakable_use(session.settings)
				s.into_model = session.source.kind == .VMDL && !breakable_in_install(s.path)
			}
			project_model_opened(s.path, bones = len(session.source.skeleton.bones) > 0)
			s.stale = true
			breakable_preview_reset()
		} else {
			project_model_failed(s.path)
			s.open_error = strings.clone(s.opening.error, ui.ctx.allocator)
			if s.opened != nil {
				s.path = strings.clone(s.opened.path, ui.ctx.allocator)
			}
			job_drop(&s.opening)
		}
	}
	if s.building != nil && job_done(s.building) {
		job_drop(&s.built)
		s.built, s.building = s.building, nil
		s.smashing = false
		if result := breakable_result(); result != nil && s.selected >= len(result.bodies) {
			s.selected = -1
		}
		breakable_preview_reset()
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.written)
		s.written, s.writing = s.writing, nil
		if s.written.ok {
			project_model_wrote(s.written.breakable.written.model_file, bones = len(breakable_session().source.skeleton.bones) > 0)
		}
	}
	breakable_follow()
	// Once at the end of a drag, not once per mouse move.
	if s.stale && s.building == nil && breakable_session() != nil && (ui.scrubbing == 0 || !ui.down) && breakable_problem() == "" {
		s.stale = false
		job := job_new(.Breakable_Build)
		job.breakable.settings = breakable_job_settings(job)
		s.building = job_go_reading(job, s.opened)
		windows[.Breakable].again = true
	}
}

// The settings with their text in the job's own memory.
@(private = "file")
breakable_job_settings :: proc(job: ^Job) -> usecases.Breakable_Settings {
	settings := app.breakable.settings
	settings.inside = job_text(job, settings.inside)
	settings.surface = job_text(job, settings.surface)
	settings.break_sound = job_text(job, settings.break_sound)
	settings.cut.surfaces, settings.cut.name = nil, ""
	return settings
}

// Whether a model lies in the s&box install, which is never written into.
@(private = "file")
breakable_in_install :: proc(path: string) -> bool {
	engine, ok := app.engine.?
	return ok && domain.path_inside(path, engine.path)
}

// A new model's default path, named after the file. Made of the same file
// before, it is replaced.
@(private = "file")
breakable_default_output :: proc(path: string, vmdl_source: bool) -> string {
	stem := strings.to_lower(filepath.stem(path), context.temp_allocator)
	return project_output(path, vmdl_source ? fmt.tprintf("%s_breakable", stem) : stem, ".vmdl", own = usecases.breakable_own_output)
}

// Another project was opened in Toolgun.
@(private = "file")
breakable_follow :: proc() {
	s := &app.breakable
	if breakable_busy() || !project_model_ready() {
		return
	}
	if _, changed := project_follow(&s.seen); !changed {
		return
	}
	if session := breakable_session(); session != nil {
		project_fill(&s.output, &s.filled, breakable_default_output(s.path, session.source.kind == .VMDL))
	} else if model := project_model(LOD_READS[:], bones = false); model != "" {
		breakable_open_file(model)
	}
}

// What is wrong with a typed setting; "" when nothing is.
@(private = "file")
breakable_problem :: proc() -> string {
	s := &app.breakable
	session := breakable_session()
	if text := s.settings.surface; text != "" && session != nil && session.surfaces != nil && !slice.contains(session.surfaces, text) {
		return fmt.tprintf("This s&box has no surface %s: it has %s.", text, strings.join(session.surfaces, ", ", context.temp_allocator))
	}
	return ""
}

@(private = "file")
breakable_blocked :: proc() -> string {
	s := &app.breakable
	session := breakable_session()
	switch {
	case s.opening != nil:
		return "Reading the model…"
	case session == nil:
		return "Open a model first."
	}
	if problem := breakable_problem(); problem != "" {
		return problem
	}
	if s.building != nil || s.stale {
		return "Cutting the pieces…"
	}
	if breakable_result() == nil {
		return "The model could not be cut."
	}
	if !s.into_model || session.source.kind != .VMDL {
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

@(private = "file")
breakable_to :: proc() -> string {
	s := &app.breakable
	session := breakable_session()
	if s.into_model && (session == nil || session.source.kind == .VMDL) {
		return ""
	}
	return strings.trim_space(field_text(&s.output))
}

breakable_write_start :: proc() {
	s := &app.breakable
	if s.writing != nil || breakable_blocked() != "" {
		return
	}
	job := job_new(.Breakable_Write)
	job.engine = app.engine
	job.breakable.settings = breakable_job_settings(job)
	job.breakable.request.to = job_text(job, breakable_to())
	s.writing = job_go_reading(job, s.opened, s.built)
	windows[.Breakable].again = true
}

@(private = "file")
breakable_command :: proc() -> string {
	s := &app.breakable
	session := breakable_session()
	// With settings kept beside the model the command would start from those.
	kept := session != nil && session.saved
	return presenters.breakable_command(s.path, breakable_to(), s.settings, kept ? usecases.breakable_defaults() : s.start, kept)
}

// ---- the window -------------------------------------------------------------------------------

breakable_frame :: proc() {
	breakable_poll()
	breakable_shot_drive()
	s := &app.breakable
	if !ui.dragging && len(ui.drops) > 0 {
		breakable_open_file(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Breakable_Model)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(breakable_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		breakable_write_start()
	}
	t := ui.theme
	if clay.UI(clay.ID("breakable-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		breakable_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			docked := breakable_result() != nil && workspace_width() >= 944
			if row, shown := model_list_dock(.Breakable, s.path, s.opened == nil && s.opening == nil); shown {
				docked = false
				if row != nil {
					breakable_open_file(row.path)
				}
			}
			if docked {
				work_tree_toggle()
				if !ui.hide_tree {
					if clay.UI(clay.ID("breakable-tree"))(mesh_dock(true)) {
						section_label("Pieces")
						breakable_pieces()
					}
				}
			}
			breakable_main()
			breakable_side(docked)
		}
	}
	if s.smashing && breakable_moving() && s.fall_to == 0 {
		ui.again = true
	}
}

@(private = "file")
breakable_summary :: proc() -> string {
	result := breakable_result()
	if result == nil {
		return ""
	}
	return fmt.tprintf("%s · %s tris · %s", presenters.plural(len(result.bodies), "piece", "pieces"), presenters.lod_count_text(result.triangles), presenters.breakable_kilograms(result.mass))
}

@(private = "file")
breakable_header :: proc() {
	s := &app.breakable
	blocked := breakable_blocked()
	busy := s.writing != nil
	if workbar(s.path) {
		if button("breakable-open", "Open…") {
			dialog_open_file(.Breakable_Model)
		}
		model_list_button(.Breakable)
		if button("breakable-write", busy ? "Exporting…" : "Export", .Primary, enabled = blocked == "" && !busy) {
			breakable_write_start()
		}
		if hovered(clay.ID("breakable-write")) {
			tooltip(blocked != "" ? blocked : "Write the model and its pieces · Ctrl+Enter", .Regular)
		}
	}
	work_status(busy ? "Exporting…" : blocked, breakable_summary())
	work_command(breakable_command())
}

@(private = "file")
breakable_main :: proc() {
	s := &app.breakable
	t := ui.theme
	if clay.UI(clay.ID("breakable-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.viewport}) {
		breakable_banner()
		// Asked under the banner that has Next prop, unless the list asks.
		if !model_lists[.Breakable].open {
			if row := model_list_waiting(.Breakable, s.path); row != nil {
				breakable_open_file(row.path)
			}
		}
		if s.open_error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("breakable-open-error", s.open_error)
			}
		}
		if s.built != nil && job_done(s.built) && !s.built.ok {
			if banner(.Error) {
				glyph(.Error)
				banner_body("breakable-cut-error", s.built.error)
			}
		}
		if s.opened == nil && s.opening == nil {
			if row, shown := model_list_main(.Breakable, s.path, true); !shown {
				breakable_empty()
			} else if row != nil {
				breakable_open_file(row.path)
			}
			return
		}
		if row, shown := model_list_main(.Breakable, s.path, false); shown {
			if row != nil {
				breakable_open_file(row.path)
			}
			return
		}
		result := breakable_result()
		if clay.UI()(mesh_strip()) {
			angle := int(s.camera.angle)
			if segmented("breakable-angle", PREVIEW_ANGLES[:], &angle) {
				s.camera.angle = View_Angle(angle)
			}
			show := int(s.show)
			if segmented("breakable-show", BREAKABLE_SHOW_NAMES[:], &show, enabled = result != nil) {
				s.show = Breakable_Show(show)
				windows[.Breakable].again = true
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("breakable-reset-view", "Reset view", size = SIZE_SMALL) {
				s.camera = lod_camera_default()
			}
		}
		canvas := clay.ID("breakable-canvas")
		camera_input(&s.camera, hovered(canvas))
		if ui.released {
			if s.camera.dragging && !s.camera.moved && hovered(canvas) && !s.smashing {
				breakable_click()
			}
			s.camera.dragging, s.camera.moved = false, false
		}
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Breakable_Draw{}
		if clay.UI(clay.ID("breakable-viewport"))({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				breakable_overlay()
			}
		}
		if result == nil {
			return
		}
		if clay.UI()(mesh_strip(true)) {
			label("Explode", s.smashing ? t.disabled : t.text, SIZE_SMALL, wrap = .None)
			if v, changed := slider("breakable-explode", s.explode); changed {
				if s.smashing {
					breakable_unsmash()
				}
				s.explode = v
				windows[.Breakable].again = true
			}
			if button("breakable-smash", "Smash") {
				breakable_smash()
			}
			if button("breakable-unsmash", "Reset", enabled = s.smashing || s.explode > 0) {
				s.explode = 0
				breakable_unsmash()
			}
		}
	}
}

// A click on the model is where it is hit.
@(private = "file")
breakable_click :: proc() {
	s := &app.breakable
	_, point, found := breakable_pick(ui.pointer)
	if !found {
		return
	}
	round :: proc(v: f32) -> f32 {
		return math.round(v * 100) / 100
	}
	s.settings.cut.impact = [3]f32{round(point.x), round(point.y), round(point.z)}
	s.stale = true
	windows[.Breakable].again = true
}

@(private = "file")
breakable_overlay :: proc() {
	s := &app.breakable
	t := ui.theme
	session := breakable_session()
	result := breakable_result()
	text := ""
	switch {
	case s.opening != nil:
		text = fmt.tprintf("Reading %s…", filepath.base(s.path))
	case session == nil:
		text = "Open a model to break it."
	case result == nil && s.building != nil:
		text = "Cutting the pieces…"
	}
	if text != "" {
		if clay.UI()({layout = {sizing = {fit(), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
			muted(text)
		}
		return
	}
	if result == nil {
		return
	}
	line := fmt.tprintf("%s · %s triangles · %s", presenters.breakable_count_text(result^), presenters.lod_count_text(result.triangles), presenters.breakable_kilograms(result.mass))
	hint := s.smashing ? "" : "Click the model to set where it is hit"
	if s.selected >= 0 && s.selected < len(result.bodies) {
		b := result.bodies[s.selected]
		p := result.cut.pieces[s.selected]
		line = fmt.tprintf("Piece %d · %s · %s · %s", s.selected + 1, presenters.breakable_inches(domain.fracture_size(p)), presenters.breakable_kilograms(b.mass), b.surface)
	}
	room := max(element_width(clay.ID("breakable-canvas")) - px(88), px(120))
	if clay.UI(clay.ID("breakable-caption"))({
		layout = {sizing = {clay.SizingFit({max = room}), fit()}, padding = pad(SPACE_1, SPACE_1), layoutDirection = .TopToBottom},
		floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}, pointerCaptureMode = .Passthrough},
		backgroundColor = t.viewport,
	}) {
		label(line, t.text, SIZE_SMALL, .Mono)
		if hint != "" {
			muted(hint, SIZE_SMALL)
		}
	}
}

@(private = "file")
breakable_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("breakable-drop"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.viewport,
	}) {
		heading("Drop a model to cut it into pieces")
		muted("VMDL, FBX, glTF, GLB, OBJ or DMX", SIZE_SMALL)
		if button("breakable-drop-open", "Open model…") {
			dialog_open_file(.Breakable_Model)
		}
		muted("Ctrl+O", SIZE_SMALL)
	}
}

// What the last export did, or why it failed.
@(private = "file")
breakable_banner :: proc() {
	s := &app.breakable
	t := ui.theme
	job := s.written
	if job == nil {
		return
	}
	written := job.breakable.written
	if banner(job.ok ? .Success : .Error) {
		glyph(job.ok ? .Success : .Error)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			if job.ok {
				pieces := 0
				for f in written.files {
					pieces += f.kind == .Mesh && strings.contains(f.path, "/gibs/") ? 1 : 0
				}
				body(fmt.tprintf("Wrote %s and %s", filepath.base(written.model_file), presenters.plural(pieces, "piece", "pieces")))
				label(elide(written.model_file, .Mono, pxu(SIZE_SMALL), max(px(120), element_width(clay.ID("breakable-main")) - px(64)), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
				if written.prefab != "" {
					label(fmt.tprintf("Drag %s into a scene to try it.", filepath.base(written.prefab)), t.text_muted, SIZE_SMALL)
				}
				for n in written.notes {
					label(n, t.text_muted, SIZE_SMALL)
				}
			} else {
				body(job.error)
			}
			if row() {
				if job.ok {
					if button("breakable-result-show", show_in_file_manager_label()) {
						open_path(filepath.dir(written.model_file))
					}
					if button("breakable-result-path", "Copy path") {
						copy_text(written.model_file)
					}
				} else if button("breakable-result-copy", "Copy details") {
					copy_text(job.error)
				}
				if button("breakable-result-dismiss", "Dismiss") {
					job_drop(&s.written)
				} else if job.ok {
					breakable_next(written.model_file)
				}
			}
		}
	}
}

// After an export: the next prop that does not break yet.
@(private = "file")
breakable_next :: proc(written: string) {
	next := model_list_next(.Breakable, app.breakable.path, written)
	if next == nil {
		return
	}
	if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
	if link("breakable-next", fmt.tprintf("Next prop: %s", next.name)) {
		if row := model_list_pick(.Breakable, next); row != nil {
			breakable_open_file(row.path)
		}
	}
}

// What another model would lose, for the project's list: a click on the model
// and every setting that was not exported.
breakable_list_changes :: proc() -> string {
	s := &app.breakable
	return presenters.breakable_command("", "", s.settings, usecases.breakable_defaults(), false)
}

breakable_list_jobs :: proc() -> domain.Hand_Edits_At {
	return model_list_at(app.breakable.opened, app.breakable.writing, app.breakable.written)
}

// Only a Prop breaks: a model drawn by a ModelRenderer does not.
@(private = "file")
breakable_placed_note :: proc() {
	model := model_row_of(app.breakable.path)
	if model == nil || model.uses_without_prop == 0 {
		return
	}
	if banner(.Info) {
		glyph(.Info)
		times := model.uses_without_prop == 1 ? "once" : fmt.tprintf("%d times", model.uses_without_prop)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			body(fmt.tprintf("Placed %s without a Prop component. It only breaks where it has one.", times))
		}
	}
}

// ---- the settings -----------------------------------------------------------------------------

@(private = "file")
breakable_side :: proc(docked: bool) {
	s := &app.breakable
	if clay.UI(clay.ID("breakable-side"))(mesh_dock()) {
		if row() {
			section_label("Settings")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("breakable-defaults", "Defaults", size = SIZE_SMALL) {
				breakable_use(s.start)
			}
		}
		breakable_placed_note()
		if disclosure("breakable-preset-section", "Presets", &s.closed.preset) {
			breakable_presets_panel()
		}
		if disclosure("breakable-cut-section", "Cutting", &s.closed.cut) {
			breakable_cut_panel()
		}
		if problem := breakable_problem(); problem != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("breakable-problem", problem)
			}
		}
		if disclosure("breakable-inside-section", "Inside faces", &s.closed.inside) {
			breakable_inside_panel()
		}
		if disclosure("breakable-open-section", "Open and hollow parts", &s.closed.open) {
			breakable_hollow_panel()
		}
		if disclosure("breakable-physics-section", "Piece physics", &s.closed.physics) {
			breakable_physics_panel()
		}
		if disclosure("breakable-breaking-section", "What breaks it", &s.closed.breaking) {
			breakable_breaking_panel()
		}
		if disclosure("breakable-game-section", "Pieces in the game", &s.closed.game) {
			breakable_game_panel()
		}
		if disclosure("breakable-output-section", "Output", &s.closed.output) {
			breakable_output_panel()
		}
		if s.path != "" && disclosure("breakable-model-section", "Model", &s.closed.model) {
			breakable_model_panel()
		}
		if !docked && breakable_result() != nil && disclosure("breakable-pieces-section", "Pieces", &s.closed.pieces) {
			breakable_pieces()
		}
	}
}

// A section's way back: shown when one of its settings was changed.
@(private = "file")
section_reset :: proc(id: string, keys: []string) {
	s := &app.breakable
	changed := false
	for key in keys {
		changed ||= usecases.breakable_get(s.settings, key) != usecases.breakable_get(s.start, key)
	}
	if !changed {
		return
	}
	if row() {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link(id, "Reset this section", size = SIZE_SMALL) {
			back := s.settings
			for key in keys {
				_ = usecases.breakable_set(&back, key, usecases.breakable_get(s.start, key), ui.ctx.allocator)
			}
			breakable_use(back)
		}
	}
}

@(private = "file")
int_scrub :: proc(id, caption: string, value: ^int, lo, hi: int) -> bool {
	v := f32(value^)
	if scrub(id, caption, &v, 1, f32(lo), f32(hi)) {
		value^ = clamp(int(math.round(v)), lo, hi)
		return true
	}
	return false
}

@(private = "file")
switch_row :: proc(id, caption: string, value: ^bool) -> bool {
	if row() {
		label(caption, ui.theme.text, SIZE_SMALL)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		return toggle(id, value)
	}
	return false
}

@(private = "file")
breakable_presets_panel :: proc() {
	s := &app.breakable
	names := [usecases.Breakable_Preset]string {
		.Window           = "Window",
		.Crate            = "Crate",
		.Vase             = "Vase",
		.Brick_Wall       = "Brick wall",
		.Metal_Barrel     = "Metal barrel",
		.Explosive_Barrel = "Explosive barrel",
	}
	for first := 0; first < len(usecases.Breakable_Preset); first += 3 {
		if row(SPACE_1) {
			for k in first ..< min(first + 3, len(usecases.Breakable_Preset)) {
				p := usecases.Breakable_Preset(k)
				if button("breakable-preset", names[p], index = u32(k)) {
					breakable_use(usecases.breakable_preset(p, s.settings))
				}
			}
		}
	}
	muted("A preset fills in the settings below. Change any of them after.", SIZE_SMALL)
}

@(private = "file")
breakable_cut_panel :: proc() {
	s := &app.breakable
	o := &s.settings.cut
	result := breakable_result()
	if column(SPACE_1) {
		// Two rows share one choice.
		names := [2][3]string{{"Auto", "Glass", "Wood"}, {"Stone", "Metal", "Parts"}}
		for &group, i in names {
			style := int(o.style) - i * 3
			if segmented(i == 0 ? "breakable-style" : "breakable-style-more", group[:], &style) {
				o.style = domain.Fracture_Style(style + i * 3)
				s.stale = true
			}
		}
	}
	if result != nil && o.style == .Auto {
		muted(fmt.tprintf("%s.", result.cut.reason), SIZE_SMALL)
	}
	if o.style != .Parts {
		if row() {
			label("Separate parts", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
			parts := int(o.parts)
			if segmented("breakable-parts", {"Auto", "On", "Off"}, &parts) {
				o.parts = domain.Fracture_Parts(parts)
				s.stale = true
			}
		}
		muted("On breaks each loose part, such as a plank, by itself.", SIZE_SMALL)
	} else {
		muted("The model comes apart into its own separate parts.", SIZE_SMALL)
	}
	count := o.count
	if count == 0 {
		count = result != nil && !s.stale ? len(result.bodies) : domain.FRACTURE_STYLE_COUNT[o.style]
	}
	if int_scrub("breakable-count", o.count == 0 ? "Pieces (auto)" : "Pieces", &count, 1, domain.FRACTURE_MOST_PIECES) {
		o.count = count
		s.stale = true
	}
	if o.style != .Parts {
		s.stale |= scrub("breakable-variation", "Size variation", &o.variation, 0.05, 0, 1)
	}
	smallest := o.smallest
	if smallest <= 0 && result != nil {
		smallest = result.cut.smallest
	}
	if scrub("breakable-smallest", o.smallest <= 0 ? "Smallest, in (auto)" : "Smallest (in)", &smallest, 0.1, 0, 1000) {
		o.smallest = smallest
		s.stale = true
	}
	if o.style != .Parts {
		if row() {
			s.stale |= int_scrub("breakable-seed", "Seed", &o.seed, 0, 1_000_000_000)
			if button("breakable-shuffle", "Shuffle") {
				o.seed = int(sdl.rand(999_999)) + 1
				s.stale = true
			}
		}
		p, set := o.impact.?
		if row() {
			label(set ? fmt.tprintf("Hit at %.1f, %.1f, %.1f", p.x, p.y, p.z) : "Hit at its middle", ui.theme.text, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if set && link("breakable-impact-reset", "Middle", size = SIZE_SMALL) {
				o.impact = nil
				s.stale = true
			}
		}
		wood := o.style == .Wood
		if result != nil {
			for piece in result.cut.pieces {
				wood ||= piece.style == .Wood
			}
		}
		if wood {
			if row() {
				label("Grain", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
				g, given := o.grain.?
				at := !given ? 0 : g == {1, 0, 0} ? 1 : g == {0, 1, 0} ? 2 : g == {0, 0, 1} ? 3 : -1
				if segmented("breakable-grain", {"Auto", "X", "Y", "Z"}, &at) {
					axes := [4]Maybe([3]f32){nil, [3]f32{1, 0, 0}, [3]f32{0, 1, 0}, [3]f32{0, 0, 1}}
					o.grain = axes[at]
					s.stale = true
				}
			}
			muted("Auto runs it along each part's longest side.", SIZE_SMALL)
		}
	}
	section_reset("breakable-cut-reset", {"style", "parts", "pieces", "variation", "smallest", "seed", "impact", "grain"})
}

@(private = "file")
breakable_inside_panel :: proc() {
	s := &app.breakable
	o := &s.settings.cut
	at := s.settings.inside == "auto" ? 0 : s.settings.inside == "outside" ? 1 : 2
	if segmented("breakable-inside", {"Auto", "Outside", "Chosen"}, &at) {
		switch at {
		case 0:
			s.settings.inside = "auto"
		case 1:
			s.settings.inside = "outside"
		case 2:
			text := strings.trim_space(field_text(&s.inside))
			s.settings.inside = strings.clone(text != "" ? text : "materials/default.vmat", ui.ctx.allocator)
			field_set(&s.inside, s.settings.inside)
		}
		s.stale = true
	}
	switch at {
	case 0:
		if result := breakable_result(); result != nil {
			kind := result.insides[result.cut.style == .Parts ? .Parts : result.cut.style]
			muted(fmt.tprintf("A %s material is made and written beside the pieces.", domain.FRACTURE_INSIDE_NAMES[kind]), SIZE_SMALL)
		} else {
			muted("A material for the style is made and written beside the pieces.", SIZE_SMALL)
		}
	case 1:
		muted("The material around the cut goes on inside it.", SIZE_SMALL)
	case 2:
		if field("breakable-inside-path", &s.inside, "materials/stone.vmat", path = true) {
			if text := strings.trim_space(field_text(&s.inside)); strings.has_suffix(text, ".vmat") {
				s.settings.inside = strings.clone(text, ui.ctx.allocator)
				s.stale = true
			}
		}
		muted("A .vmat by its s&box path.", SIZE_SMALL)
	}
	s.stale |= scrub("breakable-inside-size", "Texture repeat (in)", &o.inside_size, 1, 1, 1000)
	s.stale |= scrub("breakable-rough", "Roughness", &o.rough, 0.05, 0, 1)
	s.stale |= int_scrub("breakable-detail", "Detail", &o.detail, 0, 4)
	section_reset("breakable-inside-reset", {"inside", "inside-size", "rough", "detail"})
}

@(private = "file")
breakable_hollow_panel :: proc() {
	s := &app.breakable
	o := &s.settings.cut
	if row() {
		label("Openings", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		at := int(o.openings)
		if segmented("breakable-openings", {"Auto", "Close", "Sheet"}, &at) {
			o.openings = domain.Fracture_Openings(at)
			s.stale = true
		}
	}
	muted("Close fills a hole in the mesh. Sheet gives an open surface a thickness.", SIZE_SMALL)
	thickness := o.thickness
	if result := breakable_result(); thickness <= 0 && result != nil {
		thickness = domain.fracture_thickness(result.cut.diagonal)
	}
	if scrub("breakable-thickness", o.thickness <= 0 ? "Sheet, in (auto)" : "Sheet (in)", &thickness, 0.05, 0.01, 1000) {
		o.thickness = thickness
		s.stale = true
	}
	if row() {
		label("Inside", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		at := o.wall < 0 ? 0 : o.wall == 0 ? 1 : 2
		if segmented("breakable-wall", {"Auto", "Solid", "Hollow"}, &at) {
			o.wall = at == 0 ? -1 : at == 1 ? 0 : 0.5
			s.stale = true
		}
	}
	if o.wall > 0 {
		s.stale |= scrub("breakable-wall-size", "Walls (in)", &o.wall, 0.05, 0.01, 100)
	}
	muted("Hollow cuts a solid part as a shell. Auto does so for metal, glass that is not a pane and thick wood.", SIZE_SMALL)
	section_reset("breakable-open-reset", {"openings", "thickness", "wall"})
}

@(private = "file")
breakable_physics_panel :: proc() {
	s := &app.breakable
	t := ui.theme
	result := breakable_result()
	if row() {
		label("Surface", t.text_muted, SIZE_SMALL)
		if field("breakable-surface", &s.surface, "From the material", path = true) {
			s.settings.surface = strings.clone(strings.trim_space(field_text(&s.surface)), ui.ctx.allocator)
			s.stale = true
		}
	}
	mass := s.settings.mass
	if mass <= 0 && result != nil {
		mass = result.mass
	}
	if scrub("breakable-mass", s.settings.mass <= 0 ? "Total, kg (auto)" : "Total mass (kg)", &mass, 0.1, 0.01, 100_000) {
		s.settings.mass = mass
		s.stale = true
	}
	s.stale |= int_scrub("breakable-hulls", "Max. hulls per piece", &s.settings.hulls, 1, 16)
	if row() {
		label("Whole model", t.text_muted, SIZE_SMALL, wrap = .None)
		at := int(s.settings.collision)
		if segmented("breakable-collision", {"Auto", "Keep", "Make"}, &at) {
			s.settings.collision = usecases.Breakable_Collision(at)
		}
	}
	muted("Auto keeps the model's own collision and makes one when it has none. A model without collision cannot be hit.", SIZE_SMALL)
	section_reset("breakable-physics-reset", {"surface", "mass", "hulls", "collision"})
}

@(private = "file")
breakable_breaking_panel :: proc() {
	s := &app.breakable
	o := &s.settings
	scrub("breakable-health", "Health", &o.health, 1, 1, 100_000)
	scrub("breakable-speed", "Impact speed (in/s)", &o.impact_speed, 10, 1, 100_000)
	scrub("breakable-damage", o.impact_damage <= 0 ? "Impact damage (by mass)" : "Impact damage", &o.impact_damage, 1, 0, 100_000)
	muted("A hit faster than this speed costs the damage, more the faster it is. At 0 damage it is a tenth of the mass.", SIZE_SMALL)
	switch_row("breakable-flammable", "Can catch fire", &o.flammable)
	switch_row("breakable-explosive", "Explodes", &o.explosive)
	if o.explosive {
		scrub("breakable-blast-damage", "Blast damage", &o.explosive_damage, 5, 1, 100_000)
		scrub("breakable-blast-radius", "Blast radius (in)", &o.explosive_radius, 10, 1, 100_000)
		scrub("breakable-blast-force", "Blast force", &o.explosive_force, 0.1, 0.1, 1000)
		muted("s&box sets it off at once on any hard impact, whatever its health.", SIZE_SMALL)
	}
	if row() {
		label("Break sound", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		at := o.break_sound == "auto" ? 0 : o.break_sound == "none" ? 1 : 2
		if segmented("breakable-sound", {"Auto", "None", "Chosen"}, &at) {
			switch at {
			case 0:
				o.break_sound = "auto"
			case 1:
				o.break_sound = "none"
			case 2:
				o.break_sound = "sounds/impacts/melee/impact-melee-glass.sound"
				field_set(&s.sound, o.break_sound)
			}
		}
	}
	if o.break_sound != "auto" && o.break_sound != "none" {
		if field("breakable-sound-path", &s.sound, "sounds/crash.sound", path = true) {
			if text := strings.trim_space(field_text(&s.sound)); strings.has_suffix(text, ".sound") {
				o.break_sound = strings.clone(text, ui.ctx.allocator)
			}
		}
	}
	muted("The sound comes from the collision's surface, so it needs collision made here.", SIZE_SMALL)
	section_reset("breakable-breaking-reset", {"health", "impact-speed", "impact-damage", "flammable", "explosive", "blast-damage", "blast-radius", "blast-force", "break-sound"})
}

@(private = "file")
breakable_game_panel :: proc() {
	s := &app.breakable
	o := &s.settings
	scrub("breakable-fade", o.fade <= 0 ? "Fade (never)" : "Fade after (s)", &o.fade, 1, 0, 100_000)
	s.stale |= scrub("breakable-local", "Local below (in)", &o.local_below, 1, 0, 10_000)
	if result := breakable_result(); result != nil {
		muted(fmt.tprintf("%d of %d pieces are made on each player's own machine and cost no network.", result.local, len(result.bodies)), SIZE_SMALL)
	}
	again := o.cut.second_count > 1
	if switch_row("breakable-second", "Large pieces break again", &again) {
		o.cut.second_count = again ? 4 : 0
		s.stale = true
	}
	if again {
		s.stale |= int_scrub("breakable-second-count", "Into", &o.cut.second_count, 2, 50)
		share := o.cut.second_share * 100
		if scrub("breakable-second-share", "Over % of the model", &share, 0.5, 0, 100) {
			o.cut.second_share = share / 100
			s.stale = true
		}
		scrub("breakable-second-health", "Their health", &o.second_health, 1, 1, 100_000)
		if result := breakable_result(); result != nil {
			muted(fmt.tprintf("%s break again, into %d.", presenters.plural(result.breaking, "piece", "pieces"), result.second), SIZE_SMALL)
		}
	}
	section_reset("breakable-game-reset", {"fade", "local-below", "second", "second-share", "second-health"})
}

@(private = "file")
breakable_output_panel :: proc() {
	s := &app.breakable
	t := ui.theme
	session := breakable_session()
	vmdl_source := session != nil && session.source.kind == .VMDL
	if vmdl_source {
		mode := s.into_model ? 0 : 1
		if segmented("breakable-output-mode", {"Into the model", "New model"}, &mode) {
			s.into_model = mode == 0
		}
	}
	if vmdl_source && s.into_model {
		muted("Backs the model up, then changes only its health and its break pieces. The pieces go into a gibs folder beside it. Exporting again replaces them.", SIZE_SMALL)
	} else {
		label("New model", t.text_muted, SIZE_SMALL, wrap = .None)
		if row() {
			_ = field("breakable-output", &s.output, "Assets/models/crate.vmdl", path = true)
			if button("breakable-output-choose", "Choose…") {
				dialog_save_file(.Breakable_Output)
			}
		}
		muted("Choose a place in your project's Assets folder.", SIZE_SMALL)
	}
	switch_row("breakable-prefab", "Write a prefab", &s.settings.prefab)
	if s.settings.prefab {
		switch_row("breakable-static", "It stays put until it breaks", &s.settings.fixed)
	}
	section_reset("breakable-output-reset", {"prefab", "static"})
}

@(private = "file")
breakable_model_panel :: proc() {
	s := &app.breakable
	t := ui.theme
	if column(SPACE_2) {
		path_line("breakable-path", s.path, t.text)
		if s.opening != nil {
			progress_bar(-1)
			return
		}
		session := breakable_session()
		if session == nil {
			return
		}
		result := breakable_result()
		key_values({
			{"Triangles", fmt.tprintf("%d", session.triangles)},
			{"Settings", session.saved ? "kept beside the model" : "new"},
		}, mono_values = false, label_width = 76)
		if result != nil {
			key_values({
				{"Parts", fmt.tprintf("%d", result.cut.parts)},
				{"Volume", fmt.tprintf("%.2f%% kept", 100 * (1 - result.volume_error))},
				{"Hulls", fmt.tprintf("%d", result.hulls)},
				{"Cut in", fmt.tprintf("%.2f s", result.seconds)},
			}, mono_values = false, label_width = 76)
			for n in result.notes {
				label(n, t.text_muted, SIZE_SMALL)
			}
		}
		for n in session.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
	}
}

@(private = "file")
breakable_pieces :: proc() {
	s := &app.breakable
	t := ui.theme
	result := breakable_result()
	list := clay.ID("breakable-list")
	if _, changed := list_keys(list, &s.selected, len(result.bodies)); changed {
		windows[.Breakable].again = true
	}
	if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_1, SPACE_1), childGap = pxu(SPACE_1)}}) {
			column_head("Piece", 52)
			column_head("Size", 60)
			column_head("Mass", 0)
		}
		for b, i in result.bodies {
			id := clay.ID("breakable-row", u32(i))
			if clicked(id) {
				focus_on(list)
				s.selected = s.selected == i ? -1 : i
			}
			p := result.cut.pieces[i]
			if clay.UI(id)(mesh_row(id, s.selected == i)) {
				c := breakable_color(i)
				if clay.UI()({layout = {sizing = {fixed(8), fixed(8)}}, backgroundColor = {c.r * 255, c.g * 255, c.b * 255, 255}, cornerRadius = clay.CornerRadiusAll(px(2))}) {}
				if clay.UI()({layout = {sizing = {fixed(40), fit()}}}) {
					label(fmt.tprintf("%d%s", i + 1, len(b.pieces) > 0 ? " +" : ""), t.text, SIZE_SMALL, .Mono, .None)
				}
				if clay.UI()({layout = {sizing = {fixed(60), fit()}}}) {
					label(presenters.breakable_inches(domain.fracture_size(p)), t.text, SIZE_SMALL, .Mono, .None)
				}
				label(presenters.breakable_kilograms(b.mass), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			if hovered(id) {
				again := len(b.pieces) > 0 ? fmt.tprintf(" · breaks into %d", len(b.pieces)) : ""
				tooltip(fmt.tprintf("%s · %s · %s · %s%s", b.surface, presenters.lod_shapes_text(b.shapes), presenters.plural(len(p.mesh.indices) / 3, "triangle", "triangles"), b.local ? "each player's own" : "shared over the network", again), .Regular)
			}
		}
	}
}
