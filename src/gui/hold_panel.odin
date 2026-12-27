package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain/hold"
import "../domain/weapon"
import "../usecases"
import clay "../vendor/clay"

// The side of Hold item's window: what to do next, then the sections from who
// is worked on to the details.

@(private = "file")
PANEL_WIDTH :: 312

// Sliders and short lists take the wheel for themselves; over them it scrolls
// the panel too. at is where the panel was in the frame before. What was just
// chosen on the strip is scrolled to.
@(private = "file")
hold_panel_scroll :: proc() {
	@(static) at: f32
	s := &app.hold
	id := clay.ID("hold-panel")
	data := clay.GetScrollContainerData(id)
	if !data.found {
		return
	}
	if ui.wheel.y != 0 && data.scrollPosition.y == at && hovered(id) {
		inner := false
		for name in ([4]string{"hold-list", "hold-clips", "hold-outside-list", "hold-moves"}) {
			list := clay.GetScrollContainerData(clay.ID(name))
			inner ||= list.found && hovered(clay.ID(name)) && list.contentDimensions.height > list.scrollContainerDimensions.height + 1
		}
		if !inner {
			room := max(data.contentDimensions.height - data.scrollContainerDimensions.height, 0)
			data.scrollPosition.y = clamp(at + ui.wheel.y * px(60), -room, 0)
			ui.again = true
		}
	}
	if s.reveal > 0 {
		s.reveal -= 1
		ui.again = true
		panel, settings := clay.GetElementData(id), clay.GetElementData(clay.ID("hold-move-settings"))
		if panel.found && settings.found {
			p, b := panel.boundingBox, settings.boundingBox
			if below := b.y + b.height + px(SPACE_2) - p.y - p.height; below > 0 {
				data.scrollPosition.y -= below
			} else if b.y < p.y {
				data.scrollPosition.y += p.y - b.y
			}
		}
	}
	at = data.scrollPosition.y
	// How much of the panel is seen, and where that is.
	panel := clay.GetElementData(id).boundingBox
	if tall := data.contentDimensions.height; tall > panel.height + 1 && panel.height > 0 {
		size := max(panel.height * panel.height / tall, px(24))
		down := clamp(-at / (tall - panel.height), 0, 1) * (panel.height - size)
		if clay.UI()({
			layout = {sizing = {fixed(4), clay.SizingFixed(size)}},
			floating = {attachTo = .Root, offset = {panel.x + panel.width - px(6), panel.y + down}, zIndex = 5, pointerCaptureMode = .Passthrough},
			backgroundColor = ui.theme.border_strong,
			cornerRadius = clay.CornerRadiusAll(px(2)),
		}) {}
	}
}

// What a control of the panel is for, or why it is grey. A slider says itself
// how it is used, so that is said here again: this covers it.
hold_tip :: proc(id, text: string, index: u32 = 0, slider := false) {
	eid := clay.ID(id, index)
	if ui.down || ui.work.editing == eid.id || !hovered(eid) || !hovered(clay.ID("hold-panel")) {
		return
	}
	tooltip(slider ? fmt.tprintf("%s Drag or use arrows to adjust. Double-click for exact entry.", text) : text, .Regular)
}

hold_header :: proc() {
	s := &app.hold
	session := hold_session()
	switch {
	case s.opening != nil:
		work_status("Reading the motion…")
	case s.preparing != nil || s.adding != nil:
		work_status("Finding the hand places…")
	case s.starting != nil:
		work_status("Reading the file…")
	case s.saving != nil:
		work_status("Saving…")
	case job_slow(s.fitting, 300):
		work_status("Working…")
	}
	title := session == nil ? "" : session.title
	if session != nil && session.item_path != "" {
		title = fmt.tprintf("%s holds %s", session.title, hold_item_name(0))
		if hold_has_other() {
			title = fmt.tprintf("%s and %s", title, hold_item_name(1))
		}
	}
	if workbar(title) {
		if button("hold-animation", "Open animation…") {
			dialog_open_file(.Hold_Animation)
		}
		if button("hold-model", "Item…", enabled = session != nil && usecases.hold_from_file(session)) {
			hold_pick_item(hold_which())
		}
		if hovered(clay.ID("hold-model")) && (session == nil || !usecases.hold_from_file(session)) {
			tooltip(session == nil ? "Open an animation first, then choose its item." : "The items of this character are chosen in s&box.", .Regular)
		}
		if button("hold-save", "Save animation…", enabled = hold_result() != nil) {
			dialog_open_folder(.Hold_Save, s.root)
		}
		if button("hold-undo", "Undo", enabled = len(s.undo) > 0 && s.preparing == nil) {
			hold_back(&s.undo, &s.redo)
		}
		if button("hold-redo", "Redo", enabled = len(s.redo) > 0 && s.preparing == nil) {
			hold_back(&s.redo, &s.undo)
		}
	}
}

