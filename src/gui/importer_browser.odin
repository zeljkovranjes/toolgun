package main

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../domain/importer"
import "../formats/model"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The asset browser every importer window shares (Unity, Unreal, Godot): a
// source's catalog with lazy thumbnails, name, type, triangles and size, its
// folders, kind filters, search, sorting by column and a multi-selection, and
// the asset under the cursor in the side panel. A window keeps one in its
// state, opens its source and makes thumbnails and imports on its own jobs;
// the browser draws the rows and says which thumbnails the rows in view want.

Browser :: struct {
	// Its elements' ids start with it ("unity", "unreal", "godot").
	name:        string,
	// The filter, the rows it shows, the row under the cursor, the assets
	// chosen (by catalog index) and the anchor of a Shift range.
	search:      Field,
	kinds:       bit_set[importer.Asset_Kind],
	folder:      string,
	sort:        importer.Sort_Key,
	descending:  bool,
	shown:       [dynamic]int,
	refresh:     bool,
	reveal:      bool,
	cursor:      int,
	anchor:      int,
	chosen:      [dynamic]bool,
	selected:    int,
	in_view:     int,
	eligible:    int,
	// Built in catalog order on demand, shared by the command and import.
	ids:         [dynamic]string,
	// Nodes are indexed by catalog folder + 1. Node zero is All assets.
	folders:     [dynamic]Browser_Folder,
	folder_rows: [dynamic]int,
	find_folder: Field,
	tree_dirty:  bool,
	// Per asset: its thumbnail's texture, and 0 not asked, 1 asked, 2 done.
	textures:    [dynamic]^sdl.Texture,
	thumb_state: [dynamic]u8,
	// Rows in view this frame without a thumbnail yet.
	wanted:      [dynamic]int,
}

Browser_Folder :: struct {
	child, sibling, depth, count: int,
	closed:                       bool,
}

// The three importers share the workspace, but each owns the jobs that
// know how to open, preview and convert its source.
Import_Workspace :: struct {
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
	// The output as Toolgun filled it in, and the last project taken in
	// (project_follow).
	filled:        string,
	seen:          int,

	hide_asset, hide_destination, hide_source, hide_options, hide_engine, hide_notes: bool,
}

Import_View :: struct {
	title, file_text, folder_text, source_text: string,
	file, folder, destination:                 Dialog,
	open:                                      proc(path: string),
	run:                                       proc(),
	command:                                   proc() -> string,
	options:                                   proc(),
	catalog:                                   ^importer.Catalog,
	path, version:                             string,
	seconds:                                   f64,
	presets:                                   ^bool,
}

// A thumbnail's custom element: the browser and the asset's catalog index.
Browser_Draw :: struct {
	browser: ^Browser,
	asset:   int,
}

BROWSER_THUMB :: 32
// Keep enough resolution for the inspector preview.
BROWSER_THUMB_PIXELS :: 256
// Thumbnails one job makes: a screenful of rows.
BROWSER_THUMBS_PER_JOB :: 32
@(private = "file")
BROWSER_FOLDERS_WIDTH :: 240
@(private = "file")
BROWSER_DOCK_WIDTH :: 960

@(private = "file")
browser_id :: proc(b: ^Browser, part: string) -> string {
	return fmt.tprintf("%s-%s", b.name, part)
}

// A source opened: nothing chosen, no thumbnails, every folder.
browser_open :: proc(b: ^Browser, count: int) {
	browser_textures_free(b)
	resize(&b.chosen, count)
	for &c in b.chosen {
		c = false
	}
	resize(&b.textures, count)
	resize(&b.thumb_state, count)
	clear(&b.shown)
	clear(&b.ids)
	clear(&b.folders)
	clear(&b.folder_rows)
	field_set(&b.find_folder, "")
	b.folder, b.cursor, b.anchor = "", -1, -1
	b.selected, b.in_view, b.eligible = 0, 0, 0
	b.refresh, b.tree_dirty, b.reveal = true, true, true
}

import_release :: proc(w: ^Import_Workspace) {
	browser_textures_free(&w.browser)
	job_drop(&w.opening)
	job_drop(&w.opened)
	job_drop(&w.thumbing)
	job_drop(&w.importing)
	job_drop(&w.imported)
}

browser_textures_free :: proc(b: ^Browser) {
	for &t, i in b.textures {
		if t != nil {
			sdl.DestroyTexture(t)
			t = nil
		}
		b.thumb_state[i] = 0
	}
	clear(&b.wanted)
}

// Thumbnails a job made into textures; one not made (cancelled) is asked
// for again.
browser_thumbs_made :: proc(b: ^Browser, indices: []int, thumbs: []model.Image, ready: []bool) {
	for index, k in indices {
		if !ready[k] {
			b.thumb_state[index] = 0
			continue
		}
		b.thumb_state[index] = 2
		img := thumbs[k]
		if img.width == 0 {
			continue
		}
		texture := sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(img.width), i32(img.height))
		if texture != nil {
			_ = sdl.SetTextureScaleMode(texture, .LINEAR)
			_ = sdl.SetTextureBlendMode(texture, sdl.BLENDMODE_BLEND)
			_ = sdl.UpdateTexture(texture, nil, raw_data(img.pixels), i32(img.width * 4))
			b.textures[index] = texture
		}
	}
}

// The thumbnails to make next (temp), at most a job's worth of the rows in
// view, each asked for once; called once a frame, while no job makes any.
browser_thumbs_wanted :: proc(b: ^Browser) -> []int {
	if len(b.wanted) == 0 {
		return nil
	}
	asked := make([dynamic]int, 0, BROWSER_THUMBS_PER_JOB, context.temp_allocator)
	for index in b.wanted {
		if len(asked) < BROWSER_THUMBS_PER_JOB && b.thumb_state[index] == 0 {
			b.thumb_state[index] = 1
			append(&asked, index)
		}
	}
	clear(&b.wanted)
	return asked[:]
}

// The filter the controls make.
browser_filter :: proc(b: ^Browser) -> importer.Filter {
	return {kinds = b.kinds, search = strings.trim_space(field_text(&b.search)), folder = b.folder, sort = b.sort, descending = b.descending}
}

