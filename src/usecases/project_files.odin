package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"

// Whether a file is in a project, also through a link on the way to it.
project_holds :: proc(s: Services, project, path: string) -> bool {
	return domain.path_inside(path, project) ||
	       project != "" && path != "" && domain.path_inside(s.files.absolute_path(path, context.temp_allocator), s.files.absolute_path(project, context.temp_allocator))
}

// Whether a file is among a project's assets (domain.path_in_assets), also
// through a link on the way to it: what is made of it can stay beside it.
project_assets_hold :: proc(s: Services, project, path: string) -> bool {
	return domain.path_in_assets(path, project) ||
	       project != "" && path != "" && domain.path_in_assets(s.files.absolute_path(path, context.temp_allocator), s.files.absolute_path(project, context.temp_allocator))
}

// Whether a file that exists is a tool's own, to be written again.
Own_Output :: proc(s: Services, path, source: string) -> bool

// Where a tool's new file goes (domain.project_output). With a project open,
// name is numbered until no file but the tool's own is there. beside keeps it
// next to a source from elsewhere too, for a model another cannot pull in
// from a different project.
project_output_path :: proc(s: Services, project, source, name, extension: string, beside := false, own: Own_Output = nil, allocator := context.allocator) -> string {
	if project == "" {
		return domain.project_output("", source, name, extension, allocator = allocator)
	}
	into := beside || project_assets_hold(s, project, source) ? "" : project
	for i := 1;; i += 1 {
		numbered := i == 1 ? name : fmt.tprintf("%s_%d", name, i)
		path := domain.project_output(into, source, numbered, extension, allocator = context.temp_allocator)
		if !project_output_taken(s, path) || own != nil && own(s, path, source) {
			if ODIN_OS == .Windows {
				path, _ = strings.replace_all(path, "/", "\\", context.temp_allocator)
			}
			return strings.clone(path, allocator)
		}
	}
}

// A name no file in the folder has: name, name_2, name_3.
project_free_name :: proc(s: Services, folder, name, extension: string, allocator := context.allocator) -> string {
	for i := 1;; i += 1 {
		numbered := i == 1 ? name : fmt.tprintf("%s_%d", name, i)
		if !project_output_taken(s, fmt.tprintf("%s/%s%s", folder, numbered, extension)) {
			return strings.clone(numbered, allocator)
		}
	}
}

// A folder in a project's Assets as an output is written to it: one that is
// there in other capitals is that one, and a new one is in lower case. s&box
// asks for a model's materials so, and on Linux finds them in no other folder.
asset_output_folder :: proc(s: Services, assets, folder: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	at, rest := assets, folder
	for part in strings.split_iterator(&rest, "/") {
		if part == "" {
			continue
		}
		name := part
		if s.files.kind(join({at, part}, context.temp_allocator)) == .Missing {
			name = strings.to_lower(part, context.temp_allocator)
			entries, _ := s.files.list_directory(at, context.temp_allocator)
			for e in entries {
				if e.kind == .Directory && strings.equal_fold(e.name, part) {
					name = e.name
					break
				}
			}
		}
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, name)
		at = join({at, name}, context.temp_allocator)
	}
	return strings.to_string(b)
}

// A model can also be there only as compiled.
@(private = "file")
project_output_taken :: proc(s: Services, path: string) -> bool {
	return s.files.kind(path) != .Missing || s.files.kind(strings.concatenate({path, "_c"}, context.temp_allocator)) != .Missing
}

// The model a tool starts with: the one last worked on in the project, while
// it is there and the tool can read it. "" for none.
project_model_for :: proc(s: Services, project, kept: string, reads: []string, bones: bool) -> string {
	m := domain.project_model_read(kept)
	if !domain.project_model_fits(m, reads, bones) || !project_holds(s, project, m.path) || s.files.kind(m.path) != .File {
		return ""
	}
	return m.path
}

// A model with its pieces made of the same file before is replaced.
breakable_own_output :: proc(s: Services, path, source: string) -> bool {
	_, record, found := breakable_saved(s, path, context.temp_allocator)
	return found && record.source == s.files.absolute_path(source, context.temp_allocator)
}

// What the Rigger saves by default. A file that is not among the open
// project's assets goes there, in a folder of its own among its models.
rig_export_request_for :: proc(s: Services, character: ^domain.Rig_Character, source, project: string, allocator := context.allocator) -> domain.Rig_Export_Request {
	context.allocator = allocator
	folder := filepath.dir(source)
	name := domain.rig_export_default_name(character.name)
	if project != "" && !project_assets_hold(s, project, source) {
		assets := join({project, "Assets"})
		return rig_export_default(s, character, assets, join({assets, "models", name}))
	}
	if assets := rig_export_assets_root(s, folder); assets != "" {
		return rig_export_default(s, character, assets, join({assets, domain.RIG_EXPORT_FOLDER}))
	}
	return {strings.concatenate({name, "_rigged"}), folder, domain.RIG_EXPORT_DEFAULT_FORMATS}
}
