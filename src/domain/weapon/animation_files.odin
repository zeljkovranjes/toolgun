package weapon

import "core:path/filepath"
import "core:strings"

// Animations shipped as separate files (AnimationFiles): many packs export the
// rigged mesh once and every action as its own animation-only FBX
// ("Fbx/animations/RIG_Fire.fbx"). Such files beside the weapon (its folder
// or two levels below) whose skeleton is the weapon's own add their clips to
// it, mapped onto its skeleton by bone name.

// At most this many animation files are read for one weapon, each at most
// ANIMATION_FILE_MAX_BYTES.
ANIMATION_FILES_MAX :: 64
ANIMATION_FILE_MAX_BYTES :: 256 * 1024 * 1024
// Share of an animation file's bones the weapon must have for the file to
// belong to it.
ANIMATION_FILE_BONE_MATCH :: f32(0.9)

// Whether a file is named or placed like this weapon's animations (a pack
// folder can hold dozens of other large weapons): "Rifle_Fire.fbx" or
// "Rifle@Fire.fbx" beside "Rifle.fbx", or anything under a folder with "anim"
// in its name (AnimationFiles.LooksLikeAnimationOf).
looks_like_animation_of :: proc(weapon_stem, weapon_dir, file: string) -> bool {
	name := strings.to_lower(filepath.stem(file), context.temp_allocator)
	if strings.has_prefix(name, strings.to_lower(weapon_stem, context.temp_allocator)) || strings.contains(name, "@") || strings.contains(name, "anim") {
		return true
	}
	folder, _ := filepath.rel(weapon_dir, filepath.dir(file), context.temp_allocator)
	return folder != "." && folder != "" && strings.contains(strings.to_lower(folder, context.temp_allocator), "anim")
}

// "RIG_Comando_Fire" beside "RIG_Comando" is "Fire"; unrelated names stay
// whole (AnimationFiles.ClipName).
animation_clip_name :: proc(weapon_stem, file_stem: string) -> string {
	is_separator :: proc(c: u8) -> bool {return c == '_' || c == '-' || c == ' ' || c == '.' || c == '@'}
	lower :: proc(c: u8) -> u8 {return c >= 'A' && c <= 'Z' ? c + 32 : c}
	n := 0
	for n < len(weapon_stem) && n < len(file_stem) && lower(weapon_stem[n]) == lower(file_stem[n]) {
		n += 1
	}
	// Cut at a separator so "Rifle_Fire" beside "Rifle" gives "Fire", not
	// "_Fire" or "ire".
	for n > 0 && !is_separator(file_stem[n - 1]) && !(n == len(weapon_stem) && n < len(file_stem) && is_separator(file_stem[n])) {
		n -= 1
	}
	rest := strings.trim_left(file_stem[n:], "_- .@")
	return len(rest) > 0 ? rest : file_stem
}

