package main

import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"

// The Rigger in shot mode (toolgun-gui --screenshot … --window rigger): a file
// opened, points moved, the flow run to a stage, and the step, pose and joint
// shown, so each state is shot without anyone at the window.
//
//   --file PATH            the character read
//   --creature PROFILE     human, auto, quadruped, winged-humanoid, bird, dragon, spider, insect, snake, generic or existing
//   --facing DIR           auto, +z, -z, +x or -x
//   --rig-move ROLE=DX,DY,DZ   a point moved by hand (repeatable, ";"-separated)
//   --rig-centerline X     the centerline moved by hand
//   --rig-fingers L,R      fingers per hand (auto or 0-5)
//   --rig-profile NAME     citizen, human-male or human-female
//   --rig-until STAGE      body, hands, rig, save or extract (GMA + --rig-folder)
//   --rig-snap-after MS    shoot MS after the last job starts, while it runs
//   --rig-step NAME        the step open at the end (file, body, hands, rig, test, save)
//   --rig-pose NAME        original, t, a30, a45 or test
//   --rig-look ROLE        the joint the preview centres on
//   --rig-name NAME, --rig-folder DIR, --rig-formats fbx,vmdl,…
@(private = "file")
rig_shot: struct {
	file, creature, facing, moves, centerline, fingers, profile, until, step, pose, look, name, folder, formats: string,
	snap_after: u64,
	// 0 waiting for the file, 1 edits made, 2 the flow started, 3 saving, 4 done.
	phase: int,
}

rigger_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--file":
		rig_shot.file = value
	case "--creature":
		rig_shot.creature = value
	case "--facing":
		rig_shot.facing = value
	case "--rig-move":
		rig_shot.moves = value
	case "--rig-centerline":
		rig_shot.centerline = value
	case "--rig-fingers":
		rig_shot.fingers = value
	case "--rig-profile":
		rig_shot.profile = value
	case "--rig-until":
		rig_shot.until = value
	case "--rig-snap-after":
		rig_shot.snap_after, _ = strconv.parse_u64(value)
	case "--rig-step":
		rig_shot.step = value
	case "--rig-pose":
		rig_shot.pose = value
	case "--rig-look":
		rig_shot.look = value
	case "--rig-name":
		rig_shot.name = value
	case "--rig-folder":
		rig_shot.folder = value
	case "--rig-formats":
		rig_shot.formats = value
	}
}

rigger_shot_start :: proc() {
	if shot.window != .Rigger {
		return
	}
	rigger_open_window()
	if kind, ok := presenters.rig_creature_from_cli(rig_shot.creature); ok {
		app.rigger.creature = kind
	}
	if facing, ok := presenters.rig_facing_from_cli(rig_shot.facing); ok {
		app.rigger.facing = facing
	}
	if rig_shot.file != "" {
		rigger_open_file(rig_shot.file)
		if app.rigger.gmod_source != "" && rig_shot.until == "extract" && rig_shot.folder != "" {
			rigger_dialog_answer(.Rigger_Gmod_Folder, rig_shot.folder)
			rig_shot.phase = 4
		}
		// Shot while the file is read.
		if rig_shot.until == "" && rig_shot.snap_after > 0 {
			shot.waited_until = sdl.GetTicks() + rig_shot.snap_after
			rig_shot.phase = 4
		}
	} else {
		rig_shot.phase = 4
	}
}

// Whether the shot still has steps to take once its file is read.
rigger_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Rigger && rig_shot.phase < 4 && app.rigger.wizard != nil
}

// Moves the shot's flow on, once a frame, after the window took its jobs.
rigger_shot_drive :: proc() {
	s := &app.rigger
	if !rigger_shot_pending() || s.loading != nil || s.working != nil || s.saving != nil || s.checking != nil || s.goal != .None {
		return
	}
	w := s.wizard
	switch rig_shot.phase {
	case 0:
		rig_shot.phase = 1
		// Loading initializes the camera, so apply shot options afterwards.
		if shot.zoom > 0 {
			s.camera.zoom = clamp(shot.zoom, 0.2, 12)
		}
		if angle, ok := shot.angle.?; ok {
			s.camera.angle = angle
		}
		s.camera.show_bones = !shot.hide_bones
		if w.creature == .None {
			if x, ok := strconv.parse_f32(rig_shot.centerline); ok {
				rigger_move_centerline(x)
			}
		}
		for move in strings.split(rig_shot.moves, ";", context.temp_allocator) {
			role, _, delta := strings.partition(strings.trim_space(move), "=")
			parts := strings.split(delta, ",", context.temp_allocator)
			if len(parts) != 3 {
				continue
			}
			d: [3]f32
			for p, i in parts {
				d[i], _ = strconv.parse_f32(p)
			}
			if p, ok := domain.rig_anatomy_find(w.anatomy, role); ok {
				rigger_move_point(role, p.position + d)
			}
		}
		if w.creature == .None {
			if rig_shot.fingers != "" {
				l, _, r := strings.partition(rig_shot.fingers, ",")
				count :: proc(v: string) -> int {
					n, ok := strconv.parse_int(v)
					return ok ? clamp(n, 0, 5) : -1
				}
				s.fingers = {.L = count(l), .R = count(r)}
				rw_set_fingers(w, s.fingers)
			}
			if kind, ok := presenters.rig_profile_from_cli(rig_shot.profile); ok {
				s.profile = kind
			}
		}
		defer rigger_check_start()
		if rig_shot.name != "" {
			field_set(&s.name, rig_shot.name)
		}
		if rig_shot.folder != "" {
			field_set(&s.folder, rig_shot.folder)
		}
		if rig_shot.formats != "" {
			s.formats = {}
			for name in strings.split(rig_shot.formats, ",", context.temp_allocator) {
				for info, f in presenters.RIG_FORMATS {
					if strings.equal_fold(info.name, name) {
						s.formats += {f}
					}
				}
			}
		}
	case 1:
		rig_shot.phase = 2
		switch rig_shot.until {
		case "hands":
			if w.creature == .None {
				rigger_run(.Hands)
			}
		case "rig", "save":
			rigger_shot_run(.Generate)
		}
	case 2:
		rig_shot.phase = 3
		if rig_shot.until == "save" && w.rig != nil {
			rigger_shot_run(.Save)
		}
	case 3:
		rig_shot.phase = 4
		for name, step in RIGGER_STEP_NAMES {
			if w.creature != .None && step == .Hands {
				continue
			}
			if rig_shot.step != "" && strings.has_prefix(strings.to_lower(name, context.temp_allocator), rig_shot.step) {
				s.open = step
			}
		}
		switch rig_shot.pose {
		case "t":
			s.pose = .T_Pose
		case "a30":
			s.pose = .A_Pose_30
		case "a45":
			s.pose = .A_Pose_45
		case "test":
			s.pose = .Test_Pose
		}
		if rig_shot.look != "" {
			rigger_look_at(rig_shot.look)
		}
		rigger_view_changed()
	}
	windows[.Rigger].again = true
}

@(private = "file")
rigger_shot_run :: proc(action: Rigger_Action) {
	rigger_primary(action)
	if rig_shot.snap_after > 0 {
		shot.waited_until = sdl.GetTicks() + rig_shot.snap_after
		rig_shot.phase = 4
	}
}

// How far a shot's rig goes; "" for what the window does by itself.
rigger_shot_until :: proc() -> string {
	return shot.path != "" ? rig_shot.until : ""
}
