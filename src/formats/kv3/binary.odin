package kv3

// Binary KV3, the data of compiled resources (ValveResourceFormat's BinaryKV3):
// versions 1 to 5 ("KV3\x01".."KV3\x05", LZ4 or zstd compressed or not) and
// the legacy "VKV3" (uncompressed, LZ4 or block compressed).

import "core:fmt"
import "core:strings"

import "../lz4"
import "../zstd"

@(private)
MAGIC_LEGACY :: 0x03564B56

// Whether data starts as a binary KV3 block does.
is_binary :: proc(data: []byte) -> bool {
	if len(data) < 4 {
		return false
	}
	magic := u32(data[0]) | u32(data[1]) << 8 | u32(data[2]) << 16 | u32(data[3]) << 24
	return magic == MAGIC_LEGACY || (magic & 0xFFFFFF00 == 0x4B563300 && magic & 0xFF >= 1 && magic & 0xFF <= 5)
}

@(private)
Cursor :: struct {
	data: []byte,
	at:   int,
	bad:  bool,
}

@(private)
take :: proc(c: ^Cursor, n: int) -> []byte {
	if n < 0 || c.at + n > len(c.data) {
		c.bad = true
		return nil
	}
	b := c.data[c.at:][:n]
	c.at += n
	return b
}

@(private)
u8_at :: proc(c: ^Cursor) -> u8 {
	b := take(c, 1)
	return b == nil ? 0 : b[0]
}

@(private)
u16_at :: proc(c: ^Cursor) -> u16 {
	b := take(c, 2)
	return b == nil ? 0 : u16(b[0]) | u16(b[1]) << 8
}

@(private)
u32_at :: proc(c: ^Cursor) -> u32 {
	b := take(c, 4)
	return b == nil ? 0 : u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24
}

@(private)
u64_at :: proc(c: ^Cursor) -> u64 {
	lo := u64(u32_at(c))
	return lo | u64(u32_at(c)) << 32
}

@(private)
i32_at :: proc(c: ^Cursor) -> int {
	return int(i32(u32_at(c)))
}

// The header a decoded document is written with: text encoding, its format.
header_for :: proc(format: [16]byte, allocator := context.allocator) -> string {
	name := "vrfunknown"
	for id in KV3_IDS {
		if id.guid == format {
			name = id.name
			break
		}
	}
	g := format
	return fmt.aprintf(
		"<!-- kv3 encoding:text:version{{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d}} format:%s:version{{%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x}} -->",
		name, g[3], g[2], g[1], g[0], g[5], g[4], g[7], g[6], g[8], g[9], g[10], g[11], g[12], g[13], g[14], g[15],
		allocator = allocator,
	)
}

@(private)
id_of :: proc(name: string) -> [16]byte {
	for id in KV3_IDS {
		if id.name == name {
			return id.guid
		}
	}
	return {}
}

@(private)
Node_Type :: enum u8 {
	Null                     = 1,
	Boolean                  = 2,
	Int64                    = 3,
	UInt64                   = 4,
	Double                   = 5,
	String                   = 6,
	Binary_Blob              = 7,
	Array                    = 8,
	Object                   = 9,
	Array_Typed              = 10,
	Int32                    = 11,
	UInt32                   = 12,
	Boolean_True             = 13,
	Boolean_False            = 14,
	Int64_Zero               = 15,
	Int64_One                = 16,
	Double_Zero              = 17,
	Double_One               = 18,
	Float                    = 19,
	Int16                    = 20,
	UInt16                   = 21,
	Unknown_22               = 22,
	Int32_As_Byte            = 23,
	Array_Type_Byte_Length   = 24,
	Array_Type_Aux_Buffer    = 25,
}

@(private)
Buffers :: struct {
	b1, b2, b4, b8: Cursor,
}

@(private)
Context :: struct {
	version:        int,
	types:          Cursor,
	object_lengths: Cursor,
	blobs:          Cursor,
	blob_lengths:   Cursor,
	strings:        []string,
	buffer:         ^Buffers,
	aux:            ^Buffers,
	error:          string,
}

@(private)
align :: proc(offset: ^int, alignment: int) {
	offset^ = (offset^ + alignment - 1) & ~(alignment - 1)
}

