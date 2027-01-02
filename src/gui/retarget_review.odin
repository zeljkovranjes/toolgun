package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The inspector keeps disclosure state independent of either file's lifetime.
// Each flag is true for a closed group: Fit opens on what is done and the pose
// alone.
@(private)
review: struct {
	pose, presets, roles, trunk, limbs, pipeline, variants: bool,
	pose_options, reach, feet, patch: bool,
	body, tree: bool,
} = {
	presets  = true,
	limbs    = true,
	variants = true,
	reach    = true,
	feet     = true,
	patch    = true,
}

side_switch :: proc(id: string) {
	s := &app.retarget
	side := int(s.side)
	if segmented(id, PREVIEW_SIDES[:], &side) {
		s.side = Retarget_Side(side)
		s.selected_role, s.picker_role, s.preset_menu = -1, -1, false
	}
}

mapping_tab :: proc() {
	s := &app.retarget
	t := ui.theme
	side_switch("retarget-map-side")
	if compat, ok := s.compat.?; ok && compat.verdict != .Compatible {
		compat_banner(compat)
	}
	defer if disclosure("retarget-body-group", "The body that was found", &review.body) {
		body_tab()
	}
	if !retarget_tree_docked() && rig_source(&s.rigs[s.side]) != nil && disclosure("retarget-bones-group", "Bones", &review.tree) {
		if clay.UI(clay.ID("retarget-outliner"))({
			layout = {sizing = {grow(), fixed(200)}, childGap = pxu(SPACE_1), layoutDirection = .TopToBottom},
			clip = {horizontal = true, vertical = true},
		}) {
			retarget_tree()
		}
	}
	rig := &s.rigs[s.side]
	source := rig_source(rig)
	if source == nil {
		if s.side == .Source {
			source_panel()
		} else {
			target_panel()
		}
		return
	}
	if i := retarget_tree_selected(); i >= 0 && disclosure("retarget-bone-pose", "Where the bone is (cm)", &review.pose) {
		bone := source.skeleton.bones[i]
		path_line("retarget-bone-name", bone.name, t.text)
		if row() {
			option_label("Parent", true)
			if bone.parent < 0 {
				muted("None, it is the first", SIZE_SMALL)
			} else {
				name := source.skeleton.bones[bone.parent].name
				label(elide(name, .Regular, pxu(SIZE_SMALL), px(144)), t.text, SIZE_SMALL, wrap = .None)
			}
		}
		// Adjustments change the sampled pose, never the bind transform.
		pose := rig.view.local[i]
		pose_row :: proc(text: string, v: [3]f32) {
			if row(SPACE_1) {
				if clay.UI()({layout = {sizing = {fixed(52), fit()}}}) {
					muted(text, SIZE_SMALL)
				}
				for x in v {
					if clay.UI()({layout = {sizing = {grow(), fit()}, childAlignment = {x = .Right}}}) {
						label(fmt.tprintf("%.3f", x), ui.theme.text, SIZE_SMALL, .Regular, .None)
					}
				}
			}
		}
		if row(SPACE_1) {
			if clay.UI()({layout = {sizing = {fixed(52), fit()}}}) {}
			for axis in ([3]string{"X", "Y", "Z"}) {
				if clay.UI()({layout = {sizing = {grow(), fit()}, childAlignment = {x = .Right}}}) {
					muted(axis, SIZE_SMALL)
				}
			}
		}
		cm := source.skeleton.unit_meters * 100
		pose_row("At rest", bone.rest.translation * cm)
		pose_row("Now", pose.translation * cm)
		pose_row("Scale", pose.scale)
	}
	if disclosure("retarget-presets-group", "Kind of skeleton", &review.presets) {
		mapping_presets(rig, source)
	} else {
		s.preset_menu = false
	}
	if s.save_message != "" {
		if banner(s.save_failed ? .Warning : .Success) {
			glyph(s.save_failed ? .Warning : .Success)
			banner_body("retarget-save-message", s.save_message)
		}
	}
	core, total, fingers, fingers_total := presenters.mapping_counts(rig.mapping)
	if !disclosure("retarget-core-group", fmt.tprintf("Body parts  %d / %d", core, total), &review.roles) {
		s.picker_role = -1
		return
	}
	if s.selected_role >= 0 {
		if row() {
			muted(fmt_tprint("Click its bone in the view: ", presenters.role_label(domain.Role(s.selected_role))), SIZE_SMALL)
			if link("retarget-role-cancel", "Cancel", size = SIZE_SMALL) {
				s.selected_role = -1
			}
		}
	}
	if column(0) {
		if row(SPACE_1) {
			column_head("Part", 88)
			column_head("Bone", 0)
			column_head("Sure", 40)
		}
		for role in domain.Role {
			if domain.role_is_core(role) {
				role_row(rig, source, role)
			}
		}
		closed := !s.show_fingers
		if disclosure("retarget-fingers", fmt.tprintf("Fingers  %d / %d", fingers, fingers_total), &closed) {
			for role in domain.Role {
				if !domain.role_is_core(role) {
					role_row(rig, source, role)
				}
			}
		} else if s.picker_role >= 0 && !domain.role_is_core(domain.Role(s.picker_role)) {
			s.picker_role = -1
		}
		s.show_fingers = !closed
	}
}

