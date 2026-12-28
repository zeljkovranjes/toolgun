package main

import "core:fmt"
import "core:math/linalg"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../usecases"
import clay "../vendor/clay"

// Send to Movie Maker: a clip of an animation file, or a finished capture, onto
// a character of the movie that is open in s&box, where it shows from the
// playhead on until the user applies it.

Send_Job :: struct {
	// Reading: the file that is read, and its character's body and how tall it
	// stands.
	file:     string,
	profile:  domain.Body_Profile,
	height:   f32,
	// Sending: the character's folder, the clip and its seconds.
	folder:   string,
	take:     int,
	from, to: f32,
}

Send_Section :: enum {
	Project,
	Animation,
	Character,
}

Send_State :: struct {
	started:     bool,
	using link:  Movie_Link,
	closed:      [Send_Section]bool,
	// A file that is read once it is known which s&box there is.
	wanted:      string,
	reading:     ^Job,
	// The file that is shown, and its clip in the preview.
	shown:       ^Job,
	rig:         Retarget_Rig,
	clip_search: Field,
	// The clip's length and what is used of it, in seconds, once it is read.
	measured:    bool,
	length:      f32,
	from, to:    f32,
	// The chosen character's folder.
	folder:      string,
	sending:     ^Job,
	sent:        bool,
	error:       string,
	camera:      Camera,
	canvas:      Mesh_Canvas,
	last_tick:   u64,
}

// How long s&box has to answer, in milliseconds.
@(private = "file")
SEND_PATIENCE :: 5000

@(private = "file")
SEND_CAMERA :: Camera{angle = .Free, yaw = .6, pitch = .15, zoom = 1, show_mesh = true, hover = -1}

send_open_window :: proc() {
	s := &app.send
	size := [2]i32{1100, 720}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Send, "toolgun · Send to Movie Maker", size, {720, 520}) {
		return
	}
	if s.started {
		// Hold item's window may have put it there meanwhile.
		if s.root != "" {
			s.button = usecases.hold_button(app.services, s.root)
		}
		return
	}
	s.started = true
	s.camera = SEND_CAMERA
	movie_open(&s.link, .Send)
	send_project_set(movie_project_known())
}

send_window_closed :: proc() {
	s := &app.send
	movie_close(&s.link)
	mesh_canvas_release(&s.canvas)
	virtual.arena_destroy(&s.rig.view.arena)
	for job in ([4]^^Job{&s.reading, &s.shown, &s.rig.clip_job, &s.sending}) {
		job_drop(job)
	}
	s^ = {}
}

send_busy :: proc() -> bool {
	s := &app.send
	return s.wanted != "" || jobs_busy(s.reading, s.rig.clip_job, s.sending)
}

send_project_set :: proc(path: string) {
	s := &app.send
	context.allocator = windows[.Send].ctx.allocator
	before := strings.clone(s.root, context.temp_allocator)
	known := movie_project_set(&s.link, path)
	s.closed[.Project] = known && s.button == .Installed
	if s.root != before {
		// What was on its way was for the other project.
		job_drop(&s.sending)
		hold_put_text(&s.asked, "", .Send)
		hold_put_text(&s.live_text, "", .Send)
		usecases.hold_live_delete(&s.live, windows[.Send].ctx.allocator)
		hold_put_text(&s.folder, "", .Send)
		s.live_at = 0
		send_touched()
	}
	windows[.Send].again = true
}

send_open_file :: proc(path: string) {
	s := &app.send
	job_drop(&s.reading)
	hold_put_text(&s.wanted, path, .Send)
	s.closed[.Animation] = false
	send_touched()
}

// Something else is to be sent: what was said about the last one is over.
@(private = "file")
send_touched :: proc() {
	s := &app.send
	s.sent = false
	hold_put_text(&s.error, "", .Send)
	if s.asked == "" {
		hold_put_text(&s.request, "", .Send)
	}
	windows[.Send].again = true
}

