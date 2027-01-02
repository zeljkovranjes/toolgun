package main

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"


import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Ragdoll and hitboxes' window: a rigged model's physics bodies, joints and
// hitboxes, fitted by the use case, previewed over the textured model, tuned
// body by body and written as `toolgun ragdoll` writes them. Reading and
// writing run on jobs; a fit takes milliseconds and runs as settings change.

// What a ragdoll job takes and gives.
Ragdoll_Job :: struct {
	reference: usecases.Ragdoll_Reference_Choice,
	// Where a new model goes: the surfaces of that project are offered too.
	output:    string,
	session:   usecases.Ragdoll_Session,
	ragdoll:   domain.Ragdoll,
	request:   usecases.Ragdoll_Write_Request,
	result:    usecases.Ragdoll_Write_Result,
	// The full body with it: pieces at every limb and the list of limbs.
	full:      bool,
	body:      usecases.Body_Request,
	limbs:     int,
}

Ragdoll_Output_Mode :: enum {
	Into_Model,
	New_Model,
}

// What the list and the inspector are about.
Ragdoll_List :: enum {
	Bodies,
	Hitboxes,
}

// The part of the selected hitbox being dragged in the view.
Ragdoll_Handle :: enum {
	None,
	Start,
	End,
	Middle,
	Radius,
}

Ragdoll_State :: struct {
	started:     bool,
	path:        string,
	opening:     ^Job,
	// The job a model was read by, kept while it is shown.
	opened:      ^Job,
	reference:   usecases.Ragdoll_Reference_Choice,
	mode:        domain.Ragdoll_Mode,
	density:     Field,
	mass:        Field,
	percentile:  Field,
	capsules:    bool,
	hitboxes:    bool,
	// Changes to bodies, by bone name, in the window's memory.
	edits:       [dynamic]usecases.Ragdoll_Body_Edit,
	// Changes to hitboxes, by key, and new ones; the same.
	changes:     [dynamic]usecases.Ragdoll_Hitbox_Change,
	// The surface of everything, "" for the model's own or flesh.
	surface:     string,
	// The model's own hitboxes in place of fitted ones.
	own:         bool,
	// Changes are made on the other side as well.
	mirror:      bool,
	list:        Ragdoll_List,
	// The selected hitbox's key, "" for none.
	hitbox:      string,
	tags:        Field,
	tags_of:     string,
	grab:        struct {
		handle: Ragdoll_Handle,
		press:  [2]f32,
		// The change and the radius as they were before the pointer moved.
		moved:  bool,
		edit:   domain.Ragdoll_Hitbox_Edit,
		radius: f32,
	},
	// As fitted, before the changes by hand.
	base_arena:  virtual.Arena,
	base:        domain.Ragdoll,
	// The fitted ragdoll, in its own memory; fit_error says why there is none.
	arena:       virtual.Arena,
	ragdoll:     domain.Ragdoll,
	fitted:      bool,
	fit_error:   string,
	fit_ms:      f64,
	// The fit's settings changed, or only what was changed by hand.
	stale:       bool,
	changed:     bool,
	// The model shown was written into since it was opened.
	wrote:       bool,
	selected:    int,
	// What was set and changed by hand before and after, and as it was last seen.
	undo, redo:  [dynamic]Ragdoll_Step,
	step:        Ragdoll_Step,
	bodies, boxes: List,
	reveal:      bool,
	mass_bone:   Field,
	body_mass:   Field,
	closed:      struct {
		model, fit, fine, body: bool,
	},
	// Also write the joints and pieces of limbs that come off.
	limbs:       bool,
	// The surface being typed, and the field it is in.
	surface_field: Field,
	surface_in:  u32,
	adding:      Field,
	output_mode: Ragdoll_Output_Mode,
	output:      Field,
	// The output as Toolgun filled it in, and the file it was for.
	filled:      string,
	output_for:  string,
	// The last project taken in (project_follow).
	seen:        int,
	writing:     ^Job,
	written:     ^Job,
	camera:      Camera,
	show:        bit_set[Ragdoll_Show],
	pose:        f32,
	posed_at:    f32,
	view:        Rig_View,
	view_of:     ^Job,
	// The install the shown model was read with: its content and limits.
	engine_for:  string,
}

// The density field's default: domain.RAGDOLL_DENSITY as text.
RAGDOLL_DENSITY_TEXT :: "900"

ragdoll_open_window :: proc() {
	s := &app.ragdoll
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Ragdoll, "toolgun · Physics", size, {860, 560}) {
		return
	}
	if windows[.Ragdoll].focus == 0 {
		windows[.Ragdoll].focus = clay.ID("ragdoll-open").id
	}
	if s.started {
		return
	}
	s.started = true
	s.hitboxes, s.mirror = true, true
	s.selected = -1
	context.allocator = windows[.Ragdoll].ctx.allocator
	s.camera = CAMERA_DEFAULT
	s.show = {.Mesh, .Shapes, .Joints}
	s.closed.model, s.closed.fine = true, true
	field_set(&s.density, RAGDOLL_DENSITY_TEXT)
	field_set(&s.percentile, "70")
}

ragdoll_window_closed :: proc() {
	s := &app.ragdoll
	ragdoll_preview_free()
	virtual.arena_destroy(&s.view.arena)
	virtual.arena_destroy(&s.arena)
	virtual.arena_destroy(&s.base_arena)
	job_drop(&s.opening)
	job_drop(&s.opened)
	job_drop(&s.writing)
	job_drop(&s.written)
	s^ = {}
}

ragdoll_busy :: proc() -> bool {
	s := &app.ragdoll
	return jobs_busy(s.opening, s.writing) || ragdoll_shot_pending()
}

// The model shown, once read.
ragdoll_session :: proc() -> ^usecases.Ragdoll_Session {
	s := &app.ragdoll
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return &s.opened.ragdoll.session
}

@(private = "file")
RAGDOLL_READS := [?]string{".vmdl", ".fbx", ".glb", ".gltf", ".vrm", ".dmx"}

ragdoll_open_file :: proc(path: string) {
	s := &app.ragdoll
	lower := strings.to_lower(path, context.temp_allocator)
	known := false
	for e in RAGDOLL_READS {
		known ||= strings.has_suffix(lower, e)
	}
	if !known {
		s.fit_error = fmt.aprintf("%s is not a model this tool reads: choose a .vmdl, .fbx, .glb, .gltf or .dmx.", filepath.base(path), allocator = ui.ctx.allocator)
		return
	}
	if model_open_waits(.Ragdoll, path, s.opened != nil ? s.opened.path : "", ragdoll_open_file) {
		return
	}
	ragdoll_read(path)
}

