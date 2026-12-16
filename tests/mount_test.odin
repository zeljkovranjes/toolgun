package tests

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

@(private = "file")
MOUNTINFO :: `42 1 0:36 /@ / rw,noatime shared:1 - btrfs /dev/sda2 rw,compress=zstd:3
211 42 0:56 / /tmp rw,noatime shared:153 - tmpfs tmpfs rw,inode64
60 42 259:4 / /mnt/storage rw,relatime shared:197 - ntfs3 /dev/nvme0n1p2 rw,uid=1000,gid=1000
282 42 259:2 / /mnt/projects rw,nosuid,nodev,relatime shared:245 - fuseblk /dev/nvme1n1p1 rw,user_id=0,group_id=0,allow_other
290 42 8:17 / /mnt/my\040stick rw,relatime - fuseblk /dev/sdb1 rw,user_id=0
`

@(private = "file")
FSTAB :: `# /etc/fstab
UUID=aa262e4e-d6c7-4451-b457-a75019216998 /              btrfs   subvol=/@,defaults,noatime 0 0
tmpfs                                     /tmp           tmpfs   defaults,noatime,mode=1777 0 0
UUID=7A9E65AF9E65649B  /mnt/projects  ntfs-3g  uid=1000,gid=1000,big_writes,windows_names,locale=en_US.UTF-8,hide_hid_files,nofail  0 0
UUID=F852B98B52B94F5E  /mnt/storage  ntfs3  uid=1000,gid=1000,nofail  0 0
`

@(private = "file")
UDEV_PROJECTS :: "E:ID_FS_LABEL=Projects\nE:ID_FS_UUID=7A9E65AF9E65649B\nE:ID_FS_TYPE=ntfs\nE:ID_FS_USAGE=filesystem\n"

// An NTFS volume under ntfs-3g (fuseblk) is slow and its fstab line is found
// by UUID; ntfs3 and an exFAT fuseblk are not; a path's mount is the deepest.
@(test)
slow_ntfs_mounts_are_found_with_their_fstab_line :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	mounts := domain.parse_mountinfo(MOUNTINFO)
	testing.expect_value(t, len(mounts), 5)
	testing.expect_value(t, mounts[4].mountpoint, "/mnt/my stick")

	m, found := domain.mount_of(mounts, "/mnt/projects/sbox/games/bullshido")
	testing.expect(t, found)
	testing.expect_value(t, m.mountpoint, "/mnt/projects")
	testing.expect_value(t, m.device, "259:2")
	home, _ := domain.mount_of(mounts, "/home/me/x")
	testing.expect_value(t, home.mountpoint, "/")
	beside, _ := domain.mount_of(mounts, "/mnt/projects2/x")
	testing.expect_value(t, beside.mountpoint, "/")

	volume := domain.parse_udev_data(UDEV_PROJECTS)
	testing.expect_value(t, volume.fs_type, "ntfs")
	testing.expect_value(t, volume.uuid, "7A9E65AF9E65649B")

	fstab := domain.parse_fstab(FSTAB)
	testing.expect_value(t, len(fstab), 4)
	// Found by UUID even when the mountpoint differs.
	moved := m
	moved.mountpoint = "/media/elsewhere"
	entry, in_fstab := domain.fstab_entry_for(fstab, moved, volume)
	testing.expect(t, in_fstab)
	testing.expect_value(t, entry.line, 4)
	testing.expect_value(t, entry.type, "ntfs-3g")

	testing.expect(t, domain.mount_is_slow_ntfs(m, volume, entry.type))
	testing.expect(t, !domain.mount_is_slow_ntfs(mounts[2], {fs_type = "ntfs"}, "ntfs3"))
	testing.expect(t, !domain.mount_is_slow_ntfs(mounts[4], {fs_type = "exfat"}, ""))
	testing.expect(t, domain.mount_is_slow_ntfs({fstype = "fuse.ntfs-3g"}, {}, ""))
	// No udev record: the fstab type decides.
	testing.expect(t, domain.mount_is_slow_ntfs(m, {}, "ntfs-3g"))

	testing.expect(t, domain.kernel_has_filesystem("nodev\tproc\n\text4\n\tntfs3\n", "ntfs3"))
	testing.expect(t, !domain.kernel_has_filesystem("nodev\tproc\n\text4\n", "ntfs3"))
	testing.expect(t, domain.kernel_at_least("7.3.4-1-cachyos", 6, 2))
	testing.expect(t, domain.kernel_at_least("6.2.0", 6, 2))
	testing.expect(t, !domain.kernel_at_least("6.1.55-lts", 6, 2))
}

