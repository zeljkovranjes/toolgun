package main

import "core:strings"
import "core:unicode/utf8"

import sdl "vendor:sdl3"

import clay "../vendor/clay"

grow :: proc() -> clay.SizingAxis {
	return clay.SizingGrow({})
}

fit :: proc() -> clay.SizingAxis {
	return clay.SizingFit({})
}

fixed :: proc(size: f32) -> clay.SizingAxis {
	return clay.SizingFixed(px(size))
}

pad :: proc(x, y: f32) -> clay.Padding {
	h, v := x == 0 ? u16(0) : pxu(x), y == 0 ? u16(0) : pxu(y)
	return {h, h, v, v}
}

// Text in a token's colour. Paths, idents, commands and versions go in Mono
// (rule WD8).
label :: proc(s: string, color: clay.Color, size: f32 = SIZE_BODY, font := Font.Regular, wrap := clay.TextWrapMode.Words) {
	clay.TextDynamic(s, {textColor = color, fontId = u16(font), fontSize = pxu(size), lineHeight = pxu(line_height(size)), wrapMode = wrap})
}

body :: proc(s: string) {
	label(s, ui.theme.text)
}

muted :: proc(s: string, size: f32 = SIZE_BODY) {
	label(s, ui.theme.text_muted, size)
}

mono :: proc(s: string, color: clay.Color = {}) {
	label(s, color == {} ? ui.theme.text : color, SIZE_MONO, .Mono)
}

heading :: proc(s: string) {
	label(s, ui.theme.text, SIZE_BODY, .Semibold)
}

title :: proc(s: string) {
	label(s, ui.theme.text, SIZE_TITLE, .Semibold)
}

glyph :: proc(g: Glyph, size: f32 = SIZE_BODY) {
	color := ui.theme.info
	switch g {
	case .Error:
		color = ui.theme.error
	case .Warning:
		color = ui.theme.warning
	case .Success:
		color = ui.theme.success
	case .Spinner:
		color = ui.theme.text_muted
	case .Info, .None, .Check, .Chevron:
	}
	glyph_colored(g, color, size)
}

glyph_colored :: proc(g: Glyph, color: clay.Color, size: f32 = SIZE_BODY) {
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Glyph_Draw{g, color}
	if clay.UI()({layout = {sizing = {fixed(size), fixed(size)}}, custom = {customData = draw}}) {}
}

// A severity: its glyph and its word in its colour, the message in text (CC4).
severity :: proc(g: Glyph, word: string, size: f32 = SIZE_BODY) {
	color := g == .Error ? ui.theme.error : g == .Warning ? ui.theme.warning : g == .Success ? ui.theme.success : ui.theme.info
	if clay.UI()({layout = {childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
		glyph(g, size)
		if word != "" {
			label(word, color, size, .Semibold, .None)
		}
	}
}

Button :: enum {
	Normal,
	Primary,
}

// Selection uses fill. A complete outline identifies keyboard focus, even
// on an already selected tab, without adding a separate edge indicator.
action_focus :: proc(focused: bool) -> clay.BorderElementConfig {
	if focused {
		return {color = ui.theme.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
	}
	return {}
}

// A button: a verb and its object (rule WD3). Activates on click, and on Enter
// or Space while focused (rule KM5).
button :: proc(id: string, text: string, kind := Button.Normal, enabled := true, index: u32 = 0) -> (activated: bool) {
	eid := clay.ID(id, index)
	focused := enabled && focusable(eid)
	over := enabled && hovered(eid)
	if enabled {
		if clicked(eid) {
			activated = true
			focus_on(eid)
		}
		if focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE)) {
			activated = true
		}
	}

	t := ui.theme
	primary := kind == .Primary
	foreground := !enabled ? t.disabled : primary || over && ui.down ? t.on_accent : t.text
	// Leave more of a narrow inspector row for the labels themselves.
	inset := ui.width < px(WIDE_LAYOUT) ? f32(GAP) : f32(SPACE_2)
	if clay.UI(eid)({
		layout = {sizing = {fit(), fixed(CONTROL_HEIGHT)}, padding = pad(inset, 0), childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(eid, primary, t.widget, enabled),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = widget_edge(focused, over),
	}) {
		label(text, foreground, font = primary ? .Semibold : .Regular, wrap = .None)
	}
	return
}

// Links stay text-only. Indicate focus with ink, without changing the layout.
link :: proc(id: string, text: string, index: u32 = 0, size: f32 = SIZE_BODY, font := Font.Regular, plain := false) -> (activated: bool) {
	eid := clay.ID(id, index)
	focused := focusable(eid)
	if clicked(eid) {
		activated = true
		focus_on(eid)
	}
	if focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE)) {
		activated = true
	}
	t := ui.theme
	v := control_motion(eid, hovered(eid), false)
	ink := focused ? t.focus : ux_blend(plain ? t.text : t.accent_text, plain ? t.focus : t.text, v.x)
	if clay.UI(eid)({layout = {sizing = {fit(), fit()}}}) {
		label(text, ink, size, font, .None)
	}
	return
}

