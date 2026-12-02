package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The retargeter's review tabs: the mapping of each rig's bones to roles, the
// body profile that follows from it, and the options and export features of
// the steps to come.

@(private = "file")
side_switch :: proc(id: string) {
	s := &app.retarget
	side := int(s.side)
	if segmented(id, {"Source", "Target"}, &side) {
		s.side = Retarget_Side(side)
		s.selected_role, s.picker_role, s.preset_menu = -1, -1, false
	}
}

mapping_tab :: proc() {
	s := &app.retarget
	t := ui.theme
	if row() {
		side_switch("retarget-map-side")
	}
	rig := &s.rigs[s.side]
	source := rig_source(rig)
	if source == nil {
		muted(s.side == .Source ? "Open a source to review its mapping." : "Choose a target to review its mapping.")
		return
	}

	if row() {
		label("Preset", t.text_muted, SIZE_SMALL, wrap = .None)
		preset_id := clay.ID("retarget-preset")
		preset_text := rig.preset != "" ? preset_label(rig, rig.preset) : "Auto-detected"
		if rig.edited {
			preset_text = fmt_tprint(preset_text, ", edited")
		}
		if dropdown_button(preset_id, preset_text) {
			s.preset_menu = !s.preset_menu
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("retarget-save-preset", "Save as preset…") {
			s.save_open = true
			s.save_message = ""
			field_set(&s.save_name, strings.trim_suffix(filepath.base(source.path), filepath.ext(source.path)))
			focus_on(clay.ID("retarget-save-name"))
		}
	}
	if s.save_open {
		if row() {
			_ = field("retarget-save-name", &s.save_name, "Preset name")
			name := strings.trim_space(field_text(&s.save_name))
			if button("retarget-save", "Save", .Primary, enabled = name != "" && s.saving == nil) || key_pressed(sdl.K_RETURN) && name != "" && s.saving == nil {
				job := job_new(.Retarget_Save_Preset)
				job.title = job_text(job, name)
				job.skeleton = source.skeleton
				job.mapping = rig.mapping
				s.saving = job_go_reading(job, rig.shown)
			}
			if button("retarget-save-cancel", "Cancel") || key_pressed(sdl.K_ESCAPE) {
				s.save_open = false
			}
		}
		muted("A preset keeps these bone names and roles, and the body profile follows from them.", SIZE_SMALL)
	}
	if s.save_message != "" {
		if banner(s.save_failed ? .Warning : .Success) {
			glyph(s.save_failed ? .Warning : .Success)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				body(s.save_message)
			}
		}
	}
	muted("Select a role, then click a bone in the preview to give it that role, or pick the bone from its list.", SIZE_SMALL)

	if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_2)}, backgroundColor = t.background}) {
			column_head("", 8)
			column_head("Role", 96)
			column_head("Bone", 0)
			column_head("Sure", 52)
		}
		for role in domain.Role {
			if domain.role_is_core(role) {
				role_row(rig, source, role)
			}
		}
		_, _, fingers, fingers_total := presenters.mapping_counts(rig.mapping)
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_2)}, border = {color = t.border, width = {top = 1}}}) {
			if link("retarget-fingers", fmt.tprintf("%s fingers (%d of %d mapped)", s.show_fingers ? "Hide" : "Show", fingers, fingers_total), size = SIZE_SMALL) {
				s.show_fingers = !s.show_fingers
			}
		}
		if s.show_fingers {
			for role in domain.Role {
				if !domain.role_is_core(role) {
					role_row(rig, source, role)
				}
			}
		}
	}
}

