package main

import "core:fmt"
import "core:math/linalg"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Sway's window: a rigged model's chains of loose bones (a tail, hair, a
// skirt), found and named by the use case, drawn over the model, set chain by
// chain and written as `toolgun sway` writes them. Reading and writing run on
// jobs; finding the chains takes milliseconds and runs when a model is read.

// What a sway job takes and gives.
Sway_Job :: struct {
	session: usecases.Sway_Session,
	chains:  []domain.Sway_Chain,
	height:  f32,
	request: usecases.Sway_Write_Request,
	result:  usecases.Sway_Write_Result,
	// The clip a preview job reads, by its place in its file's list.
	clip:    int,
}

Sway_State :: struct {
	started:    bool,
	path:       string,
	opening:    ^Job,
	// The job a model was read by, kept while it is shown.
	opened:     ^Job,
	// The chains, in their own memory, and the body's height in model units.
	arena:      virtual.Arena,
	chains:     [dynamic]domain.Sway_Chain,
	height:     f32,
	error:      string,
	// The chains picked (one flag each) and the one last clicked, -1 for none.
	picked:     [dynamic]bool,
	cursor:     int,
	reveal:     bool,
	filter:     Field,
	// A bone to make a chain of, by name.
	add:        Field,
	// The picked chain's name as typed, and the chain it is of (-1 for none).
	name:       Field,
	name_for:   int,
	// The bone its end is to be fastened to, as typed; choosing while the next
	// click on the model says which, as long as the panel offers it.
	end:        Field,
	choosing:   bool,
	can_choose: bool,
	// What is to be said of the sway the model has, until it is written.
	outdated:   string,
	closed:     struct {
		chain, chains, preview, output, model: bool,
	},
	output:     Field,
	// The output as Toolgun filled it in, and the file it was for.
	filled:     string,
	output_for: string,
	// The last project taken in (project_follow).
	seen:       int,
	writing:    ^Job,
	written:    ^Job,
	camera:     Camera,
	view:       Rig_View,
	view_of:    ^Job,
	canvas:     Mesh_Canvas,
	// The shake and the clips; posed says the view is to be posed again.
	play:       Sway_Play,
	posed:      bool,
	soft:       Sway_Soft,
	// The drop-down that is open, by its button (0 for none), and its list.
	choice_open: u32,
	choice_list: Choice_Menu,
	// The install the shown model was read with.
	engine_for: string,
}

// The colours a chain can be given.
@(private = "file")
SWAY_PALETTE := [8][3]u8{{0xE0, 0x5D, 0x5D}, {0xE0, 0x94, 0x3A}, {0xE0, 0xC7, 0x3A}, {0x6C, 0xC2, 0x4A}, {0x3D, 0xB8, 0xA8}, {0x4A, 0x90, 0xE2}, {0x9B, 0x6B, 0xE0}, {0xE0, 0x6B, 0xB0}}

sway_open_window :: proc() {
	s := &app.sway
	size := [2]i32{1240, 800}
	if shot.sized {
		size = {shot.width, shot.height}
	}
	if !window_open(.Sway, "toolgun · Physics", size, {720, 480}) {
		return
	}
	if windows[.Sway].focus == 0 {
		windows[.Sway].focus = clay.ID("sway-open").id
	}
	if s.started {
		return
	}
	s.started = true
	s.cursor, s.name_for = -1, -1
	s.play.fixed = -1
	context.allocator = windows[.Sway].ctx.allocator
	s.camera = CAMERA_DEFAULT
}

sway_window_closed :: proc() {
	s := &app.sway
	mesh_canvas_release(&s.canvas)
	sway_play_closed()
	sway_soft_closed()
	virtual.arena_destroy(&s.view.arena)
	virtual.arena_destroy(&s.arena)
	delete(s.picked)
	job_drop(&s.opening)
	job_drop(&s.opened)
	job_drop(&s.writing)
	job_drop(&s.written)
	s^ = {}
}

sway_busy :: proc() -> bool {
	s := &app.sway
	return jobs_busy(s.opening, s.writing) || sway_play_busy() || sway_shot_pending()
}

// The model shown, once read.
sway_session :: proc() -> ^usecases.Sway_Session {
	s := &app.sway
	if s.opened == nil || !job_done(s.opened) || !s.opened.ok {
		return nil
	}
	return s.soft.made ? &s.soft.session : &s.opened.sway.session
}

@(private = "file")
SWAY_READS := [?]string{".vmdl", ".fbx", ".glb", ".gltf", ".vrm", ".dmx"}

sway_open_file :: proc(path: string) {
	s := &app.sway
	lower := strings.to_lower(path, context.temp_allocator)
	known := false
	for e in SWAY_READS {
		known ||= strings.has_suffix(lower, e)
	}
	if !known {
		s.error = fmt.aprintf("%s is not a model this tool reads: choose a .vmdl, .fbx, .glb, .gltf or .dmx.", filepath.base(path), allocator = ui.ctx.allocator)
		return
	}
	if model_open_waits(.Sway, path, s.opened != nil ? s.opened.path : "", sway_open_file) {
		return
	}
	sway_read(path)
}

// again: the model shown is read once more, and keeps the chains set by hand.
@(private = "file")
sway_read :: proc(path: string, again := false) {
	s := &app.sway
	job_drop(&s.opening)
	s.path = strings.clone(path, ui.ctx.allocator)
	job := job_new(.Sway_Open)
	job.path = job_text(job, path)
	job.again = again
	job.engine = app.engine
	s.engine_for = sway_engine_path()
	s.opening = job_go(job)
	s.error = ""
	windows[.Sway].again = true
}

sway_dialog_answer :: proc(purpose: Dialog, path: string) {
	s := &app.sway
	#partial switch purpose {
	case .Sway_Model:
		sway_open_file(path)
	case .Sway_Output:
		out := path
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			out = strings.concatenate({out, ".vmdl"}, context.temp_allocator)
		}
		field_set(&s.output, out)
	}
	windows[.Sway].again = true
}

sway_job_run :: proc(job: ^Job, s: usecases.Services) {
	j := &job.sway
	engine := job.engine.? or_else {}
	#partial switch job.kind {
	case .Sway_Open:
		j.session, job.error = usecases.sway_open(s, job.path, engine.path, images = true)
		job.ok = job.error == ""
	case .Sway_Write:
		j.request.before = &job.reads[0].sway.session
		session := usecases.soft_asked(j.request.soft) ? usecases.soft_session(j.request.before^, j.request.soft) : j.request.before^
		j.result, job.error = usecases.sway_write(s, session, j.chains, j.height, j.request, engine.path)
		job.ok = job.error == ""
	case .Sway_Stock, .Sway_Clip:
		sway_play_job_run(job, s)
	}
}

