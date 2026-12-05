package unity

import "core:encoding/endian"
import "core:math"

import "../model"

// A Mesh asset as Unity serializes it in YAML (an exported game's
// Assets/Mesh/*.asset, or a project's .asset/.mesh): vertex streams in a hex
// dump laid out by m_Channels, a hex index buffer and its submeshes. Read
// the way AssetStudio's and UnityPy's MeshHelper read the binary form. The
// result stays in Unity's space: left-handed, Y up, metres, v up.
Unity_Mesh :: struct {
	mesh:        model.Mesh,
	// The second UV set (lightmaps), empty when there is none.
	uv1:         [][2]f32,
	// Inverse bind matrices per bone, as the SkinnedMeshRenderer's m_Bones
	// list them.
	bind_poses:  []matrix[4, 4]f32,
	bone_hashes: []u32,
	root_hash:   u32,
	submeshes:   int,
	center:      [3]f32,
	extent:      [3]f32,
}

// Unity's project version as major, minor (2019, 4); 0 when unknown, read
// as the newest layout.
Version :: [2]int

read_mesh :: proc(body: ^Node, version: Version, allocator := context.allocator) -> (out: Unity_Mesh, error: string) {
	context.allocator = allocator
	out.mesh.name = text_of(body, "m_Name")
	vertex_data := get(body, "m_VertexData")
	count := int_of(vertex_data, "m_VertexCount")
	if count == 0 {
		if int_of(body, "m_MeshCompression") != 0 {
			return out, "the mesh is compressed (m_CompressedMesh), which is not read"
		}
		return out, "the mesh has no vertices"
	}
	data := hex_bytes(text_of(vertex_data, "_typelessdata"), context.temp_allocator)
	channels := items_of(vertex_data, "m_Channels")
	Channel :: struct {
		stream, offset, format, dimension: int,
	}
	chans := make([]Channel, len(channels), context.temp_allocator)
	streams := 0
	for c, i in channels {
		chans[i] = {int_of(c, "stream"), int_of(c, "offset"), int_of(c, "format"), int_of(c, "dimension") & 0xf}
		if chans[i].dimension > 0 {
			streams = max(streams, chans[i].stream + 1)
		}
	}
	modern := len(chans) >= 14 || version[0] >= 2019
	old_formats := version[0] != 0 && version[0] < 2017
	format_size :: proc(format: int, modern, old: bool) -> int {
		if modern {
			switch format {
			case 0, 10, 11:
				return 4
			case 1, 4, 5, 8, 9:
				return 2
			}
			return 1
		}
		if old {
			switch format {
			case 0, 4:
				return 4
			case 1:
				return 2
			}
			return 1
		}
		switch format {
		case 0, 11, 12:
			return 4
		case 1, 5, 6, 9, 10:
			return 2
		}
		return 1
	}
	// Each stream follows the last, its size rounded up to 16 bytes.
	stream_offset := make([]int, max(streams, 1), context.temp_allocator)
	stride := make([]int, max(streams, 1), context.temp_allocator)
	for c in chans {
		if c.dimension > 0 {
			stride[c.stream] = max(stride[c.stream], c.offset + c.dimension * format_size(c.format, modern, old_formats))
		}
	}
	at := 0
	for s in 0 ..< streams {
		stream_offset[s] = at
		at += stride[s] * count
		at = (at + 15) &~ 15
	}
	// Reads component k of channel c at vertex v as a float (normalized
	// formats scaled to 0..1 or -1..1).
	read :: proc(data: []byte, c: Channel, base, k: int, modern, old: bool) -> f32 {
		at := base + c.offset
		if modern {
			switch c.format {
			case 0:
				return value_f32(data, at + 4 * k)
			case 1:
				return value_f16(data, at + 2 * k)
			case 2:
				return f32(byte_at(data, at + k)) / 255
			case 3:
				return max(f32(i8(byte_at(data, at + k))) / 127, -1)
			case 4:
				return f32(value_u16(data, at + 2 * k)) / 65535
			case 5:
				return max(f32(i16(value_u16(data, at + 2 * k))) / 32767, -1)
			case 6:
				return f32(byte_at(data, at + k))
			case 7:
				return f32(i8(byte_at(data, at + k)))
			case 8:
				return f32(value_u16(data, at + 2 * k))
			case 9:
				return f32(i16(value_u16(data, at + 2 * k)))
			case 10:
				return f32(value_u32(data, at + 4 * k))
			case 11:
				return f32(i32(value_u32(data, at + 4 * k)))
			}
			return 0
		}
		if old {
			switch c.format {
			case 0:
				return value_f32(data, at + 4 * k)
			case 1:
				return value_f16(data, at + 2 * k)
			case 2:
				return f32(byte_at(data, at + k)) / 255
			case 3:
				return f32(byte_at(data, at + k))
			case 4:
				return f32(value_u32(data, at + 4 * k))
			}
			return 0
		}
		switch c.format {
		case 0:
			return value_f32(data, at + 4 * k)
		case 1:
			return value_f16(data, at + 2 * k)
		case 2, 3:
			return f32(byte_at(data, at + k)) / 255
		case 4:
			return max(f32(i8(byte_at(data, at + k))) / 127, -1)
		case 5:
			return f32(value_u16(data, at + 2 * k)) / 65535
		case 6:
			return max(f32(i16(value_u16(data, at + 2 * k))) / 32767, -1)
		case 7:
			return f32(byte_at(data, at + k))
		case 8:
			return f32(i8(byte_at(data, at + k)))
		case 9:
			return f32(value_u16(data, at + 2 * k))
		case 10:
			return f32(i16(value_u16(data, at + 2 * k)))
		case 11:
			return f32(value_u32(data, at + 4 * k))
		case 12:
			return f32(i32(value_u32(data, at + 4 * k)))
		}
		return 0
	}
	// Channel slots by meaning in either layout.
	POSITION, NORMAL, COLOR, UV0, UV1, WEIGHT, INDEX := 0, 1, 3, 4, 5, 12, 13
	if !modern {
		POSITION, NORMAL, COLOR, UV0, UV1, WEIGHT, INDEX = 0, 1, 2, 3, 4, -1, -1
	}
	has :: proc(chans: []Channel, i: int) -> bool {
		return i >= 0 && i < len(chans) && chans[i].dimension > 0
	}
	if !has(chans, POSITION) {
		return out, "the mesh has no positions"
	}
	base_of :: proc(c: Channel, stream_offset, stride: []int, v: int) -> int {
		return stream_offset[c.stream] + v * stride[c.stream]
	}
	m := &out.mesh
	m.positions = make([][3]f32, count)
	{
		c := chans[POSITION]
		for v in 0 ..< count {
			b := base_of(c, stream_offset, stride, v)
			for k in 0 ..< min(c.dimension, 3) {
				m.positions[v][k] = read(data, c, b, k, modern, old_formats)
			}
		}
	}
	if has(chans, NORMAL) {
		c := chans[NORMAL]
		m.normals = make([][3]f32, count)
		for v in 0 ..< count {
			b := base_of(c, stream_offset, stride, v)
			for k in 0 ..< min(c.dimension, 3) {
				m.normals[v][k] = read(data, c, b, k, modern, old_formats)
			}
		}
	}
	read_uv :: proc(data: []byte, c: Channel, stream_offset, stride: []int, count: int, modern, old: bool) -> [][2]f32 {
		uvs := make([][2]f32, count)
		for v in 0 ..< count {
			b := stream_offset[c.stream] + v * stride[c.stream]
			for k in 0 ..< min(c.dimension, 2) {
				uvs[v][k] = read(data, c, b, k, modern, old)
			}
		}
		return uvs
	}
	if has(chans, UV0) {
		m.uvs = read_uv(data, chans[UV0], stream_offset, stride, count, modern, old_formats)
	}
	if has(chans, UV1) {
		out.uv1 = read_uv(data, chans[UV1], stream_offset, stride, count, modern, old_formats)
	}
	if has(chans, COLOR) {
		c := chans[COLOR]
		m.colors = make([][4]f32, count)
		for v in 0 ..< count {
			b := base_of(c, stream_offset, stride, v)
			m.colors[v] = {1, 1, 1, 1}
			for k in 0 ..< min(c.dimension, 4) {
				m.colors[v][k] = read(data, c, b, k, modern, old_formats)
			}
			// Unity's colours are sRGB; the model keeps linear.
			for k in 0 ..< 3 {
				m.colors[v][k] = srgb_to_linear(m.colors[v][k])
			}
		}
	}
	// Skin: vertex channels from 2019, m_Skin before.
	if has(chans, INDEX) {
		ci := chans[INDEX]
		m.joints = make([][4]u16, count)
		m.weights = make([][4]f32, count)
		cw, weighted := Channel{}, has(chans, WEIGHT)
		if weighted {
			cw = chans[WEIGHT]
		}
		for v in 0 ..< count {
			bi := base_of(ci, stream_offset, stride, v)
			n := min(ci.dimension, 4)
			total: f32 = 0
			for k in 0 ..< n {
				m.joints[v][k] = u16(read(data, ci, bi, k, modern, old_formats))
				if weighted && k < cw.dimension {
					m.weights[v][k] = read(data, cw, base_of(cw, stream_offset, stride, v), k, modern, old_formats)
				}
				total += m.weights[v][k]
			}
			// Fewer weights than bones: the last takes what is left.
			if weighted && cw.dimension < n {
				m.weights[v][cw.dimension] = max(1 - total, 0)
			} else if !weighted {
				m.weights[v][0] = 1
			}
		}
	} else if skin := items_of(body, "m_Skin"); len(skin) == count {
		m.joints = make([][4]u16, count)
		m.weights = make([][4]f32, count)
		for s, v in skin {
			for k in 0 ..< 4 {
				m.weights[v][k] = as_f32(get(s, weight_keys[k]))
				m.joints[v][k] = u16(as_int(get(s, index_keys[k])))
			}
		}
	}
	// Indices: 16 or 32 bits, submeshes by byte offset.
	index_data := hex_bytes(text_of(body, "m_IndexBuffer"), context.temp_allocator)
	wide := int_of(body, "m_IndexFormat") == 1 || (version[0] != 0 && version[0] < 2017 && int_of(body, "m_Use16BitIndices", 1) == 0)
	size := wide ? 4 : 2
	indices := make([dynamic]u32, 0, len(index_data) / size)
	parts := make([dynamic]model.Mesh_Part)
	for sub, i in items_of(body, "m_SubMeshes") {
		first := int_of(sub, "firstByte") / size
		n := int_of(sub, "indexCount")
		base_vertex := int_of(sub, "baseVertex")
		topology := int_of(sub, "topology")
		start := len(indices)
		switch topology {
		case 0:
			for k in 0 ..< n - n % 3 {
				append(&indices, index_at(index_data, first + k, wide) + u32(base_vertex))
			}
		case 2:
			// Quads, as two triangles each.
			for q := 0; q + 3 < n; q += 4 {
				a := index_at(index_data, first + q, wide) + u32(base_vertex)
				b := index_at(index_data, first + q + 1, wide) + u32(base_vertex)
				c := index_at(index_data, first + q + 2, wide) + u32(base_vertex)
				d := index_at(index_data, first + q + 3, wide) + u32(base_vertex)
				append(&indices, a, b, c, a, c, d)
			}
		case:
			// Lines and points draw no surface.
			continue
		}
		for k in start ..< len(indices) {
			if int(indices[k]) >= count {
				indices[k] = 0
			}
		}
		append(&parts, model.Mesh_Part{first = start, count = len(indices) - start, material = i})
		out.submeshes = i + 1
	}
	m.indices = indices[:]
	m.parts = parts[:]
	if out.submeshes == 0 {
		out.submeshes = len(items_of(body, "m_SubMeshes"))
	}

	poses := items_of(body, "m_BindPose")
	out.bind_poses = make([]matrix[4, 4]f32, len(poses))
	for p, i in poses {
		mtx: matrix[4, 4]f32
		for r in 0 ..< 4 {
			for c in 0 ..< 4 {
				mtx[r, c] = f32_of(p, MATRIX_KEYS[r * 4 + c])
			}
		}
		out.bind_poses[i] = mtx
	}
	hashes := get(body, "m_BoneNameHashes")
	if hashes != nil && hashes.kind == .Seq {
		out.bone_hashes = make([]u32, len(hashes.items))
		for h, i in hashes.items {
			out.bone_hashes[i] = u32(as_i64(h))
		}
	} else if hashes != nil && hashes.kind == .Scalar {
		// Written as a hex dump of u32s by newer versions.
		raw := hex_bytes(hashes.text, context.temp_allocator)
		out.bone_hashes = make([]u32, len(raw) / 4)
		for i in 0 ..< len(out.bone_hashes) {
			out.bone_hashes[i] = value_u32(raw, i * 4)
		}
	}
	out.root_hash = u32(as_i64(get(body, "m_RootBoneNameHash")))
	aabb := get(body, "m_LocalAABB")
	out.center = vec3_of(aabb, "m_Center")
	out.extent = vec3_of(aabb, "m_Extent")
	return out, ""
}

