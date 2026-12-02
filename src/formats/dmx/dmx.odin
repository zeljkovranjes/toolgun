// Valve DMX models in KeyValues2 text (<!-- dmx encoding keyvalues2 ... -->):
// the joint tree and the skinned meshes of a DmeModel, as the Citizen's head
// is shipped. Binary DMX and DMX animation clips are not read yet.
package dmx

import "core:strconv"
import "core:strings"

import "../model"

@(private)
Value :: union {
	string,
	[]string,
	^Element,
	[]^Element,
}

@(private)
Attribute :: struct {
	name:  string,
	type:  string,
	value: Value,
}

@(private)
Element :: struct {
	type:       string,
	id:         string,
	attributes: []Attribute,
}

@(private)
Reader :: struct {
	text:  string,
	at:    int,
	by_id: map[string]^Element,
}

read :: proc(text: string, allocator := context.allocator) -> (scene: model.Scene, error: string) {
	context.allocator = allocator
	if !strings.contains(text[:min(len(text), 200)], "keyvalues2") {
		return {}, "DMX: only KeyValues2 text DMX is read yet"
	}
	r := Reader {
		text  = text,
		by_id = make(map[string]^Element, 256, context.temp_allocator),
	}
	if end := strings.index(text, "-->"); end >= 0 {
		r.at = end + 3
	}
	roots := make([dynamic]^Element, context.temp_allocator)
	for {
		type, ok := token(&r)
		if !ok {
			break
		}
		append(&roots, read_element(&r, type))
	}
	if len(roots) == 0 {
		return {}, "DMX: no elements"
	}
	m := resolve(&r, get(roots[0], "model"))
	if m == nil {
		return {}, "DMX: no model"
	}
	return build(&r, roots[0], m), ""
}

// The next quoted string or bracket; ok false at the end.
@(private)
token :: proc(r: ^Reader) -> (s: string, ok: bool) {
	for r.at < len(r.text) {
		c := r.text[r.at]
		switch c {
		case '"':
			end := strings.index_byte(r.text[r.at + 1:], '"')
			if end < 0 {
				return "", false
			}
			s = r.text[r.at + 1:][:end]
			r.at += end + 2
			return s, true
		case '{', '}', '[', ']':
			r.at += 1
			return r.text[r.at - 1:r.at], true
		case '/':
			for r.at < len(r.text) && r.text[r.at] != '\n' {
				r.at += 1
			}
		case:
			r.at += 1
		}
	}
	return "", false
}

// An element's block after its type: "name" "type" value pairs up to "}".
@(private)
read_element :: proc(r: ^Reader, type: string) -> ^Element {
	e := new(Element)
	e.type = type
	token(r) // {
	attributes := make([dynamic]Attribute)
	for {
		name, ok := token(r)
		if !ok || name == "}" {
			break
		}
		kind, _ := token(r)
		a := Attribute {
			name = name,
			type = kind,
		}
		switch {
		case kind == "element_array":
			token(r) // [
			list := make([dynamic]^Element)
			for {
				t, more := token(r)
				if !more || t == "]" {
					break
				}
				if t == "element" {
					id, _ := token(r)
					append(&list, new_clone(Element{type = "ref", id = id}))
				} else {
					append(&list, read_element(r, t))
				}
			}
			a.value = list[:]
		case strings.has_suffix(kind, "_array"):
			token(r) // [
			list := make([dynamic]string)
			for {
				t, more := token(r)
				if !more || t == "]" {
					break
				}
				append(&list, t)
			}
			a.value = list[:]
		case kind == "element":
			id, _ := token(r)
			a.value = new_clone(Element{type = "ref", id = id})
		case is_value_type(kind):
			v, _ := token(r)
			a.value = v
			if name == "id" && kind == "elementid" {
				e.id = v
			}
		case:
			// An inline element: its type, then its block.
			a.value = read_element(r, kind)
		}
		append(&attributes, a)
	}
	e.attributes = attributes[:]
	if e.id != "" {
		r.by_id[e.id] = e
	}
	return e
}

@(private)
is_value_type :: proc(kind: string) -> bool {
	switch kind {
	case "elementid", "string", "int", "float", "bool", "vector2", "vector3", "vector4", "quaternion", "qangle", "matrix", "color", "time", "binary", "uint64", "uint8":
		return true
	}
	return false
}

