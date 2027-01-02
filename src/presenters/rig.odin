package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../usecases"

// The rigger's words, shared by `toolgun rig` and the Rigger window, so both
// name a profile, a point, a problem and a result the same way.

// A profile's name as the window lists it, its name on the command line and
// what it is.
Rig_Profile_Info :: struct {
	name:    string,
	cli:     string,
	summary: string,
}

RIG_PROFILES := [domain.Rig_Profile_Kind]Rig_Profile_Info {
	.Citizen = {
		name = "Citizen (Complete)",
		cli = "citizen",
		summary = "The classic Citizen skeleton with its controls, twists and correctives. Four fingers.",
	},
	.Human_Male = {
		name = "Human Citizen Male (Complete)",
		cli = "human-male",
		summary = "The Human Citizen skeleton from the male reference. Five fingers.",
	},
	.Human_Female = {
		name = "Human Citizen Female (Complete)",
		cli = "human-female",
		summary = "The Human Citizen skeleton from the female reference. Five fingers.",
	},
}

// The profile a command-line name stands for.
rig_profile_from_cli :: proc(name: string) -> (kind: domain.Rig_Profile_Kind, ok: bool) {
	for info, k in RIG_PROFILES {
		if strings.equal_fold(info.cli, name) {
			return k, true
		}
	}
	return {}, false
}

// Every name --profile takes.
rig_profile_words :: proc(allocator := context.allocator) -> []string {
	words := make([dynamic]string, allocator)
	for info in RIG_PROFILES {
		append(&words, info.cli)
	}
	for id in domain.CREATURE_IDS {
		if id != "" {
			append(&words, id)
		}
	}
	return words[:]
}

rig_creature_label :: proc(kind: domain.Creature_Kind) -> string {
	if kind == .None {
		return "Human"
	}
	name := domain.CREATURE_NAMES[kind]
	return name != "" ? name : domain.CREATURE_IDS[kind]
}

rig_creature_from_cli :: proc(name: string) -> (kind: domain.Creature_Kind, ok: bool) {
	trimmed := strings.trim_space(name)
	if strings.equal_fold(trimmed, "human") || strings.equal_fold(trimmed, "none") {
		return .None, true
	}
	for id, k in domain.CREATURE_IDS {
		if id != "" && strings.equal_fold(id, trimmed) {
			return k, true
		}
	}
	return {}, false
}

rig_facing_label :: proc(facing: domain.Creature_Facing) -> string {
	switch facing {
	case .Auto:
		return "Auto"
	case .Pos_Z:
		return "+Z"
	case .Neg_Z:
		return "-Z"
	case .Pos_X:
		return "+X"
	case .Neg_X:
		return "-X"
	}
	return "Auto"
}

rig_up_label :: proc(up: domain.Rig_Up) -> string {
	switch up {
	case .Auto:
		return "Detect automatically"
	case .Keep:
		return "Leave as it is (+Y is up)"
	case .Neg_Y:
		return "-Y is up"
	case .Pos_Z:
		return "+Z is up"
	case .Neg_Z:
		return "-Z is up"
	case .Pos_X:
		return "+X is up"
	case .Neg_X:
		return "-X is up"
	}
	return ""
}

rig_up_from_cli :: proc(name: string) -> (up: domain.Rig_Up, ok: bool) {
	if strings.equal_fold(strings.trim_space(name), "+y") {
		return .Keep, true
	}
	for id, one in domain.RIG_UP_IDS {
		if strings.equal_fold(id, strings.trim_space(name)) {
			return one, true
		}
	}
	return
}

rig_facing_from_cli :: proc(name: string) -> (facing: domain.Creature_Facing, ok: bool) {
	trimmed := strings.trim_space(name)
	for id, f in domain.CREATURE_FACING_IDS {
		if strings.equal_fold(id, trimmed) {
			return f, true
		}
	}
	return {}, false
}

Rig_Format_Info :: struct {
	name:      string,
	extension: string,
	// What the format leaves out, "" when it keeps the whole rig.
	note:      string,
}

// The formats a rig is written in, as the window lists them.
RIG_FORMATS := [domain.Rig_Export_Format]Rig_Format_Info {
	.Fbx  = {name = "FBX", extension = ".fbx"},
	.Vmdl = {name = "VMDL", extension = ".vmdl", note = "with the s&box constraints"},
	.Gltf = {name = "glTF", extension = ".gltf"},
	.Glb  = {name = "GLB", extension = ".glb"},
	.Obj  = {name = "OBJ", extension = ".obj", note = "mesh and materials only"},
}

