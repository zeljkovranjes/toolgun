// glTF 2.0, as .gltf JSON with its buffers or as one .glb: skeleton, meshes in
// the skeleton's rest pose, materials, textures and animations. glTF is Y-up
// and in metres.
package gltf

import "base:intrinsics"
import "core:encoding/base64"
import "core:encoding/json"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../draco"
import "../model"

// glTF stores no frame rate; animations are sampled at this one.
// The rate of an animation whose keys fit no usual one.
SAMPLE_FPS :: 60

// Gives the bytes of a buffer or image a .gltf names by a relative URI; the
// caller resolves it against the file's folder.
Loader :: struct {
	procedure: proc(data: rawptr, uri: string) -> (bytes: []byte, ok: bool),
	data:      rawptr,
}

// allow_static reads a file without bones (a prop): its meshes in model
// space, with no skeleton.
read :: proc(data: []byte, loader: Loader, allocator := context.allocator, allow_static := false) -> (scene: model.Scene, error: string) {
	context.allocator = allocator
	d: Document
	if error = load(&d, data, loader, allow_static); error != "" {
		return
	}
	scene.skeleton = d.skeleton
	read_meshes(&d, &scene)
	clips := make([]model.Clip_Info, len(d.animations))
	for a, i in d.animations {
		frames, fps, issue := dense_clock(&d, a)
		if issue != "" {
			frames, fps = 0, key_rate(&d, a)
			frames = int(math.round(animation_length(&d, a) * fps)) + 1
		}
		clips[i] = {name = string_of(a, "name"), frames = frames, fps = fps}
		if clips[i].name == "" {
			clips[i].name = "animation"
		}
	}
	scene.clips = clips
	return scene, ""
}

read_clip :: proc(data: []byte, loader: Loader, index: int, allocator := context.allocator) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	takes: ^Takes
	if takes, error = open_takes(data, loader, allocator); error != "" {
		return
	}
	return read_take(takes, index, allocator)
}

// A file parsed once for as many of its animations as are wanted.
Takes :: struct {
	document: Document,
}

// data has to stay as long as the takes do.
open_takes :: proc(data: []byte, loader: Loader, allocator := context.allocator) -> (takes: ^Takes, error: string) {
	context.allocator = allocator
	takes = new(Takes)
	if error = load(&takes.document, data, loader); error != "" {
		return nil, error
	}
	return
}

// read_clip of a file that is open.
read_take :: proc(takes: ^Takes, index: int, allocator := context.allocator) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	context.allocator = allocator
	d := &takes.document
	if index < 0 || index >= len(d.animations) {
		return {}, d.skeleton, "glTF: no such animation"
	}
	if frames, fps, issue := dense_clock(d, d.animations[index]); issue == "" {
		return sample(d, d.animations[index], frames, fps), d.skeleton, ""
	}
	return sample(d, d.animations[index], fps = key_rate(d, d.animations[index])), d.skeleton, ""
}

// The frame rate an animation's keys were made at: a pose between two keys is
// not one it was made with, so at another rate its fast moves are cut short.
@(private)
key_rate :: proc(d: ^Document, animation: json.Value) -> f32 {
	rates := [?]f32{24, 25, 30, 48, 50, 60, 90, 100, 120}
	for rate in rates {
		fits := true
		last := -1
		search: for sampler in array_of(animation, "samplers") {
			// Most channels share their times.
			index := int(number_of(sampler, "input", -1))
			if index == last {
				continue
			}
			last = index
			input, ok := accessor(d, index)
			if !ok {
				continue
			}
			for i in 0 ..< input.count {
				at := read_float(input, i, 0) * rate
				if abs(at - math.round(at)) > 0.02 {
					fits = false
					break search
				}
			}
		}
		if fits {
			return rate
		}
	}
	return SAMPLE_FPS
}

@(private)
Document :: struct {
	root:       json.Object,
	nodes:      json.Array,
	accessors:  json.Array,
	views:      json.Array,
	animations: json.Array,
	buffers:    [][]byte,
	parent:     []int,
	local:      []model.Transform,
	world:      []matrix[4, 4]f32,
	// Nodes that are bones, parents first, and each node's bone (-1).
	bones:      []int,
	bone_of:    []int,
	skeleton:   model.Skeleton,
	// Weapon files (read_weapon): animated nodes are bones beside skin
	// joints, and a static file makes every node a bone.
	weapon:     bool,
}

@(private)
load :: proc(d: ^Document, data: []byte, loader: Loader, allow_static := false) -> (error: string) {
	if error = load_document(d, data, loader); error != "" {
		return
	}
	done := make([]bool, len(d.nodes), context.temp_allocator)
	slice.fill(done, true)
	bind_rest(d, done)
	select_bones(d)
	if len(d.bones) == 0 {
		if allow_static {
			d.skeleton = {up_axis = .Y, unit_meters = 1}
			return ""
		}
		// Every node holds a mesh and none is a joint or animated: a static mesh.
		return "glTF: the file has no skeleton (an unrigged mesh: no skins, joints or animated nodes)"
	}
	return load_skeleton(d)
}

// The JSON, its buffers and every node's parent, local transform and world.
@(private)
load_document :: proc(d: ^Document, data: []byte, loader: Loader) -> (error: string) {
	text := string(data)
	binary: []byte
	if len(data) >= 20 && string(data[:4]) == "glTF" {
		// GLB: a header, a JSON chunk, then an optional binary chunk.
		json_length := int(intrinsics.unaligned_load((^u32)(&data[12])))
		if 20 + json_length > len(data) {
			return "GLB: the JSON chunk runs past the end of the file"
		}
		text = string(data[20:][:json_length])
		at := 20 + json_length
		if at + 8 <= len(data) {
			bin_length := int(intrinsics.unaligned_load((^u32)(&data[at])))
			if at + 8 + bin_length <= len(data) {
				binary = data[at + 8:][:bin_length]
			}
		}
	}
	value, err := json.parse_string(text, .JSON, true)
	if err != nil {
		return "glTF: the JSON does not parse"
	}
	root, is_object := value.(json.Object)
	if !is_object {
		return "glTF: the JSON is not an object"
	}
	d.root = root
	d.nodes = array_of(root, "nodes")
	d.accessors = array_of(root, "accessors")
	d.views = array_of(root, "bufferViews")
	d.animations = array_of(root, "animations")

	buffer_list := array_of(root, "buffers")
	d.buffers = make([][]byte, len(buffer_list))
	for b, i in buffer_list {
		uri := string_of(b, "uri")
		switch {
		case uri == "":
			d.buffers[i] = binary
		case strings.has_prefix(uri, "data:"):
			d.buffers[i] = data_uri(uri)
		case loader.procedure != nil:
			d.buffers[i], _ = loader.procedure(loader.data, uri)
		}
	}
	if error = decode_meshopt_views(d); error != "" {
		return
	}

	n := len(d.nodes)
	d.parent = make([]int, n)
	slice.fill(d.parent, -1)
	d.local = make([]model.Transform, n)
	for node, i in d.nodes {
		for c in array_of(node, "children") {
			child, integer := c.(json.Integer)
			k := int(child)
			if !integer || k < 0 || k >= n || d.parent[k] != -1 {
				return "glTF: a node has an invalid child or multiple parents"
			}
			d.parent[k] = i
		}
		d.local[i] = node_transform(node)
	}
	d.world = make([]matrix[4, 4]f32, n)
	states := make([]u8, n, context.temp_allocator)
	for i in 0 ..< n {
		if !world_of(d, i, states, 0) {
			return "glTF: the node hierarchy is cyclic or too deep"
		}
	}
	return ""
}

