package fbx

import "core:mem"

// Binary FBX writing, version 7400 (u32 record headers, which every reader
// takes), ported from humanoid-rigger's FbxBinaryWriter: the top-level nodes,
// a null record, then the footer as Blender writes it (a fixed watermark,
// zero padding to 16 bytes, the version, 120 zero bytes and the closing
// magic; the FBX SDK hashes the content there, but s&box, Blender and assimp
// ignore it). Arrays are written uncompressed. A tree parse gives back reads
// back as the same tree.

WRITE_VERSION :: 7400

@(private = "file")
HEADER_MAGIC :: "Kaydara FBX Binary  \x00\x1a\x00"

@(private = "file")
FOOTER_WATERMARK := [16]byte{0xfa, 0xbc, 0xab, 0x09, 0xd0, 0xc8, 0xd4, 0x66, 0xb1, 0x76, 0xfb, 0x83, 0x1c, 0xf7, 0x26, 0x7e}

@(private = "file")
FOOTER_MAGIC := [16]byte{0xf8, 0x5a, 0x8c, 0x6a, 0xde, 0xf5, 0xd9, 0x7e, 0xec, 0xe9, 0x0c, 0x6e, 0x0c, 0xc0, 0x00, 0x00}

// Writes root's children as the file's top-level nodes. Fails on a node name
// longer than 255 bytes or a file past 4 GiB.
write :: proc(root: Node, allocator := context.allocator) -> (data: []byte, error: string) {
	out := make([dynamic]byte, 0, 1 << 16, allocator)
	append(&out, HEADER_MAGIC)
	put_u32(&out, WRITE_VERSION)
	for child in root.children {
		if error = write_node(&out, child); error != "" {
			delete(out)
			return nil, error
		}
	}
	append_zeros(&out, 13)
	append(&out, ..FOOTER_WATERMARK[:])
	append_zeros(&out, 16 - len(out) % 16)
	put_u32(&out, WRITE_VERSION)
	append_zeros(&out, 120)
	append(&out, ..FOOTER_MAGIC[:])
	return out[:], ""
}

@(private = "file")
write_node :: proc(out: ^[dynamic]byte, node: Node) -> string {
	if len(node.name) > 255 {
		return "FBX: a node name is too long"
	}
	header := len(out)
	append_zeros(out, 12)
	append(out, u8(len(node.name)))
	append(out, node.name)
	props := len(out)
	for p in node.props {
		append(out, p.kind)
		switch p.kind {
		case 'S', 'R':
			put_u32(out, u32(len(p.data)))
		case 'f', 'd', 'l', 'i', 'b':
			put_u32(out, u32(p.count))
			put_u32(out, 0)
			put_u32(out, u32(len(p.data)))
		}
		append(out, ..p.data)
	}
	props_length := len(out) - props
	if len(node.children) > 0 {
		for child in node.children {
			if error := write_node(out, child); error != "" {
				return error
			}
		}
		append_zeros(out, 13)
	}
	end := len(out)
	if end > int(max(u32)) {
		return "FBX: the file is larger than 4 GiB"
	}
	patch_u32(out[:], header, u32(end))
	patch_u32(out[:], header + 4, u32(len(node.props)))
	patch_u32(out[:], header + 8, u32(props_length))
	return ""
}

@(private = "file")
append_zeros :: proc(out: ^[dynamic]byte, count: int) {
	at := len(out)
	resize(out, at + count)
	mem.zero_slice(out[at:])
}

@(private = "file")
put_u32 :: proc(out: ^[dynamic]byte, v: u32) {
	b := transmute([4]byte)u32le(v)
	append(out, ..b[:])
}

@(private = "file")
patch_u32 :: proc(out: []byte, at: int, v: u32) {
	b := transmute([4]byte)u32le(v)
	copy(out[at:], b[:])
}

// ---- properties to write -----------------------------------------------------------
// Each copies its value into bytes from the allocator.

make_i16 :: proc(v: i16, allocator := context.allocator) -> Prop {
	return scalar_prop('Y', v, allocator)
}

make_bool :: proc(v: bool, allocator := context.allocator) -> Prop {
	return scalar_prop('C', u8(v ? 1 : 0), allocator)
}

make_i32 :: proc(v: i32, allocator := context.allocator) -> Prop {
	return scalar_prop('I', v, allocator)
}

make_f32 :: proc(v: f32, allocator := context.allocator) -> Prop {
	return scalar_prop('F', v, allocator)
}

make_f64 :: proc(v: f64, allocator := context.allocator) -> Prop {
	return scalar_prop('D', v, allocator)
}

make_i64 :: proc(v: i64, allocator := context.allocator) -> Prop {
	return scalar_prop('L', v, allocator)
}

make_string :: proc(v: string, allocator := context.allocator) -> Prop {
	data := make([]byte, len(v), allocator)
	copy(data, v)
	return {kind = 'S', count = 1, data = data}
}

make_raw :: proc(v: []byte, allocator := context.allocator) -> Prop {
	data := make([]byte, len(v), allocator)
	copy(data, v)
	return {kind = 'R', count = 1, data = data}
}

make_f64s :: proc(v: []f64, allocator := context.allocator) -> Prop {
	return array_prop('d', v, allocator)
}

make_f32s :: proc(v: []f32, allocator := context.allocator) -> Prop {
	return array_prop('f', v, allocator)
}

make_i32s :: proc(v: []i32, allocator := context.allocator) -> Prop {
	return array_prop('i', v, allocator)
}

make_i64s :: proc(v: []i64, allocator := context.allocator) -> Prop {
	return array_prop('l', v, allocator)
}

// Little-endian targets only, as every platform toolgun builds for.
@(private = "file")
scalar_prop :: proc(kind: u8, v: $T, allocator: mem.Allocator) -> Prop {
	value := v
	data := make([]byte, size_of(T), allocator)
	copy(data, mem.ptr_to_bytes(&value))
	return {kind = kind, count = 1, data = data}
}

@(private = "file")
array_prop :: proc(kind: u8, v: []$T, allocator: mem.Allocator) -> Prop {
	data := make([]byte, len(v) * size_of(T), allocator)
	copy(data, mem.slice_to_bytes(v))
	return {kind = kind, count = len(v), data = data}
}
