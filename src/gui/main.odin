// The toolgun window: the same use cases as the CLI, drawn with Clay on SDL3.
package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"

import sdl "vendor:sdl3"

import "../adapters"
import clay "../vendor/clay"

main :: proc() {
	// The window lives until it closes; what it keeps goes in one arena that the
	// exit frees. Each frame's scratch goes to the temporary allocator.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) == nil {
		context.allocator = virtual.arena_allocator(&arena)
	}
	ui.ctx = context
	shot_parse(os.args[1:])

	if !sdl.Init({.VIDEO, .EVENTS}) {
		fmt.eprintfln("toolgun: SDL could not start: %s", sdl.GetError())
		os.exit(1)
	}
	defer sdl.Quit()

	width, height := shot.width, shot.height
	ui.window = sdl.CreateWindow("toolgun", width, height, sdl.WINDOW_RESIZABLE + sdl.WINDOW_HIGH_PIXEL_DENSITY)
	if ui.window == nil {
		fmt.eprintfln("toolgun: no window: %s", sdl.GetError())
		os.exit(1)
	}
	_ = sdl.SetWindowMinimumSize(ui.window, 720, 480)
	set_window_icon(ui.window)
	ui.renderer = sdl.CreateRenderer(ui.window, nil)
	if ui.renderer == nil {
		fmt.eprintfln("toolgun: no renderer: %s", sdl.GetError())
		os.exit(1)
	}
	_ = sdl.SetRenderVSync(ui.renderer, 1)
	// Translucent fills (the dimmed screen under a window) blend with what is under them.
	_ = sdl.SetRenderDrawBlendMode(ui.renderer, sdl.BLENDMODE_BLEND)
	ui.wake_event = sdl.RegisterEvents(1)
	ui.typed = strings.builder_make()
	follow_theme()
	measure_window()

	clay.SetMaxElementCount(32768)
	memory := make([]u8, clay.MinMemorySize())
	clay.Initialize(clay.CreateArenaWithCapacityAndMemory(uint(len(memory)), raw_data(memory)), {ui.width, ui.height}, {handler = clay_error})
	text_init()

	app_start(adapters.os_services())
	shot_start()

	last := sdl.GetTicks()
	for running := true; running; {
		// Idle: wait for input. A running job wakes the loop 10 times a second for
		// its busy text, and wakes it when it ends (rules PB5, SW3).
		event: sdl.Event
		busy := app_busy()
		got := false
		if ui.again {
			got = sdl.PollEvent(&event)
		} else if busy {
			got = sdl.WaitEventTimeout(&event, 100)
		} else {
			got = sdl.WaitEvent(&event)
		}
		ui.again = false
		for ok := got; ok; ok = sdl.PollEvent(&event) {
			running &&= handle_event(&event)
		}

		now := sdl.GetTicks()
		frame(f32(now - last) / 1000)
		last = now
		if shot.path != "" && shot_taken(busy) {
			running = false
		}
	}
}

@(private = "file")
handle_event :: proc(event: ^sdl.Event) -> (keep_running: bool) {
	#partial switch event.type {
	case .QUIT:
		return false
	case .MOUSE_MOTION:
		ui.pointer = {event.motion.x * ui.density, event.motion.y * ui.density}
	case .MOUSE_BUTTON_DOWN:
		if event.button.button == 1 {
			ui.down, ui.pressed = true, true
		}
	case .MOUSE_BUTTON_UP:
		if event.button.button == 1 {
			ui.down, ui.released = false, true
		}
	case .MOUSE_WHEEL:
		ui.wheel += {event.wheel.x, event.wheel.y}
	case .KEY_DOWN:
		append(&ui.keys, Key{key = event.key.key, mod = event.key.mod})
	case .TEXT_INPUT:
		strings.write_string(&ui.typed, string(event.text.text))
	case .DROP_BEGIN, .DROP_POSITION:
		ui.dragging = true
	case .DROP_FILE:
		// Of several files, the last one dropped is opened.
		ui.dropped = strings.clone_from_cstring(event.drop.data, ui.ctx.allocator)
	case .DROP_COMPLETE:
		ui.dragging = false
	case .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_DISPLAY_SCALE_CHANGED:
		measure_window()
	case .SYSTEM_THEME_CHANGED:
		follow_theme()
	}
	return true
}

// The theme follows the OS; unknown means dark (rule CC6).
@(private = "file")
follow_theme :: proc() {
	ui.theme = sdl.GetSystemTheme() == .LIGHT ? LIGHT : DARK
	if shot.theme != nil {
		ui.theme = shot.theme.?
	}
}

@(private = "file")
measure_window :: proc() {
	new_scale := sdl.GetWindowDisplayScale(ui.window)
	if new_scale <= 0 {
		new_scale = 1
	}
	if shot.scale > 0 {
		new_scale = shot.scale
	}
	if new_scale != ui.scale && ui.scale != 0 {
		clay.ResetMeasureTextCache()
	}
	ui.scale = new_scale
	ui.density = sdl.GetWindowPixelDensity(ui.window)
	if ui.density <= 0 {
		ui.density = 1
	}
	w, h: i32
	_ = sdl.GetRenderOutputSize(ui.renderer, &w, &h)
	ui.width, ui.height = f32(w), f32(h)
}

@(private = "file")
frame :: proc(delta: f32) {
	clay.SetLayoutDimensions({ui.width, ui.height})
	clay.SetPointerState(ui.pointer, ui.down)
	clay.UpdateScrollContainers(false, {ui.wheel.x, ui.wheel.y} * px(48), delta)

	focus_frame_begin()
	ui.text_field = false
	clay.BeginLayout()
	app_frame()
	commands := clay.EndLayout(delta)
	focus_frame_end()

	// A text field takes text input only while it has the focus.
	if ui.text_field != ui.text_input {
		ui.text_input = ui.text_field
		if ui.text_input {
			_ = sdl.StartTextInput(ui.window)
		} else {
			_ = sdl.StopTextInput(ui.window)
		}
	}

	bg := ui.theme.background
	_ = sdl.SetRenderDrawColorFloat(ui.renderer, bg.r / 255, bg.g / 255, bg.b / 255, 1)
	_ = sdl.RenderClear(ui.renderer)
	render(&commands)
	shot_capture()
	_ = sdl.RenderPresent(ui.renderer)

	// Input of this frame is spent; a click handled late shows next frame.
	if ui.pressed || ui.released || ui.wheel != {} || len(ui.keys) > 0 {
		ui.again = true
	}
	ui.pressed, ui.released, ui.wheel = false, false, {}
	clear(&ui.keys)
	strings.builder_reset(&ui.typed)
	free_all(context.temp_allocator)
}

@(private = "file")
clay_error :: proc "c" (error: clay.ErrorData) {
	context = ui.ctx
	fmt.eprintfln("toolgun: layout: %s", string(error.errorText.chars[:error.errorText.length]))
}
