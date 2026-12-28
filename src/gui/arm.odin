package main

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Arm Retargeter's window: first-person clips (FBX files and weapon
// models) retargeted onto FPS arms, and what the library did at game time
// baked into stock assets. The same request as `toolgun arm convert`; every
// file is read and every conversion made by the use cases on a job.

// What an arm job takes and gives.
Arm_Job :: struct {
	source:   usecases.Arm_Source,
	target:   usecases.Arm_Target,
	stock:    usecases.Arm_Stock,
	request:  usecases.Arm_Convert_Request,
	result:   usecases.Arm_Convert_Result,
	failure:  usecases.Arm_Failure,
	progress: usecases.Arm_Progress,
	// A mapping to save, and where it went.
	rig:      domain.Arm_Skeleton,
	mapping:  domain.Hand_Mapping,
	palms:    domain.Palm_Frames,
	saved:    string,
	// A preview: the clip, the mapping edits, the weapon model, what it made.
	clip:     int,
	hands:    []usecases.Arm_Named_Hand,
	edited:   bool,
	weapon:   string,
	preview:  Arm_Preview_Data,
}

// A mapping reviewed in the window for one rig: the hands named by bones
// (nil keeps the rig's own), its palm directions, the mapping they make, and
// whether it is saved as the rig's preset (convert then reads it too).
Arm_Edit :: struct {
	arena:   virtual.Arena,
	hands:   []usecases.Arm_Named_Hand,
	palms:   domain.Palm_Frames,
	mapping: domain.Hand_Mapping,
	saved:   bool,
}

// A source file: the job reading it, and its mapping as reviewed.
Arm_File :: struct {
	path:    string,
	job:     ^Job,
	removed: bool,
	edit:    Arm_Edit,
}

// One clip of a file: a row of the Sources list.
Arm_Row :: struct {
	file: int,
	clip: int,
	on:   bool,
}

Arm_Output_Mode :: enum {
	New,
	Existing,
}

Arm_State :: struct {
	started:      bool,
	files:        [dynamic]Arm_File,
	rows:         [dynamic]Arm_Row,
	filter:       Field,
	visible:      [dynamic]int,
	selected:     int,
	target_closed, output_closed, options_closed: bool,
	// The rows are made once a file is read.
	rows_of:      [dynamic]bool,
	stock:        ^Job,
	// The install the stock targets were looked for in.
	stock_for:    string,
	target_choice: presenters.Arm_Target_Choice,
	custom:       [presenters.Arm_Target_Choice]string,
	target:       ^Job,
	target_path:  string,
	// The target read last whose outcome was taken note of.
	target_noted: ^Job,
	target_edit:  Arm_Edit,
	output_mode:  Arm_Output_Mode,
	project:      Field,
	// The project as Toolgun filled it in, and the last one taken in
	// (project_follow).
	filled:       string,
	seen:         int,
	model:        Field,
	existing:     string,
	options:      usecases.Arm_Convert_Request,
	fps:          Field,
	converting:   ^Job,
	converted:    ^Job,
	// Whether the report lists every change, not only the first few.
	all_changes:  bool,
	last_tick:    u64,
}

ARM_CHANGES_SHOWN :: 6

ARM_PROJECT_SETTING :: "arm_project"
ARM_MODEL_SETTING :: "arm_model"

arm_open_window :: proc() {
	s := &app.arm
	size := [2]i32{1180, 780}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Arm, "toolgun · Arm Retargeter", size, {720, 480}) {
		return
	}
	if windows[.Arm].focus == 0 {
		windows[.Arm].focus = clay.ID("arm-add").id
	}
	if s.started {
		return
	}
	context.allocator = windows[.Arm].ctx.allocator
	s.started = true
	s.options = usecases.arm_default_request()
	field_set(&s.fps, "30")
	model := gui_setting(ARM_MODEL_SETTING)
	field_set(&s.model, model != "" ? model : usecases.ARM_DEFAULT_OUTPUT)
	project_fill(&s.project, &s.filled, project_for_tool(ARM_PROJECT_SETTING))
	arm_stock_start()
}

arm_window_closed :: proc() {
	s := &app.arm
	arm_preview_release()
	arm_mapping_release()
	job_drop(&s.stock)
	job_drop(&s.target)
	job_drop(&s.converting)
	job_drop(&s.converted)
	virtual.arena_destroy(&s.target_edit.arena)
	for &f in s.files {
		job_drop(&f.job)
		virtual.arena_destroy(&f.edit.arena)
	}
	s^ = {}
}

arm_busy :: proc() -> bool {
	s := &app.arm
	busy := jobs_busy(s.stock, s.target, s.converting) || arm_mapping_busy() || arm_preview_busy()
	for f in s.files {
		busy ||= f.job != nil && !job_done(f.job)
	}
	return busy || arm_shot_pending()
}

@(private = "file")
arm_stock_start :: proc() {
	s := &app.arm
	job_drop(&s.stock)
	engine, ok := app.engine.?
	if !ok {
		arm_target_reopen()
		return
	}
	s.stock_for = strings.clone(engine.path, ui.ctx.allocator)
	job := job_new(.Arm_Stock)
	job.engine = app.engine
	s.stock = job_go(job)
}

// The project the output goes in, as typed or chosen.
arm_project :: proc() -> string {
	s := &app.arm
	if s.output_mode == .Existing {
		return usecases.arm_project_of(s.existing)
	}
	return strings.trim_space(field_text(&s.project))
}

// ---- files ------------------------------------------------------------------------------------

arm_add_files :: proc(paths: []string) {
	s := &app.arm
	for path in paths {
		lower := strings.to_lower(path, context.temp_allocator)
		if !(strings.has_suffix(lower, ".fbx") || strings.has_suffix(lower, ".vmdl") || strings.has_suffix(lower, ".vmdl_c")) {
			continue
		}
		append(&s.files, Arm_File{path = strings.clone(path, ui.ctx.allocator)})
		append(&s.rows_of, false)
		arm_file_read(len(s.files) - 1)
	}
	windows[.Arm].again = true
}

arm_file_read :: proc(i: int) {
	s := &app.arm
	f := &s.files[i]
	job_drop(&f.job)
	job := job_new(.Arm_Source)
	job.path = job_text(job, f.path)
	job.engine = app.engine
	job.folder = job_text(job, arm_project())
	f.job = job_go(job)
}

