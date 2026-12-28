package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

import "../domain"

// Opens a project in the install's s&box editor and puts it first among the
// recent projects. The command is returned so it can be shown; dry_run returns it
// without starting anything.
open_in_editor :: proc(s: Services, engine: domain.Engine, sbproj: string, dry_run := false, allocator := context.allocator) -> (command: []string, error: string, ok: bool) {
	context.allocator = allocator
	wine := toolgun_wine(s, context.temp_allocator)
	problem: string
	command, problem = domain.editor_command(engine, sbproj, ODIN_OS, wine)
	if problem != "" {
		return nil, strings.clone(problem), false
	}
	through_steam := command[0] == "steam"
	if through_steam {
		root := steam_root_for_engine(s, engine.path, context.temp_allocator)
		if root == "" {
			return nil, fmt.aprintf("no Steam client owns %s; start this Windows build through Proton yourself", engine.path), false
		}
		command = domain.steam_client_command(root, ODIN_OS, ..command[1:])
	} else if program := domain.editor_program(engine, context.temp_allocator); s.files.kind(program) != .File {
		return command, fmt.aprintf("%s has no %s", engine.path, program[len(engine.path) + 1:]), false
	}
	if missing := engine_missing(s, engine); missing != "" {
		return command, fmt.aprintf("s&box is not complete: %s is missing in %s. In Steam, open s&box's Properties, then Installed Files, and verify them. Wait first if Steam is still updating it.", missing, engine.path), false
	}
	if dry_run {
		return command, "", true
	}
	// On a Mac the editor runs under toolgun's Wine, beside its Windows Steam.
	under_wine := ODIN_OS == .Darwin && domain.in_wine_prefix(wine, engine.path)
	if under_wine {
		if reason := wine_steam_ready(s, wine); reason != "" {
			return command, reason, false
		}
	}
	// The hook goes into the editor toolgun starts itself; a Steam launch gets it
	// from Steam's launch options.
	// Only return the user-facing command. A desktop session can contain
	// credentials and must not be printed to the terminal or copied by the GUI.
	launch := command
	env: []string
	if through_steam {
		// A Steam that is not running yet starts from this command, and would
		// keep toolgun's environment for every game after: the terminal's
		// variables (CI, XDG_CONFIG_HOME, DOTNET_ROOT) rather than the desktop's.
		desktop := domain.DESKTOP_PROGRAMS
		if session, name := s.processes.environment(desktop[:], context.temp_allocator); name != "" {
			launch = domain.with_environment(session, command, context.temp_allocator)
		}
	} else {
		env = hook_env(s, under_wine, context.temp_allocator)
	}
	if reason := s.processes.start(launch, engine.path, env); reason != "" {
		return command, fmt.aprintf("could not start %s: %s", command[0], reason), false
	}
	remember_project(s, sbproj)
	return command, "", true
}

// A library that s&box cannot start without and that its install does not have,
// which happens when an update or a switch to another branch stops halfway; ""
// for none. s&box itself only says "Native dll not found".
@(private = "file")
engine_missing :: proc(s: Services, engine: domain.Engine) -> string {
	windows := [?]string{"bin/win64/engine2.dll", "bin/win64/tier0.dll", "bin/win64/SDL3.dll", "bin/win64/sentry.dll", "bin/win64/steam_api64.dll"}
	linux := [?]string{"bin/linuxsteamrt64/libengine2.so", "bin/linuxsteamrt64/libtier0.so"}
	needed := domain.is_windows_build(engine) ? windows[:] : ODIN_OS == .Linux ? linux[:] : nil
	for name in needed {
		if s.files.kind(join({engine.path, name}, context.temp_allocator)) != .File {
			return name
		}
	}
	return ""
}

// How the editor's window is called: SCENE - s&box editor.
@(private = "file")
EDITOR_TITLE :: "s&box editor"

