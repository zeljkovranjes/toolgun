package usecases

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"

import "../domain"
import "../keyvalues"

// Branches available for an install, its active branch, and whether
// sbox-editor / sbox-dev matches it.
Branch_Report :: struct {
	target:        Update_Target,
	current:       string,
	branches:      []domain.Branch,
	editor_sync:   domain.Editor_Sync_Status,
	steam_running: bool,
	// Non-fatal note (e.g. appinfo.vdf missing, or git fetch offline).
	note:          string,
}

// Reads available branches for both s&box (590830) and sbox-editor (2129370)
// from <steam_root>/appcache/appinfo.vdf.
@(private)
read_steam_appinfo_branches :: proc(s: Services, steam_root: string, allocator := context.allocator) -> (engine_branches, editor_branches: []domain.Branch) {
	if steam_root == "" {
		return nil, nil
	}
	path := join({steam_root, "appcache", "appinfo.vdf"}, context.temp_allocator)
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return nil, nil
	}
	if root, parsed := keyvalues.parse_appinfo_app(data, 590830, context.temp_allocator); parsed {
		engine_branches = domain.steam_branches_from_appinfo(root, allocator)
	}
	if root, parsed := keyvalues.parse_appinfo_app(data, 2129370, context.temp_allocator); parsed {
		editor_branches = domain.steam_branches_from_appinfo(root, allocator)
	}
	return engine_branches, editor_branches
}

// Lists branches and sbox-editor sync status for an install.
install_branches :: proc(s: Services, target: Update_Target, fetch := false, allocator := context.allocator) -> (report: Branch_Report) {
	context.allocator = allocator
	report.target = target
	report.steam_running = steam_running(s)
	has_dev := s.files.kind(domain.editor_program(target.engine, context.temp_allocator)) == .File

	switch target.kind {
	case .Steam:
		app := target.app
		if fresh, ok := read_steam_app(s, target.manifest, allocator); ok {
			app = fresh
			report.target.app = fresh
		}
		report.current = app.branch != "" ? app.branch : "public"

		engine_branches, editor_branches := read_steam_appinfo_branches(s, target.steam_root, allocator)
		if len(engine_branches) == 0 {
			fallback := make([dynamic]domain.Branch, 0, 3, allocator)
			append(&fallback, domain.Branch{name = "public", build_id = strings.equal_fold(report.current, "public") ? app.build_id : ""})
			append(&fallback, domain.Branch{name = "staging", description = "Bleeding edge builds", build_id = strings.equal_fold(report.current, "staging") ? app.build_id : ""})
			if !strings.equal_fold(report.current, "public") && !strings.equal_fold(report.current, "staging") {
				append(&fallback, domain.Branch{name = strings.clone(report.current), build_id = app.build_id})
			}
			engine_branches = fallback[:]
			report.note = "Steam's appinfo.vdf was not found; showing default branches"
		}
		for &b in engine_branches {
			b.current = strings.equal_fold(b.name, report.current)
		}
		report.branches = engine_branches

		ed_app := target.editor_app
		has_ed := target.has_editor_app
		if target.editor_manifest != "" {
			if fresh_ed, ed_ok := read_steam_app(s, target.editor_manifest, allocator); ed_ok {
				ed_app = fresh_ed
				has_ed = true
			}
		}
		report.editor_sync = domain.steam_editor_sync_status(app, has_dev, has_ed, ed_app, engine_branches, editor_branches, allocator)
		report.target.editor_sync = report.editor_sync

	case .Git:
		checkout := target.checkout
		if fresh, ok := read_checkout(s, checkout.path); ok {
			checkout = fresh
			report.target.checkout = fresh
		}
		report.current = checkout.branch
		if fetch {
			code, err := s.processes.run({"git", "fetch", "--prune", "origin"}, checkout.path, {}, nil)
			if err != "" || code != 0 {
				report.note = "Could not fetch origin; showing cached git branches"
			}
		}
		out, code, err := run_capture(s, {"git", "for-each-ref", "--format=%(HEAD)|%(refname)|%(objectname:short)|%(committerdate:unix)|%(subject)", "refs/heads", "refs/remotes/origin"}, checkout.path, context.temp_allocator)
		if err == "" && code == 0 {
			report.branches = domain.git_branches_from_refs(out, report.current, allocator)
		}
		if len(report.branches) == 0 && report.current != "" {
			short := len(checkout.commit) > 9 ? checkout.commit[:9] : checkout.commit
			report.branches = slice_clone_branch({domain.Branch{name = strings.clone(report.current), build_id = strings.clone(short), current = true, local = true}}, allocator)
			if report.note == "" {
				report.note = "Could not list git refs; showing current branch only"
			}
		}
		report.editor_sync = git_checkout_editor_sync(s, target.engine, checkout, has_dev, allocator)
		report.target.editor_sync = report.editor_sync

	case .Copy:
		report.editor_sync = target.editor_sync
		report.note = "Copied installs have no Steam manifest or git repository"
	}
	return report
}

