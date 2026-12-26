package main

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../adapters"
import "../domain"
import "../domain/motion"
import "../jsondoc"
import "../usecases"
import clay "../vendor/clay"

// The MotionBricks editor's window: the motion of the object selected in the
// s&box scene, in 3D with a figure at every pose, and the poses on a timeline.
// The document, its checks and its undo history belong to MotionBricks' session
// in the editor; the window shows them and asks for changes, so what is not
// saved outlives it.

Motion_Connection :: enum {
	None,
	Connecting,
	Connected,
}

Motion_State :: struct {
	started:    bool,
	page:       Motion_Page,
	hits:       Motion_Hits,
	items:      Motion_Items,
	worker:     ^Motion_Worker,
	// Reads files, which can take long, while the other talks to the editor.
	reader:     ^Motion_Worker,
	connection: Motion_Connection,
	// Why there is no connection.
	problem:    string,
	// The project has MotionBricks; unknown until the editor has said so.
	installed:  Maybe(bool),
	// The object selected in the scene.
	object:     string,
	object_name: string,
	// Its motion, once it has one: the session and what it holds.
	session:    string,
	revision:   int,
	document:   motion.Document,
	arena:      virtual.Arena,
	path:       string,
	read_only:  bool,
	// A copy of another motion, without a file until it is saved.
	copied:     bool,
	dirty:      bool,
	problems:   []string,
	undo, redo: string,
	// The object has no motion yet, by MotionBricks' own words.
	none:       string,
	// Motions started here that their object does not use yet, by object: the
	// object says nothing about them. They are in the settings too, so that
	// one not saved is found again by the next window.
	kept:       map[string]Motion_Kept,
	// The project the connected editor has open.
	project:    string,
	// A step back or forth waits for a change on its way: its tool.
	stepping:   string,
	// Whether to throw away what is not saved is being asked.
	discarding: bool,
	// An object the scene does not have any more, though it is selected.
	gone:       string,
	characters_at: u64,
	// Other objects of the scene with the same motion: a change is theirs too.
	users:      []string,
	users_arena: virtual.Arena,
	sharing:    Motion_Sharing,
	// Spots on the object that are off its surface, for the revision and scene
	// they were looked for in; those of a copy just made are moved onto it.
	off:        []motion.Moved,
	off_arena:  virtual.Arena,
	off_of:     int,
	off_scene:  string,
	fitting:    bool,
	// The object has a motion, and another is chosen for it.
	swapping:   bool,
	// The motions the project has, under its Assets.
	motions:    []string,
	motions_arena: virtual.Arena,
	node:       int,
	// A clip is being chosen to play as it is, not for a pose.
	recording:  bool,
	// A clip taken before its length was known: it is used once the list of
	// clips has it.
	awaited:    string,
	// The first mark of a new recording, until its figure is in front of the
	// object, and how many were made: each is one step to undo.
	settling:   int,
	recordings: int,
	// A file with several clips, and their names, while one is chosen.
	several:    string,
	several_names: []string,
	several_arena: virtual.Arena,
	// Who plays the motion: a character in the scene, or one of s&box's models.
	characters: []Motion_Character,
	characters_arena: virtual.Arena,
	character:  int,
	// The name typed for a new order of poses, while one is made.
	naming:     bool,
	order_name: Field,
	// The part of the body whose contact point the next click in the scene
	// places, for the pose placing_pose. The points before it say which is new.
	placing:    Maybe(motion.Part),
	placing_pose: int,
	// The editor has said it waits for the click.
	placing_armed: bool,
	points:     [dynamic]int,
	// The figure's hands, feet and hips can be dragged in the scene: which one
	// is chosen there, and how far those of the shown pose stay from where they
	// were dragged, in centimetres.
	movable:    bool,
	part:       Maybe(motion.Part),
	short:      [motion.Part]f32,
	sequence:   int,
	name:       Field,
	// The project's clips, under its Assets, and what narrows their list. The
	// list shows while a clip is chosen for the pose.
	clips:      []motion.Clip,
	clips_arena: virtual.Arena,
	choosing:   bool,
	search:     Field,
	// The preview in the scene: what MotionBricks says it does.
	playing:    string,
	play_time:  f32,
	play_error: string,
	misses:     [dynamic]string,
	// There was an install and a project to connect with the last time.
	ready:      bool,
	// The project has MotionBricks but not the model that makes the motion.
	no_model:   bool,
	status_at:  u64,
	// What the last ask failed with.
	error:      string,
	message:    string,
	// Saving was asked for while a change was on its way: it comes after it.
	saving:     bool,
	// When the window was told to close while something was on its way, or 0.
	closing:    u64,
	// Asks on their way, by kind, and edits that wait for the one before.
	waiting:    [Motion_Ask_Kind]int,
	pending:    [dynamic]^Motion_Ask,
	polled:     u64,
	// When connecting was last tried: it is tried again by itself.
	tried:      u64,
	closed:     struct {
		place, held, touch, moved: bool,
	},
	view:       Motion_View,
	timeline:   Motion_Timeline,
	who_menu:   Choice_Menu,
	who_open:   bool,
	// A model just chosen from a file, until the list of characters has it.
	wanted:     string,
	// Downloads the motion model on a connection of its own: it takes minutes,
	// and the editor answers one thing after another.
	installer:  ^Motion_Worker,
	installing: bool,
}

// Whether a change to the motion is another object's too. Until that is known
// it is not taken for the object's own.
Motion_Sharing :: enum {
	Looking,
	Unknown,
	Shared,
	Own,
}

Motion_Kept :: struct {
	session:  string,
	// The file it is for, "" for a copy without one.
	document: string,
}

Motion_Character :: struct {
	name: string,
	// A character in the scene by its id, or a model.
	id:    string,
	model: string,
}

@(private = "file", rodata)
STOCK_CHARACTERS := [2]Motion_Character {
	{name = "Citizen", model = "models/citizen/citizen.vmdl"},
	{name = "Human", model = "models/citizen_human/human.vmdl"},
}

// Motions not given to their object yet, by project: the object, the session
// and the file of each.
@(private = "file")
KEPT_SETTING :: "motion.kept."
@(private = "file")
CHARACTERS_MS :: 3000
// Models chosen before, by project, each a path in the game.
@(private = "file")
MODELS_SETTING :: "motion.models."
@(private = "file")
MODEL_SETTING :: "motion.model."

motion_clips := [2]sdl.DialogFileFilter {
	{name = "Motion (FBX, BVH, glTF, GLB, VRM, MMD, .clip.json)", pattern = "fbx;bvh;gltf;glb;vrm;vmd;json;vmdl"},
	{name = "All files", pattern = "*"},
}

@(private = "file")
RECORDING :: -1
@(private = "file")
HIT :: -2
@(private = "file")
POLL_MS :: 100
@(private = "file")
RETRY_MS :: 2000
// How often the scene around the object is looked at for changes.
@(private = "file")
SCENE_MS :: 1500

CLOSE_WAIT_MS :: 3000

// Why the tool cannot be opened now, or "".
motion_blocked :: proc() -> string {
	if shot.path != "" || app.motion_editor {
		return ""
	}
	return "Open a project in the s&box editor first."
}

// Looks for a running s&box editor, at most every other second while the main
// window draws.
motion_look :: proc() {
	now := sdl.GetTicks()
	if app.motion_looked != 0 && now - app.motion_looked < 2000 {
		return
	}
	app.motion_looked = max(now, 1)
	app.motion_editor = usecases.editor_running(adapters.os_services())
}

motion_open_window :: proc() {
	s := &app.motion
	size := [2]i32{1200, 780}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Motion, "toolgun · MotionBricks", size, {760, 520}) || s.started {
		return
	}
	s.started = true
	s.worker, s.reader = motion_worker_start(), motion_worker_start()
	_ = virtual.arena_init_growing(&s.arena)
	_ = virtual.arena_init_growing(&s.clips_arena)
	_ = virtual.arena_init_growing(&s.motions_arena)
	_ = virtual.arena_init_growing(&s.several_arena)
	_ = virtual.arena_init_growing(&s.characters_arena)
	_ = virtual.arena_init_growing(&s.users_arena)
	_ = virtual.arena_init_growing(&s.off_arena)
	s.characters = STOCK_CHARACTERS[:]
	motion_view_open(&s.view)
	motion_connect()
}

motion_window_closed :: proc() {
	s := &app.motion
	if s.worker != nil {
		motion_leave()
		motion_hits_leave()
		motion_worker_stop(s.worker)
		motion_worker_stop(s.reader)
	}
	if s.installer != nil {
		motion_worker_stop(s.installer)
	}
	motion_forget()
	motion_view_close(&s.view)
	motion_hits_closed()
	motion_items_closed()
	for ask in s.pending {
		motion_ask_free(ask)
	}
	delete(s.pending)
	delete(s.points)
	motion_kept_clear()
	motion_keep(&s.project, "")
	motion_keep(&s.gone, "")
	virtual.arena_destroy(&s.motions_arena)
	motion_misses_clear()
	delete(s.misses)
	virtual.arena_destroy(&s.clips_arena)
	virtual.arena_destroy(&s.several_arena)
	virtual.arena_destroy(&s.characters_arena)
	virtual.arena_destroy(&s.users_arena)
	virtual.arena_destroy(&s.off_arena)
	motion_keep(&s.off_scene, "")
	virtual.arena_destroy(&s.arena)
	s^ = {}
}

// The window follows the editor while it is open.
motion_busy :: proc() -> bool {
	return app.motion.started
}

// The project the window works in: once connected, that of the editor, though
// another may be shown in Toolgun by now.
motion_project :: proc() -> string {
	return app.motion.project != "" ? app.motion.project : motion_project_shown()
}

@(private = "file")
motion_project_shown :: proc() -> string {
	if shown := app.project.shown; shown != nil {
		return shown.project.project.directory
	}
	return ""
}

// Another project is shown in Toolgun: the window goes on with that one.
@(private = "file")
motion_project_follow :: proc() {
	s := &app.motion
	shown := motion_project_shown()
	if s.connection != .Connected || shown == "" || shown == s.project || motion_unsettled() {
		return
	}
	// An answer still on its way would be taken for the other project's.
	for waiting in s.waiting {
		if waiting > 0 {
			return
		}
	}
	motion_leave()
	motion_hits_leave()
	motion_hits_closed()
	motion_items_closed()
	motion_forget()
	motion_kept_clear()
	motion_keep(&s.object, "")
	motion_keep(&s.project, "")
	s.connection, s.installed = .None, nil
	motion_connect()
}

@(private = "file")
motion_kept_clear :: proc() {
	s := &app.motion
	for object, kept in s.kept {
		delete(object, ui_allocator())
		delete(kept.session, ui_allocator())
		delete(kept.document, ui_allocator())
	}
	delete(s.kept)
	s.kept = nil
}

@(private = "file")
motion_kept_save :: proc() {
	b := strings.builder_make(context.temp_allocator)
	for object, kept in app.motion.kept {
		fmt.sbprintf(&b, "%s|%s|%s;", object, kept.session, kept.document)
	}
	gui_set(motion_setting_here(KEPT_SETTING), strings.to_string(b))
}

@(private = "file")
motion_kept_load :: proc() {
	s := &app.motion
	for one in strings.split(gui_setting(motion_setting_here(KEPT_SETTING)), ";", context.temp_allocator) {
		parts := strings.split(one, "|", context.temp_allocator)
		if len(parts) == 3 && parts[0] not_in s.kept {
			s.kept[strings.clone(parts[0], ui_allocator())] = {strings.clone(parts[1], ui_allocator()), strings.clone(parts[2], ui_allocator())}
		}
	}
}

motion_connect :: proc() {
	s := &app.motion
	s.tried = sdl.GetTicks()
	project := motion_project_shown()
	engine, chosen := app.engine.?
	// What was missing before an attempt is no reason once there is one.
	ready := chosen && project != ""
	if ready && !s.ready {
		motion_keep(&s.problem, "")
	}
	s.ready = ready
	switch {
	case !chosen:
		looking := app.install.lookup != nil
		motion_keep(&s.problem, looking ? "Looking for the s&box install…" : "Choose an s&box install first.")
		return
	case project == "":
		motion_keep(&s.problem, "Open your project in Toolgun, then open it in the s&box editor.")
		return
	}
	s.connection = .Connecting
	ask := motion_ask_new(.Connect, "")
	ask.engine = strings.clone(engine.path, motion_ask_allocator(ask))
	ask.about = strings.clone(project, motion_ask_allocator(ask))
	motion_send(ask)
}

// Text kept in the state, in place of what was there.
motion_keep :: proc(at: ^string, text: string) {
	if at^ == text {
		return
	}
	delete(at^, ui_allocator())
	at^ = text == "" ? "" : strings.clone(text, ui_allocator())
}

ui_allocator :: proc() -> runtime.Allocator {
	return windows[.Motion].ctx.allocator
}

motion_send :: proc(ask: ^Motion_Ask) {
	app.motion.waiting[ask.kind] += 1
	#partial switch ask.kind {
	case .Import, .Look, .Rig:
		motion_ask_send(app.motion.reader, ask)
	case:
		motion_ask_send(app.motion.worker, ask)
	}
}

// The object's motion is not shown any more.
@(private = "file")
motion_forget :: proc() {
	s := &app.motion
	for text in ([]^string{&s.session, &s.path, &s.undo, &s.redo, &s.none, &s.error, &s.message, &s.playing, &s.play_error, &s.awaited}) {
		motion_keep(text, "")
	}
	virtual.arena_free_all(&s.arena)
	s.document, s.problems = {}, nil
	s.revision, s.node, s.sequence = 0, 0, 0
	s.dirty, s.read_only, s.copied, s.choosing, s.recording = false, false, false, false, false
	s.settling = 0
	s.stepping, s.discarding = "", false
	s.users, s.off, s.off_of, s.fitting = nil, nil, 0, false
	s.sharing = .Looking
	motion_keep(&s.off_scene, "")
	s.placing, s.naming, s.swapping, s.saving = nil, false, false, false
	s.several, s.several_names = "", nil
	motion_view_reset(&s.view)
	s.timeline = {}
	motion_misses_clear()
	for ask in s.pending {
		motion_ask_free(ask)
	}
	clear(&s.pending)
}

// ---- answers ------------------------------------------------------------------------------------

