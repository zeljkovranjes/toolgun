package main

import "core:math"

import sdl "vendor:sdl3"

import clay "../vendor/clay"

// A severity glyph, drawn as a vector shape so it is sharp at any scale and its
// shape tells the severity apart without colour (rules DP4, CC4).
Glyph :: enum uintptr {
	None,
	Error,
	Warning,
	Success,
	Info,
	// A bare tick in the colour given, for a ticked box.
	Check,
	// Two strokes crossed, for what is closed or taken away.
	Cross,
	// A downward caret in the colour given, for a list that drops down.
	Chevron,
	// Dots around a ring, the brightest going round: something is under way.
	Spinner,
}

// What a custom element draws: Clay draws a rectangle for any element with a
// background colour, so the glyph's colour travels here instead.
Glyph_Draw :: struct {
	glyph: Glyph,
	color: clay.Color,
}

// A custom element's drawing, behind its customData pointer.
Custom_Draw :: union {
	Glyph_Draw,
	Fold_Draw,
	Rail_Draw,
	Preview_Draw,
	Duo_Draw,
	Rigger_Draw,
	Arm_Preview_Draw,
	Weapon_View_Draw,
	Hold_View_Draw,
	Send_Draw,
	Weapon_Picture_Draw,
	Motion_View_Draw,
	Ragdoll_Draw,
	Sway_Draw,
	Anim_Draw,
	Anim_Strip_Draw,
	Lod_Draw,
	Gibs_Draw,
	Material_Draw,
	Browser_Draw,
	Model_Thumb_Draw,
	Shader_Draw,
	Face_Draw,
	Mocap_Draw,
	Publish_Draw,
	Confetti_Draw,
}

@(private = "file")
clips: [dynamic]sdl.Rect
// The same as they were placed.
@(private = "file")
clipped: [dynamic]clay.BoundingBox

// Draws a frame's render commands.
render :: proc(commands: ^clay.ClayArray(clay.RenderCommand)) {
	context.allocator = windows[.Main].ctx.allocator
	text_prepare(commands)
	clear(&clips)
	clear(&clipped)
	for i in 0 ..< commands.length {
		command := clay.RenderCommandArray_Get(commands, i)
		box := command.boundingBox
		// Keep the scissor stack balanced even through a completely clipped
		// subtree. In particular, do not rasterise invisible custom previews.
		if len(clips) > 0 && command.commandType != .ScissorStart && command.commandType != .ScissorEnd {
			c := clips[len(clips) - 1]
			if c.w == 0 || c.h == 0 || box.x >= f32(c.x + c.w) || box.y >= f32(c.y + c.h) ||
			   box.x + box.width <= f32(c.x) || box.y + box.height <= f32(c.y) {
				continue
			}
		}
		switch command.commandType {
		case .Rectangle:
			data := command.renderData.rectangle
			fill_rounded(box, data.backgroundColor, data.cornerRadius.topLeft)
		case .Border:
			data := command.renderData.border
			draw_border(box, data)
		case .Text:
			draw_text(box, command.renderData.text)
		case .ScissorStart:
			// Snap both edges, not the size: adjacent panels then share exactly
			// one boundary even at fractional scale or negative scroll offsets.
			x, y := math.round(box.x), math.round(box.y)
			rect := sdl.Rect{i32(x), i32(y), i32(math.round(box.x + box.width) - x), i32(math.round(box.y + box.height) - y)}
			if len(clips) > 0 {
				// A region scrolled wholly out of its parent clips to nothing:
				// SDL turns clipping off for the negative size an empty
				// intersection leaves, and the region would draw over the window.
				outer := clips[len(clips) - 1]
				if !sdl.GetRectIntersection(rect, outer, &rect) {
					rect = {}
				}
			}
			append(&clips, rect)
			append(&clipped, box)
			_ = sdl.SetRenderClipRect(ui.renderer, &rect)
		case .ScissorEnd:
			if len(clips) > 0 {
				scroll_bar_draw(pop(&clipped))
				pop(&clips)
			}
			if len(clips) > 0 {
				_ = sdl.SetRenderClipRect(ui.renderer, &clips[len(clips) - 1])
			} else {
				_ = sdl.SetRenderClipRect(ui.renderer, nil)
			}
		case .Custom:
			context.allocator = ui.ctx.allocator
			if draw := (^Custom_Draw)(command.renderData.custom.customData); draw != nil {
				switch d in draw^ {
				case Glyph_Draw:
					draw_glyph(box, d.glyph, d.color)
				case Fold_Draw:
					draw_fold(box, d)
				case Rail_Draw:
					draw_rail_icon(box, d)
				case Preview_Draw:
					preview_draw(box, d)
				case Duo_Draw:
					duo_draw(box, d)
				case Rigger_Draw:
					rigger_draw(box)
				case Arm_Preview_Draw:
					arm_preview_draw(box, d)
				case Weapon_View_Draw:
					weapon_view_draw(box, d)
				case Hold_View_Draw:
					hold_view_draw(box)
				case Send_Draw:
					send_draw(box)
				case Weapon_Picture_Draw:
					weapon_picture_draw(box, d)
				case Motion_View_Draw:
					if app.motion.page == .Hits {
						motion_hits_draw(box)
						break
					}
					motion_view_draw(box)
				case Ragdoll_Draw:
					ragdoll_draw(box)
				case Sway_Draw:
					sway_draw(box)
				case Anim_Draw:
					anim_draw(box)
				case Anim_Strip_Draw:
					anim_strip_draw(box)
				case Lod_Draw:
					lod_draw(box)
				case Gibs_Draw:
					gibs_draw(box)
				case Material_Draw:
					material_draw(box, d)
				case Browser_Draw:
					browser_draw(box, d)
				case Model_Thumb_Draw:
					draw_fitted(box, d.texture)
				case Shader_Draw:
					shader_draw(box, d)
				case Face_Draw:
					face_draw(box, d)
				case Mocap_Draw:
					fill_rounded(box, ui.theme.field, 0)
					mocap_draw(box)
				case Publish_Draw:
					publish_draw(box)
				case Confetti_Draw:
					confetti_draw(box, d)
				}
			}
		case .None, .Image, .OverlayColorStart, .OverlayColorEnd:
		}
	}
}

