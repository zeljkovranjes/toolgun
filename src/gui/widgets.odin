package main

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

import sdl "vendor:sdl3"

import "../presenters"
import "../usecases"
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
	case .Info, .None, .Check, .Cross, .Chevron:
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
	ui.explains = eid
	primary := kind == .Primary
	foreground := !enabled ? t.disabled : primary ? t.on_accent : t.text
	// Leave more of a narrow row for the labels themselves.
	inset := ui.width < px(WIDE_LAYOUT) ? f32(SPACE_2) : f32(SPACE_3)
	edge := widget_edge(focused, over)
	if primary && edge.color != t.focus {
		edge = {}
	}
	if clay.UI(eid)({
		layout = {sizing = {fit(), fixed(CONTROL_HEIGHT)}, padding = pad(inset, 0), childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(eid, primary && enabled, t.widget, enabled),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = edge,
	}) {
		label(text, foreground, font = primary ? .Semibold : .Regular, wrap = .None)
	}
	return
}

// The one button a tool is for, as wide as its panel. Ctrl+Enter presses it,
// too.
main_button :: proc(id: string, text: string, enabled := true) -> (activated: bool) {
	eid := clay.ID(id)
	focused := enabled && focusable(eid)
	if enabled {
		if clicked(eid) {
			activated = true
			focus_on(eid)
		}
		if act(.Main) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE)) {
			activated = true
		}
	}
	if !enabled {
		ui.work.off = eid.id
		layout_name_keep(eid)
	}
	ui.explains = eid
	t := ui.theme
	if clay.UI(eid)({
		layout = {sizing = {grow(), fixed(MAIN_BUTTON_HEIGHT)}, padding = pad(SPACE_3, 0), childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(eid, enabled, t.widget, enabled),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = action_focus(focused),
	}) {
		label(text, enabled ? t.on_accent : t.disabled, font = .Semibold, wrap = .None)
	}
	if enabled {
		act_tip(eid, .Main)
	}
	return
}

// A small action in a line of text. It stays text: the focus shows in its
// ink, and the whole height of a row takes the click.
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
	ui.explains = eid
	t := ui.theme
	v := control_motion(eid, hovered(eid), false)
	ink := focused && ui.keyed ? t.focus : ux_blend(plain ? t.text : t.accent_text, plain ? t.focus : t.text, v.x)
	if hovered(eid) {
		pointer_shape(.POINTER)
	}
	if clay.UI(eid)({layout = {sizing = {fit(), clay.SizingFit({min = px(line_height(SIZE_BODY))})}, childAlignment = {y = .Center}}}) {
		label(text, ink, size, font, .None)
	}
	return
}

// The width an element was laid out at last frame; 0 before it was, when
// another frame is asked for so what depends on it settles.
element_width :: proc(id: clay.ElementId) -> f32 {
	data := clay.GetElementData(id)
	// Asked for from inside the element in its first frame it is known, without
	// a place yet.
	if !data.found || data.boundingBox == {} {
		ui.again = true
		return 0
	}
	return data.boundingBox.width
}

// More about the control just drawn, for who rests the pointer on it: what
// only some need to know does not stand in the panel.
tip :: proc(text: string) {
	if text != "" && hovered(ui.explains) {
		tooltip(text, .Regular)
	}
}

// How long the pointer rests on something before it is explained. From one
// explained thing to the next there is no wait.
@(private = "file")
TIP_AFTER_MS :: 450

