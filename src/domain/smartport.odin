package domain

// Smart Port's rules on ModelDoc and graph documents (humanoid-retargeter's
// SmartPortSetup, SmartPortGraphs, StockAnimationGraph.CopyForModel,
// SmartPortExtension and SmartPortHeadless' document steps): which nodes come
// from the source and which from the target, bone renames across a graph and
// its subgraphs, the "add the source's clips" graph selector, kept target
// lists and the target's skeleton node. Everything works on parsed KV3 trees;
// reading and writing files is the use case's.

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"

import "../formats/kv3"
import "../formats/model"
import "../formats/resource"

// ModelDoc lists that describe the target's geometry: kept from the target,
// everything else comes from the source.
SMARTPORT_TARGET_LISTS :: [?]string {
	"RenderMeshList",
	"MaterialGroupList",
	"BodyGroupList",
	"LODGroupList",
	"PhysicsShapeList",
	"PhysicsJointList",
	"HitboxSetList",
	"Skeleton",
	"MorphControlList",
	"MorphRuleList",
	"MorphGroupList",
	"ModelModifierList",
}

@(private = "file")
is_target_list :: proc(class: string) -> bool {
	for c in SMARTPORT_TARGET_LISTS {
		if c == class {
			return true
		}
	}
	return false
}

// The ModelDoc root node (rootNode), or nil.
vmdl_root :: proc(doc: ^kv3.Document) -> ^kv3.Node {
	return kv3.member(&doc.root, "rootNode")
}

// The root's node list, or nil.
vmdl_nodes :: proc(doc: ^kv3.Document) -> ^kv3.Node {
	root := vmdl_root(doc)
	nodes := kv3.member(root, "children")
	return nodes != nil && nodes.kind == .Array ? nodes : nil
}

// The first top-level node of a class, or nil.
vmdl_list :: proc(doc: ^kv3.Document, class: string) -> ^kv3.Node {
	nodes := vmdl_nodes(doc)
	if nodes == nil {
		return nil
	}
	for &n in nodes.items {
		if kv3.text_of(&n, "_class") == class {
			return &n
		}
	}
	return nil
}

// A node's children array, made when it has none.
@(private = "file")
children_of :: proc(n: ^kv3.Node) -> ^kv3.Node {
	c := kv3.member(n, "children")
	if c == nil || c.kind != .Array {
		kv3.set(n, "children", kv3.make_array())
		c = kv3.member(n, "children")
	}
	return c
}

// Every object in a tree, depth first, the root first.
smartport_objects :: proc(n: ^kv3.Node, out: ^[dynamic]^kv3.Node) {
	#partial switch n.kind {
	case .Object:
		append(out, n)
		for &f in n.members {
			smartport_objects(&f.value, out)
		}
	case .Array:
		for &item in n.items {
			smartport_objects(&item, out)
		}
	}
}

// The bone or graph nodes below n (n itself first) whose class is class.
@(private = "file")
descendants :: proc(n: ^kv3.Node, class: string, out: ^[dynamic]^kv3.Node) {
	if kv3.text_of(n, "_class") == class {
		append(out, n)
	}
	if c := kv3.member(n, "children"); c != nil && c.kind == .Array {
		for &child in c.items {
			if child.kind == .Object {
				descendants(&child, class, out)
			}
		}
	}
}

// Whether two skeletons match closely enough to copy clips as they are: every
// source bone on the target with the same parent and bind (0.05 units, 0.035
// rad). "" when they do.
smartport_compatibility_error :: proc(target, source: Skeleton) -> string {
	if len(source.bones) == 0 || len(target.bones) == 0 {
		return "Both models need a compiled skeleton."
	}
	for bone in source.bones {
		index := model.find_bone(target, bone.name)
		if index < 0 {
			return fmt.tprintf("Target is missing source bone '%s'.", bone.name)
		}
		actual := target.bones[index]
		parent := actual.parent < 0 ? "" : target.bones[actual.parent].name
		expected := bone.parent < 0 ? "" : source.bones[bone.parent].name
		if parent != expected {
			return fmt.tprintf("Bone '%s' has a different parent.", bone.name)
		}
		distance := linalg.length(actual.rest.translation - bone.rest.translation)
		angle := quaternion_angle(actual.rest.rotation, bone.rest.rotation)
		if math.is_nan(distance) || math.is_nan(angle) || math.is_inf(distance) {
			return fmt.tprintf("Invalid bind transform on '%s'.", bone.name)
		}
		if distance > .05 || angle > .035 {
			return fmt.tprintf("Bone '%s' has a different bind pose. Use retargeting rather than direct Smart Port for this pair.", bone.name)
		}
	}
	return ""
}

// The angle between two rotations, in radians.
quaternion_angle :: proc(a, b: quaternion128) -> f32 {
	dot := abs(real(a) * real(b) + imag(a) * imag(b) + jmag(a) * jmag(b) + kmag(a) * kmag(b))
	return 2 * math.acos(min(dot, 1))
}

