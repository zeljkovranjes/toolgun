package domain

import "core:strings"

import "../jsondoc"

PROJECT_EXTENSION :: ".sbproj"

// The project types the engine knows (ProjectConfig.Type).
PROJECT_TYPES :: [?]string{"game", "map", "menu", "tool", "library", "addon", "content"}

// An s&box project: its .sbproj file and what the file holds, in its order.
Project :: struct {
	path:      string,
	directory: string,
	config:    jsondoc.Object,
}

// What a project's settings come to once the engine fills in its defaults
// (ProjectConfig.Init): a missing Org is local, a missing Ident is the folder's
// name in lower case, and a map without a PrimaryAsset is content.
Project_Settings :: struct {
	title:              string,
	type:               string,
	org:                string,
	ident:              string,
	summary:            string,
	startup_scene:      string,
	parent_package:     string,
	package_references: []string,
}

project_settings :: proc(project: Project, allocator := context.allocator) -> (settings: Project_Settings) {
	context.allocator = allocator
	config := project.config
	metadata := object_member(config, "Metadata")

	settings.title = string_member(config, "Title")
	settings.type = string_member(config, "Type")
	settings.org = string_member(config, "Org")
	settings.ident = string_member(config, "Ident")
	settings.summary = string_member(metadata, "Summary")
	settings.startup_scene = string_member(metadata, "StartupScene")
	settings.parent_package = string_member(metadata, "ParentPackage")
	settings.package_references = string_list_member(config, "PackageReferences")

	if _, has_org := non_null_member(config, "Org"); !has_org {
		settings.org = "local"
	}
	if _, has_ident := non_null_member(config, "Ident"); !has_ident {
		settings.ident = strings.to_lower(base_name(project.directory))
	}
	if settings.type == "map" && strings.trim_space(string_member(metadata, "PrimaryAsset")) == "" {
		settings.type = "content"
	}
	return
}

// org.ident, as packages are referred to.
full_ident :: proc(settings: Project_Settings, allocator := context.allocator) -> string {
	return strings.concatenate({settings.org, ".", settings.ident}, allocator)
}

is_project_type :: proc(type: string) -> bool {
	for known in PROJECT_TYPES {
		if type == known {
			return true
		}
	}
	return false
}

// A member's value unless it is missing or null.
non_null_member :: proc(object: jsondoc.Object, key: string) -> (value: jsondoc.Value, found: bool) {
	value = jsondoc.get(object, key) or_return
	return value, value != nil
}

// A string member, or "" when it is missing or not a string.
string_member :: proc(object: jsondoc.Object, key: string) -> string {
	value, _ := jsondoc.get(object, key)
	s, _ := value.(string)
	return s
}

// An object member, or an empty object when it is missing or not an object.
object_member :: proc(object: jsondoc.Object, key: string) -> jsondoc.Object {
	value, _ := jsondoc.get(object, key)
	o, _ := value.(jsondoc.Object)
	return o
}

// The strings of a list member, skipping anything that is not a string.
string_list_member :: proc(object: jsondoc.Object, key: string, allocator := context.allocator) -> []string {
	value, _ := jsondoc.get(object, key)
	array, _ := value.(jsondoc.Array)
	list := make([dynamic]string, 0, len(array), allocator)
	for item in array {
		if s, is_string := item.(string); is_string {
			append(&list, s)
		}
	}
	return list[:]
}

// The last element of a path, with either separator.
base_name :: proc(path: string) -> string {
	trimmed := strings.trim_right(path, "/\\")
	i := strings.last_index_any(trimmed, "/\\")
	return trimmed[i + 1:]
}