// Describes what switch_branch would do without modifying any files or running commands.
switch_branch_plan :: proc(s: Services, target: Update_Target, branch: string, host: runtime.Odin_OS_Type, allocator := context.allocator) -> (plan: string, error: string) {
	context.allocator = allocator
	if strings.trim_space(branch) == "" {
		return "", "branch name cannot be empty"
	}
	switch target.kind {
	case .Copy:
		return "", fmt.aprintf("%s is a copied install; switch branches on a Steam install or git checkout", target.engine.path)

	case .Steam:
		if target.steam_root == "" {
			return "", fmt.aprintf("cannot tell which Steam client owns %s", target.engine.path)
		}
		engine_branches, editor_branches := read_steam_appinfo_branches(s, target.steam_root, context.temp_allocator)
		canonical := branch
		target_build := ""
		if len(engine_branches) > 0 {
			b, found := domain.find_branch(engine_branches, branch)
			if !found {
				return "", unknown_steam_branch_error(branch, engine_branches)
			}
			canonical = b.name
			target_build = b.build_id
		}
		ed_branch := domain.steam_editor_branch_for(canonical, editor_branches)
		b := strings.builder_make()
		fmt.sbprintf(&b, "switch %s from %s to %s", target.engine.path, target.app.branch, canonical)
		if target_build != "" {
			fmt.sbprintf(&b, " (build %s)", target_build)
		}
		fmt.sbprintf(&b, "; update %s and UserAppConfig in localconfig.vdf", target.manifest)
		if target.has_editor_app {
			fmt.sbprintf(&b, ", sync sbox-editor (2129370) on %s", ed_branch)
		}
		cmd := domain.steam_uri_command(target.steam_root, "steam://validate/" + domain.STEAM_APP_ID, host, context.temp_allocator)
		fmt.sbprintf(&b, ", then validate via %s", strings.join(cmd, " ", context.temp_allocator))
		if target.has_editor_app {
			ed_cmd := domain.steam_uri_command(target.steam_root, "steam://validate/" + domain.STEAM_EDITOR_APP_ID, host, context.temp_allocator)
			fmt.sbprintf(&b, " and %s", strings.join(ed_cmd, " ", context.temp_allocator))
		}
		return strings.to_string(b), ""

	case .Git:
		setup := domain.checkout_setup_command(host, context.temp_allocator)
		return fmt.aprintf(
			"in %s: check clean working tree, git fetch --prune origin, switch to %s, git pull --ff-only, then %s to rebuild sbox-dev",
			target.checkout.path,
			branch,
			strings.join(setup, " ", context.temp_allocator),
		), ""
	}
	return "", "unsupported install kind"
}

