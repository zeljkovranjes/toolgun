package usecases

import "core:strings"

import "../jsondoc"

// toolgun's settings, in its config folder.
@(private = "file")
SETTINGS_FILE :: "settings.json"

@(private = "file")
ENGINE_SETTING :: "engine"

@(private = "file")
RECENT_SETTING :: "recent_projects"

// How many recent projects are kept.
RECENT_LIMIT :: 20

@(private = "file")
HOOK_SETTING :: "hook"

// Whether toolgun's hook is enabled, and whether the user explicitly saved a choice.
hook_setting :: proc(s: Services) -> (enabled: bool, explicitly_set: bool) {
	value, ok := jsondoc.get(read_settings(s), HOOK_SETTING)
	if !ok {
		return false, false
	}
	on, is_bool := value.(bool)
	return on, is_bool
}

// Whether toolgun's hook goes into the s&box programs toolgun starts.
hook_enabled :: proc(s: Services) -> bool {
	on, _ := hook_setting(s)
	return on
}

@(private)
save_hook_enabled :: proc(s: Services, on: bool) -> bool {
	settings := read_settings(s)
	jsondoc.set(&settings, HOOK_SETTING, on)
	return write_settings(s, settings)
}

// The install the user chose, or "" when none was.
saved_engine :: proc(s: Services, allocator := context.allocator) -> string {
	value, _ := jsondoc.get(read_settings(s), ENGINE_SETTING)
	text, _ := value.(string)
	return strings.clone(text, allocator)
}

// Remembers an install for later runs. Other settings in the file are kept.
save_engine :: proc(s: Services, path: string) -> bool {
	settings := read_settings(s)
	jsondoc.set(&settings, ENGINE_SETTING, path)
	return write_settings(s, settings)
}

// The .sbproj files opened or made with toolgun, the latest first.
recent_projects :: proc(s: Services, allocator := context.allocator) -> []string {
	value, _ := jsondoc.get(read_settings(s), RECENT_SETTING)
	array, _ := value.(jsondoc.Array)
	list := make([dynamic]string, 0, len(array), allocator)
	for item in array {
		if path, ok := item.(string); ok {
			append(&list, strings.clone(path, allocator))
		}
	}
	return list[:]
}

// Puts a project first in the recent list, keeping RECENT_LIMIT.
remember_project :: proc(s: Services, sbproj: string) -> bool {
	context.allocator = context.temp_allocator
	settings := read_settings(s)
	recent := make(jsondoc.Array)
	append(&recent, sbproj)
	for path in recent_projects(s) {
		if path != sbproj && len(recent) < RECENT_LIMIT {
			append(&recent, path)
		}
	}
	jsondoc.set(&settings, RECENT_SETTING, recent)
	return write_settings(s, settings)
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
write_settings :: proc(s: Services, settings: jsondoc.Object) -> bool {
	folder := s.env.config_directory(context.temp_allocator)
	if folder == "" || !s.files.make_directory(folder) {
		return false
	}
	text := jsondoc.to_string(settings, context.temp_allocator)
	return s.files.write_file(join({folder, SETTINGS_FILE}, context.temp_allocator), transmute([]byte)text)
}
