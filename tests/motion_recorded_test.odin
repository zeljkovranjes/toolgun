package tests

import "core:math"
import "core:math/linalg"
import "core:testing"

import "../src/domain/motion"
import "../src/jsondoc"

// A clip of two seconds with marks at 0, 0.5 and 2.
@(private = "file")
recorded_document :: proc() -> (document: motion.Document, sequence: motion.Sequence) {
	value, _, _ := jsondoc.parse(`{"schema_version": 2, "name": "vault", "root": {"id": 1, "name": "Root", "components": [], "children": [
		{"id": 2, "name": "Start", "local_transform": {"translation": [1, 0, 0]}, "euler_degrees": [0, 0, 90], "children": [], "components": [{"type": "target_pose", "clip": "clips/vault.clip.json", "sample_time_seconds": 0, "max_tokens": 6, "contacts": []}]},
		{"id": 3, "name": "Mark 1", "local_transform": {"translation": [1, 0, 0]}, "euler_degrees": [0, 0, 90], "children": [], "components": [{"type": "target_pose", "clip": "clips/vault.clip.json", "sample_time_seconds": 0, "max_tokens": 6, "contacts": [{"effector": "left_hand", "point": 5, "hold": "at_pose", "weight": 1, "fingers": "point"}]}]},
		{"id": 4, "name": "End", "local_transform": {"translation": [1, 2, 0]}, "euler_degrees": [0, 0, 90], "children": [], "components": [{"type": "target_pose", "clip": "clips/vault.clip.json", "sample_time_seconds": 0, "max_tokens": 6, "contacts": []}]},
		{"id": 5, "name": "Knob", "local_transform": {"translation": [0, 0, 1]}, "euler_degrees": [0, 0, 0], "children": [], "components": [{"type": "contact_point", "grip_radius": 0.03}]},
		{"id": 6, "name": "Rail", "local_transform": {"translation": [0, 0, 1]}, "euler_degrees": [0, 0, 0], "children": [], "components": [{"type": "contact_point"}]}]},
		"sequences": [{"id": 9, "name": "Vault", "node_ids": [2, 3, 4], "pivot_node_id": null, "play_recording": true}]}`, context.temp_allocator)
	error: string
	document, error = motion.document_read(value)
	assert(error == "", error)
	session, _, _ := jsondoc.parse(`{"ghosts": [{"node": 2, "seconds": 0, "parts": []}, {"node": 3, "seconds": 0.5, "parts": []}, {"node": 4, "seconds": 2, "parts": []}]}`, context.temp_allocator)
	motion.session_read(&document, session.(jsondoc.Object))
	return document, document.sequences[0]
}

@(test)
motion_recording_marks_are_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	document, sequence := recorded_document()
	testing.expect(t, sequence.recorded)
	// The moment is the session's: the document names a frame.
	mark := motion.node_find(document, 3).pose.?
	testing.expect_value(t, mark.at, 0.5)
	// A setting this window has no other use for is not lost when it is saved.
	testing.expect_value(t, mark.contacts[0].fingers, motion.Fingers.Point)
	written := motion.contacts_write(mark.contacts).(jsondoc.Array)
	fingers, _ := jsondoc.get(written[0].(jsondoc.Object), "fingers")
	testing.expect_value(t, fingers.(string), "point")
	testing.expect_value(t, motion.node_find(document, 5).grip, 0.03)
	testing.expect_value(t, motion.node_find(document, 6).grip, motion.GRIP_RADIUS)
	_, found := motion.recording_of(document, 3)
	testing.expect(t, found)
	_, found = motion.recording_of(document, 5)
	testing.expect(t, !found)
}

