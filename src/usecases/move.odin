package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import "../domain"

// toolgun project move: a project folder copied to a fast local disk, checked
// file by file, and a link left at the old path, so every path to it (Steam's,
// the editor's, scripts, git remotes, Wine's Z: drive) still works.
Move_Options :: struct {
	// The project's folder or its .sbproj.
	path:       string,
	// The folder it goes into; ~/sbox-projects when empty.
	to:         string,
	// Remove the old copy once the new one is checked, or, for a project moved
	// before, now.
	remove_old: bool,
}

Move_Plan :: struct {
	// The folder as given (links not resolved) and where it goes.
	project:     string,
	destination: string,
	// What the old folder is renamed to, beside it.
	aside:       string,
	// Moved before: the project is a link to destination; old copies beside it.
	moved:       bool,
	old_copies:  []string,
	bytes:       i64,
	files:       int,
	free:        i64,
	// Why it cannot be done; empty when it can.
	problem:     string,
}

// What a move would do and whether it can, without changing anything.
move_plan :: proc(s: Services, options: Move_Options, allocator := context.allocator) -> (plan: Move_Plan) {
	context.allocator = allocator
	if ODIN_OS == .Windows {
		plan.problem = "moving a project with a link left behind is for Linux and macOS"
		return
	}
	path := options.path == "" ? s.env.working_directory(context.temp_allocator) : options.path
	if !filepath.is_abs(path) {
		path = join({s.env.working_directory(context.temp_allocator), path})
	}
	path, _ = filepath.clean(path, context.allocator)
	if strings.has_suffix(path, domain.PROJECT_EXTENSION) && s.files.kind(path) != .Directory {
		if s.files.kind(path) != .File {
			plan.problem = fmt.aprintf("%s is not a project file", path)
			return
		}
		path = filepath.dir(path)
	}
	plan.project = path

	entry, exists := s.files.stat(path, context.allocator)
	if !exists {
		plan.problem = fmt.aprintf("%s does not exist", path)
		return
	}
	if entry.kind == .Link {
		plan.moved = true
		plan.destination = entry.target
		if !filepath.is_abs(entry.target) {
			plan.destination = join({filepath.dir(path), entry.target})
		}
		projects := project_files(s, plan.destination)
		if len(projects) == 1 {
			plan.old_copies = old_copies(s, path, projects[0])
		}
		switch {
		case !options.remove_old:
			plan.problem = fmt.aprintf("%s was moved to %s already; --remove-old removes the old copy (%d left)", path, plan.destination, len(plan.old_copies))
		case len(projects) != 1:
			plan.problem = fmt.aprintf("%s must have exactly one %s: the old copies stay", plan.destination, domain.PROJECT_EXTENSION)
		case len(plan.old_copies) == 0:
			plan.problem = fmt.aprintf("%s was moved to %s already, and no matching old copy is left beside it", path, plan.destination)
		case:
			if holders, ok := s.processes.holders(plan.old_copies, context.temp_allocator); len(holders) > 0 {
				plan.problem = fmt.aprintf("programs have files open in the old copy: %s", domain.holders_text(holders))
			} else if !ok {
				plan.problem = "toolgun cannot tell which programs have files open in the old copy"
			}
		}
		return
	}
	if entry.kind != .Directory || len(project_files(s, path)) != 1 {
		plan.problem = fmt.aprintf("%s is not a project folder: it needs exactly one %s", path, domain.PROJECT_EXTENSION)
		return
	}
	home, _ := s.env.get("HOME", context.temp_allocator)
	plan.destination = domain.move_destination(path, options.to, home)
	if !filepath.is_abs(plan.destination) {
		plan.destination = join({s.env.working_directory(context.temp_allocator), plan.destination})
	}
	plan.aside = domain.moved_aside_path(path, domain.file_stamp(time.now()))

	real := s.files.absolute_path(path, context.temp_allocator)
	if _, taken := s.files.stat(plan.destination, context.temp_allocator); taken {
		plan.problem = fmt.aprintf("%s exists already: choose another folder with --to", plan.destination)
		return
	}
	if domain.path_within(plan.destination, real) || domain.path_within(plan.destination, path) {
		plan.problem = "the new folder cannot be inside the project"
		return
	}

	// The disk it goes to: the nearest folder of the destination that exists.
	existing := filepath.dir(plan.destination)
	for s.files.kind(existing) == .Missing && existing != "/" {
		existing = filepath.dir(existing)
	}
	if s.files.kind(existing) != .Directory {
		plan.problem = fmt.aprintf("%s is not a folder", existing)
		return
	}
	if domain.path_within(s.files.absolute_path(existing, context.temp_allocator), real) {
		plan.problem = "the new folder cannot be inside the project"
		return
	}
	if problem := move_conflict(s, plan); problem != "" {
		plan.problem = problem
		return
	}
	mounts := read_mounts(s, context.temp_allocator)
	fstab_data, _ := s.files.read_file("/etc/fstab", context.temp_allocator)
	fstab := domain.parse_fstab(string(fstab_data), context.temp_allocator)
	if len(mounts) > 0 {
		if to, slow, _ := path_mount(s, mounts, fstab, existing); slow {
			plan.problem = fmt.aprintf("%s is on %s, an ntfs-3g mount as slow as the project's: choose a folder on a Linux file system with --to", plan.destination, to.mountpoint)
			return
		}
	}

	walk_size(s, real, &plan.bytes, &plan.files)
	if output, code, _ := run_collect(s, {"df", "-Pk", existing}, ""); code == 0 {
		if free, ok := domain.parse_df_available(output); ok {
			plan.free = free
			// Room for the copy and a twentieth to spare.
			if free < plan.bytes + plan.bytes / 20 {
				plan.problem = fmt.aprintf("%s has %s free, and the project takes %s", existing, size_text(free), size_text(plan.bytes))
				return
			}
		}
	}
	if holders, ok := s.processes.holders({real}, context.temp_allocator); len(holders) > 0 {
		plan.problem = fmt.aprintf("programs have files open in the project: %s; close them first", domain.holders_text(holders))
	} else if !ok {
		plan.problem = "toolgun cannot tell which programs have files open here"
	}
	return
}

