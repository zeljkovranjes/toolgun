package main

import "../domain"
import "../presenters"
import clay "../vendor/clay"

// The front page: the whole window is the drop area for a project, with New
// project and Open project… in its middle and the install in use at the top
// right. A project dropped on any screen opens the same way.
home_screen :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("home"))({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4)}}) {
		// No outline at rest; while files are dragged over the window, the accent.
		edge: clay.BorderElementConfig
		if ui.dragging {
			edge = {color = t.accent, width = clay.BorderOutside(pxu(FOCUS_RING))}
		}
		if clay.UI(clay.ID("home-drop"))({
			layout = {sizing = {grow(), grow()}, padding = pad(SPACE_6, SPACE_6), childGap = pxu(SPACE_4), childAlignment = {x = .Center, y = .Center}, layoutDirection = .TopToBottom},
			backgroundColor = ui.dragging ? t.selection : t.background,
			cornerRadius = clay.CornerRadiusAll(px(CORNER * 2)),
			border = edge,
		}) {
			// The install in use and how it compares with upstream, at the top right.
			if clay.UI()({
				layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_3), childAlignment = {y = .Center}},
				floating = {attachTo = .Parent, attachment = {element = .RightTop, parent = .RightTop}, offset = {-px(SPACE_4), px(SPACE_3)}},
			}) {
				if engine, ok := app.engine.?; ok {
					label(fmt_tprint("s&box ", presenters.version_text(engine), ", ", domain.engine_source_name(engine.source)), t.text_muted, SIZE_SMALL, .Mono, .None)
					home_update_status()
				} else if app.install.lookup != nil {
					label("Looking for s&box…", t.text_muted, SIZE_SMALL, wrap = .None)
				} else {
					label("No s&box install", t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}

			label("toolgun", t.text, SIZE_DISPLAY, .Semibold, .None)
			if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_1), childAlignment = {x = .Center}, layoutDirection = .TopToBottom}}) {
				label(ui.dragging ? "Drop to open" : "Drop a project anywhere here", t.text, SIZE_BODY, .Semibold, .None)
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
}

// The newest upstream version and whether the install is up to date, from the
// Doctor report the window reads at start.
@(private = "file")
home_update_status :: proc() {
	t := ui.theme
	s := &app.doctor
	upstream_read := s.shown != nil && s.shown.report.upstream != nil
	switch {
	case upstream_read:
		status := domain.update_status(s.shown.report)
		if latest := presenters.latest_text(status); latest != "" {
			label(latest, t.text_muted, SIZE_SMALL, .Mono, .None)
		}
		g := Glyph.Success
		switch {
		case status.state == .Behind || status.steam_pending:
			g = .Warning
		case status.state == .Not_Released || status.state == .Unknown:
			g = .Info
		}
		if words := presenters.update_text(status); words != "" {
			severity(g, words, SIZE_SMALL)
		}
	case s.pending || s.full != nil:
		label("checking for updates…", t.text_muted, SIZE_SMALL, wrap = .None)
	case s.shown != nil && s.shown.report.upstream_error != "":
		label("updates not checked", t.text_muted, SIZE_SMALL, wrap = .None)
	}
}
