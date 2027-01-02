package gltf

import "base:intrinsics"
import "core:encoding/json"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../model"

// Says whether a file a .gltf names (a texture), resolved as Loader resolves
// buffers, exists; data is the loader's.
Exists :: proc(data: rawptr, uri: string) -> bool

// Reads a character the way the humanoid-rigger library's GltfMeshImporter
// does: every mesh node of the active scene in node order, each primitive a
// part with its vertices in the node's world (skinned ones baked by their
// joints' bind), named morphs with their defaults baked into the base, metres to
// centimetres (glTF is already Y up, +Z forward), normals, UVs (through the
// material's texture transform) and colours per triangle corner. Draco
// primitives are decoded too.
read_character :: proc(data: []byte, name, source_path: string, loader: Loader, exists: Exists = nil, allocator := context.allocator, strip_rig := false, bind_pose := false, deformation_mesh := false) -> (c: model.Imported_Character, error: string) {
	context.allocator = allocator
	d: Document
	if error = load_document(&d, data, loader); error != "" {
		return
	}
	return character_from_document(&d, name, source_path, loader, exists, strip_rig, bind_pose, deformation_mesh)
}

@(private)
Joint_Set :: struct {
	joints, weights: Accessor,
}

// Optional source streams in exactly the same order as the imported parts.
// Unlike the character rig, these retain every set in the skin's own palette.
@(private)
Character_Primitive :: struct {
	node:       int,
	targets:    json.Array,
	linear:     matrix[3, 3]f32,
	joint_sets: []Joint_Set,
}

