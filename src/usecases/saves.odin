package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"

// What one save changed on the disk, so that all of it can be put back: each
// file it wrote over or took away, with the copy of what it was, and each file
// it added.

Saved_File :: struct {
	path:   string,
	// The copy of what it was, "" for a file the save added.
	backup: string,
	// As the save left it; gone for one it took away.
	digest: u128,
	gone:   bool,
	// Added where s&box had made nothing of a file of that name: what it makes
	// of it goes with it.
	alone:  bool,
}

Saved :: struct {
	files:   [dynamic]Saved_File,
	// Why it could not be put back.
	problem: string,
	base:    File_System,
	stamp:   string,
	// Where the copies go that the writer does not make itself, and the
	// project or folder they are of.
	folder:  string,
	home:    string,
}

// What s&box puts beside a file of a project.
@(private = "file")
MADE_BESIDE := [?]string{"_c", ".meta"}

// The port's procedures take no state of their own; a save writes its files on
// the thread it runs on.
@(private = "file", thread_local)
saving: ^Saved

// Services that note what is done with them to files of the disk, until
// save_noted. A writer's own copy (backup_path) is the one that counts; what it
// writes over without one, such as meshes it made before, is copied into the
// project's .toolgun folder, where no asset folder fills up with them.
save_note :: proc(s: Services, saved: ^Saved) -> Services {
	saved^ = {files = make([dynamic]Saved_File), base = s.files, stamp = strings.clone(backup_stamp())}
	saving = saved
	out := s
	out.files.write_file = proc(path: string, data: []byte) -> bool {
		now, there := saving.base.read_file(path, context.temp_allocator)
		if !(there && string(now) == string(data)) && !saved_before(path) {
			return false
		}
		return saving.base.write_file(path, data)
	}
	out.files.write_new_file = proc(path: string, data: []byte) -> bool {
		return saved_before(path) && saving.base.write_new_file(path, data)
	}
	out.files.copy_file = proc(from, to: string) -> bool {
		if len(to) > len(from) && strings.has_prefix(to, from) && to[len(from)] == '.' && strings.has_suffix(to, ".bak") {
			if !saving.base.copy_file(from, to) {
				return false
			}
			saved_add(from, to)
			return true
		}
		return saved_before(to) && saving.base.copy_file(from, to)
	}
	out.files.remove_all = proc(path: string) -> bool {
		return saved_before(path) && saving.base.remove_all(path)
	}
	return out
}

// The save is over: notes how it left each file.
save_noted :: proc(saved: ^Saved) {
	for &f in saved.files {
		there: bool
		f.digest, there = saved_digest(saved.base, f.path)
		f.gone = !there
	}
	saving = nil
}

// Whether a save wrote over or took away anything: there is an old one to put back.
saved_over :: proc(saved: ^Saved) -> bool {
	for f in saved.files {
		if f.backup != "" {
			return true
		}
	}
	return false
}

// Puts every file back as it was before a save; the copies stay. None is
// touched when one is no longer as the save left it or its copy is gone.
// Otherwise saved.problem says what was not put back.
save_put_back :: proc(s: Services, saved: ^Saved) -> bool {
	context.allocator = saved.files.allocator
	saved.problem = ""
	for f in saved.files {
		now, there := saved_digest(s.files, f.path)
		switch {
		case there && (f.gone || now != f.digest):
			saved.problem = fmt.aprintf("Nothing was put back: %s was changed since.", filepath.base(f.path))
			if f.backup != "" {
				saved.problem = fmt.aprintf("%s The old one is %s", saved.problem, f.backup)
			}
			return false
		case f.backup != "" && s.files.kind(f.backup) != .File:
			saved.problem = fmt.aprintf("Nothing was put back: the copy of %s is gone.", filepath.base(f.path))
			return false
		}
	}
	not := make([dynamic]string, context.temp_allocator)
	for f in saved.files {
		if f.backup != "" && !(s.files.make_directory(filepath.dir(f.path)) && s.files.copy_file(f.backup, f.path)) {
			append(&not, fmt.tprintf("%s (the old one is %s)", filepath.base(f.path), f.backup))
		}
	}
	// What the save added goes last: until then the model it made uses it.
	for f in saved.files {
		if f.backup != "" {
			continue
		}
		if s.files.kind(f.path) != .Missing && !s.files.remove_all(f.path) {
			append(&not, filepath.base(f.path))
		}
		for suffix in f.alone ? MADE_BESIDE[:] : nil {
			if made := strings.concatenate({f.path, suffix}, context.temp_allocator); s.files.kind(made) == .File {
				_ = s.files.remove_all(made)
			}
		}
	}
	if len(not) > 0 {
		saved.problem = fmt.aprintf("The rest is as it was, but not %s.", strings.join(not[:], ", ", context.temp_allocator))
	}
	return len(not) == 0
}

@(private = "file")
saved_digest :: proc(files: File_System, path: string) -> (digest: u128, there: bool) {
	// Reading takes a buffer of its own for each file.
	scratch: virtual.Arena
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	return files.hash_file(path)
}

// Copies a file the save is about to change, the first time it does.
@(private = "file")
saved_before :: proc(path: string) -> bool {
	at := saving.base.absolute_path(path, context.temp_allocator)
	for f in saving.files {
		if f.path == at {
			return true
		}
	}
	if saving.base.kind(at) == .Missing {
		saved_add(at, "")
		return true
	}
	saved_folder(at)
	backup := join({saving.folder, strings.trim_left(at[len(saving.home):], `/\`)}, context.temp_allocator)
	if !saving.base.make_directory(filepath.dir(backup)) || !saving.base.copy_file(at, backup) {
		return false
	}
	saved_add(at, backup)
	return true
}

@(private = "file")
saved_add :: proc(path, backup: string) {
	at := saving.base.absolute_path(path, context.temp_allocator)
	for f in saving.files {
		if f.path == at {
			return
		}
	}
	context.allocator = saving.files.allocator
	file := Saved_File{path = strings.clone(at), backup = strings.clone(backup), alone = backup == ""}
	for suffix in MADE_BESIDE {
		file.alone &&= saving.base.kind(strings.concatenate({at, suffix}, context.temp_allocator)) == .Missing
	}
	append(&saving.files, file)
}

// This save's own folder for the copies of files of the project path is in, or
// of its folder when it is in none.
@(private = "file")
saved_folder :: proc(path: string) {
	if saving.home != "" && len(path) > len(saving.home) && strings.has_prefix(path, saving.home) && (path[len(saving.home)] == '/' || path[len(saving.home)] == '\\') {
		return
	}
	home := filepath.dir(path)
	project: for at := home; ; at = filepath.dir(at) {
		entries, _ := saving.base.list_directory(at, context.temp_allocator)
		for e in entries {
			if e.kind == .File && strings.has_suffix(e.name, ".sbproj") {
				home = at
				break project
			}
		}
		if filepath.dir(at) == at {
			break
		}
	}
	context.allocator = saving.files.allocator
	saving.home = strings.clone(strings.trim_right(home, `/\`))
	saving.folder = join({home, ".toolgun", "saves", saving.stamp})
	for number := 2; saving.base.kind(saving.folder) != .Missing; number += 1 {
		saving.folder = join({home, ".toolgun", "saves", fmt.tprintf("%s-%d", saving.stamp, number)})
	}
}
