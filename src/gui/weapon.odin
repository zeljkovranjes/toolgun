package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../adapters"
import "../domain"
import weapon "../domain/weapon"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Weapon Importer's window: a weapon file read, analysed and fitted to
// the Citizen's or the Human's hands, previewed textured in first and third
// person, with its grips and first-person eye placed by hand, and baked into
// a project. The same request as `toolgun weapon`; every read and bake runs
// in the use cases on a job.

// What a weapon job takes and gives. Open reads and fits the weapon and the
// preview's data; Bake opens it the same way and bakes it into the project.
Weapon_Job :: struct {
	request: usecases.Weapon_Open_Request,
	session: ^usecases.Weapon_Session,
	preview: usecases.Weapon_Preview,
	bake:    usecases.Weapon_Bake_Request,
	baked:   usecases.Weapon_Bake_Result,
	// The weapon's own sounds, read for the test.
	sounds:  Weapon_Audio,
	// The stock animations a download installed.
	stock:   []string,
	// Attach reads the models of the request's attachments for these places.
	mounts:  weapon.Attach_Mounts,
	parts:   usecases.Weapon_Parts,
	// The attachments' own shot sounds, read by Open and Attach.
	shots:   []Attach_Sound,
}

Weapon_Page :: enum {
	Weapon,
	Grip,
	Stats,
	Attach,
	Sounds,
	Icon,
	Animations,
	Materials,
	Skins,
	Export,
}

WEAPON_PAGES := [Weapon_Page]string {
	.Weapon     = "Weapon",
	.Grip       = "Grip",
	.Stats      = "Stats",
	.Attach     = "Attachments",
	.Sounds     = "Sounds",
	.Icon       = "Icon",
	.Animations = "Animations",
	.Materials  = "Materials",
	.Skins      = "Skins",
	.Export     = "Export",
}

// The eye's fields: position (inches, X forward, Y left, Z up), angles
// (pitch, yaw, roll in degrees) and the horizontal field of view.
Weapon_Eye_Field :: enum {
	X,
	Y,
	Z,
	Pitch,
	Yaw,
	Roll,
	Fov,
}

// What decides a fit: a change to any of these reads the weapon again.
Weapon_Key :: struct {
	// Which choice of a file it is: one opened again is read again.
	chosen:    u64,
	path:      string,
	character: int,
	type:      int,
	hold:      int,
	setup:     int,
	files:     int,
}

Weapon_State :: struct {
	started:    bool,
	path:       string,
	// The setup of the weapon opened from the project's list.
	reopened:   string,
	character:  int,
	// 0 the analysis's pick, else the type (Weapon_Type + 1) or holdtype.
	type:       int,
	hold:       int,
	name:       Field,
	// The name as Toolgun filled it in; "" for one that was typed.
	name_read:  string,
	project:    Field,
	// The project as Toolgun filled it in, and the last one taken in
	// (project_follow).
	filled:     string,
	seen:       int,
	folder:     Field,
	page:       int,
	clip_filter: Field,
	clip_selected: int,
	clip_indices: [dynamic]int,
	analysis_closed, type_closed, hold_closed, size_closed: bool,
	opening:    ^Job,
	shown:      ^Job,
	// Counts the reads shown. What is made or filled from one keeps its
	// number: a job's address is used again.
	read_count: int,
	shown_key:  Weapon_Key,
	opening_key: Weapon_Key,
	baking:     ^Job,
	baked:      ^Job,
	// The stock animation download, and what it said.
	stocking:   ^Job,
	stock_note: string,
	// The setup carried into the next read once grips were moved here (the
	// shown session's, as JSON), and how many edits it holds.
	setup_text: string,
	setup_edits: int,
	// The first-person eye: placed by hand, or the automatic pick shown.
	eye:        [Weapon_Eye_Field]Field,
	eye_manual: bool,
	// The eye and its width as they were read, to know what is changed by
	// hand; "" for none yet.
	eye_read:   string,
	fov_read:   string,
	// Counts the weapons chosen.
	chosen:     u64,
	fov_manual: bool,
	// The session the automatic eye was last filled from.
	eye_for:    int,
	// The weapon's offset fields, and the read they were filled from.
	offset:     [6]Field,
	offset_for: int,
	// The Size row's length field (inches), and the read it was filled from.
	length:     Field,
	size_for:   int,
	// The stat sheet's fields, and the read they were filled from; once
	// one is edited, the stats set by hand go with every later read.
	stat_fields: [weapon.Weapon_Stat]Field,
	stats_for:   int,
	stats_edited: bool,
	stats:       weapon.Weapon_Stats,
	stats_set:   bit_set[weapon.Weapon_Stat],
	// The same for the weapon's pictures and category.
	listing_edited: bool,
	thumbnail:   weapon.Thumbnail,
	category:    string,
	// The same for its third-person files, each change a read of its own.
	character_edits: int,
	character_files_use: weapon.Character_Files,
	character_files: [dynamic]string,
	attach:      Attach_State,
	sounds:      Sounds_State,
	skins:       Skins_State,
	last_tick:  u64,
}

WEAPON_PROJECT_SETTING :: "weapon_project"

weapon_open_window :: proc() {
	s := &app.weapon
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Weapon, "toolgun · Weapon Importer", size, {760, 520}) {
		return
	}
	if windows[.Weapon].focus == 0 {
		windows[.Weapon].focus = clay.ID("weapon-choose").id
	}
	if s.started {
		return
	}
	context.allocator = windows[.Weapon].ctx.allocator
	s.started = true
	project_fill(&s.project, &s.filled, project_for_tool(WEAPON_PROJECT_SETTING))
	field_set(&s.eye[.Fov], "90")
}

weapon_window_closed :: proc() {
	s := &app.weapon
	weapon_view_release()
	weapon_attach_drop()
	job_drop(&s.opening)
	job_drop(&s.shown)
	job_drop(&s.baking)
	job_drop(&s.baked)
	job_drop(&s.stocking)
	s^ = {}
}

weapon_busy :: proc() -> bool {
	s := &app.weapon
	return jobs_busy(s.opening, s.baking, s.stocking, s.attach.reading) || weapon_view_busy() || weapon_shot_pending()
}

// Opens a weapon file, once the one before may go.
weapon_open_file :: proc(path: string) {
	if !model_open_waits(.Weapon, path, weapon_current(), weapon_open_file) {
		weapon_choose_file(path)
	}
}

@(private = "file")
weapon_current :: proc() -> string {
	s := &app.weapon
	return s.reopened != "" ? s.reopened : s.path
}

// Opens a weapon file in the window, dropping what the last one set.
weapon_choose_file :: proc(path: string) {
	s := &app.weapon
	if s.path != "" {
		// They were for the weapon before. Set in an empty window, they are
		// for this one.
		s.type, s.hold = 0, 0
		field_set(&s.folder, "")
	}
	s.path = strings.clone(path, ui.ctx.allocator)
	s.chosen += 1
	s.reopened = ""
	s.eye_read, s.fov_read = "", ""
	// The last one shown would give this one its name, and so its files.
	job_drop(&s.opening)
	job_drop(&s.shown)
	s.setup_text, s.setup_edits = "", 0
	s.eye_manual, s.fov_manual = false, false
	s.eye_for = 0
	s.stats_edited, s.stats_set = false, {}
	s.listing_edited, s.thumbnail, s.category = false, {}, ""
	s.character_edits, s.character_files_use = 0, .Auto
	clear(&s.character_files)
	weapon_attach_clear()
	s.sounds.eject_for, s.sounds.fields_for = 0, 0
	s.skins.shown, s.skins.fields_for = 0, 0
	field_set(&s.name, "")
	s.name_read = ""
	field_set(&s.clip_filter, "")
	s.clip_selected = 0
	job_drop(&s.baked)
	windows[.Weapon].again = true
}

