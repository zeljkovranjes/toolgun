package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import weapon "../domain/weapon"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// The Weapon Importer's Sounds page: what is heard for each action and what
// is seen as the weapon goes off. Every change is one of the setup, read
// again with the weapon and heard in its test.

Sounds_State :: struct {
	// What a file dialog was opened for.
	action:    weapon.Sound_Action,
	effect:    weapon.Effect_Kind,
	eject:     [3]Field,
	eject_for: int,
	prefabs:   [weapon.Effect_Kind]Field,
	fields_for: int,
}

weapon_page_sounds :: proc() {
	s := &app.weapon.sounds
	session := weapon_session()
	if session == nil {
		muted("Open a weapon to choose its sounds.")
		return
	}
	setup := &session.setup
	section_label("Sounds")
	if !weapon.stats_apply(setup.type) {
		muted("An item has no sounds of its own. Choose another type under File.", SIZE_SMALL)
		return
	}
	muted("Baked with the weapon. Several files take turns.", SIZE_SMALL)
	for action in weapon.Sound_Action {
		if weapon.sound_applies(setup.type, action) {
			sound_row(setup, action)
		}
	}
	if weapon_audio_has(.Reload) && (weapon_audio_has(.Magazine_Out) || weapon_audio_has(.Magazine_In) || weapon_audio_has(.Bolt)) {
		muted("The Reload sound covers all of it, so the magazine and bolt sounds are not played.", SIZE_SMALL)
	}
	if note := weapon_audio_note(); note != "" {
		muted(note, SIZE_SMALL)
	}
	kinds := 0
	for kind in weapon.Effect_Kind {
		if weapon.effect_applies(setup, kind) {
			if kinds == 0 {
				divider()
				section_label("Effects")
			}
			kinds += 1
			effect_row(setup, kind)
		}
	}
	if weapon.is_firearm(setup.type) && setup.effects[.Shell].use != .Off {
		eject_rows(session)
	}
	s.fields_for = app.weapon.read_count
}

@(private = "file")
sound_row :: proc(setup: ^weapon.Weapon_Setup, action: weapon.Sound_Action) {
	t := ui.theme
	choice := &setup.sounds[action]
	info := weapon.SOUND_ACTIONS[action]
	names := make([dynamic]string, context.temp_allocator)
	for sound in app.weapon.shown.weapon.sounds.found.sounds {
		if sound.action == action {
			append(&names, file_name(sound.path))
		}
	}
	text := choice.use == .Off ? "Off" : len(names) == 0 ? "None" : len(names) == 1 ? names[0] : fmt.tprintf("%s + %d", names[0], len(names) - 1)
	at := u32(action)
	if row(SPACE_2) {
		label(info.label, len(names) > 0 ? t.text : t.text_muted, SIZE_SMALL, .Semibold, .None)
		cell := clay.ID("weapon-sound-name", at)
		if clay.UI(cell)({layout = {sizing = {grow(), fit()}, childAlignment = {x = .Right}}, clip = {horizontal = true}}) {
			label(elide(text, .Regular, pxu(SIZE_SMALL), element_width(cell)), t.text_muted, SIZE_SMALL, wrap = .None)
			if len(names) > 0 && hovered(cell) {
				tooltip(strings.join(names[:], ", ", context.temp_allocator))
			}
		}
	}
	if row(SPACE_2) {
		if button("weapon-sound-choose", choice.use == .Files ? "Change…" : "Choose…", index = at) {
			app.weapon.sounds.action = action
			dialog_open_file(.Weapon_Sound, many = true)
		}
		if button("weapon-sound-play", "Play", enabled = len(names) > 0, index = at) {
			weapon_audio_play(action, false)
		}
		if choice.use != .Auto && link("weapon-sound-auto", "Automatic", at, size = SIZE_SMALL) {
			choice^ = {}
			weapon_setup_changed()
		}
		if choice.use != .Off && len(names) > 0 && link("weapon-sound-off", "Off", at, size = SIZE_SMALL) {
			choice^ = {use = .Off}
			weapon_setup_changed()
		}
	}
	for skipped in app.weapon.shown.weapon.sounds.found.skipped {
		for file in choice.files {
			if choice.use == .Files && file == skipped.path {
				label(fmt.tprintf("%s is not heard: %s.", file_name(file), skipped.reason), t.error, SIZE_SMALL)
			}
		}
	}
}

// Files chosen for an action's sound.
weapon_sound_choose :: proc(action: weapon.Sound_Action, paths: []string) {
	session := weapon_session()
	if session == nil {
		return
	}
	files := make([dynamic]string, ui.ctx.allocator)
	for path in paths {
		if weapon.attach_sound_fits(path) {
			append(&files, strings.clone(path, ui.ctx.allocator))
		}
	}
	if len(files) > 0 {
		session.setup.sounds[action] = {.Files, files}
		weapon_setup_changed()
	}
}

