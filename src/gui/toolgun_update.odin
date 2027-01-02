package main

import "core:fmt"
import "core:os"
import "core:strings"

import sdl "vendor:sdl3"

import "../adapters"
import "../usecases"
import clay "../vendor/clay"

// Toolgun updating itself: the version line at the bottom of Home, and the
// window that downloads a release and restarts into it.
Toolgun_Update :: struct {
	// Empty for a build that is not a packaged release: it never updates.
	version:         string,
	check, download: ^Job,
	open:            bool,
	problem:         string,
	// What was asked of the launcher while a download had to be cancelled first.
	leaving:         enum {
		No,
		Close,
		Quit,
	},
	// The updater has taken over: the process ends without drawing again.
	restarting:      bool,
}

toolgun_update_start :: proc() {
	u := &app.self_update
	u.version = usecases.toolgun_version(app.services)
	if shot.path != "" || u.version == "" {
		return
	}
	adapters.toolgun_cleanup()
	if len(os.args) == 2 && os.args[1] == "--update-failed" {
		u.problem = "Toolgun could not be updated and is unchanged. Close other copies of Toolgun and try again."
		u.open = true
	}
	if gui_setting("toolgun_updates") != "off" {
		toolgun_check_start()
	}
}

@(private = "file")
toolgun_check_start :: proc() {
	u := &app.self_update
	if jobs_busy(u.check) {
		return
	}
	job_drop(&u.check)
	job := job_new(.Toolgun_Check)
	job.title = job_text(job, u.version)
	u.check = job_go(job)
}

@(private = "file")
toolgun_available :: proc() -> string {
	u := &app.self_update
	return job_done(u.check) ? u.check.release.version : ""
}

// Restarting ends every window: nothing may be open or running that it would lose.
@(private = "file")
toolgun_update_block :: proc() -> string {
	for &w in windows {
		if w.kind != .Main && w.window != nil {
			return "Close the other Toolgun windows before updating: restarting would lose their work."
		}
	}
	if jobs_busy(app.update.running, app.setup.running, app.hook.job, app.doctor.moving, app.project.opening, app.project.moving, app.new.creating) {
		return "Wait for the running task to finish before updating Toolgun."
	}
	return ""
}

@(private = "file")
toolgun_install_start :: proc() {
	u := &app.self_update
	if u.download != nil {
		return
	}
	u.problem = toolgun_update_block()
	if u.problem != "" {
		return
	}
	job := job_new(.Toolgun_Download)
	job.release = u.check.release
	u.download = job_go_reading(job, u.check)
}

// Cancels a download, then does what was asked: its folder is removed first.
toolgun_update_leave :: proc(quit: bool) -> (cancelling: bool) {
	u := &app.self_update
	if u.download == nil {
		return false
	}
	usecases.progress_cancel(&u.download.progress)
	u.leaving = quit ? .Quit : .Close
	return true
}

toolgun_update_poll :: proc() {
	u := &app.self_update
	job := u.download
	if !job_done(job) {
		return
	}
	switch {
	case usecases.progress_cancelled(&job.progress):
		u.open = false
	case job.error != "":
		u.problem = strings.clone(job.error, windows[.Main].ctx.allocator)
	case:
		u.problem = toolgun_update_block()
		if u.problem == "" {
			if failed := adapters.toolgun_handoff(job.folder, job.release.folder); failed != "" {
				u.problem = fmt.aprintf("Could not start the updater: %s", failed, allocator = windows[.Main].ctx.allocator)
			} else {
				u.restarting = true
				return
			}
		}
	}
	if job.folder != "" {
		_ = app.services.files.remove_tree(job.folder)
	}
	job_drop(&u.download)
	ui.again = true
	leaving := u.leaving
	u.leaving = .No
	switch leaving {
	case .No:
	case .Close:
		window_close(.Main)
	case .Quit:
		event := sdl.Event {
			type = .QUIT,
		}
		_ = sdl.PushEvent(&event)
	}
}

// Floats over the bottom of the drop zone, which keeps its size and centre.
toolgun_update_link :: proc() {
	u := &app.self_update
	if clay.UI(clay.ID("toolgun-version"))({
		layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		floating = {attachTo = .Parent, attachment = {element = .CenterBottom, parent = .CenterBottom}, offset = {0, -px(SPACE_3)}},
	}) {
		if u.version == "" {
			muted("Toolgun development build", SIZE_SMALL)
			return
		}
		label(fmt_tprint("Toolgun v", u.version), ui.theme.text_muted, SIZE_SMALL, .Regular, .None)
		if jobs_busy(u.check) {
			muted("Checking for updates…", SIZE_SMALL)
			return
		}
		available := toolgun_available()
		text := available != "" ? fmt_tprint("Update to v", available) : "Check for updates"
		if link("toolgun-upgrade", text, size = SIZE_SMALL) {
			u.open, u.problem, ui.again = true, "", true
			if available != "" {
				toolgun_install_start()
			} else {
				toolgun_check_start()
			}
		}
	}
}

toolgun_update_modal :: proc() {
	u := &app.self_update
	if !u.open {
		return
	}
	checking := jobs_busy(u.check)
	available := toolgun_available()
	problem := u.problem
	if problem == "" && job_done(u.check) {
		problem = u.check.error
	}
	if maintenance_dialog("toolgun-overlay", "toolgun-card", "Update Toolgun", 440) {
		if maintenance_body("toolgun-progress") {
			switch {
			case u.download != nil:
				step := usecases.progress_count(&u.download.progress)
				switch {
				case usecases.progress_cancelled(&u.download.progress):
					body("Cancelling…")
				case step == adapters.TOOLGUN_VERIFY:
					body("Verifying the download…")
				case step == adapters.TOOLGUN_UNPACK:
					body("Unpacking. Toolgun restarts in a moment…")
				case:
					body(fmt.tprintf("Downloading Toolgun v%s: %d%%", available, step / 10))
				}
				progress_bar(min(step, 1000))
				muted("Toolgun restarts by itself when the update is ready. Your settings, projects and downloaded models stay as they are.", SIZE_SMALL)
			case problem != "":
				label(problem, ui.theme.error)
			case checking:
				body("Checking for updates…")
			case available != "":
				body(fmt_tprint("Toolgun v", available, " is available. You have v", u.version, "."))
			case:
				body(fmt_tprint("Toolgun v", u.version, " is the latest version."))
			}
		}
		if maintenance_actions() {
			switch {
			case u.download != nil:
				if button("toolgun-update-cancel", "Cancel", enabled = !usecases.progress_cancelled(&u.download.progress)) || key_pressed(sdl.K_ESCAPE) {
					usecases.progress_cancel(&u.download.progress)
				}
			case:
				if button("toolgun-update-close", available != "" ? "Not now" : "Close") || key_pressed(sdl.K_ESCAPE) {
					u.open, u.problem, ui.again = false, "", true
				}
				if available != "" {
					if button("toolgun-update-install", "Update and restart", .Primary) {
						toolgun_install_start()
					}
				} else if !checking && problem != "" {
					if button("toolgun-update-retry", "Check again", .Primary) {
						u.problem = ""
						toolgun_check_start()
					}
				}
			}
		}
	}
}