@(private = "file")
weight_keys := [4]string{"weight[0]", "weight[1]", "weight[2]", "weight[3]"}
@(private = "file")
index_keys := [4]string{"boneIndex[0]", "boneIndex[1]", "boneIndex[2]", "boneIndex[3]"}

// e00, e01, ... : row r, column c.
MATRIX_KEYS := [16]string{"e00", "e01", "e02", "e03", "e10", "e11", "e12", "e13", "e20", "e21", "e22", "e23", "e30", "e31", "e32", "e33"}

@(private = "file")
index_at :: proc(data: []byte, i: int, wide: bool) -> u32 {
	if wide {
		return value_u32(data, i * 4)
	}
	return u32(value_u16(data, i * 2))
}

@(private = "file")
byte_at :: #force_inline proc(data: []byte, at: int) -> u8 {
	return at >= 0 && at < len(data) ? data[at] : 0
}

value_u16 :: #force_inline proc(data: []byte, at: int) -> u16 {
	if at < 0 || at + 2 > len(data) {
		return 0
	}
	v, _ := endian.get_u16(data[at:], .Little)
	return v
}

value_u32 :: #force_inline proc(data: []byte, at: int) -> u32 {
	if at < 0 || at + 4 > len(data) {
		return 0
	}
	v, _ := endian.get_u32(data[at:], .Little)
	return v
}

