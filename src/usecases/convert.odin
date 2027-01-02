package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"

import "../domain"
import "../formats/bvh"
import "../formats/fbx"
import "../formats/gltf"
import "../formats/mmd"
import "../formats/model"

// The file converter: FBX, BVH, glTF and GLB, and MikuMikuDance's models and
// motions, read by the readers every tool shares and written as FBX, glTF, GLB
// or BVH with all the new format can hold. What it cannot is said.

// A file read for conversion.
Conversion :: struct {
	source:    Retarget_Source,
	// What it is, in words: "MMD motion".
	kind:      string,
	clips:     []model.Clip,
	materials: []model.Source_Material,
	embedded:  []model.Embedded_Texture,
	// Where its textures are looked for: an MMD motion's are its model's.
	textures_from: string,
	// What of the file no format gets.
	left:      []string,
}

CONVERT_READS := [?]string{".fbx", ".bvh", ".gltf", ".glb", ".vrm", ".pmx", ".pmd", ".vmd", ".vpd"}

convert_reads :: proc(path: string) -> bool {
	extension := strings.to_lower(filepath.ext(path), context.temp_allocator)
	for e in CONVERT_READS {
		if e == extension {
			return true
		}
	}
	return false
}

// An MMD motion or pose, which has no skeleton of its own.
convert_needs_model :: proc(path: string) -> bool {
	extension := filepath.ext(path)
	return strings.equal_fold(extension, ".vmd") || strings.equal_fold(extension, ".vpd")
}

// Reads a file and all its clips, or none of them for a caller that has its
// own. motion_model is the PMX or PMD of an MMD motion, "" for the one beside
// it.
convert_open :: proc(s: Services, path: string, motion_model := "", allocator := context.allocator, clips := true) -> (session: Conversion, error: string) {
	context.allocator = allocator
	extension := strings.to_lower(filepath.ext(path), context.temp_allocator)
	if !convert_reads(path) {
		if extension == ".mmd" {
			return {}, "MikuMikuDance models are .pmx or .pmd files and its motions .vmd files: open one of those."
		}
		return {}, fmt.aprintf("%s is not a file the converter reads: choose an FBX, BVH, glTF, GLB, PMX, PMD or VMD.", filepath.base(path))
	}
	if motion_model != "" && !strings.equal_fold(filepath.ext(motion_model), ".pmx") && !strings.equal_fold(filepath.ext(motion_model), ".pmd") {
		return {}, fmt.aprintf("%s is not an MMD model: choose the motion's .pmx or .pmd.", filepath.base(motion_model))
	}
	source := &session.source
	source^, error = retarget_open(s, path, allocator, static_meshes = true, motion_model = motion_model)
	if error != "" {
		return
	}
	if convert_needs_model(path) && source.companion == "" {
		return {}, fmt.aprintf("%s is a motion without a skeleton: choose the .pmx or .pmd model it was made for, or put that one model beside it.", filepath.base(path))
	}
	if len(source.skeleton.bones) == 0 && len(source.meshes) == 0 {
		return {}, fmt.aprintf("%s has no skeleton and no mesh to convert.", filepath.base(path))
	}
	session.clips = make([]model.Clip, clips ? len(source.clips) : 0)
	files: Clip_Files
	defer clip_files_close(&files)
	for &clip, i in session.clips {
		if clip, error = retarget_load_clip(s, source^, i, files = &files); error != "" {
			return
		}
		if clip.name == "" || clip.name == "motion" {
			// Such a file has the one motion, which goes by the file's name.
			clip.name = len(source.clips) == 1 ? strings.clone(filepath.stem(path)) : clip.name
		}
	}
	session.textures_from = path
	left := make([dynamic]string)
	// Kept with the session: embedded textures and names point into it.
	data, _ := s.files.read_file(path, allocator)
	switch extension {
	case ".fbx":
		session.kind = "FBX"
		session.materials, session.embedded, _ = fbx.read_scene_materials(data)
	case ".gltf", ".glb", ".vrm":
		session.kind = extension == ".gltf" ? "glTF" : extension == ".glb" ? "GLB" : "VRM"
		folder := Folder_Loader{s, filepath.dir(path)}
		session.materials, session.embedded, _ = gltf.read_scene_materials(data, path, {load_relative, &folder})
	case ".bvh":
		session.kind = "BVH"
	case:
		motion := convert_needs_model(path)
		session.kind = extension == ".vmd" ? "MMD motion" : extension == ".vpd" ? "MMD pose" : "MMD model"
		if motion {
			session.textures_from = source.companion
			data, _ = s.files.read_file(source.companion, allocator)
		}
		m, model_error := mmd.read_model(data, allocator)
		if model_error != "" {
			return {}, strings.clone(model_error)
		}
		if len(source.meshes) == 1 {
			source.meshes[0].morphs = mmd.mesh_morphs(m)
		}
		for text in mmd.left_out(m) {
			append(&left, strings.clone(text))
		}
	}
	if len(session.materials) != len(source.materials) {
		session.materials = nil
	}
	session.materials = convert_source_materials(source^, session.materials, &session.embedded)
	session.left = left[:]
	return
}

