package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain/hold"
import "../domain/weapon"
import "../formats/model"
import "../usecases"
import clay "../vendor/clay"

// Hold item: a character's motion from Movie Maker with the item in its hands,
// in 3D and over time. What is set here is written into the project, where
// Movie Maker's window sees it, and what is set there shows here.

Hold_Job :: struct {
	folder:  string,
	session: usecases.Hold_Session,
	result:  usecases.Hold_Result,
	models:  []usecases.Retarget_Source,
	// The item's shape.
	path:    string,
	item:    ^usecases.Weapon_Session,
	images:  []model.Image,
	shape:   Hold_Shape,
	use:     hold.Use_Kind,
	// Whether the item keeps the hands as they are set, and its file before.
	keep:    bool,
	before:  string,
	// Which of the two items it is about.
	which:   int,
	// A dropped file is opened as an animation when it is one, or else is an
	// item.
	dropped: bool,
	is_item: bool,
	// The clip taken of an animation, and all it has.
	clip:    string,
	clips:   []string,
	root:    string,
	to:      string,
	// The bones the items are to be put on.
	carrier: [2]string,
}

Hold_Part :: enum {
	Item,
	Left,
	Right,
}

Hold_Scope :: enum {
	Always,
	Block,
	Moment,
}

// What was set before a change: hold.json, and an item's file when the change
// was in it too.
Hold_Step :: struct {
	text:       string,
	path, item: string,
}

Hold_Section :: enum {
	Project,
	Character,
	Item,
	Hold,
	Adjust,
	Moves,
	More,
}

Hold_State :: struct {
	started:   bool,
	project:   Field,
	// The project of the field once it is one, and the button in it.
	root:      string,
	button:    usecases.Hold_Button,
	note:      string,
	entries:   []usecases.Hold_Entry,
	// What s&box has open now, the text it was read from, and when it was
	// looked at. asked is the character it was asked for, since asked_at.
	live:      usecases.Hold_Live,
	live_text: string,
	live_at:   u64,
	asked:     string,
	request:   string,
	search:    Field,
	// Whether the ones that are not in the movie are listed.
	outside:   bool,
	asked_at:  u64,
	folder:    string,
	// A motion read with its character; the last result; the item's shape.
	opening:   ^Job,
	shown:     ^Job,
	fitting:   ^Job,
	fitted:    ^Job,
	again:     bool,
	shaping:   [2]^Job,
	shape:     [2]^Job,
	preparing: ^Job,
	// An animation opened here, an item added to it, and the result saved.
	starting:  ^Job,
	started_from: ^Job,
	adding:    ^Job,
	saving:    ^Job,
	// The items of the clip before, for the next one of the same file.
	carry:     [2]string,
	error:     string,
	// hold.json as last read or written, and the motion's time.
	text:      string,
	stamp:     i64,
	looked:    u64,
	// Whether the motion was read with an s&box install known.
	engine:    bool,
	timer:     sdl.TimerID,
	undo:      [dynamic]Hold_Step,
	redo:      [dynamic]Hold_Step,
	changed:   u64,
	// The item the hands were just kept for, and until when that is said.
	kept:      int,
	kept_till: u64,
	// The item that is worked on, and the one a file is being chosen for.
	which:     int,
	picking:   int,
	part:      int,
	scope:     int,
	// 0 moves, 1 turns: the fields and the handle in the view.
	turn:      int,
	move:      Hold_Move,
	part_turn: int,
	part_menu: Choice_Menu,
	part_open: bool,
	// Whether each finger has its slider.
	each:      bool,
	// Frames in which the panel still scrolls to the chosen move's settings.
	reveal:    int,
	time:      f32,
	playing:   bool,
	last_tick: u64,
	closed:    [Hold_Section]bool,
}

HOLD_PROJECT_SETTING :: "hold_project"
HOLD_KINDS := [5]hold.Block_Kind{.Left, .Right, .Both, .Use, .Free}
HOLD_KIND_NAMES := [hold.Block_Kind]string{.Free = "Let go", .Left = "Left hand", .Right = "Right hand", .Both = "Both hands", .Use = "Use"}
HOLD_REST_NAMES := [hold.Rest]string{.Fall = "Falls", .Stay = "Stays", .Back = "Put back", .Hip = "On the hip", .Shoulders = "On the back"}

hold_open_window :: proc() {
	s := &app.hold
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Hold, "toolgun · Hold item", size, {760, 560}) {
		return
	}
	if s.started {
		return
	}
	context.allocator = windows[.Hold].ctx.allocator
	s.started = true
	s.closed[.More] = true
	hold_view_reset()
	hold_strip_open()
	project := gui_setting(HOLD_PROJECT_SETTING)
	if project == "" && app.project.shown != nil {
		project = app.project.shown.project.project.directory
	}
	hold_project_set(project)
	// Movie Maker writes at any time.
	s.timer = sdl.AddTimer(300, proc "c" (data: rawptr, id: sdl.TimerID, interval: u32) -> u32 {
		wake()
		return interval
	}, nil)
}

hold_window_closed :: proc() {
	s := &app.hold
	if s.timer != 0 {
		_ = sdl.RemoveTimer(s.timer)
	}
	hold_strip_close()
	hold_view_release()
	for job in ([13]^^Job{&s.opening, &s.shown, &s.fitting, &s.fitted, &s.shaping[0], &s.shaping[1], &s.shape[0], &s.shape[1], &s.preparing, &s.starting, &s.started_from, &s.adding, &s.saving}) {
		job_drop(job)
	}
	s^ = {}
}

hold_busy :: proc() -> bool {
	s := &app.hold
	return jobs_busy(s.opening, s.fitting, s.shaping[0], s.shaping[1], s.preparing, s.starting, s.adding, s.saving) || s.playing || hold_shot_pending()
}

hold_session :: proc() -> ^usecases.Hold_Session {
	s := &app.hold
	return s.shown != nil && s.shown.ok ? &s.shown.hold.session : nil
}