@(private)
character_from_document :: proc(document: ^Document, name, source_path: string, loader: Loader, exists: Exists, strip_rig, bind_pose, deformation_mesh: bool, sources: ^[dynamic]Character_Primitive = nil) -> (c: model.Imported_Character, error: string) {
	d := document^
	nodes := d.nodes
	count := len(nodes)
	parents := d.parent
	worlds := make([]matrix[4, 4]f32, count, context.temp_allocator)
	states := make([]u8, count, context.temp_allocator)
	for i in 0 ..< count {
		if error = node_world(nodes, parents, worlds, states, i, 0); error != "" {
			return
		}
	}
	active := make([]bool, count, context.temp_allocator)
	include :: proc(nodes: json.Array, active: []bool, i: int) -> bool {
		if i < 0 || i >= len(nodes) {
			return false
		}
		if active[i] {
			return true
		}
		active[i] = true
		for ch in array_of(nodes[i], "children") {
			if !include(nodes, active, int(number(ch))) {
				return false
			}
		}
		return true
	}
	if scenes := array_of(d.root, "scenes"); len(scenes) > 0 {
		selected := int(number_of(d.root, "scene", 0))
		if selected < 0 || selected >= len(scenes) {
			return {}, "Invalid glTF scene root."
		}
		for root in array_of(scenes[selected], "nodes") {
			if !include(nodes, active, int(number(root))) {
				return {}, "Invalid glTF scene root."
			}
		}
	} else {
		for i in 0 ..< count {
			if parents[i] < 0 {
				include(nodes, active, i)
			}
		}
	}
	warnings := make([dynamic]string)
	embedded := make([dynamic]model.Embedded_Texture)
	files := Character_Files{&d, source_path, loader, exists, &embedded, &warnings, ""}
	materials := make([dynamic]model.Source_Material)
	if !read_source_materials(&files, &materials) {
		return {}, files.error
	}
	material_list := array_of(d.root, "materials")
	mesh_list := array_of(d.root, "meshes")
	skin_list := array_of(d.root, "skins")
	// An animation frame saved in the nodes is not the rest pose. Use
	// the same inverse binds as the retargeter, including rigid children.
	// Exact imports keep the library's original row-vector calculations.
	if bind_pose && len(skin_list) != 0 {
		// Surface playback needs the bound locals too, exactly as read_dense_clip
		// does. Its single skin cannot conflict with an inactive scene's bind.
		used: []bool
		if sources == nil {
			used = make([]bool, len(skin_list), context.temp_allocator)
			for node, i in nodes {
				if active[i] {
					if id := int(number_of(node, "skin", -1)); id >= 0 && id < len(used) {
						used[id] = true
					}
				}
			}
		}
		bind_rest(&d, make([]bool, count, context.temp_allocator), used)
		for world, i in d.world {
			worlds[i] = linalg.transpose(world)
		}
	}
	parts := make([dynamic]model.Corner_Mesh)
	expressions := expression_source(&d)
	// Each skin has a local joint palette. Keep dense, one-based IDs here
	// until all active instances are known and the bones are depth sorted.
	bone_nodes := make([]int, count, context.temp_allocator)
	last_instance := make([]int, count, context.temp_allocator)
	bone_count := 0
	rows := make([dynamic][]model.Source_Influence)
	attachments := make([dynamic]int, context.temp_allocator)
	has_skin := false
	for node_index in 0 ..< count {
		if !active[node_index] {
			continue
		}
		node := nodes[node_index]
		mesh_value, has_mesh := object_get(node, "mesh")
		if !has_mesh {
			continue
		}
		mesh_id := int(number(mesh_value))
		if mesh_id < 0 || mesh_id >= len(mesh_list) {
			return {}, "Invalid glTF mesh index."
		}
		mesh := mesh_list[mesh_id]
		names := array_of(object_of(mesh, "extras"), "targetNames")
		default_weights := array_of(node, "weights")
		if _, has := object_get(node, "weights"); !has {
			default_weights = array_of(mesh, "weights")
		}
		primitive_index := 0
		skin: []matrix[4, 4]f32
		palette: []u16
		bound := false
		if skin_value, has := object_get(node, "skin"); has {
			has_skin = true
			skin_id := int(number(skin_value))
			if skin_id < 0 || skin_id >= len(skin_list) {
				return {}, "Invalid glTF skin index."
			}
			definition := skin_list[skin_id]
			joints := array_of(definition, "joints")
			inverse, has_inverse := accessor(&d, int(number_of(definition, "inverseBindMatrices", -1)))
			if _, declared := object_get(definition, "inverseBindMatrices"); declared && (!has_inverse || inverse.components != 16) {
				return {}, "Invalid glTF inverse bind matrices."
			}
			if has_inverse && inverse.count != len(joints) {
				return {}, "glTF inverse bind count differs from its joints."
			}
			bound = bind_pose && has_inverse
			skin = make([]matrix[4, 4]f32, len(joints), context.temp_allocator)
			if !strip_rig {
				palette = make([]u16, len(joints), context.temp_allocator)
			}
			for joint, j in joints {
				id := int(number(joint))
				if id < 0 || id >= count || last_instance[id] == node_index + 1 {
					return {}, "Invalid or duplicate glTF skin joint."
				}
				last_instance[id] = node_index + 1
				if !strip_rig {
					if bone_nodes[id] == 0 {
						bone_count += 1
						if bone_count > 65536 {
							return {}, "Too many glTF skin joints."
						}
						bone_nodes[id] = bone_count
					}
					palette[j] = u16(bone_nodes[id] - 1)
				}
				// Matrices here are System.Numerics' row-vector Matrix4x4,
				// m[row, column] = M(row+1)(column+1).
				bind: matrix[4, 4]f32 = 1
				if has_inverse {
					for row in 0 ..< 4 {
						for column in 0 ..< 4 {
							bind[row, column] = read_float(inverse, j, row * 4 + column)
						}
					}
				}
				skin[j] = net_mul(bind, worlds[id])
				// ActionMeshV2's deformation anchors are translations in
				// mesh space. A rotated bind would not match that FBX rig.
				if deformation_mesh && (!strip_rig || sources != nil) {
					for row in 0 ..< 4 {
						for col in 0 ..< 4 {
							identity: f32 = row == col ? 1 : 0
							if !(math.abs(skin[j][row, col]-identity) < .0001) ||
							   row < 3 && !(math.abs(worlds[id][row, col]-identity) < .0001) {
								return {}, "Expected ActionMeshV2 deformation joints with translation-only bind transforms."
							}
						}
					}
				}
			}
		}
		for primitive in array_of(mesh, "primitives") {
			attributes := object_of(primitive, "attributes")
			compressed := object_of(object_of(primitive, "extensions"), "KHR_draco_mesh_compression")
			draco_data: Primitive
			if compressed != nil {
				draco_data = draco_primitive(&d, compressed, attributes)
				if !draco_data.has_position {
					return {}, "glTF Draco primitive does not decode."
				}
			}
			attribute :: proc(d: ^Document, attributes: json.Value, semantic: string, components, length: int, morph := false) -> (a: Accessor, present: bool, error: string) {
				value, has := object_get(attributes, semantic)
				if !has {
					return {}, false, ""
				}
				ok: bool
				index := int(number(value))
				a, ok = accessor(d, index)
				// An unaffected primitive may declare an all-zero target:
				// an accessor with neither a buffer view nor sparse values.
				if morph && !ok && a.components == components && a.count == length {
					acc := d.accessors[index]
					if _, declared := object_get(acc, "bufferView"); !declared && object_of(acc, "sparse") == nil {
						return {}, false, ""
					}
				}
				if !ok || a.components != components {
					return {}, false, strings.concatenate({"Invalid glTF accessor: ", semantic})
				}
				if a.count != length {
					return {}, false, strings.concatenate({"glTF vertex attribute counts disagree: ", semantic})
				}
				return a, true, ""
			}
			positions: Accessor
			if compressed != nil {
				positions = draco_data.position
			} else {
				ok: bool
				positions, ok = accessor(&d, int(number_of(attributes, "POSITION", -1)))
				if !ok || positions.components != 3 {
					return {}, "Invalid glTF POSITION accessor."
				}
			}
			length := positions.count
			mat := int(number_of(primitive, "material", -1))
			if mat >= len(materials) || mat < -1 {
				return {}, "Invalid glTF material index."
			}
			// Read every TEXCOORD_n, even if a custom shader is its only
			// consumer. glTF numbers these consecutively from zero.
			uvs := make([dynamic]Accessor, context.temp_allocator)
			for set := 0; ; set += 1 {
				semantic := strings.concatenate({"TEXCOORD_", int_text(set)}, context.temp_allocator)
				if _, present := object_get(attributes, semantic); !present {
					break
				}
				uv: Accessor
				if compressed != nil && (set == 0 && draco_data.has_uv || set > 0 && set <= len(draco_data.extra_uvs)) {
					uv = set == 0 ? draco_data.uv : draco_data.extra_uvs[set - 1]
					if uv.components != 2 || uv.count != length {
						return {}, "Invalid glTF Draco texture coordinates."
					}
				} else if uv, _, error = attribute(&d, attributes, semantic, 2, length); error != "" {
					return
				}
				append(&uvs, uv)
			}
			transforms := make([]UV_Transform, len(uvs), context.temp_allocator)
			if mat >= 0 && mat < len(material_list) {
				if error = uv_transforms(material_list[mat], &materials[mat], transforms); error != "" {
					return
				}
			}
			normals, colors: Accessor
			has_normals, has_colors: bool
			if compressed != nil {
				normals, has_normals = draco_data.normal, draco_data.has_normal
			} else {
				if normals, has_normals, error = attribute(&d, attributes, "NORMAL", 3, length); error != "" {
					return
				}
				if color_id, has := object_get(attributes, "COLOR_0"); has {
					accessors := array_of(d.root, "accessors")
					k := int(number(color_id))
					width := k >= 0 && k < len(accessors) && string_of(accessors[k], "type") == "VEC3" ? 3 : 4
					if colors, has_colors, error = attribute(&d, attributes, "COLOR_0", width, length); error != "" {
						return
					}
				}
			}
			joint_sets := make([dynamic]Joint_Set, 0, 2, context.temp_allocator)
			if skin != nil {
				for set := 0;; set += 1 {
					joints_name := strings.concatenate({"JOINTS_", int_text(set)}, context.temp_allocator)
					if _, has := object_get(attributes, joints_name); !has {
						break
					}
					if set == 0 && draco_data.has_joints && draco_data.has_weights {
						joints, weights := draco_data.joints, draco_data.weights
						if joints.components != 4 || weights.components != 4 || joints.count != length || weights.count != length {
							return {}, "Invalid glTF Draco skin attributes."
						}
						append(&joint_sets, Joint_Set{joints, weights})
						continue
					}
					joints, _, joints_error := attribute(&d, attributes, joints_name, 4, length)
					if joints_error != "" {
						return {}, joints_error
					}
					weights, has_weights, weights_error := attribute(&d, attributes, strings.concatenate({"WEIGHTS_", int_text(set)}, context.temp_allocator), 4, length)
					if weights_error != "" {
						return {}, weights_error
					}
					if !has_weights {
						return {}, "glTF joints have no matching weights."
					}
					append(&joint_sets, Joint_Set{joints, weights})
				}
				if len(joint_sets) == 0 {
					return {}, "A skinned glTF mesh has no joint/weight attributes."
				}
			}
			Target :: struct {
				position, normal: Accessor,
				weight:           f32,
			}
			targets := array_of(primitive, "targets")
			if sources != nil {
				append(sources, Character_Primitive{node_index, targets, upper3(linalg.transpose(worlds[node_index])), joint_sets[:]})
			}
			// A static ActionMesh export needs the source geometry, not
			// a second copy of the vertex buffer for every video frame.
			if deformation_mesh {
				targets = nil
			}
			streams := make([]Target, len(targets), context.temp_allocator)
			morphs := make([]model.Morph, len(targets))
			for t, k in targets {
				stream := &streams[k]
				if stream.position, _, error = attribute(&d, t, "POSITION", 3, length, morph = true); error != "" {
					return
				}
				if stream.normal, _, error = attribute(&d, t, "NORMAL", 3, length, morph = true); error != "" {
					return
				}
				if k < len(default_weights) {
					stream.weight = f32(number(default_weights[k]))
				}
				morphs[k] = {name = morph_name(names, k), deltas = make([][3]f32, length)}
				if has_normals && stream.normal.count > 0 {
					morphs[k].normal_deltas = make([][3]f32, length)
				}
			}
			triangles: []i32
			if triangles, error = character_triangles(&d, primitive, &draco_data, length); error != "" {
				return
			}
			donors: []int
			loose := false
			influences: []model.Source_Influence
			if palette != nil {
				influences = make([]model.Source_Influence, length)
			}
			vertices := make([][3]f32, length)
			vertex_normals: [][3]f32 = has_normals ? make([][3]f32, length, context.temp_allocator) : nil
			for v in 0 ..< length {
				p := [3]f32{read_float(positions, v, 0), read_float(positions, v, 1), read_float(positions, v, 2)}
				n: [3]f32
				if has_normals {
					n = {read_float(normals, v, 0), read_float(normals, v, 1), read_float(normals, v, 2)}
				}
				transform_matrix := worlds[node_index]
				if skin != nil {
					transform_matrix = {}
					total: f32
					from := v
					for {
						for set in joint_sets {
							for k in 0 ..< 4 {
								joint := int(read_uint(set.joints, from, k))
								weight := read_float(set.weights, from, k)
								if joint < 0 || joint >= len(skin) || weight - weight != 0 || weight < 0 {
									return {}, "Invalid glTF skin influence."
								}
								// Draco can decode a zero as a tiny positive
								// residual. Don't amplify it into a rigid joint.
								if weight <= 1e-8 {
									continue
								}
								if influences != nil {
									model.add_influence(&influences[v], palette[joint], weight)
								}
								transform_matrix += scaled(skin[joint], weight)
								total += weight
							}
						}
						if total > 0 {
							break
						}
						// A stray unweighted point needs its neighbour's
						// transform as well as its weights, even on strip.
						if donors == nil {
							donors = make([]int, length, context.temp_allocator)
							for &donor, j in donors {
								donor = -1
								for set in joint_sets {
									for k in 0 ..< 4 {
										if read_float(set.weights, j, k) > 1e-8 {
											donor = j
											break
										}
									}
								}
							}
							model.skin_donors(donors, triangles)
						}
						from = donors[v]
						if from < 0 {
							// In a resolved bind pose every palette entry
							// places the mesh in the same space. This tells
							// us where the island is, not which joint owns it.
							if !loose {
								if !bound || !common_bind_transform(skin) {
									return {}, "glTF skin has an unweighted island."
								}
								append(&warnings, "An unweighted mesh island has no connected skin. It needs generated weights.")
								loose = true
							}
							transform_matrix = skin[0]
							break
						}
					}
					if total > 0 {
						transform_matrix = scaled(transform_matrix, 1 / total)
						if influences != nil {
							w := &influences[v].weights
							w^ /= w[0] + w[1] + w[2] + w[3]
						}
					}
				}
				// The same skin blend carries a point and its displacements;
				// only the point takes the translation. Keep full deltas even
				// for targets whose weight is zero in the imported pose.
				for &stream, k in streams {
					if stream.position.count > 0 {
						delta := vector3(stream.position, v, false)
						morphs[k].deltas[v] = net_transform(delta, transform_matrix, translate = false) * 100
						if stream.weight != 0 {
							p += delta * stream.weight
						}
					}
					if stream.normal.count > 0 && stream.weight != 0 {
						n += vector3(stream.normal, v, false) * stream.weight
					}
				}
				vertices[v] = net_transform(p, transform_matrix) * 100
				if has_normals {
					if linalg.determinant(transform_matrix) == 0 {
						return {}, "Singular glTF mesh/skin transform."
					}
					// TransformNormal(n, Transpose(Invert(m))) with row vectors is Invert(m) times the column n.
					inverse := linalg.inverse(transform_matrix)
					normal := (inverse * [4]f32{n.x, n.y, n.z, 0}).xyz
					length_sq := linalg.dot(normal, normal)
					// Scale deltas by the base normal's length too, so adding
					// them before normalization preserves the authored blend.
					size := length_sq > 1e-12 ? math.sqrt(length_sq) : 1
					vertex_normals[v] = length_sq > 1e-12 ? normal / size : {}
					for &morph, k in morphs {
						if len(morph.normal_deltas) > 0 {
							morph.normal_deltas[v] = upper3(inverse) * vector3(streams[k].normal, v, false) / size
						}
					}
				}
			}
			if skin == nil && linalg.determinant(worlds[node_index]) < 0 {
				for t := 0; t + 2 < len(triangles); t += 3 {
					triangles[t + 1], triangles[t + 2] = triangles[t + 2], triangles[t + 1]
				}
			}
			if has_colors && mat < 0 {
				mat = len(materials)
				m := model.SOURCE_MATERIAL_DEFAULT
				m.name = "Vertex colors"
				m.color_factor = [3]f32{1, 1, 1}
				m.authored_pbr = true
				m.metallic_factor = 0
				append(&materials, m)
			}
			if has_colors {
				materials[mat].vertex_colors = true
			}
			base_name := string_of(node, "name")
			if _, has := object_get(node, "name"); !has {
				base_name = string_of(mesh, "name")
				if _, has_mesh_name := object_get(mesh, "name"); !has_mesh_name {
					base_name = strings.concatenate({"mesh_", int_text(node_index)})
				}
			}
			part_name := strings.concatenate({base_name, "_", int_text(primitive_index)})
			primitive_index += 1
			corners := len(triangles)
			part := model.Corner_Mesh {
				name      = part_name,
				vertices  = vertices,
				morphs    = morphs,
				triangles = triangles,
				kind      = model.classify_mesh(part_name),
			}
			if has_normals {
				part.corner_normals = make([][3]f32, corners)
				for t, k in triangles {
					part.corner_normals[k] = vertex_normals[t]
				}
			}
			part.uv_sets = make([]model.UV_Set, len(uvs))
			for uv, i in uvs {
				values := make([][2]f32, corners)
				transform := transforms[i]
				c, s := math.cos(transform.rotation), math.sin(transform.rotation)
				for t, k in triangles {
					p := [2]f32{read_float(uv, int(t), 0), read_float(uv, int(t), 1)}
					if transform.present {
						p *= transform.scale
						p = [2]f32{c * p.x - s * p.y, s * p.x + c * p.y} + transform.offset
					}
					values[k] = {p.x, 1 - p.y}
				}
				part.uv_sets[i].values = values
			}
			if has_colors {
				part.corner_colors = make([][4]f32, corners)
				for t, k in triangles {
					a := colors.components == 4 ? read_float(colors, int(t), 3) : 1
					part.corner_colors[k] = {read_float(colors, int(t), 0), read_float(colors, int(t), 1), read_float(colors, int(t), 2), a}
				}
			}
			part.triangle_materials = make([]i32, corners / 3)
			slice.fill(part.triangle_materials, i32(mat))
			add_expression_mesh(&expressions, node_index, mesh_id, len(parts), len(morphs))
			append(&parts, part)
			if !strip_rig && len(skin_list) != 0 {
				append(&rows, influences)
				append(&attachments, skin == nil ? node_index : -1)
			}
		}
	}
	// Bake the skin transforms above even when stripping, so the mesh and
	// morphs stay in the same space as a normal import.
	unique := make([dynamic]string, 0, len(warnings))
	outer: for w in warnings {
		for seen in unique {
			if seen == w {
				continue outer
			}
		}
		append(&unique, w)
	}
	c.name = name
	c.source_path = source_path
	c.source_unit_cm = 100
	c.source_up_axis = 1
	c.meshes = parts[:]
	c.expressions = read_expressions(expressions)
	c.materials = materials[:]
	c.embedded_textures = embedded[:]
	c.import_warnings = unique[:]
	if strip_rig {
		return c, ""
	}

	// Existing bones: skin joints by depth, then index.
	ordered := make([dynamic]int, 0, bone_count, context.temp_allocator)
	for i in 0 ..< count {
		if bone_nodes[i] != 0 {
			append(&ordered, i)
		}
	}
	depth :: proc(parents: []int, i: int) -> int {
		n, k := 0, i
		for parents[k] >= 0 {
			n += 1
			k = parents[k]
		}
		return n
	}
	context.user_ptr = &parents
	slice.stable_sort_by(ordered[:], proc(a, b: int) -> bool {
		parents := (^[]int)(context.user_ptr)^
		return depth(parents, a) < depth(parents, b)
	})
	remap := make([]u16, bone_count, context.temp_allocator)
	for n, i in ordered {
		remap[bone_nodes[n] - 1] = u16(i)
		bone_nodes[n] = i + 1
	}
	for part, i in rows {
		if attachments[i] >= 0 {
			// Rigid weapons, hats and armour often have no JOINTS stream;
			// their node hierarchy is the binding.
			for node := attachments[i]; node >= 0; node = parents[node] {
				if bone_nodes[node] > 0 {
					rows[i] = make([]model.Source_Influence, len(parts[i].vertices))
					slice.fill(rows[i], model.Source_Influence{joints = {u16(bone_nodes[node] - 1), 0, 0, 0}, weights = {1, 0, 0, 0}})
					break
				}
			}
			continue
		}
		for &row in part {
			for weight, k in row.weights {
				if weight > 0 {
					row.joints[k] = remap[row.joints[k]]
				}
			}
		}
	}
	bones := make([]model.Source_Bone, len(ordered))
	for n, i in ordered {
		parent := parents[n]
		for parent >= 0 && bone_nodes[parent] == 0 {
			parent = parents[parent]
		}
		bone_name := string_of(nodes[n], "name")
		if _, has := object_get(nodes[n], "name"); !has {
			bone_name = strings.concatenate({"node_", int_text(n)})
		}
		// worlds are for row vectors.
		world := model.transform_from_matrix(linalg.transpose(worlds[n]))
		bones[i] = {name = bone_name, parent = parent < 0 ? -1 : bone_nodes[parent] - 1, position = world.translation * 100, rotation = world.rotation}
	}
	c.existing_bones = bones
	if has_skin {
		c.existing_skin = rows[:]
	}
	c.has_existing_skin = has_skin
	return c, ""
}

