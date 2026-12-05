package godot

import "core:encoding/base64"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// The text formats: scenes (.tscn) and resources (.tres) as
// ResourceLoaderText reads them, and config files (project.godot, .import)
// as ConfigFile does, both on VariantParser's values. Strings without
// escapes point into the data, which must outlive the document.

@(private)
Parser :: struct {
	data:  string,
	pos:   int,
	error: string,
}

@(private)
fail :: proc(p: ^Parser, message: string) {
	if p.error == "" {
		line := 1 + strings.count(p.data[:min(p.pos, len(p.data))], "\n")
		p.error = strings.concatenate({message, " (line ", id_text(line), ")"})
	}
	p.pos = len(p.data)
}

// Skips spaces, line breaks and ';' comments.
@(private)
skip :: proc(p: ^Parser) {
	for p.pos < len(p.data) {
		c := p.data[p.pos]
		switch c {
		case ' ', '\t', '\r', '\n':
			p.pos += 1
		case ';':
			for p.pos < len(p.data) && p.data[p.pos] != '\n' {
				p.pos += 1
			}
		case:
			return
		}
	}
}

@(private)
peek :: proc(p: ^Parser) -> byte {
	skip(p)
	return p.pos < len(p.data) ? p.data[p.pos] : 0
}

@(private)
expect :: proc(p: ^Parser, c: byte) -> bool {
	if peek(p) != c {
		fail(p, strings.concatenate({"expected '", string([]byte{c}), "'"}))
		return false
	}
	p.pos += 1
	return true
}

@(private)
is_ident :: proc(c: byte) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_'
}

@(private)
identifier :: proc(p: ^Parser) -> string {
	skip(p)
	start := p.pos
	for p.pos < len(p.data) && is_ident(p.data[p.pos]) {
		p.pos += 1
	}
	return p.data[start:p.pos]
}

// A quoted string at the cursor (the quote not yet taken).
@(private)
quoted :: proc(p: ^Parser) -> string {
	if !expect(p, '"') {
		return ""
	}
	start := p.pos
	escaped := false
	for p.pos < len(p.data) {
		c := p.data[p.pos]
		if c == '\\' {
			escaped = true
			p.pos += 2
			continue
		}
		if c == '"' {
			break
		}
		p.pos += 1
	}
	if p.pos >= len(p.data) {
		fail(p, "unterminated string")
		return ""
	}
	raw := p.data[start:p.pos]
	p.pos += 1
	if !escaped {
		return raw
	}
	b := strings.builder_make(0, len(raw))
	for i := 0; i < len(raw); i += 1 {
		c := raw[i]
		if c != '\\' || i + 1 >= len(raw) {
			strings.write_byte(&b, c)
			continue
		}
		i += 1
		switch raw[i] {
		case 'n':
			strings.write_byte(&b, '\n')
		case 't':
			strings.write_byte(&b, '\t')
		case 'r':
			strings.write_byte(&b, '\r')
		case 'b':
			strings.write_byte(&b, '\b')
		case 'f':
			strings.write_byte(&b, '\f')
		case 'u', 'U':
			digits := raw[i] == 'u' ? 4 : 6
			end := min(i + 1 + digits, len(raw))
			code, _ := strconv.parse_int(raw[i + 1:end], 16)
			r := rune(code)
			bytes, n := utf8.encode_rune(r)
			strings.write_bytes(&b, bytes[:n])
			i = end - 1
		case:
			strings.write_byte(&b, raw[i])
		}
	}
	return strings.to_string(b)
}

// A number token's text.
@(private)
number_text :: proc(p: ^Parser) -> string {
	skip(p)
	start := p.pos
	for p.pos < len(p.data) {
		c := p.data[p.pos]
		if c >= '0' && c <= '9' || c == '-' || c == '+' || c == '.' || c == 'e' || c == 'E' {
			p.pos += 1
			continue
		}
		break
	}
	return p.data[start:p.pos]
}

// A number, including Godot's inf, inf_neg and nan.
@(private)
number :: proc(p: ^Parser) -> f64 {
	c := peek(p)
	if c >= 'a' && c <= 'z' {
		switch identifier(p) {
		case "inf":
			return math.inf_f64(1)
		case "inf_neg":
			return math.inf_f64(-1)
		case "nan":
			return 0
		}
		fail(p, "expected a number")
		return 0
	}
	if c == '-' && p.pos + 1 < len(p.data) && p.data[p.pos + 1] == 'i' {
		p.pos += 1
		_ = identifier(p)
		return math.inf_f64(-1)
	}
	text := number_text(p)
	if v, ok := fast_int(text); ok {
		return f64(v)
	}
	v, ok := strconv.parse_f64(text)
	if !ok {
		fail(p, "bad number")
	}
	return v
}