// Re-sort only on changes. Keep the cursor and shift anchor on their
// assets, including when a thumbnail supplies a missing triangle count.
browser_shown :: proc(b: ^Browser, catalog: ^importer.Catalog) -> []int {
	if !b.refresh {
		return b.shown[:]
	}
	b.refresh = false
	at := b.cursor >= 0 && b.cursor < len(b.shown) ? b.shown[b.cursor] : -1
	anchor := b.anchor >= 0 && b.anchor < len(b.shown) ? b.shown[b.anchor] : -1
	clear(&b.shown)
	append(&b.shown, ..importer.filter_assets(catalog, browser_filter(b), context.temp_allocator))
	b.cursor = len(b.shown) > 0 ? 0 : -1
	b.anchor, b.in_view, b.eligible = -1, 0, 0
	for i, r in b.shown {
		if i == at {
			b.cursor = r
		}
		if i == anchor {
			b.anchor = r
		}
		if catalog.assets[i].kind in importer.IMPORTABLE_KINDS {
			b.eligible += 1
			if b.chosen[i] {
				b.in_view += 1
			}
		}
	}
	return b.shown[:]
}

browser_reshow :: proc(b: ^Browser) {
	b.refresh = true
}

// The CLI can represent an entire filtered selection without listing ids.
browser_chosen :: proc(b: ^Browser, catalog: ^importer.Catalog, for_command := false) -> (ids: []string, all_shown: bool) {
	all_shown = b.selected > 0 && b.in_view == b.selected && b.in_view == b.eligible
	if b.selected == 0 || for_command && all_shown {
		return
	}
	if len(b.ids) == 0 {
		resize(&b.ids, b.selected)
		n := 0
		for c, i in b.chosen {
			if c {
				b.ids[n] = catalog.assets[i].id
				n += 1
			}
		}
	}
	return b.ids[:], all_shown
}

// Only rows in the current filter can be added or removed individually.
browser_choose :: proc(b: ^Browser, catalog: ^importer.Catalog, i: int, on: bool) {
	if on == b.chosen[i] || catalog.assets[i].kind not_in importer.IMPORTABLE_KINDS {
		return
	}
	b.chosen[i] = on
	clear(&b.ids)
	b.selected += on ? 1 : -1
	b.in_view += on ? 1 : -1
}

browser_select_shown :: proc(b: ^Browser, catalog: ^importer.Catalog, on: bool) {
	for i in b.shown {
		browser_choose(b, catalog, i, on)
	}
}

// ---- layout -----------------------------------------------------------------------------------

browser_side_width :: proc() -> f32 {
	return workspace_width() >= 1040 ? 280 : 240
}

// The rail has already been deducted. Clay paints the hairlines inside
// the docks. At narrow widths put the tree in the inspector instead of
// losing access to the current folder.
browser_room :: proc(opened: bool) -> f32 {
	w := workspace_width() - browser_side_width()
	if opened && !ui.hide_tree && workspace_width() >= BROWSER_DOCK_WIDTH {
		w -= BROWSER_FOLDERS_WIDTH
	}
	return w
}

import_source_begin :: proc(w: ^Import_Workspace, path: string) {
	job_drop(&w.opening)
	delete(w.error)
	w.error = ""
	// F5 passes the stored path itself.
	if w.source != path {
		delete(w.source)
		w.source = strings.clone(path, ui.ctx.allocator)
	}
}

import_blocked :: proc(w: ^Import_Workspace) -> string {
	switch {
	case w.opening != nil:
		return "Opening source…"
	case w.opened == nil:
		return "Open a source first."
	case len(w.chosen) == 0:
		return "No assets in this source."
	case strings.trim_space(field_text(&w.output)) == "":
		return "Choose an s&box project or a folder inside Assets."
	case w.selected == 0:
		return "Select assets to import."
	}
	return ""
}

import_frame :: proc(w: ^Import_Workspace, view: Import_View) {
	b := &w.browser
	loaded := view.catalog != nil
	// Another project was opened in Toolgun.
	if !jobs_busy(w.opening, w.thumbing, w.importing) {
		if _, changed := project_follow(&w.seen); changed {
			project_fill(&w.output, &w.filled, project_file())
		}
	}
	if !ui.dragging && len(ui.drops) > 0 {
		view.open(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_O, CTRL + SHIFT):
		dialog_open_folder(view.folder)
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(view.file)
	case key_pressed(sdl.K_RETURN, CTRL):
		view.run()
	case loaded && !ui.text_input && key_pressed(sdl.K_A, CTRL):
		browser_select_shown(b, view.catalog, true)
	case loaded && key_pressed(sdl.K_F, CTRL):
		focus_on(clay.ID(browser_id(b, "search")))
		b.search.anchor, b.search.cursor = 0, len(b.search.text)
	case w.source != "" && key_pressed(sdl.K_F5):
		view.open(w.source)
	}

	if clay.UI(clay.ID(browser_id(b, "root")))({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = ui.theme.background,
	}) {
		if loaded {
			work_tree_toggle()
		}
		path := loaded && w.opening == nil ? view.path : w.source
		if workbar(path) {
			if loaded && workspace_width() >= BROWSER_DOCK_WIDTH {
				import_open_buttons(b, view, false)
			}
			if w.opening != nil {
				if button(browser_id(b, "cancel-open"), "Cancel") {
					job_drop(&w.opening)
				}
			} else if w.source != "" {
				id := browser_id(b, "reopen")
				if button(id, w.error != "" ? "Retry" : "Reload") {
					view.open(w.source)
				}
				if hovered(clay.ID(id)) {
					tooltip(fmt.tprintf("Reopen with current settings  ·  F5\n%s", w.source), .Regular)
				}
			}
			if loaded {
				id := browser_id(b, "import")
				text := w.importing != nil ? "Importing…" : b.selected > 0 ? fmt.tprintf("Import %d", b.selected) : "Import"
				if button(id, text, .Primary, enabled = w.importing == nil && import_blocked(w) == "") {
					view.run()
				}
				if hovered(clay.ID(id)) && w.importing == nil {
					reason := import_blocked(w)
					tooltip(reason != "" ? reason : "Import selection  ·  Ctrl+Enter", .Regular)
				}
			}
		}
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if loaded && !ui.hide_tree && workspace_width() >= BROWSER_DOCK_WIDTH {
				browser_folders(b, view.catalog, true)
			}
			import_main(w, view)
			import_inspector(w, view)
		}
		command := view.command()
		work_command(command)
		if key_pressed(sdl.K_C, CTRL + SHIFT) {
			copy_text(command)
		}
		import_status(w, view)
	}
}

