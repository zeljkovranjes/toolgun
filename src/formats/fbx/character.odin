package fbx

import "core:fmt"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../model"

// Reads an unrigged (or rigged) character the way the humanoid-rigger
// library's FbxModelImporter does: every Geometry once per model instancing
// it, its control points carried by that model's world and geometric
// transforms into the canonical space (X left, Y up, Z forward, centimetres,
// by the file's GlobalSettings axes and UnitScaleFactor), polygons fanned into
// triangles, normals, UVs and colours per corner, materials per triangle.
// HumanoidFacing then turns it upright and forward (the rigger's domain).
read_character :: proc(data: []byte, name, source_path: string, allocator := context.allocator, strip_rig := false) -> (c: model.Imported_Character, error: string) {
	context.allocator = allocator
	root: Node
	if root, error = parse(data); error != "" {
		return
	}
	s: Loaded
	if error = load_objects(&s, root); error != "" {
		return
	}
	// As the scene reader takes them: the file's own unit, else the one of the
	// program it was made in, else centimetres, which files break.
	unit, original: f64
	up_axis, up_sign, front_axis, front_sign, coord_axis, coord_sign := 1, 1, 2, 1, 0, 1
	if settings, ok := child(root, "GlobalSettings"); ok {
		if properties, has := child(settings, "Properties70"); has {
			for p in properties.children {
				switch prop_string(p, 0) {
				case "UnitScaleFactor":
					unit = prop_f64(p, 4)
				case "OriginalUnitScaleFactor":
					original = prop_f64(p, 4)
				case "UpAxis":
					up_axis = int(prop_int(p, 4))
				case "UpAxisSign":
					up_sign = int(prop_int(p, 4))
				case "FrontAxis":
					front_axis = int(prop_int(p, 4))
				case "FrontAxisSign":
					front_sign = int(prop_int(p, 4))
				case "CoordAxis":
					coord_axis = int(prop_int(p, 4))
				case "CoordAxisSign":
					coord_sign = int(prop_int(p, 4))
				}
			}
		}
	}
	stated := unit != 0 || original > 0
	if unit == 0 {
		unit = original > 0 ? original : 1
	}
	unit_cm := f32(unit)
	if !(unit_cm > 0) || unit_cm - unit_cm != 0 {
		return {}, "Invalid FBX units."
	}
	for axis in ([3]int{up_axis, front_axis, coord_axis}) {
		if axis < 0 || axis > 2 {
			return {}, "Invalid FBX axis."
		}
	}
	Axes :: struct {
		coord, up, front:                int,
		coord_sign, up_sign, front_sign: f32,
	}
	axes := Axes{coord_axis, up_axis, front_axis, f32(coord_sign), f32(up_sign), f32(front_sign)}
	direction :: proc(a: Axes, v: [3]f32) -> [3]f32 {
		return {v[a.coord] * a.coord_sign, v[a.up] * a.up_sign, v[a.front] * a.front_sign}
	}
	axis_determinant := linalg.dot(linalg.cross(direction(axes, {1, 0, 0}), direction(axes, {0, 1, 0})), direction(axes, {0, 0, 1}))
	if abs(axis_determinant) != 1 {
		return {}, "Invalid FBX coordinate system."
	}

	material_of: map[int]int
	uv_names := make([dynamic][model.Texture_Slot]string, context.temp_allocator)
	c.materials, material_of = read_source_materials(&s, root, &uv_names)

	// Meshes the file hides (an outfit's other tops, say) are marked hidden,
	// so the character looks as the file does when opened; a file that hides
	// them all shows them all.
	hides, shows := false, false
	for connection in s.connections {
		if connection.child < 0 || connection.parent < 0 || connection.property != "" {
			continue
		}
		geo, owner := s.objects[connection.child], s.objects[connection.parent]
		if geo.class == "Geometry" && geo.sub == "Mesh" && owner.class == "Model" && has_faces(geo.node) {
			if property_number(&s, owner, "Visibility", 1) == 0 {
				hides = true
			} else {
				shows = true
			}
		}
	}
	hidden_names := make([dynamic]string, context.temp_allocator)

	parts := make([dynamic]model.Corner_Mesh)
	geometry_of := make([dynamic]int, context.temp_allocator)
	for geo, g in s.objects {
		if geo.class != "Geometry" || geo.sub != "Mesh" || !has_faces(geo.node) {
			continue
		}
		vertices_node, has_vertices := child(geo.node, "Vertices")
		if !has_vertices {
			continue
		}
		xyz := node_array(vertices_node)
		if xyz.count == 0 {
			continue
		}
		if xyz.count % 3 != 0 {
			return {}, "Invalid FBX vertex array."
		}
		point_count := xyz.count / 3
		p, _ := child(geo.node, "PolygonVertexIndex")
		polygon := node_array(p)
		indices := make([dynamic]i32, 0, polygon.count * 2, context.temp_allocator)
		corners := make([dynamic]i32, 0, polygon.count * 2, context.temp_allocator)
		polygons := make([dynamic]i32, 0, polygon.count * 2, context.temp_allocator)
		face_start, polygon_id := 0, 0
		for corner in 0 ..< polygon.count {
			encoded := element_int(polygon, corner)
			point := encoded < 0 ? ~encoded : encoded
			if point < 0 || int(point) >= point_count {
				return {}, "Invalid FBX polygon vertex."
			}
			if encoded >= 0 {
				continue
			}
			size := corner + 1 - face_start
			if size < 3 {
				return {}, "FBX contains a face with fewer than three vertices."
			}
			for j in 1 ..< size - 1 {
				for k in ([3]int{face_start, face_start + j, face_start + j + 1}) {
					raw := element_int(polygon, k)
					append(&indices, i32(raw < 0 ? ~raw : raw))
					append(&corners, i32(k))
					append(&polygons, i32(polygon_id))
				}
			}
			face_start = corner + 1
			polygon_id += 1
		}
		if face_start != polygon.count {
			return {}, "Unterminated FBX polygon."
		}
		normal_channel, normal_error := read_channel(geo.node, "LayerElementNormal", "Normals", "NormalsIndex", 3)
		uv_layers, uv_error := channel_layers(geo.node, "LayerElementUV")
		color_channel, color_error := read_channel(geo.node, "LayerElementColor", "Colors", "ColorIndex", 4)
		for e in ([3]string{normal_error, uv_error, color_error}) {
			if e != "" {
				return {}, e
			}
		}
		n := len(indices)
		source_normals := normal_channel.present ? make([][3]f32, n, context.temp_allocator) : nil
		source_uvs := make([]model.UV_Set, len(uv_layers))
		for layer, i in uv_layers {
			channel, problem := channel_data(layer, "LayerElementUV", "UV", "UVIndex", 2)
			if problem != "" {
				return {}, problem
			}
			if label, ok := child(layer, "Name"); ok {
				source_uvs[i].name = prop_string(label, 0)
			}
			source_uvs[i].values = make([][2]f32, n)
			for k in 0 ..< n {
				components: [4]f32
				if error = channel_copy(channel, int(indices[k]), int(corners[k]), int(polygons[k]), &components); error != "" {
					return
				}
				source_uvs[i].values[k] = components.xy
			}
		}
		source_colors: [][4]f32 = color_channel.present ? make([][4]f32, n) : nil
		for k in 0 ..< n {
			components: [4]f32
			if normal_channel.present {
				if error = channel_copy(normal_channel, int(indices[k]), int(corners[k]), int(polygons[k]), &components); error != "" {
					return
				}
				source_normals[k] = components.xyz
			}
			if color_channel.present {
				if error = channel_copy(color_channel, int(indices[k]), int(corners[k]), int(polygons[k]), &components); error != "" {
					return
				}
				source_colors[k] = components
			}
		}
		shapes, shape_normals := read_blend_shapes(&s, g, point_count)
		// The models instancing this geometry, or none.
		instances := make([dynamic]int, 0, 1, context.temp_allocator)
		for connection in s.connections {
			if connection.child == g && connection.parent >= 0 && connection.property == "" && s.objects[connection.parent].class == "Model" {
				append(&instances, connection.parent)
			}
		}
		if len(instances) == 0 {
			append(&instances, -1)
		}
		triangle_polygons := make([]i32, n / 3, context.temp_allocator)
		for t in 0 ..< n / 3 {
			triangle_polygons[t] = polygons[t * 3]
		}
		for instance in instances {
			hidden := hides && shows && instance >= 0 && property_number(&s, s.objects[instance], "Visibility", 1) == 0
			if hidden {
				append(&hidden_names, s.objects[instance].name)
			}
			matrix_ := linalg.MATRIX4F32_IDENTITY
			if instance >= 0 {
				matrix_ = rest_world(&s, instance) * geometric(&s, s.objects[instance])
			}
			vertices := make([][3]f32, point_count)
			for i in 0 ..< point_count {
				p := [4]f32{f32(element(xyz, i * 3)), f32(element(xyz, i * 3 + 1)), f32(element(xyz, i * 3 + 2)), 1}
				vertices[i] = direction(axes, (matrix_ * p).xyz) * unit_cm
			}
			determinant := linalg.determinant(matrix_)
			if determinant == 0 {
				return {}, "FBX mesh has a singular transform."
			}
			normal_matrix := linalg.transpose(linalg.inverse(matrix_))
			normals: [][3]f32 = normal_channel.present ? make([][3]f32, n) : nil
			normal_lengths := shape_normals && normal_channel.present ? make([]f32, point_count, context.temp_allocator) : nil
			for &normal, k in normals {
				m := direction(axes, (normal_matrix * [4]f32{source_normals[k].x, source_normals[k].y, source_normals[k].z, 0}).xyz)
				length_sq := linalg.dot(m, m)
				length := length_sq > 1e-12 ? linalg.sqrt(length_sq) : 0
				normal = length > 0 ? m / length : {}
				if normal_lengths != nil && normal_lengths[indices[k]] == 0 {
					normal_lengths[indices[k]] = length
				}
			}
			morphs := make([]model.Morph, len(shapes))
			for shape, i in shapes {
				morph := &morphs[i]
				morph.name = shape.name
				morph.deltas = make([][3]f32, point_count)
				if shape.normals.count > 0 {
					morph.normal_deltas = make([][3]f32, point_count)
				}
				for row in 0 ..< shape.count {
					point, d, dn := shape_offset(shape, row)
					if point < 0 || point >= point_count {
						return {}, "Invalid FBX shape vertex."
					}
					morph.deltas[point] = direction(axes, (matrix_ * d).xyz) * unit_cm
					if dn != {} {
						turn := direction(axes, (normal_matrix * dn).xyz)
						length := normal_lengths != nil ? normal_lengths[point] : 0
						morph.normal_deltas[point] = length > 0 ? turn / length : turn
					}
				}
			}
			triangles := make([]i32, n)
			copy(triangles, indices[:])
			uvs, colors := source_uvs, source_colors
			if instance >= 0 && len(instances) > 1 {
				uvs = slice.clone(source_uvs)
				for &set in uvs {
					set.values = slice.clone(set.values)
				}
				if colors != nil {
					colors = make([][4]f32, n)
					copy(colors, source_colors)
				}
			}
			if determinant * axis_determinant < 0 {
				for t := 0; t < n; t += 3 {
					triangles[t + 1], triangles[t + 2] = triangles[t + 2], triangles[t + 1]
					if normals != nil {
						normals[t + 1], normals[t + 2] = normals[t + 2], normals[t + 1]
					}
					for set in uvs {
						set.values[t + 1], set.values[t + 2] = set.values[t + 2], set.values[t + 1]
					}
					if colors != nil {
						colors[t + 1], colors[t + 2] = colors[t + 2], colors[t + 1]
					}
				}
			}
			part_name := instance >= 0 ? s.objects[instance].name : geo.name
			slots := make([dynamic]int, 0, 4, context.temp_allocator)
			if instance >= 0 {
				for connection in s.connections {
					if connection.parent == instance && connection.property == "" {
						if index, is_material := material_of[connection.child]; is_material {
							append(&slots, index)
						}
					}
				}
			}
			for index in slots {
				for label, slot in uv_names[index] {
					if label != "" {
						for set, j in uvs {
							if set.name == label {
								c.materials[index].texture_uv[slot] = j
								break
							}
						}
					}
				}
			}
			face_materials: []i32
			face_materials, error = assign_materials(geo.node, triangle_polygons, slots[:])
			if error != "" {
				return
			}
			if !strip_rig {
				append(&geometry_of, g)
			}
			append(&parts, model.Corner_Mesh {
				name = part_name,
				vertices = vertices,
				morphs = morphs,
				triangles = triangles,
				kind = model.classify_mesh(part_name),
				hidden = hidden,
				corner_normals = normals,
				uv_sets = uvs,
				corner_colors = colors,
				triangle_materials = face_materials,
			})
		}
	}

	if len(hidden_names) > 0 {
		warnings := make([dynamic]string, 0, len(c.import_warnings) + 1)
		append(&warnings, ..c.import_warnings)
		append(&warnings, fmt.aprintf("The file hides %d %s: %s. A VMDL keeps each as a body group that is off until you switch it on; other formats leave them out.", len(hidden_names), len(hidden_names) == 1 ? "mesh" : "meshes", strings.join(hidden_names[:], ", ", context.temp_allocator)))
		c.import_warnings = warnings[:]
	}

	c.name = name
	c.source_path = source_path
	c.meshes = parts[:]
	c.embedded_textures = read_embedded(root)
	c.source_up_axis = up_axis
	c.source_unit_cm, c.source_unit_stated = unit_cm, stated
	if strip_rig {
		return c, ""
	}

	// Keep the rigger's file-order indices, but resolve the bind pose in
	// parent order just as the retargeter does. A saved pose can differ
	// from the surface's pose, especially on constrained arms and fingers.
	bone_models := make([dynamic]int, 0, 16, context.temp_allocator)
	bone_index := make(map[int]int, 16, context.temp_allocator)
	for o, i in s.objects {
		if o.class == "Model" && (o.sub == "LimbNode" || o.sub == "Root") {
			bone_index[i] = len(bone_models)
			append(&bone_models, i)
		}
	}
	has_skin := false
	for o in s.objects {
		if o.sub == "Cluster" {
			has_skin = true
			break
		}
	}
	if has_skin && len(bone_models) > 0 {
		context.allocator = context.temp_allocator
		select_bones(&s)
		bone_rest_worlds(&s)
	}
	bones := make([]model.Source_Bone, len(bone_models))
	for m, b in bone_models {
		parent := -1
		if p := s.parent_model[m]; p >= 0 {
			parent = bone_index[p] or_else -1
		}
		world := has_skin && s.bone_of[m] >= 0 ? s.bone_world[s.bone_of[m]] : rest_world(&s, m)
		turned := linalg.MATRIX4F32_IDENTITY
		for k in 0 ..< 3 {
			axis := direction(axes, world[k].xyz)
			turned[0, k], turned[1, k], turned[2, k] = axis.x, axis.y, axis.z
		}
		bones[b] = {
			name     = s.objects[m].name,
			parent   = parent,
			position = direction(axes, world[3].xyz) * unit_cm,
			rotation = model.transform_from_matrix(turned).rotation,
		}
	}
	c.existing_bones = bones
	c.has_existing_skin = has_skin
	if has_skin && len(bones) > 0 && len(bones) <= 65536 {
		c.existing_skin = character_skin(&s, parts[:], geometry_of[:], bone_index)
	}
	return c, ""
}