// The source's ModelDoc with the target's geometry lists in place of its own,
// previewing the graph at graph_path. Both in the target's source units: the
// recovered source (engine units, no modifiers) is brought there first with
// smartport_to_source_units, and the target's ModelModifierList comes along
// with its other lists. The inputs are left as they were.
smartport_apply :: proc(target_doc, source_doc: kv3.Document, graph_path: string, allocator := context.allocator) -> (out: kv3.Document, error: string) {
	context.allocator = allocator
	out = {source_doc.header, kv3.clone(source_doc.root)}
	target := kv3.Document{target_doc.header, kv3.clone(target_doc.root)}
	source_root, target_root := vmdl_root(&out), vmdl_root(&target)
	if source_root == nil || target_root == nil {
		return {}, "Expected a ModelDoc VMDL source."
	}
	if kv3.text_of(source_root, "base_model_name") != "" || kv3.text_of(target_root, "base_model_name") != "" {
		return {}, "Smart Port needs standalone models, not animation-only Base Models."
	}
	if strings.trim_space(graph_path) == "" {
		return {}, "Source has no animation graph."
	}
	source_nodes, target_nodes := vmdl_nodes(&out), vmdl_nodes(&target)
	if source_nodes == nil || target_nodes == nil {
		return {}, "ModelDoc has no node list."
	}
	if vmdl_list(&target, "RenderMeshList") == nil {
		return {}, "The target has no render mesh."
	}
	if source_modifiers := vmdl_list(&out, "ModelModifierList"); source_modifiers != nil && len(kv3.items_of(source_modifiers, "children")) > 0 {
		return {}, "The recovered source has model modifiers; Smart Port expects it in engine units."
	}
	#reverse for &n, i in source_nodes.items {
		if n.kind == .Object && is_target_list(kv3.text_of(&n, "_class")) {
			ordered_remove(&source_nodes.items, i)
		}
	}
	for &n in target_nodes.items {
		if n.kind == .Object && is_target_list(kv3.text_of(&n, "_class")) {
			append(&source_nodes.items, n)
		}
	}
	kv3.set(source_root, "anim_graph_name", kv3.make_string(graph_path))
	return out, ""
}

// How much the target's ModelModifierList scales what its model holds (its
// meshes, clips, bone origins, attachment and constraint offsets) on the way
// to engine units: the product of its ScaleAndMirror scales. Mirroring,
// swapping sides and other modifiers would have to be undone on every ported
// clip and offset, and are refused.
smartport_source_scale :: proc(target_doc: kv3.Document) -> (scale: f32, error: string) {
	doc := target_doc
	scale = 1
	list := vmdl_list(&doc, "ModelModifierList")
	if list == nil {
		return
	}
	modifiers := make([dynamic]^kv3.Node, context.temp_allocator)
	smartport_objects(list, &modifiers)
	for m in modifiers {
		switch class := kv3.text_of(m, "_class"); class {
		case "ModelModifier_ScaleAndMirror":
			for flag in ([?]string{"mirror_x", "mirror_y", "mirror_z", "flip_bone_forward", "swap_left_and_right_bones"}) {
				if kv3.bool_of(m, flag) {
					return 0, fmt.tprintf("The target's ScaleAndMirror modifier sets %s; Smart Port can only port onto a model it scales.", flag)
				}
			}
			s := f32(kv3.number_of(m, "scale", 1))
			if !(s > 0) || math.is_inf(s) {
				return 0, "The target's ScaleAndMirror modifier has no usable scale."
			}
			scale *= s
		case "Folder", "ModelModifierList":
		case:
			return 0, fmt.tprintf("The target's model modifier %s is not supported by Smart Port.", class)
		}
	}
	return
}

// Brings a recovered ModelDoc's lengths (engine units) into the source units
// of a model whose ScaleAndMirror scales them by scale: bone origins and every
// relative_origin (attachments and their influences, constraint inputs and
// slaves) are divided by it, as the compiler multiplies them back. Game data
// and constraint translation offsets are left alone: the compiler takes them
// as they are.
smartport_to_source_units :: proc(n: ^kv3.Node, scale: f32) {
	if scale == 1 {
		return
	}
	#partial switch n.kind {
	case .Object:
		bone := kv3.text_of(n, "_class") == "Bone"
		for &f in n.members {
			if f.value.kind == .Array && (f.key == "relative_origin" || (bone && f.key == "origin")) {
				for &v in f.value.items {
					if v.kind == .Double || v.kind == .Int || v.kind == .UInt {
						v = kv3.make_double(kv3.number(&v) / f64(scale))
					}
				}
			} else {
				smartport_to_source_units(&f.value, scale)
			}
		}
	case .Array:
		for &item in n.items {
			smartport_to_source_units(&item, scale)
		}
	}
}

// Renames string values in place: any string (but object keys) equal to a
// key of names, with backslashes read as slashes. fold compares without case
// (recovered file paths); bone renames are exact.
smartport_rebase :: proc(n: ^kv3.Node, names: map[string]string, fold := false) {
	lookup :: proc(names: map[string]string, value: string, fold: bool) -> (string, bool) {
		key := value
		if strings.contains_rune(key, '\\') {
			key, _ = strings.replace_all(key, "\\", "/", context.temp_allocator)
		}
		if v, ok := names[key]; ok {
			return v, true
		}
		if fold {
			for k, v in names {
				if strings.equal_fold(k, key) {
					return v, true
				}
			}
		}
		return "", false
	}
	#partial switch n.kind {
	case .Object:
		for &f in n.members {
			if f.value.kind == .String {
				if v, ok := lookup(names, f.value.text, fold); ok {
					f.value = kv3.make_string(v)
				}
			} else {
				smartport_rebase(&f.value, names, fold)
			}
		}
	case .Array:
		for &item in n.items {
			if item.kind == .String {
				if v, ok := lookup(names, item.text, fold); ok {
					item = kv3.make_string(v)
				}
			} else {
				smartport_rebase(&item, names, fold)
			}
		}
	}
}

