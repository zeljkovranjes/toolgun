package assetcheck

import "base:runtime"
import "core:encoding/endian"
import "core:strings"

import "../../formats/kv3"
import "../../formats/resource"

// Project shaders carry their modules inside a Borealis SLGC archive, not
// a Source 2 resource with RERL dependencies. Format 7 added the source
// envelope so other engine versions can rebuild the compiled payload.
slang_archive :: proc(data: []byte) -> (recognized: bool, problem: string) {
	if len(data) < 4 || string(data[:4]) != "SLGC" {
		return false, ""
	}
	if len(data) < 20 {
		return true, "truncated Slang shader header"
	}
	format, _ := endian.get_u32(data[4:], .Little)
	if format < 6 {
		return true, "obsolete Slang shader archive"
	}
	if format >= 7 {
		envelope, _ := endian.get_u32(data[12:], .Little)
		if envelope < 4 || int(envelope) > len(data)-20 {
			return true, "damaged Slang shader source envelope"
		}
	}
	return true, ""
}

// Reads what a compiled file (.vmat_c, .vtex_c, .vmdl_c...) says of
// itself: the files and CRCs it was made from (its RED2 block), a
// texture's size, format and mips, a model's triangles, levels, collision
// and bounds. ext is its source's extension. skeleton takes a model's bones,
// in the temporary allocator.
read_compiled :: proc(data: []byte, ext: string, facts: ^File_Facts, allocator: runtime.Allocator, skeleton: ^Compiled_Skeleton = nil) {
	context.allocator = context.temp_allocator
	if ext == "shader" {
		if recognized, problem := slang_archive(data); recognized {
			facts.compiled_error = strings.clone(problem, allocator)
			return
		}
	}
	r, error := resource.read(data)
	if error != "" && len(r.blocks) == 0 {
		facts.compiled_error = strings.clone(error, allocator)
		return
	}
	if i := resource.block_index(r, "RED2"); i >= 0 {
		if doc, failed := resource.decode_block(r, i); failed == "" {
			inputs := make([dynamic]Compiled_Input, allocator)
			for list in ([?]string{"m_InputDependencies", "m_AdditionalInputDependencies"}) {
				for &item in kv3.items_of(&doc.root, list) {
					name := kv3.text_of(&item, "m_FileName")
					if name == "" {
						continue
					}
					crc := u32(kv3.integer_of(&item, "m_nFileCRC", 0))
					append(&inputs, Compiled_Input{path = strings.clone(name, allocator), crc = crc})
				}
			}
			facts.inputs = inputs[:]
		}
	} else {
		inputs := make([dynamic]Compiled_Input, allocator)
		for input in resource.redi_inputs(r) {
			append(&inputs, Compiled_Input{path = strings.clone(input.path, allocator), crc = input.crc})
		}
		facts.inputs = inputs[:]
	}
	switch ext {
	case "vtex":
		read_texture_header(r, facts)
	case "vmdl":
		read_model_facts(r, facts, skeleton)
	}
}

// VTEX's DATA header: version, flags, reflectivity (4 floats), width,
// height, depth, format, mip count.
@(private = "file")
read_texture_header :: proc(r: resource.Resource, facts: ^File_Facts) {
	i := resource.block_index(r, "DATA")
	if i < 0 {
		return
	}
	b := resource.block_bytes(r, i)
	if len(b) < 28 || kv3.is_binary(b) {
		return
	}
	le16 :: proc(b: []byte, at: int) -> int {return int(b[at]) | int(b[at + 1]) << 8}
	facts.texture = {
		flags  = u16(le16(b, 2)),
		width  = le16(b, 20),
		height = le16(b, 22),
		format = Texture_Format(b[26]),
		mips   = int(b[27]),
	}
}

// A compiled model's bones, and which of them its meshes hang on.
Compiled_Skeleton :: struct {
	bones: []resource.Bone,
	drawn: []bool,
}

