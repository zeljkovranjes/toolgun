package domain

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../keyvalues"

// A branch available for an s&box install: a Steam beta branch from
// appinfo.vdf, or a local/remote branch of an sbox-public git checkout.
Branch :: struct {
	name:              string,
	description:       string,
	// Steam: buildid from appinfo.vdf. Git: short commit hash.
	build_id:          string,
	// Unix seconds of the last update (0 when unknown).
	time_updated:      i64,
	password_required: bool,
	current:           bool,
	// Git: whether a local branch exists (false when only on origin).
	local:             bool,
}

// How well sbox-editor (app 2129370) and sbox-dev match the install's branch.
Editor_Sync_State :: enum {
	Up_To_Date,
	Behind,
	Branch_Mismatch,
	Missing,
	// Native Steam installs ship sbox-dev inside 590830 without app 2129370.
	Bundled_Only,
	Unknown,
}

Editor_Sync_Status :: struct {
	state:               Editor_Sync_State,
	has_sbox_dev:        bool,
	has_editor_app:      bool,
	editor_app:          Steam_App,
	editor_latest_build: string,
	engine_latest_build: string,
	engine_behind:       bool,
	editor_behind:       bool,
	summary:             string,
}

// Whether a Steam app is behind either its manifest TargetBuildID or a newer
// build ID known from appinfo.vdf for its current branch.
steam_app_behind :: proc(app: Steam_App, known_build_id: string) -> bool {
	if steam_update_pending(app) {
		return true
	}
	return known_build_id != "" && app.build_id != "" && app.build_id != known_build_id
}

// Extracts Steam branches from a parsed appinfo.vdf tree for an app.
// Accepts either the top-level appinfo root (containing an "appinfo" child)
// or the "appinfo" node directly.
steam_branches_from_appinfo :: proc(root: keyvalues.Node, allocator := context.allocator) -> []Branch {
	context.allocator = allocator
	appinfo := root
	if inner, ok := keyvalues.find(root, "appinfo"); ok {
		appinfo = inner
	}
	depots, has_depots := keyvalues.find(appinfo, "depots")
	if !has_depots {
		return nil
	}
	branches_node, has_branches := keyvalues.find(depots, "branches")
	if !has_branches {
		return nil
	}
	value :: proc(node: keyvalues.Node, key: string) -> string {
		child, _ := keyvalues.find(node, key)
		return child.value
	}
	list := make([dynamic]Branch, 0, len(branches_node.children))
	for child in branches_node.children {
		if child.key == "" {
			continue
		}
		updated, _ := strconv.parse_i64(value(child, "timeupdated"), 10)
		pwd := value(child, "pwdrequired")
		append(&list, Branch {
			name              = strings.clone(child.key),
			description       = strings.clone(value(child, "description")),
			build_id          = strings.clone(value(child, "buildid")),
			time_updated      = updated,
			password_required = pwd != "" && pwd != "0",
		})
	}
	slice.sort_by(list[:], steam_branch_less)
	return list[:]
}

@(private = "file")
steam_branch_rank :: proc(name: string) -> int {
	if strings.equal_fold(name, "public") {
		return 0
	}
	if strings.equal_fold(name, "staging") {
		return 1
	}
	return 2
}

@(private = "file")
steam_branch_less :: proc(a, b: Branch) -> bool {
	ra, rb := steam_branch_rank(a.name), steam_branch_rank(b.name)
	if ra != rb {
		return ra < rb
	}
	if a.time_updated != b.time_updated {
		return a.time_updated > b.time_updated
	}
	return a.name < b.name
}

// Finds a branch by name (case-insensitive for Steam, exact or fold fallback).
find_branch :: proc(branches: []Branch, name: string) -> (branch: Branch, found: bool) {
	for b in branches {
		if b.name == name {
			return b, true
		}
	}
	for b in branches {
		if strings.equal_fold(b.name, name) {
			return b, true
		}
	}
	return {}, false
}

