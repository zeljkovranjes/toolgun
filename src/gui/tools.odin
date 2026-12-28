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
		for group, category in presenters.TOOL_CATEGORIES {
			headed := false
			for info, tool in presenters.TOOLS {
				if info.category != category || !tool_matches(info, group.name, query) {
					continue
				}
				found = true
				if !headed {
					headed = true
					if clay.UI(clay.ID("tool-category", u32(category)))({
						layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2)},
						border = {color = t.divider, width = {top = 1}},
					}) {
						section_label(group.name)
					}
				}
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
							if blocked := tool_blocked(tool); blocked != "" {
								label(blocked, t.text, SIZE_SMALL)
							}
						}
					}
					if button("tool-open", tool_is_open(tool) ? "Show" : "Open", enabled = tool_blocked(tool) == "", index = index) {
						tool_open(tool)
					}
				}
			}
		}
	}
	if !found {
		muted("No matching tools.")
	}
}

// Whether a search finds a tool: by its name, summary or category.
@(private = "file")
tool_matches :: proc(info: presenters.Tool_Info, category, query: string) -> bool {
	if query == "" {
		return true
	}
	for text in ([?]string{info.name, info.summary, category}) {
		if strings.contains(strings.to_lower(text, context.temp_allocator), query) {
			return true
		}
	}
	return false
}

// A category's header in the sidebar, which collapses or shows its tools.
// Returns whether they show.
@(private = "file")
tools_sidebar_header :: proc(category: presenters.Tool_Category, open, first: bool) -> bool {
	t := ui.theme
	open := open
	id := clay.ID("sidebar-category", u32(category))
	focused := focusable(id)
	if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		focus_on(id)
		presenters.tools_set_collapsed(&app.gui, category, open, ui.ctx.allocator)
		gui_settings_save()
		open = !open
		ui.again = true
	}
	// As much room above as below. The first is under the sidebar's own line.
	if clay.UI()({
		layout = {sizing = {grow(), fit()}, padding = pad(0, SPACE_1)},
		border = {color = t.divider, width = {top = first ? 0 : 1}},
	}) {
		decl := list_row(id, false)
		decl.border = action_focus(focused)
		if clay.UI(id)(decl) {
			section_label(presenters.TOOL_CATEGORIES[category].name)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			rail_icon(open ? .Down : .Right, t.text_muted, 12)
		}
	}
	return open
}

// The tools that are on, by category, under the Tools entry of the sidebar:
// one click opens one.
tools_sidebar :: proc() {
	enabled := presenters.tools_enabled(app.gui)
	collapsed := presenters.tools_collapsed(app.gui)
	first := true
	for _, category in presenters.TOOL_CATEGORIES {
		headed := false
		for info, tool in presenters.TOOLS {
			if info.category != category || tool not_in enabled {
				continue
			}
			if !headed {
				headed = true
				open := tools_sidebar_header(category, category not_in collapsed, first)
				first = false
				if !open {
					break
				}
			}
			id := clay.ID("sidebar-tool", u32(tool))
			focused := focusable(id)
			blocked := tool_blocked(tool)
			if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
				focus_on(id)
				if blocked == "" {
					tool_open(tool)
				}
			}
			if blocked != "" && hovered(id) {
				tooltip(blocked, .Regular)
			}
			decl := list_row(id, false)
			decl.layout.padding.left = pxu(SPACE_2)
			decl.border = action_focus(focused)
			if clay.UI(id)(decl) {
				label(info.name, blocked != "" ? ui.theme.disabled : tool_is_open(tool) ? ui.theme.text : ui.theme.text_muted, wrap = .None)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if tool_is_open(tool) {
					rail_icon(.Window, ui.theme.accent_text, 14)
				}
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
	.Motion = .Motion,
	.Retargeter = .Retarget,
	.Rigger = .Rigger,
	.Arm_Retargeter = .Arm,
	.Weapon_Importer = .Weapon,
	.Hold_Item = .Hold,
	.Send_Movie = .Send,
	.Ragdoll = .Ragdoll,
	.Sway = .Sway,
	.Lod = .Lod,
	.Breakable = .Breakable,
	.Converter = .Converter,
	.Material = .Material,
	.Unity_Importer = .Unity,
	.Unreal_Importer = .Unreal,
	.Godot_Importer = .Godot,
	.Asset_Check = .Asset_Check,
	.Shader_Quality = .Shader,
	.Face_Shapes = .Face,
	.Publish = .Publish,
}

tool_is_open :: proc(tool: presenters.Tool) -> bool {
	return windows[TOOL_WINDOW[tool]].window != nil
}

// Why a tool cannot be opened now, or "". One already open stays reachable.
tool_blocked :: proc(tool: presenters.Tool) -> string {
	if tool == .Motion && !tool_is_open(tool) {
		return presenters.MOTIONBRICKS ? motion_blocked() : presenters.MOTIONBRICKS_DISABLED
	}
	return ""
}

// Opens a tool's window, or brings it to the front when it is open.
tool_open :: proc(tool: presenters.Tool) {
	if tool == .Motion && !presenters.MOTIONBRICKS {
		return
	}
	switch tool {
	case .Motion:
		motion_open_window()
	case .Retargeter:
		retarget_open_window()
	case .Rigger:
		rigger_open_window()
	case .Arm_Retargeter:
		arm_open_window()
	case .Weapon_Importer:
		weapon_open_window()
	case .Hold_Item:
		hold_open_window()
	case .Send_Movie:
		send_open_window()
	case .Ragdoll:
		ragdoll_open_window()
	case .Sway:
		sway_open_window()
	case .Lod:
		lod_open_window()
	case .Breakable:
		breakable_open_window()
	case .Converter:
		converter_open_window()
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
	case .Publish:
		publish_open_window()
	}
	ui.again = true
}
