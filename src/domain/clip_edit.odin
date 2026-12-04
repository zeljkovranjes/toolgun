package domain

import "core:fmt"
import "core:slice"
import "core:strings"

// Cutting a clip into parts: several cuts given in the clip's own frame
// numbers, and splitting one long take into named clips at markers.

// Cut ranges numbered on the clip as it is (not as each earlier cut leaves
// it), in the order trim_clip takes them: overlapping and touching ones
// merged, the last first, so no cut moves the frames of another.
ordered_cuts :: proc(cuts: []Frame_Range, allocator := context.allocator) -> []Frame_Range {
	sorted := slice.clone(cuts, context.temp_allocator)
	slice.sort_by(sorted, proc(a, b: Frame_Range) -> bool {return a.first < b.first})
	merged := make([dynamic]Frame_Range, 0, len(sorted), allocator)
	for r in sorted {
		if n := len(merged); n > 0 && r.first <= merged[n - 1].last + 1 {
			merged[n - 1].last = max(merged[n - 1].last, r.last)
			continue
		}
		append(&merged, Frame_Range{first = r.first, last = r.last, cut = true})
	}
	slice.reverse(merged[:])
	return merged[:]
}

// A part of a split clip: frames first to last of the clip (after its own
// trims and cuts) under its own name.
Split_Piece :: struct {
	first, last: int,
	name:        string,
}

// The pieces between markers: a marker at each frame a new piece starts
// (the first piece starts at 0, the last ends at the last frame), named in
// order; names runs short of pieces with the base name numbered.
pieces_at_markers :: proc(frames: int, markers: []int, names: []string, base: string, allocator := context.allocator) -> []Split_Piece {
	cuts := slice.clone(markers, context.temp_allocator)
	slice.sort(cuts)
	starts := make([dynamic]int, 0, len(cuts) + 1, context.temp_allocator)
	append(&starts, 0)
	for m in cuts {
		if m > starts[len(starts) - 1] && m < frames {
			append(&starts, m)
		}
	}
	pieces := make([]Split_Piece, len(starts), allocator)
	for start, i in starts {
		last := i + 1 < len(starts) ? starts[i + 1] - 1 : frames - 1
		name := i < len(names) ? names[i] : ""
		if name == "" {
			name = i == 0 ? strings.clone(base, allocator) : fmt.aprintf("%s_%d", base, i + 1, allocator = allocator)
		}
		pieces[i] = {first = start, last = last, name = name}
	}
	return pieces
}

// Which frames of a clip of frames frames are left after trims and cuts made
// one after another (each numbered on the clip as the ones before it leave
// it), as trim_clip makes them; one that trim_clip refuses changes nothing.
kept_frames :: proc(frames: int, edits: []Frame_Range, allocator := context.allocator) -> []bool {
	at := make([dynamic]int, frames, context.temp_allocator)
	for &f, i in at {
		f = i
	}
	for e in edits {
		n := len(at)
		first, last := max(e.first, 0), min(e.last, n - 1)
		if first > last || (e.cut ? n - (last - first + 1) : last - first + 1) <= 0 {
			continue
		}
		if e.cut {
			remove_range(&at, first, last + 1)
		} else {
			copy(at[:], at[first:last + 1])
			resize(&at, last - first + 1)
		}
	}
	kept := make([]bool, frames, allocator)
	for f in at {
		kept[f] = true
	}
	return kept
}

// The trims and cuts that leave the frames kept marks, as --trim and --cut
// give them: the first to the last kept frame (left out when that is the
// whole clip), then each run of frames cut between them, numbered on the
// clip so trimmed, the last first, so no cut moves another (ordered_cuts'
// order). None when every frame is kept or none is.
edits_for_kept :: proc(kept: []bool, allocator := context.allocator) -> []Frame_Range {
	first, last := -1, -1
	for k, f in kept {
		if k {
			if first < 0 {
				first = f
			}
			last = f
		}
	}
	if first < 0 {
		return nil
	}
	out := make([dynamic]Frame_Range, 0, 4, allocator)
	if first > 0 || last < len(kept) - 1 {
		append(&out, Frame_Range{first = first, last = last})
	}
	cuts := len(out)
	for f := first; f <= last; {
		if kept[f] {
			f += 1
			continue
		}
		start := f
		for f <= last && !kept[f] {
			f += 1
		}
		append(&out, Frame_Range{first = start - first, last = f - 1 - first, cut = true})
	}
	slice.reverse(out[cuts:])
	return out[:]
}

// The frame of the clip as read that is frame index of the clip its kept
// frames leave; -1 past the last.
kept_frame :: proc(kept: []bool, index: int) -> int {
	n := 0
	for k, f in kept {
		if k {
			if n == index {
				return f
			}
			n += 1
		}
	}
	return -1
}

// Split markers placed on the frames of a clip as read (in order), on the
// clip its kept frames leave: each at the first kept frame from it on, or -1
// when that is the first frame, none, or where the marker before it went.
markers_on_kept :: proc(kept: []bool, markers: []int, allocator := context.allocator) -> []int {
	out := make([]int, len(markers), allocator)
	total := 0
	for k in kept {
		total += k ? 1 : 0
	}
	before, f, last := 0, 0, 0
	for m, i in markers {
		for f < min(m, len(kept)) {
			before += kept[f] ? 1 : 0
			f += 1
		}
		out[i] = -1
		if before > last && before < total {
			out[i], last = before, before
		}
	}
	return out
}
