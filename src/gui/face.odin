package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Face shapes' window: a head with shapes (the source) and a head to give
// them to (the target), side by side with their markers, which can be
// dragged; the source fitted onto the target and its shapes carried over as
// `toolgun face transfer` does them, each shape a slider that poses both
// heads at once; what is wrong with a shape beside it; and the target written
// as an s&box model. Reading, fitting and writing run on jobs; a marker moved
// by hand fits the heads again.

// What a face job takes and gives.
Face_Job :: struct {
	side:    int,
	file:    usecases.Face_File,
	options: usecases.Face_Options,
	result:  usecases.Face_Result,
	to:      string,
	markers: string,
	written: usecases.Face_Written,
}

FACE_SOURCE :: 0
FACE_TARGET :: 1

Face_State :: struct {
	started:    bool,
	paths:      [2]string,
	// What was chosen for each: a model, of which paths has the mesh file.
	chosen:     [2]string,
	// The target is the project's last model, which nobody asked for here.
	offered:    bool,
	opening:    [2]^Job,
	opened:     [2]^Job,
	open_error: [2]string,
	// The fit and transfer being made, and the last made.
	running:    ^Job,
	ran:        ^Job,
	stale:      bool,
	// Markers placed by hand, per head (source, target), in its canonical
	// frame.
	markers:    [2]domain.Face_Markers,
	// The shapes' weights in the preview, and the shape selected.
	weights:    [dynamic]f32,
	selected:   int,
	// Scroll the shape list to the selected shape on the next frame.
	reveal:     bool,
	filter:     Field,
	closed:     struct {
		heads: [2]bool,
		shapes, parts, markers, warnings, output: bool,
	},
	// Parts left out of each head's preview ("mesh (material)"), to see the
	// eyes behind glasses or hair; the model keeps them.
	hidden:     [2]map[string]bool,
	// The marker selected (-1: none) and the head it is on; a drag moves it.
	marker:      int,
	marker_side: int,
	dragging:    bool,
	output:     Field,
	output_for: string,
	// The output as Toolgun filled it in, and the last project taken in
	// (project_follow).
	filled:     string,
	seen:       int,
	// Which head the list of the project's models is for.
	listed:     int,
	writing:    ^Job,
	written:    ^Job,
	camera:     Camera,
	engine_for: string,
}

// The heads the window opens.
face_heads := [2]sdl.DialogFileFilter {
	{name = "Heads (FBX, glTF, GLB, VRM, DMX, OBJ, VMDL)", pattern = "fbx;gltf;glb;vrm;dmx;obj;vmdl"},
	{name = "All files", pattern = "*"},
}

face_open_window :: proc() {
	s := &app.face
	size := [2]i32{1320, 860}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Face, "toolgun · Face shapes", size, {720, 480}) {
		return
	}
	if windows[.Face].focus == 0 {
		windows[.Face].focus = clay.ID("face-open-source").id
	}
	if s.started {
		return
	}
	context.allocator = windows[.Face].ctx.allocator
	s.started = true
	s.selected, s.marker = -1, -1
	s.camera = face_camera_default()
}

face_camera_default :: proc() -> Camera {
	c := CAMERA_DEFAULT
	c.angle = .Front
	c.show_bones = false
	return c
}

face_window_closed :: proc() {
	s := &app.face
	face_preview_free()
	for side in 0 ..< 2 {
		job_drop(&s.opening[side])
		job_drop(&s.opened[side])
	}
	job_drop(&s.running)
	job_drop(&s.ran)
	job_drop(&s.writing)
	job_drop(&s.written)
	s^ = {}
}

face_busy :: proc() -> bool {
	s := &app.face
	return jobs_busy(s.opening[0], s.opening[1], s.running, s.writing) || face_shot_pending()
}

// A head once read (FACE_SOURCE or FACE_TARGET).
face_file :: proc(side: int) -> ^usecases.Face_File {
	s := &app.face
	job := s.opened[side]
	if job == nil || !job_done(job) || !job.ok {
		return nil
	}
	return &job.face.file
}

// The fit and transfer shown, once made.
face_result :: proc() -> ^usecases.Face_Result {
	s := &app.face
	if s.ran == nil || !job_done(s.ran) || !s.ran.ok {
		return nil
	}
	return &s.ran.face.result
}

face_open_file :: proc(side: int, path: string) {
	s := &app.face
	lower := strings.to_lower(path, context.temp_allocator)
	known := false
	for stock in usecases.FACE_STOCK_HEADS {
		known ||= strings.equal_fold(path, stock[0])
	}
	for e in ([?]string{".vmdl", ".fbx", ".glb", ".gltf", ".vrm", ".obj", ".dmx"}) {
		known ||= strings.has_suffix(lower, e)
	}
	if !known {
		s.open_error[side] = fmt.aprintf("%s is not a head this tool reads: choose a .fbx, .glb, .gltf, .vrm, .dmx, .obj or .vmdl.", filepath.base(path), allocator = ui.ctx.allocator)
		return
	}
	if model_open_waits(face_list(side), path, s.chosen[side], side == FACE_SOURCE ? face_open_source : face_open_target) {
		return
	}
	if side == FACE_TARGET {
		s.offered = false
	}
	face_read(side, path)
}

@(private = "file")
face_open_source :: proc(path: string) {
	face_open_file(FACE_SOURCE, path)
}

@(private = "file")
face_open_target :: proc(path: string) {
	face_open_file(FACE_TARGET, path)
}

