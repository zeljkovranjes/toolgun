package vmdl

import "core:fmt"
import "core:strings"

import "../kv3"

// A model's levels of detail as ModelDoc keeps them: RenderMeshFile nodes in
// its RenderMeshList, and LODGroup nodes in its LODGroupList naming the
// meshes each level draws from its switch threshold on (ModelDoc's "50 over
// the width in pixels of a half unit sphere": bigger is further). Read from a
// model's own text, spliced into it so every other byte stays, or written in a
// new model that pulls the original in as a prefab.

// A RenderMeshFile at the root's RenderMeshList, with the import settings a
// level of detail made of it copies.
Lod_Render_File :: struct {
	name:               string,
	filename:           string,
	translation:        [3]f32,
	rotation:           [3]f32,
	scale:              f32,
	align:              [3]string,
	parent_bone:        string,
	exclude_by_default: bool,
	exceptions:         []string,
	// Its place among the RenderMeshList's children; -1 inside a folder.
	item:               int,
}

// A level: the meshes it draws from its threshold on.
Lod_Group :: struct {
	name:      string,
	threshold: f32,
	meshes:    []string,
}

// What a model's own text has of its levels.
Lod_Model :: struct {
	files:           []Lod_Render_File,
	groups:          []Lod_Group,
	// The RenderMeshFiles of its break pieces (BreakPieceList): no level of
	// the model draws them.
	pieces:          []Lod_Render_File,
	has_render_list: bool,
	has_group_list:  bool,
	has_shape_list:  bool,
}

// A new RenderMeshFile: a level of detail of from, in its own mesh file.
Lod_New_File :: struct {
	name:     string,
	filename: string,
	from:     Lod_Render_File,
}

// The changes to a model: names for files that have none (by index in
// Lod_Model.files), files to drop (the levels it had), files to add, and the
// groups that replace its LODGroupList.
Lod_Splice :: struct {
	names:  map[int]string,
	remove: []int,
	add:    []Lod_New_File,
	groups: []Lod_Group,
}

lod_read :: proc(text: string, allocator := context.allocator) -> (result: Lod_Model, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return {}, parse_error
	}
	files := make([dynamic]Lod_Render_File)
	pieces := make([dynamic]Lod_Render_File)
	groups := make([dynamic]Lod_Group)
	for child in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		if is_disabled(child) {
			continue
		}
		switch kv3.get_string(child, "_class") {
		case "RenderMeshList":
			result.has_render_list = true
			for item, i in kv3.get_array(child, "children") {
				read_render_files(item, i, &files)
			}
		case "LODGroupList":
			result.has_group_list = true
			for g in kv3.get_array(child, "children") {
				if kv3.get_string(g, "_class") != "LODGroup" || is_disabled(g) {
					continue
				}
				meshes := make([dynamic]string)
				for m in kv3.get_array(g, "meshes") {
					if s, ok := m.(string); ok {
						append(&meshes, strings.clone(s))
					}
				}
				append(&groups, Lod_Group{name = strings.clone(kv3.get_string(g, "name")), threshold = f32(kv3.get_number(g, "switch_threshold", 0)), meshes = meshes[:]})
			}
		case "PhysicsShapeList":
			result.has_shape_list = true
		case "BreakPieceList":
			read_piece_files(child, &pieces)
		}
	}
	result.files = files[:]
	result.groups = groups[:]
	result.pieces = pieces[:]
	return
}

@(private = "file")
read_render_files :: proc(node: kv3.Value, item: int, out: ^[dynamic]Lod_Render_File) {
	if is_disabled(node) {
		return
	}
	switch kv3.get_string(node, "_class") {
	case "Folder":
		for c in kv3.get_array(node, "children") {
			read_render_files(c, -1, out)
		}
	case "RenderMeshFile":
		f := Lod_Render_File {
			name        = strings.clone(kv3.get_string(node, "name")),
			filename    = strings.clone(kv3.get_string(node, "filename")),
			translation = vec3_of(node, "import_translation"),
			rotation    = vec3_of(node, "import_rotation"),
			scale       = f32(kv3.get_number(node, "import_scale", 1)),
			align       = {strings.clone(kv3.get_string(node, "align_origin_x_type")), strings.clone(kv3.get_string(node, "align_origin_y_type")), strings.clone(kv3.get_string(node, "align_origin_z_type"))},
			parent_bone = strings.clone(kv3.get_string(node, "parent_bone")),
			item        = item,
		}
		if filter := kv3.get(node, "import_filter"); filter != nil {
			f.exclude_by_default = kv3.get_bool(filter, "exclude_by_default")
			list := make([dynamic]string)
			for e in kv3.get_array(filter, "exception_list") {
				if s, ok := e.(string); ok {
					append(&list, strings.clone(s))
				}
			}
			f.exceptions = list[:]
		}
		append(out, f)
	}
}

