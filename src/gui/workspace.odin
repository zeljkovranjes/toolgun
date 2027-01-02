package main

import "core:fmt"
import "core:path/filepath"

import sdl "vendor:sdl3"

import "../presenters"
import clay "../vendor/clay"

// The interrupted state of a tool stays in its own SDL window. Tabs raise it
// rather than reopening the file or starting another copy of its jobs.
Workspace :: struct {
	tree: bool,
	message, command: string,
	// The file the tool has open (work_file).
	file: string,
	level: Glyph,
	fps_elapsed: f32,
	frames, fps: int,
	editing: u32,
	number: Field,
	dock_width: f32,
	dock_dragging: bool,
	dock_origin: f32,
	// The settings that scroll, for what is looked for in them.
	side: clay.ElementId,
	// foot_state has shown the message.
	said: bool,
	// The main button that is off, 0 for none.
	off: u32,
	// It was off and the foot did not say why.
	silent: bool,
	view_open, reset_view: bool,
	// The result whose notes are open.
	details: u32,
	// The list that is open in place of the settings (side_page).
	page: u32,
}

// The room a page or a tool has: the main window's own list is beside it.
workspace_width :: proc() -> f32 {
	return ui.width / ui.scale - (ui.kind == .Main ? SIDEBAR_WIDTH : 0)
}

main_content_width :: proc() -> f32 {
	return workspace_width() - 2 * SPACE_4
}

// Whether a tool's list has room in a dock of its own beside the view: from
// 1,120 px (240 of list, 560 of view, 320 of settings).
work_docks :: proc() -> bool {
	return workspace_width() >= LIST_WIDTH + PANEL_WIDTH + 560
}

// The viewport gets all spare space. Keep the chosen width even if the
// window temporarily becomes too narrow to honour it.
work_dock_width :: proc() -> f32 {
	preferred := ui.work.dock_width
	return clamp(preferred == 0 ? f32(PANEL_WIDTH) : preferred, PANEL_MIN, clamp(workspace_width() - 324, PANEL_MIN, 640))
}

// The edge of the settings: drag it, or double-click for the usual width.
@(private = "file")
work_dock_splitter :: proc() {
	w := &ui.work
	id := clay.ID("work-dock-split")
	over := hovered(id)
	if over || w.dock_dragging {
		pointer_shape(.EW_RESIZE)
	}
	if over && ui.pressed {
		w.dock_dragging = !ui.double
		w.dock_origin = work_dock_width() + ui.pointer.x / ui.scale
		if ui.double {
			w.dock_width = 0
			ui.again = true
		}
	}
	if w.dock_dragging {
		if ui.down && !ui.inert {
			w.dock_width = clamp(w.dock_origin - ui.pointer.x / ui.scale, PANEL_MIN, 640)
		} else {
			w.dock_dragging = false
		}
	}
	if clay.UI(id)({
		layout = {sizing = {fixed(4), grow()}},
		backgroundColor = over || w.dock_dragging ? ui.theme.accent : ui.theme.background,
	}) {}
}

