package main

import "core:encoding/json"
import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

import "../domain"
import "../jsondoc"
import "../presenters"
import "../usecases"

// toolgun arm inspect|map|convert|api|mano: the Arm Retargeter, which moves
// first-person hand and arm animation onto other FPS arms and bakes what its
// library did at game time into stock assets.
arm_command :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		return usage_error("arm needs a command: inspect, map, convert, api or mano")
	}
	switch args[0] {
	case "inspect":
		return arm_inspect_command(s, args[1:])
	case "map":
		return arm_map_command(s, args[1:])
	case "convert":
		return arm_convert_command(s, args[1:])
	case "api":
		return arm_api_command(s, args[1:])
	case "mano":
		return arm_mano_command(s, args[1:])
	}
	return usage_error(fmt.tprintf("unknown arm command '%s'", args[0]))
}

// A --project folder or .sbproj as the project folder.
@(private = "file")
project_folder :: proc(s: usecases.Services, parsed: Arguments) -> string {
	p, has := parsed.flags["project"]
	if !has {
		return ""
	}
	p = s.files.absolute_path(p, context.temp_allocator)
	if strings.has_suffix(strings.to_lower(p, context.temp_allocator), ".sbproj") {
		return filepath.dir(p)
	}
	return p
}

// human and citizen name the install's FPS arms.
@(private = "file")
target_file :: proc(s: usecases.Services, name, engine: string) -> (string, string) {
	human, citizen := usecases.arm_stock_targets(s, engine, context.temp_allocator)
	switch strings.to_lower(name, context.temp_allocator) {
	case "human":
		if human == "" {
			return "", "the s&box install has no Human FPS arms (weapons/shared/first_person/v_first_person_arms_human.vmdl)"
		}
		return human, ""
	case "citizen":
		if citizen == "" {
			return "", "the s&box install has no Citizen FPS arms (weapons/shared/first_person/v_first_person_arms_citizen.fbx)"
		}
		return citizen, ""
	}
	return name, ""
}

@(private = "file")
print_json :: proc(value: jsondoc.Value) {
	fmt.println(jsondoc.to_string(value, context.temp_allocator))
}

@(private = "file")
print_rig :: proc(rig: domain.Arm_Skeleton, mapping: domain.Hand_Mapping) {
	fmt.printfln("bones    %d", len(rig.bones))
	fmt.printfln("mapping  %s", presenters.arm_review_text(mapping))
	fmt.print(presenters.format_table(presenters.arm_mapping_rows(rig, mapping, context.temp_allocator), "  "))
	for issue in mapping.issues {
		fmt.printfln("issue: %s (%s)", issue.message, issue.code)
	}
	for c in mapping.candidates {
		if !c.selected {
			bones := make([dynamic]string, context.temp_allocator)
			for b in c.bones {
				append(&bones, rig.bones[b].name)
			}
			fmt.printfln("review: %s %s: %s (%.2f) %s", presenters.arm_side_text(c.side), c.role, strings.join(bones[:], ", ", context.temp_allocator), c.confidence, c.reason)
		}
	}
}

