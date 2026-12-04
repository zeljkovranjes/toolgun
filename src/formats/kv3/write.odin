package kv3

import "core:math"
import "core:strconv"
import "core:strings"

// Writes a document in the style of shipped .vmdl files, as humanoid-rigger's
// Kv3.Serialize does: the header line, then the root object; tabs, "key = "
// before every value, block values on the lines below their key, object
// array entries each followed by a comma, scalar arrays inline, CRLF line
// ends. The root must be an object; a non-finite number fails.
serialize :: proc(header: string, root: Value, allocator := context.allocator) -> (text: string, error: string) {
	object, ok := root.(Object)
	if !ok {
		return "", "KV3: the root must be an object"
	}
	w := Text_Writer {
		b = strings.builder_make(allocator),
	}
	strings.write_string(&w.b, header)
	strings.write_string(&w.b, "\r\n")
	object_block(&w, object, 0, false)
	if w.error != "" {
		strings.builder_destroy(&w.b)
		return "", w.error
	}
	return strings.to_string(w.b), ""
}

// A document's header: everything from its "<!--" to the "-->" that closes it.
header_of :: proc(text: string) -> string {
	start := strings.index(text, "<!--")
	if start < 0 {
		return ""
	}
	end := strings.index(text[start:], "-->")
	if end < 0 {
		return ""
	}
	return text[start:][:end + 3]
}

@(private = "file")
Text_Writer :: struct {
	b:     strings.Builder,
	error: string,
}

@(private = "file")
indent :: proc(w: ^Text_Writer, depth: int) {
	for _ in 0 ..< depth {
		strings.write_byte(&w.b, '\t')
	}
}

@(private = "file")
object_block :: proc(w: ^Text_Writer, o: Object, depth: int, trailing_comma: bool) {
	indent(w, depth)
	strings.write_string(&w.b, "{\r\n")
	for m in o {
		pair(w, m.key, m.value, depth + 1)
	}
	indent(w, depth)
	strings.write_string(&w.b, trailing_comma ? "},\r\n" : "}\r\n")
}

@(private = "file")
pair :: proc(w: ^Text_Writer, key: string, value: Value, depth: int) {
	indent(w, depth)
	if is_identifier(key) {
		strings.write_string(&w.b, key)
	} else {
		quote(w, key)
	}
	#partial switch v in value {
	case Object:
		strings.write_string(&w.b, " = \r\n")
		object_block(w, v, depth, false)
		return
	case Array:
		if is_block_array(v) {
			strings.write_string(&w.b, " = \r\n")
			array_block(w, v, depth, false)
			return
		}
	}
	strings.write_string(&w.b, " = ")
	scalar(w, value)
	strings.write_string(&w.b, "\r\n")
}

@(private = "file")
array_block :: proc(w: ^Text_Writer, a: Array, depth: int, trailing_comma: bool) {
	indent(w, depth)
	strings.write_string(&w.b, "[\r\n")
	for item in a {
		#partial switch v in item {
		case Object:
			object_block(w, v, depth + 1, true)
			continue
		case Array:
			if is_block_array(v) {
				array_block(w, v, depth + 1, true)
				continue
			}
		}
		indent(w, depth + 1)
		scalar(w, item)
		strings.write_string(&w.b, ",\r\n")
	}
	indent(w, depth)
	strings.write_string(&w.b, trailing_comma ? "],\r\n" : "]\r\n")
}

