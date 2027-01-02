package main

import "core:fmt"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The setup window over the current screen: the plan for a route, each step
// with what its check found, then the setup running with a console. At the
// end the install is read again and the one set up is in use.
Setup_Modal :: struct {
	open:      bool,
	route:     domain.Setup_Route,
	// env -u in Steam's launch options rather than toolgun's hook.
	no_hook:   bool,
	plan_job:  ^Job,
	running:   ^Job,
	console:   bool,
	unpinned:  bool,
	// The install and the report are read again once a setup ends.
	refreshed: bool,
}

SETUP_WIDTH :: 720

// Setup, update and branch changes share a fixed title and action strip.
// Only the middle scrolls, including on a 720 × 480 window.
maintenance_width :: proc(width: f32) -> f32 {
	return min(width, ui.width / ui.scale - 2 * SPACE_4)
}

@(deferred_none = close_two)
maintenance_dialog :: proc(overlay, name, caption: string, width: f32, open: ^bool) -> bool {
	t := ui.theme
	clay._OpenElementWithId(clay.ID(overlay))
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
		floating = {attachTo = .Root, zIndex = 50},
		backgroundColor = {0, 0, 0, 110},
	})
	clay._OpenElementWithId(clay.ID(name))
	clay.ConfigureOpenElement({
		layout = {sizing = {fixed(maintenance_width(width)), fit()}, layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	})
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = {pxu(SPACE_4), pxu(SPACE_3), pxu(SPACE_2), pxu(SPACE_2)}, childAlignment = {y = .Center}},
		backgroundColor = t.raised,
		border = {color = t.divider, width = {bottom = 1}},
	}) {
		title(caption)
		if open != nil {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if close_button(fmt_tprint(name, "-close")) {
				open^ = false
				ui.again = true
			}
		}
	}
	return true
}

@(deferred_none = clay._CloseElement)
maintenance_body :: proc(id: string) -> bool {
	clay._OpenElementWithId(clay.ID(id))
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), clay.SizingFit({max = ui.height - px(144)})}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	})
	return true
}

@(deferred_none = clay._CloseElement)
maintenance_actions :: proc() -> bool {
	clay._OpenElement()
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), childAlignment = {x = .Right, y = .Center}},
		border = {color = ui.theme.divider, width = {top = 1}},
	})
	return true
}

// Opens the window on a route's plan, or on the setup running.
setup_open :: proc(route: domain.Setup_Route) {
	m := &app.setup
	m.open = true
	ui.again = true
	if m.running != nil && !job_done(m.running) {
		return
	}
	job_drop(&m.running)
	m.route = route
	setup_replan()
}

@(private = "file")
setup_replan :: proc() {
	m := &app.setup
	job_drop(&m.plan_job)
	job := job_new(.Setup_Plan)
	job.options = setup_options()
	m.plan_job = job_go(job)
}

// The options of the window's route: a Fix is for the install in use.
@(private = "file")
setup_options :: proc() -> usecases.Setup_Options {
	m := &app.setup
	options := usecases.Setup_Options{route = m.route, hook = !m.no_hook}
	if m.route == .Fix {
		options.engine = app.engine
	}
	return options
}

setup_poll :: proc() {
	m := &app.setup
	if job_done(m.running) && !m.refreshed {
		// What is installed now: the saved install is the one set up.
		m.refreshed = true
		install_refresh()
		doctor_run()
		ui.again = true
	}
}

@(private = "file")
setup_start :: proc() {
	m := &app.setup
	job := job_new(.Setup)
	// The run keeps its own copy: the plan's job is dropped while it runs.
	job.plan = clone_plan(m.plan_job.plan, job_allocator(job))
	job.options = setup_options()
	job.log.allocator = job_allocator(job)
	job_drop(&m.plan_job)
	m.refreshed = false
	m.console = true
	m.unpinned = false
	m.running = job_go(job)
}

@(private = "file")
clone_plan :: proc(plan: domain.Setup_Plan, allocator := context.allocator) -> domain.Setup_Plan {
	context.allocator = allocator
	kept := plan
	kept.title = strings.clone(plan.title)
	kept.note = strings.clone(plan.note)
	kept.steps = make([]domain.Setup_Step, len(plan.steps))
	for step, i in plan.steps {
		c := step
		c.title, c.detail, c.checks = strings.clone(step.title), strings.clone(step.detail), strings.clone(step.checks)
		c.finding, c.action = strings.clone(step.finding), strings.clone(step.action)
		c.command = make([]string, len(step.command))
		for arg, j in step.command {
			c.command[j] = strings.clone(arg)
		}
		kept.steps[i] = c
	}
	return kept
}

