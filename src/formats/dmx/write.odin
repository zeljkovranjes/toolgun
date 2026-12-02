package dmx

import "core:hash"
import "core:math"
import "core:strconv"

import "../model"

// DMX writing, as s&box's resource compiler takes model and animation sources:
// KeyValues2 text (keyvalues2_noids) in the element layout of Valve's fbx2dmx,
// ported from humanoid-retargeter's DmxWriter and GltfModelDmxWriter. Element
// ids are derived from the file's name, so the same input gives the same file.

// A model DMX: the skeleton as a joint tree and each mesh as a skinned
// DmeMesh, one face set per part named by material_names[part.material]. The
// meshes are in the skeleton's rest pose and model space; the file declares the
// skeleton's up axis and keeps its units. Bones must carry no scale.
write_model :: proc(skeleton: model.Skeleton, meshes: []model.Mesh, material_names: []string, name: string, allocator := context.allocator) -> []byte {
	size := 4096 + len(skeleton.bones) * 400
	for m in meshes {
		size += len(m.positions) * 160 + len(m.indices) * 8
	}
	w := Emitter {
		out = make([dynamic]byte, 0, size, allocator),
	}
	n := len(skeleton.bones)
	model_id := element_id(name, "model")
	joint_ids := make([]Id, n, context.temp_allocator)
	for b, i in skeleton.bones {
		joint_ids[i] = element_id(name, "joint:", b.name)
	}
	dag_ids := make([]Id, len(meshes), context.temp_allocator)
	mesh_ids := make([]Id, len(meshes), context.temp_allocator)
	vertex_ids := make([]Id, len(meshes), context.temp_allocator)
	buffer: [24]byte
	for m, i in meshes {
		number := strconv.write_int(buffer[:], i64(i), 10)
		dag_ids[i] = element_id(name, "dag:", number, m.name)
		mesh_ids[i] = element_id(name, "mesh:", number, m.name)
		vertex_ids[i] = element_id(name, "vertices:", number, m.name)
	}

	raw(&w, HEADER)
	begin(&w, "DmElement")
	attribute(&w, "name", "string", "root")
	reference_attribute(&w, "model", model_id)
	reference_attribute(&w, "skeleton", model_id)
	end_top(&w)

	begin(&w, "DmeModel")
	id_attribute(&w, model_id)
	attribute(&w, "name", "string", name)
	joint_transform(&w, model.TRANSFORM_IDENTITY)
	attribute(&w, "visible", "bool", "1")
	children := make([dynamic]Id, 0, n + len(meshes), context.temp_allocator)
	for b, i in skeleton.bones {
		if b.parent < 0 {
			append(&children, joint_ids[i])
		}
	}
	append(&children, ..dag_ids)
	references(&w, "children", children[:])
	references(&w, "jointList", joint_ids)
	axis_system(&w, skeleton.up_axis)
	end_top(&w)

	for b, i in skeleton.bones {
		begin(&w, "DmeJoint")
		id_attribute(&w, joint_ids[i])
		attribute(&w, "name", "string", b.name)
		joint_transform(&w, b.rest)
		attribute(&w, "visible", "bool", "1")
		clear(&children)
		for c, k in skeleton.bones {
			if c.parent == i {
				append(&children, joint_ids[k])
			}
		}
		if len(children) > 0 {
			references(&w, "children", children[:])
		}
		end_top(&w)
	}

	for m, i in meshes {
		begin(&w, "DmeDag")
		id_attribute(&w, dag_ids[i])
		attribute(&w, "name", "string", m.name)
		joint_transform(&w, model.TRANSFORM_IDENTITY)
		reference_attribute(&w, "shape", mesh_ids[i])
		attribute(&w, "visible", "bool", "1")
		end_top(&w)

		begin(&w, "DmeMesh")
		id_attribute(&w, mesh_ids[i])
		attribute(&w, "name", "string", m.name)
		attribute(&w, "visible", "bool", "1")
		reference_attribute(&w, "currentState", vertex_ids[i])
		references(&w, "baseStates", vertex_ids[i:][:1])
		begin_array(&w, "faceSets", "element_array")
		for part, p in m.parts {
			material := part.material >= 0 && part.material < len(material_names) ? material_names[part.material] : "default"
			begin_item(&w, "DmeFaceSet")
			attribute(&w, "name", "string", material)
			begin_array(&w, "faces", "int_array")
			for t := part.first; t + 2 < part.first + part.count; t += 3 {
				for k in 0 ..< 3 {
					value_int(&w, int(m.indices[t + k]), false)
				}
				value_int(&w, -1, t + 3 >= part.first + part.count - 2)
			}
			end_array(&w)
			begin_inline(&w, "material", "DmeMaterial")
			attribute(&w, "name", "string", material)
			attribute(&w, "mtlName", "string", material)
			end_inline(&w)
			end_item(&w, p == len(m.parts) - 1)
		}
		end_array(&w)
		end_top(&w)

		vertices := len(m.positions)
		begin(&w, "DmeVertexData")
		id_attribute(&w, vertex_ids[i])
		attribute(&w, "name", "string", "bind")
		begin_array(&w, "vertexFormat", "string_array")
		formats := [?]string{"position$0", "normal$0", "texcoord$0", "blendweights$0", "blendindices$0"}
		for f, k in formats {
			value_text(&w, f, k == len(formats) - 1)
		}
		end_array(&w)
		attribute(&w, "jointCount", "int", "4")
		attribute(&w, "flipVCoordinates", "bool", "0")

		begin_array(&w, "position$0", "vector3_array")
		for &p, v in m.positions {
			value_floats(&w, p[:], v == vertices - 1)
		}
		end_array(&w)
		identity_indices(&w, "position$0Indices", vertices)

		normals := m.normals
		if len(normals) != vertices {
			normals = face_normals(m, context.temp_allocator)
		}
		begin_array(&w, "normal$0", "vector3_array")
		for &normal, v in normals {
			value_floats(&w, normal[:], v == vertices - 1)
		}
		end_array(&w)
		identity_indices(&w, "normal$0Indices", vertices)

		// The model's v grows downwards, as image rows do; a DMX's grows up.
		begin_array(&w, "texcoord$0", "vector2_array")
		for v in 0 ..< vertices {
			uv := len(m.uvs) == vertices ? m.uvs[v] : {}
			value_floats(&w, {uv.x, 1 - uv.y}, v == vertices - 1)
		}
		end_array(&w)
		identity_indices(&w, "texcoord$0Indices", vertices)

		// A mesh that is not skinned rides on the first bone.
		skinned := len(m.joints) == vertices && len(m.weights) == vertices
		begin_array(&w, "blendweights$0", "float_array")
		for v in 0 ..< vertices {
			weights := skinned ? normalized(m.weights[v]) : [4]f32{1, 0, 0, 0}
			for k in 0 ..< 4 {
				value_floats(&w, weights[k:][:1], v == vertices - 1 && k == 3)
			}
		}
		end_array(&w)
		begin_array(&w, "blendindices$0", "int_array")
		for v in 0 ..< vertices {
			for k in 0 ..< 4 {
				joint := skinned && m.weights[v][k] > 0 ? int(m.joints[v][k]) : 0
				value_int(&w, joint < n ? joint : 0, v == vertices - 1 && k == 3)
			}
		}
		end_array(&w)
		end_top(&w)
	}
	return w.out[:]
}

