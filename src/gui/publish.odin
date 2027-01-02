package main

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

import sdl "vendor:sdl3"

import "../domain"
import "../formats/model"
import "../formats/texture"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"
import "raster"

// Publish's window: one model put on sbox.game, top to bottom in one column.
// Logging in is automatic: the window asks whether Steam runs every couple
// of seconds until it does, then logs in through it on a job. The model is
// checked and read for its picture on a job, what the address already holds
// is looked up on a job as it is typed, and the publish runs on a job that
// reports the file being sent.

// How far a publish is.
Publish_Stage :: enum i32 {
	Ragdoll,
	Collision,
	Picture,
	Files,
	Sending,
}

// What a publish job takes and gives.
Publish_Job :: struct {
	// A shot's stand-in: its results are set before it starts, and hold
	// keeps it running until it is dropped.
	staged:        bool,
	hold:          bool,
	// Milliseconds to wait before asking Steam or sbox.game, and whether to
	// start Steam first.
	pause:         int,
	start_steam:   bool,
	account:       usecases.Publish_Account,
	// Publish_Teams: whether the account's teams changed.
	changed:       bool,
	check:         usecases.Publish_Model_Check,
	// The model as read for its picture; viewable when it has a mesh.
	source:        usecases.Retarget_Source,
	viewable:      bool,
	// A picture chosen from a file.
	image:         model.Image,
	// The address looked up and what is there.
	org:           string,
	ident:         string,
	found:         usecases.Publish_Package,
	request:       usecases.Publish_Model_Request,
	add_ragdoll:   bool,
	ragdoll_added: bool,
	// Collision fitted to a prop first, and the line on what it added.
	add_collision: bool,
	collision:     string,
	// The model view's picture, RGBA, side by side pixels; written as the
	// thumbnail when no picture was chosen.
	pixels:        []u8,
	side:          int,
	// A Publish_Stage, read by the window while the job runs.
	stage:         i32,
	plan:          usecases.Publish_Plan,
	result:        usecases.Publish_Result,
}

Publish_State :: struct {
	started:      bool,
	path:         string,
	// A model handed over by another window, opened on this one's next frame.
	pending:      string,
	opening:      ^Job,
	// The job a model was checked and read by, kept while it is shown.
	opened:       ^Job,
	error:        string,
	// The model the name and address were filled in for.
	filled_for:   string,
	engine_for:   string,
	// The last project taken in (project_follow).
	seen:         int,
	// The last login (kept when the window closes while logged in), a login
	// under way, and a look at whether Steam runs.
	account:      ^Job,
	connecting:   ^Job,
	steam:        ^Job,
	// While the account has no team: a look at its teams again, after a pause.
	teams:        ^Job,
	// What the last look found; starting is set once Connect was pressed.
	steam_open:   Maybe(bool),
	starting:     bool,
	steam_error:  string,
	// The team chosen, by its place in the account's list; -1 for none.
	team:         int,
	team_menu:    bool,
	menu: Choice_Menu,
	title:        Field,
	ident:        Field,
	note:         Field,
	licence:      int,
	licence_menu: bool,
	// What the button was pressed for once, and when: an update goes to everyone,
	// so it is pressed twice, and a question may come first. Anything else said
	// since drops it.
	said:         string,
	said_at:      u64,
	// What the address holds: the lookup under way, its address, the last done.
	lookup:       ^Job,
	lookup_key:   string,
	looked:       ^Job,
	// A picture chosen in place of the model view: its file, the job that
	// read it, and its texture in this window's renderer.
	picture:      string,
	picture_job:  ^Job,
	texture:      ^sdl.Texture,
	camera:       Camera,
	view:         Rig_View,
	view_of:      ^Job,
	canvas:       Mesh_Canvas,
	// The question asked before publishing; a publish under way, and the last one.
	asking:       Publish_Question,
	sending:      ^Job,
	sent:         ^Job,
	// When the success screen first showed, for its confetti; 0 before.
	celebrated:   u64,
}

// The one question Publish may ask about a model before sending it.
Publish_Question :: enum {
	None,
	// A character without a ragdoll.
	Ragdoll,
	// A prop with nothing solid.
	Collision,
}

// The answers given, by model, for this run of toolgun: true adds what was
// missing. A model is not asked twice.
@(private = "file")
publish_answers: map[string]bool

// The team last published under, by its ident.
PUBLISH_TEAM_SETTING :: "publish_team"

// The picture's side in the window, and in the thumbnail sent.
PICTURE_VIEW :: 196
@(private = "file")
PICTURE_SIDE :: 512

// The picture's backdrop, the same in both themes: it is part of the picture.
@(private = "file")
PICTURE_BACKGROUND :: [3]u8{0x34, 0x37, 0x3D}

// The column's widest.
@(private = "file")
PUBLISH_COLUMN :: 560
// Its two menus, beside their labels.
@(private = "file")
PUBLISH_MENU :: PANEL_WIDTH - 2 * SPACE_3 - LABEL_WIDTH - GAP

publish_open_window :: proc() {
	s := &app.publish
	size := [2]i32{720, 900}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Publish, "toolgun · Publish", size, {860, 560}) {
		return
	}
	if windows[.Publish].focus == 0 {
		windows[.Publish].focus = clay.ID("publish-open").id
	}
	if s.started {
		return
	}
	s.started = true
	s.team = -1
	s.camera = CAMERA_DEFAULT
	s.camera.angle = .Free
	s.camera.yaw, s.camera.pitch = 0.5, 0.2
	s.camera.show_bones = false
	if publish_connected() {
		publish_team_pick()
	}
}

