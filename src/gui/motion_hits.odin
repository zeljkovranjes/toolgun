package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../domain/motion"
import "../jsondoc"
import clay "../vendor/clay"

// The motion editor's second page: how characters take a hit. A blow is aimed
// at a spot of the body in the view and tried on the character; the set's
// reactions for that spot are listed beside it. As with motions, the set and
// its undo history belong to MotionBricks' session in the editor.

Motion_Page :: enum {
	Objects,
	Hits,
}

Motion_Hits :: struct {
	started:   bool,
	session:   string,
	// The set's file, "" for a copy not saved yet.
	document:  string,
	revision:  int,
	reactions: []motion.Reaction,
	problems:  []string,
	arena:     virtual.Arena,
	read_only: bool,
	dirty:     bool,
	undo, redo: string,
	// The project's MotionBricks has no hit reactions to edit.
	outdated:  bool,
	// The reaction whose settings show, and one just made, to show next.
	chosen:    Maybe(int),
	choose_last: bool,
	name:      Field,
	// What a clip is being chosen for: ADDED or a reaction.
	clip_for:  Maybe(int),
	// Another set is being chosen, or a new one named.
	swapping:  bool,
	set_name:  Field,
	sets:      []string,
	sets_arena: virtual.Arena,
	// The list shows every reaction, not only those for the spot.
	all:       bool,
	// The blow to try.
	region:    motion.Region,
	side:      motion.Side,
	strength:  f32,
	// The reaction that played last, and which variety.
	played:    string,
	variant:   int,
	// Characters take these alone, without MotionBricks' own.
	alone:     bool,
	// The hits each character of the scene has, looked at one after another.
	users:     [dynamic]Hits_User,
	looked:    int,
	// Undo or redo: the chosen reaction may be at another place after it.
	stepped:   bool,
	stepping:  string,
	discarding: bool,
	message:   string,
	pending:   [dynamic]^Motion_Ask,
	// The moment of the clip being dragged on its strip.
	dragging:  Maybe(motion.Moment),
	scrubbing: bool,
	saving:    bool,
	view:      Motion_View,
	// Where the shown body's parts are, once its mesh is there.
	places:    [motion.Region][3]f32,
	placed:    string,
}

@(private = "file")
Hits_User :: struct {
	id, document: string,
	alone:        bool,
}

@(private = "file")
ADDED :: -1
@(private = "file")
SET_SETTING :: "motion.hits."
// The session of a set with changes not saved, and the name it is to get: a
// copy is in no file to find it by again.
@(private = "file")
OPEN_SETTING :: "motion.hits.open."
// By project and set: characters take it alone.
@(private = "file")
ALONE_SETTING :: "motion.hits.alone."

// ---- the set --------------------------------------------------------------------------------------

@(private = "file")
hits_start :: proc() {
	h := &app.motion.hits
	if h.started {
		return
	}
	h.started = true
	h.strength = 0.3
	_ = virtual.arena_init_growing(&h.arena)
	_ = virtual.arena_init_growing(&h.sets_arena)
	motion_view_open(&h.view)
	h.view.place = {rotation = 1, scale = {1, 1, 1}}
	h.view.scene.ground = 0
	h.view.camera.yaw, h.view.camera.pitch = 0.5, 0.12
}

motion_hits_closed :: proc() {
	h := &app.motion.hits
	if !h.started {
		return
	}
	for text in ([]^string{&h.session, &h.document, &h.undo, &h.redo, &h.played, &h.message, &h.placed}) {
		motion_keep(text, "")
	}
	for ask in h.pending {
		motion_ask_free(ask)
	}
	delete(h.pending)
	for &user in h.users {
		motion_keep(&user.id, "")
		motion_keep(&user.document, "")
	}
	delete(h.users)
	motion_view_close(&h.view)
	virtual.arena_destroy(&h.arena)
	virtual.arena_destroy(&h.sets_arena)
	h^ = {}
}

// MotionBricks keeps a set with unsaved changes open.
motion_hits_leave :: proc() {
	h := &app.motion.hits
	if h.session == "" || app.motion.connection != .Connected {
		return
	}
	ask := motion_ask_new(.Close, "motionbricks_reaction_close")
	motion_ask_set(ask, "session", h.session)
	motion_send(ask)
}

// The connection is gone, and with it what was on its way. A set with changes
// not saved is asked for again by its session.
motion_hits_lost :: proc() {
	h := &app.motion.hits
	if !h.started {
		return
	}
	hits_forget()
	h.outdated = false
	motion_keep(&app.motion.error, "")
}

@(private = "file")
hits_forget :: proc() {
	h := &app.motion.hits
	for ask in h.pending {
		motion_ask_free(ask)
	}
	clear(&h.pending)
	h.saving, h.choose_last, h.discarding = false, false, false
	h.stepping = ""
	hits_select(nil)
	motion_keep(&h.session, "")
}

// Remembers the session while it has changes not saved.
@(private = "file")
hits_session_keep :: proc() {
	h := &app.motion.hits
	key := motion_setting_here(OPEN_SETTING)
	left := h.dirty ? fmt.tprintf("%s|%s", h.session, h.document == "" ? hits_set_name() : "") : ""
	if gui_setting(key) != left {
		gui_set(key, left)
	}
}

// Throws away what is not saved, and opens the set as it was, or for one never
// saved MotionBricks' own.
@(private = "file")
hits_discard :: proc() {
	h := &app.motion.hits
	ask := hits_ask(.Close, "motionbricks_reaction_close")
	motion_ask_set(ask, "discard", true)
	motion_send(ask)
	h.dirty = false
	hits_session_keep()
	hits_forget()
	// Why it could not be saved is no matter any more.
	motion_keep(&app.motion.error, "")
}

@(private = "file")
hits_alone_setting :: proc() -> string {
	return strings.concatenate({motion_setting_here(ALONE_SETTING), "/", app.motion.hits.document}, context.temp_allocator)
}

@(private = "file")
hits_ask :: proc(kind: Motion_Ask_Kind, tool: string) -> ^Motion_Ask {
	h := &app.motion.hits
	ask := motion_ask_new(kind, tool)
	ask.about = strings.clone(h.session, motion_ask_allocator(ask))
	motion_ask_set(ask, "session", h.session)
	return ask
}

@(private = "file")
hits_open :: proc(document: string, mode := "open") {
	h := &app.motion.hits
	ask := motion_ask_new(.Hits, "motionbricks_reaction_open")
	motion_ask_set(ask, "document", document)
	motion_ask_set(ask, "mode", mode)
	h.swapping = false
	motion_send(ask)
}

// The sets the project has of its own.
@(private = "file")
hits_sets_find :: proc() {
	h := &app.motion.hits
	virtual.arena_free_all(&h.sets_arena)
	allocator := virtual.arena_allocator(&h.sets_arena)
	list := make([dynamic]string, allocator)
	append(&list, motion.SHIPPED_REACTIONS)
	folder := strings.concatenate({motion_project(), "/Assets/", motion.MOTIONS_FOLDER}, context.temp_allocator)
	entries, _ := app.services.files.list_directory(folder, context.temp_allocator)
	for entry in entries {
		if entry.kind == .File && strings.has_suffix(entry.name, motion.REACTIONS_ENDING) {
			append(&list, strings.concatenate({motion.MOTIONS_FOLDER, entry.name}, allocator))
		}
	}
	h.sets = list[:]
}