// An animation DMX of one clip on its skeleton: a position and an orientation
// channel per bone, a key per frame. Bones must carry no scale.
write_animation :: proc(skeleton: model.Skeleton, clip: model.Clip, name: string, allocator := context.allocator) -> []byte {
	n := len(skeleton.bones)
	frames := max(clip.frames, 1)
	w := Emitter {
		out = make([dynamic]byte, 0, 8192 + n * (2000 + frames * 70), allocator),
	}
	list_id := element_id(name, "animationList")
	joint_ids := make([]Id, n, context.temp_allocator)
	transform_ids := make([]Id, n, context.temp_allocator)
	for b, i in skeleton.bones {
		joint_ids[i] = element_id(name, "joint:", b.name)
		transform_ids[i] = element_id(name, "transform:", b.name)
	}
	fps := clip.fps > 0 ? clip.fps : 30

	raw(&w, HEADER)
	begin(&w, "DmElement")
	attribute(&w, "name", "string", "root")
	begin_inline(&w, "skeleton", "DmeModel")
	attribute(&w, "name", "string", name)
	begin_inline(&w, "transform", "DmeTransform")
	attribute(&w, "position", "vector3", "0 0 0")
	attribute(&w, "orientation", "quaternion", "0 0 0 1")
	end_inline(&w)
	attribute(&w, "shape", "element", "")
	attribute(&w, "visible", "bool", "1")
	roots := make([dynamic]Id, 0, 4, context.temp_allocator)
	for b, i in skeleton.bones {
		if b.parent < 0 {
			append(&roots, joint_ids[i])
		}
	}
	references(&w, "children", roots[:])
	references(&w, "jointList", joint_ids)
	begin_array(&w, "baseStates", "element_array")
	begin_item(&w, "DmeTransformList")
	attribute(&w, "name", "string", "bind")
	begin_array(&w, "transforms", "element_array")
	for &b, i in skeleton.bones {
		begin_item(&w, "DmeTransform")
		attribute(&w, "name", "string", b.name)
		floats_attribute(&w, "position", "vector3", b.rest.translation[:])
		rotation_attribute(&w, "orientation", b.rest.rotation)
		end_item(&w, i == n - 1)
	}
	end_array(&w)
	end_item(&w, true)
	end_array(&w)
	axis_system(&w, skeleton.up_axis)
	reference_attribute(&w, "animationList", list_id)
	end_inline(&w)
	reference_attribute(&w, "animationList", list_id)
	end_top(&w)

	begin(&w, "DmeAnimationList")
	id_attribute(&w, list_id)
	attribute(&w, "name", "string", "anim")
	begin_array(&w, "animations", "element_array")
	begin_item(&w, "DmeChannelsClip")
	attribute(&w, "name", "string", name)
	begin_inline(&w, "timeFrame", "DmeTimeFrame")
	attribute(&w, "start", "time", "0")
	floats_attribute(&w, "duration", "time", {f32(frames - 1) / fps})
	attribute(&w, "offset", "time", "0")
	attribute(&w, "scale", "float", "1")
	end_inline(&w)
	attribute(&w, "color", "color", "0 0 0 0")
	attribute(&w, "text", "string", "")
	attribute(&w, "mute", "bool", "0")
	begin_array(&w, "trackGroups", "element_array")
	end_array(&w)
	attribute(&w, "displayScale", "float", "1")
	begin_array(&w, "channels", "element_array")
	for b, i in skeleton.bones {
		channel(&w, b.name, transform_ids[i], clip, i, fps, true, false)
		channel(&w, b.name, transform_ids[i], clip, i, fps, false, i == n - 1)
	}
	end_array(&w)
	buffer: [24]byte
	attribute(&w, "frameRate", "int", strconv.write_int(buffer[:], i64(math.round(fps)), 10))
	end_item(&w, true)
	end_array(&w)
	end_top(&w)

	for &b, i in skeleton.bones {
		begin(&w, "DmeTransform")
		id_attribute(&w, transform_ids[i])
		attribute(&w, "name", "string", b.name)
		floats_attribute(&w, "position", "vector3", b.rest.translation[:])
		rotation_attribute(&w, "orientation", b.rest.rotation)
		end_top(&w)
	}
	kids := make([dynamic]Id, 0, 8, context.temp_allocator)
	for b, i in skeleton.bones {
		begin(&w, "DmeJoint")
		id_attribute(&w, joint_ids[i])
		attribute(&w, "name", "string", b.name)
		reference_attribute(&w, "transform", transform_ids[i])
		attribute(&w, "shape", "element", "")
		attribute(&w, "visible", "bool", "1")
		clear(&kids)
		for c, k in skeleton.bones {
			if c.parent == i {
				append(&kids, joint_ids[k])
			}
		}
		references(&w, "children", kids[:])
		end_top(&w)
	}
	return w.out[:]
}