// Integers without strconv's generality: the bulk of a text mesh.
@(private)
fast_int :: proc(text: string) -> (i64, bool) {
	if len(text) == 0 || len(text) > 18 {
		return 0, false
	}
	neg := text[0] == '-'
	start := neg ? 1 : 0
	if start >= len(text) {
		return 0, false
	}
	v: i64
	for i in start ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + i64(c - '0')
	}
	return neg ? -v : v, true
}

// Numbers up to ')' after an opening '(' was taken.
@(private)
number_list :: proc(p: ^Parser, out: ^[dynamic]f64) {
	if peek(p) == ')' {
		p.pos += 1
		return
	}
	for p.error == "" {
		append(out, number(p))
		c := peek(p)
		if c == ',' {
			p.pos += 1
			continue
		}
		if c == ')' {
			p.pos += 1
			return
		}
		fail(p, "expected ',' or ')'")
	}
}

// How many numbers a math constructor takes; 0 for other names.
@(private)
math_size :: proc(id: string) -> int {
	switch id {
	case "Vector2", "Vector2i":
		return 2
	case "Vector3", "Vector3i":
		return 3
	case "Vector4", "Vector4i", "Rect2", "Rect2i", "Plane", "Quaternion", "Quat", "Color":
		return 4
	case "Transform2D", "Matrix32", "AABB", "Rect3":
		return 6
	case "Basis", "Matrix3":
		return 9
	case "Transform3D", "Transform":
		return 12
	case "Projection":
		return 16
	}
	return 0
}

@(private)
math_name :: proc(id: string) -> string {
	switch id {
	case "Matrix32":
		return "Transform2D"
	case "Quat":
		return "Quaternion"
	case "Rect3":
		return "AABB"
	case "Matrix3":
		return "Basis"
	case "Transform":
		return "Transform3D"
	}
	return id
}

