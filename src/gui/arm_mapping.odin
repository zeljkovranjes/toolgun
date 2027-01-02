package main

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../usecases"
import clay "../vendor/clay"

// The mapping popup: per hand its wrist and arm bones, its digits with their
// joints, metacarpal and tip, extra digits, the palm's directions given by
// hand, and saving the mapping for every rig of this skeleton. What it makes
// goes through the use case that reads a request's mapping by bone names, so
// detection's review and issues show as the conversion will see them.

@(private = "file")
Edit_Digit :: struct {
	closed:     bool,
	role:       domain.Digit_Role,
	slot:       Field,
	segments:   [dynamic]string,
	metacarpal: string,
	tip:        string,
}

@(private = "file")
Edit_Hand :: struct {
	present:   bool,
	wrist:     string,
	clavicle:  string,
	upper_arm: string,
	forearm:   string,
	helpers:   []string,
	digits:    [dynamic]Edit_Digit,
	// Palm directions given by hand: forward then dorsal, X, Y and Z.
	palm_on:   bool,
	palm:      [6]Field,
}

@(private = "file")
Mapping_Popup :: struct {
	open:    bool,
	// The rig: -1 for the target, else a source file.
	file:    int,
	arena:   virtual.Arena,
	hands:   [domain.Hand_Side]Edit_Hand,
	// The mapping the edits make, made again when they change.
	dirty:   bool,
	made:    domain.Hand_Mapping,
	error:   string,
	// The bone picker open: the value it sets and whether None is allowed.
	picker:  u32,
	value:   ^string,
	optional: bool,
	filter:  Field,
	pick:    int,
	reveal:  bool,
	saving:  ^Job,
	saved:   string,
	save_error: string,
}

@(private = "file")
popup: Mapping_Popup

arm_mapping_release :: proc() {
	job_drop(&popup.saving)
	virtual.arena_destroy(&popup.arena)
	popup = {}
}

arm_mapping_shown :: proc() -> bool {
	return popup.open
}

arm_mapping_busy :: proc() -> bool {
	return jobs_busy(popup.saving)
}

@(private = "file")
popup_rig :: proc() -> (rig: domain.Arm_Skeleton, mapping: domain.Hand_Mapping, palms: domain.Palm_Frames, ok: bool) {
	s := &app.arm
	if popup.file < 0 {
		target := arm_target_of()
		if target == nil {
			return
		}
		return target.rig, arm_target_mapping(), target.palms, true
	}
	source := arm_source_of(popup.file)
	if source == nil {
		return
	}
	return source.rig, arm_file_mapping(popup.file), s.files[popup.file].edit.palms, true
}

// Opens the popup on a rig: -1 for the target, else a source file.
arm_mapping_open :: proc(file: int) {
	popup.file = file
	rig, mapping, palms, ok := popup_rig()
	if !ok {
		return
	}
	virtual.arena_free_all(&popup.arena)
	context.allocator = virtual.arena_allocator(&popup.arena)
	popup.hands = {}
	edit := file < 0 ? &app.arm.target_edit : &app.arm.files[file].edit
	if file >= 0 {
		if source := arm_source_of(file); source != nil {
			for side in domain.Hand_Side {
				if _, given := edit.palms[side].?; !given {
					palms[side] = source.palms[side]
				}
			}
		}
	}
	// Their names are the rig's, which can be read again meanwhile.
	for h in arm_clone_hands(usecases.arm_mapping_names(rig, mapping, context.temp_allocator)) {
		e := &popup.hands[h.side]
		e.present = true
		e.wrist, e.clavicle, e.upper_arm, e.forearm = h.wrist, h.clavicle, h.upper_arm, h.forearm
		e.helpers = h.helpers
		e.digits = make([dynamic]Edit_Digit)
		for d in h.digits {
			nd := Edit_Digit{role = d.role, metacarpal = d.metacarpal, tip = d.tip}
			nd.segments = make([dynamic]string)
			append(&nd.segments, ..d.segments)
			field_set(&nd.slot, d.extra_slot)
			append(&e.digits, nd)
		}
	}
	for side in domain.Hand_Side {
		e := &popup.hands[side]
		forward, dorsal := [3]f32{1, 0, 0}, [3]f32{0, 0, 1}
		if q, given := palms[side].?; given {
			e.palm_on = true
			forward, dorsal = domain.arm_rotate(q, {1, 0, 0}), domain.arm_rotate(q, {0, 0, 1})
		}
		for k in 0 ..< 3 {
			field_set(&e.palm[k], fmt.tprintf("%.3g", forward[k]))
			field_set(&e.palm[k + 3], fmt.tprintf("%.3g", dorsal[k]))
		}
	}
	popup.open, popup.dirty, popup.picker = true, true, 0
	popup.saved, popup.save_error = "", ""
	windows[.Arm].again = true
}

