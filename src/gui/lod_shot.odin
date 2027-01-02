package main

import "core:math"
import "core:strconv"
import "core:strings"

import "../domain"
import "../presenters"

// LODs and collision in shot mode (toolgun-gui --screenshot … --window lod):
// a model opened, settings set, a level or distance shown and a write made,
// so each state is shot without anyone at the window.
//
//   --lod-model PATH        the model opened
//   --lod-levels TEXT       the Levels field (percents)
//   --lod-collision MODE    hulls, follow, hull, box, sphere, capsule or none
//   --lod-within M          Follow's tolerance
//   --lod-level N           the level shown
//   --lod-distance METRES   the distance it is seen from (picks the level)
//   --lod-hulls on|off      the collision drawn over it
//   --lod-select-shape N    the shape selected (from 1)
//   --lod-angle A           front, side or orbit; --lod-yaw DEGREES turns the orbit
//   --lod-to PATH           a new model to write
//   --lod-write on          Write LODs and collision
@(private = "file")
lod_shot: struct {
	model, levels, collision, within, level, distance, hulls, shape, angle, yaw, to, write: string,
	// 0 waiting for the model, 1 waiting for the levels, 2 done.
	phase: int,
}

lod_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--lod-model":
		lod_shot.model = value
	case "--lod-levels":
		lod_shot.levels = value
	case "--lod-collision":
		lod_shot.collision = value
	case "--lod-within":
		lod_shot.within = value
	case "--lod-level":
		lod_shot.level = value
	case "--lod-distance":
		lod_shot.distance = value
	case "--lod-hulls":
		lod_shot.hulls = value
	case "--lod-select-shape":
		lod_shot.shape = value
	case "--lod-angle":
		lod_shot.angle = value
	case "--lod-yaw":
		lod_shot.yaw = value
	case "--lod-to":
		lod_shot.to = value
	case "--lod-write":
		lod_shot.write = value
	}
}

lod_shot_start :: proc() {
	if shot.window != .Lod {
		return
	}
	lod_open_window()
	s := &app.lod
	if yaw, ok := strconv.parse_f32(lod_shot.yaw); ok {
		s.camera.angle, s.camera.yaw = .Free, yaw * math.RAD_PER_DEG
	}
	switch lod_shot.angle {
	case "front":
		s.camera.angle = .Front
	case "side":
		s.camera.angle = .Side
	case "orbit":
		s.camera.angle = .Free
	}
	if shot.zoom > 0 {
		s.camera.zoom = shot.zoom
	}
	s.show_hulls = lod_shot.hulls != "off"
	if lod_shot.levels != "" {
		field_set(&s.levels, lod_shot.levels)
	}
	if lod_shot.within != "" {
		field_set(&s.within, lod_shot.within)
	}
	if lod_shot.model == "" {
		lod_shot.phase = 2
	}
}

lod_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Lod && lod_shot.phase < 2
}

// Moves the shot on once the model is read and its levels made.
lod_shot_drive :: proc() {
	if !lod_shot_pending() {
		return
	}
	s := &app.lod
	// The model is opened once the install is found, as a user would.
	if lookup := app.install.lookup; lookup != nil && !job_done(lookup) {
		return
	}
	if s.path == "" {
		lod_open_file(lod_shot.model)
		return
	}
	if s.opening != nil || lod_session() == nil && s.open_error == "" {
		return
	}
	switch lod_shot.phase {
	case 0:
		lod_shot.phase = 1
		// A model read anew starts with its own choice: this one comes after.
		for name, mode in domain.COLLISION_MODE_NAMES {
			if strings.equal_fold(name, lod_shot.collision) {
				s.collision, s.collision_given, s.stale = mode, true, true
			}
		}
		if lod_shot.to != "" {
			field_set(&s.output, lod_shot.to)
			s.output_mode = .New_Model
		}
	case 1:
		result := lod_result()
		if lod_session() != nil && (s.building != nil || s.stale || result == nil) {
			return
		}
		lod_shot.phase = 2
		if result == nil {
			break
		}
		if d, ok := strconv.parse_f32(lod_shot.distance); ok {
			s.distance = d
			s.level = lod_level_at(result, d)
		}
		if n, ok := strconv.parse_int(lod_shot.level); ok {
			// As a click on the level does: the distance it switches in at.
			s.level = clamp(n, 0, len(result.levels))
			s.distance = s.level == 0 ? 0 : presenters.lod_switch_meters(result.levels[s.level - 1].threshold)
		}
		if n, ok := strconv.parse_int(lod_shot.shape); ok && n >= 1 && n <= len(result.shapes) {
			s.selected_shape = n - 1
		}
		if lod_shot.write == "on" {
			lod_write_start()
		}
	}
	windows[.Lod].again = true
}
