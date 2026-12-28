package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The file converter's window: an FBX, BVH, glTF, GLB or MikuMikuDance file,
// what is in it, and the file it becomes, as `toolgun convert` makes it, with
// what that cannot hold said before it is written. Reading and writing run on
// jobs.

// What a converter job takes and gives.
Converter_Job :: struct {
	model:   string,
	session: usecases.Conversion,
	// Whole, and with the animation only.
	left:    [2][domain.Convert_Format][]string,
	request: usecases.Conversion_Request,
	written: usecases.Conversion_Written,
}

Converter_State :: struct {
	started:    bool,
	path:       string,
	// The model an MMD motion moves, "" for the one beside it.
	model:      string,
	opening:    ^Job,
	// The job the file was read by, kept while it is shown.
	opened:     ^Job,
	open_error: string,
	format:     domain.Convert_Format,
	animation_only: bool,
	output:     Field,
	// The output is the one made up for the file, not the user's.
	suggested:  string,
	// The last project taken in (project_follow).
	seen:       int,
	clips:      [dynamic]bool,
	writing:    ^Job,
	written:    ^Job,
	closed:     struct {
		clips: bool,
	},
}

converter_files := [2]sdl.DialogFileFilter {
	{name = "FBX, BVH, glTF, GLB, MMD (PMX, PMD, VMD)", pattern = "fbx;bvh;gltf;glb;vrm;pmx;pmd;vmd;vpd"},
	{name = "All files", pattern = "*"},
}

converter_models := [1]sdl.DialogFileFilter{{name = "MMD model (PMX or PMD)", pattern = "pmx;pmd"}}

converter_outputs := [domain.Convert_Format][1]sdl.DialogFileFilter {
	.FBX  = {{name = "FBX", pattern = "fbx"}},
	.GLB  = {{name = "GLB", pattern = "glb"}},
	.GLTF = {{name = "glTF", pattern = "gltf"}},
	.BVH  = {{name = "BVH", pattern = "bvh"}},
}

converter_open_window :: proc() {
	s := &app.converter
	size := [2]i32{960, 680}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Converter, "toolgun · File converter", size, {640, 440}) {
		return
	}
	if windows[.Converter].focus == 0 {
		windows[.Converter].focus = clay.ID("converter-open").id
	}
	s.started = true
}

converter_window_closed :: proc() {
	s := &app.converter
	job_drop(&s.opening)
	job_drop(&s.opened)
	job_drop(&s.writing)
	job_drop(&s.written)
	delete(s.clips)
	s^ = {}
}

converter_busy :: proc() -> bool {
	s := &app.converter
	return jobs_busy(s.opening, s.writing) || converter_shot_pending()
}

// The file shown, once read.
converter_session :: proc() -> ^usecases.Conversion {
	s := &app.converter
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.converter.session
}

// Opens a file, or with a motion open, its model.
converter_open_file :: proc(path: string, model := "") {
	s := &app.converter
	job_drop(&s.opening)
	s.path = strings.clone(path, ui.ctx.allocator)
	s.model = strings.clone(model, ui.ctx.allocator)
	job := job_new(.Converter_Open)
	job.path = job_text(job, path)
	job.converter.model = job_text(job, model)
	s.opening = job_go(job)
	s.open_error = ""
	windows[.Converter].again = true
}

converter_drop :: proc(path: string) {
	s := &app.converter
	extension := strings.to_lower(filepath.ext(path), context.temp_allocator)
	if s.path != "" && usecases.convert_needs_model(s.path) && (extension == ".pmx" || extension == ".pmd") {
		converter_open_file(s.path, path)
		return
	}
	converter_open_file(path)
}

converter_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.converter
	#partial switch purpose {
	case .Converter_File:
		converter_open_file(path)
	case .Converter_Model:
		converter_open_file(s.path, path)
	case .Converter_Output:
		out := path
		if format, known := domain.convert_format_of(out); known {
			s.format = format
		} else {
			out = strings.concatenate({out, domain.CONVERT_EXTENSIONS[s.format]}, context.temp_allocator)
		}
		field_set(&s.output, out)
	}
	windows[.Converter].again = true
}

