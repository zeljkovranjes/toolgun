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
	filter:      Field,
	reveal:      bool,
	mass_bone:   Field,
	body_mass:   Field,
	closed:      struct {
		model, fit, bodies, body, output: bool,
	},
	output_mode: Ragdoll_Output_Mode,
	output:      Field,
	// The output as Toolgun filled it in, and the file it was for.
	filled:      string,
	output_for:  string,
	// The last project taken in (project_follow).
	seen:        int,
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
	context.allocator = windows[.Ragdoll].ctx.allocator
	s.camera = CAMERA_DEFAULT
	s.show = {.Mesh, .Shapes, .Joints}
	field_set(&s.density, RAGDOLL_DENSITY_TEXT)
	field_set(&s.percentile, "70")
}

ragdoll_window_closed :: proc() {
	s := &app.ragdoll
	ragdoll_preview_free()
	virtual.arena_destroy(&s.view.arena)
	virtual.arena_destroy(&s.arena)
	job_drop(&s.opening)
	job_drop(&s.opened)
	job_drop(&s.writing)
	job_drop(&s.written)
	s^ = {}
}

ragdoll_busy :: proc() -> bool {
	s := &app.ragdoll
	return jobs_busy(s.opening, s.writing) || ragdoll_shot_pending()
}

// The model shown, once read.
ragdoll_session :: proc() -> ^usecases.Ragdoll_Session {
	s := &app.ragdoll
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.ragdoll.session
}

@(private = "file")
RAGDOLL_READS := [?]string{".vmdl", ".fbx", ".glb", ".gltf", ".vrm", ".dmx"}

ragdoll_open_file :: proc(path: string) {
	s := &app.ragdoll
	lower := strings.to_lower(path, context.temp_allocator)
	known := false
	for e in RAGDOLL_READS {
		known ||= strings.has_suffix(lower, e)
	}
	if !known {
		s.fit_error = fmt.aprintf("%s is not a model this tool reads: choose a .vmdl, .fbx, .glb, .gltf or .dmx.", filepath.base(path), allocator = ui.ctx.allocator)
		return
	}
	if model_open_waits(.Ragdoll, path, s.opened != nil ? s.opened.path : "", ragdoll_open_file) {
		return
	}
	ragdoll_read(path)
}

// again: the model shown is read once more, and keeps the bodies changed.
@(private = "file")
ragdoll_read :: proc(path: string, again := false) {
	s := &app.ragdoll
	job := job_new(.Ragdoll_Open)
	job.path = job_text(job, path)
	job.again = again && (s.opening == nil || s.opening.again)
	job_drop(&s.opening)
	s.path = strings.clone(path, ui.ctx.allocator)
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
			ragdoll_read(s.path, again = true)
		}
	}
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			again := job_again(s.opening, s.opened)
			s.view_of = nil
			job_drop(&s.opened)
			s.opened, s.opening = s.opening, nil
			s.ragdoll, s.fitted = {}, false
			s.stale = true
			job_drop(&s.written)
			project_fill(&s.output, &s.filled, ragdoll_default_output(s.path), anew = s.output_for != s.path)
			s.output_for = s.path
			if !again {
				clear(&s.edits)
				field_set(&s.filter, "")
				field_set(&s.mass_bone, "")
				s.selected = -1
				s.output_mode = s.opened.ragdoll.session.source.kind == .VMDL ? .Into_Model : .New_Model
			}
			project_model_opened(s.path, bones = true)
		} else {
			project_model_failed(s.path)
			s.fit_error = strings.clone(s.opening.error, ui.ctx.allocator)
			if s.opened != nil {
				s.path = strings.clone(s.opened.path, ui.ctx.allocator)
				s.reference = s.opened.ragdoll.reference
			}
			job_drop(&s.opening)
		}
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.written)
		s.written, s.writing = s.writing, nil
		if s.written.ok {
			project_model_wrote(s.written.ragdoll.result.model_file, bones = true)
		}
	}
	ragdoll_follow()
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

