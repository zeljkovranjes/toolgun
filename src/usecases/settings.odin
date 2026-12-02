package usecases

import "core:strings"

import "../jsondoc"

// toolgun's settings, in its config folder.
@(private = "file")
SETTINGS_FILE :: "settings.json"

@(private = "file")
ENGINE_SETTING :: "engine"

// The install the user chose, or "" when none was.
saved_engine :: proc(s: Services, allocator := context.allocator) -> string {
	settings := read_settings(s)
	return strings.clone(string_setting(settings, ENGINE_SETTING), allocator)
}

// Remembers an install for later runs. Other settings in the file are kept.
save_engine :: proc(s: Services, path: string) -> bool {
	folder := s.env.config_directory(context.temp_allocator)
	if folder == "" || !s.files.make_directory(folder) {
		return false
	}
	settings := read_settings(s)
	jsondoc.set(&settings, ENGINE_SETTING, path)
	text := jsondoc.to_string(settings, context.temp_allocator)
	return s.files.write_file(join({folder, SETTINGS_FILE}, context.temp_allocator), transmute([]byte)text)
}

@(private = "file")
read_settings :: proc(s: Services) -> jsondoc.Object {
	context.allocator = context.temp_allocator
	folder := s.env.config_directory(context.allocator)
	if folder == "" {
		return nil
	}
	data, ok := s.files.read_file(join({folder, SETTINGS_FILE}), context.allocator)
	if !ok {
		return nil
	}
	value, _, _ := jsondoc.parse(string(data))
	settings, _ := value.(jsondoc.Object)
	return settings
}

@(private = "file")
string_setting :: proc(settings: jsondoc.Object, key: string) -> string {
	value, _ := jsondoc.get(settings, key)
	s, _ := value.(string)
	return s
}