hold_result :: proc() -> ^usecases.Hold_Result {
	s := &app.hold
	return hold_session() != nil && s.fitted != nil && s.fitted.ok ? &s.fitted.hold.result : nil
}

// One of the two items, with what is set for it. Whoever edits, or reads the
// holds, goes through here.
Hold_Chosen :: struct {
	which:    int,
	// "" while it is not chosen.
	path:     string,
	document: ^hold.Document,
	// How it is held and where it is, once it is fitted.
	item:     ^usecases.Hold_Item,
	result:   ^hold.Result,
}

hold_which :: proc() -> int {
	return hold_has_other() ? app.hold.which : 0
}

// With someone else carrying the item too, both hands are taken.
hold_has_other :: proc() -> bool {
	session := hold_session()
	return session != nil && session.other.item_path != "" && session.with == ""
}

hold_chosen :: proc() -> Hold_Chosen {
	return hold_item_of(hold_which())
}

hold_item_of :: proc(which: int) -> (c: Hold_Chosen) {
	session, result := hold_session(), hold_result()
	c.which = which
	if session == nil {
		return
	}
	if which == 0 {
		c.path, c.document = session.item_path, &session.document
		if result != nil {
			c.item, c.result = &app.hold.fitted.hold.session.item, &result.first
		}
		return
	}
	c.path, c.document = hold_has_other() ? session.other.item_path : "", &session.other.document
	if c.path != "" && result != nil && result.has_other {
		c.item, c.result = &app.hold.fitted.hold.session.other.item, &result.other
	}
	return
}

// Everything below the two items is about this one from now on.
hold_choose :: proc(which: int) {
	s := &app.hold
	if hold_which() != which {
		s.which, s.move = which, {}
	}
}

hold_item_name :: proc(which: int) -> string {
	c := hold_item_of(which)
	if c.item != nil && c.item.name != "" {
		return c.item.name
	}
	return strings.trim_suffix(filepath.base(c.path), usecases.HOLD_ITEM_EXTENSION)
}

hold_go :: proc(time: f32) {
	app.hold.playing, app.hold.time = false, clamp(time, 0, hold_seconds())
}

hold_seconds :: proc() -> f32 {
	session := hold_session()
	return session == nil ? 0 : f32(session.motion.frames) / session.motion.fps
}

hold_frame_shown :: proc() -> int {
	session := hold_session()
	return session == nil ? 0 : clamp(int(app.hold.time * session.motion.fps + .5), 0, session.motion.frames - 1)
}

hold_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.hold
	#partial switch purpose {
	case .Hold_Project:
		hold_project_set(path)
	case .Hold_Animation:
		hold_start(path)
	case .Hold_Model:
		hold_use_model(path, s.picking)
	case .Hold_Save:
		if session := hold_session(); session != nil && hold_result() != nil && s.saving == nil {
			job := job_new(.Hold_Save)
			job.hold.folder = job_text(job, path)
			// The motion and its names are the shown one's.
			s.saving = job_go_reading(job, s.fitted, s.shown)
		}
	}
	windows[.Hold].again = true
}

// Asks for the model of one of the two items.
hold_pick_item :: proc(which: int) {
	app.hold.picking = which
	dialog_open_file(.Hold_Model)
}

@(private = "file")
hold_use_model :: proc(path: string, which: int) {
	s := &app.hold
	session := hold_session()
	if session == nil || s.adding != nil {
		return
	}
	job := job_new(.Hold_Add)
	job.engine = app.engine
	job.hold.which = session.item_path == "" ? 0 : which
	job.hold.folder, job.hold.path = job_text(job, session.folder), job_text(job, path)
	s.adding = job_go(job)
}

hold_remove_other :: proc() {
	s := &app.hold
	session := hold_session()
	session.other = {document = hold.DOCUMENT_DEFAULT}
	s.which, s.move = 0, {}
	hold_changed(apart = true)
}

// Opens an animation file without Movie Maker, one clip of it.
hold_start :: proc(path: string, clip := "", dropped := false) {
	s := &app.hold
	job_drop(&s.starting)
	job := job_new(.Hold_Start)
	job.engine = app.engine
	job.hold.dropped = dropped
	job.hold.path, job.hold.clip = job_text(job, path), job_text(job, clip)
	job.hold.root = job_text(job, s.root)
	s.starting = job_go(job)
}

hold_put_text :: proc(to: ^string, text: string) {
	delete(to^, windows[.Hold].ctx.allocator)
	to^ = strings.clone(text, windows[.Hold].ctx.allocator)
}

hold_project_set :: proc(path: string) {
	s := &app.hold
	field_set(&s.project, path)
	hold_put_text(&s.root, usecases.hold_project(app.services, path, context.temp_allocator))
	hold_put_text(&s.note, "")
	s.closed[.Project] = false
	if s.root == "" {
		return
	}
	gui_set(HOLD_PROJECT_SETTING, s.root)
	s.button = usecases.hold_button(app.services, s.root)
	s.closed[.Project] = s.button == .Installed
	hold_entries_read()
	folder := usecases.hold_shown(app.services, s.root, context.temp_allocator)
	if folder == "" && len(s.entries) > 0 {
		folder = s.entries[0].folder
	}
	if folder != "" {
		hold_open(folder)
	} else if session := hold_session(); s.opening != nil || session != nil && !usecases.hold_from_file(session) {
		hold_unload()
	}
}

// Another project's character goes when a project has none of its own yet.
@(private = "file")
hold_unload :: proc() {
	s := &app.hold
	for job in ([4]^^Job{&s.opening, &s.shown, &s.fitting, &s.fitted}) {
		job_drop(job)
	}
	hold_forget_steps()
	hold_put_text(&s.folder, "")
	hold_put_text(&s.text, "")
	s.again, s.playing = false, false
	s.time, s.which, s.move = 0, 0, {}
}

