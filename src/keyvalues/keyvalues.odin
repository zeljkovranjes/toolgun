// Valve's KeyValues text format, as in Steam's libraryfolders.vdf and
// appmanifest_*.acf files.
package keyvalues

import "core:strings"

// A key with either a string value or child nodes.
Node :: struct {
	key:      string,
	value:    string,
	children: [dynamic]Node,
}

// Reads KeyValues text into a root node whose children are the top-level keys.
// Platform conditionals such as [$WIN32] are skipped.
parse :: proc(text: string, allocator := context.allocator) -> (root: Node, ok: bool) {
	context.allocator = allocator
	r := Reader{text = text}
	ok = read_block(&r, &root, false)
	return
}

// The first child with this key, matched without regard to case as Steam does.
find :: proc(node: Node, key: string) -> (child: Node, found: bool) {
	for c in node.children {
		if strings.equal_fold(c.key, key) {
			return c, true
		}
	}
	return {}, false
}

@(private)
Reader :: struct {
	text:  string,
	i:     int,
	// Where the last token began.
	start: int,
}

@(private)
Token :: enum {
	End,
	String,
	Open,
	Close,
}

@(private = "file")
read_block :: proc(r: ^Reader, node: ^Node, closing: bool) -> bool {
	for {
		kind, key := next(r) or_return
		switch kind {
		case .End:
			return !closing
		case .Close:
			return closing
		case .Open:
			return false
		case .String:
			child := Node{key = key}
			value_kind, value := next(r) or_return
			switch value_kind {
			case .String:
				child.value = value
			case .Open:
				read_block(r, &child, true) or_return
			case .Close, .End:
				return false
			}
			append(&node.children, child)
		}
	}
}

@(private)
next :: proc(r: ^Reader) -> (kind: Token, text: string, ok: bool) {
	s := r.text
	for r.i < len(s) {
		c := s[r.i]
		switch {
		case c == ' ' || c == '\t' || c == '\r' || c == '\n':
			r.i += 1
		case c == '/' && r.i + 1 < len(s) && s[r.i + 1] == '/':
			for r.i < len(s) && s[r.i] != '\n' {
				r.i += 1
			}
		case c == '[':
			end := strings.index_byte(s[r.i:], ']')
			if end < 0 {
				return .End, "", false
			}
			r.i += end + 1
		case c == '{':
			r.start = r.i
			r.i += 1
			return .Open, "", true
		case c == '}':
			r.start = r.i
			r.i += 1
			return .Close, "", true
		case c == '"':
			r.start = r.i
			return read_quoted(r)
		case:
			start := r.i
			r.start = start
			for r.i < len(s) && !strings.contains_rune(" \t\r\n\"{}", rune(s[r.i])) {
				r.i += 1
			}
			return .String, strings.clone(s[start:r.i]), true
		}
	}
	return .End, "", true
}

@(private = "file")
read_quoted :: proc(r: ^Reader) -> (kind: Token, text: string, ok: bool) {
	s := r.text
	b := strings.builder_make()
	r.i += 1
	for r.i < len(s) {
		c := s[r.i]
		if c == '"' {
			r.i += 1
			return .String, strings.to_string(b), true
		}
		if c == '\\' && r.i + 1 < len(s) {
			r.i += 1
			switch s[r.i] {
			case 'n':
				c = '\n'
			case 't':
				c = '\t'
			case:
				c = s[r.i]
			}
		}
		strings.write_byte(&b, c)
		r.i += 1
	}
	return .End, "", false
}
