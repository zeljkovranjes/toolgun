package main

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Rigger's window: an unrigged humanoid mesh in, a rigged and skinned
// character out. The library's six steps are the order of work down the
// left (file, body points, hands, rig, test, save), the open one showing its
// controls, with the 3D preview beside them. Everything slow runs in jobs;
// the window keeps the session (the library's Wizard) and accepts what a job
// worked out on a copy of it. Design: local://rigger-ui.md.
Rigger_Step :: enum {
	File,
	Body,
	Hands,
	Rig,
	Test,
	Save,
}

RIGGER_STEP_NAMES := [Rigger_Step]string {
	.File  = "File",
	.Body  = "Body points",
	.Hands = "Hands",
	.Rig   = "Rig",
	.Test  = "Test",
	.Save  = "Save",
}

// What a chain of continue jobs runs to.
Rigger_Goal :: enum {
	None,
	// The centerline's points detected again (the Body step).
	Body,
	// Both hands detected (the Right_Hand step).
	Hands,
	// The rig generated and validated.
	Rig,
}

// A move of a point or of the centerline, for undo and redo: the step's
// state on each side of it, so an undo leaves the point (or centerline) as
// it was, Adjusted or not, and the command and summaries with it.
Rigger_Edit :: struct {
	role:       string,
	centerline: bool,
	before:     Rigger_Edit_State,
	after:      Rigger_Edit_State,
	// The geometric hand point the move replaced, put back by its undo.
	geometric:  Maybe(domain.Rig_Landmark),
}

// A point's landmark as it was (place, confidence, adjusted), or the
// centerline's place in point.position.x with whether it was set by hand
// (corrected) and differs from the detected one (changed).
Rigger_Edit_State :: struct {
	point:     domain.Rig_Landmark,
	corrected: bool,
	changed:   bool,
}

// What a rigger job is given and gives back.
Rigger_Job :: struct {
	// The session a job works on (a copy) and leaves; for a load, the new one.
	wizard:  ^domain.Rig_Wizard,
	// Reset: detect every point again instead of continuing.
	reset:   bool,
	// The hand prior a load's session refines hands with, and the one a
	// hands job waits for while it loads (nil when it is off).
	refiner: domain.Rig_Hand_Refiner,
	prior:   ^usecases.Rig_Hand_Prior,
	// A load's preview buffers.
	mesh:    Rigger_Mesh,
	profile_kind: domain.Rig_Profile_Kind,
	profile: ^domain.Rig_Profile,
	// A save or its check: what to write (a load: the defaults), what it
	// would write, and what was written.
	request: domain.Rig_Export_Request,
	plan:    domain.Rig_Export_Plan,
	files:   []string,
	// A save: fit and write the ragdoll into its .vmdl, and what it wrote.
	ragdoll:      bool,
	ragdoll_text: string,
	allow_deformation_errors: bool,
	// Where the session's step reports its stage, and is cancelled.
	progress: domain.Rig_Progress,
}

Rigger_State :: struct {
	started:     bool,
	open:        Rigger_Step,
	// The file read or being read; the job reading it.
	path:        string,
	loading:     ^Job,
	load_error:  string,
	// The session and the jobs whose arenas it points into, the load's first.
	wizard:      ^domain.Rig_Wizard,
	kept:        [dynamic]^Job,
	// Corrections allocate here (a point the spine adds).
	arena:       virtual.Arena,
	// A continue, reset or profile job, the goal it runs to, and why the
	// last one failed (with the step it failed at). Cancelled jobs run on
	// to their end in abandoned, their results unused (the session's steps
	// cannot stop midway); the characters of ended sessions are closed once
	// no job uses them.
	working:     ^Job,
	// The goal last run, for Try again.
	last_goal:   Rigger_Goal,
	abandoned:   [dynamic]^Job,
	closing:     [dynamic]^domain.Rig_Character,
	goal:        Rigger_Goal,
	work_error:  string,
	work_step:   Rigger_Step,
	profile:     domain.Rig_Profile_Kind,
	profiles:    [domain.Rig_Profile_Kind]^Job,
	fingers:     [domain.Rig_Side]int,
	undo:        [dynamic]Rigger_Edit,
	redo:        [dynamic]Rigger_Edit,
	// Whether the last undo entry is the centerline being typed, so the
	// keystrokes of one number make one entry.
	typing_centerline: bool,
	centerline_field: Field,
	// The point and the bone selected, by role; the joint the preview centres on.
	selected_point: string,
	selected_bone:  string,
	look_role:      string,
	// The test step's pose, the bones bent by hand, and why the pose
	// cannot be shown.
	pose:        presenters.Rig_Preview_Pose,
	bends:       [dynamic]domain.Rig_Role_Rotation,
	pose_error:  string,
	// The hand prior, made when the window first opens; whether it is on
	// (a GUI setting).
	prior:       ^usecases.Rig_Hand_Prior,
	prior_on:    bool,
	// The save step: the request as edited, its check (the job running and
	// the one shown, for the request it checked), the save and its result.
	formats:     domain.Rig_Export_Formats,
	// Ragdoll and hitboxes into the saved .vmdl (a GUI setting, on by default).
	ragdoll_on:  bool,
	// Acknowledgement applies only to the currently generated rig.
	allow_deformation_errors: bool,
	name:        Field,
	folder:      Field,
	checking:    ^Job,
	checked:     ^Job,
	saving:      ^Job,
	saved:       ^Job,
	save_error:  string,
	camera:      Camera,
	view:        Rigger_View,
}

rigger_open_window :: proc() {
	s := &app.rigger
	size := [2]i32{1280, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Rigger, "toolgun · Rigger", size, {720, 480}) {
		return
	}
	// Focus starts on the next thing to do (rule KM10).
	if windows[.Rigger].focus == 0 {
		windows[.Rigger].focus = clay.ID("rigger-primary").id
	}
	if !s.started {
		s.started = true
		s.camera = CAMERA_DEFAULT
		s.fingers = {.L = -1, .R = -1}
		s.profile = .Human_Male
		s.formats = domain.RIG_EXPORT_DEFAULT_FORMATS
		domain.rig_cpu_count = os.get_processor_core_count()
		s.prior = usecases.rig_hand_prior_create(app.services)
		s.prior_on = gui_setting(RIGGER_PRIOR_SETTING) != "off"
		s.ragdoll_on = gui_setting(RIGGER_RAGDOLL_SETTING) != "off"
		if kind, ok := presenters.rig_profile_from_cli(gui_setting(RIGGER_PROFILE_SETTING)); ok {
			s.profile = kind
		}
	}
	// The hand model loads while the user looks at the body (the library
	// warms it when its window opens).
	if s.prior_on {
		usecases.rig_hand_prior_warmup(s.prior)
	}
}

// The window's own settings (rule CL6): the hand model on or off, the
// profile last chosen, and the Save step's ragdoll on or off.
RIGGER_PRIOR_SETTING :: "rigger_hand_model"
RIGGER_PROFILE_SETTING :: "rigger_profile"
RIGGER_RAGDOLL_SETTING :: "rigger_ragdoll"

rigger_window_closed :: proc() {
	rigger_view_release()
}

// Whether a job runs or waits to be taken, or a chain of jobs goes on.
rigger_busy :: proc() -> bool {
	s := &app.rigger
	return s.loading != nil || s.working != nil || s.saving != nil || s.checking != nil || len(s.abandoned) > 0 || s.goal != .None || rigger_shot_pending()
}