// ntfs-3g's options become ntfs3's: kept, mapped or dropped with why, and the
// line keeps its spacing.
@(test)
fstab_lines_are_rewritten_for_ntfs3 :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	options, dropped := domain.ntfs3_options("uid=1000,gid=1000,big_writes,windows_names,locale=en_US.UTF-8,hide_hid_files,umask=022,permissions,nofail,x-gvfs-show", true)
	testing.expect_value(t, options, "uid=1000,gid=1000,windows_names,nohidden,umask=022,nofail,x-gvfs-show")
	testing.expect_value(t, len(dropped), 3)
	testing.expect(t, strings.has_prefix(dropped[0], "big_writes"))
	options, dropped = domain.ntfs3_options("windows_names", false)
	testing.expect_value(t, options, "defaults")
	testing.expect_value(t, len(dropped), 1)

	fstab := domain.parse_fstab(FSTAB)
	line := domain.fstab_line_with(fstab[2], "ntfs3", "uid=1000,gid=1000,nofail")
	testing.expect_value(t, line, "UUID=7A9E65AF9E65649B  /mnt/projects  ntfs3  uid=1000,gid=1000,nofail  0 0")
	short := domain.Fstab_Entry{text = "/dev/sdb1 /mnt/x ntfs-3g"}
	testing.expect_value(t, domain.fstab_line_with(short, "ntfs3", "defaults"), "/dev/sdb1 /mnt/x ntfs3 defaults")
}

@(private = "file")
slow_projects_mount :: proc(type: string, holders: []domain.Holder) -> domain.Slow_Mount {
	fstab := domain.parse_fstab(FSTAB)
	entry := fstab[2]
	entry.type = type
	if type == "ntfs3" {
		entry.text = "UUID=7A9E65AF9E65649B  /mnt/projects  ntfs3  uid=1000,gid=1000,nofail  0 0"
	}
	holds := make([]string, 1)
	holds[0] = "the project bullshido (/mnt/projects/bullshido)"
	projects := make([]string, 1)
	projects[0] = "/mnt/projects/bullshido"
	return {mount = {device = "259:2", mountpoint = "/mnt/projects", fstype = "fuseblk", source = "/dev/nvme1n1p1"}, volume = domain.parse_udev_data(UDEV_PROJECTS), holds = holds, projects = projects, fstab = entry, in_fstab = true, holders = holders}
}

