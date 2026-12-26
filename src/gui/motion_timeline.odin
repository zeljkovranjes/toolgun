package main

import "core:fmt"
import "core:math"

import sdl "vendor:sdl3"

import "../domain/motion"
import clay "../vendor/clay"

// The motion editor's timeline: every pose a block, as long as the way to it
// takes, in the colour of its figure in the view. A block is dragged to another
// place in the order, its end to give the way more or less time; under the
// blocks are the hands and feet kept on the object.

@(private = "file")
Timeline_Drag :: enum {
	None,
	Scrub,
	Block,
	End,
	Mark,
}

Motion_Timeline :: struct {
	drag:    Timeline_Drag,
	index:   int,
	// Where the drag began, and how far it went.
	from:    f32,
	by:      f32,
	// The mark's moment of the clip then, and the pixels a second had: moving
	// a mark changes how much fits.
	at:      f32,
	scale:   f32,
	// Where the first block began: after the walk that was played.
	lead:    f32,
}

@(private = "file")
RULER_HEIGHT :: 20
@(private = "file")
BLOCK_HEIGHT :: 32
@(private = "file")
HELD_HEIGHT :: 12
@(private = "file")
END_GRAB :: 6

@(private = "file")
motion_shown_sequence :: proc() -> (sequence: motion.Sequence, found: bool) {
	for q in app.motion.document.sequences {
		if q.id == app.motion.sequence {
			return q, true
		}
	}
	return
}

motion_timeline :: proc() {
	s := &app.motion
	t := ui.theme
	if clay.UI(clay.ID("motion-timeline-panel"))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {top = 1}},
	}) {
		motion_orders()
		sequence, _ := motion_shown_sequence()
		// A block being drawn longer or shorter shows what is asked for, not
		// what was played.
		reached := s.timeline.drag == .End || s.timeline.drag == .Mark ? nil : s.view.record.reached
		blocks := motion.timeline_blocks(s.document, sequence, reached, context.temp_allocator)
		if s.timeline.drag == .End {
			for &block in blocks {
				block.start += s.timeline.lead
				block.end += s.timeline.lead
			}
		}
		id := clay.ID("motion-timeline")
		box: clay.BoundingBox
		if data := clay.GetElementData(id); data.found {
			box = data.boundingBox
		}
		focused := focusable(id)
		motion_timeline_input(id, box, sequence, blocks)
		if focused && key_pressed(sdl.K_DELETE) && s.node != 0 && !s.read_only && motion_removable(s.node) {
			motion_remove(s.node)
		}
		edge := clay.BorderElementConfig{color = t.border, width = clay.BorderOutside(1)}
		if focused {
			edge = {color = t.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
		}
		if clay.UI(id)({
			layout = {sizing = {grow(), fixed(RULER_HEIGHT + BLOCK_HEIGHT + 2 * HELD_HEIGHT + 4 * SPACE_1)}},
			backgroundColor = t.background,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = edge,
			clip = {horizontal = true, vertical = true},
		}) {
			if box.width <= 0 {
				// Drawn once its width is known, next frame.
				ui.again = true
			} else {
				motion_timeline_draw(box.width, sequence, blocks)
			}
		}
	}
}

// Pixels from the left edge to the start, and per second. There is room after
// the last pose to drag its end further.
@(private = "file")
timeline_scale :: proc(width: f32, blocks: []motion.Block) -> (side, per_second: f32) {
	side = px(SPACE_3)
	if tl := &app.motion.timeline; tl.drag == .Mark && tl.scale > 0 {
		return side, tl.scale
	}
	total := max(timeline_end(blocks), motion_record_seconds(&app.motion.view))
	return side, max(width - 2 * side, 1) / max(total * 1.15, 2)
}

@(private = "file")
timeline_end :: proc(blocks: []motion.Block) -> f32 {
	return len(blocks) > 0 ? blocks[len(blocks) - 1].end : 0
}