// Reads a file; the session shown stays until it is read (rule SW10).
rigger_open_file :: proc(path: string) {
	s := &app.rigger
	job_drop(&s.loading)
	s.load_error = ""
	s.path = strings.clone(path, ui.ctx.allocator)
	job := job_new(.Rig_Load)
	job.path = job_text(job, path)
	job.engine = app.engine
	if s.prior_on {
		job.rigger.refiner = usecases.rig_hand_prior_refiner(s.prior)
	}
	s.loading = job_go(job)
	s.open = .File
	windows[.Rigger].again = true
}

rigger_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.rigger
	#partial switch purpose {
	case .Rigger_File:
		rigger_open_file(path)
	case .Rigger_Folder:
		field_set(&s.folder, path)
		if s.saved != nil {
			job_drop(&s.saved)
		}
		rigger_check_start()
	}
}

rigger_job_run :: proc(job: ^Job, s: usecases.Services) {
	r := &job.rigger
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Rig_Load:
		rigger_load_run(s, job)
	case .Rig_Continue:
		rigger_continue_run(s, job)
	case .Rig_Profile:
		r.profile, job.error = usecases.rig_load_profile(s, r.profile_kind, engine.path)
		job.ok = r.profile != nil && job.error == ""
	case .Rig_Check:
		r.plan, job.error = usecases.rig_export_check(s, r.request, r.wizard.character)
		job.ok = job.error == ""
	case .Rig_Save:
		r.files, job.error = usecases.rig_export(s, r.wizard.character, r.wizard.rig, r.request, &job.progress, allow_deformation_errors = r.allow_deformation_errors)
		if job.error == "" && r.ragdoll {
			for f in r.files {
				if !strings.has_suffix(strings.to_lower(f, context.temp_allocator), ".vmdl") {
					continue
				}
				fitted, ragdoll_error := usecases.ragdoll_into_saved(s, f, engine.path)
				if ragdoll_error != "" {
					job.error = fmt.aprintf("%s: the ragdoll: %s", filepath.base(f), ragdoll_error)
					break
				}
				r.ragdoll_text = strings.clone(presenters.rig_ragdoll_text(fitted, filepath.base(f)))
			}
		}
		job.ok = job.error == ""
	}
}

// Takes what finished jobs made.
@(private = "file")
rigger_poll :: proc() {
	s := &app.rigger
	if job := s.loading; job_done(job) {
		s.loading = nil
		if job.ok {
			rigger_session_start(job)
		} else {
			s.load_error = keep_text(job.error)
			job_drop(&job)
		}
	}
	if job := s.working; job_done(job) {
		s.working = nil
		rigger_work_done(job)
	}
	for i := len(s.abandoned) - 1; i >= 0; i -= 1 {
		if job_done(s.abandoned[i]) {
			job_drop(&s.abandoned[i])
			unordered_remove(&s.abandoned, i)
		}
	}
	if job := s.checking; job_done(job) {
		s.checking = nil
		job_drop(&s.checked)
		s.checked = job
		if rigger_request() != job.rigger.request {
			rigger_check_start()
		}
	}
	if job := s.saving; job_done(job) {
		s.saving = nil
		if job.ok {
			s.saved = job
			s.save_error = ""
		} else {
			s.save_error = keep_text(job.error)
			job_drop(&job)
		}
		rigger_check_start()
	}
	// A session's character closes once no job of it runs.
	if len(s.closing) > 0 && s.loading == nil && s.working == nil && s.saving == nil && s.checking == nil && len(s.abandoned) == 0 {
		for c in s.closing {
			usecases.rig_close_character(c)
		}
		clear(&s.closing)
	}
}

// The centerline as its field shows it, in centimetres, never "-0.00".
@(private = "file")
centerline_text :: proc(x: f32) -> string {
	return fmt.tprintf("%.2f", abs(x) < 0.005 ? 0 : x)
}

// A job's message kept in the window's memory, as the job that made it goes.
@(private = "file")
keep_text :: proc(text: string) -> string {
	return strings.clone(text, ui.ctx.allocator)
}

// The save's request as the fields say.
@(private = "file")
rigger_request :: proc() -> domain.Rig_Export_Request {
	s := &app.rigger
	return {strings.trim_space(field_text(&s.name)), strings.trim_space(field_text(&s.folder)), s.formats}
}

// Checks the save's request again (rig_export_check reads the disk, so it
// runs in a job); one runs at a time and the newest request wins.
rigger_check_start :: proc() {
	s := &app.rigger
	if s.wizard == nil || s.checking != nil {
		return
	}
	job := job_new(.Rig_Check)
	request := rigger_request()
	job.rigger.request = {job_text(job, request.file_name), job_text(job, request.directory), request.formats}
	job.rigger.wizard = s.wizard
	s.checking = job_go_reading(job, ..s.kept[:1])
}

// A file read: its session replaces the one shown.
@(private = "file")
rigger_session_start :: proc(job: ^Job) {
	s := &app.rigger
	rigger_session_end()
	append(&s.kept, job)
	s.wizard = job.rigger.wizard
	rw_set_fingers(s.wizard, s.fingers)
	s.wizard.finger_counts_confirmed = false
	rigger_view_start(&job.rigger.mesh, s.wizard)
	field_set(&s.centerline_field, centerline_text(s.wizard.anatomy.symmetry_plane_x))
	field_set(&s.name, job.rigger.request.file_name)
	field_set(&s.folder, job.rigger.request.directory)
	s.open = .Body
	s.camera = CAMERA_DEFAULT
	rigger_check_start()
}

// Forgets the session: its jobs, edits and the preview's buffers.
@(private = "file")
rigger_session_end :: proc() {
	s := &app.rigger
	if s.wizard != nil {
		append(&s.closing, s.wizard.character)
	}
	rigger_abandon()
	job_drop(&s.checked)
	for &job in s.kept {
		job_drop(&job)
	}
	clear(&s.kept)
	virtual.arena_free_all(&s.arena)
	clear(&s.undo)
	clear(&s.redo)
	clear(&s.bends)
	if s.saved != nil {
		job_drop(&s.saved)
	}
	s.wizard, s.goal = nil, .None
	s.allow_deformation_errors = false
	s.work_error, s.save_error, s.selected_point, s.selected_bone, s.look_role, s.pose_error = "", "", "", "", "", ""
	s.pose = .Original
}

// A continue, reset or profile job ended: accept its session, or say why
// not; then the next step of the chain.
@(private = "file")
rigger_work_done :: proc(done: ^Job) {
	job := done
	s := &app.rigger
	w := s.wizard
	switch {
	case job.kind == .Rig_Profile && job.ok:
		s.profiles[job.rigger.profile_kind] = job
		if error := domain.rig_wizard_set_profile(w, job.rigger.profile); error != "" {
			s.work_error, s.work_step, s.goal = error, .Rig, .None
			return
		}
	case job.kind == .Rig_Continue && job.ok && domain.rig_wizard_can_accept(w, job.rigger.wizard):
		append(&s.kept, job)
		_ = domain.rig_wizard_accept_continuation(w, job.rigger.wizard)
		s.allow_deformation_errors = false
		if job.rigger.reset {
			field_set(&s.centerline_field, centerline_text(w.anatomy.symmetry_plane_x))
			clear(&s.undo)
			clear(&s.redo)
		}
		rigger_view_changed()
	case usecases.progress_cancelled(&job.progress):
		s.goal = .None
		job_drop(&job)
		return
	case:
		s.work_error = job.error != "" ? keep_text(job.error) : "Prepared rigging results are out of date."
		s.work_step = job.kind == .Rig_Profile ? .Rig : rigger_step_of(w)
		s.goal = .None
		job_drop(&job)
		return
	}
	rigger_advance()
}

