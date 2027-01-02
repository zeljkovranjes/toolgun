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

// Gibs' window: a model cut into the pieces it breaks into, made
// by the use case as `toolgun gibs` makes them, spread apart or dropped
// in the preview, and written into the model or a new one. Reading, cutting
// and writing run on jobs; the pieces are cut again when a setting changes.

// What a Gibs job takes and gives.
Gibs_Job :: struct {
	session:   usecases.Gibs_Session,
	settings:  usecases.Gibs_Settings,
	result:    usecases.Gibs_Result,
	// The preview's materials and images, the insides' after the model's.
	materials: []domain.Material,
	images:    []domain.Image,
	request:   usecases.Gibs_Request,
	written:   usecases.Gibs_Written,
}

Gibs_State :: struct {
	pieces, cuts_list, parts_list: List,
	started:     bool,
	path:        string,
	opening:     ^Job,
	opened:      ^Job,
	open_error:  string,
	building:    ^Job,
	built:       ^Job,
	// A setting that changes the pieces did since they were cut.
	stale:       bool,
	settings:    usecases.Gibs_Settings,
	// What Defaults goes back to: the model's own health over the defaults.
	start:       usecases.Gibs_Settings,
	// The typed settings.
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
	show:        Gibs_Show,
	selected:    int,
	using edit:  Gibs_Edit,
	smashing:    bool,
	smashed_at:  u64,
	// A shot's fall stops here, seconds; 0 runs on.
	fall_to:     f32,
	closed:      struct {
		cuts, parts, part, cut, inside, fine, open, physics, breaking, game, model, pieces: bool,
	},
}

gibs_open_window :: proc() {
	s := &app.gibs
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Gibs, "toolgun · Gibs", size, {860, 560}) {
		return
	}
	if windows[.Gibs].focus == 0 {
		windows[.Gibs].focus = clay.ID("gibs-open").id
	}
	if s.started {
		return
	}
	context.allocator = windows[.Gibs].ctx.allocator
	s.started = true
	s.selected, s.part, s.cut, s.split = -1, -1, -1, -1
	s.closed = {inside = true, fine = true, open = true, physics = true, breaking = true, game = true, model = true}
	s.camera = lod_camera_default()
	s.start = usecases.gibs_defaults()
	gibs_use(s.start)
}

// Takes settings over, their fields with them.
gibs_use :: proc(settings: usecases.Gibs_Settings) {
	s := &app.gibs
	s.settings = gibs_settings_clone(settings, ui.ctx.allocator)
	if s.cut >= len(s.settings.cut.slices) {
		s.cut = -1
	}
	field_set(&s.surface, settings.surface)
	field_set(&s.sound, settings.break_sound == "auto" || settings.break_sound == "none" ? "" : settings.break_sound)
	s.stale = true
}

gibs_window_closed :: proc() {
	s := &app.gibs
	gibs_preview_free()
	job_drop(&s.opening)
	job_drop(&s.opened)
	job_drop(&s.building)
	job_drop(&s.built)
	job_drop(&s.writing)
	job_drop(&s.written)
	s^ = {}
}

gibs_busy :: proc() -> bool {
	s := &app.gibs
	return jobs_busy(s.opening, s.building, s.writing) || gibs_shot_pending()
}

gibs_session :: proc() -> ^usecases.Gibs_Session {
	s := &app.gibs
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.gibs.session
}

gibs_result :: proc() -> ^usecases.Gibs_Result {
	s := &app.gibs
	if s.built == nil || !job_done(s.built) || !s.built.ok {
		return nil
	}
	return &s.built.gibs.result
}

gibs_open_file :: proc(path: string) {
	s := &app.gibs
	lower := strings.to_lower(path, context.temp_allocator)
	known := false
	for e in LOD_READS {
		known ||= strings.has_suffix(lower, e)
	}
	if !known {
		s.open_error = fmt.aprintf("%s is not a model this tool reads: choose a .vmdl, .fbx, .glb, .gltf, .obj or .dmx.", filepath.base(path), allocator = ui.ctx.allocator)
		return
	}
	// The same model keeps its settings.
	again := s.output_for == path
	if !again && model_open_waits(.Gibs, path, s.output_for, gibs_open_file) {
		return
	}
	job_drop(&s.opening)
	s.path = strings.clone(path, ui.ctx.allocator)
	job := job_new(.Gibs_Open)
	job.path = job_text(job, path)
	job.again = again
	job.engine = app.engine
	s.engine_for = gibs_engine_path()
	s.opening = job_go(job)
	s.open_error = ""
	windows[.Gibs].again = true
}

gibs_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.gibs
	#partial switch purpose {
	case .Gibs_Model:
		gibs_open_file(path)
	case .Gibs_Output:
		out := path
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			out = strings.concatenate({out, ".vmdl"}, context.temp_allocator)
		}
		field_set(&s.output, out)
		s.into_model = false
	case .Gibs_Inside:
		gibs_inside_chosen(path)
	case .Gibs_Texture:
		gibs_texture_save(path)
	}
	windows[.Gibs].again = true
}

