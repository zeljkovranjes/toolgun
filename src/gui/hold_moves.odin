package main

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain/hold"
import "../domain/weapon"
import clay "../vendor/clay"

// What happens at a moment: a hand goes somewhere and comes back, or a part of
// the item moves.

Hold_Move_Kind :: enum u8 {
	None,
	Hand,
	Part,
}

// One of an item's actions or part moves.
Hold_Move :: struct {
	kind:  Hold_Move_Kind,
	which: int,
	index: int,
}

@(private = "file")
PLACE_NAMES := [hold.Place]string{.Item = "Item", .Hip = "Hip", .Chest = "Chest", .Back = "Back"}

// The chosen one, while it is there.
hold_move_chosen :: proc() -> (action: ^hold.Action, part: ^hold.Part_Move) {
	m := app.hold.move
	c := hold_chosen()
	if c.document == nil || m.which != c.which || m.index < 0 {
		return
	}
	switch m.kind {
	case .None:
	case .Hand:
		if m.index < len(c.document.actions) {
			action = &c.document.actions[m.index]
		}
	case .Part:
		if m.index < len(c.document.parts) {
			part = &c.document.parts[m.index]
		}
	}
	return
}

// The chosen move as it is before hold.json is read again.
Hold_Kept_Move :: struct {
	move:   Hold_Move,
	action: hold.Action,
	part:   hold.Part_Move,
	count:  int,
}

hold_move_keep :: proc() -> (k: Hold_Kept_Move) {
	action, part := hold_move_chosen()
	document := hold_chosen().document
	switch {
	case action != nil:
		k = {move = app.hold.move, action = action^, count = len(document.actions)}
	case part != nil:
		k = {move = app.hold.move, part = part^, count = len(document.parts)}
		k.part.part = strings.clone(part.part, context.temp_allocator)
	}
	return
}

// Chooses the same one in what was read: as it was, at another time, or
// changed in its place.
hold_move_find :: proc(k: Hold_Kept_Move) {
	s := &app.hold
	s.move = {}
	document := hold_chosen().document
	if document == nil || k.move.which != hold_which() {
		return
	}
	best, score := -1, 0
	consider :: proc(best, score: ^int, index, value: int) {
		if value > score^ {
			best^, score^ = index, value
		}
	}
	switch k.move.kind {
	case .None:
	case .Hand:
		for a, i in document.actions {
			moved := k.action
			moved.at = a.at
			consider(&best, &score, i, a == k.action ? 3 : a == moved ? 2 : i == k.move.index && len(document.actions) == k.count && a.side == k.action.side ? 1 : 0)
		}
	case .Part:
		for p, i in document.parts {
			moved := k.part
			moved.at = p.at
			consider(&best, &score, i, p == k.part ? 3 : p == moved ? 2 : i == k.move.index && len(document.parts) == k.count && p.part == k.part.part ? 1 : 0)
		}
	}
	if best >= 0 {
		s.move = {k.move.kind, k.move.which, best}
	}
}

// Actions stay by their time; the chosen one keeps being chosen.
@(private = "file")
hold_actions_order :: proc() {
	actions := hold_chosen().document.actions
	i := &app.hold.move.index
	for i^ > 0 && actions[i^].at < actions[i^ - 1].at {
		slice.swap(actions, i^, i^ - 1)
		i^ -= 1
	}
	for i^ + 1 < len(actions) && actions[i^].at > actions[i^ + 1].at {
		slice.swap(actions, i^, i^ + 1)
		i^ += 1
	}
}

hold_move_time :: proc(at: f32) {
	action, part := hold_move_chosen()
	switch {
	case action != nil && action.at != at:
		action.at = at
		hold_actions_order()
	case part != nil && part.at != at:
		part.at = at
	case:
		return
	}
	hold_changed()
}

// A list with one more or one less, in the document's memory.
@(private = "file")
grown :: proc(list: []$T, new: T) -> []T {
	own := make([]T, len(list) + 1, job_allocator(app.hold.shown))
	copy(own, list)
	own[len(list)] = new
	return own
}

