package main

import "core:fmt"
import "core:os"
import "core:strings"

EXE :: ".exe" when ODIN_OS == .Windows else ""
GUI :: "toolgun-gui" + EXE
CLI :: "toolgun" + EXE
UPDATER :: "toolgun-update" + EXE

when ODIN_OS == .Windows {
	PLATFORM :: "windows-x64"
	SDL :: "SDL3.dll"
} else when ODIN_OS == .Darwin {
	PLATFORM :: "macos-arm64"
	SDL :: "libSDL3.0.dylib"
} else {
	PLATFORM :: "linux-x64"
	SDL :: "libSDL3.so.0"
}

// Only these release entries belong to Toolgun. Publish VERSION last.
DIRECTORIES :: [?]string{"hook", "unreal", "mocap"}
FILES :: [?]string{CLI, UPDATER, "toolgun-hook.dll", SDL, "README.md", "meshoptimizer.LICENSE", "soma.LICENSE", GUI, "VERSION"}

join :: proc(parent, name: string) -> string {
	path, _ := os.join_path({parent, name}, context.temp_allocator)
	return path
}

is_entry :: proc(path: string, kind: os.File_Type) -> bool {
	info, err := os.lstat(path, context.temp_allocator)
	return err == nil && info.type == kind
}

// The backup and the staged release both lie within the install, so every
// step is a rename on one filesystem. Each successful step is kept, even the
// first half of a replacement, until the new launcher has started.
Move :: struct {
	from: string, // empty for a newly created directory
	to:   string,
}

Transaction :: struct {
	moves: [dynamic]Move,
}

move :: proc(tx: ^Transaction, from, to: string) -> string {
	if err := os.rename(from, to); err != nil {
		return fmt.tprintf("Cannot move %s to %s: %v", from, to, err)
	}
	append(&tx.moves, Move{from, to})
	return ""
}

rollback :: proc(tx: ^Transaction) -> bool {
	ok := true
	#reverse for step in tx.moves {
		err := os.remove(step.to) if step.from == "" else os.rename(step.to, step.from)
		if err != nil {
			fmt.eprintf("Cannot undo change to %s: %v\n", step.to, err)
			ok = false
		}
	}
	return ok
}

// Merge subdirectories file by file: users may have downloads or caches
// beside the packaged DLLs. Never follow links in either tree.
install_entry :: proc(tx: ^Transaction, source, target, backup: string) -> string {
	incoming, err := os.lstat(source, context.temp_allocator)
	if err != nil || incoming.type != .Regular && incoming.type != .Directory {
		return fmt.tprintf("Missing or unsafe package entry: %s", source)
	}
	current, stat_err := os.lstat(target, context.temp_allocator)
	if stat_err != .Not_Exist && (stat_err != nil || current.type != incoming.type) {
		return fmt.tprintf("Cannot replace %s: inaccessible, linked or wrong type", target)
	}
	if incoming.type == .Regular {
		if stat_err == nil {
			if problem := move(tx, target, backup); problem != "" {
				return problem
			}
		}
		return move(tx, source, target)
	}

	if made := os.mkdir(backup); made != nil {
		return fmt.tprintf("Cannot create backup %s: %v", backup, made)
	}
	if stat_err == .Not_Exist {
		if made := os.mkdir(target); made != nil {
			return fmt.tprintf("Cannot create %s: %v", target, made)
		}
		append(&tx.moves, Move{"", target})
	}
	children, read_err := os.read_all_directory_by_path(source, context.temp_allocator)
	if read_err != nil {
		return fmt.tprintf("Cannot read %s: %v", source, read_err)
	}
	for child in children {
		name := child.name
		if name == "" || name == "." || name == ".." || strings.contains_any(name, `/\:`) {
			return fmt.tprintf("Invalid filename in %s", source)
		}
		if problem := install_entry(tx, join(source, name), join(target, name), join(backup, name)); problem != "" {
			return problem
		}
	}
	return ""
}

install :: proc(tx: ^Transaction, source, root, backup: string) -> string {
	for name in DIRECTORIES {
		dir := join(source, name)
		if !is_entry(dir, .Directory) || !is_entry(join(dir, fmt.tprintf("toolgun-%s.dll", name)), .Regular) {
			return fmt.tprintf("Missing or unsafe package directory: %s", dir)
		}
		if problem := install_entry(tx, dir, join(root, name), join(backup, name)); problem != "" {
			return problem
		}
	}
	for name in FILES {
		path := join(source, name)
		info, err := os.lstat(path, context.temp_allocator)
		if err != nil || info.type != .Regular || info.size == 0 {
			return fmt.tprintf("Missing or unsafe package file: %s", path)
		}
		when ODIN_OS != .Windows {
			if (name == GUI || name == CLI || name == UPDATER) && .Execute_User not_in info.mode {
				return fmt.tprintf("Not executable: %s", path)
			}
		}
		if problem := install_entry(tx, path, join(root, name), join(backup, name)); problem != "" {
			return problem
		}
	}
	return ""
}