weapon_dialog_answer :: proc(purpose: Dialog, paths: []string) {
	s := &app.weapon
	if len(paths) == 0 {
		return
	}
	#partial switch purpose {
	case .Weapon_File:
		weapon_open_file(paths[0])
	case .Weapon_Clips:
		weapon_character_files_add(paths)
	case .Weapon_Attach_Sound, .Weapon_Attach_Lens, .Weapon_Attach_Image, .Weapon_Attach_Ramp:
		weapon_attach_take_file(purpose, paths[0])
	case .Weapon_Attachment:
		weapon_attach_add_files(paths)
	case .Weapon_Sound:
		weapon_sound_choose(s.sounds.action, paths)
	case .Weapon_Effect:
		weapon_effect_choose(s.sounds.effect, paths[0])
	case .Weapon_Skin_Image, .Weapon_Skin_Folder:
		weapon_skin_add_files(paths)
	case .Weapon_Picture:
		weapon_picture_choose(paths[0])
	case .Weapon_Project:
		field_set(&s.project, paths[0])
		gui_set(WEAPON_PROJECT_SETTING, paths[0])
	}
	windows[.Weapon].again = true
}

// A weapon made before: its file, with the name and the folder it went to, so
// that the settings kept there are found.
@(private = "file")
weapon_reopen :: proc(row: ^domain.Project_Model_Row) {
	if row != nil {
		weapon_open_saved(row.asset)
	}
}

@(private = "file")
weapon_open_saved :: proc(asset: string) {
	s := &app.weapon
	if model_open_waits(.Weapon, asset, weapon_current(), weapon_open_saved) {
		return
	}
	row := model_setup_row(asset)
	if row == nil {
		return
	}
	weapon_choose_file(row.path)
	// It has its own.
	s.type, s.hold = 0, 0
	field_set(&s.name, row.name)
	field_set(&s.folder, row.folder)
	field_set(&s.project, project_directory())
	s.reopened = strings.clone(row.asset, ui.ctx.allocator)
}

// What another weapon would lose, for the project's list: everything set by
// hand that was not baked.
weapon_list_changes :: proc() -> string {
	s := &app.weapon
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprint(&b, s.setup_edits, s.character_edits, s.stats_set, s.stats, s.type, s.hold)
	if s.listing_edited {
		fmt.sbprint(&b, "", s.category, s.thumbnail)
	}
	if s.attach.edited {
		fmt.sbprint(&b, "", s.attach.list)
	}
	// An eye that an earlier bake placed by hand is no change.
	eye := s.eye_manual ? weapon_eye_text() : ""
	if eye != s.eye_read {
		fmt.sbprint(&b, " eye", eye)
	}
	if fov := field_text(&s.eye[.Fov]); s.fov_read != "" && fov != s.fov_read {
		fmt.sbprint(&b, " fov", fov)
	}
	return strings.to_string(b)
}

@(private = "file")
weapon_eye_text :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for k in Weapon_Eye_Field.X ..= Weapon_Eye_Field.Roll {
		fmt.sbprint(&b, field_text(&app.weapon.eye[k]), "")
	}
	return strings.to_string(b)
}

weapon_list_jobs :: proc() -> domain.Hand_Edits_At {
	s := &app.weapon
	at := model_list_at(nil, s.baking, s.baked)
	// The file is read again for many a setting: what counts is the choice.
	at.opened = s.chosen
	return at
}

// The session shown, or nil.
weapon_session :: proc() -> ^usecases.Weapon_Session {
	s := &app.weapon
	if s.shown == nil || !s.shown.ok {
		return nil
	}
	return s.shown.weapon.session
}

// ---- jobs -------------------------------------------------------------------------------------

weapon_job_run :: proc(job: ^Job, s: usecases.Services) {
	w := &job.weapon
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Weapon_Open:
		w.session, job.error = usecases.weapon_open(s, w.request)
		if job.error == "" {
			w.preview = usecases.weapon_preview_load(s, w.session, engine.path)
			w.sounds = weapon_audio_load(s, w.request.path, &w.session.setup)
			w.shots = weapon_attach_sounds_load(s, w.session.setup.attachments[:])
		}
		job.ok = job.error == ""
	case .Weapon_Bake:
		w.session, job.error = usecases.weapon_open(s, w.request)
		if job.error == "" {
			w.bake.engine = engine.path
			w.baked, job.error = usecases.weapon_bake(s, w.session, w.bake)
		}
		job.ok = job.error == ""
	case .Weapon_Attach:
		list := w.request.attachments.? or_else nil
		w.parts = usecases.weapon_parts_load(s, list, w.mounts)
		w.shots = weapon_attach_sounds_load(s, list)
		job.ok = true
	case .Weapon_Stock:
		w.stock, job.error = usecases.weapon_stock_install(s, w.bake.project)
		job.ok = job.error == ""
	}
}

// Shows the name a weapon got, unless one was typed.
@(private = "file")
weapon_name_fill :: proc(session: ^usecases.Weapon_Session) {
	s := &app.weapon
	if name := strings.trim_space(field_text(&s.name)); name == "" || name == s.name_read {
		field_set(&s.name, session.setup.name)
		s.name_read = strings.clone(session.setup.name, ui.ctx.allocator)
	}
}

@(private = "file")
weapon_key :: proc() -> Weapon_Key {
	s := &app.weapon
	return {s.chosen, s.path, s.character, s.type, s.hold, s.setup_edits, s.character_edits}
}

// The read the window would make: the file, the character, the type and
// holdtype chosen, the grips moved here and the eye placed by hand. A
// first read also looks for an earlier bake's setup in the project.
weapon_request :: proc(job: ^Job, for_bake: bool) -> usecases.Weapon_Open_Request {
	s := &app.weapon
	// A name nobody typed can still be numbered, for a project or folder chosen
	// since that has another weapon of that name.
	name := strings.trim_space(field_text(&s.name))
	r := usecases.Weapon_Open_Request {
		path      = job_text(job, s.path),
		character = weapon.Character_Kind(s.character),
		name      = job_text(job, name == s.name_read ? "" : name),
		setup_text = job_text(job, s.setup_text),
	}
	if s.type > 0 {
		r.type = weapon.Weapon_Type(s.type - 1)
	}
	if s.hold > 0 {
		r.hold_type = s.hold
	}
	if s.stats_edited {
		r.stats_reset, r.stats, r.stats_set = true, s.stats, s.stats_set
	}
	r.attachments = weapon_attach_request(job)
	if s.character_edits > 0 {
		r.character_files_use = s.character_files_use
		r.character_files = job_strings(job, s.character_files[:])
	}
	if s.listing_edited {
		r.thumbnail = weapon.Thumbnail{job_text(job, s.thumbnail.image), s.thumbnail.views}
		r.category = job_text(job, s.category)
	}
	if s.setup_text == "" || for_bake {
		r.project = job_text(job, weapon_project())
		r.folder = job_text(job, strings.trim_space(field_text(&s.folder)))
	}
	if for_bake {
		eye, angles, fov, ok := weapon_eye_values()
		if ok && s.eye_manual {
			r.eye_position, r.eye_angles = eye, angles
		} else if !s.eye_manual {
			r.eye_reset = true
		}
		if ok && s.fov_manual {
			r.eye_fov = fov
		}
	}
	return r
}

