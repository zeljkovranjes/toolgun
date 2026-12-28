package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"
import "raster"

// The retargeter's two-character mode: two slots (a source and the character
// in it, onto a target), retargeted together and previewed in one shared
// world, then written into each target's model under one clip name.

Duo_Gui_Slot :: struct {
	source: Field,
	target: Field,
	// The target is the source itself: the motion passes through unchanged.
	self:   bool,
	// The character in a file holding several.
	track:  int,
}

Duo_Ui :: struct {
	on:      bool,
	slots:   [domain.Duo_Side]Duo_Gui_Slot,
	// Each slot's source as read, for the characters it holds.
	opening: [domain.Duo_Side]^Job,
	opened:  [domain.Duo_Side]string,
	tracks:  [domain.Duo_Side][]string,
	// The retarget being made, and the last one made (which the preview plays).
	run:     ^Job,
	shown:   ^Job,
	views:   [domain.Duo_Side]Rig_View,
	view_of: ^Job,
	time:    f32,
	playing: bool,
	options: domain.Duo_Options,
	closed:  [5]bool,
	help:    bool,
	// Where the clips go: a folder of new models, or each target added to.
	folder:  Field,
	append:  bool,
	writing: ^Job,
	// Whether the last write's outcome was taken note of.
	noted:   bool,
	written: ^Job,
	// The field a file dialog answers.
	asking:  ^Field,
	camera:  Camera,
	started: bool,
	// A retarget asked for before the install was known (a screenshot's).
	pending: bool,
}

// The two-character numbers the right panel edits.
Duo_Number :: enum {
	World_Scale,
	Contact_Near,
	Contact_Speed,
	Point_Blend,
	Max_Lean,
	Max_Shift,
	Mesh_Acceleration,
	Mesh_Bones,
	Point_Max_Seconds,
}

@(private = "file")
Duo_Number_Spec :: struct {
	label: string,
	help:  string,
	low:   f32,
	high:  f32,
}

@(private = "file")
DUO_NUMBERS := [Duo_Number]Duo_Number_Spec {
	.World_Scale       = {"Shared scale", "Scales the pair's shared motion; 0 for the mean of both root scales.", 0, 100},
	.Contact_Near      = {"Contact distance", "Surfaces this close (a fraction of the height) and moving together touch.", 0, 1},
	.Contact_Speed     = {"Contact speed", "Heights a second the closest points may move against each other.", 0, 100},
	.Point_Blend       = {"Goal blend", "Seconds a meeting point blends in and out.", 0, 10},
	.Max_Lean          = {"Spine lean", "Degrees the spine may lean for a goal past the arm's reach.", 0, 90},
	.Max_Shift         = {"Hips shift", "How far the hips may move along the ground, the last resort.", 0, 10},
	.Mesh_Acceleration = {"Acceleration", "The interaction mesh's acceleration weight.", 0, 1000},
	.Mesh_Bones        = {"Bone lengths", "The interaction mesh's bone-length weight.", 0, 1000},
	.Point_Max_Seconds = {"Point contact", "Auto: contacts up to this many seconds meet at points.", 0, 1000},
}

@(private = "file")
duo_value :: proc(o: ^domain.Duo_Options, n: Duo_Number) -> ^f32 {
	switch n {
	case .World_Scale:
		return &o.world.scale
	case .Contact_Near:
		return &o.contacts.near
	case .Contact_Speed:
		return &o.contacts.speed
	case .Point_Blend:
		return &o.point.blend
	case .Max_Lean:
		return &o.point.max_lean
	case .Max_Shift:
		return &o.point.max_shift
	case .Mesh_Acceleration:
		return &o.mesh.acceleration
	case .Mesh_Bones:
		return &o.mesh.bones
	case .Point_Max_Seconds:
		return &o.choose.max_seconds
	}
	return nil
}

Duo_Draw :: struct {}

@(private = "file")
duo_start_ui :: proc() {
	d := &app.retarget.duo
	if d.started {
		return
	}
	d.started = true
	d.options = domain.DEFAULT_DUO
	d.camera = CAMERA_DEFAULT
	d.camera.angle = .Free
	field_set(&d.folder, "animations/duo")
}

// One / Two characters, in the header.
duo_mode_switch :: proc() {
	d := &app.retarget.duo
	if button("retarget-duo-mode", d.on ? "Single" : "Duo") {
		d.on = !d.on
		duo_start_ui()
	}
}