gibs_job_run :: proc(job: ^Job, s: usecases.Services) {
	b := &job.gibs
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Gibs_Open:
		b.session, job.error = usecases.gibs_open(s, job.path, engine.path, images = true)
	case .Gibs_Build:
		b.result = usecases.gibs_build(job.reads[0].gibs.session, b.settings)
		job.error = b.result.error
		if job.error == "" {
			b.materials, b.images = usecases.gibs_inside_looks(s, job.reads[0].gibs.session, b.settings, b.result)
		}
	case .Gibs_Write:
		b.written, job.error = usecases.gibs_write(s, job.reads[0].gibs.session, b.settings, job.reads[1].gibs.result, b.request, engine.path)
	}
	job.ok = job.error == ""
}

@(private = "file")
gibs_engine_path :: proc() -> string {
	engine, ok := app.engine.?
	return ok ? strings.clone(engine.path, ui.ctx.allocator) : ""
}

@(private = "file")
gibs_poll :: proc() {
	s := &app.gibs
	// Read again once the install is found: its paths and surfaces come from it.
	if s.path != "" && s.opening == nil && s.writing == nil {
		if engine, ok := app.engine.?; ok && engine.path != s.engine_for {
			gibs_open_file(s.path)
		}
	}
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			job_drop(&s.building)
			job_drop(&s.built)
			job_drop(&s.opened)
			job_drop(&s.written)
			s.opened, s.opening = s.opening, nil
			session := gibs_session()
			s.selected, s.explode, s.smashing = -1, 0, false
			s.part, s.cut, s.split, s.drag = -1, -1, -1, .None
			anew := s.output_for != s.path
			project_fill(&s.output, &s.filled, gibs_default_output(s.path, session.source.kind == .VMDL), anew)
			if anew {
				s.output_for = s.path
				// Its text is the job's own, which goes with the job.
				s.start = gibs_settings_clone(session.fresh, ui.ctx.allocator)
				gibs_use(session.settings)
				gibs_history_start()
				// A body's few settings first.
				s.closed.open = usecases.gibs_has_limbs(session^)
				s.into_model = session.source.kind == .VMDL && !gibs_in_install(s.path)
			}
			project_model_opened(s.path, bones = len(session.source.skeleton.bones) > 0)
			s.stale = true
			gibs_preview_reset()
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
		if result := gibs_result(); result != nil && s.selected >= len(result.bodies) {
			s.selected = -1
		}
		gibs_edit_built()
		gibs_preview_reset()
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.written)
		s.written, s.writing = s.writing, nil
		if s.written.ok {
			project_model_wrote(s.written.gibs.written.model_file, bones = len(gibs_session().source.skeleton.bones) > 0)
		}
	}
	gibs_follow()
	// Once at the end of a drag, not once per mouse move.
	if s.stale && s.building == nil && gibs_session() != nil && (ui.scrubbing == 0 || !ui.down) && gibs_problem() == "" {
		s.stale = false
		job := job_new(.Gibs_Build)
		job.gibs.settings = gibs_job_settings(job)
		s.building = job_go_reading(job, s.opened)
		windows[.Gibs].again = true
	}
}

// The settings with their text in the job's own memory.
@(private = "file")
gibs_job_settings :: proc(job: ^Job) -> usecases.Gibs_Settings {
	settings := gibs_settings_clone(app.gibs.settings, job_allocator(job))
	settings.cut.surfaces, settings.cut.name = nil, ""
	return settings
}

// Whether a model lies in the s&box install, which is never written into.
@(private = "file")
gibs_in_install :: proc(path: string) -> bool {
	engine, ok := app.engine.?
	return ok && domain.path_inside(path, engine.path)
}

// A new model's default path, named after the file. Made of the same file
// before, it is replaced.
@(private = "file")
gibs_default_output :: proc(path: string, vmdl_source: bool) -> string {
	stem := strings.to_lower(filepath.stem(path), context.temp_allocator)
	return project_output(path, vmdl_source ? fmt.tprintf("%s_gibs", stem) : stem, ".vmdl", own = usecases.gibs_own_output)
}

// Another project was opened in Toolgun.
@(private = "file")
gibs_follow :: proc() {
	s := &app.gibs
	if gibs_busy() || !project_model_ready() {
		return
	}
	if _, changed := project_follow(&s.seen); !changed {
		return
	}
	if session := gibs_session(); session != nil {
		project_fill(&s.output, &s.filled, gibs_default_output(s.path, session.source.kind == .VMDL))
	} else if model := project_model(LOD_READS[:], bones = false); model != "" {
		gibs_open_file(model)
	}
}

// What is wrong with a typed setting; "" when nothing is.
@(private = "file")
gibs_problem :: proc() -> string {
	s := &app.gibs
	session := gibs_session()
	if text := s.settings.surface; text != "" && session != nil && session.surfaces != nil && !slice.contains(session.surfaces, text) {
		return fmt.tprintf("This s&box has no surface %s: it has %s.", text, strings.join(session.surfaces, ", ", context.temp_allocator))
	}
	return ""
}

