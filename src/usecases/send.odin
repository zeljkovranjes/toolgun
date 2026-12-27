package usecases

import "core:encoding/endian"
import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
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

// clip_name "" is the file's first clip; from and to are seconds of it.
send_clip :: proc(s: Services, path, clip_name, folder: string, from: f32 = 0, to: f32 = 0, engine := "", allocator := context.allocator) -> (r: Send_Result, error: string) {
	keep := allocator
	context.allocator = context.temp_allocator
	fail :: proc(text: string, keep: type_of(context.allocator)) -> string {return strings.clone(text, keep)}
	// One that fails leaves nothing of the last one to be shown instead.
	_ = s.files.remove_all(join({folder, "send.json"}, context.temp_allocator))
	skeleton, model_path, skeleton_error := send_skeleton_read(s, folder)
	if skeleton_error != "" {
		return r, fail(skeleton_error, keep)
	}
	source, open_error := retarget_open(s, path, context.temp_allocator, engine, images = false)
	if open_error != "" {
		return r, fail(open_error, keep)
	}
	index := len(source.clips) > 0 ? 0 : -1
	if clip_name != "" {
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
	if same_bones(source.skeleton, skeleton) {
		r.as_is = true
	}
	// Its mesh says how wide the character is, for hands and feet.
	target := Retarget_Source{path = "character", skeleton = skeleton, model_scale = 1}
	if model_path != "" {
		if found, problem := retarget_open(s, model_path, context.temp_allocator, engine, images = false); problem == "" && same_bones(found.skeleton, skeleton) {
			target = found
		}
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
	r.frames, r.fps = out.frames, out.fps
	return r, fail(send_write(s, folder, r.name, target.skeleton, skeleton, out), keep)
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

// Every bone in every frame, from its parent, in inches: send.f32, and what it
// is in send.json, which is written last.
@(private = "file")
send_write :: proc(s: Services, folder, name: string, from, onto: domain.Skeleton, clip: domain.Clip) -> string {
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
	if !s.files.write_file(join({folder, "send.f32"}, context.temp_allocator), data) || !s.files.write_file(join({folder, "send.json"}, context.temp_allocator), transmute([]byte)strings.to_string(b)) {
		return fmt.tprintf("Cannot write into %s.", folder)
	}
	return ""
}