@(private)
load_skeleton :: proc(d: ^Document) -> (error: string) {
	joint := make([]bool, len(d.nodes), context.temp_allocator)
	skinned := false
	for skin in array_of(d.root, "skins") {
		for j in array_of(skin, "joints") {
			if k := int(number(j)); k >= 0 && k < len(joint) {
				joint[k], skinned = true, true
			}
		}
	}
	bones := make([]model.Bone, len(d.bones))
	for node, b in d.bones {
		parent := nearest_bone(d, d.parent[node])
		local := d.world[node]
		if parent >= 0 {
			local = linalg.inverse(d.world[d.bones[parent]]) * local
		}
		bones[b] = {
			name   = string_of(d.nodes[node], "name"),
			parent = parent,
			rest   = model.transform_from_matrix(local),
			holder = skinned && !d.weapon && !joint[node] && (parent < 0 || bones[parent].holder),
		}
		if bones[b].name == "" {
			bones[b].name = strings.concatenate({"node_", int_text(node)})
		}
	}
	d.skeleton = {
		bones       = bones,
		up_axis     = .Y,
		unit_meters = 1,
	}
	return ""
}

@(private)
world_of :: proc(d: ^Document, i: int, states: []u8, depth: int) -> bool {
	if states[i] == 2 {
		return true
	}
	if states[i] == 1 || depth > 256 {
		return false
	}
	states[i] = 1
	m := model.transform_to_matrix(d.local[i])
	if p := d.parent[i]; p >= 0 {
		if !world_of(d, p, states, depth + 1) {
			return false
		}
		m = d.world[p] * m
	}
	d.world[i] = m
	states[i] = 2
	return true
}

// Joints take the pose their skin was bound in as their rest, as the FBX
// reader takes the bind pose: a mesh then stands at rest as it was modelled,
// not bent by joints the file leaves posed (Blender writes the pose the
// armature was saved in). The bind pose is placed so the skin's top joint
// keeps its node rest; nodes under a joint follow it. done is reused.
@(private)
bind_rest :: proc(d: ^Document, done: []bool, active_skins: []bool = nil) {
	n := len(d.nodes)
	bound := make([]bool, n, context.temp_allocator)
	bind := make([]matrix[4, 4]f32, n, context.temp_allocator)
	any_bound := false
	for skin, i in array_of(d.root, "skins") {
		if active_skins != nil && !active_skins[i] {
			continue
		}
		joints := array_of(skin, "joints")
		binds, has_binds := accessor(d, int(number_of(skin, "inverseBindMatrices", -1)))
		if !has_binds || binds.components != 16 || binds.count < len(joints) {
			continue
		}
		inverse_bind := make([]matrix[4, 4]f32, len(joints), context.temp_allocator)
		top, top_depth := -1, max(int)
		for j, k in joints {
			for column in 0 ..< 4 {
				for row in 0 ..< 4 {
					inverse_bind[k][row, column] = read_float(binds, k, column * 4 + row)
				}
			}
			node := int(number(j))
			if node < 0 || node >= n {
				continue
			}
			depth := 0
			for p := d.parent[node]; p >= 0; p = d.parent[p] {
				depth += 1
			}
			if depth < top_depth && abs(linalg.determinant(inverse_bind[k])) > 1e-12 {
				top, top_depth = k, depth
			}
		}
		if top < 0 {
			continue
		}
		// Where the skin's mesh stands: the top joint's rest times its bind.
		mesh_world := d.world[int(number(joints[top]))] * inverse_bind[top]
		for j, k in joints {
			node := int(number(j))
			if node < 0 || node >= n || bound[node] || abs(linalg.determinant(inverse_bind[k])) <= 1e-12 {
				continue
			}
			bind[node], bound[node] = mesh_world * linalg.inverse(inverse_bind[k]), true
			any_bound = true
		}
	}
	if !any_bound {
		return
	}
	slice.fill(done, false)
	for i in 0 ..< n {
		bound_world_of(d, i, done, bound, bind)
	}
	if active_skins != nil {
		// The character importer needs only the active skins' world matrices.
		return
	}
	// Locals follow the worlds, so samples of bones a clip does not move
	// hold the bind pose too.
	for i in 0 ..< n {
		if bound[i] {
			local := d.world[i]
			if p := d.parent[i]; p >= 0 {
				local = linalg.inverse(d.world[p]) * local
			}
			d.local[i] = model.transform_from_matrix(local)
		}
	}
}

@(private)
bound_world_of :: proc(d: ^Document, i: int, done, bound: []bool, bind: []matrix[4, 4]f32) -> matrix[4, 4]f32 {
	if done[i] {
		return d.world[i]
	}
	m: matrix[4, 4]f32
	if bound[i] {
		m = bind[i]
	} else {
		m = model.transform_to_matrix(d.local[i])
		if p := d.parent[i]; p >= 0 {
			m = bound_world_of(d, p, done, bound, bind) * m
		}
	}
	d.world[i] = m
	done[i] = true
	return m
}

@(private)
node_transform :: proc(node: json.Value) -> model.Transform {
	if m := array_of(node, "matrix"); len(m) == 16 {
		mat: matrix[4, 4]f32
		for column in 0 ..< 4 {
			for row in 0 ..< 4 {
				mat[row, column] = f32(number(m[column * 4 + row]))
			}
		}
		return model.transform_from_matrix(mat)
	}
	t := model.TRANSFORM_IDENTITY
	if v := array_of(node, "translation"); len(v) == 3 {
		t.translation = {f32(number(v[0])), f32(number(v[1])), f32(number(v[2]))}
	}
	if v := array_of(node, "rotation"); len(v) == 4 {
		t.rotation = quaternion(w = f32(number(v[3])), x = f32(number(v[0])), y = f32(number(v[1])), z = f32(number(v[2])))
	}
	if v := array_of(node, "scale"); len(v) == 3 {
		t.scale = {f32(number(v[0])), f32(number(v[1])), f32(number(v[2]))}
	}
	return t
}

