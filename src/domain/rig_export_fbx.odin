// FBX export: the canonical mesh parts with their materials, the bones as
// limb nodes and explicit skin clusters with bind transforms, binary 7400,
// Y up, centimetres (Export/FbxExporter.cs, FbxMaterialWriter.cs).
package domain

import "core:c/libc"
import "base:runtime"
import "core:math"
import "core:strings"

import "../formats/fbx"
import "../formats/model"

// A node under construction.
@(private = "file")
Builder :: struct {
	name:     string,
	props:    [dynamic]fbx.Prop,
	children: [dynamic]^Builder,
}

@(private = "file")
Prop_Value :: union {
	bool,
	i32,
	i64,
	f32,
	f64,
	string,
	[]f32,
	[]f64,
	[]i32,
	[]i64,
	[]byte,
}

@(private = "file")
node :: proc(name: string, values: ..Prop_Value) -> ^Builder {
	b := new(Builder)
	b.name = name
	b.props = make([dynamic]fbx.Prop, 0, len(values))
	b.children = make([dynamic]^Builder, 0, 4)
	for v in values {
		append(&b.props, prop(v))
	}
	return b
}

@(private = "file")
node_prop :: proc(name: string, p: fbx.Prop) -> ^Builder {
	b := new(Builder)
	b.name = name
	b.props = make([dynamic]fbx.Prop, 1, 1)
	b.props[0] = p
	b.children = make([dynamic]^Builder, 0, 0)
	return b
}

@(private = "file")
prop :: proc(v: Prop_Value) -> fbx.Prop {
	switch x in v {
	case bool:
		return fbx.make_bool(x)
	case i32:
		return fbx.make_i32(x)
	case i64:
		return fbx.make_i64(x)
	case f32:
		return fbx.make_f32(x)
	case f64:
		return fbx.make_f64(x)
	case string:
		return fbx.make_string(x)
	case []f32:
		return fbx.make_f32s(x)
	case []f64:
		return fbx.make_f64s(x)
	case []i32:
		return fbx.make_i32s(x)
	case []i64:
		return fbx.make_i64s(x)
	case []byte:
		return fbx.make_raw(x)
	}
	return {}
}

@(private = "file")
add :: proc(parent: ^Builder, children: ..^Builder) {
	append(&parent.children, ..children)
}

// Binary FBX stores Name NUL SOH Class, not the ASCII Class::Name spelling.
@(private = "file")
fbx_object_name :: proc(name, class: string) -> string {
	return strings.concatenate({name, "\x00\x01", class})
}

// Blender checks both the type and subtype of the global numeric properties.
@(private = "file")
p70 :: proc(name, type: string, values: ..Prop_Value) -> ^Builder {
	subtype := type == "int" ? "Integer" : type == "double" ? "Number" : ""
	b := node("P", name, type, subtype, "A")
	for v in values {
		append(&b.props, prop(v))
	}
	return b
}

@(private = "file")
p70_typed :: proc(name, type, subtype, flags: string, values: ..Prop_Value) -> ^Builder {
	b := node("P", name, type, subtype, flags)
	for v in values {
		append(&b.props, prop(v))
	}
	return b
}

@(private = "file")
finish :: proc(b: ^Builder) -> fbx.Node {
	children := make([]fbx.Node, len(b.children))
	for c, i in b.children {
		children[i] = finish(c)
	}
	return {name = b.name, props = b.props[:], children = children}
}

// System.Numerics' Matrix4x4, row-major with row vectors.
Rig_Matrix :: [16]f32

rig_matrix_from :: proc "contextless" (q: quaternion128, t: [3]f32) -> (m: Rig_Matrix) {
	xx, yy, zz := q.x * q.x, q.y * q.y, q.z * q.z
	xy, wz, xz, wy, yz, wx := q.x * q.y, q.z * q.w, q.z * q.x, q.y * q.w, q.y * q.z, q.x * q.w
	m[0] = 1 - 2 * (yy + zz)
	m[1] = 2 * (xy + wz)
	m[2] = 2 * (xz - wy)
	m[4] = 2 * (xy - wz)
	m[5] = 1 - 2 * (zz + xx)
	m[6] = 2 * (yz + wx)
	m[8] = 2 * (xz + wy)
	m[9] = 2 * (yz - wx)
	m[10] = 1 - 2 * (yy + xx)
	m[12], m[13], m[14], m[15] = t.x, t.y, t.z, 1
	return
}

rig_matrix_mul :: proc "contextless" (a, b: Rig_Matrix) -> (m: Rig_Matrix) {
	for r in 0 ..< 4 {
		for c in 0 ..< 4 {
			m[r * 4 + c] = a[r * 4] * b[c] + a[r * 4 + 1] * b[4 + c] + a[r * 4 + 2] * b[8 + c] + a[r * 4 + 3] * b[12 + c]
		}
	}
	return
}

// The inverse of a rigid frame: the rotation transposed, the translation undone.
rig_matrix_rigid_inverse :: proc "contextless" (a: Rig_Matrix) -> (m: Rig_Matrix) {
	for r in 0 ..< 3 {
		for c in 0 ..< 3 {
			m[r * 4 + c] = a[c * 4 + r]
		}
	}
	for c in 0 ..< 3 {
		m[12 + c] = -(a[12] * m[c] + a[13] * m[4 + c] + a[14] * m[8 + c])
	}
	m[15] = 1
	return
}

@(private = "file")
doubles :: proc(m: Rig_Matrix) -> []f64 {
	out := make([]f64, 16)
	for v, i in m {
		out[i] = f64(v)
	}
	return out
}

// FbxExporter.Euler: XYZ degrees of a matrix's rotation.
@(private = "file")
euler :: proc(m: Rig_Matrix) -> [3]f32 {
	y := libc.asin(rig_clamp(-m[2], -1, 1))
	x, z: f32
	if abs(libc.cos(y)) > 1e-6 {
		x = libc.atan2(m[6], m[10])
		z = libc.atan2(m[1], m[0])
	} else {
		x = libc.atan2(-m[9], m[5])
		z = 0
	}
	return [3]f32{x, y, z} * (180 / math.PI)
}

