package main

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Rigger's window: a humanoid mesh in, a rigged and skinned
// character out. The inspector follows the library's six steps; the tree
// and preview share the point or bone being edited. Slow work runs in jobs;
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
	// Whether this load ignores the source skeleton and weights.
	strip_rig: bool,
	creature:  domain.Creature_Kind,
	facing:    domain.Creature_Facing,
	up:        domain.Rig_Up,
	// Where this load stands in the turns made, and whether it starts them
	// anew: another file, or another anatomy.
	turn_at:   int,
	new_turns: bool,
	extract: bool,
	addon: usecases.Gmod_Extract_Result,
	// A load's preview buffers.
	mesh:    Rigger_Mesh,
	fixes:   Rigger_Fixes,
	// Alternating preview buffers; the last successful edit stays live
	// until a replacement succeeds, including while an export reads it.
	edits: ^[2]virtual.Arena,
	profile_kind: domain.Rig_Profile_Kind,
	profile: ^domain.Rig_Profile,
	// A save or its check: what to write (a load: the defaults), what it
	// would write, and what was written.
	request: domain.Rig_Export_Request,
	plan:    domain.Rig_Export_Plan,
	files:   []string,
	missing_textures: [dynamic]string,
	// A save: fit and write the ragdoll into its .vmdl, and what it wrote.
	ragdoll:      bool,
	ragdoll_text: string,
	// A save: sway for the loose bones it kept, and what that wrote.
	sway:         bool,
	sway_text:    string,
	allow_deformation_errors: bool,
	meshopt, match_height, z_up: bool,
	// Where the session's step reports its stage, and is cancelled.
	progress: domain.Rig_Progress,
}

Rigger_Turn :: struct {
	up:     domain.Rig_Up,
	facing: domain.Creature_Facing,
}

Rigger_State :: struct {
	started:     bool,
	open:        Rigger_Step,
	confirm_original: bool,
	dock:        Rigger_Dock,
	// The file read or being read; the job reading it.
	path:        string,
	loading:     ^Job,
	load_error:  string,
	// A local GMod override never changes the open character or save plan.
	gmod_source, gmod_output, gmod_error, gmod_message: string,
	gmod_job: ^Job,
	gmod_mode, gmod_selected: int,
	gmod_formats: domain.Rig_Export_Formats,
	gmod_models, gmod_choices: []string,
	gmod_menu: Choice_Menu,
	gmod_open: bool,
	// File tab choice. The current session uses its load job's value until reload succeeds.
	strip_rig:   bool,
	creature:    domain.Creature_Kind,
	facing:      domain.Creature_Facing,
	creature_menu: Choice_Menu,
	creature_open: bool,
	up:          domain.Rig_Up,
	up_menu:     Choice_Menu,
	up_open:     bool,
	// What the next click in the preview says of the character, and whether
	// the last one was beside it.
	aim:         enum u8 {None, Head, Front},
	aim_missed:  bool,
	// The ways the character shown was turned, for undo: each reads the file
	// again, so the edits to a session cannot hold them.
	turns:       [dynamic]Rigger_Turn,
	turn_at:     int,
	// The session and the jobs whose arenas it points into, the load's first.
	wizard:      ^domain.Rig_Wizard,
	kept:        [dynamic]^Job,
	// Corrections allocate here (a point the spine adds).
	arena:       ^virtual.Arena,
	// A continue, reset or profile job, the goal it runs to, and why the
	// last one failed (with the step it failed at). Cancelled jobs run on
	// to their end in abandoned, their results unused (the session's steps
	// cannot stop midway); the characters of ended sessions are closed once
	// no job uses them.
	working:     ^Job,
	// The goal last run, for Try again.
	last_goal:   Rigger_Goal,
	abandoned:   [dynamic]^Job,
	closing:     [dynamic]^Job,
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
	new_bone_name:    Field,
	bone_edit_error:  string,
	template_path:    Field,
	loaded_template:  string,
	bone_edits:       [dynamic]domain.Rig_Bone_Edit,
	template_message: string,
	template_error:   string,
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
	// Sway for the kept loose bones into it (a GUI setting, off by default).
	sway_on:     bool,
	// Acknowledgement applies only to the currently generated rig.
	allow_deformation_errors: bool,
	// Leaves the file's own tail, hair and other extra bones out of the
	// rig; solves new weights for a file that has its own.
	drop_extras, new_skin, joint_volume: bool,
	meshopt, match_height, z_up: bool,
	name:        Field,
	folder:      Field,
	// Both as Toolgun filled them in, and the last project taken in
	// (project_follow).
	name_filled, folder_filled: string,
	seen:        int,
	checking:    ^Job,
	checked:     ^Job,
	saving:      ^Job,
	saved:       ^Job,
	save_error:  string,
	camera:      Camera,
	view:        Rigger_View,
	fixes:       Rigger_Fixes,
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
		s.arena = new(virtual.Arena, runtime.heap_allocator())
		s.prior = usecases.rig_hand_prior_create(app.services)
		s.prior_on = gui_setting(RIGGER_PRIOR_SETTING) != "off"
		s.ragdoll_on = gui_setting(RIGGER_RAGDOLL_SETTING) != "off"
		s.sway_on = gui_setting(RIGGER_SWAY_SETTING) == "on"
		s.z_up = gui_setting(RIGGER_Z_UP_SETTING) == "on"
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
@(private = "file")
RIGGER_Z_UP_SETTING :: "rigger_z_up"
RIGGER_SWAY_SETTING :: "rigger_sway"

// A continuation can borrow data from the entire chain, not just the load
// and profile in job.reads. Keep the chain and its hand model together until
// the last user finishes, independently of a newly opened Rigger.
@(private = "file")
Closed_Rigger :: struct {
	arena: ^virtual.Arena,
	prior: ^usecases.Rig_Hand_Prior,
	jobs:  [dynamic]^Job,
}

@(private = "file")
closed_riggers: [dynamic]Closed_Rigger

rigger_window_closed :: proc() {
	s := &app.rigger
	rigger_view_release()
	virtual.arena_destroy(&s.view.arena)
	job_drop(&s.gmod_job)
	rigger_cancel_load()
	rigger_abandon()
	job_drop(&s.checked)
	job_drop(&s.saved)
	delete(s.new_bone_name.text)
	delete(s.template_path.text)

	old := Closed_Rigger{arena = s.arena, prior = s.prior}
	context.allocator = virtual.arena_allocator(old.arena)
	append(&old.jobs, ..s.abandoned[:])
	append(&old.jobs, ..s.closing[:])
	append(&old.jobs, ..s.kept[:])
	for profile in s.profiles {
		if profile != nil {
			append(&old.jobs, profile)
		}
	}
	context.allocator = windows[.Main].ctx.allocator
	append(&closed_riggers, old)
	s^ = {}
}

rigger_collect_closed :: proc() -> bool {
	for i := len(closed_riggers) - 1; i >= 0; i -= 1 {
		old := &closed_riggers[i]
		active := false
		for job in old.jobs {
			active ||= !job_done(job)
		}
		if active {
			continue
		}
		for &job in old.jobs {
			job_drop(&job)
		}
		usecases.rig_hand_prior_destroy(old.prior)
		virtual.arena_destroy(old.arena)
		free(old.arena, runtime.heap_allocator())
		unordered_remove(&closed_riggers, i)
	}
	return len(closed_riggers) > 0
}

// Whether a job runs or waits to be taken, or a chain of jobs goes on.
rigger_busy :: proc() -> bool {
	s := &app.rigger
	return s.gmod_job != nil || s.loading != nil || s.working != nil || s.saving != nil || s.checking != nil || len(s.abandoned) > 0 || s.goal != .None || rigger_shot_pending()
}

// Reads a file; the session shown stays until it is read (rule SW10).
rigger_open_file :: proc(path: string) {
	s := &app.rigger
	if s.gmod_job != nil {return}
	if strings.equal_fold(filepath.ext(path), ".gma") {
		rigger_gmod_select(path)
		return
	}
	if model_open_waits(.Rigger, path, rigger_current(), rigger_open_file) {
		return
	}
	s.gmod_source = ""
	if s.wizard != nil {
		s.strip_rig, s.up, s.facing = false, .Auto, .Auto
	}
	s.aim, s.turn_at = .None, 0
	rigger_read_file(path)
	s.loading.rigger.new_turns = true
}

// The character the changes made by hand are of.
rigger_current :: proc() -> string {
	s := &app.rigger
	return len(s.kept) > 0 ? s.kept[0].path : ""
}

@(private = "file")
rigger_read_file :: proc(path: string) {
	s := &app.rigger
	rigger_cancel_load()
	s.load_error = ""
	s.path = strings.clone(path, ui.ctx.allocator)
	job := job_new(.Rig_Load)
	job.path = job_text(job, path)
	job.folder = job_text(job, project_directory())
	job.rigger.creature = s.creature
	job.rigger.facing = s.facing
	job.rigger.up = s.up
	job.rigger.turn_at = s.turn_at
	job.rigger.strip_rig = s.creature == .None ? s.strip_rig : false
	job.engine = app.engine
	if s.creature == .None && s.prior_on {
		job.rigger.refiner = usecases.rig_hand_prior_refiner(s.prior)
	}
	s.loading = job_go(job)
	s.open = .File
	s.dock.picker, s.dock.menu, s.dock.properties = false, false, true
	windows[.Rigger].again = true
}

rigger_is_creature :: proc() -> bool {
	s := &app.rigger
	return s.wizard != nil ? s.wizard.creature != .None : s.creature != .None
}

rigger_reload_current :: proc() {
	s := &app.rigger
	path := ""
	if len(s.kept) > 0 {
		path = s.kept[0].path
	} else if s.path != "" {
		path = s.path
	}
	if path != "" {
		rigger_read_file(path)
	}
}

@(private = "file")
rigger_choose_creature :: proc(kind: domain.Creature_Kind) {
	s := &app.rigger
	if s.creature == kind {
		return
	}
	s.creature = kind
	s.bone_edit_error = ""
	s.template_message = ""
	s.template_error = ""
	s.turn_at = 0
	rigger_reload_current()
	if s.loading != nil {
		s.loading.rigger.new_turns = true
	}
}

@(private = "file")
rigger_choose_facing :: proc(facing: domain.Creature_Facing) {
	s := &app.rigger
	if s.facing == facing {
		return
	}
	s.aim = .None
	rigger_turn(s.up, facing)
}

// Reads the character again turned another way, and keeps the way back.
rigger_turn :: proc(up: domain.Rig_Up, facing: domain.Creature_Facing) {
	s := &app.rigger
	if s.wizard != nil {
		if len(s.turns) == 0 {
			s.turns.allocator = ui.ctx.allocator
			append(&s.turns, Rigger_Turn{s.up, s.facing})
		}
		resize(&s.turns, s.turn_at + 1)
		append(&s.turns, Rigger_Turn{up, facing})
		s.turn_at += 1
	}
	s.up, s.facing = up, facing
	rigger_reload_current()
}

// Turns are undone once the points moved since are back. Reading the file
// again would lose a rig, bones and attachments, so not while there are any.
rigger_can_turn_back :: proc(redo: bool) -> bool {
	s := &app.rigger
	if s.wizard == nil || s.loading != nil || s.working != nil || s.saving != nil || s.open != .File && s.open != .Body {
		return false
	}
	if s.wizard.rig != nil || len(s.bone_edits) > 0 || s.loaded_template != "" || len(s.fixes.bindings) > 0 {
		return false
	}
	return len(s.undo) == 0 && (redo ? len(s.redo) == 0 && s.turn_at + 1 < len(s.turns) : s.turn_at > 0)
}

rigger_turn_back :: proc(redo: bool) {
	s := &app.rigger
	if !rigger_can_turn_back(redo) {
		return
	}
	s.turn_at += redo ? 1 : -1
	turn := s.turns[s.turn_at]
	s.up, s.facing, s.aim = turn.up, turn.facing, .None
	rigger_reload_current()
}

@(private = "file")
rigger_gmod_select :: proc(path: string) {
	s := &app.rigger
	if s.gmod_job != nil {return}
	s.gmod_source = keep_text(path)
	s.gmod_mode = strings.equal_fold(filepath.ext(path), ".gma") ? 0 : 1
	s.gmod_formats = {}
	s.gmod_models, s.gmod_choices = nil, nil
	s.gmod_output, s.gmod_error, s.gmod_message = "", "", ""
	s.gmod_open = false
	rigger_show_result(.File)
}

rigger_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.rigger
	#partial switch purpose {
	case .Rigger_File:
		rigger_open_file(path)
	case .Rigger_Gmod_Source:
		rigger_gmod_select(path)
	case .Rigger_Gmod_Output, .Rigger_Gmod_Folder:
		if s.gmod_source == "" || s.gmod_job != nil {return}
		job := job_new(.Rig_Gmod)
		job.rigger.extract = purpose == .Rigger_Gmod_Folder
		job.rigger.request.formats = s.gmod_formats
		job.engine = app.engine
		job.path = job_text(job, s.gmod_source)
		job.folder = job_text(job, !job.rigger.extract && filepath.ext(path) == "" ? fmt.tprintf("%s.gma", path) : path)
		s.gmod_output = keep_text(job.folder)
		s.gmod_error, s.gmod_message = "", ""
		s.gmod_job = job_go(job)
	case .Rigger_Folder:
		field_set(&s.folder, path)
		rigger_forget_save()
		rigger_check_start()
	}
}

