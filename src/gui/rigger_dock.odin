package main

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import clay "../vendor/clay"

Rigger_Dock :: struct {
	width:       f32,
	properties:  bool,
	picker:      bool,
	menu:        bool,
	search:      Field,
	focus_search: bool,
	invalid_line: bool,
	issue:       int,
	last_focus:  u32,
	point_scrub: u32,
	points:      Rigger_Tree,
	bones:       Rigger_Tree,
	// Keep the user's exact Euler representation through a scrub, even
	// across a pole. A drag in the preview supplies a new quaternion.
	joint:       string,
	rotation:    quaternion128,
	angles:      [3]f32,
	// The two arm presets depend only on the rig and pose, not the camera.
	preset_rig:  ^domain.Rig_Generated,
	preset_pose: presenters.Rig_Preview_Pose,
	preset:      [domain.Rig_Side]quaternion128,
}

// Node zero is the invisible root. A bone or point at index i occupies i+1;
// the landmark tree adds a branch per body region after the actual points.
Rigger_Tree :: struct {
	rig:      ^domain.Rig_Generated,
	anatomy:  ^domain.Rig_Anatomy,
	creature: domain.Creature_Kind,
	bones_ptr: rawptr,
	hands:    bool,
	nodes:    []Rigger_Node,
	rows:     []int,
	selected: string,
	cursor:   int,
	reveal:   bool,
}

Rigger_Node :: struct {
	role, text, search: string,
	group:              presenters.Role_Group,
	parent, first, next: int,
	depth:              int,
	closed, matched:    bool,
}

// Reveal keyboard focus in the inspector without moving the outliner.
rigger_reveal :: proc(container, item: clay.ElementId) {
	scroll := clay.GetScrollContainerData(container)
	box := clay.GetElementData(container)
	child := clay.GetElementData(item)
	if !scroll.found || !box.found || !child.found {
		return
	}
	y := child.boundingBox.y - box.boundingBox.y
	bottom := y + child.boundingBox.height - box.boundingBox.height
	if y < 0 || bottom > 0 {
		scroll.scrollPosition.y -= y < 0 ? y : min(y, bottom)
		ui.again = true
	}
}

rigger_select_point :: proc(role: string) {
	s := &app.rigger
	s.selected_point = role
	s.selected_bone = ""
	hand := s.wizard != nil && s.wizard.creature == .None && presenters.rig_role_is_hand_point(role)
	s.open = hand ? .Hands : .Body
}

rigger_show_bones :: proc() -> bool {
	s := &app.rigger
	return s.wizard != nil && s.wizard.rig != nil && s.open != .Body && s.open != .Hands
}

rigger_tree_title :: proc() -> string {
	return rigger_show_bones() ? "Bones" : "Landmarks"
}

// Build sibling links once for each result accepted from the wizard. The
// order of the reference skeleton is not necessarily a depth-first walk.
@(private = "file")
rigger_tree_prepare :: proc(tree: ^Rigger_Tree, rig: ^domain.Rig_Generated) {
	s := &app.rigger
	a := s.wizard.anatomy
	creature := s.wizard.creature
	creature_bones := s.wizard.creature_bones
	bones_ptr := rig == nil && creature != .None ? rawptr(raw_data(creature_bones)) : nil
	// Landmarks have no extra bones: their last group is not listed.
	count: int
	switch {
	case rig != nil:
		count = len(rig.bones)
	case creature != .None:
		count = len(creature_bones)
	case:
		count = len(a.points) + len(presenters.Role_Group) - 1
	}
	hands := s.wizard.step != .Centerline && s.wizard.step != .Body
	if tree.rig == rig && tree.anatomy == a && tree.creature == creature && tree.bones_ptr == bones_ptr && tree.hands == hands && len(tree.nodes) == count + 1 {
		return
	}
	context.allocator = virtual.arena_allocator(s.arena)
	tree^ = {rig = rig, anatomy = a, creature = creature, bones_ptr = bones_ptr, hands = hands, nodes = make([]Rigger_Node, count + 1), rows = make([]int, count), reveal = true}
	nodes := tree.nodes
	if rig == nil && creature == .None {
		for text, group in presenters.ROLE_GROUP_NAMES {
			if group != .Extra {
				nodes[len(a.points) + 1 + int(group)] = {text = text, group = group}
			}
		}
	}
	for i := count; i > 0; i -= 1 {
		n := &nodes[i]
		name := ""
		if rig != nil {
			b := rig.bones[i - 1]
			n.role, n.parent, name = b.role, b.parent + 1, b.name
		} else if creature != .None {
			b := creature_bones[i - 1]
			n.role, n.parent, name = b.name, b.parent + 1, b.name
		} else if i <= len(a.points) {
			p := a.points[i - 1]
			if p.role == "Root" || !hands && presenters.rig_role_is_hand_point(p.role) {
				continue
			}
			n.role = p.role
			n.parent = len(a.points) + 1 + int(presenters.rig_role_group(p.role))
		}
		if n.role != "" {
			n.group = presenters.rig_role_group(n.role)
			n.text = strings.clone(presenters.rig_role_label(n.role))
			n.search = strings.to_lower(fmt.tprintf("%s %s %s %s", n.text, n.role, name, presenters.ROLE_GROUP_NAMES[n.group]))
		}
		n.next = nodes[n.parent].first
		nodes[n.parent].first = i
	}
}

