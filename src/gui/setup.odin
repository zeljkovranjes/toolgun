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
// How tall the step list grows before it scrolls: the plan, and the run with
// its console under it.
SETUP_STEPS_HEIGHT :: 380
SETUP_RUN_STEPS_HEIGHT :: 260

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
	t := ui.theme
	running := m.running != nil && !job_done(m.running)
	if key_pressed(sdl.K_ESCAPE) && !running {
		m.open = false
		ui.again = true
		return
	}
	if clay.UI(clay.ID("setup-overlay"))({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
		floating = {attachTo = .Root, zIndex = 50},
		backgroundColor = {0, 0, 0, 110},
	}) {
		if clay.UI(clay.ID("setup-card"))({
			layout = {sizing = {fixed(SETUP_WIDTH), fit()}, padding = pad(SPACE_6, SPACE_6), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER * 2)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			switch {
			case m.running != nil:
				setup_progress_view()
			case !job_done(m.plan_job):
				title(presenters.setup_route_text(m.route))
				muted("Looking at this machine…")
				if button("setup-cancel", "Cancel") {
					job_drop(&m.plan_job)
					m.open = false
				}
			case:
				setup_plan_view()
			}
		}
	}
}

// The plan: each step with its check's finding and what is done about it.
@(private = "file")
setup_plan_view :: proc() {
	m := &app.setup
	t := ui.theme
	plan := m.plan_job.plan
	title(plan.title)
	if plan.note != "" {
		body(plan.note)
	}
	if steps_box("setup-steps") {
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
					muted(step.detail, SIZE_SMALL)
				} else if step.finding != "" {
					muted(step.finding, SIZE_SMALL)
				}
				if step.check == .Fail && step.actor != .Nobody {
					label(step.action, t.text, SIZE_SMALL)
				}
				if step.check != .Pass && len(step.command) > 0 {
					command_line(fmt.tprintf("setup-command-%d", i), presenters.command_line(step.command))
				}
			}
		}
	}

	needed := domain.setup_needed(plan)
	// The first step to put right: Start helps only when it is toolgun's.
	first: Maybe(domain.Setup_Step)
	for step in plan.steps {
		if step.check == .Fail {
			first = step
			break
		}
	}
	yours := false
	if step, ok := first.?; ok {
		yours = step.actor != .Toolgun
	}
	has_dotnet := false
	for step in plan.steps {
		has_dotnet ||= step.kind == .Dotnet_Variables && step.check == .Fail
	}
	if has_dotnet {
		if row() {
			use_hook := !m.no_hook
			if checkbox("setup-hook", &use_hook) {
				m.no_hook = !use_hook
				setup_replan()
			}
			label("Clear them with toolgun's run (the hook) in the launch options; off: env -u", t.text, SIZE_SMALL)
		}
	}
	switch {
	case !needed:
		if banner(.Success) {
			glyph(.Success)
			body("Every check passes: nothing to do.")
		}
	case yours:
		step := first.?
		if banner(.Warning) {
			glyph(.Warning)
			body(fmt.tprintf("%s. Check again when it is done.", step.action))
		}
	case:
		muted("toolgun does the steps marked to do and checks each again; it stops at one you have to do. Nothing runs as root without the system asking you first.", SIZE_SMALL)
	}
	if row() {
		can_start := needed && !yours
		if can_start {
			if button("setup-go", "Start", .Primary) || key_pressed(sdl.K_RETURN) {
				setup_start()
			}
		}
		if button("setup-check", "Check again", can_start ? .Normal : .Primary) {
			setup_replan()
		}
		if button("setup-close", "Close") {
			m.open = false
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
		return "toolgun does it"
	case "you":
		return "You do it"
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
	title(plan.title)
	current := usecases.setup_step_running(&job.setup)
	state, permille := usecases.update_state(&job.setup.update)
	if steps_box("setup-run-steps", SETUP_RUN_STEPS_HEIGHT) {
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
	if done {
		if job.ok {
			if banner(.Success) {
				glyph(.Success)
				body(plan.route == .Fix ? "The setup is put right." : "s&box is set up and is the install toolgun uses.")
			}
		} else if job.error != "" {
			if banner(.Error) {
				glyph(.Error)
				body(job.error)
			}
		}
	}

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

	if row() {
		if done {
			if button("setup-done", "Close", .Primary) {
				m.open = false
				job_drop(&m.running)
			}
			if !job.ok && button("setup-again", "Check again") {
				job_drop(&m.running)
				setup_replan()
			}
		} else {
			if button("setup-stop", "Stop") {
				job_drop(&m.running)
				m.open = false
			}
			if button("setup-hide", "Hide") {
				m.open = false
			}
			label("Steam goes on with a download it started.", t.text_muted, SIZE_SMALL)
		}
	}
}

// The steps' list, scrolled when it is taller than the window allows.
@(private = "file", deferred_none = clay._CloseElement)
steps_box :: proc(name: string, height: f32 = SETUP_STEPS_HEIGHT) -> bool {
	clay._OpenElementWithId(clay.ID(name))
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), clay.SizingFit({max = px(height)})}, childGap = pxu(SPACE_3), layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	})
	return true
}

// A step: its glyph, title and state on one line, and a column under the
// title for what the caller adds.
@(private = "file", deferred_none = close_two)
step_row :: proc(g: Glyph, text: string, state: string) -> bool {
	t := ui.theme
	clay._OpenElement()
	clay.ConfigureOpenElement({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3), childAlignment = {y = .Top}}})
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

// A card that says s&box is not set up and offers the routes for this OS:
// on the front page and the Install screen when no install is found.
setup_card :: proc(id: string) {
	t := ui.theme
	if clay.UI(clay.ID(id))({
		layout = {sizing = {fixed(560), fit()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER * 2)),
		border = {color = t.border, width = clay.BorderOutside(1)},
	}) {
		if row() {
			glyph(.Warning)
			heading("s&box isn't set up")
		}
		#partial switch setup_host() {
		case .Darwin:
			body("s&box has no macOS build. toolgun can run its Windows build under Wine, with Windows Steam beside it, all set up in toolgun's folder.")
		case .Windows:
			body("toolgun can install s&box and its editor through Steam, follow the downloads and use the install.")
		case:
			body("toolgun can set it up: through Steam, which runs the Windows build with Proton (it sets Proton, keeps .NET settings meant for Linux away and checks Vulkan), or by building sbox-public from source.")
		}
		if row() {
			#partial switch setup_host() {
			case .Darwin:
				if button(fmt.tprintf("%s-mac", id), "Set up s&box for me", .Primary) {
					setup_open(.Steam)
				}
			case .Windows:
				if button(fmt.tprintf("%s-steam", id), "Set up s&box for me", .Primary) {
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