// Combines recovered engine-space documents after the source's clips were
// retargeted: the source with its bones renamed, the source's helper bones
// added under the target's Skeleton node (at the rig's binds, divided by the
// target's scale: smartport_source_scale), the target's own constraints and
// attachments kept (fitted ones replace the source's of the same name), then
// smartport_apply.
smartport_apply_retargeted :: proc(target_doc, source_doc: kv3.Document, graph_path: string, rig: ^Smartport_Rig, scale: f32 = 1, allocator := context.allocator) -> (out: kv3.Document, error: string) {
	context.allocator = allocator
	target := kv3.Document{target_doc.header, kv3.clone(target_doc.root)}
	source := kv3.Document{source_doc.header, kv3.clone(source_doc.root)}
	smartport_rebase(&source.root, rig.bone_names)
	skeleton := vmdl_list(&target, "Skeleton")
	if skeleton == nil {
		return {}, "Recovered target has no skeleton."
	}
	source_skeleton := vmdl_list(&source, "Skeleton")
	if source_skeleton == nil {
		return {}, "Recovered source has no skeleton."
	}
	found := make([dynamic]^kv3.Node, context.temp_allocator)
	descendants(skeleton, "Bone", &found)
	bones := make(map[string]^kv3.Node, context.temp_allocator)
	original := make(map[string]bool, context.temp_allocator)
	for b in found {
		bones[kv3.text_of(b, "name")] = b
		original[kv3.text_of(b, "name")] = true
	}
	source_found := make([dynamic]^kv3.Node, context.temp_allocator)
	descendants(source_skeleton, "Bone", &source_found)
	source_bones := make(map[string]^kv3.Node, context.temp_allocator)
	for b in source_found {
		source_bones[kv3.text_of(b, "name")] = b
	}
	for bone in rig.target.bones {
		if bone.name in bones {
			continue
		}
		from, ok := source_bones[bone.name]
		if !ok {
			return {}, fmt.aprintf("Recovered source has no bone %s.", bone.name)
		}
		node := kv3.clone(from^)
		kv3.set(&node, "children", kv3.make_array())
		p := bone.rest.translation / scale
		kv3.set(&node, "origin", kv3.make_numbers({f64(p.x), f64(p.y), f64(p.z)}))
		parent := bone.parent < 0 ? skeleton : bones[rig.target.bones[bone.parent].name]
		list := children_of(parent)
		append(&list.items, node)
		// Re-find every bone after the arrays moved.
		clear(&bones)
		refound := make([dynamic]^kv3.Node, context.temp_allocator)
		descendants(skeleton, "Bone", &refound)
		for b in refound {
			bones[kv3.text_of(b, "name")] = b
		}
	}
	// Target skin helpers keep their fitted constraints; the source's
	// graph-only helpers keep theirs.
	if constraints := vmdl_list(&source, "AnimConstraintList"); constraints != nil {
		if entries := kv3.member(constraints, "children"); entries != nil && entries.kind == .Array {
			#reverse for &entry, i in entries.items {
				if entry.kind != .Object {
					continue
				}
				objects := make([dynamic]^kv3.Node, context.temp_allocator)
				smartport_objects(&entry, &objects)
				drop := false
				for o in objects {
					if original[kv3.text_of(o, "constrained_bone")] {
						drop = true
					}
					if kv3.text_of(o, "_class") == "AnimConstraintSlave" && original[kv3.text_of(o, "parent_bone")] {
						drop = true
					}
				}
				if drop {
					ordered_remove(&entries.items, i)
				}
			}
		}
	}
	for type in ([?]string{"AnimConstraintList", "AttachmentList"}) {
		fitted := vmdl_list(&target, type)
		if fitted == nil {
			continue
		}
		fitted_items := kv3.member(fitted, "children")
		if fitted_items == nil || fitted_items.kind != .Array {
			continue
		}
		existing := vmdl_list(&source, type)
		if existing == nil {
			append(&vmdl_nodes(&source).items, kv3.clone(fitted^))
			continue
		}
		items := children_of(existing)
		if type == "AttachmentList" {
			names := make(map[string]bool, context.temp_allocator)
			for &n in fitted_items.items {
				names[kv3.text_of(&n, "name")] = true
			}
			#reverse for &n, i in items.items {
				if n.kind == .Object && names[kv3.text_of(&n, "name")] {
					ordered_remove(&items.items, i)
				}
			}
		}
		for n in fitted_items.items {
			append(&items.items, kv3.clone(n))
		}
	}
	return smartport_apply(target, source, graph_path)
}

// Subgraph paths a graph names (m_subGraphFilename), in order.
smartport_subgraph_references :: proc(graph: ^kv3.Node, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	objects := make([dynamic]^kv3.Node, context.temp_allocator)
	smartport_objects(graph, &objects)
	for o in objects {
		if path := kv3.text_of(o, "m_subGraphFilename"); path != "" {
			p, _ := strings.replace_all(path, "\\", "/", allocator)
			append(&out, p)
		}
	}
	return out[:]
}

// A graph and the subgraph copies its bone renames needed.
Smartport_Graph_Copy :: struct {
	graph:     kv3.Document,
	// Asset path of each copied subgraph, and its text tree.
	subgraphs: map[string]kv3.Document,
	// Subgraphs that could not be read; still referenced as they were.
	unread:    []string,
}

// Reads a subgraph's editable source by asset path; ok false when there is
// none.
Subgraph_Reader :: struct {
	data: rawptr,
	read: proc(data: rawptr, path: string) -> (doc: kv3.Document, ok: bool),
}

