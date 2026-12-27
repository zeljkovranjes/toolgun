package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

// Hold item in a project: the button for Movie Maker, and the characters whose
// holds it keeps in PROJECT/.toolgun/hold, one folder each. open.txt there
// names the one that is shown, in the window and in Movie Maker alike.

HOLD_LIBRARY_FILES := #load_directory("../../library/hold_item/Editor")
HOLD_LIBRARY_PROJECT :: #load("../../library/hold_item/hold_item.sbproj")

@(private = "file")
HOLD_LIBRARY_FOLDER :: "Libraries/hold_item"

Hold_Button :: enum u8 {
	Missing,
	// Another version's.
	Old,
	Installed,
}

// path is a project's folder or its .sbproj; "" when it is neither.
hold_project :: proc(s: Services, path: string, allocator := context.allocator) -> string {
	folder := strings.trim_space(path)
	if folder == "" {
		return ""
	}
	if strings.has_suffix(strings.to_lower(folder, context.temp_allocator), ".sbproj") {
		return s.files.kind(folder) == .File ? strings.clone(filepath.dir(folder), allocator) : ""
	}
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return ""
	}
	for e in entries {
		if e.kind == .File && strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".sbproj") {
			return strings.clone(folder, allocator)
		}
	}
	return ""
}

hold_button :: proc(s: Services, project: string) -> Hold_Button {
	folder := join({project, HOLD_LIBRARY_FOLDER}, context.temp_allocator)
	if s.files.kind(join({folder, "hold_item.sbproj"}, context.temp_allocator)) != .File {
		return .Missing
	}
	for file in HOLD_LIBRARY_FILES {
		data, ok := s.files.read_file(join({folder, "Editor", file.name}, context.temp_allocator), context.temp_allocator)
		if !ok || string(data) != string(file.data) {
			return .Old
		}
	}
	return .Installed
}

// Writes the button into the project, over an older one.
hold_button_install :: proc(s: Services, project: string) -> (error: string) {
	folder := join({project, HOLD_LIBRARY_FOLDER}, context.temp_allocator)
	editor := join({folder, "Editor"}, context.temp_allocator)
	failed := fmt.tprintf("Cannot write into %s.", folder)
	if !s.files.make_directory(editor) {
		return failed
	}
	// What an older version had and this one does not would not compile with it.
	if entries, ok := s.files.list_directory(editor, context.temp_allocator); ok {
		for e in entries {
			if e.kind != .File || !strings.has_suffix(e.name, ".cs") {
				continue
			}
			known := false
			for file in HOLD_LIBRARY_FILES {
				known ||= file.name == e.name
			}
			if !known {
				_ = s.files.remove_all(join({editor, e.name}, context.temp_allocator))
			}
		}
	}
	for file in HOLD_LIBRARY_FILES {
		if !s.files.write_file(join({editor, file.name}, context.temp_allocator), file.data) {
			return failed
		}
	}
	if !s.files.write_file(join({folder, "hold_item.sbproj"}, context.temp_allocator), HOLD_LIBRARY_PROJECT) {
		return failed
	}
	return ""
}

// Where this toolgun is, for the button in Movie Maker.
hold_location_write :: proc(s: Services) {
	config := s.env.config_directory(context.temp_allocator)
	program := s.env.executable_path(context.temp_allocator)
	if config == "" || program == "" {
		return
	}
	path := join({config, "location.txt"}, context.temp_allocator)
	folder := filepath.dir(program)
	if data, ok := s.files.read_file(path, context.temp_allocator); ok && string(data) == folder {
		return
	}
	if s.files.make_directory(config) {
		_ = s.files.write_file(path, transmute([]byte)folder)
	}
}

Hold_Entry :: struct {
	folder: string,
	title:  string,
}

hold_folder :: proc(project: string, allocator := context.allocator) -> string {
	return join({project, ".toolgun/hold"}, allocator)
}

// The characters with a hold in a project.
hold_entries :: proc(s: Services, project: string, allocator := context.allocator) -> []Hold_Entry {
	folder := hold_folder(project, context.temp_allocator)
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return nil
	}
	out := make([dynamic]Hold_Entry, allocator)
	for e in entries {
		if e.kind != .Directory {
			continue
		}
		path := join({folder, e.name}, context.temp_allocator)
		if o, error := read_object(s, join({path, "motion.json"}, context.temp_allocator)); error == "" {
			append(&out, Hold_Entry{strings.clone(path, allocator), strings.clone(text_of(o, "Title"), allocator)})
		}
	}
	return out[:]
}

// The folder of the character shown last, there or here; "" for none.
hold_shown :: proc(s: Services, project: string, allocator := context.allocator) -> string {
	folder := hold_folder(project, context.temp_allocator)
	data, ok := s.files.read_file(join({folder, "open.txt"}, context.temp_allocator), context.temp_allocator)
	name := strings.trim_space(string(data))
	if !ok || name == "" || strings.contains_any(name, "/\\:") || name == ".." {
		return ""
	}
	path := join({folder, name}, allocator)
	return s.files.kind(join({path, "motion.json"}, context.temp_allocator)) == .File ? path : ""
}

hold_show :: proc(s: Services, folder: string) {
	_ = s.files.write_file(join({filepath.dir(folder), "open.txt"}, context.temp_allocator), transmute([]byte)filepath.base(folder))
}

// Raises the revision and writes hold.json whole: beside it first, so that
// Movie Maker never reads half of it.
hold_document_save :: proc(s: Services, session: ^Hold_Session) -> (error: string) {
	session.revision += 1
	path := join({session.folder, "hold.json"}, context.temp_allocator)
	next := strings.concatenate({path, ".toolgun"}, context.temp_allocator)
	if !s.files.write_file(next, transmute([]byte)hold_document_text(session, context.temp_allocator)) || !s.files.rename(next, path) {
		return fmt.aprintf("Cannot write %s.", path)
	}
	return ""
}

// The meshes of the character and what it wears, those that can be read here.
hold_models_read :: proc(s: Services, session: ^Hold_Session, engine: string, progress: ^Progress = nil, allocator := context.allocator) -> []Retarget_Source {
	roots := make([dynamic]string, context.temp_allocator)
	// PROJECT/.toolgun/hold/CHARACTER
	project := filepath.dir(filepath.dir(filepath.dir(session.folder)))
	append(&roots, join({project, "Assets"}, context.temp_allocator))
	if libraries, ok := s.files.list_directory(join({project, "Libraries"}, context.temp_allocator), context.temp_allocator); ok {
		for e in libraries {
			append(&roots, join({project, "Libraries", e.name, "Assets"}, context.temp_allocator))
		}
	}
	if engine != "" {
		addon_roots(s, engine, &roots)
	}
	out := make([dynamic]Retarget_Source, allocator)
	for name in session.models {
		if progress_cancelled(progress) {
			break
		}
		path := resolve(s, roots[:], name)
		if path == "" {
			continue
		}
		if source, error := retarget_open(s, path, allocator, engine); error == "" && len(source.meshes) > 0 {
			append(&out, source)
		}
	}
	return out[:]
}
