// Where clips an animation tool made go: into the model when that is asked,
// beside the drawn ones, or to a new file. A drawn clip is never changed.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../formats/dmx"

// Where new clips go when the user does not say: beside the model, with what
// was done behind its name, in its own format, or as the files s&box reads for
// a VMDL.
anim_made_path :: proc(model_path, suffix: string, allocator := context.allocator) -> string {
	extension := strings.to_lower(filepath.ext(model_path), context.temp_allocator)
	switch extension {
	case ".vmdl", ".dmx":
		extension = ".dmx"
	case ".vrm":
		extension = ".glb"
	}
	return strings.concatenate({model_path[:len(model_path) - len(filepath.ext(model_path))], suffix, extension}, allocator)
}

// Writes clips made on a session's model: into the model itself when to is that
// VMDL (suffix behind their names beside the drawn ones, the model backed up),
// else to a new file: .dmx (one for each clip), .fbx, .glb, .gltf or .bvh.
anim_write_clips :: proc(s: Services, session: Anim_Session, clips: []domain.Clip, to, suffix: string, overwrite: bool, engine_path: string, allocator := context.allocator) -> (files: []string, notes: []string, error: string) {
	context.allocator = allocator
	source := session.source
	target := s.files.absolute_path(to, context.temp_allocator)
	own := s.files.absolute_path(source.path, context.temp_allocator)
	written := make([dynamic]string)
	said := make([dynamic]string)
	switch strings.to_lower(filepath.ext(to), context.temp_allocator) {
	case ".vmdl":
		if target != own {
			return nil, nil, fmt.aprintf("%s is not the model the clips were made on: they go into that one, or to a new .dmx, .fbx, .glb, .gltf or .bvh", filepath.base(to))
		}
		for clip, i in clips {
			clip := clip
			request := Append_Request {
				file      = source.path,
				no_backup = i > 0,
				maker     = {data = &clip, make = proc(data: rawptr, s: Services, source: Retarget_Source, index: int, model: Retarget_Source, allocator := context.allocator) -> (domain.Clip, string) {
						return (^domain.Clip)(data)^, ""
					}},
			}
			wanted := Append_Clip{clip = clip.name, as_name = strings.concatenate({clip.name, suffix})}
			own_clips := len(source.clips) - session.added
			for c, k in source.clips[own_clips:] {
				if c.name != clip.name {
					continue
				}
				// A clip from another file; one that is alone in it goes by the
				// file's name here.
				request.file = source.clip_sources[own_clips + k].file
				alone := 0
				for other in source.clip_sources[own_clips:] {
					alone += int(other.file == request.file)
				}
				if alone == 1 {
					wanted.clip = ""
				}
			}
			request.clips = {wanted}
			result, append_error := retarget_append(s, source.path, request, engine_path)
			if append_error != "" {
				return written[:], said[:], append_error
			}
			for f in result.files {
				append(&written, f.path)
			}
			append(&said, ..result.notes)
		}
	case ".dmx":
		stem := target[:len(target) - len(".dmx")]
		for clip in clips {
			path := len(clips) == 1 ? strings.clone(target) : strings.concatenate({stem, "_", convert_file_name(clip.name), ".dmx"})
			if s.files.kind(path) != .Missing && (!overwrite || anim_is_source(s, source, path)) {
				return written[:], said[:], fmt.aprintf("%s already exists", path)
			}
			skeleton, in_file := file_units(source.skeleton, clip, source.kind == .VMDL ? source.model_scale : 1)
			if !write_bytes(s, path, dmx.write_animation(skeleton, in_file, clip.name, allocator = context.temp_allocator)) {
				return written[:], said[:], fmt.aprintf("cannot write %s", path)
			}
			append(&written, path)
		}
	case:
		if anim_is_source(s, source, target) {
			return nil, nil, fmt.aprintf("%s holds the clips as drawn: choose another name", filepath.base(to))
		}
		conversion := Conversion{source = source}
		if convert_reads(source.path) {
			// With its materials and textures, if it reads as the same model.
			opened, open_error := convert_open(s, source.path)
			if open_error == "" && len(opened.source.skeleton.bones) == len(source.skeleton.bones) {
				conversion = opened
			}
		}
		conversion.clips = clips
		result, write_error := convert_write(s, &conversion, {to = to, overwrite = overwrite, animation_only = source.kind == .VMDL})
		if write_error != "" {
			return nil, nil, write_error
		}
		append(&written, ..result.files)
		append(&said, ..result.notes)
	}
	return written[:], said[:], ""
}

// Whether a file is the model or one the clips were read from.
@(private = "file")
anim_is_source :: proc(s: Services, source: Retarget_Source, path: string) -> bool {
	for from in source.clip_sources {
		if from.file != "" && s.files.absolute_path(from.file, context.temp_allocator) == path {
			return true
		}
	}
	return path == s.files.absolute_path(source.path, context.temp_allocator)
}
