package main

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"
import clay "../vendor/clay"

section_label :: proc(text: string) {
	label(text, ui.theme.text, SIZE_SECTION, .Semibold, .None)
}

// Keep the label column independent of the width of the changing value.
@(deferred_none = clay._CloseElement)
property_row :: proc(caption: string, width: f32 = 112) -> bool {
	clay._OpenElement()
	clay.ConfigureOpenElement({layout = {
		sizing = {grow(), clay.SizingFit({min = px(CONTROL_HEIGHT)})},
		childGap = pxu(GAP), childAlignment = {y = .Center},
	}})
	if clay.UI()({layout = {sizing = {fixed(width), fit()}, childAlignment = {x = .Right}}}) {
		clay.TextDynamic(caption, {
			textColor = ui.theme.text_muted, textAlignment = .Right,
			fontSize = pxu(SIZE_BODY), lineHeight = pxu(line_height(SIZE_BODY)),
		})
	}
	return true
}

Fold_Draw :: struct {
	amount: f32,
	color: clay.Color,
}

// A section's header: click it, or Space, Enter and the arrow keys on it,
// to fold the section. What the user leaves open or closed is a GUI setting
// under the section's id, so it comes back the next time the window opens
// and after a restart; remember false keeps a section out of that (one
// whose id changes with what is shown).
disclosure :: proc(id, text: string, closed: ^bool, remember := true) -> bool {
	eid := clay.ID(id)
	t := ui.theme
	if remember && eid.id not_in ui.folds {
		ui.folds[eid.id] = true
		switch gui_setting(fold_setting(id)) {
		case "open":
			closed^ = false
		case "closed":
			closed^ = true
		}
	}
	was := closed^
	focused := focusable(eid)
	if clicked(eid) || focused && (key_pressed(sdl.K_SPACE) || key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER)) {
		closed^ = !closed^
		focus_on(eid)
	} else if focused && key_pressed(sdl.K_LEFT) {
		closed^ = true
	} else if focused && key_pressed(sdl.K_RIGHT) {
		closed^ = false
	}
	if remember && closed^ != was {
		gui_set(fold_setting(id), closed^ ? "closed" : "open")
	}
	v := control_motion(eid, hovered(eid), !closed^)
	if clay.UI(eid)({
		layout = {sizing = {grow(), fixed(ROW_HEIGHT)}, childAlignment = {y = .Center}, childGap = pxu(GAP), padding = pad(GAP, 0)},
		backgroundColor = ux_blend(t.header, t.raised, v.x),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = action_focus(focused),
	}) {
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Fold_Draw{v.y, ux_blend(t.text_muted, t.text, v.x)}
		if clay.UI()({layout = {sizing = {fixed(12), fixed(12)}}, custom = {customData = draw}}) {}
		label(text, t.text, SIZE_BODY, .Semibold, .None)
	}
	return !closed^
}

// The GUI setting a section's open or closed state is kept under.
@(private = "file")
fold_setting :: proc(id: string) -> string {
	return fmt.tprintf("fold.%s", id)
}

toggle :: proc(id: string, checked: ^bool, enabled := true, index: u32 = 0) -> bool {
	eid := clay.ID(id, index)
	focused := enabled && focusable(eid)
	activated := enabled && (clicked(eid) || focused && (key_pressed(sdl.K_SPACE) || key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER)))
	if activated {
		focus_on(eid)
		checked^ = !checked^
	}
	t := ui.theme
	over := enabled && hovered(eid)
	v := control_motion(eid, over, checked^)
	track := ux_blend(ux_blend(t.field, t.raised, v.x), ux_blend(t.accent, t.accent_hover, v.x), v.y)
	left := px(3) + math.round((px(28) - px(10) - 2 * px(3)) * v.y)
	if clay.UI(eid)({
		layout = {sizing = {fixed(28), fixed(16)}, padding = {left = u16(left)}, childAlignment = {y = .Center}},
		backgroundColor = enabled ? track : t.faint,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = widget_edge(focused, over),
	}) {
		if clay.UI()({layout = {sizing = {fixed(10), fixed(10)}}, backgroundColor = enabled ? ux_blend(t.text, t.on_accent, v.y) : t.disabled, cornerRadius = clay.CornerRadiusAll(px(2))}) {}
	}
	return activated
}

// Drag from the original value (not last frame's rounded display). A single
// editor per window handles exact entry, including selection and paste.
@(private = "file")
scrub_precision :: proc(step: f32) -> int {
	return step >= 1 ? 0 : step >= 0.1 ? 1 : step >= 0.01 ? 2 : step >= 0.001 ? 3 : 4
}

scrub :: proc(id, caption: string, value: ^f32, step, lo, hi: f32, index: u32 = 0, enabled := true) -> bool {
	eid := clay.ID(id, index)
	t := ui.theme
	w := &ui.work
	if !enabled {
		if clay.UI(eid)({
			layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, padding = pad(GAP, 0), childAlignment = {y = .Center}},
			backgroundColor = t.background, cornerRadius = clay.CornerRadiusAll(px(CORNER)), clip = {horizontal = true},
		}) {
			label(caption, t.text_muted, SIZE_SMALL, .Regular, .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			label(fmt.tprintf("%.*f", scrub_precision(step), value^), t.text_muted, SIZE_MONO, .Mono, .None)
		}
		return false
	}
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
	v := control_motion(eid, over, ui.scrubbing == eid.id)
	edge := widget_edge(focused, over)
	if invalid {
		edge.color = t.error
	}
	offset: f32
	if editing {
		room := element_width(eid) - 2 * px(GAP)
		if room > 0 {
			offset = caret_scroll(field_text(&w.number), w.number.cursor, .Mono, room)
		}
	}
	fill := ux_blend(ux_blend(t.raised, t.widget, v.x), t.accent, v.y)
	if clay.UI(eid)({
		layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, padding = pad(GAP, 0), childAlignment = {y = .Center}},
		backgroundColor = editing ? t.field : fill,
		border = edge, cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		clip = {horizontal = true, childOffset = {offset, 0}},
	}) {
		if editing {
			field_run(&w.number, field_text(&w.number), true, .Mono)
		} else {
			if caption != "" {
				ink := axis_color(caption)
				if ink == t.text_muted {
					ink = t.text
				}
				label(caption, ux_blend(ink, t.on_accent, v.y), SIZE_SMALL, .Semibold, .None)
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			precision := scrub_precision(step)
			units := [5]f32{1, 0.1, 0.01, 0.001, 0.0001}
			display := abs(value^) < units[precision] * 0.5 ? f32(0) : value^
			label(fmt.tprintf("%.*f", precision, display), ux_blend(t.text, t.on_accent, v.y), SIZE_MONO, .Mono, .None)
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
