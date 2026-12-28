package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../domain"
import "../usecases"
import clay "../vendor/clay"

Actionmesh_Mode :: enum {
	Generate,
	Extract,
}

Actionmesh_Panel :: struct {
	open:          bool,
	started:       bool,
	mode:          Actionmesh_Mode,
	hosted:        bool,
	input:         Field,
	asset:         Field,
	output:        Field,
	output_edited: bool,
	repo:          Field,
	models:        Field,
	python:        Field,
	blender:       Field,
	start:         int,
	stride:        int,
	limit:         int,
	seed:          int,
	fps:           f32,
	low_vram:      bool,
	save_frames:   bool,
	morph:         bool,
	standard:      bool,
	anatomy:       domain.Creature_Kind,
	motion:        bool,
	mesh:          bool,
	static_mesh:   bool,
	blend:         bool,
	render:        bool,
	azimuth:       f32,
	elevation:     f32,
	size:          int,
	samples:       int,
	show_log:      bool,
	log_unpinned:  bool,
	setup_closed:  bool,
	job:           ^Job,
	// Whether the outcome of the job was taken note of.
	noted:         bool,
}

ACTIONMESH_DEMO_URL :: "https://huggingface.co/spaces/facebook/ActionMeshV2"
ACTIONMESH_REPO_URL :: "https://github.com/facebookresearch/ActionMeshV2"

actionmesh_panel: Actionmesh_Panel

actionmesh_busy :: proc() -> bool {
	p := &actionmesh_panel
	return p.job != nil && !job_done(p.job)
}

actionmesh_open :: proc() {
	p := &actionmesh_panel
	if mocap_panel.open {
		mocap_close()
	}
	if smart_port.open && !smartport_busy() {
		smart_port.open = false
	}
	if !p.started {
		d := usecases.actionmesh_defaults(app.services)
		field_set(&p.repo, d.repo)
		field_set(&p.models, d.models)
		field_set(&p.python, d.python)
		field_set(&p.blender, d.blender)
		p.start = d.start
		p.stride = max(1, d.stride)
		p.limit = d.limit
		p.seed = d.seed
		p.fps = d.fps
		p.low_vram = d.low_vram
		p.save_frames = d.save_frames
		p.morph = d.morph
		p.standard = d.standard
		p.anatomy = d.anatomy
		p.motion = d.motion
		p.mesh = d.mesh
		p.static_mesh = d.static_mesh
		p.blend = d.blend
		p.render = d.render
		p.azimuth = d.azimuth
		p.elevation = d.elevation
		p.size = d.size > 0 ? d.size : 512
		p.samples = d.samples > 0 ? d.samples : 32
		// Hosted inference is strictly opt-in; never enable automatically.
		p.hosted = false
		p.started = true
	}
	p.open = true
	for &rig in app.retarget.rigs {
		rig.playing = false
	}
	focus_on(clay.ID("actionmesh-input"))
	ui.again = true
}

actionmesh_reset :: proc() {
	job_drop(&actionmesh_panel.job)
	actionmesh_panel = {}
}

actionmesh_close :: proc() {
	actionmesh_panel.open = false
	ui.again = true
}

actionmesh_dialog_answer :: proc(purpose: Dialog, path: string) {
	p := &actionmesh_panel
	if path == "" || !p.open || actionmesh_busy() {
		return
	}
	#partial switch purpose {
	case .Actionmesh_Input:
		actionmesh_set_input(path)
	case .Actionmesh_Asset:
		field_set(&p.asset, path)
	case .Actionmesh_Output:
		field_set(&p.output, path)
		p.output_edited = true
	case .Actionmesh_Models:
		field_set(&p.models, path)
	case .Actionmesh_Repo:
		field_set(&p.repo, path)
	case .Actionmesh_Python:
		field_set(&p.python, path)
	case .Actionmesh_Blender:
		field_set(&p.blender, path)
	}
	ui.again = true
}