@(private = "file")
hits_path :: proc(name: string) -> string {
	for i in 1 ..< 1000 {
		path := motion.reactions_path(i == 1 ? name : fmt.tprintf("%s %d", name, i), context.temp_allocator)
		if app.services.files.kind(strings.concatenate({motion_project(), "/Assets/", path}, context.temp_allocator)) == .Missing {
			return path
		}
	}
	return motion.reactions_path(name, context.temp_allocator)
}

@(private = "file")
hits_set_name :: proc() -> string {
	h := &app.motion.hits
	switch h.document {
	case motion.SHIPPED_REACTIONS:
		return "MotionBricks' own"
	case "":
		name := strings.trim_space(field_text(&h.set_name))
		return name != "" ? name : "Copy"
	}
	return strings.trim_suffix(h.document[strings.last_index_byte(h.document, '/') + 1:], motion.REACTIONS_ENDING)
}

@(private = "file")
hits_editing :: proc() -> bool {
	return len(app.motion.hits.pending) > 0 || app.motion.waiting[.Hits_Edit] > 0
}

motion_hits_unsettled :: proc() -> bool {
	return hits_editing() || app.motion.hits.saving || app.motion.waiting[.Hits_Save] > 0
}

@(private = "file")
hits_edit :: proc(label: string, ops: []jsondoc.Value, merge := "") {
	h := &app.motion.hits
	if h.read_only || h.session == "" {
		return
	}
	ask := hits_ask(.Hits_Edit, "motionbricks_reaction_edit")
	list := make(jsondoc.Array, context.temp_allocator)
	append(&list, ..ops)
	motion_ask_set(ask, "label", label)
	motion_ask_set(ask, "ops", list)
	motion_keep(&h.message, "")
	if h.pending == nil {
		h.pending = make([dynamic]^Motion_Ask, ui_allocator())
	}
	motion_queue(&h.pending, ask, merge, true)
	hits_edits_send()
}

@(private = "file")
hits_edits_send :: proc() {
	h := &app.motion.hits
	// A save counts as a change in MotionBricks: the next one is based on it.
	if s := &app.motion; len(h.pending) == 0 || s.waiting[.Hits_Edit] + s.waiting[.Hits_Save] + s.waiting[.Hits] > 0 {
		return
	}
	ask := pop_front(&h.pending)
	motion_ask_set(ask, "baseRevision", motion_number(h.revision))
	motion_send(ask)
}

// Changes fields of a reaction; nil clears one.
@(private = "file")
hits_change :: proc(index: int, label: string, members: ..jsondoc.Member, merge := "") {
	entry := make(jsondoc.Object, context.temp_allocator)
	for member in members {
		jsondoc.set(&entry, member.key, member.value)
	}
	hits_edit(label, {motion_op("change", {"index", motion_number(index)}, {"entry", entry})}, merge != "" ? fmt.tprintf("%s-%d", merge, index) : "")
}

@(private = "file")
hits_history :: proc(tool: string) {
	h := &app.motion.hits
	if hits_editing() {
		// It is for the change on its way.
		h.stepping = tool
		return
	}
	h.stepped = true
	motion_keep(&h.message, "")
	motion_send(hits_ask(.Hits_Edit, tool))
}

@(private = "file")
hits_save :: proc() {
	h := &app.motion.hits
	if h.session == "" || h.read_only {
		return
	}
	h.saving = hits_editing()
	if h.saving || app.motion.waiting[.Hits_Save] > 0 {
		return
	}
	ask := hits_ask(.Hits_Save, "motionbricks_reaction_save")
	if h.document == "" {
		motion_ask_set(ask, "path", hits_path(hits_set_name()))
	}
	motion_send(ask)
}

// The clip chosen in the list: a new reaction, or the chosen one's.
motion_hits_clip_use :: proc(clip: string) {
	h := &app.motion.hits
	of, wanted := h.clip_for.?
	h.clip_for = nil
	if !wanted {
		return
	}
	if of != ADDED {
		hits_change(of, "Choose clip", {"clip", clip}, {"hitMoment", nil}, {"movingExit", nil}, {"end", nil})
		return
	}
	name := motion.clip_name(clip)
	hard := h.strength >= motion.HARD_HIT
	entry := make(jsondoc.Object, context.temp_allocator)
	regions := make(jsondoc.Array, context.temp_allocator)
	append(&regions, motion.REGION_KEYS[h.region])
	jsondoc.set(&entry, "name", name)
	jsondoc.set(&entry, "clip", clip)
	jsondoc.set(&entry, "mode", string(hard ? "hard" : "light"))
	jsondoc.set(&entry, "regions", regions)
	if variant := motion.variant_free(h.reactions, name); variant > 0 {
		jsondoc.set(&entry, "variant", motion_number(variant))
	}
	h.choose_last = true
	hits_edit("Add reaction", {motion_op("add", {"entry", entry})})
}

// The set and the reaction a clip is being chosen for.
motion_hits_clip_key :: proc() -> string {
	h := &app.motion.hits
	of := h.clip_for.? or_else ADDED
	if of < 0 || of >= len(h.reactions) {
		return h.session
	}
	return fmt.tprintf("%s|%s|%d", h.session, h.reactions[of].name, h.reactions[of].variant)
}

// What the clip of a drop or a file is for.
motion_hits_clip_wanted :: proc() -> bool {
	return app.motion.hits.clip_for != nil
}

// A file dropped on the page: for the chosen reaction, else a new one.
motion_hits_drop :: proc() -> bool {
	h := &app.motion.hits
	if h.session == "" || h.read_only {
		return false
	}
	h.clip_for = h.chosen.? or_else ADDED
	return true
}

@(private = "file")
hits_choose_clip :: proc(of: int) {
	app.motion.hits.clip_for = of
	motion_choose()
}

@(private = "file")
hits_select :: proc(index: Maybe(int)) {
	h := &app.motion.hits
	h.chosen, h.clip_for = index, nil
	app.motion.choosing = false
	motion_record_drop(&h.view)
	if at, has := index.?; has && at < len(h.reactions) {
		field_set(&h.name, h.reactions[at].name)
	}
}

@(private = "file")
hits_take_set :: proc(object: jsondoc.Object) {
	h := &app.motion.hits
	before: motion.Reaction
	count := len(h.reactions)
	at, had := h.chosen.?
	if had && at < len(h.reactions) {
		before = h.reactions[at]
		before.name = strings.clone(before.name, context.temp_allocator)
		before.clip = strings.clone(before.clip, context.temp_allocator)
	}
	virtual.arena_free_all(&h.arena)
	allocator := virtual.arena_allocator(&h.arena)
	h.reactions = motion.reactions_read(object, allocator)
	if h.stepped && had {
		h.chosen = motion.reaction_again(h.reactions, before, at, count)
		if h.chosen == nil {
			hits_select(nil)
		} else if of, wanted := h.clip_for.?; wanted && of == at {
			h.clip_for = h.chosen
		}
	}
	h.stepped = false
	h.problems = motion_problems_read(object, allocator)
	h.revision = motion_int(object, "revision")
	motion_keep(&h.document, domain.string_member(object, "document"))
	read_only, _ := jsondoc.get(object, "readOnly")
	h.read_only, _ = read_only.(bool)
	dirty, _ := jsondoc.get(object, "dirty")
	h.dirty, _ = dirty.(bool)
	hits_session_keep()
	if h.choose_last && len(h.reactions) > 0 {
		h.choose_last = false
		hits_select(len(h.reactions) - 1)
	}
	if now, has := h.chosen.?; has {
		if now >= len(h.reactions) {
			hits_select(nil)
		} else if ui.focus != clay.ID("motion-hit-name").id {
			field_set(&h.name, h.reactions[now].name)
		}
	}
}

