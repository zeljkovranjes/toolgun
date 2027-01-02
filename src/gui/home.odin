package main

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The drop target includes everything on Home, including the recent projects.
// Keep the install anchored independently so it never shifts the drop prompt.
home_screen :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("home"))({layout = {sizing = {grow(), grow()}}}) {
		edge: clay.BorderElementConfig
		if ui.dragging {
			edge = {color = t.accent, width = clay.BorderOutside(pxu(FOCUS_RING))}
		}
		if clay.UI(clay.ID("home-drop"))({
			layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_4), childAlignment = {x = .Center, y = .Center}, layoutDirection = .TopToBottom},
			backgroundColor = ui.dragging ? t.selection : t.background,
			border = edge,
		}) {
			toolgun_update_link()
			// The install in use and whether it is up to date, at the top right; the
			// details on hover, the full report on click.
			version_id, popup_id := clay.ID("home-version"), clay.ID("home-popup")
			if clicked(version_id) || clicked(popup_id) {
				if update_needed() || app.update.running != nil {
					update_open()
				} else {
					go(.Doctor)
				}
			}
			if clay.UI(version_id)({
				layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_3), childAlignment = {y = .Center}},
				floating = {attachTo = .Parent, attachment = {element = .RightTop, parent = .RightTop}, offset = {-px(SPACE_4), px(SPACE_3)}},
			}) {
				if engine, ok := app.engine.?; ok {
					label(fmt_tprint("s&box ", presenters.version_text(engine)), t.text_muted, SIZE_SMALL, .Regular, .None)
					home_update_status()
					// Open while the pointer is on the line or on the popup itself.
					if hovered(version_id) || hovered(popup_id) {
						home_update_popup(popup_id)
					}
				} else if app.install.lookup != nil {
					label("Looking for s&box…", t.text_muted, SIZE_SMALL, wrap = .None)
				} else {
					label("No s&box install", t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}

			if column(SPACE_1) {
				if clay.UI()({layout = {sizing = {grow(), fit()}, childAlignment = {x = .Center}}}) {
					label("toolgun", t.text, SIZE_DISPLAY, .Semibold, .None)
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}, childAlignment = {x = .Center}}}) {
					label(ui.dragging ? "Release to open" : "Drop a project folder or .sbproj anywhere", ui.dragging ? t.accent_text : t.text_muted, SIZE_BODY)
				}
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
				if link("home-retarget", "Retargeter", size = SIZE_SMALL) {
					tool_open(.Retargeter)
				}
				if link("home-rig", "Rigger", size = SIZE_SMALL) {
					tool_open(.Rigger)
				}
				if link("home-doctor", "Doctor", size = SIZE_SMALL) {
					go(.Doctor)
				}
				if link("home-install", "Install", size = SIZE_SMALL) {
					go(.Install)
				}
			}

			width := min(f32(480), workspace_width() - 2 * SPACE_4)
			needs_setup := app.engine == nil && app.install.lookup == nil && app.install.shown != nil
			if recent := app.projects.recent; recent != nil && len(recent.rows) > 0 {
				// Leave room for setup on a short window. All rows are in Projects.
				limit := 3
				if needs_setup {
					limit = ui.height / ui.scale < 600 ? 0 : 2
				}
				if limit > 0 {
					if clay.UI()({layout = {sizing = {fixed(width), fit()}, padding = {top = pxu(SPACE_3)}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}, border = {color = t.divider, width = {top = 1}}}) {
						section_label("Recent projects")
						recent_project_rows("home-recent", recent.rows[:min(limit, len(recent.rows))], width)
					}
				}
			}
			if needs_setup {
				if clay.UI()({layout = {sizing = {fixed(width), fit()}}}) {
					setup_offer("home-setup")
				}
			}
		}
	}
}

// Whether the install is up to date, in a few words, from the Doctor report the
// window reads at start.
@(private = "file")
home_update_status :: proc() {
	t := ui.theme
	s := &app.doctor
	switch {
	case app.update.running != nil && !job_done(app.update.running):
		// An update runs: how it goes, while its window is hidden too.
		state, permille := usecases.update_state(&app.update.running.update)
		severity(.Info, presenters.update_state_text(state, permille), SIZE_SMALL)
	case s.shown != nil && s.shown.report.upstream != nil:
		status := domain.update_status(s.shown.report)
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
		label("Checking for updates…", t.text_muted, SIZE_SMALL, wrap = .None)
	case s.shown != nil && s.shown.report.upstream_error != "":
		label("Updates not checked", t.text_muted, SIZE_SMALL, wrap = .None)
	}
}

HOME_POPUP_WIDTH :: 380

// The details under the status line while the pointer is over it: the install
// against upstream, and what to do about it.
@(private = "file")
home_update_popup :: proc(id: clay.ElementId) {
	t := ui.theme
	s := &app.doctor
	// The popup's top padding bridges the gap under the line, so the pointer can
	// move onto the popup without leaving both.
	if clay.UI(id)({
		layout = {sizing = {fit(), fit()}, padding = {top = pxu(SPACE_2)}},
		floating = {attachTo = .Parent, attachment = {element = .RightTop, parent = .RightBottom}, zIndex = 10},
	}) {
		if clay.UI()({
			layout = {sizing = {fixed(HOME_POPUP_WIDTH), fit()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			backgroundColor = t.raised,
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			if s.shown == nil {
				muted("Checking for updates…", SIZE_SMALL)
				return
			}
			report := s.shown.report
			key_values(presenters.update_rows(report, domain.update_status(report)), label_width = 72)
			// What to do, as Doctor says it.
			for problem in s.shown.problems {
				#partial switch problem.kind {
				case .Steam_Update, .Releases_Behind, .Checkout_Behind, .Unknown_Release, .Upstream_Unchecked:
					muted(problem.hint, SIZE_SMALL)
				}
			}
			if s.pending || s.full != nil {
				muted("Checking for updates…", SIZE_SMALL)
			}
			label(update_needed() ? "Click to update" : "Click for the full report", t.accent_text, SIZE_SMALL)
		}
	}
}

// Whether the report says there is an update to install: Steam has one ready,
// or the install is behind upstream.
update_needed :: proc() -> bool {
	s := &app.doctor
	if s.shown == nil {
		return false
	}
	status := domain.update_status(s.shown.report)
	return status.steam_pending || status.state == .Behind
}