// Removes a clip's row; a file with no rows left goes too.
arm_remove_row :: proc(r: int) {
	s := &app.arm
	file := s.rows[r].file
	ordered_remove(&s.rows, r)
	for row in s.rows {
		if row.file == file {
			return
		}
	}
	arm_remove_file(file)
}

arm_remove_file :: proc(file: int) {
	s := &app.arm
	f := &s.files[file]
	f.removed = true
	job_drop(&f.job)
	for i := len(s.rows) - 1; i >= 0; i -= 1 {
		if s.rows[i].file == file {
			ordered_remove(&s.rows, i)
		}
	}
}

arm_source_of :: proc(file: int) -> ^usecases.Arm_Source {
	f := &app.arm.files[file]
	if f.job == nil || !job_done(f.job) || !f.job.ok {
		return nil
	}
	return &f.job.arm.source
}

arm_target_of :: proc() -> ^usecases.Arm_Target {
	s := &app.arm
	if s.target == nil || !job_done(s.target) || !s.target.ok {
		return nil
	}
	return &s.target.arm.target
}

// The mapping a file converts with: as reviewed, else its own.
arm_file_mapping :: proc(file: int) -> domain.Hand_Mapping {
	f := &app.arm.files[file]
	if f.edit.hands != nil {
		return f.edit.mapping
	}
	if source := arm_source_of(file); source != nil {
		return source.mapping
	}
	return {}
}

arm_target_mapping :: proc() -> domain.Hand_Mapping {
	s := &app.arm
	if s.target_edit.hands != nil {
		return s.target_edit.mapping
	}
	if target := arm_target_of(); target != nil {
		return target.mapping
	}
	return {}
}

// Keeps a reviewed mapping for a rig in the edit's own memory.
arm_edit_set :: proc(edit: ^Arm_Edit, rig: domain.Arm_Skeleton, hands: []usecases.Arm_Named_Hand, palms: domain.Palm_Frames, saved: bool) {
	virtual.arena_free_all(&edit.arena)
	allocator := virtual.arena_allocator(&edit.arena)
	edit.hands = arm_clone_hands(hands, allocator)
	edit.palms = palms
	edit.saved = saved
	edit.mapping, _ = usecases.arm_mapping_from_names(rig, edit.hands, allocator)
	windows[.Arm].again = true
}

// Whether an edit is something convert would not read by itself.
arm_edit_unsaved :: proc(edit: Arm_Edit) -> bool {
	if edit.saved {
		return false
	}
	if edit.hands != nil {
		return true
	}
	for side in domain.Hand_Side {
		if _, given := edit.palms[side].?; given {
			return true
		}
	}
	return false
}

arm_clone_hands :: proc(hands: []usecases.Arm_Named_Hand, allocator := context.allocator) -> []usecases.Arm_Named_Hand {
	if hands == nil {
		return nil
	}
	context.allocator = allocator
	out := make([]usecases.Arm_Named_Hand, len(hands))
	for h, i in hands {
		out[i] = {side = h.side, wrist = strings.clone(h.wrist), upper_arm = strings.clone(h.upper_arm), forearm = strings.clone(h.forearm), clavicle = strings.clone(h.clavicle)}
		out[i].helpers = make([]string, len(h.helpers))
		for b, k in h.helpers {
			out[i].helpers[k] = strings.clone(b)
		}
		out[i].digits = make([]usecases.Arm_Named_Digit, len(h.digits))
		for d, k in h.digits {
			nd := usecases.Arm_Named_Digit{role = d.role, metacarpal = strings.clone(d.metacarpal), tip = strings.clone(d.tip), extra_slot = strings.clone(d.extra_slot)}
			nd.segments = make([]string, len(d.segments))
			for b, j in d.segments {
				nd.segments[j] = strings.clone(b)
			}
			out[i].digits[k] = nd
		}
	}
	return out
}

// ---- target -----------------------------------------------------------------------------------

// The target file for the choice, and why there is none.
arm_target_file :: proc() -> (path, problem: string) {
	s := &app.arm
	switch s.target_choice {
	case .Human, .Citizen:
		if app.engine == nil {
			return "", "No s&box install: choose a custom model or hands."
		}
		if s.stock == nil || !job_done(s.stock) {
			return "", ""
		}
		stock := s.stock.arm.stock
		if s.target_choice == .Human {
			path, problem = stock.human, stock.human_missing
		} else {
			path, problem = stock.citizen, stock.citizen_missing
		}
		if path == "" {
			other := s.target_choice == .Citizen && stock.human != "" ? "the Human FPS arms, " : ""
			problem = fmt.tprintf("%s Choose %sa custom model or hands.", problem, other)
		}
		return
	case .Custom_Model, .Custom_Hands:
		path = s.custom[s.target_choice]
		if path == "" {
			return "", s.target_choice == .Custom_Model ? "Choose the model (.vmdl) with your arms." : "Choose the FBX of your hands."
		}
	}
	return
}

// Reads the target the choice names, when it is not the one read.
arm_target_reopen :: proc() {
	s := &app.arm
	path, _ := arm_target_file()
	if path == s.target_path && (s.target != nil || path == "") {
		return
	}
	job_drop(&s.target)
	s.target_path = strings.clone(path, ui.ctx.allocator)
	virtual.arena_free_all(&s.target_edit.arena)
	s.target_edit = {arena = s.target_edit.arena}
	if path == "" {
		return
	}
	job := job_new(.Arm_Target)
	job.path = job_text(job, path)
	job.engine = app.engine
	job.folder = job_text(job, arm_project())
	s.target = job_go(job)
}

// What another target would lose, for the project's list: its mapping.
arm_list_changes :: proc() -> string {
	return arm_edit_unsaved(app.arm.target_edit) ? "edited" : ""
}

arm_list_jobs :: proc() -> domain.Hand_Edits_At {
	return model_list_at(app.arm.target, nil, nil)
}

arm_choose_target :: proc(choice: presenters.Arm_Target_Choice) {
	s := &app.arm
	if choice != s.target_choice && model_open_waits(.Arm_Target, presenters.ARM_TARGETS[choice].name, s.target_path, arm_choose_named) {
		return
	}
	s.target_choice = choice
	if choice == .Custom_Model && s.custom[choice] == "" {
		s.custom[choice] = strings.clone(project_model({".vmdl"}, bones = true), ui.ctx.allocator)
	}
	if (choice == .Custom_Model && !model_list_any(.Arm_Target) || choice == .Custom_Hands) && s.custom[choice] == "" {
		dialog_open_file(choice == .Custom_Model ? .Arm_Target_Model : .Arm_Target_Hands)
	}
	arm_target_reopen()
}