// Answers about the set. The error is in plain words already.
motion_hits_take :: proc(ask: ^Motion_Ask, object: jsondoc.Object, error: string) {
	s := &app.motion
	h := &s.hits
	if ask.kind == .Hits && ask.tool == "motionbricks_reaction_open" {
		if strings.has_prefix(error, "Unknown tool") {
			h.outdated = true
			return
		}
		motion_keep(&s.error, error)
		mode := domain.string_member(ask.arguments, "mode")
		if error != "" {
			// One that cannot be read is not tried again each time.
			if h.session == "" && mode == "open" && gui_setting(motion_setting(SET_SETTING)) == domain.string_member(ask.arguments, "document") {
				gui_set(motion_setting(SET_SETTING), "")
			}
			return
		}
		hits_opened(object)
		h.alone = mode == "copy" || gui_setting(hits_alone_setting()) != ""
		if h.document != "" {
			gui_set(motion_setting(SET_SETTING), h.document)
		}
		return
	}
	if ask.kind == .Hits && ask.use {
		// The set left with changes not saved.
		if error != "" {
			gui_set(motion_setting_here(OPEN_SETTING), "")
		} else {
			hits_opened(object)
			h.alone = h.document == "" || gui_setting(hits_alone_setting()) != ""
			motion_keep(&h.message, "These are the changes you had not saved.")
		}
		return
	}
	if ask.kind == .Hits_Who {
		hits_who_take(ask.about, object, error)
		return
	}
	if ask.about != h.session {
		return
	}
	if strings.has_prefix(error, "No such reaction session") {
		// Someone closed it: the set is opened again.
		hits_forget()
		return
	}
	#partial switch ask.kind {
	case .Hits:
		if error == "" && !hits_editing() {
			hits_take_set(object)
		} else if error == "" && s.waiting[.Hits_Edit] == 0 {
			h.revision = motion_int(object, "revision")
		}
	case .Hits_Edit:
		motion_keep(&s.error, error)
		if error == "" {
			h.revision = motion_int(object, "revision")
			h.dirty = true
			hits_session_keep()
			motion_keep(&h.undo, domain.string_member(object, "undoLabel"))
			motion_keep(&h.redo, domain.string_member(object, "redoLabel"))
			motion_record_drop(&h.view)
		} else {
			h.saving, h.choose_last, h.stepped = false, false, false
			h.stepping = ""
			for waiting in h.pending {
				motion_ask_free(waiting)
			}
			clear(&h.pending)
		}
		if len(h.pending) == 0 {
			motion_send(hits_ask(.Hits, "motionbricks_reaction_get"))
		}
	case .Hits_Save:
		motion_keep(&s.error, error)
		if error == "" {
			motion_keep(&h.document, domain.string_member(object, "path"))
			gui_set(motion_setting(SET_SETTING), h.document)
			h.dirty = false
			hits_session_keep()
			gui_set(hits_alone_setting(), h.alone ? "alone" : "")
			motion_keep(&h.message, "Saved. Choose who uses it under Characters.")
			motion_send(hits_ask(.Hits, "motionbricks_reaction_get"))
		}
	case .Hits_Play:
		motion_keep(&s.error, error)
		if error == "" {
			motion_record_start(&h.view)
			h.view.record_of = h.revision
		}
	case .Hits_Frames:
		if !h.view.making {
			return
		}
		if error != "" {
			motion_record_drop(&h.view)
			motion_keep(&s.error, error)
			return
		}
		motion_record_take(&h.view, object)
		h.view.figures.bones = h.view.record.bones
		if motion_record_stuck(&h.view) {
			motion_record_drop(&h.view)
			motion_send(hits_ask(.Hits_Play_Stop, "motionbricks_preview_stop"))
			motion_keep(&s.error, MOTION_STUCK)
			return
		}
		if entry := domain.string_member(object, "entry"); entry != "" {
			motion_keep(&h.played, entry)
			h.variant = motion_int(object, "variant")
		}
		if refusal := h.view.record.refusal; refusal != "" {
			motion_keep(&h.played, "")
			motion_keep(&s.error, refusal)
		}
	case .Hits_Use:
		motion_keep(&s.error, error)
		if error == "" {
			motion_keep(&h.message, "Changed in the scene. Save the scene to keep it.")
			// Shown at once: the next look at the scene finds the same.
			properties := domain.object_member(ask.arguments, "properties")
			alone, _ := jsondoc.get(properties, "ReplaceReactions")
			hits_user_set(domain.string_member(ask.arguments, "id"), domain.string_member(properties, "ReactionDocument"), alone.(bool) or_else false)
		}
	}
}

@(private = "file")
hits_opened :: proc(object: jsondoc.Object) {
	h := &app.motion.hits
	session := domain.string_member(object, "session")
	if session != h.session {
		motion_hits_leave()
	}
	motion_keep(&h.session, session)
	h.discarding = false
	hits_select(nil)
	motion_keep(&h.played, "")
	motion_keep(&h.message, "")
	motion_keep(&h.undo, "")
	motion_keep(&h.redo, "")
	hits_take_set(object)
}

// ---- who takes hits this way ----------------------------------------------------------------------

@(private = "file")
hits_user_set :: proc(id, document: string, alone: bool) {
	h := &app.motion.hits
	// None named is MotionBricks' own.
	named := document != "" ? document : motion.SHIPPED_REACTIONS
	for &user in h.users {
		if user.id == id {
			motion_keep(&user.document, named)
			user.alone = alone
			return
		}
	}
	if h.users == nil {
		h.users = make([dynamic]Hits_User, ui_allocator())
	}
	user := Hits_User{alone = alone}
	motion_keep(&user.id, id)
	motion_keep(&user.document, named)
	append(&h.users, user)
}

@(private = "file")
hits_user :: proc(id: string) -> (user: Hits_User, known: bool) {
	for one in app.motion.hits.users {
		if one.id == id {
			return one, true
		}
	}
	return
}

@(private = "file")
hits_who_take :: proc(id: string, object: jsondoc.Object, error: string) {
	s := &app.motion
	h := &s.hits
	// One just changed is known better than by a look from before.
	if error != "" || s.waiting[.Hits_Use] > 0 {
		return
	}
	properties, has := motion_component(object, "MotionBricksSomaCharacter")
	if !has {
		return
	}
	alone, _ := jsondoc.get(properties, "ReplaceReactions")
	hits_user_set(id, domain.string_member(properties, "ReactionDocument"), alone.(bool) or_else false)
	for who in s.characters {
		if user, known := hits_user(who.id); known && user.document == h.document && h.document != motion.SHIPPED_REACTIONS {
			h.alone = user.alone
			break
		}
	}
}

// Gives a character the hits of a set, "" for MotionBricks' own.
@(private = "file")
hits_give :: proc(id, document: string, alone: bool) {
	properties := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&properties, "ReactionDocument", document)
	jsondoc.set(&properties, "ReplaceReactions", alone)
	ask := motion_ask_new(.Hits_Use, "set_component")
	ask.about = strings.clone(app.motion.hits.session, motion_ask_allocator(ask))
	motion_ask_set(ask, "id", id)
	motion_ask_set(ask, "type", string("MotionBricksSomaCharacter"))
	motion_ask_set(ask, "properties", properties)
	motion_send(ask)
}