// Starts the next job towards the goal, or ends the chain there.
@(private = "file")
rigger_advance :: proc() {
	s := &app.rigger
	w := s.wizard
	if w == nil || s.working != nil {
		return
	}
	reached := false
	switch s.goal {
	case .None:
		return
	case .Body:
		reached = w.step == .Body
	case .Hands:
		reached = w.step == .Right_Hand
	case .Rig:
		reached = w.rig != nil
		if reached {
			s.open = .Rig
		}
	}
	if reached {
		s.goal = .None
		return
	}
	if s.goal == .Rig && w.step == .Right_Hand {
		profile := s.profiles[s.profile]
		if profile == nil {
			job := job_new(.Rig_Profile)
			job.engine = app.engine
			job.rigger.profile_kind = s.profile
			s.working = job_go(job)
			return
		}
		if w.profile != profile.rigger.profile {
			if error := domain.rig_wizard_set_profile(w, profile.rigger.profile); error != "" {
				s.work_error, s.work_step, s.goal = error, .Rig, .None
				return
			}
		}
	}
	job := job_new(.Rig_Continue)
	job.rigger.wizard = rigger_copy(job, w)
	if s.prior_on && (w.step == .Body || w.step == .Left_Hand) {
		job.rigger.prior = s.prior
	}
	s.working = job_go_reading(job, ..rigger_reads())
}

// The jobs a session's work reads: the file's, and the profile's.
@(private = "file")
rigger_reads :: proc() -> []^Job {
	s := &app.rigger
	reads := make([dynamic]^Job, 0, 2, context.temp_allocator)
	append(&reads, s.kept[0])
	if p := s.profiles[s.profile]; p != nil {
		append(&reads, p)
	}
	return reads[:]
}

@(private = "file")
rigger_copy :: proc(job: ^Job, w: ^domain.Rig_Wizard) -> ^domain.Rig_Wizard {
	return domain.rig_wizard_copy_for_continuation(w, job_allocator(job))
}

// Runs the session on to a goal.
@(private = "file")
rigger_run :: proc(goal: Rigger_Goal) {
	s := &app.rigger
	if s.wizard == nil || s.working != nil {
		return
	}
	s.work_error = ""
	s.goal = goal
	s.last_goal = goal
	// Hands detected again: back to the body step first.
	if goal == .Hands {
		for s.wizard.step != .Body && s.wizard.step != .Centerline {
			_ = domain.rig_wizard_back(s.wizard)
		}
	}
	rigger_advance()
}

// Runs the failed work again: the goal last run, or detection.
@(private = "file")
rigger_retry :: proc() {
	if app.rigger.last_goal == .None {
		rigger_reset()
	} else {
		rigger_run(app.rigger.last_goal)
	}
}

// Detects every point again from the file.
@(private = "file")
rigger_reset :: proc() {
	s := &app.rigger
	if s.wizard == nil || s.working != nil {
		return
	}
	s.last_goal = .None
	s.work_error = ""
	job := job_new(.Rig_Continue)
	job.rigger.wizard = rigger_copy(job, s.wizard)
	job.rigger.reset = true
	s.working = job_go_reading(job, ..rigger_reads())
}

// Cancel (rule SW5): the window returns to what it showed at once; a step
// of the session cannot stop midway, so its job runs on and is dropped.
@(private = "file")
rigger_cancel :: proc() {
	s := &app.rigger
	switch {
	case s.loading != nil:
		domain.rig_progress_cancel(&s.loading.rigger.progress)
		job_drop(&s.loading)
	case s.working != nil:
		rigger_abandon()
	case s.saving != nil:
		usecases.progress_cancel(&s.saving.progress)
		append(&s.abandoned, s.saving)
		s.saving = nil
	}
}

@(private = "file")
rigger_abandon :: proc() {
	s := &app.rigger
	for job in ([?]^Job{s.working, s.saving, s.checking}) {
		if job != nil {
			usecases.progress_cancel(&job.progress)
			domain.rig_progress_cancel(&job.rigger.progress)
			append(&s.abandoned, job)
		}
	}
	s.working, s.saving, s.checking, s.goal = nil, nil, nil, .None
}

// The window's step for the session's.
@(private = "file")
rigger_step_of :: proc(w: ^domain.Rig_Wizard) -> Rigger_Step {
	if w == nil {
		return .File
	}
	switch w.step {
	case .Import:
		return .File
	case .Centerline, .Body:
		return .Body
	case .Left_Hand, .Right_Hand:
		return .Hands
	case .Generating, .Validation, .Finish:
		return .Rig
	}
	return .File
}

@(private = "file")
hands_detected :: proc(w: ^domain.Rig_Wizard) -> bool {
	return w != nil && (w.step == .Right_Hand || w.step == .Generating || w.step == .Validation || w.step == .Finish)
}

// Moves a point by hand, as one undoable edit.
rigger_move_point :: proc(role: string, to: [3]f32) {
	s := &app.rigger
	w := s.wizard
	point, ok := domain.rig_anatomy_find(w.anatomy, role)
	if !ok || point.position == to {
		return
	}
	geometric: Maybe(domain.Rig_Landmark)
	for g in w.anatomy.geometric_hand_points {
		if g.role == role {
			geometric = g
		}
	}
	context.allocator = virtual.arena_allocator(&s.arena)
	if rw_correct(w, role, to) {
		after, _ := domain.rig_anatomy_find(w.anatomy, role)
		append(&s.undo, Rigger_Edit{role = role, before = {point = point}, after = {point = after}, geometric = geometric})
		clear(&s.redo)
		s.typing_centerline = false
		rigger_view_changed()
	}
}

// Moves the centerline by hand. typed: from the number field, where one
// number's keystrokes are one edit.
rigger_move_centerline :: proc(x: f32, typed := false) {
	s := &app.rigger
	w := s.wizard
	before := Rigger_Edit_State {
		point     = {position = {w.anatomy.symmetry_plane_x, 0, 0}},
		corrected = w.anatomy.centerline_corrected,
		changed   = w.centerline_changed,
	}
	if x == before.point.position.x || w.step != .Centerline {
		return
	}
	rw_correct_centerline(w, x)
	after := Rigger_Edit_State {
		point     = {position = {x, 0, 0}},
		corrected = true,
		changed   = true,
	}
	if typed && s.typing_centerline && len(s.undo) > 0 && s.undo[len(s.undo) - 1].centerline {
		s.undo[len(s.undo) - 1].after = after
	} else {
		append(&s.undo, Rigger_Edit{centerline = true, before = before, after = after})
	}
	clear(&s.redo)
	s.typing_centerline = typed
	if !typed {
		field_set(&s.centerline_field, centerline_text(x))
	}
	rigger_view_changed()
}

@(private = "file")
rigger_undo :: proc(redo: bool) {
	s := &app.rigger
	from, to := &s.undo, &s.redo
	if redo {
		from, to = to, from
	}
	if s.wizard == nil || len(from) == 0 || s.working != nil {
		return
	}
	edit := pop(from)
	at := redo ? edit.after : edit.before
	w := s.wizard
	context.allocator = virtual.arena_allocator(&s.arena)
	if edit.centerline {
		if w.step != .Centerline {
			append(from, edit)
			return
		}
		x := at.point.position.x
		rw_correct_centerline(w, x)
		w.anatomy.centerline_corrected, w.centerline_changed = at.corrected, at.changed
		field_set(&s.centerline_field, centerline_text(x))
	} else {
		rw_restore_point(w, at.point, redo ? nil : edit.geometric)
		s.selected_point = edit.role
	}
	append(to, edit)
	s.typing_centerline = false
	rigger_view_changed()
}

// What the primary button does now, its label, and why it cannot (shown
// beside it, rule NP6).
Rigger_Action :: enum {
	Choose_File,
	Detect_Body,
	Detect_Hands,
	Generate,
	Save,
}

