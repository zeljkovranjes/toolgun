package tests

import "core:math"
import "core:math/linalg"
import "core:testing"

import "../src/domain/motion"

@(private = "file")
timeline_document :: proc() -> motion.Document {
	nodes := make([]motion.Node, 3, context.temp_allocator)
	nodes[0] = {id = 1, pose = motion.Pose{max_tokens = 10}}
	nodes[1] = {id = 2, pose = motion.Pose{max_tokens = 6}}
	nodes[2] = {id = 3, pose = motion.Pose{max_tokens = 10}}
	return {nodes = nodes}
}

@(test)
motion_timeline_follows_the_played_motion :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	document := timeline_document()
	sequence := motion.Sequence{steps = {1, 2, 3}}
	planned := motion.timeline_blocks(document, sequence)
	testing.expect_value(t, len(planned), 3)
	testing.expect_value(t, planned[0].end, motion.token_seconds(10))
	testing.expect_value(t, planned[1].start, planned[0].end)
	testing.expect_value(t, planned[2].end, planned[1].end + motion.token_seconds(10))

	// Refused after the first pose: the rest keeps its planned length.
	played := motion.timeline_blocks(document, sequence, {{1, 0.5}})
	testing.expect_value(t, played[0].start, 0)
	testing.expect_value(t, played[0].end, 0.5)
	// Walking up is no part of the way to the pose.
	walked := motion.timeline_blocks(document, sequence, {{1, 5}})
	testing.expect_value(t, walked[0].start, 5 - motion.token_seconds(10))
	testing.expect_value(t, walked[1].start, 5)
	testing.expect_value(t, played[1].start, 0.5)
	testing.expect_value(t, played[1].end, 0.5 + motion.token_seconds(6))

	testing.expect_value(t, motion.block_at(planned, 0), 0)
	testing.expect_value(t, motion.block_at(planned, planned[0].end), 1)
	testing.expect_value(t, motion.block_at(planned, 100), 2)
	testing.expect_value(t, motion.block_at(nil, 0), -1)
}

@(test)
motion_timeline_drops_a_block_between_others :: proc(t: ^testing.T) {
	blocks := []motion.Block{{1, 0, 1}, {2, 1, 2}, {3, 2, 3}}
	testing.expect_value(t, motion.block_drop(blocks, 0, 0.6), 0)
	testing.expect_value(t, motion.block_drop(blocks, 0, 1.6), 1)
	testing.expect_value(t, motion.block_drop(blocks, 0, 9), 2)
	testing.expect_value(t, motion.block_drop(blocks, 2, 0.2), 0)
	testing.expect_value(t, motion.block_drop(blocks, 2, 1.0), 1)
}

@(test)
motion_view_pointer_and_scene_agree :: proc(t: ^testing.T) {
	near :: proc(a, b: [3]f32) -> bool {
		return linalg.length(a - b) < 0.01
	}
	o := motion.Orbit{target = {10, -20, 30}, yaw = 0.7, pitch = 0.4, distance = 150}
	focal := motion.orbit_focal(600)
	eye, forward, left, up := motion.orbit_axes(o)
	// A point seen at a pixel is on the line of sight through that pixel.
	point := [3]f32{25, 5, 12}
	d := point - eye
	z := linalg.dot(d, forward)
	pixel := [2]f32{-linalg.dot(d, left), -linalg.dot(d, up)} * focal / z
	ray := motion.orbit_ray(o, pixel, focal)
	at, met := motion.ray_plane(ray, point, {0, 0, 1})
	testing.expect(t, met && near(at, point))
	along, found := motion.ray_along(ray, {{0, 5, 12}, {1, 0, 0}})
	testing.expect(t, found && abs(along - 25) < 0.01)
	yaw, turned := motion.ray_yaw(ray, {25, -5, 12})
	testing.expect(t, turned && abs(yaw - 90) < 0.05)

	// Panning keeps what is under the pointer there.
	panned := o
	motion.orbit_pan(&panned, {40, -25}, focal)
	ray = motion.orbit_ray(panned, {40, -25}, focal)
	at, met = motion.ray_plane(ray, o.target, forward)
	testing.expect(t, met && near(at, o.target))
}

@(test)
motion_view_frames_a_whole_box :: proc(t: ^testing.T) {
	lo, hi := [3]f32{-40, -10, 0}, [3]f32{60, 90, 80}
	for size in ([][2]f32{{900, 500}, {300, 700}}) {
		o := motion.Orbit{yaw = 2, pitch = 0.3}
		motion.orbit_frame(&o, lo, hi, size)
		focal := motion.orbit_focal(size.y)
		eye, forward, left, up := motion.orbit_axes(o)
		for i in 0 ..< 8 {
			corner := [3]f32{i & 1 == 0 ? lo.x : hi.x, i & 2 == 0 ? lo.y : hi.y, i & 4 == 0 ? lo.z : hi.z}
			d := corner - eye
			z := linalg.dot(d, forward)
			testing.expect(t, z > 0)
			testing.expect(t, abs(linalg.dot(d, left)) * focal / z <= size.x / 2 + 0.5)
			testing.expect(t, abs(linalg.dot(d, up)) * focal / z <= size.y / 2 + 0.5)
		}
	}
}

@(test)
motion_view_picks_the_surface_under_the_pointer :: proc(t: ^testing.T) {
	ray := motion.Ray{{0, 0, 10}, {0, 0, -1}}
	distance, hit := motion.ray_triangle(ray, {-5, -5, 2}, {5, -5, 2}, {0, 5, 2})
	testing.expect(t, hit && abs(distance - 8) < 1e-3)
	// From below as well: a wall may be wound either way.
	_, hit = motion.ray_triangle({{0, 0, 0}, {0, 0, 1}}, {-5, -5, 2}, {5, -5, 2}, {0, 5, 2})
	testing.expect(t, hit)
	_, hit = motion.ray_triangle({{20, 0, 10}, {0, 0, -1}}, {-5, -5, 2}, {5, -5, 2}, {0, 5, 2})
	testing.expect(t, !hit)
	_, hit = motion.ray_triangle({{0, 0, 1}, {0, 0, -1}}, {-5, -5, 2}, {5, -5, 2}, {0, 5, 2})
	testing.expect(t, !hit)
	testing.expect(t, abs(motion.ORBIT_FOV - math.to_radians(f32(40))) < 1e-6)
}
