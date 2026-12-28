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
	filter:    Field,
	matches:   [dynamic]int,
	match:     int,
	reveal:    bool,
	inspector: int,
	sources_closed, preview_closed, maps_closed, output_closed, notes_closed: bool,
	options:   mat.Options,
	overrides: [dynamic]mat.Override,
	models:    bool,
	output:    Field,
	// The output as Toolgun filled it in, and the last project taken in
	// (project_follow).
	filled:    string,
	seen:      int,
	converting: ^Job,
	converted: ^Job,
	// The ball: where the light comes from, and the image drawn.
	light:     [2]f32,
	ball:      mat.Image,
	ball_of:   [3]int,
	ball_flip: bool,
	thumb_textures: [dynamic]^sdl.Texture,
	ball_texture:   ^sdl.Texture,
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
}

material_window_closed :: proc() {
	s := &app.material
	material_textures_free()
	if s.ball_texture != nil {
		sdl.DestroyTexture(s.ball_texture)
	}
	job_drop(&s.scanning)
	job_drop(&s.scanned)
	job_drop(&s.thumbing)
	job_drop(&s.previewing)
	job_drop(&s.preview)
	job_drop(&s.converting)
	job_drop(&s.converted)
	s^ = {}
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
	return jobs_busy(s.scanning, s.thumbing, s.previewing, s.converting) || material_shot_pending()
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
	delete(s.error)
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
			s.reveal = true
			field_set(&s.filter, "")
			clear(&s.matches)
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
	// Another project was opened in Toolgun.
	if !material_busy() {
		if _, changed := project_follow(&s.seen); changed {
			project_fill(&s.output, &s.filled, project_file())
		}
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
		return "Reading materials…"
	case len(s.sources) == 0:
		return "Add files or a folder to convert."
	case s.error != "":
		return s.error
	case session == nil:
		return "Read the sources before converting."
	case len(session.materials) == 0:
		return "No materials or texture sets were found in the sources."
	case strings.trim_space(field_text(&s.output)) == "":
		return "Choose a project or an output folder in Assets."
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

@(private = "file")
MATERIAL_INSPECTOR :: 280
@(private = "file")
MATERIAL_PREVIEW :: 320

// On smaller windows the preview shares the inspector's scroll area.
@(private = "file")
material_wide :: proc() -> bool {
	return workspace_width() >= 1060
}

@(private = "file")
material_header :: proc() {
	s := &app.material
	blocked := material_blocked()
	busy := s.converting != nil
	path := ""
	if len(s.sources) > 0 {
		path = s.sources[0]
		if len(s.sources) > 1 {
			path = fmt.tprintf("%s + %d", path, len(s.sources) - 1)
		}
	}
	if workbar(path) {
		if button("material-rescan", "Rescan", enabled = len(s.sources) > 0 && s.scanning == nil && !busy) {
			material_rescan()
		}
		if button("material-convert", busy ? "Writing…" : "Convert", .Primary, enabled = blocked == "" && !busy) {
			material_convert_start()
		}
	}
	detail := ""
	if session := material_session(); session != nil {
		detail = fmt.tprintf("%s · %s · %s · %.2f s", presenters.plural(len(session.materials), "material", "materials"), presenters.plural(len(session.models), "model", "models"), presenters.plural(len(session.images), "image", "images"), session.seconds)
	}
	if busy {
		work_status(fmt.tprintf("Writing textures · %d done", usecases.progress_count(&s.converting.progress)), detail)
	} else {
		work_status(blocked, detail, s.error != "" ? .Error : .None)
	}
	work_command(material_command())
}

@(private = "file")
material_main :: proc() {
	s := &app.material
	t := ui.theme
	if clay.UI(clay.ID("material-main"))({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = ui.dragging ? t.selection : t.background,
	}) {
		if clay.UI(clay.ID("material-sources"))({
			layout = {sizing = {grow(), clay.SizingFit({max = px(144)})}, padding = pad(12, 8), childGap = pxu(4), layoutDirection = .TopToBottom},
			backgroundColor = t.surface,
			border = {color = t.divider, width = {bottom = 1}},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			if row() {
				if button("material-add-folder", "Add folder…") {
					dialog_open_folder(.Material_Folder)
				}
				if button("material-add-files", "Add files…") {
					dialog_open_file(.Material_Sources, many = true)
				}
				if len(s.sources) > 0 {
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					if link("material-sources-toggle", fmt.tprintf("%s %s", s.sources_closed ? "Show" : "Hide", presenters.plural(len(s.sources), "source", "sources")), size = SIZE_SMALL) {
						s.sources_closed = !s.sources_closed
					}
				}
			}
			if !s.sources_closed {
				remove := -1
				for p, i in s.sources {
					if row() {
						path_line(fmt.tprintf("material-source-%d", i), p, t.text_muted)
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
		if s.converted != nil || s.error != "" {
			if clay.UI(clay.ID("material-messages"))({
				layout = {sizing = {grow(), clay.SizingFit({max = px(120)})}, layoutDirection = .TopToBottom},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				material_result()
				if s.error != "" {
					if banner(.Error) {
						glyph(.Error)
						banner_body("material-error", s.error)
					}
				}
			}
		}
		session := material_session()
		if s.scanning != nil {
			progress_bar(-1)
		}
		if session != nil && len(session.materials) > 0 {
			material_list(session)
		} else if s.scanning == nil && s.error == "" {
			if clay.UI(clay.ID("material-drop"))({
				layout = {sizing = {grow(), fit()}, padding = pad(12, 16), childGap = pxu(4), layoutDirection = .TopToBottom},
			}) {
				heading(len(s.sources) > 0 ? "No materials found" : "Drop models, materials or texture folders here")
				muted("glTF, GLB, FBX, OBJ, Unity .mat, Unreal JSON or .mat, and texture sets such as rock_albedo and rock_normal.", SIZE_SMALL)
			}
		}
	}
}

// What the last conversion wrote, or why it failed.
@(private = "file")
material_result :: proc() {
	s := &app.material
	t := ui.theme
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
			path_line("material-result-copy-path", result.folder, t.text_muted)
			if len(result.models) > 0 {
				label(fmt.tprintf("%s with their materials remapped.", presenters.plural(len(result.models), "model", "models")), t.text_muted, SIZE_SMALL)
			}
			if row() {
				if button("material-result-show", show_in_file_manager_label()) {
					open_path(result.folder)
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
	width := workspace_width() - MATERIAL_INSPECTOR - (material_wide() ? MATERIAL_PREVIEW : 0)
	show_normal := width >= 500
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(12, 8), childGap = pxu(8), childAlignment = {y = .Center}}}) {
		changed := field("material-filter", &s.filter, "Filter materials", path = true)
		if len(s.filter.text) > 0 && link("material-clear-filter", "Clear", size = SIZE_SMALL) {
			field_set(&s.filter, "")
			changed = true
		}
		if changed {
			// Filtering changes only the browser. Convert always writes the full batch.
			clear(&s.matches)
			needle := strings.to_lower(strings.trim_space(field_text(&s.filter)), context.temp_allocator)
			s.match = -1
			if needle != "" {
				for m, i in session.materials {
					if strings.contains(strings.to_lower(m.name, context.temp_allocator), needle) {
						if i == s.selected {
							s.match = len(s.matches)
						}
						append(&s.matches, i)
					}
				}
				if s.match < 0 && len(s.matches) > 0 {
					s.match = 0
				}
				s.selected = s.match >= 0 ? s.matches[s.match] : -1
			} else if s.selected < 0 {
				s.selected = 0
			}
			s.reveal = true
		}
		if strings.trim_space(field_text(&s.filter)) != "" {
			label(fmt.tprintf("%d shown · %d in batch", len(s.matches), len(session.materials)), t.text_muted, SIZE_SMALL, wrap = .None)
		}
	}
	filtered := strings.trim_space(field_text(&s.filter)) != ""
	count := filtered ? len(s.matches) : len(session.materials)
	if count == 0 {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(12, 4)}}) {
			muted("No matching materials.", SIZE_SMALL)
		}
		return
	}
	at := filtered ? &s.match : &s.selected
	focused, moved := list_keys(list, at, count)
	if moved {
		if filtered {
			s.selected = s.matches[s.match]
		}
		s.reveal = true
	}
	row_height := px(40)
	if s.reveal {
		box := clay.GetElementData(list)
		if data := clay.GetScrollContainerData(list); data.found && box.found {
			top := f32(at^) * row_height
			room := box.boundingBox.height
			if top + data.scrollPosition.y < 0 || top + row_height + data.scrollPosition.y > room {
				data.scrollPosition.y = min(0, room * 0.3 - top)
			}
			s.reveal = false
		} else {
			ui.again = true
		}
	}
	if clay.UI()({
		layout = {sizing = {grow(), fixed(24)}, padding = pad(12, 0), childGap = pxu(8), childAlignment = {y = .Center}},
		backgroundColor = t.surface,
		border = {color = t.divider, width = {bottom = 1}},
	}) {
		if clay.UI()({layout = {sizing = {fixed(32), fit()}}}) {}
		column_label :: proc(text: string, width: f32) {
			if clay.UI()({layout = {sizing = {width > 0 ? fixed(width) : grow(), fit()}}}) {
				label(text, ui.theme.text_muted, SIZE_SMALL, .Semibold, .None)
			}
		}
		column_label("Material", 0)
		column_label("Target", 64)
		if clay.UI(clay.ID("material-maps-key"))({layout = {sizing = {fixed(72), fit()}}}) {
			label("Maps", t.text_muted, SIZE_SMALL, .Semibold, .None)
			if hovered(clay.ID("material-maps-key")) {
				tooltip("C colour, N normal, R roughness, M metalness, O occlusion, H height, E emission, A opacity, S specular", .Regular)
			}
		}
		if show_normal {
			column_label("Normal", 76)
		}
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		border = focused ? list_frame(true) : {},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		// Virtual rows keep large packs cheap, including when filtered.
		scrolled := -clay.GetScrollOffset().y
		room := ui.height
		if data := clay.GetElementData(list); data.found {
			room = data.boundingBox.height
		}
		first := clamp(int(scrolled / row_height), 0, count)
		last := min(first + int(room / row_height) + 2, count)
		if first > 0 {
			if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(first) * row_height)}}}) {}
		}
		for k in first ..< last {
			i := filtered ? s.matches[k] : k
			m := session.materials[i]
			id := clay.ID("material-row", u32(i))
			if clicked(id) {
				s.selected, s.match = i, k
				focus_on(list)
			}
			item := list_row(id, s.selected == i)
			item.layout.sizing.height = fixed(40)
			item.layout.padding = pad(12, 0)
			item.layout.childGap = pxu(8)
			if clay.UI(id)(item) {
				material_thumb(i, 32)
				o := material_override_of(m.name)
				edited := o.target != nil || o.size != nil || o.normal != nil || o.blend != nil
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, clip = {horizontal = true}}) {
					room_for_name := px(width - 220 - (show_normal ? 84 : 0))
					name := elide(m.name, .Regular, pxu(SIZE_BODY), room_for_name)
					label(name, t.text, SIZE_BODY, wrap = .None)
					label(elide(m.origin, .Regular, pxu(SIZE_SMALL), room_for_name), t.text_muted, SIZE_SMALL, wrap = .None)
					if name != m.name && hovered(id) {
						tooltip(m.name, .Regular)
					}
				}
				if clay.UI()({layout = {sizing = {fixed(64), fit()}}}) {
					label(mat.TARGET_NAMES[mat.target_of(m, s.options, o)], edited ? t.accent_text : t.text, SIZE_SMALL, wrap = .None)
				}
				if clay.UI()({layout = {sizing = {fixed(72), fit()}}}) {
					label(presenters.material_maps_text(m), t.text, SIZE_SMALL, .Mono, .None)
				}
				if show_normal {
					if clay.UI()({layout = {sizing = {fixed(76), fit()}}}) {
						label(material_normal_word(m), t.text_muted, SIZE_SMALL, wrap = .None)
					}
				}
			}
		}
		if last < count {
			if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(count - last) * row_height)}}}) {}
		}
	}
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
	if s.ball_of != key || s.ball_flip != flip || s.ball_texture == nil {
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
		s.ball_of, s.ball_flip = key, flip
	}
	to := sdl.FRect{box.x + (box.width - f32(size)) / 2, box.y + (box.height - f32(size)) / 2, f32(size), f32(size)}
	_ = sdl.RenderTexture(ui.renderer, s.ball_texture, nil, &to)
}