@(private = "file")
rigger_action :: proc() -> (action: Rigger_Action, label, blocked: string) {
	s := &app.rigger
	w := s.wizard
	switch {
	case w == nil:
		return .Choose_File, "Choose file…", ""
	case w.step == .Centerline && w.centerline_changed:
		return .Detect_Body, "Detect body points", ""
	case !hands_detected(w):
		return .Detect_Hands, "Detect hands", ""
	case w.rig == nil || rigger_rig_stale():
		return .Generate, "Generate rig", ""
	}
	if reason := presenters.rig_save_blocked(w.rig.report); reason != "" && !s.allow_deformation_errors {
		return .Save, "Save rig", reason
	}
	if s.saved != nil {
		return .Save, "Save rig", "Saved. Change the filename or folder to save again."
	}
	return .Save, "Save rig", rigger_save_problem()
}

// Whether the rig shown was made with another profile than the one chosen.
@(private = "file")
rigger_rig_stale :: proc() -> bool {
	s := &app.rigger
	w := s.wizard
	profile := s.profiles[s.profile]
	return w != nil && w.rig != nil && (profile == nil || w.rig.profile != profile.rigger.profile)
}

rigger_primary :: proc(action: Rigger_Action) {
	switch action {
	case .Choose_File:
		dialog_open_file(.Rigger_File)
	case .Detect_Body:
		rigger_run(.Body)
	case .Detect_Hands:
		rigger_run(.Hands)
		app.rigger.open = .Hands
	case .Generate:
		rigger_run(.Rig)
		app.rigger.open = .Rig
	case .Save:
		rigger_save()
	}
}

// The files a save writes and why it cannot ("" when it can), from the
// last check of the request as the fields say; known is false while that
// request is being checked.
@(private = "file")
rigger_save_plan :: proc() -> (files: []string, problem: string, at: domain.Rig_Export_Problem, known: bool) {
	s := &app.rigger
	job := s.checked
	if job == nil || job.rigger.request != rigger_request() {
		return nil, "", .None, false
	}
	return job.rigger.plan.files, job.error, job.rigger.plan.problem, true
}

@(private = "file")
rigger_save_problem :: proc() -> string {
	_, problem, _, _ := rigger_save_plan()
	return problem
}

@(private = "file")
rigger_save :: proc() {
	s := &app.rigger
	if s.wizard == nil || s.wizard.rig == nil || s.saving != nil {
		return
	}
	job := job_new(.Rig_Save)
	request := rigger_request()
	job.rigger.wizard = s.wizard
	job.rigger.request = {job_text(job, request.file_name), job_text(job, request.directory), request.formats}
	job.rigger.ragdoll = s.ragdoll_on && .Vmdl in request.formats
	job.rigger.allow_deformation_errors = s.allow_deformation_errors
	job.engine = app.engine
	s.save_error = ""
	if s.saved != nil {
		job_drop(&s.saved)
	}
	s.open = .Save
	s.saving = job_go_reading(job, ..rigger_reads())
}

// The command that does what the window shows (rule CL5).
@(private = "file")
rigger_command :: proc() -> string {
	s := &app.rigger
	if s.path == "" {
		return presenters.toolgun_command("rig", "FILE", "--profile", presenters.RIG_PROFILES[s.profile].cli)
	}
	c := presenters.Rig_Command {
		path    = s.path,
		profile = s.profile,
		fingers = s.fingers,
	}
	if w := s.wizard; w != nil {
		if w.anatomy.centerline_corrected {
			c.centerline = w.anatomy.symmetry_plane_x
		}
		c.points = w.anatomy.points[:]
	}
	files, _, _, _ := rigger_save_plan()
	c.hand_prior = s.prior_on
	c.no_ragdoll = !s.ragdoll_on && .Vmdl in s.formats
	c.allow_deformation_errors = s.allow_deformation_errors
	outputs := make([dynamic]string, 0, len(files), context.temp_allocator)
	for f in files {
		ext := filepath.ext(f)
		for info in presenters.RIG_FORMATS {
			if info.extension == ext {
				append(&outputs, f)
			}
		}
	}
	c.outputs = outputs[:]
	return presenters.rig_command(c)
}

// The Rigger window's frame.
rigger_frame :: proc() {
	rigger_poll()
	rigger_shot_drive()
	if ui.dropped != "" {
		rigger_open_file(ui.dropped)
		ui.dropped = ""
	}
	action, _, blocked := rigger_action()
	switch {
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Rigger_File)
	case key_pressed(sdl.K_W, CTRL):
		window_close(.Rigger)
		return
	case key_pressed(sdl.K_Z, CTRL):
		rigger_undo(false)
	case key_pressed(sdl.K_Z, CTRL + SHIFT), key_pressed(sdl.K_Y, CTRL):
		rigger_undo(true)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(rigger_command())
	case key_pressed(sdl.K_ESCAPE):
		rigger_cancel()
	case key_pressed(sdl.K_RETURN, CTRL):
		if blocked == "" && !rigger_busy() {
			rigger_primary(action)
		}
	}

	t := ui.theme
	if clay.UI(clay.ID("rigger-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		rigger_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			rigger_panel()
			rigger_center()
		}
	}
}

@(private = "file")
rigger_header :: proc() {
	s := &app.rigger
	t := ui.theme
	action, primary, blocked := rigger_action()
	busy := rigger_busy()
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_3), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {bottom = 1}},
	}) {
		if row(SPACE_3) {
			title("Rigger")
			if w := s.wizard; w != nil {
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
					label(filepath.base(s.path), t.text, SIZE_SMALL, .Mono, .None)
					label(presenters.rig_character_text(w.character^, w.anatomy.pose), t.text_muted, SIZE_SMALL, wrap = .None)
				}
			} else if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if blocked != "" && !busy {
				if clay.UI()({layout = {sizing = {clay.SizingFit({max = px(260)}), fit()}}}) {
					muted(blocked, SIZE_SMALL)
				}
			}
			if busy {
				primary = rigger_busy_label()
			}
			if button("rigger-primary", primary, .Primary, enabled = blocked == "" && !busy) {
				rigger_primary(action)
			}
			label("Ctrl+Enter", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		command_line("rigger-copy-command", rigger_command())
	}
}

// What the primary button reads while a job runs (rule SW2).
@(private = "file")
rigger_busy_label :: proc() -> string {
	s := &app.rigger
	switch {
	case s.loading != nil:
		return "Reading…"
	case s.saving != nil:
		return "Saving…"
	case s.goal == .Rig:
		return "Generating…"
	}
	return "Detecting…"
}

