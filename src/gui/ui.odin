package main

import "base:runtime"
import "core:math/linalg"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

import sdl "vendor:sdl3"

import clay "../vendor/clay"

// clay.ElementId by a name that a field called clay does not hide.
Element :: clay.ElementId

// A window, its input for the frame being built, and keyboard focus. Each OS
// window has one; ui is the one whose events or frame are being handled.
Ui :: struct {
	kind:             Window,
	ctx:              runtime.Context,
	window:           ^sdl.Window,
	renderer:         ^sdl.Renderer,
	id:               sdl.WindowID,
	// The parts of one tool share its OS window: another one is shown in it now,
	// and this one keeps its work until it is chosen again.
	hidden:           bool,
	theme:            Palette,
	// Device pixels per unit of size, and per window coordinate.
	scale:            f32,
	density:          f32,
	width:            f32,
	height:           f32,
	// A tool's layout, controls and preview buffers share its lifetime.
	arena:            virtual.Arena,
	slider_drag:      u32,
	clay:             ^clay.Context,
	// The glyph atlas as this window's renderer holds it: a texture belongs to
	// one renderer, so each window uploads the shared atlas when it changed.
	atlas:            ^sdl.Texture,
	atlas_size:       [2]int,
	atlas_generation: int,
	// Whether the window draws a frame on this turn of the loop, and when it
	// last drew one.
	dirty:            bool,
	busy:             bool,
	last_frame:       u64,
	// Only hovered, selected or still moving controls need state. Rotating
	// these maps drops disappeared controls without retaining every list id.
	motion, last_motion: map[u32]Control_Motion,
	work:             Workspace,
	hide_tree:        bool,
	// Whether the last input was a key that moves the focus, which then shows.
	keyed:            bool,
	// Space was pressed after a click: that plays, whatever was clicked last.
	play_asked:       bool,
	// A list got the key: it plays in the next frame.
	play_next:        bool,
	// The places that scroll, and the one whose bar is dragged.
	bars:             [dynamic]Scroll_Bar,
	bar:              u32,
	bar_at:           f32,
	// The keys the tool listened for since it was opened: what F1 lists.
	acts_asked:    bit_set[Act],
	// The one drop-down of choices that is open, and how far it was scrolled.
	choosing:      u32,
	choosing_menu: Choice_Menu,
	// The pointer's shape this frame asks for, and the one it has.
	shape, shape_shown: sdl.SystemCursor,
	// When the tooltip that is asked for was first asked for, and whether
	// this frame asked for one.
	tip_since:        u64,
	// Who pressed something knows what it is, and a tip would only cover what
	// came of it: none until the pointer went on from there.
	tip_hushed:       bool,
	// When it was to be closed: it asks about what is not saved. 0 when not.
	closing:          u64,
	tip_hushed_at:    [2]f32,
	// A drop-down is open, was in the frame before, and takes this Esc: nothing
	// under it gets that key.
	menu_open, menu_was, menu_esc: bool,
	// The smallest it gets, at the usual scale.
	least:            [2]i32,
	// What hovered was last true for: what a tooltip is about.
	over:             u32,
	// The controls that open a menu, and those that are off, for a check of the
	// layout.
	openers, openers_off: [dynamic]u32,
	tip_asked:        bool,
	// What Esc closes: the innermost X of this frame and of the last.
	closes, closes_last: u32,
	// The control drawn last, which a tip is about.
	explains:         Element,
	// A setting picked in the search, until it is in sight.
	seek:             Seek,
	wireframe:        bool,
	graphite:         bool,
	scrubbing:        u32,
	scrubber_drag:    bool,
	scrub_origin:     f32,
	scrub_value:      f32,
	command_open:     u32,

	pointer:     [2]f32,
	// The pointer is outside the window, which the next frame takes in.
	left:        bool,
	down:        bool,
	right_down:  bool,
	pressed:     bool,
	// What was under the pointer when the button went down: a click also began
	// where it ends.
	pressed_on:  [dynamic]u32,
	// The field whose text is being picked with the mouse, and where that began.
	selecting:   u32,
	select_from: f32,
	// Whether the last press was the second of a double-click.
	double:      bool,
	released:    bool,
	wheel:       [2]f32,
	keys:        [dynamic]Key,
	typed:       strings.Builder,

	// The focused control, and the focusable controls of this frame and the last,
	// in order (rules KM2, KM4, KM10).
	focus:       u32,
	order:       [dynamic]u32,
	last_order:  [dynamic]u32,
	// The rows of lists in this frame and the last, which no tooltip covers.
	rows, last_rows: [dynamic]u32,
	// The passing lines shown in this frame and the last (line_passes).
	lines, last_lines: [dynamic]Passing_Line,
	// Whether a text field has the focus this frame, and whether SDL's text input
	// is on.
	text_field:  bool,
	text_input:  bool,
	// The sections whose saved open or closed state was applied since the
	// window opened (by element id).
	folds:       map[u32]bool,
	// Set when something changed that the next frame must show.
	again:       bool,
	// Whether files are being dragged over the window, and the last one dropped,
	// until a frame takes it; drops holds every file of the last drop.
	dragging:    bool,
	dropped:     string,
	drops:       [dynamic]string,
	// When the file picker still open over the window was asked for, in SDL's
	// milliseconds; 0 without one.
	picking:     u64,
	// Set while the screen under a window is drawn: it shows, but takes no
	// keys, clicks or focus, which go to the window (rule KM9).
	inert:       bool,
}

