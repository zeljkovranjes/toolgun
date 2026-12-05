package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../formats/model"
import "../presenters"
import "../usecases"
import "raster"
import clay "../vendor/clay"

// The Unity importer's window: the asset browser every importer shares
// (importer_browser.odin) over a source's assets, its thumbnails rendered
// here (a model's measuring its triangles), and the import `toolgun import
// unity` makes. Opening (unpacking a package, AssetRipper for a game),
// thumbnails and the import run on jobs.

Unity_Job :: struct {
	path:      string,
	src:       usecases.Unity_Source,
	// Thumbnails: the assets asked for, each one's image (empty for none) and
	// a model's triangles (-1 when not measured); ready[k] set once done.
	indices:   []int,
	thumbs:    []model.Image,
	triangles: []int,
	ready:     []bool,
	request:   usecases.Unity_Import_Request,
	result:    usecases.Unity_Import_Result,
}

Unity_State :: struct {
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
	presets:       bool,
}

unity_open_window :: proc() {
	s := &app.unity
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Unity, "toolgun · Unity importer", size, {720, 480}) {
		return
	}
	if windows[.Unity].focus == 0 {
		windows[.Unity].focus = clay.ID("unity-open-package").id
	}
	if s.started {
		return
	}
	s.started = true
	s.browser.name = "unity"
	s.presets = true
	s.cursor = -1
	if project := app.project.path; project != "" {
		field_set(&s.output, project)
	}
}

unity_window_closed :: proc() {
	browser_textures_free(&app.unity.browser)
}

unity_busy :: proc() -> bool {
	s := &app.unity
	return jobs_collect(s.opening, s.thumbing, s.importing) || unity_shot_pending()
}

// The source opened, once read.
unity_source :: proc() -> ^usecases.Unity_Source {
	s := &app.unity
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.unity.src
}

unity_open_source :: proc(path: string) {
	s := &app.unity
	job_drop(&s.opening)
	s.error = ""
	delete(s.source)
	s.source = strings.clone(path, ui.ctx.allocator)
	job := job_new(.Unity_Open)
	job.unity.path = job_text(job, path)
	s.opening = job_go(job)
	windows[.Unity].again = true
}

unity_dialog_answer :: proc(purpose: Dialog, paths: []string) {
	s := &app.unity
	if len(paths) == 0 {
		return
	}
	#partial switch purpose {
	case .Unity_Package, .Unity_Folder:
		unity_open_source(paths[0])
	case .Unity_Output:
		field_set(&s.output, paths[0])
	}
	windows[.Unity].again = true
}

unity_job_run :: proc(job: ^Job, s: usecases.Services) {
	u := &job.unity
	#partial switch job.kind {
	case .Unity_Open:
		u.src, job.error = usecases.unity_open(s, u.path, &job.progress, job_log(job))
		job.ok = job.error == ""
	case .Unity_Thumbs:
		src := &job.reads[0].unity.src
		for index, k in u.indices {
			if usecases.progress_cancelled(&job.progress) {
				return
			}
			a := src.catalog.assets[index]
			u.triangles[k] = -1
			if a.kind == .Model {
				if p, ok := usecases.unity_preview_model(s, src, a, 256); ok {
					u.thumbs[k] = preview_render_model(p, BROWSER_THUMB_PIXELS)
					u.triangles[k] = 0
					for m in p.meshes {
						u.triangles[k] += len(m.indices) / 3
					}
				}
			} else if a.kind == .Prefab {
				// The model it draws with.
				if m, found := usecases.unity_prefab_model(s, src, a); found {
					if p, ok := usecases.unity_preview_model(s, src, m, 256); ok {
						u.thumbs[k] = preview_render_model(p, BROWSER_THUMB_PIXELS)
					}
				}
			}
			if u.thumbs[k].width == 0 {
				if img, ok := usecases.unity_thumbnail_image(s, src, a, BROWSER_THUMB_PIXELS); ok {
					u.thumbs[k] = img
				}
			}
			sync.atomic_store(&u.ready[k], true)
			wake()
		}
		job.ok = true
	case .Unity_Import:
		src := &job.reads[0].unity.src
		u.result, job.error = usecases.unity_import(s, src, u.request, &job.progress)
		job.ok = job.error == "" && len(u.result.errors) == 0
		if job.error == "" && len(u.result.errors) > 0 {
			job.error = strings.join(u.result.errors[:], "\n")
		}
	}
}