// toolgun arm inspect FILE [--target] [--graph PATH] [--fps N] [--project DIR]
// [--engine DIR] [--json]: a source's clips, rig and graph system, or with
// --target a target's rig as its import compiles it.
arm_inspect_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"graph", "project", "engine", "fps"}, 1, {"target", "json"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("arm inspect needs a FILE")
	}
	engine := engine_for(s, parsed)
	project := project_folder(s, parsed)
	_, json_out := parsed.flags["json"]
	if _, target := parsed.flags["target"]; target {
		file, file_error := target_file(s, parsed.positional[0], engine)
		if file_error != "" {
			return failure(file_error)
		}
		t, e := usecases.arm_open_target(s, file, engine, project)
		if e != "" {
			return failure(e)
		}
		if json_out {
			print_json(presenters.arm_target_json(t))
			return EXIT_OK
		}
		fmt.println(t.path)
		fmt.printfln("graph    %s", usecases.arm_graph_text(t.graph))
		print_rig(t.rig, t.mapping)
		for n in t.notes {
			fmt.printfln("note: %s", n)
		}
		return EXIT_OK
	}
	source, e := usecases.arm_open_source(s, parsed.positional[0], engine, parsed.flags["graph"] or_else "", project)
	if e != "" {
		return failure(e)
	}
	if json_out {
		print_json(presenters.arm_source_json(source))
		return EXIT_OK
	}
	fmt.println(source.path)
	if source.is_model {
		fmt.printfln("graph    %s%s", usecases.arm_graph_text(source.graph), source.graph_file != "" ? fmt.tprintf(" (%s)", source.graph_file) : "")
	}
	print_rig(source.rig, source.mapping)
	fmt.printfln("clips    %d", len(source.clips))
	for c in source.clips {
		fmt.printfln("  %s  %d frames at %v fps%s", c.name, c.frames, c.fps, c.looping ? ", looping" : "")
	}
	for n in source.notes {
		fmt.printfln("note: %s", n)
	}
	return EXIT_OK
}

// Palm frames given as SIDE=FX,FY,FZ:DX,DY,DZ (forward and dorsal, model space).
@(private = "file")
parse_palms :: proc(value: string) -> (palms: domain.Palm_Frames, error: string) {
	if value == "" {
		return
	}
	for item in strings.split(value, ";", context.temp_allocator) {
		side_text, _, rest := strings.partition(item, "=")
		side: domain.Hand_Side
		switch strings.to_lower(strings.trim_space(side_text), context.temp_allocator) {
		case "left", "l":
			side = .Left
		case "right", "r":
			side = .Right
		case:
			return {}, fmt.tprintf("--palm takes LEFT=... or RIGHT=..., not %s", side_text)
		}
		forward_text, _, dorsal_text := strings.partition(rest, ":")
		vec :: proc(text: string) -> (v: [3]f32, ok: bool) {
			parts := strings.split(text, ",", context.temp_allocator)
			if len(parts) != 3 {
				return
			}
			for p, i in parts {
				v[i] = strconv.parse_f32(strings.trim_space(p)) or_return
			}
			return v, true
		}
		forward, ok_f := vec(forward_text)
		dorsal, ok_d := vec(dorsal_text)
		if !ok_f || !ok_d {
			return {}, "Palm directions must be finite numbers."
		}
		frame, ok := domain.arm_palm_frame(forward, dorsal)
		if !ok {
			return {}, "Palm forward and dorsal directions must be nonzero and not parallel."
		}
		palms[side] = frame
	}
	return
}

// A mapping file: the API's array of hands named by bones (what inspect
// --json gives as rig.mapping).
@(private = "file")
read_mapping_file :: proc(s: usecases.Services, path: string) -> (hands: []usecases.Arm_Named_Hand, error: string) {
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return nil, fmt.tprintf("cannot read %s", path)
	}
	request := fmt.tprintf(`{{"operation":"inspectTarget","path":"x","targetMapping":%s}}`, string(data))
	parsed, e := usecases.arm_api_parse(request, "", "")
	if e != "" {
		return nil, e
	}
	return parsed.convert.target_mapping, ""
}

