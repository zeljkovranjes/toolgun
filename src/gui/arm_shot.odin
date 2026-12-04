package main

import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../presenters"

// The Arm Retargeter in shot mode (toolgun-gui --screenshot … --window arm):
// files added, a target and output chosen, options set, and the mapping
// popup, the preview or a conversion open, so each state is shot without
// anyone at the window.
//
//   --arm-sources "A;B"      files added as Add files… adds them
//   --arm-target T           human, citizen, a .vmdl or an FBX of hands
//   --arm-project DIR        the project the output goes in
//   --arm-model ASSET        the output model in the project's Assets
//   --arm-existing VMDL      add to this model instead
//   --arm-fps N              Sample fps
//   --arm-off LIST           options turned off: graph, backup, tracks, ik,
//                            travel, scale, grip (weapon turns weapon-compatible on)
//   --arm-untick LIST        rows left unticked, by index
//   --arm-mapping target|N   the mapping popup on the target or row N's file
//   --arm-preview N          the preview on row N; with --arm-view first|third,
//                            --arm-time S, --arm-ghost on, --arm-skeleton on,
//                            --arm-weapon off
//   --arm-convert all|N      Convert all, or row N's Looks good — Convert
//   --arm-snap-after MS      shoot MS after the conversion starts, while it runs
@(private = "file")
arm_shot: struct {
	sources, target, project, model, existing, fps, off, untick, mapping, preview, view, time, ghost, skeleton, weapon, convert: string,
	snap_after: u64,
	// 0 waiting for the files and the target, 1 set up, 2 done.
	phase: int,
}

arm_shot_flag :: proc(flag, value: string) {
	switch flag {
	case "--arm-sources":
		arm_shot.sources = value
	case "--arm-target":
		arm_shot.target = value
	case "--arm-project":
		arm_shot.project = value
	case "--arm-model":
		arm_shot.model = value
	case "--arm-existing":
		arm_shot.existing = value
	case "--arm-fps":
		arm_shot.fps = value
	case "--arm-off":
		arm_shot.off = value
	case "--arm-untick":
		arm_shot.untick = value
	case "--arm-mapping":
		arm_shot.mapping = value
	case "--arm-preview":
		arm_shot.preview = value
	case "--arm-view":
		arm_shot.view = value
	case "--arm-time":
		arm_shot.time = value
	case "--arm-ghost":
		arm_shot.ghost = value
	case "--arm-skeleton":
		arm_shot.skeleton = value
	case "--arm-weapon":
		arm_shot.weapon = value
	case "--arm-convert":
		arm_shot.convert = value
	case "--arm-snap-after":
		arm_shot.snap_after, _ = strconv.parse_u64(value)
	}
}

arm_shot_start :: proc() {
	if shot.window != .Arm {
		return
	}
	arm_open_window()
	s := &app.arm
	if arm_shot.project != "" {
		field_set(&s.project, arm_shot.project)
	}
	if arm_shot.model != "" {
		field_set(&s.model, arm_shot.model)
	}
	if arm_shot.existing != "" {
		s.existing, s.output_mode = arm_shot.existing, .Existing
	}
	if arm_shot.fps != "" {
		field_set(&s.fps, arm_shot.fps)
	}
	switch arm_shot.target {
	case "", "human":
	case "citizen":
		s.target_choice = .Citizen
	case:
		lower := strings.to_lower(arm_shot.target, context.temp_allocator)
		choice: presenters.Arm_Target_Choice = strings.has_suffix(lower, ".fbx") ? .Custom_Hands : .Custom_Model
		s.custom[choice], s.target_choice = arm_shot.target, choice
	}
	arm_target_reopen()
	if arm_shot.sources != "" {
		arm_add_files(strings.split(arm_shot.sources, ";", context.temp_allocator))
	}
}

arm_shot_pending :: proc() -> bool {
	return shot.path != "" && shot.window == .Arm && arm_shot.phase < 2
}

// Moves the shot on once the files and the target are read.
arm_shot_drive :: proc() {
	if !arm_shot_pending() {
		return
	}
	s := &app.arm
	for f in s.files {
		if f.job != nil && !job_done(f.job) {
			return
		}
	}
	if s.stock != nil && !job_done(s.stock) || s.target != nil && !job_done(s.target) {
		return
	}
	switch arm_shot.phase {
	case 0:
		arm_shot.phase = 1
		for name in strings.split(arm_shot.off, ",", context.temp_allocator) {
			switch strings.trim_space(name) {
			case "graph":
				s.options.auto_configure_anim_graph = false
			case "backup":
				s.options.backup = false
			case "tracks":
				s.options.preserve_source_tracks = false
			case "ik":
				s.options.motion.solve_arm_ik = false
			case "travel":
				s.options.motion.transfer_wrist_position = false
			case "scale":
				s.options.motion.scale_wrist_travel = false
			case "grip":
				s.options.motion.preserve_weapon_grip = false
			case "weapon":
				s.options.weapon_compatible = true
			}
		}
		for n in strings.split(arm_shot.untick, ",", context.temp_allocator) {
			if i, ok := strconv.parse_int(strings.trim_space(n)); ok && i >= 0 && i < len(s.rows) {
				s.rows[i].on = false
			}
		}
	case 1:
		arm_shot.phase = 2
		switch arm_shot.mapping {
		case "":
		case "target":
			arm_mapping_open(-1)
		case:
			if i, ok := strconv.parse_int(arm_shot.mapping); ok && i >= 0 && i < len(s.rows) {
				arm_mapping_open(s.rows[i].file)
			}
		}
		if i, ok := strconv.parse_int(arm_shot.preview); ok {
			arm_preview_open(i)
			arm_preview_shot(arm_shot.view != "third", arm_shot.ghost == "on", arm_shot.skeleton == "on", arm_shot.weapon != "off", arm_shot.time)
		}
		switch arm_shot.convert {
		case "":
		case "all":
			arm_convert_start()
		case:
			if i, ok := strconv.parse_int(arm_shot.convert); ok {
				arm_convert_start(i)
			}
		}
		if arm_shot.convert != "" && arm_shot.snap_after > 0 {
			shot.waited_until = sdl.GetTicks() + arm_shot.snap_after
		}
	}
	windows[.Arm].again = true
}
