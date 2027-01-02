package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// LODs and collision's window: a model's levels of detail and convex
// collision, made by the use case as `toolgun lod` makes them, previewed
// textured level by level (or by distance) with the collision over it, and
// written into the model or a new one. Reading, making and writing run on
// jobs; the levels and collision are made again when a setting changes.

// What a LOD job takes and gives.
Lod_Job :: struct {
	session: usecases.Lod_Session,
	options: usecases.Lod_Options,
	result:  usecases.Lod_Result,
	request: usecases.Lod_Write_Request,
	written: usecases.Lod_Write_Result,
}

Lod_Output_Mode :: enum {
	Into_Model,
	New_Model,
}

Lod_State :: struct {
	started:         bool,
	path:            string,
	opening:         ^Job,
	// The job a model was read by, kept while it is shown.
	opened:          ^Job,
	open_error:      string,
	// The levels and collision being made, and the last made.
	building:        ^Job,
	built:           ^Job,
	// A setting changed since the last were made.
	stale:           bool,
	make_levels:     bool,
	levels:          Field,
	max_error:       Field,
	pixel_error:     Field,
	// The collision made, and whether the user chose it for the model shown.
	collision:       domain.Collision_Mode,
	collision_given: bool,
	// The model shown is being read again, for another install.
	reading_again:   bool,
	hulls:           Field,
	hull_vertices:   Field,
	// Follow's own: how far off the mesh a hull may be in centimetres (empty
	// for the model's own by its size), and its most hulls.
	within:          Field,
	follow_hulls:    Field,
	surface:         Field,
	output_mode:     Lod_Output_Mode,
	output:          Field,
	writing:         ^Job,
	written:         ^Job,
	camera:          Camera,
	// The level shown, and the distance it is seen from (metres).
	level:           int,
	distance:        f32,
	show_hulls:      bool,
	selected_shape:  int,
	closed:          struct {
		model, levels, collision, output, switches, shapes: bool,
	},
	// The install the shown model was read with.
	engine_for:      string,
	// The model the output choice was made for: read again (another
	// install), it keeps the user's choice.
	output_for:      string,
	// The output as Toolgun filled it in, and the last project taken in
	// (project_follow).
	filled:          string,
	seen:            int,
}

LOD_LEVELS_TEXT :: "50, 25, 12"
LOD_MAX_ERROR_TEXT :: "2"
LOD_PIXEL_ERROR_TEXT :: "1"

// The models the window opens.
lod_models := [2]sdl.DialogFileFilter {
	{name = "Models (VMDL, FBX, glTF, GLB, OBJ, DMX)", pattern = "vmdl;fbx;gltf;glb;obj;dmx"},
	{name = "All files", pattern = "*"},
}

lod_open_window :: proc() {
	s := &app.lod
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Lod, "toolgun · LODs and collision", size, {720, 480}) {
		return
	}
	if windows[.Lod].focus == 0 {
		windows[.Lod].focus = clay.ID("lod-open").id
	}
	if s.started {
		return
	}
	context.allocator = windows[.Lod].ctx.allocator
	s.started = true
	s.make_levels = true
	s.show_hulls = true
	s.selected_shape = -1
	s.camera = lod_camera_default()
	lod_defaults()
}

@(private = "file")
lod_defaults :: proc() {
	s := &app.lod
	s.make_levels = true
	s.collision_given = false
	s.collision = lod_default_collision()
	field_set(&s.levels, LOD_LEVELS_TEXT)
	field_set(&s.max_error, LOD_MAX_ERROR_TEXT)
	field_set(&s.pixel_error, LOD_PIXEL_ERROR_TEXT)
	field_set(&s.hulls, fmt.tprintf("%d", domain.COLLISION_DEFAULTS.max_hulls))
	field_set(&s.hull_vertices, fmt.tprintf("%d", domain.COLLISION_DEFAULTS.max_vertices))
	field_set(&s.within, "")
	field_set(&s.follow_hulls, fmt.tprintf("%d", domain.FOLLOW_MAX_HULLS))
	field_set(&s.surface, "")
	s.stale = true
}

// The collision a model starts with.
@(private = "file")
lod_default_collision :: proc() -> domain.Collision_Mode {
	session := lod_session()
	return session != nil ? usecases.lod_default_collision(session^) : .Hulls
}

// A three-quarter view from a little above, the whole model in view.
lod_camera_default :: proc() -> Camera {
	c := CAMERA_DEFAULT
	c.angle = .Free
	c.yaw, c.pitch = 0.6, 0.35
	c.show_bones = false
	return c
}

lod_window_closed :: proc() {
	s := &app.lod
	lod_preview_free()
	job_drop(&s.opening)
	job_drop(&s.opened)
	job_drop(&s.building)
	job_drop(&s.built)
	job_drop(&s.writing)
	job_drop(&s.written)
	s^ = {}
}

lod_busy :: proc() -> bool {
	s := &app.lod
	return jobs_busy(s.opening, s.building, s.writing) || lod_shot_pending()
}

