package main

import "core:fmt"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../domain/importer"
import "../formats/model"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Unreal importer's window: the asset browser every importer has (a
// source's assets with the editor's thumbnails, name, type, triangles and
// size, its folders, kind filters, search and a multi-selection), how a
// cooked game is opened (engine version, mappings, AES keys), and the import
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
	started:     bool,
	source:      string,
	opening:     ^Job,
	opened:      ^Job,
	thumbing:    ^Job,
	importing:   ^Job,
	imported:    ^Job,
	error:       string,
	// The browser: filter, the rows it shows, the row under the cursor, the
	// assets chosen (by catalog index) and the anchor of a Shift range.
	search:      Field,
	kinds:       bit_set[importer.Asset_Kind],
	folder:      string,
	sort:        importer.Sort_Key,
	descending:  bool,
	shown:       [dynamic]int,
	shown_of:    string,
	cursor:      int,
	anchor:      int,
	chosen:      [dynamic]bool,
	// Per asset: its thumbnail's texture, and 0 not asked, 1 asked, 2 done.
	textures:    [dynamic]^sdl.Texture,
	thumb_state: [dynamic]u8,
	// Rows in view this frame without a thumbnail yet.
	wanted:      [dynamic]int,
	output:      Field,
	// How a source opens: a project's engine folder; a cooked game's engine
	// version, mappings and keys.
	engine_dir:  Field,
	engine:      Field,
	mappings:    Field,
	keys:        Field,
}

// A thumbnail's custom element: the asset's index in the catalog.
Unreal_Draw :: struct {
	asset: int,
}

@(private = "file")
THUMB :: 40
// Thumbnails are kept this large (UE saves them at 256) so the side panel's
// preview (288 wide) is drawn from them without blocks.
@(private = "file")
THUMB_PIXELS :: 256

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
	s.cursor = -1
	if project := app.project.path; project != "" {
		field_set(&s.output, project)
	}
}

unreal_window_closed :: proc() {
	unreal_textures_free()
}

@(private = "file")
unreal_textures_free :: proc() {
	s := &app.unreal
	for t in s.textures {
		if t != nil {
			sdl.DestroyTexture(t)
		}
	}
	clear(&s.textures)
	clear(&s.thumb_state)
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
			if img, ok := usecases.unreal_thumbnail_image(s, src.catalog.assets[index], THUMB_PIXELS); ok {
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
			unreal_textures_free()
			s.opened, s.opening = s.opening, nil
			src := unreal_source()
			resize(&s.chosen, len(src.catalog.assets))
			for &c in s.chosen {
				c = false
			}
			resize(&s.textures, len(src.catalog.assets))
			resize(&s.thumb_state, len(src.catalog.assets))
			s.folder, s.cursor, s.anchor = "", -1, -1
			delete(s.shown_of)
			s.shown_of = ""
		} else {
			s.error = strings.clone(s.opening.error, ui.ctx.allocator)
			job_drop(&s.opening)
		}
	}
	if s.importing != nil && job_done(s.importing) {
		job_drop(&s.imported)
		s.imported, s.importing = s.importing, nil
	}
	src := unreal_source()
	if src == nil {
		return
	}
	if s.thumbing != nil && job_done(s.thumbing) {
		u := &s.thumbing.unreal
		for index, k in u.indices {
			if !u.ready[k] {
				s.thumb_state[index] = 0
				continue
			}
			s.thumb_state[index] = 2
			img := u.thumbs[k]
			if img.width == 0 {
				continue
			}
			texture := sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(img.width), i32(img.height))
			if texture != nil {
				_ = sdl.SetTextureScaleMode(texture, .LINEAR)
				_ = sdl.SetTextureBlendMode(texture, sdl.BLENDMODE_BLEND)
				_ = sdl.UpdateTexture(texture, nil, raw_data(img.pixels), i32(img.width * 4))
				s.textures[index] = texture
			}
		}
		job_drop(&s.thumbing)
		windows[.Unreal].again = true
	}
	// The rows in view ask for theirs, a screenful at a time.
	if s.thumbing == nil && len(s.wanted) > 0 {
		job := job_new(.Unreal_Thumbs)
		n := min(len(s.wanted), 32)
		allocator := job_allocator(job)
		job.unreal.indices = make([]int, n, allocator)
		copy(job.unreal.indices, s.wanted[:n])
		job.unreal.thumbs = make([]model.Image, n, allocator)
		job.unreal.ready = make([]bool, n, allocator)
		for index in job.unreal.indices {
			s.thumb_state[index] = 1
		}
		s.thumbing = job_go_reading(job, s.opened)
	}
	clear(&s.wanted)
}

