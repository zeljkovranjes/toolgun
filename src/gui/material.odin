package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import mat "../domain/material"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Material converter's window: the materials in packs, models and
// material files, each with a thumbnail, previewed on a ball as s&box will
// light it, with the batch's and each material's own choices, converted as
// `toolgun material convert` converts them. Scanning, thumbnails, the
// preview's maps and the conversion run on jobs.

// What a material job takes and gives.
Material_Job :: struct {
	sources:   []string,
	session:   usecases.Material_Session,
	// Thumbnails: one per material, ready[i] set once thumbs[i] is made.
	thumbs:    []mat.Image,
	ready:     []bool,
	// The preview: the material shown and its maps, decoded small, and how
	// its normal map measured.
	index:     int,
	maps:      mat.Preview_Maps,
	detected:  mat.Normal_Convention,
	confidence: f32,
	request:   usecases.Material_Request,
	result:    usecases.Material_Result,
}

Material_State :: struct {
	started:   bool,
	sources:   [dynamic]string,
	scanning:  ^Job,
	// The scan shown, its thumbnails and the selected material's maps.
	scanned:   ^Job,
	thumbing:  ^Job,
	previewing: ^Job,
	preview:   ^Job,
	error:     string,
	selected:  int,
	options:   mat.Options,
	overrides: [dynamic]mat.Override,
	models:    bool,
	output:    Field,
	converting: ^Job,
	converted: ^Job,
	// The ball: where the light comes from, and the image drawn.
	light:     [2]f32,
	ball:      mat.Image,
	ball_of:   [3]int,
	ball_flip: bool,
	thumb_textures: [dynamic]^sdl.Texture,
	ball_texture:   ^sdl.Texture,
	ball_dirty:     bool,
}

// A custom element of the window: a material's thumbnail, or the ball (-1).
Material_Draw :: struct {
	thumb: int,
}

@(private = "file")
BALL_SIZE :: 320

material_open_window :: proc() {
	s := &app.material
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Material, "toolgun · Material converter", size, {720, 480}) {
		return
	}
	if windows[.Material].focus == 0 {
		windows[.Material].focus = clay.ID("material-add-folder").id
	}
	if s.started {
		return
	}
	s.started = true
	s.selected = -1
	s.light = {-0.55, 0.6}
	if project := app.project.path; project != "" {
		field_set(&s.output, project)
	}
}

material_window_closed :: proc() {
	s := &app.material
	material_textures_free()
	if s.ball_texture != nil {
		sdl.DestroyTexture(s.ball_texture)
		s.ball_texture = nil
	}
	s.ball_of = {}
}

@(private = "file")
material_textures_free :: proc() {
	s := &app.material
	for t in s.thumb_textures {
		if t != nil {
			sdl.DestroyTexture(t)
		}
	}
	clear(&s.thumb_textures)
}

material_busy :: proc() -> bool {
	s := &app.material
	return jobs_collect(s.scanning, s.thumbing, s.previewing, s.converting) || material_shot_pending()
}

// The scan shown, once read.
material_session :: proc() -> ^usecases.Material_Session {
	s := &app.material
	if s.scanned == nil || !job_done(s.scanned) || !s.scanned.ok {
		return nil
	}
	return &s.scanned.material.session
}

// Adds sources and scans them all again.
material_add_sources :: proc(paths: []string) {
	s := &app.material
	for p in paths {
		known := false
		for have in s.sources {
			known ||= have == p
		}
		if !known {
			append(&s.sources, strings.clone(p, ui.ctx.allocator))
		}
	}
	material_rescan()
}

material_rescan :: proc() {
	s := &app.material
	job_drop(&s.scanning)
	s.error = ""
	if len(s.sources) == 0 {
		job_drop(&s.scanned)
		job_drop(&s.thumbing)
		job_drop(&s.preview)
		job_drop(&s.previewing)
		material_textures_free()
		s.selected = -1
		return
	}
	job := job_new(.Material_Scan)
	sources := make([]string, len(s.sources), job_allocator(job))
	for p, i in s.sources {
		sources[i] = job_text(job, p)
	}
	job.material.sources = sources
	s.scanning = job_go(job)
	windows[.Material].again = true
}

material_dialog_answer :: proc(purpose: Dialog, paths: []string) {
	s := &app.material
	#partial switch purpose {
	case .Material_Sources, .Material_Folder:
		material_add_sources(paths)
	case .Material_Output:
		if len(paths) > 0 {
			field_set(&s.output, paths[0])
		}
	}
	windows[.Material].again = true
}

