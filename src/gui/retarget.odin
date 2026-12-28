package main

import "core:fmt"
import "core:math"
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

Clip_List :: enum {Source, Batch, Planned, Quality}

CLIPS_PER_PAGE :: 10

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
	clip_filter: Field,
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
	clip_pages:   [Clip_List]int,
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
	written_seen: ^Job,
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
	if !window_open(.Retarget, "toolgun · Retargeter", size, {1024, 640}) {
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
	job_drop(&stock_picker.job)
	stock_picker = {}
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
	if s.writing != nil && job_done(s.writing) && s.writing != s.written_seen {
		s.written_seen = s.writing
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
	field_set(&rig.clip_filter, "")
	rig.clip = -1
	if len(job.source.clips) > 0 {
		index := 0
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
		rig_preview_clip(rig, index)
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
		app.retarget.clip_pages[.Source] = max(0, rig.clip) / CLIPS_PER_PAGE
		app.retarget.clip_pages[.Planned] = 0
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
	output_copy_defaults()
	s.hover_role, s.picker_bone = -1, -1
	now := sdl.GetTicks()
	delta := f32(now - s.last_tick) / 1000
	s.last_tick = now
	extras_play(delta)
	clip_editor_poll()
	ui.inert = clip_editor_shown() || smartport_shown() || mocap_panel.open || actionmesh_panel.open
	if !ui.inert {
		ext := filepath.ext(ui.dropped)
		if len(ui.drops) <= 1 && (strings.equal_fold(ext, ".hmotion") || strings.equal_fold(ext, ".mp4") || strings.equal_fold(ext, ".mov")) {
			mocap_open()
			ui.inert = true
		} else {
			extras_take_drops()
		}
	}
	if key_pressed(sdl.K_O, CTRL) {
		dialog_open_file(.Retarget_Source)
	}
	if !s.duo.on && key_pressed(sdl.K_F, CTRL) {
		if stock_picker_shown() {
			focus_on(clay.ID("stock-search"))
		} else {
			ui.hide_tree = false
			focus_on(clay.ID("retarget-tree-filter"))
		}
	}

	t := ui.theme
	if clay.UI(clay.ID("retarget-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		// The clip editor covers the workspace. Do not rasterize a second,
		// hidden animated view on every video frame.
		if mocap_panel.open && !mocap_busy() && (field_text(&mocap_panel.input) != "" || ui.dropped != "") {
			ui.inert = false
			mocap_frame()
			return
		}
		retarget_header()
		if s.duo.on {
			duo_body()
		} else if stock_picker_shown() {
			retarget_stock_browser()
		} else if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			work_tree_toggle()
			retarget_center()
			work_dock_splitter()
			retarget_right()
			picker_popups()
		}
		ui.inert = false
		clip_editor(delta)
		smartport_frame()
		mocap_frame()
		actionmesh_frame()
	}
}

@(private = "file")
retarget_header :: proc() {
	s := &app.retarget
	path := s.rigs[s.side].path
	if s.duo.on {
		path = field_text(&s.duo.slots[.A].source)
	}
	if workbar(path) {
		duo_mode_switch()
		if s.duo.on {
			duo_header()
			return
		}
		retarget_file_actions()
		problem := convert_problem()
		if button("retarget-convert", "Convert", .Primary, enabled = problem == "") || problem == "" && key_pressed(sdl.K_RETURN, CTRL) {
			convert_start()
		}
		rig := &s.rigs[s.side]
		detail := ""
		if source := rig_source(rig); source != nil {
			detail = fmt.tprintf("%d bones", len(source.skeleton.bones))
			if clip, _ := shown_clip(rig); clip != nil && clip.fps > 0 {
				detail = fmt.tprintf("%s  ·  clip %.2f fps", detail, clip.fps)
			}
			if onto := rig_source(&s.rigs[.Target]); onto != nil {
				detail = fmt.tprintf("%s  ·  %s", detail, filepath.base(onto.path))
			}
		}
		switch {
		case rig.wait_for_install:
			work_status("Finding s&box content…", detail)
		case rig.loading != nil:
			work_status(fmt_tprint("Reading ", filepath.base(rig.path), "…"), detail)
		case rig.error != "":
			work_status(rig.error, detail, .Error)
		case s.writing != nil && !job_done(s.writing):
			work_status("Writing animations…", detail)
		case s.writing != nil && !s.writing.ok:
			work_status(s.writing.error, detail, .Error)
		case s.writing != nil:
			work_status(fmt_tprint("Wrote ", filepath.base(s.writing.written.vmdl)), detail, .Success)
		case s.tab == .Export && model_export_ready():
			work_status("Export the source with its own bones. Convert uses the target instead.", detail)
		case problem != "":
			work_status(problem, detail)
		case s.preview != nil && !job_done(s.preview):
			work_status("Retargeting preview…", detail)
		case s.preview != nil && !s.preview.ok:
			work_status(s.preview.error, detail, .Error)
		case:
			if compat, ok := s.compat.?; ok {
				work_status(presenters.verdict_word(compat.verdict), detail, verdict_glyph(compat.verdict))
			} else {
				work_status("", detail)
			}
		}
	}
}

@(private = "file")
retarget_file_actions :: proc() {
	compact := workspace_width() < 900
	if button("retarget-stock", stock_picker_shown() ? (compact ? "Back" : "Back to rig") : (compact ? "Stock" : "Stock clips")) {
		if stock_picker_shown() {
			stock_picker.open = false
		} else {
			stock_picker_start()
		}
	}
	if button("retarget-mocap", "Mocap") {
		mocap_open()
	}
	if button("retarget-actionmesh", compact ? "ActionMesh" : "ActionMeshV2") {
		actionmesh_open()
	}
	if hovered(clay.ID("retarget-actionmesh")) {
		tooltip("Generate or extract 4D animations with ActionMeshV2", .Regular)
	}
	if button("retarget-smart-port", compact ? "Port" : "Smart Port") {
		smartport_start()
	}
}

// The passes the Target preview went through, or will once it is made.
preview_passes :: proc() -> bit_set[domain.Retarget_Pass] {
	s := &app.retarget
	if p := s.preview_shown; p != nil && p.ok {
		return p.retarget_report.passes_run
	}
	passes: bit_set[domain.Retarget_Pass]
	for pass in s.options.passes {
		if domain.RETARGET_PASSES[pass] != nil && (pass != .Patch_Match || s.options.patch) {
			passes += {pass}
		}
	}
	return passes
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

verdict_chip :: proc(verdict: domain.Verdict) {
	if clay.UI()({layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, 0)}}) {
		severity(verdict_glyph(verdict), presenters.verdict_word(verdict), SIZE_SMALL)
	}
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

@(private = "file")
retarget_stock_browser :: proc() {
	t := ui.theme
	if !ui.inert && key_pressed(sdl.K_ESCAPE) && ui.focus != clay.ID("stock-search").id {
		stock_picker.open = false
		ui.again = true
	}
	// One live preview, not a thumbnail renderer per catalog row.
	if clay.UI(clay.ID("stock-browser"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_1)},
		backgroundColor = t.window_border,
	}) {
		if clay.UI(clay.ID("stock-library"))({
			layout = {sizing = {fixed(clamp(workspace_width() * 0.32, 320, 480)), grow()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			backgroundColor = t.background,
		}) {
			stock_picker_panel()
		}
		retarget_center()
	}
}

@(private = "file")
retarget_files :: proc() {
	s := &app.retarget
	if disclosure("retarget-source-group", "Source", &s.files_closed[0]) {
		source_panel()
		batch_panel()
	}
	if disclosure("retarget-target-group", "Target", &s.files_closed[1]) {
		target_panel()
	}
	if disclosure("retarget-output-group", "Output", &s.files_closed[2]) {
		output_panel()
	}
}

source_panel :: proc() {
	s := &app.retarget
	rig := &s.rigs[.Source]
	t := ui.theme
	if clay.UI(clay.ID("retarget-source"))({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
		if button("retarget-open-source", "Open source…") {
			dialog_open_file(.Retarget_Source)
		}
		source := rig_source(rig)
		if source == nil && rig.loading == nil && !rig.wait_for_install {
			drop_zone("retarget-drop", "Drop a rig or animation", "FBX, GLB, glTF, BVH, VMDL, .skel or Source MDL")
		}
		rig_status(rig)
		if source == nil {
			return
		}
		rig_summary(rig, source)

		if len(source.clips) > 0 {
			picked := 0
			for p in rig.picked {
				picked += p ? 1 : 0
			}
			if row() {
				label(fmt.tprintf("Clips  %d / %d", picked, len(source.clips)), t.text, SIZE_SMALL, .Semibold, .None)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if link("retarget-clips-all", "All", size = SIZE_SMALL) {
					clips_pick(rig, source, true)
				}
				if link("retarget-clips-none", "None", size = SIZE_SMALL) {
					clips_pick(rig, source, false)
				}
			}
			if len(source.clips) > PICK_ALL_UP_TO && field("retarget-clip-filter", &rig.clip_filter, "Filter clips") {
				s.clip_pages[.Source] = 0
			}
			clips_list(rig, source)
		}
	}
}

// A file's state while it is read or when it could not be.
@(private = "file")
rig_status :: proc(rig: ^Retarget_Rig) {
	if rig.loading != nil {
		muted(fmt_tprint("Reading ", filepath.base(rig.path), "…"))
		progress_bar(-1)
	}
	if rig.error != "" {
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				body(rig.error)
			}
		}
	}
}

// The file, what it holds, the kind of body and how it was mapped.
@(private = "file")
rig_summary :: proc(rig: ^Retarget_Rig, source: ^usecases.Retarget_Source) {
	t := ui.theme
	path_line(rig == &app.retarget.rigs[.Source] ? "retarget-from-file" : "retarget-onto-file", source.path, t.text)
	muted(presenters.retarget_source_text(source^), SIZE_SMALL)
	core, core_total, fingers, _ := presenters.mapping_counts(rig.mapping)
	how := rig.preset != "" ? fmt.tprintf("%s preset", preset_label(rig, rig.preset)) : "auto-detected"
	if rig.edited {
		how = "edited"
	}
	if row(SPACE_2) {
		if rig.profile.creature != .None {
			label(domain.CREATURE_NAMES[rig.profile.creature], t.text, SIZE_SMALL, .Semibold, .None)
			muted(fmt.tprintf("%d chains · %s", len(rig.profile.limbs), how), SIZE_SMALL)
		} else {
			label(presenters.rig_kind_word(rig.profile.kind), t.text, SIZE_SMALL, .Semibold, .None)
			muted(fmt.tprintf("%d/%d roles, %d fingers · %s", core, core_total, fingers, how), SIZE_SMALL)
		}
	}
}

// A box to drop files on, tinted while files are dragged over the window.
@(private = "file")
drop_zone :: proc(id: string, text, hint: string) {
	t := ui.theme
	if clay.UI(clay.ID(id))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_4), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom, childAlignment = {x = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = ui.dragging ? t.focus : t.border_strong, width = clay.BorderOutside(1)},
	}) {
		label(text, t.text, wrap = .None)
		label(hint, t.text_muted, SIZE_SMALL)
	}
}

