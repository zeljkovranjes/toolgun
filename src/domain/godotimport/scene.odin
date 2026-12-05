package godotimport

import "core:path/filepath"
import "core:strings"

import gd "../../formats/godot"

// Scenes instanced as Godot instances them: each [node] of a packed scene
// in order; an instanced scene's nodes put under the node that instances
// it; a node with no type overriding the instance's node of that name; an
// inherited scene starting from its base. Every property keeps the file it
// was written in, as its resource references point into that file.

// A scene or resource file read.
File :: struct {
	// Its res:// path.
	path: string,
	doc:  gd.Document,
}

// Reads the scene or resource at a res:// path; nil when it can't be read.
Loader :: struct {
	data: rawptr,
	load:  proc(data: rawptr, path: string) -> ^File,
	// A model file (.glb...) as the scene Godot imports it as: its file,
	// and whether it moves (a skeleton or clips), so it stays one model.
	// nil when it can't be read as a scene.
	model: proc(data: rawptr, path: string) -> (file: ^File, whole: bool),
}

// A property and the file its references are in.
Bound :: struct {
	name:  string,
	value: gd.Value,
	file:  ^File,
}

Node :: struct {
	name:     string,
	type:     string,
	parent:   int,
	children: [dynamic]int,
	// Every property set on it, in the order Godot sets them: the
	// instanced scene's first, then each override.
	props:    [dynamic]Bound,
	// A model file instanced here (a .glb, .gltf, .fbx, .blend, .dae or
	// .obj), as its res:// path; "" for none.
	model:    string,
	// The scene file the node comes from.
	from:     string,
}

Tree :: struct {
	nodes: [dynamic]Node,
	notes: [dynamic]string,
}

// The model formats Godot imports as scenes.
is_model_path :: proc(path: string) -> bool {
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".glb", ".gltf", ".fbx", ".blend", ".dae", ".obj":
		return true
	}
	return false
}

// A path a file names, made absolute: res:// paths stay; a relative one is
// taken from the file's folder.
resolve_path :: proc(file: ^File, path: string, allocator := context.allocator) -> string {
	if strings.has_prefix(path, "res://") || strings.has_prefix(path, "uid://") || file == nil {
		return path
	}
	dir := file.path[:strings.last_index_byte(file.path, '/') + 1]
	joined := strings.concatenate({dir, path}, context.temp_allocator)
	// Collapse "..".
	parts := strings.split(strings.trim_prefix(joined, "res://"), "/", context.temp_allocator)
	out := make([dynamic]string, context.temp_allocator)
	for p in parts {
		switch p {
		case "", ".":
		case "..":
			if len(out) > 0 {
				pop(&out)
			}
		case:
			append(&out, p)
		}
	}
	return strings.concatenate({"res://", strings.join(out[:], "/", context.temp_allocator)}, allocator)
}

// The path of the resource a value points at outside its file (an
// ExtResource or a Resource("path")); "" for anything else.
ext_path :: proc(file: ^File, v: gd.Value) -> string {
	#partial switch v.kind {
	case .Ext:
		if i := gd.find_ext(&file.doc, v.s); i >= 0 {
			return resolve_path(file, file.doc.ext[i].path)
		}
	case .Resource_Path:
		return resolve_path(file, v.s)
	}
	return ""
}

// A resource a value points at: in its own file (a sub-resource) or the
// main resource of another file.
Res :: struct {
	file:  ^File,
	// Into file.doc.subs; -1 for the file's main resource.
	index: int,
}

resolve :: proc(l: Loader, file: ^File, v: gd.Value) -> (r: Res, ok: bool) {
	#partial switch v.kind {
	case .Sub:
		if i := gd.find_sub(&file.doc, v.s); i >= 0 {
			return {file, i}, true
		}
	case .Ext, .Resource_Path:
		path := ext_path(file, v)
		if path == "" {
			return
		}
		f := l.load(l.data, path)
		if f == nil {
			return
		}
		return {f, -1}, true
	}
	return
}

res_resource :: proc(r: Res) -> gd.Resource {
	if r.index < 0 {
		return r.file.doc.main
	}
	return r.file.doc.subs[r.index]
}

