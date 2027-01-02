package main

import "core:strings"
import "core:testing"

import sdl "vendor:sdl3"

import "../presenters"
import clay "../vendor/clay"

// Quitting loses what is not saved in every window, so it asks once. Closing
// the main window alone loses nothing.
@(test)
quitting_asks_about_unsaved_changes :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	quit :: proc() -> (runs: bool) {
		event := sdl.Event{type = .QUIT}
		return handle_event(&event)
	}
	path := gui_rigged_model()
	ragdoll_open_window()
	ragdoll_open_file(path)
	gui_settle(t, .Ragdoll, ragdoll_busy)
	if !testing.expect(t, app.ragdoll.fitted, app.ragdoll.fit_error) {
		return
	}
	testing.expect(t, !quit(), "it asks though nothing was changed")
	ui = &windows[.Ragdoll]
	change :: proc() {
		ui = &windows[.Ragdoll]
		context = ui.ctx
		ragdoll_body_set("pelvis", {mass = 9})
		app.ragdoll.changed = true
	}
	change()
	gui_frames(.Ragdoll, 2)
	gui_frames(.Main, 2)
	testing.expect(t, quit(), "it quits with a change that is not saved")
	gui_frames(.Main, 2)
	yes, no := clay.ID("close-ask-close"), clay.ID("close-ask-stay")
	_, there := gui_box(.Main, yes)
	testing.expect(t, there, "the main window does not ask")
	gui_frames(.Ragdoll, 2)
	_, there = gui_box(.Ragdoll, yes)
	testing.expect(t, !there, "it is asked twice")
	testing.expect(t, quit(), "two Quits in a row count as the answer")
	gui_click(t, .Main, no)
	gui_frames(.Main, 2)
	_, there = gui_box(.Main, yes)
	testing.expect(t, !there && app.quitting == nil, "the question stays")

	// Without the main window the tool asks, and it has lost nothing.
	window_close(.Main)
	testing.expect(t, windows[.Ragdoll].window != nil && ragdoll_body_edit("pelvis").mass == 9, "the main window took the tool with it")
	testing.expect(t, quit(), "it quits with a change that is not saved")
	gui_frames(.Ragdoll, 2)
	_, there = gui_box(.Ragdoll, yes)
	testing.expect(t, there, "the tool does not ask")
	windows[.Ragdoll].closing -= ANSWER_AFTER_MS
	testing.expect(t, !quit(), "told twice it does not quit")
	testing.expect_value(t, presenters.quit_question({.Physics}), "Quit Toolgun? What you changed in Physics is not saved.")
	testing.expect_value(t, presenters.quit_question({.Weapon, .Rigger, .Physics}), "Quit Toolgun? What you changed in Weapon, Rigger and Physics is not saved.")
}

// Ctrl+W held down asks, and does not answer itself.
@(test)
a_held_key_closes_no_window_that_asks :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	path := gui_rigged_model()
	ragdoll_open_window()
	ragdoll_open_file(path)
	gui_settle(t, .Ragdoll, ragdoll_busy)
	ui = &windows[.Ragdoll]
	context.allocator = ui.ctx.allocator
	ragdoll_body_set("pelvis", {mass = 9})
	app.ragdoll.changed = true
	gui_frames(.Ragdoll, 2)
	gui_key(.Ragdoll, sdl.K_W, CTRL)
	w := &windows[.Ragdoll]
	testing.expect(t, w.window != nil && w.closing != 0, "it does not ask")
	w.closing -= ANSWER_AFTER_MS
	gui_key(.Ragdoll, sdl.K_W, CTRL, repeat = true)
	testing.expect(t, w.window != nil, "the held key closed it")
	w.closing = sdl.GetTicks()
	gui_key(.Ragdoll, sdl.K_W, CTRL)
	testing.expect(t, w.window != nil, "pressed twice in a row it closed")
	w.closing -= ANSWER_AFTER_MS
	event := sdl.Event{type = .KEY_DOWN}
	event.key.windowID, event.key.key, event.key.mod = w.id, sdl.K_W, CTRL
	_ = handle_event(&event)
	testing.expect(t, w.window == nil, "closed a second time it stays")
}

// Every tool, with a file, closed and opened once more: nothing of the first
// time is read.
@(test)
every_window_opens_again :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	body := gui_rigged_model()
	clip := gui_file("game/Assets/models/walk.bvh", GUI_BVH)
	mesh := strings.concatenate({strings.trim_suffix(body, ".vmdl"), ".obj"})
	busy :: proc() -> bool {
		_ = app_busy()
		for &w in windows {
			if w.busy && w.kind != .Main {
				return true
			}
		}
		return false
	}
	for part in presenters.Tool_Part {
		if part == .Motion {
			continue
		}
		for _ in 0 ..< 2 {
			ui = &windows[.Main]
			tool_open(part)
			kind := TOOL_WINDOW[part]
			if !testing.expectf(t, windows[kind].window != nil, "%v does not open", part) {
				break
			}
			gui_frames(kind, 2)
			for file in ([3]string{mesh, body, clip}) {
				drop: sdl.Event
				drop.type = .DROP_FILE
				drop.drop.windowID, drop.drop.data = windows[kind].id, strings.clone_to_cstring(file)
				_ = handle_event(&drop)
				drop.type = .DROP_COMPLETE
				_ = handle_event(&drop)
				gui_frames(kind, 2)
				gui_settle(t, kind, busy)
			}
			gui_key(kind, sdl.K_K, CTRL)
			gui_type(kind, "ragdoll")
			gui_key(kind, sdl.K_ESCAPE)
			gui_close(kind)
		}
	}
}
