package main

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

import sdl "vendor:sdl3"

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
	choice_list: Choice_Menu,
	choice_open: u32,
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
	filter:      Field,
	reveal:      bool,
	mass_bone:   Field,
	body_mass:   Field,
	closed:      struct {
		model, fit, bodies, body, output: bool,
	},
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
	if !window_open(.Ragdoll, "toolgun · Ragdoll and hitboxes", size, {720, 480}) {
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
				field_set(&s.filter, "")
				s.surface = ""
				s.own = len(s.opened.ragdoll.session.own_hitboxes) > 0
				if !s.hitboxes {
					s.hitboxes = s.own
				}
				s.output_mode = s.opened.ragdoll.session.source.kind == .VMDL ? .Into_Model : .New_Model
			}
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

// Everything changed by hand is let go.
@(private = "file")
ragdoll_forget :: proc() {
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

// The edit of a body, made when it has none.
ragdoll_edit_for :: proc(bone: string) -> ^domain.Ragdoll_Edit {
	s := &app.ragdoll
	for &e in s.edits {
		if e.bone == bone {
			return &e.edit
		}
	}
	append(&s.edits, usecases.Ragdoll_Body_Edit{bone = strings.clone(bone, ui.ctx.allocator)})
	return &s.edits[len(s.edits) - 1].edit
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
		return "Open a rigged model first."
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

// Mesh outliners scroll their lists independently of the filter. The
// inspector scrolls all its sections together.
mesh_dock :: proc(left := false, scroll := true) -> clay.ElementDeclaration {
	t := ui.theme
	d := clay.ElementDeclaration {
		layout = {sizing = {fixed(left ? 240 : 280), grow()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border},
	}
	if left {
		d.border.width.right = 1
	} else {
		d.border.width.left = 1
	}
	if scroll {
		d.clip = {vertical = true, childOffset = clay.GetScrollOffset()}
	}
	return d
}

mesh_strip :: proc(bottom := false) -> clay.ElementDeclaration {
	t := ui.theme
	d := clay.ElementDeclaration {
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = t.surface,
		border = {color = t.border},
	}
	if !bottom {
		d.border.width.bottom = 1
	}
	return d
}

mesh_row :: proc(id: clay.ElementId, selected: bool) -> clay.ElementDeclaration {
	d := list_row(id, selected)
	d.layout.padding = pad(SPACE_1, 0)
	d.layout.childGap = pxu(SPACE_1)
	d.layout.sizing.height = fixed(ROW_HEIGHT)
	if selected {
		d.border = {color = ui.theme.accent, width = {left = 1}}
	}
	return d
}

// Keyboard navigation follows the matches; the preview and edits always
// address the original item. Most frames need no index translation.
mesh_list_keys :: proc(list: clay.ElementId, items: []$T, filter: ^Field, selected: ^int) -> (indices: []int, count: int, changed: bool) {
	needle := strings.trim_space(field_text(filter))
	if needle == "" {
		_, changed = list_keys(list, selected, len(items))
		return nil, len(items), changed
	}
	needle = strings.to_lower(needle, context.temp_allocator)
	indices = make([]int, len(items), context.temp_allocator)
	at := -1
	for &item, i in items {
		if strings.contains(strings.to_lower(item.name, context.temp_allocator), needle) {
			if selected^ == i {
				at = count
			}
			indices[count] = i
			count += 1
		}
	}
	_, changed = list_keys(list, &at, count)
	if changed {
		selected^ = indices[at]
	}
	return
}

mesh_reveal :: proc(list, id: clay.ElementId) -> bool {
	box := clay.GetElementData(list)
	item := clay.GetElementData(id)
	data := clay.GetScrollContainerData(list)
	if !data.found || !box.found || !item.found {
		return false
	}
	top := item.boundingBox.y - box.boundingBox.y
	if top < 0 || top + item.boundingBox.height > box.boundingBox.height {
		data.scrollPosition.y -= top - box.boundingBox.height * 0.3
		ui.again = true
	}
	return true
}

// Keep the command fields as the source of truth. Invalid imported values
// need a plain text editor until they are back in range.
mesh_number :: proc(id, name: string, f: ^Field, fallback, step, low, high: f32) -> bool {
	text := strings.trim_space(field_text(f))
	v, ok := strconv.parse_f32(text)
	invalid := text != "" && (!ok || v < low || v > high)
	if invalid {
		if row() {
			label(name, ui.theme.text_muted, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			return field(id, f, fmt.tprintf("%g", fallback), invalid = invalid, width = 104)
		}
		return false
	}
	if text == "" {
		v = fallback
	}
	if scrub(id, name, &v, step, low, high) {
		field_set(f, step >= 1 ? fmt.tprintf("%.0f", v) : fmt.tprintf("%g", v))
		return true
	}
	return false
}

ragdoll_frame :: proc() {
	ragdoll_poll()
	ragdoll_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		ragdoll_open_file(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Ragdoll_Model)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(ragdoll_command())
	case key_pressed(sdl.K_RETURN, CTRL):
		ragdoll_write_start()
	}
	t := ui.theme
	if clay.UI(clay.ID("ragdoll-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		ragdoll_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			s := &app.ragdoll
			docked := s.fitted && workspace_width() >= 944
			if row, shown := model_list_dock(.Ragdoll, s.path, s.opened == nil && s.opening == nil); shown {
				docked = false
				if row != nil {
					ragdoll_open_file(row.path)
				}
			}
			if docked {
				work_tree_toggle()
				if !ui.hide_tree {
					if clay.UI(clay.ID("ragdoll-tree"))(mesh_dock(true, false)) {
						ragdoll_bodies_panel(true)
					}
				}
			}
			ragdoll_main()
			ragdoll_side(docked)
		}
	}
}

@(private = "file")
ragdoll_summary :: proc() -> string {
	s := &app.ragdoll
	if !s.fitted {
		return ""
	}
	r := &s.ragdoll
	return fmt.tprintf("%d bodies · %d joints · %d hitboxes · %.1f kg", len(r.bodies), len(r.joints), len(r.hitboxes), r.total_mass)
}

@(private = "file")
ragdoll_header :: proc() {
	s := &app.ragdoll
	blocked := ragdoll_blocked()
	busy := s.writing != nil
	if workbar(s.path) {
		if button("ragdoll-open", "Open…") {
			dialog_open_file(.Ragdoll_Model)
		}
		model_list_button(.Ragdoll)
		if button("ragdoll-write", busy ? "Writing…" : "Write ragdoll", .Primary, enabled = blocked == "" && !busy) {
			ragdoll_write_start()
		}
		if button("ragdoll-full-body", "Full body", enabled = blocked == "" && !busy) {
			ragdoll_write_start(full = true)
		}
		if hovered(clay.ID("ragdoll-full-body")) {
			tooltip(blocked != "" ? blocked : "Write the ragdoll with joints for each limb, pieces that come off and a list of the limbs", .Regular)
		}
		if hovered(clay.ID("ragdoll-write")) {
			tooltip(blocked != "" ? blocked : "Write ragdoll · Ctrl+Enter", .Regular)
		}
	}
	work_status(busy ? "Writing ragdoll…" : blocked, ragdoll_summary())
	work_command(ragdoll_command())
}

@(private = "file")
ragdoll_main :: proc() {
	s := &app.ragdoll
	t := ui.theme
	if clay.UI(clay.ID("ragdoll-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.viewport}) {
		ragdoll_result()
		if s.fit_error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("ragdoll-fit-error", s.fit_error)
			}
		}
		if s.opened == nil && s.opening == nil {
			if row, shown := model_list_main(.Ragdoll, s.path, true); !shown {
				ragdoll_empty()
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
		wide := element_width(clay.ID("ragdoll-main")) >= px(592)
		if clay.UI()(mesh_strip()) {
			angle := int(s.camera.angle)
			if segmented("ragdoll-angle", PREVIEW_ANGLES[:], &angle) {
				s.camera.angle = View_Angle(angle)
			}
			if wide {
				ragdoll_layers()
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("ragdoll-reset-view", "Reset view", size = SIZE_SMALL) {
				keep := s.camera
				s.camera = CAMERA_DEFAULT
				s.camera.show_mesh, s.camera.show_bones = keep.show_mesh, keep.show_bones
			}
		}
		if !wide {
			if clay.UI()(mesh_strip()) {
				ragdoll_layers()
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
		// The test pose: every joint bent to a share of its limits.
		if clay.UI()(mesh_strip(true)) {
			label("Test pose", t.text, SIZE_SMALL, .Semibold, .None)
			value := (s.pose + 1) / 2
			if v, changed := slider("ragdoll-pose", value); changed {
				s.pose = math.round((v * 2 - 1) * 20) / 20
			}
			if clay.UI()({layout = {sizing = {fixed(wide ? 144 : 52), fit()}}}) {
				label(wide ? ragdoll_pose_text(s.pose) : fmt.tprintf("%.0f%%", s.pose * 100), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			if link("ragdoll-pose-rest", "Rest", size = SIZE_SMALL) {
				s.pose = 0
			}
		}
	}
}

@(private = "file")
ragdoll_layers :: proc() {
	s := &app.ragdoll
	for name, show in RAGDOLL_SHOW_NAMES {
		on := show in s.show
		if checkbox("ragdoll-show", &on, index = u32(show)) {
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
		label(name, ui.theme.text, SIZE_SMALL, wrap = .None)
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

@(private = "file")
ragdoll_pose_text :: proc(pose: f32) -> string {
	switch {
	case pose == 0:
		return "Rest"
	case pose > 0:
		return fmt.tprintf("%.0f%% of each limit", pose * 100)
	}
	return fmt.tprintf("%.0f%% the other way", -pose * 100)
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
		text = "Open a rigged model to preview its ragdoll."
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
		info = fmt.tprintf("%s · %s · %s · %s", b.name, presenters.ragdoll_shape_name(b.shape), presenters.ragdoll_size_text(b), b.surface)
	}
	if info != "" {
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
			floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}},
			backgroundColor = t.viewport,
		}) {
			label(elide(info, .Mono, pxu(SIZE_SMALL), max(px(96), element_width(clay.ID("ragdoll-canvas")) - px(88))), t.text, SIZE_SMALL, .Mono, .None)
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
					field_set(&s.filter, "")
				}
			}
		}
		s.camera.dragging, s.camera.moved = false, false
	}
}

@(private = "file")
ragdoll_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("ragdoll-drop"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.viewport,
	}) {
		heading("Drop a rigged model")
		muted("Skinned VMDL, FBX, glTF, GLB, VRM or DMX", SIZE_SMALL)
		if button("ragdoll-drop-open", "Open model…") {
			dialog_open_file(.Ragdoll_Model)
		}
		muted("Ctrl+O", SIZE_SMALL)
	}
}

// What the last write did, or why it failed.
@(private = "file")
ragdoll_result :: proc() {
	s := &app.ragdoll
	t := ui.theme
	job := s.written
	if job == nil {
		return
	}
	if !job.ok {
		if banner(.Error) {
			glyph(.Error)
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
				body(job.error)
				if row() {
					if button("ragdoll-result-copy", "Copy details") {
						copy_text(job.error)
					}
					if button("ragdoll-result-dismiss", "Dismiss") {
						job_drop(&s.written)
					}
				}
			}
		}
		return
	}
	result := job.ragdoll.result
	if banner(.Success) {
		glyph(.Success)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			body(job.ragdoll.full ? fmt.tprintf("Wrote the full body into %s: %s", filepath.base(result.model_file), presenters.plural(job.ragdoll.limbs, "limb", "limbs")) : fmt.tprintf("Wrote the ragdoll into %s", filepath.base(result.model_file)))
			// A new model's meshes, clips and textures lie in a folder of its own.
			inside := 0
			for f in result.files {
				if filepath.dir(f.path) != filepath.dir(result.model_file) {
					inside += 1
					continue
				}
				label(elide(f.path, .Mono, pxu(SIZE_SMALL), max(px(120), element_width(clay.ID("ragdoll-main")) - px(64)), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			if inside > 0 {
				muted(fmt.tprintf("and %s beside it: its mesh, clips, materials and textures", presenters.plural(inside, "file", "files")), SIZE_SMALL)
			}
			for n in result.notes {
				label(n, t.text_muted, SIZE_SMALL)
			}
			if row() {
				if button("ragdoll-result-show", show_in_file_manager_label()) {
					open_path(filepath.dir(result.model_file))
				}
				if button("ragdoll-result-copy-path", "Copy path") {
					copy_text(result.model_file)
				}
				if button("ragdoll-result-dismiss", "Dismiss") {
					job_drop(&s.written)
				}
			}
		}
	}
}

@(private = "file")
ragdoll_side :: proc(docked: bool) {
	s := &app.ragdoll
	if clay.UI(clay.ID("ragdoll-side"))(mesh_dock()) {
		if at := ragdoll_hitbox(); s.fitted && s.list == .Hitboxes && at >= 0 {
			if disclosure("ragdoll-hitbox-section", "Selected hitbox", &s.closed.body) {
				ragdoll_hitbox_editor(s.ragdoll.hitboxes[at])
			}
		}
		if s.fitted && s.list == .Bodies && s.selected >= 0 && s.selected < len(s.ragdoll.bodies) {
			if disclosure("ragdoll-body-section", "Selected body", &s.closed.body) {
				ragdoll_body_editor(s.selected)
			}
		}
		if s.fitted && !docked && disclosure("ragdoll-bodies-section", "Bodies and hitboxes", &s.closed.bodies) {
			ragdoll_bodies_panel(false)
		}
		if disclosure("ragdoll-fit-section", "Fit", &s.closed.fit) {
			ragdoll_fit_panel()
		}
		if disclosure("ragdoll-output-section", "Output", &s.closed.output) {
			ragdoll_output_panel()
		}
		if s.path != "" && disclosure("ragdoll-model-section", "Model", &s.closed.model) {
			ragdoll_model_panel()
		}
	}
}

@(private = "file")
ragdoll_model_panel :: proc() {
	s := &app.ragdoll
	t := ui.theme
	if column(SPACE_2) {
		path_line("ragdoll-path", s.path, t.text)
		if s.opening != nil {
			progress_bar(-1)
			return
		}
		session := ragdoll_session()
		if session == nil {
			return
		}
		limits := session.reference.source != "" ? filepath.base(session.reference.source) : "Human (built-in)"
		key_values({{"Bones", fmt.tprintf("%d", len(session.source.skeleton.bones))}, {"Limits from", limits}}, mono_values = false, label_width = 76)
		if s.fitted {
			key_values({
				{"Fit", presenters.ragdoll_mode_text(s.ragdoll, session.preset)},
				{"Coverage", fmt.tprintf("%.0f%% of skin", s.ragdoll.coverage * 100)},
				{"Fitted in", fmt.tprintf("%.0f ms", s.fit_ms)},
			}, mono_values = false, label_width = 76)
		}
		for n in session.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
		if s.fitted {
			for n in s.ragdoll.notes {
				label(n, t.text_muted, SIZE_SMALL)
			}
		}
	}
}

@(private = "file")
RAGDOLL_MODES := [?]string{"Auto", "Humanoid", "Chains"}
@(private = "file")
RAGDOLL_REFERENCES := [?]string{"Human", "Citizen"}

@(private = "file")
ragdoll_fit_panel :: proc() {
	s := &app.ragdoll
	t := ui.theme
	if column(SPACE_2) {
		if row() {
			label("Bodies", t.text, SIZE_SMALL, .Semibold, .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("ragdoll-defaults", "Defaults", size = SIZE_SMALL) {
				s.mode, s.capsules, s.hitboxes = .Auto, false, true
				ragdoll_forget()
				s.surface = ""
				s.own = ragdoll_session() != nil && len(ragdoll_session().own_hitboxes) > 0
				field_set(&s.density, RAGDOLL_DENSITY_TEXT)
				field_set(&s.mass, "")
				field_set(&s.percentile, "70")
				s.stale = true
			}
		}
		if column(SPACE_1) {
			mode := int(s.mode)
			if segmented("ragdoll-mode", RAGDOLL_MODES[:], &mode) {
				s.mode = domain.Ragdoll_Mode(mode)
				// Chain and role fits do not have the same bodies.
				ragdoll_forget()
				s.stale = true
			}
			muted("Humanoid fits by role. Chains fits each skinned bone separately.", SIZE_SMALL)
		}
		if column(SPACE_1) {
			label("Joint limits from", t.text, SIZE_SMALL, .Semibold, .None)
			reference := int(s.reference)
			if segmented("ragdoll-reference", RAGDOLL_REFERENCES[:], &reference) {
				s.reference = usecases.Ragdoll_Reference_Choice(reference)
				if s.path != "" {
					ragdoll_read(s.path, again = true)
				}
			}
		}
		session := ragdoll_session()
		if session != nil {
			first := len(session.own_surfaces) + len(session.own_hitboxes) > 0 ? "As in the model" : "Default: flesh"
			if surface, picked := ragdoll_surface("ragdoll-surface", s.surface, first); picked {
				s.surface = surface
				s.changed = true
			}
			muted("What every body and hitbox is made of. It sets the sounds and effects of hits, not the weight.", SIZE_SMALL)
		}
		if mesh_number("ragdoll-density", "Density (kg/m³)", &s.density, domain.RAGDOLL_DENSITY, 5, 1, 20000) {
			s.stale = true
		}
		if row() {
			label("Total mass (kg)", t.text_muted, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if field("ragdoll-mass", &s.mass, "By density", width = 104) {
				s.stale = true
			}
		}
		if mesh_number("ragdoll-percentile", "Skin inside each shape (%)", &s.percentile, 70, 1, 50, 100) {
			s.stale = true
		}
		muted("Leave mass blank to use density. The Human uses 900 kg/m³.", SIZE_SMALL)
		if _, problem := ragdoll_options(); problem != "" {
			if row(SPACE_2) {
				glyph(.Error, SIZE_SMALL)
				label(problem, t.text, SIZE_SMALL)
			}
		}
		if row() {
			label("Capsules only", t.text, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if toggle("ragdoll-capsules", &s.capsules) {
				s.stale = true
			}
		}
		if row() {
			label("Hitboxes", t.text, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if toggle("ragdoll-hitboxes", &s.hitboxes) {
				s.stale = true
			}
		}
		if s.hitboxes && session != nil && len(session.own_hitboxes) > 0 {
			from := s.own ? 0 : 1
			if segmented("ragdoll-hitboxes-from", {"The model's", "Fit new"}, &from) {
				s.own = from == 0
				clear(&s.changes)
				s.hitbox, s.tags_of = "", ""
				s.stale = true
			}
			muted(s.own ? "Keeps the hitboxes the model has, with your changes." : "Replaces the model's hitboxes with new ones, tagged as the Human's.", SIZE_SMALL)
		}
	}
}

@(private = "file")
ragdoll_bodies_panel :: proc(docked: bool) {
	s := &app.ragdoll
	t := ui.theme
	r := &s.ragdoll
	about := int(s.list)
	if segmented("ragdoll-list", {"Bodies", "Hitboxes"}, &about) {
		ragdoll_show_list(Ragdoll_List(about))
	}
	list := clay.ID(s.list == .Hitboxes ? "ragdoll-hitbox-list" : "ragdoll-bodies")
	if field("ragdoll-filter", &s.filter, "Filter by bone", path = true) {
		if data := clay.GetScrollContainerData(list); data.found {
			data.scrollPosition.y = 0
		}
	}
	if s.list == .Hitboxes {
		ragdoll_hitboxes_panel(list, docked)
		return
	}
	indices, count, changed := mesh_list_keys(list, r.bodies[:], &s.filter, &s.selected)
	if changed {
		s.reveal = true
		s.closed.body = false
	}
	if s.reveal && s.selected >= 0 {
		s.reveal = !mesh_reveal(list, clay.ID("ragdoll-body", u32(s.selected)))
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), docked ? grow() : fixed(144)}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if count == 0 {
			muted("No matching bones", SIZE_SMALL)
		}
		for n in 0 ..< count {
			i := indices == nil ? n : indices[n]
			b := &r.bodies[i]
			id := clay.ID("ragdoll-body", u32(i))
			if clicked(id) {
				focus_on(list)
				s.selected = s.selected == i ? -1 : i
				s.closed.body = false
			}
			if clay.UI(id)(mesh_row(id, s.selected == i)) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(elide(b.name, .Mono, pxu(SIZE_SMALL), px(104)), t.text, SIZE_SMALL, .Mono, .None)
				}
				label(presenters.ragdoll_shape_name(b.shape), t.text_muted, SIZE_SMALL, wrap = .None)
				if clay.UI()({layout = {sizing = {fixed(60), fit()}, childAlignment = {x = .Right}}}) {
					label(fmt.tprintf("%.1f kg", b.mass), t.text_muted, SIZE_SMALL, .Mono, .None)
				}
			}
			if hovered(id) {
				tooltip(fmt.tprintf("%s · %s", b.name, presenters.ragdoll_size_text(b^)))
			}
		}
	}
}

// The hitboxes by name with their surfaces, those taken out, and a new one's
// bone.
@(private = "file")
ragdoll_hitboxes_panel :: proc(list: clay.ElementId, docked: bool) {
	s := &app.ragdoll
	t := ui.theme
	r := &s.ragdoll
	if !s.hitboxes {
		muted("Hitboxes are off. Turn them on under Fit.", SIZE_SMALL)
		return
	}
	at := ragdoll_hitbox()
	indices, count, changed := mesh_list_keys(list, r.hitboxes, &s.filter, &at)
	if changed {
		ragdoll_select_hitbox(at)
		s.reveal = true
		s.closed.body = false
	}
	if s.reveal && at >= 0 {
		s.reveal = !mesh_reveal(list, clay.ID("ragdoll-hitbox", u32(at)))
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), docked ? grow() : fixed(144)}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if count == 0 {
			muted(len(r.hitboxes) == 0 ? "No hitboxes" : "No matching bones", SIZE_SMALL)
		}
		for n in 0 ..< count {
			i := indices == nil ? n : indices[n]
			h := &r.hitboxes[i]
			id := clay.ID("ragdoll-hitbox", u32(i))
			if clicked(id) {
				focus_on(list)
				ragdoll_select_hitbox(at == i ? -1 : i)
				s.closed.body = false
			}
			if clay.UI(id)(mesh_row(id, at == i)) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(elide(h.key, .Mono, pxu(SIZE_SMALL), px(136)), t.text, SIZE_SMALL, .Mono, .None)
				}
				label(elide(h.surface, .Regular, pxu(SIZE_SMALL), px(76)), t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if hovered(id) {
				tooltip(fmt.tprintf("%s · %s", h.key, h.tags != "" ? h.tags : "no tags"))
			}
		}
	}
	for c, i in s.changes {
		if !c.edit.removed {
			continue
		}
		if row() {
			label(elide(c.hitbox, .Mono, pxu(SIZE_SMALL), px(136)), t.text_muted, SIZE_SMALL, .Mono, .None)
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
	if ragdoll_choice("ragdoll-hitbox-add", bones, &bone, docked ? 224 : 264, "Add a hitbox on…") && bone >= 0 {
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
		field_set(&s.filter, "")
		windows[.Ragdoll].again = true
	}
}

// A drop-down of this window; one is open at a time.
@(private = "file")
ragdoll_choice :: proc(id: string, choices: []string, selected: ^int, width: f32, face := "") -> (changed: bool) {
	s := &app.ragdoll
	opener := clay.ID(id).id
	open := s.choice_open == opener
	was := open
	changed = choice_menu(&s.choice_list, id, &open, choices, selected, width, face = face)
	if open != was {
		s.choice_open = open ? opener : 0
	}
	return
}

// The surface of something: a row that lists the install's and the project's,
// first the one it has when none is picked ("").
@(private = "file")
ragdoll_surface :: proc(id: string, surface, first: string) -> (picked: string, changed: bool) {
	session := ragdoll_session()
	choices := make([]string, len(session.surfaces) + 1, context.temp_allocator)
	choices[0] = first
	copy(choices[1:], session.surfaces)
	at := -1
	if surface == "" {
		at = 0
	}
	for name, i in session.surfaces {
		if name == surface {
			at = i + 1
		}
	}
	if row(SPACE_2) {
		if clay.UI()({layout = {sizing = {fixed(56), fit()}}}) {
			label("Surface", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		}
		changed = ragdoll_choice(id, choices, &at, 192, surface)
	}
	if !changed {
		return surface, false
	}
	return at <= 0 ? "" : strings.clone(session.surfaces[at - 1], ui.ctx.allocator), true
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
	if row() {
		label("Same on the other side", ui.theme.text, SIZE_SMALL)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		toggle("ragdoll-mirror", &app.ragdoll.mirror)
	}
	if app.ragdoll.mirror {
		muted(fmt.tprintf("Also changes %s.", other), SIZE_SMALL)
	}
}

// The selected hitbox's surface, tags, size and place.
@(private = "file")
ragdoll_hitbox_editor :: proc(h: domain.Ragdoll_Hitbox) {
	s := &app.ragdoll
	t := ui.theme
	edit := ragdoll_hitbox_edit(h.key)
	if column(SPACE_2) {
		label(break_long_words(h.key, .Mono, pxu(SIZE_SMALL), px(252)), t.text, SIZE_SMALL, .Mono)
		muted(fmt.tprintf("%s · %s", presenters.ragdoll_shape_name(h.shape), presenters.ragdoll_hitbox_size(h)), SIZE_SMALL)
		changed := false
		first := edit.surface == "" ? fmt.tprintf("Default: %s", h.surface) : "Default"
		if surface, picked := ragdoll_surface("ragdoll-hitbox-surface", edit.surface, first); picked {
			edit.surface = surface
			changed = true
		}
		if s.tags_of != h.key {
			s.tags_of = strings.clone(h.key, ui.ctx.allocator)
			field_set(&s.tags, h.tags)
		}
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {fixed(56), fit()}}}) {
				label("Tags", t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if field("ragdoll-hitbox-tags", &s.tags, "None", width = 192) {
				// A comma would end them on the command line; s&box takes spaces.
				tags, _ := strings.replace_all(field_text(&s.tags), ",", " ", context.temp_allocator)
				edit.tags = strings.clone(strings.trim_space(tags), ui.ctx.allocator)
				changed = true
			}
		}
		muted("Your game reads the tags to tell a head shot from a leg shot.", SIZE_SMALL)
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
		muted("Or drag the dots on it in the view: the middle moves it, the ends stretch it, the one beside it sets its radius.", SIZE_SMALL)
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
	t := ui.theme
	b := s.ragdoll.bodies[i]
	edit := ragdoll_edit_for(b.name)
	joint := -1
	for j, k in s.ragdoll.joints {
		if j.child == i {
			joint = k
		}
	}
	if column(SPACE_2) {
		label(break_long_words(b.name, .Mono, pxu(SIZE_SMALL), px(252)), t.text, SIZE_SMALL, .Mono)
		muted(fmt.tprintf("%s · %s", presenters.ragdoll_shape_name(b.shape), presenters.ragdoll_size_text(b)), SIZE_SMALL)
		changed := false
		first := edit.surface == "" ? fmt.tprintf("Default: %s", b.surface) : "Default"
		if surface, picked := ragdoll_surface("ragdoll-body-surface", edit.surface, first); picked {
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
				changed |= adjust("ragdoll-flex", "Flexion (°)", &edit.flex_max, j.max_angle + j.rest_bend, 1, 1, 175)
			}
		} else {
			muted("The root body: it has no joint above it.", SIZE_SMALL)
		}
		if field_text(&s.mass_bone) != b.name {
			field_set(&s.mass_bone, b.name)
			field_set(&s.body_mass, edit.mass > 0 ? fmt.tprintf("%g", edit.mass) : "")
		}
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {fixed(80), fit()}}}) {
				label("Mass", t.text, SIZE_SMALL, wrap = .None)
			}
			if clay.UI()({layout = {sizing = {fixed(96), fit()}}}) {
				if field("ragdoll-body-mass", &s.body_mass, fmt.tprintf("%.1f", b.mass), width = 96) {
					v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.body_mass)))
					edit.mass = ok && v > 0 ? v : 0
					changed = true
				}
			}
			label("kg", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		twin := b.twin >= 0 ? s.ragdoll.bodies[b.twin].name : ""
		ragdoll_mirror_row(twin)
		if link("ragdoll-body-reset", "Reset this body", size = SIZE_SMALL) {
			edit^ = {}
			field_set(&s.mass_bone, "")
			changed = true
		}
		if changed {
			if s.mirror && twin != "" {
				// edit may move as the other's is made.
				made := edit^
				ragdoll_edit_for(twin)^ = made
			}
			s.changed = true
		}
	}
}