// ---- trying a blow --------------------------------------------------------------------------------

// Characters in the scene are not needed to try a hit: their model is not known
// here. s&box's Citizen stands in for them.
@(private = "file")
hits_model :: proc() -> string {
	s := &app.motion
	if s.character < len(s.characters) && s.characters[s.character].model != "" {
		return s.characters[s.character].model
	}
	return "models/citizen/citizen.vmdl"
}

// What the page needs of the editor, asked for while it is shown.
motion_hits_ask :: proc() {
	s := &app.motion
	h := &s.hits
	hits_start()
	if s.installed != true || h.outdated {
		return
	}
	if h.session == "" && s.waiting[.Hits] == 0 && s.error == "" {
		if left := gui_setting(motion_setting_here(OPEN_SETTING)); left != "" {
			ask := motion_ask_new(.Hits, "motionbricks_reaction_get")
			ask.use = true
			session, _, name := strings.partition(left, "|")
			field_set(&h.set_name, name)
			motion_ask_set(ask, "session", session)
			motion_send(ask)
			return
		}
		hits_sets_find()
		document := string(motion.SHIPPED_REACTIONS)
		last := gui_setting(motion_setting(SET_SETTING))
		for set in h.sets {
			if set == last {
				document = set
			}
		}
		hits_open(document)
	}
	if h.session == "" {
		return
	}
	if s.waiting[.Hits_Who] == 0 && len(s.characters) > 0 {
		h.looked = (h.looked + 1) % len(s.characters)
		if id := s.characters[h.looked].id; id != "" {
			ask := motion_ask_new(.Hits_Who, "get_game_object")
			ask.about = strings.clone(id, motion_ask_allocator(ask))
			motion_ask_set(ask, "id", id)
			motion_ask_set(ask, "includeComponentProperties", true)
			motion_send(ask)
		}
	}
	v := &h.view
	if v.making && s.waiting[.Hits_Frames] == 0 {
		ask := hits_ask(.Hits_Frames, "motionbricks_preview_frames")
		motion_ask_set(ask, "from", motion_number(len(v.frames)))
		motion_send(ask)
	}
	if model := hits_model(); model != v.rig_model {
		motion_record_drop(v)
		motion_rig_ask(v, model, true)
	}
}

// Changes, steps and the save that wait, whichever page is shown.
motion_hits_send :: proc() {
	h := &app.motion.hits
	if h.session == "" {
		return
	}
	hits_edits_send()
	if h.stepping != "" && !hits_editing() {
		tool := h.stepping
		h.stepping = ""
		hits_history(tool)
	}
	if h.saving && !hits_editing() {
		hits_save()
	}
}

@(private = "file")
hits_playing :: proc() -> bool {
	v := &app.motion.hits.view
	return v.playing || v.making && len(v.frames) == 0
}

@(private = "file")
hits_play :: proc() {
	s := &app.motion
	h := &s.hits
	v := &h.view
	if h.session == "" || h.swapping || hits_editing() || s.waiting[.Hits_Play] > 0 {
		return
	}
	if hits_playing() {
		if len(v.frames) == 0 {
			motion_record_drop(v)
			motion_send(hits_ask(.Hits_Play_Stop, "motionbricks_preview_stop"))
		}
		v.playing, v.seconds = false, 0
		return
	}
	motion_record_drop(v)
	ask := hits_ask(.Hits_Play, "motionbricks_reaction_hit")
	motion_ask_set(ask, "model", hits_model())
	region, side := h.region, h.side
	if at, has := h.chosen.?; has && at < len(h.reactions) {
		r := h.reactions[at]
		motion_ask_set(ask, "entry", r.name)
		motion_ask_set(ask, "variant", motion_number(r.variant))
		motion_ask_set(ask, "mode", string(r.hard ? "hard" : "light"))
		motion_ask_set(ask, "strength", motion_number(clamp(h.strength, r.from, r.to)))
		side = r.side.? or_else side
		if r.regions != {} && region not_in r.regions {
			for one in r.regions {
				region = one
				break
			}
		}
	} else {
		motion_ask_set(ask, "strength", motion_number(h.strength))
	}
	motion_ask_set(ask, "region", motion.REGION_KEYS[region])
	motion_ask_set(ask, "side", motion.SIDE_KEYS[side])
	motion_send(ask)
}

motion_hits_keys :: proc() {
	s := &app.motion
	h := &s.hits
	switch {
	case key_pressed(sdl.K_Z, CTRL + SHIFT), key_pressed(sdl.K_Y, CTRL):
		if h.redo != "" {
			hits_history("motionbricks_reaction_redo")
		}
	case key_pressed(sdl.K_Z, CTRL):
		if h.undo != "" || hits_editing() {
			hits_history("motionbricks_reaction_undo")
		}
	case key_pressed(sdl.K_S, CTRL):
		hits_save()
	case key_pressed(sdl.K_ESCAPE):
		switch {
		case h.clip_for != nil:
			h.clip_for, s.choosing = nil, false
		case h.swapping:
			h.swapping = false
		case h.chosen != nil:
			hits_select(nil)
		}
	case !ui.text_field && key_pressed(sdl.K_SPACE):
		hits_play()
	}
}

// ---- the view -------------------------------------------------------------------------------------

@(private = "file")
hits_places :: proc(v: ^Motion_View) -> (at: [motion.Region][3]f32, known: bool) {
	h := &app.motion.hits
	if !v.has_rig || len(v.rig.rest_positions) == 0 {
		return
	}
	if h.placed != v.rig_model {
		motion_keep(&h.placed, v.rig_model)
		lo, hi := v.rig.rest_positions[0], v.rig.rest_positions[0]
		for p in v.rig.rest_positions {
			lo, hi = linalg.min(lo, p), linalg.max(hi, p)
		}
		mapping, _ := domain.detect_mapping(v.rig.source.skeleton, nil)
		joints := make(map[domain.Role][3]f32, context.temp_allocator)
		for bone, role in mapping.bones {
			if bone >= 0 && bone < len(v.rig.rest_joints) {
				joints[role] = v.rig.rest_joints[bone]
			}
		}
		h.places = motion.region_places(lo, hi, joints)
	}
	return h.places, true
}

// The body stands at rest while a blow is aimed; the played one shows else.
@(private = "file")
hits_aiming :: proc(v: ^Motion_View) -> bool {
	return !v.playing && v.seconds <= 0
}

@(private = "file")
hits_region_under :: proc(v: ^Motion_View, c: Camera3, p: [2]f32) -> (region: motion.Region, hit: bool) {
	places, known := hits_places(v)
	if !known || !hits_aiming(v) {
		return
	}
	nearest := px(16)
	for place, of in places {
		if at, _, visible := project3(c, place); visible && motion.region_seen(of, place, c.pos) {
			if d := linalg.length(p - at); d < nearest {
				nearest, region, hit = d, of, true
			}
		}
	}
	return
}

