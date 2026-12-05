package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../domain/importer"
import "../formats/model"
import "../presenters"
import "../usecases"
import "raster"
import clay "../vendor/clay"

// The Unity importer's window: the asset browser every importer shares (a
// source's assets with lazy thumbnails, name, type, triangles and size,
// its folders, kind filters, search and a multi-selection), and the import
// `toolgun import unity` makes. Opening (unpacking a package, AssetRipper
// for a game), thumbnails and the import run on jobs.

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
	started:   bool,
	source:    string,
	opening:   ^Job,
	opened:    ^Job,
	thumbing:  ^Job,
	importing: ^Job,
	imported:  ^Job,
	error:     string,
	// The browser: filter, the rows it shows, the row under the cursor, the
	// assets chosen (by catalog index) and the anchor of a Shift range.
	search:    Field,
	kinds:     bit_set[importer.Asset_Kind],
	folder:    string,
	sort:      importer.Sort_Key,
	descending: bool,
	shown:     [dynamic]int,
	shown_of:  string,
	cursor:    int,
	anchor:    int,
	chosen:    [dynamic]bool,
	// Per asset: its thumbnail's texture, and 0 not asked, 1 asked, 2 done.
	textures:  [dynamic]^sdl.Texture,
	thumb_state: [dynamic]u8,
	// Rows in view this frame without a thumbnail yet.
	wanted:    [dynamic]int,
	output:    Field,
	presets:   bool,
}

// A thumbnail's custom element: the asset's index in the catalog.
Unity_Draw :: struct {
	asset: int,
}

@(private = "file")
THUMB :: 40
// Thumbnails are made this large so the side panel's preview (288 wide)
// is drawn from them without blocks.
@(private = "file")
THUMB_PIXELS :: 256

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
	s.presets = true
	s.cursor = -1
	if project := app.project.path; project != "" {
		field_set(&s.output, project)
	}
}

unity_window_closed :: proc() {
	unity_textures_free()
}

