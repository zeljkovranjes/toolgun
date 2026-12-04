package kv3

// A KV3 document as a tree that keeps every value's type (ints apart from
// doubles, unsigned apart from signed), flags (resource_name:"x") and binary
// blobs, so it can be changed and written back: what compiled resources decode
// to (binary.odin) and what Smart Port edits and writes (ModelDoc, graphs).
// parse above stays the read-only reader for the splicing writers.

import "core:math"
import "core:strconv"
import "core:strings"

Kind :: enum u8 {
	Null,
	Bool,
	Int,
	UInt,
	Double,
	String,
	Blob,
	Array,
	Object,
}

// A value's flag, written before it: resource_name:"models/x.vmdl".
Flag :: enum u8 {
	None,
	Resource,
	Resource_Name,
	Panorama,
	Sound_Event,
	Sub_Class,
	Entity_Name,
}

FLAG_NAMES := [Flag]string {
	.None          = "",
	.Resource      = "resource",
	.Resource_Name = "resource_name",
	.Panorama      = "panorama",
	.Sound_Event   = "soundevent",
	.Sub_Class     = "subclass",
	.Entity_Name   = "entity_name",
}

Node :: struct {
	kind:    Kind,
	flag:    Flag,
	boolean: bool,
	int:     i64,
	uint:    u64,
	double:  f64,
	text:    string,
	blob:    []byte,
	// An array's items, an object's members in order.
	items:   [dynamic]Node,
	members: [dynamic]Field,
}

Field :: struct {
	key:   string,
	value: Node,
}

// A document: its <!-- kv3 ... --> header line and root.
Document :: struct {
	header: string,
	root:   Node,
}

HEADER_GENERIC :: "<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:generic:version{7412167c-06e9-4698-aff2-e63eb59037e7} -->"

// ---- making values --------------------------------------------------------------

make_object :: proc(allocator := context.allocator) -> Node {
	return {kind = .Object, members = make([dynamic]Field, allocator)}
}

make_array :: proc(allocator := context.allocator) -> Node {
	return {kind = .Array, items = make([dynamic]Node, allocator)}
}

make_string :: proc(s: string) -> Node {
	return {kind = .String, text = s}
}

make_int :: proc(v: i64) -> Node {
	return {kind = .Int, int = v}
}

make_double :: proc(v: f64) -> Node {
	return {kind = .Double, double = v}
}

make_bool :: proc(v: bool) -> Node {
	return {kind = .Bool, boolean = v}
}

// An inline array of doubles.
make_numbers :: proc(values: []f64, allocator := context.allocator) -> Node {
	a := make_array(allocator)
	for v in values {
		append(&a.items, make_double(v))
	}
	return a
}

// ---- reading values -------------------------------------------------------------

// A member by key, or nil.
member :: proc(n: ^Node, key: string) -> ^Node {
	if n == nil || n.kind != .Object {
		return nil
	}
	for &f in n.members {
		if f.key == key {
			return &f.value
		}
	}
	return nil
}

// A string member, "" when absent or not a string.
text_of :: proc(n: ^Node, key: string) -> string {
	m := member(n, key)
	return m != nil && m.kind == .String ? m.text : ""
}

has_text :: proc(n: ^Node, key: string) -> (s: string, ok: bool) {
	m := member(n, key)
	if m == nil || m.kind != .String {
		return "", false
	}
	return m.text, true
}

// Any number as f64 (bools as 0 or 1); fallback when absent.
number :: proc(n: ^Node, fallback: f64 = 0) -> f64 {
	if n == nil {
		return fallback
	}
	#partial switch n.kind {
	case .Int:
		return f64(n.int)
	case .UInt:
		return f64(n.uint)
	case .Double:
		return n.double
	case .Bool:
		return n.boolean ? 1 : 0
	}
	return fallback
}

number_of :: proc(n: ^Node, key: string, fallback: f64 = 0) -> f64 {
	return number(member(n, key), fallback)
}

