package main

import "core:strings"
import "core:testing"

import sdl "vendor:sdl3"

import "../usecases"
import clay "../vendor/clay"

// What a list, a button or a page still goes by after something else changed.

@(private = "file")
retarget_reading :: proc() -> bool {
	s := &app.retarget
	return s.rigs[.Source].loading != nil || s.rigs[.Target].loading != nil || s.output != nil && !job_done(s.output)
}

// A save's notice is closed; the next save can lie where that one lay.
@(test)
retargeter_reads_the_model_again_after_every_save :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	path := gui_rigged_model()
	retarget_open_window()
	s := &app.retarget
	s.output_mode, s.output_path = .Existing, strings.clone(path)
	saved :: proc(path: string) -> ^Job {
		job := gui_job(.Publish_Connect)
		job.folder = job_text(job, path)
		job.written.vmdl = job.folder
		return gui_job_done(job)
	}
	gui_settle(t, .Retarget, retarget_reading)
	s.writing = saved(path)
	gui_settle(t, .Retarget, retarget_reading)
	first := rawptr(s.writing)
	job_drop(&s.writing)
	for jobs_collect() {}
	again: ^Job
	others := make([dynamic]^Job)
	for _ in 0 ..< 4096 {
		again = saved(path)
		if rawptr(again) == first {
			break
		}
		append(&others, again)
	}
	defer for &job in others {
		job_drop(&job)
	}
	if !testing.expect(t, rawptr(again) == first, "the memory is not used again: the test tests nothing") || !testing.expect(t, s.output != nil) {
		return
	}
	read := s.output.serial
	s.writing = again
	gui_settle(t, .Retarget, retarget_reading)
	testing.expect(t, s.output != nil && s.output.serial != read, "the model is not read again after the second save")
}

// The names say what is taken in the model that is chosen now.
@(test)
planned_names_follow_the_models_clips :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	retarget_open_window()
	retarget_open_source(gui_file("walk.bvh", GUI_BVH))
	s := &app.retarget
	gui_settle(t, .Retarget, retarget_reading)
	shown := s.rigs[.Source].shown
	if !testing.expect(t, shown != nil && len(shown.source.clips) == 1, s.rigs[.Source].error) {
		return
	}
	holds :: proc(name: string) {
		s := &app.retarget
		job := gui_job(.Publish_Connect)
		job.source.clips = make([]usecases.Clip_Info, 1, job_allocator(job))
		job.source.clips[0].name = job_text(job, name)
		job_drop(&s.output)
		s.output = gui_job_done(job)
	}
	s.output_mode, s.output_path = .Existing, "models/body.vmdl"
	holds("idle")
	gui_frames(.Retarget, 2)
	if !testing.expect_value(t, len(s.planned), 1) {
		return
	}
	name := strings.clone(s.planned[0])
	testing.expect(t, !strings.contains(name, "is taken"), name)
	// Another model with as many clips, or the same one after a save.
	holds(name)
	gui_frames(.Retarget, 2)
	testing.expect(t, strings.contains(s.planned[0], "is taken"), s.planned[0])
}

// The wish to save ends when the project is there; it does not wait for what
// else was missing.
@(test)
a_save_does_not_start_by_itself_later :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	path := gui_rigged_model()
	retarget_open_window()
	gui_frames(.Retarget, 2)
	// As after "Choose a project…" and the dialog.
	app.project.then = Window.Retarget
	ui = &windows[.Retarget]
	project_take(strings.concatenate({gui_folder, "/game/game.sbproj"}))
	gui_settle(t, .Main, proc() -> bool {
		project_poll()
		return app.project.loading != nil
	})
	testing.expect(t, project_directory() != "", app.project.message)
	gui_frames(.Retarget, 3)
	testing.expect(t, app.project.then == nil, "the save still waits to start")
	ui = &windows[.Retarget]
	retarget_open_source(path)
	retarget_open_target(path)
	gui_settle(t, .Retarget, retarget_reading)
	gui_frames(.Retarget, 3)
	testing.expect(t, app.retarget.writing == nil, "the save began by itself")

	// With all else there, it goes on once the project is chosen.
	app.project.then = Window.Retarget
	ui = &windows[.Retarget]
	retarget_open_source(gui_file("walk.bvh", GUI_BVH))
	gui_settle(t, .Retarget, retarget_reading)
	testing.expect(t, app.retarget.writing == nil)
	app.project.then = Window.Retarget
	gui_frames(.Retarget)
	testing.expect(t, app.retarget.writing != nil, "the save does not go on by itself")
}

