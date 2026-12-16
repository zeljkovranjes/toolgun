package usecases

import "core:fmt"
import "core:path/filepath"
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

// What create_project would make, and each argument's problem: the GUI shows
// the path to be made and the problems under their fields before anything is
// written.
Project_Plan :: struct {
	template:       domain.Template,
	title:          string,
	ident:          string,
	folder:         string,
	sbproj:         string,
	template_error: string,
	title_error:    string,
	folder_error:   string,
}

plan_ok :: proc(plan: Project_Plan) -> bool {
	return plan.template_error == "" && plan.title_error == "" && plan.folder_error == ""
}

// The first problem of a plan, for a single message.
plan_error :: proc(plan: Project_Plan) -> string {
	switch {
	case plan.template_error != "":
		return plan.template_error
	case plan.title_error != "":
		return plan.title_error
	}
	return plan.folder_error
}

// Plans a project in a new folder named after its ident inside folder (the
// working directory when empty). An empty template_name takes the first
// template. templates may be passed when already listed.
plan_project :: proc(s: Services, engine_path, title, template_name, folder: string, templates: []domain.Template = nil, allocator := context.allocator) -> (plan: Project_Plan) {
	context.allocator = allocator

	templates := templates
	if templates == nil {
		templates = list_templates(s, engine_path)
	}
	found := false
	if len(templates) == 0 {
		plan.template_error = fmt.aprintf("no project templates in %s", domain.engine_templates_path(engine_path))
	} else if template_name == "" {
		plan.template, found = templates[0], true
	} else if plan.template, found = domain.find_template(templates, template_name); !found {
		names := make([dynamic]string, context.temp_allocator)
		for t in templates {
			append(&names, t.name)
		}
		plan.template_error = fmt.aprintf("no template named '%s'; use one of: %s", template_name, strings.join(names[:], ", ", context.temp_allocator))
	}

	plan.title = strings.trim_space(title)
	plan.ident = domain.ident_from_title(plan.title)
	if plan.ident == "" {
		plan.title_error = fmt.aprintf("'%s' has no letters or digits to make a project ident from", plan.title)
	} else {
		plan.title_error = domain.title_problem(plan.title)
		if plan.title_error == "" && !domain.is_valid_project_ident(plan.ident) {
			plan.title_error = fmt.aprintf("'%s' makes a project ident shorter than %d characters", plan.title, domain.IDENT_MIN)
		}
	}

	plan.folder = s.files.absolute_path(folder == "" ? s.env.working_directory(context.temp_allocator) : folder, context.allocator)
	if plan.ident != "" {
		path := join({plan.folder, plan.ident})
		plan.sbproj = join({path, strings.concatenate({plan.ident, domain.PROJECT_EXTENSION}, context.temp_allocator)})
		if kind := s.files.kind(plan.folder); kind == .File || kind == .Other {
			plan.folder_error = fmt.aprintf("%s is not a folder", plan.folder)
		} else if _, exists := s.files.stat(path, context.temp_allocator); exists {
			plan.folder_error = fmt.aprintf("%s already exists", path)
		}
	}
	return
}

// A new project made the way the launcher and sbox-cli --new make one, from a
// plan without problems: the template's files, its .sbproj and the engine's
// .gitignore. Titles the engine refuses are refused here too, so a new project
// passes project check.
create_project :: proc(s: Services, engine_path, title, template_name, folder: string, allocator := context.allocator) -> (sbproj: string, template: domain.Template, error: string, ok: bool) {
	context.allocator = allocator
	plan := plan_project(s, engine_path, title, template_name, folder)
	if !plan_ok(plan) {
		return "", plan.template, plan_error(plan), false
	}
	template = plan.template
	path := filepath.dir(plan.sbproj)
	// A destination below the template would be discovered by the copy itself.
	for parent := plan.folder; ; parent = filepath.dir(parent) {
		if s.files.same(parent, template.path) {
			return "", template, "the new project cannot be inside its template", false
		}
		if parent == filepath.dir(parent) {
			break
		}
	}
	// Write into a sibling first: failed copies don't leave half a project,
	// and cleanup never removes the final path if another program created it.
	partial := strings.concatenate({path, ".toolgun-partial"}, context.temp_allocator)
	if _, exists := s.files.stat(partial, context.temp_allocator); exists {
		return "", template, fmt.aprintf("%s already exists; move it aside before trying again", partial), false
	}
	if !s.files.make_directory(partial) {
		return "", template, fmt.aprintf("could not create %s", partial), false
	}
	defer if !ok {
		s.files.remove_tree(partial)
	}

	if !copy_template(s, template.path, partial, plan.ident, plan.title) {
		return "", template, fmt.aprintf("could not copy the %s template into %s", template.name, path), false
	}

	config := domain.new_project_config(template, plan.ident, plan.title)
	staged := join({partial, filepath.base(plan.sbproj)}, context.temp_allocator)
	if !s.files.write_file(staged, transmute([]byte)jsondoc.to_string(config, context.temp_allocator)) {
		return "", template, fmt.aprintf("could not write %s", plan.sbproj), false
	}

	gitignore := join({domain.engine_templates_path(engine_path, context.temp_allocator), domain.TEMPLATE_GITIGNORE})
	target := join({partial, ".gitignore"})
	if s.files.kind(gitignore) == .File && s.files.kind(target) == .Missing {
		if !s.files.copy_file(gitignore, target) {
			return "", template, fmt.aprintf("could not write %s", target), false
		}
	}
	if _, exists := s.files.stat(path, context.temp_allocator); exists || !s.files.rename(partial, path) {
		return "", template, fmt.aprintf("could not put the new project at %s", path), false
	}
	remember_project(s, plan.sbproj)
	sbproj, ok = plan.sbproj, true
	return
}

// Copies a template folder, replacing $ident in names and $ident and $title in
// C# and JSON files. The template's own .sbproj and hidden folders stay behind.
@(private = "file")
copy_template :: proc(s: Services, from, to, ident, title: string) -> bool {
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
				replacement := title
				if strings.has_suffix(entry.name, ".json") && strings.contains(string(data), "$title") {
					quoted := jsondoc.to_string(title, context.temp_allocator)
					replacement = quoted[1:len(quoted) - 1]
				}
				text := domain.template_substitute(string(data), ident, replacement, context.temp_allocator)
				s.files.write_file(target, transmute([]byte)text) or_return
			} else {
				s.files.copy_file(source, target) or_return
			}
		case .Directory:
			if entry.link || strings.has_prefix(entry.name, ".") {
				continue
			}
			child := join({to, domain.template_target_name(entry.name, ident, context.temp_allocator)}, context.temp_allocator)
			s.files.make_directory(child) or_return
			copy_template(s, source, child, ident, title) or_return
		case .Missing, .Other:
		}
	}
	return true
}