// Every skin's joints and their ancestors; without skins, the animated nodes
// and their ancestors; without either, every node without a mesh.
@(private)
select_bones :: proc(d: ^Document) {
	n := len(d.nodes)
	kept := make([]bool, n, context.temp_allocator)
	any_kept := false
	keep :: proc(d: ^Document, kept: []bool, node: int) {
		for k := node; k >= 0 && !kept[k]; k = d.parent[k] {
			kept[k] = true
		}
	}
	for skin in array_of(d.root, "skins") {
		for j in array_of(skin, "joints") {
			if k := int(number(j)); k >= 0 && k < n {
				keep(d, kept, k)
				any_kept = true
			}
		}
	}
	if !any_kept || d.weapon {
		for a in d.animations {
			for c in array_of(a, "channels") {
				target := object_of(c, "target")
				if k := int(number_of(target, "node", -1)); k >= 0 && k < n {
					keep(d, kept, k)
					any_kept = true
				}
			}
		}
	}
	if !any_kept {
		for node, i in d.nodes {
			if _, has_mesh := object_get(node, "mesh"); !has_mesh || d.weapon {
				kept[i] = true
			}
		}
	}
	children := make([][dynamic]int, n, context.temp_allocator)
	for p, i in d.parent {
		if p >= 0 {
			append(&children[p], i)
		}
	}
	bones := make([dynamic]int)
	visit :: proc(kept: []bool, children: [][dynamic]int, bones: ^[dynamic]int, node: int) {
		if kept[node] {
			append(bones, node)
		}
		for c in children[node] {
			visit(kept, children, bones, c)
		}
	}
	for p, i in d.parent {
		if p < 0 {
			visit(kept, children, &bones, i)
		}
	}
	d.bones = bones[:]
	d.bone_of = make([]int, n)
	slice.fill(d.bone_of, -1)
	for node, b in d.bones {
		d.bone_of[node] = b
	}
}

@(private)
nearest_bone :: proc(d: ^Document, node: int) -> int {
	for k := node; k >= 0; k = d.parent[k] {
		if d.bone_of[k] >= 0 {
			return d.bone_of[k]
		}
	}
	return -1
}

// ---- accessors ----------------------------------------------------------------

@(private)
Accessor :: struct {
	data:       []byte,
	count:      int,
	components: int,
	kind:       int,
	stride:     int,
	normalized: bool,
}

@(private)
accessor :: proc(d: ^Document, index: int) -> (a: Accessor, ok: bool) {
	if index < 0 || index >= len(d.accessors) {
		return
	}
	acc := d.accessors[index]
	a.count = int(number_of(acc, "count", 0))
	if a.count < 0 {return}
	a.kind = int(number_of(acc, "componentType", 5126))
	a.normalized = bool_of(acc, "normalized")
	switch string_of(acc, "type") {
	case "SCALAR":
		a.components = 1
	case "VEC2":
		a.components = 2
	case "VEC3":
		a.components = 3
	case "VEC4":
		a.components = 4
	case "MAT4":
		a.components = 16
	case:
		return
	}
	view_index := int(number_of(acc, "bufferView", -1))
	element := component_size(a.kind) * a.components
	sparse := object_of(acc, "sparse")
	if view_index < 0 || view_index >= len(d.views) {
		if sparse == nil {
			return
		}
		// Sparse only: zeros under the replaced elements.
		a.stride = element
		a.data = make([]byte, a.count * element)
		return apply_sparse(d, a, sparse)
	}
	data, valid := view_bytes(d, view_index, int(number_of(acc, "byteOffset", 0)))
	a.stride = int(number_of(d.views[view_index], "byteStride", 0))
	if a.stride == 0 {
		a.stride = element
	}
	// Bound the count before multiplying; large frame tables must fit in
	// their view even if count * stride would overflow.
	if !valid || a.stride < element || a.count > 0 && (len(data) < element || a.count - 1 > (len(data) - element) / a.stride) {
		return
	}
	needed := a.count > 0 ? (a.count - 1) * a.stride + element : 0
	a.data = data[:needed]
	if sparse != nil {
		dense := make([]byte, a.count * element)
		for i in 0 ..< a.count {
			copy(dense[i * element:][:element], a.data[i * a.stride:][:element])
		}
		a.data, a.stride = dense, element
		return apply_sparse(d, a, sparse)
	}
	return a, true
}

// Writes a sparse accessor's replaced elements into its dense copy.
@(private)
apply_sparse :: proc(d: ^Document, a: Accessor, sparse: json.Value) -> (out: Accessor, ok: bool) {
	count := int(number_of(sparse, "count", 0))
	indices, values := object_of(sparse, "indices"), object_of(sparse, "values")
	index_bytes, index_ok := view_bytes(d, int(number_of(indices, "bufferView", -1)), int(number_of(indices, "byteOffset", 0)))
	value_bytes, value_ok := view_bytes(d, int(number_of(values, "bufferView", -1)), int(number_of(values, "byteOffset", 0)))
	element := a.stride
	index_size := component_size(int(number_of(indices, "componentType", 5125)))
	if !index_ok || !value_ok || count * index_size > len(index_bytes) || count * element > len(value_bytes) {
		return
	}
	for k in 0 ..< count {
		at := &index_bytes[k * index_size]
		i: int
		switch index_size {
		case 1:
			i = int(at^)
		case 2:
			i = int(intrinsics.unaligned_load((^u16)(at)))
		case:
			i = int(intrinsics.unaligned_load((^u32)(at)))
		}
		if i >= 0 && i < a.count {
			copy(a.data[i * element:][:element], value_bytes[k * element:][:element])
		}
	}
	return a, true
}

// The bytes of a buffer view from an offset on.
@(private)
view_bytes :: proc(d: ^Document, view_index, offset: int) -> (bytes: []byte, ok: bool) {
	if view_index < 0 || view_index >= len(d.views) {
		return
	}
	view := d.views[view_index]
	buffer := int(number_of(view, "buffer", 0))
	start := int(number_of(view, "byteOffset", 0))
	length := int(number_of(view, "byteLength", 0))
	if buffer < 0 || buffer >= len(d.buffers) || start < 0 || offset < 0 || offset > length || length > len(d.buffers[buffer]) - start {
		return
	}
	return d.buffers[buffer][start:][:length][offset:], true
}

@(private)
component_size :: proc(kind: int) -> int {
	switch kind {
	case 5120, 5121:
		return 1
	case 5122, 5123:
		return 2
	}
	return 4
}

// Component c of element i as a float, normalized integers scaled to 0..1.
@(private)
read_float :: #force_inline proc(a: Accessor, i, c: int) -> f32 {
	at := &a.data[i * a.stride + c * component_size(a.kind)]
	switch a.kind {
	case 5126:
		return intrinsics.unaligned_load((^f32)(at))
	case 5121:
		v := f32(at^)
		return a.normalized ? v / 255 : v
	case 5123:
		v := f32(intrinsics.unaligned_load((^u16)(at)))
		return a.normalized ? v / 65535 : v
	case 5120:
		v := f32((^i8)(at)^)
		return a.normalized ? max(v / 127, -1) : v
	case 5122:
		v := f32(intrinsics.unaligned_load((^i16)(at)))
		return a.normalized ? max(v / 32767, -1) : v
	case 5125:
		return f32(intrinsics.unaligned_load((^u32)(at)))
	}
	return 0
}