@(private = "file")
motion_poll :: proc() {
	s := &app.motion
	if s.worker == nil {
		return
	}
	for worker in ([2]^Motion_Worker{s.worker, s.reader}) {
		for ask := motion_answer(worker); ask != nil; ask = motion_answer(worker) {
			s.waiting[ask.kind] -= 1
			motion_take(ask)
			if !ask.keep {
				motion_ask_free(ask)
			}
			windows[.Motion].again = true
		}
	}
	motion_install_poll()
	now := sdl.GetTicks()
	if s.closing != 0 && !motion_close_held() {
		if s.connection == .Connected && !motion_unsettled() && s.error != "" {
			// It did not go through: the window stays to say so.
			s.closing = 0
		} else {
			event := sdl.Event{window = {type = .WINDOW_CLOSE_REQUESTED, windowID = windows[.Motion].id}}
			_ = sdl.PushEvent(&event)
		}
	}
	if now - s.tried > RETRY_MS && (s.connection == .None || s.connection == .Connected && s.installed == false) {
		motion_connect()
	}
	if s.connection != .Connected {
		return
	}
	motion_project_follow()
	if s.connection != .Connected {
		return
	}
	motion_edits_send()
	motion_hits_send()
	if s.stepping != "" && !motion_editing() {
		tool := s.stepping
		s.stepping = ""
		motion_history_step(tool)
	}
	if s.waiting[.Characters] == 0 && now - s.characters_at > CHARACTERS_MS {
		motion_characters_ask()
	}
	if s.saving && !motion_editing() && s.waiting[.Save] == 0 {
		motion_save()
	}
	if s.no_model && s.waiting[.Status] == 0 && now - s.status_at > RETRY_MS {
		s.status_at = now
		motion_send(motion_ask_new(.Status, "motionbricks_status"))
	}
	if now - s.polled < POLL_MS {
		return
	}
	s.polled = now
	if s.page == .Hits {
		motion_hits_ask()
		return
	}
	if s.waiting[.Selection] == 0 {
		motion_send(motion_ask_new(.Selection, "get_selection"))
	}
	if motion_items_shown() {
		motion_items_ask()
		return
	}
	motion_view_ask()
	motion_spots_look()
	if s.session != "" && s.waiting[.Changes] == 0 && !motion_editing() {
		ask := motion_ask_new(.Changes, "motionbricks_session_changes")
		motion_about_session(ask)
		motion_ask_set(ask, "since", motion_number(s.revision))
		motion_send(ask)
	}
}

// An edit is on its way or waits: what the editor says meanwhile is older than
// what the window shows.
@(private = "file")
motion_editing :: proc() -> bool {
	s := &app.motion
	return len(s.pending) > 0 || s.waiting[.Edit] + s.waiting[.History] > 0
}

// A change, a save or giving the motion to its object is not through yet.
@(private = "file")
motion_unsettled :: proc() -> bool {
	s := &app.motion
	return motion_editing() || s.saving || s.waiting[.Save] + s.waiting[.Apply] > 0 || motion_hits_unsettled() || motion_items_unsettled()
}

// Whether the window stays open a moment longer for what is still on its way.
// An editor that does not answer does not hold it long.
motion_close_held :: proc() -> bool {
	s := &app.motion
	now := sdl.GetTicks()
	if s.connection != .Connected || !motion_unsettled() || s.closing != 0 && now - s.closing > CLOSE_WAIT_MS {
		return false
	}
	if s.closing == 0 {
		s.closing = max(now, 1)
	}
	return true
}

@(private = "file")
motion_about_session :: proc(ask: ^Motion_Ask) {
	ask.about = strings.clone(app.motion.session, motion_ask_allocator(ask))
	motion_ask_set(ask, "session", app.motion.session)
}

motion_number :: proc(value: $T) -> jsondoc.Value {
	return jsondoc.Number(fmt.tprint(value))
}

motion_int :: proc(object: jsondoc.Object, key: string) -> int {
	value, _ := jsondoc.get(object, key)
	n, _ := value.(jsondoc.Number)
	v := 0
	for c in string(n) {
		if c < '0' || c > '9' {
			break
		}
		v = v * 10 + int(c - '0')
	}
	return v
}

@(private = "file")
motion_take :: proc(ask: ^Motion_Ask) {
	s := &app.motion
	if ask.lost {
		s.connection = .None
		s.installed = nil
		motion_hits_lost()
		motion_items_lost()
		motion_keep(&s.problem, "The connection to the s&box editor was lost. Unsaved changes are still in the editor.")
		return
	}
	// An exception's stack is no help to the person.
	error, _, _ := strings.partition(ask.error, "\nat ")
	error = strings.trim_space(error)
	for prefix in ([]string{"SessionError: ", "ArgumentException: ", "InvalidOperationException: ", "IOException: ", "FileNotFoundException: ", "SmartPrimitiveDocumentException: "}) {
		error = strings.trim_prefix(error, prefix)
	}
	object, _ := ask.result.(jsondoc.Object)
	// The answer of a session that is not the one shown says nothing here.
	about_shown := ask.about == s.session
	switch ask.kind {
	case .Connect:
		if error != "" {
			s.connection = .None
			motion_keep(&s.problem, error)
			return
		}
		s.connection = .Connected
		motion_keep(&s.problem, "")
		motion_keep(&s.project, ask.about)
		motion_kept_load()
		list := motion_ask_new(.Motions, "motionbricks_list_primitives")
		motion_send(list)
		motion_clips_ask()
		motion_send(motion_ask_new(.Status, "motionbricks_status"))
		motion_characters_ask()
	case .Motions:
		s.installed = !strings.has_prefix(error, "Unknown tool")
		virtual.arena_free_all(&s.motions_arena)
		allocator := virtual.arena_allocator(&s.motions_arena)
		found, _ := jsondoc.get(object, "Paths")
		paths, _ := found.(jsondoc.Array)
		list := make([dynamic]string, allocator)
		// The project's own first. How characters walk is no motion of an object.
		for shipped in ([2]bool{false, true}) {
			for item in paths {
				path, is_text := item.(string)
				if is_text && motion.shipped(path) == shipped && !strings.contains(path, "/locomotion_") {
					append(&list, strings.clone(path, allocator))
				}
			}
		}
		s.motions = list[:]
	case .Status:
		model := domain.object_member(object, "Model")
		installed, said := jsondoc.get(model, "Installed")
		is_installed, _ := installed.(bool)
		s.no_model = said && !is_installed
		if !s.no_model {
			s.installing = false
		}
	case .Install:
	case .Figures:
		switch {
		case !about_shown:
		case strings.has_prefix(error, "Unknown tool"):
			s.view.outdated = true
		case error != "":
			model := domain.string_member(ask.arguments, "model")
			if model != "" && strings.contains(error, "not found") && s.view.compiled != model {
				motion_keep(&s.view.compiled, model)
				motion_compile(model)
				return
			}
			motion_keep(&s.error, error)
		case:
			motion_view_figures_take(&s.view, object)
		}
	case .Compile:
		// Asked for again: what is still wrong is said then.
		s.view.asked_revision = -1
	case .Frames:
		if !about_shown || !s.view.making {
			return
		}
		if error != "" {
			motion_record_drop(&s.view)
			motion_keep(&s.error, error)
			return
		}
		motion_record_take(&s.view, object)
		motion_keep(&s.play_error, s.view.record.refusal)
		motion_misses_take(object)
		if s.play_error != "" && len(s.view.frames) == 0 {
			// Nothing to see at all: the reason must not wait to be looked for.
			motion_keep(&s.error, s.play_error)
		}
		if motion_record_stuck(&s.view) {
			motion_record_drop(&s.view)
			stop := motion_ask_new(.Play, "motionbricks_preview_stop")
			motion_about_session(stop)
			motion_send(stop)
			motion_keep(&s.error, MOTION_STUCK)
		}
	case .Scene:
		// While a size is being drawn, what is shown is newer.
		if about_shown && error == "" && !s.view.sizing && s.waiting[.Shape] == 0 {
			motion_view_scene_take(&s.view, object)
		}
	case .Make, .Shape:
		// A shape made in s&box may have no collider that follows its model.
		if domain.string_member(ask.arguments, "type") == "ModelCollider" {
			return
		}
		motion_keep(&s.error, error)
		s.view.scene_at = 0
		s.view.scene.hash = error == "" ? s.view.scene.hash : ""
	case .Rig:
		// Without the mesh the figures are drawn as their bones; a body to hit
		// has none before it was.
		if error != "" && ask.rig_of == .Hits {
			motion_keep(&s.error, "This character's model cannot be read. Choose another.")
		}
		views := [Motion_Rig_Of]^Motion_View{.Objects = &s.view, .Hits = &s.hits.view, .Items = &s.items.view}
		if v := views[ask.rig_of]; error == "" && ask.about == v.rig_model {
			ask.keep = true
			motion_view_rig_take(v, ask)
		}
	case .Hits, .Hits_Edit, .Hits_Save, .Hits_Play, .Hits_Play_Stop, .Hits_Frames, .Hits_Use, .Hits_Who:
		motion_hits_take(ask, object, error)
	case .Item, .Item_Set, .Item_Scene, .Item_Play, .Item_Frames, .Item_Stop:
		motion_items_take(ask, object, error)
	case .Thing:
		if ask.about != s.object || motion_items_shown() {
			return
		}
		if _, item := motion_component(object, "MotionBricksHeldItem"); item {
			motion_items_open(s.object, true)
		} else {
			motion_open("open")
		}
	case .Selection:
		motion_selection(object)
	case .Open:
		if ask.about != s.object {
			return
		}
		if error != "" {
			// The editor was closed and with it the session. The object's saved
			// motion opens in its place.
			if s.object in s.kept && !ask.use {
				motion_kept_drop(s.object)
				motion_open("open")
				return
			}
			if s.session != "" {
				// The motion that was to take its place did not open.
				motion_keep(&s.error, error)
				return
			}
			if strings.has_prefix(error, "No game object") {
				motion_keep(&s.gone, s.object)
				motion_keep(&s.object, "")
				return
			}
			motion_keep(&s.none, error)
			motion_send(motion_ask_new(.Motions, "motionbricks_list_primitives"))
			return
		}
		session := domain.string_member(object, "session")
		if session != s.session {
			// Every session counts its changes from the start: what is shown of
			// the last one is not this one's.
			motion_leave()
			motion_view_motion_drop(&s.view)
			s.node, s.sequence = 0, 0
		}
		motion_keep(&s.session, session)
		motion_keep(&s.none, "")
		s.swapping = false
		mode := domain.string_member(ask.arguments, "mode")
		s.copied = mode == "copy" || mode == "" && s.kept[s.object].document == ""
		if mode == "copy" || mode == "new" {
			motion_kept_drop(s.object)
			s.kept[strings.clone(s.object, ui_allocator())] = {strings.clone(session, ui_allocator()), strings.clone(domain.string_member(ask.arguments, "document"), ui_allocator())}
			motion_kept_save()
		}
		motion_document(object)
		s.users, s.off, s.off_of = nil, nil, -1
		s.fitting = mode == "copy"
		// One just made is in no file another object could name.
		s.sharing = s.object in s.kept && !ask.use ? .Own : .Looking
		if ask.use {
			motion_apply()
		} else if s.sharing == .Looking {
			motion_users_ask()
		}
	case .Users:
		if ask.about == s.object && !s.copied {
			s.sharing = len(ask.names) > 0 ? .Shared : error == "" && ask.whole ? .Own : .Unknown
			virtual.arena_free_all(&s.users_arena)
			s.users = make([]string, len(ask.names), virtual.arena_allocator(&s.users_arena))
			for name, i in ask.names {
				s.users[i] = strings.clone(name, virtual.arena_allocator(&s.users_arena))
			}
		}
	case .Get:
		if about_shown && error == "" && !motion_editing() {
			motion_document(object)
			motion_placed()
			motion_recording_settle()
		}
	case .Changes:
		if !about_shown || motion_editing() {
			return
		}
		if error != "" {
			// Closed by someone else, such as an agent.
			motion_forget()
			motion_keep(&s.object, "")
			return
		}
		motion_history(object)
		if _, given := jsondoc.get(object, "objectTransform"); given {
			s.view.place, s.view.placed = motion.place_read(object, "objectTransform"), true
		}
		motion_preview(domain.object_member(object, "preview"))
		dirty, _ := jsondoc.get(object, "dirty")
		s.dirty, _ = dirty.(bool)
		if motion_int(object, "revision") != s.revision {
			motion_get()
		} else if s.placing_armed && domain.string_member(object, "pick") == "" {
			// The click missed the object, or Escape in the scene took it back.
			s.placing, s.placing_armed = nil, false
			motion_keep(&s.message, "No point was placed. Click on the object itself.")
		}
		// The selection is shared: a pose picked in the scene shows here. A
		// contact point picked there keeps its pose's settings in view.
		if id := motion_int(object, "selection"); id != 0 && s.waiting[.Select] == 0 && s.placing == nil {
			if node := motion.node_find(s.document, id); node != nil && node.pose != nil {
				s.node = id
			}
		}
		motion_parts_take(object)
	case .Edit, .History:
		if !about_shown {
			return
		}
		motion_keep(&s.error, error)
		if error != "" {
			// What is saved then would not be what the window showed, and what
			// is undone not what was just done.
			s.saving, s.stepping = false, ""
		}
		if error == "" {
			s.revision = motion_int(object, "revision")
			motion_history(object)
			created := domain.object_member(object, "created")
			if sequence := motion_int(created, "$sequence"); sequence != 0 {
				motion_sequence_show(sequence)
			}
			if node := motion_int(created, "$pose"); node != 0 {
				motion_pick(node)
				motion_choose()
			}
			if first := motion_int(created, "$first"); first != 0 {
				s.settling = first
			}
			if mark := motion_int(created, "$mark"); mark != 0 {
				motion_pick(mark)
			}
			s.dirty = true
		}
		if len(s.pending) == 0 || error != "" {
			for waiting in s.pending {
				motion_ask_free(waiting)
			}
			clear(&s.pending)
			motion_get()
		}
	case .Select, .Close:
	case .Save:
		motion_keep(&s.error, error)
		if error != "" || !about_shown {
			return
		}
		s.dirty, s.copied = false, false
		if _, told := jsondoc.get(object, "revision"); told {
			s.revision = motion_int(object, "revision")
		}
		motion_keep(&s.path, domain.string_member(object, "path"))
		// Saved for the object: the object runs it from now on.
		if s.object != "" {
			motion_apply()
		}
	case .Apply:
		motion_keep(&s.error, error)
		if error == "" {
			// From now on the object says which motion it has.
			motion_kept_drop(domain.string_member(ask.arguments, "objectId"))
			motion_users_ask()
		}
		if error == "" && about_shown {
			finished := motion_problems_shown() == 0 && motion.has_start_area(s.document)
			motion_keep(&s.message, finished ? fmt.tprintf("%s now uses this motion.", s.object_name) : "Saved. It works in the game once nothing is left to do.")
		}
	case .Place:
		if about_shown {
			motion_keep(&s.error, error)
			s.placing_armed = error == ""
			if error != "" {
				s.placing = nil
			}
		}
	case .Play:
		if about_shown {
			motion_keep(&s.error, error)
			if error == "" && !s.view.outdated && ask.tool == "motionbricks_preview_start" {
				motion_record_start(&s.view)
			}
		}
	case .Characters:
		if error == "" {
			motion_characters_take(object)
		}
	case .Look:
		motion_keep(&s.error, error)
		if error != "" || !motion_import_wanted(ask) {
			return
		}
		if len(ask.names) <= 1 {
			motion_import(ask.about, "")
			return
		}
		virtual.arena_free_all(&s.several_arena)
		allocator := virtual.arena_allocator(&s.several_arena)
		s.several = strings.clone(ask.about, allocator)
		s.several_names = make([]string, len(ask.names), allocator)
		for name, i in ask.names {
			s.several_names[i] = strings.clone(name, allocator)
		}
	case .Import:
		motion_keep(&s.error, error)
		if error == "" {
			motion_clips_ask()
			if motion_import_wanted(ask) {
				motion_clip_use(ask.to)
			}
		}
	case .Clips:
		if error != "" {
			// A project without MotionBricks has its own words.
			if !strings.has_prefix(error, "Unknown tool") {
				motion_keep(&s.error, error)
			}
			return
		}
		// The editor gives them a page at a time.
		allocator := virtual.arena_allocator(&s.clips_arena)
		from := motion_int(ask.arguments, "offset")
		if from == 0 {
			virtual.arena_free_all(&s.clips_arena)
			s.clips = nil
		}
		page := motion.clips_read(object, allocator)
		all := make([]motion.Clip, len(s.clips) + len(page), allocator)
		copy(all, s.clips)
		copy(all[len(s.clips):], page)
		s.clips = all
		if len(page) > 0 && len(all) < motion_int(object, "total") {
			motion_clips_ask(len(all))
			return
		}
		if s.awaited != "" {
			clip := strings.clone(s.awaited, context.temp_allocator)
			motion_keep(&s.awaited, "")
			if motion_clip_seconds(clip) > 0 {
				motion_clip_use(clip)
			} else {
				motion_keep(&s.error, "MotionBricks cannot read that clip.")
			}
		}
	}
}

