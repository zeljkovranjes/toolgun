package main

import "core:fmt"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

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
	started:       bool,
	source:        string,
	opening:       ^Job,
	opened:        ^Job,
	thumbing:      ^Job,
	importing:     ^Job,
	imported:      ^Job,
	error:         string,
	using browser: Browser,
	output:        Field,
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
	s.cursor = -1
	if project := app.project.path; project != "" {
		field_set(&s.output, project)
	}
}

unreal_window_closed :: proc() {
	browser_textures_free(&app.unreal.browser)
}

unreal_busy :: proc() -> bool {
	s := &app.unreal
	return jobs_collect(s.opening, s.thumbing, s.importing) || unreal_shot_pending()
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
	job_drop(&s.opening)
	s.error = ""
	delete(s.source)
	s.source = strings.clone(path, ui.ctx.allocator)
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
	ids, all_shown := browser_chosen(&s.browser, &src.catalog)
	return presenters.unreal_import_command(src.path, src.options, ids, browser_filter(&s.browser), all_shown, to)
}

@(private = "file")
unreal_blocked :: proc() -> string {
	s := &app.unreal
	src := unreal_source()
	switch {
	case s.opening != nil:
		return "Opening the source…"
	case src == nil:
		return s.error != "" ? s.error : "Open an Unreal project or a cooked game first."
	case len(src.catalog.assets) == 0:
		return "The source holds no assets."
	case strings.trim_space(field_text(&s.output)) == "":
		return "Choose where to write: an s&box project, or a folder in its Assets."
	case len(unreal_chosen()) == 0:
		return "Choose the assets to import: tick them, or Select all shown (Ctrl+A)."
	}
	return ""
}

unreal_import_start :: proc() {
	s := &app.unreal
	if s.importing != nil || unreal_blocked() != "" {
		return
	}
	job := job_new(.Unreal_Import)
	allocator := job_allocator(job)
	ids := unreal_chosen()
	copied := make([]string, len(ids), allocator)
	for id, i in ids {
		copied[i] = job_text(job, id)
	}
	job.unreal.request = {to = job_text(job, strings.trim_space(field_text(&s.output))), assets = copied}
	job_drop(&s.imported)
	s.importing = job_go_reading(job, s.opened)
	windows[.Unreal].again = true
}

// ---- the window -------------------------------------------------------------------------------

unreal_frame :: proc() {
	unreal_poll()
	unreal_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		unreal_open_source(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	s := &app.unreal
	src := unreal_source()
	switch {
	case key_pressed(sdl.K_W, CTRL):
		window_close(.Unreal)
		return
	case key_pressed(sdl.K_O, CTRL + SHIFT):
		dialog_open_folder(.Unreal_Folder)
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Unreal_File)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(unreal_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		unreal_import_start()
	case key_pressed(sdl.K_A, CTRL):
		if src != nil {
			browser_select_shown(&s.browser, &src.catalog, true)
		}
	case key_pressed(sdl.K_F5):
		if s.source != "" {
			unreal_open_source(s.source)
		}
	}
	t := ui.theme
	if clay.UI(clay.ID("unreal-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		unreal_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if browser_folders_shown(src != nil) {
				browser_folders(&s.browser, &src.catalog)
			}
			unreal_main()
			unreal_side()
		}
	}
}

@(private = "file")
unreal_room :: proc() -> f32 {
	return browser_room(unreal_source() != nil)
}

@(private = "file")
unreal_summary :: proc() -> string {
	src := unreal_source()
	if src == nil {
		return "Unreal projects and cooked games, to s&box models with LODs and collision, ragdolls, materials, animations and scenes."
	}
	return fmt.tprintf("%s · %s · opened in %.2f s", src.catalog.kind, presenters.importer_counts(&src.catalog), src.seconds)
}

