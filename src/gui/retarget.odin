package main

import "core:fmt"
import "core:hash"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"
import "core:time"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The retargeter's window: a source rig or clip, the s&box armature it goes
// onto, the bone mapping of both for review, a preview of the source and of
// its motion retargeted onto the target, the pipeline's options, and Convert,
// which writes the picked clips retargeted.
Retarget_Side :: enum {
	Source,
	Target,
}

Retarget_Tab :: enum {
	Files,
	Mapping,
	Body,
	Options,
	Clips,
	Export,
}

Retarget_Output :: enum {
	New_File,
	Existing,
}



// A rig the window shows: the open file, the mapping as the user edits it, and
// what follows from that mapping.
Retarget_Rig :: struct {
	// The file shown, whose arena holds the rig, and one being read.
	shown:    ^Job,
	loading:  ^Job,
	wait_for_install: bool,
	path:     string,
	error:    string,
	mapping:  domain.Bone_Mapping,
	// The preset detection matched (in shown's arena); "" when auto-detected.
	preset:   string,
	edited:   bool,
	// The body profile and each bone's role (-1 for none), rebuilt in derived
	// whenever the mapping changes.
	derived:  virtual.Arena,
	profile:  domain.Body_Profile,
	role_of:  []int,
	profile_ms: f64,
	// Counts the mapping's changes, for the retargeted preview to follow.
	version:  int,
	// Clips picked for retargeting, the filter over a long list, the one
	// previewed and its frames.
	picked:   [dynamic]bool,
	clip_list:   List,
	tree:     Retarget_Tree,
	clip:     int,
	clip_job: ^Job,
	play_on_open: string,
	time:     f32,
	playing:  bool,
	view:     Rig_View,
}

Retarget_State :: struct {
	pending_character: string,
	// A model to put stock clips on, from Home.
	pending_stock: string,
	// The Rigger supplies the character, not the animation source.
	rigger_target: bool,
	rigs:         [Retarget_Side]Retarget_Rig,
	// The rig the preview and the mapping table show.
	side:         Retarget_Side,
	tab:          Retarget_Tab,
	presets:      ^Job,
	targets:      ^Job,
	// The install's armature chosen as target; -1 for a custom rig.
	target_index: int,
	// The target is the one Toolgun starts with, not the user's choice.
	target_default: bool,
	// The last project taken in (project_follow), and its folder.
	seen:         int,
	project:      string,
	output_mode:  Retarget_Output,
	planned:      [dynamic]string,
	planned_for:  u64,
	planned_list: List,
	strip_details: bool,
	output_folder: Field,
	output_name:  Field,
	folder_edited: bool,
	name_edited:   bool,
	// A protected append selection can also be a project file shadowing
	// a stock model. Both it and stock targets need a copy in Assets.
	protected_target: bool,
	copy_for:         string,
	// An existing VMDL clips are added to, and its clips.
	output:       ^Job,
	output_path:  string,
	// The job writing a model (an export or an append), and the trims and
	// cuts made to each of the source's clips (in the clip editor), for the
	// file they were made on.
	writing:      ^Job,
	written_seen: u64,
	edits:        [dynamic]Clip_Edits,
	edits_for:    ^Job,
	compat_arena: virtual.Arena,
	compat:       Maybe(domain.Compatibility),
	// The role chosen in the mapping table (its bone shows in the preview,
	// a click on a bone gives it the role); the role whose bone picker is open.
	selected_role: int,
	picker_role:  int,
	picker_index: int,
	picker_filter: Field,
	preset_menu:  bool,
	// The role whose row the pointer is over in the mapping table, and the
	// bone the open bone picker points at (under the pointer or chosen by
	// key); -1 for none. Set as each frame is laid out, drawn with it.
	hover_role:   int,
	picker_bone:  int,
	show_fingers: bool,
	save_open:    bool,
	save_name:    Field,
	saving:       ^Job,
	save_message: string,
	save_failed:  bool,
	camera:       Camera,
	started:      bool,
	last_tick:    u64,
	// The pipeline's options and the revision the preview follows.
	options:      domain.Retarget_Options,
	options_version: int,
	adjust:       Bone_Editor,
	// The proportion trick the Source engine way: Convert references the
	// source model's animations instead of copying them.
	source_proportions: bool,
	// The Export tab's variants of every clip written: a mirror, and deltas
	// against the reference chosen (CLIP:FRAME typed in additive_reference).
	variants:     usecases.Clip_Variants,
	additive_reference: Field,
	model_export: Model_Export,
	files_closed: [3]bool,
	planned_closed: bool,
	get_open: bool,
	// The previewed clip being retargeted onto the target, the last one done
	// (which the Target view plays), and what the running one was made from.
	preview:      ^Job,
	preview_shown: ^Job,
	preview_key:  Preview_Key,
	// The batch, the clips' finish and split markers, and how the preview
	// plays (retarget_extras.odin).
	extras:       Retarget_Extras,
	// Two characters retargeted together (retarget_duo.odin).
	duo:          Duo_Ui,
}

// What a retargeted preview is made from: when any of it changes, it is
// made again.
Preview_Key :: struct {
	clip:     ^Job,
	from:     ^Job,
	onto:     ^Job,
	presets:  ^Job,
	from_version: int,
	onto_version: int,
	options:  int,
	edits:    u64,
}

// The Options tab's number fields.
Number_Option :: enum {
	A_Pose_Angle,
	Twist_Amount,
	Root_Scale,
	Min_Bone,
	Toe_Height,
	Toe_Speed,
	Heel_Speed,
	Toe_Joint,
	Own_Ground,
	Clip_Ground,
	Fill_Gap,
	Min_Contact,
	Contact_Blend,
	Max_Reach,
	Treadmill,
	Treadmill_Votes,
	Treadmill_Speed,
	Pbik_Iterations,
	Fabrik_Iterations,
	Fabrik_Tolerance,
	Footstep_Volume,
	// Limb reach (gui/retarget_reach.odin).
	Reach_Strength,
	Reach_Travel_Multiplier,
	Reach_Hip_Offset,
	Reach_Foot_Position,
	Reach_Foot_Rotation,
	Reach_Foot_Position_R,
	Reach_Foot_Rotation_R,
	Reach_Hand_Position,
	Reach_Hand_Rotation,
	Reach_Hand_Position_R,
	Reach_Hand_Rotation_R,
	Reach_Knee_Extension,
	Reach_Knee_Bend,
	Reach_Foot_Stiffness,
	Reach_Source_Floor_Offset,
	Reach_Target_Floor_Offset,
	Reach_Heel_Up,
	Reach_Heel_Forward,
	Reach_Ball_Up,
	Reach_Ball_Forward,
}

// A clip's trims and cuts in the order they are made.
Clip_Edits :: struct {
	done:   [dynamic]domain.Frame_Range,
	// Also written mirrored (<clip>_mirror), and previewed so.
	mirror: bool,
}

// What the retargeter is opened with: its own window, at its own size.
retarget_open_window :: proc() {
	s := &app.retarget
	size := [2]i32{1360, 860}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Retarget, "toolgun · Retargeter", size, {860, 560}) {
		return
	}
	if !s.started {
		context.allocator = windows[.Retarget].ctx.allocator
		s.started = true
		s.selected_role, s.picker_role, s.target_index = -1, -1, -1
		s.camera = CAMERA_DEFAULT
		field_set(&s.output_name, "retargeted_animations")
		field_set(&s.output_folder, "animations/retargeted")
		s.options = domain.DEFAULT_RETARGET_OPTIONS
		s.presets = job_go(job_new(.Retarget_Presets))
	}
	retarget_targets_start()
}

// The install's armatures, once the install is known.
@(private = "file")
retarget_targets_start :: proc() {
	s := &app.retarget
	engine, ok := app.engine.?
	if !ok || s.targets != nil {
		return
	}
	job := job_new(.Retarget_Targets)
	job.path = job_text(job, engine.path)
	s.targets = job_go(job)
}

retarget_busy :: proc() -> bool {
	s := &app.retarget
	busy := s.output_path != "" && s.output == nil
	for &rig in s.rigs {
		busy ||= rig.wait_for_install || rig.loading != nil && !job_done(rig.loading)
		busy ||= rig.clip_job != nil && !job_done(rig.clip_job)
	}
	for job in ([?]^Job{s.presets, s.targets, s.output, s.saving, s.writing, s.preview, s.duo.run, s.duo.writing, s.duo.opening[.A], s.duo.opening[.B], clip_editor_target()}) {
		busy ||= job != nil && !job_done(job)
	}
	return busy || s.duo.pending || smartport_shot_busy() || stock_picker_busy() || mocap_busy() || mocap_preview_pending() || actionmesh_busy()
}

retarget_open_source :: proc(path: string) {
	rig_open(.Source, path, show = !app.retarget.rigger_target)
}

retarget_open_target :: proc(path: string) {
	if retarget_target_waits(path, retarget_open_target) {
		return
	}
	app.retarget.target_index = -1
	rig_open(.Target, path)
}

// Whether another target waits, as the mapping changed by hand would be lost.
@(private = "file")
retarget_target_waits :: proc(path: string, open: proc(path: string)) -> bool {
	shown := app.retarget.rigs[.Target].shown
	return model_open_waits(.Retarget_Target, path, shown != nil ? shown.path : "", open)
}

