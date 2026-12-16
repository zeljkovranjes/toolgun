package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import "../domain"
import "../keyvalues"

// An install and how toolgun can bring it up to date.
Update_Target :: struct {
	engine:          domain.Engine,
	kind:            domain.Update_Kind,
	// Steam: the app manifest toolgun follows, the client that owns its library,
	// and what the manifest said when the target was made.
	manifest:        string,
	steam_root:      string,
	app:             domain.Steam_App,
	// Latest build ID known for the current branch from appinfo.vdf (if available).
	known_build_id:  string,
	// Steam sbox-editor (app 2129370) manifest in the same library, when installed.
	editor_manifest: string,
	editor_app:      domain.Steam_App,
	has_editor_app:  bool,
	// Git: the checkout the install's game folder is in.
	checkout:        domain.Checkout,
	// Current branch name (Steam BetaKey or Git branch).
	branch:          string,
	// Whether sbox-editor / sbox-dev matches the install's branch and latest build.
	editor_sync:     domain.Editor_Sync_Status,
	// Whether an update is known to be waiting: Steam's pending build (or
	// appinfo.vdf showing a newer build for s&box or sbox-editor). A checkout's
	// is known from origin or GitHub.
	pending:         bool,
}

// How each install found can be updated, in the order given.
update_targets :: proc(s: Services, installs: []domain.Engine, allocator := context.allocator) -> []Update_Target {
	context.allocator = allocator
	targets := make([]Update_Target, len(installs))
	for engine, i in installs {
		target := &targets[i]
		target.engine = engine
		target.kind = .Copy
		has_dev := s.files.kind(domain.editor_program(engine, context.temp_allocator)) == .File
		manifest := domain.steam_manifest_path(engine.path)
		if app, ok := read_steam_app(s, manifest, engine_path = engine.path); ok {
			target.kind = .Steam
			target.manifest = manifest
			target.app = app
			target.branch = app.branch
			library := filepath.dir(filepath.dir(filepath.dir(engine.path)))
			target.steam_root, _ = steam_root_of(s, library)

			editor_manifest := domain.steam_manifest_path_for_app(engine.path, domain.STEAM_EDITOR_APP_ID)
			if ed_app, ed_ok := read_steam_app(s, editor_manifest); ed_ok {
				target.editor_manifest = editor_manifest
				target.editor_app = ed_app
				target.has_editor_app = true
			}

			engine_branches, editor_branches := read_steam_appinfo_branches(s, target.steam_root, context.temp_allocator)
			target.editor_sync = domain.steam_editor_sync_status(
				app,
				has_dev,
				target.has_editor_app,
				target.editor_app,
				engine_branches,
				editor_branches,
			)
			target.known_build_id = target.editor_sync.engine_latest_build
			target.pending = target.editor_sync.engine_behind || target.editor_sync.editor_behind || target.editor_sync.state == .Branch_Mismatch
		} else if checkout, is_checkout := engine_checkout(s, engine.path); is_checkout {
			target.kind = .Git
			target.checkout = checkout
			target.branch = checkout.branch
			target.editor_sync = git_checkout_editor_sync(s, engine, checkout, has_dev)
			target.pending = target.editor_sync.engine_behind || target.editor_sync.editor_behind
		} else {
			target.editor_sync = domain.Editor_Sync_Status {
				state        = has_dev ? .Unknown : .Missing,
				has_sbox_dev = has_dev,
				summary      = has_dev ? "copied install; cannot switch branches or sync automatically" : "sbox-dev is missing from this copied install",
			}
		}
	}
	return targets
}

// What Steam's manifest says about an app now.
read_steam_app :: proc(s: Services, manifest: string, allocator := context.allocator, engine_path := "") -> (app: domain.Steam_App, ok: bool) {
	data := s.files.read_file(manifest, context.temp_allocator) or_return
	root := keyvalues.parse(string(data), context.temp_allocator) or_return
	app = domain.steam_app_from_manifest(root) or_return
	if engine_path != "" {
		state, _ := keyvalues.find(root, "AppState")
		dir, _ := keyvalues.find(state, "installdir")
		name := dir.value != "" ? dir.value : domain.STEAM_INSTALL_DIR
		installed := join({filepath.dir(manifest), "common", name}, context.temp_allocator)
		if app.app_id != "" && app.app_id != domain.STEAM_APP_ID || installed != engine_path && !s.files.same(installed, engine_path) {
			return {}, false
		}
	}
	// The parse borrows the file's text; keep the fields that outlive it.
	app.app_id = strings.clone(app.app_id, allocator)
	app.build_id = strings.clone(app.build_id, allocator)
	app.target_build_id = strings.clone(app.target_build_id, allocator)
	app.branch = strings.clone(app.branch, allocator)
	return app, true
}

