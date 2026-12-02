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
	engine:     domain.Engine,
	kind:       domain.Update_Kind,
	// Steam: the app manifest toolgun follows, the client that owns its library,
	// and what the manifest said when the target was made.
	manifest:   string,
	steam_root: string,
	app:        domain.Steam_App,
	// Git: the checkout the install's game folder is in.
	checkout:   domain.Checkout,
	// Whether an update is known to be waiting: Steam's pending build. A
	// checkout's is known only from GitHub (Doctor's report).
	pending:    bool,
}

// How each install found can be updated, in the order given.
update_targets :: proc(s: Services, installs: []domain.Engine, allocator := context.allocator) -> []Update_Target {
	context.allocator = allocator
	targets := make([]Update_Target, len(installs))
	for engine, i in installs {
		target := &targets[i]
		target.engine = engine
		target.kind = .Copy
		manifest := domain.steam_manifest_path(engine.path)
		if app, ok := read_steam_app(s, manifest); ok {
			target.kind = .Steam
			target.manifest = manifest
			target.app = app
			target.pending = domain.steam_update_pending(app)
			library := filepath.dir(filepath.dir(filepath.dir(engine.path)))
			target.steam_root, _ = steam_root_of(s, library)
		} else if checkout, is_checkout := read_checkout(s, filepath.dir(engine.path)); is_checkout {
			target.kind = .Git
			target.checkout = checkout
		}
	}
	return targets
}

// What Steam's manifest says about an app now.
read_steam_app :: proc(s: Services, manifest: string, allocator := context.allocator) -> (app: domain.Steam_App, ok: bool) {
	data := s.files.read_file(manifest, context.temp_allocator) or_return
	root := keyvalues.parse(string(data), context.temp_allocator) or_return
	app = domain.steam_app_from_manifest(root) or_return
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

@(private = "file")
set_state :: proc(p: ^Update_Progress, state: Update_State, permille := -1) {
	sync.atomic_store(&p.state, state)
	sync.atomic_store(&p.permille, permille)
}

@(private = "file")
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
	switch target.kind {
	case .Steam:
		return update_steam(s, target, log, progress)
	case .Git:
		return update_checkout(s, target, log, progress)
	case .Copy:
	}
	set_state(progress, .Failed)
	return false, fmt.aprintf("%s is neither a Steam install nor a git checkout; copy it again from one", target.engine.path)
}

