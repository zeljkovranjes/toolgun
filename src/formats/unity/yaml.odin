// Unity's text serialization: the YAML subset its editor writes for scenes,
// prefabs, materials, animation clips, meshes and avatars (and AssetRipper
// writes the same way). A file is a run of documents, each headed
// `--- !u!<class id> &<file id>` (`stripped` for a prefab instance's
// placeholder), holding one mapping under the class's name. Nodes are kept
// as a tree so a prefab instance's modifications can be applied by property
// path, the way Unity applies them, before any component is read.
package unity

import "core:strconv"
import "core:strings"

Node_Kind :: enum u8 {
	Null,
	Scalar,
	Map,
	Seq,
}

Node :: struct {
	kind:  Node_Kind,
	// A scalar's text, unquoted.
	text:  string,
	// A mapping's keys, in order; items holds their values. A sequence's
	// items only.
	keys:  [dynamic]string,
	items: [dynamic]^Node,
}

Document :: struct {
	class_id:  int,
	file_id:   i64,
	stripped:  bool,
	// The class name the document's mapping sits under (GameObject, Transform).
	type_name: string,
	body:      ^Node,
}

Yaml_File :: struct {
	docs:  []Document,
	// Document index by file id.
	by_id: map[i64]int,
}

// A reference to an object: in the same file (guid empty) or in the asset
// with that guid. file_id 0 is no object.
Ref :: struct {
	file_id: i64,
	guid:    string,
	type:    int,
}

@(private = "file")
Line :: struct {
	indent: int,
	text:   string,
}

@(private = "file")
Parser :: struct {
	lines: []Line,
	at:    int,
}

// Reads every document of a Unity YAML file. Strings in the tree point into
// text, which must outlive it; nodes come from the allocator.
read_yaml :: proc(text: string, allocator := context.allocator) -> (file: Yaml_File, error: string) {
	context.allocator = allocator
	docs := make([dynamic]Document, 0, 64)
	file.by_id = make(map[i64]int, 64)
	lines := make([dynamic]Line, 0, 1024, context.temp_allocator)
	header := -1
	current: Document
	flush :: proc(docs: ^[dynamic]Document, file: ^Yaml_File, current: ^Document, lines: ^[dynamic]Line) {
		if len(lines) > 0 {
			p := Parser{lines[:], 0}
			root := parse_block(&p, lines[0].indent)
			if root != nil && root.kind == .Map && len(root.keys) > 0 {
				current.type_name = root.keys[0]
				current.body = root.items[0]
			}
		}
		if current.body == nil {
			current.body = new(Node)
			current.body.kind = .Map
		}
		file.by_id[current.file_id] = len(docs)
		append(docs, current^)
		clear(lines)
	}
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_right(raw, " \t\r")
		if strings.has_prefix(line, "--- ") || line == "---" {
			if header >= 0 {
				flush(&docs, &file, &current, &lines)
			}
			header = len(docs)
			current = parse_header(line)
			continue
		}
		if len(line) == 0 || line[0] == '%' || header < 0 {
			continue
		}
		indent := 0
		for indent < len(line) && line[indent] == ' ' {
			indent += 1
		}
		if line[indent] == '#' {
			continue
		}
		append(&lines, Line{indent, line[indent:]})
	}
	if header >= 0 {
		flush(&docs, &file, &current, &lines)
	}
	if len(docs) == 0 && !strings.has_prefix(text, "%YAML") {
		return {}, "not a text-serialized Unity file (no YAML documents; set Asset Serialization to Force Text)"
	}
	file.docs = docs[:]
	return
}

// Reads a YAML file with no document headers (a .meta file, a
// ProjectVersion.txt) as one mapping.
read_yaml_plain :: proc(text: string, allocator := context.allocator) -> ^Node {
	context.allocator = allocator
	lines := make([dynamic]Line, 0, 256, context.temp_allocator)
	rest := text
	for raw in strings.split_lines_iterator(&rest) {
		line := strings.trim_right(raw, " \t\r")
		if len(line) == 0 || line[0] == '%' || strings.has_prefix(line, "---") {
			continue
		}
		indent := 0
		for indent < len(line) && line[indent] == ' ' {
			indent += 1
		}
		if line[indent] == '#' {
			continue
		}
		append(&lines, Line{indent, line[indent:]})
	}
	if len(lines) == 0 {
		n := new(Node)
		n.kind = .Map
		return n
	}
	p := Parser{lines[:], 0}
	root := parse_block(&p, lines[0].indent)
	if root == nil {
		root = new(Node)
		root.kind = .Map
	}
	return root
}