@(private = "file")
sway_engine_path :: proc() -> string {
	engine, ok := app.engine.?
	return ok ? strings.clone(engine.path, ui.ctx.allocator) : ""
}

// Finds the chains again; those set by hand stay when keep is true.
sway_detect :: proc(keep: bool) {
	s := &app.sway
	session := sway_session()
	if session == nil {
		return
	}
	allocator := virtual.arena_allocator(&s.arena)
	old := s.chains
	if !keep {
		virtual.arena_free_all(&s.arena)
		old = nil
	}
	fresh, height := usecases.sway_chains(session^, allocator)
	s.height = height
	if keep {
		fresh = domain.sway_redetect(old[:], fresh, session.source.skeleton)
	}
	s.chains = fresh
	sway_pick_none()
	s.posed = true
	windows[.Sway].again = true
}

sway_pick_none :: proc() {
	s := &app.sway
	resize(&s.picked, len(s.chains))
	for &p in s.picked {
		p = false
	}
	s.cursor, s.name_for, s.choosing = -1, -1, false
}

sway_pick_only :: proc(index: int) {
	sway_pick_none()
	s := &app.sway
	if index >= 0 && index < len(s.chains) {
		s.picked[index] = true
		s.cursor = index
	}
}

@(private = "file")
sway_picked_count :: proc() -> (count: int) {
	for p in app.sway.picked {
		count += int(p)
	}
	return
}

// The chain a bone is in, and its place there; -1 for none.
@(private = "file")
sway_chain_of :: proc(bone: int) -> (chain, place: int) {
	for c, i in app.sway.chains {
		for b, k in c.bones {
			if b == bone {
				return i, k
			}
		}
	}
	return -1, -1
}

// Makes a chain of a bone no chain has, by name; says why not otherwise.
sway_add_bone :: proc(name: string) -> string {
	s := &app.sway
	session := sway_session()
	if session == nil {
		return ""
	}
	bone := -1
	for b, i in session.source.skeleton.bones {
		if strings.equal_fold(b.name, strings.trim_space(name)) {
			bone = i
		}
	}
	if bone < 0 {
		return fmt.tprintf("The model has no bone named %s.", name)
	}
	if at, _ := sway_chain_of(bone); at >= 0 {
		sway_pick_only(at)
		s.reveal = true
		return ""
	}
	chain, ok := domain.sway_chain_from(session.source.skeleton, session.source.meshes, s.chains[:], bone, s.height, virtual.arena_allocator(&s.arena))
	if !ok {
		return "Choose a non-control bone with a parent to hang from."
	}
	domain.sway_set_preset(&chain, .Hair, s.height)
	append(&s.chains, chain)
	sway_pick_only(len(s.chains) - 1)
	s.reveal = true
	return ""
}

@(private = "file")
sway_poll :: proc() {
	s := &app.sway
	// A model read before the install was found (or with another) is read
	// again with it: its s&box paths come from it.
	if s.path != "" && s.opening == nil && s.writing == nil {
		if engine, ok := app.engine.?; ok && engine.path != s.engine_for {
			sway_read(s.path, again = true)
		}
	}
	if s.opening != nil && job_done(s.opening) {
		if s.opening.ok {
			// The chains hold their bones by number.
			// Written with its soft bones, it has them now itself.
			written := s.soft.written
			s.soft.unread = false
			again := !written && job_again(s.opening, s.opened) && domain.same_bones(s.opening.sway.session.source.skeleton, s.opened.sway.session.source.skeleton)
			s.opening.again = again
			s.view_of = nil
			// The chains' names and numbers are of the model that goes.
			if again && s.soft.made {
				s.soft.stale = false
				held := s.opened
				s.opened, s.opening = s.opening, nil
				sway_soft_build()
				job_drop(&held)
			} else {
				if !again {
					sway_soft_reset()
				}
				job_drop(&s.opened)
				s.opened, s.opening = s.opening, nil
			}
			field_set(&s.filter, "")
			field_set(&s.add, "")
			if !written {
				job_drop(&s.written)
			}
			sway_play_reset()
			sway_detect(keep = again)
			s.outdated = usecases.sway_outdated(s.opened.sway.session)
			project_fill(&s.output, &s.filled, sway_default_output(s.path), anew = s.output_for != s.path)
			s.output_for = s.path
			project_model_opened(s.path, bones = true)
		} else {
			project_model_failed(s.path)
			s.soft.unread ||= s.soft.written
			s.soft.written = false
			s.error = strings.clone(s.opening.error, ui.ctx.allocator)
			if s.opened != nil {
				s.path = strings.clone(s.opened.path, ui.ctx.allocator)
			}
			job_drop(&s.opening)
		}
	}
	if s.writing != nil && job_done(s.writing) {
		job_drop(&s.written)
		s.written, s.writing = s.writing, nil
		if session := sway_session(); session != nil && s.written.ok {
			s.outdated = ""
		}
		if s.written.ok {
			project_model_wrote(s.written.sway.result.model_file, bones = true)
			if session := sway_session(); session != nil && s.soft.made && session.source.kind == .VMDL {
				s.soft.written = true
				sway_read(s.path)
			}
		}
	}
	sway_follow()
	if sway_session() == nil {
		return
	}
	if s.soft.stale && s.opening == nil && s.writing == nil {
		sway_soft_build()
	}
	session := sway_session()
	if s.view_of != s.opened {
		s.soft.shares, s.soft.shared = nil, ""
		view_build(&s.view, &session.source)
		rig := domain.analyze(session.source.skeleton, context.temp_allocator)
		view_frame(&s.view, &session.source, {up = rig.up, forward = rig.forward, left = rig.left})
		s.view_of = s.opened
		s.posed = true
	}
	sway_play_poll()
	if s.play.motion != .None || s.posed {
		sway_view_pose()
	}
	sway_soft_shares()
}

// A new model's default path, named after the file.
@(private = "file")
sway_default_output :: proc(path: string) -> string {
	return project_output(path, fmt.tprintf("%s_sway", strings.to_lower(filepath.stem(path), context.temp_allocator)), ".vmdl")
}

// Another project was opened in Toolgun.
@(private = "file")
sway_follow :: proc() {
	s := &app.sway
	if sway_busy() || !project_model_ready() {
		return
	}
	if _, changed := project_follow(&s.seen); !changed {
		return
	}
	if sway_session() != nil {
		project_fill(&s.output, &s.filled, sway_default_output(s.path))
	} else if model := project_model(SWAY_READS[:], bones = true); model != "" {
		sway_open_file(model)
	}
}