@(private = "file")
common_bind_transform :: proc(skin: []matrix[4, 4]f32) -> bool {
	for m in skin[1:] {
		for row in 0 ..< 4 {
			for column in 0 ..< 4 {
				x, y := m[row, column], skin[0][row, column]
				if !(abs(x - y) <= 1e-4 * max(1, abs(x), abs(y))) {
					return false
				}
			}
		}
	}
	return true
}

@(private = "file")
character_triangles :: proc(d: ^Document, primitive: json.Value, decoded: ^Primitive, length: int) -> ([]i32, string) {
	stream := decoded.index
	if !decoded.has_index {
		if value, has := object_get(primitive, "indices"); has {
			ok: bool
			stream, ok = accessor(d, int(number(value)))
			if !ok || stream.components != 1 {
				return nil, "Invalid glTF index accessor."
			}
		}
	}
	indexed := stream.data != nil
	indices := make([]i32, indexed ? stream.count : length, context.temp_allocator)
	for &index, k in indices {
		index = indexed ? i32(read_uint(stream, k, 0)) : i32(k)
		if index < 0 || int(index) >= length {
			return nil, "glTF index exceeds vertex count."
		}
	}
	return triangulate(indices, int(number_of(primitive, "mode", 4)))
}

// A node's world matrix from its matrix or TRS, parents first, as
// GltfMeshImporter builds it with .NET 10's Matrix4x4 (row vectors:
// local = Scale * Rotation * Translation, world = local * parent).
@(private = "file")
node_world :: proc(nodes: json.Array, parents: []int, worlds: []matrix[4, 4]f32, states: []u8, i, depth: int) -> (error: string) {
	if states[i] == 2 {
		return ""
	}
	if states[i] == 1 || depth > 256 {
		return "glTF node hierarchy is cyclic or too deep."
	}
	states[i] = 1
	node := nodes[i]
	local: matrix[4, 4]f32
	if m, has_matrix := object_get(node, "matrix"); has_matrix {
		values, _ := m.(json.Array)
		_, has_r := object_get(node, "rotation")
		_, has_t := object_get(node, "translation")
		_, has_s := object_get(node, "scale")
		if len(values) != 16 || has_r || has_t || has_s {
			return "Invalid glTF node matrix/TRS combination."
		}
		for row in 0 ..< 4 {
			for column in 0 ..< 4 {
				local[row, column] = f32(number(values[row * 4 + column]))
			}
		}
	} else {
		vector :: proc(node: json.Value, key: string, fallback: [3]f32) -> [3]f32 {
			v := array_of(node, key)
			return len(v) == 3 ? [3]f32{f32(number(v[0])), f32(number(v[1])), f32(number(v[2]))} : fallback
		}
		q: quaternion128 = 1
		if r := array_of(node, "rotation"); len(r) == 4 {
			q = quaternion(x = f32(number(r[0])), y = f32(number(r[1])), z = f32(number(r[2])), w = f32(number(r[3])))
		} else if _, has := object_get(node, "rotation"); has {
			return "Invalid glTF node rotation."
		}
		length_sq := (q.x * q.x + q.y * q.y) + (q.z * q.z + q.w * q.w)
		if length_sq - length_sq != 0 || length_sq < 1e-10 {
			return "Invalid glTF node rotation."
		}
		// Quaternion.Normalize: each part divided by the length.
		l := math.sqrt(length_sq)
		q = quaternion(x = q.x / l, y = q.y / l, z = q.z / l, w = q.w / l)
		s := vector(node, "scale", {1, 1, 1})
		t := vector(node, "translation", {})
		scale := matrix[4, 4]f32{s.x, 0, 0, 0, 0, s.y, 0, 0, 0, 0, s.z, 0, 0, 0, 0, 1}
		translation := matrix[4, 4]f32{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, t.x, t.y, t.z, 1}
		local = net_mul(net_mul(scale, net_from_quaternion(q)), translation)
	}
	if parents[i] >= 0 {
		if error = node_world(nodes, parents, worlds, states, parents[i], depth + 1); error != "" {
			return
		}
		local = net_mul(local, worlds[parents[i]])
	}
	worlds[i] = local
	states[i] = 2
	return ""
}

