package main

import "core:fmt"
import "core:path/filepath"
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
	// The project as Toolgun filled it in, and the last one taken in
	// (project_follow).
	filled:         string,
	seen:           int,
	model, contract: Field,
	model_filled:   string,
	model_mode:     bool,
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
	closed:         [ac.Kind]bool,
	only_fixable:   bool,
	finding:        int,
	notes_closed, changes_closed: bool,
	review_start:   int,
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
ASSET_CHECK_THUMB :: 32

asset_check_open_window :: proc() {
	s := &app.asset_check
	size := [2]i32{1180, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Asset_Check, "toolgun · Project check", size, {720, 480}) {
		return
	}
	if windows[.Asset_Check].focus == 0 {
		windows[.Asset_Check].focus = clay.ID("check-go").id
	}
	if s.started {
		return
	}
	s.started = true
	s.browser.name = "check"
	s.finding = -1
	s.changes_closed = true
}

asset_check_window_closed :: proc() {
	s := &app.asset_check
	browser_textures_free(&s.browser)
	job_drop(&s.scanning)
	job_drop(&s.scanned)
	job_drop(&s.thumbing)
	job_drop(&s.fixing)
	job_drop(&s.fixed)
	job_drop(&s.undoing)
	job_drop(&s.undone)
	s^ = {}
}

