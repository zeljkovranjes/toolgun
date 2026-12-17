package presenters

// The Arm Retargeter window's words: the targets it offers, its options and
// what each does in plain words, the command that converts as the window
// would, the request the JSON API takes for the same conversion, and the
// report of a conversion.

import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../usecases"

Arm_Target_Choice :: enum u8 {
	Human,
	Citizen,
	Custom_Model,
	Custom_Hands,
}

Arm_Target_Info :: struct {
	name: string,
	hint: string,
	// The name `arm convert --target` takes; "" for a file.
	cli:  string,
}

ARM_TARGETS := [Arm_Target_Choice]Arm_Target_Info {
	.Human = {"Human FPS arms", "The install's v_first_person_arms_human.vmdl (its compiled .vmdl_c where the install ships no source)", "human"},
	.Citizen = {"Citizen FPS arms", "The install's v_first_person_arms_citizen.fbx, imported into the project", "citizen"},
	.Custom_Model = {"Custom model", "An s&box model (.vmdl) with arms and hands", ""},
	.Custom_Hands = {"Custom hands", "An FBX of arms and hands, imported into the project at its FPS scale", ""},
}

Arm_Option :: enum u8 {
	Auto_Graph,
	Backup,
	Weapon_Compatible,
	Source_Tracks,
	Arm_Ik,
	Wrist_Travel,
	Travel_Scale,
	Weapon_Grip,
}

Arm_Option_Info :: struct {
	name: string,
	help: string,
	// The convert flag that turns it off, or on when on_flag.
	flag:    string,
	on_flag: bool,
}

ARM_OPTIONS := [Arm_Option]Arm_Option_Info {
	.Auto_Graph = {"Auto-configure AnimGraph", "Gives each weapon a model that plays your arms: its own graph copied and kept working, or a graph made for a weapon without one, with a prefab to drop under the camera.", "--no-graph", false},
	.Backup = {"Back up the target", "Copies the output model to a .bak file before changing a model that is already there.", "--no-backup", false},
	.Weapon_Compatible = {"Weapon-compatible arms", "Leaves the hands model without a graph of its own, so a weapon's graph drives it through bonemerge.", "--weapon-compatible", true},
	.Source_Tracks = {"Preserve source tracks", "Keeps the source's other bones (weapon, magazine, camera) where the target has a bone of the same name, parent and rest.", "--no-source-tracks", false},
	.Arm_Ik = {"Arm IK", "Bends the elbows so each hand reaches where the source's hand is, instead of only copying joint rotations.", "--no-ik", false},
	.Wrist_Travel = {"Wrist travel", "Moves the wrists through space as the source's do, not only turns them.", "--no-travel", false},
	.Travel_Scale = {"Scale wrist travel", "Scales that travel by how much longer or shorter your arms are than the source's.", "--no-travel-scale", false},
	.Weapon_Grip = {"Preserve grip", "Keeps both hands on the weapon's grip, the weapon moved by the difference between the two eyes, so a two-handed hold stays closed.", "--no-grip", false},
}

ARM_FPS_HELP :: "Frames per second the clips are sampled at, from 1 to 240."

// The request's switch an option sets.
arm_option :: proc(r: ^usecases.Arm_Convert_Request, o: Arm_Option) -> ^bool {
	switch o {
	case .Auto_Graph:
		return &r.auto_configure_anim_graph
	case .Backup:
		return &r.backup
	case .Weapon_Compatible:
		return &r.weapon_compatible
	case .Source_Tracks:
		return &r.preserve_source_tracks
	case .Arm_Ik:
		return &r.motion.solve_arm_ik
	case .Wrist_Travel:
		return &r.motion.transfer_wrist_position
	case .Travel_Scale:
		return &r.motion.scale_wrist_travel
	case .Weapon_Grip:
		return &r.motion.preserve_weapon_grip
	}
	return nil
}

// toolgun arm convert for a request: each source with the clips picked
// (none named when all are), the target by its CLI name or path, the
// project, the output model and the options that differ from the defaults.
arm_convert_command :: proc(r: usecases.Arm_Convert_Request, target, project: string, all_clips: []bool) -> string {
	args := make([dynamic]string, 0, 16, context.temp_allocator)
	append(&args, "arm", "convert")
	for src, i in r.sources {
		if i < len(all_clips) && all_clips[i] || len(src.clips) == 0 {
			append(&args, src.path)
		} else {
			append(&args, strings.concatenate({src.path, ":", strings.join(src.clips, ",", context.temp_allocator)}, context.temp_allocator))
		}
	}
	append(&args, "--target", target)
	if project != "" {
		append(&args, "--project", project)
	}
	if r.output_model != usecases.ARM_DEFAULT_OUTPUT {
		append(&args, "--to", r.output_model)
	}
	if r.fps != 30 {
		append(&args, "--fps", fmt.tprintf("%g", r.fps))
	}
	request := r
	for info, o in ARM_OPTIONS {
		if arm_option(&request, o)^ == info.on_flag {
			append(&args, info.flag)
		}
	}
	return toolgun_command(..args[:])
}

// The JSON API's command for a request that names mappings or palm
// directions, which convert's flags do not carry.
arm_api_command :: proc(project: string) -> string {
	if project == "" {
		return toolgun_command("arm", "api", "submit", "request.json")
	}
	return toolgun_command("arm", "api", "submit", "request.json", "--project", project)
}