// Sounds dropped on the page go to the actions their names say.
weapon_sounds_drop :: proc(paths: []string) {
	session := weapon_session()
	if session == nil {
		return
	}
	chosen: [weapon.Sound_Action][dynamic]string
	for path in paths {
		if !weapon.attach_sound_fits(path) {
			continue
		}
		stem := strings.to_lower(file_name(path), context.temp_allocator)
		action, _, ok := weapon.sound_action(stem[:strings.last_index_byte(stem, '.')], session.setup.type)
		if !ok {
			action = weapon.is_firearm(session.setup.type) ? .Fire : session.setup.type == .Throwable ? .Throw : .Swing
		}
		if chosen[action] == nil {
			chosen[action] = make([dynamic]string, ui.ctx.allocator)
		}
		append(&chosen[action], strings.clone(path, ui.ctx.allocator))
	}
	any := false
	for files, action in chosen {
		if len(files) > 0 {
			session.setup.sounds[action] = {.Files, files}
			any = true
		}
	}
	if any {
		weapon_setup_changed()
	}
}

@(private = "file")
effect_row :: proc(setup: ^weapon.Weapon_Setup, kind: weapon.Effect_Kind) {
	t := ui.theme
	effect := &setup.effects[kind]
	names := weapon.EFFECT_KEYS[kind]
	label(names[1], t.text, SIZE_SMALL, .Semibold, .None)
	use := int(effect.use)
	if segmented(fmt.tprintf("weapon-effect-%s", names[0]), {"s&box's own", "Off", "Own prefab"}, &use) {
		effect.use = weapon.Effect_Use(use)
		weapon_setup_changed()
	}
	if effect.use != .Own {
		return
	}
	f := &app.weapon.sounds.prefabs[kind]
	if app.weapon.sounds.fields_for != app.weapon.read_count && ui.focus != clay.ID(fmt.tprintf("weapon-prefab-%s", names[0])).id {
		field_set(f, effect.prefab)
	}
	if row(SPACE_2) {
		text := strings.trim_space(field_text(f))
		if field(fmt.tprintf("weapon-prefab-%s", names[0]), f, "effects/flash.prefab", path = true, invalid = text != "" && !strings.has_suffix(text, ".prefab")) {
			text = strings.trim_space(field_text(f))
			if strings.has_suffix(text, ".prefab") {
				effect.prefab = strings.clone(text, ui.ctx.allocator)
				weapon_setup_changed()
			}
		}
		if button("weapon-effect-choose", "Browse…", index = u32(kind)) {
			app.weapon.sounds.effect = kind
			dialog_open_file(.Weapon_Effect)
		}
	}
	if effect.prefab == "" {
		muted("Choose a prefab in the project. Until then s&box's own is used.", SIZE_SMALL)
	}
}

weapon_effect_choose :: proc(kind: weapon.Effect_Kind, path: string) {
	session := weapon_session()
	if session == nil || !strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".prefab") {
		return
	}
	session.setup.effects[kind] = {.Own, strings.clone(path, ui.ctx.allocator)}
	app.weapon.sounds.fields_for = 0
	weapon_setup_changed()
}

// Where the casings come out, by hand or found, and when.
@(private = "file")
eject_rows :: proc(session: ^usecases.Weapon_Session) {
	s := &app.weapon.sounds
	t := ui.theme
	setup := &session.setup
	e, has := setup.eject.?
	if s.eject_for != app.weapon.read_count {
		s.eject_for = app.weapon.read_count
		for &f, k in s.eject {
			field_set(&f, has ? presenters.short_number(e.canonical[k]) : "")
		}
	}
	if !has {
		label("No side to throw shells from was found. Type its place to have them.", t.warning, SIZE_SMALL)
	}
	at: weapon.Vec3
	valid, changed := true, false
	if row(SPACE_1) {
		for name, k in ([3]string{"X", "Y", "Z"}) {
			label(name, t.text_muted, SIZE_SMALL, wrap = .None)
			v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.eject[k])))
			if field(fmt.tprintf("weapon-eject-%d", k), &s.eject[k], "0", invalid = !ok && has, width = 54) {
				changed = true
				v, ok = strconv.parse_f32(strings.trim_space(field_text(&s.eject[k])))
			}
			at[k] = v
			valid &&= ok
		}
		if button("weapon-eject-auto", "Auto", enabled = has && e.manual) {
			e.manual = false
			setup.eject = e
			weapon_setup_changed()
		}
	}
	if changed && valid {
		weapon.eject_set(setup, session.analysis, at)
		weapon_setup_changed()
	}
	if has {
		seconds: f32
		events, asset, animations := setup.events[:], &session.analysis.asset, setup.weapon_animations
		if arms := session.arms; arms != nil {
			events, asset, animations = arms.events[:], &arms.rig.asset, arms.animations
		}
		if clip := weapon.find_clip(asset, animations[.Fire].clip); clip != nil {
			seconds = weapon.shell_delay(setup.type, events, weapon.duration(clip^))
		}
		muted(seconds > 0 ? fmt.tprintf("Inches in the weapon's space. Out %s s after the shot, as its clip works the action.", presenters.short_number(seconds)) : "Inches in the weapon's space. Out with the shot.", SIZE_SMALL)
	}
}