Key :: struct {
	key:  sdl.Keycode,
	mod:  sdl.Keymod,
	used: bool,
}

// What can be open: the toolgun window, and the parts of the tools. Each part
// has its own state; those of one tool take turns in one OS window.
Window :: enum {
	Main,
	Motion,
	Retarget,
	Rigger,
	Arm,
	Anim_Check,
	Weapon,
	Hold,
	Send,
	Ragdoll,
	Sway,
	Lod,
	Gibs,
	Converter,
	Material,
	Unity,
	Unreal,
	Godot,
	Asset_Check,
	Shader,
	Face,
	Publish,
}

windows: [Window]Ui
ui: ^Ui

// The event a job sends to wake the event loop.
wake_event: u32

// What is drawn while something lies over it shows, but takes no keys, clicks or
// focus. This alone sets and ends that, so no way out of a frame can leave it on:
//
//   if _, go := under(modal); go { … }
@(deferred_out = under_end)
under :: proc(covered: bool) -> (was: bool, go: bool) {
	was = ui.inert
	ui.inert ||= covered
	return was, true
}

@(private = "file")
under_end :: proc(was, _: bool) {
	ui.inert = was
}

// Takes a key press of this frame, once.
key_pressed :: proc(key: sdl.Keycode, mod: sdl.Keymod = {}) -> bool {
	if ui.inert {
		return false
	}
	for &k in ui.keys {
		if !k.used && k.key == key && mods_match(k.mod, mod) {
			k.used = true
			ui.again = true
			return true
		}
	}
	return false
}

@(private)
mods_match :: proc(have, want: sdl.Keymod) -> bool {
	ctrl := have & (sdl.KMOD_CTRL + sdl.KMOD_GUI) != {}
	shift := have & sdl.KMOD_SHIFT != {}
	want_ctrl := want & (sdl.KMOD_CTRL + sdl.KMOD_GUI) != {}
	want_shift := want & sdl.KMOD_SHIFT != {}
	return ctrl == want_ctrl && shift == want_shift
}

CTRL :: sdl.KMOD_CTRL
SHIFT :: sdl.KMOD_SHIFT

// Registers a focusable control in this frame's order and reports whether it
// has the focus.
focusable :: proc(id: clay.ElementId) -> bool {
	if ui.inert {
		return false
	}
	append(&ui.order, id.id)
	layout_name_keep(id)
	return ui.focus == id.id
}

focus_on :: proc(id: clay.ElementId) {
	if ui.focus != id.id {
		ui.focus = id.id
		ui.again = true
	}
}

