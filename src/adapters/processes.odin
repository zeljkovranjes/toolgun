package adapters

import "base:runtime"
import "core:os"
import "core:strings"
import "core:time"

import "../usecases"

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

// Every running program this user can see, with its command line.
@(private)
running_programs :: proc(allocator: runtime.Allocator) -> []usecases.Running_Program {
	pids, err := os.process_list(context.temp_allocator)
	if err != nil {
		return nil
	}
	list := make([dynamic]usecases.Running_Program, 0, len(pids), allocator)
	for pid in pids {
		info, _ := os.process_info_by_pid(pid, {.Executable_Path, .Command_Line}, context.temp_allocator)
		if info.executable_path == "" && info.command_line == "" {
			continue
		}
		append(&list, usecases.Running_Program{pid = pid, executable = strings.clone(info.executable_path, allocator), command_line = strings.clone(info.command_line, allocator)})
	}
	return list[:]
}

// The environment of the first of names that runs, by executable file name.
// Linux reads it from /proc; elsewhere no program's environment is read.
@(private)
program_environment :: proc(names: []string, allocator: runtime.Allocator) -> (env: []string, name: string) {
	when ODIN_OS != .Linux {
		return nil, ""
	}
	pids, err := os.process_list(context.temp_allocator)
	if err != nil {
		return nil, ""
	}
	best, best_pid := len(names), 0
	for pid in pids {
		info, _ := os.process_info_by_pid(pid, {.Executable_Path}, context.temp_allocator)
		base := os.base(info.executable_path)
		for candidate, i in names[:best] {
			if base == candidate {
				best, best_pid = i, pid
				break
			}
		}
	}
	if best == len(names) {
		return nil, ""
	}
	info, info_err := os.process_info_by_pid(best_pid, {.Environment}, context.temp_allocator)
	if info_err != nil && len(info.environment) == 0 {
		return nil, ""
	}
	list := make([]string, len(info.environment), allocator)
	for entry, i in info.environment {
		list[i] = strings.clone(entry, allocator)
	}
	return list, strings.clone(names[best], allocator)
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
start_process :: proc(command: []string, working_directory: string, env: []string) -> (error: string) {
	_, err := os.process_start({command = command, working_dir = working_directory, env = with_env(env)})
	if err != nil {
		return os.error_string(err)
	}
	return ""
}

// toolgun's environment with env's KEY=VALUE entries set over it, and a bare
// KEY removed; nil, the environment as it is, when env is empty.
@(private)
with_env :: proc(env: []string) -> []string {
	if len(env) == 0 {
		return nil
	}
	inherited, _ := os.environ(context.temp_allocator)
	merged := make([dynamic]string, 0, len(inherited) + len(env), context.temp_allocator)
	key_of :: proc(entry: string) -> string {
		key, _, _ := strings.partition(entry, "=")
		return key
	}
	outer: for entry in inherited {
		for extra in env {
			// Windows names its variables without regard to case.
			if key_of(extra) == key_of(entry) || ODIN_OS == .Windows && strings.equal_fold(key_of(extra), key_of(entry)) {
				continue outer
			}
		}
		append(&merged, entry)
	}
	for extra in env {
		if strings.contains_rune(extra, '=') {
			append(&merged, extra)
		}
	}
	return merged[:]
}

// Runs a program with its output through a pipe, read as it comes. The loop
// waits on the program at most 100 ms at a time, so a cancel lands quickly.
@(private)
run_process :: proc(command: []string, working_directory: string, on_line: usecases.Line_Handler, progress: ^usecases.Progress) -> (exit_code: int, error: string) {
	r, w, err := os.pipe()
	if err != nil {
		return -1, os.error_string(err)
	}
	process, start_err := os.process_start({command = command, working_dir = working_directory, stdout = w, stderr = w})
	os.close(w)
	if start_err != nil {
		os.close(r)
		return -1, os.error_string(start_err)
	}
	defer os.close(r)

	// Splits output into lines as it comes; a line may span reads.
	line := make([dynamic]u8, 0, 256, context.temp_allocator)
	take :: proc(bytes: []u8, line: ^[dynamic]u8, on_line: usecases.Line_Handler) {
		for b in bytes {
			if b != '\n' && b != '\r' {
				append(line, b)
				continue
			}
			if len(line) > 0 && on_line.procedure != nil {
				on_line.procedure(on_line.data, string(line[:]))
			}
			clear(line)
		}
	}
	// Reads what the pipe holds, never waiting: a program can leave a helper
	// behind (a build server) that keeps the pipe open after it ends.
	buffer: [4096]u8
	closed := false
	drain :: proc(r: ^os.File, buffer: []u8, line: ^[dynamic]u8, on_line: usecases.Line_Handler, closed: ^bool) {
		for !closed^ {
			ready, err := os.pipe_has_data(r)
			if err != nil {
				closed^ = true
			}
			if !ready {
				return
			}
			n, read_err := os.read(r, buffer)
			take(buffer[:max(n, 0)], line, on_line)
			if n <= 0 || read_err != nil {
				closed^ = true
			}
		}
	}
	state: os.Process_State
	for !state.exited {
		if usecases.progress_cancelled(progress) {
			_ = os.process_kill(process)
		}
		drain(r, buffer[:], &line, on_line, &closed)
		state, _ = os.process_wait(process, 100 * time.Millisecond)
	}
	drain(r, buffer[:], &line, on_line, &closed)
	take({'\n'}, &line, on_line)
	return state.exit_code, ""
}