// again: the head shown is read once more, and keeps the markers placed.
@(private = "file")
face_read :: proc(side: int, path: string, again := false) {
	s := &app.face
	job_drop(&s.opening[side])
	s.paths[side] = strings.clone(path, ui.ctx.allocator)
	job := job_new(.Face_Open)
	job.path = job_text(job, path)
	job.again = again
	job.engine = app.engine
	job.face.side = side
	s.engine_for = face_engine_path()
	s.opening[side] = job_go(job)
	s.open_error[side] = ""
	if !again {
		// A new head has parts of its own.
		for key in s.hidden[side] {
			delete(key, ui.ctx.allocator)
		}
		clear(&s.hidden[side])
	}
	face_preview_invalidate(side)
	windows[.Face].again = true
}

face_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.face
	#partial switch purpose {
	case .Face_Source:
		face_open_file(FACE_SOURCE, path)
	case .Face_Target:
		face_open_file(FACE_TARGET, path)
	case .Face_Output:
		out := path
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			out = strings.concatenate({out, ".vmdl"}, context.temp_allocator)
		}
		field_set(&s.output, out)
	}
	windows[.Face].again = true
}

face_job_run :: proc(job: ^Job, s: usecases.Services) {
	f := &job.face
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Face_Open:
		if f.side == FACE_TARGET {
			f.file, job.error = usecases.face_open_target(s, job.path, engine.path)
		} else {
			f.file, job.error = usecases.face_open(s, job.path, engine.path)
		}
	case .Face_Run:
		f.result, job.error = usecases.face_run(&job.reads[0].face.file, &job.reads[1].face.file, f.options)
	case .Face_Write:
		if f.markers != "" {
			job.error = usecases.face_markers_write(s, f.markers, job.reads[1].face.result.transfer, dry_run = true, engine_path = engine.path)
		}
		if job.error == "" {
			f.written, job.error = usecases.face_write(s, &job.reads[0].face.file, &job.reads[1].face.result, f.to, engine.path)
		}
		if job.error == "" && f.markers != "" {
			job.error = usecases.face_markers_write(s, f.markers, job.reads[1].face.result.transfer, engine_path = engine.path)
		}
	}
	job.ok = job.error == ""
}

@(private = "file")
face_engine_path :: proc() -> string {
	engine, ok := app.engine.?
	return ok ? strings.clone(engine.path, ui.ctx.allocator) : ""
}

@(private = "file")
face_poll :: proc() {
	s := &app.face
	// A head read before the install was found (the Citizen is read from
	// it) is read again with it.
	if engine, ok := app.engine.?; ok && engine.path != s.engine_for && s.writing == nil {
		for side in 0 ..< 2 {
			if s.paths[side] != "" && s.opening[side] == nil {
				face_read(side, s.chosen[side] != "" ? s.chosen[side] : s.paths[side], again = true)
			}
		}
		s.engine_for = strings.clone(engine.path, ui.ctx.allocator)
	}
	for side in 0 ..< 2 {
		job := s.opening[side]
		if job == nil || !job_done(job) {
			continue
		}
		if job.ok {
			// Deltas and welded vertex indices belong to this exact pair of
			// heads. Never draw the previous fit on a newly opened mesh.
			job_drop(&s.running)
			job_drop(&s.ran)
			job_drop(&s.written)
			again := job_again(job, s.opened[side])
			job_drop(&s.opened[side])
			s.opened[side], s.opening[side] = job, nil
			s.chosen[side] = strings.clone(job.path, ui.ctx.allocator)
			// Markers by hand belong to the head they were placed on.
			if !again {
				s.markers[side] = {}
			}
			if side == FACE_SOURCE && !again {
				clear(&s.weights)
				s.selected = -1
				field_set(&s.filter, "")
			}
			// The head with the shapes is only copied from: it is the target
			// that is worked on.
			if side == FACE_TARGET {
				// The model's mesh file, when a model was chosen.
				s.paths[side] = strings.clone(job.face.file.path, ui.ctx.allocator)
				named := face_named_after()
				project_fill(&s.output, &s.filled, face_default_output(named), anew = s.output_for != named)
				s.output_for = strings.clone(named, ui.ctx.allocator)
				project_model_opened(job.path, bones = len(job.face.file.source.skeleton.bones) > 0)
			}
			s.stale = true
			face_preview_reset()
		} else {
			project_model_failed(s.paths[side])
			if side == FACE_TARGET && s.offered {
				s.paths[side] = ""
			} else {
				s.open_error[side] = strings.clone(job.error, ui.ctx.allocator)
			}
			if s.opened[side] != nil {
				s.paths[side] = strings.clone(side == FACE_TARGET ? face_file(side).path : s.opened[side].path, ui.ctx.allocator)
			}
			job_drop(&s.opening[side])
		}
	}
	if s.running != nil && job_done(s.running) {
		job_drop(&s.ran)
		s.ran, s.running = s.running, nil
		if result := face_result(); result != nil {
			resize(&s.weights, len(result.transfer.shapes))
			if s.selected >= len(s.weights) {
				s.selected = -1
			}
		}
		face_preview_reset()
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.written)
		s.written, s.writing = s.writing, nil
		if s.written.ok {
			project_model_wrote(s.written.face.written.vmdl, bones = len(face_file(FACE_TARGET).source.skeleton.bones) > 0)
		}
	}
	face_follow()
	// Fitted again once a head or a marker changed and the last finished.
	if s.stale && s.running == nil && s.opening[0] == nil && s.opening[1] == nil && face_file(FACE_SOURCE) != nil && face_file(FACE_TARGET) != nil {
		face_run_start()
	}
}

