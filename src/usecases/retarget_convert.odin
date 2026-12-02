// Retargeting: a source's clips carried onto an s&box armature through the
// pipeline's passes (domain.retarget_run) and written as a VMDL, either a new
// one made from the target or clips added to one that exists, never
// overwriting what is in it.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain"

// One side of a retarget: a rig, its mapping, its body profile, and (for a
// target) its twist bones and the clips patch matching rebuilds motion from.
Retarget_Rig :: struct {
	source:   Retarget_Source,
	mapping:  domain.Bone_Mapping,
	// The preset the mapping came from; "" when detected without one.
	preset:   string,
	profile:  domain.Body_Profile,
	twists:   []domain.Twist_Target,
	// Clips on this rig's skeleton (retarget_load_examples), for step 6.
	examples: []domain.Clip,
	// The rig's fitted collision bodies (steps 3-5), kept for every clip.
	bodies:   ^domain.Body_Cache,
}

// Maps a rig (by the named preset, else by detection) and profiles it.
retarget_rig :: proc(source: Retarget_Source, presets: []domain.Preset, preset_name := "", allocator := context.allocator) -> (rig: Retarget_Rig, error: string) {
	context.allocator = allocator
	rig.source = source
	if preset_name != "" {
		found := false
		for p in presets {
			if p.name == preset_name {
				rig.mapping, rig.preset, found = domain.apply_preset(source.skeleton, p), p.name, true
				break
			}
		}
		if !found {
			return {}, fmt.aprintf("no preset named %s; toolgun retarget presets lists them", preset_name)
		}
	} else {
		rig.mapping, rig.preset = domain.detect_mapping(source.skeleton, presets)
	}
	return retarget_rig_mapped(source, rig.mapping, rig.preset, presets, allocator), ""
}

// A rig with a mapping already made (the GUI's, as the user edited it).
retarget_rig_mapped :: proc(source: Retarget_Source, mapping: domain.Bone_Mapping, preset: string, presets: []domain.Preset, allocator := context.allocator) -> (rig: Retarget_Rig) {
	rig.source = source
	rig.mapping = mapping
	rig.preset = preset
	rig.profile = retarget_profile(source, mapping, allocator)
	twist_preset: domain.Preset
	for p in presets {
		if p.name == preset {
			twist_preset = p
		}
	}
	rig.twists = domain.twist_targets(source.skeleton, mapping, twist_preset, allocator)
	rig.bodies = domain.body_cache_make(allocator)
	return
}

// The pipeline's job for one clip of from (on its skeleton) onto onto.
retarget_job_for :: proc(from, onto: Retarget_Rig, clip: domain.Clip, options: domain.Retarget_Options) -> domain.Retarget_Job {
	return {
		source          = from.source.skeleton,
		target          = onto.source.skeleton,
		source_standing = from.source.standing,
		target_standing = onto.source.standing,
		source_mapping  = from.mapping,
		target_mapping  = onto.mapping,
		source_profile  = from.profile,
		target_profile  = onto.profile,
		source_meshes   = from.source.meshes,
		target_meshes   = onto.source.meshes,
		target_twists   = onto.twists,
		examples        = onto.examples,
		source_clip     = clip,
		source_bodies   = from.bodies,
		target_bodies   = onto.bodies,
		options         = options,
	}
}

// Carries one clip of from onto onto through the enabled passes. The clip's
// arrays come from allocator, the passes' scratch from the temp allocator.
retarget_clip :: proc(from, onto: Retarget_Rig, clip: domain.Clip, options: domain.Retarget_Options, allocator := context.allocator) -> (out: domain.Clip, report: domain.Retarget_Report) {
	job := retarget_job_for(from, onto, clip, options)
	return domain.retarget_run(&job, allocator)
}

// Whether passes run and which middle pass: patch matching (step 6) when asked
// or when the limb slots differ, and an error when that pass is not built.
retarget_plan_passes :: proc(compat: domain.Compatibility, options: ^domain.Retarget_Options) -> (error: string) {
	if compat.verdict == .Incompatible {
		options.patch = true
	}
	if options.patch && domain.RETARGET_PASSES[.Patch_Match] == nil {
		return fmt.aprintf("the bodies differ (%s): they need patch matching (step 6), which is not built yet", strings.join(compat.reasons, "; ", context.temp_allocator))
	}
	return ""
}

