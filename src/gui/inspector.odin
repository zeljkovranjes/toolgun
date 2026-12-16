package main

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"
import clay "../vendor/clay"

section_label :: proc(text: string) {
	clay.TextDynamic(strings.to_upper(text, context.temp_allocator), {
		textColor = ui.theme.text_muted, fontId = u16(Font.Semibold), fontSize = pxu(SIZE_SECTION),
		lineHeight = pxu(16), letterSpacing = pxu(1), wrapMode = .None,
	})
}

disclosure :: proc(id, text: string, closed: ^bool) -> bool {
	eid := clay.ID(id)
	t := ui.theme
	focused := focusable(eid)
	if clicked(eid) || focused && (key_pressed(sdl.K_SPACE) || key_pressed(sdl.K_RETURN)) {
		closed^ = !closed^
		focus_on(eid)
	}
	if clay.UI(eid)({
		layout = {sizing = {grow(), fixed(ROW_HEIGHT)}, childAlignment = {y = .Center}, childGap = pxu(SPACE_2), padding = pad(SPACE_1, 0)},
		backgroundColor = hovered(eid) ? t.hover : t.surface,
		border = {color = focused ? t.focus : t.border, width = {top = 1}},
	}) {
		rail_icon(closed^ ? .Right : .Down, t.text_muted, 12)
		label(text, t.text, SIZE_BODY, .Semibold, .None)
	}
	return !closed^
}

toggle :: proc(id: string, checked: ^bool, enabled := true, index: u32 = 0) -> bool {
	eid := clay.ID(id, index)
	focused := enabled && focusable(eid)
	activated := enabled && (clicked(eid) || focused && (key_pressed(sdl.K_SPACE) || key_pressed(sdl.K_RETURN)))
	if activated {
		focus_on(eid)
		checked^ = !checked^
	}
	t := ui.theme
	if clay.UI(eid)({
		layout = {sizing = {fixed(28), fixed(16)}, padding = pad(4, 0), childAlignment = {x = checked^ ? .Right : .Left, y = .Center}},
		backgroundColor = !enabled ? t.surface : checked^ ? t.accent : t.border_strong,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = action_focus(focused),
	}) {
		if clay.UI()({layout = {sizing = {fixed(8), fixed(8)}}, backgroundColor = enabled ? t.text : t.disabled, cornerRadius = clay.CornerRadiusAll(px(1))}) {}
	}
	return activated
}

// Drag from the original value (not last frame's rounded display). A single
// editor per window handles exact entry, including selection and paste.
scrub :: proc(id, caption: string, value: ^f32, step, lo, hi: f32, index: u32 = 0) -> bool {
	eid := clay.ID(id, index)
	t := ui.theme
	w := &ui.work
	focused := focusable(eid)
	over := hovered(eid)
	before := value^
	if ui.pressed && over {
		focus_on(eid)
		focused = true
		if !ui.double && w.editing != eid.id {
			ui.scrubbing, ui.scrub_origin, ui.scrub_value = eid.id, ui.pointer.x, before
		}
	}
	if focused && w.editing != eid.id && (over && ui.double && ui.pressed || key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER)) {
		ui.scrubbing = 0
		w.editing = eid.id
		field_set(&w.number, fmt.tprint(before))
		w.number.anchor = 0
		ui.again = true
	}
	editing := w.editing == eid.id && focused
	invalid := false
	if editing {
		ui.text_field = true
		field_edit(&w.number)
		n, ok := strconv.parse_f32(strings.trim_space(field_text(&w.number)))
		invalid = !ok || math.is_nan(n) || math.is_inf(n) || n < lo || n > hi
		if key_pressed(sdl.K_ESCAPE) {
			w.editing = 0
		} else if !invalid && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || ui.pressed && !over) {
			value^ = n
			w.editing = 0
		}
	} else if ui.scrubbing == eid.id && !ui.inert {
		if key_pressed(sdl.K_ESCAPE) {
			value^ = ui.scrub_value
			ui.scrubbing = 0
		} else {
			distance := (ui.pointer.x - ui.scrub_origin) / ui.scale
			value^ = clamp(ui.scrub_value + math.round(distance) * step, lo, hi)
		}
	} else if focused {
		if key_pressed(sdl.K_LEFT) || key_pressed(sdl.K_DOWN) {
			value^ = max(lo, before - step)
		} else if key_pressed(sdl.K_RIGHT) || key_pressed(sdl.K_UP) {
			value^ = min(hi, before + step)
		}
	}
	if clay.UI(eid)({
		layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_1, 0), childAlignment = {y = .Center}},
		backgroundColor = over ? t.hover : t.raised,
		border = {color = invalid ? t.error : focused ? t.focus : t.border, width = clay.BorderOutside(1)},
		cornerRadius = clay.CornerRadiusAll(px(CORNER)), clip = {horizontal = true},
	}) {
		if editing {
			field_run(&w.number, field_text(&w.number), true, .Mono)
		} else {
			if caption != "" {
				label(caption, axis_color(caption), SIZE_SMALL, .Semibold, .None)
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			precision := step >= 1 ? 0 : step >= 0.1 ? 1 : step >= 0.01 ? 2 : step >= 0.001 ? 3 : 4
			units := [5]f32{1, 0.1, 0.01, 0.001, 0.0001}
			display := abs(value^) < units[precision] * 0.5 ? f32(0) : value^
			label(fmt.tprintf("%.*f", precision, display), t.text, SIZE_SMALL, .Mono, .None)
		}
	}
	if over && !ui.down && !editing {
		tooltip("Drag or use arrows to adjust. Double-click for exact entry.", .Regular)
	}
	if before != value^ {
		ui.again = true
		return true
	}
	return false
}