// Matrix4x4 operator * as .NET 10 computes it: each row is Vector4.Transform,
// the first term multiplied, the rest added with fused multiply-adds.
@(private = "file")
net_mul :: proc "contextless" (a, b: matrix[4, 4]f32) -> (out: matrix[4, 4]f32) {
	for r in 0 ..< 4 {
		for c in 0 ..< 4 {
			x := b[0, c] * a[r, 0]
			x = intrinsics.fused_mul_add(b[1, c], a[r, 1], x)
			x = intrinsics.fused_mul_add(b[2, c], a[r, 2], x)
			out[r, c] = intrinsics.fused_mul_add(b[3, c], a[r, 3], x)
		}
	}
	return
}

// Vector3.Transform(p, m) as .NET 10 computes it: X * p.x, fused
// multiply-adds for Y and Z, then + W.
@(private = "file")
net_transform :: proc "contextless" (p: [3]f32, m: matrix[4, 4]f32, translate := true) -> (out: [3]f32) {
	for c in 0 ..< 3 {
		x := m[0, c] * p.x
		x = intrinsics.fused_mul_add(m[1, c], p.y, x)
		x = intrinsics.fused_mul_add(m[2, c], p.z, x)
		out[c] = translate ? x + m[3, c] : x
	}
	return
}