// The filter the controls make.
@(private = "file")
unreal_filter :: proc() -> importer.Filter {
	s := &app.unreal
	return {kinds = s.kinds, search = strings.trim_space(field_text(&s.search)), folder = s.folder, sort = s.sort, descending = s.descending}
}

// The rows shown, made again when the filter changes.
@(private = "file")
unreal_shown :: proc(src: ^usecases.Unreal_Source) -> []int {
	s := &app.unreal
	f := unreal_filter()
	key := fmt.tprintf("%v|%s|%s|%v|%v|%p", f.kinds, f.search, f.folder, f.sort, f.descending, src)
	if key != s.shown_of {
		delete(s.shown_of)
		s.shown_of = strings.clone(key, ui.ctx.allocator)
		clear(&s.shown)
		append(&s.shown, ..importer.filter_assets(&src.catalog, f, context.temp_allocator))
		s.cursor = min(s.cursor, len(s.shown) - 1)
	}
	return s.shown[:]
}

// The ids chosen, in the catalog's order; all_shown when they are exactly
// the importable rows the filter shows.
@(private = "file")
unreal_chosen :: proc(src: ^usecases.Unreal_Source) -> (ids: []string, all_shown: bool) {
	s := &app.unreal
	out := make([dynamic]string, context.temp_allocator)
	for c, i in s.chosen {
		if c {
			append(&out, src.catalog.assets[i].id)
		}
	}
	all_shown = len(out) > 0
	importable := 0
	for i in s.shown {
		if src.catalog.assets[i].kind in importer.IMPORTABLE_KINDS {
			importable += 1
			all_shown &&= s.chosen[i]
		}
	}
	all_shown &&= importable == len(out)
	return out[:], all_shown
}

@(private = "file")
unreal_command :: proc() -> string {
	s := &app.unreal
	to := strings.trim_space(field_text(&s.output))
	src := unreal_source()
	if src == nil {
		return presenters.unreal_import_command(s.source, unreal_open_options(), nil, unreal_filter(), false, to)
	}
	ids, all_shown := unreal_chosen(src)
	return presenters.unreal_import_command(src.path, src.options, ids, unreal_filter(), all_shown, to)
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
	}
	ids, _ := unreal_chosen(src)
	if len(ids) == 0 {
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
	src := unreal_source()
	ids, _ := unreal_chosen(src)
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
		unreal_select_shown(true)
	case key_pressed(sdl.K_F5):
		if app.unreal.source != "" {
			unreal_open_source(app.unreal.source)
		}
	}
	t := ui.theme
	if clay.UI(clay.ID("unreal-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		unreal_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if unreal_folders_shown() {
				unreal_folders()
			}
			unreal_main()
			unreal_side()
		}
	}
}

@(private = "file")
unreal_wide :: proc() -> bool {
	return ui.width / ui.scale >= WIDE_LAYOUT
}

// From this window width (logical) the folders show beside the list and the
// side panel takes its wide width.
@(private = "file")
UNREAL_ROOMY :: 1180
@(private = "file")
UNREAL_FOLDERS_WIDTH :: 220

@(private = "file")
unreal_folders_shown :: proc() -> bool {
	return ui.width / ui.scale >= UNREAL_ROOMY && unreal_source() != nil
}

@(private = "file")
unreal_side_width :: proc() -> f32 {
	return ui.width / ui.scale >= UNREAL_ROOMY ? 320 : 240
}