// Describes what sync_editor would do without modifying files or running commands.
sync_editor_plan :: proc(s: Services, target: Update_Target, host: runtime.Odin_OS_Type, allocator := context.allocator) -> (plan: string, error: string) {
	context.allocator = allocator
	switch target.kind {
	case .Copy:
		return "", fmt.aprintf("%s is a copied install; update sbox-editor on a Steam install or git checkout", target.engine.path)

	case .Steam:
		if target.steam_root == "" {
			return "", fmt.aprintf("cannot tell which Steam client owns %s", target.engine.path)
		}
		engine_branches, editor_branches := read_steam_appinfo_branches(s, target.steam_root, context.temp_allocator)
		ed_branch := domain.steam_editor_branch_for(target.app.branch, editor_branches)
		b := strings.builder_make()
		fmt.sbprintf(&b, "validate s&box (590830, branch %s) so sbox-dev matches", target.app.branch)
		if b590, ok := domain.find_branch(engine_branches, target.app.branch); ok && b590.build_id != "" {
			fmt.sbprintf(&b, " build %s", b590.build_id)
		}
		if target.has_editor_app {
			fmt.sbprintf(&b, " and validate sbox-editor (2129370, branch %s)", ed_branch)
		}
		cmd := domain.steam_uri_command(target.steam_root, "steam://validate/" + domain.STEAM_APP_ID, host, context.temp_allocator)
		fmt.sbprintf(&b, " via %s", strings.join(cmd, " ", context.temp_allocator))
		return strings.to_string(b), ""

	case .Git:
		setup := domain.checkout_setup_command(host, context.temp_allocator)
		return fmt.aprintf(
			"in %s (branch %s): git pull --ff-only (when clean), then %s to rebuild sbox-dev",
			target.checkout.path,
			target.checkout.branch,
			strings.join(setup, " ", context.temp_allocator),
		), ""
	}
	return "", "unsupported install kind"
}

// Switches an install to branch and brings sbox-editor / sbox-dev up to date.
switch_branch :: proc(s: Services, target: Update_Target, branch: string, restart_steam: bool, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	if strings.trim_space(branch) == "" {
		set_state(progress, .Failed)
		return false, "branch name cannot be empty"
	}
	switch target.kind {
	case .Steam:
		return switch_steam_branch(s, target, branch, restart_steam, log, progress)
	case .Git:
		return switch_git_branch(s, target, branch, log, progress)
	case .Copy:
	}
	set_state(progress, .Failed)
	return false, fmt.aprintf("%s is neither a Steam install nor a git checkout; switch branches on one of those", target.engine.path)
}

// Brings sbox-editor (2129370) and sbox-dev up to date with the install's
// current branch.
sync_editor :: proc(s: Services, target: Update_Target, restart_steam: bool, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	switch target.kind {
	case .Steam:
		return sync_steam_editor(s, target, restart_steam, log, progress)
	case .Git:
		return sync_git_editor(s, target, log, progress)
	case .Copy:
	}
	set_state(progress, .Failed)
	return false, fmt.aprintf("%s is neither a Steam install nor a git checkout; cannot update sbox-editor automatically", target.engine.path)
}