integer :: proc(n: ^Node, fallback: i64 = 0) -> i64 {
	if n == nil {
		return fallback
	}
	#partial switch n.kind {
	case .Int:
		return n.int
	case .UInt:
		return i64(n.uint)
	case .Double:
		return i64(n.double)
	case .Bool:
		return n.boolean ? 1 : 0
	}
	return fallback
}

integer_of :: proc(n: ^Node, key: string, fallback: i64 = 0) -> i64 {
	return integer(member(n, key), fallback)
}

bool_of :: proc(n: ^Node, key: string) -> bool {
	m := member(n, key)
	if m == nil {
		return false
	}
	#partial switch m.kind {
	case .Bool:
		return m.boolean
	case .Int, .UInt, .Double:
		return number(m) != 0
	}
	return false
}

// An array member's items (empty when absent).
items_of :: proc(n: ^Node, key: string) -> []Node {
	m := member(n, key)
	if m == nil || m.kind != .Array {
		return nil
	}
	return m.items[:]
}

// ---- changing values ------------------------------------------------------------

// Sets a member, replacing one of that key or adding it at the end.
set :: proc(n: ^Node, key: string, value: Node) {
	for &f in n.members {
		if f.key == key {
			f.value = value
			return
		}
	}
	append(&n.members, Field{key, value})
}

remove :: proc(n: ^Node, key: string) {
	for f, i in n.members {
		if f.key == key {
			ordered_remove(&n.members, i)
			return
		}
	}
}

// A deep copy, its containers new (the strings and blobs shared).
clone :: proc(n: Node, allocator := context.allocator) -> Node {
	out := n
	#partial switch n.kind {
	case .Array:
		out.items = make([dynamic]Node, 0, len(n.items), allocator)
		for item in n.items {
			append(&out.items, clone(item, allocator))
		}
	case .Object:
		out.members = make([dynamic]Field, 0, len(n.members), allocator)
		for f in n.members {
			append(&out.members, Field{f.key, clone(f.value, allocator)})
		}
	}
	return out
}

// Same kinds, keys in the same order and same values (flags ignored), as the
// library's KvValue.DeepEquals.
deep_equal :: proc(a, b: ^Node) -> bool {
	if a == nil || b == nil {
		return a == b
	}
	if a.kind != b.kind {
		return false
	}
	switch a.kind {
	case .Null:
		return true
	case .Bool:
		return a.boolean == b.boolean
	case .Int:
		return a.int == b.int
	case .UInt:
		return a.uint == b.uint
	case .Double:
		return a.double == b.double
	case .String:
		return a.text == b.text
	case .Blob:
		return string(a.blob) == string(b.blob)
	case .Array:
		if len(a.items) != len(b.items) {
			return false
		}
		for i in 0 ..< len(a.items) {
			if !deep_equal(&a.items[i], &b.items[i]) {
				return false
			}
		}
		return true
	case .Object:
		if len(a.members) != len(b.members) {
			return false
		}
		for i in 0 ..< len(a.members) {
			if a.members[i].key != b.members[i].key || !deep_equal(&a.members[i].value, &b.members[i].value) {
				return false
			}
		}
		return true
	}
	return false
}

// ---- text -------------------------------------------------------------------------

// Reads a text document into a tree: header, then one value. Strings are
// copied into allocator; the text may be freed after.
parse_document :: proc(text: string, allocator := context.allocator) -> (doc: Document, error: string) {
	context.allocator = allocator
	r := Tree_Reader {
		text = text,
	}
	if strings.has_prefix(r.text, "\xEF\xBB\xBF") {
		r.at = 3
	}
	tree_skip(&r)
	if strings.has_prefix(r.text[r.at:], "<!--") {
		end := strings.index(r.text[r.at:], "-->")
		if end < 0 {
			return {}, "KV3: the header does not end"
		}
		doc.header = strings.clone(r.text[r.at:][:end + 3])
		r.at += end + 3
	}
	doc.root = tree_value(&r)
	if r.error != "" {
		return {}, r.error
	}
	tree_skip(&r)
	if r.at < len(r.text) && r.error == "" {
		return {}, tree_fail(&r, "unexpected text after the root value")
	}
	return doc, ""
}

