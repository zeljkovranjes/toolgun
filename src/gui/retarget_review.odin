package main

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The retargeter's review tabs: the mapping of each rig's bones to roles, the
// body profile that follows from it, the pipeline's options (step 1's live)
// and the export features to come.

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
	toyxyz_mapping_row()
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
	if hovered(id) {
		s.hover_role = int(role)
	}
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
	s.picker_bone = shown[at]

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
				if hovered(row_id) && bone >= 0 {
					s.picker_bone = bone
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

// A step's heading in the options and export tabs, with a note when its pass
// is not built yet.
@(private = "file")
step_heading :: proc(step: int, built: bool) {
	t := ui.theme
	if row(SPACE_2) {
		label(fmt.tprintf("Step %d · %s", step, presenters.RETARGET_STEP_NAMES[step]), t.text, font = .Semibold, wrap = .None)
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if !built {
			label(fmt.tprintf("Comes in step %d", step), t.text_muted, SIZE_SMALL, wrap = .None)
		}
	}
}

// The pass a step runs.
@(private = "file")
STEP_PASSES := [7]domain.Retarget_Pass{.Baseline, .Baseline, .Foot_Contacts, .Contacts, .Contacts, .Penetration, .Patch_Match}

@(private = "file")
step_built :: proc(step: int) -> bool {
	return domain.RETARGET_PASSES[STEP_PASSES[step]] != nil
}

options_tab :: proc() {
	t := ui.theme
	s := &app.retarget
	muted("Every threshold and weight of the retargeter, by the step that uses it. Changes show in the Target preview and go into Convert.", SIZE_SMALL)
	divider()
	if column(SPACE_2) {
		label("Steps to run", t.text, font = .Semibold, wrap = .None)
		muted("1 · Baseline always runs; the rest correct what it makes.", SIZE_SMALL)
		for pass in domain.Retarget_Pass {
			if pass == .Baseline {
				continue
			}
			built := domain.RETARGET_PASSES[pass] != nil
			on := pass in s.options.passes && built
			if row() {
				if checkbox("retarget-pass", &on, enabled = built, index = u32(pass)) {
					if on {
						s.options.passes += {pass}
					} else {
						s.options.passes -= {pass}
					}
					options_changed()
				}
				label(presenters.RETARGET_PASS_LABELS[pass], built ? t.text : t.disabled, SIZE_SMALL, wrap = .None)
			}
		}
	}
	for step in 1 ..< len(presenters.RETARGET_STEP_NAMES) {
		divider()
		if column(SPACE_2) {
			step_heading(step, step_built(step))
			if step == 1 {
				baseline_options()
				reach_options()
			}
			if step == 2 {
				foot_contact_options()
			}
			if step == 6 {
				patch_options()
			}
			for option in presenters.RETARGET_OPTIONS {
				if option.step != step {
					continue
				}
				if row() {
					option_label(option.label, false)
					if clay.UI()({
						layout = {sizing = {grow(), fixed(24)}, padding = pad(SPACE_2, 0), childAlignment = {y = .Center}},
						backgroundColor = t.surface,
						cornerRadius = clay.CornerRadiusAll(px(CORNER)),
						border = {color = t.border, width = clay.BorderOutside(1)},
					}) {
						label(option.value, t.disabled, SIZE_SMALL, wrap = .None)
					}
				}
				option_help(option.help)
			}
		}
	}
}

// Step 1's options, live: each change remakes the Target preview.
@(private = "file")
baseline_options :: proc() {
	t := ui.theme
	s := &app.retarget
	b := &s.options.baseline

	if row() {
		option_label("Reference pose", true)
		pose := int(b.reference)
		if segmented("retarget-reference", {"Auto", "T", "A", "Own rests"}, &pose) {
			b.reference = domain.Reference_Pose(pose)
			options_changed()
		}
	}
	option_help("Both rests are turned to this pose through the mapping before rotations are copied; Auto takes the target's own T or A.")
	if row() {
		option_label("A pose angle", true)
		number_field(.A_Pose_Angle, &b.a_pose_angle, 0, 90)
	}
	option_help("Degrees the arms hang below the horizontal in the A reference.")

	// The proportion trick: a switch, then the parts it keeps natural, two to
	// a row so the column keeps its width.
	if row() {
		option_label("Proportion trick", true)
		trick := b.proportion_trick ? 0 : 1
		if segmented("retarget-proportion-trick", {"On", "Off"}, &trick) {
			b.proportion_trick = trick == 0
			options_changed()
		}
	}
	option_help("Keeps the target's own posture for the parts ticked below (its shoulder slope, neck, head and foot angles): they move as much as the source's do instead of pointing where the source's point.")
	for first in ([2]domain.Natural_Part{.Shoulders, .Head}) {
		if row() {
			option_label(first == .Shoulders ? "Natural parts" : "", true)
			for part in ([2]domain.Natural_Part{first, domain.Natural_Part(int(first) + 1)}) {
				on := part in b.natural
				if checkbox("retarget-natural", &on, enabled = b.proportion_trick, index = u32(part)) {
					if on {
						b.natural += {part}
					} else {
						b.natural -= {part}
					}
					options_changed()
				}
				if clay.UI()({layout = {sizing = {fixed(80), fit()}}}) {
					label(presenters.sentence(presenters.NATURAL_NAMES[part]), b.proportion_trick ? t.text : t.disabled, SIZE_SMALL, wrap = .None)
				}
			}
		}
	}
	if row() {
		option_label("", true)
		if checkbox("retarget-source-proportions", &s.source_proportions, enabled = b.proportion_trick) {
			options_changed()
		}
		label("Use the Source engine method: reference the source model's animations instead of copying them", b.proportion_trick ? t.text : t.disabled, SIZE_SMALL)
	}

	if row() {
		option_label("Spine spread", true)
		label("By chain length", t.text_muted, SIZE_SMALL, wrap = .None)
	}
	option_help("The source spine's bend is spread over the target's spine bones by where each ends along the chain.")

	if row() {
		option_label("Twist bones", true)
		mode := int(b.twist)
		if segmented("retarget-twist", {"Where missing", "Always", "Follow"}, &mode) {
			b.twist = domain.Twist_Mode(mode)
			options_changed()
		}
	}
	option_help("Regenerated from the limb's twist, spread by where each sits along it: where the source has no bone of that name, always, or never (they follow their parent).")
	if row() {
		option_label("Twist amount", true)
		number_field(.Twist_Amount, &b.twist_amount, 0, 2)
	}
	option_help("Share of the limb's twist its twist bones take.")

	if row() {
		option_label("Root motion scale", true)
		number_field(.Root_Scale, &b.root_scale, 0, 1000)
	}
	option_help("0 scales the root's motion by the ratio of hip heights.")
	if row() {
		option_label("In place", true)
		if checkbox("retarget-in-place", &b.in_place) {
			options_changed()
		}
		label("Drop the root's motion along the ground", t.text, SIZE_SMALL)
	}
	if row() {
		option_label("Same-named bones", true)
		if checkbox("retarget-by-name", &b.carry_by_name) {
			options_changed()
		}
		label("Bones no role maps follow the source's bone of their name", t.text, SIZE_SMALL)
	}
	if row() {
		option_label("Bone offsets", true)
		if checkbox("retarget-offsets", &b.carry_offsets) {
			options_changed()
		}
		label("Keep how far the source's bones move from their rest offsets", t.text, SIZE_SMALL)
	}
	if row() {
		option_label("Shortest bone", true)
		number_field(.Min_Bone, &b.min_bone, 0, 0.5)
	}
	option_help("A bone shorter than this share of the body's height is not aligned.")
	if row() {
		option_label("Starting pose model", false)
		label("None installed", t.disabled, SIZE_SMALL, wrap = .None)
	}
	option_help("A pretrained skeleton-agnostic model can give the starting pose in place of the baseline (optional).")
}

// Step 2's options, live: each change remakes the Target preview.
@(private = "file")
foot_contact_options :: proc() {
	t := ui.theme
	c := &app.retarget.options.contacts

	if row() {
		option_label("Toe height", true)
		number_field(.Toe_Height, &c.toe_height_scale, 0, 10)
	}
	option_help("Multiplies each leg's contact height (5% of the body's height by default): a toe lower than this above the ground can be planted.")
	if row() {
		option_label("Toe speed", true)
		number_field(.Toe_Speed, &c.toe_speed_scale, 0, 10)
	}
	option_help("Multiplies each leg's contact speed (15% of the body's height per second by default): a toe slower than this can be planted.")
	if row() {
		option_label("Heel speed", true)
		number_field(.Heel_Speed, &c.heel_speed, 0, 10)
	}
	option_help("Share of the body's height per second under which a heel is planted, whatever its height.")
	if row() {
		option_label("Toe joint", true)
		number_field(.Toe_Joint, &c.toe_joint, 0, 1)
	}
	option_help("A contact bone whose joint is this share of the height above the ground at rest is a toe; a higher one (a paw, a hoof) is planted at its tip.")
	if row() {
		option_label("Own ground", true)
		number_field(.Own_Ground, &c.own_ground, 0, 1)
	}
	option_help("A foot's ground is its own lowest point when that is within this share of the height of the lowest foot's.")
	if row() {
		option_label("Clip ground", true)
		number_field(.Clip_Ground, &c.clip_ground, 0, 1)
	}
	option_help("The target's ground is its rest's lowest foot, unless its planted feet stand further than this share of the height from it in the clip (a rest off the floor, as a BVH's): then it is where they stand.")
	if row() {
		option_label("Gap window", true)
		number_field(.Fill_Gap, &c.fill_gap, 0, 2)
	}
	option_help("Seconds: gaps this short between contacts are filled.")
	if row() {
		option_label("Shortest contact", true)
		number_field(.Min_Contact, &c.min_contact, 0, 2)
	}
	option_help("Seconds: contacts shorter than this are dropped.")
	if row() {
		option_label("Blend", true)
		number_field(.Contact_Blend, &c.blend, 0, 2)
	}
	option_help("Seconds over which a pin eases in before and out after each contact.")

	if row() {
		option_label("Plant", true)
		if checkbox("retarget-plant", &c.plant) {
			options_changed()
		}
		label("Set planted feet on the ground at their rest height", t.text, SIZE_SMALL)
	}
	if row() {
		option_label("Above ground", true)
		if checkbox("retarget-keep-above", &c.keep_above) {
			options_changed()
		}
		label("No heel or toe below the ground on any frame", t.text, SIZE_SMALL)
	}
	if row() {
		option_label("Move hips", true)
		if checkbox("retarget-lower-hips", &c.lower_hips) {
			options_changed()
		}
		label("Drop or shift the hips when a leg cannot reach its pin", t.text, SIZE_SMALL)
	}
	if row() {
		option_label("Leg reach", true)
		number_field(.Max_Reach, &c.max_reach, 0.5, 1)
	}
	option_help("How far a leg may stretch, as a share of its length.")

	if row() {
		option_label("Treadmill speed", true)
		number_field(.Treadmill, &c.treadmill, 0, 10)
	}
	option_help("An in-place walk is found when the feet share a ground speed faster than this share of the height per second.")
	if row() {
		option_label("Treadmill votes", true)
		number_field(.Treadmill_Votes, &c.treadmill_votes, 1, 10)
	}
	option_help("...and that speed holds this many times more of the low toes than still ground does.")
	if row() {
		option_label("Treadmill slack", true)
		number_field(.Treadmill_Speed, &c.treadmill_speed, 1, 10)
	}
	option_help("The speed limits are multiplied by this on moving ground, where hand-keyed feet slide.")

	if row() {
		option_label("Leg solver", true)
		solver := int(c.solver)
		if segmented("retarget-leg-solver", {"PBIK", "FABRIK"}, &solver) {
			c.solver = domain.Leg_Solver(solver)
			options_changed()
		}
	}
	option_help("PBIK is Unreal's full-body IK on the legs; FABRIK moves each leg alone. Both keep bone lengths.")
	if row() {
		option_label("IK iterations", true)
		iterations := f32(c.pbik_iterations)
		number_field(.Pbik_Iterations, &iterations, 1, 200)
		c.pbik_iterations = int(iterations)
	}
	if row() {
		option_label("FABRIK iterations", true)
		iterations := f32(c.iterations)
		number_field(.Fabrik_Iterations, &iterations, 0, 500)
		c.iterations = int(iterations)
	}
	option_help("Also the passes that land the full-body IK exactly on its pins.")
	if row() {
		option_label("FABRIK tolerance", true)
		number_field(.Fabrik_Tolerance, &c.tolerance, 0, 0.01)
	}
	option_help("Close enough to a pin, as a share of the height.")

	if row() {
		option_label("Footstep events", true)
		if checkbox("retarget-footsteps", &c.footsteps) {
			options_changed()
		}
		label("Mark each foot coming down in the clips written", t.text, SIZE_SMALL)
	}
	option_help("An AE_FOOTSTEP event where each foot lands, as stock walks have, found on the clip as written: the model's AnimFile and its AnimGraph2 clip both get them.")
	if row() {
		option_label("Footstep volume", true)
		number_field(.Footstep_Volume, &c.footstep_volume, 0, 1)
	}
	option_help("The events' volume; stock walks use 0.75.")
}

option_label :: proc(text: string, enabled: bool) {
	t := ui.theme
	if clay.UI()({layout = {sizing = {fixed(150), fit()}}}) {
		label(text, enabled ? t.text : t.disabled, SIZE_SMALL, wrap = .None)
	}
}

option_help :: proc(help: string) {
	t := ui.theme
	if help == "" {
		return
	}
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {left = pxu(158)}}}) {
		label(help, t.text_muted, SIZE_SMALL)
	}
}