@(private = "file")
sway_blocked :: proc() -> string {
	s := &app.sway
	session := sway_session()
	switch {
	case s.opening != nil:
		return "Reading the model…"
	case session == nil:
		return "Open a rigged model first."
	case s.soft.unread:
		return "The model was written but could not be read again. Open it once more."
	case len(s.chains) == 0:
		return s.soft.made ? "" : "Add a soft bone, or a loose bone by name, first."
	}
	if session.source.kind != .VMDL {
		out := strings.trim_space(field_text(&s.output))
		if out == "" {
			return "Name the new .vmdl."
		}
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			return "The new model must be a .vmdl."
		}
		if _, bones := domain.sway_counts(s.chains[:]); bones == 0 {
			return "Every chain is switched off."
		}
	}
	return ""
}

sway_write_start :: proc() {
	s := &app.sway
	if s.writing != nil || s.soft.stale || s.soft.written || sway_blocked() != "" {
		return
	}
	job := job_new(.Sway_Write)
	allocator := job_allocator(job)
	job.engine = app.engine
	chains := make([]domain.Sway_Chain, len(s.chains), allocator)
	for c, i in s.chains {
		chains[i] = c
		chains[i].label = strings.clone(c.label, allocator)
		chains[i].bones = make([]int, len(c.bones), allocator)
		chains[i].radii = make([]f32, len(c.radii), allocator)
		copy(chains[i].bones, c.bones)
		copy(chains[i].radii, c.radii)
	}
	job.sway.chains, job.sway.height = chains, s.height
	job.sway.request.soft = sway_soft_asked(allocator)
	if sway_session().source.kind != .VMDL {
		job.sway.request.to = job_text(job, strings.trim_space(field_text(&s.output)))
	}
	s.writing = job_go_reading(job, s.opened)
	windows[.Sway].again = true
}

@(private = "file")
sway_command_text :: proc() -> string {
	s := &app.sway
	session := sway_session()
	to := ""
	if session != nil && session.source.kind != .VMDL {
		to = strings.trim_space(field_text(&s.output))
	}
	return strings.concatenate({presenters.sway_command(s.path, to, s.chains[:]), sway_soft_command()}, context.temp_allocator)
}

// ---- the preview ------------------------------------------------------------------------------

Sway_Draw :: struct {}

@(private = "file")
sway_color :: proc(c: domain.Sway_Chain) -> clay.Color {
	t := ui.theme
	if !c.settings.on {
		return t.text_muted
	}
	if c.tinted {
		return {f32(c.tint.r), f32(c.tint.g), f32(c.tint.b), 255}
	}
	switch c.preset {
	case .Off:
	case .Tail:
		return t.warning
	case .Hair:
		return t.accent_text
	case .Ears:
		return t.info
	case .Bounce:
		return t.error
	case .Skirt:
		return t.success
	case .Fluff:
		return {240, 170, 220, 255}
	case .Ribbon:
		return {193, 132, 249, 255}
	case .Charm:
		return {244, 151, 81, 255}
	case .Whisker:
		return {211, 229, 235, 255}
	case .Antenna:
		return {97, 216, 192, 255}
	case .Wingtip:
		return {146, 163, 252, 255}
	case .Tentacle:
		return {224, 108, 176, 255}
	case .Flap:
		return {214, 186, 128, 255}
	case .Wire:
		return {132, 176, 196, 255}
	}
	return t.accent_text
}

// Where a chain's bone ends on screen: at the next bone, or its last stretch.
@(private = "file")
sway_bone_end :: proc(view: ^Rig_View, c: domain.Sway_Chain, k: int) -> [3]f32 {
	if k + 1 < len(c.bones) {
		return view.joints[c.bones[k + 1]]
	}
	// The last stretch, turned as the bone is.
	rest := view.rest_joints[c.bones[k]] + c.tip_way * c.tip
	return (view.world[c.bones[k]] * view.rest_inverse[c.bones[k]] * [4]f32{rest.x, rest.y, rest.z, 1}).xyz
}

// Draws the preview into its box: floor, mesh, then every chain's bones.
sway_draw :: proc(box: clay.BoundingBox) {
	s := &app.sway
	session := sway_session()
	view := &s.view
	if session == nil || view.source == nil || box.width <= 0 || box.height <= 0 {
		return
	}
	t := ui.theme
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	view.look = view.center
	draw_floor(view, rows, origin, scale, to_fcolor(t.floor))
	if s.camera.show_mesh && len(view.triangles) > 0 {
		mesh_canvas_model(&s.canvas, view, rows, origin, scale, box)
	}
	sway_soft_draw(box)
	if s.camera.show_bones {
		faint := to_fcolor(t.text_muted)
		faint.a = 0.35
		for b, i in session.source.skeleton.bones {
			// Bones that carry skin: helpers would only clutter.
			if at, _ := sway_chain_of(i); at >= 0 || b.parent < 0 || !view.weighted[i] || !view.weighted[b.parent] {
				continue
			}
			a, _ := project(rows, origin, scale, view.look, view.joints[b.parent])
			p, _ := project(rows, origin, scale, view.look, view.joints[i])
			stroke(a, p, max(1, px(1)), faint)
		}
	}
	// Picked chains last, so they lie on top.
	for pass in 0 ..< 2 {
		for c, i in s.chains {
			picked := i < len(s.picked) && s.picked[i]
			if picked != (pass == 1) {
				continue
			}
			color := to_fcolor(picked ? t.text : sway_color(c))
			for b, k in c.bones {
				a, _ := project(rows, origin, scale, view.look, view.joints[b])
				p, _ := project(rows, origin, scale, view.look, sway_bone_end(view, c, k))
				studio_bone(a, p, color, picked)
				disc(a, picked ? px(3.5) : px(2.5), color)
			}
		}
	}
	studio_axes(box, rows)
	studio_mesh_stats(box, len(view.triangles))
}

// The chain nearest the pointer on screen, within a few pixels of a bone of
// it; -1 for none.
@(private = "file")
sway_pick :: proc(box: clay.BoundingBox) -> int {
	s := &app.sway
	view := &s.view
	if view.source == nil {
		return -1
	}
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	best, best_d := -1, max(f32)
	for c, i in s.chains {
		for b, k in c.bones {
			a, _ := project(rows, origin, scale, view.look, view.joints[b])
			p, _ := project(rows, origin, scale, view.look, sway_bone_end(view, c, k))
			ab := p - a
			l2 := linalg.dot(ab, ab)
			u := l2 > 0 ? clamp(linalg.dot(ui.pointer - a, ab) / l2, 0, 1) : 0
			if d := linalg.length(ui.pointer - (a + u * ab)); d < best_d {
				best, best_d = i, d
			}
		}
	}
	return best_d <= px(8) ? best : -1
}

