package main

import "core:fmt"
import "core:math/linalg"

import sdl "vendor:sdl3"
import clay "../vendor/clay"

// Static previews can redraw the UI, handles and overlays independently of the
// model. The source owner invalidates this key whenever it rebuilds a view.
Studio_Key :: struct {
	view: ^Rig_View,
	version: int,
	rows: [3][3]f32,
	origin: [2]f32,
	scale: f32,
	look: [3]f32,
	box: clay.BoundingBox,
	plain: clay.Color,
	wireframe: bool,
}

studio_key :: proc(view: ^Rig_View, rows: [3][3]f32, origin: [2]f32, scale: f32, box: clay.BoundingBox) -> Studio_Key {
	return {view, view.pose_version, rows, origin, scale, view.look, box, ui.theme.mesh, ui.wireframe}
}

studio_two_sided :: #force_inline proc(n, left, up, fwd: [3]f32, tint: [4]f32) -> [4]f32 {
	facing := [3]f32{-linalg.dot(n, left), linalg.dot(n, up), -linalg.dot(n, fwd)}
	return studio_light(facing.z < 0 ? -facing : facing, tint)
}

// Linear light. A soft overhead key, sky fill and a cool grazing reflection.
// Shade vertices, not fragments; the rasterizer interpolates before sRGB.
studio_light :: #force_inline proc(n: [3]f32, tint: [4]f32) -> [4]f32 {
	key := max(0, linalg.dot(n, LIGHT_DIRECTION))
	sky := 0.27 + 0.11 * n.y + 0.78 * key
	rim := 1 - min(abs(n.z), 1)
	rim *= rim * rim
	spec := max(0, linalg.dot(n, [3]f32{-0.193, 0.30, 0.934}))
	spec *= spec
	spec *= spec
	spec *= spec
	spec = spec * spec * 0.095
	return {
		tint.r * sky + 0.048 * rim + spec,
		tint.g * (sky + 0.02) + 0.095 * rim + spec,
		tint.b * (sky + 0.05) + 0.175 * rim + spec,
		tint.a,
	}
}

studio_bone :: proc(a, b: [2]f32, color: sdl.FColor, selected: bool) {
	d := b - a
	scale := ui.scale
	length := linalg.length(d)
	if length < 8 * scale {
		stroke(a, b, 1.5 * scale, color)
		return
	}
	if selected && show_emission {
		// Emissive blue is local to the selected segment, never a full-frame blur.
		emit := colorblind ? color : sdl.FColor{0.24, 0.65, 1, 1}
		emit.a = 0.12
		stroke(a, b, 14 * scale, emit)
		emit.a = 0.26
		stroke(a, b, 8 * scale, emit)
	}
	p := a + d * 0.26
	n := [2]f32{-d.y, d.x} * (min(4 * scale, length * 0.092) / length)
	shadow := sdl.FColor{color.r * 0.42, color.g * 0.52, color.b * 0.75, 1}
	vertices := [6]sdl.Vertex{
		{sdl.FPoint(a), color, {}}, {sdl.FPoint(p + n), shadow, {}}, {sdl.FPoint(b), shadow, {}},
		{sdl.FPoint(a), color, {}}, {sdl.FPoint(p - n), color, {}}, {sdl.FPoint(b), color, {}},
	}
	_ = sdl.RenderGeometry(ui.renderer, nil, &vertices[0], 6, nil, 0)
	if selected {
		stroke(a, b, 1.5 * scale, to_fcolor(ui.theme.text))
	}
}

@(private = "file")
studio_label :: proc(at: [2]f32, text: string, color: clay.Color) {
	draw_text({x = at.x, y = at.y}, {fontId = u16(Font.Mono), fontSize = pxu(SIZE_SMALL), textColor = color, stringContents = {length = i32(len(text)), chars = raw_data(text)}})
}

studio_axes :: proc(box: clay.BoundingBox, rows: [3][3]f32) {
	if box.width < px(128) || box.height < px(100) {
		return
	}
	origin := [2]f32{box.x + box.width - px(44), box.y + px(44)}
	for axis, i in ([3]string{"X", "Y", "Z"}) {
		d := [2]f32{rows[0][i], -rows[1][i]}
		c := axis_color(axis)
		if abs(rows[2][i]) > 0.96 {
			ring(origin, px(4), px(1.5), to_fcolor(c))
			d = {-0.36, 0.36}
		} else {
			stroke(origin, origin + d * px(20), px(1.5), to_fcolor(c))
		}
		studio_label(origin + d * px(29) - {px(3), 0}, axis, c)
	}
	disc(origin, px(2), to_fcolor(ui.theme.text))
}

studio_mesh_stats :: proc(box: clay.BoundingBox, triangles: int, offset: f32 = 0) {
	if !show_stats || box.width < px(230) || triangles == 0 {
		return
	}
	studio_label({box.x + px(12), box.y + px(16) + offset}, fmt.tprintf("%d tris", triangles), ui.theme.text_muted)
}
