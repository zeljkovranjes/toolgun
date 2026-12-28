package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

Project_State :: struct {
	path:    string,
	shown:   ^Job,
	loading: ^Job,
	opening: ^Job,
	// What the last "Open in s&box" came to.
	command: string,
	message: string,
	failed:  bool,
	// Counts the projects opened, so that a tool's window sees that another
	// one was (project_follow).
	opened:  int,
	// Of the last one counted.
	directory, title: string,
	// The list of the bar at the top, and whether the project comes from it.
	switching: Choice_Menu,
	switch_open, switched: bool,
	// The editor going from the last project to this one, and why it did not.
	moving:  ^Job,
	unmoved: string,
	// The project it goes from, and what is not saved there: until that is
	// done, or it is to close anyway, nothing closes.
	leaving, leaving_title: string,
	held:    string,
	held_at: u64,
	// The model each window failed to read last: not offered there again.
	refused:   [Window]string,
}

// Shows a project and checks it at once (rule PC1). A project opened from a
// file picker goes first among the recent projects.
project_open :: proc(path: string) {
	project_load(path, remember = true)
	go(.Project)
}

project_load :: proc(path: string, remember := false) {
	s := &app.project
	if s.path != path {
		// The last project's findings never show under the new title.
		job_drop(&s.shown)
		job_drop(&s.opening)
		s.message, s.command = "", ""
	}
	s.path = strings.clone(path, ui.ctx.allocator)
	job_drop(&s.loading)
	job := job_new(.Load_Project)
	job.path = job_text(job, path)
	job.remember = remember
	s.loading = job_go(job)
}

project_poll :: proc() {
	s := &app.project
	if job_done(s.loading) {
		job_drop(&s.shown)
		s.shown, s.loading = s.loading, nil
		if s.shown.ok {
			s.path = strings.clone(s.shown.project.path, ui.ctx.allocator)
			// One that cannot be read is no other project: s&box and the tools stay.
			if directory := project_directory(); s.shown.project.error != "" {
				if s.switched {
					go(.Project)
				}
			} else if directory != s.directory && !app.services.files.same(directory, s.directory) {
				project_move_editor()
				s.directory = strings.clone(directory, ui.ctx.allocator)
				s.title = strings.clone(project_title(s.shown.project), ui.ctx.allocator)
				s.opened += 1
				for &w in windows {
					w.again = true
				}
			}
			projects_recent()
		} else if s.switched {
			// It says there why it could not be opened.
			go(.Project)
		}
		s.switched = false
		ui.again = true
	}
	if now := sdl.GetTicks(); s.held != "" && now - s.held_at > 1000 {
		s.held_at = now
		if project_unsaved(s.leaving) == "" {
			project_close_editor()
		}
	}
	if job_done(s.moving) {
		s.unmoved = strings.clone(s.moving.error, ui.ctx.allocator)
		job_drop(&s.moving)
		ui.again = true
	}
	if job_done(s.opening) {
		job := s.opening
		s.command = strings.clone(presenters.command_line(job.command), ui.ctx.allocator)
		s.failed = !job.ok
		s.message = job.ok ? "toolgun started the s&box editor." : strings.clone(job.error, ui.ctx.allocator)
		job_drop(&s.opening)
		projects_recent()
		ui.again = true
	}
}

// The folder of the project open in Toolgun; "" when none is.
project_directory :: proc() -> string {
	shown := app.project.shown
	return shown != nil && shown.ok ? shown.project.project.directory : ""
}

// The project a tool starts with: the one open in Toolgun, else the one it
// worked in last (setting).
project_for_tool :: proc(setting: string) -> string {
	open := project_directory()
	return open != "" ? open : gui_setting(setting)
}

// Whether another project was opened in Toolgun since a tool's window last
// asked, and its folder. Ask only when the window can take it: it is said once.
project_follow :: proc(seen: ^int) -> (directory: string, changed: bool) {
	if seen^ == app.project.opened {
		return "", false
	}
	seen^ = app.project.opened
	return project_directory(), true
}