@(private = "file")
HEADER :: "<!-- dmx encoding keyvalues2_noids 4 format model 22 -->"

// One bone's position or orientation channel, a key per frame; orientations
// stay on one hemisphere so the engine's interpolation between keys does not
// take the long way round.
@(private = "file")
channel :: proc(w: ^Emitter, bone: string, transform: Id, clip: model.Clip, index: int, fps: f32, position: bool, last: bool) {
	frames := max(clip.frames, 1)
	begin_item(w, "DmeChannel")
	name := [2]string{bone, position ? "_p" : "_o"}
	attribute_parts(w, "name", "string", name[:])
	attribute(w, "fromElement", "element", "")
	attribute(w, "fromAttribute", "string", "")
	attribute(w, "fromIndex", "int", "0")
	reference_attribute(w, "toElement", transform)
	attribute(w, "toAttribute", "string", position ? "position" : "orientation")
	attribute(w, "toIndex", "int", "0")
	attribute(w, "mode", "int", "3")
	log_name := position ? "vector3 log" : "quaternion log"
	begin_inline(w, "log", position ? "DmeVector3Log" : "DmeQuaternionLog")
	attribute(w, "name", "string", log_name)
	begin_array(w, "layers", "element_array")
	begin_item(w, position ? "DmeVector3LogLayer" : "DmeQuaternionLogLayer")
	attribute(w, "name", "string", log_name)
	begin_array(w, "times", "time_array")
	for f in 0 ..< frames {
		value_floats(w, {f32(f) / fps}, f == frames - 1)
	}
	end_array(w)
	begin_array(w, "curvetypes", "int_array")
	end_array(w)
	begin_array(w, "values", position ? "vector3_array" : "quaternion_array")
	previous: quaternion128 = 1
	for f in 0 ..< frames {
		o := min(f, clip.frames - 1) * clip.bone_count + index
		if position {
			p := clip.frames > 0 ? clip.translations[o] : {}
			value_floats(w, p[:], f == frames - 1)
		} else {
			q: quaternion128 = clip.frames > 0 ? clip.rotations[o] : 1
			if f > 0 && real(q) * real(previous) + imag(q) * imag(previous) + jmag(q) * jmag(previous) + kmag(q) * kmag(previous) < 0 {
				q = -q
			}
			previous = q
			value_floats(w, {imag(q), jmag(q), kmag(q), real(q)}, f == frames - 1)
		}
	}
	end_array(w)
	line(w, `"compressed" "binary" `)
	line(w, `"`)
	line(w, `"`)
	end_item(w, true)
	end_array(w)
	attribute(w, "curveinfo", "element", "")
	attribute(w, "usedefaultvalue", "bool", "0")
	attribute(w, "defaultvalue", position ? "vector3" : "quaternion", position ? "0 0 0" : "0 0 0 1")
	for axis in ([?]string{"bookmarksX", "bookmarksY", "bookmarksZ"}) {
		begin_array(w, axis, "time_array")
		end_array(w)
	}
	end_inline(w)
	end_item(w, last)
}

