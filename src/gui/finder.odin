package main

import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import "../presenters"
import clay "../vendor/clay"

// The one search of Toolgun: every tool and every setting by plain words, from
// the name of the tool in each window or with Ctrl+K. With nothing typed it is
// the list of the tools. F1 shows the keys in its place.
@(private = "file")
finder: struct {
	open:  bool,
	keys:  bool,
	// The window it is over.
	where_: Window,
	query: Field,
	at:    int,
	// A page of the list is shown from here.
	moved: bool,
}

// What was picked in another tool is looked for there once it is drawn.
Seek :: struct {
	section, control: u32,
	frames:           int,
}

@(private = "file")
FINDER_WIDTH :: 520

finder_shown :: proc() -> bool {
	return finder.open && finder.where_ == ui.kind
}

finder_open :: proc(keys := false) {
	finder.open, finder.keys, finder.where_, finder.at = true, keys, ui.kind, 0
	field_shared(&finder.query)
	field_set(&finder.query, "")
	focus_on(clay.ID("finder-query"))
	ui.again = true
}

@(private = "file")
finder_close :: proc() {
	finder.open = false
	ui.focus = 0
	ui.again = true
}

finder_keys :: proc() {
	switch {
	case act(.Find):
		finder_open()
	case act(.Keys):
		if finder_shown() && finder.keys {
			finder_close()
		} else {
			finder_open(keys = true)
		}
	case ui.kind != .Main && key_pressed(sdl.K_COMMA, CTRL):
		show_main(.Settings)
	}
}

