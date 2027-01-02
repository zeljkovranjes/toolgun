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

// toolgun collide check MODEL.vmdl|FOLDER|PROJECT [--within CM] [--json]
// [--engine DIR]: how far collision is off what is drawn; 1 when a model is
// over the limit, 3 when it could not look.
collide_check_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"within", "engine"}, 1, {"json"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("collide check needs a .vmdl, a folder or a project")
	}
	within, within_error := collide_within(parsed)
	if within_error != "" {
		return usage_error(within_error)
	}
	domain.rig_cpu_count = os.get_processor_core_count()
	report, check_error := usecases.collide_check(s, parsed.positional[0], within, engine_for(s, parsed))
	if check_error != "" {
		return could_not_run(check_error)
	}
	if _, as_json := parsed.flags["json"]; as_json {
		fmt.println(presenters.collide_json(report))
	} else {
		root := s.files.absolute_path(parsed.positional[0], context.temp_allocator)
		if s.files.kind(root) == .File {
			root = filepath.dir(root)
		}
		fmt.print(presenters.format_table(presenters.collide_rows(report, root)))
		fmt.println()
		fmt.println(presenters.collide_summary(report))
		if report.over > 0 {
			fmt.println("toolgun collide fit MODEL makes hulls that follow the mesh.")
		}
	}
	return report.over > 0 ? EXIT_FAILURE : EXIT_OK
}

// toolgun collide fit MODEL [--to NEW.vmdl] [--within CM] [--max-hulls N]
// [--keep WORD,...] [--force] [--surface NAME] [--no-backup] [--dry-run]
// [--json] [--engine DIR]: hulls that follow the mesh in place of a model's
// collision, unless that is within the limit already and nothing else is asked for.
// It is the LOD tool's collision, without levels.
collide_fit_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "within", "max-hulls", "keep", "surface", "engine"}, 1, {"force", "no-backup", "dry-run", "json"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("collide fit needs a MODEL: a .vmdl, .fbx, .glb, .gltf, .obj or .dmx")
	}
	options := usecases.Lod_Options {
		no_lods   = true,
		collision = domain.collision_defaults(.Follow),
		keep      = collide_keep(parsed),
	}
	if options.within, error = collide_within(parsed); error != "" {
		return usage_error(error)
	}
	if text, has := parsed.flags["max-hulls"]; has {
		n, number_ok := strconv.parse_int(text)
		if !number_ok || n < 1 || n > 4096 {
			return usage_error("--max-hulls takes a whole number from 1 to 4096")
		}
		options.collision.max_hulls = n
	}
	options.collision.surface = parsed.flags["surface"]
	if options.collision.surface != "" && !slice.contains(domain.COLLISION_SURFACES[:], options.collision.surface) {
		return usage_error(fmt.tprintf("unknown surface '%s': choose %s", options.collision.surface, strings.join(domain.COLLISION_SURFACES[:], ", ", context.temp_allocator)))
	}
	if missing := needs_to(s, parsed); missing != "" {
		return failure(missing)
	}
	request: usecases.Lod_Write_Request
	request.to = parsed.flags["to"]
	_, request.dry_run = parsed.flags["dry-run"]
	_, request.no_backup = parsed.flags["no-backup"]
	_, as_json := parsed.flags["json"]
	engine_path := engine_for(s, parsed)

	domain.rig_cpu_count = os.get_processor_core_count()
	start := time.tick_now()
	session, open_error := usecases.lod_open(s, parsed.positional[0], engine_path)
	if open_error != "" {
		return failure(open_error)
	}
	if problem := usecases.lod_collision_problem(session); problem != "" {
		return failure(problem)
	}
	if read_error := usecases.lod_read_collision(s, &session); read_error != "" {
		return failure(read_error)
	}
	if problem := usecases.lod_keep_problem(session, options.keep); problem != "" {
		return failure(problem)
	}
	_, force := parsed.flags["force"]
	if now, stays := usecases.lod_collision_stays(session, options, request.to, force); stays {
		fmt.println(as_json ? presenters.collide_fits_json(session, now) : presenters.collide_fits_text(session, now))
		return EXIT_OK
	}
	result := usecases.lod_build(session, options)
	written, write_error := usecases.lod_write(s, session, result, request, engine_path)
	total := time.duration_seconds(time.tick_since(start))
	if as_json {
		fmt.println(presenters.lod_json(session, result, written, total))
	} else {
		fmt.printfln("model      %s", session.source.path)
		fmt.print(presenters.collide_fit_text(session, result))
		fmt.printfln("took       %.1f s", total)
		for list in ([3][]string{session.notes, result.notes, written.notes}) {
			for n in list {
				fmt.printfln("note: %s", n)
			}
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
	}
	if write_error != "" {
		return failure(write_error)
	}
	return EXIT_OK
}

// --within's centimetres as metres, 0 when it is not given.
@(private = "file")
collide_within :: proc(parsed: Arguments) -> (meters: f64, error: string) {
	text, has := parsed.flags["within"]
	if !has {
		return 0, ""
	}
	cm, number_ok := strconv.parse_f64(text)
	if !number_ok || !(cm >= 0.01 && cm <= 1000) {
		return 0, "--within takes centimetres from 0.01 to 1000"
	}
	return cm / 100, ""
}

// The words --keep gives.
collide_keep :: proc(parsed: Arguments) -> []string {
	words := make([dynamic]string, context.temp_allocator)
	for word in strings.split(parsed.flags["keep"], ",", context.temp_allocator) {
		if w := strings.trim_space(word); w != "" {
			append(&words, w)
		}
	}
	return words[:]
}
