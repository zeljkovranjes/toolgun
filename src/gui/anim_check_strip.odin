package main

import "core:fmt"
import "core:math"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import clay "../vendor/clay"

// The Animation check window's timeline: the clip's whole length with a bar for
// every finding on the frames it lasts, a tick for every footfall, and the
// playhead.

Anim_Strip_Draw :: struct {}

Anim_Strip :: struct {
	// Where the pointer went down, and the bar it went down on (-1 for none):
	// once it moves, it is the playhead that is dragged.
	from:  f32,
	bar:   int,
	moved: bool,
}

@(private = "file")
STRIP_HEIGHT :: 50
@(private = "file")
LANES :: 4
@(private = "file")
LANE :: 8
@(private = "file")
STEPS_ROW :: 40
@(private = "file")
SIDE :: 8

// The frames a finding's bar covers, as shares of the clip, and its lane.
@(private = "file")
Anim_Bar :: struct {
	from, to: f32,
	lane:     int,
}

@(private = "file")
anim_bars :: proc(found: []domain.Anim_Finding, frames: int, width: f32) -> []Anim_Bar {
	bars := make([]Anim_Bar, len(found), context.temp_allocator)
	ends: [LANES]f32
	for &e in ends {
		e = -1
	}
	whole := f32(max(frames - 1, 1))
	// Wide enough to be hit.
	least := px(5) / max(width, 1)
	// From left to right, so that the lanes fill up evenly.
	order := make([]int, len(found), context.temp_allocator)
	for &o, i in order {
		o = i
	}
	for i in 1 ..< len(order) {
		for k := i; k > 0 && found[order[k]].first < found[order[k - 1]].first; k -= 1 {
			order[k], order[k - 1] = order[k - 1], order[k]
		}
	}
	for i in order {
		f := found[i]
		first, last := f32(f.first), f32(f.last)
		if f.kind == .Seam {
			// It is about the end, though it is between the two.
			first = last
		}
		b := Anim_Bar{first / whole, last / whole, 0}
		if b.to - b.from < least {
			middle := clamp((b.from + b.to) / 2, least / 2, 1 - least / 2)
			b.from, b.to = middle - least / 2, middle + least / 2
		}
		soonest := 0
		for e, lane in ends {
			if e < b.from {
				soonest = lane
				break
			}
			if e < ends[soonest] {
				soonest = lane
			}
		}
		b.lane = soonest
		ends[soonest] = max(ends[soonest], b.to)
		bars[i] = b
	}
	return bars
}

anim_strip_panel :: proc() {
	s := &app.anim_check
	t := ui.theme
	take := anim_take_shown()
	length := anim_length(take)
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_1), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.border, width = {top = 1}},
	}) {
		if row(SPACE_2) {
			// As wide as the longer word, so the row stays.
			if clay.UI()({layout = {sizing = {clay.SizingFixed(text_width("Pause", .Regular, pxu(SIZE_BODY)) + 2 * px(SPACE_2) + 2), fit()}, childAlignment = {x = .Center}}}) {
				if button("anim-play", s.playing ? "Pause" : "Play", enabled = length > 0) || length > 0 && !ui.text_input && ui.focus != clay.ID("anim-play").id && key_pressed(sdl.K_SPACE) {
					s.playing = !s.playing
					if s.playing && s.time >= length {
						s.time = 0
					}
					ui.again = true
				}
			}
			_ = segmented("anim-speed", {"1x", "1/4x"}, &s.slow)
			loops := !s.once
			if checkbox("anim-loop", &loops) {
				s.once = !loops
			}
			label("Loop", t.text, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if take != nil && take.clip.fps > 0 {
				label(fmt.tprintf("%.2f s", s.time), t.text_muted, SIZE_SMALL, .Mono, .None)
				if hovered(clay.ID("anim-strip")) && !ui.down {
					work_status(fmt.tprintf("Frame %.1f of %d · arrow keys go one frame", s.time * take.clip.fps, max(take.clip.frames - 1, 0)))
				}
			}
		}
		id := clay.ID("anim-strip")
		focused := focusable(id)
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Anim_Strip_Draw{}
		if length > 0 {
			anim_strip_input(id, take, length)
		}
		if clay.UI(id)({
			layout = {sizing = {grow(), fixed(STRIP_HEIGHT)}},
			border = list_frame(focused),
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			custom = {customData = draw},
		}) {}
	}
}

