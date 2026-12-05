package main

import "core:strconv"
import "core:strings"

import sq "../domain/shaderq"

// Shader quality in shot mode (toolgun-gui --screenshot … --window shader):
// a shader read, values edited, the tiers written, a bench case shown, so each
// state is shot without anyone at the window.
//
//   --shader-file PATH      the shader read
//   --shader-project DIR    the project the C# goes into
//   --shader-set LIST       ID=LOWEST,LOW,MEDIUM,HIGH;… edits, as --set
//   --shader-mode M         combo or attribute
//   --shader-follow F       the video setting, as --follow
//   --shader-case N         the bench case shown (from 0)
//   --shader-write on       Write tiers
@(private = "file")
shader_shot: struct {
	file, project, set, mode, follow, case_, write: string,
	// 0 waiting for the read, 1 written or set up, 2 done.
	phase: int,
}

shader_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--shader-file":
		shader_shot.file = value
	case "--shader-project":
		shader_shot.project = value
	case "--shader-set":
		shader_shot.set = value
	case "--shader-mode":
		shader_shot.mode = value
	case "--shader-follow":
		shader_shot.follow = value
	case "--shader-case":
		shader_shot.case_ = value
	case "--shader-write":
		shader_shot.write = value
	}
}

shader_shot_start :: proc() {
	if shot.window != .Shader {
		return
	}
	shader_open_window()
	s := &app.shader
	if m, ok := sq.parse_mode(shader_shot.mode); ok {
		s.mode = int(m)
		s.chosen = true
	}
	if f, ok := sq.parse_follow(shader_shot.follow); ok {
		s.follow = int(f)
		s.chosen = true
	}
	if shader_shot.project != "" {
		field_set(&s.project, shader_shot.project)
	}
	if shader_shot.file == "" {
		shader_shot.phase = 2
		return
	}
	field_set(&s.path, shader_shot.file)
	shader_read()
}

shader_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Shader && shader_shot.phase < 2
}

// Moves the shot on once the shader is read, and again once it is written.
shader_shot_drive :: proc() {
	if !shader_shot_pending() {
		return
	}
	s := &app.shader
	if s.reading != nil || s.writing != nil {
		return
	}
	switch shader_shot.phase {
	case 0:
		if shader_result() == nil {
			shader_shot.phase = 2
			return
		}
		// The chosen name and mode keep the sidecar's name until set.
		if s.chosen && strings.trim_space(field_text(&s.name)) == "" {
			field_set(&s.name, shader_result().plan.name)
		}
		for one in strings.split(shader_shot.set, ";", context.temp_allocator) {
			id, _, values := strings.partition(strings.trim_space(one), "=")
			parts := strings.split(values, ",", context.temp_allocator)
			if len(parts) != 4 {
				continue
			}
			for &v in s.values {
				if v.id != id {
					continue
				}
				for p, k in parts {
					field_set(&v.fields[sq.Tier(k)], strings.trim_space(p))
				}
			}
		}
		shader_shot.phase = 1
		if shader_shot.write == "on" {
			shader_write()
			return
		}
		fallthrough
	case 1:
		if n, ok := strconv.parse_int(shader_shot.case_); ok {
			s.shown = n
		}
		shader_shot.phase = 2
	}
	windows[.Shader].again = true
}