@(private = "file")
import_open_buttons :: proc(b: ^Browser, view: Import_View, initial: bool) {
	id := browser_id(b, "open-file")
	if button(id, initial ? "Open file…" : "File…", initial ? .Primary : .Normal) {
		dialog_open_file(view.file)
	}
	if hovered(clay.ID(id)) {
		tooltip(fmt.tprintf("%s  ·  Ctrl+O", view.file_text), .Regular)
	}
	folder := browser_id(b, "open-folder")
	if button(folder, initial ? "Open folder…" : "Folder…") {
		dialog_open_folder(view.folder)
	}
	if hovered(clay.ID(folder)) {
		tooltip(fmt.tprintf("%s  ·  Ctrl+Shift+O", view.folder_text), .Regular)
	}
}

// What another importer has open, for the empty page of this one.
@(private = "file")
import_source_beside :: proc(w: ^Import_Workspace) -> string {
	for other in ([3]^Import_Workspace{&app.unity.workspace, &app.unreal.workspace, &app.godot.workspace}) {
		if other != w && other.source != "" {
			return other.source
		}
	}
	return ""
}

@(private = "file")
import_status :: proc(w: ^Import_Workspace, view: Import_View) {
	detail := ""
	if view.catalog != nil {
		detail = fmt.tprintf("%d / %d shown  ·  %d selected", len(w.shown), len(w.chosen), w.selected)
		if w.selected > w.in_view {
			detail = fmt.tprintf("%s (%d hidden)", detail, w.selected - w.in_view)
		}
	}
	switch {
	case w.opening != nil:
		work_status(fmt.tprintf("Opening %s…", w.source), detail)
	case w.importing != nil:
		work_status(fmt.tprintf("Importing  ·  %d steps complete", usecases.progress_count(&w.importing.progress)), detail)
	case w.error != "":
		work_status("Could not open source", detail, .Error)
	case w.imported != nil && !w.imported.ok:
		work_status("Import failed", detail, .Error)
	case w.imported != nil:
		work_status("Import complete", detail, .Success)
	case view.catalog == nil:
		work_status("Ctrl+O  Open file     Ctrl+Shift+O  Open folder")
	case w.thumbing != nil:
		work_status("Loading previews…", detail)
	case w.selected == 0 && w.eligible == 0 && len(w.shown) > 0:
		work_status("These assets are preview only.", detail)
	case:
		reason := import_blocked(w)
		work_status(reason != "" ? reason : "Ctrl+Enter  Import selection", detail)
	}
}

@(private = "file")
import_main :: proc(w: ^Import_Workspace, view: Import_View) {
	b := &w.browser
	room := browser_room(view.catalog != nil)
	if clay.UI(clay.ID(browser_id(b, "main")))({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = ui.dragging ? ui.theme.selection : ui.theme.background,
	}) {
		if w.opening != nil {
			line := fmt.tprintf("Opening %s…", w.source)
			sync.mutex_lock(&w.opening.log_lock)
			if lines := w.opening.log; len(lines) > 0 {
				line = fmt.tprintf("Opening: %s", lines[len(lines) - 1].text)
			}
			sync.mutex_unlock(&w.opening.log_lock)
			if view.catalog == nil {
				if clay.UI()({
					layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}, layoutDirection = .TopToBottom, childGap = pxu(SPACE_2)},
				}) {
					heading(fmt.tprintf("Opening %s assets…", view.title))
					browser_cut(browser_id(b, "opening"), 0, line, SIZE_SMALL, min(room - 48, 464), ui.theme.text_muted, .Mono, true)
				}
			} else if banner(.Info) {
				glyph(.Info)
				browser_cut(browser_id(b, "opening"), 0, line, SIZE_SMALL, room - 56, ui.theme.text, .Mono, true)
			}
		} else if w.error != "" {
			if import_error(b, w.error, "", true) {
				delete(w.error)
				w.error = ""
			}
		}
		if view.catalog == nil {
			if w.opening == nil {
				if clay.UI()({
					layout = {sizing = {grow(), grow()}, padding = pad(SPACE_6, SPACE_4), childAlignment = {x = .Center, y = .Center}, layoutDirection = .TopToBottom, childGap = pxu(SPACE_3)},
				}) {
					title(ui.dragging ? "Drop to open" : "Drop a Unity, Unreal or Godot project or game")
					if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_2)}}) {
						import_open_buttons(b, view, true)
					}
					// The engine was found wrongly, or the user wants to try another.
					if other := import_source_beside(w); other != "" {
						if link(browser_id(b, "open-here"), fmt.tprintf("Open %s as %s", filepath.base(other), view.title), size = SIZE_SMALL) {
							view.open(other)
						}
					}
					muted(view.source_text, SIZE_SMALL)
				}
			}
			return
		}
		if w.importing != nil {
			if banner(.Info) {
				glyph(.Info)
				to := ""
				#partial switch w.importing.kind {
				case .Unity_Import:
					to = w.importing.unity.request.to
				case .Godot_Import:
					to = w.importing.godot.request.to
				case .Unreal_Import:
					to = w.importing.unreal.request.to
				}
				body("Importing to")
				browser_cut(browser_id(b, "importing"), 0, to, SIZE_SMALL, room - 144, ui.theme.text, .Mono, true)
			}
		} else if w.imported != nil {
			import_result(w)
		}
		browser_filters(b, view.catalog, room)
		if view.file == .Unity_Package {
			unity_clip_warning()
		}
		browser_list(b, view.catalog, room)
	}
}

