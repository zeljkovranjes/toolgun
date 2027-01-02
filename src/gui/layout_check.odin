package main

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"

import clay "../vendor/clay"

// --check-layout NAME with --screenshot: reads the picture's own layout and prints
// what is not in line, lies over something else, is cut off or leaves its
// panel, and how many controls, texts and lines are in sight. One line each:
//
//   LAYOUT NAME controls 31 texts 40 lines 3 colours 9
//   BAD NAME edge: lod-surface is 2 px beside lod-weight
//
// Nothing of it runs but for a picture.

@(private = "file")
Seen_Kind :: enum {
	Control,
	Text,
}

@(private = "file")
Seen :: struct {
	kind: Seen_Kind,
	// As it is laid out, and what of it the clips leave in sight.
	box:  clay.BoundingBox,
	clip: clay.BoundingBox,
	// The innermost clip it is in, by its number.
	pane: int,
	z:    i16,
	name: string,
}

@(private = "file")
right :: proc(b: clay.BoundingBox) -> f32 {return b.x + b.width}
@(private = "file")
bottom :: proc(b: clay.BoundingBox) -> f32 {return b.y + b.height}

@(private = "file")
both_in :: proc(a, b: clay.BoundingBox) -> clay.BoundingBox {
	x, y := max(a.x, b.x), max(a.y, b.y)
	return {x, y, max(min(right(a), right(b)) - x, 0), max(min(bottom(a), bottom(b)) - y, 0)}
}

@(private = "file")
over_each_other :: proc(a, b: clay.BoundingBox, by: f32) -> bool {
	both := both_in(a, b)
	return both.width > by && both.height > by
}

@(private = "file")
holds_all :: proc(a, b: clay.BoundingBox) -> bool {
	return a.x <= b.x + 1 && a.y <= b.y + 1 && right(a) >= right(b) - 1 && bottom(a) >= bottom(b) - 1
}