// The poses the rig is previewed in.
Rig_Preview_Pose :: enum {
	Original,
	T_Pose,
	A_Pose_30,
	A_Pose_45,
	Test_Pose,
}

RIG_PREVIEW_POSES := [Rig_Preview_Pose]string {
	.Original  = "Original",
	.T_Pose    = "T pose",
	.A_Pose_30 = "A pose 30°",
	.A_Pose_45 = "A pose 45°",
	.Test_Pose = "Test pose",
}

// The library's pose for a preview pose.
rig_preview_character_pose :: proc(pose: Rig_Preview_Pose) -> domain.Rig_Character_Pose {
	switch pose {
	case .Original, .Test_Pose:
		return .Auto
	case .T_Pose:
		return .T_Pose
	case .A_Pose_30:
		return .A_Pose_1
	case .A_Pose_45:
		return .A_Pose_2
	}
	return .Auto
}

// A point with a confidence under this is one to check.
RIG_CHECK_CONFIDENCE :: f32(0.35)

Rig_Point_Status :: enum {
	Detected,
	Check,
	Adjusted,
}

RIG_POINT_STATUS_WORDS := [Rig_Point_Status]string {
	.Detected = "Detected",
	.Check    = "Check position",
	.Adjusted = "Adjusted",
}

rig_point_status :: proc(point: domain.Rig_Landmark) -> Rig_Point_Status {
	switch {
	case point.corrected:
		return .Adjusted
	case point.confidence < RIG_CHECK_CONFIDENCE:
		return .Check
	}
	return .Detected
}

// A role's side, "" for the trunk.
rig_role_side :: proc(role: string) -> (base: string, side: string) {
	if strings.has_suffix(role, ".L") || strings.has_suffix(role, ".R") {
		return role[:len(role) - 2], role[len(role) - 1:]
	}
	return role, ""
}

// Whether a role is a finger's point or bone (Thumb1.L, IndexTip.R).
rig_role_is_finger :: proc(role: string) -> bool {
	base, side := rig_role_side(role)
	if side == "" {
		return false
	}
	for finger in domain.RIG_FINGERS {
		if strings.has_prefix(base, finger) {
			return true
		}
	}
	return false
}

// Whether a point belongs to the hands step: a finger's.
rig_role_is_hand_point :: proc(role: string) -> bool {
	return rig_role_is_finger(role)
}

// A role in words: "Left upper arm", "Right index 2", "Index tip"; a
// reference helper by its bone name.
rig_role_label :: proc(role: string) -> string {
	if role == "" {
		return ""
	}
	if strings.has_prefix(role, "Reference:") {
		return role[len("Reference:"):]
	}
	if strings.has_prefix(role, domain.RIG_EXTRA_PREFIX) {
		return role[len(domain.RIG_EXTRA_PREFIX):]
	}
	base, side := rig_role_side(role)
	if strings.contains_any(base, "_:.") {
		return role
	}
	words: string
	switch base {
	case "SpineLower":
		words = "lower spine"
	case "SpineMid":
		words = "middle spine"
	case "UpperArm":
		words = "upper arm"
	case "LowerArm":
		words = "forearm"
	case "UpperLeg":
		words = "thigh"
	case "LowerLeg":
		words = "shin"
	case:
		b := strings.builder_make(context.temp_allocator)
		for c, i in base {
			switch {
			case c >= 'A' && c <= 'Z':
				if i > 0 {
					strings.write_byte(&b, ' ')
				}
				strings.write_rune(&b, c + ('a' - 'A'))
			case c >= '0' && c <= '9':
				if i > 0 && !(base[i - 1] >= '0' && base[i - 1] <= '9') {
					strings.write_byte(&b, ' ')
				}
				strings.write_rune(&b, c)
			case:
				strings.write_rune(&b, c)
			}
		}
		words = strings.to_string(b)
	}
	switch side {
	case "L":
		return fmt.tprintf("Left %s", words)
	case "R":
		return fmt.tprintf("Right %s", words)
	}
	if len(words) == 0 {
		return role
	}
	return fmt.tprintf("%c%s", words[0] - ('a' - 'A') if words[0] >= 'a' && words[0] <= 'z' else words[0], words[1:])
}