// One of the install's armatures as the target.
@(private = "file")
retarget_open_armature :: proc(path: string) {
	s := &app.retarget
	if retarget_target_waits(path, retarget_open_armature) {
		return
	}
	for armature, i in s.targets.armatures {
		if armature.path == path {
			s.target_index = i
			rig_open(.Target, path)
			return
		}
	}
}

// The character the Rigger hands over: the target, for clips of its own.
@(private = "file")
retarget_open_character :: proc(path: string) {
	s := &app.retarget
	onto := &s.rigs[.Target]
	if onto.path != path || onto.error != "" || onto.shown == nil && onto.loading == nil {
		if retarget_target_waits(path, retarget_open_character) {
			return
		}
		retarget_open_target(path)
	}
	s.side, s.tab, s.output_mode = .Target, .Files, .New_File
	s.rigger_target = true
	smartport_character(path)
}

// Reads a rig's file; show turns the preview and mapping to it.
@(private = "file")
rig_open :: proc(side: Retarget_Side, path: string, show := true) {
	if side == .Target {
		app.retarget.rigger_target = false
		app.retarget.protected_target = false
		app.retarget.target_default = false
	}
	rig := &app.retarget.rigs[side]
	job_drop(&rig.loading)
	rig.error = ""
	rig.path = strings.clone(path, windows[.Retarget].ctx.allocator)
	rig.play_on_open = ""
	// Opening a project model at startup must see the same addon roots as
	// dropping it later. Without them a clip-only stand-in hides the mesh.
	rig.wait_for_install = app.engine == nil && app.install.lookup != nil && strings.equal_fold(filepath.ext(path), ".vmdl")
	if !rig.wait_for_install {
		rig_start_read(rig)
	}
	if show {
		app.retarget.side = side
	}
	windows[.Retarget].again = true
}

@(private = "file")
rig_start_read :: proc(rig: ^Retarget_Rig) {
	rig.wait_for_install = false
	job := job_new(.Retarget_Open)
	job.path = job_text(job, rig.path)
	job.detect = true
	retarget_job_engine(job)
	rig.loading = job_go(job)
}

retarget_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.retarget
	#partial switch purpose {
	case .Retarget_Source:
		retarget_open_source(path)
	case .Retarget_Target:
		retarget_open_target(path)
	case .Retarget_Output:
		job_drop(&s.output)
		s.output_path = strings.clone(path, ui.ctx.allocator)
	case .Retarget_Output_Folder:
		field_set(&s.output_folder, path)
		s.folder_edited = true
		output_default_name()
	case .Retarget_Graph_Preset:
		if s.model_export.browsing && model_export_ready() {
			s.model_export.browsing = false
			rig := &s.rigs[.Source]
			model_export_preset(&s.model_export, rig, job_text(rig.shown, path))
		}
	case .Retarget_Batch:
		extras_batch_add(path)
	case .Retarget_Duo_File:
		duo_dialog_answer(path)
	}
}

// A VMDL outside the install still finds the install's content (the Citizen's
// meshes and materials) through it.
@(private = "file")
retarget_job_engine :: proc(job: ^Job) {
	job.engine = app.engine
}

retarget_window_closed :: proc() {
	s := &app.retarget
	mocap_reset()
	actionmesh_reset()
	clip_editor_reset()
	duo_release()
	retarget_preview_release()
	job_drop(&smart_port.job)
	smart_port = {}
	stock_picker_drop()
	patch_ui = {}
	review = {}
	reach_split = {}

	job_drop(&s.preview)
	job_drop(&s.preview_shown)
	job_drop(&s.presets)
	job_drop(&s.targets)
	job_drop(&s.output)
	job_drop(&s.writing)
	job_drop(&s.saving)
	for &rig in s.rigs {
		job_drop(&rig.clip_job)
		job_drop(&rig.loading)
		job_drop(&rig.shown)
		virtual.arena_destroy(&rig.derived)
		virtual.arena_destroy(&rig.view.arena)
	}
	virtual.arena_destroy(&s.compat_arena)
	s^ = {}
}

retarget_job_run :: proc(job: ^Job, s: usecases.Services) {
	#partial switch job.kind {
	case .Retarget_Open:
		start := time.tick_now()
		engine := job.engine.? or_else {}
		if job.check_append {
			job.error = usecases.retarget_write_problem(s, job.path, engine.path)
			if job.error != "" {
				job.project_copy = true
				return
			}
		}
		job.source, job.error = usecases.retarget_open(s, job.path, context.allocator, engine.path, images = !job.check_append)
		job.read_ms = time.duration_milliseconds(time.tick_since(start))
		job.ok = job.error == ""
		if job.ok && job.detect {
			job.presets = usecases.retarget_presets(s, context.allocator)
			start = time.tick_now()
			job.mapping, job.preset = usecases.retarget_detect(s, job.source.skeleton, job.presets)
			job.map_ms = time.duration_milliseconds(time.tick_since(start))
		}
	case .Retarget_Presets:
		job.presets = usecases.retarget_presets(s, context.allocator)
	case .Retarget_Targets:
		job.armatures = usecases.retarget_sbox_targets(s, job.path, context.allocator)
	case .Retarget_Clip:
		job.clip, job.error = usecases.retarget_load_clip(s, job.source, job.clip_index, context.allocator)
		job.ok = job.error == ""
	case .Retarget_Save_Preset:
		job.error = usecases.retarget_save_preset(s, job.title, job.skeleton, job.mapping)
		job.ok = job.error == ""
	case .Retarget_Preview:
		from := usecases.retarget_rig_mapped(job.from_rig.source, job.from_rig.mapping, job.from_rig.preset, job.presets)
		onto := usecases.retarget_rig_mapped(job.onto_rig.source, job.onto_rig.mapping, job.onto_rig.preset, job.presets)
		clip := job.clip
		for range in job.edits {
			if trimmed, ok := domain.trim_clip(clip, range); ok {
				clip = trimmed
			}
		}
		options := job.retarget_options
		compat := usecases.retarget_compatibility(from.profile, onto.profile, from.mapping, onto.mapping)
		if job.error = usecases.retarget_plan_passes(s, compat, &onto, from.source.skeleton, job.patch_choice, &options); job.error != "" {
			return
		}
		start := time.tick_now()
		job.clip, job.retarget_report = usecases.retarget_clip(from, onto, clip, options)
		// As Convert writes it: the Clips tab's speed, root motion and loop.
		if finish, given := job.finish.?; given {
			job.clip, job.finish_report = domain.finish_clip(onto.source.skeleton, onto.profile, onto.mapping.bones[.Hips], job.clip, finish, onto.source.standing)
		}
		job.map_ms = time.duration_milliseconds(time.tick_since(start))
		job.ok = true
	case .Retarget_Export, .Retarget_Append, .Retarget_Convert:
		engine := job.engine.? or_else {}
		#partial switch job.kind {
		case .Retarget_Export:
			job.written, job.error = usecases.retarget_export(s, job.path, job.folder, job.export_options, engine.path)
		case .Retarget_Convert:
			if job.project_copy {
				folder := filepath.dir(job.folder)
				assets := usecases.rig_export_assets_root(s, folder, context.temp_allocator)
				if !domain.rig_export_is_inside(folder, assets) {
					job.error = COPY_FOLDER_PROBLEM
					return
				}
			}
			job.batch, job.error = usecases.retarget_convert_batch(s, job.batch_request, engine.path)
			job.written = usecases.retarget_batch_written(job.batch)
		case:
			job.written, job.error = usecases.retarget_append(s, job.folder, job.append_request, engine.path)
		}
		job.ok = job.error == ""
		if job.ok {
			// What toolgun's own reader finds in the model written.
			names := make([]string, len(job.written.clips))
			for c, i in job.written.clips {
				names[i] = c.name
			}
			job.check, job.error = usecases.retarget_check_output(s, job.written.vmdl, names, engine.path, images = job.kind == .Retarget_Export)
			job.ok = job.error == ""
		}
	}
}

// The rig's file as read, or nil.
rig_source :: proc(rig: ^Retarget_Rig) -> ^usecases.Retarget_Source {
	if rig.shown == nil {
		return nil
	}
	return &rig.shown.source
}

// The previewed clip's frames, once loaded.
rig_clip :: proc(rig: ^Retarget_Rig) -> ^domain.Clip {
	if rig.clip_job == nil || !job_done(rig.clip_job) || !rig.clip_job.ok {
		return nil
	}
	return &rig.clip_job.clip
}