// A model's thumbnail (the Unity and Godot importers'): drawn from above
// its front-left, lit from the camera, its textures on, on a clear
// background.
preview_render_model :: proc(p: usecases.Preview_Model, size: int) -> (img: model.Image) {
	lo, hi := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
	for m in p.meshes {
		for v in m.positions {
			lo, hi = linalg.min(lo, v), linalg.max(hi, v)
		}
	}
	if lo.x > hi.x {
		return
	}
	// Into Y up, then turned 35 degrees and tipped 25 towards the camera.
	up_of :: proc(v: [3]f32, up: model.Up_Axis) -> [3]f32 {
		switch up {
		case .Z:
			return {v.x, v.z, -v.y}
		case .X:
			return {-v.y, v.x, v.z}
		case .Y:
		}
		return v
	}
	yaw := linalg.quaternion_angle_axis_f32(math.to_radians(f32(35)), {0, 1, 0})
	pitch := linalg.quaternion_angle_axis_f32(math.to_radians(f32(25)), {1, 0, 0})
	turn := pitch * yaw
	center := (lo + hi) / 2
	radius := max(linalg.length(hi - lo) / 2, 1e-6)
	scale := f32(size) * 0.46 / radius
	light := linalg.normalize([3]f32{0.3, 0.5, 1})

	textures := make([]raster.Texture, len(p.images), context.temp_allocator)
	for image, i in p.images {
		textures[i] = raster.texture_make(image.pixels, image.width, image.height, context.temp_allocator)
	}
	materials := make([]raster.Material, len(p.material_image) + 1, context.temp_allocator)
	for image, i in p.material_image {
		materials[i] = {two_sided = true}
		if image >= 0 && image < len(textures) && len(textures[image].levels) > 0 {
			materials[i].texture = &textures[image]
		}
	}
	materials[len(p.material_image)] = {two_sided = true}

	screen := make([dynamic][3]f32, context.temp_allocator)
	uv := make([dynamic][2]f32, context.temp_allocator)
	color := make([dynamic][4]f32, context.temp_allocator)
	triangles := make([dynamic][3]i32, context.temp_allocator)
	material := make([dynamic]u16, context.temp_allocator)
	for m in p.meshes {
		base := i32(len(screen))
		for v, i in m.positions {
			q := linalg.quaternion_mul_vector3(turn, up_of(v - center, p.up))
			append(&screen, [3]f32{f32(size) / 2 + q.x * scale, f32(size) / 2 - q.y * scale, q.z})
			append(&uv, i < len(m.uvs) ? m.uvs[i] : [2]f32{})
			shade: f32 = 0.85
			if i < len(m.normals) {
				n := linalg.quaternion_mul_vector3(turn, up_of(m.normals[i], p.up))
				shade = 0.35 + 0.65 * abs(linalg.dot(linalg.normalize0(n), light))
			}
			append(&color, [4]f32{shade, shade, shade, 1})
		}
		parts := m.parts
		whole := [1]model.Mesh_Part{{first = 0, count = len(m.indices), material = -1}}
		if len(parts) == 0 {
			parts = whole[:]
		}
		tinted := make([]bool, len(m.positions), context.temp_allocator)
		for part in parts {
			slot := part.material >= 0 && part.material < len(p.material_image) ? part.material : len(p.material_image)
			tint := slot < len(p.material_color) ? p.material_color[slot] : [4]f32{0.75, 0.75, 0.75, 1}
			for t := part.first; t + 2 < part.first + part.count; t += 3 {
				tri := [3]i32{base + i32(m.indices[t]), base + i32(m.indices[t + 1]), base + i32(m.indices[t + 2])}
				append(&triangles, tri)
				append(&material, u16(slot))
				for corner in tri {
					if !tinted[corner - base] {
						tinted[corner - base] = true
						color[corner].rgb *= tint.rgb
					}
				}
			}
		}
	}
	target := raster.Target {
		width  = size,
		height = size,
		color  = make([]u32, size * size, context.temp_allocator),
		depth  = make([]f32, size * size, context.temp_allocator),
	}
	for &d in target.depth {
		d = -max(f32)
	}
	pool: raster.Pool
	raster.pool_init(&pool, context.temp_allocator)
	raster.draw(&pool, target, {screen = screen[:], uv = uv[:], color = color[:], triangles = triangles[:], material = material[:], materials = materials})
	raster.pool_destroy(&pool)
	img = {width = size, height = size, pixels = make([]u8, size * size * 4)}
	for c, i in target.color {
		(^u32)(&img.pixels[i * 4])^ = c
	}
	return
}

