package main

import "core:fmt"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../formats/model"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Godot importer's window: the asset browser every importer shares
// (importer_browser.odin) over a Godot project's or exported game's assets,
// thumbnails drawn from what the import reads (preview_render_model), and
// the import `toolgun import godot` makes. Opening (unpacking a .pck),
// thumbnails and the import run on jobs.

Godot_Job :: struct {
	path:      string,
	key:       string,
	src:       usecases.Godot_Source,
	// Thumbnails: the assets asked for, each one's image (empty for none) and
	// a model's triangles (-1 when not measured); ready[k] set once done.
	indices:   []int,
	thumbs:    []model.Image,
	triangles: []int,
	ready:     []bool,
	request:   usecases.Godot_Import_Request,
	result:    usecases.Godot_Import_Result,
}

Godot_State :: struct {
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
	// An encrypted pack's key (64 hex digits).
	key:           Field,
	presets:       bool,
}

godot_open_window :: proc() {
	s := &app.godot
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Godot, "toolgun · Godot importer", size, {720, 480}) {
		return
	}
	if windows[.Godot].focus == 0 {
		windows[.Godot].focus = clay.ID("godot-open-file").id
	}
	if s.started {
		return
	}
	s.started = true
	s.browser.name = "godot"
	s.presets = true
	s.cursor = -1
	if project := app.project.path; project != "" {
		field_set(&s.output, project)
	}
}

godot_window_closed :: proc() {
	browser_textures_free(&app.godot.browser)
}

godot_busy :: proc() -> bool {
	s := &app.godot
	return jobs_collect(s.opening, s.thumbing, s.importing) || godot_shot_pending()
}

// The source opened, once read.
godot_source :: proc() -> ^usecases.Godot_Source {
	s := &app.godot
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.godot.src
}

godot_open_source :: proc(path: string) {
	s := &app.godot
	job_drop(&s.opening)
	s.error = ""
	delete(s.source)
	s.source = strings.clone(path, ui.ctx.allocator)
	job := job_new(.Godot_Open)
	job.godot.path = job_text(job, path)
	job.godot.key = job_text(job, strings.trim_space(field_text(&s.key)))
	s.opening = job_go(job)
	windows[.Godot].again = true
}

godot_dialog_answer :: proc(purpose: Dialog, paths: []string) {
	s := &app.godot
	if len(paths) == 0 {
		return
	}
	#partial switch purpose {
	case .Godot_File, .Godot_Folder:
		godot_open_source(paths[0])
	case .Godot_Output:
		field_set(&s.output, paths[0])
	}
	windows[.Godot].again = true
}

godot_job_run :: proc(job: ^Job, s: usecases.Services) {
	g := &job.godot
	#partial switch job.kind {
	case .Godot_Open:
		g.src, job.error = usecases.godot_open(s, g.path, {key = g.key}, &job.progress)
		job.ok = job.error == ""
	case .Godot_Thumbs:
		src := &job.reads[0].godot.src
		for index, k in g.indices {
			if usecases.progress_cancelled(&job.progress) {
				return
			}
			a := src.catalog.assets[index]
			g.triangles[k] = -1
			#partial switch a.kind {
			case .Model, .Prefab:
				if p, ok := usecases.godot_preview_model(s, src, a, 256); ok {
					g.thumbs[k] = preview_render_model(p, BROWSER_THUMB_PIXELS)
					if a.kind == .Model {
						g.triangles[k] = 0
						for m in p.meshes {
							g.triangles[k] += len(m.indices) / 3
						}
					}
				}
			case .Texture:
				if img, ok := usecases.godot_thumbnail_image(s, src, a, BROWSER_THUMB_PIXELS); ok {
					g.thumbs[k] = img
				}
			}
			sync.atomic_store(&g.ready[k], true)
			wake()
		}
		job.ok = true
	case .Godot_Import:
		src := &job.reads[0].godot.src
		g.result, job.error = usecases.godot_import(s, src, g.request, &job.progress)
		job.ok = job.error == "" && len(g.result.errors) == 0
		if job.error == "" && len(g.result.errors) > 0 {
			job.error = strings.join(g.result.errors[:], "\n")
		}
	}
}

