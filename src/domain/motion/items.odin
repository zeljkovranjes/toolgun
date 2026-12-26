package motion

import "core:math"
import "core:math/linalg"

import "../../domain"
import "../../jsondoc"

// Something a character picks up: where each hand holds it, and how it is
// carried. MotionBricks makes the reach, the lift and the carrying from that.
// Places are in the scene, in inches; turns in degrees.

Item_Hand :: enum {
	Right,
	Left,
	Both,
}

@(rodata)
ITEM_HAND_KEYS := [Item_Hand]string{.Right = "right", .Left = "left", .Both = "both"}

// Where a palm lies: on the surface, facing it, the thumb along the handle.
Item_Spot :: struct {
	position, normal, thumb: [3]f32,
}

// How the item is held away from where MotionBricks puts it: forward, left and
// up, and pitch, yaw and roll about the hand.
Item_Carry :: struct {
	offset, turn: [3]f32,
}

Item :: struct {
	hand:     Item_Hand,
	grip:     Maybe(Item_Spot),
	// The other hand's.
	foregrip: Maybe(Item_Spot),
	one, two: Item_Carry,
}

item_read :: proc(object: jsondoc.Object) -> (item: Item) {
	spot :: proc(object: jsondoc.Object, key: string) -> Maybe(Item_Spot) {
		mark := domain.object_member(object, key)
		if len(array(mark, "position")) != 3 {
			return nil
		}
		return Item_Spot{vector(mark, "position"), vector(mark, "normal"), vector(mark, "thumb")}
	}
	key := domain.string_member(object, "hand")
	for name, hand in ITEM_HAND_KEYS {
		if name == key {
			item.hand = hand
		}
	}
	item.grip, item.foregrip = spot(object, "grip"), spot(object, "foregrip")
	item.one = {vector(object, "oneHandOffset"), vector(object, "oneHandTurn")}
	item.two = {vector(object, "twoHandOffset"), vector(object, "twoHandTurn")}
	return
}

// Whether every hand it is held with has its spot.
item_ready :: proc(item: Item) -> bool {
	return item.grip != nil && (item.hand != .Both || item.foregrip != nil)
}

// The way along which something is longest: a handle goes that way, and the
// thumb with it.
longest_way :: proc(scene: Scene) -> [3]f32 {
	lo, hi := own_bounds(scene)
	size := hi - lo
	if size.z >= size.x && size.z >= size.y {
		return {0, 0, 1}
	}
	return size.x >= size.y ? {1, 0, 0} : {0, 1, 0}
}

own_bounds :: proc(scene: Scene) -> (lo, hi: [3]f32) {
	lo, hi = max(f32), min(f32)
	for mesh in scene.meshes {
		if !mesh.own {
			continue
		}
		for p in mesh.positions {
			at := mesh.place.translation + linalg.quaternion128_mul_vector3(mesh.place.rotation, p * mesh.place.scale)
			lo, hi = linalg.min(lo, at), linalg.max(hi, at)
		}
	}
	return lo.x <= hi.x ? lo : {}, lo.x <= hi.x ? hi : {}
}

// The thumb of a palm on a surface: as near to along as the surface lets it.
thumb_along :: proc(normal, along: [3]f32) -> [3]f32 {
	flat := along - normal * linalg.dot(along, normal)
	if linalg.length(flat) < 0.1 {
		// Along goes into the surface: any way on it is as good.
		other := abs(normal.z) < 0.9 ? [3]f32{0, 0, 1} : [3]f32{1, 0, 0}
		flat = other - normal * linalg.dot(other, normal)
	}
	return linalg.normalize(flat)
}

// The spot with its thumb turned on the surface.
spot_turned :: proc(spot: Item_Spot, degrees: f32) -> Item_Spot {
	turned := spot
	turned.thumb = linalg.normalize(linalg.quaternion128_mul_vector3(linalg.quaternion_angle_axis_f32(math.to_radians(degrees), spot.normal), spot.thumb))
	return turned
}

// Where the fingers of a palm on a spot go. Seen from the back of a right hand
// with its thumb to the left they go up; a left hand is its mirror.
fingers_way :: proc(spot: Item_Spot, left: bool) -> [3]f32 {
	return linalg.cross(-spot.normal, spot.thumb) * (left ? -1 : 1)
}

// An item's places in a recording, one for each frame.
item_places :: proc(object: jsondoc.Object, allocator := context.allocator) -> []domain.Transform {
	list := array(object, "item")
	places := make([]domain.Transform, len(list), allocator)
	for value, i in list {
		place, _ := value.(jsondoc.Object)
		places[i] = transform_read(place)
	}
	return places
}

// Where something that stood at from is drawn once it has gone to to: its mesh
// is in the scene's own space.
moved_from :: proc(from, to: domain.Transform) -> domain.Transform {
	rotation := to.rotation * conj(from.rotation)
	return {translation = to.translation - linalg.quaternion128_mul_vector3(rotation, from.translation), rotation = rotation, scale = {1, 1, 1}}
}
