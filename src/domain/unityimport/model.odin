package unityimport

import "core:fmt"
import "core:hash/xxhash"
import "core:math/linalg"
import "core:strconv"
import "core:strings"

import "../../formats/fbx"
import "../../formats/model"
import uf "../../formats/unity"

// A model file (FBX) as Unity's model importer makes it: a GameObject per
// node under a root named after the file, Unity's space (the file's handedness
// turned, its units scaled to metres by the import settings, a Z-up file's
// turn on its top nodes), and the file ids prefabs and scenes reference its
// objects by: the meta's tables (fileIDToRecycleName, internalIDToNameTable),
// else the hashes Unity gives models imported since 2019.3
// (xxHash64 of "Type:<class>-><path>0").

// Metres per file unit, as the import settings scale the file.
model_scale :: proc(meta: uf.Model_Meta, unit_meters: f32) -> f32 {
	unit := unit_meters > 0 ? unit_meters : 0.01
	if meta.use_file_scale {
		return unit * meta.global_scale
	}
	// Before 2017.1 (and with "Convert Units" off) the file is read in
	// centimetres and Scale Factor alone takes it to metres.
	return unit * 100 * meta.global_scale
}

// The turn a file's up axis needs to stand Y up (Unity's), applied on its
// top nodes.
axis_turn :: proc(up: model.Up_Axis) -> quaternion128 {
	switch up {
	case .Z:
		return linalg.quaternion_angle_axis_f32(-linalg.PI / 2, {1, 0, 0})
	case .X:
		return linalg.quaternion_angle_axis_f32(linalg.PI / 2, {0, 0, 1})
	case .Y:
	}
	return 1
}

// A node's local transform in Unity's space (file matrix, scaled, mirrored).
unity_local :: proc(local: matrix[4, 4]f32, scale: f32, top: bool, up: model.Up_Axis) -> Local {
	t := model.transform_from_matrix(local)
	position := [3]f32{-t.translation.x, t.translation.y, t.translation.z} * scale
	rotation := quaternion(w = t.rotation.w, x = t.rotation.x, y = -t.rotation.y, z = -t.rotation.z)
	if top {
		turn := axis_turn(up)
		position = model.rotate(turn, position)
		rotation = turn * rotation
	}
	return {position, quat_to_unity_array(rotation), t.scale}
}

// A file point in Unity's space: the node's own (no axis turn) or the
// model's (with it).
unity_point :: proc(p: [3]f32, scale: f32, turn: quaternion128) -> [3]f32 {
	return model.rotate(turn, [3]f32{-p.x, p.y, p.z} * scale)
}

unity_normal :: proc(n: [3]f32, turn: quaternion128) -> [3]f32 {
	return model.rotate(turn, [3]f32{-n.x, n.y, n.z})
}

// ---- file ids ---------------------------------------------------------------------------

// Unity's hashed id for an imported object.
hashed_id :: proc(class_name, path: string) -> i64 {
	key := strings.concatenate({"Type:", class_name, "->", path, "0"}, context.temp_allocator)
	return i64(xxhash.XXH64(transmute([]u8)key))
}

// An object's file id by class and name: the meta's table, else the hash.
model_object_id :: proc(meta: uf.Model_Meta, class_id: int, table_name: string, class_name: string, hash_path: string) -> i64 {
	if id := uf.sub_object_id(meta, class_id, table_name); id != 0 {
		return id
	}
	return hashed_id(class_name, hash_path)
}

// The Model_Prefab's object behind each node and mesh, by file id.
Model_Prefab :: struct {
	file:        uf.Yaml_File,
	// Per hierarchy mesh, its Mesh file id.
	mesh_ids:    []i64,
	// Per file node (hierarchy index), its GameObject's file id; the root's is root_id.
	node_ids:    []i64,
	root_id:     i64,
	root_name:   string,
	scale:       f32,
}