Update_State :: enum {
	Starting,
	// s&box (or its editor) runs from the install.
	Waiting_For_Close,
	// Closing or restarting Steam so manifest/config edits take effect.
	Restarting_Steam,
	// Switching Steam BetaKey or git branch.
	Switching_Branch,
	// Steam has the update pending and has not started on it.
	Waiting_For_Steam,
	Queued,
	Downloading,
	Staging,
	Paused,
	Pulling,
	Building,
	Done,
	Failed,
}

// An update's progress, shared with the thread that shows it: the state, and
// how far it is in thousandths (-1 when unknown). Cancel through base.
Update_Progress :: struct {
	using base: Progress,
	state:      Update_State,
	permille:   int,
}

update_state :: proc(p: ^Update_Progress) -> (state: Update_State, permille: int) {
	return sync.atomic_load(&p.state), sync.atomic_load(&p.permille)
}

@(private)
set_state :: proc(p: ^Update_Progress, state: Update_State, permille := -1) {
	sync.atomic_store(&p.state, state)
	sync.atomic_store(&p.permille, permille)
}

@(private)
say :: proc(log: Line_Handler, format: string, args: ..any) {
	if log.procedure != nil {
		log.procedure(log.data, fmt.tprintf(format, ..args))
	}
}

// How long toolgun leaves Steam to start a pending update on its own, then
// after asking it, before it opens Steam's Downloads page.
STEAM_START_WAIT :: 10 * time.Second
STEAM_ASK_WAIT :: 15 * time.Second

// Brings an install up to date, telling log what happens as it happens, until
// it is done, fails or is cancelled. Steam updates go on in Steam after a cancel.
update_install :: proc(s: Services, target: Update_Target, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	return update_install_options(s, target, false, log, progress)
}

// Brings an install up to date, with restart_steam allowed when Steam's
// manifest needs to be queued for a newer build or sbox-editor sync.
update_install_options :: proc(s: Services, target: Update_Target, restart_steam: bool, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	switch target.kind {
	case .Steam:
		return update_steam(s, target, restart_steam, log, progress)
	case .Git:
		return update_checkout(s, target, log, progress)
	case .Copy:
	}
	set_state(progress, .Failed)
	return false, fmt.aprintf("%s is neither a Steam install nor a git checkout; copy it again from one", target.engine.path)
}

// Waits while s&box runs from the install, saying which programs once. Returns
// false when cancelled.
@(private)
wait_for_close :: proc(s: Services, engine_path: string, log: Line_Handler, progress: ^Update_Progress) -> bool {
	told := false
	// An update can wait hours: each pass frees what it took.
	pass := pass_arena()
	defer virtual.arena_destroy(&pass)
	for {
		virtual.arena_free_all(&pass)
		context.temp_allocator = virtual.arena_allocator(&pass)
		blockers := domain.update_blockers(s.processes.executables(context.temp_allocator), engine_path, context.temp_allocator)
		if len(blockers) == 0 {
			if told {
				say(log, "s&box closed")
			}
			return true
		}
		if !told {
			set_state(progress, .Waiting_For_Close)
			// Each program once: a crash handler runs once per process.
			names := make([dynamic]string, context.temp_allocator)
			for blocker in blockers {
				name := filepath.base(blocker)
				if !slice.contains(names[:], name) {
					append(&names, name)
				}
			}
			say(log, "Waiting for s&box to close (%s): the update cannot replace files in use. It goes on when you close it.", strings.join(names[:], ", ", context.temp_allocator))
			told = true
		}
		if !pause(progress, 2 * time.Second) {
			return false
		}
	}
}

// Scratch memory for one pass of a loop that runs for long.
@(private)
pass_arena :: proc() -> (arena: virtual.Arena) {
	_ = virtual.arena_init_growing(&arena)
	return
}

