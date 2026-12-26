package tests

import "core:math/linalg"
import "core:testing"

import "../src/domain/motion"

INCH :: f32(39.3700787)

// A wall from lo to hi in metres, standing somewhere in the scene, its faces
// wound either way.
@(private = "file")
wall :: proc(lo, hi: [3]f32, flipped := false) -> (surface: motion.Surface) {
	corners := make([][3]f32, 8, context.temp_allocator)
	for &c, i in corners {
		c = [3]f32{i & 1 != 0 ? hi.x : lo.x, i & 2 != 0 ? hi.y : lo.y, i & 4 != 0 ? hi.z : lo.z} * INCH
	}
	quads := [6][4]u32{{0, 2, 3, 1}, {4, 5, 7, 6}, {0, 1, 5, 4}, {2, 6, 7, 3}, {0, 4, 6, 2}, {1, 3, 7, 5}}
	triangles := make([dynamic][3]u32, context.temp_allocator)
	for q in quads {
		pair := [2][3]u32{{q[0], q[1], q[2]}, {q[0], q[2], q[3]}}
		for t in pair {
			append(&triangles, flipped ? [3]u32{t.x, t.z, t.y} : t)
		}
	}
	turn := linalg.quaternion_angle_axis_f32(1.1, {0, 0, 1})
	meshes := make([]motion.Scene_Mesh, 2, context.temp_allocator)
	meshes[0] = {own = true, positions = corners, triangles = triangles[:], place = {translation = {100, -40, 8}, rotation = turn, scale = {1, 1, 1}}}
	// What stands around it is not its surface.
	meshes[1] = meshes[0]
	meshes[1].own = false
	meshes[1].place.translation += {5, 0, 0}
	return motion.surface_of({meshes = meshes}, linalg.matrix4_from_trs_f32({100, -40, 8}, turn, {1, 1, 1}), INCH, context.temp_allocator)
}

// A flat hand on the wall's front at +X and a hand around a rail in it.
@(private = "file")
leaning :: proc(front: f32) -> motion.Document {
	nodes := make([]motion.Node, 4, context.temp_allocator)
	contacts := make([]motion.Contact, 2, context.temp_allocator)
	contacts[0] = {part = .Left_Hand, point = 2, fingers = .Flat}
	contacts[1] = {part = .Right_Hand, point = 3, fingers = .Grip}
	nodes[0] = {id = 1, pose = motion.Pose{contacts = contacts}}
	nodes[1] = {id = 2, contact = true, normal = {1, 0, 0}, position = {front, 0.2, 1.3}}
	nodes[2] = {id = 3, contact = true, normal = {1, 0, 0}, position = {front - 0.05, -0.2, 1}}
	nodes[3] = {id = 4, contact = true, position = {front, 0, 1}}
	return {nodes = nodes}
}

@(test)
motion_spots_go_onto_another_wall :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	document := leaning(0.1)
	testing.expect_value(t, len(motion.spots_fit(document, wall({-0.1, -1, 0}, {0.1, 1, 2.5}))), 0)
	for flipped in ([2]bool{false, true}) {
		// A thicker wall; the rail's grip and the spot without a side stay.
		moves := motion.spots_fit(document, wall({-0.3, -1, 0}, {0.3, 1, 2.5}, flipped))
		testing.expect_value(t, len(moves), 1)
		testing.expect_value(t, moves[0].node, 2)
		testing.expectf(t, linalg.length(moves[0].position - [3]f32{0.3, 0.2, 1.3}) < 1e-3, "%v", moves[0].position)
		// A thin one further back: its back is nearer than its front.
		moves = motion.spots_fit(leaning(-0.05), wall({-0.02, -1, 0}, {0.06, 1, 2.5}, flipped))
		testing.expect(t, len(moves) == 1 && abs(moves[0].position.x - 0.06) < 1e-3)
	}
	// A low wall: up at its edge, not beside it in the air.
	low := motion.spots_fit(document, wall({-0.1, -1, 0}, {0.1, 1, 1.1}))
	testing.expect(t, len(low) == 1 && linalg.length(low[0].position - [3]f32{0.1, 0.2, 1.1}) < 1e-3)
	// Somewhere else altogether.
	testing.expect_value(t, len(motion.spots_fit(document, wall({5, -1, 0}, {5.2, 1, 2.5}))), 0)
	testing.expect_value(t, len(motion.spots_fit(document, {})), 0)
}

// A picture on a wall is one sheet, and it may be wound either way.
@(test)
motion_spots_find_a_sheet :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	corners := [][3]f32{{0.3, -1, 0}, {0.3, 1, 0}, {0.3, 1, 2}, {0.3, -1, 2}}
	for &c in corners {
		c *= INCH
	}
	for triangles in ([][][3]u32{{{0, 1, 2}, {0, 2, 3}}, {{0, 2, 1}, {0, 3, 2}}}) {
		meshes := []motion.Scene_Mesh{{own = true, positions = corners, triangles = triangles, place = {rotation = 1, scale = {1, 1, 1}}}}
		moves := motion.spots_fit(leaning(0.1), motion.surface_of({meshes = meshes}, 1, INCH))
		testing.expect(t, len(moves) == 1 && abs(moves[0].position.x - 0.3) < 1e-3)
	}
}

@(test)
motion_figures_keep_their_distance :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	document := leaning(0.1)
	document.nodes[0].position = {0.6, 0, 0}
	nodes := make([]motion.Node, 6)
	copy(nodes, document.nodes)
	// The same motion goes on without touching anything, and another of the
	// object never does.
	nodes[4] = {id = 5, position = {1.2, 0, 0}, pose = motion.Pose{}}
	nodes[5] = {id = 6, position = {2, 0, 0}, pose = motion.Pose{}}
	document.nodes = nodes
	document.sequences = {{id = 7, steps = {1, 5}}, {id = 8, steps = {6}}}
	spots := motion.spots_fit(document, wall({-0.3, -1, 0}, {0.3, 1, 2.5}))
	for recorded in ([2]bool{false, true}) {
		document.sequences[0].recorded = recorded
		moves := motion.poses_follow(document, spots)
		testing.expect_value(t, len(moves), 2)
		testing.expect(t, moves[0].node == 1 && linalg.length(moves[0].position - [3]f32{0.8, 0, 0}) < 1e-3)
		testing.expect(t, moves[1].node == 5 && linalg.length(moves[1].position - [3]f32{1.4, 0, 0}) < 1e-3)
	}
	// Only lower: the hand goes down, the feet stay.
	low := motion.spots_fit(document, wall({-0.1, -1, 0}, {0.1, 1, 1.1}))
	testing.expect_value(t, len(low), 1)
	testing.expect_value(t, len(motion.poses_follow(document, low)), 0)
}

@(test)
motion_spots_turn_with_their_node :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	document := leaning(0.1)
	// Its own +X looks along the object's +Y.
	document.nodes[1].yaw = 90
	document.nodes[1].position = {0, 0.8, 1.3}
	moves := motion.spots_fit(document, wall({-0.1, -1, 0}, {0.1, 1, 2.5}))
	testing.expect(t, len(moves) == 1 && linalg.length(moves[0].position - [3]f32{0, 1, 1.3}) < 1e-3)
	testing.expect_value(t, moves[0].yaw, 90)
}
