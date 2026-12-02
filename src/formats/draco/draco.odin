// Google Draco mesh decoding (glTF's KHR_draco_mesh_compression): bitstream
// 2.2, Edgebreaker (standard and valence traversal) or sequential
// connectivity, and every attribute coding Draco's encoder writes:
// quantized, integer, octahedral normals and raw values, with difference,
// parallelogram, multi-parallelogram, constrained multi-parallelogram,
// portable texture-coordinate and geometric-normal prediction.
package draco

import "core:fmt"

Attribute_Type :: enum u8 {
	Position  = 0,
	Normal    = 1,
	Color     = 2,
	Tex_Coord = 3,
	Generic   = 4,
}

Data_Type :: enum u8 {
	Invalid,
	Int8,
	Uint8,
	Int16,
	Uint16,
	Int32,
	Uint32,
	Int64,
	Uint64,
	Float32,
	Float64,
	Bool,
}

Attribute :: struct {
	type:       Attribute_Type,
	// The id glTF's extension names the attribute by.
	unique_id:  u32,
	data_type:  Data_Type,
	normalized: bool,
	components: int,
	// Per point, components values; integers as their value.
	values:     []f32,
}

Mesh :: struct {
	points:     int,
	// Three points per triangle.
	indices:    []u32,
	attributes: []Attribute,
}

// Decodes a Draco mesh.
decode :: proc(data: []byte, allocator := context.allocator) -> (mesh: Mesh, error: string) {
	context.allocator = allocator
	b := Buffer {
		data = data,
	}
	if len(data) < 11 || string(data[:5]) != "DRACO" {
		return {}, "Draco: not a Draco stream"
	}
	b.pos = 5
	major, _ := read_u8(&b)
	minor, _ := read_u8(&b)
	geometry, _ := read_u8(&b)
	method, _ := read_u8(&b)
	flags, _ := read_le(&b, u16le)
	if geometry != 1 {
		return {}, "Draco: a point cloud, not a mesh"
	}
	if major != 2 || minor != 2 {
		return {}, fmt.aprintf("Draco: bitstream %d.%d is not read (only 2.2, what Draco 1.4 and later write)", major, minor)
	}
	if flags & 0x8000 != 0 {
		return {}, "Draco: streams with metadata are not read"
	}
	d := Decoder {
		buffer = &b,
	}
	ok: bool
	switch method {
	case 0:
		ok = decode_sequential(&d)
	case 1:
		traversal, has := read_u8(&b)
		if !has || traversal > 2 {
			return {}, "Draco: unknown Edgebreaker traversal"
		}
		if Traversal(traversal) == .Predictive {
			return {}, "Draco: predictive Edgebreaker (bitstreams before 2.0) is not read"
		}
		d.edgebreaker = new(Edgebreaker, context.temp_allocator)
		d.edgebreaker.traversal = Traversal(traversal)
		d.corner_to_point, d.points, ok = decode_edgebreaker(&b, d.edgebreaker)
	case:
		return {}, "Draco: unknown connectivity method"
	}
	if !ok {
		return {}, "Draco: corrupt mesh connectivity"
	}
	if error = decode_attributes(&d); error != "" {
		return {}, error
	}
	mesh.points = d.points
	mesh.indices = make([]u32, len(d.corner_to_point))
	for p, i in d.corner_to_point {
		mesh.indices[i] = u32(p)
	}
	mesh.attributes = make([]Attribute, len(d.attributes))
	for a, i in d.attributes {
		out := &mesh.attributes[i]
		out^ = {
			type       = a.type,
			unique_id  = a.unique_id,
			data_type  = a.data_type,
			normalized = a.normalized,
			components = a.components,
			values     = make([]f32, d.points * a.components),
		}
		for p in 0 ..< d.points {
			v := int(a.mapping[p])
			copy(out.values[p * a.components:][:a.components], a.values[v * a.components:][:a.components])
		}
	}
	return mesh, ""
}

@(private)
Decoder :: struct {
	buffer:          ^Buffer,
	edgebreaker:     ^Edgebreaker,
	corner_to_point: []i32,
	points:          int,
	groups:          []Group,
	attributes:      [dynamic]Attr,
}