// The bar under the pointer; -1 for none.
@(private = "file")
anim_bar_at :: proc(box: clay.BoundingBox, bars: []Anim_Bar) -> int {
	x := (ui.pointer.x - box.x - px(SIDE)) / (box.width - 2 * px(SIDE))
	y := ui.pointer.y - box.y - px(4)
	for b, i in bars {
		top := f32(b.lane) * px(LANE)
		if x >= b.from && x <= b.to && y >= top && y < top + px(LANE) {
			return i
		}
	}
	return -1
}

@(private = "file")
anim_strip_input :: proc(id: clay.ElementId, take: ^domain.Anim_Take, length: f32) {
	s := &app.anim_check
	strip := &s.strip
	if !ui.text_input && ui.work.editing == 0 {
		step := 0
		if key_pressed(sdl.K_LEFT) {
			step = -1
		} else if key_pressed(sdl.K_RIGHT) {
			step = 1
		}
		if step != 0 {
			// To a whole frame: the worst of a finding can lie between two.
			at := s.time * take.clip.fps
			to := step > 0 ? math.floor(at + 1.001) : math.ceil(at - 1.001)
			s.time, s.playing = clamp(to / take.clip.fps, 0, length), false
		}
	}
	data := clay.GetElementData(id)
	width := data.boundingBox.width - 2 * px(SIDE)
	if !data.found || width <= 0 {
		ui.again = true
		return
	}
	box := data.boundingBox
	found := anim_findings(s.clip)
	over := hovered(id)
	bar := -1
	if over || ui.scrubbing == id.id {
		bar = anim_bar_at(box, anim_bars(found, take.clip.frames, width))
	}
	if over && ui.pressed {
		focus_on(id)
		ui.scrubbing = id.id
		strip^ = {from = ui.pointer.x, bar = bar}
	}
	if ui.scrubbing != id.id {
		if over && bar >= 0 {
			tooltip(presenters.anim_finding_text(found[bar], take.clip.fps), .Regular)
		}
		return
	}
	strip.moved ||= abs(ui.pointer.x - strip.from) > px(3)
	if strip.bar < 0 || strip.moved {
		s.time = clamp((ui.pointer.x - box.x - px(SIDE)) / width, 0, 1) * length
		s.playing = false
	}
	if !ui.down {
		if strip.bar >= 0 && strip.bar < len(found) && !strip.moved {
			anim_select(strip.bar)
		}
		ui.scrubbing = 0
	}
	ui.again = true
}

anim_strip_draw :: proc(box: clay.BoundingBox) {
	s := &app.anim_check
	t := ui.theme
	fill_rounded(box, t.field, px(CORNER))
	take := anim_take_shown()
	width := box.width - 2 * px(SIDE)
	if take == nil || take.clip.frames < 2 || width <= 0 {
		return
	}
	left := box.x + px(SIDE)
	whole := f32(take.clip.frames - 1)
	// Where feet come down; where anything is heard, when that is looked at.
	heard := s.acts.open == .Sounds
	if heard {
		for e in s.shown.anim.events {
			x := math.round(left + f32(e.frame) / whole * width)
			fill_rounded({x, box.y + px(STEPS_ROW), px(1.5), px(6)}, e.kind == .Step ? t.text_muted : t.accent, 0)
		}
	}
	for runs in take.stands {
		if heard {
			break
		}
		for run in runs {
			if run.first == 0 {
				// It stood before the clip began.
				continue
			}
			x := math.round(left + f32(run.first) / whole * width)
			fill_rounded({x, box.y + px(STEPS_ROW), px(1.5), px(6)}, t.text_muted, 0)
		}
	}
	found := anim_findings(s.clip)
	bars := anim_bars(found, take.clip.frames, width)
	// The chosen one last, over the others.
	for pass in 0 ..< 2 {
		for b, i in bars {
			if (i == s.finding) != (pass == 1) {
				continue
			}
			color := anim_color(found[i].severity)
			area := clay.BoundingBox{math.round(left + b.from * width), box.y + px(4) + f32(b.lane) * px(LANE), math.round(max((b.to - b.from) * width, px(4))), px(LANE - 2)}
			if pass == 1 {
				fill_rounded({area.x - px(2), area.y - px(2), area.width + px(4), area.height + px(4)}, t.text, px(3))
			} else {
				color.a = 190
			}
			fill_rounded(area, color, px(2))
		}
	}
	x := math.round(left + clamp(s.time * take.clip.fps / whole, 0, 1) * width)
	fill_rounded({x - px(1), box.y, px(2), box.height}, t.active, 0)
}

anim_color :: proc(severity: domain.Anim_Severity) -> clay.Color {
	switch severity {
	case .Fault:
		return ui.theme.error
	case .Warning:
		return ui.theme.warning
	case .Note:
	}
	return ui.theme.text_muted
}
