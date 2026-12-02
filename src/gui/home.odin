package main

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import clay "../vendor/clay"

HOME_DROP_WIDTH :: 440
HOME_DROP_HEIGHT :: 150

// The front page, centred in the window: drop a project on it, make a new one or
// open one from disk. A project dropped on any screen opens the same way.
home_screen :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("home"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_6, SPACE_6), childGap = pxu(SPACE_4), childAlignment = {x = .Center, y = .Center}, layoutDirection = .TopToBottom},
	}) {
		if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_1), childAlignment = {x = .Center}, layoutDirection = .TopToBottom}}) {
			label("toolgun", t.text, SIZE_DISPLAY, .Semibold, .None)
			if engine, ok := app.engine.?; ok {
				label(fmt_tprint("s&box ", presenters.version_text(engine), ", ", domain.engine_source_name(engine.source)), t.text_muted, SIZE_SMALL, .Mono, .None)
			} else if app.install.lookup != nil {
				label("Looking for s&box…", t.text_muted, SIZE_SMALL, wrap = .None)
			} else {
				label("No s&box install", t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}

		// The drop area; a click opens the file picker instead.
		id := clay.ID("home-drop")
		focused := focusable(id)
		if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
			focus_on(id)
			dialog_open_file(.Open_Project)
		}
		over := ui.dragging || hovered(id)
		edge := clay.BorderElementConfig{color = t.border_strong, width = clay.BorderOutside(1)}
		if ui.dragging {
			edge = {color = t.accent, width = clay.BorderOutside(pxu(FOCUS_RING))}
		} else if focused {
			edge = {color = t.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
		}
		if clay.UI(id)({
			layout = {sizing = {fixed(HOME_DROP_WIDTH), fixed(HOME_DROP_HEIGHT)}, childGap = pxu(SPACE_1), childAlignment = {x = .Center, y = .Center}, layoutDirection = .TopToBottom},
			backgroundColor = over ? t.selection : t.surface,
			cornerRadius = clay.CornerRadiusAll(px(CORNER * 2)),
			border = edge,
		}) {
			label(ui.dragging ? "Drop to open" : "Drop a project here", t.text, SIZE_BODY, .Semibold, .None)
			label("a .sbproj file or a project folder", t.text_muted, SIZE_SMALL, wrap = .None)
		}

		// Rows fit their content, so the column centres them.
		if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
			if button("home-new", "New project", .Primary, app.engine != nil) {
				go(.New_Project)
			}
			if button("home-open", "Open project…") {
				dialog_open_file(.Open_Project)
			}
		}

		if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_4), childAlignment = {y = .Center}}}) {
			if link("home-projects", "Projects", size = SIZE_SMALL) {
				go(.Projects)
			}
			if link("home-doctor", "Doctor", size = SIZE_SMALL) {
				go(.Doctor)
			}
			if link("home-install", "Install", size = SIZE_SMALL) {
				go(.Install)
			}
		}
	}
}