// The file's materials with all their maps, or made from what the scene knows
// of them, each drawn as its texture's alpha asks where the file does not say.
@(private)
convert_source_materials :: proc(source: Retarget_Source, read: []model.Source_Material, embedded: ^[]model.Embedded_Texture) -> []model.Source_Material {
	out := make([]model.Source_Material, len(source.materials))
	carried := make([dynamic]model.Embedded_Texture)
	append(&carried, ..embedded^)
	for m, i in source.materials {
		if read != nil {
			out[i] = read[i]
		} else {
			out[i] = model.SOURCE_MATERIAL_DEFAULT
			out[i].name = m.name
			out[i].color_factor = m.base_color.rgb
			out[i].opacity_factor = m.base_color.a
			if m.texture >= 0 && m.texture < len(source.textures) {
				t := source.textures[m.texture]
				out[i].color_texture = t.path
				if len(t.data) > 0 {
					out[i].color_texture = fmt.aprintf("texture_%d", m.texture)
					append(&carried, model.Embedded_Texture{out[i].color_texture, t.data})
				}
			}
		}
		o := &out[i]
		if o.name == "" {
			o.name = fmt.aprintf("material_%d", i)
		}
		o.double_sided ||= m.double_sided
		if !o.alpha_test && !o.translucent {
			o.alpha_test, o.translucent = m.alpha == .Mask, m.alpha == .Blend
			if o.alpha_test {
				o.alpha_cutoff = m.alpha_cutoff
			}
		}
	}
	embedded^ = carried[:]
	return out
}

// What of the file format cannot hold, or animation_only leaves, a line each.
convert_left_out :: proc(session: ^Conversion, format: domain.Convert_Format, animation_only := false, allocator := context.allocator) -> []string {
	context.allocator = allocator
	out := make([dynamic]string)
	source := &session.source
	morphs, triangles := 0, 0
	for m in source.meshes {
		morphs += len(m.morphs)
		triangles += len(m.indices) / 3
	}
	if format == .BVH {
		if len(source.meshes) > 0 {
			append(&out, fmt.aprintf("The mesh (%d triangles), its skin weights%s and %d material%s: a BVH holds only a skeleton and its motion.", triangles, morphs > 0 ? ", morphs" : "", len(session.materials), len(session.materials) == 1 ? "" : "s"))
		}
		scaled := false
		for clip in session.clips {
			for v, i in clip.scales {
				rest := source.skeleton.bones[i % clip.bone_count].rest.scale
				d := v - rest
				scaled ||= max(abs(d.x), abs(d.y), abs(d.z)) > 1e-3 * max(abs(rest.x), abs(rest.y), abs(rest.z))
			}
		}
		if scaled {
			append(&out, strings.clone("The bones' changes of size: a BVH has none."))
		}
		append(&out, strings.clone("The bones' own axes: in a BVH every joint is straight at rest."))
	}
	if format != .BVH && animation_only {
		if len(source.meshes) > 0 {
			append(&out, fmt.aprintf("The mesh (%d triangles), its skin weights%s and %d material%s with their textures: only the skeleton and the clips are kept.", triangles, morphs > 0 ? ", morphs and their motion" : "", len(session.materials), len(session.materials) == 1 ? "" : "s"))
		}
	} else if format == .FBX {
		for m in session.materials {
			if m.unlit {
				append(&out, strings.clone("That materials are unlit: an FBX cannot say so."))
				break
			}
		}
	}
	for text in session.left {
		append(&out, strings.clone(text))
	}
	return out[:]
}

