// Two-character retargeting: two tracks of a source (two skeletons in one
// file, or two files playing in sync) carried onto two s&box armatures in one
// shared world (domain.duo_run), and each written into its target's VMDL under
// the same clip name.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

import "../domain"

// One character of a two-character clip.
Duo_Slot_Request :: struct {
	// The source file and the character in it: "" for its only one, an index
	// (0, 1, ...) or the name of the bone at its top.
	source:         string,
	track:          string,
	// The clip ("" for the file's first).
	clip:           string,
	// The s&box armature, or the source itself for its motion unchanged.
	target:         string,
	source_preset:  string,
	target_preset:  string,
	source_mapping: Maybe(domain.Bone_Mapping),
	target_mapping: Maybe(domain.Bone_Mapping),
}

Duo_Request :: struct {
	slots:   [domain.Duo_Side]Duo_Slot_Request,
	// A folder for a new VMDL of each target, or (append) each target's own
	// VMDL added to.
	to:      string,
	append:  bool,
	// The clip's name in both models ("" for the source clip's).
	name:    string,
	// Each character's passes, and the two-character ones.
	options: domain.Retarget_Options,
	duo:     domain.Duo_Options,
	dry_run: bool,
	no_motion_extraction: bool,
	// Reads the models' textures too, for a preview.
	images:  bool,
}

// A slot opened: its source, the track cut from it, both rigs mapped.
Duo_Slot_Setup :: struct {
	source:   Retarget_Source,
	tracks:   []domain.Skeleton_Track,
	track:    int,
	from:     Retarget_Rig,
	onto:     Retarget_Rig,
	clip:     domain.Clip,
	identity: bool,
	compatibility: domain.Compatibility,
	options:  domain.Retarget_Options,
}

Duo_Setup :: struct {
	slots: [domain.Duo_Side]Duo_Slot_Setup,
	presets: []domain.Preset,
}

Duo_Slot_Result :: struct {
	written: Export_Result,
	// The model the clip went into.
	model:   string,
	track:   string,
	tracks:  int,
	identity: bool,
	source_preset: string,
	target_preset: string,
	compatibility: domain.Compatibility,
	clip:    domain.Clip,
	skeleton: domain.Skeleton,
}

Duo_Result :: struct {
	slots:   [domain.Duo_Side]Duo_Slot_Result,
	report:  domain.Duo_Report,
	name:    string,
	frames:  int,
	fps:     f32,
	setup_seconds: f64,
	solve_seconds: f64,
}

