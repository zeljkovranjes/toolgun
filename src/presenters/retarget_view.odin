package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../usecases"

// The step of the retargeter that is built. Everything from a later step is
// shown, turned off, with the step it comes in.
RETARGET_STEP :: 0

RETARGET_STEP_NAMES := [7]string {
	"Bone mapping",
	"Baseline",
	"Foot contacts",
	"Sphere proxies",
	"Contact terms",
	"Penetration pass",
	"Patch matching",
}

// "Comes in step 2: foot contacts" for a feature of a later step, "" for one
// that is built.
retarget_step_note :: proc(step: int) -> string {
	if step <= RETARGET_STEP {
		return ""
	}
	return fmt.tprintf("Comes in step %d: %s", step, strings.to_lower(RETARGET_STEP_NAMES[step], context.temp_allocator))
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
	{1, "Proportions", "Target's own", "Keep the target's limb lengths, or match the source's (the proportion trick)"},
	{1, "Rest pose alignment", "Auto (T/A)", "Align the rest poses before copying rotations"},
	{1, "Spine spread", "By length", "Spread spine rotation across differing spine counts"},
	{1, "Root motion scale", "Leg ratio", "Scale root motion by the leg-length ratio"},
	{1, "Twist bones", "Regenerate", "Rebuild twist bones on the target"},
	{1, "Starting pose model", "Off", "A pretrained skeleton-agnostic model gives the starting pose (optional)"},
	{2, "Toe height", "5% of height", "A toe below this is a contact candidate"},
	{2, "Toe speed", "15% of height/s", "A toe slower than this is a contact candidate"},
	{2, "Heel speed", "15% of height/s", "Heel contacts come from displacement only"},
	{2, "Gap window", "5 frames", "Sliding window that fills short gaps between contacts"},
	{2, "FABRIK iterations", "10", "Passes that restore bone lengths after pinning"},
	{2, "FABRIK tolerance", "0.1% of height", "Stop once the chain is this close"},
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
	{6, "Patch length", "11 frames", "Sliding patches matched against the examples"},
	{6, "Mapped weight", "0.85", "Weight of mapped dimensions in the patch distance"},
	{6, "Unmapped weight", "0.15", "Weight of unmapped dimensions in the patch distance"},
	{6, "Passes", "3", "Times the matching repeats"},
	{6, "Noise", "Gaussian, σ 1.0", "Fills unmapped dimensions before the first pass"},
}

// What an export can do, from humanoid-retargeter's feature list, with the
// step that builds it.
Retarget_Feature :: struct {
	step:  int,
	label: string,
	help:  string,
}

RETARGET_EXPORT_FEATURES := [?]Retarget_Feature {
	{1, "Root motion", "Keep as authored, strip (in place) or extract"},
	{1, "Looping", "From the source, or forced on or off"},
	{1, "Sample rate", "Resample clips to 30 fps on import"},
	{1, "IK helper bones", "Baked the way the stock Citizen clips drive them, so the default animgraph works"},
	{1, "Replace existing animations", "Swap chosen clips of the output VMDL for retargeted ones"},
	{1, "AnimGraph2 Citizen model", "Create a Citizen animation model and replace stock clips on AnimGraph2"},
	{1, "Mirrored variants (_M)", "Also write a left/right-mirrored twin of every clip"},
	{1, "Additive variants", "Also write <clip>_delta against a chosen frame"},
	{1, "Trim", "Cut a frame range out or keep only it, with undo, redo and restore, from Trim… under the preview; travel stays continuous across cuts"},
	{2, "Footstep events", "AE_FOOTSTEP events from detected foot plants"},
}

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
}

ROLE_GROUP_NAMES := [Role_Group]string {
	.Trunk     = "Trunk",
	.Left_Arm  = "Left arm",
	.Right_Arm = "Right arm",
	.Left_Leg  = "Left leg",
	.Right_Leg = "Right leg",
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
		return mapping.confidence[role] >= 1 ? "none" : "—"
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
		return "—"
	}
	first := skeleton.bones[chain.bones[0]].name
	if len(chain.bones) == 1 {
		return first
	}
	last := skeleton.bones[chain.bones[len(chain.bones) - 1]].name
	return fmt.tprintf("%s … %s (%d)", first, last, len(chain.bones))
}

// ---- retargeting options as words ---------------------------------------------

// The pipeline's passes as the CLI and the Options tab name them.
RETARGET_PASS_NAMES := [domain.Retarget_Pass]string {
	.Baseline      = "baseline",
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
	return fmt.tprintf("aligned to %s, root x%.3f; bones: %d by role, %d spine (%d from %d), %d by name, %d twist, %d at rest", reference, r.root_scale, r.by_role, r.spine, r.target_spine, r.source_spine, r.by_name, r.twist, r.at_rest)
}

// A clip retargeted and how fast: "Walk: 32 frames in 1.2 ms (26 667 frames/s)".
converted_text :: proc(c: usecases.Converted_Clip) -> string {
	rate := c.seconds > 0 ? f64(c.frames) / c.seconds : 0
	return fmt.tprintf("%s: %d frames in %.2f ms (%.0f frames/s)", c.name, c.frames, c.seconds * 1000, rate)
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
