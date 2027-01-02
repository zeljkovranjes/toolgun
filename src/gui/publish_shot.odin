package main

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../jsondoc"
import "../presenters"
import "../usecases"

// Publish in shot mode (toolgun-gui --screenshot … --window publish). Without
// --publish-state the window runs for real, as a person would see it: it logs
// in through Steam, checks and draws the model and looks the address up, and
// the shot is taken once all of that has settled (or after 30 s). With a
// state, the account and the publish are stood in for, so each state is shot
// without Steam or sbox.game.
//
//   --publish-model PATH    the model opened
//   --publish-state STATE   live: the real flow, then Publish pressed as a
//                           click would (a question answered "Publish
//                           without"); the shot is of the screen it ends on,
//                           after at most 5 minutes, and one line on stderr
//                           says how it went. Needs --publish-team and
//                           --publish-ident, and presses only when logged in.
//                           Stood in for: connecting, closed, ready, ragdoll
//                           or collision (the question asked), sending, done
//                           or error
//   --publish-ident IDENT   the address typed in
//   --publish-title TITLE   the name typed in
//   --publish-picture PATH  a picture chosen in place of the model view
//   --publish-teams N       the stood-in account's teams (2 by default; 0
//                           shows how a first team is made)
//   --publish-team IDENT    the team used last time
//   --publish-menu WHICH    team or licence: that drop-down open
@(private = "file")
publish_shot: struct {
	model, state, picture, teams, team, menu, ident, title: string,
	finished:  bool,
	// The real flow: when the shot began, the fields typed in, frames in a
	// row it has been settled, and when Publish was pressed (0 before).
	began:     u64,
	typed:     bool,
	calm:      int,
	pressed:   u64,
}

// How long the real flow may take to settle, and a live publish to end.
@(private = "file")
SETTLE_MS :: 30_000
@(private = "file")
PUBLISH_MS :: 300_000

publish_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--publish-model":
		publish_shot.model = value
	case "--publish-state":
		publish_shot.state = value
	case "--publish-picture":
		publish_shot.picture = value
	case "--publish-teams":
		publish_shot.teams = value
	case "--publish-team":
		publish_shot.team = value
	case "--publish-menu":
		publish_shot.menu = value
	case "--publish-ident":
		publish_shot.ident = value
	case "--publish-title":
		publish_shot.title = value
	}
}

// Whether the window runs for real rather than stood in for.
@(private = "file")
publish_shot_real :: proc() -> bool {
	return publish_shot.state == "" || publish_shot.state == "live"
}

publish_shot_start :: proc() {
	if shot.window != .Publish {
		return
	}
	publish_open_window()
	s := &app.publish
	publish_shot.began = sdl.GetTicks()
	// Remembered for this run only: a shot writes no settings.
	if publish_shot.team != "" {
		jsondoc.set(&app.gui, PUBLISH_TEAM_SETTING, publish_shot.team)
	}
	switch publish_shot.state {
	case "", "closed", "live":
	case "connecting":
		// A login that does not end.
		job := job_new(.Publish_Connect)
		job.publish.staged, job.publish.hold = true, true
		s.connecting = job_go(job)
	case:
		// Logged in, with two teams or as many as asked.
		job := job_new(.Publish_Connect)
		job.publish.staged = true
		count, given := strconv.parse_int(publish_shot.teams)
		orgs := make([]usecases.Publish_Org, given ? max(count, 0) : 2, job_allocator(job))
		for &o, i in orgs {
			switch i {
			case 0:
				o = {ident = "example", title = "Example Team"}
			case 1:
				o = {ident = "workshop", title = "Workshop"}
			case:
				o = {ident = fmt.aprintf("team%02d", i, allocator = job_allocator(job)), title = fmt.aprintf("Team %d", i, allocator = job_allocator(job))}
			}
		}
		job.publish.account = {state = .Connected, name = "player", orgs = orgs}
		job.ok = true
		s.connecting = job_go(job)
	}
	if publish_shot.model == "" && !publish_shot_real() {
		publish_shot.finished = true
	}
}

publish_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Publish && !publish_shot.finished
}

