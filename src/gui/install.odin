package main

import "core:fmt"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

Install_State :: struct {
	// The last finished lookup, whose installs are listed, and one running.
	shown:           ^Job,
	lookup:          ^Job,
	using_job:       ^Job,
	selected:        int,
	// Branches and sbox-editor status for the selected install.
	branches_shown:  ^Job,
	branches_job:    ^Job,
	branches_path:   string,
	branch_selected: int,
	reveal_branch:   bool,
	hide_branches:   bool,
	show_paths:      bool,
	// What the last "Use this install" or "Choose folder…" came to.
	message:         string,
	failed:          bool,
	show_looks:      bool,
	// Whether the user asked to look again, so the result is a choice to make.
	again:           bool,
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

install_branches_refresh :: proc(engine: domain.Engine, fetch := false) {
	s := &app.install
	job_drop(&s.branches_job)
	job := job_new(.Branches)
	job.engine = domain.Engine {
		path       = job_text(job, engine.path),
		source     = engine.source,
		executable = job_text(job, engine.executable),
		version    = job_text(job, engine.version),
	}
	job.branch_fetch = fetch
	s.branches_path = strings.clone(engine.path, ui.ctx.allocator)
	s.branches_job = job_go(job)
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
			install_branches_refresh(installs[s.selected])
		}
		ui.again = true
	}
	if job_done(s.branches_job) {
		job_drop(&s.branches_shown)
		s.branches_shown, s.branches_job = s.branches_job, nil
		s.branch_selected = 0
		s.reveal_branch = true
		if s.branches_shown.ok {
			for b, i in s.branches_shown.branch_report.branches {
				if b.current {
					s.branch_selected = i
					break
				}
			}
		}
		ui.again = true
	}
	if job_done(s.using_job) {
		job := s.using_job
		if job.ok {
			app.engine = keep_engine(job.installed)
			s.message = fmt.aprintf("Saved for toolgun and the CLI in %s/settings.json.", app.services.env.config_directory(context.temp_allocator), allocator = ui.ctx.allocator)
			s.failed = false
			s.again = false
			// A folder chosen outside the lookup must replace the old details
			// and branch target, including on the first install.
			found := false
			if s.shown != nil {
				for install, i in s.shown.lookup.installs {
					if install.path == job.installed.path {
						s.selected, found = i, true
						break
					}
				}
			}
			if !found {
				install_refresh()
			}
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
	installs: []domain.Engine
	looked: []domain.Engine_Candidate
	if s.shown != nil {
		installs, looked = s.shown.lookup.installs, s.shown.lookup.looked
	}
	empty := s.shown != nil && len(installs) == 0
	searching := s.lookup != nil
	if row() {
		title("s&box install")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button(empty ? "install-empty-choose" : "install-choose", "Choose folder…", enabled = s.using_job == nil) {
			dialog_open_folder(.Install_Folder)
		}
		if button(empty ? "install-empty-search" : "install-again", empty ? "Search drives" : "Look again", enabled = !searching) {
			install_look_again()
		}
	}
	switch {
	case job_slow(s.lookup, 200):
		if row() {
			n := job_progress(s.lookup)
			if n > 0 {
				muted(fmt.tprintf("Searching for s&box: %d of %d folders", n, domain.SEARCH_LIMIT))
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
			body(fmt.tprintf("Found %d installs. Select one to save it for later runs.", len(installs)))
		}
	}
	if s.message != "" {
		if banner(s.failed ? .Error : .Success) {
			glyph(s.failed ? .Error : .Success)
			banner_body("install-result", s.message)
		}
	}

	if empty {
		setup_offer("install-setup")
		muted("Already installed? Choose the folder containing sbox or sbox.exe.", SIZE_SMALL)
	}
	if len(installs) > 0 {
		if column(SPACE_2) {
			install_list(installs)
			selected := installs[s.selected]
			engine, ok := app.engine.?
			in_use := ok && engine.path == selected.path
			if row() {
				if button("install-use", "Use this install", .Primary, !in_use && s.using_job == nil && !searching) {
					install_use_folder(selected.path)
				}
				if button("install-show", "Show in file manager") {
					open_path(selected.path)
				}
				if button("install-copy", "Copy path") {
					copy_text(selected.path)
				}
			}
			command_line("install-command", presenters.toolgun_command("engine", "--choose"))
		}
		selected := installs[s.selected]
		if s.branches_path != selected.path {
			install_branches_refresh(selected)
		}
		has_report := s.branches_shown != nil && s.branches_shown.ok && s.branches_shown.branch_report.target.engine.path == selected.path
		report := has_report ? s.branches_shown.branch_report : usecases.Branch_Report{}
		if column(SPACE_2) {
			if row() {
				section_label("Updates")
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if button("install-fix", "Fix its setup…", enabled = app.engine != nil) {
					setup_open(.Fix)
				}
				if button("install-update", "Update…", .Primary) {
					update_open()
				}
			}
			if has_report {
				install_editor_status(report)
			}
		}
		install_branches_section(selected, has_report, report)
		if column(SPACE_2) {
			closed := !s.show_paths
			if disclosure("install-paths", "Executable paths", &closed) {
				main_details({
					{"executable", presenters.executable_text(selected)},
					{"sbox-cli", domain.engine_cli_path(selected, context.temp_allocator)},
				})
			}
			s.show_paths = !closed
		}
	} else {
		command_line("install-command", presenters.toolgun_command("engine", "--choose"))
	}
	hook_section()
	if len(looked) > 0 {
		if column(SPACE_2) {
			section_label(fmt.tprintf("Passed over (%d)", len(looked)))
			rows := make([dynamic][]string, context.temp_allocator)
			for candidate in looked {
				append(&rows, presenters.row(domain.engine_source_name(candidate.source), fmt.tprintf("%s  %s", candidate.path, candidate.problem)))
			}
			main_details(rows[:], label_width = 136)
		}
	}

	closed := !s.show_looks
	if disclosure("install-looks", "Where toolgun looks", &closed) {
		key_values({
			{"1", "--engine DIR, alone, never saved"},
			{"2", "The install chosen before, while it is still one"},
			{"3", "FACEPUNCH_ENGINE; on Windows also the user's saved value"},
			{"4", "s&box in every Steam library"},
			{"5", "The folder of a running sbox, sbox-dev or sbox-server"},
			{"6", "Only when those find nothing: a search of the drives and home folder"},
		}, mono_values = false, label_width = 20)
	}
	s.show_looks = !closed
}

@(private = "file")
install_list :: proc(installs: []domain.Engine) {
	s := &app.install
	t := ui.theme
	width := main_content_width()
	wide := width >= 600
	list_id := clay.ID("install-list")
	focused, changed := list_keys(list_id, &s.selected, len(installs))
	if changed {
		main_reveal_row(clay.ID("content"), clay.ID("install-row", u32(s.selected)))
	}
	if clay.UI(list_id)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(focused)}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_3)}, backgroundColor = t.surface}) {
			column_head("Path", 0)
			if wide {
				column_head("Found through", 136)
				column_head("Version", 104)
			}
			column_head("Status", 72)
		}
		for install, i in installs {
			id := clay.ID("install-row", u32(i))
			if clicked(id) {
				s.selected = i
				focus_on(list_id)
			}
			if clay.UI(id)(list_row(id, i == s.selected)) {
				source := domain.engine_source_name(install.source)
				version := presenters.version_text(install)
				if column(SPACE_1) {
					room := wide ? width - 376 : width - 112
					label(break_long_words(install.path, .Mono, pxu(SIZE_SMALL), px(room)), t.text, SIZE_SMALL, .Mono)
					if !wide {
						muted(fmt.tprintf("%s, %s", source, version), SIZE_SMALL)
					}
				}
				if wide {
					if clay.UI()({layout = {sizing = {fixed(136), fit()}}}) {
						muted(break_long_words(source, .Regular, pxu(SIZE_SMALL), px(136)), SIZE_SMALL)
					}
					if clay.UI()({layout = {sizing = {fixed(104), fit()}}}) {
						label(break_long_words(version, .Regular, pxu(SIZE_SMALL), px(104)), t.text, SIZE_SMALL, .Regular)
					}
				}
				if clay.UI()({layout = {sizing = {fixed(72), fit()}}}) {
					if engine, ok := app.engine.?; ok && engine.path == install.path {
						severity(.Success, "In use", SIZE_SMALL)
					}
				}
			}
		}
	}
}