// The width the browser's content has (logical): the window less the
// folders, the side panel, their borders and the browser's padding. Every
// row in it is laid out to fit, so nothing pushes the side panel off.
@(private = "file")
unreal_room :: proc() -> f32 {
	w := ui.width / ui.scale - unreal_side_width() - 1 - 2 * SPACE_4
	if unreal_folders_shown() {
		w -= UNREAL_FOLDERS_WIDTH + 1
	}
	return max(w, 0)
}

// A button's width (device pixels) for its text.
@(private = "file")
unreal_button_width :: proc(text: string) -> f32 {
	return text_width(text, .Regular, pxu(SIZE_BODY)) + 2 * px(SPACE_3) + 2
}

// Text on one line in width (logical pixels), cut with an ellipsis when it
// does not fit and then whole in a tooltip while hovered (rule LN9).
@(private = "file")
unreal_cut :: proc(id: string, index: u32, text: string, size: f32, width: f32, color: clay.Color, font := Font.Regular, from_start := false) {
	eid := clay.ID(id, index)
	shown := elide(text, font, pxu(size), px(width), from_start)
	if clay.UI(eid)({layout = {sizing = {fixed(width), fit()}}, clip = {horizontal = true}}) {
		label(shown, color, size, font, .None)
	}
	if shown != text && hovered(eid) {
		tooltip(text, font)
	}
}

@(private = "file")
unreal_select_shown :: proc(on: bool) {
	s := &app.unreal
	src := unreal_source()
	if src == nil {
		return
	}
	for i in s.shown {
		if src.catalog.assets[i].kind in importer.IMPORTABLE_KINDS {
			s.chosen[i] = on
		}
	}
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
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(unreal_wide() ? 300 : 180)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			chosen := 0
			if src := unreal_source(); src != nil {
				ids, _ := unreal_chosen(src)
				chosen = len(ids)
			}
			text := busy ? "Importing…" : (chosen > 0 ? fmt.tprintf("Import %d", chosen) : "Import")
			if button("unreal-import", text, .Primary, enabled = blocked == "" && !busy) {
				unreal_import_start()
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command_line("unreal-copy-command", unreal_command())
	}
}

// The source's folders: a click shows what is in one and under it.
@(private = "file")
unreal_folders :: proc() {
	s := &app.unreal
	t := ui.theme
	src := unreal_source()
	if clay.UI(clay.ID("unreal-folders"))({
		layout = {sizing = {fixed(UNREAL_FOLDERS_WIDTH), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {right = 1}},
		clip = {vertical = true, horizontal = true, childOffset = clay.GetScrollOffset()},
	}) {
		label("Folders", t.text_muted, SIZE_SMALL, .Semibold, .None)
		folder_row :: proc(index: u32, text: string, depth: int, selected: bool) -> bool {
			id := clay.ID("unreal-folder", index)
			hit := clicked(id)
			decl := list_row(id, selected)
			decl.layout.padding.left = pxu(SPACE_2 + f32(depth) * SPACE_3)
			if clay.UI(id)(decl) {
				label(text, ui.theme.text, SIZE_SMALL, wrap = .None)
			}
			return hit
		}
		if folder_row(0, "All assets", 0, s.folder == "") {
			s.folder = ""
		}
		for f, i in src.catalog.folders {
			depth := strings.count(f, "/")
			name := f
			if slash := strings.last_index_byte(f, '/'); slash >= 0 {
				name = f[slash + 1:]
			}
			if folder_row(u32(i + 1), name, depth, s.folder == f) {
				delete(s.folder)
				s.folder = strings.clone(f, ui.ctx.allocator)
			}
		}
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
				unreal_empty()
			}
			return
		}
		unreal_filters(src)
		unreal_list(src)
		for n in src.catalog.notes {
			label(n, t.text_muted, SIZE_SMALL)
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
			used := unreal_button_width("Open file…") + unreal_button_width("Open folder…") + unreal_button_width("Open again") + 3 * px(SPACE_2)
			unreal_cut("unreal-source", 0, s.source, SIZE_SMALL, max(unreal_room() - used / ui.scale, 80), t.text, font = .Mono, from_start = true)
			if button("unreal-reopen", "Open again", enabled = s.opening == nil) {
				unreal_open_source(s.source)
			}
		}
	}
}

