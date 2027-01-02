package main

import "core:fmt"
import "core:math"

import sdl "vendor:sdl3"

import "../domain/hold"
import clay "../vendor/clay"

// The holds over time under the view, and the menu a right-click opens there.

// Rows from the top: the holds, what is worth a look, the moments, the hands'
// moves and the parts' moves.
@(private = "file")
TOP :: 6
@(private = "file")
TALL :: 28
@(private = "file")
LOOK_ROW :: TOP + TALL + 2
@(private = "file")
MOMENT_ROW :: 49
@(private = "file")
HAND_ROW :: 62
@(private = "file")
PART_ROW :: 77
@(private = "file")
HOLD_STRIP_HEIGHT :: 86

@(private = "file")
Strip_Drag :: enum {
	Time,
	Border,
	Move,
}

// What on the strip was used last, or what its menu is about.
@(private = "file")
Strip_Use :: enum {
	None,
	Hold,
	Move,
	Moment,
}

@(private = "file")
strip: struct {
	drag:     Strip_Drag,
	border:   int,
	// Where a border or a move was taken, and whether it was moved from there.
	grab:     f32,
	moved:    bool,
	// Delete takes this away, once; the hold and the moment by their place.
	used:     Strip_Use,
	hold:     int,
	moment:   int,
	menu:     Strip_Use,
	menu_at:  [2]f32,
	// The menu was opened just now; it is above the pointer.
	menu_new: bool,
	menu_up:  bool,
}

// Set by the event watch, for the frame after it: a click can be over before
// that, so it is not looked for in the button's state.
hold_buttons: struct {
	right, middle: bool,
}

@(private = "file")
button_watch :: proc "c" (_: rawptr, event: ^sdl.Event) -> bool {
	if event.type == .MOUSE_BUTTON_DOWN && event.button.windowID == windows[.Hold].id && !windows[.Hold].hidden {
		hold_buttons.right ||= event.button.button == sdl.BUTTON_RIGHT
		hold_buttons.middle ||= event.button.button == sdl.BUTTON_MIDDLE
	}
	return true
}

hold_strip_open :: proc() {
	strip, hold_buttons = {}, {}
	_ = sdl.AddEventWatch(button_watch, nil)
}

hold_strip_close :: proc() {
	sdl.RemoveEventWatch(button_watch, nil)
}

// Takes away what was clicked on the strip last, and nothing after that.
hold_strip_delete :: proc() {
	used := strip.used
	strip.used = .None
	switch used {
	case .None:
	case .Hold:
		if hold_block_at(app.hold.time) == strip.hold {
			hold_remove()
		}
	case .Move:
		hold_group_remove()
	case .Moment:
		if strip.moment < len(hold_chosen().document.moments) && hold_moment_at(app.hold.time) == strip.moment {
			hold_moment_remove(strip.moment)
		}
	}
}

hold_strip :: proc() {
	s := &app.hold
	t := ui.theme
	right := hold_buttons.right
	hold_buttons.right = false
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = t.surface,
	}) {
		length := hold_seconds()
		// As wide as the longer word and the last time, so the strip stays.
		if clay.UI()({layout = {sizing = {clay.SizingFixed(text_width("Pause", .Regular, pxu(SIZE_BODY)) + 2 * px(SPACE_2) + 2), fit()}, childAlignment = {x = .Center}}}) {
			if button("hold-play", s.playing ? "Pause" : "Play", enabled = length > 0) || length > 0 && ui.focus != clay.ID("hold-play").id && act(.Play) {
				s.playing, s.loop = !s.playing, {}
				ui.again = true
			}
			act_tip(clay.ID("hold-play"), .Play)
		}
		id := clay.ID("hold-strip")
		focused := focusable(id)
		box := clay.GetElementData(id).boundingBox
		if clay.UI(id)({
			layout = {sizing = {grow(), fixed(HOLD_STRIP_HEIGHT)}},
			backgroundColor = t.field,
			border = list_frame(focused),
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			clip = {horizontal = true, vertical = true},
		}) {
			side := px(8)
			width := box.width - 2 * side
			if width <= 0 {
				ui.again = true
			} else if length > 0 {
				strip_input(id, box, width / length, side, length, right)
				strip_draw(id, box, width / length, side, length)
			}
		}
		if clay.UI()({layout = {sizing = {clay.SizingFixed(math.ceil(text_width(fmt.tprintf("%.2f s", max(length, 10)), .Regular, pxu(SIZE_SMALL)))), fit()}, childAlignment = {x = .Right}}}) {
			label(fmt.tprintf("%.2f s", s.time), t.text_muted, SIZE_SMALL, .Regular, .None)
		}
	}
	if !ui.down {
		ui.scrubbing = 0
	}
}

