package unity

import "core:encoding/endian"
import "core:fmt"
import "core:strings"

// Unity's binary serialization: an editor asset kept binary (a TerrainData,
// LightingData, a project without Force Text) is a SerializedFile with its
// type trees. Each object is read by its tree into the same nodes the YAML
// reader makes, so the readers above take either: PPtrs become {fileID,
// guid} maps (the guid from the file's externals), arrays of numbers and
// typeless data a hex scalar, as Unity writes them in YAML. Ported from
// UnityPy's SerializedFile and TypeTreeHelper (AssetStudio's layout).

@(private = "file")
Tree_Node :: struct {
	type:    string,
	name:    string,
	size:    i32,
	level:   u8,
	align:   bool,
	// Index of the node after this one's subtree.
	next:    int,
}

@(private = "file")
Bin :: struct {
	data:   []byte,
	at:     int,
	big:    bool,
	failed: bool,
}

@(private = "file")
take :: proc(b: ^Bin, n: int) -> []byte {
	if n < 0 || b.at + n > len(b.data) {
		b.failed = true
		b.at = len(b.data)
		return nil
	}
	s := b.data[b.at:][:n]
	b.at += n
	return s
}

@(private = "file")
u8_ :: proc(b: ^Bin) -> u8 {
	s := take(b, 1)
	return s == nil ? 0 : s[0]
}

@(private = "file")
u16_ :: proc(b: ^Bin) -> u16 {
	s := take(b, 2)
	if s == nil {
		return 0
	}
	v, _ := b.big ? endian.get_u16(s, .Big) : endian.get_u16(s, .Little)
	return v
}

@(private = "file")
u32_ :: proc(b: ^Bin) -> u32 {
	s := take(b, 4)
	if s == nil {
		return 0
	}
	v, _ := b.big ? endian.get_u32(s, .Big) : endian.get_u32(s, .Little)
	return v
}

@(private = "file")
u64_ :: proc(b: ^Bin) -> u64 {
	s := take(b, 8)
	if s == nil {
		return 0
	}
	v, _ := b.big ? endian.get_u64(s, .Big) : endian.get_u64(s, .Little)
	return v
}

@(private = "file")
cstring_ :: proc(b: ^Bin) -> string {
	start := b.at
	for b.at < len(b.data) && b.data[b.at] != 0 {
		b.at += 1
	}
	s := string(b.data[start:b.at])
	if b.at < len(b.data) {
		b.at += 1
	}
	return s
}

@(private = "file")
align4 :: proc(b: ^Bin) {
	b.at = min(len(b.data), (b.at + 3) & ~int(3))
}

// Unity's shared type-tree strings, offsets marked by the top bit.
@(private = "file")
COMMON_STRINGS := [?]string{"AABB", "AnimationClip", "AnimationCurve", "AnimationState", "Array", "Base", "BitField", "bitset", "bool", "char", "ColorRGBA", "Component", "data", "deque", "double", "dynamic_array", "FastPropertyName", "first", "float", "Font", "GameObject", "Generic Mono", "GradientNEW", "GUID", "GUIStyle", "int", "list", "long long", "map", "Matrix4x4f", "MdFour", "MonoBehaviour", "MonoScript", "m_ByteSize", "m_Curve", "m_EditorClassIdentifier", "m_EditorHideFlags", "m_Enabled", "m_ExtensionPtr", "m_GameObject", "m_Index", "m_IsArray", "m_IsStatic", "m_MetaFlag", "m_Name", "m_ObjectHideFlags", "m_PrefabInternal", "m_PrefabParentObject", "m_Script", "m_StaticEditorFlags", "m_Type", "m_Version", "Object", "pair", "PPtr<Component>", "PPtr<GameObject>", "PPtr<Material>", "PPtr<MonoBehaviour>", "PPtr<MonoScript>", "PPtr<Object>", "PPtr<Prefab>", "PPtr<Sprite>", "PPtr<TextAsset>", "PPtr<Texture>", "PPtr<Texture2D>", "PPtr<Transform>", "Prefab", "Quaternionf", "Rectf", "RectInt", "RectOffset", "second", "set", "short", "size", "SInt16", "SInt32", "SInt64", "SInt8", "staticvector", "string", "TextAsset", "TextMesh", "Texture", "Texture2D", "Transform", "TypelessData", "UInt16", "UInt32", "UInt64", "UInt8", "unsigned int", "unsigned long long", "unsigned short", "vector", "Vector2f", "Vector3f", "Vector4f", "m_ScriptingClassIdentifier", "Gradient", "Type*", "int2_storage", "int3_storage", "BoundsInt", "m_CorrespondingSourceObject", "m_PrefabInstance", "m_PrefabAsset", "FileSize", "Hash128", "RenderingLayerMask"}

