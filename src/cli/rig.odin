package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"

// toolgun rig FILE --profile citizen|human-male|human-female [--fingers L,R]
// [--centerline X] [--point ROLE=X,Y,Z ...] [--pose auto|t|a1|a2|relaxed]
// [--hand-prior] [--to FILE.vmdl|.fbx|.gltf|.glb|.obj ...] [--no-ragdoll] [--sway] [--allow-deformation-errors] [--meshopt] [--match-height] [--z-up]
// [--engine DIR] [--json] [--timing] [--exact] [--strip-rig]: rigs a humanoid as
// the Rigger window does, prints its landmarks, bones and validation, and
// saves it. A saved .vmdl gets a ragdoll and hitboxes (as toolgun ragdoll
// fits them) unless --no-ragdoll; --ragdoll says so explicitly. With --sway
// the loose bones it kept (a tail, hair, a skirt) get bodies and soft joints
// there too (as toolgun sway finds them).
// --picture FILE.png draws the bones in the mesh with their names.
// --strip-rig detects joints and solves weights from the mesh alone.
// --up says which way of the file is up: auto finds it, keep turns nothing.
// --joint-volume fits the elbow and knee helpers on a newly solved skin.
// --exact takes the library's own solvers, bit for bit (slower).
rig_command :: proc(s: usecases.Services, args: []string) -> int {
	// --point, --attach and --to repeat; the parser keeps one value per flag.
	attachments := make([dynamic]domain.Rig_Attachment, context.temp_allocator)
	points := make([dynamic]usecases.Rig_Point, context.temp_allocator)
	outputs := make([dynamic]string, context.temp_allocator)
	bone_edits := make([dynamic]domain.Rig_Bone_Edit, context.temp_allocator)
	rest := make([dynamic]string, context.temp_allocator)
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		name, separator, value := strings.partition(arg, "=")
		if name != "--point" && name != "--to" && name != "--attach" && name != "--add-bone" && name != "--remove-bone" {
			append(&rest, arg)
			continue
		}
		if separator == "" {
			if i + 1 >= len(args) {
				return usage_error(fmt.tprintf("%s needs a value", name))
			}
			i += 1
			value = args[i]
		}
		if name == "--add-bone" || name == "--remove-bone" {
			append(&bone_edits, domain.Rig_Bone_Edit{name == "--remove-bone", value})
			continue
		}
		if name == "--attach" {
			fix, valid := usecases.rig_parse_attachment(value)
			if !valid {
				return usage_error("--attach needs MESH[:MATERIAL][@X,Y,Z]=ROLE, with indices starting at 1")
			}
			append(&attachments, fix)
			continue
		}
		if name == "--to" {
			append(&outputs, value)
			continue
		}
		role, has_equals, coordinates := strings.partition(value, "=")
		parts := strings.split(coordinates, ",", context.temp_allocator)
		p := usecases.Rig_Point {
			role = role,
		}
		valid := has_equals != "" && len(parts) == 3
		for part, k in parts {
			if k >= 3 {
				break
			}
			number, ok := strconv.parse_f32(strings.trim_space(part))
			valid &&= ok
			p.position[k] = number
		}
		if !valid {
			return usage_error(fmt.tprintf("--point needs ROLE=X,Y,Z, not '%s'", value))
		}
		append(&points, p)
	}
	parsed, error, ok := parse_arguments(rest[:], {"profile", "facing", "up", "template", "save-template", "fingers", "centerline", "pose", "engine", "model", "picture"}, 1, {"json", "timing", "hand-prior", "exact", "ragdoll", "no-ragdoll", "sway", "allow-deformation-errors", "meshopt", "match-height", "z-up", "strip-rig", "drop-extra-bones", "new-skin", "joint-volume", "gmod-compat", "extract", "fbx", "glb", "vmdl"}, others = {"point", "to", "attach", "add-bone", "remove-bone"})
	if !ok {
		return usage_error(error)
	}
	_, no_ragdoll := parsed.flags["no-ragdoll"]
	_, sway_on := parsed.flags["sway"]
	_, meshopt := parsed.flags["meshopt"]
	_, match_height := parsed.flags["match-height"]
	_, z_up := parsed.flags["z-up"]
	_, allow_deformation_errors := parsed.flags["allow-deformation-errors"]
	if _, ragdoll_on := parsed.flags["ragdoll"]; ragdoll_on && no_ragdoll {
		return usage_error("choose --ragdoll or --no-ragdoll, not both")
	}
	if len(parsed.positional) == 0 {
		return usage_error("rig needs a FILE")
	}
	if "gmod-compat" in parsed.flags {
		if len(outputs) != 1 || len(parsed.flags) != 1 || len(points) + len(attachments) + len(bone_edits) != 0 {
			return usage_error("Use rig ADDON.gma|MODEL.mdl --gmod-compat --to NEW.gma without rigging options.")
		}
		count, issue := usecases.gmod_override(s, parsed.positional[0], outputs[0])
		if issue != "" {return failure(issue)}
		fmt.println(presenters.gmod_result(count, outputs[0]))
		return 0
	}
	if "extract" in parsed.flags {
		if len(outputs) != 1 || len(points) + len(attachments) + len(bone_edits) != 0 {
			return usage_error("Use rig ADDON.gma --extract --to DIR [--fbx] [--glb] [--vmdl].")
		}
		formats: domain.Rig_Export_Formats
		for name in parsed.flags {
			switch name {
			case "fbx": formats += {.Fbx}
			case "glb": formats += {.Glb}
			case "vmdl": formats += {.Vmdl}
			case "extract", "engine":
			case: return usage_error(fmt.tprintf("--%s is not an extraction option.", name))
			}
		}
		addon, issue := usecases.gmod_extract(s, parsed.positional[0], outputs[0], formats, parsed.flags["engine"])
		if issue != "" {return failure(issue)}
		fmt.println(presenters.gmod_extracted(addon))
		for path in addon.model_paths {fmt.println(path[len(addon.directory)+1:])}
		if addon.warnings != "" {fmt.eprintln(addon.warnings)}
		if formats != {} && (addon.models == 0 || addon.converted != addon.models) {return 1}
		return 0
	}
	if "fbx" in parsed.flags || "glb" in parsed.flags || "vmdl" in parsed.flags {
		return usage_error("Use --extract for addon conversions, or --to FILE for a rig.")
	}
	request := usecases.Rig_Request {
		path        = parsed.positional[0],
		fingers     = {.L = -1, .R = -1},
		points      = points[:],
		attachments = attachments[:],
		engine_path = engine_for(s, parsed),
	}
	_, request.hand_prior = parsed.flags["hand-prior"]
	_, request.exact = parsed.flags["exact"]
	_, request.strip_rig = parsed.flags["strip-rig"]
	_, request.drop_extras = parsed.flags["drop-extra-bones"]
	_, request.new_skin = parsed.flags["new-skin"]
	_, request.joint_volume = parsed.flags["joint-volume"]
	if request.joint_volume && request.exact {
		return usage_error("choose --joint-volume or --exact, not both")
	}
	profile_word, has_profile := parsed.flags["profile"]
	if !has_profile {
		return usage_error("rig needs --profile (e.g. citizen or auto for a creature)")
	}
	if word, has := parsed.flags["facing"]; has {
		facing, known_facing := presenters.rig_facing_from_cli(word)
		if !known_facing {
			return usage_error("--facing needs auto, +x, -x, +z or -z")
		}
		request.facing = facing
	}
	kind, known := presenters.rig_profile_from_cli(profile_word)
	if known {
		request.profile = kind
		if word, has := parsed.flags["up"]; has {
			up, known_up := presenters.rig_up_from_cli(word)
			if !known_up {
				return usage_error("--up needs auto, keep, -y, +z, -z, +x or -x")
			}
			request.up = up
		}
		if len(bone_edits) > 0 || "template" in parsed.flags || "save-template" in parsed.flags {
			return usage_error("Armature edits need a creature profile or --profile existing.")
		}
	} else {
		request.creature, _ = presenters.rig_creature_from_cli(profile_word)
		if request.creature == .None {
			return usage_error(unknown_word("profile", profile_word, presenters.rig_profile_words(context.temp_allocator), every = true))
		}
		if request.creature == .Existing && request.strip_rig {
			return usage_error("Cannot edit a skeleton and strip it in the same run.")
		}
		for option in ([]string{"up", "pose", "fingers", "centerline", "hand-prior", "joint-volume", "match-height", "drop-extra-bones", "exact"}) {
			if option in parsed.flags {
				return usage_error(fmt.tprintf("--%s is for humanoid reference rigs only", option))
			}
		}
		request.template_path, request.save_template = parsed.flags["template"], parsed.flags["save-template"]
		request.bone_edits = bone_edits[:]
	}
	if fingers, has := parsed.flags["fingers"]; has {
		parts := strings.split(fingers, ",", context.temp_allocator)
		if len(parts) != 2 {
			return usage_error("--fingers needs L,R: a count from 0 to 5 or auto for each hand")
		}
		for part, k in parts {
			side := k == 0 ? domain.Rig_Side.L : domain.Rig_Side.R
			word := strings.trim_space(part)
			if word == "auto" {
				request.fingers[side] = -1
				continue
			}
			n, number := strconv.parse_int(word)
			if !number || n < 0 || n > 5 {
				return usage_error("--fingers needs L,R: a count from 0 to 5 or auto for each hand")
			}
			request.fingers[side] = n
		}
	}
	if x, has := parsed.flags["centerline"]; has {
		value, number := strconv.parse_f32(x)
		if !number {
			return usage_error("--centerline needs a number (centimetres, X)")
		}
		request.centerline = value
	}
	if pose, has := parsed.flags["pose"]; has {
		switch pose {
		case "auto":
			request.pose = .Auto
		case "t":
			request.pose = .T_Pose
		case "a1":
			request.pose = .A_Pose_1
		case "a2":
			request.pose = .A_Pose_2
		case "relaxed":
			request.pose = .Relaxed
		case:
			return usage_error("--pose is auto, t, a1, a2 or relaxed")
		}
	}
	// Exports: one request per file name and folder, with every format it asks.
	exports := make([dynamic]domain.Rig_Export_Request, context.temp_allocator)
	for path in outputs {
		extension := strings.to_lower(filepath.ext(path), context.temp_allocator)
		format: domain.Rig_Export_Format
		switch extension {
		case ".fbx":
			format = .Fbx
		case ".vmdl":
			format = .Vmdl
		case ".gltf":
			format = .Gltf
		case ".glb":
			format = .Glb
		case ".obj":
			format = .Obj
		case:
			return usage_error(fmt.tprintf("--to %s: the rigger writes .vmdl, .fbx, .gltf, .glb and .obj", path))
		}
		directory := filepath.dir(path)
		if directory == "" {
			directory = "."
		}
		stem := filepath.stem(path)
		merged := false
		for &e in exports {
			if e.directory == directory && e.file_name == stem {
				e.formats += {format}
				merged = true
			}
		}
		if !merged {
			append(&exports, domain.Rig_Export_Request{stem, directory, {format}})
		}
	}
	if z_up {
		turned := false
		for e in exports {
			turned ||= e.formats & {.Fbx, .Obj} != {}
		}
		if !turned {
			return usage_error("--z-up is for --to FILE.fbx or FILE.obj")
		}
	}
	// The rig and its texture resolver both read from this directory.
	temp := ""
	defer if temp != "" {os.remove_all(temp)}
	if strings.equal_fold(filepath.ext(request.path), ".gma") {
		issue: os.Error
		temp, issue = os.make_directory_temp("", "toolgun-gmod-*", context.allocator)
		if issue != nil {return failure("Cannot create a temporary folder for this addon.")}
		addon, problem := usecases.gmod_extract(s, request.path, temp, {}, request.engine_path)
		if problem != "" {return failure(problem)}
		// Select from validated archive entries. Never join a user-supplied
		// member path to the temporary directory.
		selected := parsed.flags["model"]
		choices := make([dynamic]string, context.temp_allocator)
		request.path = ""
		for path in addon.model_paths {
			member, _ := strings.replace_all(path[len(addon.directory)+1:], "\\", "/", context.temp_allocator)
			append(&choices, member)
			if strings.equal_fold(member, selected) || selected == "" && len(addon.model_paths) == 1 {
				request.path = path
			}
		}
		if request.path == "" {
			return usage_error(fmt.tprintf("Choose --model from this addon's models: %s", strings.join(choices[:], ", ", context.temp_allocator)))
		}
	} else if "model" in parsed.flags {
		return usage_error("--model selects a member of a .gma addon.")
	}
	domain.rig_cpu_count = os.get_processor_core_count()

	result, run_error := usecases.rig_run(s, request)
	if run_error != "" {
		return failure(run_error)
	}
	w := result.wizard
	defer usecases.rig_close_character(w.character)
	rig := w.rig
	saved := make([dynamic]string, context.temp_allocator)
	missing := make([dynamic]string, context.temp_allocator)
	ragdolls := make([dynamic]string, context.temp_allocator)
	export_error := ""
	engine_path := request.engine_path
	export: for e in exports {
		// All destinations read the same source maps. Report missing paths once.
		files, e_error := usecases.rig_export(s, w.character, rig, e, allow_deformation_errors = allow_deformation_errors, meshopt = meshopt, match_height = match_height, z_up = z_up, missing_textures = len(saved) == 0 ? &missing : nil, engine_path = engine_path)
		if e_error != "" {
			export_error = e_error
			break
		}
		append(&saved, ..files)
		for f in files {
			if !strings.has_suffix(strings.to_lower(f, context.temp_allocator), ".vmdl") {
				continue
			}
			if !no_ragdoll {
				fitted, ragdoll_error := usecases.ragdoll_into_saved(s, f, engine_path)
				if ragdoll_error != "" {
					export_error = fmt.tprintf("%s: the ragdoll: %s", filepath.base(f), ragdoll_error)
					break export
				}
				append(&ragdolls, presenters.rig_ragdoll_text(fitted, filepath.base(f)))
			}
			// After the ragdoll: a chain hangs from the body it gave the
			// bone above.
			if sway_on {
				swayed, sway_error := usecases.sway_into_saved(s, f, engine_path)
				if sway_error != "" {
					export_error = fmt.tprintf("%s: the sway: %s", filepath.base(f), sway_error)
					break export
				}
				if swayed.bones > 0 {
					append(&ragdolls, presenters.rig_sway_text(swayed.swayed, swayed.bones, filepath.base(f)))
				}
			}
		}
	}
	picture, drawn := parsed.flags["picture"]
	if drawn {
		if problem := usecases.rig_picture(s, w, picture); problem != "" {
			return failure(problem)
		}
	}
	_, timing := parsed.flags["timing"]
	if _, as_json := parsed.flags["json"]; as_json {
		fmt.println(rig_json(w, result.timings, saved[:], missing[:], export_error))
	} else {
		print_rig(w, result.timings, timing)
		if len(saved) > 0 {
			if !domain.rig_report_passed(rig.report) {
				fmt.println("  Forced export without passing validation. Check the rig in motion before using it.")
			}
			for path in missing {
				fmt.printfln("  warning  Skipped missing texture: %s", path)
			}
			fmt.println(presenters.rig_saved_text(saved[:], filepath.dir(saved[0])))
			for f in saved {
				fmt.printfln("  %s", f)
			}
		}
		for line in ragdolls {
			fmt.println(line)
		}
		if known && !domain.rig_report_passed(rig.report) {
			if looks, look_error := usecases.rig_looks(s, request.path, engine_path); look_error == "" && !looks.person {
				fmt.println("This does not look like a person: try --profile auto, or the animal's (toolgun rig --help lists them).")
			}
		}
		if drawn {
			fmt.printfln("Picture of the bones: %s", picture)
		}
		if len(exports) == 0 && request.save_template == "" {
			fmt.println("Nothing saved: add --to NEW.vmdl.")
		}
	}
	if export_error != "" {
		return failure(export_error)
	}
	return len(saved) > 0 || domain.rig_report_passed(rig.report) ? EXIT_OK : EXIT_FAILURE
}

