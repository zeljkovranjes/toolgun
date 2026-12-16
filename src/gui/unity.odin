package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:sync"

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
	using workspace: Import_Workspace,
	presets:         bool,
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
	context.allocator = windows[.Unity].ctx.allocator
	s.cursor = -1
	if project := app.project.path; project != "" {
		field_set(&s.output, project)
	}
}

unity_window_closed :: proc() {
	import_release(&app.unity.workspace)
	app.unity = {}
}

unity_busy :: proc() -> bool {
	s := &app.unity
	return jobs_busy(s.opening, s.thumbing, s.importing) || unity_shot_pending()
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
	import_source_begin(&s.workspace, path)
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
	ids, all_shown := browser_chosen(&s.browser, &src.catalog, for_command = true)
	return presenters.unity_import_command(src.path, ids, browser_filter(&s.browser), all_shown, unity_request(ids))
}

unity_import_start :: proc() {
	s := &app.unity
	if s.importing != nil || import_blocked(&s.workspace) != "" {
		return
	}
	job := job_new(.Unity_Import)
	request := unity_request(unity_chosen())
	request.to = job_text(job, request.to)
	request.assets = job_strings(job, request.assets)
	job.unity.request = request
	job_drop(&s.imported)
	s.importing = job_go_reading(job, s.opened)
	windows[.Unity].again = true
}

// ---- the window -------------------------------------------------------------------------------

unity_frame :: proc() {
	unity_poll()
	unity_shot_drive()
	s := &app.unity
	view := Import_View {
		title       = "Unity",
		file        = .Unity_Package,
		folder      = .Unity_Folder,
		destination = .Unity_Output,
		file_text   = "Drop a .unitypackage or its first split part (.001).",
		folder_text = "Open a project, an Assets folder, a game's _Data folder or a folder of asset bundles.",
		source_text = "Built games use AssetRipper, downloaded on first use.",
		open        = unity_open_source,
		run         = unity_import_start,
		command     = unity_command,
		presets     = &s.presets,
	}
	if src := unity_source(); src != nil {
		view.catalog, view.path, view.seconds = &src.catalog, src.path, src.seconds
	}
	import_frame(&s.workspace, view)
}

// Warn before the importer restricts the clip / prefab cross product.
unity_clip_warning :: proc() {
	s := &app.unity
	if s.selected * s.selected / 4 <= usecases.UNITY_CLIP_PAIRS_MAX {
		return
	}
	src := unity_source()
	clips, prefabs := 0, 0
	for c, i in s.chosen {
		if !c {
			continue
		}
		a := src.catalog.assets[i]
		if a.kind == .Prefab {
			prefabs += 1
		} else if a.kind == .Animation && len(a.path) >= 5 && strings.equal_fold(a.path[len(a.path) - 5:], ".anim") {
			clips += 1
		}
	}
	if clips * prefabs > usecases.UNITY_CLIP_PAIRS_MAX {
		if banner(.Warning) {
			glyph(.Warning)
			banner_body("unity-pairs", fmt.tprintf("%d clips on %d prefabs exceeds %d retargets. Only prefabs whose Animator plays a clip will receive it. Select fewer clips or prefabs to apply every clip to every humanoid.", clips, prefabs, usecases.UNITY_CLIP_PAIRS_MAX))
		}
	}
}
