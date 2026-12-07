package main

import "core:fmt"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// What the update window is doing.
Update_Mode :: enum {
	Update,
	Switch_Branch,
	Sync_Editor,
}

// The update window over the current screen: which installs to update, switch
// branch on, or sync sbox-editor for, then how each goes with a live console.
Update_Modal :: struct {
	open:          bool,
	mode:          Update_Mode,
	// For Switch_Branch and Sync_Editor: the install path and target branch.
	focus_path:    string,
	branch_name:   string,
	restart_steam: bool,
	// How each install found can be updated, and which are ticked.
	targets_job:   ^Job,
	chosen:        [dynamic]bool,
	running:       ^Job,
	console:       bool,
	// The console stays on its newest line until it is scrolled up, and again
	// once it is scrolled back down.
	unpinned:      bool,
	// The report and lookup are read again once an update ends.
	refreshed:     bool,
}

// How many of the newest console lines the window draws; Copy log copies all.
CONSOLE_LINES :: 200
CONSOLE_HEIGHT :: 220
UPDATE_WIDTH :: 680

update_open :: proc() {
	update_open_mode(.Update, "", "")
}

update_open_branch :: proc(engine_path: string, branch: string) {
	update_open_mode(.Switch_Branch, engine_path, branch)
}

update_open_editor :: proc(engine_path: string) {
	update_open_mode(.Sync_Editor, engine_path, "")
}

@(private = "file")
update_open_mode :: proc(mode: Update_Mode, engine_path: string, branch: string) {
	m := &app.update
	m.open = true
	ui.again = true
	if m.running != nil {
		// An update runs or has run: show it.
		return
	}
	m.mode = mode
	m.focus_path = engine_path != "" ? strings.clone(engine_path, ui.ctx.allocator) : ""
	m.branch_name = branch != "" ? strings.clone(branch, ui.ctx.allocator) : ""
	job_drop(&m.targets_job)
	clear(&m.chosen)
	m.targets_job = job_go(job_new(.Update_Targets))
}

update_poll :: proc() {
	m := &app.update
	if job_done(m.targets_job) && len(m.chosen) != len(m.targets_job.targets) {
		// Tick the focused install (branch/editor mode) or the install in use.
		clear(&m.chosen)
		m.restart_steam = m.targets_job.steam_running
		for target in m.targets_job.targets {
			picked := false
			if m.focus_path != "" {
				picked = target.engine.path == m.focus_path
			} else if engine, ok := app.engine.?; ok {
				picked = engine.path == target.engine.path
			}
			append(&m.chosen, picked && target.kind != .Copy)
		}
		if len(m.targets_job.targets) == 1 && m.targets_job.targets[0].kind != .Copy {
			m.chosen[0] = true
		}
		ui.again = true
	}
	if job_done(m.running) && !m.refreshed {
		// What is installed now: the lookup, branches and report read again.
		m.refreshed = true
		install_refresh()
		doctor_run()
		ui.again = true
	}
}

@(private = "file")
update_start :: proc(mode: Update_Mode) {
	m := &app.update
	m.mode = mode
	targets := m.targets_job.targets
	job := job_new(.Update)
	list := make([dynamic]usecases.Update_Target, job_allocator(job))
	for target, i in targets {
		if m.chosen[i] {
			append(&list, target)
		}
	}
	job.targets = list[:]
	job.update_mode = mode
	job.branch_name = job_text(job, m.branch_name)
	job.restart = m.restart_steam
	job.finished = make([]bool, len(list), job_allocator(job))
	job.errors = make([]string, len(list), job_allocator(job))
	job.log.allocator = job_allocator(job)
	m.refreshed = false
	m.running = job_go(job)
}

// The update job's thread: each target in turn, every line it says stamped
// with the local time and kept for the console.
update_run :: proc(job: ^Job) {
	log := job_log(job)
	for target, i in job.targets {
		sync.atomic_store(&job.current, i)
		job.update = {}
		ok: bool
		error: string
		switch job.update_mode {
		case .Update:
			ok, error = usecases.update_install_options(app.services, target, job.restart, log, &job.update)
		case .Switch_Branch:
			ok, error = usecases.switch_branch(app.services, target, job.branch_name, job.restart, log, &job.update)
		case .Sync_Editor:
			ok, error = usecases.sync_editor(app.services, target, job.restart, log, &job.update)
		}
		job.errors[i] = ok ? "" : job_text(job, error)
		sync.atomic_store(&job.finished[i], true)
		if usecases.progress_cancelled(&job.update.base) || usecases.progress_cancelled(&job.progress) {
			break
		}
		wake()
	}
}