@(private = "file")
switch_steam_branch :: proc(s: Services, target: Update_Target, requested_branch: string, restart_steam: bool, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	set_state(progress, .Starting)
	app, read := read_steam_app(s, target.manifest, engine_path = target.engine.path)
	if !read {
		set_state(progress, .Failed)
		return false, fmt.aprintf("could not read %s", target.manifest)
	}

	engine_branches, editor_branches := read_steam_appinfo_branches(s, target.steam_root, context.temp_allocator)
	branch := requested_branch
	target_build := ""
	password_required := false
	if len(engine_branches) > 0 {
		b, found := domain.find_branch(engine_branches, requested_branch)
		if !found {
			set_state(progress, .Failed)
			return false, unknown_steam_branch_error(requested_branch, engine_branches)
		}
		branch = b.name
		target_build = b.build_id
		password_required = b.password_required
	}
	if password_required {
		say(log, "Note: branch %s is password-protected in Steam; unlock it in Steam's Betas settings first if Steam rejects it", branch)
	}
	say(log, "Switching s&box at %s from %s to %s", target.engine.path, app.branch, branch)

	if !wait_for_close(s, target.engine.path, log, progress) {
		set_state(progress, .Failed)
		return false, "cancelled"
	}

	if target.steam_root == "" {
		set_state(progress, .Failed)
		return false, fmt.aprintf("cannot tell which Steam client owns %s; no changes made", target.engine.path)
	}
	roots := []string{target.steam_root}
	restarted := false
	if steam_running(s) {
		if !restart_steam {
			set_state(progress, .Failed)
			return false, "Steam is running and would overwrite the branch change when it exits: close Steam first, or pass --restart-steam"
		}
		set_state(progress, .Restarting_Steam)
		say(log, "Closing Steam so branch changes take effect")
		if problem, closed := steam_close(s, roots); !closed {
			set_state(progress, .Failed)
			return false, problem
		}
		restarted = true
	}

	set_state(progress, .Switching_Branch)
	// Re-read after Steam exited so we keep any fields Steam just wrote.
	raw_manifest, has_manifest := s.files.read_file(target.manifest, context.temp_allocator)
	if !has_manifest {
		set_state(progress, .Failed)
		return false, fmt.aprintf("could not read %s", target.manifest)
	}
	edited_manifest, patched := domain.patch_steam_manifest_branch(string(raw_manifest), branch, target_build, context.temp_allocator)
	if !patched || !s.files.write_file(target.manifest, transmute([]byte)edited_manifest) {
		set_state(progress, .Failed)
		return false, fmt.aprintf("could not update %s", target.manifest)
	}
	say(log, "Updated %s to branch %s (StateFlags=6, FullValidateAfterNextUpdate=1)", target.manifest, branch)

	configs := steam_user_configs(s, roots, context.temp_allocator)
	if err := patch_localconfigs_for_app(s, configs, domain.STEAM_APP_ID, branch, log); err != "" {
		set_state(progress, .Failed)
		return false, err
	}

	// Sync sbox-editor (2129370) if installed in the same library.
	editor_target_build := ""
	has_editor := false
	if target.editor_manifest != "" && s.files.kind(target.editor_manifest) == .File {
		has_editor = true
		ed_branch := domain.steam_editor_branch_for(branch, editor_branches)
		if b, found := domain.find_branch(editor_branches, ed_branch); found {
			editor_target_build = b.build_id
		}
		if ed_raw, ed_ok := s.files.read_file(target.editor_manifest, context.temp_allocator); ed_ok {
			ed_app, _ := read_steam_app(s, target.editor_manifest, context.temp_allocator)
			ed_edited: string
			ed_patched: bool
			if !strings.equal_fold(ed_app.branch, ed_branch) {
				ed_edited, ed_patched = domain.patch_steam_manifest_branch(string(ed_raw), ed_branch, editor_target_build, context.temp_allocator)
				if err := patch_localconfigs_for_app(s, configs, domain.STEAM_EDITOR_APP_ID, ed_branch, log); err != "" {
					set_state(progress, .Failed)
					return false, err
				}
			} else {
				ed_edited, ed_patched = domain.patch_steam_manifest_validate(string(ed_raw), editor_target_build, context.temp_allocator)
			}
			if !ed_patched || !s.files.write_file(target.editor_manifest, transmute([]byte)ed_edited) {
				set_state(progress, .Failed)
				return false, fmt.aprintf("could not update %s", target.editor_manifest)
			}
			say(log, "Queued sbox-editor (2129370) validation on branch %s", ed_branch)
		}
	}

	if restarted || !steam_running(s) {
		set_state(progress, .Restarting_Steam)
		for root in roots {
			say(log, "Starting Steam (%s)", root)
			_ = steam_start(s, root)
		}
	}

	if done, problem := follow_steam_app(
		s,
		target.steam_root,
		target.manifest,
		target.engine.path,
		domain.STEAM_APP_ID,
		"s&box",
		target_build,
		"steam://validate/" + domain.STEAM_APP_ID,
		log,
		progress,
		ask_immediately = true,
	); !done {
		return false, problem
	}

	if has_editor {
		if done, problem := follow_steam_app(
			s,
			target.steam_root,
			target.editor_manifest,
			target.engine.path,
			domain.STEAM_EDITOR_APP_ID,
			"sbox-editor",
			editor_target_build,
			"steam://validate/" + domain.STEAM_EDITOR_APP_ID,
			log,
			progress,
			ask_immediately = true,
		); !done {
			return false, problem
		}
	}

	set_state(progress, .Done, 1000)
	say(log, "Switched s&box to %s and synced sbox-editor", branch)
	return true, ""
}