@(private = "file")
read_model_facts :: proc(r: resource.Resource, facts: ^File_Facts, bones: ^Compiled_Skeleton) {
	i := resource.block_index(r, "DATA")
	if i < 0 {
		return
	}
	doc, failed := resource.decode_block(r, i)
	if failed != "" {
		return
	}
	data := &doc.root
	m: Model_Facts
	masks := kv3.items_of(data, "m_refLODGroupMasks")
	all: u64
	for &mask in masks {
		all |= u64(kv3.integer(&mask, 0))
	}
	for bits := all; bits != 0; bits &= bits - 1 {
		m.lods += 1
	}
	m.lods = max(m.lods, len(kv3.items_of(data, "m_lodGroupSwitchDistances")), 1)
	m.collision = len(kv3.items_of(data, "m_refPhysicsData")) > 0 || resource.block_index(r, "PHYS") >= 0
	if skeleton := kv3.member(data, "m_modelSkeleton"); skeleton != nil {
		m.bones = len(kv3.items_of(skeleton, "m_boneName"))
		m.skinned = m.bones > 1
		if bones != nil {
			bones.bones = resource.read_skeleton(skeleton)
			bones.drawn = make([]bool, m.bones)
			for &index in kv3.items_of(data, "m_remappingTable") {
				if bone := int(kv3.integer(&index, -1)); bone >= 0 && bone < m.bones {
					bones.drawn[bone] = true
				}
			}
		}
	}
	m.morphs = resource.block_index(r, "MRPH") >= 0
	ctrl: kv3.Node
	if c := resource.block_index(r, "CTRL"); c >= 0 {
		if ctrl_doc, ctrl_failed := resource.decode_block(r, c); ctrl_failed == "" {
			ctrl = ctrl_doc.root
			if kv3.member(&ctrl, "embedded_physics") != nil {
				m.collision = true
			}
			m.animations = kv3.member(&ctrl, "embedded_animation") != nil
		}
	}
	// The meshes the first level draws: each embedded mesh's data block,
	// its scene objects' draw calls and bounds.
	lo, hi := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
	meshes := kv3.items_of(&ctrl, "embedded_meshes")
	blocks := make([dynamic]int)
	if len(meshes) > 0 {
		for &mesh in meshes {
			index := int(kv3.integer_of(&mesh, "mesh_index", 0))
			if index < len(masks) && kv3.integer(&masks[index], 1) & 1 == 0 {
				continue
			}
			key := kv3.member(&mesh, "data_block") != nil ? "data_block" : "m_nDataBlock"
			append(&blocks, int(kv3.integer_of(&mesh, key, -1)))
		}
	} else {
		for b, k in r.blocks {
			if b.type == "MDAT" {
				append(&blocks, k)
			}
		}
	}
	read_any := false
	for block in blocks {
		mesh_doc, mesh_failed := resource.decode_block(r, block)
		if mesh_failed != "" {
			continue
		}
		for &object in kv3.items_of(&mesh_doc.root, "m_sceneObjects") {
			read_any = true
			for &call in kv3.items_of(&object, "m_drawCalls") {
				m.triangles += int(kv3.integer_of(&call, "m_nIndexCount", 0)) / 3
			}
			a := vector3(kv3.member(&object, "m_vMinBounds"))
			b := vector3(kv3.member(&object, "m_vMaxBounds"))
			lo = {min(lo.x, a.x), min(lo.y, a.y), min(lo.z, a.z)}
			hi = {max(hi.x, b.x), max(hi.y, b.y), max(hi.z, b.z)}
		}
	}
	if !read_any {
		facts.model = {bones = m.bones, morphs = m.morphs, animations = m.animations}
		return
	}
	if lo.x <= hi.x {
		m.size = hi - lo
	}
	m.read = true
	facts.model = m
}

@(private = "file")
vector3 :: proc(n: ^kv3.Node) -> (v: [3]f32) {
	if n == nil {
		return
	}
	for k in 0 ..< min(3, len(n.items)) {
		v[k] = f32(kv3.number(&n.items[k], 0))
	}
	return
}