// The bone whose joint is nearest the pointer on screen, within a few pixels;
// -1 for none. Bones that carry no skin are not drawn, so not found either.
@(private = "file")
sway_bone_at :: proc(box: clay.BoundingBox) -> int {
	s := &app.sway
	view := &s.view
	session := sway_session()
	if session == nil || view.source == nil {
		return -1
	}
	rows := camera_rows(view, s.camera)
	origin, scale := camera_fit(view, s.camera, box)
	best, best_d := -1, px(14)
	for _, i in session.source.skeleton.bones {
		if at, _ := sway_chain_of(i); at >= 0 || !view.weighted[i] {
			continue
		}
		p, _ := project(rows, origin, scale, view.look, view.joints[i])
		if d := linalg.length(ui.pointer - p); d < best_d {
			best, best_d = i, d
		}
	}
	return best
}

// Fastens the picked chain's end to a bone; no bone leaves it choosing.
@(private = "file")
sway_fasten_to :: proc(bone: int) {
	s := &app.sway
	session := sway_session()
	if session == nil || bone < 0 || s.cursor < 0 || s.cursor >= len(s.chains) {
		return
	}
	problem := domain.sway_fasten(&s.chains[s.cursor], session.source.skeleton, bone, s.height, session.unit_meters)
	s.error = strings.clone(problem, ui.ctx.allocator)
	s.chains[s.cursor].edited = true
	s.choosing = false
	if problem == "" {
		field_set(&s.end, "")
		s.posed = true
	}
}

// Where the picked chain's far end is held besides.
@(private = "file")
sway_end_editor :: proc(index: int) {
	s := &app.sway
	t := ui.theme
	c := s.chains[index]
	if c.end.name != "" {
		if row() {
			label(fmt.tprintf("Its end is fastened to %s", elide(c.end.name, .Regular, pxu(SIZE_SMALL), px(120))), t.text, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("sway-end-off", "Let go", size = SIZE_SMALL) {
				s.chains[index].end = {}
				s.chains[index].edited = true
			}
		}
		return
	}
	label("Fasten the end to", t.text_muted, SIZE_SMALL, wrap = .None)
	if row() {
		_ = field("sway-end", &s.end, "A bone, by name", path = true)
		if button("sway-end-go", "Fasten", enabled = strings.trim_space(field_text(&s.end)) != "") {
			s.cursor = index
			name := strings.trim_space(field_text(&s.end))
			bone := -1
			for b, i in sway_session().source.skeleton.bones {
				if strings.equal_fold(b.name, name) {
					bone = i
				}
			}
			if bone < 0 {
				s.error = fmt.aprintf("The model has no bone named %s.", name, allocator = ui.ctx.allocator)
			}
			sway_fasten_to(bone)
		}
	}
	s.can_choose = true
	if link("sway-end-choose", s.choosing ? "Click a bone in the preview, or here to stop" : "Choose it in the preview", size = SIZE_SMALL) {
		s.cursor = index
		s.choosing = !s.choosing
		s.camera.show_bones = true
	}
}

// Orbit by dragging, zoom with the wheel, click a chain to pick it (Ctrl adds
// to what is picked).
@(private = "file")
sway_preview_input :: proc(canvas: clay.ElementId) {
	s := &app.sway
	camera_input(&s.camera, hovered(canvas))
	if ui.released && s.camera.dragging {
		if !s.camera.moved {
			if data := clay.GetElementData(canvas); data.found {
				if s.soft.adding {
					sway_soft_click(data.boundingBox)
					s.camera.dragging, s.camera.moved = false, false
					return
				}
				if s.choosing {
					sway_fasten_to(sway_bone_at(data.boundingBox))
					s.camera.dragging, s.camera.moved = false, false
					return
				}
				hit := sway_pick(data.boundingBox)
				if sdl.GetModState() & CTRL != {} {
					if hit >= 0 {
						s.picked[hit] = !s.picked[hit]
						s.cursor = hit
					}
				} else {
					sway_pick_only(hit)
				}
				if hit >= 0 {
					s.reveal = true
					s.closed.chain = false
					field_set(&s.filter, "")
				}
			}
		}
		s.camera.dragging, s.camera.moved = false, false
	}
}

// ---- the window -------------------------------------------------------------------------------

sway_frame :: proc() {
	app.sway.choosing &&= app.sway.can_choose
	app.sway.can_choose = false
	sway_poll()
	sway_shot_drive()
	if !ui.dragging && len(ui.drops) > 0 {
		sway_open_file(ui.drops[0])
		clear(&ui.drops)
		ui.dropped = ""
	}
	switch {
	case key_pressed(sdl.K_O, CTRL):
		dialog_open_file(.Sway_Model)
	case key_pressed(sdl.K_C, CTRL + SHIFT):
		copy_text(sway_command_text())
	case key_pressed(sdl.K_RETURN, CTRL):
		sway_write_start()
	}
	sway_soft_keys()
	inert := ui.inert
	ui.inert ||= sway_soft_held()
	defer ui.inert = inert
	t := ui.theme
	if clay.UI(clay.ID("sway-root"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.background}) {
		sway_header()
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
			docked := sway_session() != nil && workspace_width() >= 944
			if row, shown := model_list_dock(.Sway, app.sway.path, app.sway.opened == nil && app.sway.opening == nil); shown {
				docked = false
				if row != nil {
					sway_open_file(row.path)
				}
			}
			if docked {
				work_tree_toggle()
				if !ui.hide_tree {
					if clay.UI(clay.ID("sway-tree"))(mesh_dock(true, false)) {
						sway_chains_panel(true)
					}
				}
			}
			sway_main()
			sway_side(docked)
		}
	}
}

@(private = "file")
sway_header :: proc() {
	s := &app.sway
	blocked := sway_blocked()
	busy := s.writing != nil
	if workbar(s.path) {
		if button("sway-open", "Open…") {
			dialog_open_file(.Sway_Model)
		}
		model_list_button(.Sway)
		if button("sway-write", busy ? "Writing…" : "Write sway", .Primary, enabled = blocked == "" && !busy) {
			sway_write_start()
		}
		if hovered(clay.ID("sway-write")) {
			tooltip(blocked != "" ? blocked : "Write sway · Ctrl+Enter", .Regular)
		}
	}
	work_status(busy ? "Writing…" : blocked, sway_session() != nil ? presenters.sway_summary(s.chains[:]) : "")
	work_command(sway_command_text())
}