// A tool's list, on the left. A list in it that scrolls by itself takes
// scroll = false.
list_panel :: proc(scroll := true) -> clay.ElementDeclaration {
	d := clay.ElementDeclaration {
		layout = {sizing = {fixed(LIST_WIDTH), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = ui.theme.surface,
	}
	if scroll {
		d.clip = {vertical = true, childOffset = clay.GetScrollOffset()}
	}
	return d
}

// A tool's settings, on the right: what scrolls is in side_scroll, and under
// it side_foot holds what the tool is for, always in sight.
@(deferred_none = clay._CloseElement)
side_panel :: proc(id: string) -> bool {
	work_dock_splitter()
	clay._OpenElementWithId(clay.ID(id))
	clay.ConfigureOpenElement({
		layout = {sizing = {fixed(work_dock_width()), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = ui.theme.surface,
	})
	return true
}

@(deferred_none = clay._CloseElement)
side_scroll :: proc(id: string, index: u32 = 0) -> bool {
	eid := clay.ID(id, index)
	ui.work.side = eid
	clay._OpenElementWithId(eid)
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	})
	return true
}

// A list that has no room beside the view: a row in the settings that says what
// is chosen, and a page of its own in their place once it is opened. if
// side_page(ID, TITLE) { the list } else if side_scroll(…) { side_page_row(…) … }.
@(deferred_out = side_page_end)
side_page :: proc(id, title: string, there := true) -> bool {
	w := &ui.work
	if !there || w.page != clay.ID(id).id || work_docks() && !ui.hide_tree {
		return false
	}
	clay._OpenElementWithId(clay.ID(id, 1))
	clay.ConfigureOpenElement({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}})
	if row() {
		if link(id, fmt_tprint("‹ ", title), 2) || act(.Close) {
			w.page = 0
			ui.again = true
		}
	}
	return true
}

@(private = "file")
side_page_end :: proc(open: bool) {
	if open {
		clay._CloseElement()
	}
}

// Steps by the arrow keys, without opening it.
side_page_row :: proc(id, title, value: string) -> (step: int) {
	t := ui.theme
	eid := clay.ID(id)
	focused := focusable(eid)
	if clicked(eid) || focused && key_pressed(sdl.K_RETURN) {
		focus_on(eid)
		ui.work.page = eid.id
		ui.again = true
	}
	if focused {
		step = key_pressed(sdl.K_DOWN) ? 1 : key_pressed(sdl.K_UP) ? -1 : 0
	}
	if clay.UI(eid)({
		layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = action_fill(eid, false, t.widget),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = action_focus(focused),
	}) {
		label(title, t.text, SIZE_SMALL, .Semibold, .None)
		name := clay.ID(id, 3)
		if clay.UI(name)({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
			if room := element_width(name); room > 0 {
				label(elide_middle(value, .Regular, pxu(SIZE_SMALL), room), t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
		rail_icon(.Right, t.text_muted, 10)
	}
	return
}

@(deferred_none = clay._CloseElement)
side_foot :: proc() -> bool {
	clay._OpenElementWithId(clay.ID("side-foot"))
	clay.ConfigureOpenElement({
		// Never so tall that it pushes its own button out.
		layout = {sizing = {grow(), clay.SizingFit({max = ui.height * .55})}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		border = {color = ui.theme.border, width = {top = 1}},
	})
	return true
}

// What a tool says of its work (work_status): why its button is off, what runs
// or what went wrong, in one place over the button.
foot_state :: proc(busy := false) {
	w := &ui.work
	w.said = true
	switch shot.foot {
	case .Own:
	case .Progress:
		_ = foot_work("sweep-work", "Saving clip", 41, 2000)
		return
	case .Result:
		_ = result_notice("sweep-result", true, "1,986 clips in a_model_with_a_very_long_name_that_has_to_be_shortened.vmdl, 14 not", "/tmp/a_model.vmdl", {"One thing to know about it.", "And another."}, {.Anim_Check, .Publish})
	case .Error:
		_ = result_notice("sweep-error", false, SWEEP_ERROR)
	}
	if w.message == "" {
		return
	}
	if row(SPACE_2) {
		switch {
		case w.level != .None:
			glyph(w.level, SIZE_SMALL)
		case busy:
			glyph(.Spinner, SIZE_SMALL)
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(w.message, w.level == .None ? ui.theme.text_muted : ui.theme.text, SIZE_SMALL)
		}
	}
}

// Long work in the foot, in place of its button: how far it is, and a way to
// stop it. Gives whether that was pressed.
foot_work :: proc(id, text: string, done, total: int) -> (stop: bool) {
	ui.work.said = true
	if row(SPACE_2) {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			line := text
			if total > 1 {
				line = fmt.tprintf("%s %s of %s", text, presenters.thousands(min(done + 1, total)), presenters.thousands(total))
			} else if done > 0 {
				line = fmt.tprintf("%s, %s done", text, presenters.thousands(done))
			}
			label(line, ui.theme.text, SIZE_SMALL, wrap = .None)
		}
		stop = link(id, "Stop", size = SIZE_SMALL) || act_cancel()
		act_tip(clay.ID(id), .Close)
	}
	progress_bar(total > 1 ? done * 1000 / total : -1)
	return
}

// The strip over a view, or under it.
view_strip :: proc(bottom := false) -> clay.ElementDeclaration {
	return {
		layout = {sizing = {grow(), clay.SizingFit({min = px(VIEW_STRIP_HEIGHT)})}, padding = pad(SPACE_2, SPACE_1), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = ui.theme.surface,
	}
}

// What a view shows, in a menu at the end of its strip: the tool's own layers,
// then what every view has. if view_menu() { the tool's layers }.
@(deferred_out = view_menu_end)
view_menu :: proc() -> (open: bool) {
	w := &ui.work
	if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
	id, panel := clay.ID("view-menu"), clay.ID("view-menu-panel")
	ui.menu_open ||= w.view_open
	if w.view_open && (ui.menu_esc || ui.pressed && !hovered(panel) && !hovered(id)) {
		w.view_open = false
	}
	if dropdown_button(id, "View") {
		w.view_open = !w.view_open
	}
	if !w.view_open {
		return false
	}
	clay._OpenElementWithId(panel)
	clay.ConfigureOpenElement(menu_panel(id, right = true))
	return true
}

@(private = "file")
view_menu_end :: proc(open: bool) {
	if !open {
		return
	}
	w := &ui.work
	if check("view-wireframe", "Wireframe", &ui.wireframe) {
		ui.again = true
	}
	if ui.kind == .Rigger || ui.kind == .Retarget && !app.retarget.duo.on {
		_ = check("view-graphite", "Plain shading", &ui.graphite, hint = "One grey material in place of the model's own")
	}
	if w.tree {
		left := !ui.hide_tree
		if check("view-left", "List on the left", &left) {
			ui.hide_tree = !left
		}
	}
	if button("view-reset", "Reset view") {
		w.reset_view, w.view_open = true, false
		ui.again = true
	}
	if hovered(clay.ID("view-reset")) {
		tooltip(act_key(.Reset_View), .Regular)
	}
	clay._CloseElement()
}

// Whether the view is asked to go back to how it opened.
view_reset_asked :: proc() -> bool {
	asked := ui.work.reset_view || act(.Reset_View)
	ui.work.reset_view = false
	return asked
}

// A menu under what opens it, over everything else.
menu_panel :: proc(opener: clay.ElementId, right := false) -> clay.ElementDeclaration {
	t := ui.theme
	return {
		layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		floating = {
			attachTo = .ElementWithId, parentId = opener.id, zIndex = 30, offset = {0, px(2)},
			attachment = right ? {element = .RightTop, parent = .RightBottom} : {element = .LeftTop, parent = .LeftBottom},
		},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}
}

// One thing to do in a menu, over its whole width.
menu_item :: proc(id, text: string) -> (activated: bool) {
	eid := clay.ID(id)
	focused := focusable(eid)
	activated = clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE))
	row := list_row(eid, false)
	row.layout.sizing.height = fixed(ROW_HEIGHT)
	row.border = action_focus(focused)
	if clay.UI(eid)(row) {
		label(text, ui.theme.text, SIZE_SMALL, wrap = .None)
	}
	return
}

work_tree_toggle :: proc() {
	ui.work.tree = true
}

work_status :: proc(message: string, level: Glyph = .None) {
	ui.work.message, ui.work.level = message, level
}

// A line that passes, and when it was first drawn.
Passing_Line :: struct {
	text:  rawptr,
	since: u64,
}

@(private = "file")
LINE_STAYS :: 2000

// A line about a file that did not open, over another that is open still: it
// goes with the next click or key, as what is done then is done to the other.
// True as it goes. Call it after the line is drawn.
line_passes :: proc(text: ^string) -> bool {
	if text^ == "" {
		return false
	}
	line := Passing_Line{raw_data(text^), sdl.GetTicks()}
	for l in ui.last_lines {
		if l.text == line.text {
			line.since = l.since
			break
		}
	}
	append(&ui.lines, line)
	// Long enough to be read: the click that made it does not take it away again.
	if ui.inert || !(ui.released || len(ui.keys) > 0) || sdl.GetTicks() - line.since < LINE_STAYS {
		return false
	}
	text^ = ""
	return true
}

work_command :: proc(command: string) {
	ui.work.command = command
}

workspace_frame :: proc(delta: f32) {
	w := &ui.work
	// Only measure consecutive redraws. Idle windows block on SDL events.
	if delta > 0.08 {
		w.fps_elapsed, w.frames, w.fps = 0, 0, 0
	} else if delta > 0 {
		w.fps_elapsed += delta
		w.frames += 1
		if w.fps_elapsed >= 0.4 {
			w.fps = int(f32(w.frames) / w.fps_elapsed + 0.5)
			w.fps_elapsed, w.frames = 0, 0
		}
	}
	work_status("")
	w.command, w.said, w.off = "", false, 0
	tree := w.tree
	modal := ui.kind == .Main && (app.setup.open || app.update.open) ||
	         ui.kind == .Retarget && (clip_editor_shown() || smartport_shown() || mocap_panel.open || actionmesh_panel.open) ||
	         ui.kind == .Arm && (arm_mapping_shown() || arm_preview_shown())
	if !modal {
		finder_keys()
	}
	ui.play_asked = ui.play_next || !modal && !ui.keyed && !ui.text_input && w.editing == 0 && key_pressed(sdl.K_SPACE)
	ui.play_next = false
	if clay.UI(clay.ID("workstation"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}}) {
		if ui.kind == .Main {
			if _, go := under(modal || app.self_update.open || finder_shown()); go {
				project_moving()
			}
		}
		w.tree = false
		if _, go := under(finder_shown()); go {
			if clay.UI()({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}}) {
				window_content()
			}
		}
		if ui.window != nil && w.message != "" && !w.said && w.level != .None {
			if _, go := under(modal); go {
				work_footer()
			}
		}
		finder_popup()
	}
	ui.again ||= tree != w.tree
	if w.editing != ui.focus {
		w.editing = 0
	}
	w.silent = w.off != 0 && (w.message == "" || !w.said)
	// Commands and status can be strings in the current frame's scratch arena.
	w.message = ""
}

show_main :: proc(screen: Screen) {
	context = windows[.Main].ctx
	if ui.kind != .Main && !launcher_open() {
		return
	}
	go(screen)
	windows[.Main].again = true
}

// The bar at the top of a window: which tool it is and the way to another,
// its parts, then what the tool opens (work_file) and, on the right, the
// project. if workbar() { Open…, work_file, what else the tool can do }.
@(deferred_none = workbar_end)
workbar :: proc() -> bool {
	clay._OpenElement()
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), fixed(WORKBAR_HEIGHT)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}, childGap = pxu(SPACE_2)},
		backgroundColor = ui.theme.background,
	})
	if ui.kind != .Main {
		finder_button()
		tool_parts_switch()
	}
	return true
}