@(private = "file")
godot_poll :: proc() {
	s := &app.godot
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			job_drop(&s.thumbing)
			job_drop(&s.imported)
			job_drop(&s.opened)
			s.opened, s.opening = s.opening, nil
			browser_open(&s.browser, len(godot_source().catalog.assets))
		} else {
			s.error = strings.clone(s.opening.error, ui.ctx.allocator)
			job_drop(&s.opening)
		}
	}
	if s.importing != nil && job_done(s.importing) {
		job_drop(&s.imported)
		s.imported, s.importing = s.importing, nil
	}
	src := godot_source()
	if src == nil {
		return
	}
	// Thumbnails made: into textures, triangles into the catalog.
	if s.thumbing != nil && job_done(s.thumbing) {
		g := &s.thumbing.godot
		for index, k in g.indices {
			if g.ready[k] && g.triangles[k] >= 0 {
				src.catalog.assets[index].triangles = g.triangles[k]
			}
		}
		browser_thumbs_made(&s.browser, g.indices, g.thumbs, g.ready)
		job_drop(&s.thumbing)
		// Sorted by triangles: the counts just measured move rows.
		if s.sort == .Triangles {
			browser_reshow(&s.browser)
		}
		windows[.Godot].again = true
	}
	if s.thumbing != nil {
		clear(&s.wanted)
		return
	}
	if asked := browser_thumbs_wanted(&s.browser); len(asked) > 0 {
		job := job_new(.Godot_Thumbs)
		allocator := job_allocator(job)
		job.godot.indices = make([]int, len(asked), allocator)
		copy(job.godot.indices, asked)
		job.godot.thumbs = make([]model.Image, len(asked), allocator)
		job.godot.triangles = make([]int, len(asked), allocator)
		job.godot.ready = make([]bool, len(asked), allocator)
		s.thumbing = job_go_reading(job, s.opened)
	}
}

@(private = "file")
godot_chosen :: proc() -> []string {
	src := godot_source()
	if src == nil {
		return nil
	}
	ids, _ := browser_chosen(&app.godot.browser, &src.catalog)
	return ids
}

@(private = "file")
godot_request :: proc(ids: []string) -> usecases.Godot_Import_Request {
	s := &app.godot
	return {to = strings.trim_space(field_text(&s.output)), assets = ids, presets = s.presets}
}

@(private = "file")
godot_command :: proc() -> string {
	s := &app.godot
	key := strings.trim_space(field_text(&s.key))
	src := godot_source()
	if src == nil {
		return presenters.godot_import_command(s.source, nil, browser_filter(&s.browser), false, godot_request(nil), key)
	}
	ids, all_shown := browser_chosen(&s.browser, &src.catalog)
	return presenters.godot_import_command(src.path, ids, browser_filter(&s.browser), all_shown, godot_request(ids), key)
}

@(private = "file")
godot_blocked :: proc() -> string {
	s := &app.godot
	src := godot_source()
	switch {
	case s.opening != nil:
		return "Opening the source…"
	case src == nil:
		return s.error != "" ? s.error : "Open a Godot project or an exported game first."
	case len(src.catalog.assets) == 0:
		return "The source holds no assets."
	case strings.trim_space(field_text(&s.output)) == "":
		return "Choose where to write: an s&box project, or a folder in its Assets."
	case len(godot_chosen()) == 0:
		return "Choose the assets to import: tick them, or Select all shown (Ctrl+A)."
	}
	return ""
}

godot_import_start :: proc() {
	s := &app.godot
	if s.importing != nil || godot_blocked() != "" {
		return
	}
	job := job_new(.Godot_Import)
	allocator := job_allocator(job)
	ids := godot_chosen()
	request := godot_request(ids)
	request.to = job_text(job, request.to)
	copied := make([]string, len(ids), allocator)
	for id, i in ids {
		copied[i] = job_text(job, id)
	}
	request.assets = copied
	job.godot.request = request
	job_drop(&s.imported)
	s.importing = job_go_reading(job, s.opened)
	windows[.Godot].again = true
}