// The clips of an animation-only file on the weapon's skeleton, named name
// when it holds one take and name_Take for several; ok is false when the
// file has geometry, no takes, or a skeleton that is not the weapon's
// (AnimationFiles.Read).
clips_from_animation_file :: proc(target: Skeleton, input: Scene_Input, name: string, allocator := context.allocator) -> (clips: []Clip, ok: bool) {
	file := input.scene.skeleton
	n := len(file.bones)
	if len(input.scene.meshes) > 0 || len(input.clips) == 0 || n == 0 {
		return
	}
	// Same skeleton: nearly every bone of the file is one of the weapon's.
	index := make(map[string]int, n, context.temp_allocator)
	for b, i in file.bones {
		index[b.name] = i
	}
	to_file := make([]int, len(target.bones), context.temp_allocator)
	shared := 0
	for b, i in target.bones {
		j, found := index[b.name]
		to_file[i] = found ? j : -1
		shared += found ? 1 : 0
	}
	if f32(shared) < max(2, ANIMATION_FILE_BONE_MATCH * f32(n)) {
		return
	}
	unit := file.unit_meters > 0 ? file.unit_meters * 100 : 1
	parents := make([]int, n, context.temp_allocator)
	identity := make([]int, n, context.temp_allocator)
	for b, i in file.bones {
		parents[i], identity[i] = b.parent, i
	}
	file_rest := scene_rest_locals(file, input.space, unit, context.temp_allocator)
	sampled := make([]Clip, len(input.clips), context.temp_allocator)
	for c, k in input.clips {
		sampled[k] = clip_resampled(c, identity, n, unit, input.space, parents, context.temp_allocator)
	}
	file_skeleton := Skeleton {
		bones = make([]Bone, n, context.temp_allocator),
	}
	for b, i in file.bones {
		file_skeleton.bones[i] = {b.name, b.parent, file_rest[i]}
	}
	// Exported with other bone axes than the model (its never-moving
	// armature root turned by 90 or 180 degrees): every bone re-expressed in
	// the model's axes, keeping how it moves in the world. The file's first
	// frame is the pose it was authored from (the model's rest).
	to_model: []XForm
	if convention_differs(target, file_rest, sampled, to_file) {
		for c in sampled {
			if frame_count(c) == 0 {
				continue
			}
			reference := pose_world_alloc(file_skeleton, frame(c, 0))
			to_model = make([]XForm, len(target.bones), context.temp_allocator)
			for i in 0 ..< len(target.bones) {
				to_model[i] = to_file[i] >= 0 ? compose(inverse(reference[to_file[i]]), target.rest_world[i]) : XFORM_IDENTITY
			}
			break
		}
	}
	out := make([dynamic]Clip, allocator)
	world := make([]XForm, n, context.temp_allocator)
	model_world := make([]XForm, len(target.bones), context.temp_allocator)
	for c in sampled {
		frames := frame_count(c)
		if frames == 0 {
			continue
		}
		bones := len(target.bones)
		clip := Clip {
			name       = len(sampled) == 1 ? strings.clone(name, allocator) : strings.concatenate({name, "_", clip_label(c.name)}, allocator),
			fps        = c.fps,
			native_fps = c.native_fps,
			looping    = c.looping,
			bones      = bones,
			frames     = make([]XForm, frames * bones, allocator),
		}
		for f in 0 ..< frames {
			locals := clip.frames[f * bones:(f + 1) * bones]
			source := frame(c, f)
			if to_model != nil {
				pose_world(file_skeleton, source, world)
				for i in 0 ..< bones {
					parent := target.bones[i].parent
					if to_file[i] >= 0 {
						model_world[i] = compose(world[to_file[i]], to_model[i])
					} else {
						model_world[i] = parent >= 0 ? compose(model_world[parent], target.bones[i].rest) : target.bones[i].rest
					}
					locals[i] = parent >= 0 ? compose(inverse(model_world[parent]), model_world[i]) : model_world[i]
				}
			} else {
				for i in 0 ..< bones {
					locals[i] = to_file[i] >= 0 ? source[to_file[i]] : target.bones[i].rest
				}
			}
		}
		append(&out, clip)
	}
	return out[:], len(out) > 0
}

// The file's armature root never moves yet sits turned against the model's
// (by more than 60 degrees): the file was exported with other bone axes,
// not posed differently (AnimationFiles.ConventionDiffers).
@(private = "file")
convention_differs :: proc(target: Skeleton, file_rest: []XForm, clips: []Clip, to_file: []int) -> bool {
	DEGREES :: f32(180 / 3.14159265)
	for b, i in target.bones {
		j := to_file[i]
		if b.parent >= 0 || j < 0 {
			continue
		}
		if q_angle_between(b.rest.rot, file_rest[j].rot) * DEGREES < 60 {
			continue
		}
		still := true
		for c in clips {
			for f in 0 ..< frame_count(c) {
				x := frame(c, f)[j]
				if q_angle_between(x.rot, file_rest[j].rot) * DEGREES >= 1 || distance(x.pos, file_rest[j].pos) >= 0.05 {
					still = false
				}
			}
		}
		if still {
			return true
		}
	}
	return false
}
