package usecases

import "base:runtime"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"

// Files held in memory until all of a job's steps have worked: each step reads
// what the one before it wrote, and the disk changes at the end or not at all.

@(private = "file")
Held_File :: struct {
	path: string,
	data: []byte,
	gone: bool,
}

// The port's procedures take no state of their own, so there is one hold at a
// time; another job's waits. Only services made by files_hold see it.
@(private = "file")
held_turn: sync.Mutex
@(private = "file")
held_lock: sync.Mutex
@(private = "file")
held_base: File_System
@(private = "file")
held_allocator: runtime.Allocator
// In the order they were first written.
@(private = "file")
held_files: [dynamic]Held_File

// Services whose files are held; files_let_go ends it.
@(private)
files_hold :: proc(s: Services) -> Services {
	sync.mutex_lock(&held_turn)
	held_base, held_allocator = s.files, context.allocator
	held_files = make([dynamic]Held_File)
	out := s
	out.files.kind = proc(path: string) -> Entry_Kind {
		sync.guard(&held_lock)
		at := held_base.absolute_path(path, context.temp_allocator)
		for f in held_files {
			if f.path == at {
				return f.gone ? .Missing : .File
			}
		}
		kind := held_base.kind(path)
		if kind == .Missing {
			for f in held_files {
				if !f.gone && len(f.path) > len(at) && strings.has_prefix(f.path, at) && is_slash(f.path[len(at)]) {
					return .Directory
				}
			}
		}
		return kind
	}
	out.files.read_file = proc(path: string, allocator: runtime.Allocator) -> (data: []byte, ok: bool) {
		sync.guard(&held_lock)
		at := held_base.absolute_path(path, context.temp_allocator)
		for f in held_files {
			if f.path == at {
				return f.gone ? nil : slice.clone(f.data, allocator), !f.gone
			}
		}
		return held_base.read_file(path, allocator)
	}
	out.files.write_file = proc(path: string, data: []byte) -> bool {
		sync.guard(&held_lock)
		held_put(path, slice.clone(data, held_allocator), false)
		return true
	}
	out.files.copy_file = proc(from, to: string) -> bool {
		sync.guard(&held_lock)
		at := held_base.absolute_path(from, context.temp_allocator)
		for f in held_files {
			if f.path == at {
				if !f.gone {
					held_put(to, f.data, false)
				}
				return !f.gone
			}
		}
		data := held_base.read_file(from, held_allocator) or_return
		held_put(to, data, false)
		return true
	}
	out.files.make_directory = proc(path: string) -> bool {
		return true
	}
	out.files.remove_all = proc(path: string) -> bool {
		sync.guard(&held_lock)
		held_put(path, nil, true)
		return true
	}
	out.files.list_directory = proc(path: string, allocator: runtime.Allocator) -> (entries: []Entry, ok: bool) {
		sync.guard(&held_lock)
		there: []Entry
		there, ok = held_base.list_directory(path, allocator)
		list := slice.clone_to_dynamic(there, allocator)
		at := held_base.absolute_path(path, context.temp_allocator)
		for f in held_files {
			if filepath.dir(f.path) != at {
				continue
			}
			known := -1
			for e, i in list {
				if e.name == filepath.base(f.path) {
					known = i
				}
			}
			switch {
			case f.gone && known >= 0:
				ordered_remove(&list, known)
			case !f.gone && known < 0:
				append(&list, Entry{name = strings.clone(filepath.base(f.path), allocator), kind = .File})
			}
			ok ||= !f.gone
		}
		return list[:], ok
	}
	return out
}

@(private)
files_let_go :: proc() {
	held_files = nil
	sync.mutex_unlock(&held_turn)
}

// What is held and not on the disk as it is.
@(private)
files_changed :: proc(allocator := context.allocator) -> (written, removed: []string) {
	to, off := make([dynamic]string, allocator), make([dynamic]string, allocator)
	for f in held_files {
		now, there := held_base.read_file(f.path, context.temp_allocator)
		switch {
		case f.gone && there:
			append(&off, strings.clone(f.path, allocator))
		case !f.gone && !(there && string(now) == string(f.data)):
			append(&to, strings.clone(f.path, allocator))
		}
	}
	return to[:], off[:]
}

// Writes what is held to the disk. When one file cannot be written all go back
// to what they were; problem names it.
@(private)
files_commit :: proc() -> (problem: string) {
	Was :: struct {
		path:  string,
		data:  []byte,
		there: bool,
	}
	done := make([dynamic]Was, context.temp_allocator)
	written, removed := files_changed(context.temp_allocator)
	for path in written {
		data, there := held_base.read_file(path, context.temp_allocator)
		append(&done, Was{path, data, there})
		for f in held_files {
			if f.path == path && !(held_base.make_directory(filepath.dir(path)) && held_base.write_file(path, f.data)) {
				problem = path
			}
		}
		if problem != "" {
			break
		}
	}
	if problem == "" {
		for path in removed {
			_ = held_base.remove_all(path)
		}
		return
	}
	for was in done {
		if was.there {
			_ = held_base.write_file(was.path, was.data)
		} else if held_base.kind(was.path) == .File {
			_ = held_base.remove_all(was.path)
		}
	}
	return
}

@(private = "file")
held_put :: proc(path: string, data: []byte, gone: bool) {
	at := held_base.absolute_path(path, context.temp_allocator)
	for &f in held_files {
		if f.path == at {
			f.data, f.gone = data, gone
			return
		}
	}
	context.allocator = held_allocator
	append(&held_files, Held_File{strings.clone(at, held_allocator), data, gone})
}

@(private = "file")
is_slash :: proc(c: byte) -> bool {
	return c == '/' || c == '\\'
}