// An attributes decoder: the attributes coded together, in one traversal order.
@(private)
Group :: struct {
	// Edgebreaker: the attribute data whose seams it follows, -1 for none.
	data_id:     int,
	// 0: one value per vertex, 1: per corner.
	per_corner:  bool,
	// 0: depth first, 1: by prediction degree.
	traversal:   u8,
	attributes:  [dynamic]int,
	point_ids:   []i32,
	table:       ^Corner_Table,
	encoding:    ^Encoding_Data,
}

@(private)
Attr :: struct {
	type:       Attribute_Type,
	data_type:  Data_Type,
	normalized: bool,
	components: int,
	unique_id:  u32,
	group:      int,
	// Sequential coding: 0 raw, 1 integer, 2 quantized, 3 normals.
	coding:     u8,
	// Portable integer values, before dequantizing.
	portable:   []i32,
	// Per point its value.
	mapping:    []i32,
	values:     []f32,
	value_count: int,
	// Quantization.
	minimum:    [16]f32,
	range:      f32,
	bits:       int,
}

@(private)
decode_sequential :: proc(d: ^Decoder) -> bool {
	b := d.buffer
	faces := int(read_varint32(b) or_return)
	points := int(read_varint32(b) or_return)
	if faces > len(b.data) - b.pos || faces > (1 << 31 - 1) / 3 {
		return false
	}
	method := read_u8(b) or_return
	d.corner_to_point = make([]i32, faces * 3, context.temp_allocator)
	d.points = points
	if method == 0 {
		encoded := make([]u32, faces * 3, context.temp_allocator)
		decode_symbols(b, faces * 3, 1, encoded) or_return
		last: i32
		for v, i in encoded {
			diff := i32(v >> 1)
			if v & 1 != 0 {
				if diff > last {
					return false
				}
				diff = -diff
			}
			value := last + diff
			if value < 0 || int(value) >= points {
				return false
			}
			d.corner_to_point[i] = value
			last = value
		}
		return true
	}
	for i in 0 ..< faces * 3 {
		value: u32
		switch {
		case points < 256:
			value = u32(read_u8(b) or_return)
		case points < 1 << 16:
			value = u32(read_le(b, u16le) or_return)
		case points < 1 << 21:
			value = read_varint32(b) or_return
		case:
			value = u32(read_le(b, u32le) or_return)
		}
		if int(value) >= points {
			return false
		}
		d.corner_to_point[i] = i32(value)
	}
	return true
}

@(private)
decode_attributes :: proc(d: ^Decoder) -> string {
	b := d.buffer
	bad :: "Draco: corrupt attribute header"
	count, ok := read_u8(b)
	if !ok {
		return bad
	}
	d.groups = make([]Group, int(count), context.temp_allocator)
	e := d.edgebreaker
	for &g, i in d.groups {
		g.data_id = -1
		g.attributes.allocator = context.temp_allocator
		if e == nil {
			continue
		}
		data_id, has_id := read_i8(b)
		element, has_element := read_u8(b)
		traversal, has_traversal := read_u8(b)
		if !has_id || !has_element || !has_traversal || traversal > 1 {
			return bad
		}
		g.data_id = int(data_id)
		g.per_corner = element == 1
		g.traversal = traversal
		if g.data_id >= 0 {
			if g.data_id >= len(e.attributes) || e.attributes[g.data_id].decoder >= 0 {
				return bad
			}
			e.attributes[g.data_id].decoder = i
			e.attributes[g.data_id].connectivity_used = g.per_corner
			g.table = g.per_corner ? &e.attributes[g.data_id].table : &e.table
			g.encoding = &e.attributes[g.data_id].encoding
		} else {
			if e.pos_decoder >= 0 || g.per_corner {
				return bad
			}
			e.pos_decoder = i
			g.table = &e.table
			g.encoding = &e.pos_encoding
		}
		if g.per_corner && traversal != 0 {
			return bad
		}
	}
	d.attributes = make([dynamic]Attr, context.temp_allocator)
	for &g, gi in d.groups {
		n, n_ok := read_varint32(b)
		if !n_ok || n == 0 || int(n) > 5 * (len(b.data) - b.pos) {
			return bad
		}
		for _ in 0 ..< n {
			a := Attr {
				group = gi,
			}
			type, t_ok := read_u8(b)
			data_type, dt_ok := read_u8(b)
			components, c_ok := read_u8(b)
			normalized, n_ok2 := read_u8(b)
			unique_id, u_ok := read_varint32(b)
			if !t_ok || !dt_ok || !c_ok || !n_ok2 || !u_ok || type > 4 || data_type == 0 || data_type > 11 || components == 0 || components > 16 {
				return bad
			}
			a.type = Attribute_Type(type)
			a.data_type = Data_Type(data_type)
			a.components = int(components)
			a.normalized = normalized > 0
			a.unique_id = unique_id
			append(&g.attributes, len(d.attributes))
			append(&d.attributes, a)
		}
		for k in g.attributes {
			coding, has := read_u8(b)
			if !has || coding > 3 {
				return bad
			}
			a := &d.attributes[k]
			a.coding = coding
			if coding == 2 && a.data_type != .Float32 {
				return bad
			}
			if coding == 3 && (a.components != 3 || a.data_type != .Float32) {
				return bad
			}
		}
	}
	for gi in 0 ..< len(d.groups) {
		if error := decode_group(d, gi); error != "" {
			return error
		}
	}
	return ""
}