@(private = "file")
gibs_blocked :: proc() -> string {
	s := &app.gibs
	session := gibs_session()
	switch {
	case s.opening != nil:
		return "Reading the model…"
	case session == nil:
		return "Open a model first."
	}
	if problem := gibs_problem(); problem != "" {
		return problem
	}
	if s.building != nil || s.stale {
		return "Cutting the pieces…"
	}
	if gibs_result() == nil {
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
gibs_to :: proc() -> string {
	s := &app.gibs
	session := gibs_session()
	if s.into_model && (session == nil || session.source.kind == .VMDL) {
		return ""
	}
	return strings.trim_space(field_text(&s.output))
}

gibs_write_start :: proc() {
	s := &app.gibs
	if s.writing != nil || gibs_blocked() != "" {
		return
	}
	job := job_new(.Gibs_Write)
	job.engine = app.engine
	job.gibs.settings = gibs_job_settings(job)
	job.gibs.request.to = job_text(job, gibs_to())
	s.writing = job_go_reading(job, s.opened, s.built)
	windows[.Gibs].again = true
}

@(private = "file")
gibs_command :: proc() -> string {
	s := &app.gibs
	session := gibs_session()
	// With settings kept beside the model the command would start from those.
	kept := session != nil && session.saved
	return presenters.gibs_command(s.path, gibs_to(), s.settings, s.start, kept)
}

// ---- the window -------------------------------------------------------------------------------

gibs_frame :: proc() {
	gibs_poll()
	gibs_shot_drive()
	s := &app.gibs
	if !ui.dragging && len(ui.drops) > 0 {
		// A picture or material dropped is what the cuts look like.
		if drop := ui.drops[0]; gibs_session() != nil && (usecases.gibs_is_picture(drop) || strings.has_suffix(strings.to_lower(drop, context.temp_allocator), ".vmat")) {
			s.inside_part = s.part >= 0
			gibs_inside_chosen(drop)
		} else {
			gibs_open_file(drop)
		}
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case act(.Open):
		dialog_open_file(.Gibs_Model)
	case act(.Copy_Command):
		copy_text(gibs_command())
	case act(.Main):
		gibs_write_start()
	}
	gibs_edit_keys()
	t := ui.theme
	if clay.UI(clay.ID("gibs-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		gibs_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			docked := gibs_result() != nil && work_docks()
			if row, shown := model_list_dock(.Gibs, s.path, s.opened == nil && s.opening == nil); shown {
				docked = false
				if row != nil {
					gibs_open_file(row.path)
				}
			}
			if docked {
				work_tree_toggle()
				if !ui.hide_tree {
					if clay.UI(clay.ID("gibs-tree"))(list_panel(false)) {
						gibs_tree()
					}
				}
			}
			gibs_main()
			gibs_side(docked)
		}
	}
	gibs_history()
	if s.smashing && gibs_moving() && s.fall_to == 0 {
		ui.again = true
	}
}

@(private = "file")
gibs_header :: proc() {
	s := &app.gibs
	if workbar() {
		open_button("gibs-open", .Gibs_Model, .Gibs)
		work_file(s.path)
		if gibs_result() != nil {
			undo, redo := undo_buttons(len(s.undo) > 0, len(s.redo) > 0)
			if undo || redo {
				history_go(undo)
			}
		}
	}
	switch {
	case gibs_problem() != "":
		work_status(gibs_problem(), .Error)
	case s.built != nil && job_done(s.built) && !s.built.ok:
		work_status(s.built.error, .Error)
	case s.writing != nil:
		work_status("Saving…")
	case s.building != nil:
		work_status("Cutting the pieces…")
	case:
		work_status(gibs_blocked())
	}
	work_command(gibs_command())
}

@(private = "file")
gibs_main :: proc() {
	s := &app.gibs
	t := ui.theme
	if clay.UI(clay.ID("gibs-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.viewport}) {
		if s.open_error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("gibs-open-error", s.open_error)
			}
			if s.opened != nil {
				line_passes(&s.open_error)
			}
		}
		if s.opened == nil && s.opening == nil {
			if row, shown := model_list_main(.Gibs, s.path, true); !shown {
				empty_view("gibs-drop", "Drop a model", "VMDL, FBX, glTF, GLB, OBJ or DMX", .Gibs_Model)
			} else if row != nil {
				gibs_open_file(row.path)
			}
			return
		}
		if row, shown := model_list_main(.Gibs, s.path, false); shown {
			if row != nil {
				gibs_open_file(row.path)
			}
			return
		}
		result := gibs_result()
		if clay.UI()(view_strip()) {
			angle := int(s.camera.angle)
			if segmented("gibs-angle", PREVIEW_ANGLES[:], &angle) {
				s.camera.angle = View_Angle(angle)
			}
			if result != nil {
				gibs_edit_strip()
			}
			show := int(s.show)
			if segmented("gibs-show", GIBS_SHOW_NAMES[:], &show, enabled = result != nil) {
				s.show = Gibs_Show(show)
				windows[.Gibs].again = true
			}
			if view_menu() {
			}
			if view_reset_asked() {
				s.camera = lod_camera_default()
			}
		}
		canvas := clay.ID("gibs-canvas")
		// A line or a handle being dragged does not turn the view.
		taken := result != nil && gibs_edit_input(hovered(canvas))
		pressed := ui.pressed
		ui.pressed &&= !taken
		camera_input(&s.camera, hovered(canvas))
		ui.pressed = pressed
		if ui.released {
			if s.camera.dragging && !s.camera.moved && hovered(canvas) && !s.smashing {
				gibs_click()
			}
			s.camera.dragging, s.camera.moved = false, false
		}
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Gibs_Draw{}
		if clay.UI(clay.ID("gibs-viewport"))({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				gibs_overlay()
			}
		}
		if result == nil {
			return
		}
		if clay.UI()(view_strip(true)) {
			label("Explode", s.smashing ? t.disabled : t.text, SIZE_SMALL, wrap = .None)
			if v, changed := slider("gibs-explode", s.explode); changed {
				if s.smashing {
					gibs_unsmash()
				}
				s.explode = v
				windows[.Gibs].again = true
			}
			if button("gibs-smash", "Smash") {
				gibs_smash()
			}
			if button("gibs-unsmash", "Reset", enabled = s.smashing || s.explode > 0) {
				s.explode = 0
				gibs_unsmash()
			}
		}
	}
}

// A click picks a cut or a part, or is where the model is hit.
@(private = "file")
gibs_click :: proc() {
	s := &app.gibs
	piece, point, found := gibs_pick(ui.pointer)
	windows[.Gibs].again = true
	if s.mode != .Hit {
		gibs_edit_click(piece, point, found)
		return
	}
	if !found {
		return
	}
	round :: proc(v: f32) -> f32 {
		return math.round(v * 100) / 100
	}
	s.settings.cut.impact = [3]f32{round(point.x), round(point.y), round(point.z)}
	s.stale = true
}

@(private = "file")
gibs_overlay :: proc() {
	s := &app.gibs
	t := ui.theme
	session := gibs_session()
	result := gibs_result()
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
	line := fmt.tprintf("%s · %s triangles · %s", presenters.gibs_count_text(result^), presenters.lod_count_text(result.triangles), presenters.gibs_kilograms(result.mass))
	hint := s.smashing ? "" : gibs_edit_hint()
	if s.selected >= 0 && s.selected < len(result.bodies) {
		b := result.bodies[s.selected]
		p := result.cut.pieces[s.selected]
		line = fmt.tprintf("Piece %d · %s · %s · %s", s.selected + 1, presenters.gibs_inches(domain.fracture_size(p)), presenters.gibs_kilograms(b.mass), b.surface)
	}
	room := max(element_width(clay.ID("gibs-canvas")) - px(88), px(120))
	if clay.UI(clay.ID("gibs-caption"))({
		layout = {sizing = {clay.SizingFit({max = room}), fit()}, padding = pad(SPACE_1, SPACE_1), layoutDirection = .TopToBottom},
		floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}, pointerCaptureMode = .Passthrough},
		backgroundColor = t.viewport,
	}) {
		label(line, t.text, SIZE_SMALL, .Regular)
		if hint != "" {
			muted(hint, SIZE_SMALL)
		}
	}
}