@(private = "file")
import_error :: proc(b: ^Browser, message, folder: string, opening: bool) -> (dismiss: bool) {
	part := opening ? "open-error" : "result-error"
	if banner(.Error) {
		glyph(.Error)
		if column(SPACE_1) {
			if clay.UI(clay.ID(browser_id(b, part)))({
				layout = {sizing = {grow(), clay.SizingFit({max = px(88)})}},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				banner_body(browser_id(b, opening ? "open-message" : "result-message"), message)
			}
			if row() {
				if button(browser_id(b, opening ? "open-copy" : "result-copy"), "Copy details") {
					copy_text(message)
				}
				if folder != "" && button(browser_id(b, "result-show-error"), show_in_file_manager_label()) {
					open_path(folder)
				}
				dismiss = button(browser_id(b, opening ? "open-dismiss" : "result-dismiss"), "Dismiss")
			}
		}
	}
	return
}

@(private = "file")
import_summary :: proc(models, prefabs, scenes, materials, textures, animations: int, seconds: f64) -> string {
	counts := [6]int{models, prefabs, scenes, materials, textures, animations}
	units := [6]string{"model", "prefab", "scene", "material", "texture", "animation"}
	written := strings.builder_make(context.temp_allocator)
	for count, i in counts {
		if count > 0 {
			if len(strings.to_string(written)) > 0 {
				strings.write_string(&written, ", ")
			}
			fmt.sbprintf(&written, "%d %s%s", count, units[i], count == 1 ? "" : "s")
		}
	}
	if len(strings.to_string(written)) == 0 {
		strings.write_string(&written, "Import finished")
	}
	fmt.sbprintf(&written, "  ·  %.1f s", seconds)
	return strings.to_string(written)
}

@(private = "file")
import_result :: proc(w: ^Import_Workspace) {
	b := &w.browser
	job := w.imported
	folder, report, summary, warning := "", "", "", ""
	notes := 0
	#partial switch job.kind {
	case .Unity_Import:
		r := &job.unity.result
		folder, report, notes = r.folder, r.report, len(r.notes)
		summary = import_summary(r.models, r.prefabs, r.scenes, r.materials, r.textures, r.animations, r.seconds)
		if len(r.unsupported) > 0 {
			warning = fmt.tprintf("%s no s&box counterpart. ", presenters.plural(len(r.unsupported), "component has", "components have"))
		}
	case .Godot_Import:
		r := &job.godot.result
		folder, report, notes = r.folder, r.report, len(r.notes)
		summary = import_summary(r.models, r.prefabs, r.scenes, r.materials, r.textures, r.animations, r.seconds)
		if len(r.unsupported) > 0 {
			warning = fmt.tprintf("%s no s&box counterpart. ", presenters.plural(len(r.unsupported), "node has", "nodes have"))
		}
	case .Unreal_Import:
		r := &job.unreal.result
		folder, report, notes = r.folder, r.report, len(r.notes)
		summary = import_summary(r.models, 0, r.scenes, r.materials, r.textures, r.animations, r.seconds)
	}
	if !job.ok {
		if import_error(b, job.error, folder, false) {
			job_drop(&w.imported)
		}
		return
	}
	if banner(.Success) {
		glyph(.Success)
		if column(SPACE_1) {
			body(summary)
			path_line(browser_id(b, "result-folder"), folder, ui.theme.text_muted)
			if notes > 0 {
				detail := job.kind == .Unreal_Import ? " on omissions or approximations" : ""
				warning = fmt.tprintf("%s%s%s in the report.", warning, presenters.plural(notes, "note", "notes"), detail)
			}
			if warning != "" {
				label(warning, ui.theme.warning, SIZE_SMALL)
			}
			if row() {
				if button(browser_id(b, "result-show"), show_in_file_manager_label()) {
					open_path(folder)
				}
				if report != "" && button(browser_id(b, "result-report"), "Open report") {
					open_path(report)
				}
				if button(browser_id(b, "result-dismiss"), "Dismiss") {
					job_drop(&w.imported)
				}
			}
		}
	}
}

// Text on one line in width (logical pixels), cut with an ellipsis when it
// does not fit and then whole in a tooltip while hovered (rule LN9).
browser_cut :: proc(id: string, index: u32, text: string, size: f32, width: f32, color: clay.Color, font := Font.Regular, from_start := false) {
	eid := clay.ID(id, index)
	shown := elide(text, font, pxu(size), px(width), from_start)
	if clay.UI(eid)({layout = {sizing = {fixed(width), fit()}}}) {
		label(shown, color, size, font, .None)
	}
	if shown != text && hovered(eid) {
		tooltip(text, font)
	}
}

// ---- parts ------------------------------------------------------------------------------------

// The catalog sorts paths, not subtrees: "A-1" may sit between "A" and
// "A/B". Link siblings once so collapsing A never hides its neighbours.
@(private = "file")
browser_build_tree :: proc(b: ^Browser, catalog: ^importer.Catalog) {
	index := make(map[string]int, len(catalog.folders), context.temp_allocator)
	append(&b.folders, Browser_Folder{})
	for path, i in catalog.folders {
		index[path] = i + 1
		append(&b.folders, Browser_Folder{depth = strings.count(path, "/")})
	}
	for a in catalog.assets {
		b.folders[index[a.folder]].count += 1
	}
	for i := len(catalog.folders); i > 0; i -= 1 {
		path := catalog.folders[i - 1]
		split := strings.last_index_byte(path, '/')
		parent := split > 0 ? index[path[:split]] : 0
		b.folders[i].sibling = b.folders[parent].child
		b.folders[parent].child = i
		b.folders[parent].count += b.folders[i].count
	}
}

@(private = "file")
browser_tree_rows :: proc(b: ^Browser, catalog: ^importer.Catalog, query: string) {
	if len(b.folders) == 0 {
		browser_build_tree(b, catalog)
	}
	clear(&b.folder_rows)
	append(&b.folder_rows, 0)
	if query != "" {
		// Search traverses collapsed branches without changing their state.
		needle := strings.to_lower(query, context.temp_allocator)
		for path, i in catalog.folders {
			if importer.contains_fold(path, needle) {
				append(&b.folder_rows, i + 1)
			}
		}
	} else {
		stack := make([dynamic]int, context.temp_allocator)
		i := 0
		for {
			f := b.folders[i]
			if !f.closed && f.child != 0 {
				if f.sibling != 0 {
					append(&stack, f.sibling)
				}
				i = f.child
			} else if f.sibling != 0 {
				i = f.sibling
			} else if len(stack) > 0 {
				i = pop(&stack)
			} else {
				break
			}
			append(&b.folder_rows, i)
		}
	}
	b.tree_dirty = false
}