// A value at the cursor.
@(private)
value :: proc(p: ^Parser) -> Value {
	c := peek(p)
	switch c {
	case '"':
		return {kind = .String, s = quoted(p)}
	case '&':
		p.pos += 1
		return {kind = .Name, s = quoted(p)}
	case '^':
		p.pos += 1
		return {kind = .Path, s = quoted(p)}
	case '[':
		p.pos += 1
		return array_items(p, ']')
	case '{':
		p.pos += 1
		return dictionary_items(p)
	case '#':
		p.pos += 1
		start := p.pos
		for p.pos < len(p.data) && is_ident(p.data[p.pos]) {
			p.pos += 1
		}
		return html_color(p.data[start:p.pos])
	case '-', '0' ..= '9', '.':
		start := p.pos
		if i, is_int := fast_int(number_text(p)); is_int {
			return {kind = .Int, i = i}
		}
		p.pos = start
		return {kind = .Float, f = number(p)}
	case 0:
		fail(p, "unexpected end")
		return {}
	}
	id := identifier(p)
	if id == "" {
		fail(p, "unexpected character")
		return {}
	}
	switch id {
	case "true":
		return {kind = .Bool, i = 1}
	case "false":
		return {kind = .Bool, i = 0}
	case "null", "nil":
		return {}
	case "inf":
		return {kind = .Float, f = math.inf_f64(1)}
	case "inf_neg":
		return {kind = .Float, f = math.inf_f64(-1)}
	case "nan":
		return {kind = .Float}
	}
	if n := math_size(id); n > 0 {
		if !expect(p, '(') {
			return {}
		}
		nums := make([dynamic]f64, 0, n)
		number_list(p, &nums)
		return {kind = .Math, type = math_name(id), nums = nums[:]}
	}
	switch id {
	case "NodePath":
		expect(p, '(')
		s := peek(p) == '"' ? quoted(p) : ""
		expect(p, ')')
		return {kind = .Path, s = s}
	case "ExtResource", "SubResource":
		expect(p, '(')
		ref: string
		if peek(p) == '"' {
			ref = quoted(p)
		} else {
			ref = number_text(p)
		}
		// 3.x's ExtResource( "res://...", "Type" ) never appears in files; a
		// second argument would be skipped here.
		for peek(p) == ',' {
			p.pos += 1
			_ = value(p)
		}
		expect(p, ')')
		return {kind = id == "ExtResource" ? .Ext : .Sub, s = ref}
	case "Resource":
		expect(p, '(')
		s := peek(p) == '"' ? quoted(p) : ""
		for peek(p) == ',' {
			p.pos += 1
			_ = value(p)
		}
		expect(p, ')')
		return {kind = .Resource_Path, s = s}
	case "Object":
		expect(p, '(')
		class := identifier(p)
		items := make([dynamic]Value)
		for peek(p) == ',' {
			p.pos += 1
			if peek(p) == ')' {
				break
			}
			key := quoted(p)
			expect(p, ':')
			append(&items, Value{kind = .String, s = key}, value(p))
		}
		expect(p, ')')
		return {kind = .Object, type = class, list = items[:]}
	case "Array":
		// Array[Type]([...]).
		if peek(p) == '[' {
			p.pos += 1
			element := value_type_name(p)
			expect(p, ']')
			expect(p, '(')
			expect(p, '[')
			v := array_items(p, ']')
			v.type = element
			expect(p, ')')
			return v
		}
	case "Dictionary":
		if peek(p) == '[' {
			p.pos += 1
			_ = value_type_name(p)
			expect(p, ',')
			_ = value_type_name(p)
			expect(p, ']')
			expect(p, '(')
			expect(p, '{')
			v := dictionary_items(p)
			expect(p, ')')
			return v
		}
	case "PackedByteArray", "PoolByteArray", "ByteArray":
		expect(p, '(')
		if peek(p) == '"' {
			text := quoted(p)
			expect(p, ')')
			decoded, err := base64.decode(text)
			if err != nil {
				fail(p, "bad base64")
			}
			return {kind = .Bytes, bytes = decoded}
		}
		bytes := make([dynamic]byte)
		packed_numbers(p, proc(out: rawptr, v: f64) {append((^[dynamic]byte)(out), byte(i64(v)))}, &bytes)
		return {kind = .Bytes, bytes = bytes[:]}
	case "PackedInt32Array", "PackedIntArray", "PoolIntArray", "IntArray", "PackedInt64Array":
		expect(p, '(')
		ints := make([dynamic]i32)
		packed_numbers(p, proc(out: rawptr, v: f64) {append((^[dynamic]i32)(out), i32(i64(v)))}, &ints)
		return {kind = .Ints, i32s = ints[:]}
	case "PackedFloat32Array", "PackedRealArray", "PoolRealArray", "FloatArray", "PackedVector2Array", "PoolVector2Array", "Vector2Array", "PackedVector3Array", "PoolVector3Array", "Vector3Array", "PackedVector4Array", "PoolVector4Array", "Vector4Array", "PackedColorArray", "PoolColorArray", "ColorArray":
		expect(p, '(')
		floats := make([dynamic]f32)
		packed_numbers(p, proc(out: rawptr, v: f64) {append((^[dynamic]f32)(out), f32(v))}, &floats)
		element := "float"
		switch {
		case strings.contains(id, "Vector2"):
			element = "Vector2"
		case strings.contains(id, "Vector3"):
			element = "Vector3"
		case strings.contains(id, "Vector4"):
			element = "Vector4"
		case strings.contains(id, "Color"):
			element = "Color"
		}
		return {kind = .Floats, type = element, f32s = floats[:]}
	case "PackedFloat64Array":
		expect(p, '(')
		nums := make([dynamic]f64)
		number_list(p, &nums)
		return {kind = .Doubles, f64s = nums[:]}
	case "PackedStringArray", "PoolStringArray", "StringArray":
		expect(p, '(')
		list := make([dynamic]string)
		for peek(p) != ')' && p.error == "" {
			append(&list, quoted(p))
			if peek(p) == ',' {
				p.pos += 1
			}
		}
		expect(p, ')')
		return {kind = .Strings, strs = list[:]}
	}
	// RID(), Callable(), Signal() and anything else: arguments skipped.
	if peek(p) == '(' {
		p.pos += 1
		for peek(p) != ')' && p.error == "" {
			_ = value(p)
			if peek(p) == ',' {
				p.pos += 1
			}
		}
		expect(p, ')')
		return {}
	}
	// A bare identifier (an enum or a typed array's class): its name.
	return {kind = .String, s = id}
}

// A builtin type name or a class reference in Array[...] and Dictionary[...].
@(private)
value_type_name :: proc(p: ^Parser) -> string {
	id := identifier(p)
	if peek(p) == '(' {
		// ExtResource("id") as an element's script class.
		p.pos += 1
		for peek(p) != ')' && p.error == "" {
			_ = value(p)
			if peek(p) == ',' {
				p.pos += 1
			}
		}
		expect(p, ')')
	}
	return id
}