@(private = "file")
send_clip_show :: proc(index: int) {
	s := &app.send
	job_drop(&s.rig.clip_job)
	s.rig.clip, s.rig.time, s.rig.playing = index, 0, false
	s.measured = false
	job := job_new(.Retarget_Clip)
	job.source, job.clip_index = s.shown.source, index
	s.rig.clip_job = job_go_reading(job, s.shown)
	send_touched()
}

@(private = "file")
send_choose :: proc(folder: string) {
	if app.send.folder != folder {
		hold_put_text(&app.send.folder, folder, .Send)
		send_touched()
	}
}

// The chosen character's name, "" when it is not in the movie now.
@(private = "file")
send_character :: proc() -> string {
	s := &app.send
	for c in s.live.characters {
		if c.folder != "" && c.folder == s.folder {
			return c.name
		}
	}
	return ""
}

@(private = "file")
send_go :: proc() {
	s := &app.send
	send_touched()
	hold_put_text(&s.note, "", .Send)
	job := job_new(.Send_Clip)
	job.engine = app.engine
	job.path, job.title = job_text(job, s.shown.send.file), job_text(job, s.shown.source.clips[s.rig.clip].name)
	job.send = {folder = job_text(job, s.folder), take = s.rig.clip, from = s.from, to = s.to < s.length ? s.to : 0}
	s.sending = job_go(job)
}

send_job_run :: proc(job: ^Job, s: usecases.Services) {
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Send_Open:
		job.send.file, job.error = usecases.send_animation(s, job.path, &job.progress)
		if job.error == "" {
			job.source, job.error = usecases.retarget_open(s, job.send.file, context.allocator, engine.path)
		}
		if job.error == "" && len(job.source.clips) == 0 {
			job.error = fmt.aprintf("%s has no motion.", filepath.base(job.path))
		}
		if job.error == "" {
			job.mapping, _ = usecases.retarget_detect(s, job.source.skeleton, usecases.retarget_presets(s))
			job.send.profile = usecases.retarget_profile(job.source, job.mapping)
			// The preview shows no footfalls: without a height none are looked for.
			job.send.height, job.send.profile.height = job.send.profile.height, 0
		}
	case .Send_Clip:
		_, job.error = usecases.send_clip(s, job.path, job.title, job.send.folder, job.send.from, job.send.to, engine.path, take = job.send.take, progress = &job.progress)
	}
	job.ok = job.error == ""
}

@(private = "file")
send_poll :: proc() {
	s := &app.send
	if directory, changed := movie_project_follow(&s.link, send_busy()); changed {
		send_project_set(directory)
	}
	if s.wanted != "" && (app.engine != nil || app.install.lookup == nil) {
		job := job_new(.Send_Open)
		job.engine = app.engine
		job.path = job_text(job, s.wanted)
		s.reading = job_go(job)
		hold_put_text(&s.wanted, "", .Send)
	}
	if job_done(s.reading) {
		if s.reading.ok {
			job_drop(&s.rig.clip_job)
			job_drop(&s.shown)
			s.shown, s.reading = s.reading, nil
			s.rig.mapping, s.rig.profile = s.shown.mapping, s.shown.send.profile
			view_build(&s.rig.view, &s.shown.source)
			view_frame(&s.rig.view, &s.shown.source, s.rig.profile)
			field_set(&s.clip_search, "")
			index := 0
			for c, i in s.shown.source.clips {
				if send_shot.clip != "" && c.name == send_shot.clip {
					index = i
				}
			}
			send_clip_show(index)
		} else {
			hold_put_text(&s.error, s.reading.error, .Send)
			job_drop(&s.reading)
		}
	}
	if !s.measured && job_done(s.rig.clip_job) {
		s.measured = true
		s.length, s.from, s.to = 0, 0, 0
		if clip := rig_clip(&s.rig); clip != nil {
			s.length = clip.fps > 0 ? f32(max(clip.frames - 1, 0)) / clip.fps : 0
			s.to = s.length
			s.rig.time = min(send_shot.time, s.length)
			send_shot.time = 0
		} else {
			hold_put_text(&s.error, s.rig.clip_job.error, .Send)
		}
	}
	if job_done(s.sending) {
		if !s.sending.ok {
			hold_put_text(&s.error, s.sending.error, .Send)
		} else if !movie_ask(&s.link, s.sending.send.folder, send = true) {
			hold_put_text(&s.error, "Cannot write into the project folder.", .Send)
		}
		job_drop(&s.sending)
	}
	switch movie_look(&s.link, SEND_PATIENCE) {
	case .None:
	case .Switched:
		s.sent = false
	case .Answered:
		s.sent = s.live.message == ""
		hold_put_text(&s.error, s.live.message, .Send)
	case .Silent:
		hold_put_text(&s.error, "s&box did not answer. Check that this project is open there and that s&box is not busy. If you just added or updated Hold item, restart s&box.", .Send)
	}
	// The only one there is needs no click; one that left the movie is not chosen.
	if s.live_text != "" && send_character() == "" {
		only, count := "", 0
		for c in s.live.characters {
			if c.folder != "" {
				only, count = c.folder, count + 1
			}
		}
		if s.folder != "" || count == 1 {
			send_choose(count == 1 ? only : "")
		}
	}
}

