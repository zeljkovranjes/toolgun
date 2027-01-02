package main

import "core:strings"

import sdl "vendor:sdl3"

import clay "../vendor/clay"

// The keys every tool shares: one key means the same everywhere. The list
// under F1 and every tooltip that names a key come from this table.
Act :: enum {
	Find,
	Keys,
	Main,
	Open,
	Open_Other,
	Undo,
	Redo,
	Search,
	Again,
	Play,
	Next,
	Before,
	Step_Back,
	Step_On,
	Key_Back,
	Key_On,
	Delete,
	Reset_View,
	Frame,
	See_Mesh,
	See_Bones,
	See_Shapes,
	Slice,
	Edit_Clip,
	Copy_Command,
	Close,
}

Act_Key :: struct {
	key: sdl.Keycode,
	mod: sdl.Keymod,
}

Act_Info :: struct {
	what:   string,
	// The first is the one shown; some had another name before.
	keys:   [3]Act_Key,
	// Also works while a field takes the keys.
	typing: bool,
}

ACTS := [Act]Act_Info {
	.Find = {"Find a tool or a setting", {0 = {sdl.K_K, CTRL}}, true},
	.Keys = {"These keys", {0 = {sdl.K_F1, {}}}, true},
	.Main = {"The blue button: save, convert, next step", {{sdl.K_RETURN, CTRL}, {sdl.K_KP_ENTER, CTRL}, {}}, true},
	.Open = {"Open a file", {0 = {sdl.K_O, CTRL}}, true},
	.Open_Other = {"Open the folder, or the second file", {0 = {sdl.K_O, CTRL + SHIFT}}, true},
	.Undo = {"Undo", {0 = {sdl.K_Z, CTRL}}, false},
	.Redo = {"Redo", {{sdl.K_Y, CTRL}, {sdl.K_Z, CTRL + SHIFT}, {sdl.K_R, CTRL}}, false},
	.Search = {"Search the list", {0 = {sdl.K_F, CTRL}}, true},
	.Again = {"Look again at the files", {0 = {sdl.K_F5, {}}}, true},
	.Play = {"Play or pause", {0 = {sdl.K_SPACE, {}}}, false},
	.Next = {"The next problem", {0 = {sdl.K_N, {}}}, false},
	.Before = {"The problem before", {0 = {sdl.K_N, SHIFT}}, false},
	.Step_Back = {"One frame back", {0 = {sdl.K_COMMA, {}}}, false},
	.Step_On = {"One frame on", {0 = {sdl.K_PERIOD, {}}}, false},
	.Key_Back = {"The row or value before", {0 = {sdl.K_UP, {}}}, false},
	.Key_On = {"The next row or value", {0 = {sdl.K_DOWN, {}}}, false},
	.Delete = {"Take away what is chosen", {{sdl.K_DELETE, {}}, {sdl.K_BACKSPACE, {}}, {}}, false},
	.Reset_View = {"See the whole model again", {{sdl.K_HOME, CTRL}, {sdl.K_HOME, {}}, {}}, false},
	.Frame = {"Look at what is chosen", {0 = {sdl.K_F, {}}}, false},
	.See_Mesh = {"Show or hide the mesh", {0 = {sdl.K_M, {}}}, false},
	.See_Bones = {"Show or hide the bones", {0 = {sdl.K_B, {}}}, false},
	.See_Shapes = {"Show or hide the shapes", {0 = {sdl.K_S, {}}}, false},
	.Slice = {"Cut with a line, or stop it", {0 = {sdl.K_S, {}}}, false},
	.Edit_Clip = {"Edit the clip", {0 = {sdl.K_E, {}}}, false},
	.Copy_Command = {"Copy the command that does the same", {0 = {sdl.K_C, CTRL + SHIFT}}, true},
	.Close = {"Close what is open, or cancel", {0 = {sdl.K_ESCAPE, {}}}, true},
}

// Takes the key of an act, once.
act :: proc(a: Act) -> bool {
	info := &ACTS[a]
	ui.acts_asked += {a}
	if a == .Play && ui.play_asked {
		ui.play_asked = false
		return true
	}
	if !info.typing && (ui.text_input || ui.work.editing != 0) {
		return false
	}
	for k in info.keys {
		if k.key != sdl.K_UNKNOWN && key_pressed(k.key, k.mod) {
			return true
		}
	}
	return false
}

// Esc for a tool's own use of it, which comes after what has an X.
act_cancel :: proc() -> bool {
	return ui.closes_last == 0 && act(.Close)
}

// How a key is written on this machine.
act_key :: proc(a: Act) -> string {
	k := ACTS[a].keys[0]
	name := string(sdl.GetKeyName(k.key))
	switch k.key {
	case sdl.K_RETURN:
		name = "Enter"
	case sdl.K_ESCAPE:
		name = "Esc"
	}
	parts := make([dynamic]string, context.temp_allocator)
	if k.mod & CTRL != {} {
		append(&parts, "Cmd+" when ODIN_OS == .Darwin else "Ctrl+")
	}
	if k.mod & SHIFT != {} {
		append(&parts, "Shift+")
	}
	append(&parts, name)
	return strings.concatenate(parts[:], context.temp_allocator)
}

// The key that shows or hides a layer of the view; its row in the View menu is
// layer_check.
layer_key :: proc(a: Act, on: ^bool) -> (changed: bool) {
	if act(a) {
		on^ = !on^
		changed, ui.again = true, true
	}
	return
}

layer_check :: proc(id, name: string, a: Act, on: ^bool, index: u32 = 0) -> bool {
	return check(id, fmt_tprint(name, "  (", act_key(a), ")"), on, index = index)
}

// Says what a control does and its key, while the pointer rests on it.
act_tip :: proc(id: clay.ElementId, a: Act, what := "") {
	if hovered(id) {
		tooltip(what == "" ? act_key(a) : fmt_tprint(what, " (", act_key(a), ")"), .Regular)
	}
}

// The X at the top right of what it closes. Esc does the same; of several the
// one drawn last, which is the innermost, takes it.
close_button :: proc(id: string, index: u32 = 0) -> bool {
	eid := clay.ID(id, index)
	focused := focusable(eid)
	pressed := clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE))
	if clay.UI(eid)({
		layout = {sizing = {fixed(CONTROL_HEIGHT), fixed(CONTROL_HEIGHT)}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(eid, false),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = action_focus(focused),
	}) {
		glyph_colored(.Cross, hovered(eid) ? ui.theme.text : ui.theme.text_muted, 12)
	}
	act_tip(eid, .Close, "Close")
	return pressed || close_asked(eid.id)
}

// Takes one thing out of a list or a hand. Not for a key: nothing is taken away
// by Esc.
remove_button :: proc(id: string, index: u32 = 0, what := "Take it out") -> bool {
	eid := clay.ID(id, index)
	focused := focusable(eid)
	pressed := clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE))
	if clay.UI(eid)({
		layout = {sizing = {fixed(CONTROL_HEIGHT), fixed(CONTROL_HEIGHT - 4)}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(eid, false),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = action_focus(focused),
	}) {
		rail_icon(.Bin, hovered(eid) ? ui.theme.text : ui.theme.text_muted, 14)
	}
	if hovered(eid) {
		tooltip(what, .Regular)
	}
	return pressed
}

// Esc goes to the last thing of the frame before that can be closed.
@(private = "file")
close_asked :: proc(id: u32) -> bool {
	if ui.inert {
		return false
	}
	ui.closes = id
	return ui.closes_last == id && act(.Close)
}
