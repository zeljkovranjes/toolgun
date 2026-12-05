package main

import "core:fmt"
import "core:strings"
import "core:sync"

import sdl "vendor:sdl3"

import ac "../domain/assetcheck"
import "../formats/model"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Asset check window: `toolgun check` on a project, its findings grouped
// by kind (errors first) with thumbnails drawn as the importers' browser
// draws them, a fix of one finding or of every finding shown after a
// confirmation that lists the changes, and undo of the last fix run. The
// check, the thumbnails, a fix and an undo run on jobs.

Asset_Check_Job :: struct {
	request: usecases.Asset_Check_Request,
	report:  usecases.Asset_Check_Report,
	// Thumbnails: the findings asked for, each one's image (empty for none);
	// ready[k] set once done.
	indices: []int,
	thumbs:  []model.Image,
	ready:   []bool,
	fix:     usecases.Asset_Fix_Request,
	fixed:   usecases.Asset_Fix_Result,
	undone:  usecases.Asset_Undo_Result,
}

Asset_Check_State :: struct {
	started:        bool,
	project:        Field,
	scanning:       ^Job,
	scanned:        ^Job,
	thumbing:       ^Job,
	fixing:         ^Job,
	fixed:          ^Job,
	undoing:        ^Job,
	undone:         ^Job,
	error:          string,
	// The install the last check read its mounts from.
	engine_for:     string,
	// Severities shown; kinds whose every finding is listed.
	hidden:         bit_set[ac.Severity],
	all:            bit_set[ac.Kind],
	// Offer the quarantine in a project other games load files of.
	quarantine_shared: bool,
	// The findings a fix waits on the user's word for (empty: none).
	confirm:        [dynamic]int,
	// Thumbnails, one slot per finding.
	using browser:  Browser,
}

// Findings a kind lists before "Show all".
@(private = "file")
ASSET_CHECK_ROWS :: 25
@(private = "file")
ASSET_CHECK_THUMB :: 48

asset_check_open_window :: proc() {
	s := &app.asset_check
	size := [2]i32{1180, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Asset_Check, "toolgun · Asset check", size, {720, 480}) {
		return
	}
	if windows[.Asset_Check].focus == 0 {
		windows[.Asset_Check].focus = clay.ID("check-run").id
	}
	if s.started {
		return
	}
	s.started = true
	s.browser.name = "check"
	if project := app.project.path; project != "" {
		field_set(&s.project, project)
		asset_check_scan()
	}
}

asset_check_window_closed :: proc() {
	browser_textures_free(&app.asset_check.browser)
}

asset_check_busy :: proc() -> bool {
	s := &app.asset_check
	return jobs_collect(s.scanning, s.thumbing, s.fixing, s.undoing) || asset_check_shot_pending()
}

// The report shown, once the check is done.
asset_check_report :: proc() -> ^usecases.Asset_Check_Report {
	s := &app.asset_check
	if s.scanned == nil || !job_done(s.scanned) || !s.scanned.ok {
		return nil
	}
	return &s.scanned.asset_check.report
}

@(private = "file")
asset_check_engine :: proc() -> string {
	engine, ok := app.engine.?
	return ok ? engine.path : ""
}

@(private = "file")
asset_check_project :: proc() -> string {
	return strings.trim_space(field_text(&app.asset_check.project))
}

// Checks the project in the field again.
asset_check_scan :: proc() {
	s := &app.asset_check
	project := asset_check_project()
	if project == "" {
		return
	}
	job_drop(&s.scanning)
	delete(s.error)
	s.error = ""
	job := job_new(.Asset_Check_Scan)
	engine := asset_check_engine()
	delete(s.engine_for)
	s.engine_for = strings.clone(engine, ui.ctx.allocator)
	job.asset_check.request = {path = job_text(job, project), engine = job_text(job, engine), options = {quarantine_shared = s.quarantine_shared}}
	s.scanning = job_go(job)
	windows[.Asset_Check].again = true
}