// Matrix4x4.CreateFromQuaternion.
@(private = "file")
net_from_quaternion :: proc "contextless" (q: quaternion128) -> matrix[4, 4]f32 {
	xx, yy, zz := q.x * q.x, q.y * q.y, q.z * q.z
	xy, wz, xz, wy, yz, wx := q.x * q.y, q.z * q.w, q.z * q.x, q.y * q.w, q.y * q.z, q.x * q.w
	return matrix[4, 4]f32 {
		1 - 2 * (yy + zz), 2 * (xy + wz), 2 * (xz - wy), 0,
		2 * (xy - wz), 1 - 2 * (zz + xx), 2 * (yz + wx), 0,
		2 * (xz + wy), 2 * (yz - wx), 1 - 2 * (yy + xx), 0,
		0, 0, 0, 1,
	}
}

// GltfMeshImporter.Triangulate: lists, strips and fans to triangle lists,
// strips and fans dropping degenerate triangles.
@(private = "file")
triangulate :: proc(indices: []i32, mode: int) -> (result: []i32, error: string) {
	if mode == 4 {
		if len(indices) % 3 != 0 {
			return nil, "Invalid glTF triangle count."
		}
		return slice.clone(indices), ""
	}
	if mode != 5 && mode != 6 {
		return nil, "glTF lines/points must be converted to triangle meshes before importing."
	}
	out := make([dynamic]i32, 0, len(indices) * 3)
	for i in 2 ..< len(indices) {
		a := mode == 6 ? indices[0] : indices[i - 2]
		b, c := indices[i - 1], indices[i]
		if mode == 5 && i & 1 != 0 {
			a, b = b, a
		}
		if a != b && b != c && a != c {
			append(&out, a, b, c)
		}
	}
	return out[:], ""
}