@(private)
get :: proc(e: ^Element, name: string) -> Value {
	if e == nil {
		return nil
	}
	for a in e.attributes {
		if a.name == name {
			return a.value
		}
	}
	return nil
}

@(private)
resolve :: proc(r: ^Reader, v: Value) -> ^Element {
	e, _ := v.(^Element)
	if e != nil && e.type == "ref" {
		return r.by_id[e.id]
	}
	return e
}

@(private)
elements :: proc(r: ^Reader, v: Value) -> []^Element {
	list, _ := v.([]^Element)
	for &e in list {
		if e.type == "ref" {
			e = r.by_id[e.id]
		}
	}
	return list
}

@(private)
strings_of :: proc(v: Value) -> []string {
	list, _ := v.([]string)
	return list
}

@(private)
text_of :: proc(e: ^Element, name: string) -> string {
	s, _ := get(e, name).(string)
	return s
}

@(private)
floats :: proc(s: string, out: []f32) {
	rest := s
	i := 0
	for part in strings.fields_iterator(&rest) {
		if i < len(out) {
			out[i], _ = strconv.parse_f32(part)
			i += 1
		}
	}
}

@(private)
Building :: struct {
	r:        ^Reader,
	bones:    [dynamic]model.Bone,
	bone_of:  map[^Element]int,
	world:    [dynamic]model.Transform,
	shapes:   [dynamic]Shape,
}

@(private)
Shape :: struct {
	mesh:  ^Element,
	world: model.Transform,
	name:  string,
}

@(private)
build :: proc(r: ^Reader, root, m: ^Element) -> (scene: model.Scene) {
	b := Building {
		r       = r,
		bones   = make([dynamic]model.Bone),
		bone_of = make(map[^Element]int, 128, context.temp_allocator),
		world   = make([dynamic]model.Transform, context.temp_allocator),
		shapes  = make([dynamic]Shape, context.temp_allocator),
	}
	for c in elements(r, get(m, "children")) {
		visit(&b, c, -1, model.TRANSFORM_IDENTITY)
	}
	up := model.Up_Axis.Z
	if axis := resolve(r, get(root, "axisSystem")); axis != nil {
		n, _ := strconv.parse_int(text_of(axis, "upAxis"))
		up = n == 2 ? .Y : n == 1 ? .X : .Z
	}
	scene.skeleton = {
		bones   = b.bones[:],
		up_axis = up,
	}
	// jointIndices count in the model's joint list.
	joints := elements(r, get(m, "jointList"))
	joint_bone := make([]int, len(joints), context.temp_allocator)
	for j, i in joints {
		joint_bone[i] = b.bone_of[j] or_else -1
	}
	meshes := make([dynamic]model.Mesh)
	materials := make([dynamic]model.Material)
	for shape in b.shapes {
		if mesh, ok := read_mesh(r, shape, joint_bone, &materials); ok {
			append(&meshes, mesh)
		}
	}
	scene.meshes = meshes[:]
	scene.materials = materials[:]
	return
}

@(private)
visit :: proc(b: ^Building, e: ^Element, parent: int, parent_world: model.Transform) {
	if e == nil {
		return
	}
	local := model.TRANSFORM_IDENTITY
	if t := resolve(b.r, get(e, "transform")); t != nil {
		p: [3]f32
		q: [4]f32
		floats(text_of(t, "position"), p[:])
		floats(text_of(t, "orientation"), q[:])
		local.translation = p
		local.rotation = quaternion(x = q[0], y = q[1], z = q[2], w = q[3])
		if q == {} {
			local.rotation = 1
		}
	}
	world := parent >= 0 || parent_world != model.TRANSFORM_IDENTITY ? model.transform_mul(parent_world, local) : local
	if shape := resolve(b.r, get(e, "shape")); shape != nil && shape.type == "DmeMesh" {
		append(&b.shapes, Shape{mesh = shape, world = world, name = text_of(e, "name")})
		return
	}
	index := len(b.bones)
	append(&b.bones, model.Bone{name = strings.clone(text_of(e, "name")), parent = parent, rest = local})
	b.bone_of[e] = index
	for c in elements(b.r, get(e, "children")) {
		visit(b, c, index, world)
	}
}