@(private = "file")
material_side :: proc() {
	s := &app.material
	t := ui.theme
	session := material_session()
	selection := session != nil && s.selected >= 0
	if material_wide() && selection {
		if clay.UI(clay.ID("material-view"))({
			layout = {sizing = {fixed(MATERIAL_PREVIEW), grow()}, padding = pad(8, 8), childGap = pxu(8), layoutDirection = .TopToBottom},
			border = {color = t.divider, width = {left = 1}},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			material_preview_panel(MATERIAL_PREVIEW - 16)
		}
	}
	if clay.UI(clay.ID("material-side"))({
		layout = {sizing = {fixed(MATERIAL_INSPECTOR), grow()}, padding = pad(12, 8), childGap = pxu(8), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.divider, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if disclosure("material-output-section", "Output", &s.output_closed) {
			material_output_panel()
		}
		if selection && !material_wide() && disclosure("material-preview-section", "Preview", &s.preview_closed) {
			material_preview_panel(MATERIAL_INSPECTOR - 24)
		}
		if selection {
			_ = segmented("material-scope", {"Batch", "Selected material"}, &s.inspector)
		}
		if selection && s.inspector == 1 {
			material_override_panel(session.materials[s.selected])
		} else {
			material_batch_panel()
		}
		if session != nil && len(session.notes) > 0 && disclosure("material-scan-notes", "Scan notes", &s.notes_closed) {
			for note in session.notes {
				muted(break_long_words(note, .Regular, pxu(SIZE_SMALL), px(MATERIAL_INSPECTOR - 24)), SIZE_SMALL)
			}
		}
	}
}

@(private = "file")
material_preview_panel :: proc(width: f32) {
	s := &app.material
	t := ui.theme
	session := material_session()
	if column(SPACE_2) {
		m := session.materials[s.selected]
		label(break_long_words(m.name, .Semibold, pxu(SIZE_BODY), px(width)), t.text, SIZE_BODY, .Semibold)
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
		}) {
			if clay.UI()({layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}}, custom = {customData = draw}}) {
				if s.previewing != nil {
					muted("Reading its maps…", SIZE_SMALL)
				}
			}
		}
		if row() {
			muted("Drag to move the light", SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("material-light-reset", "Reset light", size = SIZE_SMALL) {
				s.light = {-0.55, 0.6}
			}
		}
		if mat.has(m.normal) && !m.normal_is_bump {
			material_normal_line(m)
		}
		if !disclosure("material-map-files", "Source maps", &s.maps_closed) {
			return
		}
		path_line("material-selected-source", m.source, t.text_muted)
		rows := make([dynamic][]string, context.temp_allocator)
		value_width := px(width - 88 - SPACE_3)
		append(&rows, presenters.row("Read as", break_long_words(m.origin, .Regular, pxu(SIZE_BODY), value_width)))
		maps := [?]struct {
			name: string,
			m:    mat.Map,
		}{{"Colour", m.color}, {"Normal", m.normal}, {"Roughness", m.roughness}, {"Metalness", m.metalness}, {"Occlusion", m.occlusion}, {"Height", m.height}, {"Emission", m.emissive}, {"Opacity", m.opacity}, {"Specular", m.specular}}
		for e in maps {
			if mat.has(e.m) {
				append(&rows, presenters.row(e.name, break_long_words(material_map_text(e.m), .Regular, pxu(SIZE_BODY), value_width)))
			}
		}
		key_values(rows[:], mono_values = false, label_width = 88)
		for n in m.notes {
			label(break_long_words(n, .Regular, pxu(SIZE_SMALL), px(width)), t.text_muted, SIZE_SMALL)
		}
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
	says := m.normal_convention == .Unknown ? "unspecified" : mat.NORMAL_CONVENTION_NAMES[m.normal_convention]
	measured := "no signal"
	if preview.material.detected != .Unknown {
		measured = fmt.tprintf("%s (%.2f)", mat.NORMAL_CONVENTION_NAMES[preview.material.detected], preview.material.confidence)
	}
	flip, mode := material_flip(m, preview)
	written := flip ? "flip green" : "keep green"
	label(fmt.tprintf("Normal: %s · measured %s · %s (%s)", says, measured, written, mat.NORMAL_MODE_NAMES[mode]), t.text, SIZE_SMALL)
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
@(private)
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
	t := ui.theme
	o := material_override_of(m.name)
	if column(SPACE_2) {
		if panel_heading("Overrides") {
			if o.name != "" && link("material-override-reset", "Use batch", size = SIZE_SMALL) {
				o.target, o.size, o.normal, o.blend = nil, nil, nil, nil
				material_override_for(m.name)^ = o
			}
		}
		label("Target", t.text, SIZE_SMALL, .Semibold, .None)
		target := 0
		if v, ok := o.target.?; ok {
			target = int(v)
		}
		if choice_rows("material-override-target", TARGET_CHOICES[:], &target, 3) {
			material_override_for(m.name).target = target == 0 ? nil : mat.Target(target)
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
		if choice_rows("material-override-size", SIZE_CHOICES[:], &size, 3) {
			material_override_for(m.name).size = size == 0 ? nil : mat.SIZES[size - 1]
		}
		label("Normal map", t.text, SIZE_SMALL, .Semibold, .None)
		normal := 0
		if v, ok := o.normal.?; ok {
			normal = int(v) + 1
		}
		if choice_rows("material-override-normal", NORMAL_CHOICES[:], &normal, 3) {
			material_override_for(m.name).normal = normal == 0 ? nil : mat.Normal_Mode(normal - 1)
		}
		label("Alpha", t.text, SIZE_SMALL, .Semibold, .None)
		blend := 0
		if v, ok := o.blend.?; ok {
			blend = int(v) + 1
		}
		if choice_rows("material-override-blend", BLEND_CHOICES[:], &blend, 3) {
			material_override_for(m.name).blend = blend == 0 ? nil : mat.Blend(blend - 1)
		}
	}
}

@(private = "file")
material_batch_panel :: proc() {
	s := &app.material
	t := ui.theme
	if column(SPACE_2) {
		if panel_heading("Batch settings") {
			if link("material-defaults", "Defaults", size = SIZE_SMALL) {
				s.options = {}
				s.models = false
			}
		}
		label("Target", t.text, SIZE_SMALL, .Semibold, .None)
		target := int(s.options.target)
		choices := TARGET_CHOICES
		choices[0] = "Auto"
		if choice_rows("material-target", choices[:], &target, 3) {
			s.options.target = mat.Target(target)
		}
		if s.options.target == .Auto {
			muted("Decal, glass or unlit from the source; otherwise complex.", SIZE_SMALL)
		}
		label("Maximum texture size", t.text, SIZE_SMALL, .Semibold, .None)
		size := 0
		for value, k in mat.SIZES {
			if value == s.options.size {
				size = k
			}
		}
		if choice_rows("material-size", SIZE_CHOICES[1:], &size, 3) {
			s.options.size = mat.SIZES[size]
		}
		label("Normal maps", t.text, SIZE_SMALL, .Semibold, .None)
		normal := int(s.options.normal)
		if choice_rows("material-normal", NORMAL_CHOICES[1:], &normal, 3) {
			s.options.normal = mat.Normal_Mode(normal)
		}
		if normal == 0 {
			muted("Auto flips the green channel when it detects a green-down normal.", SIZE_SMALL)
		}
		label("Image files", t.text, SIZE_SMALL, .Semibold, .None)
		format := int(s.options.format)
		if segmented("material-format", {"PNG", "TGA"}, &format) {
			s.options.format = mat.Image_Format(format)
		}
		if row() {
			_ = toggle("material-no-alpha", &s.options.no_alpha)
			body("Ignore alpha")
		}
		if row() {
			_ = toggle("material-reencode", &s.options.reencode)
			body("Re-encode unchanged textures")
		}
		if row() {
			_ = toggle("material-models", &s.models)
			body("Write remapped .vmdl files")
		}
	}
}

@(private = "file")
material_output_panel :: proc() {
	s := &app.material
	if column(SPACE_2) {
		if row() {
			_ = field("material-output", &s.output, "Project or Assets folder", path = true)
			if button("material-output-choose", "Choose…") {
				dialog_open_folder(.Material_Output, strings.trim_space(field_text(&s.output)))
			}
		}
		muted("Projects use Assets/materials/<pack>. An Assets subfolder keeps its own path.", SIZE_SMALL)
	}
}
