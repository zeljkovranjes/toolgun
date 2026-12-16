package main

import "core:fmt"
import "core:path/filepath"

import sdl "vendor:sdl3"

import "../presenters"
import clay "../vendor/clay"

// The interrupted state of a tool stays in its own SDL window. Tabs raise it
// rather than reopening the file or starting another copy of its jobs.
Workspace :: struct {
	tree, viewport: bool,
	message, detail, command: string,
	level: Glyph,
	fps_elapsed: f32,
	frames, fps: int,
	editing: u32,
	number: Field,
}

workspace_width :: proc() -> f32 {
	return ui.width / ui.scale - RAIL_WIDTH
}

main_content_width :: proc() -> f32 {
	width := workspace_width()
	return width - 2 * SPACE_4 - (width >= 840 && !ui.hide_tree ? SIDEBAR_WIDTH : 0)
}

work_tree_toggle :: proc() {
	ui.work.tree = true
}

work_viewport :: proc() {
	ui.work.viewport = true
}

work_status :: proc(message: string, detail: string = "", level: Glyph = .None) {
	ui.work.message, ui.work.detail, ui.work.level = message, detail, level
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
	w.command = ""
	tree, viewport := w.tree, w.viewport
	modal := ui.kind == .Main && (app.setup.open || app.update.open) ||
	         ui.kind == .Retarget && (clip_editor_shown() || smartport_shown()) ||
	         ui.kind == .Arm && (arm_mapping_shown() || arm_preview_shown())
	if clay.UI(clay.ID("workstation"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}}) {
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			ui.inert = modal
			mode_rail()
			w.tree = false
			w.viewport = ui.kind == .Face || ui.kind == .Lod || ui.kind == .Ragdoll || ui.kind == .Weapon || ui.kind == .Arm && arm_preview_shown()
			if clay.UI()({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}}) {
				window_content()
			}
		}
		if ui.window != nil {
			ui.inert = modal
			work_footer()
		}
		ui.inert = false
	}
	ui.again ||= tree != w.tree || viewport != w.viewport
	if w.editing != ui.focus {
		w.editing = 0
	}
	// Commands and status can be strings in the current frame's scratch arena.
	w.command, w.message, w.detail = "", "", ""
}

show_main :: proc(screen: Screen) {
	go(screen)
	windows[.Main].again = true
	if ui.kind != .Main && shot.path == "" {
		_ = sdl.RaiseWindow(windows[.Main].window)
	}
}

@(private = "file")
work_tab :: proc(name: string, current: bool) -> bool {
	id := clay.ID(name, 0x746162)
	focused := focusable(id)
	t := ui.theme
	if clay.UI(id)({
		layout = {sizing = {fit(), grow()}, padding = pad(SPACE_3, 0), childAlignment = {y = .Center}},
		backgroundColor = current ? t.selection : hovered(id) ? t.hover : clay.Color{},
		border = action_focus(focused),
	}) {
		label(name, current || hovered(id) ? t.text : t.text_muted, SIZE_BODY, current ? .Semibold : .Regular, .None)
	}
	if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		focus_on(id)
		return true
	}
	return false
}

@(deferred_none = clay._CloseElement)
workbar :: proc(path: string = "") -> bool {
	t := ui.theme
	clay._OpenElement()
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), fixed(WORKBAR_HEIGHT)}, padding = {0, pxu(SPACE_2), 0, 0}, childAlignment = {y = .Center}, childGap = pxu(SPACE_1)},
		backgroundColor = t.surface,
	})
	wide := workspace_width() >= 880
	if ui.kind == .Main || wide {
		if work_tab("toolgun", ui.kind == .Main && app.screen != .Tools) {
			show_main(.Home)
		}
	}
	if wide || ui.kind == .Rigger || ui.kind == .Retarget || ui.kind == .Main {
		if work_tab("Retargeter", ui.kind == .Retarget) {
			tool_open(.Retargeter)
		}
		if work_tab("Rigger", ui.kind == .Rigger) {
			tool_open(.Rigger)
		}
	}
	if work_tab("Assets", ui.kind == .Main && app.screen == .Tools) {
		show_main(.Tools)
	}
	if ui.kind != .Main && ui.kind != .Rigger && ui.kind != .Retarget {
		_ = work_tab(presenters.TOOLS[window_tool(ui.kind)].name, true)
	}
	crumb := path
	if crumb == "" && ui.kind == .Main && app.screen != .Home && app.screen != .Tools {
		crumb = screen_name(app.screen)
	}
	eid := clay.ID("workspace-path")
	if clay.UI(eid)({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}}, clip = {horizontal = true}}) {
		if crumb != "" {
			width := element_width(eid) - 2 * px(SPACE_2)
			if width > 0 {
				label(elide(crumb, .Regular, pxu(SIZE_SMALL), width, from_start = true), t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if hovered(eid) {
				tooltip(crumb)
			}
		}
	}
	return true
}

@(private = "file")
work_footer :: proc() {
	t := ui.theme
	w := &ui.work
	if clay.UI(clay.ID("work-status"))({
		layout = {sizing = {grow(), fixed(STATUS_HEIGHT)}, childAlignment = {y = .Center}, padding = pad(SPACE_3, 0), childGap = pxu(SPACE_2)},
	}) {
		if w.message != "" && w.level != .None {
			glyph(w.level, SIZE_SMALL)
		} else if ui.busy {
			if clay.UI()({layout = {sizing = {fixed(6), fixed(6)}}, backgroundColor = t.accent, cornerRadius = clay.CornerRadiusAll(px(3))}) {}
		}
		message := w.message
		if message == "" && ui.dragging {
			message = "Drop to open"
		}
		if message == "" && ui.kind == .Main {
			if app.project.opening != nil {
				message = fmt_tprint("Opening ", filepath.base(app.project.path), "…")
			} else if app.setup.running != nil || app.update.running != nil {
				message = "Updating s&box…"
			} else if app.install.lookup != nil && !job_done(app.install.lookup) {
				message = "Looking for s&box…"
			} else if app.screen == .Home {
				message = "Ctrl+O  Open project     Ctrl+N  New project"
			}
		}
		status_text("work-operation", message, .Regular)
		if w.detail != "" {
			label(elide(w.detail, .Mono, pxu(SIZE_SMALL), ui.width * 0.30), t.text_muted, SIZE_SMALL, .Mono, .None)
		}
		if w.viewport && w.fps > 0 && show_stats && (ui.down || ui.again) {
			label(fmt.tprintf("%d fps", w.fps), t.text_muted, SIZE_SMALL, .Mono, .None)
		}
		if engine, ok := app.engine.?; ok && ui.kind != .Main {
			label(fmt_tprint("s&box ", presenters.version_text(engine)), t.text_muted, SIZE_SMALL, .Mono, .None)
		}
		if w.command != "" {
			if link("work-copy", "Copy command", size = SIZE_SMALL, plain = true) {
				copy_text(w.command)
			}
			if hovered(clay.ID("work-copy")) {
				tooltip(w.command)
			}
		}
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