@(private = "file")
unreal_header :: proc() {
	s := &app.unreal
	t := ui.theme
	blocked := unreal_blocked()
	busy := s.importing != nil
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			title("Unreal importer")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(unreal_summary(), t.text_muted, SIZE_SMALL)
			}
			if blocked != "" && !busy {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(ui.width / ui.scale >= WIDE_LAYOUT ? 300 : 180)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			chosen := len(unreal_chosen())
			text := busy ? "Importing…" : (chosen > 0 ? fmt.tprintf("Import %d", chosen) : "Import")
			if button("unreal-import", text, .Primary, enabled = blocked == "" && !busy) {
				unreal_import_start()
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command_line("unreal-copy-command", unreal_command())
	}
}

@(private = "file")
unreal_main :: proc() {
	s := &app.unreal
	t := ui.theme
	if clay.UI(clay.ID("unreal-main"))({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom}}) {
		unreal_source_row()
		unreal_result()
		if s.error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("unreal-error", s.error)
			}
		}
		src := unreal_source()
		if src == nil {
			if s.opening != nil {
				progress_bar(-1)
				muted(unreal_opening_line(), SIZE_SMALL)
			} else if s.error == "" {
				browser_empty(&s.browser, "Open an Unreal project (its .uproject or folder) or a folder of its Content, or a cooked game's folder, .pak or .utoc (read with CUE4Parse; a game with unversioned properties needs its mappings, set on the right). Drop one here, or use Open file… (Ctrl+O) or Open folder… (Ctrl+Shift+O).")
			}
			return
		}
		room := unreal_room()
		browser_filters(&s.browser, &src.catalog, room)
		browser_list(&s.browser, &src.catalog, room, "Click a row to look at it; Ctrl+click or Space chooses it, Shift+click chooses a range. Grey rows (audio, blueprints, other) are listed but not imported.")
		// A note can hold a long path without spaces (the mappings file): clipped so its
		// width never pushes the side panel out of the window.
		for n, i in src.catalog.notes {
			if clay.UI(clay.ID("unreal-note", u32(i)))({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
				label(n, t.text_muted, SIZE_SMALL)
			}
		}
	}
}

// What opening is doing: the reader's last line.
@(private = "file")
unreal_opening_line :: proc() -> string {
	job := app.unreal.opening
	sync.mutex_lock(&job.log_lock)
	defer sync.mutex_unlock(&job.log_lock)
	if len(job.log) > 0 {
		return fmt.tprintf("Opening %s: %s", app.unreal.source, job.log[len(job.log) - 1].text)
	}
	return fmt.tprintf("Opening %s…", app.unreal.source)
}

@(private = "file")
unreal_source_row :: proc() {
	s := &app.unreal
	t := ui.theme
	if row(SPACE_2) {
		if button("unreal-open-file", "Open file…") {
			dialog_open_file(.Unreal_File)
		}
		if button("unreal-open-folder", "Open folder…") {
			dialog_open_folder(.Unreal_Folder)
		}
		if s.source != "" {
			// The path takes what the buttons leave, cut at the start.
			used := browser_button_width("Open file…") + browser_button_width("Open folder…") + browser_button_width("Open again") + 3 * px(SPACE_2)
			browser_cut("unreal-source", 0, s.source, SIZE_SMALL, max(unreal_room() - used / ui.scale, 80), t.text, font = .Mono, from_start = true)
			if button("unreal-reopen", "Open again", enabled = s.opening == nil) {
				unreal_open_source(s.source)
			}
		}
	}
}