// The step edits fstab and mounts again when nothing holds the mount; with
// fstab already ntfs3 and programs holding it, it says so and offers no edit.
@(test)
the_slow_mount_step_plans_the_ntfs3_fix :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	facts := domain.Setup_Facts{host = .Linux, ntfs3 = true, windows_names = true, root_program = "/usr/bin/pkexec", stamp = "20261202-070538"}
	facts.slow_mounts = {slow_projects_mount("ntfs-3g", nil)}
	step := domain.setup_step(facts, .Slow_Mount, true)
	testing.expect_value(t, step.check, domain.Setup_Check.Fail)
	testing.expect_value(t, step.actor, domain.Setup_Actor.Toolgun)
	testing.expect(t, strings.contains(step.finding, "/etc/fstab line 4"))
	testing.expect(t, strings.contains(step.action, "toolgun project move /mnt/projects/bullshido"))
	testing.expect_value(t, step.command[0], "/usr/bin/pkexec")
	testing.expect_value(t, step.command[5], "/etc/fstab")
	testing.expect_value(t, step.command[6], "/etc/fstab.toolgun.20261202-070538.bak")
	// One edit, one device, then the mountpoint and its device.
	testing.expect_value(t, step.command[7], "1")
	testing.expect_value(t, step.command[8], "4")
	testing.expect_value(t, step.command[10], "UUID=7A9E65AF9E65649B  /mnt/projects  ntfs3  uid=1000,gid=1000,windows_names,nohidden,nofail  0 0")
	testing.expect_value(t, step.command[len(step.command) - 2], "/mnt/projects")
	testing.expect_value(t, len(step.paths), 1)

	// Without a desktop to ask for the password: the user runs it with sudo.
	facts.root_program = ""
	step = domain.setup_step(facts, .Slow_Mount, true)
	testing.expect_value(t, step.actor, domain.Setup_Actor.User)
	testing.expect_value(t, step.command[0], "sudo")

	// Held: fstab changes, the mount waits for the next boot.
	facts.root_program = "/usr/bin/pkexec"
	sbox := []domain.Holder{{4242, "sbox-dev.exe", "/mnt/projects/bullshido/a"}, {4242, "sbox-dev.exe", "/mnt/projects/bullshido/b"}, {77, "fish", "/mnt/projects"}}
	facts.slow_mounts = {slow_projects_mount("ntfs-3g", sbox)}
	fix := domain.ntfs3_fix(facts.slow_mounts, true, true, "/etc/fstab.bak")
	testing.expect_value(t, len(fix.edits), 1)
	testing.expect_value(t, len(fix.remounts), 0)
	testing.expect(t, strings.contains(fix.text[0], "sbox-dev.exe (pid 4242, 2 files), fish (pid 77, 1 file)"))

	// fstab says ntfs3 already, the mount is still ntfs-3g and held.
	facts.slow_mounts = {slow_projects_mount("ntfs3", sbox)}
	step = domain.setup_step(facts, .Slow_Mount, true)
	testing.expect_value(t, step.check, domain.Setup_Check.Unknown)
	testing.expect(t, strings.contains(step.finding, "already says ntfs3"))
	testing.expect(t, strings.contains(step.finding, "sbox-dev.exe (pid 4242"))
	testing.expect_value(t, len(step.command), 0)
	// ... and once nothing holds it: mounted again, fstab left alone.
	facts.slow_mounts = {slow_projects_mount("ntfs3", nil)}
	step = domain.setup_step(facts, .Slow_Mount, true)
	testing.expect_value(t, step.check, domain.Setup_Check.Fail)
	testing.expect_value(t, step.command[7], "0")

	// No ntfs3 in the kernel: nothing to edit, the move is what is left.
	facts.ntfs3 = false
	facts.slow_mounts = {slow_projects_mount("ntfs-3g", nil)}
	step = domain.setup_step(facts, .Slow_Mount, true)
	testing.expect_value(t, step.actor, domain.Setup_Actor.User)
	testing.expect_value(t, len(step.command), 0)

	facts.slow_mounts = nil
	step = domain.setup_step(facts, .Slow_Mount, true)
	testing.expect_value(t, step.check, domain.Setup_Check.Pass)
}

// The root script rewrites the line in a copy of fstab only when the line is
// still what toolgun read, keeps a backup, and takes text awk would escape.
@(test)
the_ntfs3_script_rewrites_fstab :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)

	fstab := join(folder, "fstab")
	backup := join(folder, "fstab.bak")
	put_file(t, fstab, FSTAB)
	old := "UUID=7A9E65AF9E65649B  /mnt/projects  ntfs-3g  uid=1000,gid=1000,big_writes,windows_names,locale=en_US.UTF-8,hide_hid_files,nofail  0 0"
	new := `LABEL=My\040Projects  /mnt/projects  ntfs3  uid=1000,gid=1000,nofail  0 0`
	s := adapters.os_services()
	run :: proc(s: usecases.Services, args: ..string) -> int {
		command := make([dynamic]string)
		append(&command, "/bin/sh", "-c", domain.NTFS3_SCRIPT, "toolgun-ntfs3")
		append(&command, ..args)
		code, _ := s.processes.run(command[:], "", {}, nil)
		return code
	}
	testing.expect_value(t, run(s, fstab, backup, "1", "4", "something else", new, "0"), 1)
	testing.expect_value(t, read_text(fstab), FSTAB)
	testing.expect_value(t, os.exists(backup), false)

	testing.expect_value(t, run(s, fstab, backup, "1", "4", old, new, "0"), 0)
	testing.expect_value(t, read_text(backup), FSTAB)
	want, _ := strings.replace(FSTAB, old, new, 1)
	testing.expect_value(t, read_text(fstab), want)
}

