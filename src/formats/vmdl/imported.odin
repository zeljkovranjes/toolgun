package vmdl

import "core:strings"

// A model an importer makes from scratch: its mesh files (one per level of
// detail, or one), the LOD groups naming them, materials remapped to .vmat
// files, collision (shapes, or a mesh file used as it is) and clips. Mesh
// files are in s&box's space and units.

Imported_Mesh :: struct {
	name:     string,
	filename: string,
}

Imported_Model :: struct {
	meshes:         []Imported_Mesh,
	lods:           []Lod_Group,
	remaps:         []Material_Remap,
	physics:        Physics,
	// Mesh files used as collision as they are (PhysicsMeshFile).
	physics_meshes: []string,
	surface:        string,
	animations:     []Anim_Entry,
	root_bone:      string,
}

write_imported_model :: proc(m: Imported_Model, allocator := context.allocator) -> string {
	w := Writer {
		b       = strings.builder_make(0, 4096 + 600 * len(m.meshes) + 900 * len(m.animations) + 200 * len(m.physics.shapes), allocator),
		newline = "\n",
	}
	strings.write_string(&w.b, MODELDOC_HEADER)
	strings.write_string(&w.b, w.newline)
	open_object(&w, "")
	open_object(&w, "rootNode")
	str_member(&w, "_class", "RootNode")
	open_array(&w, "children")

	open_object(&w, "")
	str_member(&w, "_class", "RenderMeshList")
	open_array(&w, "children")
	for f in m.meshes {
		open_object(&w, "")
		str_member(&w, "_class", "RenderMeshFile")
		str_member(&w, "name", f.name)
		str_member(&w, "filename", f.filename)
		raw_member(&w, "import_translation", "[ 0.0, 0.0, 0.0 ]")
		raw_member(&w, "import_rotation", "[ 0.0, 0.0, 0.0 ]")
		number(&w, "import_scale", 1)
		str_member(&w, "align_origin_x_type", "None")
		str_member(&w, "align_origin_y_type", "None")
		str_member(&w, "align_origin_z_type", "None")
		str_member(&w, "parent_bone", "")
		open_object(&w, "import_filter")
		boolean(&w, "exclude_by_default", false)
		raw_member(&w, "exception_list", "[  ]")
		close_object(&w, false)
		close_object(&w, true)
	}
	close_array(&w)
	close_object(&w, true)

	if len(m.lods) > 0 {
		open_object(&w, "")
		str_member(&w, "_class", "LODGroupList")
		open_array(&w, "children")
		for g in m.lods {
			open_object(&w, "")
			str_member(&w, "_class", "LODGroup")
			str_member(&w, "name", g.name)
			number(&w, "switch_threshold", g.threshold)
			open_array(&w, "meshes")
			for name in g.meshes {
				start_line(&w)
				strings.write_byte(&w.b, '"')
				strings.write_string(&w.b, name)
				strings.write_string(&w.b, "\",")
				strings.write_string(&w.b, w.newline)
			}
			close_array(&w)
			close_object(&w, true)
		}
		close_array(&w)
		close_object(&w, true)
	}

	// Clips may drive bones no vertex weighs: ModelDoc would cull them.
	open_object(&w, "")
	str_member(&w, "_class", "BoneMarkupList")
	raw_member(&w, "children", "[  ]")
	str_member(&w, "bone_cull_type", "None")
	close_object(&w, true)

	if len(m.remaps) > 0 {
		open_object(&w, "")
		str_member(&w, "_class", "MaterialGroupList")
		open_array(&w, "children")
		open_object(&w, "")
		str_member(&w, "_class", "DefaultMaterialGroup")
		open_array(&w, "remaps")
		for r in m.remaps {
			open_object(&w, "")
			str_member(&w, "from", r.from)
			str_member(&w, "to", r.to)
			close_object(&w, true)
		}
		close_array(&w)
		boolean(&w, "use_global_default", false)
		str_member(&w, "global_default_material", "")
		close_object(&w, true)
		close_array(&w)
		close_object(&w, true)
	}

	if len(m.physics.shapes) > 0 || len(m.physics_meshes) > 0 {
		open_object(&w, "")
		str_member(&w, "_class", "PhysicsShapeList")
		open_array(&w, "children")
		for s in m.physics.shapes {
			physics_shape(&w, s)
		}
		for f, i in m.physics_meshes {
			open_object(&w, "")
			str_member(&w, "_class", "PhysicsMeshFile")
			str_member(&w, "name", i == 0 ? "collision" : strings.concatenate({"collision", itoa_small(i)}, context.temp_allocator))
			str_member(&w, "parent_bone", "")
			str_member(&w, "surface_prop", m.surface != "" ? m.surface : "default")
			str_member(&w, "collision_tags", PHYSICS_COLLISION_TAGS)
			boolean(&w, "recenter_on_parent_bone", false)
			raw_member(&w, "offset_origin", "[ 0.0, 0.0, 0.0 ]")
			raw_member(&w, "offset_angles", "[ 0.0, 0.0, 0.0 ]")
			str_member(&w, "align_origin_x_type", "None")
			str_member(&w, "align_origin_y_type", "None")
			str_member(&w, "align_origin_z_type", "None")
			str_member(&w, "filename", f)
			number(&w, "import_scale", 1)
			number(&w, "maxMeshVertices", 0)
			number(&w, "qemError", 0)
			open_object(&w, "import_filter")
			boolean(&w, "exclude_by_default", false)
			raw_member(&w, "exception_list", "[  ]")
			close_object(&w, false)
			close_object(&w, true)
		}
		close_array(&w)
		close_object(&w, true)
	}
	if len(m.physics.joints) > 0 {
		physics_list(&w, m.physics, .Joints)
	}
	if len(m.physics.markups) > 0 {
		physics_list(&w, m.physics, .Markups)
	}
	if len(m.physics.hitboxes) > 0 {
		physics_list(&w, m.physics, .Hitboxes)
	}

	open_object(&w, "")
	str_member(&w, "_class", "AnimationList")
	open_array(&w, "children")
	for a in m.animations {
		anim_file(&w, a, m.root_bone)
	}
	close_array(&w)
	str_member(&w, "default_root_bone_name", m.root_bone)
	close_object(&w, true)

	close_array(&w)
	str_member(&w, "model_archetype", "")
	str_member(&w, "primary_associated_entity", "")
	str_member(&w, "anim_graph_name", "")
	str_member(&w, "base_model_name", "")
	close_object(&w, false)
	close_object(&w, false)
	return strings.to_string(w.b)
}

@(private = "file")
itoa_small :: proc(i: int) -> string {
	digits := "0123456789"
	if i < 10 {
		return digits[i:i + 1]
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_int(&b, i)
	return strings.to_string(b)
}
