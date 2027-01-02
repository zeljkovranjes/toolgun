// Where clips an animation tool made go: into the model when that is asked,
// beside the drawn ones, or to a new file. A drawn clip is never changed.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/dmx"
import "../formats/vmdl"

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

// The note on a clip in a model that says Toolgun made it: suffix is what is put
// behind its name.
anim_made_note :: proc(suffix: string, allocator := context.allocator) -> string {
	return strings.concatenate({vmdl.MADE_NOTE, strings.trim_prefix(suffix, "_")}, allocator)
}

// Writes clips made on a session's model: into the model itself when to is that
// VMDL (suffix behind their names beside the drawn ones, in place of those the
// same made before, the model backed up), else to a new file: .dmx (one for
// each clip), .fbx, .glb, .gltf or .bvh. With replace each takes the place of
// the model's own clip of its name, which keeps its settings and its events.
anim_write_clips :: proc(s: Services, session: Anim_Session, clips: []domain.Clip, to, suffix: string, overwrite: bool, engine_path: string, replace := false, allocator := context.allocator) -> (files: []string, notes: []string, error: string) {
	context.allocator = allocator
	source := session.source
	target := s.files.absolute_path(to, context.temp_allocator)
	own := s.files.absolute_path(source.path, context.temp_allocator)
	written := make([dynamic]string)
	said := make([dynamic]string)
	// A clip of a file may be called as one of the model's is.
	named := slice.clone(clips, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	for &clip in named {
		clip.name, _ = domain.unique_name(clip.name, names[:])
		append(&names, clip.name)
	}
	if replace && target != own {
		return nil, nil, fmt.aprintf("--replace is for the model's own clips: %s is not the model", filepath.base(to))
	}
	switch strings.to_lower(filepath.ext(to), context.temp_allocator) {
	case ".vmdl":
		if target != own {
			return nil, nil, fmt.aprintf("%s is not the model the clips were made on: they go into that one, or to a new .dmx, .fbx, .glb, .gltf or .bvh", filepath.base(to))
		}
		wanted := make([]Append_Clip, len(named), context.temp_allocator)
		for clip, i in named {
			wanted[i].as_name = replace ? clip.name : strings.concatenate({clip.name, suffix}, context.temp_allocator)
		}
		made := named
		result, append_error := retarget_append(s, source.path, {
			file = source.path, clips = wanted, made = true, note = replace ? "" : anim_made_note(suffix), swap = replace, swap_suffix = suffix,
			maker = {data = &made, make = proc(data: rawptr, s: Services, source: Retarget_Source, index: int, model: Retarget_Source, allocator := context.allocator) -> (domain.Clip, string) {
					return (^[]domain.Clip)(data)[index], ""
				}},
		}, engine_path)
		if append_error != "" {
			return nil, nil, append_error
		}
		for f in result.files {
			append(&written, f.path)
		}
		append(&said, ..result.notes)
		for c in result.clips {
			if c.replaced && replace {
				append(&said, fmt.aprintf("%s plays the new frames: its loop setting, its events and its place in the model stay", c.name))
			} else if c.replaced {
				append(&said, fmt.aprintf("%s, which an earlier run made, is replaced", c.name))
			}
		}
	case ".dmx":
		stem := target[:len(target) - len(".dmx")]
		clear(&names)
		for clip in named {
			name, _ := domain.unique_name(convert_file_name(clip.name), names[:])
			append(&names, name)
			path := len(named) == 1 ? strings.clone(target) : strings.concatenate({stem, "_", name, ".dmx"})
			if anim_is_source(s, source, path) {
				return written[:], said[:], fmt.aprintf("%s holds a clip as drawn: choose another --to", path)
			}
			if s.files.kind(path) != .Missing && !overwrite {
				return written[:], said[:], fmt.aprintf("%s already exists: add --overwrite, or choose another --to", path)
			}
			skeleton, in_file := file_units(source.skeleton, clip, source.kind == .VMDL ? source.model_scale : 1)
			if !write_bytes(s, path, dmx.write_animation(skeleton, in_file, clip.name, allocator = context.temp_allocator)) {
				return written[:], said[:], fmt.aprintf("cannot write %s", path)
			}
			append(&written, path)
		}
	case:
		if anim_is_source(s, source, target) {
			return nil, nil, fmt.aprintf("%s holds the clips as drawn: choose another --to", filepath.base(to))
		}
		if s.files.kind(target) != .Missing && !overwrite {
			return nil, nil, fmt.aprintf("%s already exists: add --overwrite, or choose another --to", to)
		}
		conversion := Conversion{source = source}
		if convert_reads(source.path) {
			// With its materials and textures, if it reads as the same model.
			opened, open_error := convert_open(s, source.path, clips = false)
			if open_error == "" && len(opened.source.skeleton.bones) == len(source.skeleton.bones) {
				conversion = opened
			}
		}
		conversion.clips = named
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
