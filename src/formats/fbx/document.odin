// Autodesk FBX, binary (any 7.x version) and ASCII 7.x: the node tree here, the
// scene it describes (skeleton, meshes, materials, takes) in scene.odin.
package fbx

import "base:intrinsics"
import "base:runtime"
import "core:compress/deflate"
import "core:strconv"
import "core:strings"

// A node of the file: a name, its properties and its children.
Node :: struct {
	name:     string,
	props:    []Prop,
	children: []Node,
}

// A property as the binary format types it: Y i16, C bool, I i32, F f32, D f64,
// L i64, S string, R raw bytes; the lower-case letters are arrays of the same
// (b of bools). data holds the little-endian bytes, unaligned, straight from
// the file unless it was compressed; the ASCII reader writes the same shapes.
Prop :: struct {
	kind:  u8,
	count: int,
	data:  []byte,
}

@(private)
BINARY_MAGIC :: "Kaydara FBX Binary  \x00"

// Reads a file into a root node whose children are its top-level nodes. Strings
// and uncompressed arrays point into data, which must outlive the tree.
parse :: proc(data: []byte, allocator := context.allocator) -> (root: Node, error: string) {
	context.allocator = allocator
	if len(data) >= 27 && string(data[:len(BINARY_MAGIC)]) == BINARY_MAGIC {
		return parse_binary(data)
	}
	return parse_ascii(string(data))
}

// The first child with this name.
child :: proc(node: Node, name: string) -> (found: Node, ok: bool) {
	for c in node.children {
		if c.name == name {
			return c, true
		}
	}
	return {}, false
}

prop_string :: proc(node: Node, index: int) -> string {
	if index >= len(node.props) {
		return ""
	}
	p := node.props[index]
	return p.kind == 'S' || p.kind == 'R' ? string(p.data) : ""
}

prop_int :: proc(node: Node, index: int) -> i64 {
	return index < len(node.props) ? i64(scalar(node.props[index])) : 0
}

prop_f64 :: proc(node: Node, index: int) -> f64 {
	return index < len(node.props) ? scalar(node.props[index]) : 0
}

// The first property as an array, wherever a node keeps one.
node_array :: proc(node: Node) -> Prop {
	return len(node.props) > 0 ? node.props[0] : {}
}

// Element i of an array property as a number, whatever its element type.
element :: #force_inline proc(p: Prop, i: int) -> f64 {
	switch p.kind {
	case 'd':
		return intrinsics.unaligned_load((^f64)(&p.data[i * 8]))
	case 'f':
		return f64(intrinsics.unaligned_load((^f32)(&p.data[i * 4])))
	case 'i':
		return f64(intrinsics.unaligned_load((^i32)(&p.data[i * 4])))
	case 'l':
		return f64(intrinsics.unaligned_load((^i64)(&p.data[i * 8])))
	case 'b':
		return f64(p.data[i])
	}
	return 0
}

// Element i as an integer, exact for 64-bit ids and times.
element_int :: #force_inline proc(p: Prop, i: int) -> i64 {
	switch p.kind {
	case 'l':
		return intrinsics.unaligned_load((^i64)(&p.data[i * 8]))
	case 'i':
		return i64(intrinsics.unaligned_load((^i32)(&p.data[i * 4])))
	}
	return i64(element(p, i))
}

@(private)
scalar :: proc(p: Prop) -> f64 {
	switch p.kind {
	case 'Y':
		return f64(intrinsics.unaligned_load((^i16)(raw_data(p.data))))
	case 'C':
		return f64(p.data[0])
	case 'I':
		return f64(intrinsics.unaligned_load((^i32)(raw_data(p.data))))
	case 'L':
		return f64(intrinsics.unaligned_load((^i64)(raw_data(p.data))))
	case 'F':
		return f64(intrinsics.unaligned_load((^f32)(raw_data(p.data))))
	case 'D':
		return intrinsics.unaligned_load((^f64)(raw_data(p.data)))
	}
	return 0
}

// An i64 property read exactly, for object ids past f64's 53 bits.
prop_id :: proc(node: Node, index: int) -> i64 {
	if index >= len(node.props) {
		return 0
	}
	p := node.props[index]
	switch p.kind {
	case 'L':
		return intrinsics.unaligned_load((^i64)(raw_data(p.data)))
	case 'I':
		return i64(intrinsics.unaligned_load((^i32)(raw_data(p.data))))
	}
	return i64(scalar(p))
}

// ---- binary -------------------------------------------------------------------

@(private = "file")
Binary :: struct {
	data:  []byte,
	at:    int,
	// 7.5 and later write 64-bit record headers.
	wide:  bool,
	error: string,
}