@(private = "file")
print_rig :: proc(w: ^domain.Rig_Wizard, t: usecases.Rig_Timings, timing: bool) {
	c := w.character
	vertices := 0
	for m in c.meshes {
		vertices += len(m.vertices)
	}
	summary, _, _ := presenters.rig_report_summary(w.rig.report)
	fmt.println(c.source_path)
	fmt.printfln("  %s, %s vertices, %s", w.profile.name, presenters.thousands(vertices), summary)
	for warning in w.anatomy.warnings {
		fmt.printfln("  note  %s", warning)
	}
	for issue in w.rig.report.issues {
		fmt.printfln("  %s  %s", issue.error ? "error" : presenters.rig_issue_is_note(issue) ? "note" : "warning", issue.message)
	}
	for side in domain.Rig_Side {
		if w.creature != .None {
			break
		}
		fingers := 0
		for f in domain.RIG_FINGERS {
			if domain.rig_anatomy_has(w.anatomy, strings.concatenate({f, side == .L ? "Tip.L" : "Tip.R"}, context.temp_allocator)) {
				fingers += 1
			}
		}
		fmt.printfln("  %s hand: %d fingers", side == .L ? "left" : "right", fingers)
	}
	deforming := 0
	for b in w.rig.bones {
		if b.deform {
			deforming += 1
		}
	}
	fmt.printfln("  %d bones, %d deforming", len(w.rig.bones), deforming)
	if timing {
		fmt.printfln("  import %.2f s, profile %.2f s, body %.2f s, hands %.2f s, rig %.2f s, total %.2f s", t.import_seconds, t.profile_seconds, t.body_seconds, t.hands_seconds, t.rig_seconds, t.total_seconds)
	}
}

