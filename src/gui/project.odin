package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../presenters"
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
			projects_recent()
		}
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

project_screen :: proc() {
	s := &app.project
	t := ui.theme

	if link("project-back", "< Projects") {
		go(.Projects)
	}
	if s.shown == nil {
		if job_slow(s.loading, 1000) {
			muted(fmt.tprintf("Checking %s…", s.path))
		}
		mono(s.path)
		return
	}
	if !s.shown.ok {
		if banner(.Error) {
			glyph(.Error)
			body(s.shown.error)
		}
		return
	}

	r := s.shown.project
	if row() {
		title(project_title(r))
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		engine_ok := app.engine != nil
		if button("project-open", "Open in s&box", .Primary, engine_ok && s.opening == nil && r.error == "") {
			project_start_editor(r.path)
		}
		if button("project-file", "Open .sbproj") {
			open_path(r.path)
		}
		if button("project-again", "Check again", enabled = s.loading == nil) {
			project_load(r.path)
		}
	}
	mono(r.path)
	command_line("project-command", presenters.toolgun_command("project", "check", r.path))
	if app.engine == nil {
		muted("Opening in s&box needs an install: choose one in Install.")
	}
	if s.message != "" {
		if banner(s.failed ? .Error : .Success) {
			glyph(s.failed ? .Error : .Success)
			if column(SPACE_1) {
				body(s.message)
				if s.command != "" {
					label(s.command, t.text_muted, SIZE_SMALL, .Mono)
				}
			}
		}
	}

	// The summary first, in the CLI's words (rule PC2).
	if r.error != "" {
		severity(.Error, "error")
		body(r.error)
		return
	}
	if len(r.findings) == 0 {
		severity(.Success, "No problems found")
	} else {
		severity(r.errors > 0 ? .Error : .Warning, fmt.tprintf("%s, %s", presenters.plural(r.errors, "error", "errors"), presenters.plural(r.warnings, "warning", "warnings")))
		muted("Errors are settings the engine cannot read or refuses. Warnings are settings it changes on load, or files that are not there.")
	}

	// Errors before warnings (rule PC3).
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
						body(finding.message)
						label(finding.field, t.text_muted, SIZE_SMALL, .Mono)
					}
					if button("project-finding-copy", "Copy", index = u32(index)) {
						copy_text(finding.message)
					}
				}
				index += 1
			}
		}
	}

	settings := r.settings
	rows := make([dynamic][]string, context.temp_allocator)
	add :: proc(rows: ^[dynamic][]string, name, value: string) {
		if value != "" {
			append(rows, presenters.row(name, value))
		}
	}
	add(&rows, "ident", domain.full_ident(settings, context.temp_allocator))
	add(&rows, "type", settings.type)
	add(&rows, "file", r.path)
	add(&rows, "startup", settings.startup_scene)
	add(&rows, "parent", settings.parent_package)
	add(&rows, "references", strings.join(settings.package_references, ", ", context.temp_allocator))
	add(&rows, "summary", settings.summary)
	if column(SPACE_2) {
		heading("Project")
		key_values(rows[:])
	}
	if row() {
		if button("project-show", "Show in file manager") {
			open_path(filepath.dir(r.path))
		}
		if button("project-copy", "Copy path") {
			copy_text(r.path)
		}
	}
	command_line("project-open-command", presenters.toolgun_command("project", "open", r.path))
}

@(private = "file")
project_start_editor :: proc(path: string) {
	s := &app.project
	job_drop(&s.opening)
	job := job_new(.Open_In_Editor)
	job.path = job_text(job, path)
	job.engine = app.engine
	s.opening = job_go(job)
	s.message = ""
}