@(private = "file")
retarget_poll :: proc() {
	s := &app.retarget
	retarget_targets_start()
	for &rig in s.rigs {
		if rig.wait_for_install && app.install.lookup == nil {
			rig_start_read(&rig)
		}
		if rig.loading != nil && job_done(rig.loading) {
			job := rig.loading
			rig.loading = nil
			// The source gives its clips: it is the target that is worked on.
			onto := &rig == &s.rigs[.Target]
			if !job.ok {
				if onto {
					project_model_failed(rig.path)
					if s.target_default && s.target_index < 0 {
						// Nobody chose it: another one is offered in its place.
						rig.path = ""
						job_drop(&job)
						continue
					}
				}
				rig.error = strings.clone(job.error, ui.ctx.allocator)
				job_drop(&job)
				continue
			}
			rig_show(&rig, job)
			if onto && len(job.source.meshes) > 0 {
				project_model_opened(rig.path, bones = true)
			}
		}
		if rig.clip_job != nil && job_done(rig.clip_job) && !rig.clip_job.ok && rig.error == "" {
			rig.error = strings.clone(rig.clip_job.error, ui.ctx.allocator)
		}
	}
	// The model last worked on in the project is the target until one is
	// chosen, else the first armature of the install; and it is what the
	// preview shows until a source is opened.
	if s.targets != nil && job_done(s.targets) && s.target_index < 0 && s.rigs[.Target].path == "" && s.pending_character == "" && !retarget_start_target() && len(s.targets.armatures) > 0 {
		s.target_index = 0
		rig_open(.Target, s.targets.armatures[0].path, show = s.rigs[.Source].path == "")
		s.target_default = true
	}
	if s.saving != nil && job_done(s.saving) {
		s.save_failed = !s.saving.ok
		s.save_message = s.saving.ok ? fmt.aprintf("Saved preset %s.", s.saving.title, allocator = ui.ctx.allocator) : strings.clone(s.saving.error, ui.ctx.allocator)
		job_drop(&s.saving)
		if !s.save_failed {
			s.save_open = false
			job_drop(&s.presets)
			s.presets = job_go(job_new(.Retarget_Presets))
		}
	}
	// A model clips were added to is read again for its clip list.
	if s.writing != nil && job_done(s.writing) && s.writing.serial != s.written_seen {
		s.written_seen = s.writing.serial
		if s.writing.ok && s.writing.folder == s.output_path {
			job_drop(&s.output)
		}
		if s.writing.ok {
			project_model_wrote(s.writing.written.vmdl, bones = true)
			output_default_name()
		}
	}
	// A startup --output needs the same install check and content roots as
	// a selection made in the file picker after discovery.
	if s.output_path != "" && s.output == nil && (app.engine != nil || app.install.lookup == nil) {
		job := job_new(.Retarget_Open)
		job.path = job_text(job, s.output_path)
		job.check_append = true
		retarget_job_engine(job)
		s.output = job_go(job)
	}
	retarget_follow()
	preview_update()
}

// Opens the model last worked on in the project as the target.
@(private = "file")
retarget_start_target :: proc() -> bool {
	s := &app.retarget
	model := project_model(domain.MODEL_FILES[:], bones = true)
	if model == "" {
		return false
	}
	s.target_index = -1
	rig_open(.Target, model, show = s.rigs[.Source].path == "")
	s.target_default = true
	return true
}

// Another project was opened in Toolgun. A target nobody chose makes way for
// the project's model while nothing was opened to put on it.
@(private = "file")
retarget_follow :: proc() {
	s := &app.retarget
	if retarget_busy() || !project_model_ready() || s.pending_character != "" {
		return
	}
	directory, changed := project_follow(&s.seen)
	if !changed {
		return
	}
	if s.project != "" && directory != "" {
		smartport_follow(s.project)
		duo_follow(s.project)
		if s.output_path != "" && usecases.project_holds(app.services, s.project, s.output_path) {
			// A clip is not added to a model of the project that was left.
			s.output_path = ""
			job_drop(&s.output)
		}
	}
	s.project = strings.clone(directory, ui.ctx.allocator)
	output_default_name()
	mocap_follow()
	actionmesh_follow()
	onto := &s.rigs[.Target]
	if onto.path == "" || s.target_default && !onto.edited && s.rigs[.Source].path == "" {
		if !retarget_start_target() && s.target_index < 0 {
			// It has none: the install's armature is the target again.
			onto.path = ""
		}
	}
}

// Retargets the previewed clip onto the target whenever the clip, a rig, its
// mapping, the trims or the options change; the Target view plays the last
// one made, starting where the source's is.
@(private = "file")
preview_update :: proc() {
	s := &app.retarget
	if s.preview != nil && job_done(s.preview) {
		if s.preview.ok {
			job_drop(&s.preview_shown)
			s.preview_shown = s.preview
			s.preview = nil
			onto := &s.rigs[.Target]
			onto.time, onto.playing = s.rigs[.Source].time, s.rigs[.Source].playing
		}
	}
	// Only schedule the final solve of a drag, not a job per pixel.
	if ui.scrubbing != 0 || !preview_ready() {
		return
	}
	from, onto := &s.rigs[.Source], &s.rigs[.Target]
	edits := clip_edits(from.clip)
	key := Preview_Key{from.clip_job, from.shown, onto.shown, s.presets, from.version, onto.version, s.options_version, edits_hash(edits)}
	if key == s.preview_key {
		return
	}
	s.preview_key = key
	job_drop(&s.preview)
	s.preview = retarget_preview_job(edits != nil ? edits.done[:] : nil, extras_preview_finish())
}

// Whether the previewed clip can be retargeted: both rigs, the clip and the
// presets read, and bodies that fit (or patch matching to bridge them).
@(private = "file")
preview_ready :: proc() -> bool {
	s := &app.retarget
	from, onto := &s.rigs[.Source], &s.rigs[.Target]
	clip := from.clip_job
	compat, judged := s.compat.?
	if from.shown == nil || onto.shown == nil || clip == nil || !job_done(clip) || !clip.ok || s.presets == nil || !job_done(s.presets) || !judged {
		return false
	}
	return usecases.retarget_deformation_problem(from.shown.source.skeleton, onto.shown.source.skeleton) == "" &&
	       (compat.verdict != .Incompatible || domain.RETARGET_PASSES[.Patch_Match] != nil)
}

// Starts retargeting the previewed clip onto the target, with its trims and
// cuts and a finish; nil until preview_ready.
retarget_preview_job :: proc(edits: []domain.Frame_Range, finish: Maybe(domain.Finish_Options)) -> ^Job {
	s := &app.retarget
	if !preview_ready() {
		return nil
	}
	from, onto := &s.rigs[.Source], &s.rigs[.Target]
	clip := from.clip_job
	job := job_new(.Retarget_Preview)
	job.from_rig = {source = from.shown.source, mapping = from.mapping, preset = job_text(job, from.preset)}
	job.onto_rig = {source = onto.shown.source, mapping = onto.mapping, preset = job_text(job, onto.preset)}
	job.presets = s.presets.presets
	job.clip = clip.clip
	job.title = job_text(job, from.shown.source.clips[from.clip].name)
	if len(edits) > 0 {
		job.edits = make([]domain.Frame_Range, len(edits), job_allocator(job))
		copy(job.edits, edits)
	}
	job.retarget_options = s.options
	job.patch_choice = patch_choice(job)
	job.finish = finish
	return job_go_reading(job, from.shown, onto.shown, clip, s.presets)
}

@(private = "file")
edits_hash :: proc(edits: ^Clip_Edits) -> (h: u64) {
	if edits == nil {
		return
	}
	h = 1469598103934665603
	for e in edits.done {
		h = (h ~ u64(e.first)) * 1099511628211
		h = (h ~ u64(e.last)) * 1099511628211
		h = (h ~ u64(e.cut)) * 1099511628211
	}
	return
}

// The retargeted preview the Target view plays, or nil.
preview_clip :: proc() -> ^domain.Clip {
	p := app.retarget.preview_shown
	return p != nil && p.ok ? &p.clip : nil
}

// Shows a file that was read: the old one goes, with its clip and textures.
@(private = "file")
rig_show :: proc(rig: ^Retarget_Rig, job: ^Job) {
	// The last good preview belongs to the old skeleton and clip.
	s := &app.retarget
	job_drop(&s.preview)
	job_drop(&s.preview_shown)
	s.preview_key = {}
	job_drop(&rig.clip_job)
	job_drop(&rig.shown)
	view_release_textures(&rig.view)
	rig.shown = job
	retarget_tree_build(rig)
	rig.mapping = job.mapping
	rig.preset = job.preset
	rig.edited = false
	rig.playing = false
	rig.time = 0
	// A file of a few clips is retargeted whole; of a model's hundreds, the
	// user picks.
	clear(&rig.picked)
	for _ in job.source.clips {
		append(&rig.picked, len(job.source.clips) <= PICK_ALL_UP_TO)
	}
	field_set(&rig.clip_list.filter, "")
	rig.clip = -1
	if len(job.source.clips) > 0 {
		index, start_at := 0, f32(0)
		if rig.play_on_open != "" {
			for c, i in job.source.clips {
				if c.name == rig.play_on_open {
					index = i
					rig.playing = true
					break
				}
			}
			rig.play_on_open = ""
		}
		if rig == &s.rigs[.Source] {
			if clip, at := stock_bring_back(rig); clip >= 0 {
				index, start_at = clip, at
			}
		}
		rig_preview_clip(rig, index)
		rig.time = start_at
	}
	// A shot may ask for one clip at one time.
	if shot.clip != "" {
		for c, i in job.source.clips {
			if c.name == shot.clip {
				rig_preview_clip(rig, i)
				rig.time = shot.time
				// And shown mirrored, as Mirror under the preview does.
				if edits := clip_edits(i); shot.mirror && edits != nil && rig == &app.retarget.rigs[.Source] {
					edits.mirror = true
				}
				break
			}
		}
	}
	if rig == &app.retarget.rigs[.Source] {
		model_export_reset(&s.model_export, &job.source)
		rig.clip_list.reveal = true
	} else {
		app.retarget.adjust = {}
	}
	app.retarget.selected_role, app.retarget.picker_role = -1, -1
	view_build(&rig.view, &job.source)
	rig_derive(rig)
	stock_picker_rig_shown(rig)
}