@(private = "file")
weapon_poll :: proc() {
	s := &app.weapon
	if s.opening != nil && job_done(s.opening) {
		job_drop(&s.shown)
		s.shown, s.opening = s.opening, nil
		s.read_count += 1
		s.shown_key = s.opening_key
		// Stats edited while it was read.
		if session := weapon_session(); session != nil {
			if s.stats_edited {
				session.setup.stats, session.setup.stats_set = s.stats, s.stats_set
			}
			if s.listing_edited {
				session.setup.thumbnail, session.setup.category = s.thumbnail, s.category
			}
			// A gun is no rig to start another tool with, whatever bones it has.
			project_model_opened(s.path, bones = false)
		}
	}
	if s.path != "" && s.opening == nil && (s.shown == nil || weapon_key() != s.shown_key) {
		job := job_new(.Weapon_Open)
		job.engine = app.engine
		job.weapon.request = weapon_request(job, false)
		s.opening_key = weapon_key()
		s.opening_key.path = s.path
		s.opening = job_go(job)
	}
	weapon_attach_poll()
	// The automatic eye fills the fields until one is set by hand. While the
	// weapon just chosen is read, the one shown is still the one before.
	if session := weapon_session(); session != nil && s.eye_for != s.read_count && s.shown_key.chosen == s.chosen {
		s.eye_for = s.read_count
		switch {
		case s.eye_manual:
		case session.setup.eye_manual:
			// An earlier bake's setup placed it by hand: it stays so.
			weapon_eye_set(session.setup.eye_position, session.setup.eye_angles)
			s.eye_read = strings.clone(weapon_eye_text(), ui.ctx.allocator)
		case:
			weapon_eye_fill_auto()
		}
		if !s.fov_manual {
			field_set(&s.eye[.Fov], presenters.short_number(session.setup.eye_fov > 1 ? session.setup.eye_fov : weapon.EYE_DEFAULT_FOV))
			s.fov_read = strings.clone(field_text(&s.eye[.Fov]), ui.ctx.allocator)
		}
		weapon_name_fill(session)
	}
	if s.baking != nil && job_done(s.baking) {
		job_drop(&s.baked)
		s.baked, s.baking = s.baking, nil
		if w := &s.baked.weapon; s.baked.ok {
			// Another weapon can have been opened meanwhile.
			if w.request.path == s.path {
				weapon_name_fill(w.session)
			}
			project := w.bake.project
			if strings.equal_fold(filepath.ext(project), ".sbproj") {
				project = filepath.dir(project)
			}
			project_model_wrote(fmt.tprintf("%s/Assets/%s", project, w.baked.model), bones = false)
		}
	}
	if s.stocking != nil && job_done(s.stocking) {
		job := s.stocking
		s.stocking = nil
		if job.ok {
			s.stock_note = fmt.aprintf("%d stock animations installed.", len(job.weapon.stock), allocator = ui.ctx.allocator)
			// Read again: the weapon's style now plays them.
			s.shown_key = {}
		} else {
			s.stock_note = strings.clone(job.error, ui.ctx.allocator)
		}
		job_drop(&job)
	}
	// Another project was opened in Toolgun.
	if !weapon_busy() {
		if _, changed := project_follow(&s.seen); changed {
			project_fill(&s.project, &s.filled, project_for_tool(WEAPON_PROJECT_SETTING))
		}
	}
}

// The eye's fields from the automatic pick (or the file's camera).
weapon_eye_fill_auto :: proc() {
	s := &app.weapon
	session := weapon_session()
	if session == nil {
		return
	}
	// A weapon alone has no eye to pick: the fields read zero, not empty,
	// so the bake is not held back by them.
	values: [6]f32
	if session.has_eye {
		angles := weapon.eye_angles(session.eye_auto.rot)
		values = {session.eye_auto.pos.x, session.eye_auto.pos.y, session.eye_auto.pos.z, angles.x, angles.y, angles.z}
	}
	for v, i in values {
		field_set(&s.eye[Weapon_Eye_Field(i)], presenters.short_number(v))
	}
}

// The eye as the fields hold it; ok is false while one does not read.
weapon_eye_values :: proc() -> (position, angles: weapon.Vec3, fov: f32, ok: bool) {
	s := &app.weapon
	values: [Weapon_Eye_Field]f32
	for &f, k in s.eye {
		v, read := strconv.parse_f32(strings.trim_space(field_text(&f)))
		if !read {
			return
		}
		values[k] = v
	}
	if values[.Fov] < 30 || values[.Fov] > 130 {
		return
	}
	return {values[.X], values[.Y], values[.Z]}, {values[.Pitch], values[.Yaw], values[.Roll]}, values[.Fov], true
}

// Sets the eye by hand (a drag in the preview, a field typed).
weapon_eye_set :: proc(position, angles: weapon.Vec3) {
	s := &app.weapon
	values := [6]f32{position.x, position.y, position.z, angles.x, angles.y, angles.z}
	for v, i in values {
		field_set(&s.eye[Weapon_Eye_Field(i)], presenters.short_number(v))
	}
	s.eye_manual = true
	windows[.Weapon].again = true
}

weapon_eye_reset :: proc() {
	s := &app.weapon
	s.eye_manual, s.fov_manual = false, false
	weapon_eye_fill_auto()
	if session := weapon_session(); session != nil {
		field_set(&s.eye[.Fov], presenters.short_number(weapon.EYE_DEFAULT_FOV))
	}
	windows[.Weapon].again = true
}

// Moves a grip's contact on the weapon (canonical inches) and reads the
// weapon again with it, the hand placed there by hand.
weapon_grip_move :: proc(support: bool, delta: weapon.Vec3) {
	session := weapon_session()
	if session == nil {
		return
	}
	setup := &session.setup
	g := &setup.primary
	if support {
		sup, has := &setup.support.?
		if !has {
			return
		}
		g = sup
	}
	g.contact += delta
	g.manual, g.pose = true, nil
	weapon_setup_changed()
}

// Grips back to the analysis's own.
weapon_grips_reset :: proc() {
	session := weapon_session()
	if session == nil {
		return
	}
	setup := &session.setup
	setup.primary.manual, setup.primary.pose = false, nil
	if a, ok := weapon.primary_grip(session.analysis, setup).?; ok {
		setup.primary.contact, setup.primary.normal, setup.primary.axis = a.surface.contact, a.surface.normal, a.surface.axis
	}
	if sup, has := &setup.support.?; has {
		sup.manual, sup.pose = false, nil
		if a, ok := session.analysis.support.?; ok {
			sup.contact, sup.normal, sup.axis = a.surface.contact, a.surface.normal, a.surface.axis
		}
	}
	weapon_setup_changed()
}

// The shown setup, as edited, carried into the next read.
weapon_setup_changed :: proc() {
	s := &app.weapon
	session := weapon_session()
	if session == nil {
		return
	}
	s.setup_text = weapon.setup_to_json(&session.setup, ui.ctx.allocator)
	s.setup_edits += 1
	windows[.Weapon].again = true
}

weapon_project :: proc() -> string {
	return strings.trim_space(field_text(&app.weapon.project))
}

// Why Bake cannot run yet; "" when it can.
weapon_blocked :: proc() -> string {
	s := &app.weapon
	switch {
	case s.path == "":
		return "Choose a weapon file (FBX, GLB or glTF)."
	case s.shown == nil:
		return "Reading the weapon…"
	case !s.shown.ok:
		return "The weapon could not be read."
	case weapon_project() == "":
		return "Choose the project the weapon goes in (Export)."
	}
	if _, _, _, ok := weapon_eye_values(); !ok {
		return "An eye field does not read as a number (FOV is 30 to 130)."
	}
	return ""
}

weapon_bake_start :: proc() {
	s := &app.weapon
	if s.baking != nil || weapon_blocked() != "" {
		return
	}
	job := job_new(.Weapon_Bake)
	job.engine = app.engine
	job.weapon.request = weapon_request(job, true)
	job.weapon.bake = {project = job.weapon.request.project, folder = job.weapon.request.folder}
	gui_set(WEAPON_PROJECT_SETTING, weapon_project())
	s.baking = job_go(job)
	windows[.Weapon].again = true
}

// The command that bakes as the window would.
weapon_command :: proc() -> string {
	s := &app.weapon
	c := presenters.Weapon_Command {
		path      = s.path,
		project   = weapon_project(),
		folder    = strings.trim_space(field_text(&s.folder)),
		character = weapon.Character_Kind(s.character),
	}
	if session := weapon_session(); session != nil {
		name := strings.trim_space(field_text(&s.name))
		if name != "" && name != weapon.safe_name(s.path, context.temp_allocator) {
			c.name = name
		}
	}
	if s.type > 0 {
		c.type = weapon.Weapon_Type(s.type - 1)
	}
	if s.hold > 0 {
		c.hold = s.hold
	}
	if session := weapon_session(); session != nil {
		setup := &session.setup
		c.arms_off = !setup.export_first_person && weapon.first_person_arms_missing(session.analysis, setup)
		c.stats, c.stats_set = setup.stats, setup.stats_set
		c.thumbnail, c.category = setup.thumbnail, setup.category
		c.attachments, c.attachments_set = setup.attachments[:], s.attach.edited
		c.sounds, c.effects, c.skins = setup.sounds, setup.effects, setup.skins[:]
		if e, has := setup.eject.?; has && e.manual {
			c.eject = e.canonical
		}
		if setup.type == .Throwable && setup.throw_manual {
			c.throw = setup.throw_kind
		}
		c.character_files_use, c.character_files = setup.character_files_use, setup.character_files[:]
		if setup.ik.weapon_offset.pos != {} {
			c.offset = setup.ik.weapon_offset.pos
		}
		if angles := weapon.eye_angles(setup.ik.weapon_offset.rot); angles != {} {
			c.offset_angles = angles
		}
		if setup.primary.manual {
			c.hand_right = setup.primary.contact
		}
		if sup, has := setup.support.?; has && sup.manual {
			c.hand_left = sup.contact
		}
	}
	if eye, angles, fov, ok := weapon_eye_values(); ok {
		if s.eye_manual {
			c.eye, c.eye_angles = eye, angles
		}
		if s.fov_manual {
			c.fov = fov
		}
	}
	return presenters.weapon_command(c)
}