// Every RenderMeshFile under a node, at any depth.
@(private = "file")
read_piece_files :: proc(node: kv3.Value, out: ^[dynamic]Lod_Render_File) {
	for c in kv3.get_array(node, "children") {
		if is_disabled(c) {
			continue
		}
		if kv3.get_string(c, "_class") == "RenderMeshFile" {
			read_render_files(c, -1, out)
		} else {
			read_piece_files(c, out)
		}
	}
}

// text with the RenderMeshList and LODGroupList changed as s says (the list
// added at the root's end when the model has none). Every other byte stays.
splice_lods :: proc(text: string, model: Lod_Model, s: Lod_Splice, allocator := context.allocator) -> (result: string, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", parse_error
	}
	node, _, found := member_of(root, "rootNode")
	if !found {
		return "", "VMDL: no rootNode"
	}
	children, children_member, has_children := member_of(node, "children")
	if !has_children {
		return "", "VMDL: its root has no children list"
	}
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	children_start, _, span_ok := kv3.member_span(text, children_member)
	if !span_ok {
		return "", "VMDL: its root's children cannot be located"
	}
	items, children_close, items_ok := kv3.item_spans(text, children_start, context.temp_allocator)
	list_items, _ := children.(kv3.Array)
	if !items_ok || len(items) != len(list_items) {
		return "", "VMDL: its root's children cannot be located"
	}
	for name_index in s.names {
		if model.files[name_index].item < 0 {
			return "", fmt.aprintf("%s is in a folder of the RenderMeshList: move it out to name it", model.files[name_index].filename)
		}
	}
	for r in s.remove {
		if model.files[r].item < 0 {
			return "", fmt.aprintf("%s is in a folder of the RenderMeshList: move it out, or delete it, to replace its levels", model.files[r].filename)
		}
	}
	edits := make([dynamic]Edit, context.temp_allocator)
	render_at, group_at := -1, -1
	for item, i in list_items {
		if is_disabled(item) {
			continue
		}
		switch kv3.get_string(item, "_class") {
		case "RenderMeshList":
			render_at = i
		case "LODGroupList":
			group_at = i
		}
	}
	if render_at < 0 {
		return "", "the model has no RenderMeshList of its own"
	}
	// The RenderMeshList, written again: its kept items as they are (named
	// where asked), then the new files.
	{
		list := list_items[render_at]
		_, inner_member, inner_ok := member_of(list, "children")
		if !inner_ok {
			return "", "VMDL: its RenderMeshList has no children"
		}
		inner_start, _, inner_span_ok := kv3.member_span(text, inner_member)
		if !inner_span_ok {
			return "", "VMDL: its RenderMeshList cannot be located"
		}
		inner_items, _, inner_items_ok := kv3.item_spans(text, inner_start, context.temp_allocator)
		if !inner_items_ok {
			return "", "VMDL: its RenderMeshList cannot be located"
		}
		w := Writer {
			b       = strings.builder_make(context.temp_allocator),
			newline = newline,
			indent  = line_indent(text, items[render_at][0]),
			inline  = true,
		}
		open_object(&w, "")
		str_member(&w, "_class", "RenderMeshList")
		open_array(&w, "children")
		for span, i in inner_items {
			dropped, rename := false, ""
			for f, k in model.files {
				if f.item != i {
					continue
				}
				for r in s.remove {
					dropped ||= r == k
				}
				if n, has := s.names[k]; has {
					rename = n
				}
			}
			if dropped {
				continue
			}
			item_text := text[span[0]:span[1]]
			if rename != "" {
				class_at := strings.index(item_text, "_class")
				line_end := class_at >= 0 ? strings.index(item_text[class_at:], "\n") : -1
				if line_end < 0 {
					return "", "VMDL: a RenderMeshFile cannot be named"
				}
				at := class_at + line_end + 1
				indent := line_indent(item_text, class_at)
				item_text = strings.concatenate({item_text[:at], indent, "name = \"", rename, "\"", newline, item_text[at:]}, context.temp_allocator)
			}
			start_line(&w)
			strings.write_string(&w.b, item_text)
			strings.write_byte(&w.b, ',')
			strings.write_string(&w.b, newline)
		}
		for f in s.add {
			render_file(&w, f)
		}
		close_array(&w)
		w.depth -= 1
		start_line(&w)
		strings.write_byte(&w.b, '}')
		append(&edits, Edit{items[render_at][0], items[render_at][1], strings.to_string(w.b)})
	}
	// The LODGroupList, replaced where it stands or added at the end.
	if group_at >= 0 {
		w := Writer {
			b       = strings.builder_make(context.temp_allocator),
			newline = newline,
			indent  = line_indent(text, items[group_at][0]),
			inline  = true,
		}
		group_list(&w, s.groups, last_comma = false)
		append(&edits, Edit{items[group_at][0], items[group_at][1], strings.to_string(w.b)})
	} else if len(s.groups) > 0 {
		groups := s.groups
		append(&edits, insertion(text, children_start, children_close, items, newline, proc(w: ^Writer, data: rawptr) {
			group_list(w, (^[]Lod_Group)(data)^)
		}, &groups))
	}
	return apply(text, edits[:]), ""
}