// A model's GameObjects as a prefab file the resolver instantiates.
// materials gives each mesh part's material reference (a .mat by guid, or
// the model's own).
model_prefab :: proc(h: fbx.Hierarchy, meta: uf.Model_Meta, guid, name: string, part_materials: [][]uf.Ref, allocator := context.allocator) -> (p: Model_Prefab) {
	context.allocator = allocator
	scale := model_scale(meta, h.scene.skeleton.unit_meters)
	up := h.scene.skeleton.up_axis
	p.scale = scale
	p.root_name = name
	docs := make([dynamic]uf.Document, 0, len(h.nodes) * 3 + 4)
	p.node_ids = make([]i64, len(h.nodes))
	p.mesh_ids = make([]i64, len(h.scene.meshes))
	paths := make([]string, len(h.nodes))
	for n, i in h.nodes {
		parent := n.parent >= 0 ? paths[n.parent] : "//RootNode/root"
		paths[i] = strings.concatenate({parent, "/", n.name})
	}
	for m, i in h.scene.meshes {
		p.mesh_ids[i] = model_object_id(meta, uf.CLASS_MESH, m.name, "Mesh", m.name)
	}
	p.root_id = model_object_id(meta, uf.CLASS_GAME_OBJECT, "//RootNode", "GameObject", "//RootNode/root")
	root_transform := model_object_id(meta, uf.CLASS_TRANSFORM, "//RootNode", "Transform", "//RootNode/root/Transform")
	for n, i in h.nodes {
		p.node_ids[i] = model_object_id(meta, uf.CLASS_GAME_OBJECT, n.name, "GameObject", paths[i])
	}
	transform_ids := make([]i64, len(h.nodes), context.temp_allocator)
	for n, i in h.nodes {
		transform_ids[i] = model_object_id(meta, uf.CLASS_TRANSFORM, n.name, "Transform", strings.concatenate({paths[i], "/Transform"}, context.temp_allocator))
	}

	// The root.
	top := make([dynamic]i64, context.temp_allocator)
	for n, i in h.nodes {
		if n.parent < 0 {
			append(&top, transform_ids[i])
		}
	}
	append(&docs, game_object_doc(p.root_id, name, {root_transform}))
	append(&docs, transform_doc(root_transform, p.root_id, 0, {rotation = {0, 0, 0, 1}, scale = {1, 1, 1}}, top[:]))
	for n, i in h.nodes {
		components := make([dynamic]i64, context.temp_allocator)
		append(&components, transform_ids[i])
		renderer_doc: uf.Document
		filter_doc: uf.Document
		has_renderer := false
		if n.mesh >= 0 {
			materials := n.mesh < len(part_materials) ? part_materials[n.mesh] : nil
			mesh_ref := uf.Ref{p.mesh_ids[n.mesh], guid, 3}
			if h.mesh_skinned[n.mesh] {
				id := model_object_id(meta, uf.CLASS_SKINNED_MESH_RENDERER, n.name, "SkinnedMeshRenderer", strings.concatenate({paths[i], "/SkinnedMeshRenderer"}, context.temp_allocator))
				renderer_doc = component_doc(uf.CLASS_SKINNED_MESH_RENDERER, "SkinnedMeshRenderer", id, p.node_ids[i])
				set_ref(renderer_doc.body, "m_Mesh", mesh_ref)
				append(&components, id)
			} else {
				fid := model_object_id(meta, uf.CLASS_MESH_FILTER, n.name, "MeshFilter", strings.concatenate({paths[i], "/MeshFilter"}, context.temp_allocator))
				filter_doc = component_doc(uf.CLASS_MESH_FILTER, "MeshFilter", fid, p.node_ids[i])
				set_ref(filter_doc.body, "m_Mesh", mesh_ref)
				rid := model_object_id(meta, uf.CLASS_MESH_RENDERER, n.name, "MeshRenderer", strings.concatenate({paths[i], "/MeshRenderer"}, context.temp_allocator))
				renderer_doc = component_doc(uf.CLASS_MESH_RENDERER, "MeshRenderer", rid, p.node_ids[i])
				append(&components, fid, rid)
			}
			list := new(uf.Node)
			list.kind = .Seq
			for m in materials {
				append(&list.items, uf.ref_node(m))
			}
			append(&renderer_doc.body.keys, "m_Materials")
			append(&renderer_doc.body.items, list)
			has_renderer = true
		}
		append(&docs, game_object_doc(p.node_ids[i], n.name, components[:]))
		kids := make([dynamic]i64, context.temp_allocator)
		for c, k in h.nodes {
			if c.parent == i {
				append(&kids, transform_ids[k])
			}
		}
		father := n.parent >= 0 ? transform_ids[n.parent] : root_transform
		local := unity_local(n.local, scale, n.parent < 0, up)
		append(&docs, transform_doc(transform_ids[i], p.node_ids[i], father, local, kids[:]))
		if filter_doc.body != nil {
			append(&docs, filter_doc)
		}
		if has_renderer {
			append(&docs, renderer_doc)
		}
	}
	p.file.docs = docs[:]
	p.file.by_id = make(map[i64]int, len(docs))
	for d, i in docs {
		p.file.by_id[d.file_id] = i
	}
	return
}

