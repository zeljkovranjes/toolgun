// The toolgun window: the same use cases as the CLI, drawn with Clay on SDL3.
package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:time"

import sdl "vendor:sdl3"

import "../adapters"
import "../domain"
import "../usecases"
import clay "../vendor/clay"

USAGE :: `toolgun-gui, the toolgun window

Usage:
  toolgun-gui [FILE.sbproj]
  toolgun-gui --session NAME [--engine DIR] [--tool KEY]
  toolgun-gui --screenshot FILE.png|FILE.bmp [--window NAME] [--size WxH] [--theme dark|light]

The window has the same tools as the toolgun command (toolgun --help).
`

main :: proc() {
	for arg in os.args[1:] {
		if arg == "--help" || arg == "-h" {
			fmt.print(USAGE)
			return
		}
	}
	// The launcher and shared services live for the session. Each tool gets
	// its own arena; frame scratch goes to the temporary allocator.
	domain.rig_cpu_count = os.get_processor_core_count()
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) == nil {
		context.allocator = virtual.arena_allocator(&arena)
	}
	for &w, kind in windows {
		window_init(&w, kind)
	}
	ui = &windows[.Main]
	shot_parse(os.args[1:])
	shot_hints()
	session_parse(os.args[1:])
	if shot.project == "" {
		for i := 0; i < len(os.args[1:]); i += 1 {
			arg := os.args[1 + i]
			if strings.has_prefix(arg, "--") {
				i += 1
				continue
			}
			if strings.has_suffix(strings.to_lower(arg, context.temp_allocator), ".sbproj") {
				shot.project = arg
				break
			}
		}
	}
	// The editor's window for this session is open: it takes the request.
	if session_forward() {
		return
	}

	_ = sdl.SetAppMetadata("toolgun", "", "toolgun")
	_ = sdl.SetHint(sdl.HINT_APP_ID, "toolgun")
	// Count our own windows, including minimized ones. A window-manager
	// close is not a process-wide Quit command.
	_ = sdl.SetHint(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE, "0")
	// SIGTERM and SIGINT end it at once. SDL would make the same Quit of them as
	// the user's, which asks about what is not saved.
	_ = sdl.SetHint(sdl.HINT_NO_SIGNAL_HANDLERS, "1")
	// A click that brings a window forward also counts in it: going from a
	// tool to the project bar takes one. On macOS no program counts it.
	when ODIN_OS != .Darwin {
		_ = sdl.SetHint(sdl.HINT_MOUSE_FOCUS_CLICKTHROUGH, "1")
	}
	if !sdl.Init({.VIDEO, .EVENTS}) {
		fmt.eprintfln("toolgun: SDL could not start: %s", sdl.GetError())
		os.exit(1)
	}
	defer sdl.Quit()
	when ODIN_OS == .Linux {
		sdl.SetX11EventHook(clicks_hook, nil)
		sdl.SetEventFilter(clicks_filter, nil)
	}

	wake_event = sdl.RegisterEvents(1)
	follow_theme()
	clay.SetMaxElementCount(32768)
	text_init()
	if !launcher_open() {
		os.exit(1)
	}

	adapters.memory_return_freed()
	services := adapters.os_services()
	if shot.path == "" {
		usecases.ensure_desktop_entry(services)
		usecases.ensure_project_routing(services)
		usecases.hold_location_write(services)
	}
	app_start(services)
	follow_theme()
	shot_start()
	session_start()
	defer session_end()

	for running := true; running && any_window_open(); {
		// Idle: wait for input. A running job wakes the loop 10 times a second for
		// its busy text, and wakes it when it ends (rules PB5, SW3).
		event: sdl.Event
		busy := app_busy()
		again := false
		for &w in windows {
			again ||= window_shown(&w) && w.again
		}
		got := false
		if again {
			got = sdl.PollEvent(&event)
		} else if busy {
			got = sdl.WaitEventTimeout(&event, 100)
		} else {
			got = sdl.WaitEvent(&event)
		}
		for &w in windows {
			w.dirty ||= w.again || w.busy
			w.again = false
		}
		for ok := got; ok; ok = sdl.PollEvent(&event) {
			running &&= handle_event(&event)
		}

		// Dialogs and install discovery serve tool windows, too.
		if windows[.Main].dirty {
			app_poll()
			if app.self_update.restarting {
				return
			}
			if windows[.Main].window == nil {
				windows[.Main].dirty = false
			}
		}
		// Only a window with something new draws: with vsync on, every window
		// that presents waits for the display.
		for &w in windows {
			if window_shown(&w) && w.dirty {
				window_frame(&w)
			}
		}
		ui = &windows[.Main]
		free_all(context.temp_allocator)
		if shot.path != "" && shot_taken(busy) {
			running = false
		}
	}
}