// What the new model is named after: the model chosen, as several can be made
// of one mesh file, else the target's file.
@(private = "file")
face_named_after :: proc() -> string {
	s := &app.face
	chosen := s.chosen[FACE_TARGET]
	return strings.equal_fold(filepath.ext(chosen), ".vmdl") ? chosen : s.paths[FACE_TARGET]
}

// A new model's default path, named after the target.
@(private = "file")
face_default_output :: proc(path: string) -> string {
	return project_output(path, fmt.tprintf("%s_face", strings.to_lower(filepath.stem(path), context.temp_allocator)), ".vmdl")
}

// The targets a model can be written of: of an s&box model its mesh file.
@(private = "file")
FACE_TARGETS := [?]string{".vmdl", ".fbx", ".glb", ".gltf", ".vrm", ".obj", ".dmx"}

// Another project was opened in Toolgun.
@(private = "file")
face_follow :: proc() {
	s := &app.face
	if face_busy() || !project_model_ready() {
		return
	}
	if _, changed := project_follow(&s.seen); !changed {
		return
	}
	if face_file(FACE_TARGET) != nil {
		project_fill(&s.output, &s.filled, face_default_output(face_named_after()))
	} else if model := project_model(FACE_TARGETS[:], bones = false); model != "" {
		face_open_file(FACE_TARGET, model)
		s.offered = true
	}
}

@(private = "file")
face_run_start :: proc() {
	s := &app.face
	s.stale = false
	job := job_new(.Face_Run)
	job.face.options = {
		source_markers = s.markers[FACE_SOURCE],
		target_markers = s.markers[FACE_TARGET],
		workers        = max(domain.rig_cpu_count, 1),
	}
	s.running = job_go_reading(job, s.opened[FACE_SOURCE], s.opened[FACE_TARGET])
	windows[.Face].again = true
}

// Whether any marker is placed by hand.
@(private = "file")
face_moved_markers :: proc() -> bool {
	s := &app.face
	for side in 0 ..< 2 {
		for m in s.markers[side] {
			if m.manual {
				return true
			}
		}
	}
	return false
}

// The marker file written beside the new model when markers were moved.
@(private = "file")
face_markers_path :: proc() -> string {
	out := strings.trim_space(field_text(&app.face.output))
	if out == "" || !face_moved_markers() {
		return ""
	}
	return fmt.tprintf("%s.markers.txt", strings.trim_suffix(out, filepath.ext(out)))
}

@(private = "file")
face_blocked :: proc() -> string {
	s := &app.face
	switch {
	case s.opening[0] != nil || s.opening[1] != nil:
		return "Reading the heads…"
	case face_file(FACE_SOURCE) == nil:
		return "Open a head with shapes first."
	case face_file(FACE_TARGET) == nil:
		return "Open the head to give them to."
	case s.running != nil || s.stale:
		return "Fitting the heads…"
	case face_result() == nil:
		return "The heads could not be fitted: see the message above the heads."
	}
	out := strings.trim_space(field_text(&s.output))
	if out == "" {
		return "Name the new .vmdl."
	}
	if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
		return "The new model must be a .vmdl."
	}
	return ""
}

face_write_start :: proc() {
	s := &app.face
	if s.writing != nil || face_blocked() != "" {
		return
	}
	job := job_new(.Face_Write)
	job.engine = app.engine
	job.face.to = job_text(job, strings.trim_space(field_text(&s.output)))
	job.face.markers = job_text(job, face_markers_path())
	s.writing = job_go_reading(job, s.opened[FACE_TARGET], s.ran)
	windows[.Face].again = true
}

@(private = "file")
face_command :: proc() -> string {
	s := &app.face
	return presenters.face_command({source = s.paths[FACE_SOURCE], target = s.chosen[FACE_TARGET], to = strings.trim_space(field_text(&s.output)), markers = face_markers_path()})
}

// Places a marker by hand and fits the heads again.
face_place_marker :: proc(side: int, l: domain.Face_Landmark, position: [3]f32) {
	s := &app.face
	s.markers[side][l] = {position = position, found = true, manual = true}
	s.stale = true
	windows[.Face].again = true
}

// The markers shown on a head: the last fit's, with those placed by hand
// since.
face_markers_of :: proc(side: int) -> (markers: domain.Face_Markers, ok: bool) {
	s := &app.face
	result := face_result()
	if result == nil {
		return
	}
	markers = side == FACE_SOURCE ? result.transfer.source_markers : result.transfer.target_markers
	for m, l in s.markers[side] {
		if m.manual {
			markers[l] = m
		}
	}
	return markers, true
}

// ---- the window -------------------------------------------------------------------------------

face_frame :: proc() {
	s := &app.face
	face_poll()
	face_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		// A drop opens the source first, then the target; two at once are both.
		side := len(ui.drops) > 1 || face_file(FACE_SOURCE) == nil && s.opening[FACE_SOURCE] == nil ? FACE_SOURCE : FACE_TARGET
		face_open_file(side, ui.drops[0])
		if len(ui.drops) > 1 {
			face_open_file(FACE_TARGET, ui.drops[1])
		}
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_O, CTRL + SHIFT):
		dialog_open_file(.Face_Target)
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Face_Source)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(face_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		face_write_start()
	case key_pressed(sdl.K_ESCAPE):
		if s.dragging {
			s.dragging, s.stale = false, true
		}
		s.marker = -1
	}
	t := ui.theme
	if clay.UI(clay.ID("face-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		face_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			docked := face_result() != nil && workspace_width() >= 1040
			if row, shown := model_list_dock(face_list(s.listed), face_shown_path(s.listed), face_none()); shown {
				docked = false
				face_pick(s.listed, row)
			}
			if docked {
				work_tree_toggle()
				if !ui.hide_tree {
					if clay.UI(clay.ID("face-tree"))(mesh_dock(true, false)) {
						face_shapes_panel(true)
					}
				}
			}
			face_main()
			face_side(docked)
		}
	}
}

