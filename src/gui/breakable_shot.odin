package main

import "core:math"
import "core:strconv"
import "core:strings"

import "../usecases"

// Breakable Props in shot mode (toolgun-gui --screenshot … --window
// breakable): a model opened, settings set, the pieces spread or dropped and
// an export made, so each state is shot without anyone at the window.
//
//   --breakable-model PATH      the model opened
//   --breakable-preset NAME     a preset, as the command line names them
//   --breakable-set K=V;K=V     settings, by the command line's names
//   --breakable-show S          model, pieces or inside
//   --breakable-explode 0..1    the Explode slider
//   --breakable-smash SECONDS   the fall, that long after Smash
//   --breakable-yaw DEGREES     turns the orbit; --breakable-pitch tilts it
//   --breakable-select N        the piece selected (from 1)
//   --breakable-fold NAMES      sections closed (preset, cut, inside, open, …)
//   --breakable-to PATH         a new model to write
//   --breakable-write on        Export
@(private = "file")
state: struct {
	model, preset, set, show, explode, smash, yaw, pitch, selected, fold, to, write: string,
	// 0 waiting for the model, 1 for the pieces, 2 done.
	phase: int,
}

breakable_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--breakable-model":
		state.model = value
	case "--breakable-preset":
		state.preset = value
	case "--breakable-set":
		state.set = value
	case "--breakable-show":
		state.show = value
	case "--breakable-explode":
		state.explode = value
	case "--breakable-smash":
		state.smash = value
	case "--breakable-yaw":
		state.yaw = value
	case "--breakable-pitch":
		state.pitch = value
	case "--breakable-select":
		state.selected = value
	case "--breakable-fold":
		state.fold = value
	case "--breakable-to":
		state.to = value
	case "--breakable-write":
		state.write = value
	}
}

breakable_shot_start :: proc() {
	if shot.window != .Breakable {
		return
	}
	breakable_open_window()
	s := &app.breakable
	if yaw, ok := strconv.parse_f32(state.yaw); ok {
		s.camera.yaw = yaw * math.RAD_PER_DEG
	}
	if pitch, ok := strconv.parse_f32(state.pitch); ok {
		s.camera.pitch = pitch * math.RAD_PER_DEG
	}
	if shot.zoom > 0 {
		s.camera.zoom = shot.zoom
	}
	for name, i in BREAKABLE_SHOW_NAMES {
		if strings.equal_fold(name, state.show) {
			s.show = Breakable_Show(i)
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

breakable_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Breakable && state.phase < 2
}

breakable_shot_drive :: proc() {
	if !breakable_shot_pending() {
		return
	}
	s := &app.breakable
	if lookup := app.install.lookup; lookup != nil && !job_done(lookup) {
		return
	}
	if s.path == "" {
		breakable_open_file(state.model)
		return
	}
	if s.opening != nil || breakable_session() == nil && s.open_error == "" {
		return
	}
	switch state.phase {
	case 0:
		state.phase = 1
		if state.to != "" {
			field_set(&s.output, state.to)
			s.into_model = false
		}
		for name, p in usecases.BREAKABLE_PRESET_NAMES {
			if name == state.preset {
				s.settings = usecases.breakable_preset(p, s.settings)
				s.stale = true
			}
		}
		list := state.set
		for pair in strings.split_iterator(&list, ";") {
			key, _, value := strings.partition(pair, "=")
			_ = usecases.breakable_set(&s.settings, key, value)
			s.stale = true
		}
	case 1:
		if breakable_session() != nil && (s.building != nil || s.stale || s.built == nil) {
			return
		}
		state.phase = 2
		if breakable_result() == nil {
			break
		}
		if v, ok := strconv.parse_f32(state.explode); ok {
			s.explode = clamp(v, 0, 1)
		}
		if n, ok := strconv.parse_int(state.selected); ok {
			s.selected = clamp(n - 1, -1, len(breakable_result().bodies) - 1)
		}
		if v, ok := strconv.parse_f32(state.smash); ok && v > 0 {
			breakable_smash()
			s.fall_to = v
		}
		if state.write == "on" {
			breakable_write_start()
		}
	}
	windows[.Breakable].again = true
}
