package usecases

import "core:fmt"
import "core:math/linalg"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import "../domain"
import ui "../domain/unityimport"
import "../formats/dmx"
import "../formats/fbx"
import "../formats/model"
import uf "../formats/unity"
import "../formats/vmdl"

// The models an import writes: a whole model file (skeleton, every mesh,
// clips), one mesh of a model or a Mesh asset (what a MeshFilter draws, with
// its renderer's materials), a skinned character put together from a
// prefab's bones (a built game's), and a LOD group's levels. Each is a DMX
// per mesh or level in s&box's space and a .vmdl with its materials
// remapped, collision and clips.

@(private)
Model_Job_Kind :: enum u8 {
	Fbx_Whole,
	Fbx_Mesh,
	Yaml_Mesh,
	Yaml_Skinned,
	Lod,
}

@(private)
Collision :: enum u8 {
	None,
	Convex,
	Concave,
	// Hulls for a moving body (Unity's non-convex mesh on a Rigidbody).
	Hulls,
}

// A mesh placed in a LOD level: which mesh, its materials, and where it
// sits relative to the group (Unity's space).
@(private)
Lod_Part :: struct {
	fbx:       ^Unity_Fbx,
	mesh:      int,
	guid:      string,
	materials: []uf.Ref,
	placement: matrix[4, 4]f32,
}

@(private)
Model_Job :: struct {
	kind:      Model_Job_Kind,
	// The model's s&box path without extension (folder/name).
	asset:     string,
	fbx:       ^Unity_Fbx,
	mesh:      int,
	guid:      string,
	// Per part, its material; nil for the model's own.
	materials: []uf.Ref,
	collision: Collision,
	levels:    [][]Lod_Part,
	heights:   []f32,
	// A skinned character's skeleton, meshes and clips, made in pass one.
	skeleton:  model.Skeleton,
	meshes:    []model.Mesh,
	clips:     []model.Clip,
	// A skinned character's materials, per mesh and part.
	mesh_materials: [][]uf.Ref,
	error:     string,
}

@(private)
refs_key :: proc(refs: []uf.Ref) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in refs {
		fmt.sbprintf(&b, "%s/%d;", r.guid, r.file_id)
	}
	return strings.to_string(b)
}

@(private)
short_hash :: proc(text: string) -> string {
	h: u32 = 2166136261
	for c in transmute([]byte)text {
		h = (h ~ u32(c)) * 16777619
	}
	return fmt.tprintf("%06x", h & 0xffffff)
}

// Adds a job under key unless one is there; gives its index.
@(private)
add_job :: proc(im: ^Unity_Import, key: string, job: Model_Job) -> (index: int, added: bool) {
	if i, ok := im.job_of[key]; ok {
		return i, false
	}
	// Distinct assets can sanitize to the same name, and different
	// collision variants can share a stem. Never race two writers.
	job := job
	base := job.asset
	asset := base
	for k := 2; (asset in im.job_assets); k += 1 {
		asset = fmt.tprintf("%s_%d", base, k)
	}
	job.asset = strings.clone(asset, im.src.allocator)
	im.job_assets[job.asset] = true
	index = len(im.jobs)
	append(&im.jobs, job)
	im.job_of[strings.clone(key, im.src.allocator)] = index
	return index, true
}

@(private)
model_asset :: proc(job: Model_Job) -> string {
	return strings.concatenate({job.asset, ".vmdl"})
}

// A whole model file: its vmdl's s&box path.
@(private)
request_fbx_model :: proc(im: ^Unity_Import, guid: string) -> string {
	m := fbx_of(im, guid)
	if m == nil {
		if path, ok := im.src.guids[guid]; ok {
			append(&im.result.errors, fmt.aprintf("%s: %s", path, im.fbx[guid].error))
		}
		return ""
	}
	key := strings.concatenate({"fbx:", guid}, context.temp_allocator)
	i, added := add_job(im, key, {kind = .Fbx_Whole, asset = mirror_path(im, m.path), fbx = m, guid = guid})
	if added {
		for refs in m.materials {
			for r in refs {
				material_index(im, material_key(im, r))
			}
		}
	}
	return model_asset(im.jobs[i])
}

