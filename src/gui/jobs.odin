package main

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"
import "core:thread"

import sdl "vendor:sdl3"

import "../adapters"
import "../domain"
import "../usecases"

// Every use case the GUI runs goes through a job on a thread of its own, so the
// window never waits on the disk or the network (rule SW1). A job owns an arena
// that holds its inputs and results until the GUI drops the job.
Job_Kind :: enum {
	Lookup,
	Use_Engine,
	Doctor,
	List_Projects,
	Load_Project,
	// The open project's models for every tool's list; pictures of some.
	Project_Models,
	Model_Thumbs,
	// The names fields suggest.
	Suggest_Names,
	Recent_Projects,
	Create_Project,
	Open_In_Editor,
	// Closes the editor with the project in folder, then opens path in one.
	Switch_Editor,
	Templates,
	Toolgun_Check,
	Toolgun_Download,
	// The installs given, and how each can be updated.
	Update_Targets,
	// Updates, switches branch, or syncs sbox-editor on the targets given.
	Update,
	// Branches and sbox-editor sync status of one install.
	Branches,
	// presets and the install's armatures; loads a clip; saves a preset;
	// writes a new model of the source, or adds its clips to a model.
	Retarget_Open,
	Retarget_Presets,
	Retarget_Targets,
	Retarget_Clip,
	Retarget_Save_Preset,
	Retarget_Export,
	Retarget_Append,
	// The previewed clip retargeted onto the target; the picked clips
	// retargeted and written.
	Retarget_Preview,
	Retarget_Convert,
	// Two characters retargeted together, previewed or written.
	Retarget_Duo,
	// How the hook stands; turning it on or off.
	Hook_Status,
	Hook_Set,
	// The setup plan for the options given; carrying one out.
	Setup_Plan,
	Setup,
	// The rigger: reads a file and detects its body points; runs the session
	// a step on (or detects again); reads a profile from the install; checks
	// where a save would write; saves.
	Rig_Load,
	Rig_Continue,
	Rig_Profile,
	Rig_Check,
	Rig_Save,
	Rig_Gmod,
	// Smart Port: a model's animation setup brought to another character.
	Smart_Port,
	// The stock AnimGraph2 animations the Retargeter's picker lists.
	Stock_List,
	Mocap,
	Mocap_Preview,
	Mocap_Cuda_Status,
	Actionmesh,
	// The Arm Retargeter: the install's FPS arms; a source or target read; a
	// mapping saved; a clip baked for the preview; a conversion.
	Arm_Stock,
	Arm_Source,
	Arm_Target,
	Arm_Save_Mapping,
	Arm_Preview,
	Arm_Convert,
	// The Weapon Importer: a weapon read and fitted for the window; read
	// and baked into a project.
	Weapon_Open,
	Weapon_Bake,
	// The stock third-person animations downloaded into a project.
	Weapon_Stock,
	Weapon_Attach,
	// Hold item: a motion read with its character, the item fitted into it, the
	// item's shape, and its hand places found again.
	Hold_Open,
	Hold_Fit,
	Hold_Shape,
	Hold_Prepare,
	// Without Movie Maker: an animation opened, an item added, the result saved.
	Hold_Start,
	Hold_Add,
	Hold_Save,
	// Send to Movie Maker: an animation read; a clip of it carried onto a character.
	Send_Open,
	Send_Clip,
	// Ragdoll and hitboxes: a model read and mapped; a ragdoll written.
	Ragdoll_Open,
	Ragdoll_Write,
	// Sway: a model read and mapped; its loose bones' bodies written.
	Sway_Open,
	Sway_Write,
	// Its preview: the s&box Human read for its clips; one clip read.
	Sway_Stock,
	Sway_Clip,
	// Animation check: a model read with its clips; its body again after the user
	// said what its limbs do; every clip checked; one clip read to play.
	Anim_Open,
	Anim_Body,
	Anim_Check,
	Anim_Clip,
	Anim_Film,
	Anim_Sounds,
	Anim_Mend,
	Anim_Keep,
	// LODs and collision: a model read; levels and collision made; written.
	Lod_Open,
	Lod_Build,
	Lod_Write,
	// Gibs: a model read; cut into pieces; written.
	Gibs_Open,
	Gibs_Build,
	Gibs_Write,
	// The file converter: a file read; written as another.
	Converter_Open,
	Converter_Write,
	// The Material converter: sources read; thumbnails; a material's maps
	// for the preview; a conversion.
	Material_Scan,
	Material_Thumbs,
	Material_Preview,
	Material_Convert,
	// The Unity importer: a source opened; thumbnails of the rows in view;
	// an import.
	Unity_Open,
	Unity_Thumbs,
	Unity_Import,
	// The Unreal importer: a source opened; thumbnails of the rows in view;
	// an import.
	Unreal_Open,
	Unreal_Thumbs,
	Unreal_Import,
	// The Godot importer: a source opened; thumbnails of the rows in view;
	// an import.
	Godot_Open,
	Godot_Thumbs,
	Godot_Import,
	// Asset check: a project checked; thumbnails of the findings in view; a
	// fix; an undo of the last fix.
	Asset_Check_Scan,
	Asset_Check_Thumbs,
	Asset_Check_Fix,
	Asset_Check_Undo,
	Shader_Read,
	Shader_Write,
	// Face shapes: a head read; the source fitted onto the target and its
	// shapes carried over; the model written.
	Face_Open,
	Face_Run,
	Face_Write,
	// Publish: whether Steam runs (after a pause), the login, a model
	// checked and read for its picture, a chosen picture read, what the
	// address holds, and a publish.
	Publish_Steam,
	Publish_Connect,
	Publish_Teams,
	Publish_Open,
	Publish_Picture,
	Publish_Lookup,
	Publish_Send,
	// The chime that a finished publish plays.
	Chime,
	// What moving a project would do; moving it.
	Move_Plan,
	Move,
}