// --- !u!4 &259408853 stripped
@(private = "file")
parse_header :: proc(line: string) -> (d: Document) {
	rest := line
	for word in strings.fields_iterator(&rest) {
		switch {
		case strings.has_prefix(word, "!u!"):
			d.class_id, _ = strconv.parse_int(word[3:])
		case strings.has_prefix(word, "&"):
			d.file_id, _ = strconv.parse_i64(word[1:])
		case word == "stripped":
			d.stripped = true
		}
	}
	return
}

@(private = "file")
parse_block :: proc(p: ^Parser, indent: int) -> ^Node {
	if p.at >= len(p.lines) {
		return nil
	}
	line := p.lines[p.at]
	if is_item(line.text) {
		return parse_seq(p, line.indent)
	}
	return parse_map(p, line.indent)
}

@(private = "file")
is_item :: proc(text: string) -> bool {
	return text == "-" || strings.has_prefix(text, "- ")
}

@(private = "file")
parse_map :: proc(p: ^Parser, indent: int) -> ^Node {
	node := new(Node)
	node.kind = .Map
	for p.at < len(p.lines) {
		line := p.lines[p.at]
		if line.indent != indent || is_item(line.text) {
			break
		}
		key, value, is_key := yaml_key(line.text)
		if !is_key {
			// A stray scalar line: skipped, as Unity never writes one here.
			p.at += 1
			continue
		}
		p.at += 1
		child: ^Node
		if value != "" {
			child = parse_inline(p, value, indent)
		} else if p.at < len(p.lines) {
			next := p.lines[p.at]
			switch {
			case next.indent > indent:
				child = parse_block(p, next.indent)
			case next.indent == indent && is_item(next.text):
				child = parse_seq(p, indent)
			}
		}
		if child == nil {
			child = new(Node)
		}
		append(&node.keys, key)
		append(&node.items, child)
	}
	return node
}

@(private = "file")
parse_seq :: proc(p: ^Parser, indent: int) -> ^Node {
	node := new(Node)
	node.kind = .Seq
	for p.at < len(p.lines) {
		line := p.lines[p.at]
		if line.indent != indent || !is_item(line.text) {
			break
		}
		content := line.text == "-" ? "" : strings.trim_left(line.text[2:], " ")
		item: ^Node
		if content == "" {
			p.at += 1
			if p.at < len(p.lines) && p.lines[p.at].indent > indent {
				item = parse_block(p, p.lines[p.at].indent)
			}
		} else if _, _, is_key := yaml_key(content); is_key || is_item(content) {
			// "- key: value" opens a mapping (or "- - x" a sequence) whose
			// first line is this one's rest, at the column it starts in.
			p.lines[p.at] = Line{indent + len(line.text) - len(content), content}
			item = parse_block(p, p.lines[p.at].indent)
		} else {
			p.at += 1
			item = parse_inline(p, content, indent)
		}
		if item == nil {
			item = new(Node)
		}
		append(&node.items, item)
	}
	return node
}

// "key: value" or "key:"; flow collections and quoted scalars are not keys.
@(private = "file")
yaml_key :: proc(s: string) -> (key, value: string, ok: bool) {
	if len(s) == 0 || s[0] == '{' || s[0] == '[' || s[0] == '\'' || s[0] == '"' {
		return
	}
	if i := strings.index(s, ": "); i > 0 {
		return s[:i], strings.trim_space(s[i + 2:]), true
	}
	if s[len(s) - 1] == ':' {
		return s[:len(s) - 1], "", true
	}
	return
}