// A bone's name in the popup's own memory.
@(private = "file")
popup_text :: proc(name: string) -> string {
	return strings.clone(name, virtual.arena_allocator(&popup.arena))
}

@(private = "file")
popup_close :: proc() {
	popup.open, popup.picker = false, 0
	windows[.Arm].again = true
}

// The edits as the request's hands and palm frames; why palm directions
// cannot make a frame.
@(private = "file")
popup_hands :: proc(allocator := context.temp_allocator) -> (hands: []usecases.Arm_Named_Hand, palms: domain.Palm_Frames, palm_error: string) {
	context.allocator = allocator
	out := make([dynamic]usecases.Arm_Named_Hand)
	for &e, side in popup.hands {
		if !e.present {
			continue
		}
		h := usecases.Arm_Named_Hand{side = side, wrist = e.wrist, clavicle = e.clavicle, upper_arm = e.upper_arm, forearm = e.forearm, helpers = e.helpers}
		digits := make([]usecases.Arm_Named_Digit, len(e.digits))
		for &d, k in e.digits {
			digits[k] = {role = d.role, segments = d.segments[:], metacarpal = d.metacarpal, tip = d.tip, extra_slot = strings.trim_space(field_text(&d.slot))}
		}
		h.digits = digits
		append(&out, h)
		if e.palm_on {
			v: [6]f32
			good := true
			for k in 0 ..< 6 {
				n, ok := strconv.parse_f32(strings.trim_space(field_text(&e.palm[k])))
				v[k] = n
				good &&= ok
			}
			q, ok := domain.arm_palm_frame({v[0], v[1], v[2]}, {v[3], v[4], v[5]})
			if !good || !ok {
				palm_error = fmt.tprintf("%s palm: Forward and Back have to be numbers, not all 0 and not the same way.", domain.HAND_SIDE_NAMES[side])
			} else {
				palms[side] = q
			}
		}
	}
	return out[:], palms, palm_error
}

arm_mapping_poll :: proc() {
	if popup.saving != nil && job_done(popup.saving) {
		job := popup.saving
		popup.saving = nil
		if job.ok {
			popup.saved = strings.clone(job.arm.saved, virtual.arena_allocator(&popup.arena))
			popup_apply(true)
		} else {
			popup.save_error = strings.clone(job.error, virtual.arena_allocator(&popup.arena))
		}
		job_drop(&job)
	}
	if !popup.open || !popup.dirty {
		return
	}
	popup.dirty = false
	rig, _, _, ok := popup_rig()
	if !ok {
		popup_close()
		return
	}
	hands, _, _ := popup_hands()
	popup.made, popup.error = usecases.arm_mapping_from_names(rig, hands, virtual.arena_allocator(&popup.arena))
}

// Uses the edits for this conversion; saved says they are the rig's preset.
@(private = "file")
popup_apply :: proc(saved: bool) {
	rig, _, _, ok := popup_rig()
	if !ok {
		return
	}
	hands, palms, _ := popup_hands()
	edit := popup.file < 0 ? &app.arm.target_edit : &app.arm.files[popup.file].edit
	arm_edit_set(edit, rig, hands, palms, saved)
}