// again: the model shown is read once more, and keeps the bodies changed.
@(private = "file")
ragdoll_read :: proc(path: string, again := false) {
	s := &app.ragdoll
	job := job_new(.Ragdoll_Open)
	job.path = job_text(job, path)
	job.again = again && (s.opening == nil || s.opening.again)
	job_drop(&s.opening)
	s.path = strings.clone(path, ui.ctx.allocator)
	job.engine = app.engine
	s.engine_for = ragdoll_engine_path()
	job.ragdoll.reference = s.reference
	job.ragdoll.output = job_text(job, project_output(path, "ragdoll", ".vmdl"))
	s.opening = job_go(job)
	s.fit_error = ""
	windows[.Ragdoll].again = true
}

ragdoll_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.ragdoll
	#partial switch purpose {
	case .Ragdoll_Model:
		ragdoll_open_file(path)
	case .Ragdoll_Output:
		out := path
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			out = strings.concatenate({out, ".vmdl"}, context.temp_allocator)
		}
		field_set(&s.output, out)
		s.output_mode = .New_Model
	}
	windows[.Ragdoll].again = true
}

ragdoll_job_run :: proc(job: ^Job, s: usecases.Services) {
	r := &job.ragdoll
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Ragdoll_Open:
		r.session, job.error = usecases.ragdoll_open(s, job.path, engine.path, r.reference, images = true)
		r.session.surfaces = usecases.ragdoll_surfaces(s, {job.path, r.output}, engine.path)
		job.ok = job.error == ""
	case .Ragdoll_Write:
		session := &job.reads[0].ragdoll.session
		if r.full {
			made: usecases.Body_Result
			made, job.error = usecases.body_make(s, session.source.path, r.body, engine.path)
			r.result = {model_file = made.model_file, files = made.files, notes = made.notes, written = made.written}
			r.limbs = len(made.limbs)
		} else {
			r.result, job.error = usecases.ragdoll_write(s, session^, r.ragdoll, r.request, engine.path)
		}
		job.ok = job.error == ""
	}
}

@(private = "file")
ragdoll_engine_path :: proc() -> string {
	engine, ok := app.engine.?
	return ok ? strings.clone(engine.path, ui.ctx.allocator) : ""
}

@(private = "file")
ragdoll_poll :: proc() {
	s := &app.ragdoll
	// A model read before the install was found (or with another) is read
	// again with it: its s&box paths and the Human's limits come from it.
	if s.path != "" && s.opening == nil && s.writing == nil {
		if engine, ok := app.engine.?; ok && engine.path != s.engine_for {
			ragdoll_read(s.path, again = true)
		}
	}
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			again := job_again(s.opening, s.opened)
			s.view_of = nil
			if old := ragdoll_session(); again && s.wrote && old != nil && len(old.source.skeleton.bones) == len(s.opening.ragdoll.session.source.skeleton.bones) {
				// The changes go by the hitboxes the model was opened with:
				// written since, it has them in it already.
				session := &s.opening.ragdoll.session
				session.own_hitboxes = clone_hitboxes(old.own_hitboxes, job_allocator(s.opening))
				session.own_surfaces = clone_slice(old.own_surfaces, job_allocator(s.opening))
				for &own in session.own_surfaces {
					own = {job_text(s.opening, own.bone), job_text(s.opening, own.surface)}
				}
			}
			had := again && ragdoll_session() != nil && len(ragdoll_session().own_hitboxes) > 0
			job_drop(&s.opened)
			s.opened, s.opening = s.opening, nil
			if again && !had && len(s.changes) == 0 && len(s.opened.ragdoll.session.own_hitboxes) > 0 && !s.wrote {
				// They come from the install, which was not found at first.
				s.own = true
			}
			s.ragdoll, s.fitted = {}, false
			s.stale = true
			job_drop(&s.written)
			project_fill(&s.output, &s.filled, ragdoll_default_output(s.path), anew = s.output_for != s.path)
			s.output_for = s.path
			if !again {
				ragdoll_forget()
				s.wrote = false
				field_set(&s.bodies.filter, "")
				field_set(&s.boxes.filter, "")
				s.surface = ""
				s.own = len(s.opened.ragdoll.session.own_hitboxes) > 0
				if !s.hitboxes {
					s.hitboxes = s.own
				}
				s.output_mode = s.opened.ragdoll.session.source.kind == .VMDL ? .Into_Model : .New_Model
				s.step = ragdoll_step_now()
			}
			s.step.own = s.own
			project_model_opened(s.path, bones = true)
		} else {
			project_model_failed(s.path)
			s.fit_error = strings.clone(s.opening.error, ui.ctx.allocator)
			if s.opened != nil {
				s.path = strings.clone(s.opened.path, ui.ctx.allocator)
				s.reference = s.opened.ragdoll.reference
			}
			job_drop(&s.opening)
		}
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.written)
		s.written, s.writing = s.writing, nil
		if s.written.ok {
			s.wrote ||= s.written.ragdoll.request.to == ""
			project_model_wrote(s.written.ragdoll.result.model_file, bones = true)
		}
	}
	ragdoll_follow()
	session := ragdoll_session()
	if session == nil {
		return
	}
	if s.view_of != s.opened {
		view_build(&s.view, &session.source)
		rig := domain.analyze(session.source.skeleton, context.temp_allocator)
		view_frame(&s.view, &session.source, {up = rig.up, forward = rig.forward, left = rig.left})
		s.view_of = s.opened
		s.posed_at = math.INF_F32
	}
	if s.stale {
		ragdoll_refit()
	} else if s.changed {
		ragdoll_change()
	}
	if s.posed_at != s.pose {
		ragdoll_view_pose()
		s.posed_at = s.pose
	}
}

// A new model's default path, named after the file. One of an s&box model
// pulls that in, so it stays in its project.
@(private = "file")
ragdoll_default_output :: proc(path: string) -> string {
	name := fmt.tprintf("%s_ragdoll", strings.to_lower(filepath.stem(path), context.temp_allocator))
	return project_output(path, name, ".vmdl", beside = ragdoll_session().source.kind == .VMDL)
}

// Another project was opened in Toolgun.
@(private = "file")
ragdoll_follow :: proc() {
	s := &app.ragdoll
	if ragdoll_busy() || !project_model_ready() {
		return
	}
	if _, changed := project_follow(&s.seen); !changed {
		return
	}
	if ragdoll_session() != nil {
		project_fill(&s.output, &s.filled, ragdoll_default_output(s.path))
	} else if model := project_model(RAGDOLL_READS[:], bones = true); model != "" {
		ragdoll_open_file(model)
	}
}