// A target by its name on the list of the four.
@(private = "file")
arm_choose_named :: proc(name: string) {
	for info, choice in presenters.ARM_TARGETS {
		if info.name == name {
			arm_choose_target(choice)
		}
	}
}

@(private = "file")
arm_open_model :: proc(path: string) {
	arm_open_custom(.Custom_Model, path, arm_open_model)
}

@(private = "file")
arm_open_hands :: proc(path: string) {
	arm_open_custom(.Custom_Hands, path, arm_open_hands)
}

@(private = "file")
arm_open_custom :: proc(choice: presenters.Arm_Target_Choice, path: string, open: proc(path: string)) {
	s := &app.arm
	if path != s.target_path && model_open_waits(.Arm_Target, path, s.target_path, open) {
		return
	}
	s.custom[choice] = strings.clone(path, ui.ctx.allocator)
	s.target_choice = choice
	arm_target_reopen()
}

arm_dialog_answer :: proc(purpose: Dialog, paths: []string) {
	s := &app.arm
	if len(paths) == 0 {
		return
	}
	path := strings.clone(paths[0], ui.ctx.allocator)
	#partial switch purpose {
	case .Arm_Sources:
		arm_add_files(paths)
	case .Arm_Target_Model:
		arm_open_model(path)
	case .Arm_Target_Hands:
		arm_open_hands(path)
	case .Arm_Output:
		s.existing = path
		s.output_mode = .Existing
	case .Arm_Project:
		field_set(&s.project, path)
		gui_set(ARM_PROJECT_SETTING, path)
	case .Arm_Weapon:
		arm_preview_weapon(path)
	}
	windows[.Arm].again = true
}

// ---- jobs -------------------------------------------------------------------------------------

arm_job_run :: proc(job: ^Job, s: usecases.Services) {
	a := &job.arm
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Arm_Stock:
		a.stock = usecases.arm_stock_targets(s, engine.path)
		job.ok = true
	case .Arm_Source:
		a.source, job.error = usecases.arm_open_source(s, job.path, engine.path, "", job.folder)
		job.ok = job.error == ""
	case .Arm_Target:
		a.target, job.error = usecases.arm_open_target(s, job.path, engine.path, job.folder)
		job.ok = job.error == ""
	case .Arm_Save_Mapping:
		a.saved, job.error = usecases.arm_preset_save(s, a.rig, a.mapping, a.palms)
		job.ok = job.error == ""
	case .Arm_Preview:
		arm_preview_run(job, s)
	case .Arm_Convert:
		a.result, a.failure = usecases.arm_convert(s, a.request, &a.progress)
		job.ok = a.failure.code == ""
	}
}

@(private = "file")
arm_poll :: proc() {
	s := &app.arm
	if engine, ok := app.engine.?; ok && (s.stock == nil || s.stock_for != engine.path) {
		arm_stock_start()
	}
	if s.stock != nil && job_done(s.stock) {
		arm_target_reopen()
	}
	if s.target != s.target_noted && (s.target == nil || job_done(s.target)) {
		s.target_noted = s.target
		switch {
		case s.target == nil:
		case s.target.ok:
			project_model_opened(s.target_path, bones = true)
		case:
			project_model_failed(s.target_path)
		}
	}
	for &f, i in s.files {
		if f.removed || s.rows_of[i] || f.job == nil || !job_done(f.job) {
			continue
		}
		s.rows_of[i] = true
		if f.job.ok {
			if f.job.arm.source.is_model {
				project_model_opened(f.path, bones = true)
			}
			// In the order the files were added, whichever is read first.
			at := len(s.rows)
			for row, r in s.rows {
				if row.file > i {
					at = r
					break
				}
			}
			for _, c in f.job.arm.source.clips {
				inject_at(&s.rows, at, Arm_Row{file = i, clip = c, on = true})
				at += 1
			}
		}
	}
	if s.converting != nil && job_done(s.converting) {
		job_drop(&s.converted)
		s.converted, s.converting = s.converting, nil
		if a := &s.converted.arm; s.converted.ok {
			project_model_wrote(fmt.tprintf("%s/%s", a.request.assets, a.result.output_model), bones = true)
		}
	}
	// Another project was opened in Toolgun.
	if !arm_busy() {
		if directory, changed := project_follow(&s.seen); changed {
			project_fill(&s.project, &s.filled, project_for_tool(ARM_PROJECT_SETTING))
			// The model added to is another project's.
			if directory != "" && !usecases.project_holds(app.services, directory, s.existing) {
				s.existing = ""
			}
		}
	}
}

// ---- the request ------------------------------------------------------------------------------

// The conversion the window would run: every ticked row (or only the one
// given), the target, the output and the options. all_clips says which
// sources take every clip they have. Strings are the window's; a job clones
// what it keeps.
arm_request :: proc(only := -1, allocator := context.temp_allocator) -> (request: usecases.Arm_Convert_Request, all_clips: []bool) {
	s := &app.arm
	context.allocator = allocator
	request = s.options
	request.engine_path = ""
	if engine, ok := app.engine.?; ok {
		request.engine_path = engine.path
	}
	request.target, _ = arm_target_file()
	if s.target_edit.hands != nil {
		request.target_mapping = s.target_edit.hands
	}
	request.target_palms = s.target_edit.palms
	project := arm_project()
	if project != "" {
		request.assets = strings.concatenate({project, "/Assets"})
	}
	if s.output_mode == .Existing {
		request.output_model = usecases.arm_asset_path(s.existing)
	} else {
		request.output_model = strings.trim_space(field_text(&s.model))
	}
	if fps, ok := strconv.parse_f32(strings.trim_space(field_text(&s.fps))); ok {
		request.fps = fps
	} else {
		request.fps = 0
	}
	sources := make([dynamic]usecases.Arm_Source_Request)
	alls := make([dynamic]bool)
	for &f, i in s.files {
		source := arm_source_of(i)
		if f.removed || source == nil {
			continue
		}
		clips := make([dynamic]string)
		listed := 0
		for row, r in s.rows {
			if row.file != i {
				continue
			}
			listed += 1
			if only >= 0 ? r == only : row.on {
				append(&clips, source.clips[row.clip].name)
			}
		}
		if len(clips) == 0 {
			continue
		}
		append(&sources, usecases.Arm_Source_Request{path = f.path, clips = clips[:], mapping = f.edit.hands, palms = f.edit.palms})
		append(&alls, len(clips) == len(source.clips) && listed == len(source.clips))
	}
	request.sources = sources[:]
	return request, alls[:]
}