// Decodes a binary KV3 block. The tree's strings and blobs come from
// allocator; the decompressed buffers from the temp allocator.
read_binary :: proc(data: []byte, allocator := context.allocator) -> (doc: Document, error: string) {
	context.allocator = allocator
	c := Cursor {
		data = data,
	}
	magic := u32_at(&c)
	if magic == MAGIC_LEGACY {
		return read_legacy(&c)
	}
	version := int(magic & 0xFF)
	if magic & 0xFFFFFF00 != 0x4B563300 || version < 1 || version > 5 {
		return {}, fmt.aprintf("KV3: unsupported signature %08x", magic)
	}
	ctx := Context {
		version = version,
	}
	format: [16]byte
	copy(format[:], take(&c, 16))
	method := u32_at(&c)
	dictionary, frame_size: u16
	count1, count4, count8, count_types, count_objects, count_arrays: int
	size_total, compressed_total, count_blocks, size_blobs: int
	if version == 1 {
		count1 = i32_at(&c)
		count4 = i32_at(&c)
		count8 = i32_at(&c)
		size_total = i32_at(&c)
		compressed_total = len(data) - c.at
	} else {
		dictionary = u16_at(&c)
		frame_size = u16_at(&c)
		count1 = i32_at(&c)
		count4 = i32_at(&c)
		count8 = i32_at(&c)
		count_types = i32_at(&c)
		count_objects = int(u16_at(&c))
		count_arrays = int(u16_at(&c))
		size_total = i32_at(&c)
		compressed_total = i32_at(&c)
		count_blocks = i32_at(&c)
		size_blobs = i32_at(&c)
	}
	_, _ = count_objects, count_arrays
	count2, size_block_sizes := 0, 0
	if version >= 4 {
		count2 = i32_at(&c)
		size_block_sizes = i32_at(&c)
	}
	size1, compressed1, size2, compressed2 := 0, 0, 0, 0
	count1_2, count2_2, count4_2, count8_2, objects_2 := 0, 0, 0, 0, 0
	if version >= 5 {
		size1 = i32_at(&c)
		compressed1 = i32_at(&c)
		size2 = i32_at(&c)
		compressed2 = i32_at(&c)
		count1_2 = i32_at(&c)
		count2_2 = i32_at(&c)
		count4_2 = i32_at(&c)
		count8_2 = i32_at(&c)
		_ = i32_at(&c)
		objects_2 = i32_at(&c)
		_ = i32_at(&c)
		_ = i32_at(&c)
	} else {
		compressed1 = compressed_total
		size1 = size_total
	}
	if c.bad {
		return {}, "KV3: the header is cut short"
	}
	if dictionary != 0 {
		return {}, "KV3: compression dictionaries are not supported"
	}

	// Buffer 1.
	raw1_size := version < 5 && method == 2 ? size1 + size_blobs : size1
	raw1 := make([]byte, raw1_size, context.temp_allocator)
	switch method {
	case 0:
		copy(raw1, take(&c, size1))
	case 1:
		if !decompress_lz4(take(&c, compressed1), raw1[:size1]) {
			return {}, "KV3: LZ4 data is damaged"
		}
	case 2:
		if n, ok := zstd.decompress(take(&c, compressed1), raw1); !ok || n != raw1_size {
			return {}, "KV3: zstd data is damaged"
		}
	case:
		return {}, fmt.aprintf("KV3: unknown compression method %d", method)
	}
	if c.bad {
		return {}, "KV3: the data is cut short"
	}
	buffer1 := new(Buffers, context.temp_allocator)
	span1 := raw1[:size1]
	offset := 0
	slice_of :: proc(span: []byte, offset: ^int, n: int) -> Cursor {
		if offset^ + n > len(span) || n < 0 {
			return {bad = true}
		}
		s := Cursor {
			data = span[offset^:][:n],
		}
		offset^ += n
		return s
	}
	if count1 > 0 {
		buffer1.b1 = slice_of(span1, &offset, count1)
	}
	if count2 > 0 {
		align(&offset, 2)
		buffer1.b2 = slice_of(span1, &offset, count2 * 2)
	}
	if count4 > 0 {
		align(&offset, 4)
		buffer1.b4 = slice_of(span1, &offset, count4 * 4)
	}
	if count8 > 0 {
		align(&offset, 8)
		buffer1.b8 = slice_of(span1, &offset, count8 * 8)
	} else if version < 5 {
		align(&offset, 8)
	}
	string_count := i32_at(&buffer1.b4)
	if string_count < 0 || buffer1.b4.bad {
		return {}, "KV3: the string table is damaged"
	}
	ctx.strings = make([]string, string_count)
	with_blob_sizes: Cursor
	has_blob_sizes := false
	if version >= 5 {
		ctx.aux = buffer1
		for i in 0 ..< string_count {
			ctx.strings[i] = read_cstring(&buffer1.b1)
		}
	} else {
		ctx.buffer = buffer1
		strings_start := offset
		rest := Cursor {
			data = span1,
			at   = offset,
		}
		for i in 0 ..< string_count {
			ctx.strings[i] = read_cstring(&rest)
		}
		offset = rest.at
		types_length := version == 1 ? size_total - offset - 4 : count_types - offset + strings_start
		ctx.types = slice_of(span1, &offset, types_length)
		if count_blocks == 0 {
			tail := slice_of(span1, &offset, 4)
			if u32_at(&tail) != 0xFFEEDD00 {
				return {}, "KV3: the trailer is missing"
			}
		} else {
			with_blob_sizes = Cursor {
				data = span1[offset:],
			}
			has_blob_sizes = true
		}
	}

	// Buffer 2.
	if version >= 5 {
		raw2 := make([]byte, size2, context.temp_allocator)
		switch method {
		case 0:
			copy(raw2, take(&c, size2))
		case 1:
			if !decompress_lz4(take(&c, compressed2), raw2) {
				return {}, "KV3: LZ4 data is damaged"
			}
		case 2:
			if n, ok := zstd.decompress(take(&c, compressed2), raw2); !ok || n != size2 {
				return {}, "KV3: zstd data is damaged"
			}
		}
		buffer2 := new(Buffers, context.temp_allocator)
		ctx.buffer = buffer2
		offset2 := 0
		ctx.object_lengths = slice_of(raw2, &offset2, objects_2 * 4)
		if count1_2 > 0 {
			buffer2.b1 = slice_of(raw2, &offset2, count1_2)
		}
		if count2_2 > 0 {
			align(&offset2, 2)
			buffer2.b2 = slice_of(raw2, &offset2, count2_2 * 2)
		}
		if count4_2 > 0 {
			align(&offset2, 4)
			buffer2.b4 = slice_of(raw2, &offset2, count4_2 * 4)
		}
		if count8_2 > 0 {
			align(&offset2, 8)
			buffer2.b8 = slice_of(raw2, &offset2, count8_2 * 8)
		}
		ctx.types = slice_of(raw2, &offset2, count_types)
		if count_blocks == 0 {
			tail := slice_of(raw2, &offset2, 4)
			if u32_at(&tail) != 0xFFEEDD00 {
				return {}, "KV3: the trailer is missing"
			}
		} else {
			with_blob_sizes = Cursor {
				data = raw2[offset2:],
			}
			has_blob_sizes = true
		}
	}

	// Binary blobs.
	if count_blocks > 0 {
		if !has_blob_sizes {
			return {}, "KV3: blob sizes are missing"
		}
		ctx.blob_lengths = Cursor {
			data = take(&with_blob_sizes, count_blocks * 4),
		}
		if u32_at(&with_blob_sizes) != 0xFFEEDD00 {
			return {}, "KV3: the blob table's trailer is missing"
		}
		blobs: []byte
		switch method {
		case 0:
			blobs = take(&c, size_blobs)
		case 1:
			blobs = make([]byte, size_blobs, context.temp_allocator)
			written := 0
			for with_blob_sizes.at < len(with_blob_sizes.data) {
				compressed := int(u16_at(&with_blob_sizes))
				frame := written + int(frame_size) > size_blobs ? size_blobs - written : int(frame_size)
				n, ok := lz4.decode(take(&c, compressed), blobs[:written + frame], written)
				if !ok || n < 1 {
					return {}, "KV3: an LZ4 blob frame is damaged"
				}
				written += n
			}
		case 2:
			if version >= 5 {
				if size_block_sizes != 0 {
					return {}, "KV3: unexpected zstd blob sizes"
				}
				blobs = make([]byte, size_blobs, context.temp_allocator)
				compressed := compressed_total - compressed1 - compressed2
				if n, ok := zstd.decompress(take(&c, compressed), blobs); !ok || n != size_blobs {
					return {}, "KV3: zstd blob data is damaged"
				}
			} else {
				blobs = raw1[size1:][:size_blobs]
			}
		}
		ctx.blobs = Cursor {
			data = blobs,
		}
		if u32_at(&c) != 0xFFEEDD00 {
			return {}, "KV3: the blob trailer is missing"
		}
	}
	if c.bad {
		return {}, "KV3: the data is cut short"
	}

	doc.root = read_node(&ctx, true)
	if ctx.error != "" {
		return {}, ctx.error
	}
	doc.header = header_for(format)
	return doc, ""
}

