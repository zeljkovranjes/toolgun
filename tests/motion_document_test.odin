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
	session, _, _ := jsondoc.parse(`{"objectBounds":{"min":[-0.635,-0.635,-1.016],"max":[0.635,0.635,1.016]},"floor":-1.016,"ghosts":[{"node":2,"parts":[
{"effector":"left_hand","position":[0.3,0,0.9]},{"effector":"right_hand","position":[-0.3,0,0.9]},{"effector":"left_foot","position":[0.1,0,0]},{"effector":"right_foot","position":[-0.1,0,0]},{"effector":"hips","position":[0,0,1]}]}]}`)
	motion.session_read(&document, session.(jsondoc.Object))
	node := motion.node_find(document, 2)
	node.world = motion.Place{{60, 0, 0}, -90}
	// The wall is at 100, the pose at 60 looks away from it: from below 60, looking at the wall.
	start, open := motion.open_start(document, document.sequences[0])
	testing.expect(t, open)
	testing.expect(t, start.position.x < 60 && math.abs(start.position.y) < 0.01)
	testing.expect(t, math.abs(start.yaw) < 0.01)
	// Facing the wall, a character comes from the open side by itself.
	node.world = motion.Place{{60, 0, 0}, 90}
	_, open = motion.open_start(document, document.sequences[0])
	testing.expect(t, !open)
	// The first pose of a new motion stands on the ground in front and looks at the object.
	place, yaw := motion.first_place(document)
	testing.expect(t, math.abs(place.x - 1.135) < 1e-4 && math.abs(place.y) < 1e-4 && math.abs(place.z + 1.016) < 1e-4)
	testing.expect(t, math.abs(math.remainder(yaw + motion.CLIP_FACING - 180, 360)) < 1e-3)
}

@(test)
motion_names_become_file_names :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, motion.document_path("Old Chair (2)"), "motionbricks/motions/old_chair_2.smart_primitive.json")
	testing.expect(t, !motion.shipped(motion.document_path("Old Chair")) && motion.shipped("motionbricks/primitives/sit.smart_primitive.json"))
	testing.expect_value(t, motion.document_path("  "), "motionbricks/motions/motion.smart_primitive.json")
	testing.expect_value(t, motion.clip_file(`C:\\Mocap\\Lean Wall.v2.fbx`), "lean_wall_v2.clip.json")
	testing.expect_value(t, motion.clip_name("clips/lean.clip.json"), "lean")
}

@(test)
problems_are_said_in_plain_words :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, motion.problem_text("Node 2 (Lean (left)) needs a SOMA .bvh or .clip.json clip. Use replace_clip."), "Lean (left) needs a clip.")
	testing.expect_value(t, motion.problem_text("Add a Target Pose step to sequence 'Stand'."), "Stand has no poses yet.")
	testing.expect_value(t, motion.problem_text("Something else."), "Something else.")
	testing.expect_value(t, motion.problem_text("Assets/motionbricks/motions/wall.smart_primitive.json is not covered by publishing rules. Save under Assets/motionbricks/motions/."), "s&box has not read the project's new settings yet. Restart it before you publish.")
	testing.expect_value(t, motion.problem_text("Node 3 (Pose 1): left_hand contact is behind the body; turn the pose toward the point."), "Pose 1: the spot for the left hand is behind the body. Turn the pose toward it.")
	testing.expect_value(t, motion.problem_text("Node 3 (Pose (2)): right_hand missed its pose override by 3.45 inches. Move it closer or adjust the hips."), "Pose (2): the right hand cannot get to where it was dragged.")
	testing.expect_value(t, motion.problem_text("Node 3 (Start): right_hand cannot lie flat in this pose; move the pose closer so the elbow can bend."), "Start: the right hand cannot lie flat in this pose; move the pose closer so the elbow can bend.")
	id, about := motion.problem_node("Node 31 (Start): right_hand cannot lie flat in this pose.")
	testing.expect(t, about && id == 31)
	_, about = motion.problem_node("Add a Target Pose step to sequence 'Stand'.")
	testing.expect(t, !about)
	// Of poses 1 and 2, the first was removed.
	left := motion.Document{nodes = {{id = 1, name = "Root"}, {id = 4, name = "Pose 2"}}}
	testing.expect_value(t, motion.free_name(left, "Pose"), "Pose 1")
	left.nodes[0].name = "Pose 1"
	testing.expect_value(t, motion.free_name(left, "Pose"), "Pose 3")
	elsewhere := "Assets/motions/wall.smart_primitive.json is not covered by publishing rules. Save under Assets/motionbricks/motions/."
	testing.expect_value(t, motion.problem_text(elsewhere), elsewhere)
}

@(test)
places_count_from_the_object_however_deep_a_node_is :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	value, _, ok := jsondoc.parse(`{"schema_version":2,"name":"n","sequences":[],"root":{"id":1,"name":"Root","local_transform":{"translation":[5,5,5],"rotation_xyzw":[0,0,0,1]},"euler_degrees":[0,0,30],"components":[],"children":[
{"id":2,"name":"A","local_transform":{"translation":[1,0,0],"rotation_xyzw":[0,0,0,1]},"euler_degrees":[0,0,90],"components":[],"children":[
{"id":3,"name":"B","local_transform":{"translation":[2,0,0.9],"rotation_xyzw":[0,0,0,1]},"euler_degrees":[0,0,180],"components":[{"type":"interaction_box","id":4,"width":1.2,"depth":1.2,"height":1.8}],"children":[]}]}]}}`)
	testing.expect(t, ok)
	document, error := motion.document_read(value)
	testing.expect_value(t, error, "")
	node := motion.node_find(document, 3)
	for want, axis in ([3]f32{1, 2, 0.9}) {
		testing.expect(t, math.abs(node.position[axis] - want) < 1e-5)
	}
	testing.expect(t, math.abs(node.yaw + 90) < 1e-3)
	testing.expect(t, motion.has_start_area(document))
}

@(test)
contacts_survive_reading_and_writing :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	contacts := []motion.Contact{
		{part = .Left_Hand, point = 7, hold = .Until_Next, weight = 1, fingers = .Flat},
		{part = .Right_Foot, point = 9, hold = .Until_Pose, until = 4, weight = 0.5},
	}
	value := motion.contacts_write(contacts)
	testing.expect_value(t, jsondoc.to_line(value), `[{"effector":"left_hand","point":7,"hold":"until_next","weight":1,"fingers":"flat"},{"effector":"right_foot","point":9,"hold":"until_pose","pose":4,"weight":0.5,"fingers":"open"}]`)
	component: jsondoc.Object
	jsondoc.set(&component, "type", string("target_pose"))
	jsondoc.set(&component, "contacts", value)
	moved, _, _ := jsondoc.parse(`[{"effector":"hips","position":[0,0,1]},{"effector":"right_hand","position":[0,0,1]}]`)
	jsondoc.set(&component, "overrides", moved)
	components: jsondoc.Array
	append(&components, component)
	root: jsondoc.Object
	jsondoc.set(&root, "id", jsondoc.Number("1"))
	jsondoc.set(&root, "components", components)
	object: jsondoc.Object
	jsondoc.set(&object, "schema_version", jsondoc.Number("2"))
	jsondoc.set(&object, "root", root)
	document, _ := motion.document_read(object)
	pose := document.nodes[0].pose.? or_else {}
	testing.expect_value(t, len(pose.contacts), 2)
	testing.expect_value(t, pose.moved, bit_set[motion.Part]{.Hips, .Right_Hand})
	for contact, i in pose.contacts {
		testing.expect_value(t, contact, contacts[i])
	}
}