// The model shown, once read.
lod_session :: proc() -> ^usecases.Lod_Session {
	s := &app.lod
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.lod.session
}

// The levels and collision shown, once made.
lod_result :: proc() -> ^usecases.Lod_Result {
	s := &app.lod
	if s.built == nil || !job_done(s.built) || !s.built.ok {
		return nil
	}
	return &s.built.lod.result
}

// Gibs reads the same.
LOD_READS := [?]string{".vmdl", ".fbx", ".glb", ".gltf", ".obj", ".dmx"}

lod_open_file :: proc(path: string, again := false) {
	s := &app.lod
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
	job := job_new(.Lod_Open)
	job.path = job_text(job, path)
	job.engine = app.engine
	s.engine_for = lod_engine_path()
	s.reading_again = again
	s.opening = job_go(job)
	s.open_error = ""
	windows[.Lod].again = true
}

lod_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.lod
	#partial switch purpose {
	case .Lod_Model:
		lod_open_file(path)
	case .Lod_Output:
		out := path
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			out = strings.concatenate({out, ".vmdl"}, context.temp_allocator)
		}
		field_set(&s.output, out)
		s.output_mode = .New_Model
	}
	windows[.Lod].again = true
}

lod_job_run :: proc(job: ^Job, s: usecases.Services) {
	l := &job.lod
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Lod_Open:
		l.session, job.error = usecases.lod_open(s, job.path, engine.path, images = true)
		if job.error == "" {
			job.error = usecases.lod_read_collision(s, &l.session)
		}
	case .Lod_Build:
		l.result = usecases.lod_build(job.reads[0].lod.session, l.options)
	case .Lod_Write:
		l.written, job.error = usecases.lod_write(s, job.reads[0].lod.session, job.reads[1].lod.result, l.request, engine.path)
	}
	job.ok = job.error == ""
}

@(private = "file")
lod_engine_path :: proc() -> string {
	engine, ok := app.engine.?
	return ok ? strings.clone(engine.path, ui.ctx.allocator) : ""
}

@(private = "file")
lod_poll :: proc() {
	s := &app.lod
	// A model read before the install was found (or with another) is read
	// again with it: its s&box paths and surfaces come from it.
	if s.path != "" && s.opening == nil && s.writing == nil {
		if engine, ok := app.engine.?; ok && engine.path != s.engine_for {
			lod_open_file(s.path, again = true)
		}
	}
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			job_drop(&s.building)
			job_drop(&s.built)
			job_drop(&s.opened)
			job_drop(&s.written)
			s.opened, s.opening = s.opening, nil
			session := lod_session()
			// What was chosen for one model would replace the next one's
			// ragdoll.
			if !s.reading_again {
				s.collision_given = false
			}
			if !s.collision_given {
				s.collision = lod_default_collision()
			}
			s.level, s.distance, s.selected_shape = 0, 0, -1
			s.stale = true
			anew := s.output_for != s.path
			project_fill(&s.output, &s.filled, lod_default_output(s.path, session.source.kind == .VMDL), anew)
			if anew {
				s.output_for = s.path
				s.output_mode = session.source.kind == .VMDL ? .Into_Model : .New_Model
			}
			project_model_opened(s.path, bones = len(session.source.skeleton.bones) > 0)
			lod_preview_reset()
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
		result := lod_result()
		if result != nil {
			s.level = min(s.level, len(result.levels))
			if lod_level_at(result, s.distance) != s.level {
				s.distance = s.level == 0 ? 0 : presenters.lod_switch_meters(result.levels[s.level - 1].threshold)
			}
			if s.selected_shape >= len(result.shapes) {
				s.selected_shape = -1
			}
		}
		lod_preview_reset()
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.written)
		s.written, s.writing = s.writing, nil
		if s.written.ok {
			project_model_wrote(s.written.lod.written.model_file, bones = len(lod_session().source.skeleton.bones) > 0)
		}
	}
	lod_follow()
	// Made again once a setting changed and the last finished.
	// Rebuild once at the end of a scrub, not once per mouse move.
	if s.stale && s.building == nil && lod_session() != nil && (ui.scrubbing == 0 || !ui.down) {
		if options, problem := lod_options(); problem == "" {
			lod_build_start(options)
		}
	}
}

// A new model's default path, named after the file. One of an s&box model
// pulls that in, so it stays in its project.
@(private = "file")
lod_default_output :: proc(path: string, vmdl_source: bool) -> string {
	stem := strings.to_lower(filepath.stem(path), context.temp_allocator)
	return project_output(path, vmdl_source ? fmt.tprintf("%s_lod", stem) : stem, ".vmdl", beside = vmdl_source)
}

