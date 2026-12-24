package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun breakable MODEL [--to NEW.vmdl] [--preset NAME] [--SETTING VALUE ...]
// [--reset] [--no-backup] [--dry-run] [--json] [--timing] [--engine DIR]: cuts
// a model into pieces it breaks into in s&box, and writes them and its health
// into its VMDL (backed up first) or a new one. The settings are those of
// usecases.BREAKABLE_KEYS.
breakable_command :: proc(s: usecases.Services, args: []string) -> int {
	allowed := make([dynamic]string, context.temp_allocator)
	append(&allowed, "to", "preset", "engine")
	keys := usecases.BREAKABLE_KEYS
	append(&allowed, ..keys[:])
	parsed, error, ok := parse_arguments(args, allowed[:], 1, {"reset", "no-backup", "dry-run", "json", "timing"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("breakable needs a MODEL: a .vmdl, .fbx, .glb, .gltf, .obj or .dmx")
	}
	request: usecases.Breakable_Request
	request.to = parsed.flags["to"]
	_, request.dry_run = parsed.flags["dry-run"]
	_, request.no_backup = parsed.flags["no-backup"]
	_, reset := parsed.flags["reset"]
	_, as_json := parsed.flags["json"]
	_, timing := parsed.flags["timing"]
	preset: Maybe(usecases.Breakable_Preset)
	if text, has := parsed.flags["preset"]; has {
		list := make([dynamic]string, context.temp_allocator)
		for name, p in usecases.BREAKABLE_PRESET_NAMES {
			append(&list, name)
			if name == text {
				preset = p
			}
		}
		if preset == nil {
			return usage_error(fmt.tprintf("unknown preset '%s': choose %s", text, strings.join(list[:], ", ", context.temp_allocator)))
		}
	}
	// A flag that reads wrong is told before the model is opened.
	{
		trial := usecases.breakable_defaults()
		for key in keys {
			if text, has := parsed.flags[key]; has {
				if problem := usecases.breakable_set(&trial, key, text); problem != "" {
					return usage_error(fmt.tprintf("--%s", problem))
				}
			}
		}
	}
	engine_path := engine_for(s, parsed)

	domain.rig_cpu_count = os.get_processor_core_count()
	start := time.tick_now()
	session, open_error := usecases.breakable_open(s, parsed.positional[0], engine_path)
	if open_error != "" {
		return failure(open_error)
	}
	settings := session.settings
	saved := session.saved
	if request.to != "" && !saved {
		// Written before from the same file: it is made again as it was.
		if kept, record, found := usecases.breakable_saved(s, request.to); found && record.source == s.files.absolute_path(session.source.path, context.temp_allocator) {
			settings, saved = kept, true
		}
	}
	if reset {
		settings = usecases.breakable_defaults()
		saved = false
	}
	if p, has := preset.?; has {
		settings = usecases.breakable_preset(p, settings)
	}
	for key in keys {
		if text, has := parsed.flags[key]; has {
			_ = usecases.breakable_set(&settings, key, text)
		}
	}
	if settings.surface != "" && session.surfaces != nil && !slice.contains(session.surfaces, settings.surface) {
		return failure(fmt.tprintf("there is no surface %s: this s&box has %s", settings.surface, strings.join(session.surfaces, ", ", context.temp_allocator)))
	}
	result := usecases.breakable_build(session, settings)
	if result.error != "" {
		return failure(fmt.tprintf("%s cannot be cut: %s", session.source.path, result.error))
	}
	written, write_error := usecases.breakable_write(s, session, settings, result, request, engine_path)
	total := time.duration_seconds(time.tick_since(start))

	if as_json {
		fmt.println(presenters.breakable_json(session, settings, result, written, total))
	} else {
		fmt.printfln("model      %s", session.source.path)
		fmt.printfln("mesh       %d triangles in %s, %s across", session.triangles, presenters.plural(result.cut.parts, "part", "parts"), presenters.breakable_inches(result.cut.diagonal))
		fmt.printfln("breaks as  %s", result.cut.reason)
		fmt.printfln("pieces     %s, %d triangles, %s, %s", presenters.breakable_count_text(result), result.triangles, presenters.plural(result.hulls, "hull", "hulls"), presenters.breakable_kilograms(result.mass))
		fmt.printfln("volume     the pieces hold %.2f%% of the model's", 100 * (1 - result.volume_error))
		if saved {
			fmt.println("settings   those kept beside the model (--reset starts from the defaults)")
		}
		fmt.println()
		fmt.print(presenters.format_table(presenters.breakable_rows(result), "  "))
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
			if len(written.removed) > 0 {
				fmt.println(written.written ? "Removed:" : "Would remove:")
				for f in written.removed {
					fmt.printfln("  %s", f)
				}
			}
		}
		if timing {
			fmt.println()
			fmt.printfln("open %.3f s, cut %.3f s, collision %.3f s, write %.3f s, total %.3f s", session.open_seconds, result.cut_seconds, result.seconds - result.cut_seconds, written.seconds, total)
		}
	}
	if write_error != "" {
		return failure(write_error)
	}
	return EXIT_OK
}