// A character's folder, as Movie Maker asks for it, a project or an animation.
hold_open_from :: proc(given: string) {
	path := filepath.clean(given, context.temp_allocator) or_else given
	if app.services.files.kind(path) == .File && !strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".sbproj") {
		hold_start(path)
		return
	}
	if _, ok := app.services.files.stat(filepath.join({path, "motion.json"}, context.temp_allocator) or_else path, context.temp_allocator); !ok {
		hold_project_set(path)
		return
	}
	usecases.hold_show(app.services, path)
	// PROJECT/.toolgun/hold/CHARACTER; one outside a project opens alone.
	hold_project_set(filepath.dir(filepath.dir(filepath.dir(path))))
	if app.hold.folder != path {
		hold_open(path)
	}
}

@(private = "file")
hold_entries_read :: proc() {
	s := &app.hold
	allocator := windows[.Hold].ctx.allocator
	for e in s.entries {
		delete(e.folder, allocator)
		delete(e.title, allocator)
	}
	delete(s.entries, allocator)
	s.entries = usecases.hold_entries(app.services, s.root, allocator)
}

// Reads a character's motion, as Movie Maker wrote it into a folder.
hold_open :: proc(folder: string) {
	s := &app.hold
	context.allocator = windows[.Hold].ctx.allocator
	// Cloned first: it may be the one it replaces.
	own := strings.clone(folder)
	delete(s.folder)
	s.folder = own
	job_drop(&s.opening)
	job_drop(&s.fitting)
	hold_forget_steps()
	job := job_new(.Hold_Open)
	job.engine = app.engine
	s.engine = app.engine != nil
	job.hold.folder = job_text(job, own)
	s.stamp = motion_stamp(own)
	s.opening = job_go(job)
	windows[.Hold].again = true
}

@(private = "file")
hold_forget_steps :: proc() {
	s := &app.hold
	hold_steps_clear(&s.undo)
	hold_steps_clear(&s.redo)
}

@(private = "file")
hold_steps_clear :: proc(steps: ^[dynamic]Hold_Step) {
	for step in steps {
		hold_step_delete(step)
	}
	clear(steps)
}

@(private = "file")
hold_step_delete :: proc(step: Hold_Step) {
	allocator := windows[.Hold].ctx.allocator
	delete(step.text, allocator)
	delete(step.path, allocator)
	delete(step.item, allocator)
}

@(private = "file")
motion_stamp :: proc(folder: string) -> i64 {
	path, _ := filepath.join({folder, "motion.json"}, context.temp_allocator)
	at, _ := app.services.files.modified(path)
	return at
}

hold_job_run :: proc(job: ^Job, s: usecases.Services) {
	h := &job.hold
	allocator := job_allocator(job)
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Hold_Open:
		h.session, job.error = usecases.hold_session_read(s, h.folder, allocator)
		if job.error == "" {
			h.models = usecases.hold_models_read(s, &h.session, engine.path, &job.progress, allocator)
		}
	case .Hold_Fit:
		// Its own copy of what is set; the motion is read where it is.
		h.session = job.reads[0].hold.session
		h.session.item, h.session.other.item = {}, {}
		job.error = usecases.hold_document_load(s, &h.session, allocator)
		if job.error == "" {
			h.result, job.error = usecases.hold_session_fit(s, &h.session, allocator)
		}
	case .Hold_Shape:
		item, error := usecases.hold_item_read(s, h.path, allocator)
		job.error = error
		if error == "" {
			context.allocator = allocator
			h.item, job.error = usecases.weapon_open(s, {path = item.mesh, scale = 1}, allocator)
			if job.error == "" {
				h.images = usecases.weapon_images(s, h.item, allocator)
				h.shape = hold_shape_read(h.item.analysis, allocator)
			}
		}
	case .Hold_Start:
		source, error := usecases.retarget_open(s, h.path, allocator, engine.path, images = false)
		if h.dropped && (error != "" || len(source.clips) == 0 || !hold_has_arms(source)) {
			h.is_item = true
			break
		}
		job.error = error
		if error == "" && len(source.clips) == 0 {
			job.error = fmt.aprintf("%s has no motion.", filepath.base(h.path), allocator = allocator)
		}
		if job.error == "" {
			h.clips = make([]string, len(source.clips), allocator)
			for c, i in source.clips {
				h.clips[i] = c.name
			}
			if h.clip == "" {
				h.clip = h.clips[0]
			}
			h.folder = usecases.hold_folder_for(s, h.root, h.path, h.clip, allocator)
			job.error = usecases.hold_session_start(s, h.path, h.clip, h.folder, engine = engine.path)
		}
	case .Hold_Add:
		h.path, job.error = usecases.hold_item_add(s, h.folder, h.path, engine.path, allocator)
	case .Hold_Save:
		fitted := &job.reads[0].hold
		context.allocator = allocator
		h.to = usecases.hold_save_path(s, &fitted.session, h.folder, allocator)
		h.carrier[0] = usecases.hold_carrier(&fitted.session, fitted.result.main)
		if fitted.result.has_other {
			// Two never share one.
			h.carrier[1] = usecases.hold_carrier(&fitted.session, fitted.result.other.main)
			if h.carrier[1] == h.carrier[0] || weapon.index_of(fitted.session.motion.skeleton^, h.carrier[1]) < 0 {
				h.carrier[1] = "hold_item_2"
			}
		}
		job.error = usecases.hold_animation_write(s, &fitted.session, &fitted.result, h.to)
	case .Hold_Prepare:
		before, _ := s.files.read_file(h.path, allocator)
		h.before = string(before)
		if h.keep {
			h.session = job.reads[0].hold.session
			h.session.item, h.session.other.item = {}, {}
			job.error = usecases.hold_document_load(s, &h.session, allocator)
			if job.error == "" {
				job.error = usecases.hold_item_keep(s, &h.session, h.which, allocator)
			}
			break
		}
		old, error := usecases.hold_item_read(s, h.path, allocator)
		item: usecases.Hold_Item
		if error == "" {
			item, error = usecases.hold_item_prepare(s, old.source, h.path, h.use, nil, allocator, engine.path)
			item.name = old.name
			if old.kept {
				// Where it is used changes nothing about a grip that was kept.
				item.kept = true
				for kind in old.has & item.has {
					from, to := &old.held[kind], &item.held[kind]
					to.hands, to.along, to.has, to.has_trigger, to.slide = from.hands, from.along, from.has, from.has_trigger, from.slide
				}
			}
		}
		if error == "" && !s.files.write_file(h.path, transmute([]byte)usecases.hold_item_text(&item, allocator)) {
			error = fmt.aprintf("Cannot write %s.", h.path, allocator = allocator)
		}
		job.error = error
	}
	job.ok = job.error == ""
}