@(private = "file")
workbar_end :: proc() {
	project_chip()
	clay._CloseElement()
}

// What a tool has open, by its name; all of its path once the pointer rests on
// it. Takes the room there is, so what follows is on the right.
work_file :: proc(path: string, otherwise := "") {
	t := ui.theme
	ui.work.file = path
	eid := clay.ID("work-file")
	if clay.UI(eid)({layout = {sizing = {grow(), grow()}, childAlignment = {y = .Center}}, clip = {horizontal = true}}) {
		name := path != "" ? filepath.base(path) : otherwise
		// The tip is about the name, not about the empty room beside it.
		named := clay.ID("work-file", 1)
		if room := element_width(eid); name != "" && room > 0 {
			if clay.UI(named)({layout = {sizing = {fit(), fit()}}}) {
				label(elide_middle(name, .Regular, pxu(SIZE_BODY), room), path != "" ? t.text : t.text_muted, wrap = .None)
			}
		}
		if path != "" && hovered(named) {
			tooltip(path)
		}
	}
}

// What the main window does, or a tool without a foot says.
@(private = "file")
work_footer :: proc() {
	w := &ui.work
	if clay.UI(clay.ID("work-status"))({
		layout = {sizing = {grow(), fixed(STATUS_HEIGHT)}, childAlignment = {y = .Center}, padding = pad(SPACE_3, 0), childGap = pxu(SPACE_2)},
		backgroundColor = ui.theme.background,
	}) {
		if w.level != .None {
			glyph(w.level, SIZE_SMALL)
		}
		status_text("work-operation", w.message, .Regular)
	}
}