material_job_run :: proc(job: ^Job, s: usecases.Services) {
	m := &job.material
	#partial switch job.kind {
	case .Material_Scan:
		m.session, job.error = usecases.material_scan(s, m.sources)
		job.ok = job.error == ""
	case .Material_Thumbs:
		session := &job.reads[0].material.session
		// Materials sharing a colour map (a kit's one palette) share its thumbnail.
		made := make(map[string]int, len(session.materials), context.temp_allocator)
		for material, i in session.materials {
			if usecases.progress_cancelled(&job.progress) {
				return
			}
			if mat.has(material.color) {
				if at, seen := made[material.color.file]; seen {
					m.thumbs[i] = m.thumbs[at]
				} else if img, ok := usecases.material_preview_image(s, session, material.color.file, 64); ok {
					m.thumbs[i] = img
					made[material.color.file] = i
				}
			}
			sync.atomic_store(&m.ready[i], true)
			if i % 16 == 0 {
				wake()
			}
		}
		wake()
		job.ok = true
	case .Material_Preview:
		session := &job.reads[0].material.session
		material := session.materials[m.index]
		decode :: proc(s: usecases.Services, session: ^usecases.Material_Session, file: string, limit: int) -> mat.Image {
			img, _ := usecases.material_preview_image(s, session, file, limit)
			return img
		}
		m.maps.color = decode(s, session, material.color.file, 512)
		m.maps.roughness = decode(s, session, material.roughness.file, 512)
		m.maps.metalness = decode(s, session, material.metalness.file, 512)
		m.maps.occlusion = decode(s, session, material.occlusion.file, 512)
		m.maps.emissive = decode(s, session, material.emissive.file, 512)
		m.maps.specular = decode(s, session, material.specular.file, 512)
		// The normal map is measured larger, as the conversion measures it whole.
		m.maps.normal = decode(s, session, material.normal.file, 2048)
		if m.maps.normal.width > 0 && !material.normal_is_bump {
			m.detected, m.confidence = mat.detect_normal_convention(m.maps.normal)
		}
		job.ok = true
	case .Material_Convert:
		session := &job.reads[0].material.session
		m.result, job.error = usecases.material_convert(s, session, m.request, &job.progress)
		job.ok = job.error == "" && len(m.result.errors) == 0
		if job.error == "" && len(m.result.errors) > 0 {
			job.error = strings.join(m.result.errors[:], "\n")
		}
	}
}

@(private = "file")
material_poll :: proc() {
	s := &app.material
	if s.scanning != nil && job_done(s.scanning) {
		if s.scanning.ok {
			job_drop(&s.scanned)
			job_drop(&s.thumbing)
			job_drop(&s.preview)
			job_drop(&s.previewing)
			job_drop(&s.converted)
			material_textures_free()
			s.scanned, s.scanning = s.scanning, nil
			session := material_session()
			s.selected = len(session.materials) > 0 ? 0 : -1
			s.ball_of = {}
			thumbs := job_new(.Material_Thumbs)
			thumbs.material.thumbs = make([]mat.Image, len(session.materials), job_allocator(thumbs))
			thumbs.material.ready = make([]bool, len(session.materials), job_allocator(thumbs))
			s.thumbing = job_go_reading(thumbs, s.scanned)
		} else {
			s.error = strings.clone(s.scanning.error, ui.ctx.allocator)
			job_drop(&s.scanning)
		}
	}
	if s.previewing != nil && job_done(s.previewing) {
		job_drop(&s.preview)
		s.preview, s.previewing = s.previewing, nil
		s.ball_of = {}
	}
	if s.converting != nil && job_done(s.converting) {
		job_drop(&s.converted)
		s.converted, s.converting = s.converting, nil
	}
	session := material_session()
	if session == nil || s.selected < 0 {
		return
	}
	// The selected material's maps are read once it is selected.
	wanted := s.selected
	if s.previewing != nil {
		if s.previewing.material.index != wanted {
			job_drop(&s.previewing)
		}
	}
	if s.previewing == nil && (s.preview == nil || s.preview.material.index != wanted) {
		job := job_new(.Material_Preview)
		job.material.index = wanted
		s.previewing = job_go_reading(job, s.scanned)
	}
}

// The override of the material named, made when it has none.
@(private = "file")
material_override_for :: proc(name: string) -> ^mat.Override {
	s := &app.material
	for &o in s.overrides {
		if o.name == name {
			return &o
		}
	}
	append(&s.overrides, mat.Override{name = strings.clone(name, ui.ctx.allocator)})
	return &s.overrides[len(s.overrides) - 1]
}

