package godotimport

import "core:fmt"
import "core:strings"

// A name as an s&box file or sequence name: lower-case letters, digits and
// underscores.
safe_name :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for c in transmute([]byte)name {
		switch c {
		case 'a' ..= 'z', '0' ..= '9', '_':
			strings.write_byte(&b, c)
		case 'A' ..= 'Z':
			strings.write_byte(&b, c + 32)
		case:
			if strings.builder_len(b) > 0 && !strings.has_suffix(strings.to_string(b), "_") {
				strings.write_byte(&b, '_')
			}
		}
	}
	s := strings.trim(strings.to_string(b), "_")
	if s == "" {
		return fmt.aprintf("unnamed", allocator = allocator)
	}
	return s
}
