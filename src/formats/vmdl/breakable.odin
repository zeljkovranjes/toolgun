package vmdl

import "core:strconv"
import "core:strings"

import "../kv3"

// What makes a model breakable, as ModelDoc keeps it: its health and what
// breaks it (the prop_data of its GameDataList), and the models it breaks
// into (its BreakPieceList). Spliced into a model's own text, where only
// these nodes change, or written with a piece's own model.

BREAK_COLLISION_TAGS :: "debris"

// A piece: an s&box model path, placed as the prop is.
Break_Piece :: struct {
	model:       string,
	// Seconds until it fades; 0 for never.
	fade:        f32,
	// Made on each player's own machine rather than sent over the network.
	client_only: bool,
}

Prop_Data :: struct {
	health:           f32,
	// Inches a second.
	min_impact_speed: f32,
	// 0 for a tenth of its mass.
	impact_damage:    f32,
	flammable:        bool,
	explosive:        bool,
	explosive_damage: f32,
	explosive_radius: f32,
	explosive_force:  f32,
}

// What a model's own text says of breaking.
Break_Model :: struct {
	has_data:      bool,
	data:          Prop_Data,
	pieces:        []Break_Piece,
	// Pieces made of meshes in the model itself (BreakPieceEmbedded).
	embedded:      int,
	has_shapes:    bool,
	has_materials: bool,
	// The surfaces its shapes have.
	surfaces:      []string,
	// Its default material group's remaps, then each other group's name.
	groups:        []string,
	body_groups:   int,
	lods:          int,
	// The masses its bodies are given, together.
	mass:          f32,
	// Bodies, joints: a prop of several bodies breaks from its rest pose.
	joints:        int,
}

break_read :: proc(text: string, allocator := context.allocator) -> (result: Break_Model, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return {}, parse_error
	}
	surfaces := make([dynamic]string)
	pieces := make([dynamic]Break_Piece)
	groups := make([dynamic]string)
	for child in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		if is_disabled(child) {
			continue
		}
		items := list_nodes(child)
		switch kv3.get_string(child, "_class") {
		case "GameDataList":
			for item in items {
				if !is_prop_data(item) {
					continue
				}
				keys := kv3.get(item, "game_keys")
				at :: proc(keys: kv3.Value, key: string) -> f32 {
					return f32(max(kv3.get_number(keys, key, 0), 0))
				}
				result.has_data = true
				result.data = {
					health           = at(keys, "health"),
					min_impact_speed = at(keys, "min_impact_damage_speed"),
					impact_damage    = at(keys, "impact_damage"),
					flammable        = kv3.get_bool(keys, "flammable"),
					explosive        = kv3.get_bool(keys, "explosive"),
					explosive_damage = at(keys, "explosive_damage"),
					explosive_radius = at(keys, "explosive_radius"),
					explosive_force  = at(keys, "explosive_force"),
				}
			}
		case "BreakPieceList":
			for item in items {
				if kv3.get_string(item, "_class") != "BreakPieceExternal" {
					result.embedded += 1
					continue
				}
				append(&pieces, Break_Piece{strings.clone(kv3.get_string(item, "model")), f32(kv3.get_number(item, "fadetime", 0)), kv3.get_bool(item, "clientonly")})
			}
		case "PhysicsShapeList":
			result.has_shapes ||= len(items) > 0
			for item in items {
				if s := kv3.get_string(item, "surface_prop"); s != "" {
					append(&surfaces, strings.clone(s))
				}
			}
		case "PhysicsJointList":
			result.joints = len(items)
		case "PhysicsBodyMarkupList":
			for item in items {
				result.mass += f32(max(kv3.get_number(item, "mass_override", 0), 0))
			}
		case "MaterialGroupList":
			result.has_materials = true
			for item in items {
				if kv3.get_string(item, "_class") == "MaterialGroup" {
					append(&groups, strings.clone(kv3.get_string(item, "name")))
				}
			}
		case "BodyGroupList":
			result.body_groups = len(items)
		case "LODGroupList":
			result.lods = len(items)
		}
	}
	result.surfaces, result.pieces, result.groups = surfaces[:], pieces[:], groups[:]
	return
}

