package domain

import "core:strings"

// What was changed by hand in a tool and not written yet, so that it asks
// before another model takes its place. The changes are a text of them.
Hand_Edits :: struct {
	opened:  u64,
	writing: u64,
	written: u64,
	// The changes when the model was read or written last, those a write under
	// way took with it, and those seen last.
	clean:   string,
	taken:   string,
	last:    string,
}

// Where a tool is: numbers of what it opened, of the write under way and of
// the last one that went well; 0 for none.
Hand_Edits_At :: struct {
	opened:  u64,
	writing: u64,
	written: u64,
	// What is open was read again by the tool itself, which keeps what was
	// changed by hand.
	again:   bool,
}

// Call each frame, before the tool takes what finished.
hand_edits_watch :: proc(e: ^Hand_Edits, at: Hand_Edits_At, now: string, allocator := context.allocator) {
	if at.opened != e.opened {
		kept := at.again && e.opened != 0 && e.last != e.clean
		e.opened = at.opened
		if !kept {
			keep(&e.clean, now, allocator)
			e.writing = 0
		}
	}
	if at.writing != 0 && at.writing != e.writing {
		e.writing = at.writing
		keep(&e.taken, now, allocator)
	}
	// Changes made while it was written are not in the file. A result that
	// goes away again says nothing.
	if at.written != 0 && at.written != e.written {
		e.written = at.written
		keep(&e.clean, at.written == e.writing ? e.taken : now, allocator)
	}
	keep(&e.last, now, allocator)
}

@(private = "file")
keep :: proc(to: ^string, text: string, allocator := context.allocator) {
	if to^ != text {
		delete(to^, allocator)
		to^ = strings.clone(text, allocator)
	}
}

// What is changed by now is in a file of its own.
hand_edits_saved :: proc(e: ^Hand_Edits, now: string, allocator := context.allocator) {
	keep(&e.clean, now, allocator)
}

hand_edits_changed :: proc(e: Hand_Edits, now: string) -> bool {
	return e.opened != 0 && now != e.clean
}