// The steps down the left, the open one with its controls.
@(private = "file")
rigger_panel :: proc() {
	t := ui.theme
	width := rigger_panel_width()
	if clay.UI(clay.ID("rigger-panel"))({
		layout = {sizing = {fixed(width), grow()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {right = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		for step in Rigger_Step {
			rigger_step(step)
		}
	}
}

// The panel's width, and the width a field takes in an open step.
@(private = "file")
rigger_panel_width :: proc() -> f32 {
	return ui.width / ui.scale >= WIDE_LAYOUT ? 340 : 300
}

@(private = "file")
rigger_field_width :: proc() -> f32 {
	return rigger_panel_width() - 2 * SPACE_3 - SPACE_3 - SPACE_1
}

// Whether a step can be opened, and why not.
@(private = "file")
step_reachable :: proc(step: Rigger_Step) -> (ok: bool, reason: string) {
	s := &app.rigger
	w := s.wizard
	switch step {
	case .File:
		return true, ""
	case .Body, .Hands, .Save:
		if w == nil {
			return false, "Open a file first"
		}
	case .Rig:
		if !hands_detected(w) {
			return false, w == nil ? "Open a file first" : "Detect the hands first"
		}
	case .Test:
		if w == nil || w.rig == nil {
			return false, "Generate the rig first"
		}
	}
	return true, ""
}

// A step's state in one line, and its glyph: done, or needing a look.
@(private = "file")
step_summary :: proc(step: Rigger_Step) -> (text: string, g: Glyph) {
	s := &app.rigger
	w := s.wizard
	switch step {
	case .File:
		if w == nil {
			return s.loading != nil ? "Reading…" : "No file", .None
		}
		return filepath.base(s.path), .Success
	case .Body:
		if w == nil {
			return "", .None
		}
		body, check, adjusted := point_counts(false)
		text = fmt.tprintf("%d points", body)
		if adjusted > 0 {
			text = fmt.tprintf("%s, %d adjusted", text, adjusted)
		}
		if check > 0 {
			return fmt.tprintf("%s, %d to check", text, check), .Warning
		}
		return text, hands_detected(w) ? .Success : .None
	case .Hands:
		if !hands_detected(w) {
			return "", .None
		}
		_, check, _ := point_counts(true)
		text = fmt.tprintf("Fingers: %d left, %d right", finger_count(.L), finger_count(.R))
		if check > 0 {
			return fmt.tprintf("%s, %d to check", text, check), .Warning
		}
		return text, .Success
	case .Rig:
		name := presenters.RIG_PROFILES[s.profile].name
		if w == nil || w.rig == nil || rigger_rig_stale() {
			return name, .None
		}
		summary, errors, warnings := presenters.rig_report_summary(w.rig.report)
		return summary, errors > 0 ? .Error : warnings > 0 ? .Warning : .Success
	case .Test:
		return presenters.RIG_PREVIEW_POSES[s.pose], .None
	case .Save:
		if s.saved != nil {
			return presenters.plural(len(s.saved.rigger.files), "file saved", "files saved"), .Success
		}
		names := make([dynamic]string, 0, 5, context.temp_allocator)
		for info, f in presenters.RIG_FORMATS {
			if f in s.formats {
				append(&names, info.name)
			}
		}
		return strings.join(names[:], ", ", context.temp_allocator), .None
	}
	return "", .None
}

// Points of the body or of the hands: how many, to check, adjusted.
@(private = "file")
point_counts :: proc(hands: bool) -> (total, check, adjusted: int) {
	w := app.rigger.wizard
	if w == nil {
		return
	}
	for p in w.anatomy.points {
		if p.role == "Root" || presenters.rig_role_is_hand_point(p.role) != hands {
			continue
		}
		total += 1
		switch presenters.rig_point_status(p) {
		case .Check:
			check += 1
		case .Adjusted:
			adjusted += 1
		case .Detected:
		}
	}
	return
}

// The fingers found on a hand: those with any point.
@(private = "file")
finger_count :: proc(side: domain.Rig_Side) -> (n: int) {
	w := app.rigger.wizard
	for finger in domain.RIG_FINGERS {
		for p in w.anatomy.points {
			if domain.rig_is_finger_role(p.role, side) && strings.has_prefix(p.role, finger) {
				n += 1
				break
			}
		}
	}
	return
}

@(private = "file")
rigger_step :: proc(step: Rigger_Step) {
	s := &app.rigger
	t := ui.theme
	reachable, reason := step_reachable(step)
	open := s.open == step && reachable
	id := clay.ID("rigger-step", u32(step))
	focused := reachable && focusable(id)
	if reachable && (clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE))) {
		focus_on(id)
		s.open = step
	}
	text, g := step_summary(step)
	if !reachable {
		text = reason
	}
	decl := list_row(id, open, .TopToBottom)
	decl.cornerRadius = clay.CornerRadiusAll(px(CORNER))
	decl.layout.childGap = 0
	if focused {
		decl.border = {color = t.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
	} else if open {
		decl.border = {color = t.accent_text, width = {left = 3}}
	}
	if clay.UI(id)(decl) {
		if row(SPACE_2) {
			if g != .None {
				glyph(g, SIZE_SMALL)
			} else if clay.UI()({layout = {sizing = {fixed(SIZE_SMALL), fixed(SIZE_SMALL)}}}) {}
			label(fmt.tprintf("%d  %s", int(step) + 1, RIGGER_STEP_NAMES[step]), reachable ? t.text : t.disabled, SIZE_BODY, .Semibold, .None)
		}
		if text != "" {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {left = pxu(SIZE_SMALL + SPACE_2)}}}) {
				label(text, t.text_muted, SIZE_SMALL)
			}
		}
	}
	if !open {
		return
	}
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {pxu(SPACE_3), pxu(SPACE_1), pxu(SPACE_2), pxu(SPACE_4)}, childGap = pxu(SPACE_3), layoutDirection = .TopToBottom}}) {
		switch step {
		case .File:
			file_step()
		case .Body:
			body_step()
		case .Hands:
			hands_step()
		case .Rig:
			rig_step()
		case .Test:
			test_step()
		case .Save:
			save_step()
		}
	}
}

// Busy text from 200 ms, with what it counts, and Cancel (rules SW3, SW4).
@(private = "file")
busy_line :: proc(job: ^Job, text: string) {
	if job == nil || !job_slow(job, 200) {
		return
	}
	// The stage the session's step is in and how far, when it says; else
	// the time spent, so a long read still shows it moves.
	stage, done, total := domain.rig_progress_read(&job.rigger.progress)
	line := presenters.rig_stage_text(stage, done, total)
	if line == "" {
		line = fmt.tprintf("%s… %d s", text, int((sdl.GetTicks() - job.started) / 1000))
	}
	if row() {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			muted(line, SIZE_SMALL)
		}
		if button("rigger-cancel", "Cancel") {
			rigger_cancel()
		}
		label("Esc", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
	}
	progress_bar(total > 0 ? done * 1000 / total : -1)
}

// A step that failed: the use case's message where it failed, with Try
// again and Copy details (rules ER1, ER2, ER7). Reports Try again.
@(private = "file")
failure_banner :: proc(id, message: string) -> (again: bool) {
	error_banner(message)
	if row() {
		again = button(id, "Try again", enabled = !rigger_busy())
		if button(id, "Copy details", index = 1) {
			copy_text(message)
		}
	}
	return
}

// A message from a use case at the step it concerns (rules ER1, ER2).
@(private = "file")
error_banner :: proc(message: string, g := Glyph.Error) {
	if banner(g) {
		glyph(g)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			body(message)
		}
	}
}

@(private = "file")
file_step :: proc() {
	s := &app.rigger
	t := ui.theme
	if s.wizard == nil && s.loading == nil {
		if clay.UI(clay.ID("rigger-drop"))({
			layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_4), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center}},
			backgroundColor = ui.dragging ? t.selection : t.background,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = ui.dragging ? t.focus : t.border_strong, width = clay.BorderOutside(1)},
		}) {
			label("Drop a character here", t.text, wrap = .None)
			label("FBX, OBJ, glTF or GLB: an unrigged humanoid with two arms and two legs, best in a T pose or A pose.", t.text_muted, SIZE_SMALL)
		}
	}
	if s.wizard != nil {
		label(elide(s.path, .Mono, pxu(SIZE_SMALL), px(300), from_start = true), t.text, SIZE_SMALL, .Mono, .None)
		label(presenters.rig_character_text(s.wizard.character^, s.wizard.anatomy.pose), t.text_muted, SIZE_SMALL)
		for warning in s.wizard.character.import_warnings {
			error_banner(warning, .Warning)
		}
	}
	busy_line(s.loading, fmt.tprintf("Reading %s and detecting its body points", filepath.base(s.path)))
	if s.load_error != "" {
		if failure_banner("rigger-load", fmt.tprintf("%s: %s", filepath.base(s.path), s.load_error)) {
			rigger_open_file(s.path)
		}
	}
	if row() {
		if button("rigger-choose-file", s.wizard == nil ? "Choose file…" : "Choose another file…", enabled = s.loading == nil) {
			dialog_open_file(.Rigger_File)
		}
		label("Ctrl+O", t.text_muted, SIZE_SMALL, wrap = .None)
	}
}