@(private = "file")
material_override_of :: proc(name: string) -> mat.Override {
	for o in app.material.overrides {
		if o.name == name {
			return o
		}
	}
	return {}
}

// Overrides that change something, as the CLI takes them.
@(private = "file")
material_overrides :: proc() -> []mat.Override {
	out := make([dynamic]mat.Override, context.temp_allocator)
	for o in app.material.overrides {
		if o.target != nil || o.size != nil || o.normal != nil || o.blend != nil {
			append(&out, o)
		}
	}
	return out[:]
}

@(private = "file")
material_request :: proc() -> usecases.Material_Request {
	s := &app.material
	return {to = strings.trim_space(field_text(&s.output)), options = s.options, overrides = material_overrides(), models = s.models}
}

@(private = "file")
material_command :: proc() -> string {
	return presenters.material_command(app.material.sources[:], material_request())
}

@(private = "file")
material_blocked :: proc() -> string {
	s := &app.material
	session := material_session()
	switch {
	case s.scanning != nil:
		return "Reading the sources…"
	case len(s.sources) == 0:
		return "Add a folder or files first."
	case session == nil:
		return s.error != "" ? s.error : "Nothing read yet."
	case len(session.materials) == 0:
		return "No materials or texture sets were found in the sources."
	case strings.trim_space(field_text(&s.output)) == "":
		return "Choose where to write: an s&box project, or a folder in its Assets."
	}
	return ""
}

material_convert_start :: proc() {
	s := &app.material
	if s.converting != nil || material_blocked() != "" {
		return
	}
	job := job_new(.Material_Convert)
	allocator := job_allocator(job)
	request := material_request()
	request.to = job_text(job, request.to)
	overrides := make([]mat.Override, len(request.overrides), allocator)
	for o, i in request.overrides {
		overrides[i] = o
		overrides[i].name = job_text(job, o.name)
	}
	request.overrides = overrides
	job.material.request = request
	job_drop(&s.converted)
	s.converting = job_go_reading(job, s.scanned)
	windows[.Material].again = true
}

// ---- the window -------------------------------------------------------------------------------

material_frame :: proc() {
	material_poll()
	material_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		material_add_sources(ui.drops[:])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_W, CTRL):
		window_close(.Material)
		return
	case key_pressed(sdl.K_O, CTRL + SHIFT):
		dialog_open_folder(.Material_Folder)
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Material_Sources, many = true)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(material_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		material_convert_start()
	case key_pressed(sdl.K_F5):
		material_rescan()
	}
	t := ui.theme
	if clay.UI(clay.ID("material-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		material_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			material_main()
			material_side()
		}
	}
}

// Wide enough for the list's every column and the wide side panel.
@(private = "file")
material_wide :: proc() -> bool {
	return ui.width / ui.scale >= WIDE_LAYOUT
}

@(private = "file")
material_summary :: proc() -> string {
	session := material_session()
	if session == nil {
		return "glTF, FBX, OBJ, Unity and Unreal materials, and loose texture sets, to s&box materials."
	}
	return fmt.tprintf("%s from %s, %s · read in %.2f s", presenters.plural(len(session.materials), "material", "materials"), presenters.plural(len(session.models), "model", "models"), presenters.plural(len(session.images), "image", "images"), session.seconds)
}

@(private = "file")
material_header :: proc() {
	s := &app.material
	t := ui.theme
	blocked := material_blocked()
	busy := s.converting != nil
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			title("Material converter")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(material_summary(), t.text_muted, SIZE_SMALL)
			}
			if blocked != "" && !busy {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(material_wide() ? 300 : 180)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			if button("material-convert", busy ? "Converting…" : "Convert", .Primary, enabled = blocked == "" && !busy) {
				material_convert_start()
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command_line("material-copy-command", material_command())
	}
}

@(private = "file")
material_main :: proc() {
	s := &app.material
	t := ui.theme
	if clay.UI(clay.ID("material-main"))({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom}}) {
		material_sources()
		material_result()
		if len(s.sources) == 0 {
			material_empty()
			return
		}
		if s.error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("material-error", s.error)
			}
		}
		session := material_session()
		if session == nil {
			if s.scanning != nil {
				progress_bar(-1)
				muted("Reading materials, models and images…", SIZE_SMALL)
			}
			return
		}
		if len(session.materials) == 0 {
			if column(SPACE_2) {
				heading("No materials found")
				muted(fmt.tprintf("Looked in %s for glTF, FBX, OBJ, Unity .mat, Unreal JSON and .mat files, and images named like texture sets (rock_albedo, rock_normal).", strings.join(s.sources[:], ", ", context.temp_allocator)), SIZE_SMALL)
			}
			return
		}
		material_list(session)
		for n in session.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
	}
}

