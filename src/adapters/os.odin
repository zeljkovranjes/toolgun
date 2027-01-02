// The ports of the use cases, on the operating system.
package adapters

import "base:runtime"
import "core:hash/xxhash"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain"
import "../usecases"

os_services :: proc() -> usecases.Services {
	return {
		files = {
			kind = kind,
			read_file = read_file,
			write_file = write_file,
			write_new_file = write_new_file,
			copy_file = copy_file,
			make_directory = make_directory,
			make_new_directory = proc(path: string) -> bool {return os.make_directory(path) == nil},
			remove_tree = remove_tree,
			list_directory = list_directory,
			absolute_path = absolute_path,
			same = same,
			modified = modified,
			read_from = read_from,
			stat = stat_entry,
			hash_file = hash_file,
			rename = rename,
			make_link = make_link,
			remove_all = remove_all,
			set_executable = set_executable,
		},
		env = {
			get = get_env,
			get_saved = get_saved_env,
			working_directory = working_directory,
			config_directory = config_directory,
			steam_roots = steam_roots,
			search_roots = search_roots,
			executable_path = executable_path,
		},
		processes = {executables = running_executables, start = start_process, exec = exec_process, run = run_process, environment = program_environment, holders = holders, list = running_programs, close_windows = close_windows, converse = converse, feed = feed},
		system = {read = read_system, threads = system_threads, available_memory = available_memory},
		http = {get_all = http_get_all, request = http_request},
		steam = {begin_login = steam_begin_login, end_login = steam_end_login},
		inference = {load_hand_model = load_hand_model, release_hand_model = release_hand_model},
		ripper = {export = assetripper_export},
	}
}

@(private = "file")
executable_path :: proc(allocator: runtime.Allocator) -> string {
	path, _ := os.get_executable_path(allocator)
	return path
}

@(private = "file")
modified :: proc(path: string) -> (unix_seconds: i64, ok: bool) {
	t, err := os.modification_time_by_path(path)
	return time.time_to_unix(t), err == nil
}

@(private = "file")
read_from :: proc(path: string, offset: i64, limit: int, allocator: runtime.Allocator) -> (data: []byte, size: i64, ok: bool) {
	file, err := os.open(path)
	if err != nil {
		return
	}
	defer os.close(file)
	size, err = os.file_size(file)
	if err != nil {
		return
	}
	if offset < 0 || offset >= size {
		return nil, size, true
	}
	data = make([]byte, min(size - offset, i64(limit)), allocator)
	n, _ := os.read_at(file, data, offset)
	return data[:max(n, 0)], size, true
}

@(private = "file")
stat_entry :: proc(path: string, allocator: runtime.Allocator) -> (entry: domain.Tree_Entry, ok: bool) {
	info, err := os.lstat(path, context.temp_allocator)
	if err != nil {
		return
	}
	#partial switch info.type {
	case .Regular:
		entry.kind = .File
	case .Directory:
		entry.kind = .Directory
	case .Symlink:
		entry.kind = .Link
		target, link_err := os.read_link(path, allocator)
		if link_err != nil {
			return
		}
		entry.target = target
	case:
		entry.kind = .Other
	}
	entry.size = info.size
	entry.mode = transmute(u32)info.mode
	entry.modified = time.to_unix_nanoseconds(info.modification_time)
	return entry, true
}

@(private = "file")
hash_file :: proc(path: string) -> (digest: u128, ok: bool) {
	file, err := os.open(path)
	if err != nil {
		return
	}
	defer os.close(file)
	state: xxhash.XXH3_state
	xxhash.XXH3_init_state(&state)
	if xxhash.XXH3_128_reset(&state) != nil {
		return
	}
	buffer := make([]byte, 1 << 20, context.temp_allocator)
	for {
		n, read_err := os.read(file, buffer)
		if n > 0 {
			_ = xxhash.XXH3_128_update(&state, buffer[:n])
		}
		if read_err == .EOF || n == 0 && read_err == nil {
			break
		}
		if read_err != nil {
			return
		}
	}
	return u128(xxhash.XXH3_128_digest(&state)), true
}

@(private = "file")
rename :: proc(from, to: string) -> bool {
	return os.rename(from, to) == nil
}

@(private = "file")
make_link :: proc(target, link: string) -> bool {
	return os.symlink(target, link) == nil
}

@(private = "file")
remove_all :: proc(path: string) -> bool {
	info, err := os.lstat(path, context.temp_allocator)
	if err != nil {
		return false
	}
	if info.type == .Symlink {
		return os.remove(path) == nil
	}
	return os.remove_all(path) == nil
}