Job :: struct {
	kind:      Job_Kind,
	// Its number: a later job can lie where this one was.
	serial:    u64,
	thread:    ^thread.Thread,
	arena:     virtual.Arena,
	progress:  usecases.Progress,
	switching: usecases.Switch_Progress,
	done:      bool,
	started:   u64,
	// Reads what is shown once more, without being asked to (job_again).
	again:     bool,

	// Inputs, copied into the arena.
	path:      string,
	title:     string,
	template:  string,
	folder:    string,
	engine:    Maybe(domain.Engine),
	use_saved: bool,
	search:    bool,
	offline:   bool,
	looked:        []domain.Engine_Candidate,
	release:       domain.Toolgun_Release,
	targets:       []usecases.Update_Target,
	update_mode:   Update_Mode,
	branch_name:   string,
	branch_fetch:  bool,
	branch_report: usecases.Branch_Report,
	steam_running: bool,
	// each is kept until this one ends, however early it is dropped. readers
	// counts the running jobs that read this one.
	reads:     [4]^Job,
	readers:   int,
	source:    usecases.Retarget_Source,
	skeleton:  domain.Skeleton,
	mapping:   domain.Bone_Mapping,
	clip_index: int,
	detect:    bool,
	// The append picker checks write protection first. A protected model
	// needs a project copy; Convert checks that copy's destination.
	check_append: bool,
	project_copy: bool,
	// An export's options, or the clips an append adds; the model written to
	// is folder.
	export_options: usecases.Export_Options,
	append_request: usecases.Append_Request,
	// A retarget: both rigs as mapped, the clip, the options, and where the
	// clips go (batch_request: the shown source and the batch's files; the
	// rigs replace the shown file's own mapping).
	from_rig:  usecases.Retarget_Rig,
	onto_rig:  usecases.Retarget_Rig,
	retarget_options: domain.Retarget_Options,
	// What the user chose for patch matching (example clips, bone pairs).
	patch_choice: usecases.Patch_Choice,
	// A previewed clip's finish (the Clips tab), when it shows one.
	finish:    Maybe(domain.Finish_Options),
	finish_report: domain.Finish_Report,
	batch_request: usecases.Batch_Request,
	batch:     usecases.Batch_Result,
	retarget_report: domain.Retarget_Report,
	// The trims and cuts made to a previewed clip, in order.
	edits:     []domain.Frame_Range,
	// Two characters: what to retarget, both rigs as set up, what came out.
	duo_request: usecases.Duo_Request,
	duo_setup:   usecases.Duo_Setup,
	duo_result:  usecases.Duo_Result,
	// Hook_Set: on or off, and whether Steam may be restarted for it.
	on:        bool,
	restart:   bool,
	hook:      usecases.Hook_Status,
	options:   usecases.Setup_Options,
	// A rigger job's inputs and results (gui/rigger.odin).
	rigger:    Rigger_Job,
	// Smart Port: what to port, how far it is, what it made.
	smartport_request: usecases.Smartport_Request,
	smartport:         usecases.Smartport_Progress,
	smartport_result:  usecases.Smartport_Result,
	stock:             usecases.Stock_Catalog,
	// Look for the ones that are the same.
	stock_once: bool,
	mocap:             usecases.Mocap_Request,
	mocap_stream:      ^Mocap_Stream,
	actionmesh:        usecases.Actionmesh_Request,
	// The Arm Retargeter's inputs and results.
	arm:               Arm_Job,
	// The Weapon Importer's inputs and results.
	weapon:            Weapon_Job,
	hold:              Hold_Job,
	suggest:           Suggest_Files,
	send:              Send_Job,
	ragdoll:           Ragdoll_Job,
	sway:              Sway_Job,
	anim:              Anim_Job,
	lod:               Lod_Job,
	gibs:         Gibs_Job,
	converter:         Converter_Job,
	material:          Material_Job,
	unity:             Unity_Job,
	unreal:            Unreal_Job,
	godot:             Godot_Job,
	asset_check:       Asset_Check_Job,
	shader:            Shader_Job,
	face:              Face_Job,
	publish:           Publish_Job,
	models:            Model_Job,
	move:      usecases.Move_Options,
	move_plan: usecases.Move_Plan,

	// Results.
	ok:        bool,
	error:     string,
	lookup:    usecases.Engine_Lookup,
	installed: domain.Engine,
	report:    domain.Report,
	problems:  []domain.Problem,
	rows:      []Project_Row,
	project:   Project_Row,
	command:   []string,
	templates: []domain.Template,
	presets:   []domain.Preset,
	// The preset detection matched; "" when the mapping was found by name and
	// structure.
	preset:    string,
	clip:      domain.Clip,
	armatures: []usecases.Retarget_Target,
	// How long reading and mapping took, in milliseconds.
	read_ms:   f64,
	map_ms:    f64,
	// What a save changed on the disk (JOBS_PUT_BACK).
	saved:     usecases.Saved,
	// What an export or append wrote, and what reading the model back found.
	written:   usecases.Export_Result,
	check:     usecases.Output_Check,
	plan:      domain.Setup_Plan,

	// An update: the target being updated, its progress, how each target ended
	// (empty error when it went well), and the log, which the job appends to
	// and the window reads, both under log_lock. A setup has its own progress
	// and the same log.
	current:   int,
	update:    usecases.Update_Progress,
	setup:     usecases.Setup_Progress,
	finished:  []bool,
	errors:    []string,
	log_lock:  sync.Mutex,
	log:       [dynamic]Log_Line,
}