// Renames bone references (any string equal to a renamed bone) in a graph and
// every subgraph it reaches; a subgraph whose text changes, directly or below,
// is copied into folder and its parent points at the copy (SmartPortGraphs).
smartport_rebase_graph :: proc(graph: kv3.Document, bone_names: map[string]string, reader: Subgraph_Reader, folder: string, allocator := context.allocator) -> (copy: Smartport_Graph_Copy) {
	context.allocator = allocator
	renames := make(map[string]string)
	for k, v in bone_names {
		if k != v {
			renames[k] = v
		}
	}
	Rebaser :: struct {
		renames: map[string]string,
		reader:  Subgraph_Reader,
		folder:  string,
		outputs: map[string]kv3.Document,
		copies:  map[string]string,
		unread:  [dynamic]string,
	}
	r := Rebaser {
		renames = renames,
		reader  = reader,
		folder  = strings.trim_right(strings.trim_space(folder), "/"),
		outputs = make(map[string]kv3.Document),
		copies  = make(map[string]string),
		unread  = make([dynamic]string),
	}
	r.folder, _ = strings.replace_all(r.folder, "\\", "/")
	rewrite :: proc(r: ^Rebaser, n: ^kv3.Node, chain: ^[dynamic]string) -> (changed: bool) {
		#partial switch n.kind {
		case .Object:
			for &f in n.members {
				if f.value.kind != .String {
					changed |= rewrite(r, &f.value, chain)
					continue
				}
				replacement: string
				ok: bool
				if f.key == "m_subGraphFilename" {
					replacement, ok = subgraph(r, f.value.text, chain)
				} else {
					replacement, ok = r.renames[f.value.text]
				}
				if ok {
					f.value = kv3.make_string(replacement)
					changed = true
				}
			}
		case .Array:
			for &item in n.items {
				if item.kind != .String {
					changed |= rewrite(r, &item, chain)
					continue
				}
				if replacement, ok := r.renames[item.text]; ok {
					item = kv3.make_string(replacement)
					changed = true
				}
			}
		}
		return
	}
	subgraph :: proc(r: ^Rebaser, reference: string, chain: ^[dynamic]string) -> (copy: string, ok: bool) {
		path, _ := strings.replace_all(reference, "\\", "/")
		if path == "" {
			return "", false
		}
		for c in chain {
			if strings.equal_fold(c, path) {
				return "", false
			}
		}
		key := strings.to_lower(path)
		if existing, seen := r.copies[key]; seen {
			return existing, existing != ""
		}
		result := ""
		if doc, read := r.reader.read(r.reader.data, path); !read {
			append(&r.unread, path)
		} else {
			append(chain, path)
			changed := rewrite(r, &doc.root, chain)
			pop(chain)
			if changed {
				name := path[strings.last_index_byte(path, '/') + 1:]
				dot := strings.last_index_byte(name, '.')
				stem := dot >= 0 ? name[:dot] : name
				extension := name[len(stem):]
				prefix := len(r.folder) > 0 ? strings.concatenate({r.folder, "/"}) : ""
				candidate := strings.concatenate({prefix, name})
				for suffix := 2; has_key_fold(r.outputs, candidate); suffix += 1 {
					candidate = fmt.aprintf("%s%s_%d%s", prefix, stem, suffix, extension)
				}
				r.outputs[candidate] = doc
				result = candidate
			}
		}
		r.copies[key] = result
		return result, result != ""
	}
	chain := make([dynamic]string)
	copy.graph = {graph.header, kv3.clone(graph.root)}
	rewrite(&r, &copy.graph.root, &chain)
	copy.subgraphs = r.outputs
	copy.unread = r.unread[:]
	return
}

@(private = "file")
has_key_fold :: proc(m: map[string]kv3.Document, key: string) -> bool {
	for k in m {
		if strings.equal_fold(k, key) {
			return true
		}
	}
	return false
}

// A copy of an AnimGraph1 graph previewing model_path, its logic unchanged;
// the Citizen's preview clothing (bone merge models) left out.
stock_graph_copy_for_model :: proc(graph: kv3.Document, model_path: string, allocator := context.allocator) -> (out: kv3.Document, error: string) {
	context.allocator = allocator
	g := graph
	if g.root.kind != .Object || kv3.text_of(&g.root, "_class") != "CAnimationGraph" {
		return {}, "Expected an editable s&box animation graph source (.vanmgrph)."
	}
	out = {graph.header, kv3.clone(graph.root)}
	models := kv3.make_array()
	append(&models.items, kv3.make_string(model_path))
	kv3.set(&out.root, "m_previewModels", models)
	kv3.set(&out.root, "m_boneMergeModels", kv3.make_array())
	return out, ""
}

// ---- headless steps ------------------------------------------------------------------

// A ModelDoc whose skeleton lives only in its meshes gets a Skeleton node
// describing it (the same bones and binds, its origins divided by the model's
// scale: smartport_source_scale), for Smart Port to merge helper bones into.
// One that has a Skeleton node is returned as it is.
smartport_with_skeleton :: proc(vmdl: kv3.Document, skeleton: Skeleton, scale: f32 = 1, allocator := context.allocator) -> (out: kv3.Document, error: string) {
	context.allocator = allocator
	out = {vmdl.header, kv3.clone(vmdl.root)}
	nodes := vmdl_nodes(&out)
	if nodes == nil {
		return {}, "ModelDoc has no node list."
	}
	if vmdl_list(&out, "Skeleton") != nil {
		return out, ""
	}
	round :: proc(v: f32) -> f64 {
		return math.round(f64(v) * 1e6) / 1e6
	}
	make_bone :: proc(skeleton: Skeleton, index: int, scale: f32) -> kv3.Node {
		b := skeleton.bones[index]
		angles := resource.euler_angles(b.rest.rotation)
		p := b.rest.translation / scale
		node := kv3.make_object()
		kv3.set(&node, "_class", kv3.make_string("Bone"))
		kv3.set(&node, "name", kv3.make_string(b.name))
		kv3.set(&node, "origin", kv3.make_numbers({round(p.x), round(p.y), round(p.z)}))
		kv3.set(&node, "angles", kv3.make_numbers({round(angles.x), round(angles.y), round(angles.z)}))
		kv3.set(&node, "do_not_discard", kv3.make_bool(true))
		kids := kv3.make_array()
		for c, k in skeleton.bones {
			if c.parent == index {
				append(&kids.items, make_bone(skeleton, k, scale))
			}
		}
		kv3.set(&node, "children", kids)
		return node
	}
	top := kv3.make_array()
	for b, i in skeleton.bones {
		if b.parent < 0 {
			append(&top.items, make_bone(skeleton, i, scale))
		}
	}
	node := kv3.make_object()
	kv3.set(&node, "_class", kv3.make_string("Skeleton"))
	kv3.set(&node, "children", top)
	append(&nodes.items, node)
	return out, ""
}

