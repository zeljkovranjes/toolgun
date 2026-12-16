package usecases

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import "../domain"
import gi "../domain/godotimport"
import "../formats/dmx"
import "../formats/fbx"
import "../formats/gltf"
import gd "../formats/godot"
import "../formats/model"
import "../formats/vmdl"

// The models a Godot import writes: a whole model file (what an imported
// .glb's scene holds, put together as one model with its skeleton and
// clips), a mesh resource drawn with a renderer's materials, a collision
// shape made of points or triangles, and a GridMap's cells. Jobs are
// registered while scenes convert (with the materials they draw with, so
// the material pass converts those), then built and written in parallel:
// a DMX in s&box's space and a .vmdl with its materials remapped,
// collision and clips.

@(private)
Godot_Job_Kind :: enum u8 {
	Whole,
	Mesh,
	Shape,
	Grid,
	Rig,
}

@(private)
Godot_Cell :: struct {
	position:    [3]i32,
	item:        int,
	orientation: int,
}

@(private)
Godot_Grid :: struct {
	library:    gi.Res,
	cell_size:  [3]f32,
	offset:     [3]f32,
	cell_scale: f32,
	cells:      []Godot_Cell,
}

@(private)
Godot_Job :: struct {
	kind:      Godot_Job_Kind,
	// The model's s&box path without extension (folder/name).
	asset:     string,
	// Whole: the model file's res:// path.
	path:      string,
	// Mesh and Shape: the resource.
	res:       gi.Res,
	// Mesh: per surface, the renderer's material (Nil for the mesh's own).
	materials: []gi.Material_Ref,
	grid:      Godot_Grid,
	// Rig: the node's path in the scene file path (from its root).
	node:      string,
	error:     string,
}

@(private = "file")
add_godot_job :: proc(im: ^Godot_Import, key: string, job: Godot_Job) -> (index: int, added: bool) {
	if i, ok := im.job_of[key]; ok {
		return i, false
	}
	job := job
	// Two keys can mirror to one path (sub-resources named alike).
	base := job.asset
	asset := base
	for k := 2; (asset in im.job_assets); k += 1 {
		asset = fmt.aprintf("%s_%d", base, k, allocator = im.src.allocator)
	}
	job.asset = strings.clone(asset, im.src.allocator)
	im.job_assets[job.asset] = true
	index = len(im.jobs)
	append(&im.jobs, job)
	im.job_of[strings.clone(key, im.src.allocator)] = index
	return index, true
}

@(private = "file")
job_vmdl :: proc(im: ^Godot_Import, job: Godot_Job) -> string {
	return strings.concatenate({job.asset, ".vmdl"}, im.src.allocator)
}

// A scene made from a glTF Godot never imported draws "@Source" meshes,
// read from the file itself.
@(private)
has_source_meshes :: proc(file: ^gi.File) -> bool {
	for s in file.doc.subs {
		if s.type == "@Source" {
			return true
		}
	}
	return false
}

// A clip name as a sequence name: "library/Idle" is the clip "library_idle".
@(private = "file")
sequence_name :: proc(name: string) -> string {
	if name == "" {
		return ""
	}
	flat, _ := strings.replace_all(name, "/", "_", context.temp_allocator)
	return gi.safe_name(flat, context.temp_allocator)
}

// ---- requests (pass one, while scenes convert) ----------------------------------------------

// A whole model file: its .vmdl, whether it moves (a Skinned Model
// Renderer) and the clip its AnimationPlayer plays on its own.
@(private)
request_whole_model :: proc(im: ^Godot_Import, path: string) -> (vmdl_path: string, skinned: bool, sequence: string) {
	ms := godot_model_scene(im.s, im.src, path)
	// Godot can import an OBJ as a single ArrayMesh rather than a scene.
	if ms.file != nil && ms.file.doc.type == "ArrayMesh" {
		return request_mesh_model(im, {ms.file, -1}, nil), false, ""
	}
	key := strings.concatenate({"model:", path}, context.temp_allocator)
	i, added := add_godot_job(im, key, {kind = .Whole, asset = godot_mirror(im, path), path = strings.clone(path, im.src.allocator)})
	if ms.file != nil && !has_source_meshes(ms.file) {
		tree, root := gi.instance_scene(im.loader, ms.file, context.temp_allocator)
		if root >= 0 {
			for &n in tree.nodes {
				switch n.type {
				case "MeshInstance3D":
					if added {
						if mb, has := gi.prop(&n, "mesh"); has {
							if r, ok := gi.resolve(im.loader, mb.file, mb.value); ok {
								register_mesh_materials(im, r, node_material_refs(&n))
							}
						}
					}
				case "AnimationPlayer":
					if sequence == "" {
						sequence = sequence_name(gd.as_text(gi.prop_value(&n, "autoplay")))
					}
				}
			}
		}
	} else if added {
		register_raw_materials(im, path)
	}
	return job_vmdl(im, im.jobs[i]), ms.whole, strings.clone(sequence, im.src.allocator)
}

// A mesh resource drawn with materials (per surface; Nil for its own).
@(private)
request_mesh_model :: proc(im: ^Godot_Import, r: gi.Res, materials: []gi.Material_Ref) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "mesh:")
	strings.write_string(&b, gi.res_key(r, context.temp_allocator))
	last := -1
	for m, k in materials {
		if m.value.kind != .Nil {
			last = k
		}
	}
	for k in 0 ..= last {
		strings.write_byte(&b, ';')
		if materials[k].value.kind != .Nil {
			if mr, ok := gi.resolve(im.loader, materials[k].file, materials[k].value); ok {
				strings.write_string(&b, gi.res_key(mr, context.temp_allocator))
			} else {
				strings.write_byte(&b, '?')
			}
		}
	}
	key := strings.to_string(b)
	res := gi.res_resource(r)
	base := godot_mirror(im, r.file.path)
	if r.index >= 0 {
		name := gd.text_of(res.props, "resource_name")
		if name == "" {
			name = res.id
		}
		// An imported model's meshes are often named after it ("brick-brick").
		short := gi.safe_name(name, context.temp_allocator)
		stem := filepath.base(base)
		for strings.has_prefix(short, stem) && len(short) > len(stem) && short[len(stem)] == '_' {
			short = short[len(stem) + 1:]
		}
		base = strings.concatenate({base, "_", short}, context.temp_allocator)
	}
	if last >= 0 {
		base = strings.concatenate({base, "_", short_hash(key)}, context.temp_allocator)
	}
	refs := make([]gi.Material_Ref, last + 1, im.src.allocator)
	copy(refs, materials[:last + 1])
	i, added := add_godot_job(im, key, {kind = .Mesh, asset = base, res = r, materials = refs})
	if added {
		register_mesh_materials(im, r, refs)
	}
	return job_vmdl(im, im.jobs[i])
}