rigger_job_run :: proc(job: ^Job, s: usecases.Services) {
	r := &job.rigger
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Rig_Load:
		rigger_load_run(s, job)
	case .Rig_Gmod:
		if r.extract {
			r.addon, job.error = usecases.gmod_extract(s, job.path, job.folder, r.request.formats, engine.path)
			if job.error == "" {job.title = strings.clone(presenters.gmod_extracted(r.addon))}
		} else {
			count, issue := usecases.gmod_override(s, job.path, job.folder)
			job.error = issue
			if issue == "" {job.title = strings.clone(presenters.gmod_result(count, filepath.base(job.folder)))}
		}
		job.ok = job.error == ""
	case .Rig_Continue:
		rigger_continue_run(s, job)
	case .Rig_Profile:
		r.profile, job.error = usecases.rig_load_profile(s, r.profile_kind, engine.path)
		job.ok = r.profile != nil && job.error == ""
	case .Rig_Check:
		r.plan, job.error = usecases.rig_export_check(s, r.request, r.wizard.character)
		job.ok = job.error == ""
	case .Rig_Save:
		r.files, job.error = usecases.rig_export(s, r.wizard.character, r.wizard.rig, r.request, &job.progress, allow_deformation_errors = r.allow_deformation_errors, meshopt = r.meshopt, match_height = r.match_height, z_up = r.z_up, missing_textures = &r.missing_textures, engine_path = engine.path)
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
		// After the ragdoll: a chain hangs from the body the ragdoll gave
		// the bone above it.
		if job.error == "" && r.sway {
			for f in r.files {
				if !strings.has_suffix(strings.to_lower(f, context.temp_allocator), ".vmdl") {
					continue
				}
				swayed, sway_error := usecases.sway_into_saved(s, f, engine.path)
				if sway_error != "" {
					job.error = fmt.aprintf("%s: the sway: %s", filepath.base(f), sway_error)
					break
				}
				if swayed.bones > 0 {
					r.sway_text = strings.clone(presenters.rig_sway_text(swayed.swayed, swayed.bones, filepath.base(f)))
				}
			}
		}
		job.ok = job.error == ""
	}
}

// Takes what finished jobs made.
@(private = "file")
rigger_poll :: proc() {
	s := &app.rigger
	if job := s.gmod_job; job_done(job) {
		s.gmod_message, s.gmod_error = keep_text(job.title), keep_text(job.error)
		if job.rigger.extract && job.ok {
			addon := job.rigger.addon
			s.gmod_error = keep_text(addon.warnings)
			s.gmod_selected, s.gmod_open = 0, false
			s.gmod_models = make([]string, len(addon.model_paths), ui.ctx.allocator)
			s.gmod_choices = make([]string, len(addon.model_paths), ui.ctx.allocator)
			for path, i in addon.model_paths {
				s.gmod_models[i] = keep_text(path)
				s.gmod_choices[i] = s.gmod_models[i][len(addon.directory)+1:]
			}
		}
		job_drop(&s.gmod_job)
		rigger_show_result(.File)
	}
	if job := s.loading; job_done(job) {
		s.loading = nil
		if job.ok {
			rigger_session_start(job)
		} else {
			s.load_error = keep_text(job.error)
			rigger_restore_choices()
			rigger_show_result(.File)
			job_drop(&job)
		}
	}
	if job := s.working; job_done(job) {
		s.working = nil
		rigger_work_done(job)
		if s.work_error != "" {
			rigger_show_result(s.work_step)
		}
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
			rigger_show_result(.Save)
			s.saved = job
			s.save_error = ""
			// The s&box model, or the first other one when that was not asked for.
			written := ""
			for file in job.rigger.files {
				if strings.equal_fold(filepath.ext(file), ".vmdl") || written == "" && domain.project_model_fits({path = file}, domain.MODEL_FILES[:], false) {
					written = file
				}
			}
			project_model_wrote(written, bones = !strings.equal_fold(filepath.ext(written), ".obj"))
		} else {
			s.save_error = keep_text(job.error)
			rigger_show_result(.Save)
			job_drop(&job)
		}
		rigger_check_start()
	}
	// An abandoned save can still read the generated rig, and a continuation
	// can share anatomy data with an earlier result. Retain the whole chain.
	if len(s.abandoned) == 0 {
		for i := len(s.closing) - 1; i >= 0; i -= 1 {
			job := s.closing[i]
			if !job_done(job) {
				continue
			}
			job_drop(&s.closing[i])
			unordered_remove(&s.closing, i)
		}
	}
	rigger_follow()
}

// Another project was opened in Toolgun.
@(private = "file")
rigger_follow :: proc() {
	s := &app.rigger
	if rigger_busy() {
		return
	}
	project, changed := project_follow(&s.seen)
	if !changed || s.wizard == nil {
		return
	}
	request := usecases.rig_export_request_for(app.services, s.wizard.character, s.kept[0].path, project, context.temp_allocator)
	if project_fill(&s.folder, &s.folder_filled, request.directory) {
		// The name was only free in the other folder.
		project_fill(&s.name, &s.name_filled, request.file_name)
		rigger_forget_save()
		rigger_check_start()
	}
}

