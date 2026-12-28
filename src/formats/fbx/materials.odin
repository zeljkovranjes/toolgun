package fbx

import "core:strings"

// A texture linked to one of a material's properties.
Material_Texture :: struct {
	// The material property it feeds (DiffuseColor, NormalMap,
	// Maya|TEX_color_map, 3dsMax|Parameters|base_color_map, ...).
	property:      string,
	// RelativeFilename and FileName as written (often a path on the author's
	// machine), with the Video's file names when the Texture has none.
	relative:      string,
	absolute:      string,
	// The image the file embeds (a Video's Content), nil when none.
	content:       []byte,
	scale:         [2]f32,
	offset:        [2]f32,
}

// A number or colour property of a material (Properties70's P).
Material_Value :: struct {
	name:   string,
	values: [4]f64,
	count:  int,
	text:   string,
}

Material_Entry :: struct {
	name:      string,
	// The model.Material.id of the same material.
	id:        int,
	// ShadingModel: lambert, phong, or what the exporter wrote (unknown for
	// Stingray PBS and Arnold materials, which keep their inputs in Maya| or
	// 3dsMax| properties).
	shading:   string,
	values:    []Material_Value,
	textures:  []Material_Texture,
	// Whether a mesh uses it, so unused library materials can be told apart.
	used:      bool,
}

Material_Document :: struct {
	materials: []Material_Entry,
	// The tool that wrote the file (Blender, Maya, 3ds Max, ...).
	creator:   string,
}

@(private)
creator_name :: proc(root: Node) -> string {
	if c, ok := child(root, "Creator"); ok && prop_string(c, 0) != "" {
		return prop_string(c, 0)
	}
	if header, ok := child(root, "FBXHeaderExtension"); ok {
		if c, has := child(header, "Creator"); has {
			return prop_string(c, 0)
		}
	}
	return ""
}

// Every Material of an FBX with all its values and linked textures.
read_materials :: proc(data: []byte, allocator := context.allocator) -> (doc: Material_Document, error: string) {
	context.allocator = allocator
	root: Node
	if root, error = parse(data); error != "" {
		return
	}
	s: Loaded
	if error = load_objects(&s, root); error != "" {
		return
	}
	doc.creator = strings.clone(creator_name(root))
	material_of := make(map[int]int, 16, context.temp_allocator)
	list := make([dynamic]Material_Entry)
	texture_list := make([dynamic][dynamic]Material_Texture, context.temp_allocator)
	for o, i in s.objects {
		if o.class != "Material" {
			continue
		}
		m := Material_Entry {
			name = strings.clone(o.name),
			id   = i + 1,
		}
		if shading, ok := child(o.node, "ShadingModel"); ok {
			m.shading = strings.to_lower(prop_string(shading, 0))
		}
		values := make([dynamic]Material_Value)
		if properties, ok := child(o.node, "Properties70"); ok {
			for p in properties.children {
				if len(p.props) < 4 {
					continue
				}
				v := Material_Value {
					name = strings.clone(prop_string(p, 0)),
				}
				for k in 4 ..< min(len(p.props), 8) {
					switch p.props[k].kind {
					case 'S':
						v.text = strings.clone(prop_string(p, k))
					case:
						v.values[v.count] = prop_f64(p, k)
						v.count += 1
					}
				}
				append(&values, v)
			}
		}
		m.values = values[:]
		material_of[i] = len(list)
		append(&list, m)
		append(&texture_list, make([dynamic]Material_Texture, context.temp_allocator))
	}
	// Video content and file names by the Texture they feed.
	videos := make(map[int]int, 16, context.temp_allocator)
	layered_parent := make(map[int]int, 4, context.temp_allocator)
	for c in s.connections {
		if c.parent < 0 {
			continue
		}
		if s.objects[c.child].class == "Video" && s.objects[c.parent].class == "Texture" {
			videos[c.parent] = c.child
		}
		if s.objects[c.child].class == "Texture" && s.objects[c.parent].class == "LayeredTexture" {
			if _, has := layered_parent[c.child]; !has {
				layered_parent[c.child] = c.parent
			}
		}
	}
	file_names :: proc(node: Node) -> (relative, absolute: string) {
		if f, ok := child_fold(node, "RelativeFilename"); ok {
			relative = prop_string(f, 0)
		}
		if f, ok := child_fold(node, "FileName"); ok {
			absolute = prop_string(f, 0)
		} else if f, ok = child_fold(node, "Filename"); ok {
			absolute = prop_string(f, 0)
		}
		return
	}
	texture_entry :: proc(s: ^Loaded, videos: map[int]int, texture: int, property: string) -> Material_Texture {
		t := Material_Texture {
			property = strings.clone(property),
			scale    = {1, 1},
		}
		node := s.objects[texture].node
		relative, absolute := file_names(node)
		if video, has := videos[texture]; has {
			vnode := s.objects[video].node
			vr, va := file_names(vnode)
			if relative == "" {
				relative = vr
			}
			if absolute == "" {
				absolute = va
			}
			if content, ok := child(vnode, "Content"); ok && len(content.props) > 0 && content.props[0].kind == 'R' && len(content.props[0].data) > 0 {
				t.content = content.props[0].data
			}
		}
		if content, ok := child(node, "Content"); ok && t.content == nil && len(content.props) > 0 && content.props[0].kind == 'R' && len(content.props[0].data) > 0 {
			t.content = content.props[0].data
		}
		t.relative = strings.clone(relative)
		t.absolute = strings.clone(absolute)
		if properties, ok := child(node, "Properties70"); ok {
			for p in properties.children {
				switch prop_string(p, 0) {
				case "Scaling", "UVScaling":
					if len(p.props) >= 6 {
						t.scale = {f32(prop_f64(p, 4)), f32(prop_f64(p, 5))}
					}
				case "Translation", "UVTranslation":
					if len(p.props) >= 6 {
						t.offset = {f32(prop_f64(p, 4)), f32(prop_f64(p, 5))}
					}
				}
			}
		}
		return t
	}
	for c in s.connections {
		if c.parent < 0 {
			continue
		}
		child_class := s.objects[c.child].class
		if child_class == "Material" && c.property == "" {
			if m, ok := material_of[c.child]; ok && s.objects[c.parent].class == "Model" {
				list[m].used = true
			}
			continue
		}
		target, is_material := material_of[c.parent]
		if !is_material {
			continue
		}
		switch child_class {
		case "Texture":
			append(&texture_list[target], texture_entry(&s, videos, c.child, c.property != "" ? c.property : "DiffuseColor"))
		case "LayeredTexture":
			// The first texture layered into it stands for the slot.
			for t, layer in layered_parent {
				if layer == c.child {
					append(&texture_list[target], texture_entry(&s, videos, t, c.property != "" ? c.property : "DiffuseColor"))
					break
				}
			}
		}
	}
	for &m, i in list {
		m.textures = texture_list[i][:]
		cloned := make([]Material_Texture, len(m.textures))
		copy(cloned, m.textures)
		m.textures = cloned
	}
	doc.materials = list[:]
	return doc, ""
}

// The value of a material property, case-insensitively, and whether it is set.
material_value :: proc(m: Material_Entry, name: string) -> (v: Material_Value, ok: bool) {
	for value in m.values {
		if strings.equal_fold(value.name, name) {
			return value, true
		}
	}
	return {}, false
}
