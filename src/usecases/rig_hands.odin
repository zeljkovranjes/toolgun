package usecases

import "base:runtime"
import "core:sync"
import "core:thread"

import "../domain"

// The hand prior as the rigger uses it (AutomaticHandRefiner): the model
// loads on a thread from the first warmup, downloading it on first use, while
// the character imports. Until it is ready, or when it cannot be, hands keep
// geometric detection and the report says why.
Rig_Hand_Prior :: struct {
	services:  Services,
	folder:    string,
	// Refinements wait for the model to load instead of falling back while
	// it warms (the CLI, which runs every step at once).
	wait:      bool,
	lock:      sync.Mutex,
	// One refinement at a time, as the library runs them.
	inference: sync.Mutex,
	loading:   sync.Wait_Group,
	started:   bool,
	loaded:    bool,
	model:     domain.Hand_Landmark_Model,
	error:     string,
	disposed:  bool,
	active:    int,
}

Rig_Hand_Prior_State :: enum u8 {
	// No warmup yet.
	Idle,
	// Downloading or opening the model.
	Warming,
	Ready,
	// error says why.
	Unavailable,
}

// The hand model's cache: inference/hand-v1 in toolgun's config folder.
rig_hand_model_folder :: proc(s: Services, allocator := context.allocator) -> string {
	return join({s.env.config_directory(context.temp_allocator), domain.HAND_MODEL_FOLDER}, allocator)
}

// A hand prior over s's inference port; rig_hand_prior_destroy ends it.
rig_hand_prior_create :: proc(s: Services, wait := false) -> ^Rig_Hand_Prior {
	// Freed by whichever thread lets it go last.
	context.allocator = runtime.heap_allocator()
	p := new(Rig_Hand_Prior)
	p.services = s
	p.wait = wait
	p.folder = rig_hand_model_folder(s)
	return p
}

// Starts loading the model unless it has started; returns at once.
rig_hand_prior_warmup :: proc(p: ^Rig_Hand_Prior) {
	sync.guard(&p.lock)
	if p.disposed || p.started {
		return
	}
	p.started = true
	sync.wait_group_add(&p.loading, 1)
	// The thread frees itself after its procedure returns, when whoever
	// waited for the model may have finished and freed its allocator (a
	// test's arena): it lives on the heap. On macOS the waiter wakes ahead
	// of this low-priority thread, so its arena was often gone first.
	context.allocator = runtime.heap_allocator()
	thread.create_and_start_with_data(p, proc(data: rawptr) {
		p := (^Rig_Hand_Prior)(data)
		model, error := p.services.inference.load_hand_model(p.folder)
		sync.lock(&p.lock)
		p.model = model
		p.error = error
		p.loaded = true
		// Closed while it loaded: nothing else will release it.
		orphan := p.disposed && p.active == 0
		// Done under the lock: once it is released, a destroy may free p.
		sync.wait_group_done(&p.loading)
		sync.unlock(&p.lock)
		if orphan {
			release_hand_prior(p)
		}
	}, priority = .Low, self_cleanup = true)
}

// Where the model is; error says why it is unavailable.
rig_hand_prior_state :: proc(p: ^Rig_Hand_Prior) -> (state: Rig_Hand_Prior_State, error: string) {
	sync.guard(&p.lock)
	switch {
	case !p.started:
		return .Idle, ""
	case !p.loaded:
		return .Warming, ""
	case p.error != "":
		return .Unavailable, p.error
	}
	return .Ready, ""
}

// Blocks until the model has loaded or failed to; warms it up first.
rig_hand_prior_wait :: proc(p: ^Rig_Hand_Prior) -> (state: Rig_Hand_Prior_State, error: string) {
	rig_hand_prior_warmup(p)
	sync.wait_group_wait(&p.loading)
	return rig_hand_prior_state(p)
}

// The hook hand detection takes.
rig_hand_prior_refiner :: proc(p: ^Rig_Hand_Prior) -> domain.Rig_Hand_Refiner {
	return {refine = refine_with_prior, data = p}
}

@(private = "file")
refine_with_prior :: proc(data: rawptr, character: ^domain.Rig_Character, anatomy: ^domain.Rig_Anatomy, side: domain.Rig_Side) -> domain.Rig_Hand_Refinement_Report {
	p := (^Rig_Hand_Prior)(data)
	if p.wait {
		rig_hand_prior_wait(p)
	} else {
		rig_hand_prior_warmup(p)
	}
	model: domain.Hand_Landmark_Model
	{
		sync.guard(&p.lock)
		switch {
		case p.disposed:
			return {status = "Geometry fallback: inference closed"}
		case !p.loaded:
			return {status = "Geometry fallback: hand model is warming"}
		case p.error != "":
			return {status = "Geometry fallback: hand model unavailable"}
		}
		model = p.model
		p.active += 1
	}
	report: domain.Rig_Hand_Refinement_Report
	{
		sync.guard(&p.inference)
		report = domain.rig_hand_prior_refine(character, anatomy, side, model)
	}
	sync.lock(&p.lock)
	p.active -= 1
	last := p.disposed && p.active == 0
	sync.unlock(&p.lock)
	if last {
		release_hand_prior(p)
	}
	return report
}

// Closes the prior: the model is released once no refinement uses it and it
// has finished loading.
rig_hand_prior_destroy :: proc(p: ^Rig_Hand_Prior) {
	if p == nil {
		return
	}
	sync.lock(&p.lock)
	if p.disposed {
		sync.unlock(&p.lock)
		return
	}
	p.disposed = true
	now := p.active == 0 && (p.loaded || !p.started)
	sync.unlock(&p.lock)
	if now {
		release_hand_prior(p)
	}
}

@(private = "file")
release_hand_prior :: proc(p: ^Rig_Hand_Prior) {
	if p.model.data != nil {
		p.services.inference.release_hand_model(p.model)
	}
	context.allocator = runtime.heap_allocator()
	delete(p.folder)
	free(p)
}
