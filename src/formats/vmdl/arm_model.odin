package vmdl

// The Arm Retargeter's ModelDoc work (sbox-humanoid-hand-retargeter's
// HandModelFactory, VmdlSetupService and HandTargetFit.Apply), on KV3 trees
// written back as the library's Kv3.Serialize writes them: a hands model
// wrapping a target, its AnimationList updated without losing authored
// settings, and a weapon's model copied as the owner of retargeted clips.

import "core:fmt"
import "core:strings"

import "../kv3"

MODELDOC30_HEADER :: "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->"

@(private = "file")
F :: struct {
	key:   string,
	value: kv3.Node,
}

@(private = "file")
obj :: proc(fields: ..F) -> kv3.Node {
	o := kv3.make_object()
	for f in fields {
		kv3.set(&o, f.key, f.value)
	}
	return o
}

@(private = "file")
arr :: proc(items: ..kv3.Node) -> kv3.Node {
	a := kv3.make_array()
	append(&a.items, ..items)
	return a
}

@(private = "file")
str :: proc(s: string) -> kv3.Node {return kv3.make_string(s)}

@(private = "file")
boolean_node :: proc(b: bool) -> kv3.Node {return kv3.make_bool(b)}

@(private = "file")
dbl :: proc(v: f64) -> kv3.Node {return kv3.make_double(v)}

// A hands model: a wrapper of base_model, or a model of one mesh file with
// its materials remapped (mesh_names filters the file's mesh nodes), scaled
// from centimetres to inches by scale and turned half round by mirror.
Hand_Model :: struct {
	base_model:  string,
	mesh:        string,
	mesh_scale:  f64,
	remaps:      []Material_Remap,
	mesh_names:  []string,
	scale:       f64,
	mirror:      bool,
}

// A character playing a weapon's third-person clips: the stock character
// (base_model) as it is, its graph swapped for graph and the sequences of
// includes (models holding the clips) added by name.
character_body_document :: proc(base_model, graph: string, includes: []string, allocator := context.allocator) -> kv3.Document {
	context.allocator = allocator
	children := kv3.make_array()
	if len(includes) > 0 {
		list := kv3.make_array()
		for m in includes {
			append(&list.items, obj({"_class", str("AnimIncludeModel")}, {"model", str(m)}))
		}
		append(&children.items, obj({"_class", str("AnimationList")}, {"children", list}))
	}
	root := obj(
		{"_class", str("RootNode")},
		{"children", children},
		{"base_model_name", str(base_model)},
		{"anim_graph_name", str(graph)},
		{"model_archetype", str("")},
		{"primary_associated_entity", str("")},
	)
	return {MODELDOC30_HEADER, obj({"rootNode", root})}
}

hand_model_document :: proc(m: Hand_Model, allocator := context.allocator) -> kv3.Document {
	context.allocator = allocator
	children := kv3.make_array()
	if m.mesh != "" {
		mesh := obj(
			{"_class", str("RenderMeshFile")},
			{"name", str("hands_mesh")},
			{"filename", str(m.mesh)},
			{"import_scale", dbl(m.mesh_scale > 0 ? m.mesh_scale : 1)},
			{"import_translation", kv3.make_numbers({0, 0, 0})},
			{"import_rotation", kv3.make_numbers({0, 0, 0})},
			{"align_origin_x_type", str("None")},
			{"align_origin_y_type", str("None")},
			{"align_origin_z_type", str("None")},
		)
		if len(m.mesh_names) > 0 {
			names := kv3.make_array()
			for n in m.mesh_names {
				append(&names.items, str(n))
			}
			kv3.set(&mesh, "import_filter", obj({"exclude_by_default", boolean_node(true)}, {"exception_list", names}))
		}
		append(&children.items, obj({"_class", str("RenderMeshList")}, {"children", arr(mesh)}))
		append(&children.items, obj({"_class", str("BoneMarkupList")}, {"bone_cull_type", str("None")}, {"children", kv3.make_array()}))
		remaps := kv3.make_array()
		for r in m.remaps {
			append(&remaps.items, obj({"from", str(r.from)}, {"to", str(r.to)}))
		}
		group := obj(
			{"_class", str("DefaultMaterialGroup")},
			{"use_global_default", boolean_node(len(m.remaps) == 0)},
			{"global_default_material", str("materials/dev/reflectivity_50.vmat")},
			{"remaps", remaps},
		)
		append(&children.items, obj({"_class", str("MaterialGroupList")}, {"children", arr(group)}))
	}
	modifier := obj(
		{"_class", str("ModelModifier_ScaleAndMirror")},
		{"scale", dbl(m.scale > 0 ? m.scale : 1.0 / 2.54)},
		{"mirror_x", boolean_node(m.mirror)},
		{"mirror_y", boolean_node(m.mirror)},
		{"mirror_z", boolean_node(false)},
		{"flip_bone_forward", boolean_node(false)},
		{"swap_left_and_right_bones", boolean_node(false)},
	)
	append(&children.items, obj({"_class", str("ModelModifierList")}, {"children", arr(modifier)}))
	root := obj(
		{"_class", str("RootNode")},
		{"children", children},
		{"base_model_name", str(m.base_model)},
		{"anim_graph_name", str("")},
		{"model_archetype", str("")},
		{"primary_associated_entity", str("")},
	)
	return {MODELDOC30_HEADER, obj({"rootNode", root})}
}

