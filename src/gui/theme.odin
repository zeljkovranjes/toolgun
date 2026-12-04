package main

import "core:math"

import "../presenters"

import clay "../vendor/clay"

// The colour tokens of the rulebook's colour system (section 7.1). Screens name
// tokens, never colour values.
Palette :: struct {
	background, surface, raised, hover, border, border_strong:              clay.Color,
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
	background      = {0x16, 0x17, 0x19, 255},
	surface         = {0x1F, 0x20, 0x23, 255},
	raised          = {0x2A, 0x2B, 0x2E, 255},
	hover           = {0x35, 0x37, 0x3A, 255},
	border          = {0x3F, 0x41, 0x45, 255},
	border_strong   = {0x7D, 0x80, 0x85, 255},
	text            = {0xE6, 0xE8, 0xEA, 255},
	text_muted      = {0xB4, 0xB7, 0xBD, 255},
	disabled        = {0x78, 0x7A, 0x7F, 255},
	accent          = {0x22, 0x63, 0xD7, 255},
	accent_hover    = {0x2F, 0x70, 0xE5, 255},
	accent_pressed  = {0x15, 0x57, 0xC9, 255},
	on_accent       = {0xFF, 0xFF, 0xFF, 255},
	accent_text     = {0x80, 0xB3, 0xFD, 255},
	focus           = {0xA0, 0xC6, 0xFF, 255},
	selection       = {0x22, 0x39, 0x64, 255},
	error           = {0xFF, 0x80, 0x6D, 255},
	warning         = {0xF7, 0xCC, 0x4B, 255},
	success         = {0x5F, 0xE6, 0xC1, 255},
	info            = {0x66, 0xAB, 0xE5, 255},
	error_surface   = {0x3C, 0x20, 0x1B, 255},
	warning_surface = {0x31, 0x28, 0x0C, 255},
	success_surface = {0x0C, 0x30, 0x26, 255},
	info_surface    = {0x14, 0x2B, 0x3E, 255},
	viewport        = {0x1B, 0x1C, 0x1F, 255},
	floor           = {0x2E, 0x30, 0x34, 255},
	mesh            = {0xA8, 0xAB, 0xB0, 255},
	bone            = {0xC8, 0xCB, 0xD0, 255},
	bones           = {
		.Trunk = {0xF7, 0xCC, 0x4B, 255},
		.Left_Arm = {0x66, 0xAB, 0xE5, 255},
		.Left_Leg = {0x5F, 0xE6, 0xC1, 255},
		.Right_Arm = {0xFF, 0x80, 0x6D, 255},
		.Right_Leg = {0xE0, 0x8B, 0xF0, 255},
	},
}

LIGHT :: Palette {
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

// The three text sizes, before scaling (rule FT2).
SIZE_SMALL :: 12
SIZE_BODY :: 14
SIZE_TITLE :: 20
SIZE_DISPLAY :: 32

// Sizes before scaling: the 4 px spacing scale, the 28 px control and row height,
// corners and the selection bar (rules LN8, KM9, CC5).
SPACE_1 :: 4
SPACE_2 :: 8
SPACE_3 :: 12
SPACE_4 :: 16
SPACE_6 :: 24
CONTROL_HEIGHT :: 28
CORNER :: 4
SIDEBAR_WIDTH :: 208
FOCUS_RING :: 2
WIDE_LAYOUT :: 960

// A size in device pixels: the window's display scale applied and rounded, so
// lines and edges land on whole pixels (rules DP1, DP5).
px :: proc(size: f32) -> f32 {
	return max(1, math.round(size * ui.scale))
}

pxu :: proc(size: f32) -> u16 {
	return u16(px(size))
}