// The s&box editor follows: the one with the last project closes and this one
// opens. s.directory is still the last one's.
@(private = "file")
project_move_editor :: proc() {
	s := &app.project
	asked := false
	switch {
	case s.moving != nil:
		// Still on its way out of the one before, which may have been asked to close.
		s.leaving, s.leaving_title = strings.clone(s.moving.folder, ui.ctx.allocator), strings.clone(s.moving.title, ui.ctx.allocator)
		asked = usecases.progress_count(&s.moving.progress) > 0
	case s.held == "":
		s.leaving, s.leaving_title = s.directory, s.title
	}
	job_drop(&s.moving)
	s.unmoved, s.held = "", ""
	if s.leaving == "" || s.leaving == project_directory() && !asked || app.engine == nil {
		return
	}
	if !asked {
		s.held = strings.clone(project_unsaved(s.leaving), ui.ctx.allocator)
		s.held_at = sdl.GetTicks()
	}
	if s.held == "" {
		project_close_editor(asked)
	}
}

@(private = "file")
project_close_editor :: proc(asked := false) {
	s := &app.project
	job := job_new(.Switch_Editor)
	job.path = job_text(job, s.path)
	job.folder = job_text(job, s.leaving)
	job.title = job_text(job, s.leaving_title)
	job.on = asked
	job.engine = app.engine
	s.held = ""
	s.moving = job_go(job)
}

// What would be lost with the s&box editor of a project because s&box does not
// ask about it when it closes, or "".
@(private = "file")
project_unsaved :: proc(directory: string) -> string {
	switch {
	case !usecases.editor_running(app.services):
		return ""
	case motion_unsaved(directory):
		return "MotionBricks has changes that are not saved."
	case usecases.hold_pending(app.services, directory):
		return "Movie Maker has a change that is not applied."
	}
	return ""
}

// No project is open any more. The tools keep the one they have.
project_close :: proc() {
	s := &app.project
	job_drop(&s.shown)
	job_drop(&s.loading)
	job_drop(&s.opening)
	job_drop(&s.moving)
	s.path, s.directory, s.title, s.message, s.command, s.unmoved, s.held = "", "", "", "", "", "", ""
	if app.screen == .Project {
		go(.Home)
	}
	ui.again = true
}

PROJECT_BAR_HEIGHT :: 30

// The bar over everything in the main window while a project is open: its
// name, which leads to its page, and the way to another one.
project_bar :: proc() {
	s := &app.project
	t := ui.theme
	if s.path == "" {
		return
	}
	name := s.shown != nil && s.shown.ok ? project_title(s.shown.project) : filepath.stem(s.path)
	menu := min(f32(240), ui.width / ui.scale * 0.4)
	failed := s.shown != nil && (!s.shown.ok || s.shown.project.error != "")
	note, action := "", ""
	switch {
	case s.held != "":
		note, action = s.held, "Close anyway"
	case s.moving != nil && job_slow(s.moving, 500):
		note, action = fmt_tprint("Closing ", s.moving.title, " in s&box…"), "Leave it open"
		if s.moving.folder == project_directory() {
			note, action = fmt_tprint("Opening ", s.moving.title, " again once s&box has closed…"), "Do not open"
		}
	case s.moving == nil:
		note = s.unmoved
	}
	room := max(ui.width / ui.scale - menu - 150, 0)
	if clay.UI(clay.ID("project-bar"))({
		layout = {sizing = {grow(), fixed(PROJECT_BAR_HEIGHT)}, padding = {pxu(SPACE_3), pxu(SPACE_2), 0, 0}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = t.accent,
	}) {
		id := clay.ID("project-bar-name")
		focused := focusable(id)
		if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
			focus_on(id)
			go(.Project)
		}
		if clay.UI(id)({
			layout = {sizing = {grow(), fixed(PROJECT_BAR_HEIGHT - 6)}, padding = pad(SPACE_1, 0), childGap = pxu(SPACE_1), childAlignment = {y = .Center}},
			backgroundColor = hovered(id) ? t.accent_hover : t.accent,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = action_focus(focused),
			clip = {horizontal = true},
		}) {
			label(failed ? "Could not open:" : "Current project:", t.on_accent, SIZE_BODY, wrap = .None)
			label(elide(name, .Semibold, pxu(SIZE_BODY), px(note != "" ? room * 0.4 : room)), t.on_accent, SIZE_BODY, .Semibold, .None)
			if hovered(id) {
				tooltip(s.path)
			}
		}
		if note != "" {
			note_id := clay.ID("project-bar-note")
			if clay.UI(note_id)({}) {
				label(elide(note, .Regular, pxu(SIZE_SMALL), px(max(room * 0.6 - (action != "" ? 110 : 0), 60))), t.on_accent, SIZE_SMALL, wrap = .None)
				if hovered(note_id) {
					tooltip(note, .Regular)
				}
			}
			if action != "" && button("project-bar-stay", action) {
				if s.held != "" {
					project_close_editor()
				} else {
					job_drop(&s.moving)
				}
			}
		}
		project_switcher(menu)
	}
}