// What move_run will do, line by line, for --dry-run and the confirmation.
move_plan_lines :: proc(plan: Move_Plan, options: Move_Options, allocator := context.allocator) -> []string {
	context.allocator = allocator
	lines := make([dynamic]string)
	if plan.moved {
		append(&lines, fmt.aprintf("%s links to %s.", plan.project, plan.destination))
		for old in plan.old_copies {
			append(&lines, fmt.aprintf("Remove the old copy %s.", old))
		}
		return lines[:]
	}
	append(&lines, fmt.aprintf("Copy %s (%d files, %s) to %s with cp -a (permissions, times, links and .git kept).", plan.project, plan.files, size_text(plan.bytes), plan.destination))
	append(&lines, "Check every file of the copy against the original: kind, size, permissions, modification time and an XXH3 digest of its bytes.")
	append(&lines, "Point git worktree and submodule files that name the old folder at the new one.")
	append(&lines, fmt.aprintf("Rename %s to %s and put a link to %s in its place.", plan.project, filepath.base(plan.aside), plan.destination))
	if options.remove_old {
		append(&lines, fmt.aprintf("Remove the old copy %s.", plan.aside))
	} else {
		append(&lines, fmt.aprintf("Keep the old copy %s until toolgun project move %s --remove-old.", plan.aside, plan.project))
	}
	append(&lines, "toolgun's recent projects keep the old path, which the link serves.")
	return lines[:]
}