asset_check_busy :: proc() -> bool {
	s := &app.asset_check
	return jobs_busy(s.scanning, s.thumbing, s.fixing, s.undoing) || asset_check_shot_pending()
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

@(private = "file")
asset_check_target :: proc() -> (path, contract: string) {
	s := &app.asset_check
	if s.model_mode {
		return strings.trim_space(field_text(&s.model)), strings.trim_space(field_text(&s.contract))
	}
	return asset_check_project(), ""
}

@(private)
asset_check_mode :: proc(model_mode: bool) {
	s := &app.asset_check
	if model_mode == s.model_mode {
		return
	}
	s.model_mode = model_mode
	job_drop(&s.scanning)
	clear(&s.confirm)
	s.finding = -1
	s.only_fixable = false
	s.hidden = {}
	delete(s.error)
	s.error = ""
	job_drop(&s.fixed)
	job_drop(&s.undone)
	if model_mode {
		asset_check_model_fill()
	}
}

@(private = "file")
asset_check_model_fill :: proc() {
	s := &app.asset_check
	project_fill(&s.model, &s.model_filled, project_model({".vmdl"}, bones = false))
}

// Checks the project or model in the fields again.
asset_check_scan :: proc() {
	s := &app.asset_check
	project, contract := asset_check_target()
	if project == "" || s.model_mode && contract == "" || s.fixing != nil || s.undoing != nil {
		return
	}
	clear(&s.confirm)
	job_drop(&s.scanning)
	delete(s.error)
	s.error = ""
	job := job_new(.Asset_Check_Scan)
	engine := asset_check_engine()
	delete(s.engine_for)
	s.engine_for = strings.clone(engine, ui.ctx.allocator)
	job.asset_check.request = {path = job_text(job, project), contract = job_text(job, contract), engine = job_text(job, engine), options = {quarantine_shared = !s.model_mode && s.quarantine_shared}}
	s.scanning = job_go(job)
	windows[.Asset_Check].again = true
}

asset_check_dialog_answer :: proc(purpose: Dialog, path: string) {
	if path == "" {
		return
	}
	asset_check_choose(purpose, path)
	asset_check_scan()
}

@(private = "file")
asset_check_choose :: proc(purpose: Dialog, path: string) {
	s := &app.asset_check
	asset_check_mode(purpose != .Asset_Check_Project)
	#partial switch purpose {
	case .Asset_Check_Project:
		field_set(&s.project, path)
	case .Asset_Check_Model:
		field_set(&s.model, path)
	case .Asset_Check_Contract:
		field_set(&s.contract, path)
	}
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
			s.finding = -1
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
	// Another project was opened in Toolgun: it is checked, unless fixes to
	// the last one wait for a yes.
	if !asset_check_busy() && len(s.confirm) == 0 {
		if _, changed := project_follow(&s.seen); changed {
			asset_check_model_fill()
			if project_fill(&s.project, &s.filled, project_file()) && !s.model_mode {
				asset_check_scan()
			}
		}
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
	s := &app.asset_check
	return f.severity not_in s.hidden && (!s.only_fixable || f.fix.kind != .None)
}

@(private = "file")
asset_check_current :: proc() -> bool {
	s := &app.asset_check
	path, contract := asset_check_target()
	return s.scanned != nil && s.scanned.asset_check.request.path == path && s.scanned.asset_check.request.contract == contract && s.model_mode == (contract != "") && s.error == ""
}

@(private = "file")
asset_check_can_fix :: proc() -> bool {
	s := &app.asset_check
	return asset_check_current() && s.fixing == nil && s.undoing == nil && s.scanning == nil
}

// The findings with a fix that the list shows: what Fix all fixes.
asset_check_fixable :: proc() -> []int {
	report := asset_check_report()
	out := make([dynamic]int, context.temp_allocator)
	if report == nil || !asset_check_current() || report.contract != "" {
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
	if !asset_check_can_fix() {
		return
	}
	s.review_start = 0
	clear(&s.confirm)
	append(&s.confirm, ..findings)
	windows[.Asset_Check].again = true
}

asset_check_fix_start :: proc() {
	s := &app.asset_check
	if !asset_check_can_fix() || len(s.confirm) == 0 {
		return
	}
	job := job_new(.Asset_Check_Fix)
	allocator := job_allocator(job)
	findings := make([]int, len(s.confirm), allocator)
	copy(findings, s.confirm[:])
	job.asset_check.request.path = job_text(job, asset_check_project())
	job.asset_check.fix = {findings = findings, engine = job_text(job, asset_check_engine())}
	clear(&s.confirm)
	s.fixing = job_go_reading(job, s.scanned)
	windows[.Asset_Check].again = true
}

asset_check_undo_start :: proc() {
	s := &app.asset_check
	if s.model_mode || s.undoing != nil || s.fixing != nil || s.scanning != nil || len(s.confirm) > 0 || asset_check_project() == "" {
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
	path, contract := asset_check_target()
	if s.model_mode && (path == "" || contract == "") {
		return ""
	}
	c := presenters.Asset_Check_Command{project = path, contract = contract, engine = asset_check_engine(), quarantine_shared = !s.model_mode && s.quarantine_shared}
	if len(s.confirm) > 0 && asset_check_current() {
		// CLI selection is by kind. Never auto-approve extra files when
		// copying a command for a single finding or a filtered list.
		report := asset_check_report()
		for i in s.confirm {
			c.fix += {report.findings[i].kind}
		}
		total, matching := 0, 0
		for f in report.findings {
			if f.fix.kind != .None {
				total += 1
				if f.kind in c.fix {
					matching += 1
				}
			}
		}
		c.yes = matching == len(s.confirm)
		if total == len(s.confirm) {
			c.fix_all = true
			c.fix = {}
		}
	}
	return presenters.asset_check_command(c)
}

// ---- the window -------------------------------------------------------------------------------

asset_check_frame :: proc() {
	asset_check_poll()
	asset_check_shot_drive()
	s := &app.asset_check
	if !ui.dragging && len(ui.drops) > 0 && s.fixing == nil && s.undoing == nil {
		for file in ui.drops {
			switch strings.to_lower(filepath.ext(file), context.temp_allocator) {
			case ".vmdl":
				asset_check_choose(.Asset_Check_Model, file)
			case ".json":
				asset_check_choose(.Asset_Check_Contract, file)
			case:
				asset_check_choose(.Asset_Check_Project, file)
				break
			}
		}
		clear(&ui.drops)
		ui.dropped = ""
		asset_check_scan()
	}
	switch {
	case act(.Open):
		if s.model_mode {
			dialog_open_file(.Asset_Check_Model)
		} else {
			dialog_open_folder(.Asset_Check_Project)
		}
	case act(.Copy_Command):
		copy_text(asset_check_command())
	case act(.Again):
		asset_check_scan()
	case key_pressed(sdl.K_ESCAPE):
		clear(&s.confirm)
	case act(.Main):
		if len(s.confirm) > 0 {
			asset_check_fix_start()
		} else if fixable := asset_check_fixable(); len(fixable) > 0 {
			asset_check_ask(fixable)
		} else if project, contract := asset_check_target(); !asset_check_current() && project != "" && (!s.model_mode || contract != "") && s.scanning == nil {
			asset_check_scan()
		}
	case act(.Undo):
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
	report := asset_check_report()
	busy := s.fixing != nil || s.undoing != nil || s.scanning != nil
	project, contract := asset_check_target()
	if workbar() {
		mode := int(s.model_mode)
		if segmented("check-contract-mode", {"Project", "One model"}, &mode) && s.fixing == nil && s.undoing == nil {
			asset_check_mode(mode == 1)
		}
		if button("check-choose", "Open…", enabled = !busy) {
			if s.model_mode {
				dialog_open_file(.Asset_Check_Model)
			} else {
				dialog_open_folder(.Asset_Check_Project)
			}
		}
		act_tip(clay.ID("check-choose"), .Open, s.model_mode ? "A model" : "A project")
		work_file(s.model_mode ? project : report != nil && asset_check_current() ? report.project_dir : project)
		if !s.model_mode && project != "" && button("check-undo", "Undo fix", enabled = !busy) {
			asset_check_undo_start()
		}
		act_tip(clay.ID("check-undo"), .Undo)
		if report != nil && asset_check_current() && button("check-run", "Check again", enabled = !busy) {
			asset_check_scan()
		}
		act_tip(clay.ID("check-run"), .Again)
	}
	switch {
	case s.scanning != nil:
		work_status(fmt.tprintf("Looking through the files, %d so far", usecases.progress_count(&s.scanning.progress)))
	case s.fixing != nil:
		work_status(fmt.tprintf("Fixing, %d steps done", usecases.progress_count(&s.fixing.progress)))
	case s.undoing != nil:
		work_status("Putting the last fix back…")
	case s.error != "":
		work_status(s.error, .Error)
	case len(s.confirm) > 0:
		work_status("Undo fix puts every file back.")
	case report != nil && asset_check_current():
		work_status(presenters.asset_check_summary(report.findings))
	case s.model_mode && project != "" && contract == "":
		work_status("Choose the rules the model has to meet.")
	case:
		work_status("")
	}
	work_command(asset_check_command())
}

@(private = "file")
asset_check_main :: proc() {
	s := &app.asset_check
	t := ui.theme
	report := asset_check_report()
	if !asset_check_current() {
		report = nil
	}
	project, contract := asset_check_target()
	busy := s.fixing != nil || s.undoing != nil || s.scanning != nil
	if project == "" {
		if s.model_mode {
			empty_view("check-drop-model", "Drop a model and its rules", "A .vmdl, and a .json that says what it has to have", .Asset_Check_Model)
		} else {
			empty_view("check-drop", "Drop a project folder", "Finds missing, broken, unused, doubled and oversized files, and fixes them", .Asset_Check_Project, folder = true)
		}
		return
	}
	if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
		if clay.UI()({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = ui.dragging ? t.selection : t.background}) {
			if len(s.confirm) > 0 {
				asset_check_confirmation()
			} else {
				if report != nil && len(report.findings) > 0 {
					asset_check_summary_row(report)
				}
				if clay.UI(clay.ID("check-main"))({
					layout = {sizing = {grow(), grow()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
					clip = {vertical = true, childOffset = clay.GetScrollOffset()},
				}) {
					asset_check_list(report)
				}
			}
		}
		if side_panel("check-side") {
			if side_scroll("check-inspector", u32(s.finding + 1)) {
				if s.model_mode {
					if property_row("Rules") {
						_ = suggest_field("check-contract", &s.contract, .Folder, "A .json file", needs = false)
						if button("check-choose-contract", "…", enabled = !busy) {
							dialog_open_file(.Asset_Check_Contract)
						}
					}
				}
				if report != nil && s.finding >= 0 && len(s.confirm) == 0 {
					asset_check_details(report.findings[s.finding], work_dock_width() - 2 * SPACE_3)
				}
			}
			if side_foot() {
				asset_check_outcome()
				foot_state(busy)
				fixable := 0
				if report != nil && !s.model_mode {
					for f in report.findings {
						fixable += f.fix.kind != .None && asset_check_shown(f) ? 1 : 0
					}
				}
				switch {
				case len(s.confirm) > 0:
					if button("check-cancel", "Cancel") {
						clear(&s.confirm)
					}
					act_tip(clay.ID("check-cancel"), .Close)
					if main_button("check-apply", fmt.tprintf("Fix %s", presenters.plural(len(s.confirm), "problem", "problems")), enabled = asset_check_can_fix()) {
						asset_check_fix_start()
					}
				case report == nil:
					if main_button("check-go", s.model_mode ? "Check model" : "Check project", enabled = (!s.model_mode || contract != "") && !busy) {
						asset_check_scan()
					}
				case fixable > 0:
					if main_button("check-fix-all", fmt.tprintf("Fix all %d…", fixable), enabled = !busy) {
						asset_check_ask(asset_check_fixable())
					}
				}
			}
		}
	}
}

@(private = "file")
asset_check_list :: proc(report: ^usecases.Asset_Check_Report) {
	s := &app.asset_check
	if report == nil {
		return
	}
	asset_check_shared_banner(report)
	if len(report.findings) == 0 {
		severity(.Success, "No problems found")
	}
	if s.finding >= 0 && !asset_check_shown(report.findings[s.finding]) {
		s.finding = -1
	}
	found := len(report.findings) == 0
	for kind in presenters.kind_order(report.findings) {
		found = asset_check_group(report, kind) || found
	}
	if !found {
		if row() {
			muted("Nothing of what you chose to see.")
			if link("check-reset", "Show all") {
				s.only_fixable, s.hidden = false, {}
			}
		}
	}
	if len(report.notes) > 0 && disclosure("check-notes", fmt.tprintf("Notes (%d)", len(report.notes)), &s.notes_closed) {
		for n in report.notes {
			muted(break_long_words(n, .Regular, pxu(SIZE_SMALL), px(asset_check_list_width() - 28)), SIZE_SMALL)
		}
	}
}

@(private = "file")
asset_check_list_width :: proc() -> f32 {
	return workspace_width() - work_dock_width()
}

// A project other games load files of (citizen, a library): why nothing
// goes to the quarantine, and the switch that offers it anyway.
@(private = "file")
asset_check_shared_banner :: proc(report: ^usecases.Asset_Check_Report) {
	s := &app.asset_check
	if report.index == nil || report.index.shared == "" {
		return
	}
	if check("check-quarantine-shared", "Put unused files away all the same", &s.quarantine_shared, enabled = asset_check_can_fix()) {
		asset_check_scan()
	}
	muted(fmt.tprintf("%s. Other projects may use its files.", report.index.shared), SIZE_SMALL)
}

// The counts per severity, each a toggle of its rows.
@(private = "file")
asset_check_summary_row :: proc(report: ^usecases.Asset_Check_Report) {
	s := &app.asset_check
	counts: [ac.Severity]int
	for f in report.findings {
		counts[f.severity] += 1
	}
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_3), childAlignment = {y = .Center}},
		border = {color = ui.theme.divider, width = {bottom = 1}},
	}) {
		names := [3]string{"Errors", "Warnings", "Info"}
		for level, k in ([3]ac.Severity{.Error, .Warning, .Info}) {
			on := level not_in s.hidden
			if check("check-severity", fmt.tprintf("%s (%d)", names[k], counts[level]), &on, index = u32(k)) {
				s.hidden ~= {level}
			}
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if !s.model_mode {
			_ = check("check-only-fixable", "Only what can be fixed", &s.only_fixable)
		}
	}
}

@(private = "file")
asset_check_group :: proc(report: ^usecases.Asset_Check_Report, kind: ac.Kind) -> bool {
	s := &app.asset_check
	total, fixable := 0, 0
	for f, i in report.findings {
		if f.kind == kind && asset_check_shown(f) {
			if s.finding < 0 && !s.closed[kind] {
				s.finding = i
			}
			total += 1
			if f.fix.kind != .None {
				fixable += 1
			}
		}
	}
	if total == 0 {
		return false
	}
	info := ac.KINDS[kind]
	if column(4) {
		if !disclosure(fmt.tprintf("check-kind-%d", int(kind)), fmt.tprintf("%s (%d)", info.title, total), &s.closed[kind]) {
			return true
		}
		if fixable > 0 && info.fix != "" {
			if row() {
				muted(info.fix, SIZE_SMALL)
				if fixable > 1 && asset_check_can_fix() && link("check-kind-fix", fmt.tprintf("Review %d fixes", fixable), index = u32(kind), size = SIZE_SMALL) {
					chosen := make([dynamic]int, 0, fixable, context.temp_allocator)
					for f, i in report.findings {
						if f.kind == kind && f.fix.kind != .None && asset_check_shown(f) {
							append(&chosen, i)
						}
					}
					asset_check_ask(chosen[:])
				}
			}
		}
		group := clay.ID("check-group", u32(kind))
		if clay.UI(group)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
			// An expanded group can contain thousands of unused files.
			// Reserve its full height but request thumbnails only near the view.
			count := kind in s.all ? total : min(ASSET_CHECK_ROWS, total)
			first, last := 0, count
			height := px(40)
			if count > ASSET_CHECK_ROWS {
				view := clay.GetElementData(clay.ID("check-main"))
				box := clay.GetElementData(group)
				if view.found && box.found {
					offset := view.boundingBox.y - box.boundingBox.y
					first = clamp(int(offset / height) - 4, 0, count)
					last = clamp(int((offset + view.boundingBox.height) / height) + 5, first, count)
				} else {
					last = ASSET_CHECK_ROWS
					ui.again = true
				}
			}
			if first > 0 {
				if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(first) * height)}}}) {}
			}
			shown := 0
			for f, i in report.findings {
				if shown >= last {
					break
				}
				if f.kind != kind || !asset_check_shown(f) {
					continue
				}
				if shown >= first {
					asset_check_row(report, i)
				}
				shown += 1
			}
			if last < count {
				if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(count - last) * height)}}}) {}
			}
			if total > ASSET_CHECK_ROWS {
				if link("check-show-all", count < total ? fmt.tprintf("Show all %d", total) : "Show fewer", index = u32(kind), size = SIZE_SMALL) {
					s.all ~= {kind}
				}
			}
		}
	}
	return true
}

