package resource

// A compiled model (.vmdl_c): its skeleton, attachments, key values (IK
// chains, game data), flex controllers and embedded animations with their
// sequence data (ValveResourceFormat's Model, Skeleton, Mesh.Attachments,
// Animation and their parts). Its meshes are in mesh.odin.

import "core:strings"

import "../kv3"

Bone :: struct {
	name:     string,
	parent:   int,
	position: [3]f32,
	// x, y, z, w.
	rotation: quaternion128,
	flags:    i64,
}

Influence :: struct {
	bone:     string,
	offset:   [3]f32,
	rotation: quaternion128,
	weight:   f32,
}

Attachment :: struct {
	name:            string,
	ignore_rotation: bool,
	// The last is the main influence.
	influences:      []Influence,
}

Model :: struct {
	resource:     Resource,
	// The DATA block, the CTRL block (embedded meshes, animation, physics),
	// ASEQ (sequence data: bone masks, sequence keys) or null.
	data:         kv3.Node,
	ctrl:         kv3.Node,
	sequences:    kv3.Node,
	name:         string,
	bones:        []Bone,
	// m_modelInfo.m_keyValueText parsed (ikdata, game data...), or null.
	keyvalues:    kv3.Node,
	// The first mesh's attachments, in its order.
	attachments:  []Attachment,
	flex:         []string,
	animations:   []Animation,
	// The body group choices a renderer shows by default (bits of the
	// model's mesh groups: each group's first choice).
	default_groups: u64,
}

// The animation graph a compiled model plays, as its key values name it, and
// whether it is an AnimGraph2 graph; "" for none.
model_graph :: proc(m: ^Model) -> (graph: string, graph2: bool) {
	if g := kv3.text_of(&m.keyvalues, "animation_graph_resource"); g != "" {
		return g, true
	}
	return kv3.text_of(&m.keyvalues, "anim_graph_resource"), false
}

// Reads a compiled model and decodes what Smart Port needs from it.
read_model :: proc(data: []byte, allocator := context.allocator) -> (m: Model, error: string) {
	context.allocator = allocator
	r, failed := read(data)
	if failed != "" {
		return {}, failed
	}
	m.resource = r
	doc, data_error := decode_block(r, block_index(r, "DATA"))
	if data_error != "" {
		return {}, data_error
	}
	m.data = doc.root
	if i := block_index(r, "CTRL"); i >= 0 {
		ctrl, ctrl_error := decode_block(r, i)
		if ctrl_error != "" {
			return {}, ctrl_error
		}
		m.ctrl = ctrl.root
	}
	if i := block_index(r, "ASEQ"); i >= 0 {
		aseq, aseq_error := decode_block(r, i)
		if aseq_error != "" {
			return {}, aseq_error
		}
		m.sequences = aseq.root
	}
	m.name = kv3.text_of(&m.data, "m_name")
	m.default_groups = u64(kv3.integer_of(&m.data, "m_nDefaultMeshGroupMask", -1))
	m.bones = read_skeleton(kv3.member(&m.data, "m_modelSkeleton"))

	if info := kv3.member(&m.data, "m_modelInfo"); info != nil {
		text := kv3.text_of(info, "m_keyValueText")
		// Shorter than this is the empty document VRF skips.
		if strings.has_prefix(text, "<!-- kv3 ") && len(text) >= 140 {
			if kv, kv_error := kv3.parse_document(text); kv_error == "" {
				m.keyvalues = kv.root
			}
		}
	}

	// Attachments: the first embedded mesh's data block, else the first MDAT.
	mesh_block := block_index(r, "MDAT")
	embedded := kv3.items_of(&m.ctrl, "embedded_meshes")
	if len(embedded) > 0 {
		key := kv3.member(&embedded[0], "vbib_block") != nil ? "data_block" : "m_nDataBlock"
		mesh_block = int(kv3.integer_of(&embedded[0], key, i64(mesh_block)))
	}
	if mesh_block >= 0 {
		mesh, mesh_error := decode_block(r, mesh_block)
		if mesh_error != "" {
			return {}, mesh_error
		}
		m.attachments = read_attachments(&mesh.root)
	}

	if i := block_index(r, "MRPH"); i >= 0 {
		morph, morph_error := decode_block(r, i)
		if morph_error != "" {
			return {}, morph_error
		}
		controllers := kv3.items_of(&morph.root, "m_FlexControllers")
		m.flex = make([]string, len(controllers))
		for &c, k in controllers {
			m.flex[k] = kv3.text_of(&c, "m_szName")
		}
	}

	if animation := kv3.member(&m.ctrl, "embedded_animation"); animation != nil {
		group := int(kv3.integer_of(animation, "group_data_block", -1))
		anim := int(kv3.integer_of(animation, "anim_data_block", -1))
		group_doc, group_error := decode_block(r, group)
		if group_error != "" {
			return {}, group_error
		}
		anim_doc, anim_error := decode_block(r, anim)
		if anim_error != "" {
			return {}, anim_error
		}
		m.animations = read_animations(&anim_doc.root, kv3.member(&group_doc.root, "m_decodeKey"), m.bones, m.flex)
	}
	return m, ""
}