// Smooth normals from the triangles, for a mesh whose file had none.
@(private = "file")
face_normals :: proc(m: model.Mesh, allocator := context.allocator) -> [][3]f32 {
	out := make([][3]f32, len(m.positions), allocator)
	for t := 0; t + 2 < len(m.indices); t += 3 {
		a, b, c := m.indices[t], m.indices[t + 1], m.indices[t + 2]
		if int(max(a, b, c)) >= len(m.positions) {
			continue
		}
		pa, pb, pc := m.positions[a], m.positions[b], m.positions[c]
		e1, e2 := pb - pa, pc - pa
		normal := [3]f32{e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x}
		out[a] += normal
		out[b] += normal
		out[c] += normal
	}
	for &normal in out {
		length := math.sqrt(normal.x * normal.x + normal.y * normal.y + normal.z * normal.z)
		normal = length > 1e-12 ? normal / length : {0, 0, 1}
	}
	return out
}

// Weights that add up to one; none at all goes wholly to the first bone.
@(private = "file")
normalized :: proc(w: [4]f32) -> [4]f32 {
	clean := [4]f32{max(w.x, 0), max(w.y, 0), max(w.z, 0), max(w.w, 0)}
	total := clean.x + clean.y + clean.z + clean.w
	return total > 1e-8 ? clean / total : {1, 0, 0, 0}
}