// The part of the body a role moves, for its colour in the preview.
rig_role_group :: proc(role: string) -> Role_Group {
	if strings.has_prefix(role, "Reference:") {
		return reference_group(role[len("Reference:"):])
	}
	if strings.has_prefix(role, domain.RIG_EXTRA_PREFIX) {
		return .Extra
	}
	base, side := rig_role_side(role)
	if side == "" {
		return creature_role_group(role)
	}
	leg := base == "UpperLeg" || base == "LowerLeg" || base == "Foot" || base == "Toe"
	switch {
	case side == "L" && leg:
		return .Left_Leg
	case side == "L":
		return .Left_Arm
	case leg:
		return .Right_Leg
	}
	return .Right_Arm
}

@(private = "file")
creature_role_group :: proc(role: string) -> Role_Group {
	lower := strings.to_lower(role, context.temp_allocator)
	side := ""
	leg := false
	arm := false
	start := 0
	for i := 0; i <= len(lower); i += 1 {
		if i < len(lower) && lower[i] != '_' && lower[i] != '.' && lower[i] != '-' && lower[i] != ' ' {
			continue
		}
		part := lower[start:i]
		start = i + 1
		switch part {
		case "l", "left":
			side = "l"
		case "r", "right":
			side = "r"
		case "fl":
			side = "l"
			arm = true
		case "fr":
			side = "r"
			arm = true
		case "bl", "rl":
			side = "l"
			leg = true
		case "br", "rr":
			side = "r"
			leg = true
		case "leg", "hind", "rear", "back", "thigh", "shin", "calf", "knee", "ankle", "foot", "toe", "paw", "hoof":
			leg = true
		case "arm", "wing", "front", "fore", "shoulder", "elbow", "hand", "wrist", "fin":
			arm = true
		}
	}
	if side == "" {
		return .Trunk
	}
	if !leg && !arm {
		leg = strings.contains(lower, "leg") || strings.contains(lower, "hind") || strings.contains(lower, "foot") || strings.contains(lower, "paw") || strings.contains(lower, "hoof") || strings.contains(lower, "toe")
	}
	switch {
	case side == "l" && leg:
		return .Left_Leg
	case side == "l":
		return .Left_Arm
	case leg:
		return .Right_Leg
	}
	return .Right_Arm
}

// What the rigger is doing, as the window's busy line and the CLI say it:
// "Skinning: 14 of 58 bones"; "" while it says nothing.
rig_stage_text :: proc(stage: domain.Rig_Stage, done, total: int) -> string {
	counted :: proc(what: string, done, total: int, unit: string) -> string {
		if total <= 0 {
			return fmt.tprintf("%s…", what)
		}
		return fmt.tprintf("%s: %d of %s", what, min(done, total), plural(total, unit, strings.concatenate({unit, "s"}, context.temp_allocator)))
	}
	switch stage {
	case .Idle:
		return ""
	case .Import:
		return "Reading the file…"
	case .Body:
		return "Detecting the body points…"
	case .Hands:
		return counted("Detecting the hands", done, total, "hand")
	case .Skinning:
		return counted("Skinning", done, total, "bone")
	case .Heat:
		return counted("Weighting by heat diffusion", done, total, "bone")
	case .Validation:
		return counted("Bending the joints through stress poses", done, total, "pose")
	case .Repair:
		return "Repairing the weights…"
	case .Proxy:
		return "Simplifying the dense mesh…"
	case .Transfer:
		return "Carrying the weights to the full mesh…"
	}
	return ""
}

// A reference rig's helper (arm_upper_L_twist0, leg_knee_helper_R) by the
// s&box names: its side from _L or _R, a leg's from leg, ankle or ball.
@(private = "file")
reference_group :: proc(name: string) -> Role_Group {
	lower := strings.to_lower(name, context.temp_allocator)
	side := ""
	for part in strings.split(lower, "_", context.temp_allocator) {
		if part == "l" || part == "r" {
			side = part
		}
	}
	if side == "" {
		return .Trunk
	}
	leg := strings.has_prefix(lower, "leg") || strings.has_prefix(lower, "ankle") || strings.has_prefix(lower, "ball") || strings.has_prefix(lower, "knee") || strings.has_prefix(lower, "foot")
	switch {
	case side == "l" && leg:
		return .Left_Leg
	case side == "l":
		return .Left_Arm
	case leg:
		return .Right_Leg
	}
	return .Right_Arm
}