// What the last import wrote, or why it failed.
@(private = "file")
unreal_result :: proc() {
	s := &app.unreal
	t := ui.theme
	if s.importing != nil {
		if row(SPACE_2) {
			progress_bar(-1)
			label(fmt.tprintf("Importing: %d steps done", usecases.progress_count(&s.importing.progress)), t.text_muted, SIZE_SMALL, wrap = .None)
		}
		return
	}
	job := s.imported
	if job == nil {
		return
	}
	r := job.unreal.result
	if !job.ok {
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
				banner_body("unreal-result-error", job.error)
				if row() {
					if button("unreal-result-copy", "Copy details") {
						copy_text(job.error)
					}
					if r.folder != "" {
						if button("unreal-result-show-error", show_in_file_manager_label()) {
							open_path(r.folder)
						}
					}
					if button("unreal-result-dismiss", "Dismiss") {
						job_drop(&s.imported)
					}
				}
			}
		}
		return
	}
	if banner(.Success) {
		glyph(.Success)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			body(fmt.tprintf("Wrote %s, %s, %s, %s and %s in %.1f s.", presenters.plural(r.models, "model", "models"), presenters.plural(r.materials, "material", "materials"), presenters.plural(r.textures, "texture", "textures"), presenters.plural(r.animations, "animation", "animations"), presenters.plural(r.scenes, "scene", "scenes"), r.seconds))
			browser_cut("unreal-result-folder", 0, r.folder, SIZE_SMALL, max(unreal_room() - 80, 120), t.text_muted, font = .Mono, from_start = true)
			if len(r.notes) > 0 {
				label(fmt.tprintf("%d notes on what was left out or approximated: see the report.", len(r.notes)), t.text_muted, SIZE_SMALL)
			}
			if row() {
				if button("unreal-result-show", show_in_file_manager_label()) {
					open_path(r.folder)
				}
				if r.report != "" {
					if button("unreal-result-report", "Open report") {
						open_path(r.report)
					}
				}
				if button("unreal-result-dismiss", "Dismiss") {
					job_drop(&s.imported)
				}
			}
		}
	}
}

// The asset under the cursor, larger; where the import writes; how a
// project's engine and a cooked game are opened.
@(private = "file")
unreal_side :: proc() {
	s := &app.unreal
	t := ui.theme
	width := browser_side_width()
	if clay.UI(clay.ID("unreal-side"))({
		layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		src := unreal_source()
		if src == nil {
			browser_asset_panel(&s.browser, nil, width, nil)
		} else {
			package_row := Browser_Value{key = "Package", from_start = true}
			if s.cursor >= 0 && s.cursor < len(s.shown) {
				package_row.value = src.catalog.assets[s.shown[s.cursor]].id
			}
			browser_asset_panel(&s.browser, &src.catalog, width, {package_row})
		}
		divider()
		if column(SPACE_2) {
			if panel_heading("Import into") {
				if button("unreal-output-choose", "Choose…") {
					dialog_open_folder(.Unreal_Output)
				}
			}
			_ = field("unreal-output", &s.output, "An s&box project, or a folder in its Assets", path = true)
			muted("Written under Assets/unreal/<source>/, mirroring the source's package folders, with a report of what was left out or approximated.", SIZE_SMALL)
		}
		divider()
		if column(SPACE_2) {
			if panel_heading("Engine folder") {
				if button("unreal-engine-choose", "Choose…") {
					dialog_open_folder(.Unreal_Engine)
				}
			}
			_ = field("unreal-engine-dir", &s.engine_dir, "Found beside the project when empty", path = true)
			muted("A project's Engine folder (UE_5.x/Engine), for the /Engine/ materials and meshes it uses.", SIZE_SMALL)
		}
		divider()
		if column(SPACE_2) {
			if panel_heading("Cooked game") {
				if button("unreal-mappings-choose", "Mappings…") {
					dialog_open_file(.Unreal_Mappings)
				}
			}
			_ = field("unreal-engine", &s.engine, "Engine version, e.g. 5.0")
			_ = field("unreal-mappings", &s.mappings, "Mappings (.usmap)", path = true)
			_ = field("unreal-keys", &s.keys, "AES keys: [GUID:]0xKEY, …")
			muted("The version is read from the game when empty; mappings read unversioned properties. These apply when the source is opened: Open again (F5) after changing them.", SIZE_SMALL)
		}
	}
}
