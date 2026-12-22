// The s&box model a rig saves as: a model DMX in inches (Export/DmxExporter.cs)
// and its ModelDoc, carrying the reference rig's constraints, IK, attachments
// and settings (ModelDocExporter.cs, ReferenceModelDoc.cs).
package domain

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../formats/dmx"
import "../formats/kv3"
import "../formats/model"
import "../formats/vmdl"

RIG_MODELDOC_HEADER :: "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->"

// ModelDoc matches the DMX input slot, not the mesh node or the destination
// asset. Keep that identity even when several slots initially point to white.
// Keep indices stable: LODs and other consumers share the source material
// table, not necessarily the same parts or their order of first use.
model_material_slots :: proc(meshes: []model.Mesh, source: []vmdl.Material_Remap, allocator := context.allocator, secondary_default := "") -> (names, unassigned: []string, remaps: []vmdl.Material_Remap) {
	names = make([]string, len(source), allocator)
	slots := make([dynamic]string, 0, len(source), context.temp_allocator)
	bindings := make([dynamic]vmdl.Material_Remap, 0, len(source), allocator)
	for mesh, i in meshes {
		for part in mesh.parts {
			index := part.material
			dest: ^string
			name, target := "", ""
			if index >= 0 && index < len(source) {
				dest = &names[index]
				name, target = source[index].from, source[index].to
			} else {
				if unassigned == nil {
					unassigned = make([]string, len(meshes), allocator)
				}
				dest = &unassigned[i]
				if len(mesh.extra_uvs) > 0 {
					target = secondary_default
				}
			}
			if dest^ != "" {
				continue
			}
			if strings.trim_space(name) == "" {
				name = mesh.name
			}
			// A DMX can itself be the input. Strip directories and only the
			// material extension, not Blender suffixes such as .001.
			name = strings.trim_space(name[strings.last_index_any(name, `/\`) + 1:])
			if has_suffix_fold(name, ".vmat") {
				name = name[:len(name) - len(".vmat")]
			}
			slot, _ := unique_name(name == "" ? "material" : name, slots[:], context.temp_allocator)
			append(&slots, slot)
			// Make the extension explicit so .001 isn't treated as one.
			dest^ = strings.concatenate({slot, ".vmat"}, allocator)
			from := strings.to_lower(dest^, allocator)
			append(&bindings, vmdl.Material_Remap{from = from, to = target == "" ? "materials/default/white.vmat" : target})
		}
	}
	return names, unassigned, bindings[:]
}

// A bone's bind transform relative to its parent (DmxExporter.Local).
rig_bone_local :: proc(rig: ^Rig_Generated, index: int) -> (position: [3]f32, rotation: quaternion128) {
	bone := rig.bones[index]
	if bone.parent < 0 {
		return bone.position, bone.rotation
	}
	parent := rig.bones[bone.parent]
	inverse := rig_q_inverse(parent.rotation)
	return rig_rotate(inverse, bone.position - parent.position), rig_q_normalize_raw(rig_q_mul(inverse, bone.rotation))
}

// DmxExporter.Write: the skeleton as joints and each mesh part as a skinned
// mesh, in inches, split at authored seams (each render corner keeps its
// control point's weights), one face set per material in first-use order.
// Build the DMX and ModelDoc together so filters and remaps cannot diverge.
rig_export_vmdl :: proc(mesh_path: string, character: ^Rig_Character, rig: ^Rig_Generated, materials: map[int]string, allocator := context.allocator) -> (data: []byte, doc, error: string) {
	if message := rig_character_validate(character); message != "" {
		return nil, "", message
	}
	if message := rig_vmdl_bone_names_validate(rig.bones); message != "" {
		return nil, "", message
	}
	if rig.profile.maximum_influences > 4 {
		return nil, "", "DMX export currently supports at most four influences per vertex."
	}
	INCH :: f32(2.54)
	skeleton := model.Skeleton {
		bones   = make([]model.Bone, len(rig.bones), context.temp_allocator),
		up_axis = .Y,
	}
	for b, i in rig.bones {
		position, rotation := rig_bone_local(rig, i)
		skeleton.bones[i] = {
			name   = rig_vmdl_bone_name(b.name, context.temp_allocator),
			parent = b.parent,
			rest   = {translation = position / INCH, rotation = rotation, scale = {1, 1, 1}},
		}
	}
	meshes := make([]model.Mesh, len(character.meshes), context.temp_allocator)
	part_names := make([]string, len(meshes), context.temp_allocator)
	for &m, index in character.meshes {
		smooth := make([][3]f32, len(m.vertices), context.temp_allocator)
		for t := 0; t + 2 < len(m.triangles); t += 3 {
			a, b, c := m.triangles[t], m.triangles[t + 1], m.triangles[t + 2]
			n := rig_cross(m.vertices[b] - m.vertices[a], m.vertices[c] - m.vertices[a])
			smooth[a] += n
			smooth[b] += n
			smooth[c] += n
		}
		for &n in smooth {
			n = rig_length_sq(n) > 1e-12 ? rig_normalize(n) : {0, 1, 0}
		}
		// Render vertices: one per distinct (control point, normal, uv, colour)
		// among the triangle corners, so seams and hard edges still split. The
		// library wrote one per corner, about six times as many on a smooth mesh.
		corners := len(m.corner_normals) > 0 || len(m.uv_sets) > 0 || len(m.corner_colors) > 0
		corner_of := make([]u32, corners ? len(m.triangles) : 0, context.temp_allocator)
		sources := make([dynamic]i32, 0, len(m.vertices), context.temp_allocator)
		if corners {
			extra := extra_uv_corners(&m)
			unique := make(map[Render_Corner]u32, len(m.vertices), context.temp_allocator)
			for _, k in m.triangles {
				key := render_corner(&m, k, extra)
				key.primary = color_uv_index(&m, character.materials, k)
				at, found := unique[key]
				if !found {
					at = u32(len(sources))
					unique[key] = at
					append(&sources, i32(k))
				}
				corner_of[k] = at
			}
		}
		count := corners ? len(sources) : len(m.vertices)
		name := strings.trim_space(m.name)
		if name == "" {
			buffer: [24]byte
			name = strings.concatenate({"rigged_part_", strconv.write_int(buffer[:], i64(index), 10)}, context.temp_allocator)
		}
		out := model.Mesh {
			name      = name,
			positions = make([][3]f32, count, context.temp_allocator),
			normals   = make([][3]f32, count, context.temp_allocator),
			uvs       = make([][2]f32, count, context.temp_allocator),
			joints    = make([][4]u16, count, context.temp_allocator),
			weights   = make([][4]f32, count, context.temp_allocator),
		}
		if len(m.corner_colors) > 0 {
			out.colors = make([][4]f32, count, context.temp_allocator)
		}
		if len(m.uv_sets) > 1 {
			out.extra_uvs = make([][][2]f32, len(m.uv_sets) - 1, context.temp_allocator)
			for &values in out.extra_uvs {
				values = make([][2]f32, count, context.temp_allocator)
			}
		}
		for i in 0 ..< count {
			// k: the first triangle corner of this render vertex, or -1.
			k := corners ? int(sources[i]) : -1
			v := corners ? int(m.triangles[k]) : i
			out.positions[i] = m.vertices[v] / INCH
			normal := smooth[v]
			if len(m.corner_normals) > 0 && rig_length_sq(m.corner_normals[k]) > 1e-12 {
				normal = rig_normalize(m.corner_normals[k])
			}
			out.normals[i] = normal
			// Canonical v is up; a model's (and the DMX writer's) grows
			// downwards. No coordinates are (0, 0), as the library does.
			primary := color_uv_index(&m, character.materials, k)
			for set, j in m.uv_sets {
				slot := j == 0 ? primary : j == primary ? 0 : j
				dest := slot == 0 ? out.uvs : out.extra_uvs[slot - 1]
				uv := set.values[k]
				dest[i] = {uv.x, 1 - uv.y}
			}
			if len(m.corner_colors) > 0 {
				out.colors[i] = m.corner_colors[k]
			}
			for w, j in rig.weights[index][v] {
				out.joints[i][j] = u16(w.bone)
				out.weights[i][j] = w.weight
			}
		}
		// A split at a seam duplicates the control point's motion too.
		if len(m.morphs) > 0 {
			out.morphs = make([]model.Morph, len(m.morphs), context.temp_allocator)
			for morph, j in m.morphs {
				dst := &out.morphs[j]
				dst.name = morph.name
				dst.deltas = make([][3]f32, count, context.temp_allocator)
				if len(morph.normal_deltas) > 0 {
					dst.normal_deltas = make([][3]f32, count, context.temp_allocator)
				}
				for i in 0 ..< count {
					v := corners ? int(m.triangles[sources[i]]) : i
					dst.deltas[i] = morph.deltas[v] / INCH
					if dst.normal_deltas != nil {
						dst.normal_deltas[i] = morph.normal_deltas[v]
					}
				}
			}
		}
		// Face sets by material, in the order materials first appear.
		triangle_count := len(m.triangles) / 3
		groups := make([dynamic]i32, 0, 4, context.temp_allocator)
		for t in 0 ..< triangle_count {
			key: i32 = len(m.triangle_materials) > 0 ? m.triangle_materials[t] : -1
			found := false
			for g in groups {
				found ||= g == key
			}
			if !found {
				append(&groups, key)
			}
		}
		indices := make([]u32, len(m.triangles), context.temp_allocator)
		parts := make([]model.Mesh_Part, len(groups), context.temp_allocator)
		at := 0
		for g, gi in groups {
			first := at
			for t in 0 ..< triangle_count {
				key: i32 = len(m.triangle_materials) > 0 ? m.triangle_materials[t] : -1
				if key != g {
					continue
				}
				for c in 0 ..< 3 {
					indices[at] = corners ? corner_of[t * 3 + c] : u32(m.triangles[t * 3 + c])
					at += 1
				}
			}
			parts[gi] = {first = first, count = at - first, material = int(g)}
		}
		out.indices = indices
		out.parts = parts
		meshes[index] = out
	}
	source := make([]vmdl.Material_Remap, len(character.materials), context.temp_allocator)
	for m, i in character.materials {
		source[i] = {from = m.name, to = materials[i]}
	}
	slots, unassigned, remaps := model_material_slots(meshes, source, context.temp_allocator, secondary_default = materials[-1])
	// Material fallbacks use the original mesh names. Only then make the DMX
	// nodes and ModelDoc filters agree, resolving collisions after conversion.
	for &mesh, i in meshes {
		node := vmdl.compiled_node_name(mesh.name, context.temp_allocator)
		part_names[i], _ = unique_name(node, part_names[:i], context.temp_allocator)
		mesh.name = part_names[i]
	}
	frames := model_face_frames(meshes, character.expressions)
	meshes = face_export_meshes(meshes, frames)
	hidden := make([]bool, len(part_names), context.temp_allocator)
	for m, i in character.meshes {
		hidden[i] = m.hidden
	}
	doc, error = rig_model_doc(mesh_path, rig, part_names, hidden, remaps, frames, character.variants, source, allocator)
	if error != "" {
		return nil, "", error
	}
	return dmx.write_model(skeleton, meshes, slots, character.name, allocator = allocator, unassigned = unassigned), doc, ""
}

// ---- ModelDoc ---------------------------------------------------------------------------

@(private = "file")
str :: proc(s: string) -> kv3.Value {
	return s
}

@(private = "file")
object :: proc(members: ..kv3.Member, allocator := context.allocator) -> kv3.Value {
	out := make([]kv3.Member, len(members), allocator)
	copy(out, members)
	for &m in out {
		m.at = -1
	}
	return kv3.Object(out)
}

@(private = "file")
member :: proc(key: string, value: kv3.Value) -> kv3.Member {
	return {key = key, value = value, at = -1}
}

@(private = "file")
array :: proc(items: ..kv3.Value, allocator := context.allocator) -> kv3.Value {
	out := make([]kv3.Value, len(items), allocator)
	copy(out, items)
	return kv3.Array(out)
}

// A number as the library's text gives it: .NET's "R" digits, an integer
// when they have no point or exponent.
@(private = "file")
number_value :: proc(v: f64) -> kv3.Value {
	buffer: [64]byte
	text := kv3.double_text(buffer[:], v)
	if strings.has_suffix(text, ".0") && !strings.contains_any(text, "Ee") {
		n, _ := strconv.parse_i64(text[:len(text) - 2])
		return n
	}
	return v
}

// ModelDocExporter.Write: the ModelDoc for the DMX at mesh_path (relative to
// Assets), then the reference's rig settings (ReferenceModelDoc.Apply).
@(private = "file")
rig_model_doc :: proc(mesh_path: string, rig: ^Rig_Generated, part_names: []string, hidden: []bool, remaps: []vmdl.Material_Remap, frames: []vmdl.Morph_Frame, variants: model.Source_Variants, materials: []vmdl.Material_Remap, allocator := context.allocator) -> (text: string, error: string) {
	path, _ := strings.replace_all(mesh_path, "\\", "/", allocator)
	scale: f64 = 1
	if rig.profile.reference != nil {
		scale = 1 / f64(rig.profile.reference.model_scale)
	}
	imports := make([]kv3.Value, len(part_names), allocator)
	for name, i in part_names {
		imports[i] = object(member("_class", "RenderMeshFile"), member("name", name), member("filename", path), member("import_scale", number_value(scale)), member("import_filter", object(member("exclude_by_default", true), member("exception_list", array(name)))))
	}
	markup := make([]kv3.Value, len(rig.bones), allocator)
	for b, i in rig.bones {
		markup[i] = object(member("_class", "BoneMarkup"), member("target_bone", rig_vmdl_bone_name(b.name, allocator)), member("do_not_discard", true), member("ignore_Translation", false), member("ignore_rotation", false))
	}
	bindings := make(kv3.Array, len(remaps), context.temp_allocator)
	for r, i in remaps {
		bindings[i] = object(member("from", r.from), member("to", r.to))
	}
	groups := object(member("_class", "DefaultMaterialGroup"), member("use_global_default", false), member("global_default_material", ""), member("remaps", bindings))
	// ModelDoc skins remap the default VMAT destinations, not DMX slots.
	material_groups := make(kv3.Array, max(1, len(variants.skins)), allocator)
	material_groups[0] = groups
	for skin, i in variants.skins {
		if i == 0 {continue}
		swaps := make([dynamic]kv3.Value, context.temp_allocator)
		for id, slot in skin {
			base := variants.skins[0][slot]
			if base == id {continue}
			if base >= len(materials) || id >= len(materials) {return "", "A skin refers to a missing material."}
			from, to := materials[base].to, materials[id].to
			if from == "" || to == "" {continue}
			append(&swaps, object(member("from", from), member("to", to)))
		}
		material_groups[i] = object(member("_class", "MaterialGroup"), member("name", fmt.tprintf("skin_%d", i)), member("remaps", kv3.Array(swaps[:])))
	}
	children := array(object(member("_class", "RenderMeshList"), member("children", kv3.Array(imports))), object(member("_class", "BoneMarkupList"), member("bone_cull_type", "None"), member("children", kv3.Array(markup))), object(member("_class", "MaterialGroupList"), member("children", material_groups)))
	root := object(member("rootNode", object(member("_class", "RootNode"), member("children", children))))
	root, error = reference_model_doc_apply(root, rig)
	if error != "" {
		return "", error
	}
	if len(frames) > 0 {
		rig_add_face_frames(root_node(&root), frames)
	}
	rig_add_body_groups(root_node(&root), part_names, hidden, variants.groups)
	return kv3.serialize(RIG_MODELDOC_HEADER, root, allocator)
}

// Each mesh the character's file hides as a body group of its own, named
// after the mesh, with "off" first: a model draws a group's first choice
// until another is chosen, so the character looks as its file does and the
// part is a switch away in ModelDoc, the editor and code. Meshes no group
// names are always drawn.
@(private = "file")
rig_add_body_groups :: proc(root: ^kv3.Value, part_names: []string, hidden: []bool, source: []model.Source_Body_Group) {
	context.allocator = context.temp_allocator
	groups := make([dynamic]kv3.Value, 0, len(part_names))
	for group in source {
		choices := make(kv3.Array, len(group.choices))
		for mesh, i in group.choices {
			name := "off"
			parts: kv3.Value = kv3.Array{}
			if mesh >= 0 && mesh < len(part_names) {
				name = part_names[mesh]
				parts = array(name)
				hidden[mesh] = false // already controlled by this group
			}
			choices[i] = object(member("_class", "BodyGroupChoice"), member("name", name), member("meshes", parts))
		}
		append(&groups, object(member("_class", "BodyGroup"), member("name", group.name), member("children", choices), member("hidden_in_tools", false)))
	}
	for name, i in part_names {
		if i >= len(hidden) || !hidden[i] {
			continue
		}
		off := object(member("_class", "BodyGroupChoice"), member("name", "off"), member("meshes", kv3.Array{}))
		on := object(member("_class", "BodyGroupChoice"), member("name", "on"), member("meshes", array(name)))
		append(&groups, object(member("_class", "BodyGroup"), member("name", name), member("children", array(off, on)), member("hidden_in_tools", false)))
	}
	if len(groups) == 0 {
		return
	}
	children := children_of(root)
	if children == nil {
		return
	}
	children^ = kv3.appended(children^, object(member("_class", "BodyGroupList"), member("children", kv3.Array(groups[:]))))
}

// Merge after applying the reference: it can replace the entire animation
// list. Keep its clips, but the character owns its facial poses.
@(private = "file")
rig_add_face_frames :: proc(root: ^kv3.Value, frames: []vmdl.Morph_Frame) {
	context.allocator = context.temp_allocator
	children := children_of(root)
	animations := -1
	game_data := -1
	for item, i in children^ {
		switch class_of(item) {
		case "AnimationList":
			animations = i
		case "GameDataList":
			game_data = i
		}
	}
	if animations < 0 {
		animations = len(children^)
		children^ = kv3.appended(children^, object(member("_class", "AnimationList"), member("children", kv3.Array{})))
	}
	list := &children[animations]
	old := kv3.get_array(list^, "children")
	items := make([dynamic]kv3.Value, 0, len(old) + len(frames))
	append(&items, ..old)
	for f in frames {
		weights := make(kv3.Array, len(f.weights))
		for w, i in f.weights {
			weights[i] = object(member("morph", w.morph), member("weight", f64(w.weight)))
		}
		pose := object(member("_class", "MorphFrame"), member("name", f.name), member("morph_weights", weights))
		found := false
		for &item in items {
			if strings.equal_fold(kv3.get_string(item, "name"), f.name) {
				if class_of(item) == "MorphFrame" {
					item = pose
				}
				found = true
				break
			}
		}
		if !found {
			append(&items, pose)
		}
	}
	set_member(list, "children", kv3.Array(items[:]))
	// ModelDoc needs another game key to emit morph_frames for lipsync.
	if game_data < 0 || len(kv3.get_array(children[game_data], "children")) == 0 {
		data := object(member("_class", "GenericGameData"), member("game_class", "nav_data"), member("game_keys", object(member("nav_attribute_avoid", false))))
		if game_data < 0 {
			children^ = kv3.appended(children^, object(member("_class", "GameDataList"), member("children", array(data))))
		} else {
			set_member(&children[game_data], "children", array(data))
		}
	}
}

// ---- the reference's settings (ReferenceModelDoc) ------------------------------------------

@(private = "file")
CATEGORIES := [?]string{"AnimConstraintList", "AttachmentList", "BoneMarkupList", "IKData", "PoseParamList", "WeightListList", "GameDataList", "AnimationList", "ModelModifierList"}

@(private = "file")
class_of :: proc(v: kv3.Value) -> string {
	return kv3.get_string(v, "_class")
}

// The document's rootNode, by reference.
@(private = "file")
root_node :: proc(doc: ^kv3.Value) -> ^kv3.Value {
	o, ok := &doc.(kv3.Object)
	if !ok {
		return nil
	}
	ref := kv3.member_ref(o^, "rootNode")
	if ref == nil {
		return nil
	}
	if _, is_object := ref.(kv3.Object); !is_object {
		return nil
	}
	return ref
}

// A node's children array, by reference; nil when it has none (the library
// then hands back a detached empty array).
@(private = "file")
children_of :: proc(node: ^kv3.Value) -> ^kv3.Array {
	o, ok := &node.(kv3.Object)
	if !ok {
		return nil
	}
	ref := kv3.member_ref(o^, "children")
	if ref == nil {
		return nil
	}
	a, is_array := &ref.(kv3.Array)
	return is_array ? a : nil
}

// ReferenceModelDoc.Nodes: the node and every object below it, depth first.
@(private = "file")
nodes_of :: proc(node: ^kv3.Value, out: ^[dynamic]^kv3.Value) {
	append(out, node)
	if children := children_of(node); children != nil {
		for &child in children^ {
			if _, ok := child.(kv3.Object); ok {
				nodes_of(&child, out)
			}
		}
	}
}

@(private = "file")
set_member :: proc(node: ^kv3.Value, key: string, value: kv3.Value) {
	o, ok := &node.(kv3.Object)
	if ok {
		kv3.object_set(o, key, value)
	}
}

// ReferenceModelDoc.Read: the reference's rig categories only (constraints,
// attachments, bone markup, IK, pose parameters, weight lists, game data,
// animations, modifiers), with prefabs expanded into folders that keep their
// disabled state. load_prefab reads a prefab by its target_file.
rig_reference_model_doc_read :: proc(source: string, load_prefab: proc(data: rawptr, path: string) -> (text: string, ok: bool), data: rawptr, allocator := context.allocator) -> (settings: string, error: string) {
	context.allocator = allocator
	doc, parse_error := kv3.parse(source)
	if parse_error != "" {
		return "", parse_error
	}
	root := root_node(&doc)
	if root == nil {
		return "", "Missing ModelDoc root."
	}
	if list := children_of(root); list != nil {
		kept := make([dynamic]kv3.Value, 0, len(list^))
		for item in list^ {
			if _, ok := item.(kv3.Object); !ok {
				continue
			}
			class := class_of(item)
			for c in CATEGORIES {
				if class == c {
					append(&kept, item)
					break
				}
			}
		}
		list^ = kept[:]
	}
	Expander :: struct {
		load:  proc(data: rawptr, path: string) -> (text: string, ok: bool),
		data:  rawptr,
		stack: [dynamic]string,
		error: string,
	}
	expand :: proc(e: ^Expander, node: ^kv3.Value) {
		items := children_of(node)
		if items == nil {
			return
		}
		for i in 0 ..< len(items^) {
			child := &items[i]
			if _, ok := child.(kv3.Object); !ok {
				continue
			}
			if class_of(child^) != "Prefab" {
				expand(e, child)
				continue
			}
			path := kv3.get_string(child^, "target_file")
			if path == "" {
				e.error = "Missing prefab path."
				return
			}
			for open in e.stack {
				if strings.equal_fold(open, path) {
					e.error = strings.concatenate({"Cyclic rig prefab: ", path})
					return
				}
			}
			text, read := e.load(e.data, path)
			if !read {
				e.error = strings.concatenate({"Cannot read rig prefab: ", path})
				return
			}
			prefab, parse_error := kv3.parse(text)
			if parse_error != "" {
				e.error = parse_error
				return
			}
			imported := root_node(&prefab)
			if imported == nil {
				e.error = "Missing ModelDoc root."
				return
			}
			append(&e.stack, path)
			expand(e, imported)
			pop(&e.stack)
			if e.error != "" {
				return
			}
			// The category of the same class as this node, if the prefab has one.
			category: ^kv3.Value
			matches := 0
			if list := children_of(imported); list != nil {
				for &c in list^ {
					if _, ok := c.(kv3.Object); ok && class_of(c) == class_of(node^) {
						category = &c
						matches += 1
					}
				}
			}
			if matches > 1 {
				e.error = "A rig prefab repeats a category."
				return
			}
			if category != nil {
				for m in category.(kv3.Object) {
					if m.key == "_class" || m.key == "children" {
						continue
					}
					if kv3.get(node^, m.key) == nil {
						set_member(node, m.key, m.value)
						// The node may have moved its members; refetch items.
						items = children_of(node)
					}
				}
			}
			// A folder keeps a disabled prefab's state without flattening it.
			source_children: kv3.Array
			if category != nil {
				if c := children_of(category); c != nil {
					source_children = c^
				}
			} else if c := children_of(imported); c != nil {
				source_children = c^
			}
			folder := object(member("_class", "Folder"), member("children", kv3.Array(source_children)))
			if disabled := kv3.get(items[i], "disabled"); disabled != nil {
				set_member(&folder, "disabled", disabled)
			}
			items[i] = folder
		}
	}
	e := Expander{load = load_prefab, data = data}
	expand(&e, root)
	if e.error != "" {
		return "", e.error
	}
	return kv3.serialize(kv3.header_of(source), doc)
}

// ReferenceModelDoc.Scale: the reference's single uniform scale modifier.
rig_reference_model_doc_scale :: proc(settings: string) -> (scale: f32, error: string) {
	doc, parse_error := kv3.parse(settings, context.temp_allocator)
	if parse_error != "" {
		return 0, parse_error
	}
	root := root_node(&doc)
	if root == nil {
		return 0, "Missing ModelDoc root."
	}
	all := make([dynamic]^kv3.Value, context.temp_allocator)
	nodes_of(root, &all)
	modifiers := make([dynamic]^kv3.Value, context.temp_allocator)
	for n in all {
		if strings.has_prefix(class_of(n^), "ModelModifier_") {
			append(&modifiers, n)
		}
	}
	if len(modifiers) != 1 || class_of(modifiers[0]^) != "ModelModifier_ScaleAndMirror" {
		return 0, "Reference needs a single uniform scale modifier."
	}
	m := modifiers[0]^
	for key in ([5]string{"mirror_x", "mirror_y", "mirror_z", "flip_bone_forward", "swap_left_and_right_bones"}) {
		if b, ok := kv3.get(m, key).(bool); ok && b {
			return 0, "Mirrored reference modifiers are unsupported."
		}
	}
	n, ok := kv3.value_number(kv3.get(m, "scale"))
	if !ok {
		return 0, "Missing reference scale."
	}
	return f32(n), ""
}

// ReferenceArmature.MatchesBind: the rig is the reference's own skeleton.
rig_reference_matches_bind :: proc(reference: ^Rig_Reference_Armature, rig: ^Rig_Generated) -> bool {
	if len(rig.bones) != len(reference.bones) {
		return false
	}
	for a, i in reference.bones {
		b := rig.bones[i]
		if a.name != b.name || a.parent != b.parent || rig_distance(a.position, b.position) > .01 || abs(rig_q_dot(a.rotation, b.rotation)) < .999999 {
			return false
		}
	}
	return true
}

// ReferenceArmature.Compatibility.
rig_reference_compatibility :: proc(reference: ^Rig_Reference_Armature, rig: ^Rig_Generated) -> string {
	if rig != nil && rig_reference_matches_bind(reference, rig) {
		return "Complete reference skeleton; stock bind transforms match. Review stock animations on your mesh."
	}
	return "Complete Citizen-style skeleton. Fitted proportions and bind transforms require animation retargeting."
}

// ReferenceModelDoc.Apply: the reference's rig categories replace the
// generated ones; stock clips stay only on the stock bind; the generated
// bone markup is added to the reference's; CopyPinky is disabled on a fitted
// rig so retargeted pinkies have one driver.
@(private = "file")
reference_model_doc_apply :: proc(generated: kv3.Value, rig: ^Rig_Generated) -> (result: kv3.Value, error: string) {
	reference := rig.profile.reference
	if reference == nil {
		return generated, ""
	}
	target := generated
	target_root := root_node(&target)
	source_doc, parse_error := kv3.parse(reference.model_doc)
	if parse_error != "" {
		return nil, parse_error
	}
	source := root_node(&source_doc)
	if source == nil {
		return nil, "Missing ModelDoc root."
	}
	stock := rig_reference_matches_bind(reference, rig)
	if !stock {
		if error = fit_attachments(source, rig); error != "" {
			return nil, error
		}
	}
	if categories := children_of(source); categories != nil {
		for i in 0 ..< len(categories^) {
			category := &categories[i]
			if _, ok := category.(kv3.Object); !ok {
				continue
			}
			kind := class_of(category^)
			// Stock clips move bones as well as turning them: never bind them to
			// a skeleton of other proportions.
			if kind == "AnimationList" && !stock {
				set_member(category, "children", kv3.Array{})
			}
			if kind == "BoneMarkupList" {
				set_member(category, "bone_cull_type", "None")
				marked := make([dynamic]^kv3.Value, context.temp_allocator)
				nodes_of(category, &marked)
				existing := make(map[string]bool, 64, context.temp_allocator)
				for n in marked {
					if class_of(n^) == "BoneMarkup" {
						set_member(n, "do_not_discard", true)
						existing[kv3.get_string(n^, "target_bone")] = true
					}
				}
				generated_markup: ^kv3.Value
				count := 0
				if list := children_of(target_root); list != nil {
					for &n in list^ {
						if class_of(n) == kind {
							generated_markup = &n
							count += 1
						}
					}
				}
				if count != 1 {
					return nil, "The generated model has no single bone markup list."
				}
				if marks := children_of(category); marks != nil {
					if generated_marks := children_of(generated_markup); generated_marks != nil {
						for mark in generated_marks^ {
							if _, is_object := mark.(kv3.Object); is_object && !(kv3.get_string(mark, "target_bone") in existing) {
								marks^ = kv3.appended(marks^, mark)
							}
						}
					}
				}
			}
			if !stock {
				all := make([dynamic]^kv3.Value, context.temp_allocator)
				nodes_of(category, &all)
				for n in all {
					if kv3.get_string(n^, "name") == "CopyPinky" {
						set_member(n, "disabled", true)
					}
				}
			}
			if list := children_of(target_root); list != nil {
				kept := make([dynamic]kv3.Value, 0, len(list^) + 1)
				for item in list^ {
					if _, is_object := item.(kv3.Object); is_object && class_of(item) == kind {
						continue
					}
					append(&kept, item)
				}
				append(&kept, category^)
				list^ = kept[:]
			}
		}
	}
	if stock {
		for key in ([3]string{"anim_graph_name", "default_anim", "base_model_name"}) {
			if value := kv3.get(source^, key); value != nil {
				set_member(target_root, key, value)
			}
		}
	}
	// The reference's settings may name bones its skeleton file lacks (the
	// human references' eye attachments ride bones of the head meshes); s&box
	// warns about each. Not in the library, whose references had them.
	known := make(map[string]bool, len(rig.bones), context.temp_allocator)
	for b in rig.bones {
		known[rig_vmdl_bone_name(b.name, context.temp_allocator)] = true
	}
	prune_unknown_bones(target_root, known)
	set_member(target_root, "note", rig_reference_compatibility(reference, rig))
	return target, ""
}

// Removes, everywhere below node, the nodes whose parent_bone is not a bone
// of the skeleton.
@(private = "file")
prune_unknown_bones :: proc(node: ^kv3.Value, known: map[string]bool) {
	children := children_of(node)
	if children == nil {
		return
	}
	kept := make([dynamic]kv3.Value, 0, len(children^))
	for &child in children^ {
		if _, is_object := child.(kv3.Object); is_object {
			if bone := kv3.get_string(child, "parent_bone"); bone != "" && !(bone in known) {
				continue
			}
			prune_unknown_bones(&child, known)
		}
		append(&kept, child)
	}
	children^ = kept[:]
}

// ReferenceModelDoc.FitAttachments: each attachment offset carried from the
// reference's proportions onto the fitted skeleton.
@(private = "file")
fit_attachments :: proc(root: ^kv3.Value, rig: ^Rig_Generated) -> string {
	reference := rig.profile.reference
	bones := reference.bones
	target := make(map[string][3]f32, len(rig.bones), context.temp_allocator)
	for b in rig.bones {
		target[b.role] = b.position
	}
	warp, warp_error := rig_reference_warp_make(bones, target, context.temp_allocator)
	if warp_error != "" {
		return warp_error
	}
	unit := reference.model_scale * 2.54
	all := make([dynamic]^kv3.Value, context.temp_allocator)
	nodes_of(root, &all)
	for node in all {
		name := kv3.get_string(node^, "parent_bone")
		if name == "" {
			continue
		}
		index := -1
		for b, i in bones {
			if b.name == name {
				index = i
				break
			}
		}
		if index < 0 {
			continue
		}
		o := &node.(kv3.Object)
		ref := kv3.member_ref(o^, "relative_origin")
		if ref == nil {
			continue
		}
		values, is_array := ref.(kv3.Array)
		if !is_array || len(values) != 3 {
			continue
		}
		local: [3]f32
		for v, k in values {
			n, ok := kv3.value_number(v)
			if !ok {
				return "Invalid attachment position."
			}
			local[k] = f32(n)
		}
		if rig_length_sq(local) == 0 {
			continue
		}
		bone := bones[index]
		point := bone.position + rig_rotate(bone.rotation, local * unit)
		offset := rig_reference_warp_map(&warp, point, index) - rig_reference_warp_map(&warp, bone.position, index)
		fitted := rig_rotate(rig_q_inverse(rig.bones[index].rotation), offset) / unit
		ref^ = array(f64(fitted.x), f64(fitted.y), f64(fitted.z))
	}
	return ""
}
