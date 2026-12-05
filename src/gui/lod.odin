package main

import "core:fmt"
import "core:math"
import "core:os"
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
	collision:       domain.Collision_Mode,
	collision_given: bool,
	hulls:           Field,
	hull_vertices:   Field,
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
	// The install the shown model was read with.
	engine_for:      string,
	// The model the output choice was made for: read again (another
	// install), it keeps the user's choice.
	output_for:      string,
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
	domain.rig_cpu_count = os.get_processor_core_count()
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
	s.collision = .Hulls
	if session := lod_session(); session != nil && session.skinned {
		s.collision = .None
	}
	field_set(&s.levels, LOD_LEVELS_TEXT)
	field_set(&s.max_error, LOD_MAX_ERROR_TEXT)
	field_set(&s.pixel_error, LOD_PIXEL_ERROR_TEXT)
	field_set(&s.hulls, fmt.tprintf("%d", domain.COLLISION_DEFAULTS.max_hulls))
	field_set(&s.hull_vertices, fmt.tprintf("%d", domain.COLLISION_DEFAULTS.max_vertices))
	field_set(&s.surface, "")
	s.stale = true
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
	lod_preview_free()
}

lod_busy :: proc() -> bool {
	s := &app.lod
	return jobs_collect(s.opening, s.building, s.writing) || lod_shot_pending()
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

lod_open_file :: proc(path: string) {
	s := &app.lod
	lower := strings.to_lower(path, context.temp_allocator)
	known := false
	for e in ([?]string{".vmdl", ".fbx", ".glb", ".gltf", ".obj", ".dmx"}) {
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
			lod_open_file(s.path)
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
			if !s.collision_given {
				s.collision = session.skinned ? .None : .Hulls
			}
			s.level, s.distance, s.selected_shape = 0, 0, -1
			s.stale = true
			if s.output_for != s.path {
				s.output_for = strings.clone(s.path, ui.ctx.allocator)
				field_set(&s.output, lod_default_output(s.path, session.source.kind == .VMDL))
				s.output_mode = session.source.kind == .VMDL ? .Into_Model : .New_Model
			}
			lod_preview_reset()
		} else {
			s.open_error = strings.clone(s.opening.error, ui.ctx.allocator)
			job_drop(&s.opening)
		}
	}
	if s.building != nil && job_done(s.building) {
		job_drop(&s.built)
		s.built, s.building = s.building, nil
		result := lod_result()
		if result != nil {
			s.level = min(s.level, len(result.levels))
			if s.selected_shape >= len(result.shapes) {
				s.selected_shape = -1
			}
		}
		lod_preview_reset()
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.written)
		s.written, s.writing = s.writing, nil
	}
	// Made again once a setting changed and the last finished.
	if s.stale && s.building == nil && lod_session() != nil {
		if options, problem := lod_options(); problem == "" {
			lod_build_start(options)
		}
	}
}

// A new model's default path: beside the file, named after it.
@(private = "file")
lod_default_output :: proc(path: string, vmdl_source: bool) -> string {
	stem := strings.to_lower(filepath.stem(path), context.temp_allocator)
	if vmdl_source {
		return fmt.aprintf("%s/%s_lod.vmdl", filepath.dir(path), stem, allocator = ui.ctx.allocator)
	}
	return fmt.aprintf("%s/%s.vmdl", filepath.dir(path), stem, allocator = ui.ctx.allocator)
}