@(private = "file")
sway_main :: proc() {
	s := &app.sway
	t := ui.theme
	if clay.UI(clay.ID("sway-main"))({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}, backgroundColor = t.viewport}) {
		sway_result()
		if s.error != "" {
			if banner(.Error) {
				glyph(.Error)
				banner_body("sway-error", s.error)
			}
		}
		if s.opened == nil && s.opening == nil {
			if row, shown := model_list_main(.Sway, s.path, true); !shown {
				sway_empty()
			} else if row != nil {
				sway_open_file(row.path)
			}
			return
		}
		if row, shown := model_list_main(.Sway, s.path, false); shown {
			if row != nil {
				sway_open_file(row.path)
			}
			return
		}
		if clay.UI()(mesh_strip()) {
			angle := int(s.camera.angle)
			if segmented("sway-angle", PREVIEW_ANGLES[:], &angle) {
				s.camera.angle = View_Angle(angle)
			}
			_ = checkbox("sway-show-mesh", &s.camera.show_mesh)
			label("Mesh", t.text, SIZE_SMALL, wrap = .None)
			_ = checkbox("sway-show-bones", &s.camera.show_bones)
			label("Skeleton", t.text, SIZE_SMALL, wrap = .None)
			// Its buttons take a row of their own where they would run into the rest.
			if element_width(clay.ID("sway-main")) >= px(592) {
				sway_soft_strip()
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("sway-reset-view", "Reset view", size = SIZE_SMALL) {
				keep := s.camera
				s.camera = CAMERA_DEFAULT
				s.camera.show_mesh, s.camera.show_bones = keep.show_mesh, keep.show_bones
			}
		}
		if element_width(clay.ID("sway-main")) < px(592) {
			if clay.UI()(mesh_strip()) {
				sway_soft_strip()
			}
		}
		canvas := clay.ID("sway-canvas")
		sway_preview_input(canvas)
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Sway_Draw{}
		if clay.UI(clay.ID("sway-viewport"))({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				sway_overlay()
			}
		}
	}
}

// What shows over the preview: reading, or the chains' colours.
@(private = "file")
sway_overlay :: proc() {
	s := &app.sway
	t := ui.theme
	text := ""
	switch {
	case s.opening != nil:
		text = fmt.tprintf("Reading %s…", filepath.base(s.path))
	case sway_session() == nil:
		text = "Open a rigged model to find its loose bones."
	}
	if text != "" {
		if clay.UI()({layout = {sizing = {fit(), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
			muted(text)
		}
		return
	}
	if hint := sway_soft_hint(); hint != "" {
		if clay.UI()({
			layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
			floating = {attachTo = .Parent, attachment = {element = .CenterTop, parent = .CenterTop}, offset = {0, px(SPACE_2)}, pointerCaptureMode = .Passthrough},
			backgroundColor = t.raised,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = {color = t.border, width = clay.BorderOutside(1)},
		}) {
			label(hint, t.text, SIZE_SMALL, wrap = .None)
		}
	}
	if clay.UI()({
		layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		floating = {attachTo = .Parent, attachment = {element = .LeftBottom, parent = .LeftBottom}, offset = {px(SPACE_2), -px(SPACE_2)}},
		backgroundColor = t.viewport,
	}) {
		// A legend for the presets in use, wrapped even in a narrow preview.
		seen: [domain.Sway_Preset]bool
		presets: [len(domain.Sway_Preset)]domain.Sway_Preset
		count := 0
		for c in s.chains {
			p := c.settings.on ? c.preset : domain.Sway_Preset.Off
			if !c.tinted && !seen[p] {
				seen[p] = true
				presets[count] = p
				count += 1
			}
		}
		for start := 0; start < count; start += 3 {
			if row(SPACE_2) {
				for preset in presets[start:min(start + 3, count)] {
					swatch(sway_color({preset = preset, settings = {on = preset != .Off}}), 8)
					label(presenters.SWAY_PRESET_NAMES[preset], t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
		}
	}
}

@(private = "file")
sway_empty :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("sway-drop"))({
		layout = {sizing = {grow(), grow()}, padding = pad(SPACE_4, SPACE_4), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = ui.dragging ? t.selection : t.viewport,
	}) {
		heading("Drop a rigged model")
		muted("Skinned VMDL, FBX, glTF, GLB, VRM or DMX with a tail, hair, a skirt or other loose parts", SIZE_SMALL)
		if button("sway-drop-open", "Open model…") {
			dialog_open_file(.Sway_Model)
		}
		muted("Ctrl+O", SIZE_SMALL)
	}
}

// What the last write did, or why it failed.
@(private = "file")
sway_result :: proc() {
	s := &app.sway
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
					if button("sway-result-copy", "Copy details") {
						copy_text(job.error)
					}
					if button("sway-result-dismiss", "Dismiss") {
						job_drop(&s.written)
					}
				}
			}
		}
		return
	}
	result := job.sway.result
	if banner(.Success) {
		glyph(.Success)
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
			if result.bones > 0 {
				body(fmt.tprintf("%s now sways %s in %s", filepath.base(result.model_file), presenters.plural(result.bones, "bone", "bones"), presenters.plural(result.swayed, "chain", "chains")))
			} else {
				body(fmt.tprintf("%s sways nothing now", filepath.base(result.model_file)))
			}
			for f in result.files {
				label(elide(f.path, .Mono, pxu(SIZE_SMALL), max(px(120), element_width(clay.ID("sway-main")) - px(64)), from_start = true), t.text_muted, SIZE_SMALL, .Mono, .None)
			}
			for n in result.notes {
				label(n, t.text_muted, SIZE_SMALL)
			}
			if row() {
				if button("sway-result-show", show_in_file_manager_label()) {
					open_path(filepath.dir(result.model_file))
				}
				if button("sway-result-copy-path", "Copy path") {
					copy_text(result.model_file)
				}
				if button("sway-result-dismiss", "Dismiss") {
					job_drop(&s.written)
				}
			}
		}
	}
}

@(private = "file")
sway_side :: proc(docked: bool) {
	s := &app.sway
	if clay.UI(clay.ID("sway-side"))(mesh_dock()) {
		if sway_picked_count() > 0 {
			if disclosure("sway-chain-section", sway_picked_count() == 1 ? "Selected chain" : "Selected chains", &s.closed.chain) {
				sway_soft_panel()
				sway_chain_editor()
			}
		}
		if sway_session() != nil && !docked && disclosure("sway-chains-section", "Chains", &s.closed.chains) {
			sway_chains_panel(false)
		}
		if sway_session() != nil && disclosure("sway-preview-section", "Preview", &s.closed.preview) {
			sway_play_panel()
		}
		if disclosure("sway-output-section", "Output", &s.closed.output) {
			sway_output_panel()
		}
		if s.path != "" && disclosure("sway-model-section", "Model", &s.closed.model) {
			sway_model_panel()
		}
	}
}

