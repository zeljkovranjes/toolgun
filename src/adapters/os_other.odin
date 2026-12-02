#+build !linux
package adapters

import "base:runtime"
import "core:os"
import "core:strings"

import "../usecases"

@(private)
list_directory :: proc(path: string, allocator: runtime.Allocator) -> (entries: []usecases.Entry, ok: bool) {
	infos, err := os.read_all_directory_by_path(path, context.temp_allocator)
	if err != nil {
		return nil, false
	}
	list := make([dynamic]usecases.Entry, 0, len(infos), allocator)
	for info in infos {
		entry := usecases.Entry{name = strings.clone(info.name, allocator)}
		#partial switch info.type {
		case .Regular:
			entry.kind = .File
		case .Directory:
			entry.kind = .Directory
		case .Symlink:
			entry.link = true
			entry.kind = kind(info.fullpath)
		case:
			entry.kind = .Other
		}
		append(&list, entry)
	}
	return list[:], true
}