@(private = "file")
strip_border_near :: proc(box: clay.BoundingBox, pps, side: f32) -> int {
	near := -1
	blocks := hold_blocks()
	for i in 0 ..< len(blocks) - 1 {
		if abs(ui.pointer.x - box.x - side - blocks[i].to * pps) < px(6) {
			near = i
		}
	}
	return near
}

// The move or the moment whose mark is under the pointer, the chosen move
// first. index is the moment's while kind is .None, or -1.
@(private = "file")
strip_mark_near :: proc(box: clay.BoundingBox, pps, side: f32) -> (kind: Hold_Move_Kind, index: int) {
	index = -1
	y := ui.pointer.y - box.y
	if y < px((LOOK_ROW + 6 + MOMENT_ROW - 4) / 2) {
		return
	}
	d := hold_chosen().document
	best := px(8)
	x := ui.pointer.x - box.x - side
	switch {
	case y < px((MOMENT_ROW + HAND_ROW) / 2):
		for m, i in d.moments {
			if far := abs(m.at * pps - x); far < best {
				index, best = i, far
			}
		}
	case y < px((HAND_ROW + PART_ROW) / 2):
		for a, i in d.actions {
			if far := strip_far(a.at, pps, x, {.Hand, hold_which(), i}); far < best {
				kind, index, best = .Hand, i, far
			}
		}
	case:
		for p, i in d.parts {
			if far := strip_far(p.at, pps, x, {.Part, hold_which(), i}); far < best {
				kind, index, best = .Part, i, far
			}
		}
	}
	return
}

@(private = "file")
strip_far :: proc(at, pps, x: f32, move: Hold_Move) -> f32 {
	far := abs(at * pps - x)
	return app.hold.move == move ? far - px(3) : far
}

// A press on a mark, with either button: chooses it and goes there.
@(private = "file")
strip_take :: proc(kind: Hold_Move_Kind, index: int) {
	s := &app.hold
	if kind != .None {
		strip.used = .Move
		s.closed[.Moves] = false
		if s.move != {kind, hold_which(), index} {
			hold_move_choose(kind, index)
		}
		return
	}
	strip.used, strip.moment = .Moment, index
	hold_go(hold_chosen().document.moments[index].at)
	s.scope = int(Hold_Scope.Moment)
	s.closed[.Adjust] = false
}

@(private = "file")
strip_input :: proc(id: clay.ElementId, box: clay.BoundingBox, pps, side, length: f32, right: bool) {
	s := &app.hold
	at := clamp((ui.pointer.x - box.x - side) / pps, 0, length)
	over := hovered(id)
	if right && over && len(hold_blocks()) > 0 {
		focus_on(id)
		s.playing = false
		if kind, index := strip_mark_near(box, pps, side); index >= 0 {
			strip_take(kind, index)
		} else {
			s.time = at
			strip.used, strip.hold = .Hold, hold_block_at(at)
		}
		strip.menu, strip.menu_at, strip.menu_new = strip.used, ui.pointer, true
		ui.again = true
		return
	}
	if ui.pressed && over {
		focus_on(id)
		ui.scrubbing = id.id
		s.playing, s.loop = false, {}
		strip.used, strip.grab, strip.moved = .None, ui.pointer.x, false
		kind, index := strip_mark_near(box, pps, side)
		near := strip_border_near(box, pps, side)
		switch {
		case index >= 0:
			strip_take(kind, index)
			strip.drag = .Move
			if kind == .None {
				// A moment stays at its time.
				ui.scrubbing = 0
			}
		case near >= 0:
			strip.drag, strip.border = .Border, near
		case:
			strip.drag = .Time
			s.time = at
			if ui.pointer.y < box.y + px(LOOK_ROW) {
				strip.used, strip.hold = .Hold, hold_block_at(at)
			}
			if ui.double {
				hold_split()
				strip.hold = hold_block_at(at)
				// The new border is not dragged by the same press.
				ui.scrubbing = 0
			}
		}
	}
	if ui.scrubbing != id.id || !ui.down {
		return
	}
	strip.moved ||= abs(ui.pointer.x - strip.grab) > px(3)
	switch strip.drag {
	case .Time:
		s.time = at
		if strip.used == .Hold {
			strip.hold = hold_block_at(at)
		}
	case .Border:
		if !strip.moved || !hold_own_blocks() {
			return
		}
		own := hold_chosen().document.blocks
		if strip.border + 1 >= len(own) {
			return
		}
		low, high := own[strip.border].from + .05, own[strip.border + 1].to - .05
		to := clamp(at, low, max(low, high))
		if to != own[strip.border].to {
			own[strip.border].to, own[strip.border + 1].from = to, to
			hold_changed()
		}
		s.time = to
		tooltip(fmt.tprintf("%.2f s", to), .Regular)
	case .Move:
		if strip.moved {
			hold_move_drag(at)
			hold_move_show()
			action, part := hold_move_chosen()
			tooltip(fmt.tprintf("%.2f s", action != nil ? action.at : part != nil ? part.at : at), .Regular)
		}
	}
}

