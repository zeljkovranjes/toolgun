package main

import "core:math"

import sdl "vendor:sdl3"

import "../presenters"
import clay "../vendor/clay"

// Publish's success screen: the moment a model is on sbox.game, with its
// picture, its address, its links, how others get to see it, and a way back
// to the form. A burst of confetti falls for two seconds as it appears,
// unless motion is reduced.

// A GUI setting: on keeps the window still (no confetti).
REDUCE_MOTION_SETTING :: "reduce_motion"

@(private = "file")
CONFETTI_MS :: 2000
@(private = "file")
CONFETTI_PIECES :: 56

// The confetti at a moment of its fall, in milliseconds since it began.
Confetti_Draw :: struct {
	elapsed: f32,
}

publish_done_screen :: proc(job: ^Job) {
	s := &app.publish
	t := ui.theme
	result := job.publish.result
	request := job.publish.request
	if s.celebrated == 0 {
		s.celebrated = max(sdl.GetTicks(), 1)
	}
	elapsed := sdl.GetTicks() - s.celebrated
	// A shot shows the burst halfway down.
	if shot.path != "" {
		elapsed = 650
	}
	draw: ^Custom_Draw
	if elapsed < CONFETTI_MS && gui_setting(REDUCE_MOTION_SETTING) != "on" {
		draw = new(Custom_Draw, context.temp_allocator)
		draw^ = Confetti_Draw{f32(elapsed)}
		// Frames only while it falls.
		if shot.path == "" {
			ui.again = true
		}
	}
	// The confetti is this element's own drawing, so everything in it lies on top.
	if clay.UI(clay.ID("publish-done"))({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_4, SPACE_6), childGap = pxu(SPACE_3), layoutDirection = .TopToBottom, childAlignment = {x = .Center}},
		custom = {customData = draw},
	}) {
		glyph(.Success, 44)
		label("Published", t.text, SIZE_DISPLAY, .Semibold, .None)
		publish_picture_square(clay.ID("publish-done-picture"))
		if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom, childAlignment = {x = .Center}}}) {
			label(request.title, t.text, SIZE_TITLE, .Semibold, .None)
			label(presenters.publish_address(request.org, request.ident), t.text_muted, SIZE_SMALL, .Regular, .None)
			label(presenters.publish_sent_text(result), t.text_muted, SIZE_SMALL, wrap = .None)
			if job.publish.collision != "" {
				label(job.publish.collision, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
		if clay.UI()({layout = {sizing = {fit(), fit()}, childGap = pxu(GAP)}}) {
			if button("publish-open-page", "Open page", .Primary, enabled = result.url != "") {
				open_url(result.url)
			}
			if button("publish-copy-link", "Copy link", enabled = result.url != "") {
				copy_text(result.url)
			}
			if button("publish-edit", "Edit listing", enabled = result.edit_url != "") {
				open_url(result.edit_url)
			}
		}
		// A new model stays hidden until it is released on its listing; an
		// update only gets a reminder.
		if clay.UI()({
			layout = {sizing = {clay.SizingGrow({max = px(440)}), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
			backgroundColor = result.created ? t.info_surface : {},
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		}) {
			if result.created {
				body(presenters.PUBLISH_RELEASE_HINT)
			} else {
				muted(presenters.PUBLISH_RELEASE_HINT, SIZE_SMALL)
			}
			if result.edit_url != "" && link("publish-release-edit", "Edit listing", size = result.created ? SIZE_BODY : SIZE_SMALL) {
				open_url(result.edit_url)
			}
		}
		muted("The description, screenshots and tags are set there too.", SIZE_SMALL)
		if button("publish-another", "Publish another") {
			publish_another()
		}
		publish_picasso("publish-done-picasso")
	}
}

// Back to the form for the next model: the team stays, the rest is cleared.
@(private = "file")
publish_another :: proc() {
	s := &app.publish
	job_drop(&s.sent)
	job_drop(&s.opening)
	job_drop(&s.opened)
	job_drop(&s.lookup)
	job_drop(&s.looked)
	publish_picture_set("")
	s.path, s.filled_for, s.error, s.lookup_key = "", "", "", ""
	field_set(&s.title, "")
	field_set(&s.ident, "")
	field_set(&s.note, "")
	s.licence = 0
	s.asking = .None
	s.celebrated = 0
	windows[.Publish].again = true
}

// Small pieces thrown up from the top of the box, falling, turning and
// fading out by the end.
confetti_draw :: proc(box: clay.BoundingBox, d: Confetti_Draw) {
	t := ui.theme
	colors := [?]clay.Color{t.accent, t.success, t.warning, t.error, t.info, t.bones[.Left_Leg], t.bones[.Extra], t.bones[.Right_Arm]}
	seconds := d.elapsed / 1000
	fade := clamp((CONFETTI_MS / 1000.0 - seconds) / 0.5, 0, 1)
	gravity := px(620)
	// The same pieces every time: a hash of the index gives each its own.
	noise :: proc(i, k: int) -> f32 {
		h := u32(i) * 747796405 + u32(k) * 2891336453 + 12345
		h = ((h >> ((h >> 28) + 4)) ~ h) * 277803737
		h = (h >> 22) ~ h
		return f32(h & 0xFFFF) / 0xFFFF
	}
	for i in 0 ..< CONFETTI_PIECES {
		x0 := box.x + box.width * (0.08 + 0.84 * noise(i, 0))
		y0 := box.y + px(40) + box.height * 0.1 * noise(i, 1)
		vx := (noise(i, 2) - 0.5) * px(320)
		vy := -px(160) - noise(i, 3) * px(260)
		x := x0 + vx * seconds + math.sin(seconds * 6 + f32(i)) * px(6)
		y := y0 + vy * seconds + 0.5 * gravity * seconds * seconds
		turn := noise(i, 4) * math.TAU + seconds * (noise(i, 5) - 0.5) * 14
		w, h := px(3 + 3 * noise(i, 6)), px(6 + 4 * noise(i, 7))
		color := to_fcolor(colors[i % len(colors)])
		color.a *= fade
		c, s := math.cos(turn), math.sin(turn)
		corner :: proc(x, y, c, s, dx, dy: f32) -> sdl.FPoint {
			return {x + dx * c - dy * s, y + dx * s + dy * c}
		}
		vertices := [4]sdl.Vertex {
			{corner(x, y, c, s, -w / 2, -h / 2), color, {}},
			{corner(x, y, c, s, w / 2, -h / 2), color, {}},
			{corner(x, y, c, s, w / 2, h / 2), color, {}},
			{corner(x, y, c, s, -w / 2, h / 2), color, {}},
		}
		indices := [6]i32{0, 1, 2, 0, 2, 3}
		_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], 4, &indices[0], 6)
	}
}
