package main

import "core:fmt"
import "core:math"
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
	result:  hold.Result,
	models:  []usecases.Retarget_Source,
	// The item's shape.
	path:    string,
	item:    ^usecases.Weapon_Session,
	images:  []model.Image,
	use:     hold.Use_Kind,
	// The clip taken of an animation, and all it has.
	clip:    string,
	clips:   []string,
	root:    string,
	to:      string,
	carrier: string,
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
	shaping:   ^Job,
	shape:     ^Job,
	preparing: ^Job,
	// An animation opened here, an item added to it, and the result saved.
	starting:  ^Job,
	started_from: ^Job,
	adding:    ^Job,
	saving:    ^Job,
	// The item of the clip before, for the next one of the same file.
	carry:     string,
	error:     string,
	// hold.json as last read or written, and the motion's time.
	text:      string,
	stamp:     i64,
	looked:    u64,
	// Whether the motion was read with an s&box install known.
	engine:    bool,
	timer:     sdl.TimerID,
	undo:      [dynamic]string,
	redo:      [dynamic]string,
	changed:   u64,
	part:      int,
	scope:     int,
	time:      f32,
	playing:   bool,
	last_tick: u64,
	border:    int,
	closed:    [5]bool,
}

HOLD_PROJECT_SETTING :: "hold_project"
HOLD_KINDS := [5]hold.Block_Kind{.Left, .Right, .Both, .Use, .Free}
HOLD_KIND_NAMES := [hold.Block_Kind]string{.Free = "Let go", .Left = "Left hand", .Right = "Right hand", .Both = "Both hands", .Use = "Use"}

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
	s.border = -1
	hold_view_reset()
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
	hold_view_release()
	for job in ([11]^^Job{&s.opening, &s.shown, &s.fitting, &s.fitted, &s.shaping, &s.shape, &s.preparing, &s.starting, &s.started_from, &s.adding, &s.saving}) {
		job_drop(job)
	}
	s^ = {}
}

hold_busy :: proc() -> bool {
	s := &app.hold
	return jobs_busy(s.opening, s.fitting, s.shaping, s.preparing, s.starting, s.adding, s.saving) || s.playing || hold_shot_pending()
}

hold_session :: proc() -> ^usecases.Hold_Session {
	s := &app.hold
	return s.shown != nil && s.shown.ok ? &s.shown.hold.session : nil
}

hold_result :: proc() -> ^hold.Result {
	s := &app.hold
	return hold_session() != nil && s.fitted != nil && s.fitted.ok ? &s.fitted.hold.result : nil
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
		if session := hold_session(); session != nil && s.adding == nil {
			job := job_new(.Hold_Add)
			job.engine = app.engine
			job.hold.folder, job.hold.path = job_text(job, session.folder), job_text(job, path)
			s.adding = job_go(job)
		}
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

// Opens an animation file without Movie Maker, one clip of it.
hold_start :: proc(path: string, clip := "") {
	s := &app.hold
	job_drop(&s.starting)
	job := job_new(.Hold_Start)
	job.engine = app.engine
	job.hold.path, job.hold.clip = job_text(job, path), job_text(job, clip)
	job.hold.root = job_text(job, s.root)
	s.starting = job_go(job)
}

@(private = "file")
replace_text :: proc(to: ^string, text: string) {
	delete(to^, windows[.Hold].ctx.allocator)
	to^ = strings.clone(text, windows[.Hold].ctx.allocator)
}

hold_project_set :: proc(path: string) {
	s := &app.hold
	field_set(&s.project, path)
	replace_text(&s.root, usecases.hold_project(app.services, path, context.temp_allocator))
	replace_text(&s.note, "")
	if s.root == "" {
		return
	}
	gui_set(HOLD_PROJECT_SETTING, s.root)
	s.button = usecases.hold_button(app.services, s.root)
	hold_entries_read()
	folder := usecases.hold_shown(app.services, s.root, context.temp_allocator)
	if folder == "" && len(s.entries) > 0 {
		folder = s.entries[0].folder
	}
	if folder != "" {
		hold_open(folder)
	}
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
	for list in ([2]^[dynamic]string{&s.undo, &s.redo}) {
		for text in list {
			delete(text, windows[.Hold].ctx.allocator)
		}
		clear(list)
	}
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
		h.session.item = {}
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
			}
		}
	case .Hold_Start:
		source, error := usecases.retarget_open(s, h.path, allocator, engine.path, images = false)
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
		h.carrier = usecases.hold_carrier(&fitted.session, fitted.result.main)
		job.error = usecases.hold_animation_write(s, &fitted.session, &fitted.result, h.to)
	case .Hold_Prepare:
		item, error := usecases.hold_item_read(s, h.path, allocator)
		if error == "" {
			name := item.name
			item, error = usecases.hold_item_prepare(s, item.source, h.path, h.use, nil, allocator, engine.path)
			item.name = name
		}
		if error == "" && !s.files.write_file(h.path, transmute([]byte)usecases.hold_item_text(&item, allocator)) {
			error = fmt.aprintf("Cannot write %s.", h.path, allocator = allocator)
		}
		job.error = error
	}
	job.ok = job.error == ""
}

