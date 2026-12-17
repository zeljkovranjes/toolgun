package presenters

import "core:fmt"
import "core:slice"
import "core:strings"

import "../domain"
import "../usecases"

// The steps a run of passes went through, for the retargeter's header:
// "Step 1 · Baseline", or "Steps 1–5 · Penetration pass" up to the last.
retarget_steps_text :: proc(passes: bit_set[domain.Retarget_Pass]) -> string {
	step_of := [domain.Retarget_Pass]int {
		.Baseline      = 1,
		.Reach         = 1,
		.Egocentric    = 1,
		.Foot_Contacts = 2,
		.Contacts      = 4,
		.Penetration   = 5,
		.Patch_Match   = 6,
		.Final_Check   = 0,
	}
	last := 1
	for pass in passes {
		last = max(last, step_of[pass])
	}
	if last == 1 {
		return fmt.tprintf("Step 1 · %s", RETARGET_STEP_NAMES[1])
	}
	return fmt.tprintf("Steps 1–%d · %s", last, RETARGET_STEP_NAMES[last])
}

RETARGET_STEP_NAMES := [7]string {
	"Bone mapping",
	"Baseline",
	"Foot contacts",
	"Sphere proxies",
	"Contact terms",
	"Penetration pass",
	"Patch matching",
}

// A threshold or weight of the retargeter, as the options panel lists it.
Retarget_Option :: struct {
	step:  int,
	label: string,
	value: string,
	help:  string,
}

// Every threshold and weight of the spec, grouped by the step that uses it.
RETARGET_OPTIONS := [?]Retarget_Option {
	{3, "Spheres", "40 (8 torso, 8 per limb)", "Proxies tied to bones, same layout on both rigs"},
	{3, "Pair distance", "10% of height", "Sphere pairs closer than this keep their offset"},
	{3, "Solver iterations", "8", "Bone-length-preserving projection passes"},
	{3, "Skip penetrating pairs", "On", "Pairs that already penetrate in the source are left alone"},
	{3, "Mesh sensors", "Off (4x4 rays, 18 bones)", "Place proxies by casting rays from each bone onto the mesh"},
	{3, "Near/far pair mix", "50%", "Share of near pairs among the compared sensor pairs"},
	{4, "Ground band", "5% of height", "Height-above-ground term acts within this band"},
	{4, "Sliding band", "15% of height", "Horizontal-sliding term acts within this band"},
	{4, "Ground weight", "1.0", ""},
	{4, "Sliding weight", "1.0", ""},
	{4, "Repulsion weight", "0.5", "Pushes limb vertices out of the body"},
	{4, "Attraction weight", "0.25", "Pulls near-contacts back in"},
	{5, "Penetration pass", "Off", "Per frame, nudge joints out of remaining limb-torso penetration"},
	{5, "Stay-close weight", "1.0", "How strongly the pass keeps to its input"},
	{5, "Smoothing weight", "0.5", "Temporal smoothing of the nudges"},
	{5, "Sampled vertices", "512", "Vertices tested per frame"},
}

// What an export can do, from humanoid-retargeter's feature list, with the
// step that builds it; the ones built say which option they are.
Retarget_Feature :: struct {
	step:   int,
	label:  string,
	help:   string,
	option: Export_Feature,
}

Export_Feature :: enum u8 {
	// Listed, not built yet.
	None,
	Mirror,
	Additive,
}

