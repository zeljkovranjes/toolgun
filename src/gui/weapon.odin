package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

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
	// The stock animations a download installed.
	stock:   []string,
}

Weapon_Page :: enum {
	Weapon,
	Grip,
	Animations,
	Materials,
	Export,
}

WEAPON_PAGES := [Weapon_Page]string {
	.Weapon     = "Weapon",
	.Grip       = "Grip",
	.Animations = "Animations",
	.Materials  = "Materials",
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
	path:      string,
	character: int,
	type:      int,
	hold:      int,
	setup:     int,
}

Weapon_State :: struct {
	started:    bool,
	path:       string,
	character:  int,
	// 0 the analysis's pick, else the type (Weapon_Type + 1) or holdtype.
	type:       int,
	hold:       int,
	name:       Field,
	project:    Field,
	folder:     Field,
	page:       int,
	opening:    ^Job,
	shown:      ^Job,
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
	fov_manual: bool,
	// The session the automatic eye was last filled from.
	eye_for:    ^Job,
	// The weapon's offset fields, and the read they were filled from.
	offset:     [6]Field,
	offset_for: ^Job,
	// The Size row's length field (inches), and the read it was filled from.
	length:     Field,
	size_for:   ^Job,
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
	s.started = true
	project := gui_setting(WEAPON_PROJECT_SETTING)
	if project == "" && app.project.shown != nil {
		project = app.project.shown.project.project.directory
	}
	field_set(&s.project, project)
	field_set(&s.eye[.Fov], "90")
}

weapon_window_closed :: proc() {
	weapon_view_release()
}

weapon_busy :: proc() -> bool {
	s := &app.weapon
	return jobs_collect(s.opening, s.baking, s.stocking) || weapon_view_busy() || weapon_shot_pending()
}

// Opens a weapon file in the window, dropping what the last one set.
weapon_choose_file :: proc(path: string) {
	s := &app.weapon
	s.path = strings.clone(path, ui.ctx.allocator)
	s.setup_text, s.setup_edits = "", 0
	s.eye_manual, s.fov_manual = false, false
	s.eye_for = nil
	field_set(&s.name, "")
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
		weapon_choose_file(paths[0])
	case .Weapon_Project:
		field_set(&s.project, paths[0])
		gui_set(WEAPON_PROJECT_SETTING, paths[0])
	}
	windows[.Weapon].again = true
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
		}
		job.ok = job.error == ""
	case .Weapon_Bake:
		w.session, job.error = usecases.weapon_open(s, w.request)
		if job.error == "" {
			w.bake.engine = engine.path
			w.baked, job.error = usecases.weapon_bake(s, w.session, w.bake)
		}
		job.ok = job.error == ""
	case .Weapon_Stock:
		w.stock, job.error = usecases.weapon_stock_install(s, w.bake.project)
		job.ok = job.error == ""
	}
}

@(private = "file")
weapon_key :: proc() -> Weapon_Key {
	s := &app.weapon
	return {s.path, s.character, s.type, s.hold, s.setup_edits}
}