asset_check_dialog_answer :: proc(purpose: Dialog, path: string) {
	if path == "" {
		return
	}
	field_set(&app.asset_check.project, path)
	asset_check_scan()
}

asset_check_job_run :: proc(job: ^Job, s: usecases.Services) {
	c := &job.asset_check
	#partial switch job.kind {
	case .Asset_Check_Scan:
		c.report, job.error = usecases.asset_check(s, c.request, &job.progress)
		job.ok = job.error == ""
	case .Asset_Check_Thumbs:
		report := &job.reads[0].asset_check.report
		for index, k in c.indices {
			if usecases.progress_cancelled(&job.progress) {
				return
			}
			img, kind, p, ok := usecases.asset_check_preview(s, report, report.findings[index].preview, BROWSER_THUMB_PIXELS)
			if ok {
				#partial switch kind {
				case .Image:
					c.thumbs[k] = img
				case .Model:
					c.thumbs[k] = preview_render_model(p, BROWSER_THUMB_PIXELS)
				}
			}
			sync.atomic_store(&c.ready[k], true)
			wake()
		}
		job.ok = true
	case .Asset_Check_Fix:
		report := &job.reads[0].asset_check.report
		c.fixed, job.error = usecases.asset_check_fix(s, report, c.fix, &job.progress)
		job.ok = job.error == ""
	case .Asset_Check_Undo:
		c.undone, job.error = usecases.asset_check_undo(s, c.request.path)
		job.ok = job.error == "" && len(c.undone.errors) == 0
	}
}

@(private = "file")
asset_check_poll :: proc() {
	s := &app.asset_check
	// A check made before the install was found (or with another) runs
	// again with it: the install's mounts resolve most references.
	if (s.scanning != nil || s.scanned != nil) && s.fixing == nil && s.undoing == nil && asset_check_engine() != s.engine_for {
		asset_check_scan()
	}
	if s.scanning != nil && job_done(s.scanning) {
		if s.scanning.ok {
			job_drop(&s.thumbing)
			job_drop(&s.scanned)
			s.scanned, s.scanning = s.scanning, nil
			browser_open(&s.browser, len(s.scanned.asset_check.report.findings))
			clear(&s.confirm)
		} else {
			s.error = strings.clone(s.scanning.error, ui.ctx.allocator)
			job_drop(&s.scanning)
		}
		windows[.Asset_Check].again = true
	}
	// A fix or an undo changed the project: it is checked again.
	if s.fixing != nil && job_done(s.fixing) {
		job_drop(&s.fixed)
		job_drop(&s.undone)
		s.fixed, s.fixing = s.fixing, nil
		asset_check_scan()
	}
	if s.undoing != nil && job_done(s.undoing) {
		job_drop(&s.undone)
		job_drop(&s.fixed)
		s.undone, s.undoing = s.undoing, nil
		asset_check_scan()
	}
	report := asset_check_report()
	if report == nil {
		return
	}
	if s.thumbing != nil && job_done(s.thumbing) {
		c := &s.thumbing.asset_check
		browser_thumbs_made(&s.browser, c.indices, c.thumbs, c.ready)
		job_drop(&s.thumbing)
		windows[.Asset_Check].again = true
	}
	if s.thumbing != nil {
		clear(&s.wanted)
		return
	}
	if asked := browser_thumbs_wanted(&s.browser); len(asked) > 0 {
		job := job_new(.Asset_Check_Thumbs)
		allocator := job_allocator(job)
		job.asset_check.indices = make([]int, len(asked), allocator)
		copy(job.asset_check.indices, asked)
		job.asset_check.thumbs = make([]model.Image, len(asked), allocator)
		job.asset_check.ready = make([]bool, len(asked), allocator)
		s.thumbing = job_go_reading(job, s.scanned)
	}
}

