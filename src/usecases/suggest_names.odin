package usecases

import "core:path/filepath"
import "core:strings"

import "../domain"

// What a field takes the name of.
Suggest_Kind :: enum u8 {
	// A new file: the folders it can go in.
	Save_Path,
	Folder,
	Surface,
	Sound,
	Material,
	Model,
	Prefab,
	Animation,
	Video,
	// Names the window has itself: bones, clips.
	Own,
}

// The names of each kind: the open project's, then the install's, else what is
// beside the files a tool was last given.
Suggest_Names :: [Suggest_Kind]domain.Suggest_Index

@(private = "file")
SUGGEST_FILES := #partial [Suggest_Kind][]string {
	.Surface   = {"surface"},
	.Sound     = {"sound"},
	.Material  = {"vmat"},
	.Model     = {"vmdl"},
	.Prefab    = {"prefab"},
	.Animation = {"fbx", "glb", "gltf", "bvh", "vmdl"},
	.Video     = {"mp4", "mov", "mkv", "webm", "avi", "gif"},
}

// Folders that hold what a tool made or keeps, not what one would name.
@(private = "file")
SUGGEST_SKIPPED := []string{"obj", "bin", "node_modules", "Code", "code", "Editor"}

// Far more than a person looks through, and it ends on a link that goes round.
@(private = "file")
SUGGEST_DEEP :: 12
@(private = "file")
SUGGEST_FOLDERS :: 20_000

// Reads the names a project, an install and some other folders have. Names
// within Assets are as s&box has them; those of other folders are whole paths.
suggest_names :: proc(s: Services, project, engine: string, others: []string, progress: ^Progress = nil, allocator := context.allocator) -> (result: Suggest_Names) {
	context.allocator = allocator
	names: [Suggest_Kind][dynamic]string
	walked := 0
	if project != "" {
		suggest_walk(s, &names, join({project, "Assets"}), "", 0, &walked, progress, true)
	}
	if engine != "" {
		// Not its folders: nothing is saved there.
		suggest_walk(s, &names, join({engine, "core"}), "", 0, &walked, progress, false)
		if addons, ok := s.files.list_directory(join({engine, "addons"}), context.temp_allocator); ok {
			for a in addons {
				if a.kind == .Directory {
					suggest_walk(s, &names, join({engine, "addons", a.name, "Assets"}), "", 0, &walked, progress, false)
				}
			}
		}
	}
	for folder in others {
		append(&names[.Save_Path], strings.clone(folder))
		entries, ok := s.files.list_directory(folder, context.temp_allocator)
		if !ok {
			continue
		}
		for e in entries {
			if e.kind == .File {
				suggest_take(&names, join({folder, e.name}))
			}
		}
	}
	names[.Folder] = names[.Save_Path]
	for list, kind in names {
		result[kind] = domain.suggest_index(list[:])
	}
	return
}

@(private = "file")
suggest_take :: proc(names: ^[Suggest_Kind][dynamic]string, name: string) {
	ext := strings.to_lower(strings.trim_prefix(filepath.ext(name), "."), context.temp_allocator)
	for exts, kind in SUGGEST_FILES {
		for e in exts {
			if e == ext {
				// A surface is called by its name, all else by its file.
				append(&names[kind], kind == .Surface ? strings.clone(filepath.stem(name)) : name)
				break
			}
		}
	}
}

@(private = "file")
suggest_walk :: proc(s: Services, names: ^[Suggest_Kind][dynamic]string, root, at: string, deep: int, walked: ^int, progress: ^Progress, folders: bool) {
	if deep > SUGGEST_DEEP || walked^ >= SUGGEST_FOLDERS || progress_cancelled(progress) {
		return
	}
	walked^ += 1
	path := at == "" ? root : join({root, at}, context.temp_allocator)
	entries, ok := s.files.list_directory(path, context.temp_allocator)
	if !ok {
		return
	}
	entry: for e in entries {
		if strings.has_prefix(e.name, ".") || strings.has_prefix(e.name, "_") {
			continue
		}
		name := at == "" ? strings.clone(e.name) : strings.concatenate({at, "/", e.name})
		#partial switch e.kind {
		case .File:
			suggest_take(names, name)
		case .Directory:
			for skipped in SUGGEST_SKIPPED {
				if e.name == skipped {
					continue entry
				}
			}
			if folders {
				append(&names[.Save_Path], name)
			}
			suggest_walk(s, names, root, name, deep + 1, walked, progress, folders)
		}
	}
}
