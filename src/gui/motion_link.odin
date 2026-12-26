package main

import "base:runtime"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"

import "../adapters"
import "../jsondoc"
import "../usecases"

// The MotionBricks editor's line to the s&box editor: a thread that asks one
// thing after another over a lasting connection, so the window never waits for
// the editor. An ask and its answer live in an arena of their own.

Motion_Ask_Kind :: enum {
	Connect,
	Motions,
	Selection,
	Open,
	Get,
	Changes,
	Edit,
	History,
	Select,
	Save,
	Apply,
	Play,
	// Arms one click on the object in the scene that places a contact point.
	Place,
	// A motion file made into a clip, without the editor.
	Import,
	// The clips in a motion file, to choose one of several.
	Look,
	// The MotionBricks characters in the scene.
	Characters,
	Clips,
	// Whether the motion model is installed.
	Status,
	// Opens MotionBricks' page that installs it, in the editor.
	Install,
	// Lets go of a motion that is no longer shown.
	Close,
}

Motion_Ask :: struct {
	// An opened motion is for the object to use as it is.
	use:       bool,
	kind:      Motion_Ask_Kind,
	tool:      string,
	arguments: jsondoc.Object,
	// Connect: the install and the project. Others: what the ask is about.
	engine:    string,
	about:     string,
	// Import: the clip to write, then the one written.
	to:        string,
	clip:      string,
	names:     []string,
	result:    jsondoc.Value,
	error:     string,
	lost:      bool,
	arena:     virtual.Arena,
}

// Owned by its thread, which frees it once stop is set: closing the window does
// not wait for an answer still on its way.
Motion_Worker :: struct {
	asked:   sync.Sema,
	lock:    sync.Mutex,
	asks:    [dynamic]^Motion_Ask,
	answers: [dynamic]^Motion_Ask,
	stop:    bool,
}

motion_worker_start :: proc() -> ^Motion_Worker {
	context.allocator = runtime.heap_allocator()
	w := new(Motion_Worker)
	w.asks = make([dynamic]^Motion_Ask)
	w.answers = make([dynamic]^Motion_Ask)
	thread.create_and_start_with_poly_data(w, motion_worker_run, self_cleanup = true)
	return w
}

motion_worker_stop :: proc(w: ^Motion_Worker) {
	sync.atomic_store(&w.stop, true)
	sync.sema_post(&w.asked)
}

motion_ask_new :: proc(kind: Motion_Ask_Kind, tool: string) -> ^Motion_Ask {
	ask := new(Motion_Ask, runtime.heap_allocator())
	_ = virtual.arena_init_growing(&ask.arena)
	ask.kind, ask.tool = kind, tool
	ask.arguments = make(jsondoc.Object, motion_ask_allocator(ask))
	return ask
}

motion_ask_allocator :: proc(ask: ^Motion_Ask) -> runtime.Allocator {
	return virtual.arena_allocator(&ask.arena)
}

// Adds an argument; value is copied.
motion_ask_set :: proc(ask: ^Motion_Ask, key: string, value: jsondoc.Value) {
	context.allocator = motion_ask_allocator(ask)
	jsondoc.set(&ask.arguments, strings.clone(key), jsondoc.clone(value))
}

motion_ask_free :: proc(ask: ^Motion_Ask) {
	virtual.arena_destroy(&ask.arena)
	free(ask, runtime.heap_allocator())
}

motion_ask_send :: proc(w: ^Motion_Worker, ask: ^Motion_Ask) {
	sync.mutex_lock(&w.lock)
	append(&w.asks, ask)
	sync.mutex_unlock(&w.lock)
	sync.sema_post(&w.asked)
}

// The next answer, or nil. The caller frees it.
motion_answer :: proc(w: ^Motion_Worker) -> ^Motion_Ask {
	sync.mutex_lock(&w.lock)
	defer sync.mutex_unlock(&w.lock)
	return len(w.answers) > 0 ? pop_front(&w.answers) : nil
}

@(private = "file")
motion_worker_run :: proc(w: ^Motion_Worker) {
	context.allocator = runtime.heap_allocator()
	services := adapters.os_services()
	link: usecases.Editor_Link
	for {
		sync.sema_wait(&w.asked)
		if sync.atomic_load(&w.stop) {
			break
		}
		sync.mutex_lock(&w.lock)
		ask := len(w.asks) > 0 ? pop_front(&w.asks) : nil
		sync.mutex_unlock(&w.lock)
		if ask == nil {
			continue
		}
		allocator := motion_ask_allocator(ask)
		if ask.kind == .Connect {
			usecases.editor_link_close(&link)
			problem: string
			link, problem = usecases.editor_link_open(services, ask.engine, ask.about)
			ask.error = strings.clone(problem, allocator)
		} else if ask.kind == .Import {
			made, error := usecases.motion_clip_import(services, {path = ask.about, clip = ask.clip, to = ask.to, engine = ask.engine, overwrite = true}, allocator)
			ask.error, ask.to = error, made.path
		} else if ask.kind == .Look {
			ask.names, ask.error = usecases.motion_clip_names(services, ask.about, ask.engine, allocator)
		} else {
			result, error, lost := usecases.editor_call(&link, ask.tool, ask.arguments, allocator)
			ask.result, ask.error, ask.lost = result, strings.clone(error, allocator), lost
		}
		sync.mutex_lock(&w.lock)
		append(&w.answers, ask)
		sync.mutex_unlock(&w.lock)
		free_all(context.temp_allocator)
		wake()
	}
	// The motion shown last still gets closed in the editor.
	for ask in w.asks {
		if ask.kind == .Close {
			_, _, _ = usecases.editor_call(&link, ask.tool, ask.arguments, motion_ask_allocator(ask))
		}
	}
	usecases.editor_link_close(&link)
	for ask in w.asks {
		motion_ask_free(ask)
	}
	for ask in w.answers {
		motion_ask_free(ask)
	}
	delete(w.asks)
	delete(w.answers)
	free(w)
	free_all(context.temp_allocator)
}