// How long an editor may take from its start to its process, and from there to
// its window, and the user to answer what it asks.
Editor_Patience :: struct {
	start, window, answer: time.Duration,
}
EDITOR_PATIENCE :: Editor_Patience{30 * time.Second, time.Minute, 10 * time.Minute}

Switch_Progress :: struct {
	// Counts once the editor was asked to close.
	using base: Progress,
	// A change waits in Movie Maker, which s&box does not ask about: nothing
	// closes until it is applied or cancelled, or anyway is set.
	held:       bool,
	anyway:     bool,
	// The new one was started, which can take a while to be seen.
	started:    bool,
	// Set for one that an earlier switch started and that may not be seen yet.
	starting:   bool,
}

// The editor that has the project in folder open closes, which asks about
// unsaved work itself, and the project sbproj opens in its place. Without such
// an editor nothing happens. Waits for the user to answer, until progress is
// cancelled. again is for one that an earlier switch asked: it may be gone
// already, and when it had this very project it is only waited for.
switch_editor :: proc(s: Services, engine: domain.Engine, folder, sbproj: string, progress: ^Switch_Progress, again := false, patience := EDITOR_PATIENCE, allocator := context.allocator) -> (command: []string, error: string, ok: bool) {
	CLOSE_IT :: "Close s&box yourself, then click Open in s&box."
	back := again && folder == filepath.dir(sbproj)
	asked := back
	if asked {
		sync.atomic_store(&progress.count, 1)
	}
	// It may go on for as long as a change waits: each look has its own memory.
	look: virtual.Arena
	defer virtual.arena_destroy(&look)
	if progress.starting {
		editor_seen(s, folder, progress, patience.start, &look)
	}
	since := time.tick_now()
	for first := !again;; first = false {
		virtual.arena_free_all(&look)
		context.temp_allocator = virtual.arena_allocator(&look)
		pids := editors_with_project(s, folder)
		if len(pids) == 0 {
			if first {
				return nil, "", true
			}
			break
		}
		held := !asked && !sync.atomic_load(&progress.anyway) && hold_pending(s, folder)
		sync.atomic_store(&progress.held, held)
		if held {
			since = time.tick_now()
		} else if !asked {
			if progress_cancelled(progress) {
				return nil, "", true
			}
			// One that is still starting has no window yet.
			able := false
			if s.processes.close_windows != nil {
				asked, able = s.processes.close_windows(pids, EDITOR_TITLE)
			}
			if !able || !asked && time.tick_since(since) > patience.window {
				return nil, strings.clone(CLOSE_IT, allocator), false
			}
			if asked {
				since = time.tick_now()
				sync.atomic_store(&progress.count, 1)
			}
		} else if time.tick_since(since) > patience.answer {
			// The user kept it open, or a question that was open there took the request.
			return nil, back ? "" : strings.clone(CLOSE_IT, allocator), back
		}
		time.sleep(300 * time.Millisecond)
		if progress_cancelled(progress) {
			return nil, "", true
		}
	}
	if len(editors_with_project(s, filepath.dir(sbproj))) > 0 || progress_cancelled(progress) {
		return nil, "", true
	}
	// Said before: one that is picked meanwhile waits for this one.
	sync.atomic_store(&progress.held, false)
	sync.atomic_store(&progress.started, true)
	command, error, ok = open_in_editor(s, engine, sbproj, allocator = allocator)
	if ok {
		editor_seen(s, filepath.dir(sbproj), progress, patience.start, &look)
	}
	return
}

// Waits until an editor with the project runs, for as long as patience.
@(private = "file")
editor_seen :: proc(s: Services, folder: string, progress: ^Switch_Progress, patience: time.Duration, look: ^virtual.Arena) {
	for since := time.tick_now(); time.tick_since(since) < patience && !progress_cancelled(progress); {
		virtual.arena_free_all(look)
		context.temp_allocator = virtual.arena_allocator(look)
		if len(editors_with_project(s, folder)) > 0 {
			return
		}
		time.sleep(300 * time.Millisecond)
	}
}