// One Mesh asset (a built game's) with materials.
@(private)
request_yaml_mesh :: proc(im: ^Unity_Import, guid: string, materials: []uf.Ref, collision: Collision) -> string {
	path, known := im.src.guids[guid]
	if !known {
		return ""
	}
	base := mirror_path(im, path)
	key := fmt.tprintf("mesh:%s:%s:%d", guid, refs_key(materials), collision)
	asset := base
	if collision != .None {
		asset = strings.concatenate({base, "_collision"})
	} else if len(materials) > 0 {
		asset = strings.concatenate({base, "_", short_hash(refs_key(materials))})
	}
	i, added := add_job(im, key, {kind = .Yaml_Mesh, asset = asset, guid = guid, materials = clone_refs(im, materials), collision = collision})
	if added {
		for r in materials {
			material_index(im, material_key(im, r))
		}
	}
	return model_asset(im.jobs[i])
}

@(private)
clone_refs :: proc(im: ^Unity_Import, refs: []uf.Ref) -> []uf.Ref {
	out := make([]uf.Ref, len(refs), im.src.allocator)
	for r, i in refs {
		out[i] = {r.file_id, strings.clone(r.guid, im.src.allocator), r.type}
	}
	return out
}

// A mesh of a model file, drawn with materials (nil: the model's own).
@(private)
request_fbx_mesh :: proc(im: ^Unity_Import, m: ^Unity_Fbx, mesh: int, materials: []uf.Ref, collision: Collision) -> string {
	own := m.materials[mesh]
	same := len(materials) == 0 || refs_key(materials) == refs_key(own)
	use := same ? own : materials
	name := ui.safe_name(m.h.scene.meshes[mesh].name, context.temp_allocator)
	base := strings.concatenate({mirror_path(im, m.path), "/", name})
	asset := base
	if collision != .None {
		asset = strings.concatenate({base, "_collision"})
	} else if !same {
		asset = strings.concatenate({base, "_", short_hash(refs_key(materials))})
	}
	key := fmt.tprintf("fbxmesh:%s:%d:%s:%d", m.guid, mesh, refs_key(use), collision)
	i, added := add_job(im, key, {kind = .Fbx_Mesh, asset = asset, fbx = m, mesh = mesh, guid = m.guid, materials = clone_refs(im, use), collision = collision})
	if added {
		for r in use {
			material_index(im, material_key(im, r))
		}
	}
	return model_asset(im.jobs[i])
}

// The mesh of a model a reference names: its index, -1 when the model
// has none of that id.
@(private)
fbx_mesh_index :: proc(m: ^Unity_Fbx, file_id: i64) -> int {
	for id, i in m.prefab.mesh_ids {
		if id == file_id {
			return i
		}
	}
	if len(m.prefab.mesh_ids) == 1 {
		return 0
	}
	return -1
}

// ---- the resolver's callbacks ---------------------------------------------------------------

@(private)
tree_mesh_model :: proc(data: rawptr, g: ^ui.Graph, object: int, mesh: uf.Ref, materials: []uf.Ref) -> string {
	im := (^Unity_Import)(data)
	return mesh_reference_model(im, mesh, materials, .None)
}

@(private)
mesh_reference_model :: proc(im: ^Unity_Import, mesh: uf.Ref, materials: []uf.Ref, collision: Collision) -> string {
	path, known := im.src.guids[mesh.guid]
	if !known {
		if mesh.guid != "" && mesh.guid != uf.BUILTIN_SHADER_GUID && !strings.has_prefix(mesh.guid, "0000000000000000") {
			note(im, "%s: a mesh (guid %s) is not in the source", im.current, mesh.guid)
		}
		return ""
	}
	if strings.equal_fold(filepath.ext(path), ".fbx") {
		m := fbx_of(im, mesh.guid)
		if m == nil {
			return ""
		}
		index := fbx_mesh_index(m, mesh.file_id)
		if index < 0 {
			note(im, "%s: %s has no mesh with file id %d", im.current, path, mesh.file_id)
			return ""
		}
		return request_fbx_mesh(im, m, index, collision != .None ? nil : materials, collision)
	}
	return request_yaml_mesh(im, mesh.guid, collision != .None ? nil : materials, collision)
}