@(private = "file")
face_summary :: proc() -> string {
	result := face_result()
	if result == nil {
		return ""
	}
	tr := &result.transfer
	problems := 0
	for sh in tr.shapes {
		if domain.face_quality_alarming(sh.quality) {
			problems += 1
		}
	}
	parts := make([dynamic]string, context.temp_allocator)
	append(&parts, presenters.plural(len(tr.shapes), "shape", "shapes"))
	if len(result.visemes) > 0 {
		append(&parts, presenters.plural(len(result.visemes), "viseme", "visemes"))
	}
	if problems > 0 {
		append(&parts, fmt.tprintf("%d with a warning", problems))
	}
	return strings.join(parts[:], " · ", context.temp_allocator)
}

@(private = "file")
face_header :: proc() {
	s := &app.face
	blocked := face_blocked()
	busy := s.writing != nil
	path := s.paths[FACE_TARGET] != "" ? s.paths[FACE_TARGET] : s.paths[FACE_SOURCE]
	if workbar(path) {
		compact := workspace_width() < 920
		if button("face-open-source", compact ? "Source" : "Open source…") {
			dialog_open_file(.Face_Source)
		}
		if button("face-open-target", compact ? "Target" : "Open target…") {
			dialog_open_file(.Face_Target)
		}
		if !face_none() {
			model_list_button(face_list(s.listed))
		}
		if button("face-write", busy ? "Writing…" : compact ? "Write" : "Write model", .Primary, enabled = blocked == "" && !busy) {
			face_write_start()
		}
		if hovered(clay.ID("face-write")) {
			tooltip(blocked != "" ? blocked : "Write model · Ctrl+Enter", .Regular)
		}
	}
	work_status(busy ? "Writing model…" : blocked, face_summary())
	work_command(face_command())
}

@(private = "file")
face_main :: proc() {
	s := &app.face
	if clay.UI(clay.ID("face-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = ui.theme.viewport}) {
		face_result_banner()
		for side in 0 ..< 2 {
			if s.open_error[side] != "" {
				if banner(.Error) {
					glyph(.Error)
					banner_body(side == FACE_SOURCE ? "face-source-error" : "face-target-error", s.open_error[side])
				}
			}
		}
		if s.ran != nil && job_done(s.ran) && !s.ran.ok && s.running == nil && !s.stale {
			if banner(.Error) {
				glyph(.Error)
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
					banner_body("face-fit-error", s.ran.error)
					if button("face-fit-copy", "Copy details") {
						copy_text(s.ran.error)
					}
				}
			}
		}
		if face_none() {
			if !face_lists() {
				face_empty()
			}
			return
		}
		if row, shown := model_list_main(face_list(s.listed), face_shown_path(s.listed), false); shown {
			face_pick(s.listed, row)
			return
		}
		if clay.UI()(mesh_strip()) {
			angle := int(s.camera.angle)
			if segmented("face-angle", PREVIEW_ANGLES[:], &angle) {
				s.camera.angle = View_Angle(angle)
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("face-reset-view", "Reset view", size = SIZE_SMALL) {
				s.camera = face_camera_default()
			}
		}
		// The heads side by side, the source on the leading side.
		if clay.UI()({layout = {sizing = {grow(), grow()}}, border = {color = ui.theme.border, width = {betweenChildren = 1}}}) {
			for side in 0 ..< 2 {
				face_view(side)
			}
		}
		if result := face_result(); result != nil && s.selected >= 0 && s.selected < len(s.weights) {
			sh := &result.transfer.shapes[s.selected]
			if clay.UI()(mesh_strip(true)) {
				room := max(px(80), element_width(clay.ID("face-main")) - px(280))
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(elide(sh.name, .Mono, pxu(SIZE_SMALL), room), ui.theme.text, SIZE_SMALL, .Mono, .None)
				}
				if clay.UI()({layout = {sizing = {fixed(124), fit()}}}) {
					weight := s.weights[s.selected] * 100
					if scrub("face-weight", "Weight %", &weight, 1, 0, 100, index = u32(s.selected)) {
						s.weights[s.selected] = weight / 100
						face_preview_pose()
					}
				}
				if link("face-selected-rest", "Reset", size = SIZE_SMALL) {
					s.weights[s.selected] = 0
					face_preview_pose()
				}
			}
		}
	}
}

// One head's preview: the head, its markers, and what shows over it.
@(private = "file")
face_view :: proc(side: int) {
	s := &app.face
	t := ui.theme
	if s.opened[side] == nil && s.opening[side] == nil && !(side == s.listed && model_list_docked(face_list(side))) {
		// The other head is chosen from the project where it will be, unless
		// the list for it is in the dock.
		if row, shown := model_list_main(face_list(side), "", true); shown {
			face_pick(side, row)
			return
		}
	}
	canvas := clay.ID("face-canvas", u32(side))
	over := hovered(canvas)
	face_marker_input(side, canvas, over)
	if !s.dragging {
		camera_input(&s.camera, over)
	}
	if ui.released {
		s.camera.dragging, s.camera.moved = false, false
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Face_Draw{side = side}
	if clay.UI(clay.ID("face-viewport", u32(side)))({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = t.viewport,
		clip = {horizontal = true, vertical = true},
	}) {
		if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
			face_overlay(side)
		}
	}
}