// A new model that pulls `include` in as a prefab and adds the new files,
// the groups and the lists in `lists` from physics.
write_lod_model :: proc(include: string, root: Root_Settings, add: []Lod_New_File, groups: []Lod_Group, physics: Physics, lists: Physics_Lists, allocator := context.allocator) -> string {
	w := Writer {
		b       = strings.builder_make(0, 4096 + 600 * len(add) + 200 * len(physics.shapes), allocator),
		newline = "\n",
	}
	strings.write_string(&w.b, MODELDOC_HEADER)
	strings.write_string(&w.b, w.newline)
	open_object(&w, "")
	open_object(&w, "rootNode")
	str_member(&w, "_class", "RootNode")
	open_array(&w, "children")
	open_object(&w, "")
	str_member(&w, "_class", "Prefab")
	str_member(&w, "target_file", include)
	close_object(&w, true)
	if len(add) > 0 {
		open_object(&w, "")
		str_member(&w, "_class", "RenderMeshList")
		open_array(&w, "children")
		for f in add {
			render_file(&w, f)
		}
		close_array(&w)
		close_object(&w, true)
	}
	if len(groups) > 0 {
		group_list(&w, groups)
	}
	for list in lists {
		physics_list(&w, physics, list)
	}
	close_array(&w)
	str_member(&w, "model_archetype", root.model_archetype)
	str_member(&w, "primary_associated_entity", root.primary_associated_entity)
	str_member(&w, "anim_graph_name", root.anim_graph_name)
	str_member(&w, "base_model_name", root.base_model_name)
	close_object(&w, false)
	close_object(&w, false)
	return strings.to_string(w.b)
}

@(private = "file")
render_file :: proc(w: ^Writer, f: Lod_New_File) {
	open_object(w, "")
	str_member(w, "_class", "RenderMeshFile")
	str_member(w, "name", f.name)
	str_member(w, "filename", f.filename)
	vector_member(w, "import_translation", f.from.translation)
	vector_member(w, "import_rotation", f.from.rotation)
	float_member(w, "import_scale", f.from.scale != 0 ? f.from.scale : 1)
	axes := [3]string{"align_origin_x_type", "align_origin_y_type", "align_origin_z_type"}
	for key, i in axes {
		str_member(w, key, f.from.align[i] != "" ? f.from.align[i] : "None")
	}
	str_member(w, "parent_bone", f.from.parent_bone)
	open_object(w, "import_filter")
	boolean(w, "exclude_by_default", false)
	raw_member(w, "exception_list", "[  ]")
	close_object(w, false)
	close_object(w, true)
}

@(private = "file")
group_list :: proc(w: ^Writer, groups: []Lod_Group, last_comma := true) {
	open_object(w, "")
	str_member(w, "_class", "LODGroupList")
	open_array(w, "children")
	for g in groups {
		open_object(w, "")
		str_member(w, "_class", "LODGroup")
		str_member(w, "name", g.name)
		float_member(w, "switch_threshold", g.threshold)
		open_array(w, "meshes")
		for m in g.meshes {
			start_line(w)
			strings.write_byte(&w.b, '"')
			strings.write_string(&w.b, m)
			strings.write_string(&w.b, "\",")
			strings.write_string(&w.b, w.newline)
		}
		close_array(w)
		close_object(w, true)
	}
	close_array(w)
	if last_comma {
		close_object(w, true)
		return
	}
	w.depth -= 1
	start_line(w)
	strings.write_byte(&w.b, '}')
}
