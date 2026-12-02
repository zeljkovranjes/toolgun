package main

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:time"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun retarget map FILE [--preset NAME] [--target FILE] [--engine DIR]
// [--json]: the rig's bone mapping, how sure it is of each role, the preset it
// used, its body profile and, with a target, whether the motion fits it.
retarget_map_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"preset", "target", "engine"}, 1, {"json", "timing"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("retarget map needs a FILE")
	}
	engine_path := engine_for(s, parsed)
	presets := usecases.retarget_presets(s, context.temp_allocator)

	started := time.tick_now()
	source, open_error := usecases.retarget_open(s, parsed.positional[0], context.allocator, engine_path)
	if open_error != "" {
		return failure(open_error)
	}
	opened := time.tick_since(started)
	mapping, preset, map_error := map_source(source, presets, parsed.flags["preset"])
	if map_error != "" {
		return failure(map_error)
	}
	profile := usecases.retarget_profile(source, mapping)
	mapped := time.tick_since(started) - opened

	compatibility: Maybe(domain.Compatibility)
	target_source: usecases.Retarget_Source
	target_preset: string
	if target_path, has := parsed.flags["target"]; has {
		target_error: string
		target_source, target_error = usecases.retarget_open(s, target_path, context.allocator, engine_path)
		if target_error != "" {
			return failure(target_error)
		}
		target_mapping: domain.Bone_Mapping
		target_mapping, target_preset = usecases.retarget_detect(s, target_source.skeleton, presets)
		target_profile := usecases.retarget_profile(target_source, target_mapping)
		compatibility = usecases.retarget_compatibility(profile, target_profile, mapping, target_mapping)
	}

	if _, json := parsed.flags["json"]; json {
		fmt.println(presenters.retarget_json(source, mapping, preset, profile, compatibility))
		return EXIT_OK
	}
	fmt.println(source.path)
	fmt.printfln("  %s", presenters.source_summary(source))
	fmt.printfln("preset   %s", preset != "" ? preset : "none (detected from names and structure)")
	fmt.printfln("rest     %s pose", presenters.rest_pose_name(domain.rest_pose_of(source.skeleton, mapping)))
	fmt.print(presenters.format_table(presenters.mapping_rows(source.skeleton, mapping), "  "))
	fmt.print(presenters.profile_text(source.skeleton, profile))
	if c, has := compatibility.?; has {
		fmt.printfln("target   %s (%s)", target_source.path, target_preset != "" ? target_preset : "detected")
		fmt.print(presenters.compatibility_text(c))
	}
	for note in source.notes {
		fmt.eprintfln("toolgun: %s", note)
	}
	if _, timing := parsed.flags["timing"]; timing {
		fmt.eprintfln("toolgun: read in %v, mapped and profiled in %v", opened, mapped)
	}
	return EXIT_OK
}

// The mapping a named preset gives, or the detected one.
@(private = "file")
map_source :: proc(source: usecases.Retarget_Source, presets: []domain.Preset, name: string) -> (mapping: domain.Bone_Mapping, preset: string, error: string) {
	if name == "" {
		mapping, preset = usecases.retarget_detect({}, source.skeleton, presets)
		return
	}
	for p in presets {
		if p.name == name {
			return usecases.retarget_apply_preset(source.skeleton, p), p.name, ""
		}
	}
	return {}, "", fmt.tprintf("no preset named %s; toolgun retarget presets lists them", name)
}

@(private = "file")
engine_for :: proc(s: usecases.Services, parsed: Arguments) -> string {
	if engine, has := parsed.flags["engine"]; has {
		return engine
	}
	return usecases.saved_engine(s, context.temp_allocator)
}

// toolgun retarget presets: the shipped presets and the user's.
retarget_presets_command :: proc(s: usecases.Services, args: []string) -> int {
	_, error, ok := parse_arguments(args, {}, 0)
	if !ok {
		return usage_error(error)
	}
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, presenters.row("name", "label", "from", "rest", "roles"))
	for p in usecases.retarget_presets(s, context.temp_allocator) {
		roles := make(map[domain.Role]bool, 64, context.temp_allocator)
		for b in p.bones {
			roles[b.role] = true
		}
		append(&rows, presenters.row(p.name, p.label, p.user ? "user" : "shipped", presenters.rest_pose_name(p.rest_pose), fmt.tprint(len(roles))))
	}
	fmt.print(presenters.format_table(rows[:]))
	return EXIT_OK
}