@(private = "file")
sync_steam_editor :: proc(s: Services, target: Update_Target, restart_steam: bool, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	set_state(progress, .Starting)
	app, read := read_steam_app(s, target.manifest, engine_path = target.engine.path)
	if !read {
		set_state(progress, .Failed)
		return false, fmt.aprintf("could not read %s", target.manifest)
	}

	engine_branches, editor_branches := read_steam_appinfo_branches(s, target.steam_root, context.temp_allocator)
	engine_target_build := ""
	if b, found := domain.find_branch(engine_branches, app.branch); found {
		engine_target_build = b.build_id
	}
	ed_branch := domain.steam_editor_branch_for(app.branch, editor_branches)
	editor_target_build := ""
	if b, found := domain.find_branch(editor_branches, ed_branch); found {
		editor_target_build = b.build_id
	}

	say(log, "Syncing sbox-editor and sbox-dev to match s&box branch %s", app.branch)
	if !wait_for_close(s, target.engine.path, log, progress) {
		set_state(progress, .Failed)
		return false, "cancelled"
	}

	if target.steam_root == "" {
		set_state(progress, .Failed)
		return false, fmt.aprintf("cannot tell which Steam client owns %s; no changes made", target.engine.path)
	}
	roots := []string{target.steam_root}
	restarted := false
	if steam_running(s) {
		if !restart_steam {
			set_state(progress, .Failed)
			return false, "Steam is running and would overwrite manifest validation flags when it exits: close Steam first, or pass --restart-steam"
		}
		set_state(progress, .Restarting_Steam)
		say(log, "Closing Steam so validation and branch sync take effect")
		if problem, closed := steam_close(s, roots); !closed {
			set_state(progress, .Failed)
			return false, problem
		}
		restarted = true
	}

	// Queue validation/update on 590830 (which ships sbox-dev / sbox-dev.exe).
	raw_manifest, has_manifest := s.files.read_file(target.manifest, context.temp_allocator)
	if !has_manifest {
		set_state(progress, .Failed)
		return false, fmt.aprintf("could not read %s", target.manifest)
	}
	edited_manifest, patched := domain.patch_steam_manifest_validate(string(raw_manifest), engine_target_build, context.temp_allocator)
	if !patched || !s.files.write_file(target.manifest, transmute([]byte)edited_manifest) {
		set_state(progress, .Failed)
		return false, fmt.aprintf("could not update %s", target.manifest)
	}
	say(log, "Queued s&box (590830) validation on %s so sbox-dev matches", app.branch)

	// Queue validation/update (and branch fix if needed) on 2129370 when installed.
	has_editor := false
	if target.editor_manifest != "" && s.files.kind(target.editor_manifest) == .File {
		has_editor = true
		if ed_raw, ed_ok := s.files.read_file(target.editor_manifest, context.temp_allocator); ed_ok {
			ed_app, _ := read_steam_app(s, target.editor_manifest, context.temp_allocator)
			ed_edited: string
			ed_patched: bool
			if !strings.equal_fold(ed_app.branch, ed_branch) {
				ed_edited, ed_patched = domain.patch_steam_manifest_branch(string(ed_raw), ed_branch, editor_target_build, context.temp_allocator)
				configs := steam_user_configs(s, roots, context.temp_allocator)
				if err := patch_localconfigs_for_app(s, configs, domain.STEAM_EDITOR_APP_ID, ed_branch, log); err != "" {
					set_state(progress, .Failed)
					return false, err
				}
			} else {
				ed_edited, ed_patched = domain.patch_steam_manifest_validate(string(ed_raw), editor_target_build, context.temp_allocator)
			}
			if !ed_patched || !s.files.write_file(target.editor_manifest, transmute([]byte)ed_edited) {
				set_state(progress, .Failed)
				return false, fmt.aprintf("could not update %s", target.editor_manifest)
			}
			say(log, "Queued sbox-editor (2129370) validation on %s", ed_branch)
		}
	}

	if restarted || !steam_running(s) {
		set_state(progress, .Restarting_Steam)
		for root in roots {
			say(log, "Starting Steam (%s)", root)
			_ = steam_start(s, root)
		}
	}

	if done, problem := follow_steam_app(
		s,
		target.steam_root,
		target.manifest,
		target.engine.path,
		domain.STEAM_APP_ID,
		"s&box",
		engine_target_build,
		"steam://validate/" + domain.STEAM_APP_ID,
		log,
		progress,
		ask_immediately = true,
	); !done {
		return false, problem
	}

	if has_editor {
		if done, problem := follow_steam_app(
			s,
			target.steam_root,
			target.editor_manifest,
			target.engine.path,
			domain.STEAM_EDITOR_APP_ID,
			"sbox-editor",
			editor_target_build,
			"steam://validate/" + domain.STEAM_EDITOR_APP_ID,
			log,
			progress,
			ask_immediately = true,
		); !done {
			return false, problem
		}
	}

	set_state(progress, .Done, 1000)
	say(log, "sbox-editor and sbox-dev are up to date with %s", app.branch)
	return true, ""
}