@(private)
packed_numbers :: proc(p: ^Parser, add: proc(out: rawptr, v: f64), out: rawptr) {
	if peek(p) == ')' {
		p.pos += 1
		return
	}
	for p.error == "" {
		add(out, number(p))
		c := peek(p)
		if c == ',' {
			p.pos += 1
			continue
		}
		if c == ')' {
			p.pos += 1
			return
		}
		fail(p, "expected ',' or ')'")
	}
}

@(private)
array_items :: proc(p: ^Parser, close: byte) -> Value {
	items := make([dynamic]Value)
	for p.error == "" {
		if peek(p) == close {
			p.pos += 1
			break
		}
		append(&items, value(p))
		c := peek(p)
		if c == ',' {
			p.pos += 1
		} else if c != close {
			fail(p, "expected ',' in an array")
		}
	}
	return {kind = .Array, list = items[:]}
}

@(private)
dictionary_items :: proc(p: ^Parser) -> Value {
	items := make([dynamic]Value)
	for p.error == "" {
		if peek(p) == '}' {
			p.pos += 1
			break
		}
		key := value(p)
		expect(p, ':')
		append(&items, key, value(p))
		c := peek(p)
		if c == ',' {
			p.pos += 1
		} else if c != '}' {
			fail(p, "expected ',' in a dictionary")
		}
	}
	return {kind = .Dictionary, list = items[:]}
}

@(private)
html_color :: proc(hex: string) -> Value {
	digit :: proc(c: byte) -> f64 {
		switch c {
		case '0' ..= '9':
			return f64(c - '0')
		case 'a' ..= 'f':
			return f64(c - 'a' + 10)
		case 'A' ..= 'F':
			return f64(c - 'A' + 10)
		}
		return 0
	}
	nums := make([]f64, 4)
	nums[3] = 1
	if len(hex) == 6 || len(hex) == 8 {
		for k in 0 ..< len(hex) / 2 {
			nums[k] = (digit(hex[k * 2]) * 16 + digit(hex[k * 2 + 1])) / 255
		}
	}
	return {kind = .Math, type = "Color", nums = nums}
}

// A tag: [name key=value key=value].
@(private)
Tag :: struct {
	name:   string,
	fields: [dynamic]Prop,
}

@(private)
read_tag :: proc(p: ^Parser) -> (tag: Tag) {
	if !expect(p, '[') {
		return
	}
	tag.name = identifier(p)
	tag.fields = make([dynamic]Prop)
	for p.error == "" {
		c := peek(p)
		if c == ']' {
			p.pos += 1
			return
		}
		key := identifier(p)
		if key == "" {
			fail(p, "expected a field in a tag")
			return
		}
		expect(p, '=')
		append(&tag.fields, Prop{key, value(p)})
	}
	return
}

// A property line's key: an identifier with slashes, or a quoted string.
@(private)
property_key :: proc(p: ^Parser) -> string {
	if peek(p) == '"' {
		return quoted(p)
	}
	start := p.pos
	for p.pos < len(p.data) && p.data[p.pos] != '=' && p.data[p.pos] != '\n' {
		p.pos += 1
	}
	return strings.trim_space(p.data[start:p.pos])
}

// Properties until the next tag.
@(private)
properties :: proc(p: ^Parser) -> []Prop {
	props := make([dynamic]Prop)
	for p.error == "" {
		c := peek(p)
		if c == '[' || c == 0 {
			break
		}
		key := property_key(p)
		if !expect(p, '=') {
			break
		}
		append(&props, Prop{key, value(p)})
	}
	return props[:]
}

