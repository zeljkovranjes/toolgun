// The s&box rules toolgun works by: projects, package idents, templates and
// engine installs. Nothing here touches the disk or the environment.
package domain

import "core:strings"

IDENT_MIN :: 2
IDENT_MAX :: 64

// A package reference split into its parts.
Package_Ident :: struct {
	org:     string,
	name:    string,
	version: Maybe(int),
}

// Splits a package ident the way the engine's Package.TryParseIdentParts does:
// org.package or org/package, or an sbox.game or asset.party URL, each with an
// optional #version.
parse_package_ident :: proc(ident: string) -> (parsed: Package_Ident, ok: bool) {
	s := ident
	if s == "" {
		return
	}

	// The URL forms the engine reads, each with the part that ends before the org.
	for url in ([][2]string{{"https://asset.party/", "://asset.party/"}, {"http://asset.party/", "://asset.party/"}, {"https://sbox.game/", "://sbox.game/"}, {"http://sbox.game/", "://sbox.game/"}}) {
		if strings.contains(s, url[0]) {
			i := strings.index(s, url[1])
			if i <= 0 {
				return
			}
			s = s[i + len(url[1]):]
		}
	}

	if strings.contains_rune(s, '#') {
		parts := split_non_empty(s, "#")
		if len(parts) != 2 {
			return
		}
		s = parts[0]
		parsed.version = parse_int(parts[1]) or_return
	}

	if strings.contains_any(s, "./") {
		parts := split_non_empty(s, "./")
		if len(parts) != 2 {
			return
		}
		parsed.org, parsed.name = parts[0], parts[1]
	}

	ok = parsed.org != "" && parsed.name != ""
	return
}

// Whether ident is a valid project ident, as the engine's ProjectConfig.Ident
// declares: 2 to 64 lower case letters, digits, dashes and underscores.
is_valid_project_ident :: proc(ident: string) -> bool {
	if len(ident) < IDENT_MIN || len(ident) > IDENT_MAX {
		return false
	}
	for c in transmute([]byte)ident {
		if !(is_lower_alnum(c) || c == '_' || c == '-') {
			return false
		}
	}
	return true
}

// A project ident from its title, as the launcher and sbox-cli make one: each
// character other than a lower case letter, digit or underscore becomes an
// underscore, underscores are trimmed from the ends, and at most 32 are kept.
ident_from_title :: proc(title: string, allocator := context.allocator) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in title {
		c := r
		if c >= 'A' && c <= 'Z' {
			c += 'a' - 'A'
		}
		if c < 0x80 && (is_lower_alnum(u8(c)) || c == '_') {
			strings.write_rune(&b, c)
		} else if c > 0xFFFF {
			// The engine works in UTF-16, where this character is two.
			strings.write_string(&b, "__")
		} else {
			strings.write_byte(&b, '_')
		}
	}
	ident := strings.trim(strings.to_string(b), "_")
	if len(ident) > 32 {
		ident = ident[:32]
	}
	return strings.clone(ident, allocator)
}

@(private = "file")
is_lower_alnum :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
}

@(private = "file")
split_non_empty :: proc(s, separators: string) -> []string {
	parts := make([dynamic]string, context.temp_allocator)
	start := 0
	for i in 0 ..= len(s) {
		if i == len(s) || strings.index_byte(separators, s[i]) >= 0 {
			if i > start {
				append(&parts, s[start:i])
			}
			start = i + 1
		}
	}
	return parts[:]
}

// An int the way .NET's int.TryParse reads one: surrounding white space and a
// sign allowed, digits only, within 32 bits.
@(private = "file")
parse_int :: proc(text: string) -> (value: int, ok: bool) {
	s := strings.trim_space(text)
	negative := false
	if s != "" && (s[0] == '-' || s[0] == '+') {
		negative = s[0] == '-'
		s = s[1:]
	}
	if s == "" {
		return
	}
	for c in transmute([]byte)s {
		if c < '0' || c > '9' {
			return
		}
		value = value * 10 + int(c - '0')
		if value > 1 << 31 {
			return
		}
	}
	if negative {
		value = -value
	}
	if value < -(1 << 31) || value > (1 << 31) - 1 {
		return 0, false
	}
	return value, true
}
