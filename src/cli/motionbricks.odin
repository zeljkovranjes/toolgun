package main

import "core:fmt"

import "../usecases"

// toolgun motionbricks clip FILE --to NEW.clip.json [--clip NAME]
// [--overwrite] [--engine DIR]: a motion file's clip on the SOMA skeleton, for
// the poses of the MotionBricks editor.
motionbricks_command :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 || args[0] != "clip" {
		return usage_error("motionbricks needs clip")
	}
	parsed, error, ok := parse_arguments(args[1:], {"to", "clip", "engine"}, 1, {"overwrite"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("motionbricks clip needs a FILE with a motion")
	}
	if parsed.flags["to"] == "" {
		return usage_error("motionbricks clip needs --to NEW.clip.json")
	}
	_, overwrite := parsed.flags["overwrite"]
	result, import_error := usecases.motion_clip_import(s, {
		path = parsed.positional[0],
		clip = parsed.flags["clip"],
		to = parsed.flags["to"],
		engine = engine_for(s, parsed),
		overwrite = overwrite,
	})
	if import_error != "" {
		return failure(import_error)
	}
	fmt.printfln("wrote    %s", result.path)
	fmt.printfln("clip     %s, %.2f s", result.clip, result.seconds)
	if len(result.clips) > 1 {
		fmt.printfln("The file has %d clips; --clip NAME takes another:", len(result.clips))
		for name in result.clips {
			fmt.printfln("  %s", name)
		}
	}
	return EXIT_OK
}