// A named ModelDoc node's identity for clashes: its name, or the bone it
// marks up; none for events, subtractions and motion extraction.
@(private = "file")
identity :: proc(n: ^kv3.Node) -> string {
	switch kv3.text_of(n, "_class") {
	case "AnimEvent", "AnimSubtract", "ExtractMotion":
		return ""
	}
	if name, ok := kv3.has_text(n, "name"); ok {
		return name
	}
	return kv3.text_of(n, "target_bone")
}

// Adds the target's entries of the given list classes back beside the ported
// model's own; an entry whose name the source already uses is skipped with a
// warning.
smartport_keep_target_entries :: proc(vmdl, target: kv3.Document, classes: []string, warnings: ^[dynamic]string, allocator := context.allocator) -> kv3.Document {
	context.allocator = allocator
	if len(classes) == 0 {
		return vmdl
	}
	out := kv3.Document{vmdl.header, kv3.clone(vmdl.root)}
	t := target
	for type in classes {
		kept := vmdl_list(&t, type)
		if kept == nil {
			continue
		}
		existing := vmdl_list(&out, type)
		if existing == nil {
			append(&vmdl_nodes(&out).items, kv3.clone(kept^))
			continue
		}
		items := children_of(existing)
		names := make(map[string]bool, context.temp_allocator)
		objects := make([dynamic]^kv3.Node, context.temp_allocator)
		smartport_objects(items, &objects)
		for o in objects {
			if id := identity(o); id != "" {
				names[strings.to_lower(id, context.temp_allocator)] = true
			}
		}
		kept_items := kv3.member(kept, "children")
		if kept_items == nil || kept_items.kind != .Array {
			continue
		}
		for &entry in kept_items.items {
			if entry.kind != .Object {
				continue
			}
			entry_objects := make([dynamic]^kv3.Node, context.temp_allocator)
			smartport_objects(&entry, &entry_objects)
			clash := ""
			for o in entry_objects {
				if id := identity(o); id != "" && names[strings.to_lower(id, context.temp_allocator)] {
					clash = id
					break
				}
			}
			if clash != "" {
				append(warnings, fmt.aprintf("%s: the target's '%s' was not kept; the source defines the same name.", type, clash))
				continue
			}
			append(&items.items, kv3.clone(entry))
		}
	}
	return out
}

// The model's sequences: the names of its AnimationList's clips and blends.
smartport_sequences :: proc(vmdl: kv3.Document, allocator := context.allocator) -> []string {
	doc := vmdl
	list := vmdl_list(&doc, "AnimationList")
	out := make([dynamic]string, allocator)
	if list == nil {
		return out[:]
	}
	objects := make([dynamic]^kv3.Node, context.temp_allocator)
	smartport_objects(list, &objects)
	seen := make(map[string]bool, context.temp_allocator)
	for o in objects {
		switch kv3.text_of(o, "_class") {
		case "AnimFile", "1DBlend", "2DBlend":
			name, ok := kv3.has_text(o, "name")
			if ok && !seen[name] {
				seen[name] = true
				append(&out, name)
			}
		}
	}
	return out[:]
}

// Every string in a tree.
smartport_strings :: proc(n: ^kv3.Node, out: ^[dynamic]string) {
	#partial switch n.kind {
	case .String:
		append(out, n.text)
	case .Object:
		for &f in n.members {
			smartport_strings(&f.value, out)
		}
	case .Array:
		for &item in n.items {
			smartport_strings(&item, out)
		}
	}
}

// ---- IK goals -------------------------------------------------------------------------

// The IK goals a compiled model's chains (keyvalues' ikdata) and a graph's IK
// nodes drive: goal bone to the end effector it holds (SmartPortIkTargets).
// Adds to goals; an error when a goal gets two different effectors.
smartport_ik_targets :: proc(keyvalues: ^kv3.Node, bones: []string, graph: ^kv3.Node, goals: ^map[string]string) -> (error: string) {
	ikdata := kv3.member(keyvalues, "ikdata")
	if ikdata == nil {
		return ""
	}
	find :: proc(bones: []string, name: string) -> (string, bool) {
		for b in bones {
			if strings.equal_fold(b, name) {
				return b, true
			}
		}
		return "", false
	}
	add :: proc(bones: []string, goals: ^map[string]string, goal, end: string) -> string {
		g, gok := find(bones, goal)
		e, eok := find(bones, end)
		if !gok || !eok {
			return ""
		}
		if previous, ok := goals^[g]; ok && previous != e {
			return fmt.aprintf("Conflicting IK effectors for goal: %s", g)
		}
		(goals^)[g] = e
		return ""
	}
	ends := make(map[string]string, context.temp_allocator)
	for &chain in kv3.items_of(ikdata, "m_IKChains") {
		joints := kv3.items_of(&chain, "m_Joints")
		if len(joints) == 0 {
			continue
		}
		end := kv3.text_of(kv3.member(&joints[len(joints) - 1], "m_Bone"), "m_Name")
		ends[kv3.text_of(&chain, "m_Name")] = end
		target := kv3.member(&chain, "m_DefaultTargetSettings")
		if kv3.text_of(target, "m_TargetSource") == "Bone" {
			if e := add(bones, goals, kv3.text_of(kv3.member(target, "m_Bone"), "m_Name"), end); e != "" {
				return e
			}
		}
	}
	if graph == nil {
		return ""
	}
	objects := make([dynamic]^kv3.Node, context.temp_allocator)
	smartport_objects(graph, &objects)
	for o in objects {
		if kv3.text_of(o, "m_targetType") == "IkTarget_Bone" && kv3.text_of(o, "m_endEffectorType") == "IkEndEffector_Bone" {
			if end, ok := ends[kv3.text_of(o, "m_ikChainName")]; ok {
				if e := add(bones, goals, kv3.text_of(o, "m_targetBoneName"), end); e != "" {
					return e
				}
			}
		}
	}
	return ""
}

