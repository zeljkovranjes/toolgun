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

// The install the retarget commands read s&box's own files from (the citizen
// models a target names): --engine's folder, else the one every command uses
// (resolve_engine: the saved choice, FACEPUNCH_ENGINE, Steam's, a running one
// or a search). "" without one: a rig file of the user's own needs none.
@(private)
engine_for :: proc(s: usecases.Services, parsed: Arguments) -> string {
	if engine, has := parsed.flags["engine"]; has {
		return engine
	}
	_, json := parsed.flags["json"]
	json ||= parsed.flags["report"] == "json"
	engine, _, found := resolve_engine(s, "", interactive = !json, report_missing = false)
	return found ? engine.path : ""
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
	append(&rows, presenters.row("clip", "frames", "fps", "markup", "from"))
	for c, i in source.clips {
		from := source.clip_sources[i]
		file := from.anim != "" ? from.anim : from.file
		frames := c.frames > 0 ? fmt.tprint(c.frames) : "-"
		fps := c.fps > 0 ? fmt.tprintf("%g", c.fps) : "-"
		append(&rows, presenters.row(c.name, frames, fps, presenters.clip_markup_text(from), file != "" ? short_path(file) : "this file"))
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
	slashed, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	if i := strings.index(slashed, "/models/"); i >= 0 {
		return path[i + 1:]
	}
	return path
}

// toolgun retarget export SRC --to NEW.vmdl [--clips A,B] [--trim [CLIP:]A-B,...]
// [--cut [CLIP:]A-B,...] [--engine DIR] [--dry-run]: makes a new s&box model of
// SRC's mesh, materials, textures, skeleton and clips, then reads it back.
retarget_export_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "clips", "trim", "cut", "engine", "additive", "preset"}, 1, {"dry-run", "mirror", "sway", "fit-collision"}, {"slot", "attach", "bodygroup", "material-group", "material"})
	if !ok {
		return usage_error(error)
	}
	to, has_to := parsed.flags["to"]
	if len(parsed.positional) == 0 || !has_to {
		return usage_error("retarget export needs a source FILE and --to NEW.vmdl")
	}
	options := usecases.Export_Options {
		graph_preset    = parsed.flags["preset"],
		graph_slots     = parsed.repeated["slot"][:],
		attachments     = parsed.repeated["attach"][:],
		bodygroups      = parsed.repeated["bodygroup"][:],
		material_groups = parsed.repeated["material-group"][:],
		material_overrides = parsed.repeated["material"][:],
	}
	_, options.sway = parsed.flags["sway"]
	_, options.fit_collision = parsed.flags["fit-collision"]
	if clips, has := parsed.flags["clips"]; has {
		options.clips = strings.split(clips, ",", context.temp_allocator)
	}
	trims, trim_error := parse_trims(parsed)
	if trim_error != "" {
		return usage_error(trim_error)
	}
	options.trims = trims
	_, options.dry_run = parsed.flags["dry-run"]
	if variant_error := parse_variants(parsed, &options.variants); variant_error != "" {
		return usage_error(variant_error)
	}
	engine := engine_for(s, parsed)
	result, export_error := usecases.retarget_export(s, parsed.positional[0], to, options, engine)
	if export_error != "" {
		return failure(export_error)
	}
	return report_output(s, result, engine)
}

// toolgun retarget append VMDL --clip FILE[:CLIP] [--as NAME] [--replace NAME]
// [--trim A-B | --cut A-B] [--loop on|off] [--engine DIR] [--dry-run]: adds one clip to a model,
// backing it up first, then reads it back.
retarget_append_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"clip", "as", "replace", "trim", "cut", "loop", "engine", "additive"}, 1, {"dry-run", "no-footsteps", "no-motion-extraction", "mirror"})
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
	switch value, has := parsed.flags["loop"]; {
	case !has || value == "auto":
	case value == "on" || value == "off":
		request.loop = value == "on"
	case:
		return usage_error("--loop takes on or off, or auto for what the contract says or the clip shows")
	}
	_, request.dry_run = parsed.flags["dry-run"]
	_, request.no_motion_extraction = parsed.flags["no-motion-extraction"]
	if variant_error := parse_variants(parsed, &request.variants); variant_error != "" {
		return usage_error(variant_error)
	}
	if _, off := parsed.flags["no-footsteps"]; off {
		contacts := domain.DEFAULT_FOOT_CONTACTS
		contacts.footsteps = false
		request.contacts = contacts
	}
	engine := engine_for(s, parsed)
	result, append_error := usecases.retarget_append(s, parsed.positional[0], request, engine)
	if append_error != "" {
		return failure(append_error)
	}
	return report_output(s, result, engine, images = false)
}