@(private)
decode_group :: proc(d: ^Decoder, gi: int) -> string {
	g := &d.groups[gi]
	b := d.buffer
	// The order values were coded in, and each point's value.
	if d.edgebreaker != nil {
		traverse(d, g)
	} else {
		g.point_ids = make([]i32, d.points, context.temp_allocator)
		for &p, i in g.point_ids {
			p = i32(i)
		}
	}
	for k in g.attributes {
		a := &d.attributes[k]
		a.mapping = make([]i32, d.points, context.temp_allocator)
		if d.edgebreaker == nil {
			for &m, i in a.mapping {
				m = i32(i)
			}
			continue
		}
		for c in 0 ..< len(d.corner_to_point) {
			v := vertex(g.table, i32(c))
			if v < 0 {
				return "Draco: corrupt attribute mapping"
			}
			value := g.encoding.vertex_to_value[v]
			if int(value) >= d.points {
				return "Draco: corrupt attribute mapping"
			}
			a.mapping[d.corner_to_point[c]] = value
		}
	}
	for k in g.attributes {
		if error := decode_values(d, g, k); error != "" {
			return error
		}
	}
	for k in g.attributes {
		a := &d.attributes[k]
		switch a.coding {
		case 2:
			if b.pos + 4 * a.components + 5 > len(b.data) {
				return "Draco: the stream ends in quantization data"
			}
			for c in 0 ..< a.components {
				a.minimum[c] = f32(read_le(b, f32le) or_else 0)
			}
			a.range = f32(read_le(b, f32le) or_else 0)
			bits, _ := read_u8(b)
			a.bits = int(bits)
			if a.bits < 1 || a.bits > 30 {
				return "Draco: corrupt quantization"
			}
		case 3:
			bits, has := read_u8(b)
			a.bits = int(bits)
			if !has || a.bits < 2 || a.bits > 30 {
				return "Draco: corrupt normal quantization"
			}
		}
	}
	for k in g.attributes {
		to_values(&d.attributes[k])
	}
	return ""
}

// The attribute's values as floats, from its portable integers.
@(private)
to_values :: proc(a: ^Attr) {
	n := a.value_count
	if a.coding == 0 {
		return // already read
	}
	a.values = make([]f32, n * a.components, context.temp_allocator)
	switch a.coding {
	case 1:
		for v, i in a.portable[:n * a.components] {
			a.values[i] = integer_value(v, a.data_type)
		}
	case 2:
		delta := a.range / f32((u32(1) << u32(a.bits)) - 1)
		for i in 0 ..< n {
			for c in 0 ..< a.components {
				a.values[i * a.components + c] = f32(a.portable[i * a.components + c]) * delta + a.minimum[c]
			}
		}
	case 3:
		o := octahedron(a.bits)
		for i in 0 ..< n {
			v := unit_vector(o, a.portable[i * 2], a.portable[i * 2 + 1])
			a.values[i * 3], a.values[i * 3 + 1], a.values[i * 3 + 2] = v.x, v.y, v.z
		}
	}
}

// An int32 as the attribute's type stores it, as C++ casts it.
@(private)
integer_value :: proc(v: i32, t: Data_Type) -> f32 {
	#partial switch t {
	case .Int8:
		return f32(i8(v))
	case .Uint8, .Bool:
		return f32(u8(v))
	case .Int16:
		return f32(i16(v))
	case .Uint16:
		return f32(u16(v))
	case .Uint32:
		return f32(u32(v))
	}
	return f32(v)
}