@(private)
decompress_lz4 :: proc(input, output: []byte) -> bool {
	n, ok := lz4.decode(input, output)
	return ok && n == len(output)
}

@(private)
read_cstring :: proc(c: ^Cursor) -> string {
	rest := c.data[c.at:]
	end := 0
	for end < len(rest) && rest[end] != 0 {
		end += 1
	}
	s := strings.clone(string(rest[:end]))
	c.at += min(end + 1, len(rest))
	return s
}

@(private)
read_type :: proc(ctx: ^Context) -> (type: Node_Type, flag: Flag) {
	b := u8_at(&ctx.types)
	if ctx.version >= 3 {
		if b & 0x80 != 0 {
			b &= 0x3F
			f := u8_at(&ctx.types)
			if f > u8(Flag.Entity_Name) {
				ctx.error = "KV3: unknown flag"
			} else {
				flag = Flag(f)
			}
		}
	} else if b & 0x80 != 0 {
		b &= 0x7F
		flag = legacy_flag(ctx, u8_at(&ctx.types))
	}
	return Node_Type(b), flag
}

@(private)
legacy_flag :: proc(ctx: ^Context, raw: u8) -> Flag {
	f := raw
	if f & 4 != 0 {
		f ~= 4 // multi-line string
	}
	switch f {
	case 0:
		return .None
	case 1:
		return .Resource
	case 2:
		return .Resource_Name
	case 8:
		return .Panorama
	case 16:
		return .Sound_Event
	case 32:
		return .Sub_Class
	}
	ctx.error = "KV3: unknown flag"
	return .None
}

