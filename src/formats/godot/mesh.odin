package godot

import "core:encoding/endian"
import "core:math"

// Meshes: an ArrayMesh's surfaces as Godot 4 stores them (vertex, attribute
// and skin streams, format versions 1 and 2, compressed attributes) or as
// Godot 3 did (array_data with its compression flags), and the primitive
// meshes Godot builds from a few numbers (BoxMesh, SphereMesh...). Points
// stay in Godot's space and units; triangles come out counter-clockwise
// (Godot's front faces are clockwise).

Surface :: struct {
	name:      string,
	positions: [][3]f32,
	normals:   [][3]f32,
	uvs:       [][2]f32,
	colors:    [][4]f32,
	// Skin bind indices (into the Skin's binds, or the skeleton's bones
	// when there is no Skin) and weights; empty when not skinned.
	joints:    [][4]u16,
	weights:   [][4]f32,
	indices:   []u32,
	// The surface's material (an Ext or Sub value), Nil for none.
	material:  Value,
}

@(private)
ARRAY_VERTEX :: 0
@(private)
ARRAY_NORMAL :: 1
@(private)
ARRAY_TANGENT :: 2
@(private)
ARRAY_COLOR :: 3
@(private)
ARRAY_TEX_UV :: 4
@(private)
ARRAY_TEX_UV2 :: 5
@(private)
ARRAY_CUSTOM0 :: 6
@(private)
ARRAY_BONES :: 10
@(private)
ARRAY_WEIGHTS :: 11
@(private)
ARRAY_INDEX :: 12
@(private)
COMPRESS_FLAGS_BASE :: ARRAY_INDEX + 1 + 12
@(private)
FLAG_USE_2D_VERTICES :: u64(1) << (COMPRESS_FLAGS_BASE + 0)
@(private)
FLAG_USE_8_BONE_WEIGHTS :: u64(1) << (COMPRESS_FLAGS_BASE + 2)
@(private)
FLAG_COMPRESS_ATTRIBUTES :: u64(1) << (COMPRESS_FLAGS_BASE + 4)
@(private)
FORMAT_VERSION_SHIFT :: COMPRESS_FLAGS_BASE + 10

// The surfaces of a mesh resource: an ArrayMesh, or a primitive mesh made
// as Godot makes it. major is the Godot version the file is from (3.x and
// 4.x primitives have different defaults).
read_mesh :: proc(res: Resource, major: int, allocator := context.allocator) -> (surfaces: []Surface, error: string) {
	context.allocator = allocator
	switch res.type {
	case "ArrayMesh", "Mesh":
		out := make([dynamic]Surface)
		if list, ok := get(res.props, "_surfaces"); ok && list.kind == .Array {
			for d in list.list {
				s, e := surface_4(d)
				if e != "" {
					return nil, e
				}
				if len(s.indices) > 0 {
					append(&out, s)
				}
			}
			// surface_N/name and surface_N/material override per surface.
			return out[:], ""
		}
		for p in res.props {
			if len(p.name) < 9 || p.name[:9] != "surfaces/" {
				continue
			}
			s, e := surface_3(p.value)
			if e != "" {
				return nil, e
			}
			if len(s.indices) > 0 {
				append(&out, s)
			}
		}
		return out[:], ""
	case "BoxMesh", "SphereMesh", "CylinderMesh", "CapsuleMesh", "PlaneMesh", "QuadMesh", "PrismMesh", "TorusMesh", "PointMesh":
		s := primitive(res, major)
		s.material, _ = get(res.props, "material")
		if len(s.indices) == 0 {
			return nil, ""
		}
		one := make([]Surface, 1)
		one[0] = s
		return one, ""
	}
	return nil, ""
}

@(private)
half :: proc(h: u16) -> f32 {
	return f32(transmute(f16)h)
}

@(private)
octahedron_decode :: proc(x, y: f32) -> [3]f32 {
	f := [2]f32{x * 2 - 1, y * 2 - 1}
	n := [3]f32{f.x, f.y, 1 - abs(f.x) - abs(f.y)}
	t := clamp(-n.z, 0, 1)
	n.x += n.x >= 0 ? -t : t
	n.y += n.y >= 0 ? -t : t
	l := math.sqrt(n.x * n.x + n.y * n.y + n.z * n.z)
	return l > 0 ? n / l : {0, 0, 1}
}

// The normal of Godot's compressed tangent frame: an octahedral axis and an
// angle about it (rendering_server.cpp _get_tbn_from_axis_angle).
@(private)
axis_angle_normal :: proc(axis: [3]f32, value: f32) -> [3]f32 {
	angle := abs(value * 2 - 1) * math.PI
	c, s := math.cos(angle), math.sin(angle)
	t := 1 - c
	// Row 2 of Basis(axis, angle).
	return {axis.x * axis.z * t - axis.y * s, axis.y * axis.z * t + axis.x * s, axis.z * axis.z + c * (1 - axis.z * axis.z)}
}