@(private = "file")
mapping_presets :: proc(rig: ^Retarget_Rig, source: ^usecases.Retarget_Source) {
	s := &app.retarget
	if row() {
		preset_id := clay.ID("retarget-preset")
		preset_text := rig.preset != "" ? preset_label(rig, rig.preset) : "Found by itself"
		if rig.preset == "" && rig.profile.creature != .None {
			preset_text = fmt_tprint("Auto: ", domain.CREATURE_NAMES[rig.profile.creature])
		}
		if rig.edited {
			preset_text = fmt_tprint(preset_text, ", edited")
		}
		if dropdown_button(preset_id, elide(preset_text, .Regular, pxu(SIZE_SMALL), px(136)), 176) {
			s.preset_menu = !s.preset_menu
			s.picker_role = -1
		}
		if hovered(preset_id) {
			tooltip(preset_text, .Regular)
		}
		if button("retarget-save-preset", "Save as…") {
			s.save_open = true
			s.save_message = ""
			field_set(&s.save_name, strings.trim_suffix(filepath.base(source.path), filepath.ext(source.path)))
			focus_on(clay.ID("retarget-save-name"))
		}
	}
	if s.save_open {
		if row() {
			_ = field("retarget-save-name", &s.save_name, "Name for it")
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
	}
	toyxyz_mapping_row()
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
		rig.tree.selected = -1
		selected = !selected
	}
	bone := rig.mapping.bones[role]
	if hovered(id) {
		s.hover_role = int(role)
	}
	if clay.UI(id)({
		layout = {sizing = {grow(), fixed(24)}, childGap = pxu(SPACE_1), childAlignment = {y = .Center}},
		backgroundColor = selected || bone >= 0 && bone == retarget_tree_selected() ? t.selection : (hovered(id) ? t.hover : clay.Color{}),
		border = {color = t.divider, width = {bottom = 1}},
	}) {
		swatch(bone >= 0 ? t.bones[presenters.role_group(role)] : t.disabled, 4)
		if clay.UI()({layout = {sizing = {fixed(80), fit()}}}) {
			label(presenters.role_label(role), t.text, SIZE_SMALL, selected ? .Semibold : .Regular, .None)
		}
		focused := focusable(cell)
		if clicked(cell) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
			focus_on(cell)
			picker_open(int(role), bone)
		}
		if clay.UI(cell)({
			layout = {sizing = {grow(), fixed(24)}, padding = pad(SPACE_1, 0), childAlignment = {y = .Center}},
			backgroundColor = hovered(cell) ? t.raised : clay.Color{},
			border = action_focus(focused || s.picker_role == int(role)),
		}) {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
				if bone >= 0 {
					name := source.skeleton.bones[bone].name
					label(elide(name, .Regular, pxu(SIZE_SMALL), px(100), from_start = true), t.text, SIZE_SMALL, wrap = .None)
					if hovered(cell) {
						tooltip(name, .Regular)
					}
				} else {
					muted("Not mapped", SIZE_SMALL)
				}
			}
			chevron()
		}
		if clay.UI()({layout = {sizing = {fixed(40), fit()}, childAlignment = {x = .Right, y = .Center}}}) {
			label(presenters.confidence_text(rig.mapping, role), confidence_color(rig.mapping, role), SIZE_SMALL, .Regular, .None)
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
	if s.tab == .Export && model_export_ready() && !s.model_export.closed {
		model_export_picker(&s.model_export, &s.rigs[.Source])
	} else {
		s.model_export.pick = .None
	}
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

// Float to the left of the inspector. Even the last finger's picker must
// fit on screen and stay outside the inspector's scrolling clip.
popup_frame :: proc(parent: clay.ElementId) -> clay.ElementDeclaration {
	t := ui.theme
	box := clay.GetElementData(parent).boundingBox
	y := clamp(box.y, px(40), max(px(40), ui.height - px(448)))
	return {
		layout = {sizing = {fixed(320), fit()}, padding = pad(SPACE_2, SPACE_2), childGap = pxu(SPACE_2), layoutDirection = .TopToBottom},
		floating = {
			attachTo = .Root,
			offset = {ui.width - px(604), y},
			zIndex = 20,
		},
		backgroundColor = t.raised,
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
		border = {color = t.border_strong, width = clay.BorderOutside(1)},
	}
}

// Whether a click landed outside a popup and what opened it.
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
	if clay.UI(id)(popup_frame(cell)) {
		section_label(fmt_tprint("Bone for ", presenters.role_label(role)))
		if i := retarget_tree_selected(); i >= 0 && rig.mapping.bones[role] != i {
			if row() {
				if button("retarget-picker-use", "Use the chosen one") {
					rig_assign(rig, role, i)
					s.picker_role = -1
					return
				}
				name := skeleton.bones[i].name
				label(elide(name, .Regular, pxu(SIZE_SMALL), px(168)), t.text, SIZE_SMALL, wrap = .None)
			}
			if other := rig.role_of[i]; other >= 0 {
				muted(fmt_tprint("Replaces ", presenters.role_label(domain.Role(other))), SIZE_SMALL)
			}
		}
		changed := field("retarget-picker-filter", &s.picker_filter, "Search bones")
		filter := strings.to_lower(strings.trim_space(field_text(&s.picker_filter)), context.temp_allocator)
		shown := make([dynamic]int, 0, len(skeleton.bones) + 1, context.temp_allocator)
		if filter == "" {
			append(&shown, -1)
		}
		at := 0
		for node, i in rig.tree.nodes {
			if filter == "" || strings.contains(node.name, filter) {
				if i == s.picker_index - 1 {
					at = len(shown)
				}
				append(&shown, i)
			}
		}
		if len(shown) == 0 {
			muted("No matching bones", SIZE_SMALL)
			return
		}
		list := clay.ID("retarget-picker-list")
		before := at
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
		if changed || at != before {
			retarget_reveal_row(list, at)
		}
		if clay.UI(list)({
			layout = {sizing = {grow(), clay.SizingFit({max = px(272)})}, layoutDirection = .TopToBottom},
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
				decl.layout.sizing.height = fixed(24)
				decl.layout.padding = pad(SPACE_2, 0)
				if clay.UI(row_id)(decl) {
					if bone < 0 {
						label("No bone", t.text_muted, SIZE_SMALL, wrap = .None)
						continue
					}
					// Shortened, not clipped: Clay clips 100 elements at most.
					room := px(320 - 4 * SPACE_2)
					taken := ""
					if other := rig.role_of[bone]; other >= 0 && other != int(role) {
						taken = presenters.role_label(domain.Role(other))
						room -= text_width(taken, .Regular, pxu(SIZE_SMALL)) + px(GAP)
					}
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
						label(elide(skeleton.bones[bone].name, .Regular, pxu(SIZE_SMALL), room), t.text, SIZE_SMALL, .Regular, .None)
					}
					if taken != "" {
						label(taken, t.text_muted, SIZE_SMALL, wrap = .None)
					}
				}
			}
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
	if clay.UI(id)(popup_frame(opener)) {
		auto_id := clay.ID("retarget-preset-auto")
		if clicked(auto_id) {
			s.preset_menu = false
			rig_apply_preset(rig, nil)
		}
		if clay.UI(auto_id)(list_row(auto_id, rig.preset == "" && !rig.edited)) {
			label("Find it", t.text, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			label("by names and shape", t.text_muted, SIZE_SMALL, wrap = .None)
		}
		presets: []domain.Preset
		if s.presets != nil && job_done(s.presets) {
			presets = s.presets.presets
		}
		if len(presets) == 0 {
			muted("Reading the list…", SIZE_SMALL)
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
	rig := &s.rigs[s.side]
	source := rig_source(rig)
	if source == nil {
		muted("Open a file with bones to see what was found in it.")
		return
	}
	profile := rig.profile
	key_values({
		{"Kind", profile.creature != .None ? domain.CREATURE_NAMES[profile.creature] : presenters.rig_kind_word(profile.kind)},
		{"Height", fmt.tprintf("%.0f cm", profile.height * source.skeleton.unit_meters * 100)},
		{"Up", fmt.tprint(source.skeleton.up_axis)},
		{"Limbs", fmt.tprintf("%d", len(profile.limbs))},
	}, mono_values = false, label_width = 80)

	if disclosure("retarget-trunk-group", "Trunk", &review.trunk) {
		if len(profile.trunk) == 0 {
			muted("No trunk found.", SIZE_SMALL)
		}
		for chain, i in profile.trunk {
			if row(SPACE_2) {
				label(fmt.tprintf("Part %d", i + 1), t.text_muted, SIZE_SMALL, wrap = .None)
				label(presenters.chain_span(source.skeleton, chain), t.text, SIZE_SMALL, .Regular)
			}
		}
	}

	if !disclosure("retarget-limbs-group", "Limbs", &review.limbs) {
		return
	}
	if len(profile.limbs) == 0 {
		muted("No limbs found.", SIZE_SMALL)
		return
	}
	if column(SPACE_1) {
		for limb in profile.limbs {
			if clay.UI()({layout = {sizing = {grow(), fit()}, padding = pad(0, SPACE_1), childGap = pxu(SPACE_2)}, border = {color = t.divider, width = {top = 1}}}) {
				if clay.UI()({layout = {sizing = {fixed(84), fit()}, layoutDirection = .TopToBottom}}) {
					label(limb.slot, t.text, SIZE_SMALL, .Semibold)
					label(domain.limb_role_name(limb.role), t.text_muted, SIZE_SMALL)
				}
				if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
					label(presenters.chain_span(source.skeleton, limb.chain), t.text, SIZE_SMALL, .Regular)
					if limb.contact_bone >= 0 {
						label(fmt.tprintf("Stands on %s, lower than %.0f%% of the height and slower than %.0f%% of it a second", source.skeleton.bones[limb.contact_bone].name, limb.contact.height * 100, limb.contact.speed * 100), t.text_muted, SIZE_SMALL)
					}
				}
			}
		}
	}
}

options_tab :: proc() {
	s := &app.retarget
	adjustment_panel()
	if disclosure("retarget-pipeline", "What is done", &review.pipeline) {
		for pass in domain.Retarget_Pass {
			if pass == .Baseline {
				continue
			}
			built := domain.RETARGET_PASSES[pass] != nil
			on := pass in s.options.passes && built
			if row() {
				if check("retarget-pass", presenters.RETARGET_PASS_LABELS[pass], &on, enabled = built, index = u32(pass)) {
					if on {
						s.options.passes += {pass}
					} else {
						s.options.passes -= {pass}
					}
					options_changed()
				}
			}
		}
	}
	if disclosure("retarget-pose-group", "Pose and travel", &review.pose_options) {
		baseline_options()
	}
	if disclosure("retarget-reach-group", "Reach of arms and legs", &review.reach) {
		reach_options()
	}
	if disclosure("retarget-feet-group", "Standing feet", &review.feet) {
		foot_contact_options()
	}
	if disclosure("retarget-patch-group", "Build it from its own clips", &review.patch) {
		patch_options()
	}
}

// How the pose is copied, live: each change remakes the character's preview.
@(private = "file")
baseline_options :: proc() {
	s := &app.retarget
	b := &s.options.baseline

	if row() {
		option_label("Start pose", true)
		pose := int(b.reference)
		if segmented("retarget-reference", {"Auto", "T", "A", "Rest"}, &pose) {
			b.reference = domain.Reference_Pose(pose)
			options_changed()
		}
	}
	tip("Both bodies are put into this pose first, so that they start alike. Auto takes the character's own. Rest leaves both as their files have them.")
	if row() {
		option_label("Arms down (°)", true)
		number_field(.A_Pose_Angle, &b.a_pose_angle, 0, 90)
	}
	tip("For A: how far the arms hang below level.")

	if check("retarget-proportion-trick", "Keep its own posture", &b.proportion_trick) {
		options_changed()
	}
	tip("The parts ticked below move as much as in the animation, and stay in the character's own posture.")
	for part in domain.Natural_Part {
		on := part in b.natural
		if check("retarget-natural", fmt_tprint("Its own ", presenters.NATURAL_NAMES[part]), &on, enabled = b.proportion_trick, index = u32(part)) {
			if on {
				b.natural += {part}
			} else {
				b.natural -= {part}
			}
			options_changed()
		}
	}
	if row() {
		can_reference := b.proportion_trick && len(s.adjust.changes) == 0
		option_label("Link the clips", can_reference)
		if check("retarget-source-proportions", "", &s.source_proportions, enabled = can_reference) {
			options_changed()
		}
	}
	tip("Plays the clips of the other model from where they are, without a copy.")

	if row() {
		option_label("Twist bones", true)
		mode := int(b.twist)
		if segmented("retarget-twist", {"Auto", "Always", "Follow"}, &mode) {
			b.twist = domain.Twist_Mode(mode)
			options_changed()
		}
	}
	tip("Bones that turn with the arm or leg, so that the skin does not pinch. Auto turns those the animation does not have. Always turns all of them. Follow turns none.")
	if row() {
		option_label("Twist ×", true)
		number_field(.Twist_Amount, &b.twist_amount, 0, 2)
	}
	tip("How much of the arm's or leg's turn they take. 1 is all of it.")

	if row() {
		option_label("Travel ×", true)
		number_field(.Root_Scale, &b.root_scale, 0, 1000)
	}
	tip("How far it goes, against the animation. 0 finds it from how high the hips are.")
	if check("retarget-in-place", "In place", &b.in_place) {
		options_changed()
	}
	if check("retarget-by-name", "Move other bones of the same name", &b.carry_by_name) {
		options_changed()
	}
	if check("retarget-offsets", "Let bones move away from their joint", &b.carry_offsets) {
		options_changed()
	}
	if row() {
		option_label("Smallest bone", true)
		number_field(.Min_Bone, &b.min_bone, 0, 0.5)
	}
	tip("Bones smaller than this share of the height are not turned to match: 0.005 is half a percent.")
}

// How standing feet are held, live: each change remakes the character's preview.
@(private = "file")
foot_contact_options :: proc() {
	c := &app.retarget.options.contacts

	if row() {
		option_label("Toe height ×", true)
		number_field(.Toe_Height, &c.toe_height_scale, 0, 10)
	}
	tip("How high a toe may be and still stand. 1 is the usual, 2 is twice as high.")
	if row() {
		option_label("Toe speed ×", true)
		number_field(.Toe_Speed, &c.toe_speed_scale, 0, 10)
	}
	tip("How fast a toe may move and still stand. 1 is the usual, 2 is twice as fast.")
	if row() {
		option_label("Heel speed", true)
		number_field(.Heel_Speed, &c.heel_speed, 0, 10)
	}
	tip("A heel slower than this stands, in body heights a second.")
	if row() {
		option_label("Paw or hoof", true)
		number_field(.Toe_Joint, &c.toe_joint, 0, 1)
	}
	tip("A foot bone that starts higher than this share of the height is a paw or a hoof and stands on its tip.")
	if row() {
		option_label("Uneven feet", true)
		number_field(.Own_Ground, &c.own_ground, 0, 1)
	}
	tip("Feet of one body may stand this much higher than others, as a share of the height.")
	if row() {
		option_label("Floor from clip", true)
		number_field(.Clip_Ground, &c.clip_ground, 0, 1)
	}
	tip("When the feet stand further from the floor than this share of the height, the floor is taken to be where they stand.")
	if row() {
		option_label("Join gaps (s)", true)
		number_field(.Fill_Gap, &c.fill_gap, 0, 2)
	}
	tip("A foot that leaves the ground for less time than this still stands.")
	if row() {
		option_label("Shortest stand (s)", true)
		number_field(.Min_Contact, &c.min_contact, 0, 2)
	}
	tip("A foot that stands for less time than this does not count as standing.")
	if row() {
		option_label("Ease in, out (s)", true)
		number_field(.Contact_Blend, &c.blend, 0, 2)
	}
	tip("How long a foot takes to come to its place, and to leave it.")

	if check("retarget-plant", "Hold standing feet still", &c.plant) {
		options_changed()
	}
	if check("retarget-keep-above", "Keep feet above the floor", &c.keep_above) {
		options_changed()
	}
	if check("retarget-lower-hips", "Move the hips so that the legs reach", &c.lower_hips) {
		options_changed()
	}
	if row() {
		option_label("Straightest leg", true)
		number_field(.Max_Reach, &c.max_reach, 0.5, 1)
	}
	tip("How far a leg may stretch. 1 is all of its length.")

	if row() {
		option_label("Walk in place: speed", true)
		number_field(.Treadmill, &c.treadmill, 0, 10)
	}
	tip("A walk in place is found when the feet slide back together faster than this, in body heights a second.")
	if row() {
		option_label("Walk in place: feet", true)
		number_field(.Treadmill_Votes, &c.treadmill_votes, 1, 10)
	}
	tip("How many times more feet have to slide back than stand still.")
	if row() {
		option_label("Walk in place ×", true)
		number_field(.Treadmill_Speed, &c.treadmill_speed, 1, 10)
	}
	tip("The speeds for toes and heels count this many times more in a walk in place.")

	if row() {
		option_label("Legs move", true)
		solver := int(c.solver)
		if segmented("retarget-leg-solver", {"With the body", "Alone"}, &solver) {
			c.solver = domain.Leg_Solver(solver)
			options_changed()
		}
	}
	tip("With the body lets the rest of the body give way. Alone moves each leg by itself. No bone gets longer.")
	if row() {
		option_label("Tries, with body", true)
		iterations := f32(c.pbik_iterations)
		number_field(.Pbik_Iterations, &iterations, 1, 200)
		c.pbik_iterations = int(iterations)
	}
	if row() {
		option_label("Tries, each leg", true)
		iterations := f32(c.iterations)
		number_field(.Fabrik_Iterations, &iterations, 0, 500)
		c.iterations = int(iterations)
	}
	tip("More tries put the feet more exactly in their place, and take longer.")
	if row() {
		option_label("Close enough", true)
		number_field(.Fabrik_Tolerance, &c.tolerance, 0, 0.01)
	}
	tip("How near to its place a foot has to come, as a share of the height.")

	if check("retarget-footsteps", "Footstep events", &c.footsteps) {
		options_changed()
	}
	tip("Marks where each foot comes down, as s&box's own walks do, so that steps are heard.")
	if row() {
		option_label("Footstep volume", true)
		number_field(.Footstep_Volume, &c.footstep_volume, 0, 1)
	}
	tip("How loud the steps are, from 0 to 1. s&box's own walks have 0.75.")
}

option_label :: proc(text: string, enabled: bool) {
	t := ui.theme
	if clay.UI()({layout = {sizing = {fixed(LABEL_WIDTH), fit()}}}) {
		label(text, enabled ? t.text_muted : t.disabled, SIZE_SMALL)
	}
}

number_field :: proc(which: Number_Option, value: ^f32, low, high: f32) {
	step: f32 = 0.01
	#partial switch which {
	case .A_Pose_Angle, .Pbik_Iterations, .Fabrik_Iterations:
		step = 1
	case .Min_Bone, .Toe_Joint, .Own_Ground, .Clip_Ground:
		step = 0.001
	case .Fabrik_Tolerance:
		step = 0.00001
	case .Reach_Hip_Offset, .Reach_Source_Floor_Offset, .Reach_Target_Floor_Offset, .Reach_Heel_Up, .Reach_Heel_Forward, .Reach_Ball_Up, .Reach_Ball_Forward:
		step = 0.5
	}
	if scrub("retarget-option", "", value, step, low, high, u32(which)) {
		options_changed()
	}
}

export_tab :: proc() {
	s := &app.retarget
	if model_export_ready() && disclosure("retarget-source-model", "The opened file as a model", &s.model_export.closed) {
		model_export_panel(&s.model_export, &s.rigs[.Source])
	}
	if disclosure("retarget-variants", "More of each clip", &review.variants) {
		if row() {
			option_label("Mirror", true)
			_ = check("retarget-export-mirror", "_mirror", &s.variants.mirror)
		}
		if row() {
			option_label("Additive", true)
			on := s.variants.additive != .None
			if check("retarget-export-additive", "_delta", &on) {
				s.variants.additive = on ? .First_Frame : .None
			}
		}
		if s.variants.additive != .None {
			reference := int(s.variants.additive) - int(usecases.Additive_Reference.First_Frame)
			if segmented("retarget-additive-mode", presenters.ADDITIVE_REFERENCE_NAMES[:], &reference) {
				s.variants.additive = usecases.Additive_Reference(reference + int(usecases.Additive_Reference.First_Frame))
			}
			if s.variants.additive == .Clip_Frame {
				_ = field("retarget-additive-reference", &s.additive_reference, "CLIP:FRAME (Idle:0)")
			}
		}
	}
}