// Why Convert all cannot run yet; "" when it can.
// With only, for converting that row alone.
arm_blocked :: proc(only := -1) -> string {
	s := &app.arm
	files := 0
	for &f, i in s.files {
		if f.removed || only >= 0 && s.rows[only].file != i {
			continue
		}
		files += 1
		name := filepath.base(f.path)
		switch {
		case f.job != nil && !job_done(f.job):
			return fmt.tprintf("Reading %s…", name)
		case f.job == nil || !f.job.ok:
			return fmt.tprintf("%s could not be read: remove it or read it again.", name)
		}
		if arm_file_mapping(i).needs_review && (only >= 0 || arm_file_ticked(i)) {
			return fmt.tprintf("Review the mapping of %s (Mapping…).", name)
		}
	}
	if files == 0 {
		return "Add the clips to retarget."
	}
	request, _ := arm_request(only)
	if len(request.sources) == 0 {
		return "Tick the clips to convert."
	}
	path, problem := arm_target_file()
	switch {
	case problem != "":
		return problem
	case path == "" || s.target == nil:
		return "Looking for the install's FPS arms…"
	case !job_done(s.target):
		return "Reading the target…"
	case !s.target.ok:
		return "The target could not be read."
	case arm_target_mapping().needs_review:
		return "Review the target's mapping (Mapping…)."
	}
	if s.options.weapon_compatible {
		for &f, i in s.files {
			if f.removed || (only >= 0 ? s.rows[only].file != i : !arm_file_ticked(i)) {
				continue
			}
			if refused := usecases.arm_weapon_problem(arm_source_of(i)^, arm_target_of().rig, arm_target_mapping(), context.temp_allocator); refused != "" {
				return refused
			}
		}
	}
	if arm_project() == "" {
		switch {
		case s.output_mode == .New:
			return "Choose the project the arms go in."
		case s.existing == "":
			return "Choose the model the clips are added to."
		}
		return fmt.tprintf("%s is not in a project's Assets folder.", filepath.base(s.existing))
	}
	return usecases.arm_check_request(request)
}

@(private = "file")
arm_file_ticked :: proc(file: int) -> bool {
	for row in app.arm.rows {
		if row.file == file && row.on {
			return true
		}
	}
	return false
}

// Starts a conversion: every ticked row, or only the one given.
arm_convert_start :: proc(only := -1) {
	s := &app.arm
	if s.converting != nil {
		return
	}
	job := job_new(.Arm_Convert)
	allocator := job_allocator(job)
	request, _ := arm_request(only, allocator)
	request.target = job_text(job, request.target)
	request.assets = job_text(job, request.assets)
	request.output_model = job_text(job, request.output_model)
	request.engine_path = job_text(job, request.engine_path)
	request.target_mapping = arm_clone_hands(request.target_mapping, allocator)
	for &src in request.sources {
		src.path = job_text(job, src.path)
		src.mapping = arm_clone_hands(src.mapping, allocator)
		for &c in src.clips {
			c = job_text(job, c)
		}
	}
	job.arm.request = request
	s.converting = job_go(job)
	windows[.Arm].again = true
}

arm_convert_cancel :: proc() {
	if job := app.arm.converting; job != nil {
		usecases.arm_progress_cancel(&job.arm.progress)
	}
}

// The command that converts as the window would: arm convert, or the JSON
// API's submit when a mapping or palm directions reviewed here are not saved.
arm_command :: proc() -> (command: string, api: bool) {
	s := &app.arm
	request, all := arm_request()
	api = arm_edit_unsaved(s.target_edit)
	for f in s.files {
		api ||= !f.removed && arm_edit_unsaved(f.edit)
	}
	if api {
		return presenters.arm_api_command(arm_project()), true
	}
	target := presenters.ARM_TARGETS[s.target_choice].cli
	if target == "" {
		target = request.target != "" ? request.target : "FILE"
	}
	if len(request.sources) == 0 {
		dummy := request
		dummy.sources = {{path = "SOURCE.fbx"}}
		return presenters.arm_convert_command(dummy, target, arm_project(), {true}), false
	}
	return presenters.arm_convert_command(request, target, arm_project(), all), false
}

// ---- the window -------------------------------------------------------------------------------

arm_frame :: proc() {
	s := &app.arm
	converting := s.converting
	arm_poll()
	arm_mapping_poll()
	arm_preview_poll()
	arm_shot_drive()
	now := sdl.GetTicks()
	delta := f32(now - s.last_tick) / 1000
	s.last_tick = now
	overlay := arm_mapping_shown() || arm_preview_shown()
	ui.inert = overlay
	if !overlay && !ui.dragging && len(ui.drops) > 0 {
		arm_add_files(ui.drops[:])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Arm_Sources, many = true)
	case key_pressed(sdl.K_F, CTRL):
		focus_on(clay.ID("arm-filter"))
		s.filter.anchor, s.filter.cursor = 0, len(s.filter.text)
	case key_pressed(sdl.K_ESCAPE):
		if ui.focus == clay.ID("arm-filter").id && len(s.filter.text) > 0 {
			field_set(&s.filter, "")
		} else {
			arm_convert_cancel()
		}
	case key_pressed(sdl.K_RETURN, CTRL) || key_pressed(sdl.K_KP_ENTER, CTRL):
		if arm_blocked() == "" && s.converting == nil {
			arm_convert_start()
		}
	}
	t := ui.theme
	if clay.UI(clay.ID("arm-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		api := arm_header()
		if s.converting != converting {
			if data := clay.GetScrollContainerData(clay.ID("arm-main")); data.found {
				data.scrollPosition.y = 0
			}
		}
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			arm_main()
			arm_side(api)
		}
		ui.inert = false
		arm_mapping_popup()
		arm_preview_popup(delta)
	}
}

