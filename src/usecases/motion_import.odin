package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../domain/motion"

Motion_Import_Request :: struct {
	// FBX, BVH, glTF/GLB, VRM, MMD, VMDL and the other motion files toolgun reads.
	path:      string,
	// The clip by its name; "" for the file's first.
	clip:      string,
	// The .clip.json to write.
	to:        string,
	engine:    string,
	overwrite: bool,
}

Motion_Import_Result :: struct {
	path:    string,
	clip:    string,
	seconds: f32,
	// The file's clips, when it has several.
	clips:   []string,
}

// Whether a motion file is already one MotionBricks takes as it is.
motion_clip_ready :: proc(path: string) -> bool {
	return strings.has_suffix(path, ".clip.json")
}

// Where a motion file's clip goes in folder: under its own name, or with a
// number after it when another clip has that name. Two files called walk.bvh
// are two clips, and poses may use the first.
motion_clip_free_path :: proc(s: Services, folder, path, clip: string, allocator := context.allocator) -> string {
	name := strings.trim_suffix(motion.clip_file(path, clip, context.temp_allocator), ".clip.json")
	to := fmt.aprintf("%s/%s.clip.json", folder, name, allocator = allocator)
	for i := 2; s.files.kind(to) != .Missing; i += 1 {
		delete(to, allocator)
		to = fmt.aprintf("%s/%s_%d.clip.json", folder, name, i, allocator = allocator)
	}
	return to
}

// The clips of a motion file, by name.
motion_clip_names :: proc(s: Services, path, engine: string, allocator := context.allocator) -> (names: []string, error: string) {
	source, open_error := retarget_open(s, path, allocator, engine, images = false)
	if open_error != "" {
		return nil, open_error
	}
	names = make([]string, len(source.clips), allocator)
	for clip, i in source.clips {
		names[i] = clip.name
	}
	return names, ""
}

// Moves one clip of a motion file onto the SOMA skeleton and writes it as a
// clip MotionBricks' poses can take.
motion_clip_import :: proc(s: Services, request: Motion_Import_Request, allocator := context.allocator) -> (result: Motion_Import_Result, error: string) {
	context.allocator = allocator
	if !strings.has_suffix(request.to, ".clip.json") {
		return {}, "The new clip's name must end in .clip.json."
	}
	if !request.overwrite && s.files.kind(request.to) != .Missing {
		return {}, fmt.aprintf("%s already exists.", request.to)
	}
	source, open_error := retarget_open(s, request.path, allocator, request.engine, images = false)
	if open_error != "" {
		return {}, open_error
	}
	name := filepath.base(request.path)
	if len(source.clips) == 0 {
		return {}, fmt.aprintf("%s has no animation.", name)
	}
	at := 0
	names := make([]string, len(source.clips))
	found := request.clip == ""
	for clip, i in source.clips {
		names[i] = clip.name
		if !found && strings.equal_fold(clip.name, request.clip) {
			at, found = i, true
		}
	}
	if !found {
		return {}, fmt.aprintf("%s has no clip named %s. It has %s.", name, request.clip, strings.join(names, ", "))
	}
	clip, clip_error := retarget_load_clip(s, source, at)
	if clip_error != "" {
		return {}, clip_error
	}
	if clip.frames == 0 {
		return {}, fmt.aprintf("%s is empty.", clip.name)
	}
	presets := retarget_presets(s)
	from, rig_error := retarget_rig(source, presets)
	if rig_error != "" {
		return {}, rig_error
	}
	for role in domain.Role.Hips ..= domain.LAST_CORE_ROLE {
		#partial switch role {
		case .Hips, .Upper_Arm_L, .Forearm_L, .Hand_L, .Upper_Arm_R, .Forearm_R, .Hand_R, .Thigh_L, .Calf_L, .Foot_L, .Thigh_R, .Calf_R, .Foot_R:
			if from.mapping.bones[role] < 0 {
				return {}, fmt.aprintf("%s does not look like a person: its %s was not found. Convert it in the Retargeter first, where you can choose the bones.", name, domain.ROLE_NAMES[role])
			}
		}
	}
	soma := Retarget_Source{path = "soma", kind = .BVH, skeleton = motion.soma_skeleton(), model_scale = 1}
	onto := retarget_rig_mapped(soma, motion.soma_mapping(), "", presets)
	moved, _ := retarget_clip(from, onto, clip, domain.DEFAULT_RETARGET_OPTIONS)
	if moved.fps != motion.CLIP_RATE {
		moved = domain.resample_clip(moved, motion.CLIP_RATE, 1)
	}
	text := motion.clip_write(moved, fmt.tprintf("%s (%s), retargeted to SOMA by Toolgun", name, clip.name))
	if !s.files.make_directory(filepath.dir(request.to)) || !s.files.write_file(request.to, transmute([]byte)text) {
		return {}, fmt.aprintf("cannot write %s", request.to)
	}
	return {path = request.to, clip = clip.name, seconds = f32(max(moved.frames - 1, 0)) / motion.CLIP_RATE, clips = names}, ""
}
