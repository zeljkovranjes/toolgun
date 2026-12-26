package main

import "base:runtime"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../adapters"
import "../domain"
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
	// Downloads it into the project.
	Install,
	// The figures of the poses, on the chosen character.
	Figures,
	// The object and what stands around it.
	Scene,
	// The character's mesh, read without the editor.
	Rig,
	// The next frames of the motion being made.
	Frames,
	// Puts a new block or prop in the scene, or gives an object one.
	Make,
	// Changes the size or the model of an object's block or prop.
	Shape,
	// Compiles a character's model the editor has not compiled yet.
	Compile,
	// The other objects of the scene with the same motion.
	Users,
	// Lets go of a motion that is no longer shown.
	Close,
	// The set of hit reactions: opening and reading it, a change, saving, a
	// blow to try, stopping it and its frames, and giving it to a character.
	Hits,
	Hits_Edit,
	Hits_Save,
	Hits_Play,
	Hits_Play_Stop,
	Hits_Frames,
	Hits_Use,
	Hits_Who,
	// What the selected object is: something to pick up, or one with a motion.
	Thing,
	// Something to pick up: reading and setting it, its shape in the scene,
	// trying it, the frames of that and stopping it.
	Item,
	Item_Set,
	Item_Scene,
	Item_Play,
	Item_Frames,
	Item_Stop,
}

// The view a character's mesh is read for.
Motion_Rig_Of :: enum {
	Objects,
	Hits,
	Items,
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
	rig:       usecases.Retarget_Source,
	// Rig: for the page of hit reactions.
	rig_of:    Motion_Rig_Of,
	// Users: every object was looked at.
	whole:     bool,
	// Look, Import: the motion or set the clip is for, and what of it.
	session:   string,
	target:    int,
	// The window goes on using what the ask holds, and frees it later.
	keep:      bool,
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

// The motion an object of the scene has, "" without one.
@(private = "file")
motion_used_by :: proc(link: ^usecases.Editor_Link, id: string) -> (document, error: string, lost: bool) {
	about := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&about, "id", id)
	jsondoc.set(&about, "includeComponentProperties", true)
	result: jsondoc.Value
	result, error, lost = usecases.editor_call(link, "get_game_object", about, context.temp_allocator)
	whole, _ := result.(jsondoc.Object)
	properties, _ := motion_component(whole, "MotionBricksSmartObject")
	document = domain.string_member(properties, "Document")
	return
}

// The properties of a component, of what the editor says about an object.
motion_component :: proc(object: jsondoc.Object, type: string) -> (properties: jsondoc.Object, has: bool) {
	components, _ := jsondoc.get(object, "Components")
	parts, _ := components.(jsondoc.Array)
	for part in parts {
		component, _ := part.(jsondoc.Object)
		if domain.string_member(component, "Type") == type {
			return domain.object_member(component, "Properties"), true
		}
	}
	return
}

// The names of the scene's other objects that use the motion ask.about has, of
// very many only the first. whole says that none was left out.
@(private = "file")
motion_users :: proc(link: ^usecases.Editor_Link, ask: ^Motion_Ask, allocator: runtime.Allocator) -> (names: []string, whole: bool, error: string, lost: bool) {
	// The most the editor lists at once, and enough names to say so.
	MOST :: 500
	ENOUGH :: 8
	// Everything else asked for waits meanwhile.
	LONGEST :: 1500 * time.Millisecond
	began := time.tick_now()
	list := make([dynamic]string, allocator)
	whole = true
	document: string
	if document, error, lost = motion_used_by(link, ask.about); error != "" || document == "" {
		return nil, error == "", strings.clone(error, allocator), lost
	}
	search := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&search, "component", string("MotionBricksSmartObject"))
	jsondoc.set(&search, "limit", motion_number(MOST))
	result: jsondoc.Value
	result, error, lost = usecases.editor_call(link, "find_game_objects", search, context.temp_allocator)
	if error != "" {
		return nil, false, strings.clone(error, allocator), lost
	}
	object, _ := result.(jsondoc.Object)
	found, _ := jsondoc.get(object, "Results")
	results, _ := found.(jsondoc.Array)
	whole = len(results) < MOST
	for item in results {
		if len(list) >= ENOUGH {
			break
		}
		if time.tick_since(began) > LONGEST {
			whole = false
			break
		}
		one, _ := item.(jsondoc.Object)
		id := domain.string_member(one, "Id")
		if id == "" || id == ask.about {
			continue
		}
		other: string
		other, error, lost = motion_used_by(link, id)
		if lost {
			return nil, false, strings.clone(error, allocator), true
		}
		whole &&= error == ""
		if strings.equal_fold(other, document) {
			append(&list, strings.clone(domain.string_member(one, "Name"), allocator))
		}
	}
	return list[:], whole, "", false
}