// The levels asked for (shares of the triangles), from the field's percents.
@(private = "file")
lod_ratios :: proc() -> (ratios: []f32, problem: string) {
	s := &app.lod
	text := strings.trim_space(field_text(&s.levels))
	out := make([dynamic]f32, context.temp_allocator)
	for word in strings.fields(strings.join(strings.split(text, ",", context.temp_allocator), " ", context.temp_allocator), context.temp_allocator) {
		v, ok := strconv.parse_f32(strings.trim_suffix(word, "%"))
		if !ok || v < 0.1 || v >= 100 {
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
		if !ok || v < low || v > high {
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
	collision := domain.COLLISION_DEFAULTS
	collision.mode = s.collision
	hulls, vertices: f32
	if hulls, problem = number(&s.hulls, "Hulls", 1, 256); problem != "" {
		return
	}
	if vertices, problem = number(&s.hull_vertices, "Vertices per hull", 4, 255); problem != "" {
		return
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
	s.writing = job_go_reading(job, s.opened, s.built)
	windows[.Lod].again = true
}

@(private = "file")
lod_command :: proc() -> string {
	s := &app.lod
	session := lod_session()
	c := presenters.Lod_Command {
		model   = s.path,
		no_lods = !s.make_levels,
		collision = s.collision,
		default_collision = session != nil && session.skinned ? .None : .Hulls,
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
	if v, ok := strconv.parse_int(strings.trim_space(field_text(&s.hulls))); ok {
		c.hulls = v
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
	case key_pressed(sdl.K_W, CTRL):
		window_close(.Lod)
		return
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
			lod_main()
			lod_side()
		}
	}
}

@(private = "file")
lod_summary :: proc() -> string {
	session := lod_session()
	result := lod_result()
	if session == nil || result == nil {
		return "Levels of detail and convex collision for a model."
	}
	parts := make([dynamic]string, context.temp_allocator)
	if n := len(result.levels); n > 0 {
		append(&parts, fmt.tprintf("%s, %s to %s triangles", presenters.plural(n, "level", "levels"), presenters.lod_count_text(session.triangles), presenters.lod_count_text(result.levels[n - 1].triangles)))
	} else if s := &app.lod; s.make_levels {
		append(&parts, "no level saves enough to keep")
	}
	if len(result.shapes) > 0 {
		append(&parts, presenters.lod_shapes_text(result.shapes))
	}
	append(&parts, fmt.tprintf("made in %.1f s", max(result.lod_seconds, result.collision_seconds)))
	return strings.join(parts[:], " · ", context.temp_allocator)
}

@(private = "file")
lod_header :: proc() {
	s := &app.lod
	t := ui.theme
	blocked := lod_blocked()
	busy := s.writing != nil
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			title("LODs and collision")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(lod_summary(), t.text_muted, SIZE_SMALL)
			}
			if blocked != "" && !busy {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(300)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			if button("lod-write", busy ? "Writing…" : "Write LODs and collision", .Primary, enabled = blocked == "" && !busy) {
				lod_write_start()
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command_line("lod-copy-command", lod_command())
	}
}

@(private = "file")
lod_main :: proc() {
	s := &app.lod
	t := ui.theme
	if clay.UI(clay.ID("lod-main"))({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom}}) {
		lod_result_banner()
		if s.opened == nil && s.opening == nil {
			lod_empty()
			return
		}
		result := lod_result()
		if row() {
			angle := int(s.camera.angle)
			if segmented("lod-angle", PREVIEW_ANGLES[:], &angle) {
				s.camera.angle = View_Angle(angle)
			}
			if checkbox("lod-show-hulls", &s.show_hulls, enabled = result != nil && len(result.shapes) > 0) {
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
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				lod_overlay()
			}
		}
		if result == nil {
			return
		}
		// Which level shows: chosen, or from the distance a camera sees it.
		if row(SPACE_3) {
			label("Level", t.text, SIZE_SMALL, .Semibold, .None)
			names := make([]string, len(result.levels) + 1, context.temp_allocator)
			for &n, i in names {
				n = fmt.tprintf("LOD%d", i)
			}
			level := s.level
			if segmented("lod-level", names, &level) {
				s.level = level
				s.distance = level == 0 ? 0 : presenters.lod_switch_meters(result.levels[level - 1].threshold)
				windows[.Lod].again = true
			}
		}
		if row(SPACE_3) {
			label("Distance", t.text, SIZE_SMALL, .Semibold, .None)
			reach := lod_slider_reach(result)
			if v, changed := slider("lod-distance", s.distance / reach); changed {
				s.distance = math.round(v * reach * 10) / 10
				s.level = lod_level_at(result, s.distance)
				windows[.Lod].again = true
			}
			if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(300)}), fit()}}}) {
				label(fmt.tprintf("%.1f m: LOD%d draws (1920 px wide, 60° field of view)", s.distance, lod_level_at(result, s.distance)), t.text_muted, SIZE_SMALL)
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
		line = fmt.tprintf("LOD0 · %s triangles · the model as it is", presenters.lod_count_text(session.triangles))
	} else {
		l := result.levels[s.level - 1]
		line = fmt.tprintf("LOD%d · %s triangles · %s off the model's surface at most", s.level, presenters.lod_count_text(l.triangles), presenters.lod_length_text(l.error, session.unit_meters))
	}
	if s.show_hulls && len(result.shapes) > 0 {
		line = fmt.tprintf("%s · %s", line, presenters.plural(len(result.shapes), "collision shape", "collision shapes"))
	}
	// Wrapped within the preview, so a long line does not run past it.
	room := max(element_width(clay.ID("lod-canvas")) - px(SPACE_4), px(120))
	if clay.UI(clay.ID("lod-caption"))({
		layout = {sizing = {clay.SizingFit({max = room}), fit()}, padding = pad(SPACE_2, SPACE_1)},
		floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border, width = clay.BorderOutside(1)},
	}) {
		label(line, t.text, SIZE_SMALL)
	}
	if s.building != nil && job_slow(s.building, 200) {
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
			floating = {attachTo = .Parent, attachment = {element = .RightTop, parent = .RightTop}, offset = {-px(SPACE_2), px(SPACE_2)}},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			label("Making them again with the new settings…", t.text_muted, SIZE_SMALL, wrap = .None)
		}
	}
}