// A line of an update's console: the local time it came, and what it says.
Log_Line :: struct {
	clock: string,
	text:  string,
}

// A project with what the engine makes of it, as the project list and the
// project view show it.
Project_Row :: struct {
	path:     string,
	error:    string,
	project:  domain.Project,
	settings: domain.Project_Settings,
	findings: []domain.Finding,
	errors:   int,
	warnings: int,
}

// Jobs that can change the open project's models or what names them: it is read
// again for the tools' lists.
@(private = "file")
JOBS_THAT_WRITE :: bit_set[Job_Kind] {
	.Retarget_Export, .Retarget_Append, .Retarget_Convert, .Retarget_Duo, .Rig_Save, .Rig_Gmod, .Smart_Port, .Mocap, .Actionmesh, .Arm_Convert, .Weapon_Bake, .Weapon_Stock,
	.Hold_Save, .Ragdoll_Write, .Sway_Write, .Lod_Write, .Gibs_Write, .Converter_Write, .Material_Convert, .Unity_Import, .Unreal_Import, .Godot_Import,
	.Asset_Check_Fix, .Asset_Check_Undo, .Shader_Write, .Face_Write, .Publish_Send, .Anim_Sounds, .Anim_Keep,
}

// Saves that can write over what is there: all of it can be put back, from the
// notice that says what was saved.
@(private = "file")
JOBS_PUT_BACK :: bit_set[Job_Kind]{.Retarget_Append, .Retarget_Convert, .Retarget_Duo, .Ragdoll_Write, .Sway_Write, .Lod_Write, .Gibs_Write, .Converter_Write}