@(private = "file")
common_string :: proc(offset: u32) -> string {
	at: u32
	for s in COMMON_STRINGS {
		if at == offset {
			return s
		}
		at += u32(len(s)) + 1
	}
	return ""
}

// Whether data is a binary SerializedFile (not YAML text).
is_serialized_file :: proc(data: []byte) -> bool {
	if len(data) < 20 || strings.has_prefix(string(data[:min(len(data), 5)]), "%YAML") {
		return false
	}
	b := Bin{data = data, big = true}
	_ = u32_(&b)
	size := u32_(&b)
	version := u32_(&b)
	offset := u32_(&b)
	if version >= 22 {
		return version < 100
	}
	return version >= 9 && version < 100 && int(size) <= len(data) + 64 && offset < size
}

// Reads a binary SerializedFile with its type trees into documents. Strings
// and nodes come from allocator; data must outlive the result.
read_serialized :: proc(data: []byte, allocator := context.allocator) -> (file: Yaml_File, error: string) {
	context.allocator = allocator
	b := Bin{data = data, big = true}
	metadata_size := u32_(&b)
	_ = metadata_size
	file_size := u64(u32_(&b))
	version := u32_(&b)
	data_offset := u64(u32_(&b))
	if version < 9 {
		return {}, fmt.aprintf("serialized file version %d is too old", version)
	}
	big := u8_(&b) != 0
	_ = take(&b, 3)
	if version >= 22 {
		_ = u32_(&b)
		file_size = u64_(&b)
		data_offset = u64_(&b)
		_ = u64_(&b)
	}
	_ = file_size
	b.big = big
	_ = cstring_(&b)
	_ = u32_(&b) // target platform
	type_tree := true
	if version >= 13 {
		type_tree = u8_(&b) != 0
	}
	if !type_tree {
		return {}, "the file keeps no type trees"
	}
	Type :: struct {
		class_id: i32,
		nodes:    []Tree_Node,
	}
	read_type :: proc(b: ^Bin, version: u32, ref: bool) -> (t: Type) {
		t.class_id = i32(u32_(b))
		if version >= 16 {
			_ = u8_(b)
		}
		if version >= 17 {
			_ = u16_(b)
		}
		if version >= 13 {
			if ref && version >= 21 || version < 16 && t.class_id < 0 || version >= 16 && t.class_id == 114 {
				_ = take(b, 16)
			}
			_ = take(b, 16)
		}
		count := int(u32_(b))
		strings_size := int(u32_(b))
		if count < 0 || count > 1 << 20 {
			b.failed = true
			return
		}
		raw := make([]Tree_Node, count)
		offsets := make([][2]u32, count, context.temp_allocator)
		for i in 0 ..< count {
			_ = u16_(b)
			raw[i].level = u8_(b)
			_ = u8_(b)
			offsets[i] = {u32_(b), u32_(b)}
			raw[i].size = i32(u32_(b))
			_ = u32_(b)
			raw[i].align = u32_(b) & 0x4000 != 0
			if version >= 19 {
				_ = u64_(b)
			}
		}
		buffer := take(b, strings_size)
		text :: proc(buffer: []byte, offset: u32) -> string {
			if offset & 0x8000_0000 != 0 {
				return common_string(offset & 0x7fff_ffff)
			}
			if int(offset) >= len(buffer) {
				return ""
			}
			end := int(offset)
			for end < len(buffer) && buffer[end] != 0 {
				end += 1
			}
			return string(buffer[offset:end])
		}
		for i in 0 ..< count {
			raw[i].type = strings.clone(text(buffer, offsets[i][0]))
			raw[i].name = strings.clone(text(buffer, offsets[i][1]))
		}
		for i in 0 ..< count {
			j := i + 1
			for j < count && raw[j].level > raw[i].level {
				j += 1
			}
			raw[i].next = j
		}
		t.nodes = raw
		if version >= 21 {
			if ref {
				_ = cstring_(b)
				_ = cstring_(b)
				_ = cstring_(b)
			} else {
				n := int(u32_(b))
				_ = take(b, max(n, 0) * 4)
			}
		}
		return
	}
	type_count := int(u32_(&b))
	if type_count < 0 || type_count > 1 << 16 {
		return {}, "the file's type table is broken"
	}
	types := make([]Type, type_count, context.temp_allocator)
	for &t in types {
		t = read_type(&b, version, false)
	}
	big_ids := false
	if version >= 7 && version < 14 {
		big_ids = u32_(&b) != 0
	}
	Object :: struct {
		path_id: i64,
		start:   u64,
		size:    u32,
		type:    int,
	}
	object_count := int(u32_(&b))
	if object_count < 0 || object_count > 1 << 24 || b.failed {
		return {}, "the file's object table is broken"
	}
	objects := make([]Object, object_count, context.temp_allocator)
	for &o in objects {
		if version >= 14 {
			align4(&b)
		}
		o.path_id = big_ids || version >= 14 ? i64(u64_(&b)) : i64(i32(u32_(&b)))
		o.start = version >= 22 ? u64_(&b) : u64(u32_(&b))
		o.start += data_offset
		o.size = u32_(&b)
		o.type = int(i32(u32_(&b)))
		if version < 16 {
			class := i32(u16_(&b))
			for t, k in types {
				if t.class_id == class {
					o.type = k
				}
			}
		}
		if version < 11 {
			_ = u16_(&b)
		}
		if version >= 11 && version < 17 {
			_ = u16_(&b)
		}
		if version == 15 || version == 16 {
			_ = u8_(&b)
		}
	}
	if version >= 11 {
		n := int(u32_(&b))
		for _ in 0 ..< max(n, 0) {
			_ = u32_(&b)
			if version >= 14 {
				align4(&b)
				_ = u64_(&b)
			} else {
				_ = u32_(&b)
			}
		}
	}
	externals := make([dynamic]string, 0, 8, context.temp_allocator)
	external_count := int(u32_(&b))
	for _ in 0 ..< max(external_count, 0) {
		if b.failed {
			break
		}
		if version >= 6 {
			_ = cstring_(&b)
		}
		guid := ""
		if version >= 5 {
			raw := take(&b, 16)
			_ = u32_(&b)
			gb := strings.builder_make()
			for c in raw {
				fmt.sbprintf(&gb, "%x%x", c & 0x0f, c >> 4)
			}
			guid = strings.to_string(gb)
		}
		_ = cstring_(&b)
		append(&externals, guid)
	}
	if b.failed {
		return {}, "the file's tables run past its end"
	}
	docs := make([dynamic]Document, 0, len(objects))
	file.by_id = make(map[i64]int, len(objects))
	for o in objects {
		if o.type < 0 || o.type >= len(types) || len(types[o.type].nodes) == 0 {
			continue
		}
		if o.start + u64(o.size) > u64(len(data)) {
			return {}, "an object runs past the end of the file"
		}
		r := Reader {
			bin = {data = data[o.start:][:o.size], big = big},
			nodes = types[o.type].nodes,
			externals = externals[:],
		}
		body := read_node(&r, 0)
		if r.bin.failed {
			return {}, fmt.aprintf("object %d (%s) does not fit its type tree", o.path_id, types[o.type].nodes[0].type)
		}
		file.by_id[o.path_id] = len(docs)
		append(&docs, Document{class_id = int(types[o.type].class_id), file_id = o.path_id, type_name = types[o.type].nodes[0].type, body = body})
	}
	file.docs = docs[:]
	return file, ""
}

