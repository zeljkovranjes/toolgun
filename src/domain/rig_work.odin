// The rigger's worker pool (RigWork): helper threads started once at low
// priority, woken for each rig_parallel_for. Validation alone runs hundreds
// of small parallel loops per rig, so starting threads each time cost more
// than the loops on small meshes.
package domain

import "base:runtime"
import "core:sync"
import "core:thread"

// RigWork.WorkerCount: the threads the library's passes use for a mesh of
// this many vertices, the caller's included. The port leaves two cores free
// instead of using a quarter of them.
rig_work_workers :: proc(vertex_count: int) -> int {
	if vertex_count < 1024 {
		return 1
	}
	return clamp(rig_cpu_count - 2, 1, 32)
}

// The machine's logical processors; the use case sets it once (domain does
// not ask the OS).
rig_cpu_count := 4

// The library's own solvers, bit for bit, instead of the port's faster ones
// whose results differ from them in rounding (Rig_Wizard.exact): set on the
// calling thread for a wizard step, handed on to rig_parallel_for's workers.
@(thread_local)
rig_exact_active: bool

// Makes exact the calling thread's choice until the returned one is
// restored (rig_exact_leave).
rig_exact_enter :: proc "contextless" (exact: bool) -> (previous: bool) {
	previous = rig_exact_active
	rig_exact_active = exact
	return
}

rig_exact_leave :: proc "contextless" (previous: bool) {
	rig_exact_active = previous
}

@(private = "file")
Work_Job :: struct {
	next:     int,
	count:    int,
	data:     rawptr,
	work:     proc(data: rawptr, worker, item: int),
	progress: ^Rig_Progress,
	exact:    bool,
	// Helpers that joined, and how many may.
	joined:   int,
	limit:    int,
	done:     sync.Wait_Group,
}

@(private = "file")
Work_Pool :: struct {
	// Held by the one loop the pool serves at a time.
	busy:       sync.Mutex,
	lock:       sync.Mutex,
	wake:       sync.Cond,
	job:        ^Work_Job,
	generation: u64,
	threads:    [dynamic]^thread.Thread,
}

@(private = "file")
work_pool: Work_Pool

// Set on the pool's helpers: a loop inside a loop runs on threads of its own.
@(private = "file", thread_local)
work_helper: bool

@(private = "file")
work_run :: proc(job: ^Work_Job, worker: int) {
	for {
		item := sync.atomic_add(&job.next, 1)
		if item >= job.count {
			break
		}
		job.work(job.data, worker, item)
	}
}

@(private = "file")
work_helper_loop :: proc() {
	work_helper = true
	seen: u64 = 0
	for {
		sync.mutex_lock(&work_pool.lock)
		for work_pool.generation == seen || work_pool.job == nil {
			if work_pool.generation != seen {
				seen = work_pool.generation
			}
			sync.cond_wait(&work_pool.wake, &work_pool.lock)
		}
		seen = work_pool.generation
		job := work_pool.job
		worker := -1
		if job.joined < job.limit {
			job.joined += 1
			worker = job.joined
			sync.wait_group_add(&job.done, 1)
		}
		sync.mutex_unlock(&work_pool.lock)
		if worker < 0 {
			continue
		}
		rig_progress_active = job.progress
		rig_exact_active = job.exact
		work_run(job, worker)
		rig_progress_active = nil
		// What the items left in this thread's temp allocator dies with
		// the loop, as it did with the loop's own threads; a block grown
		// past the default size goes too, or every helper would keep the
		// largest one it ever needed.
		free_all(context.temp_allocator)
		if runtime.global_default_temp_allocator_data.arena.total_capacity > uint(2 * runtime.DEFAULT_TEMP_ALLOCATOR_BACKING_SIZE) {
			runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)
		}
		sync.wait_group_done(&job.done)
	}
}

// Runs work over 0..<count on workers threads in all (the caller's one of
// them), the extra ones at low priority. work gets the worker's index
// (0..<workers) so it can keep scratch apart; each item runs once. The
// workers report into the caller's progress (rig_progress_active).
rig_parallel_for :: proc(count, workers: int, data: rawptr, work: proc(data: rawptr, worker, item: int)) {
	if count <= 0 {
		return
	}
	helpers := clamp(min(workers, count) - 1, 0, 63)
	if helpers == 0 {
		for i in 0 ..< count {
			work(data, 0, i)
		}
		return
	}
	job := Work_Job {
		count    = count,
		data     = data,
		work     = work,
		progress = rig_progress_active,
		exact    = rig_exact_active,
		limit    = helpers,
	}
	if work_helper || !sync.mutex_try_lock(&work_pool.busy) {
		spawn_for(&job, helpers)
		return
	}
	defer sync.mutex_unlock(&work_pool.busy)
	sync.mutex_lock(&work_pool.lock)
	if len(work_pool.threads) < helpers {
		// The helpers outlive every caller's allocator.
		context.allocator = runtime.heap_allocator()
		if work_pool.threads == nil {
			work_pool.threads = make([dynamic]^thread.Thread, 0, 64)
		}
		for len(work_pool.threads) < helpers {
			append(&work_pool.threads, thread.create_and_start(work_helper_loop, priority = .Low))
		}
	}
	work_pool.job = &job
	work_pool.generation += 1
	sync.cond_broadcast(&work_pool.wake)
	sync.mutex_unlock(&work_pool.lock)
	work_run(&job, 0)
	// No helper joins once the job is gone; those that did finish theirs.
	sync.mutex_lock(&work_pool.lock)
	work_pool.job = nil
	sync.mutex_unlock(&work_pool.lock)
	sync.wait_group_wait(&job.done)
}

// A loop while the pool serves another, or inside one: threads of its own.
@(private = "file")
spawn_for :: proc(job: ^Work_Job, helpers: int) {
	Start :: struct {
		job:    ^Work_Job,
		worker: int,
	}
	pool: [63]^thread.Thread
	starts: [63]Start
	for i in 0 ..< helpers {
		starts[i] = {job, i + 1}
		pool[i] = thread.create_and_start_with_poly_data(&starts[i], proc(s: ^Start) {
			rig_progress_active = s.job.progress
			rig_exact_active = s.job.exact
			work_run(s.job, s.worker)
		}, priority = .Low)
	}
	work_run(job, 0)
	for t in pool[:helpers] {
		thread.join(t)
		thread.destroy(t)
	}
}
