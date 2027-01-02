package usecases

import "core:path/filepath"
import "core:strings"

import mat "../domain/material"

// What a file or folder is for, where one tool takes several kinds: whoever
// drops a project should not have to say which engine made it.

Import_Engine :: enum {
	Unity,
	Unreal,
	Godot,
}

@(private = "file")
UNREAL_FILES := [?]string{".uproject", ".uasset", ".umap", ".pak", ".utoc", ".ucas"}

// The engine a project, package or game was made with, by what is in it. ok is
// false for what could be anything.
import_engine :: proc(s: Services, path: string) -> (engine: Import_Engine, ok: bool) {
	context.allocator = context.temp_allocator
	full := s.files.absolute_path(path, context.temp_allocator)
	if s.files.kind(full) == .File {
		if is_unreal_file(full) {
			return .Unreal, true
		}
		if _, _, unity := unity_source_kind(s, full); unity {
			return .Unity, true
		}
		_, _, ok = godot_source_kind(s, full)
		return .Godot, ok
	}
	// A project: the nearest folder, from this one up, with what only its
	// engine puts there. An Assets folder alone is in projects of any engine.
	at := full
	for _ in 0 ..< 32 {
		entries, _ := s.files.list_directory(at, context.temp_allocator)
		assets, settings := false, false
		for e in entries {
			switch {
			case strings.equal_fold(e.name, "project.godot"):
				return .Godot, true
			case strings.equal_fold(filepath.ext(e.name), ".uproject"):
				return .Unreal, true
			case e.name == "Assets":
				assets = true
			case e.name == "ProjectSettings":
				settings = true
			}
		}
		if assets && settings {
			return .Unity, true
		}
		parent := filepath.dir(at)
		if parent == at || parent == "" || parent == "." {
			break
		}
		at = parent
	}
	// A game, or a part of a project. Unity's games come before Unreal's, as a
	// browser in one brings .pak files of its own.
	if _, _, godot := godot_source_kind(s, full); godot {
		return .Godot, true
	}
	kind, _, unity := unity_source_kind(s, full)
	switch {
	case unity && kind == .Game:
		return .Unity, true
	case has_unreal_files(s, full):
		return .Unreal, true
	}
	return .Unity, unity
}

@(private = "file")
is_unreal_file :: proc(path: string) -> bool {
	extension := filepath.ext(path)
	for e in UNREAL_FILES {
		if strings.equal_fold(extension, e) {
			return true
		}
	}
	return false
}

// Whether there are Unreal's files below a folder. A cooked game has them at
// GAME/Content/Paks, so the folders nearest the top are looked through first,
// and not more than a few hundred: the window waits for the answer.
@(private = "file")
has_unreal_files :: proc(s: Services, path: string) -> bool {
	FOLDERS :: 400
	folders := make([dynamic]string, context.temp_allocator)
	append(&folders, path)
	for i := 0; i < len(folders); i += 1 {
		entries, _ := s.files.list_directory(folders[i], context.temp_allocator)
		for e in entries {
			if e.kind == .Directory && len(folders) < FOLDERS {
				append(&folders, join({folders[i], e.name}, context.temp_allocator))
			} else if e.kind == .File && is_unreal_file(e.name) {
				return true
			}
		}
	}
	return false
}

// Whether what is given to Convert is for its materials: a folder, a texture or
// a material among the files. Models and animations alone are not, though their
// materials can be read from them too.
convert_is_material :: proc(s: Services, paths: []string) -> bool {
	for path in paths {
		if s.files.kind(path) == .Directory {
			return true
		}
		extension := strings.to_lower(filepath.ext(path), context.temp_allocator)
		switch extension {
		case ".mat", ".mtl", ".obj", ".json":
			return true
		}
		for e in mat.IMAGE_EXTENSIONS {
			if e == extension {
				return true
			}
		}
	}
	return false
}