@(private = "file")
without :: proc(list: []$T, index: int) -> []T {
	copy(list[index:], list[index + 1:])
	return list[:len(list) - 1]
}

@(private = "file")
hold_add_hand :: proc() {
	s := &app.hold
	c := hold_chosen()
	if c.result == nil {
		return
	}
	// The hand that is not at the grip has the time for it.
	side: hold.Side = c.result.main == .Left ? .Right : .Left
	spot, out := hold_side_spot(c.which, side)
	s.move = {.Hand, c.which, len(c.document.actions)}
	c.document.actions = grown(c.document.actions, hold.Action{at = s.time, stay = .3, ease = .3, side = side, place = .Item, spot = spot, out = out})
	hold_actions_order()
	hold_move_show()
	hold_changed(apart = true)
}

@(private = "file")
hold_add_part :: proc(parts: []string) {
	s := &app.hold
	c := hold_chosen()
	s.move = {.Part, c.which, len(c.document.parts)}
	// Out of its place a little, to be seen to move.
	c.document.parts = grown(c.document.parts, hold.Part_Move{part = strings.clone(parts[0], job_allocator(s.shown)), at = s.time, stay = .3, ease = .15, move = {0, 0, -2}})
	hold_move_show()
	hold_changed(apart = true)
}

hold_move_remove :: proc() {
	s := &app.hold
	action, part := hold_move_chosen()
	d := hold_chosen().document
	switch {
	case action != nil:
		d.actions = without(d.actions, s.move.index)
	case part != nil:
		d.parts = without(d.parts, s.move.index)
	case:
		return
	}
	s.move = {}
	hold_changed(apart = true)
}

hold_move_text :: proc(kind: Hold_Move_Kind, index: int) -> string {
	d := hold_chosen().document
	if kind == .Hand {
		a := d.actions[index]
		return fmt.tprintf("%s hand to the %s", a.side == .Left ? "Left" : "Right", hold.PLACE_IDS[a.place])
	}
	p := d.parts[index]
	if side, carried := p.hand.?; carried {
		return fmt.tprintf("%s with the %s hand", p.part, side == .Left ? "left" : "right")
	}
	return fmt.tprintf("%s moves", p.part)
}

// Shows the chosen move: a hand where it arrives, a part while it is away from
// its place.
hold_move_show :: proc() {
	s := &app.hold
	action, part := hold_move_chosen()
	switch {
	case action != nil:
		hold_go(action.at)
	case part != nil:
		hold_go(part.at + part.ease + part.stay / 2)
	}
	s.reveal = 3
	ui.again = true
}

// Goes to a move and shows its settings; again closes them.
hold_move_choose :: proc(kind: Hold_Move_Kind, index: int) {
	s := &app.hold
	next := Hold_Move{kind, hold_which(), index}
	s.part_open = false
	if s.move == next {
		s.move = {}
		return
	}
	s.move = next
	hold_move_show()
}

