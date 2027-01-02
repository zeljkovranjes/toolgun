package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain/hold"
import "../domain/weapon"
import "../usecases"
import clay "../vendor/clay"

// The side of Hold item's window: who holds what, what they do with it, and
// under that all there is to change by hand.

// What was just chosen on the strip is scrolled to.
@(private = "file")
hold_reveal :: proc() {
	s := &app.hold
	id := clay.ID("hold-panel")
	data := clay.GetScrollContainerData(id)
	if !data.found || s.reveal <= 0 {
		return
	}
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
	if workbar() {
		open_button("hold-animation", .Hold_Animation)
		work_file(s.started_from != nil && session != nil && usecases.hold_from_file(session) ? s.started_from.hold.path : "", session != nil ? session.title : "")
		undo, redo := undo_buttons(len(s.undo) > 0 && s.preparing == nil, len(s.redo) > 0 && s.preparing == nil)
		if undo {
			hold_back(&s.undo, &s.redo)
		} else if redo {
			hold_back(&s.redo, &s.undo)
		}
	}
}

hold_panel :: proc() {
	s := &app.hold
	session := hold_session()
	if session == nil && s.root == "" && s.opening == nil && s.starting == nil {
		return
	}
	if side_panel("hold-side") {
		hold_reveal()
		movie_panel_scroll(&s.link)
		if side_scroll("hold-panel") {
			// Open while something is to be done there, so not remembered.
			if s.root != "" && disclosure("hold-project-fold", "Movie Maker", &s.closed[.Project], remember = false) {
				hold_project_panel()
			}
			if s.root != "" || s.started_from != nil && len(s.started_from.hold.clips) > 1 {
				if disclosure("hold-character-fold", "Who", &s.closed[.Character]) {
					hold_character_panel()
				}
			}
			if session != nil {
				hold_item_panel()
				if session.item_path != "" {
					if session.with == "" {
						hold_what_panel()
					}
					if disclosure("hold-fine-fold", "Fine-tune", &s.closed[.Fine]) {
						hold_fine_panel()
					}
				}
			}
		}
		if side_foot() {
			hold_foot()
		}
	}
}

@(private = "file")
hold_foot :: proc() {
	s := &app.hold
	session := hold_session()
	if s.saved {
		if result_notice("hold-saved", true, "Saved the animation", s.saved_to, {s.note}) {
			s.saved = false
			hold_put_text(&s.note, "")
		}
	} else if s.note != "" {
		muted(s.note, SIZE_SMALL)
	}
	text, level, marks := hold_step_text()
	work_status(text, level == .Info ? .None : level)
	from_file := session != nil && usecases.hold_from_file(session)
	chosen := session != nil && session.item_path != ""
	if from_file && chosen {
		hold_save_default()
		if property_row("Save in") {
			if suggest_field("hold-save-folder", &s.save, .Folder, needs = false) {
				s.save_own = true
			}
			if button("hold-save-choose", "…") {
				dialog_open_folder(.Hold_Save, field_text(&s.save))
			}
		}
	}
	if from_file && chosen && hold_result() != nil && level != .Error && field_text(&s.save) == "" {
		work_status("Choose where it is saved.")
	}
	from_movie := chosen && !from_file && hold_result() != nil && !s.applied
	foot_state(busy = s.applying || s.opening != nil || s.starting != nil || s.fitting != nil || s.preparing != nil || s.adding != nil || s.saving != nil || s.asked != "")
	if marks > 0 && link("hold-next-mark", marks == 1 ? "Show it" : "Show the next one", size = SIZE_SMALL) {
		hold_next_mark()
	}
	switch {
	case from_movie:
		// An older button in Movie Maker does not know it.
		if main_button("hold-apply", "Apply to the movie", enabled = s.button == .Installed && s.live.pending && !s.applying) {
			hold_apply()
		}
	case from_file:
		if main_button("hold-save", "Save animation", enabled = chosen && !s.picks && hold_result() != nil && s.saving == nil && field_text(&s.save) != "") {
			hold_save()
		}
	}
}

