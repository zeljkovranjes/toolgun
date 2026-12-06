package gltf

// EXT_meshopt_compression: buffer views compressed by meshoptimizer's vertex
// and index codecs, with its octahedral, quaternion and exponential filters.
// A port of the scalar decoders in meshoptimizer's vertexcodec.cpp,
// indexcodec.cpp and vertexfilter.cpp (zeux/meshoptimizer, master).

import "base:intrinsics"
import "core:encoding/json"
import "core:math"

@(private = "file")
VERTEX_HEADER :: 0xa0
@(private = "file")
INDEX_HEADER :: 0xe0
@(private = "file")
SEQUENCE_HEADER :: 0xd0
@(private = "file")
BLOCK_SIZE_BYTES :: 8192
@(private = "file")
BLOCK_MAX_SIZE :: 256
@(private = "file")
GROUP_SIZE :: 16
@(private = "file")
GROUP_DECODE_LIMIT :: 24
@(private = "file")
BITS_V0 := [4]int{0, 2, 4, 8}
@(private = "file")
BITS_V1 := [5]int{0, 1, 2, 4, 8}

// Replaces every compressed buffer view with its decoded bytes in a buffer of
// its own, so accessors read it as any other view.
@(private)
decode_meshopt_views :: proc(d: ^Document) -> (error: string) {
	buffers := make([dynamic][]byte, 0, len(d.buffers) + len(d.views))
	append(&buffers, ..d.buffers)
	for &view in d.views {
		ext := object_of(object_of(view, "extensions"), "EXT_meshopt_compression")
		if ext == nil {
			ext = object_of(object_of(view, "extensions"), "KHR_meshopt_compression")
		}
		if ext == nil {
			continue
		}
		buffer := int(number_of(ext, "buffer", 0))
		offset := int(number_of(ext, "byteOffset", 0))
		length := int(number_of(ext, "byteLength", 0))
		stride := int(number_of(ext, "byteStride", 0))
		count := int(number_of(ext, "count", 0))
		if buffer < 0 || buffer >= len(d.buffers) || offset < 0 || offset + length > len(d.buffers[buffer]) || stride <= 0 {
			return "glTF: a meshopt-compressed view points outside its buffer"
		}
		source := d.buffers[buffer][offset:][:length]
		out := make([]byte, count * stride)
		ok := false
		switch string_of(ext, "mode") {
		case "ATTRIBUTES":
			ok = decode_vertex_buffer(out, count, stride, source)
		case "TRIANGLES":
			ok = decode_index_buffer(out, count, stride, source)
		case "INDICES":
			ok = decode_index_sequence(out, count, stride, source)
		}
		if !ok {
			return "glTF: a meshopt-compressed view does not decode"
		}
		switch string_of(ext, "filter") {
		case "OCTAHEDRAL":
			filter_octahedral(out, count, stride)
		case "QUATERNION":
			filter_quaternion(out, count)
		case "EXPONENTIAL":
			filter_exponential(out, count * stride / 4)
		}
		object, _ := view.(json.Object)
		object["buffer"] = json.Float(f64(len(buffers)))
		object["byteOffset"] = json.Float(0)
		object["byteLength"] = json.Float(f64(len(out)))
		object["byteStride"] = json.Float(f64(stride))
		append(&buffers, out)
		view = object
	}
	d.buffers = buffers[:]
	return ""
}