// What happens in a piece, as one would tell it.
@(private = "file")
hold_piece_name :: proc(blocks: []hold.Block, i: int) -> string {
	c := hold_chosen()
	switch b := blocks[i]; b.kind {
	case .Use:
		if c.item != nil && c.item.what != .None {
			return hold.WHATS[c.item.what].doing
		}
		return "Uses it"
	case .Free:
		if i == 0 {
			return "Not taken yet"
		}
		rests := [hold.Rest]string{.Fall = "Drops it", .Stay = "Lets go", .Back = "Puts it back", .Hip = "On the hip", .Shoulders = "On the back"}
		return rests[b.rest]
	case .Left, .Right, .Both:
		if i > 0 && blocks[i - 1].kind == .Free {
			return "Picks it up"
		}
		if b.kind == .Both {
			return "In both hands"
		}
		return b.kind == .Left ? "In the left hand" : "In the right hand"
	}
	return ""
}

@(private = "file")
strip_draw :: proc(id: clay.ElementId, box: clay.BoundingBox, pps, side, length: f32) {
	s := &app.hold
	t := ui.theme
	c := hold_chosen()
	blocks := hold_blocks()
	top, tall := px(TOP), px(TALL)
	here := hold_block_at(s.time)
	for b, i in blocks {
		x := side + b.from * pps
		w := (min(b.to, length) - b.from) * pps
		color := hold_color(b.kind)
		color.a = i == here ? 210 : 120
		if clay.UI()({
			layout = {sizing = {clay.SizingFixed(max(w - 1, 1)), clay.SizingFixed(tall)}, padding = {left = pxu(5)}, childAlignment = {y = .Center}},
			floating = {attachTo = .Parent, offset = {x, top}, zIndex = 11, clipTo = .AttachedParent, pointerCaptureMode = .Passthrough},
			backgroundColor = color,
		}) {
			if name := hold_piece_name(blocks, i); w > text_width(name, .Regular, pxu(SIZE_SMALL)) + px(10) {
				label(name, t.text, SIZE_SMALL, wrap = .None)
			}
		}
	}
	over := hovered(id)
	dragged := ui.scrubbing == id.id
	kind, index := strip_mark_near(box, pps, side)
	if !over || dragged {
		kind, index = .None, -1
	}
	border := dragged ? (strip.drag == .Border ? strip.border : -1) : over && index < 0 ? strip_border_near(box, pps, side) : -1
	if border >= 0 && border < len(blocks) {
		bar(side + blocks[border].to * pps - px(1.5), top - px(2), px(3), tall + px(4), t.focus, 13)
	}
	if c.result != nil {
		for m in c.result.marks {
			w := max((m.to - m.from) * pps, px(8))
			bar(side + (m.from + m.to) / 2 * pps - w / 2, px(LOOK_ROW), w, px(6), t.warning, 12)
		}
	}
	chosen := Hold_Scope(s.scope) == .Moment ? hold_moment_at(s.time) : -1
	for m, i in c.document.moments {
		size := px(i == chosen || kind == .None && i == index ? 10 : 8)
		if clay.UI()({
			layout = {sizing = {clay.SizingFixed(size), clay.SizingFixed(size)}},
			floating = {attachTo = .Parent, offset = {side + m.at * pps - size / 2, px(MOMENT_ROW) - size / 2}, zIndex = 13, clipTo = .AttachedParent, pointerCaptureMode = .Passthrough},
			backgroundColor = i == chosen ? t.focus : t.text,
			cornerRadius = clay.CornerRadiusAll(size / 2),
		}) {}
	}
	for a, i in c.document.actions {
		strip_mark(.Hand, i, a.at, a.stay, a.ease, side, pps, kind == .Hand && index == i)
	}
	for p, i in c.document.parts {
		strip_mark(.Part, i, p.at, p.stay, p.ease, side, pps, kind == .Part && index == i)
	}
	bar(side + s.time * pps - px(1), 0, px(2), box.height, t.active, 14)
	if !over || dragged || strip.menu != .None {
		return
	}
	if kind != .None {
		group := kind == .Hand ? c.document.actions[index].group : c.document.parts[index].group
		tooltip(fmt.tprintf(group > 0 ? "%s, part of a reload" : "%s", hold_move_text(kind, index)), .Regular)
		return
	}
	if index >= 0 {
		tooltip("Changed only here", .Regular)
		return
	}
	if c.result == nil {
		return
	}
	if border >= 0 {
		tooltip("Drag to change when", .Regular)
		return
	}
	at := (ui.pointer.x - box.x - side) / pps
	for m in c.result.marks {
		if at < m.from - .05 || at > m.to + .05 {
			continue
		}
		side_name := m.side == .Left ? "left" : "right"
		switch m.kind {
		case .Reach:
			tooltip(fmt.tprintf("The %s hand does not reach the item here.", side_name), .Regular)
		case .Jerk:
			tooltip("The item moves in a jerk here.", .Regular)
		case .Wrist:
			tooltip(fmt.tprintf("The %s wrist bends far here.", side_name), .Regular)
		case .Unsure:
			tooltip("Not sure what the hands do here.", .Regular)
		case .Away:
			tooltip(fmt.tprintf("The %s hand leaves here while only it holds the item.", side_name), .Regular)
		}
		break
	}
}