@(private = "file")
sway_model_panel :: proc() {
	s := &app.sway
	t := ui.theme
	if column(SPACE_2) {
		path_line("sway-path", s.path, t.text)
		if s.opening != nil {
			progress_bar(-1)
			return
		}
		session := sway_session()
		if session == nil {
			return
		}
		swayed, bones := domain.sway_counts(s.chains[:])
		key_values({
			{"Bones", fmt.tprintf("%d", len(session.source.skeleton.bones))},
			{"Skeleton", session.preset != "" ? session.preset : "not a known one"},
			{"Swayed", fmt.tprintf("%d in %s", bones, presenters.plural(swayed, "chain", "chains"))},
		}, mono_values = false, label_width = 76)
		for n in session.notes {
			label(n, t.text_muted, SIZE_SMALL)
		}
		muted(usecases.SWAY_RUNTIME_NOTE, SIZE_SMALL)
	}
}

@(private = "file")
sway_chains_panel :: proc(docked: bool) {
	s := &app.sway
	t := ui.theme
	if row() {
		if docked {
			section_label("Chains")
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("sway-detect", "Detect again", size = SIZE_SMALL) {
			sway_detect(true)
		}
		if hovered(clay.ID("sway-detect")) {
			tooltip("Finds the chains again. Those you changed stay as they are.", .Regular)
		}
	}
	list := clay.ID("sway-chains")
	if field("sway-filter", &s.filter, "Filter by bone or preset", path = true) {
		if data := clay.GetScrollContainerData(list); data.found {
			data.scrollPosition.y = 0
		}
	}
	needle := strings.to_lower(strings.trim_space(field_text(&s.filter)), context.temp_allocator)
	shown := make([dynamic]int, 0, len(s.chains), context.temp_allocator)
	for c, i in s.chains {
		if needle == "" || strings.contains(strings.to_lower(c.name, context.temp_allocator), needle) || strings.contains(strings.to_lower(c.label, context.temp_allocator), needle) || strings.contains(strings.to_lower(presenters.sway_state_text(c), context.temp_allocator), needle) {
			append(&shown, i)
		}
	}
	if row(SPACE_3) {
		label(fmt.tprintf("%d picked", sway_picked_count()), t.text_muted, SIZE_SMALL, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("sway-pick-shown", needle == "" ? "All" : "All shown", size = SIZE_SMALL) {
			sway_pick_none()
			for i in shown {
				s.picked[i] = true
				s.cursor = i
			}
			s.closed.chain = false
		}
		if link("sway-pick-none", "None", size = SIZE_SMALL) {
			sway_pick_none()
		}
	}
	// The arrow keys move through what is shown.
	at := -1
	for i, n in shown {
		if i == s.cursor {
			at = n
		}
	}
	if _, changed := list_keys(list, &at, len(shown)); changed && at >= 0 && at < len(shown) {
		sway_pick_only(shown[at])
		s.reveal = true
		s.closed.chain = false
	}
	if s.reveal && s.cursor >= 0 {
		s.reveal = !mesh_reveal(list, clay.ID("sway-chain", u32(s.cursor)))
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), docked ? grow() : fixed(168)}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if len(s.chains) == 0 {
			muted("No loose bones found. Add soft bone, over the view, makes a chest or a belly bounce. A strand is added below by its first bone.", SIZE_SMALL)
		} else if len(shown) == 0 {
			muted("No matching chains", SIZE_SMALL)
		}
		for i in shown {
			c := s.chains[i]
			id := clay.ID("sway-chain", u32(i))
			if clicked(id) {
				focus_on(list)
				mods := sdl.GetModState()
				s.choosing = false
				switch {
				case mods & CTRL != {}:
					s.picked[i] = !s.picked[i]
					s.cursor = i
				case mods & SHIFT != {} && s.cursor >= 0:
					low, high := min(s.cursor, i), max(s.cursor, i)
					for j in shown {
						if j >= low && j <= high {
							s.picked[j] = true
						}
					}
				case:
					sway_pick_only(i)
				}
				s.closed.chain = false
			}
			if clay.UI(id)(mesh_row(id, s.picked[i])) {
				swatch(sway_color(c), 8)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					if c.label != "" {
						label(elide(c.label, .Regular, pxu(SIZE_SMALL), px(108)), t.text, SIZE_SMALL, wrap = .None)
					} else {
						label(elide(c.name, .Mono, pxu(SIZE_SMALL), px(108)), t.text, SIZE_SMALL, .Mono, .None)
					}
				}
				label(presenters.sway_state_text(c), c.settings.on ? t.text_muted : t.disabled, SIZE_SMALL, wrap = .None)
				if clay.UI()({layout = {sizing = {fixed(24), fit()}, childAlignment = {x = .Right}}}) {
					label(fmt.tprintf("%d", len(c.bones)), t.text_muted, SIZE_SMALL, .Mono, .None)
				}
			}
			if hovered(id) {
				tooltip(fmt.tprintf("%s · %s · %s", c.name, presenters.plural(len(c.bones), "bone", "bones"), c.reason != "" ? fmt.tprintf("taken for this by %s", c.reason) : "says nothing about what it is"), .Regular)
			}
		}
	}
	if row() {
		_ = field("sway-add", &s.add, "Add a bone by name", path = true)
		if button("sway-add-go", "Add", enabled = strings.trim_space(field_text(&s.add)) != "") {
			s.error = strings.clone(sway_add_bone(field_text(&s.add)), ui.ctx.allocator)
			if s.error == "" {
				field_set(&s.add, "")
				field_set(&s.filter, "")
				s.closed.chain = false
			}
		}
	}
}