@(private = "file")
material_sources :: proc() {
	s := &app.material
	t := ui.theme
	if column(SPACE_2) {
		if panel_heading("Sources") {
			if button("material-add-folder", "Add folder…") {
				dialog_open_folder(.Material_Folder)
			}
			if button("material-add-files", "Add files…") {
				dialog_open_file(.Material_Sources, many = true)
			}
			if button("material-rescan", "Read again", enabled = len(s.sources) > 0 && s.scanning == nil) {
				material_rescan()
			}
		}
		remove := -1
		for p, i in s.sources {
			if row(SPACE_2) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(elide(p, .Mono, pxu(SIZE_SMALL), px(640), from_start = true), t.text, SIZE_SMALL, .Mono, .None)
				}
				if link("material-source-remove", "Remove", u32(i), size = SIZE_SMALL) {
					remove = i
				}
			}
		}
		if remove >= 0 {
			ordered_remove(&s.sources, remove)
			material_rescan()
		}
	}
}

@(private = "file")
material_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("material-drop"))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_6), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = ui.dragging ? t.focus : t.border_strong, width = clay.BorderOutside(1)},
	}) {
		heading("No sources yet")
		label("Add a pack's folder, models (glTF, GLB, FBX, OBJ) or material files (Unity .mat, Unreal JSON or .mat). Folders of textures named like sets (rock_albedo, rock_normal) become materials too. Drop them here, or use Add folder… (Ctrl+Shift+O) or Add files… (Ctrl+O).", t.text_muted, SIZE_SMALL)
		if row() {
			if button("material-drop-folder", "Add folder…") {
				dialog_open_folder(.Material_Folder)
			}
			if button("material-drop-files", "Add files…") {
				dialog_open_file(.Material_Sources, many = true)
			}
		}
	}
}

// What the last conversion wrote, or why it failed.
@(private = "file")
material_result :: proc() {
	s := &app.material
	t := ui.theme
	if s.converting != nil {
		if row(SPACE_2) {
			progress_bar(-1)
			label(fmt.tprintf("Writing textures: %d done", usecases.progress_count(&s.converting.progress)), t.text_muted, SIZE_SMALL, wrap = .None)
		}
		return
	}
	job := s.converted
	if job == nil {
		return
	}
	result := job.material.result
	if !job.ok {
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
				banner_body("material-result-error", job.error)
				if row() {
					if button("material-result-copy", "Copy details") {
						copy_text(job.error)
					}
					if button("material-result-dismiss", "Dismiss") {
						job_drop(&s.converted)
					}
				}
			}
		}
		return
	}
	if banner(.Success) {
		glyph(.Success)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			body(fmt.tprintf("Wrote %s and %s (%d copied as they were, %d converted) in %.1f s.", presenters.plural(len(result.batch.plans), "material", "materials"), presenters.plural(result.copied + result.encoded, "texture", "textures"), result.copied, result.encoded, result.seconds))
			label(elide(result.folder, .Mono, pxu(SIZE_SMALL), px(560), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
			if len(result.models) > 0 {
				label(fmt.tprintf("%s with their materials remapped.", presenters.plural(len(result.models), "model", "models")), t.text_muted, SIZE_SMALL)
			}
			if row() {
				if button("material-result-show", show_in_file_manager_label()) {
					open_path(result.folder)
				}
				if button("material-result-copy-path", "Copy path") {
					copy_text(result.folder)
				}
				if button("material-result-dismiss", "Dismiss") {
					job_drop(&s.converted)
				}
			}
		}
	}
}

