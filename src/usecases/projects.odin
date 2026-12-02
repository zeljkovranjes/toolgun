package usecases

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../jsondoc"

// The .sbproj a path names: the file itself, the only one in a folder, or, for
// a folder without one, the nearest in a folder above it, as sbox-cli finds the
// project it runs in. An empty path is the working directory.
find_project :: proc(s: Services, path: string, allocator := context.allocator) -> (sbproj: string, error: string, ok: bool) {
	context.allocator = allocator
	start := s.files.absolute_path(path == "" ? s.env.working_directory(context.temp_allocator) : path, context.allocator)

	switch s.files.kind(start) {
	case .Missing:
		return "", fmt.aprintf("%s does not exist", start), false
	case .File, .Other:
		if !strings.has_suffix(start, domain.PROJECT_EXTENSION) {
			return "", fmt.aprintf("%s is not a %s file", start, domain.PROJECT_EXTENSION), false
		}
		return start, "", true
	case .Directory:
	}

	folder := start
	for {
		found := project_files(s, folder)
		switch len(found) {
		case 1:
			return join({folder, found[0]}), "", true
		case 0:
		case:
			return "", fmt.aprintf("%s has more than one %s: %s", folder, domain.PROJECT_EXTENSION, strings.join(found, ", ", context.temp_allocator)), false
		}
		parent := filepath.dir(folder)
		if parent == folder || parent == "" || parent == "." {
			return "", fmt.aprintf("no %s in %s or a folder above it", domain.PROJECT_EXTENSION, start), false
		}
		folder = parent
	}
}

// Reads a project's .sbproj.
load_project :: proc(s: Services, sbproj: string, allocator := context.allocator) -> (project: domain.Project, error: string, ok: bool) {
	context.allocator = allocator
	data, read := s.files.read_file(sbproj, context.allocator)
	if !read {
		return {}, fmt.aprintf("%s could not be read", sbproj), false
	}
	value, parse_error, parsed := jsondoc.parse(string(data))
	if !parsed {
		return {}, fmt.aprintf("%s is not valid JSON: %s", sbproj, parse_error), false
	}
	config, is_object := value.(jsondoc.Object)
	if !is_object {
		return {}, fmt.aprintf("%s does not hold a JSON object", sbproj), false
	}
	return {path = sbproj, directory = filepath.dir(sbproj), config = config}, "", true
}

// A project found by list_projects; error says why it could not be read.
Listed_Project :: struct {
	path:    string,
	project: domain.Project,
	error:   string,
}

// Every project under a folder, sorted by path. Hidden folders and links to
// folders are not entered.
list_projects :: proc(s: Services, root: string, allocator := context.allocator) -> []Listed_Project {
	context.allocator = allocator
	listed: [dynamic]Listed_Project

	walk :: proc(s: Services, folder: string, listed: ^[dynamic]Listed_Project) {
		entries, ok := s.files.list_directory(folder, context.temp_allocator)
		if !ok {
			return
		}
		for entry in entries {
			path := join({folder, entry.name})
			switch {
			case entry.kind == .File && strings.has_suffix(entry.name, domain.PROJECT_EXTENSION):
				project, error, _ := load_project(s, path)
				append(listed, Listed_Project{path, project, error})
			case entry.kind == .Directory && !entry.link && !strings.has_prefix(entry.name, "."):
				walk(s, path, listed)
			}
		}
	}

	walk(s, s.files.absolute_path(root, context.allocator), &listed)
	slice.sort_by(listed[:], proc(a, b: Listed_Project) -> bool {return a.path < b.path})
	return listed[:]
}

// The names of the .sbproj files in a folder, sorted.
@(private = "file")
project_files :: proc(s: Services, folder: string) -> []string {
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return nil
	}
	names: [dynamic]string
	for entry in entries {
		if entry.kind == .File && strings.has_suffix(entry.name, domain.PROJECT_EXTENSION) {
			append(&names, strings.clone(entry.name))
		}
	}
	slice.sort(names[:])
	return names[:]
}