// The picked chains' preset and settings, and for one chain where to cut it
// or what to join it with.
@(private = "file")
sway_chain_editor :: proc() {
	s := &app.sway
	t := ui.theme
	session := sway_session()
	if session == nil {
		return
	}
	first := -1
	count := 0
	for p, i in s.picked {
		if p {
			count += 1
			if first < 0 {
				first = i
			}
		}
	}
	if first < 0 {
		return
	}
	c := s.chains[first]
	if column(SPACE_2) {
		if count == 1 {
			label(break_long_words(c.name, .Mono, pxu(SIZE_SMALL), px(252)), t.text, SIZE_SMALL, .Mono)
			// A name of the user's own; empty goes back to the bone's.
			if s.name_for != first {
				field_set(&s.name, c.label)
				s.name_for = first
			}
			if field("sway-name", &s.name, "Name it (optional)") {
				x := &s.chains[first]
				x.label = strings.clone(strings.trim_space(field_text(&s.name)), virtual.arena_allocator(&s.arena))
				x.edited = true
			}
			hangs := c.attach >= 0 ? session.source.skeleton.bones[c.attach].name : "nothing"
			muted(fmt.tprintf("%s, %.0f cm, hangs from %s", presenters.plural(len(c.bones), "bone", "bones"), c.length * session.unit_meters * 100, hangs), SIZE_SMALL)
			if c.reason != "" {
				muted(fmt.tprintf("Taken for %s by %s.", strings.to_lower(presenters.SWAY_PRESET_NAMES[c.preset], context.temp_allocator), c.reason), SIZE_SMALL)
			}
		} else {
			label(fmt.tprintf("%d chains", count), t.text, SIZE_SMALL, .Semibold)
		}
		// Its colour in the list and over the model: the preset's, or one picked.
		if row(SPACE_1) {
			if link("sway-tint-auto", "Auto", size = SIZE_SMALL, plain = !c.tinted) {
				for p, i in s.picked {
					if p {
						s.chains[i].tinted, s.chains[i].edited = false, true
					}
				}
			}
			for tint, n in SWAY_PALETTE {
				id := clay.ID("sway-tint", u32(n))
				chosen := c.tinted && c.tint == tint
				if clicked(id) {
					for p, i in s.picked {
						if p {
							x := &s.chains[i]
							x.tint, x.tinted, x.edited = tint, true, true
						}
					}
				}
				if clay.UI(id)({
					layout = {sizing = {fixed(18), fixed(18)}},
					backgroundColor = {f32(tint.r), f32(tint.g), f32(tint.b), 255},
					cornerRadius = clay.CornerRadiusAll(px(4)),
					border = {color = t.text, width = clay.BorderOutside(chosen ? pxu(2) : 0)},
				}) {}
			}
		}
		// One preset is lit when every picked chain has it and none has
		// settings of its own.
		preset_of :: proc(c: domain.Sway_Chain) -> domain.Sway_Preset {
			return c.settings.on ? c.preset : .Off
		}
		shared := true
		for p, i in s.picked {
			if p {
				shared &&= !s.chains[i].custom && preset_of(s.chains[i]) == preset_of(c)
			}
		}
		names: [len(domain.Sway_Preset)]string
		for name, preset in presenters.SWAY_PRESET_NAMES {
			names[int(preset)] = name
		}
		preset := shared ? int(preset_of(c)) : -1
		// Choosing the preset it has takes its own settings back.
		if sway_choice("Moves like", "sway-preset", names[:], &preset, count > 1 ? "Mixed" : fmt.tprintf("%s, changed", names[int(c.preset)])) {
			for p, i in s.picked {
				if p {
					domain.sway_set_preset(&s.chains[i], domain.Sway_Preset(preset), s.height)
					s.chains[i].edited = true
				}
			}
			if s.play.motion == .None {
				sway_shake()
			}
			return
		}
		muted(presenters.SWAY_PRESET_HELP[preset_of(c)], SIZE_SMALL)
		if c.settings.on {
			sway_joint_editor(c)
			stiffness, damping := c.settings.stiffness, c.settings.damping
			changed := false
			// The joint may have changed just now.
			hold := s.chains[first].hold
			if hold.joint != .Null && !hold.loose && scrub("sway-stiffness", "Stiffness (swings a second)", &stiffness, 0.5, domain.SWAY_STIFFNESS_RANGE[0], domain.SWAY_STIFFNESS_RANGE[1]) {
				changed = true
			}
			if hold.joint != .Null && scrub("sway-damping", "Damping", &damping, 0.05, domain.SWAY_DAMPING_RANGE[0], domain.SWAY_DAMPING_RANGE[1]) {
				changed = true
			}
			if changed {
				for p, i in s.picked {
					if p && s.chains[i].settings.on {
						x := &s.chains[i]
						x.settings.stiffness, x.settings.damping = stiffness, damping
						x.custom, x.edited = true, true
					}
				}
			}
			switch {
			case hold.joint == .Null:
			case hold.loose:
				muted("It hangs loose. More damping settles it sooner.", SIZE_SMALL)
			case:
				muted("Stiffness is how fast it swings back to its pose; raise it if the chain sags in s&box. Damping 1 settles without swinging past; less overshoots and wobbles.", SIZE_SMALL)
			}
		}
		if count != 1 {
			return
		}
		if c.settings.on && c.hold.joint != .Null {
			sway_end_editor(first)
		}
		if other := domain.sway_continuation(s.chains[:], session.source.skeleton, first); other >= 0 {
			if button("sway-merge", fmt.tprintf("Join with %s", elide(s.chains[other].name, .Regular, pxu(SIZE_BODY), px(150)))) {
				if domain.sway_merge(&s.chains, session.source.skeleton, first, virtual.arena_allocator(&s.arena)) {
					// The joined chain may have moved up by one.
					sway_pick_only(other < first ? first - 1 : first)
				}
				return
			}
		}
		if len(c.bones) >= 2 {
			// Bone by bone: cut the chain in two before one, or take one out
			// of the sway (the bones around it keep swaying).
			label("Its bones", t.text_muted, SIZE_SMALL, wrap = .None)
			for b, k in c.bones {
				if row(SPACE_2) {
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(elide(session.source.skeleton.bones[b].name, .Mono, pxu(SIZE_SMALL), px(150)), t.text, SIZE_SMALL, .Mono, .None)
					}
					if k > 0 {
						if link("sway-cut", "Cut", index = u32(k), size = SIZE_SMALL) {
							if domain.sway_split(&s.chains, session.source.skeleton, first, k) {
								sway_pick_none()
								s.picked[first], s.picked[first + 1] = true, true
								s.cursor = first
							}
							return
						}
						if hovered(clay.ID("sway-cut", u32(k))) {
							tooltip("Cuts the chain in two before this bone, so each part has its own settings.", .Regular)
						}
					}
					if c.settings.on {
						if link("sway-bone-off", "Off", index = u32(k), size = SIZE_SMALL) {
							if at := domain.sway_isolate(&s.chains, session.source.skeleton, first, k); at >= 0 {
								domain.sway_set_preset(&s.chains[at], .Off, s.height)
								s.chains[at].edited = true
								sway_pick_only(at)
							}
							return
						}
						if hovered(clay.ID("sway-bone-off", u32(k))) {
							tooltip("Takes this one bone out of the sway: it stays stiff, and the bones before and after it keep swaying.", .Regular)
						}
					}
				}
			}
		}
	}
}

