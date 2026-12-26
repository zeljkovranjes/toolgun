package resource

// A compiled model's render meshes (ValveResourceFormat's VBIB, Mesh and
// Model.GetRemapTable): each embedded mesh's vertex and index buffers,
// meshoptimizer-packed, with its draw calls. What a model shipped without
// its source (a Steam install's stock arms and weapons) is drawn from.

import "base:intrinsics"
import "core:fmt"

import "../kv3"
import "../meshopt"

// A run of a mesh's triangles drawn with one material.
Mesh_Part :: struct {
	// The material's resource path (materials/x.vmat).
	material: string,
	// Into Mesh.indices.
	first:    int,
	count:    int,
}

// An embedded mesh at the model's bind pose, in model space and inches.
Mesh :: struct {
	name:      string,
	// The body group choices it is drawn in (bits of the model's mesh groups),
	// and the levels of detail, the closest the first bit.
	groups:    u64,
	levels:    u64,
	positions: [][3]f32,
	// Up to four of the model's bones per vertex and their weights; empty for
	// a mesh that is not skinned.
	joints:    [][4]u16,
	weights:   [][4]f32,
	indices:   []u32,
	parts:     []Mesh_Part,
}

// Whether a mesh is part of the model as it is seen up close.
mesh_shown :: proc(mesh: Mesh, groups: u64) -> bool {
	return mesh.groups & groups != 0 && mesh.levels & 1 != 0
}

// DXGI formats the buffers use.
@(private = "file")
FORMAT_FLOAT4 :: 2
@(private = "file")
FORMAT_FLOAT3 :: 6
@(private = "file")
FORMAT_USHORT4_UNORM :: 11
@(private = "file")
FORMAT_USHORT4 :: 12
@(private = "file")
FORMAT_SHORT4 :: 14
@(private = "file")
FORMAT_UBYTE4_UNORM :: 28
@(private = "file")
FORMAT_UBYTE4 :: 30

@(private = "file")
Attribute :: struct {
	format: int,
	offset: int,
	found:  bool,
}

// A vertex or index buffer, unpacked.
@(private = "file")
Buffer :: struct {
	count:    int,
	size:     int,
	data:     []byte,
	position: Attribute,
	indices:  Attribute,
	weights:  Attribute,
}

// The vertex (list 0) or index (list 1) buffers of a VBIB block: a list is
// an offset from where it is stored and a count; a buffer its element count
// and size, its attributes (offset, count) and its data (offset, size),
// packed by meshoptimizer when that size is not count times size.
@(private = "file")
read_buffers :: proc(block: []byte, list: int) -> (buffers: []Buffer, error: string) {
	DAMAGED :: "a mesh's buffers are damaged"
	if len(block) < 16 {
		return nil, DAMAGED
	}
	first := list * 8 + int(le32(block, list * 8))
	count := int(le32(block, list * 8 + 4))
	if count < 0 || count > 4096 || first < 0 || first + count * 24 > len(block) {
		return nil, DAMAGED
	}
	buffers = make([]Buffer, count)
	for &b, i in buffers {
		at := first + i * 24
		b.count = int(le32(block, at))
		b.size = int(le32(block, at + 4))
		attributes := at + 8 + int(le32(block, at + 8))
		attribute_count := int(le32(block, at + 12))
		packed_at := at + 16 + int(le32(block, at + 16))
		packed_size := int(le32(block, at + 20))
		if b.size <= 0 || b.size > 256 {
			return nil, "a mesh's buffers are packed in a way toolgun does not read"
		}
		if b.count < 0 || attribute_count < 0 || attributes < 0 || attributes + attribute_count * 56 > len(block) || packed_at < 0 || packed_size < 0 || packed_at + packed_size > len(block) {
			return nil, DAMAGED
		}
		for a in 0 ..< attribute_count {
			p := attributes + a * 56
			name := block[p:][:32]
			length := 0
			for length < len(name) && name[length] != 0 {
				length += 1
			}
			if le32(block, p + 32) != 0 {
				continue
			}
			attribute := Attribute{int(le32(block, p + 36)), int(le32(block, p + 40)), true}
			// Newer compilers write the names in lower case.
			semantic := string(name[:length])
			switch {
			case equal_fold(semantic, "POSITION"):
				b.position = attribute
			case equal_fold(semantic, "BLENDINDICES"):
				b.indices = attribute
			case equal_fold(semantic, "BLENDWEIGHT"), equal_fold(semantic, "BLENDWEIGHTS"):
				b.weights = attribute
			}
		}
		packed := block[packed_at:][:packed_size]
		if packed_size == b.count * b.size {
			b.data = packed
			continue
		}
		b.data = make([]byte, b.count * b.size)
		ok: bool
		if list == 0 {
			ok = meshopt.decode_vertex_buffer(b.data, b.count, b.size, packed)
		} else {
			ok = meshopt.decode_index_buffer(b.data, b.count, b.size, packed) || meshopt.decode_index_sequence(b.data, b.count, b.size, packed)
		}
		if !ok {
			return nil, "a mesh's buffers are packed in a way toolgun does not read"
		}
	}
	return buffers, ""
}

