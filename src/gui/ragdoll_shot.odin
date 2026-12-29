package main

import "core:math"
import "core:strconv"
import "core:strings"

import "../presenters"

// Ragdoll and hitboxes in shot mode (toolgun-gui --screenshot … --window
// ragdoll): a model opened, settings set, a body selected, the test pose
// bent and a write made, so each state is shot without anyone at the window.
//
//   --ragdoll-model PATH     the model opened
//   --ragdoll-mode M         auto, humanoid or chain
//   --ragdoll-show LIST      mesh,shapes,joints,hitboxes shown
//   --ragdoll-angle A        front, side or orbit; --ragdoll-yaw DEGREES turns the orbit
//   --ragdoll-select NAME    the body on that bone selected, or with hitboxes
//                            shown the hitbox of that name
//   --ragdoll-edit E         BONE:KEY=VALUE,... as the CLI's --edit
//   --ragdoll-pose X         the test pose, -1 to 1
//   --ragdoll-to PATH        a new model to write
//   --ragdoll-write on       Write ragdoll
@(private = "file")
ragdoll_shot: struct {
	model, mode, show, angle, yaw, select, edit, pose, to, write: string,
	// 0 waiting for the model, 1 set up, 2 done.
	phase: int,
}

ragdoll_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--ragdoll-model":
		ragdoll_shot.model = value
	case "--ragdoll-mode":
		ragdoll_shot.mode = value
	case "--ragdoll-show":
		ragdoll_shot.show = value
	case "--ragdoll-angle":
		ragdoll_shot.angle = value
	case "--ragdoll-yaw":
		ragdoll_shot.yaw = value
	case "--ragdoll-select":
		ragdoll_shot.select = value
	case "--ragdoll-edit":
		ragdoll_shot.edit = value
	case "--ragdoll-pose":
		ragdoll_shot.pose = value
	case "--ragdoll-to":
		ragdoll_shot.to = value
	case "--ragdoll-write":
		ragdoll_shot.write = value
	}
}

ragdoll_shot_start :: proc() {
	if shot.window != .Ragdoll {
		return
	}
	ragdoll_open_window()
	s := &app.ragdoll
	switch ragdoll_shot.mode {
	case "humanoid":
		s.mode = .Humanoid
	case "chain":
		s.mode = .Chain
	}
	if ragdoll_shot.show != "" {
		s.show = {}
		for word in strings.split(ragdoll_shot.show, ",", context.temp_allocator) {
			for name, show in RAGDOLL_SHOW_NAMES {
				if strings.equal_fold(name, strings.trim_space(word)) {
					s.show += {show}
				}
			}
		}
		if .Hitboxes in s.show {
			s.list = .Hitboxes
		}
	}
	// A yaw turns the orbit; a named angle wins over it.
	if yaw, ok := strconv.parse_f32(ragdoll_shot.yaw); ok {
		s.camera.angle, s.camera.yaw = .Free, yaw * math.RAD_PER_DEG
	}
	switch ragdoll_shot.angle {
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
	if ragdoll_shot.model == "" {
		ragdoll_shot.phase = 2
	}
}

ragdoll_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Ragdoll && ragdoll_shot.phase < 2
}

// Moves the shot on once the model is read.
ragdoll_shot_drive :: proc() {
	if !ragdoll_shot_pending() {
		return
	}
	s := &app.ragdoll
	// The model is opened once the install is found, as a user would.
	if lookup := app.install.lookup; lookup != nil && !job_done(lookup) {
		return
	}
	if s.path == "" {
		ragdoll_open_file(ragdoll_shot.model)
		return
	}
	if s.opening != nil || ragdoll_session() == nil && s.fit_error == "" {
		return
	}
	switch ragdoll_shot.phase {
	case 0:
		ragdoll_shot.phase = 1
		if ragdoll_shot.edit != "" {
			for one in strings.split(ragdoll_shot.edit, ";", context.temp_allocator) {
				if e, problem := presenters.parse_ragdoll_edit(one); problem == "" {
					edit := ragdoll_edit_for(e.bone)
					edit^ = e.edit
				}
			}
			s.stale = true
		}
		if pose, ok := strconv.parse_f32(ragdoll_shot.pose); ok {
			s.pose = clamp(pose, -1, 1)
		}
		if ragdoll_shot.to != "" {
			field_set(&s.output, ragdoll_shot.to)
			s.output_mode = .New_Model
		}
	case 1:
		ragdoll_shot.phase = 2
		if ragdoll_shot.select != "" {
			for h, i in s.ragdoll.hitboxes {
				if s.list == .Hitboxes && strings.equal_fold(h.key, ragdoll_shot.select) {
					ragdoll_select_hitbox(i)
				}
			}
			for b, i in s.ragdoll.bodies {
				if strings.equal_fold(b.name, ragdoll_shot.select) {
					s.selected = i
				}
			}
		}
		if ragdoll_shot.write == "on" {
			ragdoll_write_start()
		}
	}
	windows[.Ragdoll].again = true
}
