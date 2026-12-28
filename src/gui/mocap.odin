package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"
import "../domain"
import "../usecases"
import clay "../vendor/clay"

Mocap_Panel :: struct {
	open: bool,
	input, folder, name, models: Field,
	// The folder and the name as Toolgun filled them in.
	folder_filled, name_filled: string,
	camera: int,
	smooth: f32,
	clip: Mocap_Clip,
	job: ^Job,
	sending: ^Job,
	// Whether the outcome of the last send was taken note of.
	send_noted: bool,
	send_error: string,
	cuda_probe: ^Job,
	cuda_later: bool,
	// Asks before a long clip, and whether it is the last time.
	long_ask, long_quiet: bool,
}

mocap_panel := Mocap_Panel{smooth = 0.8}

mocap_busy :: proc() -> bool {
	p := &mocap_panel
	return p.job != nil && !job_done(p.job) || p.sending != nil && !job_done(p.sending)
}

mocap_open :: proc() {
	p := &mocap_panel
	if field_text(&p.models) == "" {
		field_set(&p.models, usecases.mocap_models(app.services, context.temp_allocator))
	}
	p.open = true
	when (ODIN_OS == .Linux || ODIN_OS == .Windows) && ODIN_ARCH == .amd64 {
		if p.cuda_probe == nil {
			p.cuda_probe = job_go(job_new(.Mocap_Cuda_Status))
		}
	}
	if p.clip.job == nil && ui.dropped == "" && len(ui.drops) == 0 {
		mocap_preview_open(field_text(&p.input))
	}
	for &rig in app.retarget.rigs {
		rig.playing = false
	}
	ui.again = true
}

mocap_reset :: proc() {
	mocap_preview_drop()
	mocap_clear_send()
	job_drop(&mocap_panel.cuda_probe)
	job_drop(&mocap_panel.job)
	mocap_panel = {smooth = 0.8}
}

mocap_close :: proc() {
	mocap_preview_drop()
	mocap_panel.open = false
	ui.again = true
}

mocap_dialog_answer :: proc(purpose: Dialog, path: string) {
	p := &mocap_panel
	if path == "" || !p.open || mocap_busy() {
		return
	}
	#partial switch purpose {
	case .Mocap_Target:
		mocap_send(path)
	case .Mocap_Input:
		mocap_clear_send()
		if path != field_text(&p.input) {
			field_set(&p.input, path)
		}
		mocap_output_fill(path, anew = true)
		if p.job != nil && !p.job.mocap.install {
			job_drop(&p.job)
		}
		mocap_preview_open(path)
	case .Mocap_Folder:
		field_set(&p.folder, path)
	case .Mocap_Models:
		field_set(&p.models, path)
	}
	ui.again = true
}

// A capture goes beside its recording. One from outside the open project goes
// among the project's animations.
@(private = "file")
mocap_output_fill :: proc(input: string, anew := false) {
	p := &mocap_panel
	folder := filepath.dir(input)
	if project := project_directory(); project != "" && !usecases.project_assets_hold(app.services, project, input) {
		folder = project_folder("animations/captures")
	}
	if project_fill(&p.folder, &p.folder_filled, folder, anew) || anew {
		project_fill(&p.name, &p.name_filled, mocap_free_name(folder, fmt.tprintf("%s_capture", filepath.stem(input))), anew)
	}
}

// Another project was opened in Toolgun.
mocap_follow :: proc() {
	if input := field_text(&mocap_panel.input); input != "" {
		mocap_output_fill(input)
	}
}

// Reserve neither file here: the worker still refuses to replace either
// half of a capture if another export finishes after the picker opens.
@(private = "file")
mocap_free_name :: proc(folder, base: string) -> string {
	for i := 1; ; i += 1 {
		name := i == 1 ? base : fmt.tprintf("%s_%d", base, i)
		fbx, _ := filepath.join({folder, fmt.tprintf("%s.fbx", name)}, context.temp_allocator)
		if _, exists := app.services.files.stat(fbx, context.temp_allocator); exists {
			continue
		}
		editable, _ := filepath.join({folder, fmt.tprintf("%s.hmotion", name)}, context.temp_allocator)
		if _, exists := app.services.files.stat(editable, context.temp_allocator); !exists {
			return name
		}
	}
}

