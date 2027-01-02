package main

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

import sdl "vendor:sdl3"

import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Every window with nothing in it: each of its controls is pressed, and each of
// what that opens. Whatever comes must show something and let go by Esc.

// A page of the main window, or a tool.
@(private = "file")
Empty_Place :: union {
	Screen,
	presenters.Tool_Part,
}

@(private = "file")
empty_open :: proc(t: ^testing.T, place: Empty_Place) -> (kind: Window, controls: []u32) {
	for other in Window {
		if other != .Main {
			window_close(other)
		}
	}
	ui = &windows[.Main]
	switch p in place {
	case Screen:
		app.screen, kind = p, .Main
	case presenters.Tool_Part:
		tool_open(p)
		kind = TOOL_WINDOW[p]
	}
	shot.window = kind
	gui_frames(kind, 3)
	if windows[kind].window == nil {
		testing.expectf(t, false, "%v does not open", place)
		return
	}
	return kind, slice.clone(windows[kind].order[:])
}

// A click in the middle of a control, or Enter where it is scrolled out of sight.
@(private = "file")
empty_press :: proc(kind: Window, id: u32) -> (slowest: time.Duration) {
	w := &windows[kind]
	box, there := gui_box(kind, {id = id})
	if x, y := box.x + box.width / 2, box.y + box.height / 2; there && x > 0 && y > 0 && x < w.width && y < w.height && slice.contains(w.order[:], id) {
		event: sdl.Event
		event.type = .MOUSE_MOTION
		event.motion.windowID, event.motion.x, event.motion.y = w.id, x / w.density, y / w.density
		_ = handle_event(&event)
		gui_frames(kind)
		if clay.SetCurrentContext(w.clay); clay.PointerOver({id = id}) {
			for type in ([2]sdl.EventType{.MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP}) {
				event = {}
				event.type = type
				event.button.windowID, event.button.button, event.button.clicks = w.id, 1, 1
				_ = handle_event(&event)
				began := time.tick_now()
				gui_frames(kind)
				slowest = max(slowest, time.tick_since(began))
			}
			return
		}
	}
	w.focus = id
	began := time.tick_now()
	gui_key(kind, sdl.K_RETURN)
	return time.tick_since(began)
}

// What is wrong with what is on the screen now, or "". It looks at the window
// a press may have given the place to.
@(private = "file")
empty_problem :: proc() -> string {
	kind := shot.window
	if windows[kind].window == nil {
		return ""
	}
	gui_frames(kind, 3)
	// The last frame's words are still needed.
	window_frame(&windows[kind])
	if len(windows[kind].order) == 0 {
		return "has nothing to press"
	}
	ui = &windows[kind]
	defer ui = &windows[.Main]
	for f in layout_faults() {
		// A field that is typed in shows the end of a long text.
		if f.kind == .Cut && ui.text_field {
			continue
		}
		return fmt.tprintf("%v: %s", f.kind, f.text)
	}
	nodes := layout_watch.nodes[:]
	for n, i in nodes {
		if n.layer != i || n.seen.width < 1 {
			continue
		}
		says := false
		for &inner in nodes[i:max(n.last, i) + 1] {
			says ||= inner.seen.width > 1 && (inner.is_text && inner.text != "" || inner.drawn || inner.control)
		}
		if !says {
			return fmt.tprintf("opens %s with nothing in it", n.name)
		}
	}
	return ""
}

// Esc, a few times, gives back a window whose controls can be pressed.
@(private = "file")
empty_stuck :: proc(kind: Window, controls: []u32) -> bool {
	if shot.window != kind || windows[kind].window == nil {
		return false
	}
	for _ in 0 ..< 4 {
		gui_key(kind, sdl.K_ESCAPE)
		gui_frames(kind, 2)
		for id in controls {
			if slice.contains(windows[kind].order[:], id) {
				return false
			}
		}
	}
	return true
}

@(test)
every_empty_window_answers :: proc(t: ^testing.T) {
	context = gui_up(t)
	shot.layout = "empty"
	defer {
		shot.layout, shot.window = "", .Main
		gui_down()
	}
	app.services.processes.start = proc(_: []string, _: string, _: []string) -> string {return "A test starts nothing."}
	app.services.processes.run = proc(_: []string, _: string, _: usecases.Line_Handler, _: ^usecases.Progress) -> (int, string) {return 1, "A test starts nothing."}
	places := make([dynamic]Empty_Place)
	for screen in Screen {
		append(&places, screen)
	}
	for part in presenters.Tool_Part {
		if part != .Motion || presenters.MOTIONBRICKS {
			append(&places, part)
		}
	}
	name :: proc(id: u32) -> string {
		return ui_names[id] or_else fmt.tprint(id)
	}
	// Only what one press brings: a list's rows are alike.
	FEW :: 24
	pressed := 0
	for place in places {
		kind, controls := empty_open(t, place)
		if problem := empty_problem(); problem != "" {
			testing.expectf(t, false, "%v, empty: %s", place, problem)
		}
		again :: proc(t: ^testing.T, place: Empty_Place, kind: Window, controls: []u32) {
			if shot.window != kind || windows[kind].window == nil || !slice.equal(windows[kind].order[:], controls) {
				_, _ = empty_open(t, place)
			}
		}
		for id in controls {
			if again(t, place, kind, controls); !slice.contains(windows[kind].order[:], id) {
				continue
			}
			check :: proc(t: ^testing.T, place: Empty_Place, what: string, kind: Window, controls: []u32, took: time.Duration) {
				testing.expectf(t, took < 5 * time.Second, "%v, %s: it stands still for %v", place, what, took)
				if problem := empty_problem(); problem != "" {
					testing.expectf(t, false, "%v, %s: %s", place, what, problem)
				}
				testing.expectf(t, !empty_stuck(kind, controls), "%v, %s: Esc does not get out of it", place, what)
			}
			took := empty_press(kind, id)
			gui_frames(shot.window, 3)
			pressed += 1
			inner := make([dynamic]u32)
			if shot.window == kind && windows[kind].window != nil {
				for other in windows[kind].order {
					if !slice.contains(controls, other) && len(inner) < FEW {
						append(&inner, other)
					}
				}
			}
			check(t, place, name(id), kind, controls, took)
			for other in inner {
				again(t, place, kind, controls)
				_ = empty_press(kind, id)
				gui_frames(kind, 2)
				if !slice.contains(windows[kind].order[:], other) {
					continue
				}
				took = empty_press(kind, other)
				pressed += 1
				check(t, place, strings.concatenate({name(id), " > ", name(other)}, context.temp_allocator), kind, controls, took)
			}
		}
	}
	testing.expectf(t, pressed > 500, "only %d controls were pressed", pressed)
}
