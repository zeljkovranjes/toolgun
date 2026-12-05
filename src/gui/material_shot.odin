package main

import "core:strconv"
import "core:strings"

import "../presenters"

// The Material converter in shot mode (toolgun-gui --screenshot …
// --window material): sources read, choices made, a material selected and
// a conversion run, so each state is shot without anyone at the window.
//
//   --material-sources LIST   folders or files read, separated by ';'
//   --material-select NAME    the material selected (its name, or its row from 0)
//   --material-to PATH        where to write
//   --material-light X,Y      the light over the ball, -1 to 1
//   --material-target T       the batch's target, as --target
//   --material-size S         the batch's size, as --size
//   --material-normal N       the batch's normal mode, as --normal
//   --material-override O     NAME:KEY=VALUE,... as --set
//   --material-models on      a .vmdl per model too
//   --material-convert on     Convert
@(private = "file")
material_shot: struct {
	sources, select, to, light, target, size, normal, override, models, convert: string,
	// 0 waiting for the scan, 1 set up, 2 done.
	phase: int,
}

material_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--material-sources":
		material_shot.sources = value
	case "--material-select":
		material_shot.select = value
	case "--material-to":
		material_shot.to = value
	case "--material-light":
		material_shot.light = value
	case "--material-target":
		material_shot.target = value
	case "--material-size":
		material_shot.size = value
	case "--material-normal":
		material_shot.normal = value
	case "--material-override":
		material_shot.override = value
	case "--material-models":
		material_shot.models = value
	case "--material-convert":
		material_shot.convert = value
	}
}

material_shot_start :: proc() {
	if shot.window != .Material {
		return
	}
	material_open_window()
	s := &app.material
	if t, ok := presenters.parse_material_target(material_shot.target); ok {
		s.options.target = t
	}
	if size, ok := presenters.parse_material_size(material_shot.size); ok {
		s.options.size = size
	}
	if n, ok := presenters.parse_material_normal(material_shot.normal); ok {
		s.options.normal = n
	}
	if material_shot.override != "" {
		for one in strings.split(material_shot.override, ";", context.temp_allocator) {
			if o, problem := presenters.parse_material_override(one); problem == "" {
				o.name = strings.clone(o.name, ui.ctx.allocator)
				append(&s.overrides, o)
			}
		}
	}
	s.models = material_shot.models == "on"
	if material_shot.to != "" {
		field_set(&s.output, material_shot.to)
	}
	if x, _, y := strings.partition(material_shot.light, ","); y != "" {
		lx, x_ok := strconv.parse_f32(x)
		ly, y_ok := strconv.parse_f32(y)
		if x_ok && y_ok {
			s.light = {clamp(lx, -0.95, 0.95), clamp(ly, -0.95, 0.95)}
		}
	}
	if material_shot.sources == "" {
		material_shot.phase = 2
		return
	}
	paths := make([dynamic]string, context.temp_allocator)
	for p in strings.split(material_shot.sources, ";", context.temp_allocator) {
		if path := strings.trim_space(p); path != "" {
			append(&paths, path)
		}
	}
	material_add_sources(paths[:])
}

material_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Material && material_shot.phase < 2
}

// Moves the shot on once the sources are read.
material_shot_drive :: proc() {
	if !material_shot_pending() {
		return
	}
	s := &app.material
	if s.scanning != nil {
		return
	}
	session := material_session()
	material_shot.phase = 2
	if session != nil && material_shot.select != "" {
		if row, ok := strconv.parse_int(material_shot.select); ok && row >= 0 && row < len(session.materials) {
			s.selected = row
		} else {
			for m, i in session.materials {
				if strings.equal_fold(m.name, material_shot.select) {
					s.selected = i
					break
				}
			}
		}
	}
	if material_shot.convert == "on" {
		material_convert_start()
	}
	windows[.Material].again = true
}