// Opens both slots: sources, their tracks and clips (in sync: B resampled to
// A's rate when they differ, both cut to the shorter), and both targets.
retarget_duo_setup :: proc(s: Services, request: Duo_Request, engine_path := "", allocator := context.allocator) -> (setup: Duo_Setup, error: string) {
	context.allocator = allocator
	setup.presets = retarget_presets(s, allocator)
	opened: [domain.Duo_Side]Retarget_Source
	for side in domain.Duo_Side {
		want := request.slots[side]
		slot := &setup.slots[side]
		if want.source == "" {
			return setup, fmt.aprintf("slot %v needs a source", side)
		}
		if want.target == "" {
			return setup, fmt.aprintf("slot %v needs a target", side)
		}
		// One file for both slots is opened once.
		if side == .B && s.files.absolute_path(want.source, context.temp_allocator) == s.files.absolute_path(request.slots[.A].source, context.temp_allocator) {
			opened[side] = opened[.A]
		} else {
			source, open_error := retarget_open(s, want.source, allocator, engine_path, images = request.images)
			if open_error != "" {
				return setup, open_error
			}
			opened[side] = source
		}
		source := opened[side]
		if len(source.clips) == 0 {
			return setup, fmt.aprintf("%s holds no animation", filepath.base(source.path))
		}
		index := 0
		if want.clip != "" {
			index = named_clip_index(source, want.clip)
			if index < 0 {
				return setup, fmt.aprintf("%s has no clip named %s (it has %s)", filepath.base(source.path), want.clip, clip_list(source.clips))
			}
		}
		full, clip_error := retarget_load_clip(s, source, index, allocator)
		if clip_error != "" {
			return setup, clip_error
		}
		slot.tracks = domain.skeleton_tracks(source.skeleton, allocator)
		track, track_error := duo_pick_track(slot.tracks, want.track, source.path)
		if track_error != "" {
			return setup, track_error
		}
		slot.track = track
		slot.source = source
		slot.clip = full
		if len(slot.tracks) > 1 {
			t := slot.tracks[track]
			slot.source.skeleton = domain.track_skeleton(source.skeleton, t, allocator)
			// A mesh skinned to the whole file's bones is not this track's.
			slot.source.meshes = nil
			if source.standing.bones != nil {
				slot.source.standing = domain.track_skeleton(source.standing, t, allocator)
			}
			slot.clip = domain.track_clip(full, t, allocator)
		}
		from, rig_error := retarget_rig(slot.source, setup.presets, want.source_preset, allocator)
		if rig_error != "" {
			return setup, rig_error
		}
		if mapping, given := want.source_mapping.?; given {
			from = retarget_rig_mapped(slot.source, mapping, from.preset, setup.presets, allocator)
		}
		slot.from = from
	}

	// In sync: one rate and one length.
	a, b := &setup.slots[.A], &setup.slots[.B]
	if a.clip.fps > 0 && b.clip.fps > 0 && abs(a.clip.fps - b.clip.fps) > 1e-3 {
		b.clip = domain.resample_clip(b.clip, a.clip.fps, 1, allocator)
	}
	frames := min(a.clip.frames, b.clip.frames)
	a.clip.frames, b.clip.frames = frames, frames
	if frames == 0 {
		return setup, "the two tracks share no frame"
	}

	for side in domain.Duo_Side {
		want := request.slots[side]
		slot := &setup.slots[side]
		target_path := s.files.absolute_path(want.target, context.temp_allocator)
		same_file := target_path == s.files.absolute_path(slot.source.path, context.temp_allocator)
		if same_file {
			// The source itself: its own track is the target.
			slot.identity = true
		} else {
			target, target_error := retarget_open(s, want.target, allocator, engine_path, images = request.images)
			if target_error != "" {
				return setup, target_error
			}
			slot.identity = domain.same_rig(target.skeleton, slot.source.skeleton)
			if !slot.identity {
				onto, onto_error := retarget_rig(target, setup.presets, want.target_preset, allocator)
				if onto_error != "" {
					return setup, onto_error
				}
				if mapping, given := want.target_mapping.?; given {
					onto = retarget_rig_mapped(target, mapping, onto.preset, setup.presets, allocator)
				}
				slot.onto = onto
			}
		}
		if slot.identity {
			slot.onto = retarget_rig_mapped(slot.source, slot.from.mapping, slot.from.preset, setup.presets, allocator)
		}
		slot.options = request.options
		slot.compatibility = retarget_compatibility(slot.from.profile, slot.onto.profile, slot.from.mapping, slot.onto.mapping, allocator)
		if !slot.identity {
			if plan_error := retarget_plan_passes(s, slot.compatibility, &slot.onto, slot.from.source.skeleton, {}, &slot.options); plan_error != "" {
				return setup, plan_error
			}
		}
	}
	return setup, ""
}

// The track a slot names: "" for the only one (the first of several), an
// index, or the name of the bone at its top.
@(private = "file")
duo_pick_track :: proc(tracks: []domain.Skeleton_Track, want, path: string) -> (index: int, error: string) {
	if want == "" {
		return 0, ""
	}
	if n, ok := strconv.parse_int(want); ok {
		if n < 0 || n >= len(tracks) {
			return -1, fmt.aprintf("%s holds %d character(s); track %d is not one", filepath.base(path), len(tracks), n)
		}
		return n, ""
	}
	for t, i in tracks {
		if strings.equal_fold(t.name, want) {
			return i, ""
		}
	}
	names := make([dynamic]string, context.temp_allocator)
	for t in tracks {
		append(&names, t.name)
	}
	return -1, fmt.aprintf("%s has no character at a bone named %s (it has %s)", filepath.base(path), want, strings.join(names[:], ", ", context.temp_allocator))
}

// The two-character job of a setup.
retarget_duo_job :: proc(setup: ^Duo_Setup, options: domain.Duo_Options) -> (job: domain.Duo_Job) {
	for side in domain.Duo_Side {
		slot := &setup.slots[side]
		job.slots[side] = {
			job      = retarget_job_for(slot.from, slot.onto, slot.clip, slot.options),
			identity = slot.identity,
		}
	}
	job.options = options
	return
}

