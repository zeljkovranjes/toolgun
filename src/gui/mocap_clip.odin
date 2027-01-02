package main

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:sync"

import sdl "vendor:sdl3"
import clay "../vendor/clay"

// The longest clip taken, in seconds, as set in Settings. The capture itself
// takes MOCAP_LONGEST at most.
MOCAP_LIMIT_SETTING :: "mocap_clip_seconds"
// A clip longer than this asks before it is captured, until that is turned off.
MOCAP_LONG_SETTING :: "mocap_long_warning"
MOCAP_LONG :: f64(60)
MOCAP_LONGEST :: f32(1800)

mocap_limit_seconds :: proc() -> f32 {
	seconds, ok := strconv.parse_f32(gui_setting(MOCAP_LIMIT_SETTING))
	return ok ? clamp(seconds, 1, MOCAP_LONGEST) : f32(MOCAP_LONG)
}

Mocap_Clip :: struct {
	job: ^Job,
	texture: ^sdl.Texture,
	error: string,
	pose_scale: f32,
	times: []f64, // one timestamp per capture frame and the exclusive end
	count, limit, first, after: int,
	frame, shown: int,
	playing: bool,
	clock: f64,
	tick: u64,
	drag: enum {None, Scrub, In, Out, Move},
	anchor: int,
	offset: f32,
}

// The stream stays open while idle; only outstanding work keeps a shot waiting.
mocap_preview_pending :: proc() -> bool {
	c := &mocap_panel.clip
	return mocap_panel.open && c.job != nil && !job_done(c.job) && c.error == "" && c.frame != c.shown && !mocap_busy()
}

@(private = "file")
mocap_time :: proc(seconds: f64) -> string {
	ms := int(math.round(seconds * 1000))
	return fmt.tprintf("%02d:%02d.%03d", ms / 60000, ms / 1000 % 60, ms % 1000)
}

// "45 seconds", "2:30 minutes".
mocap_length :: proc(seconds: f64) -> string {
	s := int(math.round(seconds))
	if s < 60 {
		return fmt.tprintf("%d seconds", s)
	}
	return s % 60 == 0 ? fmt.tprintf("%d minute%s", s / 60, s == 60 ? "" : "s") : fmt.tprintf("%d:%02d minutes", s / 60, s % 60)
}

// Presentation timestamps, including variable-rate footage. Scrubbing and
// playback use the displayed frame; handle edits snap to the closest boundary.
@(private = "file")
mocap_sample :: proc(c: ^Mocap_Clip, time: f64, boundary := false) -> int {
	lo, hi := 0, c.count
	for lo + 1 < hi {
		mid := (lo + hi) / 2
		if c.times[mid] <= time {
			lo = mid
		} else {
			hi = mid
		}
	}
	return boundary && time - c.times[lo] >= c.times[hi] - time ? hi : lo
}

// How many frames a take has at most. A saved capture has no limit.
@(private = "file")
mocap_limit_frames :: proc(c: ^Mocap_Clip, most: int) -> int {
	if most <= 0 {
		return c.count
	}
	frames := int(math.round(f64(mocap_limit_seconds()) * f64(c.count) / c.times[c.count]))
	return clamp(frames, 1, min(most, c.count))
}

@(private = "file")
mocap_seek :: proc(c: ^Mocap_Clip, frame: int) {
	c.playing = false
	c.frame = clamp(frame, 0, c.count - 1)
	ui.again = true
}

@(private = "file")
mocap_play :: proc(c: ^Mocap_Clip) {
	c.playing = !c.playing
	if !c.playing {
		return
	}
	if c.frame < c.first || c.frame >= c.after - 1 {
		c.frame = c.first
	}
	c.clock, c.tick = c.times[c.frame], sdl.GetTicks()
	ui.again = true
}

@(private = "file")
mocap_clip_reset :: proc(c: ^Mocap_Clip) {
	c.first, c.after = 0, c.limit
	mocap_seek(c, 0)
}

// Crossing the opposite end with I/O places the take around the new frame.
// Extending past the capture budget slides the other handle with it.
@(private = "file")
mocap_boundary :: proc(c: ^Mocap_Clip, start: bool, edge: int) {
	length := c.after - c.first
	if start {
		c.first = clamp(edge, 0, c.count - 1)
		if c.first >= c.after {
			c.after = min(c.count, c.first + length)
		}
		c.after = min(c.after, c.first + c.limit)
		mocap_seek(c, c.first)
	} else {
		c.after = clamp(edge, 1, c.count)
		if c.after <= c.first {
			c.first = max(0, c.after - length)
		}
		c.first = max(c.first, c.after - c.limit)
		mocap_seek(c, c.after - 1)
	}
}