@(private = "file")
unity_poll :: proc() {
	s := &app.unity
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			job_drop(&s.thumbing)
			job_drop(&s.imported)
			job_drop(&s.opened)
			s.opened, s.opening = s.opening, nil
			browser_open(&s.browser, len(unity_source().catalog.assets))
		} else {
			s.error = strings.clone(s.opening.error, ui.ctx.allocator)
			job_drop(&s.opening)
		}
	}
	if s.importing != nil && job_done(s.importing) {
		job_drop(&s.imported)
		s.imported, s.importing = s.importing, nil
	}
	src := unity_source()
	if src == nil {
		return
	}
	// Thumbnails made: into textures, triangles into the catalog.
	if s.thumbing != nil && job_done(s.thumbing) {
		u := &s.thumbing.unity
		for index, k in u.indices {
			if u.ready[k] && u.triangles[k] >= 0 {
				src.catalog.assets[index].triangles = u.triangles[k]
			}
		}
		browser_thumbs_made(&s.browser, u.indices, u.thumbs, u.ready)
		job_drop(&s.thumbing)
		// Sorted by triangles: the counts just measured move rows.
		if s.sort == .Triangles {
			browser_reshow(&s.browser)
		}
		windows[.Unity].again = true
	}
	if s.thumbing != nil {
		clear(&s.wanted)
		return
	}
	if asked := browser_thumbs_wanted(&s.browser); len(asked) > 0 {
		job := job_new(.Unity_Thumbs)
		allocator := job_allocator(job)
		job.unity.indices = make([]int, len(asked), allocator)
		copy(job.unity.indices, asked)
		job.unity.thumbs = make([]model.Image, len(asked), allocator)
		job.unity.triangles = make([]int, len(asked), allocator)
		job.unity.ready = make([]bool, len(asked), allocator)
		s.thumbing = job_go_reading(job, s.opened)
	}
}

@(private = "file")
unity_chosen :: proc() -> []string {
	src := unity_source()
	if src == nil {
		return nil
	}
	ids, _ := browser_chosen(&app.unity.browser, &src.catalog)
	return ids
}

@(private = "file")
unity_request :: proc(ids: []string) -> usecases.Unity_Import_Request {
	s := &app.unity
	return {to = strings.trim_space(field_text(&s.output)), assets = ids, presets = s.presets}
}

@(private = "file")
unity_command :: proc() -> string {
	s := &app.unity
	src := unity_source()
	if src == nil {
		return presenters.unity_import_command(s.source, nil, browser_filter(&s.browser), false, unity_request(nil))
	}
	ids, all_shown := browser_chosen(&s.browser, &src.catalog)
	return presenters.unity_import_command(src.path, ids, browser_filter(&s.browser), all_shown, unity_request(ids))
}

@(private = "file")
unity_blocked :: proc() -> string {
	s := &app.unity
	src := unity_source()
	switch {
	case s.opening != nil:
		return "Opening the source…"
	case src == nil:
		return s.error != "" ? s.error : "Open a package, a project or a game first."
	case len(src.catalog.assets) == 0:
		return "The source holds no assets."
	case strings.trim_space(field_text(&s.output)) == "":
		return "Choose where to write: an s&box project, or a folder in its Assets."
	case len(unity_chosen()) == 0:
		return "Choose the assets to import: tick them, or Select all shown (Ctrl+A)."
	}
	return ""
}

unity_import_start :: proc() {
	s := &app.unity
	if s.importing != nil || unity_blocked() != "" {
		return
	}
	job := job_new(.Unity_Import)
	allocator := job_allocator(job)
	ids := unity_chosen()
	request := unity_request(ids)
	request.to = job_text(job, request.to)
	copied := make([]string, len(ids), allocator)
	for id, i in ids {
		copied[i] = job_text(job, id)
	}
	request.assets = copied
	job.unity.request = request
	job_drop(&s.imported)
	s.importing = job_go_reading(job, s.opened)
	windows[.Unity].again = true
}