Conversion_Request :: struct {
	// The new file; its extension is the format.
	to:        string,
	// The clips taken, by name; every one when empty.
	clips:     []string,
	// None of them: the model alone.
	no_clips:  bool,
	// The skeleton and the clips, without the meshes and what is on them.
	animation_only: bool,
	// A file for each clip, named after it, as a BVH always has them.
	split_clips: bool,
	// Files that are there are written over, a copy of each kept: all of them,
	// or only those named.
	overwrite: bool,
	replace:   []string,
	dry_run:   bool,
	// Counts the clips done. Stopped, what was done by then is kept where each
	// clip is a file of its own; else nothing is written.
	progress:  ^Progress,
}

Conversion_Written :: struct {
	format:  domain.Convert_Format,
	// The main file first.
	files:   []string,
	written: bool,
	// Nothing was written because of these, which are there already.
	existing: []string,
	bones, meshes, triangles, materials, morphs, clips, frames: int,
	// What the new file does not have, and what else changed.
	left:    []string,
	notes:   []string,
}

convert_write :: proc(s: Services, session: ^Conversion, request: Conversion_Request, allocator := context.allocator) -> (result: Conversion_Written, error: string) {
	context.allocator = allocator
	source := &session.source
	format, known := domain.convert_format_of(request.to)
	if !known {
		return {}, "The new file is an .fbx, .glb, .gltf or .bvh."
	}
	// The folder is what exists: a new file has no path to look up yet.
	to := join({s.files.absolute_path(filepath.dir(request.to), context.temp_allocator), filepath.base(request.to)}, context.temp_allocator)
	if to == s.files.absolute_path(source.path, context.temp_allocator) {
		return {}, "The new file is the one being converted. Choose another name."
	}
	if format == .BVH && len(source.skeleton.bones) == 0 {
		return {}, fmt.aprintf("%s has no skeleton, and a BVH holds nothing else.", filepath.base(source.path))
	}
	if request.animation_only && len(source.skeleton.bones) == 0 {
		return {}, fmt.aprintf("%s has no skeleton, so there is no animation to keep without its mesh.", filepath.base(source.path))
	}
	clips := make([dynamic]model.Clip, context.temp_allocator)
	for wanted in request.clips {
		found := false
		for clip in session.clips {
			if strings.equal_fold(clip.name, wanted) {
				append(&clips, clip)
				found = true
				break
			}
		}
		if !found {
			return {}, fmt.aprintf("%s has no clip named %s.", filepath.base(source.path), wanted)
		}
	}
	if len(request.clips) == 0 && !request.no_clips {
		append(&clips, ..session.clips)
	}
	notes := make([dynamic]string)
	left := make([dynamic]string)
	append(&left, ..convert_left_out(session, format, request.animation_only))
	for note in source.notes {
		// Said with what is left out.
		if note != MMD_PHYSICS_NOTE {
			append(&notes, note)
		}
	}

	if source.turned != "" {
		append(&notes, strings.clone(source.turned))
	}

	meshes := source.meshes
	if request.animation_only {
		meshes = nil
		for &clip in clips {
			clip.morphs = nil
		}
		if len(clips) == 0 && format != .BVH {
			append(&notes, strings.clone("No motion was taken: the new file holds only the skeleton."))
		}
	}
	converted, scene_error := domain.convert_scene(source.skeleton, meshes, clips[:], filepath.stem(source.path), context.temp_allocator)
	if scene_error != "" {
		return {}, strings.clone(scene_error)
	}
	converted.character.source_path = session.textures_from
	if !request.animation_only {
		converted.character.materials = session.materials
		converted.character.embedded_textures = session.embedded
	}
	if converted.renamed > 0 {
		append(&notes, fmt.aprintf("%d bone%s or clip%s had no name or one used twice, and got a number.", converted.renamed, converted.renamed == 1 ? "" : "s", converted.renamed == 1 ? "" : "s"))
	}
	result.format = format
	result.bones, result.clips = len(converted.skeleton.bones), len(clips)
	for clip in clips {
		result.frames += clip.frames
	}
	if format != .BVH {
		result.meshes, result.materials = len(converted.character.meshes), len(converted.character.materials)
		for m in converted.character.meshes {
			result.triangles += len(m.triangles) / 3
			result.morphs += len(m.morphs)
		}
	}

	if format != .BVH && request.split_clips && len(clips) > 1 {
		files: []string
		if files, result.existing, error = convert_split(s, &converted, to, format, request, &left, &notes); error != "" {
			return {existing = result.existing}, error
		}
		result.files, result.left, result.notes, result.written = files, left[:], notes[:], !request.dry_run
		// Stopped, those that came after are not in it.
		result.clips, result.frames = len(files), 0
		for clip in clips[:len(files)] {
			result.frames += clip.frames
		}
		return
	}
	outputs: []Arm_Output
	if format == .BVH {
		list := make([]Arm_Output, max(len(clips), 1), context.temp_allocator)
		paths := convert_clip_paths(to, converted.clips, context.temp_allocator)
		if len(clips) == 0 {
			list[0] = {to, transmute([]byte)bvh.write(converted.skeleton, nil, context.temp_allocator)}
			append(&notes, strings.clone("No motion was taken: the BVH holds the rest pose."))
		}
		for clip, i in converted.clips {
			path := to
			if len(clips) > 1 {
				// A BVH holds one motion: each clip is a file.
				path = paths[i]
			}
			if request.progress != nil {
				if progress_cancelled(request.progress) {
					if i == 0 {
						return {}, strings.clone("Stopped. Nothing was written.")
					}
					append(&notes, fmt.aprintf("Stopped: %d of the %d clips are saved.", i, len(clips)))
					list = list[:i]
					// Those that came after are not in it.
					result.clips, result.frames = i, 0
					for done in clips[:i] {
						result.frames += done.frames
					}
					break
				}
				sync.atomic_store(&request.progress.count, i)
			}
			list[i] = {path, transmute([]byte)bvh.write(converted.skeleton, clip, context.temp_allocator)}
		}
		if len(clips) > 1 {
			append(&notes, fmt.aprintf("A BVH holds one motion, so the %d clips are a file each.", len(clips)))
		}
		outputs = list
	} else {
		missing := make([dynamic]string, context.temp_allocator)
		outputs, error = converted_files(s, &converted, to, format, &missing, context.temp_allocator)
		if error != "" {
			return {}, strings.clone(error)
		}
		for m in missing {
			append(&left, fmt.aprintf("The texture %s: it was not found.", m))
		}
	}
	if format != .BVH && request.progress != nil && progress_cancelled(request.progress) {
		return {}, strings.clone("Stopped. Nothing was written.")
	}
	files := make([]string, len(outputs))
	for o, i in outputs {
		files[i] = strings.clone(o.path)
	}
	if result.existing, error = convert_make_way(s, files, request, &notes); error != "" {
		return {existing = result.existing}, error
	}
	result.files, result.left, result.notes = files, left[:], notes[:]
	if request.dry_run {
		return
	}
	for o in outputs {
		if !s.files.make_directory(filepath.dir(o.path)) || !s.files.write_file(o.path, o.data) {
			return {}, fmt.aprintf("Could not write %s.", o.path)
		}
	}
	result.written = true
	return
}