// What shows over a preview: its head's name and state, the marker under
// the pointer, and why it is empty.
@(private = "file")
face_overlay :: proc(side: int) {
	s := &app.face
	t := ui.theme
	file := face_file(side)
	text := ""
	switch {
	case s.opening[side] != nil:
		text = fmt.tprintf("Reading %s…", filepath.base(s.paths[side]))
	case file == nil:
		text = side == FACE_SOURCE ? "Open a head with shapes (Ctrl+O)." : "Open the head to give them to (Ctrl+Shift+O)."
	}
	if text != "" {
		room := max(element_width(clay.ID("face-canvas", u32(side))) - px(24), px(120))
		if clay.UI()({layout = {sizing = {clay.SizingFit({max = min(px(320), room)}), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
			muted(break_long_words(text, .Regular, pxu(SIZE_BODY), room))
		}
		return
	}
	name := filepath.base(s.paths[side])
	if hover := face_marker_hovered(side); hover >= 0 {
		name = domain.FACE_LANDMARK_LABELS[domain.Face_Landmark(hover)]
	} else if s.marker >= 0 && s.marker_side == side {
		name = domain.FACE_LANDMARK_LABELS[domain.Face_Landmark(s.marker)]
	}
	room := max(element_width(clay.ID("face-canvas", u32(side))) - px(88), px(72))
	if clay.UI(clay.ID("face-caption", u32(side)))({
		layout = {sizing = {fit(), fit()}, padding = pad(SPACE_1, SPACE_1), layoutDirection = .TopToBottom},
		floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}, pointerCaptureMode = .Passthrough},
		backgroundColor = t.viewport,
	}) {
		label(side == FACE_SOURCE ? "Source" : "Target", t.text, SIZE_SMALL, .Semibold, .None)
		label(elide(name, .Mono, pxu(SIZE_SMALL), room), t.text_muted, SIZE_SMALL, .Mono, .None)
	}
}

// Markers: a press on one selects it and a drag moves it over the head's
// skin; the release places it by hand.
@(private = "file")
face_marker_input :: proc(side: int, canvas: clay.ElementId, over: bool) {
	s := &app.face
	if ui.pressed && over {
		if hit := face_marker_hovered(side); hit >= 0 {
			s.marker, s.marker_side, s.dragging = hit, side, true
		}
	}
	if s.dragging && s.marker_side == side && ui.down {
		if p, ok := face_preview_pick(side, ui.pointer); ok {
			face_drag_to(side, domain.Face_Landmark(s.marker), p)
		}
	}
	if s.dragging && ui.released {
		s.dragging = false
		if m := s.markers[s.marker_side][domain.Face_Landmark(s.marker)]; m.manual {
			s.stale = true
		}
		windows[.Face].again = true
	}
}

// While dragging, the marker follows the pointer; the fit runs on release.
@(private = "file")
face_drag_to :: proc(side: int, l: domain.Face_Landmark, position: [3]f32) {
	s := &app.face
	s.markers[side][l] = {position = position, found = true, manual = true}
	windows[.Face].again = true
}

@(private = "file")
face_none :: proc() -> bool {
	s := &app.face
	return s.opened[0] == nil && s.opened[1] == nil && s.opening[0] == nil && s.opening[1] == nil
}

@(private = "file")
face_list :: proc(side: int) -> Model_List_Id {
	return side == FACE_SOURCE ? .Face_Source : .Face_Target
}

// What a head was opened by: of a model that is not its mesh file, which the
// window shows.
@(private = "file")
face_shown_path :: proc(side: int) -> string {
	s := &app.face
	return s.opening[side] == nil && s.chosen[side] != "" ? s.chosen[side] : s.paths[side]
}

@(private = "file")
face_pick :: proc(side: int, row: ^domain.Project_Model_Row) {
	if row != nil {
		face_open_file(side, row.path)
		app.face.listed = side == FACE_SOURCE && face_file(FACE_TARGET) == nil ? FACE_TARGET : side
	}
}

// With no head open: the project's for both sides.
@(private = "file")
face_lists :: proc() -> bool {
	if project_directory() == "" || !model_list_any(.Face_Source) && !model_list_any(.Face_Target) {
		return false
	}
	t := ui.theme
	if clay.UI(clay.ID("face-lists"))({
		layout = {sizing = {grow(), grow()}, childGap = 1},
		backgroundColor = t.border,
	}) {
		for side in 0 ..< 2 {
			if clay.UI(clay.ID("face-list", u32(side)))({layout = {sizing = {clay.SizingPercent(0.5), grow()}, layoutDirection = .TopToBottom}, backgroundColor = ui.dragging ? t.selection : t.background}) {
				row, shown := model_list_main(face_list(side), "", true)
				if shown {
					face_pick(side, row)
				} else {
					if clay.UI()({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
						section_label(MODEL_LISTS[face_list(side)].title)
						face_list_head(side)
						muted("None in this project.", SIZE_SMALL)
					}
				}
			}
		}
	}
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = t.surface,
		border = {color = t.border, width = {top = 1}},
	}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			muted("Or drop the head with the shapes here first, then the target.", SIZE_SMALL)
		}
		if button("face-drop-source", "Open source…") {
			dialog_open_file(.Face_Source)
		}
		if button("face-drop-target", "Open target…") {
			dialog_open_file(.Face_Target)
		}
	}
	return true
}