// The width an element was laid out at last frame; 0 before it was, when
// another frame is asked for so what depends on it settles.
element_width :: proc(id: clay.ElementId) -> f32 {
	data := clay.GetElementData(id)
	if !data.found {
		ui.again = true
		return 0
	}
	return data.boundingBox.width
}

// A value cut short, whole, beside the pointer (rule LN9): a path is broken
// after its separators to fit.
tooltip :: proc(text: string, font := Font.Mono) {
	t := ui.theme
	margin, inset := px(SPACE_1), px(SPACE_2)
	room := max(px(1), min(px(440), ui.width - 2 * (inset + margin)))
	width := min(room, text_width(text, font, pxu(SIZE_SMALL))) + 2 * inset
	x := max(margin, min(ui.pointer.x + px(12), ui.width - width - margin))
	y := ui.pointer.y + px(16)
	anchor := clay.FloatingAttachPointType.LeftTop
	if ui.pointer.y > ui.height * 0.5 {
		anchor, y = .LeftBottom, ui.pointer.y - px(8)
	}
	if clay.UI()({
		layout = {sizing = {clay.SizingFit({max = room + 2 * inset}), fit()}, padding = pad(SPACE_2, SPACE_1)},
		floating = {attachTo = .Root, attachment = {element = anchor}, offset = {x, y}, zIndex = 40, pointerCaptureMode = .Passthrough},
		backgroundColor = t.surface,
		cornerRadius = clay.CornerRadiusAll(px(5)),
		border = {color = t.window_border, width = clay.BorderOutside(1)},
	}) {
		label(break_long_words(text, font, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL, font)
	}
}

// A path on one line, cut at the start so its last part stays when it does
// not fit (rule LN9): whole in a tooltip, and Copy beside it copies all of it.
path_line :: proc(id: string, path: string, color: clay.Color, size: f32 = SIZE_SMALL) {
	eid := clay.ID(id)
	shown := path
	if row(SPACE_2) {
		if room := element_width(eid); room > 0 {
			shown = elide(path, .Mono, pxu(size), room, from_start = true)
		}
		if clay.UI(eid)({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
			label(shown, color, size, .Mono, .None)
		}
		if link(id, "Copy", 1, size = size) {
			copy_text(path)
		}
	}
	if shown != path && (hovered(eid) || hovered(clay.ID(id, 1))) {
		tooltip(path)
	}
}

// A banner's message in the room the banner leaves it, a path or other
// word too long for it broken to fit (rule LN9).
banner_body :: proc(id: string, text: string) {
	eid := clay.ID(id)
	room := element_width(eid)
	// Clipped, so the unbroken first frame does not widen the banner and
	// make that width the room. What is clipped does not wrap by itself: the
	// text gets the room as its width.
	if clay.UI(eid)({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
		if clay.UI()({layout = {sizing = {room > 0 ? clay.SizingFixed(room) : grow(), fit()}}}) {
			body(break_long_words(text, .Regular, pxu(SIZE_BODY), room))
		}
	}
}

// A row of buttons and other controls.
@(deferred_none = clay._CloseElement)
row :: proc(gap: f32 = GAP) -> bool {
	clay._OpenElement()
	clay.ConfigureOpenElement({layout = {sizing = {grow(), fit()}, childGap = gap == 0 ? 0 : pxu(gap), childAlignment = {y = .Center}}})
	return true
}

@(deferred_none = clay._CloseElement)
column :: proc(gap: f32 = SPACE_1) -> bool {
	clay._OpenElement()
	clay.ConfigureOpenElement({layout = {sizing = {grow(), fit()}, childGap = gap == 0 ? 0 : pxu(gap), layoutDirection = .TopToBottom}})
	return true
}

// Label and value rows, the labels in one column (rule CL4: the CLI's words).
key_values :: proc(rows: [][]string, mono_values := true, label_width: f32 = 112) {
	if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
		for r in rows {
			if property_row(r[0], label_width) {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					if mono_values {
						mono(r[1])
					} else {
						body(r[1])
					}
				}
			}
		}
	}
}

// The CLI command that does what the screen does, with a button to copy it
// (rule CL5).
command_line :: proc(id: string, command: string) {
	key := clay.ID(id).id
	if row(SPACE_2) {
		if link(id, ui.command_open == key ? "Hide command" : "Show command", size = SIZE_SMALL, plain = true) {
			ui.command_open = ui.command_open == key ? 0 : key
		}
		if link(id, "Copy", 1, size = SIZE_SMALL) {
			copy_text(command)
		}
	}
	if ui.command_open == key {
		eid := clay.ID(id, 2)
		if clay.UI(eid)({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
			label(break_long_words(command, .Mono, pxu(SIZE_SMALL), element_width(eid)), ui.theme.text_muted, SIZE_SMALL, .Mono)
		}
	}
}

// A banner: a tinted line that states something about the whole screen.
@(deferred_none = clay._CloseElement)
banner :: proc(g: Glyph) -> bool {
	t := ui.theme
	fill := t.info_surface
	switch g {
	case .Error:
		fill = t.error_surface
	case .Warning:
		fill = t.warning_surface
	case .Success:
		fill = t.success_surface
	case .Info, .None, .Check, .Chevron, .Spinner:
	}
	clay._OpenElement()
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = fill,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	})
	return true
}

