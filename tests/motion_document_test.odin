package tests

import "core:math"
import "core:testing"

import "../src/domain/motion"
import "../src/jsondoc"

@(private = "file")
LEAN :: `{"format":"motionbricks.smart_primitive.authoring","schema_version":1,"name":"wall_lean","rig":"soma",
"sequences":[{"id":4,"name":"Lean","node_ids":[2],"pivot_node_id":null}],
"root":{"id":1,"name":"Root","local_transform":{"translation":[0,0,0],"rotation_xyzw":[0,0,0,1]},"euler_degrees":[0,0,0],"visible":true,"components":[],
"worldTransform":{"position":[100,0,40],"rotation_xyzw":[0,0,0,1],"yaw":0},
"children":[{"id":2,"name":"Lean","local_transform":{"translation":[-1.016,0,-1.016],"rotation_xyzw":[0,0,1,-4.371138828673793E-08]},"euler_degrees":null,"visible":true,
"worldTransform":{"position":[60,0,0],"rotation_xyzw":[0,0,1,0],"yaw":180},
"components":[{"type":"target_pose","id":3,"clip":"clips/lean.clip.json","sample_time_seconds":0.5,"num_poses_to_use":4,"hips_constrained":true,"transition_early_by_frames":8,"min_tokens":6,"max_tokens":8,"ik_pin_mask":9}],"children":[]}]}}`

@(test)
a_motion_document_reads :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	value, _, parsed := jsondoc.parse(LEAN)
	testing.expect(t, parsed)
	document, error := motion.document_read(value)
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(document.nodes), 2)
	node := motion.node_find(document, 2)
	testing.expect_value(t, node.parent, 1)
	// Placed in the scene, it has no angles of its own: the turn is the rotation's.
	testing.expect(t, math.abs(math.abs(node.yaw) - 180) < 0.01)
	place := node.world.? or_else {}
	testing.expect_value(t, place.position, [3]f32{60, 0, 0})
	pose := node.pose.? or_else {}
	testing.expect_value(t, pose.clip, "clips/lean.clip.json")
	testing.expect_value(t, pose.early, 8)
	testing.expect_value(t, pose.pins, bit_set[motion.Pin]{.Left_Hand, .Right_Foot})
	testing.expect_value(t, document.sequences[0].steps[0], 2)
	testing.expect_value(t, document.sequences[0].pivot, 0)
}

@(test)
a_motion_of_a_newer_version_is_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	value, _, _ := jsondoc.parse(`{"schema_version":3,"root":{"id":1}}`)
	_, error := motion.document_read(value)
	testing.expect(t, error != "")
}

@(test)
token_times_match_the_model :: proc(t: ^testing.T) {
	testing.expect(t, math.abs(motion.token_seconds(6) - 17.0 / 30) < 1e-4)
	testing.expect(t, math.abs(motion.token_seconds(16) - 1.9) < 1e-4)
	testing.expect(t, math.abs(motion.token_seconds(8, 8) - 17.0 / 30) < 1e-4)
	testing.expect_value(t, motion.token_seconds(6, 20), 0)
	for tokens in motion.MIN_TOKENS ..= motion.MAX_TOKENS {
		testing.expect_value(t, motion.seconds_tokens(motion.token_seconds(tokens)), tokens)
		testing.expect_value(t, motion.seconds_tokens(motion.token_seconds(tokens, 8), 8), max(tokens, motion.MIN_TOKENS))
	}
	testing.expect_value(t, motion.seconds_tokens(0), motion.MIN_TOKENS)
	testing.expect_value(t, motion.seconds_tokens(9), motion.MAX_TOKENS)
}