// Blender exports custom rig widgets as edge-only meshes. They have no
// renderable surface and must not affect visibility, bounds or skin coverage.
@(private = "file")
has_faces :: proc(geometry: Node) -> bool {
	p, ok := child(geometry, "PolygonVertexIndex")
	return ok && node_array(p).count > 0
}

// Keep weights in control-point order. Unlike rendering, the rigger doesn't
// need bind matrices or duplicated seam vertices. Instances share the rows.
@(private)
character_skin :: proc(s: ^Loaded, parts: []model.Corner_Mesh, geometry_of: []int, bone_index: map[int]int) -> [][]Influence {
	skin := make([][]Influence, len(parts))
	links := make(map[int]int, len(s.connections), context.temp_allocator)
	bones := make(map[int]int, len(bone_index), context.temp_allocator)
	for c in s.connections {
		if c.parent < 0 || c.property != "" {
			continue
		}
		switch s.objects[c.child].sub {
		case "Skin", "Cluster":
			links[c.child] = c.parent
		case:
			if b, ok := bone_index[c.child]; ok && s.objects[c.parent].sub == "Cluster" {
				bones[c.parent] = b
			}
		}
	}
	part_of := make(map[int]int, len(parts), context.temp_allocator)
	for g, i in geometry_of {
		part_of[g] = i
	}
	for o, i in s.objects {
		b, ok := bones[i]
		if !ok {
			continue
		}
		deformer := links[i] or_else -1
		geometry := links[deformer] or_else -1
		part, found := part_of[geometry]
		indexes, has_indexes := child(o.node, "Indexes")
		weights, has_weights := child(o.node, "Weights")
		if !found || !has_indexes || !has_weights {
			continue
		}
		if skin[part] == nil {
			skin[part] = make([]Influence, len(parts[part].vertices))
		}
		ix, w := node_array(indexes), node_array(weights)
		for j in 0 ..< min(ix.count, w.count) {
			v, weight := int(element_int(ix, j)), f32(element(w, j))
			if v >= 0 && v < len(skin[part]) && weight > 0 && weight <= 1 {
				model.add_influence(&skin[part][v], u16(b), weight)
			}
		}
	}
	for g, i in geometry_of {
		skin[i] = skin[part_of[g]]
		if i != part_of[g] {
			continue
		}
		for row in skin[i] {
			if row.weights != {} {
				continue
			}
			donors := make([]int, len(skin[i]), context.temp_allocator)
			for source, v in skin[i] {
				donors[v] = source.weights == {} ? -1 : v
			}
			model.skin_donors(donors, parts[i].triangles)
			for from, v in donors {
				if from >= 0 && from != v {
					skin[i][v] = skin[i][from]
				}
			}
			break
		}
	}
	return skin
}