@(private = "file")
decode_bytes_group :: proc(data: []byte, at: int, buffer: []byte, bits: int) -> int {
	switch bits {
	case 0:
		for i in 0 ..< GROUP_SIZE {
			buffer[i] = 0
		}
		return at
	case 8:
		copy(buffer[:GROUP_SIZE], data[at:][:GROUP_SIZE])
		return at + GROUP_SIZE
	}
	// bits bits per value, a full byte after the fixed part for each value
	// that is all ones (1-bit groups are stored in reverse bit order).
	per_byte := 8 / bits
	variable := at + GROUP_SIZE / per_byte
	sentinel := u8((1 << uint(bits)) - 1)
	out := 0
	for b in 0 ..< GROUP_SIZE / per_byte {
		byte := data[at + b]
		if bits == 1 {
			byte = u8((((u64(byte) * 0x80200802) & 0x0884422110) * 0x0101010101) >> 32)
		}
		for _ in 0 ..< per_byte {
			enc := byte >> uint(8 - bits)
			byte <<= uint(bits)
			if enc == sentinel {
				buffer[out] = data[variable]
				variable += 1
			} else {
				buffer[out] = enc
			}
			out += 1
		}
	}
	return variable
}

@(private = "file")
decode_bytes :: proc(data: []byte, at: int, buffer: []byte, size: int, bits: []int) -> (next: int, ok: bool) {
	header_size := (size / GROUP_SIZE + 3) / 4
	if len(data) - at < header_size {
		return
	}
	header := at
	next = at + header_size
	for i := 0; i < size; i += GROUP_SIZE {
		if len(data) - next < GROUP_DECODE_LIMIT {
			return
		}
		group := i / GROUP_SIZE
		k := int(data[header + group / 4] >> uint((group % 4) * 2)) & 3
		next = decode_bytes_group(data, next, buffer[i:], bits[k])
	}
	return next, true
}

@(private = "file")
unzigzag :: #force_inline proc(v: u32) -> u32 {
	return (0 - (v & 1)) ~ (v >> 1)
}

@(private = "file")
decode_deltas :: proc(buffer, transposed: []byte, count, vertex_size: int, last: []byte, width: int, xor: bool, rot: uint) {
	src := 0
	for k := 0; k < 4; k += width {
		offset := k
		p: u32
		for j in 0 ..< width {
			p |= u32(last[k + j]) << uint(8 * j)
		}
		for i in 0 ..< count {
			v: u32
			for j in 0 ..< width {
				v |= u32(buffer[src + i + count * j]) << uint(8 * j)
			}
			if xor {
				v = ((v << rot) | (v >> ((32 - rot) & 31))) ~ p
			} else {
				switch width {
				case 1:
					v = u32(u8(unzigzag(v)) + u8(p))
				case 2:
					v = u32(u16(unzigzag(v)) + u16(p))
				case:
					v = unzigzag(v) + p
				}
			}
			for j in 0 ..< width {
				transposed[offset + j] = u8(v >> uint(j * 8))
			}
			p = v
			offset += vertex_size
		}
		src += count * width
	}
}

@(private = "file")
decode_vertex_block :: proc(data: []byte, at: int, vertex_data: []byte, count, vertex_size: int, last: []byte, channels: []byte, version: int) -> (next: int, ok: bool) {
	buffer: [BLOCK_MAX_SIZE * 4]byte
	transposed: [BLOCK_SIZE_BYTES]byte
	aligned := (count + GROUP_SIZE - 1) & ~int(GROUP_SIZE - 1)
	control_size := version == 0 ? 0 : vertex_size / 4
	if len(data) - at < control_size {
		return
	}
	control := at
	next = at + control_size
	for k := 0; k < vertex_size; k += 4 {
		ctrl_byte := version == 0 ? u8(0) : data[control + k / 4]
		for j in 0 ..< 4 {
			ctrl := int(ctrl_byte >> uint(j * 2)) & 3
			switch ctrl {
			case 3:
				if len(data) - next < count {
					return
				}
				copy(buffer[j * count:][:count], data[next:][:count])
				next += count
			case 2:
				for i in 0 ..< count {
					buffer[j * count + i] = 0
				}
			case:
				bits := version == 0 ? BITS_V0[:] : BITS_V1[ctrl:]
				next = decode_bytes(data, next, buffer[j * count:], aligned, bits) or_return
			}
		}
		channel := version == 0 ? 0 : int(channels[k / 4])
		switch channel & 3 {
		case 0:
			decode_deltas(buffer[:], transposed[k:], count, vertex_size, last[k:], 1, false, 0)
		case 1:
			decode_deltas(buffer[:], transposed[k:], count, vertex_size, last[k:], 2, false, 0)
		case 2:
			decode_deltas(buffer[:], transposed[k:], count, vertex_size, last[k:], 4, true, uint((32 - (channel >> 4)) & 31))
		case:
			return
		}
	}
	copy(vertex_data[:count * vertex_size], transposed[:count * vertex_size])
	copy(last[:vertex_size], transposed[vertex_size * (count - 1):][:vertex_size])
	return next, true
}

