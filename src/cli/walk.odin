package main

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun walk MODEL [--speed M_S] [--gait NAME] [--as clip|live|both]
// [--step-height F] [--stride F] [--bob F] [--lean F] [--turn DEG_S]
// [--root-motion in-place|extract|keep] [--to FILE] [--name walk] [--dry-run]
// [--json] [--engine DIR]: makes a walk for a model with legs, as a clip in
// its VMDL or a file, or as what the Walk component steps by.
walk_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"speed", "gait", "as", "step-height", "stride", "bob", "lean", "turn", "root-motion", "to", "name", "engine"}, 1, {"dry-run", "json"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("walk needs a MODEL: a .vmdl, .fbx, .glb, .gltf or .dmx")
	}
	request := usecases.Walk_Request {
		settings = domain.WALK_SETTINGS,
		forms    = {.Clip},
		to       = parsed.flags["to"],
		name     = "walk",
	}
	t := &request.settings
	Number :: struct {
		flag:   string,
		to:     ^f32,
		lo, hi: f32,
	}
	for n in ([?]Number{{"speed", &t.speed, .01, 100}, {"step-height", &t.step_height, 0, 5}, {"stride", &t.stride, .2, 3}, {"bob", &t.bob, 0, 5}, {"lean", &t.lean, -5, 5}, {"turn", &t.turn, -360, 360}}) {
		text, has := parsed.flags[n.flag]
		if !has {
			continue
		}
		value, is_number := strconv.parse_f32(text)
		if !is_number || !(value >= n.lo && value <= n.hi) {
			return usage_error(fmt.tprintf("--%s is a number from %g to %g", n.flag, n.lo, n.hi))
		}
		n.to^ = value
	}
	if text, has := parsed.flags["gait"]; has {
		gait, known := domain.walk_gait_from(text)
		if !known {
			return usage_error(fmt.tprintf("unknown gait %s: auto, walk, trot, run, pace, gallop, wave, ripple or tripod", text))
		}
		t.gait = gait
	}
	if text, has := parsed.flags["as"]; has {
		switch text {
		case "clip":
			request.forms = {.Clip}
		case "live":
			request.forms = {.Live}
		case "both":
			request.forms = {.Clip, .Live}
		case:
			return usage_error("--as is clip, live or both")
		}
	}
	if text, has := parsed.flags["root-motion"]; has {
		switch text {
		case "in-place":
			request.root_motion = .In_Place
		case "extract":
			request.root_motion = .Extract
		case "keep":
			request.root_motion = .Keep
		case:
			return usage_error("--root-motion is in-place, extract or keep")
		}
	}
	if text, has := parsed.flags["name"]; has {
		request.name = strings.clone(text)
	}
	_, request.dry_run = parsed.flags["dry-run"]
	_, as_json := parsed.flags["json"]

	result, walk_error := usecases.walk_run(s, parsed.positional[0], request, engine_for(s, parsed))
	if walk_error != "" {
		return failure(walk_error)
	}
	if as_json {
		fmt.println(presenters.walk_json(result))
		return EXIT_OK
	}
	fmt.printfln("%s: %s", filepath.base(parsed.positional[0]), presenters.walk_text(result))
	for line in presenters.walk_lines(result) {
		fmt.printfln("  %s", line)
	}
	for f in result.found {
		fmt.printfln("  check: %s", presenters.anim_finding_text(f, result.fps))
	}
	for n in result.notes {
		fmt.printfln("note: %s", n)
	}
	fmt.println(result.written ? "Wrote:" : "Would write:")
	for f in result.files {
		fmt.printfln("  %s%s", f.path, f.note != "" ? fmt.tprintf(" (%s)", f.note) : "")
	}
	return EXIT_OK
}