// Whether a file has a character, by its bones, and not only a thing that moves.
@(private = "file")
hold_has_arms :: proc(source: usecases.Retarget_Source) -> bool {
	bones := source.skeleton.bones
	defs := make([]weapon.Bone_Def, len(bones), context.temp_allocator)
	for b, i in bones {
		defs[i] = {b.name, b.parent >= 0 ? bones[b.parent].name : "", {b.rest.translation, b.rest.rotation}}
	}
	skeleton, error := weapon.skeleton_create(defs, context.temp_allocator)
	if error != "" {
		return false
	}
	rig, ok := weapon.character_rig_from(&skeleton, allocator = context.temp_allocator)
	return ok && rig.has_left
}

hold_fit :: proc() {
	s := &app.hold
	if session := hold_session(); session == nil || session.item_path == "" {
		s.again = false
		job_drop(&s.fitting)
		job_drop(&s.fitted)
		return
	}
	if s.fitting != nil {
		s.again = true
		return
	}
	job := job_new(.Hold_Fit)
	s.fitting = job_go_reading(job, s.shown)
}

@(private = "file")
document_path :: proc() -> string {
	// While another one is read, the one shown is still worked on.
	session := hold_session()
	path, _ := filepath.join({session != nil ? session.folder : app.hold.folder, "hold.json"}, context.temp_allocator)
	return path
}

@(private = "file")
document_text :: proc() -> string {
	data, _ := app.services.files.read_file(document_path(), context.temp_allocator)
	return string(data)
}

// hold.json into what is shown, with the chosen move still chosen.
@(private = "file")
hold_reload :: proc(session: ^usecases.Hold_Session) -> (error: string) {
	kept := hold_move_keep()
	error = usecases.hold_document_load(app.services, session, job_allocator(app.hold.shown))
	hold_move_find(kept)
	return
}

// Writes a change for Movie Maker and fits again. Changes in quick
// succession, like a drag, are one step to undo; apart is always its own.
hold_changed :: proc(apart := false) {
	s := &app.hold
	session := hold_session()
	if session == nil {
		return
	}
	now := sdl.GetTicks()
	if apart || now - s.changed > 600 {
		hold_step(&s.undo)
		hold_steps_clear(&s.redo)
	}
	s.changed, s.kept_till = apart ? 0 : now, 0
	hold_put_text(&s.note, "")
	if error := usecases.hold_document_save(app.services, session); error != "" {
		hold_put_text(&s.error, error)
		return
	}
	hold_put_text(&s.text, document_text())
	hold_fit()
}

// Has the item's file made again: used at another place, or with the hands of
// the character that is shown.
hold_prepare :: proc(which: int, use := hold.Use_Kind.None, keep := false) {
	s := &app.hold
	if s.preparing != nil {
		return
	}
	job := job_new(.Hold_Prepare)
	job.engine = app.engine
	job.hold.which, job.hold.use, job.hold.keep = which, use, keep
	job.hold.folder, job.hold.path = job_text(job, hold_session().folder), job_text(job, hold_item_of(which).path)
	s.preparing = job_go_reading(job, s.shown)
}

@(private = "file")
hold_step :: proc(to: ^[dynamic]Hold_Step, path := "", item := "") {
	allocator := windows[.Hold].ctx.allocator
	if to.allocator.procedure == nil {
		to.allocator = allocator
	}
	append(to, Hold_Step{strings.clone(app.hold.text, allocator), strings.clone(path, allocator), strings.clone(item, allocator)})
}

hold_back :: proc(from, to: ^[dynamic]Hold_Step) {
	s := &app.hold
	session := hold_session()
	// A grip that is being saved is not taken back halfway.
	if len(from) == 0 || session == nil || s.preparing != nil {
		return
	}
	step := pop(from)
	defer hold_step_delete(step)
	s.kept_till = 0
	text := step.text
	if step.path != "" {
		item, _ := app.services.files.read_file(step.path, context.temp_allocator)
		hold_step(to, step.path, string(item))
		_ = app.services.files.write_file(step.path, transmute([]byte)step.item)
	} else {
		hold_step(to)
	}
	revision := session.revision
	// An animation from a file has only the items that are set.
	from_file := usecases.hold_from_file(session)
	if text == "" {
		// Before anything was set.
		session.document, session.other, session.with = hold.DOCUMENT_DEFAULT, {document = hold.DOCUMENT_DEFAULT}, ""
		s.move = {}
		if from_file {
			session.item_path = ""
		}
	} else if app.services.files.write_file(document_path(), transmute([]byte)text) {
		if from_file {
			session.item_path = ""
		}
		_ = hold_reload(session)
	}
	session.revision = revision
	_ = usecases.hold_document_save(app.services, session)
	hold_put_text(&s.text, document_text())
	s.changed = 0
	hold_fit()
}