// The name of the tool, which opens the search.
finder_button :: proc() {
	name := "Search"
	if part, is_tool := window_part(ui.kind).?; is_tool {
		name = presenters.TOOLS[presenters.TOOL_PARTS[part].tool].name
	}
	id := clay.ID("finder-button")
	focused := focusable(id)
	if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE) || key_pressed(sdl.K_DOWN)) {
		finder_open()
	}
	main := ui.kind == .Main
	if clay.UI(id)({
		layout = {sizing = {main ? fixed(SIDEBAR_WIDTH - 2 * SPACE_2) : fit(), fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = main ? ui.theme.field : action_fill(id, false),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = main ? widget_edge(focused, hovered(id)) : action_focus(focused),
	}) {
		label(name, main ? ui.theme.text_muted : ui.theme.text, font = main ? .Regular : .Semibold, wrap = .None)
		if main {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			label(act_key(.Find), ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		} else {
			chevron()
		}
	}
	act_tip(id, .Find, "Other tools and every setting")
}

@(private = "file")
Finder_Page :: struct {
	name:   string,
	screen: Screen,
}

@(private = "file")
FINDER_PAGES := [?]Finder_Page{{"Home", .Home}, {"Projects", .Projects}, {"Settings", .Settings}, {"Doctor", .Doctor}, {"s&box install", .Install}}

finder_popup :: proc() {
	if !finder_shown() {
		return
	}
	t := ui.theme
	f := &finder
	query_id := clay.ID("finder-query")
	found := presenters.find_all(field_text(&f.query))
	typed := strings.trim_space(field_text(&f.query))
	pages := make([dynamic]Finder_Page, context.temp_allocator)
	wanted := strings.to_lower(typed, context.temp_allocator)
	for page in FINDER_PAGES {
		if typed == "" || strings.contains(strings.to_lower(page.name, context.temp_allocator), wanted) {
			append(&pages, page)
		}
	}
	copies := ui.work.command != "" && (typed == "" || strings.contains("copy command", wanted))
	count := len(found) + len(pages) + (copies ? 1 : 0)
	picked := -1
	switch {
	case key_pressed(sdl.K_DOWN):
		f.at, f.moved = min(f.at + 1, count - 1), true
	case key_pressed(sdl.K_UP):
		f.at, f.moved = max(f.at - 1, 0), true
	case key_pressed(sdl.K_RETURN), key_pressed(sdl.K_KP_ENTER):
		picked = f.keys ? -1 : f.at
	}
	panel := clay.ID("finder")
	if ui.pressed && !clay.PointerOver(panel) {
		finder_close()
		ui.pressed = false
		return
	}
	if clay.UI(panel)({
		layout = {sizing = {fixed(FINDER_WIDTH), clay.SizingFit({max = ui.height - px(WORKBAR_HEIGHT + SPACE_2)})}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		floating = {attachTo = .Root, offset = {px(SPACE_2), px(WORKBAR_HEIGHT - SPACE_1)}, zIndex = 90},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}) {
		if row(SPACE_2) {
			if f.keys {
				heading("Keys")
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			} else if field("finder-query", &f.query, "Find a tool or a setting") {
				f.at = 0
			}
			if close_button("finder-close") {
				finder_close()
				return
			}
		}
		list := clay.ID("finder-list")
		if clay.UI(list)({
			layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			if f.keys {
				finder_keys_list()
				return
			}
			category := Maybe(presenters.Tool_Category){}
			for item, i in found {
				name, detail, purpose := "", "", ""
				switch what in item {
				case presenters.Tool_Link:
					info := &presenters.TOOLS[what.tool]
					name, purpose = info.name, info.summary
					if part, named := what.part.?; named {
						detail, purpose = presenters.TOOL_PARTS[part].choice, presenters.tool_part_purpose(part)
					}
					if typed == "" && category != info.category {
						category = info.category
						finder_group(presenters.TOOL_CATEGORIES[info.category].name)
					}
				case ^presenters.Setting:
					name = what.name
					detail = presenters.TOOLS[presenters.TOOL_PARTS[what.part].tool].name
				}
				if finder_row(i, name, detail, purpose) {
					picked = i
				}
			}
			if typed == "" {
				finder_group("Toolgun")
			}
			for page, i in pages {
				if finder_row(len(found) + i, page.name) {
					picked = len(found) + i
				}
			}
			if copies && finder_row(count - 1, "Copy command", act_key(.Copy_Command)) {
				picked = count - 1
			}
			if count == 0 {
				muted("Nothing by that name", SIZE_SMALL)
			}
		}
		if f.moved {
			f.moved = false
			rigger_reveal(list, clay.ID("finder-row", u32(f.at)))
		}
	}
	if ui.focus != query_id.id && !f.keys {
		ui.focus = query_id.id
	}
	if picked < 0 || picked >= count {
		return
	}
	finder_close()
	switch {
	case picked < len(found):
		switch what in found[picked] {
		case presenters.Tool_Link:
			tool_open_link(what)
		case ^presenters.Setting:
			setting_show(what)
		}
	case picked < len(found) + len(pages):
		show_main(pages[picked - len(found)].screen)
	case:
		copy_text(ui.work.command)
	}
}

@(private = "file")
finder_group :: proc(text: string) {
	if clay.UI()({layout = {sizing = {grow(), fixed(ROW_HEIGHT)}, padding = {pxu(SPACE_2), 0, pxu(SPACE_1), 0}, childAlignment = {y = .Center}}}) {
		label(text, ui.theme.text_muted, SIZE_SMALL, wrap = .None)
	}
}

@(private = "file")
finder_row :: proc(at: int, name: string, detail := "", purpose := "") -> bool {
	id := clay.ID("finder-row", u32(at))
	decl := list_row(id, finder.at == at)
	decl.cornerRadius = clay.CornerRadiusAll(px(CORNER))
	if clay.UI(id)(decl) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(0, purpose != "" ? 2 : 0), layoutDirection = .TopToBottom}}) {
			label(name, ui.theme.text, wrap = .None)
			if purpose != "" {
				label(elide(purpose, .Regular, pxu(SIZE_SMALL), px(FINDER_WIDTH - 2 * SPACE_2 - 2 * SPACE_2) - text_width(detail, .Regular, pxu(SIZE_SMALL))), ui.theme.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
		if detail != "" {
			label(detail, ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		}
	}
	return clicked(id)
}

@(private = "file")
finder_keys_list :: proc() {
	for info, a in ACTS {
		if a not_in ui.acts_asked {
			continue
		}
		if clay.UI()({layout = {sizing = {grow(), fixed(ROW_HEIGHT)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}}}) {
			label(info.what, ui.theme.text, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			label(act_key(a), ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		}
	}
}

// Opens the tool with a setting in sight and under the keys.
setting_show :: proc(s: ^presenters.Setting) {
	tool_open(s.part)
	w := &windows[TOOL_WINDOW[s.part]]
	if s.control != "" {
		w.seek = {control = clay.ID(s.control).id, frames = 90}
	}
	if s.section != "" {
		w.seek.section = clay.ID(s.section).id
	}
	#partial switch s.part {
	case .Retargeter:
		retarget_page_show(s.page)
	case .Rigger:
		rigger_page_show(s.page)
	case .Weapon_Importer:
		weapon_page_show(s.page)
	}
	w.again = true
}

// After a frame's layout: brings what is looked for into sight.
seek_frame_end :: proc() {
	s := &ui.seek
	if s.frames == 0 {
		return
	}
	s.frames -= 1
	ui.again = true
	for id in ui.order {
		if id == s.control {
			rigger_reveal(ui.work.side, {id = id})
			ui.focus, ui.keyed = id, true
			// Once more when it has come to where it stays.
			s.frames = min(s.frames, 1)
			return
		}
	}
}

// ---- the project ------------------------------------------------------------------------------

// Which project the tools work in, at the right end of every bar, and the way
// to another.
project_chip :: proc() {
	s := &app.project
	open := s.path != ""
	names := make([dynamic]string, context.temp_allocator)
	folders := make([dynamic]string, context.temp_allocator)
	paths := make([dynamic]string, context.temp_allocator)
	here := s.chip_in == ui.kind && s.chip_open
	if here {
		if recent := app.projects.recent; recent != nil {
			for r in recent.rows {
				if r.path != s.path && r.error == "" {
					append(&names, project_title(r))
					append(&folders, project_folder_name(r.path))
					append(&paths, r.path)
				}
			}
		}
	}
	append(&names, "Open a project…")
	if open {
		append(&names, "Its page", "Close it")
	}
	title := s.shown != nil && s.shown.ok ? project_title(s.shown.project) : s.title
	face := !open ? "No project" : title != "" ? title : "Opening…"
	picked := -1
	width := min(f32(160), text_width(elide(face, .Regular, pxu(SIZE_SMALL), px(120)), .Regular, pxu(SIZE_SMALL)) / ui.scale + 40)
	was := here
	field_shared(&s.switching.find)
	changed := choice_menu(&s.switching, "project-chip", &here, names[:], &picked, width, folders[:], face, 240)
	if here != was {
		s.chip_open, s.chip_in = here, ui.kind
	}
	if !here && hovered(clay.ID("project-chip")) {
		tooltip(open ? s.path : "Connect your s&box project: its models, sounds and surfaces are then suggested, and files are saved into it.", open ? .Mono : .Regular)
	}
	if !changed {
		return
	}
	s.chip_open = false
	// It is the main window's: a tool's memory goes with its window.
	from := ui
	switch picked {
	case len(paths):
		app.project.asking = nil
		dialog_open_file(.Open_Project)
	case len(paths) + 1:
		show_main(.Project)
	case len(paths) + 2:
		ui = &windows[.Main]
		context = ui.ctx
		project_close()
	case:
		ui = &windows[.Main]
		context = ui.ctx
		s.switched = true
		project_load(paths[picked])
	}
	ui = from
	ui.again = true
}

// The s&box editor on its way from one project to another: what it does, and
// how to stop it.
project_moving :: proc() {
	s := &app.project
	note, action := "", ""
	held := s.moving != nil && sync.atomic_load(&s.moving.switching.held)
	if !held {
		s.held_at = ui.last_frame
	}
	switch {
	case held:
		note, action = "Movie Maker has a change that is not applied.", "Close anyway"
	case s.moving != nil && sync.atomic_load(&s.moving.switching.started):
		note = "Starting s&box…"
	case s.moving != nil && job_slow(s.moving, 500):
		note, action = fmt_tprint("Closing ", s.moving.title, " in s&box…"), "Leave it open"
		if s.moving.folder == project_directory() {
			note, action = fmt_tprint("Opening ", s.moving.title, " again once s&box has closed…"), "Do not open"
		}
	case s.moving == nil:
		note = s.unmoved
	}
	if note == "" {
		return
	}
	if clay.UI(clay.ID("project-moving"))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = ui.theme.info_surface,
	}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(note, ui.theme.text, SIZE_SMALL)
		}
		if action != "" && button("project-moving-stop", action) {
			switch {
			case !held:
				job_drop(&s.moving)
			case answer_counts(s.held_at):
				// The button said "Leave it open" until now.
				sync.atomic_store(&s.moving.switching.anyway, true)
			}
		}
	}
}
