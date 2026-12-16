// toolgun-update: replaces the install it is staged in with a newer release,
// once the launcher that started it has exited, then starts the launcher again.
//
//	<install>/.toolgun-update-<nonce>/toolgun-update <launcher pid> <release folder>
//
// It runs from the staging folder, never from the installed copy it replaces.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

import "../version"

PARENT_TIMEOUT :: 30 * time.Second
STAGE_PREFIX :: ".toolgun-update-"
// One update at a time. Left in place only when an install could not be undone.
LOCK :: ".toolgun-update.lock"
// The replaced files, until the new launcher has started. The launcher
// deletes what is left of one at a later start.
BACKUP_PREFIX :: ".toolgun-old-"

when ODIN_OS != .Windows {
	// We are a direct child of the launcher. Once it exits we are reparented,
	// including when it exited before we started running.
	wait_for_parent :: proc(pid: int) -> bool {
		start := time.tick_now()
		for os.get_ppid() == pid {
			if time.tick_since(start) >= PARENT_TIMEOUT {
				return false
			}
			time.sleep(50 * time.Millisecond)
		}
		return true
	}
}

install_paths :: proc(executable: string) -> (root, stage: string, ok: bool) {
	clean, err := os.clean_path(executable, context.temp_allocator)
	if err != nil || clean != executable || !os.is_absolute_path(executable) {
		return
	}
	program, folder, base: string
	stage, program = os.split_path(executable)
	root, folder = os.split_path(stage)
	_, base = os.split_path(root)
	if base == "" || program != UPDATER || !strings.has_prefix(folder, STAGE_PREFIX) || len(folder) == len(STAGE_PREFIX) {
		return
	}
	for c in folder[len(STAGE_PREFIX):] {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c == '-' || c == '_') {
			return
		}
	}
	ok = is_entry(root, .Directory) && is_entry(stage, .Directory)
	return
}

read_version :: proc(folder: string) -> string {
	path := join(folder, "VERSION")
	info, err := os.lstat(path, context.temp_allocator)
	if err != nil || info.type != .Regular || info.size > 256 {
		return ""
	}
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	if read_err != nil {
		return ""
	}
	return strings.trim_suffix(strings.trim_suffix(string(data), "\n"), "\r")
}

// The release folder is joined to the stage only once it is proven to be a
// single, well-formed name. The installed version is read under the lock:
// another update may have won.
prepare :: proc(root, stage, folder: string) -> (source, problem: string) {
	prefix :: "toolgun-"
	suffix :: "-" + PLATFORM
	candidate := strings.trim_suffix(strings.trim_prefix(folder, prefix), suffix)
	if !strings.has_prefix(folder, prefix) || !strings.has_suffix(folder, suffix) || !version.valid(candidate) {
		return "", "Invalid Toolgun package name"
	}
	source = join(stage, folder)
	if !is_entry(source, .Directory) || read_version(source) != candidate {
		return "", "Toolgun package is missing or VERSION does not match its name"
	}
	current := read_version(root)
	if !version.valid(current) || !version.newer(candidate, current) {
		return "", "Toolgun package is not an upgrade of the installed VERSION"
	}
	return source, ""
}

// Replaces the install's files with the staged release's. On a problem the
// transaction holds what was done so far, for rollback.
apply :: proc(tx: ^Transaction, root, stage, folder, backup: string) -> string {
	if !is_entry(join(root, GUI), .Regular) {
		return "The installed Toolgun launcher is missing"
	}
	source, problem := prepare(root, stage, folder)
	if problem != "" {
		return problem
	}
	if err := os.mkdir(backup); err != nil {
		return fmt.tprintf("Cannot create %s: %v", backup, err)
	}
	return install(tx, source, root, backup)
}

start_gui :: proc(root: string, failed: bool) -> string {
	command := [?]string{join(root, GUI), "--update-failed"}
	count := 2 if failed else 1
	_, err := os.process_start({command = command[:count], working_dir = root})
	if err != nil {
		return fmt.tprintf("Cannot restart %s: %v", command[0], err)
	}
	return ""
}

cleanup :: proc(path: string) {
	if err := os.remove_all(path); err != nil && err != .Not_Exist {
		fmt.eprintf("Cannot remove %s: %v\n", path, err)
	}
}

cleanup_stage :: proc(stage: string) {
	when ODIN_OS == .Windows {
		// Our own running .exe stays locked until we exit. The launcher
		// removes the folder at a later start, once only that file is left.
		entries, err := os.read_all_directory_by_path(stage, context.temp_allocator)
		if err != nil {
			fmt.eprintf("Cannot clean %s: %v\n", stage, err)
			return
		}
		for entry in entries {
			if entry.name != UPDATER {
				cleanup(join(stage, entry.name))
			}
		}
	} else {
		cleanup(stage)
	}
}

// The launcher has exited: whatever happens here, it is started again.
update :: proc(root, stage, folder: string) -> string {
	lock := join(root, LOCK)
	if err := os.mkdir(lock); err != nil {
		cleanup_stage(stage)
		_ = start_gui(root, true)
		return fmt.tprintf("Another update holds %s: %v", lock, err)
	}
	backup := join(root, fmt.tprintf("%s%d", BACKUP_PREFIX, os.get_pid()))
	tx: Transaction
	defer delete(tx.moves)
	problem := apply(&tx, root, stage, folder, backup)
	if problem == "" {
		problem = start_gui(root, false)
	}
	if problem != "" {
		if !rollback(&tx) {
			// A half-replaced install: keep the old files and the lock.
			_ = start_gui(root, true)
			return fmt.tprintf("%s; could not undo it, the replaced files are in %s", problem, backup)
		}
		_ = start_gui(root, true)
	}
	// A program of the old version that is still running (toolgun holding an
	// editor open on Windows) cannot be deleted yet: the launcher retries.
	cleanup(backup)
	cleanup_stage(stage)
	cleanup(lock)
	return problem
}

run :: proc() -> string {
	if len(os.args) != 3 {
		return "Expected the Toolgun launcher's PID and the release folder"
	}
	pid, parsed := strconv.parse_int(os.args[1], 10)
	if !parsed || pid <= 0 || pid > int(max(u32)) || pid == os.get_pid() || fmt.tprint(pid) != os.args[1] {
		return "Invalid Toolgun launcher PID"
	}
	executable, err := os.get_executable_path(context.temp_allocator)
	if err != nil {
		return fmt.tprintf("Cannot locate the updater: %v", err)
	}
	root, stage, ok := install_paths(executable)
	if !ok {
		return "The updater must run from a Toolgun staging folder"
	}
	if !wait_for_parent(pid) {
		return "The Toolgun launcher did not exit within 30 seconds"
	}
	return update(root, stage, os.args[2])
}

main :: proc() {
	if problem := run(); problem != "" {
		fmt.eprintf("Toolgun update: %s\n", problem)
		os.exit(1)
	}
}