@(private = "file")
retired: [dynamic]^Job

// A job whose inputs are set next, with job_text for strings, before job_go
// starts it.
job_new :: proc(kind: Job_Kind) -> ^Job {
	// Control blocks and threads can outlive the tool that started them.
	job := new(Job, runtime.heap_allocator())
	job.kind = kind
	@(static) made: u64
	job.serial = sync.atomic_add(&made, 1) + 1
	_ = virtual.arena_init_growing(&job.arena)
	return job
}

// Whether a job read the file that is shown once more: what was changed by
// hand stays then.
job_again :: proc(job, shown: ^Job) -> bool {
	job.again &&= shown != nil && shown.path == job.path
	return job.again
}

// A copy of s in the job's arena, so the job does not share the window's memory.
job_text :: proc(job: ^Job, s: string) -> string {
	return strings.clone(s, virtual.arena_allocator(&job.arena))
}

job_strings :: proc(job: ^Job, list: []string) -> []string {
	out := make([]string, len(list), virtual.arena_allocator(&job.arena))
	for s, i in list {
		out[i] = job_text(job, s)
	}
	return out
}

job_allocator :: proc(job: ^Job) -> runtime.Allocator {
	return virtual.arena_allocator(&job.arena)
}

job_go :: proc(job: ^Job) -> ^Job {
	job.started = sdl.GetTicks()
	context = windows[.Main].ctx
	job.thread = thread.create_and_start_with_poly_data(job, job_run, context)
	return job
}

// Starts a job that reads other jobs' results (up to four), keeping them
// alive until this one ends.
job_go_reading :: proc(job: ^Job, reads: ..^Job) -> ^Job {
	for r, i in reads {
		job.reads[i] = r
		sync.atomic_add(&r.readers, 1)
	}
	return job_go(job)
}

job_done :: proc(job: ^Job) -> bool {
	return job != nil && sync.atomic_load(&job.done)
}

// Whether a job has run for longer than ms without finishing: busy text shows
// only then (rule SW3).
job_slow :: proc(job: ^Job, ms: u64) -> bool {
	return job != nil && !job_done(job) && sdl.GetTicks() - job.started >= ms
}

// Drops a job: a finished one is freed now, a running one is cancelled and freed
// once it ends. Its results must not be used after this.
job_drop :: proc(job: ^^Job) {
	if job^ == nil {
		return
	}
	usecases.progress_cancel(&job^.progress)
	usecases.progress_cancel(&job^.update.base)
	usecases.progress_cancel(&job^.switching.base)
	usecases.progress_cancel(&job^.setup.base)
	sync.atomic_store(&job^.smartport.cancelled, true)
	usecases.arm_progress_cancel(&job^.arm.progress)
	context.allocator = windows[.Main].ctx.allocator
	append(&retired, job^)
	job^ = nil
}

