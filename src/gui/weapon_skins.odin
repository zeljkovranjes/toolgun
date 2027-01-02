package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import weapon "../domain/weapon"
import "../presenters"
import clay "../vendor/clay"

// The Weapon Importer's Skins page: other looks for the weapon, each an
// image, a folder of images or a colour, seen on it at once.

Skins_State :: struct {
	// The look shown: 0 the weapon's own, else a skin's number and one.
	shown:      int,
	name:       Field,
	tint:       [3]Field,
	fields_for: int,
	fields_at:  int,
}

@(private = "file")
TINTS := [?]struct {
	name:  string,
	color: weapon.Vec3,
}{{"Red", {1, 0.25, 0.2}}, {"Green", {0.45, 0.75, 0.35}}, {"Blue", {0.3, 0.5, 1}}, {"Gold", {1, 0.76, 0.3}}, {"Sand", {0.87, 0.75, 0.55}}, {"Black", {0.18, 0.18, 0.2}}}

// The skin the preview shows, -1 for the weapon's own look.
weapon_skin_shown :: proc() -> int {
	session := weapon_session()
	if session == nil || app.weapon.skins.shown > len(session.skins) {
		return -1
	}
	return app.weapon.skins.shown - 1
}

weapon_page_skins :: proc() {
	s := &app.weapon.skins
	t := ui.theme
	session := weapon_session()
	if session == nil {
		muted("Open a weapon to give it skins.")
		return
	}
	setup := &session.setup
	section_label("Skins")
	if !weapon.stats_apply(setup.type) {
		muted("An item is baked without a weapon to change. Choose another type under File.", SIZE_SMALL)
		return
	}
	if len(setup.skins) == 0 {
		muted("Give the weapon other looks to change between in the game.", SIZE_SMALL)
	} else {
		muted("The one switched on is the first. Your code changes it in the game with SetSkin, or with the list ToolgunList turns on.", SIZE_SMALL)
	}
	s.shown = clamp(s.shown, 0, len(setup.skins))
	first := 0
	for skin, i in setup.skins {
		first = skin.first ? i + 1 : first
	}
	remove := -1
	if column(SPACE_1) {
		for i in 0 ..= len(setup.skins) {
			id := clay.ID("weapon-skin-row", u32(i))
			focused := focusable(id)
			if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
				s.shown, s.fields_for = i, 0
				focus_on(id)
			}
			chosen := i == s.shown
			if clay.UI(id)({
				layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_1), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
				backgroundColor = chosen ? t.selection : hovered(id) ? t.hover : t.raised,
				border = action_focus(focused),
				cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			}) {
				cell := clay.ID("weapon-skin-name", u32(i))
				if clay.UI(cell)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, clip = {horizontal = true}}) {
					if i == 0 {
						label(weapon.SKIN_OWN, t.text, SIZE_SMALL, chosen ? .Semibold : .Regular, .None)
						label("The weapon's own look", t.text_muted, SIZE_SMALL, wrap = .None)
					} else {
						error := i - 1 < len(session.skins) ? session.skins[i - 1].error : ""
						label(setup.skins[i - 1].name, t.text, SIZE_SMALL, chosen ? .Semibold : .Regular, .None)
						label(presenters.weapon_skin_text(setup.skins[i - 1], error), error != "" ? t.error : t.text_muted, SIZE_SMALL, wrap = .None)
					}
				}
				if len(setup.skins) > 0 {
					on := first == i
					if check("weapon-skin-first", "", &on, index = u32(i)) && on {
						for &skin, k in setup.skins {
							skin.first = k + 1 == i
						}
						weapon_setup_changed()
					}
				}
				if i > 0 && link("weapon-skin-remove", "Remove", u32(i), size = SIZE_SMALL) {
					remove = i - 1
				}
			}
		}
	}
	if remove >= 0 {
		ordered_remove(&setup.skins, remove)
		s.shown, s.fields_for = 0, 0
		weapon_setup_changed()
	} else if s.shown > 0 && s.shown <= len(setup.skins) {
		divider()
		skin_details(setup, s.shown - 1)
	}
	divider()
	section_label("Add")
	if row(SPACE_2) {
		if button("weapon-skin-image", "Image…") {
			dialog_open_file(.Weapon_Skin_Image, many = true)
		}
		if button("weapon-skin-folder", "Folder…") {
			dialog_open_folder(.Weapon_Skin_Folder)
		}
		if button("weapon-skin-color", "Colour") {
			weapon_skin_add({name = weapon.skin_name_free(setup.skins[:], TINTS[0].name, context.temp_allocator), tint = TINTS[0].color})
		}
	}
	muted("A folder's images go to the materials they are named after.", SIZE_SMALL)
}

