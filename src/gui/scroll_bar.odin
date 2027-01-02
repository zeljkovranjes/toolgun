package main

import clay "../vendor/clay"

// The bar at the right edge of everything that scrolls and has more than is in
// sight. It lies in the edge and takes no room; it can be dragged.

Scroll_Bar :: struct {
	id:    u32,
	box:   clay.BoundingBox,
	// The handle, empty when all is in sight.
	thumb: clay.BoundingBox,
	// How far it can go.
	more:  f32,
}

// One notch of the wheel moves a place that scrolls by so much, about two and a
// half rows.
@(private = "file")
WHEEL_STEP :: 60

@(private = "file")
BAR_WIDTH :: 4
// How far from the edge a press still takes it.
@(private = "file")
BAR_REACH :: 10

@(private = "file")
scrolling: [dynamic]u32

scroll_bars_begin :: proc() {
	if scrolling == nil {
		// For every window: the one that draws first can be closed before others.
		scrolling.allocator = windows[.Main].ctx.allocator
	}
	clear(&scrolling)
	clay.scrolling = &scrolling
}

// Where the bars of this frame are.
scroll_bars_end :: proc() {
	clay.scrolling = nil
	clear(&ui.bars)
	for id in scrolling {
		data := clay.GetScrollContainerData({id = id})
		if !data.found || data.scrollPosition == nil {
			continue
		}
		bar := Scroll_Bar{id = id, box = clay.GetElementData({id = id}).boundingBox}
		room, all := data.scrollContainerDimensions.height, data.contentDimensions.height
		bar.more = max(all - room, 0)
		if all > room + 1 && room >= px(40) {
			tall := max(room * room / all, px(24))
			bar.thumb = {bar.box.x + bar.box.width - px(BAR_WIDTH + 1), bar.box.y + (room - tall) * clamp(-data.scrollPosition.y / (all - room), 0, 1), px(BAR_WIDTH), tall}
		}
		append(&ui.bars, bar)
	}
}

// The wheel moves the innermost place under the pointer that has more than is in
// sight. Clay would give it to whatever cuts off what is in it, as a name in a
// row or a field does, and then nothing moves.
scroll_wheel :: proc() {
	if ui.wheel.y == 0 {
		return
	}
	#reverse for b in ui.bars {
		if b.more <= 1 || !clay.PointerOver({id = b.id}) {
			continue
		}
		if data := clay.GetScrollContainerData({id = b.id}); data.found && data.scrollPosition != nil {
			data.scrollPosition.y = clamp(data.scrollPosition.y + ui.wheel.y * px(WHEEL_STEP), -b.more, 0)
			ui.again = true
			return
		}
	}
}

// Takes a press on a bar before anything under it, and drags it.
scroll_bars_drag :: proc() {
	if !ui.down {
		if ui.bar != 0 {
			// Letting go of a bar is no click on what is under it.
			ui.released = false
		}
		ui.bar = 0
	}
	if ui.pressed && !ui.inert {
		// The last one drawn is the one on top.
		#reverse for b in ui.bars {
			if ui.pointer.x < b.box.x || ui.pointer.x > b.box.x + b.box.width || ui.pointer.y < b.box.y || ui.pointer.y > b.box.y + b.box.height {
				continue
			}
			if b.thumb.height > 0 && ui.pointer.x >= b.box.x + b.box.width - px(BAR_REACH) {
				inside := ui.pointer.y >= b.thumb.y && ui.pointer.y <= b.thumb.y + b.thumb.height
				ui.bar, ui.bar_at = b.id, inside ? ui.pointer.y - b.thumb.y : b.thumb.height / 2
				ui.pressed = false
				ui.released &&= ui.down
				clear(&ui.pressed_on)
			}
			break
		}
	}
	if ui.bar == 0 {
		return
	}
	for b in ui.bars {
		data := clay.GetScrollContainerData({id = ui.bar})
		if b.id != ui.bar || !data.found || data.scrollPosition == nil || b.thumb.height <= 0 {
			continue
		}
		way := data.scrollContainerDimensions.height - b.thumb.height
		if way > 0 {
			part := clamp((ui.pointer.y - ui.bar_at - b.box.y) / way, 0, 1)
			data.scrollPosition.y = -part * (data.contentDimensions.height - data.scrollContainerDimensions.height)
		}
	}
	ui.again = true
}

// Draws the bar of the place whose clip ends here.
scroll_bar_draw :: proc(box: clay.BoundingBox) {
	for b in ui.bars {
		if b.thumb.height > 0 && b.box == box {
			color := ui.theme.text_muted
			color.a = ui.bar == b.id ? 230 : 120
			fill_rounded(b.thumb, color, px(BAR_WIDTH) / 2)
		}
	}
}