@(private = "file")
game_object_doc :: proc(id: i64, name: string, components: []i64) -> uf.Document {
	body := new(uf.Node)
	body.kind = .Map
	list := new(uf.Node)
	list.kind = .Seq
	for c in components {
		item := new(uf.Node)
		item.kind = .Map
		append(&item.keys, "component")
		append(&item.items, uf.ref_node({file_id = c}))
		append(&list.items, item)
	}
	append(&body.keys, "m_Component", "m_Name", "m_IsActive")
	append(&body.items, list, uf.scalar_node(strings.clone(name)), uf.scalar_node("1"))
	return {class_id = uf.CLASS_GAME_OBJECT, file_id = id, type_name = "GameObject", body = body}
}

@(private = "file")
component_doc :: proc(class_id: int, type_name: string, id, owner: i64) -> uf.Document {
	body := new(uf.Node)
	body.kind = .Map
	append(&body.keys, "m_GameObject", "m_Enabled")
	append(&body.items, uf.ref_node({file_id = owner}), uf.scalar_node("1"))
	return {class_id = class_id, file_id = id, type_name = type_name, body = body}
}

@(private = "file")
transform_doc :: proc(id, owner, father: i64, l: Local, children: []i64) -> uf.Document {
	d := component_doc(uf.CLASS_TRANSFORM, "Transform", id, owner)
	vec :: proc(v: [3]f32) -> ^uf.Node {
		n := new(uf.Node)
		n.kind = .Map
		append(&n.keys, "x", "y", "z")
		append(&n.items, number_node(v.x), number_node(v.y), number_node(v.z))
		return n
	}
	q := new(uf.Node)
	q.kind = .Map
	append(&q.keys, "x", "y", "z", "w")
	append(&q.items, number_node(l.rotation.x), number_node(l.rotation.y), number_node(l.rotation.z), number_node(l.rotation.w))
	kids := new(uf.Node)
	kids.kind = .Seq
	for c in children {
		append(&kids.items, uf.ref_node({file_id = c}))
	}
	append(&d.body.keys, "m_LocalRotation", "m_LocalPosition", "m_LocalScale", "m_Children", "m_Father")
	append(&d.body.items, q, vec(l.position), vec(l.scale), kids, uf.ref_node({file_id = father}))
	return d
}

@(private = "file")
number_node :: proc(v: f32) -> ^uf.Node {
	buf := make([]byte, 32)
	return uf.scalar_node(strconv.write_float(buf, f64(v), 'g', 9, 32))
}

@(private = "file")
set_ref :: proc(body: ^uf.Node, key: string, r: uf.Ref) {
	append(&body.keys, key)
	append(&body.items, uf.ref_node(r))
}

// ---- meshes and skeletons in s&box's space ----------------------------------------------

