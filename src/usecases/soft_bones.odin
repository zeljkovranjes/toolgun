// Soft bones in a model: put into the one that is open for Sway to use, and
// written into mesh files of their own beside the model's.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/dmx"
import "../formats/model"
import "../formats/vmdl"

// Soft bones asked for: spots to make soft, and soft bones the model has that
// are to go.
Soft_Request :: struct {
	spots: []domain.Soft_Spot,
	out:   []string,
}

soft_asked :: proc(r: Soft_Request) -> bool {
	return len(r.spots) > 0 || len(r.out) > 0
}

// The session with its soft bones in: what Sway finds, shows and writes. The
// model as it was read stays as it is, and most of it is shared.
soft_session :: proc(session: Sway_Session, request: Soft_Request, allocator := context.allocator) -> Sway_Session {
	context.allocator = allocator
	out := session
	source := session.source
	bones := domain.soft_bones(source.skeleton, source.meshes, request.spots)
	skeleton, meshes, moved, _ := domain.soft_apply(source.skeleton, source.meshes, bones, request.out)
	out.source.skeleton, out.source.meshes = skeleton, meshes
	if len(source.standing.bones) == len(source.skeleton.bones) && len(source.standing.bones) > 0 {
		// The same bones in another pose: the new ones ride along.
		posed := skeleton
		posed.bones = slice.clone(skeleton.bones)
		for b, i in source.standing.bones {
			if moved[i] >= 0 {
				posed.bones[moved[i]].rest = b.rest
			}
		}
		out.source.standing = posed
	}
	for &bone in out.mapping.bones {
		if bone >= 0 && bone < len(moved) {
			bone = moved[bone]
		}
	}
	return out
}

// A mesh file with soft bones in it, before it is written.
@(private)
Soft_File :: struct {
	path:   string,
	data:   []byte,
	// It is one of these already and is written over.
	exists: bool,
}

SOFT_SUFFIX :: "_soft"