// Sleeps, waking every 100 ms to see a cancel. Returns false when cancelled.
@(private)
pause :: proc(progress: ^Progress, duration: time.Duration) -> bool {
	for waited: time.Duration; waited < duration; waited += 100 * time.Millisecond {
		if progress_cancelled(progress) {
			return false
		}
		time.sleep(100 * time.Millisecond)
	}
	return !progress_cancelled(progress)
}

@(private = "file")
update_steam :: proc(s: Services, target: Update_Target, restart_steam: bool, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	set_state(progress, .Starting)
	app, read := read_steam_app(s, target.manifest, engine_path = target.engine.path)
	if !read {
		set_state(progress, .Failed)
		return false, fmt.aprintf("could not read %s", target.manifest)
	}

	engine_branches, editor_branches := read_steam_appinfo_branches(s, target.steam_root, context.temp_allocator)
	engine_known := ""
	if b, found := domain.find_branch(engine_branches, app.branch); found {
		engine_known = b.build_id
	}
	engine_manifest_pending := domain.steam_update_pending(app)
	engine_appinfo_behind := !engine_manifest_pending && domain.steam_app_behind(app, engine_known)

	has_editor := false
	editor_app: domain.Steam_App
	editor_manifest_pending := false
	editor_appinfo_behind := false
	editor_branch_mismatch := false
	editor_known := ""
	if target.editor_manifest != "" {
		if ed, ed_ok := read_steam_app(s, target.editor_manifest); ed_ok {
			has_editor = true
			editor_app = ed
			want_ed_branch := domain.steam_editor_branch_for(app.branch, editor_branches)
			editor_branch_mismatch = !strings.equal_fold(ed.branch, want_ed_branch)
			if b, found := domain.find_branch(editor_branches, want_ed_branch); found {
				editor_known = b.build_id
			}
			editor_manifest_pending = domain.steam_update_pending(ed)
			editor_appinfo_behind = !editor_manifest_pending && domain.steam_app_behind(ed, editor_known)
		}
	}

	// A mismatched editor can be on the same build. A pending download for
	// one app also doesn't cover a newer build known only for the other.
	if editor_branch_mismatch || engine_appinfo_behind || editor_appinfo_behind {
		return sync_editor(s, target, restart_steam, log, progress)
	}
	if !engine_manifest_pending && !editor_manifest_pending {
		set_state(progress, .Done, 1000)
		if has_editor {
			say(log, "s&box (build %s) and sbox-editor (build %s) are up to date", app.build_id, editor_app.build_id)
		} else {
			say(log, "s&box is up to date: build %s", app.build_id)
		}
		return true, ""
	}

	if engine_manifest_pending {
		wanted := app.target_build_id
		say(log, "Steam has build %s for s&box at %s, which has build %s", wanted, target.engine.path, app.build_id)
		if done, problem := follow_steam_app(s, target.steam_root, target.manifest, target.engine.path, domain.STEAM_APP_ID, "s&box", wanted, "steam://install/" + domain.STEAM_APP_ID, log, progress); !done {
			return false, problem
		}
	}

	if has_editor && editor_manifest_pending {
		wanted := editor_app.target_build_id
		say(log, "Steam has build %s for sbox-editor (2129370), which has build %s", wanted, editor_app.build_id)
		if done, problem := follow_steam_app(s, target.steam_root, target.editor_manifest, target.engine.path, domain.STEAM_EDITOR_APP_ID, "sbox-editor", wanted, "steam://install/" + domain.STEAM_EDITOR_APP_ID, log, progress); !done {
			return false, problem
		}
	}

	set_state(progress, .Done, 1000)
	return true, ""
}

