package main

import "core:strconv"
import "core:strings"

import weapon "../domain/weapon"

// The Weapon Importer in shot mode (toolgun-gui --screenshot … --window weapon):
// a weapon read, its page, preview and eye set, a grip moved or a bake
// made, so each state is shot without anyone at the window.
//
//   --weapon-file PATH        the weapon read, as Choose weapon file… reads it
//   --weapon-character NAME   citizen or human
//   --weapon-type KEY         pistol, rifle, … (the CLI's --type)
//   --weapon-hold N           the holdtype, 1 to 7
//   --weapon-page NAME        weapon, grip, stats, attachments, animations, materials or export
//   --weapon-view first|third the preview's view
//   --weapon-yaw/-pitch DEG   the third-person orbit; --zoom N its zoom
//   --weapon-clip NAME        the clip first person plays, at --weapon-time S
//   --weapon-eye X,Y,Z        the eye placed by hand; --weapon-angles P,Y,R
//   --weapon-fov DEG          the field of view
//   --weapon-project DIR      the project Bake writes into
//   --weapon-grip SIDE:AXIS:N a hand moved N inches (primary or support,
//                             x, y or z) before the shot
//   --weapon-offset X,Y,Z     the weapon moved in the hand (inches)
//   --weapon-offset-angles P,Y,R  and turned (degrees)
//   --weapon-drag MODE        what a drag on the Grip page moves: hand,
//                             move or turn (the gizmo shown)
//   --weapon-scale N          the weapon's scale set by hand (the Size row)
//   --weapon-fit real|character  what the automatic size fits
//   --weapon-stats NAME=N,... stats set by hand, as the CLI's --stats
//   --weapon-attach PART,...  attachments added, as the CLI's --attach
//   --weapon-attach-set ...   and set, as its --attach-set
//   --weapon-sounds, --weapon-skins ...  as the CLI's --sounds and --skins
//   --weapon-skin N           the look shown, 0 the weapon's own
//   --weapon-throw KIND       as the CLI's --throw
//   --weapon-aim on           looked through the sight
//   --weapon-test SECONDS     the Test view, the trigger held that long
//   --weapon-distance IN      how far off its board stands
//   --weapon-sound on         the test heard (SDL_AUDIO_DRIVER=disk keeps it)
//   --weapon-bake on          Bake, shot once it is done
@(private = "file")
weapon_shot: struct {
	file, character, type, hold, page, view, yaw, pitch, clip, time, eye, angles, fov, project, grip, offset, offset_angles, drag, scale, fit, bake, stats, attach, attach_set, aim, test, distance, sound, sounds, skins, skin, throw: string,
	// 0 waiting for the read, 1 a grip moved or a bake started, 2 done.
	phase: int,
}

weapon_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--weapon-file":
		weapon_shot.file = value
	case "--weapon-character":
		weapon_shot.character = value
	case "--weapon-type":
		weapon_shot.type = value
	case "--weapon-hold":
		weapon_shot.hold = value
	case "--weapon-page":
		weapon_shot.page = value
	case "--weapon-view":
		weapon_shot.view = value
	case "--weapon-yaw":
		weapon_shot.yaw = value
	case "--weapon-pitch":
		weapon_shot.pitch = value
	case "--weapon-clip":
		weapon_shot.clip = value
	case "--weapon-time":
		weapon_shot.time = value
	case "--weapon-eye":
		weapon_shot.eye = value
	case "--weapon-angles":
		weapon_shot.angles = value
	case "--weapon-fov":
		weapon_shot.fov = value
	case "--weapon-project":
		weapon_shot.project = value
	case "--weapon-grip":
		weapon_shot.grip = value
	case "--weapon-offset":
		weapon_shot.offset = value
	case "--weapon-offset-angles":
		weapon_shot.offset_angles = value
	case "--weapon-drag":
		weapon_shot.drag = value
	case "--weapon-scale":
		weapon_shot.scale = value
	case "--weapon-fit":
		weapon_shot.fit = value
	case "--weapon-bake":
		weapon_shot.bake = value
	case "--weapon-stats":
		weapon_shot.stats = value
	case "--weapon-attach":
		weapon_shot.attach = value
	case "--weapon-attach-set":
		weapon_shot.attach_set = value
	case "--weapon-sounds":
		weapon_shot.sounds = value
	case "--weapon-skins":
		weapon_shot.skins = value
	case "--weapon-skin":
		weapon_shot.skin = value
	case "--weapon-throw":
		weapon_shot.throw = value
	case "--weapon-aim":
		weapon_shot.aim = value
	case "--weapon-test":
		weapon_shot.test = value
	case "--weapon-distance":
		weapon_shot.distance = value
	case "--weapon-sound":
		weapon_shot.sound = value
	}
}

