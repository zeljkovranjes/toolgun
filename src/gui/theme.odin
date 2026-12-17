package main

import "core:math"

import "../presenters"

import clay "../vendor/clay"

// Panels sit on background; surface is the darker menu and status chrome.
// Use header for tool strips, field for input wells and widget for buttons.
Palette :: struct {
	background, surface, header, faint, field, raised, widget, hover:       clay.Color,
	border, divider, border_strong, window_border, widget_border:           clay.Color,
	active, live:                                                          clay.Color,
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

// sRGB, 0 to 255, as Clay takes colours. Blender Default uses distinct
// colours for selected controls, links and the active outliner row.
DARK :: Palette {
	background      = {0x30, 0x30, 0x30, 255},
	surface         = {0x23, 0x23, 0x23, 255},
	header          = {0x3D, 0x3D, 0x3D, 255},
	faint           = {0x2B, 0x2B, 0x2B, 255},
	field           = {0x1D, 0x1D, 0x1D, 255},
	raised          = {0x47, 0x47, 0x47, 255},
	widget          = {0x54, 0x54, 0x54, 255},
	hover           = {0x65, 0x65, 0x65, 255},
	border          = {0x28, 0x28, 0x28, 255},
	divider         = {0x24, 0x24, 0x24, 255},
	border_strong   = {0x48, 0x48, 0x48, 255},
	window_border   = {0x1A, 0x1A, 0x1A, 255},
	widget_border   = {0x3A, 0x3A, 0x3A, 255},
	text            = {0xE6, 0xE6, 0xE6, 255},
	text_muted      = {0x9A, 0x9A, 0x9A, 255},
	disabled        = {0x84, 0x84, 0x84, 255},
	accent          = {0x47, 0x72, 0xB3, 255},
	accent_hover    = {0x56, 0x81, 0xC2, 255},
	accent_pressed  = {0x39, 0x5E, 0x94, 255},
	on_accent       = {0xFF, 0xFF, 0xFF, 255},
	accent_text     = {0x6F, 0xA9, 0xE6, 255},
	focus           = {0xA3, 0xCC, 0xFF, 255},
	selection       = {0x33, 0x4D, 0x80, 255},
	active          = {0xFF, 0xA0, 0x28, 255},
	live            = {0xE8, 0x3E, 0x5C, 255},
	error           = {0xE0, 0x5A, 0x4F, 255},
	warning         = {0xE8, 0xB3, 0x3C, 255},
	success         = {0x6A, 0xC2, 0x5B, 255},
	info            = {0x5A, 0x8D, 0xD8, 255},
	error_surface   = {0x40, 0x2A, 0x28, 255},
	warning_surface = {0x40, 0x37, 0x24, 255},
	success_surface = {0x29, 0x39, 0x27, 255},
	info_surface    = {0x27, 0x32, 0x42, 255},
	viewport        = {0x3D, 0x3D, 0x3D, 255},
	floor           = {0x54, 0x54, 0x54, 255},
	mesh            = {0x91, 0x91, 0x91, 255},
	bone            = {0xB0, 0xB0, 0xB0, 255},
	bones           = {
		.Trunk = {0xE6, 0xE6, 0xE6, 255},
		.Left_Arm = {0x5A, 0x8D, 0xD8, 255},
		.Left_Leg = {0x7B, 0xBF, 0xDB, 255},
		.Right_Arm = {0xDD, 0x7C, 0x71, 255},
		.Right_Leg = {0xE8, 0xB3, 0x3C, 255},
		.Extra = {0x8F, 0xCF, 0x7B, 255},
	},
}

LIGHT :: Palette {
	divider         = {0xE3, 0xE7, 0xEE, 255},
	background      = {0xF3, 0xF4, 0xF6, 255},
	surface         = {0xF9, 0xFA, 0xFB, 255},
	header          = {0xE3, 0xE5, 0xE8, 255},
	faint           = {0xEC, 0xEE, 0xF0, 255},
	field           = {0xFF, 0xFF, 0xFF, 255},
	widget          = {0xF9, 0xFA, 0xFB, 255},
	window_border   = {0x9F, 0xA2, 0xA6, 255},
	widget_border   = {0xC3, 0xC6, 0xCA, 255},
	active          = {0xB4, 0x51, 0x00, 255},
	live            = {0xB5, 0x25, 0x41, 255},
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
	accent_text     = {0x33, 0x5B, 0x91, 255},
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
		.Extra = {0xBE, 0x18, 0x5D, 255},
	},
}

// The fonts, by Clay font id.
Font :: enum u16 {
	Regular,
	Semibold,
	Mono,
}

SIZE_SECTION :: 12
SIZE_SMALL :: 11
SIZE_MONO :: 12
SIZE_BODY :: 13
SIZE_TITLE :: 17
SIZE_DISPLAY :: 28

// Logical pixels. A hairline, unlike a control, is always one device pixel.
SPACE_1 :: 4
SPACE_2 :: 8
SPACE_3 :: 12
SPACE_4 :: 16
SPACE_6 :: 24
GAP :: 6
CONTROL_HEIGHT :: 22
ROW_HEIGHT :: 22
CORNER :: 4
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