rig_preview_clip :: proc(rig: ^Retarget_Rig, clip: int) {
	if rig.clip == clip || rig.shown == nil {
		return
	}
	rig.clip = clip
	rig.time = 0
	job_drop(&rig.clip_job)
	job := job_new(.Retarget_Clip)
	job.source = rig.shown.source
	job.clip_index = clip
	rig.clip_job = job_go_reading(job, rig.shown)
}

// Rebuilds what follows from the mapping: the body profile, each bone's role,
// and whether source and target fit.
rig_derive :: proc(rig: ^Retarget_Rig) {
	source := rig_source(rig)
	if source == nil {
		return
	}
	virtual.arena_free_all(&rig.derived)
	allocator := virtual.arena_allocator(&rig.derived)
	start := time.tick_now()
	rig.profile = usecases.retarget_profile(source^, rig.mapping, allocator)
	rig.profile_ms = time.duration_milliseconds(time.tick_since(start))
	rig.role_of = make([]int, len(source.skeleton.bones), allocator)
	for &role in rig.role_of {
		role = -1
	}
	for bone, role in rig.mapping.bones {
		if bone >= 0 && bone < len(rig.role_of) {
			rig.role_of[bone] = int(role)
		}
	}
	view_frame(&rig.view, source, rig.profile)
	rig.version += 1
	retarget_compat_update()
}

@(private = "file")
retarget_compat_update :: proc() {
	s := &app.retarget
	from, onto := &s.rigs[.Source], &s.rigs[.Target]
	s.compat = nil
	if from.shown == nil || onto.shown == nil {
		return
	}
	virtual.arena_free_all(&s.compat_arena)
	s.compat = usecases.retarget_compatibility(from.profile, onto.profile, from.mapping, onto.mapping, virtual.arena_allocator(&s.compat_arena))
}

// Gives a role a bone (-1 for none). A bone plays one role: the role that had
// it loses it.
rig_assign :: proc(rig: ^Retarget_Rig, role: domain.Role, bone: int) {
	if bone >= 0 {
		for &b, r in rig.mapping.bones {
			if b == bone && r != role {
				b = -1
				rig.mapping.confidence[r] = 0
			}
		}
	}
	rig.mapping.bones[role] = bone
	rig.mapping.confidence[role] = bone >= 0 ? 1 : 0
	rig.edited = true
	rig_derive(rig)
	ui.again = true
}

// Maps a rig with one preset, its gaps filled from the structure, or detects
// it again when preset is nil.
rig_apply_preset :: proc(rig: ^Retarget_Rig, preset: Maybe(domain.Preset)) {
	source := rig_source(rig)
	if source == nil {
		return
	}
	if p, ok := preset.?; ok {
		rig.mapping = usecases.retarget_apply_preset(source.skeleton, p)
		rig.preset = strings.clone(p.name, ui.ctx.allocator)
	} else {
		rig.mapping, rig.preset = usecases.retarget_detect(app.services, source.skeleton, rig.shown.presets)
		rig.preset = strings.clone(rig.preset, ui.ctx.allocator)
	}
	app.retarget.save_message = ""
	rig.edited = false
	rig_derive(rig)
	ui.again = true
}

// What a preset is called on screen, from its name.
preset_label :: proc(rig: ^Retarget_Rig, name: string) -> string {
	if rig.shown != nil {
		for preset in rig.shown.presets {
			if preset.name == name && preset.label != "" {
				return preset.label
			}
		}
	}
	return name
}

// The retargeter window's frame. While the clip editor is open, the window
// under it shows but takes no input.
retarget_frame :: proc() {
	s := &app.retarget
	retarget_poll()
	// Consume the Rigger handoff in this window's context. Background jobs
	// keep their own inputs and can finish even with their panels hidden.
	if s.pending_character != "" {
		if clip_editor_shown() {
			editor_close()
		}
		if mocap_panel.open {
			mocap_close()
		}
		if actionmesh_panel.open {
			actionmesh_close()
		}
		smart_port.open, stock_picker.open, s.duo.on = false, false, false
		retarget_open_character(s.pending_character)
		s.pending_character = ""
	}
	if s.pending_stock != "" {
		s.duo.on = false
		retarget_open_target(s.pending_stock)
		s.pending_stock = ""
		stock_picker_start()
	}
	output_copy_defaults()
	s.hover_role, s.picker_bone = -1, -1
	now := sdl.GetTicks()
	delta := f32(now - s.last_tick) / 1000
	s.last_tick = now
	extras_play(delta)
	clip_editor_poll()
	panel := clip_editor_shown() || smartport_shown() || mocap_panel.open || actionmesh_panel.open
	if ext := filepath.ext(ui.dropped); !panel && len(ui.drops) <= 1 && (strings.equal_fold(ext, ".hmotion") || strings.equal_fold(ext, ".mp4") || strings.equal_fold(ext, ".mov")) {
		mocap_open()
		panel = true
	} else if !panel {
		extras_take_drops()
	}
	// The film or the capture covers the workspace. Do not rasterize a second,
	// hidden animated view on every video frame.
	filming := mocap_panel.open && !mocap_busy() && (field_text(&mocap_panel.input) != "" || ui.dropped != "")
	if clay.UI(clay.ID("retarget-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = ui.theme.background}) {
		if !filming {
			if _, go := under(panel); go {
				retarget_body()
			}
			clip_editor(delta)
			smartport_frame()
		}
		mocap_frame()
		if !filming {
			actionmesh_frame()
		}
	}
}

// The window without the panels that lie over it.
@(private = "file")
retarget_body :: proc() {
	s := &app.retarget
	if act(.Open) {
		dialog_open_file(.Retarget_Source)
	}
	if !s.duo.on && act(.Search) {
		if !stock_picker_shown() {
			ui.hide_tree = false
			focus_on(clay.ID("retarget-tree-filter"))
		}
	}
	retarget_header()
	if s.duo.on {
		duo_body()
	} else if stock_picker_shown() {
		retarget_stock_browser()
	} else if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
		if retarget_empty() {
			if empty_view("retarget-drop", "Drop an animation", "FBX, glTF, GLB, BVH, VMDL, .skel or Source MDL, or a whole folder of them", .Retarget_Source, other = "Stock clips", other_note = "Free animations that come with s&box: walk, run, jump and more.") {
				stock_picker_start()
			}
			return
		}
		if work_docks() {
			work_tree_toggle()
		}
		if retarget_tree_docked() {
			if clay.UI(clay.ID("retarget-outliner"))(list_panel(false)) {
				retarget_tree()
			}
		}
		retarget_center()
		retarget_right()
		picker_popups()
	}
}

@(private = "file")
retarget_header :: proc() {
	s := &app.retarget
	if workbar() {
		if s.duo.on {
			duo_mode_switch()
			work_file("", "Two characters at once")
			duo_state()
			return
		}
		open_button("retarget-open-source", stock_picker_shown() ? .Retarget_Target : .Retarget_Source)
		retarget_get_menu()
		work_file(s.rigs[stock_picker_shown() ? .Target : .Source].path)
		rig := &s.rigs[s.side]
		problem := convert_problem()
		switch {
		case s.rigs[.Source].wait_for_install || s.rigs[.Target].wait_for_install:
			work_status("Looking for s&box's files…")
		case s.rigs[.Source].loading != nil:
			work_status(fmt_tprint("Reading ", filepath.base(s.rigs[.Source].path), "…"))
		case s.rigs[.Target].loading != nil:
			work_status(fmt_tprint("Reading ", filepath.base(s.rigs[.Target].path), "…"))
		case rig.error != "":
			work_status(rig.error, .Error)
		case s.writing != nil && !job_done(s.writing):
			work_status("Saving…")
		case s.preview != nil && !job_done(s.preview):
			switch {
			case !stock_picker_shown():
				work_status("Moving it onto the new body…")
			case s.side == .Source:
				work_status("Shown on s&box's own body until yours is ready.")
			case:
				work_status("Moving it onto your character…")
			}
		case s.preview != nil && !s.preview.ok:
			work_status(s.preview.error, .Error)
		case problem != "" && (rig_source(&s.rigs[.Source]) != nil || stock_picker_shown() || s.rigs[.Target].path != "" && !s.target_default):
			work_status(problem)
		case:
			work_status("")
			if compat, ok := s.compat.?; ok && compat.verdict != .Compatible {
				work_status(presenters.verdict_word(compat.verdict), verdict_glyph(compat.verdict))
			}
		}
	}
}