// The files written (or, for a dry run, to be written), the clips, and what
// reading the model back finds; images false skips decoding its textures.
@(private)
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
@(private)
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
	return order_cuts(list[:]), ""
}

// toolgun retarget convert SOURCE... (--target VMDL --to NEW.vmdl | --append
// VMDL) [options]: retargets clips onto an s&box armature and writes them as
// a VMDL, then times each clip and reads the model back. A SOURCE is
// FILE[:CLIP,...], a folder or a glob: every source goes into the one model
// (retarget_batch.odin adds the finish, the split and the report). --mode
// patch (or a target whose limbs differ) rebuilds the motion from the
// target's own clips by patch matching (step 6): --examples FILE[:CLIP],...
// (the target's clips by default), --pair SRC=TGT,..., --unpair TGT,... and
// the --patch-* numbers.
retarget_convert_command :: proc(s: usecases.Services, args: []string) -> int {
	own, reach := take_reach_flags(args)
	parsed, error, ok := parse_arguments(own, {"target", "to", "append", "preset", "target-preset", "passes", "penetration", "reference", "proportion-trick", "natural", "twist", "root-scale", "engine", "mode", "examples", "pair", "unpair", "patch-frames", "patch-stride", "patch-iterations", "patch-weights", "patch-noise", "patch-seed", "patch-velocity", "patch-turn", "patch-reference", "patch-loop", "patch-threads", "additive", "trim", "cut", "split", "speed", "fps", "root-motion", "loop", "loop-blend", "ground", "reduce", "names", "report"}, 1 << 20, {"in-place", "no-names", "dry-run", "no-footsteps", "no-motion-extraction", "mirror", "proportion-trick-source", "reverse", "graph"}, others = reach_flags())
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("retarget convert needs a source FILE[:CLIP,...]")
	}
	request := usecases.Convert_Request {
		target        = parsed.flags["target"],
		to            = parsed.flags["to"],
		append_to     = parsed.flags["append"],
		source_preset = parsed.flags["preset"],
		target_preset = parsed.flags["target-preset"],
		options       = domain.DEFAULT_RETARGET_OPTIONS,
	}
	if (request.to == "") == (request.append_to == "") {
		return usage_error("retarget convert takes --target VMDL --to NEW.vmdl, or --append VMDL")
	}
	if request.to != "" && request.target == "" {
		return usage_error("retarget convert --to needs the --target armature")
	}
	trims, trim_error := parse_trims(parsed)
	if trim_error != "" {
		return usage_error(trim_error)
	}
	sources, source_error := parse_sources(s, parsed, trims)
	if source_error != "" {
		return usage_error(source_error)
	}
	finish, naming, finish_error := parse_finish(parsed)
	if finish_error != "" {
		return usage_error(finish_error)
	}
	request.finish, request.naming = finish, naming
	report := parsed.flags["report"] or_else "text"
	if report != "text" && report != "json" {
		return usage_error("--report takes text or json")
	}
	_, graph := parsed.flags["graph"]
	options := &request.options
	if _, off := parsed.flags["no-footsteps"]; off {
		options.contacts.footsteps = false
	}
	_, request.no_motion_extraction = parsed.flags["no-motion-extraction"]
	if variant_error := parse_variants(parsed, &request.variants); variant_error != "" {
		return usage_error(variant_error)
	}
	_, request.source_proportions = parsed.flags["proportion-trick-source"]
	if value, has := parsed.flags["passes"]; has {
		passes, bad := presenters.names_to_set(value, presenters.RETARGET_PASS_NAMES)
		if bad != "" {
			return usage_error(fmt.tprintf("--passes: no pass named %s (%s)", bad, presenters.set_text(~bit_set[domain.Retarget_Pass]{}, presenters.RETARGET_PASS_NAMES)))
		}
		options.passes, options.mend_own = passes, true
		options.patch = .Patch_Match in passes
	}
	if value, has := parsed.flags["penetration"]; has {
		switch value {
		case "guard":
			options.penetration_method = .Guard
		case "legacy":
			options.penetration_method = .Legacy
		case:
			return usage_error("--penetration takes guard or legacy")
		}
		options.mend_own = true
	}
	if reach_error := apply_reach_flags(reach, options); reach_error != "" {
		return usage_error(reach_error)
	}
	if value, has := parsed.flags["reference"]; has {
		reference, known := presenters.name_to_enum(value, presenters.REFERENCE_NAMES)
		if !known {
			return usage_error("--reference takes auto, t, a or rest")
		}
		options.baseline.reference = reference
	}
	if value, has := parsed.flags["proportion-trick"]; has {
		switch value {
		case "on":
			options.baseline.proportion_trick = true
		case "off":
			options.baseline.proportion_trick = false
		case "source":
			// The Source engine method: the source model's animations
			// referenced, played with the target's proportions.
			options.baseline.proportion_trick = true
			request.source_proportions = true
		case:
			return usage_error("--proportion-trick takes on, off or source")
		}
	}
	if value, has := parsed.flags["natural"]; has {
		natural, bad := presenters.names_to_set(value, presenters.NATURAL_NAMES)
		if bad != "" {
			return usage_error(fmt.tprintf("--natural: %s is not shoulders, neck, head or feet", bad))
		}
		options.baseline.natural = natural
	}
	if value, has := parsed.flags["twist"]; has {
		twist, known := presenters.name_to_enum(value, presenters.TWIST_NAMES)
		if !known {
			return usage_error("--twist takes missing, all or follow")
		}
		options.baseline.twist = twist
	}
	if value, has := parsed.flags["root-scale"]; has {
		scale, parsed_ok := strconv.parse_f32(value)
		if !parsed_ok || scale < 0 {
			return usage_error("--root-scale takes a number, 0 for the ratio of hip heights")
		}
		options.baseline.root_scale = scale
	}
	_, options.baseline.in_place = parsed.flags["in-place"]
	_, no_names := parsed.flags["no-names"]
	options.baseline.carry_by_name = !no_names
	_, request.dry_run = parsed.flags["dry-run"]
	if patch_error := parse_patch(parsed, &request); patch_error != "" {
		return usage_error(patch_error)
	}

	engine := engine_for(s, parsed)
	batch, batch_error := usecases.retarget_convert_batch(s, {sources = sources, convert = request, graph = graph}, engine)
	if report == "json" {
		print_batch(batch, true)
		return batch_error != "" || batch.failed > 0 || batch.graph_error != "" ? EXIT_FAILURE : EXIT_OK
	}
	for item in batch.items {
		print_converted(request, item.source, item.result)
	}
	print_batch(batch, false)
	if batch_error != "" {
		return failure(batch_error)
	}
	// Every clip of every source, read back from the one model.
	code := report_output(s, usecases.retarget_batch_written(batch, context.temp_allocator), engine, images = false)
	if code == EXIT_OK && batch.failed > 0 {
		return failure(fmt.tprintf("%s of %d failed", presenters.plural(batch.failed, "source", "sources"), len(batch.items)))
	}
	if code == EXIT_OK && batch.graph_error != "" {
		return failure(batch.graph_error)
	}
	return code
}