@(private = "file")
unwrap_degrees :: proc(angle, prev: f64) -> f64 {
	delta := angle - prev
	delta -= math.round(delta / 360.0) * 360.0
	return prev + delta
}

// XYZ degrees from a unit quaternion, choosing the branch and 360-degree turn
// closest to prev so interpolated curves avoid wrap and gimbal flips.
@(private = "file")
euler_from_quat :: proc(q: quaternion128, prev: Maybe([3]f64)) -> [3]f64 {
	qx, qy, qz, qw := f64(q.x), f64(q.y), f64(q.z), f64(q.w)
	inv := 1.0 / math.sqrt(qx * qx + qy * qy + qz * qz + qw * qw)
	qx *= inv
	qy *= inv
	qz *= inv
	qw *= inv
	xx, yy, zz := qx * qx, qy * qy, qz * qz
	xy, wz, xz, wy, yz, wx := qx * qy, qz * qw, qz * qx, qy * qw, qy * qz, qx * qw
	m0 := 1.0 - 2.0 * (yy + zz)
	m1 := 2.0 * (xy + wz)
	m2 := 2.0 * (xz - wy)
	m5 := 1.0 - 2.0 * (zz + xx)
	m6 := 2.0 * (yz + wx)
	m9 := 2.0 * (yz - wx)
	m10 := 1.0 - 2.0 * (yy + xx)

	y0 := math.asin(clamp(-m2, -1.0, 1.0))
	if abs(math.cos(y0)) > 1e-6 {
		x0 := math.atan2(m6, m10) * math.DEG_PER_RAD
		y0_deg := y0 * math.DEG_PER_RAD
		z0 := math.atan2(m1, m0) * math.DEG_PER_RAD
		p, has_prev := prev.?
		if !has_prev {
			return {x0, y0_deg, z0}
		}
		a := [3]f64{unwrap_degrees(x0, p.x), unwrap_degrees(y0_deg, p.y), unwrap_degrees(z0, p.z)}
		b := [3]f64{unwrap_degrees(x0 + 180.0, p.x), unwrap_degrees(180.0 - y0_deg, p.y), unwrap_degrees(z0 + 180.0, p.z)}
		da := a - p
		db := b - p
		if da.x * da.x + da.y * da.y + da.z * da.z <= db.x * db.x + db.y * db.y + db.z * db.z {
			return a
		}
		return b
	}
	y_deg := m2 < 0 ? 90.0 : -90.0
	locked := math.atan2(-m9, m5) * math.DEG_PER_RAD
	p, has_prev := prev.?
	if !has_prev {
		return {locked, y_deg, 0}
	}
	z := p.z
	x := m2 < 0 ? locked + z : locked - z
	return {unwrap_degrees(x, p.x), unwrap_degrees(y_deg, p.y), z}
}

@(private = "file")
Fbx_Document :: struct {
	root:                ^Builder,
	settings_properties: ^Builder,
	objects:             ^Builder,
	connections:         ^Builder,
	next:                i64,
	// Each mesh's blend shape channels, by morph.
	morph_ids:           [][]i64,
}

@(private = "file")
fbx_document_new :: proc(z_up := false) -> (doc: Fbx_Document) {
	doc.root = node("")
	header := node("FBXHeaderExtension")
	add(header, node("FBXHeaderVersion", i32(1003)), node("FBXVersion", i32(7400)), node("Creator", "Humanoid Rigger"))
	add(doc.root, header)
	settings := node("GlobalSettings")
	doc.settings_properties = node("Properties70")
	add(doc.settings_properties, p70("UpAxis", "int", i32(z_up ? 2 : 1)), p70("UpAxisSign", "int", i32(1)), p70("FrontAxis", "int", i32(z_up ? 1 : 2)), p70("FrontAxisSign", "int", i32(z_up ? -1 : 1)), p70("CoordAxis", "int", i32(0)), p70("CoordAxisSign", "int", i32(1)), p70("UnitScaleFactor", "double", f64(1)))
	add(settings, doc.settings_properties)
	add(doc.root, settings)
	doc.objects = node("Objects")
	doc.connections = node("Connections")
	add(doc.root, doc.objects, doc.connections)
	doc.next = 100
	return
}

@(private = "file")
fbx_next_id :: proc(doc: ^Fbx_Document) -> i64 {
	doc.next += 1
	return doc.next - 1
}

@(private = "file")
fbx_connect :: proc(doc: ^Fbx_Document, child, parent: i64) {
	add(doc.connections, node("C", "OO", child, parent))
}

@(private = "file")
fbx_connect_prop :: proc(doc: ^Fbx_Document, child, parent: i64, property: string) {
	add(doc.connections, node("C", "OP", child, parent, property))
}

@(private = "file")
fbx_add_armature :: proc(doc: ^Fbx_Document, bones: []$Bone) -> i64 {
	// The skeleton has its own where all its bones hang from what is none, and
	// a bone of that name is the armature then: of two nodes of one name a
	// reader takes the wrong one.
	held := true
	for b in bones {
		if b.name == "Armature" {
			return 0
		}
		held &&= b.parent >= 0 || b.holder
	}
	if held && len(bones) > 0 {
		return 0
	}
	container := fbx_next_id(doc)
	armature := node("Model", container, "Armature\x00\x01Model", "Null")
	add(armature, node("Version", i32(232)), node("Properties70"))
	add(doc.objects, armature)
	fbx_connect(doc, container, 0)
	return container
}

