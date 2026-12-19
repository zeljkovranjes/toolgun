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
	f64,
	string,
	[]f64,
	[]i32,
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
prop :: proc(v: Prop_Value) -> fbx.Prop {
	switch x in v {
	case bool:
		return fbx.make_bool(x)
	case i32:
		return fbx.make_i32(x)
	case i64:
		return fbx.make_i64(x)
	case f64:
		return fbx.make_f64(x)
	case string:
		return fbx.make_string(x)
	case []f64:
		return fbx.make_f64s(x)
	case []i32:
		return fbx.make_i32s(x)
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

// FbxExporter.Write: rig nil writes the mesh alone. materials must keep the
// character's slot order (portable paths for the texture links).
rig_export_fbx :: proc(character: ^Rig_Character, rig: ^Rig_Generated, materials: []Rig_Source_Material, allocator := context.allocator) -> (data: []byte, error: string) {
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

	root := node("")
	header := node("FBXHeaderExtension")
	add(header, node("FBXHeaderVersion", i32(1003)), node("FBXVersion", i32(7400)), node("Creator", "Humanoid Rigger"))
	add(root, header)
	settings := node("GlobalSettings")
	settings_properties := node("Properties70")
	add(settings_properties, p70("UpAxis", "int", i32(1)), p70("UpAxisSign", "int", i32(1)), p70("FrontAxis", "int", i32(2)), p70("FrontAxisSign", "int", i32(1)), p70("CoordAxis", "int", i32(0)), p70("CoordAxisSign", "int", i32(1)), p70("UnitScaleFactor", "double", f64(1)))
	add(settings, settings_properties)
	add(root, settings)
	objects := node("Objects")
	connections := node("Connections")
	add(root, objects, connections)
	next: i64 = 100
	id :: proc(next: ^i64) -> i64 {
		next^ += 1
		return next^ - 1
	}
	connect :: proc(connections: ^Builder, child, parent: i64) {
		add(connections, node("C", "OO", child, parent))
	}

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
		material_ids[i] = id(&next)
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
		for c, slot in channels {
			if c.path == "" {
				continue
			}
			relative, _ := strings.replace_all(c.path, "\\", "/")
			texture_id := id(&next)
			video_id := id(&next)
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
			add(connections, node("C", "OO", video_id, texture_id), node("C", "OP", texture_id, material_ids[i], c.channel))
		}
	}

	container := id(&next)
	armature := node("Model", container, "Armature\x00\x01Model", "Null")
	add(armature, node("Version", i32(232)), node("Properties70"))
	add(objects, armature)
	connect(connections, container, 0)
	bones: []Rig_Bone
	if rig != nil {
		bones = rig.bones
	}
	bone_ids := make([]i64, len(bones))
	for _, i in bones {
		bone_ids[i] = id(&next)
	}
	bind := make([]Rig_Matrix, len(bones))
	for b, i in bones {
		bind[i] = rig_matrix_from(b.rotation, b.position)
	}
	pose := node("Pose", id(&next), "BindPose\x00\x01Pose", "BindPose")
	add(pose, node("Type", "BindPose"), node("Version", i32(100)))
	pose_nodes := make([dynamic]^Builder, 0, len(bones) + len(character.meshes))
	for b, i in bones {
		local := bind[i]
		if b.parent >= 0 {
			local = rig_matrix_mul(local, rig_matrix_rigid_inverse(bind[b.parent]))
		}
		model := node("Model", bone_ids[i], fbx_object_name(b.name, "Model"), "LimbNode")
		props := node("Properties70")
		e := euler(local)
		add(props, p70("Lcl Translation", "Lcl Translation", f64(local[12]), f64(local[13]), f64(local[14])), p70("Lcl Rotation", "Lcl Rotation", f64(e.x), f64(e.y), f64(e.z)), p70("Lcl Scaling", "Lcl Scaling", f64(1), f64(1), f64(1)))
		add(model, node("Version", i32(232)), props, node("Shading", true), node("Culling", "CullingOff"))
		add(objects, model)
		connect(connections, bone_ids[i], b.parent < 0 ? container : bone_ids[b.parent])
		attribute_id := id(&next)
		attribute := node("NodeAttribute", attribute_id, fbx_object_name(b.name, "NodeAttribute"), "LimbNode")
		add(attribute, node("TypeFlags", "Skeleton"))
		add(objects, attribute)
		connect(connections, attribute_id, bone_ids[i])
		pn := node("PoseNode")
		add(pn, node("Node", bone_ids[i]), node("Matrix", doubles(bind[i])))
		append(&pose_nodes, pn)
	}
	for mesh, part in character.meshes {
		model_id, geometry_id := id(&next), id(&next)
		double_sided := false
		for i in mesh.triangle_materials {
			double_sided ||= i >= 0 && materials[i].double_sided
		}
		model := node("Model", model_id, fbx_object_name(mesh.name, "Model"), "Mesh")
		add(model, node("Version", i32(232)), node("Properties70"), node("Shading", true), node("Culling", double_sided ? "CullingOff" : "CullingOn"))
		add(objects, model)
		connect(connections, model_id, 0)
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
				connect(connections, material_ids[index], model_id)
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
		connect(connections, geometry_id, model_id)
		// Blend shapes deform the mesh before skinning, including on bare
		// mesh exports. Each channel starts neutral and has one 100% target.
		if len(mesh.morphs) > 0 {
			blend_id := id(&next)
			blend := node("Deformer", blend_id, fbx_object_name(mesh.name, "Deformer"), "BlendShape")
			add(blend, node("Version", i32(100)))
			add(objects, blend)
			connect(connections, blend_id, geometry_id)
			// node copies its arrays; reuse the sparse buffers for every key.
			indexes := make([dynamic]i32)
			offsets := make([dynamic]f64)
			turns := make([dynamic]f64)
			for morph in mesh.morphs {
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
				channel_id, shape_id := id(&next), id(&next)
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
				connect(connections, channel_id, blend_id)
				connect(connections, shape_id, channel_id)
			}
		}
		if rig == nil {
			continue
		}
		skin_id := id(&next)
		buffer: [24]byte
		skin := node("Deformer", skin_id, strings.concatenate({"Skin_", itoa(buffer[:], part), "\x00\x01Deformer"}), "Skin")
		add(skin, node("Version", i32(101)), node("Link_DeformAcuracy", f64(50)))
		add(objects, skin)
		connect(connections, skin_id, geometry_id)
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
			cluster_id := id(&next)
			from, to := counts[b], counts[b] + fill[b]
			cluster := node("Deformer", cluster_id, fbx_object_name(bones[b].name, "SubDeformer"), "Cluster")
			// Transform: the mesh (at the origin) in the bone's bind frame, as
			// every exporter writes it and readers that take it as the inverse
			// bind expect; the library wrote the identity here.
			add(cluster, node("Version", i32(100)), node("UserData", "", ""), node("Indexes", indexes[from:to]), node("Weights", weights[from:to]), node("Transform", doubles(rig_matrix_rigid_inverse(bind[b]))), node("TransformLink", doubles(bind[b])))
			add(objects, cluster)
			connect(connections, cluster_id, skin_id)
			connect(connections, bone_ids[b], cluster_id)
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
	return fbx.write(finish(root), allocator)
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