// The fit's options as the fields give them, and what is wrong with a field.
@(private = "file")
ragdoll_options :: proc() -> (options: domain.Ragdoll_Options, problem: string) {
	s := &app.ragdoll
	options.mode = s.mode
	options.capsules_only = s.capsules
	options.no_hitboxes = !s.hitboxes
	options.own_hitboxes = s.own && ragdoll_session() != nil && len(ragdoll_session().own_hitboxes) > 0
	options.surface = s.surface
	if text := strings.trim_space(field_text(&s.density)); text != "" {
		v, ok := strconv.parse_f32(text)
		if !ok || !(v >= 1 && v <= 20000) {
			return options, fmt.tprintf("Density %s is not a number from 1 to 20000.", text)
		}
		options.density = v
	}
	if text := strings.trim_space(field_text(&s.mass)); text != "" {
		v, ok := strconv.parse_f32(text)
		if !ok || !(v >= 0.01 && v <= 100000) {
			return options, fmt.tprintf("Total mass %s is not a number from 0.01 to 100000.", text)
		}
		options.total_mass = v
	}
	if text := strings.trim_space(field_text(&s.percentile)); text != "" {
		v, ok := strconv.parse_f32(text)
		if !ok || !(v >= 50 && v <= 100) {
			return options, fmt.tprintf("Skin taken in %s is not a number from 50 to 100.", text)
		}
		options.percentile = v / 100
	}
	return
}

// Fits the ragdoll again with the options and edits as they stand.
ragdoll_refit :: proc() {
	s := &app.ragdoll
	s.stale = false
	session := ragdoll_session()
	if session == nil {
		return
	}
	options, problem := ragdoll_options()
	if problem != "" {
		return
	}
	s.ragdoll, s.fitted = {}, false
	virtual.arena_free_all(&s.base_arena)
	start := time.tick_now()
	error: string
	s.base, error = usecases.ragdoll_fit_bodies(session^, options, virtual.arena_allocator(&s.base_arena))
	s.fit_ms = time.duration_milliseconds(time.tick_since(start))
	s.posed_at = math.INF_F32
	windows[.Ragdoll].again = true
	if error != "" {
		s.fit_error = error
		return
	}
	ragdoll_change()
}

// Puts what was changed by hand on the ragdoll as fitted.
@(private = "file")
ragdoll_change :: proc() {
	s := &app.ragdoll
	s.changed = false
	session := ragdoll_session()
	options, problem := ragdoll_options()
	if session == nil || problem != "" || len(s.base.bodies) == 0 {
		return
	}
	virtual.arena_free_all(&s.arena)
	ragdoll, error := usecases.ragdoll_apply(session^, s.base, options, s.edits[:], s.changes[:], virtual.arena_allocator(&s.arena))
	s.fitted = error == ""
	s.fit_error = error
	s.ragdoll = ragdoll
	if s.selected >= len(ragdoll.bodies) {
		s.selected = -1
	}
	// The joints' limits bend the test pose.
	if s.pose != 0 {
		s.posed_at = math.INF_F32
	}
	windows[.Ragdoll].again = true
}

// What the ragdoll is fitted with; the numbers as they are typed.
Ragdoll_Fit :: struct {
	mode:                     domain.Ragdoll_Mode,
	capsules, hitboxes, own:  bool,
	surface:                  string,
	density, mass, percentile: string,
}

// That, and the bodies and hitboxes changed by hand, at one time.
Ragdoll_Step :: struct {
	using fit: Ragdoll_Fit,
	edits:   []usecases.Ragdoll_Body_Edit,
	changes: []usecases.Ragdoll_Hitbox_Change,
}

@(private = "file")
ragdoll_step_drop :: proc(step: ^Ragdoll_Step) {
	delete(step.edits, ui.ctx.allocator)
	delete(step.changes, ui.ctx.allocator)
	for text in ([3]string{step.density, step.mass, step.percentile}) {
		delete(text, ui.ctx.allocator)
	}
	step^ = {}
}

// In the fields' memory.
@(private = "file")
ragdoll_fit_now :: proc() -> Ragdoll_Fit {
	s := &app.ragdoll
	return {s.mode, s.capsules, s.hitboxes, s.own, s.surface, field_text(&s.density), field_text(&s.mass), field_text(&s.percentile)}
}

@(private = "file")
ragdoll_step_now :: proc() -> (step: Ragdoll_Step) {
	s := &app.ragdoll
	step = {fit = ragdoll_fit_now(), edits = slice.clone(s.edits[:], ui.ctx.allocator), changes = slice.clone(s.changes[:], ui.ctx.allocator)}
	for text in ([3]^string{&step.density, &step.mass, &step.percentile}) {
		text^ = strings.clone(text^, ui.ctx.allocator)
	}
	return
}

// Once a drag or a change is over, what was before it can be had back.
@(private = "file")
ragdoll_step_keep :: proc() {
	s := &app.ragdoll
	if ui.down || ui.scrubbing != 0 || ragdoll_session() == nil || ragdoll_fit_now() == s.step.fit && slice.equal(s.edits[:], s.step.edits) && slice.equal(s.changes[:], s.step.changes) {
		return
	}
	append(&s.undo, s.step)
	for &step in s.redo {
		ragdoll_step_drop(&step)
	}
	clear(&s.redo)
	s.step = ragdoll_step_now()
}

@(private = "file")
ragdoll_back :: proc(from, to: ^[dynamic]Ragdoll_Step) {
	s := &app.ragdoll
	if len(from) == 0 {
		return
	}
	append(to, s.step)
	s.step = pop(from)
	clear(&s.edits)
	clear(&s.changes)
	append(&s.edits, ..s.step.edits)
	append(&s.changes, ..s.step.changes)
	s.tags_of = ""
	field_set(&s.mass_bone, "")
	if fit := s.step.fit; fit != ragdoll_fit_now() {
		if fit.mode != s.mode {
			// The chosen one is by its number, and the other fit has others.
			s.selected = -1
		}
		s.mode, s.capsules, s.hitboxes, s.own, s.surface = fit.mode, fit.capsules, fit.hitboxes, fit.own, fit.surface
		field_set(&s.density, fit.density)
		field_set(&s.mass, fit.mass)
		field_set(&s.percentile, fit.percentile)
		s.stale = true
	}
	s.changed = true
	windows[.Ragdoll].again = true
}

// Another model: everything changed by hand is let go, and the steps to it.
@(private = "file")
ragdoll_forget :: proc() {
	s := &app.ragdoll
	for list in ([2]^[dynamic]Ragdoll_Step{&s.undo, &s.redo}) {
		for &step in list {
			ragdoll_step_drop(&step)
		}
		clear(list)
	}
	ragdoll_step_drop(&s.step)
	ragdoll_edits_clear()
}

// As fitted, without changes by hand. Undo brings them back.
@(private = "file")
ragdoll_edits_clear :: proc() {
	s := &app.ragdoll
	clear(&s.edits)
	clear(&s.changes)
	field_set(&s.mass_bone, "")
	s.selected = -1
	s.hitbox, s.tags_of = "", ""
	s.grab = {}
}

// The selected hitbox's index, -1 for none.
ragdoll_hitbox :: proc() -> int {
	s := &app.ragdoll
	if s.hitbox == "" {
		return -1
	}
	for h, i in s.ragdoll.hitboxes {
		if h.key == s.hitbox {
			return i
		}
	}
	return -1
}

ragdoll_select_hitbox :: proc(index: int) {
	s := &app.ragdoll
	s.hitbox = index >= 0 ? strings.clone(s.ragdoll.hitboxes[index].key, ui.ctx.allocator) : ""
}