converter_job_run :: proc(job: ^Job, s: usecases.Services) {
	c := &job.converter
	#partial switch job.kind {
	case .Converter_Open:
		c.session, job.error = usecases.convert_open(s, job.path, c.model)
		if job.error == "" {
			for &lists, only in c.left {
				for &left, format in lists {
					left = usecases.convert_left_out(&c.session, format, only == 1)
				}
			}
		}
	case .Converter_Write:
		c.written, job.error = usecases.convert_write(s, &job.reads[0].converter.session, c.request)
	}
	job.ok = job.error == ""
}

@(private = "file")
converter_poll :: proc() {
	s := &app.converter
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			job_drop(&s.opened)
			job_drop(&s.written)
			s.opened, s.opening = s.opening, nil
			session := converter_session()
			clear(&s.clips)
			for _ in session.clips {
				append(&s.clips, true)
			}
			// A file is not made into what it is.
			if own, known := domain.convert_format_of(s.path); known && own == s.format {
				s.format = own == .FBX ? .GLB : .FBX
			}
			converter_suggest()
			if len(session.source.meshes) > 0 {
				project_model_opened(s.path, bones = len(session.source.skeleton.bones) > 0)
			}
		} else {
			project_model_failed(s.path)
			s.open_error = strings.clone(s.opening.error, ui.ctx.allocator)
			job_drop(&s.opened)
			job_drop(&s.opening)
		}
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.written)
		s.written, s.writing = s.writing, nil
		if session := converter_session(); s.written.ok && session != nil && s.written.converter.written.meshes > 0 {
			project_model_wrote(s.written.converter.written.files[0], bones = len(session.source.skeleton.bones) > 0)
		}
	}
	converter_follow()
}

// Files with a mesh the converter reads.
@(private = "file")
CONVERTER_MODELS := [?]string{".fbx", ".glb", ".gltf", ".vrm", ".pmx", ".pmd"}

// Another project was opened in Toolgun.
@(private = "file")
converter_follow :: proc() {
	s := &app.converter
	if converter_busy() || !project_model_ready() {
		return
	}
	if _, changed := project_follow(&s.seen); !changed {
		return
	}
	if converter_session() != nil {
		project_fill(&s.output, &s.suggested, converter_default_output())
	} else if model := project_model(CONVERTER_MODELS[:], bones = false); model != "" {
		converter_open_file(model)
	}
}

@(private = "file")
converter_default_output :: proc() -> string {
	s := &app.converter
	return project_output(s.path, filepath.stem(s.path), domain.CONVERT_EXTENSIONS[s.format])
}

// The new file's path for the format, unless the user named another.
@(private = "file")
converter_suggest :: proc() {
	s := &app.converter
	current := strings.trim_space(field_text(&s.output))
	extension := domain.CONVERT_EXTENSIONS[s.format]
	if current == "" || current == s.suggested {
		project_fill(&s.output, &s.suggested, converter_default_output())
	} else if _, known := domain.convert_format_of(current); known {
		field_set(&s.output, strings.concatenate({current[:len(current) - len(filepath.ext(current))], extension}, context.temp_allocator))
	}
}

@(private = "file")
converter_blocked :: proc() -> string {
	s := &app.converter
	session := converter_session()
	switch {
	case s.opening != nil:
		return "Reading the file…"
	case session == nil:
		return "Open a file first."
	case s.format == .BVH && len(session.source.skeleton.bones) == 0:
		return "The file has no skeleton, and a BVH holds nothing else."
	case s.animation_only && len(session.source.skeleton.bones) == 0:
		return "The file has no skeleton, so there is no animation to keep without its mesh."
	}
	out := strings.trim_space(field_text(&s.output))
	if out == "" {
		return "Name the new file."
	}
	if format, known := domain.convert_format_of(out); !known || format != s.format {
		return fmt.tprintf("The new file must be a %s.", domain.CONVERT_EXTENSIONS[s.format])
	}
	if out == s.path {
		return "The new file is the one being converted. Choose another name."
	}
	if len(s.clips) > 0 && converter_clip_count() == 0 && (s.animation_only || len(session.source.meshes) == 0) {
		return "Choose a clip."
	}
	return ""
}