// A list's keyboard: Up, Down, Home and End move the selection while the list has
// the focus (rule KM2).
list_keys :: proc(id: clay.ElementId, selected: ^int, count: int) -> (focused, changed: bool) {
	focused = focusable(id)
	if !focused || count == 0 {
		return
	}
	before := selected^
	switch {
	case key_pressed(sdl.K_DOWN):
		selected^ = min(selected^ + 1, count - 1)
	case key_pressed(sdl.K_UP):
		selected^ = max(selected^ - 1, 0)
	case key_pressed(sdl.K_HOME):
		selected^ = 0
	case key_pressed(sdl.K_END):
		selected^ = count - 1
	}
	return focused, selected^ != before
}

// A list row: the selection fill, the hover fill under the pointer.
list_row :: proc(id: clay.ElementId, selected: bool, direction := clay.LayoutDirection.LeftToRight) -> clay.ElementDeclaration {
	t := ui.theme
	v := control_motion(id, hovered(id), selected)
	return {
		layout = {sizing = {grow(), clay.SizingFit({min = px(ROW_HEIGHT)})}, padding = pad(SPACE_2, 2), childGap = pxu(direction == .TopToBottom ? SPACE_1 : GAP), childAlignment = {y = .Center}, layoutDirection = direction},
		backgroundColor = ux_blend(ux_blend({}, t.raised, v.x), t.selection, v.y),
	}
}