// ---- adding the source's clips to the target's setup ------------------------------------

// The graph parameter that selects an added clip; 0 plays the target's graph.
SMARTPORT_PARAMETER :: "hr_smartport_clip"
SMARTPORT_ORIGINAL_OPTION :: "Existing animations"

// A source clip offered by the added selector.
Smartport_Clip :: struct {
	name:     string,
	looping:  bool,
	additive: bool,
	// Hidden or world-space: kept in the model, left out of the selector.
	hidden:   bool,
}

// The target's ModelDoc with the ported model's recovered clips added
// (renamed hr_port_<name>, collision-free), their weight lists (renamed too),
// the ported skeleton (the target's bones and the source's helpers) and the
// graph assigned. names maps each clip's old name to its new one.
smartport_merge_model :: proc(target_doc, ported_doc: kv3.Document, graph_path: string, allocator := context.allocator) -> (out: kv3.Document, names: map[string]string, error: string) {
	context.allocator = allocator
	out = {target_doc.header, kv3.clone(target_doc.root)}
	ported := kv3.Document{ported_doc.header, kv3.clone(ported_doc.root)}
	root := vmdl_root(&out)
	target := vmdl_nodes(&out)
	if root == nil || target == nil || vmdl_nodes(&ported) == nil {
		return {}, nil, "Expected a ModelDoc VMDL source."
	}
	animations := vmdl_list(&ported, "AnimationList")
	if animations == nil {
		return {}, nil, "No recovered animation list."
	}
	used := make(map[string]bool, context.temp_allocator)
	all := make([dynamic]^kv3.Node, context.temp_allocator)
	smartport_objects(&out.root, &all)
	for o in all {
		if name, ok := kv3.has_text(o, "name"); ok {
			used[strings.to_lower(name, context.temp_allocator)] = true
		}
	}
	allocate :: proc(used: ^map[string]bool, name: string) -> string {
		stem := strings.concatenate({"hr_port_", name})
		result := stem
		for suffix := 2; (strings.to_lower(result, context.temp_allocator) in used^); suffix += 1 {
			result = fmt.aprintf("%s_%d", stem, suffix)
		}
		(used^)[strings.to_lower(result)] = true
		return result
	}
	names = make(map[string]string)
	clips := make([dynamic]^kv3.Node, context.temp_allocator)
	smartport_objects(animations, &clips)
	for clip in clips {
		if kv3.text_of(clip, "_class") != "AnimFile" {
			continue
		}
		name, ok := kv3.has_text(clip, "name")
		if !ok {
			return {}, nil, "Unnamed recovered animation."
		}
		if name in names {
			return {}, nil, fmt.aprintf("Two recovered clips are named %s.", name)
		}
		names[name] = allocate(&used, name)
		kv3.set(clip, "name", kv3.make_string(names[name]))
	}
	if len(names) == 0 {
		return {}, nil, "No recovered clips to add."
	}
	for clip in clips {
		if anim, ok := kv3.has_text(clip, "anim_name"); ok {
			if renamed, found := names[anim]; found {
				kv3.set(clip, "anim_name", kv3.make_string(renamed))
			}
		}
	}
	// A folder named as one of the target's (its prefabs' too, which this
	// document does not show) takes that folder's place when the model
	// compiles, dropping the target's clips in it: the ported folders get
	// names of their own.
	for clip in clips {
		if kv3.text_of(clip, "_class") == "Folder" {
			if name, ok := kv3.has_text(clip, "name"); ok {
				kv3.set(clip, "name", kv3.make_string(allocate(&used, name)))
			}
		}
	}
	// Weight lists have references of their own and must not clash with the
	// target's masks.
	if masks := vmdl_list(&ported, "WeightListList"); masks != nil {
		mask_names := make(map[string]string, context.temp_allocator)
		found := make([dynamic]^kv3.Node, context.temp_allocator)
		smartport_objects(masks, &found)
		for mask in found {
			switch kv3.text_of(mask, "_class") {
			case "WeightList":
				name := kv3.text_of(mask, "name")
				mask_names[name] = allocate(&used, name)
				kv3.set(mask, "name", kv3.make_string(mask_names[name]))
			case "Folder":
				if name, ok := kv3.has_text(mask, "name"); ok {
					kv3.set(mask, "name", kv3.make_string(allocate(&used, name)))
				}
			}
		}
		for clip in clips {
			if list, ok := kv3.has_text(clip, "weight_list_name"); ok {
				if renamed, found_name := mask_names[list]; found_name {
					kv3.set(clip, "weight_list_name", kv3.make_string(renamed))
				}
			}
		}
		if destination := vmdl_list(&out, "WeightListList"); destination == nil {
			append(&target.items, masks^)
		} else {
			append(&children_of(destination).items, ..children_of(masks).items[:])
		}
	}
	if existing := vmdl_list(&out, "AnimationList"); existing == nil {
		append(&target.items, animations^)
	} else {
		append(&children_of(existing).items, ..children_of(animations).items[:])
	}
	// The ported skeleton carries the source's helpers; the target's binds stay.
	if skeleton := vmdl_list(&ported, "Skeleton"); skeleton != nil {
		#reverse for &n, i in target.items {
			if kv3.text_of(&n, "_class") == "Skeleton" {
				ordered_remove(&target.items, i)
			}
		}
		append(&target.items, skeleton^)
	}
	kv3.set(vmdl_root(&out), "anim_graph_name", kv3.make_string(graph_path))
	return out, names, ""
}