// A per-corner layer of a geometry (FbxMeshChannel).
@(private)
Mesh_Channel :: struct {
	present:  bool,
	label:    string,
	mapping:  string,
	direct:   bool,
	values:   Prop,
	indices:  Prop,
	width:    int,
}

// Layer order defines the channel slots; TypedIndex references a data
// element, not necessarily its position among the Geometry's children.
@(private)
channel_layers :: proc(geometry: Node, type: string, first_only := false) -> ([]Node, string) {
	Link :: struct { layer, index: int }
	links := make([dynamic]Link, context.temp_allocator)
	elements := make([dynamic]Node, context.temp_allocator)
	for layer in geometry.children {
		if layer.name == type {
			append(&elements, layer)
		}
		if layer.name != "Layer" {
			continue
		}
		for entry in layer.children {
			if entry.name != "LayerElement" {
				continue
			}
			if t, ok := child(entry, "Type"); ok && prop_string(t, 0) == type {
				if index, has := child(entry, "TypedIndex"); has {
					append(&links, Link{int(prop_int(layer, 0)), int(prop_int(index, 0))})
				}
			}
		}
	}
	slice.stable_sort_by(links[:], proc(a, b: Link) -> bool {return a.layer < b.layer})
	slice.stable_sort_by(elements[:], proc(a, b: Node) -> bool {return prop_int(a, 0) < prop_int(b, 0)})
	ordered := make([dynamic]Node, 0, len(elements), context.temp_allocator)
	used := make([]bool, len(elements), context.temp_allocator)
	for link in links {
		found := false
		for element, i in elements {
			if int(prop_int(element, 0)) == link.index {
				if !used[i] {
					append(&ordered, element)
					used[i] = true
				}
				found = true
				break
			}
		}
		if !found {
			return nil, strings.concatenate({"Missing FBX ", type, " layer."})
		}
		if first_only {
			return ordered[:], ""
		}
	}
	// Some writers omit Layer records entirely or link only the first map.
	for element, i in elements {
		if !used[i] {
			append(&ordered, element)
		}
	}
	return ordered[:], ""
}

