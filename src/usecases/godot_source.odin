package usecases

import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:math/linalg"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import gi "../domain/godotimport"
import gd "../formats/godot"
import "../formats/gltf"
import "../formats/model"

// Model files in a project Godot never imported (no .godot/imported): a
// glTF without skins or clips becomes the scene Godot's glTF importer would
// make of it (a Node3D per node, a MeshInstance3D per mesh node, named as
// the file names them), so a scene's overrides of its nodes apply; each
// mesh is a "@Source" resource the model pass reads from the file. The rest
// (skinned or animated glTF, FBX, OBJ) stays one model.

// A model file read with toolgun's readers, kept for the meshes of its scene.
Godot_Source_Model :: struct {
	scene:     model.Scene,
	// Per glTF node, its mesh in scene.meshes (-1 for none) and its world.
	node_mesh: []int,
	worlds:    []matrix[4, 4]f32,
	materials: gltf.Material_File,
	error:     string,
}

@(private = "file")
gltf_json :: proc(data: []byte) -> (text: string, ok: bool) {
	if len(data) >= 20 && string(data[:4]) == "glTF" {
		n := int(endian.unchecked_get_u32le(data[12:]))
		if 20 + n > len(data) {
			return "", false
		}
		return string(data[20:][:n]), true
	}
	return string(data), true
}

@(private = "file")
json_array :: proc(v: json.Value, key: string) -> json.Array {
	if o, ok := v.(json.Object); ok {
		if a, is := o[key].(json.Array); is {
			return a
		}
	}
	return nil
}

@(private = "file")
json_f64 :: proc(v: json.Value, fallback: f64) -> f64 {
	#partial switch n in v {
	case json.Float:
		return f64(n)
	case json.Integer:
		return f64(n)
	}
	return fallback
}

@(private = "file")
json_number :: proc(v: json.Value, key: string, fallback: f64) -> f64 {
	if o, ok := v.(json.Object); ok {
		return json_f64(o[key], fallback)
	}
	return fallback
}

@(private = "file")
json_string :: proc(v: json.Value, key: string) -> string {
	if o, ok := v.(json.Object); ok {
		if s, is := o[key].(json.String); is {
			return string(s)
		}
	}
	return ""
}

// A glTF node's local matrix.
@(private = "file")
node_matrix :: proc(node: json.Value) -> matrix[4, 4]f32 {
	if m := json_array(node, "matrix"); len(m) == 16 {
		out: matrix[4, 4]f32
		for k in 0 ..< 16 {
			out[k % 4, k / 4] = f32(json_f64(m[k], 0))
		}
		return out
	}
	t := [3]f32{0, 0, 0}
	r := quaternion128(1)
	s := [3]f32{1, 1, 1}
	if a := json_array(node, "translation"); len(a) == 3 {
		for k in 0 ..< 3 {
			t[k] = f32(json_f64(a[k], 0))
		}
	}
	if a := json_array(node, "rotation"); len(a) == 4 {
		r = quaternion(w = f32(json_f64(a[3], 1)), x = f32(json_f64(a[0], 0)), y = f32(json_f64(a[1], 0)), z = f32(json_f64(a[2], 0)))
	}
	if a := json_array(node, "scale"); len(a) == 3 {
		for k in 0 ..< 3 {
			s[k] = f32(json_f64(a[k], 1))
		}
	}
	return linalg.matrix4_translate_f32(t) * linalg.matrix4_from_quaternion_f32(r) * linalg.matrix4_scale_f32(s)
}