// The outline of a list: the focus ring while the list has the focus.
list_frame :: proc(focused: bool) -> clay.BorderElementConfig {
	if focused {
		return {color = ui.theme.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
	}
	return {color = ui.theme.border, width = clay.BorderOutside(1)}
}

// A box that is ticked or not; Space or a click turns it. Reports a change.
checkbox :: proc(id: string, checked: ^bool, enabled := true, index: u32 = 0) -> (changed: bool) {
	t := ui.theme
	eid := clay.ID(id, index)
	focused := enabled && focusable(eid)
	if enabled && (clicked(eid) || focused && key_pressed(sdl.K_SPACE)) {
		focus_on(eid)
		checked^ = !checked^
		changed = true
	}
	size: f32 = 16
	if clay.UI(eid)({
		layout = {sizing = {fixed(size), fixed(size)}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(eid, checked^, t.field, enabled),
		cornerRadius = clay.CornerRadiusAll(px(3)),
		border = widget_edge(focused, enabled && hovered(eid)),
	}) {
		if checked^ {
			glyph_colored(.Check, enabled ? t.on_accent : t.disabled, size - 4)
		}
	}
	return
}

// How far something is, from 0 to 1000; a still bar when that is unknown.
progress_bar :: proc(permille: int) {
	t := ui.theme
	if clay.UI()({layout = {sizing = {grow(), fixed(6)}}, backgroundColor = t.field, cornerRadius = clay.CornerRadiusAll(px(3))}) {
		if permille >= 0 {
			if clay.UI()({layout = {sizing = {clay.SizingPercent(f32(clamp(permille, 0, 1000)) / 1000), grow()}}, backgroundColor = t.accent, cornerRadius = clay.CornerRadiusAll(px(3))}) {}
		}
	}
}

// A one-line text field with the editing keys of rule KM11.
Field :: struct {
	text:   [dynamic]u8,
	cursor: int,
	anchor: int,
}

field_text :: proc(f: ^Field) -> string {
	return string(f.text[:])
}

field_set :: proc(f: ^Field, s: string) {
	clear(&f.text)
	append(&f.text, s)
	f.cursor, f.anchor = len(f.text), len(f.text)
}

// Fixed and growing fields scroll to the caret. Unfocused paths and fixed
// values keep the suffix visible and reveal their full value on hover.
field :: proc(id: string, f: ^Field, placeholder := "", invalid := false, width: f32 = 0, path := false) -> (changed: bool) {
	eid := clay.ID(id)
	focused := focusable(eid)
	if clicked(eid) {
		f.cursor = field_offset_at(eid, f, ui.pointer.x, focused, width > 0 || path)
		f.anchor = f.cursor
		focus_on(eid)
		focused = true
	}
	if focused {
		ui.text_field = true
		changed = field_edit(f)
	}

	t := ui.theme
	over := hovered(eid)
	v := control_motion(eid, over, false)
	edge := widget_edge(focused, over)
	if invalid {
		edge.color = t.error
	}
	s := field_text(f)
	full := s
	sizing := width > 0 ? fixed(width) : grow()
	offset: f32
	if focused || s != "" && (width > 0 || path) {
		room := (width > 0 ? px(width) : element_width(eid)) - 2 * px(SPACE_2)
		if room > 0 {
			if focused {
				offset = caret_scroll(s, f.cursor, .Regular, room)
			} else {
				s = elide(s, .Regular, pxu(SIZE_BODY), room, from_start = true)
			}
		}
	}
	if clay.UI(eid)({
		layout = {sizing = {sizing, fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}},
		backgroundColor = ux_blend(t.field, t.surface, v.x),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = edge,
		clip = {horizontal = true, childOffset = {offset, 0}},
	}) {
		if s == "" && !focused {
			label(placeholder, t.text_muted, wrap = .None)
			return
		}
		if s != full && over {
			tooltip(full, .Regular)
		}
		field_run(f, s, focused, .Regular)
	}
	return
}

field_run :: proc(f: ^Field, s: string, focused: bool, font: Font) {
	t := ui.theme
	lo, hi := len(s), len(s)
	if focused {
		lo, hi = min(f.cursor, f.anchor), max(f.cursor, f.anchor)
	}
	label(s[:lo], t.text, font = font, wrap = .None)
	if focused && f.cursor == lo {
		field_cursor()
	}
	if hi > lo {
		if clay.UI()({layout = {sizing = {fit(), fit()}}, backgroundColor = t.accent}) {
			label(s[lo:hi], t.on_accent, font = font, wrap = .None)
		}
	}
	if focused && f.cursor == hi && hi > lo {
		field_cursor()
	}
	label(s[hi:], t.text, font = font, wrap = .None)
}

@(private = "file")
field_cursor :: proc() {
	if clay.UI()({layout = {sizing = {fixed(1), fixed(line_height(SIZE_BODY))}}, backgroundColor = ui.theme.text}) {}
}

caret_scroll :: proc(s: string, cursor: int, font: Font, room: f32) -> f32 {
	return min(0, room - text_width(s[:cursor], font, pxu(SIZE_BODY)) - px(1))
}

// Translate through the same scroll or ellipsis as the visible field.
@(private = "file")
field_offset_at :: proc(eid: clay.ElementId, f: ^Field, x: f32, focused, shorten: bool) -> int {
	data := clay.GetElementData(eid)
	if !data.found {
		return len(f.text)
	}
	s := field_text(f)
	target := x - data.boundingBox.x - px(SPACE_2)
	room := data.boundingBox.width - 2 * px(SPACE_2)
	first := 0
	if focused {
		target -= caret_scroll(s, f.cursor, .Regular, room)
	} else if shorten && room > 0 {
		shown := elide(s, .Regular, pxu(SIZE_BODY), room, from_start = true)
		if shown != s {
			first = len(s) - (len(shown) - len("…"))
			target -= text_width("…", .Regular, pxu(SIZE_BODY))
		}
	}
	if target <= 0 {
		return first
	}
	size := pxu(SIZE_BODY)
	left := fit_run(s[first:], .Regular, size, target)
	at := first + len(left)
	if at == len(s) {
		return at
	}
	_, n := utf8.decode_rune_in_string(s[at:])
	if 2 * target > text_width(left, .Regular, size) + text_width(s[first:at+n], .Regular, size) {
		return at + n
	}
	return at
}

field_edit :: proc(f: ^Field) -> (changed: bool) {
	s := field_text(f)
	lo, hi := min(f.cursor, f.anchor), max(f.cursor, f.anchor)
	delete_selection :: proc(f: ^Field, lo, hi: int) {
		remove_range(&f.text, lo, hi)
		f.cursor, f.anchor = lo, lo
	}
	prev :: proc(s: string, at: int) -> int {
		if at <= 0 {
			return 0
		}
		_, size := utf8.decode_last_rune_in_string(s[:at])
		return at - size
	}
	next :: proc(s: string, at: int) -> int {
		if at >= len(s) {
			return len(s)
		}
		_, size := utf8.decode_rune_in_string(s[at:])
		return at + size
	}

	switch {
	case key_pressed(sdl.K_A, CTRL):
		f.anchor, f.cursor = 0, len(s)
	case key_pressed(sdl.K_C, CTRL):
		if hi > lo {
			copy_text(s[lo:hi])
		}
	case key_pressed(sdl.K_X, CTRL):
		if hi > lo {
			copy_text(s[lo:hi])
			delete_selection(f, lo, hi)
			changed = true
		}
	case key_pressed(sdl.K_V, CTRL):
		pasted, _ := strings.replace_all(paste_text(), "\n", "", context.temp_allocator)
		delete_selection(f, lo, hi)
		inject_at(&f.text, f.cursor, pasted)
		f.cursor += len(pasted)
		f.anchor = f.cursor
		changed = true
	case key_pressed(sdl.K_BACKSPACE):
		if hi > lo {
			delete_selection(f, lo, hi)
		} else if f.cursor > 0 {
			delete_selection(f, prev(s, f.cursor), f.cursor)
		}
		changed = true
	case key_pressed(sdl.K_DELETE):
		if hi > lo {
			delete_selection(f, lo, hi)
		} else if f.cursor < len(s) {
			delete_selection(f, f.cursor, next(s, f.cursor))
		}
		changed = true
	case key_pressed(sdl.K_LEFT):
		f.cursor = hi > lo ? lo : prev(s, f.cursor)
		f.anchor = f.cursor
	case key_pressed(sdl.K_RIGHT):
		f.cursor = hi > lo ? hi : next(s, f.cursor)
		f.anchor = f.cursor
	case key_pressed(sdl.K_LEFT, SHIFT):
		f.cursor = prev(s, f.cursor)
	case key_pressed(sdl.K_RIGHT, SHIFT):
		f.cursor = next(s, f.cursor)
	case key_pressed(sdl.K_HOME):
		f.cursor, f.anchor = 0, 0
	case key_pressed(sdl.K_END):
		f.cursor, f.anchor = len(s), len(s)
	case key_pressed(sdl.K_HOME, SHIFT):
		f.cursor = 0
	case key_pressed(sdl.K_END, SHIFT):
		f.cursor = len(s)
	}

	typed := strings.to_string(ui.typed)
	if typed != "" {
		lo, hi = min(f.cursor, f.anchor), max(f.cursor, f.anchor)
		delete_selection(f, lo, hi)
		inject_at(&f.text, f.cursor, typed)
		f.cursor += len(typed)
		f.anchor = f.cursor
		strings.builder_reset(&ui.typed)
		changed = true
	}
	if changed {
		ui.again = true
	}
	return
}