@(private = "file")
actionmesh_is_video_ext :: proc(ext: string) -> bool {
	return strings.equal_fold(ext, ".mp4") ||
		strings.equal_fold(ext, ".mov") ||
		strings.equal_fold(ext, ".mkv") ||
		strings.equal_fold(ext, ".avi") ||
		strings.equal_fold(ext, ".webm") ||
		strings.equal_fold(ext, ".gif") ||
		strings.equal_fold(ext, ".m4v")
}

@(private = "file")
actionmesh_set_input :: proc(path: string, update_field := true) {
	p := &actionmesh_panel
	trimmed := strings.trim_space(path)
	if update_field && trimmed != field_text(&p.input) {
		field_set(&p.input, trimmed)
	}
	if p.job != nil && job_done(p.job) {
		job_drop(&p.job)
		p.show_log = false
	}
	if trimmed != "" {
		if strings.equal_fold(filepath.ext(trimmed), ".glb") {
			p.hosted = false
			p.mode = .Extract
		} else {
			p.mode = .Generate
		}
		if !p.output_edited {
			field_set(&p.output, actionmesh_default_output(trimmed))
		}
	}
	ui.again = true
}

// Another project was opened in Toolgun.
actionmesh_follow :: proc() {
	p := &actionmesh_panel
	if input := strings.trim_space(field_text(&p.input)); input != "" && !p.output_edited {
		field_set(&p.output, actionmesh_default_output(input))
	}
}

// A new folder beside the input, or in the open project's models for one from
// outside it.
@(private = "file")
actionmesh_default_output :: proc(input: string) -> string {
	clean := strings.trim_right(strings.trim_space(input), "/\\")
	if clean == "" {
		return ""
	}
	dir := filepath.dir(clean)
	if project := project_directory(); project != "" && !usecases.project_assets_hold(app.services, project, clean) {
		dir = project_folder("models")
	}
	stem := ""
	if app.services.files.kind(clean) == .Directory {
		stem = filepath.base(clean)
	} else {
		stem = filepath.stem(clean)
	}
	if stem == "" || stem == "." || stem == "/" || stem == "\\" {
		stem = "actionmesh"
	}
	suffix := strings.equal_fold(filepath.ext(clean), ".glb") ? "_extract" : "_actionmesh"
	base := fmt.tprintf("%s%s", stem, suffix)
	for i := 1; i <= 1000; i += 1 {
		name := i == 1 ? base : fmt.tprintf("%s_%d", base, i)
		candidate := (dir == "" || dir == ".") ? name : ""
		if candidate == "" {
			candidate, _ = filepath.join({dir, name}, context.temp_allocator)
		}
		if _, exists := app.services.files.stat(candidate, context.temp_allocator); !exists {
			return candidate
		}
	}
	if dir == "" || dir == "." {
		return base
	}
	fallback, _ := filepath.join({dir, base}, context.temp_allocator)
	return fallback
}

@(private = "file")
actionmesh_request :: proc() -> usecases.Actionmesh_Request {
	p := &actionmesh_panel
	input := strings.trim_space(field_text(&p.input))
	is_glb := strings.equal_fold(filepath.ext(input), ".glb")
	extract := p.mode == .Extract || is_glb
	hosted := !extract && p.hosted
	morph := !extract && p.morph
	return {
		input       = input,
		asset       = extract ? "" : strings.trim_space(field_text(&p.asset)),
		output      = strings.trim_space(field_text(&p.output)),
		repo        = strings.trim_space(field_text(&p.repo)),
		models      = strings.trim_space(field_text(&p.models)),
		python      = strings.trim_space(field_text(&p.python)),
		blender     = strings.trim_space(field_text(&p.blender)),
		start       = (extract || hosted) ? 0 : p.start,
		stride      = extract ? 1 : (hosted ? clamp(p.stride, 1, 4) : p.stride),
		limit       = extract ? 0 : p.limit,
		seed        = extract ? 42 : p.seed,
		fps         = (extract || hosted) ? 0 : p.fps,
		low_vram    = !extract && !hosted && p.low_vram,
		save_frames = !extract && !hosted && p.save_frames,
		morph       = morph,
		standard    = p.standard,
		anatomy     = p.anatomy,
		motion      = (!morph || p.standard) && p.motion,
		mesh        = (!morph || p.standard) && p.mesh,
		static_mesh = p.static_mesh,
		blend       = p.blend,
		render      = p.render,
		azimuth     = p.azimuth,
		elevation   = p.elevation,
		size        = p.size,
		samples     = p.samples,
		hosted      = hosted,
	}
}