@(private = "file")
unreal_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("unreal-drop"))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_6), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = ui.dragging ? t.focus : t.border_strong, width = clay.BorderOutside(1)},
	}) {
		heading("No source yet")
		label("Open an Unreal project (its .uproject or folder) or a folder of its Content, or a cooked game's folder, .pak or .utoc (read with CUE4Parse; a game with unversioned properties needs its mappings, set on the right). Drop one here, or use Open file… (Ctrl+O) or Open folder… (Ctrl+Shift+O).", t.text_muted, SIZE_SMALL)
	}
}

// The search and the kind filters with their counts, flowing onto as many
// rows as the room needs.
@(private = "file")
unreal_filters :: proc(src: ^usecases.Unreal_Source) {
	s := &app.unreal
	t := ui.theme
	SEARCH :: 240
	room := px(unreal_room())
	gap := px(SPACE_3)
	kinds := make([dynamic]importer.Asset_Kind, context.temp_allocator)
	texts := make([dynamic]string, context.temp_allocator)
	row_of := make([dynamic]int, context.temp_allocator)
	x, line := px(SEARCH), 0
	for kind in importer.Asset_Kind {
		count := src.catalog.counts[kind]
		if count == 0 {
			continue
		}
		text := fmt.tprintf("%s %d", importer.ASSET_KIND_NAMES[kind], count)
		w := px(16 + SPACE_1) + text_width(text, .Regular, pxu(SIZE_SMALL))
		if x + gap + w > room {
			line += 1
			x = w
		} else {
			x += gap + w
		}
		append(&kinds, kind)
		append(&texts, text)
		append(&row_of, line)
	}
	for r in 0 ..= line {
		if row(SPACE_3) {
			if r == 0 {
				if clay.UI()({layout = {sizing = {fixed(SEARCH), fit()}}}) {
					_ = field("unreal-search", &s.search, "Search name or path")
				}
			}
			for kind, k in kinds {
				if row_of[k] != r {
					continue
				}
				if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_1), childAlignment = {y = .Center}}}) {
					on := kind in s.kinds
					if checkbox("unreal-kind", &on, index = u32(kind)) {
						if on {
							s.kinds += {kind}
						} else {
							s.kinds -= {kind}
						}
					}
					label(texts[k], t.text, SIZE_SMALL, wrap = .None)
				}
			}
		}
	}
	if row(SPACE_2) {
		shown := unreal_shown(src)
		ids, _ := unreal_chosen(src)
		label(fmt.tprintf("%d shown, %d chosen", len(shown), len(ids)), t.text_muted, SIZE_SMALL, wrap = .None)
		if link("unreal-select-all", "Select all shown", size = SIZE_SMALL) {
			unreal_select_shown(true)
		}
		if link("unreal-select-none", "Clear selection", size = SIZE_SMALL) {
			for &c in s.chosen {
				c = false
			}
		}
		if s.kinds != {} || len(field_text(&s.search)) > 0 || s.folder != "" {
			if link("unreal-clear-filter", "Clear filter", size = SIZE_SMALL) {
				s.kinds = {}
				field_set(&s.search, "")
				s.folder = ""
			}
		}
	}
}