@(private = "file")
is_prop_data :: proc(node: kv3.Value) -> bool {
	return !is_disabled(node) && kv3.get_string(node, "_class") == "GenericGameData" && kv3.get_string(node, "game_class") == "prop_data"
}

// text with its BreakPieceList and its prop_data written anew, each where it
// stands or at the end of its list. Every other byte stays.
splice_break :: proc(text: string, data: Prop_Data, pieces: []Break_Piece, allocator := context.allocator) -> (result: string, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", parse_error
	}
	node, _, found := member_of(root, "rootNode")
	if !found {
		return "", "VMDL: no rootNode"
	}
	children, member, has_children := member_of(node, "children")
	if !has_children {
		return "", "VMDL: its root has no children list"
	}
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	start, _, span_ok := kv3.member_span(text, member)
	items, close, items_ok := kv3.item_spans(text, start, context.temp_allocator)
	list, _ := children.(kv3.Array)
	if !span_ok || !items_ok || len(items) != len(list) {
		return "", "VMDL: its root's children cannot be located"
	}
	Added :: struct {
		data:   ^Prop_Data,
		pieces: []Break_Piece,
		lists:  bit_set[enum {Data, Pieces}],
	}
	given := data
	added := Added{&given, pieces, {.Data, .Pieces}}
	edits := make([dynamic]Edit, context.temp_allocator)
	in_place :: proc(text, newline: string, at: int) -> Writer {
		return {b = strings.builder_make(context.temp_allocator), newline = newline, indent = line_indent(text, at), inline = true}
	}
	for item, i in list {
		if is_disabled(item) {
			continue
		}
		switch kv3.get_string(item, "_class") {
		case "BreakPieceList":
			if .Pieces not_in added.lists {
				continue
			}
			added.lists -= {.Pieces}
			w := in_place(text, newline, items[i][0])
			break_list(&w, pieces, last_comma = false)
			append(&edits, Edit{items[i][0], items[i][1], strings.to_string(w.b)})
		case "GameDataList":
			if .Data not_in added.lists {
				continue
			}
			_, inner_member, has_inner := member_of(item, "children")
			if !has_inner {
				continue
			}
			inner_start, _, inner_ok := kv3.member_span(text, inner_member)
			inner, inner_close, inner_items_ok := kv3.item_spans(text, inner_start, context.temp_allocator)
			nodes := kv3.get_array(item, "children")
			if !inner_ok || !inner_items_ok || len(inner) != len(nodes) {
				return "", "VMDL: its GameDataList cannot be located"
			}
			added.lists -= {.Data}
			at := -1
			for n, k in nodes {
				if is_prop_data(n) {
					at = k
				}
			}
			if at >= 0 {
				w := in_place(text, newline, inner[at][0])
				prop_data(&w, given, last_comma = false)
				append(&edits, Edit{inner[at][0], inner[at][1], strings.to_string(w.b)})
			} else {
				append(&edits, insertion(text, inner_start, inner_close, inner, newline, proc(w: ^Writer, data: rawptr) {
					prop_data(w, (^Prop_Data)(data)^)
				}, &given))
			}
		}
	}
	if added.lists != {} {
		append(&edits, insertion(text, start, close, items, newline, proc(w: ^Writer, data: rawptr) {
			a := (^Added)(data)
			if .Data in a.lists {
				data_list(w, a.data^)
			}
			if .Pieces in a.lists {
				break_list(w, a.pieces)
			}
		}, &added))
	}
	return apply(text, edits[:]), ""
}