@(private = "file")
asset_check_row :: proc(report: ^usecases.Asset_Check_Report, i: int) {
	s := &app.asset_check
	t := ui.theme
	f := report.findings[i]
	id := clay.ID("check-row", u32(i))
	focused := focusable(id)
	if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		s.finding = i
		focus_on(id)
	}
	item := list_row(id, s.finding == i)
	item.layout.sizing.height = fixed(40)
	item.layout.padding = pad(8, 0)
	item.layout.childGap = pxu(8)
	if focused {
		item.border = list_frame(true)
	}
	if clay.UI(id)(item) {
		if f.preview != "" {
			if s.thumb_state[i] == 0 {
				append(&s.wanted, i)
			}
			browser_thumb(&s.browser, i, ASSET_CHECK_THUMB)
		} else {
			if clay.UI()({layout = {sizing = {fixed(ASSET_CHECK_THUMB), fit()}}}) {}
		}
		if clay.UI()({layout = {sizing = {fixed(76), fit()}}}) {
			g := f.severity == .Error ? Glyph.Error : f.severity == .Warning ? Glyph.Warning : Glyph.Info
			severity(g, ac.SEVERITY_NAMES[f.severity], SIZE_SMALL)
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
			place := f.line > 0 ? fmt.tprintf("%s:%d", f.file, f.line) : f.file
			room := px(asset_check_list_width() - 296)
			label(elide(place, .Regular, pxu(SIZE_SMALL), room, from_start = true), t.text, SIZE_SMALL, .Regular, .None)
			label(elide(f.reason, .Regular, pxu(SIZE_SMALL), room), t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if f.fix.kind != .None && button("check-fix", "Fix", enabled = asset_check_can_fix() && len(s.confirm) == 0, index = u32(i)) {
			asset_check_ask({i})
		}
		if link("check-copy", "Copy", u32(i), size = SIZE_SMALL) {
			copy_text(presenters.asset_finding_line(f))
		}
	}
}

@(private = "file")
asset_check_details :: proc(f: ac.Finding, width: f32) {
	s := &app.asset_check
	t := ui.theme
	heading(ac.KINDS[f.kind].title)
	if f.preview != "" && s.textures[s.finding] != nil {
		browser_thumb(&s.browser, s.finding, 160)
	}
	place := f.line > 0 ? fmt.tprintf("%s:%d", f.file, f.line) : f.file
	label(break_long_words(place, .Regular, pxu(SIZE_SMALL), px(width)), t.text, SIZE_SMALL, .Regular)
	body(break_long_words(f.reason, .Regular, pxu(SIZE_BODY), px(width)))
	if f.bytes > 0 {
		muted(ac.size_text(f.bytes), SIZE_SMALL)
	}
	if f.fix.kind != .None {
		section_label("The fix")
		body(break_long_words(f.fix.description, .Regular, pxu(SIZE_BODY), px(width)))
	}
	if f.ref != "" {
		section_label("It asks for")
		path_line(fmt.tprintf("check-reference-%d", s.finding), f.ref, t.text_muted)
	}
	if len(f.candidates) > 0 {
		section_label("It could be")
		for candidate, k in f.candidates {
			path_line(fmt.tprintf("check-candidate-%d-%d", s.finding, k), candidate, t.text_muted)
		}
	}
}

// Every change before it is made. Lives outside the findings' scroll pane: even
// a fix on the last visible row opens at the first change.
@(private = "file")
asset_check_confirmation :: proc() {
	s := &app.asset_check
	t := ui.theme
	plan := usecases.asset_fix_plan(asset_check_report(), s.confirm[:], context.temp_allocator)
	page :: 40
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
		if panel_heading("What is going to change") {
			if len(plan) > page {
				if button("check-back", "Previous", enabled = s.review_start > 0) {
					s.review_start -= page
				}
				if button("check-more", "Next", enabled = s.review_start + page < len(plan)) {
					s.review_start += page
				}
			}
		}
	}
	if clay.UI(clay.ID("check-plan", u32(s.review_start)))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		for i in s.review_start ..< min(s.review_start + page, len(plan)) {
			if row() {
				if clay.UI()({layout = {sizing = {fixed(32), fit()}}}) {
					label(fmt.tprintf("%d", i + 1), t.text_muted, SIZE_SMALL, .Regular)
				}
				body(break_long_words(plan[i], .Regular, pxu(SIZE_BODY), px(asset_check_list_width() - 72)))
			}
		}
	}
}