// A convex, concave or height map shape as a collision model.
@(private)
request_shape_model :: proc(im: ^Godot_Import, r: gi.Res) -> string {
	key := strings.concatenate({"shape:", gi.res_key(r, context.temp_allocator)}, context.temp_allocator)
	base := godot_mirror(im, r.file.path)
	if r.index >= 0 {
		base = strings.concatenate({base, "_", gi.safe_name(gi.res_resource(r).id, context.temp_allocator)}, context.temp_allocator)
	}
	base = strings.concatenate({base, "_collision"}, context.temp_allocator)
	i, _ := add_godot_job(im, key, {kind = .Shape, asset = base, res = r})
	return job_vmdl(im, im.jobs[i])
}

// A GridMap's cells as one model ("" when it draws nothing). Its cells are
// read now: the tree lives only while its scene converts.
@(private)
request_grid_model :: proc(im: ^Godot_Import, t: ^gi.Tree, node: int) -> string {
	n := &t.nodes[node]
	lib_bound, has := gi.prop(n, "mesh_library")
	if !has {
		lib_bound, has = gi.prop(n, "theme")
	}
	if !has {
		return ""
	}
	library, ok := gi.resolve(im.loader, lib_bound.file, lib_bound.value)
	if !ok {
		return ""
	}
	grid := Godot_Grid {
		library    = library,
		cell_size  = gd.vec3(gi.prop_value(n, "cell_size"), {2, 2, 2}),
		cell_scale = f32(gd.as_f64(gi.prop_value(n, "cell_scale"), 1)),
	}
	centre := [3]bool{gd.as_bool(gi.prop_value(n, "cell_center_x"), true), gd.as_bool(gi.prop_value(n, "cell_center_y"), true), gd.as_bool(gi.prop_value(n, "cell_center_z"), true)}
	for k in 0 ..< 3 {
		grid.offset[k] = centre[k] ? grid.cell_size[k] * 0.5 : 0
	}
	data := gi.prop_value(n, "data")
	cells_value, _ := gd.dict_get(data, "cells")
	ints := int_list(cells_value)
	cells := make([dynamic]Godot_Cell, im.src.allocator)
	used := make(map[int]bool, 16, context.temp_allocator)
	// Three ints a cell: x and y (int16 each), z, then the item (16 bits)
	// and its orientation (5 bits).
	for k := 0; k + 2 < len(ints); k += 3 {
		a, b, c := u32(ints[k]), u32(ints[k + 1]), u32(ints[k + 2])
		cell := Godot_Cell {
			position    = {i32(i16(a & 0xffff)), i32(i16(a >> 16)), i32(i16(b & 0xffff))},
			item        = int(c & 0xffff),
			orientation = int((c >> 16) & 31),
		}
		append(&cells, cell)
		used[cell.item] = true
	}
	if len(cells) == 0 {
		return ""
	}
	grid.cells = cells[:]
	path := node_path(t, node)
	key := strings.concatenate({"grid:", im.current_id, "#", path}, context.temp_allocator)
	base := strings.concatenate({godot_mirror(im, im.current_id), "_", gi.safe_name(n.name, context.temp_allocator)}, context.temp_allocator)
	i, added := add_godot_job(im, key, {kind = .Grid, asset = base, grid = grid})
	if added {
		props := gi.res_resource(library).props
		for item in used {
			if v, has_mesh := gd.get(props, fmt.tprintf("item/%d/mesh", item)); has_mesh {
				if mr, mesh_ok := gi.resolve(im.loader, library.file, v); mesh_ok {
					register_mesh_materials(im, mr, nil)
				}
			}
		}
	}
	return job_vmdl(im, im.jobs[i])
}

// A skeleton built in a scene with its AnimationPlayer's clips (Godot 3's
// characters) as one model, rooted at node; written once for the scene file
// it comes from, however many scenes instance it.
@(private)
request_rig_model :: proc(im: ^Godot_Import, t: ^gi.Tree, node: int) -> (vmdl_path: string, sequence: string) {
	n := &t.nodes[node]
	from := n.from
	if from == "" {
		return "", ""
	}
	// Its path from the root of the file it comes from.
	parts := make([dynamic]string, context.temp_allocator)
	for i := node; i >= 0; i = t.nodes[i].parent {
		p := t.nodes[i].parent
		if p < 0 || t.nodes[p].from != from {
			break
		}
		append(&parts, t.nodes[i].name)
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, ".")
	#reverse for p in parts {
		strings.write_byte(&b, '/')
		strings.write_string(&b, p)
	}
	path := strings.to_string(b)
	key := strings.concatenate({"rig:", from, "#", path}, context.temp_allocator)
	asset := godot_mirror(im, from)
	if len(parts) > 0 {
		asset = strings.concatenate({asset, "_", gi.safe_name(n.name, context.temp_allocator)}, context.temp_allocator)
	}
	i, added := add_godot_job(im, key, {kind = .Rig, asset = asset, path = strings.clone(from, im.src.allocator), node = strings.clone(path, im.src.allocator)})
	walk :: proc(im: ^Godot_Import, t: ^gi.Tree, i: int, added: bool, sequence: ^string) {
		n := &t.nodes[i]
		switch n.type {
		case "MeshInstance3D":
			if added {
				if mb, has := gi.prop(n, "mesh"); has {
					if r, ok := gi.resolve(im.loader, mb.file, mb.value); ok {
						register_mesh_materials(im, r, node_material_refs(n))
					}
				}
			}
		case "AnimationPlayer":
			if sequence^ == "" {
				sequence^ = sequence_name(gd.as_text(gi.prop_value(n, "autoplay")))
			}
		}
		for c in n.children {
			if t.nodes[c].model == "" {
				walk(im, t, c, added, sequence)
			}
		}
	}
	walk(im, t, node, added, &sequence)
	return job_vmdl(im, im.jobs[i]), strings.clone(sequence, im.src.allocator)
}