@(private = "file")
mocap_clear_send :: proc() {
	job_drop(&mocap_panel.sending)
	mocap_panel.send_error = ""
}

@(private = "file")
mocap_can_send :: proc() -> bool {
	job := mocap_panel.job
	return job != nil && job_done(job) && job.ok && !job.mocap.install
}

@(private = "file")
mocap_send :: proc(path: string) {
	p := &mocap_panel
	if !mocap_can_send() || mocap_busy() {
		return
	}
	mocap_clear_send()
	target := app.services.files.absolute_path(path, context.temp_allocator)
	root := usecases.rig_export_assets_root(app.services, filepath.dir(target), context.temp_allocator)
	rel, err := filepath.rel(root, target, context.temp_allocator)
	if root == "" || err != nil || strings.has_prefix(rel, "..") || !strings.equal_fold(filepath.ext(target), ".vmdl") {
		p.send_error = "Choose a .vmdl inside your project's Assets folder."
		return
	}
	p.clip.playing = false
	job := job_new(.Retarget_Convert)
	job.engine = app.engine
	job.path = job_text(job, p.job.mocap.output)
	job.folder = job_text(job, target)
	sources := make([]usecases.Batch_Source, 1, job_allocator(job))
	clips := make([]usecases.Append_Clip, 1, job_allocator(job))
	clips[0].as_name = filepath.stem(job.path)
	sources[0] = {path = job.path, clips = clips}
	job.batch_request = {
		sources = sources,
		// Keep the captured travel in the sequence. A custom player may have
		// no separate motion root for ModelDoc's ExtractMotion to operate on.
		convert = {append_to = job.folder, options = domain.DEFAULT_RETARGET_OPTIONS, finish = domain.DEFAULT_FINISH, no_motion_extraction = true},
	}
	p.sending, p.send_noted = job_go(job), false
}

@(private = "file")
mocap_start :: proc(r: usecases.Mocap_Request) {
	p := &mocap_panel
	p.clip.playing = false
	mocap_clear_send()
	job_drop(&p.job)
	job := job_new(.Mocap)
	job.mocap = r
	job.mocap.models = job_text(job, r.models)
	job.mocap.input = job_text(job, r.input)
	job.mocap.output = job_text(job, r.output)
	p.job = job_go(job)
}

@(private = "file")
mocap_picker :: proc(id: string, f: ^Field, hint: string, purpose: Dialog) {
	if row() {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			changed := field(id, f, hint, path = true)
			if purpose == .Mocap_Input {
				path := field_text(f)
				if changed {
					mocap_preview_drop()
					mocap_clear_send()
					if mocap_panel.job != nil && !mocap_panel.job.mocap.install {
						job_drop(&mocap_panel.job)
					}
				}
				ext := filepath.ext(path)
				complete := strings.equal_fold(ext, ".hmotion") || strings.equal_fold(ext, ".mp4") || strings.equal_fold(ext, ".mov")
				enter := ui.focus == clay.ID(id).id && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER))
				if path != "" && (changed && complete || enter && mocap_panel.clip.job == nil) {
					mocap_dialog_answer(.Mocap_Input, path)
				}
				if enter {
					focus_on(clay.ID("mocap-timeline"))
				}
			}
		}
		if button(fmt.tprintf("%s-picker", id), "Browse…") {
			if purpose == .Mocap_Input {
				dialog_open_file(purpose)
			} else {
				dialog_open_folder(purpose, field_text(f))
			}
		}
	}
}

