package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun retarget duo --a SRC[:TRACK] --a-target VMDL --b SRC[:TRACK]
// --b-target VMDL (--to DIR | --append) [options]: two interacting characters
// (two skeletons in one file, or two files playing in sync) retargeted
// together in one shared world, each clip written into its target's model
// under one name.
retarget_duo_command :: proc(s: usecases.Services, args: []string) -> int {
	flags := make([dynamic]string, context.temp_allocator)
	append(&flags, "to", "name", "engine", "passes", "own-offsets", "hold", "ik-iterations", "separate-rounds", "mode", "key-spacing", "mesh-iterations", "mesh-sweeps", "window-iterations", "mesh-threads", "point-max-contacts")
	for side in ([]string{"a", "b"}) {
		for suffix in ([]string{"", "-target", "-clip", "-preset", "-target-preset"}) {
			append(&flags, strings.concatenate({side, suffix}, context.temp_allocator))
		}
	}
	for name in duo_number_flags() {
		append(&flags, name)
	}
	parsed, error, ok := parse_arguments(args, flags[:], 0, {"append", "dry-run", "no-motion-extraction", "no-footsteps"})
	if !ok {
		return usage_error(error)
	}
	request := usecases.Duo_Request {
		to      = parsed.flags["to"],
		name    = parsed.flags["name"],
		options = domain.DEFAULT_RETARGET_OPTIONS,
		duo     = domain.DEFAULT_DUO,
	}
	_, request.append = parsed.flags["append"]
	_, request.dry_run = parsed.flags["dry-run"]
	_, request.no_motion_extraction = parsed.flags["no-motion-extraction"]
	if (request.to == "") == !request.append {
		return usage_error("retarget duo takes --to DIR (a new VMDL of each target) or --append (adds to each target)")
	}
	for side in domain.Duo_Side {
		key := side == .A ? "a" : "b"
		source, has := parsed.flags[key]
		if !has {
			return usage_error(fmt.tprintf("retarget duo needs --%s SRC[:TRACK]", key))
		}
		slot := &request.slots[side]
		slot.source, slot.track = split_track(source)
		slot.target = parsed.flags[fmt.tprintf("%s-target", key)]
		if slot.target == "" {
			return usage_error(fmt.tprintf("retarget duo needs --%s-target (an s&box armature, or the source itself)", key))
		}
		slot.clip = parsed.flags[fmt.tprintf("%s-clip", key)]
		slot.source_preset = parsed.flags[fmt.tprintf("%s-preset", key)]
		slot.target_preset = parsed.flags[fmt.tprintf("%s-target-preset", key)]
	}
	if _, off := parsed.flags["no-footsteps"]; off {
		request.options.contacts.footsteps = false
	}
	if value, has := parsed.flags["passes"]; has {
		passes, bad := presenters.names_to_set(value, presenters.RETARGET_PASS_NAMES)
		if bad != "" {
			return usage_error(fmt.tprintf("--passes: no pass named %s (%s)", bad, presenters.set_text(~bit_set[domain.Retarget_Pass]{}, presenters.RETARGET_PASS_NAMES)))
		}
		request.options.passes = passes
		request.options.patch = .Patch_Match in passes
	}
	if duo_error := parse_duo_options(parsed, &request.duo); duo_error != "" {
		return usage_error(duo_error)
	}

	result, duo_error := usecases.retarget_duo(s, request, engine_for(s, parsed))
	fmt.print(presenters.duo_text(request, result))
	if duo_error != "" {
		return failure(duo_error)
	}
	return EXIT_OK
}

// SRC[:TRACK]: the part after the last colon is a track when it is not part
// of the path (a drive letter, or a folder after it).
@(private = "file")
split_track :: proc(value: string) -> (file, track: string) {
	at := strings.last_index_byte(value, ':')
	if at <= 1 || strings.contains_any(value[at + 1:], "/\\") {
		return value, ""
	}
	return value[:at], value[at + 1:]
}

// Every two-character number as --name VALUE, with where it goes.
@(private = "file")
Duo_Number :: struct {
	flag:  string,
	value: proc(o: ^domain.Duo_Options) -> ^f32,
	low:   f32,
	high:  f32,
}