// Arrays holding objects or block arrays take several lines; arrays of
// scalars (and of inline arrays) stay on one.
@(private = "file")
is_block_array :: proc(a: Array) -> bool {
	for item in a {
		#partial switch v in item {
		case Object:
			return true
		case Array:
			if is_block_array(v) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
scalar :: proc(w: ^Text_Writer, value: Value) {
	buffer: [64]byte
	switch v in value {
	case nil:
		strings.write_string(&w.b, "null")
	case bool:
		strings.write_string(&w.b, v ? "true" : "false")
	case i64:
		strings.write_string(&w.b, strconv.write_int(buffer[:], v, 10))
	case f64:
		if math.is_nan(v) || math.is_inf(v) {
			if w.error == "" {
				w.error = "KV3: a number is not finite"
			}
			strings.write_string(&w.b, "0.0")
			return
		}
		strings.write_string(&w.b, double_text(buffer[:], v))
	case string:
		quote(w, v)
	case Array:
		if len(v) == 0 {
			strings.write_string(&w.b, "[ ]")
			return
		}
		strings.write_string(&w.b, "[ ")
		for item, i in v {
			if i > 0 {
				strings.write_string(&w.b, ", ")
			}
			scalar(w, item)
		}
		strings.write_string(&w.b, " ]")
	case Object, Blob:
		if w.error == "" {
			w.error = "KV3: an object or blob cannot be written inline"
		}
	}
}

// .NET's round-trip "R" form of a double: the shortest digits that read back
// the same, with an exponent ("E+15", "E-05") outside 1e-4 <= |v| < 1e15, and
// ".0" added when neither a point nor an exponent appears.
double_text :: proc(buffer: []byte, v: f64) -> string {
	return dotnet_number(buffer, v, 64, true)
}

// .NET's "R" (shortest round-trip) form of a double (bits 64) or a float (bits
// 32), with ".0" added to whole numbers when point_zero is set.
dotnet_number :: proc(buffer: []byte, v: f64, bits: int, point_zero := false) -> string {
	if v == 0 {
		if point_zero {
			return math.sign_bit(v) ? "-0.0" : "0.0"
		}
		return math.sign_bit(v) ? "-0" : "0"
	}
	digits_buffer: [32]byte
	// The shortest round-trip digits and the decimal exponent, from the 'e' form.
	e := strconv.write_float(digits_buffer[:], v, 'e', -1, bits)
	negative := e[0] == '-'
	body := e[1:] if (e[0] == '-' || e[0] == '+') else e
	mark := strings.index_byte(body, 'e')
	mantissa := body[:mark]
	exponent, _ := strconv.parse_int(body[mark + 1:])
	digits: [32]byte
	count := 0
	for c in transmute([]byte)mantissa {
		if c != '.' {
			digits[count] = c
			count += 1
		}
	}
	for count > 1 && digits[count - 1] == '0' {
		count -= 1
	}
	out := buffer[:0]
	push :: proc(out: ^[]byte, buffer: []byte, c: byte) {
		buffer[len(out^)] = c
		out^ = buffer[:len(out^) + 1]
	}
	if negative {
		push(&out, buffer, '-')
	}
	if exponent >= 15 || exponent < -4 {
		push(&out, buffer, digits[0])
		if count > 1 {
			push(&out, buffer, '.')
			for k in 1 ..< count {
				push(&out, buffer, digits[k])
			}
		}
		push(&out, buffer, 'E')
		push(&out, buffer, exponent < 0 ? '-' : '+')
		magnitude := abs(exponent)
		if magnitude < 10 {
			push(&out, buffer, '0')
		}
		number_buffer: [8]byte
		for c in transmute([]byte)strconv.write_int(number_buffer[:], i64(magnitude), 10) {
			push(&out, buffer, c)
		}
		return string(out)
	}
	if exponent < 0 {
		push(&out, buffer, '0')
		push(&out, buffer, '.')
		for _ in 0 ..< -exponent - 1 {
			push(&out, buffer, '0')
		}
		for k in 0 ..< count {
			push(&out, buffer, digits[k])
		}
		return string(out)
	}
	for k in 0 ..= exponent {
		push(&out, buffer, k < count ? digits[k] : '0')
	}
	if count > exponent + 1 {
		push(&out, buffer, '.')
		for k in exponent + 1 ..< count {
			push(&out, buffer, digits[k])
		}
	} else if point_zero {
		push(&out, buffer, '.')
		push(&out, buffer, '0')
	}
	return string(out)
}

@(private = "file")
quote :: proc(w: ^Text_Writer, value: string) {
	strings.write_byte(&w.b, '"')
	for i in 0 ..< len(value) {
		c := value[i]
		switch c {
		case '"':
			strings.write_string(&w.b, `\"`)
		case '\'':
			strings.write_string(&w.b, `\'`)
		case '\\':
			strings.write_string(&w.b, `\\`)
		case '\n':
			strings.write_string(&w.b, `\n`)
		case '\t':
			strings.write_string(&w.b, `\t`)
		case '\r':
			strings.write_string(&w.b, `\r`)
		case:
			strings.write_byte(&w.b, c)
		}
	}
	strings.write_byte(&w.b, '"')
}

@(private = "file")
is_identifier :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	first := s[0]
	if !(is_letter(first) || first == '_') {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if !(is_letter(c) || (c >= '0' && c <= '9') || c == '_') {
			return false
		}
	}
	return true
}

@(private = "file")
is_letter :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c >= 0x80
}

// ---- building trees ------------------------------------------------------------

// The value at key, by reference, so it can be changed in place; nil when
// the object has no such member.
member_ref :: proc(o: Object, key: string) -> ^Value {
	for &m in o {
		if m.key == key {
			return &m.value
		}
	}
	return nil
}

// Sets key to value: in place when the object has the key, else appended
// (which may move the object, hence the pointer).
object_set :: proc(o: ^Object, key: string, value: Value, allocator := context.allocator) {
	if ref := member_ref(o^, key); ref != nil {
		ref^ = value
		return
	}
	grown := make([]Member, len(o^) + 1, allocator)
	copy(grown, o^)
	grown[len(o^)] = Member {
		key   = key,
		value = value,
		at    = -1,
	}
	o^ = grown
}

// The array with value added at its end.
appended :: proc(a: Array, value: Value, allocator := context.allocator) -> Array {
	grown := make([]Value, len(a) + 1, allocator)
	copy(grown, a)
	grown[len(a)] = value
	return grown
}