@(private = "file")
unreal_list :: proc(src: ^usecases.Unreal_Source) {
	s := &app.unreal
	t := ui.theme
	shown := unreal_shown(src)
	if len(shown) == 0 {
		if column(SPACE_2) {
			heading("No asset matches the filter")
			muted("Clear the filter, or choose another folder.", SIZE_SMALL)
		}
		return
	}
	list := clay.ID("unreal-list")
	focused, _ := list_keys(list, &s.cursor, len(shown))
	if focused && s.cursor >= 0 && key_pressed(sdl.K_SPACE) {
		i := shown[s.cursor]
		s.chosen[i] = !s.chosen[i]
	}
	// Columns as the room allows: Path from 900, Triangles from 620 (the
	// side panel has both); the name takes the rest, the folder under it
	// when Path is not a column.
	room := unreal_room()
	with_path := room >= 900
	with_triangles := room >= 620
	columns: f32 = 110 + 72 + SPACE_3 * 4
	if with_triangles {
		columns += 80 + SPACE_3
	}
	if with_path {
		columns += 260 + SPACE_3
	}
	name_width := max(room - (16 + THUMB) - columns - 2 * SPACE_3 - 2, 80)
	// Headers over the rows' cells (the rows' padding and the list's edge):
	// a click sorts by one, again turns the order round.
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {left = u16(px(SPACE_3) + 1), right = u16(px(SPACE_3) + 1)}, childGap = pxu(SPACE_3), childAlignment = {y = .Center}}}) {
		if clay.UI()({layout = {sizing = {fixed(16 + SPACE_3 + THUMB), fit()}}}) {}
		head :: proc(text: string, key: importer.Sort_Key, width: f32) {
			s := &app.unreal
			id := clay.ID("unreal-sort", u32(key))
			if clicked(id) {
				if s.sort == key {
					s.descending = !s.descending
				} else {
					s.sort, s.descending = key, false
				}
			}
			arrow := s.sort == key ? (s.descending ? " ↓" : " ↑") : ""
			if clay.UI(id)({layout = {sizing = {width > 0 ? fixed(width) : grow(), fit()}}}) {
				label(fmt.tprintf("%s%s", text, arrow), ui.theme.text_muted, SIZE_SMALL, .Semibold, .None)
			}
		}
		head("Name", .Name, 0)
		head("Type", .Kind, 110)
		if with_triangles {
			head("Triangles", .Triangles, 80)
		}
		head("Size", .Size, 72)
		if with_path {
			head("Path", .Path, 260)
		}
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		border = list_frame(focused),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		// Only the rows in view are laid out, and only they ask for thumbnails.
		row_height := px(THUMB) + 2 * px(SPACE_1)
		scrolled := -clay.GetScrollOffset().y
		tall := ui.height
		if data := clay.GetElementData(list); data.found {
			tall = data.boundingBox.height
		}
		first := clamp(int(scrolled / row_height), 0, len(shown))
		last := clamp(first + int(tall / row_height) + 2, first, len(shown))
		if first > 0 {
			if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(first) * row_height)}}}) {}
		}
		mods := sdl.GetModState()
		for r in first ..< last {
			i := shown[r]
			a := src.catalog.assets[i]
			if s.thumb_state[i] == 0 {
				append(&s.wanted, i)
			}
			id := clay.ID("unreal-row", u32(r))
			if clicked(id) {
				switch {
				case mods & sdl.KMOD_SHIFT != {} && s.anchor >= 0:
					lo, hi := min(s.anchor, r), max(s.anchor, r)
					for k in lo ..= hi {
						if k < len(shown) && src.catalog.assets[shown[k]].kind in importer.IMPORTABLE_KINDS {
							s.chosen[shown[k]] = true
						}
					}
				case mods & sdl.KMOD_CTRL != {}:
					s.chosen[i] = !s.chosen[i]
					s.anchor = r
				case:
					s.anchor = r
				}
				s.cursor = r
				focus_on(list)
			}
			if clay.UI(id)(list_row(id, s.cursor == r)) {
				importable := a.kind in importer.IMPORTABLE_KINDS
				chosen := s.chosen[i] && importable
				if checkbox("unreal-choose", &chosen, enabled = importable, index = u32(i)) {
					s.chosen[i] = chosen
				}
				unreal_thumb(i)
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					unreal_cut("unreal-row-name", u32(i), a.name, SIZE_BODY, name_width, importable ? t.text : t.text_muted)
					if !with_path {
						unreal_cut("unreal-row-folder", u32(i), a.folder, SIZE_SMALL, name_width, t.text_muted, from_start = true)
					}
				}
				unreal_cut("unreal-row-kind", u32(i), presenters.importer_kind_word(a), SIZE_SMALL, 110, t.text)
				if with_triangles {
					unreal_cut("unreal-row-tris", u32(i), presenters.triangles_text(a.triangles), SIZE_SMALL, 80, t.text, font = .Mono)
				}
				unreal_cut("unreal-row-size", u32(i), presenters.size_cell(a.size), SIZE_SMALL, 72, t.text, font = .Mono)
				if with_path {
					unreal_cut("unreal-row-path", u32(i), a.folder, SIZE_SMALL, 260, t.text_muted, from_start = true)
				}
			}
		}
		if last < len(shown) {
			if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(len(shown) - last) * row_height)}}}) {}
		}
	}
	muted("Click a row to look at it; Ctrl+click or Space chooses it, Shift+click chooses a range. Grey rows (audio, blueprints, other) are listed but not imported.", SIZE_SMALL)
}

