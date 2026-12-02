package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import clay "../vendor/clay"

Projects_State :: struct {
	folder:     string,
	shown:      ^Job,
	listing:    ^Job,
	recent:     ^Job,
	recent_job: ^Job,
	selected:   int,
	filter:     Field,
	// The rows the filter lets through, as indexes into shown.rows.
	visible:    [dynamic]int,
}

projects_start :: proc() {
	if folder := gui_setting("projects_folder"); folder != "" {
		projects_list(folder)
	}
	projects_recent()
}

projects_list :: proc(folder: string) {
	s := &app.projects
	s.folder = strings.clone(folder, ui.ctx.allocator)
	gui_set("projects_folder", folder)
	projects_refresh()
}

// Refresh is explicit (rule PL9); the old rows stay until the new ones arrive
// (rule SW10).
projects_refresh :: proc() {
	s := &app.projects
	if s.folder == "" {
		return
	}
	job_drop(&s.listing)
	job := job_new(.List_Projects)
	job.path = job_text(job, s.folder)
	s.listing = job_go(job)
}

projects_recent :: proc() {
	s := &app.projects
	job_drop(&s.recent_job)
	s.recent_job = job_go(job_new(.Recent_Projects))
}

projects_poll :: proc() {
	s := &app.projects
	if job_done(s.listing) {
		job_drop(&s.shown)
		s.shown, s.listing = s.listing, nil
		s.selected = 0
		ui.again = true
	}
	if job_done(s.recent_job) {
		job_drop(&s.recent)
		s.recent, s.recent_job = s.recent_job, nil
		ui.again = true
	}
}

projects_screen :: proc() {
	s := &app.projects
	t := ui.theme

	if row() {
		title("Projects")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("projects-new", "New project", .Primary, app.engine != nil) {
			go(.New_Project)
		}
	}
	if s.folder != "" {
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				mono(s.folder)
			}
			if button("projects-choose", "Choose folder…") {
				dialog_open_folder(.Projects_Folder, s.folder)
			}
			if button("projects-open", "Open project…") {
				dialog_open_file(.Open_Project)
			}
			if button("projects-refresh", "Refresh", enabled = s.listing == nil) {
				projects_refresh()
			}
		}
	}

	rows: []Project_Row
	if s.shown != nil {
		rows = s.shown.rows
	}

	if s.folder != "" {
		with_errors, with_warnings := 0, 0
		for r in rows {
			if r.errors > 0 {
				with_errors += 1
			} else if r.warnings > 0 {
				with_warnings += 1
			}
		}
		if s.shown != nil {
			muted(fmt.tprintf("%s, %d with errors, %d with warnings", presenters.plural(len(rows), "project", "projects"), with_errors, with_warnings))
		}
		command_line("projects-command", presenters.toolgun_command("project", "list", s.folder))
	}

	if s.listing != nil && job_slow(s.listing, 1000) {
		if row() {
			muted(fmt.tprintf("%s: %d folders", s.shown == nil ? "Listing projects" : "Refreshing…", job_progress(s.listing)))
			if button("projects-cancel", "Cancel") {
				job_drop(&s.listing)
			}
		}
	}

	switch {
	case s.folder == "":
		if column(SPACE_2) {
			body("Choose a folder to list its projects, or open one project.")
			if row() {
				if button("projects-empty-choose", "Choose folder…") {
					dialog_open_folder(.Projects_Folder)
				}
				if button("projects-empty-open", "Open project…") {
					dialog_open_file(.Open_Project)
				}
			}
		}
	case s.shown != nil && len(rows) == 0:
		body(fmt.tprintf("No projects in %s", s.folder))
	case len(rows) > 0:
		if field("projects-filter", &s.filter, "Filter by title, ident or path") {
			s.selected = 0
		}
		project_table(rows, s.folder)
	}

	if s.recent != nil && len(s.recent.rows) > 0 {
		if column(SPACE_2) {
			heading("Recent projects")
			for r, i in s.recent.rows {
				if row(SPACE_3) {
					status_cell(r)
					if link("projects-recent", project_title(r), u32(i)) {
						project_open(r.path)
					}
					label(r.path, t.text_muted, SIZE_SMALL, .Mono, .None)
				}
			}
		}
	}
}

