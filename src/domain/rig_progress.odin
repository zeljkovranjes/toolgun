// Progress and cancel of the rigger's long work: the stage it is in, how far
// through it (bones, poses, hands), and a flag the window sets to stop it.
// Rig_Wizard.progress points at one; the wizard's steps make it the calling
// thread's active progress, rig_parallel_for hands it to its workers, and
// the passes report into it and check rig_cancelled between units of work.
// A cancelled pass returns early with an error or an incomplete result,
// which the wizard discards: the step then fails with RIG_CANCELLED.
package domain

import "core:sync"

Rig_Stage :: enum u8 {
	Idle,
	Import,
	Body,
	Hands,
	Skinning,
	Heat,
	Validation,
	Repair,
	// A dense character simplified to its proxy (rig_proxy.odin).
	Proxy,
	// The proxy's weights carried to the dense mesh.
	Transfer,
}

// Shared between the working thread and the window: read it with
// rig_progress_read, stop it with rig_progress_cancel.
Rig_Progress :: struct {
	// stage << 56 | total << 28 | done, so a read sees one consistent state.
	packed:    u64,
	cancelled: bool,
}

// The error a cancelled step returns.
RIG_CANCELLED :: "Cancelled."

@(private = "file")
COUNT_MASK :: (u64(1) << 28) - 1

// The calling thread's progress (nil when nobody watches).
@(thread_local)
rig_progress_active: ^Rig_Progress

// The stage, and done of total units of it (total 0: no count).
rig_progress_read :: proc "contextless" (p: ^Rig_Progress) -> (stage: Rig_Stage, done, total: int) {
	if p == nil {
		return .Idle, 0, 0
	}
	packed := sync.atomic_load_explicit(&p.packed, .Relaxed)
	return Rig_Stage(packed >> 56), int(packed & COUNT_MASK), int((packed >> 28) & COUNT_MASK)
}

// Asks the work to stop; it does within about a tenth of a second.
rig_progress_cancel :: proc "contextless" (p: ^Rig_Progress) {
	if p != nil {
		sync.atomic_store_explicit(&p.cancelled, true, .Relaxed)
	}
}

// Whether the calling thread's work was cancelled.
rig_cancelled :: #force_inline proc "contextless" () -> bool {
	p := rig_progress_active
	return p != nil && sync.atomic_load_explicit(&p.cancelled, .Relaxed)
}

// Enters a stage of total units, none done yet.
rig_progress_stage :: proc "contextless" (stage: Rig_Stage, total := 0) {
	if p := rig_progress_active; p != nil {
		sync.atomic_store_explicit(&p.packed, u64(stage) << 56 | (u64(total) & COUNT_MASK) << 28, .Relaxed)
	}
}

// One more unit of the current stage done (from any worker).
rig_progress_advance :: #force_inline proc "contextless" () {
	if p := rig_progress_active; p != nil {
		sync.atomic_add_explicit(&p.packed, 1, .Relaxed)
	}
}

// Makes p the calling thread's progress until the returned one is restored
// (rig_progress_leave).
rig_progress_enter :: proc "contextless" (p: ^Rig_Progress) -> (previous: ^Rig_Progress) {
	previous = rig_progress_active
	if p != nil {
		rig_progress_active = p
	}
	return
}

rig_progress_leave :: proc "contextless" (previous: ^Rig_Progress) {
	rig_progress_active = previous
}
