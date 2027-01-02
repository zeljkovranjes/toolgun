package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"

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

// docked: in a dock of its own, as high as the window.
anim_clips_panel :: proc(docked: bool) {
	s := &app.anim_check
	t := ui.theme
	clips := anim_session().source.clips
	if row() {
		_ = segmented("anim-problems", {"All", "Problems"}, &s.problems)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if link("anim-add-clips", "Add clips…", size = SIZE_SMALL) {
			dialog_open_file(.Anim_Check_Clips, many = true)
		}
		if hovered(clay.ID("anim-add-clips")) {
			tooltip("Clips for this model from other files. Or drop them on the list.", .Regular)
		}
	}
	list := clay.ID("anim-clips")
	if field("anim-filter", &s.filter, "Filter clips", path = true) {
		if data := clay.GetScrollContainerData(list); data.found {
			data.scrollPosition.y = 0
		}
	}
	needle := strings.to_lower(strings.trim_space(field_text(&s.filter)), context.temp_allocator)
	shown := make([dynamic]int, context.temp_allocator)
	at := -1
	for clip in s.order {
		if s.problems == 1 && s.counts[clip].faults + s.counts[clip].warnings == 0 {
			continue
		}
		if needle != "" && !strings.contains(strings.to_lower(clips[clip].name, context.temp_allocator), needle) {
			continue
		}
		if clip == s.clip {
			at = len(shown)
		}
		append(&shown, clip)
	}
	if s.checking != nil {
		progress_bar(sync.atomic_load(&s.checking.anim.done) * 1000 / max(len(clips), 1))
	}
	height := docked ? grow() : fixed(132)
	focused, moved := list_keys(list, &at, len(shown))
	if moved && at >= 0 {
		s.chosen, s.reveal = true, true
		anim_choose_clip(shown[at])
	}
	if clay.UI(list)({
		layout = {sizing = {grow(), height}, layoutDirection = .TopToBottom},
		backgroundColor = ui.dragging && hovered(list) ? t.selection : {},
		border = focused ? list_frame(true) : {},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if s.reveal && at >= 0 {
			s.reveal = false
			browser_reveal(list, at, ROW_HEIGHT)
		}
		first, last := browser_visible(list, len(shown), px(ROW_HEIGHT))
		browser_skip_rows(first, px(ROW_HEIGHT))
		room := (docked ? f32(LIST_WIDTH) : f32(PANEL_MIN)) - 2 * SPACE_3 - 96
		for clip in shown[first:last] {
			id := clay.ID("anim-clip", u32(clip))
			if clicked(id) {
				s.chosen = true
				focus_on(list)
				anim_choose_clip(clip)
			}
			count := s.counts[clip]
			row, known := anim_row(clip)
			if clay.UI(id)(mesh_row(id, clip == s.clip)) {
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
				name := elide_middle(clips[clip].name, .Regular, pxu(SIZE_SMALL), px(room))
				label(name, t.text, SIZE_SMALL, wrap = .None)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if count.faults + count.warnings > 0 {
					label(fmt.tprint(count.faults > 0 ? count.faults : count.warnings), count.faults > 0 ? t.text : t.text_muted, SIZE_SMALL, .Semibold, .None)
				}
				if known && row.note == "" {
					if clay.UI()({layout = {sizing = {fixed(38), fit()}, childAlignment = {x = .Right}}}) {
						label(fmt.tprintf("%.1f s", row.length), t.text_muted, SIZE_SMALL, .Regular, .None)
					}
				}
				if hovered(id) {
					switch {
					case known && row.note != "":
						tooltip(row.note, .Regular)
					case name != clips[clip].name:
						tooltip(clips[clip].name, .Regular)
					case count.faults > 0 && count.warnings > 0:
						tooltip(fmt.tprintf("%s, %s", presenters.plural(count.faults, "fault", "faults"), presenters.plural(count.warnings, "warning", "warnings")), .Regular)
					}
				}
			}
		}
		browser_skip_rows(len(shown) - last, px(ROW_HEIGHT))
		if len(shown) == 0 {
			muted(len(clips) == 0 ? "The model has no clips. Add some." : s.checking != nil && s.problems == 1 ? "Nothing wrong so far" : "No clips here", SIZE_SMALL)
		}
	}
}

// ---- what is wrong ----------------------------------------------------------------------------

// Findings of one kind listed one by one; more are one line until it is opened.
@(private = "file")
MANY :: 8

@(private = "file")
SIDE_WIDTH :: PANEL_MIN

anim_side :: proc(docked: bool) {
	s := &app.anim_check
	if side_panel("anim-side") {
		if side_scroll("anim-settings") {
			if !docked && disclosure("anim-clips-section", "Clips", &s.closed.clips) {
				anim_clips_panel(false)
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
			if s.acts.open == .None {
				foot_state(busy = s.checking != nil || s.bodying != nil)
			}
			if s.changed {
				if main_button("anim-again", "Check again") {
					anim_check_again()
				}
			} else {
				anim_actions()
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
	if row() {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			label(elide(name, .Semibold, pxu(SIZE_BODY), px(SIDE_WIDTH - 2 * SPACE_2 - 40)), t.text, SIZE_BODY, .Semibold, .None)
		}
	}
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
		label(elide(presenters.anim_group_text(kind, count, parts[0], len(parts)), .Regular, pxu(SIZE_SMALL), px(SIDE_WIDTH - 2 * SPACE_2 - 44)), t.text, SIZE_SMALL, wrap = .None)
	}
	if !open {
		return
	}
	for f, i in found {
		if f.kind == kind {
			anim_finding_row(f, i, anim_fps(), 18)
		}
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
			room := px(SIDE_WIDTH - 2 * SPACE_2 - 3 * SPACE_1 - 12 - inset)
			label(break_long_words(presenters.anim_finding_text(f, fps), .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL)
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
		if clay.UI()({layout = {sizing = {fixed(32), fit()}}}) {
			label(unit, t.text_muted, SIZE_SMALL, wrap = .None)
		}
	}
	return
}