// Parses `git for-each-ref --format="%(HEAD)|%(refname)|%(objectname:short)|%(committerdate:unix)|%(subject)" refs/heads refs/remotes/origin`.
git_branches_from_refs :: proc(output: string, current_branch: string, allocator := context.allocator) -> []Branch {
	context.allocator = allocator
	list := make([dynamic]Branch)
	index_by_name := make(map[string]int, context.temp_allocator)

	rest := output
	for line in strings.split_lines_iterator(&rest) {
		if strings.trim_space(line) == "" {
			continue
		}
		// Split into at most 5 pipe-delimited fields so subjects with '|' stay intact.
		parts := split_fields_n(line, '|', 5)
		if len(parts) < 4 {
			continue
		}
		head_mark := strings.trim_space(parts[0])
		ref := strings.trim_space(parts[1])
		short_hash := strings.trim_space(parts[2])
		unix_time, _ := strconv.parse_i64(strings.trim_space(parts[3]), 10)
		subject := len(parts) >= 5 ? strings.trim_space(parts[4]) : ""

		is_local := false
		name := ""
		switch {
		case strings.has_prefix(ref, "refs/heads/"):
			name = ref[len("refs/heads/"):]
			is_local = true
		case strings.has_prefix(ref, "refs/remotes/origin/"):
			name = ref[len("refs/remotes/origin/"):]
			if name == "HEAD" {
				continue
			}
		case:
			continue
		}
		if name == "" {
			continue
		}
		is_current := head_mark == "*" || (current_branch != "" && name == current_branch)

		if idx, exists := index_by_name[name]; exists {
			b := &list[idx]
			b.local ||= is_local
			b.current ||= is_current
			// Prefer the local ref's commit when current, else the newer commit.
			if (is_local && is_current) || (!b.current && unix_time > b.time_updated) {
				b.build_id = strings.clone(short_hash)
				b.time_updated = unix_time
				b.description = strings.clone(subject)
			}
		} else {
			index_by_name[name] = len(list)
			append(&list, Branch {
				name         = strings.clone(name),
				description  = strings.clone(subject),
				build_id     = strings.clone(short_hash),
				time_updated = unix_time,
				current      = is_current,
				local        = is_local,
			})
		}
	}
	slice.sort_by(list[:], git_branch_less)
	return list[:]
}

@(private = "file")
git_branch_rank :: proc(b: Branch) -> int {
	if b.current {
		return 0
	}
	if b.name == "master" || b.name == "main" {
		return 1
	}
	if b.local {
		return 2
	}
	return 3
}

@(private = "file")
git_branch_less :: proc(a, b: Branch) -> bool {
	ra, rb := git_branch_rank(a), git_branch_rank(b)
	if ra != rb {
		return ra < rb
	}
	if a.time_updated != b.time_updated {
		return a.time_updated > b.time_updated
	}
	return a.name < b.name
}

@(private = "file")
split_fields_n :: proc(s: string, sep: byte, max_fields: int) -> []string {
	out := make([dynamic]string, 0, max_fields, context.temp_allocator)
	start := 0
	for i := 0; i < len(s) && len(out) < max_fields - 1; i += 1 {
		if s[i] == sep {
			append(&out, s[start:i])
			start = i + 1
		}
	}
	append(&out, s[start:])
	return out[:]
}

// Which branch sbox-editor (2129370) should track for an s&box (590830) branch:
// the same branch if 2129370 defines it in appinfo.vdf, else "public".
steam_editor_branch_for :: proc(engine_branch: string, editor_branches: []Branch) -> string {
	if b, ok := find_branch(editor_branches, engine_branch); ok {
		return b.name
	}
	return "public"
}

