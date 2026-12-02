package presenters

import "base:runtime"
import "core:fmt"
import "core:time"

import "../domain"
import "../usecases"

// How an install is updated, in a few words.
update_kind_text :: proc(target: usecases.Update_Target) -> string {
	switch target.kind {
	case .Steam:
		return "Steam"
	case .Git:
		return target.checkout.branch != "" ? fmt.tprintf("checkout, %s", target.checkout.branch) : "checkout"
	case .Copy:
		return "copy"
	}
	return ""
}

// What an update would do to an install, or why it cannot.
update_target_text :: proc(target: usecases.Update_Target) -> string {
	switch target.kind {
	case .Steam:
		if target.pending {
			return fmt.tprintf("update ready: build %s over %s", target.app.target_build_id, target.app.build_id)
		}
		return fmt.tprintf("up to date, build %s", target.app.build_id)
	case .Git:
		return "git pull, then Setup"
	case .Copy:
		return "cannot be updated: not a Steam install or a checkout"
	}
	return ""
}

// Rows for a list of installs to update: number, path, version, kind and what
// an update does. An install with the same version as one above it says so.
update_target_rows :: proc(targets: []usecases.Update_Target) -> [][]string {
	rows := make([dynamic][]string, context.temp_allocator)
	for target, i in targets {
		what := update_target_text(target)
		if same := same_version_as(targets, i); same > 0 {
			what = fmt.tprintf("%s; same version as %d", what, same)
		}
		append(&rows, row(fmt.tprint(i + 1), target.engine.path, version_text(target.engine), update_kind_text(target), what))
	}
	return rows[:]
}

// The number of an install above this one with the same version, or 0. Source
// builds have no version to compare.
same_version_as :: proc(targets: []usecases.Update_Target, index: int) -> int {
	version := targets[index].engine.version
	if version == "" {
		return 0
	}
	for target, i in targets[:index] {
		if target.engine.version == version {
			return i + 1
		}
	}
	return 0
}

// What toolgun update --dry-run prints for an install.
update_plan_text :: proc(target: usecases.Update_Target, host: runtime.Odin_OS_Type) -> string {
	switch target.kind {
	case .Steam:
		if !target.pending {
			return fmt.tprintf("up to date, build %s", target.app.build_id)
		}
		command := domain.steam_uri_command(target.steam_root, "steam://install/" + domain.STEAM_APP_ID, host, context.temp_allocator)
		return fmt.tprintf("Steam updates build %s to %s; toolgun waits for s&box to close, gives Steam %.0f s to start, then asks it: %s", target.app.build_id, target.app.target_build_id, time.duration_seconds(usecases.STEAM_START_WAIT), command_line(command))
	case .Git:
		setup := domain.checkout_setup_command(host, context.temp_allocator)
		pull := domain.GIT_PULL
		return fmt.tprintf("in %s: %s, then %s", target.checkout.path, command_line(pull[:]), command_line(setup))
	case .Copy:
		return update_target_text(target)
	}
	return ""
}

// An update's state in words, with how far it is when that is known.
update_state_text :: proc(state: usecases.Update_State, permille: int) -> string {
	switch state {
	case .Starting:
		return "Starting"
	case .Waiting_For_Close:
		return "Waiting for s&box to close"
	case .Waiting_For_Steam:
		return "Waiting for Steam"
	case .Queued:
		return "Queued in Steam"
	case .Downloading:
		return fmt.tprintf("Downloading, %d%%", permille / 10)
	case .Staging:
		return fmt.tprintf("Installing, %d%%", permille / 10)
	case .Paused:
		return "Paused in Steam"
	case .Pulling:
		return "Pulling from GitHub"
	case .Building:
		return "Building"
	case .Done:
		return "Up to date"
	case .Failed:
		return "Failed"
	}
	return ""
}