hold_moves_panel :: proc() {
	s := &app.hold
	t := ui.theme
	c := hold_chosen()
	d := c.document
	Row :: struct {
		at:    f32,
		kind:  Hold_Move_Kind,
		index: int,
	}
	rows := make([dynamic]Row, 0, len(d.actions) + len(d.parts), context.temp_allocator)
	for a, i in d.actions {
		append(&rows, Row{a.at, .Hand, i})
	}
	for p, i in d.parts {
		append(&rows, Row{p.at, .Part, i})
	}
	slice.stable_sort_by(rows[:], proc(a, b: Row) -> bool {return a.at < b.at})
	action, part := hold_move_chosen()
	pressed := -1
	if len(rows) == 0 {
		muted("A hand can leave for a moment, such as to a pocket, and come back.", SIZE_SMALL)
	} else if clay.UI(clay.ID("hold-moves"))(hold_list_box(len(rows))) {
		for r, i in rows {
			id := clay.ID("hold-move", u32(r.index * 2) + (r.kind == .Part ? 1 : 0))
			if clicked(id) && hovered(clay.ID("hold-panel")) {
				pressed = i
			}
			chosen := (action != nil || part != nil) && s.move.kind == r.kind && s.move.index == r.index
			if clay.UI(id)(list_row(id, chosen)) {
				hold_move_sign(r.kind, r.index)
				label(fmt.tprintf("%.2f s", r.at), t.text_muted, SIZE_SMALL, .Mono, .None)
				label(hold_move_text(r.kind, r.index), t.text, wrap = .None)
			}
		}
	}
	if pressed >= 0 {
		hold_move_choose(rows[pressed].kind, rows[pressed].index)
		return
	}
	if action != nil || part != nil {
		if clay.UI(clay.ID("hold-move-settings"))({
			layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
			backgroundColor = t.faint,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		}) {
			if action != nil {
				hold_action_panel(action)
			} else {
				hold_part_panel(part)
			}
			if button("hold-move-remove", "Remove this move") {
				hold_move_remove()
			}
		}
	}
	parts := hold_parts(c.which)
	if row() {
		if button("hold-add-hand", "+ Hand", enabled = c.result != nil) {
			hold_add_hand()
		}
		if len(parts) > 0 && button("hold-add-part", "+ Part") {
			hold_add_part(parts)
		}
	}
}

// The mark a move has on the strip, before its row.
@(private = "file")
hold_move_sign :: proc(kind: Hold_Move_Kind, index: int) {
	if clay.UI()({layout = {sizing = {fixed(12), fit()}, childAlignment = {x = .Center}}}) {
		text, color := hold_move_mark(kind, index)
		label(text, color, SIZE_SMALL, wrap = .None)
	}
}

hold_move_mark :: proc(kind: Hold_Move_Kind, index: int) -> (text: string, color: clay.Color) {
	if kind == .Hand {
		return "▲", hold_chosen().document.actions[index].side == .Left ? HOLD_LEFT : HOLD_RIGHT
	}
	return "■", ui.theme.text
}

// When, how long and how fast, the same for both.
@(private = "file")
hold_when :: proc(at, stay, ease: ^f32) {
	time := at^
	if scrub("hold-move-at", "At (s)", &time, .01, 0, hold_seconds()) {
		hold_move_time(time)
		hold_move_show()
		return
	}
	if scrub("hold-move-stay", "Stays (s)", stay, .01, 0, 10) | scrub("hold-move-ease", "Way (s)", ease, .01, 0, 1.5) {
		hold_changed()
	}
}

@(private = "file")
hold_action_panel :: proc(a: ^hold.Action) {
	hand := a.side == .Left ? 0 : 1
	if segmented("hold-move-side", {"Left hand", "Right hand"}, &hand) {
		a.side = hand == 0 ? .Left : .Right
		hold_changed(apart = true)
	}
	names: [len(hold.Place)]string
	for name, p in PLACE_NAMES {
		names[int(p)] = name
	}
	place := int(a.place)
	if segmented("hold-move-place", names[:], &place) {
		a.place = hold.Place(place)
		hold_changed(apart = true)
	}
	if a.place == .Item {
		muted("Click the item in the view to set the spot.", SIZE_SMALL)
		if hold_axes("hold-move-spot", &a.spot, false, 60) {
			hold_changed()
		}
	}
	hold_when(&a.at, &a.stay, &a.ease)
}