// ---- the window -------------------------------------------------------------------------------

unity_frame :: proc() {
	unity_poll()
	unity_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		unity_open_source(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	s := &app.unity
	src := unity_source()
	switch {
	case key_pressed(sdl.K_W, CTRL):
		window_close(.Unity)
		return
	case key_pressed(sdl.K_O, CTRL + SHIFT):
		dialog_open_folder(.Unity_Folder)
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Unity_Package)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(unity_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		unity_import_start()
	case key_pressed(sdl.K_A, CTRL):
		if src != nil {
			browser_select_shown(&s.browser, &src.catalog, true)
		}
	case key_pressed(sdl.K_F5):
		if s.source != "" {
			unity_open_source(s.source)
		}
	}
	t := ui.theme
	if clay.UI(clay.ID("unity-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		unity_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if browser_folders_shown(src != nil) {
				browser_folders(&s.browser, &src.catalog)
			}
			unity_main()
			unity_side()
		}
	}
}

@(private = "file")
unity_room :: proc() -> f32 {
	return browser_room(unity_source() != nil)
}

@(private = "file")
unity_summary :: proc() -> string {
	src := unity_source()
	if src == nil {
		return "Unity packages, projects and built games, to s&box models, prefabs, scenes, materials and animations."
	}
	return fmt.tprintf("%s · %s · opened in %.2f s", src.catalog.kind, presenters.importer_counts(&src.catalog), src.seconds)
}

@(private = "file")
unity_header :: proc() {
	s := &app.unity
	t := ui.theme
	blocked := unity_blocked()
	busy := s.importing != nil
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			title("Unity importer")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(unity_summary(), t.text_muted, SIZE_SMALL)
			}
			if blocked != "" && !busy {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(ui.width / ui.scale >= WIDE_LAYOUT ? 300 : 180)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			chosen := len(unity_chosen())
			text := busy ? "Importing…" : (chosen > 0 ? fmt.tprintf("Import %d", chosen) : "Import")
			if button("unity-import", text, .Primary, enabled = blocked == "" && !busy) {
				unity_import_start()
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command_line("unity-copy-command", unity_command())
	}
}

@(private = "file")
unity_main :: proc() {
	s := &app.unity
	t := ui.theme
	if clay.UI(clay.ID("unity-main"))({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom}}) {
		unity_source_row()
		unity_result()
		if s.error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("unity-error", s.error)
			}
		}
		src := unity_source()
		if src != nil {
			// Chosen clips go onto every chosen prefab; past the cap only
			// onto the prefabs whose Animator plays them (said before).
			clips, prefabs := 0, 0
			for c, i in s.chosen {
				if !c {
					continue
				}
				a := src.catalog.assets[i]
				if a.kind == .Prefab {
					prefabs += 1
				} else if a.kind == .Animation && strings.has_suffix(strings.to_lower(a.path, context.temp_allocator), ".anim") {
					clips += 1
				}
			}
			if clips * prefabs > usecases.UNITY_CLIP_PAIRS_MAX {
				if banner(.Warning) {
					glyph(.Warning)
					banner_body("unity-pairs", fmt.tprintf("%d clips on %d prefabs is more than %d retargets: each clip will go only on the prefabs whose Animator plays it. Choose fewer clips or prefabs to put every clip on every humanoid.", clips, prefabs, usecases.UNITY_CLIP_PAIRS_MAX))
				}
			}
		}
		if src == nil {
			if s.opening != nil {
				progress_bar(-1)
				muted(unity_opening_line(), SIZE_SMALL)
			} else if s.error == "" {
				browser_empty(&s.browser, "Open a .unitypackage (split parts .001, .002… are joined), a Unity project or a folder in its Assets, or a built game's _Data folder or asset bundles (read with AssetRipper, downloaded on first use). Drop one here, or use Open package… (Ctrl+O) or Open folder… (Ctrl+Shift+O).")
			}
			return
		}
		room := unity_room()
		browser_filters(&s.browser, &src.catalog, room)
		browser_list(&s.browser, &src.catalog, room, "Click a row to look at it; Ctrl+click or Space chooses it, Shift+click chooses a range. Grey rows (audio, other) are listed but not imported.")
		for n in src.catalog.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
	}
}

