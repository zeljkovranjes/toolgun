package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun face shapes FILE: the blend shapes, morphs or expressions a head has.
// toolgun face transfer SOURCE TARGET --to NEW.vmdl [--markers FILE]
// [--save-markers FILE] [--source-front AXIS] [--target-front AXIS]
// [--only NAME,...] [--part NAME=KIND,...] [--dry-run] [--timing] [--engine DIR]:
// copies the source's shapes onto the target and writes it as an s&box model.
face_command :: proc(s: usecases.Services, args: []string) -> int {
	if len(args) == 0 {
		return usage_error("face needs a command: shapes or transfer")
	}
	switch args[0] {
	case "shapes":
		return face_shapes_command(s, args[1:])
	case "transfer":
		return face_transfer_command(s, args[1:])
	}
	return usage_error(fmt.tprintf("unknown face command '%s'", args[0]))
}

face_shapes_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"engine"}, 1)
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("face shapes needs a FILE: a head (.fbx, .glb, .vrm, .dmx, .vmdl or citizen)")
	}
	head, open_error := usecases.face_open(s, parsed.positional[0], engine_for(s, parsed), images = false)
	if open_error != "" {
		return failure(open_error)
	}
	names := make([]string, len(head.shapes), context.temp_allocator)
	for sh, i in head.shapes {
		names[i] = sh.name
	}
	convention := domain.face_convention(names, len(head.frames) > 0)
	fmt.printfln("head       %s", head.path)
	fmt.printfln("mesh       %d triangles, %d vertices", head.triangles, head.vertices)
	fmt.printfln("shapes     %d, named as %s", len(head.shapes), domain.FACE_CONVENTION_NAMES[convention])
	if len(head.frames) > 0 {
		fmt.printfln("visemes    %d of its own", len(head.frames))
	}
	fmt.println()
	for n in names {
		fmt.printfln("  %s", n)
	}
	return EXIT_OK
}

