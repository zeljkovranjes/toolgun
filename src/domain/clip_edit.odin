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