@(private)
read_mesh :: proc(r: ^Reader, shape: Shape, joint_bone: []int, materials: ^[dynamic]model.Material) -> (mesh: model.Mesh, ok: bool) {
	state := resolve(r, get(shape.mesh, "bindState"))
	if state == nil {
		state = resolve(r, get(shape.mesh, "currentState"))
	}
	positions := strings_of(get(state, "position$0"))
	position_index := strings_of(get(state, "position$0Indices"))
	if len(positions) == 0 || len(position_index) == 0 {
		return {}, false
	}
	normals := strings_of(get(state, "normal$0"))
	normal_index := strings_of(get(state, "normal$0Indices"))
	uvs := strings_of(get(state, "texcoord$0"))
	uv_index := strings_of(get(state, "texcoord$0Indices"))
	// Older files say jointWeights/jointIndices, newer ones blendweights$0/blendindices$0.
	weights := strings_of(get(state, "jointWeights"))
	joint_list := strings_of(get(state, "jointIndices"))
	if len(weights) == 0 {
		weights = strings_of(get(state, "blendweights$0"))
		joint_list = strings_of(get(state, "blendindices$0"))
	}
	per_vertex, _ := strconv.parse_int(text_of(state, "jointCount"))

	corners := len(position_index)
	mesh.name = shape.name
	mesh.positions = make([][3]f32, corners)
	if len(normal_index) == corners {
		mesh.normals = make([][3]f32, corners)
	}
	if len(uv_index) == corners {
		mesh.uvs = make([][2]f32, corners)
	}
	skinned := per_vertex > 0 && len(weights) >= len(positions) * per_vertex
	if skinned {
		mesh.joints = make([][4]u16, corners)
		mesh.weights = make([][4]f32, corners)
	}
	for c in 0 ..< corners {
		pi, _ := strconv.parse_int(position_index[c])
		if pi < 0 || pi >= len(positions) {
			continue
		}
		p: [3]f32
		floats(positions[pi], p[:])
		mesh.positions[c] = model.transform_point(shape.world, p)
		if mesh.normals != nil {
			ni, _ := strconv.parse_int(normal_index[c])
			if ni >= 0 && ni < len(normals) {
				n: [3]f32
				floats(normals[ni], n[:])
				mesh.normals[c] = model.rotate(shape.world.rotation, n)
			}
		}
		if mesh.uvs != nil {
			ui, _ := strconv.parse_int(uv_index[c])
			if ui >= 0 && ui < len(uvs) {
				uv: [2]f32
				floats(uvs[ui], uv[:])
				mesh.uvs[c] = {uv.x, 1 - uv.y}
			}
		}
		if skinned {
			for k in 0 ..< min(per_vertex, 4) {
				w, _ := strconv.parse_f32(weights[pi * per_vertex + k])
				j, _ := strconv.parse_int(joint_list[pi * per_vertex + k])
				if w > 0 && j >= 0 && j < len(joint_bone) && joint_bone[j] >= 0 {
					mesh.joints[c][k] = u16(joint_bone[j])
					mesh.weights[c][k] = w
				}
			}
		}
	}
	// Faces: corner indices, each polygon ended by -1, fanned into triangles.
	indices := make([dynamic]u32)
	parts := make([dynamic]model.Mesh_Part)
	for set in elements(r, get(shape.mesh, "faceSets")) {
		material := -1
		if m := resolve(r, get(set, "material")); m != nil {
			name := text_of(m, "mtlName")
			for existing, i in materials {
				if existing.name == name {
					material = i
				}
			}
			if material < 0 {
				material = len(materials)
				append(materials, model.Material{name = strings.clone(base_name(name)), base_color = {1, 1, 1, 1}, texture = -1})
			}
		}
		first := len(indices)
		polygon := make([dynamic]u32, context.temp_allocator)
		for f in strings_of(get(set, "faces")) {
			k, _ := strconv.parse_int(f)
			if k < 0 {
				for t in 1 ..< len(polygon) - 1 {
					append(&indices, polygon[0], polygon[t], polygon[t + 1])
				}
				clear(&polygon)
			} else if k < corners {
				append(&polygon, u32(k))
			}
		}
		append(&parts, model.Mesh_Part{first = first, count = len(indices) - first, material = material})
	}
	mesh.indices = indices[:]
	mesh.parts = parts[:]
	return mesh, len(indices) > 0
}

// The last part of a material path: s&box names materials by file.
@(private)
base_name :: proc(path: string) -> string {
	name := path
	if i := strings.last_index_any(name, `/\`); i >= 0 {
		name = name[i + 1:]
	}
	if strings.has_suffix(name, ".vmat") {
		name = name[:len(name) - 5]
	}
	return name
}
