package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun gibs MODEL [--to NEW.vmdl] [--preset NAME] [--SETTING VALUE ...]
// [--picture FILE.png] [--pieces-only [--keep-settings]] [--reset] [--no-backup] [--dry-run]
// [--json] [--timing] [--engine DIR]: cuts
// a model into pieces it breaks into in s&box, and writes them and its health
// into its VMDL (backed up first) or a new one. The settings are those of
// usecases.GIBS_KEYS.
gibs_command :: proc(s: usecases.Services, args: []string) -> int {
	allowed := make([dynamic]string, context.temp_allocator)
	append(&allowed, "to", "preset", "engine", "limbs", "picture")
	keys := usecases.GIBS_KEYS
	append(&allowed, ..keys[:])
	parsed, error, ok := parse_arguments(args, allowed[:], 1, {"reset", "no-backup", "dry-run", "json", "timing", "pieces-only", "keep-settings"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("gibs needs a MODEL: a .vmdl, .fbx, .glb, .gltf, .obj or .dmx")
	}
	if problem := needs_to(s, parsed); problem != "" {
		return failure(problem)
	}
	request: usecases.Gibs_Request
	request.to = parsed.flags["to"]
	_, request.dry_run = parsed.flags["dry-run"]
	_, request.no_backup = parsed.flags["no-backup"]
	_, request.pieces_only = parsed.flags["pieces-only"]
	_, request.keep_settings = parsed.flags["keep-settings"]
	if request.keep_settings && !request.pieces_only {
		return usage_error("--keep-settings goes with --pieces-only: without it the settings are always kept")
	}
	_, reset := parsed.flags["reset"]
	_, as_json := parsed.flags["json"]
	_, timing := parsed.flags["timing"]
	preset: Maybe(usecases.Gibs_Preset)
	if text, has := parsed.flags["preset"]; has {
		list := make([dynamic]string, context.temp_allocator)
		for name, p in usecases.GIBS_PRESET_NAMES {
			append(&list, name)
			if name == text {
				preset = p
			}
		}
		if preset == nil {
			return usage_error(unknown_word("preset", text, list[:], every = true))
		}
	}
	// A flag that reads wrong is told before the model is opened.
	{
		trial := usecases.gibs_defaults()
		for key in keys {
			if text, has := parsed.flags[key]; has {
				if problem := usecases.gibs_set(&trial, key, text); problem != "" {
					return usage_error(fmt.tprintf("--%s", problem))
				}
			}
		}
	}
	limbs := -1
	if text, has := parsed.flags["limbs"]; has {
		level, whole := strconv.parse_int(text, 10)
		if !whole || level < 0 || level > usecases.GIBS_LIMB_LEVELS {
			return usage_error(fmt.tprintf("--limbs takes a whole number from 0 (none) to %d (every joint)", usecases.GIBS_LIMB_LEVELS))
		}
		limbs = level
	}
	engine_path := engine_for(s, parsed)

	domain.rig_cpu_count = os.get_processor_core_count()
	start := time.tick_now()
	session, open_error := usecases.gibs_open(s, parsed.positional[0], engine_path)
	if open_error != "" {
		return failure(open_error)
	}
	settings := session.settings
	saved := session.saved
	if request.to != "" && !saved {
		// Written before from the same file: it is made again as it was.
		if kept, record, found := usecases.gibs_saved(s, request.to); found && record.source == s.files.absolute_path(session.source.path, context.temp_allocator) {
			settings, saved = kept, true
		}
	}
	if reset {
		settings = session.fresh
		saved = false
	}
	if p, has := preset.?; has {
		settings = usecases.gibs_preset(p, settings)
	}
	if limbs >= 0 {
		slices := usecases.gibs_limb_slices(s, session, limbs)
		if limbs > 0 && len(slices) == 0 {
			return failure(fmt.tprintf("%s has no joints to cut at: it has no skeleton that bends, or no skin on it", session.source.path))
		}
		settings.cut.slices = slices
		if limbs > 0 {
			settings.cut.style = .Cuts
		} else if settings.cut.style == .Cuts {
			settings.cut.style = .Auto
		}
	}
	for key in keys {
		if text, has := parsed.flags[key]; has {
			_ = usecases.gibs_set(&settings, key, text)
		}
	}
	if settings.surface != "" && session.surfaces != nil && !slice.contains(session.surfaces, settings.surface) {
		return failure(fmt.tprintf("there is no surface %s: this s&box has %s", settings.surface, strings.join(session.surfaces, ", ", context.temp_allocator)))
	}
	result := usecases.gibs_build(session, settings)
	if result.error != "" {
		return failure(fmt.tprintf("%s cannot be cut: %s", session.source.path, result.error))
	}
	picture, drawn := parsed.flags["picture"]
	if drawn {
		if problem := usecases.gibs_picture_write(s, session, result, picture); problem != "" {
			return failure(problem)
		}
	}
	written, write_error := usecases.gibs_write(s, session, settings, result, request, engine_path)
	total := time.duration_seconds(time.tick_since(start))

	if as_json {
		fmt.println(presenters.gibs_json(session, settings, result, written, total, request.pieces_only))
	} else {
		fmt.printfln("model      %s", session.source.path)
		fmt.printfln("mesh       %d triangles in %s, %s across", session.triangles, presenters.plural(result.cut.parts, "part", "parts"), presenters.gibs_inches(result.cut.diagonal))
		fmt.printfln("breaks as  %s", result.cut.reason)
		fmt.printfln("pieces     %s, %d triangles, %s, %s", presenters.gibs_count_text(result), result.triangles, presenters.plural(result.hulls, "hull", "hulls"), presenters.gibs_kilograms(result.mass))
		fmt.printfln("volume     the pieces hold %.2f%% of the model's", 100 * (1 - result.volume_error))
		if saved {
			fmt.println("settings   those kept beside the model (--reset starts from the defaults)")
		}
		fmt.println()
		fmt.print(presenters.format_table(presenters.gibs_rows(result), "  "))
		for list in ([3][]string{session.notes, result.notes, written.notes}) {
			for n in list {
				fmt.printfln("note: %s", n)
			}
		}
		if drawn {
			fmt.printfln("Picture of the pieces: %s", picture)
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