@(private)
fill_rounded :: proc(box: clay.BoundingBox, color: clay.Color, radius: f32) {
	if radius <= 0 {
		_ = sdl.SetRenderDrawColorFloat(ui.renderer, color.r / 255, color.g / 255, color.b / 255, color.a / 255)
		rect := sdl.FRect{box.x, box.y, box.width, box.height}
		_ = sdl.RenderFillRect(ui.renderer, &rect)
		return
	}
	round_mesh(box, radius, 0, to_fcolor(color))
}

// Constant quarter-circle samples and connectivity. A fill uses two perimeter
// rings and a centre fan. Outlines use three rings (four for a thick stroke).
// One device pixel of coverage across the edge softens the corners but leaves
// pixel-aligned straight edges crisp, independent of display scale.
@(private = "file")
QUARTER :: [?][2]f32{{1, 0}, {0.92388, 0.38268}, {0.70711, 0.70711}, {0.38268, 0.92388}, {0, 1}}
@(private = "file")
RING_POINTS :: 4 * len(QUARTER)

@(private = "file")
round_mesh :: proc(box: clay.BoundingBox, radius, width: f32, color: sdl.FColor) {
	if box.width <= 0 || box.height <= 0 {
		return
	}
	@(static) stroke_indices: [RING_POINTS * 18]i32
	@(static) fill_indices: [RING_POINTS * 9]i32
	if fill_indices[1] == 0 {
		for band in 0 ..< 3 {
			for i in 0 ..< RING_POINTS {
				a := i32(band * RING_POINTS + i)
				b := i32(band * RING_POINTS + (i + 1) % RING_POINTS)
				j := (band * RING_POINTS + i) * 6
				stroke_indices[j], stroke_indices[j+1], stroke_indices[j+2] = a, b, a + RING_POINTS
				stroke_indices[j+3], stroke_indices[j+4], stroke_indices[j+5] = b, b + RING_POINTS, a + RING_POINTS
				if band == 1 {
					k := RING_POINTS * 6 + 3 * i
					fill_indices[k], fill_indices[k+1], fill_indices[k+2] = a, b, 2 * RING_POINTS
				}
			}
		}
		copy(fill_indices[:RING_POINTS * 6], stroke_indices[:RING_POINTS * 6])
	}

	half := min(box.width, box.height) / 2
	r := min(half, radius)
	fill := width == 0 || width >= half
	rings := fill ? 2 : width == 1 ? 3 : 4
	insets := [4]f32{-0.5, 0.5, width == 1 ? 1.5 : width - 0.5, width + 0.5}
	vertices: [RING_POINTS * 4]sdl.Vertex = ---
	for j in 0 ..< rings {
		inset := min(insets[j], half)
		corner := max(r, inset)
		x0, x1 := box.x + corner, box.x + box.width - corner
		y0, y1 := box.y + corner, box.y + box.height - corner
		centres := [4][2]f32{{x0, y0}, {x1, y0}, {x1, y1}, {x0, y1}}
		ink := color
		if j == 0 || !fill && j == rings - 1 {
			ink.a = 0
		}
		for q, i in QUARTER {
			v := q * (corner - inset)
			directions := [4][2]f32{{-v.x, -v.y}, {v.y, -v.x}, v, {-v.y, v.x}}
			for centre, side in centres {
				p := centre + directions[side]
				vertices[j * RING_POINTS + side * len(QUARTER) + i] = {{p.x, p.y}, ink, {}}
			}
		}
	}
	if fill {
		vertices[2 * RING_POINTS] = {{box.x + box.width / 2, box.y + box.height / 2}, color, {}}
		_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], 2 * RING_POINTS + 1, &fill_indices[0], len(fill_indices))
	} else {
		_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], i32(rings * RING_POINTS), &stroke_indices[0], i32((rings - 1) * RING_POINTS * 6))
	}
}