@(private)
read_channel :: proc(geometry: Node, type, values_name, index_name: string, width: int) -> (Mesh_Channel, string) {
	layers, error := channel_layers(geometry, type, true)
	if error != "" || len(layers) == 0 {
		return {}, error
	}
	return channel_data(layers[0], type, values_name, index_name, width)
}

@(private)
channel_data :: proc(layer: Node, type, values_name, index_name: string, width: int) -> (c: Mesh_Channel, error: string) {
	c = {present = true, label = type, width = width}
	if m, ok := child(layer, "MappingInformationType"); ok {
		c.mapping = prop_string(m, 0)
	}
	reference := ""
	if r, ok := child(layer, "ReferenceInformationType"); ok {
		reference = prop_string(r, 0)
	}
	if v, ok := child(layer, values_name); ok {
		c.values = node_array(v)
	}
	if i, ok := child(layer, index_name); ok {
		c.indices = node_array(i)
	} else if i2, ok2 := child(layer, strings.concatenate({values_name, "Index"}, context.temp_allocator)); ok2 {
		c.indices = node_array(i2)
	}
	if c.values.count % width != 0 {
		return {}, strings.concatenate({"Invalid FBX ", type, " values."})
	}
	for k in 0 ..< c.values.count {
		x := f32(element(c.values, k))
		if x - x != 0 {
			return {}, strings.concatenate({"Invalid FBX ", type, " values."})
		}
	}
	switch c.mapping {
	case "ByVertice", "ByVertex", "ByControlPoint", "ByPolygonVertex", "ByPolygon", "AllSame":
	case:
		return {}, strings.concatenate({"Unsupported FBX ", type, " mapping: ", c.mapping, "."})
	}
	switch reference {
	case "Direct":
		c.direct = true
	case "IndexToDirect", "Index":
	case:
		return {}, strings.concatenate({"Unsupported FBX ", type, " indexing: ", reference, "."})
	}
	return c, ""
}