// What was changed of a hitbox.
ragdoll_hitbox_edit :: proc(key: string) -> domain.Ragdoll_Hitbox_Edit {
	for c in app.ragdoll.changes {
		if c.hitbox == key {
			return c.edit
		}
	}
	return {}
}

// Sets what is changed of a hitbox, and of the one on the other side.
ragdoll_hitbox_set :: proc(h: domain.Ragdoll_Hitbox, e: domain.Ragdoll_Hitbox_Edit) {
	set :: proc(key: string, e: domain.Ragdoll_Hitbox_Edit) {
		s := &app.ragdoll
		for &c, i in s.changes {
			if c.hitbox != key {
				continue
			}
			c.edit = e
			if c.add_on != "" && e.removed || c.add_on == "" && !domain.ragdoll_hitbox_edited(e) {
				ordered_remove(&s.changes, i)
			}
			return
		}
		if domain.ragdoll_hitbox_edited(e) {
			append(&s.changes, usecases.Ragdoll_Hitbox_Change{hitbox = strings.clone(key, ui.ctx.allocator), edit = e})
		}
	}
	s := &app.ragdoll
	set(h.key, e)
	if s.mirror && h.twin != "" {
		set(h.twin, domain.ragdoll_mirror_edit(e, h.twin_turned, ragdoll_hitbox_edit(h.twin)))
	}
	s.changed = true
	windows[.Ragdoll].again = true
}

// What is changed of a body.
ragdoll_body_edit :: proc(bone: string) -> domain.Ragdoll_Edit {
	for e in app.ragdoll.edits {
		if e.bone == bone {
			return e.edit
		}
	}
	return {}
}

ragdoll_body_set :: proc(bone: string, edit: domain.Ragdoll_Edit) {
	s := &app.ragdoll
	for &e, i in s.edits {
		if e.bone == bone {
			e.edit = edit
			if edit == {} {
				ordered_remove(&s.edits, i)
			}
			return
		}
	}
	if edit != {} {
		append(&s.edits, usecases.Ragdoll_Body_Edit{bone = strings.clone(bone, ui.ctx.allocator), edit = edit})
	}
}

// What another model would lose, for the project's list: the bodies and
// hitboxes changed by hand.
ragdoll_list_changes :: proc() -> string {
	s := &app.ragdoll
	return presenters.ragdoll_command({edits = s.edits[:], hitboxes = true, changes = s.changes[:], surface = s.surface})
}

ragdoll_list_jobs :: proc() -> domain.Hand_Edits_At {
	return model_list_at(app.ragdoll.opened, app.ragdoll.writing, app.ragdoll.written)
}

@(private = "file")
ragdoll_blocked :: proc() -> string {
	s := &app.ragdoll
	session := ragdoll_session()
	switch {
	case s.opening != nil:
		return "Reading the model…"
	case session == nil:
		return "Open a model with bones first."
	}
	if _, problem := ragdoll_options(); problem != "" {
		return problem
	}
	if s.stale || s.changed {
		return "Fitting the ragdoll…"
	}
	if !s.fitted {
		return s.fit_error != "" ? s.fit_error : "No ragdoll fitted."
	}
	if s.output_mode == .New_Model || session.source.kind != .VMDL {
		out := strings.trim_space(field_text(&s.output))
		if out == "" {
			return "Name the new .vmdl."
		}
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			return "The new model must be a .vmdl."
		}
	}
	return ""
}

// full writes the whole body with the same settings.
ragdoll_write_start :: proc(full := false) {
	s := &app.ragdoll
	if s.writing != nil || ragdoll_blocked() != "" {
		return
	}
	if usecases.ragdoll_read_swayed(app.services, ragdoll_session(), job_allocator(s.opened)) {
		ragdoll_refit()
		if ragdoll_blocked() != "" {
			return
		}
	}
	job := job_new(.Ragdoll_Write)
	allocator := job_allocator(job)
	job.engine = app.engine
	r := s.ragdoll
	r.bodies = clone_slice(r.bodies, allocator)
	r.joints = clone_slice(r.joints, allocator)
	r.hitboxes = clone_hitboxes(r.hitboxes, allocator)
	// Surfaces and hitbox names, unlike bone names, live in the window's memory.
	for &b in r.bodies {
		b.surface = job_text(job, b.surface)
	}
	r.notes = nil
	job.ragdoll.ragdoll = r
	if s.output_mode == .New_Model || ragdoll_session().source.kind != .VMDL {
		job.ragdoll.request.to = job_text(job, strings.trim_space(field_text(&s.output)))
	}
	if full {
		options, _ := ragdoll_options()
		options.surface = job_text(job, options.surface)
		edits := clone_slice(s.edits[:], allocator)
		for &e in edits {
			e.bone, e.edit.surface = job_text(job, e.bone), job_text(job, e.edit.surface)
		}
		changes := clone_slice(s.changes[:], allocator)
		for &c in changes {
			c.hitbox, c.add_on = job_text(job, c.hitbox), job_text(job, c.add_on)
			c.edit.surface = job_text(job, c.edit.surface)
			if tags, has := c.edit.tags.?; has {
				c.edit.tags = job_text(job, tags)
			}
		}
		job.ragdoll.full = true
		job.ragdoll.body = {to = job.ragdoll.request.to, ragdoll = options, reference = s.reference, edits = edits, hitboxes = changes}
	}
	s.writing = job_go_reading(job, s.opened)
	windows[.Ragdoll].again = true
}

@(private = "file")
clone_slice :: proc(a: []$T, allocator := context.allocator) -> []T {
	out := make([]T, len(a), allocator)
	copy(out, a)
	return out
}

@(private = "file")
clone_hitboxes :: proc(a: []domain.Ragdoll_Hitbox, allocator := context.allocator) -> []domain.Ragdoll_Hitbox {
	out := clone_slice(a, allocator)
	for &h in out {
		for text in ([?]^string{&h.name, &h.key, &h.tags, &h.surface, &h.set, &h.twin}) {
			text^ = strings.clone(text^, allocator)
		}
	}
	return out
}

@(private = "file")
ragdoll_command :: proc() -> string {
	s := &app.ragdoll
	session := ragdoll_session()
	to := ""
	if s.output_mode == .New_Model || session != nil && session.source.kind != .VMDL {
		to = strings.trim_space(field_text(&s.output))
	}
	density := strings.trim_space(field_text(&s.density))
	if density == RAGDOLL_DENSITY_TEXT {
		density = ""
	}
	percentile := strings.trim_space(field_text(&s.percentile))
	if percentile == "70" {
		percentile = ""
	} else if v, ok := strconv.parse_f32(percentile); ok {
		percentile = fmt.tprintf("%g", v / 100)
	}
	return presenters.ragdoll_command({
		model      = s.path,
		to         = to,
		mode       = s.mode,
		reference  = s.reference,
		density    = density,
		mass       = strings.trim_space(field_text(&s.mass)),
		percentile = percentile,
		capsules   = s.capsules,
		hitboxes   = s.hitboxes,
		own        = s.own,
		surface    = s.surface,
		edits      = s.edits[:],
		changes    = s.changes[:],
	})
}