// Another project was opened in Toolgun.
@(private = "file")
lod_follow :: proc() {
	s := &app.lod
	if lod_busy() || !project_model_ready() {
		return
	}
	if _, changed := project_follow(&s.seen); !changed {
		return
	}
	if session := lod_session(); session != nil {
		project_fill(&s.output, &s.filled, lod_default_output(s.path, session.source.kind == .VMDL))
	} else if model := project_model(LOD_READS[:], bones = false); model != "" {
		lod_open_file(model)
	}
}

// The levels asked for (shares of the triangles), from the field's percents.
@(private = "file")
lod_ratios :: proc() -> (ratios: []f32, problem: string) {
	s := &app.lod
	text := strings.trim_space(field_text(&s.levels))
	out := make([dynamic]f32, context.temp_allocator)
	for word in strings.fields(strings.join(strings.split(text, ",", context.temp_allocator), " ", context.temp_allocator), context.temp_allocator) {
		v, ok := strconv.parse_f32(strings.trim_suffix(word, "%"))
		if !ok || !(v >= 0.1 && v < 100) {
			return nil, fmt.tprintf("Levels %s: each is a percent of the triangles from 0.1 to 99.9.", text)
		}
		append(&out, v / 100)
	}
	if len(out) == 0 {
		return nil, "Name at least one level, such as 50, 25, 12."
	}
	if len(out) > 7 {
		return nil, "At most 7 levels: ModelDoc has 8 with the model itself."
	}
	for i in 1 ..< len(out) {
		if out[i] >= out[i - 1] {
			return nil, "Each level keeps fewer triangles than the one before: 50, 25, 12."
		}
	}
	return out[:], ""
}

// The options as the fields give them, and what is wrong with a field.
@(private = "file")
lod_options :: proc() -> (options: usecases.Lod_Options, problem: string) {
	s := &app.lod
	number :: proc(f: ^Field, name: string, low, high: f32) -> (value: f32, problem: string) {
		text := strings.trim_space(field_text(f))
		if text == "" {
			return 0, ""
		}
		v, ok := strconv.parse_f32(text)
		if !ok || !(v >= low && v <= high) {
			return 0, fmt.tprintf("%s %s is not a number from %g to %g.", name, text, low, high)
		}
		return v, ""
	}
	options.no_lods = !s.make_levels
	if s.make_levels {
		ratios, ratio_problem := lod_ratios()
		if ratio_problem != "" {
			return options, ratio_problem
		}
		levels := make([]usecases.Lod_Level_Choice, len(ratios), context.temp_allocator)
		for r, i in ratios {
			levels[i].ratio = r
		}
		options.levels = levels
	}
	max_error: f32
	if max_error, problem = number(&s.max_error, "Error limit", 0, 100); problem != "" {
		return
	}
	options.max_error = strings.trim_space(field_text(&s.max_error)) == "" ? usecases.LOD_MAX_ERROR : max_error / 100
	if options.pixel_error, problem = number(&s.pixel_error, "Pixel error", 0.01, 1000); problem != "" {
		return
	}
	collision := domain.collision_defaults(s.collision)
	hulls, vertices: f32
	if s.collision == .Follow {
		within: f32
		if within, problem = number(&s.within, "Tolerance", 0.01, 1000); problem != "" {
			return
		}
		options.within = f64(within) / 100
		if hulls, problem = number(&s.follow_hulls, "Hulls", 1, 4096); problem != "" {
			return
		}
	} else {
		if hulls, problem = number(&s.hulls, "Hulls", 1, 256); problem != "" {
			return
		}
		if vertices, problem = number(&s.hull_vertices, "Vertices per hull", 4, 255); problem != "" {
			return
		}
	}
	if hulls != f32(int(hulls)) || vertices != f32(int(vertices)) {
		return options, "Hulls and vertices per hull must be whole numbers."
	}
	if hulls > 0 {
		collision.max_hulls = int(hulls)
	}
	if vertices > 0 {
		collision.max_vertices = int(vertices)
	}
	collision.surface = strings.trim_space(field_text(&s.surface))
	if collision.surface != "" && !slice.contains(domain.COLLISION_SURFACES[:], collision.surface) {
		return options, fmt.tprintf("Surface %s is not one of s&box's: %s.", collision.surface, strings.join(domain.COLLISION_SURFACES[:], ", ", context.temp_allocator))
	}
	options.collision = collision
	// A character's bodies follow its bones loosely on purpose.
	session := lod_session()
	options.measure = session != nil && !session.skinned && session.bodies.joints == 0
	if options.no_lods && collision.mode == .None {
		return options, "With no levels and no collision there is nothing to make."
	}
	return
}

@(private = "file")
lod_build_start :: proc(options: usecases.Lod_Options) {
	s := &app.lod
	s.stale = false
	job := job_new(.Lod_Build)
	allocator := job_allocator(job)
	o := options
	o.levels = slice.clone(options.levels, allocator)
	o.collision.surface = job_text(job, options.collision.surface)
	job.lod.options = o
	s.building = job_go_reading(job, s.opened)
	windows[.Lod].again = true
}