// Neither a partial copy nor an old backup belongs to this operation. Check
// again after confirmation, before cp can merge with an existing directory.
@(private = "file")
move_conflict :: proc(s: Services, plan: Move_Plan) -> string {
	partial := strings.concatenate({plan.destination, ".toolgun-partial"}, context.temp_allocator)
	for path in ([]string{partial, plan.aside}) {
		if _, exists := s.files.stat(path, context.temp_allocator); exists {
			return fmt.aprintf("%s already exists; move it aside before trying again", path)
		}
	}
	return ""
}

// Carries a move plan out. Returns why it stopped; whatever it did is undone
// unless the link is in place.
move_run :: proc(s: Services, plan: Move_Plan, options: Move_Options, log: Line_Handler, progress: ^Progress) -> (ok: bool, error: string) {
	if plan.problem != "" {
		return false, plan.problem
	}
	if plan.moved {
		// The user may have restored the original or repointed its link while
		// the confirmation was open. Delete only the backups they approved.
		current := move_plan(s, options, context.temp_allocator)
		if current.problem != "" {
			return false, current.problem
		}
		if !current.moved || current.destination != plan.destination {
			return false, "the project's link changed; the old copies stay"
		}
		for old in plan.old_copies {
			if !slice.contains(current.old_copies, old) {
				return false, fmt.tprintf("%s is no longer an old copy; nothing removed", old)
			}
		}
		for old in plan.old_copies {
			say(log, "Removing %s", old)
			if !s.files.remove_all(old) {
				return false, fmt.tprintf("could not remove %s", old)
			}
		}
		return true, ""
	}
	if problem := move_conflict(s, plan); problem != "" {
		return false, problem
	}
	partial := strings.concatenate({plan.destination, ".toolgun-partial"}, context.temp_allocator)
	if !s.files.make_directory(filepath.dir(plan.destination)) {
		return false, fmt.tprintf("could not make %s", filepath.dir(plan.destination))
	}
	real := s.files.absolute_path(plan.project, context.temp_allocator)
	say(log, "Copying %s (%s) to %s", plan.project, size_text(plan.bytes), plan.destination)
	code, problem := s.processes.run({"cp", "-a", real, partial}, "", log, progress)
	switch {
	case progress_cancelled(progress):
		s.files.remove_all(partial)
		return false, "cancelled"
	case problem != "" || code != 0:
		s.files.remove_all(partial)
		return false, fmt.tprintf("cp -a failed%s%s; nothing changed", problem != "" ? ": " : "", problem)
	}

	say(log, "Checking the copy file by file")
	source, source_error := tree_entries(s, real, progress)
	if source_error != "" {
		s.files.remove_all(partial)
		return false, source_error
	}
	copied, copy_error := tree_entries(s, partial, progress)
	if copy_error != "" || progress_cancelled(progress) {
		s.files.remove_all(partial)
		return false, copy_error != "" ? copy_error : "cancelled"
	}
	if differences := domain.compare_trees(source, copied, 10, context.temp_allocator); len(differences) > 0 {
		s.files.remove_all(partial)
		return false, fmt.tprintf("the copy is not the same, so nothing changed: %s", strings.join(differences, "; ", context.temp_allocator))
	}
	say(log, "     %d entries are the same", len(source))

	// The copy's own git pointers name the new folder; pointers in other
	// folders (worktrees outside, a main repository outside) change once the
	// link is in place.
	olds := [2]string{real, plan.project}
	outside := make([dynamic]string, context.temp_allocator)
	for entry in copied {
		name := filepath.base(entry.path)
		is_dot_git := name == ".git" && entry.kind == .File
		is_worktree_record := name == "gitdir" && entry.kind == .File && strings.contains(entry.path, ".git/worktrees/")
		if !is_dot_git && !is_worktree_record {
			continue
		}
		file := join({partial, entry.path}, context.temp_allocator)
		data, read := s.files.read_file(file, context.temp_allocator)
		if !read {
			continue
		}
		text := string(data)
		pointed := strings.trim_space(strings.trim_prefix(strings.trim_space(text), "gitdir:"))
		inside := false
		for old in olds {
			if edited, changed := domain.repoint_git(text, old, plan.destination, context.temp_allocator); changed {
				if !s.files.write_file(file, transmute([]byte)edited) {
					s.files.remove_all(partial)
					return false, fmt.tprintf("could not write %s; nothing changed", file)
				}
				say(log, "     %s now names %s", entry.path, plan.destination)
				inside = true
				break
			}
		}
		if inside || !filepath.is_abs(pointed) {
			continue
		}
		// Outside: a worktree's .git file, or the main repository's record of
		// this worktree (its gitdir file).
		record := is_dot_git ? join({pointed, "gitdir"}, context.temp_allocator) : pointed
		append(&outside, record)
	}

	if holders, checked := s.processes.holders({real}, context.temp_allocator); len(holders) > 0 || !checked {
		s.files.remove_all(partial)
		if !checked {
			return false, "toolgun cannot tell which programs have files open here; nothing changed"
		}
		return false, fmt.tprintf("programs opened files in the project while it was copied: %s; nothing changed", domain.holders_text(holders))
	}
	for path in ([]string{plan.destination, plan.aside}) {
		if _, exists := s.files.stat(path, context.temp_allocator); exists {
			s.files.remove_all(partial)
			return false, fmt.tprintf("%s appeared during the copy; nothing changed", path)
		}
	}
	if !s.files.rename(partial, plan.destination) {
		s.files.remove_all(partial)
		return false, fmt.tprintf("could not rename %s to %s; nothing changed", partial, plan.destination)
	}
	if !s.files.rename(plan.project, plan.aside) {
		return false, fmt.tprintf("could not rename %s to %s; the checked copy is at %s, the project unchanged", plan.project, plan.aside, plan.destination)
	}
	if !s.files.make_link(plan.destination, plan.project) {
		if !s.files.rename(plan.aside, plan.project) {
			return false, fmt.tprintf("could not make the link, nor rename %s back to %s: do that yourself", plan.aside, plan.project)
		}
		return false, fmt.tprintf("could not make a link at %s; the project is as it was, the checked copy at %s", plan.project, plan.destination)
	}
	say(log, "%s now links to %s", plan.project, plan.destination)

	changed_outside := make([dynamic]string, context.temp_allocator)
	for record in outside {
		data, read := s.files.read_file(record, context.temp_allocator)
		if !read {
			continue
		}
		for old in olds {
			if edited, changed := domain.repoint_git(string(data), old, plan.destination, context.temp_allocator); changed {
				if s.files.write_file(record, transmute([]byte)edited) {
					say(log, "     %s now names %s", record, plan.destination)
					append(&changed_outside, record)
				} else {
					say(log, "     could not write %s: it names the old path, which the link serves", record)
				}
				break
			}
		}
	}

	if options.remove_old {
		say(log, "Removing the old copy %s", plan.aside)
		if !s.files.remove_all(plan.aside) {
			say(log, "Could not remove %s; remove it yourself", plan.aside)
		}
	} else {
		say(log, "The old copy stays at %s; remove it with: toolgun project move %s --remove-old", plan.aside, plan.project)
		say(log, "To undo:")
		for command in domain.move_undo_commands(plan.project, plan.aside, plan.destination, changed_outside[:], context.temp_allocator) {
			say(log, "  %s", command)
		}
	}
	return true, ""
}