// Git pointers under the old folder move with it; others stay.
@(test)
git_pointers_follow_a_moved_project :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	text, changed := domain.repoint_git("gitdir: /mnt/p/game/.git/worktrees/wt\n", "/mnt/p/game", "/home/me/sbox-projects/game")
	testing.expect(t, changed)
	testing.expect_value(t, text, "gitdir: /home/me/sbox-projects/game/.git/worktrees/wt\n")
	text, changed = domain.repoint_git("/mnt/p/game/inner/.git\n", "/mnt/p/game", "/new/game")
	testing.expect_value(t, text, "/new/game/inner/.git\n")
	_, changed = domain.repoint_git("gitdir: /mnt/p/game2/.git\n", "/mnt/p/game", "/new/game")
	testing.expect(t, !changed)
	_, changed = domain.repoint_git("gitdir: ../.git/modules/lib\n", "/mnt/p/game", "/new/game")
	testing.expect(t, !changed)

	a := []domain.Tree_Entry{{path = "", kind = .Directory, mode = 0o755}, {path = "a", kind = .File, size = 3, hash = 1, mode = 0o644}, {path = "b", kind = .Link, target = "a"}}
	same := []domain.Tree_Entry{{path = "", kind = .Directory, mode = 0o755, modified = 9}, {path = "a", kind = .File, size = 3, hash = 1, mode = 0o644}, {path = "b", kind = .Link, target = "a"}}
	testing.expect_value(t, len(domain.compare_trees(a, same)), 0)
	other := []domain.Tree_Entry{{path = "", kind = .Directory, mode = 0o755}, {path = "a", kind = .File, size = 3, hash = 2, mode = 0o644}, {path = "c", kind = .File}}
	differences := domain.compare_trees(a, other)
	testing.expect_value(t, len(differences), 3)

	free, ok := domain.parse_df_available("Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/sda2 100 40 60 40% /home\n")
	testing.expect(t, ok)
	testing.expect_value(t, free, i64(60 * 1024))
}

// A real move in a temporary folder: a project with a .git folder, a worktree
// inside it and one outside, a link and an executable file. The copy is
// checked, the old path becomes a link, git's pointers name the new folder,
// and the old copy stays until --remove-old.
@(test)
a_project_moves_with_a_link_left_behind :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)

	project := join(folder, "slow", "game")
	outside := join(folder, "game-wt")
	put_file(t, join(project, "game.sbproj"), "{}")
	put_file(t, join(project, "Code", "Player.cs"), "class Player {}\n")
	put_file(t, join(project, "run.sh"), "#!/bin/sh\n")
	_ = os.chmod(join(project, "run.sh"), transmute(os.Permissions)u32(0o755))
	// Odin's os.chtimes keeps microseconds on macOS (utimes) and nanoseconds
	// on Linux: the copy must keep whatever the file system stored.
	set := time.unix(1_700_000_000, 123_456_789)
	_ = os.chtimes(join(project, "Code", "Player.cs"), set, set)
	source_info, _ := os.lstat(join(project, "Code", "Player.cs"), context.allocator)
	past := source_info.modification_time
	testing.expect_value(t, os.symlink("Code/Player.cs", join(project, "player-link")), nil)
	put_file(t, join(project, ".git", "HEAD"), "ref: refs/heads/main\n")
	put_file(t, join(project, ".git", "worktrees", "wt", "gitdir"), strings.concatenate({outside, "/.git\n"}))
	put_file(t, join(outside, ".git"), strings.concatenate({"gitdir: ", project, "/.git/worktrees/wt\n"}))
	put_file(t, join(project, ".git", "worktrees", "inner", "gitdir"), strings.concatenate({project, "/inner/.git\n"}))
	put_file(t, join(project, "inner", ".git"), strings.concatenate({"gitdir: ", project, "/.git/worktrees/inner\n"}))

	s := adapters.os_services()
	destination_folder := join(folder, "fast")
	options := usecases.Move_Options{path = project, to = destination_folder}
	plan := usecases.move_plan(s, options)
	testing.expect_value(t, plan.problem, "")
	destination := join(destination_folder, "game")
	testing.expect_value(t, plan.destination, destination)
	testing.expect(t, plan.files >= 8)

	moved, problem := usecases.move_run(s, plan, options, {}, nil)
	testing.expect_value(t, problem, "")
	testing.expect(t, moved)

	link, link_err := os.read_link(project, context.allocator)
	testing.expect_value(t, link_err, nil)
	testing.expect_value(t, link, destination)
	testing.expect_value(t, read_text(join(project, "Code", "Player.cs")), "class Player {}\n")
	testing.expect(t, os.is_dir(plan.aside))
	testing.expect_value(t, read_text(join(plan.aside, "run.sh")), "#!/bin/sh\n")

	info, _ := os.lstat(join(destination, "run.sh"), context.allocator)
	testing.expect_value(t, transmute(u32)info.mode & 0o777, u32(0o755))
	info, _ = os.lstat(join(destination, "Code", "Player.cs"), context.allocator)
	testing.expect_value(t, time.to_unix_nanoseconds(info.modification_time), time.to_unix_nanoseconds(past))
	copied_link, _ := os.read_link(join(destination, "player-link"), context.allocator)
	testing.expect_value(t, copied_link, "Code/Player.cs")

	testing.expect_value(t, read_text(join(outside, ".git")), strings.concatenate({"gitdir: ", destination, "/.git/worktrees/wt\n"}))
	testing.expect_value(t, read_text(join(destination, ".git", "worktrees", "wt", "gitdir")), strings.concatenate({outside, "/.git\n"}))
	testing.expect_value(t, read_text(join(destination, "inner", ".git")), strings.concatenate({"gitdir: ", destination, "/.git/worktrees/inner\n"}))
	testing.expect_value(t, read_text(join(destination, ".git", "worktrees", "inner", "gitdir")), strings.concatenate({destination, "/inner/.git\n"}))
	// The old copy is left as it was.
	testing.expect_value(t, read_text(join(plan.aside, "inner", ".git")), strings.concatenate({"gitdir: ", project, "/.git/worktrees/inner\n"}))

	// Moving again is refused; --remove-old removes the old copy.
	unrelated := join(folder, "slow", "game.toolgun-moved-notes", "game.sbproj")
	put_file(t, unrelated, "keep")
	other_project := join(folder, "slow", "game.toolgun-moved-20010101-010101", "other.sbproj")
	put_file(t, other_project, "other")
	again := usecases.move_plan(s, options)
	testing.expect(t, again.moved)
	testing.expect(t, again.problem != "")
	remove := usecases.Move_Options{path = project, remove_old = true}
	cleanup := usecases.move_plan(s, remove)
	testing.expect_value(t, cleanup.problem, "")
	// A link restored to the backup after planning must not cause deletion
	// of the now-active project.
	testing.expect_value(t, os.remove(project), nil)
	testing.expect_value(t, os.symlink(plan.aside, project), nil)
	aborted, _ := usecases.move_run(s, cleanup, remove, {}, nil)
	testing.expect(t, !aborted)
	testing.expect_value(t, read_text(join(project, "game.sbproj")), "{}")
	testing.expect_value(t, os.remove(project), nil)
	testing.expect_value(t, os.symlink(destination, project), nil)
	removed, remove_problem := usecases.move_run(s, cleanup, remove, {}, nil)
	testing.expect(t, removed)
	testing.expect_value(t, remove_problem, "")
	testing.expect(t, !os.exists(plan.aside))
	testing.expect_value(t, read_text(join(project, "game.sbproj")), "{}")
	testing.expect_value(t, read_text(unrelated), "keep")
	testing.expect_value(t, read_text(other_project), "other")
}