@(private)
le16 :: #force_inline proc(b: []byte, at: int) -> u16 {
	return endian.unchecked_get_u16le(b[at:])
}

@(private)
le32 :: #force_inline proc(b: []byte, at: int) -> u32 {
	return endian.unchecked_get_u32le(b[at:])
}

@(private)
lef32 :: #force_inline proc(b: []byte, at: int) -> f32 {
	return transmute(f32)endian.unchecked_get_u32le(b[at:])
}

// A Godot 4 surface dictionary.
@(private)
surface_4 :: proc(d: Value) -> (s: Surface, error: string) {
	format_value, _ := dict_get(d, "format")
	format := u64(as_int(format_value))
	primitive_value, _ := dict_get(d, "primitive")
	primitive := int(as_int(primitive_value))
	count_value, _ := dict_get(d, "vertex_count")
	count := int(as_int(count_value))
	vertex_value, _ := dict_get(d, "vertex_data")
	attribute_value, _ := dict_get(d, "attribute_data")
	skin_value, _ := dict_get(d, "skin_data")
	index_value, _ := dict_get(d, "index_data")
	index_count_value, _ := dict_get(d, "index_count")
	aabb_value, _ := dict_get(d, "aabb")
	uv_scale_value, _ := dict_get(d, "uv_scale")
	name_value, _ := dict_get(d, "name")
	s.material, _ = dict_get(d, "material")
	s.name = as_text(name_value)
	vertex := vertex_value.bytes
	attribute := attribute_value.bytes
	skin := skin_value.bytes
	if count <= 0 || format & 1 == 0 {
		return
	}
	if format & FLAG_USE_2D_VERTICES != 0 {
		return
	}
	version := (format >> FORMAT_VERSION_SHIFT) & 0xff
	compressed := format & FLAG_COMPRESS_ATTRIBUTES != 0
	has :: proc(format: u64, array: uint) -> bool {return format & (u64(1) << array) != 0}
	// Element sizes, as mesh_surface_make_offsets_from_format.
	position_size := compressed ? 8 : 12
	normal_offset := 0
	normal_size := 0
	tangent_offset := 0
	if has(format, ARRAY_NORMAL) {
		normal_offset = normal_size
		normal_size += 4
	}
	if has(format, ARRAY_TANGENT) && !compressed {
		tangent_offset = normal_size
		normal_size += 4
	}
	_ = tangent_offset
	attribute_offsets: [ARRAY_INDEX]int
	attribute_size := 0
	for array in ARRAY_COLOR ..= ARRAY_CUSTOM0 + 3 {
		if !has(format, uint(array)) {
			continue
		}
		attribute_offsets[array] = attribute_size
		switch array {
		case ARRAY_COLOR:
			attribute_size += 4
		case ARRAY_TEX_UV, ARRAY_TEX_UV2:
			attribute_size += compressed ? 4 : 8
		case:
			custom := (format >> uint(ARRAY_INDEX + 1 + 3 * (array - ARRAY_CUSTOM0))) & 7
			switch custom {
			case 0, 1, 2, 4:
				attribute_size += 4
			case 3, 5:
				attribute_size += 8
			case 6:
				attribute_size += 12
			case 7:
				attribute_size += 16
			}
		}
	}
	bone_count := format & FLAG_USE_8_BONE_WEIGHTS != 0 ? 8 : 4
	skin_size := 0
	bones_offset, weights_offset := 0, 0
	if has(format, ARRAY_BONES) {
		bones_offset = skin_size
		skin_size += 2 * bone_count
	}
	if has(format, ARRAY_WEIGHTS) {
		weights_offset = skin_size
		skin_size += 2 * bone_count
	}
	// Version 1 interleaves position, normal and tangent; version 2 puts
	// every position first, then the normal and tangent stream.
	position_stride := position_size
	normal_stride := normal_size
	normal_base := position_size * count
	if version == 0 {
		position_stride = position_size + normal_size
		normal_stride = position_stride
		normal_base = position_size
	}
	if len(vertex) < position_stride * count || (normal_size > 0 && version != 0 && len(vertex) < normal_base + normal_size * count) {
		return s, "a surface's vertex data is shorter than its vertices"
	}
	if attribute_size > 0 && len(attribute) < attribute_size * count {
		return s, "a surface's attribute data is shorter than its vertices"
	}
	if skin_size > 0 && len(skin) < skin_size * count {
		return s, "a surface's skin data is shorter than its vertices"
	}
	aabb_position, aabb_size: [3]f32
	if aabb_value.kind == .Math && len(aabb_value.nums) >= 6 {
		aabb_position = {f32(aabb_value.nums[0]), f32(aabb_value.nums[1]), f32(aabb_value.nums[2])}
		aabb_size = {f32(aabb_value.nums[3]), f32(aabb_value.nums[4]), f32(aabb_value.nums[5])}
	}
	s.positions = make([][3]f32, count)
	for v in 0 ..< count {
		at := v * position_stride
		if compressed {
			q := [3]f32{f32(le16(vertex, at)), f32(le16(vertex, at + 2)), f32(le16(vertex, at + 4))} / 65535
			s.positions[v] = q * aabb_size + aabb_position
		} else {
			s.positions[v] = {lef32(vertex, at), lef32(vertex, at + 4), lef32(vertex, at + 8)}
		}
	}
	if has(format, ARRAY_NORMAL) {
		s.normals = make([][3]f32, count)
		for v in 0 ..< count {
			at := normal_base + v * normal_stride + normal_offset
			n := le32(vertex, at)
			axis := octahedron_decode(f32(n & 0xffff) / 65535, f32(n >> 16) / 65535)
			if compressed {
				angle := f32(le16(vertex, v * position_stride + 6)) / 65535
				s.normals[v] = axis_angle_normal(axis, angle)
			} else {
				s.normals[v] = axis
			}
		}
	}
	if has(format, ARRAY_COLOR) {
		s.colors = make([][4]f32, count)
		for v in 0 ..< count {
			at := v * attribute_size + attribute_offsets[ARRAY_COLOR]
			s.colors[v] = {f32(attribute[at]), f32(attribute[at + 1]), f32(attribute[at + 2]), f32(attribute[at + 3])} / 255
		}
	}
	if has(format, ARRAY_TEX_UV) {
		s.uvs = make([][2]f32, count)
		scale := [2]f32{0, 0}
		if uv_scale_value.kind == .Math && len(uv_scale_value.nums) >= 2 {
			scale = {f32(uv_scale_value.nums[0]), f32(uv_scale_value.nums[1])}
		}
		for v in 0 ..< count {
			at := v * attribute_size + attribute_offsets[ARRAY_TEX_UV]
			if compressed {
				uv := [2]f32{f32(le16(attribute, at)), f32(le16(attribute, at + 2))} / 65535
				if scale != {0, 0} {
					uv = (uv - 0.5) * scale
				}
				s.uvs[v] = uv
			} else {
				s.uvs[v] = {lef32(attribute, at), lef32(attribute, at + 4)}
			}
		}
	}
	if has(format, ARRAY_BONES) && has(format, ARRAY_WEIGHTS) {
		s.joints = make([][4]u16, count)
		s.weights = make([][4]f32, count)
		for v in 0 ..< count {
			at := v * skin_size
			j := make([]u16, bone_count, context.temp_allocator)
			w := make([]f32, bone_count, context.temp_allocator)
			for k in 0 ..< bone_count {
				j[k] = le16(skin, at + bones_offset + k * 2)
				w[k] = f32(le16(skin, at + weights_offset + k * 2)) / 65535
			}
			s.joints[v], s.weights[v] = strongest_four(j, w)
		}
	}
	s.indices = read_indices(index_value.bytes, int(as_int(index_count_value)), count, primitive == 4 ? .Strip : primitive == 3 ? .Triangles : .None)
	return
}