@(private = "file")
hits_input :: proc(v: ^Motion_View, c: Camera3, over: bool) {
	h := &app.motion.hits
	if over && ui.wheel.y != 0 {
		v.camera.distance = clamp(v.camera.distance * math.pow(0.87, ui.wheel.y), 12, 2000)
		ui.wheel = {}
	}
	if ui.pressed && over {
		v.last, v.press = ui.pointer, ui.pointer
		v.drag = .LSHIFT in sdl.GetModState() || .RSHIFT in sdl.GetModState() ? .Pan : .Orbit
		if region, hit := hits_region_under(v, c, ui.pointer); hit {
			v.drag = .None
			h.region = region
			if at, has := h.chosen.?; has && at < len(h.reactions) && !h.read_only {
				r := &h.reactions[at]
				r.regions ~= {region}
				hits_regions_send(at)
			}
		}
	}
	if v.drag == .None {
		return
	}
	if !ui.down {
		// A click on the played hit goes back to aiming.
		if v.drag == .Orbit && !hits_aiming(v) && linalg.length(ui.pointer - v.press) < px(4) {
			v.playing, v.seconds = false, 0
		}
		v.drag = .None
		return
	}
	move := ui.pointer - v.last
	v.last = ui.pointer
	if v.drag == .Orbit {
		v.camera.yaw -= move.x * 0.008
		v.camera.pitch = clamp(v.camera.pitch + move.y * 0.008, -motion.ORBIT_PITCH_LIMIT, motion.ORBIT_PITCH_LIMIT)
	} else {
		motion.orbit_pan(&v.camera, move, c.focal)
	}
}

@(private = "file")
hits_regions_send :: proc(index: int) {
	hits_change(index, "Choose spots", {"regions", motion.regions_write(app.motion.hits.reactions[index], context.temp_allocator)})
}