@(private)
channel_copy :: proc(c: Mesh_Channel, control_point, corner, polygon: int, out: ^[4]f32) -> (error: string) {
	index: int
	switch c.mapping {
	case "ByPolygonVertex":
		index = corner
	case "ByPolygon":
		index = polygon
	case "AllSame":
		index = 0
	case:
		index = control_point
	}
	if !c.direct {
		if index < 0 || index >= c.indices.count {
			return strings.concatenate({"Invalid FBX ", c.label, " index array."})
		}
		index = int(element_int(c.indices, index))
	}
	if index < 0 || index >= c.values.count / c.width {
		return strings.concatenate({"FBX ", c.label, " refers to a missing value."})
	}
	for k in 0 ..< c.width {
		out[k] = f32(element(c.values, index * c.width + k))
	}
	return ""
}

// FbxMaterials.Assign: each triangle's material from the geometry's material
// layer and the model's material slots.
@(private)
assign_materials :: proc(geometry: Node, triangle_polygons: []i32, slots: []int) -> (result: []i32, error: string) {
	layer, has_layer := child(geometry, "LayerElementMaterial")
	if !has_layer {
		if len(slots) > 1 {
			return nil, "FBX mesh has multiple materials without polygon assignments."
		}
		if len(slots) == 0 {
			return nil, ""
		}
		result = make([]i32, len(triangle_polygons))
		for &r in result {
			r = i32(slots[0])
		}
		return result, ""
	}
	mapping := ""
	if m, ok := child(layer, "MappingInformationType"); ok {
		mapping = prop_string(m, 0)
	}
	if mapping != "AllSame" && mapping != "ByPolygon" {
		return nil, strings.concatenate({"Unsupported FBX material mapping: ", mapping})
	}
	indices: Prop
	if i, ok := child(layer, "Materials"); ok {
		indices = node_array(i)
	}
	result = make([]i32, len(triangle_polygons))
	for p, t in triangle_polygons {
		index := mapping == "AllSame" ? 0 : int(p)
		if index >= indices.count {
			return nil, "Missing FBX polygon material index."
		}
		slot := int(element_int(indices, index))
		if slot == -1 || len(slots) == 0 {
			result[t] = -1
			continue
		}
		if slot < 0 || slot >= len(slots) {
			return nil, "Invalid FBX material slot."
		}
		result[t] = i32(slots[slot])
	}
	return result, ""
}

