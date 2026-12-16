package main

import "core:strings"
import "core:sync"

import "../formats/model"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Unreal importer's window: the asset browser every importer shares
// (importer_browser.odin) over a project's or a cooked game's packages with
// the editor's thumbnails, how a cooked game is opened (engine version,
// mappings, AES keys) and a project's engine folder, and the import
// `toolgun import unreal` makes. Opening, thumbnails and the import run on
// jobs.

Unreal_Job :: struct {
	path:    string,
	open:    usecases.Unreal_Open_Options,
	src:     usecases.Unreal_Source,
	// Thumbnails: the assets asked for and each one's image (empty for
	// none); ready[k] set once done.
	indices: []int,
	thumbs:  []model.Image,
	ready:   []bool,
	request: usecases.Unreal_Import_Request,
	result:  usecases.Unreal_Import_Result,
}

Unreal_State :: struct {
	using workspace: Import_Workspace,
	// How a source opens: a project's engine folder; a cooked game's engine
	// version, mappings and keys.
	engine_dir:    Field,
	engine:        Field,
	mappings:      Field,
	keys:          Field,
}

unreal_open_window :: proc() {
	s := &app.unreal
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Unreal, "toolgun · Unreal importer", size, {720, 480}) {
		return
	}
	if windows[.Unreal].focus == 0 {
		windows[.Unreal].focus = clay.ID("unreal-open-file").id
	}
	if s.started {
		return
	}
	s.started = true
	s.browser.name = "unreal"
	context.allocator = windows[.Unreal].ctx.allocator
	s.cursor = -1
	if project := app.project.path; project != "" {
		field_set(&s.output, project)
	}
}

unreal_window_closed :: proc() {
	import_release(&app.unreal.workspace)
	app.unreal = {}
}

unreal_busy :: proc() -> bool {
	s := &app.unreal
	return jobs_busy(s.opening, s.thumbing, s.importing) || unreal_shot_pending()
}

// The source opened, once read.
unreal_source :: proc() -> ^usecases.Unreal_Source {
	s := &app.unreal
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.unreal.src
}

// How the side panel says to open a source.
@(private = "file")
unreal_open_options :: proc(job: ^Job = nil) -> (o: usecases.Unreal_Open_Options) {
	s := &app.unreal
	text :: proc(job: ^Job, f: ^Field) -> string {
		t := strings.trim_space(field_text(f))
		return job != nil ? job_text(job, t) : t
	}
	o.engine = text(job, &s.engine)
	o.engine_dir = text(job, &s.engine_dir)
	o.mappings = text(job, &s.mappings)
	keys := make([dynamic]string, job != nil ? job_allocator(job) : context.temp_allocator)
	for k in strings.split(strings.trim_space(field_text(&s.keys)), ",", context.temp_allocator) {
		if t := strings.trim_space(k); t != "" {
			append(&keys, job != nil ? job_text(job, t) : t)
		}
	}
	o.keys = keys[:]
	return
}

unreal_open_source :: proc(path: string) {
	s := &app.unreal
	import_source_begin(&s.workspace, path)
	job := job_new(.Unreal_Open)
	job.unreal.path = job_text(job, path)
	job.unreal.open = unreal_open_options(job)
	s.opening = job_go(job)
	windows[.Unreal].again = true
}

unreal_dialog_answer :: proc(purpose: Dialog, paths: []string) {
	s := &app.unreal
	if len(paths) == 0 {
		return
	}
	#partial switch purpose {
	case .Unreal_File, .Unreal_Folder:
		unreal_open_source(paths[0])
	case .Unreal_Output:
		field_set(&s.output, paths[0])
	case .Unreal_Mappings:
		field_set(&s.mappings, paths[0])
	case .Unreal_Engine:
		field_set(&s.engine_dir, paths[0])
	}
	windows[.Unreal].again = true
}

unreal_job_run :: proc(job: ^Job, s: usecases.Services) {
	u := &job.unreal
	#partial switch job.kind {
	case .Unreal_Open:
		u.src, job.error = usecases.unreal_open(s, u.path, u.open, job_log(job), &job.progress)
		job.ok = job.error == ""
	case .Unreal_Thumbs:
		src := &job.reads[0].unreal.src
		for index, k in u.indices {
			if usecases.progress_cancelled(&job.progress) {
				return
			}
			if img, ok := usecases.unreal_thumbnail_image(s, src.catalog.assets[index], BROWSER_THUMB_PIXELS); ok {
				u.thumbs[k] = img
			}
			sync.atomic_store(&u.ready[k], true)
			wake()
		}
		job.ok = true
	case .Unreal_Import:
		src := &job.reads[0].unreal.src
		u.result, job.error = usecases.unreal_import(s, src, u.request, job_log(job), &job.progress)
		job.ok = job.error == "" && len(u.result.errors) == 0
		if job.error == "" && len(u.result.errors) > 0 {
			job.error = strings.join(u.result.errors[:], "\n")
		}
	}
}