// ---- the text ------------------------------------------------------------------

@(private = "file")
Id :: [36]byte

// A GUID-shaped id from a hash of the file's name and the element's path.
@(private = "file")
element_id :: proc(name: string, parts: ..string) -> (id: Id) {
	a := hash.fnv64a(transmute([]byte)name)
	b := hash.fnv64a(transmute([]byte)name, 0x84222325cbf29ce4)
	for p in parts {
		a = hash.fnv64a(transmute([]byte)p, a ~ 0x9e3779b97f4a7c15)
		b = hash.fnv64a(transmute([]byte)p, b)
	}
	digits := "0123456789abcdef"
	at := 0
	for k in 0 ..< 32 {
		if k == 8 || k == 12 || k == 16 || k == 20 {
			id[at] = '-'
			at += 1
		}
		word := k < 16 ? a : b
		id[at] = digits[(word >> uint(60 - (k % 16) * 4)) & 0xf]
		at += 1
	}
	return
}

@(private = "file")
Emitter :: struct {
	out:    [dynamic]byte,
	indent: int,
}

@(private = "file")
raw :: proc(w: ^Emitter, text: string) {
	append(&w.out, text)
	append(&w.out, "\r\n")
}

@(private = "file")
tabs :: proc(w: ^Emitter) {
	for _ in 0 ..< w.indent {
		append(&w.out, '\t')
	}
}

@(private = "file")
line :: proc(w: ^Emitter, text: string) {
	tabs(w)
	append(&w.out, text)
	append(&w.out, "\r\n")
}

// A string with what the text form cannot hold escaped.
@(private = "file")
quoted :: proc(w: ^Emitter, text: string) {
	append(&w.out, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"', '\\':
			append(&w.out, '\\', c)
		case '\r', '\n':
			append(&w.out, ' ')
		case:
			append(&w.out, c)
		}
	}
	append(&w.out, '"')
}

@(private = "file")
attribute :: proc(w: ^Emitter, name, type, value: string) {
	parts := [1]string{value}
	attribute_parts(w, name, type, parts[:])
}

@(private = "file")
attribute_parts :: proc(w: ^Emitter, name, type: string, value: []string) {
	tabs(w)
	quoted(w, name)
	append(&w.out, ' ')
	quoted(w, type)
	append(&w.out, ` "`)
	for v in value {
		append(&w.out, v)
	}
	append(&w.out, "\"\r\n")
}

@(private = "file")
id_attribute :: proc(w: ^Emitter, id: Id) {
	id := id
	attribute(w, "id", "elementid", string(id[:]))
}

@(private = "file")
reference_attribute :: proc(w: ^Emitter, name: string, id: Id) {
	id := id
	attribute(w, name, "element", string(id[:]))
}

@(private = "file")
floats_attribute :: proc(w: ^Emitter, name, type: string, values: []f32) {
	tabs(w)
	quoted(w, name)
	append(&w.out, ' ')
	quoted(w, type)
	append(&w.out, ` "`)
	numbers(w, values)
	append(&w.out, "\"\r\n")
}

@(private = "file")
rotation_attribute :: proc(w: ^Emitter, name: string, q: quaternion128) {
	floats_attribute(w, name, "quaternion", {imag(q), jmag(q), kmag(q), real(q)})
}

@(private = "file")
joint_transform :: proc(w: ^Emitter, transform: model.Transform) {
	t := transform
	begin_inline(w, "transform", "DmeTransform")
	attribute(w, "name", "string", "transform")
	floats_attribute(w, "position", "vector3", t.translation[:])
	rotation_attribute(w, "orientation", t.rotation)
	attribute(w, "scale", "float", "1")
	end_inline(w)
}