@(private = "file")
hits_canvas :: proc() {
	s := &app.motion
	h := &s.hits
	v := &h.view
	t := ui.theme
	id := clay.ID("motion-canvas")
	data := clay.GetElementData(id)
	before := v.playing
	motion_record_step(v)
	if before && !v.playing {
		// Back to the body, to aim the next blow.
		v.seconds = 0
	}
	if data.found && data.boundingBox.width > 1 && data.boundingBox.height > 1 {
		if v.has_rig && !v.framed {
			v.framed = true
			hits_frame_body(v, data.boundingBox)
		}
		// The character walks into the blow: the view goes along.
		if figure, m, shown := motion_played(v); shown && len(figure.joints) > 0 && !hits_aiming(v) {
			at := motion_point(m, figure.joints[0])
			v.camera.target.xy = at.xy
		} else if v.drag != .Pan && v.followed {
			v.camera.target.xy = 0
		}
		v.followed = !hits_aiming(v)
		hits_input(v, motion_camera(v, data.boundingBox), hovered(id))
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Motion_View_Draw{}
	if clay.UI(clay.ID("motion-viewport"))({layout = {sizing = {grow(), grow()}}, backgroundColor = t.viewport, clip = {horizontal = true, vertical = true}}) {
		if clay.UI(id)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
			if clay.UI()({
				layout = {sizing = {fit(), fit()}},
				floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}},
			}) {
				motion_who()
			}
			if clay.UI()({
				layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_3), padding = pad(SPACE_2, SPACE_1)},
				floating = {attachTo = .Parent, attachment = {element = .RightTop, parent = .RightTop}, offset = {-px(SPACE_2), px(SPACE_2)}},
				backgroundColor = t.raised,
				cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			}) {
				turns := [3]f32{0, math.PI / 2, math.PI}
				names := [3]string{"Front", "Side", "Back"}
				for name, i in names {
					if link("motion-hits-look", name, u32(i), SIZE_SMALL) {
						v.camera.yaw, v.camera.pitch = turns[i], 0.05
					}
				}
				if link("motion-hits-all", "Show all", size = SIZE_SMALL) && data.found {
					hits_frame_body(v, data.boundingBox)
				}
			}
			if clay.UI()({
				layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
				floating = {attachTo = .Parent, attachment = {element = .LeftBottom, parent = .LeftBottom}, offset = {px(SPACE_2), -px(SPACE_2)}, pointerCaptureMode = .Passthrough},
				backgroundColor = t.raised,
				cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			}) {
				hint := "Click where the blow lands · drag to look around · wheel to zoom"
				switch {
				case !hits_aiming(v):
					hint = "Click to aim again · drag to look around"
				case h.chosen != nil && !h.read_only:
					hint = "Click the spots this reaction is for · drag to look around"
				}
				label(hint, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

@(private = "file")
hits_frame_body :: proc(v: ^Motion_View, box: clay.BoundingBox) {
	if !v.has_rig || len(v.rig.rest_positions) == 0 {
		return
	}
	lo, hi := v.rig.rest_positions[0], v.rig.rest_positions[0]
	for p in v.rig.rest_positions {
		lo, hi = linalg.min(lo, p), linalg.max(hi, p)
	}
	// Arms held out need no room.
	lo.y, hi.y = max(lo.y, -26), min(hi.y, 26)
	motion.orbit_frame(&v.camera, lo, hi, {box.width, box.height})
}

motion_hits_draw :: proc(box: clay.BoundingBox) {
	h := &app.motion.hits
	v := &h.view
	if box.width <= 1 || box.height <= 1 || !h.started {
		return
	}
	c := motion_camera(v, box)
	motion_draw_floor(v, c)
	if !v.has_rig {
		return
	}
	b: Batch
	b.screen.allocator = context.temp_allocator
	b.uv.allocator = context.temp_allocator
	b.color.allocator = context.temp_allocator
	b.triangles.allocator = context.temp_allocator
	b.material.allocator = context.temp_allocator
	tint := [4]f32{0.8, 0.76, 0.7, 1}
	aiming := hits_aiming(v)
	figure, m, shown := motion_played(v)
	if aiming || !shown {
		figure = {positions = v.rig.rest_positions, normals = v.rig.rest_normals}
		m = 1
	}
	motion_draw_shadow(v, &b, c, &v.rig, figure, m)
	motion_draw_figure(&b, c, &v.rig, figure, m, tint, 0)
	materials := MOTION_MATERIALS
	motion_rasterize(v, box, &b, materials[:])
	places, known := hits_places(v)
	if !aiming || !known {
		return
	}
	marked := bit_set[motion.Region]{h.region}
	side := h.side
	at, editing := h.chosen.?
	any_side := false
	if editing && at < len(h.reactions) {
		marked = h.reactions[at].regions
		sided: bool
		side, sided = h.reactions[at].side.?
		any_side = !sided
	}
	under, on := hits_region_under(v, c, ui.pointer)
	for place, region in places {
		p, _, visible := project3(c, place)
		if !visible || !motion.region_seen(region, place, c.pos) {
			continue
		}
		lit := region in marked
		r := px(on && under == region ? 8 : 6)
		disc(p, r + px(1.5), to_fcolor(ui.theme.background))
		disc(p, r, to_fcolor(lit ? ui.theme.warning : ui.theme.text_muted))
	}
	// The blow, coming in. One for any side has no way to show.
	if any_side {
		return
	}
	aim := h.region
	if editing && marked != {} && aim not_in marked {
		for one in marked {
			aim = one
			break
		}
	}
	way := motion.side_direction(side)
	tip := places[aim] - way * 3
	tail := tip - way * (14 + 22 * h.strength)
	a, _, ok_a := project3(c, tail)
	z, _, ok_z := project3(c, tip)
	if !ok_a || !ok_z || linalg.length(z - a) < px(6) {
		return
	}
	color := to_fcolor(ui.theme.error)
	along := linalg.normalize(z - a)
	across := [2]f32{-along.y, along.x}
	head := min(px(14), linalg.length(z - a) * 0.6)
	stroke(a, z, px(4), color)
	for turn in ([2]f32{-0.7, 0.7}) {
		stroke(z, z - along * head + across * head * turn, px(4), color)
	}
	disc(z, px(2), color)
}

// ---- the panel ------------------------------------------------------------------------------------

motion_hits_header :: proc() {
	s := &app.motion
	h := &s.hits
	open := h.session != ""
	if workbar(open ? hits_set_name() : "") {
		motion_pages()
		motion_actions()
		if button("motion-hits-undo", "Undo", enabled = h.undo != "") {
			hits_history("motionbricks_reaction_undo")
		}
		if button("motion-hits-redo", "Redo", enabled = h.redo != "") {
			hits_history("motionbricks_reaction_redo")
		}
		if button("motion-hits-play", hits_playing() ? "Stop" : "Hit", enabled = open && !s.no_model && len(h.reactions) > 0 && !h.swapping) {
			hits_play()
		}
		if hovered(clay.ID("motion-hits-play")) {
			tooltip(hits_playing() ? "Stop · Space" : h.chosen != nil ? "Try this reaction · Space" : "Hit the character as set, and see which reaction plays · Space", .Regular)
		}
		if button("motion-hits-save", s.waiting[.Hits_Save] > 0 ? "Saving…" : "Save", .Primary, enabled = open && !h.read_only && h.dirty && s.waiting[.Hits_Save] == 0) {
			hits_save()
		}
	}
	status := h.message
	if open && h.dirty {
		status = status == "" ? "Not saved yet" : fmt.tprintf("%s Not saved yet.", status)
	}
	switch {
	case s.waiting[.Import] > 0:
		status = "Bringing the motion onto MotionBricks' skeleton…"
	case s.waiting[.Compile] > 0:
		status = "Compiling the model…"
	case h.view.making && len(h.view.frames) == 0:
		status = "Making the hit… the first time takes a little longer."
	case hits_playing() && h.played != "":
		status = fmt.tprintf("Playing %s", hits_label(h.played, h.variant))
	}
	work_status(status, s.connection == .Connected ? "Connected to the s&box editor" : "Not connected")
}

@(private = "file")
hits_label :: proc(name: string, variant: int) -> string {
	return variant > 0 ? fmt.tprintf("%s · %d", name, variant + 1) : name
}

motion_hits_body :: proc() {
	s := &app.motion
	h := &s.hits
	t := ui.theme
	installed, known := s.installed.?
	if h.session == "" || h.swapping {
		if clay.UI()({
			layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
		}) {
			switch {
			case h.swapping:
				hits_swap()
			case s.connection != .Connected && !known:
				heading("Not connected to the s&box editor")
				muted(s.problem, SIZE_SMALL)
			case known && !installed:
				heading("This project has no MotionBricks")
				muted("Add MotionBricks to the project, then connect again.", SIZE_SMALL)
			case h.outdated:
				heading("Update MotionBricks in this project")
				muted("Its version cannot edit hit reactions yet.", SIZE_SMALL)
			case:
				muted("Opening the hit reactions…")
			}
		}
		return
	}
	if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
		hits_canvas()
		if clay.UI(clay.ID("motion-side"))(mesh_dock()) {
			at, chosen := h.chosen.?
			switch {
			case s.several != "":
				motion_several()
			case s.choosing && h.clip_for != nil:
				section_label(h.clip_for == ADDED ? "A clip for the new reaction" : "Another clip")
				motion_clip_list()
			case chosen && at < len(h.reactions):
				hits_reaction(at)
			case:
				hits_overview()
			}
		}
	}
	hits_strip()
}

// Choosing another set, or starting one.
@(private = "file")
hits_swap :: proc() {
	h := &app.motion.hits
	t := ui.theme
	heading("Hit reactions of your own")
	name := strings.trim_space(field_text(&h.set_name))
	if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
		_ = field("motion-hits-name", &h.set_name, "Name, such as Zombie", width = 240)
		if button("motion-hits-new", "New set", .Primary, enabled = name != "") {
			hits_open(hits_path(name), "new")
			return
		}
		if button("motion-hits-copy", "Copy this one", enabled = name != "" && h.document != "") {
			hits_open(h.document, "copy")
			return
		}
		if button("motion-hits-cancel", "Cancel") {
			h.swapping = false
		}
	}
	muted("A new set adds to MotionBricks' own hits. A copy starts with all of them, to change.", SIZE_SMALL)
	muted("Or open one that is there already:", SIZE_SMALL)
	if clay.UI(clay.ID("motion-hits-sets"))({
		layout = {sizing = {fixed(323), clay.SizingFit({max = px(240)})}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		for path, i in h.sets {
			eid := clay.ID("motion-hits-set", u32(i))
			focused := focusable(eid)
			if clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
				hits_open(path)
				return
			}
			decl := list_row(eid, path == h.document)
			decl.border = action_focus(focused)
			if clay.UI(eid)(decl) {
				shipped := path == motion.SHIPPED_REACTIONS
				label(shipped ? "MotionBricks' own" : strings.trim_suffix(path[strings.last_index_byte(path, '/') + 1:], motion.REACTIONS_ENDING), t.text, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

@(private = "file")
hits_sides :: proc(id: string, side: ^motion.Side) -> bool {
	at := int(side^)
	if segmented(id, motion.SIDE_NAMES_LIST[:], &at) {
		side^ = motion.Side(at)
		return true
	}
	return false
}

@(private = "file")
hits_overview :: proc() {
	s := &app.motion
	h := &s.hits
	t := ui.theme
	if column(SPACE_2) {
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				heading(hits_set_name())
			}
			if h.dirty {
				if link("motion-hits-discard", "Discard…", size = SIZE_SMALL) {
					h.discarding = true
				}
			} else if !motion_hits_unsettled() && link("motion-hits-swap", "Use another…", size = SIZE_SMALL) {
				hits_swap_open()
			}
		}
		if h.discarding && h.dirty {
			label("Throw away everything that is not saved? This cannot be undone.", t.text, SIZE_SMALL)
			if row() {
				if button("motion-hits-discard-yes", "Discard", enabled = !motion_hits_unsettled()) {
					hits_discard()
					return
				}
				if button("motion-hits-discard-no", "Keep") {
					h.discarding = false
				}
			}
		}
		if h.read_only {
			muted("These hits came with MotionBricks and cannot be changed.", SIZE_SMALL)
			if button("motion-hits-own", "Make your own…", .Primary) {
				hits_swap_open()
			}
		}
		section_label("The blow")
		changed := false
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label("Lands on", t.text_muted, SIZE_SMALL)
			}
			label(motion.REGION_NAMES[h.region], t.text, SIZE_SMALL)
		}
		changed |= hits_sides("motion-hits-side", &h.side)
		percent := h.strength * 100
		if scrub("motion-hits-strength", h.strength >= motion.HARD_HIT ? "Strength (%) · hard" : "Strength (%) · light", &percent, 1, 0, 100) {
			h.strength, changed = percent / 100, true
		}
		if changed {
			motion_record_drop(&h.view)
		}
		if h.played != "" {
			muted(fmt.tprintf("Last played: %s", hits_label(h.played, h.variant)), SIZE_SMALL)
		}
		shown := 0
		for r in h.reactions {
			shown += h.all || motion.reaction_at(r, h.region) ? 1 : 0
		}
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				section_label(h.all ? fmt.tprintf("All reactions (%d)", shown) : fmt.tprintf("%s (%d)", motion.REGION_NAMES[h.region], shown))
			}
			if link("motion-hits-every", h.all ? "Only this spot" : "Show all", size = SIZE_SMALL) {
				h.all = !h.all
			}
		}
		if button("motion-hits-add", "Add reaction…", enabled = !h.read_only) {
			hits_choose_clip(ADDED)
			return
		}
		for r, i in h.reactions {
			if !h.all && !motion.reaction_at(r, h.region) {
				continue
			}
			eid := clay.ID("motion-hits-row", u32(i))
			focused := focusable(eid)
			if clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
				hits_select(i)
				return
			}
			// Those the blow could meet as it is set.
			fits := motion.reaction_fits(r, h.region, h.side, h.strength)
			decl := list_row(eid, false, .TopToBottom)
			decl.border = action_focus(focused)
			if clay.UI(eid)(decl) {
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2)}}) {
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(hits_label(r.name, r.variant), fits || h.all ? t.text : t.text_muted, SIZE_SMALL, wrap = .None)
					}
					if side, sided := r.side.?; sided && !h.all {
						label(motion.SIDE_NAMES_LIST[int(side)], t.text_muted, SIZE_SMALL, wrap = .None)
					}
					if clay.UI()({layout = {sizing = {fixed(32), fit()}}}) {
						label(r.hard ? "Hard" : "Light", r.hard ? t.warning : t.text_muted, SIZE_SMALL, wrap = .None)
					}
				}
				if h.all {
					label(motion.reaction_text(r, context.temp_allocator), t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
		}
		if len(h.reactions) == 0 {
			muted("Add a clip of someone taking a hit. You can also drop the file here.", SIZE_SMALL)
		}
		hits_characters()
		hits_problems()
	}
}