@(private)
Tree_Reader :: struct {
	text:  string,
	at:    int,
	error: string,
}

@(private)
tree_fail :: proc(r: ^Tree_Reader, message: string) -> string {
	if r.error == "" {
		line := 1 + strings.count(r.text[:min(r.at, len(r.text))], "\n")
		r.error = strings.concatenate({"KV3 line ", int_text(line), ": ", message})
	}
	return r.error
}

@(private)
int_text :: proc(v: int) -> string {
	buffer: [24]byte
	return strings.clone(strconv.write_int(buffer[:], i64(v), 10))
}

@(private)
tree_skip :: proc(r: ^Tree_Reader) {
	for r.at < len(r.text) {
		c := r.text[r.at]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
			r.at += 1
		} else if strings.has_prefix(r.text[r.at:], "//") {
			end := strings.index_byte(r.text[r.at:], '\n')
			r.at = end < 0 ? len(r.text) : r.at + end + 1
		} else if strings.has_prefix(r.text[r.at:], "/*") {
			end := strings.index(r.text[r.at + 2:], "*/")
			r.at = end < 0 ? len(r.text) : r.at + 2 + end + 2
		} else {
			break
		}
	}
}

@(private)
tree_value :: proc(r: ^Tree_Reader) -> Node {
	tree_skip(r)
	if r.at >= len(r.text) {
		tree_fail(r, "a value is missing")
		return {}
	}
	c := r.text[r.at]
	switch c {
	case '{':
		r.at += 1
		n := make_object()
		for {
			tree_skip(r)
			if r.at >= len(r.text) {
				tree_fail(r, "an object does not end")
				return n
			}
			if r.text[r.at] == '}' {
				r.at += 1
				return n
			}
			if r.text[r.at] == ',' {
				r.at += 1
				continue
			}
			key: string
			if r.text[r.at] == '"' {
				s, ok := tree_string(r)
				if !ok {
					tree_fail(r, "a key's string does not end")
					return n
				}
				key = s
			} else {
				key = strings.clone(tree_word(r))
				if key == "" {
					tree_fail(r, "a key is missing")
					return n
				}
			}
			tree_skip(r)
			if r.at >= len(r.text) || r.text[r.at] != '=' {
				tree_fail(r, "'=' is missing after a key")
				return n
			}
			r.at += 1
			v := tree_value(r)
			if r.error != "" {
				return n
			}
			append(&n.members, Field{key, v})
		}
	case '[':
		r.at += 1
		n := make_array()
		for {
			tree_skip(r)
			if r.at >= len(r.text) {
				tree_fail(r, "an array does not end")
				return n
			}
			if r.text[r.at] == ']' {
				r.at += 1
				return n
			}
			if r.text[r.at] == ',' {
				r.at += 1
				continue
			}
			v := tree_value(r)
			if r.error != "" {
				return n
			}
			append(&n.items, v)
		}
	case '"':
		s, ok := tree_string(r)
		if !ok {
			tree_fail(r, "a string does not end")
		}
		return make_string(s)
	case '#':
		if r.at + 1 < len(r.text) && r.text[r.at + 1] == '[' {
			r.at += 2
			bytes := make([dynamic]byte)
			for {
				tree_skip(r)
				if r.at >= len(r.text) {
					tree_fail(r, "a blob does not end")
					return {}
				}
				if r.text[r.at] == ']' {
					r.at += 1
					return {kind = .Blob, blob = bytes[:]}
				}
				if r.at + 1 >= len(r.text) || hex(r.text[r.at]) < 0 || hex(r.text[r.at + 1]) < 0 {
					tree_fail(r, "a blob byte is not hexadecimal")
					return {}
				}
				append(&bytes, byte(hex(r.text[r.at]) << 4 | hex(r.text[r.at + 1])))
				r.at += 2
			}
		}
	}
	if c == '-' || c == '+' || c == '.' || (c >= '0' && c <= '9') {
		start := r.at
		r.at += 1
		for r.at < len(r.text) && is_number_char(r.text[r.at]) {
			r.at += 1
		}
		word := r.text[start:r.at]
		if strings.contains_any(word, ".eE") {
			v, ok := strconv.parse_f64(word)
			if !ok {
				tree_fail(r, "a number cannot be read")
			}
			return make_double(v)
		}
		if v, ok := strconv.parse_i64(word); ok {
			return make_int(v)
		}
		if v, ok := strconv.parse_u64(word); ok {
			return {kind = .UInt, uint = v}
		}
		tree_fail(r, "a number cannot be read")
		return {}
	}
	word := tree_word(r)
	switch word {
	case "true":
		return make_bool(true)
	case "false":
		return make_bool(false)
	case "null":
		return {}
	case "":
		tree_fail(r, "unexpected character")
		return {}
	}
	// flag:value
	if r.at < len(r.text) && r.text[r.at] == ':' {
		r.at += 1
		v := tree_value(r)
		for name, flag in FLAG_NAMES {
			if name != "" && name == word {
				v.flag = flag
			}
		}
		return v
	}
	tree_fail(r, "unexpected word")
	return {}
}