// A value written on its key's line: a flow collection, a quoted scalar
// (which may run over several lines) or a plain scalar (lines indented
// deeper than its key continue it).
@(private = "file")
parse_inline :: proc(p: ^Parser, value: string, indent: int) -> ^Node {
	switch value[0] {
	case '{', '[':
		// Unity wraps a long flow collection onto deeper lines
		// ("{fileID: 1, guid: …,\n    type: 2}").
		text := value
		if !flow_closed(value) {
			b := strings.builder_make()
			strings.write_string(&b, value)
			for p.at < len(p.lines) && p.lines[p.at].indent > indent && !flow_closed(strings.to_string(b)) {
				strings.write_byte(&b, ' ')
				strings.write_string(&b, p.lines[p.at].text)
				p.at += 1
			}
			text = strings.to_string(b)
		}
		at := 0
		return parse_flow(text, &at)
	case '\'', '"':
		text := value
		if !quote_closed(value) {
			b := strings.builder_make()
			strings.write_string(&b, value)
			for p.at < len(p.lines) {
				next := p.lines[p.at]
				p.at += 1
				if next.text == "" {
					strings.write_byte(&b, '\n')
					continue
				}
				strings.write_byte(&b, ' ')
				strings.write_string(&b, next.text)
				if quote_closed(strings.to_string(b)) {
					break
				}
			}
			text = strings.to_string(b)
		}
		node := new(Node)
		node.kind = .Scalar
		node.text = unquote_scalar(text)
		return node
	}
	text := value
	if p.at < len(p.lines) && p.lines[p.at].indent > indent {
		b := strings.builder_make()
		strings.write_string(&b, value)
		for p.at < len(p.lines) && p.lines[p.at].indent > indent {
			strings.write_byte(&b, ' ')
			strings.write_string(&b, p.lines[p.at].text)
			p.at += 1
		}
		text = strings.to_string(b)
	}
	node := new(Node)
	node.kind = .Scalar
	node.text = text
	return node
}

// Whether a flow collection's brackets all close (Unity writes only plain
// numbers, ids and names in its flow collections).
@(private = "file")
flow_closed :: proc(s: string) -> bool {
	depth := 0
	for c in transmute([]byte)s {
		switch c {
		case '{', '[':
			depth += 1
		case '}', ']':
			depth -= 1
		}
	}
	return depth <= 0
}

@(private = "file")
quote_closed :: proc(s: string) -> bool {
	if len(s) < 2 {
		return false
	}
	q := s[0]
	i := 1
	for i < len(s) {
		c := s[i]
		if q == '"' && c == '\\' {
			i += 2
			continue
		}
		if c == q {
			if q == '\'' && i + 1 < len(s) && s[i + 1] == '\'' {
				i += 2
				continue
			}
			return i == len(s) - 1
		}
		i += 1
	}
	return false
}

@(private = "file")
unquote_scalar :: proc(s: string) -> string {
	if len(s) < 2 {
		return s
	}
	q := s[0]
	body := s[1:len(s) - 1] if s[len(s) - 1] == q else s[1:]
	if q == '\'' {
		if !strings.contains(body, "''") {
			return body
		}
		out, _ := strings.replace_all(body, "''", "'")
		return out
	}
	if !strings.contains_rune(body, '\\') {
		return body
	}
	b := strings.builder_make()
	for i := 0; i < len(body); i += 1 {
		c := body[i]
		if c != '\\' || i + 1 >= len(body) {
			strings.write_byte(&b, c)
			continue
		}
		i += 1
		switch body[i] {
		case 'n':
			strings.write_byte(&b, '\n')
		case 't':
			strings.write_byte(&b, '\t')
		case 'r':
			strings.write_byte(&b, '\r')
		case '0':
			strings.write_byte(&b, 0)
		case 'u', 'x':
			width := body[i] == 'u' ? 4 : 2
			if i + width < len(body) {
				v, ok := strconv.parse_int(body[i + 1:][:width], 16)
				if ok {
					strings.write_rune(&b, rune(v))
					i += width
					continue
				}
			}
			strings.write_byte(&b, body[i])
		case:
			strings.write_byte(&b, body[i])
		}
	}
	return strings.to_string(b)
}