@(private = "file")
unity_textures_free :: proc() {
	s := &app.unity
	for t in s.textures {
		if t != nil {
			sdl.DestroyTexture(t)
		}
	}
	clear(&s.textures)
	clear(&s.thumb_state)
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
					u.thumbs[k] = unity_render_model(p, THUMB_PIXELS)
					u.triangles[k] = 0
					for m in p.meshes {
						u.triangles[k] += len(m.indices) / 3
					}
				}
			} else if a.kind == .Prefab {
				// The model it draws with.
				if m, found := usecases.unity_prefab_model(s, src, a); found {
					if p, ok := usecases.unity_preview_model(s, src, m, 256); ok {
						u.thumbs[k] = unity_render_model(p, THUMB_PIXELS)
					}
				}
			}
			if u.thumbs[k].width == 0 {
				if img, ok := usecases.unity_thumbnail_image(s, src, a, THUMB_PIXELS); ok {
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

// A model's thumbnail: drawn from above its front-left, lit from the
// camera, its textures on, on a clear background.
@(private = "file")
unity_render_model :: proc(p: usecases.Unity_Preview_Model, size: int) -> (img: model.Image) {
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
			unity_textures_free()
			s.opened, s.opening = s.opening, nil
			src := unity_source()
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
	src := unity_source()
	if src == nil {
		return
	}
	// Thumbnails made: into textures, triangles into the catalog.
	if s.thumbing != nil && job_done(s.thumbing) {
		u := &s.thumbing.unity
		for index, k in u.indices {
			if !u.ready[k] {
				s.thumb_state[index] = 0
				continue
			}
			s.thumb_state[index] = 2
			if u.triangles[k] >= 0 {
				src.catalog.assets[index].triangles = u.triangles[k]
			}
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
		// Sorted by triangles: the counts just measured move rows.
		if s.sort == .Triangles {
			delete(s.shown_of)
			s.shown_of = ""
		}
		windows[.Unity].again = true
	}
	// The rows in view ask for theirs, a screenful at a time; an asset asked
	// for twice in a frame is made once.
	if s.thumbing == nil && len(s.wanted) > 0 {
		asked := make([dynamic]int, 0, 32, context.temp_allocator)
		for index in s.wanted {
			if len(asked) < 32 && s.thumb_state[index] == 0 {
				s.thumb_state[index] = 1
				append(&asked, index)
			}
		}
		if len(asked) > 0 {
			job := job_new(.Unity_Thumbs)
			allocator := job_allocator(job)
			job.unity.indices = make([]int, len(asked), allocator)
			copy(job.unity.indices, asked[:])
			job.unity.thumbs = make([]model.Image, len(asked), allocator)
			job.unity.triangles = make([]int, len(asked), allocator)
			job.unity.ready = make([]bool, len(asked), allocator)
			s.thumbing = job_go_reading(job, s.opened)
		}
	}
	clear(&s.wanted)
}

// The filter the controls make.
@(private = "file")
unity_filter :: proc() -> importer.Filter {
	s := &app.unity
	return {kinds = s.kinds, search = strings.trim_space(field_text(&s.search)), folder = s.folder, sort = s.sort, descending = s.descending}
}

// The rows shown, made again when the filter changes; the row under the
// cursor stays on its asset while it is still shown. Sorted by triangles,
// every shown model not measured yet is asked for (a thumbnail measures it).
@(private = "file")
unity_shown :: proc(src: ^usecases.Unity_Source) -> []int {
	s := &app.unity
	f := unity_filter()
	key := fmt.tprintf("%v|%s|%s|%v|%v|%p", f.kinds, f.search, f.folder, f.sort, f.descending, src)
	if key != s.shown_of {
		at := s.cursor >= 0 && s.cursor < len(s.shown) ? s.shown[s.cursor] : -1
		delete(s.shown_of)
		s.shown_of = strings.clone(key, ui.ctx.allocator)
		clear(&s.shown)
		append(&s.shown, ..importer.filter_assets(&src.catalog, f, context.temp_allocator))
		s.cursor = min(s.cursor, len(s.shown) - 1)
		for i, r in s.shown {
			if i == at {
				s.cursor = r
				break
			}
		}
	}
	if f.sort == .Triangles {
		for i in s.shown {
			if src.catalog.assets[i].kind == .Model && src.catalog.assets[i].triangles < 0 && s.thumb_state[i] == 0 {
				append(&s.wanted, i)
			}
		}
	}
	return s.shown[:]
}

// The ids chosen, in the catalog's order; all_shown when they are exactly
// the importable rows the filter shows.
@(private = "file")
unity_chosen :: proc(src: ^usecases.Unity_Source) -> (ids: []string, all_shown: bool) {
	s := &app.unity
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
unity_request :: proc(ids: []string) -> usecases.Unity_Import_Request {
	s := &app.unity
	return {to = strings.trim_space(field_text(&s.output)), assets = ids, presets = s.presets}
}

@(private = "file")
unity_command :: proc() -> string {
	src := unity_source()
	if src == nil {
		return presenters.unity_import_command(app.unity.source, nil, unity_filter(), false, unity_request(nil))
	}
	ids, all_shown := unity_chosen(src)
	return presenters.unity_import_command(src.path, ids, unity_filter(), all_shown, unity_request(ids))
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
	}
	ids, _ := unity_chosen(src)
	if len(ids) == 0 {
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
	src := unity_source()
	ids, _ := unity_chosen(src)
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
		unity_select_shown(true)
	case key_pressed(sdl.K_F5):
		if app.unity.source != "" {
			unity_open_source(app.unity.source)
		}
	}
	t := ui.theme
	if clay.UI(clay.ID("unity-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		unity_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if unity_folders_shown() {
				unity_folders()
			}
			unity_main()
			unity_side()
		}
	}
}

@(private = "file")
unity_wide :: proc() -> bool {
	return ui.width / ui.scale >= WIDE_LAYOUT
}

// From this window width (logical) the folders show beside the list and the
// side panel takes its wide width.
@(private = "file")
UNITY_ROOMY :: 1180
@(private = "file")
UNITY_FOLDERS_WIDTH :: 220

@(private = "file")
unity_folders_shown :: proc() -> bool {
	return ui.width / ui.scale >= UNITY_ROOMY && unity_source() != nil
}

@(private = "file")
unity_side_width :: proc() -> f32 {
	return ui.width / ui.scale >= UNITY_ROOMY ? 320 : 240
}

// The width the browser's content has (logical): the window less the
// folders, the side panel, their borders and the browser's padding. Every
// row in it is laid out to fit, so nothing pushes the side panel off.
@(private = "file")
unity_room :: proc() -> f32 {
	w := ui.width / ui.scale - unity_side_width() - 1 - 2 * SPACE_4
	if unity_folders_shown() {
		w -= UNITY_FOLDERS_WIDTH + 1
	}
	return max(w, 0)
}

// A button's width (device pixels) for its text.
@(private = "file")
unity_button_width :: proc(text: string) -> f32 {
	return text_width(text, .Regular, pxu(SIZE_BODY)) + 2 * px(SPACE_3) + 2
}

@(private = "file")
unity_select_shown :: proc(on: bool) {
	s := &app.unity
	src := unity_source()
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
unity_summary :: proc() -> string {
	s := &app.unity
	src := unity_source()
	if src == nil {
		return "Unity packages, projects and built games, to s&box models, prefabs, scenes, materials and animations."
	}
	return fmt.tprintf("%s · %s · opened in %.2f s", src.catalog.kind, presenters.importer_counts(&src.catalog), s.opened.unity.src.seconds)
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
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(unity_wide() ? 300 : 180)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			chosen := 0
			if src := unity_source(); src != nil {
				ids, _ := unity_chosen(src)
				chosen = len(ids)
			}
			text := busy ? "Importing…" : (chosen > 0 ? fmt.tprintf("Import %d", chosen) : "Import")
			if button("unity-import", text, .Primary, enabled = blocked == "" && !busy) {
				unity_import_start()
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command_line("unity-copy-command", unity_command())
	}
}

// The source's folders: a click shows what is in one and under it.
@(private = "file")
unity_folders :: proc() {
	s := &app.unity
	t := ui.theme
	src := unity_source()
	if clay.UI(clay.ID("unity-folders"))({
		layout = {sizing = {fixed(UNITY_FOLDERS_WIDTH), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {right = 1}},
		clip = {vertical = true, horizontal = true, childOffset = clay.GetScrollOffset()},
	}) {
		label("Folders", t.text_muted, SIZE_SMALL, .Semibold, .None)
		folder_row :: proc(index: u32, text: string, depth: int, selected: bool) -> bool {
			id := clay.ID("unity-folder", index)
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
				unity_empty()
			}
			return
		}
		unity_filters(src)
		unity_list(src)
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
			used := unity_button_width("Open package…") + unity_button_width("Open folder…") + unity_button_width("Open again") + 3 * px(SPACE_2)
			unity_cut("unity-source", 0, s.source, SIZE_SMALL, max(unity_room() - used / ui.scale, 80), t.text, font = .Mono, from_start = true)
			if button("unity-reopen", "Open again", enabled = s.opening == nil) {
				unity_open_source(s.source)
			}
		}
	}
}

@(private = "file")
unity_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("unity-drop"))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_6), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = ui.dragging ? t.focus : t.border_strong, width = clay.BorderOutside(1)},
	}) {
		heading("No source yet")
		label("Open a .unitypackage (split parts .001, .002… are joined), a Unity project or a folder in its Assets, or a built game's _Data folder or asset bundles (read with AssetRipper, downloaded on first use). Drop one here, or use Open package… (Ctrl+O) or Open folder… (Ctrl+Shift+O).", t.text_muted, SIZE_SMALL)
	}
}