@(private)
tree_collision_model :: proc(data: rawptr, g: ^ui.Graph, object: int, mesh: uf.Ref, convex: bool) -> string {
	im := (^Unity_Import)(data)
	collision := Collision.Concave
	if convex {
		collision = .Convex
	} else {
		for i := object; i >= 0; i = g.objects[i].parent {
			if ui.component_of(g.objects[i], uf.CLASS_RIGIDBODY) != nil {
				collision = .Hulls
				break
			}
		}
	}
	return mesh_reference_model(im, mesh, nil, collision)
}

@(private)
tree_lod_model :: proc(data: rawptr, g: ^ui.Graph, group: int, levels: [][]int, heights: []f32) -> string {
	im := (^Unity_Import)(data)
	group_inverse := linalg.inverse(ui.world_of(g, group))
	parts := make([][]Lod_Part, len(levels), im.src.allocator)
	key := strings.builder_make(context.temp_allocator)
	for level, l in levels {
		list := make([dynamic]Lod_Part, im.src.allocator)
		for object in level {
			o := g.objects[object]
			filter := ui.component_of(o, uf.CLASS_MESH_FILTER)
			renderer := ui.component_of(o, uf.CLASS_MESH_RENDERER)
			if filter == nil {
				continue
			}
			mesh := uf.ref_of(filter, "m_Mesh")
			materials := make([dynamic]uf.Ref, context.temp_allocator)
			for r in uf.items_of(renderer, "m_Materials") {
				append(&materials, uf.as_ref(r))
			}
			part := Lod_Part {
				materials = clone_refs(im, materials[:]),
				placement = group_inverse * ui.world_of(g, object),
				guid      = strings.clone(mesh.guid, im.src.allocator),
				mesh      = -1,
			}
			if path, known := im.src.guids[mesh.guid]; known && strings.equal_fold(filepath.ext(path), ".fbx") {
				part.fbx = fbx_of(im, mesh.guid)
				if part.fbx == nil {
					continue
				}
				part.mesh = fbx_mesh_index(part.fbx, mesh.file_id)
				if part.mesh < 0 {
					continue
				}
				if len(materials) == 0 {
					part.materials = part.fbx.materials[part.mesh]
				}
			} else if !known {
				continue
			}
			for r in part.materials {
				material_index(im, material_key(im, r))
			}
			append(&list, part)
			fmt.sbprintf(&key, "%d:%s:%d:%s|", l, mesh.guid, mesh.file_id, refs_key(part.materials))
		}
		parts[l] = list[:]
	}
	name := ui.safe_name(g.objects[group].name, context.temp_allocator)
	asset := strings.concatenate({mirror_path(im, im.src.guids[current_guid(im)]), "_", name, "_lods"})
	i, _ := add_job(im, strings.concatenate({"lod:", strings.to_string(key)}, context.temp_allocator), {kind = .Lod, asset = asset, levels = parts, heights = clone_f32(im, heights)})
	return model_asset(im.jobs[i])
}

@(private)
clone_f32 :: proc(im: ^Unity_Import, v: []f32) -> []f32 {
	out := make([]f32, len(v), im.src.allocator)
	copy(out, v)
	return out
}

// The guid of the prefab or scene being converted.
@(private)
current_guid :: proc(im: ^Unity_Import) -> string {
	for a in im.src.catalog.assets {
		if a.path == im.current {
			return a.id
		}
	}
	return ""
}

@(private)
tree_skinned_model :: proc(data: rawptr, g: ^ui.Graph, root: int, renderers: []int) -> (model_path: string, sequence: string, bones: []int, at: int) {
	im := (^Unity_Import)(data)
	at = root
	first := ui.component_of(g.objects[renderers[0]], uf.CLASS_SKINNED_MESH_RENDERER)
	mesh := uf.ref_of(first, "m_Mesh")
	path, known := im.src.guids[mesh.guid]
	if !known {
		return
	}
	if strings.equal_fold(filepath.ext(path), ".fbx") {
		m := fbx_of(im, mesh.guid)
		if m == nil {
			return
		}
		model_path = request_fbx_model(im, mesh.guid)
		// The objects that are the model's nodes: found by name under root.
		names := make(map[string]bool, len(m.h.nodes), context.temp_allocator)
		for n in m.h.nodes {
			names[n.name] = true
		}
		taken := make([dynamic]int, im.src.allocator)
		collect :: proc(g: ^ui.Graph, i: int, names: map[string]bool, taken: ^[dynamic]int) {
			for c in g.objects[i].children {
				if names[g.objects[c].name] {
					append(taken, c)
				}
				collect(g, c, names, taken)
			}
		}
		collect(g, root, names, &taken)
		bones = taken[:]
		// Drawn where the model's top nodes hang.
		for n in m.h.nodes {
			if n.parent >= 0 {
				continue
			}
			for b in bones {
				if g.objects[b].name == n.name && g.objects[b].parent >= 0 {
					at = g.objects[b].parent
					break
				}
			}
			break
		}
		if linked := link_humanoid_clips(im, g, root, m, model_path); linked != "" {
			sequence = linked
		} else if clips := m.meta.model.clips; len(clips) > 0 {
			sequence = ui.safe_name(clips[0].name)
		} else if len(m.h.scene.clips) > 0 {
			sequence = ui.safe_name(m.h.scene.clips[0].name)
		}
		return
	}
	return skinned_from_prefab(im, g, root, renderers)
}