@(private = "file")
body_step :: proc() {
	s := &app.rigger
	t := ui.theme
	w := s.wizard
	busy := s.working != nil
	if column(SPACE_1) {
		label("Centerline X (cm)", t.text, SIZE_SMALL, .Semibold, .None)
		if w.step == .Centerline {
			if row() {
				if clay.UI()({layout = {sizing = {fixed(120), fit()}}}) {
					if field("rigger-centerline", &s.centerline_field) {
						if x, ok := strconv.parse_f32(strings.trim_space(field_text(&s.centerline_field))); ok && !math.is_nan(x) && !math.is_inf(x) {
							rigger_move_centerline(x, typed = true)
						}
					}
				}
				muted("or drag the line in Front view", SIZE_SMALL)
			}
			if w.centerline_changed {
				muted("The body points are detected again from this line when you continue.", SIZE_SMALL)
			}
		} else if row() {
			label(centerline_text(w.anatomy.symmetry_plane_x), t.text, SIZE_SMALL, .Mono, .None)
			if link("rigger-change-centerline", "Change centerline", size = SIZE_SMALL) && !busy {
				for w.step != .Centerline {
					_ = domain.rig_wizard_back(w)
				}
				rigger_view_changed()
			}
		}
	}
	for warning in w.anatomy.warnings {
		error_banner(warning, .Warning)
	}
	points_list("rigger-body-points", false)
	edit_row()
	if s.work_error != "" && s.work_step == .Body {
		if failure_banner("rigger-work", s.work_error) {
			rigger_retry()
		}
	}
	busy_line(s.working, "Detecting points")
}

// Undo, redo and detect again.
@(private = "file")
edit_row :: proc() {
	s := &app.rigger
	busy := s.working != nil
	if row() {
		if button("rigger-undo", "Undo", enabled = len(s.undo) > 0 && !busy) {
			rigger_undo(false)
		}
		if button("rigger-redo", "Redo", enabled = len(s.redo) > 0 && !busy) {
			rigger_undo(true)
		}
		if button("rigger-detect-again", "Detect again", enabled = !busy) {
			rigger_reset()
		}
	}
	muted("Drag a point in the preview, or select it here and press Ctrl+arrows (Shift: 10 cm). Ctrl+Z undoes.", SIZE_SMALL)
}

