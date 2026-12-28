package domain

import "core:path/filepath"
import "core:path/slashpath"
import "core:strings"

// Whether a path lies in a folder, by the two names alone. A folder is not in
// itself. any_case takes names that differ only in case for one file, as
// Windows and macOS do.
path_inside :: proc(path, folder: string, any_case := ODIN_OS != .Linux) -> bool {
	if path == "" || folder == "" {
		return false
	}
	inner := strings.trim_right(plain_path(path), "/")
	outer := strings.trim_right(plain_path(folder), "/")
	if len(inner) <= len(outer) || inner[len(outer)] != '/' {
		return false
	}
	head := inner[:len(outer)]
	return any_case ? strings.equal_fold(head, outer) : head == outer
}

@(private = "file")
plain_path :: proc(path: string) -> string {
	slashed, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return slashpath.clean(slashed, context.temp_allocator)
}

// Where a tool puts a new file made of source. One from outside the open
// project gets a folder of its own among the project's models; everything
// else stays beside its source.
project_output :: proc(project, source, name, extension: string, any_case := ODIN_OS != .Linux, allocator := context.allocator) -> string {
	if project == "" || path_inside(source, project, any_case) {
		return strings.concatenate({folder_of(source), "/", name, extension}, allocator)
	}
	return strings.concatenate({strings.trim_right(project, "/\\"), "/Assets/models/", name, "/", name, extension}, allocator)
}

// A Windows path reads as one everywhere.
@(private = "file")
folder_of :: proc(path: string) -> string {
	if folder := filepath.dir(path); folder != "" && folder != "." {
		return folder
	}
	cut := strings.last_index_byte(path, '\\')
	return cut >= 0 ? path[:cut] : "."
}

// The model files one tool leaves for the next: those that hold a mesh.
MODEL_FILES := [?]string{".vmdl", ".fbx", ".glb", ".gltf", ".vrm", ".obj", ".dmx", ".pmx", ".pmd"}

// The model last worked on in a project. A static one has no bones, which
// some tools need.
Project_Model :: struct {
	path:   string,
	static: bool,
}

@(private = "file")
STATIC_MODEL :: "static|"

// As the settings keep it, in one text.
project_model_text :: proc(m: Project_Model, allocator := context.allocator) -> string {
	return strings.concatenate({m.static ? STATIC_MODEL : "", m.path}, allocator)
}

project_model_read :: proc(text: string) -> Project_Model {
	path := strings.trim_prefix(text, STATIC_MODEL)
	return {path = path, static = len(path) < len(text)}
}

// Whether a tool that reads these files, and may need bones, takes a model.
project_model_fits :: proc(m: Project_Model, reads: []string, bones: bool) -> bool {
	if m.path == "" || bones && m.static {
		return false
	}
	extension := filepath.ext(m.path)
	for e in reads {
		if strings.equal_fold(e, extension) {
			return true
		}
	}
	return false
}