weapon_skin_add :: proc(skin: weapon.Skin) {
	if session := weapon_session(); session != nil {
		skin := skin
		skin.name, skin.source = strings.clone(skin.name, ui.ctx.allocator), strings.clone(skin.source, ui.ctx.allocator)
		append(&session.setup.skins, skin)
		app.weapon.skins.shown, app.weapon.skins.fields_for = len(session.setup.skins), 0
		weapon_setup_changed()
	}
}

weapon_skin_add_files :: proc(paths: []string) {
	for path in paths {
		if session := weapon_session(); session != nil {
			weapon_skin_add(weapon.skin_from_file(path, session.setup.skins[:], context.temp_allocator))
		}
	}
}

@(private = "file")
skin_details :: proc(setup: ^weapon.Weapon_Setup, index: int) {
	s := &app.weapon.skins
	t := ui.theme
	skin := &setup.skins[index]
	if s.fields_for != app.weapon.read_count || s.fields_at != index {
		// Not under the cursor of one who is typing.
		typing := s.fields_at == index && s.fields_for != 0
		s.fields_for, s.fields_at = app.weapon.read_count, index
		if !typing {
			field_set(&s.name, skin.name)
			for &f, k in s.tint {
				field_set(&f, presenters.short_number(skin.tint[k]))
			}
		}
	}
	name := strings.trim_space(field_text(&s.name))
	taken := weapon.skin_index(setup.skins[:], name)
	if field("weapon-skin-label", &s.name, "Name", invalid = name == "" || taken >= 0 && taken != index || strings.equal_fold(name, weapon.SKIN_OWN)) {
		name = strings.trim_space(field_text(&s.name))
		taken = weapon.skin_index(setup.skins[:], name)
		if name != "" && taken < 0 && !strings.equal_fold(name, weapon.SKIN_OWN) {
			skin.name = strings.clone(name, ui.ctx.allocator)
			weapon_setup_changed()
		}
	}
	session := weapon_session()
	if len(session.materials.materials) > 1 {
		names := make([dynamic]string, context.temp_allocator)
		append(&names, "All it fits")
		picked := 0
		for m, i in session.materials.materials {
			append(&names, m.name)
			if strings.equal_fold(m.name, skin.material) {
				picked = i + 1
			}
		}
		label("Material", t.text_muted, SIZE_SMALL, wrap = .None)
		was := picked
		choice_grid("weapon-skin-material", names[:], &picked, 2)
		if picked != was {
			skin.material = picked == 0 ? "" : session.materials.materials[picked - 1].name
			weapon_setup_changed()
		}
	}
	tint_set :: proc(skin: ^weapon.Skin, color: weapon.Vec3) {
		if skin.tint != color && (skin.source != "" || color != weapon.SKIN_WHITE) {
			skin.tint = color
			weapon_setup_changed()
		}
	}
	if row(SPACE_1) {
		for swatch, i in TINTS {
			id := clay.ID("weapon-skin-tint", u32(i))
			focused := focusable(id)
			if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
				focus_on(id)
				tint_set(skin, swatch.color)
				s.fields_for = 0
			}
			if hovered(id) {
				tooltip(swatch.name)
			}
			chosen := skin.tint == swatch.color
			if clay.UI(id)({
				layout = {sizing = {fixed(28), fixed(22)}},
				backgroundColor = {swatch.color.x * 255, swatch.color.y * 255, swatch.color.z * 255, 255},
				border = focused ? action_focus(true) : {color = chosen ? t.text : t.divider, width = clay.BorderOutside(chosen ? 2 : 1)},
				cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			}) {}
		}
	}
	color := skin.tint
	valid, changed := true, false
	if row(SPACE_1) {
		label("Tint", t.text_muted, SIZE_SMALL, .Semibold, .None)
		for channel, k in ([3]string{"R", "G", "B"}) {
			label(channel, t.text_muted, SIZE_SMALL, wrap = .None)
			v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.tint[k])))
			if field(fmt.tprintf("weapon-skin-tint-%d", k), &s.tint[k], "1", invalid = !ok || v < 0 || v > 1, width = 50) {
				changed = true
				v, ok = strconv.parse_f32(strings.trim_space(field_text(&s.tint[k])))
			}
			color[k] = v
			valid &&= ok && v >= 0 && v <= 1
		}
	}
	if changed && valid {
		tint_set(skin, color)
	}
	if skin.source != "" {
		path_line("weapon-skin-source", skin.source, t.text_muted)
	}
}