// The search and the kind filters with their counts, flowing onto as many
// rows as the room needs.
@(private = "file")
unity_filters :: proc(src: ^usecases.Unity_Source) {
	s := &app.unity
	t := ui.theme
	SEARCH :: 240
	room := px(unity_room())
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
					_ = field("unity-search", &s.search, "Search name or path")
				}
			}
			for kind, k in kinds {
				if row_of[k] != r {
					continue
				}
				if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_1), childAlignment = {y = .Center}}}) {
					on := kind in s.kinds
					if checkbox("unity-kind", &on, index = u32(kind)) {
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
		shown := unity_shown(src)
		ids, _ := unity_chosen(src)
		label(fmt.tprintf("%d shown, %d chosen", len(shown), len(ids)), t.text_muted, SIZE_SMALL, wrap = .None)
		if link("unity-select-all", "Select all shown", size = SIZE_SMALL) {
			unity_select_shown(true)
		}
		if link("unity-select-none", "Clear selection", size = SIZE_SMALL) {
			for &c in s.chosen {
				c = false
			}
		}
		if s.kinds != {} || len(field_text(&s.search)) > 0 || s.folder != "" {
			if link("unity-clear-filter", "Clear filter", size = SIZE_SMALL) {
				s.kinds = {}
				field_set(&s.search, "")
				s.folder = ""
			}
		}
	}
}

