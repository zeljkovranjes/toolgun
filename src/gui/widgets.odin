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
	label(s, color == {} ? ui.theme.text : color, SIZE_BODY, .Mono)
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

// Selection uses fill. Reserve a top mark for keyboard focus, including
// when the focused action is already selected.
action_focus :: proc(focused: bool) -> clay.BorderElementConfig {
	if focused {
		return {color = ui.theme.focus, width = {top = pxu(FOCUS_RING)}}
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
	background, foreground := t.raised, t.text
	switch {
	case !enabled:
		background, foreground = t.surface, t.disabled
	case kind == .Primary:
		background = over ? (ui.down ? t.accent_pressed : t.accent_hover) : t.accent
		foreground = t.on_accent
	case over:
		background = ui.down ? t.border : t.hover
	}
	if clay.UI(eid)({
		layout = {sizing = {fit(), fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}},
		backgroundColor = background,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = action_focus(focused),
	}) {
		label(text, foreground, font = kind == .Primary ? .Semibold : .Regular, wrap = .None)
	}
	return
}

// A link: underlined accent text that activates like a button (rule FT3); plain,
// text in the body colour without the underline, which still takes the focus.
link :: proc(id: string, text: string, index: u32 = 0, size: f32 = SIZE_BODY, font := Font.Regular, plain := false) -> (activated: bool) {
	eid := clay.ID(id, index)
	focused := focusable(eid)
	if clicked(eid) {
		activated = true
		focus_on(eid)
	}
	if focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		activated = true
	}
	edge := clay.BorderElementConfig{color = ui.theme.accent_text, width = {bottom = 1}}
	if plain {
		edge = {}
	}
	if focused {
		edge = action_focus(focused)
	}
	if clay.UI(eid)({layout = {sizing = {fit(), fit()}}, border = edge}) {
		label(text, plain ? ui.theme.text : ui.theme.accent_text, size, font, .None)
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
	if clay.UI()({
		layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
		floating = {attachTo = .Root, offset = {max(0, min(ui.pointer.x + px(12), ui.width - min(px(440), text_width(text, font, pxu(SIZE_SMALL))) - px(24))), ui.pointer.y > ui.height - px(100) ? max(0, ui.pointer.y - px(84)) : ui.pointer.y + px(16)}, zIndex = 40, pointerCaptureMode = .Passthrough},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}) {
		label(break_long_words(text, font, pxu(SIZE_SMALL), px(440)), t.text, SIZE_SMALL, font)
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
	// make that width the room.
	if clay.UI(eid)({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
		body(break_long_words(text, .Regular, pxu(SIZE_BODY), room))
	}
}

// A row of buttons and other controls.
@(deferred_none = clay._CloseElement)
row :: proc(gap: f32 = SPACE_2) -> bool {
	clay._OpenElement()
	clay.ConfigureOpenElement({layout = {sizing = {grow(), fit()}, childGap = pxu(gap), childAlignment = {y = .Center}}})
	return true
}

@(deferred_none = clay._CloseElement)
column :: proc(gap: f32 = SPACE_2) -> bool {
	clay._OpenElement()
	clay.ConfigureOpenElement({layout = {sizing = {grow(), fit()}, childGap = pxu(gap), layoutDirection = .TopToBottom}})
	return true
}

// Label and value rows, the labels in one column (rule CL4: the CLI's words).
key_values :: proc(rows: [][]string, mono_values := true, label_width: f32 = 112) {
	if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
		for r in rows {
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_3)}}) {
				if clay.UI()({layout = {sizing = {fixed(label_width), fit()}}}) {
					muted(r[0])
				}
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
	case .Info, .None, .Check, .Chevron:
	}
	clay._OpenElement()
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = fill,
		border = {color = g == .Error ? t.error : g == .Warning ? t.warning : g == .Success ? t.success : t.info, width = {left = 1}},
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
	fill := selected ? t.selection : (hovered(id) ? t.hover : clay.Color{})
	return {
		layout = {sizing = {grow(), clay.SizingFit({min = px(ROW_HEIGHT)})}, padding = pad(SPACE_2, SPACE_1), childGap = pxu(direction == .TopToBottom ? SPACE_1 : SPACE_2), childAlignment = {y = .Center}, layoutDirection = direction},
		backgroundColor = fill,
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
	edge := clay.BorderElementConfig{color = enabled ? t.border_strong : t.border, width = clay.BorderOutside(1)}
	if focused {
		edge = {color = t.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
	}
	size: f32 = 16
	if clay.UI(eid)({
		layout = {sizing = {fixed(size), fixed(size)}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = checked^ && enabled ? t.accent : t.surface,
		cornerRadius = clay.CornerRadiusAll(px(3)),
		border = edge,
	}) {
		if checked^ && enabled {
			glyph_colored(.Check, t.on_accent, size - 4)
		}
	}
	return
}

// How far something is, from 0 to 1000; a still bar when that is unknown.
progress_bar :: proc(permille: int) {
	t := ui.theme
	if clay.UI()({layout = {sizing = {grow(), fixed(6)}}, backgroundColor = t.surface, cornerRadius = clay.CornerRadiusAll(px(3))}) {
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

// A one-line text field (rule LN9). width: fixed (0: it grows). While it has
// no focus a value too long for it is cut at the start, so the last folder
// stays in view, and shown whole in a tooltip; with the focus a fixed-width
// field scrolls to the caret. path: cut a growing field too.
field :: proc(id: string, f: ^Field, placeholder := "", invalid := false, width: f32 = 0, path := false) -> (changed: bool) {
	eid := clay.ID(id)
	focused := focusable(eid)
	if clicked(eid) {
		focus_on(eid)
		focused = true
		f.cursor = field_offset_at(eid, f, ui.pointer.x)
		f.anchor = f.cursor
	}
	if focused {
		ui.text_field = true
		changed = field_edit(f)
	}

	t := ui.theme
	edge := clay.BorderElementConfig{color = invalid ? t.error : t.border, width = clay.BorderOutside(1)}
	if focused {
		edge = {color = t.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
	}
	s := field_text(f)
	sizing := grow()
	offset: f32
	if width > 0 {
		sizing = fixed(width)
		inside := px(width) - 2 * px(SPACE_2)
		if focused {
			offset = min(0, inside - text_width(s[:f.cursor], .Regular, pxu(SIZE_BODY)) - 1)
		}
	}
	full := s
	if !focused && s != "" && (width > 0 || path) {
		room := width > 0 ? px(width) - 2 * px(SPACE_2) : element_width(eid) - 2 * px(SPACE_2)
		if room > 0 {
			s = elide(s, .Regular, pxu(SIZE_BODY), room, from_start = true)
		}
	}
	if clay.UI(eid)({
		layout = {sizing = {sizing, fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}},
		backgroundColor = hovered(eid) ? t.hover : t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = edge,
		clip = {horizontal = true, childOffset = {offset, 0}},
	}) {
		if s == "" && !focused {
			label(placeholder, t.text_muted, wrap = .None)
			return
		}
		if s != full && hovered(eid) {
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
		if clay.UI()({layout = {sizing = {fit(), fit()}}, backgroundColor = t.selection}) {
			label(s[lo:hi], t.text, font = font, wrap = .None)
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

// The byte offset in the field nearest a pointer position.
@(private = "file")
field_offset_at :: proc(eid: clay.ElementId, f: ^Field, x: f32) -> int {
	data := clay.GetElementData(eid)
	if !data.found {
		return len(f.text)
	}
	s := field_text(f)
	target := x - data.boundingBox.x - px(SPACE_2)
	best, best_distance := 0, abs(target)
	for i := 0; i < len(s); {
		_, size := utf8.decode_rune_in_string(s[i:])
		i += size
		distance := abs(target - text_width(s[:i], .Regular, pxu(SIZE_BODY)))
		if distance < best_distance {
			best, best_distance = i, distance
		}
	}
	return best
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