@(private = "file")
parse_binary :: proc(data: []byte) -> (root: Node, error: string) {
	version := intrinsics.unaligned_load((^u32)(&data[23]))
	r := Binary {
		data = data,
		at   = 27,
		wide = version >= 7500,
	}
	children := make([dynamic]Node)
	for {
		node, end, ok := read_record(&r)
		if !ok {
			return {}, r.error
		}
		if end {
			break
		}
		append(&children, node)
	}
	root.children = children[:]
	return root, ""
}

// Gives up to size bytes of a file from offset; fewer at its end.
Range_Reader :: struct {
	procedure: proc(data: rawptr, offset: i64, size: int, allocator: runtime.Allocator) -> []byte,
	data:      rawptr,
}

// The top-level records with these names, read without the rest of a binary
// file: each record says where the next begins, so the large Objects record is
// skipped unread. ok is false for ASCII files, which must be read whole.
read_top_level :: proc(reader: Range_Reader, names: []string, allocator := context.allocator) -> (root: Node, ok: bool) {
	context.allocator = allocator
	header := reader.procedure(reader.data, 0, 27, context.temp_allocator)
	if len(header) < 27 || string(header[:len(BINARY_MAGIC)]) != BINARY_MAGIC {
		return {}, false
	}
	wide := intrinsics.unaligned_load((^u32)(&header[23])) >= 7500
	record_header := wide ? 25 : 13
	children := make([dynamic]Node)
	at := 27
	for {
		head := reader.procedure(reader.data, i64(at), record_header + 255, context.temp_allocator)
		if len(head) < record_header {
			break
		}
		end := wide ? int(intrinsics.unaligned_load((^u64)(&head[0]))) : int(intrinsics.unaligned_load((^u32)(&head[0])))
		name_length := int(head[record_header - 1])
		if end <= at || record_header + name_length > len(head) {
			break
		}
		name := string(head[record_header:][:name_length])
		wanted := false
		for n in names {
			wanted ||= n == name
		}
		if wanted {
			blob := reader.procedure(reader.data, i64(at), end - at, context.allocator)
			if len(blob) < end - at {
				return {}, false
			}
			// The record's offsets are the file's: a view of the blob that starts
			// at offset zero lets the reader use them as they are. Nothing below
			// the blob is ever read.
			window := ([^]byte)(uintptr(raw_data(blob)) - uintptr(at))[:end]
			r := Binary {
				data = window,
				at   = at,
				wide = wide,
			}
			node, _, read := read_record(&r)
			if !read {
				return {}, false
			}
			append(&children, node)
		}
		at = end
	}
	root.children = children[:]
	return root, true
}

@(private = "file")
read_record :: proc(r: ^Binary) -> (node: Node, end: bool, ok: bool) {
	header := r.wide ? 25 : 13
	if r.at + header > len(r.data) {
		// Files may stop without the top level's null record.
		return {}, true, true
	}
	end_offset, prop_count: int
	if r.wide {
		end_offset = int(intrinsics.unaligned_load((^u64)(&r.data[r.at])))
		prop_count = int(intrinsics.unaligned_load((^u64)(&r.data[r.at + 8])))
	} else {
		end_offset = int(intrinsics.unaligned_load((^u32)(&r.data[r.at])))
		prop_count = int(intrinsics.unaligned_load((^u32)(&r.data[r.at + 4])))
	}
	name_length := int(r.data[r.at + header - 1])
	r.at += header
	if end_offset == 0 {
		return {}, true, true
	}
	if end_offset > len(r.data) || r.at + name_length > len(r.data) {
		r.error = "FBX: a record runs past the end of the file"
		return {}, false, false
	}
	node.name = string(r.data[r.at:][:name_length])
	r.at += name_length
	props := make([]Prop, prop_count)
	for &p in props {
		read_prop(r, &p) or_return
	}
	node.props = props
	if r.at < end_offset {
		children := make([dynamic]Node)
		for r.at < end_offset {
			c, child_end := read_record(r) or_return
			if child_end {
				break
			}
			append(&children, c)
		}
		node.children = children[:]
	}
	r.at = end_offset
	return node, false, true
}