// A value cut short, whole, or what something is, beside the pointer once it
// rests there (rule LN9): a path is broken after its separators to fit.
tooltip :: proc(text: string, font := Font.Mono) {
	t := ui.theme
	// One at a time: the first that is asked for.
	if ui.tip_asked {
		return
	}
	ui.tip_asked = true
	if ui.tip_hushed {
		return
	}
	if ui.tip_since == 0 {
		ui.tip_since = ui.last_frame
	}
	if shot.path == "" && ui.last_frame - ui.tip_since < TIP_AFTER_MS {
		ui.again = true
		return
	}
	margin, inset := px(SPACE_1), px(SPACE_2)
	room := max(px(1), min(px(440), ui.width - 2 * (inset + margin)))
	width := min(room, text_width(text, font, pxu(SIZE_SMALL))) + 2 * inset
	words := break_long_words(text, font, pxu(SIZE_SMALL), room)
	height := 2 * px(SPACE_1)
	for line in strings.split_lines_iterator(&words) {
		// A line that wraps may leave a word's room at the end of each row.
		rows := math.ceil(text_width(line, font, pxu(SIZE_SMALL)) * 1.08 / room)
		height += max(rows, 1) * math.ceil(px(SIZE_SMALL) * 1.5)
	}
	at := tooltip_place({width, height}, margin)
	if clay.UI(clay.ID("tooltip"))({
		layout = {sizing = {clay.SizingFit({max = room + 2 * inset}), fit()}, padding = pad(SPACE_2, SPACE_1)},
		floating = {attachTo = .Root, offset = at, zIndex = 40, pointerCaptureMode = .Passthrough},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}) {
		label(break_long_words(text, font, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL, font)
	}
}

// Where a tooltip lies: under or over what it is about, or beside it, at the
// first place where it covers no control.
@(private = "file")
tooltip_place :: proc(size: [2]f32, margin: f32) -> (at: [2]f32) {
	of := clay.GetElementData({id = ui.over}).boundingBox
	gap := px(SPACE_1)
	left, top := of.x, of.y + of.height / 2 - size.y / 2
	places := [?][2]f32 {
		{left, of.y + of.height + gap}, {left, of.y - size.y - gap}, {of.x + of.width - size.x, of.y + of.height + gap}, {of.x + of.width - size.x, of.y - size.y - gap},
		{of.x + of.width + gap, top}, {of.x - size.x - gap, top},
		// Past the panel it is in.
		{ui.width - work_dock_width() * ui.scale - size.x - 2 * gap, top}, {px(LIST_WIDTH) + 2 * gap, top},
	}
	least := max(f32)
	for place in places {
		p := [2]f32{clamp(place.x, margin, max(ui.width - size.x - margin, margin)), clamp(place.y, margin, max(ui.height - size.y - margin, margin))}
		covered: f32
		box := clay.BoundingBox{p.x, p.y, size.x, size.y}
		if over := overlap(box, of); over > 0 {
			covered += over * 100
		}
		for ids in ([2][]u32{ui.last_order[:], ui.last_rows[:]}) {
			for id in ids {
				if id != ui.over {
					covered += overlap(box, clay.GetElementData({id = id}).boundingBox)
				}
			}
		}
		if covered < least {
			least, at = covered, p
		}
		if covered == 0 {
			break
		}
	}
	return
}

@(private = "file")
overlap :: proc(a, b: clay.BoundingBox) -> f32 {
	return max(min(a.x + a.width, b.x + b.width) - max(a.x, b.x), 0) * max(min(a.y + a.height, b.y + b.height) - max(a.y, b.y), 0)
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

// Notes of a run that are drawn at once; the log has them all.
@(private = "file")
NOTES_SHOWN :: 200

// A message in three lines at most; the rest is in its tooltip and its copy.
three_lines :: proc(text: string, room: f32) -> string {
	if room <= 0 {
		return ""
	}
	broken := break_long_words(text, .Regular, pxu(SIZE_BODY), room)
	if text_width(broken, .Regular, pxu(SIZE_BODY)) <= room * 2.7 && strings.count(broken, "\n") < 3 {
		return broken
	}
	return break_long_words(elide(strings.join(strings.fields(text, context.temp_allocator), " ", context.temp_allocator), .Regular, pxu(SIZE_BODY), room * 2.6), .Regular, pxu(SIZE_BODY), room)
}

// What the last run came to, over the button that made it: said in one line
// with its mark and an X, what it noted, and the ways on. file is what was
// made; next are the tools that can go on with it; saved what this save changed.
result_notice :: proc(id: string, ok: bool, text: string, file := "", notes: []string = nil, next: []presenters.Tool_Part = nil, saved: ^usecases.Saved = nil) -> (closed: bool) {
	if column(SPACE_1) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2)}}) {
			if clay.UI()({layout = {padding = {top = pxu(SPACE_1)}}}) {
				glyph(ok ? .Success : .Error, 16)
			}
			said := clay.ID(id, 9)
			room := element_width(said)
			if clay.UI(said)({layout = {sizing = {grow(), fit()}, padding = {top = pxu(3)}}, clip = {horizontal = true}}) {
				if clay.UI()({layout = {sizing = {room > 0 ? clay.SizingFixed(room) : grow(), fit()}}}) {
					body(three_lines(text, room))
				}
			}
			if text != "" && three_lines(text, room) != break_long_words(text, .Regular, pxu(SIZE_BODY), room) && hovered(said) {
				tooltip(text, .Regular)
			}
			closed = close_button(id)
		}
		details := len(notes) > 0 && (len(notes) > 1 || len(notes[0]) > 90)
		for note in details ? nil : notes {
			muted(note, SIZE_SMALL)
		}
		shown := ui.work.details == clay.ID(id).id
		if details && shown {
			if clay.UI(clay.ID(id, 7))({
				layout = {sizing = {grow(), clay.SizingFit({max = px(120)})}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				for note in notes[:min(len(notes), NOTES_SHOWN)] {
					muted(break_long_words(note, .Regular, pxu(SIZE_SMALL), px(work_dock_width() - 2 * SPACE_3)), SIZE_SMALL)
				}
				if len(notes) > NOTES_SHOWN {
					muted(fmt.tprintf("And %d more.", len(notes) - NOTES_SHOWN), SIZE_SMALL)
				}
			}
		}
		if row(SPACE_3) {
			if details && link(id, shown ? "Hide details" : fmt.tprintf("Details (%d)", len(notes)), 4, SIZE_SMALL) {
				ui.work.details = shown ? 0 : clay.ID(id).id
			}
			if !ok && link(id, "Copy details", 1, SIZE_SMALL) {
				copy_text(text)
			}
			if ok && file != "" {
				if link(id, show_in_file_manager_label(), 2, SIZE_SMALL) {
					open_path(filepath.dir(file))
				}
				if link(id, "Copy path", 3, SIZE_SMALL) {
					copy_text(file)
				}
			}
			// One that failed halfway has written over some of them, too.
			if saved != nil && usecases.saved_over(saved) && link(id, "Put the old one back", 5, SIZE_SMALL) {
				closed ||= usecases.save_put_back(app.services, saved)
				sync.atomic_store(&app.project.index.wrote, true)
			}
		}
		if saved != nil && saved.problem != "" {
			if row(SPACE_2) {
				glyph(.Error, SIZE_SMALL)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(break_long_words(saved.problem, .Regular, pxu(SIZE_SMALL), px(work_dock_width() - 2 * SPACE_3 - SIZE_SMALL - SPACE_2)), ui.theme.text, SIZE_SMALL)
				}
			}
		}
		if ok && file != "" && len(next) > 0 {
			if row(SPACE_3) {
				muted("Go on with", SIZE_SMALL)
				for part, i in next {
					info := presenters.TOOL_PARTS[part]
					name := info.choice != "" ? info.choice : presenters.TOOLS[info.tool].name
					if link(id, name, u32(10 + i), SIZE_SMALL) {
						made := strings.clone(file, context.temp_allocator)
						tool_open(part)
						tool_drops_give(&windows[TOOL_WINDOW[part]], {made})
					}
				}
			}
		}
	}
	return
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
	case .Info, .None, .Check, .Cross, .Chevron, .Spinner:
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
	append(&ui.rows, id.id)
	v := control_motion(id, hovered(id), selected)
	return {
		layout = {sizing = {grow(), clay.SizingFit({min = px(ROW_HEIGHT)})}, padding = pad(SPACE_2, 2), childGap = pxu(direction == .TopToBottom ? SPACE_1 : GAP), childAlignment = {y = .Center}, layoutDirection = direction},
		backgroundColor = ux_blend(ux_blend({}, t.widget, v.x), t.selection, v.y),
	}
}