@(private = "file")
arm_header :: proc() -> (api: bool) {
	s := &app.arm
	busy := s.converting != nil
	blocked := busy ? "" : arm_blocked()
	command, request_needed := arm_command()
	work_command(command)
	if key_pressed(sdl.K_C, CTRL + SHIFT) {
		copy_text(command)
	}
	work_status(busy ? "Converting…" : blocked, arm_summary())
	if workbar(s.output_mode == .Existing ? s.existing : arm_project()) {
		if button("arm-add", "Add files…") {
			dialog_open_file(.Arm_Sources, many = true)
		}
		if busy {
			if button("arm-cancel", "Cancel") {
				arm_convert_cancel()
			}
		} else if button("arm-convert", "Convert", .Primary, enabled = blocked == "") {
			arm_convert_start()
		}
		if hovered(clay.ID("arm-add")) {
			tooltip("Add files · Ctrl+O", .Regular)
		} else if hovered(clay.ID("arm-convert")) {
			tooltip(blocked == "" ? "Convert checked clips · Ctrl+Enter" : blocked, .Regular)
		} else if hovered(clay.ID("arm-cancel")) {
			tooltip("Cancel conversion · Esc", .Regular)
		}
	}
	return request_needed
}

// Rows of one file are contiguous, including after an asynchronous read.
@(private = "file")
arm_summary :: proc() -> string {
	s := &app.arm
	on, files, last := 0, 0, -1
	for item in s.rows {
		if item.on {
			on += 1
			if last != item.file {
				last = item.file
				files += 1
			}
		}
	}
	if len(s.rows) == 0 {
		return ""
	}
	return fmt.tprintf("%d/%d clips · %s", on, len(s.rows), presenters.plural(files, "file", "files"))
}

@(private = "file")
arm_main :: proc() {
	s := &app.arm
	t := ui.theme
	list := clay.ID("arm-main")
	if clay.UI()({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}}) {
		if clay.UI()({
			layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
			backgroundColor = t.surface,
			border = {color = t.divider, width = {bottom = 1}},
		}) {
			section_label("Sources")
			if field("arm-filter", &s.filter, "Filter clips or files") {
				s.selected = 0
				if data := clay.GetScrollContainerData(list); data.found {
					data.scrollPosition.y = 0
				}
			}
			arm_filter_rows()
			if len(s.filter.text) > 0 {
				if link("arm-filter-clear", "Clear", size = SIZE_SMALL) {
					field_set(&s.filter, "")
					focus_on(clay.ID("arm-filter"))
				}
			}
			if len(s.visible) > 0 {
				if link("arm-all", "All", size = SIZE_SMALL) {
					arm_tick(s.visible[:], true)
				}
				if link("arm-none", "None", size = SIZE_SMALL) {
					arm_tick(s.visible[:], false)
				}
			}
		}
		if len(s.visible) > 0 && ui.focus == clay.ID("arm-filter").id && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_DOWN)) {
			focus_on(list)
		}
		s.selected = clamp(s.selected, 0, max(0, len(s.visible) - 1))
		focused, changed := list_keys(list, &s.selected, len(s.visible))
		remove := -1
		if focused && len(s.visible) > 0 {
			r := s.visible[s.selected]
			if changed {
				arm_reveal(list, clay.ID("arm-row", u32(r)))
			}
			switch {
			case key_pressed(sdl.K_A, CTRL):
				arm_tick(s.visible[:], true)
			case key_pressed(sdl.K_SPACE):
				s.rows[r].on = !s.rows[r].on
			case key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER):
				arm_preview_open(r)
			case key_pressed(sdl.K_M):
				arm_mapping_open(s.rows[r].file)
			case key_pressed(sdl.K_DELETE):
				remove = r
			}
		}
		if clay.UI(list)({
			layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			backgroundColor = ui.dragging ? t.selection : t.background,
		}) {
			if s.converting != nil || s.converted != nil {
				if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), layoutDirection = .TopToBottom}}) {
					arm_conversion()
				}
			}
			if r := arm_sources(); r >= 0 {
				remove = r
			}
		}
		if remove >= 0 {
			arm_remove_row(remove)
			focus_on(list)
		}
	}
}

// The same keyboard scrolling for clips and mapping results. Use Clay's
// measured bounds so file headings, wrapped diagnostics and scaling count.
arm_reveal :: proc(list, item: clay.ElementId) {
	box, target := clay.GetElementData(list), clay.GetElementData(item)
	if data := clay.GetScrollContainerData(list); data.found && box.found && target.found {
		top := target.boundingBox.y - box.boundingBox.y
		bottom := top + target.boundingBox.height - box.boundingBox.height
		if top < 0 || bottom > 0 {
			data.scrollPosition.y -= top < 0 ? top : bottom
			ui.again = true
		}
	}
}

@(private = "file")
arm_side_width :: proc() -> f32 {
	return workspace_width() >= 1040 ? 320 : 280
}