@(private = "file")
popup_save :: proc() {
	rig, _, _, ok := popup_rig()
	if !ok || popup.saving != nil || popup.error != "" {
		return
	}
	hands, palms, _ := popup_hands()
	job := job_new(.Arm_Save_Mapping)
	allocator := job_allocator(job)
	job.arm.rig = rig
	job.arm.palms = palms
	// Bone names become indices, but extra slot names are kept as strings.
	// They must outlive edits to the popup and even the window itself.
	for h in hands {
		for &d in h.digits {
			d.extra_slot = job_text(job, d.extra_slot)
		}
	}
	job.arm.mapping, _ = usecases.arm_mapping_from_names(rig, hands, allocator)
	popup.saved, popup.save_error = "", ""
	reads := popup.file < 0 ? app.arm.target : app.arm.files[popup.file].job
	popup.saving = job_go_reading(job, reads)
}

arm_mapping_popup :: proc() {
	if !popup.open {
		return
	}
	t := ui.theme
	rig, _, _, ok := popup_rig()
	if !ok {
		popup_close()
		return
	}
	if _, go := under(popup.picker != 0 || popup.saving != nil); go {
		if key_pressed(sdl.K_ESCAPE) {
			popup_close()
			return
		}
		name := popup.file < 0 ? fmt.tprintf("Your arms: %s", filepath.base(app.arm.target_path)) : fmt.tprintf("The clips: %s", filepath.base(app.arm.files[popup.file].path))
		_, _, palm_error := popup_hands()
		if clay.UI(clay.ID("arm-mapping-overlay"))({
			layout = {sizing = {grow(), grow()}, padding = pad(SPACE_3, SPACE_3)},
			floating = {attachTo = .Root, zIndex = 50},
			backgroundColor = t.background,
		}) {
			if clay.UI(clay.ID("arm-mapping"))({
				layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
				backgroundColor = t.surface,
				border = {color = t.divider, width = clay.BorderOutside(1)},
			}) {
				if clay.UI()({
					layout = {sizing = {grow(), fixed(36)}, padding = pad(SPACE_3, 0), childGap = pxu(SPACE_3), childAlignment = {y = .Center}},
					border = {color = t.divider, width = {bottom = 1}},
				}) {
					heading("Bones of the hands")
					if clay.UI()({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
						label(elide(name, .Regular, pxu(SIZE_SMALL), ui.width - px(396), from_start = true), t.text_muted, SIZE_SMALL, .Regular, .None)
					}
					label(fmt.tprintf("%d bones", len(rig.bones)), t.text_muted, SIZE_SMALL, .Regular, .None)
					arm_mapping_chip(popup.made)
				}
				if popup.error != "" || palm_error != "" || popup.save_error != "" || popup.saved != "" || len(popup.made.issues) > 0 {
					if clay.UI(clay.ID("arm-mapping-messages"))({
						layout = {sizing = {grow(), clay.SizingFit({max = min(px(144), ui.height / 4)})}, layoutDirection = .TopToBottom},
						clip = {vertical = true, childOffset = clay.GetScrollOffset()},
					}) {
						problems := [3]string{popup.error, palm_error, popup.save_error}
						for problem in problems {
							if problem != "" {
								arm_banner(.Error, problem)
							}
						}
						if popup.saved != "" {
							arm_banner(.Success, fmt.tprintf("Kept for this skeleton: %s", popup.saved))
						}
						for issue in popup.made.issues {
							text := issue.message
							if side, has := issue.side.?; has {
								text = fmt.tprintf("%s: %s", domain.HAND_SIDE_NAMES[side], text)
							}
							arm_banner(popup.made.needs_review ? .Warning : .Info, text)
						}
					}
				}
				if clay.UI(clay.ID("arm-mapping-body"))({layout = {sizing = {grow(), grow()}}}) {
					for side in domain.Hand_Side {
						hand_column(rig, side)
					}
				}
				if clay.UI()({
					layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
					border = {color = t.divider, width = {top = 1}},
				}) {
					usable := !popup.dirty && popup.error == "" && palm_error == "" && popup.saving == nil
					if button("arm-mapping-save", popup.saving != nil ? "Saving…" : "Keep for this skeleton", enabled = usable) || usable && key_pressed(sdl.K_S, CTRL) {
						popup_save()
					}
					label("Ctrl+S", t.text_muted, SIZE_SMALL, wrap = .None)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					if button("arm-mapping-cancel", "Cancel", enabled = popup.saving == nil) {
						popup_close()
					}
					if button("arm-mapping-use", "Use these bones", .Primary, enabled = usable) || usable && (act(.Main)) {
						popup_apply(false)
						popup_close()
					}
				}
			}
		}
	}
	bone_picker_list(rig)
}

arm_banner :: proc(g: Glyph, text: string) {
	if banner(g) {
		glyph(g)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			body(text)
		}
	}
}