when ODIN_OS == .Linux {
	@(private = "file")
	clicks: adapters.X11_Clicks

	@(private = "file")
	clicks_hook :: proc "c" (data, event: rawptr) -> bool {
		adapters.x11_clicks_event(&clicks, event)
		return true
	}

	// SDL calls it as it handles the X event the hook saw.
	@(private = "file")
	clicks_filter :: proc "c" (data: rawptr, event: ^sdl.Event) -> bool {
		#partial switch event.type {
		case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
			return !adapters.x11_click_copied(&clicks, event.type == .MOUSE_BUTTON_DOWN, event.button.button)
		}
		return true
	}
}

// Whether a window is on screen, not only open behind another part of its tool.
window_shown :: proc(w: ^Ui) -> bool {
	return w.window != nil && !w.hidden
}

// A minimized window is not raised everywhere. A shot brings none to the front.
window_to_front :: proc(w: ^Ui) {
	if shot.path != "" {
		return
	}
	if .MINIMIZED in sdl.GetWindowFlags(w.window) {
		_ = sdl.RestoreWindow(w.window)
	}
	_ = sdl.RaiseWindow(w.window)
}

@(private = "file")
any_window_open :: proc() -> bool {
	for &w in windows {
		if w.window != nil {
			return true
		}
	}
	return false
}

window_init :: proc(w: ^Ui, kind: Window) {
	w^ = {kind = kind, pointer = {-1, -1}, graphite = kind == .Rigger || kind == .Retarget, ctx = context}
	if kind != .Main {
		w.ctx.allocator = virtual.arena_allocator(&w.arena)
	}
}

launcher_open :: proc() -> bool {
	return window_open(.Main, "toolgun", {shot.width, shot.height}, {720, 480})
}

// Gives the OS window of the part of a tool that is shown to another part of
// it. What the pointer or the keys had begun in the one left ends there.
@(private = "file")
window_hand_over :: proc(from, to: ^Ui, minimum: [2]i32) {
	to.window, to.renderer, to.id, to.hidden = from.window, from.renderer, from.id, false
	to.pointer = from.pointer
	from.hidden = true
	from.pointer = {-1, -1}
	from.down, from.right_down, from.dragging = false, false, false
	if from.text_input {
		_ = sdl.StopTextInput(from.window)
		from.text_input = false
	}
	window_least(to, minimum)
	if shot.window == from.kind {
		shot.window = to.kind
	}
}

// Opens a window, or brings it to the front when it is open (opening again
// focuses it). A part of a tool takes the window its tool has open.
window_open :: proc(kind: Window, title: cstring, size, minimum: [2]i32) -> bool {
	w := &windows[kind]
	if other := tool_window_beside(kind); other != nil {
		window_hand_over(other, w, minimum)
	}
	if w.window != nil {
		window_to_front(w)
	} else if !window_create(w, title, size, minimum) {
		return false
	}
	w.theme = windows[.Main].theme
	// Measuring a new scale and Initialize make another context current; the
	// window whose frame is being built keeps its own.
	current := clay.GetCurrentContext()
	measure_window(w)
	if w.clay == nil {
		context.allocator = w.ctx.allocator
		w.typed = strings.builder_make()
		memory := make([]u8, clay.MinMemorySize())
		w.clay = clay.Initialize(clay.CreateArenaWithCapacityAndMemory(uint(len(memory)), raw_data(memory)), {w.width, w.height}, {handler = clay_error})
		text_measure_attach()
	}
	if current != nil {
		clay.SetCurrentContext(current)
	}
	w.last_frame = sdl.GetTicks()
	w.again = true
	return true
}

@(private = "file")
window_create :: proc(w: ^Ui, title: cstring, size, minimum: [2]i32) -> bool {
	flags := sdl.WINDOW_RESIZABLE + sdl.WINDOW_HIGH_PIXEL_DENSITY
	if shot.path != "" {
		flags += sdl.WINDOW_NOT_FOCUSABLE
	}
	w.window = sdl.CreateWindow(title, size.x, size.y, flags)
	if w.window == nil {
		fmt.eprintfln("toolgun: no window: %s", sdl.GetError())
		return false
	}
	window_least(w, minimum)
	set_window_icon(w.window)
	w.renderer = sdl.CreateRenderer(w.window, nil)
	if w.renderer == nil {
		fmt.eprintfln("toolgun: no renderer: %s", sdl.GetError())
		sdl.DestroyWindow(w.window)
		w.window = nil
		return false
	}
	_ = sdl.SetRenderVSync(w.renderer, 1)
	// Translucent fills (the dimmed screen under a window) blend with what is under them.
	_ = sdl.SetRenderDrawBlendMode(w.renderer, sdl.BLENDMODE_BLEND)
	w.id = sdl.GetWindowID(w.window)
	return true
}