@(private)
Topology :: enum u8 {
	None,
	Triangles,
	Strip,
	Fan,
}

// Triangles from an index buffer (16 or 32 bits a index, told apart by its
// size), or from the vertices in order; wound counter-clockwise.
@(private)
read_indices :: proc(data: []byte, index_count, vertex_count: int, topology: Topology) -> []u32 {
	if topology == .None {
		return nil
	}
	list: []u32
	if index_count > 0 && len(data) > 0 {
		width := len(data) / index_count
		if width != 2 && width != 4 {
			width = vertex_count > 65536 ? 4 : 2
		}
		n := min(index_count, len(data) / width)
		list = make([]u32, n, context.temp_allocator)
		for k in 0 ..< n {
			list[k] = width == 2 ? u32(le16(data, k * 2)) : le32(data, k * 4)
		}
	} else {
		list = make([]u32, vertex_count, context.temp_allocator)
		for k in 0 ..< vertex_count {
			list[k] = u32(k)
		}
	}
	out := make([dynamic]u32, 0, len(list))
	add :: proc(out: ^[dynamic]u32, a, b, c: u32, vertex_count: int) {
		if int(a) >= vertex_count || int(b) >= vertex_count || int(c) >= vertex_count || a == b || b == c || a == c {
			return
		}
		// Godot's clockwise front faces, turned counter-clockwise.
		append(out, a, c, b)
	}
	switch topology {
	case .Triangles:
		for k := 0; k + 2 < len(list); k += 3 {
			add(&out, list[k], list[k + 1], list[k + 2], vertex_count)
		}
	case .Strip:
		for k := 0; k + 2 < len(list); k += 1 {
			if k % 2 == 0 {
				add(&out, list[k], list[k + 1], list[k + 2], vertex_count)
			} else {
				add(&out, list[k + 1], list[k], list[k + 2], vertex_count)
			}
		}
	case .Fan:
		for k := 1; k + 1 < len(list); k += 1 {
			add(&out, list[0], list[k], list[k + 1], vertex_count)
		}
	case .None:
	}
	return out[:]
}