// The window, drawn over everything when open.
setup_modal :: proc() {
	m := &app.setup
	if !m.open {
		return
	}
	running := m.running != nil && !job_done(m.running)
	ready := job_done(m.plan_job)
	caption := presenters.setup_route_text(m.route)
	if m.running != nil {
		caption = m.running.plan.title
	} else if ready {
		caption = m.plan_job.plan.title
	}
	if maintenance_dialog("setup-overlay", "setup-card", caption, SETUP_WIDTH, running ? nil : &m.open) {
		switch {
		case m.running != nil:
			setup_progress_view()
		case ready:
			setup_plan_view()
		case:
			if maintenance_body("setup-reading") {
				muted("Checking this machine…")
			}
		}
	}
	if !m.open {
		// Closed: what it was doing is over.
		job_drop(&m.running)
		if !job_done(m.plan_job) {
			job_drop(&m.plan_job)
		}
	}
}

@(private = "file")
setup_steps :: proc(plan: domain.Setup_Plan) {
	t := ui.theme
	room := px(maintenance_width(SETUP_WIDTH) - 72)
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom},
		border = {color = t.divider, width = {betweenChildren = 1}},
	}) {
		for step, i in plan.steps {
			g := Glyph.Info
			switch step.check {
			case .Pass:
				g = .Success
			case .Unknown:
				g = .Warning
			case .Info:
				g = .Info
			case .Fail:
				g = step.actor == .Toolgun ? .Info : step.actor == .User ? .Warning : .Error
			}
			if step_row(g, step.title, setup_step_label(step)) {
				if step.check == .Info {
					muted(break_long_words(step.detail, .Regular, pxu(SIZE_SMALL), room), SIZE_SMALL)
				} else if step.finding != "" {
					muted(break_long_words(step.finding, .Regular, pxu(SIZE_SMALL), room), SIZE_SMALL)
				}
				if step.check == .Fail && step.actor != .Nobody {
					label(break_long_words(step.action, .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL)
				}
				if step.check != .Pass && len(step.command) > 0 {
					command_line(fmt.tprintf("setup-command-%d", i), presenters.command_line(step.command))
				}
			}
		}
	}
}

// When the first failing step is manual, recheck it rather than offering Start.
@(private = "file")
setup_plan_view :: proc() {
	m := &app.setup
	plan := m.plan_job.plan
	first := -1
	has_dotnet := false
	for step, i in plan.steps {
		if step.check == .Fail {
			if first < 0 {
				first = i
			}
			has_dotnet ||= step.kind == .Dotnet_Variables
		}
	}
	needed := first >= 0
	blocked := needed && plan.steps[first].actor != .Toolgun
	if maintenance_body("setup-steps") {
		if plan.note != "" {
			body(break_long_words(plan.note, .Regular, pxu(SIZE_BODY), px(maintenance_width(SETUP_WIDTH) - 36)))
		}
		switch {
		case !needed:
			severity(.Success, "No changes needed")
		case blocked:
			if banner(.Warning) {
				glyph(.Warning)
				banner_body("setup-blocker", fmt.tprintf("%s. Check again when done.", plan.steps[first].action))
			}
		case:
			muted("Toolgun checks each change and stops when a step needs your input. The system asks before running anything as root.", SIZE_SMALL)
		}
		if has_dotnet {
			if row() {
				use_hook := !m.no_hook
				if check("setup-hook", "Use the toolgun hook to clear .NET variables instead of env -u", &use_hook) {
					m.no_hook = !use_hook
					setup_replan()
					return
				}
			}
		}
		setup_steps(plan)
	}
	if maintenance_actions() {
		can_start := needed && !blocked
		if button("setup-check", "Check again", can_start ? .Normal : .Primary) {
			setup_replan()
			return
		}
		if can_start && (button("setup-go", "Start", .Primary) || key_pressed(sdl.K_RETURN)) {
			setup_start()
		}
	}
}

// What a step's state is called beside it.
@(private = "file")
setup_step_label :: proc(step: domain.Setup_Step) -> string {
	switch presenters.setup_step_word(step) {
	case "ok":
		return "OK"
	case "todo":
		return "Automatic"
	case "you":
		return "Manual"
	case "no":
		return "Not yet possible"
	case "warn":
		return "Not checked"
	}
	return ""
}