// Where a motion can come from besides a file.
@(private = "file")
retarget_get_menu :: proc() {
	s := &app.retarget
	id, panel := clay.ID("retarget-get"), clay.ID("retarget-get-panel")
	ui.menu_open ||= s.get_open
	if s.get_open && (ui.menu_esc || ui.pressed && !hovered(panel) && !hovered(id)) {
		s.get_open = false
	}
	if dropdown_button(id, "Get animations") {
		s.get_open = !s.get_open
	}
	if !s.get_open {
		return
	}
	panel_look := menu_panel(id)
	panel_look.layout.padding, panel_look.layout.childGap = pad(0, SPACE_1), 0
	if clay.UI(panel)(panel_look) {
		if menu_item("retarget-stock", "Stock clips") {
			s.get_open = false
			if !stock_picker_shown() {
				stock_picker_start()
			}
		}
		if menu_item("retarget-mocap", "A video, by motion capture") {
			s.get_open = false
			mocap_open()
		}
		if menu_item("retarget-actionmesh", "A video or words, by ActionMesh") {
			s.get_open = false
			actionmesh_open()
		}
		if menu_item("retarget-duo-mode", "Two characters that touch") {
			s.get_open, s.duo.on = false, true
			duo_start_ui()
		}
		if menu_item("retarget-smart-port", "Smart Port, a whole animation setup") {
			s.get_open = false
			smartport_start()
		}
	}
}

// Whether the bones have the left to themselves.
retarget_tree_docked :: proc() -> bool {
	s := &app.retarget
	return work_docks() && !ui.hide_tree && rig_source(&s.rigs[s.side]) != nil && !stock_picker_shown()
}

// Nothing to work on yet.
@(private = "file")
retarget_empty :: proc() -> bool {
	s := &app.retarget
	rig := &s.rigs[.Source]
	return rig_source(rig) == nil && rig.loading == nil && !rig.wait_for_install && rig.error == "" && !s.rigger_target
}

verdict_glyph :: proc(verdict: domain.Verdict) -> Glyph {
	switch verdict {
	case .Compatible:
		return .Success
	case .Compatible_With_Losses:
		return .Warning
	case .Incompatible:
		return .Error
	}
	return .Info
}

// Whether the source's motion fits the target, why not all of it does, and
// the slots or roles it loses.
compat_banner :: proc(compat: domain.Compatibility) {
	g := verdict_glyph(compat.verdict)
	if banner(g) {
		glyph(g)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			label(presenters.verdict_word(compat.verdict), ui.theme.text, font = .Semibold, wrap = .None)
			for reason in compat.reasons {
				body(reason)
			}
			if len(compat.affected) > 0 {
				muted(fmt_tprint("Affected: ", strings.join(compat.affected, ", ", context.temp_allocator)), SIZE_SMALL)
			}
		}
	}
}

// A panel's heading: a title and controls on its right.
@(deferred_none = clay._CloseElement)
panel_heading :: proc(text: string) -> bool {
	clay._OpenElement()
	clay.ConfigureOpenElement({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}})
	label(text, ui.theme.text, SIZE_BODY, .Semibold, .None)
	if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
	return true
}

// A thin line between parts of a panel.
divider :: proc() {
	if clay.UI()({layout = {sizing = {grow(), fixed(1)}}, backgroundColor = ui.theme.border}) {}
}