@(private = "file")
fbx_add_limb_node :: proc(doc: ^Fbx_Document, bone_id, parent_id: i64, name: string, translation, rotation_deg, scaling: [3]f64, holder: bool) {
	m := node("Model", bone_id, fbx_object_name(name, "Model"), holder ? "Null" : "LimbNode")
	props := node("Properties70")
	add(props, p70("Lcl Translation", "Lcl Translation", translation.x, translation.y, translation.z), p70("Lcl Rotation", "Lcl Rotation", rotation_deg.x, rotation_deg.y, rotation_deg.z), p70("Lcl Scaling", "Lcl Scaling", scaling.x, scaling.y, scaling.z))
	add(m, node("Version", i32(232)), props, node("Shading", true), node("Culling", "CullingOff"))
	add(doc.objects, m)
	fbx_connect(doc, bone_id, parent_id)
	if holder {
		return
	}
	attribute_id := fbx_next_id(doc)
	attribute := node("NodeAttribute", attribute_id, fbx_object_name(name, "NodeAttribute"), "LimbNode")
	add(attribute, node("TypeFlags", "Skeleton"))
	add(doc.objects, attribute)
	fbx_connect(doc, attribute_id, bone_id)
}

// FbxExporter.Write: rig nil writes the mesh alone. materials must keep the
// character's slot order (portable paths for the texture links). z_up says that
// they were turned by rig_z_up.
rig_export_fbx :: proc(character: ^Rig_Character, rig: ^Rig_Generated, materials: []Rig_Source_Material, allocator := context.allocator, z_up := false) -> (data: []byte, error: string) {
	if message := rig_character_validate(character); message != "" {
		return nil, message
	}
	if len(materials) != len(character.materials) {
		return nil, "Export materials must retain the source slot order."
	}
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	context.allocator = runtime.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	doc := fbx_document_new(z_up)
	fbx_add_mesh(&doc, character, rig, materials, nil)
	return fbx.write(finish(doc.root), allocator)
}