@(private = "file")
load :: #force_inline proc(data: []byte, at: int, $T: typeid) -> T {
	return intrinsics.unaligned_load((^T)(&data[at]))
}

// The model's bone for each bone index a mesh's vertices use: they index the
// mesh's own skeleton, whose bones the model's remapping table gives, per
// mesh, as the model's (what follows them in a mesh's run of the table is
// not for vertices). Without the table the bones are matched by name.
@(private = "file")
bone_palette :: proc(m: Model, mesh: ^kv3.Node, mesh_index: int) -> []u16 {
	data := m.data
	table := kv3.items_of(&data, "m_remappingTable")
	starts := kv3.items_of(&data, "m_remappingTableStarts")
	own := kv3.items_of(kv3.member(mesh, "m_skeleton"), "m_bones")
	palette := make([]u16, len(own))
	last := i64(max(len(m.bones) - 1, 0))
	if mesh_index >= 0 && mesh_index < len(starts) {
		first := int(kv3.integer(&starts[mesh_index]))
		if first >= 0 && first + len(own) <= len(table) {
			for &p, i in palette {
				p = u16(clamp(kv3.integer(&table[first + i]), 0, last))
			}
			return palette
		}
	}
	for &bone, i in own {
		palette[i] = u16(max(find_bone(m.bones, kv3.text_of(&bone, "m_boneName")), 0))
	}
	return palette
}