@(private = "file")
draw_border :: proc(box: clay.BoundingBox, data: clay.BorderRenderData) {
	w := data.width
	radius := data.cornerRadius.topLeft
	if radius <= 0 || !(w.left == w.right && w.left == w.top && w.left == w.bottom) {
		_ = sdl.SetRenderDrawColorFloat(ui.renderer, data.color.r / 255, data.color.g / 255, data.color.b / 255, data.color.a / 255)
		sides := [4]sdl.FRect {
			{box.x, box.y, f32(w.left), box.height},
			{box.x + box.width - f32(w.right), box.y, f32(w.right), box.height},
			{box.x, box.y, box.width, f32(w.top)},
			{box.x, box.y + box.height - f32(w.bottom), box.width, f32(w.bottom)},
		}
		for &side in sides {
			if side.w > 0 && side.h > 0 {
				_ = sdl.RenderFillRect(ui.renderer, &side)
			}
		}
		return
	}
	if w.left > 0 {
		round_mesh(box, radius, f32(w.left), to_fcolor(data.color))
	}
}

@(private = "file")
draw_fold :: proc(box: clay.BoundingBox, d: Fold_Draw) {
	angle := d.amount * math.PI / 2
	dir := [2]f32{math.cos(angle), math.sin(angle)}
	side := [2]f32{-dir.y, dir.x}
	c := [2]f32{box.x + box.width / 2, box.y + box.height / 2}
	r := box.width * 0.34
	tip := c + dir * r
	base := c - dir * (r * 0.6)
	a, b := base + side * r, base - side * r
	ink := to_fcolor(d.color)
	vertices := [3]sdl.Vertex{{{tip.x, tip.y}, ink, {}}, {{a.x, a.y}, ink, {}}, {{b.x, b.y}, ink, {}}}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], 3, nil, 0)
}

@(private = "file")
fan :: proc(points: []sdl.FPoint, centre: sdl.FPoint, color: sdl.FColor) {
	vertices: [25]sdl.Vertex = ---
	indices: [24 * 3]i32 = ---
	vertices[0] = {centre, color, {}}
	n := i32(len(points))
	for p, i in points {
		vertices[i + 1] = {p, color, {}}
		indices[i*3], indices[i*3+1], indices[i*3+2] = 0, i32(i) + 1, 1 + (i32(i) + 1) % n
	}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], n + 1, &indices[0], n * 3)
}

