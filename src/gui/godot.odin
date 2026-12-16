package main

import "core:fmt"
import "core:strings"
import "core:sync"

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
	using workspace: Import_Workspace,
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
	context.allocator = windows[.Godot].ctx.allocator
	s.cursor = -1
	if project := app.project.path; project != "" {
		field_set(&s.output, project)
	}
}

godot_window_closed :: proc() {
	import_release(&app.godot.workspace)
	app.godot = {}
}

godot_busy :: proc() -> bool {
	s := &app.godot
	return jobs_busy(s.opening, s.thumbing, s.importing) || godot_shot_pending()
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
	import_source_begin(&s.workspace, path)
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
			case .Texture, .Material:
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
	ids, all_shown := browser_chosen(&s.browser, &src.catalog, for_command = true)
	return presenters.godot_import_command(src.path, ids, browser_filter(&s.browser), all_shown, godot_request(ids), s.opened.godot.key)
}

godot_import_start :: proc() {
	s := &app.godot
	if s.importing != nil || import_blocked(&s.workspace) != "" {
		return
	}
	job := job_new(.Godot_Import)
	request := godot_request(godot_chosen())
	request.to = job_text(job, request.to)
	request.assets = job_strings(job, request.assets)
	job.godot.request = request
	job_drop(&s.imported)
	s.importing = job_go_reading(job, s.opened)
	windows[.Godot].again = true
}

// ---- the window -------------------------------------------------------------------------------

godot_frame :: proc() {
	godot_poll()
	godot_shot_drive()
	s := &app.godot
	view := Import_View {
		title       = "Godot",
		file        = .Godot_File,
		folder      = .Godot_Folder,
		destination = .Godot_Output,
		file_text   = "Drop project.godot, a .pck or a game executable with an embedded pack.",
		folder_text = "Open a Godot 3 or 4 project folder.",
		source_text = "For encrypted packs, enter the key before opening.",
		open        = godot_open_source,
		run         = godot_import_start,
		command     = godot_command,
		presets     = &s.presets,
		options     = godot_options,
	}
	if src := godot_source(); src != nil {
		view.catalog, view.path, view.seconds = &src.catalog, src.path, src.seconds
		view.version = src.version != "" ? fmt.tprintf("Godot %s", src.version) : fmt.tprintf("Godot %d", src.major)
	}
	import_frame(&s.workspace, view)
}

@(private = "file")
godot_options :: proc() {
	s := &app.godot
	if disclosure("godot-options", "Encrypted pack", &s.hide_options) {
		if import_properties() {
			heading("Encryption key")
			_ = field("godot-key", &s.key, "64 hex digits", width = browser_side_width() - 2 * SPACE_3)
			muted("Only needed for encrypted games. Reload (F5) after changing the key.", SIZE_SMALL)
		}
	}
}