// What they do with it: one click sets the hand, the grip, the place, the way
// round and the time.
@(private = "file")
hold_what_panel :: proc() {
	s := &app.hold
	c := hold_chosen()
	what := c.item != nil ? c.item.what : hold.What.None
	section_label("What they do with it")
	TILES :: [?]struct {
		what: hold.What,
		name: string,
		icon: Rail_Icon,
	}{{.Drink, "Drink", .Drink}, {.Eat, "Eat", .Eat}, {.Smoke, "Smoke", .Smoke}, {.Call, "Phone call", .Call}, {.Look, "Look at it", .Look}, {.Read, "Read", .Read}, {.Aim, "Aim", .Aim}, {.Carry, "Just carry", .Carry}, {.Carry_Both, "Both hands", .Carry_Both}}
	t := ui.theme
	tiles := TILES
	likely := what == .None && c.item != nil ? hold.what_guess(hold_item_name(c.which)) : .None
	if column(SPACE_1) {
		for first := 0; first < len(tiles); first += 3 {
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_1)}}) {
				for tile in tiles[first:][:3] {
					id := clay.ID("hold-tile", u32(tile.what))
					enabled := s.preparing == nil && !(tile.what == .Carry_Both && hold_has_other())
					focused := enabled && focusable(id)
					if enabled && (clicked(id) || focused && hold_enter()) {
						focus_on(id)
						hold_take_up(tile.what)
					}
					on := what == tile.what
					if clay.UI(id)({
						layout = {sizing = {clay.SizingPercent(1. / 3), fixed(52)}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom, childAlignment = {x = .Center, y = .Center}},
						backgroundColor = on ? t.chosen : enabled && hovered(id) ? t.hover : t.widget,
						cornerRadius = clay.CornerRadiusAll(px(CORNER)),
						border = tile.what == likely && likely != .None && !focused ? clay.BorderElementConfig{color = t.accent, width = clay.BorderOutside(1)} : action_focus(focused),
					}) {
						rail_icon(tile.icon, !enabled ? t.disabled : on ? t.accent_text : t.text)
						label(tile.name, enabled ? t.text : t.disabled, SIZE_SMALL, on ? .Semibold : .Regular, .None)
					}
				}
			}
		}
	}
	if c.item == nil || c.result == nil {
		return
	}
	if c.which == 0 && what != .Carry_Both && !c.item.held[hold_session().character].heavy {
		main := c.document.main == nil ? 0 : c.result.main == .Left ? 1 : 2
		if property_row("With") {
			if choices("hold-main", {"Auto", "Left", "Right"}, &main) {
				if usecases.hold_main_set(hold_session(), main == 0 ? nil : main == 1 ? hold.Side.Left : hold.Side.Right) {
					hold_changed(apart = true)
				}
			}
			tip("The hand. Auto takes the one that moves that way in the clip.")
		}
	}
	after := hold_after()
	if property_row("Afterwards") {
		names := [len(HOLD_AFTERS)]string{}
		for a, i in HOLD_AFTERS {
			names[i] = a.name
		}
		if choices("hold-after", names[:], &after, 2) {
			hold_set_after(after)
		}
	}
	if what != .None && what != .Carry && what != .Carry_Both {
		if link("hold-round", "Turn it the other way round", size = SIZE_SMALL) && s.preparing == nil {
			hold_take_up(what, !c.item.round)
		}
	}
}

@(private = "file")
HOLD_AFTERS := [4]struct {
	name: string,
	rest: hold.Rest,
}{{"Keeps it", .Fall}, {"Puts it back", .Back}, {"Drops it", .Fall}, {"On the hip", .Hip}}

// What becomes of it at the end, -1 for what only Fine-tune has.
@(private = "file")
hold_after :: proc() -> int {
	blocks := hold_blocks()
	if len(blocks) == 0 || blocks[len(blocks) - 1].kind != .Free {
		return 0
	}
	for a, i in HOLD_AFTERS[1:] {
		if a.rest == blocks[len(blocks) - 1].rest {
			return i + 1
		}
	}
	return -1
}