// Retargets both slots and writes each clip into its target's model: a new
// VMDL in request.to (the target copied, or exported from another rig file),
// or the target VMDL itself with request.append. Nothing existing is
// overwritten; both clips take one name free in both models.
retarget_duo :: proc(s: Services, request: Duo_Request, engine_path := "", allocator := context.allocator) -> (result: Duo_Result, error: string) {
	context.allocator = allocator
	if (request.to == "") == !request.append {
		return {}, "retarget duo writes a new VMDL of each target into a folder (--to DIR), or adds to each target (--append)"
	}
	// Before the work of solving them.
	if _, _, refused := duo_models(s, request, engine_path); refused != "" {
		return {}, refused
	}
	setup: Duo_Setup
	job: domain.Duo_Job
	if setup, job, result, error = retarget_duo_solve(s, request, engine_path, allocator); error != "" {
		return
	}
	return retarget_duo_write(s, request, &setup, &job, result, engine_path, allocator)
}

// Opens both slots and retargets them together, writing nothing.
retarget_duo_solve :: proc(s: Services, request: Duo_Request, engine_path := "", allocator := context.allocator) -> (setup: Duo_Setup, job: domain.Duo_Job, result: Duo_Result, error: string) {
	context.allocator = allocator
	started := time.tick_now()
	if setup, error = retarget_duo_setup(s, request, engine_path, allocator); error != "" {
		return
	}
	result.setup_seconds = time.duration_seconds(time.tick_since(started))
	options := request.duo
	if options.mesh.threads <= 0 {
		options.mesh.threads = retarget_patch_threads(s) + 1
	}
	job = retarget_duo_job(&setup, options)
	solving := time.tick_now()
	clips, report := domain.duo_run(&job, allocator)
	result.solve_seconds = time.duration_seconds(time.tick_since(solving))
	result.report = report
	result.frames, result.fps = clips[.A].frames, clips[.A].fps
	for side in domain.Duo_Side {
		slot := &setup.slots[side]
		r := &result.slots[side]
		r.track = slot.tracks[slot.track].name
		r.tracks = len(slot.tracks)
		r.identity = slot.identity
		r.source_preset, r.target_preset = slot.from.preset, slot.onto.preset
		r.compatibility = slot.compatibility
		r.clip = clips[side]
		r.skeleton = job.slots[side].job.target
	}
	return
}

// The models a duo is written to, which of them are new, and why it cannot be.
@(private = "file")
duo_models :: proc(s: Services, request: Duo_Request, engine_path: string) -> (models: [domain.Duo_Side]string, made: [domain.Duo_Side]bool, error: string) {
	if (request.to == "") == !request.append {
		return models, made, "writing two characters needs a folder for new VMDLs, or adding to each target"
	}
	to := request.to
	if assets, inside, ok := smartport_asset_path(s.files.absolute_path(strings.concatenate({to, "/model.vmdl"}, context.temp_allocator), context.temp_allocator), context.temp_allocator); ok && to != "" {
		to = join({assets, asset_output_folder(s, assets, filepath.dir(inside), context.temp_allocator)}, context.temp_allocator)
	}
	for side in domain.Duo_Side {
		target := request.slots[side].target
		if request.append {
			if !strings.has_suffix(strings.to_lower(target, context.temp_allocator), ".vmdl") {
				return models, made, fmt.aprintf("%s: --append adds to a target .vmdl", filepath.base(target))
			}
			models[side] = strings.clone(s.files.absolute_path(target, context.temp_allocator))
			continue
		}
		stem := filepath.stem(target)
		if side == .B && strings.equal_fold(filepath.stem(request.slots[.A].target), stem) {
			stem = strings.concatenate({stem, "_b"})
		}
		joined, _ := filepath.join({to, strings.concatenate({stem, ".vmdl"}, context.temp_allocator)}, context.temp_allocator)
		models[side] = strings.clone(s.files.absolute_path(joined, context.temp_allocator))
		made[side] = true
		if reason := retarget_write_problem(s, models[side], engine_path); reason != "" {
			return models, made, reason
		}
		if s.files.kind(models[side]) != .Missing {
			return models, made, fmt.aprintf("%s is there already, and no file is overwritten: choose another folder, or add to the targets (--append)", models[side])
		}
	}
	return
}

