package main

import "core:math"
import "core:strconv"
import "core:strings"
import "core:sync"

// Animation check in shot mode (toolgun-gui --screenshot … --window anim): a
// model opened and checked, a clip shown at a moment and a finding chosen.
//
//   --anim-model PATH     the model opened
//   --anim-files LIST     files with more clips, apart with ;
//   --anim-clip NAME      the clip shown, else the worst
//   --anim-at SECONDS     its moment
//   --anim-finding N      the finding chosen, from 0, the worst; before --anim-at
//   --anim-angle A        front, side or orbit; --anim-yaw DEGREES turns the orbit
//   --anim-balance on     the balance view
//   --anim-body on        Body and Limits open
//   --anim-act A          weight, film or sounds: that panel open
//   --anim-film-to DIR    films made into it, as if it had been chosen
//   --anim-done N         not after the whole check, but once N clips are checked
@(private = "file")
anim_shot: struct {
	model, files, clip, at, finding, angle, yaw, balance, body, done, act, film_to: string,
	// 0 waiting for the model, 1 for the check, 2 for the clip, 3 done.
	phase: int,
}

anim_check_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--anim-model":
		anim_shot.model = value
	case "--anim-files":
		anim_shot.files = value
	case "--anim-clip":
		anim_shot.clip = value
	case "--anim-at":
		anim_shot.at = value
	case "--anim-finding":
		anim_shot.finding = value
	case "--anim-angle":
		anim_shot.angle = value
	case "--anim-yaw":
		anim_shot.yaw = value
	case "--anim-balance":
		anim_shot.balance = value
	case "--anim-body":
		anim_shot.body = value
	case "--anim-act":
		anim_shot.act = value
	case "--anim-film-to":
		anim_shot.film_to = value
	case "--anim-done":
		anim_shot.done = value
	}
}

anim_check_shot_start :: proc() {
	if shot.window != .Anim_Check {
		return
	}
	anim_check_open_window()
	s := &app.anim_check
	if yaw, ok := strconv.parse_f32(anim_shot.yaw); ok {
		s.camera.angle, s.camera.yaw = .Free, yaw * math.RAD_PER_DEG
	}
	switch anim_shot.angle {
	case "front":
		s.camera.angle = .Front
	case "side":
		s.camera.angle = .Side
	case "orbit":
		s.camera.angle = .Free
	}
	s.balance = anim_shot.balance == "on"
	s.acts.open = anim_shot.act == "weight" ? .Weight : anim_shot.act == "film" ? .Film : anim_shot.act == "sounds" ? .Sounds : .None
	s.closed.body, s.closed.limits = anim_shot.body != "on", anim_shot.body != "on"
	if anim_shot.model == "" {
		anim_shot.phase = 3
	}
}

anim_check_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.asked == .Anim_Check && anim_shot.phase < 3
}

// Whether a check that is still under way has come as far as the picture wants.
anim_check_shot_enough :: proc() -> bool {
	s := &app.anim_check
	wanted, ok := strconv.parse_int(anim_shot.done)
	return ok && shot.path != "" && s.checking != nil && s.opening == nil && s.clipping == nil && s.shown != nil && sync.atomic_load(&s.checking.anim.done) >= wanted
}

anim_check_shot_drive :: proc() {
	if !anim_check_shot_pending() {
		return
	}
	s := &app.anim_check
	windows[.Anim_Check].again = true
	// The model is opened once the install is found, as a user would.
	if lookup := app.install.lookup; lookup != nil && !job_done(lookup) {
		return
	}
	switch anim_shot.phase {
	case 0:
		if s.path == "" && s.opening == nil && s.error == "" {
			anim_check_open_file(anim_shot.model)
		}
		if s.opened != nil {
			if anim_shot.files != "" {
				anim_check_add_clips(strings.split(anim_shot.files, ";", context.temp_allocator))
			}
			anim_shot.phase = 1
		} else if s.error != "" {
			anim_shot.phase = 3
		}
	case 1:
		if s.opening != nil || s.checking != nil && !anim_check_shot_enough() {
			return
		}
		if anim_shot.clip != "" {
			for c, i in anim_session().source.clips {
				if strings.equal_fold(c.name, anim_shot.clip) {
					s.chosen, s.reveal = true, true
					anim_choose_clip(i)
				}
			}
		}
		anim_shot.phase = 2
	case 2:
		if s.clipping != nil {
			return
		}
		if n, ok := strconv.parse_int(anim_shot.finding); ok {
			anim_select(n)
		}
		if at, ok := strconv.parse_f32(anim_shot.at); ok {
			s.time = clamp(at, 0, anim_length(anim_take_shown()))
		}
		if anim_shot.film_to != "" {
			anim_film_start(anim_shot.film_to)
		}
		anim_shot.phase = 3
	}
}
