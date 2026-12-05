package domain

import "core:sync"
import "core:thread"

// Work over items on extra threads and the caller's: each worker takes the
// next item in turn. work gets the worker's index (0 the caller's, up to
// workers), so it can keep its scratch apart from the others'.
Parallel :: struct {
	count:   int,
	next:    int,
	data:    rawptr,
	work:    proc(data: rawptr, worker, item: int),
}

// The workers besides the caller's that parallel_for starts for count items
// with up to threads of them, at least per items each.
parallel_workers :: proc(count, threads, per: int) -> int {
	return clamp(min(threads, count / max(per, 1) - 1), 0, 64)
}

// How many of threads can run at once when each holds up to per bytes and
// available bytes are free (0: unknown, threads stays). A quarter of what is
// free is left for the rest of the process; at least one runs.
memory_threads :: proc(threads: int, available, per: u64) -> int {
	if available == 0 || per == 0 {
		return max(threads, 1)
	}
	return clamp(int(available / 4 * 3 / per), 1, max(threads, 1))
}

// Runs work on items 0..<count with workers extra threads (see
// parallel_workers); returns when every item is done.
parallel_for :: proc(count, workers: int, data: rawptr, work: proc(data: rawptr, worker, item: int)) {
	if count <= 0 {
		return
	}
	p := Parallel {
		count = count,
		data  = data,
		work  = work,
	}
	run :: proc(p: ^Parallel, worker: int) {
		for {
			item := sync.atomic_add(&p.next, 1)
			if item >= p.count {
				break
			}
			p.work(p.data, worker, item)
		}
	}
	Start :: struct {
		p:      ^Parallel,
		worker: int,
	}
	pool: [64]^thread.Thread
	starts: [64]Start
	n := min(workers, len(pool))
	for i in 0 ..< n {
		starts[i] = {&p, i + 1}
		pool[i] = thread.create_and_start_with_poly_data(&starts[i], proc(s: ^Start) {
			run(s.p, s.worker)
		})
	}
	run(&p, 0)
	for t in pool[:n] {
		thread.join(t)
		thread.destroy(t)
	}
}