@(private = "file")
hand_column :: proc(rig: domain.Arm_Skeleton, side: domain.Hand_Side) {
	t := ui.theme
	e := &popup.hands[side]
	base := u32(side) * 10000
	column_id := clay.ID("arm-hand-column", u32(side))
	width := element_width(column_id) - px(2 * SPACE_3)
	if clay.UI(column_id)({
		// Half, whatever is in it: what it shows is shortened to its width.
		layout = {sizing = {clay.SizingPercent(0.5), grow()}, padding = pad(SPACE_3, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		border = {color = t.divider, width = {left = int(side) == 0 ? 0 : 1}},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	}) {
		if row() {
			section_label(fmt.tprintf("%s hand", domain.HAND_SIDE_NAMES[side]))
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if check("arm-hand-on", "", &e.present, index = u32(side)) {
				popup.dirty = true
				if e.present && e.digits == nil {
					e.digits = make([dynamic]Edit_Digit, virtual.arena_allocator(&popup.arena))
				}
			}
		}
		if !e.present {
			muted("This hand stays as it is.", SIZE_SMALL)
			return
		}
		bone_row(width, "Wrist", &e.wrist, false, base + 1)
		bone_row(width, "Clavicle", &e.clavicle, true, base + 2)
		bone_row(width, "Upper arm", &e.upper_arm, true, base + 3)
		bone_row(width, "Forearm", &e.forearm, true, base + 4)
		if len(e.helpers) > 0 {
			label(fmt.tprintf("Helpers: %s", strings.join(e.helpers, ", ", context.temp_allocator)), t.text_muted, SIZE_SMALL, .Regular)
		}
		remove := -1
		for &d, k in e.digits {
			id := base + 100 * u32(k + 1)
			name := domain.DIGIT_ROLE_NAMES[d.role]
			if d.role == .Extra {
				name = fmt.tprintf("%s %d", name, k + 1)
			}
			if disclosure(fmt.tprintf("arm-digit-%d", id), name, &d.closed) {
				if d.role == .Extra {
					if property_row("Name") {
						if field(fmt.tprintf("arm-digit-slot-%d", id), &d.slot, "Its name") {
							popup.dirty = true
						}
					}
				}
				bone_row(width, "In the palm", &d.metacarpal, true, id + 1)
				drop := -1
				for &joint, j in d.segments {
					if bone_row(width, fmt.tprintf("Joint %d", j + 1), &joint, false, id + 10 + u32(j), removable = true) {
						drop = j
					}
				}
				if drop >= 0 {
					ordered_remove(&d.segments, drop)
					popup.dirty = true
				}
				bone_row(width, "Tip", &d.tip, true, id + 2)
				if row() {
					if button("arm-digit-joint", "Add joint", index = id) {
						last := len(d.segments) > 0 ? d.segments[len(d.segments) - 1] : e.wrist
						append(&d.segments, popup_text(next_child(rig, last)))
						popup.dirty = true
					}
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					if link("arm-digit-remove", "Remove finger", index = id, size = SIZE_SMALL, plain = true) {
						remove = k
					}
				}
			}
		}
		if remove >= 0 {
			ordered_remove(&e.digits, remove)
			popup.dirty = true
		}
		divider()
		for role in domain.Digit_Role {
			if role == .Extra || has_role(e, role) {
				continue
			}
			if button("arm-digit-role", fmt.tprintf("Add %s", strings.to_lower(domain.DIGIT_ROLE_NAMES[role], context.temp_allocator)), index = u32(side) * 10 + u32(role)) {
				d := Edit_Digit{role = role}
				d.segments = make([dynamic]string, virtual.arena_allocator(&popup.arena))
				append(&d.segments, popup_text(next_child(rig, e.wrist)))
				append(&e.digits, d)
				popup.dirty = true
			}
		}
		if button("arm-digit-add", "Add another finger", index = u32(side)) {
			d := Edit_Digit{role = .Extra}
			d.segments = make([dynamic]string, virtual.arena_allocator(&popup.arena))
			append(&d.segments, popup_text(next_child(rig, e.wrist)))
			field_set(&d.slot, fmt.tprintf("extra%d", len(e.digits) + 1))
			append(&e.digits, d)
			popup.dirty = true
		}
		divider()
		if check("arm-palm-on", "Set how the palm lies", &e.palm_on, index = u32(side)) {
			popup.dirty = true
		}
		if e.palm_on {
			muted("In the model's X, Y and Z. Forward goes to the knuckles, Back out of the back of the hand.", SIZE_SMALL)
			for k in 0 ..< 2 {
				if row() {
					if clay.UI()({layout = {sizing = {fixed(64), fit()}}}) {
						label(k == 0 ? "Forward" : "Back", t.text_muted, SIZE_SMALL, wrap = .None)
					}
					for c in 0 ..< 3 {
						if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
							_ = field(fmt.tprintf("arm-palm-%d-%d-%d", side, k, c), &e.palm[k * 3 + c], "0")
						}
					}
				}
			}
		}
	}
}

@(private = "file")
has_role :: proc(e: ^Edit_Hand, role: domain.Digit_Role) -> bool {
	for d in e.digits {
		if d.role == role {
			return true
		}
	}
	return false
}

// A bone's first child, to start a new joint from; the bone itself when it
// has none.
@(private = "file")
next_child :: proc(rig: domain.Arm_Skeleton, name: string) -> string {
	i := domain.arm_bone_index(rig, name)
	if i >= 0 && len(rig.children[i]) > 0 {
		return rig.bones[rig.children[i][0]].name
	}
	return name
}

// A labelled bone picker in a row this wide; reports Remove when removable.
@(private = "file")
bone_row :: proc(width: f32, text: string, value: ^string, optional: bool, key: u32, removable := false) -> (remove: bool) {
	t := ui.theme
	if row() {
		if clay.UI()({layout = {sizing = {fixed(84), fit()}}}) {
			label(text, t.text_muted, SIZE_SMALL, wrap = .None)
		}
		room := width - px(84 + GAP)
		if removable {
			room -= text_width("Remove", .Regular, pxu(SIZE_SMALL)) + px(GAP)
		}
		bone_picker(room, value, optional, key)
		if removable {
			remove = link("arm-joint-remove", "Remove", index = key, size = SIZE_SMALL)
		}
	}
	return
}

// A button naming a bone; activating it opens the list of the rig's bones.
@(private = "file")
bone_picker :: proc(width: f32, value: ^string, optional: bool, key: u32) {
	t := ui.theme
	eid := clay.ID("arm-bone", key)
	focused := focusable(eid)
	if clicked(eid) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER) || key_pressed(sdl.K_SPACE)) {
		focus_on(eid)
		popup.picker, popup.value, popup.optional = key, value, optional
		popup.pick, popup.reveal = -1, true
		field_set(&popup.filter, "")
	}
	if clay.UI(eid)({
		layout = {sizing = {grow(), fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = hovered(eid) ? t.hover : t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = action_focus(focused || popup.picker == key),
	}) {
		// Shortened, not clipped: Clay clips 100 elements at most, and a hand's
		// joints are more.
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			if value^ == "" {
				label(optional ? "None" : "Choose bone…", t.text_muted, SIZE_SMALL, wrap = .None)
			} else {
				label(elide(value^, .Regular, pxu(SIZE_SMALL), width - px(40), from_start = true), t.text, SIZE_SMALL, .Regular, .None)
			}
		}
		glyph_colored(.Chevron, t.text_muted, SIZE_SMALL)
	}
}

