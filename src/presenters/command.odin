package presenters

import "core:strings"

// A command as one line a shell runs unchanged: arguments with spaces, quotes or
// other special characters are put in single quotes.
command_line :: proc(command: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for arg, i in command {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		write_quoted(&b, arg)
	}
	return strings.to_string(b)
}

// The toolgun command that does what a screen does, for copying.
toolgun_command :: proc(args: ..string) -> string {
	command := make([dynamic]string, 0, len(args) + 1, context.temp_allocator)
	append(&command, "toolgun")
	append(&command, ..args)
	return command_line(command[:])
}

@(private = "file")
write_quoted :: proc(b: ^strings.Builder, arg: string) {
	plain := arg != ""
	for c in transmute([]byte)arg {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || strings.index_byte("-_./:=@%+,", c) >= 0) {
			plain = false
			break
		}
	}
	if plain {
		strings.write_string(b, arg)
		return
	}
	strings.write_byte(b, '\'')
	for c in transmute([]byte)arg {
		if c == '\'' {
			strings.write_string(b, `'\''`)
		} else {
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '\'')
}
