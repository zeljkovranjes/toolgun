package tests

import "core:math"
import "core:math/linalg"
import "core:testing"

import "../src/domain"
import "../src/domain/motion"
import "../src/jsondoc"

@(test)
motion_items_are_read :: proc(t: ^testing.T) {
	value, _, _ := jsondoc.parse(`{"objectId": "a", "hand": "both",
		"grip": {"position": [1, 2, 3], "normal": [0, 0, 1], "thumb": [1, 0, 0], "grip": null},
		"foregrip": {"position": [9, 2, 3], "normal": [0, 1, 0], "thumb": [1, 0, 0]},
		"oneHandOffset": [0, 0, 0], "oneHandTurn": [0, 0, 0], "twoHandOffset": [4, 0, -2], "twoHandTurn": [0, 15, 0]}`, context.temp_allocator)
	item := motion.item_read(value.(jsondoc.Object))
	testing.expect_value(t, item.hand, motion.Item_Hand.Both)
	testing.expect_value(t, item.foregrip.?.position, [3]f32{9, 2, 3})
	testing.expect_value(t, item.two.offset, [3]f32{4, 0, -2})
	testing.expect(t, motion.item_ready(item))
	// Two hands need two spots, one hand only its own.
	item.foregrip = nil
	testing.expect(t, !motion.item_ready(item))
	item.hand = .Left
	testing.expect(t, motion.item_ready(item))
}

// The thumb goes along the handle, but never into the surface.
@(test)
motion_item_thumbs_lie_on_the_surface :: proc(t: ^testing.T) {
	testing.expect_value(t, motion.thumb_along({0, 0, 1}, {1, 0, 0}), [3]f32{1, 0, 0})
	slanted := linalg.normalize([3]f32{1, 0, 1})
	testing.expect(t, abs(linalg.dot(motion.thumb_along(slanted, {1, 0, 0}), slanted)) < 1e-5)
	end := motion.thumb_along({1, 0, 0}, {1, 0, 0})
	testing.expect(t, abs(end.x) < 1e-5 && abs(linalg.length(end) - 1) < 1e-5)
	turned := motion.spot_turned({{0, 0, 0}, {0, 0, 1}, {1, 0, 0}}, 90)
	testing.expect(t, linalg.distance(turned.thumb, [3]f32{0, 1, 0}) < 1e-5)
	// A right hand laid on a wall in front (+X is ahead, +Y to the left).
	wall := motion.Item_Spot{normal = {-1, 0, 0}, thumb = {0, 1, 0}}
	testing.expect_value(t, motion.fingers_way(wall, false), [3]f32{0, 0, 1})
	wall.thumb = {0, -1, 0}
	testing.expect_value(t, motion.fingers_way(wall, true), [3]f32{0, 0, 1})
}

// The mesh is where the item stood; it is drawn where the item has gone.
@(test)
motion_items_are_drawn_where_they_are_carried :: proc(t: ^testing.T) {
	from := domain.Transform{translation = {10, 0, 5}, rotation = 1, scale = {2, 2, 2}}
	to := domain.Transform{translation = {0, 0, 40}, rotation = linalg.quaternion_angle_axis_f32(math.PI / 2, {0, 0, 1}), scale = {2, 2, 2}}
	place := motion.moved_from(from, to)
	corner := [3]f32{12, 0, 5}
	at := place.translation + linalg.quaternion128_mul_vector3(place.rotation, corner * place.scale)
	testing.expect(t, linalg.distance(at, [3]f32{0, 2, 40}) < 1e-4)
}
