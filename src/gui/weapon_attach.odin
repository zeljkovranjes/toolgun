package main

import "core:fmt"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import weapon "../domain/weapon"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"
import "raster"

// The Weapon Importer's Attach page: what can be fitted to the gun, toolgun's
// own parts or model files, each moved, turned and set by hand and seen on
// the gun at once.

@(private = "file")
Attach_Field :: enum {
	Name,
	X,
	Y,
	Z,
	Pitch,
	Yaw,
	Roll,
	Scale,
	Aim,
	Lens_X,
	Lens_Y,
	Lens_Z,
	Lens_Size,
	Reticle_Size,
	Reticle_Line,
	Rim,
	Tint_R,
	Tint_G,
	Tint_B,
	Night_R,
	Night_G,
	Night_B,
	Night_Brightness,
	Night_Contrast,
	Night_Grain,
}

Attach_State :: struct {
	// Once edited, the list goes with every later read; the shown setup's
	// own until then.
	edited:   bool,
	list:     [dynamic]weapon.Attachment,
	selected: int,
	// Looked through its sight in the first-person preview.
	aiming:   bool,
	fields:   [Attach_Field]Field,
	stats:    [weapon.Attach_Stat]Field,
	// What the fields were filled from.
	fields_of: int,
	fields_at: int,
	// Models read for parts the shown read did not have.
	reading:  ^Job,
	read:     ^Job,
	// As drawn, made again for another read.
	arena:    virtual.Arena,
	built:    int,
	views:    []Attach_View,
}

Attach_View :: struct {
	part:      ^usecases.Weapon_Attachment,
	materials: []raster.Material,
	tints:     [][4]f32,
	triangles: []int,
}

// The attachments of the weapon shown.
weapon_attachments :: proc() -> []weapon.Attachment {
	session := weapon_session()
	return session == nil ? nil : session.setup.attachments[:]
}

// The model read for an attachment, or nil while it is read.
weapon_attach_model :: proc(part: weapon.Attachment) -> ^usecases.Weapon_Attachment {
	read, _ := attach_model(part)
	return read
}

// The same, and whether its lens and reticle are the ones it has now.
@(private = "file")
attach_model :: proc(part: weapon.Attachment) -> (read: ^usecases.Weapon_Attachment, whole: bool) {
	s := &app.weapon
	if s.shown == nil || !s.shown.ok {
		return
	}
	if job := s.attach.read; job != nil {
		if read, whole = usecases.weapon_attachment_of(job.weapon.parts.read, part); whole {
			return
		}
	}
	if shown, ok := usecases.weapon_attachment_of(s.shown.weapon.preview.parts.read, part); ok || read == nil {
		return shown, ok
	}
	return
}

// The shot sound read from a file, or nil while it is read.
weapon_attach_sound :: proc(path: string) -> ^Attach_Sound {
	s := &app.weapon
	if path == "" {
		return nil
	}
	for job in ([2]^Job{s.shown, s.attach.read}) {
		if job == nil || !job.ok {
			continue
		}
		for &sound in job.weapon.shots {
			if sound.path == path {
				return &sound
			}
		}
	}
	return nil
}

// Whether any attachment brings a sound of its own.
weapon_attach_heard :: proc() -> bool {
	for part in weapon_attachments() {
		if part.sound != "" {
			return true
		}
	}
	return false
}

weapon_attach_drop :: proc() {
	s := &app.weapon.attach
	job_drop(&s.reading)
	job_drop(&s.read)
	virtual.arena_destroy(&s.arena)
}

// Back to a file's own list, for another weapon.
weapon_attach_clear :: proc() {
	s := &app.weapon.attach
	s.edited, s.selected, s.aiming, s.fields_of = false, 0, false, 0
	s.list = nil
	job_drop(&s.read)
}

