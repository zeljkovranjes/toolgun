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
		// A branch/editor action must never fall back to another install.
		if m.focus_path == "" && len(m.targets_job.targets) == 1 && m.targets_job.targets[0].kind != .Copy {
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
	m.unpinned = false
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
	running := m.running != nil && !job_done(m.running)
	if key_pressed(sdl.K_ESCAPE) && !running {
		job_drop(&m.running)
		m.open = false
		ui.again = true
		return
	}
	caption := ""
	switch m.mode {
	case .Update:
		caption = "Update s&box"
	case .Switch_Branch:
		caption = "Switch branch"
	case .Sync_Editor:
		caption = "Update sbox-editor"
	}
	if maintenance_dialog("update-overlay", "update-card", caption, UPDATE_WIDTH) {
		if m.running != nil {
			update_progress_view()
		} else {
			update_choice_view()
		}
	}
}

// Which installs to update, switch branch on, or sync sbox-editor for.
@(private = "file")
update_choice_view :: proc() {
	m := &app.update
	ready := job_done(m.targets_job) && len(m.chosen) == len(m.targets_job.targets)
	any := false
	if maintenance_body("update-targets") {
		if !ready {
			muted("Checking installs…")
		} else {
			any = update_target_list(m.targets_job.targets)
		}
	}
	if maintenance_actions() {
		if button("update-cancel", "Cancel") {
			m.open = false
			return
		}
		if !ready {
			return
		}
		action := ""
		switch m.mode {
		case .Update:
			action = "Update"
			if button("update-sync-editor", "Update sbox-editor", enabled = any) {
				update_start(.Sync_Editor)
				return
			}
		case .Switch_Branch:
			action = "Switch branch"
		case .Sync_Editor:
			action = "Update sbox-editor"
		}
		if button("update-go", action, .Primary, any) || any && key_pressed(sdl.K_RETURN) {
			update_start(m.mode)
		}
	}
}

@(private = "file")
update_target_list :: proc(targets: []usecases.Update_Target) -> bool {
	m := &app.update
	t := ui.theme
	multi := m.mode == .Update && len(targets) > 1
	room := px(maintenance_width(UPDATE_WIDTH) - 64)
	found, steam, git := false, false, false
	if multi {
		section_label("Installs to update")
	}
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom},
		border = {color = t.divider, width = {betweenChildren = 1}},
	}) {
		for target, i in targets {
			if m.focus_path != "" && target.engine.path != m.focus_path {
				continue
			}
			found = true
			updatable := target.kind != .Copy
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {top = pxu(SPACE_2), bottom = pxu(SPACE_2)}, childGap = pxu(SPACE_2)}}) {
				if multi {
					check("update-choice", "", &m.chosen[i], updatable, u32(i))
				}
				if m.chosen[i] {
					steam ||= target.kind == .Steam
					git ||= target.kind == .Git
				}
				if column(SPACE_1) {
					label(break_long_words(target.engine.path, .Mono, pxu(SIZE_BODY), room), t.text, SIZE_BODY, .Mono)
					version := fmt.tprintf("%s, %s", presenters.version_text(target.engine), presenters.update_kind_text(target))
					muted(break_long_words(version, .Regular, pxu(SIZE_SMALL), room), SIZE_SMALL)
					if !updatable {
						muted("Only Steam installs and Git checkouts can be updated or switched.", SIZE_SMALL)
						continue
					}
					switch m.mode {
					case .Update:
						what := presenters.update_target_text(target)
						if same := presenters.same_version_as(targets, i); same > 0 {
							what = fmt.tprintf("%s; same version as %s", what, targets[same - 1].engine.path)
						}
						body(break_long_words(what, .Regular, pxu(SIZE_BODY), room))
						if target.editor_sync.summary != "" && target.editor_sync.summary != what {
							editor := fmt.tprintf("sbox-editor: %s (%s)", presenters.editor_sync_label(target.editor_sync.state), target.editor_sync.summary)
							muted(break_long_words(editor, .Regular, pxu(SIZE_SMALL), room), SIZE_SMALL)
						}
					case .Switch_Branch:
						section_label("New branch")
						label(break_long_words(m.branch_name, .Regular, pxu(SIZE_BODY), room), t.accent_text, SIZE_BODY, .Regular)
					case .Sync_Editor:
						body(break_long_words(target.editor_sync.summary, .Regular, pxu(SIZE_BODY), room))
					}
				}
			}
		}
	}
	if !found {
		if m.focus_path != "" {
			problem_line(fmt.tprintf("Install no longer available: %s", m.focus_path), maintenance_width(UPDATE_WIDTH) - 36)
		} else {
			muted("No s&box installs found.")
		}
		return false
	}
	if steam {
		if row() {
			check("update-restart-steam", m.targets_job.steam_running ? "Restart Steam if needed (currently running)" : "Restart Steam if needed", &m.restart_steam)
		}
	}
	switch m.mode {
	case .Update:
		if steam {
			muted("Steam updates s&box and sbox-editor after both close. Toolgun waits and requests the update if needed.", SIZE_SMALL)
		}
		if git {
			muted("Toolgun pulls changes from GitHub and runs Setup again.", SIZE_SMALL)
		}
	case .Switch_Branch:
		if steam {
			muted("Changing branches edits the Steam manifest and user settings, then validates s&box and sbox-editor.", SIZE_SMALL)
		}
		if git {
			muted("Toolgun switches the checkout, pulls the new branch and runs Setup.", SIZE_SMALL)
		}
	case .Sync_Editor:
		if steam || git {
			muted("Updates sbox-editor (2129370) and sbox-dev for the current branch by validating Steam apps or running Setup on the checkout.", SIZE_SMALL)
		}
	}
	return steam || git
}