// toolgun arm map FILE [--target] [--mapping FILE.json] [--palm SIDE=F:D]
// [--save] [--graph PATH] [--project DIR] [--engine DIR] [--json]: a rig's
// hands as detected (or its saved preset), corrected from a mapping file and
// palm directions, and with --save kept for every rig of this signature.
arm_map_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"mapping", "palm", "graph", "project", "engine"}, 1, {"target", "save", "json"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("arm map needs a FILE")
	}
	engine := engine_for(s, parsed)
	project := project_folder(s, parsed)
	rig: domain.Arm_Skeleton
	mapping: domain.Hand_Mapping
	palms: domain.Palm_Frames
	if _, target := parsed.flags["target"]; target {
		file, file_error := target_file(s, parsed.positional[0], engine)
		if file_error != "" {
			return failure(file_error)
		}
		t, e := usecases.arm_open_target(s, file, engine, project)
		if e != "" {
			return failure(e)
		}
		rig, mapping, palms = t.rig, t.mapping, t.palms
	} else {
		source, e := usecases.arm_open_source(s, parsed.positional[0], engine, parsed.flags["graph"] or_else "", project)
		if e != "" {
			return failure(e)
		}
		rig, mapping, palms = source.rig, source.mapping, source.palms
	}
	if file, has := parsed.flags["mapping"]; has {
		hands, e := read_mapping_file(s, file)
		if e != "" {
			return failure(e)
		}
		m, map_error := usecases.arm_mapping_from_names(rig, hands)
		if map_error != "" {
			return failure(map_error)
		}
		mapping = m
	}
	if palm, has := parsed.flags["palm"]; has {
		given, e := parse_palms(palm)
		if e != "" {
			return usage_error(e)
		}
		for side in domain.Hand_Side {
			if q, set := given[side].?; set {
				palms[side] = q
			}
		}
	}
	if _, json_out := parsed.flags["json"]; json_out {
		print_json(presenters.arm_rig_json(rig, mapping))
	} else {
		print_rig(rig, mapping)
	}
	if _, save := parsed.flags["save"]; save {
		path, e := usecases.arm_preset_save(s, rig, mapping, palms)
		if e != "" {
			return failure(e)
		}
		fmt.eprintfln("toolgun: saved the mapping for this rig in %s", path)
	}
	return mapping.needs_review ? EXIT_FAILURE : EXIT_OK
}

