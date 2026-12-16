package usecases

import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:path/filepath"

import "../domain"
import ui "../domain/unityimport"
import "../formats/model"
import uf "../formats/unity"
import "../formats/vmdl"

// Humanoid clips a model's Animator plays from other models' files (Unity
// plays them through muscle space on any humanoid): retargeted onto the
// model with the Retargeter, each rig mapped by its own avatar.

// A model and the humanoid clips (in other FBX files) its Animator plays.
@(private)
Humanoid_Link :: struct {
	model:  string,
	target: string,
	fbx:    string,
	clips: []uf.Ref,
}

// The cut of m a clip reference names (by file id, else by the name its
// sub-object has); ok false when the reference is not one of m's clips.
@(private)
clip_cut_of :: proc(m: ^Unity_Fbx, ref: uf.Ref) -> (cut: uf.Clip_Cut, ok: bool) {
	name := ""
	for c in m.meta.model.clips {
		if c.file_id != 0 && c.file_id == ref.file_id {
			return c, true
		}
	}
	for o in m.meta.model.objects {
		if o.file_id == ref.file_id && o.class_id == uf.CLASS_ANIMATION_CLIP {
			name = o.name
		}
	}
	if name == "" {
		return
	}
	for c in m.meta.model.clips {
		if c.name == name {
			return c, true
		}
	}
	// A take used whole.
	for info in m.h.scene.clips {
		if info.name == name {
			return {name = name, take = name, first_frame = 0, last_frame = f32(max(info.frames - 1, 0)), loop = true}, true
		}
	}
	return
}

// The take a cut is made from: the one it names, else the file's first
// (Unity falls back to it when the take was renamed).
@(private)
take_info :: proc(m: ^Unity_Fbx, cut: uf.Clip_Cut) -> (info: model.Clip_Info, ok: bool) {
	for t in m.h.scene.clips {
		if t.name == cut.take {
			return t, true
		}
	}
	if len(m.h.scene.clips) > 0 {
		return m.h.scene.clips[0], true
	}
	return
}

// The humanoid clips (from other FBX files) the Animator on root plays, for
// the model model_path made from m; returns the first clip's s&box name.
@(private)
link_humanoid_clips :: proc(im: ^Unity_Import, g: ^ui.Graph, root: int, m: ^Unity_Fbx, model_path: string) -> (first: string) {
	if m.meta.model.animation_type != .Humanoid || model_path == "" {
		return
	}
	by_file := make(map[string][dynamic]uf.Ref, 8, context.temp_allocator)
	order := make([dynamic]string, context.temp_allocator)
	for ref in animator_clips(im, g, root) {
		if ref.guid == m.guid {
			continue
		}
		path, known := im.src.guids[ref.guid]
		if !known || !strings.equal_fold(filepath.ext(path), ".fbx") {
			continue
		}
		if ref.guid not_in by_file {
			by_file[ref.guid] = make([dynamic]uf.Ref, context.temp_allocator)
			append(&order, ref.guid)
		}
		append(&by_file[ref.guid], ref)
	}
	for guid in order {
		source := fbx_of(im, guid)
		if source == nil {
			continue
		}
		refs := make([dynamic]uf.Ref, im.src.allocator)
		for ref in by_file[guid] {
			cut, ok := clip_cut_of(source, ref)
			if !ok {
				continue
			}
			append(&refs, ref)
			if first == "" {
				first = ui.safe_name(cut.name, im.src.allocator)
			}
		}
		if len(refs) == 0 {
			continue
		}
		linked := false
		for l in im.links {
			linked ||= l.target == m.guid && l.fbx == guid
		}
		if !linked {
			append(&im.links, Humanoid_Link{model = strings.clone(model_path, im.src.allocator), target = m.guid, fbx = guid, clips = refs[:]})
		}
	}
	return
}

// The avatar of a humanoid FBX as a Retargeter preset on its own skeleton
// (the source avatar's mapping when the model copies one).
@(private)
avatar_preset :: proc(im: ^Unity_Import, m: ^Unity_Fbx) -> (preset: domain.Preset, ok: bool) {
	human := avatar_of(im, m).human
	if len(human) == 0 || len(m.h.scene.skeleton.bones) == 0 {
		return
	}
	mapping, mapped := ui.avatar_mapping(m.h.scene.skeleton, human)
	if mapped < 15 {
		return
	}
	name := strings.concatenate({"unity_", ui.safe_name(m.name, context.temp_allocator)}, im.src.allocator)
	return preset_from_mapping(name, m.h.scene.skeleton, mapping, im.src.allocator), true
}

// The model settings holding m's avatar: its own, or the source avatar's
// when it copies one.
@(private = "file")
avatar_of :: proc(im: ^Unity_Import, m: ^Unity_Fbx) -> ^uf.Model_Meta {
	if len(m.meta.model.human) == 0 && m.meta.model.source_avatar.guid != "" {
		if from := fbx_of(im, m.meta.model.source_avatar.guid); from != nil {
			return &from.meta.model
		}
	}
	return &m.meta.model
}

