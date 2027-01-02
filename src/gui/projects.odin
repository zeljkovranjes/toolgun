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
	width := main_content_width()
	has_folder := s.folder != ""
	title("Projects")

	rows: []Project_Row
	if s.shown != nil {
		rows = s.shown.rows
	}
	if column(SPACE_2) {
		if row() {
			if column(SPACE_1) {
				section_label("Project folder")
				if has_folder {
					path_line("projects-folder", s.folder, ui.theme.text)
				}
			}
			if button(has_folder ? "projects-choose" : "projects-empty-choose", "Choose folder…") {
				dialog_open_folder(.Projects_Folder, s.folder)
			}
			if has_folder && button("projects-refresh", "Refresh", enabled = s.listing == nil) {
				projects_refresh()
			}
		}
		if !has_folder {
			muted("Choose a folder to list and check the projects inside it.")
		} else {
			command_line("projects-command", presenters.toolgun_command("project", "list", s.folder))
		}
	}

	if s.listing != nil && job_slow(s.listing, 1000) {
		if row() {
			muted(fmt.tprintf("%s: %d folders", s.shown == nil ? "Listing projects" : "Refreshing…", job_progress(s.listing)))
			if button("projects-cancel", "Cancel") {
				job_drop(&s.listing)
			}
		}
	}

	if has_folder && s.shown != nil {
		if len(rows) == 0 {
			body("No projects found in this folder.")
		} else if column(SPACE_1) {
			with_errors, with_warnings := 0, 0
			for r in rows {
				if r.errors > 0 {
					with_errors += 1
				} else if r.warnings > 0 {
					with_warnings += 1
				}
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}, layoutDirection = width >= 560 ? .LeftToRight : .TopToBottom}}) {
				if field("projects-filter", &s.filter, "Filter by title, ident or path") {
					s.selected = 0
				}
				muted(fmt.tprintf("%s, %d with errors, %d with warnings", presenters.plural(len(rows), "project", "projects"), with_errors, with_warnings), SIZE_SMALL)
			}
			project_table(rows, s.shown.path)
		}
	}

	if s.recent != nil && len(s.recent.rows) > 0 {
		if column(SPACE_1) {
			section_label("Recent projects")
			recent_project_rows("projects-recent", s.recent.rows, width)
		}
	}
}

// A recent project is one keyboard target, including the status and path.
recent_project_rows :: proc(name: string, rows: []Project_Row, width: f32) {
	t := ui.theme
	title_width := min(f32(240), width * 0.36)
	path_width := width - title_width - 2 * SPACE_2 - 2 * SPACE_1 - 96
	if column(0) {
		for r, i in rows {
			id := clay.ID(name, u32(i))
			focused := focusable(id)
			if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
				project_open(r.path)
			}
			decl := list_row(id, focused)
			decl.layout.padding = pad(SPACE_1, 0)
			decl.layout.childGap = pxu(SPACE_2)
			decl.layout.sizing.height = fixed(24)
			if clay.UI(id)(decl) {
				if clay.UI()({layout = {sizing = {fixed(title_width), fit()}}, clip = {horizontal = true}}) {
					label(elide(project_title(r), .Regular, pxu(SIZE_BODY), px(title_width)), t.text, wrap = .None)
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
					shown := elide(r.path, .Mono, pxu(SIZE_SMALL), px(path_width), from_start = true)
					label(shown, t.text_muted, SIZE_SMALL, .Regular, .None)
					if shown != r.path && hovered(id) {
						tooltip(r.path)
					}
				}
				if clay.UI()({layout = {sizing = {fixed(96), fit()}, childAlignment = {x = .Right}}}) {
					status_cell(r)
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
				s.selected = 0
			}
		}
		return
	}
	s.selected = min(s.selected, len(s.visible) - 1)

	list_id := clay.ID("projects-list")
	focused, changed := list_keys(list_id, &s.selected, len(s.visible))
	if changed {
		main_reveal_row(clay.ID("content"), clay.ID("projects-row", u32(s.selected)))
	}
	if focused && key_pressed(sdl.K_RETURN) {
		project_open(rows[s.visible[s.selected]].path)
	}
	// Fixed columns sized from the list's width last frame, their text cut to fit,
	// so long titles and paths never push the columns out of line.
	width := px(main_content_width())
	if data := clay.GetElementData(list_id); data.found {
		// Not wider than the page: the columns would hold it open.
		width = min(data.boundingBox.width, width)
	}
	gap := px(SPACE_3)
	full := width >= px(600)
	status_w, type_w := px(104), px(72)
	rest := max(0, width - 6 * gap - status_w - type_w)
	if !full {
		rest = width - 4 * gap - status_w
	}
	title_w, ident_w := math.floor(rest * 0.3), math.floor(rest * 0.3)
	if !full {
		title_w, ident_w = math.floor(rest * 0.44), 0
	}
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

	if clay.UI(list_id)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(focused)}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_3)}, backgroundColor = t.surface}) {
			head("Status", status_w)
			head("Title", title_w)
			if full {
				head("Ident", ident_w)
				head("Type", type_w)
			}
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
					label(elide(project_title(r), .Regular, size, title_w), t.text, wrap = .None)
				}
				if full {
					if clay.UI()(cell(ident_w)) {
						if r.error == "" {
							label(elide(domain.full_ident(r.settings, context.temp_allocator), .Regular, small, ident_w), t.text_muted, SIZE_SMALL, .Regular, .None)
						}
					}
					if clay.UI()(cell(type_w)) {
						label(elide(r.settings.type, .Regular, size, type_w), t.text, wrap = .None)
					}
				}
				if clay.UI()(cell(path_w)) {
					relative, err := filepath.rel(folder, r.path, context.temp_allocator)
					label(elide(err == nil ? relative : r.path, .Mono, small, path_w, from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
					if hovered(id) {
						tooltip(r.error != "" ? r.error : r.path)
					}
				}
			}
		}
	}
}

// Scroll a keyboard selection into view without disturbing an already visible row.
main_reveal_row :: proc(list, selected: clay.ElementId) {
	scroll := clay.GetScrollContainerData(list)
	box := clay.GetElementData(list)
	item := clay.GetElementData(selected)
	if !scroll.found || !box.found || !item.found {
		return
	}
	top := item.boundingBox.y - box.boundingBox.y
	bottom := top + item.boundingBox.height - box.boundingBox.height
	if top < 0 || bottom > 0 {
		scroll.scrollPosition.y -= top < 0 ? top : bottom
		ui.again = true
	}
}

// A row's check result in words (rule PL5).
status_cell :: proc(r: Project_Row) {
	switch {
	case r.errors > 0:
		severity(.Error, presenters.plural(r.errors, "error", "errors"), SIZE_SMALL)
	case r.warnings > 0:
		severity(.Warning, presenters.plural(r.warnings, "warning", "warnings"), SIZE_SMALL)
	case:
		severity(.Success, "", SIZE_SMALL)
	}
}

project_title :: proc(r: Project_Row) -> string {
	if r.settings.title != "" {
		return r.settings.title
	}
	return filepath.stem(r.path)
}
