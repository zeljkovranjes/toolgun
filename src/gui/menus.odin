package main

import "core:fmt"
import "core:strings"

import sdl "vendor:sdl3"

import clay "../vendor/clay"

// A button that opens a list under it.
dropdown_button :: proc(id: clay.ElementId, text: string, width: f32 = 0, icon: Maybe(Rail_Icon) = nil, enabled := true) -> (activated: bool) {
	t := ui.theme
	focused := enabled && focusable(id)
	if shot.layout != "" {
		append(enabled ? &ui.openers : &ui.openers_off, id.id)
		layout_name_keep(id)
	}
	if enabled && clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE) || key_pressed(sdl.K_DOWN)) {
		focus_on(id)
		activated = true
	}
	if clay.UI(id)({
		layout = {sizing = {width > 0 ? fixed(width) : width < 0 ? grow() : fit(), fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = action_fill(id, false, t.widget),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = widget_edge(focused, hovered(id)),
	}) {
		if shape, has := icon.?; has {
			rail_icon(shape, enabled ? t.text_muted : t.disabled, 16)
		}
		label(text, enabled ? t.text : t.disabled, SIZE_SMALL, wrap = .None)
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
	// What a long one is searched for.
	find:        Field,
	// The row the arrow keys are on.
	at:          int,
	menu_drag: struct {
		on, moved: bool,
		press, from: f32,
	},
}

// Over the dialogs, which are at 50: some have a drop-down in them.
@(private = "file")
MENU_LAYER :: 60

// A drop-down: the choice on a button, the choices in a list under it while
// open, each with a note beside it (a team's ident) when notes has one, and an
// icon before it when icons has one. Choices of one group stand under its name.
// A long list is searched by typing. Arrows and Enter choose; the wheel, or
// dragging it, scrolls. Reports a new choice. The list is as wide as the
// button, or at_least when that is more; with fill the button takes all the
// room there is, width of it.
choice_menu :: proc(s: ^Choice_Menu, id: string, open: ^bool, choices: []string, selected: ^int, width: f32, notes: []string = nil, face := "", at_least: f32 = 0, groups: []string = nil, icons: []Maybe(Rail_Icon) = nil, enabled := true, fill := false) -> (changed: bool) {
	t := ui.theme
	choices := choices
	if shot.open_all {
		// A sweep of the layout: with more than any window has room for.
		many := make([dynamic]string, 0, 80, context.temp_allocator)
		append(&many, ..choices)
		for len(many) < 60 {
			append(&many, fmt.tprintf("Choice %d", len(many)))
		}
		choices = many[:]
	}
	opener := clay.ID(id)
	list_width := max(width, at_least)
	shown := selected^ >= 0 && selected^ < len(choices) ? choices[selected^] : face
	icon := selected^ >= 0 && selected^ < len(icons) ? icons[selected^] : nil
	if dropdown_button(opener, elide(shown, .Regular, pxu(SIZE_SMALL), px(width - (icon != nil ? 60 : 36))), fill ? -1 : width, icon, enabled) {
		open^ = !open^
		s.menu_reveal = open^
		s.menu_drag = {}
	}
	if !open^ {
		return
	}
	ui.menu_open = true
	opening := s.menu_reveal
	// The rows: a choice, or the head of the group of choice -1 - row.
	rows := make([dynamic]i32, 0, len(choices) + 8, context.temp_allocator)
	long := len(choices) >= LIST_SEARCH_FROM
	needle := long && !opening ? strings.to_lower(strings.trim_space(field_text(&s.find)), context.temp_allocator) : ""
	for choice, i in choices {
		if needle != "" && !strings.contains(strings.to_lower(choice, context.temp_allocator), needle) {
			continue
		}
		if needle == "" && i < len(groups) && groups[i] != "" && (i == 0 || groups[i - 1] != groups[i]) {
			append(&rows, i32(-1 - i))
		}
		append(&rows, i32(i))
	}
	list := clay.ID(id, 1)
	if ui.released && !s.menu_drag.moved && !clay.PointerOver(list) && !clay.PointerOver(opener) || ui.menu_esc || key_pressed(sdl.K_ESCAPE) {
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
			for row, k in rows {
				if int(row) == selected^ {
					s.at = k
				}
			}
			at := f32(s.at) * px(ROW_HEIGHT) - data.scrollContainerDimensions.height / 2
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
	around := px((long ? CONTROL_HEIGHT + SPACE_1 : 0) + 2 * SPACE_1 + 4)
	below := ui.height - face_box.y - face_box.height
	// Never higher than the side with more room.
	list_tall := min(f32(len(rows)) * px(ROW_HEIGHT), px(MENU_HEIGHT), max(below, face_box.y) - around)
	tall := list_tall + around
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
	if clay.UI(clay.ID("menu"))({
		layout = {sizing = {fixed(list_width), fit()}, padding = pad(0, SPACE_1), layoutDirection = .TopToBottom},
		floating = {attachTo = .ElementWithId, parentId = opener.id, attachment = attachment, offset = {0, above ? -px(2) : px(2)}, zIndex = MENU_LAYER},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}) {
		if long {
			find := clay.ID(fmt_tprint(id, "-find"))
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {pxu(SPACE_1), pxu(SPACE_1), 0, pxu(SPACE_1)}}}) {
				if field(fmt_tprint(id, "-find"), &s.find, fmt.tprintf("Search %d", len(choices))) {
					s.at = 0
				}
			}
			if opening {
				field_set(&s.find, "")
				focus_on(find)
			}
		}
		step := key_pressed(sdl.K_DOWN) ? 1 : key_pressed(sdl.K_UP) ? -1 : 0
		s.at = clamp(s.at, 0, max(len(rows) - 1, 0))
		if step != 0 && !opening {
			s.at = clamp(s.at + step, 0, max(len(rows) - 1, 0))
			if s.at < len(rows) && rows[s.at] < 0 {
				s.at = s.at + step >= 0 ? s.at + step : s.at + 1
			}
			if data.found {
				y := f32(s.at) * px(ROW_HEIGHT)
				room := data.scrollContainerDimensions.height
				data.scrollPosition.y = clamp(data.scrollPosition.y, -y, room - y - px(ROW_HEIGHT))
			}
		} else if s.at < len(rows) && rows[s.at] < 0 {
			s.at += 1
		}
		if !opening && s.at < len(rows) && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER)) {
			selected^, open^, changed = int(rows[s.at]), false, true
			focus_on(opener)
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			if clay.UI(list)({
				layout = {sizing = {grow(), clay.SizingFixed(max(list_tall, px(ROW_HEIGHT)))}, layoutDirection = .TopToBottom},
				clip = {vertical = true, childOffset = clay.GetScrollOffset()},
			}) {
				// Only what is in sight, of thousands too.
				first := clamp(int(-clay.GetScrollOffset().y / px(ROW_HEIGHT)) - 1, 0, len(rows))
				last := min(first + MENU_HEIGHT / ROW_HEIGHT + 3, len(rows))
				if first > 0 {
					if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(first) * px(ROW_HEIGHT))}}}) {}
				}
				for entry, k in rows[first:last] {
					if entry < 0 {
						if clay.UI()({layout = {sizing = {grow(), fixed(ROW_HEIGHT)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}}}) {
							label(groups[-1 - entry], t.text_muted, SIZE_SMALL, .Semibold, .None)
						}
						continue
					}
					i := int(entry)
					item := clay.ID(id, u32(i) + 2)
					if clicked(item) && !dragged {
						selected^ = i
						open^ = false
						changed = true
					}
					note := i < len(notes) ? notes[i] : ""
					row := list_row(item, i == selected^)
					row.layout.sizing.height = fixed(ROW_HEIGHT)
					if first + k == s.at && i != selected^ {
						row.backgroundColor = t.hover
					}
					if clay.UI(item)(row) {
						// Shortened, not clipped: a clipped part takes the wheel from the
						// list.
						room := px(list_width - 2 * SPACE_2 - 12)
						if len(icons) > 0 {
							room -= px(16 + SPACE_2)
							if shape, has := icons[i].?; has {
								rail_icon(shape, i == selected^ ? t.text : t.text_muted, 16)
							} else if clay.UI()({layout = {sizing = {fixed(16), fit()}}}) {}
						}
						if note == choices[i] {
							note = ""
						}
						if note != "" {
							note = elide(note, .Regular, pxu(SIZE_SMALL), px(list_width * 0.4))
							room -= text_width(note, .Regular, pxu(SIZE_SMALL)) + px(GAP)
						}
						if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
							label(elide_middle(choices[i], .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL, wrap = .None)
						}
						if note != "" {
							label(note, t.text_muted, SIZE_SMALL, .Regular, .None)
						}
					}
				}
				if last < len(rows) {
					if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(len(rows) - last) * px(ROW_HEIGHT))}}}) {}
				}
				if len(rows) == 0 {
					if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_1)}}) {
						muted("Nothing by that name", SIZE_SMALL)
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
	}
	return
}