// Waits while s&box runs from the install, saying which programs once. Returns
// false when cancelled.
@(private = "file")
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
@(private = "file")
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
update_steam :: proc(s: Services, target: Update_Target, log: Line_Handler, progress: ^Update_Progress) -> (ok: bool, error: string) {
	set_state(progress, .Starting)
	app, read := read_steam_app(s, target.manifest)
	if !read {
		set_state(progress, .Failed)
		return false, fmt.aprintf("could not read %s", target.manifest)
	}
	if !domain.steam_update_pending(app) {
		set_state(progress, .Done, 1000)
		say(log, "s&box is up to date: build %s", app.build_id)
		return true, ""
	}
	wanted := app.target_build_id
	say(log, "Steam has build %s for s&box at %s, which has build %s", wanted, target.engine.path, app.build_id)

	// Steam's own log says what it does; follow it from here on.
	content_log := ""
	log_offset: i64 = -1
	if target.steam_root != "" {
		content_log, _ = filepath.join({target.steam_root, "logs", "content_log.txt"})
		_, log_offset, _ = s.files.read_from(content_log, -1, 0, context.temp_allocator)
	}

	if !wait_for_close(s, target.engine.path, log, progress) {
		return false, "cancelled; Steam still updates s&box by itself"
	}
	set_state(progress, .Waiting_For_Steam)
	say(log, "Waiting for Steam to start the update")

	free_since := time.now()
	asked, opened_downloads := false, false
	last_phase := domain.Steam_Phase.Waiting
	last_tenth := -1
	pass := pass_arena()
	defer virtual.arena_destroy(&pass)
	for {
		virtual.arena_free_all(&pass)
		context.temp_allocator = virtual.arena_allocator(&pass)
		if !pause(progress, time.Second) {
			return false, "cancelled; Steam still updates s&box by itself"
		}
		// What Steam logged about s&box since the last look.
		if content_log != "" {
			data, size, has := s.files.read_from(content_log, log_offset, 1 << 20, context.temp_allocator)
			if has {
				if size < log_offset {
					// Steam started a new log.
					log_offset = 0
				} else {
					log_offset += i64(len(data))
					text := string(data)
					for line in strings.split_lines_iterator(&text) {
						if strings.contains(line, "AppID " + domain.STEAM_APP_ID + " ") {
							say(log, "Steam: %s", line)
						}
					}
				}
			}
		}

		// s&box started again: Steam stops the update until it closes.
		if len(domain.update_blockers(s.processes.executables(context.temp_allocator), target.engine.path, context.temp_allocator)) > 0 {
			if !wait_for_close(s, target.engine.path, log, progress) {
				return false, "cancelled; Steam still updates s&box by itself"
			}
			free_since = time.now()
		}

		current, has_app := read_steam_app(s, target.manifest, context.temp_allocator)
		if !has_app {
			// Steam rewrites the file; read it on the next pass.
			continue
		}
		phase, fraction := domain.steam_phase(current, wanted)
		permille := int(fraction * 1000)
		switch phase {
		case .Done, .Up_To_Date:
			set_state(progress, .Done, 1000)
			say(log, "s&box is up to date: build %s", current.build_id)
			return true, ""
		case .Failed:
			set_state(progress, .Failed)
			return false, fmt.aprintf("Steam could not update s&box: %s", domain.steam_update_error(current.update_result))
		case .Paused:
			set_state(progress, .Paused)
			if last_phase != .Paused {
				say(log, "The update is paused in Steam: resume it in Steam's Downloads")
			}
		case .Queued:
			set_state(progress, .Queued)
			if last_phase != .Queued {
				say(log, "Steam queued the update; it starts after the downloads ahead of it")
			}
		case .Downloading:
			set_state(progress, .Downloading, permille)
			if tenth := permille / 100; tenth != last_tenth || last_phase != .Downloading {
				say(log, "Downloading: %s of %s", format_bytes(current.bytes_downloaded), format_bytes(current.bytes_to_download))
				last_tenth = tenth
			}
		case .Staging:
			set_state(progress, .Staging, permille)
			if tenth := permille / 100; tenth != last_tenth || last_phase != .Staging {
				say(log, "Installing: %s of %s", format_bytes(current.bytes_staged), format_bytes(current.bytes_to_stage))
				last_tenth = tenth
			}
		case .Waiting:
			waited := time.since(free_since)
			switch {
			case !asked && waited >= STEAM_START_WAIT && target.steam_root != "":
				command := domain.steam_uri_command(target.steam_root, "steam://install/" + domain.STEAM_APP_ID, ODIN_OS, context.temp_allocator)
				say(log, "Steam has not started; asking it: %s", strings.join(command, " ", context.temp_allocator))
				if problem := s.processes.start(command, "", nil); problem != "" {
					say(log, "Could not ask Steam: %s", problem)
				}
				asked = true
			case !opened_downloads && waited >= STEAM_START_WAIT + STEAM_ASK_WAIT:
				if target.steam_root == "" {
					say(log, "Steam has not started, and toolgun cannot tell which Steam owns this library: start the update in Steam; toolgun follows it from here")
				} else {
					command := domain.steam_uri_command(target.steam_root, "steam://open/downloads", ODIN_OS, context.temp_allocator)
					say(log, "Steam still has not started. Its Downloads page is open: press the update button for s&box there; toolgun follows it from here")
					_ = s.processes.start(command, "", nil)
				}
				opened_downloads = true
			}
		}
		last_phase = phase
	}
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
