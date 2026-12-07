package domain

import "base:runtime"
import "core:fmt"
import "core:path/filepath"
import "core:strings"

// Steam's EAppState bits toolgun reads from an app manifest.
APP_STATE_UPDATE_REQUIRED :: 2
APP_STATE_UPDATE_QUEUED :: 8
APP_STATE_UPDATE_RUNNING :: 256
APP_STATE_UPDATE_PAUSED :: 512
APP_STATE_UPDATE_STARTED :: 1024
// Any of these: Steam is not done with an update.
APP_STATE_UPDATING :: APP_STATE_UPDATE_REQUIRED | APP_STATE_UPDATE_RUNNING | APP_STATE_UPDATE_PAUSED | APP_STATE_UPDATE_STARTED

// The Steam editor app's folder: a launcher that runs sbox-dev from s&box's.
STEAM_EDITOR_INSTALL_DIR :: "sbox-editor"

// How an install is brought up to date.
Update_Kind :: enum {
	// Steam updates it; toolgun asks and follows.
	Steam,
	// A checkout of sbox-public: git pull, then its Setup.
	Git,
	// A copied folder: nothing toolgun can update.
	Copy,
}

// The Steam library folder an install lives in, and the manifest Steam keeps
// for it: <library>/steamapps/common/sbox has <library>/steamapps/appmanifest_590830.acf.
steam_manifest_path :: proc(engine_path: string, allocator := context.allocator) -> string {
	return steam_manifest_path_for_app(engine_path, STEAM_APP_ID, allocator)
}

// The appmanifest_<app_id>.acf in the same Steam library as engine_path.
steam_manifest_path_for_app :: proc(engine_path: string, app_id: string, allocator := context.allocator) -> string {
	steamapps := filepath.dir(filepath.dir(engine_path))
	path, _ := filepath.join({steamapps, strings.concatenate({"appmanifest_", app_id, ".acf"}, context.temp_allocator)}, allocator)
	return path
}

// Where Steam stands with an update, from the app's manifest.
Steam_Phase :: enum {
	// Nothing pending: the installed build is the newest.
	Up_To_Date,
	// Pending, and Steam has not started on it.
	Waiting,
	Queued,
	Downloading,
	// Writing the downloaded files into the install.
	Staging,
	Paused,
	Failed,
	// The build that was pending is installed.
	Done,
}

// The phase of an update to target (the TargetBuildID when it began), and how
// far it is, from 0 to 1. Done needs the build, the flags and the result to
// agree, as Steam writes the manifest in several passes.
steam_phase :: proc(app: Steam_App, target: string) -> (phase: Steam_Phase, fraction: f32) {
	updating := app.state_flags & APP_STATE_UPDATING != 0
	switch {
	case target != "" && app.build_id == target && !updating && app.update_result == 0:
		return .Done, 1
	case app.update_result != 0 && app.state_flags & APP_STATE_UPDATE_STARTED == 0:
		return .Failed, 0
	case app.state_flags & APP_STATE_UPDATE_PAUSED != 0:
		return .Paused, 0
	case app.state_flags & (APP_STATE_UPDATE_STARTED | APP_STATE_UPDATE_RUNNING) != 0:
		if app.bytes_to_stage > 0 && app.bytes_downloaded >= app.bytes_to_download {
			return .Staging, ratio(app.bytes_staged, app.bytes_to_stage)
		}
		return .Downloading, ratio(app.bytes_downloaded, app.bytes_to_download)
	case app.state_flags & APP_STATE_UPDATE_QUEUED != 0:
		return .Queued, 0
	case !updating && !steam_update_pending(app):
		return .Up_To_Date, 1
	}
	return .Waiting, 0
}

@(private = "file")
ratio :: proc(done, total: i64) -> f32 {
	return total > 0 ? clamp(f32(done) / f32(total), 0, 1) : 0
}

