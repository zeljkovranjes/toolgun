package motion

// The motion on a time scale: each pose is a block, the way to it, that ends
// when the pose is reached.

Block :: struct {
	node:       int,
	start, end: f32,
}

// When a played motion reached a pose, in seconds from its start.
Reached :: struct {
	node:    int,
	seconds: f32,
}

// The blocks of a sequence, one per step. Before the motion was played a way
// takes as long as it may, and a recording's as long as the clip between its
// marks; a played one ends where its pose was reached.
timeline_blocks :: proc(document: Document, sequence: Sequence, reached: []Reached = nil, allocator := context.allocator) -> []Block {
	blocks := make([]Block, len(sequence.steps), allocator)
	at: f32
	for id, i in sequence.steps {
		end := at
		if i < len(reached) && reached[i].node == id && reached[i].seconds >= at {
			end = reached[i].seconds
		} else if sequence.recorded && i > 0 {
			end += max(0, mark_at(document, sequence, i) - mark_at(document, sequence, i - 1))
		} else if node := node_find(document, id); node != nil {
			if pose, has := node.pose.?; has {
				end += token_seconds(pose.max_tokens, pose.early)
			}
		}
		// The walk to a motion that was played comes before its first pose.
		if i == 0 && len(reached) > 0 && !sequence.recorded {
			if node := node_find(document, id); node != nil {
				if pose, has := node.pose.?; has {
					at = max(at, end - token_seconds(pose.max_tokens, pose.early))
				}
			}
		}
		blocks[i] = {id, at, end}
		at = end
	}
	return blocks
}

// The block at a moment: the pose the character is on its way to, or the last
// one after all are reached; -1 without any.
block_at :: proc(blocks: []Block, seconds: f32) -> int {
	for block, i in blocks {
		if seconds < block.end {
			return i
		}
	}
	return len(blocks) - 1
}

// The step a dragged block lands on when its middle is let go at a moment: past
// every other block whose middle comes before.
block_drop :: proc(blocks: []Block, from: int, middle: f32) -> int {
	to := 0
	for block, i in blocks {
		if i != from && (block.start + block.end) / 2 < middle {
			to += 1
		}
	}
	return to
}

// Seconds between the marks of the scale, at least so many apart.
tick_seconds :: proc(least: f32) -> f32 {
	steps := [?]f32{0.1, 0.2, 0.5, 1, 2, 5, 10, 30}
	for step in steps {
		if step >= least {
			return step
		}
	}
	return 60
}
