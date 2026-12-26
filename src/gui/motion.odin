package main

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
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
// s&box scene, its poses in order, and how the character reaches each. The
// scene view of s&box is the 3D view. The document, its checks and its undo
// history belong to MotionBricks' session in the editor; the window shows them
// and asks for changes, so what is not saved outlives it.

Motion_Connection :: enum {
	None,
	Connecting,
	Connected,
}

Motion_State :: struct {
	started:    bool,
	worker:     ^Motion_Worker,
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
	// object says nothing about them.
	kept:       map[string]Motion_Kept,
	// The object has a motion, and another is chosen for it.
	swapping:   bool,
	// The motions the project has, under its Assets.
	motions:    []string,
	motions_arena: virtual.Arena,
	node:       int,
	// The pose a file being imported is for.
	import_node: int,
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

motion_clips := [2]sdl.DialogFileFilter {
	{name = "Motion (FBX, BVH, glTF, GLB, VRM, MMD, .clip.json)", pattern = "fbx;bvh;gltf;glb;vrm;vmd;json;vmdl"},
	{name = "All files", pattern = "*"},
}

@(private = "file")
POLL_MS :: 100
@(private = "file")
RETRY_MS :: 2000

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
	size := [2]i32{880, 640}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Motion, "toolgun · MotionBricks", size, {560, 420}) || s.started {
		return
	}
	s.started = true
	s.worker = motion_worker_start()
	_ = virtual.arena_init_growing(&s.arena)
	_ = virtual.arena_init_growing(&s.clips_arena)
	_ = virtual.arena_init_growing(&s.motions_arena)
	_ = virtual.arena_init_growing(&s.several_arena)
	_ = virtual.arena_init_growing(&s.characters_arena)
	s.characters = STOCK_CHARACTERS[:]
	motion_connect()
}

motion_window_closed :: proc() {
	s := &app.motion
	if s.worker != nil {
		motion_leave()
		motion_worker_stop(s.worker)
	}
	motion_forget()
	for ask in s.pending {
		motion_ask_free(ask)
	}
	delete(s.pending)
	delete(s.points)
	for object, kept in s.kept {
		delete(object, ui_allocator())
		delete(kept.session, ui_allocator())
		delete(kept.document, ui_allocator())
	}
	delete(s.kept)
	virtual.arena_destroy(&s.motions_arena)
	motion_misses_clear()
	delete(s.misses)
	virtual.arena_destroy(&s.clips_arena)
	virtual.arena_destroy(&s.several_arena)
	virtual.arena_destroy(&s.characters_arena)
	virtual.arena_destroy(&s.arena)
	s^ = {}
}

// The window follows the editor while it is open.
motion_busy :: proc() -> bool {
	return app.motion.started
}

@(private = "file")
motion_project :: proc() -> string {
	if shown := app.project.shown; shown != nil {
		return shown.project.project.directory
	}
	return ""
}