@(private)
tree_word :: proc(r: ^Tree_Reader) -> string {
	start := r.at
	for r.at < len(r.text) {
		c := r.text[r.at]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '.' {
			r.at += 1
		} else {
			break
		}
	}
	return r.text[start:r.at]
}

@(private)
tree_string :: proc(r: ^Tree_Reader) -> (s: string, ok: bool) {
	text := r.text
	if strings.has_prefix(text[r.at:], `"""`) {
		start := r.at + 3
		end := strings.index(text[start:], `"""`)
		if end < 0 {
			return "", false
		}
		r.at = start + end + 3
		body := text[start:][:end]
		// The newline after the opening quotes and before the closing ones
		// belong to the quotes.
		if strings.has_prefix(body, "\r\n") {
			body = body[2:]
		} else if strings.has_prefix(body, "\n") {
			body = body[1:]
		}
		if strings.has_suffix(body, "\r\n") {
			body = body[:len(body) - 2]
		} else if strings.has_suffix(body, "\n") {
			body = body[:len(body) - 1]
		}
		return strings.clone(body), true
	}
	b := strings.builder_make()
	i := r.at + 1
	for i < len(text) && text[i] != '"' {
		c := text[i]
		if c == '\\' && i + 1 < len(text) {
			i += 1
			switch text[i] {
			case 'n':
				c = '\n'
			case 't':
				c = '\t'
			case 'r':
				c = '\r'
			case '0':
				c = 0
			case:
				c = text[i]
			}
		}
		strings.write_byte(&b, c)
		i += 1
	}
	if i >= len(text) {
		return "", false
	}
	r.at = i + 1
	return strings.to_string(b), true
}

// How doubles are written.
Number_Style :: enum u8 {
	// Shortest text that reads back the same, never an exponent (ModelDoc's
	// reader splits 1E-05 into two tokens), always with a point: what the
	// humanoid-retargeter library writes.
	Exact,
	// Six decimals, as ValveResourceFormat's text writer: what a recovered
	// resource read back looks like.
	Six_Decimals,
}

// Writes a document as the library's Kv3.Serialize does: tabs, CRLF, objects
// and arrays of objects as blocks, other arrays inline.
write_document :: proc(doc: Document, style := Number_Style.Exact, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, doc.header != "" ? doc.header : HEADER_GENERIC)
	strings.write_string(&b, "\r\n")
	root := doc.root
	write_block(&b, &root, 0, false, style)
	return strings.to_string(b)
}

@(private)
indent :: proc(b: ^strings.Builder, depth: int) {
	for _ in 0 ..< depth {
		strings.write_byte(b, '\t')
	}
}

@(private)
is_block :: proc(n: ^Node) -> bool {
	if n.kind == .Object {
		return true
	}
	if n.kind != .Array {
		return false
	}
	for &item in n.items {
		if item.kind == .Object || (item.kind == .Array && is_block(&item)) {
			return true
		}
	}
	return false
}