// "1 error, 2 warnings", as `toolgun rig` sums a validation up; "No problems
// found" when there are none.
rig_report_summary :: proc(report: domain.Rig_Validation_Report) -> (text: string, errors, warnings: int) {
	for issue in report.issues {
		if issue.error {
			errors += 1
		} else if !rig_issue_is_note(issue) {
			warnings += 1
		}
	}
	if errors == 0 && warnings == 0 {
		return "No problems found", 0, 0
	}
	return fmt.tprintf("%s, %s", plural(errors, "error", "errors"), plural(warnings, "warning", "warnings")), errors, warnings
}

// Skin choices and fit results are informational, not warnings.
rig_issue_is_note :: proc(issue: domain.Rig_Validation_Issue) -> bool {
	return !issue.error && (issue.code == "source-skin" || issue.code == "extra-bones" || issue.code == "joint-volume")
}

// Why a rig cannot be saved, "" when it can.
rig_save_blocked :: proc(report: domain.Rig_Validation_Report) -> string {
	_, errors, _ := rig_report_summary(report)
	if errors > 0 {
		return fmt.tprintf("Saving is blocked: %s %s", plural(errors, "error", "errors"), errors == 1 ? "remains" : "remain")
	}
	if len(report.stress_tests) == 0 && !report.authored {
		return "Saving is blocked: the rig was not tried in any pose"
	}
	return ""
}

// What to do about errors, under the summary.
RIG_ERRORS_NEXT :: "Move the points at the joints named above, then make it again."

// "12,400": a count with its thousands grouped (rule WD7).
thousands :: proc(n: int) -> string {
	digits := fmt.tprintf("%d", abs(n))
	b := strings.builder_make(context.temp_allocator)
	if n < 0 {
		strings.write_byte(&b, '-')
	}
	for c, i in digits {
		if i > 0 && (len(digits) - i) % 3 == 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_rune(&b, c)
	}
	return strings.to_string(b)
}

// A character in one line: "12,400 vertices, 2 meshes, T pose".
rig_character_text :: proc(character: domain.Rig_Character, pose: domain.Rig_Character_Pose) -> string {
	vertices := 0
	for mesh in character.meshes {
		vertices += len(mesh.vertices)
	}
	text := fmt.tprintf("%s vertices, %s", thousands(vertices), plural(len(character.meshes), "mesh", "meshes"))
	switch pose {
	case .T_Pose:
		text = fmt.tprintf("%s, T pose", text)
	case .A_Pose_1, .A_Pose_2:
		text = fmt.tprintf("%s, A pose", text)
	case .Relaxed:
		text = fmt.tprintf("%s, arms down", text)
	case .Auto, .Unknown:
	}
	return text
}

// What the rig command is given: the file, the profile, the fingers per hand
// (-1 for detected), the centerline and points moved by hand, and the files
// to write.
Rig_Command :: struct {
	path:       string,
	profile:    domain.Rig_Profile_Kind,
	creature:   domain.Creature_Kind,
	facing:     domain.Creature_Facing,
	up:         domain.Rig_Up,
	template_path: string,
	bone_edits: []domain.Rig_Bone_Edit,
	fingers:    [domain.Rig_Side]int,
	centerline: Maybe(f32),
	points:     []domain.Rig_Landmark,
	attachments: []domain.Rig_Attachment,
	outputs:    []string,
	hand_prior: bool,
	// The Save step's Ragdoll and hitboxes switched off.
	no_ragdoll: bool,
	// Its Sway for loose bones switched on.
	sway:       bool,
	allow_deformation_errors: bool,
	strip_rig, drop_extras, new_skin, joint_volume: bool,
	meshopt, match_height, z_up: bool,
}

// Centimetres to two places, never "-0.00".
@(private = "file")
cm :: proc(x: f32) -> string {
	return fmt.tprintf("%.2f", abs(x) < 0.005 ? 0 : x)
}