// Place the picker on the side with more space, inside the window even
// when the opener is in the last column or near the bottom of the list.
@(private = "file")
bone_picker_list :: proc(rig: domain.Arm_Skeleton) {
	if popup.picker == 0 || popup.value == nil {
		return
	}
	t := ui.theme
	list_id := clay.ID("arm-bone-list")
	cell := clay.ID("arm-bone", popup.picker)
	if key_pressed(sdl.K_ESCAPE) || ui.released && !hovered(list_id) && !hovered(cell) {
		bone_picker_close()
		return
	}
	box := clay.GetElementData(cell).boundingBox
	width := clamp(box.width, px(304), px(496))
	above := box.y > ui.height - box.y - box.height
	room := (above ? box.y : ui.height - box.y - box.height) - px(SPACE_3)
	height := min(room, px(344))
	x := clamp(box.x, px(SPACE_2), ui.width - width - px(SPACE_2))
	y := above ? box.y - height - px(SPACE_1) : box.y + box.height + px(SPACE_1)
	if clay.UI(list_id)({
		layout = {sizing = {clay.SizingFixed(width), clay.SizingFixed(height)}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
		floating = {attachTo = .Root, offset = {x, y}, zIndex = 80},
		backgroundColor = t.raised,
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}) {
		scroll := clay.ID("arm-bone-scroll")
		focus_on(clay.ID("arm-bone-filter"))
		if field("arm-bone-filter", &popup.filter, "Search bones") {
			popup.pick, popup.reveal = 0, false
			if data := clay.GetScrollContainerData(scroll); data.found {
				data.scrollPosition.y = 0
			}
		}
		opening := popup.pick < 0
		filter := strings.to_lower(strings.trim_space(field_text(&popup.filter)), context.temp_allocator)
		shown := make([dynamic]string, 0, len(rig.bones) + 1, context.temp_allocator)
		if popup.optional && filter == "" {
			append(&shown, "")
		}
		for b in rig.bones {
			if filter == "" || strings.contains(strings.to_lower(b.name, context.temp_allocator), filter) {
				if popup.pick < 0 && b.name == popup.value^ {
					popup.pick = len(shown)
				}
				append(&shown, b.name)
			}
		}
		popup.pick = clamp(popup.pick, 0, max(len(shown) - 1, 0))
		if len(shown) > 0 {
			before := popup.pick
			switch {
			case key_pressed(sdl.K_DOWN):
				popup.pick = min(popup.pick + 1, len(shown) - 1)
			case key_pressed(sdl.K_UP):
				popup.pick = max(popup.pick - 1, 0)
			case key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER):
				pick_bone(shown[popup.pick])
				return
			}
			if !opening && (popup.reveal || popup.pick != before) {
				arm_reveal(scroll, clay.ID("arm-bone-item", u32(popup.pick)))
				popup.reveal = false
			}
		}
		if clay.UI(scroll)({
			layout = {sizing = {grow(), grow()}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			for name, i in shown {
				id := clay.ID("arm-bone-item", u32(i))
				if clicked(id) {
					pick_bone(name)
					return
				}
				decl := list_row(id, i == popup.pick)
				decl.layout.sizing.height = fixed(24)
				decl.layout.padding = {left = pxu(SPACE_2), right = pxu(SPACE_2)}
				if clay.UI(id)(decl) {
					if name == "" {
						label("None", t.text_muted, SIZE_SMALL, wrap = .None)
					} else {
						label(elide(name, .Regular, pxu(SIZE_SMALL), width - px(36), from_start = true), name == popup.value^ ? t.accent_text : t.text, SIZE_SMALL, .Regular, .None)
					}
				}
			}
			if len(shown) == 0 {
				muted("No matching bones.", SIZE_SMALL)
			}
		}
	}
}

@(private = "file")
pick_bone :: proc(name: string) {
	popup.value^ = popup_text(name)
	popup.dirty = true
	bone_picker_close()
}

// The hand columns were inert this frame. Register the opener again so
// the end-of-frame focus pass keeps it when the floating list disappears.
@(private = "file")
bone_picker_close :: proc() {
	cell := clay.ID("arm-bone", popup.picker)
	_ = focusable(cell)
	focus_on(cell)
	popup.picker, popup.value = 0, nil
}
