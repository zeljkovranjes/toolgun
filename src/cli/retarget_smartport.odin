package main

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../usecases"

// toolgun retarget smart-port --source MODEL --target VMDL --mode setup|add
// --to DIR --name NAME [--graph PATH] [--keep LIST] [--role ROLE=BONE,...]
// [--root DIR,...] [--engine DIR] [--timing]: brings a model's animation
// setup to another character as a new model, leaving both as they were.
retarget_smartport_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"source", "target", "mode", "to", "name", "graph", "keep", "role", "root", "engine", "only", "exclude", "proportion-trick"}, 0, {"timing", "dedupe"})
	if !ok {
		return usage_error(error)
	}
	source, has_source := parsed.flags["source"]
	target, has_target := parsed.flags["target"]
	to, has_to := parsed.flags["to"]
	name, has_name := parsed.flags["name"]
	if !has_source || !has_target || !has_to || !has_name {
		return usage_error("retarget smart-port needs --source MODEL, --target VMDL, --to DIR and --name NAME")
	}
	request := usecases.Smartport_Request {
		source = source,
		target = target,
		folder = to,
		name   = name,
		engine = engine_for(s, parsed),
	}
	switch mode := parsed.flags["mode"] or_else "setup"; mode {
	case "setup":
		request.mode = .Setup
	case "add":
		request.mode = .Add
	case:
		return usage_error(fmt.tprintf("--mode is setup or add, not %s", mode))
	}
	// An output folder given as a path in the target's Assets is taken as the
	// asset folder it is.
	if filepath.is_abs(to) {
		assets, _, in_project := usecases.smartport_asset_path(s.files.absolute_path(target, context.temp_allocator))
		_, folder, inside := usecases.smartport_asset_path(strings.concatenate({to, "/x"}))
		if !in_project || !inside || !strings.has_prefix(to, assets) {
			return usage_error("--to is an asset folder (models/ported) or a folder in the target's Assets")
		}
		request.folder = filepath.dir(folder)
	}
	request.graph = parsed.flags["graph"] or_else ""
	only, exclude, choice_error := choice_flags(s, parsed)
	if choice_error != "" {
		return usage_error(choice_error)
	}
	request.choice = {only, exclude}
	_, request.dedupe = parsed.flags["dedupe"]
	switch trick := parsed.flags["proportion-trick"] or_else "auto"; trick {
	case "auto":
		request.proportions = .Auto
	case "off":
		request.proportions = .Off
	case:
		return usage_error(fmt.tprintf("--proportion-trick is auto or off, not %s", trick))
	}
	if keep, has := parsed.flags["keep"]; has {
		request.keep = strings.split(keep, ",")
	}
	if roots, has := parsed.flags["root"]; has {
		request.roots = strings.split(roots, ",")
	}
	if roles, has := parsed.flags["role"]; has {
		request.roles = make(map[domain.Role]string)
		for pair in strings.split(roles, ",", context.temp_allocator) {
			eq := strings.index_byte(pair, '=')
			if eq < 0 {
				return usage_error(fmt.tprintf("--role takes ROLE=BONE pairs, not %s", pair))
			}
			role, known := domain.role_from_name(strings.to_lower(strings.trim_space(pair[:eq])))
			if !known {
				return usage_error(fmt.tprintf("unknown role %s; roles are named as in presets (hips, hand_l, ...)", pair[:eq]))
			}
			request.roles[role] = strings.trim_space(pair[eq + 1:])
		}
	}
	result, port_error := usecases.smartport_port(s, request)
	if port_error != "" {
		return failure(port_error)
	}
	fmt.printfln("Created %s", result.model_file)
	fmt.printfln("  model:        %s", result.model_path)
	if result.graph_path != "" {
		fmt.printfln("  graph:        %s", result.graph_path)
	}
	if result.graph2_path != "" {
		fmt.printfln("  AnimGraph2:   %s", result.graph2_path)
	}
	switch {
	case result.retargeted:
		fmt.printfln("  clips:        retargeted, motion scaled by %.3f", result.motion_scale)
	case result.referenced > 0:
		fmt.printfln("  clips:        %d referenced, played through the proportions layer %s (none copied)", result.referenced, result.proportions)
	case:
		fmt.printfln("  clips:        copied (the skeletons match)")
	}
	fmt.printfln("  sequences:    %d", len(result.sequences))
	fmt.printfln("  files:        %d", len(result.files))
	if request.mode == .Add {
		fmt.printfln("  added clips:  %d, selected with the graph parameter %s (0 plays the target's own)", len(result.clips), result.parameter)
	}
	renamed := 0
	for p in result.bone_map {
		if p.source != p.target {
			renamed += 1
		}
	}
	fmt.printfln("  bones:        %d of the source's, %d of them onto target bones of another name", len(result.bone_map), renamed)
	for w in result.warnings {
		fmt.printfln("warning: %s", w)
	}
	for d in result.duplicates {
		fmt.printfln("warning: %s is a %s of %s", d.clip, domain.DUP_KIND_TEXT[d.kind], d.of)
	}
	if len(result.duplicates) > 0 && !request.dedupe && request.mode == .Add {
		fmt.printfln("  (--dedupe keeps one of each)")
	}
	if len(result.left_out) > 0 {
		fmt.printfln("  left out:     %d clips (%s)", len(result.left_out), strings.join(result.left_out, ", ", context.temp_allocator))
	}
	if _, timing := parsed.flags["timing"]; timing {
		for t in result.timings {
			fmt.printfln("timing %-36s %.2f s", t.stage, t.seconds)
		}
	}
	return EXIT_OK
}