@(private = "file")
decode_vertex_buffer :: proc(out: []byte, count, vertex_size: int, data: []byte) -> bool {
	if vertex_size <= 0 || vertex_size > 256 || vertex_size % 4 != 0 || len(data) < 1 {
		return false
	}
	header := data[0]
	if header & 0xf0 != VERTEX_HEADER {
		return false
	}
	version := int(header & 0x0f)
	if version > 1 {
		return false
	}
	tail_size := vertex_size + (version == 0 ? 0 : vertex_size / 4)
	tail_min := version == 0 ? 32 : 24
	tail_pad := max(tail_size, tail_min)
	if len(data) - 1 < tail_pad {
		return false
	}
	tail := len(data) - tail_size
	last: [256]byte
	copy(last[:vertex_size], data[tail:][:vertex_size])
	channels := version == 0 ? nil : data[tail + vertex_size:]
	block_size := min((BLOCK_SIZE_BYTES / vertex_size) & ~int(GROUP_SIZE - 1), BLOCK_MAX_SIZE)
	at := 1
	for offset := 0; offset < count; {
		size := min(block_size, count - offset)
		ok: bool
		at, ok = decode_vertex_block(data, at, out[offset * vertex_size:], size, vertex_size, last[:], channels, version)
		if !ok {
			return false
		}
		offset += size
	}
	return len(data) - at == tail_pad
}

@(private = "file")
decode_vbyte :: proc(data: []byte, at: ^int) -> u32 {
	lead := data[at^]
	at^ += 1
	if lead < 128 {
		return u32(lead)
	}
	result := u32(lead & 127)
	shift: uint = 7
	for _ in 0 ..< 4 {
		group := data[at^]
		at^ += 1
		result |= u32(group & 127) << shift
		shift += 7
		if group < 128 {
			break
		}
	}
	return result
}

@(private = "file")
decode_index :: proc(data: []byte, at: ^int, last: u32) -> u32 {
	v := decode_vbyte(data, at)
	d := (v >> 1) ~ u32(-i32(v & 1))
	return last + d
}

@(private = "file")
write_index :: proc(out: []byte, i, size: int, v: u32) {
	if size == 2 {
		intrinsics.unaligned_store((^u16)(&out[i * 2]), u16(v))
	} else {
		intrinsics.unaligned_store((^u32)(&out[i * 4]), v)
	}
}

@(private = "file")
CODE_AUX_TABLE_SIZE :: 16