@(private = "file")
switch_git_branch :: proc(s: Services, target: Update_Target, branch: string, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	root := target.checkout.path
	set_state(progress, .Starting)
	say(log, "Switching checkout at %s to branch %s", root, branch)

	if !wait_for_close(s, target.engine.path, log, progress) {
		set_state(progress, .Failed)
		return false, "cancelled"
	}

	// Refuse dirty working trees so we never lose local edits.
	status_out, status_code, status_err := run_capture(s, {"git", "status", "--porcelain"}, root, context.temp_allocator)
	if status_err != "" || status_code != 0 {
		set_state(progress, .Failed)
		return false, status_err != "" ? fmt.aprintf("could not run git: %s", status_err) : fmt.aprintf("git status failed with exit code %d", status_code)
	}
	if strings.trim_space(status_out) != "" {
		set_state(progress, .Failed)
		return false, "the checkout has uncommitted changes: commit, stash or discard them before switching branches"
	}

	set_state(progress, .Pulling)
	if !run_step(s, {"git", "fetch", "--prune", "origin"}, root, "git fetch", log, progress) {
		return false, "git fetch failed; the console shows why"
	}

	has_local := git_ref_exists(s, root, strings.concatenate({"refs/heads/", branch}, context.temp_allocator))
	has_remote := git_ref_exists(s, root, strings.concatenate({"refs/remotes/origin/", branch}, context.temp_allocator))
	if !has_local && !has_remote {
		set_state(progress, .Failed)
		return false, fmt.aprintf("branch '%s' was not found locally or on origin", branch)
	}

	set_state(progress, .Switching_Branch)
	if has_local {
		if !run_step(s, {"git", "switch", branch}, root, "git switch", log, progress) {
			return false, "git switch failed; the console shows why"
		}
	} else {
		remote_ref := strings.concatenate({"origin/", branch}, context.temp_allocator)
		if !run_step(s, {"git", "checkout", "-B", branch, remote_ref}, root, "git checkout", log, progress) {
			return false, "git checkout failed; the console shows why"
		}
	}

	if has_remote {
		set_state(progress, .Pulling)
		if !run_step(s, {"git", "pull", "--ff-only"}, root, "git pull", log, progress) {
			return false, "git pull --ff-only failed; the console shows why"
		}
	} else {
		say(log, "Branch %s is local-only; skipping git pull", branch)
	}

	set_state(progress, .Building)
	setup := domain.checkout_setup_command(ODIN_OS, context.temp_allocator)
	if !run_step(s, setup, root, "Setup", log, progress) {
		return false, "Setup failed; the console shows why"
	}

	set_state(progress, .Done, 1000)
	say(log, "Switched checkout to %s and rebuilt sbox-dev", branch)
	return true, ""
}

@(private = "file")
sync_git_editor :: proc(s: Services, target: Update_Target, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	root := target.checkout.path
	set_state(progress, .Starting)
	say(log, "Updating sbox-dev for checkout at %s (branch %s)", root, target.checkout.branch)

	if !wait_for_close(s, target.engine.path, log, progress) {
		set_state(progress, .Failed)
		return false, "cancelled"
	}

	status_out, status_code, status_err := run_capture(s, {"git", "status", "--porcelain"}, root, context.temp_allocator)
	if status_err == "" && status_code == 0 && strings.trim_space(status_out) == "" {
		set_state(progress, .Pulling)
		if !run_step(s, {"git", "pull", "--ff-only"}, root, "git pull", log, progress) {
			return false, "git pull --ff-only failed; the console shows why"
		}
	} else {
		say(log, "Checkout has local edits; skipping git pull and running Setup to rebuild sbox-dev")
	}

	set_state(progress, .Building)
	setup := domain.checkout_setup_command(ODIN_OS, context.temp_allocator)
	if !run_step(s, setup, root, "Setup", log, progress) {
		return false, "Setup failed; the console shows why"
	}

	set_state(progress, .Done, 1000)
	say(log, "sbox-dev is up to date for branch %s", target.checkout.branch)
	return true, ""
}

