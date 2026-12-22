package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../formats/gma"
import "../formats/mdl"

// A local mount override, not a repack of the addon. Never extract archive
// paths to disk. Finish validating every model before creating a single file.
gmod_override :: proc(s: Services, source, output: string) -> (converted: int, error: string) {
	if !strings.equal_fold(filepath.ext(output), ".gma") {
		return 0, "Choose a new .gma file for the compatibility override."
	}
	if _, exists := s.files.stat(output, context.temp_allocator); exists {
		return 0, "That file already exists. Choose a new name; no files were replaced."
	}
	owner := context.allocator
	work: virtual.Arena
	if virtual.arena_init_growing(&work) != nil {return 0, "Not enough memory to read the addon."}
	defer virtual.arena_destroy(&work)
	context.allocator = virtual.arena_allocator(&work)
	context.temp_allocator = context.allocator
	defer if error != "" {error = strings.clone(error, owner)}

	files, problem := gmod_files(s, source)
	if problem != "" {return 0, problem}
	by_path := make(map[string][]byte, len(files))
	paths := make([dynamic]string)
	for file in files {
		path := strings.to_lower(file.path)
		by_path[path] = file.data
		if strings.has_prefix(path, "models/") && strings.has_suffix(path, ".dx90.vtx") {
			append(&paths, path)
		}
	}
	if len(paths) == 0 {return 0, "No models with .dx90.vtx geometry were found in this addon."}
	overrides := make([dynamic]gma.Entry)
	for path in paths {
		data, issue := mdl.gmod_vtx(by_path[path])
		if issue != "" {return 0, fmt.aprintf("%s: %s", path, issue)}
		if len(data) == 0 {continue}
		stem := strings.trim_suffix(path, ".dx90.vtx")
		model := by_path[strings.concatenate({stem, ".mdl"})]
		vertices := by_path[strings.concatenate({stem, ".vvd"})]
		if len(model) < 12 || string(model[:4]) != "IDST" || len(vertices) < 12 || string(vertices[:4]) != "IDSV" ||
		   string(model[8:12]) != string(data[16:20]) || string(vertices[8:12]) != string(data[16:20]) {
			return 0, fmt.aprintf("%s needs its matching .mdl and .vvd files.", path)
		}
		append(&overrides, gma.Entry{path, data})
	}
	if len(overrides) == 0 {return 0, ""}
	archive, issue := gma.write(overrides[:])
	if issue != "" {return 0, issue}
	if !s.files.make_directory(filepath.dir(output)) || !s.files.write_new_file(output, archive) {
		return 0, fmt.aprintf("Cannot create %s. Choose a new file in a writable folder.", output)
	}
	return len(overrides), ""
}

@(private)
gmod_files :: proc(s: Services, source: string) -> (files: []gma.Entry, error: string) {
	remaining := domain.RIG_MAXIMUM_IMPORT_BYTES
	read :: proc(s: Services, path: string, remaining: ^int) -> ([]byte, string) {
		data, size, ok := s.files.read_from(path, 0, remaining^, context.allocator)
		if size > i64(remaining^) {return nil, "The addon exceeds 512 MB. Extract it and select a .mdl under models/ instead."}
		if !ok || len(data) != int(size) {return nil, fmt.aprintf("Cannot read %s.", path)}
		remaining^ -= len(data)
		return data, ""
	}
	switch strings.to_lower(filepath.ext(source)) {
	case ".gma":
		data, issue := read(s, source, &remaining)
		if issue != "" {return nil, issue}
		return gma.read(data)
	case ".mdl":
		// Keep the exact mount path; a loose file outside models/ has no
		// unambiguous destination within an addon.
		absolute := s.files.absolute_path(source, context.allocator)
		folder := filepath.dir(absolute)
		for dir := folder; dir != filepath.dir(dir); dir = filepath.dir(dir) {
			if !strings.equal_fold(filepath.base(dir), "models") {continue}
			stem := filepath.stem(absolute)
			prefix := strings.concatenate({"models", slashes(folder[len(dir):]), "/"})
			files = make([]gma.Entry, 3)
			for suffix, i in ([3]string{".mdl", ".vvd", ".dx90.vtx"}) {
				name := strings.concatenate({stem, suffix})
				path := resolve_case(s, folder, name)
				if path == "" {return nil, fmt.aprintf("Keep %s next to its matching model.", name)}
				files[i].path = strings.concatenate({prefix, name})
				files[i].data, error = read(s, path, &remaining)
				if error != "" {return nil, error}
			}
			return
		}
		return nil, "Select the original .gma or a .mdl inside the addon's models/ folder."
	}
	return nil, "Choose a Garry's Mod .gma or extracted .mdl file."
}
