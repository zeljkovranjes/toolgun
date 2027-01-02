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
	list: List,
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
	// A file for each clip, in the formats that hold several.
	split_clips: bool,
	output:     Field,
	// The output is the one made up for the file, not the user's.
	suggested:  string,
	// The last project taken in (project_follow).
	seen:       int,
	clips:      [dynamic]bool,
	writing:    ^Job,
	written:    ^Job,
	// When that showed: a question, where files are in the way.
	written_at: u64,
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
	if !window_open(.Converter, "toolgun · Convert", size, {860, 560}) {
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
		c.request.progress = &job.progress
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
		s.written, s.writing, s.written_at = s.writing, nil, ui.last_frame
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

// replace names the files there that may be written over.
converter_write_start :: proc(replace: []string = nil) {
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
		replace   = job_strings(job, replace),
		split_clips = s.split_clips,
	}
	s.writing = job_go_reading(job, s.opened)
	windows[.Converter].again = true
}

@(private = "file")
converter_command :: proc() -> string {
	s := &app.converter
	return presenters.convert_command(s.path, strings.trim_space(field_text(&s.output)), s.model, converter_clip_names(), s.animation_only, s.split_clips && s.format != .BVH)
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
	case act(.Open):
		dialog_open_file(.Converter_File)
	case act(.Copy_Command):
		copy_text(converter_command())
	case act(.Main):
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
	if workbar() {
		open_button("converter-open", .Converter_File, .Converter)
		work_file(s.path)
	}
	work_status(s.writing != nil ? "Converting…" : converter_blocked())
	work_command(converter_command())
}

@(private = "file")
converter_main :: proc() {
	s := &app.converter
	t := ui.theme
	if clay.UI(clay.ID("converter-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.viewport}) {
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
			if s.opening != nil {
				view_says(fmt.tprintf("Reading %s…", filepath.base(s.path)))
			} else {
				empty_view("converter-drop", "Drop a file to convert", "FBX, BVH, glTF, GLB or MikuMikuDance PMX, PMD and VMD", .Converter_File)
			}
			return
		}
		body_id := clay.ID("converter-body")
		if clay.UI(body_id)({
			layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom},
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
	triangles, morphs := 0, 0
	for m in source.meshes {
		triangles += len(m.indices) / 3
		morphs += len(m.morphs)
	}
	// What there is none of is not told.
	parts := make([dynamic]string, context.temp_allocator)
	count :: proc(parts: ^[dynamic]string, n: int, one, many: string) {
		if n > 0 {
			append(parts, presenters.plural(n, one, many))
		}
	}
	append(&parts, session.kind)
	count(&parts, len(source.skeleton.bones), "bone", "bones")
	count(&parts, len(source.meshes), "mesh", "meshes")
	count(&parts, triangles, "triangle", "triangles")
	count(&parts, len(session.materials), "material", "materials")
	count(&parts, morphs, "morph", "morphs")
	muted(strings.join(parts[:], ", ", context.temp_allocator), SIZE_SMALL)
	if usecases.convert_needs_model(s.path) {
		if property_row("Model") {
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
	of := list_of(session.clips, "clip", "clips")
	of.tick = len(session.clips) > 1 ? proc(_: rawptr, i: int) -> ^bool {return &app.converter.clips[i]} : nil
	if v, open := list_open("converter-clips", &s.list, of); open {
		for i in v.rows {
			if list_entry(&v, i) {
				clip := &session.clips[i]
				list_name(&v, i, clip.name, fmt.tprintf("%.2f s", f32(max(clip.frames - 1, 0)) / clip.fps))
			}
		}
		list_shut(&v)
	}
}

@(private = "file")
converter_side :: proc() {
	s := &app.converter
	if side_panel("converter-side") {
		if side_scroll("converter-settings") {
			section_label("Convert to")
			names := make([]string, len(domain.Convert_Format), context.temp_allocator)
			for name, format in domain.CONVERT_NAMES {
				names[int(format)] = name
			}
			format := int(s.format)
			if choices("converter-format", names, &format) {
				s.format = domain.Convert_Format(format)
				converter_suggest()
			}
			if s.format == .GLTF {
				tip("The buffer and the textures are files beside it. A GLB holds them all.")
			}
			if s.format != .BVH {
				_ = check("converter-animation-only", "Animation only", &s.animation_only, hint = "Keeps the skeleton and the clips, without the mesh.")
				if converter_clip_count() > 1 {
					_ = check("converter-split-clips", "A file for each clip", &s.split_clips, hint = "Named after the clip. Stop keeps those that are done; stopped in one file, nothing is saved.")
				}
			} else if converter_clip_count() > 1 {
				muted("A BVH holds one motion: each clip is a file, named after it.", SIZE_SMALL)
			}
			if left := s.opened.converter.left[s.animation_only ? 1 : 0][s.format]; len(left) > 0 {
				if clay.UI()({layout = {sizing = {grow(), fixed(SPACE_1)}}}) {}
				section_label("Left out")
				for text in left {
					muted(text, SIZE_SMALL)
				}
			}
		}
		if side_foot() {
			converter_result_banner()
			_ = save_place("converter-output", &s.output, .Converter_Output)
			clips := converter_clip_count()
			if s.writing != nil {
				each := s.format == .BVH || s.split_clips
				if foot_work("converter-stop", "Converting", usecases.progress_count(&s.writing.progress), each ? clips : 0) {
					usecases.progress_cancel(&s.writing.progress)
				}
				return
			}
			foot_state()
			if main_button("converter-write", clips > 1 ? fmt.tprintf("Convert %d clips", clips) : "Convert", enabled = converter_blocked() == "" && s.writing == nil) {
				converter_write_start()
			}
		}
	}
}

// What the last conversion made, or why it failed.
@(private = "file")
converter_result_banner :: proc() {
	s := &app.converter
	job := s.written
	if job == nil {
		return
	}
	text, file := job.error, ""
	notes: []string
	if job.ok {
		written := job.converter.written
		text, file, notes = fmt.tprintf("Saved %s", presenters.convert_result(written)), written.files[0], written.notes
		if usecases.progress_cancelled(&job.progress) {
			asked := len(job.converter.request.clips)
			if asked == 0 {
				asked = len(job.reads[0].converter.session.clips)
			}
			text = fmt.tprintf("Stopped: %s of %s saved", presenters.thousands(written.clips), presenters.plural(asked, "clip", "clips"))
		}
	}
	if result_notice("converter-result", job.ok, text, file, notes, saved = &job.saved) {
		job_drop(&s.written)
	} else if there := job.converter.written.existing; len(there) > 0 && job.converter.request.to == strings.trim_space(field_text(&s.output)) {
		// Only what was named is replaced: another name is asked about again.
		if button("converter-replace", len(there) > 1 ? fmt.tprintf("Replace all %d", len(there)) : "Replace it") && answer_counts(s.written_at) {
			converter_write_start(there)
		}
		if hovered(clay.ID("converter-replace")) {
			tooltip("What is there now is kept beside it as a .bak file.", .Regular)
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
	return shot.path != "" && shot.asked == .Converter && converter_shot.phase < 2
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