// Steam's EAppUpdateError, in words, for the codes an update meets.
steam_update_error :: proc(code: int) -> string {
	switch code {
	case 0:
		return ""
	case 2:
		return "the update was paused"
	case 3:
		return "the update was cancelled"
	case 4:
		return "Steam suspended the update"
	case 6:
		return "no internet connection"
	case 7:
		return "the connection timed out"
	case 10:
		return "Steam could not read from the disk"
	case 11:
		return "Steam could not write to the disk"
	case 12:
		return "not enough disk space"
	case 13:
		return "corrupt content"
	case 16:
		return "s&box is running"
	case 21:
		return "Steam's content servers could not be reached"
	case 32:
		return "downloads are turned off in Steam"
	}
	return fmt.tprintf("Steam's update error %d", code)
}

// The running programs that keep an install from being updated: Steam does not
// update a running app, and a build cannot replace files in use. For a Steam
// install that includes the editor launcher in its own folder beside it.
update_blockers :: proc(executables: []string, engine_path: string, allocator := context.allocator) -> []string {
	editor, _ := filepath.join({filepath.dir(engine_path), STEAM_EDITOR_INSTALL_DIR}, context.temp_allocator)
	blockers := make([dynamic]string, allocator)
	for executable in executables {
		if inside(executable, engine_path) || inside(executable, editor) {
			append(&blockers, executable)
		}
	}
	return blockers[:]
}

@(private = "file")
inside :: proc(path, folder: string) -> bool {
	return len(path) > len(folder) && strings.has_prefix(path, folder) && (path[len(folder)] == '/' || path[len(folder)] == '\\')
}

// The command that hands a steam:// URI to the Steam client owning root, so a
// machine with several clients (native and Flatpak) gets the right one. Steam
// starts if it is not running.
steam_uri_command :: proc(root: string, uri: string, host: runtime.Odin_OS_Type, allocator := context.allocator) -> []string {
	context.allocator = allocator
	_, wine := wine_of_steam_root(root, context.temp_allocator)
	switch {
	case host == .Windows || wine:
		// Steam's own handler for steam:// runs it as steam.exe -- URI.
		return steam_client_command(root, host, "--", uri)
	case host == .Darwin:
		return slice_of("open", uri)
	}
	return steam_client_command(root, host, uri)
}

// The Steam client that owns root, run with args: steam.exe on Windows and in
// toolgun's Wine on macOS, steam_osx in Steam.app on macOS, and on Linux the
// native, Flatpak or Snap launcher by where root is.
steam_client_command :: proc(root: string, host: runtime.Odin_OS_Type, args: ..string) -> []string {
	if wine, ok := wine_of_steam_root(root); ok && host != .Windows {
		return wine_steam_command(wine, ..args)
	}
	program: []string
	switch {
	case host == .Windows:
		steam, _ := filepath.join({root, "steam.exe"})
		program = slice_of(steam)
	case host == .Darwin:
		program = slice_of("/Applications/Steam.app/Contents/MacOS/steam_osx")
	case strings.contains(root, "/.var/app/com.valvesoftware.Steam/"):
		program = slice_of("flatpak", "run", "com.valvesoftware.Steam")
	case strings.contains(root, "/snap/steam/"):
		program = slice_of("snap", "run", "steam")
	case:
		program = slice_of("steam")
	}
	command := make([]string, len(program) + len(args))
	copy(command, program)
	copy(command[len(program):], args)
	return command
}

// The commands that update a checkout of sbox-public: pull, then the Setup that
// fetches the native binaries and builds the engine (its README's "Staying up
// to date").
GIT_PULL :: [?]string{"git", "pull", "--ff-only"}

checkout_setup_command :: proc(host: runtime.Odin_OS_Type, allocator := context.allocator) -> []string {
	context.allocator = allocator
	if host == .Windows {
		return slice_of("cmd", "/c", "Setup.bat")
	}
	return slice_of("sh", "./Setup.sh")
}