// A number field bound to an option: a valid number in [low, high] is taken
// as it is typed.
number_field :: proc(which: Number_Option, value: ^f32, low, high: f32) {
	s := &app.retarget
	f := &s.option_fields[which]
	parsed, ok := strconv.parse_f32(strings.trim_space(field_text(f)))
	valid := ok && parsed >= low && parsed <= high
	if clay.UI()({layout = {sizing = {fixed(120), fit()}}}) {
		if field(fmt.tprintf("retarget-option-%d", int(which)), f, "", invalid = !valid) {
			parsed, ok = strconv.parse_f32(strings.trim_space(field_text(f)))
			if ok && parsed >= low && parsed <= high && parsed != value^ {
				value^ = parsed
				options_changed()
			}
		}
	}
}

export_tab :: proc() {
	t := ui.theme
	muted("What an export, append or convert writes besides the clips. Each turns on when its step lands.", SIZE_SMALL)
	for step in 1 ..< len(presenters.RETARGET_STEP_NAMES) {
		has := false
		for feature in presenters.RETARGET_EXPORT_FEATURES {
			has ||= feature.step == step
		}
		if !has {
			continue
		}
		divider()
		step_heading(step, false)
		for feature, i in presenters.RETARGET_EXPORT_FEATURES {
			if feature.step != step {
				continue
			}
			s := &app.retarget
			on := false
			switch feature.option {
			case .None:
			case .Mirror:
				on = s.variants.mirror
			case .Additive:
				on = s.variants.additive != .None
			}
			built := feature.option != .None
			if clay.UI()({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2)}}) {
				if checkbox("retarget-export-feature", &on, enabled = built, index = u32(i)) {
					switch feature.option {
					case .None:
					case .Mirror:
						s.variants.mirror = on
					case .Additive:
						s.variants.additive = on ? .First_Frame : .None
					}
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					label(feature.label, built ? t.text : t.disabled, wrap = .None)
					label(feature.help, t.text_muted, SIZE_SMALL)
				}
			}
			// The reference the deltas subtract.
			if feature.option == .Additive && s.variants.additive != .None {
				reference := int(s.variants.additive) - int(usecases.Additive_Reference.First_Frame)
				if segmented("retarget-additive-reference", presenters.ADDITIVE_REFERENCE_NAMES[:], &reference) {
					s.variants.additive = usecases.Additive_Reference(reference + int(usecases.Additive_Reference.First_Frame))
				}
				if s.variants.additive == .Clip_Frame {
					_ = field("retarget-additive-reference", &s.additive_reference, "CLIP:FRAME (Idle:0)")
				}
			}
		}
	}
}