// The header's right side in two-character mode.
duo_header :: proc() {
	d := &app.retarget.duo
	problem := duo_problem()
	if button("retarget-duo-run", "Retarget both", .Primary, enabled = problem == "" && (d.run == nil || job_done(d.run))) {
		duo_run_start()
	}
	detail := ""
	if d.shown != nil {
		r := &d.shown.duo_result
		detail = fmt.tprintf("%d frames  ·  %.2f fps  ·  %d contacts", r.frames, r.fps, len(r.report.contacts))
	}
	switch {
	case d.run != nil && !job_done(d.run):
		work_status("Retargeting both characters…", detail)
	case d.writing != nil && !job_done(d.writing):
		work_status("Writing both models…", detail)
	case d.run != nil && !d.run.ok:
		work_status(d.run.error, detail, .Error)
	case:
		work_status(problem, detail)
	}
}

@(private = "file")
duo_problem :: proc() -> string {
	d := &app.retarget.duo
	for side in domain.Duo_Side {
		slot := &d.slots[side]
		if strings.trim_space(field_text(&slot.source)) == "" {
			return fmt.tprintf("Slot %s needs a source.", presenters.DUO_SIDE_NAMES[side])
		}
		if !slot.self && strings.trim_space(field_text(&slot.target)) == "" {
			return fmt.tprintf("Slot %s needs a target.", presenters.DUO_SIDE_NAMES[side])
		}
	}
	return ""
}

// What the slots and options ask for.
@(private = "file")
duo_request :: proc(job: ^Job) -> (request: usecases.Duo_Request) {
	d := &app.retarget.duo
	for side in domain.Duo_Side {
		slot := &d.slots[side]
		source := job_text(job, strings.trim_space(field_text(&slot.source)))
		request.slots[side] = {
			source = source,
			track  = slot.track > 0 ? job_text(job, fmt.tprint(slot.track)) : "",
			target = slot.self ? source : job_text(job, strings.trim_space(field_text(&slot.target))),
		}
	}
	request.options = app.retarget.options
	request.duo = d.options
	return
}

@(private = "file")
duo_run_start :: proc() {
	d := &app.retarget.duo
	job_drop(&d.run)
	job := job_new(.Retarget_Duo)
	job.duo_request = duo_request(job)
	job.duo_request.images = true
	job.engine = app.engine
	d.run = job_go(job)
	windows[.Retarget].again = true
}

@(private = "file")
duo_write_start :: proc() {
	d := &app.retarget.duo
	job_drop(&d.writing)
	job := job_new(.Retarget_Duo)
	job.duo_request = duo_request(job)
	if d.append {
		job.duo_request.append = true
	} else {
		if folder := strings.trim_space(field_text(&d.folder)); folder != "" {
			job.duo_request.to = job_text(job, project_folder(folder))
		}
	}
	job.on = true
	job.engine = app.engine
	d.writing, d.noted = job_go(job), false
}

// The job's work: retarget both (on: and write them).
duo_job_run :: proc(job: ^Job, s: usecases.Services) {
	engine := job.engine.? or_else {}
	if job.on {
		job.duo_result, job.error = usecases.retarget_duo(s, job.duo_request, engine.path)
	} else {
		job.duo_setup, _, job.duo_result, job.error = usecases.retarget_duo_solve(s, job.duo_request, engine.path)
	}
	job.ok = job.error == ""
}

// Another project was opened: the characters of the one left stay there. The
// pair shown stays, as the clips it was made from do.
duo_follow :: proc(left: string) {
	d := &app.retarget.duo
	job_drop(&d.writing)
	for &slot in d.slots {
		if usecases.project_holds(app.services, left, strings.trim_space(field_text(&slot.target))) {
			field_set(&slot.target, "")
		}
	}
}

// A file chosen in the dialog goes into the field that asked.
duo_dialog_answer :: proc(path: string) {
	d := &app.retarget.duo
	if d.asking != nil {
		field_set(d.asking, path)
		d.asking = nil
	}
}

@(private = "file")
duo_poll :: proc() {
	d := &app.retarget.duo
	// A VMDL outside the install finds its content through it: wait for it.
	if d.pending && app.engine != nil {
		d.pending = false
		duo_run_start()
	}
	if d.run != nil && job_done(d.run) && d.run.ok && d.run != d.shown {
		job_drop(&d.shown)
		d.shown, d.run = d.run, nil
		d.time = shot.time
	}
	if job_done(d.writing) && !d.noted {
		d.noted = true
		for slot in d.writing.duo_result.slots {
			if d.writing.ok {
				project_model_wrote(slot.model, bones = true)
			}
		}
	}
	// Each source is read once it is typed or chosen, for its characters.
	for side in domain.Duo_Side {
		path := strings.trim_space(field_text(&d.slots[side].source))
		if path != d.opened[side] && (d.opening[side] == nil || job_done(d.opening[side])) {
			d.opened[side] = strings.clone(path, ui.ctx.allocator)
			job_drop(&d.opening[side])
			d.tracks[side] = nil
			if path != "" {
				job := job_new(.Retarget_Open)
				job.path = job_text(job, path)
				job.engine = app.engine
				d.opening[side] = job_go(job)
			}
		}
		if job := d.opening[side]; job != nil && job_done(job) && job.ok && d.tracks[side] == nil {
			tracks := domain.skeleton_tracks(job.source.skeleton, context.temp_allocator)
			names := make([]string, len(tracks), ui.ctx.allocator)
			for t, i in tracks {
				names[i] = strings.clone(t.name, ui.ctx.allocator)
			}
			d.tracks[side] = names
		}
	}
	if d.shown != nil && d.view_of != d.shown {
		d.view_of = d.shown
		for side in domain.Duo_Side {
			slot := &d.shown.duo_setup.slots[side]
			view_build(&d.views[side], &slot.onto.source)
			view_frame(&d.views[side], &slot.onto.source, slot.onto.profile)
			d.views[side].pose_time = -1
		}
	}
}