// A rigid mesh of a model node, in s&box's space relative to its node.
node_mesh_to_sbox :: proc(m: model.Mesh, scale: f32, allocator := context.allocator) -> model.Mesh {
	return mesh_to_sbox(m, scale, 1, allocator)
}

// A mesh in a file's frame (points scaled by scale, turned by turn into
// Unity's space) in s&box's: inches, Z up, X forward.
mesh_to_sbox :: proc(m: model.Mesh, scale: f32, turn: quaternion128, allocator := context.allocator) -> model.Mesh {
	out := m
	out.positions = make([][3]f32, len(m.positions), allocator)
	for p, i in m.positions {
		out.positions[i] = to_sbox_position(unity_point(p, scale, turn))
	}
	out.normals = make([][3]f32, len(m.normals), allocator)
	for n, i in m.normals {
		out.normals[i] = to_sbox_direction(unity_normal(n, turn))
	}
	if len(m.bind_positions) > 0 {
		out.bind_positions = make([][3]f32, len(m.bind_positions), allocator)
		for p, i in m.bind_positions {
			out.bind_positions[i] = to_sbox_position(unity_point(p, scale, turn))
		}
	}
	return out
}

// A Unity mesh (Unity's space, v up) in s&box's space with v down.
unity_mesh_to_sbox :: proc(m: model.Mesh, allocator := context.allocator) -> model.Mesh {
	out := m
	out.positions = make([][3]f32, len(m.positions), allocator)
	for p, i in m.positions {
		out.positions[i] = to_sbox_position(p)
	}
	out.normals = make([][3]f32, len(m.normals), allocator)
	for n, i in m.normals {
		out.normals[i] = to_sbox_direction(n)
	}
	out.uvs = make([][2]f32, len(m.uvs), allocator)
	for uv, i in m.uvs {
		out.uvs[i] = {uv.x, 1 - uv.y}
	}
	return out
}

// The rigid map from a file's frame to s&box's for bone frames: points
// go through the model's whole conversion; a bone's own axes are turned
// by a fixed rotation (the mirror and the reflection cancel into one), so
// every bone stays a rotation and a translation.
@(private = "file")
LOCAL_FROM_FILE :: matrix[4, 4]f32{
	0, 0, 1, 0,
	1, 0, 0, 0,
	0, 1, 0, 0,
	0, 0, 0, 1,
}

@(private = "file")
world_from_file :: proc(scale: f32, turn: quaternion128) -> matrix[4, 4]f32 {
	// s&box = M * turn * mirror_x * scale.
	mirror := matrix[4, 4]f32{
		-1, 0, 0, 0,
		0, 1, 0, 0,
		0, 0, 1, 0,
		0, 0, 0, 1,
	}
	return SBOX_FROM_UNITY * linalg.matrix4_from_quaternion_f32(turn) * mirror * linalg.matrix4_scale_f32(scale)
}

// Bone world matrices of a file skeleton (rest locals) in s&box's space.
@(private = "file")
sbox_worlds :: proc(skeleton: model.Skeleton, locals: []model.Transform, scale: f32, turn: quaternion128, out: []matrix[4, 4]f32) {
	file_world := make([]matrix[4, 4]f32, len(skeleton.bones), context.temp_allocator)
	w := world_from_file(scale, turn)
	inverse_local := linalg.transpose(LOCAL_FROM_FILE)
	for b, i in skeleton.bones {
		local := model.transform_to_matrix(locals[i])
		file_world[i] = b.parent >= 0 ? file_world[b.parent] * local : local
		// Translation through w, rotation re-expressed: w * F * L^-1 keeps
		// a rigid frame since w's linear part is (scale) * a rotation * L.
		m := w * file_world[i] * inverse_local
		// Take the scale out of the basis (it belongs to the points only).
		for c in 0 ..< 3 {
			col := [3]f32{m[0, c], m[1, c], m[2, c]}
			length := linalg.length(col)
			if length > 1e-12 {
				col /= length
			}
			m[0, c], m[1, c], m[2, c] = col.x, col.y, col.z
		}
		out[i] = m
	}
}

