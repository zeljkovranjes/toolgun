package motion

import "core:fmt"
import "core:math"
import "core:strings"

// A motion that is a clip as it was recorded: its steps are marks, moments of
// that one clip in rising order, and the clip plays between them. The marks
// stand in one place, the clip's own origin; only the way to the first is made
// by MotionBricks.

// The least time between two marks: a frame of the slowest clips.
@(private)
MARK_GAP :: f32(1.0 / 30)

// The recording a node is a mark of.
recording_of :: proc(document: Document, node: int) -> (sequence: Sequence, found: bool) {
	for q in document.sequences {
		if !q.recorded {
			continue
		}
		for id in q.steps {
			if id == node {
				return q, true
			}
		}
	}
	return
}

@(private)
mark_at :: proc(document: Document, sequence: Sequence, index: int) -> f32 {
	if node := node_find(document, sequence.steps[index]); node != nil {
		if pose, has := node.pose.?; has {
			return pose.at
		}
	}
	return 0
}

// The moments of the clip a mark can be moved to, between its neighbours.
mark_range :: proc(document: Document, sequence: Sequence, index: int, length: f32) -> (lo, hi: f32) {
	hi = length
	if index > 0 {
		lo = mark_at(document, sequence, index - 1) + MARK_GAP
	}
	if index + 1 < len(sequence.steps) {
		hi = mark_at(document, sequence, index + 1) - MARK_GAP
	}
	return lo, max(lo, hi)
}

// Where a new mark goes for a moment of the time scale: its place in the order
// and its moment of the clip. A moment on another mark or outside the clip has
// it in the middle of the longest stretch instead.
mark_new :: proc(document: Document, sequence: Sequence, blocks: []Block, seconds: f32) -> (index: int, at: f32, ok: bool) {
	if len(blocks) != len(sequence.steps) {
		return
	}
	longest := 2 * MARK_GAP
	for i in 1 ..< len(blocks) {
		a, b := mark_at(document, sequence, i - 1), mark_at(document, sequence, i)
		if into := seconds - blocks[i].start; seconds < blocks[i].end && into >= MARK_GAP && a + into <= b - MARK_GAP {
			return i, a + into, true
		}
		if b - a >= longest {
			longest = b - a
			index, at, ok = i, (a + b) / 2, true
		}
	}
	return
}

Moved :: struct {
	node:     int,
	position: [3]f32,
	yaw:      f32,
}

// A recording moves as a whole: where all its marks go when one of them went
// from a place to where it is now.
marks_moved :: proc(document: Document, sequence: Sequence, node: Node, from: [3]f32, from_yaw: f32, allocator := context.allocator) -> []Moved {
	list := make([]Moved, len(sequence.steps), allocator)
	turn := node.yaw - from_yaw
	c, s := math.cos(math.to_radians(turn)), math.sin(math.to_radians(turn))
	for id, i in sequence.steps {
		list[i] = {node.id, node.position, node.yaw}
		if other := node_find(document, id); id != node.id && other != nil {
			d := other.position - from
			list[i] = {id, node.position + {d.x * c - d.y * s, d.x * s + d.y * c, d.z}, math.remainder(other.yaw + turn, 360)}
		}
	}
	return list
}

// Where a recording goes for its first figure to stand in front of the object,
// looking at it: a clip may begin anywhere and look any way. ok is false while
// it is not known where the figure's hips are.
recording_place :: proc(document: Document, first: Node) -> (position: [3]f32, yaw: f32, ok: bool) {
	hips := first.parts[.Hips].? or_return
	place, _ := first_place(document)
	yaw = math.remainder(180 - first.facing, 360)
	c, s := math.cos(math.to_radians(yaw)), math.sin(math.to_radians(yaw))
	return place - {hips.x * c - hips.y * s, hips.x * s + hips.y * c, 0}, yaw, true
}

// A name, with a number if the motion has it already.
own_name :: proc(document: Document, name: string, allocator := context.allocator) -> string {
	for node in document.nodes {
		if node.name == name {
			for i := 2;; i += 1 {
				numbered := fmt.tprintf("%s %d", name, i)
				taken := false
				for other in document.nodes {
					taken ||= other.name == numbered
				}
				if !taken {
					return strings.clone(numbered, allocator)
				}
			}
		}
	}
	return strings.clone(name, allocator)
}
