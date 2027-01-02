package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun body MODEL [--to NEW.vmdl] [--gibs on|off] [--sway on|off]
// [--mass KG] [--picture FILE.png] [--limbs-only] [--dry-run] [--json] [--no-backup]
// [--engine DIR]: gives a creature its whole body at once: ragdoll, pieces at
// every limb, sway if asked, and the list of its limbs a game reads.
body_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "gibs", "sway", "mass", "engine", "picture"}, 1, {"limbs-only", "dry-run", "json", "no-backup"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("body needs a MODEL: a .vmdl, .fbx, .glb, .gltf or .dmx")
	}
	if _, listing := parsed.flags["limbs-only"]; !listing {
		if problem := needs_to(s, parsed); problem != "" {
			return failure(problem)
		}
	}
	request: usecases.Body_Request
	request.to = parsed.flags["to"]
	_, request.limbs_only = parsed.flags["limbs-only"]
	_, request.dry_run = parsed.flags["dry-run"]
	_, request.no_backup = parsed.flags["no-backup"]
	_, as_json := parsed.flags["json"]
	picture, drawn := parsed.flags["picture"]
	if drawn && request.dry_run {
		return usage_error("--picture draws the bodies that were written: leave out --dry-run")
	}
	for name in ([2]string{"gibs", "sway"}) {
		text, has := parsed.flags[name]
		if has && text != "on" && text != "off" {
			return usage_error(fmt.tprintf("--%s is on or off", name))
		}
		if name == "gibs" {
			request.no_gibs = text == "off"
		} else {
			request.sway = text == "on"
		}
	}
	if text, has := parsed.flags["mass"]; has {
		v, number := strconv.parse_f32(text)
		if !number || !(v >= 0.01 && v <= 100000) {
			return usage_error("--mass takes a number from 0.01 to 100000")
		}
		request.ragdoll.total_mass = v
	}
	domain.rig_cpu_count = os.get_processor_core_count()
	result, problem := usecases.body_make(s, parsed.positional[0], request, engine_for(s, parsed))
	if problem != "" {
		return failure(problem)
	}
	if drawn {
		if problem = usecases.body_picture(s, result.model_file, picture); problem != "" {
			return failure(problem)
		}
	}
	if as_json {
		fmt.println(presenters.body_json(result))
		return EXIT_OK
	}
	fmt.printfln("%s: %s (%.1f s)", filepath.base(result.model_file), presenters.body_summary(result), result.seconds[3])
	if len(result.limbs) > 0 {
		fmt.println()
		fmt.print(presenters.format_table(presenters.body_rows(result.limbs), "  "))
	}
	for n in result.notes {
		fmt.printfln("note: %s", n)
	}
	if drawn {
		fmt.printfln("Picture of the bodies: %s", picture)
	}
	fmt.println()
	if result.unchanged {
		fmt.println("Nothing had to change.")
		return EXIT_OK
	}
	fmt.println(result.written ? "Wrote:" : "Would write:")
	for f in result.files {
		fmt.printfln("  %s", f.path)
	}
	if len(result.removed) > 0 {
		fmt.println(result.written ? "Removed:" : "Would remove:")
		for f in result.removed {
			fmt.printfln("  %s", f)
		}
	}
	return EXIT_OK
}