// The four strongest of up to eight bone weights, summing to one.
@(private)
strongest_four :: proc(joints: []u16, weights: []f32) -> (j: [4]u16, w: [4]f32) {
	for k in 0 ..< len(joints) {
		// Insert by weight.
		for slot in 0 ..< 4 {
			if weights[k] > w[slot] {
				for m := 3; m > slot; m -= 1 {
					w[m], j[m] = w[m - 1], j[m - 1]
				}
				w[slot], j[slot] = weights[k], joints[k]
				break
			}
		}
	}
	total := w[0] + w[1] + w[2] + w[3]
	if total > 0 {
		w /= total
	}
	return
}

// A Godot 3 surface dictionary (array_data with the old format flags).
@(private)
surface_3 :: proc(d: Value) -> (s: Surface, error: string) {
	format_value, _ := dict_get(d, "format")
	format := u64(as_int(format_value))
	primitive_value, _ := dict_get(d, "primitive")
	primitive := int(as_int(primitive_value))
	count_value, _ := dict_get(d, "vertex_count")
	count := int(as_int(count_value))
	data_value, _ := dict_get(d, "array_data")
	index_value, _ := dict_get(d, "array_index_data")
	index_count_value, _ := dict_get(d, "index_count")
	name_value, _ := dict_get(d, "name")
	s.material, _ = dict_get(d, "material")
	s.name = as_text(name_value)
	data := data_value.bytes
	if count <= 0 || len(data) == 0 {
		return
	}
	OLD_INDEX :: 8
	COMPRESS_BASE :: OLD_INDEX + 1
	compress :: proc(format: u64, array: uint) -> bool {return format & (u64(1) << (array + COMPRESS_BASE)) != 0}
	has :: proc(format: u64, array: uint) -> bool {return format & (u64(1) << array) != 0}
	FLAG_2D :: u64(1) << (OLD_INDEX + COMPRESS_BASE + 1)
	FLAG_16_BIT_BONES :: u64(1) << (OLD_INDEX + COMPRESS_BASE + 2)
	FLAG_OCTAHEDRAL :: u64(1) << (OLD_INDEX + COMPRESS_BASE + 4)
	if format & FLAG_2D != 0 {
		return
	}
	stride := len(data) / count
	offset := 0
	s.positions = make([][3]f32, count)
	if compress(format, 0) {
		for v in 0 ..< count {
			at := v * stride
			s.positions[v] = {half(le16(data, at)), half(le16(data, at + 2)), half(le16(data, at + 4))}
		}
		offset += 8
	} else {
		for v in 0 ..< count {
			at := v * stride
			s.positions[v] = {lef32(data, at), lef32(data, at + 4), lef32(data, at + 8)}
		}
		offset += 12
	}
	octahedral := format & FLAG_OCTAHEDRAL != 0
	if has(format, 1) {
		s.normals = make([][3]f32, count)
		if octahedral {
			bytes8 := compress(format, 1) && has(format, 2) && compress(format, 2)
			for v in 0 ..< count {
				at := v * stride + offset
				x, y: f32
				if bytes8 {
					x, y = f32(i8(data[at])) / 127, f32(i8(data[at + 1])) / 127
				} else {
					x, y = f32(i16(le16(data, at))) / 32767, f32(i16(le16(data, at + 2))) / 32767
				}
				s.normals[v] = octahedron_decode(x * 0.5 + 0.5, y * 0.5 + 0.5)
			}
			offset += bytes8 ? 2 : 4
		} else if compress(format, 1) {
			for v in 0 ..< count {
				at := v * stride + offset
				s.normals[v] = {f32(i8(data[at])), f32(i8(data[at + 1])), f32(i8(data[at + 2]))} / 127
			}
			offset += 4
		} else {
			for v in 0 ..< count {
				at := v * stride + offset
				s.normals[v] = {lef32(data, at), lef32(data, at + 4), lef32(data, at + 8)}
			}
			offset += 12
		}
	}
	if has(format, 2) {
		if octahedral {
			offset += compress(format, 2) ? 2 : 4
		} else {
			offset += compress(format, 2) ? 4 : 16
		}
	}
	if has(format, 3) {
		s.colors = make([][4]f32, count)
		if compress(format, 3) {
			for v in 0 ..< count {
				at := v * stride + offset
				s.colors[v] = {f32(data[at]), f32(data[at + 1]), f32(data[at + 2]), f32(data[at + 3])} / 255
			}
			offset += 4
		} else {
			for v in 0 ..< count {
				at := v * stride + offset
				s.colors[v] = {lef32(data, at), lef32(data, at + 4), lef32(data, at + 8), lef32(data, at + 12)}
			}
			offset += 16
		}
	}
	if has(format, 4) {
		s.uvs = make([][2]f32, count)
		if compress(format, 4) {
			for v in 0 ..< count {
				at := v * stride + offset
				s.uvs[v] = {half(le16(data, at)), half(le16(data, at + 2))}
			}
			offset += 4
		} else {
			for v in 0 ..< count {
				at := v * stride + offset
				s.uvs[v] = {lef32(data, at), lef32(data, at + 4)}
			}
			offset += 8
		}
	}
	if has(format, 5) {
		offset += compress(format, 5) ? 4 : 8
	}
	if has(format, 6) && has(format, 7) {
		s.joints = make([][4]u16, count)
		s.weights = make([][4]f32, count)
		bones_offset := offset
		offset += format & FLAG_16_BIT_BONES != 0 ? 8 : 4
		weights_offset := offset
		for v in 0 ..< count {
			at := v * stride
			j: [4]u16
			w: [4]f32
			for k in 0 ..< 4 {
				if format & FLAG_16_BIT_BONES != 0 {
					j[k] = le16(data, at + bones_offset + k * 2)
				} else {
					j[k] = u16(data[at + bones_offset + k])
				}
				if compress(format, 7) {
					w[k] = f32(le16(data, at + weights_offset + k * 2)) / 65535
				} else {
					w[k] = lef32(data, at + weights_offset + k * 4)
				}
			}
			s.joints[v], s.weights[v] = strongest_four(j[:], w[:])
		}
	}
	topology := Topology.None
	switch primitive {
	case 4:
		topology = .Triangles
	case 5:
		topology = .Strip
	case 6:
		topology = .Fan
	}
	s.indices = read_indices(index_value.bytes, int(as_int(index_count_value)), count, topology)
	return
}