// Whether a finding is in the list as the filter stands.
@(private = "file")
asset_check_shown :: proc(f: ac.Finding) -> bool {
	return f.severity not_in app.asset_check.hidden
}

// The findings with a fix that the list shows: what Fix all fixes.
asset_check_fixable :: proc() -> []int {
	report := asset_check_report()
	out := make([dynamic]int, context.temp_allocator)
	if report == nil {
		return nil
	}
	for f, i in report.findings {
		if f.fix.kind != .None && asset_check_shown(f) {
			append(&out, i)
		}
	}
	return out[:]
}

// Asks before fixing: the confirmation lists what the fixes change.
asset_check_ask :: proc(findings: []int) {
	s := &app.asset_check
	clear(&s.confirm)
	append(&s.confirm, ..findings)
	windows[.Asset_Check].again = true
}

asset_check_fix_start :: proc() {
	s := &app.asset_check
	if s.fixing != nil || s.scanning != nil || len(s.confirm) == 0 || asset_check_report() == nil {
		return
	}
	job := job_new(.Asset_Check_Fix)
	allocator := job_allocator(job)
	findings := make([]int, len(s.confirm), allocator)
	copy(findings, s.confirm[:])
	job.asset_check.fix = {findings = findings, engine = job_text(job, asset_check_engine())}
	clear(&s.confirm)
	s.fixing = job_go_reading(job, s.scanned)
	windows[.Asset_Check].again = true
}

asset_check_undo_start :: proc() {
	s := &app.asset_check
	if s.undoing != nil || s.fixing != nil || asset_check_project() == "" {
		return
	}
	job := job_new(.Asset_Check_Undo)
	job.asset_check.request.path = job_text(job, asset_check_project())
	s.undoing = job_go(job)
	windows[.Asset_Check].again = true
}

// The command the window's state stands for: the check, or the fix asked.
@(private = "file")
asset_check_command :: proc() -> string {
	s := &app.asset_check
	c := presenters.Asset_Check_Command{project = asset_check_project(), engine = asset_check_engine(), quarantine_shared = s.quarantine_shared}
	if len(s.confirm) > 0 {
		report := asset_check_report()
		if report != nil && len(s.confirm) == len(asset_check_fixable()) && s.hidden == {} {
			c.fix_all = true
		} else if report != nil {
			for i in s.confirm {
				c.fix += {report.findings[i].kind}
			}
		}
		c.yes = true
	}
	return presenters.asset_check_command(c)
}

// ---- the window -------------------------------------------------------------------------------

asset_check_frame :: proc() {
	asset_check_poll()
	asset_check_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		field_set(&app.asset_check.project, ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
		asset_check_scan()
	}
	s := &app.asset_check
	switch {
	case key_pressed(sdl.K_W, CTRL):
		window_close(.Asset_Check)
		return
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_folder(.Asset_Check_Project)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(asset_check_command())
	case key_pressed(sdl.K_F5):
		asset_check_scan()
	case key_pressed(sdl.K_ESCAPE):
		clear(&s.confirm)
	case key_pressed(sdl.K_RETURN, CTRL):
		if len(s.confirm) > 0 {
			asset_check_fix_start()
		} else if fixable := asset_check_fixable(); len(fixable) > 0 {
			asset_check_ask(fixable)
		}
	case key_pressed(sdl.K_Z, CTRL):
		asset_check_undo_start()
	}
	t := ui.theme
	if clay.UI(clay.ID("check-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		asset_check_header()
		asset_check_main()
	}
}

@(private = "file")
asset_check_header :: proc() {
	s := &app.asset_check
	t := ui.theme
	report := asset_check_report()
	fixable := asset_check_fixable()
	busy := s.fixing != nil || s.undoing != nil || s.scanning != nil
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			title("Asset check")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(report != nil ? fmt.tprintf("%s · %d files (%s) in %.2f s", report.title != "" ? report.title : report.sbproj, report.files, ac.size_text(report.bytes), report.seconds) : "Missing, broken, stale, oversized, duplicate and unused assets in an s&box project, and their fixes.", t.text_muted, SIZE_SMALL)
			}
			text := len(fixable) > 0 ? fmt.tprintf("Fix all %d", len(fixable)) : "Fix all"
			if button("check-fix-all", text, .Primary, enabled = len(fixable) > 0 && !busy && len(s.confirm) == 0) {
				asset_check_ask(fixable)
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				_ = field("check-project", &s.project, "An s&box project: its folder or .sbproj", path = true)
			}
			if button("check-choose", "Choose…") {
				dialog_open_folder(.Asset_Check_Project)
			}
			if button("check-run", s.scanning != nil ? "Checking…" : "Check", enabled = asset_check_project() != "" && s.scanning == nil) {
				asset_check_scan()
			}
			if button("check-undo", s.undoing != nil ? "Undoing…" : "Undo last fix", enabled = asset_check_project() != "" && !busy) {
				asset_check_undo_start()
			}
		}
		command_line("check-copy-command", asset_check_command())
	}
}

