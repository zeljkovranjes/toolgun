package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:sync"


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
	// Of the last one counted: its folder, .sbproj and title.
	directory, file, title: string,
	// The list of the chip in each bar, the window it is open in, and whether
	// the project comes from it.
	switching: Choice_Menu,
	chip_open, switched: bool,
	chip_in: Window,
	// The editor going from the last project to this one, and why it did not.
	moving:  ^Job,
	unmoved: string,
	// The last frame in which it did not ask about a change.
	held_at: u64,
	// The model each window failed to read last: not offered there again.
	refused:   [Window]string,
	// The model last worked on while no project is open.
	last_model: domain.Project_Model,
	// Closed by the user: not taken again for a model that lies in it.
	left:      string,
	// Taken for the model it holds: the s&box editor stays as it is.
	quiet:     bool,
	// The window whose save asked for a project, and goes on once it is open.
	asking, then: Maybe(Window),
	// Its models, for every tool's list.
	index:     Model_Index,
}

// Shows a project and checks it at once (rule PC1). A project opened from a
// file picker goes first among the recent projects.
project_open :: proc(path: string) {
	project_load(path)
	go(.Project)
}

project_load :: proc(path: string) {
	s := &app.project
	if s.path != path {
		// The last project's findings never show under the new title.
		job_drop(&s.shown)
		job_drop(&s.opening)
		s.message, s.command = "", ""
	}
	s.path = strings.clone(path, ui.ctx.allocator)
	// Its models are looked at again with it.
	s.index.again = true
	job_drop(&s.loading)
	job := job_new(.Load_Project)
	job.path = job_text(job, path)
	s.loading = job_go(job)
}