// A search opens just the paths to the matches, leaving the user's folded
// branches untouched. A joint picked on the model opens its ancestors.
@(private = "file")
rigger_tree_rows :: proc(tree: ^Rigger_Tree, selected, query: string) -> (rows: []int, at, first_match: int) {
	nodes := tree.nodes
	if selected != tree.selected {
		tree.selected, tree.cursor, tree.reveal = selected, 0, true
		if selected != "" {
			for n, i in nodes {
				if n.role == selected {
					tree.cursor = i
					for j := n.parent; j != 0; j = nodes[j].parent {
						nodes[j].closed = false
					}
					break
				}
			}
		}
	}
	if query != "" {
		for &n in nodes {
			n.matched = false
		}
		for n, i in nodes {
			if n.role != "" && strings.contains(n.search, query) {
				for j := i; j != 0 && !nodes[j].matched; j = nodes[j].parent {
					nodes[j].matched = true
				}
			}
		}
	}
	count := 0
	at, first_match = -1, -1
	for i := nodes[0].first; i != 0; {
		n := &nodes[i]
		if (query == "" || n.matched) && (n.role != "" || n.first != 0) {
			n.depth = n.parent == 0 ? 0 : nodes[n.parent].depth + 1
			if tree.cursor == i {
				at = count
			}
			if first_match < 0 && n.role != "" && (query == "" || strings.contains(n.search, query)) {
				first_match = count
			}
			tree.rows[count] = i
			count += 1
			if n.first != 0 && (!n.closed || query != "") {
				i = n.first
				continue
			}
		}
		for i != 0 && nodes[i].next == 0 {
			i = nodes[i].parent
		}
		i = nodes[i].next
	}
	return tree.rows[:count], at, first_match
}

@(private = "file")
rigger_tree_select :: proc(tree: ^Rigger_Tree, i: int, accept: bool) {
	s := &app.rigger
	tree.cursor, tree.reveal = i, true
	n := &tree.nodes[i]
	if n.role == "" {
		return
	}
	if tree.rig != nil {
		s.selected_bone = n.role
		s.open = .Test
	} else {
		rigger_select_point(n.role)
	}
	if s.look_role != "" {
		s.look_role, s.view.pan = n.role, {}
	}
	if accept && s.dock.picker {
		s.dock.picker = false
		focus_on(clay.ID("rigger-canvas"))
	}
	ui.again = true
}