// Stock clips: the list, the character, and where they go.
@(private = "file")
retarget_stock_browser :: proc() {
	stock_view()
	if clay.UI(clay.ID("stock-browser"))({layout = {sizing = {grow(), grow()}}}) {
		docked := work_docks()
		if docked {
			d := list_panel(false)
			d.layout.sizing.width = fixed(STOCK_LIST_WIDTH)
			if clay.UI(clay.ID("stock-library"))(d) {
				stock_list()
			}
		}
		retarget_center()
		if side_panel("stock-right") {
			if docked {
				if side_scroll("stock-settings") {
					stock_side()
				}
			} else if clay.UI(clay.ID("stock-narrow"))({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
				stock_list()
				if stock_picker.open && stock_picker.selected >= 0 {
					// The list keeps most of the room.
					if clay.UI(clay.ID("stock-narrow-side"))({
						layout = {sizing = {grow(), clay.SizingFit({max = ui.height * .2})}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
						clip = {vertical = true, childOffset = clay.GetScrollOffset()},
					}) {
						stock_side()
					}
				}
			}
			if side_foot() {
				if stock_has_character() {
					output_panel()
				} else {
					muted("Which character?", SIZE_SMALL)
					if main_button("stock-open-character", "Open your character…", enabled = app.retarget.rigs[.Target].loading == nil) {
						dialog_open_file(.Retarget_Target)
					}
					if rig_source(&app.retarget.rigs[.Target]) != nil && link("stock-own-body", fmt_tprint("Use the s&box ", filepath.stem(app.retarget.rigs[.Target].path)), size = SIZE_SMALL) {
						app.retarget.target_default = false
					}
				}
			}
		}
	}
}

@(private = "file")
retarget_files :: proc() {
	s := &app.retarget
	if disclosure("retarget-source-group", "Animation", &s.files_closed[0]) {
		source_panel()
		batch_panel()
	}
	if disclosure("retarget-target-group", "Character", &s.files_closed[1]) {
		target_panel()
	}
	rig := &s.rigs[.Source]
	if source := rig_source(rig); source != nil && len(source.clips) > 0 {
		if disclosure("retarget-names-planned", "Names they get", &s.planned_closed) {
			existing: []usecases.Clip_Info
			if s.output_mode == .Existing && s.output != nil && job_done(s.output) && s.output.ok {
				existing = s.output.source.clips
			}
			planned_list(source, picked_clips(), existing)
		}
	}
}

source_panel :: proc() {
	s := &app.retarget
	rig := &s.rigs[.Source]
	source := rig_source(rig)
	rig_status(rig)
	if source == nil {
		if rig.loading == nil && !rig.wait_for_install {
			muted("Open an animation, or drop it here.", SIZE_SMALL)
		}
		return
	}
	if clay.UI(clay.ID("retarget-source"))({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
		if len(source.clips) == 0 {
			muted("The file has no clips.", SIZE_SMALL)
			return
		}
		if work_docks() && !ui.hide_tree || len(source.clips) < LIST_SEARCH_FROM {
			clips_list(rig, source, false)
		} else {
			picked := 0
			for p in rig.picked {
				picked += p ? 1 : 0
			}
			if step := side_page_row("retarget-clips-page", "Clips", fmt.tprintf("%s (%d of %d ticked)", source.clips[max(rig.clip, 0)].name, picked, len(source.clips))); step != 0 {
				rig_preview_clip(rig, clamp(max(rig.clip, 0) + step, 0, len(source.clips) - 1))
			}
		}
		if edits := clip_edits(max(rig.clip, 0)); edits != nil {
			_ = check("retarget-mirror", "Mirrored too", &edits.mirror, hint = fmt.tprintf("Left and right swapped, saved beside %s as %s%s", source.clips[max(rig.clip, 0)].name, source.clips[max(rig.clip, 0)].name, usecases.MIRROR_SUFFIX))
		}
	}
}

// A file's state when it could not be read.
@(private = "file")
rig_status :: proc(rig: ^Retarget_Rig) {
	if rig.error != "" {
		if row(SPACE_2) {
			glyph(.Error, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(rig.error, ui.theme.text, SIZE_SMALL)
			}
		}
	}
}


@(private = "file")
PICK_ALL_UP_TO :: 8

// The clips of a file: ticked ones are retargeted, the selected one plays in
// the preview; Edit… (or a double-click) opens one in the clip editor. Each
// row shows what the editor made of it: its length kept and the clips a split
// makes.
@(private = "file")
clips_list :: proc(rig: ^Retarget_Rig, source: ^usecases.Retarget_Source, full: bool) {
	of := list_of(source.clips, "clip", "clips")
	if len(source.clips) > 1 {
		of.tick = proc(_: rawptr, i: int) -> ^bool {return &app.retarget.rigs[.Source].picked[i]}
	}
	loaded := rig_clip(rig)
	at := max(rig.clip, 0)
	v, open := list_open("retarget-clips", &rig.clip_list, of, &at, full ? nil : 8)
	if !open {
		return
	}
	cut := list_shared_start(&of)
	for entry in v.rows {
		if list_entry(&v, entry) {
			i := int(entry)
			// A clip loaded for the preview knows its length.
			info := source.clips[i]
			if i == rig.clip && loaded != nil {
				info.frames, info.fps = loaded.frames, loaded.fps
			}
			detail := edited_clip_text(i, info)
			if markup := presenters.clip_markup_text(source.clip_sources[i]); markup != "" {
				detail = fmt.tprintf("%s, %s", markup, detail)
			}
			if pieces := split_pieces(i, source); len(pieces) > 0 {
				detail = fmt.tprintf("%s, %d pieces", detail, len(pieces))
			}
			list_name(&v, entry, info.name[cut:], elide(detail, .Regular, pxu(SIZE_SMALL), px(112)))
			if i == rig.clip || hovered(clay.ID("retarget-clips", u32(i) + 1)) {
				if link("retarget-clip-edit", "Edit…", u32(i), SIZE_SMALL) {
					clip_editor_start(i)
				}
			}
		}
	}
	list_shut(&v)
	if list_chosen(&v, &at) {
		rig_preview_clip(rig, at)
	}
	if v.pressed >= 0 {
		clip_editor_start(v.pressed)
	}
}

// A clip's length as written: the frames its trims and cuts keep, of all.
@(private = "file")
edited_clip_text :: proc(i: int, info: usecases.Clip_Info) -> string {
	edits := clip_edits(i)
	if edits == nil || len(edits.done) == 0 || info.frames <= 0 {
		return presenters.clip_text(info)
	}
	kept := 0
	for k in domain.kept_frames(info.frames, edits.done[:], context.temp_allocator) {
		kept += k ? 1 : 0
	}
	if info.fps <= 0 {
		return fmt.tprintf("%d of %d frames kept", kept, info.frames)
	}
	return fmt.tprintf("%d of %d frames kept · %.1f s", kept, info.frames, f32(kept) / info.fps)
}

// What another target would lose, for the project's list: its mapping.
retarget_list_changes :: proc() -> string {
	return app.retarget.rigs[.Target].edited ? "edited" : ""
}

retarget_list_jobs :: proc() -> domain.Hand_Edits_At {
	return model_list_at(app.retarget.rigs[.Target].shown, nil, nil)
}

target_panel :: proc() {
	s := &app.retarget
	rig := &s.rigs[.Target]
	t := ui.theme
	if clay.UI(clay.ID("retarget-target"))({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
		switch {
		case s.targets == nil:
			muted("No s&box install was found. Choose a model.", SIZE_SMALL)
		case !job_done(s.targets):
			muted("Looking for s&box's own bodies…", SIZE_SMALL)
		case len(s.targets.armatures) == 0:
			muted("The install has no bodies Toolgun knows.", SIZE_SMALL)
		case:
			if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, }) {
				for armature, i in s.targets.armatures {
					id := clay.ID("retarget-armature", u32(i))
					if clicked(id) && s.target_index != i {
						retarget_open_armature(armature.path)
					}
					if clay.UI(id)(list_row(id, s.target_index == i)) {
						radio(s.target_index == i)
						label(armature.name, t.text, wrap = .None)
						if hovered(id) {
							tooltip(armature.path)
						}
					}
				}
			}
		}
		if row := model_list_box(.Retarget_Target, s.target_index < 0 ? rig.path : ""); row != nil {
			retarget_dialog_answer(.Retarget_Target, row.path)
		}
		if s.target_index < 0 && rig.path != "" {
			if row() {
				radio(true)
				label(elide(filepath.base(rig.path), .Regular, pxu(SIZE_BODY), px(192)), t.text, wrap = .None)
			}
		}
		if button("retarget-open-target", "Another model…") {
			dialog_open_file(.Retarget_Target)
		}
		rig_status(rig)
	}
}

// A round mark for one choice among several.
radio :: proc(on: bool) {
	t := ui.theme
	if clay.UI()({
		layout = {sizing = {fixed(14), fixed(14)}, childAlignment = {x = .Center, y = .Center}},
		cornerRadius = clay.CornerRadiusAll(px(7)),
		border = {color = on ? t.accent : t.border_strong, width = clay.BorderOutside(1)},
		backgroundColor = t.surface,
	}) {
		if on {
			if clay.UI()({layout = {sizing = {fixed(8), fixed(8)}}, backgroundColor = t.accent, cornerRadius = clay.CornerRadiusAll(px(4))}) {}
		}
	}
}

// Wider than the other lists: names in words, and how many there are of each.
@(private = "file")
STOCK_LIST_WIDTH :: 300

@(private = "file")
COPY_FOLDER_PROBLEM :: "To make a copy of it, choose a folder in your project's Assets."

// Only replace untouched defaults on a target change. The folder is relative
// to the open project's Assets; without a project the user browses instead.
@(private = "file")
output_copy_defaults :: proc() {
	s := &app.retarget
	path := s.rigs[.Target].path
	stock := s.target_index >= 0 || s.protected_target
	// A stock model may also have been opened via Custom rig or --target.
	if !stock && path != "" && s.targets != nil && job_done(s.targets) {
		for armature in s.targets.armatures {
			if armature.path == path {
				stock = true
				break
			}
		}
	}
	if !stock || s.rigger_target {
		path = ""
	}
	if path == s.copy_for {
		return
	}
	s.copy_for = path
	if s.extras.shot_out != "" {
		return
	}
	if !s.folder_edited {
		field_set(&s.output_folder, path != "" ? "models/animations" : "animations/retargeted")
	}
	output_default_name()
}

// The new model's name until the user gives one: in a project, one no model
// in the folder has.
@(private = "file")
output_default_name :: proc() {
	s := &app.retarget
	if s.name_edited || s.extras.shot_out != "" {
		return
	}
	name := s.copy_for != "" ? fmt.tprintf("%s_animated", filepath.stem(s.copy_for)) : "retargeted_animations"
	if folder := project_folder(strings.trim_space(field_text(&s.output_folder))); project_directory() != "" {
		name = usecases.project_free_name(app.services, folder, name, ".vmdl", context.temp_allocator)
	}
	field_set(&s.output_name, name)
}

// Switch destinations without writing anything or changing the user's folder
// and name. Reopening the same target would discard its mapping and edits.
@(private = "file")
output_copy_target :: proc(path: string) {
	s := &app.retarget
	onto := &s.rigs[.Target]
	if onto.error != "" || onto.path == "" || onto.path != path && !app.services.files.same(onto.path, path) {
		if retarget_target_waits(path, output_copy_target) {
			return
		}
		retarget_open_target(path)
	}
	s.output_mode, s.side, s.rigger_target = .New_File, .Target, false
	s.protected_target = true
	if s.targets != nil && job_done(s.targets) {
		for armature, i in s.targets.armatures {
			if armature.path == path {
				s.target_index = i
				break
			}
		}
	}
	ui.again = true
}

// Where the clips go and the button that puts them there: a new VMDL of the
// target, or added to one that exists, never overwriting what is in it. Without
// a target the source is saved as a model of its own.
@(private = "file")
output_panel :: proc() {
	s := &app.retarget
	rig, onto := &s.rigs[.Source], &s.rigs[.Target]
	source, target := rig_source(rig), rig_source(onto)
	picked := picked_clips()
	busy := s.writing != nil && !job_done(s.writing)
	output_result()
	if property_row("Save") {
		mode := int(s.output_mode)
		if choices("retarget-output-mode", {"As a new model", "Into a model"}, &mode) {
			s.output_mode = Retarget_Output(mode)
		}
		tip(s.output_mode == .New_File ? "A model of its own with these clips. The one they are for stays as it is." : "Its own animations stay as they are, and it is backed up first.")
	}
	blocked := ""
	path := ""
	// Saved as they are, on their own bones.
	plain := false
	switch s.output_mode {
	case .New_File:
		if property_row("Folder") {
			if suggest_field("retarget-output-folder", &s.output_folder, .Folder, "animations/retargeted", needs = false) {
				s.folder_edited = true
				output_default_name()
			}
			if button("retarget-pick-folder", "…") {
				dialog_open_folder(.Retarget_Output_Folder)
			}
		}
		if property_row("Name") {
			if field("retarget-output-name", &s.output_name, "retargeted_animations") {
				s.name_edited = true
			}
		}
		path, blocked = output_vmdl_path()
		copy_target := !s.rigger_target && strings.equal_fold(filepath.ext(onto.path), ".vmdl")
		plain = source != nil && (!copy_target || source.kind != .VMDL) && (len(source.meshes) > 0 || len(picked) > 0)
		if model_export_ready() && s.model_export.preset != "" && len(picked) == 0 {
			plain = false
		}
	case .Existing:
		if property_row("Model") {
			if button("retarget-output-pick", s.output_path == "" ? "Choose…" : elide_middle(filepath.base(s.output_path), .Regular, pxu(SIZE_BODY), px(140))) {
				dialog_open_file(.Retarget_Output)
			}
			if s.output_path != "" && hovered(clay.ID("retarget-output-pick")) {
				tooltip(s.output_path)
			}
			if row := model_list_menu(.Retarget_Model, "retarget-output-models", "", 36); row != nil {
				retarget_dialog_answer(.Retarget_Output, row.path)
			}
		}
		if s.output != nil && job_done(s.output) {
			switch {
			case s.output.project_copy:
				if button("retarget-output-copy", "Make a copy of it instead", enabled = !busy) {
					output_copy_target(s.output_path)
				}
				tip("This model is s&box's own, so it is not changed.")
			case !s.output.ok:
				work_status(s.output.error, .Error)
			case:
				plain = source != nil && len(picked) > 0
				if !output_matches_target() {
					if button("retarget-preview-output", "Move them onto this model", enabled = !busy) {
						retarget_open_target(s.output_path)
					}
				}
			}
		}
	}
	if ui.work.message == "" && blocked != "" {
		work_status(blocked)
	}
	if busy && s.writing.kind == .Retarget_Convert {
		clips := 0
		for from in s.writing.batch_request.sources {
			clips += len(from.clips)
		}
		if foot_work("retarget-stop", usecases.progress_cancelled(&s.writing.progress) ? "Stopping, after clip" : "Saving clip", usecases.progress_count(&s.writing.progress), len(s.writing.batch_request.sources) > 1 ? 0 : clips) {
			usecases.progress_cancel(&s.writing.progress)
		}
		return
	}
	foot_state(s.preview != nil && !job_done(s.preview) || rig.loading != nil || onto.loading != nil)
	problem := convert_problem()
	if problem == NO_PROJECT {
		project_ask_button("retarget-project")
		return
	}
	if project_goes_on() && problem == "" {
		convert_start()
	}
	can_plain := plain && !busy && rigs_ready() && blocked == "" && (s.output_mode == .Existing || path != "")
	switch {
	case s.rigger_target && len(picked) == 0 && s.output_mode == .New_File && !stock_picker_shown():
		can := path != "" && !busy && rigs_ready() && target != nil && target.kind != .VMDL && len(target.meshes) > 0
		if main_button("retarget-export", "Save character", enabled = can) {
			output_start(.Retarget_Export, path)
		}
	case target == nil && onto.loading == nil && source != nil && !stock_picker_shown():
		if main_button("retarget-export", "Save as a model", enabled = can_plain) {
			output_start(.Retarget_Export, path)
		}
	case:
		if main_button("retarget-convert", convert_text(len(picked)), enabled = problem == "") {
			convert_start()
		}
		if can_plain && !stock_picker_shown() && link("retarget-append", "Save on their own bones instead", size = SIZE_SMALL) {
			output_start(s.output_mode == .Existing ? .Retarget_Append : .Retarget_Export, s.output_mode == .Existing ? s.output_path : path)
		}
	}
}

@(private = "file")
convert_text :: proc(count: int) -> string {
	switch {
	case stock_picker_shown():
		rows := stock_ticked()
		switch {
		case count == 0:
			return "Add to my character"
		case rows == count:
			return fmt.tprintf("Add %d to my character", count)
		}
		return fmt.tprintf("Add %d (%d clips) to my character", rows, count)
	case len(app.retarget.extras.batch) > 0:
		if count == 0 {
			return fmt.tprintf("Convert %s", presenters.plural(len(app.retarget.extras.batch), "file", "files"))
		}
		return fmt.tprintf("Convert %s and %s", presenters.plural(count, "clip", "clips"), presenters.plural(len(app.retarget.extras.batch), "file", "files"))
	case count > 0:
		return fmt.tprintf("Convert %s", presenters.plural(count, "clip", "clips"))
	}
	return "Convert"
}

// The names the picked clips will get. Worked out again only when the picks are
// others: with thousands of them it is no work for every frame.
@(private = "file")
planned_list :: proc(source: ^usecases.Retarget_Source, picked: []int, existing: []usecases.Clip_Info) {
	s := &app.retarget
	// The model can have got other clips, or be another with as many.
	key := app.retarget.rigs[.Source].shown.serial
	for clip in existing {
		key = hash.fnv64a(transmute([]u8)clip.name, (key ~ 1) * 1099511628211)
	}
	for i in picked {
		key = (key ~ u64(i)) * 1099511628211
	}
	if key != s.planned_for || s.planned == nil {
		allocator := ui.ctx.allocator
		for name in s.planned {
			delete(name, allocator)
		}
		clear(&s.planned)
		if s.planned == nil {
			s.planned = make([dynamic]string, allocator)
		}
		s.planned_for = key
		for p in presenters.planned_names(source.clips, picked, source.path, existing) {
			append(&s.planned, strings.clone(p.renamed ? fmt.tprintf("%s (%s is taken)", p.name, p.from) : p.name, allocator))
		}
	}
	of := List_Of{count = len(s.planned), version = key, name = proc(_: rawptr, i: int) -> string {return app.retarget.planned[i]}, one = "clip", many = "clips"}
	if v, open := list_open("retarget-planned", &s.planned_list, of, most = 8); open {
		for i in v.rows {
			if list_entry(&v, i) {
				more := ""
				edits := clip_edits(picked[i])
				if edits != nil && len(edits.done) > 0 {
					more = presenters.trims_text(edits.done[:])
				}
				if edits != nil && edits.mirror || s.variants.mirror {
					more = fmt_tprint(more, " +", usecases.MIRROR_SUFFIX)
				}
				if s.variants.additive != .None {
					more = fmt_tprint(more, " +", usecases.DELTA_SUFFIX)
				}
				list_name(&v, i, s.planned[i], more)
			}
		}
		list_shut(&v)
	}
}

// What the last export or append wrote and read back, or why it failed.
@(private = "file")
output_result :: proc() {
	s := &app.retarget
	if s.writing == nil || !job_done(s.writing) {
		return
	}
	if !s.writing.ok {
		if result_notice("retarget-result", false, s.writing.error, saved = &s.writing.saved) {
			job_drop(&s.writing)
		}
		return
	}
	w := s.writing.written
	notes := make([dynamic]string, context.temp_allocator)
	append(&notes, fmt_tprint("Read back: ", presenters.check_text(s.writing.check)))
	if s.writing.kind == .Retarget_Convert {
		for item in s.writing.batch.items {
			for c in item.result.converted {
				append(&notes, fmt_tprint("Moved over ", presenters.converted_text(c), "; ", presenters.proportion_trick_text(c.report.baseline.proportion_trick, c.report.baseline.natural)))
				if text := presenters.penetration_text(c.report); text != "" {
					append(&notes, text)
				}
			}
		}
	}
	append(&notes, ..w.notes)
	r := &s.writing.batch
	text := fmt.tprintf("Saved %s", filepath.base(w.vmdl))
	if s.writing.kind == .Retarget_Convert {
		text = fmt.tprintf("%s in %s", presenters.plural(r.clips, "clip", "clips"), filepath.base(w.vmdl))
		if r.stopped {
			text = fmt_tprint("Stopped. ", text)
		}
		if r.failed > 0 {
			text = fmt.tprintf("%s, %d not", text, r.failed)
			for item in r.items {
				if item.error != "" {
					append(&notes, fmt.tprintf("%s: %s", item.clip != "" ? item.clip : filepath.base(item.source), item.error))
				}
			}
		}
	}
	if result_notice("retarget-result", r.failed == 0, text, w.vmdl, notes[:], {.Anim_Check}, &s.writing.saved) {
		job_drop(&s.writing)
		return
	}
	source := rig_source(&s.rigs[.Source])
	if r.failed > 0 && source != nil && source.path == s.writing.path && link("retarget-choose-failed", fmt.tprintf("Tick those %d", r.failed), size = SIZE_SMALL) {
		for &picked, i in s.rigs[.Source].picked {
			picked = false
			for item in r.items {
				picked ||= item.error != "" && item.clip == source.clips[i].name
			}
		}
		job_drop(&s.writing)
	}
}

// Starts writing: a new model at path, or the picked clips added to path.
@(private = "file")
output_start :: proc(kind: Job_Kind, path: string) {
	s := &app.retarget
	rig := &s.rigs[.Source]
	if s.rigger_target && kind == .Retarget_Export {
		rig = &s.rigs[.Target]
	}
	source := rig_source(rig)
	if source == nil {
		return
	}
	job_drop(&s.writing)
	job := job_new(kind)
	allocator := job_allocator(job)
	job.path = job_text(job, source.path)
	job.folder = job_text(job, path)
	retarget_job_engine(job)
	picked := picked_clips()
	if kind == .Retarget_Export {
		names := make([]string, len(picked), allocator)
		trims := make([dynamic]usecases.Clip_Trim, allocator)
		for i, k in picked {
			names[k] = job_text(job, source.clips[i].name)
			if edits := clip_edits(i); edits != nil {
				for e in edits.done {
					append(&trims, usecases.Clip_Trim{clip = names[k], range = e})
				}
			}
		}
		mirrored := make([dynamic]string, allocator)
		for i, k in picked {
			if edits := clip_edits(i); edits != nil && edits.mirror {
				append(&mirrored, names[k])
			}
		}
		// None picked: the mesh alone.
		job.export_options = {clips = names, trims = trims[:], no_clips = len(names) == 0, mirror_clips = mirrored[:], variants = output_variants(job)}
		if model_export_ready() {
			model_export_options(&s.model_export, job)
		}
	} else {
		clips := make([]usecases.Append_Clip, len(picked), allocator)
		for i, k in picked {
			clips[k].clip = job_text(job, source.clips[i].name)
			if edits := clip_edits(i); edits != nil {
				clips[k].mirror = edits.mirror
				clips[k].trims = make([]domain.Frame_Range, len(edits.done), allocator)
				copy(clips[k].trims, edits.done[:])
			}
		}
		// Marked up as the Options tab's step 2 says (footstep events on or off).
		job.append_request = {file = job.path, clips = clips, contacts = s.options.contacts, variants = output_variants(job)}
	}
	s.writing = job_go(job)
}

// The Export tab's variants as a job keeps them: its CLIP:FRAME reference
// read from the field, in the job's memory.
@(private = "file")
output_variants :: proc(job: ^Job) -> usecases.Clip_Variants {
	s := &app.retarget
	v := s.variants
	if v.additive == .Clip_Frame {
		if usecases.parse_additive(field_text(&s.additive_reference), &v) != "" {
			v.additive = .First_Frame
		}
		v.reference_clip = job_text(job, v.reference_clip)
	}
	return v
}

// The source's clip edits for clip i, kept per source file; nil without one.
clip_edits :: proc(i: int) -> ^Clip_Edits {
	s := &app.retarget
	rig := &s.rigs[.Source]
	source := rig_source(rig)
	if source == nil || i < 0 || i >= len(source.clips) {
		return nil
	}
	if s.edits_for != rig.shown {
		for &e in s.edits {
			delete(e.done)
		}
		clear(&s.edits)
		s.edits_for = rig.shown
	}
	if len(s.edits) != len(source.clips) {
		resize(&s.edits, len(source.clips))
	}
	return &s.edits[i]
}

// The model a new export writes: the folder (absolute, or in the open
// project's Assets) and name. A stock copy needs Assets, but its source
// can still be exported separately to an ordinary absolute folder.
@(private = "file")
output_vmdl_path :: proc() -> (path, problem: string) {
	s := &app.retarget
	folder := strings.trim_space(field_text(&s.output_folder))
	name := strings.trim_space(field_text(&s.output_name))
	if name == "" {
		return "", "Give the model a name."
	}
	file := strings.has_suffix(strings.to_lower(name, context.temp_allocator), ".vmdl") ? name : fmt_tprint(name, ".vmdl")
	if filepath.is_abs(folder) || project_directory() != "" {
		path, _ = filepath.join({project_folder(folder), file}, context.temp_allocator)
	} else if s.copy_for == "" {
		return "", NO_PROJECT
	}
	if s.copy_for != "" {
		// Cheap feedback as the user types. The conversion job verifies
		// the actual project on disk, including for a new subfolder.
		if _, _, inside := usecases.smartport_asset_path(path, context.temp_allocator); !inside {
			return path, COPY_FOLDER_PROBLEM
		}
	}
	return path, ""
}

// Where Convert writes, as retarget convert's flags: --to the new model or
// --append the one chosen; none until that is known.
retarget_output_args :: proc() -> []string {
	s := &app.retarget
	out := make([dynamic]string, 0, 2, context.temp_allocator)
	switch s.output_mode {
	case .New_File:
		if path, problem := output_vmdl_path(); problem == "" {
			append(&out, "--to", path)
		}
	case .Existing:
		if s.output != nil && job_done(s.output) && s.output.ok {
			append(&out, "--append", s.output_path)
		}
	}
	return out[:]
}

// The indices of the clips ticked for writing.
@(private = "file")
picked_clips :: proc() -> []int {
	rig := &app.retarget.rigs[.Source]
	source := rig_source(rig)
	if source == nil {
		return nil
	}
	out := make([dynamic]int, 0, len(source.clips), context.temp_allocator)
	for _, i in source.clips {
		if i < len(rig.picked) && rig.picked[i] {
			append(&out, i)
		}
	}
	return out[:]
}

// The steps, what is set in each, and where it all goes.
@(private = "file")
retarget_right :: proc() {
	s := &app.retarget
	if side_panel("retarget-right") {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {left = pxu(SPACE_3), right = pxu(SPACE_3), top = pxu(SPACE_2)}}}) {
			tabs := [?]Retarget_Tab{.Files, .Mapping, .Options, .Clips, .Export}
			names := [?]string{"Files", "Bones", "Fit", "Timing", "Extras"}
			at := 0
			for tab, i in tabs {
				if tab == s.tab || tab == .Mapping && s.tab == .Body {
					at = i
				}
			}
			if choices("retarget-tab", names[:], &at, 5) {
				s.tab = tabs[at]
			}
		}
		source := rig_source(&s.rigs[.Source])
		if side_page("retarget-clips-page", "Clips", source != nil && len(source.clips) > 0) {
			clips_list(&s.rigs[.Source], source, true)
		} else if side_scroll("retarget-tab-body", u32(s.tab)) {
			switch s.tab {
			case .Files:
				retarget_files()
			case .Mapping, .Body:
				mapping_tab()
			case .Options:
				options_tab()
			case .Clips:
				clips_tab()
			case .Export:
				export_tab()
			}
		}
		if side_foot() {
			output_panel()
		}
	}
}