// The first child whose name matches without case.
@(private)
child_fold :: proc(node: Node, name: string) -> (found: Node, ok: bool) {
	for c in node.children {
		if strings.equal_fold(c.name, name) {
			return c, true
		}
	}
	return {}, false
}

// FbxMaterials.ReadEmbedded: Video and Texture contents by their file name.
@(private)
read_embedded :: proc(root: Node) -> []model.Embedded_Texture {
	objects, ok := child(root, "Objects")
	if !ok {
		return nil
	}
	list := make([dynamic]model.Embedded_Texture)
	for node in objects.children {
		if node.name != "Video" && node.name != "Texture" {
			continue
		}
		content, has_content := child(node, "Content")
		if !has_content || len(content.props) == 0 || content.props[0].kind != 'R' || len(content.props[0].data) == 0 {
			continue
		}
		file, has_file := child_fold(node, "RelativeFilename")
		if !has_file {
			file, has_file = child_fold(node, "Filename")
		}
		path := has_file ? prop_string(file, 0) : ""
		if strings.trim_space(path) == "" {
			continue
		}
		path, _ = strings.replace_all(path, "\\", "/")
		replaced := false
		for &e in list {
			if strings.equal_fold(e.name, path) {
				e.data = content.props[0].data
				replaced = true
			}
		}
		if !replaced {
			append(&list, model.Embedded_Texture{name = path, data = content.props[0].data})
		}
	}
	return list[:]
}