publish_window_closed :: proc() {
	s := &app.publish
	mesh_canvas_release(&s.canvas)
	if s.texture != nil {
		sdl.DestroyTexture(s.texture)
	}
	virtual.arena_destroy(&s.view.arena)
	job_drop(&s.opening)
	job_drop(&s.opened)
	job_drop(&s.connecting)
	job_drop(&s.steam)
	job_drop(&s.teams)
	job_drop(&s.lookup)
	job_drop(&s.looked)
	job_drop(&s.picture_job)
	job_drop(&s.sending)
	job_drop(&s.sent)
	// A login stays for the next time the window opens.
	account := s.account
	if !publish_connected() {
		job_drop(&account)
	}
	s^ = {}
	s.account = account
}

publish_busy :: proc() -> bool {
	s := &app.publish
	// A shot's stand-in that never ends does not hold the shot.
	live :: proc(job: ^Job) -> ^Job {
		return job != nil && job.publish.hold ? nil : job
	}
	return jobs_busy(s.opening, live(s.connecting), s.lookup, s.picture_job, live(s.sending)) || publish_shot_pending()
}

publish_dialog_answer :: proc(purpose: Dialog, path: string) {
	#partial switch purpose {
	case .Publish_Model:
		publish_open_file(path)
	case .Publish_Picture:
		publish_picture_set(path)
	}
	windows[.Publish].again = true
}

@(private = "file")
publish_text :: proc(s: string) -> string {
	return strings.clone(s, windows[.Publish].ctx.allocator)
}

publish_open_file :: proc(path: string) {
	s := &app.publish
	if !strings.equal_fold(filepath.ext(path), ".vmdl") {
		s.error = publish_text(fmt.tprintf("%s is not a model: choose a .vmdl.", filepath.base(path)))
		return
	}
	// The same model keeps what was typed for it.
	again := s.filled_for == path
	if !again && model_open_waits(.Publish, path, s.filled_for, publish_open_file) {
		return
	}
	job_drop(&s.opening)
	s.path = publish_text(path)
	s.error = ""
	job := job_new(.Publish_Open)
	job.path = job_text(job, path)
	job.again = again
	job.engine = app.engine
	engine, _ := app.engine.?
	s.engine_for = publish_text(engine.path)
	s.opening = job_go(job)
	windows[.Publish].again = true
}

// A picture file in place of the model view; "" goes back to the view.
publish_picture_set :: proc(path: string) {
	s := &app.publish
	if s.texture != nil {
		sdl.DestroyTexture(s.texture)
		s.texture = nil
	}
	job_drop(&s.picture_job)
	s.picture = ""
	if path == "" {
		return
	}
	s.picture = publish_text(path)
	job := job_new(.Publish_Picture)
	job.path = job_text(job, path)
	s.picture_job = job_go(job)
}

publish_job_run :: proc(job: ^Job, s: usecases.Services) {
	j := &job.publish
	if j.staged {
		for j.hold && !usecases.progress_cancelled(&job.progress) {
			time.sleep(50 * time.Millisecond)
		}
		return
	}
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Publish_Steam:
		if j.start_steam {
			job.error = usecases.publish_open_steam(s)
		}
		if publish_pause(job) {
			job.steam_running = usecases.publish_steam_running(s)
			job.ok = true
		}
	case .Publish_Connect:
		j.account = usecases.publish_connect(s, engine.path)
		job.ok = true
	case .Publish_Teams:
		if publish_pause(job) {
			j.changed, job.error = usecases.publish_refresh_orgs(s, &j.account)
			job.ok = job.error == ""
		}
	case .Publish_Open:
		j.check, job.error = usecases.publish_model_check(s, job.path, engine.path)
		job.ok = job.error == ""
		if job.ok {
			// The picture comes from the model as drawn; a model that cannot
			// be drawn is still published.
			source, view_error := usecases.retarget_open(s, job.path, engine_path = engine.path, images = true, static_meshes = true)
			j.source, j.viewable = source, view_error == "" && len(source.meshes) > 0
		}
	case .Publish_Picture:
		data, read := s.files.read_file(job.path, context.temp_allocator)
		if read {
			j.image, job.ok = texture.decode(data, job.path, PICTURE_SIDE)
		}
		if !job.ok {
			job.error = fmt.aprintf("%s could not be read as a picture.", filepath.base(job.path))
		}
	case .Publish_Lookup:
		if publish_pause(job) {
			j.found, job.error = usecases.publish_package_lookup(s, j.org, j.ident)
			job.ok = job.error == ""
		}
	case .Publish_Send:
		publish_send_run(job, s)
	}
}

// Waits the job's pause, a little at a time so a dropped job ends soon.
@(private = "file")
publish_pause :: proc(job: ^Job) -> (go_on: bool) {
	for waited := 0; waited < job.publish.pause; waited += 50 {
		if usecases.progress_cancelled(&job.progress) {
			return false
		}
		time.sleep(50 * time.Millisecond)
	}
	return !usecases.progress_cancelled(&job.progress)
}