@(private = "file")
material_list :: proc(session: ^usecases.Material_Session) {
	s := &app.material
	t := ui.theme
	list := clay.ID("material-list")
	_, _ = list_keys(list, &s.selected, len(session.materials))
	if row(SPACE_3) {
		if clay.UI()({layout = {sizing = {fixed(48), fit()}}}) {}
		column_label :: proc(text: string, width: f32) {
			if clay.UI()({layout = {sizing = {width > 0 ? fixed(width) : grow(), fit()}}}) {
				label(text, ui.theme.text_muted, SIZE_SMALL, .Semibold, .None)
			}
		}
		column_label("Material", 0)
		column_label("Becomes", 72)
		column_label("Maps", 88)
		if material_wide() {
			column_label("Normal map", 96)
		}
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		border = list_frame(false),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		options := s.options
		// Only the rows in view are laid out (a Kenney pack has thousands):
		// spacers of the rows' height stand for the rest.
		row_height := px(36) + 2 * px(SPACE_1)
		scrolled := -clay.GetScrollOffset().y
		room := ui.height
		if data := clay.GetElementData(list); data.found {
			room = data.boundingBox.height
		}
		first := clamp(int(scrolled / row_height), 0, len(session.materials))
		last := clamp(first + int(room / row_height) + 2, first, len(session.materials))
		if first > 0 {
			if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(first) * row_height)}}}) {}
		}
		for i in first ..< last {
			m := session.materials[i]
			id := clay.ID("material-row", u32(i))
			if clicked(id) {
				s.selected = i
			}
			if clay.UI(id)(list_row(id, s.selected == i)) {
				material_thumb(i, 36)
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					label(elide(m.name, .Regular, pxu(SIZE_BODY), px(320)), t.text, SIZE_BODY, wrap = .None)
					label(elide(m.origin, .Regular, pxu(SIZE_SMALL), px(320)), t.text_muted, SIZE_SMALL, wrap = .None)
				}
				o := material_override_of(m.name)
				if clay.UI()({layout = {sizing = {fixed(72), fit()}}}) {
					label(mat.TARGET_NAMES[mat.target_of(m, options, o)], t.text, SIZE_SMALL, wrap = .None)
				}
				if clay.UI()({layout = {sizing = {fixed(88), fit()}}}) {
					label(presenters.material_maps_text(m), t.text, SIZE_SMALL, .Mono, .None)
				}
				if material_wide() {
					if clay.UI()({layout = {sizing = {fixed(96), fit()}}}) {
						label(material_normal_word(m), t.text_muted, SIZE_SMALL, wrap = .None)
					}
				}
			}
		}
		if last < len(session.materials) {
			if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(len(session.materials) - last) * row_height)}}}) {}
		}
	}
	muted("Maps: C colour, N normal, R roughness, M metalness, O occlusion, H height, E emission, A opacity, S specular.", SIZE_SMALL)
}

@(private = "file")
material_normal_word :: proc(m: mat.Material) -> string {
	switch {
	case !mat.has(m.normal):
		return "none"
	case m.normal_is_bump:
		return "bump"
	case m.normal_convention == .Unknown:
		return "measured"
	}
	return mat.NORMAL_CONVENTION_NAMES[m.normal_convention]
}

// A material's thumbnail: its colour map once read, else its colour.
@(private = "file")
material_thumb :: proc(i: int, size: f32) {
	t := ui.theme
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Material_Draw{thumb = i}
	color := t.raised
	if session := material_session(); session != nil && i < len(session.materials) {
		c := session.materials[i].color_factor
		color = {255 * mat_srgb(c.r), 255 * mat_srgb(c.g), 255 * mat_srgb(c.b), 255}
	}
	if clay.UI()({
		layout = {sizing = {fixed(size), fixed(size)}},
		backgroundColor = color,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border, width = clay.BorderOutside(1)},
	}) {
		if clay.UI()({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {}
	}
}

@(private = "file")
mat_srgb :: proc(linear: f32) -> f32 {
	c := clamp(linear, 0, 1)
	return c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(c, 1 / 2.4) - 0.055
}

// Draws a thumbnail's texture, or the ball, into its box.
material_draw :: proc(box: clay.BoundingBox, d: Material_Draw) {
	s := &app.material
	if d.thumb < 0 {
		material_draw_ball(box)
		return
	}
	thumbs := s.thumbing
	if thumbs == nil || d.thumb >= len(thumbs.material.ready) || !sync.atomic_load(&thumbs.material.ready[d.thumb]) {
		return
	}
	for len(s.thumb_textures) <= d.thumb {
		append(&s.thumb_textures, nil)
	}
	texture := s.thumb_textures[d.thumb]
	img := thumbs.material.thumbs[d.thumb]
	if texture == nil {
		if img.width == 0 {
			return
		}
		texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(img.width), i32(img.height))
		if texture == nil {
			return
		}
		_ = sdl.SetTextureScaleMode(texture, .LINEAR)
		_ = sdl.UpdateTexture(texture, nil, raw_data(img.pixels), i32(img.width * 4))
		s.thumb_textures[d.thumb] = texture
	}
	// Cropped to a square from the middle.
	side := f32(min(img.width, img.height))
	from := sdl.FRect{(f32(img.width) - side) / 2, (f32(img.height) - side) / 2, side, side}
	to := sdl.FRect{box.x + 1, box.y + 1, box.width - 2, box.height - 2}
	_ = sdl.RenderTexture(ui.renderer, texture, &from, &to)
}