@(private = "file")
node_path :: proc(t: ^gi.Tree, node: int) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for i := node; i >= 0; i = t.nodes[i].parent {
		append(&parts, t.nodes[i].name)
	}
	b := strings.builder_make(context.temp_allocator)
	#reverse for p in parts {
		strings.write_byte(&b, '/')
		strings.write_string(&b, p)
	}
	return strings.to_string(b)
}

@(private = "file")
int_list :: proc(v: gd.Value) -> []i64 {
	out := make([dynamic]i64, context.temp_allocator)
	switch {
	case len(v.i32s) > 0:
		for x in v.i32s {
			append(&out, i64(x))
		}
	case len(v.nums) > 0:
		for x in v.nums {
			append(&out, i64(x))
		}
	case len(v.f64s) > 0:
		for x in v.f64s {
			append(&out, i64(x))
		}
	case:
		for x in v.list {
			append(&out, gd.as_int(x))
		}
	}
	return out[:]
}

@(private = "file")
vec3_list :: proc(v: gd.Value) -> [][3]f32 {
	out := make([dynamic][3]f32, context.temp_allocator)
	switch {
	case len(v.f32s) > 0:
		for k := 0; k + 2 < len(v.f32s); k += 3 {
			append(&out, [3]f32{v.f32s[k], v.f32s[k + 1], v.f32s[k + 2]})
		}
	case len(v.f64s) > 0:
		for k := 0; k + 2 < len(v.f64s); k += 3 {
			append(&out, [3]f32{f32(v.f64s[k]), f32(v.f64s[k + 1]), f32(v.f64s[k + 2])})
		}
	case len(v.nums) > 0:
		for k := 0; k + 2 < len(v.nums); k += 3 {
			append(&out, [3]f32{f32(v.nums[k]), f32(v.nums[k + 1]), f32(v.nums[k + 2])})
		}
	case:
		for x in v.list {
			append(&out, gd.vec3(x, {}))
		}
	}
	return out[:]
}

@(private = "file")
float_list :: proc(v: gd.Value) -> []f32 {
	if len(v.f32s) > 0 {
		return v.f32s
	}
	out := make([dynamic]f32, context.temp_allocator)
	for x in v.f64s {
		append(&out, f32(x))
	}
	for x in v.nums {
		append(&out, f32(x))
	}
	return out[:]
}

// A MeshInstance3D's materials per surface, as convert reads them.
@(private = "file")
node_material_refs :: proc(n: ^gi.Node) -> []gi.Material_Ref {
	refs := make([]gi.Material_Ref, 32, context.temp_allocator)
	whole, has_whole := gi.prop(n, "material_override")
	for k in 0 ..< len(refs) {
		if has_whole && whole.value.kind != .Nil {
			refs[k] = {whole.file, whole.value}
		} else if s, has := gi.prop(n, fmt.tprintf("surface_material_override/%d", k)); has && s.value.kind != .Nil {
			refs[k] = {s.file, s.value}
		} else if s3, has3 := gi.prop(n, fmt.tprintf("material/%d", k)); has3 && s3.value.kind != .Nil {
			refs[k] = {s3.file, s3.value}
		}
	}
	return refs
}

// A mesh resource's material values per surface, without reading its arrays.
@(private = "file")
surface_material_values :: proc(res: gd.Resource) -> []gd.Value {
	out := make([dynamic]gd.Value, context.temp_allocator)
	switch res.type {
	case "ArrayMesh", "Mesh":
		if list, ok := gd.get(res.props, "_surfaces"); ok && list.kind == .Array {
			for d in list.list {
				v, _ := gd.dict_get(d, "material")
				append(&out, v)
			}
		} else {
			for p in res.props {
				if strings.has_prefix(p.name, "surfaces/") {
					v, _ := gd.dict_get(p.value, "material")
					append(&out, v)
				}
			}
		}
	case:
		v, _ := gd.get(res.props, "material")
		append(&out, v)
	}
	return out[:]
}

@(private = "file")
register_value :: proc(im: ^Godot_Import, file: ^gi.File, v: gd.Value) {
	if v.kind == .Nil || file == nil {
		return
	}
	if r, ok := gi.resolve(im.loader, file, v); ok {
		godot_material_index(im, r)
	}
}

@(private = "file")
source_key :: proc(path: string, index: int) -> string {
	return fmt.tprintf("src:%s#%d", path, index)
}

@(private = "file")
register_source :: proc(im: ^Godot_Import, sm: ^Godot_Source_Model, path: string, index: int) {
	if index < 0 || index >= len(sm.materials.materials) {
		return
	}
	name := sm.materials.materials[index].name
	if name == "" {
		name = fmt.tprintf("%s_%d", filepath.stem(path), index)
	}
	material_entry(im, source_key(path, index), {kind = .Source, path = strings.clone(path, im.src.allocator), index = index, name = strings.clone(name, im.src.allocator)})
}