// A vector from [x, y, z] (or an object of "0", "1", "2").
vector_of :: proc(n: ^kv3.Node) -> (v: [3]f32) {
	if n == nil {
		return
	}
	if n.kind == .Array {
		for i in 0 ..< min(3, len(n.items)) {
			v[i] = f32(kv3.number(&n.items[i]))
		}
	} else if n.kind == .Object {
		for i in 0 ..< min(3, len(n.members)) {
			v[i] = f32(kv3.number(&n.members[i].value))
		}
	}
	return
}

// A quaternion from [x, y, z, w].
quaternion_of :: proc(n: ^kv3.Node) -> (q: quaternion128) {
	v: [4]f32
	if n != nil && n.kind == .Array {
		for i in 0 ..< min(4, len(n.items)) {
			v[i] = f32(kv3.number(&n.items[i]))
		}
	} else if n != nil && n.kind == .Object {
		for i in 0 ..< min(4, len(n.members)) {
			v[i] = f32(kv3.number(&n.members[i].value))
		}
	}
	q = quaternion(x = v[0], y = v[1], z = v[2], w = v[3])
	return
}

@(private)
read_skeleton :: proc(s: ^kv3.Node) -> []Bone {
	if s == nil {
		return nil
	}
	names := kv3.items_of(s, "m_boneName")
	parents := kv3.items_of(s, "m_nParent")
	flags := kv3.items_of(s, "m_nFlag")
	positions := kv3.items_of(s, "m_bonePosParent")
	rotations := kv3.items_of(s, "m_boneRotParent")
	bones := make([]Bone, len(names))
	for i in 0 ..< len(names) {
		bones[i] = {
			name     = names[i].text,
			parent   = i < len(parents) ? int(kv3.integer(&parents[i], -1)) : -1,
			position = i < len(positions) ? vector_of(&positions[i]) : {},
			rotation = i < len(rotations) ? quaternion_of(&rotations[i]) : 1,
			flags    = i < len(flags) ? kv3.integer(&flags[i]) : 0,
		}
	}
	return bones
}

@(private)
read_attachments :: proc(mesh: ^kv3.Node) -> []Attachment {
	list := kv3.items_of(mesh, "m_attachments")
	out := make([dynamic]Attachment, 0, len(list))
	for &item in list {
		value := kv3.member(&item, "value")
		if value == nil {
			value = &item
		}
		names := kv3.items_of(value, "m_influenceNames")
		rotations := kv3.items_of(value, "m_vInfluenceRotations")
		offsets := kv3.items_of(value, "m_vInfluenceOffsets")
		weights := kv3.items_of(value, "m_influenceWeights")
		count := int(kv3.integer_of(value, "m_nInfluences"))
		count = min(count, len(names), len(rotations), len(offsets), len(weights))
		influences := make([]Influence, count)
		for i in 0 ..< count {
			influences[i] = {
				bone     = names[i].text,
				offset   = vector_of(&offsets[i]),
				rotation = quaternion_of(&rotations[i]),
				weight   = f32(kv3.number(&weights[i])),
			}
		}
		name := kv3.text_of(value, "m_name")
		replaced := false
		for &a in out {
			if a.name == name {
				replaced = true
			}
		}
		if !replaced {
			append(&out, Attachment{name, kv3.bool_of(value, "m_bIgnoreRotation"), influences})
		}
	}
	return out[:]
}

// A bone's index by name, ignoring case; -1 when it has none.
find_bone :: proc(bones: []Bone, name: string) -> int {
	for b, i in bones {
		if strings.equal_fold(b.name, name) {
			return i
		}
	}
	return -1
}