@(private = "file")
duo_numbers :: proc() -> []Duo_Number {
	@(static) numbers := [?]Duo_Number {
		{"world-scale", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.world.scale}, 0, 100},
		{"contact-near", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.contacts.near}, 0, 1},
		{"contact-speed", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.contacts.speed}, 0, 100},
		{"contact-touch", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.contacts.touch}, -1, 1},
		{"contact-fill", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.contacts.fill_gap}, 0, 10},
		{"contact-min", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.contacts.min_contact}, 0, 10},
		{"point-blend", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.point.blend}, 0, 10},
		{"trunk-reach", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.point.trunk_reach}, 0, 1},
		{"max-reach", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.point.max_reach}, 0.1, 1.5},
		{"reach-tolerance", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.point.tolerance}, 0, 1},
		{"max-lean", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.point.max_lean}, 0, 90},
		{"max-crouch", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.point.max_crouch}, 0, 1},
		{"max-shift", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.point.max_shift}, 0, 10},
		{"separate-tolerance", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.check.tolerance}, 0, 1},
		{"mesh-laplacian", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.mesh.laplacian}, 0, 1000},
		{"mesh-bones", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.mesh.bones}, 0, 1000},
		{"mesh-acceleration", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.mesh.acceleration}, 0, 1000},
		{"mesh-goals", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.mesh.goals}, 0, 1000},
		{"mesh-collision", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.mesh.collision}, 0, 1000},
		{"mesh-balance", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.mesh.balance}, 0, 1000},
		{"point-max-seconds", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.choose.max_seconds}, 0, 1000},
		{"point-max-share", proc(o: ^domain.Duo_Options) -> ^f32 {return &o.choose.max_share}, 0, 1},
	}
	return numbers[:]
}

@(private = "file")
duo_number_flags :: proc() -> []string {
	out := make([]string, len(duo_numbers()), context.temp_allocator)
	for n, i in duo_numbers() {
		out[i] = n.flag
	}
	return out
}

// The two-character options given on the command line.
@(private = "file")
parse_duo_options :: proc(parsed: Arguments, options: ^domain.Duo_Options) -> string {
	for n in duo_numbers() {
		text, has := parsed.flags[n.flag]
		if !has {
			continue
		}
		value, number := strconv.parse_f32(text)
		if !number || value < n.low || value > n.high {
			return fmt.tprintf("--%s takes a number from %g to %g", n.flag, n.low, n.high)
		}
		n.value(options)^ = value
	}
	counts := [?]struct {
		flag:  string,
		value: ^int,
		low:   int,
		high:  int,
	}{
		{"ik-iterations", &options.point.iterations, 1, 1000},
		{"separate-rounds", &options.check.rounds, 0, 100},
		{"key-spacing", &options.mesh.key_spacing, 1, 10},
		{"mesh-iterations", &options.mesh.iterations, 1, 1000},
		{"mesh-sweeps", &options.mesh.sweeps, 1, 100},
		{"window-iterations", &options.mesh.window_iterations, 1, 100},
		{"mesh-threads", &options.mesh.threads, 0, 256},
		{"point-max-contacts", &options.choose.max_contacts, 0, 1000},
	}
	for c in counts {
		if text, has := parsed.flags[c.flag]; has {
			n, number := strconv.parse_int(text)
			if !number || n < c.low || n > c.high {
				return fmt.tprintf("--%s takes a whole number from %d to %d", c.flag, c.low, c.high)
			}
			c.value^ = n
		}
	}
	if value, has := parsed.flags["mode"]; has {
		switch value {
		case "auto":
			options.mode = .Auto
		case "point":
			options.mode = .Point
		case "mesh":
			options.mode = .Mesh
		case:
			return "--mode takes auto, point or mesh"
		}
	}
	if value, has := parsed.flags["hold"]; has {
		switch value {
		case "on":
			options.point.hold = true
		case "off":
			options.point.hold = false
		case:
			return "--hold takes on or off"
		}
	}
	if value, has := parsed.flags["own-offsets"]; has {
		switch value {
		case "on":
			options.world.own_offsets = true
		case "off":
			options.world.own_offsets = false
		case:
			return "--own-offsets takes on or off"
		}
	}
	return ""
}