@(private = "file")
decode_index_buffer :: proc(out: []byte, count, size: int, data: []byte) -> bool {
	if count % 3 != 0 || (size != 2 && size != 4) || len(data) < 1 + count / 3 + 16 {
		return false
	}
	if data[0] & 0xf0 != INDEX_HEADER {
		return false
	}
	version := int(data[0] & 0x0f)
	if version > 1 {
		return false
	}
	edges: [16][2]u32
	vertices: [16]u32
	for &e in edges {
		e = {max(u32), max(u32)}
	}
	for &v in vertices {
		v = max(u32)
	}
	edge_at, vertex_at := 0, 0
	push_edge :: #force_inline proc(edges: ^[16][2]u32, a, b: u32, at: ^int) {
		edges[at^] = {a, b}
		at^ = (at^ + 1) & 15
	}
	push_vertex :: #force_inline proc(vertices: ^[16]u32, v: u32, at: ^int, cond := true) {
		vertices[at^] = v
		at^ = (at^ + (cond ? 1 : 0)) & 15
	}
	next, last: u32
	fecmax := version >= 1 ? 13 : 15
	code := 1
	code_end := code + count / 3
	at := code_end
	safe_end := len(data) - 16
	aux_table := data[safe_end:]
	triangle := 0
	for code < code_end {
		codetri := data[code]
		code += 1
		if codetri < 0xf0 {
			fe := int(codetri >> 4)
			edge := edges[(edge_at - 1 - fe) & 15]
			a, b := edge[0], edge[1]
			c: u32
			fec := int(codetri & 15)
			if fec < fecmax {
				cf := vertices[(vertex_at - 1 - fec) & 15]
				c = fec == 0 ? next : cf
				if fec == 0 {
					next += 1
				}
				push_vertex(&vertices, c, &vertex_at, fec == 0)
			} else {
				if at > safe_end {
					return false
				}
				c = fec != 15 ? last + u32(i32(fec * 2 - 27)) : decode_index(data, &at, last)
				last = c
				push_vertex(&vertices, c, &vertex_at)
			}
			push_edge(&edges, c, b, &edge_at)
			push_edge(&edges, a, c, &edge_at)
			write_index(out, triangle * 3, size, a)
			write_index(out, triangle * 3 + 1, size, b)
			write_index(out, triangle * 3 + 2, size, c)
		} else if codetri < 0xfe {
			codeaux := aux_table[codetri & 15]
			feb := int(codeaux >> 4)
			fec := int(codeaux & 15)
			a := next
			next += 1
			bf := vertices[(vertex_at - feb) & 15]
			b := feb == 0 ? next : bf
			if feb == 0 {
				next += 1
			}
			cf := vertices[(vertex_at - fec) & 15]
			c := fec == 0 ? next : cf
			if fec == 0 {
				next += 1
			}
			write_index(out, triangle * 3, size, a)
			write_index(out, triangle * 3 + 1, size, b)
			write_index(out, triangle * 3 + 2, size, c)
			push_vertex(&vertices, a, &vertex_at)
			push_vertex(&vertices, b, &vertex_at, feb == 0)
			push_vertex(&vertices, c, &vertex_at, fec == 0)
			push_edge(&edges, b, a, &edge_at)
			push_edge(&edges, c, b, &edge_at)
			push_edge(&edges, a, c, &edge_at)
		} else {
			if at > safe_end {
				return false
			}
			codeaux := data[at]
			at += 1
			fea := codetri == 0xfe ? 0 : 15
			feb := int(codeaux >> 4)
			fec := int(codeaux & 15)
			if codeaux == 0 {
				next = 0
			}
			a: u32
			if fea == 0 {
				a = next
				next += 1
			}
			b: u32
			if feb == 0 {
				b = next
				next += 1
			} else {
				b = vertices[(vertex_at - feb) & 15]
			}
			c: u32
			if fec == 0 {
				c = next
				next += 1
			} else {
				c = vertices[(vertex_at - fec) & 15]
			}
			if fea == 15 {
				a = decode_index(data, &at, last)
				last = a
			}
			if feb == 15 {
				b = decode_index(data, &at, last)
				last = b
			}
			if fec == 15 {
				c = decode_index(data, &at, last)
				last = c
			}
			write_index(out, triangle * 3, size, a)
			write_index(out, triangle * 3 + 1, size, b)
			write_index(out, triangle * 3 + 2, size, c)
			push_vertex(&vertices, a, &vertex_at)
			push_vertex(&vertices, b, &vertex_at, feb == 0 || feb == 15)
			push_vertex(&vertices, c, &vertex_at, fec == 0 || fec == 15)
			push_edge(&edges, b, a, &edge_at)
			push_edge(&edges, c, b, &edge_at)
			push_edge(&edges, a, c, &edge_at)
		}
		triangle += 1
	}
	return at == safe_end
}