// The outline of a list: the focus ring while the list has the focus.
list_frame :: proc(focused: bool) -> clay.BorderElementConfig {
	if focused && ui.keyed {
		return {color = ui.theme.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
	}
	return {color = ui.theme.border, width = clay.BorderOutside(1)}
}

// Something that is on or off: a box and what it turns on, which takes the
// click too; Space turns it. Reports a change.
check :: proc(id, text: string, checked: ^bool, enabled := true, index: u32 = 0, hint := "") -> (changed: bool) {
	t := ui.theme
	eid := clay.ID(id, index)
	focused := enabled && focusable(eid)
	if enabled && (clicked(eid) || focused && key_pressed(sdl.K_SPACE)) {
		focus_on(eid)
		checked^ = !checked^
		changed = true
	}
	if clay.UI(eid)({
		layout = {sizing = {fit(), clay.SizingFit({min = px(CONTROL_HEIGHT)})}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
	}) {
		check_box(eid, checked^, enabled, focused)
		if text != "" {
			label(text, enabled ? t.text : t.disabled, SIZE_SMALL)
		}
	}
	ui.explains = eid
	if hint != "" {
		tip(hint)
	}
	return
}

// The box of a check, or of a row that is one.
check_box :: proc(id: clay.ElementId, checked, enabled, focused: bool) {
	t := ui.theme
	edge := focused && ui.keyed ? t.focus : !enabled ? t.widget_border : hovered(id) ? t.text_muted : t.border_strong
	if clay.UI()({
		layout = {sizing = {fixed(16), fixed(16)}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = t.field,
		cornerRadius = clay.CornerRadiusAll(px(3)),
		border = {color = edge, width = clay.BorderOutside(1)},
	}) {
		if checked {
			glyph_colored(.Check, enabled ? t.accent_text : t.disabled, 12)
		}
	}
}

// One of a few: the choices in one box, the chosen one lighter. Each is never
// narrower than its name in the chosen weight, so choosing does not shift the
// rest. Reports a change.
segmented :: proc(id: string, choices: []string, selected: ^int, enabled := true) -> (changed: bool) {
	frame := clay.ID(id, CHOICE_FRAME)
	ui.explains = frame
	if clay.UI(frame)(choice_frame({fit(), fixed(CONTROL_HEIGHT)})) {
		for choice, i in choices {
			changed |= choice_cell(id, choice, i, selected, {clay.SizingFit({min = segment_width(choice)}), grow()}, enabled)
		}
	}
	return
}

// More exclusive choices than this are a drop-down: a grid of buttons has to be
// read in two directions.
CHOICES_SEEN :: 5

// The same over the width of a panel, in rows of equal cells when there are
// more than per_row; a drop-down with more than CHOICES_SEEN that don't fit one
// row, unless they are tiles that are compared by looking.
choices :: proc(id: string, names: []string, selected: ^int, per_row := 4, enabled := true, tiles := false, notes: []string = nil, groups: []string = nil, icons: []Maybe(Rail_Icon) = nil) -> (changed: bool) {
	if len(names) > CHOICES_SEEN && len(names) > per_row && !tiles {
		eid := clay.ID(id)
		ui.explains = eid
		open := ui.choosing == eid.id
		width := element_width(eid)
		if width <= 0 {
			// Its name fits in where it was never seen before; the room is known next.
			width = px(120)
			ui.again = true
		}
		changed = choice_menu(&ui.choosing_menu, id, &open, names, selected, width / ui.scale, notes, "Choose", groups = groups, icons = icons, enabled = enabled, at_least = 180, fill = true)
		if open {
			ui.choosing = eid.id
		} else if ui.choosing == eid.id {
			ui.choosing = 0
		}
		return
	}
	frame := choice_frame({grow(), fit()})
	frame.layout.layoutDirection = .TopToBottom
	across := min(per_row, len(names))
	frame_id := clay.ID(id, CHOICE_FRAME)
	ui.explains = frame_id
	if clay.UI(frame_id)(frame) {
		for first := 0; first < len(names); first += across {
			if clay.UI()({layout = {sizing = {grow(), fixed(CONTROL_HEIGHT - 4)}, childGap = pxu(2)}}) {
				for at in first ..< first + across {
					// An empty cell keeps the last row's as wide as the others.
					if at >= len(names) {
						if clay.UI()({layout = {sizing = {grow(), grow()}}}) {}
						continue
					}
					share := clay.SizingPercent(1 / f32(across))
					changed |= choice_cell(id, names[at], at, selected, {share, grow()}, enabled)
				}
			}
		}
	}
	return
}

@(private = "file")
CHOICE_FRAME :: 1 << 16

@(private = "file")
choice_frame :: proc(sizing: clay.Sizing) -> clay.ElementDeclaration {
	t := ui.theme
	return {
		layout = {sizing = sizing, padding = {pxu(2), pxu(2), pxu(2), pxu(2)}, childGap = pxu(2)},
		backgroundColor = t.choice,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}
}

@(private = "file")
choice_cell :: proc(id, text: string, at: int, selected: ^int, sizing: clay.Sizing, enabled: bool) -> (changed: bool) {
	t := ui.theme
	eid := clay.ID(id, u32(at))
	focused := enabled && focusable(eid)
	if enabled && (clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE))) && selected^ != at {
		focus_on(eid)
		selected^ = at
		changed = true
	}
	on := selected^ == at
	if clay.UI(eid)({
		layout = {sizing = sizing, padding = pad(SPACE_1, 0), childAlignment = {x = .Center, y = .Center}},
		backgroundColor = choice_fill(eid, on, enabled),
		cornerRadius = clay.CornerRadiusAll(px(CORNER - 1)),
		border = on && !focused ? clay.BorderElementConfig{color = t.choice_edge, width = clay.BorderOutside(1)} : action_focus(focused),
	}) {
		label(text, !enabled ? t.disabled : on ? t.text : t.text_muted, SIZE_SMALL, on ? .Semibold : .Regular, .None)
	}
	return
}

// One choice's width in a segmented control.
@(private = "file")
segment_width :: proc(choice: string) -> f32 {
	return math.ceil(text_width(choice, .Semibold, pxu(SIZE_SMALL))) + 2 * px(SPACE_2)
}

// How far something is, from 0 to 1000; a still bar when that is unknown.
progress_bar :: proc(permille: int) {
	t := ui.theme
	if clay.UI()({layout = {sizing = {grow(), fixed(4)}}, backgroundColor = t.field, cornerRadius = clay.CornerRadiusAll(px(2))}) {
		if permille >= 0 {
			if clay.UI()({layout = {sizing = {clay.SizingPercent(f32(clamp(permille, 0, 1000)) / 1000), grow()}}, backgroundColor = t.accent, cornerRadius = clay.CornerRadiusAll(px(2))}) {}
		}
	}
}

// A one-line text field with the editing keys of rule KM11.
Field :: struct {
	text:   [dynamic]u8,
	cursor: int,
	anchor: int,
}

// For a field that outlives the window it is first typed in, as a part of the
// bar in every window does: that window's memory goes with it.
field_shared :: proc(f: ^Field) {
	if f.text == nil {
		f.text.allocator = windows[.Main].ctx.allocator
	}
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
	if ui.pressed && hovered(eid) {
		f.cursor = field_offset_at(eid, f, ui.pointer.x, focused, width > 0 || path)
		f.anchor = f.cursor
		if ui.double {
			field_word(f)
		}
		ui.selecting, ui.select_from = eid.id, ui.pointer.x
		focus_on(eid)
		focused = true
	} else if focused && ui.selecting == eid.id && ui.down && !ui.double && abs(ui.pointer.x - ui.select_from) > px(3) {
		// What is dragged over is picked.
		ui.select_from = -1e6
		f.cursor = field_offset_at(eid, f, ui.pointer.x, true, width > 0 || path)
	}
	if focused {
		ui.text_field = true
		changed = field_edit(f)
	}

	t := ui.theme
	over := hovered(eid)
	if over {
		pointer_shape(.TEXT)
	}
	ui.explains = eid
	edge := field_edge(focused, over, invalid)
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
				s = path ? elide_middle(s, .Regular, pxu(SIZE_BODY), room) : elide(s, .Regular, pxu(SIZE_BODY), room, from_start = true)
			}
		}
	}
	if clay.UI(eid)({
		layout = {sizing = {sizing, fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}},
		backgroundColor = t.field,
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

// A field's outline shows that it takes the keys however it got them.
field_edge :: proc(focused, over, invalid: bool) -> clay.BorderElementConfig {
	t := ui.theme
	color := invalid ? t.error : focused ? t.accent_text : over ? t.border_strong : t.widget_border
	return {color = color, width = clay.BorderOutside(1)}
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

// Picks the word the cursor is in, up to what parts words in names and paths.
@(private = "file")
field_word :: proc(f: ^Field) {
	parts :: " /\\._-:|"
	from, to := f.cursor, f.cursor
	for from > 0 && strings.index_byte(parts, f.text[from - 1]) < 0 {
		from -= 1
	}
	for to < len(f.text) && strings.index_byte(parts, f.text[to]) < 0 {
		to += 1
	}
	f.anchor, f.cursor = from, to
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

@(private = "file")
KNOB :: 12

// A horizontal slider from 0 to 1: drag or click on it, or the arrow keys
// while it has the focus. Reports a changed value.
slider :: proc(id: string, fraction: f32) -> (value: f32, changed: bool) {
	t := ui.theme
	eid := clay.ID(id)
	focused := focusable(eid)
	if ui.pressed && hovered(eid) {
		ui.slider_drag = eid.id
		focus_on(eid)
	}
	if !ui.down {
		ui.slider_drag = 0
	}
	value = clamp(fraction, 0, 1)
	if ui.slider_drag == eid.id {
		if data := clay.GetElementData(eid); data.found && data.boundingBox.width > px(KNOB) {
			value = clamp((ui.pointer.x - data.boundingBox.x - px(KNOB) / 2) / (data.boundingBox.width - px(KNOB)), 0, 1)
			changed = true
		}
	}
	if focused {
		if key_pressed(sdl.K_RIGHT) {
			value, changed = min(value + 0.05, 1), true
		}
		if key_pressed(sdl.K_LEFT) {
			value, changed = max(value - 0.05, 0), true
		}
	}
	if clay.UI(eid)({
		layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, childAlignment = {y = .Center}},
		border = action_focus(focused),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		// The knob lies between the two parts of the bar, so that it is cut off
		// with them in a list that scrolls.
		width := max(element_width(eid) - px(KNOB), 0)
		if clay.UI()({layout = {sizing = {clay.SizingFixed(math.round(value * width)), fixed(4)}}, backgroundColor = t.accent, cornerRadius = {px(2), 0, px(2), 0}}) {}
		if clay.UI()({
			layout = {sizing = {fixed(KNOB), fixed(KNOB)}},
			backgroundColor = ui.slider_drag == eid.id || hovered(eid) ? t.text : t.text_muted,
			cornerRadius = clay.CornerRadiusAll(px(KNOB / 2)),
		}) {}
		if clay.UI()({layout = {sizing = {grow(), fixed(4)}}, backgroundColor = t.chosen, cornerRadius = {0, px(2), 0, px(2)}}) {}
	}
	return
}

mesh_row :: proc(id: clay.ElementId, selected: bool) -> clay.ElementDeclaration {
	d := list_row(id, selected)
	d.layout.childGap = pxu(SPACE_2)
	d.layout.sizing.height = fixed(ROW_HEIGHT)
	return d
}

mesh_reveal :: proc(list, id: clay.ElementId) -> bool {
	box := clay.GetElementData(list)
	item := clay.GetElementData(id)
	data := clay.GetScrollContainerData(list)
	if !data.found || !box.found || !item.found {
		return false
	}
	top := item.boundingBox.y - box.boundingBox.y
	if top < 0 || top + item.boundingBox.height > box.boundingBox.height {
		data.scrollPosition.y -= top - box.boundingBox.height * 0.3
		ui.again = true
	}
	return true
}

// Keep the command fields as the source of truth. Invalid imported values
// need a plain text editor until they are back in range.
mesh_number :: proc(id, name: string, f: ^Field, fallback, step, low, high: f32) -> bool {
	text := strings.trim_space(field_text(f))
	v, ok := strconv.parse_f32(text)
	invalid := text != "" && (!ok || v < low || v > high)
	if invalid {
		changed: bool
		if row(SPACE_2) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				label(name, ui.theme.text, SIZE_SMALL, wrap = .None)
			}
			changed = field(id, f, fmt.tprintf("%g", fallback), invalid = true, width = NUMBER_WIDTH)
		}
		return changed
	}
	if text == "" {
		v = fallback
	}
	if scrub(id, name, &v, step, low, high) {
		field_set(f, step >= 1 ? fmt.tprintf("%.0f", v) : fmt.tprintf("%g", v))
		return true
	}
	return false
}