@(private = "file")
actionmesh_start :: proc(r: usecases.Actionmesh_Request) {
	p := &actionmesh_panel
	p.log_unpinned = false
	p.show_log = false
	job_drop(&p.job)
	job := job_new(.Actionmesh)
	job.actionmesh = r
	job.actionmesh.input = job_text(job, r.input)
	job.actionmesh.asset = job_text(job, r.asset)
	job.actionmesh.output = job_text(job, r.output)
	job.actionmesh.repo = job_text(job, r.repo)
	job.actionmesh.models = job_text(job, r.models)
	job.actionmesh.python = job_text(job, r.python)
	job.actionmesh.blender = job_text(job, r.blender)
	p.job, p.noted = job_go(job), false
}

@(private = "file")
actionmesh_take_drops :: proc() {
	p := &actionmesh_panel
	if actionmesh_busy() || ui.dropped == "" && len(ui.drops) == 0 {
		return
	}
	path := ui.dropped != "" ? ui.dropped : ui.drops[0]
	clear(&ui.drops)
	ui.dropped = ""
	if path == "" {
		return
	}
	ext := filepath.ext(path)
	is_dir := app.services.files.kind(path) == .Directory
	switch {
	case clay.PointerOver(clay.ID("actionmesh-asset-row")) && (strings.equal_fold(ext, ".glb") || strings.equal_fold(ext, ".obj")):
		field_set(&p.asset, path)
	case clay.PointerOver(clay.ID("actionmesh-output-row")) && is_dir:
		field_set(&p.output, path)
		p.output_edited = true
	case clay.PointerOver(clay.ID("actionmesh-repo-row")) && is_dir:
		field_set(&p.repo, path)
	case strings.equal_fold(ext, ".obj"):
		field_set(&p.asset, path)
	case:
		actionmesh_set_input(path)
	}
	ui.again = true
}

@(private = "file")
actionmesh_int_scrub :: proc(id, caption: string, value: ^int, step, lo, hi: int) -> bool {
	v := f32(value^)
	if scrub(id, caption, &v, f32(step), f32(lo), f32(hi)) {
		value^ = clamp(int(math.round(v)), lo, hi)
		return true
	}
	return false
}

