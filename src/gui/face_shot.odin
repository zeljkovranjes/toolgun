package main

import "core:strconv"
import "core:strings"

import "../domain"

// Face shapes in shot mode (toolgun-gui --screenshot … --window face): heads
// opened, shapes posed, a marker selected or placed and a write made, so each
// state is shot without anyone at the window.
//
//   --face-source PATH      the head with shapes
//   --face-target PATH      the head to give them to
//   --face-shape NAME,...   shapes posed (and the first selected)
//   --face-weight W         their weight, 0 to 1 (1 when not given)
//   --face-hide WORD,...    parts left out of the previews: those whose
//                           label ("… in front of the eyes") holds a word
//   --face-marker SIDE:NAME[:X,Y,Z]  a marker selected on source or target;
//                           with a place, put there by hand (canonical frame)
//   --face-angle A          front, side or orbit
//   --face-to PATH          the new model
//   --face-write on         Write model
@(private = "file")
face_shot: struct {
	source, target, shapes, weight, hide, marker, angle, to, write: string,
	// 0 waiting for the heads and the fit, 1 waiting for a fit after a
	// marker placed by hand, 2 done.
	phase: int,
}

face_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--face-source":
		face_shot.source = value
	case "--face-target":
		face_shot.target = value
	case "--face-shape":
		face_shot.shapes = value
	case "--face-weight":
		face_shot.weight = value
	case "--face-hide":
		face_shot.hide = value
	case "--face-marker":
		face_shot.marker = value
	case "--face-angle":
		face_shot.angle = value
	case "--face-to":
		face_shot.to = value
	case "--face-write":
		face_shot.write = value
	}
}

face_shot_start :: proc() {
	if shot.window != .Face {
		return
	}
	face_open_window()
	s := &app.face
	switch face_shot.angle {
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
	if face_shot.source == "" && face_shot.target == "" {
		face_shot.phase = 2
	}
}

face_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Face && face_shot.phase < 2
}

// Moves the shot on once the heads are read and fitted.
face_shot_drive :: proc() {
	if !face_shot_pending() {
		return
	}
	s := &app.face
	// The heads are opened once the install is found, as a user would.
	if lookup := app.install.lookup; lookup != nil && !job_done(lookup) {
		return
	}
	if s.paths[FACE_SOURCE] == "" && face_shot.source != "" {
		face_open_file(FACE_SOURCE, face_shot.source)
	}
	if s.paths[FACE_TARGET] == "" && face_shot.target != "" {
		face_open_file(FACE_TARGET, face_shot.target)
	}
	// One head can be inspected without a fit. Only a pair can start one.
	if s.opening[0] != nil || s.opening[1] != nil || s.running != nil || s.stale && face_file(FACE_SOURCE) != nil && face_file(FACE_TARGET) != nil {
		return
	}
	result := face_result()
	switch face_shot.phase {
	case 0:
		if result == nil {
			face_shot.phase = 2
			break
		}
		if face_shot.to != "" {
			field_set(&s.output, face_shot.to)
		}
		weight: f32 = 1
		if w, ok := strconv.parse_f32(face_shot.weight); ok {
			weight = clamp(w, 0, 1)
		}
		first := true
		for name in strings.split(face_shot.shapes, ",", context.temp_allocator) {
			for sh, i in result.transfer.shapes {
				if name != "" && strings.equal_fold(sh.name, name) {
					s.weights[i] = weight
					if first {
						s.selected, first = i, false
					}
				}
			}
		}
		s.reveal = true
		for word in strings.split(face_shot.hide, ",", context.temp_allocator) {
			if word == "" {
				continue
			}
			lower := strings.to_lower(word, context.temp_allocator)
			for side in 0 ..< 2 {
				head := side == FACE_SOURCE ? &result.transfer.source : &result.transfer.target
				for c, i in head.components {
					if face_part_listed(c) && strings.contains(strings.to_lower(face_part_label(head, c), context.temp_allocator), lower) {
						face_part_hide(side, face_part_key(i), true)
					}
				}
			}
		}
		face_preview_pose()
		face_shot.phase = 2
		if face_shot.marker != "" {
			parts := strings.split(face_shot.marker, ":", context.temp_allocator)
			side := len(parts) > 0 && parts[0] == "source" ? FACE_SOURCE : FACE_TARGET
			if len(parts) > 1 {
				if l, ok := domain.face_landmark_by_name(parts[1]); ok {
					s.marker, s.marker_side = int(l), side
					if len(parts) > 2 {
						xyz := strings.split(parts[2], ",", context.temp_allocator)
						if len(xyz) == 3 {
							x, _ := strconv.parse_f32(xyz[0])
							y, _ := strconv.parse_f32(xyz[1])
							z, _ := strconv.parse_f32(xyz[2])
							face_place_marker(side, l, {x, y, z})
							face_shot.phase = 1
						}
					}
				}
			}
		}
		if face_shot.phase == 2 && face_shot.write == "on" {
			face_write_start()
		}
	case 1:
		face_shot.phase = 2
		if face_shot.write == "on" {
			face_write_start()
		}
	}
	windows[.Face].again = true
}