// What the last fix or undo did, or why it failed.
@(private = "file")
asset_check_outcome :: proc() {
	s := &app.asset_check
	if s.fixing != nil || s.undoing != nil || len(s.confirm) > 0 {
		return
	}
	if job := s.fixed; job != nil && job.asset_check.request.path == asset_check_project() {
		r := job.asset_check.fixed
		text := job.error
		if text == "" {
			text = fmt.tprintf("Fixed: %s changed, %s put away, %s made smaller", presenters.plural(r.edits, "reference", "references"), presenters.plural(r.moved, "file", "files"), presenters.plural(r.downscaled, "image", "images"))
		}
		if result_notice("check-fixed", job.ok && len(r.errors) == 0, text, r.journal, r.errors[:]) {
			job_drop(&s.fixed)
		} else if len(r.done) > 0 && disclosure("check-change-list", fmt.tprintf("Changes (%d)", len(r.done)), &s.changes_closed) {
			if clay.UI(clay.ID("check-changes"))({
				layout = {sizing = {grow(), clay.SizingFit({max = px(120)})}, layoutDirection = .TopToBottom},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				for line in r.done {
					muted(break_long_words(line, .Regular, pxu(SIZE_SMALL), px(work_dock_width() - 2 * SPACE_3)), SIZE_SMALL)
				}
			}
		}
	}
	if job := s.undone; job != nil && job.asset_check.request.path == asset_check_project() {
		r := job.asset_check.undone
		text := job.error != "" ? job.error : fmt.tprintf("Put %s back", presenters.plural(r.restored, "change", "changes"))
		if result_notice("check-undone", job.ok, text, "", r.errors[:]) {
			job_drop(&s.undone)
		}
	}
}
