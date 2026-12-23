package usecases

import "base:runtime"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"

import "../domain"
import weapon "../domain/weapon"

// A weapon's own third-person animations: clips of a character (a humanoid
// rig of any make) that come with the weapon's file or were added by hand.
// Each is matched by its name to what the character does with the weapon;
// one that is not is kept with the reason, and never played.

Weapon_Character_Clip :: struct {
	path:   string,
	// The take in the file ("" where it holds one), and what it is called.
	take:   string,
	name:   string,
	role:   weapon.Animation_Role,
	// Why it plays nothing; "" for one that plays.
	reason: string,
}

// How many files beside a weapon are looked into, and the largest.
@(private = "file")
FILES_MAX :: 60
@(private = "file")
FILE_BYTES_MAX :: 200 << 20

// What a file holds, as it was last read: a weapon is read again at every
// edit in the window, its animation files are not.
@(private = "file")
Read_File :: struct {
	modified: i64,
	humanoid: bool,
	error:    string,
	takes:    []string,
}

@(private = "file")
cache: struct {
	lock:  sync.Mutex,
	files: map[string]Read_File,
}

// Animation files beside a weapon that may hold a character's clips: in its
// folder and two below, and in an animation folder next to its own. Where
// other models share the folders, a file named after another one is its.
weapon_character_files :: proc(s: Services, path: string, allocator := context.allocator) -> []string {
	found := make([dynamic]string, context.temp_allocator)
	collect :: proc(s: Services, folder: string, depth: int, found: ^[dynamic]string) {
		entries, ok := s.files.list_directory(folder, context.temp_allocator)
		if !ok {
			return
		}
		slice.sort_by(entries, proc(a, b: Entry) -> bool {return a.name < b.name})
		for e in entries {
			full := join({folder, e.name}, context.temp_allocator)
			#partial switch e.kind {
			case .File:
				extension := strings.to_lower(filepath.ext(e.name), context.temp_allocator)
				if batch_extension(extension) && !slice.contains(found[:], full) {
					append(found, full)
				}
			case .Directory:
				if depth > 0 && !e.link {
					collect(s, full, depth - 1, found)
				}
			}
		}
	}
	folder := filepath.dir(path)
	collect(s, folder, 2, &found)
	parent := filepath.dir(folder)
	if entries, ok := s.files.list_directory(parent, context.temp_allocator); ok && parent != folder {
		for e in entries {
			name := strings.to_lower(e.name, context.temp_allocator)
			if e.kind == .Directory && (strings.contains(name, "anim") || strings.contains(name, "thirdperson") || strings.contains(name, "third_person")) {
				collect(s, join({parent, e.name}, context.temp_allocator), 1, &found)
			}
		}
	}
	out := make([dynamic]string, allocator)
	stem := strings.to_lower(filepath.stem(path), context.temp_allocator)
	for file in found {
		if len(out) >= FILES_MAX {
			break
		}
		if !s.files.same(file, path) && !of_another(file, stem, found[:]) {
			append(&out, strings.clone(file, allocator))
		}
	}
	return out[:]
}

// A file named after another model beside it ("axe_attack" beside "axe"),
// and not after this weapon.
@(private = "file")
of_another :: proc(file, stem: string, files: []string) -> bool {
	name := strings.to_lower(filepath.stem(file), context.temp_allocator)
	if strings.has_prefix(name, stem) {
		return false
	}
	for other in files {
		o := strings.to_lower(filepath.stem(other), context.temp_allocator)
		if other != file && len(o) >= 3 && len(name) > len(o) + 1 && strings.has_prefix(name, o) && strings.contains_rune("_-@ .|", rune(name[len(o)])) {
			if guess := weapon.classify_animation(o, nil, context.temp_allocator); guess.role == .Unknown {
				return true
			}
		}
	}
	return false
}