// Long lists virtualize fixed-height rows. Leave out-of-view space in
// device pixels so a fractional display scale cannot drift as we scroll.
browser_visible :: proc(id: clay.ElementId, count: int, height: f32) -> (first, last: int) {
	tall := ui.height
	if data := clay.GetElementData(id); data.found {
		tall = data.boundingBox.height
	}
	first = clamp(int(-clay.GetScrollOffset().y / height), 0, count)
	last = min(count, first + int(tall / height) + 2)
	return
}

browser_skip_rows :: proc(count: int, height: f32) {
	if count > 0 {
		if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(count) * height)}}}) {}
	}
}

browser_reveal :: proc(id: clay.ElementId, index: int, height: f32) {
	if data := clay.GetScrollContainerData(id); data.found {
		top := f32(index) * px(height)
		bottom := top + px(height)
		if top < -data.scrollPosition.y {
			data.scrollPosition.y = -top
		} else if bottom > data.scrollContainerDimensions.height - data.scrollPosition.y {
			data.scrollPosition.y = data.scrollContainerDimensions.height - bottom
		}
	}
}

browser_search :: proc(id: string, f: ^Field, placeholder: string) -> bool {
	changed := field(id, f, placeholder, path = true)
	if ui.focus == clay.ID(id).id && key_pressed(sdl.K_ESCAPE) {
		field_set(f, "")
		return true
	}
	return changed
}

browser_folders :: proc(b: ^Browser, catalog: ^importer.Catalog, docked: bool) {
	t := ui.theme
	if clay.UI(clay.ID(browser_id(b, "folders")))({
		layout = {sizing = {fixed(BROWSER_FOLDERS_WIDTH), docked ? grow() : fixed(212)}, layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {right = docked ? 1 : 0, bottom = docked ? 0 : 1}},
	}) {
		list := clay.ID(browser_id(b, "folder-list"))
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
			if row() {
				section_label("Folders")
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if len(b.find_folder.text) > 0 {
					if link(browser_id(b, "clear-folder-search"), "Clear", size = SIZE_SMALL) {
						field_set(&b.find_folder, "")
						b.tree_dirty = true
						browser_reveal(list, 0, 24)
					}
				} else if len(catalog.folders) > 0 {
					if link(browser_id(b, "expand-all"), "Expand", size = SIZE_SMALL, plain = true) {
						for &node in b.folders {
							node.closed = false
						}
						b.tree_dirty = true
					}
					if link(browser_id(b, "collapse-all"), "Collapse", size = SIZE_SMALL, plain = true) {
						for &node, i in b.folders {
							node.closed = i > 0
						}
						b.tree_dirty = true
						browser_reveal(list, 0, 24)
					}
				}
			}
			if browser_search(browser_id(b, "folder-search"), &b.find_folder, "Search folders") {
				b.tree_dirty = true
				browser_reveal(list, 0, 24)
			}
		}
		query := strings.trim_space(field_text(&b.find_folder))
		if b.tree_dirty {
			browser_tree_rows(b, catalog, query)
		}
		if clay.UI(list)({
			layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			height := px(24)
			first, last := browser_visible(list, len(b.folder_rows), height)
			browser_skip_rows(first, height)
			row_id, fold_id := browser_id(b, "folder"), browser_id(b, "fold")
			for r in first ..< last {
				i := b.folder_rows[r]
				node := &b.folders[i]
				path := i == 0 ? "" : catalog.folders[i - 1]
				text := i == 0 ? "All assets" : path
				indent: f32 = SPACE_2
				if query == "" && i > 0 {
					text = path[strings.last_index_byte(path, '/') + 1:]
					indent += f32(min(node.depth + 1, 7)) * SPACE_3
				}
				eid, fold := clay.ID(row_id, u32(i)), clay.ID(fold_id, u32(i))
				branch := node.child != 0 && query == ""
				if branch && clicked(fold) {
					node.closed = !node.closed
					b.tree_dirty = true
				} else if clicked(eid) {
					b.folder = path
					browser_reshow(b)
					browser_reveal(clay.ID(browser_id(b, "list")), 0, 40)
				}
				active := b.folder == path
				decl := list_row(eid, active)
				decl.layout.sizing.height = fixed(ROW_HEIGHT)
				decl.layout.padding = {pxu(indent), pxu(SPACE_3), 0, 0}
				decl.layout.childGap = pxu(SPACE_1)
				if active {
					decl.border = {color = t.accent, width = {left = 1}}
				}
				if clay.UI(eid)(decl) {
					if clay.UI(fold)({layout = {sizing = {fixed(16), grow()}, childAlignment = {x = .Center, y = .Center}}}) {
						if branch {
							color := hovered(fold) ? t.text : t.text_muted
							rail_icon(node.closed ? .Right : .Down, color, 12)
						}
					}
					count := fmt.tprint(node.count)
					room := px(BROWSER_FOLDERS_WIDTH - indent - 16 - SPACE_3 - 2 * SPACE_1) - text_width(count, .Mono, pxu(SIZE_SMALL)) - 2
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(elide(text, .Regular, pxu(SIZE_BODY), room, query != ""), active ? t.accent_text : t.text, wrap = .None)
					}
					label(count, t.text_muted, SIZE_SMALL, .Mono, .None)
					if hovered(eid) && !hovered(fold) && path != "" && (text != path || text_width(text, .Regular, pxu(SIZE_BODY)) > room) {
						tooltip(path)
					}
				}
			}
			browser_skip_rows(len(b.folder_rows) - last, height)
			if query != "" && len(b.folder_rows) == 1 {
				if clay.UI()({layout = {padding = pad(SPACE_3, SPACE_2)}}) {
					muted("No matching folders.", SIZE_SMALL)
				}
			}
		}
	}
}

