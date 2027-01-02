// Retargeting: a source's clips carried onto an s&box armature through the
// pipeline's passes (domain.retarget_run) and written as a VMDL, either a new
// one made from the target or clips added to one that exists, never
// overwriting what is in it.
package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain"
import "../formats/model"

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

// Preview and export must agree about whether a direct transfer is safe.
// Keep the reason for changing passes visible when examples are missing.
retarget_plan_passes :: proc(s: Services, compat: domain.Compatibility, onto: ^Retarget_Rig, source: domain.Skeleton, choice: Patch_Choice, options: ^domain.Retarget_Options) -> (error: string) {
	if issue := retarget_deformation_problem(source, onto.source.skeleton); issue != "" {
		return issue
	}
	if compat.verdict == .Incompatible {
		options.patch = true
	}
	if !options.patch {
		return ""
	}
	if domain.RETARGET_PASSES[.Patch_Match] == nil {
		return "Patch matching is unavailable in this build."
	}
	if compat.verdict == .Incompatible && len(choice.examples) == 0 && len(onto.source.clips) == 0 {
		return fmt.aprintf("Cannot transfer directly: %s Choose a compatible target or supply example clips for %s (--examples FILE[:CLIP]).", strings.join(compat.reasons, " ", context.temp_allocator), filepath.base(onto.source.path))
	}
	return retarget_patch_prepare(s, onto, source, choice, options)
}

