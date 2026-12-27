package main

import "core:fmt"

import sdl "vendor:sdl3"

import "../domain/hold"
import clay "../vendor/clay"

// The holds over time under the view, and the menu a right-click opens there.

@(private = "file")
TOP :: 6
@(private = "file")
TALL :: 28
@(private = "file")
STRIP_HEIGHT :: 64

@(private = "file")
Strip_Drag :: enum {
	Time,
	Border,
	Move,
}

@(private = "file")
strip: struct {
	// Set by the event watch, for the frame after it.
	right:   bool,
	drag:    Strip_Drag,
	border:  int,
	// Where a border or a move was taken, and whether it was moved from there.
	grab:    f32,
	moved:   bool,
	// Whether a move was chosen here last, not a hold.
	on_move: bool,
	menu:    bool,
	menu_at: [2]f32,
}

// A right-click can be over before the next frame, so it is not looked for in
// the button's state.
@(private = "file")
right_click :: proc "c" (_: rawptr, event: ^sdl.Event) -> bool {
	if event.type == .MOUSE_BUTTON_DOWN && event.button.button == 3 && event.button.windowID == windows[.Hold].id {
		strip.right = true
	}
	return true
}

hold_strip_open :: proc() {
	strip = {}
	_ = sdl.AddEventWatch(right_click, nil)
}

hold_strip_close :: proc() {
	sdl.RemoveEventWatch(right_click, nil)
}

// What Delete takes away while the strip was used last.
hold_strip_delete :: proc() {
	if action, part := hold_move_chosen(); strip.on_move && (action != nil || part != nil) {
		hold_move_remove()
	} else {
		hold_remove()
	}
}

