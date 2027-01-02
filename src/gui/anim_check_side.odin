package main

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Animation check window's lists: the clips, and for the chosen one what is
// wrong, what its limbs do and the limits it is held to.

// A finding chosen in words or on the timeline: it is marked on the model, which
// goes to its worst moment.
anim_select :: proc(index: int) {
	s := &app.anim_check
	found := anim_findings(s.clip)
	if index < 0 || index >= len(found) {
		return
	}
	s.finding, s.limb, s.reveal_finding = index, -1, true
	s.spread += {found[index].kind}
	anim_go_to(found[index])
}

@(private = "file")
anim_dot :: proc(color: clay.Color, filled := true) {
	if clay.UI()({
		layout = {sizing = {fixed(8), fixed(8)}},
		backgroundColor = filled ? color : {},
		cornerRadius = clay.CornerRadiusAll(px(4)),
		border = filled ? {} : {color = color, width = clay.BorderOutside(1)},
	}) {}
}

// ---- the clips --------------------------------------------------------------------------------

// Every clip, the worst first, with its mark and how many things it has.
anim_clips_panel :: proc() {
	s := &app.anim_check
	t := ui.theme
	clips := anim_session().source.clips
	if row() {
		_ = segmented("anim-problems", {"Clips", "Problems"}, &s.problems)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("anim-add-clips", "Add clips…", size = SIZE_SMALL) {
			dialog_open_file(.Anim_Check_Clips, many = true)
		}
		if hovered(clay.ID("anim-add-clips")) {
			tooltip("Clips for this model from other files. Or drop them on the list.", .Regular)
		}
	}
	if s.problems == 1 {
		anim_problems_panel()
		return
	}
	at := -1
	for clip, i in s.order {
		if clip == s.clip {
			at = i
			break
		}
	}
	of := List_Of {
		count = len(s.order),
		version = u64(s.ordered),
		name = proc(_: rawptr, i: int) -> string {return anim_session().source.clips[app.anim_check.order[i]].name},
		one = "clip", many = "clips",
	}
	if len(clips) == 0 {
		muted("The model has no clips. Add some.", SIZE_SMALL)
		return
	}
	if s.reveal {
		s.reveal, s.list.reveal = false, true
	}
	v, open := list_open("anim-clip", &s.list, of, &at)
	if !open {
		return
	}
	cut := list_shared_start(&of)
	for i in v.rows {
		if list_entry(&v, i) {
			clip := s.order[i]
			count := s.counts[clip]
			row, known := anim_row(clip)
			switch {
			case !known, row.note != "":
				anim_dot(t.text_muted, false)
			case count.faults > 0:
				anim_dot(t.error)
			case count.warnings > 0:
				anim_dot(t.warning)
			case:
				anim_dot(t.success)
			}
			list_name(&v, i, clips[clip].name[cut:])
			if count.faults + count.warnings > 0 {
				label(fmt.tprint(count.faults > 0 ? count.faults : count.warnings), count.faults > 0 ? t.text : t.text_muted, SIZE_SMALL, .Semibold, .None)
			}
			if clay.UI()({layout = {sizing = {fixed(38), fit()}, childAlignment = {x = .Right}}}) {
				label(known && row.note == "" ? fmt.tprintf("%.1f s", row.length) : "", t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if known && row.note != "" && hovered(clay.ID("anim-clip", u32(i) + 1)) {
				tooltip(row.note, .Regular)
			}
		}
	}
	list_shut(&v)
	if list_chosen(&v, &at) {
		s.chosen = true
		anim_choose_clip(s.order[at])
	}
}

// Everything that is wrong in all clips, by what it is, the worst first.
@(private = "file")
anim_finds_make :: proc() {
	s := &app.anim_check
	of := [2]int{s.counted, s.ordered}
	// It holds still under the pointer while clips are checked.
	if s.finds_of == of || s.checking != nil && len(s.finds) > 0 && hovered(clay.ID("anim-problem")) {
		return
	}
	s.finds_of = of
	clear(&s.finds)
	for clip in s.order {
		if s.counts[clip].faults + s.counts[clip].warnings == 0 {
			continue
		}
		for f, k in anim_findings(clip) {
			if f.severity != .Note {
				append(&s.finds, Anim_Find{clip, k, f.kind})
			}
		}
	}
	slice.stable_sort_by(s.finds[:], proc(a, b: Anim_Find) -> bool {return a.kind < b.kind})
}

@(private = "file")
anim_find_of :: proc(i: int) -> domain.Anim_Finding {
	find := app.anim_check.finds[i]
	found := anim_findings(find.clip)
	return find.index < len(found) ? found[find.index] : {}
}

@(private = "file")
anim_problems_panel :: proc() {
	s := &app.anim_check
	anim_finds_make()
	if len(s.finds) == 0 {
		if s.checking == nil {
			severity(.Success, "Nothing wrong", SIZE_SMALL)
		}
		return
	}
	at := -1
	for f, i in s.finds {
		if f.clip == s.clip && f.index == s.finding {
			at = i
			break
		}
	}
	of := List_Of {
		count = len(s.finds), version = u64(s.finds_of[0] + s.finds_of[1]),
		name = proc(_: rawptr, i: int) -> string {return anim_session().source.clips[app.anim_check.finds[i].clip].name},
		group = proc(_: rawptr, i: int) -> string {return presenters.ANIM_KIND_HEADS[app.anim_check.finds[i].kind]},
		head = anim_problem_head,
		one = "problem", many = "problems", height = 36,
	}
	v, open := list_open("anim-problem", &s.find_list, of, &at)
	if !open {
		return
	}
	t := ui.theme
	cut := list_shared_start(&of)
	for i in v.rows {
		if list_entry(&v, i) {
			f := anim_find_of(int(i))
			anim_dot(anim_color(f.severity))
			name := anim_session().source.clips[s.finds[i].clip].name
			if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
				room := px(LIST_WIDTH - 2 * SPACE_3 - 32)
				label(elide_middle(name[cut:], .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL, wrap = .None)
				short := presenters.anim_finding_short(f, anim_row_fps(s.finds[i].clip))
				label(elide(short, .Regular, pxu(SIZE_SMALL), room), t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if hovered(clay.ID("anim-problem", u32(i) + 1)) {
				tooltip(fmt_tprint(name, ": ", presenters.anim_finding_said(f, anim_row_fps(s.finds[i].clip))), .Regular)
			}
		}
	}
	list_shut(&v)
	if list_chosen(&v, &at) && at >= 0 {
		anim_find_show(s.finds[at])
	}
}

@(private = "file")
anim_row_fps :: proc(clip: int) -> f32 {
	row, known := anim_row(clip)
	return known ? row.fps : 30
}

@(private = "file")
anim_find_show :: proc(f: Anim_Find) {
	s := &app.anim_check
	if s.clip != f.clip {
		anim_choose_clip(f.clip)
	}
	anim_select(f.index)
}

// The next thing that is wrong, in this clip or in one after it.
anim_next_text :: proc() -> string {
	s := &app.anim_check
	anim_finds_make()
	for f, i in s.finds {
		if f.clip == s.clip && f.index == s.finding {
			return fmt.tprintf("Next problem (%d of %d)", i + 1, len(s.finds))
		}
	}
	return fmt.tprintf("Show the problems (%d)", len(s.finds))
}

// by is 1 for the next one and -1 for the one before.
anim_next_problem :: proc(by := 1) {
	s := &app.anim_check
	anim_finds_make()
	n := len(s.finds)
	if n == 0 {
		return
	}
	next := by > 0 ? 0 : n - 1
	for f, i in s.finds {
		if f.clip == s.clip && f.index == s.finding {
			next = (i + by + n) % n
			break
		}
	}
	anim_find_show(s.finds[next])
}

// At the right of a kind: every one of them is meant.
@(private = "file")
anim_problem_head :: proc(_: rawptr, first: int) {
	s := &app.anim_check
	kind := s.finds[first].kind
	names := make([dynamic]string, context.temp_allocator)
	last := -1
	for f in s.finds {
		if f.kind == kind && f.clip != last {
			last = f.clip
			append(&names, anim_session().source.clips[f.clip].name)
		}
	}
	if link("anim-meant-all", len(names) == 1 ? "Meant" : fmt.tprintf("Meant in all %d", len(names)), u32(kind), SIZE_SMALL) {
		changes := make([]usecases.Anim_Change, len(names), context.temp_allocator)
		for name, i in names {
			changes[i] = usecases.Anim_Meant{name, kind, true}
		}
		anim_say(..changes)
	}
	if hovered(clay.ID("anim-meant-all", u32(kind))) {
		tooltip(len(s.find_list.filter.text) > 0 ? "It is supposed to be like this: leaves it out in all these clips from now on, those the search hides too. Undo brings it back." : "It is supposed to be like this: leaves it out in these clips from now on. Undo brings it back.", .Regular)
	}
}

// ---- what is wrong ----------------------------------------------------------------------------

// Findings of one kind listed one by one; more are one line until it is opened.
@(private = "file")
MANY :: 8
@(private = "file")
MANY_SHOWN :: 40

anim_side :: proc(docked: bool) {
	s := &app.anim_check
	if side_panel("anim-side") {
		if side_page("anim-clips-page", "Clips") {
			anim_clips_panel()
		} else if side_scroll("anim-settings") {
			if !docked {
				name := fmt.tprint(len(s.order))
				for clip, i in s.order {
					if clip == s.clip {
						name = fmt.tprintf("%s, %d of %d", anim_session().source.clips[clip].name, i + 1, len(s.order))
					}
				}
				if step := side_page_row("anim-clips-page", "Clips", name); step != 0 {
					for clip, i in s.order {
						if clip == s.clip {
							anim_choose_clip(s.order[clamp(i + step, 0, len(s.order) - 1)])
							break
						}
					}
				}
			}
			if s.acts.open != .None {
				anim_act_panel()
			}
			anim_findings_panel()
			if disclosure("anim-body", "What its limbs do", &s.closed.body) {
				anim_body_panel()
			}
			if disclosure("anim-limits", "Limits", &s.closed.limits) {
				anim_limits_panel()
			}
		}
		if side_foot() {
			if s.acts.open != .None && !s.changed {
				anim_act_foot()
			} else {
				foot_state(busy = s.checking != nil || s.bodying != nil)
			}
			if s.changed {
				if main_button("anim-again", "Check again") {
					anim_check_again()
				}
			} else if s.acts.open == .None {
				anim_actions()
				wrong := 0
				for c in s.counts {
					wrong += c.faults + c.warnings
				}
				if wrong > 0 && main_button("anim-next", anim_next_text(), enabled = s.checking == nil) {
					anim_next_problem()
				}
			}
		}
	}
}

@(private = "file")
anim_findings_panel :: proc() {
	s := &app.anim_check
	t := ui.theme
	session := anim_session()
	if s.clip < 0 {
		return
	}
	name := session.source.clips[s.clip].name
	label(elide_middle(strings.contains_rune(name, '|') ? name[strings.last_index_byte(name, '|') + 1:] : name, .Semibold, pxu(SIZE_BODY), px(work_dock_width() - 2 * SPACE_3)), t.text, SIZE_BODY, .Semibold, .None)
	checked, known := anim_row(s.clip)
	if !known {
		muted("Not checked yet", SIZE_SMALL)
		return
	}
	if checked.note != "" {
		muted(checked.note, SIZE_SMALL)
		return
	}
	found := anim_findings(s.clip)
	counts: [domain.Anim_Kind]int
	for f in found {
		counts[f.kind] += 1
	}
	if len(found) == 0 {
		severity(.Success, "Nothing wrong", SIZE_SMALL)
	}
	if column(2) {
		told: bit_set[domain.Anim_Kind]
		for f, i in found {
			if counts[f.kind] > MANY {
				if f.kind in told {
					continue
				}
				told += {f.kind}
				anim_group(f.kind, found, counts[f.kind])
				continue
			}
			anim_finding_row(f, i, checked.fps, 0)
		}
	}
	for kind in anim_meant(name) {
		if row() {
			label(fmt.tprintf("Meant: %s", presenters.ANIM_KIND_NAMES[kind]), t.text_muted, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("anim-not-meant", "Check it", index = u32(kind), size = SIZE_SMALL) {
				anim_say(usecases.Anim_Meant{name, kind, false})
			}
		}
	}
}

// Many findings of a kind: one line, and under it each of them when it is open.
@(private = "file")
anim_group :: proc(kind: domain.Anim_Kind, found: []domain.Anim_Finding, count: int) {
	s := &app.anim_check
	t := ui.theme
	parts := make([dynamic]string, context.temp_allocator)
	worst := domain.Anim_Severity.Note
	each: for f in found {
		if f.kind != kind {
			continue
		}
		worst = max(worst, f.severity)
		for p in parts {
			if p == f.part {
				continue each
			}
		}
		append(&parts, f.part)
	}
	id := clay.ID("anim-group", u32(kind))
	open := kind in s.spread
	if clicked(id) {
		s.spread ~= {kind}
	}
	if clay.UI(id)(mesh_row(id, false)) {
		rail_icon(open ? .Down : .Right, t.text_muted, 10)
		anim_dot(anim_color(worst))
		label(elide(presenters.anim_group_text(kind, count, parts[0], len(parts)), .Regular, pxu(SIZE_SMALL), px(work_dock_width() - 2 * SPACE_3 - 44)), t.text, SIZE_SMALL, wrap = .None)
	}
	if !open {
		return
	}
	// Forty at a time: a clip can have thousands of one kind.
	shown, most := 0, s.more[kind] + MANY_SHOWN
	for f, i in found {
		if f.kind == kind && (shown < most || i == s.finding) {
			anim_finding_row(f, i, anim_fps(), 18)
			shown += 1
		}
	}
	if count > shown && link("anim-more", fmt.tprintf("%d more", count - shown), u32(kind), SIZE_SMALL) {
		s.more[kind] += MANY_SHOWN
	}
}

@(private = "file")
anim_finding_row :: proc(f: domain.Anim_Finding, index: int, fps, inset: f32) {
	s := &app.anim_check
	t := ui.theme
	id := clay.ID("anim-finding", u32(index))
	chosen := index == s.finding
	if clicked(id) {
		if chosen {
			s.finding = -1
		} else {
			anim_select(index)
			s.reveal_finding = false
		}
	}
	if chosen && s.reveal_finding {
		s.reveal_finding = !mesh_reveal(clay.ID("anim-settings"), id)
	}
	d := list_row(id, chosen)
	d.layout.padding = {pxu(SPACE_1 + inset), pxu(SPACE_1), pxu(2), pxu(2)}
	d.layout.childAlignment = {y = .Top}
	if clay.UI(id)(d) {
		if clay.UI()({layout = {padding = {top = pxu(4)}}}) {
			anim_dot(anim_color(f.severity))
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			room := px(work_dock_width() - 2 * SPACE_3 - 3 * SPACE_1 - 12 - inset)
			text := presenters.anim_finding_said(f, fps)
			if chosen {
				label(break_long_words(text, .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL)
			} else {
				label(elide(inset > 0 ? presenters.anim_finding_short(f, fps) : presenters.anim_finding_line(f, fps), .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL, wrap = .None)
				if hovered(id) {
					tooltip(text, .Regular)
				}
			}
		}
	}
	if !chosen {
		return
	}
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {left = pxu(SPACE_1 + inset + 14), bottom = pxu(SPACE_1)}, childGap = pxu(SPACE_3)}}) {
		// It is there already, unless the playhead was moved since.
		if fps > 0 && abs(s.time - f.frame / fps) > .001 {
			if link("anim-go", "Go to it", size = SIZE_SMALL) {
				anim_go_to(f)
			}
		}
		if link("anim-meant", "This is meant", size = SIZE_SMALL) {
			anim_say(usecases.Anim_Meant{f.clip, f.kind, true})
		}
		if hovered(clay.ID("anim-meant")) {
			tooltip(fmt.tprintf("Leaves out \"%s\" in this clip from now on. Kept beside the model.", presenters.ANIM_KIND_NAMES[f.kind]), .Regular)
		}
	}
}

// ---- what the limbs do, and the limits --------------------------------------------------------

@(private = "file")
ANIM_USE_NAMES := [usecases.Anim_Use]string{.Stands = "Stands", .Holds = "Holds", .Neither = "Neither"}

@(private = "file")
anim_body_panel :: proc() {
	s := &app.anim_check
	t := ui.theme
	body := anim_session().body
	if column(2) {
		for limb, i in body.profile.limbs {
			bone := domain.anim_limb_bone(body, i)
			if bone < 0 {
				continue
			}
			use := usecases.Anim_Use.Neither
			for foot in body.feet {
				if foot.limb == i {
					use = .Stands
				}
			}
			for hand in body.hands {
				if hand.limb == i {
					use = .Holds
				}
			}
			id := clay.ID("anim-limb", u32(i))
			if clicked(id) {
				s.limb = s.limb == i ? -1 : i
				s.finding = -1
			}
			if clay.UI(id)(mesh_row(id, i == s.limb)) {
				label(limb.slot, t.text, SIZE_SMALL, wrap = .None)
				label(elide(body.skeleton.bones[bone].name, .Regular, pxu(SIZE_SMALL), px(120)), t.text_muted, SIZE_SMALL, wrap = .None)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if i != s.limb {
					label(ANIM_USE_NAMES[use], t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
			if i != s.limb {
				continue
			}
			at := int(use)
			if choices("anim-use", {"Stands", "Holds", "Neither"}, &at, enabled = s.bodying == nil) {
				bones := make([]string, len(limb.chain.bones), context.temp_allocator)
				for b, k in limb.chain.bones {
					bones[k] = body.skeleton.bones[b].name
				}
				anim_say(usecases.Anim_Limb_Use{body.skeleton.bones[bone].name, bones, usecases.Anim_Use(at)})
			}
		}
	}
	if anim_number("anim-kilos", "Weight", "kg", &s.kilos, body.kilos) {
		v, _ := strconv.parse_f32(strings.trim_space(field_text(&s.kilos)))
		anim_say(usecases.Anim_Kilos(v))
	}
}

@(private = "file")
anim_limits_panel :: proc() {
	s := &app.anim_check
	usual := usecases.anim_usual_limits(anim_session().body)
	for name, kind in presenters.ANIM_LIMIT_NAMES {
		if anim_number(fmt.tprintf("anim-limit-%d", int(kind)), name[0], name[1], &s.limits[kind], usual[kind]) {
			v, _ := strconv.parse_f32(strings.trim_space(field_text(&s.limits[kind])))
			anim_say(usecases.Anim_Limit{kind, v})
		}
	}
}

// A number of the user's own, or empty for the one shown in its place. True once
// it is typed: on Enter, or when the field is left.
@(private = "file")
anim_number :: proc(id, name, unit: string, f: ^Field, usual: f32) -> (taken: bool) {
	s := &app.anim_check
	t := ui.theme
	eid := clay.ID(id)
	text := strings.trim_space(field_text(f))
	v, ok := strconv.parse_f32(text)
	invalid := text != "" && (!ok || v <= 0)
	if row() {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(name, t.text, SIZE_SMALL, wrap = .None)
		}
		enter := ui.focus == eid.id && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER))
		if field(id, f, usual >= 10 ? fmt.tprintf("%.0f", usual) : fmt.tprintf("%.2g", usual), invalid = invalid, width = NUMBER_WIDTH) {
			s.typed = eid.id
		} else if s.typed == eid.id && (enter || ui.focus != eid.id) {
			s.typed = 0
			taken = !invalid
		}
		if clay.UI()({layout = {sizing = {fixed(48), fit()}}}) {
			label(unit, t.text_muted, SIZE_SMALL, wrap = .None)
		}
	}
	return
}