// The selected material's flip, as the conversion decides it for the batch
// and the material's own choice.
@(private = "file")
material_flip :: proc(m: mat.Material, preview: ^Job) -> (flip: bool, mode: mat.Normal_Mode) {
	s := &app.material
	mode = s.options.normal
	if n, ok := material_override_of(m.name).normal.?; ok {
		mode = n
	}
	if !mat.has(m.normal) || m.normal_is_bump || preview == nil {
		return false, mode
	}
	return mat.flip_decision(mode, m.normal_convention, preview.material.detected, preview.material.confidence), mode
}

@(private = "file")
material_draw_ball :: proc(box: clay.BoundingBox) {
	s := &app.material
	session := material_session()
	preview := s.preview
	if session == nil || preview == nil || s.selected < 0 || preview.material.index != s.selected {
		return
	}
	m := session.materials[preview.material.index]
	flip, _ := material_flip(m, preview)
	size := int(min(box.width, box.height))
	if size < 8 {
		return
	}
	light := [2]f32{s.light.x, s.light.y}
	key := [3]int{s.selected + 1, size, int(light.x * 1000) * 4096 + int(light.y * 1000)}
	if s.ball_of != key || s.ball_flip != flip || s.ball_texture == nil || s.ball_dirty {
		z := math.sqrt(max(0.05, 1 - light.x * light.x - light.y * light.y))
		delete(s.ball.pixels)
		s.ball = mat.preview_ball(m, preview.material.maps, flip, size, {light.x, light.y, z})
		if s.ball_texture != nil {
			sdl.DestroyTexture(s.ball_texture)
		}
		s.ball_texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(size), i32(size))
		if s.ball_texture == nil {
			return
		}
		_ = sdl.SetTextureBlendMode(s.ball_texture, sdl.BLENDMODE_BLEND)
		_ = sdl.UpdateTexture(s.ball_texture, nil, raw_data(s.ball.pixels), i32(size * 4))
		s.ball_of, s.ball_flip, s.ball_dirty = key, flip, false
	}
	to := sdl.FRect{box.x + (box.width - f32(size)) / 2, box.y + (box.height - f32(size)) / 2, f32(size), f32(size)}
	_ = sdl.RenderTexture(ui.renderer, s.ball_texture, nil, &to)
}

