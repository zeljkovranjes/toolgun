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

// Whether two paths name one file, by the names alone: a dialog on Windows
// gives them with other slashes than a project's list has.
same_path :: proc(a, b: string, any_case := ODIN_OS != .Linux) -> bool {
	if a == "" || b == "" {
		return false
	}
	if a == b {
		return true
	}
	one, other := plain_path(a), plain_path(b)
	return any_case ? strings.equal_fold(one, other) : one == other
}

@(private = "file")
plain_path :: proc(path: string) -> string {
	slashed, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return slashpath.clean(slashed, context.temp_allocator)
}

// Whether a path lies where s&box looks for a project's assets: in its Assets
// or a library's. The rest of the project's folder (.sbox, old copies) is
// never loaded.
path_in_assets :: proc(path, project: string, any_case := ODIN_OS != .Linux) -> bool {
	if !path_inside(path, project, any_case) {
		return false
	}
	outer := strings.trim_right(plain_path(project), "/")
	first, _, rest := strings.partition(plain_path(path)[len(outer) + 1:], "/")
	if strings.equal_fold(first, "Libraries") {
		_, _, rest = strings.partition(rest, "/")
		first, _, rest = strings.partition(rest, "/")
	}
	return strings.equal_fold(first, "Assets") && rest != ""
}

// Where a tool puts a new file made of source. One that is not among the open
// project's assets gets a folder of its own among its models; everything else
// stays beside its source.
project_output :: proc(project, source, name, extension: string, any_case := ODIN_OS != .Linux, allocator := context.allocator) -> string {
	if project == "" || path_in_assets(source, project, any_case) {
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