@(private = "file")
lod_blocked :: proc() -> string {
	s := &app.lod
	session := lod_session()
	switch {
	case s.opening != nil:
		return "Reading the model…"
	case session == nil:
		return "Open a model first."
	}
	if _, problem := lod_options(); problem != "" {
		return problem
	}
	if s.building != nil || s.stale || lod_result() == nil {
		return "Making the levels and collision…"
	}
	if result := lod_result(); len(result.levels) == 0 && len(result.shapes) == 0 {
		return "No levels or collision to write. Adjust the level or collision settings."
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

lod_write_start :: proc() {
	s := &app.lod
	if s.writing != nil || lod_blocked() != "" {
		return
	}
	job := job_new(.Lod_Write)
	job.engine = app.engine
	if s.output_mode == .New_Model || lod_session().source.kind != .VMDL {
		job.lod.request.to = job_text(job, strings.trim_space(field_text(&s.output)))
	}
	job.lod.request.replace_bodies = lod_replaces_bodies()
	s.writing = job_go_reading(job, s.opened, s.built)
	windows[.Lod].again = true
}

// Whether the user chose to write over what holds this model together, as its
// ragdoll, seeing that it does.
@(private = "file")
lod_replaces_bodies :: proc() -> bool {
	s := &app.lod
	context.allocator = context.temp_allocator
	session := lod_session()
	return session != nil && s.collision_given && s.collision != .None && usecases.lod_collision_problem(session^) != ""
}

@(private = "file")
lod_command :: proc() -> string {
	s := &app.lod
	session := lod_session()
	c := presenters.Lod_Command {
		model   = s.path,
		no_lods = !s.make_levels,
		collision = s.collision,
		default_collision = lod_default_collision(),
		replace_ragdoll = lod_replaces_bodies(),
		surface = strings.trim_space(field_text(&s.surface)),
	}
	if s.output_mode == .New_Model || session != nil && session.source.kind != .VMDL {
		c.to = strings.trim_space(field_text(&s.output))
	}
	if strings.trim_space(field_text(&s.levels)) != LOD_LEVELS_TEXT {
		c.levels, _ = lod_ratios()
	}
	if text := strings.trim_space(field_text(&s.max_error)); text != LOD_MAX_ERROR_TEXT && text != "" {
		c.max_error, _ = strconv.parse_f32(text)
	}
	if v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.pixel_error))); ok {
		c.pixel_error = v
	}
	if v, ok := strconv.parse_int(strings.trim_space(field_text(s.collision == .Follow ? &s.follow_hulls : &s.hulls))); ok {
		c.hulls = v
	}
	if v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.within))); ok {
		c.within = v
	}
	if v, ok := strconv.parse_int(strings.trim_space(field_text(&s.hull_vertices))); ok {
		c.hull_vertices = v
	}
	return presenters.lod_command(c)
}

// The level drawn from a distance (metres) on the screen switch distances
// are given for.
lod_level_at :: proc(result: ^usecases.Lod_Result, meters: f32) -> int {
	level := 0
	for l, i in result.levels {
		if meters >= presenters.lod_switch_meters(l.threshold) {
			level = i + 1
		}
	}
	return level
}

// The farthest the distance slider goes: past the last switch.
@(private = "file")
lod_slider_reach :: proc(result: ^usecases.Lod_Result) -> f32 {
	if len(result.levels) == 0 {
		return 10
	}
	return max(presenters.lod_switch_meters(result.levels[len(result.levels) - 1].threshold) * 1.5, 5)
}

// ---- the window -------------------------------------------------------------------------------

lod_frame :: proc() {
	lod_poll()
	lod_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		lod_open_file(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Lod_Model)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(lod_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		lod_write_start()
	}
	t := ui.theme
	if clay.UI(clay.ID("lod-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		lod_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			docked := lod_result() != nil && workspace_width() >= 944
			if row, shown := model_list_dock(.Lod, app.lod.path, app.lod.opened == nil && app.lod.opening == nil); shown {
				docked = false
				if row != nil {
					lod_open_file(row.path)
				}
			}
			if docked {
				work_tree_toggle()
				if !ui.hide_tree {
					if clay.UI(clay.ID("lod-tree"))(mesh_dock(true)) {
						lod_selectors()
					}
				}
			}
			lod_main()
			lod_side(docked)
		}
	}
}

@(private = "file")
lod_summary :: proc() -> string {
	session := lod_session()
	result := lod_result()
	if session == nil || result == nil {
		return ""
	}
	parts := make([dynamic]string, context.temp_allocator)
	if n := len(result.levels); n > 0 {
		append(&parts, fmt.tprintf("%s · %s to %s tris", presenters.plural(n, "level", "levels"), presenters.lod_count_text(session.triangles), presenters.lod_count_text(result.levels[n - 1].triangles)))
	} else if s := &app.lod; s.make_levels {
		append(&parts, "no level saves enough to keep")
	}
	if len(result.shapes) > 0 {
		append(&parts, presenters.lod_shapes_text(result.shapes))
	}
	return strings.join(parts[:], " · ", context.temp_allocator)
}