@(private)
read_uint :: #force_inline proc(a: Accessor, i, c: int) -> u32 {
	at := &a.data[i * a.stride + c * component_size(a.kind)]
	switch a.kind {
	case 5121:
		return u32(at^)
	case 5123:
		return u32(intrinsics.unaligned_load((^u16)(at)))
	case 5125:
		return intrinsics.unaligned_load((^u32)(at))
	}
	return u32(read_float(a, i, c))
}

// ---- meshes -------------------------------------------------------------------

@(private)
read_meshes :: proc(d: ^Document, scene: ^model.Scene) {
	mesh_list := array_of(d.root, "meshes")
	skins := array_of(d.root, "skins")
	meshes := make([dynamic]model.Mesh)
	expressions := expression_source(d)
	for node, i in d.nodes {
		mesh_index := int(number_of(node, "mesh", -1))
		if mesh_index < 0 || mesh_index >= len(mesh_list) {
			continue
		}
		skin_index := int(number_of(node, "skin", -1))
		skin: json.Value
		if skin_index >= 0 && skin_index < len(skins) {
			skin = skins[skin_index]
		}
		if mesh, ok := read_mesh(d, mesh_list[mesh_index], i, skin); ok {
			if mesh.name == "" {
				mesh.name = string_of(node, "name")
			}
			add_expression_mesh(&expressions, i, mesh_index, len(meshes), len(mesh.morphs))
			append(&meshes, mesh)
		}
	}
	scene.meshes = meshes[:]
	scene.expressions = read_expressions(expressions)

	materials := array_of(d.root, "materials")
	textures := array_of(d.root, "textures")
	scene.materials = make([]model.Material, len(materials))
	for m, i in materials {
		pbr := object_of(m, "pbrMetallicRoughness")
		color := [4]f32{1, 1, 1, 1}
		if factor := array_of(pbr, "baseColorFactor"); len(factor) == 4 {
			color = {f32(number(factor[0])), f32(number(factor[1])), f32(number(factor[2])), f32(number(factor[3]))}
		}
		texture := -1
		if t := int(number_of(object_of(pbr, "baseColorTexture"), "index", -1)); t >= 0 && t < len(textures) {
			// A WebP-only texture names its image in EXT_texture_webp.
			texture = int(number_of(textures[t], "source", number_of(object_of(object_of(textures[t], "extensions"), "EXT_texture_webp"), "source", -1)))
		}
		alpha := model.Alpha_Mode.Opaque
		switch string_of(m, "alphaMode") {
		case "MASK":
			alpha = .Mask
		case "BLEND":
			alpha = .Blend
		}
		scene.materials[i] = {
			name         = string_of(m, "name"),
			base_color   = color,
			texture      = texture,
			alpha        = alpha,
			alpha_cutoff = f32(number_of(m, "alphaCutoff", 0.5)),
			double_sided = bool_of(m, "doubleSided"),
			id           = i + 1,
		}
		if pbr != nil && object_of(pbr, "metallicRoughnessTexture") == nil {
			scene.materials[i].metal_rough = [2]f32{f32(number_of(pbr, "metallicFactor", 1)), f32(number_of(pbr, "roughnessFactor", 1))}
		}
	}
	images := array_of(d.root, "images")
	scene.textures = make([]model.Texture_Source, len(images))
	for image, i in images {
		uri := string_of(image, "uri")
		if strings.has_prefix(uri, "data:") {
			scene.textures[i].data = data_uri(uri)
		} else if uri != "" {
			scene.textures[i].path = uri
		} else if view := int(number_of(image, "bufferView", -1)); view >= 0 && view < len(d.views) {
			v := d.views[view]
			buffer := int(number_of(v, "buffer", 0))
			start := int(number_of(v, "byteOffset", 0))
			length := int(number_of(v, "byteLength", 0))
			if buffer < len(d.buffers) && start + length <= len(d.buffers[buffer]) {
				scene.textures[i].data = d.buffers[buffer][start:][:length]
			}
		}
	}
}

// A glTF mesh can be instanced by several nodes. The scene reader keeps one
// mesh per node, while the rigger makes a separate mesh of every primitive.
@(private)
Expression_Mesh :: struct {
	index, morph_count: int,
}

@(private)
Expression_Source :: struct {
	vrm1:   json.Value,
	vrm0:   json.Array,
	meshes: [][dynamic]Expression_Mesh,
}

@(private)
expression_source :: proc(d: ^Document) -> (source: Expression_Source) {
	extensions := object_of(d.root, "extensions")
	source.vrm1 = object_of(object_of(extensions, "VRMC_vrm"), "expressions")
	if source.vrm1 != nil {
		source.meshes = make([][dynamic]Expression_Mesh, len(d.nodes), context.temp_allocator)
	} else {
		source.vrm0 = array_of(object_of(object_of(extensions, "VRM"), "blendShapeMaster"), "blendShapeGroups")
		if len(source.vrm0) > 0 {
			source.meshes = make([][dynamic]Expression_Mesh, len(array_of(d.root, "meshes")), context.temp_allocator)
		}
	}
	return
}

@(private)
add_expression_mesh :: proc(source: ^Expression_Source, node, mesh, index, morph_count: int) {
	if len(source.meshes) == 0 || morph_count == 0 {
		return
	}
	id := source.vrm1 != nil ? node : mesh
	if cap(source.meshes[id]) == 0 {
		source.meshes[id] = make([dynamic]Expression_Mesh, context.temp_allocator)
	}
	append(&source.meshes[id], Expression_Mesh{index, morph_count})
}

// VRM's face poses: VRM 1's expressions (VRMC_vrm, preset then custom, weights
// 0..1, binds by node) or VRM 0's blend shape groups (weights 0..100, binds by
// mesh), each a sum of morph targets. A preset keeps its preset's name (aa,
// blink, happy; VRM 0's a, blink, joy).
@(private)
read_expressions :: proc(source: Expression_Source) -> []model.Expression {
	if len(source.meshes) == 0 {
		return nil
	}
	list := make([dynamic]model.Expression)
	bind_to :: proc(binds: ^[dynamic]model.Expression_Bind, meshes: [][dynamic]Expression_Mesh, id, morph: int, weight: f32) {
		if id < 0 || id >= len(meshes) || morph < 0 || weight == 0 {
			return
		}
		for mesh in meshes[id] {
			if morph < mesh.morph_count {
				append(binds, model.Expression_Bind{mesh.index, morph, weight})
			}
		}
	}
	if vrm1 := source.vrm1; vrm1 != nil {
		for group in ([2]string{"preset", "custom"}) {
			set, _ := object_of(vrm1, group).(json.Object)
			keys := make([dynamic]string, 0, len(set), context.temp_allocator)
			for key in set {
				append(&keys, key)
			}
			slice.sort(keys[:])
			for key in keys {
				binds := make([dynamic]model.Expression_Bind)
				for b in array_of(set[key], "morphTargetBinds") {
					node := int(number_of(b, "node", -1))
					bind_to(&binds, source.meshes, node, int(number_of(b, "index", -1)), f32(number_of(b, "weight", 1)))
				}
				if len(binds) > 0 {
					append(&list, model.Expression{name = strings.clone(key), binds = binds[:]})
				}
			}
		}
		return list[:]
	}
	for g in source.vrm0 {
		name := string_of(g, "presetName")
		if name == "" || name == "unknown" {
			name = string_of(g, "name")
		}
		binds := make([dynamic]model.Expression_Bind)
		for b in array_of(g, "binds") {
			gltf_mesh := int(number_of(b, "mesh", -1))
			bind_to(&binds, source.meshes, gltf_mesh, int(number_of(b, "index", -1)), f32(number_of(b, "weight", 100)) / 100)
		}
		if len(binds) > 0 {
			append(&list, model.Expression{name = name, binds = binds[:]})
		}
	}
	return list[:]
}

