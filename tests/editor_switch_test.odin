package tests

import "base:runtime"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../src/domain"
import "../src/usecases"

@(private = "file")
Desk :: struct {
	// The command lines of the editors that run, and what happened.
	running: [dynamic]string,
	closed:  int,
	started: string,
	memory:  runtime.Allocator,
	// Looks until what was started is seen.
	unseen:  int,
	// Looks until a window is there, and the user answers.
	starting, thinking: int,
	unable:  bool,
	// Looks for which a change waits in Movie Maker.
	pending: int,
	closed_early: bool,
	// A file its install does not have.
	missing: string,
}
@(private = "file")
desk: Desk
@(private = "file")
desk_lock: sync.Mutex

@(private = "file")
desk_services :: proc(running: ..string) -> usecases.Services {
	desk = {memory = context.temp_allocator}
	desk.running = make([dynamic]string, context.temp_allocator)
	append(&desk.running, ..running)
	return {
		files = {kind = proc(path: string) -> usecases.Entry_Kind {return desk.missing != "" && strings.has_suffix(path, desk.missing) || strings.contains(path, "hold") ? .Missing : .File}, read_file = proc(path: string, allocator: runtime.Allocator) -> ([]u8, bool) {return nil, false}, make_directory = proc(path: string) -> bool {return true}, write_file = proc(path: string, data: []u8) -> bool {return true}, rename = proc(old, new: string) -> bool {return true}, remove_all = proc(path: string) -> bool {return true}},
		env = {config_directory = proc(allocator: runtime.Allocator) -> string {return "/config"}, get = proc(name: string, allocator: runtime.Allocator) -> (string, bool) {return "", false}, executable_path = proc(allocator: runtime.Allocator) -> string {return "/toolgun"}},
		processes = {
			list = proc(allocator: runtime.Allocator) -> []usecases.Running_Program {
				if desk.closed > 0 && desk.thinking == 0 {
					clear(&desk.running)
				}
				desk.thinking = max(desk.thinking - 1, 0)
				if desk.started != "" {
					desk.unseen -= 1
					if desk.unseen < 0 && len(desk.running) == 0 {
						append(&desk.running, desk.started)
					}
				}
				out := make([]usecases.Running_Program, len(desk.running), allocator)
				for line, i in desk.running {
					out[i] = {100 + i, "/sbox/game/sbox-dev", line}
				}
				return out
			},
			close_windows = proc(pids: []int, title: string) -> (asked, able: bool) {
				if desk.unable {
					return false, false
				}
				if desk.starting > 0 {
					desk.starting -= 1
					return false, true
				}
				desk.closed += 1
				desk.started = ""
				return true, true
			},
			start = proc(command: []string, working_directory: string, env: []string) -> string {
				desk.started = strings.clone(slashed(strings.join(command, " ", context.temp_allocator)), desk.memory)
				return ""
			},
		},
	}
}