// Collect once per event loop. A detached worker still needs collecting,
// but it no longer makes a window busy or forces other tools to redraw.
jobs_collect :: proc() -> bool {
	for i := len(retired) - 1; i >= 0; i -= 1 {
		job := retired[i]
		if job_done(job) && sync.atomic_load(&job.readers) == 0 {
			thread.join(job.thread)
			thread.destroy(job.thread)
			if job.kind == .Rig_Continue && job.rigger.edits != nil {
				for &arena in job.rigger.edits^ {
					virtual.arena_destroy(&arena)
				}
			}
			if job.kind == .Rig_Load && job.ok {
				usecases.rig_close_character(job.rigger.wizard.character)
			}
			if job.kind == .Godot_Open {
				// A Godot source keeps its tables in its own arena.
				usecases.godot_close(&job.godot.src)
			}
			if job.kind == .Asset_Check_Scan {
				// A report keeps its index in arenas of its own.
				usecases.asset_check_free(&job.asset_check.report)
			}
			virtual.arena_destroy(&job.arena)
			free(job, runtime.heap_allocator())
			unordered_remove(&retired, i)
		}
	}
	return len(retired) > 0
}

jobs_busy :: proc(running: ..^Job) -> bool {
	for job in running {
		if job != nil && !job_done(job) {
			return true
		}
	}
	return false
}