Convert_Request :: struct {
	// The source file and its clips (names, new names, trims); every clip
	// when empty.
	source:        string,
	clips:         []Append_Clip,
	// The s&box armature: with to, the model a new VMDL is made from (a copy
	// of a VMDL, or an export of another rig file); without, append_to is it.
	target:        string,
	to:            string,
	append_to:     string,
	source_preset: string,
	target_preset: string,
	// Mappings made by hand (the GUI's), in place of the presets' or the
	// detected ones.
	source_mapping: Maybe(domain.Bone_Mapping),
	target_mapping: Maybe(domain.Bone_Mapping),
	options:       domain.Retarget_Options,
	// Patch matching (step 6): what the user chose for it.
	patch:         Patch_Choice,
	dry_run:       bool,
	// Leave clips whose root travels with their motion in them.
	no_motion_extraction: bool,
	// Mirrored and additive variants written beside every clip.
	variants:      Clip_Variants,
	// The proportion trick's Source engine method: the target references
	// the source model's animations (a VMDL) and plays them with its own
	// proportions through a reference/proportions delta layer, no clip
	// copied; falls back to retargeting every clip when the skeletons differ.
	source_proportions: bool,
}

// What a user chose for patch matching (the CLI's --examples, --pair and
// --unpair, the GUI's step-6 options): example clips on the target as
// FILE[:CLIP] (its own clips when none), bone pairs, and target bones no
// found pair may drive.
Patch_Choice :: struct {
	examples: []string,
	pairs:    []Bone_Pair_Name,
	unpaired: []string,
}

// A source bone and the target bone it drives in patch matching, by name.
Bone_Pair_Name :: struct {
	source: string,
	target: string,
}

// A clip retargeted, with how long the passes took.
Converted_Clip :: struct {
	name:    string,
	frames:  int,
	fps:     f32,
	seconds: f64,
	report:  domain.Retarget_Report,
}

Convert_Result :: struct {
	written:       Export_Result,
	compatibility: domain.Compatibility,
	source_preset: string,
	target_preset: string,
	converted:     []Converted_Clip,
	// Opening, mapping and profiling both rigs.
	setup_seconds: f64,
	// The Source method: the source's sequences referenced through the
	// proportions layer, and the bytes written; copied counts the clip
	// files written otherwise.
	referenced:    int,
	copied:        int,
	written_bytes: int,
}

// What a convert's maker keeps between clips: the rigs, mapped once, and
// each clip's report.
@(private = "file")
Convert_Maker :: struct {
	from:      Retarget_Rig,
	presets:   []domain.Preset,
	preset:    string,
	// The target as mapped: the model's mapping when it has the same bones.
	target:    Retarget_Rig,
	options:   domain.Retarget_Options,
	// The options for onto: the user's patch pairs on its bones.
	onto_options: domain.Retarget_Options,
	onto:      Retarget_Rig,
	onto_for:  []domain.Bone,
	converted: [dynamic]Converted_Clip,
}