// What opening is doing: AssetRipper's last line for a game.
@(private = "file")
unity_opening_line :: proc() -> string {
	job := app.unity.opening
	sync.mutex_lock(&job.log_lock)
	defer sync.mutex_unlock(&job.log_lock)
	if len(job.log) > 0 {
		return fmt.tprintf("Opening %s: %s", app.unity.source, job.log[len(job.log) - 1].text)
	}
	return fmt.tprintf("Opening %s…", app.unity.source)
}

@(private = "file")
unity_source_row :: proc() {
	s := &app.unity
	t := ui.theme
	if row(SPACE_2) {
		if button("unity-open-package", "Open package…") {
			dialog_open_file(.Unity_Package)
		}
		if button("unity-open-folder", "Open folder…") {
			dialog_open_folder(.Unity_Folder)
		}
		if s.source != "" {
			// The path takes what the buttons leave, cut at the start.
			used := browser_button_width("Open package…") + browser_button_width("Open folder…") + browser_button_width("Open again") + 3 * px(SPACE_2)
			browser_cut("unity-source", 0, s.source, SIZE_SMALL, max(unity_room() - used / ui.scale, 80), t.text, font = .Mono, from_start = true)
			if button("unity-reopen", "Open again", enabled = s.opening == nil) {
				unity_open_source(s.source)
			}
		}
	}
}

// What the last import wrote, or why it failed.
@(private = "file")
unity_result :: proc() {
	s := &app.unity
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
	r := job.unity.result
	if !job.ok {
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
				banner_body("unity-result-error", job.error)
				if row() {
					if button("unity-result-copy", "Copy details") {
						copy_text(job.error)
					}
					if r.folder != "" {
						if button("unity-result-show-error", show_in_file_manager_label()) {
							open_path(r.folder)
						}
					}
					if button("unity-result-dismiss", "Dismiss") {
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
			browser_cut("unity-result-folder", 0, r.folder, SIZE_SMALL, max(unity_room() - 80, 120), t.text_muted, font = .Mono, from_start = true)
			if len(r.unsupported) > 0 || len(r.notes) > 0 {
				parts := make([dynamic]string, context.temp_allocator)
				if len(r.unsupported) > 0 {
					append(&parts, fmt.tprintf("%s no s&box counterpart", presenters.plural(len(r.unsupported), "component has", "components have")))
				}
				if len(r.notes) > 0 {
					append(&parts, presenters.plural(len(r.notes), "note", "notes"))
				}
				label(fmt.tprintf("%s: see the report.", strings.join(parts[:], " and ", context.temp_allocator)), t.text_muted, SIZE_SMALL)
			}
			if row() {
				if button("unity-result-show", show_in_file_manager_label()) {
					open_path(r.folder)
				}
				if r.report != "" {
					if button("unity-result-report", "Open report") {
						open_path(r.report)
					}
				}
				if button("unity-result-dismiss", "Dismiss") {
					job_drop(&s.imported)
				}
			}
		}
	}
}

// The asset under the cursor, larger, and where the import writes.
@(private = "file")
unity_side :: proc() {
	s := &app.unity
	t := ui.theme
	width := browser_side_width()
	if clay.UI(clay.ID("unity-side"))({
		layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		src := unity_source()
		if src == nil || s.cursor < 0 || s.cursor >= len(s.shown) {
			browser_asset_panel(&s.browser, src != nil ? &src.catalog : nil, width, nil)
		} else {
			a := src.catalog.assets[s.shown[s.cursor]]
			browser_asset_panel(&s.browser, &src.catalog, width, []Browser_Value{{key = "Path", value = a.path, from_start = true}, {key = "Id", value = a.id}})
		}
		divider()
		if column(SPACE_2) {
			if panel_heading("Import into") {
				if button("unity-output-choose", "Choose…") {
					dialog_open_folder(.Unity_Output)
				}
			}
			_ = field("unity-output", &s.output, "An s&box project, or a folder in its Assets", path = true)
			muted("Written under Assets/unity/<source>/, mirroring the source's folders, with a report of what has no s&box counterpart.", SIZE_SMALL)
			if row(SPACE_2) {
				_ = checkbox("unity-presets", &s.presets)
				label("Save humanoid avatars as Retargeter presets", t.text, SIZE_SMALL)
			}
		}
	}
}