@(private = "file")
publish_send_run :: proc(job: ^Job, s: usecases.Services) {
	j := &job.publish
	engine := job.engine.? or_else {}
	if j.add_ragdoll {
		sync.atomic_store(&j.stage, i32(Publish_Stage.Ragdoll))
		if _, ragdoll_error := usecases.ragdoll_into_saved(s, j.request.model, engine.path); ragdoll_error != "" {
			job.error = fmt.aprintf("The ragdoll could not be added: %s", ragdoll_error)
			return
		}
		j.ragdoll_added = true
	}
	if j.add_collision {
		sync.atomic_store(&j.stage, i32(Publish_Stage.Collision))
		note, collision_error := usecases.publish_add_collision(s, j.request.model, engine.path)
		if collision_error != "" {
			job.error = fmt.aprintf("Collision could not be added: %s", collision_error)
			return
		}
		j.collision = note
	}
	if len(j.pixels) > 0 {
		sync.atomic_store(&j.stage, i32(Publish_Stage.Picture))
		folder := s.env.config_directory(context.temp_allocator)
		path := strings.concatenate({folder, "/publish-picture.png"})
		png := texture.encode_png({width = j.side, height = j.side, pixels = j.pixels}, allocator = context.temp_allocator, rgb = true)
		if folder == "" || !s.files.make_directory(folder) || !s.files.write_file(path, png) {
			job.error = "The picture could not be saved."
			return
		}
		j.request.thumbnail = path
	}
	if usecases.progress_cancelled(&job.progress) {
		return
	}
	sync.atomic_store(&j.stage, i32(Publish_Stage.Files))
	j.plan, job.error = usecases.publish_model_plan(s, j.request, engine.path, &job.progress)
	if job.error != "" {
		return
	}
	// From here progress counts the bytes sent.
	sync.atomic_store(&job.progress.count, 0)
	sync.atomic_store(&j.stage, i32(Publish_Stage.Sending))
	j.result, job.error = usecases.publish_model(s, &job.reads[0].publish.account, &j.plan, j.request, &job.progress)
	job.ok = job.error == ""
}

// ---- the account ------------------------------------------------------------------------------

publish_account :: proc() -> ^usecases.Publish_Account {
	s := &app.publish
	if s.account == nil || !job_done(s.account) {
		return nil
	}
	return &s.account.publish.account
}

publish_connected :: proc() -> bool {
	account := publish_account()
	return account != nil && account.state == .Connected
}

@(private = "file")
publish_orgs :: proc() -> []usecases.Publish_Org {
	if !publish_connected() {
		return nil
	}
	return publish_account().orgs
}

// The chosen team's ident; "" for none.
publish_team_ident :: proc() -> string {
	orgs := publish_orgs()
	team := app.publish.team
	return team >= 0 && team < len(orgs) ? orgs[team].ident : ""
}

// The team last used, or the only one.
@(private = "file")
publish_team_pick :: proc() {
	s := &app.publish
	orgs := publish_orgs()
	// With several and none used before, whose it is has to be said.
	s.team = len(orgs) == 1 ? 0 : -1
	saved := gui_setting(PUBLISH_TEAM_SETTING)
	for o, i in orgs {
		if o.ident == saved {
			s.team = i
		}
	}
}

// Looks whether Steam runs, after a pause, starting it first when asked.
@(private = "file")
publish_steam_look :: proc(pause: int, start := false) {
	job := job_new(.Publish_Steam)
	job.publish.pause, job.publish.start_steam = pause, start
	app.publish.steam = job_go(job)
}

// Logging in goes on by itself: Steam is looked for now and every couple of
// seconds while that can help, and a login starts once it runs.
@(private = "file")
publish_account_poll :: proc() {
	s := &app.publish
	if job := s.connecting; job_done(job) {
		s.connecting = nil
		job_drop(&s.account)
		s.account = job
		s.starting = false
		switch job.publish.account.state {
		case .Connected:
			s.steam_error = ""
			publish_team_pick()
		case .Steam_Closed:
			s.steam_open = false
		case .Not_Tried, .No_Install, .Unsupported, .Steam_Signed_Out, .No_Licence, .Offline, .Refused:
		}
	}
	if job := s.steam; job_done(job) {
		s.steam = nil
		if job.error != "" {
			s.steam_error = publish_text(job.error)
			s.starting = false
		}
		if job.ok {
			s.steam_open = job.steam_running
		}
		running := job.ok && job.steam_running
		job_drop(&job)
		if running && !publish_connected() && s.connecting == nil {
			// The install's Steam library logs in: wait for the install.
			if lookup := app.install.lookup; lookup == nil || job_done(lookup) {
				login := job_new(.Publish_Connect)
				login.engine = app.engine
				s.connecting = job_go(login)
			}
		}
	}
	if publish_connected() || s.connecting != nil || s.steam != nil {
		return
	}
	state := usecases.Publish_Connection.Not_Tried
	if account := publish_account(); account != nil {
		state = account.state
	}
	switch state {
	case .Not_Tried, .Steam_Closed:
		publish_steam_look(s.steam_open == nil ? 0 : 2000)
	case .Steam_Signed_Out, .Offline:
		publish_steam_look(5000)
	case .Connected, .No_Install, .Unsupported, .No_Licence, .Refused:
		// Nothing changes by waiting: Try again looks once more.
	}
}