// Retargets request.source's clips onto request.target and writes them: into
// a new VMDL at request.to (the target's model with the clips added), or added
// to request.append_to (which is then the target). Nothing existing is
// overwritten; an append backs the model up first.
retarget_convert :: proc(s: Services, request: Convert_Request, engine_path := "", allocator := context.allocator) -> (result: Convert_Result, error: string) {
	context.allocator = allocator
	started := time.tick_now()
	if (request.to == "") == (request.append_to == "") {
		return {}, "convert writes either a new VMDL (--to) or adds to one (--append)"
	}
	target_path := request.append_to != "" ? request.append_to : request.target
	if target_path == "" {
		return {}, "convert needs a --target armature for a new VMDL"
	}
	fallback := ""
	if request.source_proportions {
		proportions, proportions_error := retarget_source_proportions(s, {target = target_path, source = request.source, to = request.to, dry_run = request.dry_run}, engine_path, allocator)
		if proportions_error != "" {
			return {}, proportions_error
		}
		if proportions.unfit == "" {
			result.written = {vmdl = proportions.vmdl, files = proportions.files, notes = proportions.notes, written = proportions.written}
			result.referenced, result.written_bytes = proportions.referenced, proportions.bytes
			result.setup_seconds = time.duration_seconds(time.tick_since(started))
			return
		}
		fallback = fmt.aprintf("the Source proportion method does not fit (%s): the proportions are baked into every clip instead", proportions.unfit)
	}
	presets := retarget_presets(s, allocator)
	source, source_error := retarget_open(s, request.source, allocator, engine_path, images = false)
	if source_error != "" {
		return {}, source_error
	}
	if len(source.clips) == 0 {
		return {}, fmt.aprintf("%s holds no animation", filepath.base(source.path))
	}
	target, target_error := retarget_open(s, target_path, allocator, engine_path, images = false)
	if target_error != "" {
		return {}, target_error
	}
	from, from_error := retarget_rig(source, presets, request.source_preset)
	if from_error != "" {
		return {}, from_error
	}
	if mapping, given := request.source_mapping.?; given {
		from = retarget_rig_mapped(source, mapping, from.preset, presets)
	}
	onto, onto_error := retarget_rig(target, presets, request.target_preset)
	if onto_error != "" {
		return {}, onto_error
	}
	if mapping, given := request.target_mapping.?; given {
		onto = retarget_rig_mapped(target, mapping, onto.preset, presets)
	}
	result.source_preset, result.target_preset = from.preset, onto.preset
	result.compatibility = retarget_compatibility(from.profile, onto.profile, from.mapping, onto.mapping)
	options := request.options
	if plan_error := retarget_plan_passes(result.compatibility, &options); plan_error != "" {
		return result, plan_error
	}
	if options.patch {
		error = retarget_patch_prepare(s, &onto, from.source.skeleton, request.patch, &options)
		if error != "" {
			return result, error
		}
	}

	clips := request.clips
	if len(clips) == 0 {
		all := make([]Append_Clip, len(source.clips))
		for c, i in source.clips {
			all[i].clip = c.name
		}
		clips = all
	}

	// The model the clips go into: the one named, or a new one made from the
	// target (its VMDL copied, or another rig file exported without clips).
	model_path := request.append_to
	made := false
	if request.to != "" {
		out := s.files.absolute_path(request.to, allocator)
		if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
			return result, fmt.aprintf("%s: the model to write must be a .vmdl", filepath.base(out))
		}
		if reason := protected(s, out, engine_path); reason != "" {
			return result, reason
		}
		if s.files.kind(out) != .Missing {
			return result, fmt.aprintf("%s exists; convert never overwrites a file: choose a new name, or add to it with --append", out)
		}
		model_path, made = out, true
		if !request.dry_run {
			if target.kind == .VMDL {
				text, ok := s.files.read_file(target.path, context.temp_allocator)
				if !ok || !write_bytes(s, out, text) {
					return result, fmt.aprintf("cannot copy %s to %s", target.path, out)
				}
			} else {
				_, export_error := retarget_export(s, target.path, out, {no_clips = true}, engine_path, allocator)
				if export_error != "" {
					return result, export_error
				}
			}
		}
	}
	result.setup_seconds = time.duration_seconds(time.tick_since(started))

	maker := new(Convert_Maker, context.temp_allocator)
	maker^ = {from = from, presets = presets, preset = onto.preset, target = onto, options = options, converted = make([dynamic]Converted_Clip)}
	if request.dry_run && made {
		// Nothing to append to yet: the plan is the target's own.
		planned := make([]Output_Clip, len(clips))
		for c, k in clips {
			planned[k] = {name = c.as_name != "" ? c.as_name : c.clip, from = c.clip}
		}
		result.written = {vmdl = model_path, clips = planned, notes = source.notes}
		return
	}
	written, append_error := retarget_append(s, model_path, {file = source.path, clips = clips, dry_run = request.dry_run, maker = {data = maker, make = convert_make}, no_backup = made, graph_of = made && target.kind == .VMDL ? target.path : "", contacts = options.contacts, no_motion_extraction = request.no_motion_extraction}, engine_path, allocator)
	result.written = written
	result.converted = maker.converted[:]
	for f in written.files {
		result.copied += f.kind == .Clip && written.written ? 1 : 0
	}
	for c in written.clips {
		result.written_bytes += c.bytes
	}
	if fallback != "" {
		notes := make([dynamic]string)
		append(&notes, fallback)
		append(&notes, ..written.notes)
		result.written.notes = notes[:]
	}
	return result, append_error
}

