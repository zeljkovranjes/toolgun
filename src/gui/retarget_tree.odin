package main

import "core:fmt"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import clay "../vendor/clay"

// One outliner per file. Names and row indices live as long as the rig's job;
// the search field is reused when a new file replaces it.
Retarget_Tree :: struct {
	filter:   Field,
	nodes:    []Retarget_Node,
	order:    []int,
	visible:  []int,
	count:    int,
	selected: int,
	dirty:    bool,
}

Retarget_Node :: struct {
	name:   string,
	depth:  int,
	span:   int,
	closed: bool,
	show:   bool,
}

retarget_tree_build :: proc(rig: ^Retarget_Rig) {
	bones := rig.shown.source.skeleton.bones
	tree := &rig.tree
	field_set(&tree.filter, "")
	tree.selected, tree.dirty = -1, true
	allocator := job_allocator(rig.shown)
	tree.nodes = make([]Retarget_Node, len(bones), allocator)
	tree.order = make([]int, len(bones), allocator)
	tree.visible = make([]int, len(bones), allocator)
	// Parents precede children, but siblings need not be contiguous. Count
	// each subtree, then give it a contiguous range in depth-first order.
	for i := len(bones) - 1; i >= 0; i -= 1 {
		tree.nodes[i].span += 1
		if parent := bones[i].parent; parent >= 0 {
			tree.nodes[parent].span += tree.nodes[i].span
		}
	}
	cursor := make([]int, len(bones) + 1, context.temp_allocator)
	for bone, i in bones {
		node := &tree.nodes[i]
		node.name = strings.to_lower(bone.name, allocator)
		if bone.parent >= 0 {
			node.depth = tree.nodes[bone.parent].depth + 1
		}
		at := cursor[bone.parent + 1]
		tree.order[at] = i
		cursor[i + 1] = at + 1
		cursor[bone.parent + 1] += node.span
	}
}

// Inspection never arms the viewport's click-to-assign tool.
retarget_tree_selected :: proc() -> int {
	s := &app.retarget
	rig := &s.rigs[s.side]
	if rig.shown == nil || s.duo.on || s.selected_role >= 0 || clip_editor_shown() {
		return -1
	}
	return rig.tree.selected
}

@(private = "file")
retarget_tree_filter :: proc(tree: ^Retarget_Tree, bones: []domain.Bone, query: string) {
	tree.dirty = false
	if query != "" {
		lower := strings.to_lower(query, context.temp_allocator)
		for &node in tree.nodes {
			node.show = strings.contains(node.name, lower)
		}
		// Reveal the ancestors of every hit without losing expansion state.
		for i := len(bones) - 1; i >= 0; i -= 1 {
			if parent := bones[i].parent; parent >= 0 && tree.nodes[i].show {
				tree.nodes[parent].show = true
			}
		}
	}
	n := 0
	for k := 0; k < len(bones); {
		i := tree.order[k]
		node := &tree.nodes[i]
		if query == "" || node.show {
			tree.visible[n] = i
			n += 1
		}
		k += query == "" && node.closed ? node.span : 1
	}
	tree.count = n
}

retarget_tree_select :: proc(tree: ^Retarget_Tree, index: int) {
	s := &app.retarget
	s.selected_role, s.picker_role, s.preset_menu = -1, -1, false
	tree.selected = index
}

// Keep a keyboard-selected row on screen, including in the role picker.
retarget_reveal_row :: proc(list: clay.ElementId, index: int, stride: f32 = 24) {
	if scroll := clay.GetScrollContainerData(list); scroll.found {
		top := px(f32(index) * stride)
		height := scroll.scrollContainerDimensions.height
		scroll.scrollPosition.y = min(0, clamp(scroll.scrollPosition.y, -top, max(-top, height - top - px(stride))))
	}
}