// The type strip wraps on whole controls. Counts describe the source;
// the footer counts the filtered result and any hidden selections.
browser_filters :: proc(b: ^Browser, catalog: ^importer.Catalog, width: f32) {
	t := ui.theme
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), layoutDirection = .TopToBottom, childGap = pxu(SPACE_2)},
		backgroundColor = t.surface,
		border = {color = t.divider, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			if browser_search(browser_id(b, "search"), &b.search, "Search assets  ·  Ctrl+F") {
				browser_reshow(b)
			}
			if link(browser_id(b, "select-all"), "Select shown", size = SIZE_SMALL, plain = true) {
				browser_select_shown(b, catalog, true)
			}
			if link(browser_id(b, "select-none"), "Clear selection", size = SIZE_SMALL, plain = true) {
				for &chosen in b.chosen {
					chosen = false
				}
				clear(&b.ids)
				b.selected, b.in_view = 0, 0
			}
			if b.kinds != {} || len(b.search.text) > 0 || b.folder != "" {
				if link(browser_id(b, "clear-filter"), "Reset filters", size = SIZE_SMALL) {
					b.kinds = {}
					field_set(&b.search, "")
					b.folder = ""
					browser_reshow(b)
				}
			}
		}
		if b.folder != "" {
			if row() {
				if link(browser_id(b, "all-assets"), "All assets", size = SIZE_SMALL) {
					b.folder = ""
					browser_reshow(b)
				}
				browser_cut(browser_id(b, "filter-folder"), 0, b.folder, SIZE_SMALL, width - 104, t.text_muted, .Regular, true)
			}
		}
		kind_rows: [importer.Asset_Kind]int
		counts: [importer.Asset_Kind]string
		x: f32
		last := -1
		for kind in importer.Asset_Kind {
			if catalog.counts[kind] == 0 {
				continue
			}
			counts[kind] = fmt.tprint(catalog.counts[kind])
			w := px(16) + 2 * px(SPACE_1) + text_width(importer.ASSET_KIND_NAMES[kind], .Regular, pxu(SIZE_SMALL)) + text_width(counts[kind], .Mono, pxu(SIZE_SMALL))
			if last < 0 || x + w > px(width) - 2 * px(SPACE_3) {
				last += 1
				x = 0
			}
			kind_rows[kind] = last
			x += w + px(SPACE_3)
		}
		kind_id, text_id := browser_id(b, "kind"), browser_id(b, "kind-text")
		for r := 0; r <= last; r += 1 {
			if row(SPACE_3) {
				for kind in importer.Asset_Kind {
					if counts[kind] == "" || kind_rows[kind] != r {
						continue
					}
					if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_1), childAlignment = {y = .Center}}}) {
						on := kind in b.kinds
						changed := checkbox(kind_id, &on, index = u32(kind))
						id := clay.ID(text_id, u32(kind))
						if clicked(id) {
							on, changed = !on, true
						}
						if changed {
							if on {
								b.kinds += {kind}
							} else {
								b.kinds -= {kind}
							}
							browser_reshow(b)
						}
						if clay.UI(id)({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_1), childAlignment = {y = .Center}}}) {
							label(importer.ASSET_KIND_NAMES[kind], on ? t.accent_text : t.text, SIZE_SMALL, wrap = .None)
							label(counts[kind], t.text_muted, SIZE_SMALL, .Mono, .None)
						}
						if kind not_in importer.IMPORTABLE_KINDS && hovered(id) {
							tooltip("Listed for reference only. These assets cannot be imported.", .Regular)
						}
					}
				}
			}
		}
	}
}

@(private = "file")
browser_sort_head :: proc(b: ^Browser, text: string, key: importer.Sort_Key, width: f32 = 0) {
	id := clay.ID(browser_id(b, "sort"), u32(key))
	focused := focusable(id)
	if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		if b.sort == key {
			b.descending = !b.descending
		} else {
			b.sort, b.descending = key, false
		}
		focus_on(id)
		browser_reshow(b)
	}
	t := ui.theme
	if clay.UI(id)({
		layout = {sizing = {width > 0 ? fixed(width) : grow(), grow()}, childAlignment = {y = .Center}},
		backgroundColor = hovered(id) ? t.hover : clay.Color{},
		border = action_focus(focused),
	}) {
		active := b.sort == key
		shown := active ? fmt.tprintf("%s %s", text, b.descending ? "↓" : "↑") : text
		label(shown, active ? t.accent_text : t.text_muted, SIZE_SMALL, .Semibold, .None)
	}
}

BROWSER_ROW_HEIGHT :: 40

