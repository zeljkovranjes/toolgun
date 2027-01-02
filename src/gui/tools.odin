package main

import "core:strings"
import sdl "vendor:sdl3"

import "../presenters"
import "../usecases"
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
	query := field_text(&tool_search)
	any_found := false

	list_id := clay.ID("tools-list")
	if clay.UI(list_id)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false)}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_3)}, backgroundColor = t.surface}) {
			column_head("Pin", 28)
			column_head("Tool", 0)
		}
		for group, category in presenters.TOOL_CATEGORIES {
			headed := false
			for info, tool in presenters.TOOLS {
				if info.category != category || !presenters.tool_listed(tool) {
					continue
				}
				found, part := presenters.tool_found(tool, query)
				if !found {
					continue
				}
				any_found = true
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
						tool_open_link({tool, part})
					}
				}
			}
		}
	}
	if !any_found {
		muted("No matching tools.")
	}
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
			if info.category != category || tool not_in enabled || !presenters.tool_listed(tool) {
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
					tool_open_link({tool = tool})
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

TOOL_WINDOW := [presenters.Tool_Part]Window {
	.Motion = .Motion,
	.Retargeter = .Retarget,
	.Rigger = .Rigger,
	.Arm_Retargeter = .Arm,
	.Anim_Check = .Anim_Check,
	.Weapon_Importer = .Weapon,
	.Hold_Item = .Hold,
	.Send_Movie = .Send,
	.Ragdoll = .Ragdoll,
	.Sway = .Sway,
	.Lod = .Lod,
	.Gibs = .Gibs,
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

// The part of a tool that is on screen.
@(private = "file")
tool_part_open :: proc(tool: presenters.Tool) -> Maybe(presenters.Tool_Part) {
	for kind, part in TOOL_WINDOW {
		if presenters.TOOL_PARTS[part].tool == tool && window_shown(&windows[kind]) {
			return part
		}
	}
	return nil
}

tool_is_open :: proc(tool: presenters.Tool) -> bool {
	return tool_part_open(tool) != nil
}

@(private = "file")
window_part :: proc(kind: Window) -> Maybe(presenters.Tool_Part) {
	for k, part in TOOL_WINDOW {
		if k == kind {
			return part
		}
	}
	return nil
}

// The part of kind's tool that is on screen in its place, or nil.
tool_window_beside :: proc(kind: Window) -> ^Ui {
	if part, is_tool := window_part(kind).?; is_tool {
		if other, open := tool_part_open(presenters.TOOL_PARTS[part].tool).?; open && other != part {
			return &windows[TOOL_WINDOW[other]]
		}
	}
	return nil
}

// Opens the part a link names, else the one that is open or was chosen last.
tool_open_link :: proc(link: presenters.Tool_Link) {
	part, named := link.part.?
	if !named {
		part = tool_part_open(link.tool).? or_else presenters.tool_part(app.gui, link.tool)
	}
	tool_open(part)
}

// The choice between the parts of the tool in this window, at the left of its
// top row. The part left keeps its work.
tool_parts_switch :: proc() {
	shown, is_tool := window_part(ui.kind).?
	if !is_tool {
		return
	}
	parts := make([dynamic]presenters.Tool_Part, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	at := 0
	for info, part in presenters.TOOL_PARTS {
		if info.tool != presenters.TOOL_PARTS[shown].tool {
			continue
		}
		if part == shown {
			at = len(parts)
		}
		append(&parts, part)
		append(&names, info.choice)
	}
	if len(parts) < 2 {
		return
	}
	// The row's first controls stand off the edge, as its path does.
	if clay.UI()({layout = {sizing = {fixed(SPACE_1), fit()}}}) {}
	if segmented("tool-part", names[:], &at) {
		presenters.tool_set_part(&app.gui, parts[at], windows[.Main].ctx.allocator)
		gui_settings_save()
		tool_open(parts[at])
		// The keys go on in the choice, where they were.
		windows[TOOL_WINDOW[parts[at]]].focus = clay.ID("tool-part", u32(at)).id
	}
	// Not for the one shown: the pointer rests on it after a click.
	for part, i in parts {
		if i != at && hovered(clay.ID("tool-part", u32(i))) {
			tooltip(presenters.TOOL_PARTS[part].summary, .Regular)
		}
	}
}

// Gives a window files as if they were dropped on it.
tool_drops_give :: proc(w: ^Ui, paths: []string) {
	clear(&w.drops)
	for path in paths {
		append(&w.drops, strings.clone(path, w.ctx.allocator))
	}
	w.dropped = w.drops[len(w.drops) - 1]
	w.again = true
}

// Before a part's frame takes what was dropped on it: when it is for another
// part of the tool, that one is shown and gets it.
tool_drops_pass :: proc() {
	shown, is_tool := window_part(ui.kind).?
	if !is_tool || ui.dragging || len(ui.drops) == 0 {
		return
	}
	part := tool_drop_part(shown, ui.drops[:])
	if part == shown {
		return
	}
	from := ui
	tool_open(part)
	tool_drops_give(&windows[TOOL_WINDOW[part]], from.drops[:])
	clear(&from.drops)
	from.dropped = ""
}

// The part that reads what was dropped. What tells nothing stays where it is.
@(private = "file")
tool_drop_part :: proc(shown: presenters.Tool_Part, paths: []string) -> presenters.Tool_Part {
	#partial switch presenters.TOOL_PARTS[shown].tool {
	case .Import:
		if engine, known := usecases.import_engine(app.services, paths[0]); known {
			switch engine {
			case .Unity:
				return .Unity_Importer
			case .Unreal:
				return .Unreal_Importer
			case .Godot:
				return .Godot_Importer
			}
		}
	case .Convert:
		if usecases.convert_is_material(app.services, paths) {
			return .Material
		}
		// A list of sources that is begun goes on taking the materials of models.
		if usecases.convert_reads(paths[0]) && len(app.material.sources) == 0 {
			return .Converter
		}
	case .Project_Check:
		return usecases.shader_quality_reads(paths[0]) ? .Shader_Quality : .Asset_Check
	}
	return shown
}

// Why a tool cannot be opened now, or "". One already open stays reachable.
tool_blocked :: proc(tool: presenters.Tool) -> string {
	if presenters.MOTIONBRICKS && tool == .Motion && !tool_is_open(tool) {
		return motion_blocked()
	}
	return ""
}

// Opens a part of a tool in the tool's window, or brings it to the front when
// it is open.
tool_open :: proc(part: presenters.Tool_Part) {
	if part == .Motion && !presenters.MOTIONBRICKS {
		return
	}
	switch part {
	case .Motion:
		motion_open_window()
	case .Retargeter:
		retarget_open_window()
	case .Rigger:
		rigger_open_window()
	case .Arm_Retargeter:
		arm_open_window()
	case .Anim_Check:
		anim_check_open_window()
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
	case .Gibs:
		gibs_open_window()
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