// Both close paths run outside Clay layout. Retire only this tool's work, every
// part of it, and release its textures before destroying their renderer.
window_close :: proc(kind: Window) {
	window, renderer := windows[kind].window, windows[kind].renderer
	if window == nil {
		return
	}
	for &w in windows {
		if w.window == window {
			window_retire(&w)
		}
	}
	sdl.DestroyRenderer(renderer)
	sdl.DestroyWindow(window)
}

@(private = "file")
window_retire :: proc(w: ^Ui) {
	kind := w.kind
	context = w.ctx
	w.closing = 0
	if app.quitting == kind {
		app.quitting = nil
	}
	switch kind {
	case .Main:
	case .Retarget:
		retarget_window_closed()
	case .Rigger:
		rigger_window_closed()
	case .Arm:
		arm_window_closed()
	case .Anim_Check:
		anim_check_window_closed()
	case .Weapon:
		weapon_window_closed()
	case .Hold:
		hold_window_closed()
	case .Send:
		send_window_closed()
	case .Ragdoll:
		ragdoll_window_closed()
	case .Sway:
		sway_window_closed()
	case .Lod:
		lod_window_closed()
	case .Gibs:
		gibs_window_closed()
	case .Motion:
		motion_window_closed()
	case .Converter:
		converter_window_closed()
	case .Material:
		material_window_closed()
	case .Unity:
		unity_window_closed()
	case .Unreal:
		unreal_window_closed()
	case .Godot:
		godot_window_closed()
	case .Asset_Check:
		asset_check_window_closed()
	case .Shader:
		shader_window_closed()
	case .Face:
		face_window_closed()
	case .Publish:
		publish_window_closed()
	}
	model_lists_release(kind)
	if w.text_input {
		_ = sdl.StopTextInput(w.window)
		w.text_input = false
	}
	// The next time it opens, its sections take their saved state again.
	clear(&w.folds)
	if w.atlas != nil {
		sdl.DestroyTexture(w.atlas)
		w.atlas = nil
	}
	w.window, w.renderer, w.id = nil, nil, 0
	if kind != .Main {
		if clay.GetCurrentContext() == w.clay {
			clay.SetCurrentContext(windows[.Main].clay)
		}
		context = windows[.Main].ctx
		virtual.arena_destroy(&w.arena)
		window_init(w, kind)
		windows[.Main].again = true
		return
	}
	w.down, w.right_down, w.pressed, w.released, w.dragging, w.focus = false, false, false, false, false, 0
	w.scrubbing, w.work.editing, w.work.dock_dragging = 0, 0, false
	w.pointer, w.wheel = {-1, -1}, {}
	clear(&w.keys)
	strings.builder_reset(&w.typed)
}

// The window an event is for. Shot input carries no window: it goes to the
// window being shot.
@(private = "file")
event_window :: proc(event: ^sdl.Event) -> ^Ui {
	id: sdl.WindowID
	#partial switch event.type {
	case .MOUSE_MOTION:
		id = event.motion.windowID
	case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
		id = event.button.windowID
	case .MOUSE_WHEEL:
		id = event.wheel.windowID
	case .KEY_DOWN, .KEY_UP:
		id = event.key.windowID
	case .TEXT_INPUT:
		id = event.text.windowID
	case .DROP_BEGIN, .DROP_POSITION, .DROP_FILE, .DROP_TEXT, .DROP_COMPLETE:
		id = event.drop.windowID
	case:
		if event.type < .WINDOW_FIRST || event.type > .WINDOW_LAST {
			return nil
		}
		id = event.window.windowID
	}
	if id == 0 && shot.path != "" {
		return &windows[shot.window]
	}
	for &w in windows {
		if window_shown(&w) && w.id == id {
			return &w
		}
	}
	return nil
}

