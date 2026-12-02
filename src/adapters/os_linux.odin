package adapters

import "base:runtime"
import "core:path/filepath"
import "core:strings"
import "core:sys/linux"

import "../usecases"

// Reads a folder with getdents and the entry types it returns, one system call
// per batch of entries. core:os opens and stats every entry, which is many
// times slower on large trees and on FUSE mounts. Only links, and entries on
// file systems that do not report a type, cost a stat.
@(private)
list_directory :: proc(path: string, allocator: runtime.Allocator) -> (entries: []usecases.Entry, ok: bool) {
	fd, open_error := linux.open(strings.clone_to_cstring(path, context.temp_allocator), {.DIRECTORY, .CLOEXEC})
	if open_error != .NONE {
		return nil, false
	}
	defer linux.close(fd)

	list := make([dynamic]usecases.Entry, allocator)
	buffer: [16 * 1024]u8
	for {
		length, read_error := linux.getdents(fd, buffer[:])
		if read_error != .NONE {
			return nil, false
		}
		if length == 0 {
			return list[:], true
		}
		offset := 0
		for dirent in linux.dirent_iterate_buf(buffer[:length], &offset) {
			name := linux.dirent_name(dirent)
			if name == "." || name == ".." {
				continue
			}
			entry := usecases.Entry{name = strings.clone(name, allocator)}
			#partial switch dirent.type {
			case .REG:
				entry.kind = .File
			case .DIR:
				entry.kind = .Directory
			case .LNK, .UNKNOWN:
				entry.link = dirent.type == .LNK
				full, _ := filepath.join({path, name}, context.temp_allocator)
				entry.kind = kind(full)
			case:
				entry.kind = .Other
			}
			append(&list, entry)
		}
	}
}