@(private = "file")
run_step :: proc(s: Services, command: []string, root: string, what: string, log: Line_Handler, progress: ^Update_Progress) -> bool {
	say(log, "$ %s", strings.join(command, " ", context.temp_allocator))
	code, problem := s.processes.run(command, root, log, progress)
	switch {
	case progress_cancelled(progress):
		set_state(progress, .Failed)
		say(log, "Cancelled during %s", what)
		return false
	case problem != "":
		set_state(progress, .Failed)
		say(log, "Could not run %s: %s", command[0], problem)
		return false
	case code != 0:
		set_state(progress, .Failed)
		say(log, "%s failed with exit code %d", what, code)
		return false
	}
	return true
}

@(private = "file")
git_ref_exists :: proc(s: Services, root: string, ref: string) -> bool {
	code, err := s.processes.run({"git", "show-ref", "--verify", "--quiet", ref}, root, {}, nil)
	return err == "" && code == 0
}

@(private)
git_checkout_editor_sync :: proc(s: Services, engine: domain.Engine, checkout: domain.Checkout, has_dev: bool, allocator := context.allocator) -> domain.Editor_Sync_Status {
	dev_mtime, _ := s.files.modified(domain.editor_program(engine, context.temp_allocator))
	behind := 0
	if checkout.branch != "" {
		rev_range := strings.concatenate({"HEAD..origin/", checkout.branch}, context.temp_allocator)
		if out, code, err := run_capture(s, {"git", "rev-list", "--count", rev_range}, checkout.path, context.temp_allocator); err == "" && code == 0 {
			behind, _ = strconv.parse_int(strings.trim_space(out), 10)
		}
	}
	head_time: i64
	if out, code, err := run_capture(s, {"git", "show", "-s", "--format=%ct", "HEAD"}, checkout.path, context.temp_allocator); err == "" && code == 0 {
		head_time, _ = strconv.parse_i64(strings.trim_space(out), 10)
	}
	return domain.git_editor_sync_status(checkout, has_dev, behind, dev_mtime, head_time, allocator)
}

@(private = "file")
patch_localconfigs_for_app :: proc(s: Services, configs: []string, app_id: string, branch: string, log: Line_Handler) -> string {
	for config in configs {
		raw, ok := s.files.read_file(config, context.temp_allocator)
		if !ok {
			continue
		}
		text := string(raw)
		edited, patched := domain.patch_localconfig_branch(text, app_id, branch, context.temp_allocator)
		if !patched {
			return fmt.aprintf("could not set UserAppConfig.%s in %s", app_id, config)
		}
		if edited != text {
			if !s.files.write_file(config, transmute([]byte)edited) {
				return fmt.aprintf("could not write %s", config)
			}
			say(log, "Updated UserAppConfig.%s in %s", app_id, config)
		}
	}
	return ""
}

@(private = "file")
unknown_steam_branch_error :: proc(branch: string, available: []domain.Branch) -> string {
	names := make([]string, len(available), context.temp_allocator)
	for b, i in available {
		names[i] = b.name
	}
	return fmt.aprintf("unknown Steam branch '%s'; available: %s", branch, strings.join(names, ", ", context.temp_allocator))
}

// Runs a short command and captures its output lines joined by '\n'.
@(private = "file")
run_capture :: proc(s: Services, command: []string, working_directory: string, allocator := context.allocator) -> (output: string, exit_code: int, error: string) {
	b := strings.builder_make(allocator)
	handler := Line_Handler {
		procedure = proc(data: rawptr, line: string) {
			builder := (^strings.Builder)(data)
			strings.write_string(builder, line)
			strings.write_byte(builder, '\n')
		},
		data = &b,
	}
	exit_code, error = s.processes.run(command, working_directory, handler, nil)
	return strings.to_string(b), exit_code, error
}

@(private = "file")
slice_clone_branch :: proc(list: []domain.Branch, allocator := context.allocator) -> []domain.Branch {
	out := make([]domain.Branch, len(list), allocator)
	copy(out, list)
	return out
}