handle_event :: proc(event: ^sdl.Event) -> (keep_running: bool) {
	#partial switch event.type {
	case .QUIT:
		if quit_waits() {
			return true
		}
		// A download in progress is cancelled and its folder removed first.
		return toolgun_update_leave(true)
	case .SYSTEM_THEME_CHANGED:
		follow_theme()
		return true
	}
	if event.type == sdl.EventType(wake_event) {
		for &w in windows {
			w.dirty = true
		}
		session_poll()
		return true
	}
	w := event_window(event)
	if w == nil || w.window == nil {
		return true
	}
	context = w.ctx
	w.dirty = true
	#partial switch event.type {
	case .WINDOW_CLOSE_REQUESTED:
		if w.kind == .Motion && motion_close_held() {
			return true
		}
		if w.kind != .Main && window_close_waits(w) {
			return true
		}
		if w.kind != .Main || !toolgun_update_leave(false) {
			window_close(w.kind)
		}
	case .WINDOW_MOUSE_LEAVE:
		// What was dragged out of the window ends where it was let go: the
		// pointer goes once a frame has seen that.
		w.left = true
	case .MOUSE_MOTION:
		w.left = false
		w.pointer = {event.motion.x * w.density, event.motion.y * w.density}
	case .MOUSE_BUTTON_DOWN:
		if event.button.button == 1 {
			w.down, w.pressed, w.double, w.keyed = true, true, event.button.clicks >= 2, false
		} else if event.button.button == 3 {
			w.right_down = true
		}
	case .MOUSE_BUTTON_UP:
		if event.button.button == 1 {
			w.down, w.released = false, true
		} else if event.button.button == 3 {
			w.right_down = false
		}
	case .MOUSE_WHEEL:
		w.wheel += {event.wheel.x, event.wheel.y}
	case .KEY_DOWN:
		if w.kind != .Main && event.key.key == sdl.K_W && mods_match(event.key.mod, CTRL) {
			if w.kind == .Motion && motion_close_held() {
				return true
			}
			// A key that is held down closes no window that asks.
			if event.key.repeat || window_close_waits(w) {
				return true
			}
			window_close(w.kind)
			return true
		}
		// A key that is held down presses a button once.
		if event.key.repeat && (event.key.key == sdl.K_RETURN || event.key.key == sdl.K_KP_ENTER || event.key.key == sdl.K_SPACE) {
			return true
		}
		switch event.key.key {
		case sdl.K_TAB, sdl.K_UP, sdl.K_DOWN, sdl.K_LEFT, sdl.K_RIGHT, sdl.K_HOME, sdl.K_END:
			w.keyed = true
		}
		append(&w.keys, Key{key = event.key.key, mod = event.key.mod})
	case .TEXT_INPUT:
		strings.write_string(&w.typed, string(event.text.text))
	case .DROP_BEGIN, .DROP_POSITION:
		if event.type == .DROP_BEGIN {
			clear(&w.drops)
		}
		if event.type == .DROP_POSITION {
			// A drag from outside moves no mouse: what it is over is told here.
			w.pointer = {event.drop.x * w.density, event.drop.y * w.density}
		}
		w.dragging = true
	case .DROP_FILE:
		// Of several files, the last one dropped is opened; a window taking
		// several (the retargeter's batch) reads drops.
		w.dropped = strings.clone_from_cstring(event.drop.data, w.ctx.allocator)
		append(&w.drops, w.dropped)
	case .DROP_COMPLETE:
		w.dragging = false
	case .WINDOW_FOCUS_GAINED:
		// Files may have changed meanwhile, in s&box or by hand.
		model_index_focus()
	case .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_DISPLAY_SCALE_CHANGED:
		measure_window(w)
		// What depends on an element's width has the old one in the next frame.
		w.again = true
	}
	return true
}

follow_theme :: proc() {
	mode := gui_setting("theme")
	theme := mode == "light" || mode == "system" && sdl.GetSystemTheme() == .LIGHT ? LIGHT : DARK
	if shot.theme != nil {
		theme = shot.theme.?
	}
	colorblind = gui_setting("colorblind") == "on"
	if colorblind {
		accessible_palette(&theme)
	}
	show_stats = gui_setting("viewport_stats") == "on"
	show_emission = gui_setting("selection_emission") != "off"
	show_footfalls = gui_setting("footfall_pulses") != "off"
	for &w in windows {
		w.theme = theme
		w.dirty = true
	}
}

// The smallest a window gets, which is more pixels where things are drawn larger.
@(private = "file")
window_least :: proc(w: ^Ui, least: [2]i32) {
	w.least = least
	by := w.scale > 0 && w.density > 0 ? max(w.scale / w.density, 1) : 1
	_ = sdl.SetWindowMinimumSize(w.window, i32(f32(least.x) * by), i32(f32(least.y) * by))
}