@(private = "file")
lod_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("lod-drop"))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_6), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = ui.dragging ? t.focus : t.border_strong, width = clay.BorderOutside(1)},
	}) {
		heading("No model yet")
		label("Open a model: an s&box .vmdl, or an FBX, glTF/GLB, OBJ or DMX mesh. Its levels of detail and collision are made at once and shown here. Drop a file here or use Open model… (Ctrl+O).", t.text_muted, SIZE_SMALL)
		if button("lod-drop-open", "Open model…") {
			dialog_open_file(.Lod_Model)
		}
	}
	if s := &app.lod; s.open_error != "" {
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				body(s.open_error)
			}
		}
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
			body(fmt.tprintf("Wrote the levels and collision into %s", filepath.base(written.model_file)))
			for f in written.files {
				label(elide(f.path, .Mono, pxu(SIZE_SMALL), px(560), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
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
lod_side :: proc() {
	t := ui.theme
	width: f32 = ui.width / ui.scale >= WIDE_LAYOUT ? 400 : 320
	if clay.UI(clay.ID("lod-side"))({
		layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		lod_model_panel()
		divider()
		lod_levels_panel()
		divider()
		lod_collision_panel()
		divider()
		lod_output_panel()
	}
}

@(private = "file")
lod_model_panel :: proc() {
	s := &app.lod
	t := ui.theme
	if column(SPACE_2) {
		if panel_heading("Model") {
			if button("lod-open", "Open model…") {
				dialog_open_file(.Lod_Model)
			}
			label("Ctrl+O", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if s.path == "" {
			muted("A .vmdl, .fbx, .glb, .gltf, .obj or .dmx.", SIZE_SMALL)
			return
		}
		arm_path_line("lod-path", s.path)
		if s.opening != nil {
			progress_bar(-1)
			return
		}
		session := lod_session()
		if session == nil {
			if s.open_error != "" {
				if banner(.Error) {
					glyph(.Error)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						body(s.open_error)
					}
				}
			}
			return
		}
		kind := session.skinned ? "skinned" : "static"
		key_values({
			{"Triangles", fmt.tprintf("%d", session.triangles)},
			{"Vertices", fmt.tprintf("%d", session.vertices)},
			{"Size", fmt.tprintf("%s across, %s", presenters.lod_length_text(session.size, session.unit_meters), kind)},
			{"Read in", fmt.tprintf("%.2f s", session.open_seconds)},
		}, mono_values = false, label_width = 96)
		for n in session.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
	}
}

@(private = "file")
lod_number_row :: proc(id, name, help: string, f: ^Field, placeholder: string, width: f32 = 120) {
	t := ui.theme
	if column(SPACE_1) {
		label(name, t.text, SIZE_SMALL, .Semibold, .None)
		if clay.UI()({layout = {sizing = {fixed(width), fit()}}}) {
			if field(id, f, placeholder) {
				app.lod.stale = true
			}
		}
		label(help, t.text_muted, SIZE_SMALL)
	}
}

@(private = "file")
lod_levels_panel :: proc() {
	s := &app.lod
	t := ui.theme
	if column(SPACE_3) {
		if panel_heading("Levels of detail") {
			if link("lod-defaults", "Defaults", size = SIZE_SMALL) {
				lod_defaults()
			}
		}
		if row() {
			if checkbox("lod-make-levels", &s.make_levels) {
				s.stale = true
			}
			label("Make levels of detail", t.text, SIZE_SMALL, wrap = .None)
		}
		if s.make_levels {
			lod_number_row("lod-levels", "Levels", "Percent of the model's triangles each keeps, largest first.", &s.levels, LOD_LEVELS_TEXT, 200)
			lod_number_row("lod-max-error", "Error limit", "Percent of the model's size a level's surface may move; a level stops short of its share rather than go further.", &s.max_error, LOD_MAX_ERROR_TEXT)
			lod_number_row("lod-pixel-error", "Pixel error", "How many pixels a level's error may cover where it switches in.", &s.pixel_error, LOD_PIXEL_ERROR_TEXT)
		}
		if _, problem := lod_options(); problem != "" {
			if row(SPACE_2) {
				glyph(.Error, SIZE_SMALL)
				label(problem, t.text, SIZE_SMALL)
			}
		}
		session := lod_session()
		result := lod_result()
		if session == nil || result == nil || !s.make_levels {
			return
		}
		// The levels: select one to show it.
		list := clay.ID("lod-level-list")
		count := len(result.levels) + 1
		if _, changed := list_keys(list, &s.level, count); changed {
			s.distance = s.level == 0 ? 0 : presenters.lod_switch_meters(result.levels[s.level - 1].threshold)
		}
		if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_2)}, backgroundColor = t.surface}) {
				column_head("Level", 52)
				column_head("Triangles", 76)
				column_head("Error", 72)
				column_head("Switches at", 0)
			}
			for i in 0 ..< count {
				id := clay.ID("lod-level-row", u32(i))
				if clicked(id) {
					s.level = i
					s.distance = i == 0 ? 0 : presenters.lod_switch_meters(result.levels[i - 1].threshold)
				}
				triangles, error, at := session.triangles, "", "0 m"
				if i > 0 {
					l := result.levels[i - 1]
					triangles = l.triangles
					error = presenters.lod_length_text(l.error, session.unit_meters)
					at = fmt.tprintf("%.1f m", presenters.lod_switch_meters(l.threshold))
					if l.limited {
						error = fmt.tprintf("%s, limit", error)
					}
				}
				if clay.UI(id)(list_row(id, s.level == i)) {
					cell :: proc(text: string, width: f32, color: clay.Color) {
						if clay.UI()({layout = {sizing = {width > 0 ? fixed(width) : grow(), fit()}}}) {
							label(text, color, SIZE_SMALL, wrap = .None)
						}
					}
					cell(fmt.tprintf("LOD%d", i), 52, t.text)
					cell(presenters.lod_count_text(triangles), 76, t.text)
					cell(error, 72, t.text_muted)
					cell(at, 0, t.text_muted)
				}
			}
		}
		muted("Switch distances are for a screen 1920 pixels wide at s&box's 60° field of view; the model writes each level's threshold, so the engine places them for the screen it draws.", SIZE_SMALL)
		for n in result.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
	}
}