value_f32 :: #force_inline proc(data: []byte, at: int) -> f32 {
	return transmute(f32)value_u32(data, at)
}

value_f16 :: #force_inline proc(data: []byte, at: int) -> f32 {
	return f32(transmute(f16)value_u16(data, at))
}

srgb_to_linear :: proc(c: f32) -> f32 {
	if c <= 0.04045 {
		return c / 12.92
	}
	return math.pow((c + 0.055) / 1.055, 2.4)
}

// Unity's project version from ProjectSettings/ProjectVersion.txt
// ("m_EditorVersion: 2019.4.40f1") or a header "2021.3.33f1".
parse_version :: proc(text: string) -> (v: Version) {
	s := text
	if at := index_of(s, "m_EditorVersion:"); at >= 0 {
		s = s[at + len("m_EditorVersion:"):]
	}
	part, n := 0, 0
	for c in transmute([]byte)s {
		switch c {
		case '0' ..= '9':
			n = n * 10 + int(c - '0')
		case '.':
			if part < 2 {
				v[part] = n
			}
			part += 1
			n = 0
			if part >= 2 {
				return
			}
		case ' ', '\t':
			if part == 0 && n == 0 {
				continue
			}
			v[part] = n
			return
		case:
			if part < 2 && n > 0 {
				v[part] = n
				return
			}
		}
	}
	if part < 2 {
		v[part] = n
	}
	return
}

@(private = "file")
index_of :: proc(s, sub: string) -> int {
	for i := 0; i + len(sub) <= len(s); i += 1 {
		if s[i:][:len(sub)] == sub {
			return i
		}
	}
	return -1
}