// Puts the window in the state asked for once the model is read.
publish_shot_drive :: proc() {
	if !publish_shot_pending() {
		return
	}
	if publish_shot_real() {
		publish_shot_drive_real()
		return
	}
	s := &app.publish
	// The model is opened once the install is found, as a user would.
	if lookup := app.install.lookup; lookup != nil && !job_done(lookup) {
		return
	}
	if s.path == "" {
		publish_open_file(publish_shot.model)
		if publish_shot.picture != "" {
			publish_picture_set(publish_shot.picture)
		}
		return
	}
	if s.opening != nil || s.connecting != nil && publish_shot.state != "connecting" {
		return
	}
	publish_shot.finished = true
	check := publish_check()
	if check == nil {
		return
	}
	// What the check would say of a rigged character without a ragdoll.
	stem := filepath.stem(s.path)
	check.model = s.path
	check.title = strings.to_upper(stem[:1], windows[.Publish].ctx.allocator)
	check.title = strings.concatenate({check.title, stem[1:]}, windows[.Publish].ctx.allocator)
	check.ident = strings.to_lower(stem, windows[.Publish].ctx.allocator)
	check.has_ragdoll, check.can_add_ragdoll = false, true
	check.has_collision, check.can_add_collision = true, false
	if publish_shot.state == "collision" {
		// A prop with nothing solid.
		check.has_ragdoll, check.can_add_ragdoll = true, false
		check.has_collision, check.can_add_collision = false, true
	}
	field_set(&s.title, check.title)
	field_set(&s.ident, check.ident)
	switch publish_shot.menu {
	case "team":
		s.team_menu, s.menu.menu_reveal = true, true
	case "licence":
		s.licence_menu, s.menu.menu_reveal = true, true
	}
	switch publish_shot.state {
	case "ragdoll", "collision":
		publish_press()
	case "sending":
		job := job_new(.Publish_Send)
		job.publish.staged, job.publish.hold = true, true
		job.publish.request.title = job_text(job, check.title)
		job.publish.stage = i32(Publish_Stage.Sending)
		files := make([]usecases.Publish_File, 6, job_allocator(job))
		files[0] = {name = "models/body.vmdl_c", size = 3_400_000, state = .Uploaded}
		files[1] = {name = "materials/skin.vmat_c", size = 2_100, state = .Uploaded}
		files[2] = {name = "materials/skin_color.vtex_c", size = 5_600_000, state = .Uploading}
		files[3] = {name = "materials/skin_normal.vtex_c", size = 5_600_000, state = .Waiting}
		files[4] = {name = "materials/eyes.vmat_c", size = 1_900, state = .Already_There}
		files[5] = {name = "materials/eyes.vtex_c", size = 700_000, state = .Already_There}
		job.publish.plan = {files = files, bytes = 15_304_000}
		job.progress.count = 5_300_000
		s.sending = job_go(job)
	case "done", "error":
		job := job_new(.Publish_Send)
		job.publish.staged = true
		job.publish.request.title = job_text(job, check.title)
		job.publish.request.org = job_text(job, "example")
		job.publish.request.ident = job_text(job, check.ident)
		if publish_shot.state == "done" {
			job.ok = true
			url := job_text(job, strings.concatenate({"https://sbox.game/example/", check.ident}, context.temp_allocator))
			job.publish.result = {url = url, edit_url = job_text(job, strings.concatenate({url, "/edit"}, context.temp_allocator)), created = true, uploaded = 4, skipped = 2, bytes_uploaded = 14_602_000, seconds = 21}
		} else {
			job.error = job_text(job, "sbox.game could not be reached. Check the connection and publish again.")
		}
		s.sending = job_go(job)
	}
	windows[.Publish].again = true
}

// The real flow: the model opened and the fields typed in once it is read;
// the shot waits for everything to settle, and live presses Publish then
// waits for it to end.
@(private = "file")
publish_shot_drive_real :: proc() {
	s := &app.publish
	now := sdl.GetTicks()
	if lookup := app.install.lookup; lookup != nil && !job_done(lookup) {
		return
	}
	if publish_shot.model != "" && s.path == "" && s.error == "" {
		publish_open_file(publish_shot.model)
		if publish_shot.picture != "" {
			publish_picture_set(publish_shot.picture)
		}
		return
	}
	// Typed in once the check has filled in its suggestions.
	if !publish_shot.typed && s.opened != nil && s.filled_for == s.path {
		publish_shot.typed = true
		if publish_shot.title != "" {
			field_set(&s.title, publish_shot.title)
		}
		if publish_shot.ident != "" {
			field_set(&s.ident, publish_shot.ident)
		}
	}
	if publish_shot.pressed == 0 {
		// Settled for a few frames in a row, so a job one frame starts is seen.
		publish_shot.calm = publish_shot_settled() ? publish_shot.calm + 1 : 0
		if publish_shot.calm < 5 && now - publish_shot.began < SETTLE_MS {
			return
		}
		if publish_shot.state != "live" {
			publish_shot.finished = true
			return
		}
		if reason := publish_shot_refusal(); reason != "" {
			fmt.eprintfln("toolgun: not published: %s", reason)
			publish_shot.finished = true
			return
		}
		publish_shot.pressed = max(now, 1)
		publish_press()
		return
	}
	if s.asking != .None {
		// Until it counts as read.
		publish_answer(false)
		return
	}
	if s.sending != nil {
		if now - publish_shot.pressed >= PUBLISH_MS {
			fmt.eprintln("toolgun: not published: the publish did not end within 5 minutes")
			publish_shot.finished = true
		}
		return
	}
	switch job := s.sent; {
	case job == nil:
		fmt.eprintln("toolgun: not published: Publish did not start")
	case job.ok:
		fmt.eprintfln("toolgun: published %s at %s", job.publish.request.title, job.publish.result.url)
	case:
		fmt.eprintfln("toolgun: not published: %s", job.error)
	}
	publish_shot.finished = true
}

// Whether the real flow has come to rest: the login done (or waiting on
// Steam), the model checked and drawn, the picture read, the address looked up.
@(private = "file")
publish_shot_settled :: proc() -> bool {
	s := &app.publish
	_, looked := s.steam_open.?
	switch {
	case s.connecting != nil, publish_account() == nil && !looked:
		return false
	case publish_shot.model != "" && (s.opening != nil || s.opened == nil && s.error == ""):
		return false
	case s.view_of != s.opened, s.picture != "" && !job_done(s.picture_job):
		return false
	case s.lookup != nil, s.lookup_key != "" && publish_found() == nil:
		return false
	}
	return true
}

// Why live does not press Publish; "" when it does.
@(private = "file")
publish_shot_refusal :: proc() -> string {
	switch {
	case publish_shot.team == "" || publish_shot.ident == "":
		return "live needs --publish-team and --publish-ident"
	case !publish_connected():
		account := publish_account()
		return account != nil ? presenters.publish_account_text(account^) : "Steam is not open."
	case publish_team_ident() != publish_shot.team:
		return fmt.tprintf("the account has no team %s", publish_shot.team)
	}
	return publish_blocked()
}
