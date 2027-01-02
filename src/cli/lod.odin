package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun lod MODEL [--to NEW.vmdl] [--levels R,...] [--thresholds T,...]
// [--max-error PERCENT] [--pixel-error PX] [--no-lods] [--collision MODE]
// [--within CM] [--hulls N] [--hull-vertices N] [--resolution VOXELS]
// [--surface NAME] [--keep WORD,...] [--replace-ragdoll] [--no-backup] [--dry-run] [--json] [--timing]
// [--engine DIR]: makes levels of detail and collision for a model and writes
// them into its VMDL (backed up first) or a new one.
lod_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "levels", "thresholds", "max-error", "pixel-error", "collision", "hulls", "hull-vertices", "resolution", "surface", "within", "keep", "engine"}, 1, {"no-lods", "replace-ragdoll", "no-backup", "dry-run", "json", "timing"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("lod needs a MODEL: a .vmdl, .fbx, .glb, .gltf, .obj or .dmx")
	}
	numbers :: proc(text, flag: string, low, high: f32) -> (values: []f32, error: string) {
		out := make([dynamic]f32, context.temp_allocator)
		for word in strings.split(text, ",", context.temp_allocator) {
			v, number_ok := strconv.parse_f32(strings.trim_space(word))
			if !number_ok || !(v >= low && v <= high) {
				return nil, fmt.tprintf("--%s takes numbers from %g to %g, separated by commas", flag, low, high)
			}
			append(&out, v)
		}
		return out[:], ""
	}
	number :: proc(parsed: Arguments, flag: string, low, high: f32) -> (value: f32, error: string) {
		text, has := parsed.flags[flag]
		if !has {
			return 0, ""
		}
		v, number_ok := strconv.parse_f32(text)
		if !number_ok || !(v >= low && v <= high) {
			return 0, fmt.tprintf("--%s takes a number from %g to %g", flag, low, high)
		}
		return v, ""
	}
	options: usecases.Lod_Options
	flag_error: string
	_, options.no_lods = parsed.flags["no-lods"]
	if text, has := parsed.flags["levels"]; has {
		ratios, e := numbers(text, "levels", 0.001, 1)
		if e != "" {
			return usage_error(e)
		}
		if len(ratios) > 7 {
			return usage_error("--levels takes at most 7 levels (ModelDoc has 8 with the model itself)")
		}
		for i in 1 ..< len(ratios) {
			if ratios[i] >= ratios[i - 1] {
				return usage_error("--levels must go down: each level keeps fewer triangles than the one before")
			}
		}
		levels := make([]usecases.Lod_Level_Choice, len(ratios), context.temp_allocator)
		for r, i in ratios {
			levels[i].ratio = r
		}
		options.levels = levels
	}
	if text, has := parsed.flags["thresholds"]; has {
		thresholds, e := numbers(text, "thresholds", 0, 100000)
		if e != "" {
			return usage_error(e)
		}
		if len(options.levels) == 0 {
			defaults := usecases.LOD_DEFAULT_LEVELS
			options.levels = slice.clone(defaults[:], context.temp_allocator)
		}
		if len(thresholds) != len(options.levels) {
			return usage_error(fmt.tprintf("--thresholds needs one number per level (%d)", len(options.levels)))
		}
		last: f32
		for t, i in thresholds {
			if t != 0 {
				if t <= last {
					return usage_error("--thresholds must increase: each level switches in after the previous one")
				}
				last = t
			}
			options.levels[i].threshold = t
		}
	}
	max_error: f32
	if max_error, flag_error = number(parsed, "max-error", 0, 100); flag_error != "" {
		return usage_error(flag_error)
	}
	options.max_error = max_error / 100
	if _, given := parsed.flags["max-error"]; !given {
		options.max_error = usecases.LOD_MAX_ERROR
	}
	if options.pixel_error, flag_error = number(parsed, "pixel-error", 0.01, 1000); flag_error != "" {
		return usage_error(flag_error)
	}
	collision := domain.COLLISION_DEFAULTS
	mode_given := false
	if text, has := parsed.flags["collision"]; has {
		found := false
		for name, mode in domain.COLLISION_MODE_NAMES {
			if text == name {
				collision, found = domain.collision_defaults(mode), true
			}
		}
		if !found {
			return usage_error(fmt.tprintf("unknown collision '%s': choose hulls, follow, hull, box, sphere, capsule or none", text))
		}
		mode_given = true
	}
	hulls, vertices, resolution, within: f32
	if within, flag_error = number(parsed, "within", 0.01, 1000); flag_error != "" {
		return usage_error(flag_error)
	}
	options.within = f64(within) / 100
	options.keep = collide_keep(parsed)
	if (within > 0 || len(options.keep) > 0) && collision.mode != .Follow {
		return usage_error("--within and --keep go with --collision follow")
	}
	if hulls, flag_error = number(parsed, "hulls", 1, 256); flag_error != "" {
		return usage_error(flag_error)
	}
	if vertices, flag_error = number(parsed, "hull-vertices", 4, 255); flag_error != "" {
		return usage_error(flag_error)
	}
	if resolution, flag_error = number(parsed, "resolution", 10000, 64_000_000); flag_error != "" {
		return usage_error(flag_error)
	}
	if hulls != f32(int(hulls)) || vertices != f32(int(vertices)) || resolution != f32(int(resolution)) {
		return usage_error("--hulls, --hull-vertices and --resolution take whole numbers")
	}
	if hulls > 0 {
		collision.max_hulls = int(hulls)
	}
	if vertices > 0 {
		collision.max_vertices = int(vertices)
	}
	if resolution > 0 {
		collision.resolution = int(resolution)
	}
	collision.surface = parsed.flags["surface"]
	if collision.surface != "" && !slice.contains(domain.COLLISION_SURFACES[:], collision.surface) {
		return usage_error(fmt.tprintf("unknown surface '%s': choose %s", collision.surface, strings.join(domain.COLLISION_SURFACES[:], ", ", context.temp_allocator)))
	}
	if missing := needs_to(s, parsed); missing != "" {
		return failure(missing)
	}
	request: usecases.Lod_Write_Request
	request.to = parsed.flags["to"]
	_, request.dry_run = parsed.flags["dry-run"]
	_, request.no_backup = parsed.flags["no-backup"]
	_, request.replace_bodies = parsed.flags["replace-ragdoll"]
	_, as_json := parsed.flags["json"]
	_, timing := parsed.flags["timing"]
	engine_path := engine_for(s, parsed)

	domain.rig_cpu_count = os.get_processor_core_count()
	start := time.tick_now()
	session, open_error := usecases.lod_open(s, parsed.positional[0], engine_path)
	if open_error != "" {
		return failure(open_error)
	}
	if !mode_given {
		collision.mode = usecases.lod_default_collision(session)
	}
	problem := usecases.lod_collision_problem(session)
	if collision.mode != .None && problem != "" && !request.replace_bodies {
		return failure(fmt.tprintf("%s. --replace-ragdoll writes it all the same", problem))
	}
	options.collision = collision
	if collision.mode == .Follow {
		if read_error := usecases.lod_read_collision(s, &session); read_error != "" {
			return failure(read_error)
		}
		if keep_problem := usecases.lod_keep_problem(session, options.keep); keep_problem != "" {
			return failure(keep_problem)
		}
	}
	kept := ""
	switch {
	case mode_given || collision.mode != .None:
	case problem != "":
		kept = problem
	case session.bodies.shapes > 0:
		kept = fmt.tprintf("%s keeps its own collision (%s): --collision hulls replaces it", filepath.base(session.source.path), presenters.plural(session.bodies.shapes, "shape", "shapes"))
	}
	if options.no_lods && collision.mode == .None {
		return kept != "" ? failure(kept) : usage_error("--no-lods with no collision leaves nothing to make")
	}
	result := usecases.lod_build(session, options)
	written, write_error := usecases.lod_write(s, session, result, request, engine_path)
	total := time.duration_seconds(time.tick_since(start))

	if as_json {
		fmt.println(presenters.lod_json(session, result, written, total))
	} else {
		fmt.printfln("model      %s", session.source.path)
		fmt.printfln("mesh       %d triangles, %d vertices, %s%s", session.triangles, session.vertices, presenters.lod_length_text(session.size, session.unit_meters), session.skinned ? ", skinned" : "")
		if len(result.levels) > 0 {
			fmt.println()
			fmt.print(presenters.format_table(presenters.lod_level_rows(session, result), "  "))
		}
		if len(result.shapes) > 0 {
			fmt.println()
			fmt.print(presenters.format_table(presenters.lod_shape_rows(session, result), "  "))
		} else if collision.mode == .None {
			fmt.println()
			fmt.println(kept != "" ? fmt.tprintf("No collision written: %s.", kept) : "No collision written.")
		}
		if text := presenters.collide_fit_text(session, result); text != "" {
			fmt.println()
			fmt.print(text)
		}
		for n in session.notes {
			fmt.printfln("note: %s", n)
		}
		for n in result.notes {
			fmt.printfln("note: %s", n)
		}
		for n in written.notes {
			fmt.printfln("note: %s", n)
		}
		if len(written.files) > 0 {
			fmt.println()
			fmt.println(written.written ? "Wrote:" : "Would write:")
			for f in written.files {
				fmt.printfln("  %s", f.path)
			}
			if replaced := presenters.lod_replaced_text(written); replaced != "" {
				fmt.println(replaced)
			}
		}
		if timing {
			fmt.println()
			fmt.printfln("open %.3f s, levels %.3f s and collision %.3f s side by side, write %.3f s, total %.3f s", session.open_seconds, result.lod_seconds, result.collision_seconds, written.seconds, total)
		}
	}
	if write_error != "" {
		return failure(write_error)
	}
	return EXIT_OK
}