// Blender, three.js and VRM exporters share the mesh.extras.targetNames convention.
@(private)
morph_name :: proc(names: json.Array, index: int) -> string {
	if index < len(names) {
		if name := string(names[index].(json.String) or_else ""); name != "" {
			return name
		}
	}
	return strings.concatenate({"morph_", int_text(index)})
}

@(private)
read_mesh :: proc(d: ^Document, mesh: json.Value, node: int, skin: json.Value) -> (result: model.Mesh, ok: bool) {
	result.name = string_of(mesh, "name")
	// Each joint's matrix from the bind pose to the rest: rest world * inverse bind.
	joint_bone: []int
	to_rest: []matrix[4, 4]f32
	if skin != nil {
		joints := array_of(skin, "joints")
		joint_bone = make([]int, len(joints), context.temp_allocator)
		to_rest = make([]matrix[4, 4]f32, len(joints), context.temp_allocator)
		inverse_binds, has_binds := accessor(d, int(number_of(skin, "inverseBindMatrices", -1)))
		for j, k in joints {
			joint := int(number(j))
			joint_bone[k] = joint >= 0 && joint < len(d.bone_of) ? d.bone_of[joint] : -1
			inverse_bind: matrix[4, 4]f32 = 1
			if has_binds && k < inverse_binds.count {
				for column in 0 ..< 4 {
					for row in 0 ..< 4 {
						inverse_bind[row, column] = read_float(inverse_binds, k, column * 4 + row)
					}
				}
			}
			to_rest[k] = joint >= 0 && joint < len(d.world) ? d.world[joint] * inverse_bind : 1
		}
	}
	rigid_bone := nearest_bone(d, node)
	node_world := d.world[node]

	positions := make([dynamic][3]f32)
	// Each vertex carried by its strongest joint alone; kept only when that
	// differs from the blend somewhere.
	bind_positions := make([dynamic][3]f32)
	bind_differs := false
	normals := make([dynamic][3]f32)
	uvs := make([dynamic][2]f32)
	joint_list := make([dynamic][4]u16)
	weight_list := make([dynamic][4]f32)
	indices := make([dynamic]u32)
	parts := make([dynamic]model.Mesh_Part)
	all_normals, all_uvs := true, true
	unweighted := false
	linears := make([dynamic]matrix[3, 3]f32, context.temp_allocator)
	morph_lists := make([dynamic][dynamic][3]f32, context.temp_allocator)
	for primitive in array_of(mesh, "primitives") {
		// Triangles only: points and lines draw nothing in a preview.
		if mode := int(number_of(primitive, "mode", 4)); mode != 4 {
			continue
		}
		prim := primitive_data(d, primitive)
		position, has_position := prim.position, prim.has_position
		if !has_position {
			continue
		}
		normal, has_normal := prim.normal, prim.has_normal
		uv, has_uv := prim.uv, prim.has_uv
		joints, has_joints := prim.joints, prim.has_joints
		weights, has_weights := prim.weights, prim.has_weights
		skinned := skin != nil && has_joints && has_weights
		all_normals &&= has_normal
		all_uvs &&= has_uv
		base := u32(len(positions))
		for i in 0 ..< position.count {
			p := [4]f32{read_float(position, i, 0), read_float(position, i, 1), read_float(position, i, 2), 1}
			n: [4]f32
			if has_normal && i < normal.count {
				n = {read_float(normal, i, 0), read_float(normal, i, 1), read_float(normal, i, 2), 0}
			}
			world, world_normal: [3]f32
			influence_joints: [4]u16
			influence_weights: [4]f32
			// What carries a morph target's delta, as the position is carried.
			linear: matrix[3, 3]f32
			if skinned && i < joints.count && i < weights.count {
				total, strongest := f32(0), -1
				for k in 0 ..< 4 {
					w := read_float(weights, i, k)
					j := int(read_uint(joints, i, k))
					if w <= 0 || j >= len(to_rest) {
						continue
					}
					world += w * (to_rest[j] * p).xyz
					world_normal += w * (to_rest[j] * n).xyz
					linear += w * upper3(to_rest[j])
					if strongest < 0 || w > influence_weights[strongest] {
						strongest = k
					}
					total += w
					influence_joints[k] = u16(max(joint_bone[j], 0))
					influence_weights[k] = w
				}
				if total > 0 {
					world /= total
					linear = (1 / total) * linear
					influence_weights /= total
				} else if len(to_rest) > 0 {
					// No weight: placed with the skin (whose joints rest as
					// bound, so any joint's matrix will do); it takes a
					// neighbour's weights once the triangles are read.
					world = (to_rest[0] * p).xyz
					world_normal = (to_rest[0] * n).xyz
					linear = upper3(to_rest[0])
					unweighted = true
				}
				rigid := world
				if strongest >= 0 {
					rigid = (to_rest[int(read_uint(joints, i, strongest))] * p).xyz
				}
				bind_differs ||= linalg.length2(rigid - world) > 1e-10 * max(linalg.length2(world), 1)
				append(&bind_positions, rigid)
			} else {
				world = (node_world * p).xyz
				world_normal = (node_world * n).xyz
				linear = upper3(node_world)
				if rigid_bone >= 0 {
					influence_joints = {u16(rigid_bone), 0, 0, 0}
					influence_weights = {1, 0, 0, 0}
				}
				append(&bind_positions, world)
			}
			append(&positions, world)
			append(&normals, linalg.normalize0(world_normal))
			append(&uvs, has_uv && i < uv.count ? [2]f32{read_float(uv, i, 0), read_float(uv, i, 1)} : [2]f32{})
			append(&joint_list, influence_joints)
			append(&weight_list, influence_weights)
			append(&linears, linear)
		}
		// Morph targets: a delta per vertex, POSITION only; a primitive
		// without the target moves nothing.
		targets := array_of(primitive, "targets")
		for len(morph_lists) < len(targets) {
			list := make([dynamic][3]f32, int(base), len(positions))
			append(&morph_lists, list)
		}
		for &list, t in morph_lists {
			delta: Accessor
			has_delta := false
			if t < len(targets) {
				delta, has_delta = accessor(d, int(number_of(targets[t], "POSITION", -1)))
			}
			for i in 0 ..< position.count {
				v: [3]f32
				if has_delta && i < delta.count {
					v = linears[int(base) + i] * [3]f32{read_float(delta, i, 0), read_float(delta, i, 1), read_float(delta, i, 2)}
				}
				append(&list, v)
			}
		}
		first := len(indices)
		if index, has_index := prim.index, prim.has_index; has_index {
			for i in 0 ..< index.count {
				append(&indices, base + read_uint(index, i, 0))
			}
		} else {
			for i in 0 ..< position.count {
				append(&indices, base + u32(i))
			}
		}
		append(&parts, model.Mesh_Part{first = first, count = len(indices) - first, material = int(number_of(primitive, "material", -1))})
	}
	if len(positions) == 0 {
		return {}, false
	}
	if unweighted {
		donors := make([]int, len(weight_list), context.temp_allocator)
		for weights, i in weight_list {
			donors[i] = weights == {} ? -1 : i
		}
		model.skin_donors(donors, indices[:])
		for from, i in donors {
			if from >= 0 && from != i {
				joint_list[i], weight_list[i] = joint_list[from], weight_list[from]
			}
		}
	}
	has_bones := skin != nil || rigid_bone >= 0
	result.positions = positions[:]
	result.normals = all_normals ? normals[:] : nil
	result.uvs = all_uvs ? uvs[:] : nil
	result.joints = has_bones ? joint_list[:] : nil
	result.weights = has_bones ? weight_list[:] : nil
	result.indices = indices[:]
	result.parts = parts[:]
	result.bind_positions = bind_differs ? bind_positions[:] : nil
	if len(morph_lists) > 0 {
		names := array_of(object_of(mesh, "extras"), "targetNames")
		result.morphs = make([]model.Morph, len(morph_lists))
		for list, t in morph_lists {
			result.morphs[t] = {name = morph_name(names, t), deltas = list[:]}
		}
	}
	return result, true
}