// What retargeting one source did: its rigs and whether they fit, each clip's
// passes, and the setup.
@(private = "file")
print_converted :: proc(request: usecases.Convert_Request, source: string, result: usecases.Convert_Result) {
	fmt.printfln("source   %s (%s)", source, result.source_preset != "" ? result.source_preset : "detected")
	fmt.printfln("target   %s (%s)", request.append_to != "" ? request.append_to : request.target, result.target_preset != "" ? result.target_preset : "detected")
	fmt.print(presenters.compatibility_text(result.compatibility))
	total: f64 = 0
	frames := 0
	for c in result.converted {
		fmt.printfln("retarget %s", presenters.converted_text(c))
		if c.report.copied {
			fmt.println("         the same body: copied as it is (--passes to mend it all the same)")
		}
		fmt.printfln("         %s; passes %s", presenters.baseline_text(c.report.baseline), presenters.set_text(c.report.passes_run, presenters.RETARGET_PASS_NAMES))
		if text := presenters.penetration_text(c.report); text != "" {
			fmt.printfln("         %s", text)
		}
		if .Reach in c.report.passes_run {
			fmt.printfln("         %s", presenters.reach_text(c.report.reach))
		}
		if .Patch_Match in c.report.passes_run {
			fmt.printfln("         %s", presenters.patch_text(c.report.patch_match))
		}
		total += c.seconds
		frames += c.frames
	}
	if len(result.converted) > 1 {
		fmt.printfln("retarget %d clips, %d frames in %.2f ms (%.0f frames/s)", len(result.converted), frames, total * 1000, total > 0 ? f64(frames) / total : 0)
	}
	fmt.printfln("setup    %.2f ms (open, map and profile both rigs)", result.setup_seconds * 1000)
	if request.source_proportions && result.referenced > 0 {
		fmt.printfln("proportions %d sequences referenced through the proportions layer, no clip copied, %d bytes written", result.referenced, result.written_bytes)
	} else {
		fmt.printfln("copied   %d animation files, %d bytes", result.copied, result.written_bytes)
	}
}