// One value; its name (in an object) is read by the caller.
@(private)
read_node :: proc(ctx: ^Context, in_array: bool) -> Node {
	type, flag := read_type(ctx)
	n := read_value_of(ctx, type)
	n.flag = flag
	return n
}

@(private)
read_value_of :: proc(ctx: ^Context, type: Node_Type) -> Node {
	if ctx.error != "" {
		return {}
	}
	buffer := ctx.buffer
	#partial switch type {
	case .Null:
		return {}
	case .Boolean_True:
		return make_bool(true)
	case .Boolean_False:
		return make_bool(false)
	case .Int64_Zero:
		return make_int(0)
	case .Int64_One:
		return make_int(1)
	case .Double_Zero:
		return make_double(0)
	case .Double_One:
		return make_double(1)
	case .Boolean:
		return make_bool(u8_at(&buffer.b1) == 1)
	case .Int32_As_Byte:
		return make_int(i64(u8_at(&buffer.b1)))
	case .Int16:
		return make_int(i64(i16(u16_at(&buffer.b2))))
	case .UInt16:
		return {kind = .UInt, uint = u64(u16_at(&buffer.b2))}
	case .Int32:
		return make_int(i64(i32(u32_at(&buffer.b4))))
	case .UInt32:
		return {kind = .UInt, uint = u64(u32_at(&buffer.b4))}
	case .Float:
		bits := u32_at(&buffer.b4)
		return make_double(f64(transmute(f32)bits))
	case .Int64:
		return make_int(i64(u64_at(&buffer.b8)))
	case .UInt64:
		return {kind = .UInt, uint = u64_at(&buffer.b8)}
	case .Double:
		bits := u64_at(&buffer.b8)
		return make_double(transmute(f64)bits)
	case .String:
		id := i32_at(&buffer.b4)
		if id == -1 {
			return make_string("")
		}
		if id < 0 || id >= len(ctx.strings) {
			ctx.error = "KV3: a string index is out of range"
			return {}
		}
		return make_string(ctx.strings[id])
	case .Binary_Blob:
		if ctx.version < 2 {
			length := i32_at(&buffer.b4)
			return {kind = .Blob, blob = clone_bytes(take(&buffer.b1, max(length, 0)))}
		}
		length := i32_at(&ctx.blob_lengths)
		return {kind = .Blob, blob = clone_bytes(take(&ctx.blobs, max(length, 0)))}
	case .Array:
		length := i32_at(&buffer.b4)
		a := make_array()
		reserve(&a.items, max(length, 0))
		for _ in 0 ..< length {
			append(&a.items, read_node(ctx, true))
			if ctx.error != "" {
				break
			}
		}
		return a
	case .Array_Typed, .Array_Type_Byte_Length:
		length := type == .Array_Type_Byte_Length ? int(u8_at(&buffer.b1)) : i32_at(&buffer.b4)
		sub, sub_flag := read_type(ctx)
		a := make_array()
		reserve(&a.items, max(length, 0))
		for _ in 0 ..< length {
			v := read_value_of(ctx, sub)
			v.flag = sub_flag
			append(&a.items, v)
			if ctx.error != "" {
				break
			}
		}
		return a
	case .Array_Type_Aux_Buffer:
		length := int(u8_at(&buffer.b1))
		sub, sub_flag := read_type(ctx)
		a := make_array()
		ctx.buffer, ctx.aux = ctx.aux, ctx.buffer
		for _ in 0 ..< length {
			v := read_value_of(ctx, sub)
			v.flag = sub_flag
			append(&a.items, v)
		}
		ctx.buffer, ctx.aux = ctx.aux, ctx.buffer
		return a
	case .Object:
		length := ctx.version >= 5 ? i32_at(&ctx.object_lengths) : i32_at(&buffer.b4)
		o := make_object()
		reserve(&o.members, max(length, 0))
		for _ in 0 ..< length {
			id := i32_at(&ctx.buffer.b4)
			name := ""
			if id >= 0 && id < len(ctx.strings) {
				name = ctx.strings[id]
			} else if id != -1 {
				ctx.error = "KV3: a key index is out of range"
				break
			}
			append(&o.members, Field{name, read_node(ctx, false)})
			if ctx.error != "" {
				break
			}
		}
		return o
	}
	ctx.error = fmt.aprintf("KV3: unknown value type %d", u8(type))
	return {}
}

