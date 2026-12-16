package main

import "core:fmt"
import "core:os"
import "core:testing"

@(private = "file")
put :: proc(t: ^testing.T, folder, name, text: string) {
	path := join(folder, name)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)text) == nil, path)
	when ODIN_OS != .Windows {
		_ = os.chmod(path, {.Read_User, .Write_User, .Execute_User})
	}
}

@(private = "file")
text_of :: proc(folder, name: string) -> string {
	data, _ := os.read_entire_file(join(folder, name), context.temp_allocator)
	return string(data)
}

// A release's files, each holding the version it came from.
@(private = "file")
release :: proc(t: ^testing.T, folder, version: string) {
	_ = os.make_directory_all(folder)
	for name in FILES {
		put(t, folder, name, version)
	}
	for name in DIRECTORIES {
		dir := join(folder, name)
		_ = os.mkdir(dir)
		put(t, dir, fmt.tprintf("toolgun-%s.dll", name), version)
	}
}

// An install of 0.1.0 with a staged 0.2.0, as the launcher leaves them.
@(private = "file")
staged :: proc(t: ^testing.T) -> (temp, root, stage, folder, backup: string) {
	err: os.Error
	temp, err = os.make_directory_temp("", "toolgun-updater-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "no temporary folder")
	root = join(temp, "toolgun")
	release(t, root, "0.1.0")
	// What the user's own work left beside the packaged files.
	put(t, join(root, "mocap"), "models.cache", "mine")
	put(t, root, "notes.txt", "mine")
	stage = join(root, STAGE_PREFIX + "test")
	folder = "toolgun-0.2.0-" + PLATFORM
	release(t, join(stage, folder), "0.2.0")
	return temp, root, stage, folder, join(root, BACKUP_PREFIX + "test")
}

@(test)
update_replaces_the_release_and_keeps_the_users_files :: proc(t: ^testing.T) {
	temp, root, stage, folder, backup := staged(t)
	defer os.remove_all(temp)
	tx: Transaction
	defer delete(tx.moves)
	testing.expect_value(t, apply(&tx, root, stage, folder, backup), "")
	for name in FILES {
		testing.expect_value(t, text_of(root, name), "0.2.0")
		testing.expect_value(t, text_of(backup, name), "0.1.0")
	}
	testing.expect_value(t, text_of(join(root, "mocap"), "toolgun-mocap.dll"), "0.2.0")
	testing.expect_value(t, text_of(join(root, "mocap"), "models.cache"), "mine")
	testing.expect_value(t, text_of(root, "notes.txt"), "mine")
	when ODIN_OS != .Windows {
		info, _ := os.stat(join(root, GUI), context.temp_allocator)
		testing.expect(t, .Execute_User in info.mode, "the launcher lost its executable bit")
	}
}

@(test)
update_that_fails_midway_restores_the_old_release :: proc(t: ^testing.T) {
	temp, root, stage, folder, backup := staged(t)
	defer os.remove_all(temp)
	// Everything before the launcher installs; the launcher is not there.
	testing.expect(t, os.remove(join(join(stage, folder), GUI)) == nil, "fixture")
	tx: Transaction
	defer delete(tx.moves)
	testing.expect(t, apply(&tx, root, stage, folder, backup) != "", "an incomplete release installed")
	testing.expect_value(t, text_of(root, CLI), "0.2.0")
	testing.expect(t, rollback(&tx), "the rollback failed")
	for name in FILES {
		testing.expect_value(t, text_of(root, name), "0.1.0")
	}
	testing.expect_value(t, text_of(join(root, "hook"), "toolgun-hook.dll"), "0.1.0")
	testing.expect_value(t, text_of(join(root, "mocap"), "models.cache"), "mine")
}

@(test)
update_refuses_the_same_version_and_foreign_folders :: proc(t: ^testing.T) {
	temp, root, stage, folder, backup := staged(t)
	defer os.remove_all(temp)
	tx: Transaction
	defer delete(tx.moves)
	put(t, root, "VERSION", "0.2.0")
	testing.expect(t, apply(&tx, root, stage, folder, backup) != "", "reinstalled the installed version")
	put(t, root, "VERSION", "0.1.0")
	for name in ([]string{"../toolgun-0.2.0-" + PLATFORM, "toolgun-0.2.0-other", "toolgun-0.3.0-" + PLATFORM}) {
		testing.expect(t, apply(&tx, root, stage, name, backup) != "", name)
	}
	testing.expect_value(t, len(tx.moves), 0)
	testing.expect_value(t, text_of(root, GUI), "0.1.0")
}