@(private = "file")
lod_header :: proc() {
	s := &app.lod
	blocked := lod_blocked()
	busy := s.writing != nil
	if workbar(s.path) {
		if button("lod-open", "Open…") {
			dialog_open_file(.Lod_Model)
		}
		model_list_button(.Lod)
		if button("lod-write", busy ? "Writing…" : "Write model", .Primary, enabled = blocked == "" && !busy) {
			lod_write_start()
		}
		if hovered(clay.ID("lod-write")) {
			tooltip(blocked != "" ? blocked : "Write model · Ctrl+Enter", .Regular)
		}
	}
	work_status(busy ? "Writing model…" : blocked, lod_summary())
	work_command(lod_command())
}

@(private = "file")
lod_main :: proc() {
	s := &app.lod
	t := ui.theme
	if clay.UI(clay.ID("lod-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.viewport}) {
		lod_result_banner()
		if s.open_error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("lod-open-error", s.open_error)
			}
		}
		if s.opened == nil && s.opening == nil {
			if row, shown := model_list_main(.Lod, s.path, true); !shown {
				lod_empty()
			} else if row != nil {
				lod_open_file(row.path)
			}
			return
		}
		if row, shown := model_list_main(.Lod, s.path, false); shown {
			if row != nil {
				lod_open_file(row.path)
			}
			return
		}
		result := lod_result()
		if clay.UI()(mesh_strip()) {
			angle := int(s.camera.angle)
			if segmented("lod-angle", PREVIEW_ANGLES[:], &angle) {
				s.camera.angle = View_Angle(angle)
			}
			if toggle("lod-show-hulls", &s.show_hulls, enabled = result != nil && len(result.shapes) > 0) {
				windows[.Lod].again = true
			}
			label("Collision", t.text, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("lod-reset-view", "Reset view", size = SIZE_SMALL) {
				s.camera = lod_camera_default()
			}
		}
		canvas := clay.ID("lod-canvas")
		camera_input(&s.camera, hovered(canvas))
		if ui.released {
			s.camera.dragging, s.camera.moved = false, false
		}
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Lod_Draw{}
		if clay.UI(clay.ID("lod-viewport"))({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				lod_overlay()
			}
		}
		if result == nil || len(result.levels) == 0 {
			return
		}
		// The distance and the level list drive the same view.
		if clay.UI()(mesh_strip(true)) {
			label(fmt.tprintf("LOD%d", s.level), t.text, SIZE_SMALL, .Mono, .None)
			reach := lod_slider_reach(result)
			if v, changed := slider("lod-distance", s.distance / reach); changed {
				s.distance = math.round(v * reach * 10) / 10
				s.level = lod_level_at(result, s.distance)
				windows[.Lod].again = true
			}
			if clay.UI()({layout = {sizing = {fixed(144), fit()}}}) {
				if scrub("lod-meters", "Distance (m)", &s.distance, 0.1, 0, reach) {
					s.level = lod_level_at(result, s.distance)
					windows[.Lod].again = true
				}
			}
		}
	}
}

// What shows over the preview: reading, making, a failure, or the level shown.
@(private = "file")
lod_overlay :: proc() {
	s := &app.lod
	t := ui.theme
	session := lod_session()
	result := lod_result()
	text := ""
	switch {
	case s.opening != nil:
		text = fmt.tprintf("Reading %s…", filepath.base(s.path))
	case session == nil:
		text = "Open a model to preview its levels and collision."
	case result == nil && s.building != nil:
		text = fmt.tprintf("Making levels and collision of %s triangles…", presenters.lod_count_text(session.triangles))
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
	line := ""
	if s.level == 0 || s.level > len(result.levels) {
		line = fmt.tprintf("LOD0 · %s triangles", presenters.lod_count_text(session.triangles))
	} else {
		l := result.levels[s.level - 1]
		line = fmt.tprintf("LOD%d · %s triangles · max error %s", s.level, presenters.lod_count_text(l.triangles), presenters.lod_length_text(l.error, session.unit_meters))
	}
	if s.show_hulls && len(result.shapes) > 0 {
		line = fmt.tprintf("%s · %s", line, presenters.plural(len(result.shapes), "collision shape", "collision shapes"))
	}
	// Wrapped within the preview, so a long line does not run past it.
	room := max(element_width(clay.ID("lod-canvas")) - px(88), px(120))
	if clay.UI(clay.ID("lod-caption"))({
		layout = {sizing = {clay.SizingFit({max = room}), fit()}, padding = pad(SPACE_1, SPACE_1)},
		floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}, pointerCaptureMode = .Passthrough},
		backgroundColor = t.viewport,
	}) {
		label(line, t.text, SIZE_SMALL, .Mono)
	}
}