@(private)
clone_bytes :: proc(b: []byte) -> []byte {
	out := make([]byte, len(b))
	copy(out, b)
	return out
}

// ---- legacy "VKV3" --------------------------------------------------------------

@(private)
read_legacy :: proc(c: ^Cursor) -> (doc: Document, error: string) {
	encoding: [16]byte
	format: [16]byte
	copy(encoding[:], take(c, 16))
	copy(format[:], take(c, 16))
	raw: []byte
	switch encoding {
	case id_of("binary_bc"):
		size := u32_at(c)
		if size > 0x7FFFFFFF {
			raw = take(c, int(size & 0x7FFFFFFF))
		} else {
			raw = make([]byte, size, context.temp_allocator)
			if !block_decompress(c, raw) {
				return {}, "KV3: block-compressed data is damaged"
			}
		}
	case id_of("binary_lz4"):
		size := i32_at(c)
		raw = make([]byte, max(size, 0), context.temp_allocator)
		if !decompress_lz4(c.data[c.at:], raw) {
			return {}, "KV3: LZ4 data is damaged"
		}
	case id_of("binary"):
		raw = c.data[c.at:]
	case:
		return {}, "KV3: unknown legacy encoding"
	}
	if c.bad {
		return {}, "KV3: the data is cut short"
	}
	r := Cursor {
		data = raw,
	}
	count := int(u32_at(&r))
	if count < 0 || count > len(raw) {
		return {}, "KV3: the string table is damaged"
	}
	ctx := Context {
		version = 0,
	}
	ctx.strings = make([]string, count)
	for i in 0 ..< count {
		ctx.strings[i] = read_cstring(&r)
	}
	doc.root = legacy_node(&ctx, &r)
	if ctx.error != "" {
		return {}, ctx.error
	}
	if r.bad || u32_at(&r) != 0xFFFFFFFF {
		return {}, "KV3: the legacy trailer is missing"
	}
	doc.header = header_for(format)
	return doc, ""
}