// A failed job reports at the start of its step, even if the last action
// came from a retry button several screens down.
@(private = "file")
rigger_show_result :: proc(step: Rigger_Step) {
	s := &app.rigger
	s.open, s.dock.picker, s.dock.properties = step, false, true
	if scroll := clay.GetScrollContainerData(clay.ID("rigger-inspector", u32(step))); scroll.found {
		scroll.scrollPosition.y = 0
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
	if job.rigger.new_turns {
		clear(&s.turns)
	}
	s.wizard = job.rigger.wizard
	if s.fixes.loaded_counts {
		s.fingers = {.L = -1, .R = -1}
	}
	s.fixes = job.rigger.fixes
	if s.wizard.creature == .None {
		if saved := s.fixes.pending; saved.version != 0 {
			s.fixes.loaded_counts = true
			s.fingers = {.L = saved.fingers[0], .R = saved.fingers[1]}
		}
		rw_set_fingers(s.wizard, s.fingers)
		s.wizard.finger_counts_confirmed = false
	}
	rigger_view_start(&job.rigger.mesh, s.wizard)
	field_set(&s.centerline_field, centerline_text(s.wizard.anatomy.symmetry_plane_x))
	project_fill(&s.name, &s.name_filled, job.rigger.request.file_name, anew = true)
	project_fill(&s.folder, &s.folder_filled, job.rigger.request.directory, anew = true)
	project_model_opened(job.path, bones = len(s.wizard.character.existing_bones) > 0)
	if s.wizard.creature != .None {
		default_template, _ := filepath.join({filepath.dir(job.path), fmt.tprintf("%s_template.json", filepath.stem(job.path))}, context.temp_allocator)
		field_set(&s.template_path, default_template)
	}
	s.open = .Body
	s.camera = CAMERA_DEFAULT
	rigger_check_start()
}

// Forgets the session: its jobs, edits and the preview's buffers.
@(private = "file")
rigger_session_end :: proc() {
	s := &app.rigger
	rigger_abandon()
	job_drop(&s.checked)
	append(&s.closing, ..s.kept[:])
	clear(&s.kept)
	delete(s.dock.search.text)
	s.dock = {}
	virtual.arena_free_all(s.arena)
	s.undo, s.redo = nil, nil
	s.bone_edits, s.loaded_template = nil, ""
	s.fixes = {loaded_counts = s.fixes.loaded_counts}
	s.typing_centerline = false
	field_set(&s.new_bone_name, "")
	s.creature_open, s.up_open = false, false
	clear(&s.bends)
	rigger_forget_save()
	s.wizard, s.goal = nil, .None
	s.confirm_original = false
	s.allow_deformation_errors = false
	s.drop_extras, s.new_skin, s.joint_volume = false, false, false
	s.work_error, s.save_error, s.bone_edit_error, s.template_message, s.template_error = "", "", "", "", ""
	s.selected_point, s.selected_bone, s.look_role, s.pose_error = "", "", "", ""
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
		changed := model_list_changed(.Rigger)
		append(&s.kept, job)
		_ = domain.rig_wizard_accept_continuation(w, job.rigger.wizard)
		rigger_fixes_continue(job.rigger.reset)
		s.allow_deformation_errors = false
		rigger_forget_save()
		s.dock.issue = 0
		if job.rigger.reset {
			clear(&s.bone_edits)
			s.loaded_template = ""
			field_set(&s.centerline_field, centerline_text(w.anatomy.symmetry_plane_x))
			s.open, s.selected_point, s.selected_bone, s.look_role = .Body, "", "", ""
			s.pose, s.pose_error = .Original, ""
			clear(&s.bends)
			rigger_reset_camera()
			clear(&s.undo)
			clear(&s.redo)
		}
		if !changed {
			// Finger joints saved before came back.
			model_list_saved(.Rigger)
		}
		rigger_view_changed()
	case usecases.progress_cancelled(&job.progress):
		s.goal = .None
		job_drop(&job)
		return
	case:
		s.work_error = job.error != "" ? keep_text(job.error) : "Prepared rigging results are out of date."
		s.work_step = job.kind == .Rig_Profile || s.goal == .Rig && w.step == .Right_Hand ? .Rig : rigger_step_of(w)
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
	if w == nil || s.working != nil || s.goal == .None {
		return
	}
	reached := false
	if w.creature != .None {
		reached = s.goal == .Body ? w.step == .Body : w.rig != nil
		if w.rig != nil && s.goal == .Rig {
			s.open = .Rig
		}
		if reached {
			s.goal = .None
			return
		}
		job := job_new(.Rig_Continue)
		job.rigger.wizard = rigger_copy(job, w)
		s.working = job_go_reading(job, ..rigger_reads())
		return
	}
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
	w.drop_extras, w.new_skin = s.drop_extras, s.new_skin
	w.joint_volume = s.joint_volume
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
	if s.wizard != nil && s.wizard.creature == .None {
		if p := s.profiles[s.profile]; p != nil {
			append(&reads, p)
		}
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
	// A generated rig is only a completed goal for its own profile.
	if goal == .Rig && rigger_rig_stale() {
		_ = domain.rig_wizard_back(s.wizard)
		rigger_view_changed()
	}
	// Hands detected again: back to the body step first.
	if goal == .Hands {
		for s.wizard.step != .Body && s.wizard.step != .Centerline {
			_ = domain.rig_wizard_back(s.wizard)
		}
		rigger_view_changed()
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
		rigger_cancel_load()
		rigger_restore_choices()
	case s.working != nil:
		usecases.progress_cancel(&s.working.progress)
		domain.rig_progress_cancel(&s.working.rigger.progress)
		append(&s.abandoned, s.working)
		s.working, s.goal = nil, .None
	case s.saving != nil:
		usecases.progress_cancel(&s.saving.progress)
		append(&s.abandoned, s.saving)
		s.saving = nil
	}
}

// The File tab's choices are those of the character shown.
@(private = "file")
rigger_restore_choices :: proc() {
	s := &app.rigger
	s.aim = .None
	if s.wizard != nil {
		read := &s.kept[0].rigger
		s.strip_rig, s.up, s.facing, s.turn_at = read.strip_rig, read.up, read.facing, read.turn_at
	}
}

// A load can finish between the cancel click and the next poll. Its
// character caches must be released before its arena is retired.
@(private = "file")
rigger_cancel_load :: proc() {
	s := &app.rigger
	if s.loading != nil {
		domain.rig_progress_cancel(&s.loading.rigger.progress)
		usecases.progress_cancel(&s.loading.progress)
		append(&s.closing, s.loading)
		s.loading = nil
	}
}

@(private)
rigger_forget_save :: proc() {
	s := &app.rigger
	job_drop(&s.saved)
	s.save_error = ""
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

@(private)
hands_detected :: proc(w: ^domain.Rig_Wizard) -> bool {
	return w != nil && (w.step == .Right_Hand || w.step == .Generating || w.step == .Validation || w.step == .Finish)
}

// Moves a point by hand, as one undoable edit.
rigger_move_point :: proc(role: string, to: [3]f32) {
	s := &app.rigger
	w := s.wizard
	point, ok := domain.rig_anatomy_find(w.anatomy, role)
	if !ok || point.position == to || s.saving != nil || s.working != nil {
		return
	}
	// Keep the hand landmarks editable while invalidating a generated rig.
	// Correcting directly from Validation would return to Body mid-drag.
	if w.rig != nil && w.creature == .None && presenters.rig_role_is_hand_point(role) {
		_ = domain.rig_wizard_back(w)
	}
	geometric: Maybe(domain.Rig_Landmark)
	for g in w.anatomy.geometric_hand_points {
		if g.role == role {
			geometric = g
		}
	}
	context.allocator = virtual.arena_allocator(s.arena)
	if rw_correct(w, role, to) {
		s.fixes.message = "Unsaved fixes"
		after, _ := domain.rig_anatomy_find(w.anatomy, role)
		// Keep the original position, confidence and hand geometry across
		// every frame of a single scrub, just as for a viewport drag.
		last := len(s.undo) - 1
		if ui.scrubbing != 0 && s.dock.point_scrub == ui.scrubbing && last >= 0 && s.undo[last].role == role {
			s.undo[last].after.point = after
		} else {
			append(&s.undo, Rigger_Edit{role = role, before = {point = point}, after = {point = after}, geometric = geometric})
		}
		s.dock.point_scrub = ui.scrubbing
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
	if x == before.point.position.x || w.step != .Centerline || s.saving != nil || s.working != nil {
		return
	}
	context.allocator = virtual.arena_allocator(s.arena)
	rw_correct_centerline(w, x)
	s.fixes.message = "Unsaved fixes"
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
	if s.wizard == nil || s.working != nil || s.saving != nil || ui.scrubbing != 0 {
		return
	}
	if len(from) == 0 {
		rigger_turn_back(redo)
		return
	}
	w := s.wizard
	// Redetecting fewer fingers can remove the subject of older edits.
	for len(from) > 0 {
		last := from[len(from) - 1]
		if last.centerline || domain.rig_anatomy_has(w.anatomy, last.role) {
			break
		}
		pop(from)
	}
	if len(from) == 0 {
		return
	}
	edit := pop(from)
	at := redo ? edit.after : edit.before
	context.allocator = virtual.arena_allocator(s.arena)
	if edit.centerline {
		for w.step != .Centerline {
			_ = domain.rig_wizard_back(w)
		}
		x := at.point.position.x
		rw_correct_centerline(w, x)
		w.anatomy.centerline_corrected, w.centerline_changed = at.corrected, at.changed
		field_set(&s.centerline_field, centerline_text(x))
		s.dock.invalid_line = false
		s.open = .Body
	} else {
		if w.rig != nil && w.creature == .None && presenters.rig_role_is_hand_point(edit.role) {
			_ = domain.rig_wizard_back(w)
		}
		rw_restore_point(w, at.point, redo ? nil : edit.geometric)
		rigger_select_point(edit.role)
	}
	append(to, edit)
	s.fixes.message = "Unsaved fixes"
	s.typing_centerline = false
	rigger_view_changed()
}

// What the primary button does now, its label, and why it cannot (shown
// beside it, rule NP6).
Rigger_Action :: enum {
	Choose_File,
	Gmod_Override,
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
	case s.open == .File && s.gmod_source != "":
		return .Gmod_Override, s.gmod_mode == 0 ? "Extract to folder…" : "Save override…", ""
	case w == nil:
		return .Choose_File, "Choose file…", ""
	case s.open == .File && s.load_error == "" && w.creature == .None && s.strip_rig != s.kept[0].rigger.strip_rig:
		return .Choose_File, "Choose file…", "Reload to apply the change, or cancel it."
	case w.creature == .None && w.step == .Centerline && s.dock.invalid_line:
		return .Detect_Body, "Detect body points", "Enter a finite number for Centerline X."
	case w.creature == .None && w.step == .Centerline && w.centerline_changed:
		return .Detect_Body, "Detect body points", ""
	case w.creature == .None && !hands_detected(w):
		return .Detect_Hands, "Detect hands", ""
	case w.rig == nil || rigger_rig_stale():
		return .Generate, "Generate rig", ""
	}
	if s.fixes.blocked != "" {
		return .Save, "Save rig", "Check saved attachments in Test before exporting."
	}
	if reason := presenters.rig_save_blocked(w.rig.report); reason != "" {
		if !domain.rig_report_can_override(w.rig.report) {
			return .Save, "Save rig", reason
		}
		if !s.allow_deformation_errors {
			return .Save, "Save rig", "Review the rig or select Force export anyway in Rig or Save."
		}
	}
	if s.saved != nil {
		return .Save, "Save rig", "Saved. Change the filename or folder to save again."
	}
	return .Save, s.allow_deformation_errors ? "Force export" : "Save rig", rigger_save_problem()
}

// Whether the rig shown was made with another profile than the one chosen.
@(private)
rigger_rig_stale :: proc() -> bool {
	s := &app.rigger
	w := s.wizard
	if w == nil || w.rig == nil {
		return false
	}
	if w.creature != .None {
		return w.step == .Body
	}
	profile := s.profiles[s.profile]
	return profile == nil || w.rig.profile != profile.rigger.profile || w.joint_volume != s.joint_volume || rigger_source_stale()
}

// Whether the rig shown was made with other choices for the file's own
// skin and extra bones than those ticked.
@(private = "file")
rigger_source_stale :: proc() -> bool {
	s := &app.rigger
	w := s.wizard
	kept := domain.rig_extras_of(w.character)
	return kept != nil && (kept.skinned && w.rig.authored == s.new_skin || w.rig.extra_bones > 0 && w.rig.extras_dropped != s.drop_extras)
}

rigger_primary :: proc(action: Rigger_Action) {
	app.rigger.dock.picker = false
	switch action {
	case .Choose_File:
		dialog_open_file(.Rigger_File)
	case .Gmod_Override:
		if app.rigger.gmod_mode == 0 {
			dialog_open_folder(.Rigger_Gmod_Folder, "")
		} else {
			dialog_save_file(.Rigger_Gmod_Output)
		}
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
	// The live wizard can be edited after Cancel while the exporter winds down.
	job.rigger.wizard = new(domain.Rig_Wizard, job_allocator(job))
	job.rigger.wizard^ = s.wizard^
	job.rigger.request = {job_text(job, request.file_name), job_text(job, request.directory), request.formats}
	creature := s.wizard.creature != .None
	job.rigger.ragdoll = s.ragdoll_on && .Vmdl in request.formats
	job.rigger.sway = s.sway_on && .Vmdl in request.formats
	job.rigger.allow_deformation_errors = s.allow_deformation_errors
	job.rigger.meshopt = s.meshopt
	job.rigger.match_height = !creature && s.match_height
	job.rigger.z_up = s.z_up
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
	if s.open == .File && s.gmod_source != "" {
		if s.gmod_mode == 0 {
			args := make([dynamic]string, context.temp_allocator)
			append(&args, "rig", s.gmod_source, "--extract", "--to", s.gmod_output != "" ? s.gmod_output : "FOLDER")
			for f in s.gmod_formats {append(&args, fmt.tprintf("--%s", domain.RIG_EXPORT_FORMAT_NAMES[f]))}
			return presenters.toolgun_command(..args[:])
		}
		return presenters.toolgun_command("rig", s.gmod_source, "--gmod-compat", "--to", s.gmod_output != "" ? s.gmod_output : "00_sbox.gma")
	}
	if s.wizard == nil {
		return presenters.rig_command({path = "FILE", profile = s.profile, creature = s.creature, facing = s.facing, up = s.up, fingers = s.fingers, strip_rig = s.creature == .None && s.strip_rig})
	}
	creature := s.wizard.creature != .None
	c := presenters.Rig_Command {
		path      = s.kept[0].path,
		strip_rig = !creature && s.kept[0].rigger.strip_rig,
		profile   = s.profile,
		creature  = s.kept[0].rigger.creature,
		facing    = s.kept[0].rigger.facing,
		up        = s.kept[0].rigger.up,
		template_path = s.loaded_template,
		bone_edits = s.bone_edits[:],
		fingers   = s.fingers,
	}
	if w := s.wizard; w != nil {
		if !creature && w.anatomy.centerline_corrected {
			c.centerline = w.anatomy.symmetry_plane_x
		}
		c.points = w.anatomy.points[:]
		c.attachments = s.fixes.bindings
	}
	files, _, _, _ := rigger_save_plan()
	c.hand_prior = !creature && s.prior_on
	c.no_ragdoll = !s.ragdoll_on && .Vmdl in s.formats
	c.sway = s.sway_on && .Vmdl in s.formats
	c.allow_deformation_errors = s.allow_deformation_errors
	c.drop_extras, c.new_skin = !creature && s.drop_extras, !creature && s.new_skin
	c.joint_volume = !creature && s.joint_volume
	c.meshopt = s.meshopt
	c.match_height = !creature && s.match_height
	c.z_up = s.z_up && s.formats & {.Fbx, .Obj} != {}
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
	s := &app.rigger
	if ui.scrubbing == 0 || ui.pressed {
		s.dock.point_scrub = 0
	}
	if s.wizard != nil && s.wizard.rig == nil {
		s.allow_deformation_errors = false
		if s.saved != nil || s.save_error != "" {
			rigger_forget_save()
		}
	}
	if ok, _ := step_reachable(s.open); !ok {
		s.open = rigger_step_of(s.wizard)
	}
	d := &s.dock
	narrow := workspace_width() < 540
	stack := ui.height / ui.scale - WORKBAR_HEIGHT - STATUS_HEIGHT >= (narrow ? 412 : 380)
	tree := stack && !ui.hide_tree
	if tree {
		d.picker = false
	}
	// The preview owns the entire drag, even if the pointer ends over a
	// tab or the primary action. Only the canvas consumes this release.
	drag_release := s.camera.dragging && ui.released
	if drag_release || ui.work.dock_dragging && ui.released {
		ui.released = false
		ui.again = true
	}
	if d.menu && ui.pressed && !hovered(clay.ID("rigger-view-menu")) && !hovered(clay.ID("rigger-view-button")) {
		d.menu = false
	}
	switch {
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Rigger_File)
	case s.open == .Test && ui.work.editing == 0 && key_pressed(sdl.K_Z, CTRL) && len(s.fixes.undo) > 0 && !rigger_busy():
		rigger_apply_bindings(s.fixes.undo[len(s.fixes.undo) - 1], true)
	case s.fixes.picking && key_pressed(sdl.K_ESCAPE):
		s.fixes.picking = false
	case ui.work.editing == 0 && key_pressed(sdl.K_Z, CTRL):
		rigger_undo(false)
	case ui.work.editing == 0 && (key_pressed(sdl.K_Z, CTRL + SHIFT) || key_pressed(sdl.K_Y, CTRL) || key_pressed(sdl.K_R, CTRL)):
		rigger_undo(true)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(rigger_command())
	case s.wizard != nil && key_pressed(sdl.K_F, CTRL):
		d.picker, d.properties, d.menu = !tree, true, false
		focus_on(clay.ID("rigger-search"))
	case d.menu && key_pressed(sdl.K_ESCAPE):
		d.menu = false
		focus_on(clay.ID("rigger-view-button"))
	case s.camera.dragging && key_pressed(sdl.K_ESCAPE):
		rigger_cancel_drag()
	case s.aim != .None && s.loading == nil && key_pressed(sdl.K_ESCAPE):
		s.aim = .None
	case s.dock.point_scrub != 0 && s.dock.point_scrub == ui.scrubbing && key_pressed(sdl.K_ESCAPE):
		// Undo restores the detected/adjusted state as well as the coordinates.
		ui.scrubbing, s.dock.point_scrub = 0, 0
		rigger_undo(false)
		clear(&s.redo)
	case ui.scrubbing == 0 && ui.work.editing == 0 && key_pressed(sdl.K_ESCAPE):
		switch {
		case s.loading != nil || s.working != nil || s.saving != nil:
			rigger_cancel()
		case ui.focus == clay.ID("rigger-search").id && field_text(&s.dock.search) != "":
			field_set(&s.dock.search, "")
		case s.dock.picker:
			s.dock.picker = false
		}
	case ui.scrubbing == 0 && ui.work.editing == 0 && key_pressed(sdl.K_RETURN, CTRL):
		action, _, blocked := rigger_action()
		if blocked == "" && !rigger_busy() {
			rigger_primary(action)
		}
	}

	t := ui.theme
	if clay.UI(clay.ID("rigger-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		work_viewport()
		rigger_header(narrow)
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			if row, _ := model_list_dock(.Rigger, rigger_shown_path(), rigger_none()); row != nil {
				rigger_open_file(row.path)
			}
			if !narrow || !d.properties {
				rigger_center(drag_release)
			} else {
				d.menu = false
				rigger_end_drag()
			}
			if !narrow {
				work_dock_splitter()
			}
			if !narrow || d.properties {
				d.width = narrow ? workspace_width() : work_dock_width()
				if stack {
					work_tree_toggle()
				}
				rigger_panel(tree)
			}
		}
	}
	if ui.focus != clay.ID("rigger-centerline").id && (s.typing_centerline || d.invalid_line) {
		field_set(&s.centerline_field, centerline_text(s.wizard.anatomy.symmetry_plane_x))
		s.typing_centerline, d.invalid_line = false, false
	}
	is_hand_point := s.wizard != nil && s.wizard.creature == .None && presenters.rig_role_is_hand_point(s.selected_point)
	if (s.open == .Body || s.open == .Hands) && s.selected_point != "" && !ui.text_field && ui.scrubbing == 0 && is_hand_point == (s.open == .Hands) {
		nudge_point(s.selected_point)
	}
}

// No character is open or being read.
rigger_none :: proc() -> bool {
	s := &app.rigger
	return s.wizard == nil && s.loading == nil && s.gmod_source == ""
}

rigger_shown_path :: proc() -> string {
	s := &app.rigger
	return s.loading == nil && s.wizard != nil ? s.kept[0].path : s.path
}

// What another character would lose, for the project's list: every point,
// bone and binding changed by hand.
rigger_list_changes :: proc() -> string {
	s := &app.rigger
	if s.wizard == nil {
		return ""
	}
	// As the command has them: the undo list is emptied by steps that keep
	// the points where they were put.
	anatomy := s.wizard.anatomy
	c := presenters.Rig_Command {
		path          = "FILE",
		creature      = s.wizard.creature,
		template_path = s.loaded_template,
		bone_edits    = s.bone_edits[:],
		fingers       = s.fingers,
		points        = anatomy.points[:],
		attachments   = s.fixes.bindings,
	}
	if anatomy.centerline_corrected {
		c.centerline = anatomy.symmetry_plane_x
	}
	return presenters.rig_command(c)
}

rigger_list_jobs :: proc() -> domain.Hand_Edits_At {
	s := &app.rigger
	return model_list_at(len(s.kept) > 0 ? s.kept[0] : nil, s.saving, s.saved)
}

@(private = "file")
rigger_header :: proc(narrow: bool) {
	s := &app.rigger
	action, primary, blocked := rigger_action()
	busy := rigger_busy()
	path := s.path
	if s.loading == nil {
		path = s.wizard == nil ? "" : s.kept[0].path
	}
	if s.open == .File && s.gmod_source != "" {path = s.gmod_source}
	if workbar(path) {
		model_list_button(.Rigger)
		if !narrow {
			rigger_actions(action, primary, blocked, busy)
		}
	}
	if narrow {
		if clay.UI()({layout = {sizing = {grow(), fixed(32)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_1), childAlignment = {y = .Center}}, backgroundColor = ui.theme.surface}) {
			@(static) views := [?]string{"Preview", "Properties"}
			view := s.dock.properties ? 1 : 0
			if segmented("rigger-page", views[:], &view) {
				s.dock.properties = view == 1
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			rigger_actions(action, primary, blocked, busy)
		}
	}
	work_command(rigger_command())
	detail := ""
	if w := s.wizard; w != nil {
		if w.rig != nil {
			detail = presenters.plural(len(w.rig.bones), "bone", "bones")
		} else {
			detail = fmt.tprintf("%s vertices", presenters.thousands(s.view.mesh.vertex_count))
		}
	}
	switch {
	case busy:
		line := ""
		if s.working != nil {
			stage, done, total := domain.rig_progress_read(&s.working.rigger.progress)
			line = presenters.rig_stage_text(stage, done, total)
		}
		work_status(line != "" ? line : rigger_busy_label(), detail)
	case s.load_error != "" && s.open == .File:
		work_status(s.load_error, detail, .Error)
	case s.work_error != "":
		work_status(s.work_error, detail, .Error)
	case s.save_error != "":
		work_status(s.save_error, detail, .Error)
	case s.open == .Test && s.pose_error != "":
		work_status(s.pose_error, detail, .Error)
	case s.saved != nil:
		work_status(presenters.plural(len(s.saved.rigger.files), "file saved", "files saved"), detail, .Success)
	case blocked != "":
		work_status(blocked, detail, .Warning)
	case s.allow_deformation_errors:
		work_status("Force export enabled. Check the rig in motion before use.", detail, .Warning)
	case s.open == .Test:
		work_status("Preview only · Ctrl+Left / Right to bend", detail)
	case s.open == .Body || s.open == .Hands:
		work_status("Ctrl+arrows to move · Shift for 10 cm · Ctrl+Z to undo · Ctrl+R to redo", detail)
	case:
		work_status("", detail)
	}
}

@(private = "file")
rigger_actions :: proc(action: Rigger_Action, primary, blocked: string, busy: bool) {
	s := &app.rigger
	if s.loading != nil || s.working != nil || s.saving != nil {
		if button("rigger-stop", "Cancel") {
			rigger_cancel()
		}
		if workspace_width() < 400 {
			return
		}
	} else if workspace_width() >= 800 {
		label("Ctrl+Enter", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
	}
	if button("rigger-primary", busy ? rigger_busy_label() : primary, .Primary, enabled = blocked == "" && !busy) {
		rigger_primary(action)
	}
	if blocked != "" && !busy && hovered(clay.ID("rigger-primary")) {
		tooltip(blocked, .Regular)
	}
}

// What the primary button reads while a job runs (rule SW2).
@(private = "file")
rigger_busy_label :: proc() -> string {
	s := &app.rigger
	switch {
	case s.gmod_job != nil:
		return s.gmod_job.rigger.extract ? "Extracting…" : "Converting…"
	case s.loading != nil:
		return "Reading…"
	case s.saving != nil:
		return "Saving…"
	case s.goal == .Rig:
		return "Generating…"
	case s.working != nil:
		return "Detecting…"
	case s.checking != nil:
		return "Checking…"
	}
	return "Waiting…"
}

// The outliner and properties scroll independently. Short windows swap
// the properties for a full-height picker without moving the viewport.
@(private = "file")
rigger_panel :: proc(tree: bool) {
	s := &app.rigger
	t := ui.theme
	if clay.UI(clay.ID("rigger-panel"))({
		layout = {sizing = {fixed(s.dock.width), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = t.background,
	}) {
		if s.dock.picker {
			rigger_tree(true)
			return
		}
		if tree {
			rigger_tree(false)
		}
		if clay.UI()({
			layout = {sizing = {grow(), fixed(30)}, padding = pad(SPACE_1, SPACE_1), childGap = 2},
			backgroundColor = t.header,
		}) {
			creature := rigger_is_creature()
			for step in Rigger_Step {
				if creature && step == .Hands {
					continue
				}
				rigger_step_tab(step)
			}
		}
		step := s.open
		if clay.UI()({
			layout = {sizing = {grow(), fixed(28)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
			backgroundColor = t.faint,
		}) {
			heading(RIGGER_STEP_NAMES[step])
			text, g := step_summary(step)
			if g != .None {
				glyph(g, SIZE_SMALL)
			}
			status_text("rigger-step-detail", text, .Regular)
			if !tree && s.wizard != nil && link("rigger-picker", rigger_tree_title(), size = SIZE_SMALL) {
				s.dock.picker, s.dock.focus_search = true, true
			}
		}
		rigger_inspector(step)
	}
}

rigger_field_width :: proc() -> f32 {
	return app.rigger.dock.width - 2 * SPACE_3
}

// Whether a step can be opened, and why not.
@(private = "file")
step_reachable :: proc(step: Rigger_Step) -> (ok: bool, reason: string) {
	s := &app.rigger
	w := s.wizard
	switch step {
	case .File:
		return true, ""
	case .Body, .Save:
		if w == nil {
			return false, "Open a file first"
		}
	case .Hands:
		if w == nil {
			return false, "Open a file first"
		}
		if w.creature != .None {
			return false, "Creatures skip hand detection"
		}
	case .Rig:
		if w == nil {
			return false, "Open a file first"
		}
		if w.creature == .None && !hands_detected(w) && s.goal != .Rig && !(s.work_error != "" && s.work_step == .Rig) {
			return false, "Detect the hands first"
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
		if s.loading != nil {
			return "Reading…", .None
		}
		if w == nil {
			return "No file", .None
		}
		return filepath.base(s.kept[0].path), len(w.character.import_warnings) > 0 ? .Warning : .Success
	case .Body:
		if w == nil {
			return "", .None
		}
		if w.creature != .None {
			adjusted := 0
			for p in w.anatomy.points {
				if p.corrected {
					adjusted += 1
				}
			}
			text = presenters.plural(len(w.creature_bones), "joint", "joints")
			if adjusted > 0 {
				text = fmt.tprintf("%s, %d adjusted", text, adjusted)
			}
			return text, w.rig != nil ? .Success : .None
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
		name := w != nil && w.creature != .None ? presenters.rig_creature_label(w.creature) : presenters.RIG_PROFILES[s.profile].name
		if w == nil || w.rig == nil || rigger_rig_stale() {
			return name, .None
		}
		summary, errors, warnings := presenters.rig_report_summary(w.rig.report)
		return summary, errors > 0 ? .Error : warnings > 0 ? .Warning : .Success
	case .Test:
		if w != nil && w.creature != .None {
			return s.pose == .Original ? "Original" : "Test pose", .None
		}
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
	creature := w.creature != .None
	if creature && hands {
		return
	}
	for p in w.anatomy.points {
		if !creature && (p.role == "Root" || presenters.rig_role_is_hand_point(p.role) != hands) {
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
rigger_step_tab :: proc(step: Rigger_Step) {
	s := &app.rigger
	t := ui.theme
	reachable, reason := step_reachable(step)
	id := clay.ID("rigger-step", u32(step))
	focused := reachable && focusable(id)
	if reachable && (clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE))) {
		focus_on(id)
		s.open = step
	}
	open := s.open == step
	failed := step == .File && s.load_error != "" || step == .Save && s.save_error != "" ||
	          step == .Test && s.pose_error != "" || step == s.work_step && s.work_error != ""
	if clay.UI(id)({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(id, open, {}, reachable),
		border = action_focus(focused), cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		ink := !reachable ? t.disabled : open ? t.on_accent : failed ? t.error : t.text_muted
		label(step == .Body ? "Body" : RIGGER_STEP_NAMES[step], ink, SIZE_SMALL, open ? .Semibold : .Regular, .None)
	}
	if hovered(id) {
		detail := reason
		if reachable {
			detail, _ = step_summary(step)
			if failed {
				detail = "Failed"
			}
		}
		if detail != "" {
			tooltip(fmt.tprintf("%s · %s", RIGGER_STEP_NAMES[step], detail), .Regular)
		}
	}
}

@(private = "file")
rigger_inspector :: proc(step: Rigger_Step) {
	s := &app.rigger
	scroll := clay.ID("rigger-inspector", u32(step))
	start := len(ui.order)
	if clay.UI(scroll)({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if s.work_error != "" && s.work_step == step {
			if failure_banner("rigger-work", s.work_error) {
				rigger_retry()
			}
		}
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
	if s.dock.last_focus != ui.focus {
		s.dock.last_focus = ui.focus
		for item in ui.order[start:] {
			if item == ui.focus {
				rigger_reveal(scroll, {id = item})
				break
			}
		}
	}
}

// The workbar keeps Cancel available even if the user changes steps.
@(private)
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
	muted(break_long_words(line, .Regular, pxu(SIZE_SMALL), px(rigger_field_width())), SIZE_SMALL)
	progress_bar(total > 0 ? done * 1000 / total : -1)
}

// A step that failed: the use case's message where it failed, with Try
// again and Copy details (rules ER1, ER2, ER7). Reports Try again.
@(private = "file")
failure_banner :: proc(id, message: string, retry := true) -> (again: bool) {
	error_banner(message)
	if row() {
		again = button(id, "Try again", enabled = retry && !rigger_busy())
		if button(id, "Copy details", index = 1) {
			copy_text(message)
		}
	}
	return
}

// A message from a use case at the step it concerns (rules ER1, ER2).
@(private)
error_banner :: proc(message: string, g := Glyph.Error) {
	if banner(g) {
		glyph(g)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			body(break_long_words(message, .Regular, pxu(SIZE_BODY), px(rigger_field_width() - 2 * SPACE_3 - SPACE_2 - SIZE_BODY)))
		}
	}
}

@(private = "file")
file_step :: proc() {
	s := &app.rigger
	t := ui.theme
	if s.gmod_source != "" {
		rigger_gmod_panel()
		return
	}
	rigger_creature_picker()
	if s.wizard == nil && s.loading == nil && s.load_error == "" {
		heading("Character mesh")
		muted(s.creature == .None ? "Choose a humanoid in a T or A pose." : "Choose a character or creature mesh.", SIZE_SMALL)
		label("FBX, OBJ, glTF, GLB, Source MDL", t.text_muted, SIZE_SMALL, wrap = .None)
	}
	if s.loading != nil {
		busy_line(s.loading, fmt.tprintf("Reading %s and detecting its %s", filepath.base(s.path), s.creature == .None ? "body points" : "joints"))
	}
	if s.load_error != "" {
		if failure_banner("rigger-load", fmt.tprintf("%s: %s", filepath.base(s.path), s.load_error)) {
			if s.wizard != nil && s.path != s.kept[0].path {
				rigger_open_file(s.path)
			} else {
				rigger_read_file(s.path)
			}
		}
		if s.wizard == nil {
			if row() {
				if button("rigger-choose-file", "Choose another file…", enabled = s.loading == nil) {
					dialog_open_file(.Rigger_File)
				}
				label("Ctrl+O", t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
	if s.loading == nil && s.creature == .None {
		rigger_strip_option()
	}
	if s.loading == nil {
		if button("gmod-source-file", "GMod addon…", enabled = !rigger_busy()) {
			if strings.equal_fold(filepath.ext(s.path), ".mdl") {
				rigger_gmod_select(s.path)
			} else {
				dialog_open_file(.Rigger_Gmod_Source)
			}
		}
		muted("Extract, convert, re-rig or make a mount fix.", SIZE_SMALL)
	}
	if s.wizard != nil {
		path_line("rigger-source", s.kept[0].path, t.text)
		pose := s.wizard.creature == .None ? s.wizard.anatomy.pose : domain.Rig_Character_Pose.Auto
		label(presenters.rig_character_text(s.wizard.character^, pose), t.text_muted, SIZE_SMALL)
		if row() {
			if button("rigger-choose-file", "Choose another file…", enabled = s.loading == nil) {
				dialog_open_file(.Rigger_File)
			}
			label("Ctrl+O", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		if s.wizard.creature == .None {
			rigger_existing_skin()
		}
		for warning in s.wizard.character.import_warnings {
			error_banner(warning, .Warning)
		}
	}
}

@(private = "file")
rigger_creature_picker :: proc() {
	s := &app.rigger
	t := ui.theme
	idle := s.loading == nil && s.working == nil && s.saving == nil
	if column(SPACE_1) {
		label("Anatomy", t.text, SIZE_SMALL, .Semibold, .None)
		choices: [len(domain.Creature_Kind)]string
		for kind, i in domain.Creature_Kind {
			choices[i] = presenters.rig_creature_label(kind)
		}
		selected := int(s.creature)
		inert := ui.inert
		ui.inert ||= !idle
		if choice_menu(&s.creature_menu, "rigger-creature", &s.creature_open, choices[:], &selected, rigger_field_width()) {
			rigger_choose_creature(domain.Creature_Kind(selected))
		}
		ui.inert = inert
		switch s.creature {
		case .None:
			muted("Humanoid T or A pose with reference skeleton.", SIZE_SMALL)
		case .Auto:
			if s.wizard != nil && s.wizard.creature != .None {
				muted(fmt.tprintf("Detected: %s. Change anatomy or front direction to reload.", presenters.rig_creature_label(s.wizard.creature)), SIZE_SMALL)
			} else {
				muted("Classifies quadrupeds, winged humanoids, birds, dragons, spiders, insects, snakes and generic meshes.", SIZE_SMALL)
			}
		case .Existing:
			muted("Edit rest positions and hierarchy, then rebind weights to the mesh.", SIZE_SMALL)
		case .Quadruped, .Winged_Humanoid, .Bird, .Dragon, .Spider, .Insect, .Snake, .Generic:
			muted("Creature skeleton fit. Change anatomy or front direction to reload.", SIZE_SMALL)
		}
	}
	if s.creature == .None {
		if column(SPACE_1) {
			label("Up direction", t.text, SIZE_SMALL, .Semibold, .None)
			choices: [len(domain.Rig_Up)]string
			for up, i in domain.Rig_Up {
				choices[i] = presenters.rig_up_label(up)
			}
			selected := int(s.up)
			inert := ui.inert
			ui.inert ||= !idle
			if choice_menu(&s.up_menu, "rigger-up", &s.up_open, choices[:], &selected, rigger_field_width()) && int(s.up) != selected {
				s.aim = .None
				rigger_turn(domain.Rig_Up(selected), s.facing)
			}
			ui.inert = inert
			muted(s.up == .Auto ? "Turns a character that lies down upright." : "The axis that pointed up in the file is on top now.", SIZE_SMALL)
		}
	}
	if column(SPACE_1) {
		label("Front direction", t.text, SIZE_SMALL, .Semibold, .None)
		@(static) facing_labels := [?]string{"Auto", "+Z", "-Z", "+X", "-X"}
		facing_i := int(s.facing)
		if segmented("rigger-facing", facing_labels[:], &facing_i, enabled = idle) {
			rigger_choose_facing(domain.Creature_Facing(facing_i))
		}
		if s.wizard != nil {
			if button("rigger-aim-start", rigger_is_creature() ? "Click the front in the 3D view" : "Click the head in the 3D view", enabled = idle) {
				rigger_aim_start()
			}
		}
	}
}

@(private = "file")
rigger_strip_option :: proc() {
	s := &app.rigger
	loaded := s.wizard != nil && s.load_error == ""
	active := loaded && s.kept[0].rigger.strip_rig
	if loaded && !active && !s.wizard.character.has_existing_skin && len(s.wizard.character.existing_bones) == 0 {
		return
	}
	idle := s.working == nil && s.saving == nil
	if row() {
		checkbox("rigger-strip-rig", &s.strip_rig, enabled = idle)
		label("Strip existing rig", ui.theme.text, SIZE_BODY)
	}
	muted("Find joints and calculate weights from the mesh alone. The original file stays unchanged.", SIZE_SMALL)
	if loaded && s.strip_rig != active {
		muted("Reloading resets your edits to this character.", SIZE_SMALL)
		if row() {
			if button("rigger-reload", "Reload", enabled = idle) {
				rigger_read_file(s.kept[0].path)
			}
			if button("rigger-reload-cancel", "Cancel") {
				s.strip_rig = active
			}
		}
	}
}

// Opening the original in the Retargeter keeps the artist's skin. It
// must not depend on a generated rig passing, or replace work in progress.
@(private = "file")
rigger_existing_skin :: proc() {
	s := &app.rigger
	if !s.wizard.character.has_existing_skin {
		return
	}
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2)},
		backgroundColor = {255, 211, 48, 44},
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		glyph(.Warning)
		if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom, childGap = pxu(SPACE_1)}}) {
			label("This file already has skin weights.", ui.theme.text, SIZE_BODY, .Semibold)
			label("Keep the file's skin weights uses them as they are. Open the original to keep its skeleton too.", ui.theme.text, SIZE_SMALL)
		}
	}
	rigger_send_character(s.kept[0].path, "Open original in Retargeter")
}

@(private = "file")
rigger_send_character :: proc(path, caption: string) {
	s := &app.rigger
	r := &app.retarget
	onto := &r.rigs[.Target]
	replacing := onto.path != path || onto.shown == nil || onto.error != ""
	edits := clip_editor_shown() || replacing && onto.edited
	if !edits {
		s.confirm_original = false
	}
	open := false
	if s.confirm_original {
		muted("Replace unsaved mapping or clip edits in Retargeter?", SIZE_SMALL)
		if row() {
			open = button("rigger-replace-target", "Discard edits and open", .Primary)
			if button("rigger-keep-edits", "Cancel") {
				s.confirm_original = false
			}
		}
	} else if button("rigger-keep-skin", caption, .Primary, enabled = s.loading == nil && !smartport_busy()) {
		s.confirm_original = edits
		open = !edits
	}
	if open {
		s.confirm_original = false
		retarget_open_window()
		if windows[.Retarget].window != nil {
			r.pending_character = strings.clone(path, windows[.Retarget].ctx.allocator)
			windows[.Retarget].again = true
			if shot.path != "" && shot.window == .Rigger {
				shot.window = .Retarget
			}
		}
	}
}

@(private = "file")
body_step :: proc() {
	s := &app.rigger
	t := ui.theme
	w := s.wizard
	busy := s.working != nil || s.saving != nil
	busy_line(s.working, w.creature != .None ? "Generating creature rig" : "Detecting points")
	if w.creature != .None {
		if row(SPACE_1) {
			muted(fmt.tprintf("%s · Front %s", presenters.rig_creature_label(w.creature), presenters.rig_facing_label(s.kept[0].rigger.facing)), SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("rigger-change-creature-body", "Change", size = SIZE_SMALL) {
				s.open = .File
			}
		}
		rigger_point_editor(false)
		edit_row()
		creature_armature_editor(busy)
		creature_template_editor(busy)
		for warning in w.anatomy.warnings {
			error_banner(warning, .Warning)
		}
		return
	}
	rigger_point_editor(false)
	edit_row()
	if s.fixes.pending.version != 0 || s.fixes.problem != "" {
		muted(s.fixes.message, SIZE_SMALL)
		if s.fixes.problem != "" {
			error_banner(s.fixes.problem, .Warning)
		}
	}
	if column(SPACE_1) {
		if property_row("Centerline X (cm)", 116) {
			if !busy && w.step == .Centerline {
				if field("rigger-centerline", &s.centerline_field, invalid = s.dock.invalid_line, width = rigger_field_width() - 116 - GAP) {
					x, ok := strconv.parse_f32(strings.trim_space(field_text(&s.centerline_field)))
					s.dock.invalid_line = !ok || math.is_nan(x) || math.is_inf(x)
					if !s.dock.invalid_line {
						rigger_move_centerline(x, typed = true)
					}
				}
			} else {
				label(centerline_text(w.anatomy.symmetry_plane_x), t.text, SIZE_SMALL, .Mono, .None)
				if !busy && link("rigger-change-centerline", "Change", size = SIZE_SMALL) {
					for w.step != .Centerline {
						_ = domain.rig_wizard_back(w)
					}
					rigger_view_changed()
				}
			}
		}
		if s.dock.invalid_line {
			field_problem("Enter a finite number in centimetres.")
		} else if w.step == .Centerline && w.centerline_changed {
			muted("The body points are detected again from this line when you continue.", SIZE_SMALL)
		}
	}
	for warning in w.anatomy.warnings {
		error_banner(warning, .Warning)
	}
}

@(private = "file")
creature_armature_editor :: proc(busy: bool) {
	s := &app.rigger
	t := ui.theme
	w := s.wizard
	if column(SPACE_1) {
		label("Armature", t.text, SIZE_SMALL, .Semibold, .None)
		sel_idx := domain.rig_landmark_index(w.anatomy.points[:], s.selected_point)
		has_child := false
		if sel_idx >= 0 {
			for b in w.creature_bones {
				if b.parent == sel_idx {
					has_child = true
					break
				}
			}
		}
		can_remove := sel_idx > 0 && !has_child
		if property_row("Selected", 68) {
			label(sel_idx >= 0 ? presenters.rig_role_label(s.selected_point) : "None", t.text, SIZE_SMALL)
		}
		if property_row("New bone", 68) {
			_ = field("rigger-new-bone", &s.new_bone_name, "Auto (bone_01…)", width = rigger_field_width() - 68 - GAP)
		}
		if row(SPACE_1) {
			if button("rigger-add-bone", "Add child bone", enabled = !busy && sel_idx >= 0) {
				// Structural edits are also read by cancelled jobs as they
				// wind down, so keep them with the retained file, not the UI.
				alloc := job_allocator(s.kept[0])
				role, err := domain.rig_creature_add_bone(w, s.selected_point, field_text(&s.new_bone_name), alloc)
				if err != "" {
					s.bone_edit_error = keep_text(err)
				} else {
					context.allocator = virtual.arena_allocator(s.arena)
					append(&s.bone_edits, domain.Rig_Bone_Edit{false, fmt.aprintf("%s=%s", s.selected_point, role)})
					s.bone_edit_error = ""
					field_set(&s.new_bone_name, "")
					clear(&s.undo)
					clear(&s.redo)
					clear(&s.bends)
					s.pose, s.pose_error = .Original, ""
					s.allow_deformation_errors = false
					rigger_forget_save()
					rigger_select_point(role)
					rigger_view_changed()
				}
			}
			if button("rigger-remove-bone", "Remove leaf", enabled = !busy && can_remove) {
				parent_role := w.creature_bones[sel_idx].parent >= 0 ? w.creature_bones[w.creature_bones[sel_idx].parent].name : ""
				err := domain.rig_creature_remove_bone(w, s.selected_point, job_allocator(s.kept[0]))
				if err != "" {
					s.bone_edit_error = keep_text(err)
				} else {
					context.allocator = virtual.arena_allocator(s.arena)
					append(&s.bone_edits, domain.Rig_Bone_Edit{true, s.selected_point})
					s.bone_edit_error = ""
					clear(&s.undo)
					clear(&s.redo)
					clear(&s.bends)
					s.pose, s.pose_error = .Original, ""
					s.allow_deformation_errors = false
					rigger_forget_save()
					rigger_select_point(parent_role)
					rigger_view_changed()
				}
			}
		}
		if sel_idx == 0 {
			muted("Root joint cannot be removed. Select a non-root leaf bone to remove.", SIZE_SMALL)
		} else if has_child {
			muted("Remove child bones before removing this joint.", SIZE_SMALL)
		}
		if s.bone_edit_error != "" {
			error_banner(s.bone_edit_error)
		}
	}
}

@(private = "file")
creature_template_editor :: proc(busy: bool) {
	s := &app.rigger
	t := ui.theme
	w := s.wizard
	if column(SPACE_1) {
		label("Landmark template", t.text, SIZE_SMALL, .Semibold, .None)
		if property_row("Template", 68) {
			_ = field("rigger-template-path", &s.template_path, "path/to/template.json", width = rigger_field_width() - 68 - GAP, path = true)
		}
		if row(SPACE_1) {
			if button("rigger-save-template", "Save template", enabled = !busy) {
				path := strings.trim_space(field_text(&s.template_path))
				err := usecases.rig_save_creature_template(app.services, w, path)
				if err != "" {
					s.template_error = keep_text(err)
					s.template_message = ""
				} else {
					s.template_error = ""
					s.template_message = keep_text(fmt.tprintf("Saved %s", filepath.base(path)))
					clear(&s.bone_edits)
					s.loaded_template = strings.clone(path, virtual.arena_allocator(s.arena))
				}
			}
			if button("rigger-load-template", "Load template", enabled = !busy) {
				path := strings.trim_space(field_text(&s.template_path))
				previous_allocator := context.allocator
				context.allocator = job_allocator(s.kept[0])
				err := usecases.rig_apply_creature_template(app.services, w, path)
				context.allocator = previous_allocator
				if err != "" {
					s.template_error = keep_text(err)
					s.template_message = ""
				} else {
					s.template_error = ""
					s.template_message = keep_text(fmt.tprintf("Loaded %s", filepath.base(path)))
					clear(&s.bone_edits)
					s.loaded_template = strings.clone(path, virtual.arena_allocator(s.arena))
					s.bone_edit_error = ""
					clear(&s.undo)
					clear(&s.redo)
					clear(&s.bends)
					s.pose, s.pose_error = .Original, ""
					s.allow_deformation_errors = false
					rigger_forget_save()
					if !domain.rig_anatomy_has(w.anatomy, s.selected_point) {
						s.selected_point = len(w.anatomy.points) > 0 ? w.anatomy.points[0].role : ""
					}
					s.selected_bone = ""
					s.open = .Body
					rigger_view_changed()
				}
			}
		}
		if s.template_error != "" {
			error_banner(s.template_error)
		} else if s.template_message != "" {
			muted(s.template_message, SIZE_SMALL)
		}
	}
}

// Undo, redo and detect again.
@(private = "file")
edit_row :: proc() {
	s := &app.rigger
	busy := s.working != nil || s.saving != nil
	if row(SPACE_1) {
		if button("rigger-undo", "Undo", enabled = (len(s.undo) > 0 || rigger_can_turn_back(false)) && !busy) {
			rigger_undo(false)
		}
		if button("rigger-redo", "Redo", enabled = (len(s.redo) > 0 || rigger_can_turn_back(true)) && !busy) {
			rigger_undo(true)
		}
		if button("rigger-detect-again", "Detect again", enabled = !busy) {
			rigger_reset()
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
	if s.working != nil || s.saving != nil {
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
	w := s.wizard
	busy_line(s.working, w.step == .Left_Hand ? "Detecting the right hand" : "Detecting the left hand")
	if w.step == .Left_Hand || hands_detected(w) {
		if total, _, _ := point_counts(true); total > 0 {
			rigger_point_editor(true)
			edit_row()
		}
	}
	rigger_save_fixes_row()
	muted("Finger count includes the thumb.", SIZE_SMALL)
	hand_model_row()
	for side in domain.Rig_Side {
		if property_row(side == .L ? "Left hand" : "Right hand", 78) {
			choice := s.fingers[side] + 1
			if segmented(side == .L ? "rigger-fingers-l" : "rigger-fingers-r", HAND_COUNTS[:], &choice, enabled = s.working == nil && s.saving == nil) {
				s.fingers[side] = choice - 1
				s.fixes.message = "Unsaved fixes"
				detected := hands_detected(w) || w.step == .Left_Hand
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
}

// The MediaPipe hand model: on or off, and where it stands.
@(private = "file")
hand_model_row :: proc() {
	s := &app.rigger
	t := ui.theme
	if row() {
		if toggle("rigger-hand-model", &s.prior_on, enabled = s.loading == nil && s.working == nil && s.saving == nil) {
			gui_set(RIGGER_PRIOR_SETTING, s.prior_on ? "on" : "off")
			if s.prior_on {
				usecases.rig_hand_prior_warmup(s.prior)
			}
			refiner: domain.Rig_Hand_Refiner
			if s.prior_on {
				refiner = usecases.rig_hand_prior_refiner(s.prior)
			}
			if w := s.wizard; w != nil {
				w.hand_refiner = refiner
				if hands_detected(w) || w.step == .Left_Hand {
					// A preference change must affect this character too.
					w.anatomy.hand_refinements = {}
					rigger_run(.Hands)
				}
			}
		}
		label("Refine with the hand model", t.text, SIZE_SMALL, wrap = .None)
	}
	text := ""
	if s.prior_on {
		state, error := usecases.rig_hand_prior_state(s.prior)
		switch state {
		case .Idle, .Warming:
			text = "Loading hand model…"
		case .Ready:
		case .Unavailable:
			text = fmt.tprintf("The hand model is unavailable: %s. Hands come from the mesh's shape alone.", error)
		}
	}
	if text != "" {
		muted(break_long_words(text, .Regular, pxu(SIZE_SMALL), px(rigger_field_width())), SIZE_SMALL)
	}
}

@(private = "file")
rig_step :: proc() {
	s := &app.rigger
	t := ui.theme
	w := s.wizard
	busy := s.working != nil || s.saving != nil
	creature := w.creature != .None
	if s.working != nil && s.goal == .Rig {
		busy_line(s.working, s.working.kind == .Rig_Profile ? "Reading the profile" : "Generating the rig")
	}
	if creature {
		if column(SPACE_1) {
			label("Creature rig", t.text, SIZE_SMALL, .Semibold, .None)
			muted(fmt.tprintf("%s · %s", presenters.rig_creature_label(w.creature), presenters.plural(len(w.creature_bones), "joint", "joints")), SIZE_SMALL)
			if w.creature == .Existing {
				muted("Uses your edited rest positions and hierarchy; weights are rebound to the mesh.", SIZE_SMALL)
			}
			if link("rigger-change-creature", "Change anatomy or front direction", size = SIZE_SMALL) {
				s.open = .File
			}
		}
	} else {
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
					decl.layout.padding = pad(SPACE_2, SPACE_1)
					decl.layout.childGap = pxu(SPACE_2)
					if clay.UI(rid)(decl) {
						radio(on)
						label(info.name, t.text, SIZE_SMALL, on ? .Semibold : .Regular)
					}
				}
			}
			muted(presenters.RIG_PROFILES[s.profile].summary, SIZE_SMALL)
			if _, ok := app.engine.?; !ok {
				error_banner("The profiles are read from an s&box install, and none was found. Choose one on the Install screen of the toolgun window.", .Warning)
			}
		}
	}
	export_override()
	if !creature {
		kept := domain.rig_extras_of(w.character)
		if kept != nil {
			idle := s.working == nil && s.saving == nil
			if kept.skinned {
				if column(SPACE_1) {
					if row() {
						own := !s.new_skin
						checkbox("rigger-own-skin", &own, enabled = idle)
						if own == s.new_skin {
							s.new_skin = !own
							if own {
								s.joint_volume = false
							}
							s.allow_deformation_errors = false
							rigger_forget_save()
						}
						label("Keep the file's skin weights", t.text, SIZE_SMALL)
					}
					muted("The weights the file came with move to the reference skeleton, joint for joint. Off, new weights are solved from the mesh.", SIZE_SMALL)
					if !s.new_skin && (kept.bare > 0 || kept.unmapped > 0) {
						error_banner(fmt.tprintf("Review in Test: %d unweighted vertices and %d unmapped bones fitted by proximity.", kept.bare, kept.unmapped), .Warning)
					}
				}
			}
			if len(kept.bones) > 0 {
				if column(SPACE_1) {
					if row() {
						keep := !s.drop_extras
						checkbox("rigger-keep-extras", &keep, enabled = idle)
						if keep == s.drop_extras {
							s.drop_extras = !keep
							s.allow_deformation_errors = false
							rigger_forget_save()
						}
						label(fmt.tprintf("Keep the file's %s", presenters.plural(len(kept.bones), "extra bone", "extra bones")), t.text, SIZE_SMALL)
					}
					muted("Tail, hair, skirt and other bones the reference skeleton has no equivalent for keep their own skin. Off, what they moved follows the body.", SIZE_SMALL)
				}
			}
		}
		if column(SPACE_1) {
			own := kept != nil && kept.skinned && !s.new_skin
			if row() {
				if checkbox("rigger-joint-volume", &s.joint_volume, enabled = !own && s.working == nil && s.saving == nil) {
					s.allow_deformation_errors = false
					rigger_forget_save()
				}
				label("Preserve elbow and knee volume", t.text, SIZE_SMALL)
			}
			if own {
				muted("Turn off Keep the file's skin weights to fit Facepunch joint helpers.", SIZE_SMALL)
			} else {
				muted("Fit weights to Facepunch helper bones to reduce pinching. Save as VMDL for the bend constraints.", SIZE_SMALL)
			}
		}
	}
	if w.rig == nil {
		if creature {
			muted("Generate the rig to bind skin weights and validate deformation.", SIZE_SMALL)
		}
		return
	}
	if !creature && rigger_rig_stale() {
		if profile := s.profiles[s.profile]; profile != nil && w.rig.profile == profile.rigger.profile {
			muted("Skin or bone options changed. Generate the rig again.", SIZE_SMALL)
		} else {
			muted(fmt.tprintf("This rig was made with another profile. Generate again for %s.", presenters.RIG_PROFILES[s.profile].name), SIZE_SMALL)
		}
	}
	if button("rigger-fix-parts", "Fix attachments in Test") {
		rigger_show_result(.Test)
	}
	report := w.rig.report
	summary, errors, warnings := presenters.rig_report_summary(report)
	g := errors > 0 ? Glyph.Error : warnings > 0 ? .Warning : .Success
	if banner(g) {
		glyph(g)
		label(summary, t.text, SIZE_BODY, .Semibold)
	}
	if !report.authored && (!creature || len(report.stress_tests) + len(report.joint_stress_tests) > 0 || report.repairs > 0) {
		muted(fmt.tprintf("%s, %s.", presenters.plural(len(report.stress_tests) + len(report.joint_stress_tests), "stress pose", "stress poses"), presenters.plural(report.repairs, "weight repair", "weight repairs")), SIZE_SMALL)
	}
	if !creature && errors > 0 {
		rigger_existing_skin()
	}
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
export_override :: proc() {
	s := &app.rigger
	w := s.wizard
	if w == nil || w.rig == nil || rigger_rig_stale() || domain.rig_report_passed(w.rig.report) || s.saved != nil {
		return
	}
	if !domain.rig_report_can_override(w.rig.report) {
		error_banner("Cannot force export. Fix the required validity errors in Rig first.", .Error)
		return
	}
	if column(SPACE_1) {
		error_banner("Validation did not pass. The model may stretch, fold or follow the wrong bone.", .Warning)
		if button("rigger-force-export", s.allow_deformation_errors ? "Cancel force export" : "Force export anyway", enabled = !rigger_busy()) {
			s.allow_deformation_errors = !s.allow_deformation_errors
			if s.allow_deformation_errors {
				s.open = .Save
			}
		}
		if s.allow_deformation_errors {
			if _, problem, at, known := rigger_save_plan(); known && problem != "" {
				muted(problem, SIZE_SMALL)
				if at == .Directory && .Vmdl in s.formats && .Fbx in s.formats {
					if button("rigger-omit-vmdl", "Export without VMDL", enabled = !rigger_busy()) {
						s.formats -= {.Vmdl}
						rigger_forget_save()
						rigger_check_start()
					}
				}
			} else {
				muted("Check the destination, then click Force export above to write the files.", SIZE_SMALL)
			}
		}
	}
}

// A profile chosen, kept for the next time the window opens.
@(private = "file")
rigger_choose_profile :: proc(kind: domain.Rig_Profile_Kind) {
	s := &app.rigger
	if s.profile != kind {
		s.profile = kind
		s.allow_deformation_errors = false
		rigger_forget_save()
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
	// Several diagnostics can refer to one bone or have no role. Keep a
	// row cursor separately, so arrow keys always advance by one issue.
	selected := clamp(s.dock.issue - 1, 0, len(order) - 1)
	focused, changed := list_keys(list_id, &selected, len(order))
	if changed || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		s.dock.issue = selected + 1
		rigger_look_at(report.issues[order[selected]].role)
	}
	if changed {
		rigger_reveal(clay.ID("rigger-inspector", u32(Rigger_Step.Rig)), clay.ID("rigger-issue", u32(selected)))
	}
	if clay.UI(list_id)({
		layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom},
		border = list_frame(focused),
	}) {
		for i, n in order {
			issue := report.issues[i]
			rid := clay.ID("rigger-issue", u32(n))
			if clicked(rid) {
				focus_on(list_id)
				s.dock.issue = n + 1
				rigger_look_at(issue.role)
			}
			on := s.dock.issue == n + 1 || s.dock.issue == 0 && n == 0 && focused
			decl := list_row(rid, on, .TopToBottom)
			decl.layout.padding = pad(SPACE_3, SPACE_2)
			if on {
				decl.border = {color = t.accent_text, width = {left = 3}}
			}
			if clay.UI(rid)(decl) {
				if presenters.rig_issue_is_note(issue) {
					severity(.Info, "note", SIZE_SMALL)
				} else {
					severity(issue.error ? .Error : .Warning, issue.error ? "error" : "warning", SIZE_SMALL)
				}
				room := px(rigger_field_width() - 2 * SPACE_3)
				label(break_long_words(issue.message, .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL)
				if issue.role != "" {
					label(elide(issue.role, .Mono, pxu(SIZE_SMALL), room), t.text_muted, SIZE_SMALL, .Mono, .None)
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
	s.look_role, s.view.pan = role, {}
	if s.wizard.rig != nil && domain.rig_bone_of_role(s.wizard.rig, role) >= 0 {
		s.selected_bone = role
	}
	if domain.rig_anatomy_has(s.wizard.anatomy, role) {
		s.selected_point = role
	}
	s.camera.zoom = max(s.camera.zoom, 2.5)
}

@(private = "file")
POSE_NAMES := [?]string{"Original", "T pose", "A 30°", "A 45°"}
@(private = "file")
CREATURE_POSE_NAMES := [?]string{"Original", "Test pose"}

@(private = "file")
test_step :: proc() {
	s := &app.rigger
	section_label("Preview pose")
	if rigger_is_creature() {
		pose := s.pose == .Original ? 0 : 1
		if segmented("rigger-pose", CREATURE_POSE_NAMES[:], &pose) {
			s.pose = pose == 0 ? .Original : .Test_Pose
			rigger_view_changed()
		}
	} else {
		pose := int(s.pose)
		if segmented("rigger-pose", POSE_NAMES[:], &pose) {
			s.pose = presenters.Rig_Preview_Pose(pose)
			rigger_view_changed()
		}
	}
	if s.pose_error != "" {
		error_banner(s.pose_error)
	}
	rigger_attachment_editor()
	rigger_bone_editor()
	if button("rigger-reset-pose", "Reset pose", enabled = len(s.bends) > 0 || s.pose != .Original) {
		s.pose = .Original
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
		rigger_saved(s.saved)
	}
	export_override()
	if s.fixes.blocked != "" {
		error_banner(s.fixes.blocked, .Warning)
	}
	if len(s.fixes.bindings) > 0 {
		muted(fmt.tprintf("%d part fixes · review in Test", len(s.fixes.bindings)), SIZE_SMALL)
	}
	busy_line(s.saving, "Writing the files")
	if s.save_error != "" {
		action, _, blocked := rigger_action()
		if failure_banner("rigger-save", s.save_error, retry = action == .Save && blocked == "") {
			rigger_save()
		}
	}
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
					label(info.note, t.text_muted, SIZE_SMALL)
				}
			}
		}
		if s.wizard != nil {
			for mesh in s.wizard.character.meshes {
				if len(mesh.morphs) > 0 {
					if .Obj in s.formats {
						label("OBJ cannot store morphs. Use VMDL, FBX, glTF or GLB to keep them.", t.warning, SIZE_SMALL)
					} else {
						muted("Morph targets are preserved on export.", SIZE_SMALL)
					}
					break
				}
			}
		}
		if at == .Formats {
			field_problem(problem)
		}
	}
	if column(SPACE_1) {
		if row() {
			if toggle("rigger-meshopt", &s.meshopt, enabled = !busy) {
				rigger_forget_save()
			}
			label("Optimize mesh · meshoptimizer", t.text, SIZE_SMALL)
		}
		muted("Reorder triangles and vertices for GPU reuse. Keeps the same shape and skin weights.", SIZE_SMALL)
	}
	if !rigger_is_creature() {
		if column(SPACE_1) {
			if row() {
				if toggle("rigger-match-height", &s.match_height, enabled = !busy) {
					rigger_forget_save()
				}
				label("Match profile height", t.text, SIZE_SMALL)
			}
			if s.wizard != nil && s.wizard.rig != nil && s.wizard.rig.profile != nil && s.wizard.rig.profile.reference != nil {
				muted(fmt.tprintf("Scale mesh and skeleton to %.1f cm on export. Keeps proportions.", s.wizard.rig.profile.reference.height_cm), SIZE_SMALL)
			}
		}
	}
	if s.formats & {.Fbx, .Obj} != {} {
		if column(SPACE_1) {
			label("Up axis of FBX and OBJ", t.text, SIZE_SMALL, .Semibold, .None)
			@(static) axis_labels := [?]string{"Y", "Z"}
			axis := int(s.z_up)
			if segmented("rigger-up-axis", axis_labels[:], &axis, enabled = !busy) {
				s.z_up = axis == 1
				gui_set(RIGGER_Z_UP_SETTING, s.z_up ? "on" : "off")
				rigger_forget_save()
			}
			muted("Choose Z if the model lies down in the program you open it in.", SIZE_SMALL)
		}
	}
	if .Vmdl in s.formats || !rigger_is_creature() {
		if column(SPACE_1) {
			if row() {
				if toggle("rigger-ragdoll", &s.ragdoll_on, enabled = !busy && .Vmdl in s.formats) {
					gui_set(RIGGER_RAGDOLL_SETTING, s.ragdoll_on ? "on" : "off")
					rigger_forget_save()
				}
				label("Ragdoll and hitboxes", t.text, SIZE_SMALL, wrap = .None)
			}
			if s.ragdoll_on && .Vmdl in s.formats {
				muted("Fits physics bodies and hitboxes to the skin in the VMDL.", SIZE_SMALL)
			}
		}
		if column(SPACE_1) {
			if row() {
				if toggle("rigger-sway", &s.sway_on, enabled = !busy && .Vmdl in s.formats) {
					gui_set(RIGGER_SWAY_SETTING, s.sway_on ? "on" : "off")
					rigger_forget_save()
				}
				label("Sway for loose bones", t.text, SIZE_SMALL, wrap = .None)
			}
			if s.sway_on && .Vmdl in s.formats {
				muted("Gives a tail, hair, a skirt and other kept bones bodies and soft joints in the VMDL, so they move on their own. The Sway tool changes them.", SIZE_SMALL)
			}
		}
	}
	if column(SPACE_1) {
		// Keep the visible destination in sync with the submitted request.
		inert := ui.inert
		ui.inert ||= busy
		if property_row("Filename", 68) {
			changed = field("rigger-name", &s.name, "character_rigged", invalid = at == .File_Name, width = rigger_field_width() - 68 - GAP) || changed
		}
		if at == .File_Name {
			field_problem(problem)
		}
		if property_row("Folder", 68) {
			changed = field("rigger-folder", &s.folder, "Folder to write to", invalid = at == .Directory, width = rigger_field_width() - 68 - GAP) || changed
		}
		ui.inert = inert
		if at == .Directory {
			field_problem(problem)
		}
		if button("rigger-choose-folder", "Choose folder…", enabled = !busy) {
			dialog_open_folder(.Rigger_Folder, field_text(&s.folder))
		}
	}
	if changed {
		rigger_forget_save()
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
				label(elide(f, .Mono, pxu(SIZE_SMALL), px(rigger_field_width()), from_start = true), t.text, SIZE_SMALL, .Mono, .None)
			}
		}
	}
}

@(private = "file")
rigger_saved :: proc(job: ^Job) {
	t := ui.theme
	folder := job.rigger.request.directory
	if banner(.Success) {
		glyph(.Success)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			body(fmt.tprintf("Saved %s in", presenters.plural(len(job.rigger.files), "file", "files")))
			room := px(rigger_field_width() - 2 * SPACE_3 - SPACE_2 - SIZE_BODY)
			label(elide(folder, .Mono, pxu(SIZE_SMALL), room, from_start = true), t.text, SIZE_SMALL, .Mono, .None)
			for f in job.rigger.files {
				label(elide(filepath.base(f), .Mono, pxu(SIZE_SMALL), room, from_start = true), t.text, SIZE_SMALL, .Mono, .None)
			}
			if job.rigger.ragdoll_text != "" {
				label(break_long_words(job.rigger.ragdoll_text, .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL)
			}
			if job.rigger.sway_text != "" {
				label(break_long_words(job.rigger.sway_text, .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL)
			}
		}
	}
	if missing := job.rigger.missing_textures[:]; len(missing) > 0 {
		error_banner(fmt.tprintf("Saved without %s. To include them, restore the files beside the original model and save again.", presenters.plural(len(missing), "missing texture", "missing textures")), .Warning)
		if button("rigger-copy-missing", "Copy missing paths") {
			copy_text(strings.join(missing, "\n", context.temp_allocator))
		}
	}
	for file in job.rigger.files {
		if strings.equal_fold(filepath.ext(file), ".vmdl") {
			// Asking about the Retargeter's edits takes the row.
			if app.rigger.confirm_original {
				rigger_send_character(file, "Open in Retargeter")
			} else if row() {
				rigger_send_character(file, "Open in Retargeter")
				if button("rigger-publish", "Publish") {
					publish_open_model(file)
				}
			}
			break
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

// A problem under the field at fault (rule NP5).
@(private = "file")
field_problem :: proc(problem: string) {
	if row(SPACE_1) {
		glyph(.Error, SIZE_SMALL)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(break_long_words(problem, .Regular, pxu(SIZE_SMALL), px(rigger_field_width() - SIZE_SMALL - SPACE_1)), ui.theme.text, SIZE_SMALL)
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