@(private = "file")
motion_history :: proc(object: jsondoc.Object) {
	s := &app.motion
	if _, given := jsondoc.get(object, "undoLabel"); given {
		motion_keep(&s.undo, domain.string_member(object, "undoLabel"))
		motion_keep(&s.redo, domain.string_member(object, "redoLabel"))
	}
}

// What the view lacks: the figures of a new revision or another character, that
// character's mesh, and the scene around the object when it has changed.
@(private = "file")
motion_view_ask :: proc() {
	s := &app.motion
	v := &s.view
	if s.session == "" || v.outdated || s.character >= len(s.characters) {
		return
	}
	who := s.characters[s.character]
	key := who.id != "" ? who.id : who.model
	if v.record_of != s.revision || v.who != key {
		if v.making || len(v.frames) > 0 {
			motion_record_drop(v)
		}
	}
	if v.making && s.waiting[.Frames] == 0 {
		ask := motion_ask_new(.Frames, "motionbricks_preview_frames")
		motion_about_session(ask)
		motion_ask_set(ask, "from", motion_number(len(v.frames)))
		motion_send(ask)
	}
	if s.waiting[.Figures] == 0 && (v.asked_revision != s.revision || v.who != key) {
		v.asked_revision = s.revision
		motion_keep(&v.who, key)
		ask := motion_ask_new(.Figures, "motionbricks_session_pose")
		motion_about_session(ask)
		motion_ask_set(ask, who.id != "" ? "characterId" : "model", key)
		motion_send(ask)
	}
	if model := v.figures.model; model != "" && model != v.rig_model {
		motion_rig_ask(v, model, .Objects)
	}
	if now := sdl.GetTicks(); !motion_editing() && s.waiting[.Scene] == 0 && (v.scene_at == 0 || now - v.scene_at > SCENE_MS) {
		v.scene_at = max(now, 1)
		ask := motion_ask_new(.Scene, "motionbricks_session_geometry")
		motion_about_session(ask)
		motion_ask_set(ask, "reach", motion_number(3))
		if v.scene.hash != "" {
			motion_ask_set(ask, "knownHash", v.scene.hash)
		}
		motion_send(ask)
	}
}

@(private = "file")
motion_users_ask :: proc() {
	if app.motion.waiting[.Users] > 0 {
		return
	}
	ask := motion_ask_new(.Users, "")
	ask.about = strings.clone(app.motion.object, motion_ask_allocator(ask))
	motion_send(ask)
}

// Looks for spots off the object's surface once the motion or the scene is
// another, and moves those of a copy onto it.
@(private = "file")
motion_spots_look :: proc() {
	s := &app.motion
	v := &s.view
	if s.session == "" || !v.placed || v.scene.hash == "" || v.sizing || motion_editing() || s.waiting[.Get] + s.waiting[.Shape] > 0 {
		return
	}
	if s.off_of == s.revision && s.off_scene == v.scene.hash {
		return
	}
	s.off_of = s.revision
	motion_keep(&s.off_scene, v.scene.hash)
	virtual.arena_free_all(&s.off_arena)
	surface := motion.surface_of(v.scene, linalg.matrix4_from_trs_f32(v.place.translation, v.place.rotation, {1, 1, 1}), INCHES, context.temp_allocator)
	s.off = motion.spots_fit(s.document, surface, virtual.arena_allocator(&s.off_arena))
	if s.fitting {
		s.fitting = false
		motion_spots_move(true)
	}
}

// Moves the spots onto the surface; with figures those that touch them keep
// their distance. Without, they stay where they were put.
@(private = "file")
motion_spots_move :: proc(figures: bool) {
	s := &app.motion
	if len(s.off) == 0 || s.read_only {
		return
	}
	ops := make([dynamic]jsondoc.Value, context.temp_allocator)
	// A spot may be under a pose: it has its place after the pose has its own.
	poses := figures ? motion.poses_follow(s.document, s.off, context.temp_allocator) : nil
	for moves in ([2][]motion.Moved{poses, s.off}) {
		for move in moves {
			append(&ops, motion_op("set_transform", {"nodeId", motion_number(move.node)}, {"position", motion_vector(move.position)}, {"yaw", motion_number(move.yaw)}, {"space", string("object")}))
		}
	}
	count := len(s.off)
	s.off = nil
	motion_edit("Fit to object", ops[:])
	spots := count == 1 ? "the spot" : fmt.tprintf("%d spots", count)
	motion_keep(&s.message, len(poses) > 0 ? fmt.tprintf("Moved %s onto %s, and the figures with it.", spots, s.object_name) : fmt.tprintf("Moved %s onto %s.", spots, s.object_name))
}

// Asks for a character's mesh to draw in a view.
motion_rig_ask :: proc(v: ^Motion_View, model: string, of: Motion_Rig_Of) {
	engine, chosen := app.engine.?
	if !chosen || app.motion.waiting[.Rig] > 0 {
		return
	}
	motion_keep(&v.rig_model, model)
	v.has_rig = false
	ask := motion_ask_new(.Rig, "")
	allocator := motion_ask_allocator(ask)
	ask.about = strings.clone(model, allocator)
	ask.engine = strings.clone(engine.path, allocator)
	ask.to = strings.clone(motion_project(), allocator)
	ask.rig_of = of
	motion_send(ask)
}

// Downloads the motion model into the project.
@(private = "file")
motion_install :: proc() {
	s := &app.motion
	engine, chosen := app.engine.?
	if !chosen || s.installer != nil {
		return
	}
	s.installer, s.installing = motion_worker_start(), true
	connect := motion_ask_new(.Connect, "")
	connect.engine = strings.clone(engine.path, motion_ask_allocator(connect))
	connect.about = strings.clone(motion_project(), motion_ask_allocator(connect))
	motion_ask_send(s.installer, connect)
	motion_ask_send(s.installer, motion_ask_new(.Install, "motionbricks_install_model"))
}

@(private = "file")
motion_install_poll :: proc() {
	s := &app.motion
	if s.installer == nil {
		return
	}
	for ask := motion_answer(s.installer); ask != nil; ask = motion_answer(s.installer) {
		failed := ask.error != ""
		over := failed || ask.kind == .Install
		// A client may give up waiting while the download goes on: the model's
		// state, asked for all the time, then says when it is there.
		if failed && !strings.contains(strings.to_lower(ask.error, context.temp_allocator), "timed out") {
			s.installing = false
			motion_keep(&s.error, ask.error)
		}
		motion_ask_free(ask)
		windows[.Motion].again = true
		if over {
			motion_worker_stop(s.installer)
			s.installer = nil
			return
		}
	}
}

@(private = "file")
motion_get :: proc() {
	if app.motion.waiting[.Get] > 0 {
		return
	}
	ask := motion_ask_new(.Get, "motionbricks_session_get")
	motion_about_session(ask)
	motion_send(ask)
}

// The selection in the scene: another object shows its own motion.
@(private = "file")
motion_selection :: proc(object: jsondoc.Object) {
	s := &app.motion
	list, _ := jsondoc.get(object, "GameObjects")
	objects, _ := list.(jsondoc.Array)
	id, name := "", ""
	gone := false
	for one in objects {
		first, _ := one.(jsondoc.Object)
		found := domain.string_member(first, "Id")
		// One deleted while it was selected stays in the list.
		if found == s.gone {
			gone = true
		} else if id == "" {
			id, name = found, domain.string_member(first, "Name")
		}
	}
	if !gone && s.gone != "" {
		// Brought back and selected again, it is there like any other.
		motion_keep(&s.gone, "")
	}
	// Nothing selected keeps the last object, so clicking away loses nothing.
	if id == "" || id == s.object || s.installed != true {
		return
	}
	// The next look at the selection comes in a moment.
	if motion_unsettled() {
		return
	}
	motion_leave()
	motion_forget()
	motion_items_leave()
	motion_keep(&s.object, id)
	motion_keep(&s.object_name, name)
	field_set(&s.name, name)
	ask := motion_ask_new(.Thing, "get_game_object")
	ask.about = strings.clone(id, motion_ask_allocator(ask))
	motion_ask_set(ask, "id", id)
	motion_ask_set(ask, "includeComponentProperties", true)
	motion_send(ask)
}

// The model of the chosen character. That of one in the scene is not known here:
// s&box's Citizen stands in for it.
motion_who_model :: proc() -> string {
	s := &app.motion
	if s.character < len(s.characters) && s.characters[s.character].model != "" {
		return s.characters[s.character].model
	}
	return "models/citizen/citizen.vmdl"
}

// The object is nothing to pick up after all: its motion, or none.
motion_items_away :: proc() {
	motion_items_leave()
	motion_open("open")
}

// Closes the shown session, and with it the figures in the scene. MotionBricks
// keeps one with unsaved changes open.
@(private = "file")
motion_leave :: proc() {
	if app.motion.session == "" || app.motion.connection != .Connected {
		return
	}
	ask := motion_ask_new(.Close, "motionbricks_session_close")
	motion_about_session(ask)
	motion_send(ask)
}

@(private = "file")
motion_kept_drop :: proc(object: string) {
	if object not_in app.motion.kept {
		return
	}
	key, kept := delete_key(&app.motion.kept, object)
	delete(key, ui_allocator())
	delete(kept.session, ui_allocator())
	delete(kept.document, ui_allocator())
	motion_kept_save()
}

// Throws away what is not saved and shows the object's motion as it was.
@(private = "file")
motion_discard :: proc() {
	s := &app.motion
	ask := motion_ask_new(.Close, "motionbricks_session_close")
	motion_about_session(ask)
	motion_ask_set(ask, "discard", true)
	motion_send(ask)
	motion_kept_drop(s.object)
	motion_forget()
	motion_open("open")
}

// The object uses the shown motion.
@(private = "file")
motion_apply :: proc() {
	ask := motion_ask_new(.Apply, "motionbricks_session_apply")
	motion_about_session(ask)
	motion_ask_set(ask, "objectId", app.motion.object)
	motion_send(ask)
}

// A file for a new motion of this name that no other motion has.
@(private = "file")
motion_free_path :: proc(name: string) -> string {
	for i in 1 ..< 1000 {
		path := motion.document_path(i == 1 ? name : fmt.tprintf("%s %d", name, i), context.temp_allocator)
		taken := app.services.files.kind(strings.concatenate({motion_project(), "/Assets/", path}, context.temp_allocator)) != .Missing
		for _, kept in app.motion.kept {
			taken ||= kept.document == path
		}
		if !taken {
			return path
		}
	}
	return motion.document_path(name, context.temp_allocator)
}

// Opens the object's motion or one started here, starts a new one under the
// name typed, copies a shipped one, or, with use, gives the object a motion the
// project has.
@(private = "file")
motion_open :: proc(mode: string, use := "") {
	s := &app.motion
	kept, started := s.kept[s.object]
	back := mode == "open" && use == "" && started
	ask := motion_ask_new(.Open, back && kept.document == "" ? "motionbricks_session_get" : "motionbricks_session_open")
	ask.about = strings.clone(s.object, motion_ask_allocator(ask))
	ask.use = use != ""
	if back && kept.document == "" {
		motion_ask_set(ask, "session", kept.session)
		motion_send(ask)
		return
	}
	motion_ask_set(ask, "objectId", s.object)
	motion_ask_set(ask, "mode", mode)
	document := use
	switch {
	case back:
		document = kept.document
	case mode == "new":
		document = motion_free_path(field_text(&s.name))
	}
	if document != "" {
		motion_ask_set(ask, "document", document)
	}
	motion_send(ask)
}

