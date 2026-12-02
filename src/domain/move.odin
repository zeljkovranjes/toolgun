package domain

import "core:fmt"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

// What a moved tree is checked by: each entry's kind, size, permissions,
// modification time (nanoseconds), a link's target and a file's digest.
Tree_Kind :: enum {
	File,
	Directory,
	Link,
	Other,
}

Tree_Entry :: struct {
	// From the tree's root, with / between folders; "" for the root.
	path:     string,
	kind:     Tree_Kind,
	size:     i64,
	mode:     u32,
	modified: i64,
	target:   string,
	hash:     u128,
}

// How a copy differs from what it was copied from, at most limit lines: what
// is missing or extra, and what is not the same. Both lists in the same order
// (sorted by path). A folder's modification time is not compared: making its
// entries changes it, and cp sets it back only as it leaves the folder.
compare_trees :: proc(source, copy: []Tree_Entry, limit := 10, allocator := context.allocator) -> []string {
	context.allocator = allocator
	differences := make([dynamic]string)
	add :: proc(list: ^[dynamic]string, limit: int, format: string, args: ..any) -> bool {
		if len(list) < limit {
			append(list, fmt.aprintf(format, ..args))
		}
		return len(list) < limit
	}
	i, j := 0, 0
	for i < len(source) || j < len(copy) {
		switch {
		case j >= len(copy) || i < len(source) && source[i].path < copy[j].path:
			add(&differences, limit, "%s is missing from the copy", display(source[i].path))
			i += 1
			continue
		case i >= len(source) || copy[j].path < source[i].path:
			add(&differences, limit, "%s is in the copy only", display(copy[j].path))
			j += 1
			continue
		}
		a, b := source[i], copy[j]
		i += 1
		j += 1
		name := display(a.path)
		switch {
		case a.kind != b.kind:
			add(&differences, limit, "%s is a %v, its copy a %v", name, a.kind, b.kind)
		case a.kind == .Link && a.target != b.target:
			add(&differences, limit, "%s links to %s, its copy to %s", name, a.target, b.target)
		case a.kind == .Link:
		case a.mode != b.mode:
			add(&differences, limit, "%s has permissions %o, its copy %o", name, a.mode, b.mode)
		case a.kind == .File && a.size != b.size:
			add(&differences, limit, "%s has %d bytes, its copy %d", name, a.size, b.size)
		case a.kind == .File && a.hash != b.hash:
			add(&differences, limit, "%s holds other bytes than its copy", name)
		case a.kind == .File && a.modified != b.modified:
			add(&differences, limit, "%s was modified at another time than its copy", name)
		}
	}
	return differences[:]
}

@(private = "file")
display :: proc(path: string) -> string {
	return path == "" ? "the folder" : path
}

// A git pointer that names a folder under old, moved to new: a .git file
// ("gitdir: /old/.git/worktrees/x") or a worktree's gitdir file
// ("/old/wt/.git"). Pointers elsewhere, and relative ones, stay as they are.
repoint_git :: proc(text: string, old, new: string, allocator := context.allocator) -> (result: string, changed: bool) {
	prefix := ""
	body := text
	if strings.has_prefix(body, "gitdir:") {
		prefix = "gitdir: "
		body = strings.trim_left_space(body[len("gitdir:"):])
	}
	path := strings.trim_right(body, "\r\n")
	ending := body[len(path):]
	if !path_within(path, old) {
		return text, false
	}
	return strings.concatenate({prefix, new, path[len(old):], ending}, allocator), true
}

// Where a project goes: into folder (the user's choice, or
// ~/sbox-projects), under its own name.
move_destination :: proc(project, folder, home: string, allocator := context.allocator) -> string {
	parent := folder
	if parent == "" {
		parent, _ = filepath.join({home, "sbox-projects"}, context.temp_allocator)
	}
	path, _ := filepath.join({parent, filepath.base(project)}, allocator)
	return path
}

// The name the old folder takes once the link is in its place, until it is
// removed: <name>.toolgun-moved-<stamp> beside it.
MOVED_MARK :: ".toolgun-moved-"

moved_aside_path :: proc(project, stamp: string, allocator := context.allocator) -> string {
	return strings.concatenate({project, MOVED_MARK, stamp}, allocator)
}

// A time as toolgun names backups with it: 20261202-070538 (UTC).
file_stamp :: proc(t: time.Time, allocator := context.allocator) -> string {
	year, month, day := time.date(t)
	hour, minute, second := time.clock(t)
	return fmt.aprintf("%04d%02d%02d-%02d%02d%02d", year, int(month), day, hour, minute, second, allocator = allocator)
}

// The bytes free for this user, from df -Pk's second line (1024-byte blocks).
parse_df_available :: proc(text: string) -> (bytes: i64, ok: bool) {
	rest := text
	first := true
	for line in strings.split_lines_iterator(&rest) {
		if first {
			first = false
			continue
		}
		fields := strings.fields(line, context.temp_allocator)
		if len(fields) < 6 {
			continue
		}
		// The device may hold spaces: count from the end.
		blocks, parsed := strconv.parse_i64(fields[len(fields) - 3])
		if parsed {
			return blocks * 1024, true
		}
	}
	return 0, false
}

// How to put a move back, as shell commands: the link removed, the old
// folder renamed back, and git pointers outside it named back.
move_undo_commands :: proc(project, aside, destination: string, outside: []string, allocator := context.allocator) -> []string {
	context.allocator = allocator
	commands := make([dynamic]string)
	append(&commands, fmt.aprintf("rm '%s'", project))
	append(&commands, fmt.aprintf("mv '%s' '%s'", aside, project))
	for file in outside {
		append(&commands, fmt.aprintf("sed -i 's|%s|%s|' '%s'", destination, project, file))
	}
	append(&commands, fmt.aprintf("rm -rf '%s'", destination))
	return commands[:]
}
