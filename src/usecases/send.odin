package usecases

import "core:encoding/endian"
import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../domain/weapon"
import "../formats/model"
import "../jsondoc"

// An animation file onto a character of the movie that is open in s&box. The
// editor writes the character's skeleton.json into its folder of
// PROJECT/.toolgun/hold; the clip is carried onto it and left beside it, and
// the editor shows it from the playhead on, to be applied there.

Send_Result :: struct {
	name:    string,
	frames:  int,
	fps:     f32,
	// The preset the file's bones were recognised by, "" for their names.
	preset:  string,
	// It is on the same bones already.
	as_is:   bool,
}

// The file an animation is read from: itself, or for a saved capture
// (.hmotion) the FBX beside it, else one made of it beside Toolgun's settings.
send_animation :: proc(s: Services, path: string, progress: ^Progress = nil, allocator := context.allocator) -> (file, error: string) {
	if !strings.equal_fold(filepath.ext(path), ".hmotion") {
		return strings.clone(path, allocator), ""
	}
	name := path[:len(path) - len(".hmotion")]
	if beside := strings.concatenate({name, ".fbx"}, context.temp_allocator); s.files.kind(beside) == .File {
		return strings.clone(beside, allocator), ""
	}
	folder := join({s.env.config_directory(context.temp_allocator), "send"}, context.temp_allocator)
	made := join({folder, file_word(filepath.base(name), s.files.absolute_path(path, context.temp_allocator))}, context.temp_allocator)
	file = strings.concatenate({made, ".fbx"}, allocator)
	saved, _ := s.files.modified(path)
	if at, ok := s.files.modified(file); ok && at >= saved {
		return file, ""
	}
	// The capture never writes over one.
	_ = s.files.remove_all(file)
	_ = s.files.remove_all(strings.concatenate({made, ".hmotion"}, context.temp_allocator))
	if !s.files.make_directory(folder) {
		return "", fmt.aprintf("Cannot write into %s.", folder, allocator = allocator)
	}
	return file, mocap_run(s, {input = path, output = file, smooth = .8, camera = "auto"}, {}, progress, allocator)
}

// clip_name "" is the file's first clip; from and to are seconds of it. take is
// the clip's place in the file, for names that are there twice.
send_clip :: proc(s: Services, path, clip_name, folder: string, from: f32 = 0, to: f32 = 0, engine := "", allocator := context.allocator, take := -1, progress: ^Progress = nil) -> (r: Send_Result, error: string) {
	keep := allocator
	context.allocator = context.temp_allocator
	fail :: proc(text: string, keep: type_of(context.allocator)) -> string {return strings.clone(text, keep)}
	// One that fails leaves nothing of the last one to be shown instead.
	_ = s.files.remove_all(join({folder, "send.json"}, context.temp_allocator))
	target, target_error := send_target(s, folder, engine)
	if target_error != "" {
		return r, fail(target_error, keep)
	}
	source, open_error := retarget_open(s, path, context.temp_allocator, engine, images = false)
	if open_error != "" {
		return r, fail(open_error, keep)
	}
	index := len(source.clips) > 0 ? 0 : -1
	if take >= 0 && take < len(source.clips) {
		index = take
	} else if clip_name != "" {
		index = -1
		for c, i in source.clips {
			if strings.equal_fold(c.name, clip_name) {
				index = i
			}
		}
	}
	if index < 0 {
		return r, fail(clip_name == "" ? fmt.tprintf("%s has no motion.", filepath.base(path)) : fmt.tprintf("%s has no clip named %s.", filepath.base(path), clip_name), keep)
	}
	clip, clip_error := retarget_load_clip(s, source, index, context.temp_allocator)
	if clip_error != "" {
		return r, fail(clip_error, keep)
	}
	if from > 0 || to > 0 {
		last := to > from ? int(to * clip.fps) : clip.frames - 1
		cut, ok := domain.trim_clip(clip, {first = int(from * clip.fps), last = min(last, clip.frames - 1)}, context.temp_allocator)
		if !ok {
			return r, fail("Nothing of the clip is left in that time.", keep)
		}
		clip = cut
	}
	r.name = strings.clone(source.clips[index].name, keep)
	if same_bones(source.skeleton, target.skeleton) {
		r.as_is = true
	}
	presets := retarget_presets(s, context.temp_allocator)
	onto, onto_error := retarget_rig(target, presets)
	if onto_error != "" {
		return r, fail(onto_error, keep)
	}
	carried, carried_error := retarget_rig(source, presets)
	if carried_error != "" {
		return r, fail(carried_error, keep)
	}
	r.preset = strings.clone(carried.preset, keep)
	out := clip
	if !r.as_is {
		fit := retarget_compatibility(carried.profile, onto.profile, carried.mapping, onto.mapping)
		options := domain.DEFAULT_RETARGET_OPTIONS
		if plan_error := retarget_plan_passes(s, fit, &onto, source.skeleton, {}, &options); plan_error != "" {
			return r, fail(plan_error, keep)
		}
		out, _ = retarget_clip(carried, onto, clip, options, context.temp_allocator)
	}
	if progress_cancelled(progress) {
		return r, fail("Cancelled", keep)
	}
	r.frames, r.fps = out.frames, out.fps
	return r, fail(send_write(s, folder, "send", r.name, r.as_is ? source.skeleton : target.skeleton, target.skeleton, out), keep)
}

