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
	// A downward caret in the colour given, for a list that drops down.
	Chevron,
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
	Rail_Draw,
	Preview_Draw,
	Duo_Draw,
	Rigger_Draw,
	Arm_Preview_Draw,
	Weapon_View_Draw,
	Ragdoll_Draw,
	Lod_Draw,
	Material_Draw,
	Browser_Draw,
	Shader_Draw,
	Face_Draw,
}

@(private = "file")
clips: [dynamic]sdl.Rect

// Draws a frame's render commands.
render :: proc(commands: ^clay.ClayArray(clay.RenderCommand)) {
	text_prepare(commands)
	clear(&clips)
	for i in 0 ..< commands.length {
		command := clay.RenderCommandArray_Get(commands, i)
		box := command.boundingBox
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
			rect := sdl.Rect{i32(box.x), i32(box.y), i32(math.ceil(box.width)), i32(math.ceil(box.height))}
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
			_ = sdl.SetRenderClipRect(ui.renderer, &rect)
		case .ScissorEnd:
			if len(clips) > 0 {
				pop(&clips)
			}
			if len(clips) > 0 {
				_ = sdl.SetRenderClipRect(ui.renderer, &clips[len(clips) - 1])
			} else {
				_ = sdl.SetRenderClipRect(ui.renderer, nil)
			}
		case .Custom:
			if draw := (^Custom_Draw)(command.renderData.custom.customData); draw != nil {
				switch d in draw^ {
				case Glyph_Draw:
					draw_glyph(box, d.glyph, d.color)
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
				case Ragdoll_Draw:
					ragdoll_draw(box)
				case Lod_Draw:
					lod_draw(box)
				case Material_Draw:
					material_draw(box, d)
				case Browser_Draw:
					browser_draw(box, d)
				case Shader_Draw:
					shader_draw(box, d)
				case Face_Draw:
					face_draw(box, d)
				}
			}
		case .None, .Image, .OverlayColorStart, .OverlayColorEnd:
		}
	}
}

@(private = "file")
fill_rounded :: proc(box: clay.BoundingBox, color: clay.Color, radius: f32) {
	if radius <= 0 {
		_ = sdl.SetRenderDrawColorFloat(ui.renderer, color.r / 255, color.g / 255, color.b / 255, color.a / 255)
		rect := sdl.FRect{box.x, box.y, box.width, box.height}
		_ = sdl.RenderFillRect(ui.renderer, &rect)
		return
	}
	outline := rounded_outline(box, radius, 0)
	fan(outline, {box.x + box.width / 2, box.y + box.height / 2}, to_fcolor(color))
}

// The points round a rounded rectangle, inset by inset, clockwise from the top
// left corner.
@(private = "file")
rounded_outline :: proc(box: clay.BoundingBox, radius, inset: f32) -> []sdl.FPoint {
	SEGMENTS :: 6
	r := max(0, min(radius - inset, (box.width - inset * 2) / 2, (box.height - inset * 2) / 2))
	x0, y0 := box.x + inset, box.y + inset
	x1, y1 := box.x + box.width - inset, box.y + box.height - inset
	centres := [4][2]f32{{x0 + r, y0 + r}, {x1 - r, y0 + r}, {x1 - r, y1 - r}, {x0 + r, y1 - r}}
	points := make([dynamic]sdl.FPoint, 0, 4 * (SEGMENTS + 1), context.temp_allocator)
	for centre, corner in centres {
		start := math.PI + f32(corner) * math.PI / 2
		for step in 0 ..= SEGMENTS {
			angle := start + f32(step) * (math.PI / 2) / SEGMENTS
			append(&points, sdl.FPoint{centre.x + math.cos(angle) * r, centre.y + math.sin(angle) * r})
		}
	}
	return points[:]
}

@(private = "file")
fan :: proc(points: []sdl.FPoint, centre: sdl.FPoint, color: sdl.FColor) {
	vertices := make([dynamic]sdl.Vertex, 0, len(points) + 1, context.temp_allocator)
	indices := make([dynamic]i32, 0, len(points) * 3, context.temp_allocator)
	append(&vertices, sdl.Vertex{centre, color, {}})
	for p in points {
		append(&vertices, sdl.Vertex{p, color, {}})
	}
	n := i32(len(points))
	for i in 0 ..< n {
		append(&indices, 0, 1 + i, 1 + (i + 1) % n)
	}
	_ = sdl.RenderGeometry(ui.renderer, nil, raw_data(vertices), i32(len(vertices)), raw_data(indices), i32(len(indices)))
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
	outer := rounded_outline(box, radius, 0)
	inner := rounded_outline(box, radius, f32(w.left))
	color := to_fcolor(data.color)
	vertices := make([dynamic]sdl.Vertex, 0, len(outer) * 2, context.temp_allocator)
	indices := make([dynamic]i32, 0, len(outer) * 6, context.temp_allocator)
	for i in 0 ..< len(outer) {
		append(&vertices, sdl.Vertex{outer[i], color, {}}, sdl.Vertex{inner[i], color, {}})
	}
	n := i32(len(outer))
	for i in 0 ..< n {
		a, b := i * 2, ((i + 1) % n) * 2
		append(&indices, a, b, a + 1, b, b + 1, a + 1)
	}
	_ = sdl.RenderGeometry(ui.renderer, nil, raw_data(vertices), i32(len(vertices)), raw_data(indices), i32(len(indices)))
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

	polygon :: proc(c: sdl.FPoint, r: f32, sides: int, rotation: f32) -> []sdl.FPoint {
		points := make([]sdl.FPoint, sides, context.temp_allocator)
		for i in 0 ..< sides {
			angle := rotation + f32(i) * 2 * math.PI / f32(sides)
			points[i] = {c.x + math.cos(angle) * r, c.y + math.sin(angle) * r}
		}
		return points
	}

	switch glyph {
	case .None:
	case .Error:
		fan(polygon(c, r, 8, math.PI / 8), c, fill)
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
		fan(polygon(c, r, 24, 0), c, fill)
		line({c.x - r * 0.45, c.y}, {c.x - r * 0.1, c.y + r * 0.35}, stroke, mark)
		line({c.x - r * 0.1, c.y + r * 0.35}, {c.x + r * 0.5, c.y - r * 0.35}, stroke, mark)
	case .Info:
		fill_rounded({c.x - r, c.y - r, r * 2, r * 2}, color, r * 0.35)
		line({c.x, c.y - r * 0.1}, {c.x, c.y + r * 0.55}, stroke, mark)
		line({c.x, c.y - r * 0.55}, {c.x, c.y - r * 0.4}, stroke, mark)
	case .Check:
		line({c.x - r * 0.6, c.y}, {c.x - r * 0.15, c.y + r * 0.45}, stroke, fill)
		line({c.x - r * 0.15, c.y + r * 0.45}, {c.x + r * 0.65, c.y - r * 0.45}, stroke, fill)
	case .Chevron:
		w := max(1, math.round(r * 0.22))
		line({c.x - r * 0.7, c.y - r * 0.3}, {c.x, c.y + r * 0.4}, w, fill)
		line({c.x, c.y + r * 0.4}, {c.x + r * 0.7, c.y - r * 0.3}, w, fill)
	}
}

@(private = "file")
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