status_text :: proc(id: string, s: string, font: Font) {
	eid := clay.ID(id)
	if clay.UI(eid)({layout = {sizing = {grow(), grow()}, childAlignment = {y = .Center}}, clip = {horizontal = true}}) {
		if s != "" {
			shown := elide(s, font, pxu(SIZE_SMALL), element_width(eid))
			label(shown, ui.theme.text_muted, SIZE_SMALL, font, .None)
			if shown != s && hovered(eid) {
				tooltip(s, font)
			}
		}
	}
}

// A tool without a file: what to drop, what it reads and the button that opens
// one, in the middle of its view.
empty_view :: proc(id, title, reads: string, ask: Dialog, folder := false, other := "", other_note := "") -> (asked: bool) {
	t := ui.theme
	if clay.UI(clay.ID(id))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.viewport,
	}) {
		if part, is_tool := window_part(ui.kind).?; is_tool {
			label(presenters.tool_part_purpose(part), t.text, SIZE_TITLE, .Semibold)
		}
		label(title, t.text)
		label(reads, t.text_muted, SIZE_SMALL)
		open := clay.ID(id, 1)
		if button(id, "Open…", .Primary, index = 1) {
			if folder {
				dialog_open_folder(ask)
			} else {
				dialog_open_file(ask)
			}
		}
		act_tip(open, .Open)
		if other != "" {
			if clay.UI()({layout = {sizing = {fit(), fixed(SPACE_2)}}}) {}
			asked = button(id, other, index = 2)
			label(other_note, t.text_muted, SIZE_SMALL)
		}
	}
	return
}

