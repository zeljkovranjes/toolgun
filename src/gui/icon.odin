package main

import "core:image/png"
import sdl "vendor:sdl3"

// assets/toolgun.svg drawn at 64 px (rsvg-convert -w 64 -h 64), for the title bar
// and the taskbar.
@(private = "file")
ICON_PNG :: #load("../../assets/toolgun-64.png")

// Gives the window toolgun's icon; a window without one is no failure.
set_window_icon :: proc(window: ^sdl.Window) {
	icon, err := png.load_from_bytes(ICON_PNG, {.alpha_add_if_missing}, context.temp_allocator)
	if err != nil || icon.depth != 8 || icon.channels != 4 {
		return
	}
	surface := sdl.CreateSurfaceFrom(i32(icon.width), i32(icon.height), .RGBA32, raw_data(icon.pixels), i32(icon.width * 4))
	if surface == nil {
		return
	}
	defer sdl.DestroySurface(surface)
	_ = sdl.SetWindowIcon(window, surface)
}