// Every object below n whose class is class, depth first.
@(private = "file")
nodes_of_class :: proc(n: ^kv3.Node, class: string, out: ^[dynamic]^kv3.Node) {
	#partial switch n.kind {
	case .Object:
		if kv3.text_of(n, "_class") == class {
			append(out, n)
		}
		for &f in n.members {
			nodes_of_class(&f.value, class, out)
		}
	case .Array:
		for &item in n.items {
			nodes_of_class(&item, class, out)
		}
	}
}

// The product of a model's ScaleAndMirror scales, and whether its mirrors
// turn it half round (x and y mirrored, z not, an odd number of times).
model_scale_and_turn :: proc(doc: ^kv3.Document) -> (scale: f64, turn: bool) {
	scale = 1
	modifiers := make([dynamic]^kv3.Node, context.temp_allocator)
	nodes_of_class(&doc.root, "ModelModifier_ScaleAndMirror", &modifiers)
	for m in modifiers {
		if s := kv3.member(m, "scale"); s != nil && (s.kind == .Double || s.kind == .Int) {
			scale *= kv3.number(s)
		}
		if kv3.bool_of(m, "mirror_x") && kv3.bool_of(m, "mirror_y") && !kv3.bool_of(m, "mirror_z") {
			turn = !turn
		}
	}
	return
}

// Applies a target fit to every scale modifier: the import scale times the
// cm-to-inch factor, and both mirrors for a half turn (HandTargetFit.Apply).
apply_target_fit :: proc(doc: ^kv3.Document, scale: f64, turn: bool) {
	modifiers := make([dynamic]^kv3.Node, context.temp_allocator)
	nodes_of_class(&doc.root, "ModelModifier_ScaleAndMirror", &modifiers)
	for m in modifiers {
		kv3.set(m, "scale", dbl(scale / 2.54))
		kv3.set(m, "mirror_x", boolean_node(turn))
		kv3.set(m, "mirror_y", boolean_node(turn))
	}
}

// ---- the AnimationList ---------------------------------------------------------------------

Hand_Anim_Entry :: struct {
	name, source: string,
	looping:      bool,
}

Configured_Animation :: struct {
	requested, sequence, source: string,
}

Vmdl_Setup_Options :: struct {
	model_path:        string,
	bind_source:       string,
	bind_name:         string,
	auto_graph:        bool,
	weapon_compatible: bool,
	// Configure AnimGraph2 on the skeleton in this DMX (a model, not a
	// clip); "" configures AnimGraph1.
	graph2_skeleton:   string,
}

Vmdl_Setup :: struct {
	doc:            kv3.Document,
	changed:        bool,
	bind_added:     bool,
	bind_name:      string,
	animations:     []Configured_Animation,
	changes:        []string,
	// The hands graph to write ("" for none): its path, its AnimGraph1 text
	// (converted for AnimGraph2), and for AnimGraph2 each sequence's clip
	// source (the DMX each .anim plays) and the .skel.
	graph_path:     string,
	graph1:         string,
	graph2:         bool,
	graph2_skel:    string,
	graph2_clips:   map[string]string,
	initial:        string,
}