@(private = "file")
lod_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("lod-drop"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.viewport,
	}) {
		heading("Drop a model to generate LODs and collision")
		muted("VMDL, FBX, glTF, GLB, OBJ or DMX", SIZE_SMALL)
		if button("lod-drop-open", "Open model…") {
			dialog_open_file(.Lod_Model)
		}
		muted("Ctrl+O", SIZE_SMALL)
	}
}

// What the last write did, or why it failed.
@(private = "file")
lod_result_banner :: proc() {
	s := &app.lod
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
					if button("lod-result-copy", "Copy details") {
						copy_text(job.error)
					}
					if button("lod-result-dismiss", "Dismiss") {
						job_drop(&s.written)
					}
				}
			}
		}
		return
	}
	written := job.lod.written
	if banner(.Success) {
		glyph(.Success)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			what := written.shapes == 0 ? "levels" : written.levels == 0 ? "collision" : "levels and collision"
			body(fmt.tprintf("Wrote the %s into %s", what, filepath.base(written.model_file)))
			if replaced := presenters.lod_replaced_text(written); replaced != "" {
				body(replaced)
			}
			for f in written.files {
				label(elide(f.path, .Mono, pxu(SIZE_SMALL), max(px(120), element_width(clay.ID("lod-main")) - px(64)), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			for n in written.notes {
				label(n, t.text_muted, SIZE_SMALL)
			}
			if row() {
				if button("lod-result-show", show_in_file_manager_label()) {
					open_path(filepath.dir(written.model_file))
				}
				if button("lod-result-copy-path", "Copy path") {
					copy_text(written.model_file)
				}
				if button("lod-result-dismiss", "Dismiss") {
					job_drop(&s.written)
				}
			}
		}
	}
}

@(private = "file")
lod_side :: proc(docked: bool) {
	s := &app.lod
	if clay.UI(clay.ID("lod-side"))(mesh_dock()) {
		if !docked && lod_result() != nil {
			lod_selectors()
		}
		if row() {
			section_label("Generation")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("lod-defaults", "Defaults", size = SIZE_SMALL) {
				lod_defaults()
			}
		}
		if disclosure("lod-levels-section", "Levels of detail", &s.closed.levels) {
			lod_levels_panel()
		}
		if disclosure("lod-collision-section", "Collision", &s.closed.collision) {
			lod_collision_panel()
		}
		if _, problem := lod_options(); problem != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("lod-options-error", problem)
			}
		}
		if disclosure("lod-output-section", "Output", &s.closed.output) {
			lod_output_panel()
		}
		if s.path != "" && disclosure("lod-model-section", "Model", &s.closed.model) {
			lod_model_panel()
		}
	}
}

@(private = "file")
lod_model_panel :: proc() {
	s := &app.lod
	t := ui.theme
	if column(SPACE_2) {
		path_line("lod-path", s.path, t.text)
		if s.opening != nil {
			progress_bar(-1)
			return
		}
		session := lod_session()
		if session == nil {
			return
		}
		kind := session.skinned ? "skinned" : "static"
		key_values({
			{"Triangles", fmt.tprintf("%d", session.triangles)},
			{"Vertices", fmt.tprintf("%d", session.vertices)},
			{"Size", fmt.tprintf("%s across, %s", presenters.lod_length_text(session.size, session.unit_meters), kind)},
			{"Read in", fmt.tprintf("%.2f s", session.open_seconds)},
		}, mono_values = false, label_width = 76)
		if result := lod_result(); result != nil {
			key_values({{"Built in", fmt.tprintf("%.1f s", max(result.lod_seconds, result.collision_seconds))}}, label_width = 76)
		}
		for n in session.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
	}
}

@(private = "file")
lod_levels_panel :: proc() {
	s := &app.lod
	t := ui.theme
	if row() {
		label("Generate levels", t.text, SIZE_SMALL)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if toggle("lod-make-levels", &s.make_levels) {
			s.stale = true
		}
	}
	if !s.make_levels {
		return
	}
	if row() {
		label("Triangles (%)", t.text_muted, SIZE_SMALL)
		if field("lod-levels", &s.levels, LOD_LEVELS_TEXT, path = true) {
			s.stale = true
		}
	}
	muted("Largest first, as a share of the original mesh.", SIZE_SMALL)
	if mesh_number("lod-max-error", "Error limit (%)", &s.max_error, usecases.LOD_MAX_ERROR * 100, 0.1, 0, 100) {
		s.stale = true
	}
	if mesh_number("lod-pixel-error", "Pixel error", &s.pixel_error, usecases.LOD_PIXEL_ERROR, 0.01, 0.01, 1000) {
		s.stale = true
	}
	muted("Limit surface movement as a share of model size. Pixel error sets the switch distance.", SIZE_SMALL)
}

@(private = "file")
LOD_COLLISION_NAMES := [domain.Collision_Mode]string {
	.Hulls   = "Hulls",
	.Follow  = "Follow",
	.Hull    = "One hull",
	.Box     = "Box",
	.Sphere  = "Sphere",
	.Capsule = "Capsule",
	.None    = "None",
}

