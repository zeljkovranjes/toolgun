package fbx

import "../model"

// Reads the skin clusters of a file and the geometry they weight, as the
// rigger's reference profiles need them (ReferenceSkin). Clusters keep file
// order.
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
		if link, ok := child(o.node, "TransformLink"); ok {
			m := node_array(link)
			if m.count >= 16 {
				c.link = {f32(element(m, 12)), f32(element(m, 13)), f32(element(m, 14))}
				c.has_link = true
			}
		}
		cluster_of[i] = len(clusters)
		append(&clusters, c)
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
	return {geometries[:], clusters[:]}, ""
}