@(private = "file")
motion_document :: proc(object: jsondoc.Object) {
	s := &app.motion
	virtual.arena_free_all(&s.arena)
	allocator := virtual.arena_allocator(&s.arena)
	s.document, s.problems = {}, nil
	value, _ := jsondoc.get(object, "document")
	document, error := motion.document_read(value, allocator)
	if error != "" {
		motion_keep(&s.error, error)
		return
	}
	motion.session_read(&document, object)
	s.document = document
	s.revision = motion_int(object, "revision")
	read_only, _ := jsondoc.get(object, "readOnly")
	s.read_only, _ = read_only.(bool)
	motion_history(object)
	s.problems = motion_problems_read(object, allocator)
	if motion.node_find(document, s.node) == nil {
		s.node = 0
	}
	found := false
	for sequence in document.sequences {
		found ||= sequence.id == s.sequence
	}
	if !found {
		s.sequence = len(document.sequences) > 0 ? document.sequences[0].id : 0
	}
}

motion_problems_read :: proc(object: jsondoc.Object, allocator: runtime.Allocator) -> []string {
	said, _ := jsondoc.get(object, "problems")
	list, _ := said.(jsondoc.Array)
	problems := make([dynamic]string, allocator)
	for item in list {
		if text, is_text := item.(string); is_text {
			append(&problems, strings.clone(text, allocator))
		}
	}
	return problems[:]
}

// ---- edits --------------------------------------------------------------------------------------

// One change of an edit, as MotionBricks' session names it.
motion_op :: proc(name: string, members: ..jsondoc.Member) -> jsondoc.Value {
	op := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&op, "op", name)
	for member in members {
		jsondoc.set(&op, member.key, member.value)
	}
	return op
}

// Asks for a change. Edits with the same merge key in a row are one step to
// undo, and of those still waiting only the last is sent, unless this one
// builds on the ones before.
motion_edit :: proc(label: string, ops: []jsondoc.Value, merge := "", replace := true) {
	s := &app.motion
	if s.read_only {
		return
	}
	ask := motion_ask_new(.Edit, "motionbricks_session_edit")
	list := make(jsondoc.Array, context.temp_allocator)
	append(&list, ..ops)
	motion_ask_set(ask, "label", label)
	motion_ask_set(ask, "ops", list)
	if s.pending == nil {
		s.pending = make([dynamic]^Motion_Ask, ui_allocator())
	}
	motion_queue(&s.pending, ask, merge, replace)
	motion_keep(&s.message, "")
	motion_edits_send()
}

// Puts an edit behind those that wait, or in place of the last of the same
// merge key.
motion_queue :: proc(pending: ^[dynamic]^Motion_Ask, ask: ^Motion_Ask, merge: string, replace: bool) {
	if merge != "" {
		motion_ask_set(ask, "merge", merge)
		if last := len(pending) - 1; replace && last >= 0 && domain.string_member(pending[last].arguments, "merge") == merge {
			motion_ask_free(pending[last])
			pending[last] = ask
			return
		}
	}
	append(pending, ask)
}

// The next edit goes once the one before has given its revision.
@(private = "file")
motion_edits_send :: proc() {
	s := &app.motion
	// A save counts as a change in MotionBricks: the next one is based on it.
	if len(s.pending) == 0 || s.waiting[.Edit] + s.waiting[.History] + s.waiting[.Save] > 0 || s.session == "" {
		return
	}
	ask := pop_front(&s.pending)
	motion_about_session(ask)
	motion_ask_set(ask, "baseRevision", motion_number(s.revision))
	motion_send(ask)
}

@(private = "file")
motion_history_step :: proc(tool: string) {
	if app.motion.session == "" {
		return
	}
	if motion_editing() {
		app.motion.stepping = tool
		return
	}
	motion_keep(&app.motion.message, "")
	ask := motion_ask_new(.History, tool)
	motion_about_session(ask)
	motion_send(ask)
}

@(private = "file")
motion_save :: proc() {
	s := &app.motion
	if s.session == "" {
		return
	}
	s.saving = motion_editing() || s.waiting[.Save] > 0
	if s.saving {
		return
	}
	ask := motion_ask_new(.Save, "motionbricks_session_save")
	motion_about_session(ask)
	// MotionBricks knows where a motion it opened is; a copy has no file yet.
	if s.copied {
		motion_ask_set(ask, "path", motion_free_path(s.object_name))
	}
	motion_send(ask)
}

// Chooses a pose here and in the scene, or none with 0.
motion_pick :: proc(node: int) {
	s := &app.motion
	s.node, s.choosing, s.recording = node, false, false
	ask := motion_ask_new(.Select, "motionbricks_session_select")
	motion_about_session(ask)
	if node != 0 {
		motion_ask_set(ask, "nodeId", motion_number(node))
	}
	motion_send(ask)
}

// How long the way to a pose may take.
motion_time_set :: proc(node: ^motion.Node, pose: ^motion.Pose, seconds: f32) {
	tokens := clamp(motion.seconds_tokens(seconds, pose.early), motion.MIN_TOKENS, motion.MAX_TOKENS)
	if tokens == pose.max_tokens {
		return
	}
	pose.max_tokens = tokens
	pose.min_tokens = min(pose.min_tokens, tokens)
	type := string("TargetPose")
	id := motion_number(node.id)
	motion_edit("Change time", {
		motion_op("set_field", {"nodeId", id}, {"type", type}, {"field", string("min_tokens")}, {"value", motion_number(pose.min_tokens)}),
		motion_op("set_field", {"nodeId", id}, {"type", type}, {"field", string("max_tokens")}, {"value", motion_number(tokens)}),
	}, fmt.tprintf("time-%d", node.id))
}

// A pose at the end of the shown order, a step back from the object or where
// the pose before it is. The first makes the order too.
@(private = "file")
motion_add_pose :: proc() {
	s := &app.motion
	place, yaw := motion.first_place(s.document)
	count := 0
	sequence := jsondoc.Value(motion_number(s.sequence))
	ops := make([dynamic]jsondoc.Value, context.temp_allocator)
	for q in s.document.sequences {
		if q.id == s.sequence {
			count = len(q.steps)
			if count > 0 {
				if last := motion.node_find(s.document, q.steps[count - 1]); last != nil {
					place, yaw = last.position, last.yaw
				}
			}
		}
	}
	if s.sequence == 0 {
		append(&ops, motion_op("add_sequence", {"name", s.document.name}, {"ref", string("$sequence")}))
		sequence = string("$sequence")
	}
	root := len(s.document.nodes) > 0 ? s.document.nodes[0].id : 1
	append(&ops, motion_op("add_node", {"parentId", motion_number(root)}, {"name", motion.free_name(s.document, "Pose", context.temp_allocator)}, {"ref", string("$pose")}))
	append(&ops, motion_op("add_component", {"nodeId", string("$pose")}, {"type", string("TargetPose")}))
	append(&ops, motion_op("set_transform", {"nodeId", string("$pose")}, {"position", motion_vector(place)}, {"yaw", motion_number(yaw)}, {"space", string("object")}))
	append(&ops, motion_op("add_step", {"sequenceId", sequence}, {"nodeId", string("$pose")}))
	// It stands there until another clip is chosen for it.
	for clip in s.clips {
		if clip.problem == "" && motion.clip_name(clip.path) == "idle" {
			append(&ops, motion_op("replace_clip", {"nodeId", string("$pose")}, {"clip", clip.path}))
			break
		}
	}
	if !motion.has_start_area(s.document) {
		motion_start_area_ops(&ops, string("$pose"), place)
	}
	motion_edit("Add pose", ops[:])
}

// What the chosen clip is for: a pose, RECORDING, HIT, or 0 for nothing.
@(private = "file")
motion_clip_target :: proc() -> int {
	if app.motion.page == .Hits {
		return motion_hits_clip_wanted() ? HIT : 0
	}
	return app.motion.recording ? RECORDING : app.motion.node
}

// How long a clip of the project is, 0 if it is not known.
motion_clip_seconds :: proc(path: string) -> f32 {
	// A document names a clip from its own folder.
	name := path
	for strings.has_prefix(name, "../") {
		name = name[3:]
	}
	for clip in app.motion.clips {
		if clip.problem == "" && strings.has_suffix(clip.path, name) {
			return clip.seconds
		}
	}
	return 0
}

// The shown sequence, if it plays a recording.
motion_recorded :: proc() -> (sequence: motion.Sequence, recorded: bool) {
	for q in app.motion.document.sequences {
		if q.id == app.motion.sequence {
			return q, q.recorded
		}
	}
	return
}

// Changes that belong to a node's place. A recording goes with its marks.
motion_moved_edit :: proc(node: ^motion.Node, from: [3]f32, from_yaw: f32, label, merge: string) {
	s := &app.motion
	moves := []motion.Moved{{node.id, node.position, node.yaw}}
	sequence, recorded := motion.recording_of(s.document, node.id)
	if recorded {
		moves = motion.marks_moved(s.document, sequence, node^, from, from_yaw, context.temp_allocator)
	}
	ops := make([dynamic]jsondoc.Value, 0, len(moves), context.temp_allocator)
	for move in moves {
		if other := motion.node_find(s.document, move.node); other != nil {
			other.position, other.yaw = move.position, move.yaw
		}
		append(&ops, motion_op("set_transform", {"nodeId", motion_number(move.node)}, {"position", motion_vector(move.position)}, {"yaw", motion_number(move.yaw)}, {"space", string("object")}))
	}
	motion_edit(recorded && label != "Use recording" ? "Move recording" : label, ops[:], merge)
}

// The shown order plays a clip as it was recorded, from its first frame to its
// last.
@(private = "file")
motion_recording_make :: proc(clip: string, seconds: f32) {
	s := &app.motion
	s.recording = false
	place, yaw := motion.first_place(s.document)
	ops := make([dynamic]jsondoc.Value, context.temp_allocator)
	sequence := jsondoc.Value(motion_number(s.sequence))
	if s.sequence == 0 {
		append(&ops, motion_op("add_sequence", {"name", s.document.name}, {"ref", string("$sequence")}))
		sequence = string("$sequence")
	}
	names := [2]string{"Start", "End"}
	refs := [2]string{"$first", "$last"}
	for name, i in names {
		motion_mark_ops(&ops, refs[i], motion.own_name(s.document, name, context.temp_allocator), clip, f32(i) * seconds, place, yaw)
		append(&ops, motion_op("add_step", {"sequenceId", sequence}, {"nodeId", refs[i]}))
	}
	append(&ops, motion_op("set_play_recording", {"sequenceId", sequence}, {"enabled", true}))
	if !motion.has_start_area(s.document) {
		motion_start_area_ops(&ops, refs[0], place)
	}
	s.recordings += 1
	motion_edit("Use recording", ops[:], fmt.tprintf("recording-%d", s.recordings))
}

@(private = "file")
motion_mark_ops :: proc(ops: ^[dynamic]jsondoc.Value, ref, name, clip: string, at: f32, place: [3]f32, yaw: f32) {
	id := jsondoc.Value(ref)
	append(ops, motion_op("add_node", {"parentId", motion_number(app.motion.document.nodes[0].id)}, {"name", name}, {"ref", id}))
	append(ops, motion_op("add_component", {"nodeId", id}, {"type", string("TargetPose")}))
	append(ops, motion_op("set_transform", {"nodeId", id}, {"position", motion_vector(place)}, {"yaw", motion_number(yaw)}, {"space", string("object")}))
	append(ops, motion_op("replace_clip", {"nodeId", id}, {"clip", clip}))
	append(ops, motion_op("set_field", {"nodeId", id}, {"type", string("TargetPose")}, {"field", string("hips_constrained")}, {"value", false}))
	append(ops, motion_op("set_mark", {"nodeId", id}, {"seconds", motion_number(at)}))
}

// Brings a new recording's first figure in front of the object, once the
// editor has said where in its clip it is.
@(private = "file")
motion_recording_settle :: proc() {
	s := &app.motion
	if s.settling == 0 {
		return
	}
	node := motion.node_find(s.document, s.settling)
	s.settling = 0
	if node == nil {
		return
	}
	if position, yaw, ok := motion.recording_place(s.document, node^); ok {
		from, from_yaw := node.position, node.yaw
		node.position, node.yaw = position, yaw
		motion_moved_edit(node, from, from_yaw, "Use recording", fmt.tprintf("recording-%d", s.recordings))
	}
}

// Moves a mark to another moment of its clip.
motion_mark_set :: proc(node: ^motion.Node, pose: ^motion.Pose, at: f32) {
	if abs(at - pose.at) < 0.001 {
		return
	}
	pose.at = at
	motion_edit("Move mark", {motion_op("set_mark", {"nodeId", motion_number(node.id)}, {"seconds", motion_number(at)})}, fmt.tprintf("mark-%d", node.id))
}

// A mark in the shown recording, at the playhead where there is room.
@(private = "file")
motion_mark_add :: proc(sequence: motion.Sequence, index: int, at: f32) {
	s := &app.motion
	beside := motion.node_find(s.document, sequence.steps[index])
	if beside == nil {
		return
	}
	pose, has := beside.pose.?
	if !has {
		return
	}
	ops := make([dynamic]jsondoc.Value, context.temp_allocator)
	id := motion_number(sequence.id)
	motion_mark_ops(&ops, "$mark", motion.free_name(s.document, "Mark", context.temp_allocator), pose.clip, at, beside.position, beside.yaw)
	append(&ops, motion_op("add_step", {"sequenceId", id}, {"nodeId", string("$mark")}))
	append(&ops, motion_op("move_step", {"sequenceId", id}, {"from", motion_number(len(sequence.steps))}, {"to", motion_number(index)}))
	motion_edit("Add mark", ops[:])
}