// A drop-down with what it chooses said before it; face shows while the picked
// chains have no one choice. The arrow keys go through an open list. Reports a
// choice, the same one again as well.
@(private = "file")
sway_choice :: proc(caption, id: string, choices: []string, selected: ^int, face: string) -> (changed: bool) {
	s := &app.sway
	opener := clay.ID(id)
	open := s.choice_open == opener.id
	if open && ui.focus == opener.id {
		step := key_pressed(sdl.K_DOWN) ? 1 : (key_pressed(sdl.K_UP) ? -1 : 0)
		if at := clamp(selected^ + step, 0, len(choices) - 1); step != 0 && at != selected^ {
			selected^ = at
			s.choice_list.menu_reveal = true
			changed = true
		}
	}
	was := open
	if row(SPACE_2) {
		if clay.UI()({layout = {sizing = {fixed(72), fit()}}}) {
			label(caption, ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		}
		changed |= choice_menu(&s.choice_list, id, &open, choices, selected, 176, face = face)
	}
	if open != was {
		s.choice_open = open ? opener.id : 0
	}
	return
}

// What holds the picked chains' bones: the joint, when they all have the same,
// then what that joint can be set to. c is the first of them.
@(private = "file")
sway_joint_editor :: proc(c: domain.Sway_Chain) {
	s := &app.sway
	t := ui.theme
	shared := true
	for p, i in s.picked {
		if p && s.chains[i].settings.on {
			shared &&= s.chains[i].hold.joint == c.hold.joint
		}
	}
	h := c.hold
	changed, chosen := false, false
	names: [len(domain.Sway_Joint)]string
	for name, joint in presenters.SWAY_JOINT_NAMES {
		names[int(joint)] = name
	}
	joint := shared ? int(h.joint) : -1
	if sway_choice("Joint", "sway-joint", names[:], &joint, "Mixed") && (!shared || joint != int(h.joint)) {
		h = domain.sway_joint_hold(c, domain.Sway_Joint(joint))
		changed, chosen = true, true
	}
	if !shared && !changed {
		muted("These chains have different joints. Choose one to give it to all of them.", SIZE_SMALL)
		return
	}
	muted(presenters.SWAY_JOINT_HELP[h.joint], SIZE_SMALL)
	#partial switch h.joint {
	case .Conical:
		changed |= scrub("sway-swing", "Furthest lean (degrees)", &h.swing, 1, domain.SWAY_SWING_RANGE[0], domain.SWAY_SWING_RANGE[1])
		changed |= scrub("sway-twist", "Furthest twist (degrees)", &h.twist, 1, domain.SWAY_TWIST_RANGE[0], domain.SWAY_TWIST_RANGE[1])
	case .Revolute, .Prismatic:
		// The way each axis moves this chain, in words.
		rig := domain.analyze(sway_session().source.skeleton, context.temp_allocator)
		along := domain.sway_along(c, rig.position)
		axes: [domain.Sway_Axis]string
		for &name, axis in axes {
			if axis == .Width && c.face != .Width && h.axis != .Width {
				// Its width lies along one of the body's own ways.
				continue
			}
			way, _ := domain.sway_way(rig, along, axis)
			name = way == .Bone && h.joint == .Prismatic ? "In and out" : presenters.SWAY_WAY_NAMES[way]
		}
		// The body's own ways, and below them a slanted flap's.
		for own in ([2]bool{true, false}) {
			if !own && axes[.Width] == "" {
				continue
			}
			if row(SPACE_1) {
				for name, axis in axes {
					if own != (axis != .Width) {
						continue
					}
					if button("sway-axis", name, h.axis == axis ? .Primary : .Normal, index = u32(axis)) && h.axis != axis {
						h.axis, h.way = axis, axis == .Width ? c.out : {}
						changed = true
					}
				}
			}
		}
		way, _ := domain.sway_way(rig, along, h.axis)
		low, high := "Furthest one way", "Furthest the other"
		#partial switch way {
		case .Side_To_Side:
			low, high = "Furthest right", "Furthest left"
		case .Forward_And_Back:
			low, high = "Furthest back", "Furthest forward"
		case .Up_And_Down:
			low, high = "Furthest down", "Furthest up"
		case .Bone:
			if h.joint == .Prismatic {
				low, high = "Furthest in", "Furthest out"
			}
		case .Width:
			low, high = "Furthest shut", "Furthest open"
		}
		unit := h.joint == .Prismatic ? "cm" : "degrees"
		step: f32 = h.joint == .Prismatic ? 0.5 : 1
		reach := domain.sway_reach(h.joint)
		// Shown as distances, so neither needs a minus sign.
		back := -h.low
		if scrub("sway-low", fmt.tprintf("%s (%s)", low, unit), &back, step, 0, reach) {
			h.low = -back
			changed = true
		}
		changed |= scrub("sway-high", fmt.tprintf("%s (%s)", high, unit), &h.high, step, 0, reach)
	}
	if h.joint == .Conical || h.joint == .Revolute || h.joint == .Prismatic {
		if row() {
			springs := !h.loose
			if checkbox("sway-springs", &springs) {
				h.loose = !springs
				changed = true
			}
			label("Springs back to its pose", t.text, SIZE_SMALL, wrap = .None)
		}
	}
	if !changed {
		return
	}
	for p, i in s.picked {
		if !p || !s.chains[i].settings.on {
			continue
		}
		x := &s.chains[i]
		if x.hold.joint != h.joint {
			x.hold, x.edited = domain.sway_joint_hold(x^, h.joint), true
			continue
		}
		if chosen {
			// It has that joint already, set as it is.
			continue
		}
		x.edited = true
		// Only what was changed: the rest stays each chain's own.
		if h.loose != c.hold.loose {
			x.hold.loose = h.loose
		}
		if h.axis != c.hold.axis {
			// Only a flat chain opens and shuts.
			if h.axis != .Width || x.out != {} {
				domain.sway_turn_axis(x, sway_session().source.skeleton, h.axis)
			}
		}
		if h.swing != c.hold.swing {
			x.hold.swing = h.swing
		}
		if h.twist != c.hold.twist {
			x.hold.twist = h.twist
		}
		if h.low != c.hold.low {
			x.hold.low = h.low
		}
		if h.high != c.hold.high {
			x.hold.high = h.high
		}
	}
	if s.play.motion == .None {
		sway_shake()
	}
}

@(private = "file")
sway_output_panel :: proc() {
	s := &app.sway
	t := ui.theme
	session := sway_session()
	if column(SPACE_2) {
		if session != nil && s.outdated != "" {
			label(s.outdated, t.warning, SIZE_SMALL)
		}
		if session == nil || session.source.kind == .VMDL {
			muted("Backs up the model, then writes a body and a joint for each swayed bone into a \"Loose_bones\" folder of its physics lists. A ragdoll beside them stays as it is.", SIZE_SMALL)
			return
		}
		label("New model", t.text_muted, SIZE_SMALL, wrap = .None)
		if row() {
			_ = field("sway-output", &s.output, "model_sway.vmdl", path = true)
			if button("sway-output-choose", "Choose…") {
				dialog_save_file(.Sway_Output)
			}
		}
		muted("Includes the mesh, materials, textures and clips.", SIZE_SMALL)
	}
}