@(private = "file")
unreal_poll :: proc() {
	s := &app.unreal
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			job_drop(&s.thumbing)
			job_drop(&s.imported)
			job_drop(&s.opened)
			s.opened, s.opening = s.opening, nil
			browser_open(&s.browser, len(unreal_source().catalog.assets))
		} else {
			s.error = strings.clone(s.opening.error, ui.ctx.allocator)
			job_drop(&s.opening)
		}
	}
	if s.importing != nil && job_done(s.importing) {
		job_drop(&s.imported)
		s.imported, s.importing = s.importing, nil
	}
	if unreal_source() == nil {
		return
	}
	if s.thumbing != nil && job_done(s.thumbing) {
		u := &s.thumbing.unreal
		browser_thumbs_made(&s.browser, u.indices, u.thumbs, u.ready)
		job_drop(&s.thumbing)
		windows[.Unreal].again = true
	}
	if s.thumbing != nil {
		clear(&s.wanted)
		return
	}
	if asked := browser_thumbs_wanted(&s.browser); len(asked) > 0 {
		job := job_new(.Unreal_Thumbs)
		allocator := job_allocator(job)
		job.unreal.indices = make([]int, len(asked), allocator)
		copy(job.unreal.indices, asked)
		job.unreal.thumbs = make([]model.Image, len(asked), allocator)
		job.unreal.ready = make([]bool, len(asked), allocator)
		s.thumbing = job_go_reading(job, s.opened)
	}
}

@(private = "file")
unreal_chosen :: proc() -> []string {
	src := unreal_source()
	if src == nil {
		return nil
	}
	ids, _ := browser_chosen(&app.unreal.browser, &src.catalog)
	return ids
}

@(private = "file")
unreal_command :: proc() -> string {
	s := &app.unreal
	to := strings.trim_space(field_text(&s.output))
	src := unreal_source()
	if src == nil {
		return presenters.unreal_import_command(s.source, unreal_open_options(), nil, browser_filter(&s.browser), false, to)
	}
	ids, all_shown := browser_chosen(&s.browser, &src.catalog, for_command = true)
	return presenters.unreal_import_command(src.path, src.options, ids, browser_filter(&s.browser), all_shown, to)
}

unreal_import_start :: proc() {
	s := &app.unreal
	if s.importing != nil || import_blocked(&s.workspace) != "" {
		return
	}
	job := job_new(.Unreal_Import)
	job.unreal.request = {to = job_text(job, strings.trim_space(field_text(&s.output))), assets = job_strings(job, unreal_chosen())}
	job_drop(&s.imported)
	s.importing = job_go_reading(job, s.opened)
	windows[.Unreal].again = true
}

// ---- the window -------------------------------------------------------------------------------

unreal_frame :: proc() {
	unreal_poll()
	unreal_shot_drive()
	s := &app.unreal
	view := Import_View {
		title       = "Unreal",
		file        = .Unreal_File,
		folder      = .Unreal_Folder,
		destination = .Unreal_Output,
		file_text   = "Drop a .uproject, a .pak or a .utoc file.",
		folder_text = "Open a project, a Content folder or a cooked game folder.",
		source_text = "Cooked games with unversioned properties need a .usmap file.",
		open        = unreal_open_source,
		run         = unreal_import_start,
		command     = unreal_command,
		options     = unreal_options,
	}
	if src := unreal_source(); src != nil {
		view.catalog, view.path, view.seconds = &src.catalog, src.path, src.seconds
		view.version = src.engine
	}
	import_frame(&s.workspace, view)
}

@(private = "file")
unreal_options :: proc() {
	s := &app.unreal
	width := browser_side_width() - 2 * SPACE_3
	if disclosure("unreal-engine-folder", "Project engine", &s.hide_engine) {
		if import_properties() {
			if row() {
				heading("Engine folder")
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if button("unreal-engine-choose", "Choose…") {
					dialog_open_folder(.Unreal_Engine)
				}
			}
			_ = field("unreal-engine-dir", &s.engine_dir, "Auto-detect beside project", width = width, path = true)
			muted("Use UE_5.x/Engine for shared materials and meshes.", SIZE_SMALL)
		}
	}
	if disclosure("unreal-options", "Cooked game", &s.hide_options) {
		if import_properties() {
			if row() {
				muted("Version")
				_ = field("unreal-engine", &s.engine, "Auto-detect, e.g. 5.0")
			}
			if row() {
				heading("Mappings")
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if button("unreal-mappings-choose", "Choose…") {
					dialog_open_file(.Unreal_Mappings)
				}
			}
			_ = field("unreal-mappings", &s.mappings, "Unversioned properties (.usmap)", width = width, path = true)
			heading("AES keys")
			_ = field("unreal-keys", &s.keys, "[GUID:]0xKEY, …", width = width)
			muted("Reload (F5) to apply changes.", SIZE_SMALL)
		}
	}
}
