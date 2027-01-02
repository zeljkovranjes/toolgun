package main

import "core:fmt"
import "core:path/filepath"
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
		if project := project_directory(); folder == "" && project != "" {
			folder = filepath.dir(project)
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

	if back_link("new-back") || key_pressed(sdl.K_ESCAPE) {
		go(app.back)
		return
	}
	if column(SPACE_1) {
		title("New project")
		if !has_engine {
			body("Choose an s&box install to load project templates.")
			if button("new-install", "Open s&box install", .Primary) {
				go(.Install)
			}
			return
		}
		if row() {
			muted("Templates from", SIZE_SMALL)
			path_line("new-engine", engine.path, t.text_muted)
		}
	}
	if s.templates == nil {
		muted("Reading templates…")
		return
	}
	templates := s.templates.templates
	if len(templates) == 0 {
		problem_line(fmt.tprintf("No project templates in %s", domain.engine_templates_path(engine.path, context.temp_allocator)))
		if button("new-change-engine", "Change install…") {
			go(.Install)
		}
		return
	}

	// Template, title and folder stay in tab order when the columns stack.
	width := main_content_width()
	split := width >= 720
	template_width := split ? min(f32(400), width * 0.42) : width
	form_width := split ? width - template_width - SPACE_4 : width
	if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_4), layoutDirection = split ? .LeftToRight : .TopToBottom}}) {
		if clay.UI()({layout = {sizing = {fixed(template_width), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
			section_label("Template")
			new_template_list(templates, template_width, split)
		}
		if column(SPACE_3) {
			new_project_form(templates[s.template], form_width)
		}
	}
}

@(private = "file")
new_template_list :: proc(templates: []domain.Template, width: f32, split: bool) {
	s := &app.new
	t := ui.theme
	list_id := clay.ID("new-templates")
	focused, changed := list_keys(list_id, &s.template, len(templates))
	if changed {
		new_project_replan()
		main_reveal_row(list_id, clay.ID("new-template", u32(s.template)))
	}
	height := split ? clamp(ui.height / ui.scale - 304, 144, 440) : f32(144)
	if clay.UI(list_id)({
		layout = {sizing = {grow(), clay.SizingFit({max = px(height)})}, layoutDirection = .TopToBottom},
		border = list_frame(focused),
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		for template, i in templates {
			id := clay.ID("new-template", u32(i))
			if clicked(id) {
				s.template = i
				focus_on(list_id)
				new_project_replan()
			}
			if clay.UI(id)(list_row(id, i == s.template)) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					font := i == s.template ? Font.Semibold : Font.Regular
					label(break_long_words(template.title, font, pxu(SIZE_BODY), px(width - 116)), t.text, font = font)
				}
				label(elide(template.type, .Regular, pxu(SIZE_SMALL), px(72)), t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if hovered(id) {
				tooltip(template.name)
			}
		}
	}
	current := templates[s.template]
	label(break_long_words(current.name, .Regular, pxu(SIZE_SMALL), px(width)), t.text_muted, SIZE_SMALL, .Regular)
	if current.description != "" {
		body(break_long_words(current.description, .Regular, pxu(SIZE_BODY), px(width)))
	}
	if s.plan.template_error != "" {
		problem_line(s.plan.template_error, width)
	}
}

@(private = "file")
new_project_form :: proc(template: domain.Template, width: f32) {
	s := &app.new
	if column(SPACE_1) {
		heading("Title")
		if field("new-title", &s.title, "My Game", invalid = s.title_touched && s.plan.title_error != "", width = width) {
			s.title_touched = true
			new_project_replan()
		}
		if s.title_touched && s.plan.title_error != "" {
			problem_line(s.plan.title_error, width)
		}
	}
	if column(SPACE_1) {
		heading("Parent folder")
		if row() {
			if field("new-folder", &s.folder, "Working directory", invalid = s.plan.folder_error != "", width = width - 128, path = true) {
				new_project_replan()
			}
			if button("new-choose", "Choose folder…") {
				dialog_open_folder(.New_Project_Folder, field_text(&s.folder))
			}
		}
		if s.plan.folder_error != "" {
			problem_line(s.plan.folder_error, width)
		}
	}
	if s.plan.sbproj != "" {
		if column(SPACE_1) {
			section_label("Project file")
			label(break_long_words(s.plan.sbproj, .Regular, pxu(SIZE_SMALL), px(width)), ui.theme.text, SIZE_SMALL, .Regular)
		}
	}
	ready := usecases.plan_ok(s.plan) && s.creating == nil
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
			go(app.back)
		}
		if !s.title_touched && s.plan.title_error != "" {
			muted("Enter a title", SIZE_SMALL)
		}
	}
	if s.error != "" {
		problem_line(s.error, width)
	}
	folder := field_text(&s.folder)
	command_line("new-command", presenters.toolgun_command("project", "new", field_text(&s.title), "--template", template.name, "--folder", folder != "" ? folder : ".", "--engine", s.templates_for))
}

problem_line :: proc(message: string, width: f32 = 0) {
	if row() {
		glyph(.Error)
		room := width > 0 ? width : main_content_width()
		body(break_long_words(message, .Regular, pxu(SIZE_BODY), px(room - 24)))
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
