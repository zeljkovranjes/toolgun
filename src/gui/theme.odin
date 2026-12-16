package main

import "core:math"

import "../presenters"

import clay "../vendor/clay"

// The colour tokens of the rulebook's colour system (section 7.1). Screens name
// tokens, never colour values.
Palette :: struct {
	background, surface, raised, hover, border, divider, border_strong:     clay.Color,
	text, text_muted, disabled:                                             clay.Color,
	accent, accent_hover, accent_pressed, on_accent, accent_text:           clay.Color,
	focus, selection:                                                       clay.Color,
	error, warning, success, info:                                          clay.Color,
	error_surface, warning_surface, success_surface, info_surface:          clay.Color,
	// The retargeter's preview: its backdrop and floor, a mesh without a
	// material, an unmapped bone, and mapped bones by the part of the body
	// they move (left cool, right warm).
	viewport, floor, mesh, bone:                                            clay.Color,
	bones:                                                                  [presenters.Role_Group]clay.Color,
}

// sRGB, 0 to 255, as Clay takes colours.
DARK :: Palette {
	background      = {0x0F, 0x11, 0x15, 255},
	surface         = {0x15, 0x18, 0x1E, 255},
	raised          = {0x1D, 0x21, 0x2A, 255},
	hover           = {0x25, 0x2B, 0x36, 255},
	border          = {0x2A, 0x30, 0x3C, 255},
	divider         = {0x1F, 0x24, 0x2E, 255},
	border_strong   = {0x46, 0x50, 0x62, 255},
	text            = {0xE6, 0xEA, 0xF0, 255},
	text_muted      = {0x8B, 0x94, 0xA5, 255},
	disabled        = {0x5A, 0x62, 0x70, 255},
	accent          = {0x2F, 0x81, 0xF7, 255},
	accent_hover    = {0x44, 0x93, 0xF8, 255},
	accent_pressed  = {0x24, 0x72, 0xEB, 255},
	on_accent       = {0x05, 0x0A, 0x10, 255},
	accent_text     = {0x77, 0xB2, 0xFF, 255},
	focus           = {0x8C, 0xC3, 0xFF, 255},
	selection       = {0x2F, 0x81, 0xF7, 36},
	error           = {0xF8, 0x51, 0x49, 255},
	warning         = {0xD2, 0x99, 0x22, 255},
	success         = {0x3F, 0xB9, 0x50, 255},
	info            = {0x77, 0xB2, 0xFF, 255},
	error_surface   = {0x33, 0x1D, 0x22, 255},
	warning_surface = {0x2E, 0x26, 0x1D, 255},
	success_surface = {0x18, 0x29, 0x22, 255},
	info_surface    = {0x17, 0x23, 0x35, 255},
	viewport        = {0x0F, 0x11, 0x15, 255},
	floor           = {0x28, 0x2E, 0x38, 255},
	mesh            = {0x69, 0x71, 0x7D, 255},
	bone            = {0x93, 0xA5, 0xBB, 255},
	bones           = {
		.Trunk = {0x8F, 0xC6, 0xFF, 255},
		.Left_Arm = {0x2F, 0x81, 0xF7, 255},
		.Left_Leg = {0x56, 0xAC, 0xFF, 255},
		.Right_Arm = {0x63, 0x92, 0xEE, 255},
		.Right_Leg = {0x85, 0xB0, 0xF8, 255},
	},
}

LIGHT :: Palette {
	divider         = {0xE3, 0xE7, 0xEE, 255},
	background      = {0xF3, 0xF4, 0xF6, 255},
	surface         = {0xF9, 0xFA, 0xFB, 255},
	raised          = {0xFF, 0xFF, 0xFF, 255},
	hover           = {0xE4, 0xE6, 0xEA, 255},
	border          = {0xD2, 0xD4, 0xD8, 255},
	border_strong   = {0x7D, 0x80, 0x86, 255},
	text            = {0x18, 0x1B, 0x1E, 255},
	text_muted      = {0x54, 0x58, 0x5F, 255},
	disabled        = {0x8A, 0x8E, 0x94, 255},
	accent          = {0x22, 0x63, 0xD7, 255},
	accent_hover    = {0x15, 0x57, 0xC9, 255},
	accent_pressed  = {0x04, 0x4A, 0xBC, 255},
	on_accent       = {0xFF, 0xFF, 0xFF, 255},
	accent_text     = {0x0E, 0x4E, 0xC8, 255},
	focus           = {0x00, 0x45, 0xC6, 255},
	selection       = {0xD5, 0xE6, 0xFF, 255},
	error           = {0x94, 0x00, 0x15, 255},
	warning         = {0x90, 0x52, 0x03, 255},
	success         = {0x04, 0x52, 0x40, 255},
	info            = {0x00, 0x5F, 0x8A, 255},
	error_surface   = {0xFE, 0xE9, 0xE6, 255},
	warning_surface = {0xFE, 0xEB, 0xDB, 255},
	success_surface = {0xDB, 0xF5, 0xEC, 255},
	info_surface    = {0xDF, 0xF2, 0xFE, 255},
	viewport        = {0xE9, 0xEB, 0xEE, 255},
	floor           = {0xD6, 0xD9, 0xDE, 255},
	mesh            = {0xB8, 0xBB, 0xC0, 255},
	bone            = {0x4A, 0x4E, 0x55, 255},
	bones           = {
		.Trunk = {0x90, 0x52, 0x03, 255},
		.Left_Arm = {0x00, 0x5F, 0x8A, 255},
		.Left_Leg = {0x04, 0x70, 0x55, 255},
		.Right_Arm = {0xC2, 0x41, 0x0C, 255},
		.Right_Leg = {0x7E, 0x22, 0xCE, 255},
	},
}

// The fonts, by Clay font id.
Font :: enum u16 {
	Regular,
	Semibold,
	Mono,
}

SIZE_SECTION :: 10
SIZE_SMALL :: 11
SIZE_BODY :: 12
SIZE_TITLE :: 16
SIZE_DISPLAY :: 28

// Logical pixels. A hairline, unlike a control, is always one device pixel.
SPACE_1 :: 4
SPACE_2 :: 8
SPACE_3 :: 12
SPACE_4 :: 16
SPACE_6 :: 24
CONTROL_HEIGHT :: 26
ROW_HEIGHT :: 24
CORNER :: 3
SIDEBAR_WIDTH :: 240
RAIL_WIDTH :: 44
WORKBAR_HEIGHT :: 36
STATUS_HEIGHT :: 24
FOCUS_RING :: 1
WIDE_LAYOUT :: 960

// A size in device pixels: the window's display scale applied and rounded, so
// lines and edges land on whole pixels (rules DP1, DP5).
px :: proc(size: f32) -> f32 {
	return max(1, math.round(size * ui.scale))
}

pxu :: proc(size: f32) -> u16 {
	return u16(px(size))
}