// Each clip of the files matched to its action. found is whether the files
// were found beside the weapon: one that holds no character is then not a
// third-person animation at all, and is left out unsaid; named by the user
// it is listed with the reason.
@(private = "file")
character_clips :: proc(s: Services, session: ^Weapon_Session, files: []string, found: bool, out: ^[dynamic]Weapon_Character_Clip) {
	setup := &session.setup
	first := len(out)
	names := make([dynamic]string, context.temp_allocator)
	for file in files {
		read := read_character_file(s, file)
		stem := filepath.stem(file)
		problem := ""
		switch {
		case read.error != "":
			problem = strings.clone(read.error)
		case !read.humanoid:
			problem = "its rig is not a whole person's (hips, head, arms and legs)"
		case len(read.takes) == 0:
			problem = "it holds no animation"
		}
		if problem != "" {
			if !found {
				append(out, Weapon_Character_Clip{path = strings.clone(file), name = strings.clone(stem), reason = problem})
				append(&names, "")
			}
			continue
		}
		for take in read.takes {
			// A lone take says little ("mixamo.com", "Take 001"): the file's
			// name does, unless that is the one saying nothing.
			lone := len(read.takes) == 1
			label := lone ? stem : take
			if lone && weapon.classify_animation(stem, nil, context.temp_allocator).role == .Unknown && weapon.classify_animation(take, nil, context.temp_allocator).role != .Unknown {
				label = take
			}
			name := strings.clone(weapon.clip_label(label))
			append(out, Weapon_Character_Clip{path = strings.clone(file), take = lone ? "" : strings.clone(take), name = name})
			append(&names, name)
		}
	}
	paths := make([]string, len(names), context.temp_allocator)
	for &path, i in paths {
		path = out[first + i].path
	}
	for match, i in weapon.match_character_clips(names[:], paths, setup.type, setup.use_support_hand, filepath.stem(session.path), context.temp_allocator) {
		clip := &out[first + i]
		if clip.reason == "" {
			clip.role, clip.reason = match.role, match.reason
		}
	}
}

@(private = "file")
read_character_file :: proc(s: Services, file: string) -> Read_File {
	modified, _ := s.files.modified(file)
	{
		sync.guard(&cache.lock)
		if known, has := cache.files[file]; has && known.modified == modified {
			return known
		}
	}
	read := Read_File{modified = modified}
	heap := runtime.heap_allocator()
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {
		read.error = "out of memory"
		return read
	}
	defer virtual.arena_destroy(&scratch)
	{
		context.allocator = virtual.arena_allocator(&scratch)
		context.temp_allocator = context.allocator
		if _, size, ok := s.files.read_from(file, 0, 1, context.temp_allocator); !ok {
			read.error = strings.clone("it could not be read", heap)
		} else if size > FILE_BYTES_MAX {
			read.error = strings.clone("it is larger than 200 MB", heap)
		} else if source, error := retarget_open(s, file, images = false); error != "" {
			read.error = strings.clone(error, heap)
		} else {
			mapping, _ := retarget_detect(s, source.skeleton, retarget_presets(s))
			read.humanoid = domain.humanoid_missing(mapping) == ""
			takes := make([dynamic]string, heap)
			for clip in source.clips {
				if clip.frames > 0 {
					append(&takes, strings.clone(clip.name, heap))
				}
			}
			read.takes = takes[:]
		}
	}
	sync.guard(&cache.lock)
	if cache.files == nil {
		cache.files = make(map[string]Read_File, 16, heap)
	}
	if file in cache.files {
		cache.files[file] = read
	} else {
		cache.files[strings.clone(file, heap)] = read
	}
	return read
}

// The third-person files the weapon uses and what each clip plays, as its
// setup has it: those found beside it, the user's own list, or none.
weapon_find_character_clips :: proc(s: Services, session: ^Weapon_Session) {
	setup := &session.setup
	clips := make([dynamic]Weapon_Character_Clip)
	switch setup.character_files_use {
	case .Off:
	case .Files:
		// One file gone does not take the rest along: it is listed.
		paths := make([dynamic]string, context.temp_allocator)
		for file in setup.character_files {
			if more, problem := retarget_expand_sources(s, {file}); problem == "" {
				append(&paths, ..more)
			} else {
				append(&clips, Weapon_Character_Clip{path = file, name = filepath.base(file), reason = problem})
			}
		}
		character_clips(s, session, paths[:], false, &clips)
	case .Auto:
		character_clips(s, session, weapon_character_files(s, session.path, context.temp_allocator), true, &clips)
	}
	session.character_clips = clips[:]
	if setup.character_files_use == .Off || weapon_character_clips_used(session) > 0 {
		// Clips of an earlier bake: made again from the files, or off.
		weapon.stock_restore(setup, weapon.CHARACTER_CLIPS_SUFFIX)
	}
}

// How many clips play.
weapon_character_clips_used :: proc(session: ^Weapon_Session) -> (count: int) {
	for clip in session.character_clips {
		count += clip.reason == "" ? 1 : 0
	}
	return
}
