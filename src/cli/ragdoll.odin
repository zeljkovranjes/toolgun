package main

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

import "../domain"
import "../formats/vmdl"
import "../presenters"
import "../usecases"

// toolgun ragdoll MODEL [--to NEW.vmdl] [--mode auto|humanoid|chain]
// [--reference human|citizen] [--density KG_M3] [--mass KG] [--percentile P]
// [--capsules] [--surface NAME] [--no-hitboxes|--keep-hitboxes] [--lists LIST]
// [--edit BONE:KEY=VALUE,...]... [--hitbox NAME:KEY=VALUE,...]...
// [--add-hitbox BONE[:KEY=VALUE,...]]... [--remove-hitbox NAME]...
// [--compare] [--no-backup] [--dry-run] [--json] [--timing] [--engine DIR]:
// fits physics bodies, joints and hitboxes to a rigged model and writes them
// into its VMDL (backed up first) or a new one.
ragdoll_command :: proc(s: usecases.Services, args: []string) -> int {
	// These repeat; the parser keeps one value per flag.
	edits := make([dynamic]usecases.Ragdoll_Body_Edit, context.temp_allocator)
	changes := make([dynamic]usecases.Ragdoll_Hitbox_Change, context.temp_allocator)
	rest := make([dynamic]string, context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		flag, equals, value := strings.partition(arg, "=")
		switch flag {
		case "--edit", "--hitbox", "--add-hitbox", "--remove-hitbox":
		case:
			append(&rest, arg)
			continue
		}
		if equals == "" {
			if i + 1 >= len(args) {
				return usage_error(fmt.tprintf("%s needs a value", flag))
			}
			i += 1
			value = args[i]
		}
		change: usecases.Ragdoll_Hitbox_Change
		edit_error: string
		switch flag {
		case "--edit":
			edit: usecases.Ragdoll_Body_Edit
			if edit, edit_error = presenters.parse_ragdoll_edit(value); edit_error == "" {
				append(&edits, edit)
			}
		case "--remove-hitbox":
			change = {hitbox = value, edit = {removed = true}}
		case:
			change, edit_error = presenters.parse_ragdoll_hitbox(value, flag == "--add-hitbox")
		}
		if edit_error != "" {
			return usage_error(edit_error)
		}
		if flag != "--edit" {
			append(&changes, change)
		}
	}
	parsed, error, ok := parse_arguments(rest[:], {"to", "mode", "reference", "density", "mass", "percentile", "surface", "lists", "engine"}, 1, {"capsules", "no-hitboxes", "keep-hitboxes", "compare", "no-backup", "dry-run", "json", "timing"}, others = {"edit", "hitbox", "add-hitbox", "remove-hitbox"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("ragdoll needs a MODEL: a .vmdl, .fbx, .glb, .gltf or .dmx")
	}
	options: domain.Ragdoll_Options
	switch parsed.flags["mode"] {
	case "", "auto":
	case "humanoid":
		options.mode = .Humanoid
	case "chain":
		options.mode = .Chain
	case:
		return usage_error(fmt.tprintf("unknown mode '%s': choose auto, humanoid or chain", parsed.flags["mode"]))
	}
	reference := usecases.Ragdoll_Reference_Choice.Human
	switch parsed.flags["reference"] {
	case "", "human":
	case "citizen":
		reference = .Citizen
	case:
		return usage_error(fmt.tprintf("unknown reference '%s': choose human or citizen", parsed.flags["reference"]))
	}
	number_flag :: proc(parsed: Arguments, name: string, low, high: f32) -> (value: f32, error: string) {
		text, has := parsed.flags[name]
		if !has {
			return 0, ""
		}
		v, ok := strconv.parse_f32(text)
		if !ok || !(v >= low && v <= high) {
			return 0, fmt.tprintf("--%s takes a number from %g to %g", name, low, high)
		}
		return v, ""
	}
	flag_error: string
	if options.density, flag_error = number_flag(parsed, "density", 1, 20000); flag_error != "" {
		return usage_error(flag_error)
	}
	if options.total_mass, flag_error = number_flag(parsed, "mass", 0.01, 100000); flag_error != "" {
		return usage_error(flag_error)
	}
	if options.percentile, flag_error = number_flag(parsed, "percentile", 0.5, 1); flag_error != "" {
		return usage_error(flag_error)
	}
	_, options.capsules_only = parsed.flags["capsules"]
	_, options.no_hitboxes = parsed.flags["no-hitboxes"]
	_, options.own_hitboxes = parsed.flags["keep-hitboxes"]
	if options.no_hitboxes && (options.own_hitboxes || len(changes) > 0) {
		return usage_error("--no-hitboxes writes none: leave it out to keep, change or add hitboxes")
	}
	options.surface = parsed.flags["surface"]
	request: usecases.Ragdoll_Write_Request
	request.to = parsed.flags["to"]
	_, request.dry_run = parsed.flags["dry-run"]
	_, request.no_backup = parsed.flags["no-backup"]
	if lists, has := parsed.flags["lists"]; has {
		for word in strings.split(lists, ",", context.temp_allocator) {
			switch strings.trim_space(word) {
			case "shapes":
				request.lists += {.Shapes}
			case "joints":
				request.lists += {.Joints}
			case "masses":
				request.lists += {.Markups}
			case "hitboxes":
				request.lists += {.Hitboxes}
			case:
				return usage_error(fmt.tprintf("--lists takes shapes, joints, masses and hitboxes, not '%s'", word))
			}
		}
	}
	_, as_json := parsed.flags["json"]
	_, timing := parsed.flags["timing"]
	_, compare := parsed.flags["compare"]
	engine_path := engine_for(s, parsed)

	start := time.tick_now()
	session, open_error := usecases.ragdoll_open(s, parsed.positional[0], engine_path, reference)
	if open_error != "" {
		return failure(open_error)
	}
	asked := make([dynamic]string, context.temp_allocator)
	append(&asked, options.surface)
	for e in edits {
		append(&asked, e.edit.surface)
	}
	for c in changes {
		append(&asked, c.edit.surface)
	}
	session.surfaces = usecases.ragdoll_surfaces(s, {session.source.path, request.to}, engine_path)
	for surface in asked {
		if surface != "" && !slice.contains(session.surfaces, surface) {
			return failure(fmt.tprintf("there is no surface %s: choose %s", surface, strings.join(session.surfaces, ", ", context.temp_allocator)))
		}
	}
	ragdoll, fit_seconds, fit_error := usecases.ragdoll_fit(session, options, edits[:], changes[:])
	if fit_error != "" {
		return failure(fit_error)
	}
	comparison: []domain.Ragdoll_Compare
	if compare {
		if len(session.source.physics.shapes) == 0 {
			return failure(fmt.tprintf("%s has no ragdoll of its own to compare with", filepath.base(session.source.path)))
		}
		comparison = domain.ragdoll_compare(ragdoll, session.source.physics, session.node_scale)
	}
	written: usecases.Ragdoll_Write_Result
	write_error := ""
	// --compare alone only compares; with --to it writes as well.
	if !compare || request.to != "" {
		written, write_error = usecases.ragdoll_write(s, session, ragdoll, request, engine_path)
	}
	total := time.duration_seconds(time.tick_since(start))
	timings := [4]f64{session.open_seconds, session.map_seconds, fit_seconds, written.seconds}

	if as_json {
		fmt.println(presenters.ragdoll_json(session, ragdoll, written, timings))
	} else {
		units := domain.unit_name(ragdoll.unit_meters, context.temp_allocator)
		fmt.printfln("model      %s", session.source.path)
		fmt.printfln("mapped as  %s", presenters.ragdoll_mode_text(ragdoll, session.preset))
		fmt.printfln("limits     %s", session.reference.source != "" ? session.reference.source : "the built-in copy of the Human's")
		fmt.printfln("bodies     %d, %d joints, %d hitboxes, %.1f kg, %.0f%% of the skin inside a shape (sizes in model units, %s)", len(ragdoll.bodies), len(ragdoll.joints), len(ragdoll.hitboxes), ragdoll.total_mass, ragdoll.coverage * 100, units)
		fmt.println()
		fmt.print(presenters.format_table(presenters.ragdoll_body_rows(ragdoll), "  "))
		fmt.println()
		fmt.print(presenters.format_table(presenters.ragdoll_joint_rows(ragdoll), "  "))
		if len(ragdoll.hitboxes) > 0 {
			fmt.println()
			fmt.print(presenters.format_table(presenters.ragdoll_hitbox_rows(ragdoll, session.source.skeleton), "  "))
		}
		if compare {
			fmt.println()
			fmt.println("Compared with the model's own ragdoll (model units):")
			fmt.print(presenters.format_table(presenters.ragdoll_compare_rows(comparison), "  "))
		}
		for n in session.notes {
			fmt.printfln("note: %s", n)
		}
		for n in ragdoll.notes {
			fmt.printfln("note: %s", n)
		}
		for n in written.notes {
			// The export repeats the open's notes on the mesh's units.
			if !slice.contains(session.notes, n) {
				fmt.printfln("note: %s", n)
			}
		}
		if len(written.files) > 0 {
			fmt.println()
			fmt.println(written.written ? "Wrote:" : "Would write:")
			for f in written.files {
				fmt.printfln("  %s", f.path)
			}
			if written.replaced != {} {
				names := make([dynamic]string, context.temp_allocator)
				for list in written.replaced {
					append(&names, vmdl.PHYSICS_LIST_CLASS[list])
				}
				fmt.printfln("%s the model's %s.", written.written ? "Replaced" : "Would replace", strings.join(names[:], ", ", context.temp_allocator))
			}
		}
		if timing {
			fmt.println()
			fmt.printfln("open %.3f s, map %.3f s, fit %.3f s, write %.3f s, total %.3f s", timings[0], timings[1], timings[2], timings[3], total)
		}
	}
	if write_error != "" {
		return failure(write_error)
	}
	return EXIT_OK
}