// Makes what ask.arguments say: an object of a name at a place (or, with
// parent, only its shape), under it a model of a scale. The object itself keeps
// scale 1, as MotionBricks needs it. A new object is selected.
@(private = "file")
motion_make :: proc(link: ^usecases.Editor_Link, ask: ^Motion_Ask, allocator: runtime.Allocator) -> (error: string, lost: bool) {
	text :: proc(ask: ^Motion_Ask, key: string) -> string {
		return domain.string_member(ask.arguments, key)
	}
	call :: proc(link: ^usecases.Editor_Link, tool: string, arguments: ..jsondoc.Member) -> (id, error: string, lost: bool) {
		object := make(jsondoc.Object, context.temp_allocator)
		for member in arguments {
			jsondoc.set(&object, member.key, member.value)
		}
		result: jsondoc.Value
		result, error, lost = usecases.editor_call(link, tool, object, context.temp_allocator)
		made, _ := result.(jsondoc.Object)
		return domain.string_member(made, "Id"), error, lost
	}
	parent := text(ask, "parent")
	fresh := parent == ""
	if fresh {
		parent, error, lost = call(link, "create_game_object", {"name", text(ask, "name")}, {"position", text(ask, "position")})
		if error != "" {
			return strings.clone(error, allocator), lost
		}
	}
	child: string
	child, error, lost = call(link, "create_game_object", {"name", string("Shape")}, {"parent", parent}, {"position", text(ask, "shape_position")}, {"angles", text(ask, "angles")}, {"scale", text(ask, "scale")}, {"components", string("ModelRenderer,ModelCollider")})
	properties := make(jsondoc.Object, context.temp_allocator)
	jsondoc.set(&properties, "Model", text(ask, "model"))
	for type in ([2]string{"ModelRenderer", "ModelCollider"}) {
		if error == "" {
			_, error, lost = call(link, "set_component", {"id", child}, {"type", type}, {"properties", properties})
		}
	}
	if error == "" && fresh {
		ids := make(jsondoc.Array, context.temp_allocator)
		append(&ids, parent)
		_, error, lost = call(link, "set_selection", {"ids", ids})
	}
	return strings.clone(error, allocator), lost
}

// A model by its path in the game, from the project or the install.
@(private = "file")
motion_rig_read :: proc(services: usecases.Services, ask: ^Motion_Ask, allocator: runtime.Allocator) -> (rig: usecases.Retarget_Source, error: string) {
	folders := [?][2]string{{ask.to, "Assets"}, {ask.engine, "addons/citizen/Assets"}, {ask.engine, "addons/base/Assets"}, {ask.engine, "core"}}
	for folder in folders {
		// The poses are those of the compiled model's bones.
		path := strings.concatenate({folder[0], "/", folder[1], "/", ask.about}, allocator)
		reading, found, problem := usecases.compiled_model_reading(services, path, allocator)
		if found && problem == "" {
			return reading, ""
		}
		if services.files.kind(path) == .File {
			return usecases.retarget_open(services, path, allocator, ask.engine, images = false)
		}
	}
	return {}, "The character's model file was not found."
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
			made, error := usecases.motion_clip_import(services, {path = ask.about, clip = ask.clip, to = ask.to, engine = ask.engine}, allocator)
			ask.error, ask.to = error, made.path
		} else if ask.kind == .Make {
			ask.error, ask.lost = motion_make(&link, ask, allocator)
		} else if ask.kind == .Users {
			ask.names, ask.whole, ask.error, ask.lost = motion_users(&link, ask, allocator)
		} else if ask.kind == .Rig {
			ask.rig, ask.error = motion_rig_read(services, ask, allocator)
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