@(private = "file")
actionmesh_log_view :: proc(job: ^Job, name: string, unpinned: ^bool) {
	if job == nil {
		return
	}
	t := ui.theme
	id := clay.ID(name)
	if data := clay.GetScrollContainerData(id); data.found {
		bottom := -max(0, data.contentDimensions.height - data.scrollContainerDimensions.height)
		switch {
		case ui.wheel.y > 0 && hovered(id):
			unpinned^ = true
		case data.scrollPosition.y <= bottom + px(2):
			unpinned^ = false
		}
		if !unpinned^ {
			data.scrollPosition.y = bottom
		}
	}
	room := max(px(200), element_width(id) - 2 * px(SPACE_2))
	if clay.UI(id)({
		layout = {sizing = {grow(), fixed(min(f32(CONSOLE_HEIGHT), ui.height / ui.scale * 0.28))}, padding = pad(SPACE_2, SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = clay.BorderOutside(1)},
		clip = {vertical = true, horizontal = true, childOffset = clay.GetScrollOffset()},
	}) {
		sync.mutex_lock(&job.log_lock)
		defer sync.mutex_unlock(&job.log_lock)
		lines := job.log[max(0, len(job.log) - CONSOLE_LINES):]
		if len(lines) == 0 {
			label("Waiting for output…", t.text_muted, SIZE_SMALL, .Mono, .None)
			return
		}
		for line in lines {
			text := fmt.tprintf("%s  %s", line.clock, line.text)
			label(break_long_words(text, .Mono, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL, .Mono)
		}
	}
}

actionmesh_frame :: proc() {
	p := &actionmesh_panel
	if !p.open {
		return
	}
	actionmesh_take_drops()
	if job_done(p.job) && !p.noted {
		p.noted = true
		if r := p.job.actionmesh; p.job.ok && !r.install && (r.standard || r.mesh) {
			project_model_wrote(fmt.tprintf("%s/%s", r.output, r.standard ? "standard.fbx" : "mesh.fbx"), bones = true)
		}
	}
	t := ui.theme
	running := actionmesh_busy()
	width := min(f32(520), workspace_width())
	room := px(width - 2 * SPACE_3)
	if clay.UI(clay.ID("actionmesh-overlay"))({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Right}},
		floating = {attachTo = .Root, zIndex = 50},
	}) {
		if clay.UI(clay.ID("actionmesh-panel"))({
			layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			backgroundColor = t.background,
			border = {color = t.window_border, width = {left = 1}},
		}) {
			if row() {
				heading("ActionMeshV2")
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if link("actionmesh-web-demo", "Open web demo", size = SIZE_SMALL) {
					open_url(ACTIONMESH_DEMO_URL)
				}
				if link("actionmesh-setup-guide", "Setup guide", size = SIZE_SMALL) {
					open_url(ACTIONMESH_REPO_URL)
				}
			}
			if clay.UI(clay.ID("actionmesh-body"))({
				layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				if banner(.Warning) {
					glyph(.Warning, SIZE_SMALL)
					banner_body("actionmesh-license", "Meta licenses ActionMeshV2 and its generated outputs for noncommercial research only.")
				}
				if running {
					actionmesh_running_view()
				} else {
					actionmesh_outcome_view()
					if p.open {
						actionmesh_controls(room)
					}
				}
			}
			divider()
			actionmesh_footer(running, room)
		}
	}
}

@(private = "file")
actionmesh_running_view :: proc() {
	p := &actionmesh_panel
	job := p.job
	status := "Generating 4D animation with ActionMeshV2…"
	if job.actionmesh.install {
		status = "Downloading and verifying model weights…"
	} else if p.mode == .Extract || strings.equal_fold(filepath.ext(job.actionmesh.input), ".glb") {
		status = "Extracting from the animated GLB…"
	} else if job.actionmesh.hosted {
		status = "Uploading and generating on Meta’s Hugging Face Space…"
	}
	body(status)
	progress_bar(-1)
	if row() {
		label("Output log", ui.theme.text_muted, SIZE_SMALL, .Semibold, .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("actionmesh-copy-log", "Copy log", size = SIZE_SMALL) {
			copy_text(log_text(job))
		}
	}
	actionmesh_log_view(job, "actionmesh-log", &p.log_unpinned)
}

@(private = "file")
actionmesh_outcome_view :: proc() {
	p := &actionmesh_panel
	job := p.job
	if job == nil || !job_done(job) {
		return
	}
	if !job.ok {
		if banner(.Error) {
			glyph(.Error)
			banner_body("actionmesh-error", job.error)
		}
		if row() {
			if link("actionmesh-toggle-log", p.show_log ? "Hide log" : "Show log", size = SIZE_SMALL) {
				p.show_log = !p.show_log
			}
			if link("actionmesh-copy-log", "Copy log", size = SIZE_SMALL) {
				copy_text(log_text(job))
			}
		}
		if p.show_log {
			actionmesh_log_view(job, "actionmesh-log", &p.log_unpinned)
		}
		return
	}
	r := job.actionmesh
	if r.install {
		label("ActionMeshV2 model files verified", ui.theme.success)
		muted(r.models, SIZE_SMALL)
		return
	}
	preview: string
	if r.standard {
		preview, _ = filepath.join({r.output, "standard.fbx"}, context.temp_allocator)
	} else {
		preview = usecases.actionmesh_result(r)
	}
	if banner(.Success) {
		glyph(.Success)
		banner_body("actionmesh-success", fmt.tprintf("Finished %s", filepath.base(preview)))
	}
	if r.standard {
		for i := len(job.log) - 1; i >= 0; i -= 1 {
			if strings.has_prefix(job.log[i].text, "Standard rig:") {
				body(job.log[i].text)
				break
			}
		}
	}
	if row() {
		if button("actionmesh-open-folder", show_in_file_manager_label()) {
			open_path(r.output)
		}
		if r.standard || !r.morph && (r.motion || r.mesh || !strings.equal_fold(filepath.ext(r.input), ".glb")) {
			if button("actionmesh-open-retargeter", "Preview in Retargeter", .Primary) {
				retarget_open_source(preview)
				app.retarget.camera.show_mesh = true
				app.retarget.camera.show_bones = r.standard
				app.retarget.side = .Source
				stock_picker.open = false
				actionmesh_close()
				app.retarget.tab = .Files
				return
			}
		}
	}
	outputs := make([dynamic]string, 0, 7, context.temp_allocator)
	if !strings.equal_fold(filepath.ext(r.input), ".glb") {
		append(&outputs, "animated.glb")
	}
	if r.standard {
		append(&outputs, "standard.fbx")
	}
	if r.motion {
		append(&outputs, "animation.fbx")
	}
	if r.mesh {
		append(&outputs, "mesh.fbx")
	}
	if r.static_mesh {
		append(&outputs, "static.fbx")
	}
	if r.blend {
		append(&outputs, "animated.blend")
	}
	if r.render {
		append(&outputs, "render.mp4")
	}
	if len(outputs) > 0 {
		muted(fmt.tprintf("Outputs in %s: %s", r.output, strings.join(outputs[:], ", ", context.temp_allocator)), SIZE_SMALL)
	}
	if r.morph && !r.standard {
		muted("Morph target GLB uses vertex animation (no skeleton for Retargeter).", SIZE_SMALL)
	}
	if row() {
		if link("actionmesh-toggle-log", p.show_log ? "Hide log" : "Show log", size = SIZE_SMALL) {
			p.show_log = !p.show_log
		}
		if link("actionmesh-copy-log", "Copy log", size = SIZE_SMALL) {
			copy_text(log_text(job))
		}
	}
	if p.show_log {
		actionmesh_log_view(job, "actionmesh-log", &p.log_unpinned)
	}
}

@(private = "file")
actionmesh_controls :: proc(room: f32) {
	p := &actionmesh_panel
	t := ui.theme
	mode := int(p.mode)
	if segmented("actionmesh-mode", {"Video / Frames → 4D", "Extract from .glb"}, &mode) {
		p.mode = Actionmesh_Mode(mode)
		field_set(&p.input, "")
		if !p.output_edited {field_set(&p.output, "")}
		p.hosted = false
	}
	if p.mode == .Generate {
		if row() {
			if checkbox("actionmesh-hosted", &p.hosted) && p.hosted {
				p.stride = clamp(p.stride, 1, 4)
				if p.limit > 301 {
					p.limit = 301
				}
			}
			body("Upload to Meta’s Hugging Face Space")
		}
		if p.hosted {
			muted("Sends video and optional mesh to facebook/ActionMeshV2. Requires pip install gradio_client.", SIZE_SMALL)
		} else {
			muted("Local: ActionMeshV2 Python environment with CUDA or experimental AMD ROCm. On macOS, use the hosted Space or drop a GLB.", SIZE_SMALL)
			if button("actionmesh-install", "Download / verify models · 19.86 GB", enabled = field_text(&p.python) != "" && field_text(&p.models) != "") {
				actionmesh_start({install = true, python = field_text(&p.python), models = field_text(&p.models)})
			}
		}
	} else {
		muted("Drop a GLB ActionMeshV2 made, skinned or with morph targets. FBX export runs locally without Blender, Python or CUDA.", SIZE_SMALL)
	}

	divider()
	if p.mode == .Generate {
		section_label("Input video or frames folder")
		if clay.UI(clay.ID("actionmesh-input-row"))({layout = {sizing = {grow(), fit()}, childGap = pxu(GAP), childAlignment = {y = .Center}}}) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				changed := field("actionmesh-input", &p.input, "Drop video, frames folder, or animated.glb", path = true)
				path := strings.trim_space(field_text(&p.input))
				complete := path != "" && (strings.equal_fold(filepath.ext(path), ".glb") || actionmesh_is_video_ext(filepath.ext(path)) || app.services.files.kind(path) == .Directory)
				enter := ui.focus == clay.ID("actionmesh-input").id && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER))
				if changed && complete || enter {
					actionmesh_set_input(path, update_field = false)
				}
			}
			if button("actionmesh-input-file", "File…") {
				dialog_open_file(.Actionmesh_Input)
			}
			if button("actionmesh-input-folder", "Folder…") {
				dialog_open_folder(.Actionmesh_Input, field_text(&p.input))
			}
		}
		if row() {
			label("Optional posed mesh (.glb / .obj)", t.text_muted, SIZE_SMALL, .Semibold, .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if field_text(&p.asset) != "" && link("actionmesh-asset-clear", "Clear", size = SIZE_SMALL) {
				field_set(&p.asset, "")
			}
		}
		if clay.UI(clay.ID("actionmesh-asset-row"))({layout = {sizing = {grow(), fit()}, childGap = pxu(GAP), childAlignment = {y = .Center}}}) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				_ = field("actionmesh-asset", &p.asset, "Generated from first frame if blank (Y-up)", path = true)
			}
			if button("actionmesh-asset-browse", "Browse…") {
				dialog_open_file(.Actionmesh_Asset)
			}
		}
	} else {
		section_label("Animated GLB")
		if clay.UI(clay.ID("actionmesh-input-row"))({layout = {sizing = {grow(), fit()}, childGap = pxu(GAP), childAlignment = {y = .Center}}}) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				changed := field("actionmesh-input", &p.input, "Drop animated.glb or browse", path = true)
				path := strings.trim_space(field_text(&p.input))
				complete := path != "" && (strings.equal_fold(filepath.ext(path), ".glb") || actionmesh_is_video_ext(filepath.ext(path)) || app.services.files.kind(path) == .Directory)
				enter := ui.focus == clay.ID("actionmesh-input").id && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER))
				if changed && complete || enter {
					actionmesh_set_input(path, update_field = false)
				}
			}
			if button("actionmesh-input-file", "Browse…") {
				dialog_open_file(.Actionmesh_Input)
			}
		}
	}

	if row() {
		label("Output folder", t.text_muted, SIZE_SMALL, .Semibold, .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if p.output_edited && strings.trim_space(field_text(&p.input)) != "" && link("actionmesh-output-auto", "Auto", size = SIZE_SMALL) {
			p.output_edited = false
			field_set(&p.output, actionmesh_default_output(field_text(&p.input)))
		}
	}
	if clay.UI(clay.ID("actionmesh-output-row"))({layout = {sizing = {grow(), fit()}, childGap = pxu(GAP), childAlignment = {y = .Center}}}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			if field("actionmesh-output", &p.output, "Output folder (no overwrites)", path = true) {
				p.output_edited = true
			}
		}
		if button("actionmesh-output-browse", "Browse…") {
			dialog_open_folder(.Actionmesh_Output, field_text(&p.output))
		}
	}

	if p.mode == .Generate {
		divider()
		section_label("Generation")
		format := p.morph ? 1 : 0
		if segmented("actionmesh-format", {"Skinned (bones)", "Morph targets"}, &format) {
			p.morph = format == 1
		}
		muted(p.morph ? "The GLB keeps exact vertex motion. Use Convert to Standard Rig for skeletal FBXs." : "The GLB approximates vertex motion with joints specific to this mesh, not anatomical bones.", SIZE_SMALL)
		if p.hosted {
			if row() {
				_ = actionmesh_int_scrub("actionmesh-stride", "Stride", &p.stride, 1, 1, 4)
				_ = actionmesh_int_scrub("actionmesh-limit", "Max frames", &p.limit, 1, 0, 301)
			}
			_ = actionmesh_int_scrub("actionmesh-seed", "Seed", &p.seed, 1, 0, 999999)
			muted("Hosted Space supports stride 1–4 and max frames 0 (up to 301) or 16–301.", SIZE_SMALL)
		} else {
			if row() {
				_ = actionmesh_int_scrub("actionmesh-start", "Start frame", &p.start, 1, 0, 100000)
				_ = actionmesh_int_scrub("actionmesh-stride", "Stride", &p.stride, 1, 1, 30)
			}
			if row() {
				_ = actionmesh_int_scrub("actionmesh-limit", "Max frames (0 = all)", &p.limit, 1, 0, 10000)
				_ = actionmesh_int_scrub("actionmesh-seed", "Seed", &p.seed, 1, 0, 999999)
			}
			_ = scrub("actionmesh-fps", "FPS override (0 = auto)", &p.fps, 1, 0, 240)
			if row() {
				_ = checkbox("actionmesh-low-vram", &p.low_vram)
				body("Low VRAM (offload models to CPU between steps)")
			}
			if row() {
				_ = checkbox("actionmesh-save-frames", &p.save_frames)
				body("Save per-frame meshes (frames/)")
			}
		}
	}

	divider()
	section_label("Native FBX exports")
	if row() {
		_ = checkbox("actionmesh-standard", &p.standard)
		body("Convert to Standard Rig")
	}
	if p.standard {
		muted("standard.fbx combines mesh and motion on named bones. Separate FBXs use the same fit. Auto detects creatures. For people, choose Humanoid (requires s&box).", SIZE_SMALL)
		section_label("Anatomy")
		@(static) groups := [2][5]domain.Creature_Kind{
			{.Auto, .None, .Quadruped, .Winged_Humanoid, .Bird},
			{.Dragon, .Spider, .Insect, .Snake, .Generic},
		}
		for group, i in groups {
			choices: [len(group)]string
			selected := -1
			for kind, j in group {
				choices[j] = domain.CREATURE_NAMES[kind]
				if kind == p.anatomy {selected = j}
			}
			if segmented(i == 0 ? "actionmesh-anatomy" : "actionmesh-anatomy-more", choices[:], &selected) {
				p.anatomy = group[selected]
			}
		}
	}
	skinned_allowed := p.standard || p.mode == .Extract || !p.morph
	motion_val := skinned_allowed && p.motion
	if row() {
		if checkbox("actionmesh-motion", &motion_val, enabled = skinned_allowed) {
			p.motion = motion_val
		}
		label("Animation FBX (animation.fbx)", skinned_allowed ? t.text : t.text_muted)
	}
	mesh_val := skinned_allowed && p.mesh
	if row() {
		if checkbox("actionmesh-mesh", &mesh_val, enabled = skinned_allowed) {
			p.mesh = mesh_val
		}
		label("Skinned mesh FBX (mesh.fbx)", skinned_allowed ? t.text : t.text_muted)
	}
	if row() {
		_ = checkbox("actionmesh-static", &p.static_mesh)
		body("Static mesh FBX (static.fbx)")
	}
	divider()
	section_label("Optional Blender outputs")
	if row() {
		_ = checkbox("actionmesh-blend", &p.blend)
		body("Blender scene (animated.blend)")
	}
	if row() {
		_ = checkbox("actionmesh-render", &p.render)
		body("Render animation MP4 (render.mp4)")
	}
	if p.render {
		muted("Uses upstream repo/rendering/render_mesh_blender.py (requires repo checkout and Blender).", SIZE_SMALL)
		if row() {
			_ = scrub("actionmesh-azimuth", "Azimuth (°)", &p.azimuth, 5, -180, 180)
			_ = scrub("actionmesh-elevation", "Elevation (°)", &p.elevation, 5, -89, 89)
		}
		if row() {
			_ = actionmesh_int_scrub("actionmesh-size", "Size (px)", &p.size, 64, 128, 2048)
			_ = actionmesh_int_scrub("actionmesh-samples", "Samples", &p.samples, 4, 1, 256)
		}
	}

	divider()
	if (p.mode == .Generate || p.blend || p.render) && disclosure("actionmesh-setup", "Tools & environment", &p.setup_closed) {
		needs_repo := (p.mode == .Generate && !p.hosted) || p.render
		needs_python := p.mode == .Generate
		needs_blender := p.blend || p.render
		if needs_repo {
			label(p.render && (p.mode == .Extract || p.hosted) ? "ActionMeshV2 repo (for Render MP4)" : "ActionMeshV2 repo folder (ACTIONMESHV2_DIR)", t.text_muted, SIZE_SMALL, .Semibold, .None)
			if clay.UI(clay.ID("actionmesh-repo-row"))({layout = {sizing = {grow(), fit()}, childGap = pxu(GAP), childAlignment = {y = .Center}}}) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					_ = field("actionmesh-repo", &p.repo, "Path to ActionMeshV2 checkout", path = true)
				}
				if button("actionmesh-repo-browse", "Browse…") {
					dialog_open_folder(.Actionmesh_Repo, field_text(&p.repo))
				}
			}
		}
		if needs_python && !p.hosted {
			label("Model weights folder", t.text_muted, SIZE_SMALL, .Semibold, .None)
			if row() {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					_ = field("actionmesh-models", &p.models, "Local model weights", path = true)
				}
				if button("actionmesh-models-browse", "Browse…") {
					dialog_open_folder(.Actionmesh_Models, field_text(&p.models))
				}
			}
		}
		if needs_python {
			label(p.hosted ? "Python executable (gradio_client)" : "Python executable (ActionMeshV2 env)", t.text_muted, SIZE_SMALL, .Semibold, .None)
			if clay.UI(clay.ID("actionmesh-python-row"))({layout = {sizing = {grow(), fit()}, childGap = pxu(GAP), childAlignment = {y = .Center}}}) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					_ = field("actionmesh-python", &p.python, "python executable (TOOLGUN_PYTHON)", path = true)
				}
				if button("actionmesh-python-browse", "Browse…") {
					dialog_open_file(.Actionmesh_Python)
				}
			}
		}
		if needs_blender {
			label("Blender executable (.blend and MP4 only)", t.text_muted, SIZE_SMALL, .Semibold, .None)
			if clay.UI(clay.ID("actionmesh-blender-row"))({layout = {sizing = {grow(), fit()}, childGap = pxu(GAP), childAlignment = {y = .Center}}}) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					_ = field("actionmesh-blender", &p.blender, "blender executable (TOOLGUN_BLENDER)", path = true)
				}
				if button("actionmesh-blender-browse", "Browse…") {
					dialog_open_file(.Actionmesh_Blender)
				}
			}
		}
	}
}

