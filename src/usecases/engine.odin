package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import "../domain"
import "../keyvalues"

// How far a long use case has got, and a request to stop it, shared with the
// thread that waits for it. Read and write it with progress_count and
// progress_cancel.
Progress :: struct {
	count:     int,
	cancelled: bool,
}

progress_count :: proc(p: ^Progress) -> int {
	return p == nil ? 0 : sync.atomic_load(&p.count)
}

progress_cancel :: proc(p: ^Progress) {
	if p != nil {
		sync.atomic_store(&p.cancelled, true)
	}
}

progress_cancelled :: proc(p: ^Progress) -> bool {
	return p != nil && sync.atomic_load(&p.cancelled)
}

@(private)
progress_step :: proc(p: ^Progress) -> (go_on: bool) {
	if p == nil {
		return true
	}
	sync.atomic_add(&p.count, 1)
	return !sync.atomic_load(&p.cancelled)
}

// What a lookup found: every install, in the order of preference, and the
// places that should have held one and do not.
Engine_Lookup :: struct {
	installs: []domain.Engine,
	looked:   []domain.Engine_Candidate,
	// Whether the disk had to be searched.
	searched: bool,
}

// Finds s&box installs. A folder given with --engine is the only one tried.
// Otherwise a saved choice that is still an install is the answer. Without
// one, FACEPUNCH_ENGINE (as this process has it, then as the user saved it),
// each Steam library and the folders of running s&box programs all count, and
// only when none of them holds an install is the disk searched, unless search
// is off. progress counts the folders a search lists, and stops it when
// cancelled.
find_engines :: proc(s: Services, explicit: string, use_saved := true, search := true, progress: ^Progress = nil, allocator := context.allocator) -> (lookup: Engine_Lookup) {
	context.allocator = allocator
	f := Finder{s = s, progress = progress}

	if explicit != "" {
		try_engine(&f, .Flag, explicit)
		return {f.installs[:], f.looked[:], false}
	}
	if use_saved {
		if saved := saved_engine(s, context.temp_allocator); saved != "" && try_engine(&f, .Saved, saved) {
			return {f.installs[:], f.looked[:], false}
		}
	}
	look_everywhere(&f)
	if search && len(f.installs) == 0 {
		_ = virtual.arena_init_growing(&f.scratch)
		defer virtual.arena_destroy(&f.scratch)
		budget := domain.SEARCH_LIMIT
		for root in s.env.search_roots(context.temp_allocator) {
			search_folder(&f, root, 0, &budget)
		}
		lookup.searched = true
	}
	lookup.installs, lookup.looked = f.installs[:], f.looked[:]
	return
}

// Every install toolgun knows of without searching the disk, the saved choice
// first: what an update chooses from, copies and checkouts beside the one in use.
every_engine :: proc(s: Services, allocator := context.allocator) -> []domain.Engine {
	context.allocator = allocator
	f := Finder{s = s}
	if saved := saved_engine(s, context.temp_allocator); saved != "" {
		try_engine(&f, .Saved, saved)
	}
	look_everywhere(&f)
	return f.installs[:]
}

// FACEPUNCH_ENGINE (as this process has it, then as the user saved it), each
// Steam library and the folders of running s&box programs.
@(private = "file")
look_everywhere :: proc(f: ^Finder) {
	s := f.s
	if value, ok := s.env.get(domain.ENGINE_VARIABLE, context.temp_allocator); ok && value != "" {
		try_engine(f, .Environment, value)
	}
	if value, ok := s.env.get_saved(domain.ENGINE_VARIABLE, context.temp_allocator); ok && value != "" {
		try_engine(f, .User_Environment, value)
	}
	for install in steam_installs(s) {
		try_engine(f, .Steam, install)
	}
	for executable in s.processes.executables(context.temp_allocator) {
		if domain.is_engine_program(filepath.base(executable)) {
			try_engine(f, .Running, filepath.dir(executable))
		}
	}
}

// Makes a folder the saved install, after checking it is one: what the GUI's
// "Choose folder…" and toolgun engine --use DIR do.
use_engine :: proc(s: Services, path: string, allocator := context.allocator) -> (engine: domain.Engine, error: string, ok: bool) {
	context.allocator = allocator
	f := Finder{s = s}
	if !try_engine(&f, .Saved, path) {
		candidate := f.looked[0]
		return {}, fmt.aprintf("%s %s", candidate.path, candidate.problem), false
	}
	engine = f.installs[0]
	if !save_engine(s, engine.path) {
		return engine, "the install could not be saved in toolgun's settings", false
	}
	return engine, "", true
}

@(private = "file")
Finder :: struct {
	s:        Services,
	installs: [dynamic]domain.Engine,
	looked:   [dynamic]domain.Engine_Candidate,
	progress: ^Progress,
	// Folder listings of a search, freed level by level as it returns.
	scratch:  virtual.Arena,
}