// The `toolgun rig` command that does what the window does (rule CL5).
rig_command :: proc(c: Rig_Command) -> string {
	args := make([dynamic]string, 0, 8 + len(c.points) * 2 + len(c.outputs) * 2, context.temp_allocator)
	if c.creature != .None {
		append(&args, "rig", c.path, "--profile", domain.CREATURE_IDS[c.creature])
		if c.facing != .Auto {
			append(&args, "--facing", domain.CREATURE_FACING_IDS[c.facing])
		}
		if c.template_path != "" {
			append(&args, "--template", c.template_path)
		}
		for edit in c.bone_edits {
			append(&args, edit.remove ? "--remove-bone" : "--add-bone", edit.value)
		}
	} else {
		append(&args, "rig", c.path, "--profile", RIG_PROFILES[c.profile].cli)
		if c.up != .Auto {
			append(&args, "--up", domain.RIG_UP_IDS[c.up])
		}
		if c.facing != .Auto {
			append(&args, "--facing", domain.CREATURE_FACING_IDS[c.facing])
		}
		if c.fingers != {.L = -1, .R = -1} {
			count :: proc(n: int) -> string {
				return n < 0 ? "auto" : fmt.tprintf("%d", n)
			}
			append(&args, "--fingers", fmt.tprintf("%s,%s", count(c.fingers[.L]), count(c.fingers[.R])))
		}
		if x, ok := c.centerline.?; ok {
			append(&args, "--centerline", cm(x))
		}
	}
	for p in c.points {
		if p.corrected {
			append(&args, "--point", fmt.tprintf("%s=%s,%s,%s", p.role, cm(p.position.x), cm(p.position.y), cm(p.position.z)))
		}
	}
	for fix in c.attachments {
		p := fix.part
		slot := p.material < 0 ? "" : fmt.tprintf(":%d", p.material + 1)
		d := fix.offset
		offset := d == {} ? "" : fmt.tprintf("@%v,%v,%v", d.x, d.y, d.z)
		append(&args, "--attach", fmt.tprintf("%d%s%s=%s", p.mesh + 1, slot, offset, fix.role))
	}
	if c.creature == .None && c.hand_prior {
		append(&args, "--hand-prior")
	}
	for path in c.outputs {
		append(&args, "--to", path)
	}
	if c.no_ragdoll {
		append(&args, "--no-ragdoll")
	}
	if c.sway {
		append(&args, "--sway")
	}
	if c.allow_deformation_errors {
		append(&args, "--allow-deformation-errors")
	}
	if c.meshopt {
		append(&args, "--meshopt")
	}
	if c.creature == .None && c.match_height {
		append(&args, "--match-height")
	}
	if c.z_up {
		append(&args, "--z-up")
	}
	if c.creature == .None && c.strip_rig {
		append(&args, "--strip-rig")
	}
	if c.creature == .None && c.drop_extras {
		append(&args, "--drop-extra-bones")
	}
	if c.creature == .None && c.new_skin {
		append(&args, "--new-skin")
	}
	if c.creature == .None && c.joint_volume {
		append(&args, "--joint-volume")
	}
	return toolgun_command(..args[:])
}

gmod_extracted :: proc(result: usecases.Gmod_Extract_Result) -> string {
	if result.converted == 0 {return fmt.tprintf("Extracted %s to %s.", plural(result.files, "file", "files"), result.directory)}
	return fmt.tprintf("Extracted %s to %s. Converted %d of %s.", plural(result.files, "file", "files"), result.directory, result.converted, plural(result.models, "model", "models"))
}

gmod_result :: proc(count: int, path: string) -> string {
	if count == 0 {return "Already compatible. No override needed or written."}
	return fmt.tprintf("Saved %s in %s. Keep the original addon installed.", plural(count, "geometry override", "geometry overrides"), path)
}

// "Saved 4 files in /m": what a save wrote.
rig_saved_text :: proc(files: []string, folder: string) -> string {
	return fmt.tprintf("Saved %s in %s", plural(len(files), "file", "files"), folder)
}

// "Sway in fox.vmdl: 113 bones in 31 chains": what the Save step's sway wrote.
rig_sway_text :: proc(chains, bones: int, file: string) -> string {
	return fmt.tprintf("Sway in %s: %s in %s", file, plural(bones, "bone", "bones"), plural(chains, "loose part", "loose parts"))
}

// "Ragdoll in michelle.vmdl: 16 bodies, 15 joints, 18 hitboxes, 83.3 kg":
// what the Save step's ragdoll wrote.
rig_ragdoll_text :: proc(r: domain.Ragdoll, file: string) -> string {
	return fmt.tprintf("Ragdoll in %s: %s, %s, %s, %.1f kg", file, plural(len(r.bodies), "body", "bodies"), plural(len(r.joints), "joint", "joints"), plural(len(r.hitboxes), "hitbox", "hitboxes"), r.total_mass)
}