// ---- primitive meshes ------------------------------------------------------------------------

@(private)
Builder :: struct {
	positions: [dynamic][3]f32,
	normals:   [dynamic][3]f32,
	uvs:       [dynamic][2]f32,
	// As Godot lists them: clockwise.
	indices:   [dynamic]u32,
}

@(private)
point :: proc(b: ^Builder, p, n: [3]f32, uv: [2]f32) {
	append(&b.positions, p)
	append(&b.normals, n)
	append(&b.uvs, uv)
}

@(private)
quad :: proc(b: ^Builder, prevrow, thisrow, i: int, step: int, odd: int) {
	// Two triangles between row prevrow and thisrow at column i, as Godot's
	// primitives index them (step 2 when two faces share the rows).
	i2 := i * step + odd
	append(&b.indices, u32(prevrow + i2 - step), u32(prevrow + i2), u32(thisrow + i2 - step))
	append(&b.indices, u32(prevrow + i2), u32(thisrow + i2), u32(thisrow + i2 - step))
}

@(private)
primitive :: proc(res: Resource, major: int) -> (s: Surface) {
	b := Builder{}
	old := major < 4
	props := res.props
	TAU :: math.TAU
	switch res.type {
	case "BoxMesh":
		size := vec3_of(props, "size", old ? {2, 2, 2} : {1, 1, 1})
		sw := int_of(props, "subdivide_width", 0)
		sh := int_of(props, "subdivide_height", 0)
		sd := int_of(props, "subdivide_depth", 0)
		box_faces(&b, size, sw, sh, sd)
	case "PrismMesh":
		size := vec3_of(props, "size", old ? {2, 2, 2} : {1, 1, 1})
		ltr := f32_of(props, "left_to_right", 0.5)
		prism(&b, size, ltr)
	case "PlaneMesh", "QuadMesh":
		quad_mesh := res.type == "QuadMesh"
		size := vec2(get_value(props, "size"), quad_mesh ? {1, 1} : {2, 2})
		sw := int_of(props, "subdivide_width", 0)
		sd := int_of(props, "subdivide_depth", 0)
		orientation := int_of(props, "orientation", quad_mesh ? 2 : 1)
		offset := vec3_of(props, "center_offset", {})
		if old && quad_mesh {
			orientation = 2
		}
		start := size * -0.5
		normal := orientation == 0 ? [3]f32{1, 0, 0} : orientation == 2 ? [3]f32{0, 0, 1} : [3]f32{0, 1, 0}
		thisrow, prevrow := 0, 0
		z := start.y
		for j in 0 ..= sd + 1 {
			x := start.x
			for i in 0 ..= sw + 1 {
				u := f32(i) / f32(sw + 1)
				v := f32(j) / f32(sd + 1)
				p: [3]f32
				switch orientation {
				case 0:
					p = {0, z, x}
				case 2:
					p = {-x, z, 0}
				case:
					p = {-x, 0, -z}
				}
				point(&b, p + offset, normal, {1 - u, 1 - v})
				if i > 0 && j > 0 {
					append(&b.indices, u32(prevrow + i - 1), u32(prevrow + i), u32(thisrow + i - 1))
					append(&b.indices, u32(prevrow + i), u32(thisrow + i), u32(thisrow + i - 1))
				}
				x += size.x / f32(sw + 1)
			}
			z += size.y / f32(sd + 1)
			prevrow = thisrow
			thisrow = len(b.positions)
		}
	case "SphereMesh":
		radius := f32_of(props, "radius", old ? 1 : 0.5)
		height := f32_of(props, "height", old ? 2 : 1)
		segments := max(int_of(props, "radial_segments", 64), 4)
		rings := max(int_of(props, "rings", 32), 1)
		hemisphere := bool_of(props, "is_hemisphere", false)
		scale := height / radius * (hemisphere ? 1 : 0.5)
		thisrow, prevrow := 0, 0
		for j in 0 ..= rings + 1 {
			v := f32(j) / f32(rings + 1)
			w, y: f32
			if j == rings + 1 {
				w, y = 0, -1
			} else {
				w, y = math.sin(math.PI * v), math.cos(math.PI * v)
			}
			for i in 0 ..= segments {
				u := f32(i) / f32(segments)
				x, z: f32 = 0, 1
				if i != segments {
					x, z = math.sin(u * TAU), math.cos(u * TAU)
				}
				if hemisphere && y < 0 {
					point(&b, {x * radius * w, 0, z * radius * w}, {0, -1, 0}, {u, v})
				} else {
					n := [3]f32{x * w * scale, y, z * w * scale}
					point(&b, [3]f32{x * w, y * scale, z * w} * radius, normalize(n), {u, v})
				}
				if i > 0 && j > 0 {
					append(&b.indices, u32(prevrow + i - 1), u32(prevrow + i), u32(thisrow + i - 1))
					append(&b.indices, u32(prevrow + i), u32(thisrow + i), u32(thisrow + i - 1))
				}
			}
			prevrow = thisrow
			thisrow = len(b.positions)
		}
	case "CylinderMesh":
		top := f32_of(props, "top_radius", old ? 1 : 0.5)
		bottom := f32_of(props, "bottom_radius", old ? 1 : 0.5)
		height := f32_of(props, "height", 2)
		segments := max(int_of(props, "radial_segments", 64), 4)
		rings := max(int_of(props, "rings", 4), 0)
		side_y := (bottom - top) / height
		thisrow, prevrow := 0, 0
		for j in 0 ..= rings + 1 {
			v := f32(j) / f32(rings + 1)
			radius := top + (bottom - top) * v
			y := height * 0.5 - height * v
			for i in 0 ..= segments {
				u := f32(i) / f32(segments)
				x, z: f32 = 0, 1
				if i != segments {
					x, z = math.sin(u * TAU), math.cos(u * TAU)
				}
				point(&b, {x * radius, y, z * radius}, normalize({x, side_y, z}), {u, v * 0.5})
				if i > 0 && j > 0 {
					append(&b.indices, u32(prevrow + i - 1), u32(prevrow + i), u32(thisrow + i - 1))
					append(&b.indices, u32(prevrow + i), u32(thisrow + i), u32(thisrow + i - 1))
				}
			}
			prevrow = thisrow
			thisrow = len(b.positions)
		}
		for cap in 0 ..< 2 {
			is_top := cap == 0
			radius := is_top ? top : bottom
			if radius <= 0 || !bool_of(props, is_top ? "cap_top" : "cap_bottom", true) {
				continue
			}
			y := height * (is_top ? 0.5 : -0.5)
			n := [3]f32{0, is_top ? 1 : -1, 0}
			center := len(b.positions)
			point(&b, {0, y, 0}, n, is_top ? {0.25, 0.75} : {0.75, 0.75})
			for i in 0 ..= segments {
				r := f32(i) / f32(segments)
				x, z: f32 = 0, 1
				if i != segments {
					x, z = math.sin(r * TAU), math.cos(r * TAU)
				}
				uv := is_top ? [2]f32{(x + 1) * 0.25, 0.5 + (z + 1) * 0.25} : [2]f32{0.5 + (x + 1) * 0.25, 1 - (z + 1) * 0.25}
				point(&b, {x * radius, y, z * radius}, n, uv)
				last := len(b.positions)
				if i > 0 {
					if is_top {
						append(&b.indices, u32(center), u32(last - 1), u32(last - 2))
					} else {
						append(&b.indices, u32(center), u32(last - 2), u32(last - 1))
					}
				}
			}
		}
	case "CapsuleMesh":
		radius := f32_of(props, "radius", old ? 1 : 0.5)
		height := f32_of(props, "height", 2)
		if old {
			height = f32_of(props, "mid_height", 1) + 2 * radius
		}
		segments := max(int_of(props, "radial_segments", 64), 4)
		rings := max(int_of(props, "rings", 8), 0)
		third :: f32(1) / 3
		for part in 0 ..< 3 {
			thisrow := len(b.positions)
			prevrow := 0
			for j in 0 ..= rings + 1 {
				v := f32(j) / f32(rings + 1)
				w, y: f32
				switch part {
				case 0:
					if j == rings + 1 {
						w, y = 1, 0
					} else {
						w, y = math.sin(0.5 * math.PI * v), math.cos(0.5 * math.PI * v)
					}
				case 1:
					w, y = 1, (0.5 * height - radius) - (height - 2 * radius) * v
				case 2:
					if j == rings + 1 {
						w, y = 0, -1
					} else {
						w, y = math.cos(0.5 * math.PI * v), -math.sin(0.5 * math.PI * v)
					}
				}
				for i in 0 ..= segments {
					u := f32(i) / f32(segments)
					x, z: f32 = 0, 1
					if i != segments {
						x, z = -math.sin(u * TAU), math.cos(u * TAU)
					}
					switch part {
					case 0:
						p := [3]f32{x * w, y, -z * w}
						point(&b, p * radius + {0, 0.5 * height - radius, 0}, p, {u, v * third})
					case 1:
						point(&b, {x * radius, y, -z * radius}, {x, 0, -z}, {u, third + v * third})
					case 2:
						p := [3]f32{x * w, y, -z * w}
						point(&b, p * radius + {0, -0.5 * height + radius, 0}, p, {u, 2 * third + v * third})
					}
					if i > 0 && j > 0 {
						append(&b.indices, u32(prevrow + i - 1), u32(prevrow + i), u32(thisrow + i - 1))
						append(&b.indices, u32(prevrow + i), u32(thisrow + i), u32(thisrow + i - 1))
					}
				}
				prevrow = thisrow
				thisrow = len(b.positions)
			}
		}
		if old {
			// 3.x's capsule lies along Z.
			for &p in b.positions {
				p = {p.x, -p.z, p.y}
			}
			for &n in b.normals {
				n = {n.x, -n.z, n.y}
			}
		}
	case "TorusMesh":
		inner := f32_of(props, "inner_radius", 0.5)
		outer := f32_of(props, "outer_radius", 1)
		rings := max(int_of(props, "rings", 64), 3)
		segments := max(int_of(props, "ring_segments", 32), 3)
		lo, hi := min(inner, outer), max(inner, outer)
		radius := (hi - lo) * 0.5
		for i in 0 ..= rings {
			prevrow := (i - 1) * (segments + 1)
			thisrow := i * (segments + 1)
			inci := f32(i) / f32(rings)
			angi := inci * TAU
			ni := i == rings ? [2]f32{0, -1} : [2]f32{-math.sin(angi), -math.cos(angi)}
			for j in 0 ..= segments {
				incj := f32(j) / f32(segments)
				angj := incj * TAU
				nj := j == segments ? [2]f32{-1, 0} : [2]f32{-math.cos(angj), math.sin(angj)}
				nk := nj * radius + {lo + radius, 0}
				point(&b, {ni.x * nk.x, nk.y, ni.y * nk.x}, {ni.x * nj.x, nj.y, ni.y * nj.x}, {inci, incj})
				if i > 0 && j > 0 {
					append(&b.indices, u32(thisrow + j - 1), u32(prevrow + j), u32(prevrow + j - 1))
					append(&b.indices, u32(thisrow + j - 1), u32(thisrow + j), u32(prevrow + j))
				}
			}
		}
	}
	s.positions = b.positions[:]
	s.normals = b.normals[:]
	s.uvs = b.uvs[:]
	out := make([]u32, len(b.indices))
	for k := 0; k + 2 < len(b.indices); k += 3 {
		out[k], out[k + 1], out[k + 2] = b.indices[k], b.indices[k + 2], b.indices[k + 1]
	}
	s.indices = out
	return
}