@(private = "file")
lod_collision_panel :: proc() {
	s := &app.lod
	// Two short rows share one selection.
	if column(SPACE_1) {
		names := slice.enumerated_array(&LOD_COLLISION_NAMES)
		for group in 0 ..< 2 {
			first, last := group * 3, group == 0 ? 3 : len(names)
			mode := int(s.collision) - first
			if segmented(group == 0 ? "lod-collision" : "lod-collision-more", names[first:last], &mode) {
				s.collision = domain.Collision_Mode(mode + first)
				s.collision_given = true
				s.stale = true
			}
		}
	}
	if session := lod_session(); s.collision != .None && session != nil && session.bodies.shapes + session.bodies.joints > 0 {
		had := presenters.plural(session.bodies.shapes, "shape", "shapes")
		if session.bodies.joints > 0 {
			had = fmt.tprintf("%s and %s", had, presenters.plural(session.bodies.joints, "joint", "joints"))
		}
		if row(SPACE_2) {
			glyph(.Warning, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(fmt.tprintf("Replaces the model's %s.", had), ui.theme.text, SIZE_SMALL)
			}
		}
	}
	lod_collision_off()
	switch s.collision {
	case .Follow:
		muted("Hulls stay this close to the mesh and keep open what is open.", SIZE_SMALL)
		suits: f32
		if session := lod_session(); session != nil {
			suits = f32(domain.collision_within(f64(session.size * session.unit_meters)) * 100)
			suits = math.round(suits * 10) / 10
		}
		if mesh_number("lod-within", "Tolerance (cm)", &s.within, max(suits, 0.1), 0.1, 0.01, 1000) {
			s.stale = true
		}
		if mesh_number("lod-follow-hulls", "Max. hulls", &s.follow_hulls, domain.FOLLOW_MAX_HULLS, 1, 1, 4096) {
			s.stale = true
		}
	case .Hulls:
		muted("Multiple convex hulls preserve openings and recesses. Near-convex meshes use one hull or a box.", SIZE_SMALL)
		if mesh_number("lod-hulls", "Max. hulls", &s.hulls, f32(domain.COLLISION_DEFAULTS.max_hulls), 1, 1, 256) {
			s.stale = true
		}
	case .Hull:
		muted("One convex hull around the whole model.", SIZE_SMALL)
	case .Box, .Sphere, .Capsule:
		muted("One shape fitted around the model.", SIZE_SMALL)
	case .None:
		session := lod_session()
		switch {
		case session != nil && session.bodies.shapes > 0:
			muted(fmt.tprintf("The model keeps its own collision (%s).", presenters.plural(session.bodies.shapes, "shape", "shapes")), SIZE_SMALL)
		case session != nil && session.skinned:
			muted("For skinned meshes, use Ragdoll and hitboxes.", SIZE_SMALL)
		case:
			muted("No collision is made.", SIZE_SMALL)
		}
		return
	}
	if s.collision == .Hull || s.collision == .Hulls {
		if mesh_number("lod-hull-vertices", "Max. vertices per hull", &s.hull_vertices, f32(domain.COLLISION_DEFAULTS.max_vertices), 1, 4, 255) {
			s.stale = true
		}
	}
	if row() {
		label("Surface", ui.theme.text_muted, SIZE_SMALL)
		if field("lod-surface", &s.surface, "From materials", path = true) {
			s.stale = true
		}
	}
}

// How far the model's present collision is off what it draws, and the one made.
@(private = "file")
lod_collision_off :: proc() {
	session, result := lod_session(), lod_result()
	if session == nil || result == nil {
		return
	}
	m := result.measures
	line :: proc(name: string, off: domain.Collision_Measure, within, unit: f64) {
		if row(SPACE_2) {
			if domain.collision_over(off, within) {
				glyph(.Warning, SIZE_SMALL)
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(fmt.tprintf("%s: %s", name, presenters.collide_measure_text(off, within, unit)), ui.theme.text, SIZE_SMALL)
			}
		}
	}
	if m.has_before {
		line("Now", m.before, m.within, f64(session.unit_meters))
	}
	if m.has_after {
		line("New", m.after, m.within, f64(session.unit_meters))
	}
}

// On smaller windows these lists move into the inspector.
@(private = "file")
lod_selectors :: proc() {
	s := &app.lod
	session := lod_session()
	result := lod_result()
	if disclosure("lod-switches-section", "Preview levels", &s.closed.switches) {
		lod_switches(session, result)
		for n in result.notes {
			muted(n, SIZE_SMALL)
		}
	}
	if len(result.shapes) > 0 && disclosure("lod-shapes-section", "Collision shapes", &s.closed.shapes) {
		lod_shapes(session, result)
	}
}

