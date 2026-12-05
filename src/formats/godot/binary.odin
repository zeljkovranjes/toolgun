package godot

import "core:compress/deflate"
import "core:encoding/endian"
import "core:fmt"
import "core:strings"

import "../zstd"

// Binary resources (RSRC, or RSCC compressed): .scn, .res, .mesh, .anim and
// the files Godot imports into .godot/imported (4.x) or .import (3.x), as
// ResourceLoaderBinary reads them. A scene's nodes come from its
// PackedScene's _bundled dictionary, as SceneState::set_bundled_scene
// reads it.

@(private)
Reader :: struct {
	data:   []byte,
	pos:    int,
	big:    bool,
	real64: bool,
	// Strings by index (property names, node names in a bundle).
	names:  []string,
	error:  string,
	// Godot 4 with named scene ids: an internal reference is an index into
	// the internal resources; before, it is the index in "local://N".
	named:  bool,
	locals: []string,
	format: u32,
}

@(private)
short :: proc(r: ^Reader, message: string) {
	if r.error == "" {
		r.error = message
	}
	r.pos = len(r.data)
}

@(private)
u32_at :: proc(r: ^Reader) -> u32 {
	if r.pos + 4 > len(r.data) {
		short(r, "the file ends early")
		return 0
	}
	v := r.big ? endian.unchecked_get_u32be(r.data[r.pos:]) : endian.unchecked_get_u32le(r.data[r.pos:])
	r.pos += 4
	return v
}

@(private)
u16_at :: proc(r: ^Reader) -> u16 {
	if r.pos + 2 > len(r.data) {
		short(r, "the file ends early")
		return 0
	}
	v := r.big ? endian.unchecked_get_u16be(r.data[r.pos:]) : endian.unchecked_get_u16le(r.data[r.pos:])
	r.pos += 2
	return v
}

@(private)
u64_at :: proc(r: ^Reader) -> u64 {
	if r.pos + 8 > len(r.data) {
		short(r, "the file ends early")
		return 0
	}
	v := r.big ? endian.unchecked_get_u64be(r.data[r.pos:]) : endian.unchecked_get_u64le(r.data[r.pos:])
	r.pos += 8
	return v
}

@(private)
f32_at :: proc(r: ^Reader) -> f32 {
	return transmute(f32)u32_at(r)
}

@(private)
f64_at :: proc(r: ^Reader) -> f64 {
	return transmute(f64)u64_at(r)
}

// A real_t: a float, or a double in a build with double precision.
@(private)
real_at :: proc(r: ^Reader) -> f64 {
	return r.real64 ? f64_at(r) : f64(f32_at(r))
}

@(private)
bytes_at :: proc(r: ^Reader, n: int) -> []byte {
	if n < 0 || r.pos + n > len(r.data) {
		short(r, "the file ends early")
		return nil
	}
	b := r.data[r.pos:][:n]
	r.pos += n
	return b
}

// A length-prefixed UTF-8 string (the length counts a trailing zero).
@(private)
string_at :: proc(r: ^Reader) -> string {
	n := int(u32_at(r))
	b := bytes_at(r, n)
	for len(b) > 0 && b[len(b) - 1] == 0 {
		b = b[:len(b) - 1]
	}
	return string(b)
}

// A name: an index into the string table, or inline with the top bit set.
@(private)
name_at :: proc(r: ^Reader) -> string {
	id := u32_at(r)
	if id & 0x8000_0000 != 0 {
		n := int(id & 0x7fff_ffff)
		b := bytes_at(r, n)
		for len(b) > 0 && b[len(b) - 1] == 0 {
			b = b[:len(b) - 1]
		}
		return string(b)
	}
	if int(id) >= len(r.names) {
		short(r, "a name is out of the string table")
		return ""
	}
	return r.names[id]
}

@(private)
reals :: proc(r: ^Reader, count: int) -> []f32 {
	if count < 0 || count > len(r.data) {
		short(r, "an array is longer than the file")
		return nil
	}
	out := make([]f32, count)
	for &v in out {
		v = f32(real_at(r))
	}
	return out
}