// The convert's Clip_Maker: the clip read, then retargeted onto the model's
// skeleton (mapped once, the same way the target was).
@(private = "file")
convert_make :: proc(data: rawptr, s: Services, source: Retarget_Source, index: int, model: Retarget_Source, allocator := context.allocator) -> (clip: domain.Clip, error: string) {
	maker := (^Convert_Maker)(data)
	if raw_data(maker.onto_for) != raw_data(model.skeleton.bones) {
		mapping, preset := maker.target.mapping, maker.target.preset
		if !same_bones(model.skeleton, maker.target.source.skeleton) {
			mapping, preset = domain.detect_mapping(model.skeleton, maker.presets)
			for p in maker.presets {
				if p.name == maker.preset && maker.preset != preset {
					mapping, preset = domain.apply_preset(model.skeleton, p), p.name
				}
			}
		}
		maker.onto = retarget_rig_mapped(model, mapping, preset, maker.presets, context.allocator)
		maker.onto_for = model.skeleton.bones
		maker.onto.examples = fit_examples(maker.target, model.skeleton)
		maker.onto_options = maker.options
		maker.onto_options.patch_match.pairs = fit_pairs(maker.options.patch_match.pairs, maker.target.source.skeleton, model.skeleton)
		maker.onto_options.patch_match.unpaired = fit_bones(maker.options.patch_match.unpaired, maker.target.source.skeleton, model.skeleton)
	}
	loaded, load_error := retarget_load_clip(s, source, index, context.temp_allocator)
	if load_error != "" {
		return {}, load_error
	}
	started := time.tick_now()
	out, report := retarget_clip(maker.from, maker.onto, loaded, maker.onto_options, allocator)
	append(&maker.converted, Converted_Clip{name = strings.clone(source.clips[index].name), frames = out.frames, fps = out.fps, seconds = time.duration_seconds(time.tick_since(started)), report = report})
	return out, ""
}

// Two skeletons with the same bones, by name, in the same order.
@(private = "file")
same_bones :: proc(a, b: domain.Skeleton) -> bool {
	if len(a.bones) != len(b.bones) {
		return false
	}
	for bone, i in a.bones {
		if bone.name != b.bones[i].name {
			return false
		}
	}
	return true
}

// Patch matching's inputs, once options.patch is set: the target's example
// clips, the user's bone pairs and unpaired bones by index (source bones on
// source), and the search's threads (the machine's, unless set).
retarget_patch_prepare :: proc(s: Services, onto: ^Retarget_Rig, source: domain.Skeleton, choice: Patch_Choice, options: ^domain.Retarget_Options) -> (error: string) {
	onto.examples, error = retarget_load_examples(s, onto.source, choice.examples)
	if error != "" {
		return
	}
	pairs := make([]domain.Bone_Pair, len(choice.pairs))
	for p, i in choice.pairs {
		pairs[i] = {domain.find_bone(source, p.source), domain.find_bone(onto.source.skeleton, p.target)}
		if pairs[i].source < 0 {
			return fmt.aprintf("bone pair %s=%s: the source has no bone %s", p.source, p.target, p.source)
		}
		if pairs[i].target < 0 {
			return fmt.aprintf("bone pair %s=%s: the target has no bone %s", p.source, p.target, p.target)
		}
	}
	unpaired := make([]int, len(choice.unpaired))
	for name, i in choice.unpaired {
		unpaired[i] = domain.find_bone(onto.source.skeleton, name)
		if unpaired[i] < 0 {
			return fmt.aprintf("unpaired bone %s: the target has no such bone", name)
		}
	}
	options.patch_match.pairs, options.patch_match.unpaired = pairs, unpaired
	options.passes += {.Patch_Match}
	if options.patch_match.threads <= 0 {
		options.patch_match.threads = retarget_patch_threads(s)
	}
	return ""
}

// The target's examples on another skeleton (the model appended to), by bone
// name; the same clips when it has the same bones.
@(private = "file")
fit_examples :: proc(target: Retarget_Rig, skeleton: domain.Skeleton) -> []domain.Clip {
	if same_bones(target.source.skeleton, skeleton) {
		return target.examples
	}
	out := make([]domain.Clip, len(target.examples))
	for e, i in target.examples {
		out[i] = fit_clip(e, target.source.skeleton, skeleton, {start = -1, end = -1, scale = 1})
	}
	return out
}

// Bone pairs onto another skeleton's bones by name, dropping those it lacks.
@(private = "file")
fit_pairs :: proc(pairs: []domain.Bone_Pair, from, skeleton: domain.Skeleton) -> []domain.Bone_Pair {
	if same_bones(from, skeleton) {
		return pairs
	}
	out := make([dynamic]domain.Bone_Pair)
	for p in pairs {
		if t := domain.find_bone(skeleton, from.bones[p.target].name); t >= 0 {
			append(&out, domain.Bone_Pair{p.source, t})
		}
	}
	return out[:]
}

// Bones onto another skeleton's bones by name, dropping those it lacks.
@(private = "file")
fit_bones :: proc(bones: []int, from, skeleton: domain.Skeleton) -> []int {
	if same_bones(from, skeleton) {
		return bones
	}
	out := make([dynamic]int)
	for b in bones {
		if t := domain.find_bone(skeleton, from.bones[b].name); t >= 0 {
			append(&out, t)
		}
	}
	return out[:]
}