// With a take, the animated limbs already exist. Bind the clusters and pose
// to those exact model IDs rather than emitting a second armature.
@(private = "file")
fbx_add_mesh :: proc(doc: ^Fbx_Document, character: ^Rig_Character, rig: ^Rig_Generated, materials: []Rig_Source_Material, animated_ids: []i64) {
	objects := doc.objects

	// Materials and their textures (FbxMaterialWriter.Write).
	uv_name :: proc(set: model.UV_Set, index: int) -> string {
		if set.name != "" {
			return set.name
		}
		buffer: [24]byte
		return index == 0 ? "UVMap" : strings.concatenate({"UVMap", itoa(buffer[:], index)})
	}
	material_ids := make([]i64, len(materials))
	for m, i in materials {
		material_ids[i] = fbx_next_id(doc)
		material := node("Material", material_ids[i], fbx_object_name(m.name, "Material"), "")
		props := node("Properties70")
		tint := m.color_factor.? or_else {1, 1, 1}
		add(props, p70("DiffuseColor", "Color", f64(tint.x), f64(tint.y), f64(tint.z)), p70("DiffuseFactor", "Number", f64(1)))
		if m.authored_pbr || m.authored_emission {
			add(props, p70("EmissiveColor", "Color", f64(m.emissive_factor.x), f64(m.emissive_factor.y), f64(m.emissive_factor.z)), p70("EmissiveFactor", "Number", f64(m.emissive_strength)))
		}
		add(material, node("Version", i32(102)), node("ShadingModel", "phong"), node("MultiLayer", i32(0)), props)
		add(objects, material)
		channels := [model.Texture_Slot]struct {
			channel, path: string,
		}{
			.Color = {"DiffuseColor", m.color_texture},
			.Normal = {"NormalMap", m.normal_texture},
			.Roughness = {"Roughness", m.roughness_texture},
			.Metalness = {"Metalness", m.metalness_texture},
			.Occlusion = {"AmbientColor", m.occlusion_texture},
			.Emission = {"EmissiveColor", m.emissive_texture},
			.Opacity = {"TransparentColor", m.opacity_texture},
		}
		packed := m.color_texture != "" && strings.equal_fold(m.opacity_texture, m.color_texture) && m.texture_uv[.Color] == m.texture_uv[.Opacity]
		for c, slot in channels {
			if c.path == "" || slot == .Opacity && packed {
				continue
			}
			relative, _ := strings.replace_all(c.path, "\\", "/")
			texture_id := fbx_next_id(doc)
			video_id := fbx_next_id(doc)
			buffer: [24]byte
			name := strings.concatenate({itoa(buffer[:], i), "_", c.channel})
			video_name := fbx_object_name(name, "Video")
			video := node("Video", video_id, video_name, "Clip")
			add(video, node("Type", "Clip"), node("Filename", relative), node("RelativeFilename", relative))
			for e in character.embedded_textures {
				if e.name == relative {
					add(video, node("Content", e.data))
					break
				}
			}
			add(objects, video)
			texture_name := fbx_object_name(name, "Texture")
			texture := node("Texture", texture_id, texture_name, "")
			add(texture, node("Type", "TextureVideoClip"), node("Version", i32(202)), node("TextureName", texture_name), node("Media", video_name), node("FileName", relative), node("RelativeFilename", relative), node("ModelUVTranslation", f64(0), f64(0)), node("ModelUVScaling", f64(1), f64(1)), node("Texture_Alpha_Source", "None"))
			if set := m.texture_uv[slot]; set > 0 {
				for part in character.meshes {
					if set >= len(part.uv_sets) {
						continue
					}
					used := false
					for material_index in part.triangle_materials {
						if int(material_index) == i {
							used = true
							break
						}
					}
					if used {
						properties := node("Properties70")
						add(properties, p70("UVSet", "KString", uv_name(part.uv_sets[set], set)))
						add(texture, properties)
						break
					}
				}
			}
			add(objects, texture)
			fbx_connect(doc, video_id, texture_id)
			fbx_connect_prop(doc, texture_id, material_ids[i], c.channel)
			// Reuse the colour texture for its alpha, not a second copy
			// that importers can mistake for a separate greyscale map.
			if slot == .Color && (packed || (m.alpha_test || m.translucent) && m.opacity_texture == "") {
				fbx_connect_prop(doc, texture_id, material_ids[i], "TransparentColor")
			}
		}
	}

	bones: []Rig_Bone
	if rig != nil {
		bones = rig.bones
	}
	container: i64
	bone_ids := animated_ids
	if animated_ids == nil {
		container = fbx_add_armature(doc, bones)
		bone_ids = make([]i64, len(bones))
		for _, i in bones {
			bone_ids[i] = fbx_next_id(doc)
		}
	}
	bind := make([]Rig_Matrix, len(bones))
	for b, i in bones {
		bind[i] = rig_matrix_from(b.rotation, b.position)
	}
	pose := node("Pose", fbx_next_id(doc), "BindPose\x00\x01Pose", "BindPose")
	add(pose, node("Type", "BindPose"), node("Version", i32(100)))
	pose_nodes := make([dynamic]^Builder, 0, len(bones) + len(character.meshes))
	doc.morph_ids = make([][]i64, len(character.meshes))
	for b, i in bones {
		if animated_ids == nil {
			local := bind[i]
			if b.parent >= 0 {
				local = rig_matrix_mul(local, rig_matrix_rigid_inverse(bind[b.parent]))
			}
			e := euler(local)
			fbx_add_limb_node(doc, bone_ids[i], b.parent < 0 ? container : bone_ids[b.parent], b.name, {f64(local[12]), f64(local[13]), f64(local[14])}, {f64(e.x), f64(e.y), f64(e.z)}, {1, 1, 1}, b.holder)
		}
		pn := node("PoseNode")
		add(pn, node("Node", bone_ids[i]), node("Matrix", doubles(bind[i])))
		append(&pose_nodes, pn)
	}
	for mesh, part in character.meshes {
		model_id, geometry_id := fbx_next_id(doc), fbx_next_id(doc)
		double_sided := false
		for i in mesh.triangle_materials {
			double_sided ||= i >= 0 && materials[i].double_sided
		}
		model := node("Model", model_id, fbx_object_name(mesh.name, "Model"), "Mesh")
		add(model, node("Version", i32(232)), node("Properties70"), node("Shading", true), node("Culling", double_sided ? "CullingOff" : "CullingOn"))
		add(objects, model)
		fbx_connect(doc, model_id, 0)
		geometry := node("Geometry", geometry_id, fbx_object_name(mesh.name, "Geometry"), "Mesh")
		vertices := make([]f64, len(mesh.vertices) * 3)
		for p, i in mesh.vertices {
			vertices[i * 3], vertices[i * 3 + 1], vertices[i * 3 + 2] = f64(p.x), f64(p.y), f64(p.z)
		}
		triangles := make([]i32, len(mesh.triangles))
		copy(triangles, mesh.triangles)
		for t := 2; t < len(triangles); t += 3 {
			triangles[t] = ~triangles[t]
		}
		add(geometry, node("GeometryVersion", i32(124)), node("Vertices", vertices), node("PolygonVertexIndex", triangles))
		normals := make([]f64, len(mesh.triangles) * 3)
		for t := 0; t + 2 < len(mesh.triangles); t += 3 {
			a, b, c := mesh.vertices[mesh.triangles[t]], mesh.vertices[mesh.triangles[t + 1]], mesh.vertices[mesh.triangles[t + 2]]
			normal := rig_cross(b - a, c - a)
			normal = rig_length_sq(normal) > 1e-12 ? rig_normalize(normal) : {0, 1, 0}
			for j in 0 ..< 3 {
				n := len(mesh.corner_normals) > 0 ? mesh.corner_normals[t + j] : normal
				normals[(t + j) * 3], normals[(t + j) * 3 + 1], normals[(t + j) * 3 + 2] = f64(n.x), f64(n.y), f64(n.z)
			}
		}
		layer_normals := node("LayerElementNormal", i32(0))
		add(layer_normals, node("Version", i32(101)), node("Name", ""), node("MappingInformationType", "ByPolygonVertex"), node("ReferenceInformationType", "Direct"), node("Normals", normals))
		add(geometry, layer_normals)
		layer := node("Layer", i32(0))
		element := node("LayerElement")
		add(element, node("Type", "LayerElementNormal"), node("TypedIndex", i32(0)))
		add(layer, node("Version", i32(100)), element)
		for set, index in mesh.uv_sets {
			uvs := make([]f64, len(set.values) * 2)
			for uv, i in set.values {
				uvs[i * 2], uvs[i * 2 + 1] = f64(uv.x), f64(uv.y)
			}
			uv := node("LayerElementUV", i32(index))
			add(uv, node("Version", i32(101)), node("Name", uv_name(set, index)), node("MappingInformationType", "ByPolygonVertex"), node("ReferenceInformationType", "Direct"), node("UV", uvs))
			add(geometry, uv)
		}
		uv_link :: proc(index: int) -> ^Builder {
			entry := node("LayerElement")
			add(entry, node("Type", "LayerElementUV"), node("TypedIndex", i32(index)))
			return entry
		}
		if len(mesh.uv_sets) > 0 {
			add(layer, uv_link(0))
		}
		// FbxMaterialWriter.Bind: the slots this mesh uses, by polygon.
		if len(mesh.triangle_materials) > 0 {
			slots := make([dynamic]i32, 0, 4)
			for i in mesh.triangle_materials {
				if i < 0 {
					continue
				}
				found := false
				for s in slots {
					found ||= s == i
				}
				if !found {
					append(&slots, i)
				}
			}
			for index in slots {
				fbx_connect(doc, material_ids[index], model_id)
			}
			per_polygon := make([]i32, len(mesh.triangle_materials))
			for i, t in mesh.triangle_materials {
				per_polygon[t] = -1
				for s, k in slots {
					if s == i {
						per_polygon[t] = i32(k)
					}
				}
			}
			material := node("LayerElementMaterial", i32(0))
			add(material, node("Version", i32(101)), node("Name", ""), node("MappingInformationType", "ByPolygon"), node("ReferenceInformationType", "IndexToDirect"), node("Materials", per_polygon))
			add(geometry, material)
			entry := node("LayerElement")
			add(entry, node("Type", "LayerElementMaterial"), node("TypedIndex", i32(0)))
			add(layer, entry)
		}
		if len(mesh.corner_colors) > 0 {
			values := make([]f64, len(mesh.corner_colors) * 4)
			for c, i in mesh.corner_colors {
				values[i * 4], values[i * 4 + 1], values[i * 4 + 2], values[i * 4 + 3] = f64(c.x), f64(c.y), f64(c.z), f64(c.w)
			}
			colors := node("LayerElementColor", i32(0))
			add(colors, node("Version", i32(101)), node("Name", "Color"), node("MappingInformationType", "ByPolygonVertex"), node("ReferenceInformationType", "Direct"), node("Colors", values))
			add(geometry, colors)
			color_element := node("LayerElement")
			add(color_element, node("Type", "LayerElementColor"), node("TypedIndex", i32(0)))
			add(layer, color_element)
		}
		add(geometry, layer)
		for index in 1 ..< len(mesh.uv_sets) {
			extra := node("Layer", i32(index))
			add(extra, node("Version", i32(100)), uv_link(index))
			add(geometry, extra)
		}
		add(objects, geometry)
		fbx_connect(doc, geometry_id, model_id)
		// Blend shapes deform the mesh before skinning, including on bare
		// mesh exports. Each channel starts neutral and has one 100% target.
		if len(mesh.morphs) > 0 {
			blend_id := fbx_next_id(doc)
			blend := node("Deformer", blend_id, fbx_object_name(mesh.name, "Deformer"), "BlendShape")
			add(blend, node("Version", i32(100)))
			add(objects, blend)
			fbx_connect(doc, blend_id, geometry_id)
			// node copies its arrays; reuse the sparse buffers for every key.
			indexes := make([dynamic]i32)
			offsets := make([dynamic]f64)
			turns := make([dynamic]f64)
			doc.morph_ids[part] = make([]i64, len(mesh.morphs))
			for morph, m in mesh.morphs {
				clear(&indexes)
				clear(&offsets)
				clear(&turns)
				has_normals := len(morph.normal_deltas) > 0
				for d, point in morph.deltas {
					dn := has_normals ? morph.normal_deltas[point] : [3]f32{}
					if d == {} && dn == {} {
						continue
					}
					append(&indexes, i32(point))
					append(&offsets, f64(d.x), f64(d.y), f64(d.z))
					if has_normals {
						append(&turns, f64(dn.x), f64(dn.y), f64(dn.z))
					}
				}
				channel_id, shape_id := fbx_next_id(doc), fbx_next_id(doc)
				doc.morph_ids[part][m] = channel_id
				channel := node("Deformer", channel_id, fbx_object_name(morph.name, "SubDeformer"), "BlendShapeChannel")
				props := node("Properties70")
				add(props, p70("DeformPercent", "Number", f64(0)))
				add(channel, node("Version", i32(100)), props, node("DeformPercent", f64(0)), node("FullWeights", []f64{100}))
				shape := node("Geometry", shape_id, fbx_object_name(morph.name, "Geometry"), "Shape")
				add(shape, node("Version", i32(100)), node("Indexes", indexes[:]), node("Vertices", offsets[:]))
				if has_normals {
					add(shape, node("Normals", turns[:]))
				}
				add(objects, channel, shape)
				fbx_connect(doc, channel_id, blend_id)
				fbx_connect(doc, shape_id, channel_id)
			}
		}
		if rig == nil || len(rig.weights[part]) == 0 && len(mesh.vertices) > 0 {
			continue
		}
		skin_id := fbx_next_id(doc)
		buffer: [24]byte
		skin := node("Deformer", skin_id, strings.concatenate({"Skin_", itoa(buffer[:], part), "\x00\x01Deformer"}), "Skin")
		add(skin, node("Version", i32(101)), node("Link_DeformAcuracy", f64(50)))
		add(objects, skin)
		fbx_connect(doc, skin_id, geometry_id)
		// Each bone's vertices, ascending, in one pass over the weights.
		counts := make([]int, len(bones) + 1)
		for row in rig.weights[part] {
			for w in row {
				if w.weight > 0 {
					counts[w.bone + 1] += 1
				}
			}
		}
		for b in 0 ..< len(bones) {
			counts[b + 1] += counts[b]
		}
		indexes := make([]i32, counts[len(bones)])
		weights := make([]f64, counts[len(bones)])
		fill := make([]int, len(bones))
		for row, v in rig.weights[part] {
			// A bone listed twice in a row adds up, as the library sums them.
			for w, k in row {
				if w.weight <= 0 {
					continue
				}
				repeated := false
				for earlier in row[:k] {
					repeated ||= earlier.bone == w.bone
				}
				if repeated {
					continue
				}
				sum: f32
				for x in row {
					if x.bone == w.bone {
						sum += x.weight
					}
				}
				at := counts[w.bone] + fill[w.bone]
				indexes[at] = i32(v)
				weights[at] = f64(sum)
				fill[w.bone] += 1
			}
		}
		for b in 0 ..< len(bones) {
			if bones[b].holder {
				continue
			}
			cluster_id := fbx_next_id(doc)
			from, to := counts[b], counts[b] + fill[b]
			cluster := node("Deformer", cluster_id, fbx_object_name(bones[b].name, "SubDeformer"), "Cluster")
			// Transform: the mesh (at the origin) in the bone's bind frame, as
			// every exporter writes it and readers that take it as the inverse
			// bind expect; the library wrote the identity here.
			add(cluster, node("Version", i32(100)), node("UserData", "", ""), node("Indexes", indexes[from:to]), node("Weights", weights[from:to]), node("Transform", doubles(rig_matrix_rigid_inverse(bind[b]))), node("TransformLink", doubles(bind[b])))
			add(objects, cluster)
			fbx_connect(doc, cluster_id, skin_id)
			fbx_connect(doc, bone_ids[b], cluster_id)
		}
		pn := node("PoseNode")
		add(pn, node("Node", model_id), node("Matrix", doubles(IDENTITY)))
		append(&pose_nodes, pn)
	}
	if rig != nil {
		add(pose, node("NbPoseNodes", i32(len(pose_nodes))))
		add(pose, ..pose_nodes[:])
		add(objects, pose)
	}
}