// Every embedded mesh of a compiled model, in the model's order. A mesh
// whose buffers toolgun cannot read is an error: half a model is not shown.
read_meshes :: proc(m: Model, allocator := context.allocator) -> (meshes: []Mesh, error: string) {
	context.allocator = allocator
	r := m.resource
	ctrl := m.ctrl
	data := m.data
	embedded := kv3.items_of(&ctrl, "embedded_meshes")
	masks := kv3.items_of(&data, "m_refMeshGroupMasks")
	levels := kv3.items_of(&data, "m_refLODGroupMasks")
	out := make([dynamic]Mesh, 0, len(embedded))
	for &e, order in embedded {
		named := kv3.member(&e, "vbib_block") != nil
		data_block := int(kv3.integer_of(&e, named ? "data_block" : "m_nDataBlock", -1))
		buffer_block := int(kv3.integer_of(&e, named ? "vbib_block" : "m_nVBIBBlock", -1))
		mesh_index := int(kv3.integer_of(&e, named ? "mesh_index" : "m_nMeshIndex", i64(order)))
		if buffer_block < 0 || buffer_block >= len(r.blocks) {
			return nil, "a mesh's buffers are missing"
		}
		doc, doc_error := decode_block(r, data_block)
		if doc_error != "" {
			return nil, doc_error
		}
		block := block_bytes(r, buffer_block)
		vertex_buffers, vertex_error := read_buffers(block, 0)
		if vertex_error != "" {
			return nil, vertex_error
		}
		index_buffers, index_error := read_buffers(block, 1)
		if index_error != "" {
			return nil, index_error
		}
		mesh := Mesh{name = kv3.text_of(&e, named ? "name" : "m_Name"), groups = max(u64), levels = max(u64)}
		if mesh_index >= 0 && mesh_index < len(masks) {
			mesh.groups = u64(kv3.integer(&masks[mesh_index]))
		}
		if mesh_index >= 0 && mesh_index < len(levels) {
			mesh.levels = u64(kv3.integer(&levels[mesh_index]))
		}
		// Every vertex buffer one after another; a draw call's indices are
		// from its buffer's first vertex.
		bases := make([]int, len(vertex_buffers), context.temp_allocator)
		total := 0
		skinned := false
		for b, i in vertex_buffers {
			if !b.position.found || b.position.format != FORMAT_FLOAT3 || b.position.offset + 12 > b.size {
				return nil, fmt.aprintf("the mesh %s keeps its vertices in a format toolgun does not read", mesh.name)
			}
			bases[i] = total
			total += b.count
			skinned ||= b.indices.found
		}
		mesh.positions = make([][3]f32, total)
		if skinned {
			mesh.joints = make([][4]u16, total)
			mesh.weights = make([][4]f32, total)
		}
		palette := skinned ? bone_palette(m, &doc.root, mesh_index) : nil
		for b, i in vertex_buffers {
			for v in 0 ..< b.count {
				at := v * b.size
				mesh.positions[bases[i] + v] = load(b.data, at + b.position.offset, [3]f32)
				if !skinned || !b.indices.found {
					if skinned {
						mesh.weights[bases[i] + v] = {1, 0, 0, 0}
					}
					continue
				}
				bones: [4]int
				switch b.indices.format {
				case FORMAT_USHORT4, FORMAT_SHORT4:
					if b.indices.offset + 8 <= b.size {
						for k in 0 ..< 4 {
							bones[k] = int(load(b.data, at + b.indices.offset + k * 2, u16))
						}
					}
				case:
					if b.indices.offset + 4 <= b.size {
						for k in 0 ..< 4 {
							bones[k] = int(b.data[at + b.indices.offset + k])
						}
					}
				}
				// Without weights a vertex is carried by its first bone alone.
				weights := [4]f32{1, 0, 0, 0}
				if b.weights.found {
					switch b.weights.format {
					case FORMAT_UBYTE4_UNORM, FORMAT_UBYTE4:
						if b.weights.offset + 4 <= b.size {
							for k in 0 ..< 4 {
								weights[k] = f32(b.data[at + b.weights.offset + k]) / 255
							}
						}
					case FORMAT_USHORT4_UNORM, FORMAT_USHORT4:
						if b.weights.offset + 8 <= b.size {
							for k in 0 ..< 4 {
								weights[k] = f32(load(b.data, at + b.weights.offset + k * 2, u16)) / 65535
							}
						}
					case FORMAT_FLOAT4:
						if b.weights.offset + 16 <= b.size {
							weights = load(b.data, at + b.weights.offset, [4]f32)
						}
					}
				}
				sum: f32
				for k in 0 ..< 4 {
					if bones[k] >= len(palette) {
						weights[k] = 0
					}
					sum += weights[k]
				}
				if sum <= 0 && bones[0] < len(palette) {
					weights, sum = {1, 0, 0, 0}, 1
				}
				joints: [4]u16
				for k in 0 ..< 4 {
					if weights[k] > 0 {
						joints[k] = palette[bones[k]]
						weights[k] /= sum
					}
				}
				mesh.joints[bases[i] + v] = joints
				mesh.weights[bases[i] + v] = weights
			}
		}
		indices := make([dynamic]u32)
		parts := make([dynamic]Mesh_Part)
		for &object in kv3.items_of(&doc.root, "m_sceneObjects") {
			for &call in kv3.items_of(&object, "m_drawCalls") {
				primitive := kv3.member(&call, "m_nPrimitiveType")
				if primitive != nil && primitive.kind == .String && primitive.text != "RENDER_PRIM_TRIANGLES" {
					continue
				}
				bound := kv3.items_of(&call, "m_vertexBuffers")
				index_binding := kv3.member(&call, "m_indexBuffer")
				if len(bound) == 0 || index_binding == nil {
					continue
				}
				vertex_buffer := int(kv3.integer_of(&bound[0], "m_hBuffer", -1))
				index_buffer := int(kv3.integer_of(index_binding, "m_hBuffer", -1))
				if vertex_buffer < 0 || vertex_buffer >= len(vertex_buffers) || index_buffer < 0 || index_buffer >= len(index_buffers) {
					continue
				}
				vb, ib := vertex_buffers[vertex_buffer], index_buffers[index_buffer]
				if ib.size != 2 && ib.size != 4 {
					continue
				}
				base := int(kv3.integer_of(&call, "m_nBaseVertex")) + int(kv3.integer_of(&bound[0], "m_nBindOffsetBytes")) / vb.size
				start := int(kv3.integer_of(&call, "m_nStartIndex")) + int(kv3.integer_of(index_binding, "m_nBindOffsetBytes")) / ib.size
				count := int(kv3.integer_of(&call, "m_nIndexCount"))
				count -= count % 3
				if base < 0 || start < 0 || count <= 0 || start + count > ib.count {
					continue
				}
				part := Mesh_Part{kv3.text_of(&call, "m_material"), len(indices), 0}
				for t := 0; t < count; t += 3 {
					triangle: [3]int
					for k in 0 ..< 3 {
						at := (start + t + k) * ib.size
						triangle[k] = base + (ib.size == 2 ? int(load(ib.data, at, u16)) : int(load(ib.data, at, u32)))
					}
					if max(triangle[0], triangle[1], triangle[2]) >= vb.count {
						continue
					}
					for k in 0 ..< 3 {
						append(&indices, u32(bases[vertex_buffer] + triangle[k]))
					}
				}
				part.count = len(indices) - part.first
				if part.count > 0 {
					append(&parts, part)
				}
			}
		}
		mesh.indices = indices[:]
		mesh.parts = parts[:]
		append(&out, mesh)
	}
	return out[:], ""
}
