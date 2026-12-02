package main

import "core:fmt"
import "core:slice"

import "../domain"
import "../jsondoc"
import "../presenters"
import clay "../vendor/clay"

Doctor_State :: struct {
	// The report without the network, shown at once, and the one with it, which
	// replaces it when GitHub answers (rule DR2).
	local:    ^Job,
	full:     ^Job,
	shown:    ^Job,
	copied:   string,
	// Waiting for the install lookup before the report can say which install.
	pending:  bool,
}

// Opening Doctor reads the report if the front page has not (it asks GitHub at
// start, for its update line).
doctor_enter :: proc() {
	if app.doctor.shown == nil && app.doctor.local == nil {
		doctor_run()
	}
}

doctor_run :: proc() {
	s := &app.doctor
	job_drop(&s.local)
	job_drop(&s.full)
	s.copied = ""
	if app.install.lookup != nil {
		s.pending = true
		return
	}
	s.pending = false
	s.local = doctor_job(true)
	s.full = doctor_job(false)
}

@(private = "file")
doctor_job :: proc(offline: bool) -> ^Job {
	job := job_new(.Doctor)
	job.offline = offline
	job.engine = app.engine
	if app.install.shown != nil {
		job.looked = slice.clone(app.install.shown.lookup.looked, job_allocator(job))
		for &candidate in job.looked {
			candidate.path = job_text(job, candidate.path)
			candidate.problem = job_text(job, candidate.problem)
		}
	}
	return job_go(job)
}

doctor_poll :: proc() {
	s := &app.doctor
	if s.pending && app.install.lookup == nil {
		doctor_run()
	}
	if job_done(s.full) {
		job_drop(&s.shown)
		job_drop(&s.local)
		s.shown, s.full = s.full, nil
		ui.again = true
	} else if job_done(s.local) {
		job_drop(&s.shown)
		s.shown, s.local = s.local, nil
		ui.again = true
	}
	// A report on another install than the one in use is made again.
	if s.shown != nil && s.local == nil && s.full == nil && !s.pending {
		shown, in_use: string
		if engine, ok := s.shown.report.engine.?; ok {
			shown = engine.path
		}
		if engine, ok := app.engine.?; ok {
			in_use = engine.path
		}
		if shown != in_use {
			doctor_run()
		}
	}
}

doctor_screen :: proc() {
	s := &app.doctor
	t := ui.theme
	waiting := s.full != nil && !job_done(s.full)

	if row() {
		title("Doctor")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		has_report := s.shown != nil
		if button("doctor-copy", "Copy report", .Primary, has_report) {
			copy_text(presenters.report_text(s.shown.report, s.shown.problems))
			s.copied = "Copied the report as toolgun doctor prints it."
		}
		if button("doctor-json", "Copy as JSON", enabled = has_report) {
			copy_text(jsondoc.to_string(presenters.report_json(s.shown.report, s.shown.problems), context.temp_allocator))
			s.copied = "Copied the report as toolgun doctor --json prints it."
		}
		if button("doctor-again", "Check again", enabled = !waiting) {
			doctor_run()
		}
	}
	muted(fmt.tprintf("toolgun %s, Odin %s", presenters.VERSION, ODIN_VERSION), SIZE_SMALL)
	command_line("doctor-command", presenters.toolgun_command("doctor"))
	if s.copied != "" {
		muted(s.copied)
	}

	if s.shown == nil {
		muted("Looking at the machine and the install…")
		return
	}
	report := s.shown.report
	problems := s.shown.problems

	// Problems first (rule DR1).
	if column(SPACE_2) {
		if len(problems) == 0 && !waiting {
			severity(.Success, "No problems found")
		} else if len(problems) > 0 {
			heading(fmt.tprintf("Problems (%d)", len(problems)))
		}
		for problem, i in problems {
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3), childAlignment = {y = .Top}}}) {
				severity(problem.severity == .Error ? .Error : .Warning, presenters.severity_word(problem.severity))
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom, childGap = pxu(SPACE_1)}}) {
					body(problem.message)
					muted(problem.hint, SIZE_SMALL)
				}
				#partial switch problem.kind {
				case .No_Install:
					if button("doctor-setup", "Set up s&box…", .Primary, index = u32(i)) {
						setup_open(.Steam)
					}
					if button("doctor-install", "Open Install", index = u32(i)) {
						go(.Install)
					}
				case .Passed_Over:
					if button("doctor-install", "Open Install", index = u32(i)) {
						go(.Install)
					}
				case .Setup:
					if button("doctor-fix", "Fix…", index = u32(i)) {
						setup_open(.Fix)
					}
				}
			}
		}
	}

	for section in presenters.report_sections(report) {
		if column(SPACE_2) {
			heading(section.title)
			key_values(section.rows)
		}
	}
	if _, has_engine := report.engine.?; !has_engine {
		if column(SPACE_2) {
			heading("s&box")
			if row() {
				body("No s&box install found")
				if button("doctor-open-install", "Open Install") {
					go(.Install)
				}
			}
		}
	}
	if waiting {
		if column(SPACE_2) {
			heading("Upstream, " + domain.UPSTREAM_REPOSITORY)
			if row() {
				label("Asking GitHub…", t.text_muted)
				if button("doctor-cancel", "Cancel") {
					job_drop(&s.full)
				}
			}
		}
	}
}