@(private = "file")
axis_system :: proc(w: ^Emitter, up: model.Up_Axis) {
	letter, code := "Z", "3"
	switch up {
	case .Y:
		letter, code = "Y", "2"
	case .X:
		letter, code = "X", "1"
	case .Z:
	}
	attribute(w, "upAxis", "string", letter)
	begin_inline(w, "axisSystem", "DmeAxisSystem")
	attribute(w, "upAxis", "int", code)
	attribute(w, "forwardParity", "int", "2")
	attribute(w, "coordSys", "int", "0")
	end_inline(w)
}

@(private = "file")
references :: proc(w: ^Emitter, name: string, ids: []Id) {
	begin_array(w, name, "element_array")
	for &id, i in ids {
		tabs(w)
		append(&w.out, `"element" "`)
		append(&w.out, ..id[:])
		append(&w.out, i == len(ids) - 1 ? "\"\r\n" : "\",\r\n")
	}
	end_array(w)
}

@(private = "file")
begin :: proc(w: ^Emitter, type: string) {
	tabs(w)
	quoted(w, type)
	append(&w.out, "\r\n")
	line(w, "{")
	w.indent += 1
}

@(private = "file")
end_top :: proc(w: ^Emitter) {
	w.indent -= 1
	line(w, "}")
	append(&w.out, "\r\n")
}

@(private = "file")
begin_inline :: proc(w: ^Emitter, name, type: string) {
	tabs(w)
	quoted(w, name)
	append(&w.out, ' ')
	quoted(w, type)
	append(&w.out, "\r\n")
	line(w, "{")
	w.indent += 1
}

@(private = "file")
end_inline :: proc(w: ^Emitter) {
	w.indent -= 1
	line(w, "}")
}

@(private = "file")
begin_item :: proc(w: ^Emitter, type: string) {
	begin(w, type)
}

@(private = "file")
end_item :: proc(w: ^Emitter, last: bool) {
	w.indent -= 1
	line(w, last ? "}" : "},")
}

@(private = "file")
begin_array :: proc(w: ^Emitter, name, type: string) {
	tabs(w)
	quoted(w, name)
	append(&w.out, ' ')
	quoted(w, type)
	append(&w.out, " \r\n")
	line(w, "[")
	w.indent += 1
}

@(private = "file")
end_array :: proc(w: ^Emitter) {
	w.indent -= 1
	line(w, "]")
}

@(private = "file")
value_text :: proc(w: ^Emitter, text: string, last: bool) {
	tabs(w)
	quoted(w, text)
	append(&w.out, last ? "\r\n" : ",\r\n")
}

@(private = "file")
value_int :: proc(w: ^Emitter, v: int, last: bool) {
	buffer: [24]byte
	tabs(w)
	append(&w.out, '"')
	append(&w.out, strconv.write_int(buffer[:], i64(v), 10))
	append(&w.out, last ? "\"\r\n" : "\",\r\n")
}

@(private = "file")
value_floats :: proc(w: ^Emitter, values: []f32, last: bool) {
	tabs(w)
	append(&w.out, '"')
	numbers(w, values)
	append(&w.out, last ? "\"\r\n" : "\",\r\n")
}

@(private = "file")
identity_indices :: proc(w: ^Emitter, name: string, count: int) {
	begin_array(w, name, "int_array")
	for i in 0 ..< count {
		value_int(w, i, i == count - 1)
	}
	end_array(w)
}

// Numbers apart by spaces, in the shortest form that reads back the same, never
// with an exponent; specks below a nanounit are 0.
@(private = "file")
numbers :: proc(w: ^Emitter, values: []f32) {
	buffer: [64]byte
	for v, i in values {
		if i > 0 {
			append(&w.out, ' ')
		}
		if abs(v) < 1e-9 || math.is_nan(v) || math.is_inf(v) {
			append(&w.out, '0')
			continue
		}
		append(&w.out, strconv.write_float(buffer[:], f64(v), 'f', -1, 32, {}))
	}
}