@(private = "file")
lod_switches :: proc(session: ^usecases.Lod_Session, result: ^usecases.Lod_Result) {
	s := &app.lod
	t := ui.theme
	list := clay.ID("lod-level-list")
	count := len(result.levels) + 1
	if _, changed := list_keys(list, &s.level, count); changed {
		s.distance = s.level == 0 ? 0 : presenters.lod_switch_meters(result.levels[s.level - 1].threshold)
	}
	if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_1, SPACE_1), childGap = pxu(SPACE_1)}}) {
			column_head("Level", 40)
			column_head("Triangles", 68)
			column_head("Switch at", 0)
		}
		for i in 0 ..< count {
			id := clay.ID("lod-level-row", u32(i))
			if clicked(id) {
				focus_on(list)
				s.level = i
				s.distance = i == 0 ? 0 : presenters.lod_switch_meters(result.levels[i - 1].threshold)
			}
			triangles, at := session.triangles, "0 m"
			limited := false
			if i > 0 {
				l := &result.levels[i - 1]
				triangles = l.triangles
				at = fmt.tprintf("%.1f m", presenters.lod_switch_meters(l.threshold))
				limited = l.limited
			}
			if clay.UI(id)(mesh_row(id, s.level == i)) {
				if clay.UI()({layout = {sizing = {fixed(40), fit()}}}) {
					label(fmt.tprintf("LOD%d", i), t.text, SIZE_SMALL, .Mono, .None)
				}
				if clay.UI()({layout = {sizing = {fixed(68), fit()}}}) {
					label(presenters.lod_count_text(triangles), t.text, SIZE_SMALL, .Mono, .None)
				}
				label(at, t.text_muted, SIZE_SMALL, .Mono, .None)
				if limited {
					glyph(.Warning, SIZE_SMALL)
				}
			}
			if i > 0 && hovered(id) {
				l := &result.levels[i - 1]
				tooltip(fmt.tprintf("%d triangles · %s error%s", triangles, presenters.lod_length_text(l.error, session.unit_meters), limited ? " (limit reached)" : ""))
			}
		}
	}
	if s.level > 0 {
		l := &result.levels[s.level - 1]
		muted(fmt.tprintf("Max. error: %s%s", presenters.lod_length_text(l.error, session.unit_meters), l.limited ? " (limit reached)" : ""), SIZE_SMALL)
	}
	if count > 1 {
		muted("Switch distances assume 1920 px and 60° FOV. The engine adjusts for screen size.", SIZE_SMALL)
	}
}

@(private = "file")
lod_shapes :: proc(session: ^usecases.Lod_Session, result: ^usecases.Lod_Result) {
	s := &app.lod
	t := ui.theme
	list := clay.ID("lod-shape-list")
	_, _ = list_keys(list, &s.selected_shape, len(result.shapes))
	if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
		rows := presenters.lod_shape_rows(session^, result^)
		for r, i in rows[1:] {
			id := clay.ID("lod-shape-row", u32(i))
			if clicked(id) {
				focus_on(list)
				s.selected_shape = s.selected_shape == i ? -1 : i
			}
			if clay.UI(id)(mesh_row(id, s.selected_shape == i)) {
				if clay.UI()({layout = {sizing = {fixed(60), fit()}}}) {
					label(r[0], t.text, SIZE_SMALL, wrap = .None)
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(elide(r[1], .Regular, pxu(SIZE_SMALL), px(72)), t.text_muted, SIZE_SMALL, wrap = .None)
				}
				label(elide(r[2], .Mono, pxu(SIZE_SMALL), px(72)), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			if hovered(id) {
				tooltip(fmt.tprintf("%s · %s · %s", r[0], r[1], r[2]))
			}
			if s.selected_shape == i {
				muted(fmt.tprintf("%s · %s", r[1], r[2]), SIZE_SMALL)
				if r[3] != "" {
					label(break_long_words(r[3], .Mono, pxu(SIZE_SMALL), px(212)), t.text_muted, SIZE_SMALL, .Mono)
				}
			}
		}
	}
}

@(private = "file")
lod_output_panel :: proc() {
	s := &app.lod
	t := ui.theme
	session := lod_session()
	if column(SPACE_2) {
		vmdl_source := session != nil && session.source.kind == .VMDL
		if vmdl_source {
			mode := int(s.output_mode)
			if segmented("lod-output-mode", {"Into the model", "New model"}, &mode) {
				s.output_mode = Lod_Output_Mode(mode)
			}
		}
		if vmdl_source && s.output_mode == .Into_Model {
			muted("Backs up the model before replacing the generated levels or collision. Level meshes are saved beside it as DMX files.", SIZE_SMALL)
			return
		}
		label("New model", t.text_muted, SIZE_SMALL, wrap = .None)
		if row() {
			_ = field("lod-output", &s.output, "model.vmdl", path = true)
			if button("lod-output-choose", "Choose…") {
				dialog_save_file(.Lod_Output)
			}
		}
		if vmdl_source {
			muted("Save in the same project. The new model uses the original as a prefab.", SIZE_SMALL)
		} else {
			muted("Includes the mesh, materials and textures.", SIZE_SMALL)
		}
	}
}