// The read the window would make: the file, the character, the type and
// holdtype chosen, the grips moved here and the eye placed by hand. A
// first read also looks for an earlier bake's setup in the project.
weapon_request :: proc(job: ^Job, for_bake: bool) -> usecases.Weapon_Open_Request {
	s := &app.weapon
	r := usecases.Weapon_Open_Request {
		path      = job_text(job, s.path),
		character = weapon.Character_Kind(s.character),
		name      = job_text(job, strings.trim_space(field_text(&s.name))),
		setup_text = job_text(job, s.setup_text),
	}
	if s.type > 0 {
		r.type = weapon.Weapon_Type(s.type - 1)
	}
	if s.hold > 0 {
		r.hold_type = s.hold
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
		s.shown_key = s.opening_key
	}
	if s.path != "" && s.opening == nil && (s.shown == nil || weapon_key() != s.shown_key) {
		job := job_new(.Weapon_Open)
		job.engine = app.engine
		job.weapon.request = weapon_request(job, false)
		s.opening_key = weapon_key()
		s.opening_key.path = s.path
		s.opening = job_go(job)
	}
	// The automatic eye fills the fields until one is set by hand.
	if session := weapon_session(); session != nil && s.eye_for != s.shown {
		s.eye_for = s.shown
		switch {
		case s.eye_manual:
		case session.setup.eye_manual:
			// An earlier bake's setup placed it by hand: it stays so.
			weapon_eye_set(session.setup.eye_position, session.setup.eye_angles)
		case:
			weapon_eye_fill_auto()
		}
		if !s.fov_manual {
			field_set(&s.eye[.Fov], presenters.short_number(session.setup.eye_fov > 1 ? session.setup.eye_fov : weapon.EYE_DEFAULT_FOV))
		}
		if strings.trim_space(field_text(&s.name)) == "" {
			field_set(&s.name, session.setup.name)
		}
	}
	if s.baking != nil && job_done(s.baking) {
		job_drop(&s.baked)
		s.baked, s.baking = s.baking, nil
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
}

// The eye's fields from the automatic pick (or the file's camera).
weapon_eye_fill_auto :: proc() {
	s := &app.weapon
	session := weapon_session()
	if session == nil || !session.has_eye {
		return
	}
	angles := weapon.eye_angles(session.eye_auto.rot)
	values := [6]f32{session.eye_auto.pos.x, session.eye_auto.pos.y, session.eye_auto.pos.z, angles.x, angles.y, angles.z}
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
	if a, ok := session.analysis.primary.?; ok {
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
		weapon_choose_file(ui.dropped)
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_W, CTRL):
		window_close(.Weapon)
		return
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Weapon_File)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(weapon_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		weapon_bake_start()
	}
	t := ui.theme
	if clay.UI(clay.ID("weapon-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		weapon_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			weapon_pages()
			weapon_view_panel(delta)
		}
	}
}

@(private = "file")
weapon_header :: proc() {
	s := &app.weapon
	t := ui.theme
	blocked := weapon_blocked()
	busy := s.baking != nil
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			title("Weapon Importer")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(weapon_summary_line(), t.text_muted, SIZE_SMALL)
			}
			if blocked != "" && !busy {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(320)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			if button("weapon-bake", busy ? "Baking…" : "Bake", .Primary, enabled = blocked == "" && !busy) {
				weapon_bake_start()
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command := weapon_command()
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(command, t.text_muted, SIZE_SMALL, .Mono)
			}
			if button("weapon-copy-command", "Copy") {
				copy_text(command)
			}
		}
	}
}

// "colt.fbx · Pistol, 9.4 in, holdtype Pistol, onto the Citizen".
@(private = "file")
weapon_summary_line :: proc() -> string {
	s := &app.weapon
	session := weapon_session()
	if session == nil {
		if s.path == "" {
			return "Drop a weapon file here, or choose one."
		}
		return filepath.base(s.path)
	}
	setup := &session.setup
	return fmt.tprintf("%s · %s, %.1f in, holdtype %s, onto the %s", filepath.base(s.path), weapon.weapon_type_label(setup.type), weapon.analysis_length(session.analysis), HOLD_NAMES[weapon.effective_hold_type(setup)], WEAPON_CHARACTERS[s.character])
}

HOLD_NAMES := [8]string{"", "Pistol", "Rifle", "Shotgun", "Item", "Fists", "Melee", "Launcher"}
WEAPON_CHARACTERS := [2]string{"Citizen", "Human"}