// The target's graph previewing model_path, its output routed through a
// selector: option 0 its original output, then one sequence node per clip
// (additive ones layered over the original), chosen by an enum parameter.
// New nodes are placed beside the existing layout.
smartport_extend_graph :: proc(graph: kv3.Document, model_path: string, clips: []Smartport_Clip, allocator := context.allocator) -> (out: kv3.Document, parameter: string, error: string) {
	context.allocator = allocator
	if len(clips) == 0 {
		return {}, "", "No visible clips to connect to the graph."
	}
	out, error = stock_graph_copy_for_model(graph, model_path)
	if error != "" {
		return
	}
	root := &out.root
	manager := kv3.member(root, "m_nodeManager")
	nodes := kv3.member(manager, "m_nodes")
	if manager == nil || nodes == nil || nodes.kind != .Array {
		return {}, "", "This target graph has no editable node list."
	}
	list := kv3.member(root, "m_pParameterList")
	if list == nil || list.kind != .Object {
		l := kv3.make_object()
		kv3.set(&l, "_class", kv3.make_string("CAnimParameterList"))
		kv3.set(root, "m_pParameterList", l)
		list = kv3.member(root, "m_pParameterList")
	}
	if p := kv3.member(list, "m_Parameters"); p == nil || p.kind != .Array {
		kv3.set(list, "m_Parameters", kv3.make_array())
	}
	outputs := make([dynamic]^kv3.Node, context.temp_allocator)
	for &n in nodes.items {
		if value := kv3.member(&n, "value"); value != nil && kv3.text_of(value, "_class") == "CRootAnimNode" {
			append(&outputs, value)
		}
	}
	if len(outputs) != 1 || kv3.member(outputs[0], "m_inputConnection") == nil || kv3.member(outputs[0], "m_inputConnection").kind != .Object {
		return {}, "", "This target graph must have one connected output."
	}
	original := kv3.clone(kv3.member(outputs[0], "m_inputConnection")^)
	input_id := kv3.member(kv3.member(&original, "m_nodeID"), "m_id")
	MISSING :: 4294967295
	if input_id == nil || kv3.integer(input_id) == MISSING {
		return {}, "", "The target graph output is disconnected."
	}
	connected := false
	for &n in nodes.items {
		if key := kv3.member(kv3.member(&n, "key"), "m_id"); key != nil && kv3.integer(key) == kv3.integer(input_id) {
			connected = true
		}
	}
	if !connected {
		return {}, "", "The target graph output is disconnected."
	}
	ids := make(map[i64]bool, context.temp_allocator)
	all := make([dynamic]^kv3.Node, context.temp_allocator)
	smartport_objects(root, &all)
	for o in all {
		if id := kv3.member(o, "m_id"); id != nil && (id.kind == .Int || id.kind == .UInt) {
			ids[kv3.integer(id)] = true
		}
	}
	next: i64 = 1
	allocate :: proc(ids: ^map[i64]bool, next: ^i64) -> i64 {
		for (next^ in ids^) {
			next^ += 1
		}
		(ids^)[next^] = true
		next^ += 1
		return next^ - 1
	}
	id_node :: proc(id: i64) -> kv3.Node {
		n := kv3.make_object()
		kv3.set(&n, "m_id", kv3.make_int(id))
		return n
	}
	connection :: proc(id: i64) -> kv3.Node {
		n := kv3.make_object()
		kv3.set(&n, "m_nodeID", id_node(id))
		kv3.set(&n, "m_outputID", id_node(MISSING))
		return n
	}
	parameters := kv3.member(list, "m_Parameters")
	used := make(map[string]bool, context.temp_allocator)
	for &p in parameters.items {
		used[strings.to_lower(kv3.text_of(&p, "m_name"), context.temp_allocator)] = true
	}
	parameter = SMARTPORT_PARAMETER
	for suffix := 2; (strings.to_lower(parameter, context.temp_allocator) in used); suffix += 1 {
		parameter = fmt.aprintf("%s_%d", SMARTPORT_PARAMETER, suffix)
	}
	parameter_id := allocate(&ids, &next)
	options := kv3.make_array()
	append(&options.items, kv3.make_string(SMARTPORT_ORIGINAL_OPTION))
	selector_children := kv3.make_array()
	append(&selector_children.items, kv3.clone(original))
	tags := kv3.make_array()
	append(&tags.items, id_node(MISSING))
	start_x, start_y: f64 = math.inf_f64(-1), math.inf_f64(1)
	for &n in nodes.items {
		if p := kv3.member(kv3.member(&n, "value"), "m_vecPosition"); p != nil && p.kind == .Array && len(p.items) >= 2 {
			start_x = max(start_x, kv3.number(&p.items[0]))
			start_y = min(start_y, kv3.number(&p.items[1]))
		}
	}
	if math.is_inf(start_x) {
		start_x, start_y = 0, 0
	}
	start_x += 500
	added := 0
	add :: proc(nodes: ^kv3.Node, ids: ^map[i64]bool, next: ^i64, added: ^int, x, y: f64, node: kv3.Node) -> i64 {
		n := node
		id := allocate(ids, next)
		kv3.set(&n, "m_nNodeID", id_node(id))
		kv3.set(&n, "m_vecPosition", kv3.make_numbers({x + f64(added^ % 4 * 500), y + f64(added^ / 4 * 300)}))
		added^ += 1
		entry := kv3.make_object()
		kv3.set(&entry, "key", id_node(id))
		kv3.set(&entry, "value", n)
		append(&nodes.items, entry)
		return id
	}
	for clip in clips {
		sequence := kv3.make_object()
		kv3.set(&sequence, "_class", kv3.make_string("CSequenceAnimNode"))
		kv3.set(&sequence, "m_sName", kv3.make_string(clip.name))
		kv3.set(&sequence, "m_sequenceName", kv3.make_string(clip.name))
		kv3.set(&sequence, "m_playbackSpeed", kv3.make_double(1))
		kv3.set(&sequence, "m_bLoop", kv3.make_bool(clip.looping))
		kv3.set(&sequence, "m_tagSpans", kv3.make_array())
		id := add(nodes, &ids, &next, &added, start_x, start_y, sequence)
		if clip.additive {
			layer := kv3.make_object()
			kv3.set(&layer, "_class", kv3.make_string("CAddAnimNode"))
			kv3.set(&layer, "m_sName", kv3.make_string(fmt.aprintf("%s (additive)", clip.name)))
			kv3.set(&layer, "m_baseInput", kv3.clone(original))
			kv3.set(&layer, "m_additiveInput", connection(id))
			kv3.set(&layer, "m_timingBehavior", kv3.make_string("UseChild1"))
			kv3.set(&layer, "m_flTimingBlend", kv3.make_double(.5))
			kv3.set(&layer, "m_footMotionTiming", kv3.make_string("Child1"))
			kv3.set(&layer, "m_bResetBase", kv3.make_bool(false))
			kv3.set(&layer, "m_bResetAdditive", kv3.make_bool(true))
			kv3.set(&layer, "m_bApplyChannelsSeparately", kv3.make_bool(true))
			id = add(nodes, &ids, &next, &added, start_x, start_y, layer)
		}
		append(&selector_children.items, connection(id))
		append(&tags.items, id_node(MISSING))
		append(&options.items, kv3.make_string(clip.name))
	}
	enum_parameter := kv3.make_object()
	kv3.set(&enum_parameter, "_class", kv3.make_string("CEnumAnimParameter"))
	kv3.set(&enum_parameter, "m_name", kv3.make_string(parameter))
	kv3.set(&enum_parameter, "m_id", id_node(parameter_id))
	kv3.set(&enum_parameter, "m_defaultValue", kv3.make_int(0))
	kv3.set(&enum_parameter, "m_enumOptions", options)
	kv3.set(&enum_parameter, "m_bAutoReset", kv3.make_bool(false))
	kv3.set(&enum_parameter, "m_bUseMostRecentValue", kv3.make_bool(true))
	kv3.set(&enum_parameter, "m_previewButton", kv3.make_string("ANIMPARAM_BUTTON_NONE"))
	append(&parameters.items, enum_parameter)
	selector := kv3.make_object()
	kv3.set(&selector, "_class", kv3.make_string("CSelectorAnimNode"))
	kv3.set(&selector, "m_sName", kv3.make_string("Smart Port clips"))
	kv3.set(&selector, "m_children", selector_children)
	kv3.set(&selector, "m_tags", tags)
	kv3.set(&selector, "m_selectionSource", kv3.make_string("SelectionSource_Enum"))
	kv3.set(&selector, "m_enumParamID", id_node(parameter_id))
	kv3.set(&selector, "m_boolParamID", id_node(MISSING))
	kv3.set(&selector, "m_intParamID", id_node(MISSING))
	kv3.set(&selector, "m_intParamMinValue", kv3.make_int(0))
	kv3.set(&selector, "m_intParamMaxValue", kv3.make_int(i64(len(clips))))
	kv3.set(&selector, "m_blendDuration", kv3.make_double(.2))
	kv3.set(&selector, "m_bResetOnChange", kv3.make_bool(true))
	kv3.set(&selector, "m_bSyncCyclesOnChange", kv3.make_bool(false))
	kv3.set(&selector, "m_tagBehavior", kv3.make_string("SelectorTagBehavior_OffWhenFinished"))
	kv3.set(&selector, "m_intParamNames", kv3.make_array())
	curve := kv3.make_object()
	kv3.set(&curve, "m_vControlPoint1", kv3.make_numbers({.25, 0}))
	kv3.set(&curve, "m_vControlPoint2", kv3.make_numbers({.75, 1}))
	kv3.set(&selector, "m_blendCurve", curve)
	selector_id := add(nodes, &ids, &next, &added, start_x, start_y, selector)
	// The output node again: the node list grew.
	for &n in nodes.items {
		if value := kv3.member(&n, "value"); value != nil && kv3.text_of(value, "_class") == "CRootAnimNode" {
			kv3.set(value, "m_inputConnection", connection(selector_id))
		}
	}
	return out, parameter, ""
}

// The guide written beside an extended model: how to select its clips.
smartport_clip_guide :: proc(parameter: string, clips: []Smartport_Clip, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "Smart Port added clips\n\nThe original graph is the default (0). Select a clip with:\nrenderer.Set(\"%s\", 1);\nReturn to the original graph with renderer.Set(\"%s\", 0);\n", parameter, parameter)
	strings.write_string(&b, "Non-looping clips hold their final frame until you select 0. Set 0 before replaying the same clip.\n")
	strings.write_string(&b, "Additive clips layer over the original graph. Hidden/world-space clips are retained in the model for manual graph editing.\n\n")
	for c, i in clips {
		fmt.sbprintf(&b, "%d: %s (%s%s)", i + 1, c.name, c.additive ? "additive, " : "", c.looping ? "loop" : "one-shot")
		if i + 1 < len(clips) {
			strings.write_byte(&b, '\n')
		}
	}
	return strings.to_string(b)
}