@(private = "file")
hold_poll :: proc() {
	s := &app.hold
	if s.opening != nil && job_done(s.opening) {
		// What was changed on the old one meanwhile went into its own file.
		before := hold_session()
		same := before != nil && before.folder == s.opening.hold.folder
		kept := same ? hold_move_keep() : {}
		s.move = {}
		job_drop(&s.fitting)
		job_drop(&s.fitted)
		job_drop(&s.shown)
		s.again = false
		hold_forget_steps()
		s.shown, s.opening = s.opening, nil
		hold_put_text(&s.error, s.shown.ok ? "" : s.shown.error)
		if s.shown.ok {
			// It may have been read before the last change was written.
			_ = usecases.hold_document_load(app.services, &s.shown.hold.session, job_allocator(s.shown))
			// One from a file needs no project.
			s.closed[.Project] ||= usecases.hold_from_file(&s.shown.hold.session)
		}
		if same {
			hold_move_find(kept)
		} else {
			s.which = 0
		}
		hold_put_text(&s.text, document_text())
		s.time = min(s.time, hold_seconds())
		if s.shown.ok && s.shown.hold.session.item_path == "" && s.carry[0] != "" && s.started_from != nil && s.started_from.hold.folder == s.folder {
			// Another clip of the same file: with the same items.
			s.shown.hold.session.item_path = strings.clone(s.carry[0], job_allocator(s.shown))
			s.shown.hold.session.other.item_path = strings.clone(s.carry[1], job_allocator(s.shown))
			_ = usecases.hold_document_save(app.services, &s.shown.hold.session)
			hold_put_text(&s.text, document_text())
		}
		if s.shown.ok && s.shown.hold.session.item_path != "" {
			hold_fit()
		}
	}
	if s.fitting != nil && job_done(s.fitting) {
		if s.fitting.ok {
			job_drop(&s.fitted)
			s.fitted, s.fitting = s.fitting, nil
			hold_put_text(&s.error, "")
		} else {
			hold_put_text(&s.error, s.fitting.error)
			job_drop(&s.fitting)
		}
		if s.again {
			s.again = false
			hold_fit()
		}
	}
	if s.preparing != nil && job_done(s.preparing) {
		hold_put_text(&s.error, s.preparing.error)
		if h := &s.preparing.hold; s.preparing.ok && hold_session() != nil && hold_session().folder == h.folder {
			if h.keep {
				// How far along a barrel the front hand is stays set.
				hold_item_of(h.which).document.adjust.hands = (h.which == 0 ? h.session.document : h.session.other.document).adjust.hands
				hold_session().kept = h.session.kept
			}
			// The change is in the item's file too.
			steps := len(s.undo)
			hold_changed(apart = true)
			if len(s.undo) > steps {
				last := &s.undo[steps]
				hold_put_text(&last.path, h.path)
				hold_put_text(&last.item, h.before)
			}
			if h.keep {
				s.kept, s.kept_till = h.which, sdl.GetTicks() + 5000
			}
		}
		job_drop(&s.preparing)
	}
	if s.starting != nil && job_done(s.starting) {
		hold_put_text(&s.error, s.starting.error)
		if s.starting.hold.is_item {
			session := hold_session()
			switch {
			case session == nil:
				hold_put_text(&s.error, "That file has no character with a motion. Open an animation first, then drop the item.")
			case !usecases.hold_from_file(session):
				hold_put_text(&s.error, "This character is from Movie Maker. Choose its items in s&box.")
			case:
				hold_use_model(s.starting.hold.path, hold_which())
			}
			job_drop(&s.starting)
		} else if s.starting.ok {
			same := s.started_from != nil && s.started_from.hold.path == s.starting.hold.path && s.folder == s.started_from.hold.folder
			session := hold_session()
			hold_put_text(&s.carry[0], same && session != nil ? session.item_path : "")
			hold_put_text(&s.carry[1], same && session != nil ? session.other.item_path : "")
			job_drop(&s.started_from)
			s.started_from, s.starting = s.starting, nil
			usecases.hold_show(app.services, s.started_from.hold.folder)
			hold_entries_read()
			hold_open(s.started_from.hold.folder)
		} else {
			job_drop(&s.starting)
		}
	}
	if s.adding != nil && job_done(s.adding) {
		hold_put_text(&s.error, s.adding.error)
		if session := hold_session(); s.adding.ok && session != nil && session.folder == s.adding.hold.folder {
			path := strings.clone(s.adding.hold.path, job_allocator(s.shown))
			if s.adding.hold.which == 0 {
				session.item_path = path
			} else {
				session.other.item_path = path
			}
			hold_choose(s.adding.hold.which)
			hold_changed(apart = true)
		} else if s.adding.ok && s.adding.hold.which == 1 {
			hold_put_text(&s.error, "Another character was opened meanwhile. Add the second item again.")
		} else if s.adding.ok {
			hold_put_text(&s.error, usecases.hold_item_give(app.services, s.adding.hold.folder, s.adding.hold.path))
		}
		job_drop(&s.adding)
	}
	if s.saving != nil && job_done(s.saving) {
		hold_put_text(&s.error, s.saving.error)
		if s.saving.ok {
			on := s.saving.hold.carrier
			hold_put_text(&s.note, on[1] == "" ? fmt.tprintf("Saved %s. Put the item on the bone %s in s&box.", s.saving.hold.to, on[0]) : fmt.tprintf("Saved %s. Put the items on the bones %s and %s in s&box.", s.saving.hold.to, on[0], on[1]))
		}
		job_drop(&s.saving)
	}
	for &shaping, which in s.shaping {
		if shaping != nil && job_done(shaping) {
			job_drop(&s.shape[which])
			s.shape[which], shaping = shaping, nil
		}
	}
	if s.shown != nil && s.opening == nil && !s.engine && app.engine != nil {
		// The install was still being looked for: the character's model is in it.
		hold_open(s.folder)
	}
	session := hold_session()
	for which in 0 ..< 2 {
		path := hold_item_of(which).path
		if session != nil && path == "" {
			job_drop(&s.shaping[which])
			job_drop(&s.shape[which])
		} else if path != "" && s.shaping[which] == nil && s.preparing == nil && (s.shape[which] == nil || s.shape[which].hold.path != path) {
			job := job_new(.Hold_Shape)
			job.hold.path = job_text(job, path)
			s.shaping[which] = job_go(job)
		}
	}
	now := sdl.GetTicks()
	if s.root == "" || now - s.looked < 250 {
		return
	}
	s.looked = now
	hold_live_look(now)
	// What Movie Maker did meanwhile: another character, another motion,
	// something set there.
	if folder := usecases.hold_shown(app.services, s.root, context.temp_allocator); folder != "" && folder != s.folder && s.opening == nil {
		hold_entries_read()
		hold_open(folder)
		return
	}
	if s.folder == "" || s.opening != nil {
		return
	}
	if stamp := motion_stamp(s.folder); stamp != 0 && stamp != s.stamp {
		hold_open(s.folder)
		return
	}
	if session == nil || s.preparing != nil {
		return
	}
	if text := document_text(); text != "" && text != s.text {
		kept := session.kept
		if hold_reload(session) == "" {
			if session.kept != kept {
				// Kept in s&box: what was set before is in the item's file.
				hold_steps_clear(&s.undo)
				hold_steps_clear(&s.redo)
			} else {
				hold_step(&s.undo)
			}
			hold_put_text(&s.text, text)
			s.changed = 0
			hold_fit()
		}
	}
}