weapon_shot_start :: proc() {
	if shot.window != .Weapon {
		return
	}
	weapon_open_window()
	s := &app.weapon
	if weapon_shot.project != "" {
		field_set(&s.project, weapon_shot.project)
	}
	if strings.equal_fold(weapon_shot.character, "human") {
		s.character = 1
	}
	if t, ok := weapon.weapon_type_from_key(weapon_shot.type); ok {
		s.type = int(t) + 1
	}
	if h, ok := strconv.parse_int(weapon_shot.hold); ok && h >= 1 && h <= 7 {
		s.hold = h
	}
	for name, page in WEAPON_PAGES {
		if strings.equal_fold(name, weapon_shot.page) {
			s.page = int(page)
		}
	}
	yaw, _ := strconv.parse_f32(weapon_shot.yaw)
	pitch, _ := strconv.parse_f32(weapon_shot.pitch)
	time, _ := strconv.parse_f32(weapon_shot.time)
	weapon_view_shot(weapon_shot.view == "third", yaw, pitch, shot.zoom, weapon_shot.clip, time)
	switch weapon_shot.drag {
	case "move":
		weapon_view_grip_mode(1)
	case "turn":
		weapon_view_grip_mode(2)
	}
	if weapon_shot.file != "" {
		weapon_choose_file(weapon_shot.file)
	}
}

weapon_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Weapon && weapon_shot.phase < 2
}

@(private = "file")
three :: proc(text: string) -> (v: weapon.Vec3, ok: bool) {
	parts := strings.split(text, ",", context.temp_allocator)
	if len(parts) != 3 {
		return
	}
	for p, i in parts {
		v[i] = strconv.parse_f32(strings.trim_space(p)) or_return
	}
	return v, true
}

// Moves the shot on once the weapon is read.
weapon_shot_drive :: proc() {
	if !weapon_shot_pending() {
		return
	}
	s := &app.weapon
	if s.opening != nil || s.baking != nil || s.path != "" && s.shown == nil {
		return
	}
	switch weapon_shot.phase {
	case 0:
		weapon_shot.phase = 1
		if weapon_shot.eye != "" || weapon_shot.angles != "" {
			eye, angles, _, _ := weapon_eye_values()
			if v, ok := three(weapon_shot.eye); ok {
				eye = v
			}
			if v, ok := three(weapon_shot.angles); ok {
				angles = v
			}
			weapon_eye_set(eye, angles)
		}
		if weapon_shot.fov != "" {
			field_set(&s.eye[.Fov], weapon_shot.fov)
			s.fov_manual = true
		}
		if weapon_shot.grip != "" {
			parts := strings.split(weapon_shot.grip, ":", context.temp_allocator)
			if len(parts) == 3 {
				axis := strings.index_byte("xyz", parts[1][0] if len(parts[1]) > 0 else 'x')
				amount, _ := strconv.parse_f32(parts[2])
				delta: weapon.Vec3
				delta[max(axis, 0)] = amount
				weapon_grip_move(parts[0] == "support", delta)
			}
		}
		if weapon_shot.offset != "" || weapon_shot.offset_angles != "" {
			if session := weapon_session(); session != nil {
				offset := session.setup.ik.weapon_offset
				if v, ok := three(weapon_shot.offset); ok {
					offset.pos = v
				}
				if v, ok := three(weapon_shot.offset_angles); ok {
					offset.rot = weapon.eye_rotation(v)
				}
				session.setup.ik.weapon_offset = offset
				s.offset_for = nil
				weapon_setup_changed()
			}
		}
		if weapon_shot.scale != "" || weapon_shot.fit != "" {
			if session := weapon_session(); session != nil {
				if strings.equal_fold(weapon_shot.fit, "character") {
					session.setup.scale_fit = .Character
					weapon_setup_changed()
				}
				if v, ok := strconv.parse_f32(weapon_shot.scale); ok {
					weapon_scale_set(&session.setup, v)
				}
			}
		}
		if session := weapon_session(); session != nil && weapon_shot.stats != "" {
			values, set, _ := weapon.stats_parse(weapon_shot.stats)
			stock := weapon.stats_stock(session.setup.type, session.setup.throw_kind)
			for stat in set {
				weapon_stat_edit(&session.setup, stat, values[stat], stock[stat])
			}
			s.stats_for = nil
		}
		if weapon_shot.attach != "" || weapon_shot.aim != "" {
			weapon_attach_shot(weapon_shot.attach, weapon_shot.attach_set, weapon_shot.aim == "on")
		}
		if session := weapon_session(); session != nil && (weapon_shot.sounds != "" || weapon_shot.skins != "" || weapon_shot.throw != "") {
			sounds, _ := weapon.sounds_parse(weapon_shot.sounds, ui.ctx.allocator)
			for choice, action in sounds {
				if given, ok := choice.?; ok {
					session.setup.sounds[action] = given
				}
			}
			if list, problem := weapon.skins_parse(weapon_shot.skins, ui.ctx.allocator); problem == "" && weapon_shot.skins != "" {
				session.setup.skins = list
			}
			if kind, ok := weapon.throw_kind_from_key(weapon_shot.throw); ok {
				session.setup.throw_kind, session.setup.throw_manual = kind, true
			}
			s.skins.shown, _ = strconv.parse_int(weapon_shot.skin)
			weapon_setup_changed()
		}
		if weapon_shot.bake == "on" {
			weapon_bake_start()
		}
		if seconds, ok := strconv.parse_f32(weapon_shot.test); ok {
			distance, _ := strconv.parse_f32(weapon_shot.distance)
			weapon_test_shot(seconds, distance, weapon_shot.sound == "on")
		}
	case 1:
		if !weapon_test_shooting() && s.attach.reading == nil {
			weapon_shot.phase = 2
		}
	}
	windows[.Weapon].again = true
}