// Why Convert cannot run yet ("" when it can): it writes the picked clips,
// retargeted onto the target, where the Output panel says.
@(private = "file")
convert_problem :: proc() -> string {
	s := &app.retarget
	from, onto := &s.rigs[.Source], &s.rigs[.Target]
	source := rig_source(from)
	switch {
	case !rigs_ready():
		return "Still reading."
	case s.rigger_target && (source == nil || len(source.clips) == 0):
		return "Choose Get animations, then Stock clips. Or save the character without any."
	case source == nil:
		return stock_picker_shown() ? "Tick the animations you want." : "Open an animation."
	case rig_source(onto) == nil:
		return "Choose whom it is for."
	case len(source.clips) == 0:
		return "The file has no clips."
	case len(picked_clips()) == 0:
		return stock_picker_shown() ? "Tick the animations you want." : "Tick the clips you want."
	case s.writing != nil && !job_done(s.writing):
		return "Saving…"
	}
	if issue := usecases.retarget_deformation_problem(source.skeleton, rig_source(onto).skeleton); issue != "" {
		return issue
	}
	if compat, ok := s.compat.?; ok && compat.verdict == .Incompatible && domain.RETARGET_PASSES[.Patch_Match] == nil {
		return "The two bodies are too different."
	}
	switch s.output_mode {
	case .New_File:
		if _, problem := output_vmdl_path(); problem != "" {
			return problem
		}
	case .Existing:
		if s.output != nil && job_done(s.output) && s.output.project_copy {
			return "That model is s&box's own. Make a copy of it instead."
		}
		if s.output == nil || !job_done(s.output) || !s.output.ok {
			return "Choose the model to add to."
		}
		if !output_matches_target() {
			return "The model has other bones. Move them onto it first."
		}
	}
	return ""
}