// A key naming the resource ("res://a.tres" or "res://a.tscn::Sub_3").
res_key :: proc(r: Res, allocator := context.allocator) -> string {
	if r.index < 0 {
		return strings.clone(r.file.path, allocator)
	}
	return strings.concatenate({r.file.path, "::", r.file.doc.subs[r.index].id}, allocator)
}

// The last value set for a property.
prop :: proc(n: ^Node, name: string) -> (Bound, bool) {
	#reverse for p in n.props {
		if p.name == name {
			return p, true
		}
	}
	return {}, false
}

prop_value :: proc(n: ^Node, name: string) -> gd.Value {
	p, _ := prop(n, name)
	return p.value
}

add_node :: proc(t: ^Tree, name, type: string, parent: int) -> int {
	index := len(t.nodes)
	append(&t.nodes, Node{name = name, type = type, parent = parent, children = make([dynamic]int), props = make([dynamic]Bound)})
	if parent >= 0 {
		append(&t.nodes[parent].children, index)
	}
	return index
}

// The child of a node with a name, or -1.
child_named :: proc(t: ^Tree, parent: int, name: string) -> int {
	if parent < 0 {
		return -1
	}
	for c in t.nodes[parent].children {
		if t.nodes[c].name == name {
			return c
		}
	}
	return -1
}

// A node by its path from a root ("A/B/C"; "." the root itself), or -1.
node_at :: proc(t: ^Tree, root: int, path: string) -> int {
	at := root
	for part in strings.split(path, "/", context.temp_allocator) {
		if part == "" || part == "." {
			continue
		}
		if part == ".." {
			if at >= 0 {
				at = t.nodes[at].parent
			}
			continue
		}
		at = child_named(t, at, part)
		if at < 0 {
			return -1
		}
	}
	return at
}

@(private)
MAX_DEPTH :: 24

// Instances a scene file under parent; gives its root, -1 when it holds no
// node.
instantiate :: proc(t: ^Tree, l: Loader, file: ^File, parent: int, depth := 0) -> int {
	if file == nil || len(file.doc.nodes) == 0 {
		return -1
	}
	if depth > MAX_DEPTH {
		append(&t.notes, strings.concatenate({file.path, ": scenes instance each other too deep (a loop)"}))
		return -1
	}
	doc := &file.doc
	local := make([]int, len(doc.nodes), context.temp_allocator)
	root := -1
	for &n, i in doc.nodes {
		local[i] = -1
		p := parent
		if i > 0 {
			switch {
			case n.parent >= 0 && n.parent < i:
				p = local[n.parent]
			case n.parent_path != "":
				p = node_at(t, root, n.parent_path)
				if p < 0 {
					// Under a node inside a model kept whole (a bone, its
					// skeleton): on the model's node, the nearest there is.
					p = model_node_on_path(t, root, n.parent_path)
				}
			case:
				p = root
			}
			if p < 0 {
				append(&t.notes, strings.concatenate({file.path, ": ", n.name, " hangs under ", n.parent_path, ", which is not there (inside a model's own nodes, or removed)"}))
				continue
			}
		}
		index := -1
		instanced := n.instance.kind == .Ext || n.instance.kind == .Sub
		switch {
		case instanced:
			path := ext_path(file, n.instance)
			mf: ^File
			whole := true
			if is_model_path(path) && l.model != nil {
				mf, whole = l.model(l.data, path)
			}
			if is_model_path(path) && (whole || mf == nil) {
				index = add_node(t, n.name, "Node3D", p)
				t.nodes[index].model = path
				t.nodes[index].from = file.path
			} else if is_model_path(path) {
				// A still model: its nodes, so a scene's overrides of them apply.
				index = instantiate(t, l, mf, p, depth + 1)
				if index < 0 {
					continue
				}
				if n.name != "" {
					t.nodes[index].name = n.name
				}
			} else {
				sub: ^File
				if n.instance.kind == .Sub {
					// A PackedScene built into this file.
					append(&t.notes, strings.concatenate({file.path, ": ", n.name, " instances a scene built into the file, which is left out"}))
				} else if path != "" {
					sub = l.load(l.data, path)
				}
				if sub == nil {
					append(&t.notes, strings.concatenate({file.path, ": ", n.name, " instances ", path, ", which cannot be read"}))
					index = add_node(t, n.name, n.type != "" ? n.type : "Node3D", p)
					t.nodes[index].from = file.path
				} else {
					index = instantiate(t, l, sub, p, depth + 1)
					if index < 0 {
						continue
					}
					if n.name != "" {
						t.nodes[index].name = n.name
					}
				}
			}
		case i > 0 && n.type == "":
			// An override of a node an instanced scene made.
			index = child_named(t, p, n.name)
			if index < 0 {
				if t.nodes[p].model == "" {
					append(&t.notes, strings.concatenate({file.path, ": ", n.name, " overrides a node its instanced scene does not have"}))
				}
				continue
			}
		case:
			index = add_node(t, n.name, n.type != "" ? n.type : "Node", p)
			t.nodes[index].from = file.path
		}
		if i == 0 {
			root = index
		}
		local[i] = index
		node := &t.nodes[index]
		for pr in n.props {
			append(&node.props, Bound{pr.name, pr.value, file})
		}
	}
	return root
}