// The character of a folder to put motion onto. Its mesh, when it is found,
// says how wide it is, for hands and feet.
@(private)
send_target :: proc(s: Services, folder, engine: string) -> (target: Retarget_Source, error: string) {
	skeleton, model_path, read_error := send_skeleton_read(s, folder)
	if read_error != "" {
		return target, read_error
	}
	if model_path != "" {
		if found, problem := retarget_open(s, model_path, context.temp_allocator, engine, images = false); problem == "" && same_bones(found.skeleton, skeleton) {
			return found, ""
		}
	}
	return {path = "character", skeleton = skeleton, model_scale = 1}, ""
}

// What the editor wrote of the character's movement, on the skeleton's bones.
@(private)
moves_read :: proc(s: Services, folder: string, onto: domain.Skeleton) -> (clip: domain.Clip, error: string) {
	damaged := "The movement from Movie Maker is damaged. Try it again."
	o, problem := read_object(s, join({folder, "moves.json"}, context.temp_allocator))
	if problem != "" {
		return clip, damaged
	}
	value, _ := jsondoc.get(o, "Bones")
	names, _ := value.(jsondoc.Array)
	frames := int(number(o, "Frames", 0))
	data, read := s.files.read_file(join({folder, "moves.f32"}, context.temp_allocator), context.temp_allocator)
	if !read || frames < 1 || len(names) == 0 || len(data) != frames * len(names) * 28 || number(o, "Fps", 0) < 1 {
		return clip, damaged
	}
	n := len(onto.bones)
	clip = {name = "Movie", fps = number(o, "Fps", 0), frames = frames, bone_count = n}
	clip.translations = make([][3]f32, frames * n, context.temp_allocator)
	clip.rotations = make([]quaternion128, frames * n, context.temp_allocator)
	clip.scales = make([][3]f32, frames * n, context.temp_allocator)
	scales := parent_scales(onto)
	unit := onto.unit_meters > 0 ? .0254 / onto.unit_meters : 1
	for bone, b in onto.bones {
		at := -1
		for v, i in names {
			if name, is := v.(string); is && name == bone.name {
				at = i
			}
		}
		for f in 0 ..< frames {
			t, q := bone.rest.translation, bone.rest.rotation
			if at >= 0 {
				x := xform_from(data[(f * len(names) + at) * 28:])
				if !weapon.finite3(x.pos) {
					return clip, damaged
				}
				t, q = x.pos * unit / scales[b], x.rot
			}
			clip.translations[f * n + b], clip.rotations[f * n + b], clip.scales[f * n + b] = t, q, bone.rest.scale
		}
	}
	return
}

@(private = "file")
send_skeleton_read :: proc(s: Services, folder: string) -> (skeleton: domain.Skeleton, model_path, error: string) {
	o, read_error := read_object(s, join({folder, "skeleton.json"}, context.temp_allocator))
	if read_error != "" {
		return skeleton, "", "s&box has not said yet how this character is built. Open the movie there, and update Hold item in the project if it is an older one."
	}
	value, _ := jsondoc.get(o, "Bones")
	list, _ := value.(jsondoc.Array)
	bones := make([]model.Bone, len(list))
	for v, i in list {
		b, _ := v.(jsondoc.Object)
		rest, ok := xform_of(b, "Rest")
		parent := -1
		for other, k in bones[:i] {
			if other.name == text_of(b, "Parent") {
				parent = k
			}
		}
		if !ok || text_of(b, "Name") == "" || text_of(b, "Parent") != "" && parent < 0 {
			return skeleton, "", "The character from s&box is damaged. Open the movie there again."
		}
		bones[i] = {name = strings.clone(text_of(b, "Name")), parent = parent, rest = {translation = rest.pos, rotation = rest.rot, scale = {1, 1, 1}}}
	}
	if len(bones) == 0 {
		return skeleton, "", "The character from s&box has no bones."
	}
	return {bones = bones, up_axis = .Z, unit_meters = .0254, unit_stated = true}, strings.clone(text_of(o, "Model")), ""
}

// Every bone in every frame, from its parent, in inches: FILE.f32, and what it
// is in FILE.json, which is written last.
@(private)
send_write :: proc(s: Services, folder, file, name: string, from, onto: domain.Skeleton, clip: domain.Clip) -> string {
	scales := parent_scales(from)
	unit := from.unit_meters > 0 ? from.unit_meters / .0254 : 1
	at := make([]int, len(onto.bones))
	for bone, i in onto.bones {
		at[i] = domain.find_bone(from, bone.name)
	}
	data := make([]byte, clip.frames * len(at) * 28)
	for f in 0 ..< clip.frames {
		for b, i in at {
			p, q := onto.bones[i].rest.translation, onto.bones[i].rest.rotation
			if b >= 0 {
				k := f * clip.bone_count + b
				p, q = clip.translations[k] * scales[b] * unit, clip.rotations[k]
			}
			for v, k in ([7]f32{p.x, p.y, p.z, q.x, q.y, q.z, q.w}) {
				endian.unchecked_put_u32le(data[(f * len(at) + i) * 28 + k * 4:], transmute(u32)v)
			}
		}
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "{{\n  \"Version\": 1,\n  \"Fps\": %v,\n  \"Frames\": %d,\n  \"Name\": ", clip.fps, clip.frames)
	put_json_text(&b, name)
	strings.write_string(&b, ",\n  \"Bones\": [")
	for bone, i in onto.bones {
		strings.write_string(&b, i > 0 ? ", " : "")
		put_json_text(&b, bone.name)
	}
	strings.write_string(&b, "]\n}\n")
	if !s.files.write_file(join({folder, strings.concatenate({file, ".f32"}, context.temp_allocator)}, context.temp_allocator), data) || !s.files.write_file(join({folder, strings.concatenate({file, ".json"}, context.temp_allocator)}, context.temp_allocator), transmute([]byte)strings.to_string(b)) {
		return fmt.tprintf("Cannot write into %s.", folder)
	}
	return ""
}