// A primitive's vertex streams: its accessors, or its Draco-compressed
// (KHR_draco_mesh_compression) data decoded into float streams.
@(private)
Primitive :: struct {
	position, normal, uv, joints, weights, index:                         Accessor,
	extra_uvs:                                                            []Accessor,
	has_position, has_normal, has_uv, has_joints, has_weights, has_index: bool,
}

@(private)
primitive_data :: proc(d: ^Document, primitive: json.Value) -> (p: Primitive) {
	attributes := object_of(primitive, "attributes")
	if compressed := object_of(object_of(primitive, "extensions"), "KHR_draco_mesh_compression"); compressed != nil {
		return draco_primitive(d, compressed, attributes)
	}
	p.position, p.has_position = accessor(d, int(number_of(attributes, "POSITION", -1)))
	p.normal, p.has_normal = accessor(d, int(number_of(attributes, "NORMAL", -1)))
	p.uv, p.has_uv = accessor(d, int(number_of(attributes, "TEXCOORD_0", -1)))
	p.joints, p.has_joints = accessor(d, int(number_of(attributes, "JOINTS_0", -1)))
	p.weights, p.has_weights = accessor(d, int(number_of(attributes, "WEIGHTS_0", -1)))
	p.index, p.has_index = accessor(d, int(number_of(primitive, "indices", -1)))
	return
}

// A Draco primitive is skipped when its stream does not decode.
@(private)
draco_primitive :: proc(d: ^Document, compressed, attributes: json.Value) -> (p: Primitive) {
	view_index := int(number_of(compressed, "bufferView", -1))
	if view_index < 0 || view_index >= len(d.views) {
		return
	}
	view := d.views[view_index]
	buffer := int(number_of(view, "buffer", 0))
	start := int(number_of(view, "byteOffset", 0))
	length := int(number_of(view, "byteLength", 0))
	if buffer >= len(d.buffers) || start + length > len(d.buffers[buffer]) {
		return
	}
	mesh, error := draco.decode(d.buffers[buffer][start:][:length], context.temp_allocator)
	if error != "" {
		return
	}
	stream :: proc(d: ^Document, mesh: draco.Mesh, compressed, attributes: json.Value, name: string) -> (a: Accessor, ok: bool) {
		id := number_of(object_of(compressed, "attributes"), name, -1)
		if id < 0 {
			return
		}
		for &attribute in mesh.attributes {
			if f64(attribute.unique_id) != id {
				continue
			}
			// Normalized integers (weights, colours) as the accessor reads them.
			acc_index := int(number_of(attributes, name, -1))
			if acc_index >= 0 && acc_index < len(d.accessors) && bool_of(d.accessors[acc_index], "normalized") && attribute.data_type != .Float32 {
				scale: f32
				switch int(number_of(d.accessors[acc_index], "componentType", 5126)) {
				case 5121:
					scale = 1.0 / 255
				case 5123:
					scale = 1.0 / 65535
				case 5120:
					scale = 1.0 / 127
				case 5122:
					scale = 1.0 / 32767
				}
				if scale != 0 {
					for &v in attribute.values {
						v *= scale
					}
				}
			}
			return {
				data = slice.to_bytes(attribute.values),
				count = mesh.points,
				components = attribute.components,
				kind = 5126,
				stride = 4 * attribute.components,
			}, true
		}
		return
	}
	p.position, p.has_position = stream(d, mesh, compressed, attributes, "POSITION")
	p.normal, p.has_normal = stream(d, mesh, compressed, attributes, "NORMAL")
	p.uv, p.has_uv = stream(d, mesh, compressed, attributes, "TEXCOORD_0")
	extra := make([dynamic]Accessor, context.temp_allocator)
	for set := 1; ; set += 1 {
		name := strings.concatenate({"TEXCOORD_", int_text(set)}, context.temp_allocator)
		if _, has := object_get(attributes, name); !has {
			break
		}
		a, ok := stream(d, mesh, compressed, attributes, name)
		if !ok {
			a, _ = accessor(d, int(number_of(attributes, name, -1)))
		}
		append(&extra, a)
	}
	p.extra_uvs = extra[:]
	p.joints, p.has_joints = stream(d, mesh, compressed, attributes, "JOINTS_0")
	p.weights, p.has_weights = stream(d, mesh, compressed, attributes, "WEIGHTS_0")
	p.index = {
		data       = slice.to_bytes(mesh.indices),
		count      = len(mesh.indices),
		components = 1,
		kind       = 5125,
		stride     = 4,
	}
	p.has_index = true
	return
}

// ---- animations ---------------------------------------------------------------

@(private)
animation_length :: proc(d: ^Document, animation: json.Value) -> f32 {
	length: f32
	for sampler in array_of(animation, "samplers") {
		acc := d.accessors
		input := int(number_of(sampler, "input", -1))
		if input >= 0 && input < len(acc) {
			if m := array_of(acc[input], "max"); len(m) > 0 {
				length = max(length, f32(number(m[0])))
				continue
			}
		}
		if times, ok := accessor(d, input); ok && times.count > 0 {
			length = max(length, read_float(times, times.count - 1, 0))
		}
	}
	return length
}