// While the account has no team, its teams are read again every few
// seconds; the first team that appears is chosen. The job reads a copy of
// the account of its own, which becomes the account when it changed.
@(private = "file")
publish_teams_poll :: proc() {
	s := &app.publish
	if job := s.teams; job_done(job) {
		s.teams = nil
		if job.ok && job.publish.changed && len(job.publish.account.orgs) > 0 && publish_connected() {
			job_drop(&s.account)
			s.account = job
			s.team = 0
			s.team_menu = false
		} else {
			job_drop(&job)
		}
	}
	if s.teams != nil || !publish_connected() || len(publish_orgs()) > 0 {
		return
	}
	job := job_new(.Publish_Teams)
	allocator := job_allocator(job)
	account := publish_account()^
	account.name = strings.clone(account.name, allocator)
	account.message = strings.clone(account.message, allocator)
	account.session.token = strings.clone(account.session.token, allocator)
	account.session.engine_path = strings.clone(account.session.engine_path, allocator)
	account.orgs = nil
	job.publish.account = account
	job.publish.pause = 5000
	s.teams = job_go(job)
}

// Forgets the last login and looks again.
@(private = "file")
publish_account_again :: proc() {
	s := &app.publish
	job_drop(&s.account)
	job_drop(&s.steam)
	job_drop(&s.teams)
	s.steam_open = nil
	s.steam_error = ""
	s.team = -1
}

// ---- the model and the address ----------------------------------------------------------------

// What the check says of the model shown.
publish_check :: proc() -> ^usecases.Publish_Model_Check {
	s := &app.publish
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.publish.check
}

@(private = "file")
publish_poll :: proc() {
	s := &app.publish
	if s.pending != "" {
		publish_open_file(s.pending)
		s.pending = ""
	}
	publish_account_poll()
	publish_teams_poll()
	// A model read before the install was found (or with another) is read
	// again with it.
	if s.path != "" && s.opening == nil && s.sending == nil {
		if engine, ok := app.engine.?; ok && engine.path != s.engine_for {
			publish_open_file(s.path)
		}
	}
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			job_drop(&s.opened)
			s.opened, s.opening = s.opening, nil
			check := &s.opened.publish.check
			if s.filled_for != s.path {
				s.filled_for = publish_text(s.path)
				field_set(&s.title, check.title)
				field_set(&s.ident, check.ident)
				field_set(&s.note, "")
				job_drop(&s.sent)
			}
			project_model_opened(s.path, bones = !s.opened.publish.viewable || len(s.opened.publish.source.skeleton.bones) > 0)
		} else {
			project_model_failed(s.path)
			s.error = publish_text(s.opening.error)
			if s.opened != nil {
				s.path = publish_text(s.opened.path)
			}
			job_drop(&s.opening)
		}
	}
	if s.view_of != s.opened {
		s.view_of = s.opened
		s.canvas.shown = {}
		if s.opened != nil && s.opened.publish.viewable {
			source := &s.opened.publish.source
			view_build(&s.view, source)
			profile: domain.Body_Profile
			if len(source.skeleton.bones) > 0 {
				rig := domain.analyze(source.skeleton, context.temp_allocator)
				profile = {up = rig.up, forward = rig.forward, left = rig.left}
			}
			view_frame(&s.view, source, profile)
		} else {
			s.view.source = nil
		}
	}
	if s.sending != nil && job_done(s.sending) {
		job_drop(&s.sent)
		s.sent, s.sending = s.sending, nil
		if s.sent.ok {
			s.celebrated = 0
			chime_play()
		}
		if check := publish_check(); check != nil {
			check.has_ragdoll ||= s.sent.publish.ragdoll_added
			check.has_collision ||= s.sent.publish.add_collision && s.sent.ok
		}
		// The address now holds this model.
		s.lookup_key = ""
	}
	publish_follow()
	publish_lookup_poll()
}

// Another project was opened in Toolgun: an empty window starts with the
// model last worked on there.
@(private = "file")
publish_follow :: proc() {
	s := &app.publish
	if publish_busy() || !project_model_ready() {
		return
	}
	if _, changed := project_follow(&s.seen); !changed || s.opened != nil {
		return
	}
	if model := project_model({".vmdl"}, bones = false); model != "" {
		publish_open_file(model)
	}
}

// Looks up what the address holds once the team and the ident settle.
@(private = "file")
publish_lookup_poll :: proc() {
	s := &app.publish
	if s.lookup != nil && job_done(s.lookup) {
		job_drop(&s.looked)
		s.looked, s.lookup = s.lookup, nil
	}
	team := publish_team_ident()
	ident := strings.trim_space(field_text(&s.ident))
	key := ""
	if team != "" && ident != "" && usecases.publish_ident_problem(ident) == "" {
		key = fmt.tprintf("%s/%s", team, ident)
	}
	if key == s.lookup_key {
		return
	}
	job_drop(&s.lookup)
	s.lookup_key = publish_text(key)
	if key == "" {
		return
	}
	job := job_new(.Publish_Lookup)
	job.publish.org, job.publish.ident = job_text(job, team), job_text(job, ident)
	job.publish.pause = 400
	s.lookup = job_go(job)
}

// What the address holds, when it was looked up for the team and ident shown.
publish_found :: proc() -> ^Job {
	s := &app.publish
	job := s.looked
	if job == nil || s.lookup != nil || job.publish.org != publish_team_ident() || job.publish.ident != strings.trim_space(field_text(&s.ident)) {
		return nil
	}
	return job
}

// What the button does, as the address was found.
publish_says :: proc() -> (text: string, told: usecases.Publish_Told, blocked: string) {
	s := &app.publish
	looked, found := presenters.Publish_Looked.Looking, usecases.Publish_Package{}
	if job := publish_found(); job != nil {
		looked, found = job.ok ? .Known : .Failed, job.publish.found
	}
	return presenters.publish_button(looked, found, strings.trim_space(field_text(&s.title)), strings.trim_space(field_text(&s.ident)))
}