// Normalises an assets-relative path ending in extension, or why it is not one.
normalize_asset_path :: proc(path, extension: string, allocator := context.allocator) -> (out: string, error: string) {
	if strings.trim_space(path) == "" {
		return "", "the path is empty"
	}
	p, _ := strings.replace_all(path, `\`, "/", allocator)
	bad := strings.has_prefix(p, "/") || strings.contains(p, ":")
	for c in p {
		bad ||= c < 0x20
	}
	for part in strings.split(p, "/", context.temp_allocator) {
		bad ||= part == "" || part == "." || part == ".."
	}
	if bad || !strings.has_suffix(strings.to_lower(p, context.temp_allocator), extension) {
		return "", fmt.aprintf("Expected an assets-relative %s path: %s", extension, path, allocator = allocator)
	}
	return p, ""
}

@(private = "file")
children_array :: proc(n: ^kv3.Node) -> ^kv3.Node {
	c := kv3.member(n, "children")
	if c == nil || c.kind != .Array {
		kv3.set(n, "children", kv3.make_array())
		c = kv3.member(n, "children")
	}
	return c
}

@(private = "file")
sequence_nodes :: proc(children: ^kv3.Node, out: ^[dynamic]^kv3.Node) {
	for &n in children.items {
		if n.kind != .Object {
			continue
		}
		if kv3.text_of(&n, "_class") == "Folder" {
			sequence_nodes(children_array(&n), out)
		} else {
			append(out, &n)
		}
	}
}

@(private = "file")
anim_file_node :: proc(name, path: string, looping: bool) -> kv3.Node {
	return obj(
		{"_class", str("AnimFile")},
		{"name", str(name)},
		{"activity_name", str("")},
		{"activity_weight", kv3.make_int(1)},
		{"weight_list_name", str("")},
		{"fade_in_time", dbl(0.2)},
		{"fade_out_time", dbl(0.2)},
		{"looping", boolean_node(looping)},
		{"delta", boolean_node(false)},
		{"worldSpace", boolean_node(false)},
		{"hidden", boolean_node(false)},
		{"anim_markup_ordered", boolean_node(false)},
		{"disable_compression", boolean_node(false)},
		{"disable_interpolation", boolean_node(false)},
		{"enable_scale", boolean_node(false)},
		{"source_filename", str(path)},
		{"start_frame", kv3.make_int(-1)},
		{"end_frame", kv3.make_int(-1)},
		{"framerate", dbl(-1)},
		{"take", kv3.make_int(0)},
		{"reverse", boolean_node(false)},
	)
}

// Adds or updates the hands' sequences in a model (VmdlSetupService.Prepare):
// a changed source gets a _retargeted suffix rather than replacing authored
// work, a bind pose is added unless there is one, and a model with no graph
// gets a hands graph playing its looping idle (or the bind pose) unless the
// arms bonemerge onto a weapon.
prepare_hand_vmdl :: proc(text: string, entries: []Hand_Anim_Entry, options: Vmdl_Setup_Options, allocator := context.allocator) -> (setup: Vmdl_Setup, error: string) {
	context.allocator = allocator
	model_path, bind_source: string
	if model_path, error = normalize_asset_path(options.model_path, ".vmdl"); error != "" {
		return
	}
	if bind_source, error = normalize_asset_path(options.bind_source, ".dmx"); error != "" {
		return
	}
	bind_name := options.bind_name != "" ? options.bind_name : "bindPose"
	seen := make(map[string]bool, len(entries), context.temp_allocator)
	for e in entries {
		if strings.trim_space(e.name) == "" {
			return {}, "An animation has no name."
		}
		if _, error = normalize_asset_path(e.source, ".dmx", context.temp_allocator); error != "" {
			return
		}
		key := strings.to_lower(e.name, context.temp_allocator)
		if key in seen {
			return {}, "The batch contains duplicate animation names."
		}
		seen[key] = true
		if strings.equal_fold(e.name, bind_name) {
			return {}, "The bind-pose name is reserved; rename the input animation."
		}
	}
	doc, parse_error := kv3.parse_document(text)
	if parse_error != "" {
		return {}, parse_error
	}
	root := kv3.member(&doc.root, "rootNode")
	if root == nil || kv3.text_of(root, "_class") != "RootNode" {
		return {}, "VMDL has no ModelDoc RootNode."
	}
	changes := make([dynamic]string)
	root_children := children_array(root)
	list: ^kv3.Node
	count := 0
	for &n in root_children.items {
		if kv3.text_of(&n, "_class") == "AnimationList" {
			count += 1
			list = &n
		}
	}
	if count > 1 {
		return {}, "VMDL has multiple AnimationLists; resolve this before setup."
	}
	if list == nil {
		append(&root_children.items, obj({"_class", str("AnimationList")}, {"children", kv3.make_array()}, {"default_root_bone_name", str("")}))
		list = &root_children.items[len(root_children.items) - 1]
		append(&changes, "Added AnimationList.")
	}
	// Names to nodes, compared without regard to case.
	names := make(map[string]^kv3.Node, 64, context.temp_allocator)
	nodes := make([dynamic]^kv3.Node, context.temp_allocator)
	sequence_nodes(children_array(list), &nodes)
	for n in nodes {
		name := kv3.text_of(n, "name")
		if name == "" {
			continue
		}
		key := strings.to_lower(name, context.temp_allocator)
		if key in names {
			return {}, fmt.aprintf("VMDL contains duplicate sequence name '%s'.", name)
		}
		names[key] = n
	}
	Upserter :: struct {
		list:    ^kv3.Node,
		names:   ^map[string]^kv3.Node,
		changes: ^[dynamic]string,
	}
	u := Upserter{list, &names, &changes}
	upsert :: proc(u: ^Upserter, entry: Hand_Anim_Entry) -> string {
		path, _ := normalize_asset_path(entry.source, ".dmx")
		name := entry.name
		suffix := 0
		for {
			occupied, taken := u.names[strings.to_lower(name, context.temp_allocator)]
			if !taken {
				break
			}
			source, _ := strings.replace_all(kv3.text_of(occupied, "source_filename"), `\`, "/", context.temp_allocator)
			if kv3.text_of(occupied, "_class") == "AnimFile" && strings.equal_fold(source, path) {
				break
			}
			suffix += 1
			name = suffix == 1 ? strings.concatenate({entry.name, "_retargeted"}) : fmt.aprintf("%s_retargeted_%d", entry.name, suffix)
		}
		if current, exists := u.names[strings.to_lower(name, context.temp_allocator)]; exists {
			loop := kv3.member(current, "looping")
			if loop == nil || loop.kind != .Bool || loop.boolean != entry.looping {
				kv3.set(current, "looping", boolean_node(entry.looping))
				append(u.changes, fmt.aprintf("Updated looping for '%s'.", name))
			}
		} else {
			list_children := children_array(u.list)
			append(&list_children.items, anim_file_node(name, path, entry.looping))
			u.names[strings.to_lower(name)] = &list_children.items[len(list_children.items) - 1]
			// Appending may move the array: look the nodes up again.
			refresh_names(u)
			append(u.changes, fmt.aprintf("Added sequence '%s'.", name))
		}
		return name
	}
	refresh_names :: proc(u: ^Upserter) {
		clear(u.names)
		nodes := make([dynamic]^kv3.Node, context.temp_allocator)
		sequence_nodes(children_array(u.list), &nodes)
		for n in nodes {
			if name := kv3.text_of(n, "name"); name != "" {
				u.names[strings.to_lower(name)] = n
			}
		}
	}
	bind_added := false
	actual_bind: string
	if existing, ok := names[strings.to_lower(bind_name, context.temp_allocator)]; ok && kv3.text_of(existing, "_class") == "AnimFile" {
		actual_bind = bind_name
		if strings.trim_space(kv3.text_of(existing, "source_filename")) == "" {
			return {}, "The existing bind pose has no source file."
		}
	} else {
		before := len(names)
		actual_bind = upsert(&u, {bind_name, bind_source, false})
		bind_added = len(names) > before
	}
	configured := make([dynamic]Configured_Animation)
	for e in entries {
		path, _ := normalize_asset_path(e.source, ".dmx")
		append(&configured, Configured_Animation{e.name, upsert(&u, e), path})
	}
	initial := actual_bind
	for e, i in entries {
		lower := strings.to_lower(e.name, context.temp_allocator)
		if e.looping && strings.contains(lower, "idle") && !strings.has_suffix(lower, "_delta") {
			initial = configured[i].sequence
			break
		}
	}
	setup.initial = initial
	graph1 := kv3.text_of(root, "anim_graph_name")
	graph2 := kv3.text_of(root, "animation_graph_name")
	if options.graph2_skeleton != "" && options.auto_graph && !options.weapon_compatible {
		skeleton_source: string
		if skeleton_source, error = normalize_asset_path(options.graph2_skeleton, ".dmx"); error != "" {
			return
		}
		skel := strings.concatenate({skeleton_source[:len(skeleton_source) - 4], ".skel"})
		setup.graph2 = true
		setup.graph2_skel = skel
		setup.graph2_clips = make(map[string]string)
		for c in configured {
			setup.graph2_clips[c.sequence] = c.source
		}
		if strings.trim_space(graph1) == "" && strings.trim_space(graph2) == "" {
			setup.graph_path = strings.concatenate({model_path[:len(model_path) - 5], "_hands.ag"})
			if initial == actual_bind {
				if b, ok := names[strings.to_lower(actual_bind, context.temp_allocator)]; ok {
					source, _ := strings.replace_all(kv3.text_of(b, "source_filename"), `\`, "/")
					setup.graph2_clips[actual_bind] = source
				}
			}
			setup.graph1 = write_hand_graph1(initial, model_path)
			kv3.set(root, "animation_graph_name", str(setup.graph_path))
			append(&changes, fmt.aprintf("Assigned standalone AnimGraph2 hand graph '%s' using '%s'.", setup.graph_path, initial))
		}
	} else if options.auto_graph && !options.weapon_compatible && strings.trim_space(graph1) == "" {
		setup.graph_path = strings.concatenate({model_path[:len(model_path) - 5], "_hands.vanmgrph"})
		setup.graph1 = write_hand_graph1(initial, model_path)
		kv3.set(root, "anim_graph_name", str(setup.graph_path))
		append(&changes, fmt.aprintf("Assigned standalone hand graph '%s' using '%s'.", setup.graph_path, initial))
	}
	setup.doc = doc
	setup.changed = len(changes) > 0
	setup.bind_added = bind_added
	setup.bind_name = actual_bind
	setup.animations = configured[:]
	setup.changes = changes[:]
	return setup, ""
}

// ---- a weapon's model as an owner of retargeted clips ---------------------------------------

// Reads a prefab's document by asset path.
Prefab_Reader :: struct {
	data: rawptr,
	read: proc(data: rawptr, path: string) -> (text: string, ok: bool),
}

// Replaces every Prefab node by the children of its file's root, recursively,
// so the copy owns what it pulls in; the prefabs it could not read. A prefab
// placed in a list (an IKData, an AnimationList) holds a list of that class
// itself: its children join the list, as ModelDoc merges them, rather than
// nesting a second list the compiler cannot read (it crashes on a nested
// IKData and leaves a nested AnimationList's clips unresolved).
inline_prefabs :: proc(doc: ^kv3.Document, reader: Prefab_Reader, allocator := context.allocator) -> (missing: []string) {
	context.allocator = allocator
	out := make([dynamic]string)
	expand :: proc(n: ^kv3.Node, reader: Prefab_Reader, depth: int, out: ^[dynamic]string, list_class: string) {
		#partial switch n.kind {
		case .Object:
			class := kv3.text_of(n, "_class")
			for &f in n.members {
				expand(&f.value, reader, depth, out, f.key == "children" ? class : "")
			}
		case .Array:
			items := make([dynamic]kv3.Node)
			changed := false
			for &item in n.items {
				if item.kind == .Object && kv3.text_of(&item, "_class") == "Prefab" && depth < 16 {
					path := kv3.text_of(&item, "target_file")
					text, ok := reader.read(reader.data, path)
					if ok {
						prefab, parse_error := kv3.parse_document(text)
						if parse_error == "" {
							if root := kv3.member(&prefab.root, "rootNode"); root != nil {
								kids := children_array(root)
								for &k in kids.items {
									expand(&k, reader, depth + 1, out, "")
									if list_class != "" && kv3.text_of(&k, "_class") == list_class {
										append(&items, ..children_array(&k).items[:])
									} else {
										append(&items, k)
									}
								}
								changed = true
								continue
							}
						}
					}
					append(out, path)
				}
				expand(&item, reader, depth, out, "")
				append(&items, item)
			}
			if changed {
				n.items = merge_lists(items)
			}
		}
	}
	expand(&doc.root, reader, 0, &out, "")
	return out[:]
}

// A list's items with every unnamed container (an IKData, a WeightListList)
// of a class seen before merged into the first of its class, as ModelDoc
// merges the lists prefabs bring.
@(private = "file")
merge_lists :: proc(items: [dynamic]kv3.Node) -> [dynamic]kv3.Node {
	out := make([dynamic]kv3.Node, 0, len(items))
	container :: proc(n: ^kv3.Node) -> bool {
		return n.kind == .Object && kv3.member(n, "children") != nil && kv3.member(n, "name") == nil && kv3.text_of(n, "_class") != "Folder"
	}
	for &item in items {
		if container(&item) {
			class := kv3.text_of(&item, "_class")
			first: ^kv3.Node
			for &o in out {
				if container(&o) && kv3.text_of(&o, "_class") == class {
					first = &o
					break
				}
			}
			if first != nil {
				append(&children_array(first).items, ..children_array(&item).items[:])
				continue
			}
		}
		append(&out, item)
	}
	return out
}

// An AnimFile of a model: its name, the source it plays and its markup.
Owner_Anim :: struct {
	node:   ^kv3.Node,
	name:   string,
	source: string,
	take:   int,
	delta:  bool,
}

// Every AnimFile of a model (folders walked), in order.
owner_anim_files :: proc(doc: ^kv3.Document, allocator := context.allocator) -> []Owner_Anim {
	found := make([dynamic]^kv3.Node, context.temp_allocator)
	nodes_of_class(&doc.root, "AnimFile", &found)
	out := make([]Owner_Anim, len(found), allocator)
	for n, i in found {
		source, _ := strings.replace_all(kv3.text_of(n, "source_filename"), `\`, "/", allocator)
		out[i] = {n, kv3.text_of(n, "name"), source, int(kv3.integer_of(n, "take")), kv3.bool_of(n, "delta")}
	}
	return out
}

// Points an AnimFile at a combined clip of its own (take 0, its frame range
// and markup kept).
repoint_anim_file :: proc(a: Owner_Anim, path: string) {
	kv3.set(a.node, "source_filename", str(path))
	kv3.set(a.node, "take", kv3.make_int(0))
}

// Adds a SkeletonFile with the owner's whole skeleton (weapon and arms) and a
// BoneMarkupList keeping every bone, and assigns the graph (AnimGraph1 by
// anim_graph_name, AnimGraph2 by animation_graph_name), clearing the other.
owner_setup :: proc(doc: ^kv3.Document, skeleton_dmx, graph: string, graph2: bool) {
	root := kv3.member(&doc.root, "rootNode")
	children := children_array(root)
	has_markup := false
	for &n in children.items {
		if kv3.text_of(&n, "_class") == "BoneMarkupList" {
			kv3.set(&n, "bone_cull_type", str("None"))
			has_markup = true
		}
	}
	append(&children.items, obj({"_class", str("SkeletonFile")}, {"filename", str(skeleton_dmx)}))
	if !has_markup {
		append(&children.items, obj({"_class", str("BoneMarkupList")}, {"bone_cull_type", str("None")}, {"children", kv3.make_array()}))
	}
	kv3.set(root, "anim_graph_name", str(graph2 ? "" : graph))
	kv3.set(root, "animation_graph_name", str(graph2 ? graph : ""))
	kv3.set(root, "base_model_name", str(""))
}

// Renames bones in the model's IK chains, constraints and weight lists: an
// IK joint or a constraint's bone takes its new name; a weight list gains an
// entry for each renamed bone it weighs (the arms' masks then cover the new
// arms too).
owner_rename_bones :: proc(doc: ^kv3.Document, names: map[string]string) -> (count: int) {
	joints := make([dynamic]^kv3.Node, context.temp_allocator)
	nodes_of_class(&doc.root, "IKChainJoint", &joints)
	for j in joints {
		if to, ok := names[kv3.text_of(j, "bone")]; ok {
			kv3.set(j, "bone", str(to))
			count += 1
		}
	}
	chains := make([dynamic]^kv3.Node, context.temp_allocator)
	nodes_of_class(&doc.root, "IKChain", &chains)
	for c in chains {
		if target := kv3.member(c, "m_DefaultTargetSettings.m_Bone"); target != nil {
			if to, ok := names[kv3.text_of(target, "m_Name")]; ok {
				kv3.set(target, "m_Name", str(to))
				count += 1
			}
		}
	}
	lists := make([dynamic]^kv3.Node, context.temp_allocator)
	nodes_of_class(&doc.root, "WeightList", &lists)
	for l in lists {
		weights := kv3.member(l, "weights")
		if weights == nil || weights.kind != .Array {
			continue
		}
		have := make(map[string]bool, len(weights.items), context.temp_allocator)
		for &w in weights.items {
			have[kv3.text_of(&w, "bone")] = true
		}
		added := make([dynamic]kv3.Node, context.temp_allocator)
		for &w in weights.items {
			to, ok := names[kv3.text_of(&w, "bone")]
			if !ok || have[to] {
				continue
			}
			copy := kv3.clone(w)
			kv3.set(&copy, "bone", str(to))
			append(&added, copy)
			have[to] = true
			count += 1
		}
		append(&weights.items, ..added[:])
	}
	return
}

// Appends an IK chain per (name, joints, target bone) to the model's IKData
// (made when it has none), as the FPS arms prefab defines its two.
owner_add_ik_chains :: proc(doc: ^kv3.Document, chains: []Owner_Ik_Chain) {
	root := kv3.member(&doc.root, "rootNode")
	children := children_array(root)
	data: ^kv3.Node
	for &n in children.items {
		if kv3.text_of(&n, "_class") == "IKData" {
			data = &n
		}
	}
	if data == nil {
		append(&children.items, obj({"_class", str("IKData")}, {"children", kv3.make_array()}))
		data = &children.items[len(children.items) - 1]
	}
	list := children_array(data)
	for c in chains {
		// Joints nest, the shoulder outermost.
		joint: kv3.Node
		for k := len(c.joints) - 1; k >= 0; k -= 1 {
			j := obj({"_class", str("IKChainJoint")}, {"name", str(c.joints[k])})
			if k < len(c.joints) - 1 {
				kv3.set(&j, "children", arr(joint))
			}
			kv3.set(&j, "bone", str(c.joints[k]))
			joint = j
		}
		append(&list.items, obj(
			{"_class", str("IKChain")},
			{"name", str(c.name)},
			{"children", arr(joint)},
			{"m_bDoBonesOrientAlongPositiveX", boolean_node(true)},
			{"m_DefaultSolverSettings.m_nNumIterations", kv3.make_int(6)},
			{"m_DefaultSolverSettings.m_SolverType ", str("IKSOLVER_TwoBone")},
			{"m_DefaultTargetSettings.m_Bone", obj({"m_Name", str(c.target)})},
			{"m_DefaultTargetSettings.m_TargetSource", str("Bone")},
			{"m_Data.m_DefaultTargetSettings.m_AnimgraphParameterNamePosition", obj({"m_id", kv3.make_int(4294967295)})},
			{"m_Data.m_EndEffectorFixedOffsetAttachment", obj({"m_Name", str("")})},
			{"m_Data.m_bParentJointRequiresAlignment", boolean_node(true)},
		))
	}
}

Owner_Ik_Chain :: struct {
	name:   string,
	joints: []string,
	target: string,
}

// The IK chains an AnimGraph1 graph solves and the bones they aim at, from
// its CSolveIKChainAnimNode chain data.
graph1_ik_targets :: proc(doc: ^kv3.Document, allocator := context.allocator) -> (chains: []string, targets: []string) {
	found := make([dynamic]^kv3.Node, context.temp_allocator)
	nodes_of_class(&doc.root, "CSolveIKChainAnimNodeChainData", &found)
	c := make([dynamic]string, allocator)
	t := make([dynamic]string, allocator)
	for n in found {
		append(&c, kv3.text_of(n, "m_IkChain"))
		append(&t, kv3.text_of(kv3.member(kv3.member(n, "m_OverrideTargetSettings"), "m_Bone"), "m_Name"))
	}
	return c[:], t[:]
}

// Adds a CSolveIKChainAnimNode solving each chain onto its target bone
// between an AnimGraph1 graph's root and what it plays, as
// v_weapon_shared_ik.vsubgrph holds the FPS arms on a weapon.
append_ik_graph1 :: proc(doc: ^kv3.Document, chains: []Owner_Ik_Chain) -> (error: string) {
	nodes := kv3.member(kv3.member(&doc.root, "m_nodeManager"), "m_nodes")
	if nodes == nil {
		return "the graph has no nodes"
	}
	root: ^kv3.Node
	for &entry in nodes.items {
		if value := kv3.member(&entry, "value"); kv3.text_of(value, "_class") == "CRootAnimNode" {
			root = value
		}
	}
	if root == nil {
		return "the graph has no root node"
	}
	input := kv3.clone(kv3.member(root, "m_inputConnection")^)
	for c, i in chains {
		id := i64(1900000000 + i)
		chain_data := obj(
			{"_class", str("CSolveIKChainAnimNodeChainData")},
			{"m_IkChain", str(c.name)},
			{"m_SolverSettingSource", str("SOLVEIKCHAINANIMNODESETTINGSOURCE_Override")},
			{"m_OverrideSolverSettings", obj({"m_SolverType", str("IKSOLVER_TwoBone")})},
			{"m_TargetSettingSource", str("SOLVEIKCHAINANIMNODESETTINGSOURCE_Override")},
			{"m_OverrideTargetSettings", obj(
				{"m_TargetSource", str("Bone")},
				{"m_Bone", obj({"m_Name", str(c.target)})},
				{"m_AnimgraphParameterNamePosition", obj({"m_id", kv3.make_int(4294967295)})},
				{"m_TargetCoordSystem", str("World Space")},
			)},
			{"m_DebugSetting", str("SOLVEIKCHAINANIMNODEDEBUGSETTING_None")},
			{"m_flDebugNormalizedLength", dbl(1)},
			{"m_vDebugOffset", kv3.make_numbers({0, 0, 0})},
		)
		node := obj(
			{"_class", str("CSolveIKChainAnimNode")},
			{"m_sName", str(fmt.aprintf("%s (Arm Retargeter grip)", c.name))},
			{"m_vecPosition", kv3.make_numbers({f64(-160 + 180 * i), 160})},
			{"m_nNodeID", obj({"m_id", kv3.make_int(id)})},
			{"m_sNote", str("Holds the retargeted wrist on its baked grip bone through blends")},
			{"m_inputConnection", input},
			{"m_IkChains", arr(chain_data)},
		)
		append(&nodes.items, obj({"key", obj({"m_id", kv3.make_int(id)})}, {"value", node}))
		input = obj({"m_nodeID", obj({"m_id", kv3.make_int(id)})}, {"m_outputID", obj({"m_id", kv3.make_int(4294967295)})})
	}
	// Appending may move the nodes: find the root again.
	for &entry in nodes.items {
		if value := kv3.member(&entry, "value"); kv3.text_of(value, "_class") == "CRootAnimNode" {
			kv3.set(value, "m_inputConnection", input)
		}
	}
	return ""
}

// Points an AnimGraph1 graph's previews at a model.
graph1_preview :: proc(doc: ^kv3.Document, model: string) {
	models := kv3.make_array()
	append(&models.items, str(model))
	kv3.set(&doc.root, "m_previewModels", models)
}
