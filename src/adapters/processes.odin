package adapters

import "base:runtime"
import "core:os"
import "core:strings"

// The executable of every running program this user can see. A program under
// Wine or Proton runs as wine64-preloader; its Windows executable is its first
// argument, translated through the drives of its prefix.
@(private)
running_executables :: proc(allocator: runtime.Allocator) -> []string {
	pids, err := os.process_list(context.temp_allocator)
	if err != nil {
		return nil
	}
	list := make([dynamic]string, 0, len(pids), allocator)
	for pid in pids {
		info, _ := os.process_info_by_pid(pid, {.Executable_Path}, context.temp_allocator)
		if info.executable_path == "" {
			continue
		}
		when ODIN_OS != .Windows {
			if strings.has_prefix(os.base(info.executable_path), "wine") {
				if path, ok := wine_executable(pid, allocator); ok {
					append(&list, path)
				}
				continue
			}
		}
		append(&list, strings.clone(info.executable_path, allocator))
	}
	return list[:]
}

// S:\steamapps\common\sbox\sbox-dev.exe as the folder the prefix's s: drive
// links to, followed by steamapps/common/sbox/sbox-dev.exe.
@(private = "file")
wine_executable :: proc(pid: int, allocator: runtime.Allocator) -> (path: string, ok: bool) {
	info, _ := os.process_info_by_pid(pid, {.Command_Line, .Environment}, context.temp_allocator)
	// Wine rewrites the program's arguments to the Windows ones. The line joins
	// them with spaces, and the path may hold spaces, so it ends at .exe.
	end := strings.index(strings.to_lower(info.command_line, context.temp_allocator), ".exe")
	if end < 0 {
		return
	}
	windows := info.command_line[:end + len(".exe")]
	if len(windows) < 3 || windows[1] != ':' || (windows[2] != '\\' && windows[2] != '/') {
		return
	}
	prefix := ""
	for variable in info.environment {
		if strings.has_prefix(variable, "WINEPREFIX=") {
			prefix = variable[len("WINEPREFIX="):]
		}
	}
	if prefix == "" {
		prefix = join_path(context.temp_allocator, home_directory(context.temp_allocator), ".wine")
	}
	// The drive is a link in the prefix, such as s: -> /home/me/.local/share/Steam.
	devices := join_path(context.temp_allocator, prefix, "dosdevices")
	drive := strings.to_lower(windows[:2], context.temp_allocator)
	target, err := os.read_link(join_path(context.temp_allocator, devices, drive), context.temp_allocator)
	if err != nil {
		return
	}
	if !os.is_absolute_path(target) {
		target = join_path(context.temp_allocator, devices, target)
	}
	rest, _ := strings.replace_all(windows[3:], `\`, "/", context.temp_allocator)
	return join_path(allocator, target, rest), true
}

// Starts a program and leaves it running: toolgun does not wait for it, and its
// output goes nowhere.
@(private)
start_process :: proc(command: []string, working_directory: string) -> (error: string) {
	_, err := os.process_start({command = command, working_dir = working_directory})
	if err != nil {
		return os.error_string(err)
	}
	return ""
}
