package main

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun sway MODEL [--to NEW.vmdl] [--set BONE:PRESET[,KEY=VALUE...]]...
// [--clear] [--no-backup] [--dry-run] [--json] [--timing] [--engine DIR]:
// finds a rigged model's chains of loose bones (a tail, hair, a skirt), gives
// each a physics body per bone held by joints and writes that into its
// VMDL (backed up first) or, for a mesh file, into a new one. --set names a
// chain by its first bone, or any bone to set that bone alone (BONE:off
// takes one bone out of the sway); --clear switches every chain off first,
// so alone it takes all sway out of the model. --soft puts a soft bone under a
// spot on the skin and --remove-soft takes one out.
sway_command :: proc(s: usecases.Services, args: []string) -> int {
	// --set repeats; the parser keeps one value per flag.
	edits := make([dynamic]usecases.Sway_Chain_Edit, context.temp_allocator)
	spots := make([dynamic]domain.Soft_Spot, context.temp_allocator)
	out := make([dynamic]string, context.temp_allocator)
	rest := make([dynamic]string, context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		value := ""
		switch {
		case arg == "--soft", arg == "--remove-soft":
			if i + 1 >= len(args) {
				return usage_error(fmt.tprintf("%s needs a value", arg))
			}
			i += 1
			if arg == "--remove-soft" {
				append(&out, args[i])
				continue
			}
			spot, spot_error := presenters.parse_soft_spot(args[i])
			if spot_error != "" {
				return usage_error(spot_error)
			}
			append(&spots, spot)
			continue
		case arg == "--set":
			if i + 1 >= len(args) {
				return usage_error("--set needs a value")
			}
			i += 1
			value = args[i]
		case strings.has_prefix(arg, "--set="):
			value = arg[len("--set="):]
		case:
			append(&rest, arg)
			continue
		}
		edit, edit_error := presenters.parse_sway_edit(value)
		if edit_error != "" {
			return usage_error(edit_error)
		}
		append(&edits, edit)
	}
	parsed, error, ok := parse_arguments(rest[:], {"to", "engine"}, 1, {"no-backup", "dry-run", "json", "timing", "clear"}, others = {"set", "soft", "remove-soft"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("sway needs a MODEL: a .vmdl, .fbx, .glb, .gltf or .dmx")
	}
	request: usecases.Sway_Write_Request
	request.to = parsed.flags["to"]
	_, request.dry_run = parsed.flags["dry-run"]
	_, request.no_backup = parsed.flags["no-backup"]
	_, as_json := parsed.flags["json"]
	_, timing := parsed.flags["timing"]
	engine_path := engine_for(s, parsed)

	start := time.tick_now()
	session, open_error := usecases.sway_open(s, parsed.positional[0], engine_path)
	if open_error != "" {
		return failure(open_error)
	}
	before := session
	if len(spots) > 0 || len(out) > 0 {
		for name in out {
			known := false
			for b in session.source.skeleton.bones {
				known ||= b.name == name && domain.soft_is(name)
			}
			if !known {
				return failure(fmt.tprintf("%s has no soft bone named %s", parsed.positional[0], name))
			}
		}
		for &spot, i in spots {
			if spot.name == "" {
				spot.name = domain.soft_name(session.source.skeleton, spots[:], context.temp_allocator)
			}
			taken := domain.soft_taken(session.source.skeleton, spot.name, out[:])
			for other, k in spots {
				taken ||= k != i && strings.equal_fold(domain.soft_stem(other.name), domain.soft_stem(spot.name))
			}
			if taken {
				return failure(fmt.tprintf("there is a soft bone named %s already", spot.name))
			}
			if len(domain.soft_bones(session.source.skeleton, session.source.meshes, spots[i:][:1], context.temp_allocator)) == 0 {
				return failure(fmt.tprintf("no bone moves the skin around %g, %g, %g", spot.at.x, spot.at.y, spot.at.z))
			}
		}
		request.soft, request.before = {spots[:], out[:]}, &before
		session = usecases.soft_session(before, request.soft)
	}
	detect := time.tick_now()
	chains, height := usecases.sway_chains(session)
	usecases.soft_bounce(before, out[:], chains[:], height)
	if _, clear := parsed.flags["clear"]; clear {
		for &c in chains {
			c.settings, c.custom, c.edited = {}, false, true
		}
	}
	if edit_error := usecases.sway_edit(session, &chains, height, edits[:]); edit_error != "" {
		return failure(edit_error)
	}
	detect_seconds := time.duration_seconds(time.tick_since(detect))
	written: usecases.Sway_Write_Result
	write_error := ""
	if len(chains) > 0 || usecases.soft_asked(request.soft) {
		written, write_error = usecases.sway_write(s, session, chains[:], height, request, engine_path)
	} else {
		written.notes = {"No loose chains detected. Use --set BONE:PRESET to start one at a bone with a parent, for example --set Wing_L:wingtip."}
	}
	total := time.duration_seconds(time.tick_since(start))

	if as_json {
		fmt.println(presenters.sway_json(session, chains[:], written))
	} else {
		fmt.printfln("model      %s", session.source.path)
		fmt.printfln("mapped as  %s", session.preset != "" ? session.preset : "no known skeleton")
		fmt.printfln("sways      %s", presenters.sway_summary(chains[:]))
		if len(chains) > 0 {
			fmt.println()
			fmt.print(presenters.format_table(presenters.sway_rows(chains[:], session.unit_meters), "  "))
		}
		for n in session.notes {
			fmt.printfln("note: %s", n)
		}
		if note := usecases.sway_outdated(session, dry = true); note != "" && !written.written {
			fmt.printfln("note: %s", note)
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
			if written.replaced {
				fmt.printfln("%s the model's loose-bone bodies and joints.", written.written ? "Replaced" : "Would replace")
			}
		}
		if timing {
			fmt.println()
			fmt.printfln("open %.3f s, detect %.3f s, write %.3f s, total %.3f s", session.open_seconds, detect_seconds, written.seconds, total)
		}
	}
	if write_error != "" {
		return failure(write_error)
	}
	return EXIT_OK
}