// A button that opens a list under it.
dropdown_button :: proc(id: clay.ElementId, text: string, width: f32 = 0) -> (activated: bool) {
	t := ui.theme
	focused := focusable(id)
	if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE) || key_pressed(sdl.K_DOWN)) {
		focus_on(id)
		activated = true
	}
	edge := clay.BorderElementConfig{color = t.border_strong, width = clay.BorderOutside(1)}
	if focused {
		edge = {color = t.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
	}
	if clay.UI(id)({
		layout = {sizing = {width > 0 ? fixed(width) : fit(), fixed(CONTROL_HEIGHT)}, padding = pad(SPACE_2, 0), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = hovered(id) ? t.hover : t.surface,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = edge,
	}) {
		label(text, t.text, SIZE_SMALL, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		chevron()
	}
	return
}

// A small downward caret, drawn as two strokes.
chevron :: proc() {
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Glyph_Draw{.Chevron, ui.theme.text_muted}
	if clay.UI()({layout = {sizing = {fixed(10), fixed(10)}}, custom = {customData = draw}}) {}
}

@(private = "file")
confidence_color :: proc(mapping: domain.Bone_Mapping, role: domain.Role) -> clay.Color {
	t := ui.theme
	c := mapping.confidence[role]
	switch {
	case mapping.bones[role] < 0:
		return t.disabled
	case c >= 0.8:
		return t.success
	case c >= 0.5:
		return t.warning
	}
	return t.error
}

// A role, the bone that plays it and how sure the mapping is of it.
@(private = "file")
role_row :: proc(rig: ^Retarget_Rig, source: ^usecases.Retarget_Source, role: domain.Role) {
	s := &app.retarget
	t := ui.theme
	index := u32(role)
	id := clay.ID("retarget-role", index)
	cell := clay.ID("retarget-role-bone", index)
	selected := s.selected_role == int(role)
	if clicked(id) && !hovered(cell) {
		s.selected_role = selected ? -1 : int(role)
		selected = !selected
	}
	bone := rig.mapping.bones[role]
	if clay.UI(id)({
		layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, 3), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
		backgroundColor = selected ? t.selection : (hovered(id) ? t.hover : clay.Color{}),
	}) {
		swatch(bone >= 0 ? t.bones[presenters.role_group(role)] : t.disabled, 8)
		if clay.UI()({layout = {sizing = {fixed(96), fit()}}}) {
			label(presenters.role_label(role), t.text, SIZE_SMALL, selected ? .Semibold : .Regular, .None)
		}
		focused := focusable(cell)
		if clicked(cell) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
			focus_on(cell)
			picker_open(int(role), bone)
		}
		edge := clay.BorderElementConfig{color = s.picker_role == int(role) ? t.focus : t.border, width = clay.BorderOutside(1)}
		if focused {
			edge = {color = t.focus, width = clay.BorderOutside(pxu(FOCUS_RING))}
		}
		if clay.UI(cell)({
			layout = {sizing = {grow(), fixed(24)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}},
			backgroundColor = hovered(cell) ? t.hover : t.background,
			cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			border = edge,
			clip = {horizontal = true},
		}) {
			if bone >= 0 {
				label(source.skeleton.bones[bone].name, t.text, SIZE_SMALL, .Mono, .None)
			} else {
				label("Not mapped", t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			chevron()
		}
		if clay.UI()({layout = {sizing = {fixed(52), fit()}, childGap = pxu(SPACE_1), childAlignment = {y = .Center}}}) {
			swatch(confidence_color(rig.mapping, role), 6)
			label(presenters.confidence_text(rig.mapping, role), t.text_muted, SIZE_SMALL, wrap = .None)
		}
	}
}

// A filled round mark of a colour.
swatch :: proc(color: clay.Color, size: f32) {
	if clay.UI()({layout = {sizing = {fixed(size), fixed(size)}}, backgroundColor = color, cornerRadius = clay.CornerRadiusAll(px(size / 2))}) {}
}

@(private = "file")
picker_open :: proc(role, bone: int) {
	s := &app.retarget
	if s.picker_role == role {
		s.picker_role = -1
		return
	}
	s.picker_role = role
	s.picker_index = bone + 1
	s.preset_menu = false
	field_set(&s.picker_filter, "")
	focus_on(clay.ID("retarget-picker-filter"))
}

// The floating lists: the bone picker of a role, and the preset menu.
picker_popups :: proc() {
	s := &app.retarget
	rig := &s.rigs[s.side]
	source := rig_source(rig)
	if source == nil || s.tab != .Mapping {
		s.picker_role, s.preset_menu = -1, false
		return
	}
	if s.picker_role >= 0 {
		bone_picker(rig, source.skeleton, domain.Role(s.picker_role))
	}
	if s.preset_menu {
		preset_menu(rig)
	}
}

// A list floating under what opened it, lined up with its right edge or, for
// one on the left of a panel, its left edge.
@(private = "file")
popup_frame :: proc(parent: clay.ElementId, width: f32, left := false) -> clay.ElementDeclaration {
	t := ui.theme
	return {
		layout = {sizing = {fixed(width), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		floating = {
			attachTo = .ElementWithId,
			parentId = parent.id,
			attachment = left ? {element = .LeftTop, parent = .LeftBottom} : {element = .RightTop, parent = .RightBottom},
			offset = {0, px(SPACE_1)},
			zIndex = 20,
		},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}
}

// Whether a click landed outside a popup and what opened it.
@(private = "file")
clicked_outside :: proc(popup, opener: clay.ElementId) -> bool {
	return ui.released && !clay.PointerOver(popup) && !clay.PointerOver(opener)
}

@(private = "file")
bone_picker :: proc(rig: ^Retarget_Rig, skeleton: domain.Skeleton, role: domain.Role) {
	s := &app.retarget
	t := ui.theme
	id := clay.ID("retarget-picker")
	cell := clay.ID("retarget-role-bone", u32(role))
	if clicked_outside(id, cell) || key_pressed(sdl.K_ESCAPE) {
		s.picker_role = -1
		return
	}
	// The bones whose names hold the filter, after "None".
	filter := strings.to_lower(strings.trim_space(field_text(&s.picker_filter)), context.temp_allocator)
	shown := make([dynamic]int, 0, len(skeleton.bones) + 1, context.temp_allocator)
	append(&shown, -1)
	for bone, i in skeleton.bones {
		if filter == "" || strings.contains(strings.to_lower(bone.name, context.temp_allocator), filter) {
			append(&shown, i)
		}
	}
	at := 0
	for b, i in shown {
		if b == s.picker_index - 1 {
			at = i
		}
	}
	switch {
	case key_pressed(sdl.K_DOWN):
		at = min(at + 1, len(shown) - 1)
	case key_pressed(sdl.K_UP):
		at = max(at - 1, 0)
	case key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_KP_ENTER):
		rig_assign(rig, role, shown[at])
		s.picker_role = -1
		return
	}
	s.picker_index = shown[at] + 1

	if clay.UI(id)(popup_frame(cell, 300)) {
		label(fmt_tprint("Bone for ", presenters.role_label(role)), t.text, SIZE_SMALL, .Semibold, .None)
		_ = field("retarget-picker-filter", &s.picker_filter, "Filter bones")
		if clay.UI(clay.ID("retarget-picker-list"))({
			layout = {sizing = {grow(), clay.SizingFit({max = px(320)})}, layoutDirection = .TopToBottom},
			clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		}) {
			for bone, i in shown {
				row_id := clay.ID("retarget-picker-bone", u32(bone + 1))
				if clicked(row_id) {
					rig_assign(rig, role, bone)
					s.picker_role = -1
				}
				decl := list_row(row_id, i == at)
				decl.layout.sizing.height = clay.SizingFit({min = px(24)})
				decl.layout.padding = pad(SPACE_2, 2)
				if clay.UI(row_id)(decl) {
					if bone < 0 {
						label("Not mapped", t.text_muted, SIZE_SMALL, wrap = .None)
						continue
					}
					label(skeleton.bones[bone].name, t.text, SIZE_SMALL, .Mono, .None)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					if other := rig.role_of[bone]; other >= 0 && other != int(role) {
						label(presenters.role_label(domain.Role(other)), t.text_muted, SIZE_SMALL, wrap = .None)
					}
				}
			}
		}
		if len(shown) == 1 {
			muted("No bone has that in its name.", SIZE_SMALL)
		}
	}
}

@(private = "file")
preset_menu :: proc(rig: ^Retarget_Rig) {
	s := &app.retarget
	t := ui.theme
	id := clay.ID("retarget-preset-menu")
	opener := clay.ID("retarget-preset")
	if clicked_outside(id, opener) || key_pressed(sdl.K_ESCAPE) {
		s.preset_menu = false
		return
	}
	if clay.UI(id)(popup_frame(opener, 300, left = true)) {
		auto_id := clay.ID("retarget-preset-auto")
		if clicked(auto_id) {
			s.preset_menu = false
			rig_apply_preset(rig, nil)
		}
		if clay.UI(auto_id)(list_row(auto_id, rig.preset == "" && !rig.edited)) {
			label("Auto-detect", t.text, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			label("names and structure", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		presets: []domain.Preset
		if s.presets != nil && job_done(s.presets) {
			presets = s.presets.presets
		}
		if len(presets) == 0 {
			muted("Loading presets…", SIZE_SMALL)
		}
		if clay.UI()({layout = {sizing = {grow(), clay.SizingFit({max = px(360)})}, layoutDirection = .TopToBottom}, clip = {vertical = true, childOffset = clay.GetScrollOffset()}}) {
			for preset, i in presets {
				row_id := clay.ID("retarget-preset-item", u32(i))
				if clicked(row_id) {
					s.preset_menu = false
					rig_apply_preset(rig, preset)
				}
				if clay.UI(row_id)(list_row(row_id, rig.preset == preset.name)) {
					label(preset.label != "" ? preset.label : preset.name, t.text, SIZE_SMALL, wrap = .None)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					if preset.user {
						label("yours", t.accent_text, SIZE_SMALL, wrap = .None)
					}
				}
			}
		}
	}
}

body_tab :: proc() {
	s := &app.retarget
	t := ui.theme
	if row() {
		side_switch("retarget-body-side")
	}
	if compat, ok := s.compat.?; ok {
		compat_banner(compat)
	}
	rig := &s.rigs[s.side]
	source := rig_source(rig)
	if source == nil {
		muted("Open a rig to see its body profile.")
		return
	}
	profile := rig.profile
	key_values({
		{"Kind", presenters.rig_kind_word(profile.kind)},
		{"Height", fmt.tprintf("%.1f units", profile.height)},
		{"Up axis", fmt.tprint(source.skeleton.up_axis)},
		{"Limbs", fmt.tprintf("%d", len(profile.limbs))},
	}, mono_values = false, label_width = 80)

	heading("Trunk")
	if len(profile.trunk) == 0 {
		muted("No trunk found.", SIZE_SMALL)
	}
	for chain, i in profile.trunk {
		if row(SPACE_2) {
			label(fmt.tprintf("Segment %d", i + 1), t.text_muted, SIZE_SMALL, wrap = .None)
			label(presenters.chain_span(source.skeleton, chain), t.text, SIZE_SMALL, .Mono, .None)
		}
	}

	heading("Limbs")
	if len(profile.limbs) == 0 {
		muted("No limbs found.", SIZE_SMALL)
		return
	}
	if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, border = list_frame(false), cornerRadius = clay.CornerRadiusAll(px(CORNER))}) {
		if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_2)}, backgroundColor = t.background}) {
			column_head("Slot", 92)
			column_head("Kind", 56)
			column_head("Chain", 0)
		}
		for limb in profile.limbs {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(SPACE_3, SPACE_1), childGap = pxu(SPACE_2)}, border = {color = t.border, width = {top = 1}}}) {
				if clay.UI()({layout = {sizing = {fixed(92), fit()}}}) {
					label(limb.slot, t.text, SIZE_SMALL, .Semibold, .None)
				}
				if clay.UI()({layout = {sizing = {fixed(56), fit()}}}) {
					label(domain.limb_role_name(limb.role), t.text_muted, SIZE_SMALL, wrap = .None)
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					label(presenters.chain_span(source.skeleton, limb.chain), t.text, SIZE_SMALL, .Mono)
					if limb.contact_bone >= 0 {
						label(fmt.tprintf("Ground contact: %s, under %.0f%% of height and %.0f%%/s", source.skeleton.bones[limb.contact_bone].name, limb.contact.height * 100, limb.contact.speed * 100), t.text_muted, SIZE_SMALL)
					}
				}
			}
		}
	}
	muted("Steps 0 to 5 need the same limb slots on both rigs; step 6 (patch matching) takes any.", SIZE_SMALL)
}