@(private = "file")
job_run :: proc(job: ^Job) {
	defer {
		for r in job.reads {
			if r != nil {
				sync.atomic_sub(&r.readers, 1)
			}
		}
		if job.kind in JOBS_THAT_WRITE {
			sync.atomic_store(&app.project.index.wrote, true)
		}
		sync.atomic_store(&job.done, true)
		wake()
	}
	// The thread's own scratch memory: the window's temporary allocator is not
	// for other threads.
	scratch: virtual.Arena
	_ = virtual.arena_init_growing(&scratch)
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	context.allocator = virtual.arena_allocator(&job.arena)
	s := app.services
	if job.kind in JOBS_PUT_BACK {
		s = usecases.save_note(s, &job.saved)
	}
	defer if job.kind in JOBS_PUT_BACK {
		usecases.save_noted(&job.saved)
	}

	switch job.kind {
	case .Toolgun_Check:
		job.release, job.error = usecases.toolgun_check(s, job.title)
	case .Toolgun_Download:
		job.folder, job.error = adapters.toolgun_stage(job.release, &job.progress)
	case .Lookup:
		job.lookup = usecases.find_engines(s, job.path, job.use_saved, job.search, &job.progress)
	case .Use_Engine:
		job.installed, job.error, job.ok = usecases.use_engine(s, job.path)
	case .Doctor:
		job.report = usecases.doctor(s, job.engine, job.looked, job.offline)
		job.problems = domain.report_problems(job.report)
	case .List_Projects:
		listed := usecases.list_projects(s, job.path, &job.progress)
		rows := make([]Project_Row, len(listed))
		for entry, i in listed {
			rows[i] = project_row(s, entry.path, entry.project, entry.error)
		}
		job.rows = rows
	case .Load_Project:
		sbproj, find_error, found := usecases.find_project(s, job.path)
		if !found {
			job.error = find_error
			break
		}
		project, load_error, _ := usecases.load_project(s, sbproj)
		job.project = project_row(s, sbproj, project, load_error)
		job.ok = true
		if load_error == "" {
			usecases.remember_project(s, sbproj)
		}
	case .Suggest_Names:
		suggest_job_run(job, s)
	case .Project_Models, .Model_Thumbs:
		model_job_run(job, s)
	case .Recent_Projects:
		recent := usecases.recent_projects(s)
		rows := make([dynamic]Project_Row, 0, len(recent))
		for path in recent {
			project, load_error, _ := usecases.load_project(s, path)
			append(&rows, project_row(s, path, project, load_error))
		}
		job.rows = rows[:]
	case .Create_Project:
		engine := job.engine.? or_else {}
		job.path, _, job.error, job.ok = usecases.create_project(s, engine.path, job.title, job.template, job.folder)
	case .Open_In_Editor:
		engine := job.engine.? or_else {}
		job.command, job.error, job.ok = usecases.open_in_editor(s, engine, job.path)
	case .Switch_Editor:
		engine := job.engine.? or_else {}
		job.command, job.error, job.ok = usecases.switch_editor(s, engine, job.folder, job.path, &job.switching, job.on)
	case .Templates:
		engine := job.engine.? or_else {}
		job.templates = usecases.list_templates(s, engine.path)
	case .Update_Targets:
		// Every install, so copies and checkouts beside the one in use show too.
		job.targets = usecases.update_targets(s, usecases.every_engine(s))
		job.steam_running = usecases.steam_running(s)
	case .Update:
		update_run(job)
	case .Branches:
		if engine, has := job.engine.?; has {
			targets := usecases.update_targets(s, {engine})
			if len(targets) > 0 {
				job.branch_report = usecases.install_branches(s, targets[0], job.branch_fetch)
				job.ok = true
			}
		}
	case .Retarget_Open, .Retarget_Presets, .Retarget_Targets, .Retarget_Clip, .Retarget_Save_Preset, .Retarget_Export, .Retarget_Append, .Retarget_Preview, .Retarget_Convert:
		retarget_job_run(job, s)
	case .Retarget_Duo:
		duo_job_run(job, s)
	case .Rig_Load, .Rig_Continue, .Rig_Profile, .Rig_Check, .Rig_Save, .Rig_Gmod:
		rigger_job_run(job, s)
	case .Hook_Set:
		job.error, job.ok = usecases.hook_set(s, job.on, job.restart)
		job.hook = usecases.hook_status(s)
	case .Hook_Status:
		job.hook = usecases.hook_status(s)
	case .Setup_Plan:
		if host := setup_host(); host != ODIN_OS {
			job.plan = shot_plan(host, job.options.route)
		} else {
			job.plan = usecases.setup_plan(s, job.options)
		}
	case .Setup:
		job.ok, job.error = usecases.setup_run(s, job.plan, job.options, job_log(job), &job.setup)
	case .Arm_Stock, .Arm_Source, .Arm_Target, .Arm_Save_Mapping, .Arm_Preview, .Arm_Convert:
		arm_job_run(job, s)
	case .Weapon_Open, .Weapon_Bake, .Weapon_Stock, .Weapon_Attach:
		weapon_job_run(job, s)
	case .Hold_Open, .Hold_Fit, .Hold_Shape, .Hold_Prepare, .Hold_Start, .Hold_Add, .Hold_Save:
		hold_job_run(job, s)
	case .Send_Open, .Send_Clip:
		send_job_run(job, s)
	case .Ragdoll_Open, .Ragdoll_Write:
		ragdoll_job_run(job, s)
	case .Sway_Open, .Sway_Write, .Sway_Stock, .Sway_Clip:
		sway_job_run(job, s)
	case .Anim_Open, .Anim_Body, .Anim_Check, .Anim_Clip:
		anim_check_job_run(job, s)
	case .Anim_Film, .Anim_Sounds, .Anim_Mend, .Anim_Keep:
		anim_act_run(job, s)
	case .Lod_Open, .Lod_Build, .Lod_Write:
		lod_job_run(job, s)
	case .Gibs_Open, .Gibs_Build, .Gibs_Write:
		gibs_job_run(job, s)
	case .Converter_Open, .Converter_Write:
		converter_job_run(job, s)
	case .Material_Scan, .Material_Thumbs, .Material_Preview, .Material_Convert:
		material_job_run(job, s)
	case .Unity_Open, .Unity_Thumbs, .Unity_Import:
		unity_job_run(job, s)
	case .Unreal_Open, .Unreal_Thumbs, .Unreal_Import:
		unreal_job_run(job, s)
	case .Godot_Open, .Godot_Thumbs, .Godot_Import:
		godot_job_run(job, s)
	case .Asset_Check_Scan, .Asset_Check_Thumbs, .Asset_Check_Fix, .Asset_Check_Undo:
		asset_check_job_run(job, s)
	case .Shader_Read, .Shader_Write:
		shader_job_run(job, s)
	case .Face_Open, .Face_Run, .Face_Write:
		face_job_run(job, s)
	case .Publish_Steam, .Publish_Connect, .Publish_Teams, .Publish_Open, .Publish_Picture, .Publish_Lookup, .Publish_Send:
		publish_job_run(job, s)
	case .Chime:
		chime_run(s)
	case .Smart_Port:
		job.smartport_result, job.error = usecases.smartport_port(s, job.smartport_request, &job.smartport)
		job.ok = job.error == ""
	case .Mocap_Cuda_Status:
		job.ok, job.on = usecases.mocap_cuda_status(s, &job.progress)
	case .Mocap_Preview:
		job.error = mocap_stream_run(job, s)
		job.ok = job.error == ""
	case .Mocap:
		job.error = usecases.mocap_run(s, job.mocap, job_log(job), &job.progress, job_allocator(job))
		job.ok = job.error == ""
	case .Actionmesh:
		job.error = usecases.actionmesh_run(s, job.actionmesh, job_log(job), &job.progress, job_allocator(job))
		job.ok = job.error == ""
	case .Stock_List:
		engine := job.engine.? or_else {}
		job.stock, job.error = usecases.stock_animations(s, {engine = engine.path, duplicates = job.stock_once}, job_allocator(job))
		job.ok = job.error == ""
	case .Move_Plan:
		job.move_plan = usecases.move_plan(s, job.move)
	case .Move:
		job.ok, job.error = usecases.move_run(s, job.move_plan, job.move, job_log(job), &job.progress)
	}
}