hold_panel :: proc() {
	s := &app.hold
	t := ui.theme
	if clay.UI()({
		layout = {sizing = {fixed(PANEL_WIDTH), grow()}, layoutDirection = .TopToBottom},
		backgroundColor = t.surface,
		border = {color = t.window_border, width = {left = 1}},
	}) {
		hold_step_panel()
		hold_panel_scroll()
		if clay.UI(clay.ID("hold-panel"))({
			layout = {sizing = {grow(), grow()}, padding = {pxu(SPACE_3), pxu(SPACE_3), pxu(SPACE_1), pxu(SPACE_3)}, childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			// Open while something is to be done there, so not remembered.
			if disclosure("hold-project-fold", "Project", &s.closed[.Project], remember = false) {
				hold_project_panel()
			}
			if disclosure("hold-character-fold", "Character", &s.closed[.Character]) {
				hold_character_panel()
			}
			session := hold_session()
			if session == nil {
				return
			}
			if disclosure("hold-item-fold", "Item", &s.closed[.Item]) {
				hold_item_panel()
			}
			if session.item_path == "" {
				return
			}
			if disclosure("hold-block-fold", "This hold", &s.closed[.Hold]) {
				hold_block_panel()
			}
			if disclosure("hold-adjust-fold", "Adjust", &s.closed[.Adjust]) {
				hold_adjust_panel()
			}
			if disclosure("hold-moves-fold", "Moves", &s.closed[.Moves]) {
				hold_moves_panel()
			}
			if disclosure("hold-more-fold", "More", &s.closed[.More]) {
				hold_more_panel()
			}
		}
	}
}

// ---- what to do next --------------------------------------------------------------------------

@(private = "file")
hold_step_text :: proc() -> (text: string, level: Glyph, marks: int) {
	s := &app.hold
	session, result := hold_session(), hold_result()
	if s.error != "" {
		return s.error, .Error, 0
	}
	if s.asked != "" {
		return "Loading the character from s&box…", .None, 0
	}
	if s.opening != nil || s.starting != nil {
		return "Reading the motion…", .None, 0
	}
	if session == nil {
		switch {
		case s.root == "":
			text = "Choose your project, then add Hold item to Movie Maker. Or open an animation."
		case s.button == .Missing:
			text = "Press Add to Movie Maker. Or open an animation."
		case s.button == .Old:
			text = "Press Update in Movie Maker."
		case hold_live_ready() || len(s.entries) > 0:
			text = "Click a character to load it."
		case s.live_text != "":
			text = "Put a character into the movie in s&box, then click it here. Or open an animation."
		case:
			text = "Open this project in s&box to see its characters. Or open an animation."
		}
		return text, .Info, 0
	}
	if s.adding != nil || s.preparing != nil {
		return "Finding the hand places…", .None, 0
	}
	if session.item_path == "" {
		return "Choose what they hold.", .Info, 0
	}
	if result == nil {
		return "Working…", .None, 0
	}
	for which in 0 ..< 2 {
		if fitted := hold_item_of(which).result; fitted != nil {
			marks += len(fitted.marks)
		}
	}
	switch {
	case sdl.GetTicks() < s.kept_till:
		return fmt.tprintf("Kept for %s.", hold_item_name(s.kept)), .Success, marks
	case marks == 1:
		return "1 place is worth a look, marked yellow.", .Warning, marks
	case marks > 1:
		return fmt.tprintf("%d places are worth a look, marked yellow.", marks), .Warning, marks
	case usecases.hold_from_file(session):
		return "Looks good? Save the animation.", .Success, 0
	}
	return "Looks good? Press Apply in Movie Maker.", .Success, 0
}

@(private = "file")
hold_step_panel :: proc() {
	s := &app.hold
	t := ui.theme
	text, level, marks := hold_step_text()
	id := clay.ID("hold-step")
	if marks > 0 && clicked(id) {
		hold_next_mark()
	}
	fill := t.header
	#partial switch level {
	case .Error:
		fill = t.error_surface
	case .Warning:
		fill = t.warning_surface
	case .Success:
		fill = t.success_surface
	case .Info:
		fill = t.info_surface
	}
	inside := px(PANEL_WIDTH - 2 * SPACE_3 - 2 * SPACE_2)
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom}}) {
		if clay.UI(id)({
			layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(2), layoutDirection = .TopToBottom},
			backgroundColor = marks > 0 && hovered(id) ? t.hover : fill,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		}) {
			label(break_long_words(text, .Semibold, pxu(SIZE_BODY), inside), level == .Error ? t.error : t.text, SIZE_BODY, .Semibold)
			if marks > 0 {
				label("Click here to go to the next one.", t.text_muted, SIZE_SMALL)
			}
		}
		if s.note != "" {
			label(break_long_words(s.note, .Regular, pxu(SIZE_SMALL), inside), t.text_muted, SIZE_SMALL)
		}
	}
}

