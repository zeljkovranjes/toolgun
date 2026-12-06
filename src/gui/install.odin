package main

import "core:fmt"
import "../usecases"

import "../domain"
import "../presenters"
import clay "../vendor/clay"

Install_State :: struct {
	// The last finished lookup, whose installs are listed, and one running.
	shown:      ^Job,
	lookup:     ^Job,
	using_job:  ^Job,
	selected:   int,
	// What the last "Use this install" or "Choose folder…" came to.
	message:    string,
	failed:     bool,
	show_looks: bool,
	// Whether the user asked to look again, so the result is a choice to make.
	again:      bool,
}

// The lookup at start: the saved install, FACEPUNCH_ENGINE, Steam and running
// s&box, but no disk search (rule PB14).
install_start :: proc() {
	install_refresh()
}

// The lookup at start again, as after an update: the install in use keeps its
// place and gets its new version.
install_refresh :: proc() {
	s := &app.install
	job_drop(&s.lookup)
	job := job_new(.Lookup)
	job.use_saved = true
	// The editor's install, for a window its toolgun button opened.
	if session.engine != "" {
		job.path = job_text(job, session.engine)
	}
	s.lookup = job_go(job)
}

// toolgun engine --choose: every place again, the saved choice ignored, and a
// search when nothing else finds an install (rule IP8).
install_look_again :: proc() {
	s := &app.install
	job_drop(&s.lookup)
	job := job_new(.Lookup)
	job.search = true
	s.lookup = job_go(job)
	s.again = true
	s.message = ""
}

install_use_folder :: proc(path: string) {
	s := &app.install
	job_drop(&s.using_job)
	job := job_new(.Use_Engine)
	job.path = job_text(job, path)
	s.using_job = job_go(job)
	s.message = ""
}

install_poll :: proc() {
	s := &app.install
	if job_done(s.lookup) {
		job_drop(&s.shown)
		s.shown, s.lookup = s.lookup, nil
		installs := s.shown.lookup.installs
		// The install of the editor whose toolgun button opened this window.
		if session.engine != "" {
			for &install in installs {
				install.source = .Running
			}
		}
		s.selected = 0
		if len(installs) > 0 {
			in_use := false
			if engine, ok := app.engine.?; ok {
				for install, i in installs {
					if install.path == engine.path {
						s.selected, in_use = i, true
						// The same install, read again: its version may be new.
						app.engine = keep_engine(install)
					}
				}
			}
			// One install means no question (rule FR2); with several the first is
			// used until one is chosen, as the CLI does without a terminal.
			if !in_use {
				app.engine = keep_engine(installs[0])
			}
		}
		ui.again = true
	}
	if job_done(s.using_job) {
		job := s.using_job
		if job.ok {
			app.engine = keep_engine(job.installed)
			s.message = fmt.aprintf("toolgun uses %s from now on, here and in the CLI. Saved in %s/settings.json.", job.installed.path, app.services.env.config_directory(context.temp_allocator), allocator = ui.ctx.allocator)
			s.failed = false
			s.again = false
		} else {
			s.message = fmt.aprintf("%s", job.error, allocator = ui.ctx.allocator)
			s.failed = true
		}
		job_drop(&s.using_job)
		ui.again = true
	}
}