// ---- writing ---------------------------------------------------------------------------------

@(private)
write_model_jobs :: proc(im: ^Unity_Import, progress: ^Progress) {
	run_parallel(im, len(im.jobs), proc(im: ^Unity_Import, index: int) {
		job := &im.jobs[index]
		switch job.kind {
		case .Fbx_Whole:
			write_fbx_whole(im, job)
		case .Fbx_Mesh:
			write_fbx_mesh(im, job)
		case .Yaml_Mesh:
			write_yaml_mesh(im, job)
		case .Yaml_Skinned:
			write_skinned(im, job)
		case .Lod:
			write_lod(im, job)
		}
		if job.error != "" {
			sync.mutex_lock(&im.lock)
			append(&im.result.errors, fmt.aprintf("%s: %s", job.asset, job.error, allocator = im.src.allocator))
			sync.mutex_unlock(&im.lock)
		}
	}, progress)
}

// Face set names for materials and the remaps onto the converted ones;
// a material that did not convert shows as s&box's default.
@(private)
Material_Names :: struct {
	names:  [dynamic]string,
	remaps: [dynamic]vmdl.Material_Remap,
	seen:   map[string]int,
}

@(private)
material_name :: proc(im: ^Unity_Import, n: ^Material_Names, r: uf.Ref) -> int {
	key := material_key(im, r)
	if i, ok := n.seen[key]; ok {
		return i
	}
	i := len(n.names)
	name := fmt.tprintf("mat%d", i)
	asset := "materials/default.vmat"
	if index, has := im.material_of[key]; has && index < len(im.material_asset) && im.material_asset[index] != "" {
		asset = im.material_asset[index]
		name = fmt.tprintf("mat%d_%s", i, ui.safe_name(filepath.stem(asset), context.temp_allocator))
	}
	append(&n.names, name)
	append(&n.remaps, vmdl.Material_Remap{from = strings.concatenate({name, ".vmat"}), to = asset})
	n.seen[key] = i
	return i
}

@(private)
make_names :: proc() -> Material_Names {
	return {names = make([dynamic]string), remaps = make([dynamic]vmdl.Material_Remap), seen = make(map[string]int)}
}

// A mesh's parts pointed at material names by the part's reference.
@(private)
assign_materials :: proc(im: ^Unity_Import, m: ^model.Mesh, refs: []uf.Ref, names: ^Material_Names) {
	parts := make([]model.Mesh_Part, len(m.parts))
	for p, k in m.parts {
		parts[k] = p
		r := len(refs) > 0 ? refs[min(k, len(refs) - 1)] : uf.Ref{}
		parts[k].material = material_name(im, names, r)
	}
	m.parts = parts
}

@(private)
single_bone :: proc() -> model.Skeleton {
	bones := make([]model.Bone, 1)
	bones[0] = {name = "root", parent = -1, rest = model.TRANSFORM_IDENTITY}
	return {bones = bones, up_axis = .Z, unit_meters = 0.0254, unit_stated = true}
}

@(private)
write_dmx :: proc(im: ^Unity_Import, job: ^Model_Job, suffix: string, skeleton: model.Skeleton, meshes: []model.Mesh, names: []string) -> (asset: string, ok: bool) {
	asset = strings.concatenate({job.asset, suffix, ".dmx"})
	data := dmx.write_model(skeleton, meshes, names, filepath.stem(asset), forward_parity = 1)
	return asset, write_out(im, asset_file(im, asset), data)
}