@(private = "file")
hold_set_after :: proc(after: int) {
	if !hold_own_blocks() {
		return
	}
	c := hold_chosen()
	blocks := c.document.blocks
	last := len(blocks) - 1
	hand: hold.Block_Kind = c.item.held[hold_session().character].heavy ? .Both : c.result.main == .Left ? .Left : .Right
	if after == 0 {
		blocks[last].kind, blocks[last].sure = hand, 1
		hold_changed(apart = true)
		return
	}
	if blocks[last].kind != .Free {
		// It takes the last third of the piece before, a second at most.
		length := blocks[last].to - blocks[last].from
		if last == 0 || length > .8 {
			next := make([]hold.Block, len(blocks) + 1, context.temp_allocator)
			copy(next, blocks)
			next[last + 1] = blocks[last]
			next[last].to -= min(length / 3, 1)
			next[last + 1].from = next[last].to
			own := make([]hold.Block, len(next), job_allocator(app.hold.shown))
			copy(own, next)
			c.document.blocks = own
			blocks, last = own, last + 1
		}
		blocks[last].kind, blocks[last].sure, blocks[last].ease = .Free, 1, hold.EASE_DEFAULT
	}
	blocks[last].rest = HOLD_AFTERS[after].rest
	hold_changed(apart = true)
}

// All there is to change by hand.
@(private = "file")
hold_fine_panel :: proc() {
	s := &app.hold
	session := hold_session()
	c := hold_chosen()
	if disclosure("hold-adjust-fold", "Move and turn", &s.closed[.Adjust]) {
		hold_adjust_panel()
	}
	if disclosure("hold-block-fold", "This piece", &s.closed[.Hold]) {
		hold_block_panel()
	}
	if disclosure("hold-moves-fold", "Hands and parts that move", &s.closed[.Moves]) {
		hold_moves_panel()
	}
	if disclosure("hold-more-fold", "How it is carried", &s.closed[.More]) {
		hold_more_panel()
		if c.item != nil {
			label("Used at", ui.theme.text, SIZE_SMALL, wrap = .None)
			held := &c.item.held[session.character]
			use := int(held.use)
			names := [hold.Use_Kind]string{.None = "Nowhere", .Shoulder = "Shoulder", .Eyes = "Eyes", .Mouth = "Mouth", .Ear = "Ear", .Chest = "Chest"}
			list: [len(hold.Use_Kind)]string
			for name, k in names {
				list[int(k)] = name
			}
			if choices("hold-use", list[:], &use, 3) {
				hold_prepare(c.which, hold.Use_Kind(use))
			}
		}
	}
	if link("hold-reset-all", "Back to how it was found", size = SIZE_SMALL) {
		c.document^ = hold.Document{main = c.document.main, calm = hold.DOCUMENT_DEFAULT.calm, weight = hold.DOCUMENT_DEFAULT.weight, head = hold.DOCUMENT_DEFAULT.head, hands = c.document.hands}
		s.move = {}
		hold_changed(apart = true)
	}
	if !usecases.hold_from_file(session) && hold_result() != nil {
		hold_save_default()
		if link("hold-save-file", "Save it as an animation file too", size = SIZE_SMALL) {
			hold_save()
		}
		if hovered(clay.ID("hold-save-file")) {
			tooltip(field_text(&s.save), .Mono)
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
			text = "Open an animation."
		case s.button == .Missing:
			text = "Press Add to Movie Maker. Or open an animation."
		case s.button == .Old:
			text = "Press Update in Movie Maker."
		case movie_ready(&s.link) || len(s.entries) > 0:
			text = "Click a character to load it."
		case s.live_text != "":
			text = movie_first_step(&s.link)
		case:
			text = "Open this project in s&box to see its characters. Or open an animation."
		}
		return text, .Info, 0
	}
	if s.adding != nil || s.preparing != nil {
		return "Finding the hand places…", .None, 0
	}
	if session.item_path == "" {
		return usecases.hold_from_file(session) ? "Choose what they hold." : "", .Info, 0
	}
	if s.applying {
		return "Putting it into the movie…", .None, 0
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
	case s.applied:
		return "It is in the movie. Save the movie in s&box.", .Success, marks
	case sdl.GetTicks() < s.kept_till:
		return fmt.tprintf("Kept for %s.", hold_item_name(s.kept)), .Success, marks
	case marks == 1:
		return "1 place is worth a look, marked yellow.", .Warning, marks
	case marks > 1:
		return fmt.tprintf("%d places are worth a look, marked yellow.", marks), .Warning, marks
	case hold_chosen().item != nil && hold_chosen().item.what == .None && len(s.undo) < 2:
		return "Choose what they do with it.", .Info, 0
	case hold_too_short():
		return "This animation is too short to do that in. Choose a longer one, or save it as it is.", .Info, 0
	case usecases.hold_from_file(session):
		return "Drag a hand or the item to change it, then save.", .Info, 0
	}
	return s.button != .Installed ? "Looks good? Press Apply in Movie Maker." : s.live.pending ? "Looks good? Then apply it." : !s.there && s.live_text != "" ? "Change something, or click the character, to show it in s&box." : "Waiting for s&box to show it.", .Info, 0
}

