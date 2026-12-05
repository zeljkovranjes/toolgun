package fbx

import "core:math/linalg"

import "../model"

// A file's whole node tree as an engine importing it sees it (Unity's model
// importer makes a GameObject per node): every Model with its rest local
// matrix, the mesh it holds, and the bone it is. Meshes come as read gives
// them (model space, rest pose); mesh_world carries a rigid mesh's node, so
// its points in the node's own space are inverse(mesh_world) * position.
// Nodes sit where Unity puts them: at their rotation pivot, with the pivots
// and the geometric offset baked into their meshes.
Hierarchy_Node :: struct {
	name:   string,
	// Index of the parent node, -1 under the scene root.
	parent: int,
	local:  matrix[4, 4]f32,
	// Into Hierarchy.scene.meshes, -1 for none.
	mesh:   int,
	// Into the skeleton's bones, -1 when the node is not one.
	bone:   int,
	// Light, Camera, Null, LimbNode, Mesh...
	kind:   string,
}

Hierarchy :: struct {
	nodes:          []Hierarchy_Node,
	scene:          model.Scene,
	// Per mesh: its node's rest world matrix, and whether a skin moves it.
	mesh_world:     []matrix[4, 4]f32,
	mesh_skinned:   []bool,
	// Per mesh, the node it belongs to.
	mesh_node:      []int,
	// Per mesh part, the name of the material it draws with ("" for none).
	part_materials: [][]string,
}

read_hierarchy :: proc(data: []byte, allocator := context.allocator) -> (h: Hierarchy, error: string) {
	context.allocator = allocator
	s: Loaded
	if error = load(&s, data, true); error != "" {
		return
	}
	h.scene.skeleton = s.skeleton
	h.scene.clips = clip_infos(&s)

	node_of := make([]int, len(s.objects), context.temp_allocator)
	nodes := make([dynamic]Hierarchy_Node)
	// Parents first: depth-first from the roots in file order.
	children := make([][dynamic]int, len(s.objects), context.temp_allocator)
	for p, i in s.parent_model {
		if p >= 0 {
			append(&children[p], i)
		}
	}
	Visit :: struct {
		s:        ^Loaded,
		children: [][dynamic]int,
		node_of:  []int,
		nodes:    ^[dynamic]Hierarchy_Node,
	}
	visit :: proc(v: ^Visit, index, parent: int) {
		o := v.s.objects[index]
		v.node_of[index] = len(v.nodes)
		append(v.nodes, Hierarchy_Node{name = o.name, parent = parent, local = unity_local(v.s, index), mesh = -1, bone = v.s.bone_of[index], kind = o.sub})
		self := len(v.nodes) - 1
		for c in v.children[index] {
			visit(v, c, self)
		}
	}
	v := Visit{&s, children, node_of, &nodes}
	for o, i in s.objects {
		if o.class == "Model" && s.parent_model[i] < 0 {
			visit(&v, i, -1)
		}
	}
	h.nodes = nodes[:]

	meshes := make([dynamic]model.Mesh)
	materials := make([dynamic]model.Material)
	textures := make([dynamic]model.Texture_Source)
	mesh_world := make([dynamic]matrix[4, 4]f32)
	mesh_skinned := make([dynamic]bool)
	mesh_node := make([dynamic]int)
	part_materials := make([dynamic][]string)
	material_of := make(map[int]int, 16, context.temp_allocator)
	for o, i in s.objects {
		if o.class != "Model" || o.sub != "Mesh" {
			continue
		}
		geometry := -1
		model_materials := make([dynamic]int, context.temp_allocator)
		for c in s.connections {
			if c.parent != i {
				continue
			}
			switch s.objects[c.child].class {
			case "Geometry":
				geometry = c.child
			case "Material":
				index, seen := material_of[c.child]
				if !seen {
					index = len(materials)
					material_of[c.child] = index
					append(&materials, read_material(&s, c.child, &textures))
				}
				append(&model_materials, index)
			}
		}
		if geometry < 0 {
			continue
		}
		mesh, ok := read_mesh(&s, i, geometry, model_materials[:])
		if !ok {
			continue
		}
		skinned := false
		for c in s.connections {
			if c.parent == geometry && s.objects[c.child].sub == "Skin" {
				skinned = true
			}
		}
		h.nodes[node_of[i]].mesh = len(meshes)
		names := make([]string, len(mesh.parts))
		for p, k in mesh.parts {
			names[k] = p.material >= 0 && p.material < len(materials) ? materials[p.material].name : ""
		}
		append(&meshes, mesh)
		append(&mesh_world, unity_world(&s, i))
		append(&mesh_skinned, skinned)
		append(&mesh_node, node_of[i])
		append(&part_materials, names)
	}
	h.scene.meshes = meshes[:]
	h.scene.materials = materials[:]
	h.scene.textures = textures[:]
	h.mesh_world = mesh_world[:]
	h.mesh_skinned = mesh_skinned[:]
	h.mesh_node = mesh_node[:]
	h.part_materials = part_materials[:]
	return h, ""
}

// A node's rest world matrix as Unity's model importer places it: at its
// rotation pivot (FBX's own matrix puts the pivot's offset into the node, and
// Unity moves it into the mesh), in its parent's FBX frame.
@(private = "file")
unity_world :: proc(s: ^Loaded, index: int) -> matrix[4, 4]f32 {
	o := s.objects[index]
	x := static_transform(s, o)
	r := linalg.normalize(x.pre * euler(property_vector(s, o, "Lcl Rotation", {}), x.order) * conj(x.post))
	m := translate(property_vector(s, o, "Lcl Translation", {}) + x.rotation_offset + x.rotation_pivot)
	m *= linalg.matrix4_from_quaternion_f32(r)
	m *= linalg.matrix4_scale_f32(property_vector(s, o, "Lcl Scaling", {1, 1, 1}))
	if parent := s.parent_model[index]; parent >= 0 {
		m = rest_world(s, parent) * m
	}
	return m
}

@(private = "file")
unity_local :: proc(s: ^Loaded, index: int) -> matrix[4, 4]f32 {
	m := unity_world(s, index)
	if parent := s.parent_model[index]; parent >= 0 {
		m = linalg.inverse(unity_world(s, parent)) * m
	}
	return m
}

// A node's rest world matrix in the file's frame.
hierarchy_world :: proc(h: Hierarchy, node: int) -> matrix[4, 4]f32 {
	m := h.nodes[node].local
	for p := h.nodes[node].parent; p >= 0; p = h.nodes[p].parent {
		m = h.nodes[p].local * m
	}
	return m
}

// A rigid mesh's points and normals in its node's own space.
mesh_in_node :: proc(h: Hierarchy, index: int, allocator := context.allocator) -> model.Mesh {
	m := h.scene.meshes[index]
	inverse := linalg.inverse(h.mesh_world[index])
	positions := make([][3]f32, len(m.positions), allocator)
	for p, i in m.positions {
		positions[i] = (inverse * [4]f32{p.x, p.y, p.z, 1}).xyz
	}
	normals := make([][3]f32, len(m.normals), allocator)
	normal_matrix := linalg.transpose(h.mesh_world[index])
	for n, i in m.normals {
		normals[i] = linalg.normalize0((normal_matrix * [4]f32{n.x, n.y, n.z, 0}).xyz)
	}
	out := m
	out.positions = positions
	out.normals = normals
	out.joints, out.weights, out.bind_positions = nil, nil, nil
	return out
}