// A new model's default path, named after the file. One of an s&box model
// pulls that in, so it stays in its project.
@(private = "file")
ragdoll_default_output :: proc(path: string) -> string {
	name := fmt.tprintf("%s_ragdoll", strings.to_lower(filepath.stem(path), context.temp_allocator))
	return project_output(path, name, ".vmdl", beside = ragdoll_session().source.kind == .VMDL)
}

// Another project was opened in Toolgun.
@(private = "file")
ragdoll_follow :: proc() {
	s := &app.ragdoll
	if ragdoll_busy() || !project_model_ready() {
		return
	}
	if _, changed := project_follow(&s.seen); !changed {
		return
	}
	if ragdoll_session() != nil {
		project_fill(&s.output, &s.filled, ragdoll_default_output(s.path))
	} else if model := project_model(RAGDOLL_READS[:], bones = true); model != "" {
		ragdoll_open_file(model)
	}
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
		if !ok || !(v >= 1 && v <= 20000) {
			return options, fmt.tprintf("Density %s is not a number from 1 to 20000.", text)
		}
		options.density = v
	}
	if text := strings.trim_space(field_text(&s.mass)); text != "" {
		v, ok := strconv.parse_f32(text)
		if !ok || !(v >= 0.01 && v <= 100000) {
			return options, fmt.tprintf("Total mass %s is not a number from 0.01 to 100000.", text)
		}
		options.total_mass = v
	}
	if text := strings.trim_space(field_text(&s.percentile)); text != "" {
		v, ok := strconv.parse_f32(text)
		if !ok || !(v >= 50 && v <= 100) {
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

// What another model would lose, for the project's list: the bodies changed
// by hand.
ragdoll_list_changes :: proc() -> string {
	return presenters.ragdoll_command({edits = app.ragdoll.edits[:]})
}

ragdoll_list_jobs :: proc() -> domain.Hand_Edits_At {
	return model_list_at(app.ragdoll.opened, app.ragdoll.writing, app.ragdoll.written)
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
	}
	if _, problem := ragdoll_options(); problem != "" {
		return problem
	}
	if s.stale {
		return "Fitting the ragdoll…"
	}
	if !s.fitted {
		return s.fit_error != "" ? s.fit_error : "No ragdoll fitted."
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
	if usecases.ragdoll_read_swayed(app.services, ragdoll_session(), job_allocator(s.opened)) {
		ragdoll_refit()
		if ragdoll_blocked() != "" {
			return
		}
	}
	job := job_new(.Ragdoll_Write)
	allocator := job_allocator(job)
	job.engine = app.engine
	r := s.ragdoll
	r.bodies = clone_slice(r.bodies, allocator)
	r.joints = clone_slice(r.joints, allocator)
	r.hitboxes = clone_slice(r.hitboxes, allocator)
	// Hitbox names, unlike bone names, live in the refit arena.
	for &h in r.hitboxes {
		h.name = job_text(job, h.name)
	}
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

// Mesh outliners scroll their lists independently of the filter. The
// inspector scrolls all its sections together.
mesh_dock :: proc(left := false, scroll := true) -> clay.ElementDeclaration {
	t := ui.theme
	d := clay.ElementDeclaration {
		layout = {sizing = {fixed(left ? 240 : 280), grow()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border},
	}
	if left {
		d.border.width.right = 1
	} else {
		d.border.width.left = 1
	}
	if scroll {
		d.clip = {vertical = true, childOffset = clay.GetScrollOffset()}
	}
	return d
}

mesh_strip :: proc(bottom := false) -> clay.ElementDeclaration {
	t := ui.theme
	d := clay.ElementDeclaration {
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = t.surface,
		border = {color = t.border},
	}
	if !bottom {
		d.border.width.bottom = 1
	}
	return d
}

mesh_row :: proc(id: clay.ElementId, selected: bool) -> clay.ElementDeclaration {
	d := list_row(id, selected)
	d.layout.padding = pad(SPACE_1, 0)
	d.layout.childGap = pxu(SPACE_1)
	d.layout.sizing.height = fixed(ROW_HEIGHT)
	if selected {
		d.border = {color = ui.theme.accent, width = {left = 1}}
	}
	return d
}

// Keyboard navigation follows the matches; the preview and edits always
// address the original item. Most frames need no index translation.
mesh_list_keys :: proc(list: clay.ElementId, items: []$T, filter: ^Field, selected: ^int) -> (indices: []int, count: int, changed: bool) {
	needle := strings.trim_space(field_text(filter))
	if needle == "" {
		_, changed = list_keys(list, selected, len(items))
		return nil, len(items), changed
	}
	needle = strings.to_lower(needle, context.temp_allocator)
	indices = make([]int, len(items), context.temp_allocator)
	at := -1
	for &item, i in items {
		if strings.contains(strings.to_lower(item.name, context.temp_allocator), needle) {
			if selected^ == i {
				at = count
			}
			indices[count] = i
			count += 1
		}
	}
	_, changed = list_keys(list, &at, count)
	if changed {
		selected^ = indices[at]
	}
	return
}

mesh_reveal :: proc(list, id: clay.ElementId) -> bool {
	box := clay.GetElementData(list)
	item := clay.GetElementData(id)
	data := clay.GetScrollContainerData(list)
	if !data.found || !box.found || !item.found {
		return false
	}
	top := item.boundingBox.y - box.boundingBox.y
	if top < 0 || top + item.boundingBox.height > box.boundingBox.height {
		data.scrollPosition.y -= top - box.boundingBox.height * 0.3
		ui.again = true
	}
	return true
}

// Keep the command fields as the source of truth. Invalid imported values
// need a plain text editor until they are back in range.
mesh_number :: proc(id, name: string, f: ^Field, fallback, step, low, high: f32) -> bool {
	text := strings.trim_space(field_text(f))
	v, ok := strconv.parse_f32(text)
	invalid := text != "" && (!ok || v < low || v > high)
	if invalid {
		if row() {
			label(name, ui.theme.text_muted, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			return field(id, f, fmt.tprintf("%g", fallback), invalid = invalid, width = 104)
		}
		return false
	}
	if text == "" {
		v = fallback
	}
	if scrub(id, name, &v, step, low, high) {
		field_set(f, step >= 1 ? fmt.tprintf("%.0f", v) : fmt.tprintf("%g", v))
		return true
	}
	return false
}

ragdoll_frame :: proc() {
	ragdoll_poll()
	ragdoll_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		ragdoll_open_file(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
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
			s := &app.ragdoll
			docked := s.fitted && workspace_width() >= 944
			if row, shown := model_list_dock(.Ragdoll, s.path, s.opened == nil && s.opening == nil); shown {
				docked = false
				if row != nil {
					ragdoll_open_file(row.path)
				}
			}
			if docked {
				work_tree_toggle()
				if !ui.hide_tree {
					if clay.UI(clay.ID("ragdoll-tree"))(mesh_dock(true, false)) {
						ragdoll_bodies_panel(true)
					}
				}
			}
			ragdoll_main()
			ragdoll_side(docked)
		}
	}
}

@(private = "file")
ragdoll_summary :: proc() -> string {
	s := &app.ragdoll
	if !s.fitted {
		return ""
	}
	r := &s.ragdoll
	return fmt.tprintf("%d bodies · %d joints · %d hitboxes · %.1f kg", len(r.bodies), len(r.joints), len(r.hitboxes), r.total_mass)
}

@(private = "file")
ragdoll_header :: proc() {
	s := &app.ragdoll
	blocked := ragdoll_blocked()
	busy := s.writing != nil
	if workbar(s.path) {
		if button("ragdoll-open", "Open…") {
			dialog_open_file(.Ragdoll_Model)
		}
		model_list_button(.Ragdoll)
		if button("ragdoll-write", busy ? "Writing…" : "Write ragdoll", .Primary, enabled = blocked == "" && !busy) {
			ragdoll_write_start()
		}
		if hovered(clay.ID("ragdoll-write")) {
			tooltip(blocked != "" ? blocked : "Write ragdoll · Ctrl+Enter", .Regular)
		}
	}
	work_status(busy ? "Writing ragdoll…" : blocked, ragdoll_summary())
	work_command(ragdoll_command())
}

@(private = "file")
ragdoll_main :: proc() {
	s := &app.ragdoll
	t := ui.theme
	if clay.UI(clay.ID("ragdoll-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.viewport}) {
		ragdoll_result()
		if s.fit_error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("ragdoll-fit-error", s.fit_error)
			}
		}
		if s.opened == nil && s.opening == nil {
			if row, shown := model_list_main(.Ragdoll, s.path, true); !shown {
				ragdoll_empty()
			} else if row != nil {
				ragdoll_open_file(row.path)
			}
			return
		}
		if row, shown := model_list_main(.Ragdoll, s.path, false); shown {
			if row != nil {
				ragdoll_open_file(row.path)
			}
			return
		}
		wide := element_width(clay.ID("ragdoll-main")) >= px(592)
		if clay.UI()(mesh_strip()) {
			angle := int(s.camera.angle)
			if segmented("ragdoll-angle", PREVIEW_ANGLES[:], &angle) {
				s.camera.angle = View_Angle(angle)
			}
			if wide {
				ragdoll_layers()
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("ragdoll-reset-view", "Reset view", size = SIZE_SMALL) {
				keep := s.camera
				s.camera = CAMERA_DEFAULT
				s.camera.show_mesh, s.camera.show_bones = keep.show_mesh, keep.show_bones
			}
		}
		if !wide {
			if clay.UI()(mesh_strip()) {
				ragdoll_layers()
			}
		}
		canvas := clay.ID("ragdoll-canvas")
		ragdoll_preview_input(canvas)
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Ragdoll_Draw{}
		if clay.UI(clay.ID("ragdoll-viewport"))({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				ragdoll_overlay()
			}
		}
		// The test pose: every joint bent to a share of its limits.
		if clay.UI()(mesh_strip(true)) {
			label("Test pose", t.text, SIZE_SMALL, .Semibold, .None)
			value := (s.pose + 1) / 2
			if v, changed := slider("ragdoll-pose", value); changed {
				s.pose = math.round((v * 2 - 1) * 20) / 20
			}
			if clay.UI()({layout = {sizing = {fixed(wide ? 144 : 52), fit()}}}) {
				label(wide ? ragdoll_pose_text(s.pose) : fmt.tprintf("%.0f%%", s.pose * 100), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			if link("ragdoll-pose-rest", "Rest", size = SIZE_SMALL) {
				s.pose = 0
			}
		}
	}
}

@(private = "file")
ragdoll_layers :: proc() {
	s := &app.ragdoll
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
		label(name, ui.theme.text, SIZE_SMALL, wrap = .None)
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
			backgroundColor = t.viewport,
		}) {
			info := fmt.tprintf("%s · %s · %s", b.name, presenters.ragdoll_shape_name(b.shape), presenters.ragdoll_size_text(b))
			label(elide(info, .Mono, pxu(SIZE_SMALL), max(px(96), element_width(clay.ID("ragdoll-canvas")) - px(88))), t.text, SIZE_SMALL, .Mono, .None)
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
				if s.selected >= 0 {
					s.reveal = true
					s.closed.body = false
					field_set(&s.filter, "")
				}
			}
		}
		s.camera.dragging, s.camera.moved = false, false
	}
}

@(private = "file")
ragdoll_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("ragdoll-drop"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.viewport,
	}) {
		heading("Drop a rigged model")
		muted("Skinned VMDL, FBX, glTF, GLB, VRM or DMX", SIZE_SMALL)
		if button("ragdoll-drop-open", "Open model…") {
			dialog_open_file(.Ragdoll_Model)
		}
		muted("Ctrl+O", SIZE_SMALL)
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
			// A new model's meshes, clips and textures lie in a folder of its own.
			inside := 0
			for f in result.files {
				if filepath.dir(f.path) != filepath.dir(result.model_file) {
					inside += 1
					continue
				}
				label(elide(f.path, .Mono, pxu(SIZE_SMALL), max(px(120), element_width(clay.ID("ragdoll-main")) - px(64)), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			if inside > 0 {
				muted(fmt.tprintf("and %s beside it: its mesh, clips, materials and textures", presenters.plural(inside, "file", "files")), SIZE_SMALL)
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
ragdoll_side :: proc(docked: bool) {
	s := &app.ragdoll
	if clay.UI(clay.ID("ragdoll-side"))(mesh_dock()) {
		if s.fitted && s.selected >= 0 && s.selected < len(s.ragdoll.bodies) {
			if disclosure("ragdoll-body-section", "Selected body", &s.closed.body) {
				ragdoll_body_editor(s.selected)
			}
		}
		if s.fitted && !docked && disclosure("ragdoll-bodies-section", "Bodies", &s.closed.bodies) {
			ragdoll_bodies_panel(false)
		}
		if disclosure("ragdoll-fit-section", "Fit", &s.closed.fit) {
			ragdoll_fit_panel()
		}
		if disclosure("ragdoll-output-section", "Output", &s.closed.output) {
			ragdoll_output_panel()
		}
		if s.path != "" && disclosure("ragdoll-model-section", "Model", &s.closed.model) {
			ragdoll_model_panel()
		}
	}
}

@(private = "file")
ragdoll_model_panel :: proc() {
	s := &app.ragdoll
	t := ui.theme
	if column(SPACE_2) {
		path_line("ragdoll-path", s.path, t.text)
		if s.opening != nil {
			progress_bar(-1)
			return
		}
		session := ragdoll_session()
		if session == nil {
			return
		}
		limits := session.reference.source != "" ? filepath.base(session.reference.source) : "Human (built-in)"
		key_values({{"Bones", fmt.tprintf("%d", len(session.source.skeleton.bones))}, {"Limits from", limits}}, mono_values = false, label_width = 76)
		if s.fitted {
			key_values({
				{"Fit", presenters.ragdoll_mode_text(s.ragdoll, session.preset)},
				{"Coverage", fmt.tprintf("%.0f%% of skin", s.ragdoll.coverage * 100)},
				{"Fitted in", fmt.tprintf("%.0f ms", s.fit_ms)},
			}, mono_values = false, label_width = 76)
		}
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
	if column(SPACE_2) {
		if row() {
			label("Bodies", t.text, SIZE_SMALL, .Semibold, .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("ragdoll-defaults", "Defaults", size = SIZE_SMALL) {
				s.mode, s.capsules, s.hitboxes = .Auto, false, true
				clear(&s.edits)
				field_set(&s.mass_bone, "")
				field_set(&s.density, RAGDOLL_DENSITY_TEXT)
				field_set(&s.mass, "")
				field_set(&s.percentile, "70")
				s.stale = true
			}
		}
		if column(SPACE_1) {
			mode := int(s.mode)
			if segmented("ragdoll-mode", RAGDOLL_MODES[:], &mode) {
				s.mode = domain.Ragdoll_Mode(mode)
				// Chain and role fits do not have the same bodies.
				clear(&s.edits)
				field_set(&s.mass_bone, "")
				s.selected = -1
				s.stale = true
			}
			muted("Humanoid fits by role. Chains fits each skinned bone separately.", SIZE_SMALL)
		}
		if column(SPACE_1) {
			label("Joint limits from", t.text, SIZE_SMALL, .Semibold, .None)
			reference := int(s.reference)
			if segmented("ragdoll-reference", RAGDOLL_REFERENCES[:], &reference) {
				s.reference = usecases.Ragdoll_Reference_Choice(reference)
				if s.path != "" {
					ragdoll_read(s.path, again = true)
				}
			}
		}
		if mesh_number("ragdoll-density", "Density (kg/m³)", &s.density, domain.RAGDOLL_DENSITY, 5, 1, 20000) {
			s.stale = true
		}
		if row() {
			label("Total mass (kg)", t.text_muted, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if field("ragdoll-mass", &s.mass, "By density", width = 104) {
				s.stale = true
			}
		}
		if mesh_number("ragdoll-percentile", "Skin inside each shape (%)", &s.percentile, 70, 1, 50, 100) {
			s.stale = true
		}
		muted("Leave mass blank to use density. The Human uses 900 kg/m³.", SIZE_SMALL)
		if _, problem := ragdoll_options(); problem != "" {
			if row(SPACE_2) {
				glyph(.Error, SIZE_SMALL)
				label(problem, t.text, SIZE_SMALL)
			}
		}
		if row() {
			label("Capsules only", t.text, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if toggle("ragdoll-capsules", &s.capsules) {
				s.stale = true
			}
		}
		if row() {
			label("Hitboxes with Human tags", t.text, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if toggle("ragdoll-hitboxes", &s.hitboxes) {
				s.stale = true
			}
		}
	}
}

@(private = "file")
ragdoll_bodies_panel :: proc(docked: bool) {
	s := &app.ragdoll
	t := ui.theme
	r := &s.ragdoll
	if docked {
		if row() {
			section_label("Bodies")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			label(fmt.tprintf("%.1f kg", r.total_mass), t.text_muted, SIZE_SMALL, .Mono, .None)
		}
	}
	list := clay.ID("ragdoll-bodies")
	if field("ragdoll-filter", &s.filter, "Filter by bone", path = true) {
		if data := clay.GetScrollContainerData(list); data.found {
			data.scrollPosition.y = 0
		}
	}
	indices, count, changed := mesh_list_keys(list, r.bodies[:], &s.filter, &s.selected)
	if changed {
		s.reveal = true
		s.closed.body = false
	}
	if s.reveal && s.selected >= 0 {
		s.reveal = !mesh_reveal(list, clay.ID("ragdoll-body", u32(s.selected)))
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), docked ? grow() : fixed(144)}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if count == 0 {
			muted("No matching bones", SIZE_SMALL)
		}
		for n in 0 ..< count {
			i := indices == nil ? n : indices[n]
			b := &r.bodies[i]
			id := clay.ID("ragdoll-body", u32(i))
			if clicked(id) {
				focus_on(list)
				s.selected = s.selected == i ? -1 : i
				s.closed.body = false
			}
			if clay.UI(id)(mesh_row(id, s.selected == i)) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(elide(b.name, .Mono, pxu(SIZE_SMALL), px(104)), t.text, SIZE_SMALL, .Mono, .None)
				}
				label(presenters.ragdoll_shape_name(b.shape), t.text_muted, SIZE_SMALL, wrap = .None)
				if clay.UI()({layout = {sizing = {fixed(60), fit()}, childAlignment = {x = .Right}}}) {
					label(fmt.tprintf("%.1f kg", b.mass), t.text_muted, SIZE_SMALL, .Mono, .None)
				}
			}
			if hovered(id) {
				tooltip(fmt.tprintf("%s · %s", b.name, presenters.ragdoll_size_text(b^)))
			}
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
		label(break_long_words(b.name, .Mono, pxu(SIZE_SMALL), px(252)), t.text, SIZE_SMALL, .Mono)
		muted(fmt.tprintf("%s · %s", presenters.ragdoll_shape_name(b.shape), presenters.ragdoll_size_text(b)), SIZE_SMALL)
		changed := false
		adjust :: proc(id, name: string, value: ^f32, fallback, step, low, high: f32) -> bool {
			shown := value^ > 0 ? value^ : fallback
			if scrub(id, name, &shown, step, low, high) {
				value^ = shown
				return true
			}
			return false
		}
		changed |= adjust("ragdoll-radius", "Radius ×", &edit.radius_scale, 1, 0.01, 0.5, 1.5)
		changed |= adjust("ragdoll-length", "Length ×", &edit.length_scale, 1, 0.01, 0.5, 1.5)
		if joint >= 0 {
			j := s.ragdoll.joints[joint]
			switch j.kind {
			case .Cone:
				changed |= adjust("ragdoll-swing", "Swing (°)", &edit.swing, j.swing, 1, 1, 120)
				changed |= adjust("ragdoll-twist", "Twist (°)", &edit.twist, j.twist_max, 1, 1, 120)
			case .Hinge:
				changed |= adjust("ragdoll-flex", "Flexion (°)", &edit.flex_max, j.max_angle + j.rest_bend, 1, 1, 175)
			}
		} else {
			muted("The root body: it has no joint above it.", SIZE_SMALL)
		}
		if field_text(&s.mass_bone) != b.name {
			field_set(&s.mass_bone, b.name)
			field_set(&s.body_mass, edit.mass > 0 ? fmt.tprintf("%g", edit.mass) : "")
		}
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {fixed(80), fit()}}}) {
				label("Mass", t.text, SIZE_SMALL, wrap = .None)
			}
			if clay.UI()({layout = {sizing = {fixed(96), fit()}}}) {
				if field("ragdoll-body-mass", &s.body_mass, fmt.tprintf("%.1f", b.mass), width = 96) {
					v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.body_mass)))
					edit.mass = ok && v > 0 ? v : 0
					changed = true
				}
			}
			label("kg", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if link("ragdoll-body-reset", "Reset this body", size = SIZE_SMALL) {
			edit^ = {}
			field_set(&s.mass_bone, "")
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
		vmdl_source := session != nil && session.source.kind == .VMDL
		if vmdl_source {
			mode := int(s.output_mode)
			if segmented("ragdoll-output-mode", {"Into the model", "New model"}, &mode) {
				s.output_mode = Ragdoll_Output_Mode(mode)
			}
		}
		if vmdl_source && s.output_mode == .Into_Model {
			muted("Backs up the model, then replaces its physics bodies, joints and hitboxes.", SIZE_SMALL)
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
			muted("Save in the same project. The new model uses the original as a prefab.", SIZE_SMALL)
		} else {
			muted("Includes the mesh, materials, textures and clips.", SIZE_SMALL)
		}
	}
}

// A horizontal slider from 0 to 1: drag or click on it, or the arrow keys
// while it has the focus. Reports a changed value.
slider :: proc(id: string, fraction: f32) -> (value: f32, changed: bool) {
	t := ui.theme
	eid, knob := clay.ID(id), clay.ID(id, 1)
	focused := focusable(eid)
	// At an end half of the knob is outside the slider.
	if ui.pressed && (hovered(eid) || hovered(knob)) {
		ui.slider_drag = eid.id
		focus_on(eid)
	}
	if !ui.down {
		ui.slider_drag = 0
	}
	value = clamp(fraction, 0, 1)
	if ui.slider_drag == eid.id {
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
				if clay.UI(knob)({
					layout = {sizing = {fixed(12), fixed(12)}},
					floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .RightCenter}, clipTo = .AttachedParent},
					backgroundColor = t.accent,
					cornerRadius = clay.CornerRadiusAll(px(6)),
					border = {color = t.surface, width = clay.BorderOutside(2)},
				}) {}
			}
		}
	}
	return
}