// Over a list: which head it is for, once one is open, and the install's own
// heads with shapes.
face_list_head :: proc(side: int) {
	s := &app.face
	if !face_none() && model_lists[face_list(s.listed)].open {
		at := s.listed
		if segmented("face-listed", {"Source", "Target"}, &at) {
			model_lists[face_list(s.listed)].open = false
			s.listed = at
			model_lists[face_list(at)].open = true
		}
	}
	if side == FACE_SOURCE && app.engine != nil {
		if row() {
			for stock, i in usecases.FACE_STOCK_HEADS {
				if button("face-stock", i == 0 ? "Citizen" : "Human", index = u32(i)) {
					face_open_file(FACE_SOURCE, stock[0])
				}
			}
		}
	}
}

// What another head would lose, for the project's lists: the markers placed
// by hand on it. Those on the other head stay.
face_list_changes :: proc(side: int) -> string {
	return fmt.tprint(app.face.markers[side])
}

face_list_jobs :: proc(side: int) -> domain.Hand_Edits_At {
	return model_list_at(app.face.opened[side], app.face.writing, app.face.written)
}

@(private = "file")
face_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("face-drop"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.viewport,
	}) {
		heading("Transfer expressions and visemes")
		muted("Drop the source head first, then the target.", SIZE_SMALL)
		if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_2)}}) {
			if button("face-drop-source", "Open source…") {
				dialog_open_file(.Face_Source)
			}
			if button("face-drop-target", "Open target…") {
				dialog_open_file(.Face_Target)
			}
		}
	}
}