@(private = "file")
motion_timeline_input :: proc(id: clay.ElementId, box: clay.BoundingBox, sequence: motion.Sequence, blocks: []motion.Block) {
	s := &app.motion
	tl := &s.timeline
	if box.width <= 0 {
		return
	}
	side, per_second := timeline_scale(box.width, blocks)
	x, y := ui.pointer.x - box.x, ui.pointer.y - box.y
	if ui.pressed && hovered(id) {
		focus_on(id)
		tl.drag, tl.from, tl.by = .Scrub, x, 0
		top := px(RULER_HEIGHT + SPACE_1)
		if y >= top && y < top + px(BLOCK_HEIGHT) {
			for block, i in blocks {
				a, b := side + block.start * per_second, side + block.end * per_second
				if !s.read_only && abs(x - b) <= px(END_GRAB) {
					tl.drag, tl.index = sequence.recorded ? .Mark : .End, i
					if node := motion.node_find(s.document, block.node); node != nil {
						tl.at = (node.pose.? or_else {}).at
					}
					tl.scale, tl.lead = per_second, blocks[0].start
				} else if x >= a && x < b && !sequence.recorded {
					tl.drag, tl.index = .Block, i
				} else {
					continue
				}
				if motion_shows_played(&s.view) {
					motion_show_poses(&s.view)
				}
				if s.node != block.node {
					motion_pick(block.node)
				}
				break
			}
		}
	}
	if tl.drag == .None {
		return
	}
	if tl.index >= len(blocks) && tl.drag != .Scrub {
		tl.drag = .None
		return
	}
	tl.by = x - tl.from
	switch tl.drag {
	case .None:
	case .Scrub:
		s.view.playing = false
		s.view.seconds = clamp((x - side) / per_second, 0, max(timeline_end(blocks), motion_record_seconds(&s.view)))
	case .End:
		block := blocks[tl.index]
		if node := motion.node_find(s.document, block.node); node != nil && tl.by != 0 {
			if pose, has := &node.pose.?; has {
				motion_time_set(node, pose, (x - side) / per_second - block.start)
			}
		}
	case .Mark:
		block := blocks[tl.index]
		if node := motion.node_find(s.document, block.node); node != nil && abs(tl.by) >= px(3) {
			if pose, has := &node.pose.?; has {
				length := motion_clip_seconds(pose.clip)
				lo, hi := motion.mark_range(s.document, sequence, tl.index, length > 0 ? length : max(f32))
				motion_mark_set(node, pose, clamp(tl.at + tl.by / tl.scale, lo, hi))
			}
		}
	case .Block:
		if ui.down || s.read_only || abs(tl.by) < px(4) {
			break
		}
		block := blocks[tl.index]
		if to := motion.block_drop(blocks, tl.index, (block.start + block.end) / 2 + tl.by / per_second); to != tl.index {
			motion_edit("Change order", {motion_op("move_step", {"sequenceId", motion_number(sequence.id)}, {"from", motion_number(tl.index)}, {"to", motion_number(to)})})
		}
	}
	if !ui.down {
		tl.drag = .None
	}
}

@(private = "file")
motion_timeline_draw :: proc(width: f32, sequence: motion.Sequence, blocks: []motion.Block) {
	s := &app.motion
	tl := &s.timeline
	t := ui.theme
	side, per_second := timeline_scale(width, blocks)
	ruler, small := px(RULER_HEIGHT), pxu(SIZE_SMALL)
	step := motion.tick_seconds(px(72) / per_second)
	for i := 0; side + f32(i) * step * per_second < width; i += 1 {
		at := side + f32(i) * step * per_second
		bar(at, ruler - px(SPACE_1), 1, px(SPACE_1), t.border_strong, 51)
		text := step < 1 ? fmt.tprintf("%.1f s", f32(i) * step) : fmt.tprintf("%.0f s", f32(i) * step)
		if at + px(SPACE_1) + text_width(text, .Mono, small) < width {
			tag(at + px(SPACE_1), px(1), text, t.text_muted, 52, .Mono)
		}
	}
	top := ruler + px(SPACE_1)
	height := px(BLOCK_HEIGHT)
	line := px(2)
	text_y := top + (height - px(line_height(SIZE_SMALL))) / 2
	if len(blocks) == 0 {
		tag(side + px(SPACE_2), text_y, "Add a pose or a recording to start. You can drop a clip here.", t.text_muted, 52)
	}
	if len(blocks) > 0 {
		// What the motion comes from and goes on to, on a line of its own.
		start := sequence.recorded ? blocks[0].end : blocks[0].start
		motion_way_draw("Walks up", side, side + start * per_second, top)
		motion_way_draw("Goes on", side + timeline_end(blocks) * per_second, side + motion_record_seconds(&s.view) * per_second, top)
	}
	if sequence.recorded {
		motion_marks_draw(blocks, side, per_second, top, width)
	}
	for block, i in blocks {
		node := motion.node_find(s.document, block.node)
		if node == nil || sequence.recorded {
			continue
		}
		color := motion_pose_color(i)
		a, b := side + block.start * per_second, side + block.end * per_second
		moving := tl.drag == .Block && tl.index == i && abs(tl.by) >= px(4) && !s.read_only
		z := i16(moving ? 60 : 53)
		if moving {
			a, b = a + tl.by, b + tl.by
		}
		chosen := s.node == block.node
		fill := color
		fill.a = chosen ? 150 : 70
		bar(a + 1, top, b - a - 2, height, t.raised, z)
		bar(a + 1, top, b - a - 2, height, fill, z)
		bar(a + 1, top, line * 1.5, height, color, z + 1)
		if chosen {
			bar(a + 1, top, b - a - 2, line, t.text, z + 1)
			bar(a + 1, top + height - line, b - a - 2, line, t.text, z + 1)
		}
		text := fmt.tprintf("%d  %s", i + 1, node.name)
		if text_width(text, .Regular, small) < b - a - px(SPACE_3) {
			tag(a + px(SPACE_2), text_y, text, t.text, z + 2)
		} else {
			tag(a + px(SPACE_1), text_y, fmt.tprint(i + 1), t.text, z + 2)
		}
		motion_held_draw(blocks, i, node, side, per_second, top + height + px(SPACE_1), width)
	}
	// Where a dragged block would land.
	if tl.drag == .Block && abs(tl.by) >= px(4) && !s.read_only && tl.index < len(blocks) {
		block := blocks[tl.index]
		to := motion.block_drop(blocks, tl.index, (block.start + block.end) / 2 + tl.by / per_second)
		at := to < tl.index ? blocks[to].start : blocks[to].end
		bar(side + at * per_second - line / 2, top - px(2), line, height + px(4), t.accent_text, 59)
	}
	head := side + s.view.seconds * per_second
	bar(math.round(head - line / 2), 0, line, px(RULER_HEIGHT + BLOCK_HEIGHT + 2 * HELD_HEIGHT + 4 * SPACE_1), t.accent_text, 63)
}