RETARGET_EXPORT_FEATURES := [?]Retarget_Feature {
	{1, "Root motion", "Keep as authored, strip (in place) or extract", .None},
	{1, "Looping", "From the source, or forced on or off", .None},
	{1, "Sample rate", "Resample clips to 30 fps on import", .None},
	{1, "IK helper bones", "Baked the way the stock Citizen clips drive them, so the default animgraph works", .None},
	{1, "Replace existing animations", "Swap chosen clips of the output VMDL for retargeted ones", .None},
	{1, "AnimGraph2 Citizen model", "Create a Citizen animation model and replace stock clips on AnimGraph2", .None},
	{1, "Mirrored variants (_mirror)", "Also write a left/right-mirrored twin of every clip (Mirror under the preview does one clip)", .Mirror},
	{1, "Additive variants (_delta)", "Also write <clip>_delta: the clip minus a reference pose, as stock delta clips are", .Additive},
	{1, "Trim", "Cut a frame range out or keep only it, with undo, redo and restore, from Trim… under the preview; travel stays continuous across cuts", .None},
}

// The reference an additive variant subtracts, as the Export tab offers it.
ADDITIVE_REFERENCE_NAMES := [?]string{"First frame", "Rest pose", "Clip frame"}

// A verdict as a heading: "Compatible with losses".
verdict_word :: proc(verdict: domain.Verdict) -> string {
	return sentence(domain.verdict_name(verdict))
}

rig_kind_word :: proc(kind: domain.Rig_Kind) -> string {
	return sentence(rig_kind_name(kind))
}

// Words with their first letter in capitals, as a label starts.
sentence :: proc(words: string) -> string {
	if words == "" || words[0] < 'a' || words[0] > 'z' {
		return words
	}
	return strings.concatenate({strings.to_upper(words[:1], context.temp_allocator), words[1:]}, context.temp_allocator)
}

// The part of the body a role moves, which the preview colours bones by.
Role_Group :: enum {
	Trunk,
	Left_Arm,
	Right_Arm,
	Left_Leg,
	Right_Leg,
	// A file's own bones beyond the humanoid: a tail, hair, a skirt.
	Extra,
}

ROLE_GROUP_NAMES := [Role_Group]string {
	.Trunk     = "Trunk",
	.Left_Arm  = "Left arm",
	.Right_Arm = "Right arm",
	.Left_Leg  = "Left leg",
	.Right_Leg = "Right leg",
	.Extra     = "Extra bones",
}

role_group :: proc(role: domain.Role) -> Role_Group {
	switch role {
	case .Hips, .Spine_1, .Spine_2, .Spine_3, .Neck, .Head:
		return .Trunk
	case .Clavicle_L, .Upper_Arm_L, .Forearm_L, .Hand_L:
		return .Left_Arm
	case .Clavicle_R, .Upper_Arm_R, .Forearm_R, .Hand_R:
		return .Right_Arm
	case .Thigh_L, .Calf_L, .Foot_L, .Toe_L:
		return .Left_Leg
	case .Thigh_R, .Calf_R, .Foot_R, .Toe_R:
		return .Right_Leg
	case .Thumb_1_L ..= .Pinky_3_L:
		return .Left_Arm
	case .Thumb_1_R ..= .Pinky_3_R:
		return .Right_Arm
	}
	return .Trunk
}