// The setup running: each step with how it went, and the console.
@(private = "file")
setup_progress_view :: proc() {
	m := &app.setup
	t := ui.theme
	job := m.running
	plan := job.plan
	done := job_done(job)
	if maintenance_body("setup-run-steps") {
		if done {
			if job.ok {
				severity(.Success, plan.route == .Fix ? "Setup repaired" : "s&box installed and selected")
			} else if job.error != "" {
				if banner(.Error) {
					glyph(.Error)
					banner_body("setup-failure", job.error)
				}
			}
		}
		setup_outcomes(job)
		if row() {
			if link("setup-console", m.console ? "Hide console" : "Show console", size = SIZE_SMALL) {
				m.console = !m.console
			}
			if link("setup-copy-log", "Copy log", size = SIZE_SMALL) {
				copy_text(log_text(job))
			}
		}
		if m.console {
			console_view(job, "setup-console-box", &m.unpinned)
		}
	}
	if maintenance_actions() {
		if done {
			if !job.ok && button("setup-again", "Check again") {
				job_drop(&m.running)
				setup_replan()
			}
		} else {
			label("Steam continues downloads already started.", t.text_muted, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if button("setup-stop", "Stop") {
				job_drop(&m.running)
				m.open = false
			}
			if button("setup-hide", "Hide") {
				m.open = false
			}
		}
	}
}

@(private = "file")
setup_outcomes :: proc(job: ^Job) {
	plan := job.plan
	done := job_done(job)
	current := usecases.setup_step_running(&job.setup)
	state, permille := usecases.update_state(&job.setup.update)
	if column(0) {
		for step, i in plan.steps {
			outcome := usecases.setup_outcome(&job.setup, i)
			if done && outcome == .Running {
				outcome = .Failed
			}
			g := Glyph.None
			switch outcome {
			case .Pending:
				g = .None
			case .Running:
				g = .Info
			case .Done:
				g = .Success
			case .Warning:
				g = .Warning
			case .Failed:
				g = .Error
			}
			if step_row(g, step.title, presenters.setup_outcome_text(outcome, state, permille)) {
				if i == current && outcome == .Running && permille >= 0 {
					progress_bar(permille)
				}
			}
		}
	}
}

// A step: its glyph, title and state on one line, and a column under the
// title for what the caller adds.
@(private = "file", deferred_none = close_two)
step_row :: proc(g: Glyph, text: string, state: string) -> bool {
	t := ui.theme
	clay._OpenElement()
	clay.ConfigureOpenElement({layout = {sizing = {grow(), fit()}, padding = {top = pxu(SPACE_1), bottom = pxu(SPACE_1)}, childGap = pxu(SPACE_2), childAlignment = {y = .Top}}})
	if clay.UI()({layout = {sizing = {fixed(16), fit()}, padding = {top = pxu(SPACE_1) / 2}}}) {
		if g != .None {
			glyph(g)
		}
	}
	clay._OpenElement()
	clay.ConfigureOpenElement({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}})
	if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3)}}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(text, t.text, SIZE_BODY, .Semibold)
		}
		label(state, t.text_muted, SIZE_SMALL, wrap = .None)
	}
	return true
}

@(private = "file")
close_two :: proc() {
	clay._CloseElement()
	clay._CloseElement()
}

// The same platform-specific setup routes on Home and Install.
setup_offer :: proc(id: string) {
	if clay.UI(clay.ID(id))({
		layout = {sizing = {grow(), fit()}, padding = {top = pxu(SPACE_3)}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		border = {color = ui.theme.divider, width = {top = 1}},
	}) {
		heading("Set up s&box")
		#partial switch setup_host() {
		case .Darwin:
			muted("On macOS, toolgun installs Windows Steam and s&box under Wine in its own folder.", SIZE_SMALL)
		case .Windows:
			muted("Install s&box and its editor through Steam.", SIZE_SMALL)
		case:
			muted("Install the native Linux build through Steam with Vulkan and environment checks, or build sbox-public from source.", SIZE_SMALL)
		}
		if row() {
			#partial switch setup_host() {
			case .Darwin:
				if button(fmt.tprintf("%s-mac", id), "Set up with Wine…", .Primary) {
					setup_open(.Steam)
				}
			case .Windows:
				if button(fmt.tprintf("%s-steam", id), "Set up through Steam…", .Primary) {
					setup_open(.Steam)
				}
			case:
				if button(fmt.tprintf("%s-steam", id), "Set up through Steam", .Primary) {
					setup_open(.Steam)
				}
				if button(fmt.tprintf("%s-source", id), "Build from source") {
					setup_open(.Source)
				}
			}
		}
	}
}
