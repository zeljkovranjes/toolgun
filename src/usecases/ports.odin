// What toolgun does, written against ports for the disk and the environment so
// the same use cases serve the CLI, a GUI and tests.
package usecases

import "base:runtime"

Entry_Kind :: enum {
	Missing,
	File,
	Directory,
	Other,
}

// A folder's entry. kind follows a symbolic link; link says whether it was one.
Entry :: struct {
	name: string,
	kind: Entry_Kind,
	link: bool,
}

File_System :: struct {
	kind:           proc(path: string) -> Entry_Kind,
	read_file:      proc(path: string, allocator: runtime.Allocator) -> (data: []byte, ok: bool),
	write_file:     proc(path: string, data: []byte) -> bool,
	copy_file:      proc(from, to: string) -> bool,
	// Makes a folder and any missing parents.
	make_directory: proc(path: string) -> bool,
	list_directory: proc(path: string, allocator: runtime.Allocator) -> (entries: []Entry, ok: bool),
	absolute_path:  proc(path: string, allocator: runtime.Allocator) -> string,
	// Whether two paths are the same file or folder, through links.
	same:           proc(a, b: string) -> bool,
}

Environment :: struct {
	get:               proc(key: string, allocator: runtime.Allocator) -> (value: string, found: bool),
	working_directory: proc(allocator: runtime.Allocator) -> string,
	home_directory:    proc(allocator: runtime.Allocator) -> string,
}

// The ports every use case takes.
Services :: struct {
	files: File_System,
	env:   Environment,
}
