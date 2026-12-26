package jsondoc

import "core:fmt"
import "core:strings"

// Writes a value the way the engine writes project files: indented by two
// spaces, empty arrays and objects on one line, and characters outside ASCII
// as they are.
to_string :: proc(value: Value, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	write(&b, value, 0)
	return strings.to_string(b)
}

@(private = "file")
write :: proc(b: ^strings.Builder, value: Value, depth: int) {
	switch v in value {
	case nil:
		strings.write_string(b, "null")
	case bool:
		strings.write_string(b, v ? "true" : "false")
	case Number:
		strings.write_string(b, string(v))
	case string:
		write_quoted(b, v)
	case Array:
		if len(v) == 0 {
			strings.write_string(b, "[]")
			return
		}
		strings.write_byte(b, '[')
		for item, i in v {
			write_break(b, depth + 1)
			write(b, item, depth + 1)
			if i < len(v) - 1 {
				strings.write_byte(b, ',')
			}
		}
		write_break(b, depth)
		strings.write_byte(b, ']')
	case Object:
		if len(v) == 0 {
			strings.write_string(b, "{}")
			return
		}
		strings.write_byte(b, '{')
		for member, i in v {
			write_break(b, depth + 1)
			write_quoted(b, member.key)
			strings.write_string(b, ": ")
			write(b, member.value, depth + 1)
			if i < len(v) - 1 {
				strings.write_byte(b, ',')
			}
		}
		write_break(b, depth)
		strings.write_byte(b, '}')
	}
}

// The value as JSON without any line break, for a protocol that takes one
// message a line.
to_line :: proc(value: Value, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	write_line(&b, value)
	return strings.to_string(b)
}

@(private = "file")
write_line :: proc(b: ^strings.Builder, value: Value) {
	switch v in value {
	case Object:
		strings.write_byte(b, '{')
		for member, i in v {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			write_quoted(b, member.key)
			strings.write_byte(b, ':')
			write_line(b, member.value)
		}
		strings.write_byte(b, '}')
	case Array:
		strings.write_byte(b, '[')
		for item, i in v {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			write_line(b, item)
		}
		strings.write_byte(b, ']')
	case string:
		write_quoted(b, v)
	case Number:
		strings.write_string(b, string(v))
	case bool:
		strings.write_string(b, v ? "true" : "false")
	case:
		strings.write_string(b, "null")
	}
}

@(private = "file")
write_break :: proc(b: ^strings.Builder, depth: int) {
	strings.write_byte(b, '\n')
	for _ in 0 ..< depth {
		strings.write_string(b, "  ")
	}
}

@(private = "file")
write_quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case '\b':
			strings.write_string(b, `\b`)
		case '\f':
			strings.write_string(b, `\f`)
		case 0 ..< 0x20:
			fmt.sbprintf(b, `\u%04X`, c)
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}
