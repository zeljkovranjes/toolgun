// KeyValues3 text, the format of s&box's model documents (.vmdl), their prefabs,
// skeletons (.skel) and clips (.clip). Edits to a file the user owns splice
// text into it at the spans member_span and item_spans give; write.odin
// writes a whole tree, for documents made anew (the rigger's models).
package kv3

import "core:strconv"
import "core:strings"

// A KV3 value. nil is null; flagged values (resource:"x") keep their string.
// Numbers written without a point or exponent are i64, the others f64.
Value :: union {
	bool,
	f64,
	i64,
	string,
	Array,
	Object,
	Blob,
}

Array :: []Value

// Members in file order.
Object :: []Member

Member :: struct {
	key:   string,
	value: Value,
	// Where the member's key starts in the text, for splicing next to it.
	at:    int,
}

Blob :: distinct []byte

// Reads a document: an optional <!-- kv3 ... --> header, then one value.
// Strings without escapes point into text.
parse :: proc(text: string, allocator := context.allocator) -> (root: Value, error: string) {
	context.allocator = allocator
	r := Reader {
		text = text,
	}
	skip(&r)
	if strings.has_prefix(r.text[r.at:], "<!--") {
		end := strings.index(r.text[r.at:], "-->")
		if end < 0 {
			return nil, "KV3: the header does not end"
		}
		r.at += end + 3
	}
	root = read_value(&r)
	if r.error != "" {
		return nil, r.error
	}
	return root, ""
}

// A member's value by key, or nil.
get :: proc(v: Value, key: string) -> Value {
	o, ok := v.(Object)
	if !ok {
		return nil
	}
	for m in o {
		if m.key == key {
			return m.value
		}
	}
	return nil
}

get_string :: proc(v: Value, key: string) -> string {
	s, _ := get(v, key).(string)
	return s
}

get_number :: proc(v: Value, key: string, fallback: f64) -> f64 {
	n, ok := value_number(get(v, key))
	return ok ? n : fallback
}

// A number of either kind as f64.
value_number :: proc(v: Value) -> (n: f64, ok: bool) {
	#partial switch x in v {
	case f64:
		return x, true
	case i64:
		return f64(x), true
	}
	return 0, false
}

get_array :: proc(v: Value, key: string) -> Array {
	a, _ := get(v, key).(Array)
	return a
}

get_bool :: proc(v: Value, key: string) -> bool {
	b, _ := get(v, key).(bool)
	return b
}

// Where a member's value lies in the text it was parsed from: [start, end).
member_span :: proc(text: string, member: Member) -> (start, end: int, ok: bool) {
	r := Reader {
		text = text,
		at   = member.at,
	}
	if r.at < len(text) && text[r.at] == '"' {
		if _, read := read_string(&r); !read {
			return
		}
	} else {
		read_word(&r)
	}
	skip(&r)
	if r.at >= len(text) || text[r.at] != '=' {
		return
	}
	r.at += 1
	skip(&r)
	start = r.at
	read_value_in_temp(&r)
	return start, r.at, r.error == ""
}

// The items of the array whose '[' is at start, each [start, end), and where
// the array's ']' is.
item_spans :: proc(text: string, start: int, allocator := context.allocator) -> (items: [][2]int, close: int, ok: bool) {
	if start >= len(text) || text[start] != '[' {
		return
	}
	r := Reader {
		text = text,
		at   = start + 1,
	}
	list := make([dynamic][2]int, allocator)
	for {
		skip(&r)
		if r.at >= len(text) {
			return
		}
		switch text[r.at] {
		case ']':
			return list[:], r.at, true
		case ',':
			r.at += 1
			continue
		}
		from := r.at
		read_value_in_temp(&r)
		if r.error != "" {
			return
		}
		append(&list, [2]int{from, r.at})
	}
}

@(private)
read_value_in_temp :: proc(r: ^Reader) {
	context.allocator = context.temp_allocator
	read_value(r)
}

@(private)
Reader :: struct {
	text:  string,
	at:    int,
	error: string,
}

@(private)
fail :: proc(r: ^Reader, message: string) -> Value {
	if r.error == "" {
		line := 1 + strings.count(r.text[:min(r.at, len(r.text))], "\n")
		buffer: [20]byte
		r.error = strings.concatenate({"KV3: ", message, " on line ", strconv.write_int(buffer[:], i64(line), 10)})
	}
	r.at = len(r.text)
	return nil
}

// Skips spaces and // and /* */ comments.
@(private)
skip :: proc(r: ^Reader) {
	text := r.text
	for r.at < len(text) {
		c := text[r.at]
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' {
			r.at += 1
		} else if c == '/' && r.at + 1 < len(text) && text[r.at + 1] == '/' {
			for r.at < len(text) && text[r.at] != '\n' {
				r.at += 1
			}
		} else if c == '/' && r.at + 1 < len(text) && text[r.at + 1] == '*' {
			end := strings.index(text[r.at + 2:], "*/")
			r.at = end < 0 ? len(text) : r.at + 2 + end + 2
		} else {
			return
		}
	}
}