@(private)
get_value :: proc(props: []Prop, name: string) -> Value {
	v, _ := get(props, name)
	return v
}

@(private)
normalize :: proc(v: [3]f32) -> [3]f32 {
	l := math.sqrt(v.x * v.x + v.y * v.y + v.z * v.z)
	return l > 0 ? v / l : v
}

// BoxMesh's six faces in its 3 x 2 texture layout.
@(private)
box_faces :: proc(b: ^Builder, size: [3]f32, sw, sh, sd: int) {
	third :: f32(1) / 3
	start := size * -0.5
	// Front and back.
	{
		y := start.y
		thisrow, prevrow := len(b.positions), 0
		for j in 0 ..= sh + 1 {
			v := f32(j) / (2 * f32(sh + 1))
			x := start.x
			for i in 0 ..= sw + 1 {
				u := f32(i) / (3 * f32(sw + 1))
				point(b, {x, -y, -start.z}, {0, 0, 1}, {u, v})
				point(b, {-x, -y, start.z}, {0, 0, -1}, {2 * third + u, v})
				if i > 0 && j > 0 {
					quad(b, prevrow, thisrow, i, 2, 0)
					quad(b, prevrow, thisrow, i, 2, 1)
				}
				x += size.x / f32(sw + 1)
			}
			y += size.y / f32(sh + 1)
			prevrow = thisrow
			thisrow = len(b.positions)
		}
	}
	// Right and left.
	{
		y := start.y
		thisrow, prevrow := len(b.positions), 0
		for j in 0 ..= sh + 1 {
			v := f32(j) / (2 * f32(sh + 1))
			z := start.z
			for i in 0 ..= sd + 1 {
				u := f32(i) / (3 * f32(sd + 1))
				point(b, {-start.x, -y, -z}, {1, 0, 0}, {third + u, v})
				point(b, {start.x, -y, z}, {-1, 0, 0}, {u, 0.5 + v})
				if i > 0 && j > 0 {
					quad(b, prevrow, thisrow, i, 2, 0)
					quad(b, prevrow, thisrow, i, 2, 1)
				}
				z += size.z / f32(sd + 1)
			}
			y += size.y / f32(sh + 1)
			prevrow = thisrow
			thisrow = len(b.positions)
		}
	}
	// Top and bottom.
	{
		z := start.z
		thisrow, prevrow := len(b.positions), 0
		for j in 0 ..= sd + 1 {
			v := f32(j) / (2 * f32(sd + 1))
			x := start.x
			for i in 0 ..= sw + 1 {
				u := f32(i) / (3 * f32(sw + 1))
				point(b, {-x, -start.y, -z}, {0, 1, 0}, {third + u, 0.5 + v})
				point(b, {x, start.y, -z}, {0, -1, 0}, {2 * third + u, 0.5 + v})
				if i > 0 && j > 0 {
					quad(b, prevrow, thisrow, i, 2, 0)
					quad(b, prevrow, thisrow, i, 2, 1)
				}
				x += size.x / f32(sw + 1)
			}
			z += size.z / f32(sd + 1)
			prevrow = thisrow
			thisrow = len(b.positions)
		}
	}
}