@(private = "file")
asset_check_main :: proc() {
	s := &app.asset_check
	t := ui.theme
	if clay.UI(clay.ID("check-main"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		asset_check_confirmation()
		asset_check_outcome()
		if s.error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("check-error", s.error)
			}
		}
		report := asset_check_report()
		if report == nil {
			if s.scanning != nil {
				progress_bar(-1)
				muted(fmt.tprintf("Checking %s: %d files read", asset_check_project(), usecases.progress_count(&s.scanning.progress)), SIZE_SMALL)
			} else if s.error == "" {
				browser_empty(&s.browser, "Choose an s&box project (Ctrl+O) or drop its folder here. The check reads every scene, prefab, model, material, sound and code file, follows their references through the project, its libraries and the install, and lists what is missing, broken, stale, oversized, duplicated or unused.", "No project yet")
			}
			return
		}
		if s.scanning != nil {
			if row(SPACE_2) {
				progress_bar(-1)
				label("Checking again…", t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
		asset_check_summary_row(report)
		asset_check_shared_banner(report)
		for n in report.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
		for kind in presenters.kind_order(report.findings) {
			asset_check_group(report, kind)
		}
	}
}

// A project other games load files of (citizen, a library): why nothing
// goes to the quarantine, and the switch that offers it anyway.
@(private = "file")
asset_check_shared_banner :: proc(report: ^usecases.Asset_Check_Report) {
	s := &app.asset_check
	if report.index == nil || report.index.shared == "" {
		return
	}
	if banner(report.quarantine_shared ? .Warning : .Info) {
		glyph(report.quarantine_shared ? .Warning : .Info)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			if report.quarantine_shared {
				body(fmt.tprintf("The quarantine is on, as asked: %s. Make sure what it moves is no one else's.", report.index.shared))
			} else {
				body(fmt.tprintf("Unused and duplicate files are listed without a fix: %s, so a file it does not use itself may be theirs.", report.index.shared))
			}
		}
		busy := s.fixing != nil || s.undoing != nil || s.scanning != nil
		if link("check-quarantine-shared", report.quarantine_shared ? "Turn the quarantine off" : "Offer the quarantine anyway", size = SIZE_SMALL) && !busy {
			s.quarantine_shared = !report.quarantine_shared
			asset_check_scan()
		}
	}
}

// The counts per severity, each a toggle of its rows.
@(private = "file")
asset_check_summary_row :: proc(report: ^usecases.Asset_Check_Report) {
	s := &app.asset_check
	counts: [ac.Severity]int
	for f in report.findings {
		counts[f.severity] += 1
	}
	if len(report.findings) == 0 {
		if banner(.Success) {
			glyph(.Success)
			body("No problems found")
		}
		return
	}
	if row(SPACE_3) {
		worst := counts[.Error] > 0 ? Glyph.Error : counts[.Warning] > 0 ? Glyph.Warning : Glyph.Info
		glyph(worst)
		label(presenters.asset_check_summary(report.findings), ui.theme.text, font = .Semibold, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		names := [3]string{"Errors", "Warnings", "Info"}
		for severity, k in ([3]ac.Severity{.Error, .Warning, .Info}) {
			on := severity not_in s.hidden
			if checkbox("check-severity", &on, index = u32(k)) {
				s.hidden ~= {severity}
			}
			label(fmt.tprintf("%s (%d)", names[k], counts[severity]), ui.theme.text, SIZE_SMALL, wrap = .None)
		}
	}
}

// One kind's findings under its title, with its severity's glyph and word.
@(private = "file")
asset_check_group :: proc(report: ^usecases.Asset_Check_Report, kind: ac.Kind) {
	s := &app.asset_check
	t := ui.theme
	total := 0
	fixable := false
	for f in report.findings {
		if f.kind == kind && asset_check_shown(f) {
			total += 1
			fixable ||= f.fix.kind != .None
		}
	}
	if total == 0 {
		return
	}
	info := ac.KINDS[kind]
	if column(SPACE_2) {
		if row(SPACE_2) {
			label(fmt.tprintf("%s (%d)", info.title, total), t.text, font = .Semibold, wrap = .None)
			if info.fix != "" && fixable {
				label(info.fix, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
		list := clay.ID("check-group", u32(kind))
		if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
			shown := 0
			for f, i in report.findings {
				if f.kind != kind || !asset_check_shown(f) {
					continue
				}
				if shown >= ASSET_CHECK_ROWS && kind not_in s.all {
					break
				}
				asset_check_row(report, i, shown)
				shown += 1
			}
			if shown < total {
				if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2)}, border = {color = t.border, width = {top = 1}}}) {
					if link("check-show-all", fmt.tprintf("Show all %d", total), index = u32(kind)) {
						s.all += {kind}
					}
				}
			}
		}
	}
}