// The files of a VMDL's meshes with the soft bones in them, beside the
// model's own, and the model's text drawing those instead. before is the
// session as it was read.
@(private)
soft_files :: proc(s: Services, before: Sway_Session, request: Soft_Request, text: string) -> (result: string, files: []Soft_File, error: string) {
	source := before.source
	bones := domain.soft_bones(source.skeleton, source.meshes, request.spots, context.temp_allocator)
	skeleton, meshes, _, changed := domain.soft_apply(source.skeleton, source.meshes, bones, request.out, context.temp_allocator)
	if len(source.mesh_origins) != len(source.meshes) {
		return "", nil, "the model's mesh files are not known: open it again"
	}
	world := make([]domain.Transform, len(source.skeleton.bones), context.temp_allocator)
	model.rest_world(source.skeleton, world)
	made := make([dynamic]Soft_File)
	swaps := make([dynamic]vmdl.Render_Swap, context.temp_allocator)
	done := make(map[string]bool, 4, context.temp_allocator)
	for origin in source.mesh_origins {
		if done[origin.file] {
			continue
		}
		done[origin.file] = true
		wanted := false
		for other, i in source.mesh_origins {
			wanted ||= other.file == origin.file && changed[i]
		}
		if !wanted {
			continue
		}
		scene, scene_error := read_mesh_file(s, origin.file)
		if scene_error != "" {
			return "", nil, scene_error
		}
		// In the file's own space and with its own bones: only the skin and the
		// new bones are different.
		scale := origin.render.scale * (source.model_scale > 0 ? source.model_scale : 1)
		if scale == 0 {
			scale = 1
		}
		own := make([]domain.Transform, len(scene.skeleton.bones), context.temp_allocator)
		model.rest_world(scene.skeleton, own)
		list := make([dynamic]domain.Bone, context.temp_allocator)
		at_of := make(map[string]int, len(scene.skeleton.bones), context.temp_allocator)
		gone := make([]int, len(scene.skeleton.bones), context.temp_allocator)
		for b, i in scene.skeleton.bones {
			if domain.soft_is(b.name) && slice.contains(request.out, b.name) {
				gone[i] = -1
				continue
			}
			kept := b
			for kept.parent >= 0 && gone[kept.parent] < 0 {
				kept.rest = model.transform_mul(scene.skeleton.bones[kept.parent].rest, kept.rest)
				kept.parent = scene.skeleton.bones[kept.parent].parent
			}
			if kept.parent >= 0 {
				kept.parent = gone[kept.parent]
			}
			gone[i] = len(list)
			at_of[b.name] = len(list)
			append(&list, kept)
		}
		for b in bones {
			// The nearest bone up the tree that this file has.
			parent := b.parent
			for parent >= 0 && !(source.skeleton.bones[parent].name in at_of) {
				parent = source.skeleton.bones[parent].parent
			}
			if parent < 0 {
				return "", nil, fmt.aprintf("%s has none of the bones %s would hang from", filepath.base(origin.file), b.name)
			}
			local := model.transform_point(model.transform_inverse(world[parent]), b.joint) / scale
			at_of[b.name] = len(list)
			append(&list, domain.Bone{name = b.name, parent = at_of[source.skeleton.bones[parent].name], rest = {translation = local, rotation = 1, scale = {1, 1, 1}}})
		}
		out := scene.skeleton
		out.bones = list[:]
		for mesh, i in scene.meshes {
			from := -1
			for other, k in source.mesh_origins {
				if other.file == origin.file && other.mesh == i {
					from = k
				}
			}
			if from < 0 {
				// One the model leaves out: its bones' numbers are all that changes.
				if len(mesh.joints) > 0 {
					joints := slice.clone(mesh.joints, context.temp_allocator)
					for &j in joints {
						for &x in j {
							x = int(x) < len(gone) && gone[x] >= 0 ? u16(gone[x]) : 0
						}
					}
					scene.meshes[i].joints = joints
				}
				continue
			}
			skin := meshes[from]
			if len(skin.positions) != len(mesh.positions) {
				return "", nil, fmt.aprintf("%s changed since it was opened: open the model again", origin.file)
			}
			joints := make([][4]u16, len(skin.joints), context.temp_allocator)
			for j, v in skin.joints {
				for k in 0 ..< 4 {
					if skin.weights[v][k] > 0 {
						joints[v][k] = u16(at_of[skeleton.bones[j[k]].name])
					}
				}
			}
			scene.meshes[i].joints, scene.meshes[i].weights = joints, skin.weights
		}
		if domain.skeleton_scaled(out) {
			out = domain.rigid_skeleton(out, context.temp_allocator)
		}
		names := make([]string, len(scene.materials), context.temp_allocator)
		for m, k in scene.materials {
			names[k] = m.name
		}
		parity: i32 = 2
		stem := filepath.stem(origin.file)
		name := strings.has_suffix(stem, SOFT_SUFFIX) ? stem : strings.concatenate({stem, SOFT_SUFFIX}, context.temp_allocator)
		path := join({filepath.dir(origin.file), strings.concatenate({name, ".dmx"}, context.temp_allocator)})
		if strings.has_suffix(strings.to_lower(origin.file, context.temp_allocator), ".dmx") {
			if data, ok := s.files.read_file(origin.file, context.temp_allocator); ok {
				if known := dmx.forward_parity(data); known > 0 {
					parity = known
				}
			}
		}
		append(&made, Soft_File{path, dmx.write_model(out, scene.meshes, names, name, forward_parity = parity), s.files.kind(path) != .Missing})
		folder := filepath.dir(origin.render.filename)
		file := strings.concatenate({name, ".dmx"}, context.temp_allocator)
		append(&swaps, vmdl.Render_Swap{origin.render.filename, folder == "." || folder == "" ? file : sbox_path({folder, file}, context.temp_allocator)})
	}
	found: []bool
	result, found, error = vmdl.swap_render_files(text, swaps[:])
	if error != "" {
		return
	}
	for ok, i in found {
		if !ok {
			return "", nil, fmt.aprintf("%s comes from a prefab: open the model that has it, and add the soft bones there", swaps[i].from)
		}
	}
	return result, made[:], ""
}
