#+feature dynamic-literals
package presenters

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"

import "../domain"
import "../jsondoc"
import "../usecases"
// How an install is updated, in a few words.
update_kind_text :: proc(target: usecases.Update_Target) -> string {
	switch target.kind {
	case .Steam:
		branch := target.app.branch != "" ? target.app.branch : "public"
		return fmt.tprintf("Steam, %s", branch)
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
			if domain.steam_update_pending(target.app) {
				return fmt.tprintf("update ready: build %s over %s", target.app.target_build_id, target.app.build_id)
			}
			if target.editor_sync.summary != "" {
				return target.editor_sync.summary
			}
			return fmt.tprintf("update ready: build %s over %s", target.known_build_id, target.app.build_id)
		}
		return fmt.tprintf("up to date, build %s", target.app.build_id)
	case .Git:
		if target.editor_sync.state == .Behind || target.editor_sync.state == .Missing {
			return target.editor_sync.summary
		}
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
			return fmt.tprintf("up to date, build %s (%s)", target.app.build_id, target.editor_sync.summary)
		}
		wanted := target.app.target_build_id != "" && target.app.target_build_id != "0" ? target.app.target_build_id : target.known_build_id
		if wanted == "" {
			wanted = target.app.build_id
		}
		command := domain.steam_uri_command(target.steam_root, "steam://install/" + domain.STEAM_APP_ID, host, context.temp_allocator)
		return fmt.tprintf("Steam updates build %s to %s; toolgun waits for s&box to close, gives Steam %.0f s to start, then asks it: %s", target.app.build_id, wanted, time.duration_seconds(usecases.STEAM_START_WAIT), command_line(command))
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
	case .Restarting_Steam:
		return "Restarting Steam"
	case .Switching_Branch:
		return "Switching branch"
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

// Short badge label for sbox-editor / sbox-dev sync state.
editor_sync_label :: proc(state: domain.Editor_Sync_State) -> string {
	switch state {
	case .Up_To_Date:
		return "Up to date"
	case .Bundled_Only:
		return "Bundled sbox-dev"
	case .Behind:
		return "Behind"
	case .Branch_Mismatch:
		return "Branch mismatch"
	case .Missing:
		return "Missing"
	case .Unknown:
		return "Unknown"
	}
	return ""
}

// Table rows for `toolgun branch`.
branch_rows :: proc(report: usecases.Branch_Report) -> [][]string {
	rows := make([dynamic][]string, 0, len(report.branches) + 1, context.temp_allocator)
	build_head := report.target.kind == .Git ? "Commit" : "Build"
	append(&rows, row("Branch", build_head, "Updated", "Notes"))
	for b in report.branches {
		name := b.current ? strings.concatenate({"* ", b.name}, context.temp_allocator) : strings.concatenate({"  ", b.name}, context.temp_allocator)
		build := b.build_id != "" ? b.build_id : "-"
		updated := b.time_updated > 0 ? format_unix(b.time_updated) : "-"
		notes := b.description
		if b.password_required {
			notes = notes != "" ? fmt.tprintf("%s (password)", notes) : "(password)"
		} else if report.target.kind == .Git && !b.local {
			notes = notes != "" ? fmt.tprintf("%s (origin)", notes) : "(origin)"
		}
		append(&rows, row(name, build, updated, notes))
	}
	return rows[:]
}

// JSON output for `toolgun branch --json`.
branch_json :: proc(report: usecases.Branch_Report) -> jsondoc.Object {
	context.allocator = context.temp_allocator
	text :: proc(s: string) -> jsondoc.Value {return s}
	number :: proc(n: i64) -> jsondoc.Value {return jsondoc.Number(fmt.tprint(n))}
	flag :: proc(v: bool) -> jsondoc.Value {return v}

	kind_str := "copy"
	switch report.target.kind {
	case .Steam:
		kind_str = "steam"
	case .Git:
		kind_str = "git"
	case .Copy:
		kind_str = "copy"
	}

	ed := report.editor_sync
	editor_obj := jsondoc.Object {
		{"state", text(strings.to_lower(fmt.tprint(ed.state)))},
		{"has_sbox_dev", flag(ed.has_sbox_dev)},
		{"has_editor_app", flag(ed.has_editor_app)},
		{"editor_branch", text(ed.editor_app.branch)},
		{"editor_build", text(ed.editor_app.build_id)},
		{"editor_latest_build", text(ed.editor_latest_build)},
		{"engine_latest_build", text(ed.engine_latest_build)},
		{"engine_behind", flag(ed.engine_behind)},
		{"editor_behind", flag(ed.editor_behind)},
		{"summary", text(ed.summary)},
	}

	branches_arr := make(jsondoc.Array, 0, len(report.branches))
	for b in report.branches {
		append(&branches_arr, jsondoc.Object {
			{"name", text(b.name)},
			{"description", text(b.description)},
			{"build_id", text(b.build_id)},
			{"time_updated", number(b.time_updated)},
			{"password_required", flag(b.password_required)},
			{"current", flag(b.current)},
			{"local", flag(b.local)},
		})
	}

	root := jsondoc.Object {
		{"path", text(report.target.engine.path)},
		{"kind", text(kind_str)},
		{"current", text(report.current)},
		{"steam_running", flag(report.steam_running)},
		{"editor_sync", editor_obj},
		{"branches", branches_arr},
	}
	if report.note != "" {
		append(&root, jsondoc.Member{"note", text(report.note)})
	}
	return root
}