@(private = "file")
UV_Transform :: struct {
	present:  bool,
	offset:   [2]f32,
	scale:    [2]f32,
	rotation: f32,
}

// Bake KHR_texture_transform independently on each referenced set.
@(private = "file")
uv_transforms :: proc(material: json.Value, target: ^model.Source_Material, transforms: []UV_Transform) -> string {
	sg := object_of(object_of(material, "extensions"), "KHR_materials_pbrSpecularGlossiness")
	is_sg := is_object(sg)
	workflow := is_sg ? sg : object_of(material, "pbrMetallicRoughness")
	infos := [model.Texture_Slot]json.Value {
		.Color = object_of(workflow, is_sg ? "diffuseTexture" : "baseColorTexture"),
		.Roughness = object_of(workflow, is_sg ? "specularGlossinessTexture" : "metallicRoughnessTexture"),
		.Normal = object_of(material, "normalTexture"),
		.Occlusion = object_of(material, "occlusionTexture"),
		.Emission = object_of(material, "emissiveTexture"),
		.Metalness = nil,
		.Opacity = nil,
	}
	for info, slot in infos {
		if !is_object(info) {
			continue
		}
		transform := object_of(object_of(info, "extensions"), "KHR_texture_transform")
		set := int(number_of(transform, "texCoord", number_of(info, "texCoord", 0)))
		if set == 0 && len(transforms) == 0 {
			continue
		}
		if set < 0 || set >= len(transforms) {
			return "glTF texture refers to a missing UV set."
		}
		target.texture_uv[slot] = set
		t := UV_Transform{present = true}
		pair :: proc(transform: json.Value, name: string, fallback: [2]f32) -> [2]f32 {
			v := array_of(transform, name)
			return len(v) >= 2 ? [2]f32{f32(number(v[0])), f32(number(v[1]))} : fallback
		}
		t.offset = pair(transform, "offset", {})
		t.scale = pair(transform, "scale", {1, 1})
		t.rotation = f32(number_of(transform, "rotation", 0))
		if transforms[set].present && transforms[set] != t {
			return "Textures sharing a UV set use different transforms. Bake their transforms before importing."
		}
		transforms[set] = t
	}
	target.texture_uv[.Metalness] = target.texture_uv[.Roughness]
	return ""
}