@(private = "file")
hits_swap_open :: proc() {
	h := &app.motion.hits
	h.swapping = true
	field_set(&h.set_name, "")
	hits_sets_find()
}

@(private = "file")
hits_problems :: proc() {
	h := &app.motion.hits
	// An empty set says how to go on above.
	if len(h.problems) == 0 || len(h.reactions) == 0 {
		return
	}
	section_label("To do")
	for problem in h.problems {
		if row(SPACE_1) {
			glyph(.Warning, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(problem, ui.theme.text_muted, SIZE_SMALL)
			}
		}
	}
}

// Gives the set to a character of the scene.
@(private = "file")
hits_characters :: proc() {
	s := &app.motion
	h := &s.hits
	t := ui.theme
	section_label("Characters")
	scene := 0
	for who in s.characters {
		scene += who.id != "" ? 1 : 0
	}
	switch {
	case scene == 0:
		muted("Put a MotionBricks character in the scene to give it these hits.", SIZE_SMALL)
		return
	case h.document == "" || h.dirty:
		muted("Save first, then choose who takes hits this way.", SIZE_SMALL)
		return
	}
	shipped := h.document == motion.SHIPPED_REACTIONS
	ready := s.waiting[.Hits_Use] == 0
	if !shipped {
		if row(SPACE_2) {
			if checkbox("motion-hits-alone", &h.alone, enabled = ready) {
				gui_set(hits_alone_setting(), h.alone ? "alone" : "")
				for who in s.characters {
					if user, known := hits_user(who.id); known && user.document == h.document {
						hits_give(who.id, h.document, h.alone)
					}
				}
			}
			label("Without MotionBricks' own hits", t.text, SIZE_SMALL)
		}
	}
	for who, i in s.characters {
		if who.id == "" {
			continue
		}
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(who.name, t.text, SIZE_SMALL, wrap = .None)
			}
			if user, known := hits_user(who.id); known && user.document == h.document {
				label("Uses it", t.success, SIZE_SMALL, wrap = .None)
				if !shipped && link("motion-hits-stop", "Stop", u32(i), SIZE_SMALL) && ready {
					hits_give(who.id, "", false)
				}
			} else if button("motion-hits-use", "Use", enabled = ready, index = u32(i)) {
				hits_give(who.id, shipped ? "" : h.document, !shipped && h.alone)
			}
		}
	}
}

@(private = "file")
hits_reaction :: proc(at: int) {
	h := &app.motion.hits
	t := ui.theme
	r := &h.reactions[at]
	editable := !h.read_only
	if link("motion-hit-back", "All reactions", size = SIZE_SMALL) {
		hits_select(nil)
		return
	}
	if editable {
		if field("motion-hit-name", &h.name, "Name") {
			if name := strings.trim_space(field_text(&h.name)); name != "" && name != r.name {
				variant := motion.variant_free(h.reactions, name, at)
				hits_change(at, "Rename reaction", {"name", name}, {"variant", variant > 0 ? jsondoc.Value(motion_number(variant)) : nil}, merge = "name")
				r.name, r.variant = strings.clone(name, virtual.arena_allocator(&h.arena)), variant
			}
		}
	} else {
		section_label(hits_label(r.name, r.variant))
	}
	label(fmt.tprintf("Clip: %s", motion.clip_name(r.clip)), t.text_muted, SIZE_SMALL)
	if button("motion-hit-clip", "Change clip…", enabled = editable) {
		hits_choose_clip(at)
		return
	}
	hard := r.hard ? 1 : 0
	if segmented("motion-hit-mode", {"Light", "Hard"}, &hard, enabled = editable) {
		r.hard = hard == 1
		if r.hard {
			r.bend_knees = false
			hits_change(at, "Make it hard", {"mode", string("hard")}, {"bendKnees", nil})
		} else {
			r.walk_on = nil
			hits_change(at, "Make it light", {"mode", string("light")}, {"movingExit", nil})
		}
	}
	muted(r.hard ? "The whole body takes it, with a step." : "It plays over what the character is doing.", SIZE_SMALL)
	section_label("Lands on")
	for region in motion.Region {
		if u32(region) % 2 == 1 {
			continue
		}
		if row(SPACE_2) {
			for one in ([2]motion.Region{region, motion.Region(int(region) + 1)}) {
				if clay.UI()({layout = {sizing = {clay.SizingPercent(0.48), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
					on := one in r.regions
					if checkbox("motion-hit-region", &on, enabled = editable, index = u32(one)) {
						r.regions ~= {one}
						hits_regions_send(at)
					}
					label(motion.REGION_NAMES[one], t.text, SIZE_SMALL, wrap = .None)
				}
			}
		}
	}
	if r.regions == {} && len(r.others) == 0 {
		muted("None chosen: it is for anywhere.", SIZE_SMALL)
	}
	section_label("Comes from")
	from := 0
	if side, sided := r.side.?; sided {
		from = int(side) + 1
	}
	if segmented("motion-hit-side", {"Any", "Front", "Back", "Left", "Right"}, &from, enabled = editable) {
		r.side = from == 0 ? nil : motion.Side(from - 1)
		hits_change(at, "Choose side", {"direction", from == 0 ? string("any") : motion.SIDE_KEYS[motion.Side(from - 1)]})
	}
	section_label("When")
	low, high := r.from * 100, r.to * 100
	if scrub("motion-hit-from", "From strength (%)", &low, 1, 0, high, enabled = editable) {
		r.from = low / 100
		hits_change(at, "Change strength", {"minStrength", motion_number(r.from)}, merge = "from")
	}
	if scrub("motion-hit-to", "To strength (%)", &high, 1, low, 100, enabled = editable) {
		r.to = high / 100
		hits_change(at, "Change strength", {"maxStrength", motion_number(r.to)}, merge = "to")
	}
	if scrub("motion-hit-weight", "How often (1 is normal)", &r.weight, 0.1, 0.1, 10, enabled = editable) {
		hits_change(at, "Change how often", {"weight", motion_number(r.weight)}, merge = "weight")
	}
	section_label("Moments in the clip")
	length := motion_clip_seconds(r.clip)
	for moment in motion.Moment {
		if moment == .Walk_On && !r.hard {
			continue
		}
		seconds := motion.reaction_moment(r^, moment, length)
		lo, hi := motion.moment_range(r^, moment, length)
		// Without the clip's length there is nothing to measure in.
		if scrub("motion-hit-moment", MOMENT_TEXTS[moment], &seconds, 1.0 / 30, lo, hi, u32(moment), editable && length > 0) {
			hits_moment_set(at, moment, seconds)
		}
	}
	if !r.hard {
		if row(SPACE_2) {
			if checkbox("motion-hit-knees", &r.bend_knees, enabled = editable) {
				hits_change(at, "Bend knees", {"bendKnees", r.bend_knees})
			}
			label("Bend the knees", t.text, SIZE_SMALL)
		}
	}
	hits_problems()
	if button("motion-hit-remove", "Remove reaction", enabled = editable) {
		hits_edit("Remove reaction", {motion_op("remove", {"index", motion_number(at)})})
		// Gone at once: a change of another before the answer counts without it.
		left := make([]motion.Reaction, len(h.reactions) - 1, virtual.arena_allocator(&h.arena))
		copy(left, h.reactions[:at])
		copy(left[at:], h.reactions[at + 1:])
		h.reactions = left
		hits_select(nil)
	}
}

@(private = "file", rodata)
MOMENT_TEXTS := [motion.Moment]string{.Hit = "Blow lands (s)", .Walk_On = "When moving, walks on (s)", .End = "Ends (s)"}
@(private = "file", rodata)
MOMENT_NAMES := [motion.Moment]string{.Hit = "Blow", .Walk_On = "Walks on", .End = "End"}
@(private = "file", rodata)
MOMENT_FIELDS := [motion.Moment]string{.Hit = "hitMoment", .Walk_On = "movingExit", .End = "end"}

@(private = "file")
hits_moment_set :: proc(at: int, moment: motion.Moment, seconds: f32) {
	r := &app.motion.hits.reactions[at]
	switch moment {
	case .Hit:
		r.hit = seconds
	case .Walk_On:
		r.walk_on = seconds
	case .End:
		r.end = seconds
	}
	hits_change(at, "Change moment", {MOMENT_FIELDS[moment], motion_number(seconds)}, merge = MOMENT_FIELDS[moment])
}

// Under the view: the played hit to look at again, and the chosen reaction's
// clip with its moments to drag.
@(private = "file")
hits_strip :: proc() {
	h := &app.motion.hits
	t := ui.theme
	at, chosen := h.chosen.?
	chosen &&= at < len(h.reactions)
	played := len(h.view.frames) > 0
	if !chosen && !played {
		h.dragging, h.scrubbing = nil, false
		return
	}
	if clay.UI(clay.ID("motion-hits-panel"))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {top = 1}},
	}) {
		if played {
			hits_playback()
		}
		if chosen {
			hits_moments(at)
		}
	}
}