// A line in the middle of a view that has nothing to show yet.
view_says :: proc(text: string) {
	if clay.UI()({layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}}, backgroundColor = ui.theme.viewport}) {
		muted(text)
	}
}

// The button at the top left that opens a tool's file, and its project's list.
open_button :: proc(id: string, ask: Dialog, list: Maybe(Model_List_Id) = nil, text := "Open…") {
	if button(id, text) {
		dialog_open_file(ask)
	}
	act_tip(clay.ID(id), .Open)
	if l, has := list.?; has {
		model_list_button(l)
	}
}

// Where a tool saves, over its button: into the model that is open, where that
// can be (mode), or as a new one.
save_place :: proc(id: string, f: ^Field, ask: Dialog, mode: ^int = nil, name := "Save as") -> (changed: bool) {
	if mode != nil {
		if property_row("Save") {
			at := mode^
			if choices(fmt_tprint(id, "-mode"), {"In this model", "As a new one"}, &at) {
				mode^ = at
				changed = true
			}
		}
		tip("The model is backed up first. A new one goes into the same project and uses this one as its base.")
		if mode^ == 0 {
			return
		}
	}
	if property_row(name) {
		changed |= suggest_field(id, f, .Save_Path)
		if button(fmt_tprint(id, "-choose"), "…") {
			dialog_save_file(ask)
		}
		if hovered(clay.ID(fmt_tprint(id, "-choose"))) {
			tooltip("Choose a place", .Regular)
		}
	}
	return
}

// Undo and Redo, at the right of the bar in every tool that has them.
undo_buttons :: proc(back, on: bool) -> (undo, redo: bool) {
	// Nothing to take back: nothing to read.
	if !back && !on {
		return
	}
	undo = button("work-undo", "Undo", enabled = back)
	act_tip(clay.ID("work-undo"), .Undo)
	redo = button("work-redo", "Redo", enabled = on)
	act_tip(clay.ID("work-redo"), .Redo)
	return
}