@(private = "file")
install_editor_status :: proc(report: usecases.Branch_Report) {
	g := Glyph.Info
	switch report.editor_sync.state {
	case .Up_To_Date, .Bundled_Only:
		g = .Success
	case .Behind, .Branch_Mismatch:
		g = .Warning
	case .Missing:
		g = .Error
	case .Unknown:
		g = .Info
	}
	if row() {
		heading("sbox-editor")
		severity(g, presenters.editor_sync_label(report.editor_sync.state), SIZE_SMALL)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("install-editor-sync", "Update sbox-editor…", enabled = report.target.kind != .Copy) {
			update_open_editor(report.target.engine.path)
		}
	}
	if report.editor_sync.summary != "" {
		muted(break_long_words(report.editor_sync.summary, .Regular, pxu(SIZE_SMALL), px(main_content_width())), SIZE_SMALL)
	}
}

@(private = "file")
install_branches_section :: proc(selected: domain.Engine, has_report: bool, report: usecases.Branch_Report) {
	s := &app.install
	t := ui.theme
	busy := s.branches_job != nil && !job_done(s.branches_job)

	if !disclosure("install-branches", "Branches", &s.hide_branches) {
		return
	}
	width := main_content_width()
	if column(SPACE_2) {
		if row() {
			if column(SPACE_1) {
				if has_report {
					current := report.current != "" ? report.current : (report.target.kind == .Copy ? "(none)" : "(detached)")
					if report.target.kind == .Steam && report.target.app.build_id != "" {
						current = fmt.tprintf("%s (build %s)", current, report.target.app.build_id)
					} else if report.target.kind == .Git && report.target.checkout.commit != "" {
						current = fmt.tprintf("%s (%s)", current, presenters.short_commit(report.target.checkout.commit))
					}
					label(break_long_words(fmt.tprintf("Current: %s", current), .Regular, pxu(SIZE_SMALL), px(width - 120)), t.text, SIZE_SMALL, .Regular)
				} else if busy {
					muted("Reading branches…")
				} else {
					muted("Could not read branches for this install.")
				}
			}
			if button("install-branches-refresh", busy ? "Refreshing…" : "Refresh", enabled = !busy) {
				install_branches_refresh(selected, fetch = true)
			}
		}
		if !has_report {
			return
		}
		if report.note != "" {
			muted(break_long_words(report.note, .Regular, pxu(SIZE_SMALL), px(width)), SIZE_SMALL)
		}
		if report.target.kind == .Copy || len(report.branches) == 0 {
			if report.note == "" {
				muted(report.target.kind == .Copy ? "Copied installs cannot switch branches." : "No branches found for this install.", SIZE_SMALL)
			}
			return
		}

		list_id := clay.ID("branch-list")
		focused, changed := list_keys(list_id, &s.branch_selected, len(report.branches))
		if changed || s.reveal_branch {
			if data := clay.GetElementData(list_id); data.found {
				main_reveal_row(list_id, clay.ID("branch-row", u32(s.branch_selected)))
				s.reveal_branch = false
			} else {
				ui.again = true
			}
		}
		name_width := min(f32(272), width * 0.36)
		if column(0) {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_3)}, backgroundColor = t.surface}) {
				column_head("Branch", name_width)
				column_head(report.target.kind == .Git ? "Commit" : "Build", 84)
				column_head("Description", 0)
			}
			if clay.UI(list_id)({
				layout = {sizing = {grow(), clay.SizingFit({max = px(192)})}, layoutDirection = .TopToBottom},
				border = list_frame(focused),
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				for b, i in report.branches {
					id := clay.ID("branch-row", u32(i))
					if clicked(id) {
						s.branch_selected = i
						focus_on(list_id)
					}
					if clay.UI(id)(list_row(id, i == s.branch_selected)) {
						if clay.UI()({layout = {sizing = {fixed(name_width), fit()}, childGap = pxu(SPACE_1), childAlignment = {y = .Center}}}) {
							room := px(name_width)
							if b.current {
								glyph(.Success, SIZE_SMALL)
								room -= px(SIZE_SMALL + SPACE_1)
							}
							shown := elide(b.name, .Regular, pxu(SIZE_SMALL), room)
							label(shown, t.text, SIZE_SMALL, .Regular, .None)
							if hovered(id) && shown != b.name {
								tooltip(b.name)
							}
						}
						if clay.UI()({layout = {sizing = {fixed(84), fit()}}}) {
							label(b.build_id != "" ? elide(b.build_id, .Regular, pxu(SIZE_SMALL), px(84)) : "-", t.text_muted, SIZE_SMALL, .Regular, .None)
						}
						if column(SPACE_1) {
							desc := b.description
							if desc == "" && b.time_updated > 0 {
								desc = presenters.format_unix(b.time_updated)
							} else if report.target.kind == .Git && !b.local {
								desc = desc != "" ? fmt.tprintf("%s (origin)", desc) : "(origin)"
							}
							if desc != "" {
								muted(break_long_words(desc, .Regular, pxu(SIZE_SMALL), px(width - name_width - 136)), SIZE_SMALL)
							}
							if b.password_required {
								label("Password required", t.warning, SIZE_SMALL)
							}
						}
					}
				}
			}
		}
		chosen := report.branches[s.branch_selected]
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(break_long_words(chosen.name, .Regular, pxu(SIZE_BODY), px(width - 152)), t.text, SIZE_BODY, .Regular)
			}
			if chosen.current {
				severity(.Success, "Current", SIZE_SMALL)
			} else if button("install-switch-branch", "Switch branch…", .Primary, !busy) {
				update_open_branch(selected.path, chosen.name)
			}
		}
		if chosen.current {
			command_line("branch-command", presenters.toolgun_command("branch", "--engine", selected.path))
		} else if report.target.kind == .Steam && report.steam_running {
			command_line("branch-command", presenters.toolgun_command("branch", chosen.name, "--engine", selected.path, "--restart-steam"))
		} else {
			command_line("branch-command", presenters.toolgun_command("branch", chosen.name, "--engine", selected.path))
		}
	}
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
