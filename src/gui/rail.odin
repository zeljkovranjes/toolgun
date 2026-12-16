package main

import sdl "vendor:sdl3"
import clay "../vendor/clay"

Rail_Icon :: enum { Home, Folder, Tools, Install, Doctor, Tree, Wire, Graphite, Settings, Window, Right, Down }
Rail_Draw :: struct {
	icon: Rail_Icon,
	color: clay.Color,
}

rail_icon :: proc(icon: Rail_Icon, color: clay.Color, size: f32 = 20) {
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Rail_Draw{icon, color}
	if clay.UI()({layout = {sizing = {fixed(size), fixed(size)}}, custom = {customData = draw}}) {}
}

// All strokes sit on the same 20-unit grid, including the pane chevrons.
draw_rail_icon :: proc(b: clay.BoundingBox, d: Rail_Draw) {
	@(static) paths := [Rail_Icon][][2]i8 {
		.Home = {{2,9},{10,2},{18,9},{16,9},{16,17},{12,17},{12,12},{8,12},{8,17},{4,17},{4,9},{2,9}},
		.Folder = {{2,16},{2,4},{8,4},{10,6},{18,6},{18,16},{2,16},{-1,0},{2,9},{18,9}},
		.Tools = {{3,3},{8,3},{8,8},{3,8},{3,3},{-1,0},{12,3},{17,3},{17,8},{12,8},{12,3},{-1,0},{3,12},{8,12},{8,17},{3,17},{3,12},{-1,0},{12,12},{17,12},{17,17},{12,17},{12,12}},
		.Install = {{10,2},{10,12},{-1,0},{6,8},{10,12},{14,8},{-1,0},{3,12},{3,17},{17,17},{17,12}},
		.Doctor = {{1,10},{5,10},{8,3},{12,17},{15,10},{19,10}},
		.Tree = {{3,3},{17,3},{17,17},{3,17},{3,3},{-1,0},{8,3},{8,17}},
		.Wire = {{10,1},{18,6},{18,14},{10,19},{2,14},{2,6},{10,1},{-1,0},{2,6},{10,11},{18,6},{-1,0},{10,11},{10,19}},
		.Settings = {{2,5},{6,5},{-1,0},{9,5},{18,5},{-1,0},{2,10},{12,10},{-1,0},{15,10},{18,10},{-1,0},{2,15},{5,15},{-1,0},{8,15},{18,15},{-1,0},{6,3},{9,3},{9,7},{6,7},{6,3},{-1,0},{12,8},{15,8},{15,12},{12,12},{12,8},{-1,0},{5,13},{8,13},{8,17},{5,17},{5,13}},
		.Window = {{4,4},{17,4},{17,16},{4,16},{4,4},{-1,0},{4,8},{17,8}},
		.Right = {{7,3},{14,10},{7,17}},
		.Down = {{3,7},{10,14},{17,7}},
		.Graphite = {{10,2},{10,18},{-1,0},{13,4},{13,16},{-1,0},{16,6},{16,14}},
	}
	if d.icon == .Graphite {
		ring({b.x + b.width / 2, b.y + b.height / 2}, b.width * 0.40, b.width * 0.08, to_fcolor(d.color))
	}
	path := paths[d.icon]
	weight := max(1.2, b.width * 0.08)
	for p, i in path {
		if i == 0 || p.x < 0 || path[i-1].x < 0 {
			continue
		}
		point :: proc(b: clay.BoundingBox, p: [2]i8) -> [2]f32 {
			return {b.x + f32(p.x)*b.width/20, b.y + f32(p.y)*b.height/20}
		}
		stroke(point(b, path[i-1]), point(b, p), weight, to_fcolor(d.color))
	}
}

@(private = "file")
rail_button :: proc(icon: Rail_Icon, hint: string, on: bool) -> bool {
	id := clay.ID("mode", u32(icon))
	t := ui.theme
	focus := focusable(id)
	if clay.UI(id)({
		layout = {sizing = {grow(), fixed(40)}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(id, on),
		border = action_focus(focus),
	}) {
		rail_icon(icon, on ? t.on_accent : hovered(id) ? t.text : t.text_muted)
	}
	if hovered(id) {
		tooltip(hint, .Regular)
	}
	if clicked(id) || focus && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
		focus_on(id)
		return true
	}
	return false
}

mode_rail :: proc() {
	t := ui.theme
	main := ui.kind == .Main
	if clay.UI(clay.ID("mode-rail"))({
		layout = {sizing = {fixed(RAIL_WIDTH), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = t.surface, border = {color = t.border, width = {right = 1}},
	}) {
		if rail_button(.Home, "Home", main && app.screen == .Home) {
			show_main(.Home)
		}
		if rail_button(.Folder, "Projects", main && (app.screen == .Projects || app.screen == .New_Project || app.screen == .Project)) {
			show_main(.Projects)
		}
		if rail_button(.Tools, "All tools", main && app.screen == .Tools) {
			show_main(.Tools)
		}
		if ui.work.tree || ui.work.viewport {
			if clay.UI()({layout = {sizing = {grow(), fixed(4)}}}) {}
		}
		outliner := ui.kind == .Rigger || ui.kind == .Retarget
		tree_tip := outliner ? (ui.hide_tree ? "Show outliner" : "Hide outliner") : (ui.hide_tree ? "Show left panel" : "Hide left panel")
		if ui.work.tree && rail_button(.Tree, tree_tip, !ui.hide_tree) {
			ui.hide_tree = !ui.hide_tree
		}
		if ui.work.viewport && rail_button(.Wire, "Wireframe", ui.wireframe) {
			ui.wireframe = !ui.wireframe
		}
		if ui.work.viewport && (ui.kind == .Rigger || ui.kind == .Retarget && !app.retarget.duo.on) {
			if rail_button(.Graphite, ui.graphite ? "Graphite shading · Show original materials" : "Show graphite shading", ui.graphite) {
				ui.graphite = !ui.graphite
			}
		}
		if clay.UI()({layout = {sizing = {grow(), grow()}}}) {}
		if rail_button(.Doctor, "Doctor", main && app.screen == .Doctor) {
			show_main(.Doctor)
		}
		if rail_button(.Install, "Install and branches", main && app.screen == .Install) {
			show_main(.Install)
		}
		if rail_button(.Settings, "Settings  Ctrl+,", main && app.screen == .Settings) || key_pressed(sdl.K_COMMA, CTRL) {
			show_main(.Settings)
		}
	}
}