retarget_tree :: proc() {
	s := &app.retarget
	t := ui.theme
	if row(SPACE_1) {
		side_switch("retarget-tree-side")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("retarget-tree-open", "Open…", size = SIZE_SMALL) {
			dialog_open_file(s.side == .Source ? .Retarget_Source : .Retarget_Target)
		}
	}
	rig := &s.rigs[s.side]
	tree := &rig.tree
	source := rig_source(rig)
	if source == nil {
		if rig.loading == nil {
			muted(s.side == .Source ? "No source rig" : "No target rig", SIZE_SMALL)
		}
		return
	}
	bones := source.skeleton.bones
	list := clay.ID("retarget-tree", u32(s.side))
	if field("retarget-tree-filter", &tree.filter, "Search bones") {
		tree.dirty = true
		retarget_reveal_row(list, 0)
	}
	query := strings.trim_space(field_text(&tree.filter))
	if row() {
		section_label("Hierarchy")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if query == "" {
			if link("retarget-tree-fold", "Fold", size = SIZE_SMALL) {
				for &node in tree.nodes {
					node.closed = node.span > 1
				}
				tree.dirty = true
			}
			if link("retarget-tree-expand", "All", size = SIZE_SMALL) {
				for &node in tree.nodes {
					node.closed = false
				}
				tree.dirty = true
			}
		} else if link("retarget-tree-clear", "Clear", size = SIZE_SMALL) {
			field_set(&tree.filter, "")
			query = ""
			tree.dirty = true
		}
	}
	if tree.dirty {
		retarget_tree_filter(tree, bones, query)
	}
	visible := tree.visible[:tree.count]
	at := -1
	if ui.focus == list.id && tree.selected >= 0 {
		for index, k in visible {
			if index == tree.selected {
				at = k
				break
			}
		}
	}
	focused, moved := list_keys(list, &at, len(visible))
	if moved {
		retarget_tree_select(tree, tree.visible[at])
		retarget_reveal_row(list, at)
	}
	if focused && at >= 0 {
		i := tree.visible[at]
		node := &tree.nodes[i]
		switch {
		case key_pressed(sdl.K_LEFT):
			if query == "" && node.span > 1 && !node.closed {
				node.closed, tree.dirty = true, true
			} else if parent := bones[i].parent; parent >= 0 {
				retarget_tree_select(tree, parent)
				for index, k in tree.visible[:at] {
					if index == parent {
						retarget_reveal_row(list, k)
						break
					}
				}
			}
		case key_pressed(sdl.K_RIGHT):
			if query == "" && node.closed {
				node.closed, tree.dirty = false, true
			} else if at + 1 < len(visible) && bones[tree.visible[at + 1]].parent == i {
				retarget_tree_select(tree, tree.visible[at + 1])
				retarget_reveal_row(list, at + 1)
			}
		case key_pressed(sdl.K_ESCAPE):
			retarget_tree_select(tree, -1)
		case key_pressed(sdl.K_C, CTRL):
			copy_text(bones[i].name)
		}
	}
	edge := clay.BorderElementConfig{}
	if focused {
		edge = {color = t.focus, width = clay.BorderOutside(1)}
	}
	// The outer dock clips the hierarchy too. Clay can report hits on rows
	// behind the inspector, including while a scroll container is settling.
	in_tree := hovered(clay.ID("retarget-outliner")) && hovered(list)
	if clay.UI(list)({
		layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
		border = edge,
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if len(visible) == 0 {
			muted("No matching bones", SIZE_SMALL)
		}
		// Only materialize rows in the viewport and one row on either side.
		first, height := 0, ui.height
		if data := clay.GetScrollContainerData(list); data.found && data.scrollContainerDimensions.height > 0 {
			height = data.scrollContainerDimensions.height
			first = clamp(int(-data.scrollPosition.y / px(24)) - 1, 0, max(0, len(visible) - int(height / px(24)) - 2))
		}
		last := min(len(visible), first + int(height / px(24)) + 4)
		if first > 0 {
			if clay.UI()({layout = {sizing = {grow(), fixed(f32(first) * 24)}}}) {}
		}
		for i in tree.visible[first:last] {
			retarget_tree_row(rig, bones[i].name, i, list, query != "", in_tree)
		}
		if last < len(visible) {
			if clay.UI()({layout = {sizing = {grow(), fixed(f32(len(visible) - last) * 24)}}}) {}
		}
	}
	if i := retarget_tree_selected(); i >= 0 {
		divider()
		path_line("retarget-tree-name", bones[i].name, t.text)
		if row(SPACE_1) {
			role := rig.role_of[i]
			label(role < 0 ? "Unmapped" : presenters.role_label(domain.Role(role)), t.text_muted, SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if s.side == .Target && !adjusting_bones() && link("retarget-adjust-selected", "Adjust", size = SIZE_SMALL) {
				adjust_open(i)
			}
			if link("retarget-tree-deselect", "Deselect", size = SIZE_SMALL) {
				retarget_tree_select(tree, -1)
			}
		}
	}
}

@(private = "file")
retarget_tree_row :: proc(rig: ^Retarget_Rig, name: string, i: int, list: clay.ElementId, filtered, in_tree: bool) {
	t := ui.theme
	tree := &rig.tree
	node := &tree.nodes[i]
	id := clay.ID("retarget-tree-row", u32(i))
	arrow := clay.ID("retarget-tree-arrow", u32(i))
	if in_tree && clicked(id) {
		focus_on(list)
		if node.span > 1 && !filtered && (hovered(arrow) || ui.double) {
			node.closed, tree.dirty = !node.closed, true
		} else {
			retarget_tree_select(tree, i)
		}
	}
	selected := i == retarget_tree_selected()
	decl := list_row(id, selected)
	decl.layout.sizing.height = fixed(24)
	decl.layout.childGap = pxu(SPACE_1)
	indent := f32(min(node.depth, 8)) * 8
	decl.layout.padding = {left = pxu(indent), right = pxu(SPACE_1)}
	if selected {
		decl.border = {color = t.accent, width = {left = 1}}
	}
	if clay.UI(id)(decl) {
		if clay.UI(arrow)({layout = {sizing = {fixed(16), grow()}, childAlignment = {x = .Center, y = .Center}}}) {
			if node.span > 1 && !filtered {
				if node.closed {
					label("+", t.text_muted, SIZE_BODY, .Regular, .None)
				} else {
					chevron()
				}
			}
		}
		role := rig.role_of[i]
		if role >= 0 {
			swatch(t.bones[presenters.role_group(domain.Role(role))], 4)
		} else {
			if clay.UI()({layout = {sizing = {fixed(4), fixed(4)}}}) {}
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			font: Font = selected ? .Semibold : .Regular
			width := work_dock_width() - indent - 56
			label(elide(name, font, pxu(SIZE_SMALL), px(width), from_start = true), selected || role >= 0 ? t.text : t.text_muted, SIZE_SMALL, font, .None)
		}
		if in_tree && hovered(id) {
			tooltip(role >= 0 ? fmt.tprintf("%s · %s", name, presenters.role_label(domain.Role(role))) : name, .Regular)
		}
	}
}