@(test)
the_editor_follows_the_project :: proc(t: ^testing.T) {
	sync.mutex_guard(&desk_lock)
	engine := domain.Engine{path = "/sbox/game", executable = "sbox"}
	go :: proc(s: usecases.Services, engine: domain.Engine) -> (string, bool) {
		progress: usecases.Switch_Progress
		_, error, ok := usecases.switch_editor(s, engine, "/work/my_game", "/work/film/film.sbproj", &progress, allocator = context.temp_allocator)
		return error, ok
	}
	// Asked once, though its window comes late and the user takes a while.
	s := desk_services(`/sbox/game/sbox-dev -project /work/my_game/my_game.sbproj`)
	desk.starting, desk.thinking = 1, 5
	error, ok := go(s, engine)
	testing.expect(t, ok && error == "")
	testing.expect_value(t, desk.closed, 1)
	testing.expect_value(t, desk.started, "/sbox/game/sbox-dev -project /work/film/film.sbproj")
	// No editor has it, or only one with a project whose folder starts or ends the same.
	for other in ([?]string{"", `/sbox/game/sbox-dev -project /work/my_game2/my_game2.sbproj`, `/sbox/game/sbox-dev -project /work/my_game 2/my_game.sbproj`, `/sbox/game/sbox-dev -project "/work/my_game 2/my_game.sbproj"`, `/sbox/game/sbox-dev -project "/work/my_game - Copy/my_game.sbproj"`, `/sbox/game/sbox-dev -project /mnt/backup/work/my_game/my_game.sbproj`, `/sbox/game/sbox-dev -project /work/my_game/demo/demo.sbproj`, `/my-projects/sbox-dev -project "/work/my_game/Libraries/lib/lib.sbproj"`}) {
		s = other == "" ? desk_services() : desk_services(other)
		_, ok = go(s, engine)
		testing.expect(t, ok)
		testing.expect_value(t, desk.closed, 0)
		testing.expect_value(t, desk.started, "")
	}
	// Where toolgun cannot close it, it says so and opens nothing.
	s = desk_services(`/sbox/game/sbox-dev -project "/work/my_game"`)
	desk.unable = true
	error, ok = go(s, engine)
	testing.expect(t, !ok && error != "")
	testing.expect_value(t, desk.started, "")
	// It is found by its folder alone, before another option, under Proton, and through a link.
	for line in ([?]string{`/sbox/game/sbox-dev -project /work/my_game -novid`, `/sbox/game/sbox-dev -novid -project "/work/my_game"`, `Z:\sbox\sbox-dev.exe -project Z:\work\my_game\my_game.sbproj`, `/sbox/game/sbox-dev -project /link/to it/my_game.sbproj`}) {
		if ODIN_OS == .Windows && strings.has_prefix(line, `Z:\`) {
			continue
		}
		s = desk_services(line)
		s.files.same = proc(a, b: string) -> bool {return a == "/link/to it" && b == "/work/my_game"}
		_, ok = go(s, engine)
		testing.expect(t, ok)
		testing.expect_value(t, desk.closed, 1)
	}
	progress: usecases.Switch_Progress
	SOON :: usecases.Editor_Patience{400 * time.Millisecond, 400 * time.Millisecond, 400 * time.Millisecond}
	// No window of it can be found, or it stays open: that ends with a word, not never.
	for never in 0 ..< 2 {
		s = desk_services(`/sbox/game/sbox-dev -project /work/my_game/my_game.sbproj`)
		desk.starting, desk.thinking = never == 0 ? 1000 : 0, 1000
		_, error, ok = usecases.switch_editor(s, engine, "/work/my_game", "/work/film/film.sbproj", &progress, patience = SOON, allocator = context.temp_allocator)
		testing.expect(t, !ok && error != "")
		testing.expect_value(t, desk.started, "")
	}
	// A change waits in Movie Maker: nothing closes before it is done, or it is to close anyway.
	for anyway in ([?]bool{false, true}) {
		s = desk_services(`/sbox/game/sbox-dev -project /work/my_game/my_game.sbproj`)
		desk.pending = 3
		s.files.read_file = proc(path: string, allocator: runtime.Allocator) -> ([]u8, bool) {
			if strings.has_suffix(path, "HoldList.cs") {
				return nil, true
			}
			if !strings.has_suffix(slashed(path), "/work/my_game/.toolgun/hold/characters.json") {
				return nil, false
			}
			desk.pending -= 1
			desk.closed_early ||= desk.pending >= 0 && desk.closed > 0
			return transmute([]u8)strings.clone(desk.pending >= 0 ? `{"Pending":true}` : `{"Pending":false}`, allocator), true
		}
		progress = {anyway = anyway}
		_, _, ok = usecases.switch_editor(s, engine, "/work/my_game", "/work/film/film.sbproj", &progress, allocator = context.temp_allocator)
		testing.expect(t, ok && !desk.closed_early && !progress.held && progress.count == 1)
		testing.expect_value(t, desk.pending, anyway ? 3 : -1)
		testing.expect_value(t, desk.closed, 1)
	}
	// It was taken out of the project: what it said last is of no matter.
	s = desk_services(`/sbox/game/sbox-dev -project /work/my_game/my_game.sbproj`)
	s.files.read_file = proc(path: string, allocator: runtime.Allocator) -> ([]u8, bool) {
		return transmute([]u8)strings.clone(`{"Pending":true}`, allocator), strings.has_suffix(path, "characters.json")
	}
	progress = {}
	_, _, ok = usecases.switch_editor(s, engine, "/work/my_game", "/work/film/film.sbproj", &progress, allocator = context.temp_allocator)
	testing.expect(t, ok && desk.closed == 1 && progress.started)
	// On from one that was started and is not seen yet: that one closes too.
	s = desk_services()
	desk.started, desk.unseen = "/sbox/game/sbox-dev -project /work/film/film.sbproj", 3
	progress = {starting = true}
	_, _, ok = usecases.switch_editor(s, engine, "/work/film", "/work/third/third.sbproj", &progress, again = true, allocator = context.temp_allocator)
	testing.expect(t, ok && desk.closed == 1)
	testing.expect_value(t, desk.started, "/sbox/game/sbox-dev -project /work/third/third.sbproj")
	progress = {}
	// Back to the project whose editor is closing: it opens again and is not asked twice.
	s = desk_services(`/sbox/game/sbox-dev -project /work/my_game/my_game.sbproj`)
	desk.closed, desk.thinking = 1, 3
	_, _, ok = usecases.switch_editor(s, engine, "/work/my_game", "/work/my_game/my_game.sbproj", &progress, again = true, allocator = context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, desk.closed, 1)
	testing.expect_value(t, desk.started, "/sbox/game/sbox-dev -project /work/my_game/my_game.sbproj")
	// On to a third one while the first is gone already.
	s = desk_services()
	_, _, ok = usecases.switch_editor(s, engine, "/work/my_game", "/work/film/film.sbproj", &progress, again = true, allocator = context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, desk.started, "/sbox/game/sbox-dev -project /work/film/film.sbproj")
	// The user keeps it open.
	s = desk_services(`/sbox/game/sbox-dev -project /work/my_game/my_game.sbproj`)
	desk.thinking = 1000
	progress = {base = {cancelled = true}}
	_, _, ok = usecases.switch_editor(s, engine, "/work/my_game", "/work/film/film.sbproj", &progress, allocator = context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, desk.started, "")
}

@(test)
an_incomplete_install_is_said_before_it_starts :: proc(t: ^testing.T) {
	if ODIN_OS == .Darwin {
		return
	}
	sync.mutex_guard(&desk_lock)
	s := desk_services()
	engine := domain.Engine{path = "/steamapps/common/sbox", executable = ODIN_OS == .Windows ? "sbox.exe" : "sbox"}
	desk.missing = ODIN_OS == .Windows ? "tier0.dll" : "libtier0.so"
	_, error, ok := usecases.open_in_editor(s, engine, "/work/film/film.sbproj", allocator = context.temp_allocator)
	testing.expect(t, !ok && strings.contains(error, desk.missing), error)
	testing.expect_value(t, desk.started, "")
	desk.missing = ""
	_, error, ok = usecases.open_in_editor(s, engine, "/work/film/film.sbproj", allocator = context.temp_allocator)
	testing.expect(t, ok, error)
	testing.expect(t, desk.started != "")
}