@(private)
variant :: proc(r: ^Reader, depth := 0) -> Value {
	if depth > 64 {
		short(r, "values nest too deep")
		return {}
	}
	type := u32_at(r)
	math :: proc(r: ^Reader, name: string, n: int, as_int := false, as_float := false) -> Value {
		nums := make([]f64, n)
		for &v in nums {
			switch {
			case as_int:
				v = f64(i32(u32_at(r)))
			case as_float:
				v = f64(f32_at(r))
			case:
				v = real_at(r)
			}
		}
		return {kind = .Math, type = name, nums = nums}
	}
	switch type {
	case 1:
		return {}
	case 2:
		return {kind = .Bool, i = i64(u32_at(r) != 0)}
	case 3:
		return {kind = .Int, i = i64(i32(u32_at(r)))}
	case 40:
		return {kind = .Int, i = i64(u64_at(r))}
	case 4:
		return {kind = .Float, f = real_at(r)}
	case 41:
		return {kind = .Float, f = f64_at(r)}
	case 5:
		return {kind = .String, s = string_at(r)}
	case 10:
		return math(r, "Vector2", 2)
	case 45:
		return math(r, "Vector2i", 2, as_int = true)
	case 11:
		return math(r, "Rect2", 4)
	case 46:
		return math(r, "Rect2i", 4, as_int = true)
	case 12:
		return math(r, "Vector3", 3)
	case 47:
		return math(r, "Vector3i", 3, as_int = true)
	case 50:
		return math(r, "Vector4", 4)
	case 51:
		return math(r, "Vector4i", 4, as_int = true)
	case 13:
		return math(r, "Plane", 4)
	case 14:
		return math(r, "Quaternion", 4)
	case 15:
		return math(r, "AABB", 6)
	case 16:
		return math(r, "Basis", 9)
	case 17:
		return math(r, "Transform3D", 12)
	case 18:
		return math(r, "Transform2D", 6)
	case 52:
		return math(r, "Projection", 16)
	case 20:
		return math(r, "Color", 4, as_float = true)
	case 44:
		return {kind = .Name, s = string_at(r)}
	case 22:
		names := int(u16_at(r))
		subs := int(u16_at(r))
		absolute := subs & 0x8000 != 0
		subs &= 0x7fff
		if r.format < 3 {
			subs += 1
		}
		b := strings.builder_make()
		if absolute {
			strings.write_byte(&b, '/')
		}
		for k in 0 ..< names {
			if k > 0 {
				strings.write_byte(&b, '/')
			}
			strings.write_string(&b, name_at(r))
		}
		for _ in 0 ..< subs {
			sub := name_at(r)
			if sub != "" {
				strings.write_byte(&b, ':')
				strings.write_string(&b, sub)
			}
		}
		return {kind = .Path, s = strings.to_string(b)}
	case 23:
		_ = u32_at(r)
		return {}
	case 24:
		switch u32_at(r) {
		case 0:
			return {}
		case 2:
			index := int(u32_at(r))
			if r.named {
				if index < len(r.locals) {
					return {kind = .Sub, s = r.locals[index]}
				}
				return {}
			}
			return {kind = .Sub, s = id_text(index)}
		case 1:
			type_name := string_at(r)
			path := string_at(r)
			return {kind = .Resource_Path, type = type_name, s = path}
		case 3:
			index := int(u32_at(r))
			return {kind = .Ext, s = id_text(index)}
		case:
			short(r, "an object reference of an unknown kind")
			return {}
		}
	case 42, 43:
		return {}
	case 25:
		short(r, "an input event in a resource")
		return {}
	case 26:
		n := int(u32_at(r) & 0x7fff_ffff)
		if n > len(r.data) {
			short(r, "a dictionary is longer than the file")
			return {}
		}
		items := make([]Value, n * 2)
		for k in 0 ..< n {
			items[k * 2] = variant(r, depth + 1)
			items[k * 2 + 1] = variant(r, depth + 1)
		}
		return {kind = .Dictionary, list = items}
	case 30:
		n := int(u32_at(r) & 0x7fff_ffff)
		if n > len(r.data) {
			short(r, "an array is longer than the file")
			return {}
		}
		items := make([]Value, n)
		for &v in items {
			v = variant(r, depth + 1)
		}
		return {kind = .Array, list = items}
	case 31:
		n := int(u32_at(r))
		b := bytes_at(r, n)
		if extra := 4 - n % 4; extra < 4 {
			r.pos += extra
		}
		return {kind = .Bytes, bytes = b}
	case 32:
		n := int(u32_at(r))
		raw := bytes_at(r, n * 4)
		out := make([]i32, len(raw) / 4)
		for &v, k in out {
			v = i32(r.big ? endian.unchecked_get_u32be(raw[k * 4:]) : endian.unchecked_get_u32le(raw[k * 4:]))
		}
		return {kind = .Ints, i32s = out}
	case 48:
		n := int(u32_at(r))
		raw := bytes_at(r, n * 8)
		out := make([]i32, len(raw) / 8)
		for &v, k in out {
			v = i32(r.big ? endian.unchecked_get_u64be(raw[k * 8:]) : endian.unchecked_get_u64le(raw[k * 8:]))
		}
		return {kind = .Ints, i32s = out}
	case 33:
		n := int(u32_at(r))
		raw := bytes_at(r, n * 4)
		out := make([]f32, len(raw) / 4)
		for &v, k in out {
			v = transmute(f32)(r.big ? endian.unchecked_get_u32be(raw[k * 4:]) : endian.unchecked_get_u32le(raw[k * 4:]))
		}
		return {kind = .Floats, type = "float", f32s = out}
	case 49:
		n := int(u32_at(r))
		raw := bytes_at(r, n * 8)
		out := make([]f64, len(raw) / 8)
		for &v, k in out {
			v = transmute(f64)(r.big ? endian.unchecked_get_u64be(raw[k * 8:]) : endian.unchecked_get_u64le(raw[k * 8:]))
		}
		return {kind = .Doubles, f64s = out}
	case 34:
		n := int(u32_at(r))
		if n > len(r.data) {
			short(r, "a string array is longer than the file")
			return {}
		}
		out := make([]string, n)
		for &s in out {
			s = string_at(r)
		}
		return {kind = .Strings, strs = out}
	case 37:
		return {kind = .Floats, type = "Vector2", f32s = reals(r, int(u32_at(r)) * 2)}
	case 35:
		return {kind = .Floats, type = "Vector3", f32s = reals(r, int(u32_at(r)) * 3)}
	case 53:
		return {kind = .Floats, type = "Vector4", f32s = reals(r, int(u32_at(r)) * 4)}
	case 36:
		n := int(u32_at(r))
		raw := bytes_at(r, n * 16)
		out := make([]f32, len(raw) / 4)
		for &v, k in out {
			v = transmute(f32)(r.big ? endian.unchecked_get_u32be(raw[k * 4:]) : endian.unchecked_get_u32le(raw[k * 4:]))
		}
		return {kind = .Floats, type = "Color", f32s = out}
	}
	short(r, "a value of an unknown type")
	return {}
}

