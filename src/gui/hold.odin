package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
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
	// What is done with it, and whether the other way round.
	what:    hold.What,
	round:   bool,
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
	Fine,
	Hold,
	Adjust,
	Moves,
	More,
}

Hold_State :: struct {
	started:   bool,
	using link: Movie_Link,
	entries:   []usecases.Hold_Entry,
	folder:    string,
	// When the character of the project was shown last, as it was when an
	// animation from a file stayed open: only a later one takes its place.
	passed:    i64,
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
	undo:      [dynamic]Hold_Step,
	redo:      [dynamic]Hold_Step,
	changed:   u64,
	// The item the hands were just kept for, and until when that is said.
	kept:      int,
	kept_till: u64,
	// What is shown was put into the movie; what was set when that was asked.
	applied:   bool,
	applied_of: string,
	// s&box works on the character: it was asked to, or its change waits in Movie
	// Maker. Applied or cancelled, s&box is done with it.
	there:     bool,
	waited:    bool,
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
	// Plays only what was just chosen to be done, over and over; asked until
	// the fit says when that is.
	loop:      [2]f32,
	loop_asked: bool,
	last_tick: u64,
	closed:    [Hold_Section]bool,
	// The folder the animation is saved in, and whether it was typed.
	save:      Field,
	save_own:  bool,
	saved:     bool,
	saved_to:  string,
	clip_list: List,
	// The choice of an item is open.
	picks:     bool,
}

HOLD_KINDS := [5]hold.Block_Kind{.Left, .Right, .Both, .Use, .Free}
HOLD_KIND_NAMES := [hold.Block_Kind]string{.Free = "Let go", .Left = "Left hand", .Right = "Right hand", .Both = "Both hands", .Use = "Use"}
HOLD_REST_NAMES := [hold.Rest]string{.Fall = "Falls", .Stay = "Stays", .Back = "Put back", .Hip = "On the hip", .Shoulders = "On the back"}

hold_open_window :: proc() {
	s := &app.hold
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Hold, "toolgun · Movie Maker", size, {860, 560}) {
		return
	}
	if s.started {
		return
	}
	context.allocator = windows[.Hold].ctx.allocator
	s.started = true
	s.closed = {.Fine = true, .Hold = true, .Adjust = true, .Moves = true, .More = true, .Project = false, .Character = false}
	hold_view_reset()
	hold_strip_open()
	movie_open(&s.link, .Hold)
	hold_project_set(movie_project_known())
}

hold_window_closed :: proc() {
	s := &app.hold
	movie_close(&s.link)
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
	app.hold.playing, app.hold.time, app.hold.loop = false, clamp(time, 0, hold_seconds()), {}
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
		field_set(&s.save, path)
		s.save_own = true
	}
	windows[.Hold].again = true
}

// Saves the animation with the item in its hands into the chosen folder.
hold_save :: proc() {
	s := &app.hold
	folder := strings.trim_space(field_text(&s.save))
	if hold_session() == nil || hold_result() == nil || s.saving != nil || folder == "" {
		return
	}
	job := job_new(.Hold_Save)
	job.hold.folder = job_text(job, folder)
	// The motion and its names are the shown one's.
	s.saving = job_go_reading(job, s.fitted, s.shown)
}

// Where the animation goes unless another place is given: the animations of the
// open project, or beside the file it came from.
hold_save_default :: proc() {
	s := &app.hold
	if s.save_own {
		return
	}
	folder := ""
	if s.root != "" {
		folder = filepath.join({s.root, "Assets", "animations"}, context.temp_allocator) or_else ""
	} else if s.started_from != nil {
		folder = filepath.dir(s.started_from.hold.path)
	}
	if folder != field_text(&s.save) {
		field_set(&s.save, folder)
	}
}

// One of the tiles: what they do with the item. Its grip, its place and its way
// round are made for that, and the motion says when.
hold_take_up :: proc(what: hold.What, round := false) {
	s := &app.hold
	if s.preparing != nil || hold_session() == nil {
		return
	}
	which := hold_which()
	job := job_new(.Hold_Prepare)
	job.engine = app.engine
	job.hold.which, job.hold.what, job.hold.round = which, what, round
	job.hold.folder, job.hold.path = job_text(job, hold_session().folder), job_text(job, hold_item_of(which).path)
	s.preparing = job_go_reading(job, s.shown)
}

// Asks for the model of one of the two items.
hold_pick_item :: proc(which: int) {
	app.hold.picking = which
	app.hold.picks = true
}

@(private = "file")
HOLD_USED :: "hold_items_used"

// The items taken last, the newest first.
hold_items_used :: proc() -> []string {
	return strings.split_lines(gui_setting(HOLD_USED), context.temp_allocator)
}

@(private = "file")
hold_item_remember :: proc(path: string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, path)
	kept := 1
	for used in hold_items_used() {
		if used != "" && used != path && kept < 5 {
			strings.write_string(&b, "\n")
			strings.write_string(&b, used)
			kept += 1
		}
	}
	gui_set(HOLD_USED, strings.to_string(b))
}

