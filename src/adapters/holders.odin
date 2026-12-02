package adapters

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

import "../domain"
import "../usecases"

// The programs with something open under folders. Linux reads /proc: each
// program's open files, working folder, root and executable, and the files it
// maps (libraries; DLLs under Wine), as far as this user may read them. macOS
// asks lsof. Windows cannot tell.
@(private)
holders :: proc(folders: []string, allocator: runtime.Allocator) -> (list: []domain.Holder, ok: bool) {
	when ODIN_OS == .Linux {
		return proc_holders(folders, allocator), true
	} else when ODIN_OS == .Windows {
		return nil, false
	} else {
		return lsof_holders(folders, allocator)
	}
}

@(private = "file")
within_any :: proc(path: string, folders: []string) -> bool {
	for folder in folders {
		if domain.path_within(path, folder) {
			return true
		}
	}
	return false
}

@(private = "file")
proc_holders :: proc(folders: []string, allocator: runtime.Allocator) -> []domain.Holder {
	pids, err := os.process_list(context.temp_allocator)
	if err != nil {
		return nil
	}
	list := make([dynamic]domain.Holder, allocator)
	for pid in pids {
		seen := make(map[string]bool, context.temp_allocator)
		program := ""
		add :: proc(list: ^[dynamic]domain.Holder, seen: ^map[string]bool, program: ^string, pid: int, path: string, allocator: runtime.Allocator) {
			if path in seen^ {
				return
			}
			seen[path] = true
			if program^ == "" {
				comm, _ := os.read_entire_file(fmt.tprintf("/proc/%d/comm", pid), context.temp_allocator)
				program^ = strings.clone(strings.trim_space(string(comm)), allocator)
			}
			append(list, domain.Holder{pid, program^, strings.clone(path, allocator)})
		}
		for name in ([]string{"cwd", "exe"}) {
			target, link_err := os.read_link(fmt.tprintf("/proc/%d/%s", pid, name), context.temp_allocator)
			if link_err == nil && within_any(target, folders) {
				add(&list, &seen, &program, pid, target, allocator)
			}
		}
		fd_folder := fmt.tprintf("/proc/%d/fd", pid)
		if fds, dir_err := os.read_all_directory_by_path(fd_folder, context.temp_allocator); dir_err == nil {
			for fd in fds {
				target, link_err := os.read_link(fd.fullpath, context.temp_allocator)
				if link_err == nil && within_any(target, folders) {
					add(&list, &seen, &program, pid, target, allocator)
				}
			}
		}
		if maps, read_err := os.read_entire_file(fmt.tprintf("/proc/%d/maps", pid), context.temp_allocator); read_err == nil {
			text := string(maps)
			for line in strings.split_lines_iterator(&text) {
				slash := strings.index_byte(line, '/')
				if slash < 0 {
					continue
				}
				path := strings.trim_suffix(line[slash:], " (deleted)")
				if within_any(path, folders) {
					add(&list, &seen, &program, pid, path, allocator)
				}
			}
		}
	}
	return list[:]
}

// lsof -F pcn lists each program (p<pid>, c<name>) and its files (n<path>).
@(private = "file")
lsof_holders :: proc(folders: []string, allocator: runtime.Allocator) -> (list: []domain.Holder, ok: bool) {
	Sink :: struct {
		list:    ^[dynamic]domain.Holder,
		folders: []string,
		pid:     int,
		program: string,
		alloc:   runtime.Allocator,
	}
	found := make([dynamic]domain.Holder, allocator)
	sink := Sink{&found, folders, 0, "", allocator}
	on_line := usecases.Line_Handler {
		procedure = proc(data: rawptr, line: string) {
			sink := (^Sink)(data)
			if line == "" {
				return
			}
			switch line[0] {
			case 'p':
				sink.pid, _ = strconv.parse_int(line[1:])
				sink.program = ""
			case 'c':
				sink.program = strings.clone(line[1:], sink.alloc)
			case 'n':
				if within_any(line[1:], sink.folders) {
					append(sink.list, domain.Holder{sink.pid, sink.program, strings.clone(line[1:], sink.alloc)})
				}
			}
		},
		data = &sink,
	}
	_, problem := run_process({"lsof", "-n", "-w", "-F", "pcn"}, "", on_line, nil)
	return found[:], problem == ""
}