// PrismMesh without subdivisions: two triangles, two slanted sides and a
// bottom, in BoxMesh's texture layout.
@(private)
prism :: proc(b: ^Builder, size: [3]f32, ltr: f32) {
	h := size * 0.5
	apex_x := -h.x + size.x * ltr
	third :: f32(1) / 3
	tri :: proc(b: ^Builder, p0, p1, p2: [3]f32, uv0, uv1, uv2: [2]f32) {
		// Counter-clockwise from outside; listed clockwise as Godot does.
		e1, e2 := p1 - p0, p2 - p0
		n := normalize({e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x})
		base := u32(len(b.positions))
		point(b, p0, n, uv0)
		point(b, p1, n, uv1)
		point(b, p2, n, uv2)
		append(&b.indices, base, base + 2, base + 1)
	}
	top_f := [3]f32{apex_x, h.y, h.z}
	top_b := [3]f32{apex_x, h.y, -h.z}
	bl_f, br_f := [3]f32{-h.x, -h.y, h.z}, [3]f32{h.x, -h.y, h.z}
	bl_b, br_b := [3]f32{-h.x, -h.y, -h.z}, [3]f32{h.x, -h.y, -h.z}
	tri(b, bl_f, br_f, top_f, {0, 0.5}, {third, 0.5}, {third * ltr, 0})
	tri(b, br_b, bl_b, top_b, {2 * third, 0.5}, {1, 0.5}, {2 * third + third * (1 - ltr), 0})
	tri(b, br_f, br_b, top_b, {third, 0.5}, {2 * third, 0.5}, {2 * third, 0})
	tri(b, br_f, top_b, top_f, {third, 0.5}, {2 * third, 0}, {third, 0})
	tri(b, bl_b, bl_f, top_f, {0, 1}, {third, 1}, {third, 0.5})
	tri(b, bl_b, top_f, top_b, {0, 1}, {third, 0.5}, {0, 0.5})
	tri(b, bl_f, bl_b, br_b, {2 * third, 0.5}, {2 * third, 1}, {1, 1})
	tri(b, bl_f, br_b, br_f, {2 * third, 0.5}, {1, 1}, {1, 0.5})
}