// A log that stamps each line with the local time and keeps it for the
// console of an update or a setup.
job_log :: proc(job: ^Job) -> usecases.Line_Handler {
	Sink :: struct {
		job:    ^Job,
		region: ^datetime.TZ_Region,
	}
	sink := new(Sink, job_allocator(job))
	sink.job = job
	sink.region, _ = timezone.region_load("local", job_allocator(job))
	return {
		procedure = proc(data: rawptr, line: string) {
			sink := (^Sink)(data)
			moment, _ := time.time_to_datetime(time.now())
			if sink.region != nil {
				moment = timezone.datetime_to_tz(moment, sink.region)
			}
			job := sink.job
			sync.mutex_lock(&job.log_lock)
			append(&job.log, Log_Line{fmt.aprintf("%02d:%02d:%02d", moment.hour, moment.minute, moment.second, allocator = job_allocator(job)), job_text(job, line)})
			sync.mutex_unlock(&job.log_lock)
			wake()
		},
		data = sink,
	}
}

@(private = "file")
project_row :: proc(s: usecases.Services, path: string, project: domain.Project, error: string) -> (row: Project_Row) {
	row.path = path
	row.error = error
	row.project = project
	if error != "" {
		row.errors = 1
		return
	}
	row.settings = domain.project_settings(project)
	row.findings = usecases.check_project(s, project)
	for finding in row.findings {
		if finding.severity == .Error {
			row.errors += 1
		} else {
			row.warnings += 1
		}
	}
	return
}

// Wakes the window's event loop from another thread.
wake :: proc "contextless" () {
	event: sdl.Event
	event.type = sdl.EventType(wake_event)
	_ = sdl.PushEvent(&event)
}

