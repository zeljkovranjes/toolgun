package usecases

import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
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
	// The passes keep what they find out about a body until the last of them is
	// done; the temporary allocator is emptied between them.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return r, "There is not enough memory."
	}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	fail :: proc(text: string, keep: type_of(context.allocator)) -> string {return strings.clone(text, keep)}
	// One that fails leaves nothing of the last one to be shown instead.
	_ = s.files.remove_all(join({folder, "send.json"}, context.temp_allocator))
	target, target_error := send_target(s, folder, engine)
	if target_error != "" {
		return r, fail(target_error, keep)
	}
	source, open_error := retarget_open(s, path, context.allocator, engine, images = false)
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
	clip, clip_error := retarget_load_clip(s, source, index, context.allocator)
	if clip_error != "" {
		return r, fail(clip_error, keep)
	}
	if from > 0 || to > 0 {
		last := to > from ? int(math.round(to * clip.fps)) : clip.frames - 1
		cut, ok := domain.trim_clip(clip, {first = int(math.round(from * clip.fps)), last = min(last, clip.frames - 1)}, context.allocator)
		if !ok {
			return r, fail("Nothing of the clip is left in that time.", keep)
		}
		clip = cut
	}
	r.name = strings.clone(source.clips[index].name, keep)
	if clip.frames < 2 {
		return r, fail(fmt.tprintf("%s is one pose without a length. Choose an animation that moves.", r.name), keep)
	}
	presets := retarget_presets(s, context.allocator)
	onto, onto_error := retarget_rig(target, presets)
	if onto_error != "" {
		return r, fail(onto_error, keep)
	}
	out: domain.Clip
	if turn, same := same_body(source.skeleton, target.skeleton); same {
		r.as_is = true
		out = carried_over(source.skeleton, target.skeleton, clip, turn)
	} else {
		carried, carried_error := retarget_rig(source, presets)
		if carried_error != "" {
			return r, fail(carried_error, keep)
		}
		r.preset = strings.clone(carried.preset, keep)
		fit := retarget_compatibility(carried.profile, onto.profile, carried.mapping, onto.mapping)
		if fit.verdict == .Incompatible {
			return r, fail("This animation is made for another kind of body, so it does not fit this character.", keep)
		}
		options := domain.DEFAULT_RETARGET_OPTIONS
		if plan_error := retarget_plan_passes(s, fit, &onto, source.skeleton, {}, &options); plan_error != "" {
			return r, fail(plan_error, keep)
		}
		out, _ = retarget_clip(carried, onto, clip, options, context.allocator)
		spine_kept_on(target.skeleton, onto.mapping, &out)
	}
	if progress_cancelled(progress) {
		return r, fail("Cancelled", keep)
	}
	r.frames, r.fps = out.frames, out.fps
	hips := onto.mapping.bones[.Hips]
	return r, fail(send_write(s, folder, "send", r.name, target.skeleton, out, hips >= 0 ? target.skeleton.bones[hips].name : ""), keep)
}

// Whether a file has every bone of the character, built the same way, and what
// turns it: a file may stand up along another axis, and have more bones.
@(private = "file")
same_body :: proc(source, target: domain.Skeleton) -> (turn: quaternion128, same: bool) {
	from := make([]model.Transform, len(source.bones), context.temp_allocator)
	to := make([]model.Transform, len(target.bones), context.temp_allocator)
	model.rest_world(source, from)
	model.rest_world(target, to)
	unit := units_between(source, target)
	low, high: [3]f32 = max(f32), min(f32)
	for x in to {
		for k in 0 ..< 3 {
			low[k], high[k] = min(low[k], x.translation[k]), max(high[k], x.translation[k])
		}
	}
	near := .01 * linalg.length(high - low)
	first := -1
	for bone, i in target.bones {
		at := domain.find_bone(source, bone.name)
		if at < 0 {
			return
		}
		if first < 0 {
			first, turn = at, linalg.normalize(to[i].rotation * conj(from[at].rotation))
		}
		if linalg.length(linalg.quaternion_mul_vector3(turn, from[at].translation * unit) - to[i].translation) > near || linalg.angle_between(linalg.normalize(turn * from[at].rotation), to[i].rotation) > math.to_radians(f32(2)) {
			return
		}
	}
	return turn, first >= 0
}

@(private = "file")
units_between :: proc(from, to: domain.Skeleton) -> f32 {
	return from.unit_meters > 0 && to.unit_meters > 0 ? from.unit_meters / to.unit_meters : 1
}

// A clip of the same body on the character's own bones.
@(private = "file")
carried_over :: proc(source, target: domain.Skeleton, clip: domain.Clip, turn: quaternion128) -> (out: domain.Clip) {
	n := len(target.bones)
	out = {name = clip.name, fps = clip.fps, frames = clip.frames, bone_count = n}
	out.translations = make([][3]f32, clip.frames * n)
	out.rotations = make([]quaternion128, clip.frames * n)
	out.scales = make([][3]f32, clip.frames * n)
	at := make([]int, n, context.temp_allocator)
	for bone, i in target.bones {
		at[i] = domain.find_bone(source, bone.name)
	}
	unit := units_between(source, target)
	scales := parent_scales(target)
	world := make([]model.Transform, len(source.bones), context.temp_allocator)
	for f in 0 ..< clip.frames {
		domain.global_pose(source, clip, f, world)
		for bone, i in target.bones {
			p, q := linalg.quaternion_mul_vector3(turn, world[at[i]].translation * unit), linalg.normalize(turn * world[at[i]].rotation)
			if bone.parent >= 0 {
				above := world[at[bone.parent]]
				back := conj(linalg.normalize(turn * above.rotation))
				p = linalg.quaternion_mul_vector3(back, p - linalg.quaternion_mul_vector3(turn, above.translation * unit))
				q = linalg.normalize(back * q)
			}
			out.translations[f * n + i], out.rotations[f * n + i], out.scales[f * n + i] = p / scales[i], q, bone.rest.scale
		}
	}
	return
}