project_poll :: proc() {
	s := &app.project
	if job_done(s.moving) {
		s.unmoved = strings.clone(s.moving.error, ui.ctx.allocator)
		job_drop(&s.moving)
		ui.again = true
	}
	if job_done(s.loading) {
		job_drop(&s.shown)
		s.shown, s.loading = s.loading, nil
		if s.shown.ok {
			s.path = strings.clone(s.shown.project.path, ui.ctx.allocator)
			// One that cannot be read is no other project: s&box and the tools stay.
			if directory := s.shown.project.project.directory; s.shown.project.error != "" {
				s.then = nil
				if s.switched {
					go(.Project)
				}
			} else {
				other := directory != s.directory && !app.services.files.same(directory, s.directory)
				if other {
					if !s.quiet {
						project_move_editor(directory)
					}
					s.directory = strings.clone(directory, ui.ctx.allocator)
				}
				if other || s.path != s.file {
					s.opened += 1
					for &w in windows {
						w.again = true
					}
				}
				// The file and its title can be new in the same folder.
				s.file = strings.clone(s.path, ui.ctx.allocator)
				s.title = strings.clone(project_title(s.shown.project), ui.ctx.allocator)
			}
			projects_recent()
		} else {
			s.then = nil
			if s.switched {
				// It says there why it could not be opened.
				go(.Project)
			}
		}
		s.switched, s.quiet = false, false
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
	model_index_poll()
}

// The folder of the project open in Toolgun; "" when none is. One that cannot
// be read leaves the one before.
project_directory :: proc() -> string {
	return app.project.directory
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
project_move_editor :: proc(directory: string) {
	s := &app.project
	from, title, asked, starting := s.directory, s.title, false, false
	if s.moving != nil && sync.atomic_load(&s.moving.switching.started) {
		// The one before is on its way in: it is waited for, then closed.
		asked, starting = true, true
	} else if s.moving != nil {
		// Still on its way out of the one before, which may have been asked to close.
		from, title = strings.clone(s.moving.folder, context.temp_allocator), strings.clone(s.moving.title, context.temp_allocator)
		asked = usecases.progress_count(&s.moving.switching) > 0
	}
	job_drop(&s.moving)
	s.unmoved = ""
	if from == "" || from == directory && !asked || app.engine == nil {
		return
	}
	job := job_new(.Switch_Editor)
	job.path = job_text(job, s.path)
	job.folder = job_text(job, from)
	job.title = job_text(job, title)
	job.on = asked
	job.switching.starting = starting
	job.engine = app.engine
	s.moving = job_go(job)
}

// No project is open any more. The tools keep the one they have.
project_close :: proc() {
	s := &app.project
	s.left = strings.clone(s.file, windows[.Main].ctx.allocator)
	job_drop(&s.shown)
	job_drop(&s.loading)
	job_drop(&s.opening)
	job_drop(&s.moving)
	s.path, s.directory, s.file, s.title, s.message, s.command, s.unmoved = "", "", "", "", "", "", ""
	if app.screen == .Project {
		go(.Home)
	}
	ui.again = true
}

// Opens a project for a tool, without its page and without the s&box editor.
project_take :: proc(path: string) {
	from, kept := ui, context
	ui = &windows[.Main]
	context = ui.ctx
	app.project.quiet = true
	project_load(path)
	ui.again = true
	ui = from
	context = kept
}

// Why a save is off that needs a project.
NO_PROJECT :: "It is saved into an s&box project, and none is open."

// The blue button while a save has no project to go to. It goes on by itself
// once one is chosen: project_goes_on.
project_ask_button :: proc(id: string) {
	if main_button(id, "Choose a project…", enabled = app.project.loading == nil) {
		app.project.asking = ui.kind
		dialog_open_file(.Open_Project)
	}
}

// Once, when the project has loaded: a save that lacks something else by then
// waits for its button. So ask this before what else is missing.
project_goes_on :: proc() -> bool {
	if app.project.then == nil || app.project.then.? != ui.kind || app.project.loading != nil {
		return false
	}
	app.project.then = nil
	return project_directory() != ""
}

project_folder_name :: proc(path: string) -> string {
	return filepath.base(filepath.dir(path))
}

// The .sbproj open in Toolgun; "" when none is.
project_file :: proc() -> string {
	return app.project.file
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
	if shot.path != "" {
		return ""
	}
	path := ""
	if project != "" {
		path = usecases.project_model_for(app.services, project, gui_setting(project_model_setting(project)), reads, bones)
	} else if domain.project_model_fits(app.project.last_model, reads, bones) && app.services.files.kind(app.project.last_model.path) == .File {
		path = app.project.last_model.path
	}
	return domain.same_path(path, app.project.refused[ui.kind]) ? "" : path
}

// A model this window opened: the other tools start with it from now on.
project_model_opened :: proc(path: string, bones: bool) {
	project := project_directory()
	if project == "" && app.project.loading == nil {
		if file, _, found := usecases.find_project(app.services, filepath.dir(path), context.temp_allocator); found && file != app.project.left {
			project_take(file)
		}
	}
	model := domain.Project_Model{path, !bones}
	if shot.path != "" || !domain.project_model_fits(model, domain.MODEL_FILES[:], false) || project != "" && !usecases.project_holds(app.services, project, path) {
		return
	}
	if domain.same_path(app.project.refused[ui.kind], path) {
		app.project.refused[ui.kind] = ""
	}
	if project == "" {
		// For as long as Toolgun runs: another day's work is another model.
		if app.project.last_model.path != path || app.project.last_model.static != model.static {
			delete(app.project.last_model.path, windows[.Main].ctx.allocator)
			app.project.last_model = {strings.clone(path, windows[.Main].ctx.allocator), model.static}
		}
		return
	}
	key, text := project_model_setting(project), domain.project_model_text(model, context.temp_allocator)
	if gui_setting(key) != text {
		gui_set(key, text)
	}
}

// A model this window wrote. One that could not be read may be by now.
project_model_wrote :: proc(path: string, bones: bool) {
	for &refused in app.project.refused {
		if domain.same_path(refused, path) {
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
				if link("project-install", "s&box install") {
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

	model_gaps_panel()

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
						label(break_long_words(finding.field, .Regular, pxu(SIZE_SMALL), px(width - 184)), t.text_muted, SIZE_SMALL, .Regular)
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
					label(break_long_words(pair[1], .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL, .Regular)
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