// Writes a solved duo's clips: into a new VMDL of each target in request.to,
// or added to each target VMDL (request.append), under one name free in both.
retarget_duo_write :: proc(s: Services, request: Duo_Request, setup: ^Duo_Setup, job: ^domain.Duo_Job, solved: Duo_Result, engine_path := "", allocator := context.allocator) -> (result: Duo_Result, error: string) {
	context.allocator = allocator
	result = solved
	clips: [domain.Duo_Side]domain.Clip
	for side in domain.Duo_Side {
		clips[side] = solved.slots[side].clip
	}
	models, made, refused := duo_models(s, request, engine_path)
	if refused != "" {
		return result, refused
	}

	// One name free in both models.
	base := request.name
	if base == "" {
		base = setup.slots[.A].source.clips[0].name if request.slots[.A].clip == "" else request.slots[.A].clip
	}
	base = domain.sanitize_clip_name(base, context.temp_allocator)
	taken := make([dynamic]string, context.temp_allocator)
	for side in domain.Duo_Side {
		if made[side] {
			if t, opened := retarget_open(s, request.slots[side].target, context.temp_allocator, engine_path, images = false); opened == "" {
				for c in t.clips {
					append(&taken, c.name)
				}
			}
		} else if m, opened := retarget_open(s, models[side], context.temp_allocator, engine_path, images = false); opened == "" {
			for c in m.clips {
				append(&taken, c.name)
			}
		}
	}
	result.name, _ = domain.unique_name(base, taken[:], allocator)
	if request.append && models[.A] == models[.B] {
		// One model for both: each character's clip under its own name.
		result.name, _ = domain.unique_name(strings.concatenate({base, "_a"}, context.temp_allocator), taken[:], allocator)
	}

	for side in domain.Duo_Side {
		r := &result.slots[side]
		r.model = models[side]
		name := result.name
		if side == .B && request.append && models[.A] == models[.B] {
			name, _ = domain.unique_name(strings.concatenate({base, "_b"}, context.temp_allocator), taken[:], allocator)
		}
		if request.dry_run {
			planned := make([]Output_Clip, 1)
			planned[0] = {name = name, frames = clips[side].frames, fps = clips[side].fps}
			r.written = {vmdl = models[side], clips = planned}
			continue
		}
		if made[side] {
			if _, copy_error := duo_make_model(s, request.slots[side].target, models[side], engine_path, allocator); copy_error != "" {
				return result, copy_error
			}
		}
		maker := Duo_Maker{clip = clips[side], skeleton = job.slots[side].job.target}
		slot := &setup.slots[side]
		take := request.slots[side].clip
		if take == "" {
			take = slot.source.clips[0].name
		}
		written, append_error := retarget_append(s, models[side], {
			file = slot.source.path,
			clips = {{clip = take, as_name = name}},
			maker = {data = &maker, make = duo_make},
			target_rig = &slot.onto,
			no_backup = made[side],
			graph_of = made[side] && strings.has_suffix(strings.to_lower(request.slots[side].target, context.temp_allocator), ".vmdl") ? request.slots[side].target : "",
			contacts = slot.options.contacts,
			no_motion_extraction = request.no_motion_extraction,
		}, engine_path, allocator)
		r.written = written
		if append_error != "" {
			return result, append_error
		}
	}
	return result, ""
}

// A new model at out from a target: its VMDL copied, or another rig file
// exported without clips.
@(private = "file")
duo_make_model :: proc(s: Services, target, out, engine_path: string, allocator := context.allocator) -> (made: bool, error: string) {
	if strings.has_suffix(strings.to_lower(target, context.temp_allocator), ".vmdl") {
		text, ok := s.files.read_file(target, context.temp_allocator)
		if !ok || !write_bytes(s, out, text) {
			return false, fmt.aprintf("cannot copy %s to %s", target, out)
		}
		return true, ""
	}
	_, export_error := retarget_export(s, target, out, {no_clips = true}, engine_path, allocator)
	return export_error == "", export_error
}

// The clip a duo made, carried onto the model's skeleton by bone name when it
// is not the one it was made on.
@(private = "file")
Duo_Maker :: struct {
	clip:     domain.Clip,
	skeleton: domain.Skeleton,
}

@(private = "file")
duo_make :: proc(data: rawptr, s: Services, source: Retarget_Source, index: int, model: Retarget_Source, allocator := context.allocator) -> (clip: domain.Clip, error: string) {
	maker := (^Duo_Maker)(data)
	if domain.same_rig(maker.skeleton, model.skeleton) {
		return domain.clone_clip(maker.clip, allocator), ""
	}
	carried, shared := carry_clip(maker.clip, maker.skeleton, model.skeleton)
	if shared == 0 {
		return {}, fmt.aprintf("%s shares no bone with the retargeted character", filepath.base(model.path))
	}
	return domain.clone_clip(carried, allocator), ""
}