// toolgun retarget save-preset FILE NAME [--preset NAME]: saves the mapping map
// shows for FILE as a user preset.
retarget_save_preset_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"preset", "engine"}, 2)
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) < 2 {
		return usage_error("retarget save-preset needs a FILE and a NAME")
	}
	source, open_error := usecases.retarget_open(s, parsed.positional[0], context.allocator, engine_for(s, parsed))
	if open_error != "" {
		return failure(open_error)
	}
	mapping, _, map_error := map_source(source, usecases.retarget_presets(s, context.temp_allocator), parsed.flags["preset"])
	if map_error != "" {
		return failure(map_error)
	}
	if save_error := usecases.retarget_save_preset(s, parsed.positional[1], source.skeleton, mapping); save_error != "" {
		return failure(save_error)
	}
	fmt.printfln("saved preset %s (%d roles)", parsed.positional[1], domain.core_mapped(mapping))
	return EXIT_OK
}

// toolgun retarget clips FILE: every clip a file holds or a model plays.
retarget_clips_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, 1)
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("retarget clips needs a FILE")
	}
	source, open_error := usecases.retarget_open(s, parsed.positional[0], context.allocator, engine_for(s, parsed))
	if open_error != "" {
		return failure(open_error)
	}
	rows := make([dynamic][]string, context.temp_allocator)
	append(&rows, presenters.row("clip", "frames", "fps", "from"))
	for c, i in source.clips {
		from := source.clip_sources[i]
		file := from.anim != "" ? from.anim : from.file
		frames := c.frames > 0 ? fmt.tprint(c.frames) : "-"
		fps := c.fps > 0 ? fmt.tprintf("%g", c.fps) : "-"
		append(&rows, presenters.row(c.name, frames, fps, file != "" ? short_path(file) : "this file"))
	}
	fmt.print(presenters.format_table(rows[:]))
	return EXIT_OK
}

// toolgun retarget check FILE... [--engine DIR] [--summary]: for each file,
// every mesh part's material and textures, found or not, and its bounds
// skinned at rest against the file's bind pose; then, for several files, how
// many passed and why the others failed. --summary prints one line a file.
retarget_check_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, max(int), {"summary"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("retarget check needs a FILE")
	}
	_, summary := parsed.flags["summary"]
	// Each file's reading frees the temporary allocator after it, so what the
	// loop keeps lives in the command's own.
	engine_path := strings.clone(engine_for(s, parsed))
	paths := slice.clone(parsed.positional[:])
	passed, failed, unreadable := 0, 0, 0
	failures := make([dynamic]string)
	for path in paths {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		check, check_error := usecases.retarget_check(s, path, virtual.arena_allocator(&arena), engine_path)
		if check_error != "" {
			unreadable += 1
			fmt.printfln("%s: UNREADABLE: %s", path, check_error)
			append(&failures, fmt.aprintf("%s: unreadable: %s", path, check_error))
			continue
		}
		verdict := check.passed ? "pass" : "FAIL"
		if check.passed {
			passed += 1
		} else {
			failed += 1
			append(&failures, fmt.aprintf("%s: %s", path, presenters.check_failures(check)))
		}
		meshes := len(check.source.meshes) == 0 ? "no mesh" : fmt.tprintf("%d parts, %d materials", len(check.parts), len(check.source.materials))
		fmt.printfln("%s: %s (%s)", path, verdict, meshes)
		if !summary && len(check.parts) > 0 {
			fmt.print(presenters.format_table(presenters.check_rows(check), "  "))
		}
		free_all(context.temp_allocator)
	}
	if len(paths) > 1 {
		fmt.printfln("\n%d files: %d passed, %d failed, %d unreadable", len(paths), passed, failed, unreadable)
		for f in failures {
			fmt.printfln("  %s", f)
		}
	}
	return failed + unreadable == 0 ? EXIT_OK : EXIT_FAILURE
}

@(private = "file")
short_path :: proc(path: string) -> string {
	if i := strings.index(path, "/models/"); i >= 0 {
		return path[i + 1:]
	}
	return path
}