@(private = "file")
ragdoll_output_panel :: proc() {
	s := &app.ragdoll
	t := ui.theme
	session := ragdoll_session()
	if column(SPACE_2) {
		vmdl_source := session != nil && session.source.kind == .VMDL
		if vmdl_source {
			mode := int(s.output_mode)
			if segmented("ragdoll-output-mode", {"Into the model", "New model"}, &mode) {
				s.output_mode = Ragdoll_Output_Mode(mode)
			}
		}
		if vmdl_source && s.output_mode == .Into_Model {
			muted("Backs up the model, then replaces its physics bodies, joints and hitboxes.", SIZE_SMALL)
			return
		}
		label("New model", t.text_muted, SIZE_SMALL, wrap = .None)
		if row() {
			_ = field("ragdoll-output", &s.output, "model_ragdoll.vmdl", path = true)
			if button("ragdoll-output-choose", "Choose…") {
				dialog_save_file(.Ragdoll_Output)
			}
		}
		if vmdl_source {
			muted("Save in the same project. The new model uses the original as a prefab.", SIZE_SMALL)
		} else {
			muted("Includes the mesh, materials, textures and clips.", SIZE_SMALL)
		}
	}
}

// A horizontal slider from 0 to 1: drag or click on it, or the arrow keys
// while it has the focus. Reports a changed value.
slider :: proc(id: string, fraction: f32) -> (value: f32, changed: bool) {
	t := ui.theme
	eid, knob := clay.ID(id), clay.ID(id, 1)
	focused := focusable(eid)
	// At an end half of the knob is outside the slider.
	if ui.pressed && (hovered(eid) || hovered(knob)) {
		ui.slider_drag = eid.id
		focus_on(eid)
	}
	if !ui.down {
		ui.slider_drag = 0
	}
	value = clamp(fraction, 0, 1)
	if ui.slider_drag == eid.id {
		if data := clay.GetElementData(eid); data.found && data.boundingBox.width > 0 {
			value = clamp((ui.pointer.x - data.boundingBox.x) / data.boundingBox.width, 0, 1)
			changed = true
		}
	}
	if focused {
		if key_pressed(sdl.K_RIGHT) {
			value, changed = min(value + 0.05, 1), true
		}
		if key_pressed(sdl.K_LEFT) {
			value, changed = max(value - 0.05, 0), true
		}
	}
	if clay.UI(eid)({
		layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, childAlignment = {y = .Center}},
		border = focused ? {color = t.focus, width = clay.BorderOutside(pxu(FOCUS_RING))} : {},
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		if clay.UI()({layout = {sizing = {grow(), fixed(4)}}, backgroundColor = t.border, cornerRadius = clay.CornerRadiusAll(px(2))}) {
			if clay.UI()({layout = {sizing = {clay.SizingPercent(value), grow()}}, backgroundColor = t.accent, cornerRadius = clay.CornerRadiusAll(px(2))}) {
				if clay.UI(knob)({
					layout = {sizing = {fixed(12), fixed(12)}},
					floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .RightCenter}, clipTo = .AttachedParent},
					backgroundColor = t.accent,
					cornerRadius = clay.CornerRadiusAll(px(6)),
					border = {color = t.surface, width = clay.BorderOutside(2)},
				}) {}
			}
		}
	}
	return
}
