package main

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../domain"
import "../presenters"

// Limb reach's flags on retarget convert (after toyxyz-blender-retargeter).
// Any of them turns the reach pass on, as --reach does.
@(private = "file")
REACH_VALUES := [?]string {
	"reach-strength",
	"travel",
	"travel-multiplier",
	"hip-offset",
	"foot-reach",
	"foot-reach-left",
	"foot-reach-right",
	"hand-reach",
	"hand-reach-left",
	"hand-reach-right",
	"hand-mode",
	"ankle-solver",
	"knee-extension",
	"knee-bend",
	"foot-stiffness",
	"source-floor",
	"target-floor",
	"source-floor-offset",
	"target-floor-offset",
	"heel-marker",
	"ball-marker",
}

@(private = "file")
REACH_SWITCHES := [?]string{"reach", "no-floor-contact"}

@(private)
reach_flags :: proc(allocator := context.temp_allocator) -> []string {
	return slice.concatenate([][]string{REACH_VALUES[:], REACH_SWITCHES[:]}, allocator)
}

// The reach flags taken out of args (they go to apply_reach_flags), and the rest.
take_reach_flags :: proc(args: []string) -> (rest: []string, reach: map[string]string) {
	kept := make([dynamic]string, context.temp_allocator)
	reach = make(map[string]string, context.temp_allocator)
	outer: for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !strings.has_prefix(arg, "--") {
			append(&kept, arg)
			continue
		}
		name, separator, value := strings.partition(arg[2:], "=")
		for s in REACH_SWITCHES {
			if s == name && separator == "" {
				reach[name] = ""
				continue outer
			}
		}
		for v in REACH_VALUES {
			if v != name {
				continue
			}
			if separator == "" && i + 1 < len(args) {
				i += 1
				value = args[i]
			}
			reach[name] = value
			continue outer
		}
		append(&kept, arg)
	}
	return kept[:], reach
}

// Sets options' limb reach from the flags take_reach_flags found; an error
// says which flag is wrong.
apply_reach_flags :: proc(reach: map[string]string, options: ^domain.Retarget_Options) -> (error: string) {
	if len(reach) == 0 {
		return ""
	}
	options.passes += {.Reach}
	r := &options.reach
	number :: proc(reach: map[string]string, flag: string, low, high: f32, out: ^f32) -> string {
		text, has := reach[flag]
		if !has {
			return ""
		}
		value, ok := strconv.parse_f32(text)
		if !ok || value < low || value > high {
			return fmt.tprintf("--%s takes a number from %g to %g", flag, low, high)
		}
		out^ = value
		return ""
	}
	weights :: proc(reach: map[string]string, flag: string, out: ^domain.Reach_Weights) -> string {
		text, has := reach[flag]
		if !has {
			return ""
		}
		position, _, rotation := strings.partition(text, ",")
		p, p_ok := strconv.parse_f32(position)
		w := domain.Reach_Weights{p, out.rotation}
		ok := p_ok && p >= 0 && p <= 1
		if rotation != "" {
			q, q_ok := strconv.parse_f32(rotation)
			w.rotation = q
			ok &&= q_ok && q >= 0 && q <= 1
		}
		if !ok {
			return fmt.tprintf("--%s takes POSITION[,ROTATION], each from 0 to 1", flag)
		}
		out^ = w
		return ""
	}
	vector :: proc(reach: map[string]string, flag: string, out: ^[3]f32) -> string {
		text, has := reach[flag]
		if !has {
			return ""
		}
		parts := strings.split(text, ",", context.temp_allocator)
		if len(parts) != 3 {
			return fmt.tprintf("--%s takes OUTWARD,UP,FORWARD in metres", flag)
		}
		for part, i in parts {
			value, ok := strconv.parse_f32(part)
			if !ok {
				return fmt.tprintf("--%s takes OUTWARD,UP,FORWARD in metres", flag)
			}
			out[i] = value
		}
		return ""
	}
	choose :: proc(reach: map[string]string, flag: string, names: [$E]string, out: ^E) -> string {
		text, has := reach[flag]
		if !has {
			return ""
		}
		value, ok := presenters.name_to_enum(text, names)
		if !ok {
			return fmt.tprintf("--%s takes %s", flag, presenters.set_text(~bit_set[E]{}, names))
		}
		out^ = value
		return ""
	}
	errors := [?]string {
		number(reach, "reach-strength", 0, 1, &r.strength),
		choose(reach, "travel", presenters.TRAVEL_NAMES, &r.travel),
		number(reach, "travel-multiplier", 0, 4, &r.travel_multiplier),
		number(reach, "hip-offset", -1, 1, &r.hip_offset),
		weights(reach, "foot-reach", &r.feet[0]),
		weights(reach, "foot-reach", &r.feet[1]),
		weights(reach, "foot-reach-left", &r.feet[0]),
		weights(reach, "foot-reach-right", &r.feet[1]),
		weights(reach, "hand-reach", &r.hands[0]),
		weights(reach, "hand-reach", &r.hands[1]),
		weights(reach, "hand-reach-left", &r.hands[0]),
		weights(reach, "hand-reach-right", &r.hands[1]),
		choose(reach, "hand-mode", presenters.HAND_REACH_NAMES, &r.hand_mode),
		number(reach, "knee-extension", 0, 1, &r.knee_extension),
		number(reach, "knee-bend", 0, 1, &r.knee_bend),
		number(reach, "foot-stiffness", 0, 1, &r.foot_stiffness),
		choose(reach, "source-floor", presenters.FLOOR_NAMES, &r.source_floor),
		choose(reach, "target-floor", presenters.FLOOR_NAMES, &r.target_floor),
		number(reach, "source-floor-offset", -2, 2, &r.source_floor_offset),
		number(reach, "target-floor-offset", -2, 2, &r.target_floor_offset),
		vector(reach, "heel-marker", &r.heel_marker),
		vector(reach, "ball-marker", &r.ball_marker),
	}
	for e in errors {
		if e != "" {
			return e
		}
	}
	if solver, has := reach["ankle-solver"]; has {
		switch solver {
		case "staged":
			r.staged = true
		case "guided":
			r.staged = false
		case:
			return "--ankle-solver takes staged or guided"
		}
	}
	if _, off := reach["no-floor-contact"]; off {
		r.floor_contact = false
	}
	return ""
}