weapon_attach_poll :: proc() {
	s := &app.weapon.attach
	if s.reading != nil && job_done(s.reading) {
		job_drop(&s.read)
		s.read, s.reading, s.views = s.reading, nil, nil
	}
	session := weapon_session()
	if session == nil {
		return
	}
	if s.edited {
		session.setup.attachments = s.list
	}
	if s.reading == nil {
		for part in session.setup.attachments {
			if _, whole := attach_model(part); !whole || part.sound != "" && weapon_attach_sound(part.sound) == nil {
				job := job_new(.Weapon_Attach)
				job.weapon.mounts = session.mounts
				job.weapon.request.attachments = attach_copy(session.setup.attachments[:], virtual.arena_allocator(&job.arena))
				s.reading = job_go(job)
				break
			}
		}
	}
}

@(private = "file")
attach_copy :: proc(list: []weapon.Attachment, allocator := context.allocator) -> []weapon.Attachment {
	out := make([]weapon.Attachment, len(list), allocator)
	for part, i in list {
		out[i] = part
		out[i].name, out[i].source = strings.clone(part.name, allocator), strings.clone(part.source, allocator)
		out[i].sound = strings.clone(part.sound, allocator)
		out[i].lens_file = strings.clone(part.lens_file, allocator)
		out[i].look.image = strings.clone(part.look.image, allocator)
		out[i].night.image = strings.clone(part.night.image, allocator)
	}
	return out
}

weapon_attach_request :: proc(job: ^Job) -> Maybe([]weapon.Attachment) {
	s := &app.weapon.attach
	if !s.edited {
		return nil
	}
	return attach_copy(s.list[:], virtual.arena_allocator(&job.arena))
}

// The list as the window's own, to be edited.
@(private = "file")
attach_edit :: proc() -> ^[dynamic]weapon.Attachment {
	s := &app.weapon.attach
	if !s.edited {
		s.edited = true
		s.list = make([dynamic]weapon.Attachment, ui.ctx.allocator)
		append(&s.list, ..attach_copy(weapon_attachments(), ui.ctx.allocator))
	}
	if session := weapon_session(); session != nil {
		session.setup.attachments = s.list
	}
	windows[.Weapon].again = true
	return &s.list
}

weapon_attach_add :: proc(part: weapon.Attachment) {
	s := &app.weapon.attach
	list := attach_edit()
	part := part
	part.name, part.source = strings.clone(part.name, ui.ctx.allocator), strings.clone(part.source, ui.ctx.allocator)
	part.sound = strings.clone(part.sound, ui.ctx.allocator)
	part.lens_file, part.look.image = strings.clone(part.lens_file, ui.ctx.allocator), strings.clone(part.look.image, ui.ctx.allocator)
	part.night.image = strings.clone(part.night.image, ui.ctx.allocator)
	on := weapon.attach_fitted(list[:])
	part.fitted = on[part.slot] < 0
	append(list, part)
	s.selected, s.fields_of = len(list) - 1, 0
	_ = attach_edit()
}

weapon_attach_add_files :: proc(paths: []string) {
	for path in paths {
		weapon_attach_add(weapon.attach_from_file(path, context.temp_allocator))
	}
}

// A setting of the parts, as the command line takes it.
weapon_attach_shot :: proc(list, settings: string, aim: bool) {
	if list != "" {
		parts, _ := weapon.attachments_parse(list, context.temp_allocator)
		for part in parts {
			off := !part.fitted
			weapon_attach_add(part)
			if off {
				app.weapon.attach.list[len(app.weapon.attach.list) - 1].fitted = false
			}
		}
		_ = weapon.attachments_set(attach_edit()[:], settings, ui.ctx.allocator)
	}
	app.weapon.attach.aiming = aim
	app.weapon.attach.fields_of = 0
}

// ---- the page ---------------------------------------------------------------------------------

@(private = "file")
Swatch :: struct {
	name:  string,
	color: weapon.Vec3,
}

@(private = "file")
SWATCHES := [?]Swatch{{"Red", {1, 0.06, 0.04}}, {"Green", {0.1, 1, 0.15}}, {"Blue", {0.15, 0.45, 1}}, {"White", {1, 0.96, 0.88}}}

