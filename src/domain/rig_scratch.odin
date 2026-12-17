// Candidates measured side by side (the port's, not the library's): each
// runs on a scratch heap of its own, so what its validation and repair
// allocate is freed with it, and only the one kept is copied out.
package domain

import "base:runtime"
import "core:mem/virtual"
import "core:thread"

// A scratch heap: everything allocated from it goes at once.
Rig_Scratch :: struct {
	arena: virtual.Arena,
	ok:    bool,
}

rig_scratch_open :: proc(s: ^Rig_Scratch) -> runtime.Allocator {
	s.ok = virtual.arena_init_growing(&s.arena) == nil
	return s.ok ? virtual.arena_allocator(&s.arena) : runtime.heap_allocator()
}

// The allocator of an open scratch heap.
rig_scratch_allocator :: proc(s: ^Rig_Scratch) -> runtime.Allocator {
	return s.ok ? virtual.arena_allocator(&s.arena) : runtime.heap_allocator()
}

rig_scratch_close :: proc(s: ^Rig_Scratch) {
	if s.ok {
		virtual.arena_destroy(&s.arena)
		s.ok = false
	}
}

// Candidates measured at once: three, or one on a mesh dense enough that
// their validation and repair would hold too much memory side by side.
rig_trials_at_once :: proc(character: ^Rig_Character) -> int {
	total := 0
	for m in character.meshes {
		total += len(m.vertices)
	}
	return total > RIG_TRIALS_ONE_AT_A_TIME ? 1 : 3
}

// Above this many vertices candidates are measured one at a time.
RIG_TRIALS_ONE_AT_A_TIME :: 250_000

// Runs task(data, i) for every i in 0..<count at once, each on a thread of
// its own (the caller's runs the first), with the caller's progress and
// exact switch. Loops inside the tasks share the worker pool.
rig_concurrently :: proc(count: int, data: rawptr, task: proc(data: rawptr, index: int)) {
	if count <= 0 {
		return
	}
	Start :: struct {
		data:     rawptr,
		task:     proc(data: rawptr, index: int),
		index:    int,
		progress: ^Rig_Progress,
		exact:    bool,
	}
	starts := make([]Start, count, context.temp_allocator)
	threads := make([]^thread.Thread, count, context.temp_allocator)
	for i in 1 ..< count {
		starts[i] = {data, task, i, rig_progress_active, rig_exact_active}
		threads[i] = thread.create_and_start_with_poly_data(&starts[i], proc(s: ^Start) {
			rig_progress_active = s.progress
			rig_exact_active = s.exact
			s.task(s.data, s.index)
			free_all(context.temp_allocator)
		})
	}
	task(data, 0)
	for t in threads[1:] {
		thread.join(t)
		thread.destroy(t)
	}
}

// A deep copy of weights, each mesh's rows in one block.
rig_weights_clone :: proc(w: Rig_Weights, allocator := context.allocator) -> Rig_Weights {
	out := make(Rig_Weights, len(w), allocator)
	for part, p in w {
		total := 0
		for row in part {
			total += len(row)
		}
		block := make([]Rig_Influence, total, allocator)
		out[p] = make([][]Rig_Influence, len(part), allocator)
		k := 0
		for row, v in part {
			out[p][v] = block[k:k + len(row)]
			copy(out[p][v], row)
			k += len(row)
		}
	}
	return out
}

// Frees weights rig_weights_clone made.
rig_weights_free :: proc(w: Rig_Weights, allocator := context.allocator) {
	for part in w {
		total := 0
		for row in part {
			total += len(row)
		}
		if total > 0 {
			delete(([^]Rig_Influence)(raw_data(part[0]))[:total], allocator)
		}
		delete(part, allocator)
	}
	delete(w, allocator)
}

// A deep copy of a report, its strings included.
rig_report_clone :: proc(r: Rig_Validation_Report, allocator := context.allocator) -> Rig_Validation_Report {
	clone_string :: proc(s: string, allocator: runtime.Allocator) -> string {
		if len(s) == 0 {
			return ""
		}
		b := make([]u8, len(s), allocator)
		copy(b, s)
		return string(b)
	}
	clone_tests :: proc(tests: [dynamic]Rig_Stress_Result, allocator: runtime.Allocator) -> [dynamic]Rig_Stress_Result {
		if tests == nil {
			return nil
		}
		out := make([dynamic]Rig_Stress_Result, len(tests), max(len(tests), 1), allocator)
		for t, i in tests {
			out[i] = t
			out[i].pose = clone_string(t.pose, allocator)
			out[i].role = clone_string(t.role, allocator)
		}
		return out
	}
	out := Rig_Validation_Report {
		repairs       = r.repairs,
		repair_passes = r.repair_passes,
		authored      = r.authored,
	}
	if r.issues != nil {
		out.issues = make([dynamic]Rig_Validation_Issue, len(r.issues), max(len(r.issues), 1), allocator)
		for issue, i in r.issues {
			out.issues[i] = {clone_string(issue.code, allocator), clone_string(issue.message, allocator), issue.error, clone_string(issue.role, allocator)}
		}
	}
	out.stress_tests = clone_tests(r.stress_tests, allocator)
	out.joint_stress_tests = clone_tests(r.joint_stress_tests, allocator)
	out.native_stress_tests = clone_tests(r.native_stress_tests, allocator)
	return out
}