// Deformation anchors have no corresponding limbs. Loading the target's
// entire patch library cannot turn them into anatomical motion.
retarget_deformation_problem :: proc(source, target: domain.Skeleton) -> string {
	if model.deformation_cloud(source) || model.deformation_cloud(target) {
		return "Deformation joints are for playback on the matching mesh. Use ActionMeshV2 to export the pair, not character retargeting."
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
	// Presets beside the shipped and saved ones (an importer's avatars).
	presets:       []domain.Preset,
	// Only these frames of each source clip are retargeted (an importer's
	// cuts of a long take); the clips' trims then count from its first.
	source_range:  Maybe(domain.Frame_Range),
	// Each rig's standing reference by bone name (an importer's avatar
	// T-pose), in place of its rest (for a source, often one of its clips'
	// frames); bones it does not name keep their rest.
	source_standing: []Bone_Pose,
	target_standing: []Bone_Pose,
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
	// What becomes of each clip after its trims (speed, frame rate, root
	// motion, loop, ground, keys); nil writes it as the passes leave it.
	finish:        Maybe(domain.Finish_Options),
	// What the clips are called when no name is given.
	naming:        Clip_Naming,
	// A batch's later sources: the model was made or backed up by an earlier
	// one, and the AnimGraph2 graph whose clips get .anim files is the
	// target's (graph_of); the target as the first one opened and mapped it.
	no_backup:     bool,
	graph_of:      string,
	cache:         ^Convert_Cache,
	// Mirrored and additive variants written beside every clip.
	variants:      Clip_Variants,
	// The clip DMX files' forward parity: the model's own mesh files' (1
	// for toolgun's s&box-space models); 0 for fbx2dmx's 2.
	forward_parity: i32,
	// The proportion trick's Source engine method: the target references
	// the source model's animations (a VMDL) and plays them with its own
	// proportions through a reference/proportions delta layer, no clip
	// copied; falls back to retargeting every clip when the skeletons differ.
	source_proportions: bool,
	// Counts the clips made, and stops before the next one when cancelled.
	progress:      ^Progress,
}

// What a convert ends with when its progress was cancelled.
CONVERT_STOPPED :: "Stopped."

// A bone's local transform, by name.
Bone_Pose :: struct {
	name:  string,
	local: domain.Transform,
}

// The skeleton with the named bones' rests replaced by the pose's.
posed_by_name :: proc(skeleton: domain.Skeleton, pose: []Bone_Pose, allocator := context.allocator) -> domain.Skeleton {
	by_name := make(map[string]domain.Transform, len(pose), context.temp_allocator)
	for p in pose {
		by_name[p.name] = p.local
	}
	posed := skeleton
	posed.bones = make([]domain.Bone, len(skeleton.bones), allocator)
	for b, i in skeleton.bones {
		posed.bones[i] = b
		if local, found := by_name[b.name]; found {
			posed.bones[i].rest = local
		}
	}
	return posed
}

Clip_Naming :: enum u8 {
	// The source's take or file name, tidied (Walking (2) is Walking).
	Source,
	// What the motion is, as stock clips are named (Walk_N, Run_E, Idle),
	// the source's name when it is none of those.
	Motion,
}

// The target of a batch, opened and mapped by its first convert and kept for
// the rest.
Convert_Cache :: struct {
	ready:   bool,
	presets: []domain.Preset,
	target:  Retarget_Source,
	onto:    Retarget_Rig,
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

// A clip retargeted, with how long the passes took and, when it was
// finished, what the finish did, what the motion is and how good it is.
Converted_Clip :: struct {
	name:     string,
	frames:   int,
	fps:      f32,
	seconds:  f64,
	report:   domain.Retarget_Report,
	// Retargeted once for several pieces of the same clip (a split).
	shared:   bool,
	finished: bool,
	finish:   domain.Finish_Report,
	motion:   domain.Motion_Summary,
	quality:  domain.Clip_Quality,
	// Keys kept of every frame's, when reduced (0 of 0 otherwise).
	keys_kept:  int,
	keys_total: int,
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

// What a convert's maker keeps between clips: the rigs, mapped once, each
// clip's report, and the last clip retargeted (pieces of one clip share it).
@(private = "file")
Convert_Maker :: struct {
	progress:  ^Progress,
	// Whether each clip loops, where that is asked for or the model's contract
	// says it.
	loops:     []Maybe(bool),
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
	finish:    domain.Finish_Options,
	made:      virtual.Arena,
	made_index: int,
	made_clip: domain.Clip,
	made_report: domain.Retarget_Report,
	source_range: Maybe(domain.Frame_Range),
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
	// A target given as an asset path (models/citizen_human/human.vmdl) is
	// found in the install's addons, as Smart Port finds its source.
	if request.append_to == "" && s.files.kind(target_path) != .File && engine_path != "" {
		if found := resolve(s, content_roots(s, target_path, engine_path), target_path); found != "" {
			target_path = found
		}
	}
	fallback := ""
	finish_options, _ := request.finish.?
	if request.source_proportions && len(finish_options.adjustments) == 0 {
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
	cache := request.cache
	cached := cache != nil && cache.ready
	presets := cached ? cache.presets : retarget_presets(s, allocator)
	if !cached && len(request.presets) > 0 {
		all := make([dynamic]domain.Preset, 0, len(presets) + len(request.presets))
		append(&all, ..presets)
		append(&all, ..request.presets)
		presets = all[:]
	}
	source, source_error := retarget_open(s, request.source, allocator, engine_path, images = false)
	if source_error != "" {
		return {}, source_error
	}
	if len(source.clips) == 0 {
		return {}, fmt.aprintf("%s holds no animation", filepath.base(source.path))
	}
	if len(request.source_standing) > 0 {
		source.standing = posed_by_name(source.skeleton, request.source_standing, allocator)
	}
	target: Retarget_Source
	onto: Retarget_Rig
	if cached {
		target, onto = cache.target, cache.onto
	} else {
		target_error: string
		if target, target_error = retarget_open(s, target_path, allocator, engine_path, images = false); target_error != "" {
			return {}, target_error
		}
		if len(request.target_standing) > 0 {
			target.standing = posed_by_name(target.skeleton, request.target_standing, allocator)
		}
		onto_error: string
		if onto, onto_error = retarget_rig(target, presets, request.target_preset); onto_error != "" {
			return {}, onto_error
		}
		if mapping, given := request.target_mapping.?; given {
			onto = retarget_rig_mapped(target, mapping, onto.preset, presets)
		}
		if cache != nil {
			cache^ = {ready = true, presets = presets, target = target, onto = onto}
		}
	}
	for change in finish_options.adjustments {
		if domain.find_bone(target.skeleton, change.name) < 0 {
			return {}, fmt.aprintf("the output model has no bone named %s; choose the previewed target or reset its adjustments", change.name)
		}
	}
	from, from_error := retarget_rig(source, presets, request.source_preset)
	if from_error != "" {
		return {}, from_error
	}
	if mapping, given := request.source_mapping.?; given {
		from = retarget_rig_mapped(source, mapping, from.preset, presets)
	}
	result.source_preset, result.target_preset = from.preset, onto.preset
	result.compatibility = retarget_compatibility(from.profile, onto.profile, from.mapping, onto.mapping)
	options := request.options
	if plan_error := retarget_plan_passes(s, result.compatibility, &onto, from.source.skeleton, request.patch, &options); plan_error != "" {
		return result, plan_error
	}

	clips := make([]Append_Clip, max(len(request.clips), len(request.clips) == 0 ? len(source.clips) : 0))
	copy(clips, request.clips)
	if len(request.clips) == 0 {
		for c, i in source.clips {
			clips[i].clip = c.name
		}
	}
	if naming_error := name_clips(s, from, source, clips, request.naming, options.contacts, request.source_range); naming_error != "" {
		return result, naming_error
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
		if reason := retarget_write_problem(s, out, engine_path); reason != "" {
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
	finish_loop: Maybe(bool)
	rules, _ := anim_rules_said(s, model_path)
	maker^ = {loops = make([]Maybe(bool), len(clips)), from = from, presets = presets, preset = onto.preset, target = onto, options = options, converted = make([dynamic]Converted_Clip), made_index = -1, source_range = request.source_range, progress = request.progress}
	defer virtual.arena_destroy(&maker.made)
	finish: proc(data: rawptr, k: int, clip: domain.Clip, model: Retarget_Source, allocator := context.allocator) -> Finished_Clip
	if f, given := request.finish.?; given {
		if request.no_motion_extraction && (f.root_motion == .Auto || f.root_motion == .Extract) {
			f.root_motion = .Keep
		}
		maker.finish, finish = f, convert_finish
		if f.loop != .Auto {
			finish_loop = f.loop == .On
		}
	}
	if request.dry_run && made {
		// Nothing to append to yet: the plan is the target's own.
		planned := make([]Output_Clip, len(clips))
		for c, k in clips {
			planned[k] = {name = c.as_name != "" ? c.as_name : c.clip, from = c.clip}
		}
		result.written = {vmdl = model_path, clips = planned, notes = source.notes}
		return
	}
	for c, k in clips {
		maker.loops[k] = finish_loop
		if finish_loop == nil {
			maker.loops[k] = anim_rule_loops(rules, {c.as_name, domain.sanitize_clip_name(c.as_name, context.temp_allocator)})
		}
	}
	graph_of := request.graph_of
	if graph_of == "" && made && target.kind == .VMDL {
		graph_of = target.path
	}
	written, append_error := retarget_append(s, model_path, {
		file = source.path, clips = clips, dry_run = request.dry_run, loop = finish_loop,
		maker = {data = maker, make = convert_make, finish = finish}, target_rig = &maker.target,
		no_backup = made || request.no_backup, graph_of = graph_of, contacts = options.contacts,
		no_motion_extraction = request.no_motion_extraction, variants = request.variants, forward_parity = request.forward_parity,
	}, engine_path, allocator)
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
	if !progress_step(maker.progress) {
		return {}, CONVERT_STOPPED
	}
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
		for change in maker.finish.adjustments {
			if domain.find_bone(model.skeleton, change.name) < 0 {
				return {}, fmt.aprintf("the exported skeleton has no bone named %s", change.name)
			}
		}
		maker.onto = retarget_rig_mapped(model, mapping, preset, maker.presets, context.allocator)
		maker.onto_for = model.skeleton.bones
		maker.onto.examples = fit_examples(maker.target, model.skeleton)
		maker.onto_options = maker.options
		maker.onto_options.patch_match.pairs = fit_pairs(maker.options.patch_match.pairs, maker.target.source.skeleton, model.skeleton)
		maker.onto_options.patch_match.unpaired = fit_bones(maker.options.patch_match.unpaired, maker.target.source.skeleton, model.skeleton)
	}
	// The pieces of one clip (a split) come one after another: retargeted
	// once, kept until another clip comes.
	if index == maker.made_index {
		append(&maker.converted, Converted_Clip{name = strings.clone(source.clips[index].name), frames = maker.made_clip.frames, fps = maker.made_clip.fps, report = maker.made_report, shared = true})
		return domain.clone_clip(maker.made_clip, allocator), ""
	}
	loaded, load_error := retarget_load_clip(s, source, index, context.temp_allocator)
	if load_error != "" {
		return {}, load_error
	}
	if range, given := maker.source_range.?; given {
		trimmed, ok := domain.trim_clip(loaded, range, context.temp_allocator)
		if !ok {
			return {}, fmt.aprintf("frames %d-%d leave nothing of %s (%d frames)", range.first, range.last, source.clips[index].name, loaded.frames)
		}
		loaded = trimmed
	}
	started := time.tick_now()
	// The per-clip arena goes away after the write, but the report (also
	// reused for later pieces of a split) lives with the convert result.
	job := retarget_job_for(maker.from, maker.onto, loaded, maker.onto_options)
	job.allocator = maker.converted.allocator
	out, report := domain.retarget_run(&job, allocator)
	append(&maker.converted, Converted_Clip{name = strings.clone(source.clips[index].name), frames = out.frames, fps = out.fps, seconds = time.duration_seconds(time.tick_since(started)), report = report})
	virtual.arena_free_all(&maker.made)
	maker.made_index, maker.made_report = index, report
	maker.made_clip = domain.clone_clip(out, virtual.arena_allocator(&maker.made))
	return out, ""
}

// The convert's finish of clip k after its trims: the finish options on the
// model's skeleton, what the motion is, how good the result is, and its keys
// reduced when asked.
@(private = "file")
convert_finish :: proc(data: rawptr, k: int, clip: domain.Clip, model: Retarget_Source, allocator := context.allocator) -> (finished: Finished_Clip) {
	maker := (^Convert_Maker)(data)
	rig := &maker.onto
	hips := rig.mapping.bones[.Hips]
	c := &maker.converted[k]
	c.finished = true
	c.motion = domain.classify_motion(model.skeleton, rig.profile, hips, clip, maker.options.contacts, standing = model.standing)
	options := maker.finish
	said, is_said := maker.loops[k].?
	if is_said && !said {
		// Its end is not to be blended into its beginning either.
		options.loop = .Off
	}
	out, report := domain.finish_clip(model.skeleton, rig.profile, hips, clip, options, model.standing, allocator)
	report.looping = is_said ? said : report.looping
	c.finish = report
	c.quality = domain.measure_quality(model.skeleton, rig.profile, hips, out, report, c.report.check, maker.options.contacts, domain.DEFAULT_QUALITY, model.standing)
	finished = {clip = out, looping = report.looping}
	if report.root_motion == .Extract && hips >= 0 {
		finished.extract = {bone = model.skeleton.bones[hips].name, tx = true, ty = true, rz = report.extract_turn}
	}
	if maker.finish.reduce {
		finished.keys, c.keys_kept, c.keys_total = domain.reduce_keys(out, maker.finish.reduce_degrees, maker.finish.reduce_distance * rig.profile.height, allocator)
	}
	return
}

// Gives each clip without a name the one naming picks: its source's, tidied,
// or its motion's (read from the source clip, trims and cuts made).
@(private = "file")
name_clips :: proc(s: Services, from: Retarget_Rig, source: Retarget_Source, clips: []Append_Clip, naming: Clip_Naming, contacts: domain.Foot_Contact_Options, source_range: Maybe(domain.Frame_Range)) -> (error: string) {
	stem := filepath.stem(source.path)
	for &c in clips {
		// Resolve even explicitly renamed pieces before creating a new
		// model: a bad first source must not take the batch's output path.
		index, selection_error := requested_clip(source, c.clip)
		if selection_error != "" {
			return selection_error
		}
		info := source.clips[index]
		// Some graph clips have no frame count until decoded. The maker
		// checks them when loaded; reject known bad ranges before writing.
		if frames := info.frames; frames > 0 {
			if range, given := source_range.?; given {
				frames = domain.trimmed_frames(frames, range)
				if frames == 0 {
					return fmt.aprintf("frames %d-%d leave nothing of %s (%d frames)", range.first, range.last, info.name, info.frames)
				}
			}
			for range in c.trims {
				remaining := domain.trimmed_frames(frames, range)
				if remaining == 0 {
					return fmt.aprintf("frames %d-%d leave nothing of %s (%d frames)", range.first, range.last, info.name, frames)
				}
				frames = remaining
			}
		}
		if c.as_name != "" {
			continue
		}
		c.as_name = domain.source_clip_name(source.clips[index].name, stem, len(source.clips))
		if naming != .Motion {
			continue
		}
		loaded, load_error := retarget_load_clip(s, source, index, context.temp_allocator)
		if load_error != "" {
			return fmt.aprintf("%s: %s", source.clips[index].name, load_error)
		}
		if range, given := source_range.?; given {
			trimmed, ok := domain.trim_clip(loaded, range, context.temp_allocator)
			if !ok {
				return fmt.aprintf("frames %d-%d leave nothing of %s (%d frames)", range.first, range.last, source.clips[index].name, loaded.frames)
			}
			loaded = trimmed
		}
		for range in c.trims {
			trimmed, ok := domain.trim_clip(loaded, range, context.temp_allocator)
			if !ok {
				return fmt.aprintf("frames %d-%d leave nothing of %s (%d frames)", range.first, range.last, source.clips[index].name, loaded.frames)
			}
			loaded = trimmed
		}
		motion := domain.classify_motion(source.skeleton, from.profile, from.mapping.bones[.Hips], loaded, contacts, standing = source.standing)
		if name := domain.motion_name(motion); name != "" {
			c.as_name = name
		}
	}
	return
}

// Two skeletons with the same bones, by name, in the same order.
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
@(private = "file")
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