@(private)
read_value :: proc(r: ^Reader) -> Value {
	skip(r)
	if r.at >= len(r.text) {
		return fail(r, "a value is missing")
	}
	c := r.text[r.at]
	switch c {
	case '{':
		r.at += 1
		return read_object(r)
	case '[':
		r.at += 1
		return read_array(r)
	case '"':
		s, ok := read_string(r)
		if !ok {
			return fail(r, "a string does not end")
		}
		return s
	case '#':
		if r.at + 1 < len(r.text) && r.text[r.at + 1] == '[' {
			r.at += 2
			return read_blob(r)
		}
	}
	if c == '-' || c == '+' || c == '.' || (c >= '0' && c <= '9') {
		start := r.at
		integer := true
		for r.at < len(r.text) && is_number_char(r.text[r.at]) {
			d := r.text[r.at]
			integer &&= d != '.' && d != 'e' && d != 'E'
			r.at += 1
		}
		if integer {
			if value, ok := strconv.parse_i64(r.text[start:r.at]); ok {
				return value
			}
		}
		value, ok := strconv.parse_f64(r.text[start:r.at])
		if !ok {
			return fail(r, "a number does not parse")
		}
		return value
	}
	word := read_word(r)
	switch word {
	case "true":
		return true
	case "false":
		return false
	case "null":
		return nil
	case "":
		return fail(r, "unexpected character")
	}
	// A flagged value: resource:"path", soundevent:"name", ...
	if r.at < len(r.text) && r.text[r.at] == ':' {
		r.at += 1
		return read_value(r)
	}
	return fail(r, "unexpected word")
}

@(private)
read_object :: proc(r: ^Reader) -> Value {
	members := make([dynamic]Member)
	for {
		skip(r)
		if r.at >= len(r.text) {
			return fail(r, "an object does not end")
		}
		if r.text[r.at] == '}' {
			r.at += 1
			return Object(members[:])
		}
		if r.text[r.at] == ',' {
			r.at += 1
			continue
		}
		at := r.at
		key: string
		if r.text[r.at] == '"' {
			ok: bool
			if key, ok = read_string(r); !ok {
				return fail(r, "a key does not end")
			}
		} else {
			key = read_word(r)
			if key == "" {
				return fail(r, "a key is missing")
			}
		}
		skip(r)
		if r.at >= len(r.text) || r.text[r.at] != '=' {
			return fail(r, "'=' is missing")
		}
		r.at += 1
		value := read_value(r)
		if r.error != "" {
			return nil
		}
		append(&members, Member{key = key, value = value, at = at})
	}
}

@(private)
read_array :: proc(r: ^Reader) -> Value {
	items := make([dynamic]Value)
	for {
		skip(r)
		if r.at >= len(r.text) {
			return fail(r, "an array does not end")
		}
		switch r.text[r.at] {
		case ']':
			r.at += 1
			return Array(items[:])
		case ',':
			r.at += 1
			continue
		}
		value := read_value(r)
		if r.error != "" {
			return nil
		}
		append(&items, value)
	}
}

@(private)
read_blob :: proc(r: ^Reader) -> Value {
	data := make([dynamic]byte)
	high := -1
	for r.at < len(r.text) {
		c := r.text[r.at]
		r.at += 1
		if c == ']' {
			return Blob(data[:])
		}
		digit := hex(c)
		if digit < 0 {
			continue
		}
		if high < 0 {
			high = digit
		} else {
			append(&data, byte(high << 4 | digit))
			high = -1
		}
	}
	return fail(r, "a blob does not end")
}

@(private)
hex :: proc(c: byte) -> int {
	switch c {
	case '0' ..= '9':
		return int(c - '0')
	case 'a' ..= 'f':
		return int(c - 'a' + 10)
	case 'A' ..= 'F':
		return int(c - 'A' + 10)
	}
	return -1
}

@(private)
read_string :: proc(r: ^Reader) -> (s: string, ok: bool) {
	text := r.text
	if strings.has_prefix(text[r.at:], `"""`) {
		start := r.at + 3
		end := strings.index(text[start:], `"""`)
		if end < 0 {
			return "", false
		}
		r.at = start + end + 3
		return text[start:][:end], true
	}
	start := r.at + 1
	escaped := false
	i := start
	for i < len(text) && text[i] != '"' {
		if text[i] == '\\' {
			escaped = true
			i += 1
		}
		i += 1
	}
	if i >= len(text) {
		return "", false
	}
	r.at = i + 1
	raw := text[start:i]
	if !escaped {
		return raw, true
	}
	b := strings.builder_make(0, len(raw))
	for k := 0; k < len(raw); k += 1 {
		c := raw[k]
		if c == '\\' && k + 1 < len(raw) {
			k += 1
			switch raw[k] {
			case 'n':
				c = '\n'
			case 't':
				c = '\t'
			case 'r':
				c = '\r'
			case '0':
				c = 0
			case:
				c = raw[k]
			}
		}
		strings.write_byte(&b, c)
	}
	return strings.to_string(b), true
}

@(private)
read_word :: proc(r: ^Reader) -> string {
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
is_number_char :: proc(c: byte) -> bool {
	return (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '+' || c == 'e' || c == 'E'
}
