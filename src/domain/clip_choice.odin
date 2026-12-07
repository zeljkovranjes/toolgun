package domain

import "core:path/filepath"
import "core:strings"

// Which clips a port takes: every one, or those --only names, less those
// --exclude names. A pattern matches a clip's name or its asset path, case
// aside, with * and ? as wildcards (Walk_*, models/citizen_human/*).
Clip_Choice :: struct {
	only:    []string,
	exclude: []string,
}

clip_choice_any :: proc(c: Clip_Choice) -> bool {
	return len(c.only) > 0 || len(c.exclude) > 0
}

clip_chosen :: proc(c: Clip_Choice, name: string, path := "") -> bool {
	if len(c.only) > 0 && !choice_matches(c.only, name, path) {
		return false
	}
	return !choice_matches(c.exclude, name, path)
}

@(private = "file")
choice_matches :: proc(patterns: []string, name, path: string) -> bool {
	if len(patterns) == 0 {
		return false
	}
	lower_name := strings.to_lower(name, context.temp_allocator)
	lower_path, _ := strings.replace_all(strings.to_lower(path, context.temp_allocator), `\`, "/", context.temp_allocator)
	for p in patterns {
		pattern := strings.to_lower(strings.trim_space(p), context.temp_allocator)
		if pattern == "" {
			continue
		}
		if pattern == lower_name || pattern == lower_path {
			return true
		}
		if m, _ := filepath.match(pattern, lower_name); m {
			return true
		}
		if lower_path != "" {
			if m, _ := filepath.match(pattern, lower_path); m {
				return true
			}
		}
	}
	return false
}

// Names given as a comma list (--only a,b,c), or read from a file of one
// per line (--only @list.txt), blank lines and # comments left out.
choice_list :: proc(text: string, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	for line in strings.split_lines(text, context.temp_allocator) {
		for part in strings.split(line, ",", context.temp_allocator) {
			item := strings.trim_space(part)
			if item != "" && !strings.has_prefix(item, "#") {
				append(&out, strings.clone(item, allocator))
			}
		}
	}
	return out[:]
}