// toolgun arm convert SOURCE[:CLIP,...]... --target FILE|human|citizen
// --project DIR [--to MODEL.vmdl] [--fps N] [--graph PATH] [--graph-system
// auto|ag1|ag2] [--no-graph] [--no-backup] [--weapon-compatible]
// [--no-source-tracks] [--no-ik] [--no-travel] [--no-travel-scale]
// [--no-grip] [--offset X,Y,Z] [--dry-run] [--json] [--engine DIR]
arm_convert_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"target", "project", "to", "fps", "graph", "graph-system", "offset", "engine"}, 64, {"no-graph", "no-backup", "weapon-compatible", "no-source-tracks", "no-ik", "no-travel", "no-travel-scale", "no-grip", "dry-run", "json"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("arm convert needs a SOURCE")
	}
	engine := engine_for(s, parsed)
	request := usecases.arm_default_request()
	request.engine_path = engine
	target_name, has_target := parsed.flags["target"]
	if !has_target {
		return usage_error("arm convert needs --target FILE (or human, citizen)")
	}
	file, file_error := target_file(s, target_name, engine)
	if file_error != "" {
		return failure(file_error)
	}
	request.target = file
	if project := project_folder(s, parsed); project != "" {
		request.assets = strings.concatenate({project, "/Assets"})
	}
	request.output_model = parsed.flags["to"] or_else usecases.ARM_DEFAULT_OUTPUT
	if fps, has := parsed.flags["fps"]; has {
		value, parsed_ok := strconv.parse_f32(fps)
		if !parsed_ok {
			return usage_error("--fps takes a number from 1 to 240")
		}
		request.fps = value
	}
	switch g := parsed.flags["graph-system"] or_else "auto"; g {
	case "auto":
	case "ag1", "animgraph1":
		request.graph_system = .Anim_Graph_1
	case "ag2", "animgraph2":
		request.graph_system = .Anim_Graph_2
	case:
		return usage_error(fmt.tprintf("--graph-system is auto, ag1 or ag2, not %s", g))
	}
	_, request.dry_run = parsed.flags["dry-run"]
	_, no_graph := parsed.flags["no-graph"]
	_, no_backup := parsed.flags["no-backup"]
	_, no_tracks := parsed.flags["no-source-tracks"]
	_, request.weapon_compatible = parsed.flags["weapon-compatible"]
	request.auto_configure_anim_graph = !no_graph
	request.backup = !no_backup
	request.preserve_source_tracks = !no_tracks
	_, no_ik := parsed.flags["no-ik"]
	_, no_travel := parsed.flags["no-travel"]
	_, no_scale := parsed.flags["no-travel-scale"]
	_, no_grip := parsed.flags["no-grip"]
	request.motion.solve_arm_ik = !no_ik
	request.motion.transfer_wrist_position = !no_travel
	request.motion.scale_wrist_travel = !no_scale
	request.motion.preserve_weapon_grip = !no_grip
	if offset, has := parsed.flags["offset"]; has {
		parts := strings.split(offset, ",", context.temp_allocator)
		v: [3]f32
		good := len(parts) == 3
		for p, i in parts {
			if i < 3 {
				n, parsed_ok := strconv.parse_f32(strings.trim_space(p))
				v[i] = n
				good &&= parsed_ok
			}
		}
		if !good {
			return usage_error("--offset takes X,Y,Z in centimetres")
		}
		request.motion.weapon_space_offset = v
	}
	sources := make([]usecases.Arm_Source_Request, len(parsed.positional))
	for p, i in parsed.positional {
		path, clips := split_clip(p)
		sources[i] = {path = path, graph = parsed.flags["graph"] or_else ""}
		if clips != "" {
			sources[i].clips = strings.split(clips, ",")
		}
	}
	request.sources = sources
	started := time.tick_now()
	result, fail := usecases.arm_convert(s, request)
	if fail.code != "" {
		if _, json_out := parsed.flags["json"]; json_out {
			print_json(presenters.arm_failure_json(fail))
			return EXIT_FAILURE
		}
		if fail.code == "mapping_required" {
			fmt.eprintfln("toolgun: %s; correct it with toolgun arm map %s --mapping FILE.json --save", fail.message, fail.input)
			print_rig(fail.rig, fail.mapping)
			return EXIT_FAILURE
		}
		return failure(fail.message)
	}
	if _, json_out := parsed.flags["json"]; json_out {
		print_json(presenters.arm_convert_json(result))
		return EXIT_OK
	}
	if result.dry_run {
		fmt.printfln("Dry run: %d clips baked onto %s", len(result.clips), result.target_model)
	} else {
		fmt.printfln("Done: %d clip(s) → %s", len(result.clips), result.output_model)
	}
	for c in result.clips {
		fmt.printfln("  %s · %s  %d frames at %v fps%s", filepath.base(c.source), c.name, c.frames, c.fps, c.sequence != "" ? fmt.tprintf(" → %s", c.sequence) : "")
	}
	for c in result.changes {
		fmt.printfln("change: %s", c)
	}
	if result.backup != "" {
		fmt.printfln("backup: %s", result.backup)
	}
	for b in result.bundles {
		fmt.printfln("weapon: %s", b.prefab)
		fmt.printfln("  owner %s, graph %s (%s), %d clips baked", b.model, b.graph, b.graph2 ? "AnimGraph2" : "AnimGraph1", b.sequences)
		for w in b.warnings {
			fmt.printfln("  warning: %s", w)
		}
		for n in b.notes {
			fmt.printfln("  note: %s", n)
		}
	}
	notes := make(map[string]bool, 16, context.temp_allocator)
	for c in result.clips {
		for n in c.notes {
			if !(n in notes) {
				notes[n] = true
				fmt.printfln("note: %s", n)
			}
		}
	}
	for n in result.import_notes {
		fmt.printfln("note: %s", n)
	}
	fmt.eprintfln("toolgun: %d files written in %v", len(result.files), time.tick_since(started))
	return EXIT_OK
}