hold_use_model :: proc(path: string, which: int) {
	s := &app.hold
	session := hold_session()
	if session == nil || s.adding != nil {
		return
	}
	s.picks = false
	hold_item_remember(path)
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

hold_put_text :: proc(to: ^string, text: string, window := Window.Hold) {
	delete(to^, windows[window].ctx.allocator)
	to^ = strings.clone(text, windows[window].ctx.allocator)
}

hold_project_set :: proc(path: string) {
	s := &app.hold
	s.closed[.Project] = false
	if !movie_project_set(&s.link, path) {
		return
	}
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
	s.applied = false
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
		if h.what != .None {
			_, job.error = usecases.hold_item_take_up(s, h.path, h.what, h.round, allocator, engine.path)
			break
		}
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
	// What was saved or put into the movie is not this any more.
	s.applied, s.saved = false, false
	hold_put_text(&s.note, "")
	if error := usecases.hold_document_save(app.services, session); error != "" {
		hold_put_text(&s.error, error)
		return
	}
	hold_put_text(&s.text, document_text())
	hold_show_again()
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
	s.applied = false
	hold_show_again()
	hold_fit()
}

// Plays the piece in which it is used, with a little before and after.
@(private = "file")
hold_loop_use :: proc() {
	s := &app.hold
	s.loop_asked, s.loop = false, {}
	length := hold_seconds()
	for b in hold_blocks() {
		if b.kind == .Use {
			s.loop = {max(b.from - 1, 0), min(b.to + .8, length)}
			s.time = s.loop[0]
			break
		}
	}
	s.playing = shot.path == ""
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
			if s.loop_asked && !s.again {
				hold_loop_use()
			}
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
			if h.what != .None {
				usecases.hold_document_renew(hold_item_of(h.which).document)
				s.loop_asked, s.move = true, {}
			}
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
				if session.document.main == nil && session.other.item_path == "" && hold_item_of(0).result != nil {
					// The first stays in the hand it is in.
					session.document.main = usecases.hold_main_said(&session.document).? or_else hold_item_of(0).result.main
				}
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
		s.saved = s.saving.ok
		if s.saving.ok {
			on := s.saving.hold.carrier
			hold_put_text(&s.note, on[1] == "" ? fmt.tprintf("In s&box, put the item on the bone %s.", on[0]) : fmt.tprintf("In s&box, put the items on the bones %s and %s.", on[0], on[1]))
		}
		hold_put_text(&s.saved_to, s.saving.hold.to)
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
	if directory, changed := movie_project_follow(&s.link, hold_busy()); changed {
		if session != nil && usecases.hold_from_file(session) {
			// An animation from a file stays open: only what it is for changes.
			_ = movie_project_set(&s.link, directory)
			s.passed = usecases.hold_shown_at(app.services, s.root)
			hold_entries_read()
		} else {
			hold_project_set(directory)
		}
	}
	now := sdl.GetTicks()
	if s.root == "" || now - s.looked < 250 {
		return
	}
	s.looked = now
	switch movie_look(&s.link, 15000) {
	case .Silent:
		hold_put_text(&s.error, "s&box did not answer. Look whether it is busy or closed.")
		// The next change asks again.
		s.there = false
	case .Switched:
		if session != nil && usecases.hold_from_file(session) {
			break
		}
		// The first one that holds something, else the first.
		folder := ""
		for c in s.live.characters {
			if c.folder != "" && (folder == "" || c.holds != "") {
				folder = c.folder
				if c.holds != "" {
					break
				}
			}
		}
		if folder != "" {
			hold_ask(folder)
		}
	case .Applied:
		hold_put_text(&s.error, s.answer)
		if s.answer == "" {
			s.there = false
			if s.applied = s.applied_of == s.text; !s.applied {
				// Changed while it was put in.
				hold_show_again()
			}
		}
	case .Answered:
		s.there = s.answer == ""
	case .None, .Added:
	}
	if s.live_text != "" {
		s.there = s.live.pending || s.there && !s.waited
		s.waited = s.live.pending
	}
	// What Movie Maker did meanwhile: another character, another motion,
	// something set there.
	if folder := usecases.hold_shown(app.services, s.root, context.temp_allocator); folder != "" && folder != s.folder && s.opening == nil && (s.passed == 0 || usecases.hold_shown_at(app.services, s.root) != s.passed) {
		s.passed = 0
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
		c := hold_chosen()
		side: hold.Side = (kind == .Left) == (c.which == 0) ? .Left : .Right
		session := hold_session()
		if side != usecases.hold_main(session) {
			_ = usecases.hold_main_set(session, side)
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
		if s.loop[1] > 0 && s.time >= s.loop[1] {
			s.time = s.loop[0]
		} else if s.time >= hold_seconds() {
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
		case act(.Undo):
			hold_back(&s.undo, &s.redo)
		case act(.Redo):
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
				if hold_session() != nil {
					hold_strip()
				}
			}
			hold_panel()
		}
	}
	hold_strip_menu()
}

// Loads a character from the movie that is open in s&box.
@(private = "file")
hold_ask :: proc(folder: string) {
	s := &app.hold
	s.there, s.waited = true, false
	hold_put_text(&s.error, movie_ask(&s.link, folder) ? "" : "Cannot write into the project folder.")
}

// Once its change is applied or cancelled s&box is done with a character: the
// next change has it show that one again.
@(private = "file")
hold_show_again :: proc() {
	s := &app.hold
	if s.there || s.asked != "" || s.applying || usecases.hold_from_file(hold_session()) {
		return
	}
	for c in s.live.characters {
		if domain.same_path(c.folder, s.folder) {
			hold_ask(s.folder)
			return
		}
	}
}

hold_apply :: proc() {
	s := &app.hold
	hold_put_text(&s.applied_of, s.text)
	hold_put_text(&s.error, movie_apply(&s.link, s.folder) ? "" : "Cannot write into the project folder.")
}

// The characters of the movie in s&box, then the ones that are only here.
hold_characters_panel :: proc() {
	s := &app.hold
	movie_picker(&s.link)
	folder, in_movie := movie_characters_panel(&s.link, s.entries, s.folder, "Loading…")
	if in_movie {
		hold_ask(folder)
	} else if folder != "" {
		usecases.hold_show(app.services, folder)
		hold_open(folder)
	}
}