// The body of the window in two-character mode: the slots, the shared
// preview, and the options and output.
duo_body :: proc() {
	d := &app.retarget.duo
	duo_start_ui()
	duo_poll()
	if d.playing && d.shown != nil {
		d.time += 1.0 / 60
		windows[.Retarget].again = true
	}
	work_viewport()
	work_tree_toggle()
	if clay.UI()({layout = {sizing = {grow(), grow()}}}) {
		if !ui.hide_tree {
			duo_left()
		}
		duo_center()
		duo_right()
	}
}

@(private = "file")
duo_left :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("duo-left"))({
		layout = {sizing = {fixed(240), grow()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {right = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		duo_slot_panel(.A)
		divider()
		duo_slot_panel(.B)
		divider()
		duo_output_panel()
	}
}

@(private = "file")
duo_slot_panel :: proc(side: domain.Duo_Side) {
	d := &app.retarget.duo
	slot := &d.slots[side]
	t := ui.theme
	name := presenters.DUO_SIDE_NAMES[side]
	index := u32(side)
	if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
		if row() {
			swatch(duo_color(side), 10)
			label(fmt.tprintf("Character %s", name), t.text, SIZE_BODY, .Semibold, .None)
		}
		label("Source", t.text_muted, SIZE_SMALL, wrap = .None)
		if row() {
			_ = field(fmt.tprintf("duo-source-%s", name), &slot.source, "Animation file", path = true)
			if button(fmt.tprintf("duo-open-source-%s", name), "Open…", index = index) {
				d.asking = &slot.source
				dialog_open_file(.Retarget_Duo_File)
			}
		}
		job := d.opening[side]
		switch {
		case job != nil && !job_done(job):
			muted("Reading…", SIZE_SMALL)
		case job != nil && !job.ok:
			label(job.error, t.error, SIZE_SMALL)
		case len(d.tracks[side]) > 1:
			label("Character in the file", t.text_muted, SIZE_SMALL, wrap = .None)
			choices := d.tracks[side]
			slot.track = clamp(slot.track, 0, len(choices) - 1)
			for choice, i in choices {
				id := clay.ID(fmt.tprintf("duo-track-%s", name), u32(i))
				focused := focusable(id)
				if clicked(id) || focused && (key_pressed(sdl.K_SPACE) || key_pressed(sdl.K_RETURN)) {
					focus_on(id)
					slot.track = i
				}
				if clay.UI(id)(list_row(id, i == slot.track)) {
					radio(i == slot.track)
					label(elide(choice, .Regular, pxu(SIZE_SMALL), px(164)), t.text, SIZE_SMALL, wrap = .None)
				}
			}
		case job != nil:
			muted(fmt.tprintf("%s, %d clip(s)", filepath.base(job.path), len(job.source.clips)), SIZE_SMALL)
		}
		if row() {
			_ = toggle(fmt.tprintf("duo-self-%s", name), &slot.self, index = index)
			label("Keep original motion", t.text, SIZE_SMALL, wrap = .None)
		}
		if !slot.self {
			label("Target", t.text_muted, SIZE_SMALL, wrap = .None)
			if row() {
				_ = field(fmt.tprintf("duo-target-%s", name), &slot.target, "Target VMDL", path = true)
				if button(fmt.tprintf("duo-open-target-%s", name), "Open…", index = index + 2) {
					d.asking = &slot.target
					dialog_open_file(.Retarget_Duo_File)
				}
			}
			if model := model_list_menu(.Retarget_Model, fmt.tprintf("duo-models-%s", name), "In this project", 208); model != nil {
				field_set(&slot.target, model.path)
			}
			if targets := app.retarget.targets; targets != nil && job_done(targets) && len(targets.armatures) > 0 {
				if column(SPACE_1) {
					for a, i in targets.armatures {
						if link(fmt.tprintf("duo-armature-%s", name), a.name, index = u32(i), size = SIZE_SMALL) {
							field_set(&slot.target, a.path)
						}
					}
				}
			}
		}
	}
}

@(private = "file")
duo_output_panel :: proc() {
	d := &app.retarget.duo
	t := ui.theme
	if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom}}) {
		label("Output", t.text, SIZE_BODY, .Semibold, .None)
		mode := d.append ? 1 : 0
		if segmented("duo-output", {"New models", "Add to targets"}, &mode) {
			d.append = mode == 1
		}
		if !d.append {
			label("Output folder", t.text_muted, SIZE_SMALL, wrap = .None)
			_ = field("duo-folder", &d.folder, "animations/duo", path = true)
			if folder := strings.trim_space(field_text(&d.folder)); folder != "" && project_folder(folder) != folder {
				path_line("duo-output-path", project_folder(folder), t.text_muted)
			}
		} else {
			muted("Each clip is added to its target's VMDL (backed up first), under one name free in both.", SIZE_SMALL)
		}
		writing := d.writing != nil && !job_done(d.writing)
		if button("duo-write", writing ? "Writing…" : "Write both", enabled = !writing && duo_problem() == "") {
			duo_write_start()
		}
		if w := d.writing; w != nil && job_done(w) {
			if !w.ok {
				label(break_long_words(w.error, .Regular, pxu(SIZE_SMALL), px(224)), t.error, SIZE_SMALL)
			} else {
				for side in domain.Duo_Side {
					r := w.duo_result.slots[side]
					for c in r.written.clips {
						muted(fmt.tprintf("%s: %s in %s", presenters.DUO_SIDE_NAMES[side], c.name, filepath.base(r.model)), SIZE_SMALL)
					}
				}
			}
		}
	}
}

