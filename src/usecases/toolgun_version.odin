package usecases

import "core:path/filepath"
import "core:strings"

import "../version"

// Only packaged builds carry VERSION. Never replace a developer's build
// directory based on its name or the latest release number.
toolgun_version :: proc(s: Services) -> string {
	exe := s.env.executable_path(context.temp_allocator)
	if exe == "" {
		return ""
	}
	data, ok := s.files.read_file(join({filepath.dir(exe), "VERSION"}, context.temp_allocator), context.temp_allocator)
	text := strings.trim_space(string(data))
	if !ok || !version.valid(text) {
		return ""
	}
	return strings.clone(text)
}