// A short window can use the whole dock to pick a joint. Both layouts
// keep the same query, folded branches, selection and scroll containers.
rigger_tree :: proc(picker: bool) {
	s := &app.rigger
	t := ui.theme
	width := s.dock.width
	tree_height := picker ? grow() : clay.SizingPercent(0.36)
	if s.wizard == nil {
		tree_height = fixed(84)
	}
	if clay.UI(clay.ID("rigger-tree"))({
		layout = {sizing = {grow(), tree_height}, layoutDirection = .TopToBottom},
		backgroundColor = t.faint,
	}) {
		if s.wizard == nil {
			if clay.UI()({layout = {sizing = {grow(), fixed(32)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}}, backgroundColor = t.header}) {
				heading("Landmarks")
			}
			if clay.UI()({layout = {sizing = {grow(), grow()}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}}}) {
				muted(s.loading != nil ? "Detecting landmarks…" : "No character loaded", SIZE_SMALL)
			}
			return
		}
		tree, selected := &s.dock.points, s.selected_point
		rig: ^domain.Rig_Generated
		if rigger_show_bones() {
			tree, selected = &s.dock.bones, s.selected_bone
			rig = s.wizard.rig
		}
		rigger_tree_prepare(tree, rig)
		list := clay.ID("rigger-tree-list", rig == nil ? 0 : 1)
		search := &s.dock.search
		if selected != tree.selected && field_text(search) != "" && ui.focus != list.id && ui.focus != clay.ID("rigger-search").id {
			field_set(search, "")
		}
		if s.dock.focus_search {
			s.dock.focus_search = false
			focus_on(clay.ID("rigger-search"))
		}
		if clay.UI()({
			layout = {sizing = {grow(), fixed(32)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
			backgroundColor = t.header, border = {color = t.divider, width = {bottom = 1}},
		}) {
			if clay.UI()({layout = {sizing = {fixed(84), fit()}}}) {
				heading(rigger_tree_title())
			}
			room := width - 84 - 3 * SPACE_2
			clearable := field_text(search) != ""
			if clearable {
				room -= 40
			}
			if picker {
				room -= 64
			}
			if field("rigger-search", search, "Search", width = room) {
				tree.reveal = field_text(search) == ""
				if scroll := clay.GetScrollContainerData(list); scroll.found {
					scroll.scrollPosition.y = 0
				}
			}
			if clearable && link("rigger-clear-search", "Clear", size = SIZE_SMALL) {
				field_set(search, "")
				focus_on(clay.ID("rigger-search"))
				tree.reveal = true
			}
			if picker && link("rigger-back", "Inspector", size = SIZE_SMALL) {
				s.dock.picker = false
			}
		}
		query := strings.to_lower(strings.trim_space(field_text(search)), context.temp_allocator)
		rows, at, first := rigger_tree_rows(tree, selected, query)
		if first >= 0 && ui.focus == clay.ID("rigger-search").id {
			accept := key_pressed(sdl.K_RETURN)
			if accept || key_pressed(sdl.K_DOWN) {
				focus_on(list)
				at = first
				rigger_tree_select(tree, rows[at], accept)
			}
		}
		focused, moved := list_keys(list, &at, len(rows))
		if focused && len(rows) > 0 {
			if at < 0 {
				at, moved = max(first, 0), true
			}
			i := rows[at]
			n := &tree.nodes[i]
			switch {
			case moved:
				rigger_tree_select(tree, i, false)
			case query == "" && key_pressed(sdl.K_LEFT):
				if n.first != 0 && !n.closed {
					n.closed = true
				} else if n.parent != 0 {
					rigger_tree_select(tree, n.parent, false)
				}
			case query == "" && n.first != 0 && key_pressed(sdl.K_RIGHT):
				if n.closed {
					n.closed = false
				} else {
					rigger_tree_select(tree, n.first, false)
				}
			case key_pressed(sdl.K_RETURN), key_pressed(sdl.K_SPACE):
				if n.role == "" && query == "" {
					n.closed = !n.closed
				} else {
					rigger_tree_select(tree, i, true)
				}
			}
		}
		// The fixed row height lets us reveal off-screen selections and skip
		// constructing Clay elements for the rest of a reference skeleton.
		begin, end := 0, len(rows)
		if scroll := clay.GetScrollContainerData(list); scroll.found && scroll.scrollContainerDimensions.height > 0 {
			height := scroll.scrollContainerDimensions.height
			h := px(ROW_HEIGHT)
			offset := scroll.scrollPosition.y
			if tree.reveal && at >= 0 {
				y := f32(at) * h
				offset = clamp(offset, -y, min(0, max(height - h, 0) - y))
				tree.reveal = false
			}
			scroll.scrollPosition.y = clamp(offset, min(0, height - f32(end) * h), 0)
			begin = clamp(int(-scroll.scrollPosition.y / h) - 1, 0, end)
			end = min(end, begin + int(height / h) + 4)
		}
		if clay.UI(list)({
			layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			if len(rows) == 0 {
				if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2)}}) {
					muted(rig != nil ? "No matching bones" : "No matching landmarks", SIZE_SMALL)
				}
			}
			if begin > 0 {
				if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(begin) * px(ROW_HEIGHT))}}}) {}
			}
			for i, offset in rows[begin:end] {
				rigger_tree_row(tree, i, list, width, focused, query != "", (begin + offset) % 2 == 0)
			}
			if end < len(rows) {
				if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(len(rows) - end) * px(ROW_HEIGHT))}}}) {}
			}
		}
	}
}