// ---- the window -------------------------------------------------------------------------------

ragdoll_frame :: proc() {
	ragdoll_poll()
	ragdoll_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		ragdoll_open_file(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	s := &app.ragdoll
	switch {
	case act(.Open):
		dialog_open_file(.Ragdoll_Model)
	case act(.Copy_Command):
		copy_text(ragdoll_command())
	case act(.Main):
		ragdoll_write_start()
	case act(.Undo):
		ragdoll_back(&s.undo, &s.redo)
	case act(.Redo):
		ragdoll_back(&s.redo, &s.undo)
	}
	ragdoll_step_keep()
	t := ui.theme
	if clay.UI(clay.ID("ragdoll-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		ragdoll_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			docked := s.fitted && work_docks()
			if row, shown := model_list_dock(.Ragdoll, s.path, s.opened == nil && s.opening == nil); shown {
				docked = false
				if row != nil {
					ragdoll_open_file(row.path)
				}
			}
			if docked {
				work_tree_toggle()
				if !ui.hide_tree {
					if clay.UI(clay.ID("ragdoll-tree"))(list_panel(false)) {
						ragdoll_bodies_panel()
					}
				}
			}
			ragdoll_main()
			ragdoll_side(docked)
		}
	}
}

@(private = "file")
ragdoll_header :: proc() {
	s := &app.ragdoll
	if workbar() {
		open_button("ragdoll-open", .Ragdoll_Model, .Ragdoll)
		work_file(s.path)
		undo, redo := undo_buttons(len(s.undo) > 0, len(s.redo) > 0)
		if undo {
			ragdoll_back(&s.undo, &s.redo)
		} else if redo {
			ragdoll_back(&s.redo, &s.undo)
		}
	}
	_, problem := ragdoll_options()
	switch {
	case problem != "":
		work_status(problem, .Error)
	case s.writing != nil:
		work_status("Saving…")
	case s.fitted && s.fit_error != "":
		// Of a file that did not open: the ragdoll shown is another's.
		work_status(s.fit_error, .Error)
		line_passes(&s.fit_error)
	case:
		work_status(ragdoll_blocked(), s.fit_error != "" ? .Error : .None)
	}
	work_command(ragdoll_command())
}

@(private = "file")
ragdoll_main :: proc() {
	s := &app.ragdoll
	t := ui.theme
	if clay.UI(clay.ID("ragdoll-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.viewport}) {
		if s.opened == nil && s.opening == nil {
			if row, shown := model_list_main(.Ragdoll, s.path, true); !shown {
				empty_view("ragdoll-drop", "Drop a model with bones", "VMDL, FBX, glTF, GLB, VRM or DMX", .Ragdoll_Model)
			} else if row != nil {
				ragdoll_open_file(row.path)
			}
			return
		}
		if row, shown := model_list_main(.Ragdoll, s.path, false); shown {
			if row != nil {
				ragdoll_open_file(row.path)
			}
			return
		}
		if clay.UI()(view_strip()) {
			angle := int(s.camera.angle)
			if segmented("ragdoll-angle", PREVIEW_ANGLES[:], &angle) {
				s.camera.angle = View_Angle(angle)
			}
			RAGDOLL_LAYERS := [Ragdoll_Show]Maybe(Act){.Mesh = .See_Mesh, .Shapes = .See_Shapes, .Joints = .See_Bones, .Hitboxes = nil}
			menu := view_menu()
			for name, show in RAGDOLL_SHOW_NAMES {
				key, has_key := RAGDOLL_LAYERS[show].?
				asked := has_key && act(key)
				if menu || asked {
					on := show in s.show
					if asked {
						on = !on
					} else if has_key ? !layer_check("ragdoll-show", name, key, &on, index = u32(show)) : !check("ragdoll-show", name, &on, index = u32(show)) {
						continue
					}
					if on {
						s.show += {show}
						// Shapes and hitboxes take turns, and the list goes along.
						if show == .Shapes {
							ragdoll_show_list(.Bodies)
						} else if show == .Hitboxes {
							ragdoll_show_list(.Hitboxes)
						}
					} else {
						s.show -= {show}
					}
				}
			}
			if view_reset_asked() {
				keep := s.camera
				s.camera = CAMERA_DEFAULT
				s.camera.show_mesh, s.camera.show_bones = keep.show_mesh, keep.show_bones
			}
		}
		canvas := clay.ID("ragdoll-canvas")
		ragdoll_preview_input(canvas)
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Ragdoll_Draw{}
		if clay.UI(clay.ID("ragdoll-viewport"))({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				ragdoll_overlay()
			}
		}
		// The test pose: every joint bent to a share of its limits. It rests in
		// the middle.
		if clay.UI()(view_strip(true)) {
			label("Test pose", t.text, SIZE_SMALL, wrap = .None)
			if v, changed := slider("ragdoll-pose", (s.pose + 1) / 2); changed {
				s.pose = math.round((v * 2 - 1) * 20) / 20
			}
			if clay.UI()({layout = {sizing = {fixed(40), fit()}, childAlignment = {x = .Right}}}) {
				label(fmt.tprintf("%.0f%%", s.pose * 100), t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if button("ragdoll-pose-rest", "Rest", enabled = s.pose != 0) {
				s.pose = 0
			}
		}
	}
}

// Bodies with their shapes, or hitboxes, in the list and the view.
ragdoll_show_list :: proc(list: Ragdoll_List) {
	s := &app.ragdoll
	s.list = list
	s.show -= {.Shapes, .Hitboxes}
	s.show += {list == .Bodies ? .Shapes : .Hitboxes}
	s.reveal = true
}

// What shows over the preview: reading, a failure, or the body under the pointer.
@(private = "file")
ragdoll_overlay :: proc() {
	s := &app.ragdoll
	t := ui.theme
	text := ""
	switch {
	case s.opening != nil:
		text = fmt.tprintf("Reading %s…", filepath.base(s.path))
	case ragdoll_session() == nil:
		text = "Open a model with bones to see its ragdoll."
	}
	if text != "" {
		if clay.UI()({layout = {sizing = {fit(), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
			muted(text)
		}
		return
	}
	info := ""
	if at := ragdoll_hitbox(); s.list == .Hitboxes && at >= 0 {
		h := s.ragdoll.hitboxes[at]
		info = fmt.tprintf("%s · %s · %s", h.key, h.surface, h.tags != "" ? h.tags : "no tags")
	} else if s.list == .Bodies && s.selected >= 0 && s.selected < len(s.ragdoll.bodies) {
		b := s.ragdoll.bodies[s.selected]
		info = fmt.tprintf("%s · %s · %s · %s", b.name, presenters.ragdoll_shape_name(b.shape), presenters.ragdoll_size_text(b, s.ragdoll.unit_meters), b.surface)
	}
	if info != "" {
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
			floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}},
			backgroundColor = t.viewport,
		}) {
			label(elide(info, .Regular, pxu(SIZE_SMALL), max(px(96), element_width(clay.ID("ragdoll-canvas")) - px(88))), t.text, SIZE_SMALL, .Regular, .None)
		}
	}
}

// Orbit by dragging, zoom with the wheel, click a shape to select it; the
// selected hitbox moves by its handles.
@(private = "file")
ragdoll_preview_input :: proc(canvas: clay.ElementId) {
	s := &app.ragdoll
	over := hovered(canvas)
	if data := clay.GetElementData(canvas); data.found && ragdoll_drag(data.boundingBox, over) {
		return
	}
	camera_input(&s.camera, over)
	if ui.released && s.camera.dragging {
		if !s.camera.moved {
			if data := clay.GetElementData(canvas); data.found {
				picked := ragdoll_pick(data.boundingBox)
				if .Hitboxes in s.show {
					ragdoll_select_hitbox(picked)
				} else {
					s.selected = picked
				}
				if picked >= 0 {
					s.reveal = true
					s.closed.body = false
					field_set(&s.bodies.filter, "")
				field_set(&s.boxes.filter, "")
				}
			}
		}
		s.camera.dragging, s.camera.moved = false, false
	}
}

// What the last save did, or why it failed.
@(private = "file")
ragdoll_result :: proc() {
	s := &app.ragdoll
	job := s.written
	if job == nil {
		return
	}
	text, file := job.error, ""
	notes: []string
	if job.ok {
		result := job.ragdoll.result
		file, notes = result.model_file, result.notes
		if job.ragdoll.full {
			text = fmt.tprintf("Saved %s with %s", filepath.base(file), presenters.plural(job.ragdoll.limbs, "limb", "limbs"))
		} else {
			text = fmt.tprintf("Saved the ragdoll in %s", filepath.base(file))
		}
	}
	if result_notice("ragdoll-result", job.ok, text, file, notes, {.Sway, .Gibs, .Anim_Check}, &job.saved) {
		job_drop(&s.written)
	}
}

@(private = "file")
ragdoll_side :: proc(docked: bool) {
	s := &app.ragdoll
	session := ragdoll_session()
	if session == nil {
		return
	}
	if side_panel("ragdoll-side") {
		if side_page("ragdoll-page", "Bodies and hitboxes", s.fitted && !docked) {
			ragdoll_bodies_panel()
		} else if side_scroll("ragdoll-settings") {
			if s.fitted && !docked {
				bodies := s.ragdoll.bodies
				chosen := s.list == .Bodies && s.selected >= 0 && s.selected < len(bodies)
				if step := side_page_row("ragdoll-page", "Bodies", chosen ? fmt.tprintf("%s (%d of %d)", bodies[s.selected].name, s.selected + 1, len(bodies)) : fmt.tprint(len(bodies))); step != 0 && len(bodies) > 0 {
					s.list = .Bodies
					s.selected = clamp(s.selected + step, 0, len(bodies) - 1)
				}
			}
			if at := ragdoll_hitbox(); s.fitted && s.list == .Hitboxes && at >= 0 {
				if disclosure("ragdoll-hitbox-section", s.ragdoll.hitboxes[at].key, &s.closed.body, remember = false) {
					ragdoll_hitbox_editor(s.ragdoll.hitboxes[at])
				}
			}
			if s.fitted && s.list == .Bodies && s.selected >= 0 && s.selected < len(s.ragdoll.bodies) {
				if disclosure("ragdoll-body-section", s.ragdoll.bodies[s.selected].name, &s.closed.body, remember = false) {
					ragdoll_body_editor(s.selected)
				}
			}
			if disclosure("ragdoll-fit-section", "Ragdoll", &s.closed.fit) {
				ragdoll_fit_panel()
			}
			if disclosure("ragdoll-fine-section", "Fine-tune", &s.closed.fine) {
				ragdoll_fine_panel()
			}
			if disclosure("ragdoll-model-section", "Model", &s.closed.model) {
				ragdoll_model_panel()
			}
		}
		if side_foot() {
			ragdoll_result()
			vmdl := session.source.kind == .VMDL
			mode := int(s.output_mode)
			if save_place("ragdoll-output", &s.output, .Ragdoll_Output, vmdl ? &mode : nil) {
				s.output_mode = Ragdoll_Output_Mode(mode)
			}
			foot_state(busy = s.writing != nil || s.stale || s.changed)
			if main_button("ragdoll-write", "Save ragdoll", enabled = ragdoll_blocked() == "" && s.writing == nil) {
				ragdoll_write_start(full = s.limbs)
			}
		}
	}
}

@(private = "file")
ragdoll_model_panel :: proc() {
	s := &app.ragdoll
	session := ragdoll_session()
	rows := make([dynamic][]string, context.temp_allocator)
	line :: proc(rows: ^[dynamic][]string, name, value: string) {
		pair := make([]string, 2, context.temp_allocator)
		pair[0], pair[1] = name, value
		append(rows, pair)
	}
	line(&rows, "Bones", fmt.tprintf("%d", len(session.source.skeleton.bones)))
	line(&rows, "Limits from", session.reference.source != "" ? filepath.base(session.reference.source) : "Human (built in)")
	if s.fitted {
		line(&rows, "Fit", presenters.ragdoll_mode_text(s.ragdoll, session.preset))
		line(&rows, "Weight", fmt.tprintf("%.1f kg", s.ragdoll.total_mass))
		line(&rows, "Covers", fmt.tprintf("%.0f%% of the skin", s.ragdoll.coverage * 100))
	}
	key_values(rows[:])
	for n in session.notes {
		muted(n, SIZE_SMALL)
	}
	if s.fitted {
		for n in s.ragdoll.notes {
			muted(n, SIZE_SMALL)
		}
	}
}

@(private = "file")
RAGDOLL_MODES := [?]string{"Auto", "Person", "Other"}
@(private = "file")
RAGDOLL_REFERENCES := [?]string{"Human", "Citizen"}

@(private = "file")
ragdoll_fit_panel :: proc() {
	s := &app.ragdoll
	session := ragdoll_session()
	label("Made for", ui.theme.text, SIZE_SMALL, wrap = .None)
	{
		mode := int(s.mode)
		modes := RAGDOLL_MODES
		if s.fitted && s.mode == .Auto {
			modes[0] = s.ragdoll.humanoid ? "Auto: person" : "Auto: other"
		}
		if choices("ragdoll-mode", modes[:], &mode, 3) {
			s.mode = domain.Ragdoll_Mode(mode)
			// Chain and role fits do not have the same bodies.
			ragdoll_edits_clear()
			s.stale = true
		}
		tip("A person gets a body for each part. Any other animal or thing gets one for each bone with skin.")
	}
	first := len(session.own_surfaces) + len(session.own_hitboxes) > 0 ? "As in the model" : "flesh"
	if surface, picked := ragdoll_surface("ragdoll-surface", s.surface, first); picked {
		s.surface = surface
		s.changed = true
	}
	tip("The sounds and effects of hits. Not the weight.")
	if check("ragdoll-hitboxes", "Hitboxes", &s.hitboxes, hint = "So shots and blows find the head, chest, arms and legs.") {
		s.stale = true
	}
	if s.hitboxes && len(session.own_hitboxes) > 0 {
		if property_row("From") {
			from := s.own ? 0 : 1
			if choices("ragdoll-hitboxes-from", {"The model", "New ones"}, &from) {
				s.own = from == 0
				clear(&s.changes)
				s.hitbox, s.tags_of = "", ""
				s.stale = true
			}
			tip("The model's own keep your changes. New ones are tagged as the s&box Human's.")
		}
	}
	_ = check("ragdoll-full-body", "Limbs that come off", &s.limbs, hint = "Adds joints for each limb, the pieces that come off and a list of the limbs.")
}

// What a good default makes few people change.
@(private = "file")
ragdoll_fine_panel :: proc() {
	s := &app.ragdoll
	if property_row("Joint limits") {
		reference := int(s.reference)
		if choices("ragdoll-reference", RAGDOLL_REFERENCES[:], &reference) {
			s.reference = usecases.Ragdoll_Reference_Choice(reference)
			if s.path != "" {
				ragdoll_read(s.path, again = true)
			}
		}
		tip("How far each joint bends is taken from this s&box character.")
	}
	if property_row("Weight (kg)") {
		if field("ragdoll-mass", &s.mass, "By density") {
			s.stale = true
		}
	}
	if strings.trim_space(field_text(&s.mass)) == "" {
		if mesh_number("ragdoll-density", "Density (kg/m³)", &s.density, domain.RAGDOLL_DENSITY, 5, 1, 20000) {
			s.stale = true
		}
		tip("The s&box Human has 900.")
	}
	if mesh_number("ragdoll-percentile", "Skin inside (%)", &s.percentile, 70, 1, 50, 100) {
		s.stale = true
	}
	tip("How much of a part's skin its shape holds. Less is thinner.")
	if check("ragdoll-capsules", "Capsules only", &s.capsules) {
		s.stale = true
	}
	if link("ragdoll-defaults", "Back to the defaults", size = SIZE_SMALL) {
		s.mode, s.capsules, s.hitboxes = .Auto, false, true
		ragdoll_edits_clear()
		s.surface = ""
		s.own = len(ragdoll_session().own_hitboxes) > 0
		field_set(&s.density, RAGDOLL_DENSITY_TEXT)
		field_set(&s.mass, "")
		field_set(&s.percentile, "70")
		s.stale = true
	}
}

@(private = "file")
ragdoll_bodies_panel :: proc() {
	s := &app.ragdoll
	r := &s.ragdoll
	about := int(s.list)
	if segmented("ragdoll-list", {"Bodies", "Hitboxes"}, &about) {
		ragdoll_show_list(Ragdoll_List(about))
	}
	if s.list == .Hitboxes {
		ragdoll_hitboxes_panel()
		return
	}
	of := list_of(r.bodies[:], "body", "bodies")
	if v, open := list_open("ragdoll-body", &s.bodies, of, &s.selected); open {
		cut := list_shared_start(&of)
		for i in v.rows {
			if list_entry(&v, i) {
				b := &r.bodies[i]
				list_name(&v, i, b.name[cut:], fmt.tprintf("%.1f kg", b.mass))
			}
		}
		list_shut(&v)
		if list_chosen(&v, &s.selected) {
			s.closed.body = false
		}
	}
}

// The hitboxes by name with their surfaces, those taken out, and a new one's
// bone.
@(private = "file")
ragdoll_hitboxes_panel :: proc() {
	s := &app.ragdoll
	t := ui.theme
	r := &s.ragdoll
	if !s.hitboxes {
		muted("Hitboxes are off. Turn them on at the right.", SIZE_SMALL)
		return
	}
	at := ragdoll_hitbox()
	of := List_Of{count = len(r.hitboxes), version = u64(uintptr(raw_data(r.hitboxes))), name = proc(_: rawptr, i: int) -> string {return app.ragdoll.ragdoll.hitboxes[i].key}, one = "hitbox", many = "hitboxes"}
	if v, open := list_open("ragdoll-hitbox", &s.boxes, of, &at); open {
		cut := list_shared_start(&of)
		for i in v.rows {
			if list_entry(&v, i) {
				h := &r.hitboxes[i]
				list_name(&v, i, h.key[cut:], h.surface)
			}
		}
		list_shut(&v)
		if list_chosen(&v, &at) {
			ragdoll_select_hitbox(at)
			s.closed.body = false
		}
	}
	for c, i in s.changes {
		if !c.edit.removed {
			continue
		}
		if row() {
			label(elide(c.hitbox, .Regular, pxu(SIZE_SMALL), px(136)), t.text_muted, SIZE_SMALL, .Regular, .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("ragdoll-hitbox-restore", "Restore", index = u32(i), size = SIZE_SMALL) {
				s.changes[i].edit.removed = false
				if !domain.ragdoll_hitbox_edited(s.changes[i].edit) {
					ordered_remove(&s.changes, i)
				}
				s.changed = true
				windows[.Ragdoll].again = true
				break
			}
		}
	}
	session := ragdoll_session()
	if session == nil {
		return
	}
	bones := make([]string, len(session.source.skeleton.bones), context.temp_allocator)
	for b, i in session.source.skeleton.bones {
		bones[i] = b.name
	}
	bone := -1
	if suggest_field("ragdoll-hitbox-add", &s.adding, .Own, "Add a hitbox on a bone", bones) {
		for name, i in bones {
			if name == strings.trim_space(field_text(&s.adding)) {
				bone = i
			}
		}
	}
	if bone >= 0 {
		field_set(&s.adding, "")
		key := domain.ragdoll_hitbox_key(r.hitboxes, fmt.tprintf("HB_%s", bones[bone]), ui.ctx.allocator)
		for removed := true; removed; {
			// Nor the name of one taken out, which can come back.
			removed = false
			for c in s.changes {
				if c.hitbox == key {
					key = fmt.aprintf("%s_new", key, allocator = ui.ctx.allocator)
					removed = true
				}
			}
		}
		append(&s.changes, usecases.Ragdoll_Hitbox_Change{hitbox = key, add_on = strings.clone(bones[bone], ui.ctx.allocator)})
		s.hitbox = key
		s.changed, s.reveal, s.closed.body = true, true, false
		field_set(&s.bodies.filter, "")
				field_set(&s.boxes.filter, "")
		windows[.Ragdoll].again = true
	}
}

// The surface of something: the install's and the project's, and first the one
// it has while none is picked ("").
@(private = "file")
ragdoll_surface :: proc(id: string, surface, first: string) -> (picked: string, changed: bool) {
	s := &app.ragdoll
	f := &s.surface_field
	eid := clay.ID(id)
	// One field for them all: it holds what was typed only while it has the keys.
	if s.surface_in != eid.id {
		if ui.focus == eid.id {
			s.surface_in = eid.id
			field_set(f, surface)
			f.anchor = 0
		}
	} else if ui.focus != eid.id && strings.trim_space(field_text(f)) == surface {
		s.surface_in = 0
	}
	resting: Field
	if s.surface_in != eid.id {
		resting.text = make([dynamic]u8, context.temp_allocator)
		append(&resting.text, surface)
		f = &resting
	}
	if property_row("Surface") {
		changed = suggest_field(id, f, .Own, first, ragdoll_session().surfaces)
	}
	if !changed {
		return surface, false
	}
	// Half a name is none yet.
	typed := strings.trim_space(field_text(f))
	if typed != "" && !slice.contains(ragdoll_session().surfaces, typed) {
		return surface, false
	}
	return strings.clone(typed, ui.ctx.allocator), true
}

@(private = "file")
adjust :: proc(id, name: string, value: ^f32, fallback, step, low, high: f32) -> bool {
	shown := value^ > 0 ? value^ : fallback
	if scrub(id, name, &shown, step, low, high) {
		value^ = shown
		return true
	}
	return false
}

@(private = "file")
ragdoll_mirror_row :: proc(other: string) {
	if other == "" {
		return
	}
	_ = check("ragdoll-mirror", "Same on the other side", &app.ragdoll.mirror, hint = fmt.tprintf("Also changes %s", other))
}

// The selected hitbox's surface, tags, size and place.
@(private = "file")
ragdoll_hitbox_editor :: proc(h: domain.Ragdoll_Hitbox) {
	s := &app.ragdoll
	edit := ragdoll_hitbox_edit(h.key)
	if column(SPACE_2) {
		muted(fmt.tprintf("%s · %s", presenters.ragdoll_shape_name(h.shape), presenters.ragdoll_hitbox_size(h, s.ragdoll.unit_meters)), SIZE_SMALL)
		changed := false
		if surface, picked := ragdoll_surface("ragdoll-hitbox-surface", edit.surface, h.surface); picked {
			edit.surface = surface
			changed = true
		}
		if s.tags_of != h.key {
			s.tags_of = strings.clone(h.key, ui.ctx.allocator)
			field_set(&s.tags, h.tags)
		}
		if property_row("Tags") {
			if field("ragdoll-hitbox-tags", &s.tags, "None") {
				// A comma would end them on the command line; s&box takes spaces.
				tags, _ := strings.replace_all(field_text(&s.tags), ",", " ", context.temp_allocator)
				edit.tags = strings.clone(strings.trim_space(tags), ui.ctx.allocator)
				changed = true
			}
			tip("Your game tells a head shot from a leg shot by these.")
		}
		if h.shape != .Sphere {
			changed |= adjust("ragdoll-hitbox-length", "Length ×", &edit.length_scale, 1, 0.01, 0.1, 4)
		}
		changed |= adjust("ragdoll-hitbox-radius", h.shape == .Box ? "Width ×" : "Radius ×", &edit.radius_scale, 1, 0.01, 0.1, 4)
		for name, k in ([3]string{"Forward (cm)", "Left (cm)", "Up (cm)"}) {
			middle := (edit.start[k] + edit.end[k]) / 2
			before := middle
			if scrub("ragdoll-hitbox-move", name, &middle, 0.1, -200, 200, index = u32(k)) {
				edit.start[k] += middle - before
				edit.end[k] += middle - before
				changed = true
			}
		}
		tip("Or drag the dots on it in the view: the middle moves it, the ends stretch it, the one beside it sets its radius.")
		ragdoll_mirror_row(h.twin)
		if row() {
			if link("ragdoll-hitbox-reset", "Reset this hitbox", size = SIZE_SMALL) {
				edit = {}
				s.tags_of = ""
				changed = true
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("ragdoll-hitbox-remove", "Remove", size = SIZE_SMALL) {
				edit.removed = true
				s.hitbox, s.tags_of = "", ""
				changed = true
			}
		}
		if changed {
			ragdoll_hitbox_set(h, edit)
		}
	}
}

// The selected body's sizes, mass, surface and joint limits.
@(private = "file")
ragdoll_body_editor :: proc(i: int) {
	s := &app.ragdoll
	b := s.ragdoll.bodies[i]
	edit := ragdoll_body_edit(b.name)
	joint := -1
	for j, k in s.ragdoll.joints {
		if j.child == i {
			joint = k
		}
	}
	if column(SPACE_2) {
		muted(fmt.tprintf("%s · %s", presenters.ragdoll_shape_name(b.shape), presenters.ragdoll_size_text(b, s.ragdoll.unit_meters)), SIZE_SMALL)
		changed := false
		if surface, picked := ragdoll_surface("ragdoll-body-surface", edit.surface, b.surface); picked {
			edit.surface = surface
			changed = true
		}
		changed |= adjust("ragdoll-radius", "Radius ×", &edit.radius_scale, 1, 0.01, 0.5, 1.5)
		changed |= adjust("ragdoll-length", "Length ×", &edit.length_scale, 1, 0.01, 0.5, 1.5)
		if joint >= 0 {
			j := s.ragdoll.joints[joint]
			switch j.kind {
			case .Cone:
				changed |= adjust("ragdoll-swing", "Swing (°)", &edit.swing, j.swing, 1, 1, 120)
				changed |= adjust("ragdoll-twist", "Twist (°)", &edit.twist, j.twist_max, 1, 1, 120)
			case .Hinge:
				changed |= adjust("ragdoll-flex", "Bends (°)", &edit.flex_max, j.max_angle + j.rest_bend, 1, 1, 175)
			}
		} else {
			muted("The first body. It hangs on no other, so it has no joint.", SIZE_SMALL)
		}
		if field_text(&s.mass_bone) != b.name {
			field_set(&s.mass_bone, b.name)
			field_set(&s.body_mass, edit.mass > 0 ? fmt.tprintf("%g", edit.mass) : "")
		}
		if property_row("Weight (kg)") {
			if field("ragdoll-body-mass", &s.body_mass, fmt.tprintf("%.1f", b.mass)) {
				v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.body_mass)))
				edit.mass = ok && v > 0 ? v : 0
				changed = true
			}
		}
		twin := b.twin >= 0 ? s.ragdoll.bodies[b.twin].name : ""
		ragdoll_mirror_row(twin)
		if link("ragdoll-body-reset", "Reset this body", size = SIZE_SMALL) {
			edit = {}
			field_set(&s.mass_bone, "")
			changed = true
		}
		if changed {
			ragdoll_body_set(b.name, edit)
			if s.mirror && twin != "" {
				ragdoll_body_set(twin, edit)
			}
			s.changed = true
		}
	}
}