// The area a character can start the object's motions from, around a pose and
// moving with it: without one the game starts none of them.
@(private = "file")
motion_start_area_ops :: proc(ops: ^[dynamic]jsondoc.Value, pose: jsondoc.Value, at: [3]f32) {
	area := jsondoc.Value(string("$area"))
	append(ops, motion_op("add_node", {"parentId", pose}, {"name", motion.free_name(app.motion.document, "Start area", context.temp_allocator)}, {"ref", area}))
	append(ops, motion_op("add_component", {"nodeId", area}, {"type", string("InteractionBox")}))
	for side in ([3]jsondoc.Member{{"width", motion_number(motion.START_AREA.x)}, {"depth", motion_number(motion.START_AREA.y)}, {"height", motion_number(motion.START_AREA.z)}}) {
		append(ops, motion_op("set_field", {"nodeId", area}, {"type", string("InteractionBox")}, {"field", side.key}, side_value(side)))
	}
	append(ops, motion_op("set_transform", {"nodeId", area}, {"position", motion_vector(at + {0, 0, motion.START_AREA.z / 2})}, {"yaw", motion_number(0)}, {"space", string("object")}))
	side_value :: proc(side: jsondoc.Member) -> jsondoc.Member {
		return {"value", side.value}
	}
}

motion_vector :: proc(v: [3]f32) -> jsondoc.Value {
	list := make(jsondoc.Array, context.temp_allocator)
	for x in v {
		append(&list, motion_number(x))
	}
	return list
}

motion_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.motion
	if purpose != .Motion_Clip || motion_clip_target() == 0 || path == "" {
		return
	}
	if usecases.motion_clip_ready(path) {
		motion_clip_use(path)
	} else if s.waiting[.Look] == 0 {
		s.choosing = false
		ask := motion_ask_new(.Look, "")
		ask.about = strings.clone(path, motion_ask_allocator(ask))
		if engine, chosen := app.engine.?; chosen {
			ask.engine = strings.clone(engine.path, motion_ask_allocator(ask))
		}
		motion_import_mark(ask)
		motion_send(ask)
	}
}

// What a file being read is for: the pose, recording or reaction, in the motion
// or set shown now. Another may be by the time it is ready.
@(private = "file")
motion_import_mark :: proc(ask: ^Motion_Ask) {
	ask.target = motion_clip_target()
	ask.session = strings.clone(motion_clip_session(), motion_ask_allocator(ask))
}

@(private = "file")
motion_import_wanted :: proc(ask: ^Motion_Ask) -> bool {
	return ask.target != 0 && ask.target == motion_clip_target() && ask.session == motion_clip_session()
}

@(private = "file")
motion_clip_session :: proc() -> string {
	return app.motion.page == .Hits ? motion_hits_clip_key() : app.motion.session
}

// Brings a clip of a motion file onto the skeleton MotionBricks uses, beside
// the project's motions, and takes it for the pose.
@(private = "file")
motion_import :: proc(path, clip: string) {
	s := &app.motion
	if s.waiting[.Import] > 0 || motion_project() == "" {
		return
	}
	ask := motion_ask_new(.Import, "")
	allocator := motion_ask_allocator(ask)
	ask.about = strings.clone(path, allocator)
	ask.clip = strings.clone(clip, allocator)
	ask.to = usecases.motion_clip_free_path(app.services, fmt.tprintf("%s/Assets/%s", motion_project(), motion.CLIPS_FOLDER), path, clip, allocator)
	if engine, chosen := app.engine.?; chosen {
		ask.engine = strings.clone(engine.path, allocator)
	}
	motion_import_mark(ask)
	motion_send(ask)
}

@(private = "file")
motion_field :: proc(node: int, field: string, value: jsondoc.Value, label: string, merge := true) {
	motion_edit(label, {motion_op("set_field", {"nodeId", motion_number(node)}, {"type", string("TargetPose")}, {"field", field}, {"value", value})}, merge ? fmt.tprintf("%s-%d", field, node) : "")
}

@(private = "file")
motion_misses_clear :: proc() {
	for miss in app.motion.misses {
		delete(miss, ui_allocator())
	}
	clear(&app.motion.misses)
}

// Shows the project's clips to choose one for the pose.
motion_choose :: proc() {
	s := &app.motion
	s.choosing = true
	field_set(&s.search, "")
	motion_clips_ask()
}

@(private = "file")
motion_clips_ask :: proc(from := 0) {
	if app.motion.waiting[.Clips] > 0 {
		return
	}
	ask := motion_ask_new(.Clips, "motionbricks_list_clips")
	// The most it gives at once.
	motion_ask_set(ask, "limit", motion_number(200))
	motion_ask_set(ask, "offset", motion_number(from))
	motion_send(ask)
}

@(private = "file")
motion_clip_use :: proc(clip: string) {
	s := &app.motion
	s.choosing = false
	// The path within Assets also names the file to an editor under Wine.
	path, _ := strings.replace_all(clip, "\\", "/", context.temp_allocator)
	assets, _ := strings.replace_all(strings.concatenate({motion_project(), "/Assets/"}, context.temp_allocator), "\\", "/", context.temp_allocator)
	path = strings.trim_prefix(path, assets)
	if s.page == .Hits {
		motion_hits_clip_use(path)
		return
	}
	sequence, recorded := motion.recording_of(s.document, s.node)
	if !recorded && !s.recording {
		motion_edit("Choose clip", {motion_op("replace_clip", {"nodeId", motion_number(s.node)}, {"clip", path})})
		return
	}
	// Its marks need its length, which a clip just imported does not have yet.
	seconds := motion_clip_seconds(path)
	switch {
	case seconds <= 0:
		motion_keep(&s.awaited, path)
		motion_clips_ask()
	case s.recording:
		motion_recording_make(path, seconds)
	case:
		// The marks keep their places in the clip, by its length.
		last := motion.node_find(s.document, sequence.steps[len(sequence.steps) - 1])
		length: f32
		if last != nil {
			if pose, has := last.pose.?; has {
				length = max(motion_clip_seconds(pose.clip), pose.at)
			}
		}
		ops := make([dynamic]jsondoc.Value, context.temp_allocator)
		for id in sequence.steps {
			node := motion.node_find(s.document, id)
			if node == nil {
				continue
			}
			if pose, has := node.pose.?; has {
				append(&ops, motion_op("replace_clip", {"nodeId", motion_number(id)}, {"clip", path}))
				append(&ops, motion_op("set_mark", {"nodeId", motion_number(id)}, {"seconds", motion_number(length > 0 ? pose.at / length * seconds : 0)}))
			}
		}
		motion_edit("Choose clip", ops[:])
	}
}

// ---- contacts -----------------------------------------------------------------------------------

@(private = "file")
motion_contacts_set :: proc(node: ^motion.Node, contacts: []motion.Contact, label: string, merge := "") {
	ops := make([dynamic]jsondoc.Value, context.temp_allocator)
	// A part is on a point or where it was dragged, not both.
	if pose, has := node.pose.?; has {
		for contact in contacts {
			if contact.part in pose.moved {
				append(&ops, motion_op("clear_pose_override", {"nodeId", motion_number(node.id)}, {"effector", motion.PART_KEYS[contact.part]}))
			}
		}
	}
	append(&ops, motion_op("set_field", {"nodeId", motion_number(node.id)}, {"type", string("target_pose")}, {"field", string("contacts")}, {"value", motion.contacts_write(contacts, context.temp_allocator)}))
	motion_edit(label, ops[:], merge)
}

// Waits for a click on the object in the scene, where this part of the body
// goes in the shown pose.
@(private = "file")
motion_place :: proc(part: motion.Part) {
	s := &app.motion
	if motion_editing() || s.waiting[.Place] > 0 {
		return
	}
	if s.points == nil {
		s.points = make([dynamic]int, ui_allocator())
	}
	clear(&s.points)
	for node in s.document.nodes {
		if node.contact {
			append(&s.points, node.id)
		}
	}
	s.placing, s.placing_pose, s.placing_armed = part, s.node, false
	ask := motion_ask_new(.Place, "motionbricks_session_pick_point")
	motion_about_session(ask)
	// A part with a point already gets that one moved.
	if node := motion.node_find(s.document, s.node); node != nil {
		if pose, has := node.pose.?; has {
			for contact in pose.contacts {
				if contact.part == part {
					motion_ask_set(ask, "nodeId", motion_number(contact.point))
				}
			}
		}
	}
	motion_send(ask)
}

// The point the click placed, given to the part of the body it was for.
@(private = "file")
motion_placed :: proc() {
	s := &app.motion
	part, waiting := s.placing.?
	if !waiting {
		return
	}
	for node in s.document.nodes {
		if !node.contact || slice.contains(s.points[:], node.id) {
			continue
		}
		s.placing, s.placing_armed = nil, false
		pose := motion.node_find(s.document, s.placing_pose)
		if pose == nil {
			return
		}
		settings, has := pose.pose.?
		if !has {
			return
		}
		contacts := make([dynamic]motion.Contact, context.temp_allocator)
		for contact in settings.contacts {
			if contact.part != part {
				append(&contacts, contact)
			}
		}
		hand := part == .Left_Hand || part == .Right_Hand
		_, recorded := motion.recording_of(s.document, pose.id)
		append(&contacts, motion.Contact{part = part, point = node.id, hold = recorded ? .At_Pose : .Until_Next, weight = 1, fingers = hand ? .Flat : .Open})
		motion_contacts_set(pose, contacts[:], fmt.tprintf("Place %s", motion.PART_NAMES[part]))
		motion_pick(pose.id)
		return
	}
}

// Which part of the figure is chosen in the scene, and what does not reach.
@(private = "file")
motion_parts_take :: proc(object: jsondoc.Object) {
	s := &app.motion
	errors: jsondoc.Array
	found: jsondoc.Value
	found, s.movable = jsondoc.get(object, "overrideErrors")
	errors, _ = found.(jsondoc.Array)
	s.part = nil
	if part, known := motion.part_of(domain.string_member(object, "part")); known && motion_int(object, "selection") == s.node {
		s.part = part
	}
	s.short = {}
	for item in errors {
		if e, is_object := item.(jsondoc.Object); is_object && motion_int(e, "node") == s.node {
			if part, known := motion.part_of(domain.string_member(e, "effector")); known {
				inches, _ := jsondoc.get(e, "inches")
				number, _ := inches.(jsondoc.Number)
				value, _ := strconv.parse_f64(string(number))
				s.short[part] = f32(value * 2.54)
			}
		}
	}
}

// The parts of the figure that were dragged away from the clip's pose.
@(private = "file")
motion_moved :: proc(node: ^motion.Node, pose: ^motion.Pose) {
	s := &app.motion
	t := ui.theme
	if !s.read_only {
		muted("Drag the dots on the figure. Let go of a hand or foot on the object to keep it there.", SIZE_SMALL)
	}
	for part in motion.Part {
		chosen := false
		if of, any := s.part.?; any {
			chosen = of == part
		}
		if part not_in pose.moved && !chosen {
			continue
		}
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(motion.PART_NAMES[part], chosen ? t.accent_text : t.text, SIZE_SMALL)
			}
			if part in pose.moved && button("motion-part-reset", "Reset", enabled = !s.read_only, index = u32(part)) {
				motion_edit(fmt.tprintf("Reset %s", motion.PART_NAMES[part]), {motion_op("clear_pose_override", {"nodeId", motion_number(node.id)}, {"effector", motion.PART_KEYS[part]})})
			}
		}
		if part in pose.moved && s.short[part] >= 1 {
			muted(fmt.tprintf("It cannot get there: %.0f cm off.", s.short[part]), SIZE_SMALL)
		}
	}
}

// What the pose touches, a row for each part of the body.
@(private = "file")
motion_touches :: proc(node: ^motion.Node, pose: ^motion.Pose) {
	s := &app.motion
	t := ui.theme
	for part in motion.Part {
		// MotionBricks does not hold the hips on a point yet.
		if part == .Hips {
			continue
		}
		at := -1
		for contact, i in pose.contacts {
			if contact.part == part {
				at = i
			}
		}
		index := u32(part)
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(motion.PART_NAMES[part], t.text, SIZE_SMALL)
			}
			if placing, waiting := s.placing.?; waiting && placing == part && s.placing_pose == node.id {
				label("Click the object in s&box", t.accent_text, SIZE_SMALL)
			} else if button("motion-touch", at < 0 ? "Place…" : "Move…", enabled = !s.read_only, index = index) {
				motion_place(part)
			}
			if at >= 0 && button("motion-touch-remove", "Remove", enabled = !s.read_only, index = index) {
				contacts := make([dynamic]motion.Contact, context.temp_allocator)
				for contact, i in pose.contacts {
					if i != at {
						append(&contacts, contact)
					}
				}
				motion_contacts_set(node, contacts[:], fmt.tprintf("Release %s", motion.PART_NAMES[part]))
				return
			}
		}
		if at < 0 {
			continue
		}
		contact := &pose.contacts[at]
		hold := contact.hold == .At_Pose ? 0 : 1
		_, recorded := motion.recording_of(s.document, node.id)
		if segmented(fmt.tprintf("motion-hold-%d", index), {recorded ? "At this mark" : "At this pose", "Until the next"}, &hold, enabled = !s.read_only) {
			contact.hold = hold == 0 ? .At_Pose : .Until_Next
			motion_contacts_set(node, pose.contacts, "Change how long it touches")
		}
		if part == .Left_Hand || part == .Right_Hand {
			fingers := int(contact.fingers)
			if segmented(fmt.tprintf("motion-fingers-%d", index), {"Open", "Flat", "Grip", "Point"}, &fingers, enabled = !s.read_only) {
				contact.fingers = motion.Fingers(fingers)
				motion_contacts_set(node, pose.contacts, "Change fingers")
			}
			if point := motion.node_find(s.document, contact.point); point != nil && contact.fingers == .Grip {
				thickness := point.grip * 200
				if scrub("motion-grip", "Handle thickness (cm)", &thickness, 0.1, 0.4, 20, index, !s.read_only) {
					point.grip = thickness / 200
					motion_edit("Change handle", {motion_op("set_field", {"nodeId", motion_number(point.id)}, {"type", string("contact_point")}, {"field", string("grip_radius")}, {"value", motion_number(point.grip)})}, fmt.tprintf("grip-%d", point.id))
				}
			}
		}
	}
}

// ---- playing ------------------------------------------------------------------------------------

@(private = "file")
motion_characters_ask :: proc() {
	app.motion.characters_at = sdl.GetTicks()
	characters := motion_ask_new(.Characters, "find_game_objects")
	motion_ask_set(characters, "component", string("MotionBricksSomaCharacter"))
	motion_send(characters)
}

motion_setting :: proc(prefix: string) -> string {
	return strings.concatenate({prefix, filepath.base(motion_project())}, context.temp_allocator)
}