@(private)
write_vmdl :: proc(im: ^Unity_Import, job: ^Model_Job, m: vmdl.Imported_Model) {
	text := vmdl.write_imported_model(m)
	if write_out(im, asset_file(im, model_asset(job^)), transmute([]byte)text) {
		sync.atomic_add(&im.result.models, 1)
	}
}

// The collision a job asks for, on its mesh files.
@(private)
collision_of :: proc(job: ^Model_Job, meshes: []model.Mesh, dmx_asset: string, out: ^vmdl.Imported_Model) {
	switch job.collision {
	case .None:
	case .Concave:
		files := make([]string, 1)
		files[0] = dmx_asset
		out.physics_meshes = files
	case .Convex, .Hulls:
		points := make([dynamic][3]f64, context.temp_allocator)
		for m in meshes {
			for p in m.positions {
				append(&points, [3]f64{f64(p.x), f64(p.y), f64(p.z)})
			}
		}
		shapes: []domain.Collision_Shape
		if job.collision == .Convex {
			hull := domain.convex_hull(points[:], 255)
			if len(hull.points) < 4 {
				return
			}
			list := make([]domain.Collision_Shape, 1)
			hull_points := make([][3]f32, len(hull.points))
			for p, k in hull.points {
				hull_points[k] = {f32(p.x), f32(p.y), f32(p.z)}
			}
			list[0] = {kind = .Hull, points = hull_points, triangles = hull.triangles, material = -1}
			shapes = list
		} else {
			shapes = domain.collision_build(meshes, nil, domain.COLLISION_DEFAULTS)
		}
		out.physics = domain.collision_modeldoc(shapes, 1, filepath.stem(job.asset))
	}
}

@(private)
write_fbx_mesh :: proc(im: ^Unity_Import, job: ^Model_Job) {
	m := job.fbx
	local := fbx.mesh_in_node(m.h, job.mesh, context.temp_allocator)
	mesh := ui.node_mesh_to_sbox(local, m.prefab.scale, context.temp_allocator)
	mesh.joints, mesh.weights = nil, nil
	names := make_names()
	assign_materials(im, &mesh, job.materials, &names)
	meshes := []model.Mesh{mesh}
	dmx_asset, ok := write_dmx(im, job, "", single_bone(), meshes, names.names[:])
	if !ok {
		return
	}
	out := vmdl.Imported_Model {
		remaps = names.remaps[:],
	}
	if job.collision == .None {
		out.meshes = {{name = "mesh", filename = dmx_asset}}
	}
	collision_of(job, meshes, dmx_asset, &out)
	write_vmdl(im, job, out)
}

@(private)
read_unity_mesh :: proc(im: ^Unity_Import, guid: string) -> (mesh: uf.Unity_Mesh, error: string) {
	path := im.src.guids[guid]
	data, ok := im.s.files.read_file(path, context.temp_allocator)
	if !ok {
		return {}, "cannot be read"
	}
	file, read_error := uf.read_yaml(string(data), context.temp_allocator)
	if read_error != "" {
		return {}, read_error
	}
	for d in file.docs {
		if d.class_id == uf.CLASS_MESH {
			return uf.read_mesh(d.body, im.src.version, context.temp_allocator)
		}
	}
	return {}, "holds no Mesh"
}

@(private)
write_yaml_mesh :: proc(im: ^Unity_Import, job: ^Model_Job) {
	um, error := read_unity_mesh(im, job.guid)
	if error != "" {
		job.error = error
		return
	}
	mesh := ui.unity_mesh_to_sbox(um.mesh, context.temp_allocator)
	mesh.joints, mesh.weights = nil, nil
	names := make_names()
	assign_materials(im, &mesh, job.materials, &names)
	meshes := []model.Mesh{mesh}
	dmx_asset, ok := write_dmx(im, job, "", single_bone(), meshes, names.names[:])
	if !ok {
		return
	}
	out := vmdl.Imported_Model {
		remaps = names.remaps[:],
	}
	if job.collision == .None {
		out.meshes = {{name = "mesh", filename = dmx_asset}}
	}
	collision_of(job, meshes, dmx_asset, &out)
	write_vmdl(im, job, out)
}

