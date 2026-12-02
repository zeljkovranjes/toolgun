package main

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

import sdl "vendor:sdl3"

import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The update window over the current screen: which installs to update, then how
// each update goes, with a console of everything it does.
Update_Modal :: struct {
	open:         bool,
	// How each install found can be updated, and which are ticked.
	targets_job:  ^Job,
	chosen:       [dynamic]bool,
	running:      ^Job,
	console:      bool,
	// The console stays on its newest line until it is scrolled up, and again
	// once it is scrolled back down.
	unpinned:     bool,
	// The report and lookup are read again once an update ends.
	refreshed:    bool,
}

// How many of the newest console lines the window draws; Copy log copies all.
CONSOLE_LINES :: 200
CONSOLE_HEIGHT :: 220
UPDATE_WIDTH :: 680

update_open :: proc() {
	m := &app.update
	m.open = true
	ui.again = true
	if m.running != nil {
		// An update runs or has run: show it.
		return
	}
	job_drop(&m.targets_job)
	clear(&m.chosen)
	m.targets_job = job_go(job_new(.Update_Targets))
}

update_poll :: proc() {
	m := &app.update
	if job_done(m.targets_job) && len(m.chosen) != len(m.targets_job.targets) {
		// The install in use is ticked; the others wait for a choice.
		clear(&m.chosen)
		for target in m.targets_job.targets {
			in_use := false
			if engine, ok := app.engine.?; ok {
				in_use = engine.path == target.engine.path
			}
			append(&m.chosen, in_use && target.kind != .Copy)
		}
		if len(m.targets_job.targets) == 1 && m.targets_job.targets[0].kind != .Copy {
			m.chosen[0] = true
		}
		ui.again = true
	}
	if job_done(m.running) && !m.refreshed {
		// What is installed now: the lookup and the report read again.
		m.refreshed = true
		install_refresh()
		doctor_run()
		ui.again = true
	}
}

@(private = "file")
update_start :: proc() {
	m := &app.update
	targets := m.targets_job.targets
	job := job_new(.Update)
	list := make([dynamic]usecases.Update_Target, job_allocator(job))
	for target, i in targets {
		if m.chosen[i] {
			append(&list, target)
		}
	}
	job.targets = list[:]
	job.finished = make([]bool, len(list), job_allocator(job))
	job.errors = make([]string, len(list), job_allocator(job))
	job.log.allocator = job_allocator(job)
	m.refreshed = false
	m.running = job_go(job)
}

// The update job's thread: each target in turn, every line it says stamped
// with the local time and kept for the console.
update_run :: proc(job: ^Job) {
	region, _ := timezone.region_load("local", job_allocator(job))
	Sink :: struct {
		job:    ^Job,
		region: ^datetime.TZ_Region,
	}
	sink := Sink{job, region}
	log := usecases.Line_Handler {
		procedure = proc(data: rawptr, line: string) {
			sink := (^Sink)(data)
			moment, _ := time.time_to_datetime(time.now())
			if sink.region != nil {
				moment = timezone.datetime_to_tz(moment, sink.region)
			}
			job := sink.job
			sync.mutex_lock(&job.log_lock)
			append(&job.log, Log_Line{fmt.aprintf("%02d:%02d:%02d", moment.hour, moment.minute, moment.second, allocator = job_allocator(job)), job_text(job, line)})
			sync.mutex_unlock(&job.log_lock)
			wake()
		},
		data = &sink,
	}
	for target, i in job.targets {
		sync.atomic_store(&job.current, i)
		job.update = {}
		ok, error := usecases.update_install(app.services, target, log, &job.update)
		job.errors[i] = ok ? "" : job_text(job, error)
		sync.atomic_store(&job.finished[i], true)
		if usecases.progress_cancelled(&job.update.base) || usecases.progress_cancelled(&job.progress) {
			break
		}
		wake()
	}
}

// The window, drawn over everything when open.
update_modal :: proc() {
	m := &app.update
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
	if clay.UI(clay.ID("update-overlay"))({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
		floating = {attachTo = .Root, zIndex = 50},
		backgroundColor = {0, 0, 0, 110},
	}) {
		if clay.UI(clay.ID("update-card"))({
			layout = {sizing = {fixed(UPDATE_WIDTH), fit()}, padding = pad(SPACE_6, SPACE_6), childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER * 2)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			title("Update s&box")
			if m.running != nil {
				update_progress_view()
			} else {
				update_choice_view()
			}
		}
	}
}

// Which installs to update. Several found (copies, a checkout beside Steam's)
// are all listed, the ones with the same version marked, and the user ticks.
@(private = "file")
update_choice_view :: proc() {
	m := &app.update
	t := ui.theme
	if !job_done(m.targets_job) || len(m.chosen) != len(m.targets_job.targets) {
		muted("Looking at the installs…")
		return
	}
	targets := m.targets_job.targets
	if len(targets) > 1 {
		body(fmt.tprintf("toolgun found %d s&box installs. Tick the ones to update:", len(targets)))
	}
	for target, i in targets {
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3), childAlignment = {y = .Top}}}) {
			updatable := target.kind != .Copy
			if len(targets) > 1 {
				checkbox("update-choice", &m.chosen[i], updatable, u32(i))
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
				mono(target.engine.path)
				what := presenters.update_target_text(target)
				if same := presenters.same_version_as(targets, i); same > 0 {
					what = fmt.tprintf("%s; same version as %s", what, targets[same - 1].engine.path)
				}
				label(fmt.tprintf("%s, %s: %s", presenters.version_text(target.engine), presenters.update_kind_text(target), what), updatable ? t.text_muted : t.disabled, SIZE_SMALL)
			}
		}
	}
	muted("Steam updates s&box by itself once s&box and its editor are closed; toolgun waits for that, asks Steam if it has not started, and shows every step. A checkout is pulled from GitHub and set up again.", SIZE_SMALL)

	any := false
	for chosen in m.chosen {
		any ||= chosen
	}
	if row() {
		if button("update-go", "Update", .Primary, any) || any && key_pressed(sdl.K_RETURN) {
			update_start()
		}
		if button("update-cancel", "Cancel") {
			m.open = false
		}
	}
}