// The old copies beside a moved project: <name>.toolgun-moved-<stamp>.
@(private = "file")
old_copies :: proc(s: Services, project, sbproj: string) -> []string {
	parent := filepath.dir(project)
	entries, _ := s.files.list_directory(parent, context.temp_allocator)
	prefix := strings.concatenate({filepath.base(project), domain.MOVED_MARK}, context.temp_allocator)
	list := make([dynamic]string)
	live := s.files.absolute_path(project, context.temp_allocator)
	for entry in entries {
		if !strings.has_prefix(entry.name, prefix) || entry.kind != .Directory || entry.link {
			continue
		}
		stamp := entry.name[len(prefix):]
		if len(stamp) != len("20060102-150405") || stamp[8] != '-' ||
		   strings.trim(stamp[:8], "0123456789") != "" || strings.trim(stamp[9:], "0123456789") != "" {
			continue
		}
		old := join({parent, entry.name})
		if !domain.path_within(live, s.files.absolute_path(old, context.temp_allocator)) && s.files.kind(join({old, sbproj}, context.temp_allocator)) == .File {
			append(&list, old)
		}
	}
	return list[:]
}

// Every entry under root, sorted by path, each file with its digest.
@(private = "file")
tree_entries :: proc(s: Services, root: string, progress: ^Progress) -> ([]domain.Tree_Entry, string) {
	list := make([dynamic]domain.Tree_Entry, context.temp_allocator)
	// The adapter uses a 1 MiB temporary read buffer. Reuse its storage across
	// files rather than keeping a buffer per file until the whole move ends.
	scratch := pass_arena()
	defer virtual.arena_destroy(&scratch)
	walk :: proc(s: Services, root, relative: string, list: ^[dynamic]domain.Tree_Entry, progress: ^Progress, scratch: ^virtual.Arena) -> string {
		if progress_cancelled(progress) {
			return "cancelled"
		}
		full := relative == "" ? root : join({root, relative}, context.temp_allocator)
		entry, ok := s.files.stat(full, context.temp_allocator)
		if !ok {
			return fmt.aprintf("could not inspect %s; nothing changed", full)
		}
		entry.path = relative
		if entry.kind == .File {
			virtual.arena_free_all(scratch)
			context.temp_allocator = virtual.arena_allocator(scratch)
			entry.hash, ok = s.files.hash_file(full)
			if !ok {
				return fmt.aprintf("could not verify %s; nothing changed", full)
			}
		}
		append(list, entry)
		if entry.kind != .Directory {
			return ""
		}
		children, listed := s.files.list_directory(full, context.temp_allocator)
		if !listed {
			return fmt.aprintf("could not list %s; nothing changed", full)
		}
		for child in children {
			path := relative == "" ? child.name : strings.concatenate({relative, "/", child.name}, context.temp_allocator)
			if problem := walk(s, root, path, list, progress, scratch); problem != "" {
				return problem
			}
		}
		return ""
	}
	if problem := walk(s, root, "", &list, progress, &scratch); problem != "" {
		return nil, problem
	}
	slice.sort_by(list[:], proc(a, b: domain.Tree_Entry) -> bool {return a.path < b.path})
	return list[:], ""
}

// The bytes and files under a folder, not following links.
@(private = "file")
walk_size :: proc(s: Services, folder: string, bytes: ^i64, files: ^int) {
	children, _ := s.files.list_directory(folder, context.temp_allocator)
	for child in children {
		full := join({folder, child.name}, context.temp_allocator)
		switch {
		case child.link:
			files^ += 1
		case child.kind == .Directory:
			walk_size(s, full, bytes, files)
		case:
			entry, _ := s.files.stat(full, context.temp_allocator)
			bytes^ += entry.size
			files^ += 1
		}
	}
}

// A size in the largest unit that keeps it above 1: 2.4 GB.
size_text :: proc(bytes: i64) -> string {
	switch {
	case bytes >= 1 << 30:
		return fmt.tprintf("%.1f GB", f64(bytes) / f64(1 << 30))
	case bytes >= 1 << 20:
		return fmt.tprintf("%.1f MB", f64(bytes) / f64(1 << 20))
	case bytes >= 1 << 10:
		return fmt.tprintf("%.1f KB", f64(bytes) / f64(1 << 10))
	}
	return fmt.tprintf("%d bytes", bytes)
}