// The bytes of an RSCC file, inflated.
@(private)
uncompress :: proc(data: []byte) -> (out: []byte, error: string) {
	r := Reader {
		data = data,
		pos  = 4,
	}
	mode := u32_at(&r)
	block := int(u32_at(&r))
	total := int(u32_at(&r))
	if block <= 0 || r.error != "" {
		return nil, "a compressed resource with no blocks"
	}
	count := total / block + 1
	sizes := make([]int, count, context.temp_allocator)
	for &s in sizes {
		s = int(u32_at(&r))
	}
	out = make([]byte, total)
	written := 0
	for size, k in sizes {
		src := bytes_at(&r, size)
		if r.error != "" {
			return nil, r.error
		}
		want := min(block, total - written)
		if want <= 0 {
			break
		}
		dst := out[written:][:want]
		switch mode {
		case 0:
			if fastlz_decompress(src, dst) != want {
				return nil, "a FastLZ block does not inflate"
			}
		case 1, 3:
			buf := make([dynamic]byte, 0, want, context.temp_allocator)
			err := mode == 1 ? deflate.decompress_zlib(&buf, src, want) : deflate.decompress_gzip_from_bytes(&buf, src)
			if err != nil || len(buf) < want {
				return nil, "a deflate block does not inflate"
			}
			copy(dst, buf[:want])
		case 2:
			n, ok := zstd.decompress(src, dst)
			if !ok || n != want {
				return nil, "a zstd block does not inflate"
			}
		case:
			return nil, "a compressed resource in Brotli, which toolgun does not read"
		}
		written += want
		_ = k
	}
	return out, ""
}

// FastLZ (levels 1 and 2), as Godot's Compression::MODE_FASTLZ writes it.
@(private)
fastlz_decompress :: proc(src, dst: []byte) -> int {
	if len(src) == 0 {
		return 0
	}
	level := int(src[0] >> 5) + 1
	ip, op := 0, 0
	ctrl := int(src[0] & 31)
	ip = 1
	for {
		if ctrl >= 32 {
			length := (ctrl >> 5) - 1
			ofs := (ctrl & 31) << 8
			ref := op - ofs - 1
			if length == 7 - 1 {
				if level == 1 {
					if ip >= len(src) {
						return -1
					}
					length += int(src[ip])
					ip += 1
				} else {
					for {
						if ip >= len(src) {
							return -1
						}
						code := int(src[ip])
						ip += 1
						length += code
						if code != 255 {
							break
						}
					}
				}
			}
			if ip >= len(src) {
				return -1
			}
			code := int(src[ip])
			ip += 1
			ref -= code
			length += 3
			if level == 2 && code == 255 && ofs == 31 << 8 {
				if ip + 1 >= len(src) {
					return -1
				}
				ofs = int(src[ip]) << 8 | int(src[ip + 1])
				ip += 2
				ref = op - ofs - 8191 - 1
			}
			if ref < 0 || op + length > len(dst) {
				return -1
			}
			for k in 0 ..< length {
				dst[op + k] = dst[ref + k]
			}
			op += length
		} else {
			ctrl += 1
			if op + ctrl > len(dst) || ip + ctrl > len(src) {
				return -1
			}
			copy(dst[op:], src[ip:][:ctrl])
			ip += ctrl
			op += ctrl
		}
		if ip >= len(src) {
			break
		}
		ctrl = int(src[ip])
		ip += 1
	}
	return op
}