@(test)
move_preserves_the_source_and_unowned_partial_on_failure :: proc(t: ^testing.T) {
	when ODIN_OS == .Windows {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	project := join(root, "slow", "game")
	sbproj := join(project, "game.sbproj")
	put_file(t, sbproj, "{}")
	s := adapters.os_services()
	to := join(root, "fast")
	wrong := usecases.move_plan(s, {path = join(project, "missing.sbproj"), to = to})
	testing.expect(t, wrong.problem != "")
	alias := join(root, "alias")
	testing.expect_value(t, os.symlink(project, alias), nil)
	nested := usecases.move_plan(s, {path = project, to = join(alias, "nested")})
	testing.expect(t, nested.problem != "")

	options := usecases.Move_Options{path = sbproj, to = to, remove_old = true}
	plan := usecases.move_plan(s, options)
	if !testing.expect_value(t, plan.problem, "") {
		return
	}
	s.files.hash_file = proc(path: string) -> (u128, bool) {return 0, false}
	moved, problem := usecases.move_run(s, plan, options, {}, nil)
	testing.expect(t, !moved && strings.contains(problem, "verify"))
	testing.expect(t, !os.exists(plan.destination) && !os.exists(plan.aside))
	testing.expect_value(t, read_text(sbproj), "{}")
	partial := join(to, "game.toolgun-partial", "notes")
	put_file(t, partial, "not ours")
	moved, problem = usecases.move_run(s, plan, options, {}, nil)
	testing.expect(t, !moved && strings.contains(problem, "already exists"))
	testing.expect_value(t, read_text(partial), "not ours")
}
