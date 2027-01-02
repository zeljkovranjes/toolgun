package main

import "core:math"

import "../presenters"

import clay "../vendor/clay"

// Lighter is nearer. The bars and pages are background, a panel on them is
// surface, a menu or a strip over a panel raised or header. What is typed in
// is field, a button widget. The accent marks the main button, the chosen row,
// progress and the focus; the chosen one of a few is chosen. Every text has
// 4.5:1 or more on everything it is put on, but for what is off.
Palette :: struct {
	background, surface, header, faint, field, raised, widget, hover, chosen: clay.Color,
	// What a few choices lie in, and the edge of the chosen one.
	choice, choice_edge:                                                    clay.Color,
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

// sRGB, 0 to 255, as Clay takes colours. The planes, the accent and the sizes
// are those of the s&box editor (addons/tools/assets/styles/theme.json).
DARK :: Palette {
	background      = {0x20, 0x20, 0x20, 255},
	surface         = {0x2A, 0x2A, 0x2A, 255},
	header          = {0x34, 0x34, 0x34, 255},
	faint           = {0x25, 0x25, 0x25, 255},
	field           = {0x18, 0x18, 0x18, 255},
	raised          = {0x34, 0x34, 0x34, 255},
	widget          = {0x3E, 0x3E, 0x3E, 255},
	hover           = {0x4A, 0x4A, 0x4A, 255},
	chosen          = {0x52, 0x52, 0x52, 255},
	choice          = {0x18, 0x18, 0x18, 255},
	choice_edge     = {0x52, 0x52, 0x52, 255},
	border          = {0x3A, 0x3A, 0x3A, 255},
	divider         = {0x36, 0x36, 0x36, 255},
	border_strong   = {0x7C, 0x7C, 0x7C, 255},
	window_border   = {0x18, 0x18, 0x18, 255},
	widget_border   = {0x48, 0x48, 0x48, 255},
	text            = {0xED, 0xED, 0xED, 255},
	text_muted      = {0xBD, 0xBD, 0xBD, 255},
	disabled        = {0x8C, 0x8C, 0x8C, 255},
	accent          = {0x2E, 0x70, 0xEA, 255},
	accent_hover    = {0x25, 0x61, 0xD2, 255},
	accent_pressed  = {0x1D, 0x50, 0xB0, 255},
	on_accent       = {0xFF, 0xFF, 0xFF, 255},
	accent_text     = {0x93, 0xBE, 0xFF, 255},
	focus           = {0xA3, 0xCC, 0xFF, 255},
	selection       = {0x29, 0x45, 0x73, 255},
	active          = {0xFF, 0xA0, 0x28, 255},
	live            = {0xE8, 0x3E, 0x5C, 255},
	error           = {0xFF, 0x9C, 0x93, 255},
	warning         = {0xF2, 0xC1, 0x4E, 255},
	success         = {0x7F, 0xD0, 0x8A, 255},
	info            = {0x93, 0xBE, 0xFF, 255},
	error_surface   = {0x42, 0x29, 0x2A, 255},
	warning_surface = {0x40, 0x37, 0x1F, 255},
	success_surface = {0x24, 0x38, 0x2A, 255},
	info_surface    = {0x22, 0x32, 0x4A, 255},
	viewport        = {0x34, 0x34, 0x34, 255},
	floor           = {0x50, 0x50, 0x50, 255},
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
	background      = {0xF3, 0xF4, 0xF6, 255},
	surface         = {0xFA, 0xFB, 0xFC, 255},
	header          = {0xE9, 0xEB, 0xEE, 255},
	faint           = {0xF0, 0xF1, 0xF3, 255},
	field           = {0xFF, 0xFF, 0xFF, 255},
	raised          = {0xFF, 0xFF, 0xFF, 255},
	widget          = {0xE6, 0xE8, 0xEC, 255},
	hover           = {0xD9, 0xDC, 0xE1, 255},
	chosen          = {0xFF, 0xFF, 0xFF, 255},
	choice          = {0xE6, 0xE8, 0xEC, 255},
	choice_edge     = {0x9F, 0xA2, 0xA6, 255},
	border          = {0xD6, 0xD9, 0xDE, 255},
	divider         = {0xE3, 0xE5, 0xE9, 255},
	border_strong   = {0x77, 0x7B, 0x82, 255},
	window_border   = {0x9F, 0xA2, 0xA6, 255},
	widget_border   = {0xC3, 0xC6, 0xCA, 255},
	text            = {0x18, 0x1B, 0x1E, 255},
	text_muted      = {0x50, 0x54, 0x5B, 255},
	disabled        = {0x83, 0x87, 0x8D, 255},
	accent          = {0x22, 0x63, 0xD7, 255},
	accent_hover    = {0x15, 0x57, 0xC9, 255},
	accent_pressed  = {0x04, 0x4A, 0xBC, 255},
	on_accent       = {0xFF, 0xFF, 0xFF, 255},
	accent_text     = {0x2A, 0x53, 0x90, 255},
	focus           = {0x00, 0x45, 0xC6, 255},
	selection       = {0xD5, 0xE6, 0xFF, 255},
	active          = {0xB4, 0x51, 0x00, 255},
	live            = {0xB5, 0x25, 0x41, 255},
	error           = {0x94, 0x00, 0x15, 255},
	warning         = {0x7D, 0x47, 0x02, 255},
	success         = {0x04, 0x52, 0x40, 255},
	info            = {0x00, 0x5F, 0x8A, 255},
	error_surface   = {0xFE, 0xE9, 0xE6, 255},
	warning_surface = {0xFE, 0xEB, 0xDB, 255},
	success_surface = {0xDB, 0xF5, 0xEC, 255},
	info_surface    = {0xDF, 0xF2, 0xFE, 255},
	viewport        = {0xE3, 0xE5, 0xE8, 255},
	floor           = {0xC9, 0xCC, 0xD2, 255},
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

SIZE_SECTION :: 13
SIZE_SMALL :: 12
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
GAP :: 8
CONTROL_HEIGHT :: 24
ROW_HEIGHT :: 24
MAIN_BUTTON_HEIGHT :: 32
CORNER :: 4
// The list on the left of a tool and the settings on its right.
LIST_WIDTH :: 240
PANEL_WIDTH :: 320
PANEL_MIN :: 280
// The main window's own list of pages and tools.
SIDEBAR_WIDTH :: 192
WORKBAR_HEIGHT :: 40
STATUS_HEIGHT :: 24
VIEW_STRIP_HEIGHT :: 32
SECTION_HEIGHT :: 32
// The well of a number beside its name, and of all numbers under it.
NUMBER_WIDTH :: 96
// The names of a panel's settings; what they set is right of them.
LABEL_WIDTH :: 96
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