@(private = "file")
material_side :: proc() {
	t := ui.theme
	width: f32 = material_wide() ? 400 : 280
	if clay.UI(clay.ID("material-side"))({
		layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		material_preview_panel(width - 2 * SPACE_4)
		divider()
		material_batch_panel()
		divider()
		material_output_panel()
	}
}

@(private = "file")
material_preview_panel :: proc(width: f32) {
	s := &app.material
	t := ui.theme
	session := material_session()
	if column(SPACE_2) {
		if panel_heading("Preview") {}
		if session == nil || s.selected < 0 || s.selected >= len(session.materials) {
			muted("Select a material to see it lit as s&box will light it.", SIZE_SMALL)
			return
		}
		m := session.materials[s.selected]
		ball := clay.ID("material-ball")
		side := min(width, BALL_SIZE)
		// Dragging on the ball moves the light.
		if ui.down && hovered(ball) {
			if data := clay.GetElementData(ball); data.found && data.boundingBox.width > 0 {
				b := data.boundingBox
				x := (ui.pointer.x - b.x) / b.width * 2 - 1
				y := 1 - (ui.pointer.y - b.y) / b.height * 2
				length := math.sqrt(x * x + y * y)
				if length > 0.95 {
					x, y = x / length * 0.95, y / length * 0.95
				}
				s.light = {x, y}
			}
		}
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Material_Draw{thumb = -1}
		if clay.UI(ball)({
			layout = {sizing = {fixed(side), fixed(side)}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			if clay.UI()({layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}}, custom = {customData = draw}}) {
				if s.previewing != nil {
					muted("Reading its maps…", SIZE_SMALL)
				}
			}
		}
		muted("Drag on the ball to move the light.", SIZE_SMALL)
		// File names have no spaces to wrap at: broken to the panel's width so
		// none of them widens it past the window (at 720 px it pushed Copy off).
		label(break_long_words(m.name, .Semibold, pxu(SIZE_BODY), px(width)), t.text, SIZE_BODY, .Semibold)
		path_line("material-selected-source", m.source, t.text_muted)
		rows := make([dynamic][]string, context.temp_allocator)
		value_width := px(width - 88 - SPACE_3)
		append(&rows, presenters.row("Read as", break_long_words(m.origin, .Regular, pxu(SIZE_BODY), value_width)))
		maps := [?]struct {
			name: string,
			m:    mat.Map,
		}{{"Colour", m.color}, {"Normal", m.normal}, {"Roughness", m.roughness}, {"Metalness", m.metalness}, {"Occlusion", m.occlusion}, {"Height", m.height}, {"Emission", m.emissive}, {"Opacity", m.opacity}}
		for e in maps {
			if mat.has(e.m) {
				append(&rows, presenters.row(e.name, break_long_words(material_map_text(e.m), .Regular, pxu(SIZE_BODY), value_width)))
			}
		}
		key_values(rows[:], mono_values = false, label_width = 88)
		if mat.has(m.normal) && !m.normal_is_bump {
			material_normal_line(m)
		}
		for n in m.notes {
			label(break_long_words(n, .Regular, pxu(SIZE_SMALL), px(width)), t.text_muted, SIZE_SMALL)
		}
		material_override_panel(m)
	}
}

@(private = "file")
material_map_text :: proc(m: mat.Map) -> string {
	// An embedded image's key is embedded:MODEL#IMAGE: the model's file name and the image's.
	name := filepath.base(strings.has_prefix(m.file, "embedded:") ? m.file[len("embedded:"):] : m.file)
	channel := ""
	#partial switch m.channel {
	case .R:
		channel = " (red)"
	case .G:
		channel = " (green)"
	case .B:
		channel = " (blue)"
	case .A:
		channel = " (alpha)"
	case .Luma:
		channel = " (grey)"
	}
	return fmt.tprintf("%s%s%s", name, channel, m.invert ? ", inverted" : "")
}

// What the normal map's source says, what it measured, and what is written.
@(private = "file")
material_normal_line :: proc(m: mat.Material) {
	s := &app.material
	t := ui.theme
	preview := s.preview
	if preview == nil || preview.material.index != s.selected {
		return
	}
	says := m.normal_convention == .Unknown ? "nothing" : mat.NORMAL_CONVENTION_NAMES[m.normal_convention]
	measured := "no signal"
	if preview.material.detected != .Unknown {
		measured = fmt.tprintf("%s (%.2f)", mat.NORMAL_CONVENTION_NAMES[preview.material.detected], preview.material.confidence)
	}
	flip, mode := material_flip(m, preview)
	written := flip ? "green flipped for s&box" : "kept as it is"
	label(fmt.tprintf("Normal map: the source says %s, it measures %s; %s (%s).", says, measured, written, mat.NORMAL_MODE_NAMES[mode]), t.text, SIZE_SMALL)
}

@(private = "file")
TARGET_CHOICES := [?]string{"Batch", "Complex", "Simple", "Glass", "Unlit", "Terrain", "Decal"}
@(private = "file")
SIZE_CHOICES := [?]string{"Batch", "Original", "4k", "2k", "1k", "512"}
@(private = "file")
NORMAL_CHOICES := [?]string{"Batch", "Auto", "OpenGL", "DirectX", "Keep", "Flip"}
@(private = "file")
BLEND_CHOICES := [?]string{"Source", "Opaque", "Mask", "Translucent", "Additive"}

// Choices in rows of a few, one selection across them; -1 selects none.
@(private = "file")
choice_rows :: proc(id: string, choices: []string, selected: ^int, per_row: int) -> (changed: bool) {
	if column(SPACE_1) {
		for start := 0; start < len(choices); start += per_row {
			end := min(start + per_row, len(choices))
			local := selected^ >= start && selected^ < end ? selected^ - start : -1
			if segmented(fmt.tprintf("%s-%d", id, start), choices[start:end], &local) {
				selected^ = start + local
				changed = true
			}
		}
	}
	return
}