// The recent projects, one from a file and none at all.
@(private = "file")
project_switcher :: proc(width: f32) {
	s := &app.project
	names := make([dynamic]string, context.temp_allocator)
	folders := make([dynamic]string, context.temp_allocator)
	paths := make([dynamic]string, context.temp_allocator)
	if recent := app.projects.recent; recent != nil {
		for r in recent.rows {
			if r.path != s.path && r.error == "" {
				append(&names, project_title(r))
				append(&folders, filepath.base(filepath.dir(r.path)))
				append(&paths, r.path)
			}
		}
	}
	append(&names, "Open another project…", "Close this project")
	picked := -1
	if !choice_menu(&s.switching, "project-switch", &s.switch_open, names[:], &picked, width, folders[:], "Switch project") {
		return
	}
	switch picked {
	case len(paths):
		dialog_open_file(.Open_Project)
	case len(paths) + 1:
		project_close()
	case:
		s.switched = true
		project_load(paths[picked], remember = true)
	}
}

// The .sbproj open in Toolgun; "" when none is.
project_file :: proc() -> string {
	return project_directory() != "" ? app.project.shown.project.path : ""
}

// Puts a text Toolgun works out into a field. What the user typed there stays,
// unless anew says the text is for something else now, such as another model.
project_fill :: proc(f: ^Field, filled: ^string, value: string, anew := false) -> (changed: bool) {
	current := strings.trim_space(field_text(f))
	if !anew && current != "" && current != filled^ {
		return false
	}
	if filled^ != value {
		filled^ = strings.clone(value)
	}
	if current == value {
		return false
	}
	field_set(f, value)
	return true
}

// A folder as typed: one that is not absolute is in the open project's Assets.
project_folder :: proc(folder: string) -> string {
	project := project_directory()
	if project == "" || filepath.is_abs(folder) {
		return folder
	}
	path, _ := filepath.join({project, "Assets", folder}, context.temp_allocator)
	return path
}

// Where a tool's new file goes (usecases.project_output_path), in the frame's
// memory.
project_output :: proc(source, name, extension: string, beside := false, own: usecases.Own_Output = nil) -> string {
	return usecases.project_output_path(app.services, project_directory(), source, name, extension, beside, own, context.temp_allocator)
}

// Whether a tool can open a model by itself. Models are read with the
// install's content, so not while it is looked for.
project_model_ready :: proc() -> bool {
	return app.engine != nil || app.install.lookup == nil
}