face_transfer_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "markers", "save-markers", "obj", "source-front", "target-front", "only", "part", "engine"}, 2, {"dry-run", "timing"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) < 2 {
		return usage_error("face transfer needs a SOURCE head with shapes and a TARGET head")
	}
	to := parsed.flags["to"]
	_, dry_run := parsed.flags["dry-run"]
	if to == "" && parsed.flags["save-markers"] == "" && parsed.flags["obj"] == "" {
		return usage_error("face transfer needs --to NEW.vmdl, --save-markers FILE or --obj DIR")
	}
	_, timing := parsed.flags["timing"]
	options: usecases.Face_Options
	for flag, front in ([2]string{"source-front", "target-front"}) {
		text, has := parsed.flags[flag]
		if !has {
			continue
		}
		value, known := usecases.face_front_by_name(text)
		if !known {
			return usage_error(fmt.tprintf("--%s takes auto, +x, -x, +y, -y, +z or -z", flag))
		}
		if front == 0 {
			options.source_front = value
		} else {
			options.target_front = value
		}
	}
	if file, has := parsed.flags["markers"]; has {
		if e := usecases.face_markers_read(s, file, &options); e != "" {
			return failure(e)
		}
	}
	if text, has := parsed.flags["only"]; has {
		options.only = strings.split(text, ",", context.temp_allocator)
	}
	if text, has := parsed.flags["part"]; has {
		parts := make([dynamic]domain.Face_Part_Override, context.temp_allocator)
		for item in strings.split(text, ",", context.temp_allocator) {
			name, _, kind := strings.partition(item, "=")
			name, kind = strings.trim_space(name), strings.trim_space(kind)
			if name == "" {
				return usage_error("--part needs a nonempty NAME before =KIND")
			}
			found := false
			for words, part in domain.FACE_PART_KEYS {
				if kind == words {
					append(&parts, domain.Face_Part_Override{name = name, part = part})
					found = true
				}
			}
			if !found {
				return usage_error("--part takes NAME=KIND, KIND one of skin, eye-l, eye-r, teeth-upper, teeth-lower, tongue, attached, other")
			}
		}
		options.target_parts = parts[:]
	}
	options.workers = os.get_processor_core_count()
	domain.rig_cpu_count = options.workers
	engine_path := engine_for(s, parsed)
	start := time.tick_now()
	source, source_error := usecases.face_open(s, parsed.positional[0], engine_path)
	if source_error != "" {
		return failure(source_error)
	}
	target, target_error := usecases.face_open_target(s, parsed.positional[1], engine_path)
	if target_error != "" {
		return failure(target_error)
	}
	result, run_error := usecases.face_run(&source, &target, options)
	if run_error != "" {
		return failure(run_error)
	}
	t := result.transfer
	fmt.printfln("source     %s: %d shapes (%s), %d triangles", source.path, len(source.shapes), domain.FACE_CONVENTION_NAMES[result.convention], source.triangles)
	fmt.printfln("target     %s: %d triangles", target.path, target.triangles)
	fmt.printfln("faces      source looks %s, target %s", domain.FACE_FRONT_NAMES[t.source.front], domain.FACE_FRONT_NAMES[t.target.front])
	for head, k in ([2]^domain.Face_Head{&t.source, &t.target}) {
		in_head := 0
		for b in head.in_head {
			in_head += b ? 1 : 0
		}
		fmt.printfln("%s     head %.3f tall, %.3f wide, %d of %d points", k == 0 ? "source" : "target", head.height, head.width, in_head, len(head.points))
	}
	fmt.printfln("markers    source from %s and %s; target from %s and %s", t.source_notes.eyes, t.source_notes.mouth, t.target_notes.eyes, t.target_notes.mouth)
	fmt.printfln("matched    %.0f%% of the target's face (%.0f%% has no source triangle over it)", 100 * (1 - t.unmatched), 100 * t.unmatched)
	fmt.printfln("rims       %d points round the eyes and mouth follow the source's", len(t.rim_pairs))
	fmt.println()
	for line in presenters.face_part_lines(t.target) {
		fmt.printfln("  target %s", line)
	}
	fmt.println()
	fmt.print(presenters.format_table(presenters.face_marker_rows(t), "  "))
	fmt.println()
	fmt.print(presenters.format_table(presenters.face_shape_rows(target, result), "  "))
	if len(result.visemes) > 0 {
		fmt.println()
		fmt.println("Visemes for s&box lipsync:")
		for line in presenters.face_viseme_lines(result) {
			fmt.printfln("  %s", line)
		}
	} else {
		fmt.println()
		fmt.println("No visemes: the source's shapes follow no naming toolgun knows (ARKit, VRM, Oculus visemes, the Citizen's).")
	}
	if folder := parsed.flags["obj"]; folder != "" {
		if e := usecases.face_write_obj(s, folder, result, dry_run, engine_path); e != "" {
			return failure(e)
		}
		fmt.printfln("%s OBJ previews in %s", dry_run ? "Would write" : "Wrote", folder)
	}
	if file := parsed.flags["save-markers"]; file != "" {
		if e := usecases.face_markers_write(s, file, t, dry_run, engine_path); e != "" {
			return failure(e)
		}
		fmt.println()
		fmt.printfln("%s the markers in %s", dry_run ? "Would save" : "Saved", file)
	}
	written: usecases.Face_Written
	if to != "" {
		write_error: string
		written, write_error = usecases.face_write(s, &target, &result, to, engine_path, dry_run)
		fmt.println()
		fmt.println(written.written ? "Wrote:" : "Would write:")
		for f in written.files {
			fmt.printfln("  %s", f.path)
		}
		if write_error != "" {
			return failure(write_error)
		}
	}
	if timing {
		fmt.println()
		fmt.printfln("open %.3f s, fit and pair %.3f s (fit %.3f s), factor %.3f s (%d points), %d shapes solved in %.3f s, write %.3f s, total %.3f s", source.seconds + target.seconds, t.correspond_seconds, t.fit_seconds, t.factor_seconds, t.free_points, len(t.shapes), t.solve_seconds, written.seconds, time.duration_seconds(time.tick_since(start)))
	}
	return EXIT_OK
}
