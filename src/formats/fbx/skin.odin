package fbx

import "core:math/linalg"

import "../model"

// Reads the skin clusters of a file and the geometry they weight, as the
// rigger's reference profiles need them (ReferenceSkin). Clusters keep file
// order. Points stay in their mesh's space, as the library read them; a
// geometry bound with its mesh elsewhere than the largest one's (the female
// Human reference binds parts moved off the origin) is carried into that
// mesh's space by the difference of their bind worlds (TransformLink *
// Transform), so every part lies where its bones are.
read_skin_clusters :: proc(data: []byte, allocator := context.allocator) -> (skin: model.Skin_Data, error: string) {
	context.allocator = allocator
	root: Node
	if root, error = parse(data); error != "" {
		return
	}
	s: Loaded
	if error = load_objects(&s, root); error != "" {
		return
	}
	geometry_of := make(map[int]int, 16, context.temp_allocator)
	geometries := make([dynamic]model.Skin_Geometry)
	for o, i in s.objects {
		if o.class != "Geometry" {
			continue
		}
		vertices, has_vertices := child(o.node, "Vertices")
		polygons, has_polygons := child(o.node, "PolygonVertexIndex")
		if !has_vertices || !has_polygons {
			continue
		}
		v, p := node_array(vertices), node_array(polygons)
		g := model.Skin_Geometry {
			points   = make([][3]f32, v.count / 3),
			polygons = make([]i32, p.count),
		}
		for k in 0 ..< v.count / 3 {
			g.points[k] = {f32(element(v, k * 3)), f32(element(v, k * 3 + 1)), f32(element(v, k * 3 + 2))}
		}
		for k in 0 ..< p.count {
			g.polygons[k] = i32(element_int(p, k))
		}
		geometry_of[i] = len(geometries)
		append(&geometries, g)
	}
	cluster_of := make(map[int]int, 64, context.temp_allocator)
	clusters := make([dynamic]model.Skin_Cluster)
	// Each cluster's mesh world at bind time, where it has both matrices.
	bound := make([dynamic]Maybe(matrix[4, 4]f32), context.temp_allocator)
	for o, i in s.objects {
		if o.class != "Deformer" || o.sub != "Cluster" {
			continue
		}
		indexes, has_indexes := child(o.node, "Indexes")
		weights, has_weights := child(o.node, "Weights")
		if !has_weights {
			continue
		}
		c := model.Skin_Cluster {
			geometry = -1,
		}
		if has_indexes {
			a := node_array(indexes)
			c.indexes = make([]i32, a.count)
			for k in 0 ..< a.count {
				c.indexes[k] = i32(element_int(a, k))
			}
		}
		w := node_array(weights)
		c.weights = make([]f64, w.count)
		for k in 0 ..< w.count {
			c.weights[k] = element(w, k)
		}
		mesh_world: Maybe(matrix[4, 4]f32)
		if link, ok := child(o.node, "TransformLink"); ok {
			m := node_array(link)
			if m.count >= 16 {
				c.link = {f32(element(m, 12)), f32(element(m, 13)), f32(element(m, 14))}
				c.has_link = true
				if t, has_transform := child(o.node, "Transform"); has_transform {
					mesh_world = read_matrix(m) * read_matrix(node_array(t))
				}
			}
		}
		cluster_of[i] = len(clusters)
		append(&clusters, c)
		append(&bound, mesh_world)
	}
	skin_geometry := make(map[int]int, 16, context.temp_allocator)
	for c in s.connections {
		if c.parent < 0 {
			continue
		}
		if g, ok := geometry_of[c.parent]; ok {
			skin_geometry[c.child] = g
		}
	}
	for c in s.connections {
		if c.parent < 0 {
			continue
		}
		if k, ok := cluster_of[c.parent]; ok {
			clusters[k].bone = s.objects[c.child].name
			clusters[k].is_model = s.objects[c.child].class == "Model" && c.property == ""
		}
		if k, ok := cluster_of[c.child]; ok {
			clusters[k].geometry = skin_geometry[c.parent] or_else -1
		}
	}
	world_of := make([]Maybe(matrix[4, 4]f32), len(geometries), context.temp_allocator)
	main := -1
	for c, k in clusters {
		if world, ok := bound[k].?; ok && c.geometry >= 0 && world_of[c.geometry] == nil {
			world_of[c.geometry] = world
			if main < 0 || len(geometries[c.geometry].points) > len(geometries[main].points) {
				main = c.geometry
			}
		}
	}
	if main >= 0 {
		to_main := linalg.inverse(world_of[main].?)
		for world, g in world_of {
			w, ok := world.?
			if !ok || same_matrix(w, world_of[main].?) {
				continue
			}
			move := to_main * w
			for &p in geometries[g].points {
				p = (move * [4]f32{p.x, p.y, p.z, 1}).xyz
			}
		}
	}
	return {geometries[:], clusters[:]}, ""
}