// Reads a .tscn or .tres.
read_text :: proc(data: string, allocator := context.allocator) -> (doc: Document, error: string) {
	context.allocator = allocator
	p := Parser {
		data = data,
	}
	// A byte order mark.
	if strings.has_prefix(p.data, "\xef\xbb\xbf") {
		p.pos = 3
	}
	head := read_tag(&p)
	if p.error != "" {
		return doc, p.error
	}
	if head.name != "gd_scene" && head.name != "gd_resource" {
		return doc, "not a Godot text scene or resource"
	}
	format := 2
	for f in head.fields {
		switch f.name {
		case "type":
			doc.type = canonical_type(f.value.s)
		case "format":
			format = int(f.value.i)
		}
	}
	if head.name == "gd_scene" {
		doc.type = "PackedScene"
	}
	doc.major = format >= 3 ? 4 : 3
	ext := make([dynamic]Ext_Resource)
	subs := make([dynamic]Resource)
	nodes := make([dynamic]Node)
	editable := make([dynamic]string)
	// Node paths ("." for the root, "A/B") to their index.
	paths := make(map[string]int, 64, context.temp_allocator)
	for p.error == "" {
		if peek(&p) == 0 {
			break
		}
		tag := read_tag(&p)
		if p.error != "" {
			break
		}
		get_field :: proc(t: Tag, name: string) -> Value {
			for f in t.fields {
				if f.name == name {
					return f.value
				}
			}
			return {}
		}
		field_text :: proc(t: Tag, name: string) -> string {
			v := get_field(t, name)
			#partial switch v.kind {
			case .String, .Name, .Path:
				return v.s
			case .Int:
				return id_text(int(v.i))
			}
			return ""
		}
		switch tag.name {
		case "ext_resource":
			append(&ext, Ext_Resource{id = field_text(tag, "id"), type = canonical_type(field_text(tag, "type")), path = field_text(tag, "path"), uid = field_text(tag, "uid")})
			_ = properties(&p)
		case "sub_resource":
			append(&subs, Resource{type = canonical_type(field_text(tag, "type")), id = field_text(tag, "id"), props = properties(&p)})
		case "resource":
			doc.main = {type = doc.type, props = properties(&p)}
		case "node":
			n := Node {
				name   = field_text(tag, "name"),
				type   = canonical_type(field_text(tag, "type")),
				parent = -1,
			}
			inst := get_field(tag, "instance")
			if inst.kind == .Ext || inst.kind == .Sub {
				n.instance = inst
			}
			groups := get_field(tag, "groups")
			if groups.kind == .Array {
				list := make([]string, len(groups.list))
				for g, k in groups.list {
					list[k] = g.s
				}
				n.groups = list
			}
			parent := get_field(tag, "parent")
			own_path := "."
			if parent.kind == .String {
				if index, found := paths[parent.s]; found {
					n.parent = index
				} else {
					n.parent_path = parent.s
				}
				own_path = parent.s == "." ? n.name : strings.concatenate({parent.s, "/", n.name}, context.temp_allocator)
			} else if len(nodes) > 0 {
				// A second root never happens; keep it under the first.
				n.parent = 0
			}
			n.props = properties(&p)
			paths[own_path] = len(nodes)
			append(&nodes, n)
		case "editable":
			append(&editable, field_text(tag, "path"))
			_ = properties(&p)
		case:
			// connection and anything newer.
			_ = properties(&p)
		}
	}
	doc.ext = ext[:]
	doc.subs = subs[:]
	doc.nodes = nodes[:]
	doc.editable = editable[:]
	if head.name == "gd_resource" && doc.main.type == "" {
		doc.main.type = doc.type
	}
	return doc, p.error
}

// The class a text file's first tag names, read from its head: the
// resource's type, or PackedScene.
text_type :: proc(head: string) -> string {
	switch {
	case strings.has_prefix(head, "[gd_scene"):
		return "PackedScene"
	case strings.has_prefix(head, "[gd_resource"):
		at := strings.index(head, "type=\"")
		if at < 0 {
			return ""
		}
		rest := head[at + 6:]
		end := strings.index_byte(rest, '"')
		return end >= 0 ? canonical_type(rest[:end]) : ""
	}
	return ""
}

// A config file's section.
Section :: struct {
	name:  string,
	props: []Prop,
}

// Reads project.godot or an .import file.
read_config :: proc(data: string, allocator := context.allocator) -> (sections: []Section, error: string) {
	context.allocator = allocator
	p := Parser {
		data = data,
	}
	out := make([dynamic]Section)
	current := Section{}
	props := make([dynamic]Prop)
	for p.error == "" {
		c := peek(&p)
		if c == 0 {
			break
		}
		if c == '[' {
			if current.name != "" || len(props) > 0 {
				current.props = props[:]
				append(&out, current)
				props = make([dynamic]Prop)
			}
			p.pos += 1
			start := p.pos
			for p.pos < len(p.data) && p.data[p.pos] != ']' {
				p.pos += 1
			}
			current = Section {
				name = p.data[start:p.pos],
			}
			p.pos += 1
			continue
		}
		key := property_key(&p)
		if !expect(&p, '=') {
			break
		}
		append(&props, Prop{key, value(&p)})
	}
	current.props = props[:]
	append(&out, current)
	return out[:], p.error
}

section_props :: proc(sections: []Section, name: string) -> []Prop {
	for s in sections {
		if s.name == name {
			return s.props
		}
	}
	return nil
}