@(private = "file")
converter_clip_count :: proc() -> (n: int) {
	for on in app.converter.clips {
		n += on ? 1 : 0
	}
	return
}

// The clips chosen, nil for all of them.
@(private = "file")
converter_clip_names :: proc(allocator := context.temp_allocator) -> []string {
	s := &app.converter
	session := converter_session()
	if session == nil || converter_clip_count() == len(s.clips) {
		return nil
	}
	names := make([dynamic]string, allocator)
	for on, i in s.clips {
		if on {
			append(&names, strings.clone(session.clips[i].name, allocator))
		}
	}
	return names[:]
}

converter_write_start :: proc(overwrite := false) {
	s := &app.converter
	if s.writing != nil || converter_blocked() != "" {
		return
	}
	job := job_new(.Converter_Write)
	job.converter.request = {
		to        = job_text(job, strings.trim_space(field_text(&s.output))),
		clips     = converter_clip_names(job_allocator(job)),
		no_clips  = len(s.clips) > 0 && converter_clip_count() == 0,
		animation_only = s.animation_only,
		overwrite = overwrite,
	}
	s.writing = job_go_reading(job, s.opened)
	windows[.Converter].again = true
}

@(private = "file")
converter_command :: proc() -> string {
	s := &app.converter
	return presenters.convert_command(s.path, strings.trim_space(field_text(&s.output)), s.model, converter_clip_names(), s.animation_only)
}

// ---- the window -------------------------------------------------------------------------------

converter_frame :: proc() {
	converter_poll()
	converter_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		converter_drop(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Converter_File)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(converter_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		converter_write_start()
	}
	t := ui.theme
	if clay.UI(clay.ID("converter-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		converter_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			s := &app.converter
			if row, _ := model_list_dock(.Converter, s.path, converter_session() == nil && s.opening == nil); row != nil {
				converter_open_file(row.path)
			}
			converter_main()
			if converter_session() != nil {
				converter_side()
			}
		}
	}
}

@(private = "file")
converter_header :: proc() {
	s := &app.converter
	blocked := converter_blocked()
	busy := s.writing != nil
	if workbar(s.path) {
		if button("converter-open", "Open…") {
			dialog_open_file(.Converter_File)
		}
		model_list_button(.Converter)
		if button("converter-write", busy ? "Converting…" : "Convert", .Primary, enabled = blocked == "" && !busy) {
			converter_write_start()
		}
		if hovered(clay.ID("converter-write")) {
			tooltip(blocked != "" ? blocked : "Convert · Ctrl+Enter", .Regular)
		}
	}
	session := converter_session()
	work_status(busy ? "Converting…" : blocked, session != nil ? presenters.convert_contents(session) : "")
	work_command(converter_command())
}

