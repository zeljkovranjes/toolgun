package weapon

import "base:runtime"
import "core:sync"
import si "core:sys/info"
import "core:thread"

// Runs body(i, data) for i in 0 ..< n on up to the machine's cores; each
// worker frees its temp allocator between items, so body's results must not
// live there.
parallel_for :: proc(n: int, body: proc(i: int, data: rawptr), data: rawptr) {
	if n <= 0 {
		return
	}
	_, cores, _ := si.cpu_core_count()
	workers := min(n, max(1, cores), 16)
	if workers <= 1 {
		for i in 0 ..< n {
			body(i, data)
		}
		return
	}
	Shared :: struct {
		next: int,
		n:    int,
		body: proc(i: int, data: rawptr),
		data: rawptr,
	}
	shared := Shared{0, n, body, data}
	worker :: proc(t: ^thread.Thread) {
		s := (^Shared)(t.data)
		for {
			i := sync.atomic_add(&s.next, 1)
			if i >= s.n {
				break
			}
			s.body(i, s.data)
			free_all(context.temp_allocator)
		}
	}
	threads := make([]^thread.Thread, workers - 1, context.temp_allocator)
	for &t in threads {
		t = thread.create(worker)
		t.data = &shared
		t.init_context = runtime.default_context()
		thread.start(t)
	}
	// The calling thread works too, without freeing its own temp memory.
	for {
		i := sync.atomic_add(&shared.next, 1)
		if i >= n {
			break
		}
		body(i, data)
	}
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}
}