// Whether data starts as a binary resource.
is_binary :: proc(data: []byte) -> bool {
	return len(data) >= 4 && (string(data[:4]) == "RSRC" || string(data[:4]) == "RSCC")
}

// The class a binary resource holds, from its header alone.
binary_type :: proc(head: []byte) -> string {
	if len(head) < 24 || string(head[:4]) != "RSRC" {
		return ""
	}
	r := Reader {
		data = head,
		pos  = 4,
	}
	r.big = u32_at(&r) != 0
	_ = u32_at(&r)
	_ = u32_at(&r)
	_ = u32_at(&r)
	_ = u32_at(&r)
	n := int(u32_at(&r))
	if r.error != "" || n <= 0 || r.pos + n > len(head) {
		return ""
	}
	return canonical_type(string(head[r.pos:][:max(n - 1, 0)]))
}

// Reads a binary resource or scene.
read_binary :: proc(file: []byte, allocator := context.allocator) -> (doc: Document, error: string) {
	context.allocator = allocator
	data := file
	// A compressed file's offsets count from after its magic, which the
	// inflated stream does not hold; RSRC is put back in front of it.
	shift := 0
	if len(data) >= 4 && string(data[:4]) == "RSCC" {
		inflated, inflate_error := uncompress(data)
		if inflate_error != "" {
			return doc, inflate_error
		}
		data = inflated
		// The inflated file goes on as an RSRC one after the header.
		shift = 4
		fixed := make([]byte, len(data) + 4)
		copy(fixed, "RSRC")
		copy(fixed[4:], data)
		data = fixed
	}
	if len(data) < 4 || string(data[:4]) != "RSRC" {
		return doc, "not a Godot binary resource"
	}
	r := Reader {
		data = data,
		pos  = 4,
	}
	r.big = u32_at(&r) != 0
	use_real64 := u32_at(&r) != 0
	major := u32_at(&r)
	_ = u32_at(&r)
	r.format = u32_at(&r)
	doc.major = int(major)
	if major < 3 {
		doc.major = 3
	}
	doc.type = canonical_type(string_at(&r))
	_ = u64_at(&r)
	uids := false
	if major >= 4 {
		flags := u32_at(&r)
		r.named = flags & 1 != 0
		uids = flags & 2 != 0
		r.real64 = flags & 4 != 0
		_ = u64_at(&r)
		if flags & 8 != 0 {
			_ = string_at(&r)
		}
		for _ in 0 ..< 11 {
			_ = u32_at(&r)
		}
	} else {
		r.real64 = use_real64
		for _ in 0 ..< 14 {
			_ = u32_at(&r)
		}
	}
	count := int(u32_at(&r))
	if count < 0 || count > len(data) {
		return doc, "a bad string table"
	}
	r.names = make([]string, count)
	for &s in r.names {
		s = string_at(&r)
	}
	ext_count := int(u32_at(&r))
	if ext_count < 0 || ext_count > len(data) {
		return doc, "a bad external resource table"
	}
	ext := make([]Ext_Resource, ext_count)
	for &e, k in ext {
		e.type = canonical_type(string_at(&r))
		e.path = string_at(&r)
		if uids {
			_ = u64_at(&r)
		}
		e.id = id_text(k)
	}
	doc.ext = ext
	int_count := int(u32_at(&r))
	if int_count <= 0 || int_count > len(data) || r.error != "" {
		return doc, r.error != "" ? r.error : "a resource with nothing in it"
	}
	paths := make([]string, int_count)
	offsets := make([]int, int_count, context.temp_allocator)
	r.locals = make([]string, int_count)
	for k in 0 ..< int_count {
		paths[k] = string_at(&r)
		offsets[k] = int(u64_at(&r))
		local := strings.trim_prefix(paths[k], "local://")
		r.locals[k] = local
	}
	subs := make([dynamic]Resource, 0, int_count)
	for k in 0 ..< int_count {
		offsets[k] += shift
		if offsets[k] < 0 || offsets[k] >= len(data) {
			return doc, "a resource offset is past the end"
		}
		r.pos = offsets[k]
		res := Resource {
			type = canonical_type(string_at(&r)),
			id   = r.locals[k],
		}
		n := int(u32_at(&r))
		if n < 0 || n > len(data) {
			return doc, "a bad property count"
		}
		props := make([]Prop, n)
		for &p in props {
			p.name = name_at(&r)
			p.value = variant(&r)
			if r.error != "" {
				return doc, fmt.aprintf("%s (%s %s, after %s)", r.error, res.type, res.id, p.name)
			}
		}
		res.props = props
		if k == int_count - 1 {
			doc.main = res
		} else {
			append(&subs, res)
		}
	}
	doc.subs = subs[:]
	if doc.type == "PackedScene" {
		if bundled, ok := get(doc.main.props, "_bundled"); ok {
			error = unbundle(&doc, bundled)
		}
	}
	return
}