@(private = "file")
duo_right :: proc() {
	t := ui.theme
	if clay.UI(clay.ID("duo-right"))({
		layout = {sizing = {fixed(280), grow()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {left = 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		duo_settings()
	}
}

// The shared world, the contacts and mode, and the report.
@(private = "file")
duo_settings :: proc() {
	d := &app.retarget.duo
	if row() {
		option_label("Show help", true)
		_ = toggle("duo-help", &d.help)
	}
	if disclosure("duo-world", "Shared world", &d.closed[0]) {
		if row() {
			option_label("Own offsets", true)
			_ = toggle("duo-own-offsets", &d.options.world.own_offsets)
		}
		duo_numbers({.World_Scale})
	}
	if disclosure("duo-contacts", "Contacts", &d.closed[1]) {
		mode := int(d.options.mode)
		if segmented("duo-mode-choice", {"Auto", "Points", "Mesh"}, &mode) {
			d.options.mode = domain.Duo_Mode(mode)
		}
		if d.help {
			muted("Auto uses points for a few short contacts and a mesh for long or frequent ones.", SIZE_SMALL)
		}
		duo_numbers({.Contact_Near, .Contact_Speed, .Point_Max_Seconds})
	}
	if disclosure("duo-point", "Point goals", &d.closed[2]) {
		duo_numbers({.Point_Blend, .Max_Lean, .Max_Shift})
	}
	if disclosure("duo-mesh", "Interaction mesh", &d.closed[3]) {
		duo_numbers({.Mesh_Acceleration, .Mesh_Bones})
	}
	if disclosure("duo-result", "Result", &d.closed[4]) {
		duo_report()
	}
}

// Number fields for some of the options.
@(private = "file")
duo_numbers :: proc(which: bit_set[Duo_Number]) {
	d := &app.retarget.duo
	for n in which {
		spec := DUO_NUMBERS[n]
		value := duo_value(&d.options, n)
		if row() {
			option_label(spec.label, true)
			step: f32 = n == .Contact_Near ? 0.001 : (n == .Max_Lean ? 1 : 0.01)
			_ = scrub("duo-number", "", value, step, spec.low, spec.high, u32(n))
		}
		if d.help {
			muted(spec.help, SIZE_SMALL)
		}
	}
}

// What the last retarget found.
@(private = "file")
duo_report :: proc() {
	d := &app.retarget.duo
	t := ui.theme
	if d.run != nil && !job_done(d.run) {
		muted("Retargeting both characters…", SIZE_SMALL)
	}
	if d.run != nil && job_done(d.run) && !d.run.ok {
		label(d.run.error, t.error, SIZE_SMALL)
	}
	job := d.shown
	if job == nil {
		if d.run != nil {
			return
		}
		muted("Choose both slots and press Retarget both.", SIZE_SMALL)
		return
	}
	r := job.duo_result
	w := r.report.world
	rows := [][]string {
		{"Frames", fmt.tprintf("%d at %.0f fps", r.frames, r.fps)},
		{"Shared scale", fmt.tprintf("%.3f", w.scale)},
		{"Root scales", fmt.tprintf("A %.3f, B %.3f", w.root_scales[.A], w.root_scales[.B])},
		{"Hips moved", fmt.tprintf("A %.2f, B %.2f", w.moved[.A], w.moved[.B])},
		{"Solve", fmt.tprintf("%.0f ms (setup %.0f ms)", r.solve_seconds * 1000, r.setup_seconds * 1000)},
	}
	key_values(rows, label_width = 96)
	m := r.report
	mode := m.mode == .Mesh ? "Interaction mesh" : "Point contacts"
	key_values([][]string{
		{"Contacts", fmt.tprint(len(m.contacts))},
		{"Mode", fmt.tprintf("%s%s", mode, m.chosen ? " (auto)" : "")},
		{"Contact miss", fmt.tprintf("%.3f -> %.3f", m.point.miss_before, m.point.miss_after)},
		{"Hands inside", fmt.tprintf("%d -> %d frames", m.check_before.penetrating, m.check.penetrating)},
	}, label_width = 96)
	for side in domain.Duo_Side {
		slot := r.slots[side]
		report := r.report.slots[side]
		name := presenters.DUO_SIDE_NAMES[side]
		if slot.identity {
			muted(fmt.tprintf("%s: onto itself, unchanged", name), SIZE_SMALL)
		} else if .Final_Check in report.passes_run {
			c := report.check
			muted(fmt.tprintf("%s: %d of %d frames penetrate after the passes", name, c.penetrating, c.frames), SIZE_SMALL)
		}
	}
}

@(private = "file")
duo_color :: proc(side: domain.Duo_Side) -> clay.Color {
	t := ui.theme
	return side == .A ? t.accent_text : t.bones[.Trunk]
}

@(private = "file")
duo_center :: proc() {
	d := &app.retarget.duo
	t := ui.theme
	if clay.UI()({layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom}}) {
		if clay.UI()({
			layout = {sizing = {grow(), fixed(36)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
			backgroundColor = t.surface,
			border = {color = t.divider, width = {bottom = 1}},
		}) {
			angle := int(d.camera.angle)
			if segmented("duo-angle", {"Front", "Side", "Orbit"}, &angle) {
				d.camera.angle = View_Angle(angle)
			}
			_ = checkbox("duo-show-mesh", &d.camera.show_mesh)
			label("Mesh", t.text, SIZE_SMALL, wrap = .None)
			_ = checkbox("duo-show-bones", &d.camera.show_bones)
			label("Bones", t.text, SIZE_SMALL, wrap = .None)
		}
		canvas := clay.ID("duo-canvas")
		duo_input(canvas)
		duo_pose()
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Duo_Draw{}
		if clay.UI(clay.ID("duo-viewport"))({
			layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
			backgroundColor = t.viewport,
			clip = {horizontal = true, vertical = true},
		}) {
			if clay.UI(canvas)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
				if d.shown == nil {
					if clay.UI()({layout = {sizing = {fit(), fit()}}, floating = {attachTo = .Parent, attachment = {element = .CenterCenter, parent = .CenterCenter}}}) {
						muted(d.run != nil && !job_done(d.run) ? "Retargeting…" : "No duo preview")
					}
				}
			}
		}
		if clay.UI()({
			layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
			backgroundColor = t.surface,
		}) {
			duo_timeline()
		}
	}
}

@(private = "file")
duo_input :: proc(canvas: clay.ElementId) {
	camera := &app.retarget.duo.camera
	over := hovered(canvas)
	if over && ui.wheel.y != 0 {
		camera.zoom = clamp(camera.zoom * math.pow(1.15, ui.wheel.y), 0.2, 8)
		ui.wheel = {}
	}
	if ui.pressed && over {
		camera.dragging, camera.moved = true, false
		camera.press, camera.last = ui.pointer, ui.pointer
	}
	if camera.dragging && ui.down {
		if linalg.length(ui.pointer - camera.press) > px(4) && !camera.moved {
			camera.moved = true
			switch camera.angle {
			case .Front:
				camera.yaw, camera.pitch = 0, 0
			case .Side:
				camera.yaw, camera.pitch = math.PI / 2, 0
			case .Free:
			}
			camera.angle = .Free
		}
		if camera.moved {
			delta := ui.pointer - camera.last
			camera.yaw += delta.x * 0.01
			camera.pitch = clamp(camera.pitch + delta.y * 0.01, -1.45, 1.45)
		}
		camera.last = ui.pointer
	}
	if ui.released {
		camera.dragging, camera.moved = false, false
	}
}

// The frame shown and how many there are.
@(private = "file")
duo_frame_at :: proc() -> (frame, frames: int, fps: f32) {
	d := &app.retarget.duo
	if d.shown == nil {
		return
	}
	r := d.shown.duo_result
	frames, fps = r.frames, r.fps > 0 ? r.fps : 30
	if frames == 0 {
		return
	}
	duration := f32(frames) / fps
	d.time = math.mod(max(d.time, 0), duration)
	return min(int(d.time * fps), frames - 1), frames, fps
}

// Both characters posed at the time shown.
@(private = "file")
duo_pose :: proc() {
	d := &app.retarget.duo
	if d.shown == nil || d.view_of != d.shown {
		return
	}
	for side in domain.Duo_Side {
		view := &d.views[side]
		clip := d.shown.duo_result.slots[side].clip
		if view.source == nil || clip.bone_count != len(view.source.skeleton.bones) || clip.frames == 0 || view.pose_time == d.time {
			continue
		}
		view.pose_time = d.time
		view.posed = true
		view.pose_version += 1
		domain.clip_pose(clip, d.time, view.local)
		pose_world(view, view.source.skeleton.bones)
		view_skin(view)
	}
}

@(private = "file")
duo_timeline :: proc() {
	d := &app.retarget.duo
	t := ui.theme
	frame, frames, fps := duo_frame_at()
	if row() {
		if button("duo-play", d.playing ? "Pause" : "Play", enabled = frames > 0) {
			d.playing = !d.playing
		}
		bar := clay.ID("duo-scrub")
		if frames > 0 && ui.down && hovered(bar) {
			if data := clay.GetElementData(bar); data.found && data.boundingBox.width > 0 {
				f := clamp((ui.pointer.x - data.boundingBox.x) / data.boundingBox.width, 0, 1)
				d.time = f * f32(frames - 1) / fps
				d.playing = false
			}
		}
		fraction := frames > 0 ? f32(frame) / f32(max(frames - 1, 1)) : 0
		if clay.UI(bar)({layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, childAlignment = {y = .Center}}}) {
			if clay.UI()({layout = {sizing = {grow(), fixed(4)}}, backgroundColor = t.border, cornerRadius = clay.CornerRadiusAll(px(2))}) {
				if clay.UI()({layout = {sizing = {clay.SizingPercent(fraction), grow()}}, backgroundColor = t.accent, cornerRadius = clay.CornerRadiusAll(px(2))}) {}
			}
		}
		label(fmt.tprintf("%d / %d", frame + 1, frames), t.text_muted, SIZE_SMALL, .Mono, .None)
	}
	duo_contact_rows(frame, frames)
}

// The contacts on the timeline: one row each, a bar over its frames, lit
// while the frame shown is in it.
@(private = "file")
duo_contact_rows :: proc(frame, frames: int) {
	d := &app.retarget.duo
	t := ui.theme
	if d.shown == nil || frames == 0 {
		return
	}
	contacts := d.shown.duo_result.report.contacts
	if len(contacts) == 0 {
		muted("No contact between the two on the source.", SIZE_SMALL)
		return
	}
	for c, i in contacts[:min(len(contacts), 8)] {
		if row() {
			on := frame >= c.first && frame <= c.last
			if clay.UI()({layout = {sizing = {fixed(220), fit()}}}) {
				label(fmt.tprintf("A %s · B %s", domain.DUO_PART_NAMES[c.a], domain.DUO_PART_NAMES[c.b]), on ? t.text : t.text_muted, SIZE_SMALL, wrap = .None)
			}
			id := clay.ID("duo-contact-row", u32(i))
			if clicked(id) {
				d.time = f32(c.first) / max(d.shown.duo_result.fps, 1)
				d.playing = false
			}
			if clay.UI(id)({layout = {sizing = {grow(), fixed(12)}}, backgroundColor = hovered(id) ? t.hover : t.raised}) {
				if clay.UI()({layout = {sizing = {clay.SizingPercent(f32(c.first) / f32(frames)), grow()}}}) {}
				if clay.UI()({layout = {sizing = {clay.SizingPercent(f32(c.last - c.first + 1) / f32(frames)), grow()}}, backgroundColor = on ? t.warning : t.accent, cornerRadius = clay.CornerRadiusAll(px(2))}) {}
			}
		}
	}
	if len(contacts) > 8 {
		muted(fmt.tprintf("and %d more", len(contacts) - 8), SIZE_SMALL)
	}
}

// The preview's image: both meshes rasterized into one image (one depth
// buffer, so each hides the other where it is in front), and drawn.
@(private = "file")
Duo_Canvas :: struct {
	pool:      raster.Pool,
	started:   bool,
	target:    raster.Target,
	texture:   ^sdl.Texture,
	width:     int,
	height:    int,
	// Both views' vertices, triangles and materials, one after the other.
	built_for: ^Job,
	screen:    [][3]f32,
	lit:       [][4]f32,
	uvs:       [][2]f32,
	triangles: [][3]i32,
	material:  []u16,
	materials: []raster.Material,
}

@(private = "file")
duo_canvas: Duo_Canvas

duo_release :: proc() {
	d := &app.retarget.duo
	job_drop(&d.run)
	job_drop(&d.shown)
	job_drop(&d.writing)
	for side in domain.Duo_Side {
		job_drop(&d.opening[side])
		virtual.arena_destroy(&d.views[side].arena)
	}
	if duo_canvas.started {
		raster.pool_destroy(&duo_canvas.pool)
	}
	if duo_canvas.texture != nil {
		sdl.DestroyTexture(duo_canvas.texture)
	}
	duo_canvas = {}
}

// Draws both characters in one world: the floor, both meshes, both skeletons.
duo_draw :: proc(box: clay.BoundingBox, _: Duo_Draw) {
	d := &app.retarget.duo
	if d.shown == nil || d.view_of != d.shown || box.width <= 0 || box.height <= 0 {
		return
	}
	a, b := &d.views[.A], &d.views[.B]
	if a.source == nil || b.source == nil {
		return
	}
	t := ui.theme
	rows := camera_rows(a, d.camera)
	// The camera looks at the point between both hips and fits both bodies.
	hips: [domain.Duo_Side][3]f32
	for side in domain.Duo_Side {
		slot := &d.shown.duo_setup.slots[side]
		h := domain.duo_hips(slot.onto.mapping, slot.onto.profile)
		view := &d.views[side]
		hips[side] = h >= 0 && h < len(view.joints) ? view.joints[h] : view.center
	}
	look := (hips[.A] + hips[.B]) / 2
	up := a.up
	look = look - up * linalg.dot(look, up) + up * linalg.dot(a.center, up)
	apart := hips[.B] - hips[.A]
	across := abs(linalg.dot(rows[0], apart)) / 2 + max(a.half.x, b.half.x, a.half.y, b.half.y)
	height := max(a.height, b.height)
	scale := min(box.height * 0.8 / height, box.width * 0.45 / max(across, 1e-3)) * d.camera.zoom
	origin := [2]f32{box.x + box.width / 2, box.y + box.height / 2}
	a.look = look
	draw_floor(a, rows, origin, scale, to_fcolor(t.floor))
	if d.camera.show_mesh {
		duo_render(box, rows, origin, scale, look, t.mesh)
	}
	if d.camera.show_bones {
		for side in domain.Duo_Side {
			duo_skeleton(side, rows, origin, scale, look)
		}
	}
	studio_axes(box, rows)
	studio_mesh_stats(box, len(a.triangles) + len(b.triangles))
}

@(private = "file")
duo_render :: proc(box: clay.BoundingBox, rows: [3][3]f32, origin: [2]f32, scale: f32, look: [3]f32, plain: clay.Color) {
	d := &app.retarget.duo
	c := &duo_canvas
	if !c.started {
		raster.pool_init(&c.pool)
		c.started = true
	}
	views := [2]^Rig_View{&d.views[.A], &d.views[.B]}
	if c.built_for != d.shown {
		c.built_for = d.shown
		delete(c.screen)
		delete(c.lit)
		delete(c.uvs)
		delete(c.triangles)
		delete(c.material)
		delete(c.materials)
		vertices, triangles, materials := 0, 0, 0
		for v in views {
			vertices += len(v.positions)
			triangles += len(v.triangles)
			materials += len(v.materials)
		}
		c.screen = make([][3]f32, vertices)
		c.lit = make([][4]f32, vertices)
		c.uvs = make([][2]f32, vertices)
		c.triangles = make([][3]i32, triangles)
		c.material = make([]u16, triangles)
		c.materials = make([]raster.Material, materials)
		base, tri, mat := 0, 0, 0
		for v in views {
			copy(c.uvs[base:], v.uvs)
			for x, i in v.triangles {
				c.triangles[tri + i] = x + i32(base)
				c.material[tri + i] = v.triangle_material[i] + u16(mat)
			}
			copy(c.materials[mat:], v.materials)
			base += len(v.positions)
			tri += len(v.triangles)
			mat += len(v.materials)
		}
	}
	width, height := int(math.ceil(box.width)), int(math.ceil(box.height))
	if width != c.width || height != c.height || c.texture == nil {
		if c.texture != nil {
			sdl.DestroyTexture(c.texture)
		}
		c.texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STREAMING, i32(width), i32(height))
		if c.texture == nil {
			return
		}
		_ = sdl.SetTextureBlendMode(c.texture, sdl.BLENDMODE_BLEND_PREMULTIPLIED)
		delete(c.target.color)
		delete(c.target.depth)
		c.width, c.height = width, height
		c.target = {width = width, height = height, color = make([]u32, width * height), depth = make([]f32, width * height)}
	}
	corner := [2]f32{box.x, box.y}
	base := 0
	for v, k in views {
		tinted := [4]f32{srgb_to_linear(plain.r / 255), srgb_to_linear(plain.g / 255), srgb_to_linear(plain.b / 255), 1}
		// Each character's plain body takes its slot's colour.
		side_color := duo_color(domain.Duo_Side(k))
		side_tint := [4]f32{srgb_to_linear(side_color.r / 255), srgb_to_linear(side_color.g / 255), srgb_to_linear(side_color.b / 255), 1}
		for p, i in v.positions {
			s, depth := project(rows, origin, scale, look, p)
			s -= corner
			c.screen[base + i] = {s.x, s.y, depth}
			n := v.normals[i]
			facing := [3]f32{linalg.dot(rows[0], n), linalg.dot(rows[1], n), linalg.dot(rows[2], n)}
			if v.two_sided[i] && facing.z < 0 {
				facing = -facing
			}
			tint := v.tints[i]
			if tint.r < 0 {
				tint = v.stand_in ? side_tint : linalg.lerp(tinted, side_tint, 0.35)
			}
			c.lit[base + i] = studio_light(facing, tint)
		}
		base += len(v.positions)
	}
	c.target.wire = ui.wireframe ? 0.6 * ui.scale : 0
	raster.draw(&c.pool, c.target, {screen = c.screen, uv = c.uvs, color = c.lit, triangles = c.triangles, material = c.material, materials = c.materials})
	_ = sdl.UpdateTexture(c.texture, nil, raw_data(c.target.color), i32(width * 4))
	destination := sdl.FRect{box.x, box.y, f32(width), f32(height)}
	_ = sdl.RenderTexture(ui.renderer, c.texture, nil, &destination)
}

// A character's mapped bones in its slot's colour.
@(private = "file")
duo_skeleton :: proc(side: domain.Duo_Side, rows: [3][3]f32, origin: [2]f32, scale: f32, look: [3]f32) {
	d := &app.retarget.duo
	view := &d.views[side]
	mapping := d.shown.duo_setup.slots[side].onto.mapping
	color := to_fcolor(duo_color(side))
	mapped := make([]bool, len(view.joints), context.temp_allocator)
	for b in mapping.bones {
		if b >= 0 && b < len(mapped) {
			mapped[b] = true
		}
	}
	bones := view.source.skeleton.bones
	for bone, i in bones {
		if bone.parent < 0 || !mapped[i] {
			continue
		}
		p := bone.parent
		for p >= 0 && !mapped[p] {
			p = bones[p].parent
		}
		if p < 0 {
			continue
		}
		a, _ := project(rows, origin, scale, look, view.joints[p])
		b, _ := project(rows, origin, scale, look, view.joints[i])
		stroke(a, b, max(1.5, px(2)), color)
	}
	for m, i in mapped {
		if m {
			at, _ := project(rows, origin, scale, look, view.joints[i])
			disc(at, px(2.5), color)
		}
	}
}

// A screenshot's two-character flags: --duo-a SRC[:TRACK], --duo-a-target,
// --duo-b, --duo-b-target (the source itself with "self").
@(private = "file")
duo_shot: struct {
	sources: [domain.Duo_Side]string,
	targets: [domain.Duo_Side]string,
	mode:    string,
}

duo_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--duo-a":
		duo_shot.sources[.A] = value
	case "--duo-b":
		duo_shot.sources[.B] = value
	case "--duo-a-target":
		duo_shot.targets[.A] = value
	case "--duo-b-target":
		duo_shot.targets[.B] = value
	case "--duo-mode":
		duo_shot.mode = value
	}
}

duo_shot_start :: proc() {
	if duo_shot.sources[.A] == "" {
		return
	}
	d := &app.retarget.duo
	retarget_open_window()
	d.on = true
	duo_start_ui()
	for side in domain.Duo_Side {
		slot := &d.slots[side]
		path, track := duo_split_track(duo_shot.sources[side])
		field_set(&slot.source, path)
		slot.track = track
		if duo_shot.targets[side] == "self" {
			slot.self = true
		} else {
			field_set(&slot.target, duo_shot.targets[side])
		}
	}
	if shot.zoom > 0 {
		d.camera.zoom = shot.zoom
	}
	switch duo_shot.mode {
	case "point":
		d.options.mode = .Point
	case "mesh":
		d.options.mode = .Mesh
	}
	d.pending = duo_problem() == ""
}

@(private = "file")
duo_split_track :: proc(value: string) -> (path: string, track: int) {
	at := strings.last_index_byte(value, ':')
	if at <= 1 {
		return value, 0
	}
	if n, ok := strconv.parse_int(value[at + 1:]); ok {
		return value[:at], n
	}
	return value, 0
}