// Adds path when it is an install not found already, and records why not when
// it is not one. Reports whether path is an install.
@(private = "file")
try_engine :: proc(f: ^Finder, source: domain.Engine_Source, path: string, record := true) -> bool {
	absolute := f.s.files.absolute_path(path, context.allocator)
	for known in f.installs {
		if known.path == absolute || f.s.files.same(known.path, absolute) {
			return true
		}
	}
	executable, problem := inspect_engine(f.s, absolute)
	if problem != "" {
		if record {
			append(&f.looked, domain.Engine_Candidate{source, absolute, problem})
		}
		return false
	}
	engine := domain.Engine{path = absolute, source = source, executable = executable}
	if data, ok := f.s.files.read_file(join({absolute, domain.ENGINE_VERSION_FILE}, context.temp_allocator), context.temp_allocator); ok {
		if version, parsed := domain.parse_engine_version(string(data)); parsed {
			engine.version = version.version
		}
	}
	append(&f.installs, engine)
	return true
}

// Lists folders below root, up to SEARCH_DEPTH deep and SEARCH_LIMIT folders in
// all, for ones holding an install. An install's own folders are not entered.
@(private = "file")
search_folder :: proc(f: ^Finder, folder: string, depth: int, budget: ^int) {
	if budget^ <= 0 || !progress_step(f.progress) {
		return
	}
	budget^ -= 1
	scratch := virtual.arena_allocator(&f.scratch)
	level := virtual.arena_temp_begin(&f.scratch)
	defer virtual.arena_temp_end(level)
	entries, ok := f.s.files.list_directory(folder, scratch)
	if !ok {
		return
	}
	for entry in entries {
		if entry.kind == .File && (entry.name == "sbox" || entry.name == "sbox.exe") && try_engine(f, .Search, folder, false) {
			return
		}
	}
	if depth >= domain.SEARCH_DEPTH {
		return
	}
	for entry in entries {
		if entry.kind == .Directory && !entry.link && !domain.search_skips(entry.name) {
			search_folder(f, join({folder, entry.name}, scratch), depth + 1, budget)
		}
	}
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
		if s.files.kind(join({path, name}, context.temp_allocator)) == .File {
			executable = name
			break
		}
	}
	if executable == "" {
		names := domain.ENGINE_EXECUTABLES
		return "", fmt.aprintf("has no %s", strings.join(names[:], " or ", context.temp_allocator))
	}
	if s.files.kind(join({path, "bin"}, context.temp_allocator)) != .Directory {
		return "", fmt.aprintf("has %s but no bin folder", executable)
	}
	return executable, ""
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

// Only the client owning the selected install can launch or repair it. A
// second copy under steamapps/common must not redirect us to the real one.
@(private)
steam_root_for_engine :: proc(s: Services, path: string, allocator := context.allocator) -> string {
	context.allocator = context.temp_allocator
	for install in steam_installs(s) {
		if install == path || s.files.same(install, path) {
			root, _ := steam_root_of(s, filepath.dir(filepath.dir(filepath.dir(install))))
			return strings.clone(root, allocator)
		}
	}
	return ""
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

	for root in s.env.steam_roots(context.allocator) {
		add(s, &libraries, root)
		for library in root_libraries(s, root) {
			add(s, &libraries, library)
		}
	}
	return libraries[:]
}

// The libraries a Steam client's libraryfolders.vdf lists.
@(private)
root_libraries :: proc(s: Services, root: string) -> []string {
	data, ok := s.files.read_file(join({root, "steamapps", "libraryfolders.vdf"}, context.temp_allocator), context.temp_allocator)
	if !ok {
		return nil
	}
	vdf, parsed := keyvalues.parse(string(data), context.temp_allocator)
	if !parsed {
		return nil
	}
	libraries: [dynamic]string
	folders, _ := keyvalues.find(vdf, "libraryfolders")
	for folder in folders.children {
		// Older files give the path as the value; newer ones in a "path" key.
		path := folder.value
		if child, has_path := keyvalues.find(folder, "path"); has_path {
			path = child.value
		}
		if path != "" {
			append(&libraries, strings.clone(path))
		}
	}
	return libraries[:]
}

// The Steam client that owns a library: the root that is the library, or whose
// libraryfolders.vdf lists it.
@(private)
steam_root_of :: proc(s: Services, library: string) -> (root: string, ok: bool) {
	for candidate in s.env.steam_roots(context.allocator) {
		if s.files.same(candidate, library) {
			return candidate, true
		}
		for listed in root_libraries(s, candidate) {
			if s.files.same(listed, library) {
				return candidate, true
			}
		}
	}
	return "", false
}

@(private)
join :: proc(parts: []string, allocator := context.allocator) -> string {
	path, _ := filepath.join(parts, allocator)
	return path
}