@(private = "file")
hold_part_panel :: proc(p: ^hold.Part_Move) {
	s := &app.hold
	parts := hold_parts(hold_which())
	at, found := slice.linear_search(parts, p.part)
	if found && len(parts) > 1 {
		if choice_menu(&s.part_menu, "hold-move-part", &s.part_open, parts, &at, 270) {
			p.part = strings.clone(parts[at], job_allocator(s.shown))
			hold_changed(apart = true)
		}
	}
	by := 0
	if side, carried := p.hand.?; carried {
		by = side == .Left ? 1 : 2
	}
	if segmented("hold-move-by", {"By itself", "Left hand", "Right hand"}, &by) {
		p.hand = by == 0 ? nil : by == 1 ? hold.Side.Left : hold.Side.Right
		hold_changed(apart = true)
	}
	if p.hand == nil {
		_ = segmented("hold-move-how", {"Move", "Turn"}, &s.part_turn)
		if hold_axes("hold-move-axis", s.part_turn == 0 ? &p.move : &p.turn, s.part_turn == 1, 60) {
			hold_changed()
		}
	} else {
		muted("It stays in the hand from then on, until its time is over.", SIZE_SMALL)
	}
	hold_when(&p.at, &p.stay, &p.ease)
}

hold_enter :: proc() -> bool {
	return key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE)
}

// ---- the parts of an item ---------------------------------------------------------------------

// What of an item's mesh moves by itself.
Hold_Shape :: struct {
	// Each vertex's group; a group's name, and the one it is on or -1. Those
	// come before what is on them.
	of:    []i32,
	names: []string,
	above: []i32,
	// The groups that are a part of the item and not all of it.
	parts: []string,
}

hold_parts :: proc(which: int) -> []string {
	shape := app.hold.shape[which]
	return shape != nil && shape.ok ? shape.hold.shape.parts : nil
}

// A file's bones or nodes are its parts; without more than one its meshes are.
hold_shape_read :: proc(analysis: ^weapon.Weapon_Analysis, allocator: mem.Allocator) -> (shape: Hold_Shape) {
	context.allocator = allocator
	mesh := &analysis.asset.mesh
	bones := analysis.asset.skeleton.bones
	shape.of = mesh.vertex_bone
	shape.names, shape.above = make([]string, len(bones)), make([]i32, len(bones))
	for b, i in bones {
		shape.names[i], shape.above[i] = b.name, i32(b.parent)
	}
	shape.parts = shape_parts(&shape, mesh, analysis.weapon_triangles)
	if len(shape.parts) > 0 || len(mesh.part_names) < 2 {
		return
	}
	shape.of = make([]i32, len(mesh.positions))
	for part, t in mesh.triangle_part {
		for v in mesh.indices[t * 3:][:3] {
			shape.of[v] = part
		}
	}
	shape.names, shape.above = mesh.part_names, make([]i32, len(mesh.part_names))
	slice.fill(shape.above, -1)
	shape.parts = shape_parts(&shape, mesh, analysis.weapon_triangles)
	return
}

@(private = "file")
shape_parts :: proc(shape: ^Hold_Shape, mesh: ^weapon.Tri_Mesh, triangles: []int) -> []string {
	count := make([]int, len(shape.names), context.temp_allocator)
	for t in triangles {
		if g := shape.of[mesh.indices[t * 3]]; g >= 0 && int(g) < len(count) {
			count[g] += 1
		}
	}
	#reverse for above, g in shape.above {
		if above >= 0 {
			count[above] += count[g]
		}
	}
	parts := make([dynamic]string)
	for name, g in shape.names {
		if name != "" && count[g] > 0 && count[g] < len(triangles) && !slice.contains(parts[:], name) {
			append(&parts, name)
		}
	}
	return parts[:]
}

// Where each group is moved to in the shown frame, in the item's space; nil
// while the item is whole.
hold_shape_moved :: proc(which: int) -> []weapon.XForm {
	result := hold_item_of(which).result
	job := app.hold.shape[which]
	if result == nil || len(result.parts) == 0 || job == nil || !job.ok || len(job.hold.shape.parts) == 0 {
		return nil
	}
	shape := &job.hold.shape
	frames, frame := len(result.item), hold_frame_shown()
	moved := make([]weapon.XForm, len(shape.names), context.temp_allocator)
	for name, g in shape.names {
		moved[g] = shape.above[g] >= 0 ? moved[shape.above[g]] : weapon.XFORM_IDENTITY
		if k, found := slice.linear_search(result.parts, name); found {
			moved[g] = result.moved[k * frames + frame]
		}
	}
	return moved
}