// Why Publish cannot be pressed; "" when it can.
publish_blocked :: proc() -> string {
	s := &app.publish
	check := publish_check()
	switch {
	case s.opening != nil:
		return "Reading the model…"
	case check == nil:
		return "Open a model first."
	case len(check.problems) > 0:
		return check.problems[0]
	case !publish_connected():
		return "Log in with Steam first."
	case publish_team_ident() == "":
		return "Choose a team."
	}
	if problem := usecases.publish_title_problem(strings.trim_space(field_text(&s.title))); problem != "" {
		return problem
	}
	if problem := usecases.publish_ident_problem(strings.trim_space(field_text(&s.ident))); problem != "" {
		return problem
	}
	if _, _, blocked := publish_says(); blocked != "" {
		return blocked
	}
	if text, problem := presenters.publish_package_text(publish_found().publish.found, publish_team_ident(), strings.trim_space(field_text(&s.ident))); problem {
		return text
	}
	if s.picture != "" && job_done(s.picture_job) && !s.picture_job.ok {
		return s.picture_job.error
	}
	return ""
}

// What a press is for: the model, the address and what the button says.
@(private = "file")
publish_asks :: proc() -> string {
	s := &app.publish
	text, _, _ := publish_says()
	return fmt.tprintf("%s\n%s\n%s\n%s", s.path, publish_team_ident(), strings.trim_space(field_text(&s.ident)), text)
}

// The press is taken, and waits for another or for an answer.
@(private = "file")
publish_ask :: proc(question := Publish_Question.None) {
	s := &app.publish
	s.said, s.said_at, s.asking = publish_text(publish_asks()), ui.last_frame, question
}

// Lets go of a press that was for something else than there is now.
@(private = "file")
publish_said_check :: proc() {
	s := &app.publish
	if s.said != "" && (publish_blocked() != "" || s.said != publish_asks()) {
		s.said, s.asking = "", .None
	}
}

// Publish pressed: once more for an update, then the ragdoll question when it
// applies.
publish_press :: proc() {
	s := &app.publish
	publish_said_check()
	if s.sending != nil || publish_blocked() != "" {
		return
	}
	if _, told, _ := publish_says(); told == .Updates {
		if s.said == "" {
			publish_ask()
			return
		}
		if !answer_counts(s.said_at) {
			return
		}
	}
	check := publish_check()
	question := Publish_Question.None
	switch {
	case !check.has_ragdoll && check.can_add_ragdoll:
		question = .Ragdoll
	case !check.has_collision && check.can_add_collision:
		question = .Collision
	}
	if add, answered := publish_answers[s.path]; answered || question == .None {
		publish_start(question, add)
		return
	}
	publish_ask(question)
}

// The question answered: kept for the model, then on to publish.
publish_answer :: proc(add: bool) {
	s := &app.publish
	publish_said_check()
	question := s.asking
	if question == .None || !answer_counts(s.said_at) {
		return
	}
	context.allocator = windows[.Main].ctx.allocator
	if s.path not_in publish_answers {
		publish_answers[strings.clone(s.path)] = add
	} else {
		publish_answers[s.path] = add
	}
	publish_start(question, add)
}

@(private = "file")
publish_start :: proc(question: Publish_Question, add: bool) {
	s := &app.publish
	s.said, s.asking = "", .None
	check := publish_check()
	team := publish_team_ident()
	job := job_new(.Publish_Send)
	job.engine = app.engine
	j := &job.publish
	j.add_ragdoll = add && question == .Ragdoll
	j.add_collision = add && question == .Collision
	j.request = {
		model     = job_text(job, check.model != "" ? check.model : s.path),
		org       = job_text(job, team),
		ident     = job_text(job, strings.trim_space(field_text(&s.ident))),
		title     = job_text(job, strings.trim_space(field_text(&s.title))),
		thumbnail = job_text(job, s.picture),
		note      = job_text(job, strings.trim_space(field_text(&s.note))),
		license   = presenters.PUBLISH_LICENCES[s.licence].value,
	}
	_, j.request.told, _ = publish_says()
	if s.picture == "" {
		j.pixels, j.side = publish_picture_pixels(job_allocator(job)), PICTURE_SIDE
		if j.pixels == nil {
			j.side = 0
		}
	}
	gui_set(PUBLISH_TEAM_SETTING, team)
	job_drop(&s.sent)
	s.sending = job_go_reading(job, s.account)
	windows[.Publish].again = true
}

// The model view as the thumbnail: the shown angle, square, on the picture's
// backdrop. nil when there is no view.
@(private = "file")
publish_picture_pixels :: proc(allocator := context.allocator) -> []u8 {
	s := &app.publish
	view := &s.view
	if view.source == nil || len(view.triangles) == 0 {
		return nil
	}
	target := raster.Target {
		width  = PICTURE_SIDE,
		height = PICTURE_SIDE,
		color  = make([]u32, PICTURE_SIDE * PICTURE_SIDE, context.temp_allocator),
		depth  = make([]f32, PICTURE_SIDE * PICTURE_SIDE, context.temp_allocator),
	}
	box := clay.BoundingBox{0, 0, PICTURE_SIDE, PICTURE_SIDE}
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	view.look = view.center
	mesh_raster(target, view, rows, origin, scale, {0, 0})
	// The canvas drew its own frame of these buffers: it draws again.
	s.canvas.shown = {}
	pixels := make([]u8, PICTURE_SIDE * PICTURE_SIDE * 4, allocator)
	back := PICTURE_BACKGROUND
	for c, i in target.color {
		// Premultiplied RGBA over the backdrop.
		p := transmute([4]u8)c
		keep := 255 - u32(p[3])
		for k in 0 ..< 3 {
			pixels[i * 4 + k] = u8(min(255, u32(p[k]) + (u32(back[k]) * keep + 127) / 255))
		}
		pixels[i * 4 + 3] = 255
	}
	return pixels
}