@(private)
write_block :: proc(b: ^strings.Builder, n: ^Node, depth: int, comma: bool, style: Number_Style) {
	indent(b, depth)
	write_flag(b, n)
	if n.kind == .Object {
		strings.write_string(b, "{\r\n")
		for &f in n.members {
			indent(b, depth + 1)
			write_key(b, f.key)
			if is_block(&f.value) {
				strings.write_string(b, " = \r\n")
				write_block(b, &f.value, depth + 1, false, style)
			} else {
				strings.write_string(b, " = ")
				write_scalar(b, &f.value, style)
				strings.write_string(b, "\r\n")
			}
		}
		indent(b, depth)
		strings.write_string(b, comma ? "},\r\n" : "}\r\n")
		return
	}
	strings.write_string(b, "[\r\n")
	for &item in n.items {
		if is_block(&item) {
			write_block(b, &item, depth + 1, true, style)
		} else {
			indent(b, depth + 1)
			write_scalar(b, &item, style)
			strings.write_string(b, ",\r\n")
		}
	}
	indent(b, depth)
	strings.write_string(b, comma ? "],\r\n" : "]\r\n")
}

@(private)
write_flag :: proc(b: ^strings.Builder, n: ^Node) {
	if n.flag != .None {
		strings.write_string(b, FLAG_NAMES[n.flag])
		strings.write_byte(b, ':')
	}
}

@(private)
write_key :: proc(b: ^strings.Builder, key: string) {
	plain := len(key) > 0 && !(key[0] >= '0' && key[0] <= '9')
	for c in transmute([]byte)key {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_') {
			plain = false
		}
	}
	if plain {
		strings.write_string(b, key)
	} else {
		write_quoted(b, key)
	}
}

@(private)
write_quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for c in transmute([]byte)s {
		switch c {
		case '"':
			strings.write_string(b, `\"`)
		case '\'':
			strings.write_string(b, `\'`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\t':
			strings.write_string(b, `\t`)
		case '\r':
			strings.write_string(b, `\r`)
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private)
write_scalar :: proc(b: ^strings.Builder, n: ^Node, style: Number_Style) {
	write_flag(b, n)
	buffer: [64]byte
	switch n.kind {
	case .Null:
		strings.write_string(b, "null")
	case .Bool:
		strings.write_string(b, n.boolean ? "true" : "false")
	case .Int:
		strings.write_string(b, strconv.write_int(buffer[:], n.int, 10))
	case .UInt:
		strings.write_string(b, strconv.write_uint(buffer[:], n.uint, 10))
	case .Double:
		write_double(b, n.double, style)
	case .String:
		write_quoted(b, n.text)
	case .Blob:
		strings.write_string(b, "#[ ")
		digits := "0123456789ABCDEF"
		for v, i in n.blob {
			if i > 0 {
				strings.write_byte(b, ' ')
			}
			strings.write_byte(b, digits[v >> 4])
			strings.write_byte(b, digits[v & 15])
		}
		strings.write_string(b, " ]")
	case .Array:
		if len(n.items) == 0 {
			strings.write_string(b, "[ ]")
			return
		}
		strings.write_string(b, "[ ")
		for &item, i in n.items {
			if i > 0 {
				strings.write_string(b, ", ")
			}
			write_scalar(b, &item, style)
		}
		strings.write_string(b, " ]")
	case .Object:
		// Never inline; is_block sends objects to write_block.
		strings.write_string(b, "{ }")
	}
}

// Writes a double in the given style.
write_double :: proc(b: ^strings.Builder, v: f64, style: Number_Style) {
	value := v
	if math.is_nan(value) || math.is_inf(value) {
		value = 0
	}
	buffer: [400]byte
	if style == .Six_Decimals {
		strings.write_string(b, strconv.write_float(buffer[:], value, 'f', 6, 64, {}))
		return
	}
	// Shortest round trip in plain notation.
	s := strconv.write_float(buffer[:], value, 'f', -1, 64, {})
	strings.write_string(b, s)
	if strings.index_byte(s, '.') < 0 {
		strings.write_string(b, ".0")
	}
}