// One only for the project in this folder: another may have the same name.
motion_setting_here :: proc(prefix: string) -> string {
	return strings.concatenate({prefix, motion_project()}, context.temp_allocator)
}

// A model file by its path in the game, "" with the reason shown for one the
// game cannot reach.
@(private = "file")
motion_asset :: proc(path: string) -> string {
	s := &app.motion
	file, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	file = strings.trim_suffix(file, "_c")
	_, _, model := strings.partition(file, "/Assets/")
	engine, _ := app.engine.?
	root, _ := strings.replace_all(engine.path, "\\", "/", context.temp_allocator)
	project, _ := strings.replace_all(motion_project(), "\\", "/", context.temp_allocator)
	inside := strings.has_prefix(file, strings.concatenate({project, "/"}, context.temp_allocator)) || root != "" && strings.has_prefix(file, strings.concatenate({root, "/"}, context.temp_allocator))
	if !strings.has_suffix(model, ".vmdl") || !inside {
		motion_keep(&s.error, "Choose a .vmdl in this project's Assets folder or in the s&box install.")
		return ""
	}
	return model
}

// Has the editor compile a model of the project. It only sees a new file once
// its window comes to the front, so it is told of this one.
@(private = "file")
motion_compile :: proc(model: string) {
	path, _ := strings.replace_all(strings.concatenate({motion_project(), "/Assets/", model}, context.temp_allocator), "\\", "/", context.temp_allocator)
	if app.services.files.kind(path) == .File {
		quoted, _ := strings.replace_all(path, "\"", "\"\"", context.temp_allocator)
		register := motion_ask_new(.Compile, "run_csharp")
		motion_ask_set(register, "code", fmt.tprintf("return Editor.AssetSystem.RegisterFile(@\"%s\")?.Path;", quoted))
		motion_send(register)
	}
	compile := motion_ask_new(.Compile, "asset_compile")
	motion_ask_set(compile, "path", model)
	motion_send(compile)
}

// Compiles a model of the project that never was.
@(private = "file")
motion_model_ready :: proc(model: string) {
	file := strings.concatenate({motion_project(), "/Assets/", model}, context.temp_allocator)
	if app.services.files.kind(file) == .File && app.services.files.kind(strings.concatenate({file, "_c"}, context.temp_allocator)) != .File {
		motion_compile(model)
	}
}

// Whether a model chosen before is still there.
@(private = "file")
motion_model_exists :: proc(model: string) -> bool {
	folders := [2]string{motion_project(), ""}
	if engine, chosen := app.engine.?; chosen {
		folders[1] = engine.path
	}
	for folder, i in folders {
		if folder == "" {
			continue
		}
		for assets in (i == 0 ? []string{"Assets"} : []string{"addons/citizen/Assets", "addons/base/Assets", "core"}) {
			for ending in ([2]string{"", "_c"}) {
				if app.services.files.kind(strings.concatenate({folder, "/", assets, "/", model, ending}, context.temp_allocator)) == .File {
					return true
				}
			}
		}
	}
	return false
}

// A character model chosen from a file.
motion_model_use :: proc(path: string) {
	s := &app.motion
	model := motion_asset(path)
	if model == "" {
		return
	}
	motion_model_ready(model)
	known := gui_setting(motion_setting(MODELS_SETTING))
	listed := false
	for one in strings.split(known, ";", context.temp_allocator) {
		listed ||= one == model
	}
	for stock in STOCK_CHARACTERS {
		listed ||= stock.model == model
	}
	if !listed {
		gui_set(motion_setting(MODELS_SETTING), known == "" ? model : strings.concatenate({known, ";", model}, context.temp_allocator))
	}
	motion_keep(&s.wanted, model)
	motion_characters_ask()
}

// Which character the figures and the motion are shown on.
motion_who :: proc() {
	s := &app.motion
	names := make([]string, len(s.characters) + 1, context.temp_allocator)
	notes := make([]string, len(names), context.temp_allocator)
	for who, i in s.characters {
		names[i] = who.name
		notes[i] = who.id != "" ? "in the scene" : i < len(s.characters) && who.model != "" ? filepath.base(who.model) : ""
	}
	names[len(s.characters)] = "Choose a model…"
	at := s.character
	if choice_menu(&s.who_menu, "motion-who", &s.who_open, names, &at, 220, notes) {
		if at == len(s.characters) {
			dialog_open_file(.Motion_Model)
			return
		}
		s.character = at
		gui_set(motion_setting(MODEL_SETTING), s.characters[at].model)
	}
}

// The MotionBricks characters of the scene, before s&box's own models and those
// chosen before.
@(private = "file")
motion_characters_take :: proc(object: jsondoc.Object) {
	s := &app.motion
	chosen := s.character < len(s.characters) ? strings.clone(s.characters[s.character].id, context.temp_allocator) : ""
	model := strings.clone(chosen == "" ? gui_setting(motion_setting(MODEL_SETTING)) : "", context.temp_allocator)
	if s.wanted != "" {
		chosen, model = "", strings.clone(s.wanted, context.temp_allocator)
		gui_set(motion_setting(MODEL_SETTING), model)
		motion_keep(&s.wanted, "")
	}
	virtual.arena_free_all(&s.characters_arena)
	allocator := virtual.arena_allocator(&s.characters_arena)
	list := make([dynamic]Motion_Character, allocator)
	found, _ := jsondoc.get(object, "Results")
	results, _ := found.(jsondoc.Array)
	for item in results {
		if c, is_object := item.(jsondoc.Object); is_object {
			append(&list, Motion_Character{name = strings.clone(domain.string_member(c, "Name"), allocator), id = strings.clone(domain.string_member(c, "Id"), allocator)})
		}
	}
	append(&list, ..STOCK_CHARACTERS[:])
	for one in strings.split(gui_setting(motion_setting(MODELS_SETTING)), ";", context.temp_allocator) {
		if one != "" && motion_model_exists(one) {
			append(&list, Motion_Character{name = strings.clone(filepath.stem(one), allocator), model = strings.clone(one, allocator)})
		}
	}
	s.characters = list[:]
	s.character = len(results)
	for c, i in s.characters {
		if c.id == chosen && c.model == model {
			s.character = i
		}
	}
}

@(private = "file")
motion_playing :: proc() -> bool {
	if !app.motion.view.outdated {
		return app.motion.view.making && len(app.motion.view.frames) == 0 || app.motion.view.playing
	}
	return app.motion.playing == "loading" || app.motion.playing == "playing"
}

// Plays the shown order, or stops it. The motion is made once and then played
// from the frames kept of it, until a pose changes.
@(private = "file")
motion_play :: proc() {
	s := &app.motion
	if s.session == "" || s.swapping || s.waiting[.Play] > 0 || motion_editing() {
		return
	}
	if v := &s.view; !v.outdated && len(v.frames) > 0 {
		v.playing = !v.playing
		if v.playing && v.seconds >= motion_record_seconds(v) && !v.making {
			v.seconds = 0
		}
		v.tick = sdl.GetTicks()
		return
	}
	if motion_playing() {
		motion_record_drop(&s.view)
		ask := motion_ask_new(.Play, "motionbricks_preview_stop")
		motion_about_session(ask)
		motion_send(ask)
		return
	}
	for sequence in s.document.sequences {
		if sequence.id == s.sequence {
			ask := motion_ask_new(.Play, "motionbricks_preview_start")
			motion_about_session(ask)
			motion_ask_set(ask, "sequence", sequence.name)
			if !s.view.outdated {
				motion_ask_set(ask, "record", true)
			}
			who := s.characters[s.character]
			if who.id != "" {
				motion_ask_set(ask, "characterId", who.id)
			} else {
				motion_ask_set(ask, "model", who.model)
			}
			if start, open := motion.open_start(s.document, sequence); open {
				place := make(jsondoc.Object, context.temp_allocator)
				jsondoc.set(&place, "position", motion_vector(start.position))
				jsondoc.set(&place, "yaw", motion_number(start.yaw))
				motion_ask_set(ask, "start", place)
			}
			motion_send(ask)
		}
	}
}

// How far a hand, foot or the hips ended from each pose, of the played motion.
@(private = "file")
motion_misses_take :: proc(recording: jsondoc.Object) {
	s := &app.motion
	motion_misses_clear()
	if s.misses == nil {
		s.misses = make([dynamic]string, ui_allocator())
	}
	found, _ := jsondoc.get(recording, "keys")
	keys, _ := found.(jsondoc.Array)
	for item in keys {
		key, _ := item.(jsondoc.Object)
		said, _ := jsondoc.get(key, "errors")
		errors, _ := said.(jsondoc.Array)
		for error in errors {
			if text := motion.miss_text(error, s.document, context.temp_allocator); text != "" {
				append(&s.misses, strings.clone(text, ui_allocator()))
			}
		}
	}
}

@(private = "file")
motion_preview :: proc(preview: jsondoc.Object) {
	s := &app.motion
	// A motion kept here says how it went with its frames.
	if !s.view.outdated {
		return
	}
	motion_keep(&s.playing, domain.string_member(preview, "state"))
	motion_keep(&s.play_error, domain.string_member(preview, "refusal"))
	time, _ := jsondoc.get(preview, "time")
	n, _ := time.(jsondoc.Number)
	s.play_time, _ = strconv.parse_f32(string(n))
	motion_misses_clear()
	errors, _ := jsondoc.get(preview, "endpointErrors")
	list, _ := errors.(jsondoc.Array)
	if s.misses == nil {
		s.misses = make([dynamic]string, ui_allocator())
	}
	for item in list {
		if text := motion.miss_text(item, s.document, context.temp_allocator); text != "" {
			append(&s.misses, strings.clone(text, ui_allocator()))
		}
	}
}

// ---- the window -----------------------------------------------------------------------------------

motion_frame :: proc() {
	s := &app.motion
	motion_poll()
	if !ui.dragging && len(ui.drops) > 0 {
		if s.page == .Hits {
			_ = motion_hits_drop()
		} else if s.node == 0 && s.session != "" && !s.read_only && motion_sequence_empty() {
			// Dropped on a motion with nothing in it, a clip is all of it.
			s.recording = true
		}
		motion_dialog_answer(.Motion_Clip, ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case s.page == .Hits:
		motion_hits_keys()
	case motion_items_shown():
		motion_items_keys()
	case key_pressed(sdl.K_Z, CTRL + SHIFT), key_pressed(sdl.K_Y, CTRL):
		if s.redo != "" {
			motion_history_step("motionbricks_session_redo")
		}
	case key_pressed(sdl.K_Z, CTRL):
		// A change on its way is there to undo by the time this arrives.
		if s.undo != "" || motion_editing() {
			motion_history_step("motionbricks_session_undo")
		}
	case key_pressed(sdl.K_S, CTRL):
		motion_save()
	case s.placing != nil && key_pressed(sdl.K_ESCAPE):
		s.placing, s.placing_armed = nil, false
	case s.choosing && key_pressed(sdl.K_ESCAPE):
		s.choosing, s.recording = false, false
	case s.swapping && key_pressed(sdl.K_ESCAPE):
		s.swapping = false
	case !ui.text_field && (key_pressed(sdl.K_SPACE, CTRL) || key_pressed(sdl.K_SPACE)):
		motion_play()
	}
	t := ui.theme
	if clay.UI(clay.ID("motion-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		if s.page == .Hits {
			motion_hits_header()
		} else if motion_items_shown() {
			motion_items_header()
		} else {
			motion_header()
		}
		if s.error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("motion-error", s.error)
				if button("motion-error-dismiss", "Dismiss") {
					motion_keep(&s.error, "")
				}
			}
		}
		if s.no_model && s.connection == .Connected {
			if banner(.Warning) {
				glyph(.Warning)
				banner_body("motion-no-model", s.installing ? "Downloading the motion model (757 MB). You can go on placing poses." : "Nothing plays until the motion model is installed in this project: 757 MB, by NVIDIA under its Open Model Agreement.")
				if button("motion-install", s.installing ? "Downloading…" : "Download", enabled = !s.installing) {
					motion_install()
				}
			}
		}
		if s.page == .Hits {
			motion_hits_body()
		} else if motion_items_shown() {
			motion_items_body()
		} else if s.session == "" || s.swapping {
			motion_empty()
		} else {
			if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
				motion_canvas()
				motion_side()
			}
			motion_timeline()
		}
	}
}

// What the window is for: motions with an object, or how characters take hits.
motion_pages :: proc() {
	s := &app.motion
	at := int(s.page)
	if segmented("motion-page", {"Objects", "Hit reactions"}, &at) {
		s.page = Motion_Page(at)
		s.choosing, s.recording = false, false
		s.several, s.several_names = "", nil
		motion_keep(&s.error, "")
	}
}

// The buttons after the pages, in as much room on every page: the pages stay
// where they are when one is chosen.
@(deferred_none = clay._CloseElement)
motion_actions :: proc() {
	clay._OpenElement()
	clay.ConfigureOpenElement({layout = {sizing = {clay.SizingFit({min = px(244)}), fit()}, childAlignment = {x = .Right, y = .Center}, childGap = pxu(SPACE_1)}})
}

@(private = "file")
motion_header :: proc() {
	s := &app.motion
	open := s.session != ""
	title := s.path != "" ? motion.clip_name(s.path) : s.copied ? fmt.tprintf("Copy of %s", s.document.name) : s.document.name
	if workbar(open ? title : "") {
		motion_pages()
		motion_actions()
		if button("motion-undo", "Undo", enabled = open && s.undo != "") {
			motion_history_step("motionbricks_session_undo")
		}
		if hovered(clay.ID("motion-undo")) && s.undo != "" {
			tooltip(fmt.tprintf("Undo %s · Ctrl+Z", s.undo), .Regular)
		}
		if button("motion-redo", "Redo", enabled = open && s.redo != "") {
			motion_history_step("motionbricks_session_redo")
		}
		if hovered(clay.ID("motion-redo")) && s.redo != "" {
			tooltip(fmt.tprintf("Redo %s · Ctrl+Y", s.redo), .Regular)
		}
		if button("motion-play", motion_playing() ? "Stop" : "Play", enabled = open && s.sequence != 0 && !s.no_model && !s.swapping) {
			motion_play()
		}
		if hovered(clay.ID("motion-play")) {
			tooltip(motion_playing() ? "Stop · Space" : fmt.tprintf("Play it on %s · Space", s.characters[s.character].name), .Regular)
		}
		if button("motion-save", s.waiting[.Save] > 0 ? "Saving…" : "Save to object", .Primary, enabled = open && !s.read_only && s.waiting[.Save] == 0 && (s.dirty || s.object in s.kept)) {
			motion_save()
		}
		if hovered(clay.ID("motion-save")) {
			tooltip(s.read_only ? "This motion came with MotionBricks. Make your own copy to change it." : "Save the motion and use it on this object · Ctrl+S", .Regular)
		}
	}
	status := s.message
	if open && s.dirty {
		status = status == "" ? "Not saved yet" : fmt.tprintf("%s Not saved yet.", status)
	}
	if s.waiting[.Import] > 0 {
		status = "Bringing the motion onto MotionBricks' skeleton…"
	} else if s.waiting[.Compile] > 0 {
		status = "Compiling the model…"
	} else if s.playing == "loading" || s.view.making && len(s.view.frames) == 0 {
		status = "Making the motion… the first time takes a little longer."
	} else if motion_playing() {
		status = fmt.tprintf("Playing · %.1f s", s.view.outdated ? s.play_time : s.view.seconds)
	}
	work_status(status, s.connection == .Connected ? "Connected to the s&box editor" : "Not connected")
}