@(private = "file")
arm_side :: proc(api: bool) {
	s := &app.arm
	t := ui.theme
	if clay.UI(clay.ID("arm-side"))({
		layout = {sizing = {fixed(arm_side_width()), grow()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.divider, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if api {
			if row() {
				if button("arm-copy-request", "Copy request") {
					request, _ := arm_request()
					copy_text(presenters.arm_request_json(request, context.temp_allocator))
				}
				label("request.json", t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			muted("The command needs this file for unsaved mappings.", SIZE_SMALL)
		}
		if disclosure("arm-target-section", "Target rig", &s.target_closed) {
			arm_target_panel()
		}
		if disclosure("arm-output-section", "Output", &s.output_closed) {
			arm_output_panel()
		}
		if disclosure("arm-options-section", "Conversion", &s.options_closed) {
			arm_options_panel()
		}
	}
}

// ---- sources ----------------------------------------------------------------------------------

@(private = "file")
arm_filter_rows :: proc() {
	s := &app.arm
	if s.visible == nil {
		s.visible = make([dynamic]int, ui.ctx.allocator)
	}
	clear(&s.visible)
	filter := strings.to_lower(strings.trim_space(field_text(&s.filter)), context.temp_allocator)
	file := -1
	match := false
	for item, r in s.rows {
		if filter != "" {
			if file != item.file {
				file = item.file
				match = strings.contains(strings.to_lower(filepath.base(s.files[file].path), context.temp_allocator), filter)
			}
			if !match {
				clip := arm_source_of(file).clips[item.clip]
				if !strings.contains(strings.to_lower(clip.name, context.temp_allocator), filter) {
					continue
				}
			}
		}
		append(&s.visible, r)
	}
}

@(private = "file")
arm_tick :: proc(indices: []int, on: bool) {
	for r in indices {
		app.arm.rows[r].on = on
	}
}

@(private = "file")
arm_sources :: proc() -> (remove: int) {
	s := &app.arm
	t := ui.theme
	remove = -1
	files := 0
	for &f, i in s.files {
		if f.removed {
			continue
		}
		files += 1
		if source := arm_source_of(i); source == nil || len(source.clips) == 0 {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
				arm_file_state(i)
			}
		}
	}
	if files == 0 {
		if clay.UI(clay.ID("arm-drop"))({
			layout = {sizing = {grow(), grow()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
		}) {
			heading("Drop first-person clips here")
			muted("FBX, VMDL or VMDL_C", SIZE_SMALL)
			if button("arm-drop-add", "Add files…") {
				dialog_open_file(.Arm_Sources, many = true)
			}
		}
		return
	}
	if len(s.visible) == 0 && len(s.rows) > 0 {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_3)}}) {
			muted("No clips or files match the filter.")
		}
	}
	// Mapping belongs to the rig, not the individual clip.
	first := 0
	for first < len(s.visible) {
		file := s.rows[s.visible[first]].file
		last, on := first, 0
		for last < len(s.visible) && s.rows[s.visible[last]].file == file {
			if s.rows[s.visible[last]].on {
				on += 1
			}
			last += 1
		}
		source := arm_source_of(file)
		if clay.UI()({
			layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
			backgroundColor = t.surface,
			border = {color = t.divider, width = {bottom = 1}},
		}) {
			all := on == last - first
			if checkbox("arm-file-check", &all, index = u32(file)) {
				arm_tick(s.visible[first:last], all)
			}
			id := clay.ID("arm-file-name", u32(file))
			if clay.UI(id)({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
				label(elide(filepath.base(source.path), .Semibold, pxu(SIZE_BODY), element_width(id), from_start = true), t.text, SIZE_BODY, .Semibold, .None)
			}
			if hovered(id) {
				tooltip(source.path)
			}
			label(fmt.tprintf("%d/%d", on, last - first), t.text_muted, SIZE_SMALL, .Mono, .None)
			if workspace_width() >= 920 {
				label(usecases.arm_graph_text(source.graph), t.text_muted, SIZE_SMALL, wrap = .None)
			}
			arm_mapping_chip(arm_file_mapping(file))
			if button("arm-row-mapping", "Mapping…", index = u32(file)) {
				arm_mapping_open(file)
			}
		}
		if workspace_width() < 920 {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1)}, backgroundColor = t.surface}) {
				muted(usecases.arm_graph_text(source.graph), SIZE_SMALL)
			}
		}
		for i in first ..< last {
			r := s.visible[i]
			if arm_row(&s.rows[r], r, i) {
				remove = r
				s.selected = i
			}
		}
		first = last
	}
	return
}

// A file being read, or the reason it could not be.
@(private = "file")
arm_file_state :: proc(i: int) {
	f := &app.arm.files[i]
	t := ui.theme
	name := filepath.base(f.path)
	if f.job == nil || !job_done(f.job) {
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(fmt.tprintf("Reading %s…", name), t.text_muted, SIZE_SMALL)
			}
		}
		progress_bar(-1)
		return
	}
	if f.job.ok {
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				muted(fmt.tprintf("%s has no clips.", name))
			}
			if button("arm-file-remove", "Remove", index = u32(i)) {
				arm_remove_file(i)
			}
		}
		return
	}
	if banner(.Error) {
		glyph(.Error)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
			body(fmt.tprintf("%s: %s", name, f.job.error))
			path_line(fmt.tprintf("arm-failed-path-%d", i), f.path, t.text_muted)
			if row() {
				if button("arm-file-again", "Read again", index = u32(i)) {
					arm_file_read(i)
				}
				if button("arm-file-remove", "Remove", index = u32(i)) {
					arm_remove_file(i)
				}
				if button("arm-file-copy", "Copy details", index = u32(i)) {
					copy_text(fmt.tprintf("%s: %s", f.path, f.job.error))
				}
			}
		}
	}
}