@(private = "file")
material_override_panel :: proc(m: mat.Material) {
	s := &app.material
	t := ui.theme
	o := material_override_for(m.name)
	if column(SPACE_2) {
		if panel_heading("This material") {
			if link("material-override-reset", "Use the batch's", size = SIZE_SMALL) {
				o.target, o.size, o.normal, o.blend = nil, nil, nil, nil
				s.ball_dirty = true
			}
		}
		label("Becomes", t.text, SIZE_SMALL, .Semibold, .None)
		target := 0
		if v, ok := o.target.?; ok {
			target = int(v)
		}
		if choice_rows("material-override-target", TARGET_CHOICES[:], &target, material_wide() ? 4 : 3) {
			o.target = target == 0 ? nil : mat.Target(target)
		}
		label("Texture size", t.text, SIZE_SMALL, .Semibold, .None)
		size := 0
		if v, ok := o.size.?; ok {
			for value, k in mat.SIZES {
				if value == v {
					size = k + 1
				}
			}
		}
		if choice_rows("material-override-size", SIZE_CHOICES[:], &size, material_wide() ? 6 : 3) {
			o.size = size == 0 ? nil : mat.SIZES[size - 1]
		}
		label("Normal map", t.text, SIZE_SMALL, .Semibold, .None)
		normal := 0
		if v, ok := o.normal.?; ok {
			normal = int(v) + 1
		}
		if choice_rows("material-override-normal", NORMAL_CHOICES[:], &normal, material_wide() ? 6 : 3) {
			o.normal = normal == 0 ? nil : mat.Normal_Mode(normal - 1)
		}
		label("Alpha", t.text, SIZE_SMALL, .Semibold, .None)
		blend := 0
		if v, ok := o.blend.?; ok {
			blend = int(v) + 1
		}
		if choice_rows("material-override-blend", BLEND_CHOICES[:], &blend, 3) {
			o.blend = blend == 0 ? nil : mat.Blend(blend - 1)
		}
	}
}

@(private = "file")
material_batch_panel :: proc() {
	s := &app.material
	t := ui.theme
	if column(SPACE_2) {
		if panel_heading("Every material") {
			if link("material-defaults", "Defaults", size = SIZE_SMALL) {
				s.options = {}
				s.models = false
			}
		}
		label("Becomes", t.text, SIZE_SMALL, .Semibold, .None)
		target := int(s.options.target)
		choices := TARGET_CHOICES
		choices[0] = "Auto"
		if choice_rows("material-target", choices[:], &target, material_wide() ? 4 : 3) {
			s.options.target = mat.Target(target)
		}
		muted("Auto: decals, glass and unlit where the source asks for them, else complex.", SIZE_SMALL)
		label("Texture size", t.text, SIZE_SMALL, .Semibold, .None)
		size := 0
		for value, k in mat.SIZES {
			if value == s.options.size {
				size = k
			}
		}
		if choice_rows("material-size", SIZE_CHOICES[1:], &size, material_wide() ? 5 : 3) {
			s.options.size = mat.SIZES[size]
		}
		muted("The longest side; smaller textures are never enlarged.", SIZE_SMALL)
		label("Normal maps", t.text, SIZE_SMALL, .Semibold, .None)
		normal := int(s.options.normal)
		if choice_rows("material-normal", NORMAL_CHOICES[1:], &normal, material_wide() ? 5 : 3) {
			s.options.normal = mat.Normal_Mode(normal)
		}
		muted("Auto measures which way each map's green points and flips it for s&box (green up) when the measurement is sure.", SIZE_SMALL)
		label("Image files", t.text, SIZE_SMALL, .Semibold, .None)
		format := int(s.options.format)
		if segmented("material-format", {"PNG", "TGA"}, &format) {
			s.options.format = mat.Image_Format(format)
		}
		if row() {
			_ = checkbox("material-no-alpha", &s.options.no_alpha)
			label("Ignore alpha (nothing cut out or see-through)", t.text, SIZE_SMALL, wrap = .None)
		}
		if row() {
			_ = checkbox("material-reencode", &s.options.reencode)
			label("Write every texture again, even unchanged ones", t.text, SIZE_SMALL, wrap = .None)
		}
		if row() {
			_ = checkbox("material-models", &s.models)
			label("Also a .vmdl per model, its materials remapped", t.text, SIZE_SMALL, wrap = .None)
		}
	}
}

@(private = "file")
material_output_panel :: proc() {
	s := &app.material
	if column(SPACE_2) {
		if panel_heading("Write to") {}
		if row() {
			_ = field("material-output", &s.output, "A project, or a folder in its Assets", path = true)
			if button("material-output-choose", "Choose…") {
				dialog_open_folder(.Material_Output, strings.trim_space(field_text(&s.output)))
			}
		}
		muted("A project writes into its Assets/materials/<pack>; a folder inside Assets is written as it is. Each material keeps its pack's subfolders.", SIZE_SMALL)
	}
}