// A PackedScene's _bundled dictionary as nodes.
@(private)
unbundle :: proc(doc: ^Document, bundled: Value) -> (error: string) {
	names_value, _ := dict_get(bundled, "names")
	variants_value, _ := dict_get(bundled, "variants")
	nodes_value, _ := dict_get(bundled, "nodes")
	count_value, _ := dict_get(bundled, "node_count")
	paths_value, _ := dict_get(bundled, "node_paths")
	editable_value, _ := dict_get(bundled, "editable_instances")
	names := names_value.strs
	variants := variants_value.list
	ints := nodes_value.i32s
	count := int(as_int(count_value))
	paths := make([]string, len(paths_value.list), context.temp_allocator)
	for p, k in paths_value.list {
		paths[k] = strings.trim_prefix(p.s, "./")
	}
	NAME_MASK :: (1 << 18) - 1
	FLAG_ID_IS_PATH :: 1 << 30
	FLAG_MASK :: (1 << 24) - 1
	TYPE_INSTANTIATED :: 0x7fff_ffff
	FLAG_PROP_NAME_MASK :: (1 << 30) - 1
	nodes := make([]Node, count)
	at := 0
	next :: proc(ints: []i32, at: ^int) -> int {
		if at^ >= len(ints) {
			return 0
		}
		v := int(ints[at^])
		at^ += 1
		return v
	}
	name_of :: proc(names: []string, i: int) -> string {
		return i >= 0 && i < len(names) ? names[i] : ""
	}
	for k in 0 ..< count {
		n := &nodes[k]
		parent := next(ints, &at)
		_ = next(ints, &at)
		type := next(ints, &at)
		name := next(ints, &at)
		instance := next(ints, &at)
		n.name = name_of(names, name & NAME_MASK)
		n.parent = -1
		if parent >= 0 && parent != 0x7fff_ffff {
			if parent & FLAG_ID_IS_PATH != 0 {
				index := parent & FLAG_MASK
				n.parent_path = index < len(paths) ? paths[index] : ""
				if n.parent_path == "" || n.parent_path == "." {
					n.parent_path = ""
					n.parent = 0
				}
			} else {
				n.parent = parent
			}
		}
		if type != TYPE_INSTANTIATED {
			n.type = canonical_type(name_of(names, type))
		}
		if instance >= 0 {
			index := instance & FLAG_MASK
			if index < len(variants) && instance & (1 << 30) == 0 {
				n.instance = variants[index]
			}
		}
		prop_count := next(ints, &at)
		props := make([]Prop, prop_count)
		for &p in props {
			p.name = name_of(names, next(ints, &at) & FLAG_PROP_NAME_MASK)
			v := next(ints, &at)
			if v >= 0 && v < len(variants) {
				p.value = variants[v]
			}
		}
		n.props = props
		group_count := next(ints, &at)
		groups := make([]string, group_count)
		for &g in groups {
			g = name_of(names, next(ints, &at))
		}
		n.groups = groups
	}
	if at > len(ints) {
		return "the scene's node table is cut short"
	}
	doc.nodes = nodes
	editable := make([]string, len(editable_value.list))
	for e, k in editable_value.list {
		editable[k] = e.s
	}
	doc.editable = editable
	return ""
}

// Reads a scene or resource, text or binary.
read :: proc(data: []byte, allocator := context.allocator) -> (Document, string) {
	if is_binary(data) {
		return read_binary(data, allocator)
	}
	return read_text(string(data), allocator)
}