// ---- the window -------------------------------------------------------------------------------

godot_frame :: proc() {
	godot_poll()
	godot_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		godot_open_source(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	s := &app.godot
	src := godot_source()
	switch {
	case key_pressed(sdl.K_W, CTRL):
		window_close(.Godot)
		return
	case key_pressed(sdl.K_O, CTRL + SHIFT):
		dialog_open_folder(.Godot_Folder)
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Godot_File)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(godot_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		godot_import_start()
	case key_pressed(sdl.K_A, CTRL):
		if src != nil {
			browser_select_shown(&s.browser, &src.catalog, true)
		}
	case key_pressed(sdl.K_F5):
		if s.source != "" {
			godot_open_source(s.source)
		}
	}
	t := ui.theme
	if clay.UI(clay.ID("godot-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		godot_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if browser_folders_shown(src != nil) {
				browser_folders(&s.browser, &src.catalog)
			}
			godot_main()
			godot_side()
		}
	}
}

@(private = "file")
godot_room :: proc() -> f32 {
	return browser_room(godot_source() != nil)
}

@(private = "file")
godot_summary :: proc() -> string {
	src := godot_source()
	if src == nil {
		return "Godot 3 and 4 projects and exported games, to s&box scenes, prefabs, models, materials and animations."
	}
	version := src.version != "" ? fmt.tprintf("Godot %s", src.version) : fmt.tprintf("Godot %d", src.major)
	return fmt.tprintf("%s · %s · %s · opened in %.2f s", src.catalog.kind, version, presenters.importer_counts(&src.catalog), src.seconds)
}

@(private = "file")
godot_header :: proc() {
	s := &app.godot
	t := ui.theme
	blocked := godot_blocked()
	busy := s.importing != nil
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			title("Godot importer")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(godot_summary(), t.text_muted, SIZE_SMALL)
			}
			if blocked != "" && !busy {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(ui.width / ui.scale >= WIDE_LAYOUT ? 300 : 180)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			chosen := len(godot_chosen())
			text := busy ? "Importing…" : (chosen > 0 ? fmt.tprintf("Import %d", chosen) : "Import")
			if button("godot-import", text, .Primary, enabled = blocked == "" && !busy) {
				godot_import_start()
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command_line("godot-copy-command", godot_command())
	}
}

@(private = "file")
godot_main :: proc() {
	s := &app.godot
	t := ui.theme
	if clay.UI(clay.ID("godot-main"))({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom}}) {
		godot_source_row()
		godot_result()
		if s.error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("godot-error", s.error)
			}
		}
		src := godot_source()
		if src == nil {
			if s.opening != nil {
				progress_bar(-1)
				muted(fmt.tprintf("Opening %s…", s.source), SIZE_SMALL)
			} else if s.error == "" {
				browser_empty(&s.browser, "Open a Godot 3 or 4 project (its folder or project.godot), or an exported game (its .pck, or the executable with the pack inside; an encrypted pack needs its key, set in the side panel first). Drop one here, or use Open file… (Ctrl+O) or Open folder… (Ctrl+Shift+O).")
			}
			return
		}
		room := godot_room()
		browser_filters(&s.browser, &src.catalog, room)
		browser_list(&s.browser, &src.catalog, room, "Click a row to look at it; Ctrl+click or Space chooses it, Shift+click chooses a range. Grey rows (audio, scripts, other) are listed but not imported.")
		for n in src.catalog.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
	}
}

@(private = "file")
godot_source_row :: proc() {
	s := &app.godot
	t := ui.theme
	if row(SPACE_2) {
		if button("godot-open-file", "Open file…") {
			dialog_open_file(.Godot_File)
		}
		if button("godot-open-folder", "Open folder…") {
			dialog_open_folder(.Godot_Folder)
		}
		if s.source != "" {
			// The path takes what the buttons leave, cut at the start.
			used := browser_button_width("Open file…") + browser_button_width("Open folder…") + browser_button_width("Open again") + 3 * px(SPACE_2)
			browser_cut("godot-source", 0, s.source, SIZE_SMALL, max(godot_room() - used / ui.scale, 80), t.text, font = .Mono, from_start = true)
			if button("godot-reopen", "Open again", enabled = s.opening == nil) {
				godot_open_source(s.source)
			}
		}
	}
}