// Waits for s&box/editor to close, optionally triggers ask_uri, and follows a
// Steam app's manifest and content_log.txt until Steam finishes or fails.
@(private)
follow_steam_app :: proc(
	s: Services,
	steam_root: string,
	manifest: string,
	engine_path: string,
	app_id: string,
	name: string,
	wanted: string,
	ask_uri: string,
	log: Line_Handler,
	progress: ^Update_Progress,
	ask_immediately := false,
) -> (ok: bool, error: string) {
	follower := steam_follower(s, steam_root, app_id, name, false)

	if !wait_for_close(s, engine_path, log, progress) {
		return false, fmt.aprintf("cancelled; Steam still updates %s by itself", name)
	}
	set_state(progress, .Waiting_For_Steam)
	say(log, "Waiting for Steam to start updating %s", name)

	asked, opened_downloads := false, false
	if ask_immediately && steam_root != "" && ask_uri != "" {
		command := domain.steam_uri_command(steam_root, ask_uri, ODIN_OS, context.temp_allocator)
		say(log, "Asking Steam: %s", strings.join(command, " ", context.temp_allocator))
		if problem := s.processes.start(command, "", nil); problem != "" {
			say(log, "Could not ask Steam: %s", problem)
		}
		asked = true
	}

	free_since := time.now()
	pass := pass_arena()
	defer virtual.arena_destroy(&pass)
	for {
		virtual.arena_free_all(&pass)
		context.temp_allocator = virtual.arena_allocator(&pass)
		if !pause(progress, time.Second) {
			return false, fmt.aprintf("cancelled; Steam still updates %s by itself", name)
		}
		follow_content_log(s, &follower, log)

		// s&box started again: Steam stops the update until it closes.
		if len(domain.update_blockers(s.processes.executables(context.temp_allocator), engine_path, context.temp_allocator)) > 0 {
			if !wait_for_close(s, engine_path, log, progress) {
				return false, fmt.aprintf("cancelled; Steam still updates %s by itself", name)
			}
			free_since = time.now()
		}

		current, has_app := read_steam_app(s, manifest, context.temp_allocator)
		if !has_app {
			// Steam rewrites the file; read it on the next pass.
			continue
		}
		phase, fraction := domain.steam_phase(current, wanted)
		if phase != .Waiting {
			if ended, done, problem := follow_phase(&follower, phase, fraction, current, log, progress); ended {
				return done, problem
			}
			continue
		}
		follower.last_phase = phase
		waited := time.since(free_since)
		switch {
		case !asked && waited >= STEAM_START_WAIT && steam_root != "" && ask_uri != "":
			command := domain.steam_uri_command(steam_root, ask_uri, ODIN_OS, context.temp_allocator)
			say(log, "Steam has not started; asking it: %s", strings.join(command, " ", context.temp_allocator))
			if problem := s.processes.start(command, "", nil); problem != "" {
				say(log, "Could not ask Steam: %s", problem)
			}
			asked = true
		case !opened_downloads && waited >= STEAM_START_WAIT + STEAM_ASK_WAIT:
			if steam_root == "" {
				say(log, "Steam has not started, and toolgun cannot tell which Steam owns this library: start the update in Steam; toolgun follows it from here")
			} else {
				command := domain.steam_uri_command(steam_root, "steam://open/downloads", ODIN_OS, context.temp_allocator)
				say(log, "Steam still has not started. Its Downloads page is open: press the update button for %s there; toolgun follows it from here", name)
				_ = s.processes.start(command, "", nil)
			}
			opened_downloads = true
		}
	}
}

// Follows what Steam does with an app: the lines its content log writes about
// it, and the phases of its manifest, each phase said once and a download at
// each tenth. An update and a setup's install share it.
@(private)
Steam_Follower :: struct {
	app_id:      string,
	name:        string,
	// An install rather than an update, for what is said.
	installing:  bool,
	content_log: string,
	log_offset:  i64,
	last_phase:  domain.Steam_Phase,
	last_tenth:  int,
}

// A follower whose content log is read from its end now on.
@(private)
steam_follower :: proc(s: Services, root: string, app_id: string, name: string, installing: bool) -> (f: Steam_Follower) {
	f = {app_id = app_id, name = name, installing = installing, log_offset = -1, last_phase = .Waiting, last_tenth = -1}
	if root != "" {
		f.content_log = join({root, "logs", "content_log.txt"})
		_, f.log_offset, _ = s.files.read_from(f.content_log, -1, 0, context.temp_allocator)
	}
	return
}