@(private = "file")
actionmesh_footer :: proc(running: bool, room: f32) {
	p := &actionmesh_panel
	if running {
		if row() {
			if button("actionmesh-cancel", "Cancel", enabled = !usecases.progress_cancelled(&p.job.progress)) {
				usecases.progress_cancel(&p.job.progress)
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			muted(usecases.progress_cancelled(&p.job.progress) ? "Cancelling…" : "Running…", SIZE_SMALL)
		}
		return
	}
	r := actionmesh_request()
	re_run_auto := p.job != nil && job_done(p.job) && p.job.ok && !p.output_edited && r.output == p.job.actionmesh.output
	check_req := r
	if re_run_auto {
		check_req.output = actionmesh_default_output(r.input)
	}
	problem := usecases.actionmesh_problem(check_req)
	if problem != "" {
		muted(break_long_words(problem, .Regular, pxu(SIZE_SMALL), room), SIZE_SMALL)
	}
	if row() {
		if button("actionmesh-close", "Close") || ui.work.editing == 0 && key_pressed(sdl.K_ESCAPE) {
			actionmesh_close()
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		primary := p.mode == .Extract ? "Extract" : (p.hosted ? "Generate on Space" : "Generate")
		enabled := problem == ""
		if button("actionmesh-run", primary, .Primary, enabled = enabled) || enabled && key_pressed(sdl.K_RETURN, CTRL) {
			if re_run_auto {
				field_set(&p.output, check_req.output)
				r.output = check_req.output
			}
			actionmesh_start(r)
		}
	}
}