@(private = "file")
is_object :: proc(v: json.Value) -> bool {
	_, ok := v.(json.Object)
	return ok
}

@(private = "file")
Character_Files :: struct {
	d:           ^Document,
	source_path: string,
	loader:      Loader,
	exists:      Exists,
	embedded:    ^[dynamic]model.Embedded_Texture,
	warnings:    ^[dynamic]string,
	error:       string,
}

// ModelImporter.DependencyPath: a relative URI against the model's folder.
@(private = "file")
dependency_path :: proc(model_path, uri: string) -> (path: string, ok: bool) {
	relative := unescape(uri)
	if model_path == "" || filepath.is_abs(relative) || strings.contains_rune(relative, ':') {
		return "", false
	}
	joined, _ := filepath.join({filepath.dir(model_path), relative})
	return joined, true
}

@(private = "file")
unescape :: proc(s: string) -> string {
	if !strings.contains_rune(s, '%') {
		return s
	}
	out := make([dynamic]byte, 0, len(s))
	hex :: proc(c: byte) -> int {
		switch c {
		case '0' ..= '9':
			return int(c - '0')
		case 'a' ..= 'f':
			return int(c - 'a' + 10)
		case 'A' ..= 'F':
			return int(c - 'A' + 10)
		}
		return -1
	}
	for i := 0; i < len(s); i += 1 {
		if s[i] == '%' && i + 2 < len(s) && hex(s[i + 1]) >= 0 && hex(s[i + 2]) >= 0 {
			append(&out, byte(hex(s[i + 1]) * 16 + hex(s[i + 2])))
			i += 2
		} else {
			append(&out, s[i])
		}
	}
	return string(out[:])
}

// A texture reference: a path beside the model (warning when missing), or
// the name of an embedded image ("gltf_image_N.png").
@(private = "file")
texture_of :: proc(f: ^Character_Files, info: json.Value) -> (name: string, ok: bool) {
	if !is_object(info) {
		return "", true
	}
	textures := array_of(f.d.root, "textures")
	images := array_of(f.d.root, "images")
	t := int(number_of(info, "index", -1))
	if t < 0 || t >= len(textures) {
		f.error = "Invalid glTF texture index."
		return "", false
	}
	texture := textures[t]
	webp := object_of(object_of(texture, "extensions"), "EXT_texture_webp")
	source := is_object(webp) ? webp : texture
	index := int(number_of(source, "source", -1))
	if index < 0 || index >= len(images) {
		f.error = "Invalid glTF image index."
		return "", false
	}
	image := images[index]
	uri := string_of(image, "uri")
	if uri != "" && !strings.has_prefix(strings.to_lower(uri, context.temp_allocator), "data:") {
		requested, relative := dependency_path(f.source_path, uri)
		if !relative {
			f.error = "Model dependencies must use local relative paths."
		return "", false
		}
		exists := f.exists == nil || f.exists(f.loader.data, uri)
		label := string_of(image, "name")
		if !exists && label != "" && filepath.base(label) == label {
			if f.exists != nil && f.exists(f.loader.data, label) {
				alternate, _ := dependency_path(f.source_path, label)
				append(f.warnings, strings.concatenate({"Texture '", uri, "' was recovered from '", label, "'."}))
				return alternate, true
			}
		}
		if !exists {
			append(f.warnings, strings.concatenate({"Texture '", uri, "' is missing."}))
		}
		return requested, true
	}
	mime := string_of(image, "mimeType")
	if mime == "" && uri != "" {
		end := strings.index_byte(uri, ';')
		mime = end > 5 ? uri[5:end] : ""
	}
	extension := ""
	switch mime {
	case "image/png":
		extension = ".png"
	case "image/jpeg":
		extension = ".jpg"
	case "image/webp":
		extension = ".webp"
	case:
		f.error = strings.concatenate({"Unsupported glTF image format: ", mime})
		return "", false
	}
	name = strings.concatenate({"gltf_image_", int_text(index), extension})
	for e in f.embedded {
		if strings.equal_fold(e.name, name) {
			return name, true
		}
	}
	bytes: []byte
	if view, has := object_get(image, "bufferView"); has {
		v := int(number(view))
		if v < 0 || v >= len(f.d.views) {
			f.error = "Invalid glTF image buffer view."
		return "", false
		}
		bv := f.d.views[v]
		buffer := int(number_of(bv, "buffer", 0))
		start := int(number_of(bv, "byteOffset", 0))
		length := int(number_of(bv, "byteLength", 0))
		if buffer >= len(f.d.buffers) || start + length > len(f.d.buffers[buffer]) {
			f.error = "Invalid glTF image buffer view."
		return "", false
		}
		bytes = f.d.buffers[buffer][start:][:length]
	} else {
		bytes = data_uri(uri)
	}
	append(f.embedded, model.Embedded_Texture{name = name, data = bytes})
	return name, true
}

// Every material of a loaded document with the textures it links, and the
// images the file embeds, for the weapon reader.
@(private)
document_materials :: proc(d: ^Document, source_path: string, loader: Loader) -> (materials: []model.Source_Material, embedded: []model.Embedded_Texture, error: string) {
	warnings := make([dynamic]string, context.temp_allocator)
	list := make([dynamic]model.Embedded_Texture)
	files := Character_Files{d, source_path, loader, nil, &list, &warnings, ""}
	out := make([dynamic]model.Source_Material)
	if !read_source_materials(&files, &out) {
		return nil, nil, files.error
	}
	return out[:], list[:], ""
}