// The node of a model kept whole that a path goes into, -1 for none.
@(private)
model_node_on_path :: proc(t: ^Tree, root: int, path: string) -> int {
	at := path
	for {
		slash := strings.last_index_byte(at, '/')
		if slash < 0 {
			return -1
		}
		at = at[:slash]
		if i := node_at(t, root, at); i >= 0 {
			return t.nodes[i].model != "" ? i : -1
		}
	}
}

// Instances a whole scene file as a tree of its own.
instance_scene :: proc(l: Loader, file: ^File, allocator := context.allocator) -> (t: Tree, root: int) {
	context.allocator = allocator
	t.nodes = make([dynamic]Node)
	t.notes = make([dynamic]string)
	root = instantiate(&t, l, file, -1)
	return
}

// The node's transform in its parent, from the properties that set it:
// transform, or position, rotation (or rotation_degrees, quaternion,
// basis) and scale.
local_transform :: proc(n: ^Node) -> gd.Transform {
	t := gd.TRANSFORM_IDENTITY
	position: [3]f32
	rotation: quaternion128 = 1
	scale := [3]f32{1, 1, 1}
	order := 2
	parts := false
	for p in n.props {
		switch p.name {
		case "transform":
			if v, ok := gd.transform(p.value); ok {
				t = v
				parts = false
				q, s := decompose(v.basis)
				position, rotation, scale = v.origin, q, s
			}
		case "position", "translation":
			position = gd.vec3(p.value, position)
			parts = true
		case "rotation_order":
			order = int(gd.as_int(p.value, 2))
		case "rotation":
			rotation = euler(gd.vec3(p.value, {}), order)
			parts = true
		case "rotation_degrees":
			d := gd.vec3(p.value, {})
			rotation = euler({d.x * (3.14159265 / 180), d.y * (3.14159265 / 180), d.z * (3.14159265 / 180)}, order)
			parts = true
		case "quaternion":
			if p.value.kind == .Math && len(p.value.nums) >= 4 {
				rotation = quaternion(w = f32(p.value.nums[3]), x = f32(p.value.nums[0]), y = f32(p.value.nums[1]), z = f32(p.value.nums[2]))
				parts = true
			}
		case "basis":
			if v, ok := gd.transform(p.value); ok {
				rotation, scale = decompose(v.basis)
				parts = true
			}
		case "scale":
			scale = gd.vec3(p.value, scale)
			parts = true
		}
	}
	if parts {
		return from_model_transform({translation = position, rotation = rotation, scale = scale})
	}
	return t
}

// The node's transform from the tree's root.
world_transform :: proc(t: ^Tree, index: int) -> gd.Transform {
	w := local_transform(&t.nodes[index])
	for p := t.nodes[index].parent; p >= 0; p = t.nodes[p].parent {
		w = gd.transform_mul(local_transform(&t.nodes[p]), w)
	}
	return w
}