// {fileID: 0}, {x: 1, y: 2}, [], [1, 2], nested.
@(private = "file")
parse_flow :: proc(s: string, at: ^int) -> ^Node {
	skip :: proc(s: string, at: ^int) {
		for at^ < len(s) && (s[at^] == ' ' || s[at^] == '\t') {
			at^ += 1
		}
	}
	scalar :: proc(s: string, at: ^int, stop_colon: bool) -> string {
		skip(s, at)
		if at^ < len(s) && (s[at^] == '\'' || s[at^] == '"') {
			q := s[at^]
			start := at^
			at^ += 1
			for at^ < len(s) {
				if s[at^] == '\\' && q == '"' {
					at^ += 2
					continue
				}
				if s[at^] == q {
					if q == '\'' && at^ + 1 < len(s) && s[at^ + 1] == '\'' {
						at^ += 2
						continue
					}
					at^ += 1
					break
				}
				at^ += 1
			}
			return unquote_scalar(s[start:min(at^, len(s))])
		}
		start := at^
		for at^ < len(s) {
			c := s[at^]
			if c == ',' || c == '}' || c == ']' || (stop_colon && c == ':' && (at^ + 1 >= len(s) || s[at^ + 1] == ' ')) {
				break
			}
			at^ += 1
		}
		return strings.trim_space(s[start:at^])
	}
	skip(s, at)
	node := new(Node)
	if at^ >= len(s) {
		return node
	}
	switch s[at^] {
	case '{':
		node.kind = .Map
		at^ += 1
		for {
			skip(s, at)
			if at^ >= len(s) {
				break
			}
			if s[at^] == '}' {
				at^ += 1
				break
			}
			key := scalar(s, at, true)
			skip(s, at)
			value: ^Node
			if at^ < len(s) && s[at^] == ':' {
				at^ += 1
				skip(s, at)
				value = parse_flow(s, at)
			} else {
				value = new(Node)
			}
			append(&node.keys, key)
			append(&node.items, value)
			skip(s, at)
			if at^ < len(s) && s[at^] == ',' {
				at^ += 1
			}
		}
	case '[':
		node.kind = .Seq
		at^ += 1
		for {
			skip(s, at)
			if at^ >= len(s) {
				break
			}
			if s[at^] == ']' {
				at^ += 1
				break
			}
			append(&node.items, parse_flow(s, at))
			skip(s, at)
			if at^ < len(s) && s[at^] == ',' {
				at^ += 1
			}
		}
	case:
		text := scalar(s, at, false)
		if text != "" {
			node.kind = .Scalar
			node.text = text
		}
	}
	return node
}

// ---- reading values ------------------------------------------------------------

// A mapping's value by key, nil when the node is not a mapping or lacks it.
get :: proc(node: ^Node, key: string) -> ^Node {
	if node == nil || node.kind != .Map {
		return nil
	}
	for k, i in node.keys {
		if k == key {
			return node.items[i]
		}
	}
	return nil
}

// A value down a path of keys: get_in(n, "m_VertexData", "m_Channels").
get_in :: proc(node: ^Node, keys: ..string) -> ^Node {
	n := node
	for k in keys {
		n = get(n, k)
	}
	return n
}

text_of :: proc(node: ^Node, key: string) -> string {
	n := get(node, key)
	return n != nil && n.kind == .Scalar ? n.text : ""
}

as_f32 :: proc(node: ^Node, fallback: f32 = 0) -> f32 {
	if node == nil || node.kind != .Scalar {
		return fallback
	}
	v, ok := strconv.parse_f32(node.text)
	return ok ? v : fallback
}

as_int :: proc(node: ^Node, fallback := 0) -> int {
	if node == nil || node.kind != .Scalar {
		return fallback
	}
	v, ok := strconv.parse_i64(node.text)
	if !ok {
		f, fok := strconv.parse_f64(node.text)
		return fok ? int(f) : fallback
	}
	return int(v)
}

as_i64 :: proc(node: ^Node) -> i64 {
	if node == nil || node.kind != .Scalar {
		return 0
	}
	v, _ := strconv.parse_i64(node.text)
	return v
}

f32_of :: proc(node: ^Node, key: string, fallback: f32 = 0) -> f32 {
	return as_f32(get(node, key), fallback)
}

int_of :: proc(node: ^Node, key: string, fallback := 0) -> int {
	return as_int(get(node, key), fallback)
}

bool_of :: proc(node: ^Node, key: string, fallback := false) -> bool {
	n := get(node, key)
	if n == nil || n.kind != .Scalar {
		return fallback
	}
	return n.text != "0" && n.text != "false"
}

// {x: 1, y: 2, z: 3}
vec3_of :: proc(node: ^Node, key: string, fallback := [3]f32{}) -> [3]f32 {
	n := get(node, key)
	if n == nil || n.kind != .Map {
		return fallback
	}
	return {f32_of(n, "x", fallback.x), f32_of(n, "y", fallback.y), f32_of(n, "z", fallback.z)}
}

vec2_of :: proc(node: ^Node, key: string, fallback := [2]f32{}) -> [2]f32 {
	n := get(node, key)
	if n == nil || n.kind != .Map {
		return fallback
	}
	return {f32_of(n, "x", fallback.x), f32_of(n, "y", fallback.y)}
}

// {x, y, z, w}, Unity's order; identity when absent.
quat_of :: proc(node: ^Node, key: string) -> [4]f32 {
	n := get(node, key)
	if n == nil || n.kind != .Map {
		return {0, 0, 0, 1}
	}
	return {f32_of(n, "x"), f32_of(n, "y"), f32_of(n, "z"), f32_of(n, "w", 1)}
}