@(private = "file")
unreal_thumb :: proc(i: int) {
	t := ui.theme
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Unreal_Draw{asset = i}
	if clay.UI()({
		layout = {sizing = {fixed(THUMB), fixed(THUMB)}},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border, width = clay.BorderOutside(1)},
	}) {
		if clay.UI()({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {}
	}
}

// Draws a thumbnail's texture into its box, fitted and centred.
unreal_draw :: proc(box: clay.BoundingBox, d: Unreal_Draw) {
	s := &app.unreal
	if d.asset < 0 || d.asset >= len(s.textures) || s.textures[d.asset] == nil {
		return
	}
	texture := s.textures[d.asset]
	w, h: f32
	_ = sdl.GetTextureSize(texture, &w, &h)
	room := min(box.width, box.height) - 2
	fit := room / max(w, h)
	to := sdl.FRect{box.x + (box.width - w * fit) / 2, box.y + (box.height - h * fit) / 2, w * fit, h * fit}
	_ = sdl.RenderTexture(ui.renderer, texture, nil, &to)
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
			unreal_cut("unreal-result-folder", 0, r.folder, SIZE_SMALL, max(unreal_room() - 80, 120), t.text_muted, font = .Mono, from_start = true)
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
// cooked game is opened.
@(private = "file")
unreal_side :: proc() {
	s := &app.unreal
	t := ui.theme
	width := unreal_side_width()
	if clay.UI(clay.ID("unreal-side"))({
		layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if column(SPACE_2) {
			if panel_heading("Asset") {}
			src := unreal_source()
			if src == nil || s.cursor < 0 || s.cursor >= len(s.shown) {
				muted("Click a row to see it here.", SIZE_SMALL)
			} else {
				i := s.shown[s.cursor]
				a := src.catalog.assets[i]
				draw := new(Custom_Draw, context.temp_allocator)
				draw^ = Unreal_Draw{asset = i}
				side := width - 2 * SPACE_4
				if clay.UI()({
					layout = {sizing = {fixed(side), fixed(side)}},
					backgroundColor = t.raised,
					cornerRadius = clay.CornerRadiusAll(px(CORNER)),
					border = {color = t.border, width = clay.BorderOutside(1)},
				}) {
					if clay.UI()({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {}
				}
				// Values cut to the panel, whole in a tooltip; a path keeps its
				// end (rule LN9).
				room := width - 2 * SPACE_4 - 72 - SPACE_3
				side_row :: proc(key: string, index: u32, value: string, room: f32, from_start := false) {
					if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3)}}) {
						if clay.UI()({layout = {sizing = {fixed(72), fit()}}}) {
							muted(key)
						}
						unreal_cut("unreal-side-value", index, value, SIZE_BODY, room, ui.theme.text, from_start = from_start)
					}
				}
				if column(SPACE_1) {
					side_row("Name", 0, a.name, room)
					side_row("Type", 1, presenters.importer_kind_word(a), room)
					if a.triangles >= 0 {
						side_row("Triangles", 2, presenters.triangles_text(a.triangles), room)
					}
					side_row("Size", 3, presenters.size_cell(a.size), room)
					side_row("Package", 4, a.id, room, from_start = true)
				}
			}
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