@(private = "file")
Reader :: struct {
	bin:       Bin,
	nodes:     []Tree_Node,
	externals: []string,
}

@(private = "file")
primitive_size :: proc(type: string) -> int {
	switch type {
	case "SInt8", "UInt8", "char", "bool":
		return 1
	case "short", "SInt16", "UInt16", "unsigned short":
		return 2
	case "int", "SInt32", "UInt32", "unsigned int", "Type*", "float":
		return 4
	case "long long", "SInt64", "UInt64", "unsigned long long", "FileSize", "double":
		return 8
	}
	return 0
}

@(private = "file")
primitive_text :: proc(r: ^Reader, type: string) -> string {
	b := &r.bin
	switch type {
	case "SInt8":
		return fmt.aprint(i8(u8_(b)))
	case "UInt8", "char":
		return fmt.aprint(u8_(b))
	case "bool":
		return u8_(b) != 0 ? "1" : "0"
	case "short", "SInt16":
		return fmt.aprint(i16(u16_(b)))
	case "UInt16", "unsigned short":
		return fmt.aprint(u16_(b))
	case "int", "SInt32", "Type*":
		return fmt.aprint(i32(u32_(b)))
	case "UInt32", "unsigned int":
		return fmt.aprint(u32_(b))
	case "float":
		return fmt.aprint(transmute(f32)u32_(b))
	case "long long", "SInt64":
		return fmt.aprint(i64(u64_(b)))
	case "UInt64", "unsigned long long", "FileSize":
		return fmt.aprint(u64_(b))
	case "double":
		return fmt.aprint(transmute(f64)u64_(b))
	}
	return ""
}

