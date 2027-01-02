package vmdl

import "core:strings"

// With body groups, one RenderMeshFile per named DAG of the same DMX. Meshes
// no choice names are always drawn. Without groups, import the whole file.
Export_Parts :: struct {
	meshes:      []string,
	groups:      []Body_Group,
	skins:       []Material_Group,
	attachments: []Attachment,
}

Body_Group :: struct {
	name: string,
	// Mesh names in selection order. The first is the default; "" is off.
	choices: []string,
}

Material_Group :: struct {
	name: string,
	// Replacements of the default group's destination assets, not DMX slots.
	remaps: []Material_Remap,
}

Attachment :: struct {
	name, bone: string,
}

@(private)
model_mesh :: proc(w: ^Writer, file, name: string, filtered: bool, note := "") {
	open_object(w, "")
	str_member(w, "_class", "RenderMeshFile")
	str_member(w, "name", name)
	if note != "" {
		str_member(w, "note", note)
	}
	str_member(w, "filename", file)
	raw_member(w, "import_translation", "[ 0.0, 0.0, 0.0 ]")
	raw_member(w, "import_rotation", "[ 0.0, 0.0, 0.0 ]")
	number(w, "import_scale", 1)
	str_member(w, "align_origin_x_type", "None")
	str_member(w, "align_origin_y_type", "None")
	str_member(w, "align_origin_z_type", "None")
	str_member(w, "parent_bone", "")
	open_object(w, "import_filter")
	boolean(w, "exclude_by_default", filtered)
	mesh_list(w, "exception_list", filtered ? name : "")
	close_object(w, false)
	close_object(w, true)
}

@(private = "file")
mesh_list :: proc(w: ^Writer, key, mesh: string) {
	key_line(w, key)
	strings.write_string(&w.b, "[ ")
	if mesh != "" {
		quoted_value(w, mesh)
	}
	strings.write_string(&w.b, " ]")
	strings.write_string(&w.b, w.newline)
}

@(private)
model_remaps :: proc(w: ^Writer, remaps: []Material_Remap) {
	open_array(w, "remaps")
	for r in remaps {
		open_object(w, "")
		str_member(w, "from", r.from)
		str_member(w, "to", r.to)
		close_object(w, true)
	}
	close_array(w)
}

@(private)
model_body_groups :: proc(w: ^Writer, groups: []Body_Group) {
	open_object(w, "")
	str_member(w, "_class", "BodyGroupList")
	open_array(w, "children")
	for group in groups {
		open_object(w, "")
		str_member(w, "_class", "BodyGroup")
		str_member(w, "name", group.name)
		open_array(w, "children")
		for mesh in group.choices {
			open_object(w, "")
			str_member(w, "_class", "BodyGroupChoice")
			str_member(w, "name", mesh != "" ? mesh : "off")
			mesh_list(w, "meshes", mesh)
			close_object(w, true)
		}
		close_array(w)
		boolean(w, "hidden_in_tools", false)
		close_object(w, true)
	}
	close_array(w)
	close_object(w, true)
}

@(private)
model_attachments :: proc(w: ^Writer, attachments: []Attachment) {
	open_object(w, "")
	str_member(w, "_class", "AttachmentList")
	open_array(w, "children")
	attachment_nodes(w, attachments)
	close_array(w)
	close_object(w, true)
}

@(private)
attachment_nodes :: proc(w: ^Writer, attachments: []Attachment) {
	for at in attachments {
		open_object(w, "")
		str_member(w, "_class", "Attachment")
		str_member(w, "name", at.name)
		str_member(w, "parent_bone", at.bone)
		raw_member(w, "relative_origin", "[ 0.0, 0.0, 0.0 ]")
		raw_member(w, "relative_angles", "[ 0.0, 0.0, 0.0 ]")
		number(w, "weight", 1)
		boolean(w, "ignore_rotation", false)
		close_object(w, true)
	}
}