@(private = "file")
read_prop :: proc(r: ^Binary, p: ^Prop) -> bool {
	if r.at >= len(r.data) {
		r.error = "FBX: a property runs past the end of the file"
		return false
	}
	p.kind = r.data[r.at]
	r.at += 1
	size := 0
	switch p.kind {
	case 'Y':
		size = 2
	case 'C':
		size = 1
	case 'I', 'F':
		size = 4
	case 'D', 'L':
		size = 8
	case 'S', 'R':
		if r.at + 4 > len(r.data) {
			r.error = "FBX: truncated string"
			return false
		}
		size = int(intrinsics.unaligned_load((^u32)(&r.data[r.at])))
		r.at += 4
	case 'f', 'i', 'd', 'l', 'b':
		return read_array(r, p)
	case:
		r.error = "FBX: unknown property type"
		return false
	}
	if r.at + size > len(r.data) {
		r.error = "FBX: a property runs past the end of the file"
		return false
	}
	p.data = r.data[r.at:][:size]
	p.count = 1
	r.at += size
	return true
}

@(private = "file")
read_array :: proc(r: ^Binary, p: ^Prop) -> bool {
	if r.at + 12 > len(r.data) {
		r.error = "FBX: truncated array"
		return false
	}
	count := int(intrinsics.unaligned_load((^u32)(&r.data[r.at])))
	encoding := intrinsics.unaligned_load((^u32)(&r.data[r.at + 4]))
	stored := int(intrinsics.unaligned_load((^u32)(&r.data[r.at + 8])))
	r.at += 12
	if r.at + stored > len(r.data) {
		r.error = "FBX: an array runs past the end of the file"
		return false
	}
	width := element_size(p.kind)
	raw := r.data[r.at:][:stored]
	r.at += stored
	p.count = count
	if encoding == 0 {
		p.data = raw
	} else {
		output := make([dynamic]u8, 0, count * width)
		if deflate.decompress_zlib(&output, raw, count * width) != nil {
			r.error = "FBX: a compressed array does not inflate"
			return false
		}
		p.data = output[:]
	}
	if len(p.data) < count * width {
		r.error = "FBX: an array is shorter than it says"
		return false
	}
	return true
}

@(private = "file")
element_size :: proc(kind: u8) -> int {
	switch kind {
	case 'd', 'l':
		return 8
	case 'f', 'i':
		return 4
	}
	return 1
}

// ---- ASCII --------------------------------------------------------------------

@(private = "file")
Ascii :: struct {
	text:  string,
	at:    int,
	line:  int,
	error: string,
}

@(private = "file")
Token_Kind :: enum {
	End,
	Word,
	Colon,
	Comma,
	Open,
	Close,
	Star,
	Number,
	String,
}

@(private = "file")
Token :: struct {
	kind: Token_Kind,
	text: string,
}

@(private = "file")
parse_ascii :: proc(text: string) -> (root: Node, error: string) {
	r := Ascii {
		text = text,
		line = 1,
	}
	children := make([dynamic]Node)
	for {
		t := peek(&r)
		if t.kind == .End {
			break
		}
		node, ok := read_ascii_node(&r)
		if !ok {
			return {}, r.error
		}
		append(&children, node)
	}
	if len(children) == 0 {
		return {}, "not an FBX file"
	}
	root.children = children[:]
	return root, ""
}

@(private = "file")
read_ascii_node :: proc(r: ^Ascii) -> (node: Node, ok: bool) {
	name := next(r)
	if name.kind != .Word || next(r).kind != .Colon {
		return {}, fail(r, "expected 'Name:'")
	}
	node.name = name.text
	if peek(r).kind == .Star {
		next(r)
		expect(r, .Open) or_return
		if t := peek(r); t.kind == .Word && t.text == "a" {
			next(r)
			expect(r, .Colon) or_return
		}
		values := make([dynamic]f64)
		integers := true
		for peek(r).kind == .Number {
			t := next(r)
			integers &&= !strings.contains_any(t.text, ".eE")
			value, _ := strconv.parse_f64(t.text)
			append(&values, value)
			if peek(r).kind == .Comma {
				next(r)
			}
		}
		expect(r, .Close) or_return
		props := make([]Prop, 1)
		props[0] = ascii_array(values[:], integers)
		node.props = props
		return node, true
	}
	props := make([dynamic]Prop)
	loop: for {
		t := peek(r)
		#partial switch t.kind {
		case .Number:
			next(r)
			append(&props, ascii_number(t.text))
		case .String:
			next(r)
			append(&props, Prop{kind = 'S', count = 1, data = transmute([]byte)t.text})
		case .Word:
			// A word followed by a colon starts the next node.
			saved_at, saved_line := r.at, r.line
			next(r)
			if peek(r).kind == .Colon {
				r.at, r.line = saved_at, saved_line
				break loop
			}
			append(&props, ascii_word(t.text))
		case:
			break loop
		}
		if peek(r).kind != .Comma {
			break
		}
		next(r)
	}
	node.props = props[:]
	if peek(r).kind == .Open {
		next(r)
		children := make([dynamic]Node)
		for peek(r).kind != .Close {
			if peek(r).kind == .End {
				return {}, fail(r, "unterminated block")
			}
			c := read_ascii_node(r) or_return
			append(&children, c)
		}
		next(r)
		node.children = children[:]
	}
	return node, true
}