// Goes to the next place worth a look, from the last to the first again.
@(private = "file")
hold_next_mark :: proc() {
	s := &app.hold
	first, next := max(f32), max(f32)
	first_of, next_of := 0, 0
	for which in 0 ..< 2 {
		fitted := hold_item_of(which).result
		if fitted == nil {
			continue
		}
		for m in fitted.marks {
			at := (m.from + m.to) / 2
			if at < first {
				first, first_of = at, which
			}
			if at > s.time + .005 && at < next {
				next, next_of = at, which
			}
		}
	}
	if next == max(f32) {
		next, next_of = first, first_of
	}
	if next < max(f32) {
		hold_choose(next_of)
		hold_go(next)
	}
}

// ---- project, character, item -----------------------------------------------------------------

@(private = "file")
hold_project_panel :: proc() {
	s := &app.hold
	if row() {
		if field("hold-project", &s.project, "Project folder", path = true) {
			hold_project_set(strings.clone(field_text(&s.project), context.temp_allocator))
		}
		if button("hold-browse", "Browse…") {
			dialog_open_folder(.Hold_Project, s.root)
		}
	}
	if s.root == "" {
		muted("The folder of your s&box project. An animation from a file works without one.", SIZE_SMALL)
		return
	}
	switch s.button {
	case .Installed:
		label("Hold item is in this project's Movie Maker.", ui.theme.success, SIZE_SMALL)
		if button("hold-uninstall", "Remove from Movie Maker") {
			error := usecases.hold_button_remove(app.services, s.root)
			s.button = usecases.hold_button(app.services, s.root)
			hold_put_text(&s.note, error != "" ? error : "Removed. Your holds are kept.")
		}
	case .Missing, .Old:
		if button("hold-install", s.button == .Old ? "Update in Movie Maker" : "Add to Movie Maker", .Primary) {
			error := usecases.hold_button_install(app.services, s.root)
			s.button = usecases.hold_button(app.services, s.root)
			s.closed[.Project] = s.button == .Installed
			hold_put_text(&s.note, error != "" ? error : "Added. Restart s&box if the project is open.")
		}
	}
}

