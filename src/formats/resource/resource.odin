// Compiled s&box resources (`*_c`): the resource container, its external
// references and its blocks, decoded from binary KV3 (ValveResourceFormat's
// Resource, ResourceExtRefList and KeyValuesOrNTRO). Models and their
// animations are in model.odin, ModelDoc recovery in recover.odin.
package resource

import "core:fmt"
import "core:strings"

import "../kv3"

Block :: struct {
	// Four letters: DATA, RERL, CTRL, MDAT, ANIM, ...
	type:   string,
	offset: int,
	size:   int,
}

Resource :: struct {
	data:       []byte,
	version:    int,
	blocks:     []Block,
	// The paths the resource depends on, in its RERL order.
	references: []string,
}

// Reads the container. data must outlive the resource.
read :: proc(data: []byte, allocator := context.allocator) -> (r: Resource, error: string) {
	context.allocator = allocator
	if len(data) < 16 {
		return {}, "not a compiled s&box resource: too short"
	}
	size := int(le32(data, 0))
	header := int(le16(data, 4))
	if size > len(data) || size < 16 || header != 12 {
		return {}, "not a compiled s&box resource (unsupported header)"
	}
	r.data = data[:size]
	r.version = int(le16(data, 6))
	offset := int(le32(data, 8))
	count := int(le32(data, 12))
	if count > 4096 || offset + 8 + count * 12 > size {
		return {}, "the resource's block table is damaged"
	}
	blocks := make([]Block, count)
	at := offset + 8
	for i in 0 ..< count {
		start := at + 4
		relative := int(le32(data, start))
		length := int(le32(data, start + 4))
		if start + relative + length > size {
			return {}, "a resource block lies outside the file"
		}
		blocks[i] = {strings.clone(string(data[at:][:4])), start + relative, length}
		at += 12
	}
	r.blocks = blocks
	if i := block_index(r, "RERL"); i >= 0 {
		r.references = read_references(r, blocks[i])
	}
	if block_index(r, "NTRO") >= 0 {
		// Pre-KV3 introspected data; s&box writes no such resources.
		return r, "the resource uses NTRO introspection, which toolgun does not read"
	}
	return r, ""
}

@(private)
le16 :: proc(b: []byte, at: int) -> u16 {
	return u16(b[at]) | u16(b[at + 1]) << 8
}

@(private)
le32 :: proc(b: []byte, at: int) -> u32 {
	return u32(b[at]) | u32(b[at + 1]) << 8 | u32(b[at + 2]) << 16 | u32(b[at + 3]) << 24
}

@(private)
le64 :: proc(b: []byte, at: int) -> u64 {
	return u64(le32(b, at)) | u64(le32(b, at + 4)) << 32
}

// The first block of a type, or -1.
block_index :: proc(r: Resource, type: string) -> int {
	for b, i in r.blocks {
		if b.type == type {
			return i
		}
	}
	return -1
}

block_bytes :: proc(r: Resource, index: int) -> []byte {
	b := r.blocks[index]
	return r.data[b.offset:][:b.size]
}

@(private)
read_references :: proc(r: Resource, b: Block) -> []string {
	at := b.offset
	if b.size < 8 {
		return nil
	}
	offset := int(le32(r.data, at))
	count := int(le32(r.data, at + 4))
	if count == 0 {
		return nil
	}
	at += offset
	names := make([dynamic]string, 0, count)
	for _ in 0 ..< count {
		if at + 16 > len(r.data) {
			break
		}
		// id (8 bytes), then the name's offset from where it is stored.
		string_at := at + 8 + int(i64(le64(r.data, at + 8)))
		end := string_at
		for end < len(r.data) && r.data[end] != 0 {
			end += 1
		}
		if string_at < len(r.data) {
			append(&names, strings.clone(string(r.data[string_at:end])))
		}
		at += 16
	}
	return names[:]
}

// A file a resource was compiled from, and its CRC then (s&box's: the low 32
// bits of the contents' XXH3-64).
Input :: struct {
	path: string,
	crc:  u32,
}

// The input and additional input dependencies of a binary REDI block (the
// older edit info s&box still writes for materials): each list an offset
// (from where it is stored) and a count, its items a file name's offset,
// a search path's offset, the CRC and flags.
redi_inputs :: proc(r: Resource, allocator := context.allocator) -> []Input {
	i := block_index(r, "REDI")
	if i < 0 || r.blocks[i].size < 16 {
		return nil
	}
	b := r.blocks[i]
	out := make([dynamic]Input, allocator)
	for list in 0 ..< 2 {
		field := b.offset + list * 8
		at := field + int(le32(r.data, field))
		count := int(le32(r.data, field + 4))
		for _ in 0 ..< count {
			if at + 16 > b.offset + b.size {
				break
			}
			string_at := at + int(le32(r.data, at))
			end := string_at
			for end < len(r.data) && r.data[end] != 0 {
				end += 1
			}
			if string_at < end {
				append(&out, Input{path = strings.clone(string(r.data[string_at:end]), allocator), crc = le32(r.data, at + 8)})
			}
			at += 16
		}
	}
	return out[:]
}

// A block's binary KV3, decoded.
decode_block :: proc(r: Resource, index: int, allocator := context.allocator) -> (doc: kv3.Document, error: string) {
	if index < 0 || index >= len(r.blocks) {
		return {}, "the resource has no such block"
	}
	data := block_bytes(r, index)
	if !kv3.is_binary(data) {
		return {}, fmt.aprintf("the resource's %s block is not binary KV3", r.blocks[index].type, allocator = allocator)
	}
	return kv3.read_binary(data, allocator)
}

// The resource's data as KV3 text (ValveResourceFormat's DataBlock.ToString),
// for a compiled graph, skeleton or clip that has no source file.
data_text :: proc(r: Resource, allocator := context.allocator) -> (text: string, error: string) {
	doc, failed := decode_block(r, block_index(r, "DATA"), allocator)
	if failed != "" {
		return "", failed
	}
	return kv3.write_document(doc, .Six_Decimals, allocator), ""
}