weapon_page_attach :: proc() {
	s := &app.weapon.attach
	t := ui.theme
	session := weapon_session()
	if session == nil {
		muted("Open a gun to fit attachments to it.")
		return
	}
	section_label("Attachments")
	if !weapon.is_firearm(session.setup.type) {
		muted("Attachments go on guns. Choose another type under File if this is one.", SIZE_SMALL)
		return
	}
	list := weapon_attachments()
	s.selected = clamp(s.selected, 0, max(len(list) - 1, 0))
	if len(list) == 0 {
		muted("Add parts to swap in the game, or your own models.", SIZE_SMALL)
	}
	remove := -1
	if column(SPACE_1) {
		for part, i in list {
			id := clay.ID("weapon-attach-row", u32(i))
			focused := focusable(id)
			if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
				s.selected, s.fields_of = i, 0
				focus_on(id)
			}
			chosen := i == s.selected
			if clay.UI(id)({
				layout = {sizing = {grow(), fit()}, padding = pad(SPACE_2, SPACE_1), childGap = pxu(SPACE_2), childAlignment = {y = .Center}},
				backgroundColor = chosen ? t.selection : hovered(id) ? t.hover : t.raised,
				border = action_focus(focused),
				cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			}) {
				if clay.UI(clay.ID("weapon-attach-name", u32(i)))({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}, clip = {horizontal = true}}) {
					label(part.name, t.text, SIZE_SMALL, chosen ? .Semibold : .Regular, .None)
					label(weapon.ATTACH_SLOTS[part.slot].label, t.text_muted, SIZE_SMALL, wrap = .None)
				}
				on := part.fitted
				if toggle("weapon-attach-on", &on, index = u32(i)) {
					attach_fit(i, on)
				}
				if link("weapon-attach-remove", "Remove", u32(i), size = SIZE_SMALL) {
					remove = i
				}
			}
		}
	}
	if len(list) > 0 {
		muted("A switch that is on fits the part from the start.", SIZE_SMALL)
	}
	if remove >= 0 {
		ordered_remove(attach_edit(), remove)
		s.selected, s.fields_of = max(0, s.selected - (remove <= s.selected ? 1 : 0)), 0
		_ = attach_edit()
		list = weapon_attachments()
	}
	if s.selected < len(list) {
		divider()
		attach_details(session, s.selected)
	}
	divider()
	section_label("Add")
	attach_add_buttons(list)
	if button("weapon-attach-file", "Add your own model…") {
		dialog_open_file(.Weapon_Attachment, many = true)
	}
}

@(private = "file")
attach_add_buttons :: proc(list: []weapon.Attachment) {
	open := make([dynamic]int, context.temp_allocator)
	for m, i in weapon.ATTACH_MADE {
		have := false
		for part in list {
			have |= part.source == m.key
		}
		if !have {
			append(&open, i)
		}
	}
	labels := make([]string, len(open), context.temp_allocator)
	for k, i in open {
		labels[i] = weapon.ATTACH_MADE[k].part.name
	}
	picked := -1
	choice_grid("weapon-attach-made", labels, &picked, 2)
	if picked >= 0 {
		part, _ := weapon.attach_made(weapon.ATTACH_MADE[open[picked]].key)
		weapon_attach_add(part)
	}
}

// One part of a place is on it at a time.
@(private = "file")
attach_fit :: proc(index: int, on: bool) {
	list := attach_edit()
	for &other in list {
		if on && other.slot == list[index].slot {
			other.fitted = false
		}
	}
	list[index].fitted = on
}