hold_fit :: proc() {
	s := &app.hold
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

// Writes a change for Movie Maker and fits again. Changes in quick
// succession, like a drag, are one step to undo.
hold_changed :: proc() {
	s := &app.hold
	session := hold_session()
	if session == nil {
		return
	}
	now := sdl.GetTicks()
	if now - s.changed > 600 {
		hold_step(&s.undo)
		for text in s.redo {
			delete(text, windows[.Hold].ctx.allocator)
		}
		clear(&s.redo)
	}
	s.changed = now
	if error := usecases.hold_document_save(app.services, session); error != "" {
		replace_text(&s.error, error)
		return
	}
	replace_text(&s.text, document_text())
	hold_fit()
}

@(private = "file")
hold_step :: proc(to: ^[dynamic]string) {
	if to.allocator.procedure == nil {
		to.allocator = windows[.Hold].ctx.allocator
	}
	append(to, strings.clone(app.hold.text, windows[.Hold].ctx.allocator))
}

hold_back :: proc(from, to: ^[dynamic]string) {
	s := &app.hold
	session := hold_session()
	if len(from) == 0 || session == nil {
		return
	}
	hold_step(to)
	text := pop(from)
	defer delete(text, windows[.Hold].ctx.allocator)
	revision := session.revision
	if text == "" {
		// Before anything was set.
		session.document = hold.DOCUMENT_DEFAULT
	} else if app.services.files.write_file(document_path(), transmute([]byte)text) {
		_ = usecases.hold_document_load(app.services, session, job_allocator(s.shown))
	}
	session.revision = revision
	_ = usecases.hold_document_save(app.services, session)
	replace_text(&s.text, document_text())
	s.changed = 0
	hold_fit()
}

@(private = "file")
hold_poll :: proc() {
	s := &app.hold
	if s.opening != nil && job_done(s.opening) {
		// What was changed on the old one meanwhile went into its own file.
		job_drop(&s.fitting)
		job_drop(&s.fitted)
		job_drop(&s.shown)
		s.again = false
		hold_forget_steps()
		s.shown, s.opening = s.opening, nil
		replace_text(&s.error, s.shown.ok ? "" : s.shown.error)
		if s.shown.ok {
			// It may have been read before the last change was written.
			_ = usecases.hold_document_load(app.services, &s.shown.hold.session, job_allocator(s.shown))
		}
		replace_text(&s.text, document_text())
		s.time = min(s.time, hold_seconds())
		if s.shown.ok && s.shown.hold.session.item_path == "" && s.carry != "" && s.started_from != nil && s.started_from.hold.folder == s.folder {
			// Another clip of the same file: with the same item.
			s.shown.hold.session.item_path = strings.clone(s.carry, job_allocator(s.shown))
			_ = usecases.hold_document_save(app.services, &s.shown.hold.session)
			replace_text(&s.text, document_text())
		}
		if s.shown.ok && s.shown.hold.session.item_path != "" {
			hold_fit()
		}
	}
	if s.fitting != nil && job_done(s.fitting) {
		if s.fitting.ok {
			job_drop(&s.fitted)
			s.fitted, s.fitting = s.fitting, nil
			replace_text(&s.error, "")
		} else {
			replace_text(&s.error, s.fitting.error)
			job_drop(&s.fitting)
		}
		if s.again {
			s.again = false
			hold_fit()
		}
	}
	if s.preparing != nil && job_done(s.preparing) {
		replace_text(&s.error, s.preparing.error)
		if s.preparing.ok {
			job_drop(&s.shape)
			hold_changed()
		}
		job_drop(&s.preparing)
	}
	if s.starting != nil && job_done(s.starting) {
		replace_text(&s.error, s.starting.error)
		if s.starting.ok {
			same := s.started_from != nil && s.started_from.hold.path == s.starting.hold.path && s.folder == s.started_from.hold.folder
			session := hold_session()
			replace_text(&s.carry, same && session != nil ? session.item_path : "")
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
		replace_text(&s.error, s.adding.error)
		if session := hold_session(); s.adding.ok && session != nil && session.folder == s.adding.hold.folder {
			session.item_path = strings.clone(s.adding.hold.path, job_allocator(s.shown))
			hold_changed()
		} else if s.adding.ok {
			replace_text(&s.error, usecases.hold_item_give(app.services, s.adding.hold.folder, s.adding.hold.path))
		}
		job_drop(&s.adding)
	}
	if s.saving != nil && job_done(s.saving) {
		replace_text(&s.error, s.saving.error)
		if s.saving.ok {
			replace_text(&s.note, fmt.tprintf("Saved %s. Put the item on the bone %s in s&box.", s.saving.hold.to, s.saving.hold.carrier))
		}
		job_drop(&s.saving)
	}
	if s.shaping != nil && job_done(s.shaping) {
		job_drop(&s.shape)
		s.shape, s.shaping = s.shaping, nil
	}
	if s.shown != nil && s.opening == nil && !s.engine && app.engine != nil {
		// The install was still being looked for: the character's model is in it.
		hold_open(s.folder)
	}
	session := hold_session()
	if session != nil && session.item_path != "" && s.shaping == nil && s.preparing == nil && (s.shape == nil || s.shape.hold.path != session.item_path) {
		job := job_new(.Hold_Shape)
		job.hold.path = job_text(job, session.item_path)
		s.shaping = job_go(job)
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
	if session == nil {
		return
	}
	if text := document_text(); text != "" && text != s.text {
		if usecases.hold_document_load(app.services, session, job_allocator(s.shown)) == "" {
			hold_step(&s.undo)
			replace_text(&s.text, text)
			s.changed = 0
			hold_fit()
		}
	}
}

// ---- what is set ------------------------------------------------------------------------------

hold_blocks :: proc() -> []hold.Block {
	session, result := hold_session(), hold_result()
	if session != nil && len(session.document.blocks) > 0 {
		return session.document.blocks
	}
	return result == nil ? nil : result.blocks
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

// The found blocks become the character's own once one of them is changed.
hold_own_blocks :: proc() -> bool {
	session, result := hold_session(), hold_result()
	if session == nil || result == nil {
		return false
	}
	if len(session.document.blocks) == 0 {
		own := make([]hold.Block, len(result.blocks), job_allocator(app.hold.shown))
		copy(own, result.blocks)
		session.document.blocks = own
	}
	return len(session.document.blocks) > 0
}

@(private = "file")
hold_blocks_set :: proc(blocks: []hold.Block) {
	session := hold_session()
	own := make([]hold.Block, len(blocks), job_allocator(app.hold.shown))
	copy(own, blocks)
	from: f32
	for &b in own {
		b.from = from
		from = b.to
	}
	session.document.blocks = own
	hold_changed()
}

hold_set_kind :: proc(kind: hold.Block_Kind) {
	if !hold_own_blocks() {
		return
	}
	b := &hold_session().document.blocks[hold_block_at(app.hold.time)]
	if b.kind != kind {
		b.kind, b.sure = kind, 1
		hold_changed()
	}
}

@(private = "file")
hold_split :: proc() {
	s := &app.hold
	if !hold_own_blocks() {
		return
	}
	blocks := hold_session().document.blocks
	i := hold_block_at(s.time)
	if s.time - blocks[i].from < .05 || blocks[i].to - s.time < .05 {
		return
	}
	next := make([dynamic]hold.Block, context.temp_allocator)
	append(&next, ..blocks[:i + 1])
	next[i].to = s.time
	append(&next, ..blocks[i:])
	hold_blocks_set(next[:])
}

@(private = "file")
hold_remove :: proc() {
	if !hold_own_blocks() {
		return
	}
	blocks := hold_session().document.blocks
	if len(blocks) < 2 {
		return
	}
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

@(private = "file")
hold_moment_at :: proc(time: f32) -> int {
	session := hold_session()
	best, near := -1, max(f32)
	if session != nil {
		for m, i in session.document.moments {
			if d := abs(m.at - time); d < m.width / 2 && d < near {
				best, near = i, d
			}
		}
	}
	return best
}

// The adjustment the fields show; with make it is there to be changed.
hold_adjust :: proc(make_it := false) -> ^hold.Adjust {
	@(static) none: hold.Adjust
	none = {}
	s := &app.hold
	session := hold_session()
	if session == nil {
		return &none
	}
	d := &session.document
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

@(private = "file")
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
		case hold_session() == nil || !usecases.hold_from_file(hold_session()):
			hold_start(ui.dropped)
		case:
			hold_dialog_answer(.Hold_Model, ui.dropped)
		}
		clear(&ui.drops)
		ui.dropped = ""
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
}

@(private = "file")
hold_header :: proc() {
	s := &app.hold
	session := hold_session()
	switch {
	case s.opening != nil:
		work_status("Reading the motion…")
	case s.preparing != nil || s.adding != nil:
		work_status("Finding the hand places…")
	case s.starting != nil:
		work_status("Reading the animation…")
	case s.saving != nil:
		work_status("Saving…")
	case job_slow(s.fitting, 300):
		work_status("Working…")
	case s.error != "":
		work_status(s.error, level = .Error)
	case hold_result() != nil:
		marks := len(hold_result().marks)
		work_status(marks == 0 ? "" : marks == 1 ? "One place is worth a look, marked yellow." : fmt.tprintf("%d places are worth a look, marked yellow.", marks))
	}
	title := session == nil ? "" : session.title
	if session != nil && session.item_path != "" {
		title = fmt.tprintf("%s holds %s", session.title, strings.trim_suffix(filepath.base(session.item_path), usecases.HOLD_ITEM_EXTENSION))
	}
	if workbar(title) {
		if button("hold-animation", "Open animation…") {
			dialog_open_file(.Hold_Animation)
		}
		if button("hold-model", "Item…", enabled = session != nil && usecases.hold_from_file(session)) {
			dialog_open_file(.Hold_Model)
		}
		if button("hold-save", "Save animation…", enabled = hold_result() != nil) {
			dialog_open_folder(.Hold_Save, s.root)
		}
		if button("hold-undo", "Undo", enabled = len(s.undo) > 0) {
			hold_back(&s.undo, &s.redo)
		}
		if button("hold-redo", "Redo", enabled = len(s.redo) > 0) {
			hold_back(&s.redo, &s.undo)
		}
	}
}

@(private = "file")
hold_panel :: proc() {
	s := &app.hold
	t := ui.theme
	id := clay.ID("hold-panel")
	if clay.UI(id)({
		layout = {sizing = {fixed(312), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.window_border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if disclosure("hold-project-fold", "Project", &s.closed[0]) {
			hold_project_panel()
		}
		if hold_session() == nil {
			return
		}
		if disclosure("hold-block-fold", "This hold", &s.closed[1]) {
			hold_block_panel()
		}
		if disclosure("hold-adjust-fold", "Adjust", &s.closed[2]) {
			hold_adjust_panel()
		}
		if disclosure("hold-feel-fold", "Feel", &s.closed[3]) {
			d := &hold_session().document
			changed := hold_front_hand(d)
			changed |= scrub("hold-calm", "Calm", &d.calm, .01, 0, 1)
			changed |= scrub("hold-weight", "Weight", &d.weight, .01, 0, 1)
			changed |= scrub("hold-head", "Head", &d.head, .01, 0, 1)
			if changed {
				hold_changed()
			}
		}
		if disclosure("hold-item-fold", "Item", &s.closed[4]) {
			hold_item_panel()
		}
	}
}

// The hand out on a barrel or a handle, whichever it is.
@(private = "file")
hold_front_hand :: proc(d: ^hold.Document) -> bool {
	result := hold_result()
	if result == nil {
		return false
	}
	item := &app.hold.fitted.hold.session.item.held[hold_session().character]
	return item.has[.Support] && !item.heavy && scrub("hold-front", "Front hand (in)", &d.front, .05, -12, 12)
}

@(private = "file")
hold_project_panel :: proc() {
	s := &app.hold
	if field("hold-project", &s.project, "Project folder", path = true) {
		hold_project_set(strings.clone(field_text(&s.project), context.temp_allocator))
	}
	if button("hold-browse", "Browse…") {
		dialog_open_folder(.Hold_Project, s.root)
	}
	if job := s.started_from; job != nil && len(job.hold.clips) > 1 && s.folder == job.hold.folder {
		section_label("Clips")
		for name, i in job.hold.clips {
			row_id := clay.ID("hold-clip", u32(i))
			if clicked(row_id) && name != job.hold.clip && s.starting == nil {
				hold_start(job.hold.path, name)
			}
			if clay.UI(row_id)(list_row(row_id, name == job.hold.clip)) {
				label(name, ui.theme.text, wrap = .None)
			}
		}
	}
	if s.root == "" {
		muted("Choose your s&box project, or work on an animation file: open it, then choose the item.", SIZE_SMALL)
		if s.note != "" {
			muted(s.note, SIZE_SMALL)
		}
		return
	}
	switch s.button {
	case .Installed:
		label("Hold item is in this project's Movie Maker.", ui.theme.success, SIZE_SMALL)
		if button("hold-uninstall", "Remove from Movie Maker") {
			error := usecases.hold_button_remove(app.services, s.root)
			s.button = usecases.hold_button(app.services, s.root)
			replace_text(&s.note, error != "" ? error : "Removed. Your holds are kept.")
		}
	case .Missing, .Old:
		if button("hold-install", s.button == .Old ? "Update in Movie Maker" : "Add to Movie Maker", .Primary) {
			error := usecases.hold_button_install(app.services, s.root)
			s.button = usecases.hold_button(app.services, s.root)
			replace_text(&s.note, error != "" ? error : "Restart s&box if the project is open.")
		}
	}
	if s.note != "" {
		muted(s.note, SIZE_SMALL)
	}
	hold_characters_panel()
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
		replace_text(&s.live_text, text)
		usecases.hold_live_delete(&s.live, allocator)
		s.live = usecases.hold_live_parse(s.root, text, allocator)
		ui.again = true
	}
	switch {
	case s.asked == "":
	case s.live.request == s.request:
		replace_text(&s.asked, "")
		ui.again = true
	case now - s.asked_at > 15000:
		usecases.hold_ask_back(app.services, s.root)
		replace_text(&s.asked, "")
		replace_text(&s.error, "s&box did not answer. Look whether it is busy or closed.")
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
	replace_text(&s.request, request)
	replace_text(&s.error, "")
	if !ok {
		replace_text(&s.error, "Cannot write into the project folder.")
		return
	}
	replace_text(&s.asked, folder)
	s.asked_at = sdl.GetTicks()
}

// A list longer than this scrolls and can be searched.
@(private = "file")
HOLD_LIST_ROWS :: 8

// As high as its rows; a longer one shows half a row, so it is seen to scroll.
@(private = "file")
hold_list_box :: proc(rows: int) -> clay.ElementDeclaration {
	height := rows > HOLD_LIST_ROWS ? HOLD_LIST_ROWS + .5 : f32(rows)
	return {layout = {sizing = {grow(), clay.SizingFixed(px(height * ROW_HEIGHT))}, layoutDirection = .TopToBottom}, clip = {vertical = true, childOffset = clay.GetScrollOffset()}}
}

// The characters of the movie in s&box, then the ones that are only here.
@(private = "file")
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
	case !live && s.button == .Installed:
		muted("Open this project in s&box to see the characters of your movie here.", SIZE_SMALL)
	}
	if open_folder != "" {
		usecases.hold_show(app.services, open_folder)
		hold_open(open_folder)
	}
}

@(private = "file")
hold_block_panel :: proc() {
	s := &app.hold
	blocks := hold_blocks()
	if len(blocks) == 0 {
		return
	}
	i := hold_block_at(s.time)
	chosen := 0
	names: [5]string
	for kind, k in HOLD_KINDS {
		names[k] = HOLD_KIND_NAMES[kind]
		if kind == blocks[i].kind {
			chosen = k
		}
	}
	was := chosen
	choice_grid("hold-kind", names[:], &chosen, 3)
	if chosen != was {
		hold_set_kind(HOLD_KINDS[chosen])
		return
	}
	ease := blocks[i].ease
	if scrub("hold-ease", "Change over (s)", &ease, .01, 0, 1.5) && hold_own_blocks() {
		hold_session().document.blocks[i].ease = ease
		hold_changed()
	}
	if row() {
		if button("hold-split", "Split here") {
			hold_split()
		}
		if button("hold-remove", "Remove", enabled = len(blocks) > 1) {
			hold_remove()
		}
		if button("hold-find", "Find again", enabled = len(hold_session().document.blocks) > 0) {
			hold_session().document.blocks = nil
			hold_changed()
		}
	}
}

@(private = "file")
hold_adjust_panel :: proc() {
	s := &app.hold
	_ = segmented("hold-part", {"Item", "Left hand", "Right hand"}, &s.part)
	_ = segmented("hold-scope", {"Always", "This hold", "This moment"}, &s.scope)
	now := hold_adjust()^
	move, turn := hold_move_turn(&now)
	changed := false
	for name, k in ([3]string{"Forward (in)", "Left (in)", "Up (in)"}) {
		changed |= scrub("hold-move", name, &move[k], .05, -20, 20, u32(k))
	}
	for name, k in ([3]string{"Roll (°)", "Pitch (°)", "Yaw (°)"}) {
		changed |= scrub("hold-turn", name, &turn[k], .5, -180, 180, u32(k))
	}
	if Hold_Part(s.part) != .Item {
		side := hold_side()
		changed |= scrub("hold-close", "Fingers", &now.hands[side].close, .01, -1, 1)
		changed |= scrub("hold-elbow", "Elbow (°)", &now.elbows[side], .5, -90, 90)
	}
	if button("hold-reset", "Reset", enabled = now != {}) {
		now, changed = {}, true
	}
	if changed {
		hold_adjust(true)^ = now
		hold_changed()
	}
}

@(private = "file")
hold_item_panel :: proc() {
	s := &app.hold
	session, result := hold_session(), hold_result()
	if session.item_path == "" || result == nil {
		muted(usecases.hold_from_file(session) ? "Click Item… to choose a model." : "In Movie Maker, select the item in the scene and press Use selected.", SIZE_SMALL)
		return
	}
	main := result.main == .Left ? 1 : 2
	if session.document.main == nil {
		main = 0
	}
	section_label("Main hand")
	if segmented("hold-main", {"Found", "Left", "Right"}, &main) {
		session.document.main = main == 0 ? nil : main == 1 ? hold.Side.Left : hold.Side.Right
		hold_changed()
	}
	section_label("Used at")
	item := &s.fitted.hold.session.item.held[session.character]
	use := int(item.use)
	names := [hold.Use_Kind]string{.None = "Nowhere", .Shoulder = "Shoulder", .Eyes = "Eyes", .Mouth = "Mouth", .Ear = "Ear", .Chest = "Chest"}
	list: [len(hold.Use_Kind)]string
	for name, k in names {
		list[int(k)] = name
	}
	choice_grid("hold-use", list[:], &use, 3)
	if use != int(item.use) && s.preparing == nil {
		job := job_new(.Hold_Prepare)
		job.engine = app.engine
		job.hold.path = job_text(job, session.item_path)
		job.hold.use = hold.Use_Kind(use)
		s.preparing = job_go(job)
	}
}

// The holds over time: click to go there, drag a border to move it.
@(private = "file")
hold_strip :: proc() {
	s := &app.hold
	t := ui.theme
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = t.surface,
		border = {color = t.window_border, width = {top = 1}},
	}) {
		length := hold_seconds()
		if button("hold-play", s.playing ? "Pause" : "Play", enabled = length > 0) || length > 0 && ui.focus != clay.ID("hold-play").id && !ui.text_input && key_pressed(sdl.K_SPACE) {
			s.playing = !s.playing
			ui.again = true
		}
		id := clay.ID("hold-strip")
		focused := focusable(id)
		box := clay.GetElementData(id).boundingBox
		if clay.UI(id)({
			layout = {sizing = {grow(), fixed(58)}},
			backgroundColor = t.field,
			border = list_frame(focused),
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			clip = {horizontal = true, vertical = true},
		}) {
			side := px(8)
			width := box.width - 2 * side
			if width <= 0 {
				ui.again = true
				return
			}
			blocks := hold_blocks()
			if length <= 0 {
				return
			}
			pps := width / length
			at := clamp((ui.pointer.x - box.x - side) / pps, 0, length)
			near := -1
			if hovered(id) {
				for i in 0 ..< len(blocks) - 1 {
					if abs(ui.pointer.x - box.x - side - blocks[i].to * pps) < px(6) {
						near = i
					}
				}
			}
			if ui.pressed && hovered(id) {
				focus_on(id)
				ui.scrubbing = id.id
				s.border, s.playing = near, false
			}
			if ui.scrubbing == id.id && ui.down {
				if s.border < 0 {
					s.time = at
				} else if hold_own_blocks() {
					own := hold_session().document.blocks
					low, high := own[s.border].from + .05, own[s.border + 1].to - .05
					if to := clamp(at, low, max(low, high)); to != own[s.border].to {
						own[s.border].to, own[s.border + 1].from = to, to
						hold_changed()
						blocks = own
					}
				}
			} else {
				s.border = -1
			}
			top, tall := px(6), px(28)
			for b, i in blocks {
				x := side + b.from * pps
				w := (min(b.to, length) - b.from) * pps
				here := i == hold_block_at(s.time)
				color := hold_color(b.kind)
				color.a = here ? 210 : 120
				bar(x, top, max(w - 1, 1), tall, color, 51)
				if w > text_width(HOLD_KIND_NAMES[b.kind], .Regular, pxu(SIZE_SMALL)) + px(10) {
					tag(x + px(5), top + (tall - px(SIZE_SMALL) * 1.3) / 2, HOLD_KIND_NAMES[b.kind], t.text, 52)
				}
			}
			if near >= 0 || s.border >= 0 {
				bar(side + blocks[max(near, s.border)].to * pps - px(1.5), top - px(2), px(3), tall + px(4), t.focus, 53)
			}
			if result := hold_result(); result != nil {
				for m in result.marks {
					bar(side + m.from * pps, top + tall + px(5), max((m.to - m.from) * pps, px(3)), px(4), t.warning, 52)
				}
			}
			for m in hold_session().document.moments {
				bar(side + m.at * pps - px(3), top + tall + px(4), px(6), px(6), t.text, 53)
			}
			bar(side + s.time * pps - px(1), 0, px(2), box.height, t.active, 54)
			if hovered(id) {
				if result := hold_result(); result != nil {
					for m in result.marks {
						if at >= m.from - .05 && at <= m.to + .05 {
							side_name := m.side == .Left ? "left" : "right"
							switch m.kind {
							case .Reach:
								tooltip(fmt.tprintf("The %s hand does not reach the item here.", side_name), .Regular)
							case .Jerk:
								tooltip("The item moves in a jerk here.", .Regular)
							case .Wrist:
								tooltip(fmt.tprintf("The %s wrist bends far here.", side_name), .Regular)
							case .Unsure:
								tooltip("Not sure what the hands do here.", .Regular)
							}
							break
						}
					}
				}
			}
		}
		label(fmt.tprintf("%.2f s", s.time), t.text_muted, SIZE_SMALL, .Mono, .None)
	}
	if !ui.down {
		ui.scrubbing = 0
	}
}

hold_color :: proc(kind: hold.Block_Kind) -> clay.Color {
	t := ui.theme
	switch kind {
	case .Left:
		return HOLD_LEFT
	case .Right:
		return HOLD_RIGHT
	case .Both:
		return t.success
	case .Use:
		return t.error
	case .Free:
	}
	return t.disabled
}

// Each hand's own colour, here and in the view.
HOLD_LEFT :: clay.Color{0x4D, 0x9D, 0xF0, 255}
HOLD_RIGHT :: clay.Color{0xE0, 0x6C, 0xC0, 255}

@(private = "file")
_ :: math.PI