// {r, g, b, a}
color_of :: proc(node: ^Node, key: string, fallback := [4]f32{1, 1, 1, 1}) -> [4]f32 {
	n := get(node, key)
	if n == nil || n.kind != .Map {
		return fallback
	}
	return {f32_of(n, "r", fallback.r), f32_of(n, "g", fallback.g), f32_of(n, "b", fallback.b), f32_of(n, "a", fallback.a)}
}

as_ref :: proc(n: ^Node) -> Ref {
	if n == nil || n.kind != .Map {
		return {}
	}
	return {file_id = as_i64(get(n, "fileID")), guid = text_of(n, "guid"), type = int_of(n, "type")}
}

ref_of :: proc(node: ^Node, key: string) -> Ref {
	return as_ref(get(node, key))
}

// A sequence's items, or none.
items_of :: proc(node: ^Node, key: string) -> []^Node {
	n := get(node, key)
	if n == nil || n.kind != .Seq {
		return nil
	}
	return n.items[:]
}

// Bytes from Unity's hex dumps (m_IndexBuffer, _typelessdata).
hex_bytes :: proc(text: string, allocator := context.allocator) -> []byte {
	out := make([]byte, len(text) / 2, allocator)
	nibble :: #force_inline proc(c: byte) -> byte {
		switch c {
		case '0' ..= '9':
			return c - '0'
		case 'a' ..= 'f':
			return c - 'a' + 10
		case 'A' ..= 'F':
			return c - 'A' + 10
		}
		return 0
	}
	for i in 0 ..< len(out) {
		out[i] = nibble(text[2 * i]) << 4 | nibble(text[2 * i + 1])
	}
	return out
}

// ---- changing values (prefab modifications) ---------------------------------------

// Sets a value by Unity's property path ("m_LocalPosition.x",
// "m_Materials.Array.data[0]", "m_Materials.Array.size"), making the
// mappings and sequence items it lacks. value replaces the node there.
set_path :: proc(root: ^Node, path: string, value: ^Node) {
	if root == nil {
		return
	}
	n := root
	rest := path
	for len(rest) > 0 {
		part := rest
		dot := strings.index_byte(rest, '.')
		if dot >= 0 {
			part, rest = rest[:dot], rest[dot + 1:]
		} else {
			rest = ""
		}
		if part == "Array" {
			continue
		}
		if part == "size" && n.kind == .Seq || part == "size" && n.kind == .Null {
			size := as_int(value)
			n.kind = .Seq
			for len(n.items) < size {
				item := new(Node)
				append(&n.items, item)
			}
			resize(&n.items, size)
			return
		}
		if strings.has_prefix(part, "data[") {
			index, _ := strconv.parse_int(strings.trim_suffix(part[5:], "]"))
			if n.kind != .Seq {
				n.kind = .Seq
				clear(&n.keys)
				clear(&n.items)
			}
			for len(n.items) <= index {
				append(&n.items, new(Node))
			}
			if rest == "" {
				n.items[index]^ = value^
				return
			}
			n = n.items[index]
			continue
		}
		if n.kind != .Map {
			n^ = {}
			n.kind = .Map
		}
		child := get(n, part)
		if child == nil {
			child = new(Node)
			append(&n.keys, part)
			append(&n.items, child)
		}
		if rest == "" {
			child^ = value^
			return
		}
		n = child
	}
}

// A deep copy, so an instantiated prefab's changes leave its source alone.
clone_node :: proc(n: ^Node) -> ^Node {
	if n == nil {
		return nil
	}
	c := new(Node)
	c.kind = n.kind
	c.text = n.text
	if n.kind == .Map {
		c.keys = make([dynamic]string, len(n.keys), len(n.keys))
		copy(c.keys[:], n.keys[:])
	}
	if len(n.items) > 0 {
		c.items = make([dynamic]^Node, len(n.items), len(n.items))
		for item, i in n.items {
			c.items[i] = clone_node(item)
		}
	}
	return c
}

scalar_node :: proc(text: string) -> ^Node {
	n := new(Node)
	n.kind = .Scalar
	n.text = text
	return n
}

ref_node :: proc(r: Ref) -> ^Node {
	n := new(Node)
	n.kind = .Map
	append(&n.keys, "fileID", "guid", "type")
	buf := make([]byte, 24)
	append(&n.items, scalar_node(strconv.write_int(buf, r.file_id, 10)), scalar_node(r.guid), scalar_node(""))
	return n
}
