package adapters

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"

import "../domain"
import "../usecases"

@(private = "file")
EXE :: ".exe" when ODIN_OS == .Windows else ""
@(private = "file")
HELPER :: "toolgun-update" + EXE

// The progress counter holds the download's permille, then the two local steps.
TOOLGUN_VERIFY :: 1001
TOOLGUN_UNPACK :: 1002

// Windows ships bsdtar, which reads the release ZIP. Name the system's copy: a
// GNU tar ahead of it on the PATH (Git, MSYS) reads C: as a host name.
@(private = "file")
tar_program :: proc() -> string {
	when ODIN_OS == .Windows {
		if root, ok := os.lookup_env("SystemRoot", context.temp_allocator); ok && root != "" {
			return join_path(context.temp_allocator, root, "System32", "tar.exe")
		}
	}
	return "tar"
}

// Downloads, verifies and unpacks a release beside the running install, so
// the updater only renames within one filesystem. The caller owns the
// returned folder until the updater takes it over.
toolgun_stage :: proc(release: domain.Toolgun_Release, progress: ^usecases.Progress) -> (stage, error: string) {
	exe, path_error := os.get_executable_path(context.temp_allocator)
	if path_error != nil {
		return "", "Cannot locate the Toolgun installation."
	}
	root := filepath.dir(exe)
	helper := join_path(context.temp_allocator, root, HELPER)
	if !os.exists(helper) {
		return "", "The updater is missing. Download the complete Toolgun release and try again."
	}
	dir, err := os.make_directory_temp(root, ".toolgun-update-*", context.allocator)
	if err != nil {
		return "", "Cannot write to the Toolgun folder. Move Toolgun to a folder you can write to and try again."
	}
	defer if stage == "" {
		_ = os.remove_all(dir)
	}

	archive := join_path(context.temp_allocator, dir, ODIN_OS == .Windows ? "package.zip" : "package.tar.gz")
	Download :: struct {
		path:     string,
		size:     i64,
		progress: ^usecases.Progress,
	}
	download := Download{archive, release.size, progress}
	// Each line of curl's bar is only a cue to read the file's size, so the
	// figure never depends on curl's version or locale.
	report := usecases.Line_Handler {
		data = &download,
		procedure = proc(data: rawptr, line: string) {
			d := (^Download)(data)
			if info, e := os.stat(d.path, context.temp_allocator); e == nil {
				sync.atomic_store(&d.progress.count, int(min(1000, info.size * 1000 / d.size)))
			}
		},
	}
	code, problem := run_process(
		{"curl", "--disable", "--proto", "=https", "--proto-redir", "=https", "--fail", "--location", "--progress-bar", "--connect-timeout", "20", "--speed-limit", "1024", "--speed-time", "30", "--max-filesize", fmt.tprint(release.size), "--output", archive, release.url},
		dir,
		report,
		progress,
	)
	if usecases.progress_cancelled(progress) {
		return "", "Update cancelled."
	}
	if code != 0 || problem != "" {
		return "", "The download failed. Check your connection and free disk space, then try again."
	}
	sync.atomic_store(&progress.count, TOOLGUN_VERIFY)
	info, stat_err := os.stat(archive, context.temp_allocator)
	if stat_err != nil || info.size != release.size || !file_has_sha256(archive, release.sha256) {
		return "", "The download failed verification. Toolgun has not been changed."
	}
	sync.atomic_store(&progress.count, TOOLGUN_UNPACK)
	code, problem = run_process({tar_program(), "-xf", archive, "-C", dir}, dir, {}, progress)
	if usecases.progress_cancelled(progress) {
		return "", "Update cancelled."
	}
	if code != 0 || problem != "" {
		return "", "Could not unpack the update. Check your free disk space and try again."
	}
	_ = os.remove(archive)

	package_dir := join_path(context.temp_allocator, dir, release.folder)
	marker, marker_error := os.read_entire_file(join_path(context.temp_allocator, package_dir, "VERSION"), context.temp_allocator)
	if marker_error != nil || strings.trim_space(string(marker)) != release.version {
		return "", "The downloaded package does not match the version asked for."
	}
	// Run the new release's updater: it knows that release's files.
	staged := join_path(context.temp_allocator, dir, HELPER)
	if os.copy_file(staged, join_path(context.temp_allocator, package_dir, HELPER)) != nil {
		return "", "The downloaded package has no updater."
	}
	when ODIN_OS != .Windows {
		if os.chmod(staged, {.Read_User, .Write_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other}) != nil {
			return "", "Could not prepare the updater in the Toolgun folder."
		}
	}
	return dir, ""
}

// Starts the staged updater as our own child: it installs once this process
// has exited, then starts the new window.
toolgun_handoff :: proc(stage, folder: string) -> string {
	return start_process({join_path(context.temp_allocator, stage, HELPER), fmt.tprint(os.get_pid()), folder}, stage, nil)
}

// What an earlier update could not delete while it ran: files of the old
// version still in use, and on Windows the updater's own running copy.
toolgun_cleanup :: proc() {
	exe, path_error := os.get_executable_path(context.temp_allocator)
	if path_error != nil {
		return
	}
	root := filepath.dir(exe)
	// An update is running, or one could not be undone and its old files are kept.
	if os.exists(join_path(context.temp_allocator, root, ".toolgun-update.lock")) {
		return
	}
	entries, _ := os.read_all_directory_by_path(root, context.temp_allocator)
	for item in entries {
		if item.type != .Directory {
			continue
		}
		dir := join_path(context.temp_allocator, root, item.name)
		if strings.has_prefix(item.name, ".toolgun-old-") {
			_ = os.remove_all(dir)
		} else if ODIN_OS == .Windows && strings.has_prefix(item.name, ".toolgun-update-") {
			// Never a download in progress or a backup: only the lone updater.
			files, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
			if len(files) == 1 && files[0].name == HELPER && files[0].type == .Regular {
				_ = os.remove(join_path(context.temp_allocator, dir, HELPER))
				_ = os.remove(dir)
			}
		}
	}
}