// How each update goes, and the console.
@(private = "file")
update_progress_view :: proc() {
	m := &app.update
	t := ui.theme
	job := m.running
	done := job_done(job)
	current := sync.atomic_load(&job.current)
	for target, i in job.targets {
		finished := sync.atomic_load(&job.finished[i])
		state, permille := usecases.Update_State.Starting, -1
		switch {
		case finished && job.errors[i] == "":
			state, permille = .Done, 1000
		case finished:
			state = .Failed
		case i == current && !done:
			state, permille = usecases.update_state(&job.update)
		case done:
			// Stopped before it came to this one.
			state = .Failed
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3), childAlignment = {y = .Center}}}) {
				g := Glyph.Info
				#partial switch state {
				case .Done:
					g = .Success
				case .Failed:
					g = .Error
				case .Waiting_For_Close, .Paused:
					g = .Warning
				}
				glyph(g)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					mono(target.engine.path)
				}
				label(presenters.update_state_text(state, permille), t.text, SIZE_BODY, .Semibold, .None)
			}
			if !finished && i == current && !done && permille >= 0 {
				progress_bar(permille)
			}
			if finished && job.errors[i] != "" {
				label(job.errors[i], t.error, SIZE_SMALL)
			}
			if done && !finished {
				muted("Not updated: the update was stopped", SIZE_SMALL)
			}
		}
	}

	if row() {
		if link("update-console", m.console ? "Hide console" : "Show console", size = SIZE_SMALL) {
			m.console = !m.console
		}
		if link("update-copy-log", "Copy log", size = SIZE_SMALL) {
			copy_text(update_log_text(job))
		}
	}
	if m.console {
		console_view(job)
	} else {
		// The latest line, so the update shows it is alive without the console.
		sync.mutex_lock(&job.log_lock)
		if n := len(job.log); n > 0 {
			line := job.log[n - 1]
			label(fmt.tprintf("%s  %s", line.clock, line.text), t.text_muted, SIZE_SMALL, .Mono)
		}
		sync.mutex_unlock(&job.log_lock)
	}

	if row() {
		if done {
			if button("update-close", "Close", .Primary) {
				m.open = false
				job_drop(&m.running)
			}
		} else {
			if button("update-stop", "Stop") {
				job_drop(&m.running)
				m.open = false
			}
			if button("update-hide", "Hide") {
				m.open = false
			}
			muted("Steam goes on by itself if you stop following it.", SIZE_SMALL)
		}
	}
}

// The newest console lines, scrolled to the last unless scrolled up.
@(private = "file")
console_view :: proc(job: ^Job) {
	m := &app.update
	t := ui.theme
	id := clay.ID("update-console-box")
	if data := clay.GetScrollContainerData(id); data.found {
		bottom := -max(0, data.contentDimensions.height - data.scrollContainerDimensions.height)
		switch {
		case ui.wheel.y > 0 && hovered(id):
			m.unpinned = true
		case data.scrollPosition.y <= bottom + px(2):
			m.unpinned = false
		}
		if !m.unpinned {
			data.scrollPosition.y = bottom
		}
	}
	if clay.UI(id)({
		layout = {sizing = {grow(), fixed(CONSOLE_HEIGHT)}, padding = pad(SPACE_2, SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border, width = clay.BorderOutside(1)},
		// Clipped up and down only, so long lines wrap to the box's width.
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		sync.mutex_lock(&job.log_lock)
		defer sync.mutex_unlock(&job.log_lock)
		lines := job.log[max(0, len(job.log) - CONSOLE_LINES):]
		if len(lines) == 0 {
			label("Nothing yet", t.text_muted, SIZE_SMALL, .Mono, .None)
		}
		for line in lines {
			label(fmt.tprintf("%s  %s", line.clock, line.text), t.text, SIZE_SMALL, .Mono)
		}
	}
}

@(private = "file")
update_log_text :: proc(job: ^Job) -> string {
	b := strings.builder_make(context.temp_allocator)
	sync.mutex_lock(&job.log_lock)
	for line in job.log {
		fmt.sbprintfln(&b, "%s  %s", line.clock, line.text)
	}
	sync.mutex_unlock(&job.log_lock)
	return strings.to_string(b)
}
