package usecases

import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"

// The project templates of an install, in the order the launcher shows them.
// A template whose file cannot be read is left out, as the launcher does.
list_templates :: proc(s: Services, engine_path: string, allocator := context.allocator) -> []domain.Template {
	context.allocator = allocator
	folder := domain.engine_templates_path(engine_path)
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return nil
	}

	templates: [dynamic]domain.Template
	for entry in entries {
		if entry.kind != .Directory {
			continue
		}
		path := join({folder, entry.name})
		data, read := s.files.read_file(join({path, domain.TEMPLATE_CONFIG}), context.allocator)
		if !read {
			continue
		}
		value, _, parsed := jsondoc.parse(string(data))
		config, is_object := value.(jsondoc.Object)
		if !parsed || !is_object {
			continue
		}
		if template, is_template := domain.template_from_config(strings.clone(entry.name), path, config); is_template {
			append(&templates, template)
		}
	}
	domain.sort_templates(templates[:])
	return templates[:]
}

// A new project made the way the launcher and sbox-cli --new make one: in a new
// folder named after its ident inside folder (the working directory when
// empty), with the template's files, its .sbproj and the engine's .gitignore.
// An empty template_name takes the first template.
create_project :: proc(s: Services, engine_path, title, template_name, folder: string, allocator := context.allocator) -> (sbproj: string, template: domain.Template, error: string, ok: bool) {
	context.allocator = allocator

	templates := list_templates(s, engine_path)
	if len(templates) == 0 {
		return "", {}, fmt.aprintf("no project templates in %s", domain.engine_templates_path(engine_path)), false
	}
	if template_name == "" {
		template = templates[0]
	} else if template, ok = domain.find_template(templates, template_name); !ok {
		names := make([dynamic]string, context.temp_allocator)
		for t in templates {
			append(&names, t.name)
		}
		return "", {}, fmt.aprintf("no template named '%s'; use one of: %s", template_name, strings.join(names[:], ", ", context.temp_allocator)), false
	}

	clean_title := strings.trim_space(title)
	ident := domain.ident_from_title(clean_title)
	if ident == "" {
		return "", template, fmt.aprintf("'%s' has no letters or digits to make a project ident from", clean_title), false
	}

	parent := s.files.absolute_path(folder == "" ? s.env.working_directory(context.temp_allocator) : folder, context.allocator)
	path := join({parent, ident})
	if s.files.kind(path) != .Missing {
		return "", template, fmt.aprintf("%s already exists", path), false
	}

	if !copy_template(s, template.path, path, ident, clean_title) {
		return "", template, fmt.aprintf("could not copy the %s template into %s", template.name, path), false
	}

	config := domain.new_project_config(template, ident, clean_title)
	sbproj = join({path, strings.concatenate({ident, domain.PROJECT_EXTENSION}, context.temp_allocator)})
	if !s.files.write_file(sbproj, transmute([]byte)jsondoc.to_string(config, context.temp_allocator)) {
		return "", template, fmt.aprintf("could not write %s", sbproj), false
	}

	gitignore := join({domain.engine_templates_path(engine_path, context.temp_allocator), domain.TEMPLATE_GITIGNORE})
	target := join({path, ".gitignore"})
	if s.files.kind(gitignore) == .File && s.files.kind(target) == .Missing {
		if !s.files.copy_file(gitignore, target) {
			return "", template, fmt.aprintf("could not write %s", target), false
		}
	}

	return sbproj, template, "", true
}

// Copies a template folder, replacing $ident in names and $ident and $title in
// C# and JSON files. The template's own .sbproj and hidden folders stay behind.
@(private = "file")
copy_template :: proc(s: Services, from, to, ident, title: string) -> bool {
	s.files.make_directory(to) or_return
	entries := s.files.list_directory(from, context.temp_allocator) or_return

	for entry in entries {
		source := join({from, entry.name}, context.temp_allocator)
		switch entry.kind {
		case .File:
			if entry.name == domain.TEMPLATE_CONFIG {
				continue
			}
			target := join({to, domain.template_target_name(entry.name, ident, context.temp_allocator)}, context.temp_allocator)
			if domain.template_substitutes(entry.name) {
				data := s.files.read_file(source, context.temp_allocator) or_return
				text := domain.template_substitute(string(data), ident, title, context.temp_allocator)
				s.files.write_file(target, transmute([]byte)text) or_return
			} else {
				s.files.copy_file(source, target) or_return
			}
		case .Directory:
			if strings.has_prefix(entry.name, ".") {
				continue
			}
			copy_template(s, source, join({to, entry.name}, context.temp_allocator), ident, title) or_return
		case .Missing, .Other:
		}
	}
	return true
}
