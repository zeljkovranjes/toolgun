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
preference :: proc(key, name: string, value: bool) {
	if row() {
		if clay.UI()({layout = {sizing = {grow(), fixed(ROW_HEIGHT)}, childAlignment = {y = .Center}}}) {
			body(name)
		}
		on := value
		if check(key, "", &on) {
			gui_set(key, on ? "on" : "off")
			follow_theme()
		}
	}
}

settings_screen :: proc() {
	title("Settings")
	if clay.UI()({layout = {sizing = {clay.SizingGrow({max = px(640)}), fit()}, layoutDirection = .TopToBottom, childGap = pxu(SPACE_2)}}) {
		settings_header("Appearance")
		if row(SPACE_1) {
			body("Theme")
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			mode := gui_setting("theme")
			if mode == "" {
				mode = "dark"
			}
			for key, i in ([3]string{"dark", "light", "system"}) {
				labels := [3]string{"Dark", "Light", "System"}
				if button("theme-mode", labels[i], mode == key ? .Primary : .Normal, index = u32(i)) && key != mode {
					gui_set("theme", key)
					follow_theme()
				}
			}
		}
		preference("colorblind", "Colorblind mode", colorblind)
		if row(SPACE_4) {
			severity(.Success, "Success", SIZE_SMALL)
			severity(.Warning, "Warning", SIZE_SMALL)
			severity(.Error, "Error", SIZE_SMALL)
		}
		muted("Colorblind mode uses blue for left limbs and orange for right limbs.", SIZE_SMALL)
		preference(REDUCE_MOTION_SETTING, "Reduce motion", gui_setting(REDUCE_MOTION_SETTING) == "on")
		settings_header("3D view")
		preference("footfall_pulses", "Pulse at foot contact", show_footfalls)
		preference("selection_emission", "Highlight selected bones with light", show_emission)
		preference("viewport_stats", "Show viewport statistics and playback FPS", show_stats)
		settings_header("Motion capture")
		seconds := mocap_limit_seconds()
		if scrub("mocap-limit", "Longest clip (seconds)", &seconds, 5, 10, MOCAP_LONGEST) {
			gui_set(MOCAP_LIMIT_SETTING, fmt.tprintf("%.0f", seconds))
		}
		muted(fmt.tprintf("Up to %s of a video in one capture. %s is the most Toolgun can do at once.", mocap_length(f64(seconds)), mocap_length(f64(MOCAP_LONGEST))), SIZE_SMALL)
		preference(MOCAP_LONG_SETTING, "Warn before capturing more than a minute", gui_setting(MOCAP_LONG_SETTING) != "off")
		settings_header("Workspace")
		preference(CHIME_SETTING, "Play a sound when a model is published", gui_setting(CHIME_SETTING) != "off")
		if app.self_update.version != "" {
			preference("toolgun_updates", "Check for Toolgun updates at startup", gui_setting("toolgun_updates") != "off")
		}
		if row() {
			if button("settings-tools", "Choose pinned tools") {
				go(.Tools)
			}
			if button("settings-install", "Install and branches") {
				go(.Install)
			}
			if button("settings-doctor", "Run diagnostics") {
				go(.Doctor)
			}
		}
	}
}

@(private = "file")
settings_header :: proc(text: string) {
	if clay.UI()({
		layout = {sizing = {grow(), fixed(28)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}},
		backgroundColor = ui.theme.header,
	}) {
		label(text, ui.theme.text, SIZE_BODY, .Semibold)
	}
}