install_screen :: proc() {
	s := &app.install
	t := ui.theme
	installs: []domain.Engine
	looked: []domain.Engine_Candidate
	if s.shown != nil {
		installs, looked = s.shown.lookup.installs, s.shown.lookup.looked
	}
	has_selected := s.selected < len(installs)
	selected: domain.Engine
	if has_selected {
		selected = installs[s.selected]
	}

	if row() {
		title("Install")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		selected_in_use := false
		if engine, ok := app.engine.?; ok && has_selected {
			selected_in_use = engine.path == selected.path
		}
		if button("install-use", "Use this install", .Primary, has_selected && !selected_in_use && s.using_job == nil) {
			install_use_folder(selected.path)
		}
		if button("install-choose", "Choose folder…") {
			dialog_open_folder(.Install_Folder)
		}
		if button("install-again", "Look again", enabled = s.lookup == nil || job_done(s.lookup)) {
			install_look_again()
		}
		// Every install can be updated from here, whatever upstream says.
		if button("install-update", "Update…", enabled = len(installs) > 0) {
			update_open()
		}
		if button("install-fix", "Fix my setup…", enabled = app.engine != nil) {
			setup_open(.Fix)
		}
	}

	switch {
	case s.lookup != nil && !job_done(s.lookup) && job_slow(s.lookup, 200):
		if row() {
			n := job_progress(s.lookup)
			if n > 0 {
				muted(fmt.tprintf("Searching for s&box: %d folders listed, at most %d", n, domain.SEARCH_LIMIT))
			} else {
				muted("Looking for s&box…")
			}
			if button("install-cancel", "Cancel") {
				job_drop(&s.lookup)
			}
		}
	case len(installs) > 1 && s.again:
		if banner(.Warning) {
			glyph(.Warning)
			body(fmt.tprintf("toolgun found %d s&box installs. Select one and use it; the choice is saved for later runs.", len(installs)))
		}
	case len(installs) > 0:
		muted(fmt.tprintf("toolgun found %s. The one in use is saved for later runs.", presenters.plural(len(installs), "s&box install", "s&box installs")))
	}
	if s.message != "" {
		if banner(s.failed ? .Error : .Success) {
			glyph(s.failed ? .Error : .Success)
			body(s.message)
		}
	}
	command_line("install-command", presenters.toolgun_command("engine", "--choose"))

	if s.shown != nil && len(installs) == 0 {
		setup_card("install-setup")
		if column(SPACE_2) {
			body("Already installed somewhere? Choose the folder holding sbox or sbox.exe, or search the drives.")
			if row() {
				if button("install-empty-choose", "Choose folder…") {
					dialog_open_folder(.Install_Folder)
				}
				if button("install-empty-search", "Search drives") {
					install_look_again()
				}
			}
		}
	}

	if len(installs) > 0 {
		list_id := clay.ID("install-list")
		focused, _ := list_keys(list_id, &s.selected, len(installs))
		if clay.UI(list_id)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(focused), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_3)}, backgroundColor = t.surface}) {
				column_head("Path", 0)
				column_head("Found through", 150)
				column_head("Version", 120)
			}
			for install, i in installs {
				id := clay.ID("install-row", u32(i))
				if clicked(id) {
					s.selected = i
					focus_on(list_id)
				}
				if clay.UI(id)(list_row(id, i == s.selected, .TopToBottom)) {
					if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3)}}) {
						if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
							mono(install.path)
						}
						if clay.UI()({layout = {sizing = {fixed(150), fit()}}}) {
							body(domain.engine_source_name(install.source))
						}
						if clay.UI()({layout = {sizing = {fixed(120), fit()}}}) {
							mono(presenters.version_text(install))
						}
					}
					if engine, ok := app.engine.?; ok && engine.path == install.path {
						severity(.Success, "In use")
					}
				}
			}
		}

		if has_selected {
			if column(SPACE_2) {
				mono(selected.path)
				key_values({
					{"executable", presenters.executable_text(selected)},
					{"sbox-cli", domain.engine_cli_path(selected, context.temp_allocator)},
				})
				if row() {
					if button("install-show", "Show in file manager") {
						open_path(selected.path)
					}
					if button("install-copy", "Copy path") {
						copy_text(selected.path)
					}
				}
			}
		}
	}

	if len(looked) > 0 {
		if column(SPACE_2) {
			heading(fmt.tprintf("Passed over (%d)", len(looked)))
			rows := make([dynamic][]string, context.temp_allocator)
			for candidate in looked {
				append(&rows, presenters.row(domain.engine_source_name(candidate.source), fmt.tprintf("%s  %s", candidate.path, candidate.problem)))
			}
			key_values(rows[:], label_width = 200)
		}
	}

	if link("install-looks", s.show_looks ? "Hide where toolgun looks" : "Where toolgun looks") {
		s.show_looks = !s.show_looks
	}
	if s.show_looks {
		key_values({
			{"1", "--engine DIR, alone, never saved"},
			{"2", "The install chosen before, while it is still one"},
			{"3", "FACEPUNCH_ENGINE; on Windows also the user's saved value"},
			{"4", "s&box in every Steam library"},
			{"5", "The folder of a running sbox, sbox-dev or sbox-server"},
			{"6", "Only when those find nothing: a search of the drives and home folder"},
		}, mono_values = false)
	}
	hook_section()
}

column_head :: proc(text: string, width: f32) {
	if clay.UI()({layout = {sizing = {width == 0 ? grow() : fixed(width), fit()}}}) {
		label(text, ui.theme.text_muted, SIZE_SMALL, .Semibold, .None)
	}
}

job_progress :: proc(job: ^Job) -> int {
	if job == nil {
		return 0
	}
	return usecases.progress_count(&job.progress)
}
