package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"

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

// Puts every file back as it was before a save, or none; the copies stay. None
// is touched when one is no longer as the save left it, and not already as it
// was before, or when its copy is gone. What the save added goes, but for what
// something else uses by now. saved.problem says why it was not done; it can be
// tried again.
save_put_back :: proc(s: Services, saved: ^Saved) -> bool {
	context.allocator = saved.files.allocator
	saved.problem = ""
	back := make([dynamic]Saved_File, context.temp_allocator)
	for f in saved.files {
		now, there := saved_digest(s.files, f.path)
		was, kept := u128(0), false
		if f.backup != "" {
			if was, kept = saved_digest(s.files, f.backup); !kept {
				saved.problem = fmt.aprintf("Nothing was put back: the copy of %s is gone.", filepath.base(f.path))
				return false
			}
			if there && now == was {
				continue
			}
			append(&back, f)
		}
		if there && (f.gone || now != f.digest) {
			saved.problem = fmt.aprintf("Nothing was put back: %s was changed since.", filepath.base(f.path))
			if f.backup != "" {
				saved.problem = fmt.aprintf("%s The old one is %s", saved.problem, f.backup)
			}
			return false
		}
	}
	// What is there now is kept until all are back.
	done := 0
	stuck := ""
	for f in back {
		done += 1
		if s.files.kind(f.path) != .Missing && !s.files.copy_file(f.path, saved_now(f)) || !s.files.make_directory(filepath.dir(f.path)) || !s.files.copy_file(f.backup, f.path) {
			stuck = filepath.base(f.path)
			break
		}
	}
	if stuck != "" {
		saved.problem = fmt.aprintf("Nothing was put back: %s cannot be written. Close what has it open, then try again.", stuck)
		for f in back[:done] {
			now, there := saved_digest(s.files, f.path)
			had := s.files.kind(saved_now(f)) == .File
			same := there ? now == f.digest : !had
			if !same && !(had ? s.files.copy_file(saved_now(f), f.path) : s.files.remove_all(f.path)) {
				saved.problem = fmt.aprintf("%s is only half written. The old one is %s, the new one %s.", filepath.base(f.path), f.backup, saved_now(f))
				return false
			}
		}
	}
	for f in back[:done] {
		if s.files.kind(saved_now(f)) == .File {
			_ = s.files.remove_all(saved_now(f))
		}
	}
	if stuck != "" {
		return false
	}
	// What the save added goes last: until then the model it made uses it.
	not := make([dynamic]string, context.temp_allocator)
	stays := saved_in_use(s, saved.files[:])
	for f, i in saved.files {
		if f.backup != "" || stays[i] {
			continue
		}
		if s.files.kind(f.path) != .Missing && !s.files.remove_all(f.path) {
			append(&not, filepath.base(f.path))
			continue
		}
		for suffix in f.alone ? MADE_BESIDE[:] : nil {
			if made := strings.concatenate({f.path, suffix}, context.temp_allocator); s.files.kind(made) == .File {
				_ = s.files.remove_all(made)
			}
		}
	}
	if len(not) > 0 {
		saved.problem = fmt.aprintf("All is as it was, but %s could not be removed.", strings.join(not[:], ", ", context.temp_allocator))
	}
	return len(not) == 0
}

// Where the new one of a file waits while the old ones are put back.
@(private = "file")
saved_now :: proc(f: Saved_File) -> string {
	return strings.concatenate({f.backup, ".now"}, context.temp_allocator)
}

// Which of the files a save added are used by something it did not add: another
// model made of them meanwhile, or a scene. What such a one is made of stays too.
@(private = "file")
saved_in_use :: proc(s: Services, files: []Saved_File) -> []bool {
	stays := make([]bool, len(files), context.temp_allocator)
	assets := make([]string, len(files), context.temp_allocator)
	roots := make([dynamic]string, context.temp_allocator)
	for f, i in files {
		if f.backup != "" || s.files.kind(f.path) != .File {
			continue
		}
		context.allocator = context.temp_allocator
		layout := output_layout(f.path)
		assets[i] = strings.to_lower(sbox_path({layout.prefix, filepath.base(f.path)}))
		if !slice.contains(roots[:], layout.root) {
			append(&roots, layout.root)
		}
	}
	// One added file that names another.
	names := make([dynamic][2]int, context.temp_allocator)
	for root in roots {
		others := make([dynamic]string, context.temp_allocator)
		list_folder(s, root, true, &others)
		for other in others {
			switch strings.to_lower(filepath.ext(other), context.temp_allocator) {
			case ".vmdl", ".vmdl_prefab", ".anim", ".skel", ".vmat", ".prefab", ".scene":
			case:
				continue
			}
			if domain.path_inside(other, join({root, ".toolgun"}, context.temp_allocator)) {
				// A copy.
				continue
			}
			from := -1
			for f, i in files {
				if assets[i] != "" && domain.same_path(f.path, other) {
					from = i
				}
			}
			// Scenes are large, and there are many.
			scratch: virtual.Arena
			defer virtual.arena_destroy(&scratch)
			allocator := virtual.arena_allocator(&scratch)
			data, _ := s.files.read_file(other, allocator)
			said := strings.to_lower(string(data), allocator)
			for asset, i in assets {
				if asset == "" || i == from || !strings.contains(said, asset) {
					continue
				}
				if from < 0 {
					stays[i] = true
				} else {
					append(&names, [2]int{from, i})
				}
			}
		}
	}
	for again := true; again; {
		again = false
		for n in names {
			if stays[n[0]] && !stays[n[1]] {
				stays[n[1]] = true
				again = true
			}
		}
	}
	return stays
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
	// Made here, so that no other Toolgun that saves in the same second has it.
	saves := join({home, ".toolgun", "saves"}, context.temp_allocator)
	_ = saving.base.make_directory(saves)
	saving.folder = join({saves, saving.stamp})
	for number := 2; !saving.base.make_new_directory(saving.folder) && saving.base.kind(saving.folder) != .Missing; number += 1 {
		saving.folder = join({saves, fmt.tprintf("%s-%d", saving.stamp, number)})
	}
}