@(private = "file")
motion_empty :: proc() {
	s := &app.motion
	t := ui.theme
	if clay.UI()({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = t.viewport,
	}) {
		installed, known := s.installed.?
		switch {
		case s.connection == .Connecting && s.problem == "" && !known:
			muted("Connecting to the s&box editor…")
		case s.connection != .Connected && !known:
			heading("Not connected to the s&box editor")
			muted(s.problem, SIZE_SMALL)
			if button("motion-connect", "Connect") {
				motion_connect()
			}
		case known && !installed:
			heading("This project has no MotionBricks")
			muted("Add MotionBricks to the project, then connect again.", SIZE_SMALL)
			if button("motion-connect", "Connect") {
				motion_connect()
			}
		case s.object == "":
			heading("Select an object in the s&box scene")
			muted("Its motion shows here: a chair to sit on, a wall to lean against. Or start with a new one:", SIZE_SMALL)
			if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_2)}}) {
				if button("motion-new-block", "New block", .Primary, enabled = s.waiting[.Make] == 0) {
					motion_new_block()
				}
				if button("motion-new-prop", "New prop…", enabled = s.waiting[.Make] == 0) {
					dialog_open_file(.Motion_Prop)
				}
			}
		case s.waiting[.Open] + s.waiting[.Thing] > 0:
			muted(fmt.tprintf("Opening %s…", s.object_name))
		case:
			heading(fmt.tprintf(s.swapping ? "Another motion for %s" : "%s has no motion yet", s.object_name))
			if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
				_ = field("motion-name", &s.name, "Name", width = 240)
				if button("motion-new", "New motion", .Primary, enabled = strings.trim_space(field_text(&s.name)) != "") {
					motion_open("new")
				}
				if s.swapping && button("motion-swap-cancel", "Cancel") {
					s.swapping = false
				}
				if !s.swapping && button("motion-pick-up", "Something to pick up") {
					motion_items_open(s.object, false)
				}
			}
			// MotionBricks' answer for a bare object says how a tool makes one.
			muted(s.swapping || strings.contains(s.none, "'new'") ? "Name it, then add poses or a recording." : s.none, SIZE_SMALL)
			motion_choices()
		}
	}
}

// Shows another of the object's motions, with none of its poses chosen yet.
@(private = "file")
motion_sequence_show :: proc(id: int) {
	s := &app.motion
	if s.sequence != id {
		s.sequence, s.node = id, 0
		s.choosing, s.recording = false, false
	}
}

// The shown motion has no poses yet.
@(private = "file")
motion_sequence_empty :: proc() -> bool {
	for sequence in app.motion.document.sequences {
		if sequence.id == app.motion.sequence {
			return len(sequence.steps) == 0
		}
	}
	return true
}

// The object's motions, such as sitting down and standing up.
motion_orders :: proc() {
	s := &app.motion
	if len(s.document.sequences) > 0 {
		names := make([]string, len(s.document.sequences), context.temp_allocator)
		at := 0
		for sequence, i in s.document.sequences {
			names[i] = sequence.name
			if sequence.id == s.sequence {
				at = i
			}
		}
		if row() {
			if segmented("motion-sequence", names, &at) {
				motion_sequence_show(s.document.sequences[at].id)
			}
			if !s.naming && !s.read_only {
				if button("motion-order-new", "New motion") {
					s.naming = true
					field_set(&s.order_name, "")
				}
				if sequence, recorded := motion_recorded(); recorded {
					blocks := motion.timeline_blocks(s.document, sequence, s.view.record.reached, context.temp_allocator)
					index, moment, room := motion.mark_new(s.document, sequence, blocks, s.view.seconds)
					if button("motion-mark-add", "Add mark", enabled = room) {
						motion_mark_add(sequence, index, moment)
					}
					if hovered(clay.ID("motion-mark-add")) {
						tooltip("A moment where a hand or foot touches or lets go. It goes where the playhead is.")
					}
				}
				if len(names) > 1 && button("motion-order-remove", "Remove motion") {
					motion_edit("Remove motion", {motion_op("remove_sequence", {"sequenceId", motion_number(s.sequence)})})
				}
			}
		}
	}
	if s.naming {
		if row() {
			_ = field("motion-order-name", &s.order_name, "Name, such as Stand", width = 240)
			name := strings.trim_space(field_text(&s.order_name))
			if button("motion-order-add", "Add", .Primary, enabled = name != "") {
				motion_edit("Add motion", {motion_op("add_sequence", {"name", name}, {"ref", string("$sequence")})})
				s.naming = false
			}
			if button("motion-order-cancel", "Cancel") {
				s.naming = false
			}
		}
	}
}

@(private = "file")
motion_problem_hidden :: proc(problem: string) -> bool {
	return strings.contains(problem, "interaction_box") || strings.contains(problem, "interaction box")
}

@(private = "file")
motion_problems_shown :: proc() -> (shown: int) {
	for problem in app.motion.problems {
		shown += motion_problem_hidden(problem) ? 0 : 1
	}
	return
}

// The motions the object can take as they are.
@(private = "file")
motion_choices :: proc() {
	s := &app.motion
	t := ui.theme
	if len(s.motions) == 0 {
		return
	}
	muted("Or use a motion that is there already:", SIZE_SMALL)
	if clay.UI(clay.ID("motion-choices"))({
		layout = {sizing = {fixed(323), clay.SizingFit({max = px(240)})}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		for path, i in s.motions {
			eid := clay.ID("motion-choice", u32(i))
			focused := focusable(eid)
			if clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
				motion_open("open", path)
				return
			}
			decl := list_row(eid, false)
			decl.border = action_focus(focused)
			if clay.UI(eid)(decl) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(motion.clip_name(path), t.text, SIZE_SMALL, wrap = .None)
				}
				if motion.shipped(path) {
					label("MotionBricks", t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
			if hovered(eid) {
				tooltip(fmt.tprintf("%s uses %s", s.object_name, path))
			}
		}
	}
}

// ---- the object -----------------------------------------------------------------------------------

@(private = "file")
BLOCK_MODEL :: "models/dev/box.vmdl"
// The model's side, in inches.
@(private = "file")
BLOCK_SIDE :: f32(50)
// A new block: a seat, in metres.
@(private = "file")
BLOCK_SIZE :: [3]f32{0.5, 0.5, 0.45}

@(private = "file")
motion_triple :: proc(v: [3]f32) -> string {
	return fmt.tprintf("%f,%f,%f", v.x, v.y, v.z)
}

// A block or a prop: a new object with it, or the shown object's shape.
@(private = "file")
motion_make_shape :: proc(name, model: string, scale: [3]f32, lift: f32, parent := "") {
	s := &app.motion
	if s.connection != .Connected || s.waiting[.Make] > 0 {
		return
	}
	// A new one stands beside the last, or in the middle of the scene.
	at := s.view.placed ? s.view.place.translation : {}
	if parent == "" && s.view.placed {
		at.y += 80
	}
	ask := motion_ask_new(.Make, "")
	motion_ask_set(ask, "name", name)
	motion_ask_set(ask, "model", model)
	motion_ask_set(ask, "parent", parent)
	motion_ask_set(ask, "position", motion_triple(at))
	motion_ask_set(ask, "shape_position", motion_triple(at + {0, 0, lift}))
	turn := parent != "" ? s.view.place.rotation : 1
	motion_ask_set(ask, "angles", fmt.tprintf("0,%f,0", math.to_degrees(math.atan2(2 * (turn.w * turn.z + turn.x * turn.y), 1 - 2 * (turn.y * turn.y + turn.z * turn.z)))))
	motion_ask_set(ask, "scale", motion_triple(scale))
	motion_send(ask)
}

@(private = "file")
motion_new_block :: proc(parent := "") {
	motion_make_shape("Block", BLOCK_MODEL, BLOCK_SIZE * INCHES / BLOCK_SIDE, BLOCK_SIZE.z * INCHES / 2, parent)
}

// The one shape of the object that is a child of it: what can be changed here
// without scaling the object itself.
@(private = "file")
motion_shape :: proc() -> (shape: ^motion.Scene_Mesh, own: int) {
	for &mesh in app.motion.view.scene.meshes {
		if mesh.own {
			own += 1
			shape = &mesh
		}
	}
	if own != 1 || shape.object == app.motion.object {
		shape = nil
	}
	return
}

// A model chosen for the object, or a new object with it.
motion_prop_use :: proc(path: string) {
	s := &app.motion
	model := motion_asset(path)
	if model == "" {
		return
	}
	motion_model_ready(model)
	shape, own := motion_shape()
	switch {
	case s.object == "" || s.session == "" || own > 0 && shape == nil:
		motion_make_shape(filepath.stem(model), model, 1, 0)
	case shape == nil:
		motion_make_shape("", model, 1, 0, s.object)
	case:
		motion_shape_model(shape, model, 1, 0)
	}
}

@(private = "file")
motion_shape_model :: proc(shape: ^motion.Scene_Mesh, model: string, scale: [3]f32, lift: f32) {
	properties := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&properties, "Model", model)
	for type in ([2]string{"ModelRenderer", "ModelCollider"}) {
		ask := motion_ask_new(.Shape, "set_component")
		motion_ask_set(ask, "id", shape.object)
		motion_ask_set(ask, "type", type)
		motion_ask_set(ask, "properties", properties)
		motion_send(ask)
	}
	move := motion_ask_new(.Shape, "set_game_object")
	motion_ask_set(move, "id", shape.object)
	motion_ask_set(move, "position", motion_triple(app.motion.view.place.translation + {0, 0, lift}))
	motion_ask_set(move, "scale", motion_triple(scale))
	motion_send(move)
}

// A new size, shown at once; the scene gets it when the drag ends, as one step
// to undo there. What is held on the object stays on the same spot of it.
@(private = "file")
motion_shape_size :: proc(shape: ^motion.Scene_Mesh, size: [3]f32) {
	s := &app.motion
	v := &s.view
	if !v.sizing {
		v.sizing = true
		lo, hi, _ := motion.mesh_bounds(shape^)
		v.size_from = (hi - lo) * shape.place.scale
		v.size_foot = shape.place.translation + linalg.quaternion128_mul_vector3(shape.place.rotation, [3]f32{(lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z} * shape.place.scale)
	}
	motion.mesh_resize(shape, size)
}

@(private = "file")
motion_shape_sized :: proc(shape: ^motion.Scene_Mesh) {
	s := &app.motion
	v := &s.view
	v.sizing = false
	ask := motion_ask_new(.Shape, "set_game_object")
	motion_ask_set(ask, "id", shape.object)
	motion_ask_set(ask, "position", motion_triple(shape.place.translation))
	motion_ask_set(ask, "scale", motion_triple(shape.place.scale))
	motion_send(ask)
	lo, hi, _ := motion.mesh_bounds(shape^)
	grown := (hi - lo) * shape.place.scale / linalg.max(v.size_from, [3]f32{1e-3, 1e-3, 1e-3})
	ops := make([dynamic]jsondoc.Value, context.temp_allocator)
	for &node in s.document.nodes {
		if !node.contact {
			continue
		}
		at := v.place.translation + linalg.quaternion128_mul_vector3(v.place.rotation, node.position * INCHES)
		local := linalg.quaternion128_mul_vector3(conj(shape.place.rotation), at - v.size_foot) * grown
		at = v.size_foot + linalg.quaternion128_mul_vector3(shape.place.rotation, local)
		node.position = linalg.quaternion128_mul_vector3(conj(v.place.rotation), at - v.place.translation) / INCHES
		append(&ops, motion_op("set_transform", {"nodeId", motion_number(node.id)}, {"position", motion_vector(node.position)}, {"yaw", motion_number(node.yaw)}, {"space", string("object")}))
	}
	if len(ops) > 0 {
		motion_edit("Follow the new size", ops[:])
	}
}

@(private = "file")
motion_object :: proc() {
	s := &app.motion
	section_label("Object")
	shape, own := motion_shape()
	if shape == nil {
		if own > 0 {
			muted("Its shape is part of your scene. Change it in s&box, or make a new object here.", SIZE_SMALL)
		} else {
			muted("It has no shape yet.", SIZE_SMALL)
		}
		if row() {
			if button("motion-object-block", own > 0 ? "New block" : "Add a block", enabled = s.waiting[.Make] == 0) {
				motion_new_block(own > 0 ? "" : s.object)
			}
			if button("motion-object-prop", own > 0 ? "New prop…" : "Add a prop…", enabled = s.waiting[.Make] == 0) {
				dialog_open_file(.Motion_Prop)
			}
		}
		return
	}
	lo, hi, block := motion.mesh_bounds(shape^)
	size := (hi - lo) * shape.place.scale / INCHES
	changed := false
	if block {
		names := [3]string{"Width (m)", "Depth (m)", "Height (m)"}
		// Width is across the way a character comes from, depth along it.
		for axis, i in ([3]int{1, 0, 2}) {
			changed |= scrub("motion-size", names[i], &size[axis], 0.01, 0.05, 10, u32(i))
		}
		heights := [4]struct {
			name:   string,
			height: f32,
		}{{"Seat", 0.45}, {"Table", 0.75}, {"Fence", 1}, {"Wall", 2.2}}
		if row(SPACE_3) {
			for one, i in heights {
				if link("motion-height", one.name, u32(i), SIZE_SMALL) {
					size.z = one.height
					changed = true
				}
			}
		}
	} else {
		percent := shape.place.scale.z * 100
		if scrub("motion-prop-size", "Size (%)", &percent, 1, 5, 1000) {
			size *= percent / (shape.place.scale.z * 100)
			changed = true
		}
	}
	if changed {
		motion_shape_size(shape, size * INCHES)
	}
	if s.view.sizing && !ui.down {
		motion_shape_sized(shape)
	}
	if row() {
		if button("motion-object-prop", block ? "Use a prop…" : "Another prop…", enabled = s.waiting[.Shape] == 0) {
			dialog_open_file(.Motion_Prop)
		}
		if !block && button("motion-object-block", "Use a block", enabled = s.waiting[.Shape] == 0) {
			motion_shape_model(shape, BLOCK_MODEL, BLOCK_SIZE * INCHES / BLOCK_SIDE, BLOCK_SIZE.z * INCHES / 2)
		}
	}
}

// Why nothing can be changed in a motion MotionBricks came with, and the way on.
@(private = "file")
motion_copy_offer :: proc() {
	if !app.motion.read_only {
		return
	}
	muted("This motion came with MotionBricks. Make a copy for this object to change it.", SIZE_SMALL)
	if button("motion-copy", "Make a copy", .Primary) {
		motion_open("copy")
	}
}

// Who else has this motion, and the way to one of the object's own.
@(private = "file")
motion_shared_offer :: proc() {
	s := &app.motion
	if s.sharing != .Shared && s.sharing != .Unknown || s.read_only {
		return
	}
	if row(SPACE_1) {
		glyph(.Warning, SIZE_SMALL)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			text := "Other objects may have this motion too. What you change here changes there."
			if others := len(s.users) - 1; others == 0 {
				text = fmt.tprintf("%s has this motion too. What you change here changes there.", s.users[0])
			} else if others > 0 {
				text = fmt.tprintf("%s and %d more have this motion too. What you change here changes there.", s.users[0], others)
			}
			label(text, ui.theme.text_muted, SIZE_SMALL)
		}
	}
	if button("motion-copy-fit", "Copy and fit to this object", enabled = !s.dirty && !motion_unsettled()) {
		motion_open("copy")
	}
}

// The object and what is left to do, while no pose is chosen.
@(private = "file")
motion_overview :: proc() {
	s := &app.motion
	t := ui.theme
	if column(SPACE_2) {
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				heading(s.object_name)
			}
			// Changes not saved would be left behind.
			if s.dirty || s.object in s.kept {
				if link("motion-discard", "Discard…", size = SIZE_SMALL) {
					s.discarding = true
				}
			} else if !motion_unsettled() && link("motion-swap", "Use another…", size = SIZE_SMALL) {
				s.swapping = true
				motion_send(motion_ask_new(.Motions, "motionbricks_list_primitives"))
			}
		}
		if s.discarding {
			label("Throw away everything that is not saved? This cannot be undone.", t.text, SIZE_SMALL)
			if row() {
				if button("motion-discard-yes", "Discard", enabled = !motion_unsettled()) {
					motion_discard()
					return
				}
				if button("motion-discard-no", "Keep") {
					s.discarding = false
				}
			}
		}
		if s.several != "" {
			motion_several()
			return
		}
		if s.choosing && s.recording {
			section_label("A recording to play as it is")
			motion_clip_list()
			return
		}
		motion_copy_offer()
		motion_shared_offer()
		if _, recorded := motion_recorded(); !recorded {
			if row() {
				if button("motion-add-pose", "Add pose", enabled = !s.read_only) {
					motion_add_pose()
				}
				if motion_sequence_empty() && button("motion-add-recording", "Use a recording…", enabled = !s.read_only) {
					s.recording = true
					motion_choose()
				}
			}
			if motion_sequence_empty() {
				muted("Poses: MotionBricks makes the motion between them. Recording: a clip plays as it is.", SIZE_SMALL)
			}
		}
		motion_object()
		stood := s.view.record.stood
		if s.play_error != "" || len(s.misses) > 0 || stood >= 0.2 {
			section_label("Last time it played")
			if stood >= 0.2 {
				label(fmt.tprintf("The character stood still for %.1f s.", stood), t.text_muted, SIZE_SMALL)
			}
			if s.play_error != "" {
				label(s.play_error, t.text_muted, SIZE_SMALL)
			}
			for miss in s.misses {
				label(miss, t.text_muted, SIZE_SMALL)
			}
		}
		first := 0
		for sequence in s.document.sequences {
			if first == 0 && len(sequence.steps) > 0 {
				first = sequence.steps[0]
			}
		}
		no_area := first != 0 && !motion.has_start_area(s.document)
		off := !s.read_only && s.sharing == .Own ? len(s.off) : 0
		if motion_problems_shown() > 0 || no_area || off > 0 {
			section_label("To do")
			if off > 0 {
				if row(SPACE_1) {
					glyph(.Warning, SIZE_SMALL)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(off == 1 ? "A spot to touch is off the surface." : fmt.tprintf("%d spots to touch are off the surface.", off), t.text_muted, SIZE_SMALL)
					}
					if button("motion-spots-fit", "Fit") {
						motion_spots_move(false)
					}
				}
			}
			if no_area {
				if row(SPACE_1) {
					glyph(.Warning, SIZE_SMALL)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label("Characters cannot start it: it has no start area.", t.text_muted, SIZE_SMALL)
					}
					if button("motion-area-add", "Add it", enabled = !s.read_only) {
						ops := make([dynamic]jsondoc.Value, context.temp_allocator)
						if pose := motion.node_find(s.document, first); pose != nil {
							motion_start_area_ops(&ops, motion_number(first), pose.position)
						}
						motion_edit("Add start area", ops[:])
					}
				}
			}
			for problem in s.problems {
				// The start area has its own words above, and comes with the first pose.
				if motion_problem_hidden(problem) {
					continue
				}
				if row(SPACE_1) {
					glyph(.Warning, SIZE_SMALL)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(motion.problem_text(problem, context.temp_allocator), t.text_muted, SIZE_SMALL)
					}
				}
			}
		}
	}
}