// Keeps a copy of what the new files are written over, where that was asked for.
// Else they are existing, and nothing is to be written.
@(private = "file")
convert_make_way :: proc(s: Services, files: []string, request: Conversion_Request, notes: ^[dynamic]string) -> (existing: []string, error: string) {
	there, old := make([dynamic]string), make([dynamic]string, context.temp_allocator)
	for path in files {
		kind := s.files.kind(path)
		switch {
		case kind == .Missing:
		case kind == .File && (request.overwrite || slice.contains(request.replace, path)):
			append(&old, path)
		case:
			append(&there, strings.clone(path))
		}
	}
	switch len(there) {
	case 0:
	case 1:
		return there[:], fmt.aprintf("%s already exists.", there[0])
	case:
		return there[:], fmt.aprintf("%s and %d more of the files already exist.", there[0], len(there) - 1)
	}
	stamp := backup_stamp()
	for path in old {
		kept := backup_path(s, path, stamp)
		if !request.dry_run && !s.files.copy_file(path, kept) {
			return nil, fmt.aprintf("Could not copy %s to %s first. Nothing was written.", path, kept)
		}
		if len(old) == 1 {
			append(notes, fmt.aprintf("The %s that was there is kept as %s.", filepath.base(path), filepath.base(kept)))
		}
	}
	if len(old) > 1 {
		append(notes, fmt.aprintf("The %d files that were there are kept beside the new ones, as NAME.%s.bak.", len(old), stamp))
	}
	return nil, ""
}