// ActionMeshV2 writes one dense clock for every joint. Unlike playback,
// exporting must retain every original key, including at fractional rates.
read_dense_clip :: proc(data: []byte) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	d: Document
	if error = load(&d, data, {}); error != "" {
		return
	}
	clip, error = dense_clip(&d)
	if error != "" {return}
	return clip, d.skeleton, ""
}

@(private)
dense_clip :: proc(d: ^Document) -> (model.Clip, string) {
	if len(d.animations) != 1 {
		return {}, "Expected a single ActionMeshV2 deformation clip."
	}
	a := d.animations[0]
	frames, fps, issue := dense_clock(d, a, true)
	if issue != "" {
		return {}, issue
	}
	return sample(d, a, frames, fps), ""
}

@(private)
dense_clock :: proc(d: ^Document, a: json.Value, exporting := false) -> (int, f32, string) {
	if !exporting && !model.deformation_cloud(d.skeleton) {
		return 0, 0, "Not a deformation rig."
	}
	samplers := array_of(a, "samplers")
	channels := array_of(a, "channels")
	if len(samplers) == 0 || len(channels) == 0 {
		return {}, {}, "The GLB has no animation channels."
	}
	// Unreferenced samplers (for instance a gallery camera) are not part
	// of the deformation clock.
	first := int(number_of(channels[0], "sampler", -1))
	if first < 0 || first >= len(samplers) {return 0, 0, "Invalid deformation sampler."}
	clock := int(number_of(samplers[first], "input", -1))
	frames, fps, issue := deformation_timeline(d, clock, len(d.bones))
	if issue != "" {
		return 0, 0, issue
	}
	for channel in channels {
		target := object_of(channel, "target")
		bone := int(number_of(target, "node", -1))
		index := int(number_of(channel, "sampler", -1))
		if bone < 0 || bone >= len(d.bone_of) || d.bone_of[bone] < 0 || index < 0 || index >= len(samplers) {
			return {}, {}, "Expected animation channels targeting skin joints."
		}
		s := samplers[index]
		values, valid := accessor(d, int(number_of(s, "output", -1)))
		path := string_of(target, "path")
		if !valid || int(number_of(s, "input", -1)) != clock || values.count != frames || !dense_interpolation(s) ||
		   path != "translation" && path != "rotation" && path != "scale" || values.components != (path == "rotation" ? 4 : 3) {
			return {}, {}, "Expected one joint transform per frame on the shared ActionMeshV2 timeline."
		}
	}
	return frames, fps, ""
}

@(private)
dense_interpolation :: proc(sampler: json.Value) -> bool {
	mode := string_of(sampler, "interpolation")
	return mode == "" || mode == "LINEAR" || mode == "STEP"
}

@(private)
deformation_timeline :: proc(d: ^Document, clock, tracks: int) -> (int, f32, string) {
	times, ok := accessor(d, clock)
	if !ok || times.components != 1 || times.kind != 5126 || times.count < 2 || tracks < 1 || times.count > 16000000 / tracks {
		return {}, {}, "Invalid or oversized deformation timeline."
	}
	duration := read_float(times, times.count - 1, 0)
	fps := f32(times.count - 1) / duration
	if !(fps > 0 && fps <= 32767) {
		return {}, {}, "Invalid deformation frame rate."
	}
	for f in 0 ..< times.count {
		if !(math.abs(read_float(times, f, 0) * fps - f32(f)) <= max(.001, f32(f)*.000001)) {
			return {}, {}, "Expected evenly spaced deformation frames starting at zero."
		}
	}
	return times.count, fps, ""
}

@(private)
sample :: proc(d: ^Document, animation: json.Value, dense_frames := 0, fps: f32) -> model.Clip {
	frames := dense_frames
	if frames == 0 {
		frames = int(math.round(animation_length(d, animation) * fps)) + 1
	}
	n := len(d.bones)
	clip := model.Clip {
		name         = string_of(animation, "name"),
		fps          = fps,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}
	// The nodes' own channels first, starting from their rest TRS.
	for f in 0 ..< frames {
		for node, b in d.bones {
			rest := d.local[node]
			clip.translations[f * n + b] = rest.translation
			clip.rotations[f * n + b] = rest.rotation
			clip.scales[f * n + b] = rest.scale
		}
	}
	samplers := array_of(animation, "samplers")
	for channel in array_of(animation, "channels") {
		target := object_of(channel, "target")
		node := int(number_of(target, "node", -1))
		if node < 0 || node >= len(d.bone_of) || d.bone_of[node] < 0 {
			continue
		}
		bone := d.bone_of[node]
		s := int(number_of(channel, "sampler", -1))
		if s < 0 || s >= len(samplers) {
			continue
		}
		sampler := samplers[s]
		input, has_input := accessor(d, int(number_of(sampler, "input", -1)))
		output, has_output := accessor(d, int(number_of(sampler, "output", -1)))
		if !has_input || !has_output || input.count == 0 {
			continue
		}
		interpolation := string_of(sampler, "interpolation")
		cubic := interpolation == "CUBICSPLINE"
		step := interpolation == "STEP"
		path := string_of(target, "path")
		for f in 0 ..< frames {
			lo, hi, k := f, f, f32(0)
			if dense_frames == 0 {
				lo, hi, k = keys_around(input, f32(f) / fps)
			}
			if step {
				hi, k = lo, 0
			}
			at := f * n + bone
			switch path {
			case "translation":
				clip.translations[at] = math.lerp(vector3(output, lo, cubic), vector3(output, hi, cubic), k)
			case "scale":
				clip.scales[at] = math.lerp(vector3(output, lo, cubic), vector3(output, hi, cubic), k)
			case "rotation":
				a, b := quat(output, lo, cubic), quat(output, hi, cubic)
				if a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w < 0 {
					b = -b
				}
				clip.rotations[at] = linalg.normalize(a + (b - a) * quaternion128(k))
			}
		}
	}
	clip.morphs = sample_morphs(d, animation, frames, dense_frames > 0, fps)
	// A bone whose parent node is not a bone also carries the rest offset of the
	// nodes between it and the bone above.
	for node, b in d.bones {
		parent := d.parent[node]
		if parent < 0 || d.bone_of[parent] >= 0 {
			continue
		}
		m := d.world[parent]
		if above := nearest_bone(d, parent); above >= 0 {
			m = linalg.inverse(d.world[d.bones[above]]) * m
		}
		offset := model.transform_from_matrix(m)
		for f in 0 ..< frames {
			at := f * n + b
			local := model.transform_mul(offset, model.Transform{clip.translations[at], clip.rotations[at], clip.scales[at]})
			clip.translations[at], clip.rotations[at], clip.scales[at] = local.translation, local.rotation, local.scale
		}
	}
	return clip
}