// How each update goes, and the console.
@(private = "file")
update_progress_view :: proc() {
	m := &app.update
	t := ui.theme
	job := m.running
	done := job_done(job)
	if maintenance_body("update-progress") {
		if m.mode == .Switch_Branch {
			section_label("New branch")
			label(break_long_words(m.branch_name, .Regular, pxu(SIZE_BODY), px(maintenance_width(UPDATE_WIDTH) - 36)), t.accent_text, SIZE_BODY, .Regular)
		}
		update_progress_targets(job)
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
			sync.mutex_lock(&job.log_lock)
			if n := len(job.log); n > 0 {
				line := job.log[n - 1]
				text := fmt.tprintf("%s  %s", line.clock, line.text)
				label(break_long_words(text, .Regular, pxu(SIZE_SMALL), px(maintenance_width(UPDATE_WIDTH) - 36)), t.text_muted, SIZE_SMALL, .Regular)
			}
			sync.mutex_unlock(&job.log_lock)
		}
	}
	if maintenance_actions() {
		if done {
			if button("update-close", "Close", .Primary) {
				m.open = false
				job_drop(&m.running)
			}
		} else {
			muted("Steam continues downloads already started.", SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if button("update-stop", "Stop") {
				job_drop(&m.running)
				m.open = false
			}
			if button("update-hide", "Hide") {
				m.open = false
			}
		}
	}
}

@(private = "file")
update_progress_targets :: proc(job: ^Job) {
	t := ui.theme
	done := job_done(job)
	current := sync.atomic_load(&job.current)
	room := px(maintenance_width(UPDATE_WIDTH) - 36)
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
				if column(SPACE_1) {
					label(break_long_words(target.engine.path, .Mono, pxu(SIZE_BODY), room - px(28)), t.text, SIZE_BODY, .Mono)
					heading(presenters.update_state_text(state, permille))
				}
			}
			if !finished && i == current && !done && permille >= 0 {
				progress_bar(permille)
			}
			if finished && job.errors[i] != "" {
				label(break_long_words(job.errors[i], .Regular, pxu(SIZE_SMALL), room), t.error, SIZE_SMALL)
			}
			if done && !finished {
				muted("Not updated: the update was stopped", SIZE_SMALL)
			}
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
		layout = {sizing = {grow(), fixed(min(f32(CONSOLE_HEIGHT), ui.height / ui.scale * 0.3))}, padding = pad(SPACE_2, SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.background,
		border = {color = t.border, width = clay.BorderOutside(1)},
		// Clipped up and down only, so long lines wrap to the box's width.
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		sync.mutex_lock(&job.log_lock)
		defer sync.mutex_unlock(&job.log_lock)
		lines := job.log[max(0, len(job.log) - CONSOLE_LINES):]
		if len(lines) == 0 {
			label("Waiting for output…", t.text_muted, SIZE_SMALL, .Regular, .None)
		}
		for line in lines {
			label(fmt.tprintf("%s  %s", line.clock, line.text), t.text, SIZE_SMALL, .Regular)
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