browser_list :: proc(b: ^Browser, catalog: ^importer.Catalog, room: f32) {
	t := ui.theme
	list := clay.ID(browser_id(b, "list"))
	refresh := b.refresh
	shown := browser_shown(b, catalog)
	if len(shown) == 0 {
		if clay.UI()({layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}}}) {
			muted(len(catalog.assets) == 0 ? "No assets in this source." : "No assets match these filters.")
		}
		return
	}
	focused, moved := list_keys(list, &b.cursor, len(shown))
	if moved || refresh || b.reveal {
		browser_reveal(list, b.cursor, BROWSER_ROW_HEIGHT)
		b.reveal = false
	}
	if moved {
		b.anchor = b.cursor
	}
	if focused && key_pressed(sdl.K_SPACE) {
		i := shown[b.cursor]
		browser_choose(b, catalog, i, !b.chosen[i])
		b.anchor = b.cursor
	}

	// Path remains sortable even when it lives on the second line.
	with_path := room >= 808
	kind_width: f32 = room >= 540 ? 124 : 88
	tris_width: f32 = room >= 540 ? 80 : 56
	path_width := clamp(room * 0.3, 196, 360)
	base := 2 * SPACE_3 + 16 + BROWSER_THUMB + 68 + 5 * SPACE_2
	name_width := room - f32(base) - kind_width - tris_width - (with_path ? path_width + SPACE_2 : 0) - 4
	if clay.UI()({
		layout = {sizing = {grow(), fixed(24)}, padding = {pxu(SPACE_3), pxu(SPACE_3), 0, 0}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = t.raised,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		all := b.eligible > 0 && b.in_view == b.eligible
		id := browser_id(b, "check-shown")
		if checkbox(id, &all, enabled = b.eligible > 0) {
			browser_select_shown(b, catalog, all)
		}
		if hovered(clay.ID(id)) {
			tooltip("Toggle shown assets  ·  Ctrl+A selects all shown", .Regular)
		}
		if clay.UI()({layout = {sizing = {fixed(BROWSER_THUMB), fit()}}}) {}
		browser_sort_head(b, "Name", .Name)
		if !with_path {
			browser_sort_head(b, "Path", .Path, 40)
		}
		browser_sort_head(b, "Type", .Kind, kind_width)
		browser_sort_head(b, room >= 540 ? "Triangles" : "Tris", .Triangles, tris_width)
		browser_sort_head(b, "Size", .Size, 68)
		if with_path {
			browser_sort_head(b, "Path", .Path, path_width)
		}
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		row_height := px(BROWSER_ROW_HEIGHT)
		first, last := browser_visible(list, len(shown), row_height)
		browser_skip_rows(first, row_height)
		mods := sdl.GetModState()
		row_id, check_id := browser_id(b, "row"), browser_id(b, "choose")
		name_id, path_id := browser_id(b, "row-name"), browser_id(b, "row-path")
		type_id, size_id, tris_id := browser_id(b, "row-kind"), browser_id(b, "row-size"), browser_id(b, "row-tris")
		for r in first ..< last {
			i := shown[r]
			a := catalog.assets[i]
			if b.thumb_state[i] == 0 {
				append(&b.wanted, i)
			}
			id := clay.ID(row_id, u32(i))
			check := clay.ID(check_id, u32(i))
			importable := a.kind in importer.IMPORTABLE_KINDS
			if clicked(id) && !hovered(check) {
				switch {
				case mods & sdl.KMOD_SHIFT != {} && b.anchor >= 0:
					for k in min(b.anchor, r) ..= max(b.anchor, r) {
						browser_choose(b, catalog, shown[k], true)
					}
				case:
					if mods & sdl.KMOD_CTRL != {} {
						browser_choose(b, catalog, i, !b.chosen[i])
					}
					b.anchor = r
				}
				b.cursor = r
				focus_on(list)
			}
			decl := list_row(id, b.cursor == r)
			decl.layout.sizing.height = fixed(BROWSER_ROW_HEIGHT)
			decl.layout.childGap = pxu(SPACE_2)
			decl.layout.padding = {pxu(SPACE_3), pxu(SPACE_3), 0, 0}
			decl.border = {color = t.divider, width = {bottom = 1}}
			if b.cursor == r {
				decl.border = {color = t.accent, width = {left = focused ? 2 : 1}}
			}
			if clay.UI(id)(decl) {
				chosen := b.chosen[i]
				if checkbox(check_id, &chosen, enabled = importable, index = u32(i)) {
					browser_choose(b, catalog, i, chosen)
					b.cursor, b.anchor = r, r
					focus_on(list)
				}
				if hovered(check) {
					tooltip(importable ? "Ctrl+click or Space toggles an asset. Shift+click selects a range." : "Listed for reference only. This asset cannot be imported.", .Regular)
				}
				browser_thumb(b, i)
				color := importable ? t.text : t.text_muted
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					browser_cut(name_id, u32(i), a.name, SIZE_BODY, name_width, color)
					if !with_path && a.folder != "" {
						browser_cut(path_id, u32(i), a.folder, SIZE_SMALL, name_width, t.text_muted, from_start = true)
					}
				}
				browser_cut(type_id, u32(i), presenters.importer_kind_word(a), SIZE_SMALL, kind_width, color)
				browser_cut(tris_id, u32(i), presenters.triangles_text(a.triangles), SIZE_SMALL, tris_width, color, .Mono)
				browser_cut(size_id, u32(i), presenters.size_cell(a.size), SIZE_SMALL, 68, color, .Mono)
				if with_path {
					browser_cut(path_id, u32(i), a.folder, SIZE_SMALL, path_width, t.text_muted, from_start = true)
				}
			}
		}
		browser_skip_rows(len(shown) - last, row_height)
	}
	// Measure offscreen models in bounded batches after the visible ones.
	if b.sort == .Triangles && len(b.wanted) < BROWSER_THUMBS_PER_JOB {
		for i in shown {
			if catalog.assets[i].kind == .Model && catalog.assets[i].triangles < 0 && b.thumb_state[i] == 0 {
				append(&b.wanted, i)
				if len(b.wanted) >= BROWSER_THUMBS_PER_JOB {
					break
				}
			}
		}
	}
}

// A thumbnail in a box of side (logical): a box while it is coming or holds
// an image; an asset with none (an animation, a script) keeps the room empty.
browser_thumb :: proc(b: ^Browser, i: int, side: f32 = BROWSER_THUMB) {
	t := ui.theme
	if b.thumb_state[i] == 2 && b.textures[i] == nil {
		if clay.UI()({layout = {sizing = {fixed(side), fixed(side)}}}) {}
		return
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Browser_Draw{browser = b, asset = i}
	if clay.UI()({
		layout = {sizing = {fixed(side), fixed(side)}},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border, width = clay.BorderOutside(1)},
	}) {
		if clay.UI()({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {}
	}
}

// Draws a thumbnail's texture into its box, fitted and centred.
browser_draw :: proc(box: clay.BoundingBox, d: Browser_Draw) {
	b := d.browser
	if d.asset < 0 || d.asset >= len(b.textures) || b.textures[d.asset] == nil {
		return
	}
	draw_fitted(box, b.textures[d.asset])
}

// A picture as large as its box allows, in the middle of it.
draw_fitted :: proc(box: clay.BoundingBox, texture: ^sdl.Texture) {
	w, h: f32
	_ = sdl.GetTextureSize(texture, &w, &h)
	room := min(box.width, box.height) - 2
	fit := room / max(w, h)
	to := sdl.FRect{box.x + (box.width - w * fit) / 2, box.y + (box.height - h * fit) / 2, w * fit, h * fit}
	_ = sdl.RenderTexture(ui.renderer, texture, nil, &to)
}

@(deferred_none = clay._CloseElement)
import_properties :: proc() -> bool {
	clay._OpenElement()
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
	})
	return true
}

@(private = "file")
import_property :: proc(b: ^Browser, key, value: string, font := Font.Regular, path := false) {
	if row(SPACE_2) {
		if clay.UI()({layout = {sizing = {fixed(64), fit()}}}) {
			muted(key, SIZE_SMALL)
		}
		room := browser_side_width() - 2 * SPACE_3 - 64 - SPACE_2
		browser_cut(browser_id(b, key), 0, value, SIZE_BODY, room, ui.theme.text, font, path)
	}
}

