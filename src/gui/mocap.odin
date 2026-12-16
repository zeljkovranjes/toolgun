package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"
import "../usecases"
import clay "../vendor/clay"

Mocap_Panel :: struct {
	open: bool,
	input, folder, name, models: Field,
	camera: int,
	start, end, smooth: f32,
	job: ^Job,
}

mocap_panel := Mocap_Panel{smooth = 0.8}

mocap_busy :: proc() -> bool {
	return mocap_panel.job != nil && !job_done(mocap_panel.job)
}

mocap_open :: proc() {
	p := &mocap_panel
	if field_text(&p.models) == "" {
		field_set(&p.models, usecases.mocap_models(app.services, context.temp_allocator))
	}
	p.open = true
	for &rig in app.retarget.rigs {
		rig.playing = false
	}
	ui.again = true
}

mocap_dialog_answer :: proc(purpose: Dialog, path: string) {
	p := &mocap_panel
	if path == "" || !p.open || mocap_busy() {
		return
	}
	#partial switch purpose {
	case .Mocap_Input:
		field_set(&p.input, path)
		field_set(&p.folder, filepath.dir(path))
		field_set(&p.name, fmt.tprintf("%s_capture", filepath.stem(path)))
		p.start, p.end = 0, 0
	case .Mocap_Folder:
		field_set(&p.folder, path)
	case .Mocap_Models:
		field_set(&p.models, path)
	}
	ui.again = true
}

@(private = "file")
mocap_start :: proc(r: usecases.Mocap_Request) {
	p := &mocap_panel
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
			_ = field(id, f, hint, path = true)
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
	running := mocap_busy()
	if ui.dropped != "" || len(ui.drops) != 0 {
		mocap_dialog_answer(.Mocap_Input, ui.dropped != "" ? ui.dropped : ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	if clay.UI(clay.ID("mocap-overlay"))({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Right}},
		floating = {attachTo = .Root, zIndex = 50},
	}) {
		if clay.UI(clay.ID("mocap-panel"))({
			layout = {sizing = {fixed(min(464, workspace_width())), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			backgroundColor = t.background,
			border = {color = t.window_border, width = {left = 1}},
		}) {
			heading("Third-person motion capture")
			if clay.UI(clay.ID("mocap-content"))({
				layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				if running {
					body(p.job.mocap.install ? "Installing models…" : "Processing motion…")
					progress_bar(-1)
					sync.mutex_lock(&p.job.log_lock)
					for line in p.job.log[max(0, len(p.job.log) - 8):] {
						label(break_long_words(line.text, .Mono, pxu(SIZE_SMALL), px(396)), t.text_muted, SIZE_SMALL, .Mono)
					}
					sync.mutex_unlock(&p.job.log_lock)
				} else {
					mocap_controls()
				}
			}
			divider()
			if row() {
				if running {
					if button("mocap-cancel", "Cancel", enabled = !usecases.progress_cancelled(&p.job.progress)) {
						usecases.progress_cancel(&p.job.progress)
					}
				} else {
					if button("mocap-close", "Close") || ui.work.editing == 0 && key_pressed(sdl.K_ESCAPE) {
						p.open = false
						ui.again = true
					}
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					if p.job != nil && job_done(p.job) && p.job.ok && !p.job.mocap.install {
						if button("mocap-preview", "Open in Retargeter", .Primary) {
							retarget_open_source(p.job.mocap.output)
							stock_picker.open, p.open = false, false
							app.retarget.tab = .Files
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
	if job := p.job; job != nil {
		if !job.ok {
			if banner(.Error) {
				body(break_long_words(job.error, .Regular, pxu(SIZE_BODY), px(388)))
			}
		} else if job.mocap.install {
			label("Models verified", ui.theme.success)
		} else {
			label(fmt.tprintf("Saved %s and editable motion", filepath.base(job.mocap.output)), ui.theme.success)
		}
	}
	section_label("Source")
	mocap_picker("mocap-input", &p.input, "Drop MP4, MOV or .hmotion", .Mocap_Input)
	if !strings.equal_fold(filepath.ext(field_text(&p.input)), ".hmotion") {
		muted("One person in full view. Video requires FFmpeg on PATH. Up to 1,800 frames per take.", SIZE_SMALL)
		section_label("Camera")
		_ = segmented("mocap-camera", {"Auto", "Stationary", "Moving", "Raw"}, &p.camera)
		notes := [?]string{
			"Follow tracked rotation when available, otherwise assume a still camera.",
			"Refine foot contacts for a fixed camera.",
			"Require a measured camera track for the world-space solve.",
			"Keep camera-relative motion without contact refinement.",
		}
		muted(notes[p.camera], SIZE_SMALL)
		section_label("Range in seconds · End 0 uses the rest of the video")
		if row() {
			_ = scrub("mocap-from", "Start", &p.start, 0.1, 0, 86400)
			_ = scrub("mocap-to", "End", &p.end, 0.1, 0, 86400)
		}
		divider()
		section_label("Local GVHMR models")
		mocap_picker("mocap-cache", &p.models, "Model directory", .Mocap_Models)
		muted("Research use only. Check the GVHMR and SMPL-X terms before downloading. Existing files are verified and reused.", SIZE_SMALL)
		if button("mocap-models", "Download / verify models · 5.7 GB", enabled = field_text(&p.models) != "") {
			mocap_start({install = true, models = field_text(&p.models)})
		}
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
mocap_export :: proc() {
	p := &mocap_panel
	name := strings.trim_space(field_text(&p.name))
	folder := field_text(&p.folder)
	out, _ := filepath.join({folder, fmt.tprintf("%s.fbx", strings.trim_suffix(name, ".fbx"))}, context.temp_allocator)
	r := usecases.Mocap_Request {
		input = field_text(&p.input), models = field_text(&p.models), output = out, smooth = p.smooth, camera = "auto",
	}
	if !strings.equal_fold(filepath.ext(r.input), ".hmotion") {
		r.start, r.end = p.start, p.end
		modes := [?]string{"auto", "still", "moving", "raw"}
		r.camera = modes[p.camera]
	}
	valid := name != "" && folder != "" && name == filepath.base(name) && usecases.mocap_problem(r) == ""
	if button("mocap-run", "Export capture", .Primary, enabled = valid && !mocap_busy()) {
		mocap_start(r)
	}
}