// A move under the holds; the chosen one also shows how long it takes.
@(private = "file")
strip_mark :: proc(kind: Hold_Move_Kind, index: int, at, stay, ease, side, pps: f32, over: bool) {
	t := ui.theme
	text, color := hold_move_mark(kind, index)
	chosen := app.hold.move == {kind, hold_which(), index}
	size := px(chosen || over ? 14 : 11)
	x, middle := side + at * pps, px(kind == .Hand ? HAND_ROW : PART_ROW)
	if chosen {
		dim := color
		dim.a = 110
		bar(x - ease * pps, middle - px(1.5), (stay + 2 * ease) * pps, px(3), dim, 11)
	}
	width := text_width(text, .Regular, u16(size))
	if clay.UI()({
		floating = {attachTo = .Parent, offset = {x - width / 2, middle - size / 2}, zIndex = chosen ? 16 : 15, clipTo = .AttachedParent, pointerCaptureMode = .Passthrough},
	}) {
		clay.TextDynamic(text, {textColor = over && !chosen ? t.focus : color, fontId = u16(Font.Regular), fontSize = u16(size), lineHeight = u16(size), wrapMode = .None})
	}
}

// ---- the menu ---------------------------------------------------------------------------------

@(private = "file")
menu_row :: proc(index: u32, text: string, chosen := false, enabled := true, inset: f32 = 0, dot := clay.Color{}) -> bool {
	t := ui.theme
	id := clay.ID("hold-menu-row", index)
	over := enabled && hovered(id)
	if clay.UI(id)({
		layout = {sizing = {grow(), fixed(ROW_HEIGHT)}, padding = {pxu(SPACE_2 + inset), pxu(SPACE_2), 0, 0}, childGap = pxu(GAP), childAlignment = {y = .Center}},
		backgroundColor = chosen ? t.selection : over ? t.hover : clay.Color{},
	}) {
		if dot.a > 0 {
			if clay.UI()({layout = {sizing = {fixed(8), fixed(8)}}, backgroundColor = dot, cornerRadius = clay.CornerRadiusAll(px(2))}) {}
		}
		label(text, enabled ? t.text : t.disabled, SIZE_BODY, chosen ? .Semibold : .Regular, .None)
	}
	return enabled && clicked(id)
}

@(private = "file")
menu_line :: proc() {
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(0, SPACE_1)}}) {
		if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(1)}}, backgroundColor = ui.theme.border}) {}
	}
}