@(private = "file")
hold_character_panel :: proc() {
	s := &app.hold
	if job := s.started_from; job != nil && s.folder == job.hold.folder {
		label(elide(filepath.base(job.hold.path), .Regular, pxu(SIZE_BODY), px(PANEL_WIDTH - 2 * SPACE_3)), ui.theme.text, wrap = .None)
		if len(job.hold.clips) > 1 {
			section_label("Clips")
			chosen := ""
			if clay.UI(clay.ID("hold-clips"))(hold_list_box(len(job.hold.clips))) {
				for name, i in job.hold.clips {
					row_id := clay.ID("hold-clip", u32(i))
					if clicked(row_id) && hovered(clay.ID("hold-panel")) && name != job.hold.clip && s.starting == nil {
						chosen = name
					}
					if clay.UI(row_id)(list_row(row_id, name == job.hold.clip)) {
						label(name, ui.theme.text, wrap = .None)
					}
				}
			}
			if chosen != "" {
				hold_start(job.hold.path, chosen)
			}
		}
	}
	if s.root != "" {
		hold_characters_panel()
	} else if hold_session() == nil {
		muted("The characters of your movie show here once a project is chosen.", SIZE_SMALL)
	} else if s.started_from == nil {
		muted("This character was opened by itself. Choose its project to see the others here.", SIZE_SMALL)
	}
}

// One of the two items, as wide as the other. Reports a click.
@(private = "file")
hold_slot :: proc(index: u32, text: string, chosen: bool, half: bool) -> bool {
	t := ui.theme
	id := clay.ID("hold-slot", index)
	focused := focusable(id)
	pressed := clicked(id)
	if pressed {
		focus_on(id)
	}
	room := element_width(id) - 2 * px(SPACE_2)
	if clay.UI(id)({
		layout = {sizing = {half ? clay.SizingPercent(.5) : grow(), fixed(28)}, padding = pad(SPACE_2, 0), childAlignment = {x = .Center, y = .Center}},
		backgroundColor = action_fill(id, chosen, t.widget),
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = widget_edge(focused, hovered(id)),
		clip = {horizontal = true},
	}) {
		label(room > 0 ? elide(text, .Semibold, pxu(SIZE_BODY), room) : "", chosen ? t.on_accent : t.text, SIZE_BODY, chosen ? .Semibold : .Regular, .None)
	}
	return pressed || focused && hold_enter()
}

@(private = "file")
hold_item_panel :: proc() {
	s := &app.hold
	session := hold_session()
	from_file := usecases.hold_from_file(session)
	if session.item_path == "" {
		if from_file {
			if button("hold-choose", "Choose item…", .Primary, s.adding == nil) {
				hold_pick_item(0)
			}
			muted("Any model: a weapon, a tool, a cup, a box. You can also drop its file on this window.", SIZE_SMALL)
		} else {
			muted("In Movie Maker, select the item in the scene and press Use selected.", SIZE_SMALL)
		}
		return
	}
	c := hold_chosen()
	second := hold_has_other()
	alone := session.with == ""
	if row(SPACE_1) {
		if hold_slot(0, hold_item_name(0), c.which == 0, second || from_file && alone) {
			hold_choose(0)
		}
		if second {
			if hold_slot(1, hold_item_name(1), c.which == 1, true) {
				hold_choose(1)
			}
		} else if from_file && alone && hold_slot(1, "+ Second item", false, true) && s.adding == nil {
			hold_pick_item(1)
		}
	}
	if !alone {
		name := session.with
		for e in s.entries {
			if filepath.base(e.folder) == session.with {
				name = e.title
			}
		}
		muted(fmt.tprintf("Carried with %s", name), SIZE_SMALL)
	} else if !second && !from_file {
		muted("A second item for the other hand is chosen in s&box, beside Movie Maker.", SIZE_SMALL)
	}
	if from_file || second {
		if row() {
			if from_file && button("hold-change", "Change…", enabled = s.adding == nil) {
				hold_pick_item(c.which)
			}
			if second && button("hold-remove-other", "Remove second item") {
				hold_remove_other()
				return
			}
		}
	}
	if c.item == nil || c.result == nil {
		return
	}
	if c.which == 0 {
		main := c.result.main == .Left ? 1 : 2
		if c.document.main == nil {
			main = 0
		}
		if row(SPACE_2) {
			section_label("Main hand")
			if segmented("hold-main", {"Automatic", "Left", "Right"}, &main) {
				c.document.main = main == 0 ? nil : main == 1 ? hold.Side.Left : hold.Side.Right
				hold_changed(apart = true)
			}
		}
	}
	section_label("Used at")
	held := &c.item.held[session.character]
	use := int(held.use)
	names := [hold.Use_Kind]string{.None = "Nowhere", .Shoulder = "Shoulder", .Eyes = "Eyes", .Mouth = "Mouth", .Ear = "Ear", .Chest = "Chest"}
	list: [len(hold.Use_Kind)]string
	for name, k in names {
		list[int(k)] = name
	}
	choice_grid("hold-use", list[:], &use, 3)
	if use != int(held.use) {
		hold_prepare(c.which, hold.Use_Kind(use))
	}
}