@(private = "file")
import_inspector :: proc(w: ^Import_Workspace, view: Import_View) {
	b := &w.browser
	t := ui.theme
	width := browser_side_width()
	if clay.UI(clay.ID(browser_id(b, "side")))({
		layout = {sizing = {fixed(width), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
	}) {
		if view.catalog != nil && workspace_width() < BROWSER_DOCK_WIDTH {
			if import_properties() {
				if row() {
					import_open_buttons(b, view, false)
				}
			}
		}
		if clay.UI(clay.ID(browser_id(b, "properties")))({
			layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			if disclosure(browser_id(b, "destination"), "Destination", &w.hide_destination) {
				if import_properties() {
					if row() {
						heading("Import into")
						if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
						if button(browser_id(b, "output-choose"), "Choose…") {
							dialog_open_folder(view.destination)
						}
					}
					_ = field(browser_id(b, "output"), &w.output, "s&box project or Assets folder", width = width - 2 * SPACE_3, path = true)
					muted(fmt.tprintf("Projects use Assets/%s/<source>/. Folders inside Assets are used directly.", b.name), SIZE_SMALL)
					if view.presets != nil {
						if row() {
							_ = toggle(browser_id(b, "presets"), view.presets)
							label("Save humanoid presets for Retargeter", t.text, SIZE_SMALL)
						}
					}
				}
			}
			if view.catalog != nil {
				if workspace_width() < BROWSER_DOCK_WIDTH && !ui.hide_tree {
					browser_folders(b, view.catalog, false)
				}
				if len(view.catalog.notes) > 0 {
					if disclosure(browser_id(b, "source-notes"), fmt.tprintf("Source notes (%d)", len(view.catalog.notes)), &w.hide_notes) {
						if import_properties() {
							for note in view.catalog.notes {
								label(break_long_words(note, .Regular, pxu(SIZE_SMALL), px(width - 2 * SPACE_3)), t.warning, SIZE_SMALL)
							}
						}
					}
				}
				if b.cursor >= 0 && b.cursor < len(b.shown) {
					if disclosure(browser_id(b, "asset"), "Asset", &w.hide_asset) {
						browser_asset_panel(b, view)
					}
				}
				if disclosure(browser_id(b, "source-info"), "Source", &w.hide_source) {
					if import_properties() {
						if column(SPACE_1) {
							import_property(b, "Source", view.catalog.kind)
							if view.version != "" {
								import_property(b, "Version", view.version, .Mono)
							}
							import_property(b, "Opened", fmt.tprintf("%.2f s", view.seconds), .Mono)
							import_property(b, "Assets", fmt.tprint(len(view.catalog.assets)), .Mono)
						}
						path_line(browser_id(b, "source-path"), view.path, t.text_muted)
					}
				}
			}
			if view.options != nil {
				view.options()
			}
		}
	}
}

@(private = "file")
browser_asset_panel :: proc(b: ^Browser, view: Import_View) {
	i := b.shown[b.cursor]
	a := view.catalog.assets[i]
	if import_properties() {
		if b.thumb_state[i] == 0 {
			append(&b.wanted, i)
		}
		if b.textures[i] != nil {
			browser_thumb(b, i, browser_side_width() - 2 * SPACE_3)
		}
		if column(SPACE_1) {
			import_property(b, "Name", a.name)
			import_property(b, "Type", presenters.importer_kind_word(a))
			if a.triangles >= 0 {
				import_property(b, "Triangles", presenters.triangles_text(a.triangles), .Mono)
			}
			if a.width > 0 && a.height > 0 {
				import_property(b, "Pixels", fmt.tprintf("%d × %d", a.width, a.height), .Mono)
			}
			if a.frames > 0 {
				import_property(b, "Frames", fmt.tprint(a.frames), .Mono)
			}
			import_property(b, "Size", presenters.size_cell(a.size), .Mono)
			#partial switch view.file {
			case .Unity_Package:
				import_property(b, "Path", a.path, .Mono, true)
				import_property(b, "ID", a.id, .Mono)
			case .Godot_File:
				import_property(b, "Path", a.id, .Mono, true)
			case .Unreal_File:
				import_property(b, "Package", a.id, .Mono, true)
			}
		}
		if row() {
			if a.kind in importer.IMPORTABLE_KINDS {
				chosen := b.chosen[i]
				if toggle(browser_id(b, "asset-choose"), &chosen) {
					browser_choose(b, view.catalog, i, chosen)
				}
				body("Include in import")
			} else {
				muted("Preview only")
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link(browser_id(b, "asset-copy"), "Copy ID", size = SIZE_SMALL) {
				copy_text(a.id)
			}
		}
	}
}

// ---- shot mode --------------------------------------------------------------------------------

// The filter a shot asks for: kinds as --kind, the search, the sort (name,
// type, tris, size or path; -KEY descending).
browser_shot_filter :: proc(b: ^Browser, kind, search, sort: string) {
	if kinds, ok := presenters.parse_asset_kinds(kind); ok && kind != "" {
		b.kinds = kinds
	}
	field_set(&b.search, search)
	if key, ok := presenters.parse_sort_key(strings.trim_prefix(sort, "-")); ok {
		b.sort, b.descending = key, strings.has_prefix(sort, "-")
	}
}

// What a shot chooses once its source is open: the folder shown, the assets
// chosen by name (';' between; "all" for every importable row shown) and the
// row looked at.
browser_shot_choose :: proc(b: ^Browser, catalog: ^importer.Catalog, folder, select, cursor: string) {
	b.folder = folder
	browser_reshow(b)
	shown := browser_shown(b, catalog)
	if select == "all" {
		browser_select_shown(b, catalog, true)
	} else if select != "" {
		for name in strings.split(select, ";", context.temp_allocator) {
			for i in shown {
				if strings.equal_fold(catalog.assets[i].name, strings.trim_space(name)) {
					browser_choose(b, catalog, i, true)
				}
			}
		}
	}
	browser_shot_cursor(b, cursor, len(shown))
}

// The row a shot looks at, from 0, of rows rows.
browser_shot_cursor :: proc(b: ^Browser, cursor: string, rows: int) {
	if row, ok := strconv.parse_int(cursor); ok && row >= 0 && row < rows {
		b.cursor, b.reveal = row, true
	}
}