@(private = "file")
project_model_setting :: proc(project: string) -> string {
	return strings.concatenate({"project_model:", project}, context.temp_allocator)
}

// The model an empty window starts with: the one last worked on in the open
// project, in any tool, if this one reads such files. "" for none. A shot
// shows only what it is told to.
project_model :: proc(reads: []string, bones: bool) -> string {
	project := project_directory()
	if project == "" || shot.path != "" {
		return ""
	}
	path := usecases.project_model_for(app.services, project, gui_setting(project_model_setting(project)), reads, bones)
	return path == app.project.refused[ui.kind] ? "" : path
}

// A model this window opened: the other tools start with it from now on.
project_model_opened :: proc(path: string, bones: bool) {
	project := project_directory()
	model := domain.Project_Model{path, !bones}
	if project == "" || shot.path != "" || !domain.project_model_fits(model, domain.MODEL_FILES[:], false) || !usecases.project_holds(app.services, project, path) {
		return
	}
	if app.project.refused[ui.kind] == path {
		app.project.refused[ui.kind] = ""
	}
	key, text := project_model_setting(project), domain.project_model_text(model, context.temp_allocator)
	if gui_setting(key) != text {
		gui_set(key, text)
	}
}

// A model this window wrote. One that could not be read may be by now.
project_model_wrote :: proc(path: string, bones: bool) {
	for &refused in app.project.refused {
		if refused == path {
			refused = ""
		}
	}
	project_model_opened(path, bones)
}

project_model_failed :: proc(path: string) {
	app.project.refused[ui.kind] = strings.clone(path, windows[.Main].ctx.allocator)
}

project_screen :: proc() {
	s := &app.project
	t := ui.theme

	if back_link("project-back") {
		go(app.back)
	}
	if s.shown == nil || !s.shown.ok {
		path_line("project-loading-path", s.path, t.text)
		if s.shown != nil {
			if banner(.Error) {
				glyph(.Error)
				banner_body("project-load-error", s.shown.error)
			}
			if button("project-retry", "Check again", enabled = s.loading == nil) {
				project_load(s.path)
			}
		} else if job_slow(s.loading, 1000) {
			muted("Checking project…")
		}
		return
	}

	r := s.shown.project
	width := main_content_width()
	if column(SPACE_2) {
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				title(break_long_words(project_title(r), .Semibold, pxu(SIZE_TITLE), px(width - 152)))
			}
			if button("project-open", s.opening != nil ? "Opening…" : "Open in s&box", .Primary, app.engine != nil && s.opening == nil && r.error == "") {
				project_start_editor(r.path)
			}
		}
		label(break_long_words(r.path, .Mono, pxu(SIZE_SMALL), px(width)), t.text_muted, SIZE_SMALL, .Mono)
		if row() {
			if button("project-file", "Open .sbproj") {
				open_path(r.path)
			}
			if button("project-show", "Show in file manager") {
				open_path(filepath.dir(r.path))
			}
			if button("project-copy", "Copy path") {
				copy_text(r.path)
			}
		}
		if app.engine == nil {
			if row() {
				muted("Choose an install to open the editor.")
				if link("project-install", "Install") {
					go(.Install)
				}
			}
		}
		if engine, ok := app.engine.?; ok {
			command_line("project-open-command", presenters.toolgun_command("project", "open", r.path, "--engine", engine.path))
		} else {
			command_line("project-open-command", presenters.toolgun_command("project", "open", r.path))
		}
	}
	if s.message != "" {
		if banner(s.failed ? .Error : .Success) {
			glyph(s.failed ? .Error : .Success)
			if column(SPACE_1) {
				banner_body("project-launch-message", s.message)
				if s.command != "" {
					label(break_long_words(s.command, .Mono, pxu(SIZE_SMALL), px(width - 56)), t.text_muted, SIZE_SMALL, .Mono)
				}
			}
		}
	}

	if column(SPACE_2) {
		if row() {
			switch {
			case r.error != "":
				severity(.Error, "Project could not be read")
			case len(r.findings) == 0:
				severity(.Success, "No problems found")
			case:
				severity(r.errors > 0 ? .Error : .Warning, fmt.tprintf("%s, %s", presenters.plural(r.errors, "error", "errors"), presenters.plural(r.warnings, "warning", "warnings")))
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if button("project-again", s.loading != nil ? "Checking…" : "Check again", enabled = s.loading == nil) {
				project_load(r.path)
			}
		}
		if r.error != "" {
			banner_body("project-read-error", r.error)
		} else if len(r.findings) > 0 {
			muted("Errors flag settings the engine cannot read or refuses. Warnings flag missing files or settings changed on load.", SIZE_SMALL)
		}
		command_line("project-command", presenters.toolgun_command("project", "check", r.path))
	}
	if r.error != "" {
		return
	}

	// Errors before warnings (rule PC3).
	if len(r.findings) > 0 {
		project_findings(r, width)
	}
	project_settings_view(r.settings)
}