// GltfMaterials.Read: every material with its PBR factors and textures;
// specular/glossiness converted, its inputs kept.
@(private = "file")
read_source_materials :: proc(f: ^Character_Files, out: ^[dynamic]model.Source_Material) -> bool {
	materials := array_of(f.d.root, "materials")
	number_f :: proc(v: json.Value, key: string, fallback: f32) -> f32 {
		value, found := object_get(v, key)
		if !found {
			return fallback
		}
		#partial switch _ in value {
		case json.Float, json.Integer:
			return f32(number(value))
		}
		return fallback
	}
	for m, i in materials {
		pbr := object_of(m, "pbrMetallicRoughness")
		extensions := object_of(m, "extensions")
		sg := object_of(extensions, "KHR_materials_pbrSpecularGlossiness")
		if is_object(sg) {
			pbr = nil
		}
		factor := array_of(pbr, "baseColorFactor")
		emissive := array_of(m, "emissiveFactor")
		alpha := string_of(m, "alphaMode")
		if alpha == "" {
			alpha = "OPAQUE"
		}
		r := model.SOURCE_MATERIAL_DEFAULT
		r.name = string_of(m, "name")
		if _, has := object_get(m, "name"); !has {
			r.name = strings.concatenate({"material_", int_text(i)})
		}
		r.authored_pbr = true
		r.unlit = is_object(object_of(extensions, "KHR_materials_unlit"))
		r.color_factor = len(factor) >= 3 ? [3]f32{f32(number(factor[0])), f32(number(factor[1])), f32(number(factor[2]))} : [3]f32{1, 1, 1}
		r.opacity_factor = len(factor) >= 4 ? f32(number(factor[3])) : 1
		r.color_texture = texture_of(f, object_of(pbr, "baseColorTexture")) or_return
		r.metallic_roughness_texture = texture_of(f, object_of(pbr, "metallicRoughnessTexture")) or_return
		r.metallic_factor = number_f(pbr, "metallicFactor", 1)
		r.roughness_factor = number_f(pbr, "roughnessFactor", 1)
		r.normal_texture = texture_of(f, object_of(m, "normalTexture")) or_return
		r.occlusion_texture = texture_of(f, object_of(m, "occlusionTexture")) or_return
		r.emissive_texture = texture_of(f, object_of(m, "emissiveTexture")) or_return
		r.normal_scale = number_f(object_of(m, "normalTexture"), "scale", 1)
		r.occlusion_strength = number_f(object_of(m, "occlusionTexture"), "strength", 1)
		r.emissive_factor = len(emissive) >= 3 ? [3]f32{f32(number(emissive[0])), f32(number(emissive[1])), f32(number(emissive[2]))} : {}
		r.emissive_strength = number_f(object_of(extensions, "KHR_materials_emissive_strength"), "emissiveStrength", 1)
		r.double_sided = bool_of(m, "doubleSided")
		r.alpha_test = alpha == "MASK"
		r.translucent = alpha == "BLEND"
		r.alpha_cutoff = number_f(m, "alphaCutoff", 0.5)
		finite :: proc(x: f32) -> bool {return x - x == 0}
		if !finite(r.emissive_strength) || r.emissive_strength < 0 || !finite(r.normal_scale) || !finite(r.occlusion_strength) || r.occlusion_strength < 0 || r.occlusion_strength > 1 {
			f.error = strings.concatenate({"Material '", r.name, "' has an invalid emission, normal or occlusion strength."})
			return false
		}
		if is_object(sg) {
			diffuse := array_of(sg, "diffuseFactor")
			specular := array_of(sg, "specularFactor")
			source := model.SPEC_GLOSS_DEFAULT
			if len(diffuse) >= 4 {
				source.diffuse_factor = {f32(number(diffuse[0])), f32(number(diffuse[1])), f32(number(diffuse[2])), f32(number(diffuse[3]))}
			}
			if len(specular) >= 3 {
				source.specular_factor = {f32(number(specular[0])), f32(number(specular[1])), f32(number(specular[2]))}
			}
			source.glossiness_factor = number_f(sg, "glossinessFactor", 1)
			source.diffuse_texture = texture_of(f, object_of(sg, "diffuseTexture")) or_return
			source.specular_glossiness_texture = texture_of(f, object_of(sg, "specularGlossinessTexture")) or_return
			color, opacity, metallic, roughness := model.spec_gloss_evaluate(source, {1, 1, 1, 1}, {1, 1, 1, 1})
			r.specular_glossiness = source
			r.color_texture = source.diffuse_texture
			r.color_factor = color
			r.opacity_factor = opacity
			r.metallic_roughness_texture = ""
			r.metallic_factor = metallic
			r.roughness_factor = roughness
		}
		append(out, r)
	}
	return true
}

@(private = "file")
scaled :: proc(m: matrix[4, 4]f32, s: f32) -> (out: matrix[4, 4]f32) {
	for column in 0 ..< 4 {
		for row in 0 ..< 4 {
			out[row, column] = m[row, column] * s
		}
	}
	return
}

// A file's materials with every map they name, in the file's order, and the
// images it embeds.
read_scene_materials :: proc(data: []byte, source_path: string, loader: Loader, allocator := context.allocator) -> (materials: []model.Source_Material, embedded: []model.Embedded_Texture, error: string) {
	context.allocator = allocator
	d: Document
	if error = load_document(&d, data, loader); error != "" {
		return
	}
	return document_materials(&d, source_path, loader)
}