// ---- what is set ------------------------------------------------------------------------------

hold_blocks :: proc() -> []hold.Block {
	c := hold_chosen()
	if c.document != nil && len(c.document.blocks) > 0 {
		return c.document.blocks
	}
	return c.result == nil ? nil : c.result.blocks
}

hold_block_at :: proc(time: f32) -> int {
	blocks := hold_blocks()
	for b, i in blocks {
		if time < b.to {
			return i
		}
	}
	return len(blocks) - 1
}

// The hand that has the time for something else then, and whether the item is
// held at all.
hold_free_side :: proc(time: f32) -> (side: hold.Side, held: bool) {
	if blocks := hold_blocks(); len(blocks) > 0 {
		kind := blocks[hold_block_at(time)].kind
		if kind == .Left || kind == .Right {
			return kind == .Left ? .Right : .Left, true
		}
		held = kind != .Free
	}
	return hold_chosen().result.main == .Left ? .Right : .Left, held
}

// The found blocks become the character's own once one of them is changed.
hold_own_blocks :: proc() -> bool {
	c := hold_chosen()
	if c.result == nil {
		return false
	}
	if len(c.document.blocks) == 0 {
		own := make([]hold.Block, len(c.result.blocks), job_allocator(app.hold.shown))
		copy(own, c.result.blocks)
		c.document.blocks = own
	}
	return len(c.document.blocks) > 0
}

@(private = "file")
hold_blocks_set :: proc(blocks: []hold.Block) {
	own := make([]hold.Block, len(blocks), job_allocator(app.hold.shown))
	copy(own, blocks)
	from: f32
	for &b in own {
		b.from = from
		from = b.to
	}
	hold_chosen().document.blocks = own
	hold_changed(apart = true)
}

hold_set_kind :: proc(kind: hold.Block_Kind) {
	if (kind == .Left || kind == .Right) && hold_has_other() {
		// Each hand has one: they change hands together.
		side: hold.Side = kind == .Left ? .Left : .Right
		c := hold_chosen()
		session := hold_session()
		// What is set counts before what the last fit says.
		main, known := session.document.main.?
		if known && c.which == 1 {
			main = main == .Left ? .Right : .Left
		} else if !known && c.result != nil {
			main, known = c.result.main, true
		}
		if known && main != side {
			hold_swap_hands(&session.document)
			hold_swap_hands(&session.other.document)
			session.document.main = c.which == 0 ? side : side == .Left ? .Right : .Left
			if len(c.document.blocks) > 0 {
				if b := &c.document.blocks[hold_block_at(app.hold.time)]; b.kind == .Free {
					b.kind = kind
				}
			}
			hold_changed(apart = true)
			return
		}
		// Clicked again before the swap is fitted: the holds shown are still
		// the ones before it.
		if app.hold.fitting != nil && len(c.document.blocks) == 0 {
			return
		}
	}
	if !hold_own_blocks() {
		return
	}
	b := &hold_chosen().document.blocks[hold_block_at(app.hold.time)]
	if b.kind != kind {
		b.kind, b.sure = kind, 1
		hold_changed(apart = true)
	}
}

// All that is set for one hand is for the other from now on.
hold_swap_hands :: proc(d: ^hold.Document) {
	turn :: proc(a: ^hold.Adjust) {
		a.hands[.Left], a.hands[.Right] = a.hands[.Right], a.hands[.Left]
		a.elbows[.Left], a.elbows[.Right] = a.elbows[.Right], a.elbows[.Left]
		for &hand in a.hands {
			// Outwards stays outwards.
			hand.move.y, hand.turn.x, hand.turn.z = -hand.move.y, -hand.turn.x, -hand.turn.z
		}
	}
	turn(&d.adjust)
	for &b in d.blocks {
		b.kind = b.kind == .Left ? .Right : b.kind == .Right ? .Left : b.kind
		turn(&b.adjust)
	}
	for &m in d.moments {
		turn(&m.adjust)
	}
	for &a in d.actions {
		a.side = a.side == .Left ? .Right : .Left
		a.spot.y, a.out.y, a.turn.x, a.turn.z = -a.spot.y, -a.out.y, -a.turn.x, -a.turn.z
	}
	for &p in d.parts {
		if hand, set := p.hand.?; set {
			p.hand = hand == .Left ? .Right : .Left
		}
	}
}

// Where the item is while nothing holds it.
hold_set_rest :: proc(rest: hold.Rest) {
	if !hold_own_blocks() {
		return
	}
	b := &hold_chosen().document.blocks[hold_block_at(app.hold.time)]
	if b.rest != rest {
		b.rest = rest
		hold_changed(apart = true)
	}
}

hold_can_find :: proc() -> bool {
	document := hold_chosen().document
	return document != nil && len(document.blocks) > 0
}

hold_find_again :: proc() {
	hold_chosen().document.blocks = nil
	hold_changed(apart = true)
}

hold_can_split :: proc() -> bool {
	time := app.hold.time
	i := hold_block_at(time)
	if i < 0 {
		return false
	}
	b := hold_blocks()[i]
	return time - b.from >= .05 && b.to - time >= .05
}