mocap_clip_panel :: proc() {
	c := &mocap_panel.clip
	t := ui.theme
	if c.job == nil {
		muted("Press Enter to open the recording.")
		return
	}
	if job_done(c.job) {
		c.error = c.job.error
	} else if c.error == "" {
		mocap_preview_take(c)
	}
	if c.error != "" {
		if banner(.Error) {
			banner_body("mocap-read-error", c.error)
		}
		if button("mocap-retry", "Retry preview") {
			mocap_preview_open(field_text(&mocap_panel.input))
		}
		return
	}
	stream := c.job.mocap_stream
	if !sync.atomic_load(&stream.loaded) {
		muted("Reading recording…")
		progress_bar(-1)
		return
	}
	if c.count == 0 {
		c.times = stream.times
		c.count = len(c.times) - 1
		c.limit = mocap_limit_frames(c, stream.limit)
		mocap_clip_reset(c)
	} else if limit := mocap_limit_frames(c, stream.limit); limit != c.limit {
		// Changed in Settings: a take that was cut to the old one grows.
		whole := c.first == 0 && c.after == c.limit
		c.limit = limit
		c.after = whole ? limit : min(c.after, c.first + limit)
	}
	if c.playing {
		now := sdl.GetTicks()
		c.clock += f64(now - c.tick) / 1000
		c.tick = now
		if c.clock >= c.times[c.after] {
			c.clock = c.times[c.first] + math.mod(c.clock - c.times[c.first], c.times[c.after] - c.times[c.first])
		}
		c.frame = mocap_sample(c, c.clock)
		ui.again = true
	}
	if row() {
		heading(stream.width > 0 ? "What to take" : "What to take · front and side")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		label(fmt.tprintf("%d frames · %s", c.count, mocap_time(c.times[c.count])), t.text_muted, SIZE_SMALL, .Regular, .None)
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Mocap_Draw{}
	if clay.UI(clay.ID("mocap-canvas"))({
		layout = {sizing = {grow(), grow()}, childAlignment = {x = .Center, y = .Center}},
		custom = {customData = draw},
	}) {
		if c.shown < 0 {
			muted("Opening the video…")
		} else if c.frame != c.shown && !c.playing {
			tag(px(SPACE_2), px(SPACE_2), "Seeking…", t.text, 51, .Semibold, t.surface)
		}
	}
	mocap_timeline(c)
	if row() {
		if button("mocap-step-left", "◀ Frame", enabled = c.frame > 0) {
			mocap_seek(c, c.frame - 1)
		}
		if button("mocap-play", c.playing ? "Pause" : "Play", enabled = c.shown >= 0) {
			mocap_play(c)
		}
		if button("mocap-step-right", "Frame ▶", enabled = c.frame + 1 < c.count) {
			mocap_seek(c, c.frame + 1)
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		label(fmt.tprintf("Frame %d · %s", c.frame, mocap_time(c.times[c.frame])), t.text, SIZE_SMALL, .Regular, .None)
	}
	if row() {
		if button("mocap-set-in", "Set in") {
			mocap_boundary(c, true, c.frame)
		}
		start := f32(c.times[c.first])
		if scrub("mocap-from", "In (s)", &start, 0.001, f32(c.times[0]), f32(c.times[c.count - 1])) {
			mocap_boundary(c, true, mocap_sample(c, f64(start), true))
		}
		if button("mocap-set-out", "Set out") {
			mocap_boundary(c, false, c.frame + 1)
		}
		end := f32(c.times[c.after])
		if scrub("mocap-to", "Out (s)", &end, 0.001, f32(c.times[1]), f32(c.times[c.count])) {
			mocap_boundary(c, false, mocap_sample(c, f64(end), true))
		}
	}
	if row() {
		label(fmt.tprintf("%s long · %d frames", mocap_time(c.times[c.after] - c.times[c.first]), c.after - c.first), t.accent_text, SIZE_SMALL, .Semibold, .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("mocap-reset", c.limit < c.count ? "From the start" : "All of it") {
			mocap_clip_reset(c)
		}
	}
	if c.limit < c.count {
		label(fmt.tprintf("At most %s are taken: frames %d to %d. Drag the strip to move them, or raise Longest clip in Settings.", mocap_length(f64(mocap_limit_seconds())), c.first, c.after - 1), t.warning, SIZE_SMALL)
	}
	tip("Drag the brackets to choose what is taken, or the ruler to look. Space plays it, ←/→ go a frame, I and O set in and out.")
}

// After text fields and buttons have taken their keys, request only the final
// playhead position for this turn of the event loop.
mocap_clip_input :: proc() {
	c := &mocap_panel.clip
	if c.count == 0 || c.error != "" {
		return
	}
	if !ui.text_field && ui.work.editing == 0 {
		switch {
		case key_pressed(sdl.K_SPACE): mocap_play(c)
		case key_pressed(sdl.K_LEFT):  mocap_seek(c, c.frame - 1)
		case key_pressed(sdl.K_RIGHT): mocap_seek(c, c.frame + 1)
		case key_pressed(sdl.K_HOME):  mocap_seek(c, c.first)
		case key_pressed(sdl.K_END):   mocap_seek(c, c.after - 1)
		case key_pressed(sdl.K_I):     mocap_boundary(c, true, c.frame)
		case key_pressed(sdl.K_O):     mocap_boundary(c, false, c.frame + 1)
		case key_pressed(sdl.K_R, CTRL): mocap_clip_reset(c)
		}
	}
	mocap_preview_request(c)
}

@(private = "file")
mocap_timeline :: proc(c: ^Mocap_Clip) {
	t := ui.theme
	id := clay.ID("mocap-timeline")
	focused := focusable(id)
	box := clay.GetElementData(id).boundingBox
	if clay.UI(id)({
		layout = {sizing = {grow(), fixed(78)}}, backgroundColor = t.surface,
		border = list_frame(focused), cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		clip = {horizontal = true, vertical = true},
	}) {
		side := px(16)
		width := box.width - 2 * side
		if width <= 0 {
			ui.again = true
			return
		}
		duration := c.times[c.count]
		pps := width / f32(duration)
		x, y := ui.pointer.x - box.x, ui.pointer.y - box.y
		left, right := side + f32(c.times[c.first]) * pps, side + f32(c.times[c.after]) * pps
		top, height, grip := px(29), px(28), px(10)
		if ui.pressed && hovered(id) {
			focus_on(id)
			ui.scrubbing = id.id
			c.offset = 0
			switch {
			case y >= top - px(4) && y <= top + height + px(4) && x >= left - grip && x <= min(left + px(4), (left + right) / 2):
				c.drag, c.offset = .In, x - left
			case y >= top - px(4) && y <= top + height + px(4) && x <= right + grip && x >= right - px(4):
				c.drag, c.offset = .Out, x - right
			case y > top + height && x >= left - grip && x <= right + grip:
				c.drag = .Move
				c.anchor = clamp(mocap_sample(c, f64((x - side) / pps)) - c.first, 0, c.after - c.first - 1)
			case:
				c.drag = .Scrub
			}
		}
		if c.drag != .None && (ui.down || ui.released) {
			time := f64((x - side - c.offset) / pps)
			switch c.drag {
			case .None:
			case .Scrub: mocap_seek(c, mocap_sample(c, time))
			case .In: mocap_boundary(c, true, min(c.after - 1, mocap_sample(c, time, true)))
			case .Out: mocap_boundary(c, false, max(c.first + 1, mocap_sample(c, time, true)))
			case .Move:
				length := c.after - c.first
				c.first = clamp(mocap_sample(c, time) - c.anchor, 0, c.count - length)
				c.after = c.first + length
				mocap_seek(c, c.first)
			}
			left, right = side + f32(c.times[c.first]) * pps, side + f32(c.times[c.after]) * pps
		}
		if !ui.down {
			c.drag = .None
		}
		// A stable time ruler, independent of variable frame spacing.
		unit := f32(0.001)
		for unit * pps * 3000 < px(78) {
			unit *= 10
		}
		step := f32(nice_step(px(78) / (unit * pps))) * unit
		for i := 0; f32(i) * step <= f32(duration); i += 1 {
			seconds := f32(i) * step
			at := side + seconds * pps
			bar(at, top - px(7), 1, px(7), t.text_muted, 51)
			text := fmt.tprintf("%.*f s", step < 0.1 ? 3 : step < 1 ? 2 : 1, seconds)
			if at + text_width(text, .Regular, pxu(SIZE_SMALL)) < box.width - px(4) {
				tag(at, px(2), text, t.text_muted, 52, .Regular)
			}
		}
		bar(side, top, width, height, t.raised, 51)
		bar(left, top, right - left, height, t.selection, 52)
		bar(left, top + height + px(6), right - left, px(9), t.accent_text, 53)
		for edge, i in ([2]f32{left, right}) {
			ink := (i == 0 && c.drag == .In || i == 1 && c.drag == .Out) ? t.focus : t.text
			a := i == 0 ? edge - grip : edge
			bar(a, top - px(3), grip, height + px(6), ink, 54)
			bar(a + grip / 2, top + px(7), px(1), height - px(14), t.field, 55)
			bar(edge - (i == 0 ? 0 : px(5)), top - px(3), px(5), px(3), ink, 54)
			bar(edge - (i == 0 ? 0 : px(5)), top + height, px(5), px(3), ink, 54)
		}
		head := side + f32(c.times[c.frame]) * pps
		bar(head - px(1), top - px(8), px(2), height + px(24), t.active, 56)
		bar(head - px(4), top - px(8), px(8), px(5), t.active, 56)
	}
}