// A file skeleton in s&box's space: same bones, locals from the converted
// worlds, Z up, inches.
skeleton_to_sbox :: proc(skeleton: model.Skeleton, scale: f32, turn: quaternion128, allocator := context.allocator) -> model.Skeleton {
	n := len(skeleton.bones)
	locals := make([]model.Transform, n, context.temp_allocator)
	for b, i in skeleton.bones {
		locals[i] = b.rest
	}
	worlds := make([]matrix[4, 4]f32, n, context.temp_allocator)
	sbox_worlds(skeleton, locals, scale, turn, worlds)
	out := skeleton
	out.bones = make([]model.Bone, n, allocator)
	for b, i in skeleton.bones {
		m := worlds[i]
		if b.parent >= 0 {
			m = linalg.inverse(worlds[b.parent]) * m
		}
		t := model.transform_from_matrix(m)
		t.scale = {1, 1, 1}
		out.bones[i] = {name = b.name, parent = b.parent, rest = t}
	}
	out.up_axis = .Z
	out.unit_meters = 0.0254
	out.unit_stated = true
	return out
}

// A clip on a file skeleton in s&box's space, frame by frame.
clip_to_sbox :: proc(clip: model.Clip, skeleton: model.Skeleton, scale: f32, turn: quaternion128, allocator := context.allocator) -> model.Clip {
	n := clip.bone_count
	out := clip
	out.translations = make([][3]f32, len(clip.translations), allocator)
	out.rotations = make([]quaternion128, len(clip.rotations), allocator)
	out.scales = make([][3]f32, len(clip.scales), allocator)
	locals := make([]model.Transform, n, context.temp_allocator)
	worlds := make([]matrix[4, 4]f32, n, context.temp_allocator)
	for f in 0 ..< clip.frames {
		for b in 0 ..< n {
			k := f * n + b
			locals[b] = {clip.translations[k], clip.rotations[k], clip.scales[k]}
		}
		sbox_worlds(skeleton, locals, scale, turn, worlds)
		for b in 0 ..< n {
			m := worlds[b]
			if p := skeleton.bones[b].parent; p >= 0 {
				m = linalg.inverse(worlds[p]) * m
			}
			t := model.transform_from_matrix(m)
			k := f * n + b
			out.translations[k] = t.translation
			out.rotations[k] = t.rotation
			out.scales[k] = {1, 1, 1}
		}
	}
	return out
}

// A clip's frames from first to last (fractional frames rounded), as a
// model's import cuts it from a take.
cut_clip :: proc(clip: model.Clip, first, last: f32, name: string, allocator := context.allocator) -> model.Clip {
	a := clamp(int(first + 0.5), 0, max(clip.frames - 1, 0))
	b := clamp(int(last + 0.5), a, max(clip.frames - 1, 0))
	n := clip.bone_count
	frames := b - a + 1
	out := clip
	out.name = name
	out.frames = frames
	out.translations = make([][3]f32, frames * n, allocator)
	out.rotations = make([]quaternion128, frames * n, allocator)
	out.scales = make([][3]f32, frames * n, allocator)
	copy(out.translations, clip.translations[a * n:(b + 1) * n])
	copy(out.rotations, clip.rotations[a * n:(b + 1) * n])
	copy(out.scales, clip.scales[a * n:(b + 1) * n])
	return out
}

// A name ModelDoc accepts for a clip or file.
safe_name :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for c in transmute([]byte)name {
		switch c {
		case 'a' ..= 'z', '0' ..= '9', '_':
			strings.write_byte(&b, c)
		case 'A' ..= 'Z':
			strings.write_byte(&b, c + 32)
		case:
			if strings.builder_len(b) > 0 && !strings.has_suffix(strings.to_string(b), "_") {
				strings.write_byte(&b, '_')
			}
		}
	}
	s := strings.trim(strings.to_string(b), "_")
	if s == "" {
		return fmt.aprintf("unnamed", allocator = allocator)
	}
	return s
}