// FbxMaterials.Read: every Material object (in file order) with its colour,
// emission, sidedness, vertex colours and the textures linked to its slots.
// material_of maps a material's object index to its place in the list.
@(private)
read_source_materials :: proc(s: ^Loaded, root: Node, uv_names: ^[dynamic][model.Texture_Slot]string = nil) -> (materials: []model.Source_Material, material_of: map[int]int) {
	// Blender puts roughness and metalness maps in legacy Phong channels.
	blender := strings.contains(creator_name(root), "Blender")
	list := make([dynamic]model.Source_Material)
	material_of = make(map[int]int, 16)
	textures := make(map[int]string, 16, context.temp_allocator)
	videos := make(map[int]string, 16, context.temp_allocator)
	double_sided_models := make(map[int]bool, 16, context.temp_allocator)
	for o, i in s.objects {
		switch o.class {
		case "Model":
			if culling, ok := child(o.node, "Culling"); ok && strings.equal_fold(prop_string(culling, 0), "CullingOff") {
				double_sided_models[i] = true
			}
		case "Material":
			m := model.SOURCE_MATERIAL_DEFAULT
			m.name = o.name
			m.color_factor = material_color(o.node)
			if properties, ok := child(o.node, "Properties70"); ok {
				emission, factor: Node
				has_emission, has_factor := false, false
				for p in properties.children {
					name := prop_string(p, 0)
					if !has_emission && name == "EmissiveColor" {
						emission, has_emission = p, true
					}
					if !has_factor && name == "EmissiveFactor" {
						factor, has_factor = p, true
					}
				}
				if has_emission && len(emission.props) >= 7 {
					m.authored_emission = true
					m.emissive_factor = {f32(prop_f64(emission, 4)), f32(prop_f64(emission, 5)), f32(prop_f64(emission, 6))}
					m.emissive_strength = has_factor && len(factor.props) >= 5 ? f32(prop_f64(factor, 4)) : 1
				}
			}
			material_of[i] = len(list)
			append(&list, m)
		case "Texture", "Video":
			file, has_file := child_fold(o.node, "RelativeFilename")
			if !has_file {
				file, has_file = child_fold(o.node, "FileName")
			}
			if has_file && len(file.props) > 0 && file.props[0].kind == 'S' {
				if o.class == "Texture" {
					textures[i] = prop_string(file, 0)
				} else {
					videos[i] = prop_string(file, 0)
				}
			}
		}
	}
	if uv_names != nil {
		resize(uv_names, len(list))
	}
	// Video objects commonly carry the only usable file name and parent a Texture.
	for c in s.connections {
		if c.parent < 0 || c.property != "" {
			continue
		}
		if file, ok := videos[c.child]; ok {
			if _, has := textures[c.parent]; !has {
				textures[c.parent] = file
			}
		}
	}
	colored_models := make(map[int]bool, 16, context.temp_allocator)
	for c in s.connections {
		if c.parent >= 0 && c.property == "" && s.objects[c.child].class == "Geometry" && has_vertex_colors(s.objects[c.child].node) {
			colored_models[c.parent] = true
		}
	}
	for c in s.connections {
		if c.parent < 0 {
			continue
		}
		material_index, is_material := material_of[c.child]
		if c.property == "" && is_material {
			if colored_models[c.parent] {
				list[material_index].vertex_colors = true
			}
			if double_sided_models[c.parent] {
				list[material_index].double_sided = true
			}
		}
		file, is_texture := textures[c.child]
		target, has_target := material_of[c.parent]
		if !is_texture || !has_target {
			continue
		}
		m := &list[target]
		channel := c.property != "" ? c.property : "DiffuseColor"
		bind :: proc(names: ^[dynamic][model.Texture_Slot]string, index: int, texture: Node, slot: model.Texture_Slot) {
			if names == nil {
				return
			}
			if props, ok := child(texture, "Properties70"); ok {
				for p in props.children {
					if prop_string(p, 0) == "UVSet" && len(p.props) > 4 {
						names^[index][slot] = prop_string(p, 4)
						break
					}
				}
			}
		}
		has :: proc(s, word: string) -> bool {
			return model.contains_fold(s, word)
		}
		switch {
		case has(channel, "transparent") || has(channel, "transparency") || has(channel, "opacity") || has(channel, "alpha"):
			if m.opacity_texture == "" {
				m.opacity_texture = file
				bind(uv_names, target, s.objects[c.child].node, .Opacity)
			}
			m.translucent = true
		case has(channel, "normal") || has(channel, "bump"):
			if m.normal_texture == "" {
				m.normal_texture = file
				bind(uv_names, target, s.objects[c.child].node, .Normal)
			}
		case has(channel, "rough") || has(channel, "gloss") || blender && (channel == "ShininessExponent" || channel == "Shininess"):
			if m.roughness_texture == "" {
				m.roughness_texture = file
				bind(uv_names, target, s.objects[c.child].node, .Roughness)
			}
		case has(channel, "metal") || blender && channel == "ReflectionFactor":
			if m.metalness_texture == "" {
				m.metalness_texture = file
				bind(uv_names, target, s.objects[c.child].node, .Metalness)
			}
		case has(channel, "occlusion") || has(channel, "ambient"):
			if m.occlusion_texture == "" {
				m.occlusion_texture = file
				bind(uv_names, target, s.objects[c.child].node, .Occlusion)
			}
		case has(channel, "emissive") || has(channel, "emission"):
			if m.emissive_texture == "" {
				m.emissive_texture = file
				bind(uv_names, target, s.objects[c.child].node, .Emission)
			}
		case has(channel, "diffuse") || has(channel, "color"):
			if m.color_texture == "" {
				m.color_texture = file
				bind(uv_names, target, s.objects[c.child].node, .Color)
			}
		}
	}
	return list[:], material_of
}