// Reviewed bone indices are valid on a renamed copy, not on a different rig.
@(private = "file")
output_matches_target :: proc() -> bool {
	s := &app.retarget
	target := rig_source(&s.rigs[.Target])
	return target != nil && usecases.same_bones(target.skeleton, s.output.source.skeleton)
}

// A failed or pending open can still have the previous rig on screen.
@(private = "file")
rigs_ready :: proc() -> bool {
	for &rig in app.retarget.rigs {
		if rig.wait_for_install || rig.loading != nil || rig.error != "" {
			return false
		}
	}
	return true
}

// Writes the picked clips (cut into the pieces their split markers make)
// retargeted onto the target, with the mappings as reviewed, the Options
// tab's options and the Clips tab's finish, and then every file of the batch:
// a new VMDL of the target, or added to the chosen one.
@(private = "file")
convert_start :: proc() {
	s := &app.retarget
	from, onto := &s.rigs[.Source], &s.rigs[.Target]
	source := rig_source(from)
	if source == nil || onto.shown == nil {
		return
	}
	job_drop(&s.writing)
	job := job_new(.Retarget_Convert)
	retarget_job_engine(job)
	request := usecases.Convert_Request {
		target         = job_text(job, onto.path),
		target_preset  = job_text(job, onto.preset),
		target_mapping = onto.mapping,
		options        = s.options,
		patch          = patch_choice(job),
		source_proportions = s.source_proportions && s.options.baseline.proportion_trick,
		variants       = output_variants(job),
	}
	extras_finish_request(&request)
	if len(s.adjust.changes) > 0 {
		finish, _ := request.finish.?
		finish.adjustments = adjustment_snapshot(job)
		request.finish = finish
	}
	switch s.output_mode {
	case .New_File:
		path, _ := output_vmdl_path()
		request.to = job_text(job, path)
		job.project_copy = s.copy_for != ""
	case .Existing:
		request.append_to = job_text(job, s.output_path)
	}
	first := usecases.Batch_Source {
		path    = job_text(job, source.path),
		clips   = extras_append_clips(job, source, picked_clips()),
		mapping = from.mapping,
		preset  = job_text(job, from.preset),
	}
	job.batch_request = extras_batch_request(job, first, request)
	job.batch_request.portion = 50
	job.batch_request.convert.progress = &job.progress
	job.path = first.path
	job.folder = request.to != "" ? request.to : request.append_to
	s.writing = job_go(job)
}

// The options changed: the preview is made again.
options_changed :: proc() {
	app.retarget.options_version += 1
}

// Opens with a model and the animations that come with s&box to put on it.
retarget_give_character :: proc(path: string) {
	retarget_open_window()
	if windows[.Retarget].window != nil {
		app.retarget.pending_stock = strings.clone(path, windows[.Retarget].ctx.allocator)
		windows[.Retarget].again = true
	}
}

// Opens the step a setting is on.
retarget_page_show :: proc(page: string) {
	s := &app.retarget
	if clip_editor_shown() || smartport_shown() || mocap_panel.open || actionmesh_panel.open {
		// What is open may be at work: it is closed by hand.
		return
	}
	s.duo.on, stock_picker.open = false, false
	switch page {
	case "stock":
		stock_picker_start()
		return
	case "smart-port":
		smartport_start()
		return
	case "mocap":
		mocap_open()
		return
	case "actionmesh":
		actionmesh_open()
		return
	case "duo":
		s.duo.on = true
		duo_start_ui()
		return
	}
	for name, tab in ([Retarget_Tab]string{.Files = "files", .Mapping = "map", .Body = "body", .Options = "options", .Clips = "clips", .Export = "export"}) {
		if name == page {
			s.tab = tab
		}
	}
}