// What the last import wrote, or why it failed.
@(private = "file")
godot_result :: proc() {
	s := &app.godot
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
	r := job.godot.result
	if !job.ok {
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
				banner_body("godot-result-error", job.error)
				if row() {
					if button("godot-result-copy", "Copy details") {
						copy_text(job.error)
					}
					if r.folder != "" {
						if button("godot-result-show-error", show_in_file_manager_label()) {
							open_path(r.folder)
						}
					}
					if button("godot-result-dismiss", "Dismiss") {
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
			body(fmt.tprintf("Wrote %s, %s, %s, %s and %s in %.1f s.", presenters.plural(r.models, "model", "models"), presenters.plural(r.prefabs, "prefab", "prefabs"), presenters.plural(r.scenes, "scene", "scenes"), presenters.plural(r.materials, "material", "materials"), presenters.plural(r.animations, "animation", "animations"), r.seconds))
			browser_cut("godot-result-folder", 0, r.folder, SIZE_SMALL, max(godot_room() - 80, 120), t.text_muted, font = .Mono, from_start = true)
			if len(r.unsupported) > 0 || len(r.notes) > 0 {
				parts := make([dynamic]string, context.temp_allocator)
				if len(r.unsupported) > 0 {
					append(&parts, fmt.tprintf("%s no s&box counterpart", presenters.plural(len(r.unsupported), "node has", "nodes have")))
				}
				if len(r.notes) > 0 {
					append(&parts, presenters.plural(len(r.notes), "note", "notes"))
				}
				label(fmt.tprintf("%s: see the report.", strings.join(parts[:], " and ", context.temp_allocator)), t.text_muted, SIZE_SMALL)
			}
			if row() {
				if button("godot-result-show", show_in_file_manager_label()) {
					open_path(r.folder)
				}
				if r.report != "" {
					if button("godot-result-report", "Open report") {
						open_path(r.report)
					}
				}
				if button("godot-result-dismiss", "Dismiss") {
					job_drop(&s.imported)
				}
			}
		}
	}
}

// The asset under the cursor, larger, where the import writes, and an
// encrypted pack's key.
@(private = "file")
godot_side :: proc() {
	s := &app.godot
	t := ui.theme
	width := browser_side_width()
	if clay.UI(clay.ID("godot-side"))({
		layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		src := godot_source()
		if src == nil || s.cursor < 0 || s.cursor >= len(s.shown) {
			browser_asset_panel(&s.browser, src != nil ? &src.catalog : nil, width, nil)
		} else {
			a := src.catalog.assets[s.shown[s.cursor]]
			browser_asset_panel(&s.browser, &src.catalog, width, []Browser_Value{{key = "Path", value = a.id, from_start = true}})
		}
		divider()
		if column(SPACE_2) {
			if panel_heading("Import into") {
				if button("godot-output-choose", "Choose…") {
					dialog_open_folder(.Godot_Output)
				}
			}
			_ = field("godot-output", &s.output, "An s&box project, or a folder in its Assets", path = true)
			muted("Written under Assets/godot/<source>/, mirroring the res:// folders, with a report of the scripts and nodes that have no s&box counterpart.", SIZE_SMALL)
			if row(SPACE_2) {
				_ = checkbox("godot-presets", &s.presets)
				label("Save humanoid skeletons as Retargeter presets", t.text, SIZE_SMALL)
			}
		}
		divider()
		if column(SPACE_2) {
			if panel_heading("Encryption key") {}
			_ = field("godot-key", &s.key, "64 hex digits, for an encrypted pack")
			muted("Only an exported game built with encryption needs it; open the game again after setting it.", SIZE_SMALL)
		}
	}
}