@(private = "file")
converter_main :: proc() {
	s := &app.converter
	t := ui.theme
	if clay.UI(clay.ID("converter-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.viewport}) {
		converter_result_banner()
		if s.open_error != "" {
			if banner(.Error) {
				glyph(.Error)
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
					body(s.open_error)
					if usecases.convert_needs_model(s.path) {
						if button("converter-error-model", "Choose model…") {
							dialog_open_file(.Converter_Model)
						}
					}
				}
			}
		}
		session := converter_session()
		if row, shown := model_list_main(.Converter, s.path, session == nil && s.opening == nil); shown {
			if row != nil {
				converter_open_file(row.path)
			}
			return
		}
		if session == nil {
			if clay.UI(clay.ID("converter-drop"))({
				layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
				backgroundColor = ui.dragging ? t.selection : t.viewport,
			}) {
				if s.opening != nil {
					muted(fmt.tprintf("Reading %s…", filepath.base(s.path)))
				} else {
					heading("Drop a file to convert it")
					muted("FBX, BVH, glTF, GLB, or MikuMikuDance PMX, PMD and VMD", SIZE_SMALL)
					if button("converter-drop-open", "Open file…") {
						dialog_open_file(.Converter_File)
					}
					muted("Ctrl+O", SIZE_SMALL)
				}
			}
			return
		}
		body_id := clay.ID("converter-body")
		if clay.UI(body_id)({
			layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			converter_contents(session)
			if len(session.clips) > 0 && disclosure("converter-clips-section", "Clips", &s.closed.clips) {
				converter_clip_list(session)
			}
		}
	}
}

@(private = "file")
converter_contents :: proc(session: ^usecases.Conversion) {
	s := &app.converter
	source := &session.source
	section_label("In the file")
	triangles, morphs := 0, 0
	for m in source.meshes {
		triangles += len(m.indices) / 3
		morphs += len(m.morphs)
	}
	rows := make([dynamic][]string, context.temp_allocator)
	line :: proc(rows: ^[dynamic][]string, name, value: string) {
		r := make([]string, 2, context.temp_allocator)
		r[0], r[1] = name, value
		append(rows, r)
	}
	line(&rows, "Kind", session.kind)
	line(&rows, "Bones", len(source.skeleton.bones) > 0 ? fmt.tprintf("%d", len(source.skeleton.bones)) : "none")
	line(&rows, "Meshes", len(source.meshes) > 0 ? fmt.tprintf("%d, %d triangles", len(source.meshes), triangles) : "none")
	line(&rows, "Materials", len(session.materials) > 0 ? fmt.tprintf("%d", len(session.materials)) : "none")
	if morphs > 0 {
		line(&rows, "Morphs", fmt.tprintf("%d", morphs))
	}
	key_values(rows[:], mono_values = false, label_width = 88)
	if usecases.convert_needs_model(s.path) {
		if row() {
			label("Model", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
			cell := clay.ID("converter-model-cell")
			if clay.UI(cell)({layout = {sizing = {grow(), fit()}}}) {
				label(elide(filepath.base(source.companion), .Regular, pxu(SIZE_SMALL), element_width(cell)), ui.theme.text, SIZE_SMALL, wrap = .None)
			}
			if button("converter-model", "Change…") {
				dialog_open_file(.Converter_Model)
			}
		}
	}
}

@(private = "file")
converter_clip_list :: proc(session: ^usecases.Conversion) {
	s := &app.converter
	t := ui.theme
	if len(session.clips) > 1 {
		if row() {
			if link("converter-clips-all", "All", size = SIZE_SMALL) {
				for &on in s.clips {
					on = true
				}
			}
			if link("converter-clips-none", "None", size = SIZE_SMALL) {
				for &on in s.clips {
					on = false
				}
			}
		}
	}
	for clip, i in session.clips {
		if row(SPACE_2) {
			checkbox("converter-clip", &s.clips[i], index = u32(i))
			cell := clay.ID("converter-clip-name", u32(i))
			if clay.UI(cell)({layout = {sizing = {grow(), fit()}}}) {
				label(elide(clip.name, .Regular, pxu(SIZE_SMALL), element_width(cell)), t.text, SIZE_SMALL, wrap = .None)
			}
			label(fmt.tprintf("%.2f s · %g fps", f32(max(clip.frames - 1, 0)) / clip.fps, clip.fps), t.text_muted, SIZE_SMALL, .Mono, .None)
		}
	}
}

@(private = "file")
converter_side :: proc() {
	s := &app.converter
	t := ui.theme
	if clay.UI(clay.ID("converter-side"))(mesh_dock()) {
		section_label("Convert to")
		names := make([]string, len(domain.Convert_Format), context.temp_allocator)
		for name, format in domain.CONVERT_NAMES {
			names[int(format)] = name
		}
		format := int(s.format)
		if segmented("converter-format", names, &format) {
			s.format = domain.Convert_Format(format)
			converter_suggest()
		}
		if row() {
			label("Animation only", s.format == .BVH ? t.text_muted : t.text, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			toggle("converter-animation-only", &s.animation_only, enabled = s.format != .BVH)
		}
		muted(s.format == .BVH ? "A BVH never has a mesh." : "Keeps the skeleton and the clips, without the mesh.", SIZE_SMALL)
		label("New file", t.text_muted, SIZE_SMALL, wrap = .None)
		if row() {
			_ = field("converter-output", &s.output, "file.fbx", path = true)
			if button("converter-output-choose", "Choose…") {
				dialog_save_file(.Converter_Output)
			}
		}
		if s.format == .BVH && converter_clip_count() > 1 {
			muted("A BVH holds one motion: each clip is a file, named after it.", SIZE_SMALL)
		} else if s.format == .GLTF {
			muted("The buffer and the textures are files beside it. A GLB holds them all.", SIZE_SMALL)
		}
		section_label("Left out")
		left := s.opened.converter.left[s.animation_only ? 1 : 0][s.format]
		if len(left) == 0 {
			muted("Nothing: the new file holds all of it.", SIZE_SMALL)
		}
		for text in left {
			label(text, t.text_muted, SIZE_SMALL)
		}
	}
}

// What the last conversion made, or why it failed.
@(private = "file")
converter_result_banner :: proc() {
	s := &app.converter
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
					if strings.has_suffix(job.error, " already exists.") && button("converter-replace", "Replace it") {
						converter_write_start(overwrite = true)
					}
					if button("converter-result-dismiss", "Dismiss") {
						job_drop(&s.written)
					}
				}
			}
		}
		return
	}
	written := job.converter.written
	if banner(.Success) {
		glyph(.Success)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			body(fmt.tprintf("Wrote %s", presenters.convert_result(written)))
			for f, i in written.files {
				if i == 4 && len(written.files) > 5 {
					label(fmt.tprintf("and %d more", len(written.files) - 4), t.text_muted, SIZE_SMALL)
					break
				}
				label(elide(f, .Mono, pxu(SIZE_SMALL), max(px(120), element_width(clay.ID("converter-main")) - px(64)), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			for n in written.notes {
				label(n, t.text_muted, SIZE_SMALL)
			}
			if row() {
				if button("converter-result-show", show_in_file_manager_label()) {
					open_path(filepath.dir(written.files[0]))
				}
				if button("converter-result-dismiss", "Dismiss") {
					job_drop(&s.written)
				}
			}
		}
	}
}

// ---- pictures (--screenshot --window convert) ---------------------------------------------------

//   --convert-file PATH, --convert-model PATH, --convert-to PATH, --convert-write on,
//   --convert-animation-only on
@(private = "file")
converter_shot: struct {
	file, model, to, write, animation_only: string,
	phase: int,
}

converter_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--convert-file":
		converter_shot.file = value
	case "--convert-model":
		converter_shot.model = value
	case "--convert-to":
		converter_shot.to = value
	case "--convert-animation-only":
		converter_shot.animation_only = value
	case "--convert-write":
		converter_shot.write = value
	}
}

converter_shot_start :: proc() {
	if shot.window == .Converter {
		converter_open_window()
		converter_shot.phase = converter_shot.file == "" ? 2 : 0
	}
}

@(private = "file")
converter_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Converter && converter_shot.phase < 2
}

@(private = "file")
converter_shot_drive :: proc() {
	if !converter_shot_pending() {
		return
	}
	s := &app.converter
	switch converter_shot.phase {
	case 0:
		converter_open_file(converter_shot.file, converter_shot.model)
		converter_shot.phase = 1
	case 1:
		if s.opening != nil {
			return
		}
		converter_shot.phase = 2
		if converter_shot.to != "" {
			converter_dialog_answer(.Converter_Output, converter_shot.to)
		}
		s.animation_only = converter_shot.animation_only == "on"
		if converter_shot.write == "on" {
			converter_write_start()
		}
	}
	windows[.Converter].again = true
}