@(private = "file")
hex_of :: proc(bytes: []byte) -> string {
	DIGITS := "0123456789abcdef"
	out := make([]byte, len(bytes) * 2)
	for c, i in bytes {
		out[i * 2] = DIGITS[c >> 4]
		out[i * 2 + 1] = DIGITS[c & 15]
	}
	return string(out)
}

// One node and its subtree: a primitive's text, a string, an array (a
// sequence, or hex for numbers), a PPtr's {fileID, guid}, or a mapping.
@(private = "file")
read_node :: proc(r: ^Reader, index: int) -> ^Node {
	n := r.nodes[index]
	b := &r.bin
	out := new(Node)
	align := n.align
	first_child := index + 1
	has_children := first_child < n.next
	switch {
	case !has_children && primitive_size(n.type) > 0:
		out.kind = .Scalar
		out.text = primitive_text(r, n.type)
	case n.type == "string":
		size := int(u32_(b))
		out.kind = .Scalar
		out.text = strings.clone(string(take(b, size)))
		// The string's Array child carries the alignment.
		if has_children && r.nodes[first_child].align {
			align = true
		}
	case n.type == "TypelessData":
		size := int(u32_(b))
		out.kind = .Scalar
		out.text = hex_of(take(b, size))
	case has_children && r.nodes[first_child].type == "Array":
		array := first_child
		align ||= r.nodes[array].align
		size := int(u32_(b))
		element := r.nodes[array].next == array + 1 ? -1 : array + 1
		// Array: its size node, then the element.
		if element >= 0 && r.nodes[element].name == "size" {
			element = r.nodes[element].next
		}
		if size < 0 || size > len(b.data) || element < 0 || element >= r.nodes[array].next {
			b.failed = true
			return out
		}
		e := r.nodes[element]
		if width := primitive_size(e.type); width > 0 && e.next == element + 1 && n.type != "map" {
			out.kind = .Scalar
			out.text = hex_of(take(b, size * width))
		} else {
			out.kind = .Seq
			out.items = make([dynamic]^Node, 0, size)
			for _ in 0 ..< size {
				if b.failed {
					break
				}
				append(&out.items, read_node(r, element))
			}
		}
	case strings.has_prefix(n.type, "PPtr<"):
		file_id := i32(u32_(b))
		path_id: i64
		// m_PathID is 64-bit from version 14 on, as its node says.
		k := first_child
		for k < n.next && r.nodes[k].name != "m_PathID" {
			k = r.nodes[k].next
		}
		if k < n.next && r.nodes[k].size == 8 {
			path_id = i64(u64_(b))
		} else {
			path_id = i64(i32(u32_(b)))
		}
		out.kind = .Map
		append(&out.keys, "fileID")
		append(&out.items, scalar_node(fmt.aprint(path_id)))
		if file_id > 0 && int(file_id) <= len(r.externals) {
			append(&out.keys, "guid")
			append(&out.items, scalar_node(r.externals[file_id - 1]))
		}
	case:
		out.kind = .Map
		for k := first_child; k < n.next; k = r.nodes[k].next {
			if b.failed {
				break
			}
			append(&out.keys, r.nodes[k].name)
			append(&out.items, read_node(r, k))
		}
	}
	if align {
		align4(b)
	}
	return out
}
