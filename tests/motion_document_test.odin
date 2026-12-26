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

@(test)
a_pose_with_its_back_to_a_wall_is_walked_to_from_the_open_side :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	value, _, _ := jsondoc.parse(LEAN)
	document, _ := motion.document_read(value)
	start, open := motion.open_start(document, document.sequences[0])
	testing.expect(t, open)
	// The wall is at 100, the pose at 60 looks away from it: from below 60, looking at the wall.
	testing.expect(t, start.position.x < 60 && math.abs(start.position.y) < 0.01)
	testing.expect(t, math.abs(start.yaw) < 0.01)
	// Facing the wall, a character comes from the open side by itself.
	node := motion.node_find(document, 2)
	node.world = motion.Place{{60, 0, 0}, 0}
	_, open = motion.open_start(document, document.sequences[0])
	testing.expect(t, !open)
}

@(test)
motion_names_become_file_names :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, motion.document_path("Old Chair (2)"), "motions/old_chair_2.smart_primitive.json")
	testing.expect_value(t, motion.document_path("  "), "motions/motion.smart_primitive.json")
	testing.expect_value(t, motion.clip_file(`C:\\Mocap\\Lean Wall.v2.fbx`), "lean_wall_v2.clip.json")
	testing.expect_value(t, motion.clip_name("clips/lean.clip.json"), "lean")
}

@(test)
problems_are_said_in_plain_words :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, motion.problem_text("Node 2 (Lean (left)) needs a SOMA .bvh or .clip.json clip. Use replace_clip."), "Lean (left) needs a clip.")
	testing.expect_value(t, motion.problem_text("Add a Target Pose step to sequence 'Stand'."), "Stand has no poses yet.")
	testing.expect_value(t, motion.problem_text("Something else."), "Something else.")
}