@(private = "file")
quaternion_json :: proc(q: quaternion128) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "X", jsondoc.Number(fmt.aprintf("%v", q.x)))
	jsondoc.set(&o, "Y", jsondoc.Number(fmt.aprintf("%v", q.y)))
	jsondoc.set(&o, "Z", jsondoc.Number(fmt.aprintf("%v", q.z)))
	jsondoc.set(&o, "W", jsondoc.Number(fmt.aprintf("%v", q.w)))
	return o
}

@(private = "file")
palms_json :: proc(palms: domain.Palm_Frames) -> jsondoc.Value {
	o := make(jsondoc.Object)
	for side in domain.Hand_Side {
		if q, given := palms[side].?; given {
			jsondoc.set(&o, domain.HAND_SIDE_NAMES[side], quaternion_json(q))
		}
	}
	if len(o) == 0 {
		return nil
	}
	return o
}

// The version-1 convert request the JSON API takes for a request.
arm_request_json :: proc(r: usecases.Arm_Convert_Request, allocator := context.allocator) -> string {
	context.allocator = allocator
	o := make(jsondoc.Object)
	jsondoc.set(&o, "version", jsondoc.Number("1"))
	jsondoc.set(&o, "operation", string("convert"))
	jsondoc.set(&o, "target", r.target)
	if r.target_mapping != nil {
		jsondoc.set(&o, "targetMapping", named_mapping_json(r.target_mapping))
	}
	if p := palms_json(r.target_palms); p != nil {
		jsondoc.set(&o, "targetPalmFrames", p)
	}
	sources := make(jsondoc.Array)
	for src in r.sources {
		so := make(jsondoc.Object)
		jsondoc.set(&so, "path", src.path)
		clips := make(jsondoc.Array)
		for c in src.clips {
			append(&clips, c)
		}
		jsondoc.set(&so, "clips", clips)
		if src.mapping != nil {
			jsondoc.set(&so, "mapping", named_mapping_json(src.mapping))
		}
		if p := palms_json(src.palms); p != nil {
			jsondoc.set(&so, "palmFrames", p)
		}
		append(&sources, so)
	}
	jsondoc.set(&o, "sources", sources)
	jsondoc.set(&o, "outputModel", r.output_model)
	jsondoc.set(&o, "fps", jsondoc.Number(fmt.aprintf("%g", r.fps)))
	jsondoc.set(&o, "autoConfigureAnimGraph", r.auto_configure_anim_graph)
	jsondoc.set(&o, "backup", r.backup)
	jsondoc.set(&o, "weaponCompatible", r.weapon_compatible)
	jsondoc.set(&o, "preserveSourceTracks", r.preserve_source_tracks)
	motion := make(jsondoc.Object)
	jsondoc.set(&motion, "transferWristPosition", r.motion.transfer_wrist_position)
	jsondoc.set(&motion, "scaleWristTravel", r.motion.scale_wrist_travel)
	jsondoc.set(&motion, "solveArmIk", r.motion.solve_arm_ik)
	jsondoc.set(&motion, "preserveWeaponGrip", r.motion.preserve_weapon_grip)
	jsondoc.set(&o, "motion", motion)
	return jsondoc.to_string(o)
}

// What a conversion did, in the CLI's words: the model and how much was
// written, each change, the backup, each weapon's prefab with its owner and
// graph, the notes once each, and what the bake could only approximate.
Arm_Report :: struct {
	summary: string,
	changes: []string,
	backup:  string,
	weapons: []Arm_Report_Weapon,
	notes:   []string,
}

Arm_Report_Weapon :: struct {
	prefab: string,
	detail: string,
	// What could not be baked exactly for this weapon.
	notes:    []string,
	// What keeps it from playing (assets its graph names that are missing).
	warnings: []string,
}

arm_report :: proc(r: usecases.Arm_Convert_Result, allocator := context.allocator) -> (report: Arm_Report) {
	context.allocator = allocator
	if r.dry_run {
		report.summary = fmt.aprintf("Dry run: %s baked onto %s", plural(len(r.clips), "clip", "clips"), r.target_model)
	} else {
		report.summary = fmt.aprintf("Converted %s into %s (%s)", plural(len(r.clips), "clip", "clips"), r.output_model, plural(len(r.files), "file", "files"))
	}
	report.changes = r.changes
	report.backup = r.backup
	weapons := make([]Arm_Report_Weapon, len(r.bundles))
	for b, i in r.bundles {
		weapons[i] = {
			prefab = b.prefab,
			detail = fmt.aprintf("Owner %s, graph %s (%s), %s baked", b.model, b.graph, b.graph2 ? "AnimGraph2" : "AnimGraph1", plural(b.sequences, "clip", "clips")),
			notes  = b.notes,
			warnings = b.warnings,
		}
	}
	report.weapons = weapons
	seen := make(map[string]bool, 16, context.temp_allocator)
	notes := make([dynamic]string)
	for c in r.clips {
		for n in c.notes {
			if !(n in seen) {
				seen[n] = true
				append(&notes, n)
			}
		}
	}
	for n in r.import_notes {
		if !(n in seen) {
			seen[n] = true
			append(&notes, n)
		}
	}
	report.notes = notes[:]
	return
}
