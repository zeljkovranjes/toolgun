package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../keyvalues"

// Finds the s&box install the way sbox-cli's instructions do: a folder given
// with --engine and nothing else, or else FACEPUNCH_ENGINE and then s&box in
// each Steam library. looked lists every place tried, in order.
find_engine :: proc(s: Services, explicit: string, allocator := context.allocator) -> (engine: domain.Engine, looked: []domain.Engine_Candidate, found: bool) {
	context.allocator = allocator
	candidates: [dynamic]domain.Engine_Candidate

	try :: proc(s: Services, candidates: ^[dynamic]domain.Engine_Candidate, source: domain.Engine_Source, path: string) -> (engine: domain.Engine, found: bool) {
		absolute := s.files.absolute_path(path, context.allocator)
		executable, problem := inspect_engine(s, absolute)
		append(candidates, domain.Engine_Candidate{source, absolute, problem})
		return {absolute, source, executable}, problem == ""
	}

	if explicit != "" {
		engine, found = try(s, &candidates, .Flag, explicit)
		return engine, candidates[:], found
	}

	if variable, ok := s.env.get(domain.ENGINE_VARIABLE, context.allocator); ok && variable != "" {
		if engine, found = try(s, &candidates, .Environment, variable); found {
			return engine, candidates[:], true
		}
	}

	for install in steam_installs(s) {
		if engine, found = try(s, &candidates, .Steam, install); found {
			return engine, candidates[:], true
		}
	}

	return {}, candidates[:], false
}

// The game executable that makes path an install, or why it is not one.
inspect_engine :: proc(s: Services, path: string) -> (executable: string, problem: string) {
	switch s.files.kind(path) {
	case .Missing:
		return "", "does not exist"
	case .File, .Other:
		return "", "is not a folder"
	case .Directory:
	}
	for name in domain.ENGINE_EXECUTABLES {
		if s.files.kind(join({path, name})) == .File {
			return name, ""
		}
	}
	names := domain.ENGINE_EXECUTABLES
	return "", fmt.aprintf("has no %s", strings.join(names[:], " or ", context.temp_allocator))
}

// s&box's folder in each Steam library that has it installed.
steam_installs :: proc(s: Services) -> []string {
	installs: [dynamic]string
	for library in steam_libraries(s) {
		apps := join({library, "steamapps"})
		manifest := join({apps, strings.concatenate({"appmanifest_", domain.STEAM_APP_ID, ".acf"}, context.temp_allocator)})
		install_dir := domain.STEAM_INSTALL_DIR
		if data, ok := s.files.read_file(manifest, context.temp_allocator); ok {
			if root, parsed := keyvalues.parse(string(data), context.temp_allocator); parsed {
				state, _ := keyvalues.find(root, "AppState")
				if dir, has_dir := keyvalues.find(state, "installdir"); has_dir && dir.value != "" {
					install_dir = strings.clone(dir.value)
				}
			}
		} else if s.files.kind(join({apps, "common", install_dir})) != .Directory {
			continue
		}
		append(&installs, join({apps, "common", install_dir}))
	}
	return installs[:]
}

// Each Steam library, once: the Steam folders and the libraries their
// libraryfolders.vdf lists.
steam_libraries :: proc(s: Services) -> []string {
	libraries: [dynamic]string
	add :: proc(s: Services, libraries: ^[dynamic]string, path: string) {
		if s.files.kind(join({path, "steamapps"})) != .Directory {
			return
		}
		for known in libraries {
			if s.files.same(known, path) {
				return
			}
		}
		append(libraries, path)
	}

	for root in steam_roots(s) {
		add(s, &libraries, root)
		data, ok := s.files.read_file(join({root, "steamapps", "libraryfolders.vdf"}), context.temp_allocator)
		if !ok {
			continue
		}
		vdf, parsed := keyvalues.parse(string(data), context.temp_allocator)
		if !parsed {
			continue
		}
		folders, _ := keyvalues.find(vdf, "libraryfolders")
		for folder in folders.children {
			// Older files give the path as the value; newer ones in a "path" key.
			path := folder.value
			if child, has_path := keyvalues.find(folder, "path"); has_path {
				path = child.value
			}
			if path != "" {
				add(s, &libraries, strings.clone(path))
			}
		}
	}
	return libraries[:]
}

// Where Steam keeps its own folder on this platform.
steam_roots :: proc(s: Services) -> []string {
	roots: [dynamic]string
	when ODIN_OS == .Windows {
		program_files, ok := s.env.get("ProgramFiles(x86)", context.allocator)
		if !ok {
			program_files = `C:\Program Files (x86)`
		}
		append(&roots, join({program_files, "Steam"}))
	} else {
		home := s.env.home_directory(context.temp_allocator)
		if home == "" {
			return nil
		}
		when ODIN_OS == .Darwin {
			append(&roots, join({home, "Library", "Application Support", "Steam"}))
		} else {
			append(&roots, join({home, ".local", "share", "Steam"}))
			append(&roots, join({home, ".steam", "steam"}))
			append(&roots, join({home, ".var", "app", "com.valvesoftware.Steam", ".local", "share", "Steam"}))
			append(&roots, join({home, "snap", "steam", "common", ".local", "share", "Steam"}))
		}
	}
	return roots[:]
}

@(private)
join :: proc(parts: []string, allocator := context.allocator) -> string {
	path, _ := filepath.join(parts, allocator)
	return path
}