@(private)
write_fbx_whole :: proc(im: ^Unity_Import, job: ^Model_Job) {
	m := job.fbx
	scale := m.prefab.scale
	turn := ui.axis_turn(m.h.scene.skeleton.up_axis)
	skeleton := m.h.scene.skeleton
	if len(skeleton.bones) == 0 {
		skeleton = single_bone()
	} else {
		skeleton = ui.skeleton_to_sbox(skeleton, scale, turn, context.temp_allocator)
	}
	names := make_names()
	meshes := make([]model.Mesh, len(m.h.scene.meshes), context.temp_allocator)
	for source, i in m.h.scene.meshes {
		meshes[i] = ui.mesh_to_sbox(source, scale, turn, context.temp_allocator)
		if len(m.h.scene.skeleton.bones) == 0 {
			meshes[i].joints, meshes[i].weights = nil, nil
		}
		assign_materials(im, &meshes[i], m.materials[i], &names)
	}
	dmx_asset, ok := write_dmx(im, job, "", skeleton, meshes, names.names[:])
	if !ok {
		return
	}
	out := vmdl.Imported_Model {
		meshes    = {{name = "mesh", filename = dmx_asset}},
		remaps    = names.remaps[:],
		root_bone = len(skeleton.bones) > 0 ? vmdl.bone_name(skeleton.bones[0].name) : "",
	}
	if m.meta.model.add_colliders {
		job.collision = .Concave
		collision_of(job, meshes, dmx_asset, &out)
	}
	// Clips: the meta's cuts of the takes, else each take whole.
	if len(m.h.scene.skeleton.bones) > 0 && m.meta.model.import_animation && len(m.h.scene.clips) > 0 {
		entries := make([dynamic]vmdl.Anim_Entry, context.temp_allocator)
		takes := make(map[int]model.Clip, 4, context.temp_allocator)
		take_of :: proc(m: ^Unity_Fbx, takes: ^map[int]model.Clip, index: int) -> (model.Clip, bool) {
			if c, ok := takes[index]; ok {
				return c, true
			}
			clip, _, error := fbx.read_clip(m.data, index, context.temp_allocator)
			if error != "" {
				return {}, false
			}
			takes[index] = clip
			return clip, true
		}
		Cut :: struct {
			name:        string,
			take:        int,
			first, last: f32,
			loop:        bool,
		}
		cuts := make([dynamic]Cut, context.temp_allocator)
		if len(m.meta.model.clips) > 0 {
			for c in m.meta.model.clips {
				take := 0
				for info, k in m.h.scene.clips {
					if info.name == c.take {
						take = k
					}
				}
				start := len(m.h.scene.clips) > 0 ? m.h.scene.clips[take].start : 0
				append(&cuts, Cut{c.name, take, c.first_frame - start, c.last_frame - start, c.loop})
			}
		} else {
			for info, k in m.h.scene.clips {
				append(&cuts, Cut{info.name, k, 0, f32(max(info.frames - 1, 0)), true})
			}
		}
		used := make([dynamic]string, context.temp_allocator)
		for c in cuts {
			take, found := take_of(m, &takes, c.take)
			if !found || take.frames == 0 {
				continue
			}
			name, _ := domain.unique_name(ui.safe_name(c.name, context.temp_allocator), used[:], context.temp_allocator)
			append(&used, name)
			cut := ui.cut_clip(take, c.first, c.last, name, context.temp_allocator)
			clip := ui.clip_to_sbox(cut, m.h.scene.skeleton, scale, turn, context.temp_allocator)
			asset := strings.concatenate({job.asset, "_", name, ".dmx"})
			data := dmx.write_animation(skeleton, clip, name, options = {forward_parity = 1})
			if !write_out(im, asset_file(im, asset), data) {
				continue
			}
			append(&entries, vmdl.Anim_Entry{name = name, source = asset, looping = c.loop})
			sync.atomic_add(&im.result.animations, 1)
		}
		out.animations = entries[:]
	}
	write_vmdl(im, job, out)
	// A humanoid avatar becomes a Retargeter preset.
	meta := m.meta.model
	if im.request.presets && !im.request.dry_run && meta.animation_type == .Humanoid && len(meta.human) > 0 && len(m.h.scene.skeleton.bones) > 0 {
		mapping, mapped := ui.avatar_mapping(m.h.scene.skeleton, meta.human)
		if mapped >= 15 {
			name := strings.concatenate({"unity_", ui.safe_name(m.name, context.temp_allocator)}, context.temp_allocator)
			if error := retarget_save_preset(im.s, name, m.h.scene.skeleton, mapping); error == "" {
				sync.mutex_lock(&im.lock)
				append(&im.result.presets, strings.clone(name, im.src.allocator))
				sync.mutex_unlock(&im.lock)
			} else {
				note(im, "%s: the avatar could not be saved as a preset: %s", m.path, error)
			}
		}
	}
}