// The window, drawn over everything when open.
update_modal :: proc() {
	m := &app.update
	if !m.open {
		return
	}
	t := ui.theme
	running := m.running != nil && !job_done(m.running)
	if key_pressed(sdl.K_ESCAPE) && !running {
		m.open = false
		ui.again = true
		return
	}
	if clay.UI(clay.ID("update-overlay"))({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
		floating = {attachTo = .Root, zIndex = 50},
		backgroundColor = {0, 0, 0, 110},
	}) {
		if clay.UI(clay.ID("update-card"))({
			layout = {sizing = {fixed(UPDATE_WIDTH), fit()}, padding = pad(SPACE_6, SPACE_6), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER * 2)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			heading_text := "Update s&box"
			switch m.mode {
			case .Update:
				heading_text = "Update s&box"
			case .Switch_Branch:
				heading_text = fmt.tprintf("Switch branch to %s", m.branch_name)
			case .Sync_Editor:
				heading_text = "Update sbox-editor"
			}
			title(heading_text)
			if m.running != nil {
				update_progress_view()
			} else {
				update_choice_view()
			}
		}
	}
}

// Which installs to update, switch branch on, or sync sbox-editor for.
@(private = "file")
update_choice_view :: proc() {
	m := &app.update
	t := ui.theme
	if !job_done(m.targets_job) || len(m.chosen) != len(m.targets_job.targets) {
		muted("Looking at the installs…")
		return
	}
	targets := m.targets_job.targets
	multi := m.mode == .Update && len(targets) > 1
	if multi {
		body(fmt.tprintf("toolgun found %d s&box installs. Tick the ones to update:", len(targets)))
	}
	has_steam := false
	for target, i in targets {
		if !multi {
			if m.focus_path != "" {
				if target.engine.path != m.focus_path {
					continue
				}
			} else if !m.chosen[i] {
				continue
			}
		}
		if m.chosen[i] && target.kind == .Steam {
			has_steam = true
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3), childAlignment = {y = .Top}}}) {
			updatable := target.kind != .Copy
			if multi {
				checkbox("update-choice", &m.chosen[i], updatable, u32(i))
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
				mono(target.engine.path)
				what := presenters.update_target_text(target)
				if !updatable {
					if m.mode == .Switch_Branch {
						what = "cannot switch branches: not a Steam install or a checkout"
					} else if m.mode == .Sync_Editor {
						what = "cannot update sbox-editor: not a Steam install or a checkout"
					}
				} else if m.mode == .Switch_Branch {
					cur := target.branch != "" ? target.branch : "public"
					what = fmt.tprintf("switch %s -> %s and sync sbox-editor", cur, m.branch_name)
				} else if m.mode == .Sync_Editor {
					what = target.editor_sync.summary
				} else if same := presenters.same_version_as(targets, i); same > 0 {
					what = fmt.tprintf("%s; same version as %s", what, targets[same - 1].engine.path)
				}
				label(fmt.tprintf("%s, %s: %s", presenters.version_text(target.engine), presenters.update_kind_text(target), what), updatable ? t.text_muted : t.disabled, SIZE_SMALL)
				if m.mode == .Update && updatable && target.editor_sync.summary != "" {
					label(fmt.tprintf("sbox-editor: %s (%s)", presenters.editor_sync_label(target.editor_sync.state), target.editor_sync.summary), t.text_muted, SIZE_SMALL)
				}
			}
		}
	}

	if has_steam {
		if row(SPACE_2) {
			checkbox("update-restart-steam", &m.restart_steam)
			steam_note := m.targets_job.steam_running ? "Restart Steam if running (Steam is running)" : "Restart Steam if running"
			body(steam_note)
		}
	}

	switch m.mode {
	case .Update:
		muted("Steam updates s&box and sbox-editor once they close; toolgun waits for that, asks Steam if it has not started, and shows every step. A checkout is pulled from GitHub and set up again.", SIZE_SMALL)
	case .Switch_Branch:
		muted("Switching a Steam branch updates the manifest and Steam user config, restarts Steam if needed, and validates s&box and sbox-editor. A git checkout switches cleanly, pulls, and runs Setup.", SIZE_SMALL)
	case .Sync_Editor:
		muted("Brings sbox-editor (2129370) and sbox-dev up to date with the current branch by validating Steam apps or running Setup on a git checkout.", SIZE_SMALL)
	}

	any := false
	for chosen in m.chosen {
		any ||= chosen
	}
	if row() {
		switch m.mode {
		case .Update:
			if button("update-go", "Update", .Primary, any) || any && key_pressed(sdl.K_RETURN) {
				update_start(.Update)
			}
			if button("update-sync-editor", "Update sbox-editor", enabled = any) {
				update_start(.Sync_Editor)
			}
		case .Switch_Branch:
			if button("update-go", "Switch branch", .Primary, any) || any && key_pressed(sdl.K_RETURN) {
				update_start(.Switch_Branch)
			}
		case .Sync_Editor:
			if button("update-go", "Update sbox-editor", .Primary, any) || any && key_pressed(sdl.K_RETURN) {
				update_start(.Sync_Editor)
			}
		}
		if button("update-cancel", "Cancel") {
			m.open = false
		}
	}
}
// How each update goes, and the console.
@(private = "file")
update_progress_view :: proc() {
	m := &app.update
	t := ui.theme
	job := m.running
	done := job_done(job)
	current := sync.atomic_load(&job.current)
	for target, i in job.targets {
		finished := sync.atomic_load(&job.finished[i])
		state, permille := usecases.Update_State.Starting, -1
		switch {
		case finished && job.errors[i] == "":
			state, permille = .Done, 1000
		case finished:
			state = .Failed
		case i == current && !done:
			state, permille = usecases.update_state(&job.update)
		case done:
			// Stopped before it came to this one.
			state = .Failed
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3), childAlignment = {y = .Center}}}) {
				g := Glyph.Info
				#partial switch state {
				case .Done:
					g = .Success
				case .Failed:
					g = .Error
				case .Waiting_For_Close, .Paused:
					g = .Warning
				}
				glyph(g)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					mono(target.engine.path)
				}
				label(presenters.update_state_text(state, permille), t.text, SIZE_BODY, .Semibold, .None)
			}
			if !finished && i == current && !done && permille >= 0 {
				progress_bar(permille)
			}
			if finished && job.errors[i] != "" {
				label(job.errors[i], t.error, SIZE_SMALL)
			}
			if done && !finished {
				muted("Not updated: the update was stopped", SIZE_SMALL)
			}
		}
	}

	if row() {
		if link("update-console", m.console ? "Hide console" : "Show console", size = SIZE_SMALL) {
			m.console = !m.console
		}
		if link("update-copy-log", "Copy log", size = SIZE_SMALL) {
			copy_text(log_text(job))
		}
	}
	if m.console {
		console_view(job, "update-console-box", &m.unpinned)
	} else {
		// The latest line, so the update shows it is alive without the console.
		sync.mutex_lock(&job.log_lock)
		if n := len(job.log); n > 0 {
			line := job.log[n - 1]
			label(fmt.tprintf("%s  %s", line.clock, line.text), t.text_muted, SIZE_SMALL, .Mono)
		}
		sync.mutex_unlock(&job.log_lock)
	}

	if row() {
		if done {
			if button("update-close", "Close", .Primary) {
				m.open = false
				job_drop(&m.running)
			}
		} else {
			if button("update-stop", "Stop") {
				job_drop(&m.running)
				m.open = false
			}
			if button("update-hide", "Hide") {
				m.open = false
			}
			muted("Steam goes on by itself if you stop following it.", SIZE_SMALL)
		}
	}
}