// toolgun arm api describe | submit REQUEST.json [--project DIR] [--engine DIR]:
// the library's version-1 JSON API. submit runs the request now and prints
// the job as GetJob reports it, succeeded or failed.
arm_api_command :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		return usage_error("arm api needs describe or submit")
	}
	switch args[0] {
	case "describe":
		fmt.println(presenters.arm_describe_json())
		return EXIT_OK
	case "submit":
		parsed, error, ok := parse_arguments(args[1:], {"project", "engine"}, 1)
		if !ok {
			return usage_error(error)
		}
		if len(parsed.positional) == 0 {
			return usage_error("arm api submit needs REQUEST.json (- for standard input is not read)")
		}
		data, read := s.files.read_file(parsed.positional[0], context.temp_allocator)
		if !read {
			return failure(fmt.tprintf("cannot read %s", parsed.positional[0]))
		}
		request, parse_error := usecases.arm_api_parse(string(data), project_folder(s, parsed), engine_for(s, parsed))
		if parse_error != "" {
			fmt.println(presenters.arm_error_json("invalid_request", parse_error))
			return EXIT_FAILURE
		}
		created := time.now()
		outcome := usecases.arm_api_run(s, request)
		status := outcome.failed ? "failed" : "succeeded"
		if outcome.failed && outcome.failure.code == "cancelled" {
			status = "cancelled"
		}
		id := usecases.arm_guid(fmt.tprintf("%v|%s", created, parsed.positional[0]), context.temp_allocator)
		stamp := fmt.tprintf("%v", created)
		print_json(presenters.arm_job_json(id, status, outcome.failed ? "failed" : "complete", stamp, &outcome, false))
		return outcome.failed ? EXIT_FAILURE : EXIT_OK
	}
	return usage_error(fmt.tprintf("unknown arm api command '%s'", args[0]))
}

// toolgun arm mano REQUEST.json: ManoRetargetApi.Retarget. The request:
// {left, restJoints[48], restTips[15], rotations[64], targetBones,
// targetParents, targetRestLocals} as the library takes them, or "target": a
// model or FBX whose rig gives the bones.
arm_mano_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, 1)
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("arm mano needs REQUEST.json")
	}
	data, read := s.files.read_file(parsed.positional[0], context.temp_allocator)
	if !read {
		return failure(fmt.tprintf("cannot read %s", parsed.positional[0]))
	}
	value, err := json.parse(data, .JSON, true, context.temp_allocator)
	if err != nil {
		return failure("the request is not JSON")
	}
	o, _ := value.(json.Object)
	floats :: proc(v: json.Value) -> []f32 {
		a, _ := v.(json.Array)
		out := make([]f32, len(a), context.temp_allocator)
		for x, i in a {
			#partial switch n in x {
			case json.Float:
				out[i] = f32(n)
			case json.Integer:
				out[i] = f32(n)
			}
		}
		return out
	}
	strs :: proc(v: json.Value) -> []string {
		a, _ := v.(json.Array)
		out := make([]string, len(a), context.temp_allocator)
		for x, i in a {
			out[i], _ = x.(json.String)
		}
		return out
	}
	left, _ := o["left"].(json.Boolean)
	bones, parents, rests := strs(o["targetBones"]), strs(o["targetParents"]), floats(o["targetRestLocals"])
	if path, has := o["target"].(json.String); has {
		t, e := usecases.arm_open_target(s, path, engine_for(s, parsed))
		if e != "" {
			return failure(e)
		}
		bones = make([]string, len(t.rig.bones), context.temp_allocator)
		parents = make([]string, len(t.rig.bones), context.temp_allocator)
		rests = make([]f32, len(t.rig.bones) * 7, context.temp_allocator)
		for b, i in t.rig.bones {
			bones[i] = b.name
			parents[i] = b.parent >= 0 ? t.rig.bones[b.parent].name : ""
			copy(rests[i * 7:], []f32{b.rest.pos.x, b.rest.pos.y, b.rest.pos.z, b.rest.rot.x, b.rest.rot.y, b.rest.rot.z, b.rest.rot.w})
		}
	}
	locals, e := usecases.arm_mano_retarget(left, floats(o["restJoints"]), floats(o["restTips"]), floats(o["rotations"]), bones, parents, rests)
	if e != "" {
		return failure(e)
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"bones":[`)
	for name, i in bones {
		fmt.sbprintf(&b, "%s%q", i > 0 ? "," : "", name)
	}
	strings.write_string(&b, `],"locals":[`)
	for v, i in locals {
		fmt.sbprintf(&b, "%s%v", i > 0 ? "," : "", v)
	}
	strings.write_string(&b, "]}")
	fmt.println(strings.to_string(b))
	return EXIT_OK
}