// One generated skin and one take in canonical Y-up centimetres. Animation
// samples are local to the same parents as the generated world-space bind.
rig_animated_fbx :: proc(character: ^Rig_Character, rig: ^Rig_Generated, skeleton: model.Skeleton, clip: model.Clip, allocator := context.allocator) -> (data: []byte, error: string) {
	if character == nil || rig == nil || len(rig.bones) != len(skeleton.bones) {
		return nil, "FBX animation requires a matching skinned rig."
	}
	if message := rig_character_validate(character); message != "" {
		return nil, message
	}
	if message := rig_export_validate_frames(rig); message != "" {
		return nil, message
	}
	if abs(skeleton.unit_meters - 0.01) >= 1e-7 {
		return nil, "Animated rig export requires a skeleton in centimetres."
	}
	for b, i in skeleton.bones {
		if b.name != rig.bones[i].name || b.parent != rig.bones[i].parent {
			return nil, "Animation skeleton does not match the skin's bone order or hierarchy."
		}
		position, rotation := rig_bone_local(rig, i)
		if rig_length_sq(b.rest.translation - position) > 1e-6 ||
		   min(rig_q_length_sq(b.rest.rotation - rotation), rig_q_length_sq(b.rest.rotation + rotation)) > 1e-6 ||
		   rig_length_sq(b.rest.scale - [3]f32{1, 1, 1}) > 1e-10 {
			return nil, "Animation rest transforms do not match the skin's bind pose."
		}
	}
	if len(rig.weights) != len(character.meshes) {
		return nil, "Missing mesh skinning."
	}
	for part, p in rig.weights {
		if len(part) != len(character.meshes[p].vertices) {
			return nil, "Skinning vertex count mismatch."
		}
		for row in part {
			sum: f64
			for w in row {
				if w.bone < 0 || int(w.bone) >= len(rig.bones) || !rig_finite_f(w.weight) || w.weight <= 0 || w.weight > 1 {
					return nil, "Invalid weight or bone index."
				}
				sum += f64(w.weight)
			}
			if abs(sum - 1) > .0001 {
				return nil, "Weights do not sum to one."
			}
		}
	}
	clips := [1]model.Clip{clip}
	return fbx_write_animation(skeleton, clips[:], character, rig, allocator)
}