@(private = "file")
LOD_COLLISION_NAMES := [?]string{"Hulls", "One hull", "Box", "Sphere", "Capsule", "None"}

@(private = "file")
lod_collision_panel :: proc() {
	s := &app.lod
	t := ui.theme
	if column(SPACE_3) {
		if panel_heading("Collision") {}
		mode := int(s.collision)
		if segmented("lod-collision", LOD_COLLISION_NAMES[:], &mode) {
			s.collision = domain.Collision_Mode(mode)
			s.collision_given = true
			s.stale = true
		}
		switch s.collision {
		case .Hulls:
			muted("Convex hulls hugging the model's concave parts (V-HACD): an arch keeps its opening, a chair the room under its seat. A model that fills its hull to within 10% gets that one hull, or a box.", SIZE_SMALL)
			lod_number_row("lod-hulls", "Hulls", "At most this many.", &s.hulls, fmt.tprintf("%d", domain.COLLISION_DEFAULTS.max_hulls))
			lod_number_row("lod-hull-vertices", "Vertices per hull", "At most this many each.", &s.hull_vertices, fmt.tprintf("%d", domain.COLLISION_DEFAULTS.max_vertices))
		case .Hull:
			muted("One convex hull around the whole model.", SIZE_SMALL)
			lod_number_row("lod-hull-vertices", "Vertices per hull", "At most this many.", &s.hull_vertices, fmt.tprintf("%d", domain.COLLISION_DEFAULTS.max_vertices))
		case .Box, .Sphere, .Capsule:
			muted("One shape fitted around the model.", SIZE_SMALL)
		case .None:
			session := lod_session()
			if session != nil && session.skinned {
				muted("A skinned model's collision is its ragdoll: make it with Ragdoll and hitboxes.", SIZE_SMALL)
			} else {
				muted("The model keeps its own collision.", SIZE_SMALL)
			}
		}
		if s.collision != .None {
			lod_number_row("lod-surface", "Surface", "Empty: guessed from each shape's materials (wood, metal, concrete…).", &s.surface, "guessed")
		}
		session := lod_session()
		result := lod_result()
		if session == nil || result == nil || len(result.shapes) == 0 {
			return
		}
		list := clay.ID("lod-shape-list")
		_, _ = list_keys(list, &s.selected_shape, len(result.shapes))
		if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
			rows := presenters.lod_shape_rows(session^, result^)
			for r, i in rows[1:] {
				id := clay.ID("lod-shape-row", u32(i))
				if clicked(id) {
					s.selected_shape = s.selected_shape == i ? -1 : i
				}
				if clay.UI(id)(list_row(id, s.selected_shape == i)) {
					if clay.UI()({layout = {sizing = {fixed(64), fit()}}}) {
						label(r[0], t.text, SIZE_SMALL, wrap = .None)
					}
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(r[1], t.text_muted, SIZE_SMALL, wrap = .None)
					}
					label(r[2], t.text_muted, SIZE_SMALL, .Mono, .None)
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
		if panel_heading("Output") {}
		vmdl_source := session != nil && session.source.kind == .VMDL
		if vmdl_source {
			mode := int(s.output_mode)
			if segmented("lod-output-mode", {"Into the model", "New model"}, &mode) {
				s.output_mode = Lod_Output_Mode(mode)
			}
		}
		if vmdl_source && s.output_mode == .Into_Model {
			muted("The levels are written as DMX files in a folder beside the model, and its RenderMeshList, LODGroupList and PhysicsShapeList are changed as ModelDoc writes them, replacing its own levels and collision; it is backed up first and nothing else in it changes.", SIZE_SMALL)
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
			muted("A new .vmdl that pulls the model in as a prefab and adds the levels and collision; the model itself is not changed. It must be in the model's project.", SIZE_SMALL)
		} else {
			muted("A new s&box model of this file (mesh, materials, textures) with its levels and collision, as retarget export makes one.", SIZE_SMALL)
		}
	}
}