@(private = "file")
PICK_ALL_UP_TO :: 8

// Whether a clip shows under the clip filter.
@(private = "file")
clip_shown :: proc(rig: ^Retarget_Rig, clip: usecases.Clip_Info) -> bool {
	filter := strings.trim_space(field_text(&rig.clip_filter))
	return filter == "" || strings.contains(strings.to_lower(clip.name, context.temp_allocator), strings.to_lower(filter, context.temp_allocator))
}

// Ticks or clears every clip the filter shows.
@(private = "file")
clips_pick :: proc(rig: ^Retarget_Rig, source: ^usecases.Retarget_Source, on: bool) {
	for clip, i in source.clips {
		if clip_shown(rig, clip) {
			rig.picked[i] = on
		}
	}
}

// Only the displayed range changes. Selection and conversion keep original indices.
clip_page :: proc(list: Clip_List, count: int) -> (first, end: int) {
	page := &app.retarget.clip_pages[list]
	last := max(0, count - 1) / CLIPS_PER_PAGE
	page^ = min(page^, last)
	if last == 0 {
		return 0, count
	}
	if row(SPACE_1) {
		if button("retarget-page-prev", "Prev", enabled = page^ > 0, index = u32(list)) {
			page^ -= 1
			ui.again = true
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		label(fmt.tprintf("Page %d / %d", page^ + 1, last + 1), ui.theme.text_muted, SIZE_SMALL, .Mono, .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("retarget-page-next", "Next", enabled = page^ < last, index = u32(list)) {
			page^ += 1
			ui.again = true
		}
	}
	first = page^ * CLIPS_PER_PAGE
	return first, min(first + CLIPS_PER_PAGE, count)
}

// The clips of a file: ticked ones are retargeted, the selected one plays in
// the preview; Edit… (or a double-click) opens one in the clip editor. Each
// row shows what the editor made of it: its length kept and the clips a split
// makes.
@(private = "file")
clips_list :: proc(rig: ^Retarget_Rig, source: ^usecases.Retarget_Source) {
	t := ui.theme
	list_id := clay.ID("retarget-clips")
	selected := max(rig.clip, 0)
	indices, count, changed := mesh_list_keys(list_id, source.clips, &rig.clip_filter, &selected)
	if changed {
		rig_preview_clip(rig, selected)
		at := selected
		if indices != nil {
			for i, k in indices[:count] {
				if i == selected {
					at = k
					break
				}
			}
		}
		app.retarget.clip_pages[.Source] = at / CLIPS_PER_PAGE
	}
	first, last := clip_page(.Source, count)
	if count == 0 {
		muted("No matching clips.", SIZE_SMALL)
		return
	}
	loaded := rig_clip(rig)
	if clay.UI(list_id)({
		layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom},
		border = list_frame(ui.focus == list_id.id),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		for at in first ..< last {
			i := indices == nil ? at : indices[at]
			clip := source.clips[i]
			id := clay.ID("retarget-clip", u32(i))
			on_control := hovered(clay.ID("retarget-clip-pick", u32(i))) || hovered(clay.ID("retarget-clip-edit", u32(i)))
			if clicked(id) && !on_control {
				focus_on(list_id)
				rig_preview_clip(rig, i)
				if ui.double {
					clip_editor_start(i)
				}
			}
			// A clip loaded for the preview knows its length.
			info := clip
			if i == rig.clip && loaded != nil {
				info.frames, info.fps = loaded.frames, loaded.fps
			}
			decl := list_row(id, i == rig.clip)
			decl.layout.sizing.height = fixed(CONTROL_HEIGHT + SPACE_1)
			if clay.UI(id)(decl) {
				_ = checkbox("retarget-clip-pick", &rig.picked[i], index = u32(i))
				name_id := clay.ID("retarget-clip-name", u32(i))
				if clay.UI(name_id)({layout = {sizing = {grow(), fit()}, childAlignment = {y = .Center}}}) {
					room := max(0, element_width(name_id) - px(SPACE_2))
					detail := edited_clip_text(i, info)
					if markup := presenters.clip_markup_text(source.clip_sources[i]); markup != "" {
						detail = fmt.tprintf("%s · %s", markup, detail)
					}
					if pieces := split_pieces(i, source); len(pieces) > 0 {
						names := make([]string, len(pieces), context.temp_allocator)
						for p, k in pieces {
							names[k] = p.name
						}
						detail = fmt.tprintf("%s · Split into %s", detail, strings.join(names, ", ", context.temp_allocator))
					}
					name := elide(clip.name, .Mono, pxu(SIZE_SMALL), room * 0.6)
					shown := elide(detail, .Regular, pxu(SIZE_SMALL), room - text_width(name, .Mono, pxu(SIZE_SMALL)))
					label(name, t.text, SIZE_SMALL, .Mono, .None)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					label(shown, t.text_muted, SIZE_SMALL, .Regular, .None)
					if (name != clip.name || shown != detail) && hovered(name_id) {
						tooltip(fmt.tprintf("%s\n%s", clip.name, detail))
					}
				}
				if button("retarget-clip-edit", "Edit…", index = u32(i)) {
					clip_editor_start(i)
				}
			}
		}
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
		if button("retarget-open-target", "Custom rig…") {
			dialog_open_file(.Retarget_Target)
		}
		switch {
		case s.targets == nil:
			muted("No s&box install found: choose a custom rig.", SIZE_SMALL)
		case !job_done(s.targets):
			muted("Looking for armatures in the install…", SIZE_SMALL)
		case len(s.targets.armatures) == 0:
			muted("The install has no armatures toolgun knows.", SIZE_SMALL)
		case:
			if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
				for armature, i in s.targets.armatures {
					id := clay.ID("retarget-armature", u32(i))
					if clicked(id) && s.target_index != i {
						retarget_open_armature(armature.path)
					}
					if clay.UI(id)(list_row(id, s.target_index == i)) {
						radio(s.target_index == i)
						if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
							label(armature.name, t.text, wrap = .None)
							label(elide(armature.path, .Mono, pxu(SIZE_SMALL), px(192), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
						}
					}
				}
			}
		}
		if row := model_list_box(.Retarget_Target, s.target_index < 0 ? rig.path : ""); row != nil {
			retarget_dialog_answer(.Retarget_Target, row.path)
		}
		if s.target_index >= 0 {
			muted("Use New VMDL under Output. Convert copies the stock model and adds your selected clips.", SIZE_SMALL)
		}
		if s.target_index < 0 && rig.path != "" {
			if row() {
				radio(true)
				label(elide(filepath.base(rig.path), .Regular, pxu(SIZE_BODY), px(192)), t.text, wrap = .None)
			}
		}
		rig_status(rig)
		if source := rig_source(rig); source != nil {
			rig_summary(rig, source)
		}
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

// Buttons for one choice among a few; reports a change. Each is never narrower
// than its label in the selected weight, so a row short of room cannot clip
// one and choosing one does not shift the rest.
segmented :: proc(id: string, choices: []string, selected: ^int, enabled := true) -> (changed: bool) {
	t := ui.theme
	if clay.UI()({
		layout = {sizing = {fit(), fixed(CONTROL_HEIGHT)}, padding = {2, 2, 2, 2}, childGap = 2},
		backgroundColor = t.background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		for choice, i in choices {
			eid := clay.ID(id, u32(i))
			focused := enabled && focusable(eid)
			if enabled && (clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE))) && selected^ != i {
				focus_on(eid)
				selected^ = i
				changed = true
			}
			on := selected^ == i
			if clay.UI(eid)({
				layout = {sizing = {clay.SizingFit({min = segment_width(choice)}), grow()}, padding = pad(SPACE_2, 0), childAlignment = {x = .Center, y = .Center}},
				backgroundColor = action_fill(eid, on, {}, enabled),
				cornerRadius = clay.CornerRadiusAll(px(CORNER)),
				border = action_focus(focused),
			}) {
				label(choice, !enabled ? t.disabled : (on ? t.on_accent : t.text_muted), SIZE_SMALL, on ? .Semibold : .Regular, .None)
			}
		}
	}
	return
}

// One choice's width in a segmented control.
@(private = "file")
segment_width :: proc(choice: string) -> f32 {
	return math.ceil(text_width(choice, .Semibold, pxu(SIZE_SMALL))) + 2 * px(SPACE_2)
}

// The width a segmented control takes.
segmented_width :: proc(choices: []string) -> f32 {
	width := f32(4 + 2 * max(len(choices) - 1, 0))
	for choice in choices {
		width += segment_width(choice)
	}
	return width
}

@(private = "file")
COPY_FOLDER_PROBLEM :: "To copy this target, browse to a folder inside your s&box project's Assets."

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

// Where the clips go: a new VMDL (Export writes the source as it is, with its
// mesh, materials, textures, skeleton and the picked clips; Convert writes the
// target's model with the picked clips retargeted onto it), or the picked
// clips added to one that exists, never overwriting what is in it.
output_panel :: proc() {
	s := &app.retarget
	t := ui.theme
	if column(SPACE_2) {
		mode := int(s.output_mode)
		if segmented("retarget-output-mode", {"New VMDL", "Append to VMDL"}, &mode) {
			s.output_mode = Retarget_Output(mode)
		}
		rig := &s.rigs[.Source]
		source := rig_source(rig)
		picked := picked_clips()
		busy := s.writing != nil && !job_done(s.writing)
		switch s.output_mode {
		case .New_File:
			onto := &s.rigs[.Target]
			copy_target := !s.rigger_target && strings.equal_fold(filepath.ext(onto.path), ".vmdl")
			if copy_target {
				label("Target to copy", t.text, SIZE_SMALL, .Semibold, .None)
				path_line("retarget-copy-target", onto.path, t.text)
				muted("Convert makes a new copy with the selected clips. Choose a folder in your project's Assets and a new model name.", SIZE_SMALL)
				if project_directory() != "" {
					muted("Relative folders start in the open project's Assets.", SIZE_SMALL)
				}
			}
			if panel_heading("Folder") {
				if link("retarget-pick-folder", "Browse…", size = SIZE_SMALL) {
					dialog_open_folder(.Retarget_Output_Folder)
				}
			}
			if field("retarget-output-folder", &s.output_folder, "animations/retargeted", path = true) {
				s.folder_edited = true
				output_default_name()
			}
			label("Model name", t.text_muted, SIZE_SMALL, wrap = .None)
			if field("retarget-output-name", &s.output_name, "retargeted_animations") {
				s.name_edited = true
			}
			path, problem := output_vmdl_path()
			if path != "" {
				path_line("retarget-output-path", path, t.text_muted)
			}
			if problem != "" {
				label(problem, t.warning, SIZE_SMALL)
			}
			show_export := !copy_target || source != nil && source.kind != .VMDL
			export_text, export_kind := "Export new VMDL", Button.Primary
			if copy_target {
				reason := convert_problem()
				if button("retarget-convert-copy", "Convert to new VMDL", .Primary, enabled = reason == "") {
					convert_start()
				}
				if reason != "" && reason != problem {
					muted(reason, SIZE_SMALL)
				}
				if show_export {
					divider()
					label("Source only (no retargeting)", t.text, SIZE_SMALL, .Semibold, .None)
					export_text, export_kind = "Export source only", .Normal
				}
			}
			can := source != nil && path != "" && (len(source.meshes) > 0 || len(picked) > 0) && !busy && rig.loading == nil && !rig.wait_for_install && rig.error == ""
			if s.rigger_target {
				target := rig_source(onto)
				if len(picked) > 0 {
					can = convert_problem() == ""
					muted(fmt.tprintf("Writes %s with %s retargeted onto it.", filepath.base(onto.path), presenters.plural(len(picked), "clip", "clips")), SIZE_SMALL)
					planned_list(source, picked, nil)
				} else {
					can = path != "" && !busy && rigs_ready() && target != nil && target.kind != .VMDL && len(target.meshes) > 0
					muted("No motion selected. Pick stock clips, or use Smart Port for the entire animation setup.", SIZE_SMALL)
					if can {
						muted("Export now writes the character without animations.", SIZE_SMALL)
					}
				}
			} else if show_export && source != nil {
				if model_export_ready() {
					export_text, export_kind = "Export source model", .Primary
					if s.tab == .Files && link("retarget-model-setup", "Graph, sockets, variants and physics…") {
						s.tab = .Export
						s.model_export.closed = false
					}
					if s.model_export.preset != "" && len(picked) == 0 {
						label("Pick clips under Files or turn off the graph under Export.", t.warning, SIZE_SMALL)
						can = false
					}
				}
				if len(source.meshes) > 0 {
					muted(fmt.tprintf("Writes the model with %s, %s and their textures, %d bones and %s.", presenters.plural(len(source.meshes), "mesh", "meshes"), presenters.plural(len(source.materials), "material", "materials"), len(source.skeleton.bones), presenters.plural(len(picked), "clip", "clips")), SIZE_SMALL)
				} else {
					muted(fmt.tprintf("The file has no mesh: writes its %d bones and %s.", len(source.skeleton.bones), presenters.plural(len(picked), "clip", "clips")), SIZE_SMALL)
				}
				planned_list(source, picked, nil)
			}
			if show_export && button("retarget-export", export_text, export_kind, enabled = can) {
				if s.rigger_target && len(picked) > 0 {
					convert_start()
				} else {
					output_start(.Retarget_Export, path)
				}
			}
		case .Existing:
			if row() {
				if button("retarget-output-pick", "Choose VMDL…") {
					dialog_open_file(.Retarget_Output)
				}
				if row := model_list_menu(.Retarget_Model, "retarget-output-models", "In this project", 128); row != nil {
					retarget_dialog_answer(.Retarget_Output, row.path)
				}
			}
			existing: []usecases.Clip_Info
			switch {
			case s.output_path == "":
				muted("Choose a project VMDL to keep its animations and add clips. For a stock target, use New VMDL and Convert instead.", SIZE_SMALL)
			case s.output == nil || !job_done(s.output):
				muted("Reading the model…", SIZE_SMALL)
			case s.output.project_copy:
				path_line("retarget-output-existing", s.output_path, t.text)
				if banner(.Warning) {
					glyph(.Warning)
					banner_body("retarget-output-protected", "This model path belongs to s&box.")
				}
				muted("Convert to a new name or folder in your project’s Assets. The original model stays unchanged.", SIZE_SMALL)
				if button("retarget-output-copy", "Use as target for New VMDL", .Primary, enabled = !busy) {
					output_copy_target(s.output_path)
				}
			case !s.output.ok:
				if banner(.Error) {
					glyph(.Error)
					banner_body("retarget-output-error", s.output.error)
				}
			case:
				existing = s.output.source.clips
				path_line("retarget-output-existing", s.output_path, t.text)
				muted(fmt.tprintf("Has %s; they stay as they are. A backup is written before the model changes.", presenters.plural(len(existing), "animation", "animations")), SIZE_SMALL)
				if source != nil && len(picked) > 0 {
					label("Will append", t.text, SIZE_SMALL, .Semibold, .None)
					planned_list(source, picked, existing)
				}
			}
			if s.output != nil && job_done(s.output) && s.output.ok {
				can := source != nil && len(picked) > 0 && !busy
				if !output_matches_target() {
					muted("Preview this model to map the clip onto its bones.", SIZE_SMALL)
					if button("retarget-preview-output", "Use as target", .Primary, enabled = !busy) {
						retarget_open_target(s.output_path)
					}
				} else if button("retarget-append-convert", "Convert and append", .Primary, enabled = can && convert_problem() == "") {
					convert_start()
				}
				if button("retarget-append", "Append without retargeting", enabled = can) {
					output_start(.Retarget_Append, s.output_path)
				}
			}
		}
		if source != nil && len(source.clips) > 0 {
			trim_panel(rig, source)
		}
		output_result()
	}
}

// The picked clips by the names they will get, with their trims and cuts.
@(private = "file")
planned_list :: proc(source: ^usecases.Retarget_Source, picked: []int, existing: []usecases.Clip_Info) {
	t := ui.theme
	first, last := clip_page(.Planned, len(picked))
	// Earlier names still participate in collision resolution on later pages.
	names := presenters.planned_names(source.clips, picked[:last], source.path, existing)
	for k in first ..< last {
		p := names[k]
		if row(SPACE_2) {
			label(elide(p.name, .Mono, pxu(SIZE_SMALL), px(148)), t.text, SIZE_SMALL, .Mono, .None)
			if p.renamed {
				label(fmt_tprint("(", p.from, " is taken)"), t.warning, SIZE_SMALL)
			}
			if edits := clip_edits(picked[k]); edits != nil && len(edits.done) > 0 {
				label(presenters.trims_text(edits.done[:]), t.text_muted, SIZE_SMALL)
			}
		}
		edits := clip_edits(picked[k])
		if (edits != nil && edits.mirror) || app.retarget.variants.mirror {
			label(fmt_tprint(p.name, usecases.MIRROR_SUFFIX), t.text, SIZE_SMALL, .Mono, .None)
		}
		if app.retarget.variants.additive != .None {
			label(fmt_tprint(p.name, usecases.DELTA_SUFFIX), t.text, SIZE_SMALL, .Mono, .None)
		}
	}
}

// The previewed clip's edits in a line, the clip editor that makes them, and
// its mirror.
@(private = "file")
trim_panel :: proc(rig: ^Retarget_Rig, source: ^usecases.Retarget_Source) {
	t := ui.theme
	index := max(rig.clip, 0)
	edits := clip_edits(index)
	if edits == nil {
		return
	}
	label(elide(fmt_tprint("Clip ", source.clips[index].name), .Semibold, pxu(SIZE_SMALL), px(256)), t.text, SIZE_SMALL, .Semibold, .None)
	frames := source.clips[index].frames
	if loaded := rig_clip(rig); loaded != nil {
		frames = loaded.frames
	}
	if len(edits.done) > 0 {
		muted(fmt.tprintf("%s of %d frames: %s", source.clips[index].name, frames, presenters.trims_text(edits.done[:])), SIZE_SMALL)
	} else if frames > 0 {
		muted(fmt.tprintf("%d frames, written whole.", frames), SIZE_SMALL)
	}
	if row(SPACE_2) {
		if button("retarget-trim-edit", "Edit clip…", enabled = rig_clip(rig) != nil) {
			clip_editor_start(index)
		}
		// The previewed clip's mirror: shown in the preview (on the target
		// too, as retargeted) and written beside the clip as <clip>_mirror.
		if button("retarget-mirror", edits.mirror ? "Unmirror" : "Mirror") {
			edits.mirror = !edits.mirror
		}
	}
	muted(edits.mirror ? fmt.tprintf("Previewing the mirror; %s%s is written too.", source.clips[index].name, usecases.MIRROR_SUFFIX) : "Mirror swaps left and right, root motion and footsteps too.", SIZE_SMALL)
}

// What the last export or append wrote and read back, or why it failed.
@(private = "file")
output_result :: proc() {
	s := &app.retarget
	t := ui.theme
	switch {
	case s.writing == nil:
	case !job_done(s.writing):
		muted("Writing…", SIZE_SMALL)
		progress_bar(-1)
	case !s.writing.ok:
		if banner(.Error) {
			glyph(.Error)
			banner_body("retarget-result-error", s.writing.error)
		}
	case:
		w := s.writing.written
		passed := presenters.check_passed(s.writing.check)
		if banner(passed ? .Success : .Warning) {
			glyph(passed ? .Success : .Warning)
			// Each line wraps in the column; a path or other long word is
			// broken to its width (rule LN9).
			id := clay.ID("retarget-result")
			room := element_width(id)
			line :: proc(text: string, room: f32) {
				label(break_long_words(text, .Regular, pxu(SIZE_SMALL), room), ui.theme.text_muted, SIZE_SMALL)
			}
			if clay.UI(id)({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
				body(break_long_words(fmt.tprintf("Wrote %s (%s).", filepath.base(w.vmdl), presenters.plural(len(w.files), "file", "files")), .Regular, pxu(SIZE_BODY), room))
				path_line("retarget-result-path", w.vmdl, t.text_muted)
				if s.writing.kind == .Retarget_Export {
					line("Open the .vmdl. Keep the folder of the same name beside it for the DMX files.", room)
				}
				line(fmt_tprint("Read back: ", presenters.check_text(s.writing.check)), room)
				if s.writing.kind == .Retarget_Convert {
					for item in s.writing.batch.items {
						r := item.result
						line(fmt.tprintf("%s: %s referenced, %s copied.", filepath.base(item.source), presenters.plural(r.referenced, "clip", "clips"), presenters.plural(r.copied, "animation file", "animation files")), room)
						for c in r.converted {
							line(fmt_tprint("Retargeted ", presenters.converted_text(c), "; ", presenters.proportion_trick_text(c.report.baseline.proportion_trick, c.report.baseline.natural)), room)
							if text := presenters.penetration_text(c.report); text != "" {
								line(text, room)
							}
						}
					}
				}
				for note in w.notes {
					line(note, room)
				}
			}
		}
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
		return "", "Open a project, or give an absolute folder."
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

// The inspector keeps the file controls accessible even with the tree folded.
@(private = "file")
retarget_right :: proc() {
	s := &app.retarget
	t := ui.theme
	if clay.UI(clay.ID("retarget-right"))({
		layout = {sizing = {fixed(work_dock_width()), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = t.background,
	}) {
		if !ui.hide_tree {
			height := rig_source(&s.rigs[s.side]) == nil ? f32(68) : clamp((ui.height / ui.scale - 60) * 0.34, 144, 360)
			if clay.UI(clay.ID("retarget-outliner"))({
				layout = {sizing = {grow(), fixed(height)}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
				backgroundColor = t.faint,
				clip = {horizontal = true, vertical = true},
			}) {
				retarget_tree()
			}
		}
		if clay.UI()({layout = {sizing = {grow(), fixed(30)}, padding = pad(SPACE_1, SPACE_1)}, backgroundColor = t.header}) {
			for tab in Retarget_Tab {
				tab_button(tab, s.tab == tab)
			}
		}
		if clay.UI(clay.ID("retarget-tab-body", u32(s.tab)))({
			layout = {sizing = {grow(), grow()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			switch s.tab {
			case .Files:
				retarget_files()
			case .Mapping:
				mapping_tab()
			case .Body:
				body_tab()
			case .Options:
				options_tab()
			case .Clips:
				clips_tab()
			case .Export:
				export_tab()
			}
		}
	}
}

@(private = "file")
TAB_NAMES := [Retarget_Tab]string {
	.Mapping = "Map",
	.Body    = "Body",
	.Options = "Options",
	.Clips   = "Clips",
	.Export  = "Export",
	.Files   = "Files",
}

@(private = "file")
tab_button :: proc(tab: Retarget_Tab, current: bool) {
	t := ui.theme
	id := clay.ID("retarget-tab", u32(tab))
	focused := focusable(id)
	if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		focus_on(id)
		app.retarget.tab = tab
	}
	if clay.UI(id)({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(id, current),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = action_focus(focused),
	}) {
		label(TAB_NAMES[tab], current ? t.text : t.text_muted, SIZE_SMALL, current ? .Semibold : .Regular, .None)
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
		return "Finish opening the rigs before converting."
	case s.rigger_target && (source == nil || len(source.clips) == 0):
		return "Pick Stock clips or use Smart Port to animate your character."
	case source == nil:
		return "Open a source."
	case rig_source(onto) == nil:
		return "Choose a target."
	case len(source.clips) == 0:
		return "The source has no clips."
	case len(picked_clips()) == 0:
		return "Pick the clips to convert."
	case s.writing != nil && !job_done(s.writing):
		return "Writing…"
	}
	if issue := usecases.retarget_deformation_problem(source.skeleton, rig_source(onto).skeleton); issue != "" {
		return issue
	}
	if compat, ok := s.compat.?; ok && compat.verdict == .Incompatible && domain.RETARGET_PASSES[.Patch_Match] == nil {
		return "The bodies differ: comes in step 6."
	}
	switch s.output_mode {
	case .New_File:
		if _, problem := output_vmdl_path(); problem != "" {
			return problem
		}
	case .Existing:
		if s.output != nil && job_done(s.output) && s.output.project_copy {
			return "Under Output, choose “Use as target for New VMDL”."
		}
		if s.output == nil || !job_done(s.output) || !s.output.ok {
			return "Choose the VMDL to add to."
		}
		if !output_matches_target() {
			return "Under Output, choose “Use as target” to map the clip onto this model."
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
	job.path = first.path
	job.folder = request.to != "" ? request.to : request.append_to
	s.writing = job_go(job)
}

// The options changed: the preview is made again.
options_changed :: proc() {
	app.retarget.options_version += 1
}
