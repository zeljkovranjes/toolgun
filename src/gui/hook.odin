package main

import "core:fmt"
import "core:strings"

import "../presenters"
import clay "../vendor/clay"

// toolgun's hook in s&box, on the Install screen: on or off, where it goes in,
// and what it last did.
Hook_State :: struct {
	shown:        ^Job,
	job:          ^Job,
	message:      string,
	failed:       bool,
	show_options: bool,
	show_log:     bool,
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
			section_label("Editor hook")
			muted("Looking at the hook…")
		}
		return
	}
	status := s.shown.hook
	steam_stale := false
	for launch in status.launches {
		steam_stale ||= status.enabled ? !launch.hooked || !launch.up_to_date : launch.hooked
	}
	busy := s.job != nil

	if column(SPACE_2) {
		// Steam rewrites launch options on exit. Say so before offering a
		// change that requires restarting it.
		restart := status.steam_running && len(status.launches) > 0
		if row() {
			section_label("Editor hook")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if busy {
				muted("Applying…", SIZE_SMALL)
			} else if restart {
				label("Changing this restarts Steam", t.warning, SIZE_SMALL)
			}
			heading(status.enabled ? "On" : "Off")
			enabled := status.enabled
			if check(enabled ? "hook-off" : "hook-on", "", &enabled, !busy) {
				hook_turn(enabled, true)
			}
		}
		muted("Load toolgun when a project opens for faster loads, hot reload, the editor button and MCP tools. The hook changes s&box in memory only.", SIZE_SMALL)
		if steam_stale {
			if row() {
				glyph(.Warning)
				body("Steam launch options are out of date.")
				if button("hook-update-steam", "Update options", .Primary, !busy) {
					hook_turn(status.enabled, true)
				}
			}
		}
		if s.message != "" {
			label(break_long_words(s.message, .Regular, pxu(SIZE_SMALL), px(main_content_width())), s.failed ? t.error : t.text_muted, SIZE_SMALL)
		}
		options_closed := !s.show_options
		if disclosure("hook-options", "Hook file and Steam launch options", &options_closed) {
			rows := make([dynamic][]string, context.temp_allocator)
			append(&rows, presenters.row("file", status.installed ? status.path : fmt.tprintf("%s (not installed)", status.path)))
			for launch in status.launches {
				append(&rows, presenters.row(presenters.hook_launch_name(launch), launch.options != "" ? launch.options : "(Steam's default)"))
			}
			main_details(rows[:], label_width = 120)
		}
		s.show_options = !options_closed
		if status.log != "" {
			log_closed := !s.show_log
			if disclosure("hook-log", "Latest hook activity", &log_closed) {
				lines := strings.split_lines(strings.trim_space(status.log), context.temp_allocator)
				if column(SPACE_1) {
					for line in lines[max(0, len(lines) - 6):] {
						label(break_long_words(line, .Regular, pxu(SIZE_SMALL), px(main_content_width())), t.text_muted, SIZE_SMALL, .Regular)
					}
				}
			}
			s.show_log = !log_closed
		}
		command_line("hook-command", presenters.toolgun_command("hook", status.enabled ? "off" : "on", "--restart-steam"))
	}
}