// ---- this hold, adjust, more ------------------------------------------------------------------

@(private = "file")
hold_block_panel :: proc() {
	blocks := hold_blocks()
	if len(blocks) == 0 {
		muted(app.hold.error == "" ? "Working…" : "The holds show here once the item fits.", SIZE_SMALL)
		return
	}
	i := hold_block_at(app.hold.time)
	chosen := 0
	names: [len(HOLD_KINDS)]string
	for kind, k in HOLD_KINDS {
		names[k] = HOLD_KIND_NAMES[kind]
		if kind == blocks[i].kind {
			chosen = k
		}
	}
	was := chosen
	choice_grid("hold-kind", names[:], &chosen, 3)
	if chosen != was {
		hold_set_kind(HOLD_KINDS[chosen])
		return
	}
	if blocks[i].kind == .Free {
		section_label("The item then")
		rest := int(blocks[i].rest)
		rests: [len(hold.Rest)]string
		for name, r in HOLD_REST_NAMES {
			rests[int(r)] = name
		}
		choice_grid("hold-rest", rests[:], &rest, 3)
		if rest != int(blocks[i].rest) {
			hold_set_rest(hold.Rest(rest))
			return
		}
	}
	ease := blocks[i].ease
	if scrub("hold-ease", "Blend time (s)", &ease, .01, 0, 1.5) && hold_own_blocks() {
		hold_chosen().document.blocks[i].ease = ease
		hold_changed()
	}
	hold_tip("hold-ease", "How long the change from the hold before into this one takes.", slider = true)
	if row() {
		if button("hold-split", "Split here", enabled = hold_can_split()) {
			hold_split()
		}
		if button("hold-remove", "Remove this hold", enabled = len(blocks) > 1) {
			hold_remove()
		}
		if button("hold-find", "Find again", enabled = hold_can_find()) {
			hold_find_again()
		}
	}
}

// The three of a move or of a turn.
hold_axes :: proc(id: string, value: ^weapon.Vec3, turn: bool, reach: f32) -> (changed: bool) {
	names := turn ? [3]string{"Roll (°)", "Pitch (°)", "Yaw (°)"} : [3]string{"Forward (in)", "Left (in)", "Up (in)"}
	for name, k in names {
		changed |= scrub(id, name, &value[k], turn ? .5 : .05, turn ? -180 : -reach, turn ? 180 : reach, u32(k) + (turn ? 3 : 0))
	}
	return
}