layout_report :: proc(commands: ^clay.ClayArray(clay.RenderCommand)) {
	if shot.layout == "" {
		return
	}
	context.allocator = context.temp_allocator
	window := clay.BoundingBox{0, 0, ui.width, ui.height}
	clips := make([dynamic]clay.BoundingBox)
	panes := make([dynamic]int)
	append(&clips, window)
	append(&panes, 0)
	pane_boxes := make([dynamic]clay.BoundingBox)
	append(&pane_boxes, window)
	seen := make([dynamic]Seen)
	colours := make(map[[4]u8]bool)
	lines := 0
	focusable_ids := make(map[u32]bool)
	for id in ui.order {
		focusable_ids[id] = true
	}
	found := make(map[u32]bool)
	for i in 0 ..< commands.length {
		c := clay.RenderCommandArray_Get(commands, i)
		clip := clips[len(clips) - 1]
		put :: proc(seen: ^[dynamic]Seen, found: ^map[u32]bool, c: ^clay.RenderCommand, clip: clay.BoundingBox, pane: int) {
			if c.id not_in found {
				found[c.id] = true
				append(seen, Seen{.Control, c.boundingBox, clip, pane, c.zIndex, layout_name(c.id)})
			}
		}
		#partial switch c.commandType {
		case .ScissorStart:
			append(&clips, both_in(clip, c.boundingBox))
			append(&panes, len(pane_boxes))
			append(&pane_boxes, c.boundingBox)
		case .ScissorEnd:
			if len(clips) > 1 {
				pop(&clips)
				pop(&panes)
			}
		case .Rectangle:
			fill := c.renderData.rectangle.backgroundColor
			if fill.a > 0 && both_in(c.boundingBox, clip).height > 0 {
				colours[{u8(fill.r), u8(fill.g), u8(fill.b), u8(fill.a)}] = true
				if min(c.boundingBox.width, c.boundingBox.height) <= px(2) && max(c.boundingBox.width, c.boundingBox.height) > px(40) {
					lines += 1
				}
			}
			if c.id in focusable_ids {
				put(&seen, &found, c, clip, panes[len(panes) - 1])
			}
		case .Border:
			b := c.renderData.border
			if b.color.a > 0 && b.width != {} && both_in(c.boundingBox, clip).height > 0 && c.boundingBox.width > px(40) && c.id not_in focusable_ids {
				lines += 1
			}
			if c.id in focusable_ids {
				put(&seen, &found, c, clip, panes[len(panes) - 1])
			}
		case .Text:
			t := c.renderData.text
			colours[{u8(t.textColor.r), u8(t.textColor.g), u8(t.textColor.b), 255}] = true
			append(&seen, Seen{.Text, c.boundingBox, clip, panes[len(panes) - 1], c.zIndex, strings.clone(string(t.stringContents.chars[:t.stringContents.length]))})
		}
	}
	// Controls without a fill of their own are where the layout has them.
	for id in ui.order {
		if id not_in found {
			if data := clay.GetElementData({id = id}); data.found {
				append(&seen, Seen{.Control, data.boundingBox, window, -1, 0, layout_name(id)})
			}
		}
	}
	controls, texts := 0, 0
	visible := make([dynamic]Seen)
	for s in seen {
		if part := both_in(s.box, s.clip); part.width < 1 || part.height < s.box.height * .5 || s.box.width <= 0 {
			continue
		}
		append(&visible, s)
		if s.kind == .Control {
			controls += 1
		} else {
			texts += 1
		}
	}
	fmt.printfln("LAYOUT %s %.0f controls %d texts %d lines %d colours %d", shot.layout, ui.width, controls, texts, lines, len(colours))
	said := make(map[string]bool)
	bad :: proc(said: ^map[string]bool, what: string) {
		if what not_in said {
			said[strings.clone(what)] = true
			fmt.printfln("BAD %s %.0f %s", shot.layout, ui.width, what)
		}
	}
	for a, i in visible {
		// Cut off at a side, or out of the window.
		if a.box.x < a.clip.x - 1 || right(a.box) > right(a.clip) + 1 {
			bad(&said, fmt.tprintf("cut: %s ends %.0f px outside", a.name, max(a.clip.x - a.box.x, right(a.box) - right(a.clip))))
		} else if a.box.x < -1 || right(a.box) > ui.width + 1 || bottom(a.box) > ui.height + 1 && a.pane <= 0 {
			bad(&said, fmt.tprintf("outside: %s leaves the window", a.name))
		}
		for b in visible[i + 1:] {
			if a.z != b.z {
				continue
			}
			if a.kind == .Text && b.kind == .Text || a.kind == .Control && b.kind == .Control {
				if over_each_other(a.box, b.box, 1.5) && !holds_all(a.box, b.box) && !holds_all(b.box, a.box) {
					bad(&said, fmt.tprintf("over: %s lies over %s", a.name, b.name))
				}
			} else {
				text, control := a.kind == .Text ? a : b, a.kind == .Text ? b : a
				if over_each_other(text.box, control.box, 1.5) && !holds_all(control.box, text.box) {
					bad(&said, fmt.tprintf("over: the text %s lies over %s", text.name, control.name))
				}
			}
			if a.kind != .Control || b.kind != .Control || a.pane != b.pane {
				continue
			}
			// One over the other: their edges are the same, or plainly not.
			gap := max(a.box.y, b.box.y) - min(bottom(a.box), bottom(b.box))
			if gap >= 0 && gap < px(40) {
				if d := abs(a.box.x - b.box.x); d > .6 && d < px(4) {
					bad(&said, fmt.tprintf("edge: %s starts %.1f px beside %s", a.name, d, b.name))
				}
				if d := abs(right(a.box) - right(b.box)); d > .6 && d < px(4) && abs(a.box.width - b.box.width) < px(60) {
					bad(&said, fmt.tprintf("edge: %s ends %.1f px beside %s", a.name, d, b.name))
				}
			}
			// Beside each other: on one middle line.
			side := max(a.box.x, b.box.x) - min(right(a.box), right(b.box))
			if side >= 0 && side < px(40) && both_in({0, a.box.y, 1, a.box.height}, {0, b.box.y, 1, b.box.height}).height > min(a.box.height, b.box.height) * .5 {
				if d := abs(a.box.y + a.box.height / 2 - b.box.y - b.box.height / 2); d > .75 && d < px(6) {
					bad(&said, fmt.tprintf("line: %s is %.1f px higher or lower than %s", a.name, d, b.name))
				}
			}
		}
	}
	// Rows of the same kind, one under the other: the same way apart.
	rows := make([dynamic]Seen)
	for s in visible {
		if s.kind == .Control {
			append(&rows, s)
		}
	}
	slice.sort_by(rows[:], proc(a, b: Seen) -> bool {
		if a.pane != b.pane {
			return a.pane < b.pane
		}
		if abs(a.box.x - b.box.x) > .5 {
			return a.box.x < b.box.x
		}
		return a.box.y < b.box.y
	})
	for i in 2 ..< len(rows) {
		a, b, c := rows[i - 2], rows[i - 1], rows[i]
		same := a.pane == c.pane && a.pane == b.pane && abs(a.box.x - c.box.x) < .5 && abs(a.box.x - b.box.x) < .5 && abs(a.box.height - b.box.height) < .5 && abs(b.box.height - c.box.height) < .5
		first, second := b.box.y - bottom(a.box), c.box.y - bottom(b.box)
		if d := abs(first - second); same && first >= 0 && second >= 0 && max(first, second) < px(20) && d > .75 && d < px(4) {
			bad(&said, fmt.tprintf("gap: %s and %s are %.1f px further apart than the one before", b.name, c.name, math.abs(d)))
		}
	}
}

// What an element is called in the code.
@(private = "file")
layout_name :: proc(id: u32) -> string {
	return ui_names[id] or_else fmt.tprintf("#%x", id)
}

// The names of the controls of a picture that is checked; nothing otherwise.
ui_names: map[u32]string

layout_name_keep :: proc(id: clay.ElementId) {
	if shot.layout != "" && id.id not_in ui_names && id.stringId.length > 0 {
		context.allocator = windows[.Main].ctx.allocator
		ui_names[id.id] = id.offset > 0 ? fmt.aprintf("%s/%d", string(id.stringId.chars[:id.stringId.length]), id.offset) : strings.clone(string(id.stringId.chars[:id.stringId.length]))
	}
}