@(private = "file")
project_findings :: proc(r: Project_Row, width: f32) {
	t := ui.theme
	if column(SPACE_3) {
		index := 0
		for wanted in domain.Severity {
			for finding in r.findings {
				if finding.severity != wanted {
					continue
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3)}}) {
					if clay.UI()({layout = {sizing = {fixed(96), fit()}}}) {
						severity(wanted == .Error ? .Error : .Warning, presenters.severity_word(wanted))
					}
					if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom, childGap = pxu(SPACE_1)}}) {
						body(break_long_words(finding.message, .Regular, pxu(SIZE_BODY), px(width - 184)))
						label(break_long_words(finding.field, .Mono, pxu(SIZE_SMALL), px(width - 184)), t.text_muted, SIZE_SMALL, .Mono)
					}
					if button("project-finding-copy", "Copy", index = u32(index)) {
						copy_text(finding.message)
					}
				}
				index += 1
			}
		}
	}

}

@(private = "file")
project_settings_view :: proc(settings: domain.Project_Settings) {
	rows := make([dynamic][]string, context.temp_allocator)
	add :: proc(rows: ^[dynamic][]string, name, value: string) {
		if value != "" {
			append(rows, presenters.row(name, value))
		}
	}
	add(&rows, "ident", domain.full_ident(settings, context.temp_allocator))
	add(&rows, "type", settings.type)
	add(&rows, "startup", settings.startup_scene)
	add(&rows, "parent", settings.parent_package)
	add(&rows, "references", strings.join(settings.package_references, ", ", context.temp_allocator))
	add(&rows, "summary", settings.summary)
	if column(SPACE_2) {
		section_label("Project settings")
		main_details(rows[:])
	}
}

// Inspection tables share a label column. In particular a path, CLI flag or
// launch option with no spaces must wrap rather than widen the whole page.
main_details :: proc(rows: [][]string, label_width: f32 = 112) {
	t := ui.theme
	room := px(main_content_width() - label_width - SPACE_3 - 2 * SPACE_2)
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom},
		border = {color = t.divider, width = {top = 1, bottom = 1, betweenChildren = 1}},
	}) {
		for pair in rows {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_1), childGap = pxu(SPACE_3)}}) {
				if clay.UI()({layout = {sizing = {fixed(label_width), fit()}}}) {
					muted(break_long_words(pair[0], .Regular, pxu(SIZE_SMALL), px(label_width)), SIZE_SMALL)
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(break_long_words(pair[1], .Mono, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL, .Mono)
				}
			}
		}
	}
}

@(private = "file")
project_start_editor :: proc(path: string) {
	s := &app.project
	job_drop(&s.opening)
	job := job_new(.Open_In_Editor)
	job.path = job_text(job, path)
	job.engine = app.engine
	s.opening = job_go(job)
	s.message, s.unmoved = "", ""
}
