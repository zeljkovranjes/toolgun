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
// [--arms on|off] [--stats NAME=N,...] [--stats-auto] [--category NAME]
// [--attach PART,...|none] [--attach-set PART:NAME=N,...;...]
// [--sounds ACTION=FILE,...;...|auto|off] [--flash|--shells|--blast standard|off|PREFAB]
// [--eject X,Y,Z|auto] [--throw explode|burn|stick|auto] [--skins NAME=SOURCE,...;...|none]
// [--thumbnail FILE|auto] [--thumbnail-menu NAME=N,...] [--thumbnail-icon NAME=N,...]
// [--scale N | --length IN | --scale-auto] [--fit real|character]
// [--stock-download] [--stock-style STYLE] [--third-person FILES|auto|off] [--engine DIR]
// [--dry-run] [--json] [--timing]: the Weapon Importer. Reads a weapon (FBX,
// glTF or an s&box VMDL), finds its type, parts, grips and clips, fits the
// character's hands and, with --project, bakes it into the project's
// Assets/weapons/<name>/. A gun without arms gets s&box's own in first person
// (--arms off leaves it alone). --stats sets what the weapon does in game
// (damage=20,delay=0.1), the rest following its type; --stats-auto goes back
// to the type's. --category is where the spawn menu lists it (Weapon/Melee);
// --thumbnail takes a picture for it instead of drawing the weapon, framed
// for the spawn menu and the inventory by the other two (turn=60,zoom=1.2).
// --scale sets the weapon's scale, --length the
// length it gets in inches, --scale-auto goes back to the automatic size;
// --fit character sizes it to the character's hands instead of its real
// length. --stock-download installs the stock third-person
// animations into the project first; clips of any humanoid
// rig that come with the weapon are retargeted onto the character as its
// third-person actions: --third-person names others (files, a folder or a
// glob, comma separated), off keeps to the stock ones, auto looks again.
weapon_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"project", "character", "type", "hold", "name", "setup", "folder", "eye", "eye-angles", "fov", "offset", "offset-angles", "hand-r", "hand-l", "arms", "stats", "attach", "attach-set", "sounds", "flash", "shells", "blast", "eject", "throw", "skins", "category", "thumbnail", "thumbnail-menu", "thumbnail-icon", "scale", "length", "fit", "stock-style", "third-person", "engine"}, 1, {"dry-run", "json", "timing", "eye-auto", "grip-auto", "stats-auto", "scale-auto", "stock-download"})
	if !ok {
		return usage_error(error)
	}
	if len(parsed.positional) == 0 {
		return usage_error("weapon needs a FILE (FBX, GLB, glTF or VMDL)")
	}
	request := usecases.Weapon_Open_Request {
		// The setup keeps it for the next time, from wherever that is run.
		path  = s.files.absolute_path(parsed.positional[0], context.temp_allocator),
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
	if v, has := parsed.flags["arms"]; has {
		switch strings.to_lower(v, context.temp_allocator) {
		case "on":
			request.arms = true
		case "off":
			request.arms = false
		case:
			return usage_error(fmt.tprintf("--arms is on or off, not '%s'", v))
		}
	}
	if v, has := parsed.flags["category"]; has {
		request.category = v
	}
	if v, has := parsed.flags["attach"]; has {
		if v == "none" {
			request.attachments = []weapon.Attachment{}
		} else {
			list, problem := weapon.attachments_parse(v)
			if problem != "" {
				return usage_error(problem)
			}
			request.attachments = list[:]
		}
	}
	if v, has := parsed.flags["attach-set"]; has {
		request.attachments_set = v
	}
	if v, has := parsed.flags["sounds"]; has {
		problem: string
		if request.sounds, problem = weapon.sounds_parse(v); problem != "" {
			return usage_error(fmt.tprintf("--sounds: %s", problem))
		}
	}
	for names, kind in weapon.EFFECT_KEYS {
		if v, has := parsed.flags[names[0]]; has {
			effect, valid := weapon.effect_parse(v)
			if !valid {
				return usage_error(fmt.tprintf("--%s is standard, off or a .prefab, not '%s'", names[0], v))
			}
			request.effects[kind] = effect
		}
	}
	if v, has := parsed.flags["eject"]; has {
		if v == "auto" {
			request.eject_auto = true
		} else {
			at, valid := three(v)
			if !valid {
				return usage_error("--eject is X,Y,Z in inches in the weapon's space, or auto")
			}
			request.eject = at
		}
	}
	if v, has := parsed.flags["throw"]; has {
		if v == "auto" {
			request.throw_auto = true
		} else {
			kind, known := weapon.throw_kind_from_key(v)
			if !known {
				return usage_error(fmt.tprintf("--throw is explode, burn, stick or auto, not '%s'", v))
			}
			request.throw_kind = kind
		}
	}
	if v, has := parsed.flags["skins"]; has {
		list, problem := weapon.skins_parse(v)
		if problem != "" {
			return usage_error(fmt.tprintf("--skins: %s", problem))
		}
		request.skins = list[:]
	}
	if v, has := parsed.flags["thumbnail"]; has {
		request.thumbnail_image = v == "auto" ? "" : v
		if v != "auto" {
			if _, problem := usecases.weapon_thumbnail_image(s, v, context.temp_allocator); problem != "" {
				return usage_error(fmt.tprintf("--thumbnail: %s", problem))
			}
		}
	}
	for flag, kind in ([weapon.Thumbnail_Kind]string{.Menu = "thumbnail-menu", .Icon = "thumbnail-icon"}) {
		if v, has := parsed.flags[flag]; has {
			view: weapon.Thumbnail_View
			if problem := weapon.thumbnail_parse(v, &view); problem != "" {
				return usage_error(fmt.tprintf("--%s: %s", flag, problem))
			}
			request.thumbnail_views[kind] = v
		}
	}
	if v, has := parsed.flags["third-person"]; has {
		switch v {
		case "auto":
			request.character_files_use = .Auto
		case "off":
			request.character_files_use = .Off
		case:
			request.character_files_use = .Files
			request.character_files = strings.split(v, ",", context.temp_allocator)
		}
	}
	_, request.stats_reset = parsed.flags["stats-auto"]
	if v, has := parsed.flags["stats"]; has {
		problem: string
		request.stats, request.stats_set, problem = weapon.stats_parse(v)
		if problem != "" {
			return usage_error(fmt.tprintf("--stats: %s", problem))
		}
	}
	// The weapon's size by hand: a scale or a length; saved in the setup.
	_, request.scale_auto = parsed.flags["scale-auto"]
	sizes := request.scale_auto ? 1 : 0
	if v, has := parsed.flags["scale"]; has {
		n, valid := strconv.parse_f32(v)
		if !valid || n < 0.001 || n > 1000 {
			return usage_error("--scale is a factor from 0.001 to 1000 (1 keeps the file's size)")
		}
		request.scale, sizes = n, sizes + 1
	}
	if v, has := parsed.flags["length"]; has {
		n, valid := strconv.parse_f32(v)
		if !valid || n < 1 || n > 1000 {
			return usage_error("--length is the weapon's length in inches, from 1 to 1000")
		}
		request.length, sizes = n, sizes + 1
	}
	if sizes > 1 {
		return usage_error("give one of --scale, --length and --scale-auto")
	}
	if f, has := parsed.flags["fit"]; has {
		switch strings.to_lower(f, context.temp_allocator) {
		case "real", "real-world":
			request.scale_fit = .Real_World
		case "character":
			request.scale_fit = .Character
		case:
			return usage_error(fmt.tprintf("--fit is real or character, not '%s'", f))
		}
	}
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
			return usage_error(fmt.tprintf("unknown weapon type '%s' (pistol, revolver, rifle, smg, shotgun, sniper, launcher, melee, throwable, item, unarmed, custom)", t))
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
	if st, has := parsed.flags["stock-style"]; has {
		known := false
		for style in weapon.Stock_Style {
			if strings.equal_fold(weapon.stock_style_name(style), st) {
				request.stock_style, known = style, true
			}
		}
		if !known {
			names := make([dynamic]string, context.temp_allocator)
			for style in weapon.Stock_Style {
				append(&names, weapon.stock_style_name(style))
			}
			return usage_error(fmt.tprintf("unknown stock style '%s' (%s)", st, strings.join(names[:], ", ", context.temp_allocator)))
		}
	}
	_, json_out := parsed.flags["json"]
	_, timing := parsed.flags["timing"]
	project, has_project := parsed.flags["project"]
	if _, download := parsed.flags["stock-download"]; download {
		if !has_project {
			return usage_error("--stock-download needs --project, the project to install the stock animations into")
		}
		sequences, install_error := usecases.weapon_stock_install(s, project)
		if install_error != "" {
			return failure(install_error)
		}
		if !json_out {
			fmt.printfln("stock    %d stock animations installed in %s/Assets/%s", len(sequences), project, usecases.WEAPON_STOCK_FOLDER)
		}
	}
	session, open_error := usecases.weapon_open(s, request)
	if open_error != "" {
		return failure(open_error)
	}
	bake: usecases.Weapon_Bake_Result
	baked := false
	if has_project {
		_, dry := parsed.flags["dry-run"]
		result, bake_error := usecases.weapon_bake(s, session, {project = project, folder = parsed.flags["folder"] or_else "", dry_run = dry, engine = engine_for(s, parsed)})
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
