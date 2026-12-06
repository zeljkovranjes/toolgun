package main

import sdl "vendor:sdl3"

import "../presenters"
import clay "../vendor/clay"

// The Tools screen: every tool with what it does, whether it is on, and a way
// to open it. A tool that is on also opens from the sidebar.
tools_screen :: proc() {
	t := ui.theme
	enabled := presenters.tools_enabled(app.gui)
	title("Tools")
	muted("Turn on the tools you use; they open from the sidebar too. Each opens in a window of its own.")

	list_id := clay.ID("tools-list")
	if clay.UI(list_id)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_3)}, backgroundColor = t.surface}) {
			column_head("On", 28)
			column_head("Tool", 0)
		}
		for info, tool in presenters.TOOLS {
			index := u32(tool)
			on := tool in enabled
			if clay.UI(clay.ID("tool-row", index))({
				layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_3), childGap = pxu(SPACE_3), childAlignment = {y = .Center}},
				border = {color = t.border, width = {top = 1}},
			}) {
				if clay.UI()({layout = {sizing = {fixed(28), fit()}}}) {
					if checkbox("tool-on", &on, index = index) {
						tools_set(tool, on)
					}
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
					label(info.name, on ? t.text : t.text_muted, font = .Semibold, wrap = .None)
					muted(info.summary)
				}
				if tool_is_open(tool) {
					severity(.Success, "Open")
				}
				if button("tool-open", tool_is_open(tool) ? "Show" : "Open", index = index) {
					tool_open(tool)
				}
			}
		}
	}
}

// The tools that are on, under the Tools entry of the sidebar: one click
// opens one.
tools_sidebar :: proc() {
	enabled := presenters.tools_enabled(app.gui)
	for info, tool in presenters.TOOLS {
		if tool not_in enabled {
			continue
		}
		id := clay.ID("sidebar-tool", u32(tool))
		focused := focusable(id)
		if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
			focus_on(id)
			tool_open(tool)
		}
		decl := list_row(id, false)
		decl.layout.padding.left = pxu(SPACE_6)
		decl.cornerRadius = clay.CornerRadiusAll(px(CORNER))
		if focused {
			decl.border = {color = ui.theme.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
		}
		if clay.UI(id)(decl) {
			label(info.name, ui.theme.text_muted, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if tool_is_open(tool) {
				glyph(.Success, SIZE_SMALL)
			}
		}
	}
}

tools_set :: proc(tool: presenters.Tool, on: bool) {
	presenters.tools_set_enabled(&app.gui, tool, on, ui.ctx.allocator)
	gui_settings_save()
	ui.again = true
}

tool_is_open :: proc(tool: presenters.Tool) -> bool {
	switch tool {
	case .Retargeter:
		return windows[.Retarget].window != nil
	case .Rigger:
		return windows[.Rigger].window != nil
	case .Arm_Retargeter:
		return windows[.Arm].window != nil
	case .Weapon_Importer:
		return windows[.Weapon].window != nil
	case .Ragdoll:
		return windows[.Ragdoll].window != nil
	case .Lod:
		return windows[.Lod].window != nil
	case .Material:
		return windows[.Material].window != nil
	case .Unity_Importer:
		return windows[.Unity].window != nil
	case .Unreal_Importer:
		return windows[.Unreal].window != nil
	case .Godot_Importer:
		return windows[.Godot].window != nil
	case .Asset_Check:
		return windows[.Asset_Check].window != nil
	case .Shader_Quality:
		return windows[.Shader].window != nil
	case .Face_Shapes:
		return windows[.Face].window != nil
	}
	return false
}

// Opens a tool's window, or brings it to the front when it is open.
tool_open :: proc(tool: presenters.Tool) {
	switch tool {
	case .Retargeter:
		retarget_open_window()
	case .Rigger:
		rigger_open_window()
	case .Arm_Retargeter:
		arm_open_window()
	case .Weapon_Importer:
		weapon_open_window()
	case .Ragdoll:
		ragdoll_open_window()
	case .Lod:
		lod_open_window()
	case .Material:
		material_open_window()
	case .Unity_Importer:
		unity_open_window()
	case .Unreal_Importer:
		unreal_open_window()
	case .Godot_Importer:
		godot_open_window()
	case .Asset_Check:
		asset_check_open_window()
	case .Shader_Quality:
		shader_open_window()
	case .Face_Shapes:
		face_open_window()
	}
	ui.again = true
}