hold_split :: proc() {
	s := &app.hold
	if !hold_can_split() || !hold_own_blocks() {
		return
	}
	blocks := hold_chosen().document.blocks
	i := hold_block_at(s.time)
	next := make([dynamic]hold.Block, context.temp_allocator)
	append(&next, ..blocks[:i + 1])
	next[i].to = s.time
	append(&next, ..blocks[i:])
	hold_blocks_set(next[:])
}

hold_remove :: proc() {
	if len(hold_blocks()) < 2 || !hold_own_blocks() {
		return
	}
	blocks := hold_chosen().document.blocks
	i := hold_block_at(app.hold.time)
	next := make([dynamic]hold.Block, context.temp_allocator)
	append(&next, ..blocks)
	// The one before it takes its time, or the next when it is the first.
	if i > 0 {
		next[i - 1].to = next[i].to
	}
	ordered_remove(&next, i)
	hold_blocks_set(next[:])
}

hold_moment_at :: proc(time: f32) -> int {
	document := hold_chosen().document
	best, near := -1, max(f32)
	if document != nil {
		for m, i in document.moments {
			if d := abs(m.at - time); d < m.width / 2 && d < near {
				best, near = i, d
			}
		}
	}
	return best
}

// Moments in which nothing is set go. Reports whether there were any.
hold_moments_tidy :: proc() -> bool {
	d := hold_chosen().document
	if d == nil {
		return false
	}
	count := 0
	for m in d.moments {
		if m.adjust != {} {
			d.moments[count] = m
			count += 1
		}
	}
	gone := count < len(d.moments)
	d.moments = d.moments[:count]
	return gone
}

hold_moment_remove :: proc(index: int) {
	d := hold_chosen().document
	copy(d.moments[index:], d.moments[index + 1:])
	d.moments = d.moments[:len(d.moments) - 1]
	hold_changed(apart = true)
}

// The adjustment the fields show; with make it is there to be changed.
hold_adjust :: proc(make_it := false) -> ^hold.Adjust {
	@(static) none: hold.Adjust
	none = {}
	s := &app.hold
	d := hold_chosen().document
	if d == nil {
		return &none
	}
	switch Hold_Scope(s.scope) {
	case .Always:
		return &d.adjust
	case .Block:
		if len(d.blocks) == 0 && (!make_it || !hold_own_blocks()) {
			return &none
		}
		return &d.blocks[hold_block_at(s.time)].adjust
	case .Moment:
		i := hold_moment_at(s.time)
		if i < 0 {
			if !make_it {
				return &none
			}
			own := make([]hold.Moment, len(d.moments) + 1, job_allocator(s.shown))
			copy(own, d.moments)
			i = len(d.moments)
			own[i] = {at = s.time, width = .3}
			d.moments = own
		}
		return &d.moments[i].adjust
	}
	return &none
}

hold_side :: proc() -> hold.Side {
	return Hold_Part(app.hold.part) == .Left ? .Left : .Right
}

// Where the shown part of an adjustment is moved and turned.
hold_move_turn :: proc(a: ^hold.Adjust) -> (move, turn: ^weapon.Vec3) {
	if Hold_Part(app.hold.part) == .Item {
		return &a.move, &a.turn
	}
	h := &a.hands[hold_side()]
	return &h.move, &h.turn
}

// ---- the window -------------------------------------------------------------------------------

hold_frame :: proc() {
	s := &app.hold
	hold_poll()
	hold_shot_drive()
	now := sdl.GetTicks()
	delta := s.last_tick == 0 ? 0 : f32(now - s.last_tick) / 1000
	s.last_tick = now
	if s.playing {
		s.time += min(delta, .1)
		if length := hold_seconds(); s.time >= length {
			s.time = 0
		}
	}
	if !ui.dragging && ui.dropped != "" {
		lower := strings.to_lower(ui.dropped, context.temp_allocator)
		switch {
		case strings.has_suffix(lower, ".sbproj") || usecases.hold_project(app.services, ui.dropped, context.temp_allocator) != "":
			hold_project_set(ui.dropped)
		case:
			hold_start(ui.dropped, dropped = true)
		}
		clear(&ui.drops)
		ui.dropped = ""
	}
	// Delete is the strip's only while it was used last.
	if ui.pressed && ui.focus == clay.ID("hold-strip").id && !hovered(clay.ID("hold-strip")) && !hovered(clay.ID("hold-menu")) {
		ui.focus = 0
	}
	if ui.released && hold_moments_tidy() {
		// A drag ended at nothing: still the same step.
		s.changed = now
		hold_changed()
	}
	if session := hold_session(); session != nil && ui.work.editing == 0 && !ui.text_input {
		step := 1 / session.motion.fps
		switch {
		case key_pressed(sdl.K_Z, CTRL):
			hold_back(&s.undo, &s.redo)
		case key_pressed(sdl.K_Z, CTRL + SHIFT), key_pressed(sdl.K_Y, CTRL):
			hold_back(&s.redo, &s.undo)
		case key_pressed(sdl.K_COMMA):
			s.playing, s.time = false, max(s.time - step, 0)
		case key_pressed(sdl.K_PERIOD):
			s.playing, s.time = false, min(s.time + step, hold_seconds())
		case ui.focus == clay.ID("hold-strip").id && (key_pressed(sdl.K_DELETE) || key_pressed(sdl.K_BACKSPACE)):
			hold_strip_delete()
		}
	}
	t := ui.theme
	if clay.UI(clay.ID("hold-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		hold_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if clay.UI()({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}}) {
				hold_view_panel()
				hold_strip()
			}
			hold_panel()
		}
	}
	hold_strip_menu()
}

