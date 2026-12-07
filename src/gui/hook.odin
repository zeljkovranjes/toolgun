package main

import "core:fmt"
import "core:strings"

import "../presenters"

// toolgun's hook in s&box, on the Install screen: on or off, where it goes in,
// and what it last did.
Hook_State :: struct {
	shown:   ^Job,
	job:     ^Job,
	message: string,
	failed:  bool,
}

hook_refresh :: proc() {
	s := &app.hook
	if s.job != nil {
		return
	}
	s.job = job_go(job_new(.Hook_Status))
}

hook_poll :: proc() {
	s := &app.hook
	if !job_done(s.job) {
		return
	}
	job := s.job
	if job.kind == .Hook_Set {
		s.failed = !job.ok
		s.message = job.ok ? (job.on ? "The hook is on: s&box's next launch loads it." : "The hook is off: s&box starts as shipped.") : strings.clone(job.error, ui.ctx.allocator)
	}
	job_drop(&s.shown)
	s.shown, s.job = job, nil
	ui.again = true
}

@(private = "file")
hook_turn :: proc(on, restart: bool) {
	s := &app.hook
	if s.job != nil {
		return
	}
	job := job_new(.Hook_Set)
	job.on, job.restart = on, restart
	s.job = job_go(job)
	s.message = ""
}

hook_section :: proc() {
	s := &app.hook
	t := ui.theme
	if s.shown == nil {
		hook_refresh()
		if column(SPACE_2) {
			heading("toolgun in s&box")
			muted("Looking at the hook…")
		}
		return
	}
	status := s.shown.hook
	steam_options := false
	steam_stale := false
	for launch in status.launches {
		steam_options ||= launch.hooked != status.enabled
		steam_stale ||= status.enabled && !launch.up_to_date
	}
	busy := s.job != nil

	if column(SPACE_2) {
		heading("toolgun in s&box")
		body("When the hook is on, s&box's editor loads toolgun as a project opens; it speeds up loads, keeps hot-reload memory flat, and adds toolgun's button and MCP tools. It changes s&box in memory only: turned off, s&box starts as shipped.")
		rows := make([dynamic][]string, context.temp_allocator)
		append(&rows, presenters.row("hook", status.enabled ? "on" : "off"))
		append(&rows, presenters.row("file", status.installed ? status.path : fmt.tprintf("%s (not there yet)", status.path)))
		for launch in status.launches {
			name := presenters.hook_launch_name(launch)
			append(&rows, presenters.row(name, launch.options != "" ? launch.options : "(Steam's default)"))
		}
		key_values(rows[:], label_width = 120)

		// Steam rewrites its launch options when it exits, so it is restarted to change them.
		restart := steam_options || steam_stale || len(status.launches) > 0 && status.steam_running
		if row() {
			if status.enabled {
				if steam_stale {
					if button("hook-update-steam", status.steam_running ? "Update Steam launch options (restarts Steam)" : "Update Steam launch options", .Primary, !busy) {
						hook_turn(true, true)
					}
				}
				if button("hook-off", restart && status.steam_running ? "Turn off (restarts Steam)" : "Turn off", enabled = !busy) {
					hook_turn(false, true)
				}
			} else {
				if button("hook-on", restart && status.steam_running ? "Turn on (restarts Steam)" : "Turn on", .Primary, !busy) {
					hook_turn(true, true)
				}
			}
			if busy {
				muted("Working…")
			}
		}
		if s.message != "" {
			label(s.message, s.failed ? t.error : t.text_muted, SIZE_SMALL)
		}
		if status.log != "" {
			lines := strings.split_lines(strings.trim_space(status.log), context.temp_allocator)
			muted("Latest from the hook", SIZE_SMALL)
			for line in lines[max(0, len(lines) - 6):] {
				label(line, t.text_muted, SIZE_SMALL, .Mono)
			}
		}
		command_line("hook-command", presenters.toolgun_command("hook", status.enabled ? "off" : "on", "--restart-steam"))
	}
}