// The pose the avatar was made in (HumanDescription.skeleton), on m's bones
// by name and in the file's space: the T-pose Unity measures every humanoid
// clip from, where an animation file's rest is often one of its frames (a
// crouch). Unity's import mirrors X (positions negate x, rotations y and z)
// and turns the file's unit into metres; both are undone here, the unit by
// the bones' lengths.
@(private = "file")
avatar_pose :: proc(im: ^Unity_Import, m: ^Unity_Fbx) -> []Bone_Pose {
	skeleton := avatar_of(im, m).human_skeleton
	if len(skeleton) == 0 {
		return nil
	}
	by_name := make(map[string]int, len(skeleton), context.temp_allocator)
	for b, i in skeleton {
		by_name[b.name] = i
	}
	file_length, unity_length: f32
	for b in m.h.scene.skeleton.bones {
		if i, found := by_name[b.name]; found && b.parent >= 0 {
			file_length += linalg.length(b.rest.translation)
			unity_length += linalg.length(skeleton[i].position)
		}
	}
	if unity_length <= 0 || file_length <= 0 {
		return nil
	}
	unit := file_length / unity_length
	pose := make([dynamic]Bone_Pose, 0, len(skeleton), im.src.allocator)
	for b in m.h.scene.skeleton.bones {
		i, found := by_name[b.name]
		if !found {
			continue
		}
		u := skeleton[i]
		append(&pose, Bone_Pose{b.name, {
			translation = [3]f32{-u.position.x, u.position.y, u.position.z} * unit,
			rotation    = quaternion(w = u.rotation[3], x = u.rotation[0], y = -u.rotation[1], z = -u.rotation[2]),
			scale       = u.scale,
		}})
	}
	return pose[:]
}

// The avatar's pose on the s&box skeleton written from m (as
// write_fbx_whole converts it), by the written bones' names.
@(private = "file")
avatar_sbox_pose :: proc(im: ^Unity_Import, m: ^Unity_Fbx) -> []Bone_Pose {
	pose := avatar_pose(im, m)
	if pose == nil {
		return nil
	}
	posed := posed_by_name(m.h.scene.skeleton, pose, context.temp_allocator)
	sbox := ui.skeleton_to_sbox(posed, m.prefab.scale, ui.axis_turn(m.h.scene.skeleton.up_axis), context.temp_allocator)
	out := make([]Bone_Pose, len(sbox.bones), im.src.allocator)
	for b, i in sbox.bones {
		out[i] = {vmdl.bone_name(b.name, im.src.allocator), b.rest}
	}
	return out
}

// Retargets every linked clip onto its model (the VMDL written), adding it
// beside the model's own clips.
@(private)
retarget_links :: proc(im: ^Unity_Import) {
	for link in im.links {
		source := fbx_of(im, link.fbx)
		target := fbx_of(im, link.target)
		if source == nil || target == nil {
			continue
		}
		from_preset, from_ok := avatar_preset(im, source)
		onto_preset, onto_ok := avatar_preset(im, target)
		if !from_ok || !onto_ok {
			note(im, "%s: its clips are humanoid but an avatar is missing; they are left out", source.path)
			continue
		}
		clips := make([dynamic]Append_Clip, context.temp_allocator)
		for ref in link.clips {
			cut, _ := clip_cut_of(source, ref)
			take, found := take_info(source, cut)
			if !found {
				continue
			}
			last := max(take.frames - 1, 0)
			first := clamp(int(math.round(cut.first_frame - take.start)), 0, last)
			trims := make([]domain.Frame_Range, 1, context.temp_allocator)
			trims[0] = {first = first, last = clamp(int(math.round(cut.last_frame - take.start)), first, last)}
			root := Root_Placement{facing = cut.orientation_offset, original_turn = cut.original_rotation, original_place = cut.original_place, free_turn = !cut.bake_rotation}
			append(&clips, Append_Clip{clip = take.name, as_name = ui.safe_name(cut.name, context.temp_allocator), trims = trims, mirrored = cut.mirror, root = root})
		}
		if len(clips) == 0 {
			continue
		}
		// Only the frames the cuts use are retargeted: a mocap take runs for
		// minutes where its clips use seconds.
		span := domain.Frame_Range{first = max(int), last = -1}
		for c in clips {
			span.first = min(span.first, c.trims[0].first)
			span.last = max(span.last, c.trims[0].last)
		}
		for &c in clips {
			c.trims[0].first -= span.first
			c.trims[0].last -= span.first
		}
		presets := []domain.Preset{from_preset, onto_preset}
		// Unity plays a humanoid clip by its muscles alone: each bone turned
		// from its avatar's T-pose as the source's is, with no contacts or
		// reach. The baseline from both T-poses is that; the contact and
		// patch passes pulled single poses (a jump's arms and feet) away
		// from the source by up to 109 degrees.
		options := domain.DEFAULT_RETARGET_OPTIONS
		options.passes = {.Baseline}
		result, error := retarget_convert(im.s, {
			source = source.path,
			clips = clips[:],
			append_to = asset_file(im, link.model),
			source_standing = avatar_pose(im, source),
			target_standing = avatar_sbox_pose(im, target),
			source_preset = from_preset.name,
			target_preset = onto_preset.name,
			presets = presets,
			source_range = span,
			options = options,
			no_backup = true,
			dry_run = im.request.dry_run,
			// The model's DMX files are in s&box's axes (unity_models).
			forward_parity = 1,
		}, allocator = context.temp_allocator)
		if error != "" {
			note(im, "%s: its clips could not be retargeted onto %s: %s", source.path, link.model, error)
			continue
		}
		im.result.animations += len(result.written.clips)
		for f in result.written.files {
			if f.kind == .Clip || f.kind == .Anim {
				append(&im.result.files, strings.clone(f.path, im.src.allocator))
			}
		}
	}
}