// --mode, --examples, --pair, --unpair and the --patch-* numbers of patch
// matching.
@(private = "file")
parse_patch :: proc(parsed: Arguments, request: ^usecases.Convert_Request) -> string {
	options := &request.options
	patch := &options.patch_match
	if value, has := parsed.flags["mode"]; has {
		switch value {
		case "patch":
			options.patch = true
			options.passes += {.Patch_Match}
		case "auto":
		case:
			return "--mode takes auto (patch matching when the limbs differ) or patch"
		}
	}
	if value, has := parsed.flags["examples"]; has {
		request.patch.examples = strings.split(value, ",", context.temp_allocator)
	}
	if value, has := parsed.flags["pair"]; has {
		items := strings.split(value, ",", context.temp_allocator)
		pairs := make([]usecases.Bone_Pair_Name, len(items), context.temp_allocator)
		for item, i in items {
			source, eq, target := strings.partition(item, "=")
			if eq == "" || source == "" || target == "" {
				return fmt.tprintf("--pair takes SOURCE_BONE=TARGET_BONE,...; not %s", item)
			}
			pairs[i] = {source, target}
		}
		request.patch.pairs = pairs
	}
	if value, has := parsed.flags["unpair"]; has {
		request.patch.unpaired = strings.split(value, ",", context.temp_allocator)
	}
	ints := [?]struct {
		flag:  string,
		value: ^int,
		least: int,
	}{{"patch-frames", &patch.patch_frames, 1}, {"patch-stride", &patch.stride, 1}, {"patch-iterations", &patch.iterations, 1}, {"patch-threads", &patch.threads, 0}}
	for f in ints {
		if value, has := parsed.flags[f.flag]; has {
			n, n_ok := strconv.parse_int(value)
			if !n_ok || n < f.least {
				return fmt.tprintf("--%s takes a whole number of at least %d", f.flag, f.least)
			}
			f.value^ = n
		}
	}
	floats := [?]struct {
		flag:  string,
		value: ^f32,
	}{{"patch-noise", &patch.noise_scale}, {"patch-velocity", &patch.velocity_scale}, {"patch-turn", &patch.turn_scale}, {"patch-loop", &patch.loop_tolerance}}
	for f in floats {
		if value, has := parsed.flags[f.flag]; has {
			x, x_ok := strconv.parse_f32(value)
			if !x_ok || x < 0 {
				return fmt.tprintf("--%s takes a number, 0 or more", f.flag)
			}
			f.value^ = x
		}
	}
	if value, has := parsed.flags["patch-weights"]; has {
		mapped, _, unmapped := strings.partition(value, ",")
		m, m_ok := strconv.parse_f32(mapped)
		u, u_ok := strconv.parse_f32(unmapped)
		if !m_ok || !u_ok || m < 0 || u < 0 {
			return "--patch-weights takes MAPPED,UNMAPPED, as 0.85,0.15"
		}
		patch.mapped_weight, patch.unmapped_weight = m, u
	}
	if value, has := parsed.flags["patch-seed"]; has {
		seed, seed_ok := strconv.parse_u64(value)
		if !seed_ok {
			return "--patch-seed takes a whole number"
		}
		patch.seed = seed
	}
	if value, has := parsed.flags["patch-reference"]; has {
		switch value {
		case "mean":
			patch.reference = .Mean
		case "rest":
			patch.reference = .Rest
		case:
			return "--patch-reference takes mean or rest"
		}
	}
	return ""
}