// The clips of a file that has several, to take one.
motion_several :: proc() {
	s := &app.motion
	muted("The file has several motions. Choose one.", SIZE_SMALL)
	for name, i in s.several_names {
		eid := clay.ID("motion-several", u32(i))
		focused := focusable(eid)
		if clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
			motion_import(s.several, name)
			s.several, s.several_names = "", nil
			return
		}
		decl := list_row(eid, false)
		decl.border = action_focus(focused)
		if clay.UI(eid)(decl) {
			label(name, ui.theme.text, SIZE_SMALL, wrap = .None)
		}
	}
	if button("motion-several-cancel", "Cancel") {
		s.several, s.several_names = "", nil
	}
}

// The project's clips to choose from, in place of the pose's settings.
motion_clip_list :: proc() {
	s := &app.motion
	t := ui.theme
	if row() {
		_ = field("motion-clip-search", &s.search, "Search clips")
		if button("motion-clip-cancel", "Cancel") {
			s.choosing, s.recording = false, false
		}
	}
	if button("motion-clip-file", "Import a file…") {
		dialog_open_file(.Motion_Clip)
	}
	muted("FBX, BVH, glTF, GLB, VRM or MMD. You can also drop it here.", SIZE_SMALL)
	query := strings.to_lower(strings.trim_space(field_text(&s.search)), context.temp_allocator)
	found := 0
	for clip, i in s.clips {
		if query != "" && !strings.contains(strings.to_lower(clip.path, context.temp_allocator), query) {
			continue
		}
		found += 1
		eid := clay.ID("motion-clip-row", u32(i))
		focused := focusable(eid)
		if clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
			motion_clip_use(clip.path)
			return
		}
		decl := list_row(eid, false)
		decl.border = action_focus(focused)
		if clay.UI(eid)(decl) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(motion.clip_name(clip.path), clip.problem != "" ? t.disabled : t.text, SIZE_SMALL, wrap = .None)
			}
			if clip.problem == "" {
				label(fmt.tprintf("%.1f s", clip.seconds), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
		}
		if hovered(eid) {
			tooltip(clip.problem != "" ? clip.problem : clip.path)
		}
	}
	if found == 0 {
		muted(s.waiting[.Clips] > 0 ? "Looking for clips…" : "No clips found.", SIZE_SMALL)
	}
}

motion_removable :: proc(node: int) -> bool {
	sequence, recorded := motion.recording_of(app.motion.document, node)
	return !recorded || len(sequence.steps) > 2
}

motion_remove :: proc(node: int) {
	s := &app.motion
	sequence, recorded := motion.recording_of(s.document, node)
	ops := make([dynamic]jsondoc.Value, context.temp_allocator)
	// The start area goes on with the mark after the one it stood at.
	if recorded && sequence.steps[0] == node {
		for area in s.document.nodes {
			if area.parent == node {
				append(&ops, motion_op("reparent_node", {"nodeId", motion_number(area.id)}, {"parentId", motion_number(sequence.steps[1])}))
			}
		}
	}
	append(&ops, motion_op("remove_node", {"nodeId", motion_number(node)}))
	motion_edit(recorded ? "Remove mark" : "Remove pose", ops[:])
}

// How the character reaches the chosen pose.
@(private = "file")
motion_side :: proc() {
	s := &app.motion
	t := ui.theme
	if clay.UI(clay.ID("motion-side"))(mesh_dock()) {
		node := motion.node_find(s.document, s.node)
		pose: ^motion.Pose
		if node != nil {
			pose = &node.pose.? or_else nil
		}
		if pose == nil {
			motion_overview()
			return
		}
		if link("motion-side-back", fmt.tprintf("Back to %s", s.object_name), size = SIZE_SMALL) {
			motion_pick(0)
			return
		}
		motion_copy_offer()
		section_label(node.name)
		label(pose.clip == "" ? "No clip yet" : fmt.tprintf("Clip: %s", motion.clip_name(pose.clip)), pose.clip == "" ? t.warning : t.text, SIZE_SMALL)
		if s.several != "" {
			motion_several()
			return
		}
		if s.choosing {
			motion_clip_list()
			return
		}
		if button("motion-clip", pose.clip == "" ? "Choose clip…" : "Change clip…", enabled = !s.read_only) {
			motion_choose()
		}
		sequence, recorded := motion.recording_of(s.document, node.id)
		first := recorded && sequence.steps[0] == node.id
		if pose.clip != "" {
			length := motion_clip_seconds(pose.clip)
			if length <= 0 {
				length = 600
			}
			at, lo := pose.at, f32(0)
			for id, i in sequence.steps {
				if id == node.id {
					lo, length = motion.mark_range(s.document, sequence, i, length)
				}
			}
			if scrub("motion-at", "Moment in the clip (s)", &at, 1.0 / 30, lo, length, enabled = !s.read_only) {
				if recorded {
					motion_mark_set(node, pose, at)
				} else {
					pose.at = at
					motion_field(node.id, "sample_time_seconds", motion_number(at), "Choose moment")
				}
			}
		}
		// From mark to mark a recording takes as long as it was recorded.
		if !recorded || first {
			section_label("Getting there")
			seconds := motion.token_seconds(pose.max_tokens, pose.early)
			if scrub("motion-time", "Takes up to (s)", &seconds, 4.0 / 30, motion.token_seconds(motion.MIN_TOKENS, pose.early), motion.token_seconds(motion.MAX_TOKENS, pose.early), enabled = !s.read_only) {
				motion_time_set(node, pose, seconds)
			}
		}
		if !recorded {
			exact := pose.early == 0 ? 0 : 1
			if segmented("motion-arrival", {"Exact", "Soft"}, &exact, enabled = !s.read_only) {
				pose.early = exact == 0 ? 0 : 8
				motion_field(node.id, "transition_early_by_frames", motion_number(pose.early), "Change arrival", false)
			}
			muted(pose.early == 0 ? "The character reaches the pose before going on." : "The next motion may take over just before the pose.", SIZE_SMALL)
		}
		if disclosure("motion-place-section", recorded ? "Place of the recording" : "Place", &s.closed.place) {
			moved := false
			from, from_yaw := node.position, node.yaw
			names := [3]string{"Forward (m)", "Left (m)", "Up (m)"}
			for name, axis in names {
				moved |= scrub("motion-place", name, &node.position[axis], 0.01, -20, 20, u32(axis), !s.read_only)
			}
			moved |= scrub("motion-yaw", "Turn (°)", &node.yaw, 1, -360, 360, enabled = !s.read_only)
			if moved {
				motion_moved_edit(node, from, from_yaw, "Move pose", fmt.tprintf("place-%d", node.id))
			}
		}
		if !recorded && s.movable && disclosure("motion-moved-section", "Hands, feet and hips", &s.closed.moved) {
			motion_moved(node, pose)
		}
		if disclosure("motion-touch-section", "Touches the object", &s.closed.touch) {
			motion_touches(node, pose)
			for problem in s.problems {
				if id, about := motion.problem_node(problem); about && id == node.id {
					if row(SPACE_1) {
						glyph(.Warning, SIZE_SMALL)
						if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
							label(motion.problem_text(problem, context.temp_allocator), t.text_muted, SIZE_SMALL)
						}
					}
				}
			}
		}
		if !recorded && disclosure("motion-held-section", "Held still", &s.closed.held) {
			for pin in motion.Pin {
				on := pin in pose.pins
				if row(SPACE_2) {
					if checkbox("motion-pin", &on, enabled = !s.read_only, index = u32(pin)) {
						if on {
							pose.pins += {pin}
						} else {
							pose.pins -= {pin}
						}
						motion_field(node.id, "ik_pin_mask", motion_number(int(transmute(u8)pose.pins)), "Hold still", false)
					}
					label(motion.PIN_NAMES[pin], t.text, SIZE_SMALL)
				}
			}
		}
		// A recording needs its two ends.
		if button("motion-remove", recorded ? "Remove mark" : "Remove pose", enabled = !s.read_only && motion_removable(node.id)) {
			motion_remove(node.id)
		}
		if !s.read_only && !motion_removable(node.id) {
			muted("A recording needs its start and its end.", SIZE_SMALL)
		}
	}
}