// Whether a press and release of the pointer landed on an element: both of them,
// so a drag that ends on a button does not press it.
clicked :: proc(id: clay.ElementId) -> bool {
	if !ui.inert && ui.scrubbing == 0 && ui.released && slice.contains(ui.pressed_on[:], id.id) && clay.PointerOver(id) {
		ui.again = true
		return true
	}
	return false
}

// How long a question stands before an answer to it counts.
ANSWER_AFTER_MS :: 500

// Whether a press answers what was asked at that time (Ui.last_frame): not the
// other half of a double-click, nor one that came before it could be read.
answer_counts :: proc(asked_at: u64) -> bool {
	return !(ui.released && ui.double) && ui.last_frame - asked_at >= ANSWER_AFTER_MS
}

hovered :: proc(id: clay.ElementId) -> bool {
	if ui.inert || !clay.PointerOver(id) {
		return false
	}
	ui.over = id.id
	return true
}

// Moves the focus for Tab and Shift+Tab, through last frame's order.
@(private)
focus_frame_begin :: proc() {
	ui.shape = .DEFAULT
	if !ui.tip_asked {
		ui.tip_since = 0
	}
	if ui.pressed {
		ui.tip_hushed, ui.tip_hushed_at = true, ui.pointer
	} else if ui.tip_hushed && linalg.distance(ui.pointer, ui.tip_hushed_at) > px(SPACE_3) {
		ui.tip_hushed = false
	}
	ui.tip_asked = false
	ui.menu_was, ui.menu_open, ui.menu_esc = ui.menu_open, false, false
	if ui.menu_was && key_pressed(sdl.K_ESCAPE) {
		ui.menu_esc = true
	}
	ui.closes_last, ui.closes = ui.closes, 0
	ui.last_motion, ui.motion = ui.motion, ui.last_motion
	clear(&ui.motion)
	ui.last_order, ui.order = ui.order, ui.last_order
	clear(&ui.order)
	ui.last_rows, ui.rows = ui.rows, ui.last_rows
	clear(&ui.rows)
	ui.last_lines, ui.lines = ui.lines, ui.last_lines
	clear(&ui.lines)
	step := 0
	if suggest_takes_tab() {
		step = 0
	} else if key_pressed(sdl.K_TAB) {
		step = 1
	} else if key_pressed(sdl.K_TAB, SHIFT) {
		step = -1
	}
	if step == 0 || len(ui.last_order) == 0 {
		return
	}
	at := -1
	for id, i in ui.last_order {
		if id == ui.focus {
			at = i
		}
	}
	n := len(ui.last_order)
	if at < 0 {
		at = step > 0 ? -1 : 0
	}
	ui.focus = ui.last_order[(at + step + n) % n]
}

// Keeps the focus on something that is still there (rule KM10).
@(private)
focus_frame_end :: proc() {
	if ui.focus == 0 {
		return
	}
	// A press beside a text field leaves it. A menu's own field keeps the keys
	// while something in the menu is clicked.
	if ui.pressed && ui.text_field && !clay.PointerOver({id = ui.focus}) && !clay.PointerOver(clay.ID("menu")) {
		ui.focus = 0
		ui.again = true
		return
	}
	for id in ui.order {
		if id == ui.focus {
			return
		}
	}
	ui.focus = 0
}

copy_text :: proc(text: string) {
	_ = sdl.SetClipboardText(strings.clone_to_cstring(text, context.temp_allocator))
}

paste_text :: proc() -> string {
	raw := sdl.GetClipboardText()
	if raw == nil {
		return ""
	}
	defer sdl.free(raw)
	return strings.clone(string(cstring(raw)), context.temp_allocator)
}

// Opens a web page in the browser.
open_url :: proc(url: string) {
	// Not from the window of a picture or a test.
	if shot.path == "" {
		_ = sdl.OpenURL(strings.clone_to_cstring(url, context.temp_allocator))
	}
}

// Opens a file or folder with the system's handler.
open_path :: proc(path: string) {
	open_url(strings.concatenate({"file://", path}, context.temp_allocator))
}