// Two files of one name have bones of their own.
@(test)
arms_keep_files_of_one_name_apart :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	files: [2]string
	for folder, i in ([2]string{"first", "second"}) {
		source := gui_file(strings.concatenate({folder, "/run.bvh"}), GUI_BVH)
		session, problem := usecases.convert_open(app.services, source)
		testing.expect_value(t, problem, "")
		files[i] = strings.concatenate({gui_folder, "/", folder, "/run.fbx"})
		_, problem = usecases.convert_write(app.services, &session, {to = files[i]})
		testing.expect_value(t, problem, "")
	}
	arm_open_window()
	gui_frames(.Arm)
	ui = &windows[.Arm]
	arm_add_files(files[:])
	arm_add_files(files[:1])
	gui_settle(t, .Arm, arm_busy)
	gui_frames(.Arm, 2)
	testing.expect_value(t, len(app.arm.files), 2)
	for i in 0 ..< 2 {
		_, there := gui_box(.Arm, clay.ID("arm-row-mapping", u32(i)))
		testing.expectf(t, there, "file %d of that name has no Bones button", i + 1)
	}
}

// Cmd on a Mac is what Ctrl is elsewhere.
@(test)
cmd_click_ticks_in_a_list :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	gui_materials("sources/house", 3)
	material_open_window()
	ui = &windows[.Material]
	material_add_sources({strings.concatenate({gui_folder, "/sources"})})
	gui_settle(t, .Material, material_busy)
	s := &app.material
	if !testing.expect_value(t, len(s.on), 3) {
		return
	}
	for key in ([2]sdl.Keymod{{.LGUI}, {.LCTRL}}) {
		s.on[1] = false
		gui_frames(.Material)
		sdl.SetModState(key)
		gui_click(t, .Material, clay.ID("material-row", 2))
		sdl.SetModState({})
		testing.expectf(t, s.on[1], "a click with %v does not tick", key)
	}
}

// The skeleton is made on opening, and again after a turn: that is nothing to
// lose by turning it back.
@(test)
rigger_turns_a_character_back :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	path := strings.concatenate({strings.trim_suffix(gui_rigged_model(), ".vmdl"), ".obj"})
	rigger_open_window()
	ui = &windows[.Rigger]
	s := &app.rigger
	s.creature = .Quadruped
	rigger_open_file(path)
	gui_settle(t, .Rigger, rigger_busy)
	if !testing.expect(t, s.wizard != nil, s.load_error) {
		return
	}
	facing := s.facing
	ui = &windows[.Rigger]
	rigger_turn(s.up, .Pos_X)
	gui_settle(t, .Rigger, rigger_busy)
	if s.wizard.rig == nil {
		ui = &windows[.Rigger]
		rigger_run(.Rig)
		gui_settle(t, .Rigger, rigger_busy)
	}
	testing.expect(t, s.wizard.rig != nil, s.work_error)
	testing.expect(t, rigger_can_turn_back(false), "there is no way back")
	gui_key(.Rigger, sdl.K_Z, CTRL)
	gui_settle(t, .Rigger, rigger_busy)
	testing.expect_value(t, s.facing, facing)
	gui_key(.Rigger, sdl.K_Y, CTRL)
	gui_settle(t, .Rigger, rigger_busy)
	testing.expect(t, s.facing == .Pos_X, "it does not turn again")
}

// Every scroll bar is drawn in one place, not by the panel as well.
@(test)
a_movie_panel_draws_no_bar_of_its_own :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	send_open_window()
	w := &windows[.Send]
	given := context
	link: Movie_Link
	bars := 0
	for _ in 0 ..< 3 {
		ui = w
		context = w.ctx
		clay.SetCurrentContext(w.clay)
		clay.SetLayoutDimensions({w.width, w.height})
		clay.BeginLayout()
		if clay.UI(clay.ID("hold-panel"))({layout = {sizing = {fixed(200), fixed(200)}, layoutDirection = .TopToBottom}, clip = {vertical = true, childOffset = clay.GetScrollOffset()}}) {
			if clay.UI()({layout = {sizing = {fixed(100), fixed(900)}}}) {}
		}
		movie_panel_scroll(&link)
		commands := clay.EndLayout(0)
		bars = 0
		for i in 0 ..< commands.length {
			bars += clay.RenderCommandArray_Get(&commands, i).commandType == .Rectangle ? 1 : 0
		}
		context = given
		ui = &windows[.Main]
		free_all(context.temp_allocator)
	}
	testing.expect_value(t, bars, 0)
}