mocap_frame :: proc() {
	p := &mocap_panel
	if !p.open {
		return
	}
	t := ui.theme
	if ui.dropped != "" || len(ui.drops) != 0 {
		path := ui.dropped != "" ? ui.dropped : ui.drops[0]
		if strings.equal_fold(filepath.ext(path), ".vmdl") {
			if mocap_can_send() {
				mocap_dialog_answer(.Mocap_Target, path)
			} else {
				p.send_error = "Export a capture before sending it to a model."
			}
		} else {
			mocap_dialog_answer(.Mocap_Input, path)
		}
		clear(&ui.drops)
		ui.dropped = ""
	}
	if job_done(p.sending) && !p.send_noted {
		p.send_noted = true
		if p.sending.ok {
			project_model_wrote(p.sending.written.vmdl, bones = true)
		}
	}
	running := mocap_busy()
	editing := field_text(&p.input) != "" && !running
	width := editing ? workspace_width() : min(464, workspace_width())
	if clay.UI(clay.ID("mocap-overlay"))({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Right}},
		floating = {attachTo = .Root, zIndex = 50},
	}) {
		if clay.UI(clay.ID("mocap-panel"))({
			layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			backgroundColor = t.background,
			border = {color = t.window_border, width = {left = 1}},
		}) {
			heading("Third-person motion capture")
			if running {
				if clay.UI(clay.ID("mocap-progress"))({
					layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
					clip = {vertical = true, childOffset = clay.GetScrollOffset()},
				}) {
					if p.sending != nil {
						body("Adding the clip to the model and checking playback…")
					} else {
						body(p.job.mocap.cuda ? "Setting up NVIDIA CUDA…" : p.job.mocap.install ? "Installing models…" : "Processing motion…")
						sync.mutex_lock(&p.job.log_lock)
						for line in p.job.log[max(0, len(p.job.log) - 8):] {
							label(break_long_words(line.text, .Mono, pxu(SIZE_SMALL), px(396)), t.text_muted, SIZE_SMALL, .Mono)
						}
						sync.mutex_unlock(&p.job.log_lock)
					}
					progress_bar(-1)
				}
			} else {
				mocap_picker("mocap-input", &p.input, "Drop MP4, MOV or .hmotion", .Mocap_Input)
				wide := editing && width >= 880 && ui.height >= px(480)
				if clay.UI()({layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_3)}}) {
					if wide {
						if clay.UI()({layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
							mocap_clip_panel()
						}
					}
					if clay.UI(clay.ID("mocap-content"))({
						layout = {sizing = {wide ? fixed(374) : grow(), grow()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
						clip = {vertical = true, childOffset = clay.GetScrollOffset()},
					}) {
						if editing && !wide {
							if clay.UI()({layout = {sizing = {grow(), fixed(414)}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
								mocap_clip_panel()
							}
						}
						mocap_controls()
					}
				}
				mocap_clip_input()
			}
			divider()
			if !running {
				mocap_long_warning()
			}
			if row() {
				if running {
					if p.sending == nil && button("mocap-cancel", "Cancel", enabled = !usecases.progress_cancelled(&p.job.progress)) {
						usecases.progress_cancel(&p.job.progress)
					}
				} else {
					if button("mocap-close", "Close") || ui.work.editing == 0 && key_pressed(sdl.K_ESCAPE) {
						mocap_close()
					}
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					if mocap_can_send() {
						if button("mocap-preview", "Open in Retargeter") {
							retarget_open_source(p.job.mocap.output)
							stock_picker.open = false
							mocap_close()
							app.retarget.tab = .Files
						}
						if button("mocap-movie", "Send to Movie Maker") {
							send_open_window()
							send_open_file(p.job.mocap.output)
						}
					}
					mocap_export()
				}
			}
		}
	}
	if !ui.down {
		ui.scrubbing = 0
	}
}

@(private = "file")
mocap_controls :: proc() {
	p := &mocap_panel
	if p.send_error != "" {
		if banner(.Error) {
			banner_body("mocap-target-error", p.send_error)
		}
	}
	if job := p.job; job != nil {
		if !job.ok {
			if banner(.Error) {
				banner_body("mocap-export-error", job.error)
			}
		} else if job.mocap.cuda {
			p.cuda_probe.on = true
		} else if job.mocap.install {
			label(job.mocap.prepared_weights ? "Prepared weights verified" : "Body and finger models verified", ui.theme.success)
		} else {
			label(fmt.tprintf("Saved %s and editable motion", filepath.base(job.mocap.output)), ui.theme.success)
			if row() {
				if button("mocap-folder-open", show_in_file_manager_label()) {
					open_path(filepath.dir(job.mocap.output))
				}
				if button("mocap-send", "Send to VMDL…", .Primary) {
					dialog_open_file(.Mocap_Target)
				}
				if model := model_list_menu(.Retarget_Model, "mocap-models", "In this project", 128); model != nil {
					mocap_dialog_answer(.Mocap_Target, model.path)
				}
			}
			muted("Choose or drop a project VMDL. Toolgun backs it up and adds the exported clip.", SIZE_SMALL)
			if send := p.sending; send != nil && job_done(send) {
				if !send.ok {
					if banner(.Error) {
						banner_body("mocap-send-error", send.error)
					}
				} else if len(send.check.checked) != 1 || !send.check.checked[0].found || send.check.checked[0].frames <= 0 || send.check.checked[0].error != "" {
					if banner(.Error) {
						banner_body("mocap-readback-error", "The model was written but the clip could not be read back. Check it in ModelDoc.")
					}
				} else {
					clip := send.check.checked[0]
					label(fmt.tprintf("%s · %s · %d frames", filepath.base(send.written.vmdl), clip.name, clip.frames), ui.theme.success)
					if button("mocap-play-sent", "Play on model") {
						retarget_open_source(send.written.vmdl)
						app.retarget.rigs[.Source].play_on_open = strings.clone(clip.name, windows[.Retarget].ctx.allocator)
						app.retarget.tab = .Files
						stock_picker.open, app.retarget.duo.on = false, false
						mocap_close()
					}
				}
			}
		}
	}
	if !strings.equal_fold(filepath.ext(field_text(&p.input)), ".hmotion") {
		muted("One person in full view. Missing FFmpeg installs automatically on first video use (up to 30 MB).", SIZE_SMALL)
		section_label("Camera")
		_ = segmented("mocap-camera", {"Auto", "Stationary", "Moving", "Raw"}, &p.camera)
		notes := [?]string{
			"Follow tracked rotation when available, otherwise assume a still camera.",
			"Refine foot contacts for a fixed camera.",
			"Require a measured camera track for the world-space solve.",
			"Keep camera-relative motion without contact refinement.",
		}
		muted(notes[p.camera], SIZE_SMALL)
		divider()
		if probe := p.cuda_probe; job_done(probe) && probe.ok {
			if probe.on {
				label(ODIN_OS == .Windows ? "CUDA installed · automatic GPU selection" : "NVIDIA CUDA ready", ui.theme.success)
			} else if !p.cuda_later {
				section_label("NVIDIA GPU detected")
				when ODIN_OS == .Windows {
					body("Compare CUDA with DirectML?")
					muted("Download 2.03 GB for this user. On first capture, Toolgun tests both and keeps DirectML unless CUDA wins. No driver changes.", SIZE_SMALL)
				} else {
					body("Enable CUDA for faster capture?")
					muted("Download 1.7 GB of NVIDIA libraries for this user. No driver changes. You can also capture without CUDA.", SIZE_SMALL)
				}
				if row() {
					if button("mocap-cuda", "Download CUDA", .Primary) {
						mocap_start({install = true, cuda = true})
					}
					if button("mocap-skip-cuda", "Not now") {
						p.cuda_later = true
					}
				}
				divider()
			} else if button("mocap-cuda-review", "Review NVIDIA CUDA setup…") {
				p.cuda_later = false
			}
		}
		section_label("Body and finger models")
		mocap_picker("mocap-cache", &p.models, "Model directory", .Mocap_Models)
		muted("Research use only (GVHMR, SMPL-X and WiLoR). Existing files are reused. Finger tracking adds 2.6 GB to older installs.", SIZE_SMALL)
		if button("mocap-models", "Download / verify models · 8.25 GB", enabled = field_text(&p.models) != "") {
			mocap_start({install = true, models = field_text(&p.models)})
		}
		if button("mocap-weights", "Download / verify prepared weights", enabled = field_text(&p.models) != "") {
			mocap_start({install = true, prepared_weights = true, models = field_text(&p.models)})
		}
		muted("Optional · 34 MB, or 1.3 GB with Radeon OpenCL. Requires the original models.", SIZE_SMALL)
	} else {
		muted("Reprocess a saved capture locally. No video or model download required.", SIZE_SMALL)
	}
	divider()
	section_label("Motion cleanup")
	_ = scrub("mocap-smooth", "Stabilization", &p.smooth, 0.01, 0, 1)
	muted("0 keeps the original. Higher values filter jitter and repair short tracking glitches.", SIZE_SMALL)
	section_label("Output · FBX and .hmotion")
	mocap_picker("mocap-folder", &p.folder, "Output directory", .Mocap_Folder)
	_ = field("mocap-name", &p.name, "New capture name")
}

@(private = "file")
mocap_request :: proc() -> usecases.Mocap_Request {
	p := &mocap_panel
	name := strings.trim_space(field_text(&p.name))
	folder := field_text(&p.folder)
	out, _ := filepath.join({folder, fmt.tprintf("%s.fbx", strings.trim_suffix(name, ".fbx"))}, context.temp_allocator)
	r := usecases.Mocap_Request {
		input = field_text(&p.input), models = field_text(&p.models), output = out, smooth = p.smooth, camera = "auto",
		first = p.clip.first, after = p.clip.after,
	}
	if !strings.equal_fold(filepath.ext(r.input), ".hmotion") {
		modes := [?]string{"auto", "still", "moving", "raw"}
		r.camera = modes[p.camera]
	}
	return r
}

@(private = "file")
mocap_export :: proc() {
	p := &mocap_panel
	r := mocap_request()
	name, folder := strings.trim_space(field_text(&p.name)), field_text(&p.folder)
	valid := p.clip.after > 0 && p.clip.shown >= 0 && p.clip.error == "" &&
	         name != "" && folder != "" && name == filepath.base(name) && usecases.mocap_problem(r) == ""
	if p.long_ask {
		if !valid || !mocap_long(r.input) {
			p.long_ask = false
			ui.again = true
		}
		return
	}
	if button("mocap-run", "Export FBX", .Primary, enabled = valid && !mocap_busy()) {
		if mocap_long(r.input) && gui_setting(MOCAP_LONG_SETTING) != "off" {
			p.long_ask, p.long_quiet = true, false
			ui.again = true
			return
		}
		mocap_export_go(r)
	}
}

// Whether a video's take is longer than what is captured without asking. A
// saved capture is only cleaned up again, which is quick.
@(private = "file")
mocap_long :: proc(input: string) -> bool {
	c := &mocap_panel.clip
	return c.after > 0 && !strings.equal_fold(filepath.ext(input), ".hmotion") && c.times[c.after] - c.times[c.first] > MOCAP_LONG + .05
}

// The question before a long clip, above the buttons.
@(private = "file")
mocap_long_warning :: proc() {
	p := &mocap_panel
	c := &p.clip
	if !p.long_ask || c.after <= 0 {
		return
	}
	if banner(.Warning) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
			banner_body("mocap-long", fmt.tprintf("This clip is %s long. Capturing it takes much longer than a short clip and needs more memory and disk space. You can cancel at any time: what is done is kept for the next try.", mocap_length(c.times[c.after] - c.times[c.first])))
			if row() {
				_ = checkbox("mocap-long-quiet", &p.long_quiet)
				label("Do not show again", ui.theme.text, SIZE_SMALL)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if button("mocap-long-back", "Back") {
					p.long_ask = false
				}
				if button("mocap-long-go", "Capture", .Primary) {
					p.long_ask = false
					if p.long_quiet {
						gui_set(MOCAP_LONG_SETTING, "off")
					}
					mocap_export_go(mocap_request())
				}
			}
		}
	}
}

@(private = "file")
mocap_export_go :: proc(request: usecases.Mocap_Request) {
	p := &mocap_panel
	r := request
	folder := field_text(&p.folder)
	if mocap_can_send() && p.job.mocap.output == r.output {
		base := fmt.tprintf("%s_capture", filepath.stem(r.input))
		next := mocap_free_name(folder, base)
		field_set(&p.name, next)
		r.output, _ = filepath.join({folder, fmt.tprintf("%s.fbx", next)}, context.temp_allocator)
	}
	mocap_start(r)
}