@(private = "file")
attach_details :: proc(session: ^usecases.Weapon_Session, index: int) {
	s := &app.weapon.attach
	t := ui.theme
	part := weapon_attachments()[index]
	if s.fields_of != app.weapon.read_count || s.fields_at != index {
		s.fields_of, s.fields_at = app.weapon.read_count, index
		field_set(&s.fields[.Name], part.name)
		values := [?]f32{part.offset.x, part.offset.y, part.offset.z, part.angles.x, part.angles.y, part.angles.z, part.scale, part.aim, part.lens_move.x, part.lens_move.y, part.lens_move.z, part.lens_size, part.look.size, part.look.line, part.look.rim, part.look.tint.x, part.look.tint.y, part.look.tint.z, part.night.color.x, part.night.color.y, part.night.color.z, part.night.brightness, part.night.contrast, part.night.grain}
		for v, i in values {
			field_set(&s.fields[Attach_Field(i + 1)], presenters.short_number(v))
		}
		for v, stat in part.stats {
			field_set(&s.stats[stat], presenters.short_number(v))
		}
	}
	model := weapon_attach_model(part)
	mount := session.mounts[part.slot]
	switch {
	case model == nil:
		muted("Reading the model…", SIZE_SMALL)
	case model.error != "":
		label(model.error, t.error, SIZE_SMALL)
	case !mount.found:
		label("No place for it was found on this gun.", t.warning, SIZE_SMALL)
	case model.model.note != "":
		muted(fmt.tprintf("Place: %s, %s.", mount.reason, model.model.note), SIZE_SMALL)
	case:
		muted(fmt.tprintf("Place: %s.", mount.reason), SIZE_SMALL)
	}
	if field("weapon-attach-label", &s.fields[.Name], "Name", invalid = strings.trim_space(field_text(&s.fields[.Name])) == "") {
		if name := strings.trim_space(field_text(&s.fields[.Name])); name != "" {
			attach_edit()[index].name = strings.clone(name, ui.ctx.allocator)
		}
	}
	if _, made := weapon.attach_made(part.source); !made {
		labels: [len(weapon.Attach_Slot)]string
		for info, slot in weapon.ATTACH_SLOTS {
			labels[int(slot)] = slot == .Underbarrel ? "Under" : info.label
		}
		slot := int(part.slot)
		choice_grid("weapon-attach-slot", labels[:], &slot, 3)
		if slot != int(part.slot) {
			p := &attach_edit()[index]
			p.slot, p.fitted = weapon.Attach_Slot(slot), false
			if !weapon.attach_effect_fits(p.slot, p.effect) {
				p.effect = .None
			}
			on := weapon.attach_fitted(weapon_attachments())
			p.fitted = on[p.slot] < 0
			part = p^
		}
		effects := make([dynamic]weapon.Attach_Effect, context.temp_allocator)
		names := make([dynamic]string, context.temp_allocator)
		picked := 0
		for info, effect in weapon.ATTACH_EFFECTS {
			if weapon.attach_effect_fits(part.slot, effect) {
				if effect == part.effect {
					picked = len(effects)
				}
				append(&effects, effect)
				append(&names, info[1])
			}
		}
		if len(effects) > 1 {
			label("Does", t.text_muted, SIZE_SMALL, wrap = .None)
			choice_grid("weapon-attach-effect", names[:], &picked, 2)
			if picked < len(effects) && effects[picked] != part.effect {
				attach_edit()[index].effect = effects[picked]
			}
		}
	}
	range :: proc(f: Attach_Field) -> (low, high: f32) {
		#partial switch f {
		case .Scale: return 0.01, 100
		case .Lens_Size: return 0, 20
		case .Reticle_Size: return 0.05, 20
		case .Reticle_Line: return 0.1, 20
		case .Rim: return 0, 2
		case .Tint_R, .Tint_G, .Tint_B, .Night_R, .Night_G, .Night_B, .Night_Grain: return 0, 1
		case .Night_Brightness: return 0, 1000
		case .Night_Contrast: return 0, 5
		}
		return -10000, 10000
	}
	number :: proc(f: Attach_Field, name: string, index: int) {
		s := &app.weapon.attach
		label(name, ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		v, ok := strconv.parse_f32(strings.trim_space(field_text(&s.fields[f])))
		low, high := range(f)
		ok &&= v >= low && v <= high
		if field(fmt.tprintf("weapon-attach-%v", f), &s.fields[f], "0", invalid = !ok, width = 54) {
			v, ok = strconv.parse_f32(strings.trim_space(field_text(&s.fields[f])))
			if !ok || v < low || v > high {
				return
			}
			p := &attach_edit()[index]
			#partial switch f {
			case .X, .Y, .Z: p.offset[int(f) - int(Attach_Field.X)] = v
			case .Pitch, .Yaw, .Roll: p.angles[int(f) - int(Attach_Field.Pitch)] = v
			case .Scale: p.scale = v
			case .Aim: p.aim = v
			case .Lens_X, .Lens_Y, .Lens_Z: p.lens_move[int(f) - int(Attach_Field.Lens_X)] = v
			case .Lens_Size: p.lens_size = v
			case .Reticle_Size: p.look.size = v
			case .Reticle_Line: p.look.line = v
			case .Rim: p.look.rim = v
			case .Tint_R, .Tint_G, .Tint_B: p.look.tint[int(f) - int(Attach_Field.Tint_R)] = v
			case .Night_R, .Night_G, .Night_B:
				p.night.color[int(f) - int(Attach_Field.Night_R)] = v
				if p.night.style != .Image {
					p.night.style = .Own
				}
			case .Night_Brightness: p.night.brightness = v
			case .Night_Contrast: p.night.contrast = v
			case .Night_Grain: p.night.grain = v
			}
		}
	}
	caption :: proc(text: string) {
		if clay.UI()({layout = {sizing = {fixed(48), fit()}}}) {
			label(text, ui.theme.text_muted, SIZE_SMALL, .Semibold, .None)
		}
	}
	if row(SPACE_1) {
		caption("Move")
		number(.X, "X", index)
		number(.Y, "Y", index)
		number(.Z, "Z", index)
	}
	if row(SPACE_1) {
		caption("Turn")
		number(.Pitch, "P", index)
		number(.Yaw, "Y", index)
		number(.Roll, "R", index)
	}
	if _, made := weapon.attach_made(part.source); !made && part.slot != .Muzzle && part.slot != .Side {
		// Which end of a file is its front only the user can tell.
		if link("weapon-attach-around", "Turn around", size = SIZE_SMALL) {
			p := &attach_edit()[index]
			p.angles.y = p.angles.y > 0 ? p.angles.y - 180 : p.angles.y + 180
			field_set(&s.fields[.Yaw], presenters.short_number(p.angles.y))
		}
	}
	if row(SPACE_1) {
		caption("Size")
		number(.Scale, "×", index)
		if part.slot == .Sight {
			number(.Aim, "Eye height", index)
		}
	}
	if part.slot == .Sight && (part.effect == .Cross || part.effect == .Dot) {
		label("Picture", t.text_muted, SIZE_SMALL, wrap = .None)
		views: [len(weapon.Scope_View)]string
		for names, view in weapon.SCOPE_VIEWS {
			views[int(view)] = names[1]
		}
		view := int(part.view)
		choice_grid("weapon-attach-view", views[:], &view, 2)
		if view != int(part.view) {
			attach_edit()[index].view = weapon.Scope_View(view)
			part.view = weapon.Scope_View(view)
		}
		if part.view == .Lens {
			if model != nil && model.error == "" {
				lens := weapon.attach_lens(&model.model, part)
				if lens.found {
					muted(fmt.tprintf("Magnified in its lens, %s in wide.", presenters.short_number(lens.radius * 2)), SIZE_SMALL)
				} else {
					label("No lens was found: set its place and width.", t.warning, SIZE_SMALL)
				}
			}
			if row(SPACE_1) {
				caption("Lens")
				number(.Lens_X, "X", index)
				number(.Lens_Y, "Y", index)
				number(.Lens_Z, "Z", index)
			}
			if row(SPACE_1) {
				caption("")
				number(.Lens_Size, "Width, 0 for its own", index)
			}
			attach_file_row("weapon-attach-lens", "Glass", part.lens_file, "Round", "Choose a lens model…", .Weapon_Attach_Lens, index)
			if model != nil && part.lens_file == model.lens_file && model.lens_error != "" {
				label(fmt.tprintf("The round lens is shown: the file could not be used, %s", model.lens_error), t.error, SIZE_SMALL)
			}
			label("Reticle", t.text_muted, SIZE_SMALL, wrap = .None)
			styles: [len(weapon.Reticle)]string
			for names, style in weapon.RETICLES {
				styles[int(style)] = names[1]
			}
			style := int(part.look.reticle)
			choice_grid("weapon-attach-reticle", styles[:], &style, 3)
			if style != int(part.look.reticle) {
				attach_edit()[index].look.reticle = weapon.Reticle(style)
				part.look.reticle = weapon.Reticle(style)
			}
			if part.look.reticle == .Image {
				attach_file_row("weapon-attach-image", "Image", part.look.image, "None yet", "Choose an image…", .Weapon_Attach_Image, index)
				if model != nil && part.look.image == model.image_file && model.image_error != "" {
					label(model.image_error, t.error, SIZE_SMALL)
				}
			}
			if row(SPACE_1) {
				caption("")
				number(.Reticle_Size, "Size", index)
				if part.look.reticle != .Image {
					number(.Reticle_Line, "Lines", index)
				}
			}
			if row(SPACE_1) {
				caption("Rim")
				number(.Rim, "Darkness, 0 to 2", index)
			}
			if row(SPACE_1) {
				caption("Tint")
				number(.Tint_R, "R", index)
				number(.Tint_G, "G", index)
				number(.Tint_B, "B", index)
			}
			label("Night vision", t.text_muted, SIZE_SMALL, wrap = .None)
			nights: [len(weapon.Night_Style)]string
			for names, style in weapon.NIGHT_STYLES {
				nights[int(style)] = names[1]
			}
			night := int(part.night.style)
			choice_grid("weapon-attach-night", nights[:], &night, 3)
			if night != int(part.night.style) {
				p := &attach_edit()[index]
				style := weapon.Night_Style(night)
				before := p.night
				if style != .Own {
					p.night = weapon.night_style(style)
				} else if before.style == .Off {
					p.night = weapon.night_style(.Own)
				}
				p.night.style, p.night.image = style, before.image
				part = p^
				s.fields_of = 0
			}
			if part.night.style == .Image {
				attach_file_row("weapon-attach-ramp", "Ramp", part.night.image, "None yet", "Choose an image…", .Weapon_Attach_Ramp, index)
				if model != nil && part.night.image == model.ramp_file && model.ramp_error != "" {
					label(fmt.tprintf("One colour is shown: %s", model.ramp_error), t.error, SIZE_SMALL)
				} else {
					muted("Its left is the dark, its right the bright.", SIZE_SMALL)
				}
			} else if part.night.style != .Off {
				if row(SPACE_1) {
					caption("Colour")
					number(.Night_R, "R", index)
					number(.Night_G, "G", index)
					number(.Night_B, "B", index)
				}
			}
			if part.night.style != .Off {
				if row(SPACE_1) {
					caption("")
					number(.Night_Brightness, "Brightness", index)
				}
				if row(SPACE_1) {
					caption("")
					number(.Night_Contrast, "Contrast", index)
					number(.Night_Grain, "Grain", index)
				}
			}
		}
	}
	if part.slot == .Sight {
		if row(SPACE_2) {
			label("Look through it", t.text_muted, SIZE_SMALL, wrap = .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			aiming := s.aiming
			if toggle("weapon-attach-aim", &aiming) {
				s.aiming = aiming
				if aiming {
					attach_fit(index, true)
					weapon_view_first()
					weapon_test_close()
				}
			}
		}
	}
	if part.effect != .None && part.effect != .Silencer {
		if row(SPACE_1) {
			caption("Colour")
			for swatch, i in SWATCHES {
				id := clay.ID("weapon-attach-color", u32(i))
				focused := focusable(id)
				if clicked(id) || focused && (key_pressed(sdl.K_RETURN) || key_pressed(sdl.K_SPACE)) {
					attach_edit()[index].color = swatch.color
					focus_on(id)
				}
				if hovered(id) {
					tooltip(swatch.name)
				}
				chosen := part.color == swatch.color
				if clay.UI(id)({
					layout = {sizing = {fixed(28), fixed(22)}},
					backgroundColor = {swatch.color.x * 255, swatch.color.y * 255, swatch.color.z * 255, 255},
					border = focused ? action_focus(true) : {color = chosen ? t.text : t.divider, width = clay.BorderOutside(chosen ? 2 : 1)},
					cornerRadius = clay.CornerRadiusAll(px(CORNER)),
				}) {}
			}
		}
	}
	attach_sound_row(part, index)
	for info, stat in weapon.ATTACH_STATS {
		if stat == .Zoom && part.slot != .Sight {
			continue
		}
		if row(SPACE_2) {
			set := part.stats[stat] != 0
			label(info.label, set ? t.text : t.text_muted, SIZE_SMALL, set ? .Semibold : .Regular, .None)
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			f := &s.stats[stat]
			v, ok := strconv.parse_f32(strings.trim_space(field_text(f)))
			if field(fmt.tprintf("weapon-attach-stat-%s", info.key), f, "0", invalid = !ok || v < info.low || v > info.high, width = 64) {
				if v, ok = strconv.parse_f32(strings.trim_space(field_text(f))); ok && v >= info.low && v <= info.high {
					attach_edit()[index].stats[stat] = v
				}
			}
			if clay.UI()({layout = {sizing = {fixed(18), fit()}}}) {
				label(info.unit, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

// A file a part takes besides its model: its name, and buttons to choose and
// clear it.
@(private = "file")
attach_file_row :: proc(id, name, path, none, choose: string, purpose: Dialog, index: int) {
	t := ui.theme
	if row(SPACE_2) {
		label(name, path != "" ? t.text : t.text_muted, SIZE_SMALL, .Semibold, .None)
		cell := clay.ID(fmt.tprintf("%s-name", id))
		if clay.UI(cell)({layout = {sizing = {grow(), fit()}, childAlignment = {x = .Right}}, clip = {horizontal = true}}) {
			label(path == "" ? none : elide(file_name(path), .Regular, pxu(SIZE_SMALL), element_width(cell)), t.text_muted, SIZE_SMALL, wrap = .None)
			if path != "" && hovered(cell) {
				tooltip(path)
			}
		}
	}
	if row(SPACE_2) {
		if button(fmt.tprintf("%s-choose", id), path == "" ? choose : "Change…") {
			dialog_open_file(purpose)
		}
		if path != "" && link(fmt.tprintf("%s-clear", id), "Clear", size = SIZE_SMALL) {
			weapon_attach_take_file(purpose, "")
		}
	}
}

// A file chosen for the part on the page, "" to clear it.
weapon_attach_take_file :: proc(purpose: Dialog, chosen: string) {
	s := &app.weapon.attach
	if s.selected >= len(weapon_attachments()) {
		return
	}
	part := &attach_edit()[s.selected]
	path := strings.clone(chosen, ui.ctx.allocator)
	#partial switch purpose {
	case .Weapon_Attach_Sound:
		if path == "" || weapon.attach_sound_fits(path) {
			part.sound = path
		}
	case .Weapon_Attach_Lens:
		if path == "" || weapon.attach_model_fits(path) {
			part.lens_file = path
		}
	case .Weapon_Attach_Image:
		if path == "" || weapon.attach_picture_fits(path) {
			part.look.image = path
			part.look.reticle = path != "" ? .Image : part.look.reticle
		}
	case .Weapon_Attach_Ramp:
		if path == "" || weapon.attach_picture_fits(path) {
			part.night.image = path
		}
	}
}

// The shot's sound while the part is on: a file, or the gun's own.
@(private = "file")
attach_sound_row :: proc(part: weapon.Attachment, index: int) {
	t := ui.theme
	read := weapon_attach_sound(part.sound)
	if row(SPACE_2) {
		label("Shot sound", part.sound != "" ? t.text : t.text_muted, SIZE_SMALL, part.sound != "" ? .Semibold : .Regular, .None)
		cell := clay.ID("weapon-attach-sound-name")
		if clay.UI(cell)({layout = {sizing = {grow(), fit()}, childAlignment = {x = .Right}}, clip = {horizontal = true}}) {
			label(part.sound == "" ? "The gun's own" : elide(file_name(part.sound), .Regular, pxu(SIZE_SMALL), element_width(cell)), t.text_muted, SIZE_SMALL, wrap = .None)
			if part.sound != "" && hovered(cell) {
				tooltip(part.sound)
			}
		}
	}
	if row(SPACE_2) {
		if button("weapon-attach-sound-choose", part.sound == "" ? "Choose a sound…" : "Change…") {
			dialog_open_file(.Weapon_Attach_Sound)
		}
		if part.sound != "" {
			if button("weapon-attach-sound-play", "Play", enabled = read != nil && read.error == "") {
				volume, _ := weapon.attach_loudness(part.effect)
				weapon_audio_play_samples(read.samples, false, volume)
			}
			if link("weapon-attach-sound-clear", "Use the gun's own", size = SIZE_SMALL) {
				attach_edit()[index].sound = ""
			}
		}
	}
	if read != nil && read.error != "" {
		label(fmt.tprintf("The gun's own is heard: %s.", read.error), t.error, SIZE_SMALL)
	}
}

// ---- drawing ----------------------------------------------------------------------------------

@(private = "file")
attach_views_build :: proc() {
	s := &app.weapon.attach
	if s.built == app.weapon.read_count && s.views != nil {
		return
	}
	s.built = app.weapon.read_count
	virtual.arena_free_all(&s.arena)
	allocator := virtual.arena_allocator(&s.arena)
	views := make([dynamic]Attach_View, allocator)
	for job in ([2]^Job{app.weapon.shown, s.read}) {
		if job == nil || !job.ok {
			continue
		}
		parts := &job.weapon.parts
		if job == app.weapon.shown {
			parts = &job.weapon.preview.parts
		}
		for &read, i in parts.read {
			if read.error != "" {
				continue
			}
			view := Attach_View{part = &read}
			view.materials = make([]raster.Material, len(parts.images[i]), allocator)
			view.tints = make([][4]f32, len(parts.images[i]), allocator)
			textures := make([]raster.Texture, len(parts.images[i]), allocator)
			for image, k in parts.images[i] {
				view.materials[k].two_sided = true
				view.tints[k] = {1, 1, 1, 1}
				if image.width > 0 {
					textures[k] = raster.texture_make(image.pixels, image.width, image.height, allocator)
					if len(textures[k].levels) > 0 {
						view.materials[k].texture = &textures[k]
					}
				} else if src := read.session.source_of[k]; src >= 0 && src < len(read.session.materials.materials) {
					if tint, has := read.session.materials.materials[src].color_factor.?; has {
						view.tints[k].rgb = tint
					}
				}
			}
			view.triangles = make([]int, weapon.triangle_count(read.model.mesh), allocator)
			for &tri, k in view.triangles {
				tri = k
			}
			append(&views, view)
		}
	}
	s.views = views[:]
}

// Adds the attachments that are on to a picture of the gun; moved gives
// where a place's bone has taken the gun's space.
weapon_attach_draw :: proc(b: ^Batch, materials: ^[dynamic]raster.Material, c: Camera3, session: ^usecases.Weapon_Session, on: weapon.Attach_On, moved: [weapon.Attach_Slot]weapon.XForm, t: Palette) {
	list := weapon_attachments()
	attach_views_build()
	for i, slot in on {
		if i < 0 || i >= len(list) || !session.mounts[slot].found {
			continue
		}
		part := list[i]
		for &view in app.weapon.attach.views {
			if view.part.source != part.source || view.part.slot != part.slot {
				continue
			}
			place := weapon.compose(moved[slot], weapon.attach_place(session.mounts[slot], part))
			mesh := &view.part.model.mesh
			positions := make([][3]f32, len(mesh.positions), context.temp_allocator)
			for p, v in mesh.positions {
				positions[v] = weapon.transform_point(place, p * part.scale)
			}
			base := u16(len(materials))
			append(materials, ..view.materials)
			add_tri_mesh(b, c, mesh, view.triangles, positions, {base = base, count = len(view.materials), plain = weapon_plain_material(), materials = view.materials, tints = view.tints}, t)
			break
		}
	}
}