// Clip selection controls the keyboard, independently of the conversion ticks.
@(private = "file")
arm_row :: proc(item: ^Arm_Row, r, visible: int) -> (remove: bool) {
	s := &app.arm
	t := ui.theme
	clip := arm_source_of(item.file).clips[item.clip]
	id := clay.ID("arm-row", u32(r))
	list := clay.ID("arm-main")
	selected := s.selected == visible && ui.focus == list.id
	if clay.UI(id)({
		layout = {sizing = {grow(), fixed(24)}, padding = {left = pxu(32), right = pxu(SPACE_3)}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = selected ? t.selection : (hovered(id) ? t.hover : clay.Color{}),
	}) {
		if checkbox("arm-row-on", &item.on, index = u32(r)) {
			s.selected = visible
		}
		cell := clay.ID("arm-clip", u32(r))
		if clicked(cell) {
			s.selected = visible
			focus_on(list)
			if ui.double {
				arm_preview_open(r)
			}
		}
		length := clip.fps > 0 ? fmt.tprintf("%df · %g fps", clip.frames, clip.fps) : fmt.tprintf("%df", clip.frames)
		if clay.UI(cell)({layout = {sizing = {grow(), grow()}, childAlignment = {y = .Center}}}) {
			// Shortened, not clipped: Clay clips 100 elements at most, and a
			// file can have more clips.
			room := px(workspace_width() - arm_side_width() - 32 - 16 - SPACE_3 - 4 * SPACE_2) - text_width(length, .Mono, pxu(SIZE_SMALL))
			for word in ([?]string{"Preview", "Remove"}) {
				room -= text_width(word, .Regular, pxu(SIZE_SMALL))
			}
			shown := elide(clip.name, .Mono, pxu(SIZE_SMALL), room)
			label(shown, item.on ? t.text : t.text_muted, SIZE_SMALL, .Mono, .None)
			if shown != clip.name && hovered(cell) {
				tooltip(clip.name)
			}
		}
		label(length, t.text_muted, SIZE_SMALL, .Mono, .None)
		if link("arm-row-preview", "Preview", u32(r), size = SIZE_SMALL) {
			arm_preview_open(r)
		}
		remove = link("arm-row-remove", "Remove", u32(r), size = SIZE_SMALL, plain = true)
	}
	return
}

arm_mapping_chip :: proc(mapping: domain.Hand_Mapping) {
	if mapping.needs_review {
		severity(.Warning, presenters.arm_review_text(mapping), SIZE_SMALL)
	} else {
		label(presenters.arm_review_text(mapping), ui.theme.text_muted, SIZE_SMALL, wrap = .None)
	}
}

// ---- target -----------------------------------------------------------------------------------

@(private = "file")
arm_target_panel :: proc() {
	s := &app.arm
	t := ui.theme
	if column(SPACE_2) {
		if clay.UI(clay.ID("arm-targets"))({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
			for info, choice in presenters.ARM_TARGETS {
				id := clay.ID("arm-target", u32(choice))
				focused := focusable(id)
				if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE)) {
					focus_on(id)
					arm_choose_target(choice)
				}
				decl := list_row(id, s.target_choice == choice)
				decl.layout.sizing.height = fixed(24)
				decl.layout.padding = {left = pxu(SPACE_2), right = pxu(SPACE_2)}
				decl.layout.childGap = pxu(SPACE_2)
				if focused {
					decl.border = {color = t.focus, width = clay.BorderOutside(1)}
				}
				if clay.UI(id)(decl) {
					radio(s.target_choice == choice)
					label(info.name, t.text, wrap = .None)
					if hovered(id) {
						if path := s.custom[choice]; path != "" {
							tooltip(path)
						} else {
							tooltip(info.hint, .Regular)
						}
					}
				}
			}
		}
		if s.target_choice == .Custom_Model || s.target_choice == .Custom_Hands {
			if button("arm-target-choose", s.target_choice == .Custom_Model ? "Choose model…" : "Choose FBX…") {
				dialog_open_file(s.target_choice == .Custom_Model ? .Arm_Target_Model : .Arm_Target_Hands)
			}
		}
		if s.target_choice == .Custom_Model {
			if row := model_list_box(.Arm_Target, s.custom[.Custom_Model]); row != nil {
				arm_dialog_answer(.Arm_Target_Model, {row.path})
			}
		}
		_, problem := arm_target_file()
		if problem != "" {
			if banner(.Warning) {
				glyph(.Warning)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					body(problem)
				}
			}
			return
		}
		switch {
		case s.target == nil || !job_done(s.target):
			muted(s.target == nil ? "Looking for the install's FPS arms…" : fmt.tprintf("Reading %s…", filepath.base(s.target_path)), SIZE_SMALL)
			progress_bar(-1)
		case !s.target.ok:
			if banner(.Error) {
				glyph(.Error)
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
					body(fmt.tprintf("%s: %s", filepath.base(s.target_path), s.target.error))
					if row() {
						if button("arm-target-again", "Read again") {
							job_drop(&s.target)
							s.target_path = ""
							arm_target_reopen()
						}
						if button("arm-target-copy", "Copy details") {
							copy_text(fmt.tprintf("%s: %s", s.target_path, s.target.error))
						}
					}
				}
			}
		case:
			target := &s.target.arm.target
			path_line("arm-target-path", s.target_path, t.text_muted)
			if row() {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					muted(usecases.arm_graph_text(target.graph), SIZE_SMALL)
				}
				label(fmt.tprintf("%d bones", len(target.rig.bones)), t.text, SIZE_SMALL, .Mono, .None)
			}
			if row() {
				arm_mapping_chip(arm_target_mapping())
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if button("arm-target-mapping", "Mapping…") {
					arm_mapping_open(-1)
				}
			}
			for note in target.notes {
				label(note, t.text_muted, SIZE_SMALL)
			}
		}
	}
}

// ---- output -----------------------------------------------------------------------------------

@(private = "file")
arm_output_panel :: proc() {
	s := &app.arm
	t := ui.theme
	if column(SPACE_2) {
		mode := int(s.output_mode)
		if segmented("arm-output-mode", {"New VMDL", "Add to VMDL"}, &mode) {
			s.output_mode = Arm_Output_Mode(mode)
		}
		switch s.output_mode {
		case .New:
			label("Project", t.text_muted, SIZE_SMALL, wrap = .None)
			if row() {
				if field("arm-project", &s.project, "/path/to/project", path = true) {
					gui_set(ARM_PROJECT_SETTING, field_text(&s.project))
				}
				if button("arm-project-choose", "Browse…") {
					dialog_open_folder(.Arm_Project, field_text(&s.project))
				}
			}
			label("Model in Assets", t.text_muted, SIZE_SMALL, wrap = .None)
			if field("arm-model", &s.model, usecases.ARM_DEFAULT_OUTPUT, path = true) {
				gui_set(ARM_MODEL_SETTING, field_text(&s.model))
			}
			project := arm_project()
			model := strings.trim_space(field_text(&s.model))
			if project != "" && model != "" {
				arm_path_line("arm-output-path", fmt.tprintf("%s/Assets/%s", project, model))
			}
			muted("Existing sequences at this path are kept.", SIZE_SMALL)
		case .Existing:
			if button("arm-output-choose", s.existing == "" ? "Choose VMDL…" : "Choose another VMDL…") {
				dialog_open_file(.Arm_Output)
			}
			if row := model_list_menu(.Arm_Output, "arm-output-models", "Models of this project", 232); row != nil {
				arm_dialog_answer(.Arm_Output, {row.path})
			}
			if s.existing != "" {
				arm_path_line("arm-output-path", s.existing)
				if arm_project() == "" {
					if banner(.Error) {
						glyph(.Error)
						if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
							body(fmt.tprintf("%s is not in a project's Assets folder: choose a model inside one.", filepath.base(s.existing)))
						}
					}
				}
			}
			muted("Name conflicts from other sources get a _retargeted suffix.", SIZE_SMALL)
		}
	}
}

// A path cut at its start to fit, with Copy for all of it (rule LN9).
arm_path_line :: proc(id, path: string) {
	path_line(id, path, ui.theme.text)
}

// ---- options ----------------------------------------------------------------------------------

