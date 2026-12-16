package main

import "core:strings"
import sdl "vendor:sdl3"

import "../presenters"
import clay "../vendor/clay"

@(private = "file")
tool_search: Field

tools_screen :: proc() {
	t := ui.theme
	enabled := presenters.tools_enabled(app.gui)
	if row() {
		title("Tools")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		field("find-tool", &tool_search, "Search tools", width = 208)
	}
	query := strings.to_lower(strings.trim_space(field_text(&tool_search)), context.temp_allocator)
	found := false

	list_id := clay.ID("tools-list")
	if clay.UI(list_id)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false)}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_3)}, backgroundColor = t.surface}) {
			column_head("Pin", 28)
			column_head("Tool", 0)
		}
		for info, tool in presenters.TOOLS {
			if query != "" && !strings.contains(strings.to_lower(info.name, context.temp_allocator), query) && !strings.contains(strings.to_lower(info.summary, context.temp_allocator), query) {
				continue
			}
			found = true
			index := u32(tool)
			on := tool in enabled
			if clay.UI(clay.ID("tool-row", index))({
				layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_3), childAlignment = {y = .Center}},
				border = {color = t.divider, width = {top = 1}},
			}) {
				if clay.UI()({layout = {sizing = {fixed(28), fit()}}}) {
					if checkbox("tool-on", &on, index = index) {
						tools_set(tool, on)
					}
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
					if clay.UI()({layout = {sizing = {fixed(144), fit()}}}) {
						label(info.name, t.text, font = .Semibold)
					}
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						muted(info.summary, SIZE_SMALL)
					}
				}
				if button("tool-open", tool_is_open(tool) ? "Show" : "Open", index = index) {
					tool_open(tool)
				}
			}
		}
	}
	if !found {
		muted("No matching tools.")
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
		decl.layout.padding.left = pxu(SPACE_2)
		decl.border = action_focus(focused)
		if clay.UI(id)(decl) {
			label(info.name, tool_is_open(tool) ? ui.theme.text : ui.theme.text_muted, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if tool_is_open(tool) {
				rail_icon(.Window, ui.theme.accent_text, 14)
			}
		}
	}
}

tools_set :: proc(tool: presenters.Tool, on: bool) {
	presenters.tools_set_enabled(&app.gui, tool, on, ui.ctx.allocator)
	gui_settings_save()
	ui.again = true
}

TOOL_WINDOW := [presenters.Tool]Window {
	.Retargeter = .Retarget,
	.Rigger = .Rigger,
	.Arm_Retargeter = .Arm,
	.Weapon_Importer = .Weapon,
	.Ragdoll = .Ragdoll,
	.Lod = .Lod,
	.Material = .Material,
	.Unity_Importer = .Unity,
	.Unreal_Importer = .Unreal,
	.Godot_Importer = .Godot,
	.Asset_Check = .Asset_Check,
	.Shader_Quality = .Shader,
	.Face_Shapes = .Face,
}

tool_is_open :: proc(tool: presenters.Tool) -> bool {
	return windows[TOOL_WINDOW[tool]].window != nil
}

window_tool :: proc(kind: Window) -> presenters.Tool {
	for window, tool in TOOL_WINDOW {
		if window == kind {
			return tool
		}
	}
	unreachable()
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