// ---- the window -------------------------------------------------------------------------------

weapon_frame :: proc() {
	s := &app.weapon
	weapon_poll()
	weapon_shot_drive()
	now := sdl.GetTicks()
	delta := f32(now - s.last_tick) / 1000
	s.last_tick = now
	if !ui.dragging && ui.dropped != "" {
		switch strings.to_lower(filepath.ext(ui.dropped), context.temp_allocator) {
		case ".png", ".jpg", ".jpeg":
			if s.page == int(Weapon_Page.Skins) && weapon_session() != nil {
				weapon_skin_add_files({ui.dropped})
				break
			}
			// A picture is the weapon's thumbnail.
			weapon_picture_choose(ui.dropped)
			s.page = int(Weapon_Page.Icon)
		case ".bvh", ".vmd", ".anm", ".an5", ".cba":
			// Motion with no weapon in it.
			weapon_character_files_add({ui.dropped})
			s.page = int(Weapon_Page.Animations)
		case:
			if weapon.attach_sound_fits(ui.dropped) {
				// A sound is no weapon: it is a part's shot on that page, else
				// the weapon's own.
				if s.page == int(Weapon_Page.Attach) {
					weapon_attach_take_file(.Weapon_Attach_Sound, ui.dropped)
				} else if weapon_session() != nil {
					weapon_sounds_drop(len(ui.drops) > 0 ? ui.drops[:] : {ui.dropped})
					s.page = int(Weapon_Page.Sounds)
				}
				break
			}
			if session := weapon_session(); session != nil && s.page == int(Weapon_Page.Attach) && weapon.is_firearm(session.setup.type) {
				weapon_attach_add_files({ui.dropped})
				break
			}
			weapon_open_file(ui.dropped)
		}
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Weapon_File)
	case key_pressed(sdl.K_F, CTRL):
		if !weapon_source_docked() {
			s.page = int(Weapon_Page.Animations)
		}
		focus_on(clay.ID("weapon-clip-filter"))
		s.clip_filter.anchor, s.clip_filter.cursor = 0, len(s.clip_filter.text)
	case key_pressed(sdl.K_E, CTRL):
		s.page = int(Weapon_Page.Export)
		focus_on(clay.ID("weapon-project"))
	case key_pressed(sdl.K_RETURN, CTRL) || key_pressed(sdl.K_KP_ENTER, CTRL):
		weapon_bake_start()
	}
	t := ui.theme
	if clay.UI(clay.ID("weapon-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		weapon_header()
		if workspace_width() >= 1104 && weapon_session() != nil {
			work_tree_toggle()
		}
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if row, shown := model_list_dock(.Weapon, s.reopened, s.path == ""); shown {
				weapon_reopen(row)
			} else if weapon_source_docked() {
				weapon_source_panel(weapon_session())
			}
			if row, shown := model_list_main(.Weapon, s.reopened, s.path == ""); shown {
				weapon_reopen(row)
			} else {
				weapon_view_panel(delta)
			}
			weapon_pages()
		}
	}
}

@(private = "file")
weapon_header :: proc() {
	s := &app.weapon
	blocked := weapon_blocked()
	busy := s.baking != nil
	command := weapon_command()
	work_command(command)
	if key_pressed(sdl.K_C, CTRL + SHIFT) {
		copy_text(command)
	}
	detail := weapon_summary_line()
	switch {
	case busy:
		work_status("Baking…", detail)
	case s.opening != nil:
		work_status(s.shown == nil ? "Reading model…" : "Updating fit…", detail)
	case s.stocking != nil:
		work_status("Downloading animations…", detail)
	case blocked != "":
		work_status(blocked, detail)
	case s.baked != nil && !s.baked.ok:
		work_status("Bake failed. See Export for details.", detail, .Error)
	case s.baked != nil:
		work_status(fmt.tprintf("Baked %s", presenters.plural(len(s.baked.weapon.baked.files), "file", "files")), detail)
	case:
		work_status("", detail)
	}
	if workbar(s.path) {
		if button("weapon-choose", "Open…") {
			dialog_open_file(.Weapon_File)
		}
		model_list_button(.Weapon)
		if button("weapon-bake", busy ? "Baking…" : "Bake", .Primary, enabled = blocked == "" && !busy) {
			weapon_bake_start()
		}
		if hovered(clay.ID("weapon-choose")) {
			tooltip("Open model · Ctrl+O", .Regular)
		} else if hovered(clay.ID("weapon-bake")) {
			tooltip(blocked == "" ? "Bake · Ctrl+Enter" : blocked, .Regular)
		}
	}
}

@(private = "file")
weapon_summary_line :: proc() -> string {
	session := weapon_session()
	if session == nil {
		return ""
	}
	setup := &session.setup
	return fmt.tprintf("%s · %.1f in · %s", weapon.weapon_type_label(setup.type), weapon.analysis_length(session.analysis), WEAPON_CHARACTERS[app.weapon.character])
}

HOLD_NAMES := [8]string{"", "Pistol", "Rifle", "Shotgun", "Item", "Fists", "Melee", "Launcher"}
WEAPON_CHARACTERS := [2]string{"Citizen", "Human"}

// On narrower windows the file and its clips move to their inspector tabs.
@(private)
weapon_source_docked :: proc() -> bool {
	return workspace_width() >= 1104 && !ui.hide_tree && weapon_session() != nil && !model_list_docked(.Weapon)
}