// A finding: its thumbnail, severity, file and line, reason, and its fix.
@(private = "file")
asset_check_row :: proc(report: ^usecases.Asset_Check_Report, i, shown: int) {
	s := &app.asset_check
	t := ui.theme
	f := report.findings[i]
	if clay.UI(clay.ID("check-row", u32(i)))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_3), childAlignment = {y = .Center}},
		border = {color = t.border, width = {top = shown > 0 ? 1 : 0}},
	}) {
		if f.preview != "" {
			if s.thumb_state[i] == 0 {
				append(&s.wanted, i)
			}
			browser_thumb(&s.browser, i, ASSET_CHECK_THUMB)
		} else {
			if clay.UI()({layout = {sizing = {fixed(ASSET_CHECK_THUMB), fixed(ASSET_CHECK_THUMB)}}}) {}
		}
		if clay.UI()({layout = {sizing = {fixed(88), fit()}}}) {
			g := f.severity == .Error ? Glyph.Error : f.severity == .Warning ? Glyph.Warning : Glyph.Info
			severity(g, ac.SEVERITY_NAMES[f.severity], SIZE_SMALL)
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			place := f.line > 0 ? fmt.tprintf("%s:%d", f.file, f.line) : f.file
			label(place, t.text, SIZE_SMALL, .Mono)
			label(f.reason, t.text, SIZE_SMALL)
			if f.fix.kind != .None {
				label(fmt.tprintf("Fix: %s", f.fix.description), t.text_muted, SIZE_SMALL)
			}
		}
		if f.fix.kind != .None {
			busy := s.fixing != nil || s.undoing != nil || s.scanning != nil
			if button("check-fix", "Fix", enabled = !busy && len(s.confirm) == 0, index = u32(i)) {
				asset_check_ask({i})
			}
		}
		if button("check-copy", "Copy", index = u32(i)) {
			copy_text(presenters.asset_finding_line(f))
		}
	}
}