hold_strip :: proc() {
	s := &app.hold
	t := ui.theme
	right := strip.right
	strip.right = false
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = t.surface,
		border = {color = t.window_border, width = {top = 1}},
	}) {
		length := hold_seconds()
		if button("hold-play", s.playing ? "Pause" : "Play", enabled = length > 0) || length > 0 && ui.focus != clay.ID("hold-play").id && !ui.text_input && key_pressed(sdl.K_SPACE) {
			s.playing = !s.playing
			ui.again = true
		}
		id := clay.ID("hold-strip")
		focused := focusable(id)
		box := clay.GetElementData(id).boundingBox
		if clay.UI(id)({
			layout = {sizing = {grow(), fixed(STRIP_HEIGHT)}},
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
		label(fmt.tprintf("%.2f s", s.time), t.text_muted, SIZE_SMALL, .Mono, .None)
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

// The move whose mark is under the pointer, the chosen one first.
@(private = "file")
strip_move_near :: proc(box: clay.BoundingBox, pps, side: f32) -> (kind: Hold_Move_Kind, index: int) {
	if ui.pointer.y < box.y + px(TOP + TALL + 6) {
		return
	}
	d := hold_chosen().document
	best := px(8)
	x := ui.pointer.x - box.x - side
	consider :: proc(kind: ^Hold_Move_Kind, index: ^int, best: ^f32, of: Hold_Move_Kind, i: int, far: f32) {
		chosen := app.hold.move == {of, hold_which(), i}
		if d := chosen ? far - px(3) : far; d < best^ {
			kind^, index^, best^ = of, i, d
		}
	}
	for a, i in d.actions {
		consider(&kind, &index, &best, .Hand, i, abs(a.at * pps - x))
	}
	for p, i in d.parts {
		consider(&kind, &index, &best, .Part, i, abs(p.at * pps - x))
	}
	return
}

@(private = "file")
strip_input :: proc(id: clay.ElementId, box: clay.BoundingBox, pps, side, length: f32, right: bool) {
	s := &app.hold
	at := clamp((ui.pointer.x - box.x - side) / pps, 0, length)
	over := hovered(id)
	if over && ui.work.message == "" {
		work_status("Click to go there · drag a border to move it · double-click to split · right-click for more")
	}
	if right && over && len(hold_blocks()) > 0 {
		focus_on(id)
		s.playing, s.time = false, at
		strip.on_move, strip.menu, strip.menu_at = false, true, ui.pointer
		ui.again = true
		return
	}
	if ui.pressed && over {
		focus_on(id)
		ui.scrubbing = id.id
		s.playing = false
		strip.on_move, strip.grab, strip.moved = false, ui.pointer.x, false
		kind, index := strip_move_near(box, pps, side)
		near := strip_border_near(box, pps, side)
		switch {
		case kind != .None:
			strip.drag, strip.on_move = .Move, true
			s.closed[.Moves] = false
			if s.move != {kind, hold_which(), index} {
				hold_move_choose(kind, index)
			}
		case near >= 0:
			strip.drag, strip.border = .Border, near
		case:
			strip.drag = .Time
			s.time = at
			if ui.double {
				hold_split()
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
	case .Border:
		if !strip.moved || !hold_own_blocks() {
			return
		}
		own := hold_chosen().document.blocks
		if strip.border + 1 >= len(own) {
			return
		}
		low, high := own[strip.border].from + .05, own[strip.border + 1].to - .05
		if to := clamp(at, low, max(low, high)); to != own[strip.border].to {
			own[strip.border].to, own[strip.border + 1].from = to, to
			hold_changed()
		}
	case .Move:
		if strip.moved {
			hold_move_time(at)
			hold_move_show()
		}
	}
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
		bar(x, top, max(w - 1, 1), tall, color, 11)
		if w > text_width(HOLD_KIND_NAMES[b.kind], .Regular, pxu(SIZE_SMALL)) + px(10) {
			tag(x + px(5), top + (tall - px(SIZE_SMALL) * 1.3) / 2, HOLD_KIND_NAMES[b.kind], t.text, 12)
		}
	}
	over := hovered(id)
	dragged := ui.scrubbing == id.id
	kind, index := strip_move_near(box, pps, side)
	if !over || dragged {
		kind = .None
	}
	border := dragged ? (strip.drag == .Border ? strip.border : -1) : over && kind == .None ? strip_border_near(box, pps, side) : -1
	if border >= 0 && border < len(blocks) {
		bar(side + blocks[border].to * pps - px(1.5), top - px(2), px(3), tall + px(4), t.focus, 13)
	}
	if c.result != nil {
		for m in c.result.marks {
			bar(side + m.from * pps, top + tall + px(4), max((m.to - m.from) * pps, px(3)), px(4), t.warning, 12)
		}
	}
	for m in c.document.moments {
		if clay.UI()({
			layout = {sizing = {fixed(6), fixed(6)}},
			floating = {attachTo = .Parent, offset = {side + m.at * pps - px(3), top + tall + px(3)}, zIndex = 13, clipTo = .AttachedParent, pointerCaptureMode = .Passthrough},
			backgroundColor = t.text,
			cornerRadius = clay.CornerRadiusAll(px(3)),
		}) {}
	}
	for a, i in c.document.actions {
		strip_mark(.Hand, i, a.at, a.stay, a.ease, side, pps, over && kind == .Hand && index == i)
	}
	for p, i in c.document.parts {
		strip_mark(.Part, i, p.at, p.stay, p.ease, side, pps, over && kind == .Part && index == i)
	}
	bar(side + s.time * pps - px(1), 0, px(2), box.height, t.active, 14)
	if !over || dragged || strip.menu {
		return
	}
	if kind != .None {
		tooltip(hold_move_text(kind, index), .Regular)
		return
	}
	if c.result == nil {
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
	x, middle := side + at * pps, px(TOP + TALL + 18)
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

// What can be done with the hold at the playhead.
hold_strip_menu :: proc() {
	if !strip.menu {
		return
	}
	t := ui.theme
	id := clay.ID("hold-menu")
	blocks := hold_blocks()
	if len(blocks) == 0 || ui.pressed && !hovered(id) || key_pressed(sdl.K_ESCAPE) {
		strip.menu = false
		return
	}
	block := blocks[hold_block_at(app.hold.time)]
	// Let go adds its rows below, so nothing moves away from the pointer.
	width, room := px(180), px(14 * ROW_HEIGHT + 4 * SPACE_1 + 4)
	at := [2]f32{clamp(strip.menu_at.x, px(SPACE_1), ui.width - width - px(SPACE_1)), max(px(SPACE_1), min(strip.menu_at.y, ui.height - px(STATUS_HEIGHT) - room))}
	if clay.UI(id)({
		layout = {sizing = {clay.SizingFixed(width), fit()}, padding = pad(0, SPACE_1), layoutDirection = .TopToBottom},
		floating = {attachTo = .Root, offset = at, zIndex = 30},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}) {
		for kind, i in HOLD_KINDS {
			if menu_row(u32(i), HOLD_KIND_NAMES[kind], kind == block.kind, dot = hold_color(kind)) {
				hold_set_kind(kind)
				// Where the item is then is asked next.
				strip.menu = kind == .Free
			}
		}
		if block.kind == .Free {
			for name, rest in HOLD_REST_NAMES {
				if menu_row(10 + u32(rest), name, rest == block.rest, inset = 14) {
					hold_set_rest(rest)
					strip.menu = false
				}
			}
		}
		menu_line()
		if menu_row(20, "Split here", enabled = hold_can_split()) {
			hold_split()
			strip.menu = false
		}
		if menu_row(21, "Remove", enabled = len(blocks) > 1) {
			hold_remove()
			strip.menu = false
		}
		if hold_can_reload() && menu_row(23, "Reload here") {
			hold_add_reload()
			strip.menu = false
		}
		if menu_row(22, "Find again", enabled = hold_can_find()) {
			hold_find_again()
			strip.menu = false
		}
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