// Error: a cross in an octagon. Warning: an exclamation mark in a triangle.
// Success: a tick in a circle. Info: an "i" in a rounded square (rule CC4).
@(private = "file")
draw_glyph :: proc(box: clay.BoundingBox, glyph: Glyph, color: clay.Color) {
	c := sdl.FPoint{box.x + box.width / 2, box.y + box.height / 2}
	r := min(box.width, box.height) / 2
	fill := to_fcolor(color)
	mark := to_fcolor(ui.theme.background)
	stroke := max(1, math.round(r * 0.28))

	points: [24]sdl.FPoint = ---
	polygon :: proc(c: sdl.FPoint, r: f32, points: []sdl.FPoint, rotation: f32) -> []sdl.FPoint {
		for i in 0 ..< len(points) {
			angle := rotation + f32(i) * 2 * math.PI / f32(len(points))
			points[i] = {c.x + math.cos(angle) * r, c.y + math.sin(angle) * r}
		}
		return points
	}

	switch glyph {
	case .None:
	case .Error:
		fan(polygon(c, r, points[:8], math.PI / 8), c, fill)
		d := r * 0.42
		line({c.x - d, c.y - d}, {c.x + d, c.y + d}, stroke, mark)
		line({c.x - d, c.y + d}, {c.x + d, c.y - d}, stroke, mark)
	case .Warning:
		top := sdl.FPoint{c.x, c.y - r}
		left := sdl.FPoint{c.x - r * 1.05, c.y + r * 0.85}
		right := sdl.FPoint{c.x + r * 1.05, c.y + r * 0.85}
		fan({top, right, left}, {c.x, c.y + r * 0.25}, fill)
		line({c.x, c.y - r * 0.35}, {c.x, c.y + r * 0.25}, stroke, mark)
		line({c.x, c.y + r * 0.48}, {c.x, c.y + r * 0.6}, stroke, mark)
	case .Success:
		fan(polygon(c, r, points[:], 0), c, fill)
		line({c.x - r * 0.45, c.y}, {c.x - r * 0.1, c.y + r * 0.35}, stroke, mark)
		line({c.x - r * 0.1, c.y + r * 0.35}, {c.x + r * 0.5, c.y - r * 0.35}, stroke, mark)
	case .Info:
		fill_rounded({c.x - r, c.y - r, r * 2, r * 2}, color, r * 0.35)
		line({c.x, c.y - r * 0.1}, {c.x, c.y + r * 0.55}, stroke, mark)
		line({c.x, c.y - r * 0.55}, {c.x, c.y - r * 0.4}, stroke, mark)
	case .Check:
		line({c.x - r * 0.6, c.y}, {c.x - r * 0.15, c.y + r * 0.45}, stroke, fill)
		line({c.x - r * 0.15, c.y + r * 0.45}, {c.x + r * 0.65, c.y - r * 0.45}, stroke, fill)
	case .Cross:
		r *= 0.7
		line({c.x - r, c.y - r}, {c.x + r, c.y + r}, stroke, fill)
		line({c.x - r, c.y + r}, {c.x + r, c.y - r}, stroke, fill)
	case .Chevron:
		w := max(1, math.round(r * 0.22))
		line({c.x - r * 0.7, c.y - r * 0.3}, {c.x, c.y + r * 0.4}, w, fill)
		line({c.x, c.y + r * 0.4}, {c.x + r * 0.7, c.y - r * 0.3}, w, fill)
	case .Spinner:
		// A step every 100 ms: the loop wakes that often while a job runs.
		DOTS :: 8
		head := int(sdl.GetTicks() / 100) % DOTS
		dot := max(1, r * 0.2)
		for i in 0 ..< DOTS {
			angle := f32(i) * 2 * math.PI / DOTS - math.PI / 2
			p := sdl.FPoint{c.x + math.cos(angle) * (r - dot), c.y + math.sin(angle) * (r - dot)}
			ink := fill
			ink.a *= 0.2 + 0.8 * f32((i - head + DOTS) % DOTS) / (DOTS - 1)
			fan(polygon(p, dot, points[:8], 0), p, ink)
		}
	}
}

line :: proc(a, b: sdl.FPoint, width: f32, color: sdl.FColor) {
	dx, dy := b.x - a.x, b.y - a.y
	length := math.sqrt(dx * dx + dy * dy)
	if length == 0 {
		return
	}
	nx, ny := -dy / length * width / 2, dx / length * width / 2
	vertices := [4]sdl.Vertex {
		{{a.x + nx, a.y + ny}, color, {}},
		{{b.x + nx, b.y + ny}, color, {}},
		{{b.x - nx, b.y - ny}, color, {}},
		{{a.x - nx, a.y - ny}, color, {}},
	}
	indices := [6]i32{0, 1, 2, 0, 2, 3}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], 4, &indices[0], 6)
}
