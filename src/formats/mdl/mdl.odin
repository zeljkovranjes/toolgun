// Source 1 studio models (.mdl, versions 44 to 49): the skeleton only, for
// mapping Valve Biped rigs. Meshes live in the .vvd and .vtx beside it and
// sequences in the model or its includes; neither is read here. Source is Z-up
// and in inches.
package mdl

import "base:intrinsics"
import "core:strings"

import "../model"

// Where the header keeps the bone count and table, and how long a bone is.
@(private)
BONE_COUNT_AT :: 156
@(private)
BONE_SIZE :: 216

read :: proc(data: []byte, allocator := context.allocator) -> (scene: model.Scene, error: string) {
	context.allocator = allocator
	if len(data) < BONE_COUNT_AT + 8 || string(data[:4]) != "IDST" {
		return {}, "MDL: not a Source model"
	}
	version := i32_at(data, 4)
	if version < 44 || version > 49 {
		return {}, "MDL: only versions 44 to 49 are read"
	}
	count := int(i32_at(data, BONE_COUNT_AT))
	table := int(i32_at(data, BONE_COUNT_AT + 4))
	if count <= 0 || table < 0 || table + count * BONE_SIZE > len(data) {
		return {}, "MDL: the bone table runs past the end of the file"
	}
	bones := make([]model.Bone, count)
	for &b, i in bones {
		at := table + i * BONE_SIZE
		name_at := at + int(i32_at(data, at))
		parent := int(i32_at(data, at + 4))
		if name_at < 0 || name_at >= len(data) || parent >= i {
			return {}, "MDL: a bone is malformed"
		}
		end := strings.index_byte(string(data[name_at:]), 0)
		if end < 0 {
			end = len(data) - name_at
		}
		b = {
			name   = strings.clone(string(data[name_at:][:end])),
			parent = parent,
			rest   = {
				translation = {f32_at(data, at + 32), f32_at(data, at + 36), f32_at(data, at + 40)},
				rotation = quaternion(x = f32_at(data, at + 44), y = f32_at(data, at + 48), z = f32_at(data, at + 52), w = f32_at(data, at + 56)),
				scale = {1, 1, 1},
			},
		}
	}
	scene.skeleton = {
		bones       = bones,
		up_axis     = .Z,
		unit_meters = 0.0254,
		unit_stated = true,
	}
	return scene, ""
}

@(private)
i32_at :: #force_inline proc(data: []byte, at: int) -> i32 {
	return intrinsics.unaligned_load((^i32)(&data[at]))
}

@(private)
f32_at :: #force_inline proc(data: []byte, at: int) -> f32 {
	return intrinsics.unaligned_load((^f32)(&data[at]))
}