// ---- the window -------------------------------------------------------------------------------

Publish_Draw :: struct {}

// The picture square: the chosen picture, or the model as it will be taken.
publish_draw :: proc(box: clay.BoundingBox) {
	s := &app.publish
	if box.width <= 0 || box.height <= 0 {
		return
	}
	if s.picture != "" {
		job := s.picture_job
		if !job_done(job) || !job.ok {
			return
		}
		img := job.publish.image
		if s.texture == nil {
			s.texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STATIC, i32(img.width), i32(img.height))
			if s.texture == nil {
				return
			}
			_ = sdl.SetTextureScaleMode(s.texture, .LINEAR)
			_ = sdl.UpdateTexture(s.texture, nil, raw_data(img.pixels), i32(img.width * 4))
		}
		// Cropped to a square from the middle, as sbox.game shows it.
		side := f32(min(img.width, img.height))
		from := sdl.FRect{(f32(img.width) - side) / 2, (f32(img.height) - side) / 2, side, side}
		to := sdl.FRect{box.x, box.y, box.width, box.height}
		_ = sdl.RenderTexture(ui.renderer, s.texture, &from, &to)
		return
	}
	view := &s.view
	if view.source == nil || len(view.triangles) == 0 {
		return
	}
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	view.look = view.center
	mesh_canvas_model(&s.canvas, view, rows, origin, scale, box)
}

publish_frame :: proc() {
	s := &app.publish
	publish_poll()
	publish_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		path := ui.drops[0]
		lower := strings.to_lower(filepath.ext(path), context.temp_allocator)
		if lower == ".png" || lower == ".jpg" || lower == ".jpeg" {
			publish_picture_set(path)
		} else {
			publish_open_file(path)
		}
		clear(&ui.drops)
		ui.dropped = ""
	}
	publish_said_check()
	switch {
	case act(.Open):
		dialog_open_file(.Publish_Model)
	case act(.Main):
		// It goes to everyone: the first press only points at the button.
		if ui.focus == clay.ID("publish-go").id {
			publish_press()
		} else {
			focus_on(clay.ID("publish-go"))
		}
	case s.asking != .None && key_pressed(sdl.K_ESCAPE):
		s.said, s.asking = "", .None
	}
	t := ui.theme
	if clay.UI(clay.ID("publish-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = ui.dragging ? t.selection : t.background}) {
		if workbar() {
			open_button("publish-open", .Publish_Model)
			model_list_button(.Publish)
			work_file(s.path)
		}
		blocked := publish_blocked()
		work_status(s.sending != nil ? "Publishing…" : blocked)
		if s.sent != nil && s.sent.ok {
			if clay.UI(clay.ID("publish-scroll"))({
				layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childAlignment = {x = .Center}},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				if clay.UI(clay.ID("publish-column"))({
					layout = {sizing = {clay.SizingGrow({max = px(PUBLISH_COLUMN)}), fit()}, childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
				}) {
					publish_done_screen(s.sent)
				}
			}
			return
		}
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if row, shown := model_list_dock(.Publish, s.path, s.path == ""); shown && row != nil {
				publish_open_file(row.path)
			}
			if s.path == "" {
				if row, shown := model_list_main(.Publish, s.path, true); shown {
					if row != nil {
						publish_open_file(row.path)
					}
				} else {
					empty_view("publish-drop", "Drop a model", "An s&box model (.vmdl) from a project's Assets folder", .Publish_Model)
				}
			} else {
				publish_picture_section()
				if side_panel("publish-side") {
					if side_scroll("publish-settings") {
						publish_model_section()
						if publish_check() != nil {
							publish_name_section()
							publish_team_section()
							publish_extras_section()
							publish_picasso("publish-picasso")
						}
					}
					if side_foot() {
						publish_account_strip()
						publish_action(blocked)
					}
				}
			}
		}
	}
}

// The line that points to PICASSO, which brings published models into a game.
publish_picasso :: proc(id: string) {
	t := ui.theme
	if clay.UI()({layout = {sizing = {fit(), fit()}, childAlignment = {y = .Center}}}) {
		label("To spawn published models in your game, get ", t.text_muted, SIZE_SMALL, wrap = .None)
		if link(id, "PICASSO", size = SIZE_SMALL) {
			open_url(presenters.PUBLISH_PICASSO_PAGE)
		}
		label(".", t.text_muted, SIZE_SMALL, wrap = .None)
	}
	if hovered(clay.ID(id)) {
		tooltip(presenters.PUBLISH_PICASSO_PAGE)
	}
}

// A problem under the thing at fault, in one sentence (rule NP5).
@(private = "file")
publish_problem :: proc(problem: string) {
	if row(SPACE_1) {
		glyph(.Error, SIZE_SMALL)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(problem, ui.theme.text, SIZE_SMALL)
		}
	}
}