// A mass for the whole model, in a PhysicsBodyMarkupList that replaces its own.
splice_mass :: proc(text: string, mass: f32, allocator := context.allocator) -> (result: string, error: string) {
	return splice_physics(text, {markups = {{mass = mass}}}, {.Markups}, allocator)
}

// A piece's own model: its mesh, the prop's material groups, its hulls, its
// mass, and what it breaks into in turn when it does.
Piece_Model :: struct {
	name:      string,
	mesh_file: string,
	// The prop's MaterialGroupList as read (nil for none) and remaps its
	// default group gets besides.
	materials: kv3.Value,
	remaps:    []Material_Remap,
	physics:   Physics,
	mass:      f32,
	data:      Maybe(Prop_Data),
	pieces:    []Break_Piece,
	// Said on its mesh, as ModelDoc shows a node's note; "" for none.
	note:      string,
}

write_piece_model :: proc(m: Piece_Model, allocator := context.allocator) -> string {
	w := Writer {
		b       = strings.builder_make(0, 8192, allocator),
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
	model_mesh(&w, m.mesh_file, m.name, false, m.note)
	close_array(&w)
	close_object(&w, true)
	material_groups(&w, m.materials, m.remaps)
	physics_list(&w, m.physics, .Shapes)
	physics_list(&w, {markups = {{mass = m.mass}}}, .Markups)
	if data, has := m.data.?; has {
		data_list(&w, data)
	}
	if len(m.pieces) > 0 {
		break_list(&w, m.pieces)
	}
	close_array(&w)
	str_member(&w, "model_archetype", "")
	str_member(&w, "primary_associated_entity", "")
	str_member(&w, "anim_graph_name", "")
	str_member(&w, "base_model_name", "")
	close_object(&w, false)
	close_object(&w, false)
	return strings.to_string(w.b)
}

// A character in its parts: every mesh a body group of its own, shown at
// first, off as its second choice.
Parted_Model :: struct {
	mesh_file:   string,
	// The mesh nodes of the file, a piece each.
	meshes:      []string,
	rotation:    [3]f32,
	translation: [3]f32,
	scale:       f32,
	materials:   kv3.Value,
	remaps:      []Material_Remap,
}

// The body group that shows and hides one of its meshes.
parted_group :: proc(mesh: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({mesh, "_group"}, allocator)
}

write_parted_model :: proc(m: Parted_Model, allocator := context.allocator) -> string {
	w := Writer {
		b       = strings.builder_make(0, 8192, allocator),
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
	for name in m.meshes {
		open_object(&w, "")
		str_member(&w, "_class", "RenderMeshFile")
		str_member(&w, "name", name)
		str_member(&w, "filename", m.mesh_file)
		vector_member(&w, "import_translation", m.translation)
		vector_member(&w, "import_rotation", m.rotation)
		number(&w, "import_scale", m.scale)
		str_member(&w, "align_origin_x_type", "None")
		str_member(&w, "align_origin_y_type", "None")
		str_member(&w, "align_origin_z_type", "None")
		str_member(&w, "parent_bone", "")
		open_object(&w, "import_filter")
		boolean(&w, "exclude_by_default", true)
		key_line(&w, "exception_list")
		strings.write_string(&w.b, "[ ")
		quoted_value(&w, name)
		strings.write_string(&w.b, " ]")
		strings.write_string(&w.b, w.newline)
		close_object(&w, false)
		close_object(&w, true)
	}
	close_array(&w)
	close_object(&w, true)
	material_groups(&w, m.materials, m.remaps)
	// No two nodes share a name: ModelDoc renames one that does, and the group
	// is then not found by it.
	open_object(&w, "")
	str_member(&w, "_class", "BodyGroupList")
	open_array(&w, "children")
	for name in m.meshes {
		open_object(&w, "")
		str_member(&w, "_class", "BodyGroup")
		str_member(&w, "name", parted_group(name))
		open_array(&w, "children")
		for shown in ([2]bool{true, false}) {
			open_object(&w, "")
			str_member(&w, "_class", "BodyGroupChoice")
			str_member(&w, "name", strings.concatenate({name, shown ? "_shown" : "_hidden"}, context.temp_allocator))
			key_line(&w, "meshes")
			strings.write_string(&w.b, "[ ")
			if shown {
				quoted_value(&w, name)
			}
			strings.write_string(&w.b, " ]")
			strings.write_string(&w.b, w.newline)
			close_object(&w, true)
		}
		close_array(&w)
		boolean(&w, "hidden_in_tools", false)
		close_object(&w, true)
	}
	close_array(&w)
	close_object(&w, true)
	// Every bone stays, also one with no skin of its own: the character moves
	// them all.
	open_object(&w, "")
	str_member(&w, "_class", "BoneMarkupList")
	open_array(&w, "children")
	close_array(&w)
	str_member(&w, "bone_cull_type", "None")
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

// The MaterialGroupList of a model's own text, nil without one.
material_group_list :: proc(text: string, allocator := context.allocator) -> kv3.Value {
	root, parse_error := kv3.parse(text, allocator)
	if parse_error != "" {
		return nil
	}
	for child in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		if kv3.get_string(child, "_class") == "MaterialGroupList" && !is_disabled(child) {
			return child
		}
	}
	return nil
}

@(private = "file")
material_groups :: proc(w: ^Writer, list: kv3.Value, remaps: []Material_Remap) {
	open_object(w, "")
	str_member(w, "_class", "MaterialGroupList")
	open_array(w, "children")
	remap :: proc(w: ^Writer, r: Material_Remap) {
		open_object(w, "")
		str_member(w, "from", r.from)
		str_member(w, "to", r.to)
		close_object(w, true)
	}
	default := false
	for item in kv3.get_array(list, "children") {
		is_default := kv3.get_string(item, "_class") == "DefaultMaterialGroup"
		open_object(w, "")
		for member in item.(kv3.Object) or_else nil {
			if member.key != "remaps" {
				value_member(w, member.key, member.value)
			}
		}
		open_array(w, "remaps")
		for r in kv3.get_array(item, "remaps") {
			remap(w, {kv3.get_string(r, "from"), kv3.get_string(r, "to")})
		}
		if is_default && !default {
			default = true
			for r in remaps {
				remap(w, r)
			}
		}
		close_array(w)
		close_object(w, true)
	}
	if !default {
		open_object(w, "")
		str_member(w, "_class", "DefaultMaterialGroup")
		open_array(w, "remaps")
		for r in remaps {
			remap(w, r)
		}
		close_array(w)
		boolean(w, "use_global_default", false)
		str_member(w, "global_default_material", "")
		close_object(w, true)
	}
	close_array(w)
	close_object(w, true)
}

// Any value under a key, as ModelDoc writes it.
@(private = "file")
value_member :: proc(w: ^Writer, key: string, value: kv3.Value) {
	buffer: [64]byte
	#partial switch v in value {
	case bool:
		boolean(w, key, v)
	case i64:
		raw_member(w, key, strconv.write_int(buffer[:], v, 10))
	case f64:
		raw_member(w, key, physics_number(buffer[:], f32(v)))
	case string:
		str_member(w, key, v)
	case kv3.Object:
		open_object(w, key)
		for m in v {
			value_member(w, m.key, m.value)
		}
		close_object(w, false)
	}
}

@(private = "file")
data_list :: proc(w: ^Writer, data: Prop_Data) {
	open_object(w, "")
	str_member(w, "_class", "GameDataList")
	open_array(w, "children")
	prop_data(w, data)
	close_array(w)
	close_object(w, true)
}

@(private = "file")
prop_data :: proc(w: ^Writer, d: Prop_Data, last_comma := true) {
	open_object(w, "")
	str_member(w, "_class", "GenericGameData")
	str_member(w, "game_class", "prop_data")
	open_object(w, "game_keys")
	boolean(w, "bakelighting", true)
	float_member(w, "health", d.health)
	// Under 0 the engine takes its own.
	or_own :: proc(v: f32) -> f32 {
		return v > 0 ? v : -1
	}
	float_member(w, "min_impact_damage_speed", or_own(d.min_impact_speed))
	float_member(w, "impact_damage", or_own(d.impact_damage))
	boolean(w, "flammable", d.flammable)
	boolean(w, "explosive", d.explosive)
	float_member(w, "explosive_damage", d.explosive ? or_own(d.explosive_damage) : -1)
	float_member(w, "explosive_radius", d.explosive ? or_own(d.explosive_radius) : -1)
	float_member(w, "explosive_force", d.explosive ? or_own(d.explosive_force) : -1)
	close_object(w, false)
	end_node(w, last_comma)
}

@(private = "file")
break_list :: proc(w: ^Writer, pieces: []Break_Piece, last_comma := true) {
	open_object(w, "")
	str_member(w, "_class", "BreakPieceList")
	open_array(w, "children")
	for p in pieces {
		open_object(w, "")
		str_member(w, "_class", "BreakPieceExternal")
		str_member(w, "placement_mode", "default")
		str_member(w, "placement_bone", "")
		str_member(w, "placement_attach", "")
		vector_member(w, "offset", {})
		float_member(w, "fadetime", p.fade)
		float_member(w, "random_spawn_chance", 1)
		boolean(w, "is_essential_piece", false)
		boolean(w, "clientonly", p.client_only)
		str_member(w, "collision_tags", BREAK_COLLISION_TAGS)
		str_member(w, "model", p.model)
		close_object(w, true)
	}
	close_array(w)
	end_node(w, last_comma)
}

@(private = "file")
end_node :: proc(w: ^Writer, last_comma: bool) {
	if last_comma {
		close_object(w, true)
		return
	}
	w.depth -= 1
	start_line(w)
	strings.write_byte(&w.b, '}')
}

// text without its BreakPieceList and its prop_data, and without its collision
// when that is asked for: a model that was a prop and is one no more.
clear_break :: proc(text: string, shapes: bool, allocator := context.allocator) -> (result: string, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", parse_error
	}
	node := kv3.get(root, "rootNode")
	_, member, has_children := member_of(node, "children")
	if !has_children {
		return strings.clone(text), ""
	}
	list := kv3.get_array(node, "children")
	start, _, span_ok := kv3.member_span(text, member)
	items, _, items_ok := kv3.item_spans(text, start, context.temp_allocator)
	if !span_ok || !items_ok || len(items) != len(list) {
		return "", "VMDL: its root's children cannot be located"
	}
	edits := make([dynamic]Edit, context.temp_allocator)
	for item, i in list {
		if is_disabled(item) {
			continue
		}
		switch kv3.get_string(item, "_class") {
		case "BreakPieceList":
			append(&edits, removal(text, items[i]))
		case PHYSICS_LIST_CLASS[.Shapes]:
			if shapes {
				append(&edits, removal(text, items[i]))
			}
		case "GameDataList":
			_, inner_member, has_inner := member_of(item, "children")
			if !has_inner {
				continue
			}
			nodes := kv3.get_array(item, "children")
			inner_start, _, inner_ok := kv3.member_span(text, inner_member)
			inner, _, inner_items_ok := kv3.item_spans(text, inner_start, context.temp_allocator)
			if !inner_ok || !inner_items_ok || len(inner) != len(nodes) {
				return "", "VMDL: its GameDataList cannot be located"
			}
			for n, k in nodes {
				if is_prop_data(n) {
					append(&edits, removal(text, inner[k]))
				}
			}
		}
	}
	return len(edits) > 0 ? apply(text, edits[:]) : strings.clone(text), ""
}