@(private = "file")
hold_live_look :: proc(now: u64) {
	s := &app.hold
	if now - s.live_at < 700 {
		return
	}
	s.live_at = now
	allocator := windows[.Hold].ctx.allocator
	if text := usecases.hold_live_text(app.services, s.root, context.temp_allocator); text != s.live_text {
		hold_put_text(&s.live_text, text)
		usecases.hold_live_delete(&s.live, allocator)
		s.live = usecases.hold_live_parse(s.root, text, allocator)
		ui.again = true
	}
	switch {
	case s.asked == "":
	case s.live.request == s.request:
		hold_put_text(&s.asked, "")
		ui.again = true
	case now - s.asked_at > 15000:
		usecases.hold_ask_back(app.services, s.root)
		hold_put_text(&s.asked, "")
		hold_put_text(&s.error, "s&box did not answer. Look whether it is busy or closed.")
		ui.again = true
	}
}

// Whether s&box has a character that can be loaded.
hold_live_ready :: proc() -> bool {
	for c in app.hold.live.characters {
		if c.folder != "" {
			return true
		}
	}
	return false
}

// Loads a character from the movie that is open in s&box.
@(private = "file")
hold_ask :: proc(folder: string) {
	s := &app.hold
	request, ok := usecases.hold_ask(app.services, folder, context.temp_allocator)
	hold_put_text(&s.request, request)
	hold_put_text(&s.error, "")
	if !ok {
		hold_put_text(&s.error, "Cannot write into the project folder.")
		return
	}
	hold_put_text(&s.asked, folder)
	s.asked_at = sdl.GetTicks()
}

// A list longer than this scrolls and can be searched.
@(private = "file")
HOLD_LIST_ROWS :: 8

// As high as its rows; a longer one shows half a row, so it is seen to scroll.
hold_list_box :: proc(rows: int) -> clay.ElementDeclaration {
	height := rows > HOLD_LIST_ROWS ? HOLD_LIST_ROWS + .5 : f32(rows)
	return {layout = {sizing = {grow(), clay.SizingFixed(px(height * ROW_HEIGHT))}, layoutDirection = .TopToBottom}, clip = {vertical = true, childOffset = clay.GetScrollOffset()}}
}

// The characters of the movie in s&box, then the ones that are only here.
hold_characters_panel :: proc() {
	s := &app.hold
	live := s.live_text != ""
	Row :: struct {
		name, holds, folder: string,
		live:                bool,
	}
	rows := make([dynamic]Row, context.temp_allocator)
	outside := make([dynamic]string, context.temp_allocator)
	why := ""
	for c in s.live.characters {
		if c.folder != "" {
			append(&rows, Row{c.name, c.holds, c.folder, true})
		} else {
			append(&outside, c.name)
			why = c.why
		}
	}
	// Characters opened before that are not in what is open now.
	for e in s.entries {
		listed := false
		for r in rows[:len(rows)] {
			listed ||= r.folder == e.folder
		}
		if !listed {
			append(&rows, Row{name = e.title, folder = e.folder})
		}
	}
	section_label(live ? "Characters in s&box" : "Characters")
	if len(rows) + len(outside) > HOLD_LIST_ROWS {
		field("hold-search", &s.search, fmt.tprintf("Search %d characters", len(rows) + len(outside)))
	}
	search := strings.to_lower(strings.trim_space(field_text(&s.search)), context.temp_allocator)
	if len(rows) + len(outside) <= HOLD_LIST_ROWS {
		search = ""
	}
	matches :: proc(search: string, names: ..string) -> bool {
		for n in names {
			if strings.contains(strings.to_lower(n, context.temp_allocator), search) {
				return true
			}
		}
		return search == ""
	}
	found := 0
	for r in rows {
		found += matches(search, r.name, r.holds) ? 1 : 0
	}
	open_folder := ""
	if found > 0 {
		if clay.UI(clay.ID("hold-list"))(hold_list_box(found)) {
			for r, i in rows {
				if !matches(search, r.name, r.holds) {
					continue
				}
				row_id := clay.ID("hold-character", u32(i))
				// Rows scrolled out of the panel are not under the pointer.
				if clicked(row_id) && hovered(clay.ID("hold-panel")) && s.asked == "" && (r.live || r.folder != s.folder) {
					if r.live {
						hold_ask(r.folder)
					} else {
						open_folder = r.folder
					}
				}
				if clay.UI(row_id)(list_row(row_id, r.folder == s.folder)) {
					label(r.name, ui.theme.text, wrap = .None)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					note := r.folder == s.asked ? "Loading…" : r.live ? r.holds : live ? "Not open" : ""
					if note != "" {
						label(note, ui.theme.text_muted, SIZE_SMALL, wrap = .None)
					}
				}
			}
		}
	}
	missing := 0
	for name in outside {
		missing += matches(search, name) ? 1 : 0
	}
	if missing > 0 {
		if button("hold-outside", fmt.tprintf(s.outside ? "Hide the %d not in the movie" : "%d not in the movie", missing)) {
			s.outside = !s.outside
		}
		if s.outside || search != "" {
			muted(why, SIZE_SMALL)
			if clay.UI(clay.ID("hold-outside-list"))(hold_list_box(missing)) {
				for name in outside {
					if !matches(search, name) {
						continue
					}
					if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(px(ROW_HEIGHT))}, padding = pad(SPACE_2, 2), childAlignment = {y = .Center}}}) {
						label(name, ui.theme.text_muted, wrap = .None)
					}
				}
			}
		}
	}
	switch {
	case search != "" && found + missing == 0:
		muted("No character matches.", SIZE_SMALL)
	case s.live.message != "":
		muted(s.live.message, SIZE_SMALL)
	case live && len(rows) + len(outside) == 0:
		muted("No character with two arms in this scene.", SIZE_SMALL)
	case !live && len(rows) == 0 && s.button != .Installed:
		muted("The characters of your movie show here once Hold item is in Movie Maker.", SIZE_SMALL)
	case !live && s.button == .Installed:
		muted("Open this project in s&box to see the characters of your movie here.", SIZE_SMALL)
	}
	if open_folder != "" {
		usecases.hold_show(app.services, open_folder)
		hold_open(open_folder)
	}
}