// The landmarks, bones, weights summary and validation as JSON.
@(private = "file")
rig_json :: proc(w: ^domain.Rig_Wizard, t: usecases.Rig_Timings, saved, missing: []string, export_error: string) -> string {
	root := make(json.Object)
	root["file"] = json.String(w.character.source_path)
	root["profile"] = json.String(w.profile.name)
	if w.creature != .None {
		root["creature"] = json.String(domain.CREATURE_IDS[w.creature])
		notes := make(json.Array)
		for note in w.anatomy.warnings {
			append(&notes, json.String(note))
		}
		root["notes"] = notes
	}
	root["passed"] = json.Boolean(domain.rig_report_passed(w.rig.report))
	root["pose"] = json.String(fmt.tprint(w.anatomy.pose))
	root["centerline"] = json.Float(w.anatomy.symmetry_plane_x)
	points := make(json.Array)
	for p in w.anatomy.points {
		o := make(json.Object)
		o["role"] = json.String(p.role)
		o["position"] = json_array(json.Float(p.position.x), json.Float(p.position.y), json.Float(p.position.z))
		o["confidence"] = json.Float(p.confidence)
		o["corrected"] = json.Boolean(p.corrected)
		append(&points, o)
	}
	root["landmarks"] = points
	bones := make(json.Array)
	for b in w.rig.bones {
		o := make(json.Object)
		o["name"] = json.String(b.name)
		o["role"] = json.String(b.role)
		o["parent"] = json.Integer(b.parent)
		o["position"] = json_array(json.Float(b.position.x), json.Float(b.position.y), json.Float(b.position.z))
		o["rotation"] = json_array(json.Float(b.rotation.x), json.Float(b.rotation.y), json.Float(b.rotation.z), json.Float(b.rotation.w))
		o["deform"] = json.Boolean(b.deform)
		append(&bones, o)
	}
	root["bones"] = bones
	issues := make(json.Array)
	for i in w.rig.report.issues {
		o := make(json.Object)
		o["code"] = json.String(i.code)
		o["message"] = json.String(i.message)
		o["error"] = json.Boolean(i.error)
		o["role"] = json.String(i.role)
		append(&issues, o)
	}
	root["issues"] = issues
	stress := make(json.Array)
	for r in w.rig.report.stress_tests {
		o := make(json.Object)
		o["pose"] = json.String(r.pose)
		o["role"] = json.String(r.role)
		o["maximum_stretch"] = json.Float(r.maximum_stretch)
		o["minimum_area_ratio"] = json.Float(r.minimum_area_ratio)
		o["reversed_triangles"] = json.Integer(r.reversed_triangles)
		append(&stress, o)
	}
	root["stress_tests"] = stress
	timings := make(json.Object)
	timings["import"] = json.Float(t.import_seconds)
	timings["profile"] = json.Float(t.profile_seconds)
	timings["body"] = json.Float(t.body_seconds)
	timings["hands"] = json.Float(t.hands_seconds)
	timings["rig"] = json.Float(t.rig_seconds)
	timings["total"] = json.Float(t.total_seconds)
	root["seconds"] = timings
	files := make(json.Array)
	for f in saved {
		append(&files, json.String(f))
	}
	root["saved"] = files
	if len(missing) > 0 {
		paths := make(json.Array)
		for path in missing {
			append(&paths, json.String(path))
		}
		root["missing_textures"] = paths
	}
	if export_error != "" {
		root["save_error"] = json.String(export_error)
	}
	data, _ := json.marshal(json.Value(root), {pretty = true, use_spaces = true, spaces = 2}, context.temp_allocator)
	return string(data)
}

@(private = "file")
json_array :: proc(values: ..json.Value) -> json.Array {
	out := make(json.Array, 0, len(values))
	append(&out, ..values)
	return out
}