// What the last write did, or why it failed.
@(private = "file")
face_result_banner :: proc() {
	s := &app.face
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
					if button("face-result-copy", "Copy details") {
						copy_text(job.error)
					}
					if button("face-result-dismiss", "Dismiss") {
						job_drop(&s.written)
					}
				}
			}
		}
		return
	}
	written := job.face.written
	if banner(.Success) {
		glyph(.Success)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			body(fmt.tprintf("Wrote %s with its shapes and visemes", filepath.base(written.vmdl)))
			label(elide(written.vmdl, .Mono, pxu(SIZE_SMALL), max(px(120), element_width(clay.ID("face-main")) - px(64)), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
			if beside := len(written.files) - 1; beside > 0 {
				muted(fmt.tprintf("and %s beside it: its mesh, materials and textures", presenters.plural(beside, "file", "files")), SIZE_SMALL)
			}
			if job.face.markers != "" {
				label(elide(job.face.markers, .Mono, pxu(SIZE_SMALL), max(px(120), element_width(clay.ID("face-main")) - px(64)), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			if row() {
				if button("face-result-show", show_in_file_manager_label()) {
					open_path(filepath.dir(written.vmdl))
				}
				if button("face-result-copy-path", "Copy path") {
					copy_text(written.vmdl)
				}
				if button("face-result-dismiss", "Dismiss") {
					job_drop(&s.written)
				}
			}
		}
	}
}

// Every shape with a slider that poses both heads, how far it moves the
// target and what is wrong with it.
@(private = "file")
face_shapes_panel :: proc(docked: bool) {
	s := &app.face
	t := ui.theme
	result := face_result()
	if result == nil {
		return
	}
	if row() {
		if docked {
			section_label("Shapes")
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("face-shapes-reset", "All to rest", size = SIZE_SMALL) {
			for &w in s.weights {
				w = 0
			}
			face_preview_pose()
		}
	}
	list := clay.ID("face-shape-list")
	if field("face-filter", &s.filter, "Filter shapes", path = true) {
		if data := clay.GetScrollContainerData(list); data.found {
			data.scrollPosition.y = 0
		}
	}
	shapes := result.transfer.shapes
	indices, count, changed := mesh_list_keys(list, shapes, &s.filter, &s.selected)
	if changed {
		s.reveal = true
	}
	if s.reveal && s.selected >= 0 {
		s.reveal = !mesh_reveal(list, clay.ID("face-shape-row", u32(s.selected)))
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), docked ? grow() : fixed(168)}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if count == 0 {
			muted("No matching shapes", SIZE_SMALL)
		}
		for n in 0 ..< count {
			i := indices == nil ? n : indices[n]
			sh := &shapes[i]
			id := clay.ID("face-shape-row", u32(i))
			weight := fmt.tprintf("face-weight-%d", i)
			if clicked(id) && !hovered(clay.ID(weight)) {
				focus_on(list)
				s.selected = i
			}
			if clay.UI(id)(mesh_row(id, s.selected == i)) {
				if clay.UI()({layout = {sizing = {fixed(116), fit()}}}) {
					label(elide(sh.name, .Mono, pxu(SIZE_SMALL), px(116)), t.text, SIZE_SMALL, .Mono, .None)
				}
				if clay.UI()({layout = {sizing = {fixed(16), fit()}}}) {
					if domain.face_quality_alarming(sh.quality) {
						glyph(.Warning, SIZE_SMALL)
					}
				}
				if v, moved := slider(weight, s.weights[i]); moved {
					s.weights[i] = v
					s.selected = i
					face_preview_pose()
				}
			}
			if hovered(id) && !ui.down {
				tooltip(fmt.tprintf("%s · %.0f%%", sh.name, s.weights[i] * 100))
			}
		}
	}
	if s.selected >= 0 && s.selected < len(shapes) {
		sh := &shapes[s.selected]
		target := face_file(FACE_TARGET)
		words := domain.face_quality_words(sh.quality, context.temp_allocator)
		label(break_long_words(sh.name, .Mono, pxu(SIZE_SMALL), px(212)), t.text, SIZE_SMALL, .Mono)
		if row() {
			muted("Max. movement", SIZE_SMALL)
			label(presenters.lod_length_text(sh.largest, target != nil ? target.unit_meters : 0), t.text, SIZE_SMALL, .Mono, .None)
		}
		if words != "" {
			muted(words, SIZE_SMALL)
		}
	} else {
		muted("Drag a slider to pose both heads.", SIZE_SMALL)
	}
}

@(private = "file")
face_side :: proc(docked: bool) {
	s := &app.face
	if clay.UI(clay.ID("face-side"))(mesh_dock()) {
		fitted := face_result() != nil
		if fitted && !docked && disclosure("face-shapes-section", "Shapes", &s.closed.shapes) {
			face_shapes_panel(false)
		}
		if disclosure("face-source-section", "Source", &s.closed.heads[FACE_SOURCE]) {
			face_head_panel(FACE_SOURCE)
		}
		if disclosure("face-target-section", "Target", &s.closed.heads[FACE_TARGET]) {
			face_head_panel(FACE_TARGET)
		}
		if disclosure("face-output-section", "Output", &s.closed.output) {
			face_output_panel()
		}
		if fitted {
			if disclosure("face-parts-section", "Preview visibility", &s.closed.parts) {
				face_parts_panel()
			}
			if disclosure("face-warnings-section", "Warnings", &s.closed.warnings) {
				face_warnings_panel()
			}
			if disclosure("face-markers-section", "Markers", &s.closed.markers) {
				face_markers_panel()
			}
		}
	}
}

// What covers the face (glasses, hair, headphones), to leave out of a
// preview so the eyes and the mouth can be seen.
@(private = "file")
face_parts_panel :: proc() {
	t := ui.theme
	if column(SPACE_2) {
		result := face_result()
		index: u32 = 0
		for side in 0 ..< 2 {
			head := side == FACE_SOURCE ? &result.transfer.source : &result.transfer.target
			for c, i in head.components {
				if !face_part_listed(c) {
					continue
				}
				key := face_part_key(i)
				shown := !face_part_hidden(side, key)
				if row(SPACE_2) {
					if toggle("face-part-shown", &shown, index = index) {
						face_part_hide(side, key, !shown)
					}
					label(fmt.tprintf("%s · %s", side == FACE_SOURCE ? "Source" : "Target", face_part_label(head, c)), t.text, SIZE_SMALL)
				}
				index += 1
			}
		}
		if index == 0 {
			muted("No accessories covering the face.", SIZE_SMALL)
		} else {
			muted("Hidden parts stay in the model.", SIZE_SMALL)
		}
	}
}

face_part_key :: proc(component: int) -> string {
	return fmt.tprintf("%d", component)
}

// A part in words: its mesh and material, its size and where it sits.
face_part_label :: proc(head: ^domain.Face_Head, c: domain.Face_Component) -> string {
	width := head.high.x - head.low.x
	eye_y := (head.eye_centers[0].y + head.eye_centers[1].y) * 0.5
	eye_z := max(head.eye_centers[0].z, head.eye_centers[1].z)
	radius := max(head.eye_radii[0], head.eye_radii[1], head.height * 0.02)
	wide := c.high.x - c.low.x
	place: string
	switch {
	case abs(c.center.y - eye_y) < radius * 1.2 && c.center.z > eye_z && wide < width * 0.6:
		place = "in front of the eyes"
	case wide > width * 0.9:
		place = "around the head"
	case c.center.y > eye_y:
		place = "above the eyes"
	case:
		place = "below the eyes"
	}
	name := c.name == "" ? "mesh" : c.name
	return fmt.tprintf("%s (%s), %d triangles, %s", name, c.material, c.triangles, place)
}

// The parts the preview offers to hide: those laid over the face (not the
// skin, eyes or teeth) big enough to cover it, not lashes or small cards.
face_part_listed :: proc(c: domain.Face_Component) -> bool {
	return c.part == .Attached && c.triangles >= 100
}

face_part_hidden :: proc(side: int, key: string) -> bool {
	return app.face.hidden[side][key]
}

face_part_hide :: proc(side: int, key: string, hide: bool) {
	face_preview_invalidate(side)
	s := &app.face
	if s.hidden[side] == nil {
		s.hidden[side] = make(map[string]bool, allocator = ui.ctx.allocator)
	}
	if hide {
		if key not_in s.hidden[side] {
			s.hidden[side][strings.clone(key, ui.ctx.allocator)] = true
		}
	} else if key in s.hidden[side] {
		k, _ := delete_key(&s.hidden[side], key)
		delete(k, ui.ctx.allocator)
	}
	windows[.Face].again = true
}

@(private = "file")
face_head_panel :: proc(side: int) {
	s := &app.face
	t := ui.theme
	source := side == FACE_SOURCE
	if column(SPACE_2) {
		if s.paths[side] == "" {
			muted(source ? "Ctrl+O · A head with blend shapes, morphs or expressions. FBX, glTF, GLB, VRM, DMX or VMDL." : "Ctrl+Shift+O · The mesh to receive the shapes. FBX, glTF, GLB, VRM, DMX, OBJ, or a VMDL made of one of them.", SIZE_SMALL)
			return
		}
		path_line(source ? "face-path-source" : "face-path-target", s.paths[side], t.text)
		if s.opening[side] != nil {
			progress_bar(-1)
			return
		}
		file := face_file(side)
		if file == nil {
			return
		}
		rows := make([dynamic][]string, context.temp_allocator)
		append(&rows, []string{"Triangles", fmt.tprintf("%d", file.triangles)})
		if source {
			names := make([]string, len(file.shapes), context.temp_allocator)
			for sh, i in file.shapes {
				names[i] = sh.name
			}
			convention := domain.face_convention(names, len(file.frames) > 0)
			append(&rows, []string{"Shapes", fmt.tprintf("%d, named as %s", len(file.shapes), domain.FACE_CONVENTION_NAMES[convention])})
		}
		if result := face_result(); result != nil {
			head := source ? &result.transfer.source : &result.transfer.target
			notes := source ? result.transfer.source_notes : result.transfer.target_notes
			append(&rows, []string{"Looks", domain.FACE_FRONT_NAMES[head.front]})
			append(&rows, []string{"Markers", fmt.tprintf("eyes from %s, mouth from %s", notes.eyes, notes.mouth)})
		}
		append(&rows, []string{"Read in", fmt.tprintf("%.2f s", file.seconds)})
		key_values(rows[:], mono_values = false, label_width = 80)
	}
}

// What is wrong, shape by shape and with the fit, in the CLI's words.
@(private = "file")
face_warnings_panel :: proc() {
	t := ui.theme
	if column(SPACE_2) {
		result := face_result()
		tr := &result.transfer
		count := 0
		warn :: proc(text: string) {
			t := ui.theme
			if row(SPACE_2) {
				glyph(.Warning, SIZE_SMALL)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(text, t.text, SIZE_SMALL)
				}
			}
		}
		if tr.unmatched > 0.1 {
			warn(fmt.tprintf("%.0f%% of the target's face has no source triangle over it: it holds still. Check the markers.", tr.unmatched * 100))
			count += 1
		}
		missing := make([dynamic]string, context.temp_allocator)
		for m, l in tr.target_markers {
			if !m.found {
				append(&missing, domain.FACE_LANDMARK_NAMES[l])
			}
		}
		if len(missing) > 0 {
			warn(fmt.tprintf("Not found on the target: %s. Place them by hand where the face has them.", strings.join(missing[:], ", ", context.temp_allocator)))
			count += 1
		}
		for side in 0 ..< 2 {
			head := side == 0 ? &tr.source : &tr.target
			if head.eye_radii[0] > 0 && !head.eye_round[0] && side == 1 {
				warn("The target's eyes are flat or painted: blinks squash them, as it has no lids to close.")
				count += 1
			}
		}
		for sh in tr.shapes {
			if domain.face_quality_alarming(sh.quality) {
				warn(fmt.tprintf("%s: %s", sh.name, domain.face_quality_words(sh.quality, context.temp_allocator)))
				count += 1
			}
		}
		if len(result.visemes) == 0 {
			warn("No visemes: the source's shapes follow no naming toolgun knows (ARKit, VRM, Oculus visemes, the Citizen's).")
			count += 1
		}
		if count == 0 {
			if row(SPACE_2) {
				glyph(.Success, SIZE_SMALL)
				label("No problems found", t.text, SIZE_SMALL)
			}
		}
	}
}

@(private = "file")
face_markers_panel :: proc() {
	s := &app.face
	t := ui.theme
	if column(SPACE_2) {
		if face_moved_markers() && link("face-markers-reset", "Restore detected markers", size = SIZE_SMALL) {
			s.markers = {}
			s.stale = true
		}
		muted("Drag a marker on either head to refit. Esc deselects.", SIZE_SMALL)
		source, ok_s := face_markers_of(FACE_SOURCE)
		target, ok_t := face_markers_of(FACE_TARGET)
		if !ok_s || !ok_t {
			return
		}
		list := clay.ID("face-marker-list")
		_, _ = list_keys(list, &s.marker, len(source))
		if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_1, SPACE_1), childGap = pxu(SPACE_1)}}) {
				column_head("Marker", 0)
				column_head("Source", 52)
				column_head("Target", 52)
			}
			state :: proc(m: domain.Face_Marker) -> string {
				return !m.found ? "Missing" : m.manual ? "Manual" : "Auto"
			}
			for l in domain.Face_Landmark {
				i := int(l)
				id := clay.ID("face-marker-row", u32(i))
				if clicked(id) {
					focus_on(list)
					s.marker = i
				}
				if clay.UI(id)(mesh_row(id, s.marker == i)) {
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(domain.FACE_LANDMARK_LABELS[l], t.text, SIZE_SMALL, wrap = .None)
					}
					if clay.UI()({layout = {sizing = {fixed(52), fit()}}}) {
						label(state(source[l]), source[l].found ? t.text_muted : t.text, SIZE_SMALL, wrap = .None)
					}
					if clay.UI()({layout = {sizing = {fixed(52), fit()}}}) {
						label(state(target[l]), target[l].found ? t.text_muted : t.text, SIZE_SMALL, wrap = .None)
					}
				}
			}
		}
		if face_moved_markers() {
			muted("Markers moved by hand are saved beside the new model, and the command line reads them back.", SIZE_SMALL)
		}
	}
}

@(private = "file")
face_output_panel :: proc() {
	s := &app.face
	t := ui.theme
	if column(SPACE_2) {
		label("New model", t.text_muted, SIZE_SMALL, wrap = .None)
		if row() {
			_ = field("face-output", &s.output, "head_face.vmdl", path = true)
			if button("face-output-choose", "Choose…") {
				dialog_save_file(.Face_Output)
			}
		}
		muted("Writes the target with morphs and lip-sync visemes. Existing files are never overwritten.", SIZE_SMALL)
	}
}