@(private = "file")
arm_options_panel :: proc() {
	s := &app.arm
	t := ui.theme
	if column(SPACE_1) {
		if row() {
			label("Sample fps", t.text, wrap = .None)
			fps, ok := strconv.parse_f32(strings.trim_space(field_text(&s.fps)))
			_ = field("arm-fps", &s.fps, "30", invalid = !ok || fps < 1 || fps > 240, width = 72)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("arm-options-reset", "Defaults", size = SIZE_SMALL) {
				s.options = usecases.arm_default_request()
				field_set(&s.fps, "30")
			}
		}
		if hovered(clay.ID("arm-fps")) {
			tooltip(presenters.ARM_FPS_HELP, .Regular)
		}
		for info, o in presenters.ARM_OPTIONS {
			dependent := o == .Travel_Scale || o == .Weapon_Grip
			enabled := !dependent || s.options.motion.transfer_wrist_position
			id := clay.ID("arm-option-row", u32(o))
			if clay.UI(id)({
				layout = {sizing = {grow(), fixed(24)}, padding = {left = dependent ? pxu(SPACE_4) : 0}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
				backgroundColor = hovered(id) ? t.hover : clay.Color{},
			}) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(info.name, enabled ? t.text : t.disabled)
				}
				_ = toggle("arm-option", presenters.arm_option(&s.options, o), enabled, u32(o))
				if hovered(id) {
					tooltip(enabled ? info.help : "Enable wrist travel first.", .Regular)
				}
			}
		}
	}
}

// ---- the conversion ---------------------------------------------------------------------------

@(private = "file")
arm_conversion :: proc() {
	s := &app.arm
	t := ui.theme
	if job := s.converting; job != nil {
		if column(SPACE_2) {
			stage, done, total := usecases.arm_progress_read(&job.arm.progress, context.temp_allocator)
			text := stage != "" ? stage : "starting"
			if total > 0 {
				text = fmt.tprintf("%s · %d of %s baked", text, done, presenters.plural(total, "clip", "clips"))
			}
			if row() {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(fmt.tprintf("%s · %d s", text, int((sdl.GetTicks() - job.started) / 1000)), t.text_muted, SIZE_SMALL)
				}
			}
			progress_bar(total > 0 ? done * 1000 / total : -1)
		}
		return
	}
	job := s.converted
	if job == nil {
		return
	}
	a := &job.arm
	if !job.ok {
		if a.failure.code == "cancelled" {
			if banner(.Info) {
				glyph(.Info)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					body("Cancelled. Nothing was written.")
				}
				if link("arm-result-dismiss", "Dismiss", size = SIZE_SMALL) {
					job_drop(&s.converted)
				}
			}
			return
		}
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
				label("The conversion did not finish; nothing was written.", t.text, SIZE_BODY, .Semibold)
				body(a.failure.message)
				if row() {
					if a.failure.code == "mapping_required" {
						if button("arm-failure-mapping", "Mapping…") {
							arm_mapping_open(arm_file_index(a.failure.input))
						}
					}
					if button("arm-failure-again", "Try again", enabled = arm_blocked() == "") {
						arm_convert_start()
					}
					if button("arm-failure-copy", "Copy details") {
						copy_text(fmt.tprintf("%s: %s", a.failure.code, a.failure.message))
					}
				}
			}
		}
		return
	}
	report := presenters.arm_report(a.result, context.temp_allocator)
	if column(SPACE_3) {
		warned := false
		for w in report.weapons {
			warned ||= len(w.warnings) > 0
		}
		if banner(warned ? .Warning : .Success) {
			glyph(warned ? .Warning : .Success)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				body(report.summary)
			}
			if button("arm-result-show", "Show folder") {
				open_path(filepath.dir(fmt.tprintf("%s/%s", job.arm.request.assets, a.result.output_model)))
			}
			if button("arm-result-copy", "Copy report") {
				copy_text(arm_report_text(report))
			}
		}
		changes := report.changes
		if len(changes) > ARM_CHANGES_SHOWN && !s.all_changes {
			changes = changes[:ARM_CHANGES_SHOWN]
		}
		arm_report_list("Changes", changes, true)
		if len(report.changes) > ARM_CHANGES_SHOWN {
			if link("arm-result-changes", s.all_changes ? "Show fewer changes" : fmt.tprintf("Show all %d changes", len(report.changes)), size = SIZE_SMALL) {
				s.all_changes = !s.all_changes
			}
		}
		if report.backup != "" {
			arm_report_list("Backup", {report.backup}, true)
		}
		if len(report.weapons) > 0 {
			if column(SPACE_1) {
				heading("Weapon prefabs")
				for w in report.weapons {
					label(w.prefab, t.text, SIZE_SMALL, .Mono)
					label(w.detail, t.text_muted, SIZE_SMALL)
					for warning in w.warnings {
						if row(SPACE_2) {
							severity(.Warning, "warning", SIZE_SMALL)
							if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
								label(warning, t.text, SIZE_SMALL)
							}
						}
					}
					for n in w.notes {
						if row(SPACE_2) {
							glyph(.Info, SIZE_SMALL)
							if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
								label(n, t.text, SIZE_SMALL)
							}
						}
					}
				}
			}
		}
		arm_report_list("Notes", report.notes, false)
		if column(SPACE_1) {
			heading("What cannot be baked")
			if row(SPACE_2) {
				glyph(.Info, SIZE_SMALL)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(usecases.ARM_NOT_BAKED, t.text, SIZE_SMALL)
				}
			}
		}
		divider()
	}
}

@(private = "file")
arm_report_list :: proc(heading_text: string, lines: []string, mono_lines: bool) {
	if len(lines) == 0 {
		return
	}
	t := ui.theme
	if column(SPACE_1) {
		heading(heading_text)
		for line in lines {
			label(line, t.text, SIZE_SMALL, mono_lines ? .Mono : .Regular)
		}
	}
}

@(private = "file")
arm_report_text :: proc(r: presenters.Arm_Report) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintln(&b, r.summary)
	for c in r.changes {
		fmt.sbprintfln(&b, "change: %s", c)
	}
	if r.backup != "" {
		fmt.sbprintfln(&b, "backup: %s", r.backup)
	}
	for w in r.weapons {
		fmt.sbprintfln(&b, "weapon: %s", w.prefab)
		fmt.sbprintfln(&b, "  %s", w.detail)
		for warning in w.warnings {
			fmt.sbprintfln(&b, "  warning: %s", warning)
		}
		for n in w.notes {
			fmt.sbprintfln(&b, "  note: %s", n)
		}
	}
	for n in r.notes {
		fmt.sbprintfln(&b, "note: %s", n)
	}
	fmt.sbprintfln(&b, "note: %s", usecases.ARM_NOT_BAKED)
	return strings.to_string(b)
}

// The file a failure names, or -1 for the target.
arm_file_index :: proc(input: string) -> int {
	for f, i in app.arm.files {
		if !f.removed && (f.path == input || arm_source_of(i) != nil && arm_source_of(i).path == input) {
			return i
		}
	}
	return -1
}