@(private = "file")
project_table :: proc(rows: []Project_Row, folder: string) {
	s := &app.projects
	t := ui.theme
	needle := strings.to_lower(field_text(&s.filter), context.temp_allocator)
	clear(&s.visible)
	for r, i in rows {
		if needle == "" || strings.contains(strings.to_lower(project_title(r), context.temp_allocator), needle) || strings.contains(strings.to_lower(r.path, context.temp_allocator), needle) || strings.contains(strings.to_lower(domain.full_ident(r.settings, context.temp_allocator), context.temp_allocator), needle) {
			append(&s.visible, i)
		}
	}
	if len(s.visible) == 0 {
		if row() {
			body(fmt.tprintf("No project matches %s", field_text(&s.filter)))
			if button("projects-clear", "Clear filter") {
				field_set(&s.filter, "")
			}
		}
		return
	}
	s.selected = min(s.selected, len(s.visible) - 1)

	list_id := clay.ID("projects-list")
	focused, _ := list_keys(list_id, &s.selected, len(s.visible))
	if focused && key_pressed(sdl.K_RETURN) {
		project_open(rows[s.visible[s.selected]].path)
	}
	// Fixed columns sized from the list's width last frame, their text cut to fit,
	// so long titles and paths never push the columns out of line.
	width := ui.width - px(SIDEBAR_WIDTH) - 2 * px(SPACE_6)
	if data := clay.GetElementData(list_id); data.found {
		width = data.boundingBox.width
	}
	gap := px(SPACE_3)
	status_w, type_w := px(130), px(70)
	rest := max(0, width - 6 * gap - status_w - type_w)
	title_w, ident_w := math.floor(rest * 0.3), math.floor(rest * 0.3)
	path_w := rest - title_w - ident_w
	cell :: proc(width: f32) -> clay.ElementDeclaration {
		return {layout = {sizing = {clay.SizingFixed(width), fit()}}}
	}
	head :: proc(text: string, width: f32) {
		if clay.UI()(cell(width)) {
			label(text, ui.theme.text_muted, SIZE_SMALL, .Semibold, .None)
		}
	}
	size, small := pxu(SIZE_BODY), pxu(SIZE_SMALL)

	if clay.UI(list_id)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(focused), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_3)}, backgroundColor = t.surface}) {
			head("Status", status_w)
			head("Title", title_w)
			head("Ident", ident_w)
			head("Type", type_w)
			head("Path", path_w)
		}
		for index, i in s.visible {
			r := rows[index]
			id := clay.ID("projects-row", u32(i))
			if clicked(id) {
				s.selected = i
				focus_on(list_id)
				project_open(r.path)
			}
			if clay.UI(id)(list_row(id, i == s.selected)) {
				if clay.UI()(cell(status_w)) {
					status_cell(r)
				}
				if clay.UI()(cell(title_w)) {
					label(elide(r.error != "" ? r.error : project_title(r), .Regular, size, title_w), t.text, wrap = .None)
				}
				if clay.UI()(cell(ident_w)) {
					if r.error == "" {
						label(elide(domain.full_ident(r.settings, context.temp_allocator), .Mono, size, ident_w), t.text, font = .Mono, wrap = .None)
					}
				}
				if clay.UI()(cell(type_w)) {
					label(r.settings.type, t.text, wrap = .None)
				}
				if clay.UI()(cell(path_w)) {
					relative, err := filepath.rel(folder, r.path, context.temp_allocator)
					label(elide(err == nil ? relative : r.path, .Mono, small, path_w, from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
				}
			}
		}
	}
}

// A row's check result in words (rule PL5).
status_cell :: proc(r: Project_Row) {
	switch {
	case r.errors > 0:
		severity(.Error, presenters.plural(r.errors, "error", "errors"))
	case r.warnings > 0:
		severity(.Warning, presenters.plural(r.warnings, "warning", "warnings"))
	case:
		severity(.Success, "")
	}
}

project_title :: proc(r: Project_Row) -> string {
	if r.settings.title != "" {
		return r.settings.title
	}
	return filepath.stem(r.path)
}