// A step's heading in the options and export tabs, with when it comes.
@(private = "file")
step_heading :: proc(step: int) {
	t := ui.theme
	if row(SPACE_2) {
		label(fmt.tprintf("Step %d · %s", step, presenters.RETARGET_STEP_NAMES[step]), t.text, font = .Semibold, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if step > presenters.RETARGET_STEP {
			label(fmt.tprintf("Comes in step %d", step), t.text_muted, SIZE_SMALL, wrap = .None)
		}
	}
}

options_tab :: proc() {
	t := ui.theme
	muted("Every threshold and weight of the retargeter, by the step that uses it. Each turns on when its step lands.", SIZE_SMALL)
	for step in 1 ..< len(presenters.RETARGET_STEP_NAMES) {
		divider()
		if column(SPACE_2) {
			step_heading(step)
			for option in presenters.RETARGET_OPTIONS {
				if option.step != step {
					continue
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2), childAlignment = {y = .Center}}}) {
					if clay.UI()({layout = {sizing = {fixed(150), fit()}}}) {
						label(option.label, t.disabled, SIZE_SMALL, wrap = .None)
					}
					if clay.UI()({
						layout = {sizing = {grow(), fixed(24)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}},
						backgroundColor = t.surface,
						cornerRadius = clay.CornerRadiusAll(px(CORNER)),
						border = {color = t.border, width = clay.BorderOutside(1)},
					}) {
						label(option.value, t.disabled, SIZE_SMALL, wrap = .None)
					}
				}
				if option.help != "" {
					if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {left = pxu(158)}}}) {
						label(option.help, t.text_muted, SIZE_SMALL)
					}
				}
			}
		}
	}
}

export_tab :: proc() {
	t := ui.theme
	muted("What an export can do besides writing the clips. Each turns on when its step lands.", SIZE_SMALL)
	for step in 1 ..< len(presenters.RETARGET_STEP_NAMES) {
		has := false
		for feature in presenters.RETARGET_EXPORT_FEATURES {
			has ||= feature.step == step
		}
		if !has {
			continue
		}
		divider()
		step_heading(step)
		for feature, i in presenters.RETARGET_EXPORT_FEATURES {
			if feature.step != step {
				continue
			}
			off := false
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2)}}) {
				_ = checkbox("retarget-export-feature", &off, enabled = false, index = u32(i))
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					label(feature.label, t.disabled, wrap = .None)
					label(feature.help, t.text_muted, SIZE_SMALL)
				}
			}
		}
	}
}