// Where clips that are files of their own go. Names that come to one file are
// numbered, also those that only differ in case: on Windows and macOS they are
// one.
@(private = "file")
convert_clip_paths :: proc(to: string, clips: []model.Clip, allocator := context.allocator) -> []string {
	extension := filepath.ext(to)
	names := make([dynamic]string, 0, len(clips), context.temp_allocator)
	paths := make([]string, len(clips), allocator)
	for clip, i in clips {
		name, _ := domain.unique_name(convert_file_name(clip.name), names[:], context.temp_allocator)
		append(&names, name)
		paths[i] = strings.concatenate({to[:len(to) - len(extension)], "_", name, extension}, allocator)
	}
	return paths
}

// Writes each clip to a file of its own, one after another: one that is done
// stays, whatever comes after it.
@(private = "file")
convert_split :: proc(s: Services, converted: ^domain.Converted, to: string, format: domain.Convert_Format, request: Conversion_Request, left, notes: ^[dynamic]string) -> (files, existing: []string, error: string) {
	files = convert_clip_paths(to, converted.clips)
	every := make([dynamic]string, context.temp_allocator)
	append(&every, ..files)
	if format == .GLTF {
		for path in files {
			// What it holds is in a file beside it.
			append(&every, strings.concatenate({strings.trim_suffix(path, filepath.ext(path)), ".bin"}, context.temp_allocator))
		}
	}
	if existing, error = convert_make_way(s, every[:], request, notes); error != "" {
		return nil, existing, error
	}
	append(notes, fmt.aprintf("The %d clips are a file each.", len(files)))
	if request.dry_run {
		return
	}
	result := context.allocator
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	for path, i in files {
		if request.progress != nil {
			if progress_cancelled(request.progress) {
				append(notes, fmt.aprintf("Stopped: %d of the %d clips are saved.", i, len(files), allocator = result))
				return files[:i], nil, i == 0 ? strings.clone("Stopped. Nothing was written.", result) : ""
			}
			sync.atomic_store(&request.progress.count, i)
		}
		virtual.arena_free_all(&arena)
		one := converted^
		one.clips = converted.clips[i:][:1]
		missing := make([dynamic]string)
		outputs: []Arm_Output
		if outputs, error = converted_files(s, &one, path, format, &missing); error != "" {
			return nil, nil, strings.clone(error, result)
		}
		if i == 0 {
			for m in missing {
				append(left, fmt.aprintf("The texture %s: it was not found.", m, allocator = result))
			}
		}
		for o in outputs {
			// A texture in the clip's own folder: known only now.
			if s.files.kind(o.path) == .File && !slice.contains(every[:], o.path) {
				if data, read := s.files.read_file(o.path, context.allocator); read && string(data) == string(o.data) {
					continue
				}
				if kept := backup_path(s, o.path, backup_stamp()); !s.files.copy_file(o.path, kept) {
					return nil, nil, fmt.aprintf("Could not copy %s to %s first.", o.path, kept, allocator = result)
				}
			}
			if !s.files.make_directory(filepath.dir(o.path)) || !s.files.write_file(o.path, o.data) {
				return nil, nil, fmt.aprintf("Could not write %s.", o.path, allocator = result)
			}
		}
	}
	return
}

convert_file_name :: proc(name: string) -> string {
	out := strings.builder_make(context.temp_allocator)
	for r in name {
		switch r {
		case '/', '\\', ':', '*', '?', '"', '<', '>', '|', ' ', 0 ..< 32:
			strings.write_byte(&out, '_')
		case:
			strings.write_rune(&out, r)
		}
	}
	return strings.to_string(out)
}