// A role as people read it: "Upper arm L", "Spine 1".
role_label :: proc(role: domain.Role) -> string {
	name := domain.ROLE_NAMES[role]
	b := strings.builder_make(0, len(name), context.temp_allocator)
	for i := 0; i < len(name); i += 1 {
		c := name[i]
		first_or_side := i == 0 || i == len(name) - 1 && name[i - 1] == '_'
		switch {
		case c == '_':
			strings.write_byte(&b, ' ')
		case first_or_side && c >= 'a' && c <= 'z':
			strings.write_byte(&b, c - 'a' + 'A')
		case:
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

// How sure a mapping is of a role, as a word that does not need colour.
confidence_text :: proc(mapping: domain.Bone_Mapping, role: domain.Role) -> string {
	if mapping.bones[role] < 0 {
		// Surely absent: the rig has no such bone.
		return mapping.confidence[role] >= 1 ? "none" : ""
	}
	return fmt.tprintf("%d%%", int(mapping.confidence[role] * 100 + 0.5))
}

// How many core roles and fingers a mapping fills.
mapping_counts :: proc(mapping: domain.Bone_Mapping) -> (core, core_total, fingers, fingers_total: int) {
	for bone, role in mapping.bones {
		if domain.role_is_core(role) {
			core_total += 1
			core += bone >= 0 ? 1 : 0
		} else {
			fingers_total += 1
			fingers += bone >= 0 ? 1 : 0
		}
	}
	return
}

// One line about a file the retargeter opened: its format, bones, clips and
// mesh.
retarget_source_text :: proc(source: usecases.Retarget_Source) -> string {
	triangles := 0
	for mesh in source.meshes {
		triangles += len(mesh.indices) / 3
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s · %s", format_name(source.kind), plural(len(source.skeleton.bones), "bone", "bones"))
	if len(source.clips) > 0 {
		fmt.sbprintf(&b, " · %s", plural(len(source.clips), "clip", "clips"))
	}
	if triangles > 0 {
		fmt.sbprintf(&b, " · %s", plural(triangles, "triangle", "triangles"))
	}
	if len(source.images) > 0 {
		fmt.sbprintf(&b, " · %s", plural(len(source.images), "texture", "textures"))
	}
	return strings.to_string(b)
}

clip_markup_text :: proc(from: usecases.Clip_Source) -> string {
	if len(from.footsteps) == 0 {
		return from.additive ? "Additive" : ""
	}
	return fmt.tprintf("%s%d %s", from.additive ? "Additive · " : "", len(from.footsteps), len(from.footsteps) == 1 ? "footstep" : "footsteps")
}

// A clip's length; a file that does not say until the clip loads shows that.
clip_text :: proc(clip: usecases.Clip_Info) -> string {
	if clip.frames <= 0 {
		return "length known once loaded"
	}
	if clip.fps <= 0 {
		return plural(clip.frames, "frame", "frames")
	}
	return fmt.tprintf("%s · %g fps · %.1f s", plural(clip.frames, "frame", "frames"), clip.fps, f32(clip.frames) / clip.fps)
}

// Chain bones as "first … last (n)", short enough for a table cell.
chain_span :: proc(skeleton: domain.Skeleton, chain: domain.Chain) -> string {
	if len(chain.bones) == 0 {
		return "none"
	}
	first := skeleton.bones[chain.bones[0]].name
	if len(chain.bones) == 1 {
		return first
	}
	last := skeleton.bones[chain.bones[len(chain.bones) - 1]].name
	return fmt.tprintf("%s … %s (%d)", first, last, len(chain.bones))
}

// ---- retargeting options as words ---------------------------------------------

// The pipeline's passes as the Options tab lists them.
RETARGET_PASS_LABELS := [domain.Retarget_Pass]string {
	.Baseline      = "1 · Baseline",
	.Reach         = "1b · Limb reach (toyxyz)",
	.Egocentric    = "1c · Egocentric arm mapping (Molla et al.)",
	.Foot_Contacts = "2 · Foot contacts",
	.Contacts      = "3-4 · Sphere proxies and contact terms",
	.Patch_Match   = "6 · Patch matching, when the bodies differ",
	.Penetration   = "5 · Penetration pass",
	.Final_Check   = "Final check (zero penetration)",
}

// The pipeline's passes as the CLI names them.
RETARGET_PASS_NAMES := [domain.Retarget_Pass]string {
	.Baseline      = "baseline",
	.Reach         = "reach",
	.Egocentric    = "egocentric",
	.Foot_Contacts = "contacts",
	.Contacts      = "proxies",
	.Patch_Match   = "patch",
	.Penetration   = "penetration",
	.Final_Check   = "check",
}

REFERENCE_NAMES := [domain.Reference_Pose]string {
	.Auto     = "auto",
	.T        = "t",
	.A        = "a",
	.Own_Rest = "rest",
}

NATURAL_NAMES := [domain.Natural_Part]string {
	.Shoulders = "shoulders",
	.Neck      = "neck",
	.Head      = "head",
	.Feet      = "feet",
}

TWIST_NAMES := [domain.Twist_Mode]string {
	.Regenerate_Missing = "missing",
	.Regenerate_All     = "all",
	.Follow             = "follow",
}

// A comma-separated list of names as a set of the enum they name; "none" for
// the empty set. bad is the first name not known.
names_to_set :: proc(text: string, names: [$E]string) -> (set: bit_set[E], bad: string) {
	if strings.trim_space(text) == "none" {
		return {}, ""
	}
	for item in strings.split(text, ",", context.temp_allocator) {
		word := strings.trim_space(item)
		found := false
		for name, e in names {
			if strings.equal_fold(name, word) {
				set += {e}
				found = true
			}
		}
		if !found {
			return set, word
		}
	}
	return set, ""
}

name_to_enum :: proc(text: string, names: [$E]string) -> (value: E, ok: bool) {
	for name, e in names {
		if strings.equal_fold(name, strings.trim_space(text)) {
			return e, true
		}
	}
	return {}, false
}

// A set as the comma-separated names of its members, "none" when empty.
set_text :: proc(set: bit_set[$E], names: [E]string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for name, e in names {
		if e in set {
			if strings.builder_len(b) > 0 {
				strings.write_string(&b, ",")
			}
			strings.write_string(&b, name)
		}
	}
	return strings.builder_len(b) > 0 ? strings.to_string(b) : "none"
}

// How the baseline posed the target, in one line.
baseline_text :: proc(r: domain.Baseline_Report) -> string {
	reference := "own rests"
	#partial switch r.reference {
	case .T:
		reference = "T pose"
	case .A:
		reference = "A pose"
	}
	return fmt.tprintf("aligned to %s, %s, root x%.3f; bones: %d by role, %d spine (%d from %d), %d by name, %d twist, %d at rest", reference, proportion_trick_text(r.proportion_trick, r.natural), r.root_scale, r.by_role, r.spine, r.target_spine, r.source_spine, r.by_name, r.twist, r.at_rest)
}

// "proportion trick: on (shoulders, neck, head, feet)", or "proportion trick: off".
proportion_trick_text :: proc(on: bool, parts: bit_set[domain.Natural_Part]) -> string {
	if !on {
		return "proportion trick: off"
	}
	names := make([dynamic]string, context.temp_allocator)
	for name, part in NATURAL_NAMES {
		if part in parts {
			append(&names, name)
		}
	}
	return fmt.tprintf("proportion trick: on (%s)", len(names) > 0 ? strings.join(names[:], ", ", context.temp_allocator) : "no parts")
}

// A clip retargeted and how fast: "Walk: 32 frames in 1.2 ms (26 667 frames/s)".
converted_text :: proc(c: usecases.Converted_Clip) -> string {
	rate := c.seconds > 0 ? f64(c.frames) / c.seconds : 0
	return fmt.tprintf("%s: %d frames in %.2f ms (%.0f frames/s)", c.name, c.frames, c.seconds * 1000, rate)
}

// The penetration check before steps 3-5 and on the result: "check: 162 of
// 180 frames penetrated, 0 now (worst 11.6 cm, now 0.0 cm)", or "" when the
// check did not run.
penetration_text :: proc(r: domain.Retarget_Report) -> string {
	if .Final_Check not_in r.passes_run {
		return ""
	}
	b, a := r.check_before, r.check
	if b.frames == 0 {
		return fmt.tprintf("check: %d of %d frames penetrate (worst %.1f cm)", a.penetrating, a.frames, a.worst_depth * 100)
	}
	return fmt.tprintf("check: %d of %d frames penetrated, %d now (worst %.1f cm, now %.1f cm)", b.penetrating, b.frames, a.penetrating, b.worst_depth * 100, a.worst_depth * 100)
}

// What patch matching did: "patch matching: 64 of 148 dimensions driven by
// 10 bone pairs, 11-frame windows over 51 example frames, mean distance
// 0.067", or why it did not run.
patch_text :: proc(r: domain.Patch_Report) -> string {
	if r.error != "" {
		return fmt.tprintf("patch matching did not run: %s", r.error)
	}
	return fmt.tprintf("patch matching: %d of %d dimensions driven by %d bone pairs, %d-frame windows over %d example frames, mean distance %.3f", r.mapped, r.dimensions, r.pairs, r.window, r.example_frames, r.distance)
}

// One line of patch matching's bone pairs: a run of pairs found from the body
// profiles between two parts ("left leg → back-left leg · 3 bones"), or a pair
// a user picked ("hand_l → Bone.019").
Pair_Row :: struct {
	text:    string,
	picked:  bool,
	// A picked pair's index in options.pairs; -1 for found ones.
	index:   int,
	// The target bones of a found run, to unpair them.
	targets: []int,
}

// The pairs patch matching will use, picked ones first, found ones grouped
// by the trunk or limb each bone belongs to.
patch_pair_rows :: proc(source: domain.Skeleton, source_profile: domain.Body_Profile, target: domain.Skeleton, target_profile: domain.Body_Profile, found: []domain.Bone_Pair, options: domain.Patch_Options, allocator := context.allocator) -> []Pair_Row {
	context.allocator = allocator
	rows := make([dynamic]Pair_Row)
	for p, i in options.pairs {
		append(&rows, Pair_Row{text = fmt.aprintf("%s → %s", bone_name(source, p.source), bone_name(target, p.target)), picked = true, index = i})
	}
	source_part, target_part := part_names(source, source_profile), part_names(target, target_profile)
	Run :: struct {
		from, onto: string,
		targets:    [dynamic]int,
		first:      domain.Bone_Pair,
	}
	runs := make([dynamic]Run, context.temp_allocator)
	used := domain.patch_pairs(found, options, context.temp_allocator)
	next: for p in used[len(options.pairs):] {
		from := p.source < len(source_part) ? source_part[p.source] : ""
		onto := p.target < len(target_part) ? target_part[p.target] : ""
		for &r in runs {
			if from != "" && onto != "" && r.from == from && r.onto == onto {
				append(&r.targets, p.target)
				continue next
			}
		}
		r := Run{from = from, onto = onto, first = p, targets = make([dynamic]int, context.temp_allocator)}
		append(&r.targets, p.target)
		append(&runs, r)
	}
	for r in runs {
		text: string
		if len(r.targets) == 1 {
			text = fmt.aprintf("%s → %s", bone_name(source, r.first.source), bone_name(target, r.first.target))
		} else {
			text = fmt.aprintf("%s → %s · %d bones", r.from, r.onto, len(r.targets))
		}
		append(&rows, Pair_Row{text = text, index = -1, targets = slice.clone(r.targets[:])})
	}
	return rows[:]
}

@(private = "file")
bone_name :: proc(skeleton: domain.Skeleton, bone: int) -> string {
	return bone >= 0 && bone < len(skeleton.bones) ? skeleton.bones[bone].name : "?"
}

// Each bone's part: "trunk", a limb's name, or "" for a bone in neither.
@(private = "file")
part_names :: proc(skeleton: domain.Skeleton, profile: domain.Body_Profile) -> []string {
	names := make([]string, len(skeleton.bones), context.temp_allocator)
	for chain in profile.trunk {
		for b in chain.bones {
			if b >= 0 && b < len(names) {
				names[b] = "trunk"
			}
		}
	}
	for limb in profile.limbs {
		name := domain.limb_name(limb, context.temp_allocator)
		for b in limb.chain.bones {
			if b >= 0 && b < len(names) {
				names[b] = name
			}
		}
	}
	return names
}