@(private)
kind :: proc(path: string) -> usecases.Entry_Kind {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil {
		return .Missing
	}
	#partial switch info.type {
	case .Regular:
		return .File
	case .Directory:
		return .Directory
	}
	return .Other
}

@(private = "file")
read_file :: proc(path: string, allocator: runtime.Allocator) -> (data: []byte, ok: bool) {
	err: os.Error
	data, err = os.read_entire_file(path, allocator)
	return data, err == nil
}

@(private = "file")
write_file :: proc(path: string, data: []byte) -> bool {
	return os.write_entire_file(path, data) == nil
}

@(private = "file")
write_new_file :: proc(path: string, data: []byte) -> bool {
	file, problem := os.open(path, {.Write, .Create, .Excl})
	if problem != nil {return false}
	n, err := os.write(file, data)
	closed := os.close(file)
	if err != nil || n != len(data) || closed != nil {
		os.remove(path)
		return false
	}
	return true
}

@(private = "file")
copy_file :: proc(from, to: string) -> bool {
	return os.copy_file(to, from) == nil
}

// Another thread making the same folders at once makes make_directory_all
// stop part way with Exist (a parent it was about to make is there by then,
// the folder itself not yet): it goes on from there until the folder is
// there. Exist alone is not success.
@(private = "file")
make_directory :: proc(path: string) -> bool {
	for _ in 0 ..< 8 {
		if os.make_directory_all(path) == nil || os.is_dir(path) {
			return true
		}
	}
	return false
}

@(private = "file")
remove_tree :: proc(path: string) -> bool {
	return os.remove_all(path) == nil
}

@(private = "file")
set_executable :: proc(path: string) -> bool {
	when ODIN_OS == .Windows {
		_ = path
		return true
	} else {
		mode := os.Permissions{.Read_User, .Write_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other}
		return os.chmod(path, mode) == nil
	}
}

@(private = "file")
absolute_path :: proc(path: string, allocator: runtime.Allocator) -> string {
	absolute, err := os.get_absolute_path(path, allocator)
	if err != nil {
		// What is not there yet: its folder as the system has it, which may be
		// missing as well, and its name.
		when ODIN_OS == .Windows {
			SLASHES :: `\/`
		} else {
			SLASHES :: "/"
		}
		bare := strings.trim_right(path, SLASHES)
		if bare == "" || bare == "." {
			return strings.clone(path, allocator)
		}
		at := strings.last_index_any(bare, SLASHES)
		folder := absolute_path(at < 0 ? "." : bare[:at + 1], context.temp_allocator)
		switch name := bare[at + 1:]; name {
		case ".":
			return strings.clone(folder, allocator)
		case "..":
			return strings.clone(filepath.dir(folder), allocator)
		case:
			return strings.concatenate({strings.trim_right(folder, SLASHES), "/", name}, allocator)
		}
	}
	if ODIN_OS == .Windows && len(absolute) > len(`C:\`) {
		// Windows keeps a slash at the end, the others drop it.
		return strings.trim_right(absolute, `\/`)
	}
	return absolute
}

@(private = "file")
same :: proc(a, b: string) -> bool {
	info_a, err_a := os.stat(a, context.temp_allocator)
	info_b, err_b := os.stat(b, context.temp_allocator)
	if err_a != nil || err_b != nil {
		return false
	}
	// Windows compares their paths, and takes no notice of upper and lower case.
	return os.same_file(info_a, info_b) || ODIN_OS == .Windows && strings.equal_fold(info_a.fullpath, info_b.fullpath)
}

@(private = "file")
get_env :: proc(key: string, allocator: runtime.Allocator) -> (value: string, found: bool) {
	return os.lookup_env(key, allocator)
}

@(private = "file")
working_directory :: proc(allocator: runtime.Allocator) -> string {
	dir, _ := os.get_working_directory(allocator)
	return dir
}

@(private = "file")
config_directory :: proc(allocator: runtime.Allocator) -> string {
	base, err := os.user_config_dir(context.temp_allocator)
	if err != nil {
		return ""
	}
	path, _ := os.join_path({base, "toolgun"}, allocator)
	return path
}

@(private)
home_directory :: proc(allocator: runtime.Allocator) -> string {
	when ODIN_OS == .Windows {
		home, _ := os.lookup_env("USERPROFILE", allocator)
	} else {
		home, _ := os.lookup_env("HOME", allocator)
	}
	return home
}
