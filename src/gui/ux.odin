package main

import clay "../vendor/clay"

// x: pointer emphasis, y: selection (also drives switches and disclosure arrows).
// Keep the colours out of the animation state: theme and contrast changes apply
// immediately even when the pointer reverses direction halfway through a fade.
Control_Motion :: struct {
	from, target: [2]f32,
	started: u64,
}

control_motion :: proc(id: clay.ElementId, over, selected: bool) -> [2]f32 {
	target := [2]f32{over ? 1 : 0, selected ? 1 : 0}
	// A still capture should always show the settled control, not a fraction
	// of a transition determined by how fast the offscreen renderer runs.
	if shot.path != "" {
		return target
	}
	m, found := ui.last_motion[id.id]
	if !found {
		if target == {} {
			return {}
		}
		// A newly opened panel arrives with its current selections intact.
		if selected && !clay.GetElementData(id).found {
			m.from.y, m.target.y = 1, 1
		}
	}
	value := m.target
	if m.from != m.target {
		elapsed := ui.last_frame - m.started
		DURATION_MS :: 115
		if elapsed < DURATION_MS {
			remaining := 1 - f32(elapsed) / DURATION_MS
			value += (m.from - m.target) * (remaining * remaining)
		}
	}
	if m.target != target {
		m = {value, target, ui.last_frame}
	}
	if value != target {
		ui.again = true
	}
	if value != target || target != {} {
		ui.motion[id.id] = m
	}
	return value
}

// Fading a transparent button must change opacity without interpolating its
// RGB channels through black, especially on the light theme.
ux_blend :: proc(base, ink: clay.Color, amount: f32) -> clay.Color {
	if amount == 0 {
		return base
	}
	if amount == 1 {
		return ink
	}
	if base.a == 0 {
		return {ink.r, ink.g, ink.b, ink.a * amount}
	}
	return base + (ink - base) * amount
}

action_fill :: proc(id: clay.ElementId, selected: bool, base := clay.Color{}, enabled := true) -> clay.Color {
	t := ui.theme
	if !enabled {
		return base == {} ? base : t.header
	}
	over := hovered(id)
	v := control_motion(id, over, selected)
	if over && ui.down {
		return selected ? t.accent_pressed : t.accent
	}
	return ux_blend(ux_blend(base, t.hover, v.x), ux_blend(t.accent, t.accent_hover, v.x), v.y)
}

widget_edge :: proc(focused, over: bool) -> clay.BorderElementConfig {
	if focused {
		return action_focus(true)
	}
	t := ui.theme
	return {color = over ? t.border_strong : t.widget_border, width = clay.BorderOutside(1)}
}