// Animation-only binary FBX 7400 matching the glTF-derived skinned rig:
// Y-up, centimetres, custom frame rate, dense local translation + rotation
// curves (with continuous Euler angles) and optional changing scale curves.
actionmesh_animation_fbx :: proc(skeleton: model.Skeleton, clip: model.Clip, allocator := context.allocator) -> (data: []byte, error: string) {
	clips := [1]model.Clip{clip}
	return fbx_write_animation(skeleton, clips[:], nil, nil, allocator)
}

// A converted file: its bones, any meshes and every clip as a take of its
// own. Curves that never leave the rest are left out.
converted_fbx :: proc(c: ^Converted, materials: []Rig_Source_Material, allocator := context.allocator) -> (data: []byte, error: string) {
	character := c.character
	character.materials = materials
	if len(c.skeleton.bones) == 0 {
		return rig_export_fbx(&character, nil, materials, allocator)
	}
	return fbx_write_animation(c.skeleton, c.clips, len(character.meshes) > 0 ? &character : nil, len(character.meshes) > 0 ? &c.rig : nil, allocator, sparse = true)
}

@(private = "file")
FBX_TICKS_PER_SECOND :: f64(46_186_158_000)

@(private = "file")
fbx_take_name :: proc(clip: model.Clip) -> string {
	return strings.trim_space(clip.name) != "" ? clip.name : "animation"
}