// What can be done with the hold at the playhead, or with the mark that was
// clicked.
hold_strip_menu :: proc() {
	if strip.menu == .None {
		return
	}
	id := clay.ID("hold-menu")
	blocks := hold_blocks()
	gone := len(blocks) == 0
	#partial switch strip.menu {
	case .Move:
		action, part := hold_move_chosen()
		gone ||= action == nil && part == nil
	case .Moment:
		gone ||= strip.moment >= len(hold_chosen().document.moments)
	}
	if gone || ui.pressed && !hovered(id) || key_pressed(sdl.K_ESCAPE) {
		strip.menu = .None
		return
	}
	_, together := hold_move_group()
	free := strip.menu == .Hold && blocks[hold_block_at(app.hold.time)].kind == .Free
	magazine := strip.menu == .Hold && hold_magazine() != ""
	rows, lines := 1, 0
	#partial switch strip.menu {
	case .Move:
		rows = together > 1 ? 2 : 1
	case .Hold:
		rows, lines = len(HOLD_KINDS) + 3 + (free ? len(hold.Rest) : 0) + (magazine ? 1 : 0), 1
	}
	width := px(180)
	height := f32(rows) * px(ROW_HEIGHT) + f32(lines) * (1 + 2 * px(SPACE_1)) + 2 * px(SPACE_1)
	low := ui.height - px(STATUS_HEIGHT)
	if strip.menu_new {
		strip.menu_new = false
		strip.menu_up = strip.menu_at.y + height > low
	}
	y := strip.menu_up ? strip.menu_at.y - height : min(strip.menu_at.y, low - height)
	at := [2]f32{clamp(strip.menu_at.x, px(SPACE_1), ui.width - width - px(SPACE_1)), max(px(SPACE_1), y)}
	t := ui.theme
	if clay.UI(id)({
		layout = {sizing = {clay.SizingFixed(width), fit()}, padding = pad(0, SPACE_1), layoutDirection = .TopToBottom},
		floating = {attachTo = .Root, offset = at, zIndex = 30},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}) {
		switch strip.menu {
		case .None:
		case .Hold:
			strip_hold_rows(blocks[hold_block_at(app.hold.time)], len(blocks), magazine)
		case .Move:
			if menu_row(30, "Remove this move") {
				hold_move_remove()
				strip.menu, strip.used = .None, .None
			} else if together > 1 && menu_row(31, "Remove whole reload") {
				hold_group_remove()
				strip.menu, strip.used = .None, .None
			}
		case .Moment:
			if menu_row(32, "Remove this moment") {
				hold_moment_remove(strip.moment)
				strip.menu, strip.used = .None, .None
			}
		}
	}
}

@(private = "file")
strip_hold_rows :: proc(block: hold.Block, count: int, magazine: bool) {
	for kind, i in HOLD_KINDS {
		if menu_row(u32(i), HOLD_KIND_NAMES[kind], kind == block.kind, dot = hold_color(kind)) {
			hold_set_kind(kind)
			// Where the item is then is asked next.
			strip.menu = kind == .Free ? .Hold : .None
		}
	}
	if block.kind == .Free {
		for name, rest in HOLD_REST_NAMES {
			if menu_row(10 + u32(rest), name, rest == block.rest, inset = 14) {
				hold_set_rest(rest)
				strip.menu = .None
			}
		}
	}
	menu_line()
	if menu_row(20, "Split here", enabled = hold_can_split()) {
		hold_split()
		strip.menu = .None
	}
	if menu_row(21, "Remove this piece", enabled = count > 1) {
		hold_remove()
		strip.menu, strip.used = .None, .None
	}
	if magazine {
		why := hold_reload_why()
		if menu_row(23, "Reload here", enabled = why == "") {
			hold_add_reload()
			strip.menu, strip.used = .None, .Move
		}
		if why != "" && hovered(clay.ID("hold-menu-row", 23)) {
			tooltip(why, .Regular)
		}
	}
	if menu_row(22, "Find again", enabled = hold_can_find()) {
		hold_find_again()
		strip.menu, strip.used = .None, .None
	}
}

hold_color :: proc(kind: hold.Block_Kind) -> clay.Color {
	t := ui.theme
	switch kind {
	case .Left:
		return HOLD_LEFT
	case .Right:
		return HOLD_RIGHT
	case .Both:
		return t.success
	case .Use:
		return t.error
	case .Free:
	}
	return t.disabled
}

// Each hand's own colour, here and in the view.
HOLD_LEFT :: clay.Color{0x4D, 0x9D, 0xF0, 255}
HOLD_RIGHT :: clay.Color{0xE0, 0x6C, 0xC0, 255}