// Says what Steam logged about the app since the last look.
@(private)
follow_content_log :: proc(s: Services, f: ^Steam_Follower, log: Line_Handler) {
	if f.content_log == "" {
		return
	}
	data, size, has := s.files.read_from(f.content_log, f.log_offset, 1 << 20, context.temp_allocator)
	if !has {
		return
	}
	if size < f.log_offset {
		// Steam started a new log.
		f.log_offset = 0
		return
	}
	f.log_offset += i64(len(data))
	mark := strings.concatenate({"AppID ", f.app_id, " "}, context.temp_allocator)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if strings.contains(line, mark) {
			say(log, "Steam: %s", line)
		}
	}
}

// Shows one look at the app's phase, other than Waiting. ended is set when
// Steam is done with it or failed.
@(private)
follow_phase :: proc(f: ^Steam_Follower, phase: domain.Steam_Phase, fraction: f32, current: domain.Steam_App, log: Line_Handler, progress: ^Update_Progress) -> (ended: bool, ok: bool, error: string) {
	work := f.installing ? "download" : "update"
	permille := int(fraction * 1000)
	defer f.last_phase = phase
	switch phase {
	case .Done, .Up_To_Date:
		set_state(progress, .Done, 1000)
		say(log, f.installing ? "%s is installed: build %s" : "%s is up to date: build %s", f.name, current.build_id)
		return true, true, ""
	case .Failed:
		set_state(progress, .Failed)
		return true, false, fmt.aprintf("Steam could not %s %s: %s", f.installing ? "install" : "update", f.name, domain.steam_update_error(current.update_result))
	case .Paused:
		set_state(progress, .Paused)
		if f.last_phase != .Paused {
			say(log, "The %s is paused in Steam: resume it in Steam's Downloads", work)
		}
	case .Queued:
		set_state(progress, .Queued)
		if f.last_phase != .Queued {
			say(log, "Steam queued the %s; it starts after the downloads ahead of it", work)
		}
	case .Downloading:
		set_state(progress, .Downloading, permille)
		if tenth := permille / 100; tenth != f.last_tenth || f.last_phase != .Downloading {
			say(log, "Downloading: %s of %s", format_bytes(current.bytes_downloaded), format_bytes(current.bytes_to_download))
			f.last_tenth = tenth
		}
	case .Staging:
		set_state(progress, .Staging, permille)
		if tenth := permille / 100; tenth != f.last_tenth || f.last_phase != .Staging {
			say(log, "Installing: %s of %s", format_bytes(current.bytes_staged), format_bytes(current.bytes_to_stage))
			f.last_tenth = tenth
		}
	case .Waiting:
	}
	return
}

@(private = "file")
format_bytes :: proc(bytes: i64) -> string {
	switch {
	case bytes >= 1 << 30:
		return fmt.tprintf("%.1f GiB", f64(bytes) / f64(1 << 30))
	case bytes >= 1 << 20:
		return fmt.tprintf("%.0f MiB", f64(bytes) / f64(1 << 20))
	}
	return fmt.tprintf("%d KiB", bytes / 1024)
}

@(private = "file")
update_checkout :: proc(s: Services, target: Update_Target, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	root := target.checkout.path
	set_state(progress, .Starting)
	say(log, "Updating the checkout at %s (branch %s)", root, target.checkout.branch)
	if !wait_for_close(s, target.engine.path, log, progress) {
		return false, "cancelled"
	}

	pull := domain.GIT_PULL
	steps := [?]struct {
		state:   Update_State,
		command: []string,
		what:    string,
	}{
		{.Pulling, pull[:], "git pull"},
		{.Building, domain.checkout_setup_command(ODIN_OS, context.temp_allocator), "Setup"},
	}
	for step in steps {
		set_state(progress, step.state)
		say(log, "$ %s", strings.join(step.command, " ", context.temp_allocator))
		code, problem := s.processes.run(step.command, root, log, progress)
		switch {
		case progress_cancelled(progress):
			set_state(progress, .Failed)
			return false, fmt.aprintf("cancelled during %s", step.what)
		case problem != "":
			set_state(progress, .Failed)
			return false, fmt.aprintf("could not run %s: %s", step.command[0], problem)
		case code != 0:
			set_state(progress, .Failed)
			return false, fmt.aprintf("%s failed with exit code %d; the console shows why", step.what, code)
		}
	}
	set_state(progress, .Done, 1000)
	say(log, "The checkout is up to date and built")
	return true, ""
}