@(private = "file")
weapon_source_panel :: proc(session: ^usecases.Weapon_Session) {
	t := ui.theme
	if clay.UI(clay.ID("weapon-source"))({
		layout = {sizing = {fixed(240), grow()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.divider, width = {right = 1}},
	}) {
		section_label("Source")
		path_line("weapon-path", app.weapon.path, t.text)
		if clay.UI(clay.ID("weapon-file-details"))({
			layout = {sizing = {grow(), clay.SizingFit({max = ui.height * 0.36})}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			weapon_analysis(session)
		}
		divider()
		weapon_clip_browser(session, true)
	}
}

@(private = "file")
weapon_pages_width :: proc() -> f32 {
	return workspace_width() >= 1280 ? 320 : 280
}

@(private = "file")
weapon_pages :: proc() {
	s := &app.weapon
	t := ui.theme
	if clay.UI(clay.ID("weapon-pages"))({
		layout = {sizing = {fixed(weapon_pages_width()), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.divider, width = {left = 1}},
	}) {
		// Two rows of them: one is too narrow for every name.
		names := [len(Weapon_Page)]string{"File", "Grip", "Stats", "Attach", "Sounds", "Icon", "Clips", "Materials", "Skins", "Export"}
		HALF :: len(Weapon_Page) / 2
		for half in 0 ..< 2 do if clay.UI()({
			layout = {sizing = {grow(), fixed(28)}, padding = {left = pxu(SPACE_1), right = pxu(SPACE_1)}},
		}) {
			for i in half * HALF ..< (half + 1) * HALF {
				name := names[i]
				id := clay.ID("weapon-page", u32(i))
				focused := focusable(id)
				if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE)) {
					s.page = i
					focus_on(id)
				}
				if focused {
					if key_pressed(sdl.K_LEFT) {
						s.page = max(0, i - 1)
						focus_on(clay.ID("weapon-page", u32(s.page)))
					} else if key_pressed(sdl.K_RIGHT) {
						s.page = min(len(Weapon_Page) - 1, i + 1)
						focus_on(clay.ID("weapon-page", u32(s.page)))
					}
				}
				active := s.page == i
				if clay.UI(id)({
					layout = {sizing = {clay.SizingGrow({min = text_width(name, .Semibold, pxu(SIZE_SMALL)) + px(SPACE_2)}), grow()}, childAlignment = {x = .Center, y = .Center}},
					backgroundColor = active ? t.selection : hovered(id) ? t.hover : clay.Color{},
					border = action_focus(focused),
				}) {
					label(name, active ? t.text : t.text_muted, SIZE_SMALL, active ? .Semibold : .Regular, .None)
				}
			}
		}
		if clay.UI(clay.ID("weapon-page-body", u32(s.page)))({
			layout = {sizing = {grow(), grow()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			weapon_state_banner()
			switch Weapon_Page(s.page) {
			case .Weapon:
				weapon_page_weapon()
			case .Grip:
				weapon_page_grip()
			case .Stats:
				weapon_page_stats()
			case .Attach:
				weapon_page_attach()
			case .Sounds:
				weapon_page_sounds()
			case .Icon:
				weapon_page_icon()
			case .Animations:
				weapon_page_animations()
			case .Materials:
				weapon_page_materials()
			case .Skins:
				weapon_page_skins()
			case .Export:
				weapon_page_export()
			}
		}
	}
}

@(private = "file")
weapon_state_banner :: proc() {
	s := &app.weapon
	if s.opening == nil && s.shown != nil && !s.shown.ok {
		if banner(.Error) {
			glyph(.Error)
			banner_body("weapon-error", s.shown.error)
		}
	}
}

@(private = "file")
weapon_page_weapon :: proc() {
	s := &app.weapon
	t := ui.theme
	session := weapon_session()
	if !weapon_source_docked() {
		section_label("Source")
		if s.path != "" {
			path_line("weapon-path", s.path, t.text)
		} else {
			muted("Drop an FBX, GLB or glTF file.", SIZE_SMALL)
		}
	}
	if row() {
		label("Name", t.text_muted, SIZE_SMALL, wrap = .None)
		_ = field("weapon-name", &s.name, "File name")
	}
	if row() {
		label("Character", t.text_muted, SIZE_SMALL, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		names := WEAPON_CHARACTERS
		_ = segmented("weapon-character", names[:], &s.character)
	}
	if disclosure("weapon-type-section", "Type", &s.type_closed) {
		labels := [13]string{"Auto", "Pistol", "Revolver", "Rifle", "SMG", "Shotgun", "Sniper Rifle", "Launcher", "Melee", "Throwable", "Item", "Fists", "Custom"}
		choice_grid("weapon-type", labels[:], &s.type, 3)
		if session != nil {
			muted(fmt.tprintf("Detected %s · %.0f%%", weapon.weapon_type_label(session.analysis.type.type), session.analysis.type.confidence * 100), SIZE_SMALL)
		}
		if session != nil && session.setup.type == .Throwable {
			setup := &session.setup
			label("When it is thrown", t.text_muted, SIZE_SMALL, wrap = .None)
			kinds: [len(weapon.Throw_Kind)]string
			for names, kind in weapon.THROW_KINDS {
				kinds[int(kind)] = names[1]
			}
			kind := int(setup.throw_kind)
			choice_grid("weapon-throw", kinds[:], &kind, 3)
			if kind != int(setup.throw_kind) {
				setup.throw_kind, setup.throw_manual = weapon.Throw_Kind(kind), true
				weapon_setup_changed()
			}
		}
	}
	if disclosure("weapon-hold-section", "Holdtype", &s.hold_closed) {
		labels := HOLD_NAMES
		labels[0] = "Auto"
		choice_grid("weapon-hold", labels[:], &s.hold, 4)
		if session != nil && s.hold == 0 {
			muted(fmt.tprintf("Using %s", HOLD_NAMES[weapon.effective_hold_type(&session.setup)]), SIZE_SMALL)
		}
		if session != nil && len(session.holds) > 1 {
			parts := make([dynamic]string, 0, len(session.holds), context.temp_allocator)
			for h in session.holds {
				append(&parts, fmt.tprintf("%s %.1f", HOLD_NAMES[h.hold], h.score))
			}
			muted(fmt.tprintf("Fit: %s", strings.join(parts[:], ", ", context.temp_allocator)), SIZE_SMALL)
		}
	}
	if session != nil {
		if disclosure("weapon-size-section", "Scale", &s.size_closed) {
			weapon_size_row(session)
		}
		if !weapon_source_docked() {
			weapon_analysis(session)
		}
		weapon_checks(session)
	}
}

@(private = "file")
weapon_analysis :: proc(session: ^usecases.Weapon_Session) {
	if disclosure("weapon-analysis", "Geometry", &app.weapon.analysis_closed) {
		a := session.analysis
		rows := [][]string {
			{"Length", fmt.tprintf("%.1f in", weapon.analysis_length(a))},
			{"Scale", fmt.tprintf("%.4g", a.scale)},
			{"Triangles", fmt.tprintf("%d · %d weapon", weapon.triangle_count(a.asset.mesh), len(a.weapon_triangles))},
			{"Bones", fmt.tprintf("%d · %d arms", len(a.asset.skeleton.bones), a.arm_count)},
			{"Clips", fmt.tprint(len(a.asset.clips))},
		}
		key_values(rows, label_width = 68)
		muted(a.orientation.reason, SIZE_SMALL)
		for p in a.parts {
			muted(fmt.tprintf("%s: %s (%.0f%%)", weapon.part_kind_name(p.kind), p.bone, p.confidence * 100), SIZE_SMALL)
		}
	}
}

// The weapon's size: its length typed in, a scale slider around the
// automatic size, Auto, and what the automatic size is measured against.
// Each change reads the weapon again at the new size, hands, grip points,
// eye and attachments with it, and the preview follows.
@(private = "file")
weapon_size_row :: proc(session: ^usecases.Weapon_Session) {
	s := &app.weapon
	t := ui.theme
	a := session.analysis
	setup := &session.setup
	// The length at the setup's scale: a change shows before its read lands.
	per_scale := weapon.analysis_length(a) / max(a.scale, 1e-6)
	length := per_scale * setup.scale
	if s.size_for != s.read_count {
		s.size_for = s.read_count
		if v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.length))); !ok || abs(v - length) > 0.05 {
			field_set(&s.length, fmt.tprintf("%.1f", length))
		}
	}
	if column(SPACE_2) {
		if row(SPACE_2) {
			label("Length", t.text_muted, SIZE_SMALL, wrap = .None)
			typed, ok := strconv.parse_f32(strings.trim_space(field_text(&s.length)))
			if field("weapon-length", &s.length, "in", invalid = !ok || typed < 1 || typed > 1000, width = 72) {
				typed, ok = strconv.parse_f32(strings.trim_space(field_text(&s.length)))
				if ok && typed >= 1 && typed <= 1000 && per_scale > 1e-6 {
					weapon_scale_set(setup, typed / per_scale)
				}
			}
			label(fmt.tprintf("in · %.3g×", setup.scale), t.text_muted, SIZE_SMALL, .Mono, .None)
		}
		// Half to twice the automatic size, even steps of size along it.
		auto := a.auto_scale > 1e-6 ? a.auto_scale : 1
		at := clamp((math.log2(setup.scale / auto) + 1) / 2, 0, 1)
		if row(SPACE_2) {
			if v, changed := slider("weapon-scale", at); changed {
				weapon_scale_set(setup, auto * math.pow(2, v * 2 - 1))
				field_set(&s.length, fmt.tprintf("%.1f", per_scale * setup.scale))
			}
			if button("weapon-scale-auto", "Auto", enabled = setup.scale_manual) {
				setup.scale_manual = false
				weapon_setup_changed()
			}
		}
		if setup.scale_manual {
			muted(fmt.tprintf("Auto: %.3g · %s", a.auto_scale, a.auto_scale_reason), SIZE_SMALL)
		} else {
			muted(fmt.tprintf("Automatic: %s.", a.scale_reason), SIZE_SMALL)
		}
		fits := [2]string{"Real-world size", "Fit to character"}
		fit := int(setup.scale_fit)
		if segmented("weapon-scale-fit", fits[:], &fit) {
			setup.scale_fit = weapon.Scale_Fit(fit)
			weapon_setup_changed()
		}
	}
}

// The weapon set to a scale by hand, the placements made by hand moved
// with it, and read again.
weapon_scale_set :: proc(setup: ^weapon.Weapon_Setup, scale: f32) {
	if !(scale > 1e-4) || abs(scale - setup.scale) <= 1e-5 * setup.scale {
		return
	}
	weapon.setup_rescale(setup, scale / setup.scale)
	setup.scale, setup.scale_manual = scale, true
	weapon_setup_changed()
}

// Rows of choices, columns at a time, one of them chosen.
choice_grid :: proc(id: string, labels: []string, selected: ^int, columns: int) {
	t := ui.theme
	if column(SPACE_1) {
		for first := 0; first < len(labels); first += columns {
			if row(SPACE_1) {
				for i in first ..< min(first + columns, len(labels)) {
					cell := clay.ID(id, u32(i))
					focused := focusable(cell)
					if clicked(cell) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE)) {
						selected^ = i
						focus_on(cell)
					}
					on := i == selected^
					if clay.UI(cell)({
						layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, childAlignment = {x = .Center, y = .Center}},
						backgroundColor = on ? t.selection : (hovered(cell) ? t.hover : t.raised),
						border = action_focus(focused),
					}) {
						label(labels[i], on ? t.text : t.text_muted, SIZE_SMALL, on ? .Semibold : .Regular, .None)
					}
				}
			}
		}
	}
}

