package main

import "core:fmt"
import "core:slice"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

Doctor_State :: struct {
	// The report without the network, shown at once, and the one with it, which
	// replaces it when GitHub answers (rule DR2).
	local:     ^Job,
	full:      ^Job,
	shown:     ^Job,
	copied:    string,
	// Waiting for the install lookup before the report can say which install.
	pending:   bool,
	// Moving a project off a slow mount: the plan shown, then the move with
	// its console.
	move_plan: ^Job,
	moving:    ^Job,
	unpinned:  bool,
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

// Works out what moving a project to ~/sbox-projects would do, to show before
// it is done.
@(private = "file")
doctor_move_plan :: proc(path: string) {
	s := &app.doctor
	job_drop(&s.move_plan)
	job_drop(&s.moving)
	job := job_new(.Move_Plan)
	job.move = {path = job_text(job, path)}
	s.move_plan = job_go(job)
}

@(private = "file")
doctor_move_start :: proc() {
	s := &app.doctor
	job := job_new(.Move)
	job.move = {path = job_text(job, s.move_plan.move.path)}
	plan := s.move_plan.move_plan
	plan.project = job_text(job, plan.project)
	plan.destination = job_text(job, plan.destination)
	plan.aside = job_text(job, plan.aside)
	plan.old_copies = nil
	job.move_plan = plan
	job.log.allocator = job_allocator(job)
	job_drop(&s.move_plan)
	s.unpinned = false
	s.moving = job_go(job)
}

// The move of a project: its plan with Move and Cancel, then its console and
// how it ended.
@(private = "file")
doctor_move_view :: proc() {
	s := &app.doctor
	if s.move_plan == nil && s.moving == nil {
		return
	}
	if column(SPACE_2) {
		if row() {
			section_label("Move project to a fast disk")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if s.moving == nil || job_done(s.moving) {
				if close_button("doctor-move-close") {
					if s.moving != nil {
						job_drop(&s.moving)
						doctor_run()
					}
					job_drop(&s.move_plan)
					return
				}
			}
		}
		if s.move_plan != nil {
			if !job_done(s.move_plan) {
				muted("Looking at the project, the disk it goes to and who has files open in it…")
				return
			}
			plan := s.move_plan.move_plan
			for line in usecases.move_plan_lines(plan, s.move_plan.move, context.temp_allocator) {
				body(break_long_words(line, .Regular, pxu(SIZE_BODY), px(main_content_width())))
			}
			if plan.problem != "" {
				problem_line(plan.problem)
			}
			command_line("doctor-move-command", presenters.toolgun_command("project", "move", plan.project))
			if row() {
				if button("doctor-move-go", "Move", .Primary, plan.problem == "") {
					doctor_move_start()
				}
			}
			return
		}
		job := s.moving
		switch {
		case !job_done(job):
			muted("Copying and checking every file; the project stays as it is until the copy is checked.")
		case job.ok:
			severity(.Success, "Moved: the old path links to the new folder")
		case:
			problem_line(job.error)
		}
		console_view(job, "doctor-move-console", &s.unpinned)
		if job_done(job) {
			if row() {
				if button("doctor-move-copy", "Copy log") {
					copy_text(log_text(job))
				}
			}
		}
	}
}

doctor_screen :: proc() {
	s := &app.doctor
	t := ui.theme
	waiting := s.full != nil && !job_done(s.full)

	if column(SPACE_1) {
		if row() {
			title("Doctor")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			has_report := s.shown != nil
			if button("doctor-copy", "Copy report", enabled = has_report) {
				copy_text(presenters.report_text(s.shown.report, s.shown.problems))
				s.copied = "Report copied"
			}
			if button("doctor-json", "Copy JSON", enabled = has_report) {
				copy_text(jsondoc.to_string(presenters.report_json(s.shown.report, s.shown.problems), context.temp_allocator))
				s.copied = "JSON copied"
			}
			if button("doctor-again", "Check again", .Primary, !waiting && !s.pending) {
				doctor_run()
			}
		}
		if row() {
			muted(fmt.tprintf("toolgun %s, Odin %s", presenters.VERSION, ODIN_VERSION), SIZE_SMALL)
			if s.copied != "" {
				severity(.Success, s.copied, SIZE_SMALL)
			}
		}
		command_line("doctor-command", presenters.toolgun_command("doctor"))
	}

	if s.shown == nil {
		muted("Checking the system and s&box install…")
		return
	}
	report := s.shown.report
	problems := s.shown.problems
	// Problems first (rule DR1).
	if column(SPACE_2) {
		if len(problems) == 0 && !waiting {
			severity(.Success, "No problems found")
		} else if len(problems) > 0 {
			section_label(fmt.tprintf("Problems (%d)", len(problems)))
		}
		for problem, i in problems {
			if clay.UI()({
				layout = {sizing = {grow(), fit()}, padding = {top = pxu(SPACE_2)}, childGap = pxu(SPACE_3)},
				border = {color = t.divider, width = {top = 1}},
			}) {
				if clay.UI()({layout = {sizing = {fixed(80), fit()}}}) {
					severity(problem.severity == .Error ? .Error : .Warning, presenters.severity_word(problem.severity), SIZE_SMALL)
				}
				room := px(main_content_width() - 96)
				if column(SPACE_1) {
					body(break_long_words(problem.message, .Regular, pxu(SIZE_BODY), room))
					if problem.hint != "" {
						muted(break_long_words(problem.hint, .Regular, pxu(SIZE_SMALL), room), SIZE_SMALL)
					}
					#partial switch problem.kind {
					case .No_Install, .Passed_Over:
						if row() {
							if problem.kind == .No_Install && button("doctor-setup", "Set up s&box…", .Primary, index = u32(i)) {
								setup_open(.Steam)
							}
							if button("doctor-install", "Open s&box install", index = u32(i)) {
								go(.Install)
							}
						}
					case .Setup:
						if button("doctor-fix", "Fix…", index = u32(i)) {
							setup_open(.Fix)
						}
						if problem.step == .Slow_Mount {
							for path, k in problem.paths {
								if row() {
									if button("doctor-move", "Move…", enabled = s.moving == nil || job_done(s.moving), index = u32(i * 64 + k)) {
										doctor_move_plan(path)
									}
									label(break_long_words(path, .Mono, pxu(SIZE_SMALL), room - px(88)), t.text_muted, SIZE_SMALL, .Mono)
								}
							}
						}
					case .Steam_Update, .Releases_Behind, .Checkout_Behind:
						if button("doctor-update", "Update…", index = u32(i)) {
							update_open()
						}
					}
				}
			}
		}
	}
	doctor_move_view()

	for section in presenters.report_sections(report) {
		if column(SPACE_2) {
			section_label(section.title)
			main_details(section.rows)
		}
	}
	if waiting {
		if column(SPACE_2) {
			section_label("Upstream, " + domain.UPSTREAM_REPOSITORY)
			if row() {
				label("Asking GitHub…", t.text_muted)
				if button("doctor-cancel", "Cancel") {
					job_drop(&s.full)
				}
			}
		}
	}
}