// What the last save did, or why it failed.
@(private = "file")
gibs_banner :: proc() {
	s := &app.gibs
	job := s.written
	if job == nil {
		return
	}
	text, file := job.error, ""
	notes := make([dynamic]string, context.temp_allocator)
	if job.ok {
		written := job.gibs.written
		file = written.model_file
		pieces, character := 0, ""
		for f in written.files {
			pieces += f.kind == .Mesh && filepath.base(filepath.dir(f.path)) == "gibs" ? 1 : 0
			character = strings.has_suffix(f.path, ".gibs") ? f.path : character
		}
		if character != "" {
			text = fmt.tprintf("Saved %s and its parts", filepath.base(character))
		} else {
			text = fmt.tprintf("Saved %s and %s", filepath.base(file), presenters.plural(pieces, "piece", "pieces"))
		}
		if written.prefab != "" {
			append(&notes, fmt.tprintf("Drag %s into a scene to try it.", filepath.base(written.prefab)))
		}
		append(&notes, ..written.notes)
	}
	if result_notice("gibs-result", job.ok, text, file, notes[:], {.Lod, .Publish}, &job.saved) {
		job_drop(&s.written)
	} else if job.ok {
		gibs_next(file)
	}
}

// After a save: the next prop that does not break yet.
@(private = "file")
gibs_next :: proc(written: string) {
	next := model_list_next(.Gibs, app.gibs.path, written)
	if next != nil && link("gibs-next", fmt.tprintf("Next prop: %s", next.name), size = SIZE_SMALL) {
		gibs_open_file(next.path)
	}
}