@(private = "file")
unity_list :: proc(src: ^usecases.Unity_Source) {
	s := &app.unity
	t := ui.theme
	shown := unity_shown(src)
	if len(shown) == 0 {
		if column(SPACE_2) {
			heading("No asset matches the filter")
			muted("Clear the filter, or choose another folder.", SIZE_SMALL)
		}
		return
	}
	list := clay.ID("unity-list")
	focused, _ := list_keys(list, &s.cursor, len(shown))
	if focused && s.cursor >= 0 && key_pressed(sdl.K_SPACE) {
		i := shown[s.cursor]
		s.chosen[i] = !s.chosen[i]
	}
	// Columns as the room allows: Path from 900, Triangles from 620 (the
	// side panel has both); the name takes the rest, the folder under it
	// when Path is not a column.
	room := unity_room()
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
			s := &app.unity
			id := clay.ID("unity-sort", u32(key))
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
			id := clay.ID("unity-row", u32(r))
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
				if checkbox("unity-choose", &chosen, enabled = importable, index = u32(i)) {
					s.chosen[i] = chosen
				}
				unity_thumb(i)
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					unity_cut("unity-row-name", u32(i), a.name, SIZE_BODY, name_width, importable ? t.text : t.text_muted)
					if !with_path {
						unity_cut("unity-row-folder", u32(i), a.folder, SIZE_SMALL, name_width, t.text_muted, from_start = true)
					}
				}
				unity_cut("unity-row-kind", u32(i), presenters.importer_kind_word(a), SIZE_SMALL, 110, t.text)
				if with_triangles {
					unity_cut("unity-row-tris", u32(i), presenters.triangles_text(a.triangles), SIZE_SMALL, 80, t.text, font = .Mono)
				}
				unity_cut("unity-row-size", u32(i), presenters.size_cell(a.size), SIZE_SMALL, 72, t.text, font = .Mono)
				if with_path {
					unity_cut("unity-row-path", u32(i), a.folder, SIZE_SMALL, 260, t.text_muted, from_start = true)
				}
			}
		}
		if last < len(shown) {
			if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(len(shown) - last) * row_height)}}}) {}
		}
	}
	muted("Click a row to look at it; Ctrl+click or Space chooses it, Shift+click chooses a range. Grey rows (audio, other) are listed but not imported.", SIZE_SMALL)
}

// A row's thumbnail: a box while it is coming or holds an image; an asset
// with none (an animation, a script) keeps the room empty.
@(private = "file")
unity_thumb :: proc(i: int) {
	s := &app.unity
	t := ui.theme
	if s.thumb_state[i] == 2 && s.textures[i] == nil {
		if clay.UI()({layout = {sizing = {fixed(THUMB), fixed(THUMB)}}}) {}
		return
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Unity_Draw{asset = i}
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
unity_draw :: proc(box: clay.BoundingBox, d: Unity_Draw) {
	s := &app.unity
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
			label(elide(r.folder, .Mono, pxu(SIZE_SMALL), px(max(unity_room() - 80, 120)), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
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
// Text on one line in width (logical pixels), cut with an ellipsis when it
// does not fit and then whole in a tooltip while hovered (rule LN9).
unity_cut :: proc(id: string, index: u32, text: string, size: f32, width: f32, color: clay.Color, font := Font.Regular, from_start := false) {
	eid := clay.ID(id, index)
	shown := elide(text, font, pxu(size), px(width), from_start)
	if clay.UI(eid)({layout = {sizing = {fixed(width), fit()}}, clip = {horizontal = true}}) {
		label(shown, color, size, font, .None)
	}
	if shown != text && hovered(eid) {
		tooltip(text, font)
	}
}

unity_side :: proc() {
	s := &app.unity
	t := ui.theme
	width := unity_side_width()
	if clay.UI(clay.ID("unity-side"))({
		layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if column(SPACE_2) {
			if panel_heading("Asset") {}
			src := unity_source()
			if src == nil || s.cursor < 0 || s.cursor >= len(s.shown) {
				muted("Click a row to see it here.", SIZE_SMALL)
			} else {
				i := s.shown[s.cursor]
				a := src.catalog.assets[i]
				// The thumbnail larger, while it is coming or when there is one.
				if s.thumb_state[i] != 2 || s.textures[i] != nil {
					draw := new(Custom_Draw, context.temp_allocator)
					draw^ = Unity_Draw{asset = i}
					side := width - 2 * SPACE_4
					if clay.UI()({
						layout = {sizing = {fixed(side), fixed(side)}},
						backgroundColor = t.raised,
						cornerRadius = clay.CornerRadiusAll(px(CORNER)),
						border = {color = t.border, width = clay.BorderOutside(1)},
					}) {
						if clay.UI()({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {}
					}
				}
				// Values cut to the panel, whole in a tooltip; a path keeps its
				// end (rule LN9).
				room := width - 2 * SPACE_4 - 72 - SPACE_3
				side_row :: proc(key: string, index: u32, value: string, room: f32, from_start := false) {
					if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3)}}) {
						if clay.UI()({layout = {sizing = {fixed(72), fit()}}}) {
							muted(key)
						}
						unity_cut("unity-side-value", index, value, SIZE_BODY, room, ui.theme.text, from_start = from_start)
					}
				}
				if column(SPACE_1) {
					side_row("Name", 0, a.name, room)
					side_row("Type", 1, presenters.importer_kind_word(a), room)
					if a.triangles >= 0 {
						side_row("Triangles", 2, presenters.triangles_text(a.triangles), room)
					}
					side_row("Size", 3, presenters.size_cell(a.size), room)
					side_row("Path", 4, a.path, room, from_start = true)
					side_row("Id", 5, a.id, room)
				}
			}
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