// The materials a mesh draws with: a renderer's per surface, else its own.
@(private = "file")
register_mesh_materials :: proc(im: ^Godot_Import, r: gi.Res, refs: []gi.Material_Ref) {
	res := gi.res_resource(r)
	if res.type == "@Source" {
		path := gd.text_of(res.props, "source")
		sm := godot_source_model(im.s, im.src, path)
		mesh := source_mesh(sm, res)
		if mesh == nil {
			return
		}
		for p, k in mesh.parts {
			if k < len(refs) && refs[k].value.kind != .Nil {
				register_value(im, refs[k].file, refs[k].value)
			} else {
				register_source(im, sm, path, p.material)
			}
		}
		return
	}
	for v, k in surface_material_values(res) {
		if k < len(refs) && refs[k].value.kind != .Nil {
			register_value(im, refs[k].file, refs[k].value)
		} else {
			register_value(im, r.file, v)
		}
	}
}

// A model file Godot never imported: a glTF's own materials.
@(private = "file")
register_raw_materials :: proc(im: ^Godot_Import, path: string) {
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".glb", ".gltf":
		sm := godot_source_model(im.s, im.src, path)
		for _, k in sm.materials.materials {
			register_source(im, sm, path, k)
		}
	}
}

// The glTF mesh an "@Source" resource stands for.
@(private = "file")
source_mesh :: proc(sm: ^Godot_Source_Model, res: gd.Resource) -> ^model.Mesh {
	node := gd.int_of(res.props, "node", -1)
	if sm.error != "" || node < 0 || node >= len(sm.node_mesh) {
		return nil
	}
	mi := sm.node_mesh[node]
	if mi < 0 || mi >= len(sm.scene.meshes) {
		return nil
	}
	return &sm.scene.meshes[mi]
}

// ---- lookups (pass three; the material table no longer changes) ----------------------------

@(private = "file")
lookup_value :: proc(im: ^Godot_Import, file: ^gi.File, v: gd.Value) -> int {
	if v.kind == .Nil || file == nil {
		return -1
	}
	r, ok := gi.resolve(im.loader, file, v)
	if !ok {
		return -1
	}
	return lookup_key(im, strings.concatenate({"res:", gi.res_key(r, context.temp_allocator)}, context.temp_allocator))
}

@(private = "file")
lookup_key :: proc(im: ^Godot_Import, key: string) -> int {
	if i, ok := im.material_of[key]; ok {
		return i
	}
	return -1
}

// A material's name in a model and its remap onto the converted one; one
// that did not convert shows as s&box's default.
@(private = "file")
godot_material_name :: proc(im: ^Godot_Import, n: ^Material_Names, index: int) -> int {
	key := fmt.tprintf("%d", index)
	if i, ok := n.seen[key]; ok {
		return i
	}
	i := len(n.names)
	name := fmt.aprintf("mat%d", i)
	asset := "materials/default.vmat"
	if index >= 0 && index < len(im.material_asset) && im.material_asset[index] != "" {
		asset = im.material_asset[index]
		name = fmt.aprintf("mat%d_%s", i, gi.safe_name(filepath.stem(asset), context.temp_allocator))
	}
	append(&n.names, name)
	append(&n.remaps, vmdl.Material_Remap{from = strings.concatenate({name, ".vmat"}), to = asset})
	n.seen[strings.clone(key)] = i
	return i
}

// ---- writing (pass three, in parallel) ------------------------------------------------------

@(private)
write_godot_jobs :: proc(im: ^Godot_Import, progress: ^Progress) {
	godot_parallel(im, len(im.jobs), proc(im: ^Godot_Import, index: int) {
		context.allocator = context.temp_allocator
		job := &im.jobs[index]
		switch job.kind {
		case .Whole:
			write_whole(im, job)
		case .Mesh:
			write_mesh(im, job)
		case .Shape:
			write_shape(im, job)
		case .Grid:
			write_grid(im, job)
		case .Rig:
			write_rig(im, job)
		}
		if job.error != "" {
			sync.mutex_lock(&im.lock)
			append(&im.result.errors, fmt.aprintf("%s: %s", job.asset, job.error, allocator = im.src.allocator))
			sync.mutex_unlock(&im.lock)
		}
	}, progress)
}

@(private = "file")
write_job_dmx :: proc(im: ^Godot_Import, job: ^Godot_Job, suffix: string, skeleton: model.Skeleton, meshes: []model.Mesh, names: []string) -> (asset: string, ok: bool) {
	asset = strings.concatenate({job.asset, suffix, ".dmx"})
	data := dmx.write_model(skeleton, meshes, names, filepath.stem(asset), forward_parity = 1)
	return asset, godot_write(im, godot_asset_file(im, asset), data)
}

@(private = "file")
write_job_vmdl :: proc(im: ^Godot_Import, job: ^Godot_Job, m: vmdl.Imported_Model) {
	text := vmdl.write_imported_model(m)
	if godot_write(im, godot_asset_file(im, strings.concatenate({job.asset, ".vmdl"})), transmute([]byte)text) {
		sync.atomic_add(&im.result.models, 1)
	}
}

// Whether a clip scales a bone.
@(private = "file")
clips_scaled :: proc(clips: []model.Clip) -> bool {
	for c in clips {
		for s in c.scales {
			if linalg.length(s - 1) > 1e-4 {
				return true
			}
		}
	}
	return false
}