// What another model would lose, for the project's list: a click on the model
// and every setting that was not exported.
gibs_list_changes :: proc() -> string {
	s := &app.gibs
	return presenters.gibs_command("", "", s.settings, usecases.gibs_defaults(), false)
}

gibs_list_jobs :: proc() -> domain.Hand_Edits_At {
	return model_list_at(app.gibs.opened, app.gibs.writing, app.gibs.written)
}

// Only a Prop breaks: a model drawn by a ModelRenderer does not.
@(private = "file")
gibs_placed_note :: proc() {
	model := model_row_of(app.gibs.path)
	if model == nil || model.uses_without_prop == 0 {
		return
	}
	if row(SPACE_2) {
		glyph(.Info, SIZE_SMALL)
		times := model.uses_without_prop == 1 ? "once" : fmt.tprintf("%d times", model.uses_without_prop)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(fmt.tprintf("Placed %s without a Prop component. It only breaks where it has one.", times), ui.theme.text, SIZE_SMALL)
		}
	}
}

// ---- the settings -----------------------------------------------------------------------------

@(private = "file")
gibs_side :: proc(docked: bool) {
	s := &app.gibs
	session := gibs_session()
	if session == nil {
		return
	}
	result := gibs_result()
	character := result != nil && result.character
	if side_panel("gibs-side") {
		if side_page("gibs-page", "Pieces", result != nil && !docked) {
			gibs_tree()
		} else if side_scroll("gibs-settings") {
			if !docked && result != nil {
				at := s.selected >= 0 ? fmt.tprintf("Piece %d of %d", s.selected + 1, len(result.bodies)) : presenters.plural(len(result.bodies), "piece", "pieces")
				if step := side_page_row("gibs-page", "Pieces", at); step != 0 && len(result.bodies) > 0 {
					gibs_piece_pick(clamp(s.selected + step, 0, len(result.bodies) - 1))
				}
			}
			gibs_placed_note()
			if gibs_edit_selected() && disclosure("gibs-part-section", gibs_edit_title(), &s.closed.part, remember = false) {
				gibs_edit_panel()
			}
			if disclosure("gibs-cut-section", "How it breaks", &s.closed.cut) {
				if !character {
					gibs_presets_panel()
				}
				gibs_cut_panel()
			}
			if disclosure("gibs-inside-section", "Inside", &s.closed.inside) {
				gibs_inside_panel()
			}
			if disclosure("gibs-fine-section", "Fine-tune the cut", &s.closed.fine) {
				gibs_fine_panel()
			}
			if disclosure("gibs-open-section", "Open and hollow parts", &s.closed.open) {
				gibs_hollow_panel()
			}
			if disclosure("gibs-physics-section", "Weight and collision", &s.closed.physics) {
				gibs_physics_panel()
			}
			if !character && disclosure("gibs-breaking-section", "What breaks it", &s.closed.breaking) {
				gibs_breaking_panel()
			}
			if disclosure("gibs-game-section", "In the game", &s.closed.game) {
				gibs_game_panel()
			}
			if disclosure("gibs-model-section", "Model", &s.closed.model) {
				gibs_model_panel()
			}
		}
		if side_foot() {
			gibs_banner()
			vmdl := session.source.kind == .VMDL
			mode := s.into_model ? 0 : 1
			if save_place("gibs-output", &s.output, .Gibs_Output, vmdl ? &mode : nil) {
				s.into_model = mode == 0
			}
			switch_row("gibs-prefab", "With a prefab to drag into a scene", &s.settings.prefab)
			foot_state(busy = s.writing != nil || s.building != nil)
			if main_button("gibs-write", "Save pieces", enabled = gibs_blocked() == "" && s.writing == nil) {
				gibs_write_start()
			}
		}
	}
}

// A section's way back: shown when one of its settings was changed.
@(private = "file")
section_reset :: proc(id: string, keys: []string) {
	s := &app.gibs
	changed := false
	for key in keys {
		changed ||= usecases.gibs_get(s.settings, key) != usecases.gibs_get(s.start, key)
	}
	if !changed {
		return
	}
	if row() {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link(id, "Reset this section", size = SIZE_SMALL) {
			back := s.settings
			for key in keys {
				_ = usecases.gibs_set(&back, key, usecases.gibs_get(s.start, key), ui.ctx.allocator)
			}
			gibs_use(back)
		}
	}
}

int_scrub :: proc(id, caption: string, value: ^int, lo, hi: int) -> bool {
	v := f32(value^)
	if scrub(id, caption, &v, 1, f32(lo), f32(hi)) {
		value^ = clamp(int(math.round(v)), lo, hi)
		return true
	}
	return false
}

switch_row :: proc(id, caption: string, value: ^bool) -> bool {
	return check(id, caption, value)
}