// Numbers as the binary reader types them, so the scene reads both the same.
@(private = "file")
ascii_number :: proc(text: string) -> Prop {
	if !strings.contains_any(text, ".eE") {
		if value, ok := strconv.parse_i64(text); ok {
			data := make([]byte, 8)
			intrinsics.unaligned_store((^i64)(raw_data(data)), value)
			return {kind = 'L', count = 1, data = data}
		}
	}
	value, _ := strconv.parse_f64(text)
	data := make([]byte, 8)
	intrinsics.unaligned_store((^f64)(raw_data(data)), value)
	return {kind = 'D', count = 1, data = data}
}

// Bare words such as the Y of Shading: Y, kept as strings.
@(private = "file")
ascii_word :: proc(text: string) -> Prop {
	return {kind = 'S', count = 1, data = transmute([]byte)text}
}

@(private = "file")
ascii_array :: proc(values: []f64, integers: bool) -> Prop {
	data := make([]byte, len(values) * 8)
	if integers {
		for v, i in values {
			intrinsics.unaligned_store((^i64)(&data[i * 8]), i64(v))
		}
		return {kind = 'l', count = len(values), data = data}
	}
	for v, i in values {
		intrinsics.unaligned_store((^f64)(&data[i * 8]), v)
	}
	return {kind = 'd', count = len(values), data = data}
}

@(private = "file")
expect :: proc(r: ^Ascii, kind: Token_Kind) -> bool {
	if next(r).kind != kind {
		return fail(r, "unexpected token")
	}
	return true
}

@(private = "file")
fail :: proc(r: ^Ascii, message: string) -> bool {
	if r.error == "" {
		r.error = strings.concatenate({"FBX: ", message, " on line ", line_text(r.line)})
	}
	return false
}

@(private = "file")
line_text :: proc(line: int) -> string {
	buffer := make([]byte, 20)
	return strconv.write_int(buffer, i64(line), 10)
}

@(private = "file")
peek :: proc(r: ^Ascii) -> Token {
	at, line := r.at, r.line
	t := next(r)
	r.at, r.line = at, line
	return t
}

@(private = "file")
next :: proc(r: ^Ascii) -> Token {
	text := r.text
	for r.at < len(text) {
		c := text[r.at]
		switch c {
		case '\n':
			r.line += 1
			r.at += 1
			continue
		case ' ', '\t', '\r':
			r.at += 1
			continue
		case ';':
			for r.at < len(text) && text[r.at] != '\n' {
				r.at += 1
			}
			continue
		case ':':
			r.at += 1
			return {.Colon, ":"}
		case ',':
			r.at += 1
			return {.Comma, ","}
		case '{':
			r.at += 1
			return {.Open, "{"}
		case '}':
			r.at += 1
			return {.Close, "}"}
		case '"':
			start := r.at + 1
			end := strings.index_byte(text[start:], '"')
			if end < 0 {
				r.at = len(text)
				return {.End, ""}
			}
			r.at = start + end + 1
			return {.String, text[start:][:end]}
		case '*':
			start := r.at + 1
			r.at = start
			for r.at < len(text) && is_digit(text[r.at]) {
				r.at += 1
			}
			return {.Star, text[start:r.at]}
		}
		if is_digit(c) || c == '-' || c == '+' || c == '.' {
			start := r.at
			r.at += 1
			for r.at < len(text) {
				d := text[r.at]
				if is_digit(d) || d == '.' || d == 'e' || d == 'E' || ((d == '+' || d == '-') && (text[r.at - 1] == 'e' || text[r.at - 1] == 'E')) {
					r.at += 1
				} else {
					break
				}
			}
			return {.Number, text[start:r.at]}
		}
		if is_letter(c) || c == '_' {
			start := r.at
			for r.at < len(text) && (is_letter(text[r.at]) || is_digit(text[r.at]) || text[r.at] == '_' || text[r.at] == '|' || text[r.at] == '.') {
				r.at += 1
			}
			return {.Word, text[start:r.at]}
		}
		// Anything else cannot start a token: stop rather than loop.
		r.at = len(text)
	}
	return {.End, ""}
}

@(private = "file")
is_digit :: #force_inline proc(c: byte) -> bool {
	return c >= '0' && c <= '9'
}

@(private = "file")
is_letter :: #force_inline proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c >= 0x80
}