// A model in Godot's space (metres, Y up) written in s&box's: mesh parts'
// materials are indices into the import's material table (-1: default).
@(private = "file")
write_godot_model :: proc(im: ^Godot_Import, job: ^Godot_Job, skeleton: model.Skeleton, meshes: []model.Mesh, clips: []model.Clip, loops: []bool, collision := false) {
	if len(meshes) == 0 && len(clips) == 0 {
		job.error = "draws nothing"
		return
	}
	has_bones := len(skeleton.bones) > 0
	// DMX joints and s&box bones have no scale: a scaled bone (the platformer
	// robot's Skeleton node is 0.3, its bones 1) has its scale carried into
	// where its children are, at rest and in every frame, else the clips
	// stretch the limbs by the scale's inverse.
	skeleton := skeleton
	clips := clips
	if has_bones && (domain.skeleton_scaled(skeleton) || clips_scaled(clips)) {
		rigid := make([]model.Clip, len(clips))
		for c, k in clips {
			rigid[k] = domain.rigid_clip(skeleton, c)
		}
		clips = rigid
		skeleton = domain.rigid_skeleton(skeleton)
	}
	sk := has_bones ? gi.skeleton_to_sbox(skeleton) : single_bone()
	names := make_names()
	out_meshes := make([]model.Mesh, len(meshes))
	for m, i in meshes {
		out_meshes[i] = gi.mesh_to_sbox(m)
		if !has_bones {
			out_meshes[i].joints, out_meshes[i].weights = nil, nil
		}
		parts := make([]model.Mesh_Part, len(m.parts))
		for p, k in m.parts {
			parts[k] = p
			parts[k].material = godot_material_name(im, &names, p.material)
		}
		out_meshes[i].parts = parts
	}
	out := vmdl.Imported_Model {
		root_bone = has_bones ? vmdl.bone_name(sk.bones[0].name) : "",
	}
	if len(out_meshes) > 0 {
		dmx_asset, ok := write_job_dmx(im, job, "", sk, out_meshes, names.names[:])
		if !ok {
			return
		}
		out.meshes = {{name = "mesh", filename = dmx_asset}}
		out.remaps = names.remaps[:]
		if collision {
			files := make([]string, 1)
			files[0] = dmx_asset
			out.physics_meshes = files
		}
	}
	if has_bones && len(clips) > 0 {
		entries := make([dynamic]vmdl.Anim_Entry)
		used := make([dynamic]string)
		for clip, k in clips {
			if clip.frames == 0 {
				continue
			}
			name, _ := domain.unique_name(sequence_name(clip.name != "" ? clip.name : "clip"), used[:])
			append(&used, name)
			c := gi.clip_to_sbox(clip)
			c.name = name
			asset := strings.concatenate({job.asset, "_", name, ".dmx"})
			data := dmx.write_animation(sk, c, name, options = {forward_parity = 1})
			if !godot_write(im, godot_asset_file(im, asset), data) {
				continue
			}
			append(&entries, vmdl.Anim_Entry{name = name, source = asset, looping = k < len(loops) && loops[k]})
			sync.atomic_add(&im.result.animations, 1)
		}
		out.animations = entries[:]
	}
	write_job_vmdl(im, job, out)
	// A humanoid skeleton (Godot's retargeted bone names, or one the
	// Retargeter recognises) becomes a Retargeter preset.
	if im.request.presets && !im.request.dry_run && (job.kind == .Whole || job.kind == .Rig) && has_bones {
		mapping, _ := domain.detect_mapping(sk, nil)
		mapped := 0
		for b in mapping.bones {
			if b >= 0 {
				mapped += 1
			}
		}
		if mapped >= 15 {
			name := strings.concatenate({"godot_", gi.safe_name(filepath.stem(job.path))})
			if error := retarget_save_preset(im.s, name, sk, mapping); error == "" {
				sync.mutex_lock(&im.lock)
				append(&im.result.presets, strings.clone(name, im.src.allocator))
				sync.mutex_unlock(&im.lock)
			} else {
				godot_note(im, "%s: the skeleton could not be saved as a preset: %s", job.path, error)
			}
		}
	}
}

@(private = "file")
write_whole :: proc(im: ^Godot_Import, job: ^Godot_Job) {
	ms := godot_model_scene(im.s, im.src, job.path)
	if ms.file == nil || has_source_meshes(ms.file) {
		write_raw(im, job)
		return
	}
	tree, root := gi.instance_scene(im.loader, ms.file, context.temp_allocator)
	if root < 0 {
		job.error = "holds no node"
		return
	}
	write_built(im, job, gi.build_model(im.loader, &tree, root, ms.file.doc.major, context.temp_allocator))
}

// A skeleton built in a scene and its clips: the scene file instanced on
// its own and built from the rig's node.
@(private = "file")
write_rig :: proc(im: ^Godot_Import, job: ^Godot_Job) {
	file := godot_file(im.s, im.src, job.path)
	if file == nil {
		job.error = "its scene cannot be read"
		return
	}
	tree, root := gi.instance_scene(im.loader, file, context.temp_allocator)
	node := gi.node_at(&tree, root, job.node)
	if node < 0 {
		job.error = fmt.aprintf("%s is not in the scene", job.node, allocator = im.src.allocator)
		return
	}
	write_built(im, job, gi.build_model(im.loader, &tree, node, file.doc.major, context.temp_allocator))
}

// A model built from a tree: its material slots to the import's materials.
@(private = "file")
write_built :: proc(im: ^Godot_Import, job: ^Godot_Job, m: gi.Model) {
	for n in m.notes {
		godot_note(im, "%s: %s", job.path, n)
	}
	slot_index := make([]int, len(m.materials))
	for slot, k in m.materials {
		slot_index[k] = slot.res.file == nil ? -1 : lookup_key(im, strings.concatenate({"res:", slot.key}))
	}
	for &mesh in m.meshes {
		for &p in mesh.parts {
			p.material = p.material >= 0 && p.material < len(slot_index) ? slot_index[p.material] : -1
		}
	}
	write_godot_model(im, job, m.skeleton, m.meshes[:], m.clips[:], m.loops[:])
}