@(private = "file")
rigger_tree_row :: proc(tree: ^Rigger_Tree, i: int, list: clay.ElementId, width: f32, focused, filtering, stripe: bool) {
	t := ui.theme
	n := &tree.nodes[i]
	id := clay.ID("rigger-tree-row", u32(i))
	arrow := clay.ID("rigger-tree-arrow", u32(i))
	branch := n.first != 0 && !filtering
	if clicked(id) {
		focus_on(list)
		if branch && (n.role == "" || hovered(arrow)) {
			n.closed = !n.closed
			tree.cursor = i
		} else {
			rigger_tree_select(tree, i, true)
		}
	}
	on := n.role != "" && n.role == tree.selected
	indent := f32(min(n.depth, 12)) * SPACE_2 + SPACE_1
	decl := list_row(id, on)
	if stripe && !on && !hovered(id) {
		decl.backgroundColor = t.background
	}
	decl.layout.sizing.height = fixed(ROW_HEIGHT)
	decl.layout.childGap = pxu(SPACE_1)
	decl.layout.padding = {left = pxu(indent), right = pxu(SPACE_2)}
	if focused && tree.cursor == i {
		decl.border = {color = t.focus, width = clay.BorderOutside(1)}
	}
	if clay.UI(id)(decl) {
		if clay.UI(arrow)({layout = {sizing = {fixed(16), grow()}, childAlignment = {x = .Center, y = .Center}}}) {
			if branch {
				rail_icon(n.closed ? .Right : .Down, t.text_muted, 12)
			}
		}
		if n.role == "" {
			label(n.text, t.text_muted, SIZE_SMALL, .Semibold, .None)
			return
		}
		swatch(on ? t.active : t.bones[n.group], 6)
		room := width - indent - 16 - 6 - SPACE_2 - 2 * SPACE_1
		status := presenters.Rig_Point_Status.Detected
		if tree.rig == nil {
			if p, ok := domain.rig_anatomy_find(tree.anatomy, n.role); ok {
				status = presenters.rig_point_status(p)
			}
			if status != .Detected {
				room -= SIZE_SMALL + SPACE_1
			}
		}
		font := on ? Font.Semibold : Font.Regular
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(elide(n.text, font, pxu(SIZE_SMALL), px(room)), t.text, SIZE_SMALL, font, .None)
		}
		switch status {
		case .Check:
			glyph(.Warning, SIZE_SMALL)
		case .Adjusted:
			glyph_colored(.Check, t.accent_text, SIZE_SMALL)
		case .Detected:
		}
		if hovered(id) && !hovered(arrow) && !ui.down {
			detail := presenters.RIG_POINT_STATUS_WORDS[status]
			if tree.rig != nil {
				detail = tree.rig.bones[i - 1].name
			}
			tooltip(fmt.tprintf("%s · %s", n.text, detail), .Regular)
		}
	}
}

@(private = "file")
rigger_xyz :: proc(id: string, value: ^[3]f32, step, limit: f32) -> (changed: bool) {
	if row(SPACE_1) {
		for axis, i in ([3]string{"X", "Y", "Z"}) {
			if scrub(id, axis, &value^[i], step, -limit, limit, u32(i)) {
				changed = true
			}
		}
	}
	return
}

