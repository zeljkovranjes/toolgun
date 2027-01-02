package main

import "core:fmt"
import "core:strings"

import sdl "vendor:sdl3"

import clay "../vendor/clay"

// The Animation check window: a model whose clips `toolgun anim check` looks
// through.

Anim_Check_State :: struct {
	// The model opened.
	path: string,
}

anim_check_open_window :: proc() {
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Anim_Check, "toolgun · Animation check", size, {720, 480}) {
		return
	}
	if windows[.Anim_Check].focus == 0 {
		windows[.Anim_Check].focus = clay.ID("anim-open").id
	}
}

anim_check_window_closed :: proc() {
	app.anim_check = {}
}

anim_check_open_file :: proc(path: string) {
	app.anim_check.path = strings.clone(path, windows[.Anim_Check].ctx.allocator)
	windows[.Anim_Check].again = true
}

anim_check_window :: proc() {
	s := &app.anim_check
	if !ui.dragging && len(ui.drops) > 0 {
		anim_check_open_file(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	if key_pressed(sdl.K_O, CTRL) {
		dialog_open_file(.Anim_Check_Model)
	}
	t := ui.theme
	if clay.UI(clay.ID("anim-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		if workbar(s.path) {
			if button("anim-open", "Open…") {
				dialog_open_file(.Anim_Check_Model)
			}
		}
		if s.path != "" {
			work_command(fmt.tprintf("toolgun anim check %q", s.path))
		}
		if clay.UI(clay.ID("anim-main"))({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = ui.dragging ? t.selection : t.viewport,
		}) {
			muted(s.path == "" ? "Drop a model to check its clips." : "Copy the command below to check its clips.")
		}
	}
}