// A model file Godot never imported, read with toolgun's own readers:
// glTF (Godot's space already) and FBX (taken into it, as Godot's FBX
// importer does).
@(private = "file")
write_raw :: proc(im: ^Godot_Import, job: ^Godot_Job) {
	ext := strings.to_lower(filepath.ext(job.path))
	disk := godot_disk_path(im.src, job.path)
	switch ext {
	case ".glb", ".gltf":
	case ".fbx":
	case:
		job.error = fmt.aprintf("Godot has not imported this %s file (open the project in Godot once); toolgun reads glTF and FBX itself", ext, allocator = im.src.allocator)
		return
	}
	data, ok := im.s.files.read_file(disk, context.allocator)
	if !ok {
		job.error = "the file is not there (only its .import), and Godot has no imported copy"
		return
	}
	scene: model.Scene
	error: string
	clips := make([dynamic]model.Clip)
	loops := make([dynamic]bool)
	if ext == ".fbx" {
		scene, error = fbx.read(data, allow_static = true)
		if error != "" {
			job.error = strings.clone(error, im.src.allocator)
			return
		}
		if len(scene.skeleton.bones) > 0 {
			for info, k in scene.clips {
				clip, _, clip_error := fbx.read_clip(data, k)
				if clip_error == "" {
					clip.name = info.name
					append(&clips, clip)
					append(&loops, true)
				}
			}
		}
		fbx_to_godot(&scene, clips[:])
		for &mesh in scene.meshes {
			for &p in mesh.parts {
				p.material = -1
			}
		}
		if len(scene.materials) > 0 {
			godot_note(im, "%s: an FBX's materials are s&box's default (Godot has not imported the file)", job.path)
		}
	} else {
		Files :: struct {
			s:      Services,
			folder: string,
		}
		files := Files{im.s, filepath.dir(disk)}
		loader := gltf.Loader {
			data = &files,
			procedure = proc(data: rawptr, uri: string) -> ([]byte, bool) {
				f := (^Files)(data)
				return f.s.files.read_file(join({f.folder, uri}), context.allocator)
			},
		}
		scene, error = gltf.read(data, loader, allow_static = true)
		if error != "" {
			job.error = strings.clone(error, im.src.allocator)
			return
		}
		if len(scene.skeleton.bones) > 0 {
			for info, k in scene.clips {
				clip, _, clip_error := gltf.read_clip(data, loader, k)
				if clip_error == "" {
					clip.name = info.name
					append(&clips, clip)
					append(&loops, true)
				}
			}
		}
		for &mesh in scene.meshes {
			for &p in mesh.parts {
				p.material = p.material >= 0 ? lookup_key(im, source_key(job.path, p.material)) : -1
			}
		}
	}
	write_godot_model(im, job, scene.skeleton, scene.meshes, clips[:], loops[:])
}

// An FBX in its own axes and units taken into Godot's: Y up, metres.
@(private)
fbx_to_godot :: proc(scene: ^model.Scene, clips: []model.Clip) {
	unit := scene.skeleton.unit_meters != 0 ? scene.skeleton.unit_meters : 0.01
	turn := quaternion128(1)
	#partial switch scene.skeleton.up_axis {
	case .Z:
		turn = linalg.quaternion_angle_axis_f32(-math.PI / 2, {1, 0, 0})
	case .X:
		turn = linalg.quaternion_angle_axis_f32(math.PI / 2, {0, 0, 1})
	}
	for &m in scene.meshes {
		positions := make([][3]f32, len(m.positions))
		for p, i in m.positions {
			positions[i] = linalg.quaternion_mul_vector3(turn, p * unit)
		}
		m.positions = positions
		normals := make([][3]f32, len(m.normals))
		for n, i in m.normals {
			normals[i] = linalg.quaternion_mul_vector3(turn, n)
		}
		m.normals = normals
		if len(m.bind_positions) > 0 {
			bind := make([][3]f32, len(m.bind_positions))
			for p, i in m.bind_positions {
				bind[i] = linalg.quaternion_mul_vector3(turn, p * unit)
			}
			m.bind_positions = bind
		}
	}
	bones := make([]model.Bone, len(scene.skeleton.bones))
	for b, i in scene.skeleton.bones {
		bones[i] = b
		bones[i].rest.translation *= unit
		if b.parent < 0 {
			bones[i].rest.translation = linalg.quaternion_mul_vector3(turn, bones[i].rest.translation)
			bones[i].rest.rotation = turn * b.rest.rotation
		}
	}
	scene.skeleton.bones = bones
	scene.skeleton.up_axis = .Y
	scene.skeleton.unit_meters = 1
	for &c in clips {
		for f in 0 ..< c.frames {
			for b in 0 ..< min(c.bone_count, len(bones)) {
				k := f * c.bone_count + b
				c.translations[k] *= unit
				if bones[b].parent < 0 {
					c.translations[k] = linalg.quaternion_mul_vector3(turn, c.translations[k])
					c.rotations[k] = turn * c.rotations[k]
				}
			}
		}
	}
}

// A mesh resource in its own space, with its materials.
@(private = "file")
write_mesh :: proc(im: ^Godot_Import, job: ^Godot_Job) {
	res := gi.res_resource(job.res)
	meshes := make([dynamic]model.Mesh)
	if res.type == "@Source" {
		path := gd.text_of(res.props, "source")
		sm := godot_source_model(im.s, im.src, path)
		source := source_mesh(sm, res)
		if source == nil {
			job.error = sm.error != "" ? strings.clone(sm.error, im.src.allocator) : "its mesh cannot be read"
			return
		}
		node := gd.int_of(res.props, "node", -1)
		// The file's meshes are in its root's space; the node's object
		// carries the node's transform.
		to_local := linalg.inverse(sm.worlds[node])
		normal_m := linalg.transpose(sm.worlds[node])
		mesh := source^
		mesh.positions = make([][3]f32, len(source.positions))
		for p, i in source.positions {
			mesh.positions[i] = (to_local * [4]f32{p.x, p.y, p.z, 1}).xyz
		}
		mesh.normals = make([][3]f32, len(source.normals))
		for n, i in source.normals {
			mesh.normals[i] = linalg.normalize0((normal_m * [4]f32{n.x, n.y, n.z, 0}).xyz)
		}
		mesh.joints, mesh.weights, mesh.bind_positions = nil, nil, nil
		parts := make([]model.Mesh_Part, len(source.parts))
		for p, k in source.parts {
			parts[k] = p
			if k < len(job.materials) && job.materials[k].value.kind != .Nil {
				parts[k].material = lookup_value(im, job.materials[k].file, job.materials[k].value)
			} else {
				parts[k].material = p.material >= 0 ? lookup_key(im, source_key(path, p.material)) : -1
			}
		}
		mesh.parts = parts
		append(&meshes, mesh)
	} else {
		surfaces, error := gd.read_mesh(res, job.res.file.doc.major)
		if error != "" {
			job.error = strings.clone(error, im.src.allocator)
			return
		}
		for s, k in surfaces {
			material := -1
			if k < len(job.materials) && job.materials[k].value.kind != .Nil {
				material = lookup_value(im, job.materials[k].file, job.materials[k].value)
			} else {
				material = lookup_value(im, job.res.file, s.material)
			}
			append(&meshes, surface_mesh(s, material))
		}
	}
	write_godot_model(im, job, {up_axis = .Y, unit_meters = 1}, meshes[:], nil, nil)
}