// FbxMaterialColor.Read: DiffuseColor times DiffuseFactor, else the legacy
// Diffuse, clamped to 0..1; none when absent or not finite.
@(private)
material_color :: proc(material: Node) -> Maybe([3]f32) {
	properties, ok := child(material, "Properties70")
	if !ok {
		return nil
	}
	color, legacy, factor: Node
	has_color, has_legacy, has_factor := false, false, false
	for p in properties.children {
		switch prop_string(p, 0) {
		case "DiffuseColor":
			if !has_color {
				color, has_color = p, true
			}
		case "Diffuse":
			if !has_legacy {
				legacy, has_legacy = p, true
			}
		case "DiffuseFactor":
			if !has_factor {
				factor, has_factor = p, true
			}
		}
	}
	if !has_color {
		color, has_color = legacy, has_legacy
	}
	if !has_color || len(color.props) < 7 {
		return nil
	}
	value := [3]f32{f32(prop_f64(color, 4)), f32(prop_f64(color, 5)), f32(prop_f64(color, 6))}
	if prop_string(color, 0) == "DiffuseColor" && has_factor && len(factor.props) >= 5 {
		value *= f32(prop_f64(factor, 4))
	}
	if value.x - value.x != 0 || value.y - value.y != 0 || value.z - value.z != 0 {
		return nil
	}
	return [3]f32{clamp(value.x, 0, 1), clamp(value.y, 0, 1), clamp(value.z, 0, 1)}
}

// FbxMaterialColor.HasVertexColors: a colour layer that is not all white.
@(private)
has_vertex_colors :: proc(geometry: Node) -> bool {
	for layer in geometry.children {
		if layer.name != "LayerElementColor" {
			continue
		}
		colors, ok := child(layer, "Colors")
		if !ok {
			continue
		}
		values := node_array(colors)
		for i in 0 ..< values.count {
			if i % 4 != 3 && abs(f32(element(values, i)) - 1) > 1e-6 {
				return true
			}
		}
	}
	return false
}

// A file's materials with every map they name, in the order read lists them,
// and the textures it embeds.
read_scene_materials :: proc(data: []byte, allocator := context.allocator) -> (materials: []model.Source_Material, embedded: []model.Embedded_Texture, error: string) {
	context.allocator = allocator
	root: Node
	if root, error = parse(data); error != "" {
		return
	}
	s: Loaded
	if error = load_objects(&s, root); error != "" {
		return
	}
	all, material_of := read_source_materials(&s, root)
	list := make([dynamic]model.Source_Material)
	seen := make(map[int]bool, 16, context.temp_allocator)
	for o, i in s.objects {
		if o.class != "Model" || o.sub != "Mesh" {
			continue
		}
		for c in s.connections {
			if c.parent == i && s.objects[c.child].class == "Material" && !seen[c.child] {
				seen[c.child] = true
				append(&list, all[material_of[c.child]])
			}
		}
	}
	return list[:], read_embedded(root), ""
}