motion_connect :: proc() {
	s := &app.motion
	s.tried = sdl.GetTicks()
	project := motion_project()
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
@(private = "file")
motion_keep :: proc(at: ^string, text: string) {
	if at^ == text {
		return
	}
	delete(at^, ui_allocator())
	at^ = text == "" ? "" : strings.clone(text, ui_allocator())
}

@(private = "file")
ui_allocator :: proc() -> runtime.Allocator {
	return windows[.Motion].ctx.allocator
}

@(private = "file")
motion_send :: proc(ask: ^Motion_Ask) {
	app.motion.waiting[ask.kind] += 1
	motion_ask_send(app.motion.worker, ask)
}

// The object's motion is not shown any more.
@(private = "file")
motion_forget :: proc() {
	s := &app.motion
	for text in ([]^string{&s.session, &s.path, &s.undo, &s.redo, &s.none, &s.error, &s.message, &s.playing, &s.play_error}) {
		motion_keep(text, "")
	}
	virtual.arena_free_all(&s.arena)
	s.document, s.problems = {}, nil
	s.revision, s.node, s.sequence = 0, 0, 0
	s.dirty, s.read_only, s.copied, s.choosing = false, false, false, false
	s.placing, s.naming, s.swapping, s.saving = nil, false, false, false
	s.several, s.several_names = "", nil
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
	for ask := motion_answer(s.worker); ask != nil; ask = motion_answer(s.worker) {
		s.waiting[ask.kind] -= 1
		motion_take(ask)
		motion_ask_free(ask)
		windows[.Motion].again = true
	}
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
	motion_edits_send()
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
	if s.waiting[.Selection] == 0 {
		motion_send(motion_ask_new(.Selection, "get_selection"))
	}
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
	return motion_editing() || s.saving || s.waiting[.Save] + s.waiting[.Apply] > 0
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

@(private = "file")
motion_number :: proc(value: $T) -> jsondoc.Value {
	return jsondoc.Number(fmt.tprint(value))
}

@(private = "file")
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
		list := motion_ask_new(.Motions, "motionbricks_list_primitives")
		motion_send(list)
		motion_clips_ask()
		motion_send(motion_ask_new(.Status, "motionbricks_status"))
		characters := motion_ask_new(.Characters, "find_game_objects")
		motion_ask_set(characters, "component", string("MotionBricksSomaCharacter"))
		motion_send(characters)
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
	case .Install:
		motion_keep(&s.error, error)
		if error == "" {
			motion_keep(&s.message, "Install it in the window that opened in s&box.")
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
			motion_keep(&s.none, error)
			motion_send(motion_ask_new(.Motions, "motionbricks_list_primitives"))
			return
		}
		session := domain.string_member(object, "session")
		if session != s.session {
			motion_leave()
		}
		motion_keep(&s.session, session)
		motion_keep(&s.none, "")
		s.swapping = false
		mode := domain.string_member(ask.arguments, "mode")
		s.copied = mode == "copy" || mode == "" && s.kept[s.object].document == ""
		if mode == "copy" || mode == "new" {
			motion_kept_drop(s.object)
			s.kept[strings.clone(s.object, ui_allocator())] = {strings.clone(session, ui_allocator()), strings.clone(domain.string_member(ask.arguments, "document"), ui_allocator())}
		}
		motion_document(object)
		if ask.use {
			motion_apply()
		}
	case .Get:
		if about_shown && error == "" && !motion_editing() {
			motion_document(object)
			motion_placed()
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
			// What is saved then would not be what the window showed.
			s.saving = false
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
		}
	case .Characters:
		if error == "" {
			motion_characters_take(object)
		}
	case .Look:
		motion_keep(&s.error, error)
		if error != "" || s.import_node == 0 || s.import_node != s.node {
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
			if s.import_node != 0 && s.import_node == s.node {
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
		virtual.arena_free_all(&s.clips_arena)
		s.clips = motion.clips_read(object, virtual.arena_allocator(&s.clips_arena))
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
	if len(objects) > 0 {
		first, _ := objects[0].(jsondoc.Object)
		id, name = domain.string_member(first, "Id"), domain.string_member(first, "Name")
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
	motion_keep(&s.object, id)
	motion_keep(&s.object_name, name)
	field_set(&s.name, name)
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
	key, kept := delete_key(&app.motion.kept, object)
	delete(key, ui_allocator())
	delete(kept.session, ui_allocator())
	delete(kept.document, ui_allocator())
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
	said, _ := jsondoc.get(object, "problems")
	if list, is_list := said.(jsondoc.Array); is_list {
		problems := make([dynamic]string, allocator)
		for item in list {
			if text, is_text := item.(string); is_text {
				append(&problems, strings.clone(text, allocator))
			}
		}
		s.problems = problems[:]
	}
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

// ---- edits --------------------------------------------------------------------------------------

// One change of an edit, as MotionBricks' session names it.
@(private = "file")
motion_op :: proc(name: string, members: ..jsondoc.Member) -> jsondoc.Value {
	op := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&op, "op", name)
	for member in members {
		jsondoc.set(&op, member.key, member.value)
	}
	return op
}

// Asks for a change. Edits with the same merge key in a row are one step to
// undo, and of those still waiting only the last is sent.
@(private = "file")
motion_edit :: proc(label: string, ops: []jsondoc.Value, merge := "") {
	s := &app.motion
	if s.read_only {
		return
	}
	ask := motion_ask_new(.Edit, "motionbricks_session_edit")
	list := make(jsondoc.Array, context.temp_allocator)
	append(&list, ..ops)
	motion_ask_set(ask, "label", label)
	motion_ask_set(ask, "ops", list)
	if merge != "" {
		motion_ask_set(ask, "merge", merge)
		if last := len(s.pending) - 1; last >= 0 && domain.string_member(s.pending[last].arguments, "merge") == merge {
			motion_ask_free(s.pending[last])
			s.pending[last] = ask
			return
		}
	}
	if s.pending == nil {
		s.pending = make([dynamic]^Motion_Ask, ui_allocator())
	}
	append(&s.pending, ask)
	motion_keep(&s.message, "")
	motion_edits_send()
}

// The next edit goes once the one before has given its revision.
@(private = "file")
motion_edits_send :: proc() {
	s := &app.motion
	if len(s.pending) == 0 || s.waiting[.Edit] + s.waiting[.History] > 0 || s.session == "" {
		return
	}
	ask := pop_front(&s.pending)
	motion_about_session(ask)
	motion_ask_set(ask, "baseRevision", motion_number(s.revision))
	motion_send(ask)
}

@(private = "file")
motion_history_step :: proc(tool: string) {
	if app.motion.session == "" || motion_editing() {
		return
	}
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

@(private = "file")
motion_pick :: proc(node: int) {
	s := &app.motion
	s.node = node
	ask := motion_ask_new(.Select, "motionbricks_session_select")
	motion_about_session(ask)
	motion_ask_set(ask, "nodeId", motion_number(node))
	motion_send(ask)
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
	if !motion.has_start_area(s.document) {
		motion_start_area_ops(&ops, string("$pose"), place)
	}
	motion_edit("Add pose", ops[:])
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

@(private = "file")
motion_vector :: proc(v: [3]f32) -> jsondoc.Value {
	list := make(jsondoc.Array, context.temp_allocator)
	for x in v {
		append(&list, motion_number(x))
	}
	return list
}

motion_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.motion
	if purpose != .Motion_Clip || s.node == 0 || path == "" {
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
		s.import_node = s.node
		motion_send(ask)
	}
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
	s.import_node = s.node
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
@(private = "file")
motion_choose :: proc() {
	s := &app.motion
	s.choosing = true
	field_set(&s.search, "")
	motion_clips_ask()
}

@(private = "file")
motion_clips_ask :: proc() {
	if app.motion.waiting[.Clips] > 0 {
		return
	}
	ask := motion_ask_new(.Clips, "motionbricks_list_clips")
	motion_ask_set(ask, "limit", motion_number(1000))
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
	motion_edit("Choose clip", {motion_op("replace_clip", {"nodeId", motion_number(s.node)}, {"clip", path})})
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
		append(&contacts, motion.Contact{part = part, point = node.id, hold = .Until_Next, weight = 1, fingers = hand ? .Flat : .Open})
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
		muted("Click a hand, a foot or the hips of the figure in s&box and drag it.", SIZE_SMALL)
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
		if segmented(fmt.tprintf("motion-hold-%d", index), {"At this pose", "Until the next"}, &hold, enabled = !s.read_only) {
			contact.hold = hold == 0 ? .At_Pose : .Until_Next
			motion_contacts_set(node, pose.contacts, "Change how long it touches")
		}
		if part == .Left_Hand || part == .Right_Hand {
			fingers := int(contact.fingers)
			if segmented(fmt.tprintf("motion-fingers-%d", index), {"Open", "Flat", "Grip"}, &fingers, enabled = !s.read_only) {
				contact.fingers = motion.Fingers(fingers)
				motion_contacts_set(node, pose.contacts, "Change fingers")
			}
		}
	}
}

// ---- playing ------------------------------------------------------------------------------------

// The MotionBricks characters of the scene, before s&box's own models.
@(private = "file")
motion_characters_take :: proc(object: jsondoc.Object) {
	s := &app.motion
	chosen := s.character < len(s.characters) ? strings.clone(s.characters[s.character].id, context.temp_allocator) : ""
	model := s.character < len(s.characters) ? strings.clone(s.characters[s.character].model, context.temp_allocator) : ""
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
	return app.motion.playing == "loading" || app.motion.playing == "playing"
}

// Plays the shown order in the scene, or stops it.
@(private = "file")
motion_play :: proc() {
	s := &app.motion
	if s.session == "" || s.waiting[.Play] > 0 || motion_editing() {
		return
	}
	if motion_playing() {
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

@(private = "file")
motion_preview :: proc(preview: jsondoc.Object) {
	s := &app.motion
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
		if s.node != 0 {
			motion_dialog_answer(.Motion_Clip, ui.drops[0])
		}
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_Z, CTRL + SHIFT), key_pressed(sdl.K_Y, CTRL):
		motion_history_step("motionbricks_session_redo")
	case key_pressed(sdl.K_Z, CTRL):
		motion_history_step("motionbricks_session_undo")
	case key_pressed(sdl.K_S, CTRL):
		motion_save()
	case s.placing != nil && key_pressed(sdl.K_ESCAPE):
		s.placing, s.placing_armed = nil, false
	case s.choosing && key_pressed(sdl.K_ESCAPE):
		s.choosing = false
	case s.swapping && key_pressed(sdl.K_ESCAPE):
		s.swapping = false
	case !ui.text_field && key_pressed(sdl.K_SPACE, CTRL):
		motion_play()
	}
	t := ui.theme
	if clay.UI(clay.ID("motion-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		motion_header()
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
				banner_body("motion-no-model", "The motion model is not installed in this project yet (757 MB). Nothing plays without it.")
				if button("motion-install", "Install in s&box", enabled = s.waiting[.Install] == 0) {
					ask := motion_ask_new(.Install, "motionbricks_open_window")
					motion_ask_set(ask, "page", string("Model"))
					motion_send(ask)
				}
			}
		}
		if s.session == "" || s.swapping {
			motion_empty()
		} else if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			motion_order()
			motion_side()
		}
	}
}

@(private = "file")
motion_header :: proc() {
	s := &app.motion
	open := s.session != ""
	if workbar(open ? (s.path != "" ? s.path : s.document.name) : "") {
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
		if button("motion-play", motion_playing() ? "Stop" : "Play", enabled = open && s.sequence != 0 && !s.no_model) {
			motion_play()
		}
		if hovered(clay.ID("motion-play")) {
			tooltip(fmt.tprintf("Play the poses on %s in the s&box scene · Ctrl+Space", s.characters[s.character].name), .Regular)
		}
		if button("motion-save", s.waiting[.Save] > 0 ? "Saving…" : "Save to object", .Primary, enabled = open && !s.read_only && s.waiting[.Save] == 0) {
			motion_save()
		}
		if hovered(clay.ID("motion-save")) {
			tooltip(s.read_only ? "This motion came with MotionBricks. Make your own copy to change it." : "Save the motion and use it on this object · Ctrl+S", .Regular)
		}
	}
	status := s.message
	if open && s.dirty {
		status = "Not saved yet"
	}
	if s.waiting[.Import] > 0 {
		status = "Bringing the motion onto MotionBricks' skeleton…"
	} else if s.playing == "loading" {
		status = "Loading the motion model…"
	} else if motion_playing() {
		status = fmt.tprintf("Playing · %.1f s", s.play_time)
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
			muted("Its motion shows here: a chair to sit on, a wall to lean against.", SIZE_SMALL)
		case s.waiting[.Open] > 0:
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
			}
			// MotionBricks' answer for a bare object says how a tool makes one.
			muted(s.swapping || strings.contains(s.none, "'new'") ? "Name it, then add the poses a character goes through." : s.none, SIZE_SMALL)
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
		s.choosing = false
	}
}

// The object's motions, such as sitting down and standing up, and who plays them.
@(private = "file")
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
				if len(names) > 1 && button("motion-order-remove", "Remove") {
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
	if row() {
		label("Played by", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		names := make([]string, len(s.characters), context.temp_allocator)
		for who, i in s.characters {
			names[i] = who.name
		}
		_ = segmented("motion-character", names, &s.character)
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

// The poses in the order the character reaches them.
@(private = "file")
motion_order :: proc() {
	s := &app.motion
	t := ui.theme
	if clay.UI(clay.ID("motion-order"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		backgroundColor = t.viewport,
	}) {
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				heading(s.object_name)
			}
			// Changes not saved would be left behind.
			if !s.dirty && !motion_unsettled() && link("motion-swap", "Use another…", size = SIZE_SMALL) {
				s.swapping = true
				motion_send(motion_ask_new(.Motions, "motionbricks_list_primitives"))
			}
		}
		if s.read_only {
			muted("This motion came with MotionBricks. Make a copy for this object to change it.", SIZE_SMALL)
			if button("motion-copy", "Make a copy", .Primary) {
				motion_open("copy")
			}
		}
		motion_orders()
		section_label("Poses in order")
		for sequence in s.document.sequences {
			if sequence.id == s.sequence {
				for step, i in sequence.steps {
					motion_step(sequence, step, i)
				}
			}
		}
		if button("motion-add-pose", "Add pose", enabled = !s.read_only) {
			motion_add_pose()
		}
		if s.play_error != "" || len(s.misses) > 0 {
			section_label("Last time it played")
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
		if motion_problems_shown() > 0 || no_area {
			section_label("To do")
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

@(private = "file")
motion_step :: proc(sequence: motion.Sequence, id, index: int) {
	s := &app.motion
	t := ui.theme
	node := motion.node_find(s.document, id)
	if node == nil {
		return
	}
	eid := clay.ID("motion-step", u32(index))
	focused := focusable(eid)
	if clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		focus_on(eid)
		motion_pick(id)
	}
	if focused && key_pressed(sdl.K_DELETE) {
		motion_edit("Remove pose", {motion_op("remove_node", {"nodeId", motion_number(id)})})
	}
	decl := list_row(eid, s.node == id)
	decl.border = action_focus(focused)
	if clay.UI(eid)(decl) {
		label(fmt.tprintf("%d", index + 1), t.text_muted, SIZE_SMALL, .Mono, .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
			label(node.name, t.text, wrap = .None)
			pose := node.pose.? or_else {}
			label(pose.clip == "" ? "No clip yet" : motion.clip_name(pose.clip), t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if pose, has := node.pose.?; has {
			label(fmt.tprintf("%.1f s", motion.token_seconds(pose.max_tokens, pose.early)), t.text_muted, SIZE_SMALL, .Mono, .None)
		}
		move :: proc(sequence: motion.Sequence, from, to: int) {
			motion_edit("Change order", {motion_op("move_step", {"sequenceId", motion_number(sequence.id)}, {"from", motion_number(from)}, {"to", motion_number(to)})})
		}
		if !s.read_only && index > 0 && link("motion-up", "Up", u32(index), SIZE_SMALL) {
			move(sequence, index, index - 1)
		}
		if !s.read_only && index < len(sequence.steps) - 1 && link("motion-down", "Down", u32(index), SIZE_SMALL) {
			move(sequence, index, index + 1)
		}
	}
}

// The clips of a file that has several, to take one.
@(private = "file")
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
@(private = "file")
motion_clip_list :: proc() {
	s := &app.motion
	t := ui.theme
	if row() {
		_ = field("motion-clip-search", &s.search, "Search clips")
		if button("motion-clip-cancel", "Cancel") {
			s.choosing = false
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
			section_label("Pose")
			muted("Choose a pose to change it.", SIZE_SMALL)
			return
		}
		section_label(node.name)
		label(pose.clip == "" ? "No clip yet" : motion.clip_name(pose.clip), pose.clip == "" ? t.warning : t.text, SIZE_SMALL)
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
		if pose.clip != "" {
			length := f32(600)
			for clip in s.clips {
				if clip.problem == "" && strings.has_suffix(pose.clip, clip.path) || motion.clip_name(clip.path) == motion.clip_name(pose.clip) {
					length = clip.seconds
				}
			}
			if scrub("motion-at", "Moment in the clip (s)", &pose.at, 1.0 / 30, 0, length) {
				motion_field(node.id, "sample_time_seconds", motion_number(pose.at), "Choose moment")
			}
		}
		section_label("Getting there")
		seconds := motion.token_seconds(pose.max_tokens, pose.early)
		if scrub("motion-time", "Takes up to (s)", &seconds, 4.0 / 30, motion.token_seconds(motion.MIN_TOKENS, pose.early), motion.token_seconds(motion.MAX_TOKENS, pose.early)) {
			tokens := motion.seconds_tokens(seconds, pose.early)
			if tokens != pose.max_tokens {
				pose.max_tokens = tokens
				pose.min_tokens = min(pose.min_tokens, tokens)
				type := string("TargetPose")
				id := motion_number(node.id)
				motion_edit("Change time", {
					motion_op("set_field", {"nodeId", id}, {"type", type}, {"field", string("min_tokens")}, {"value", motion_number(pose.min_tokens)}),
					motion_op("set_field", {"nodeId", id}, {"type", type}, {"field", string("max_tokens")}, {"value", motion_number(tokens)}),
				}, fmt.tprintf("time-%d", node.id))
			}
		}
		exact := pose.early == 0 ? 0 : 1
		if segmented("motion-arrival", {"Exact", "Soft"}, &exact, enabled = !s.read_only) {
			pose.early = exact == 0 ? 0 : 8
			motion_field(node.id, "transition_early_by_frames", motion_number(pose.early), "Change arrival", false)
		}
		muted(pose.early == 0 ? "The character reaches the pose before going on." : "The next motion may take over just before the pose.", SIZE_SMALL)
		if disclosure("motion-place-section", "Place", &s.closed.place) {
			moved := false
			names := [3]string{"Forward (m)", "Left (m)", "Up (m)"}
			for name, axis in names {
				moved |= scrub("motion-place", name, &node.position[axis], 0.01, -20, 20, u32(axis))
			}
			moved |= scrub("motion-yaw", "Turn (°)", &node.yaw, 1, -360, 360)
			if moved {
				motion_edit("Move pose", {motion_op("set_transform", {"nodeId", motion_number(node.id)}, {"position", motion_vector(node.position)}, {"yaw", motion_number(node.yaw)}, {"space", string("object")})}, fmt.tprintf("place-%d", node.id))
			}
		}
		if s.movable && disclosure("motion-moved-section", "Hands, feet and hips", &s.closed.moved) {
			motion_moved(node, pose)
		}
		if disclosure("motion-touch-section", "Touches the object", &s.closed.touch) {
			motion_touches(node, pose)
		}
		if disclosure("motion-held-section", "Held still", &s.closed.held) {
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
		if button("motion-remove", "Remove pose", enabled = !s.read_only) {
			motion_edit("Remove pose", {motion_op("remove_node", {"nodeId", motion_number(node.id)})})
		}
	}
}
