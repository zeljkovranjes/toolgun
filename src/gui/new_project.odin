package main

import "core:fmt"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

New_Project_State :: struct {
	templates_job: ^Job,
	templates:     ^Job,
	creating:      ^Job,
	template:      int,
	title:         Field,
	folder:        Field,
	// Problems show under a field only after its first edit (rule NP5).
	title_touched: bool,
	plan:          usecases.Project_Plan,
	error:         string,
	// The install whose templates were read last.
	templates_for: string,
}

new_project_enter :: proc() {
	s := &app.new
	new_project_templates()
	// Folder starts as the last one used (rule NP3).
	if field_text(&s.folder) == "" {
		folder := gui_setting("new_project_folder")
		if folder == "" {
			folder = app.projects.folder
		}
		field_set(&s.folder, folder)
	}
	s.error = ""
	new_project_replan()
}

// Reads the templates of the install in use, again when it changes.
@(private = "file")
new_project_templates :: proc() {
	s := &app.new
	engine, ok := app.engine.?
	if !ok || engine.path == s.templates_for {
		return
	}
	s.templates_for = strings.clone(engine.path, ui.ctx.allocator)
	job_drop(&s.templates_job)
	job_drop(&s.templates)
	s.template = 0
	job := job_new(.Templates)
	job.engine = app.engine
	s.templates_job = job_go(job)
}

// Works out the path to be made and each field's problem, again after every
// edit; it reads no more than whether the folder exists.
new_project_replan :: proc() {
	s := &app.new
	engine := app.engine.? or_else {}
	name := ""
	templates: []domain.Template
	if s.templates != nil {
		templates = s.templates.templates
		if s.template < len(templates) {
			name = templates[s.template].name
		}
	}
	if templates == nil {
		return
	}
	s.plan = usecases.plan_project(app.services, engine.path, field_text(&s.title), name, field_text(&s.folder), templates, context.temp_allocator)
	s.plan.title_error = strings.clone(s.plan.title_error, ui.ctx.allocator)
	s.plan.folder_error = strings.clone(s.plan.folder_error, ui.ctx.allocator)
	s.plan.template_error = strings.clone(s.plan.template_error, ui.ctx.allocator)
	s.plan.sbproj = strings.clone(s.plan.sbproj, ui.ctx.allocator)
}

new_project_poll :: proc() {
	s := &app.new
	if app.screen == .New_Project {
		new_project_templates()
	}
	if job_done(s.templates_job) {
		job_drop(&s.templates)
		s.templates, s.templates_job = s.templates_job, nil
		new_project_replan()
		ui.again = true
	}
	if job_done(s.creating) {
		job := s.creating
		if job.ok {
			gui_set("new_project_folder", field_text(&s.folder))
			field_set(&s.title, "")
			s.title_touched = false
			project_open(job.path)
		} else {
			s.error = strings.clone(job.error, ui.ctx.allocator)
		}
		job_drop(&s.creating)
		ui.again = true
	}
}

new_project_screen :: proc() {
	s := &app.new
	t := ui.theme
	engine, has_engine := app.engine.?

	if link("new-back", "< Projects") || key_pressed(sdl.K_ESCAPE) {
		go(.Projects)
		return
	}
	title("New project")
	if !has_engine {
		if row() {
			body("Making a project needs an s&box install, for its templates.")
			if button("new-install", "Open Install", .Primary) {
				go(.Install)
			}
		}
		return
	}
	label(fmt.tprintf("Templates from %s", engine.path), t.text_muted, SIZE_SMALL, .Mono)
	if s.templates == nil {
		muted("Reading the install's templates…")
		return
	}
	templates := s.templates.templates
	if len(templates) == 0 {
		body(fmt.tprintf("no project templates in %s", domain.engine_templates_path(engine.path, context.temp_allocator)))
		return
	}

	// Template, Title, Folder, in that order (rule NP1).
	heading("Template")
	list_id := clay.ID("new-templates")
	focused, changed := list_keys(list_id, &s.template, len(templates))
	if changed {
		new_project_replan()
	}
	if clay.UI(list_id)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(focused), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
		for template, i in templates {
			id := clay.ID("new-template", u32(i))
			if clicked(id) {
				s.template = i
				focus_on(list_id)
				new_project_replan()
			}
			if clay.UI(id)(list_row(id, i == s.template, .TopToBottom)) {
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3)}}) {
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(template.title, t.text, font = i == s.template ? .Semibold : .Regular)
					}
					if clay.UI()({layout = {sizing = {fixed(220), fit()}}}) {
						mono(template.name)
					}
					if clay.UI()({layout = {sizing = {fixed(70), fit()}}}) {
						body(template.type)
					}
				}
				if template.description != "" {
					muted(template.description, SIZE_SMALL)
				}
			}
		}
	}

	heading("Title")
	if field("new-title", &s.title, "My Game") {
		s.title_touched = true
		new_project_replan()
	}
	if s.title_touched && s.plan.title_error != "" {
		problem_line(s.plan.title_error)
	}

	heading("Folder")
	if row() {
		if field("new-folder", &s.folder, "Folder the project's folder goes in") {
			new_project_replan()
		}
		if button("new-choose", "Choose folder…") {
			dialog_open_folder(.New_Project_Folder, field_text(&s.folder))
		}
	}
	if s.plan.folder_error != "" {
		problem_line(s.plan.folder_error)
	}
	if s.plan.sbproj != "" {
		if row() {
			muted("Creates")
			mono(s.plan.sbproj)
		}
	}

	ready := usecases.plan_ok(s.plan) && s.creating == nil
	reason := ""
	switch {
	case s.creating != nil:
		reason = "Creating…"
	case strings.trim_space(field_text(&s.title)) == "":
		reason = "Give the project a title"
	case !usecases.plan_ok(s.plan):
		reason = usecases.plan_error(s.plan)
	}
	if row() {
		create := button("new-create", s.creating != nil ? "Creating…" : "Create project", .Primary, ready)
		// Enter creates from any field of the form (rule NP7).
		if ready && ui.text_field && key_pressed(sdl.K_RETURN) {
			create = true
		}
		if create {
			new_project_create()
		}
		if button("new-cancel", "Cancel") {
			go(.Projects)
		}
		if reason != "" {
			muted(reason)
		}
	}
	if s.error != "" {
		problem_line(s.error)
	}
	name := templates[s.template].name if s.template < len(templates) else ""
	command_line("new-command", presenters.toolgun_command("project", "new", field_text(&s.title), "--template", name, "--folder", field_text(&s.folder)))
}

@(private = "file")
problem_line :: proc(message: string) {
	if row() {
		severity(.Error, "")
		body(message)
	}
}

@(private = "file")
new_project_create :: proc() {
	s := &app.new
	templates := s.templates.templates
	job := job_new(.Create_Project)
	job.engine = app.engine
	job.title = job_text(job, field_text(&s.title))
	job.template = job_text(job, templates[s.template].name)
	job.folder = job_text(job, field_text(&s.folder))
	s.creating = job_go(job)
	s.error = ""
}