@(private = "file")
gibs_presets_panel :: proc() {
	s := &app.gibs
	names := [usecases.Gibs_Preset]string {
		.Window           = "Window",
		.Crate            = "Crate",
		.Vase             = "Vase",
		.Brick_Wall       = "Brick wall",
		.Metal_Barrel     = "Metal barrel",
		.Explosive_Barrel = "Explosive",
	}
	at := -1
	if choices("gibs-preset", slice.enumerated_array(&names), &at, 3, tiles = true) {
		gibs_use(usecases.gibs_preset(usecases.Gibs_Preset(at), s.settings))
	}
	tip("Like one of these: fills in all the settings. Change any of them after.")
}

@(private = "file")
gibs_cut_panel :: proc() {
	s := &app.gibs
	o := &s.settings.cut
	result := gibs_result()
	if column(SPACE_1) {
		if session := gibs_session(); session != nil && usecases.gibs_has_limbs(session^) {
			gibs_limbs_row(session)
		}
		names := [?]string{"Auto", "My cuts", "Its parts", "Glass", "Wood", "Stone", "Metal"}
		styles := [?]domain.Fracture_Style{.Auto, .Cuts, .Parts, .Glass, .Wood, .Stone, .Metal}
		about := [?]string{"", "Breaks only where you slice it. Raise Pieces for smaller chunks.", "Comes apart into its own separate parts.", "Shards that run from where it is hit.", "Splinters along the grain.", "Chunks.", "Bent plates."}
		style := 0
		for k, at in styles {
			style = k == o.style ? at : style
			if o.style == .Auto && result != nil && k == result.cut.style && k != .Auto {
				names[0] = fmt_tprint("Auto: ", names[at])
			}
		}
		if choices("gibs-style", names[:], &style) {
			o.style = styles[style]
			s.stale = true
		}
		tip(style == 0 && result != nil ? fmt.tprintf("%s.", result.cut.reason) : about[style])
	}
	count := o.count
	if count == 0 {
		count = result != nil && !s.stale ? len(result.bodies) : domain.FRACTURE_STYLE_COUNT[o.style]
	}
	if int_scrub("gibs-count", o.count == 0 ? "Pieces (auto)" : "Pieces", &count, 1, domain.FRACTURE_MOST_PIECES) {
		o.count = count
		s.stale = true
	}
	if p, set := o.impact.?; set && result != nil && !result.character {
		if row() {
			label(fmt.tprintf("Hit at %.1f, %.1f, %.1f (in)", p.x, p.y, p.z), ui.theme.text, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("gibs-impact-reset", "At its middle", size = SIZE_SMALL) {
				o.impact = nil
				s.stale = true
			}
		}
	}
	section_reset("gibs-cut-reset", {"style", "parts", "pieces", "variation", "smallest", "seed", "impact", "grain", "slices", "choices", "for"})
}

// What a good default makes few people change.
@(private = "file")
gibs_fine_panel :: proc() {
	s := &app.gibs
	o := &s.settings.cut
	result := gibs_result()
	if property_row("Made as") {
		kind := int(s.settings.made_for)
		if choices("gibs-for", {"Auto", "Prop", "Character"}, &kind) {
			s.settings.made_for = usecases.Gibs_For(kind)
			s.stale = true
		}
	}
	if o.style != .Cuts && o.style != .Parts {
		if property_row("Loose parts") {
			parts := int(o.parts)
			if choices("gibs-parts", {"Auto", "On", "Off"}, &parts) {
				o.parts = domain.Fracture_Parts(parts)
				s.stale = true
			}
		}
		tip("On breaks each loose part, such as a plank, by itself.")
	}
	// Cuts alone leave nothing to vary.
	whole := o.style == .Cuts && o.count == 0 && len(o.choices) == 0
	if o.style != .Parts && !whole {
		s.stale |= scrub("gibs-variation", "Size variation", &o.variation, 0.05, 0, 1)
	}
	smallest := o.smallest
	if smallest <= 0 && result != nil {
		smallest = result.cut.smallest
	}
	if !whole && scrub("gibs-smallest", o.smallest <= 0 ? "Smallest, in (auto)" : "Smallest (in)", &smallest, 0.1, 0, 1000) {
		o.smallest = smallest
		s.stale = true
	}
	if o.style != .Parts {
		if !whole do if row() {
			s.stale |= int_scrub("gibs-seed", "Seed", &o.seed, 0, 1_000_000_000)
			if button("gibs-shuffle", "Shuffle") {
				o.seed = int(sdl.rand(999_999)) + 1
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
			if property_row("Grain") {
				g, given := o.grain.?
				at := !given ? 0 : g == {1, 0, 0} ? 1 : g == {0, 1, 0} ? 2 : g == {0, 0, 1} ? 3 : -1
				if choices("gibs-grain", {"Auto", "X", "Y", "Z"}, &at) {
					axes := [4]Maybe([3]f32){nil, [3]f32{1, 0, 0}, [3]f32{0, 1, 0}, [3]f32{0, 0, 1}}
					o.grain = axes[at]
					s.stale = true
				}
			}
			tip("Auto runs it along each part's longest side.")
		}
	}
}

@(private = "file")
gibs_inside_panel :: proc() {
	s := &app.gibs
	o := &s.settings.cut
	if value, changed := gibs_inside_menu("gibs-inside", s.settings.inside, false); changed {
		s.settings.inside = value
		s.stale = true
	}
	s.stale |= scrub("gibs-inside-size", "Texture repeat (in)", &o.inside_size, 1, 1, 1000)
	s.stale |= scrub("gibs-rough", "Roughness", &o.rough, 0.05, 0, 1)
	s.stale |= int_scrub("gibs-detail", "Detail", &o.detail, 0, 4)
	section_reset("gibs-inside-reset", {"inside", "inside-size", "rough", "detail"})
}

@(private = "file")
gibs_hollow_panel :: proc() {
	s := &app.gibs
	o := &s.settings.cut
	if property_row("Openings") {
		at := int(o.openings)
		if choices("gibs-openings", {"Auto", "Close", "Sheet"}, &at) {
			o.openings = domain.Fracture_Openings(at)
			s.stale = true
		}
	}
	tip("Close fills a hole in the mesh. Sheet gives an open surface a thickness.")
	thickness := o.thickness
	if result := gibs_result(); thickness <= 0 && result != nil {
		thickness = domain.fracture_thickness(result.cut.diagonal)
	}
	if scrub("gibs-thickness", o.thickness <= 0 ? "Sheet, in (auto)" : "Sheet (in)", &thickness, 0.05, 0.01, 1000) {
		o.thickness = thickness
		s.stale = true
	}
	if result := gibs_result(); result != nil && result.character {
		section_reset("gibs-open-reset", {"openings", "thickness", "wall"})
		return
	}
	if property_row("Inside") {
		at := o.wall < 0 ? 0 : o.wall == 0 ? 1 : 2
		if choices("gibs-wall", {"Auto", "Solid", "Hollow"}, &at) {
			o.wall = at == 0 ? -1 : at == 1 ? 0 : 0.5
			s.stale = true
		}
	}
	if o.wall > 0 {
		s.stale |= scrub("gibs-wall-size", "Walls (in)", &o.wall, 0.05, 0.01, 100)
	}
	tip("Hollow cuts a solid part as a shell. Auto does so for metal, glass that is not a pane and thick wood.")
	section_reset("gibs-open-reset", {"openings", "thickness", "wall"})
}

@(private = "file")
gibs_physics_panel :: proc() {
	s := &app.gibs
	result := gibs_result()
	if property_row("Surface") {
		if suggest_field("gibs-surface", &s.surface, .Own, "From the material", gibs_session().surfaces) {
			s.settings.surface = strings.clone(strings.trim_space(field_text(&s.surface)), ui.ctx.allocator)
			s.stale = true
		}
	}
	mass := s.settings.mass
	if mass <= 0 && result != nil {
		mass = result.mass
	}
	if scrub("gibs-mass", s.settings.mass <= 0 ? "Total, kg (auto)" : "Total mass (kg)", &mass, 0.1, 0.01, 100_000) {
		s.settings.mass = mass
		s.stale = true
	}
	s.stale |= int_scrub("gibs-hulls", "Shapes per piece", &s.settings.hulls, 1, 16)
	if result == nil || !result.character {
		if property_row("Whole model") {
			at := int(s.settings.collision)
			if choices("gibs-collision", {"Auto", "Keep", "Make"}, &at) {
				s.settings.collision = usecases.Gibs_Collision(at)
			}
		}
		tip("Auto keeps the model's own collision and makes one when it has none. A model without collision cannot be hit.")
	}
	section_reset("gibs-physics-reset", {"surface", "mass", "hulls", "collision"})
}

@(private = "file")
gibs_breaking_panel :: proc() {
	s := &app.gibs
	o := &s.settings
	scrub("gibs-health", "Health", &o.health, 1, 1, 100_000)
	scrub("gibs-speed", "Impact speed (in/s)", &o.impact_speed, 10, 1, 100_000)
	scrub("gibs-damage", o.impact_damage <= 0 ? "Impact damage (by mass)" : "Impact damage", &o.impact_damage, 1, 0, 100_000)
	tip("A hit faster than this speed costs the damage, more the faster it is. At 0 damage it is a tenth of the mass.")
	switch_row("gibs-flammable", "Can catch fire", &o.flammable)
	switch_row("gibs-explosive", "Explodes", &o.explosive)
	if o.explosive {
		scrub("gibs-blast-damage", "Blast damage", &o.explosive_damage, 5, 1, 100_000)
		scrub("gibs-blast-radius", "Blast radius (in)", &o.explosive_radius, 10, 1, 100_000)
		scrub("gibs-blast-force", "Blast force", &o.explosive_force, 0.1, 0.1, 1000)
		tip("s&box sets it off at once on any hard impact, whatever its health.")
	}
	if property_row("Break sound") {
		at := o.break_sound == "auto" ? 0 : o.break_sound == "none" ? 1 : 2
		if choices("gibs-sound", {"Auto", "None", "Chosen"}, &at) {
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
		if suggest_field("gibs-sound-path", &s.sound, .Sound, "sounds/crash.sound") {
			if text := strings.trim_space(field_text(&s.sound)); strings.has_suffix(text, ".sound") {
				o.break_sound = strings.clone(text, ui.ctx.allocator)
			}
		}
	}
	tip("The sound comes from the collision's surface, so it needs collision made here.")
	section_reset("gibs-breaking-reset", {"health", "impact-speed", "impact-damage", "flammable", "explosive", "blast-damage", "blast-radius", "blast-force", "break-sound"})
}

@(private = "file")
gibs_game_panel :: proc() {
	s := &app.gibs
	o := &s.settings
	scrub("gibs-fade", o.fade <= 0 ? "Fade (never)" : "Fade after (s)", &o.fade, 1, 0, 100_000)
	s.stale |= scrub("gibs-local", "Local below (in)", &o.local_below, 1, 0, 10_000)
	if result := gibs_result(); result != nil {
		muted(fmt.tprintf("%d of %d pieces are made on each player's own machine and cost no network.", result.local, len(result.bodies)), SIZE_SMALL)
	}
	again := o.cut.second_count > 1
	if switch_row("gibs-second", "Large pieces break again", &again) {
		o.cut.second_count = again ? 4 : 0
		s.stale = true
	}
	if again {
		s.stale |= int_scrub("gibs-second-count", "Into", &o.cut.second_count, 2, 50)
		share := o.cut.second_share * 100
		if scrub("gibs-second-share", "Over % of the model", &share, 0.5, 0, 100) {
			o.cut.second_share = share / 100
			s.stale = true
		}
		scrub("gibs-second-health", "Their health", &o.second_health, 1, 1, 100_000)
		if result := gibs_result(); result != nil {
			muted(fmt.tprintf("%s break again, into %d.", presenters.plural(result.breaking, "piece", "pieces"), result.second), SIZE_SMALL)
		}
	}
	if result := gibs_result(); s.settings.prefab && (result == nil || !result.character) {
		switch_row("gibs-static", "Stays put until it breaks", &s.settings.fixed)
	}
	section_reset("gibs-game-reset", {"static", "fade", "local-below", "second", "second-share", "second-health"})
}

@(private = "file")
gibs_model_panel :: proc() {
	session := gibs_session()
	rows := [2][]string {
		{"Triangles", fmt.tprintf("%d", session.triangles)},
		{"Settings", session.saved ? "kept beside the model" : "new"},
	}
	key_values(rows[:])
	if result := gibs_result(); result != nil {
		more := [3][]string {
			{"Parts", fmt.tprintf("%d", result.cut.parts)},
			{"Volume", fmt.tprintf("%.2f%% kept", 100 * (1 - result.volume_error))},
			{"Hulls", fmt.tprintf("%d", result.hulls)},
		}
		key_values(more[:])
		for n in result.notes {
			muted(n, SIZE_SMALL)
		}
	}
	for n in session.notes {
		muted(n, SIZE_SMALL)
	}
}

gibs_pieces :: proc() {
	s := &app.gibs
	result := gibs_result()
	of := List_Of {
		count = len(result.bodies),
		version = u64(uintptr(raw_data(result.bodies))),
		name = proc(_: rawptr, i: int) -> string {return fmt.tprintf("Piece %d %s", i + 1, gibs_result().bodies[i].surface)},
		one = "piece", many = "pieces",
	}
	at := s.selected
	if v, open := list_open("gibs-row", &s.pieces, of, &at); open {
		for i in v.rows {
			if list_entry(&v, i) {
				b := &result.bodies[i]
				c := gibs_color(int(i))
				if clay.UI()({layout = {sizing = {fixed(8), fixed(8)}}, backgroundColor = {c.r * 255, c.g * 255, c.b * 255, 255}, cornerRadius = clay.CornerRadiusAll(px(2))}) {}
				again := len(b.pieces) > 0 ? fmt.tprintf(", breaks into %d", len(b.pieces)) : ""
				list_name(&v, i, fmt.tprintf("%d%s", i + 1, again))
				label(presenters.gibs_inches(domain.fracture_size(result.cut.pieces[i])), ui.theme.text, SIZE_SMALL, wrap = .None)
				if clay.UI()({layout = {sizing = {fixed(56), fit()}, childAlignment = {x = .Right}}}) {
					label(presenters.gibs_kilograms(b.mass), ui.theme.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
		}
		list_shut(&v)
		if list_chosen(&v, &at) {
			gibs_piece_pick(at)
			windows[.Gibs].again = true
		}
	}
}