@(test)
motion_recording_misses_only_what_touches :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	document, _ := recorded_document()
	miss :: proc(document: motion.Document, text: string) -> string {
		value, _, _ := jsondoc.parse(text)
		return motion.miss_text(value, document)
	}
	testing.expect_value(t, miss(document, `{"node": 3, "effector": "RightHand", "inches": 4}`), "")
	testing.expect_value(t, miss(document, `{"node": 3, "effector": "LeftHand", "inches": 4}`), "Mark 1: the left hand ended 10 cm away.")
	// Held on to the mark after: what it misses there matters as well.
	end := `{"node": 4, "effector": "LeftHand", "inches": 4}`
	testing.expect_value(t, miss(document, end), "")
	contact := &(&motion.node_find(document, 3).pose.?).contacts[0]
	contact.hold = .Until_Next
	testing.expect_value(t, miss(document, end), "End: the left hand ended 10 cm away.")
	contact.hold, contact.until = .Until_Pose, 4
	testing.expect_value(t, miss(document, end), "End: the left hand ended 10 cm away.")
	testing.expect_value(t, miss(document, `{"node": 2, "effector": "LeftHand", "inches": 4}`), "")
	testing.expect_value(t, miss(document, `{"node": 4, "effector": "RightHand", "inches": 4}`), "")
	contact.hold = .At_Pose
	document.sequences[0].recorded = false
	testing.expect_value(t, miss(document, `{"node": 3, "effector": "RightHand", "inches": 4}`), "Mark 1: the right hand ended 10 cm away.")
}

@(test)
motion_recording_marks_keep_their_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	document, sequence := recorded_document()
	lo, hi := motion.mark_range(document, sequence, 1, 2)
	testing.expect(t, lo > 0 && lo < 0.05 && hi > 1.9 && hi < 2)
	lo, hi = motion.mark_range(document, sequence, 2, 2.5)
	testing.expect(t, lo > 0.5 && hi == 2.5)

	blocks := motion.timeline_blocks(document, sequence)
	way := motion.token_seconds(6)
	testing.expect_value(t, blocks[0].end, way)
	testing.expect(t, abs(blocks[1].end - way - 0.5) < 1e-4 && abs(blocks[2].end - way - 2) < 1e-4)

	// At the playhead, between the marks around it.
	index, at, ok := motion.mark_new(document, sequence, blocks, way + 1.2)
	testing.expect(t, ok && index == 2 && abs(at - 1.2) < 1e-4)
	index, at, ok = motion.mark_new(document, sequence, blocks, way + 0.2)
	testing.expect(t, ok && index == 1 && abs(at - 0.2) < 1e-4)
	// Before the clip, after it and on a mark: in the middle of the longest stretch.
	for seconds in ([]f32{0, way + 0.5, 99}) {
		index, at, ok = motion.mark_new(document, sequence, blocks, seconds)
		testing.expectf(t, ok && index == 2 && abs(at - 1.25) < 1e-4, "at %v: %v %v %v", seconds, index, at, ok)
	}
}

@(test)
motion_recording_moves_as_a_whole :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	document, sequence := recorded_document()
	node := motion.node_find(document, 2)^
	from, from_yaw := node.position, node.yaw
	node.position, node.yaw = {3, 1, 0.5}, 180
	moved := motion.marks_moved(document, sequence, node, from, from_yaw)
	testing.expect_value(t, len(moved), 3)
	testing.expect(t, linalg.length(moved[1].position - [3]f32{3, 1, 0.5}) < 1e-4)
	// Two metres to the side of the first, and it was turned by a quarter.
	testing.expect(t, linalg.length(moved[2].position - [3]f32{1, 1, 0.5}) < 1e-4)
	testing.expect(t, abs(abs(moved[2].yaw) - 180) < 1e-3)
}

@(test)
motion_recording_starts_in_front_of_the_object :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	document, _ := recorded_document()
	document.bounds = [2][3]f32{{-0.5, -0.5, 0}, {0.5, 0.5, 1}}
	document.floor = 0
	node := motion.node_find(document, 2)
	_, _, known := motion.recording_place(document, node^)
	testing.expect(t, !known)
	// The clip begins away from its origin and looks along +Y.
	node.parts[.Hips] = [3]f32{4, -2, 0.9}
	node.facing = 90
	position, yaw, ok := motion.recording_place(document, node^)
	testing.expect(t, ok)
	turn := math.to_radians(yaw)
	hips := position.xy + {4 * math.cos(turn) + 2 * math.sin(turn), 4 * math.sin(turn) - 2 * math.cos(turn)}
	place, _ := motion.first_place(document)
	testing.expect(t, linalg.length(hips - place.xy) < 1e-4)
	// It looks at the object, along -X.
	testing.expect(t, abs(abs(math.remainder(yaw + node.facing, 360)) - 180) < 1e-3)
}