// Whether what they do with it found no room in the animation.
@(private = "file")
hold_too_short :: proc() -> bool {
	c := hold_chosen()
	if c.item == nil {
		return false
	}
	#partial switch c.item.what {
	case .None, .Carry, .Carry_Both:
		return false
	}
	for b in hold_blocks() {
		if b.kind == .Use {
			return false
		}
	}
	return hold_seconds() < 2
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
	was := s.button
	path, changed := movie_project_panel(&s.link, .Hold_Project)
	if changed {
		hold_project_set(path)
	} else if s.button != was {
		s.closed[.Project] = s.button == .Installed
	}
}

@(private = "file")
hold_character_panel :: proc() {
	s := &app.hold
	if job := s.started_from; job != nil && s.folder == job.hold.folder && len(job.hold.clips) > 1 {
		chosen := 0
		for name, i in job.hold.clips {
			if name == job.hold.clip {
				chosen = i
			}
		}
		if picked := movie_clip_list(&s.clip_list, job.hold.clips, chosen); picked >= 0 && s.starting == nil {
			hold_start(job.hold.path, job.hold.clips[picked])
		}
	}
	// Every clip of a file that was looked at would be a row once more.
	session := hold_session()
	alone := session != nil && usecases.hold_from_file(session) && len(s.live.characters) == 0
	if s.root != "" && !alone {
		hold_characters_panel()
	}
}

// s&box's own things that fit a hand.
@(private = "file")
HOLD_OWN := [?][2]string {
	{"Coffee mug", "coffeemug01"}, {"Soda can", "sodacan01"}, {"Wine glass", "wineglass01"}, {"Beer", "beertankard01"}, {"Hot dog", "hotdog01"},
	{"Ice cream", "icecreamcone01"}, {"Chips", "chippacket01"}, {"Newspaper", "newspaper01"}, {"Crowbar", "crowbar01"}, {"Box", "cardboardbox01"},
}

// What they hold, from pictures: used before, in the project, s&box's own.
@(private = "file")
hold_picks_panel :: proc() {
	s := &app.hold
	defer model_thumbs_poll()
	if row() {
		section_label("What do they hold?")
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("hold-choose", "From a file…", enabled = s.adding == nil) || s.adding == nil && act(.Open_Other) {
			if hold_session().item_path == "" {
				s.picking = 0
			}
			dialog_open_file(.Hold_Model)
		}
		act_tip(clay.ID("hold-choose"), .Open_Other, "Any model. You can also drop its file on the window")
		if hold_session().item_path != "" && close_button("hold-picks-close") {
			s.picks = false
		}
	}
	idle := s.adding == nil
	picked := ""
	show :: proc(at: u32, name, path, picture: string) -> bool {
		id := clay.ID("hold-pick", at)
		focused := focusable(id)
		decl := list_row(id, false)
		decl.layout.sizing.height = fixed(44)
		decl.layout.childGap = pxu(SPACE_2)
		if focused {
			decl.border = list_frame(true)
		}
		if clay.UI(id)(decl) {
			model_thumb({path = path, asset = path, name = name, thumb = picture})
			label(elide_middle(name, .Regular, pxu(SIZE_BODY), px(work_dock_width() - 2 * SPACE_3 - 64)), ui.theme.text, wrap = .None)
		}
		return clicked(id) || focused && hold_enter()
	}
	used := false
	for path, i in hold_items_used() {
		if path == "" || app.services.files.kind(path) != .File {
			continue
		}
		if !used {
			used = true
			muted("Used last", SIZE_SMALL)
		}
		if show(u32(i), filepath.stem(path), path, fmt_tprint(path, ".png")) {
			picked = path
		}
	}
	if row := model_list_box(.Hold, ""); row != nil {
		picked = row.path
	}
	if engine, ok := app.engine.?; ok {
		muted("From s&box", SIZE_SMALL)
		for own, i in HOLD_OWN {
			path := fmt.tprintf("%s/addons/citizen/Assets/models/citizen_props/%s.vmdl_c", engine.path, own[1])
			if show(u32(100 + i), own[0], path, fmt_tprint(path, ".png")) {
				picked = path
			}
		}
	}
	if picked != "" && idle {
		hold_use_model(strings.clone(picked, context.temp_allocator), s.picking)
	}
}