// Computes whether sbox-dev and sbox-editor (2129370) match a Steam install's
// current branch and latest known builds.
steam_editor_sync_status :: proc(
	engine_app: Steam_App,
	has_sbox_dev: bool,
	has_editor_app: bool,
	editor_app: Steam_App,
	engine_branches: []Branch,
	editor_branches: []Branch,
	allocator := context.allocator,
) -> (status: Editor_Sync_Status) {
	context.allocator = allocator
	status.has_sbox_dev = has_sbox_dev
	status.has_editor_app = has_editor_app
	status.editor_app = editor_app

	branch := engine_app.branch != "" ? engine_app.branch : "public"
	if eb, ok := find_branch(engine_branches, branch); ok {
		status.engine_latest_build = strings.clone(eb.build_id)
	}
	status.engine_behind = steam_app_behind(engine_app, status.engine_latest_build)

	if has_editor_app {
		want_editor_branch := steam_editor_branch_for(branch, editor_branches)
		if edb, ok := find_branch(editor_branches, want_editor_branch); ok {
			status.editor_latest_build = strings.clone(edb.build_id)
		}
		status.editor_behind = steam_app_behind(editor_app, status.editor_latest_build)
		cur_editor_branch := editor_app.branch != "" ? editor_app.branch : "public"
		branch_mismatch := !strings.equal_fold(cur_editor_branch, want_editor_branch)

		engine_target := engine_app.target_build_id != "" && engine_app.target_build_id != "0" ? engine_app.target_build_id : status.engine_latest_build
		editor_target := editor_app.target_build_id != "" && editor_app.target_build_id != "0" ? editor_app.target_build_id : status.editor_latest_build

		switch {
		case !has_sbox_dev:
			status.state = .Missing
			status.summary = "sbox-dev is missing from the s&box install; validate to restore it"
		case branch_mismatch:
			status.state = .Branch_Mismatch
			status.summary = fmt.aprintf("sbox-editor (2129370) is on %s, expected %s", cur_editor_branch, want_editor_branch)
		case status.engine_behind && status.editor_behind:
			status.state = .Behind
			status.summary = fmt.aprintf("s&box (%s -> %s) and sbox-editor (%s -> %s) are behind", engine_app.build_id, engine_target, editor_app.build_id, editor_target)
		case status.editor_behind:
			status.state = .Behind
			status.summary = fmt.aprintf("sbox-editor (2129370) build %s is behind %s", editor_app.build_id, editor_target)
		case status.engine_behind:
			status.state = .Behind
			status.summary = fmt.aprintf("sbox-dev ships with s&box (build %s is behind %s on %s)", engine_app.build_id, engine_target, branch)
		case:
			status.state = .Up_To_Date
			status.summary = fmt.aprintf("sbox-dev and sbox-editor (build %s) match %s", editor_app.build_id, branch)
		}
		return status
	}

	// No separate 2129370 manifest (e.g. native Linux Steam install where
	// sbox-dev lives directly inside app 590830).
	engine_target := engine_app.target_build_id != "" && engine_app.target_build_id != "0" ? engine_app.target_build_id : status.engine_latest_build
	switch {
	case !has_sbox_dev:
		status.state = .Missing
		status.summary = "sbox-dev is missing from the s&box install; validate to restore it"
	case status.engine_behind:
		status.state = .Behind
		status.summary = fmt.aprintf("bundled sbox-dev is behind %s (%s -> %s)", branch, engine_app.build_id, engine_target)
	case:
		status.state = .Bundled_Only
		status.summary = fmt.aprintf("bundled sbox-dev matches %s (build %s)", branch, engine_app.build_id)
	}
	return status
}

