package main

import "core:math"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"

import "../domain"
import "../presenters"

// Sway in shot mode (toolgun-gui --screenshot … --window sway): a model
// opened, chains set and picked, the test shake frozen at a moment and a
// write made, so each state is shot without anyone at the window.
//
//   --sway-model PATH     the model opened
//   --sway-angle A        front, side or orbit; --sway-yaw DEGREES turns the orbit
//   --sway-set E          BONE:PRESET[,KEY=VALUE...] as the CLI's --set; several apart with ;
//   --sway-select LIST    the chains picked, by first bone, apart with ,
//   --sway-filter TEXT    the list's filter
//   --sway-cut BONE       its chain cut before that bone
//   --sway-shake SECONDS  the test shake as it stands after that long
//   --sway-clip NAME      a clip playing instead; --sway-shake is its moment
//   --sway-to PATH        a new model to write
//   --sway-write on       Write sway
@(private = "file")
sway_shot: struct {
	model, angle, yaw, set, select, filter, cut, shake, clip, to, write: string,
	// 0 waiting for the model, 1 set up, 2 done.
	phase: int,
}

sway_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--sway-model":
		sway_shot.model = value
	case "--sway-angle":
		sway_shot.angle = value
	case "--sway-yaw":
		sway_shot.yaw = value
	case "--sway-set":
		sway_shot.set = value
	case "--sway-select":
		sway_shot.select = value
	case "--sway-filter":
		sway_shot.filter = value
	case "--sway-cut":
		sway_shot.cut = value
	case "--sway-shake":
		sway_shot.shake = value
	case "--sway-clip":
		sway_shot.clip = value
	case "--sway-to":
		sway_shot.to = value
	case "--sway-write":
		sway_shot.write = value
	}
}

sway_shot_start :: proc() {
	if shot.window != .Sway {
		return
	}
	sway_open_window()
	s := &app.sway
	// A yaw turns the orbit; a named angle wins over it.
	if yaw, ok := strconv.parse_f32(sway_shot.yaw); ok {
		s.camera.angle, s.camera.yaw = .Free, yaw * math.RAD_PER_DEG
	}
	switch sway_shot.angle {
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
	if sway_shot.model == "" {
		sway_shot.phase = 2
	}
}

sway_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Sway && sway_shot.phase < 2
}

// Moves the shot on once the model is read.
sway_shot_drive :: proc() {
	if !sway_shot_pending() {
		return
	}
	s := &app.sway
	// The model is opened once the install is found, as a user would.
	if lookup := app.install.lookup; lookup != nil && !job_done(lookup) {
		return
	}
	if s.path == "" {
		sway_open_file(sway_shot.model)
		return
	}
	session := sway_session()
	if s.opening != nil || session == nil && s.error == "" {
		return
	}
	if session == nil {
		sway_shot.phase = 2
		return
	}
	chain_named :: proc(name: string) -> int {
		for c, i in app.sway.chains {
			if strings.equal_fold(c.name, strings.trim_space(name)) {
				return i
			}
		}
		return -1
	}
	switch sway_shot.phase {
	case 0:
		sway_shot.phase = 1
		if sway_shot.set != "" {
			for one in strings.split(sway_shot.set, ";", context.temp_allocator) {
				e, problem := presenters.parse_sway_edit(one)
				if problem != "" {
					continue
				}
				at := chain_named(e.bone)
				if at < 0 {
					if sway_add_bone(e.bone) != "" {
						continue
					}
					at = chain_named(e.bone)
				}
				if at < 0 {
					continue
				}
				c := &s.chains[at]
				c.edited = true
				if e.has_preset {
					domain.sway_set_preset(c, e.preset, s.height)
				}
				if c.settings.on && e.stiffness >= 0 {
					c.settings.stiffness, c.custom = e.stiffness, true
				}
				if c.settings.on && e.damping >= 0 {
					c.settings.damping, c.custom = e.damping, true
				}
				if e.has_label {
					c.label = strings.clone(e.label, virtual.arena_allocator(&s.arena))
				}
				if e.has_tint {
					c.tint, c.tinted = e.tint, e.tinted
				}
			}
		}
		if sway_shot.cut != "" {
			for b, i in session.source.skeleton.bones {
				if !strings.equal_fold(b.name, sway_shot.cut) {
					continue
				}
				for c, at in s.chains {
					for bone, k in c.bones {
						if bone == i && k > 0 {
							domain.sway_split(&s.chains, session.source.skeleton, at, k)
						}
					}
				}
			}
		}
		sway_pick_none()
		field_set(&s.filter, sway_shot.filter)
		if sway_shot.to != "" {
			field_set(&s.output, sway_shot.to)
		}
	case 1:
		sway_shot.phase = 2
		for name in strings.split(sway_shot.select, ",", context.temp_allocator) {
			if at := chain_named(name); at >= 0 {
				s.picked[at] = true
				s.cursor = at
			}
		}
		if seconds, ok := strconv.parse_f32(sway_shot.shake); ok && seconds >= 0 {
			// The shake, or the clip, as it stands after that long.
			sway_play_shot(sway_shot.clip, seconds)
		}
		if sway_shot.write == "on" {
			sway_write_start()
		}
	}
	windows[.Sway].again = true
}