// Time that belongs to no pose: the walk to the motion and what follows it.
@(private = "file")
motion_way_draw :: proc(name: string, from, to, top: f32) {
	t := ui.theme
	if to - from < px(4) {
		return
	}
	middle := top + px(BLOCK_HEIGHT) / 2
	bar(from + 1, middle - 1, to - from - 2, px(2), t.border_strong, 53)
	if text_width(name, .Regular, pxu(SIZE_SMALL)) + px(SPACE_4) < to - from {
		tag(from + px(SPACE_2), middle + px(2), name, t.text_muted, 54)
	}
}

// A recording as one strip, with a flag at each of its marks in the colour of
// its figure.
@(private = "file")
motion_marks_draw :: proc(blocks: []motion.Block, side, per_second, top, width: f32) {
	s := &app.motion
	t := ui.theme
	small := pxu(SIZE_SMALL)
	height, flag := px(BLOCK_HEIGHT), px(3)
	text_y := top + (height - px(line_height(SIZE_SMALL))) / 2
	start, end := side + blocks[0].end * per_second, side + timeline_end(blocks) * per_second
	bar(start, top, end - start, height, t.raised, 53)
	for block, i in blocks {
		node := motion.node_find(s.document, block.node)
		if node == nil {
			continue
		}
		color := motion_pose_color(i)
		at := side + block.end * per_second
		chosen := s.node == block.node
		// The last flag stands inside the strip.
		x := i == len(blocks) - 1 ? at - flag : at
		bar(x, top - px(2), chosen ? flag + px(1) : flag, height + px(4), color, 56)
		if chosen {
			bar(x - px(3), top - px(4), flag + px(7), px(4), color, 57)
		}
		// The last one's name is inside too, where nothing goes on.
		size := text_width(node.name, .Regular, small)
		ink := chosen ? t.text : t.text_muted
		if i == len(blocks) - 1 {
			if i > 0 && size + px(SPACE_4) < at - side - blocks[i - 1].end * per_second {
				tag(x - size - px(SPACE_1), text_y, node.name, ink, 56)
			}
		} else if size < side + blocks[i + 1].end * per_second - at - px(SPACE_3) {
			tag(at + flag + px(SPACE_1), text_y, node.name, ink, 56)
		}
		motion_held_draw(blocks, i, node, side, per_second, top + height + px(SPACE_1), width)
	}
}

// The hands and feet a pose keeps on the object, for as long as they stay.
@(private = "file")
motion_held_draw :: proc(blocks: []motion.Block, index: int, node: ^motion.Node, side, per_second, top, width: f32) {
	t := ui.theme
	pose, has := node.pose.?
	if !has {
		return
	}
	line := 0
	for contact in pose.contacts {
		if line == 2 {
			return
		}
		from := blocks[index].end
		to := index + 1 < len(blocks) ? blocks[index + 1].end : from
		switch contact.hold {
		case .At_Pose:
			to = from
		case .Until_Next:
		case .Until_Pose:
			for block in blocks[index:] {
				if block.node == contact.until {
					to = block.end
				}
			}
		}
		a, b := side + from * per_second, side + to * per_second
		y := top + f32(line) * px(HELD_HEIGHT + 1)
		bar(a, y, max(b - a, px(4)), px(HELD_HEIGHT), t.warning_surface, 52)
		bar(a, y, px(2), px(HELD_HEIGHT), t.warning, 53)
		name := motion.PART_NAMES[contact.part]
		if a + px(SPACE_1) + text_width(name, .Regular, pxu(SIZE_SMALL)) < width {
			tag(a + px(SPACE_1), y - px(2), name, t.text, 54)
		}
		line += 1
	}
}