// Computes sbox-dev build status for a git checkout of sbox-public.
git_editor_sync_status :: proc(
	checkout: Checkout,
	has_sbox_dev: bool,
	behind_commits: int,
	sbox_dev_mtime: i64,
	head_commit_time: i64,
	allocator := context.allocator,
) -> (status: Editor_Sync_Status) {
	context.allocator = allocator
	status.has_sbox_dev = has_sbox_dev
	branch := checkout.branch != "" ? checkout.branch : "detached"
	short := len(checkout.commit) > 9 ? checkout.commit[:9] : checkout.commit
	switch {
	case !has_sbox_dev:
		status.state = .Missing
		status.summary = fmt.aprintf("sbox-dev is not built yet for %s; run Setup", branch)
	case behind_commits > 0:
		status.state = .Behind
		status.engine_behind = true
		status.editor_behind = true
		status.summary = fmt.aprintf("checkout is %d %s behind origin/%s; pull and run Setup", behind_commits, behind_commits == 1 ? "commit" : "commits", branch)
	case sbox_dev_mtime > 0 && head_commit_time > 0 && sbox_dev_mtime + 60 < head_commit_time:
		status.state = .Behind
		status.editor_behind = true
		status.summary = fmt.aprintf("sbox-dev predates %s (%s); run Setup to rebuild", branch, short)
	case:
		status.state = .Up_To_Date
		status.summary = short != "" ? fmt.aprintf("sbox-dev built for %s (%s)", branch, short) : fmt.aprintf("sbox-dev built for %s", branch)
	}
	return status
}

// Where Steam stores an app's hex-encoded binary VDF config in localconfig.vdf.
user_app_config_path :: proc(app_id: string, allocator := context.allocator) -> []string {
	path := []string{"UserLocalConfigStore", "UserAppConfig", app_id}
	copied := make([]string, len(path), allocator)
	copy(copied, path)
	return copied
}

// Edits appmanifest_<appid>.acf in place to switch to branch and trigger a
// full update/validation on Steam's next start.
patch_steam_manifest_branch :: proc(text: string, branch: string, target_build_id: string, allocator := context.allocator) -> (edited: string, ok: bool) {
	cur := text
	target := target_build_id != "" ? target_build_id : "0"
	cur = keyvalues.set_value(cur, {"AppState", "UserConfig", "BetaKey"}, branch, context.temp_allocator) or_return
	cur = keyvalues.set_value(cur, {"AppState", "MountedConfig", "BetaKey"}, branch, context.temp_allocator) or_return
	cur = keyvalues.set_value(cur, {"AppState", "StateFlags"}, "6", context.temp_allocator) or_return
	cur = keyvalues.set_value(cur, {"AppState", "FullValidateAfterNextUpdate"}, "1", context.temp_allocator) or_return
	cur = keyvalues.set_value(cur, {"AppState", "TargetBuildID"}, target, allocator) or_return
	return cur, true
}

// Edits appmanifest_<appid>.acf in place to queue an update and full validation
// on the app's current branch.
patch_steam_manifest_validate :: proc(text: string, target_build_id: string, allocator := context.allocator) -> (edited: string, ok: bool) {
	cur := text
	target := target_build_id != "" ? target_build_id : "0"
	cur = keyvalues.set_value(cur, {"AppState", "StateFlags"}, "6", context.temp_allocator) or_return
	cur = keyvalues.set_value(cur, {"AppState", "FullValidateAfterNextUpdate"}, "1", context.temp_allocator) or_return
	cur = keyvalues.set_value(cur, {"AppState", "TargetBuildID"}, target, allocator) or_return
	return cur, true
}

// Edits a user's localconfig.vdf in place so UserAppConfig.<app_id> has
// UserConfig.BetaKey set to branch in Steam's hex-encoded binary VDF format.
patch_localconfig_branch :: proc(text: string, app_id: string, branch: string, allocator := context.allocator) -> (edited: string, ok: bool) {
	path := user_app_config_path(app_id, context.temp_allocator)
	existing, _ := keyvalues.get_value(text, path, context.temp_allocator)
	patched_hex := keyvalues.patch_user_app_config_hex(existing, branch, context.temp_allocator) or_return
	return keyvalues.set_value(text, path, patched_hex, allocator)
}