@(private = "file")
weapon_checks :: proc(session: ^usecases.Weapon_Session) {
	shown := 0
	for c in session.checks {
		if c.severity != .Ok {
			shown += 1
		}
	}
	if shown == 0 {
		return
	}
	divider()
	if column(SPACE_2) {
		section_label("Checks")
		for c in session.checks {
			g: Glyph
			switch c.severity {
			case .Ok:
				continue
			case .Info:
				g = .Info
			case .Warning:
				g = .Warning
			case .Error:
				g = .Error
			}
			if row() {
				glyph(g, SIZE_SMALL)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(fmt.tprintf("%s: %s", c.name, c.message), ui.theme.text, SIZE_SMALL)
				}
			}
		}
	}
}

@(private = "file")
weapon_page_grip :: proc() {
	t := ui.theme
	session := weapon_session()
	if session == nil {
		muted("Open a model to edit the hand pose.")
		return
	}
	setup := &session.setup
	if column(SPACE_2) {
		section_label("Hands")
		body(presenters.weapon_grip_text(session))
		muted("Drag the handles in third-person view.", SIZE_SMALL)
	}
	divider()
	grip_row :: proc(name: string, g: weapon.Grip_Setup, source: string) {
		t := ui.theme
		if column(SPACE_1) {
			if row() {
				label(name, t.text, SIZE_BODY, .Semibold, .None)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				muted(g.manual ? "Manual" : "Auto", SIZE_SMALL)
			}
			label(fmt.tprintf("%.1f   %.1f   %.1f in", g.contact.x, g.contact.y, g.contact.z), t.text_muted, SIZE_SMALL, .Mono, .None)
			if source != "" {
				muted(fmt.tprintf("Pose: %s", source), SIZE_SMALL)
			}
		}
	}
	grip_row("Firing hand", setup.primary, session.has_grip ? session.grip.right_source : "")
	if sup, has := setup.support.?; has {
		grip_row("Support hand", sup, session.has_grip ? session.grip.left_source : "")
	}
	if row() {
		label("Use support hand", t.text, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		support := setup.use_support_hand
		if toggle("weapon-support", &support) {
			setup.use_support_hand = support
			weapon_setup_changed()
		}
	}
	if row() {
		label("Index finger on trigger", t.text, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		trigger := setup.index_on_trigger
		if toggle("weapon-trigger", &trigger) {
			setup.index_on_trigger = trigger
			weapon_setup_changed()
		}
	}
	if weapon.first_person_arms_missing(session.analysis, setup) {
		if row() {
			label("Add first-person arms", t.text, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			arms := setup.export_first_person
			if toggle("weapon-arms", &arms) {
				setup.export_first_person = arms
				weapon_setup_changed()
			}
		}
		if text := presenters.weapon_arms_text(session); text != "" {
			muted(text, SIZE_SMALL)
		}
	}
	manual := setup.primary.manual
	if sup, has := setup.support.?; has {
		manual ||= sup.manual
	}
	if button("weapon-grips-reset", "Reset grips", enabled = manual) {
		weapon_grips_reset()
	}
	divider()
	weapon_offset_fields(setup)
	if session.has_grip && len(session.grip.notes) > 0 {
		divider()
		for note in session.grip.notes {
			muted(note, SIZE_SMALL)
		}
	}
}

// What the weapon does in game: every stat of its type, starting at the
// numbers of s&box's own weapon of the type. An edit counts at once, in the
// test as in the next bake.
@(private = "file")
weapon_page_stats :: proc() {
	s := &app.weapon
	t := ui.theme
	session := weapon_session()
	if session == nil {
		muted("Open a model to set its stats.")
		return
	}
	setup := &session.setup
	section_label("Stats")
	if !weapon.stats_apply(setup.type) {
		muted("An item has no attack. Choose another type under File to give it stats.", SIZE_SMALL)
		return
	}
	if setup.type == .Throwable && setup.throw_kind != .Explode {
		muted("s&box has none of its own to start from.", SIZE_SMALL)
	} else {
		muted(fmt.tprintf("Starts with the numbers of s&box's own %s.", weapon.stats_stock_name(setup.type)), SIZE_SMALL)
	}
	values := weapon.setup_stats(setup)
	stock := weapon.stats_stock(setup.type, setup.throw_kind)
	if s.stats_for != s.read_count {
		s.stats_for = s.read_count
		for v, stat in values {
			field_set(&s.stat_fields[stat], presenters.stat_text(stat, v))
		}
	}
	for info, stat in weapon.STATS {
		if !weapon.stat_applies(setup.type, setup.throw_kind, stat) {
			continue
		}
		name, unit := weapon.stat_label(setup.type, setup.throw_kind, stat)
		by_hand := stat in setup.stats_set
		if row(SPACE_2) {
			label(name, by_hand ? t.text : t.text_muted, SIZE_SMALL, by_hand ? .Semibold : .Regular, .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if info.kind == .Switch {
				on := values[stat] > 0
				if toggle(fmt.tprintf("weapon-stat-%s", info.key), &on) {
					weapon_stat_edit(setup, stat, on ? 1 : 0, stock[stat])
				}
			} else {
				read :: proc(f: ^Field, info: weapon.Stat_Info) -> (f32, bool) {
					v, ok := strconv.parse_f32(strings.trim_space(field_text(f)))
					return v, ok && v >= info.low && v <= info.high
				}
				f := &s.stat_fields[stat]
				_, ok := read(f, info)
				if field(fmt.tprintf("weapon-stat-%s", info.key), f, presenters.stat_text(stat, stock[stat]), invalid = !ok, width = 72) {
					if v, valid := read(f, info); valid {
						weapon_stat_edit(setup, stat, v, stock[stat])
					}
				}
			}
			if clay.UI()({layout = {sizing = {fixed(42), fit()}}}) {
				label(unit, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
	if button("weapon-stats-reset", "Reset stats", enabled = setup.stats_set != {}) {
		setup.stats_set = {}
		weapon_stats_edited(setup)
		s.stats_for = 0
	}
	divider()
	rate, kill := presenters.weapon_stats_summary(setup)
	muted(rate, SIZE_SMALL)
	muted(kill, SIZE_SMALL)
	if setup.type != .Throwable && !weapon_testing() && button("weapon-stats-test", "Test it") {
		weapon_test_open()
	}
}

// A stat set by hand; one put back at its type's number follows it again.
weapon_stat_edit :: proc(setup: ^weapon.Weapon_Setup, stat: weapon.Weapon_Stat, value, stock: f32) {
	weapon.stat_set(setup, stat, value)
	if stat == .Damage && setup.type == .Melee && .Heavy_Damage not_in setup.stats_set {
		// It follows the damage.
		field_set(&app.weapon.stat_fields[.Heavy_Damage], presenters.stat_text(.Heavy_Damage, weapon.setup_stats(setup)[.Heavy_Damage]))
	}
	if abs(setup.stats[stat] - stock) < 1e-6 {
		setup.stats_set -= {stat}
	}
	weapon_stats_edited(setup)
}

@(private = "file")
weapon_stats_edited :: proc(setup: ^weapon.Weapon_Setup) {
	s := &app.weapon
	s.stats_edited, s.stats, s.stats_set = true, setup.stats, setup.stats_set
	windows[.Weapon].again = true
}

// Keep the same filter and keyboard selection when the clip list moves
// between the source dock and the Clips tab.
@(private = "file")
weapon_clip_browser :: proc(session: ^usecases.Weapon_Session, docked: bool) {
	s := &app.weapon
	t := ui.theme
	clips := session.analysis.asset.clips
	if session.arms != nil {
		clips = session.arms.rig.asset.clips
	}
	section_label(session.arms != nil ? "Clips" : "Source clips")
	if len(clips) == 0 {
		muted("No embedded clips.", SIZE_SMALL)
		return
	}
	list := clay.ID("weapon-clips")
	if ui.focus == clay.ID("weapon-clip-filter").id && key_pressed(sdl.K_ESCAPE) {
		field_set(&s.clip_filter, "")
		s.clip_selected = 0
	}
	if row() {
		if field("weapon-clip-filter", &s.clip_filter, "Filter clips") {
			s.clip_selected = 0
			if data := clay.GetScrollContainerData(list); data.found {
				data.scrollPosition.y = 0
			}
		}
		if len(s.clip_filter.text) > 0 && link("weapon-clip-clear", "Clear", size = SIZE_SMALL) {
			field_set(&s.clip_filter, "")
			s.clip_selected = 0
			focus_on(clay.ID("weapon-clip-filter"))
		}
	}
	if s.clip_indices == nil {
		s.clip_indices = make([dynamic]int, ui.ctx.allocator)
	}
	clear(&s.clip_indices)
	filter := strings.to_lower(strings.trim_space(field_text(&s.clip_filter)), context.temp_allocator)
	for c, i in clips {
		if filter == "" || strings.contains(strings.to_lower(weapon.clip_label(c.name), context.temp_allocator), filter) {
			append(&s.clip_indices, i)
		}
	}
	if len(s.clip_indices) == 0 {
		muted("No matching clips.", SIZE_SMALL)
		return
	}
	s.clip_selected = clamp(s.clip_selected, 0, len(s.clip_indices) - 1)
	if ui.focus == clay.ID("weapon-clip-filter").id && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_DOWN)) {
		focus_on(list)
	}
	focused, changed := list_keys(list, &s.clip_selected, len(s.clip_indices))
	selected := s.clip_indices[s.clip_selected]
	if changed {
		arm_reveal(list, clay.ID("weapon-clip", u32(selected)))
	}
	if focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE)) {
		weapon_view_play(clips[selected].name)
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), docked ? grow() : clay.SizingFit({max = px(216)})}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		for i, at in s.clip_indices {
			c := clips[i]
			id := clay.ID("weapon-clip", u32(i))
			if clicked(id) {
				focus_on(list)
				s.clip_selected = at
				if ui.double {
					weapon_view_play(c.name)
				}
			}
			decl := list_row(id, s.clip_selected == at && focused)
			decl.layout.padding = pad(SPACE_1, SPACE_1)
			decl.layout.childGap = pxu(SPACE_1)
			if clay.UI(id)(decl) {
				cell := clay.ID("weapon-clip-name", u32(i))
				if clay.UI(cell)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					// Shortened, not clipped: Clay clips 100 elements at most.
					name := weapon.clip_label(c.name)
					shown := elide(name, .Mono, pxu(SIZE_SMALL), px((docked ? 240 : weapon_pages_width()) - 2 * SPACE_3 - 3 * SPACE_1) - text_width("Play", .Regular, pxu(SIZE_SMALL)))
					label(shown, t.text, SIZE_SMALL, .Mono, .None)
					label(fmt.tprintf("%df · %.1f fps", weapon.frame_count(c), c.fps), t.text_muted, SIZE_SMALL, .Mono, .None)
					if name != shown && hovered(cell) {
						tooltip(name)
					}
				}
				if link("weapon-clip-play", "Play", u32(i), size = SIZE_SMALL) {
					weapon_view_play(c.name)
				}
			}
		}
	}
}

@(private = "file")
weapon_page_animations :: proc() {
	t := ui.theme
	session := weapon_session()
	if session == nil {
		muted("Open a model to browse its animations.")
		return
	}
	if !weapon_source_docked() {
		weapon_clip_browser(session, false)
		divider()
	}
	if column(SPACE_1) {
		section_label("Actions")
		rows := presenters.weapon_role_rows(session, context.temp_allocator)
		if len(rows) == 0 {
			muted("No clip plays an action: the weapon rests in its reference pose.", SIZE_SMALL)
		}
		for r in rows {
			if row(SPACE_3) {
				if clay.UI()({layout = {sizing = {fixed(84), fit()}}}) {
					label(r[0], t.text_muted, SIZE_SMALL)
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(r[1], t.text, SIZE_SMALL, .Mono)
				}
			}
		}
	}
	divider()
	if column(SPACE_2) {
		section_label("Third person")
		label(fmt.tprintf("Stock animations: %s", weapon.stock_label(session.setup.stock_style)), t.text, SIZE_SMALL)
		played := 0
		for role in weapon.ROLES_ALL {
			if tp, has := session.setup.third_person[role]; has && tp.source == .Sequence {
				muted(fmt.tprintf("%s: %s", weapon.role_label(role), weapon.character_animation_describe(tp)), SIZE_SMALL)
				played += 1
			}
		}
		if played == 0 {
			muted("Uses character holdtype animations.", SIZE_SMALL)
		} else {
			muted("Upper-body sequences: b_attack, b_reload, b_deploy.", SIZE_SMALL)
		}
		project := weapon_project()
		if button("weapon-stock-download", app.weapon.stocking != nil ? "Downloading…" : "Download stock animations", enabled = project != "" && app.weapon.stocking == nil) {
			job := job_new(.Weapon_Stock)
			job.weapon.bake = {project = job_text(job, project)}
			app.weapon.stocking = job_go(job)
		}
		if project == "" && link("weapon-stock-project", "Choose an export project…", size = SIZE_SMALL) {
			dialog_open_folder(.Weapon_Project, field_text(&app.weapon.project))
		}
		if app.weapon.stock_note != "" {
			muted(app.weapon.stock_note, SIZE_SMALL)
		}
	}
	divider()
	weapon_character_clips(session)
}

// Turns the shown weapon's third-person files over to the user's: what it
// uses now is the list they start from.
@(private = "file")
weapon_character_files_choose :: proc(use: weapon.Character_Files) {
	s := &app.weapon
	if session := weapon_session(); session != nil && s.character_edits == 0 {
		for file in session.setup.character_files {
			append(&s.character_files, strings.clone(file, ui.ctx.allocator))
		}
	}
	s.character_files_use = use
	s.character_edits += 1
	windows[.Weapon].again = true
}

weapon_character_files_add :: proc(paths: []string) {
	s := &app.weapon
	session := weapon_session()
	if session == nil {
		return
	}
	// The files shown, each by itself: those it came with stay, the added
	// ones join them.
	shown := s.character_edits == 0 || s.character_files_use == .Auto
	weapon_character_files_choose(.Files)
	if shown {
		clear(&s.character_files)
		for clip in session.character_clips {
			if !slice.contains(s.character_files[:], clip.path) {
				append(&s.character_files, strings.clone(clip.path, ui.ctx.allocator))
			}
		}
	}
	for path in paths {
		if !slice.contains(s.character_files[:], path) {
			append(&s.character_files, strings.clone(path, ui.ctx.allocator))
		}
	}
}

// The weapon's own third-person clips: the files, what each clip plays, and
// why one plays nothing.
@(private = "file")
weapon_character_clips :: proc(session: ^usecases.Weapon_Session) {
	t := ui.theme
	s := &app.weapon
	if column(SPACE_2) {
		section_label("Own character clips")
		use := int(s.character_edits > 0 ? s.character_files_use : session.setup.character_files_use)
		if segmented("weapon-character-use", {"Found", "Chosen", "Off"}, &use) {
			weapon_character_files_choose(weapon.Character_Files(use))
		}
		switch weapon.Character_Files(use) {
		case .Off:
			muted("The stock animations play.", SIZE_SMALL)
			return
		case .Auto:
			if len(session.character_clips) == 0 {
				muted("No character animation came with this weapon. The stock animations play.", SIZE_SMALL)
			}
		case .Files:
			if len(session.character_clips) == 0 {
				muted("No files chosen. The stock animations play.", SIZE_SMALL)
			}
		}
		last := ""
		for clip, i in session.character_clips {
			if clip.path != last {
				last = clip.path
				if row(SPACE_2) {
					cell := clay.ID("weapon-character-file", u32(i))
					if clay.UI(cell)({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
						name := filepath.base(clip.path)
						label(elide(name, .Mono, pxu(SIZE_SMALL), element_width(cell)), t.text, SIZE_SMALL, .Mono, .None)
						if hovered(cell) {
							tooltip(clip.path)
						}
					}
					if link("weapon-character-remove", "Remove", u32(i), size = SIZE_SMALL) {
						weapon_character_files_add({})
						for file, k in s.character_files {
							if adapters.os_services().files.same(file, clip.path) {
								ordered_remove(&s.character_files, k)
								break
							}
						}
					}
				}
			}
			if clip.reason == "" {
				label(fmt.tprintf("%s: %s", weapon.character_role_label(clip.role, session.setup.type), clip.name), t.text, SIZE_SMALL)
			}
			if i + 1 < len(session.character_clips) && session.character_clips[i + 1].path == clip.path {
				continue
			}
			for unused in presenters.weapon_unused_clips(session, clip.path) {
				muted(fmt.tprintf("Not used, %s: %s", unused.reason, strings.join(unused.names, ", ", context.temp_allocator)), SIZE_SMALL)
			}
		}
		if button("weapon-character-add", "Add animation files…") {
			dialog_open_file(.Weapon_Clips, many = true)
		}
	}
}

@(private = "file")
weapon_page_materials :: proc() {
	t := ui.theme
	session := weapon_session()
	if session == nil {
		muted("Open a model to inspect its materials.")
		return
	}
	if column(SPACE_2) {
		section_label("Materials")
		if len(session.materials.materials) == 0 {
			muted("No materials in this file.", SIZE_SMALL)
		}
		for m, i in session.materials.materials {
			if column(SPACE_1) {
				label(break_long_words(m.name, .Semibold, pxu(SIZE_BODY), px(248)), t.text, SIZE_BODY, .Semibold)
				if m.color_texture != "" {
					path_line(fmt.tprintf("weapon-color-%d", i), m.color_texture, t.text_muted)
				} else {
					label("No colour texture", t.warning, SIZE_SMALL)
				}
			}
		}
	}
	notes := 0
	for note in session.asset.notes {
		if strings.has_prefix(note, "Material ") {
			notes += 1
		}
	}
	if notes > 0 {
		divider()
		if column(SPACE_2) {
			section_label("Texture sets")
			for note in session.asset.notes {
				if strings.has_prefix(note, "Material ") {
					muted(note, SIZE_SMALL)
				}
			}
		}
	}
}

@(private = "file")
weapon_page_export :: proc() {
	s := &app.weapon
	t := ui.theme
	if column(SPACE_2) {
		section_label("Project")
		if row() {
			if field("weapon-project", &s.project, "/path/to/project", path = true) {
				gui_set(WEAPON_PROJECT_SETTING, field_text(&s.project))
			}
			if button("weapon-project-choose", "Browse…") {
				dialog_open_folder(.Weapon_Project, field_text(&s.project))
			}
		}
		label("Folder in Assets", t.text_muted, SIZE_SMALL, wrap = .None)
		name := strings.trim_space(field_text(&s.name))
		if name == "" && s.path != "" {
			name = weapon.safe_name(s.path, context.temp_allocator)
		}
		_ = field("weapon-folder", &s.folder, fmt.tprintf("weapons/%s", weapon.engine_sequence(name, context.temp_allocator)), path = true)
		muted("Bake writes the model, materials, graph and prefabs. Reimport uses the saved .weapon.json setup.", SIZE_SMALL)
	}
	job := s.baked
	if job == nil {
		return
	}
	divider()
	if column(SPACE_2) {
		section_label("Output")
		if !job.ok {
			if banner(.Error) {
				glyph(.Error)
				banner_body("weapon-bake-error", job.error)
			}
		} else {
			b := &job.weapon.baked
			if banner(.Success) {
				glyph(.Success)
				banner_body("weapon-bake-result", fmt.tprintf("Baked %s into %s.", presenters.plural(len(b.files), "file", "files"), b.folder))
			}
			rows := [][]string{{"Model", b.model}, {"Viewmodel", b.fp_prefab}, {"Held", b.character_prefab}, {"Weapon with its stats", b.weapon_prefab}, {"Spawn menu entry", b.entry}, {"Graph", b.graph}, {"Setup", b.setup}}
			for r in rows {
				if r[1] != "" {
					if column(0) {
						label(r[0], t.text_muted, SIZE_SMALL, wrap = .None)
						path_line(fmt.tprintf("weapon-baked-%s", r[0]), r[1], t.text)
					}
				}
			}
			for note in b.notes {
				muted(note, SIZE_SMALL)
			}
		}
	}
}

// The weapon moved and turned in the hand: X, Y, Z in inches and pitch,
// yaw, roll in degrees, in the weapon's space (--offset, --offset-angles).
@(private = "file")
weapon_offset_fields :: proc(setup: ^weapon.Weapon_Setup) {
	s := &app.weapon
	t := ui.theme
	if s.offset_for != s.read_count {
		s.offset_for = s.read_count
		angles := weapon.eye_angles(setup.ik.weapon_offset.rot)
		values := [6]f32{setup.ik.weapon_offset.pos.x, setup.ik.weapon_offset.pos.y, setup.ik.weapon_offset.pos.z, angles.x, angles.y, angles.z}
		for v, i in values {
			field_set(&s.offset[i], presenters.short_number(v))
		}
	}
	names := [6]string{"X", "Y", "Z", "Pitch", "Yaw", "Roll"}
	section_label("Offset")
	changed := false
	read: [6]f32
	valid := true
	for half in 0 ..< 2 {
		if row(SPACE_1) {
			for k in half * 3 ..< half * 3 + 3 {
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
					label(fmt.tprintf("%s %s", names[k], half == 0 ? "in" : "°"), t.text_muted, SIZE_SMALL, wrap = .None)
					v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.offset[k])))
					if field(fmt.tprintf("weapon-offset-%d", k), &s.offset[k], "0", invalid = !ok) {
						changed = true
						v, ok = strconv.parse_f32(strings.trim_space(field_text(&s.offset[k])))
					}
					read[k] = v
					valid &&= ok
				}
			}
		}
	}
	if changed && valid {
		offset := weapon.XForm{{read[0], read[1], read[2]}, weapon.eye_rotation({read[3], read[4], read[5]})}
		if session := weapon_session(); session != nil {
			usecases.weapon_reseat(session, offset)
		}
		setup.ik.weapon_offset = offset
		weapon_setup_changed()
	}
	moved := usecases.weapon_offset_moved(setup.ik.weapon_offset)
	if button("weapon-offset-reset", "Reset offset", enabled = moved) {
		if session := weapon_session(); session != nil {
			usecases.weapon_reseat(session, weapon.XFORM_IDENTITY)
		}
		setup.ik.weapon_offset = weapon.XFORM_IDENTITY
		s.offset_for = 0
		weapon_setup_changed()
	}
}