@(private = "file")
surface_mesh :: proc(s: gd.Surface, material: int) -> model.Mesh {
	parts := make([]model.Mesh_Part, 1)
	parts[0] = {first = 0, count = len(s.indices), material = material}
	return {name = s.name, positions = s.positions, normals = s.normals, uvs = s.uvs, colors = s.colors, indices = s.indices, parts = parts}
}

// A collision shape: a hull of its points, or its triangles (a concave
// shape, a height map) as a physics mesh.
@(private = "file")
write_shape :: proc(im: ^Godot_Import, job: ^Godot_Job) {
	res := gi.res_resource(job.res)
	switch res.type {
	case "ConvexPolygonShape3D", "ConvexPolygonShape":
		v, _ := gd.get(res.props, "points")
		points := vec3_list(v)
		cloud := make([][3]f64, len(points))
		for p, i in points {
			q := gi.to_sbox_position(p)
			cloud[i] = {f64(q.x), f64(q.y), f64(q.z)}
		}
		hull := domain.convex_hull(cloud, 255)
		if len(hull.points) < 4 {
			job.error = "a convex shape with fewer than four points apart"
			return
		}
		hull_points := make([][3]f32, len(hull.points))
		for p, k in hull.points {
			hull_points[k] = {f32(p.x), f32(p.y), f32(p.z)}
		}
		shapes := make([]domain.Collision_Shape, 1)
		shapes[0] = {kind = .Hull, points = hull_points, triangles = hull.triangles, material = -1}
		write_job_vmdl(im, job, {physics = domain.collision_modeldoc(shapes, 1, filepath.stem(job.asset))})
		return
	case "ConcavePolygonShape3D", "ConcavePolygonShape":
		v, _ := gd.get(res.props, "data")
		if v.kind == .Nil {
			v, _ = gd.get(res.props, "faces")
		}
		triangles := vec3_list(v)
		mesh := model.Mesh {
			name      = "collision",
			positions = triangles,
			indices   = make([]u32, len(triangles) / 3 * 3),
		}
		for k in 0 ..< len(mesh.indices) {
			mesh.indices[k] = u32(k)
		}
		write_collision_mesh(im, job, mesh)
	case "HeightMapShape3D", "HeightMapShape":
		w := gd.int_of(res.props, "map_width", 2)
		d := gd.int_of(res.props, "map_depth", 2)
		v, _ := gd.get(res.props, "map_data")
		heights := float_list(v)
		if w < 2 || d < 2 || w > len(heights) / d {
			job.error = "a height map without its heights"
			return
		}
		mesh := model.Mesh {
			name      = "collision",
			positions = make([][3]f32, w * d),
			indices   = make([]u32, (w - 1) * (d - 1) * 6),
		}
		// Centred, a metre between samples.
		for z in 0 ..< d {
			for x in 0 ..< w {
				mesh.positions[z * w + x] = {f32(x) - f32(w - 1) * 0.5, heights[z * w + x], f32(z) - f32(d - 1) * 0.5}
			}
		}
		k := 0
		for z in 0 ..< d - 1 {
			for x in 0 ..< w - 1 {
				a, b := u32(z * w + x), u32(z * w + x + 1)
				c, e := u32((z + 1) * w + x), u32((z + 1) * w + x + 1)
				mesh.indices[k + 0], mesh.indices[k + 1], mesh.indices[k + 2] = a, c, b
				mesh.indices[k + 3], mesh.indices[k + 4], mesh.indices[k + 5] = b, c, e
				k += 6
			}
		}
		write_collision_mesh(im, job, mesh)
	case:
		job.error = fmt.aprintf("a %s cannot be a collision model", res.type, allocator = im.src.allocator)
	}
}

@(private = "file")
write_collision_mesh :: proc(im: ^Godot_Import, job: ^Godot_Job, mesh: model.Mesh) {
	if len(mesh.indices) < 3 {
		job.error = "a shape without triangles"
		return
	}
	m := gi.mesh_to_sbox(mesh)
	parts := make([]model.Mesh_Part, 1)
	parts[0] = {first = 0, count = len(m.indices), material = 0}
	m.parts = parts
	names := make_names()
	godot_material_name(im, &names, -1)
	meshes := []model.Mesh{m}
	dmx_asset, ok := write_job_dmx(im, job, "", single_bone(), meshes, names.names[:])
	if !ok {
		return
	}
	files := make([]string, 1)
	files[0] = dmx_asset
	write_job_vmdl(im, job, {physics_meshes = files, remaps = names.remaps[:]})
}

