package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import weapon "../domain/weapon"
import "../jsondoc"
import "../presenters"
import "../usecases"

// toolgun weapon FILE [--project DIR] [--character citizen|human] [--type TYPE]
// [--hold N] [--name NAME] [--setup FILE.weapon.json] [--folder DIR]
// [--eye X,Y,Z] [--eye-angles P,Y,R] [--fov DEG] [--eye-auto]
// [--offset X,Y,Z] [--offset-angles P,Y,R] [--hand-r X,Y,Z] [--hand-l X,Y,Z] [--grip-auto]
// [--dry-run] [--json] [--timing]: the Weapon Importer. Reads a weapon,
// finds its type, parts, grips and clips, fits the character's hands and,
// with --project, bakes it into the project's Assets/weapons/<name>/.
weapon_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"project", "character", "type", "hold", "name", "setup", "folder", "eye", "eye-angles", "fov", "offset", "offset-angles", "hand-r", "hand-l"}, 1, {"dry-run", "json", "timing", "eye-auto", "grip-auto"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("weapon needs a FILE (FBX, GLB or glTF)")
	}
	request := usecases.Weapon_Open_Request {
		path  = parsed.positional[0],
		setup = parsed.flags["setup"] or_else "",
		name  = parsed.flags["name"] or_else "",
		project = parsed.flags["project"] or_else "",
		folder = parsed.flags["folder"] or_else "",
	}
	three :: proc(text: string) -> (v: weapon.Vec3, ok: bool) {
		parts := strings.split(text, ",", context.temp_allocator)
		if len(parts) != 3 {
			return
		}
		for p, i in parts {
			v[i] = strconv.parse_f32(strings.trim_space(p)) or_return
		}
		return v, true
	}
	if e, has := parsed.flags["eye"]; has {
		v, valid := three(e)
		if !valid {
			return usage_error("--eye is X,Y,Z in inches in the weapon's space (X forward, Y left, Z up)")
		}
		request.eye_position = v
	}
	if e, has := parsed.flags["eye-angles"]; has {
		v, valid := three(e)
		if !valid {
			return usage_error("--eye-angles is PITCH,YAW,ROLL in degrees")
		}
		request.eye_angles = v
	}
	if f, has := parsed.flags["fov"]; has {
		v, valid := strconv.parse_f32(f)
		if !valid || v < 30 || v > 130 {
			return usage_error("--fov is a horizontal field of view from 30 to 130 degrees")
		}
		request.eye_fov = v
	}
	_, request.eye_reset = parsed.flags["eye-auto"]
	// The weapon's offset in the hand and each hand's contact, in the
	// weapon's space (inches, X forward, Y left, Z up; angles in degrees).
	grip_flags := [4]string{"offset", "offset-angles", "hand-r", "hand-l"}
	grip_values := [4]^Maybe(weapon.Vec3){&request.offset, &request.offset_angles, &request.hand_right, &request.hand_left}
	for flag, k in grip_flags {
		if e, has := parsed.flags[flag]; has {
			v, valid := three(e)
			if !valid {
				return usage_error(fmt.tprintf("--%s is three numbers, X,Y,Z (inches) or P,Y,R (degrees), in the weapon's space", flag))
			}
			grip_values[k]^ = v
		}
	}
	_, request.grip_reset = parsed.flags["grip-auto"]
	if c, has := parsed.flags["character"]; has {
		kind, known := weapon.character_kind_from(c)
		if !known {
			return usage_error(fmt.tprintf("--character is citizen or human, not '%s'", c))
		}
		request.character = kind
	}
	if t, has := parsed.flags["type"]; has {
		type, known := weapon.weapon_type_from_key(t)
		if !known {
			return usage_error(fmt.tprintf("unknown weapon type '%s' (pistol, revolver, rifle, smg, shotgun, sniper, launcher, melee, item, unarmed, custom)", t))
		}
		request.type = type
	}
	if h, has := parsed.flags["hold"]; has {
		n, parsed_ok := strconv.parse_int(h)
		if !parsed_ok || n < 1 || n > 7 {
			return usage_error("--hold is a Citizen holdtype from 1 to 7 (1 pistol, 2 rifle, 3 shotgun, 4 item, 5 fists, 6 melee, 7 launcher)")
		}
		request.hold_type = n
	}
	_, json_out := parsed.flags["json"]
	_, timing := parsed.flags["timing"]
	session, open_error := usecases.weapon_open(s, request)
	if open_error != "" {
		return failure(open_error)
	}
	bake: usecases.Weapon_Bake_Result
	baked := false
	if project, has := parsed.flags["project"]; has {
		_, dry := parsed.flags["dry-run"]
		result, bake_error := usecases.weapon_bake(s, session, {project = project, folder = parsed.flags["folder"] or_else "", dry_run = dry})
		if bake_error != "" {
			return failure(bake_error)
		}
		bake, baked = result, true
	}
	if json_out {
		fmt.println(jsondoc.to_string(presenters.weapon_json(session, baked ? &bake : nil), context.temp_allocator))
		return EXIT_OK
	}
	fmt.print(presenters.weapon_summary(session, context.temp_allocator))
	if baked {
		fmt.print(presenters.weapon_bake_text(&bake, context.temp_allocator))
	}
	if timing {
		lines := make([dynamic]string, context.temp_allocator)
		for t in session.timings {
			append(&lines, fmt.tprintf("%s %.0f ms", t.stage, t.ms))
		}
		if baked {
			for t in bake.timings {
				append(&lines, fmt.tprintf("bake %s %.0f ms", t.stage, t.ms))
			}
		}
		fmt.printfln("timing   %s", strings.join(lines[:], ", ", context.temp_allocator))
	}
	return EXIT_OK
}