// The newest console lines of a job, scrolled to the last unless scrolled up
// (unpinned).
console_view :: proc(job: ^Job, name: string, unpinned: ^bool) {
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
	if clay.UI(id)({
		layout = {sizing = {grow(), fixed(CONSOLE_HEIGHT)}, padding = pad(SPACE_2, SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border, width = clay.BorderOutside(1)},
		// Clipped up and down only, so long lines wrap to the box's width.
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		sync.mutex_lock(&job.log_lock)
		defer sync.mutex_unlock(&job.log_lock)
		lines := job.log[max(0, len(job.log) - CONSOLE_LINES):]
		if len(lines) == 0 {
			label("Nothing yet", t.text_muted, SIZE_SMALL, .Mono, .None)
		}
		for line in lines {
			label(fmt.tprintf("%s  %s", line.clock, line.text), t.text, SIZE_SMALL, .Mono)
		}
	}
}

// Every line of a job's console, for Copy log.
log_text :: proc(job: ^Job) -> string {
	b := strings.builder_make(context.temp_allocator)
	sync.mutex_lock(&job.log_lock)
	for line in job.log {
		fmt.sbprintfln(&b, "%s  %s", line.clock, line.text)
	}
	sync.mutex_unlock(&job.log_lock)
	return strings.to_string(b)
}