// The leading column: the pages, one shown.
@(private = "file")
weapon_pages :: proc() {
	s := &app.weapon
	t := ui.theme
	width: f32 = ui.width / ui.scale >= WIDE_LAYOUT ? 430 : 360
	if clay.UI(clay.ID("weapon-pages"))({
		layout = {sizing = {fixed(width), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {right = 1}},
	}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3)}}) {
			names := [len(Weapon_Page)]string{"Weapon", "Grip", "Animations", "Materials", "Export"}
			_ = segmented("weapon-page", names[:], &s.page)
		}
		if clay.UI(clay.ID("weapon-page-body"))({
			layout = {sizing = {grow(), grow()}, padding = {pxu(SPACE_4), pxu(SPACE_4), 0, pxu(SPACE_4)}, childGap = pxu(SPACE_4), layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			weapon_state_banner()
			switch Weapon_Page(s.page) {
			case .Weapon:
				weapon_page_weapon()
			case .Grip:
				weapon_page_grip()
			case .Animations:
				weapon_page_animations()
			case .Materials:
				weapon_page_materials()
			case .Export:
				weapon_page_export()
			}
		}
	}
}

// Reading, a failed read or a failed bake, above every page.
@(private = "file")
weapon_state_banner :: proc() {
	s := &app.weapon
	switch {
	case s.opening != nil && job_slow(s.opening, 150):
		if banner(.Info) {
			glyph(.Info)
			body(s.shown == nil ? "Reading the weapon and fitting the hands…" : "Fitting the hands again…")
		}
	case s.shown != nil && !s.shown.ok:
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
	if column(SPACE_2) {
		if panel_heading("File") {}
		if s.path != "" {
			path_line("weapon-path", s.path, t.text)
		}
		if button("weapon-choose", s.path == "" ? "Choose weapon file…" : "Choose another…") {
			dialog_open_file(.Weapon_File)
		}
		muted("FBX, GLB or glTF, with or without its own first-person arms and clips. Ctrl+O, or drop it on the window.", SIZE_SMALL)
	}
	divider()
	if column(SPACE_2) {
		if panel_heading("Character") {}
		names := WEAPON_CHARACTERS
		_ = segmented("weapon-character", names[:], &s.character)
		muted("Who holds it in third person: the grip is fitted to this character's hands.", SIZE_SMALL)
		label("Name", t.text_muted, SIZE_SMALL, wrap = .None)
		_ = field("weapon-name", &s.name, "the file's name")
	}
	divider()
	if column(SPACE_2) {
		if panel_heading("Type") {}
		session := weapon_session()
		auto := "Automatic"
		if session != nil {
			auto = fmt.tprintf("Automatic (%s, %.0f%%)", weapon.weapon_type_label(session.analysis.type.type), session.analysis.type.confidence * 100)
		}
		labels := [12]string{auto, "Pistol", "Revolver", "Rifle", "SMG", "Shotgun", "Sniper Rifle", "Launcher", "Melee", "Item", "Fists", "Custom"}
		choice_grid("weapon-type", labels[:], &s.type, 4)
	}
	divider()
	if column(SPACE_2) {
		if panel_heading("Holdtype") {}
		session := weapon_session()
		auto := "Automatic"
		if session != nil && s.hold == 0 {
			auto = fmt.tprintf("Automatic (%s)", HOLD_NAMES[weapon.effective_hold_type(&session.setup)])
		}
		labels := [8]string{auto, "Pistol", "Rifle", "Shotgun", "Item", "Fists", "Melee", "Launcher"}
		choice_grid("weapon-hold", labels[:], &s.hold, 4)
		if session != nil && len(session.holds) > 1 {
			parts := make([dynamic]string, context.temp_allocator)
			for h in session.holds {
				append(&parts, fmt.tprintf("%s %.1f", HOLD_NAMES[h.hold], h.score))
			}
			muted(fmt.tprintf("Fit scores: %s.", strings.join(parts[:], ", ", context.temp_allocator)), SIZE_SMALL)
		}
	}
	if session := weapon_session(); session != nil {
		divider()
		weapon_size_row(session)
		divider()
		if column(SPACE_2) {
			if panel_heading("What was found") {}
			a := session.analysis
			rows := [][]string {
				{"Length", fmt.tprintf("%.1f in, scale %.4g", weapon.analysis_length(a), a.scale)},
				{"Facing", a.orientation.reason},
				{"Mesh", fmt.tprintf("%d triangles, %d weapon", weapon.triangle_count(a.asset.mesh), len(a.weapon_triangles))},
				{"Bones", fmt.tprintf("%d, %d of them arms", len(a.asset.skeleton.bones), a.arm_count)},
				{"Clips", fmt.tprint(len(a.asset.clips))},
			}
			key_values(rows, false, 80)
			for p in a.parts {
				muted(fmt.tprintf("%s: %s (%.0f%%)", weapon.part_kind_name(p.kind), p.bone, p.confidence * 100), SIZE_SMALL)
			}
		}
		weapon_checks(session)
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
	if s.size_for != s.shown {
		s.size_for = s.shown
		if v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.length))); !ok || abs(v - length) > 0.05 {
			field_set(&s.length, fmt.tprintf("%.1f", length))
		}
	}
	if column(SPACE_2) {
		if panel_heading("Size") {}
		if row(SPACE_2) {
			label("Length", t.text_muted, SIZE_SMALL, wrap = .None)
			typed, ok := strconv.parse_f32(strings.trim_space(field_text(&s.length)))
			ok &&= typed >= 1 && typed <= 1000
			if clay.UI()({layout = {sizing = {fixed(72), fit()}}}) {
				if field("weapon-length", &s.length, "in", invalid = !ok) && ok && per_scale > 1e-6 {
					weapon_scale_set(setup, typed / per_scale)
				}
			}
			label(fmt.tprintf("in, scale %.3g", setup.scale), t.text_muted, SIZE_SMALL, wrap = .None)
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
			muted(fmt.tprintf("Set by hand. Automatic: %.3g, %s.", a.auto_scale, a.auto_scale_reason), SIZE_SMALL)
		} else {
			muted(fmt.tprintf("Automatic: %s.", a.scale_reason), SIZE_SMALL)
		}
		fits := [2]string{"Real-world size", "Fit to character"}
		fit := int(setup.scale_fit)
		if segmented("weapon-scale-fit", fits[:], &fit) {
			setup.scale_fit = weapon.Scale_Fit(fit)
			weapon_setup_changed()
		}
		muted("Real-world size gives the weapon a typical length for its type. Fit to character grows or shrinks that by how the character's hands compare with a real person's (the Human's): the Citizen's are bigger.", SIZE_SMALL)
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
@(private = "file")
choice_grid :: proc(id: string, labels: []string, selected: ^int, columns: int) {
	if column(SPACE_1) {
		for first := 0; first < len(labels); first += columns {
			last := min(first + columns, len(labels))
			at := selected^ >= first && selected^ < last ? selected^ - first : -1
			if segmented(fmt.tprintf("%s-%d", id, first), labels[first:last], &at) {
				selected^ = first + at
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
		if panel_heading("Checks") {}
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
		muted("The grip shows once the weapon is read.")
		return
	}
	setup := &session.setup
	if column(SPACE_2) {
		if panel_heading("Hands") {}
		body(presenters.weapon_grip_text(session))
		muted("Drag the arrows in the third-person preview to move a hand along the weapon: red forward, green to the side, blue up. The hands are fitted again where you let go.", SIZE_SMALL)
	}
	divider()
	grip_row :: proc(name: string, g: weapon.Grip_Setup, source: string) {
		t := ui.theme
		if column(SPACE_1) {
			label(name, t.text, SIZE_BODY, .Semibold, .None)
			label(fmt.tprintf("at (%.1f, %.1f, %.1f) in, %s%s", g.contact.x, g.contact.y, g.contact.z, g.manual ? "placed by hand" : "found by the analysis", source != "" ? fmt.tprintf(", pose from %s", source) : ""), t.text_muted, SIZE_SMALL)
		}
	}
	grip_row("Firing hand", setup.primary, session.has_grip ? session.grip.right_source : "")
	if sup, has := setup.support.?; has {
		grip_row("Support hand", sup, session.has_grip ? session.grip.left_source : "")
	}
	if row() {
		support := setup.use_support_hand
		if checkbox("weapon-support", &support) {
			setup.use_support_hand = support
			weapon_setup_changed()
		}
		label("Support hand on the weapon", t.text, SIZE_SMALL, wrap = .None)
	}
	if row() {
		trigger := setup.index_on_trigger
		if checkbox("weapon-trigger", &trigger) {
			setup.index_on_trigger = trigger
			weapon_setup_changed()
		}
		label("Index finger on the trigger", t.text, SIZE_SMALL, wrap = .None)
	}
	divider()
	weapon_offset_fields(setup)
	divider()
	manual := setup.primary.manual
	if sup, has := setup.support.?; has {
		manual ||= sup.manual
	}
	if button("weapon-grips-reset", "Reset grips to automatic", enabled = manual) {
		weapon_grips_reset()
	}
	if session.has_grip && len(session.grip.notes) > 0 {
		divider()
		for note in session.grip.notes {
			muted(note, SIZE_SMALL)
		}
	}
}

@(private = "file")
weapon_page_animations :: proc() {
	t := ui.theme
	session := weapon_session()
	if session == nil {
		muted("The clips show once the weapon is read.")
		return
	}
	if column(SPACE_2) {
		if panel_heading("Actions") {}
		rows := presenters.weapon_role_rows(&session.setup, context.temp_allocator)
		if len(rows) == 0 {
			muted("No clip plays an action: the weapon rests in its reference pose.", SIZE_SMALL)
		}
		for r in rows {
			if row(SPACE_3) {
				if clay.UI()({layout = {sizing = {fixed(120), fit()}}}) {
					label(r[0], t.text_muted, SIZE_SMALL, wrap = .None)
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(r[1], t.text, SIZE_SMALL, .Mono)
				}
			}
		}
	}
	divider()
	if column(SPACE_2) {
		if panel_heading("Clips in the file") {}
		muted("Play one in the first-person preview.", SIZE_SMALL)
		for c, i in session.analysis.asset.clips {
			if row() {
				frames := weapon.frame_count(c)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(fmt.tprintf("%s · %d frames, %.0f fps", weapon.clip_label(c.name), frames, c.fps), t.text, SIZE_SMALL, .Mono)
				}
				if link("weapon-clip-play", "Play", u32(i), size = SIZE_SMALL) {
					weapon_view_play(c.name)
				}
			}
		}
	}
	divider()
	if column(SPACE_2) {
		if panel_heading("Third person") {}
		label(fmt.tprintf("Stock animations: %s", weapon.stock_label(session.setup.stock_style)), t.text, SIZE_SMALL)
		played := 0
		for role in weapon.ROLES_ALL {
			if tp, has := session.setup.third_person[role]; has && tp.source == .Sequence {
				muted(fmt.tprintf("%s: %s", weapon.role_label(role), weapon.character_animation_describe(tp)), SIZE_SMALL)
				played += 1
			}
		}
		if played == 0 {
			muted("The character's own holdtype animations play the actions; the support hand follows the weapon through the planned contacts.", SIZE_SMALL)
		} else {
			muted("Baked into the character's own model and graph: they play over its upper body while it holds the weapon, started by b_attack, b_reload and b_deploy.", SIZE_SMALL)
		}
		project := weapon_project()
		if button("weapon-stock-download", app.weapon.stocking != nil ? "Downloading…" : "Download stock animations", enabled = project != "" && app.weapon.stocking == nil) {
			job := job_new(.Weapon_Stock)
			job.weapon.bake = {project = job_text(job, project)}
			app.weapon.stocking = job_go(job)
		}
		if app.weapon.stock_note != "" {
			muted(app.weapon.stock_note, SIZE_SMALL)
		}
	}
}

@(private = "file")
weapon_page_materials :: proc() {
	t := ui.theme
	session := weapon_session()
	if session == nil {
		muted("The materials show once the weapon is read.")
		return
	}
	if column(SPACE_2) {
		if panel_heading("Materials") {}
		for m in session.materials.materials {
			if column(SPACE_1) {
				label(m.name, t.text, SIZE_SMALL, .Semibold, .None)
				color := m.color_texture != "" ? filepath.base(m.color_texture) : "no colour texture"
				label(color, m.color_texture != "" ? t.text_muted : t.warning, SIZE_SMALL, .Mono)
			}
		}
		muted("Each becomes a .vmat beside the model, its textures copied in; the previews draw them.", SIZE_SMALL)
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
			if panel_heading("Texture sets found") {}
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
		if panel_heading("Project") {}
		if row() {
			if field("weapon-project", &s.project, "/path/to/project", path = true) {
				gui_set(WEAPON_PROJECT_SETTING, field_text(&s.project))
			}
			if button("weapon-project-choose", "Choose folder…") {
				dialog_open_folder(.Weapon_Project, field_text(&s.project))
			}
		}
		label("Folder in the project's Assets", t.text_muted, SIZE_SMALL, wrap = .None)
		name := strings.trim_space(field_text(&s.name))
		if name == "" && s.path != "" {
			name = weapon.safe_name(s.path, context.temp_allocator)
		}
		_ = field("weapon-folder", &s.folder, fmt.tprintf("weapons/%s", weapon.engine_sequence(name, context.temp_allocator)), path = true)
		muted("Bake writes the model and its materials, the action graph, the first-person viewmodel with its prefab, a prefab of the Citizen or the Human holding it, and the setup (.weapon.json) that a re-import keeps.", SIZE_SMALL)
	}
	divider()
	if column(SPACE_2) {
		if panel_heading("Bake") {}
		blocked := weapon_blocked()
		if row() {
			if button("weapon-bake-export", s.baking != nil ? "Baking…" : "Bake", .Primary, enabled = blocked == "" && s.baking == nil) {
				weapon_bake_start()
			}
			if blocked != "" {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
		}
		job := s.baked
		switch {
		case job == nil:
		case !job.ok:
			if banner(.Error) {
				glyph(.Error)
				banner_body("weapon-bake-error", job.error)
			}
		case:
			b := &job.weapon.baked
			if banner(.Success) {
				glyph(.Success)
				body(fmt.tprintf("Baked %s into %s.", presenters.plural(len(b.files), "file", "files"), b.folder))
			}
			rows := [][]string{{"Model", b.model}, {"Viewmodel", b.fp_prefab}, {"Held", b.character_prefab}, {"Graph", b.graph}, {"Setup", b.setup}}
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
	if s.offset_for != s.shown {
		s.offset_for = s.shown
		angles := weapon.eye_angles(setup.ik.weapon_offset.rot)
		values := [6]f32{setup.ik.weapon_offset.pos.x, setup.ik.weapon_offset.pos.y, setup.ik.weapon_offset.pos.z, angles.x, angles.y, angles.z}
		for v, i in values {
			field_set(&s.offset[i], presenters.short_number(v))
		}
	}
	names := [6]string{"X", "Y", "Z", "Pitch", "Yaw", "Roll"}
	label("Weapon in the hand", t.text, SIZE_BODY, .Semibold, .None)
	changed := false
	read: [6]f32
	valid := true
	for half in 0 ..< 2 {
		if row(SPACE_2) {
			for k in half * 3 ..< half * 3 + 3 {
				label(names[k], t.text_muted, SIZE_SMALL, wrap = .None)
				v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.offset[k])))
				read[k] = v
				valid &&= ok
				if clay.UI()({layout = {sizing = {fixed(56), fit()}}}) {
					changed ||= field(fmt.tprintf("weapon-offset-%d", k), &s.offset[k], "0", invalid = !ok)
				}
			}
			label(half == 0 ? "in" : "°", t.text_muted, SIZE_SMALL, wrap = .None)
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
	if button("weapon-offset-reset", "Reset weapon to automatic", enabled = moved) {
		if session := weapon_session(); session != nil {
			usecases.weapon_reseat(session, weapon.XFORM_IDENTITY)
		}
		setup.ik.weapon_offset = weapon.XFORM_IDENTITY
		s.offset_for = nil
		weapon_setup_changed()
	}
	muted("Moves the weapon in the firing hand (or drag its arrows and rings in the third-person preview); both hands follow it. Bake writes it into the world model's place in the hand and the firing hand's reach in game.", SIZE_SMALL)
}