@(private = "file")
hits_lane :: proc(id: clay.ElementId, height: f32) -> (box: clay.BoundingBox, decl: clay.ElementDeclaration) {
	t := ui.theme
	if data := clay.GetElementData(id); data.found {
		box = data.boundingBox
	}
	if box.width <= 0 {
		// Drawn once its width is known, next frame.
		ui.again = true
	}
	return box, {
		layout = {sizing = {grow(), fixed(height)}},
		backgroundColor = t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border, width = clay.BorderOutside(1)},
		clip = {horizontal = true, vertical = true},
	}
}

@(private = "file")
hits_playback :: proc() {
	h := &app.motion.hits
	v := &h.view
	t := ui.theme
	id := clay.ID("motion-hits-playback")
	box, decl := hits_lane(id, 20)
	length := motion_record_seconds(v)
	if ui.pressed && hovered(id) {
		h.scrubbing = true
	}
	if h.scrubbing && box.width > 0 {
		v.playing = false
		// A little over nothing: the played character shows, not the one at rest.
		v.seconds = clamp((ui.pointer.x - box.x) / box.width * length, 0.001, length)
	}
	if !ui.down {
		h.scrubbing = false
	}
	if clay.UI(id)(decl) {
		if box.width > 0 && length > 0 {
			bar(0, 0, box.width * v.seconds / length, box.height, t.selection, 51)
			bar(box.width * v.seconds / length - 1, 0, px(2), box.height, t.accent_text, 53)
			tag(px(SPACE_2), (box.height - px(line_height(SIZE_SMALL))) / 2, hits_playing() ? "Playing" : "Drag to look at the hit again", t.text_muted, 52)
		}
	}
}

@(private = "file")
hits_moments :: proc(at: int) {
	h := &app.motion.hits
	t := ui.theme
	r := h.reactions[at]
	id := clay.ID("motion-hits-moments")
	box, decl := hits_lane(id, 40)
	length := motion_clip_seconds(r.clip)
	side := px(SPACE_3)
	per_second := max(box.width - 2 * side, 1) / max(length, 0.1)
	if ui.pressed && hovered(id) && !h.read_only && length > 0 {
		nearest := px(8)
		for moment in motion.Moment {
			// Walking on is at the end until it is set, and has no flag.
			if moment == .Walk_On && (!r.hard || r.walk_on == nil) {
				continue
			}
			if d := abs(ui.pointer.x - box.x - side - motion.reaction_moment(r, moment, length) * per_second); d < nearest {
				nearest, h.dragging = d, moment
			}
		}
	}
	if moment, dragging := h.dragging.?; dragging {
		if !ui.down {
			h.dragging = nil
		} else {
			lo, hi := motion.moment_range(r, moment, length)
			seconds := clamp((ui.pointer.x - box.x - side) / per_second, lo, hi)
			if abs(seconds - motion.reaction_moment(r, moment, length)) > 0.002 {
				hits_moment_set(at, moment, seconds)
			}
		}
	}
	if clay.UI(id)(decl) {
		if box.width <= 0 || length <= 0 {
			return
		}
		line := px(line_height(SIZE_SMALL))
		end := motion.reaction_moment(r, .End, length)
		bar(side, px(4), length * per_second, box.height - px(8), t.surface, 51)
		bar(side, px(4), end * per_second, box.height - px(8), t.raised, 52)
		colors := [motion.Moment]clay.Color{.Hit = t.error, .Walk_On = t.success, .End = t.text_muted}
		for moment in motion.Moment {
			if moment == .Walk_On && (!r.hard || r.walk_on == nil) {
				continue
			}
			x := side + motion.reaction_moment(r, moment, length) * per_second
			name := MOMENT_NAMES[moment]
			width := text_width(name, .Regular, pxu(SIZE_SMALL))
			bar(x - px(1.5), px(2), px(3), box.height - px(4), colors[moment], 54)
			// The name goes to the side that has room.
			text_x := x + px(SPACE_1) + px(2)
			if text_x + width > box.width - px(SPACE_1) {
				text_x = x - width - px(SPACE_1) - px(2)
			}
			// The end has its own name on the same place.
			if moment == .Walk_On && abs(end - motion.reaction_moment(r, moment, length)) * per_second < width + px(SPACE_4) + text_width(MOMENT_NAMES[.End], .Regular, pxu(SIZE_SMALL)) {
				continue
			}
			tag(text_x, (box.height - line) / 2, name, t.text, 55)
		}
	}
}
