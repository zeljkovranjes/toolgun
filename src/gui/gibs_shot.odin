package main

import "core:math"
import "core:strconv"
import "core:strings"

import "../usecases"

// Gibs in shot mode (toolgun-gui --screenshot … --window
// gibs): a model opened, settings set, the pieces spread or dropped and
// an export made, so each state is shot without anyone at the window.
//
//   --gibs-model PATH      the model opened
//   --gibs-preset NAME     a preset, as the command line names them
//   --gibs-set K=V;K=V     settings, by the command line's names
//   --gibs-show S          model, pieces or inside
//   --gibs-explode 0..1    the Explode slider
//   --gibs-smash SECONDS   the fall, that long after Smash
//   --gibs-yaw DEGREES     turns the orbit; --gibs-pitch tilts it
//   --gibs-select N        the piece selected (from 1)
//   --gibs-part N          the part selected (from 1)
//   --gibs-cut N           the cut selected (from 1)
//   --gibs-mode NAME       select, slice or hit
//   --gibs-texture PATH    the cuts' texture saved there and used, as Edit as a picture does
//   --gibs-fold NAMES      sections closed (preset, cut, inside, open, …)
//   --gibs-to PATH         a new model to write
//   --gibs-write on        Export
@(private = "file")
state: struct {
	model, preset, set, show, explode, smash, yaw, pitch, selected, fold, to, write, part, cut, mode, texture: string,
	// 0 waiting for the model, 1 for the pieces, 2 done.
	phase: int,
}

gibs_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--gibs-model":
		state.model = value
	case "--gibs-preset":
		state.preset = value
	case "--gibs-set":
		state.set = value
	case "--gibs-show":
		state.show = value
	case "--gibs-explode":
		state.explode = value
	case "--gibs-smash":
		state.smash = value
	case "--gibs-yaw":
		state.yaw = value
	case "--gibs-pitch":
		state.pitch = value
	case "--gibs-select":
		state.selected = value
	case "--gibs-part":
		state.part = value
	case "--gibs-cut":
		state.cut = value
	case "--gibs-texture":
		state.texture = value
	case "--gibs-mode":
		state.mode = value
	case "--gibs-fold":
		state.fold = value
	case "--gibs-to":
		state.to = value
	case "--gibs-write":
		state.write = value
	}
}

gibs_shot_start :: proc() {
	if shot.window != .Gibs {
		return
	}
	gibs_open_window()
	s := &app.gibs
	if yaw, ok := strconv.parse_f32(state.yaw); ok {
		s.camera.yaw = yaw * math.RAD_PER_DEG
	}
	if pitch, ok := strconv.parse_f32(state.pitch); ok {
		s.camera.pitch = pitch * math.RAD_PER_DEG
	}
	if shot.zoom > 0 {
		s.camera.zoom = shot.zoom
	}
	for name, i in GIBS_SHOW_NAMES {
		if strings.equal_fold(name, state.show) {
			s.show = Gibs_Show(i)
		}
	}
	names := state.fold
	for name in strings.split_iterator(&names, ",") {
		switch name {
		case "preset":
			s.closed.preset = true
		case "cut":
			s.closed.cut = true
		case "inside":
			s.closed.inside = true
		case "open":
			s.closed.open = true
		case "physics":
			s.closed.physics = true
		case "breaking":
			s.closed.breaking = true
		case "game":
			s.closed.game = true
		case "output":
			s.closed.output = true
		}
	}
	if state.model == "" {
		state.phase = 2
	}
}

gibs_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Gibs && state.phase < 2
}

gibs_shot_drive :: proc() {
	if !gibs_shot_pending() {
		return
	}
	s := &app.gibs
	if lookup := app.install.lookup; lookup != nil && !job_done(lookup) {
		return
	}
	if s.path == "" {
		gibs_open_file(state.model)
		return
	}
	if s.opening != nil || gibs_session() == nil && s.open_error == "" {
		return
	}
	switch state.phase {
	case 0:
		state.phase = 1
		if state.to != "" {
			field_set(&s.output, state.to)
			s.into_model = false
		}
		for name, p in usecases.GIBS_PRESET_NAMES {
			if name == state.preset {
				s.settings = usecases.gibs_preset(p, s.settings)
				s.stale = true
			}
		}
		list := state.set
		for pair in strings.split_iterator(&list, ";") {
			key, _, value := strings.partition(pair, "=")
			_ = usecases.gibs_set(&s.settings, key, value)
			s.stale = true
		}
	case 1:
		if gibs_session() != nil && (s.building != nil || s.stale || s.built == nil) {
			return
		}
		state.phase = 2
		if gibs_result() == nil {
			break
		}
		if v, ok := strconv.parse_f32(state.explode); ok {
			s.explode = clamp(v, 0, 1)
		}
		if n, ok := strconv.parse_int(state.selected); ok {
			s.selected = clamp(n - 1, -1, len(gibs_result().bodies) - 1)
		}
		if n, ok := strconv.parse_int(state.part); ok {
			s.part = clamp(n - 1, -1, len(gibs_result().cut.sections) - 1)
		}
		if n, ok := strconv.parse_int(state.cut); ok {
			s.cut = clamp(n - 1, -1, len(s.settings.cut.slices) - 1)
		}
		s.mode = state.mode == "slice" ? .Slice : state.mode == "hit" ? .Hit : .Select
		if v, ok := strconv.parse_f32(state.smash); ok && v > 0 {
			gibs_smash()
			s.fall_to = v
		}
		if state.texture != "" {
			s.inside_part = s.part >= 0
			gibs_texture_save(state.texture)
		}
		if state.write == "on" {
			gibs_write_start()
		}
	}
	windows[.Gibs].again = true
}