@(private = "file")
measure_window :: proc(w: ^Ui) {
	new_scale := sdl.GetWindowDisplayScale(w.window)
	if new_scale <= 0 {
		new_scale = 1
	}
	if shot.scale > 0 {
		new_scale = shot.scale
	}
	if new_scale != w.scale && w.scale != 0 && w.clay != nil {
		clay.SetCurrentContext(w.clay)
		clay.ResetMeasureTextCache()
	}
	w.scale = new_scale
	w.density = sdl.GetWindowPixelDensity(w.window)
	if w.density <= 0 {
		w.density = 1
	}
	window_least(w, w.least)
	width, height: i32
	_ = sdl.GetRenderOutputSize(w.renderer, &width, &height)
	w.width, w.height = f32(width), f32(height)
}

// Declares a window as it is now and has it placed.
lay_out :: proc(w: ^Ui, delta: f32) -> (commands: clay.ClayArray(clay.RenderCommand)) {
	clay.SetCurrentContext(w.clay)
	clay.SetLayoutDimensions({w.width, w.height})
	// The middle of the pixel: on the line between two rows it would be over both.
	clay.SetPointerState(w.pointer + .5, w.down)
	if w.pressed {
		clear(&w.pressed_on)
		over := clay.GetPointerOverIds()
		for id in over.internalArray[:over.length] {
			append(&w.pressed_on, id.id)
		}
	}
	clay.UpdateScrollContainers(false, {}, delta)

	scroll_wheel()
	scroll_bars_drag()
	focus_frame_begin()
	w.text_field = false
	clear(&w.openers)
	clear(&w.openers_off)
	layout_watch_start()
	scroll_bars_begin()
	clay.BeginLayout()
	workspace_frame(delta)
	commands = clay.EndLayout(delta)
	scroll_bars_end()
	layout_watch_stop(commands)
	focus_frame_end()
	pointer_shape_show()
	seek_frame_end()
	return
}

window_frame :: proc(w: ^Ui) {
	ui = w
	context = w.ctx
	now := sdl.GetTicks()
	delta := f32(now - w.last_frame) / 1000
	w.last_frame = now
	w.dirty = false

	began := time.tick_now()
	commands := lay_out(w, delta)
	took := time.tick_since(began)
	// A save that waited for a project has begun by now, or lacks something else.
	if then, waits := app.project.then.?; waits && then == w.kind && app.project.loading == nil {
		app.project.then = nil
	}
	if !w.down {
		w.scrubbing = 0
	}

	// A text field takes text input only while it has the focus, and not once
	// this frame has given the window to another part.
	if w.text_field != w.text_input && !w.hidden {
		w.text_input = w.text_field
		if w.text_input {
			_ = sdl.StartTextInput(w.window)
		} else {
			_ = sdl.StopTextInput(w.window)
		}
	}

	bg := w.theme.background
	_ = sdl.SetRenderDrawColorFloat(w.renderer, bg.r / 255, bg.g / 255, bg.b / 255, 1)
	_ = sdl.RenderClear(w.renderer)
	render(&commands)
	if shot.capture && ui.kind == shot.window {
		layout_report(took)
	}
	shot_capture()
	_ = sdl.RenderPresent(w.renderer)

	// Input of this frame is spent; a click handled late shows next frame.
	if w.pressed || w.released || w.wheel != {} || len(w.keys) > 0 {
		w.again = true
	}
	w.pressed, w.released, w.wheel = false, false, {}
	clear(&w.keys)
	strings.builder_reset(&w.typed)
	if w.left && !w.down {
		w.left, w.again = false, true
		w.pointer = {-1, -1}
	}
}

window_content :: proc() {
	tool_drops_pass()
	model_lists_watch()
	model_lists_ask()
	switch ui.kind {
	case .Main:
		app_frame()
	case .Retarget:
		retarget_frame()
	case .Rigger:
		rigger_frame()
	case .Arm:
		arm_frame()
	case .Anim_Check:
		anim_check_window()
	case .Weapon:
		weapon_frame()
	case .Hold:
		hold_frame()
	case .Send:
		send_frame()
	case .Ragdoll:
		ragdoll_frame()
	case .Sway:
		sway_frame()
	case .Lod:
		lod_frame()
	case .Gibs:
		gibs_frame()
	case .Motion:
		motion_frame()
	case .Converter:
		converter_frame()
	case .Material:
		material_frame()
	case .Unity:
		unity_frame()
	case .Unreal:
		unreal_frame()
	case .Godot:
		godot_frame()
	case .Asset_Check:
		asset_check_frame()
	case .Shader:
		shader_frame()
	case .Face:
		face_frame()
	case .Publish:
		publish_frame()
	}
}

@(private = "file")
clay_error :: proc "c" (error: clay.ErrorData) {
	context = ui.ctx
	fmt.eprintfln("toolgun: layout: %s", string(error.errorText.chars[:error.errorText.length]))
}