@(private = "file")
decode_index_sequence :: proc(out: []byte, count, size: int, data: []byte) -> bool {
	if (size != 2 && size != 4) || len(data) < 1 + count + 4 {
		return false
	}
	if data[0] & 0xf0 != SEQUENCE_HEADER || int(data[0] & 0x0f) > 1 {
		return false
	}
	at := 1
	safe_end := len(data) - 4
	last: [2]u32
	for i in 0 ..< count {
		if at >= safe_end {
			return false
		}
		v := decode_vbyte(data, &at)
		current := v & 1
		v >>= 1
		d := (v >> 1) ~ u32(-i32(v & 1))
		index := last[current] + d
		last[current] = index
		write_index(out, i, size, index)
	}
	return at == safe_end
}

@(private = "file")
round_int :: #force_inline proc(x: f32) -> int {
	return int(x + (x >= 0 ? 0.5 : -0.5))
}

// Octahedral normals (and tangents): 4 bytes or 4 shorts per element.
@(private = "file")
filter_octahedral :: proc(data: []byte, count, stride: int) {
	wide := stride == 8
	limit := f32(wide ? 32767 : 127)
	for i in 0 ..< count {
		get :: #force_inline proc(data: []byte, i, c: int, wide: bool) -> f32 {
			if wide {
				return f32(intrinsics.unaligned_load((^i16)(&data[i * 8 + c * 2])))
			}
			return f32(i8(data[i * 4 + c]))
		}
		set :: #force_inline proc(data: []byte, i, c: int, wide: bool, v: int) {
			if wide {
				intrinsics.unaligned_store((^i16)(&data[i * 8 + c * 2]), i16(v))
			} else {
				data[i * 4 + c] = u8(i8(v))
			}
		}
		x, y := get(data, i, 0, wide), get(data, i, 1, wide)
		z := get(data, i, 2, wide) - abs(x) - abs(y)
		t := z >= 0 ? 0 : z
		x += x >= 0 ? t : -t
		y += y >= 0 ? t : -t
		l := math.sqrt(x * x + y * y + z * z)
		s := limit / l
		set(data, i, 0, wide, round_int(x * s))
		set(data, i, 1, wide, round_int(y * s))
		set(data, i, 2, wide, round_int(z * s))
	}
}

@(private = "file")
filter_quaternion :: proc(data: []byte, count: int) {
	scale := f32(32767) / math.sqrt(f32(2))
	for i in 0 ..< count {
		q := (^[4]i16)(&data[i * 8])
		v := intrinsics.unaligned_load(q)
		sf := int(v[3]) | 3
		s := f32(sf)
		x, y, z := f32(v[0]), f32(v[1]), f32(v[2])
		ww := s * s * 2 - x * x - y * y - z * z
		w := math.sqrt(max(ww, 0))
		ss := scale / s
		qc := int(v[3]) & 3
		out: [4]i16
		out[(qc + 1) & 3] = i16(round_int(x * ss))
		out[(qc + 2) & 3] = i16(round_int(y * ss))
		out[(qc + 3) & 3] = i16(round_int(z * ss))
		out[qc & 3] = i16(int(w * ss + 0.5))
		intrinsics.unaligned_store(q, out)
	}
}

@(private = "file")
filter_exponential :: proc(data: []byte, count: int) {
	for i in 0 ..< count {
		p := (^u32)(&data[i * 4])
		v := intrinsics.unaligned_load(p)
		m := i32(v << 8) >> 8
		e := i32(v) >> 24
		f := transmute(f32)(u32(e + 127) << 23) * f32(m)
		intrinsics.unaligned_store(p, transmute(u32)f)
	}
}
