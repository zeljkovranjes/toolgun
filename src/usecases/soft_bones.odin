// Soft bones in a model: put into the one that is open for Sway to use, and
// written into mesh files of their own beside the model's.
package usecases

import "base:runtime"
import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/dmx"
import "../formats/fbx"
import "../formats/gltf"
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
soft_files :: proc(s: Services, before: Sway_Session, request: Soft_Request, text, out, engine_path: string) -> (result: string, files: []Soft_File, error: string) {
	source := before.source
	bones := domain.soft_bones(source.skeleton, source.meshes, request.spots, context.temp_allocator)
	skeleton, meshes, _, changed := domain.soft_apply(source.skeleton, source.meshes, bones, request.out, context.temp_allocator)
	if len(source.mesh_origins) != len(source.meshes) {
		return "", nil, "the model's mesh files are not known: open it again"
	}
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
		if !wanted && len(request.out) == 0 {
			continue
		}
		scene, scene_error := read_mesh_file(s, origin.file)
		if scene_error != "" {
			return "", nil, scene_error
		}
		for b in scene.skeleton.bones {
			// One that moves none of the skin here goes too, or it comes back.
			wanted ||= domain.soft_is(b.name) && slice.contains(request.out, b.name)
		}
		if !wanted {
			continue
		}
		if lost := kept_out(s, origin.file); lost != "" {
			return "", nil, fmt.aprintf("%s has %s, which would be lost in a new mesh file. Add the bones in the program it was made in", filepath.base(origin.file), lost)
		}
		// Only the bones that move skin in this file go into it.
		used := make([]bool, len(skeleton.bones), context.temp_allocator)
		for other, i in source.mesh_origins {
			if other.file != origin.file {
				continue
			}
			for joints, v in meshes[i].joints {
				for k in 0 ..< 4 {
					used[joints[k]] ||= meshes[i].weights[v][k] > 0
				}
			}
		}
		first := len(skeleton.bones) - len(bones)
		// In the file's own space and with its own bones: only the skin and the
		// new bones are different.
		scale := origin.scale != 0 ? origin.scale : 1
		back := model.transform_inverse(origin.align)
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
		for b, i in bones {
			if !used[first + i] {
				continue
			}
			// The nearest bone up the tree that this file has.
			parent := b.parent
			for parent >= 0 && !(source.skeleton.bones[parent].name in at_of) {
				parent = source.skeleton.bones[parent].parent
			}
			if parent < 0 {
				return "", nil, fmt.aprintf("%s has none of the bones %s would hang from", filepath.base(origin.file), b.name)
			}
			at := -1
			for own_bone, k in scene.skeleton.bones {
				at = own_bone.name == source.skeleton.bones[parent].name ? k : at
			}
			local := model.transform_point(model.transform_inverse(own[at]), model.transform_point(back, b.joint) / scale)
			at_of[b.name] = len(list)
			append(&list, domain.Bone{name = b.name, parent = at_of[source.skeleton.bones[parent].name], rest = {translation = local, rotation = 1, scale = {1, 1, 1}}})
		}
		target := scene.skeleton
		target.bones = list[:]
		for mesh, i in scene.meshes {
			from := -1
			for other, k in source.mesh_origins {
				if other.file == origin.file && other.mesh == i {
					from = k
				}
			}
			if from < 0 {
				// One the model leaves target: its bones' numbers are all that changes.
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
		if domain.skeleton_scaled(target) {
			target = domain.rigid_skeleton(target, context.temp_allocator)
		}
		names := make([]string, len(scene.materials), context.temp_allocator)
		for m, k in scene.materials {
			names[k] = m.name
		}
		parity: i32 = 2
		path, name := soft_place(s, origin.file, out, engine_path, made[:])
		if strings.has_suffix(strings.to_lower(origin.file, context.temp_allocator), ".dmx") {
			if data, ok := s.files.read_file(origin.file, context.temp_allocator); ok {
				if known := dmx.forward_parity(data); known > 0 {
					parity = known
				}
			}
		}
		append(&made, Soft_File{path, dmx.write_model(target, scene.meshes, names, name, forward_parity = parity), s.files.kind(path) != .Missing})
		folder := forward(filepath.dir(origin.render.filename))
		if filepath.dir(path) != filepath.dir(origin.file) {
			folder = output_layout(out).prefix
		}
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

// What a mesh file has that a new one made from it would not.
@(private = "file")
kept_out :: proc(s: Services, file: string) -> string {
	data, ok := s.files.read_file(file, context.temp_allocator)
	if !ok {
		return ""
	}
	switch strings.to_lower(filepath.ext(file), context.temp_allocator) {
	case ".dmx":
		return dmx.kept_out(data)
	case ".fbx":
		return fbx.kept_out(data)
	case ".glb", ".gltf":
		folder := Folder_Loader{s, filepath.dir(file)}
		return gltf.kept_out(data, {load_relative, &folder})
	}
	return ""
}

// Where a model's mesh file with soft bones goes: beside the file it is made
// from, or beside the model when that lies in the s&box install. It carries
// the model's name, as another model may draw the same file, and only the one
// this model alone draws already is written over.
@(private = "file")
soft_place :: proc(s: Services, file, out, engine_path: string, made: []Soft_File) -> (path, name: string) {
	stem, own := filepath.stem(file), strings.to_lower(filepath.stem(out), context.temp_allocator)
	folder := filepath.dir(file)
	if protected(s, s.files.absolute_path(file, context.temp_allocator), engine_path) != "" {
		folder = filepath.dir(out)
	}
	ending := strings.concatenate({own, SOFT_SUFFIX}, context.temp_allocator)
	base := strings.equal_fold(stem, own) ? ending : fmt.tprintf("%s_%s", stem, ending)
	// The number a name got because it was taken.
	plain := stem
	if at := strings.last_index_byte(stem, '_'); at > 0 && at + 1 < len(stem) && strings.trim_left(stem[at + 1:], "0123456789") == "" {
		plain = stem[:at]
	}
	if strings.equal_fold(plain, ending) || strings.has_suffix(strings.to_lower(plain, context.temp_allocator), strings.concatenate({"_", ending}, context.temp_allocator)) {
		if strings.equal_fold(filepath.ext(file), ".dmx") && folder == filepath.dir(file) && !drawn_elsewhere(s, file, out) {
			return strings.clone(file), stem
		}
		base = plain
	}
	for n := 1;; n += 1 {
		name = n == 1 ? strings.clone(base) : fmt.aprintf("%s_%d", base, n)
		path = join({folder, strings.concatenate({name, ".dmx"}, context.temp_allocator)})
		taken := s.files.kind(path) != .Missing
		for m in made {
			taken ||= m.path == path
		}
		if !taken {
			return
		}
	}
}

// Whether a model of the project other than out draws a mesh file: a copied
// model draws the same ones, whatever it is called.
@(private = "file")
drawn_elsewhere :: proc(s: Services, file, out: string) -> bool {
	Search :: struct {
		s:                      Services,
		path, name, folder, out: string,
	}
	// A link may lead back to where it is.
	LINKS :: 2
	look :: proc(q: ^Search, folder: string, links: int) -> bool {
		entries, _ := q.s.files.list_directory(folder, context.temp_allocator)
		for e in entries {
			path := join({folder, e.name}, context.temp_allocator)
			if e.kind == .Directory {
				if through := links + int(e.link); through <= LINKS && look(q, path, through) {
					return true
				}
				continue
			}
			if e.kind != .File || !strings.equal_fold(filepath.ext(e.name), ".vmdl") || q.s.files.same(path, q.out) {
				continue
			}
			// A project has many models, some large: none is kept.
			data, ok := q.s.files.read_file(path, runtime.heap_allocator())
			if !ok {
				continue
			}
			defer delete(data, runtime.heap_allocator())
			for &c in data {
				c = c == '\\' ? '/' : c >= 'A' && c <= 'Z' ? c + 32 : c
			}
			if strings.contains(string(data), q.path) || folder == q.folder && strings.contains(string(data), q.name) {
				return true
			}
		}
		return false
	}
	// Where Assets is shows only in the whole path.
	whole := s.files.absolute_path(file, context.temp_allocator)
	layout := output_layout(whole)
	name := strings.to_lower(filepath.base(whole), context.temp_allocator)
	q := Search {
		s      = s,
		path   = fmt.tprintf("\"%s\"", strings.to_lower(sbox_path({layout.prefix, name}, context.temp_allocator), context.temp_allocator)),
		name   = fmt.tprintf("\"%s\"", name),
		folder = filepath.dir(whole),
		out    = out,
	}
	return look(&q, layout.root, 0)
}

// A soft bone just put in bounces, also in a model that says which of its
// chains sway: it says nothing of one it did not have.
soft_bounce :: proc(before: Sway_Session, out: []string, chains: []domain.Sway_Chain, height: f32) {
	for &c in chains {
		if !domain.soft_is(c.name) || model.find_bone(before.source.skeleton, c.name) >= 0 && !slice.contains(out, c.name) {
			continue
		}
		domain.sway_set_preset(&c, .Bounce, height)
		c.edited = true
	}
}