// The character of a folder to put motion onto. Its mesh, when it is found,
// says how wide it is, for hands and feet.
@(private)
send_target :: proc(s: Services, folder, engine: string, meshes := true) -> (target: Retarget_Source, error: string) {
	skeleton, model_path, read_error := send_skeleton_read(s, folder)
	if read_error != "" {
		return target, read_error
	}
	if meshes && model_path != "" {
		roots := hold_model_roots(s, folder, engine)
		// As s&box has it, else what it is made of.
		for compiled in ([2]bool{true, false}) {
			found: Retarget_Source
			problem := "none"
			path := resolve(s, roots, compiled ? strings.concatenate({model_path, "_c"}, context.temp_allocator) : model_path)
			switch {
			case path == "":
			case compiled:
				there: bool
				if found, there, problem = compiled_model_reading(s, strings.trim_suffix(path, "_c"), context.allocator); !there {
					continue
				}
			case:
				found, problem = retarget_open(s, path, context.allocator, engine, images = false)
			}
			if problem != "" || !same_bones(found.skeleton, skeleton) {
				continue
			}
			if turn, same := same_body(found.skeleton, skeleton); same && linalg.angle_between(turn, quaternion128(1)) < math.to_radians(f32(1)) {
				if up := stood_up(found.skeleton); len(up.bones) > 0 {
					found.standing = up
				}
				return found, ""
			}
		}
	}
	return {path = "character", skeleton = skeleton, standing = stood_up(skeleton), model_scale = 1}, ""
}

// A character that lies in the pose it was built in, as many of Left 4 Dead 2
// do: the same standing on the ground, looking along X as s&box has it. Without
// bones for one that stands.
@(private = "file")
stood_up :: proc(skeleton: domain.Skeleton) -> (standing: domain.Skeleton) {
	mapping, _ := domain.detect_mapping(skeleton, nil)
	profile := domain.build_profile(skeleton, mapping, context.temp_allocator)
	up, left := linalg.normalize0(profile.up), linalg.normalize0(profile.left)
	ahead := linalg.cross(left, up)
	if profile.kind != .Humanoid || up.z > .7 || linalg.length(ahead) < .9 {
		return
	}
	turn := linalg.normalize(conj(linalg.quaternion_from_matrix3(matrix[3, 3]f32{
		ahead.x, left.x, up.x,
		ahead.y, left.y, up.y,
		ahead.z, left.z, up.z,
	})))
	standing = skeleton
	standing.bones = make([]model.Bone, len(skeleton.bones))
	copy(standing.bones, skeleton.bones)
	for &bone in standing.bones {
		if bone.parent < 0 {
			bone.rest.translation = linalg.quaternion_mul_vector3(turn, bone.rest.translation)
			bone.rest.rotation = linalg.normalize(turn * bone.rest.rotation)
		}
	}
	// On the ground.
	world := make([]model.Transform, len(standing.bones), context.temp_allocator)
	model.rest_world(standing, world)
	low := max(f32)
	for x in world {
		low = min(low, x.translation.z)
	}
	for &bone in standing.bones {
		if bone.parent < 0 {
			bone.rest.translation.z -= low
		}
	}
	// One that bends far over was no lying one.
	if !domain.rest_stands(standing, mapping) {
		return {}
	}
	return
}

// Older Source characters have the spine beside the hips instead of on them. It
// goes where they go.
@(private = "file")
spine_kept_on :: proc(skeleton: domain.Skeleton, mapping: domain.Bone_Mapping, clip: ^domain.Clip) {
	hips, spine := mapping.bones[.Hips], mapping.bones[.Head]
	if hips < 0 {
		return
	}
	for spine >= 0 && skeleton.bones[spine].parent != skeleton.bones[hips].parent {
		spine = skeleton.bones[spine].parent
	}
	if spine < 0 || spine == hips {
		return
	}
	rest := skeleton.bones[hips].rest
	off := linalg.quaternion_mul_vector3(conj(rest.rotation), skeleton.bones[spine].rest.translation - rest.translation)
	for f in 0 ..< clip.frames {
		at := f * clip.bone_count
		clip.translations[at + spine] = clip.translations[at + hips] + linalg.quaternion_mul_vector3(clip.rotations[at + hips], off)
	}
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
	clip.translations = make([][3]f32, frames * n)
	clip.rotations = make([]quaternion128, frames * n)
	clip.scales = make([][3]f32, frames * n)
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
send_write :: proc(s: Services, folder, file, name: string, onto: domain.Skeleton, clip: domain.Clip, hips := "") -> string {
	scales := parent_scales(onto)
	unit := onto.unit_meters > 0 ? onto.unit_meters / .0254 : 1
	n := len(onto.bones)
	data := make([]byte, clip.frames * n * 28)
	for at in 0 ..< clip.frames * n {
		p, q := clip.translations[at] * scales[at % n] * unit, clip.rotations[at]
		for v, k in ([7]f32{p.x, p.y, p.z, q.x, q.y, q.z, q.w}) {
			endian.unchecked_put_u32le(data[at * 28 + k * 4:], transmute(u32)v)
		}
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, "{{\n  \"Version\": 1,\n  \"Fps\": %v,\n  \"Frames\": %d,\n  \"Name\": ", clip.fps, clip.frames)
	put_json_text(&b, name)
	strings.write_string(&b, ",\n  \"Hips\": ")
	put_json_text(&b, hips)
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