// Godot's node names: no ., :, @, /, " or %.
@(private = "file")
node_name :: proc(name: string) -> string {
	b := strings.builder_make()
	for c in transmute([]byte)name {
		switch c {
		case '.', ':', '@', '/', '"', '%':
		case:
			strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
numbers :: proc(values: ..f64) -> []f64 {
	out := make([]f64, len(values))
	copy(out, values)
	return out
}

@(private = "file")
Source_Scene :: struct {
	src:    ^Godot_Source,
	res:    string,
	nodes:  json.Array,
	meshes: json.Array,
	list:   [dynamic]gd.Node,
	subs:   [dynamic]gd.Resource,
	used:   map[string]bool,
	visited: []bool,
}

@(private = "file")
add_gltf_node :: proc(b: ^Source_Scene, i, parent, depth: int) -> bool {
	// This scene walk happens before the mesh reader validates the
	// hierarchy. A repeated child is invalid even on a different branch.
	if i < 0 || i >= len(b.nodes) || depth > 256 || b.visited[i] {
		return false
	}
	b.visited[i] = true
	node := b.nodes[i]
	name := node_name(json_string(node, "name"))
	if name == "" {
		name = fmt.aprintf("Node%d", i)
	}
	// Unique in the scene, as Godot's importer makes them.
	unique := name
	for k := 2; (unique in b.used); k += 1 {
		unique = fmt.aprintf("%s%d", name, k)
	}
	b.used[unique] = true
	m := node_matrix(node)
	t := gd.Value {
		kind = .Math,
		type = "Transform3D",
		nums = numbers(f64(m[0, 0]), f64(m[0, 1]), f64(m[0, 2]), f64(m[1, 0]), f64(m[1, 1]), f64(m[1, 2]), f64(m[2, 0]), f64(m[2, 1]), f64(m[2, 2]), f64(m[0, 3]), f64(m[1, 3]), f64(m[2, 3])),
	}
	props := make([dynamic]gd.Prop)
	append(&props, gd.Prop{"transform", t})
	type := "Node3D"
	mesh := int(json_number(node, "mesh", -1))
	if mesh >= 0 && mesh < len(b.meshes) {
		type = "MeshInstance3D"
		id := fmt.aprintf("source_%d", i)
		source_props := make([]gd.Prop, 2)
		source_props[0] = {"source", {kind = .String, s = b.res}}
		source_props[1] = {"node", {kind = .Int, i = i64(i)}}
		append(&b.subs, gd.Resource{type = "@Source", id = id, props = source_props})
		append(&props, gd.Prop{"mesh", {kind = .Sub, s = id}})
	}
	index := len(b.list)
	append(&b.list, gd.Node{name = unique, type = type, parent = parent, props = props[:]})
	for c in json_array(node, "children") {
		if !add_gltf_node(b, int(json_f64(c, -1)), index, depth + 1) {
			return false
		}
	}
	return true
}

// The scene made from a model file that Godot never imported; whole when
// it has skins or clips (or is not glTF), with no file then.
godot_source_scene :: proc(s: Services, src: ^Godot_Source, res: string) -> (file: ^gi.File, whole: bool) {
	ext := strings.to_lower(filepath.ext(res), context.temp_allocator)
	if ext != ".glb" && ext != ".gltf" {
		return nil, true
	}
	data, ok := s.files.read_file(godot_disk_path(src, res, context.temp_allocator), context.temp_allocator)
	if !ok {
		return nil, true
	}
	text, has_json := gltf_json(data)
	if !has_json {
		return nil, true
	}
	value, err := json.parse_string(text, .JSON, true, context.temp_allocator)
	if err != nil {
		return nil, true
	}
	if len(json_array(value, "skins")) > 0 || len(json_array(value, "animations")) > 0 {
		return nil, true
	}
	context.allocator = src.allocator
	b := Source_Scene {
		src    = src,
		res    = strings.clone(res),
		nodes  = json_array(value, "nodes"),
		meshes = json_array(value, "meshes"),
		list   = make([dynamic]gd.Node),
		subs   = make([dynamic]gd.Resource),
		used   = make(map[string]bool, 64, context.temp_allocator),
	}
	scenes := json_array(value, "scenes")
	scene := int(json_number(value, "scene", 0))
	params := src.imports[res].params
	root_props := make([dynamic]gd.Prop)
	if scale := gd.f32_of(params, "nodes/root_scale", 1); scale != 1 {
		append(&root_props, gd.Prop{"scale", gd.Value{kind = .Math, type = "Vector3", nums = numbers(f64(scale), f64(scale), f64(scale))}})
	}
	root_name := gd.text_of(params, "nodes/root_name")
	append(&b.list, gd.Node{name = root_name != "" ? root_name : filepath.stem(res), type = "Node3D", parent = -1, props = root_props[:]})
	if scene < 0 || scene >= len(scenes) {
		return nil, true
	}
	b.visited = make([]bool, len(b.nodes), context.temp_allocator)
	for r in json_array(scenes[scene], "nodes") {
		if !add_gltf_node(&b, int(json_f64(r, -1)), 0, 0) {
			return nil, true
		}
	}
	file = new(gi.File)
	file.path = b.res
	file.doc = {type = "PackedScene", major = 4, nodes = b.list[:], subs = b.subs[:], ext = make([]gd.Ext_Resource, 0)}
	return file, false
}

// A model file read with toolgun's readers, once.
godot_source_model :: proc(s: Services, src: ^Godot_Source, res: string) -> ^Godot_Source_Model {
	sync.mutex_lock(&src.source_lock)
	defer sync.mutex_unlock(&src.source_lock)
	if m, has := src.source_models[res]; has {
		return m
	}
	context.allocator = src.allocator
	m := new(Godot_Source_Model)
	src.source_models[strings.clone(res)] = m
	path := godot_disk_path(src, res)
	data, read := s.files.read_file(path, context.allocator)
	if !read {
		m.error = "cannot be read"
		return m
	}
	Files :: struct {
		s:      Services,
		folder: string,
	}
	files := new(Files)
	files^ = {s, filepath.dir(path)}
	loader := gltf.Loader {
		data = files,
		procedure = proc(data: rawptr, uri: string) -> ([]byte, bool) {
			f := (^Files)(data)
			return f.s.files.read_file(join({f.folder, uri}), context.allocator)
		},
	}
	scene, error := gltf.read(data, loader, allow_static = true)
	if error != "" {
		m.error = error
		return m
	}
	m.scene = scene
	m.materials, _ = gltf.read_materials(data, loader)
	// Which mesh each node draws: nodes in order, those with a mesh whose
	// primitives draw triangles.
	text, _ := gltf_json(data)
	value, err := json.parse_string(text, .JSON, true, context.temp_allocator)
	if err != nil {
		return m
	}
	nodes := json_array(value, "nodes")
	meshes := json_array(value, "meshes")
	m.node_mesh = make([]int, len(nodes))
	m.worlds = make([]matrix[4, 4]f32, len(nodes))
	parents := make([]int, len(nodes), context.temp_allocator)
	for &p in parents {
		p = -1
	}
	for node, i in nodes {
		for c in json_array(node, "children") {
			if child := int(json_f64(c, -1)); child >= 0 && child < len(nodes) {
				parents[child] = i
			}
		}
	}
	next := 0
	for node, i in nodes {
		m.node_mesh[i] = -1
		mesh := int(json_number(node, "mesh", -1))
		if mesh >= 0 && mesh < len(meshes) {
			draws := false
			for p in json_array(meshes[mesh], "primitives") {
				if int(json_number(p, "mode", 4)) == 4 {
					draws = true
				}
			}
			if draws && next < len(scene.meshes) {
				m.node_mesh[i] = next
				next += 1
			}
		}
		w := node_matrix(node)
		for p := parents[i]; p >= 0; p = parents[p] {
			w = node_matrix(nodes[p]) * w
		}
		m.worlds[i] = w
	}
	return m
}
