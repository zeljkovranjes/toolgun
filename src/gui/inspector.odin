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
	if ui.seek.frames > 0 && ui.seek.section == eid.id {
		closed^ = false
	}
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
		layout = {sizing = {grow(), fixed(SECTION_HEIGHT)}, childAlignment = {y = .Center}, childGap = pxu(SPACE_2)},
		border = action_focus(focused),
	}) {
		label(text, v.x > 0 || !closed^ ? t.text : t.text_muted, SIZE_BODY, .Semibold, .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		draw := new(Custom_Draw, context.temp_allocator)
		draw^ = Fold_Draw{v.y, ux_blend(t.text_muted, t.text, v.x)}
		if clay.UI()({layout = {sizing = {fixed(12), fixed(12)}}, custom = {customData = draw}}) {}
	}
	return !closed^
}

// The GUI setting a section's open or closed state is kept under.
@(private = "file")
fold_setting :: proc(id: string) -> string {
	return fmt.tprintf("fold.%s", id)
}

// The steps a number is written in.
@(private = "file")
scrub_precision :: proc(step: f32) -> int {
	return step >= 1 ? 0 : step >= 0.1 ? 1 : step >= 0.01 ? 2 : step >= 0.001 ? 3 : 4
}

// A number: its name on the left, its value in a well on the right. A click
// types it, dragging either of them sideways changes it, the arrows step it.
// A name of one letter (an axis) leaves the rest of the row to the value.
scrub :: proc(id, caption: string, value: ^f32, step, lo, hi: f32, index: u32 = 0, enabled := true, hint := "") -> bool {
	eid := clay.ID(id, index)
	t := ui.theme
	w := &ui.work
	focused := enabled && focusable(eid)
	over := enabled && hovered(eid)
	before := value^
	if over && ui.pressed {
		focus_on(eid)
		focused = true
		if w.editing != eid.id {
			ui.scrubbing, ui.scrub_origin, ui.scrub_value = eid.id, ui.pointer.x, before
		}
	}
	// A press let go where it was: not a drag, but a wish to type.
	still := ui.scrubbing == eid.id && ui.released && abs(ui.pointer.x - ui.scrub_origin) < px(3)
	if focused && w.editing != eid.id && (still || key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER)) {
		ui.scrubbing = 0
		w.editing = eid.id
		value^ = ui.released ? ui.scrub_value : before
		field_set(&w.number, fmt.tprint(value^))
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
		} else if distance := ui.pointer.x - ui.scrub_origin; abs(distance) >= px(3) || value^ != ui.scrub_value {
			value^ = clamp(ui.scrub_value + math.round(distance / ui.scale) * step, lo, hi)
		}
	} else if focused {
		if key_pressed(sdl.K_LEFT) || key_pressed(sdl.K_DOWN) {
			value^ = max(lo, before - step)
		} else if key_pressed(sdl.K_RIGHT) || key_pressed(sdl.K_UP) {
			value^ = min(hi, before + step)
		}
	}
	if over && !editing || ui.scrubbing == eid.id {
		pointer_shape(.EW_RESIZE)
	}
	offset: f32
	well := clay.ID(id, index + 1 << 16)
	if editing {
		pointer_shape(.TEXT)
		if room := element_width(well) - 2 * px(SPACE_2); room > 0 {
			offset = caret_scroll(field_text(&w.number), w.number.cursor, .Regular, room)
		}
	}
	axis := len(caption) <= 1
	if clay.UI(eid)({layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
		if caption != "" {
			ink := axis_color(caption)
			if ink == t.text_muted {
				ink = enabled ? t.text : t.disabled
			}
			if clay.UI()({layout = {sizing = {axis ? fit() : grow(), fit()}}, clip = {horizontal = !axis}}) {
				label(caption, ink, SIZE_SMALL, wrap = .None)
			}
		}
		if clay.UI(well)({
			layout = {sizing = {axis ? grow() : fixed(NUMBER_WIDTH), grow()}, padding = pad(SPACE_2, 0), childAlignment = {x = editing ? .Left : .Right, y = .Center}},
			backgroundColor = enabled ? t.field : t.surface,
			border = field_edge(editing || focused && ui.keyed, over || ui.scrubbing == eid.id, invalid),
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			clip = {horizontal = true, childOffset = {offset, 0}},
		}) {
			if editing {
				field_run(&w.number, field_text(&w.number), true, .Regular)
			} else {
				precision := scrub_precision(step)
				units := [5]f32{1, 0.1, 0.01, 0.001, 0.0001}
				display := abs(value^) < units[precision] * 0.5 ? f32(0) : value^
				label(fmt.tprintf("%.*f", precision, display), enabled ? t.text : t.disabled, SIZE_BODY, wrap = .None)
			}
		}
	}
	if hint != "" && over && !ui.down && !editing {
		tooltip(hint, .Regular)
	}
	if before != value^ {
		ui.again = true
		return true
	}
	return false
}
