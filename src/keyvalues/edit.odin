package keyvalues

import "core:strings"

// The value at path (keys from the top, matched without regard to case), or
// not found. A path ending at a block is not a value.
get_value :: proc(text: string, path: []string, allocator := context.allocator) -> (value: string, found: bool) {
	context.allocator = allocator
	root := parse(text) or_return
	node := root
	for key in path {
		node = find(node, key) or_return
	}
	return node.value, len(node.children) == 0
}

// The text with the value at path set, everything else in it as it was:
// Steam's own files (localconfig.vdf) are edited in place. Blocks on the path
// that are missing are made, below the first key of path, which must exist.
set_value :: proc(text: string, path: []string, value: string, allocator := context.allocator) -> (edited: string, ok: bool) {
	context.allocator = allocator
	if len(path) < 2 {
		return
	}
	r := Reader{text = text}
	depth := 0
	for {
		kind, key := next(&r) or_return
		switch kind {
		case .End:
			// The first key of path is not in the file.
			return
		case .Open:
			return
		case .Close:
			if depth == 0 {
				return
			}
			// The block at depth ends without the next key: add the rest of path here.
			line := line_start(text, r.start)
			indent := text[line:r.start]
			insert := missing(path[depth:], value, indent)
			return strings.concatenate({text[:line], insert, text[line:]}), true
		case .String:
			value_kind, _ := next(&r) or_return
			value_start, value_end := r.start, r.i
			matches := strings.equal_fold(key, path[depth])
			switch value_kind {
			case .String:
				if matches && depth == len(path) - 1 {
					return strings.concatenate({text[:value_start], quote(value), text[value_end:]}), true
				}
			case .Open:
				if matches && depth < len(path) - 1 {
					depth += 1
				} else {
					skip_block(&r) or_return
				}
			case .Close, .End:
				return
			}
		}
	}
}

@(private = "file")
skip_block :: proc(r: ^Reader) -> bool {
	depth := 1
	for depth > 0 {
		kind, _ := next(r) or_return
		switch kind {
		case .Open:
			depth += 1
		case .Close:
			depth -= 1
		case .End:
			return false
		case .String:
		}
	}
	return true
}

@(private = "file")
line_start :: proc(text: string, at: int) -> int {
	i := strings.last_index_byte(text[:at], '\n')
	return i + 1
}

// The lines for keys[0] { keys[1] { … "last" "value" } }, indented one tab
// more than indent, in Steam's layout.
@(private = "file")
missing :: proc(keys: []string, value: string, indent: string) -> string {
	b := strings.builder_make()
	inner := strings.concatenate({indent, "\t"}, context.temp_allocator)
	if len(keys) == 1 {
		strings.write_string(&b, inner)
		strings.write_string(&b, quote(keys[0]))
		strings.write_string(&b, "\t\t")
		strings.write_string(&b, quote(value))
		strings.write_byte(&b, '\n')
		return strings.to_string(b)
	}
	strings.write_string(&b, inner)
	strings.write_string(&b, quote(keys[0]))
	strings.write_byte(&b, '\n')
	strings.write_string(&b, inner)
	strings.write_string(&b, "{\n")
	strings.write_string(&b, missing(keys[1:], value, inner))
	strings.write_string(&b, inner)
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

// A quoted string, with backslashes and quotes escaped as the parser reads them.
@(private = "file")
quote :: proc(s: string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '"')
	for c in transmute([]byte)s {
		if c == '"' || c == '\\' {
			strings.write_byte(&b, '\\')
		}
		strings.write_byte(&b, c)
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}