@(private = "file")
fbx_write_animation :: proc(skeleton: model.Skeleton, clips: []model.Clip, character: ^Rig_Character, rig: ^Rig_Generated, allocator: runtime.Allocator, sparse := false) -> (data: []byte, error: string) {
	if len(skeleton.bones) == 0 {
		return nil, "FBX animation export requires at least one bone."
	}
	if skeleton.up_axis != .Y {
		return nil, "FBX animation export requires a Y-up skeleton."
	}
	if !rig_finite_f(skeleton.unit_meters) || skeleton.unit_meters <= 0 {
		return nil, "FBX animation export requires positive skeleton unit_meters."
	}
	for b, i in skeleton.bones {
		if strings.trim_space(b.name) == "" {
			return nil, "Bone name cannot be empty."
		}
		if b.parent < -1 || b.parent >= i {
			return nil, "Invalid skeleton hierarchy."
		}
		if !rig_finite(b.rest.translation) {
			return nil, "Skeleton contains non-finite bone translation."
		}
		q_len_sq := rig_q_length_sq(b.rest.rotation)
		if !rig_finite_f(q_len_sq) || abs(q_len_sq - 1) > 1e-3 {
			return nil, "Skeleton contains invalid bone rotation."
		}
		if !rig_finite(b.rest.scale) || b.rest.scale.x <= 0 || b.rest.scale.y <= 0 || b.rest.scale.z <= 0 {
			return nil, "FBX animation export requires positive finite bone rest scales."
		}
	}
	for clip in clips {
		if !rig_finite_f(clip.fps) || clip.fps <= 0 {
			return nil, "FBX animation export requires a positive frame rate."
		}
		if clip.frames <= 0 {
			return nil, "FBX animation export requires at least one frame."
		}
		if clip.bone_count != len(skeleton.bones) {
			return nil, "Clip bone count does not match skeleton."
		}
		sample_count := clip.frames * clip.bone_count
		if len(clip.translations) != sample_count || len(clip.rotations) != sample_count {
			return nil, "Clip translation or rotation count does not match frames and bone count."
		}
		if len(clip.scales) != 0 && len(clip.scales) != sample_count {
			return nil, "Clip scale count does not match frames and bone count."
		}
		for i in 0 ..< sample_count {
			if !rig_finite(clip.translations[i]) {
				return nil, "Clip contains non-finite translation."
			}
			q_len_sq := rig_q_length_sq(clip.rotations[i])
			if !rig_finite_f(q_len_sq) || abs(q_len_sq - 1) > 1e-3 {
				return nil, "Clip contains invalid rotation."
			}
			if len(clip.scales) > 0 {
				s := clip.scales[i]
				if !rig_finite(s) || s.x <= 0 || s.y <= 0 || s.z <= 0 {
					return nil, "FBX animation export requires positive finite bone scales."
				}
			}
		}
	}

	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	context.allocator = runtime.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	seen_names := make(map[string]bool, len(skeleton.bones))
	for b in skeleton.bones {
		if b.name in seen_names {
			return nil, "Duplicate bone name in skeleton."
		}
		seen_names[b.name] = true
	}

	scale_to_cm := abs(skeleton.unit_meters - 0.01) < 1e-7 ? f64(1) : f64(skeleton.unit_meters) * 100.0
	doc := fbx_document_new()
	if len(clips) > 0 {
		// The file has one rate, its fastest take's: a reader that samples by
		// it misses no key. The span is the first take's.
		fastest: f32
		for clip in clips {
			fastest = max(fastest, clip.fps)
		}
		add(
			doc.settings_properties,
			p70_typed("TimeMode", "enum", "", "", i32(14)),
			p70("CustomFrameRate", "double", f64(fastest)),
			p70_typed("TimeSpanStart", "KTime", "Time", "", i64(0)),
			p70_typed("TimeSpanStop", "KTime", "Time", "", i64(math.round(f64(clips[0].frames - 1) / f64(clips[0].fps) * FBX_TICKS_PER_SECOND))),
		)
	}

	container := fbx_add_armature(&doc, skeleton.bones)
	bone_count := len(skeleton.bones)
	bone_ids := make([]i64, bone_count)
	rest_eulers := make([][3]f64, bone_count)
	for _, i in skeleton.bones {
		bone_ids[i] = fbx_next_id(&doc)
	}
	for b, i in skeleton.bones {
		rest_translation := [3]f64{f64(b.rest.translation.x), f64(b.rest.translation.y), f64(b.rest.translation.z)} * scale_to_cm
		rest_eulers[i] = euler_from_quat(b.rest.rotation, nil)
		rest_scaling := [3]f64{f64(b.rest.scale.x), f64(b.rest.scale.y), f64(b.rest.scale.z)}
		fbx_add_limb_node(&doc, bone_ids[i], b.parent < 0 ? container : bone_ids[b.parent], b.name, rest_translation, rest_eulers[i], rest_scaling, b.holder)
	}

	if rig != nil {
		fbx_add_mesh(&doc, character, rig, character.materials, bone_ids)
	}

	add_curve_channel :: proc(
		doc: ^Fbx_Document,
		layer_id, bone_id: i64,
		node_name, property_name: string,
		values: [3][]f32,
		key_ver_prop, key_time_prop, key_attr_flags_prop, key_attr_data_prop, key_attr_ref_prop: fbx.Prop,
	) {
		cn_id := fbx_next_id(doc)
		cn := node("AnimationCurveNode", cn_id, fbx_object_name(node_name, "AnimCurveNode"), "")
		cn_props := node("Properties70")
		axis_names := [3]string{"d|X", "d|Y", "d|Z"}
		for axis in 0 ..< 3 {
			add(cn_props, p70(axis_names[axis], "Number", f64(values[axis][0])))
		}
		add(cn, cn_props)
		add(doc.objects, cn)
		fbx_connect(doc, cn_id, layer_id)
		fbx_connect_prop(doc, cn_id, bone_id, property_name)
		for axis in 0 ..< 3 {
			curve_id := fbx_next_id(doc)
			curve := node("AnimationCurve", curve_id, fbx_object_name("", "AnimCurve"), "")
			add(
				curve,
				node("Default", f64(values[axis][0])),
				node_prop("KeyVer", key_ver_prop),
				node_prop("KeyTime", key_time_prop),
				node("KeyValueFloat", values[axis]),
				node_prop("KeyAttrFlags", key_attr_flags_prop),
				node_prop("KeyAttrDataFloat", key_attr_data_prop),
				node_prop("KeyAttrRefCount", key_attr_ref_prop),
			)
			add(doc.objects, curve)
			fbx_connect_prop(doc, curve_id, cn_id, axis_names[axis])
		}
	}

	takes := node("Takes")
	if len(clips) > 0 {
		add(takes, node("Current", fbx_take_name(clips[0])))
	}
	for clip in clips {
		times := make([]i64, clip.frames)
		for f in 0 ..< clip.frames {
			times[f] = i64(math.round(f64(f) / f64(clip.fps) * FBX_TICKS_PER_SECOND))
		}
		start_ticks := times[0]
		stop_ticks := times[clip.frames - 1]
		take_name := fbx_take_name(clip)
		stack_id := fbx_next_id(&doc)
		stack := node("AnimationStack", stack_id, fbx_object_name(take_name, "AnimStack"), "")
		stack_props := node("Properties70")
		add(
			stack_props,
			p70_typed("LocalStart", "KTime", "Time", "", start_ticks),
			p70_typed("LocalStop", "KTime", "Time", "", stop_ticks),
			p70_typed("ReferenceStart", "KTime", "Time", "", start_ticks),
			p70_typed("ReferenceStop", "KTime", "Time", "", stop_ticks),
		)
		add(stack, stack_props)
		add(doc.objects, stack)

		layer_id := fbx_next_id(&doc)
		layer := node("AnimationLayer", layer_id, fbx_object_name("BaseLayer", "AnimLayer"), "")
		add(layer, node("Properties70"))
		add(doc.objects, layer)
		fbx_connect(&doc, layer_id, stack_id)

		key_ver_prop := fbx.make_i32(4008)
		key_time_prop := fbx.make_i64s(times)
		key_attr_flags_prop := fbx.make_i32s({4})
		key_attr_data_prop := fbx.make_f32s({0, 0, 0, 0})
		key_attr_ref_prop := fbx.make_i32s({i32(clip.frames)})

		tx := make([]f32, clip.frames)
		ty := make([]f32, clip.frames)
		tz := make([]f32, clip.frames)
		rx := make([]f32, clip.frames)
		ry := make([]f32, clip.frames)
		rz := make([]f32, clip.frames)
		sx, sy, sz: []f32
		if len(clip.scales) > 0 {
			sx = make([]f32, clip.frames)
			sy = make([]f32, clip.frames)
			sz = make([]f32, clip.frames)
		}
		for b, i in skeleton.bones {
			prev_euler := rest_eulers[i]
			emit_scale := false
			rest_s := b.rest.scale
			moved, turned := !sparse, !sparse
			for f in 0 ..< clip.frames {
				at := f * bone_count + i
				t := clip.translations[at]
				tx[f] = f32(f64(t.x) * scale_to_cm)
				ty[f] = f32(f64(t.y) * scale_to_cm)
				tz[f] = f32(f64(t.z) * scale_to_cm)
				moved ||= t != b.rest.translation
				turned ||= clip.rotations[at] != b.rest.rotation
				e := euler_from_quat(clip.rotations[at], prev_euler)
				prev_euler = e
				rx[f], ry[f], rz[f] = f32(e.x), f32(e.y), f32(e.z)
				if len(clip.scales) > 0 {
					s := clip.scales[at]
					sx[f], sy[f], sz[f] = s.x, s.y, s.z
					if abs(s.x - 1) > 1e-6 || abs(s.y - 1) > 1e-6 || abs(s.z - 1) > 1e-6 ||
					   abs(s.x - rest_s.x) > 1e-6 || abs(s.y - rest_s.y) > 1e-6 || abs(s.z - rest_s.z) > 1e-6 {
						emit_scale = true
					}
				}
			}
			if moved {
				add_curve_channel(&doc, layer_id, bone_ids[i], "T", "Lcl Translation", {tx, ty, tz}, key_ver_prop, key_time_prop, key_attr_flags_prop, key_attr_data_prop, key_attr_ref_prop)
			}
			if turned {
				add_curve_channel(&doc, layer_id, bone_ids[i], "R", "Lcl Rotation", {rx, ry, rz}, key_ver_prop, key_time_prop, key_attr_flags_prop, key_attr_data_prop, key_attr_ref_prop)
			}
			if emit_scale {
				add_curve_channel(&doc, layer_id, bone_ids[i], "S", "Lcl Scaling", {sx, sy, sz}, key_ver_prop, key_time_prop, key_attr_flags_prop, key_attr_data_prop, key_attr_ref_prop)
			}
		}
		for track in clip.morphs {
			percents := make([]f32, clip.frames)
			for &p, f in percents {
				p = track.weights[f] * 100
			}
			cn_id, curve_id := fbx_next_id(&doc), fbx_next_id(&doc)
			cn := node("AnimationCurveNode", cn_id, fbx_object_name("DeformPercent", "AnimCurveNode"), "")
			cn_props := node("Properties70")
			add(cn_props, p70("d|DeformPercent", "Number", f64(percents[0])))
			add(cn, cn_props)
			curve := node("AnimationCurve", curve_id, fbx_object_name("", "AnimCurve"), "")
			add(curve, node("Default", f64(percents[0])), node_prop("KeyVer", key_ver_prop), node_prop("KeyTime", key_time_prop), node("KeyValueFloat", percents), node_prop("KeyAttrFlags", key_attr_flags_prop), node_prop("KeyAttrDataFloat", key_attr_data_prop), node_prop("KeyAttrRefCount", key_attr_ref_prop))
			add(doc.objects, cn, curve)
			fbx_connect(&doc, cn_id, layer_id)
			fbx_connect_prop(&doc, cn_id, doc.morph_ids[track.mesh][track.morph], "DeformPercent")
			fbx_connect_prop(&doc, curve_id, cn_id, "d|DeformPercent")
		}
		take := node("Take", take_name)
		add(take, node("FileName", strings.concatenate({take_name, ".tak"})), node("LocalTime", start_ticks, stop_ticks), node("ReferenceTime", start_ticks, stop_ticks))
		add(takes, take)
	}
	add(doc.root, takes)

	return fbx.write(finish(doc.root), allocator)
}

@(private = "file")
IDENTITY :: Rig_Matrix{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1}

@(private)
itoa :: proc(buffer: []byte, v: int) -> string {
	n := v
	negative := n < 0
	if negative {
		n = -n
	}
	at := len(buffer)
	for {
		at -= 1
		buffer[at] = byte('0' + n % 10)
		n /= 10
		if n == 0 {
			break
		}
	}
	if negative {
		at -= 1
		buffer[at] = '-'
	}
	return string(buffer[at:])
}