// ---- the window -------------------------------------------------------------------------------

send_frame :: proc() {
	s := &app.send
	send_poll()
	if !ui.dragging && ui.dropped != "" {
		if usecases.hold_project(app.services, ui.dropped, context.temp_allocator) != "" {
			send_project_set(ui.dropped)
		} else {
			send_open_file(ui.dropped)
		}
		clear(&ui.drops)
		ui.dropped = ""
	}
	now := sdl.GetTicks()
	delta := f32(now - s.last_tick) / 1000
	s.last_tick = now
	if s.rig.playing {
		s.rig.time += min(delta, .1)
		if s.rig.time >= s.to || s.rig.time < s.from {
			s.rig.time = s.from
		}
		ui.again = true
	}
	if key_pressed(sdl.K_O, CTRL) {
		dialog_open_file(.Send_Animation)
	}
	if clay.UI(clay.ID("send-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = ui.theme.background}) {
		if workbar(s.shown != nil ? s.shown.path : "") {
			if button("send-open-top", "Open animation…") {
				dialog_open_file(.Send_Animation)
			}
		}
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if clay.UI()({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}}) {
				send_view()
				send_player()
			}
			send_panel()
		}
	}
}

@(private = "file")
send_view :: proc() {
	s := &app.send
	canvas := clay.ID("send-canvas")
	over := hovered(canvas)
	if s.shown != nil {
		camera_input(&s.camera, over)
		if ui.released {
			s.camera.dragging, s.camera.moved = false, false
			if over && ui.double {
				s.camera = SEND_CAMERA
			}
		}
		view_pose(&s.rig)
		if over {
			work_status("Drag to turn · wheel to zoom · double-click to reset")
		}
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Send_Draw{}
	if clay.UI(clay.ID("send-viewport"))({
		layout = {sizing = {grow(), grow()}},
		backgroundColor = ui.dragging ? ui.theme.selection : ui.theme.viewport,
		clip = {horizontal = true, vertical = true},
	}) {
		if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
			if s.shown == nil {
				if clay.UI()({layout = {sizing = {fit(), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
					muted(send_reading() ? "Reading the animation…" : "Drop an animation here, or press Open animation.")
				}
			}
		}
	}
}

Send_Draw :: struct {}

send_draw :: proc(box: clay.BoundingBox) {
	s := &app.send
	view := &s.rig.view
	if view.source == nil || box.width <= 0 || box.height <= 0 {
		return
	}
	rows := camera_rows(view, s.camera)
	// On the body itself: a root that stays behind would push it aside.
	hips := view.joints[max(s.rig.mapping.bones[.Hips], 0)]
	view.look = hips + view.up * linalg.dot(view.center - hips, view.up)
	origin := [2]f32{box.x + box.width / 2, box.y + box.height / 2}
	// Whoever lies on the floor is as long as they are tall.
	scale := min(box.height * .75, box.width * .9) / max(view.height, s.shown.send.height) * s.camera.zoom
	draw_floor(view, rows, origin, scale, to_fcolor(ui.theme.floor))
	if len(view.triangles) > 0 {
		mesh_canvas_model(&s.canvas, view, rows, origin, scale, box)
	}
	studio_axes(box, rows)
}

// Plays what is used of the clip.
@(private = "file")
send_player :: proc() {
	s := &app.send
	if !s.measured || s.length <= 0 {
		return
	}
	if clay.UI()(mesh_strip(bottom = true)) {
		if button("send-play", s.rig.playing ? "Pause" : "Play") || ui.focus != clay.ID("send-play").id && !ui.text_input && key_pressed(sdl.K_SPACE) {
			s.rig.playing = !s.rig.playing
			ui.again = true
		}
		ends := [2]f32{s.from / s.length, s.to / s.length}
		if at, moved := scrubber("send-scrub", clamp(s.rig.time / s.length, 0, 1), send_part() ? ends[:] : nil); moved {
			s.rig.time, s.rig.playing = at * s.length, false
		}
		label(fmt.tprintf("%.2f s", s.rig.time), ui.theme.text_muted, SIZE_SMALL, .Mono, .None)
	}
}

// Whether only a part of the clip is used.
@(private = "file")
send_part :: proc() -> bool {
	return app.send.from > 0 || app.send.to < app.send.length
}

@(private = "file")
send_reading :: proc() -> bool {
	return app.send.wanted != "" || app.send.reading != nil
}

// What to do next, and whether that is to send.
@(private = "file")
send_step :: proc() -> (text: string, level: Glyph, ready: bool) {
	s := &app.send
	name := send_character()
	text, level = "", .Info
	switch {
	case s.sending != nil:
		return "Preparing the motion…", .None, false
	case s.asked != "":
		return "Waiting for s&box…", .None, false
	case s.root == "":
		text = "Choose your project."
	case s.button == .Missing:
		text = "Press Add to Movie Maker."
	case s.button == .Old:
		text = "Press Update in Movie Maker."
	case send_reading():
		text, level = "Reading the animation…", .None
	case s.shown == nil:
		text = "Choose an animation, or drop its file here."
	case !s.measured:
		text, level = "Reading the clip…", .None
	case rig_clip(&s.rig) == nil:
		text = "Choose another clip."
	case s.live_text == "":
		text = "Open this project in s&box."
	case !movie_ready(&s.link):
		text = s.live.message != "" ? s.live.message : "Put a character into the movie in s&box."
	case name == "":
		text = "Click the character that gets the motion."
	case:
		text, ready = fmt.tprintf("Move the playhead in Movie Maker to where it starts, then press Send to %s.", name), true
	}
	if s.error != "" {
		text, level = s.error, .Error
	} else if s.sent && ready {
		text, level = "Shown in Movie Maker at the playhead. Press Apply there.", .Success
	}
	return
}

@(private = "file")
send_panel :: proc() {
	s := &app.send
	t := ui.theme
	text, level, ready := send_step()
	if clay.UI()({
		layout = {sizing = {fixed(MOVIE_PANEL_WIDTH), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.window_border, width = {left = 1}},
	}) {
		_ = movie_step_panel(text, level, s.note)
		movie_panel_scroll(&s.link)
		if clay.UI(clay.ID("hold-panel"))({
			layout = {sizing = {grow(), grow()}, padding = {pxu(SPACE_3), pxu(SPACE_3), pxu(SPACE_1), pxu(SPACE_3)}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			if disclosure("send-project-fold", "Project", &s.closed[.Project], remember = false) {
				was := s.button
				path, changed := movie_project_panel(&s.link, .Send_Project, "The folder of your s&box project.")
				if changed {
					send_project_set(path)
				} else if s.button != was {
					s.closed[.Project] = s.button == .Installed
				}
			}
			if disclosure("send-animation-fold", "Animation", &s.closed[.Animation], remember = false) {
				send_animation_panel()
			}
			if disclosure("send-character-fold", "Character", &s.closed[.Character], remember = false) {
				if s.root == "" {
					muted("The characters of your movie show here once a project is chosen.", SIZE_SMALL)
				} else {
					movie_picker(&s.link)
					if folder, _ := movie_characters_panel(&s.link, nil, s.folder, "Sending…", said = s.asked != "" ? s.live.message : text); folder != "" {
						send_choose(folder)
					}
				}
			}
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_3)}, border = {color = t.divider, width = {top = 1}}}) {
			name := send_character()
			if send_button(name == "" ? "Send to Movie Maker" : fmt.tprintf("Send to %s", name), ready) {
				send_go()
			}
		}
	}
}

// As wide as the panel.
@(private = "file")
send_button :: proc(text: string, enabled: bool) -> bool {
	t := ui.theme
	id := clay.ID("send-go")
	focused := enabled && focusable(id)
	pressed := enabled && (clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE)))
	if pressed {
		focus_on(id)
	}
	room := element_width(id) - 2 * px(SPACE_2)
	if clay.UI(id)({
		layout = {sizing = {grow(), fixed(36)}, padding = pad(SPACE_2, 0), childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(id, true, t.widget, enabled),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = widget_edge(focused, enabled && hovered(id)),
		clip = {horizontal = true},
	}) {
		label(room > 0 ? elide(text, .Semibold, pxu(SIZE_BODY), room) : "", enabled ? t.on_accent : t.disabled, SIZE_BODY, .Semibold, .None)
	}
	return pressed
}

@(private = "file")
send_animation_panel :: proc() {
	s := &app.send
	t := ui.theme
	if row() {
		id := clay.ID("send-file")
		room := element_width(id)
		name := s.shown != nil ? filepath.base(s.shown.path) : "No file yet"
		if clay.UI(id)({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
			label(room > 0 ? elide(name, .Regular, pxu(SIZE_BODY), room) : "", s.shown != nil ? t.text : t.text_muted, wrap = .None)
		}
		if s.shown != nil && hovered(id) {
			tooltip(s.shown.path)
		}
		if button("send-open", s.shown != nil ? "Change…" : "Choose…", s.shown != nil || s.root == "" ? .Normal : .Primary) {
			dialog_open_file(.Send_Animation)
		}
	}
	if s.shown == nil {
		muted("FBX, glTF, GLB, BVH, VMDL or a saved capture (.hmotion).", SIZE_SMALL)
		return
	}
	clips := s.shown.source.clips
	if len(clips) > 1 {
		names := make([]string, len(clips), context.temp_allocator)
		for c, i in clips {
			names[i] = c.name
		}
		if picked := movie_clip_list(names, s.rig.clip, &s.clip_search); picked >= 0 {
			send_clip_show(picked)
		}
	}
	clip := rig_clip(&s.rig)
	if !s.measured || clip == nil {
		return
	}
	if s.length <= 0 {
		muted("One pose, without a length.", SIZE_SMALL)
		return
	}
	muted(send_part() ? fmt.tprintf("Uses %.2f of %.2f seconds.", s.to - s.from, s.length) : fmt.tprintf("%.2f seconds long.", s.length), SIZE_SMALL)
	frame := 1 / clip.fps
	if row() {
		if scrub("send-from", "From (s)", &s.from, .01, 0, max(s.to - frame, 0)) {
			s.rig.time, s.rig.playing = s.from, false
			send_touched()
		}
		if scrub("send-to", "To (s)", &s.to, .01, min(s.from + frame, s.length), s.length) {
			s.rig.time, s.rig.playing = s.to, false
			send_touched()
		}
	}
}

// ---- in shot mode -----------------------------------------------------------------------------

//   --send FILE            the animation
//   --send-project PATH    in place of the remembered project
//   --send-clip NAME, --send-time SECONDS
@(private = "file")
send_shot: struct {
	file, project, clip: string,
	time:                f32,
}

send_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--send":
		send_shot.file = value
	case "--send-project":
		send_shot.project = value
	case "--send-clip":
		send_shot.clip = value
	case "--send-time":
		send_shot.time, _ = strconv.parse_f32(value)
	}
}

send_shot_start :: proc() {
	if shot.window != .Send {
		return
	}
	send_open_window()
	if send_shot.project != "" {
		send_project_set(send_shot.project)
	}
	if send_shot.file != "" {
		send_open_file(send_shot.file)
	}
}
