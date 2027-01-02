package main

import sdl "vendor:sdl3"

import clay "../vendor/clay"

// A button that opens a list under it.
dropdown_button :: proc(id: clay.ElementId, text: string, width: f32 = 0) -> (activated: bool) {
	t := ui.theme
	focused := focusable(id)
	if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE) || key_pressed(sdl.K_DOWN)) {
		focus_on(id)
		activated = true
	}
	if clay.UI(id)({
		layout = {sizing = {width > 0 ? fixed(width) : fit(), fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = action_fill(id, false, t.widget),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = widget_edge(focused, hovered(id)),
	}) {
		label(text, t.text, SIZE_SMALL, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		chevron()
	}
	return
}

// A small downward caret, drawn as two strokes.
chevron :: proc() {
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Glyph_Draw{.Chevron, ui.theme.text_muted}
	if clay.UI()({layout = {sizing = {fixed(10), fixed(10)}}, custom = {customData = draw}}) {}
}

// The longest a drop-down's list grows before it scrolls.
@(private = "file")
MENU_HEIGHT :: 264

Choice_Menu :: struct {
	menu_reveal: bool,
	menu_drag: struct {
		on, moved: bool,
		press, from: f32,
	},
}

// Over the dialogs, which are at 50: some have a drop-down in them.
@(private = "file")
MENU_LAYER :: 60

// A drop-down: the choice on a button, the choices in a list under it while
// open, each with a note beside it (a team's ident) when notes has one. A
// long list scrolls with the wheel or by dragging it. Reports a new choice.
// The list is as wide as the button, or at_least when that is more.
choice_menu :: proc(s: ^Choice_Menu, id: string, open: ^bool, choices: []string, selected: ^int, width: f32, notes: []string = nil, face := "", at_least: f32 = 0) -> (changed: bool) {
	t := ui.theme
	opener := clay.ID(id)
	list_width := max(width, at_least)
	shown := selected^ >= 0 && selected^ < len(choices) ? choices[selected^] : face
	if dropdown_button(opener, elide(shown, .Regular, pxu(SIZE_SMALL), px(width - 36)), width) {
		open^ = !open^
		s.menu_reveal = open^
		s.menu_drag = {}
	}
	if !open^ {
		return
	}
	list := clay.ID(id, 1)
	if ui.released && !s.menu_drag.moved && !clay.PointerOver(list) && !clay.PointerOver(opener) || key_pressed(sdl.K_ESCAPE) {
		open^ = false
		return
	}
	// Dragging moves the list as a finger would; a drag is not a choice.
	drag := &s.menu_drag
	data := clay.GetScrollContainerData(list)
	if data.found {
		room := data.contentDimensions.height - data.scrollContainerDimensions.height
		if s.menu_reveal {
			// The choice in the middle of the list as it opens.
			s.menu_reveal = false
			at := f32(max(selected^, 0)) * px(ROW_HEIGHT) - data.scrollContainerDimensions.height / 2
			data.scrollPosition.y = -clamp(at, 0, max(room, 0))
		}
		if ui.pressed && hovered(list) {
			drag^ = {on = true, press = ui.pointer.y, from = data.scrollPosition.y}
		}
		if drag.on && ui.down {
			if abs(ui.pointer.y - drag.press) > px(4) {
				drag.moved = true
			}
			if drag.moved {
				data.scrollPosition.y = clamp(drag.from + ui.pointer.y - drag.press, -max(room, 0), 0)
				ui.again = true
			}
		}
	}
	dragged := drag.moved
	if !ui.down {
		drag^ = {}
	}
	// Under the button's other end where it would leave the window, and over it
	// where there is no room below and more above.
	face_box := clay.GetElementData(opener).boundingBox
	tall := px(min(f32(len(choices)) * ROW_HEIGHT, MENU_HEIGHT) + 2 * SPACE_1 + 2)
	below := ui.height - face_box.y - face_box.height
	above := tall > below && face_box.y > below
	right := face_box.x + px(list_width) > ui.width
	attachment := clay.FloatingAttachPoints{element = .LeftTop, parent = .LeftBottom}
	switch {
	case above && right:
		attachment = {element = .RightBottom, parent = .RightTop}
	case above:
		attachment = {element = .LeftBottom, parent = .LeftTop}
	case right:
		attachment = {element = .RightTop, parent = .RightBottom}
	}
	if clay.UI()({
		layout = {sizing = {fixed(list_width), fit()}, padding = pad(0, SPACE_1)},
		floating = {attachTo = .ElementWithId, parentId = opener.id, attachment = attachment, offset = {0, above ? -px(2) : px(2)}, zIndex = MENU_LAYER},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}) {
		if clay.UI(list)({
			layout = {sizing = {grow(), clay.SizingFit({max = px(MENU_HEIGHT)})}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			for choice, i in choices {
				item := clay.ID(id, u32(i) + 2)
				if clicked(item) && !dragged {
					selected^ = i
					open^ = false
					changed = true
				}
				note := i < len(notes) ? notes[i] : ""
				if clay.UI(item)(list_row(item, i == selected^)) {
					// Shortened, not clipped: a clipped part takes the wheel from the
					// list.
					room := px(list_width - 2 * SPACE_2 - 12)
					if note == choice {
						note = ""
					}
					if note != "" {
						note = elide(note, .Regular, pxu(SIZE_SMALL), px(list_width * 0.4))
						room -= text_width(note, .Regular, pxu(SIZE_SMALL)) + px(GAP)
					}
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(elide(choice, .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL, wrap = .None)
					}
					if note != "" {
						label(note, t.text_muted, SIZE_SMALL, .Regular, .None)
					}
				}
			}
		}
		// Where the list is, when it scrolls: a thumb in a track beside it.
		if data.found && data.contentDimensions.height > data.scrollContainerDimensions.height + 1 {
			view := data.scrollContainerDimensions.height
			whole := data.contentDimensions.height
			thumb := max(px(16), view * view / whole)
			top := -data.scrollPosition.y / (whole - view) * (view - thumb)
			if clay.UI()({layout = {sizing = {fixed(7), grow()}, padding = {0, pxu(4), u16(max(top, 0)), 0}}}) {
				if clay.UI()({
					layout = {sizing = {grow(), clay.SizingFixed(thumb)}},
					backgroundColor = t.text_muted,
					cornerRadius = clay.CornerRadiusAll(px(1.5)),
				}) {}
			}
		}
	}
	return
}
