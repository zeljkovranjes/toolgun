package main

import "core:fmt"
import clay "../vendor/clay"

colorblind: bool
show_stats: bool
show_emission: bool
show_footfalls: bool

// Separate left and right with blue and orange. The glyphs, joint outlines,
// axis letters and switch positions remain readable without hue cues.
accessible_palette :: proc(t: ^Palette) {
	if t.background == DARK.background {
		t.text_muted = {179, 191, 208, 255}
		t.error = {255, 139, 115, 255}
		t.warning = {247, 210, 83, 255}
		t.success = {80, 209, 229, 255}
		t.error_surface, t.warning_surface, t.success_surface = {56, 31, 25, 255}, {49, 42, 22, 255}, {14, 39, 48, 255}
		t.bones = {.Trunk = {239, 244, 249, 255}, .Left_Arm = {73, 176, 255, 255}, .Left_Leg = {138, 222, 255, 255}, .Right_Arm = {255, 151, 65, 255}, .Right_Leg = {255, 210, 104, 255}, .Extra = {214, 160, 232, 255}}
		t.focus = {254, 233, 124, 255}
	} else {
		t.error, t.warning, t.success = {143, 34, 11, 255}, {116, 76, 2, 255}, {0, 93, 138, 255}
		t.success_surface = {210, 239, 251, 255}
		t.bones = {.Trunk = {36, 39, 53, 255}, .Left_Arm = {12, 75, 177, 255}, .Left_Leg = {0, 109, 131, 255}, .Right_Arm = {167, 64, 0, 255}, .Right_Leg = {138, 89, 0, 255}, .Extra = {125, 40, 135, 255}}
	}
}

axis_color :: proc(axis: string) -> clay.Color {
	t := ui.theme
	switch axis {
	case "X": return colorblind ? t.bones[.Right_Arm] : t.error
	case "Y": return colorblind ? t.bones[.Trunk] : t.success
	case "Z": return t.accent_text
	}
	return t.text_muted
}

@(private = "file")
preference :: proc(key, name: string, value: bool, hint := "") {
	on := value
	if check(key, name, &on, hint = hint) {
		gui_set(key, on ? "on" : "off")
		follow_theme()
	}
}

settings_screen :: proc() {
	title("Settings")
	if clay.UI()({layout = {sizing = {clay.SizingGrow({max = px(640)}), fit()}, layoutDirection = .TopToBottom, childGap = pxu(SPACE_2)}}) {
		settings_header("Appearance")
		if property_row("Theme") {
			mode := gui_setting("theme")
			keys := [3]string{"dark", "light", "system"}
			at := mode == "light" ? 1 : mode == "system" ? 2 : 0
			if choices("theme-mode", {"Dark", "Light", "System"}, &at) {
				gui_set("theme", keys[at])
				follow_theme()
			}
		}
		preference("colorblind", "Colours for the colour-blind", colorblind, "Blue for the left side, orange for the right")
		preference(REDUCE_MOTION_SETTING, "Reduce motion", gui_setting(REDUCE_MOTION_SETTING) == "on")
		settings_header("3D view")
		preference("footfall_pulses", "Pulse at foot contact", show_footfalls)
		preference("selection_emission", "Highlight selected bones with light", show_emission)
		preference("viewport_stats", "Show triangles and frames a second", show_stats)
		settings_header("Motion capture")
		seconds := mocap_limit_seconds()
		if scrub("mocap-limit", "Longest clip (seconds)", &seconds, 5, 10, MOCAP_LONGEST) {
			gui_set(MOCAP_LIMIT_SETTING, fmt.tprintf("%.0f", seconds))
		}
tip(fmt.tprintf("%s of a video in one go. %s is the most Toolgun can do.", mocap_length(f64(seconds)), mocap_length(f64(MOCAP_LONGEST))))
		preference(MOCAP_LONG_SETTING, "Warn before capturing more than a minute", gui_setting(MOCAP_LONG_SETTING) != "off")
		settings_header("Toolgun")
		preference(CHIME_SETTING, "Play a sound when a model is published", gui_setting(CHIME_SETTING) != "off")
		if app.self_update.version != "" {
			preference("toolgun_updates", "Check for Toolgun updates at startup", gui_setting("toolgun_updates") != "off")
		}
	}
}

@(private = "file")
settings_header :: proc(text: string) {
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {top = pxu(SPACE_3)}}}) {
		section_label(text)
	}
}