rigger_point_editor :: proc(hands: bool) {
	s := &app.rigger
	a := s.wizard.anatomy
	creature := s.wizard.creature != .None
	is_hand :: proc(creature: bool, role: string) -> bool {
		return !creature && presenters.rig_role_is_hand_point(role)
	}
	p, ok := domain.rig_anatomy_find(a, s.selected_point)
	if !ok || (!creature && p.role == "Root") || is_hand(creature, p.role) != hands {
		// Start with a point needing review, otherwise the first in this step.
		found := false
		for candidate in a.points {
			if (!creature && candidate.role == "Root") || is_hand(creature, candidate.role) != hands {
				continue
			}
			check := presenters.rig_point_status(candidate) == .Check
			if !found || check {
				p, found = candidate, true
			}
			if check {
				break
			}
		}
		if !found {
			muted("No landmarks detected", SIZE_SMALL)
			return
		}
		s.selected_point = p.role
		ui.again = true
	}
	if column(SPACE_1) {
		if row(SPACE_2) {
			swatch(ui.theme.active, 6)
			heading(presenters.rig_role_label(p.role))
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("rigger-frame-point", "Frame selected", size = SIZE_SMALL) {
				rigger_look_at(p.role)
				if workspace_width() < 540 {
					s.dock.properties = false
				}
			}
		}
		status := presenters.rig_point_status(p)
		if row(SPACE_1) {
			muted("Position (cm)", SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if status == .Check {
				glyph(.Warning, SIZE_SMALL)
			}
			muted(presenters.RIG_POINT_STATUS_WORDS[status], SIZE_SMALL)
		}
		position := s.view.drag_role == p.role ? s.view.drag_at : p.position
		if s.working != nil || s.saving != nil {
			label(fmt.tprintf("%.2f   %.2f   %.2f", position.x, position.y, position.z), ui.theme.text_muted, SIZE_SMALL, .Regular)
		} else if rigger_xyz("rigger-position", &position, 0.1, 100_000) {
			rigger_move_point(p.role, position)
		}
		// Cycle through only the uncertain points in this step. On a hand
		// these can be almost coincident until the camera frames the finger.
		next, wrapped := "", ""
		past := false
		for candidate in a.points {
			if candidate.role == p.role {
				past = true
				continue
			}
			if (!creature && candidate.role == "Root") || presenters.rig_point_status(candidate) != .Check || is_hand(creature, candidate.role) != hands {
				continue
			}
			if past {
				next = candidate.role
				break
			}
			if wrapped == "" {
				wrapped = candidate.role
			}
		}
		if next == "" {
			next = wrapped
		}
		if next != "" && link("rigger-next-point", "Next point to check", size = SIZE_SMALL) {
			rigger_select_point(next)
			rigger_look_at(next)
			if workspace_width() < 540 {
				s.dock.properties = false
			}
		}
	}
}

// Joint overrides use the same parent frame as rw_bend. Decompose Z·Y·X;
// at a pole use the equivalent rotation with roll zero.
@(private = "file")
rigger_angles :: proc(q: quaternion128) -> [3]f32 {
	x := domain.rig_rotate(q, {1, 0, 0})
	y := domain.rig_rotate(q, {0, 1, 0})
	z := domain.rig_rotate(q, {0, 0, 1})
	horizontal := math.sqrt(x.x * x.x + x.y * x.y)
	pitch := math.atan2(-x.z, horizontal)
	if horizontal < 1e-6 {
		return [3]f32{0, pitch, math.atan2(-y.x, y.y)} * math.DEG_PER_RAD
	}
	return [3]f32{math.atan2(y.z, z.z), pitch, math.atan2(x.y, x.x)} * math.DEG_PER_RAD
}

rigger_bone_editor :: proc() {
	s := &app.rigger
	rig := s.wizard.rig
	index := domain.rig_bone_of_role(rig, s.selected_bone)
	if index < 0 {
		for b, i in rig.bones {
			if b.parent >= 0 && domain.rig_geometry_can_pose(rig, i) {
				if index < 0 || b.role == s.selected_point {
					index = i
				}
				if b.role == s.selected_point {
					break
				}
			}
		}
		if index < 0 && s.wizard.creature != .None && len(rig.bones) > 0 && domain.rig_geometry_can_pose(rig, 0) {
			index = 0
		}
		if index < 0 {
			muted("No poseable bones", SIZE_SMALL)
			return
		}
		s.selected_bone = rig.bones[index].role
		ui.again = true
	}
	bone := rig.bones[index]
	if column(SPACE_1) {
		words := presenters.rig_role_label(bone.role)
		heading(break_long_words(words, .Semibold, pxu(SIZE_BODY), px(rigger_field_width())))
		if bone.name != words {
			label(break_long_words(bone.name, .Regular, pxu(SIZE_SMALL), px(rigger_field_width())), ui.theme.text_muted, SIZE_SMALL, .Regular)
		}
	}
	if !domain.rig_geometry_can_pose(rig, index) {
		muted("This control does not bend in the preview.", SIZE_SMALL)
		return
	}
	if !ui.text_field && ui.scrubbing == 0 && ui.work.editing == 0 {
		angle: f32
		switch {
		case key_pressed(sdl.K_LEFT, CTRL):
			angle = 15
		case key_pressed(sdl.K_RIGHT, CTRL):
			angle = -15
		case key_pressed(sdl.K_LEFT, CTRL + SHIFT):
			angle = 45
		case key_pressed(sdl.K_RIGHT, CTRL + SHIFT):
			angle = -45
		}
		if angle != 0 {
			rigger_bend_by(bone.role, angle * math.RAD_PER_DEG)
		}
	}
	bend := -1
	q: quaternion128 = 1
	for b, i in s.bends {
		if b.role == bone.role {
			bend, q = i, b.rotation
			break
		}
	}
	// The pose presets only rotate the upper arms. An explicit joint edit
	// replaces, rather than adds to, that preset rotation.
	d := &s.dock
	if bend < 0 && s.pose != .Original && s.wizard.creature != .None {
		pose, error := rw_preview_rotations(s.wizard, s.pose, nil)
		if error == "" && index < len(pose.rotation) && pose.set[index] {
			q = pose.rotation[index]
		}
	} else if bend < 0 && s.pose != .Original && (bone.role == "UpperArm.L" || bone.role == "UpperArm.R") {
		if d.preset_rig != rig || d.preset_pose != s.pose {
			d.preset_rig, d.preset_pose = rig, s.pose
			d.preset = {.L = 1, .R = 1}
			pose, error := domain.rig_pose_preview_rotations(rig, presenters.rig_preview_character_pose(s.pose), context.temp_allocator)
			if error == "" {
				d.preset[.L] = pose.rotation[domain.rig_bone_of_role(rig, "UpperArm.L")]
				d.preset[.R] = pose.rotation[domain.rig_bone_of_role(rig, "UpperArm.R")]
			}
		}
		q = bone.role == "UpperArm.L" ? d.preset[.L] : d.preset[.R]
	}
	if d.joint != bone.role || d.rotation != q {
		d.joint, d.rotation, d.angles = bone.role, q, rigger_angles(q)
	}
	if column(SPACE_1) {
		if row() {
			muted("Rotation (°)", SIZE_SMALL)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if bend >= 0 && link("rigger-reset-bone", "Reset joint", size = SIZE_SMALL) {
				unordered_remove(&s.bends, bend)
				rigger_view_changed()
				return
			}
		}
		if rigger_xyz("rigger-rotation", &d.angles, 1, 180) {
			a := d.angles * math.RAD_PER_DEG
			x := domain.rig_q_axis_angle({1, 0, 0}, a.x)
			y := domain.rig_q_axis_angle({0, 1, 0}, a.y)
			z := domain.rig_q_axis_angle({0, 0, 1}, a.z)
			d.rotation = domain.rig_q_normalize(z * y * x)
			if bend >= 0 {
				s.bends[bend].rotation = d.rotation
			} else {
				append(&s.bends, domain.Rig_Role_Rotation{bone.role, d.rotation})
			}
			rigger_view_changed()
		}
	}
}