// The points of the body or of the hands: role and status; a selected one
// shows in the preview and moves with Ctrl+arrows.
@(private = "file")
points_list :: proc(id_name: string, hands: bool) {
	s := &app.rigger
	t := ui.theme
	w := s.wizard
	shown := make([dynamic]int, 0, len(w.anatomy.points), context.temp_allocator)
	selected := -1
	for p, i in w.anatomy.points {
		if p.role == "Root" || presenters.rig_role_is_hand_point(p.role) != hands {
			continue
		}
		if p.role == s.selected_point {
			selected = len(shown)
		}
		append(&shown, i)
	}
	if len(shown) == 0 {
		return
	}
	list_id := clay.ID(id_name)
	at := max(selected, 0)
	focused, changed := list_keys(list_id, &at, len(shown))
	if changed || focused && selected < 0 {
		s.selected_point = w.anatomy.points[shown[at]].role
	}
	if focused && selected >= 0 {
		nudge_point(s.selected_point)
	}
	if clay.UI(list_id)({
		layout = {sizing = {grow(), clay.SizingFit({max = px(320)})}, layoutDirection = .TopToBottom},
		border = list_frame(focused),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		for i, n in shown {
			p := w.anatomy.points[i]
			rid := clay.ID(id_name, u32(n + 1))
			if clicked(rid) {
				focus_on(list_id)
				s.selected_point = p.role
			}
			on := p.role == s.selected_point
			decl := list_row(rid, on)
			if on {
				decl.border = {color = t.accent_text, width = {left = 3}}
			}
			if clay.UI(rid)(decl) {
				swatch(t.bones[presenters.rig_role_group(p.role)], 8)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(presenters.rig_role_label(p.role), t.text, SIZE_SMALL, wrap = .None)
				}
				status := presenters.rig_point_status(p)
				if status == .Check {
					severity(.Warning, "", SIZE_SMALL)
				}
				label(presenters.RIG_POINT_STATUS_WORDS[status], status == .Detected ? t.text_muted : t.text, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

// Ctrl+arrows move the selected point in the view's plane (rule KM8).
@(private = "file")
nudge_point :: proc(role: string) {
	s := &app.rigger
	step: f32 = 1
	d: [2]f32
	switch {
	case key_pressed(sdl.K_LEFT, CTRL):
		d = {-1, 0}
	case key_pressed(sdl.K_RIGHT, CTRL):
		d = {1, 0}
	case key_pressed(sdl.K_UP, CTRL):
		d = {0, 1}
	case key_pressed(sdl.K_DOWN, CTRL):
		d = {0, -1}
	case key_pressed(sdl.K_LEFT, CTRL + SHIFT):
		d, step = {-1, 0}, 10
	case key_pressed(sdl.K_RIGHT, CTRL + SHIFT):
		d, step = {1, 0}, 10
	case key_pressed(sdl.K_UP, CTRL + SHIFT):
		d, step = {0, 1}, 10
	case key_pressed(sdl.K_DOWN, CTRL + SHIFT):
		d, step = {0, -1}, 10
	case:
		return
	}
	if s.working != nil {
		return
	}
	p, ok := domain.rig_anatomy_find(s.wizard.anatomy, role)
	if !ok {
		return
	}
	rows := rigger_camera_rows(s.camera)
	rigger_move_point(role, p.position + (rows[0] * d.x + rows[1] * d.y) * step)
}

@(private = "file")
HAND_COUNTS := [?]string{"Auto", "0", "1", "2", "3", "4", "5"}

@(private = "file")
hands_step :: proc() {
	s := &app.rigger
	t := ui.theme
	w := s.wizard
	busy := s.working != nil
	muted("Fingers on each hand, the thumb counted. Auto counts them on the mesh.", SIZE_SMALL)
	hand_model_row()
	for side in domain.Rig_Side {
		label(side == .L ? "Left hand" : "Right hand", t.text, SIZE_SMALL, .Semibold, .None)
		if row() {
			choice := s.fingers[side] + 1
			if segmented(side == .L ? "rigger-fingers-l" : "rigger-fingers-r", HAND_COUNTS[:], &choice, enabled = !busy) {
				s.fingers[side] = choice - 1
				detected := hands_detected(w)
				rw_set_fingers(w, s.fingers)
				if detected {
					rigger_run(.Hands)
				}
			}
		}
		if hands_detected(w) {
			text := fmt.tprintf("%s found", presenters.plural(finger_count(side), "finger", "fingers"))
			if report, ok := w.anatomy.hand_refinements[side].?; ok && report.status != "" {
				text = fmt.tprintf("%s; hand model: %s", text, report.status)
			}
			muted(text, SIZE_SMALL)
		}
	}
	if !hands_detected(w) {
		muted("Detect hands finds the finger points of both hands.", SIZE_SMALL)
	} else if total, _, _ := point_counts(true); total > 0 {
		points_list("rigger-hand-points", true)
		edit_row()
	}
	if s.work_error != "" && s.work_step == .Hands {
		if failure_banner("rigger-work", s.work_error) {
			rigger_retry()
		}
	}
	busy_line(s.working, w.step == .Left_Hand ? "Detecting the right hand" : "Detecting the left hand")
}

// The MediaPipe hand model: on or off, and where it stands.
@(private = "file")
hand_model_row :: proc() {
	s := &app.rigger
	t := ui.theme
	if row() {
		if checkbox("rigger-hand-model", &s.prior_on, enabled = s.working == nil) {
			gui_set(RIGGER_PRIOR_SETTING, s.prior_on ? "on" : "off")
			if s.prior_on {
				usecases.rig_hand_prior_warmup(s.prior)
			}
			refiner: domain.Rig_Hand_Refiner
			if s.prior_on {
				refiner = usecases.rig_hand_prior_refiner(s.prior)
			}
			if s.wizard != nil {
				s.wizard.hand_refiner = refiner
			}
		}
		label("Refine with the hand model", t.text, SIZE_SMALL, wrap = .None)
	}
	text := "Off: hands come from the mesh's shape alone."
	if s.prior_on {
		state, error := usecases.rig_hand_prior_state(s.prior)
		switch state {
		case .Idle, .Warming:
			text = "Loading the MediaPipe hand model (26 MB, downloaded once)…"
		case .Ready:
			text = "MediaPipe hand model ready."
		case .Unavailable:
			text = fmt.tprintf("The hand model is unavailable: %s. Hands come from the mesh's shape alone.", error)
		}
	}
	muted(text, SIZE_SMALL)
}

@(private = "file")
rig_step :: proc() {
	s := &app.rigger
	t := ui.theme
	w := s.wizard
	busy := s.working != nil
	if column(SPACE_1) {
		label("Profile", t.text, SIZE_SMALL, .Semibold, .None)
		list_id := clay.ID("rigger-profiles")
		at := int(s.profile)
		focused, changed := list_keys(list_id, &at, len(domain.Rig_Profile_Kind))
		if changed && !busy {
			rigger_choose_profile(domain.Rig_Profile_Kind(at))
		}
		if clay.UI(list_id)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(focused), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
			for info, kind in presenters.RIG_PROFILES {
				rid := clay.ID("rigger-profile", u32(kind))
				if clicked(rid) && !busy {
					focus_on(list_id)
					rigger_choose_profile(kind)
				}
				on := s.profile == kind
				decl := list_row(rid, on)
				decl.layout.childAlignment = {y = .Top}
				decl.layout.padding = pad(SPACE_3, SPACE_2)
				if clay.UI(rid)(decl) {
					radio(on)
					if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
						label(info.name, t.text, SIZE_SMALL, on ? .Semibold : .Regular, .None)
						label(info.summary, t.text_muted, SIZE_SMALL)
					}
				}
			}
		}
		if engine, ok := app.engine.?; ok {
			label(fmt.tprintf("From %s", elide(engine.path, .Mono, pxu(SIZE_SMALL), px(250), from_start = true)), t.text_muted, SIZE_SMALL, .Mono, .None)
		} else {
			error_banner("The profiles are read from an s&box install, and none was found. Choose one on the Install screen of the toolgun window.", .Warning)
		}
	}
	if s.work_error != "" && s.work_step == .Rig {
		if failure_banner("rigger-work", s.work_error) {
			rigger_retry()
		}
	}
	if busy && s.goal == .Rig {
		busy_line(s.working, s.working.kind == .Rig_Profile ? "Reading the profile" : "Generating the rig")
	}
	if w.rig == nil {
		if !busy {
			muted("Generate rig places the profile's bones on the points, weights the mesh and bends every joint through stress poses.", SIZE_SMALL)
		}
		return
	}
	if rigger_rig_stale() {
		muted(fmt.tprintf("This rig was made with another profile. Generate again for %s.", presenters.RIG_PROFILES[s.profile].name), SIZE_SMALL)
	}
	report := w.rig.report
	summary, errors, warnings := presenters.rig_report_summary(report)
	g := errors > 0 ? Glyph.Error : warnings > 0 ? .Warning : .Success
	if banner(g) {
		glyph(g)
		label(summary, t.text, SIZE_BODY, .Semibold, .None)
	}
	muted(fmt.tprintf("%s, %s.", presenters.plural(len(report.stress_tests) + len(report.joint_stress_tests), "stress pose", "stress poses"), presenters.plural(report.repairs, "weight repair", "weight repairs")), SIZE_SMALL)
	deformation_override()
	if len(report.issues) > 0 {
		issues_list(report)
	}
	if errors > 0 {
		muted(presenters.RIG_ERRORS_NEXT, SIZE_SMALL)
		if link("rigger-adjust-points", "Adjust points", size = SIZE_SMALL) {
			s.open = .Body
		}
	}
}

@(private = "file")
deformation_override :: proc() {
	s := &app.rigger
	w := s.wizard
	if w == nil || w.rig == nil || rigger_rig_stale() || !domain.rig_report_can_override(w.rig.report) {
		return
	}
	if column(SPACE_1) {
		if row() {
			checkbox("rigger-allow-deformation", &s.allow_deformation_errors, enabled = s.working == nil && s.saving == nil)
			label("Save despite deformation errors", ui.theme.text, SIZE_SMALL)
		}
		muted("The mesh may stretch or fold in motion. Check the joints in Test before saving.", SIZE_SMALL)
	}
}

// A profile chosen, kept for the next time the window opens.
@(private = "file")
rigger_choose_profile :: proc(kind: domain.Rig_Profile_Kind) {
	s := &app.rigger
	if s.profile != kind {
		s.profile = kind
		s.allow_deformation_errors = false
		gui_set(RIGGER_PROFILE_SETTING, presenters.RIG_PROFILES[kind].cli)
	}
}

// Errors first, then warnings; a click or Enter centres the preview on the
// joint (rules PC3, PC4).
@(private = "file")
issues_list :: proc(report: domain.Rig_Validation_Report) {
	s := &app.rigger
	t := ui.theme
	order := make([dynamic]int, 0, len(report.issues), context.temp_allocator)
	for pass in 0 ..< 2 {
		for issue, i in report.issues {
			if issue.error == (pass == 0) {
				append(&order, i)
			}
		}
	}
	list_id := clay.ID("rigger-issues")
	selected := 0
	for i, n in order {
		if report.issues[i].role != "" && report.issues[i].role == s.look_role {
			selected = n
		}
	}
	focused, changed := list_keys(list_id, &selected, len(order))
	if changed || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		rigger_look_at(report.issues[order[selected]].role)
	}
	if clay.UI(list_id)({
		layout = {sizing = {grow(), clay.SizingFit({max = px(300)})}, layoutDirection = .TopToBottom},
		border = list_frame(focused),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		for i, n in order {
			issue := report.issues[i]
			rid := clay.ID("rigger-issue", u32(n))
			if clicked(rid) {
				focus_on(list_id)
				rigger_look_at(issue.role)
			}
			on := issue.role != "" && issue.role == s.look_role
			decl := list_row(rid, on, .TopToBottom)
			decl.layout.padding = pad(SPACE_3, SPACE_2)
			if on {
				decl.border = {color = t.accent_text, width = {left = 3}}
			}
			if clay.UI(rid)(decl) {
				severity(issue.error ? .Error : .Warning, issue.error ? "error" : "warning", SIZE_SMALL)
				label(issue.message, t.text, SIZE_SMALL)
				if issue.role != "" {
					label(issue.role, t.text_muted, SIZE_SMALL, .Mono, .None)
				}
			}
		}
	}
}

// Centres the preview on a joint and selects its point.
rigger_look_at :: proc(role: string) {
	s := &app.rigger
	if role == "" {
		return
	}
	s.look_role = role
	if domain.rig_anatomy_has(s.wizard.anatomy, role) {
		s.selected_point = role
	}
	s.camera.zoom = max(s.camera.zoom, 2.5)
}

@(private = "file")
POSE_NAMES := [?]string{"Original", "T pose", "A pose 30°", "A pose 45°"}

@(private = "file")
test_step :: proc() {
	s := &app.rigger
	t := ui.theme
	w := s.wizard
	pose := int(s.pose)
	if segmented("rigger-pose", POSE_NAMES[:], &pose) {
		s.pose = presenters.Rig_Preview_Pose(pose)
		rigger_view_changed()
	}
	if s.pose_error != "" {
		error_banner(s.pose_error)
	}
	muted("Drag a joint in the preview to bend its bone, or select a bone here and press Ctrl+Left or Ctrl+Right (Shift: 45°). Nothing here changes the rig.", SIZE_SMALL)
	list_id := clay.ID("rigger-bones")
	shown := make([dynamic]int, 0, len(w.rig.bones), context.temp_allocator)
	selected := -1
	for b, i in w.rig.bones {
		if b.parent < 0 || !domain.rig_geometry_can_pose(w.rig, i) {
			continue
		}
		if b.role == s.selected_bone {
			selected = len(shown)
		}
		append(&shown, i)
	}
	at := max(selected, 0)
	focused, changed := list_keys(list_id, &at, len(shown))
	if (changed || focused && selected < 0) && len(shown) > 0 {
		s.selected_bone = w.rig.bones[shown[at]].role
	}
	if focused && s.selected_bone != "" {
		angle: f32
		switch {
		case key_pressed(sdl.K_LEFT, CTRL):
			angle = 15
		case key_pressed(sdl.K_RIGHT, CTRL):
			angle = -15
		case key_pressed(sdl.K_LEFT, CTRL + SHIFT):
			angle = 45
		case key_pressed(sdl.K_RIGHT, CTRL + SHIFT):
			angle = -45
		}
		if angle != 0 {
			rigger_bend_by(s.selected_bone, angle * math.PI / 180)
		}
	}
	if clay.UI(list_id)({
		layout = {sizing = {grow(), clay.SizingFit({max = px(280)})}, layoutDirection = .TopToBottom},
		border = list_frame(focused),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		for i, n in shown {
			b := w.rig.bones[i]
			rid := clay.ID("rigger-bone", u32(n))
			if clicked(rid) {
				focus_on(list_id)
				s.selected_bone = b.role
			}
			on := b.role == s.selected_bone
			decl := list_row(rid, on)
			if on {
				decl.border = {color = t.accent_text, width = {left = 3}}
			}
			if clay.UI(rid)(decl) {
				swatch(t.bones[presenters.rig_role_group(b.role)], 8)
				words := presenters.rig_role_label(b.role)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(words, t.text, SIZE_SMALL, wrap = .None)
				}
				// A helper's words are its name already.
				if words != b.name {
					label(b.name, t.text_muted, SIZE_SMALL, .Mono, .None)
				}
			}
		}
	}
	if button("rigger-reset-pose", "Reset pose", enabled = len(s.bends) > 0) {
		clear(&s.bends)
		rigger_view_changed()
	}
}

@(private = "file")
save_step :: proc() {
	s := &app.rigger
	t := ui.theme
	busy := s.saving != nil
	files, problem, at, known := rigger_save_plan()
	if s.saved != nil {
		problem, at = "", .None
	}
	deformation_override()
	changed := false
	if column(SPACE_1) {
		label("Formats", t.text, SIZE_SMALL, .Semibold, .None)
		for info, f in presenters.RIG_FORMATS {
			if row() {
				on := f in s.formats
				if checkbox("rigger-format", &on, enabled = !busy, index = u32(f)) {
					s.formats ~= {f}
					changed = true
				}
				label(info.name, t.text, SIZE_SMALL, wrap = .None)
				if info.note != "" {
					label(info.note, t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
		}
		if at == .Formats {
			field_problem(problem)
		}
	}
	if column(SPACE_1) {
		if row() {
			if checkbox("rigger-ragdoll", &s.ragdoll_on, enabled = !busy && .Vmdl in s.formats) {
				gui_set(RIGGER_RAGDOLL_SETTING, s.ragdoll_on ? "on" : "off")
				if s.saved != nil {
					job_drop(&s.saved)
				}
			}
			label("Ragdoll and hitboxes", t.text, SIZE_SMALL, wrap = .None)
		}
		muted("Physics bodies, joints with the Human's limits, and hitboxes, fitted to the skin and written into the .vmdl, as the Ragdoll and hitboxes tool makes them.", SIZE_SMALL)
	}
	if column(SPACE_1) {
		label("Filename", t.text, SIZE_SMALL, .Semibold, .None)
		changed ||= field("rigger-name", &s.name, "character_rigged", invalid = at == .File_Name, width = rigger_field_width())
		if at == .File_Name {
			field_problem(problem)
		}
	}
	if column(SPACE_1) {
		label("Folder", t.text, SIZE_SMALL, .Semibold, .None)
		changed ||= field("rigger-folder", &s.folder, "Folder to write to", invalid = at == .Directory, width = rigger_field_width())
		if at == .Directory {
			field_problem(problem)
		}
		if button("rigger-choose-folder", "Choose folder…", enabled = !busy) {
			dialog_open_folder(.Rigger_Folder, field_text(&s.folder))
		}
	}
	if changed {
		if s.saved != nil {
			job_drop(&s.saved)
		}
		rigger_check_start()
	}
	switch {
	case s.saved != nil:
	case problem != "" && at == .None:
		field_problem(problem)
	case problem != "":
	case !known:
		muted("Checking the folder…", SIZE_SMALL)
	case len(files) > 0 && s.saved == nil:
		if column(SPACE_1) {
			muted("Writes", SIZE_SMALL)
			for f in files {
				label(elide(f, .Mono, pxu(SIZE_SMALL), px(300), from_start = true), t.text, SIZE_SMALL, .Mono, .None)
			}
		}
	}
	busy_line(s.saving, "Writing the files")
	if s.save_error != "" {
		if failure_banner("rigger-save", s.save_error) {
			rigger_save()
		}
	}
	if job := s.saved; job != nil {
		folder := job.rigger.request.directory
		if banner(.Success) {
			glyph(.Success)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
				body(fmt.tprintf("Saved %s in", presenters.plural(len(job.rigger.files), "file", "files")))
				label(elide(folder, .Mono, pxu(SIZE_SMALL), px(260), from_start = true), t.text, SIZE_SMALL, .Mono, .None)
				for f in job.rigger.files {
					label(filepath.base(f), t.text, SIZE_SMALL, .Mono, .None)
				}
				if job.rigger.ragdoll_text != "" {
					label(job.rigger.ragdoll_text, t.text, SIZE_SMALL)
				}
			}
		}
		if row() {
			if button("rigger-show-folder", show_in_file_manager_label()) {
				open_path(folder)
			}
			if button("rigger-copy-path", "Copy path") {
				copy_text(folder)
			}
		}
	}
}

// A problem under the field at fault (rule NP5).
@(private = "file")
field_problem :: proc(problem: string) {
	if row(SPACE_1) {
		glyph(.Error, SIZE_SMALL)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(problem, ui.theme.text, SIZE_SMALL)
		}
	}
}

// The words for the OS's file manager (rule WD1).
show_in_file_manager_label :: proc() -> string {
	when ODIN_OS == .Windows {
		return "Show in Explorer"
	} else when ODIN_OS == .Darwin {
		return "Reveal in Finder"
	} else {
		return "Show in file manager"
	}
}
