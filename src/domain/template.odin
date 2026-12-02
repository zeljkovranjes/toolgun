package domain

import "core:slice"
import "core:strconv"
import "core:strings"

import "../jsondoc"

// The project file inside a template folder. It is read for the new project's
// settings rather than copied.
TEMPLATE_CONFIG :: "$ident.sbproj"

// The .gitignore the engine gives new projects, next to the template folders.
TEMPLATE_GITIGNORE :: "template.gitignore"

// A project template of an s&box install: a folder whose $ident.sbproj has
// Metadata.ProjectTemplate, as the launcher requires.
Template :: struct {
	name:        string,
	path:        string,
	config:      jsondoc.Object,
	title:       string,
	type:        string,
	description: string,
	order:       int,
}

// The template a folder's $ident.sbproj describes, or not ok when it has no
// Metadata.ProjectTemplate.
template_from_config :: proc(name, path: string, config: jsondoc.Object) -> (template: Template, ok: bool) {
	display_value := jsondoc.get(object_member(config, "Metadata"), "ProjectTemplate") or_return
	display := display_value.(jsondoc.Object) or_return

	template = Template {
		name        = name,
		path        = path,
		config      = config,
		title       = string_member(config, "Title"),
		type        = string_member(config, "Type"),
		description = string_member(display, "Description"),
	}
	if order, is_number := jsondoc.get(display, "Order"); is_number {
		if n, parsed := order.(jsondoc.Number); parsed {
			template.order, _ = strconv.parse_int(string(n), 10)
		}
	}
	return template, true
}

// Orders templates as the launcher shows them.
sort_templates :: proc(templates: []Template) {
	slice.stable_sort_by(templates, proc(a, b: Template) -> bool {return a.order < b.order})
}

// The template with this name, matched without regard to case.
find_template :: proc(templates: []Template, name: string) -> (template: Template, found: bool) {
	for t in templates {
		if strings.equal_fold(t.name, name) {
			return t, true
		}
	}
	return {}, false
}

// The new project's settings: the template's, with the new ident and title, a
// local org, game when the template names no type, and no ProjectTemplate.
new_project_config :: proc(template: Template, ident, title: string, allocator := context.allocator) -> jsondoc.Object {
	context.allocator = allocator
	config := jsondoc.clone(template.config).(jsondoc.Object)
	jsondoc.set(&config, "Ident", strings.clone(ident))
	jsondoc.set(&config, "Title", strings.clone(title))
	jsondoc.set(&config, "Org", string("local"))
	if type, found := jsondoc.get(config, "Type"); !found || type == nil {
		jsondoc.set(&config, "Type", string("game"))
	}
	for &member in config {
		if member.key == "Metadata" {
			if metadata, ok := &member.value.(jsondoc.Object); ok {
				jsondoc.remove(metadata, "ProjectTemplate")
			}
		}
	}
	return config
}

// A template file's name in the new project.
template_target_name :: proc(name, ident: string, allocator := context.allocator) -> string {
	result, _ := strings.replace_all(name, "$ident", ident, allocator)
	return result
}

// Whether a template file has $ident and $title replaced inside it: C# and JSON
// files do.
template_substitutes :: proc(name: string) -> bool {
	return strings.has_suffix(name, ".cs") || strings.has_suffix(name, ".json")
}

template_substitute :: proc(text, ident, title: string, allocator := context.allocator) -> string {
	titled, _ := strings.replace_all(text, "$title", title, context.temp_allocator)
	result, _ := strings.replace_all(titled, "$ident", ident, allocator)
	return result
}