// What the fixes waiting for the user's word change, with Apply and Cancel.
@(private = "file")
asset_check_confirmation :: proc() {
	s := &app.asset_check
	report := asset_check_report()
	if len(s.confirm) == 0 || report == nil {
		return
	}
	t := ui.theme
	plan := usecases.asset_fix_plan(report, s.confirm[:], context.temp_allocator)
	if banner(.Warning) {
		glyph(.Warning)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
			body(len(plan) == 1 ? "This fix will change the project:" : fmt.tprintf("These %d fixes will change the project:", len(plan)))
			limit := min(len(plan), 40)
			for line in plan[:limit] {
				label(fmt.tprintf("· %s", line), t.text, SIZE_SMALL)
			}
			if len(plan) > limit {
				label(fmt.tprintf("… and %d more", len(plan) - limit), t.text_muted, SIZE_SMALL)
			}
			muted("Every change is journaled under .toolgun/asset-check in the project: Undo last fix (Ctrl+Z) puts the files back as they were.", SIZE_SMALL)
			if row() {
				if button("check-apply", fmt.tprintf("Apply %s", presenters.plural(len(plan), "change", "changes")), .Primary) {
					asset_check_fix_start()
				}
				if button("check-cancel", "Cancel") {
					clear(&s.confirm)
				}
				label("Ctrl+Enter applies, Esc cancels", t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

// What the last fix or undo did, or why it failed.
@(private = "file")
asset_check_outcome :: proc() {
	s := &app.asset_check
	t := ui.theme
	switch {
	case s.fixing != nil:
		if row(SPACE_2) {
			progress_bar(-1)
			label(fmt.tprintf("Fixing: %d steps done", usecases.progress_count(&s.fixing.progress)), t.text_muted, SIZE_SMALL, wrap = .None)
		}
		return
	case s.undoing != nil:
		if row(SPACE_2) {
			progress_bar(-1)
			label("Undoing the last fix…", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		return
	}
	if job := s.fixed; job != nil {
		r := job.asset_check.fixed
		ok := job.ok && len(r.errors) == 0
		if banner(ok ? .Success : .Warning) {
			glyph(ok ? .Success : .Warning)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
				if job.error != "" {
					banner_body("check-fix-error", job.error)
				} else {
					body(fmt.tprintf("Fixed in %.1f s: %s edited, %s moved to the quarantine, %s written smaller.", r.seconds, presenters.plural(r.edits, "reference", "references"), presenters.plural(r.moved, "file", "files"), presenters.plural(r.downscaled, "image", "images")))
					for line in r.done {
						label(fmt.tprintf("· %s", line), t.text, SIZE_SMALL)
					}
					for e in r.errors {
						label(fmt.tprintf("· %s", e), t.error, SIZE_SMALL)
					}
					path_line("check-journal", r.journal, t.text_muted)
				}
				if row() {
					if button("check-outcome-undo", "Undo this fix") {
						asset_check_undo_start()
					}
					if r.journal != "" {
						if button("check-outcome-show", show_in_file_manager_label()) {
							open_path(r.journal)
						}
					}
					if button("check-outcome-dismiss", "Dismiss") {
						job_drop(&s.fixed)
					}
				}
			}
		}
	}
	if job := s.undone; job != nil {
		r := job.asset_check.undone
		if banner(job.ok ? .Success : .Error) {
			glyph(job.ok ? .Success : .Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
				if job.error != "" {
					banner_body("check-undo-error", job.error)
				} else {
					body(fmt.tprintf("Undid the fix: %s put back.", presenters.plural(r.restored, "change", "changes")))
					for e in r.errors {
						label(fmt.tprintf("· %s", e), t.error, SIZE_SMALL)
					}
				}
				if button("check-undone-dismiss", "Dismiss") {
					job_drop(&s.undone)
				}
			}
		}
	}
}
