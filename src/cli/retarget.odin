package main

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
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

// toolgun retarget export SRC --to NEW.vmdl [--clips A,B] [--trim [CLIP:]A-B,...]
// [--cut [CLIP:]A-B,...] [--engine DIR] [--dry-run]: makes a new s&box model of
// SRC's mesh, materials, textures, skeleton and clips, then reads it back.
retarget_export_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "clips", "trim", "cut", "engine"}, 1, {"dry-run"})
	if !ok {
		return usage_error(error)
	}
	to, has_to := parsed.flags["to"]
	if len(parsed.positional) == 0 || !has_to {
		return usage_error("retarget export needs a source FILE and --to NEW.vmdl")
	}
	options: usecases.Export_Options
	if clips, has := parsed.flags["clips"]; has {
		options.clips = strings.split(clips, ",", context.temp_allocator)
	}
	trims, trim_error := parse_trims(parsed)
	if trim_error != "" {
		return usage_error(trim_error)
	}
	options.trims = trims
	_, options.dry_run = parsed.flags["dry-run"]
	engine := engine_for(s, parsed)
	result, export_error := usecases.retarget_export(s, parsed.positional[0], to, options, engine)
	if export_error != "" {
		return failure(export_error)
	}
	return report_output(s, result, engine)
}

// toolgun retarget append VMDL --clip FILE[:CLIP] [--as NAME] [--replace NAME]
// [--trim A-B | --cut A-B] [--engine DIR] [--dry-run]: adds one clip to a model,
// backing it up first, then reads it back.
retarget_append_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"clip", "as", "replace", "trim", "cut", "engine"}, 1, {"dry-run"})
	if !ok {
		return usage_error(error)
	}
	clip, has_clip := parsed.flags["clip"]
	if len(parsed.positional) == 0 || !has_clip {
		return usage_error("retarget append needs a VMDL and --clip FILE[:CLIP]")
	}
	file, clip_name := split_clip(clip)
	trims, trim_error := parse_trims(parsed)
	if trim_error != "" {
		return usage_error(trim_error)
	}
	ranges := make([]domain.Frame_Range, len(trims), context.temp_allocator)
	for trim, i in trims {
		if trim.clip != "" {
			return usage_error("retarget append takes --trim A-B and --cut A-B for its one clip, without a clip name")
		}
		ranges[i] = trim.range
	}
	request := usecases.Append_Request {
		file    = file,
		clips   = {{clip = clip_name, as_name = parsed.flags["as"], trims = ranges}},
		replace = parsed.flags["replace"],
	}
	_, request.dry_run = parsed.flags["dry-run"]
	engine := engine_for(s, parsed)
	result, append_error := usecases.retarget_append(s, parsed.positional[0], request, engine)
	if append_error != "" {
		return failure(append_error)
	}
	return report_output(s, result, engine, images = false)
}

// The files written (or, for a dry run, to be written), the clips, and what
// reading the model back finds; images false skips decoding its textures.
@(private = "file")
report_output :: proc(s: usecases.Services, result: usecases.Export_Result, engine: string, images := true) -> int {
	fmt.printfln("%s %s", result.written ? "wrote" : "would write", result.vmdl)
	fmt.print(presenters.format_table(presenters.output_rows(result), "  "))
	for c in result.clips {
		fmt.printfln("clip     %s", presenters.output_clip_text(c))
	}
	if result.graph_references > 0 {
		fmt.printfln("graph    %d AnimGraph2 nodes play the replacement", result.graph_references)
	}
	for note in result.notes {
		fmt.eprintfln("toolgun: %s", note)
	}
	if !result.written {
		return EXIT_OK
	}
	names := make([]string, len(result.clips), context.temp_allocator)
	for c, i in result.clips {
		names[i] = c.name
	}
	check, check_error := usecases.retarget_check_output(s, result.vmdl, names, engine, images)
	if check_error != "" {
		return failure(fmt.tprintf("reading %s back: %s", result.vmdl, check_error))
	}
	fmt.printfln("read back: %s", presenters.check_text(check))
	if !presenters.check_passed(check) {
		return failure("the written model does not read back with every clip")
	}
	return EXIT_OK
}

// FILE:CLIP, the clip after the last colon unless that colon is a Windows
// drive's or what follows it is a path.
@(private = "file")
split_clip :: proc(value: string) -> (file, clip: string) {
	colon := strings.last_index_byte(value, ':')
	if colon <= 1 || strings.contains_any(value[colon + 1:], `/\`) {
		return value, ""
	}
	return value[:colon], value[colon + 1:]
}

// --trim and --cut lists: [CLIP:]FIRST-LAST, comma-separated.
@(private = "file")
parse_trims :: proc(parsed: Arguments) -> (trims: []usecases.Clip_Trim, error: string) {
	list := make([dynamic]usecases.Clip_Trim, context.temp_allocator)
	for flag in ([?]string{"trim", "cut"}) {
		value, has := parsed.flags[flag]
		if !has {
			continue
		}
		for item in strings.split(value, ",", context.temp_allocator) {
			clip, range := "", item
			if colon := strings.last_index_byte(item, ':'); colon >= 0 {
				clip, range = item[:colon], item[colon + 1:]
			}
			first_text, dash, last_text := strings.partition(range, "-")
			first, first_ok := strconv.parse_int(strings.trim_space(first_text))
			last, last_ok := strconv.parse_int(strings.trim_space(last_text))
			if dash == "" || !first_ok || !last_ok || first < 0 || last < first {
				return nil, fmt.tprintf("--%s takes [CLIP:]FIRST-LAST frames, as 10-40; not %s", flag, item)
			}
			append(&list, usecases.Clip_Trim{clip = clip, range = {first = first, last = last, cut = flag == "cut"}})
		}
	}
	return list[:], ""
}