// A line with a spinner: something under way.
@(private = "file")
publish_working :: proc(text: string) {
	if row(SPACE_2) {
		glyph(.Spinner)
		label(text, ui.theme.text, wrap = .None)
	}
}

// What another model would lose, for the project's list: what was typed for
// this one. The licence and the picture stay as they are chosen.
publish_list_changes :: proc() -> string {
	s := &app.publish
	return fmt.tprintf("%q %q %q", field_text(&s.title), field_text(&s.ident), field_text(&s.note))
}

publish_list_jobs :: proc() -> domain.Hand_Edits_At {
	return model_list_at(app.publish.opened, app.publish.sending, app.publish.sent)
}

// What is wrong with the model, or to know about it.
@(private = "file")
publish_model_section :: proc() {
	s := &app.publish
	if s.error != "" {
		publish_problem(s.error)
		if s.opened != nil {
			line_passes(&s.error)
		}
	}
	if check := publish_check(); check != nil {
		for p in check.problems {
			publish_problem(p)
		}
		for n in check.notes {
			muted(n, SIZE_SMALL)
		}
	}
}

// Who is logged in, or what logging in waits for.
@(private = "file")
publish_account_strip :: proc() {
	s := &app.publish
	t := ui.theme
	account := publish_account()
	open, looked := s.steam_open.?
	if clay.UI(clay.ID("publish-account"))({layout = {sizing = {grow(), clay.SizingFit({min = px(ROW_HEIGHT)})}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
		switch {
		case account != nil && account.state == .Connected:
			glyph(.Success)
			label(presenters.publish_account_text(account^), t.text, wrap = .None)
		case s.connecting != nil:
			publish_working("Connecting to Steam")
		case s.starting:
			publish_working("Waiting for Steam")
		case looked && !open || account != nil && account.state == .Steam_Closed:
			glyph(.Info)
			label("Steam is not open", t.text, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if button("publish-connect", "Connect") {
				s.starting = true
				s.steam_error = ""
				job_drop(&s.steam)
				publish_steam_look(1000, start = true)
			}
		case account != nil && account.state != .Not_Tried:
			glyph(.Warning)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(presenters.publish_account_text(account^), t.text)
			}
			#partial switch account.state {
			// Not for a system that cannot publish: trying again changes nothing there.
			case .No_Install, .No_Licence, .Refused:
				if link("publish-again", "Try again", size = SIZE_SMALL) {
					publish_account_again()
				}
			}
		case:
			publish_working("Connecting to Steam")
		}
	}
	if s.steam_error != "" {
		publish_problem(s.steam_error)
	}
}

@(private = "file")
publish_team_section :: proc() {
	s := &app.publish
	if !publish_connected() {
		return
	}
	if property_row("Team") {
		orgs := publish_orgs()
		if len(orgs) == 0 {
			// One entry: the page where a team is made. The list is read
			// again by itself until a team shows.
			make_team := -1
			if choice_menu(&s.menu, "publish-team", &s.team_menu, {"Make a team on sbox.game"}, &make_team, PUBLISH_MENU, face = "No team yet") {
				open_url(presenters.PUBLISH_TEAM_PAGE)
			}
			tip("Models go out under a team. Make one on sbox.game and it shows here by itself.")
			return
		}
		names := make([]string, len(orgs), context.temp_allocator)
		idents := make([]string, len(orgs), context.temp_allocator)
		for o, i in orgs {
			names[i] = o.title != "" ? o.title : o.ident
			idents[i] = o.ident
		}
		if choice_menu(&s.menu, "publish-team", &s.team_menu, names, &s.team, PUBLISH_MENU, idents, "Choose a team") || s.team_menu {
			s.licence_menu = false
		}
	}
}

@(private = "file")
publish_name_section :: proc() {
	s := &app.publish
	t := ui.theme
	title := strings.trim_space(field_text(&s.title))
	problem := usecases.publish_title_problem(title)
	if property_row("Name") {
		_ = field("publish-title", &s.title, "What it is called", invalid = problem != "")
	}
	if problem != "" && title != "" {
		publish_problem(problem)
	}
	if column(SPACE_1) {
		ident := strings.trim_space(field_text(&s.ident))
		wrong := usecases.publish_ident_problem(ident)
		if property_row("Address") {
			_ = field("publish-ident", &s.ident, "crate", invalid = wrong != "" && ident != "")
		}
		if wrong != "" && ident != "" {
			publish_problem(wrong)
			return
		}
		team := publish_team_ident()
		label(presenters.publish_address(team, ident), t.text_muted, SIZE_SMALL, .Regular, .None)
		if team == "" || ident == "" {
			return
		}
		job := publish_found()
		switch {
		case job == nil:
			if s.lookup != nil && job_slow(s.lookup, 900) {
				muted("Looking it up…", SIZE_SMALL)
			}
		case !job.ok:
			muted(job.error, SIZE_SMALL)
		case:
			text, wrong := presenters.publish_package_text(job.publish.found, team, ident)
			if wrong {
				publish_problem(text)
			} else {
				label(text, t.text, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

// The picture, square: the chosen picture or the model as it will be taken.
publish_picture_square :: proc(id: clay.ElementId, side: f32 = PICTURE_VIEW) {
	s := &app.publish
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Publish_Draw{}
	back := PICTURE_BACKGROUND
	// The backdrop, and the picture drawn in a child: Clay draws an
	// element's own fill over its custom drawing.
	if clay.UI(id)({
		layout = {sizing = {fixed(side), fixed(side)}},
		backgroundColor = {f32(back.r), f32(back.g), f32(back.b), 255},
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		clip = {horizontal = true, vertical = true},
	}) {
		if clay.UI()({layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}}, custom = {customData = draw}}) {
			switch {
			case s.picture != "" && !job_done(s.picture_job):
				label("Reading…", {0xC8, 0xC8, 0xC8, 255}, SIZE_SMALL, wrap = .None)
			case s.picture == "" && s.view.source == nil:
				label("No mesh to show", {0xC8, 0xC8, 0xC8, 255}, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

// The picture people see it by: the model as it is turned here, or a file.
@(private = "file")
publish_picture_section :: proc() {
	s := &app.publish
	t := ui.theme
	if clay.UI()({layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_3), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}}, backgroundColor = t.viewport}) {
		if s.opening != nil && publish_check() == nil {
			if job_slow(s.opening, 300) {
				publish_working("Reading the model…")
			}
			return
		}
		square := clay.ID("publish-picture")
		viewing := s.picture == "" && s.view.source != nil
		if viewing {
			camera_input(&s.camera, hovered(square))
			if ui.released && s.camera.dragging {
				s.camera.dragging, s.camera.moved = false, false
			}
		}
		publish_picture_square(square, clamp(min(workspace_width() - work_dock_width(), ui.height / ui.scale - WORKBAR_HEIGHT) - 120, PICTURE_VIEW, 560))
		if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
			muted(viewing ? "The picture, as you turn it" : "The picture", SIZE_SMALL)
			if button("publish-choose-picture", "Another picture…") {
				dialog_open_file(.Publish_Picture)
			}
			if s.picture != "" && button("publish-model-view", "Back to the model") {
				publish_picture_set("")
			}
		}
		if s.picture != "" && job_done(s.picture_job) && !s.picture_job.ok {
			publish_problem(s.picture_job.error)
		}
	}
}

@(private = "file")
publish_extras_section :: proc() {
	s := &app.publish
	if property_row("What is new") {
		_ = field("publish-note", &s.note, "Optional")
	}
	if property_row("Licence") {
		names := make([]string, len(presenters.PUBLISH_LICENCES), context.temp_allocator)
		for l, i in presenters.PUBLISH_LICENCES {
			names[i] = l.name
		}
		if choice_menu(&s.menu, "publish-licence", &s.licence_menu, names, &s.licence, PUBLISH_MENU) || s.licence_menu {
			s.team_menu = false
		}
	}
}

// The Publish button, the ragdoll question, a publish under way, or how the
// last one ended.
@(private = "file")
publish_action :: proc(blocked: string) {
	s := &app.publish
	t := ui.theme
	title := strings.trim_space(field_text(&s.title))
	if title == "" {
		title = filepath.stem(s.path)
	}
	if job := s.sent; job != nil && !job.ok {
		if result_notice("publish-error", false, job.error) {
			job_drop(&s.sent)
		}
	}
	if s.asking != .None {
		question, add := fmt.tprintf("%s has no ragdoll, so it stays stiff when a player dies.", title), "Add a ragdoll"
		if s.asking == .Collision {
			question, add = "This model has no collision, so things pass straight through it.", "Add collision"
		}
		if banner(.Warning) {
			glyph(.Warning)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
				body(question)
				if row() {
					if button("publish-add", add, .Primary) {
						publish_answer(true)
					}
					if button("publish-without", "Publish without") {
						publish_answer(false)
					}
					if button("publish-ask-cancel", "Cancel") {
						s.said, s.asking = "", .None
					}
				}
			}
		}
		return
	}
	if job := s.sending; job != nil {
		text := "Getting the files ready…"
		counts := ""
		permille := -1
		switch Publish_Stage(sync.atomic_load(&job.publish.stage)) {
		case .Ragdoll:
			text = "Adding a ragdoll…"
		case .Collision:
			text = "Adding collision…"
		case .Picture, .Files:
		case .Sending:
			file: string
			file, counts, permille = presenters.publish_progress(job.publish.plan, i64(usecases.progress_count(&job.progress)))
			text = file != "" ? fmt.tprintf("Sending %s", file) : "Sending…"
		}
		if column(SPACE_2) {
			label(text, t.text, wrap = .None)
			// What adding collision did, once it is done.
			if Publish_Stage(sync.atomic_load(&job.publish.stage)) > .Collision && job.publish.collision != "" {
				muted(job.publish.collision, SIZE_SMALL)
			}
			progress_bar(permille)
			if row() {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(counts, t.text_muted, SIZE_SMALL, wrap = .None)
				}
				if button("publish-cancel", "Cancel") {
					job_drop(&s.sending)
				}
			}
		}
		return
	}
	foot_state(busy = false)
	text, _, _ := publish_says()
	if s.said != "" {
		severity(.Warning, "Everyone who uses it gets this one. Press again to send it.", SIZE_SMALL)
	}
	if job := publish_found(); job != nil && !job.ok && link("publish-look-again", "Try again", size = SIZE_SMALL) {
		job_drop(&s.looked)
		s.lookup_key = ""
	}
	if main_button("publish-go", elide_middle(text, .Semibold, pxu(SIZE_BODY), px(work_dock_width() - 4 * SPACE_3)), enabled = blocked == "") {
		publish_press()
	}
}