@(private)
write_lod :: proc(im: ^Unity_Import, job: ^Model_Job) {
	names := make_names()
	out := vmdl.Imported_Model{}
	files := make([dynamic]vmdl.Imported_Mesh, context.temp_allocator)
	groups := make([dynamic]vmdl.Lod_Group, context.temp_allocator)
	size: f32 = 0
	for level, l in job.levels {
		meshes := make([dynamic]model.Mesh, context.temp_allocator)
		for part in level {
			unity_space: model.Mesh
			if part.fbx != nil {
				local := fbx.mesh_in_node(part.fbx.h, part.mesh, context.temp_allocator)
				// The node's own points in Unity's space (mirrored, scaled).
				unity_space = local
				unity_space.positions = make([][3]f32, len(local.positions), context.temp_allocator)
				unity_space.normals = make([][3]f32, len(local.normals), context.temp_allocator)
				for p, k in local.positions {
					unity_space.positions[k] = ui.unity_point(p, part.fbx.prefab.scale, 1)
				}
				for nrm, k in local.normals {
					unity_space.normals[k] = ui.unity_normal(nrm, 1)
				}
				// v down already (the reader's); Unity's v is up.
				uvs := make([][2]f32, len(local.uvs), context.temp_allocator)
				for uv, k in local.uvs {
					uvs[k] = {uv.x, 1 - uv.y}
				}
				unity_space.uvs = uvs
			} else {
				um, error := read_unity_mesh(im, part.guid)
				if error != "" {
					continue
				}
				unity_space = um.mesh
			}
			// Placed in the group's space, then into s&box's.
			placed := unity_space
			placed.positions = make([][3]f32, len(unity_space.positions), context.temp_allocator)
			placed.normals = make([][3]f32, len(unity_space.normals), context.temp_allocator)
			for p, k in unity_space.positions {
				placed.positions[k] = ui.transform_point(part.placement, p)
			}
			normal_matrix := linalg.transpose(linalg.inverse(part.placement))
			for nrm, k in unity_space.normals {
				placed.normals[k] = linalg.normalize0(ui.transform_vector(normal_matrix, nrm))
			}
			mesh := ui.unity_mesh_to_sbox(placed, context.temp_allocator)
			mesh.joints, mesh.weights = nil, nil
			assign_materials(im, &mesh, part.materials, &names)
			append(&meshes, mesh)
			if l == 0 {
				for p in mesh.positions {
					size = max(size, abs(p.x), abs(p.y), abs(p.z))
				}
			}
		}
		if len(meshes) == 0 {
			continue
		}
		asset, ok := write_dmx(im, job, fmt.tprintf("_lod%d", l), single_bone(), meshes[:], names.names[:])
		if !ok {
			return
		}
		mesh_name := fmt.aprintf("lod%d", l)
		append(&files, vmdl.Imported_Mesh{name = mesh_name, filename = asset})
		// Unity switches below a screen height (of the object); ModelDoc
		// at a threshold of 50 over a half-unit sphere's width in pixels:
		// for an object of size D (inches) at 1080 rows, 50 * D / (1080 * h).
		threshold: f32 = 0
		if l > 0 {
			h := max(job.heights[l - 1], 0.001)
			threshold = 50 * max(size * 2, 1) / (1080 * h)
		}
		group_meshes := make([]string, 1)
		group_meshes[0] = mesh_name
		append(&groups, vmdl.Lod_Group{name = fmt.aprintf("LOD%d", l), threshold = threshold, meshes = group_meshes})
	}
	if len(files) == 0 {
		job.error = "its LOD group has no meshes"
		return
	}
	out.meshes = files[:]
	if len(groups) > 1 {
		out.lods = groups[:]
	}
	out.remaps = names.remaps[:]
	write_vmdl(im, job, out)
}