@(private = "file")
hold_adjust_panel :: proc() {
	s := &app.hold
	if row() {
		_ = segmented("hold-part", {"Item", "Left hand", "Right hand"}, &s.part)
		_ = segmented("hold-handle", {"Move", "Turn"}, &s.turn)
	}
	_ = segmented("hold-scope", {"Always", "This hold", "This moment"}, &s.scope)
	now := hold_adjust()^
	move, turn := hold_move_turn(&now)
	changed := s.turn == 0 ? hold_axes("hold-axis", move, false, 20) : hold_axes("hold-axis", turn, true, 20)
	apart := false
	c := hold_chosen()
	if Hold_Part(s.part) != .Item {
		side := hold_side()
		hand := &now.hands[side]
		changed |= scrub("hold-close", "Fingers", &hand.close, .01, -1, 1)
		hold_tip("hold-close", "-1 is open, 1 is closed.", slider = true)
		if hold_fold("hold-each", "Each finger", &s.each) {
			for name, finger in ([weapon.Finger_Kind]string{.Thumb = "Thumb", .Index = "Index", .Middle = "Middle", .Ring = "Ring", .Pinky = "Little"}) {
				changed |= scrub("hold-finger", name, &hand.fingers[finger], .01, -1, 1, u32(finger))
				hold_tip("hold-finger", "-1 is open, 1 is closed.", u32(finger), true)
			}
		}
		changed |= scrub("hold-elbow", "Elbow (°)", &now.elbows[side], .5, -90, 90)
	}
	// With the item it is about the hand at its main grip.
	if c.item != nil && (Hold_Part(s.part) == .Item || c.result.main == hold_side()) && c.item.held[hold_session().character].has_trigger {
		section_label("Trigger finger")
		trigger := int(now.trigger)
		if segmented("hold-trigger", {"Automatic", "On the trigger", "Along the side"}, &trigger) {
			now.trigger = hold.Trigger(trigger)
			changed, apart = true, true
		}
	}
	keep := false
	if row() {
		if button("hold-reset", "Reset", enabled = now != {}) {
			now, changed, apart = {}, true, true
		}
		tip := "Saves the hands as they are set under Always with the item, for every character."
		can := false
		switch {
		case c.result == nil:
			tip = "The item has to fit first."
		case s.preparing != nil:
			tip = "The hands are being saved."
		case hold_session().with != "":
			tip = "Two characters carry this item by its ends, so it keeps no hands."
		case c.document.adjust.hands == {}:
			tip = "Move a hand or its fingers under Always first. It saves the hands, not the item's place or the trigger finger."
		case:
			can = true
		}
		keep = button("hold-keep", "Keep for this item", enabled = can)
		hold_tip("hold-keep", tip)
	}
	if changed {
		hold_adjust(true)^ = now
		if !ui.down {
			hold_moments_tidy()
		}
		hold_changed(apart)
	} else if keep {
		hold_prepare(c.which, keep = true)
	}
}

// A line in a section that opens what is under it.
@(private = "file")
hold_fold :: proc(id, text: string, open: ^bool) -> bool {
	t := ui.theme
	eid := clay.ID(id)
	focused := focusable(eid)
	if clicked(eid) || focused && hold_enter() {
		focus_on(eid)
		open^ = !open^
	}
	v := control_motion(eid, hovered(eid), open^)
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Fold_Draw{v.y, ux_blend(t.text_muted, t.text, v.x)}
	if clay.UI(eid)({
		layout = {sizing = {grow(), clay.SizingFit({min = px(18)})}, padding = pad(GAP, 0), childGap = pxu(GAP), childAlignment = {y = .Center}},
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = action_focus(focused),
	}) {
		if clay.UI()({layout = {sizing = {fixed(12), fixed(12)}}, custom = {customData = draw}}) {}
		label(text, ux_blend(t.text_muted, t.text, v.x), SIZE_SMALL, wrap = .None)
	}
	return open^
}

@(private = "file")
hold_more_panel :: proc() {
	c := hold_chosen()
	d := c.document
	changed := false
	if c.item != nil {
		// The hand out on a barrel or a handle, whichever it is.
		if held := &c.item.held[hold_session().character]; held.has[.Support] && !held.heavy {
			changed |= scrub("hold-front", "Front hand (in)", &d.front, .05, -12, 12)
		}
	}
	upright := d.upright.? or_else (c.result != nil ? c.result.upright : 0)
	if scrub("hold-upright", "Keep upright", &upright, .01, 0, 1) {
		d.upright = upright
		changed = true
	}
	hold_tip("hold-upright", "How far the item is rolled so that its top is up.", slider = true)
	changed |= scrub("hold-calm", "Smooth", &d.calm, .01, 0, 1)
	hold_tip("hold-calm", "How much of the shaking is taken out of the item.", slider = true)
	changed |= scrub("hold-weight", "Weight", &d.weight, .01, 0, 1)
	hold_tip("hold-weight", "How heavy the item moves in the hands.", slider = true)
	changed |= scrub("hold-head", "Head to sights", &d.head, .01, 0, 1)
	hold_tip("hold-head", "How far the head comes to the item where it is used.", slider = true)
	if changed {
		hold_changed()
	}
}