@(private)
block_decompress :: proc(c: ^Cursor, out: []byte) -> bool {
	position := 0
	mask: u16
	i := 0
	for position < len(out) {
		if i == 0 {
			mask = u16_at(c)
			i = 16
		}
		if mask & 1 != 0 {
			offset_size := int(u16_at(c))
			offset := (offset_size >> 4) + 1
			size := (offset_size & 0xF) + 3
			from := position - offset
			if from < 0 || position + size > len(out) {
				return false
			}
			for _ in 0 ..< size {
				out[position] = out[from]
				position += 1
				if offset != 1 {
					from += 1
				}
			}
		} else {
			out[position] = u8_at(c)
			position += 1
		}
		mask >>= 1
		i -= 1
		if c.bad {
			return false
		}
	}
	return true
}

@(private)
legacy_type :: proc(ctx: ^Context, r: ^Cursor) -> (type: Node_Type, flag: Flag) {
	b := u8_at(r)
	if b & 0x80 != 0 {
		b &= 0x7F
		flag = legacy_flag(ctx, u8_at(r))
	}
	return Node_Type(b), flag
}

@(private)
legacy_node :: proc(ctx: ^Context, r: ^Cursor) -> Node {
	type, flag := legacy_type(ctx, r)
	n := legacy_value(ctx, r, type)
	n.flag = flag
	return n
}

@(private)
legacy_value :: proc(ctx: ^Context, r: ^Cursor, type: Node_Type) -> Node {
	if ctx.error != "" || r.bad {
		ctx.error = ctx.error != "" ? ctx.error : "KV3: the data is cut short"
		return {}
	}
	#partial switch type {
	case .Null:
		return {}
	case .Boolean:
		return make_bool(u8_at(r) != 0)
	case .Boolean_True:
		return make_bool(true)
	case .Boolean_False:
		return make_bool(false)
	case .Int64_Zero:
		return make_int(0)
	case .Int64_One:
		return make_int(1)
	case .Int64:
		return make_int(i64(u64_at(r)))
	case .UInt64:
		return {kind = .UInt, uint = u64_at(r)}
	case .Int32:
		return make_int(i64(i32(u32_at(r))))
	case .UInt32:
		return {kind = .UInt, uint = u64(u32_at(r))}
	case .Double:
		bits := u64_at(r)
		return make_double(transmute(f64)bits)
	case .Double_Zero:
		return make_double(0)
	case .Double_One:
		return make_double(1)
	case .String:
		id := i32_at(r)
		if id == -1 {
			return make_string("")
		}
		if id < 0 || id >= len(ctx.strings) {
			ctx.error = "KV3: a string index is out of range"
			return {}
		}
		return make_string(ctx.strings[id])
	case .Binary_Blob:
		length := i32_at(r)
		return {kind = .Blob, blob = clone_bytes(take(r, max(length, 0)))}
	case .Array:
		length := i32_at(r)
		a := make_array()
		for _ in 0 ..< length {
			append(&a.items, legacy_node(ctx, r))
			if ctx.error != "" {
				break
			}
		}
		return a
	case .Array_Typed:
		length := i32_at(r)
		sub, sub_flag := legacy_type(ctx, r)
		a := make_array()
		for _ in 0 ..< length {
			v := legacy_value(ctx, r, sub)
			v.flag = sub_flag
			append(&a.items, v)
			if ctx.error != "" {
				break
			}
		}
		return a
	case .Object:
		length := i32_at(r)
		o := make_object()
		for _ in 0 ..< length {
			id := i32_at(r)
			name := id >= 0 && id < len(ctx.strings) ? ctx.strings[id] : ""
			append(&o.members, Field{name, legacy_node(ctx, r)})
			if ctx.error != "" {
				break
			}
		}
		return o
	}
	ctx.error = fmt.aprintf("KV3: unknown value type %d", u8(type))
	return {}
}