// Godot's 24 cell orientations (Basis rows), as GridMap indexes them.
@(private = "file")
ORTHO_BASES := [24][9]f32 {
	{1, 0, 0, 0, 1, 0, 0, 0, 1},
	{0, -1, 0, 1, 0, 0, 0, 0, 1},
	{-1, 0, 0, 0, -1, 0, 0, 0, 1},
	{0, 1, 0, -1, 0, 0, 0, 0, 1},
	{1, 0, 0, 0, 0, -1, 0, 1, 0},
	{0, 0, 1, 1, 0, 0, 0, 1, 0},
	{-1, 0, 0, 0, 0, 1, 0, 1, 0},
	{0, 0, -1, -1, 0, 0, 0, 1, 0},
	{1, 0, 0, 0, -1, 0, 0, 0, -1},
	{0, 1, 0, 1, 0, 0, 0, 0, -1},
	{-1, 0, 0, 0, 1, 0, 0, 0, -1},
	{0, -1, 0, -1, 0, 0, 0, 0, -1},
	{1, 0, 0, 0, 0, 1, 0, -1, 0},
	{0, 0, -1, 1, 0, 0, 0, -1, 0},
	{-1, 0, 0, 0, 0, -1, 0, -1, 0},
	{0, 0, 1, -1, 0, 0, 0, -1, 0},
	{0, 0, 1, 0, 1, 0, -1, 0, 0},
	{0, -1, 0, 0, 0, 1, -1, 0, 0},
	{0, 0, -1, 0, -1, 0, -1, 0, 0},
	{0, 1, 0, 0, 0, -1, -1, 0, 0},
	{0, 0, 1, 0, -1, 0, 1, 0, 0},
	{0, 1, 0, 0, 0, 1, 1, 0, 0},
	{0, 0, -1, 0, 1, 0, 1, 0, 0},
	{0, -1, 0, 0, 0, -1, 1, 0, 0},
}

// A GridMap's cells as one model: each item's mesh placed in every cell
// that holds it, one mesh per item surface; its triangles are its collision.
@(private = "file")
write_grid :: proc(im: ^Godot_Import, job: ^Godot_Job) {
	g := job.grid
	props := gi.res_resource(g.library).props
	Item :: struct {
		surfaces:  []gd.Surface,
		materials: []int,
		transform: matrix[4, 4]f32,
		ok:        bool,
	}
	items := make(map[int]Item, 16)
	meshes := make([dynamic]Growing)
	// Per item and surface, the mesh its cells go into.
	target := make(map[[2]int]int, 16)
	for cell in g.cells {
		item, seen := items[cell.item]
		if !seen {
			if v, has := gd.get(props, fmt.tprintf("item/%d/mesh", cell.item)); has {
				if mr, ok := gi.resolve(im.loader, g.library.file, v); ok {
					surfaces, error := gd.read_mesh(gi.res_resource(mr), mr.file.doc.major)
					if error == "" && len(surfaces) > 0 {
						item.surfaces = surfaces
						item.materials = make([]int, len(surfaces))
						for s, k in surfaces {
							item.materials[k] = lookup_value(im, mr.file, s.material)
						}
						t, _ := gd.transform_of(props, fmt.tprintf("item/%d/mesh_transform", cell.item))
						if _, has_t := gd.get(props, fmt.tprintf("item/%d/mesh_transform", cell.item)); !has_t {
							t = gd.TRANSFORM_IDENTITY
						}
						item.transform = gi.gd_matrix(t)
						item.ok = true
					}
				}
			}
			items[cell.item] = item
		}
		if !item.ok {
			continue
		}
		o := ORTHO_BASES[cell.orientation % 24]
		cell_m := matrix[4, 4]f32{
			o[0] * g.cell_scale, o[1] * g.cell_scale, o[2] * g.cell_scale, f32(cell.position.x) * g.cell_size.x + g.offset.x,
			o[3] * g.cell_scale, o[4] * g.cell_scale, o[5] * g.cell_scale, f32(cell.position.y) * g.cell_size.y + g.offset.y,
			o[6] * g.cell_scale, o[7] * g.cell_scale, o[8] * g.cell_scale, f32(cell.position.z) * g.cell_size.z + g.offset.z,
			0, 0, 0, 1,
		}
		m := cell_m * item.transform
		normal_m := linalg.transpose(linalg.inverse(m))
		for s, k in item.surfaces {
			key := [2]int{cell.item, k}
			ti, has := target[key]
			if !has {
				ti = len(meshes)
				target[key] = ti
				append(&meshes, Growing{})
			}
			append_surface(&meshes[ti], s, m, normal_m)
		}
	}
	if len(meshes) == 0 {
		job.error = "its cells draw nothing"
		return
	}
	out := make([]model.Mesh, len(meshes))
	for key, ti in target {
		g := &meshes[ti]
		parts := make([]model.Mesh_Part, 1)
		parts[0] = {first = 0, count = len(g.indices), material = items[key[0]].materials[key[1]]}
		out[ti] = {name = fmt.aprintf("item%d_%d", key[0], key[1]), positions = g.positions[:], normals = g.normals[:], uvs = g.uvs[:], indices = g.indices[:], parts = parts}
	}
	write_godot_model(im, job, {up_axis = .Y, unit_meters = 1}, out, nil, nil, collision = true)
}

// A mesh being filled with placed surfaces; its arrays are dynamic while it grows.
@(private = "file")
Growing :: struct {
	positions: [dynamic][3]f32,
	normals:   [dynamic][3]f32,
	uvs:       [dynamic][2]f32,
	indices:   [dynamic]u32,
}

@(private = "file")
append_surface :: proc(g: ^Growing, s: gd.Surface, m, normal_m: matrix[4, 4]f32) {
	base := u32(len(g.positions))
	for p, i in s.positions {
		append(&g.positions, (m * [4]f32{p.x, p.y, p.z, 1}).xyz)
		n := i < len(s.normals) ? s.normals[i] : [3]f32{0, 1, 0}
		append(&g.normals, linalg.normalize0((normal_m * [4]f32{n.x, n.y, n.z, 0}).xyz))
		append(&g.uvs, i < len(s.uvs) ? s.uvs[i] : [2]f32{})
	}
	// A mirrored placement turns the triangles inside out.
	flip := linalg.determinant(m) < 0
	for k := 0; k + 2 < len(s.indices); k += 3 {
		a, b, c := s.indices[k], s.indices[k + 1], s.indices[k + 2]
		if flip {
			b, c = c, b
		}
		append(&g.indices, base + a, base + b, base + c)
	}
}