// The morph weights an animation moves, by the scene's meshes (read_meshes).
@(private)
sample_morphs :: proc(d: ^Document, animation: json.Value, frames: int, dense: bool, fps: f32) -> []model.Morph_Track {
	tracks: [dynamic]model.Morph_Track
	mesh_list := array_of(d.root, "meshes")
	samplers := array_of(animation, "samplers")
	for channel in array_of(animation, "channels") {
		target := object_of(channel, "target")
		if string_of(target, "path") != "weights" {
			continue
		}
		node := int(number_of(target, "node", -1))
		mesh := -1
		morphs := 0
		for other, i in d.nodes {
			index := int(number_of(other, "mesh", -1))
			if index < 0 || index >= len(mesh_list) || !mesh_drawn(d, mesh_list[index]) {
				continue
			}
			mesh += 1
			if i == node {
				for primitive in array_of(mesh_list[index], "primitives") {
					morphs = max(morphs, len(array_of(primitive, "targets")))
				}
				break
			}
		}
		s := int(number_of(channel, "sampler", -1))
		if morphs == 0 || s < 0 || s >= len(samplers) {
			continue
		}
		input, has_input := accessor(d, int(number_of(samplers[s], "input", -1)))
		output, has_output := accessor(d, int(number_of(samplers[s], "output", -1)))
		interpolation := string_of(samplers[s], "interpolation")
		// A cubic key is an in-tangent, a value and an out-tangent per morph.
		width, first := morphs, 0
		if interpolation == "CUBICSPLINE" {
			width, first = morphs * 3, morphs
		}
		if !has_input || !has_output || input.count == 0 || output.count < input.count * width {
			continue
		}
		for morph in 0 ..< morphs {
			weights := make([]f32, frames)
			for &w, f in weights {
				lo, hi, k := min(f, input.count - 1), min(f, input.count - 1), f32(0)
				if !dense {
					lo, hi, k = keys_around(input, f32(f) / fps)
				}
				if interpolation == "STEP" {
					hi, k = lo, 0
				}
				w = math.lerp(read_float(output, lo * width + first + morph, 0), read_float(output, hi * width + first + morph, 0), k)
			}
			append(&tracks, model.Morph_Track{mesh, morph, weights})
		}
	}
	return tracks[:]
}

// Whether read_meshes makes a mesh of it: something in it is triangles.
@(private)
mesh_drawn :: proc(d: ^Document, mesh: json.Value) -> bool {
	for primitive in array_of(mesh, "primitives") {
		if int(number_of(primitive, "mode", 4)) == 4 && primitive_data(d, primitive).has_position {
			return true
		}
	}
	return false
}

@(private)
keys_around :: proc(times: Accessor, time: f32) -> (lo, hi: int, k: f32) {
	n := times.count
	if time <= read_float(times, 0, 0) {
		return 0, 0, 0
	}
	if time >= read_float(times, n - 1, 0) {
		return n - 1, n - 1, 0
	}
	lo, hi = 0, n - 1
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if read_float(times, mid, 0) <= time {
			lo = mid
		} else {
			hi = mid
		}
	}
	a, b := read_float(times, lo, 0), read_float(times, hi, 0)
	return lo, hi, b > a ? (time - a) / (b - a) : 0
}

// A cubic spline key stores in-tangent, value, out-tangent: the value is the middle.
@(private)
vector3 :: proc(a: Accessor, key: int, cubic: bool) -> [3]f32 {
	i := cubic ? key * 3 + 1 : key
	if i >= a.count {
		return {}
	}
	return {read_float(a, i, 0), read_float(a, i, 1), read_float(a, i, 2)}
}

@(private)
quat :: proc(a: Accessor, key: int, cubic: bool) -> quaternion128 {
	i := cubic ? key * 3 + 1 : key
	if i >= a.count {
		return 1
	}
	return quaternion(w = read_float(a, i, 3), x = read_float(a, i, 0), y = read_float(a, i, 1), z = read_float(a, i, 2))
}

// ---- JSON helpers -------------------------------------------------------------

// The linear part of an affine matrix.
@(private)
upper3 :: proc(m: matrix[4, 4]f32) -> matrix[3, 3]f32 {
	return {m[0, 0], m[0, 1], m[0, 2], m[1, 0], m[1, 1], m[1, 2], m[2, 0], m[2, 1], m[2, 2]}
}

@(private)
object_get :: proc(v: json.Value, key: string) -> (json.Value, bool) {
	o, ok := v.(json.Object)
	if !ok {
		return nil, false
	}
	value, found := o[key]
	return value, found
}

@(private)
array_of :: proc(v: json.Value, key: string) -> json.Array {
	value, _ := object_get(v, key)
	a, _ := value.(json.Array)
	return a
}

@(private)
object_of :: proc(v: json.Value, key: string) -> json.Value {
	value, _ := object_get(v, key)
	return value
}

@(private)
string_of :: proc(v: json.Value, key: string) -> string {
	value, _ := object_get(v, key)
	s, _ := value.(json.String)
	return string(s)
}

@(private)
bool_of :: proc(v: json.Value, key: string) -> bool {
	value, _ := object_get(v, key)
	b, _ := value.(json.Boolean)
	return bool(b)
}

@(private)
number_of :: proc(v: json.Value, key: string, fallback: f64) -> f64 {
	value, found := object_get(v, key)
	return found ? number(value) : fallback
}

@(private)
number :: proc(v: json.Value) -> f64 {
	#partial switch n in v {
	case json.Float:
		return f64(n)
	case json.Integer:
		return f64(n)
	}
	return 0
}

@(private)
data_uri :: proc(uri: string) -> []byte {
	comma := strings.index_byte(uri, ',')
	if comma < 0 || !strings.contains(uri[:comma], ";base64") {
		return nil
	}
	decoded, err := base64.decode(uri[comma + 1:])
	return err == nil ? decoded : nil
}

@(private)
int_text :: proc(value: int) -> string {
	buffer := make([]byte, 20)
	n := value
	at := len(buffer)
	for {
		at -= 1
		buffer[at] = byte('0' + n % 10)
		n /= 10
		if n == 0 {
			break
		}
	}
	return string(buffer[at:])
}

// What of a model's file read does not take, so that writing the model again
// would lose it; "" for nothing.
kept_out :: proc(data: []byte, loader: Loader) -> string {
	context.allocator = context.temp_allocator
	d: Document
	if load(&d, data, loader, true) != "" {
		return ""
	}
	for mesh in array_of(d.root, "meshes") {
		for primitive in array_of(mesh, "primitives") {
			attributes := object_of(primitive, "attributes")
			for field in ([?][2]string{{"COLOR_0", "vertex colours"}, {"TEXCOORD_1", "a second set of texture coordinates"}, {"JOINTS_1", "skin on more than four bones"}}) {
				if _, has := object_get(attributes, field[0]); has {
					return field[1]
				}
			}
		}
	}
	return ""
}