@(private = "file")
hold_item_panel :: proc() {
	s := &app.hold
	session := hold_session()
	from_file := usecases.hold_from_file(session)
	if session.item_path == "" {
		if !from_file {
			muted("In Movie Maker, select the item in the scene and press Use selected.", SIZE_SMALL)
		}
		if from_file {
			hold_picks_panel()
		}
		return
	}
	if s.picks {
		hold_picks_panel()
		return
	}
	c := hold_chosen()
	second := hold_has_other()
	alone := session.with == ""
	section_label(second ? "The two items" : "The item")
	for which in 0 ..< (second ? 2 : 1) {
		id := clay.ID("hold-slot", u32(which))
		focused := second && focusable(id)
		if second && (clicked(id) || focused && hold_enter()) {
			focus_on(id)
			hold_choose(which)
		}
		decl := list_row(id, second && c.which == which)
		if focused {
			decl.border = list_frame(true)
		}
		if clay.UI(id)(decl) {
			name := clay.ID("hold-slot-name", u32(which))
			if clay.UI(name)({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
				if room := element_width(name); room > 0 {
					label(elide_middle(hold_item_name(which), .Regular, pxu(SIZE_BODY), room), ui.theme.text, wrap = .None)
				}
			}
			if from_file && link("hold-change", "Change…", u32(which), size = SIZE_SMALL) && s.adding == nil {
				hold_pick_item(which)
			}
			if which == 1 && remove_button("hold-remove-other", what = "Take it out of the hand") {
				hold_remove_other()
				return
			}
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
	} else if !second && from_file && link("hold-second", "Something in the other hand too…", size = SIZE_SMALL) && s.adding == nil {
		hold_pick_item(1)
	}
}

// ---- this hold, adjust, more ------------------------------------------------------------------

@(private = "file")
hold_block_panel :: proc() {
	blocks := hold_blocks()
	if len(blocks) == 0 {
		muted(app.hold.error == "" ? "Working…" : "The pieces show here once the item fits.", SIZE_SMALL)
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
	_ = choices("hold-kind", names[:], &chosen, 3)
	if chosen != was {
		hold_set_kind(HOLD_KINDS[chosen])
		return
	}
	if blocks[i].kind == .Free {
		label("The item then", ui.theme.text, SIZE_SMALL, wrap = .None)
		rest := int(blocks[i].rest)
		rests: [len(hold.Rest)]string
		for name, r in HOLD_REST_NAMES {
			rests[int(r)] = name
		}
		_ = choices("hold-rest", rests[:], &rest, 3)
		if rest != int(blocks[i].rest) {
			hold_set_rest(hold.Rest(rest))
			return
		}
	}
	ease := blocks[i].ease
	if scrub("hold-ease", "Change takes (s)", &ease, .01, 0, 1.5) && hold_own_blocks() {
		hold_chosen().document.blocks[i].ease = ease
		hold_changed()
	}
	hold_tip("hold-ease", "How long it takes to get from the piece before into this one.", slider = true)
	if row() {
		if button("hold-split", "Split here", enabled = hold_can_split()) {
			hold_split()
		}
		if button("hold-remove", "Remove this piece", enabled = len(blocks) > 1) {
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
	_ = choices("hold-part", {"Item", "Left hand", "Right hand"}, &s.part)
	_ = choices("hold-scope", {"Always", "This piece", "This moment"}, &s.scope)
	_ = choices("hold-handle", {"Move", "Turn"}, &s.turn)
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
		label("Trigger finger", ui.theme.text, SIZE_SMALL, wrap = .None)
		trigger := int(now.trigger)
		if choices("hold-trigger", {"Automatic", "On the trigger", "Along the side"}, &trigger) {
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
	closed := !open^
	shown := disclosure(id, text, &closed, remember = false)
	open^ = !closed
	return shown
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
